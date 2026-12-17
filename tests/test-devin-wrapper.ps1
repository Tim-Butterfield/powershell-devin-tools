<#
.SYNOPSIS
Verifies devin-wrapper.ps1: payload handling, policy ordering, scope isolation, and failing closed.

.DESCRIPTION
The wrapper is the only component that cannot be tested in-process, because what it does is load policies and shell out a decision. Every case here runs it as a real child process.

Three of these cases exist for specific hazards rather than general coverage.

Scope isolation: both policies define Test-CommandLine. If the wrapper dot-sourced them into one scope, the second would silently replace the first and one guardrail would stop running with nothing to show for it. The case that expects a VCS refusal while both policies are loaded is what proves each policy is still reachable.

Ordering: enforce-vcs-readonly.ps1 must be evaluated first. The aikit policy answers a compound command by directing the agent to rewrite it into a script and run it through `aikit script run`, which the VCS policy declares out of scope -- so evaluating aikit first hands the agent a documented route around the read-only invariant. The cases assert both halves: a compound VCS write is refused outright, and a compound command with no VCS content still reaches aikit. A further case asserts that the wrapper refuses an unsafe order outright, since config.json cannot carry a comment saying the order matters.

Failing closed: a missing policy must block. The previous wrapper exited 0, silently permitting everything the missing policy governed.

.PARAMETER WrapperPath
Path to devin-wrapper.ps1. Defaults to ../hooks/devin-wrapper.ps1, relative to this script.

.PARAMETER Quiet
Suppress per-case progress lines and print only the summary.

.PARAMETER TimeoutSeconds
Per-case limit before the wrapper process is killed. Defaults to 30, since a compound command consults aikit.

.PARAMETER Filter
Run only cases whose name contains this substring.

.OUTPUTS
One line per failing case plus a summary. Exit code 0 when every case matches, 1 otherwise.
#>

[CmdletBinding()]
param(
    [string]$WrapperPath = '',
    [switch]$Quiet,
    [int]$TimeoutSeconds = 30,
    [string]$Filter = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDirectory = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDirectory)) {
    $scriptDirectory = (Get-Location).Path
}
$repositoryRoot = Split-Path -Parent $scriptDirectory
$hooksDirectory = Join-Path $repositoryRoot 'hooks'

if ([string]::IsNullOrWhiteSpace($WrapperPath)) {
    $WrapperPath = Join-Path $hooksDirectory 'devin-wrapper.ps1'
}
if (-not (Test-Path -LiteralPath $WrapperPath -PathType Leaf)) {
    throw "Wrapper not found at '$WrapperPath'."
}

$hostExecutable = (Get-Process -Id $PID).Path
$bothPolicies = 'enforce-vcs-readonly.ps1,enforce-aikit.ps1'

function New-WrapperCase {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Payload,
        [Parameter(Mandatory = $true)][ValidateSet('allow', 'block')][string]$Expect,
        [string]$Policies = $bothPolicies,
        [string]$ExpectMatch = '',
        [string]$Note = ''
    )

    [pscustomobject]@{
        Name = $Name
        Payload = $Payload
        Expect = $Expect
        Policies = $Policies
        ExpectMatch = $ExpectMatch
        Note = $Note
    }
}

