<#
.SYNOPSIS
Routes compound or approval-prone terminal work toward the configured aikit workflow.

.DESCRIPTION
This script is a PreToolUse policy. It reads a hook JSON payload from standard input and uses the PowerShell parser to detect pipelines, chaining, multiple statements, variable assignment or expansion, script blocks, subexpressions, redirection, multiline commands, nested shells, and other non-simple command shapes.

Simple terminal commands are allowed. Compound commands are blocked with an instruction-first message that identifies the aikit root discovered by `aikit doctor --json` and directs the next conversation turn to reuse `.aikit/temp/cascade-command.ps1`, validate it with `aikit script check`, execute it with `aikit script run`, and inspect the captured output.

The hook never initializes aikit automatically. If the repository or folder is not ready, it tells the user which explicit initialization action is required. Helper-script naming is kept stable for sequential work and numbered only for overlapping executions.

This policy governs command shape. The companion enforce-vcs-readonly.ps1 governs what Git and Mercurial may do. A command can be refused by either.

Classification is split into two halves so both are testable without a live repository. Get-CommandShapeReason is pure parsing: it returns an empty string for a simple command, or a description of what made it compound. Get-AikitClassification is pure interpretation: given a doctor exit code and its raw output, it decides what the agent should be told. Only Test-CommandLine joins them and actually invokes aikit, so the tests exercise the logic without depending on aikit being installed or on real repository state.

.PARAMETER AsModule
Define the functions without reading standard input or exiting. Dot-source with this switch to call Test-CommandLine directly, which is what lets a host evaluate the policy in-process instead of starting a separate PowerShell for every command.

.INPUTS
A hook JSON object on standard input. Devin Local sends `tool_input.command`; the Cascade shape this policy was originally written for sends `tool_info.command_line` and `tool_info.cwd`. Either is accepted, so the hook works whether or not devin-wrapper.ps1 sits in front of it. When no working directory is carried by the payload, DEVIN_PROJECT_DIR is used, then the hook process working directory.

.OUTPUTS
No standard output on success. A blocked command writes recovery instructions or setup guidance to standard error, which devin-wrapper.ps1 turns into the JSON decision the agent reads.

.NOTES
Exit code 0 allows the command to proceed. Exit code 2 blocks it and may end the current agent turn. This hook cannot rewrite the command or automatically continue the turn; invoke `@aikit-continue` in the next turn when recovery is needed -- with no arguments, which the skill reads as "resume the interrupted work". `aikit script run` is an audited runner, not a security sandbox.

Requires PowerShell 7. The policy decides by parsing, and Windows PowerShell 5.1 parses `&&` and `||` as errors where 7 parses them as pipeline chains.

The helper-script name in the block message is still `cascade-command.ps1`, retained so in-flight work and existing habits keep working after the Cascade agent was replaced by Devin Local.
#>

