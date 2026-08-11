---
name: aikit-continue
description: "Resume work after enforce-aikit.ps1 refused a compound terminal command and ended the turn. Re-checks aikit state with doctor, rewrites the blocked operations as a script in an allowed location, runs it through the audited runner, reads the captured output, and continues the original task. USE FOR: USE AIKIT NOW, Blocked compound terminal command, aikit script run, cascade-command.ps1, aikit doctor, hook blocked a piped or chained command, agent stopped after a shell operator was refused, retry after the user initialized aikit, continue original task after an aikit block. DO NOT USE FOR: VCS COMMAND BLOCKED (use vcs-continue), a policy file that is missing or will not load (use hooks-doctor), initializing aikit in a repository that has never had it."
---

# Continue after an aikit block

## Invoked with no arguments

`@aikit-continue` on its own means: **resume the work that was interrupted.** No further
instruction is needed or expected. Do not ask what to continue — work it out from the
conversation, as Step 1 describes, and carry on.

Any text supplied alongside narrows the scope; treat it as a correction to what you would
otherwise have inferred, not as the whole instruction.

---

The turn was ended by `enforce-aikit.ps1`. It refuses **command shape**, not intent: a
pipeline, a chain, a redirect, a nested shell, an interpreter given inline code, or a cmdlet
that executes a string. The work itself is almost always fine — it just has to run through
the audited runner instead of being assembled inline.

## Step 1 — recover the objective before doing anything

The turn aborted, so re-establish what you were doing first:

- What was the task, and which step were you on?
- What was the blocked command **for** — what information or effect did you need?
- Is that need still current, or did a later observation make it obsolete?

Do not skip this. Re-running the same command through a different route is the failure the
policy is trying to prevent; the goal is the outcome, not the command.

## Step 2 — ask aikit for the current state

The refusal message describes the state **at the moment you were blocked**. That is often
stale by the time this skill runs — most obviously when you are here for the second time
because the user has since run `aikit init`. Ask aikit instead:

```
aikit doctor --json
```

This is a single simple command, so the hook permits it. Add `--cwd <dir>` if you need to ask
about a directory other than the one you are in — that is what it is for, and it saves a
`cd` the hook would refuse anyway.

Branch on what it returns, not on what the message said. Read the rows in order; the first
one that matches wins:

| Doctor says | Do |
| --- | --- |
| `"root_source": "cwd_no_marker"` | **Stop.** No `.git`, `.hg` or `.aikit` marker anywhere above here, so `repo_root` is just the current directory, not a root anyone chose. Ask the user which folder to use — do not read the rest of the report |
| `"ready": true` | Step 3 — and take `repo_root`, `allowed_script_locations` and `runners` from this same output |
| `"aikit_dir_exists": false` or `"temp_dir_exists": false` | **Stop.** Ask the user to run `aikit init --require-repo` from `repo_root` — or `aikit init --require-folder` if `"vcs": "none"` |
| `"aikit_ignored": false` with a `vcs` other than `none` | **Stop.** Same request; an unignored `.aikit/` would commit captured run output |
| `"any_runner_available": false` | **Stop.** No interpreter aikit can use. Reinitializing will not fix it; the user must install one |
| `"warnings": [ ... ]` non-empty and `ready` false | **Stop.** Report the warnings verbatim |
| `"blocked_state"` non-null, or `blocked_repo_not_found` | **Stop.** No aikit root from here; ask the user which folder to use |
| the command itself fails or the JSON will not parse | **Stop.** Report it; do not guess |

`doctor` is read-only and does not fail in an uninitialized or unanchored directory: it
reports `ready: false` and exits 0. So a zero exit code is not evidence of a root — the
`root_source` row above is what tells you there is one.

If a command named here is rejected as unknown, the installed aikit is a different version
from the one this skill was written against. `aikit agents-md` prints the guide compiled into
that binary, so it always matches; read it rather than guessing at a replacement spelling.

The refusal message is still worth reading for its `(<reason>)`, which names the shape that
was refused — pipeline, chain, redirect, nested shell, interpreter with inline code. That
tells you what has to move into the script.

**Never run `aikit init` yourself, in any of its forms.** The hook deliberately
refuses to initialize automatically, so that creating aikit state in a repository is always a
decision the user made. Doing it "helpfully" defeats that, and you are the second line of
that defence.

## Step 3 — write the operations into the helper script

Only when `ready` is true. Three things come from the doctor output rather than from
assumption:

**Where.** Use the first entry in `allowed_script_locations` — normally `.aikit/temp/`, but a
repository may be configured differently, and writing outside an allowed location will simply
be rejected. Prefer an entry whose `"exists": true`.

**Which language.** Look at `runners` and pick one that is both `available` and `applicable`,
then use its extension: `pwsh` or `powershell` → `.ps1`, `bash`/`sh`/`zsh` → `.sh`, `python3`
→ `.py`, `node` → `.js`. Do not assume PowerShell because the hook is written in it — the
hook runs on the agent's machine, the script runs wherever the repository is.

**What to call it.** `cascade-command.<ext>`, **reused** rather than recreated. If a run is
genuinely still in flight and the name is taken, use the lowest free `cascade-command-2`,
`cascade-command-3`, and so on. Never invent descriptive, timestamped, hashed or task-specific
names — stable names are what make sequential work readable, and a directory full of
`fix-the-build-2026-08-07-a1b2c3.ps1` is not.

Write it as a real script, not a transcription:

- Fail fast: `$ErrorActionPreference = 'Stop'`, or `set -uo pipefail` in a shell script.
- Echo a short header before each section, so the captured output can be read back later.
- Use explicit repo-relative paths.
- Include only what was blocked. Do not fold in unrelated work because the script is open.

## Step 4 — check, then run

```
aikit script check <location>/cascade-command.<ext> --json
aikit script run   <location>/cascade-command.<ext> --json
```

Check first. If it is rejected, fix the script and check again — do not run it anyway.

For the run, choose the tree flag deliberately: `--allow-dirty` when the working tree has
edits in progress, `--require-clean` when the point of the run is to verify a clean tree.
Doctor's `tracked_tree_clean` tells you which situation you are in.

## Step 5 — read the captured output

`aikit script run` prints a JSON envelope, not the script's output. The output is on disk,
under the run directory beneath doctor's `default_output_root` (normally `.aikit/outputs`):

```
<default_output_root>/runs/<run-id>/stdout.txt
<default_output_root>/runs/<run-id>/stderr.txt
```

The envelope names both paths — use them rather than reconstructing the location.

Read those files **with your file-reading tool**, not by `cat`-ing them. A shell command to
read a file is itself likely to be refused, and capturing output for later reading is the
whole point of the runner.

Check `exit_code` in the envelope before trusting anything in `stdout.txt`.

## Step 6 — resume

Fold the result into the original task and carry on. Say what you learned and what you are
doing next, so the user can see the detour was worth it.

## Do not

- **Do not retry the raw command.** No spelling of it will pass; the shape is what was
  refused.
- **Do not split a compound command into several separate calls** to get around the hook. If
  the work belongs together it belongs in the script; if it does not, say so.
- **Do not treat this as an error.** It is a policy decision, working as intended. Report it
  as a routing step, not a failure.
- **Do not initialize aikit.** See Step 2.
