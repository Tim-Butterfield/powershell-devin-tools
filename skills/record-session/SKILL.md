---
name: record-session
description: "Append one telemetry row to the Session Log table in a markdown file at the end of an agent work session. Takes file= and session= arguments, records when, which session, which model, an outcome status and structured notes, and leaves the Disposition column for the user. USE FOR: record this session, log the session, append a session row, session log, telemetry row, finish by invoking record-session, end-of-session logging instruction in a ticket template. DO NOT USE FOR: resuming after a refusal (use aikit-continue or vcs-continue), diagnosing a broken hook install (use hooks-doctor), creating a session log file or table that does not exist yet, filling in the Disposition column."
---

# Record a session

## Invoked with two arguments, both required

```
Invoke the record-session skill with file=C:\tickets\PROJ-1234\Notes.md, session=Jira-Analysis
```

| Argument | Meaning |
| --- | --- |
| `file` | absolute path to the `.md` file that already contains the target table |
| `session` | the session name the caller passed |

Both names are lowercase, as written above.

Unlike the recovery skills in this repository, **this one is not invoked bare.** With either
argument missing, stop and say which one is missing. Do not infer a path from the
conversation, do not search for a likely session log, and do not proceed with a placeholder.

Two callers supply those arguments: an instruction line at the end of a ticket template, and
a user asking for it directly after ad-hoc work. Both are the same procedure.

## What this skill is for

One row, one session, appended to a table someone else owns. The row is telemetry — a record
that the session happened, what came of it, and what got in the way. It is read later in
aggregate, which is the whole reason the format is fixed: a column filled in freely is a
column nobody can count.

**This skill is the single writer for session logs, and this file is the contract for the row
format.** If another instruction describes the row differently, this file wins.

## Step 1 — check the arguments before opening anything

Stop and report, without touching the file, when:

- `file` is missing, or `session` is missing.
- The path contains `<` or `>`. That is an **unreplaced template tag** — `<ticket-id>`,
  `<PROJECT>`, `<path to notes>` — left in place because the caller's own substitution did not
  happen. Say which tag is unreplaced and ask for the real path. Never guess what it stood for.
- The file does not exist at that path.

**Never create the file.** A session log lives where its owner put it; a new one created from
a mistyped path is worse than a missing row, because it looks like a real log and collects
rows nobody will find. Report the path you were given and stop.

## Step 2 — find the table

The file must already contain, under a heading `## Session Log`, a markdown table with
exactly these columns:

```
| When | Session | Model | Status | Notes | Disposition |
```

If the heading is absent, or the heading is there but no table follows, **stop and report
it.** Do not add the heading, do not create the table, do not move or restructure anything to
make room for one. Say which of the two is missing so the user knows what to add.

## Step 3 — build the row

Six columns, in order. Every one of them prefers `unknown` to a guess.

### When

Date and time of recording, in the format `yyyy-MM-dd HH:mm`.

Which command to run depends on the shell you are already in. **Decide that first, before
running anything.** The tier is chosen by looking at the shell, never by trying one spelling,
being refused, and reaching for another — that is variant hunting, and it is the behaviour a
refusal is designed to discourage.

**Determine the shell mechanically:** if `$PSVersionTable` is present in the current session,
the shell is PowerShell; if it is not, it is not.

**Tier 1 — the current shell is PowerShell.** Run it bare, with no wrapper:

```
Get-Date -Format 'yyyy-MM-dd HH:mm'
```

A machine with these hooks installed is a PowerShell-shell machine by definition. Bare, this
is a single simple command naming no VCS, so both policies pass it through untouched. Wrapping
it in `pwsh -Command "..."` here is what gets it refused: a nested shell is refused on shape,
whatever is inside it.

**Tier 2 — the current shell is not PowerShell.** Run the wrapped form:

```
pwsh -NoProfile -Command "Get-Date -Format 'yyyy-MM-dd HH:mm'"
```

A non-PowerShell shell is outside these policies' scope, so the nested shape is not refused
there, and the wrapper is what keeps the output identical across operating systems.

**Tier 3 — the floor.** On a policy refusal, on any failure of the command, or if you cannot
tell which shell you are in: write `unknown`, note the reason in Notes, and stop. **Do not
supply the time from your own sense of when "now" is** — a model's idea of the current time is
not a clock, and a plausible wrong timestamp is worse in aggregate than an honest gap. Do not
look for a spelling that gets past a refusal, and do not route the command through a script
runner to dodge one.