param(
    [switch]$AsModule,
    [switch]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deployed by being copied, so the file has to be able to say what it is. See the note in
# enforce-vcs-readonly.ps1; each policy versions itself because each deploys independently.
$script:PolicyVersion = '1.2.0'

if ($Version -and -not $AsModule) {
    Write-Output "enforce-aikit.ps1 $script:PolicyVersion"
    exit 0
}

# Read by a host that evaluates several policies in one pass. This policy answers a compound
# command by routing it through `aikit script run`, which enforce-vcs-readonly.ps1 declares
# out of scope. Consulted first, it would therefore hand the agent instructions that end in a
# blocked VCS write being made. The constraint is declared here, by the policy that creates
# the hazard, so a host does not need to know anything specific about either policy.
#
# Deliberately not $script: scoped -- dot-sourcing writes $script: variables into the host's
# scope, where a second policy's declaration would overwrite this one.
$PolicyMustNotPrecede = @('enforce-vcs-readonly.ps1')

function New-Classification {
    param(
        [Parameter(Mandatory = $true)][bool]$Allowed,
        [Parameter(Mandatory = $true)][string]$Reason
    )

    [pscustomobject]@{
        Allowed = $Allowed
        Reason = $Reason
    }
}

# --- Payload reading --------------------------------------------------------
# Duplicated from enforce-vcs-readonly.ps1 rather than shared. Each policy has to
# run standalone, and a shared file would be a third thing that can go missing --
# which is the failure mode devin-wrapper.ps1 exists to close.

function Get-HookCommandLine {
    param([string]$RawInput)

    $payload = $RawInput | ConvertFrom-Json

    if ($payload.PSObject.Properties['tool_input'] -and
        $payload.tool_input -and
        $payload.tool_input.PSObject.Properties['command']) {
        return [string]$payload.tool_input.command
    }
    if ($payload.PSObject.Properties['tool_info'] -and
        $payload.tool_info -and
        $payload.tool_info.PSObject.Properties['command_line']) {
        return [string]$payload.tool_info.command_line
    }
    return ''
}

function Get-HookWorkingDirectory {
    param([string]$RawInput)

    $fromPayload = ''
    try {
        $payload = $RawInput | ConvertFrom-Json
        if ($payload.PSObject.Properties['tool_info'] -and
            $payload.tool_info -and
            $payload.tool_info.PSObject.Properties['cwd']) {
            $fromPayload = [string]$payload.tool_info.cwd
        }
    } catch {
        $fromPayload = ''
    }

    if (-not [string]::IsNullOrWhiteSpace($fromPayload)) {
        return $fromPayload
    }
    if (-not [string]::IsNullOrWhiteSpace($env:DEVIN_PROJECT_DIR)) {
        return $env:DEVIN_PROJECT_DIR
    }
    return (Get-Location).Path
}

# --- Shape detection --------------------------------------------------------
# Pure parsing. Returns '' when the command is a single simple invocation, or a
# semicolon-joined description of every reason it is not.

# Executables that run another command string. Their argument is opaque from here, so the
# work inside it is never audited by either policy.
$script:NestedShellNames = @(
    'powershell', 'pwsh', 'cmd', 'command', 'bash', 'sh', 'zsh', 'ksh', 'dash', 'fish', 'wsl'
)

# Cmdlets that execute a string or launch a process. Invoke-Expression "a && b" parses as a
# single command with one constant-string argument: no operator tokens, no nested-shell
# executable, nothing else here would notice it.
$script:ExecutionCmdlets = @(
    'invoke-expression', 'iex', 'invoke-command', 'icm', 'start-process', 'saps', 'start',
    'start-job', 'start-threadjob', 'invoke-item', 'ii'
)

# Interpreters that accept a program on the command line. `python -c "..."` is arbitrary code
# in a single simple-looking command: no operators, no shell executable, no cmdlet.
#
# The rule is deliberately not "look for -c": that is exactly the game lost to `pwsh -c`
# abbreviating -Command. Instead, an interpreter is simple ONLY when invoked with a single
# positional argument and no options at all -- the ordinary `python script.py`. Everything
# else, including -c, -e, --eval, -m, and the bare REPL, routes through aikit without anyone
# needing to enumerate which flags carry code.
#
# The cost is that `python manage.py migrate` also routes, because it has two positionals. If
# that proves noisy, relaxing to "no options, any number of positionals" is a one-line change
# on the flag test below -- but it should be a deliberate one, since a second positional is
# how several interpreters take a program too.
$script:InlineInterpreters = @(
    'python', 'python3', 'py', 'node', 'nodejs', 'deno', 'bun', 'ruby', 'perl', 'php',
    'osascript', 'groovy', 'scala'
)

# Programs whose whole purpose is to run another program.
#
# Every check below resolves the FIRST command name, so one of these in front points all of
# them at the wrong thing: `env bash -c "a; b"` resolved to `env`, saw no shell and no
# operator, and passed as simple. One word defeated the entire AST-based detection.
#
# There is no attempt to look past the launcher at what it wraps -- that is another spelling
# game, and this policy has lost that game twice. A launcher means the real command is not the
# one being classified, which is reason enough to route it.
#
# The package runners are here rather than with the interpreters because `npx <package>` is
# not "an interpreter given a script": it fetches code chosen at run time and executes it, so
# the single-positional exemption that suits `python script.py` would be exactly wrong.
$script:CommandLaunchers = @(
    'env', 'nohup', 'xargs', 'timeout', 'nice', 'ionice', 'stdbuf', 'unbuffer', 'setsid',
    'flock', 'time', 'command', 'exec', 'watch', 'script', 'chroot', 'sudo', 'doas',
    'runuser', 'su', 'start', 'open',
    'npx', 'pnpx', 'bunx', 'uvx', 'pipx'
)

# The VALUE of everything after the command name, not its source text.
#
# Extent.Text keeps the quotes, so `python "-cimport os"` yielded the literal `"-cimport os"`
# -- which does not start with a dash, so the option test below missed it and the command was
# classified simple. Python and Node both accept that attached form, so the quoting alone was
# a complete bypass. Unwrapping constant strings to their value is what closes it.
function Get-CommandArgumentTexts {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)

    $texts = New-Object System.Collections.Generic.List[string]
    $elements = @($CommandAst.CommandElements)
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $element = $elements[$i]

        if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $texts.Add([string]$element.Value)
            continue
        }
        if ($element -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and
            @($element.NestedExpressions).Count -eq 0) {
            $texts.Add([string]$element.Value)
            continue
        }
        $texts.Add([string]$element.Extent.Text)
    }
    $texts.ToArray()
}

