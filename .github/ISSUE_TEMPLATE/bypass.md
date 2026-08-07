---
name: Wrong verdict
about: A command allowed that should be refused, or refused that should be allowed
title: ''
labels: bypass
---

Both directions are worth reporting. A **bypass** is the obvious one. A **wrongly refused
read** matters just as much: the policy's whole design rests on reads being generous, because
a refusal with no way forward makes an agent hunt for a spelling that gets through. One such
report — `git tag --contains <commit> "RELEASE*"`, where the agent correctly argued the
policy had misread Git's documentation — produced a real fix.

## The command

The exact command line, quoted as the agent would send it:

```
paste here
```

## Verdicts

- **Expected:** allow / block
- **Actual:** allow / block

## Which policy

- [ ] `enforce-vcs-readonly.ps1`
- [ ] `enforce-aikit.ps1`
- [ ] `devin-wrapper.ps1`
- [ ] Not sure

## Environment

- Platform: Windows / macOS / Linux
- `pwsh --version`:
- Policy version — `pwsh -File hooks/<policy>.ps1 -Version`:

Platform matters more than it looks: several past findings only reproduced off Windows,
because path separators behave differently there.

## As a corpus case, if you can

```powershell
New-Case 'the command' 'block' 'why it matters'
```

## Anything else

Whether it reproduces standalone or only through the wrapper, other spellings you tried, and
which of them were refused.
