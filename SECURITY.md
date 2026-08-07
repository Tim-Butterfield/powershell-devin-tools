# Security

## What this is, and what it is not

These hooks are a **guardrail**, not a security boundary. They exist so that an AI coding
agent's mistakes stay cheap to undo — so that an unwanted change is always a plain "Undo
Changes" on a file rather than a repository repair.

They are not designed to withstand an adversary who controls the command string. A policy
that reads command text can always be defeated by an attacker with enough freedom over that
text; what it can do is stop an agent that is confused, over-eager, or following a bad plan.

Read that as scope, not as a disclaimer. It is what decides which reports are useful.

## In scope

A **bypass** is a real finding, and the most valuable kind of report:

- A command that changes what a restore would produce, and is allowed.
- A spelling of an already-refused command that is allowed — an abbreviation, an attached
  value, a quoted option, a path-qualified or wrapper executable, a different extension.
- A compound or nested command that classifies as simple.
- Any path that makes a policy fail **open** — a payload shape, a malformed input, a missing
  file, a load error.

Every one of those categories has produced a real defect in this project. They are not
theoretical.

Platform-specific bypasses count. Several past findings only reproduced on macOS or Linux
because a path separator behaves differently there.

## Know this before relying on it

**A hook that cannot start does not block.** Tested against Devin Local: with the configured
`pwsh.exe` path pointing at a file that does not exist, the hook exits 127, the agent logs
`Effects evaluator failed` and auto-decides Allow, and a refused command runs.

This is the documented contract, not a defect. Devin treats hook exit codes as `0` success,
`2` block, and anything else as "error — logged but doesn't block". So **these policies cannot
defend against their own non-execution**, and no change here can alter that.

What does survive is the permission system, which is evaluated independently of hooks and
checks deny rules first. `config.example.json` ships a narrowing-only `permissions.deny` list
for that reason; keep it. It is coarse where the hooks are precise, and that is the point —
it only has to hold when they are missing.

Detect it by testing (`git commit -m test` must be refused) or after the fact in the agent's
logs, under `~/.local/share/devin/cli/logs/`, searching for `Effects evaluator failed`.

Re-test after any PowerShell upgrade — a version-pinned interpreter path stops existing when
that version does — and after any agent upgrade, since the behaviour belongs to the agent.

## Out of scope

- "An attacker who can already run arbitrary commands can defeat it." Yes — see above.
- Weaknesses in Git, Mercurial, PowerShell, or the agent itself.
- The absence of sandboxing. `aikit script run` is an audited runner, not a sandbox, and the
  README says so.
- A refused command that you would have preferred to allow. That is a policy question rather
  than a vulnerability — but it is still worth reporting, and the issue template covers it.
  Reads are meant to be generous, and a wrongly refused one makes an agent hunt for a spelling
  that gets through. At least one such report has already corrected the policy.

## Reporting

Open a GitHub issue. There is no private disclosure process, and given the scope above that
is deliberate: a bypass here is not a secret worth embargoing, and a public report gets the
regression case written faster.

Please include:

- The **exact command line**, quoted as the agent would send it.
- The **verdict you got** and the **verdict you expected**.
- Your platform and `pwsh --version`, if the behaviour might be platform-specific.
- The output of `pwsh -File hooks/enforce-vcs-readonly.ps1 -Version` (or the relevant policy),
  so it is clear which version you are running.

A finding is much easier to act on when it arrives as a corpus case:

```powershell
New-Case 'git some-spelling-that-slips' 'block' 'why this matters'
```

## Fix expectations

Every accepted bypass gets a regression case in the corpus before the fix lands. That rule
exists because this project has repeatedly found that a green test suite is weak evidence:
several bugs here passed every existing test while being live bypasses, because the tests
covered the spelling that was thought of and not the one that was not.
