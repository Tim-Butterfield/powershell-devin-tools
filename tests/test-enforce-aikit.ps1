<#
.SYNOPSIS
Verifies enforce-aikit.ps1 against a corpus of command shapes and doctor reports.

.DESCRIPTION
The policy has two halves and this corpus drives them separately.

Shape cases call Get-CommandShapeReason, which is pure parsing: a simple command returns an empty reason, anything compound returns a description. These carry the policy's real risk, because a shape wrongly judged simple is a compound command that reaches the shell unaudited.

Doctor cases call Get-AikitClassification with a captured `aikit doctor --json` payload and an exit code, and assert on the guidance the agent would be told. This is why the corpus needs neither aikit installed nor a particular repository state: the fixtures below were captured from a real doctor run and edited per case.

Protocol cases run the hook as a real child process to cover reading standard input, both payload shapes, and exit codes. They do touch the real environment, but their expectations hold either way: a simple command is allowed before aikit is ever consulted, and a compound command is blocked whether aikit answers, is missing, or fails.

Add a case here before changing shape detection or the doctor branches.

.PARAMETER HookPath
Path to enforce-aikit.ps1. Defaults to ../hooks/enforce-aikit.ps1, relative to this script.

.PARAMETER ShowReasons
Print the policy's message for blocked cases, so the operator-facing wording can be reviewed.

.PARAMETER Quiet
Suppress the per-case progress lines and print only the summary.

.PARAMETER TimeoutSeconds
Per-case limit before the hook process is killed and the case reported as a timeout. Defaults to 20.

.PARAMETER Filter
Run only cases whose label contains this substring.

.PARAMETER LogPath
Where to write the full run log. Defaults to tmp/aikit-policy-test-results.log at the repository root, creating tmp/ if needed.

.OUTPUTS
One line per failing case plus a summary. Exit code 0 when every case matches, 1 otherwise.
#>

[CmdletBinding()]
param(
    [string]$HookPath = '',
    [switch]$ShowReasons,
    [switch]$Quiet,
    [int]$TimeoutSeconds = 20,
    [string]$Filter = '',
    [string]$LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDirectory = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDirectory) -and $MyInvocation.MyCommand.Definition) {
    $scriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Definition
}
if ([string]::IsNullOrWhiteSpace($scriptDirectory)) {
    $scriptDirectory = (Get-Location).Path
}

if ([string]::IsNullOrWhiteSpace($HookPath)) {
    $repositoryRoot = Split-Path -Parent $scriptDirectory
    $HookPath = Join-Path (Join-Path $repositoryRoot 'hooks') 'enforce-aikit.ps1'
}
if ([string]::IsNullOrWhiteSpace($LogPath)) {
    # Run artifacts belong under tmp/, not in the source tree. Keeping them there means the
    # published .gitignore carries no rule for them at all.
    $logDirectory = Join-Path (Split-Path -Parent $scriptDirectory) 'tmp'
    if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $logDirectory -Force
    }
    $LogPath = Join-Path $logDirectory 'aikit-policy-test-results.log'
} elseif (-not [System.IO.Path]::IsPathRooted($LogPath)) {
    $LogPath = Join-Path (Get-Location).Path $LogPath
}

if (-not (Test-Path -LiteralPath $HookPath -PathType Leaf)) {
    throw "Hook not found at '$HookPath'. Pass -HookPath to point at enforce-aikit.ps1."
}

$hostExecutable = (Get-Process -Id $PID).Path
if (-not (Test-Path -LiteralPath $hostExecutable -PathType Leaf)) {
    throw "Could not locate a PowerShell executable to host the hook (tried '$hostExecutable')."
}

function New-ShapeCase {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][ValidateSet('simple', 'compound')][string]$Expect,
        [string]$Note = ''
    )

    [pscustomobject]@{ Command = $Command; Expect = $Expect; Note = $Note }
}

