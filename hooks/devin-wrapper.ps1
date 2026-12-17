<#
.SYNOPSIS
Adapts Devin Local's PreToolUse hook protocol to the enforce-*.ps1 policy scripts and evaluates them in-process.

.DESCRIPTION
Devin Local and the policy scripts speak different protocols. Devin sends a payload carrying `tool_name` and `tool_input.command`, and expects a JSON object on standard output naming its decision. The enforce-*.ps1 scripts answer with a classification object when dot-sourced, or an exit code when run standalone.

This wrapper sits between them. It reads Devin's payload, ignores anything that is not an `exec` tool call, dot-sources each named policy with -AsModule, and calls Test-CommandLine in-process. Policies are evaluated in the order given and the first block wins.

List enforce-vcs-readonly.ps1 FIRST. The aikit policy answers a compound command by directing the agent to rewrite it into a script and run it through `aikit script run`, which the VCS policy declares out of scope. Evaluating aikit first therefore hands the agent a documented route around the read-only invariant: `git status && git commit -m x` would be answered with instructions that end in the commit being made. With the VCS policy first, a compound command carrying a write is refused outright and never receives routing guidance, while a compound command with no VCS content still falls through to aikit as intended.

That ordering is enforced, not merely documented. A policy may declare `$PolicyMustNotPrecede` naming policies it must never run before; the wrapper reads the declaration when it loads the policy and refuses the command if the list is misordered. The constraint lives with the policy that creates the hazard, so this wrapper needs no knowledge of either one. It is enforced in code because config.json is JSON and cannot carry a comment saying the order matters, and because a misordered pair fails silently otherwise: both hooks still run, every message still reads correctly, and only the routing is wrong.

Each policy is loaded inside its own script block scope. Both policies define Test-CommandLine, and dot-sourcing them into one scope would silently leave only the last one callable.

Evaluating in-process is why a single PreToolUse entry can carry both policies: one PowerShell start per command instead of one per policy plus one per wrapper.

.PARAMETER Script
File names of the policies to run, in evaluation order, resolved relative to this wrapper's own directory.

.INPUTS
A hook JSON object on standard input. Reads `tool_name` and `tool_input.command`. The working directory comes from the DEVIN_PROJECT_DIR environment variable, falling back to the wrapper's own working directory.

.OUTPUTS
Nothing on standard output when the command is allowed. A blocked command emits a compact JSON decision object carrying the policy's own wording, so the agent reads the specific refusal rather than a generic one.

.NOTES
Exit code 0 allows the command; exit code 2 blocks it.

This wrapper fails closed. A policy that is missing, unreadable, or throws while loading blocks the command instead of permitting it, and so does any other error the wrapper did not anticipate. The earlier behaviour was to exit 0, which silently permitted everything a renamed or lost policy governed. The cost of failing closed is that a bad path in config.json blocks every command until it is corrected; that is deliberate, because the alternative is a guardrail that disappears without a signal.

Requires PowerShell 7. Register the hook with an absolute path to pwsh.exe: pwsh is not present by default on Windows, and a hook whose interpreter cannot be found does not run.
#>

[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Run')]
    [string[]]$Script,

    [Parameter(Mandatory = $true, ParameterSetName = 'Version')]
    [switch]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Last line of defence. Under StrictMode with Stop, an error nothing catches ends the script
# with exit code 1, and the agent treats any exit code other than 0 and 2 as "logged but
# doesn't block". A JSON payload of `null` did exactly that. A trap covers the whole script
# scope, so an unforeseen error refuses the command instead of silently permitting it. It is
# self-contained on purpose: it must work even if the error happens before any function below
# has been defined.
trap {
    $trapReason = "A policy hook failed unexpectedly, so the command was refused rather than permitted unchecked: $($_.Exception.Message) Do not bypass the hook; report this hook failure to the user."
    [Console]::Out.WriteLine((@{ decision = 'block'; reason = $trapReason } | ConvertTo-Json -Compress))
    exit 2
}

# Deployed by being copied, so the file has to be able to say what it is. -Version needs its
# own parameter set because -Script is mandatory for a real run.
$script:ToolVersion = '1.0.1'

if ($PSCmdlet.ParameterSetName -eq 'Version') {
    Write-Output "devin-wrapper.ps1 $script:ToolVersion"
    exit 0
}

$hookDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Policies are compared by lowercased leaf name. The order check used exact string equality,
# so "./enforce-vcs-readonly.ps1", "hooks\enforce-vcs-readonly.ps1" and a capitalised spelling
# all failed to match the declared name -- and a guard that silently does not fire is worse
# than no guard, because it reads as protection.
function Get-PolicyKey {
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return ''
    }

    # Normalize Windows separators by hand: on Unix, GetFileName does not treat \ as one.
    $normalized = $Name.Replace('\', '/')
    try {
        $leaf = [System.IO.Path]::GetFileName($normalized)
    } catch {
        $leaf = $normalized
    }
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        $leaf = $normalized
    }
    return $leaf.ToLowerInvariant()
}

function Write-BlockDecision {
    param([string]$Reason)

    $text = if ([string]::IsNullOrWhiteSpace($Reason)) { 'blocked by policy' } else { $Reason.Trim() }
    Write-Output (@{ decision = 'block'; reason = $text } | ConvertTo-Json -Compress)
    exit 2
}

$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }

try {
    # -NoEnumerate keeps a top-level array as an array. Without it, ConvertFrom-Json unwraps a
    # one-element array into the object inside, so `[{...}]` would be read as a payload.
    $payload = ConvertFrom-Json -InputObject $raw -NoEnumerate
} catch {
    Write-BlockDecision "A policy hook could not parse its input, so the command was refused rather than permitted unchecked. Do not bypass the hook; report this hook failure to the user."
}