# The leaf of a resolved command name, lowercased and stripped of an executable suffix, so that
# "C:\Program Files\PowerShell\7\pwsh.exe" and "pwsh" compare equal. Returns '' when the
# name is dynamic and cannot be resolved at all.
function Get-CommandLeafName {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)

    $name = $CommandAst.GetCommandName()
    if ([string]::IsNullOrWhiteSpace($name)) {
        return ''
    }

    # PowerShell's module qualifier uses a backslash, and GetFileName does not treat that as
    # a separator off Windows. So on macOS and Linux
    # `Microsoft.PowerShell.Utility\Invoke-Expression` arrived whole, matched nothing, and was
    # classified simple -- while the same command was caught on Windows. Normalizing first
    # strips both the module qualifier and a Windows path, on every platform.
    $normalized = $name.Replace('\', '/')
    try {
        $leaf = [System.IO.Path]::GetFileName($normalized)
    } catch {
        $leaf = $normalized
    }
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        $leaf = $normalized
    }

    $leaf = $leaf.ToLowerInvariant()
    # Windows resolves several executable extensions from PATHEXT, so pwsh.cmd and git.bat
    # reach the same program as pwsh and git. Stripping only .exe left those spellings
    # comparing unequal to the names in the lists above.
    foreach ($extension in @('.exe', '.cmd', '.bat', '.com', '.ps1')) {
        if ($leaf.EndsWith($extension)) {
            $leaf = $leaf.Substring(0, $leaf.Length - $extension.Length)
            break
        }
    }
    return $leaf
}