$shapeCases = @(
    # --- Simple commands that must pass straight through --------------------
    New-ShapeCase 'git status' 'simple'
    New-ShapeCase 'npm install' 'simple'
    New-ShapeCase 'dotnet build' 'simple'
    New-ShapeCase 'dotnet test --no-build' 'simple' 'options do not make a command compound'
    New-ShapeCase 'Get-ChildItem -Recurse -Filter *.ps1' 'simple' 'a wildcard argument is not an operator'
    New-ShapeCase 'aikit script run .aikit/temp/x.sh --json' 'simple' 'the escape hatch itself must never be blocked'
    New-ShapeCase 'git log --format=oneline' 'simple' 'an equals sign is not an assignment'
    New-ShapeCase 'Get-Content pwsh-notes.txt' 'simple' 'a filename containing a shell name must not trip executable detection'
    New-ShapeCase 'Start-Sleep 5' 'simple' 'a Start-* cmdlet that does not execute anything'

    # --- Shell operators ----------------------------------------------------
    New-ShapeCase 'git status; git log' 'compound' 'statement separator'
    New-ShapeCase 'git log | Out-File x.txt' 'compound' 'pipeline'
    New-ShapeCase 'npm install && dotnet build' 'compound' 'chain operator: a parse error under 5.1, a pipeline chain under 7'
    New-ShapeCase 'npm test || echo failed' 'compound' 'the other chain operator'
    New-ShapeCase 'dotnet build > build.log' 'compound' 'redirection'
    New-ShapeCase 'dotnet build 2>&1' 'compound' 'stream redirection'

    # --- Syntax that carries execution --------------------------------------
    New-ShapeCase '$x = 1' 'compound' 'assignment'
    New-ShapeCase 'Write-Output $env:PATH' 'compound' 'variable expansion can smuggle a command through an environment value'
    New-ShapeCase 'Write-Output (Get-Content secret.txt)' 'compound' 'bare parentheses invoke a command; only the $( ) spelling was caught before'
    New-ShapeCase 'Write-Output $(Get-Date)' 'compound' 'explicit subexpression'
    New-ShapeCase 'ForEach-Object { Write-Output 1 }' 'compound' 'script block'

    # --- Nested shells ------------------------------------------------------
    # Detection resolves the executable from the AST, so option spelling, option order and
    # path qualification no longer matter. Any shell invocation is refused.
    New-ShapeCase 'powershell -Command "git commit -m x"' 'compound' 'nested shell hiding a write'
    New-ShapeCase 'pwsh -Command "git push"' 'compound' 'the pwsh spelling of the same evasion'
    # This pair is the record-session skill's timestamp mechanism. Wrapping a harmless command
    # in pwsh -Command is still a nested shell and still refused; the bare command is what the
    # skill runs on a PowerShell-shell machine, so it must stay simple.
    New-ShapeCase 'pwsh -NoProfile -Command "Get-Date -Format ''yyyy-MM-dd HH:mm''"' 'compound' 'the wrapper is refused on shape, not on what it contains'
    New-ShapeCase "Get-Date -Format 'yyyy-MM-dd HH:mm'" 'simple' 'the bare form record-session depends on; a quoted format string is data, not a subexpression'
    New-ShapeCase 'cmd /c dir' 'compound' 'nested cmd'
    New-ShapeCase 'bash -c "rm -rf build"' 'compound' 'nested POSIX shell'
    New-ShapeCase 'powershell -EncodedCommand ZwBpAHQA' 'compound' 'encoded command cannot be inspected at all'
    New-ShapeCase 'pwsh -c "npm install; dotnet build"' 'compound' '-c abbreviates -Command; the old regex demanded the full name'
    New-ShapeCase 'powershell -c "git commit -m x"' 'compound' 'the same abbreviation on Windows PowerShell'
    New-ShapeCase 'pwsh -e ZwBpAHQA' 'compound' 'abbreviation of -EncodedCommand'
    New-ShapeCase 'bash --noprofile -c "rm -rf build"' 'compound' 'shell options may precede -c'
    New-ShapeCase '/usr/local/bin/pwsh -c "git push"' 'compound' 'path-qualified executable'
    New-ShapeCase 'pwsh.exe -c "git push"' 'compound' 'the .exe suffix is stripped before comparison'
    New-ShapeCase 'zsh -lc "git push"' 'compound' 'clustered shell options'
    New-ShapeCase 'wsl git commit -m x' 'compound' 'another interpreter fronting the real command'

    # --- Cmdlets that execute a string --------------------------------------
    # Invoke-Expression "a && b" parses as one command with one constant-string argument:
    # no operator tokens, no shell executable, nothing else here would notice it.
    New-ShapeCase 'Invoke-Expression "npm install && dotnet build"' 'compound' 'the argument is a command string, not data'
    New-ShapeCase 'iex "git push"' 'compound' 'the alias is the same cmdlet'
    New-ShapeCase 'Start-Process notepad' 'compound' 'launches a process outside the audited path'
    New-ShapeCase 'saps cmd' 'compound' 'alias of Start-Process'
    New-ShapeCase 'Invoke-Command -ScriptBlock { git push }' 'compound' 'caught as a script block too, but must not depend on that'
    New-ShapeCase 'Invoke-Item report.pdf' 'compound' 'opens with the default handler, which executes something'
    New-ShapeCase 'pwsh.cmd -c "git push"' 'compound' 'PATHEXT resolves .cmd, so only stripping .exe left this spelling unmatched'
    New-ShapeCase 'git.bat status' 'simple' 'the aikit policy governs shape only; the VCS policy is what classifies git'

    # --- Interpreters that accept a program on the command line -------------
    # Simple only with a single positional and no options at all. Keying on -c would lose the
    # same way `pwsh -c` beat the old nested-shell regex.
    New-ShapeCase 'python script.py' 'simple' 'the ordinary form stays out of the way'
    New-ShapeCase 'node build.js' 'simple'
    New-ShapeCase 'python -c "import subprocess; subprocess.run([1,2])"' 'compound' 'arbitrary code in one simple-looking command'
    New-ShapeCase 'node -e "require(1)"' 'compound'
    New-ShapeCase 'python3 -m http.server' 'compound' '-m runs a module, which is code selection by another name'
    New-ShapeCase 'ruby -e "puts 1"' 'compound'
    New-ShapeCase 'perl -e "print 1"' 'compound'
    New-ShapeCase 'python' 'compound' 'the bare REPL is not a single script path'
    New-ShapeCase 'python manage.py migrate' 'compound' 'two positionals; documented consequence of the single-positional rule'
    New-ShapeCase 'python script.py --verbose' 'compound' 'any option at all routes, without enumerating which ones carry code'
    # Quoting the option was a complete bypass while the option test read Extent.Text, which
    # keeps the quotes: "-cimport os" does not start with a dash as source text, but Python
    # accepts it as -c with attached code.
    New-ShapeCase 'python "-cimport os"' 'compound' 'attached code in a quoted argument'
    New-ShapeCase 'node "-erequire(1)"' 'compound' 'the Node spelling of the same bypass'
    New-ShapeCase 'python "-c" "import os"' 'compound' 'quoted option as its own argument'
    New-ShapeCase 'ruby ''-eputs 1''' 'compound' 'single quotes hide it just as well'
    New-ShapeCase 'python "script.py"' 'simple' 'a quoted script path is still the ordinary form'

    # --- Spellings that only differ off Windows -----------------------------
    New-ShapeCase 'Write-Output @(Get-Content secret.txt)' 'compound' '@( ) runs a command just as $( ) and ( ) do'
    New-ShapeCase 'Microsoft.PowerShell.Utility\Invoke-Expression "npm install; dotnet build"' 'compound' 'the module qualifier uses a backslash, which GetFileName ignores off Windows'
    New-ShapeCase 'Microsoft.PowerShell.Management\Start-Process cmd' 'compound' 'same qualifier, different cmdlet'

    # --- Launchers in front of everything else ------------------------------
    # Each check resolves the FIRST command name, so one launcher pointed all of them at the
    # wrong word: these all classified as simple until the launcher list existed.
    New-ShapeCase 'env bash -c "npm install; dotnet build"' 'compound' 'env hid the shell entirely'
    New-ShapeCase 'nohup bash -c "rm -rf build"' 'compound'
    New-ShapeCase 'xargs sh -c "whoami"' 'compound'
    New-ShapeCase 'timeout 5 pwsh -c "dir"' 'compound' 'a launcher taking its own argument first'
    New-ShapeCase 'nice python -c "import os"' 'compound' 'hides an interpreter rather than a shell'
    New-ShapeCase '/usr/bin/env pwsh -c "dir"' 'compound' 'path-qualified launcher'

    # --- Package runners fetch and execute code chosen at run time ----------
    New-ShapeCase 'npx some-package' 'compound' 'not "an interpreter given a script"; it fetches and runs'
    New-ShapeCase 'npx -y cowsay hello' 'compound'
    New-ShapeCase 'uvx ruff check' 'compound'
    New-ShapeCase 'bunx vite build' 'compound'
    New-ShapeCase 'pipx run black .' 'compound'

    # --- The background operator --------------------------------------------
    # PowerShell 7 makes a trailing & a property of the pipeline, not a token or a separate
    # statement, so every other check passed it.
    New-ShapeCase 'npm install &' 'compound' 'detaches, so the work escapes the audit'
    New-ShapeCase 'dotnet build &' 'compound'
    New-ShapeCase 'npm install' 'simple' 'the same command without the operator is untouched'

    # --- Multiline ----------------------------------------------------------
    New-ShapeCase "git status`ngit log" 'compound' 'newline separates statements just as a semicolon does'
)

