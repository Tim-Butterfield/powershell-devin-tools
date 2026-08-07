# Contributing

The rules that matter here are unusual enough to be worth stating before you open a pull
request. They are not style preferences; each one exists because breaking it produced a real
defect.

## Run the tests

```powershell
pwsh -NoProfile -File tests/test-enforce-vcs-readonly.ps1
pwsh -NoProfile -File tests/test-enforce-aikit.ps1
pwsh -NoProfile -File tests/test-devin-wrapper.ps1
```

Requires PowerShell 7. About half a minute for all three. Logs land in `tmp/`.

CI runs the same three on Windows, Linux and macOS. The Windows job is the one that matters —
these policies deploy on Windows — but do not skip the others: several past bugs reproduced
*only* off Windows, because `Path.GetFileName` does not treat `\` as a separator there.

## Add a case before you change a policy

**A policy change without a test case is how the previous version's gaps survived.** Widening
or tightening a table without a case is the single most likely way to reintroduce something
already fixed.

A new read form wants **two** cases, not one:

- the form being admitted, and
- the adjacent write form still being refused.

The gaps in the previous policy were all of the second kind, where an approved first argument
admitted everything trailing behind it.

## Add a row, not a branch

Classification is table-driven: each subcommand carries a policy record evaluated by one
common evaluator per CLI. Extend the table rather than adding an `if`.

Pick the model first:

- **`Open`** — the subcommand has no write form at all. Any option is accepted except the
  global denylist.
- **`Strict`** — it has both read and write forms, and the read form is distinguishable by
  options and positionals. Declare each option's arity: `Flags` take none, `ValueOptions`
  consume the next token or an attached `=value`, `OptionalValueOptions` accept an attached
  value but never consume the next token.
- **`Blocked`** — it belongs on the wrong side of the invariant and deserves an explanation.

For a `Strict` row, constrain positionals. Bare arguments are where write forms hide:
`git tag <name>` creates, `git branch <name>` creates, `hg branch <name>` sets.

### Selecting the read mode

Where a positional means a filter in a read and a name in a write, declare which options
select the read: `ModeTokens` lists them, `ModePatterns` covers attached forms like `-n5`, and
`PositionalMode 'RequireMode'` then admits positionals only after one has been seen.

**Add an option to that list only when the CLI's own documentation says it selects the read
mode.** Git writes *"Implies `--list`"* on `--contains`, `--no-contains` and `--points-at`,
and says nothing of the kind for `--sort` or `--format`. Both errors are expensive and they
point opposite ways:

- Too narrow refuses `git tag --contains HEAD "RELEASE*"`, which is a read — reported from a
  real session, where the agent correctly argued the policy was wrong.
- Too wide admits `git tag --sort=x v2.0`, which creates a tag.

Expect the lists to differ between similar commands. `git tag --merged` and
`git branch --points-at` lack the phrase their siblings carry, so they are excluded where the
siblings are included. That asymmetry is the documentation being followed, not an oversight —
do not tidy it.

Write the `Hint` so it follows the subcommand name and reads as a sentence, because it appears
both standalone and appended to a rejection reason.

## A refusal that ends the turn needs a recovery path

Exit code 2 frequently ends the agent's turn, not just the command. So a refusal has two
audiences: the agent reading the message, and whoever restarts the session afterwards.

**The message must stand on its own.** Skills are deployed separately from the hooks, on
machines you do not control, and may simply not be there. So a refusal may not delegate: it
has to contain enough for an agent with no skills installed to do the right thing. The skill
carries the longer form — the branches, the edge cases, the things that would bloat a string
— for machines that have it.

Nor may a message name a path, a filename extension, or a tool location. The hook runs on the
agent's machine; the repository, its runners and its allowed script locations are somewhere
else. Where those matter, tell the agent which command reports them — the aikit refusal names
`aikit repo doctor --json` and its `allowed_script_locations` and `runners` fields rather than
naming a directory that may not exist there.

Keep the skills honest about what they must *not* do. `aikit-continue` is explicitly barred
from running `aikit repo init`, because the policy declines to initialize so that the decision
stays the user's; a skill that did it "helpfully" would quietly undo that.

## Every refusal names an alternative

The standing message tells the agent to use the read form named above. If your new refusal
names nothing, that instruction sends the agent looking for guidance that is not there — and
a refusal with no way forward is how a single block turns into a retry loop.

Reads are deliberately generous for the same reason: a wrongly blocked read costs competence
and makes the agent thrash, while a read cannot create repair work.

## Do not trust a green suite

Several defects in this project passed every existing test while being live bypasses. The
tests covered the spelling that was thought of, not the one that was not.

So when you fix something, verify the fix **directly** — run the policy against the command
and read the verdict — rather than concluding from the suite going green. And check that your
new case blocks for the *reason* you intended: at least one case here turned out to be passing
because a completely different rule caught it, which would have masked a regression in the
rule it was supposed to cover.

## The two policies are independent

`enforce-vcs-readonly.ps1` has no dependency beyond PowerShell 7 and can be deployed alone.
`enforce-aikit.ps1` requires aikit. Do not introduce a dependency from the first to the
second; the standalone deployment is a supported configuration with cases covering it.

If a policy must never be evaluated before another, declare it — `$PolicyMustNotPrecede` —
rather than documenting the ordering and hoping. The wrapper enforces declarations, because
`config.json` is JSON and cannot carry a comment saying the order matters.

## Fail closed

Anything that cannot be classified is refused: an unparseable command, a payload with no
readable command, a command name built at runtime, a missing or unloadable policy. If you add
a path that can end in "we do not know", make it end in a refusal.

## Versioning

The deployed artifact is the `.ps1` files in `hooks/` plus the skills in `skills/`, copied
onto a machine. Each policy carries its own version and can report it:

```powershell
pwsh -File hooks/enforce-vcs-readonly.ps1 -Version
```

Bump the version in a file you change materially, so a deployed copy can be identified.
