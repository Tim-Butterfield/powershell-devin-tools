---
name: vcs-continue
description: "Resume work after enforce-vcs-readonly.ps1 refused a Git or Mercurial command and ended the turn. Works out what the command was for and reaches the same outcome without writing to the repository. USE FOR: VCS COMMAND BLOCKED, git commit blocked, git checkout blocked, git restore blocked, git reset blocked, git stash blocked, hg commit blocked, cannot be piped chained redirected, is not a recognized read-only form, continue original task after a git or hg block. DO NOT USE FOR: Blocked compound terminal command (use aikit-continue), a policy file that is missing or will not load (use hooks-doctor)."
---

# Continue after a read-only VCS block

## Invoked with no arguments

`@vcs-continue` on its own means: **resume the work that was interrupted.** No further
instruction is needed or expected. Do not ask what to continue — work it out from the
conversation, as Step 1 describes, and carry on.

Any text supplied alongside narrows the scope; treat it as a correction to what you would
otherwise have inferred, not as the whole instruction.

---

The turn was ended by `enforce-vcs-readonly.ps1`. It keeps Git and Mercurial read-only so
that an unwanted change is always a plain **Undo Changes** on the affected file, never a
repository repair. The refusal is a policy decision, not a malfunction.

**The message already names the alternative.** Read it before anything else — it says what
the command would have done to the invariant, and what to use instead.

## Step 1 — recover the objective

The turn aborted. Before acting:

- What was the task, and which step were you on?
- What was the blocked command **for**? Not what it does — what you needed from it.
- Do you still need that?

The distinction that matters: did you want to **learn** something, **undo** something, or
**record** something? Each has a different route.

## Step 2 — take the route that matches the intent

### You wanted to learn something

Use the read form the message named. Some worth knowing:

| Instead of | Use |
| --- | --- |
| `git show`-ing a branch you tried to check out | `git show <rev>:<path>` |
| `git checkout` to compare | `git diff <rev> -- <path>` |
| `git stash` to see what is stashed | `git stash list`, `git stash show -p` |
| `git branch <name>` to see if it exists | `git branch --list <pattern>` |
| `git config a.b c` to see a value | `git config get a.b` |

Filters count as reads: `git tag --contains <commit> "<pattern>"` and
`git branch --merged main "<pattern>"` are listing commands and are permitted.

### You wanted to undo an edit

**This is the case people get wrong.** There is no write surface at all — `git checkout --`,
`git restore` and `git reset` are all refused, deliberately. The sanctioned route is two
steps:

1. `git show HEAD:<path>` — read the committed content.
2. Write that content to the file **with your file-editing tool**.

That is not a workaround; it is the design. Restoring through the editor keeps the change
visible in the edit stream, so it is reviewable like any other edit. A `git checkout` would
have silently reverted it.

### You genuinely needed to write

Committing, branching, tagging, stashing, pushing — if the repository change is actually
intended, **stop and say so.** Tell the user what you were about to do and why, and let them
run it. That is the sanctioned exit, and it is not a failure.

Do not look for a spelling that gets through. There isn't one, and the hook says so.

### The command was refused on shape

`A git command cannot be piped, chained, redirected, nested, or combined with other commands.`

Run the VCS command on its own — it is the surrounding pipeline that was refused, not the
command. If the rest of the pipeline still needs to happen, it goes through the aikit routing
separately: the `aikit-continue` skill covers it if this machine has it, and if not, the
compound-command refusal you get will describe the same procedure itself.

### An option was refused

`--help` opens an external viewer; use `-h` for inline usage. `--format=%(refname:short)`
must be quoted — `--format="%(refname:short)"` is permitted. Anything else denied by name:
re-run without it.

## Step 3 — resume

Carry on with the original task, and say which route you took. If you restored a file through
the editor, say so explicitly — the user needs to know an edit came from HEAD rather than
from you.

## If you think the refusal is wrong

It sometimes is. A read wrongly refused is a real defect in this policy, not something to
work around — and reports have corrected it before. Do not hunt for a spelling that slips
through; that is the behaviour the hook is designed to discourage, and it wastes the
information you have.

Instead, stop and report: the exact command, the verdict you expected, the verdict you got,
your platform, and the output of

```
pwsh -File <hooks>/enforce-vcs-readonly.ps1 -Version
```

Then continue by another route if one exists, or hand the write to the user.

## Do not

- **Do not retry a variant.** The message says this, and it is the specific thing that turns
  one refusal into a long unproductive loop.
- **Do not route a VCS write through `aikit script run`** to get around this. Scripts run
  through aikit are not inspected by this policy, and using that deliberately defeats the
  read-only guarantee. If you find yourself considering it, the answer is Step 2's third case.
- **Do not treat the block as an error to report as a failure.** It is the guardrail working.