# Captured from a real `aikit doctor --json` run, then edited per case. Trimmed to
# the fields the policy reads so an edit is visible at a glance.
$readyReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/repo","root_source":"marker","vcs":"git",
 "aikit_dir_exists":true,"temp_dir_exists":true,"aikit_ignored":true,
 "any_runner_available":true,"warnings":[],"ready":true}
'@

$uninitializedReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/repo","root_source":"marker","vcs":"git",
 "aikit_dir_exists":false,"temp_dir_exists":false,"aikit_ignored":false,
 "any_runner_available":true,"warnings":[],"ready":false}
'@

$uninitializedFolderReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/folder","root_source":"marker","vcs":"none",
 "aikit_dir_exists":false,"temp_dir_exists":false,"aikit_ignored":false,
 "any_runner_available":true,"warnings":[],"ready":false}
'@

$notIgnoredReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/repo","root_source":"marker","vcs":"git",
 "aikit_dir_exists":true,"temp_dir_exists":true,"aikit_ignored":false,
 "any_runner_available":true,"warnings":[],"ready":false}
'@

$noRunnerReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/repo","root_source":"marker","vcs":"git",
 "aikit_dir_exists":true,"temp_dir_exists":true,"aikit_ignored":true,
 "any_runner_available":false,"warnings":[],"ready":false}
