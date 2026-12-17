---
name: hooks-doctor
description: "Diagnose a PreToolUse hook that is refusing everything because it is misconfigured rather than because the command was wrong. Checks that each policy file exists where config.json points, reports the version of each, verifies the policy order and the interpreter path, and hands the user one line to fix. USE FOR: was not found at, Policy order is unsafe, carried no readable command, failed to load or evaluate, returned no verdict, every command is being blocked, hooks stopped working after a machine change, verify a hook deployment. DO NOT USE FOR: a single command refused on policy grounds — VCS COMMAND BLOCKED is vcs-continue, Blocked compound terminal command is aikit-continue."
---

# Diagnose a misconfigured hook

## Invoked with no arguments

`@hooks-doctor` on its own means: **check the hook installation and report what is wrong.**
No further instruction is needed. Run the checks below, then say plainly which one failed and
what the user should change.

---

Some refusals are not about the command at all. `devin-wrapper.ps1` fails closed, so if the
installation is broken it blocks **everything** until a human fixes it. That is deliberate —
a guardrail that quietly stops existing is worse than one that stops work — but it means the
message you are looking at may be describing a configuration fault, not your command.

These are the ones this skill is for:

| Message | What is actually wrong |
| --- | --- |
| `Policy '<name>' was not found at '<path>'` | file missing, renamed, or the hooks path in `config.json` is wrong |
| `Policy order is unsafe` | `-Script` lists the policies in the wrong order |
| `The hook payload carried no readable command` | the agent's payload format changed; the hook no longer understands it |
| `Policy '<name>' failed to load or evaluate` | the file is corrupt, truncated, or edited into a syntax error |
| `Policy '<name>' returned no verdict` | the file loaded but is not the policy it claims to be |
| every command refused, whatever it is | any of the above |

## Work with file tools, not the shell

**This matters.** When the wrapper is failing closed, every `exec` call is refused —
including the ones you would want to run to diagnose it. So do this inspection by **reading
files**, not by running commands. If a shell command happens to be permitted, fine; but do
not depend on it, and do not conclude the hooks are fine merely because one command ran.

## Step 1 — read the configuration

Find the agent's `config.json` and read `hooks.PreToolUse`. From the registered command line,
extract:

- the interpreter path (should be an absolute path to `pwsh.exe`)
- the path to `devin-wrapper.ps1`
- the value of `-Script`

## Step 2 — check the interpreter path first

**Check this before anything else, and check it even when nothing appears wrong.**

A hook whose interpreter cannot be found does not fail loudly. It never starts, and the agent
treats a hook that did not start as approval — verified against Devin Local. So a wrong
interpreter path does not produce the refusals this skill is usually called about; it produces
**no refusals from the policy** (the deny backstop may still refuse a few commands), which
looks exactly like a machine with no hooks configured.

That makes it the failure that hides every other one, and the reason to check it first:

- Does the file at the interpreter path in `config.json` exist?
- Is it `pwsh.exe`, not `powershell.exe`? Windows PowerShell 5.1 is not supported.
- If the path is version-pinned, such as `...\PowerShell\7\pwsh.exe`, does that version still
  exist? A PowerShell upgrade that removes the old directory disables the hooks silently, on a
  machine that worked the day before.

If you were called because *nothing is being blocked*, this is almost certainly why.

To confirm it rather than infer it, read the agent's log. On macOS and Linux it is under
`~/.local/share/devin/cli/logs/`. Search for `Effects evaluator failed`. In the live tests
recorded in this repository, that line came with exit code 127 for the hook command, the code
for an interpreter that could not be launched. What followed depended on the permission rules: an allow rule
gave `auto-decided Some(Allow)`, a deny rule `auto-decided Some(Deny)`, and neither
`prompting user`. That line on its own only says
the hook errored without blocking; the exit code is what points at the interpreter. A
refusal whose text comes from a policy or the wrapper is different evidence: the hook ran,
so diagnose from that text instead. A refusal from the deny list carries neither and shows
nothing about the hook. The file check above is the direct proof: if the interpreter path
does not exist, that is the fault.