The no-variant-hunting rule is about **policy refusals**. An ordinary failure is not a
refusal — Tier 2 reporting that `pwsh` is not installed is a missing program, not a guardrail
— but it lands in the same place: Tier 3, `unknown`, reason in Notes. Neither one licenses a
third spelling.

Times are **local to the machine doing the recording**, with no zone marker. Rows written from
different machines are therefore not directly comparable to the minute.

### Session

The value of the `session` argument, **verbatim**.

Not validated against any list. Not normalized, not case-corrected, not expanded, not
abbreviated, not rejected. If the caller passed `Jira-Analysis`, the cell reads
`Jira-Analysis`; if it passed `jira analysis (2nd pass)`, the cell reads
`jira analysis (2nd pass)`. Whether a name is a good one is the user's business, and the
guidance at the bottom of this file is advice for them, not a check for you.

### Model

The name of the model doing the recording — your own. If you are not certain what you are,
write `unknown`. A wrong model name is the one error here that quietly corrupts every
comparison the log exists to support.

### Status

Exactly one of these four words, lowercase:

| Status | Means |
| --- | --- |
| `complete` | the session's deliverable was finished, or its question was answered |
| `partial` | work ended before that point |
| `blocked` | policy hooks or the environment prevented completion |
| `no-change` | the session ran but nothing material came of it |

`blocked` is about being stopped, not about being slowed. A session that hit three refusals
and finished anyway is `complete` with `blocks=3` in Notes — that combination is exactly the
signal the log is for.

### Notes

Structured facts first, then short prose. A few sentences at most.

The structured conventions, included **only when they apply and can be counted**:

| Convention | Meaning |
| --- | --- |
| `blocks=<n>(vcs:<n>,aikit:<n>)` | how many hook refusals the session encountered, split by policy |
| `recover=<n>(@skill-name)` | recoveries made through a recovery skill, naming which |
| `tools=<comma list>` | MCP servers and tools used, e.g. `tools=TPLogMCP,aikit` |

Use `blocks=?` (or `recover=?`, `tools=?`) when the fact applies but you cannot state the
count confidently. A question mark is a usable data point; an invented number is not.

The prose says what was done or found. It never restates the instructions, the ticket text, or
this procedure.

**Table safety**, because one row can break the whole table:

- Single line. No newlines in the cell.
- Escape any literal pipe as `\|`.
- If a break is genuinely unavoidable, use `<br>`.

### Disposition

**Always empty.** Leave the cell blank — ` ` between the pipes, nothing else.

This column belongs to the user. They fill it in later, when they decide what the session was
worth. An agent never writes to it, never carries a value forward from a previous row, and
never fills it in because it looks unfinished. It is supposed to look unfinished.

## Step 4 — append, and change nothing else

Insert the row immediately after the **last existing row** of that table.

- Exactly **one** row per invocation.
- **Append-only.** Never edit, correct, reformat, re-sort or delete a row that is already
  there — including a row you wrote earlier in this same session, and including one that is
  visibly wrong. A wrong row is the user's to fix.
- Nothing else in the file changes. Not the heading, not the surrounding prose, not the column
  widths of existing rows, not trailing whitespace elsewhere, not the alignment of the header
  separator. If your editing tool would reflow the table, do not use it that way.

Then say what you wrote, so the row is visible in the transcript and not only in the file.

## Session vocabulary — advice, not validation

For the user, and offered only if they ask or if something is obviously drifting. None of this
licenses changing the value you were passed.

- **Keep names stable over time.** The log's value is comparison across sessions, and
  `Jira-Analysis` in March against `JiraAnalysis` in June compares as two things.
- **A `Jira-` style prefix is reserved for pipeline templates.** Names in that shape are
  expected to come from a template's instruction line rather than from a person typing.
- **A recurring ad-hoc name is a candidate for promotion.** If the same hand-typed name keeps
  appearing, that work has become routine enough to deserve a template of the user's own.

There is no list of permitted session names anywhere in this repository, and none should be
added. Recording what the caller actually passed is what makes an unexpected name visible in
the first place.

## Do not

- **Do not create anything.** Not the file, not the heading, not the table. Missing structure
  is reported, never repaired.
- **Do not guess.** An unknown time, model or count is written `unknown` or `?`. Every column
  has a spelling for "I do not know", and each is preferable to a confident fabrication.
- **Do not write Disposition.** See above.
- **Do not append a second row** because the first looked wrong. One invocation, one row.