'@

$warningReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/repo","root_source":"marker","vcs":"git",
 "aikit_dir_exists":true,"temp_dir_exists":true,"aikit_ignored":true,
 "any_runner_available":true,"warnings":["outputs dir not writable"],"ready":false}
'@

# Current aikit does not fail in a directory with no `.git`, `.hg` or `.aikit` marker above
# it: doctor exits 0 and reports against the current directory, marking it as unanchored.
# repo_root here is a real path that is not a root, which is exactly the confusion
# root_source exists to prevent.
$unanchoredReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/somewhere","root_source":"cwd_no_marker","vcs":"none",
 "aikit_dir_exists":false,"temp_dir_exists":false,"aikit_ignored":false,
 "any_runner_available":true,"warnings":["no aikit root found from the current directory"],"ready":false}
'@

# A report no released aikit produces -- readiness there requires root_source 'marker', so
# the two fields cannot really disagree. It is here to pin the ORDER: root_source is read
# before ready, so a report that ever did disagree could not talk the policy into treating a
# working directory as the aikit root.
$unanchoredReadyReport = @'
{"schema_version":1,"kind":"aikit.repo_doctor","repo_root":"/somewhere","root_source":"cwd_no_marker","vcs":"none",
 "aikit_dir_exists":true,"temp_dir_exists":true,"aikit_ignored":false,
 "any_runner_available":true,"warnings":[],"ready":true}