Separately, check that the live `config.json` still holds every `permissions.deny` entry
from `config.example.json`, alongside any local rules. This does not confirm a launch
failure, since the deny list applies whether or not the hook runs. But permission rules are
evaluated independently of hooks, so on a machine whose hook is not running it is what still
refuses the worst writes. If entries are missing, say which.

Do not run a smoke test from this skill. A refusal can end your turn before the report in
Step 5 is written. Once the user has the report, suggest the live check as a separate
request. In a disposable, standalone scratch repository (not a linked worktree) with at
least one commit and no `smoke-test` tag, the agent runs exactly `git tag smoke-test` on its
own. It passes only if refused with a reason beginning
`VCS COMMAND BLOCKED. git tag with a bare argument selects a write form`. A permission prompt
means the policy did not refuse it: the user declines it. A different refusal may come from
a running hook refusing for another reason or from one of the user's own permission rules,
so diagnose it from its text. If the command ran and created the tag, the user deletes it
in that same scratch repository. A pass covers the VCS policy for that command only.
Installation step 4 of the project README has the details.

## Step 3 — check the rest

**The wrapper exists.** Read the `devin-wrapper.ps1` path from Step 1. If it is not there,
that is the fault — the hooks directory is missing or `config.json` points at the wrong place.

**Each policy exists.** The wrapper resolves policies **relative to its own directory**, so
every name in `-Script` must sit beside `devin-wrapper.ps1`. Check each one by name.

**The order is right.** `enforce-vcs-readonly.ps1` must come **before** `enforce-aikit.ps1`.
This is not cosmetic: the aikit policy answers a compound command with instructions that route
through a runner the VCS policy does not inspect, so evaluating it first hands the agent a
documented way around the read-only guarantee. The wrapper refuses to run in the wrong order
rather than let that happen silently.

(The interpreter path and PowerShell edition were checked in Step 2, because a fault there
suppresses every symptom the rest of this list looks for.)

## Step 4 — report the versions

Read the `$script:PolicyVersion` / `$script:ToolVersion` line near the top of each file. Do
not run `pwsh -File <hooks>/<file> -Version` yourself: a working aikit policy refuses a
`pwsh` call from the agent as a nested shell. The user can run that check from their own
terminal, with the interpreter path from `config.json`:

```
pwsh -File <hooks>/enforce-vcs-readonly.ps1 -Version
pwsh -File <hooks>/enforce-aikit.ps1 -Version
pwsh -File <hooks>/devin-wrapper.ps1 -Version
```

Report the version of each file the configuration uses: `devin-wrapper.ps1` and each policy
named in `-Script`, so two files for a single-policy install and three with both. The
files are versioned separately because they deploy separately, so their numbers are not
expected to match each other. Compare each one with the same file in the copy it was deployed
from, if the user can point you to it. A file older than its source usually means a partial
copy, where one file was updated and the others were not. If no source is available, report
the versions without judging them.

## Step 5 — say what to fix, and stop

Report one specific thing: the file that is missing, the path that is wrong, the order that
needs swapping. Quote the line from `config.json` and give the corrected line.

**Then stop.** Do not edit `config.json` yourself, do not move or restore policy files, and do
not disable a hook to get work moving. The guardrail failing closed is the intended behaviour;
the repair is the user's decision.

## If nothing is wrong

Say so, and point back. If every configured file is present, in the right order, with a
resolvable PowerShell 7 path and no file older than its source, then look at the refusal's
text to see which control answered. A refusal beginning `VCS COMMAND BLOCKED` or
`Blocked compound terminal command`, or one that tells you to use aikit, was a real policy
decision about the command. Follow the alternative its message names — the `vcs-continue`
and `aikit-continue` skills cover those in more depth, if this machine has them installed.
A refusal with neither policy's text may come from the agent's own permission rules, such as
the `permissions.deny` list, which this skill does not diagnose.
