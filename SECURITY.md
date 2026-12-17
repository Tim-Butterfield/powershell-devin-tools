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
theoretical — [Past findings](#past-findings) lists them.

Platform-specific bypasses count. At least one past finding only reproduced on macOS and
Linux: a module-qualified cmdlet such as `Microsoft.PowerShell.Utility\Invoke-Expression`
uses a backslash, which .NET does not treat as a path separator off Windows, so the aikit
policy classified the command as simple there while Windows caught it. It was fixed before
the first commit by normalizing separators first (`hooks/enforce-aikit.ps1`), and the
"Spellings that only differ off Windows" cases in `tests/test-enforce-aikit.ps1` pin it.

## Past findings

Each entry gives the trigger, what it cost, the fix, the regression cases that hold it, and
what is still open. Corpus sections are named by their `# ---` heading in the test file.

**1. Command launchers hid every other check** (`enforce-aikit.ps1`, commit `6131494`)
- *Trigger:* `env bash -c "npm install; dotnet build"`. Each check resolved the first command
  name, so `env`, `nohup`, `xargs`, `timeout` or `nice` in front pointed all of them at the
  wrong word.
- *Impact:* nested shells and interpreters classified as simple, so they could run inline,
  outside the audited runner.
- *Fix:* a launcher list (`$script:CommandLaunchers`). A launcher itself makes the command
  compound; the policy deliberately does not try to look past it at what it wraps, since that
  is another spelling game.
- *Regression:* "Launchers in front of everything else" in `tests/test-enforce-aikit.ps1`.
- *Still open:* a launcher not on the list hides a command the same way.

**2. Package runners ran code chosen at run time** (`enforce-aikit.ps1`, `6131494`)
- *Trigger:* `npx some-package`, `uvx ruff check`, `bunx vite build`.
- *Impact:* each can fetch and execute code the command line does not show, yet classified
  as simple.
- *Fix:* package runners (`npx`, `pnpx`, `bunx`, `uvx`, `pipx`) classify as compound.
- *Regression:* "Package runners fetch and execute code chosen at run time".
- *Still open:* runners not on the list.

**3. A trailing `&` escaped the audit** (`enforce-aikit.ps1`, `6131494`)
- *Trigger:* `npm install &`. The operator check did not include a trailing `&`, and
  PowerShell 7 records it as a property of the pipeline rather than as a separate statement,
  so every other check passed it too.
- *Impact:* the command classified as simple, so it could run as a PowerShell background job,
  outside the audited runner, and never be routed or recorded.
- *Fix:* the statement's `Background` property is checked directly.
- *Regression:* "The background operator".
- *Still open:* the classification is parse-based, so a future PowerShell grammar change can
  move the operator again. The corpus is the check; re-run it on a new `pwsh`.

**4. An approved first argument admitted everything behind it** (`enforce-vcs-readonly.ps1`,
before the first commit)
- *Trigger:* `git tag --list -d v1.0`. The old gate approved on the first argument and did not
  validate every option after it. Its mutation denylist also missed short options
  such as `-u` and `-t` on `git branch`.
- *Impact:* the policy classified write forms as reads. Git itself rejects some of these exact
  combinations (`--list` with `-d`, for one), but that was luck, not the policy.
- *Fix:* the table-driven `Strict` model allowlists every option and constrains positionals.
- *Regression:* "Git holes the previous first-arg gate left open" in
  `tests/test-enforce-vcs-readonly.ps1`.
- *Still open:* a `Strict` row written too wide. The standing rule — a new read form gets two
  cases, the read admitted and the adjacent write refused — is what guards against it.

**5. A missing policy file permitted everything it governed** (`devin-wrapper.ps1`, before the
first commit)
- *Trigger:* `-Script` naming a policy file that is not there.
- *Impact:* the previous wrapper exited 0, silently dropping a guardrail.
- *Fix:* a missing or unloadable policy blocks, naming the file.
- *Regression:* `missing policy fails closed` in `tests/test-devin-wrapper.ps1`.
- *Still open:* this only holds when the wrapper itself starts — see entry 7 — and only
  when evaluation reaches that policy. The wrapper stops at the first refusal, so a command
  an earlier policy refuses never shows that a later one is missing.

**6. A documented read was refused** (`enforce-vcs-readonly.ps1`, `6131494`; a false positive,
reported from a real session)
- *Trigger:* `git tag --contains HEAD "RELEASE*"`.
- *Impact:* a legitimate read was refused, which pushes an agent to hunt for a spelling that
  gets through.
- *Fix:* Git documents `--contains`, `--no-contains` and `--points-at` as implying `--list`, so
  those options now select the policy's read mode. Options whose documentation lacks that
  wording do not, even where Git happens to treat them as filters.
- *Regression:* the `git tag` list-mode cases in `tests/test-enforce-vcs-readonly.ps1`, paired
  with `git tag --sort=-creatordate v2.0`, which creates a tag and must block, and
  `git tag --merged HEAD v2.0`, which the policy refuses on purpose because the documentation
  for `--merged` does not say it implies `--list`.
- *Still open:* the lists follow Git's documentation, so a Git release that changes it needs
  the cases re-checked.

**7. A hook that cannot start fails open** (the agent, not this code; `8877c90`, `d42dd06`)
- *Trigger:* the configured `pwsh.exe` path does not exist.
- *Impact:* every policy is silently disabled. In the live test, run before the deny backstop
  existed and with an `Exec(git)` allow rule in place, `git commit -m test` ran. Re-tested on
  2026-12-17 with the backstop and no allow rule: `git commit` was refused by the deny list,
  and `git tag smoke-test` went to Devin's confirmation path. Details in
  [Know this before relying on it](#know-this-before-relying-on-it) and README
  [Live verification](README.md#live-verification).
- *Fix:* none is possible in code, because the component that would report the failure is the
  one that did not start. Mitigations: the absolute path is documented as mandatory, a
  narrowing-only `permissions.deny` backstop ships in `config.example.json`, `hooks-doctor`
  checks the interpreter path first, and README Installation step 4 is a smoke test that
  shows whether the policy is actually enforcing.
- *Regression:* none automated. The corpora start a working `pwsh`, so they cannot reproduce
  it; the smoke test is the check, and it is live and manual. It was run live, working and
  with the hook dead, on 2026-12-17.
- *Still open:* a pinned path stops existing when an upgrade removes or relocates that
  `pwsh.exe`, as moving to a new major version does. The deny list matches command prefixes,
  so it covers only a few writes and also refuses some reads, such as `git stash list`. And
  the behaviour belongs to the agent, so it can change with an agent upgrade.

**8. A JSON `null` payload crashed the wrapper open** (`devin-wrapper.ps1`, found in review
before this entry's commit)
- *Trigger:* a hook payload of the literal JSON `null`. It parses, so the parse check passed
  it, and the next line read a property of `$null`, which StrictMode turns into an error.
- *Impact:* nothing caught that error, so the wrapper exited 1, and the agent treats any exit
  code other than 0 and 2 as "logged but doesn't block". No refusal was written. Nothing
  here shows the agent ever sends such a payload, so this is hardening, not a known bypass.
  The same review found that a one-element JSON array was unwrapped and read as the object
  inside it.
- *Fix:* any payload that is not a JSON object is refused as carrying no readable command,
  and a self-contained script-level `trap` turns any other unforeseen error into a refusal
  instead of exit 1. The wrapper corpus also stopped accepting a bare exit 2 with no decision
  object as a refusal.
- *Regression:* `a JSON null payload fails closed`, the number and array payload cases, and
  `a one-element array is not unwrapped into a payload`, in `tests/test-devin-wrapper.ps1`.
- *Still open:* the `trap` cannot cover errors before the script runs, such as PowerShell
  failing to bind the wrapper's own parameters.

## Know this before relying on it

**A hook that cannot start does not block.** Tested against Devin Local: with the configured
`pwsh.exe` path pointing at a file that does not exist, the hook command exits 127 because
its interpreter cannot be launched, the agent logs
`Effects evaluator failed` and, because that test config had an `Exec(git)` allow rule,
auto-decides Allow, and a command the policy would have refused runs. A re-test on
2026-12-17 with no allow rule found the deny list refusing `git commit` and
`git tag smoke-test`, which the deny list does not cover, going to Devin's confirmation path
instead; either way the policy has no say.

This is the documented contract, not a defect. Devin treats hook exit codes as `0` success,
`2` block, and anything else as "error — logged but doesn't block". So **these policies cannot
defend against their own non-execution**, and no change here can alter that.

What does survive is the permission system, which is evaluated independently of hooks and
checks deny rules first. `config.example.json` ships a narrowing-only `permissions.deny` list
for that reason; keep it. It is coarse where the hooks are precise, and that is the point —
it only has to hold when they are missing.

Detect it by testing or after the fact in the agent's logs, under
`~/.local/share/devin/cli/logs/`, searching for `Effects evaluator failed`. When testing,
have the agent (not your own terminal, which hooks never see) run a command the shipped deny
list does not cover, such as `git tag smoke-test` in a disposable, standalone scratch
repository with no `smoke-test` tag, and look at who refused it. Only a refusal beginning `VCS COMMAND BLOCKED` shows the VCS policy
refused it. A permission prompt means the policy did not refuse it, most likely because the
hook never started: decline it. If the command ran and created the tag, delete it in that
same repository. A different refusal may come from a running hook refusing for another
reason, such as a missing policy file, or from one of your own permission rules, so read it
and run `hooks-doctor`. Check the deny
backstop by reading the live `config.json`, not by probing it: the VCS policy refuses
`git commit` too, so a refusal shows nothing about which control answered. README
[Installation](README.md#installation) step 4 gives the steps.

Re-test after any PowerShell upgrade — a pinned interpreter path stops existing when the
upgrade removes or relocates that `pwsh.exe` — and after any agent upgrade, since the
behaviour belongs to the agent.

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