$cases = @(
    New-WrapperCase 'simple non-vcs command is allowed' `
        '{"tool_name":"exec","tool_input":{"command":"npm install"}}' 'allow'

    New-WrapperCase 'simple vcs read is allowed' `
        '{"tool_name":"exec","tool_input":{"command":"git status"}}' 'allow'

    New-WrapperCase 'vcs write is refused while both policies are loaded' `
        '{"tool_name":"exec","tool_input":{"command":"git commit -m x"}}' 'block' `
        -ExpectMatch 'VCS COMMAND BLOCKED' `
        -Note 'proves the second dot-source did not replace the first policy Test-CommandLine'

    New-WrapperCase 'compound command routes to aikit' `
        '{"tool_name":"exec","tool_input":{"command":"npm install && dotnet build"}}' 'block' `
        -ExpectMatch 'aikit' `
        -Note 'shape rejection belongs to the aikit policy'

    New-WrapperCase 'a compound VCS write is refused, not routed to aikit' `
        '{"tool_name":"exec","tool_input":{"command":"git status && git commit -m x"}}' 'block' `
        -ExpectMatch 'VCS COMMAND BLOCKED' `
        -Note 'aikit-first would answer this with instructions ending in the commit being made, because aikit script run is outside the VCS policy'

    New-WrapperCase 'a compound command with no VCS content still routes to aikit' `
        '{"tool_name":"exec","tool_input":{"command":"npm install && dotnet build"}}' 'block' `
        -ExpectMatch 'aikit' `
        -Note 'the ordering swap must not cost the routing behaviour for everything else'

    New-WrapperCase 'cascade payload shape is understood' `
        '{"tool_info":{"command_line":"git push origin main"}}' 'block' `
        -ExpectMatch 'VCS COMMAND BLOCKED' `
        -Note 'no tool_name is present, so the exec check must not reject the payload'

    New-WrapperCase 'non-exec tool call is ignored' `
        '{"tool_name":"read_file","tool_input":{"command":"git commit -m x"}}' 'allow' `
        -Note 'the wrapper governs terminal commands only'

    New-WrapperCase 'empty payload is allowed' '' 'allow' `
        -Note 'no payload is no command; distinct from a payload that cannot be read'

    New-WrapperCase 'exec payload with no command field fails closed' `
        '{"tool_name":"exec","tool_input":{}}' 'block' `
        -ExpectMatch 'no readable command' `
        -Note 'protocol drift such as renaming command to cmd would otherwise retire both policies silently'

    New-WrapperCase 'exec payload with a null command fails closed' `
        '{"tool_name":"exec","tool_input":{"command":null}}' 'block' `
        -ExpectMatch 'no readable command'

    New-WrapperCase 'exec payload with a non-string command fails closed' `
        '{"tool_name":"exec","tool_input":{"command":["git","push"]}}' 'block' `
        -ExpectMatch 'no readable command' `
        -Note 'an array would otherwise stringify into something no policy was written against'

    New-WrapperCase 'exec payload with a blank command fails closed' `
        '{"tool_name":"exec","tool_input":{"command":"   "}}' 'block' `
        -ExpectMatch 'no readable command'

    New-WrapperCase 'cascade cwd reaches the policy' `
        '{"tool_info":{"command_line":"npm install && dotnet build","cwd":"/definitely/not/a/real/directory"}}' 'block' `
        -ExpectMatch 'working directory is invalid' `
        -Note 'the aikit policy only reports an invalid directory if the payload cwd was actually passed through'

    New-WrapperCase 'unparseable payload fails closed' `
        '{"tool_input":{"command":"git push"' 'block' `
        -ExpectMatch 'refused rather than permitted' `
        -Note 'a payload that cannot be read is not evidence the command is safe'

    New-WrapperCase 'a JSON null payload fails closed' `
        'null' 'block' `
        -ExpectMatch 'no readable command' `
        -Note 'previously an uncaught StrictMode error: exit 1, which the agent logs without blocking, leaving only its permission rules'

    New-WrapperCase 'a JSON number payload fails closed' `
        '42' 'block' `
        -ExpectMatch 'no readable command'

    New-WrapperCase 'a JSON array payload fails closed' `
        '[1,2]' 'block' `
        -ExpectMatch 'no readable command'

    New-WrapperCase 'a one-element array is not unwrapped into a payload' `
        '[{"tool_name":"read_file","tool_input":{"command":"git commit -m x"}}]' 'block' `
        -ExpectMatch 'no readable command' `
        -Note 'ConvertFrom-Json unwraps a one-element array by default, which made this an allowed non-exec call'

    New-WrapperCase 'missing policy fails closed' `
        '{"tool_name":"exec","tool_input":{"command":"npm install"}}' 'block' `
        -Policies 'enforce-aikit.ps1,does-not-exist.ps1' `
        -ExpectMatch 'was not found' `
        -Note 'the previous wrapper exited 0 here, silently dropping a guardrail'

    New-WrapperCase 'an unsafe policy order is refused' `
        '{"tool_name":"exec","tool_input":{"command":"npm install"}}' 'block' `
        -Policies 'enforce-aikit.ps1,enforce-vcs-readonly.ps1' `
        -ExpectMatch 'Policy order is unsafe' `
        -Note 'config.json cannot carry a comment saying the order matters, so the wrapper enforces it'

    New-WrapperCase 'an unsafe order is refused even for a command both policies would allow' `
        '{"tool_name":"exec","tool_input":{"command":"git status"}}' 'block' `
        -Policies 'enforce-aikit.ps1,enforce-vcs-readonly.ps1' `
        -ExpectMatch 'Policy order is unsafe' `
        -Note 'a misordered pair is a misconfiguration whatever the command was, so the check must not depend on the verdict'

    New-WrapperCase 'an unsafe order is caught through a path-qualified spelling' `
        '{"tool_name":"exec","tool_input":{"command":"npm install"}}' 'block' `
        -Policies './enforce-aikit.ps1,./enforce-vcs-readonly.ps1' `
        -ExpectMatch 'Policy order is unsafe' `
        -Note 'exact string comparison let ./ and backslash spellings slip past the guard entirely'

    # No case-variant spelling case here on purpose: it would resolve on Windows and macOS
    # and fail on a case-sensitive filesystem, where the missing-policy check fires first
    # with a different message. Get-PolicyKey still lowercases, for Windows configs.

    New-WrapperCase 'a single policy carrying a constraint is fine on its own' `
        '{"tool_name":"exec","tool_input":{"command":"npm install"}}' 'allow' `
        -Policies 'enforce-aikit.ps1' `
        -Note 'the constraint only bites when the named policy is actually listed later'

    New-WrapperCase 'single policy still works' `
        '{"tool_name":"exec","tool_input":{"command":"git commit -m x"}}' 'block' `
        -Policies 'enforce-vcs-readonly.ps1' `
        -ExpectMatch 'VCS COMMAND BLOCKED' `
        -Note 'the one-policy-per-entry configuration must keep working'
)

if ($Filter) {
    $cases = @($cases | Where-Object { $_.Name -like "*$Filter*" })
    if ($cases.Count -eq 0) {
        throw "No cases matched filter '$Filter'."
    }
}

$failures = New-Object System.Collections.Generic.List[string]
$mismatchCount = 0
$startedAt = Get-Date
$caseNumber = 0

foreach ($case in $cases) {
    $caseNumber++
    if (-not $Quiet) {
        Write-Host ("[{0,2}/{1}] {2} ... " -f $caseNumber, $cases.Count, $case.Name) -NoNewline
    }

    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $WrapperPath + '" -Script ' + $case.Policies

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $hostExecutable
    $startInfo.Arguments = $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WorkingDirectory = $repositoryRoot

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

    $combined = (([string]$standardOutput) + ([string]$standardError)).Trim()
    $actual = if ($exitCode -eq 0) {
        'allow'
    } elseif ($exitCode -eq 2) {
        'block'
    } elseif ($exitCode -eq -1) {
        "timeout after $TimeoutSeconds s"
    } else {
        "exit:$exitCode"
    }

    $problems = New-Object System.Collections.Generic.List[string]
    if ($actual -ne $case.Expect) {
        $problems.Add("expected $($case.Expect), got $actual")
    }

    if ($case.Expect -eq 'block' -and $actual -eq 'block') {
        # A block must be a well-formed decision object, since that is the only thing
        # Devin reads. An exit code alone would be invisible to it.
        $decision = $null
        try {
            $decision = ConvertFrom-Json -InputObject ([string]$standardOutput).Trim() -NoEnumerate
        } catch {
            $problems.Add('stdout was not valid JSON')
        }
        # Anything but a JSON object is not a decision: empty stdout parses to nothing rather
        # than throwing, a scalar such as `false` has no fields to check, and -NoEnumerate keeps
        # a one-element array from being unwrapped into the object inside it.
        if ($problems.Count -eq 0 -and $decision -isnot [System.Management.Automation.PSCustomObject]) {
            $problems.Add('stdout carried no decision object')
            $decision = $null
        }
        if ($decision) {
            if (-not $decision.PSObject.Properties['decision'] -or [string]$decision.decision -ne 'block') {
                $problems.Add("decision field was not 'block'")
            }
            if (-not $decision.PSObject.Properties['reason'] -or [string]::IsNullOrWhiteSpace([string]$decision.reason)) {
                $problems.Add('reason field was empty')
            } elseif ($case.ExpectMatch -and ([string]$decision.reason) -notlike "*$($case.ExpectMatch)*") {
                $problems.Add("reason did not contain '$($case.ExpectMatch)'")
            }
        }
    }

    if ($case.Expect -eq 'allow' -and -not [string]::IsNullOrWhiteSpace($combined)) {
        $problems.Add('an allowed command produced output')
    }

    if ($problems.Count -eq 0) {
        if (-not $Quiet) { Write-Host 'PASS' -ForegroundColor Green }
    } else {
        if (-not $Quiet) { Write-Host "FAIL ($($problems -join '; '))" -ForegroundColor Red }
        $mismatchCount++
        $detail = "  $($case.Name)`n      $($problems -join "`n      ")"
        if ($case.Note) { $detail = "$detail`n      note: $($case.Note)" }
        if ($combined) { $detail = "$detail`n      wrapper said: $combined" }
        $failures.Add($detail)
    }
}

$elapsed = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)

Write-Host ''
if ($mismatchCount -eq 0) {
    Write-Host "PASS: all $($cases.Count) cases matched in ${elapsed}s." -ForegroundColor Green
    exit 0
}

Write-Host "FAIL: $mismatchCount mismatch(es) out of $($cases.Count) cases in ${elapsed}s." -ForegroundColor Red
$failures | ForEach-Object { Write-Host $_ -ForegroundColor Red }
exit 1