function Get-CommandShapeReason {
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return ''
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput(
        $CommandLine,
        [ref]$tokens,
        [ref]$parseErrors
    )

    $reasonParts = New-Object System.Collections.Generic.List[string]

    # A command that will not parse cannot be shown to be simple, so it is treated
    # as compound rather than waved through.
    if (@($parseErrors).Count -gt 0) {
        $reasonParts.Add('the command could not be parsed')
    }

    $operatorTexts = @('|', '||', '&&', ';')
    $compoundTokens = @($tokens | Where-Object {
        $_.Text -in $operatorTexts -or $_.Kind.ToString() -eq 'NewLine'
    })
    if ($compoundTokens.Count -gt 0) {
        $tokenLabels = @($compoundTokens | ForEach-Object {
            if ($_.Kind.ToString() -eq 'NewLine') { 'newline' } else { $_.Text }
        } | Select-Object -Unique)
        $reasonParts.Add("shell operators: $($tokenLabels -join ', ')")
    }

    $compoundNodes = @($ast.FindAll({
        param($node)

        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -or
        $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -or
        $node -is [System.Management.Automation.Language.SubExpressionAst] -or
        $node -is [System.Management.Automation.Language.ParenExpressionAst] -or
        $node -is [System.Management.Automation.Language.ArrayExpressionAst] -or
        $node -is [System.Management.Automation.Language.RedirectionAst] -or
        $node -is [System.Management.Automation.Language.VariableExpressionAst]
    }, $true))

    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] }).Count -gt 0) {
        $reasonParts.Add('variable assignment')
    }
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }).Count -gt 0) {
        $reasonParts.Add('script block')
    }
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.SubExpressionAst] }).Count -gt 0) {
        $reasonParts.Add('subexpression')
    }
    # Bare parentheses run a command just as $( ) does -- Write-Output (Get-Content x)
    # invokes Get-Content. SubExpressionAst covers only the $( ) spelling, so without this
    # the parenthesized form was classified simple and reached the shell unaudited. The
    # VCS policy already refuses this shape; the two policies disagreed until now.
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.ParenExpressionAst] }).Count -gt 0) {
        $reasonParts.Add('parenthesized expression')
    }
    # @( ) runs a command exactly as $( ) and ( ) do. Catching the first two and not the
    # third left `Write-Output @(Get-Content secret.txt)` classified simple.
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.ArrayExpressionAst] }).Count -gt 0) {
        $reasonParts.Add('array subexpression')
    }
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.RedirectionAst] }).Count -gt 0) {
        $reasonParts.Add('redirection')
    }
    if (@($compoundNodes | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] }).Count -gt 0) {
        $reasonParts.Add('variable expansion')
    }

    $commandAsts = @($ast.FindAll({
        param($node)

        $node -is [System.Management.Automation.Language.CommandAst]
    }, $true))

    $topLevelStatements = @()
    if ($ast.EndBlock -and $ast.EndBlock.Statements) {
        $topLevelStatements = @($ast.EndBlock.Statements)
    }
    $simpleCommandShape = $topLevelStatements.Count -eq 1 -and
        $topLevelStatements[0] -is [System.Management.Automation.Language.PipelineAst] -and
        @($topLevelStatements[0].PipelineElements).Count -eq 1 -and
        $topLevelStatements[0].PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]
    if (-not $simpleCommandShape) {
        $reasonParts.Add('compound PowerShell syntax')
    }

    # PowerShell 7 represents a trailing & as a property of the pipeline, not as a separate
    # statement or an operator token -- so `npm install &` satisfied every check above and
    # classified as simple. A backgrounded command detaches: its output is never captured and
    # the work escapes the audit entirely, which is the opposite of routing it through a runner.
    foreach ($statement in $topLevelStatements) {
        if ($statement -is [System.Management.Automation.Language.PipelineAst] -and
            $statement.PSObject.Properties['Background'] -and
            $statement.Background) {
            $reasonParts.Add('background operator')
            break
        }
    }

    # Resolved from the AST rather than matched in text. Text matching could not keep up:
    # -c abbreviates -Command, shells accept their own options before it, and the executable
    # may be quoted or path-qualified. Any invocation of another shell is refused whatever
    # its arguments, because a shell's command string is not inspectable from out here.
    foreach ($commandAst in $commandAsts) {
        $leaf = Get-CommandLeafName $commandAst
        if ([string]::IsNullOrWhiteSpace($leaf)) {
            $reasonParts.Add('command name cannot be resolved')
            continue
        }
        if ($leaf -in $script:NestedShellNames) {
            $reasonParts.Add('nested shell command')
        }
        if ($leaf -in $script:ExecutionCmdlets) {
            $reasonParts.Add('command-executing cmdlet')
        }
        if ($leaf -in $script:CommandLaunchers) {
            $reasonParts.Add('command launcher')
        }
        if ($leaf -in $script:InlineInterpreters) {
            $arguments = @(Get-CommandArgumentTexts $commandAst)
            $options = @($arguments | Where-Object { $_.StartsWith('-') })
            if ($options.Count -gt 0 -or $arguments.Count -ne 1) {
                $reasonParts.Add('interpreter invoked with something other than a single script path')
            }
        }
    }

    if ($reasonParts.Count -eq 0) {
        return ''
    }
    return (@($reasonParts | Select-Object -Unique) -join '; ')
}

# --- Doctor interpretation --------------------------------------------------
# Pure interpretation of an `aikit doctor --json` result. Takes the exit code
# and raw output rather than running anything, so the corpus can drive every branch
# from captured fixtures.

# Strict mode makes a missing property a terminating error, and a doctor report from a
# newer or older aikit may omit fields. Absent is read as "not set" so an incomplete
# report degrades into a specific message rather than an unhandled exception.
function Get-DoctorField {
    param($Report, [string]$Name, $Default = $null)

    if ($Report -and $Report.PSObject.Properties[$Name]) {
        return $Report.$Name
    }
    return $Default
}

# Two doctor outcomes mean "there is no root here", and both have to say the same thing.
# Current aikit reports an unanchored directory in a successful report (root_source
# 'cwd_no_marker'); older aikit refused with a non-zero exit and blocked_repo_not_found.
function New-NoRootClassification {
    param(
        [Parameter(Mandatory = $true)][string]$ShapeReason,
        [string]$Location = ''
    )

    New-Classification $false "Blocked compound terminal command ($ShapeReason). No enclosing repository or initialized .aikit root was found from '$Location'. Do not choose a root or initialize aikit automatically. Stop and ask the user to select the intended folder. The user should run 'aikit init --require-repo' at a Git or Mercurial repository root, or 'aikit init --require-folder' in the chosen general folder, then retry."
}