'@

$truncatedReport = '{"schema_version":1,"kind":"aikit.repo_doctor","vcs":"git","ready":true}'
$sparseReport = '{"repo_root":"/repo","vcs":"git"}'

function New-DoctorCase {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [string]$Output = '',
        [Parameter(Mandatory = $true)][string]$ExpectMatch,
        [string]$Note = ''
    )

    [pscustomobject]@{ Name = $Name; ExitCode = $ExitCode; Output = $Output; ExpectMatch = $ExpectMatch; Note = $Note }
}

$doctorCases = @(
    New-DoctorCase 'ready root routes to aikit' 0 $readyReport 'USE AIKIT NOW' 'the instruction must lead, so the agent acts rather than stopping'
    New-DoctorCase 'ready root names the helper script' 0 $readyReport 'cascade-command' 'the stem is deliberately stable across agents; the extension is not named here because it depends on the runners doctor reports on that machine'
    New-DoctorCase 'ready root defers the location to doctor' 0 $readyReport 'allowed_script_locations' 'the message must not hardcode a path -- another machine may allow a different one'
    New-DoctorCase 'ready root carries the shape reason' 0 $readyReport 'shell operators' 'the agent is told why the raw command was refused'
    New-DoctorCase 'uninitialized repo asks for repo init' 0 $uninitializedReport 'aikit init --require-repo' 'the hook never initializes on its own; --require-repo makes adaptive init refuse rather than quietly create folder-mode state'
    New-DoctorCase 'uninitialized folder asks for folder init' 0 $uninitializedFolderReport 'aikit init --require-folder' 'vcs none takes the folder assertion'
    New-DoctorCase 'aikit dir not ignored counts as uninitialized' 0 $notIgnoredReport 'aikit init --require-repo' 'a tracked .aikit would commit captured output'
    New-DoctorCase 'no runner is not an init problem' 0 $noRunnerReport 'no supported script runner' 'reinitializing would not fix it, so it must not be suggested'
    New-DoctorCase 'other not-ready reports warnings' 0 $warningReport 'outputs dir not writable' 'the doctor warning reaches the user verbatim'
    New-DoctorCase 'unparseable doctor output fails closed' 0 'this is not json' 'unreadable or incomplete'
    New-DoctorCase 'doctor missing repo_root fails closed' 0 $truncatedReport 'unreadable or incomplete' 'a report without a root cannot name where to work'
    New-DoctorCase 'doctor missing ready is treated as not ready' 0 $sparseReport 'aikit init --require-repo' 'absent flags read as not set rather than throwing under strict mode'
    New-DoctorCase 'unanchored report is not a root' 0 $unanchoredReport 'No enclosing repository' 'doctor now succeeds where it used to block, so a zero exit must not be read as a root'
    New-DoctorCase 'unanchored beats ready' 0 $unanchoredReadyReport 'No enclosing repository' 'root_source is checked first; naming a cwd as the aikit root is the failure this prevents'
    New-DoctorCase 'no aikit root found' 1 'blocked_repo_not_found: no aikit root found' 'No enclosing repository' 'the older sentinel on a non-zero exit still routes to the same guidance'
    New-DoctorCase 'unexpected doctor failure is distinguished' 1 'panic: something broke' 'failed unexpectedly' 'a real failure must not be reported as a missing root'
    New-DoctorCase 'empty output on success falls through to not found' 0 '' 'No enclosing repository'
)