# A payload is a JSON object. Valid JSON that is anything else (`null`, a number, a string, a
# boolean, an array of any length) carries no command, so it is refused here. `null` in
# particular has no PSObject to inspect and used to crash the script.
if ($payload -isnot [System.Management.Automation.PSCustomObject]) {
    Write-BlockDecision "The hook payload carried no readable command, so the command was refused rather than permitted unchecked. This usually means the agent's hook payload format changed. Ask the user to check the hook against the agent's current protocol."
}

# Cascade payloads carry no tool_name; only skip when a tool_name is present and is
# something other than an exec call.
if ($payload.PSObject.Properties['tool_name'] -and
    -not [string]::IsNullOrWhiteSpace([string]$payload.tool_name) -and
    [string]$payload.tool_name -ne 'exec') {
    exit 0
}

$command = $null
if ($payload.PSObject.Properties['tool_input'] -and
    $payload.tool_input -and
    $payload.tool_input.PSObject.Properties['command']) {
    $command = $payload.tool_input.command
} elseif ($payload.PSObject.Properties['tool_info'] -and
    $payload.tool_info -and
    $payload.tool_info.PSObject.Properties['command_line']) {
    $command = $payload.tool_info.command_line
}

# Reaching here means the payload was not identified as a non-exec tool call, so a command
# is being run. A missing, null, non-string, or blank command field is protocol drift, not
# evidence that the command is safe -- renaming tool_input.command would otherwise retire
# both policies silently. Truly empty stdin was already allowed above.
if ($null -eq $command -or $command -isnot [string] -or [string]::IsNullOrWhiteSpace($command)) {
    Write-BlockDecision "The hook payload carried no readable command, so the command was refused rather than permitted unchecked. This usually means the agent's hook payload format changed. Ask the user to check the hook against the agent's current protocol."
}
$command = [string]$command

# The Cascade payload carries its own working directory. Preferring it matters because the
# aikit policy runs `aikit doctor` there: the wrong directory yields routing guidance
# for the wrong repository.
$cwd = ''
if ($payload.PSObject.Properties['tool_info'] -and
    $payload.tool_info -and
    $payload.tool_info.PSObject.Properties['cwd']) {
    $cwd = [string]$payload.tool_info.cwd
}
if ([string]::IsNullOrWhiteSpace($cwd)) { $cwd = $env:DEVIN_PROJECT_DIR }
if ([string]::IsNullOrWhiteSpace($cwd)) { $cwd = (Get-Location).Path }

# Arguments after -File reach the script as literal strings, so a config entry written as
# "-Script a.ps1,b.ps1" arrives as one element containing a comma rather than two names.
# Splitting here accepts both that form and a real array passed from PowerShell.
$policyNames = @(
    $Script |
        ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
if ($policyNames.Count -eq 0) {
    Write-BlockDecision "No policy was named, so the command was refused rather than permitted unchecked. Check the -Script argument in config.json."
}

# A property of the configuration, not of any one iteration.
$policyKeys = @($policyNames | ForEach-Object { Get-PolicyKey $_ })

for ($index = 0; $index -lt $policyNames.Count; $index++) {
    $policyName = $policyNames[$index]
    $policyPath = Join-Path $hookDir $policyName

    if (-not (Test-Path -LiteralPath $policyPath -PathType Leaf)) {
        Write-BlockDecision "Policy '$policyName' was not found at '$policyPath', so the command was refused rather than permitted unchecked. A missing policy is a guardrail that has stopped existing. Ask the user to restore the file or correct the hook path in config.json."
    }

    try {
        $loaded = & {
            param($PolicyPath, $CommandLine, $CommandCwd)

            . $PolicyPath -AsModule

            # A policy may declare policies it must never be evaluated before. Read from the
            # block's own scope, which is where dot-sourcing puts it.
            $constraint = @()
            $declared = Get-Variable -Name 'PolicyMustNotPrecede' -Scope 0 -ErrorAction SilentlyContinue
            if ($declared -and $declared.Value) {
                $constraint = @($declared.Value)
            }

            [pscustomobject]@{
                MustNotPrecede = $constraint
                Verdict = (Test-CommandLine -CommandLine $CommandLine -CommandCwd $CommandCwd)
            }
        } $policyPath $command $cwd
    } catch {
        Write-BlockDecision "Policy '$policyName' failed to load or evaluate, so the command was refused rather than permitted unchecked: $($_.Exception.Message) Ask the user to check the policy file."
    }

    # Ordering is load-bearing and config.json cannot carry a comment explaining that, so the
    # invariant is enforced here rather than merely documented. Checked before the verdict is
    # used: a misordered pair is a misconfiguration whatever this particular command was.
    foreach ($mustFollow in $loaded.MustNotPrecede) {
        $followIndex = [array]::IndexOf([string[]]$policyKeys, (Get-PolicyKey ([string]$mustFollow)))
        if ($followIndex -gt $index) {
            Write-BlockDecision "Policy order is unsafe: '$policyName' is evaluated before '$mustFollow', and the command was refused rather than permitted unchecked. '$policyName' answers some commands with instructions that '$mustFollow' would have refused, so evaluating it first routes those commands around that policy. Ask the user to list '$mustFollow' before '$policyName' in the -Script argument in config.json."
        }
    }

    $verdict = $loaded.Verdict
    if ($null -eq $verdict -or -not $verdict.PSObject.Properties['Allowed']) {
        Write-BlockDecision "Policy '$policyName' returned no verdict, so the command was refused rather than permitted unchecked. Ask the user to check the policy file."
    }

    if (-not $verdict.Allowed) {
        Write-BlockDecision $verdict.Reason
    }
}

exit 0