function Get-AikitClassification {
    param(
        [Parameter(Mandatory = $true)][string]$ShapeReason,
        [Parameter(Mandatory = $true)][int]$DoctorExitCode,
        [string]$DoctorOutput = '',
        [string]$CommandCwd = ''
    )

    if ($DoctorExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($DoctorOutput)) {
        $doctor = $null
        try {
            $doctor = $DoctorOutput | ConvertFrom-Json
        } catch {
            return New-Classification $false "Blocked compound terminal command ($ShapeReason). aikit returned an unreadable or incomplete doctor report. Do not bypass the hook; report the failure to the user."
        }

        $root = [string](Get-DoctorField $doctor 'repo_root' '')
        $vcs = [string](Get-DoctorField $doctor 'vcs' '')
        if ([string]::IsNullOrWhiteSpace($root) -or $vcs -notin @('git', 'mercurial', 'none')) {
            return New-Classification $false "Blocked compound terminal command ($ShapeReason). aikit returned an unreadable or incomplete doctor report. Do not bypass the hook; report the failure to the user."
        }

        # A successful report is not evidence that a root exists. With no `.git`, `.hg` or
        # `.aikit` marker anywhere up the tree, doctor reports against the current directory
        # and says so with root_source 'cwd_no_marker' rather than failing -- so trusting
        # repo_root here would name a directory the user never chose as the aikit root.
        #
        # Tested for equality rather than as "anything but 'marker'", which would be the
        # fail-closed spelling but is wrong twice: an older aikit omits the field entirely,
        # and a later one may name a third kind of root. Both are anchored somewhere; only
        # this one value means the cwd was used as a fallback.
        if ([string](Get-DoctorField $doctor 'root_source' '') -eq 'cwd_no_marker') {
            return New-NoRootClassification -ShapeReason $ShapeReason -Location $root
        }

        if ([bool](Get-DoctorField $doctor 'ready' $false)) {
            # The write location and script language come from `aikit doctor --json`
            # (allowed_script_locations, runners) rather than being named here: a repository
            # may allow a different location, and the machine running the script may have no
            # PowerShell. Naming a path here would contradict the aikit-continue skill, which
            # reads them from doctor.
            return New-Classification $false "USE AIKIT NOW. Continue this turn; do not stop or ask the user to say continue. Working from root '$root', reuse the helper script named cascade-command in the first location 'aikit doctor --json' reports under allowed_script_locations, with the extension matching an available runner it reports. First write the blocked operations into that script, then run 'aikit script check <script> --json', and if accepted 'aikit script run <script> --json'. Read the captured output the envelope names, then resume the original task. Do not retry the raw command. Only use the lowest available cascade-command-N for overlapping execution; never create descriptive, timestamped, hashed, or task-specific names. The raw command was blocked because it used $ShapeReason."
        }

        $needsInitialization = -not [bool](Get-DoctorField $doctor 'aikit_dir_exists' $false) -or
            -not [bool](Get-DoctorField $doctor 'temp_dir_exists' $false) -or
            ($vcs -ne 'none' -and -not [bool](Get-DoctorField $doctor 'aikit_ignored' $false))
        if ($needsInitialization) {
            # `aikit init` is adaptive: it does the right thing in a repository and in a plain
            # folder. The --require-* flag is named anyway, so that init refuses rather than
            # silently producing folder-mode state in a directory the user believed was a repo.
            $initCommand = if ($vcs -eq 'none') { 'aikit init --require-folder' } else { 'aikit init --require-repo' }
            return New-Classification $false "Blocked compound terminal command ($ShapeReason). The applicable aikit root '$root' is not initialized or lacks required local setup (vcs: $vcs). Do not initialize it automatically. Stop and ask the user to run '$initCommand' from '$root', then retry after the user confirms initialization."
        }

        if (-not [bool](Get-DoctorField $doctor 'any_runner_available' $false)) {
            return New-Classification $false "Blocked compound terminal command ($ShapeReason). The aikit root '$root' exists, but no supported script runner is available. Re-running aikit initialization will not fix this. Stop and ask the user to install or configure an applicable runner, then rerun 'aikit doctor --json'."
        }

        $warnings = @(Get-DoctorField $doctor 'warnings' @()) -join '; '
        return New-Classification $false "Blocked compound terminal command ($ShapeReason). The aikit root '$root' is not ready for a reason that initialization may not fix. Do not initialize or bypass automatically. Report these doctor warnings to the user: $warnings"
    }

    if ($DoctorExitCode -ne 0 -and $DoctorOutput -notmatch 'blocked_repo_not_found') {
        return New-Classification $false "Blocked compound terminal command ($ShapeReason). 'aikit doctor --json' failed unexpectedly: $DoctorOutput. Do not run the command directly or initialize aikit automatically; report the discovery failure to the user."
    }

    New-NoRootClassification -ShapeReason $ShapeReason -Location $CommandCwd
}

