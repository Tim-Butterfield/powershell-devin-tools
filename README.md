# powershell-devin-tools

[![tests](https://github.com/Tim-Butterfield/powershell-devin-tools/actions/workflows/tests.yml/badge.svg)](https://github.com/Tim-Butterfield/powershell-devin-tools/actions/workflows/tests.yml)

> **Requires PowerShell 7 (`pwsh`).** The `powershell.exe` that ships with Windows is
> Windows PowerShell 5.1 and **will not work** — it parses `&&` and `||` differently, and
> these policies decide by parsing. Install with `winget install Microsoft.PowerShell` on
> Windows or `brew install powershell` on macOS, and register the hooks with an absolute
> path to `pwsh.exe`.
>
> **Then check that they run.** A hook whose interpreter cannot be found does not fail — it
> silently does nothing, and the agent proceeds unguarded. `git commit -m test` must be
> refused. See [Installation](#installation) step 4.

PreToolUse policy hooks that vet every terminal command an AI coding agent proposes, before
it runs. Written for Devin Local and the Cascade agent it replaced.

Two policies ship here. One keeps Git and Mercurial **read-only**, so an unwanted agent
change is always a plain "Undo Changes" on the affected file and never a repository repair.
The other refuses **compound commands**, routing them through an audited script runner
instead of letting the agent assemble shell pipelines inline.

**They are independent.** The VCS policy has no dependencies beyond PowerShell 7 and can be
deployed on its own — see [Deploying only the VCS policy](#deploying-only-the-vcs-policy).
The aikit policy is the one that needs [aikit](https://github.com/Tim-Butterfield/aikit)
installed.

## Requirements

**PowerShell 7 on every machine that runs or tests these hooks.** Windows PowerShell 5.1 is
not supported — see [Why PowerShell 7 only](#why-powershell-7-only).

| Platform | Install |
| --- | --- |
| Windows | `winget install Microsoft.PowerShell` |
| macOS | `brew install powershell` |
| Linux | [Microsoft's install guide](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux) |

The policies parse command lines with the PowerShell language parser, so they are meaningful
wherever the agent's shell is PowerShell, and misleading where it is bash or zsh. Installing
`pwsh` on macOS lets you run the test corpus there; it does not make the hooks useful for an
agent whose shell is zsh.

`enforce-aikit.ps1` additionally requires [aikit](https://github.com/Tim-Butterfield/aikit)
on `PATH`; it calls `aikit doctor --json` to locate the workflow root. If aikit is
absent the policy fails closed, refusing compound commands with a message naming the
discovery failure. `enforce-vcs-readonly.ps1` has no such dependency and can be deployed
alone.

That call is against aikit's current command surface — `doctor`, `init`, `script check`,
`script run`. An aikit old enough to still spell those `repo doctor` and `repo init`/`folder
init` will reject the call, and the policy will refuse compound commands with a discovery
failure rather than misread it. `aikit agents-md` prints the guide compiled into whichever
binary is installed, which is the way to check.

## Why PowerShell 7 only

Windows PowerShell 5.1 and PowerShell 7 do not parse identically, and these policies are
parse-based. `&&` and `||` are parse *errors* under 5.1 and valid `PipelineChainAst` nodes
under 7. Supporting both editions would mean every policy decision has two derivations and
the corpus has to certify both. Targeting 7 alone keeps one grammar — and makes a corpus run
on any platform authoritative for production, including a machine that cannot host the hooks
at all.

Both policies key on those operators, and both corpora cover them: see the "Command shape"
cases in `tests/test-enforce-vcs-readonly.ps1` and the shell-operator cases in
`tests/test-enforce-aikit.ps1`.

Because `pwsh` is not present by default on Windows, register the hooks with an **absolute
path** to `pwsh.exe`.

**This is not advice. A wrong interpreter path silently disables every policy.** Verified
against Devin Local on 2026-08-07: with the hook pointed at a `pwsh.exe` that does not exist,
`git commit -m test` **runs**. The hook exits 127, Devin logs `Effects evaluator failed for
hook None` and `Permission decisions for tool exec: auto-decided Some(Allow)`, and the command
proceeds.

**This is documented, intended behaviour, not a defect.** Devin's hook contract treats exit
codes as: `0` success, `2` block, and *anything else* as "error — logged but doesn't block".
An interpreter that cannot be found produces 127, which lands in the third case. It will not
be fixed, because it is not broken.

The consequence is structural: **a hook cannot be the only defence against its own
non-execution.** Three things follow.

**Keep a deny rule as a backstop.** Devin's permission system is independent of hooks and is
evaluated deny → ask → allow, with deny checked first. A deny rule therefore still applies
when a hook never runs. `config.example.json` carries a small one covering the highest-
consequence writes. It duplicates a fraction of the policy, which is normally worth avoiding
— but it is *narrowing-only*, the one shape of external control this project already
sanctions, and it is the only thing that holds when the hook is absent.

Note also that an `Exec(git)` entry in `permissions.allow` is what turns "prompt" into
"auto-decided Allow" in that log line. Without it, a failed hook would leave shell commands
prompting in Normal mode rather than running unattended.

**Verify after every deployment.** Installation step 4 is not a formality; it is the only
evidence the hooks run at all. A machine with a typo in the path is indistinguishable from a
machine with no hooks.

**A pinned path is brittle across upgrades.** `C:\Program Files\PowerShell\7\pwsh.exe` stops
existing the day PowerShell 8 replaces it, and the guardrail goes with it — quietly, on a
machine that worked yesterday. Bare `pwsh` trades this for dependence on `PATH` as the agent's
process sees it, which is not always the shell's. Both fail open; only the smoke test
distinguishes them.

**To detect it after the fact**, Devin logs the failure. On macOS and Linux the logs are under
`~/.local/share/devin/cli/logs/`; search for `Effects evaluator failed`.

## Layout

```
config.example.json                    template for the agent's config.json
hooks/
  devin-wrapper.ps1                    protocol adapter between Devin Local and the policies
  enforce-aikit.ps1                    policy: routes compound commands through aikit
  enforce-vcs-readonly.ps1             policy: keeps Git and Mercurial read-only
tests/
  test-enforce-vcs-readonly.ps1        257-case corpus for the vcs policy
  test-enforce-aikit.ps1               99-case corpus for the aikit policy
  test-devin-wrapper.ps1               21-case corpus for the wrapper
  record-session-manual-checklist.md   cases for record-session, run by hand
skills/
  aikit-continue/SKILL.md              resume after a compound-command refusal
  vcs-continue/SKILL.md                resume after a read-only refusal
  hooks-doctor/SKILL.md                diagnose a hook that refuses everything
  record-session/SKILL.md              append one telemetry row to a session log
```

This mirrors the deployment layout: the agent's `config.json` sits in its configuration
directory, and the hook scripts sit in a `hooks` subfolder beneath it.

**`skills/` contains nothing but `SKILL.md` files, deliberately.** The whole folder gets copied
onto a machine, so a rule of "copy all of it except that one file" would not survive contact
with the easiest way to do it. Test material for a skill lives in `tests/` with everything
else that is not deployed.

## Agent support

The design separates policy from adapter, but the adapters that exist today are narrow.

| | Payload shapes accepted | Runs without the wrapper |
| --- | --- | --- |
| `enforce-vcs-readonly.ps1` | `tool_input.command` and `tool_info.command_line` | yes |
| `enforce-aikit.ps1` | `tool_input.command` and `tool_info.command_line` | yes |
| `devin-wrapper.ps1` | Devin Local (`tool_name: exec`) and Cascade | n/a |

Adding an agent means writing a wrapper, not modifying the policies. Note that accepting an
agent's *input* shape is not sufficient on its own — Devin Local expects a `{decision,
reason}` object on stdout, while the policies answer with an exit code, and bridging that is
the wrapper's other half.

## How a command flows

The agent issues a tool call. The single registered `PreToolUse` entry starts
`devin-wrapper.ps1`, which reads the payload, dot-sources each named policy with `-AsModule`,
and calls `Test-CommandLine` in-process. Policies are evaluated in the order given and the
first block wins.

**Order matters, and `enforce-vcs-readonly.ps1` must come first.** The aikit policy answers a
compound command by telling the agent to rewrite it into a script and run it through
`aikit script run` — which the VCS policy declares out of scope. Evaluating aikit first
therefore hands the agent a documented route around the read-only invariant:
`git status && git commit -m x` would be met with instructions that end in the commit being
made. With the VCS policy first, a compound command carrying a write is refused outright and
never receives routing guidance, while a compound command with no VCS content still falls
through to aikit as intended. Both behaviours are pinned by cases in the wrapper corpus.

A block becomes `{ decision: 'block', reason: ... }` on stdout, carrying the policy's own
wording so the agent reads the specific refusal rather than a generic one. `git commit -m x`
produces:

> VCS COMMAND BLOCKED. git commit moves HEAD. The change becomes the baseline, so "Undo
> Changes" would show nothing to undo. This hook keeps Git and Mercurial read-only so an
> unwanted change is always a plain 'Undo Changes' on the affected file. Do not retry a
> variant; use the read form named above, or ask the user to run the write command themselves
> if the repository change is intentional.

Three things are deliberate there. It says what the command would have done to the invariant,
not merely that it was refused. It names the alternative, or says there isn't one. And it
tells the agent not to try variants — without that, a refusal becomes a search for a spelling
that gets through.

**This costs one PowerShell start per command.** Each policy is loaded inside its own script
block scope — both define `Test-CommandLine`, and dot-sourcing them into a single scope would
leave only the last one callable, silently retiring the other guardrail.

## Recovery skills

Exit code 2 does more than refuse the command: it commonly **ends the agent's turn**. The
agent stops mid-task, and someone has to start it again. The refusal message says what to do
instead, but by then the turn is over and the message may be behind the agent.

`skills/` holds four agent skills. Each is a directory containing a `SKILL.md`, the format
Devin and several other agents read. Three of them close that gap; the fourth records what
happened.

| Skill | Invoke after | What it carries |
| --- | --- | --- |
| `aikit-continue` | `Blocked compound terminal command` | re-checks state with `aikit doctor --json` rather than trusting the refusal, branches on the one resumable outcome out of eight, and takes the script location, runner and output root from that output instead of assuming them |
| `vcs-continue` | `VCS COMMAND BLOCKED` | routing by intent — learn, undo, or genuinely write — including the two-step restore that replaces `git checkout -- <file>` |
| `hooks-doctor` | any refusal that means the *install* is broken | what to check when the wrapper is failing closed, using file reads because every `exec` is refused at that point |
| `record-session` | a finished session, not a refusal | records a telemetry row for a completed agent session; invoked with `file=` and `session=` arguments |

**Invoke the first three bare.** `@aikit-continue` with no arguments means "resume the
interrupted work"; each of those skills says so explicitly, so no instruction has to be typed
after a block.

**`record-session` is the telemetry companion to the enforcement hooks and the recovery
skills, not a fourth recovery path.** It is the only writer for session logs, and its
`SKILL.md` is the authoritative contract for the row format: when, which session, which model,
one of four status words, and structured notes that count the refusals a session hit and the
recoveries it made. That is what turns a refusal from an anecdote into something countable —
`blocks=3(vcs:2,aikit:1) recover=1(@vcs-continue)` on a row whose status is `complete` says
the guardrail worked and the work still landed. It takes two required arguments, appends
exactly one row, creates nothing, and never fills in the `Disposition` column, which belongs
to the user.

**They are optional.** The hooks enforce identically without them, and every refusal message
is written to stand alone — an agent on a machine with no skills installed still gets a
complete instruction. The skills exist because a message that stands alone cannot also carry
eight branches. Nothing in `hooks/` depends on anything in `skills/` being present, and
neither assumes a particular path on the machine it lands on.

Three things they deliberately refuse to do, because each would defeat a decision made on
purpose: `aikit-continue` never runs `aikit init` (the policy declines to initialize so
that creating aikit state stays the user's choice), `hooks-doctor` never edits
`config.json` or disables a hook to get work moving, and `record-session` never creates the
file, heading or table it was pointed at — a session log invented from a mistyped path looks
real and collects rows nobody will find.

They are versioned and reviewed with the policies whose messages they respond to, which is why
they live here rather than in a separate store — a recovery procedure that drifts from the
refusal it answers is worse than none.

## Installation

The agent's configuration directory ends up looking like this — `config.json` in the parent,
scripts in `hooks`:

```
%APPDATA%\devin\
  config.json                          merged from config.example.json
  hooks\
    devin-wrapper.ps1
    enforce-aikit.ps1
    enforce-vcs-readonly.ps1
```

The hooks are what enforce. The skills in step 3 help an agent recover after a refusal ends
its turn, and are worth deploying — but they are an aid, not a dependency. Steps 1, 2 and 4
give you a working installation on their own.

1. Copy the contents of `hooks/` into a `hooks` folder beside your agent's `config.json`. The
   wrapper resolves policies relative to its own location, so all three must sit together.
2. Merge `config.example.json` into that `config.json`, replacing `<PATH-TO-HOOKS-DIRECTORY>`
   with the absolute path to the folder from step 1. Confirm the `pwsh.exe` path matches your
   install. **Do not reorder the `-Script` list** — see [How a command flows](#how-a-command-flows).
   JSON cannot carry a comment saying so, so the wrapper refuses an unsafe order rather than
   relying on you having read this.

   The example also carries a `permissions.deny` list. **Keep it.** It is a deliberate,
   narrowing-only backstop: permission rules are evaluated independently of hooks, so those
   entries still refuse the highest-consequence writes on a machine where the hook never
   starts. The hooks do the fine-grained work of telling a read from a write; this list only
   has to survive their absence. See [Why PowerShell 7 only](#why-powershell-7-only).
3. Copy the contents of `skills/` into the agent's skills directory. For Devin,
   `devin skills paths` prints the locations it loads from; the **global** one is right,
   because a block can happen in any repository. Verify with `devin skills list` — each should
   appear as `[user,model]`.
4. Restart the agent and confirm a write is refused — `git commit -m test` **must** block with
   the policy's own message.

   Do not skip this. A hook whose interpreter path is wrong does not error: it never starts,
   and the agent proceeds as though it approved. A machine with a typo in step 2 is
   indistinguishable from a machine with no hooks at all, and this command is the only thing
   that tells them apart. Re-run it after any PowerShell or agent upgrade.

Keep the hooks on local disk rather than a synced or network folder. A hook that cannot be
read is a hook that does not run.

### Deploying only the VCS policy

If you do not use aikit, take the read-only guardrail on its own. Copy just
`devin-wrapper.ps1` and `enforce-vcs-readonly.ps1`, and name one policy:

```
"command": "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoProfile -ExecutionPolicy Bypass -File \"<PATH-TO-HOOKS-DIRECTORY>\\devin-wrapper.ps1\" -Script enforce-vcs-readonly.ps1"
```

`enforce-aikit.ps1` need not be present at all, and the ordering rule does not apply with one
policy.

**What you keep:** the whole read-only invariant. A VCS write is refused, and so is a
compound command containing one — `git status && git commit -m x` is rejected on shape, so
the guarantee does not depend on the aikit policy being there.

**What you give up:** routing for compound commands that contain no VCS at all.
`npm install && dotnet build` is allowed rather than sent through an audited runner. That is
the aikit policy's job, and it is the only thing lost.

The policy also runs without the wrapper entirely, accepting both payload shapes and
answering with an exit code. That suits an agent which reads exit codes — Cascade does; Devin
Local expects a `{decision, reason}` object on stdout, so it still needs the wrapper.

## Testing

Three corpora, 377 cases, about half a minute all together:

```
pwsh -NoProfile -File tests/test-enforce-vcs-readonly.ps1
pwsh -NoProfile -File tests/test-enforce-aikit.ps1
pwsh -NoProfile -File tests/test-devin-wrapper.ps1
```

Classification cases dot-source a policy with `-AsModule` and call it in-process; protocol
cases spawn a real process to cover stdin, both payload shapes, and exit codes. The aikit
corpus drives its doctor branches from captured `aikit doctor --json` fixtures, so it
needs neither aikit installed nor a particular repository state. The wrapper corpus is
entirely out-of-process, since loading policies and emitting a decision is all the wrapper
does.

Useful switches: `-Filter <substring>` to run one slice, `-ShowReasons` to print block
messages, `-Quiet` for the summary alone, `-LogPath` to write the log elsewhere.

Full logs, including the policy's own message for every refusal, are written to `tmp/` at the
repository root, which is created on demand. Nothing generated by a run lands in the source
tree, which is why `.gitignore` carries no rule for run artifacts.

The skills have no corpus: there is no function for `pwsh` to call, since the thing under test
is an agent following a `SKILL.md`. `record-session` has a fixed enough contract to be worth
checking by hand, so its cases live in `tests/record-session-manual-checklist.md` — run them
after any material edit to that skill. They are here rather than beside the skill because
`skills/` is deployed and `tests/` is not.

## Decisions behind the vcs policy

Recorded so they don't get relitigated. The reasoning is in each script's own header.

- **The invariant is the editor's "Undo Changes."** That gesture reaches exactly one kind of
  state: tracked files whose working-tree content differs from HEAD. So no permitted command
  may move HEAD, change **what is staged in** the index, write refs, touch the stash, rewrite
  object storage, delete untracked files, change configuration, or leave a sticky mode. A
  command that moves HEAD is worse than one that fails, because Undo Changes keeps working
  afterward and silently restores against the wrong baseline.
- **"Staged content", not "the index file".** `git status` may rewrite the index to refresh
  cached stat information, and that is accepted: it changes no staged content, no tracked
  file, and nothing "Undo Changes" would restore. Reading the invariant as "never writes the
  index file" would refuse the most common read in the corpus while protecting nothing. The
  test that matters is whether a command changes what a subsequent restore would produce.
- **No write surface at all.** `git checkout -- <file>` is blocked. Agents edit working-tree
  files with their own file tools, so git only needs to supply knowledge. Restoring a file is
  `git show HEAD:<path>` plus an ordinary editor write, which keeps the change visible for
  review. This also removed a subprocess the policy used to spawn to validate paths.
- **Reads are deliberately generous.** A wrongly blocked read costs competence and makes the
  agent thrash; a read cannot create repair work. Subcommands with no write form use the
  `Open` model and accept any option except the external-program denylist.
- **List mode follows each command's own documentation.** `git tag --contains <commit>
  <pattern>` is a read: Git documents `--contains` as *"Implies `--list`"*, so the pattern is
  a filter and cannot be a tag name. Options carrying that phrase count as selecting the read
  mode. Options without it do not — `--sort` and `--format` say nothing of the kind, so
  `git tag --sort=x v2.0` still names a tag and is refused. The resulting lists differ between
  `tag` and `branch`, because their documentation differs: `git tag --merged` and
  `git branch --points-at` lack the phrase their siblings have. Do not harmonize them.
- **A parenthesised argument must be quoted.** `--format=%(refname:short)` is refused
  unquoted, because PowerShell parses it as a subexpression and would run `refname` as a
  command — the command would not do what was intended even if permitted. The quoted form
  `--format="%(refname:short)"` is permitted, and the refusal says so.
- **The denylist holds long options only.** Short options mean different things per
  subcommand: `-o` is `--others` to `git ls-files`, `-w` is `--ignore-all-space` to
  `git diff`. Subcommands needing a short option blocked declare it via `BlockedShorts`.
- **Policy stays in the script, not a config file.** The tables are already declarative, so a
  config file would add a second thing that can go missing, stale, or malformed, and would
  invite policy edits that skip the test corpus. If external control is ever needed, the safe
  shape is narrowing-only: able to block more, never to allow more.

## Scope and limitations

Stated plainly so nobody over-trusts these.

- **Direct invocations only.** Git calls inside `.py` or `.js` files are not seen. Inline
  forms such as `python -c "...'git','commit'..."` are caught by the indirect-execution
  check; file-based ones are not.
- **Scripts run through `aikit script run` are not inspected.** What that costs is bounded by
  the evaluation order: because `enforce-vcs-readonly.ps1` runs first, a command carrying a
  VCS write is refused before the aikit policy can offer to route it, so the aikit path only
  ever receives commands the VCS policy has already cleared. It is still an uninspected
  channel — an agent that writes a VCS command *into* a script, rather than being told to,
  is not stopped by either policy.
- **`aikit script run` is an audited runner, not a security sandbox.** It records what ran; it
  does not constrain it.
- **PowerShell grammar only.** See [Requirements](#requirements).
- **This is a guardrail, not a security boundary.** It exists to keep an agent's mistakes
  cheap to undo. It is not designed to withstand an adversary who controls the command string.

## Outstanding

1. **The decision protocol is confirmed against a live install.** Devin Local consumes the
   `{decision, reason}` object and surfaces the reason to the agent, so the refusal wording
   reaches the thing it is written for. All 372 cases pass on macOS under `pwsh 7.6.4`,
   covering classification, doctor handling, policy ordering and scope isolation, and CI runs
   the same on Windows.

   What that does *not* establish is behaviour under a broken installation, which is item 2 —
   nor that any particular machine is running a current copy. Check with
   `pwsh -File <hooks>/enforce-vcs-readonly.ps1 -Version`.

2. **A hook that cannot start fails open, and that cannot be fixed here.** Tested on Devin
   Local: point the config at a nonexistent `pwsh.exe` and `git commit -m test` runs. Every
   policy in this repository fails closed; the layer above them does not.

   There is no code change that addresses this — the component that would report the failure
   is the one that failed to start. What can be done is procedural, and is: the absolute path
   is documented as mandatory, the post-install smoke test is documented as the only proof the
   hooks are live, and `hooks-doctor` checks the interpreter path before anything else.

   Worth re-testing after a Devin upgrade. It is a property of the agent, not of this code, so
   it can change without anything here changing.

3. **Optional, if `git checkout -- <file>` being blocked proves annoying in practice.** The
   safe way to restore it is not to widen the policy but to capture a pre-image: copy the
   affected paths aside before permitting the command, so backing out is copying a file back.
   That makes the hook a writer, which is a real design change and should be a deliberate
   decision rather than a workaround.

## Versioning

The deployed artifact is the `.ps1` files themselves, copied onto a machine — there is no
package manager and no checkout on the target. So each file reports its own version:

```powershell
pwsh -File hooks/enforce-vcs-readonly.ps1 -Version
pwsh -File hooks/enforce-aikit.ps1 -Version
pwsh -File hooks/devin-wrapper.ps1 -Version
```

Each is versioned separately because each can be deployed independently. That is the only way
to tell a current copy from an older one on a machine you are looking at.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). The short version: add a corpus case before changing a
policy, add a table row rather than a branch, make every refusal name an alternative, and do
not trust a green suite — several defects here passed every existing test while being live
bypasses.

Bypass reports are the most valuable kind of issue. [SECURITY.md](SECURITY.md) says what
counts as one.

## License

MIT
