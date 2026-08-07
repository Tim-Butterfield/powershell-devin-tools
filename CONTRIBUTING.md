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

Write the `Hint` so it follows the subcommand name and reads as a sentence, because it appears
both standalone and appended to a rejection reason.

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

The deployed artifact is the `.ps1` files themselves, copied onto a machine. Each carries its
own version and can report it:

```powershell
pwsh -File hooks/enforce-vcs-readonly.ps1 -Version
```

Bump the version in a file you change materially, so a deployed copy can be identified.