# --- Composition ------------------------------------------------------------
# The only part that touches the outside world.

function Test-CommandLine {
    param(
        [string]$CommandLine,
        [string]$CommandCwd = ''
    )

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return New-Classification $true 'empty command line'
    }

    $shapeReason = Get-CommandShapeReason $CommandLine
    if ([string]::IsNullOrWhiteSpace($shapeReason)) {
        return New-Classification $true 'simple command'
    }

    if ([string]::IsNullOrWhiteSpace($CommandCwd)) {
        $CommandCwd = (Get-Location).Path
    }
    if (-not (Test-Path -LiteralPath $CommandCwd -PathType Container)) {
        return New-Classification $false "Blocked compound terminal command ($shapeReason). Its working directory is invalid. Do not run it directly and do not initialize aikit automatically. Ask the user to select the intended aikit root."
    }

    try {
        $null = Get-Command aikit -CommandType Application -ErrorAction Stop
    } catch {
        return New-Classification $false "Blocked compound terminal command ($shapeReason). The hook could not run 'aikit doctor --json'. Do not run the command directly or initialize aikit automatically; report the aikit discovery failure to the user."
    }

    # --cwd rather than Push-Location: aikit resolves the root from it directly, which is
    # what it exists for. Navigating the shell first is the step that breaks on quoting,
    # spaces and drive-relative paths, and a failure there looks like an aikit failure.
    $doctorOutput = ''
    $doctorExitCode = 0
    try {
        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $doctorLines = @(& aikit doctor --json --cwd $CommandCwd 2>&1)
            $doctorExitCode = $LASTEXITCODE
            $doctorOutput = ($doctorLines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }
    } catch {
        return New-Classification $false "Blocked compound terminal command ($shapeReason). The hook could not run 'aikit doctor --json'. Do not run the command directly or initialize aikit automatically; report the aikit discovery failure to the user."
    }

    Get-AikitClassification -ShapeReason $shapeReason -DoctorExitCode $doctorExitCode -DoctorOutput $doctorOutput -CommandCwd $CommandCwd
}

# --- Entry point ------------------------------------------------------------
# Skipped when dot-sourced with -AsModule, so a host can call Test-CommandLine
# directly instead of paying for a separate PowerShell for every command.

if (-not $AsModule) {
    $rawInput = [Console]::In.ReadToEnd()

    # No payload is no command to govern, which is distinct from a payload that cannot be
    # read. Only the latter fails closed.
    if ([string]::IsNullOrWhiteSpace($rawInput)) { exit 0 }

    $commandLine = ''
    $commandCwd = ''
    $isExecCall = $true
    try {
        $payload = $rawInput | ConvertFrom-Json
        if ($payload.PSObject.Properties['tool_name'] -and
            -not [string]::IsNullOrWhiteSpace([string]$payload.tool_name) -and
            [string]$payload.tool_name -ne 'exec') {
            $isExecCall = $false
        }
        $commandLine = Get-HookCommandLine $rawInput
        $commandCwd = Get-HookWorkingDirectory $rawInput
    } catch {
        [Console]::Error.WriteLine("Blocked terminal command because the aikit policy could not parse its input. Do not bypass the hook; report this hook failure to the user.")
        exit 2
    }

    if (-not $isExecCall) { exit 0 }

    # Reaching here means a command is being run. A payload that parsed but carried no
    # readable command is protocol drift, not evidence the command is safe. devin-wrapper.ps1
    # already fails closed on this; the policy has to do the same, because it is documented
    # as usable without the wrapper.
    if ([string]::IsNullOrWhiteSpace($commandLine)) {
        [Console]::Error.WriteLine("Blocked terminal command because the hook payload carried no readable command. This usually means the agent's hook payload format changed. Do not bypass the hook; ask the user to check it against the agent's current protocol.")
        exit 2
    }

    $verdict = Test-CommandLine -CommandLine $commandLine -CommandCwd $commandCwd
    if (-not $verdict.Allowed) {
        [Console]::Error.WriteLine($verdict.Reason)
        exit 2
    }
    exit 0
}