$protocolCases = @(
    [pscustomobject]@{ Name = 'devin payload, simple'; Payload = '{"tool_name":"exec","tool_input":{"command":"npm install"}}'; Expect = 'allow' }
    [pscustomobject]@{ Name = 'devin payload, compound'; Payload = '{"tool_name":"exec","tool_input":{"command":"npm install && dotnet build"}}'; Expect = 'block' }
    [pscustomobject]@{ Name = 'cascade payload, simple'; Payload = '{"tool_info":{"command_line":"git status"}}'; Expect = 'allow' }
    [pscustomobject]@{ Name = 'cascade payload, compound'; Payload = '{"tool_info":{"command_line":"git status; git log"}}'; Expect = 'block' }
    [pscustomobject]@{ Name = 'empty payload'; Payload = ''; Expect = 'allow' }
    [pscustomobject]@{ Name = 'unparseable payload'; Payload = '{"tool_input":{"command":"npm install"'; Expect = 'block' }
)

if ($Filter) {
    $shapeCases = @($shapeCases | Where-Object { $_.Command -like "*$Filter*" })
    $doctorCases = @($doctorCases | Where-Object { $_.Name -like "*$Filter*" })
    $protocolCases = @($protocolCases | Where-Object { $_.Name -like "*$Filter*" })
    if ($shapeCases.Count -eq 0 -and $doctorCases.Count -eq 0 -and $protocolCases.Count -eq 0) {
        throw "No cases matched filter '$Filter'."
    }
}

$failures = New-Object System.Collections.Generic.List[string]
$blockedReasons = New-Object System.Collections.Generic.List[string]
$mismatchCount = 0

$hookArguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $HookPath + '"'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$startedAt = Get-Date
$totalCases = $shapeCases.Count + $doctorCases.Count + $protocolCases.Count

$log = New-Object System.Collections.Generic.List[string]
$log.Add('aikit routing policy test run')
$log.Add("started   : $($startedAt.ToString('yyyy-MM-dd HH:mm:ss'))")
$log.Add("hook      : $HookPath")
$log.Add("host      : $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))")
$caseSummary = "$($shapeCases.Count) shape + $($doctorCases.Count) doctor + $($protocolCases.Count) protocol"
if ($Filter) {
    $caseSummary = "$caseSummary (filter '$Filter')"
}
$log.Add("cases     : $caseSummary")
$log.Add('')
$completedCases = 0

. $HookPath -AsModule

function Add-Result {
    param(
        [string]$Label,
        [string]$Expect,
        [string]$Actual,
        [string]$Output,
        [string]$Note
    )

    $status = if ($Actual -eq $Expect) { 'PASS' } else { 'FAIL' }

    if (-not $Quiet) {
        if ($status -eq 'PASS') {
            Write-Host "PASS ($Actual)" -ForegroundColor Green
        } else {
            Write-Host "FAIL ($Actual, expected $Expect)" -ForegroundColor Red
        }
    }

    $script:log.Add("$status  expected=$Expect actual=$Actual  $Label")
    if ($Note) {
        $script:log.Add("        note: $Note")
    }
    if ($Output) {
        foreach ($line in ($Output -split "`r?`n")) {
            if ($line.Trim()) {
                $script:log.Add("        hook: $($line.Trim())")
            }
        }
    }

    if ($status -eq 'FAIL') {
        $script:mismatchCount++
        $detail = "expected $Expect, got $Actual"
        if ($Note) {
            $detail = "$detail -- $Note"
        }
        $script:failures.Add("  $Label`n      $detail")
        if ($Output) {
            $script:failures.Add("      policy said: $Output")
        }
    } elseif ($Actual -ne 'simple' -and $ShowReasons) {
        $script:blockedReasons.Add("  $Label`n      $Output")
    }
}

