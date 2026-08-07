---
name: Bypass
about: A command that should have been refused but was allowed, or the reverse
title: ''
labels: bypass
---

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