try {
    $caseNumber = 0

    foreach ($case in $shapeCases) {
        $caseNumber++
        $label = "[shape] $($case.Command)"
        if (-not $Quiet) {
            Write-Host ("[{0,3}/{1}] {2} ... " -f $caseNumber, $totalCases, $label) -NoNewline
        }

        $reason = Get-CommandShapeReason $case.Command
        $actual = if ([string]::IsNullOrWhiteSpace($reason)) { 'simple' } else { 'compound' }

        Add-Result $label $case.Expect $actual $reason $case.Note
        $completedCases++
    }

    foreach ($case in $doctorCases) {
        $caseNumber++
        $label = "[doctor] $($case.Name)"
        if (-not $Quiet) {
            Write-Host ("[{0,3}/{1}] {2} ... " -f $caseNumber, $totalCases, $label) -NoNewline
        }

        $verdict = Get-AikitClassification -ShapeReason 'shell operators: &&' -DoctorExitCode $case.ExitCode -DoctorOutput $case.Output -CommandCwd '/repo'
        $reason = [string]$verdict.Reason
        $actual = if ($verdict.Allowed) {
            'allowed (expected a block)'
        } elseif ($reason -like "*$($case.ExpectMatch)*") {
            'matched'
        } else {
            'wrong message'
        }

        Add-Result $label 'matched' $actual $reason $case.Note
        $completedCases++
    }

    foreach ($case in $protocolCases) {
        $caseNumber++
        $label = "[protocol] $($case.Name)"
        if (-not $Quiet) {
            Write-Host ("[{0,3}/{1}] {2} ... " -f $caseNumber, $totalCases, $label) -NoNewline
        }

        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $hostExecutable
        $startInfo.Arguments = $hookArguments
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        try {
            $null = $process.Start()
            $process.StandardInput.Write($case.Payload)
            $process.StandardInput.Close()

            $standardOutput = $process.StandardOutput.ReadToEnd()
            $standardError = $process.StandardError.ReadToEnd()

            if ($process.WaitForExit($TimeoutSeconds * 1000)) {
                $exitCode = $process.ExitCode
            } else {
                try { $process.Kill() } catch { }
                $exitCode = -1
            }
        } finally {
            $process.Dispose()
        }

        $output = (([string]$standardOutput) + ([string]$standardError)).Trim()
        $actual = if ($exitCode -eq 0) {
            'allow'
        } elseif ($exitCode -eq 2) {
            'block'
        } elseif ($exitCode -eq -1) {
            "timeout after $TimeoutSeconds s"
        } else {
            "exit:$exitCode"
        }

        Add-Result $label $case.Expect $actual $output ''
        $completedCases++
    }
} finally {
    $log.Add('')
    if ($completedCases -lt $totalCases) {
        $log.Add("INTERRUPTED after $completedCases of $totalCases cases.")
    }
    $log.Add("$mismatchCount mismatch(es) across $completedCases completed case(s).")
    $log.Add("finished  : $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))")
    try {
        [System.IO.File]::WriteAllLines($LogPath, $log, $utf8NoBom)
        Write-Host ''
        Write-Host "Log written to $LogPath"
    } catch {
        Write-Host "Could not write log to '$LogPath': $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

$elapsed = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)

if ($ShowReasons -and $blockedReasons.Count -gt 0) {
    Write-Host ''
    Write-Host 'Policy messages:' -ForegroundColor Cyan
    $blockedReasons | ForEach-Object { Write-Host $_ }
}

Write-Host ''
if ($mismatchCount -eq 0) {
    Write-Host "PASS: all $totalCases cases matched in ${elapsed}s." -ForegroundColor Green
    exit 0
}

Write-Host "FAIL: $mismatchCount mismatch(es) out of $totalCases cases in ${elapsed}s." -ForegroundColor Red
$failures | ForEach-Object { Write-Host $_ -ForegroundColor Red }
exit 1
