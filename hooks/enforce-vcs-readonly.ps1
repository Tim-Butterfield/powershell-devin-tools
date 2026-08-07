<#
.SYNOPSIS
Keeps Git and Mercurial read-only for the agent so that "Undo Changes" in Visual Studio is always a complete repair.

.DESCRIPTION
This script runs as a PreToolUse hook, directly or through devin-wrapper.ps1. It reads the hook JSON payload from standard input, parses the proposed PowerShell command, and classifies direct Git or Mercurial invocations before the agent executes them.

The policy exists to protect the baseline that "Undo Changes" restores to. That gesture reaches exactly one kind of state: tracked files whose working-tree content differs from HEAD. So the invariant enforced here is that no permitted command may move HEAD, change what is staged in the index, write refs, touch the stash, rewrite object storage, delete untracked files, change repository configuration, or leave the repository in a sticky mode such as an in-progress rebase, merge, or bisect.

"What is staged", not "the index file": `git status` may rewrite the index to refresh cached stat information, and that is accepted. It changes no staged content and nothing a restore would produce. Reading the invariant as "never writes the index file" would refuse the most common read there is while protecting nothing. A command that moves HEAD is treated as more dangerous than one that fails, because "Undo Changes" keeps working afterward and silently restores against the wrong baseline.

Nothing here writes. The agent changes working-tree files through its own file tools, where the edits stay visible for review; Git and Mercurial are limited to supplying knowledge. Restoring a file is therefore `git show HEAD:<path>` followed by an ordinary file write, not `git checkout`.

Classification is table-driven. Each subcommand carries a policy record evaluated by one common evaluator per CLI. Subcommands with no mutating mode use the `Open` model, where any option is accepted except those on the external-program denylist. Subcommands that have both read and write modes use the `Strict` model, where options are allowlisted with explicit arity, a read mode may be required, and bare positionals are constrained because that is where the write forms hide. Known-dangerous subcommands carry a `Blocked` record so the rejection can name the read that would have worked. Anything unrecognized is blocked.

Reads can still execute arbitrary programs through configured helpers, which is a separate hazard from repository mutation. Options such as `--ext-diff`, `--textconv`, `--upload-pack`, `--show-signature`, and `git grep -O` are denied on every subcommand regardless of model. The denylist holds long options only, because short options mean different things per subcommand: `-o` is `--others` to `git ls-files` and `-w` is `--ignore-all-space` to `git diff`, so a global short denylist would reject ordinary reads. Subcommands that need a short option blocked declare it themselves through BlockedShorts.

To widen the policy, add a row rather than a branch. Pick the model first: `Open` if the subcommand has no write form at all, `Strict` if it has both and the read form is distinguishable by options and positionals, `Blocked` if it belongs on the wrong side of the invariant and deserves an explanation. For a `Strict` row, declare each option's arity (`Flags` take none, `ValueOptions` consume the next token or an attached `=value`, and `OptionalValueOptions` accept an attached value but never consume the next token), then constrain positionals, since bare arguments are where write forms usually hide: `git tag <name>` creates, `git branch <name>` creates, `hg branch <name>` sets.

Where a positional means one thing in a read and another in a write, say which options select the read: `ModeTokens` lists them, `ModePatterns` covers attached forms such as `-n5`, and `PositionalMode 'RequireMode'` then admits positionals only once one has been seen. Put an option in that list only when the CLI's own documentation says it selects the read mode -- Git writes "Implies --list" for `--contains`, `--no-contains` and `--points-at`, and says nothing of the kind for `--sort` or `--format`. Guessing in either direction is expensive: too narrow refuses `git tag --contains HEAD "RELEASE*"`, which is a read, and too wide admits `git tag --sort=x v2.0`, which creates a tag. Write the `Hint` to follow the subcommand name so it reads as a sentence in both a standalone rejection and one appended to a reason.

Then add cases to test-enforce-vcs-readonly.ps1 covering both the read form being admitted and the adjacent write form still being refused, and run it. A policy change without a test case is how the first-arg gaps in the previous version survived.

.PARAMETER AsModule
Define the policy tables and functions without reading standard input or exiting. Dot-source with this switch to call Test-CommandLine directly, which is what lets a host evaluate the policy in-process instead of starting a separate PowerShell for every command.

.INPUTS
A hook JSON object on standard input. Devin Local sends `tool_input.command`; the Cascade shape this policy was originally written for sends `tool_info.command_line`. Either is accepted, so the hook works whether or not devin-wrapper.ps1 sits in front of it.

.OUTPUTS
No standard output on success. A blocked command writes a concise reason and the allowed alternative to standard error.

.NOTES
Exit code 0 allows the command to proceed. Exit code 2 blocks it. Terminal commands the user types directly do not pass through hooks.

The policy is fail-closed for commands that appear to invoke Git or Mercurial. It is a command-policy guardrail, not an OS-level sandbox; VCS configuration, aliases, and extensions can still have effects that command syntax alone cannot prove. Commands routed through `aikit script run` are out of scope by design, since this hook governs direct invocations only.
#>

param(
    [switch]$AsModule,
    [switch]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# This file is deployed by being copied. There is no package manager, no lockfile and no git
# checkout on the target machine, so the file has to be able to say what it is: `pwsh -File
# enforce-vcs-readonly.ps1 -Version` is the only way to tell a current copy from one that
# still blocks `git branch -a`. Each policy carries its own version because each can be
# deployed independently of the others.
$script:PolicyVersion = '1.1.0'

if ($Version -and -not $AsModule) {
    Write-Output "enforce-vcs-readonly.ps1 $script:PolicyVersion"
    exit 0
}

function New-Classification {
    param(
        [Parameter(Mandatory = $true)][bool]$Allowed,
        [Parameter(Mandatory = $true)][string]$Reason
    )

    [pscustomobject]@{
        Allowed = $Allowed
        Reason = $Reason
    }
}

function New-Policy {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Open', 'Strict', 'Blocked')][string]$Model,
        [string[]]$Flags = @(),
        [string[]]$ValueOptions = @(),
        [string[]]$OptionalValueOptions = @(),
        [string[]]$AttachedPatterns = @(),
        [string[]]$BlockedShorts = @(),
        [string[]]$ModeTokens = @(),
        [string[]]$ModePatterns = @(),
        [bool]$RequireMode = $false,
        [ValidateSet('Any', 'None', 'RequireMode', 'Allowlist')][string]$PositionalMode = 'Any',
        [string[]]$PositionalAllowlist = @(),
        [int]$MinPositionals = 0,
        [int]$MaxPositionals = [int]::MaxValue,
        [string]$PositionalRejectPattern = '',
        [bool]$RequireLeadingPositional = $false,
        [string]$Hint = ''
    )

    [pscustomobject]@{
        Model = $Model
        Flags = $Flags
        ValueOptions = $ValueOptions
        OptionalValueOptions = $OptionalValueOptions
        AttachedPatterns = $AttachedPatterns
        BlockedShorts = $BlockedShorts
        ModeTokens = $ModeTokens
        ModePatterns = $ModePatterns
        RequireMode = $RequireMode
        PositionalMode = $PositionalMode
        PositionalAllowlist = $PositionalAllowlist
        MinPositionals = $MinPositionals
        MaxPositionals = $MaxPositionals
        PositionalRejectPattern = $PositionalRejectPattern
        RequireLeadingPositional = $RequireLeadingPositional
        Hint = $Hint
    }
}

# Options that can write a file or run an external program. Denied on every subcommand,
# in both CLIs, regardless of policy model. Long forms only: short options mean different
# things per subcommand, so those are declared per policy via BlockedShorts.
$script:DeniedOptionNames = @(
    '--config', '--config-env', '--debugger', '--edit', '--exec', '--exec-path',
    '--ext-diff', '--filters', '--gpg-sign', '--lost-found', '--open-files-in-pager',
    '--output', '--output-directory', '--pager', '--profile', '--receive-pack',
    '--show-signature', '--textconv', '--upload-pack',
    # `git status --help` is not inline usage: Git delegates it to the help system, which
    # launches the configured man or web viewer. That is an external program, which is the
    # very thing this list exists to refuse. `-h` prints usage inline and is unaffected.
    '--help'
)
$script:DeniedOptionPrefixes = @(
    '--exec', '--ext-diff', '--output', '--receive-pack', '--textconv', '--upload-pack'
)

# Options that begin with a denied prefix but are ordinary read formatting. `git diff
# --output-indicator-new=+` changes one character of the diff markers; it writes nothing and
# runs nothing, and refusing it is the expensive kind of mistake. The prefix rule is kept --
# it still catches unknown variants of the writing options -- and the known-safe collisions
# are named here instead. Add to this list only with a corpus case showing the option is a
# read.
$script:DeniedPrefixExceptions = @(
    '--output-indicator-new', '--output-indicator-old', '--output-indicator-context'
)

function Test-DeniedOption {
    param([string]$Name)

    if ($Name -in $script:DeniedOptionNames) {
        return $true
    }
    # Checked before the prefix rule, never before the exact-name list: an exception must
    # never be able to re-admit an option that is denied outright.
    if ($Name -in $script:DeniedPrefixExceptions) {
        return $false
    }
    foreach ($prefix in $script:DeniedOptionPrefixes) {
        if ($Name.StartsWith($prefix)) {
            return $true
        }
    }
    # Both CLIs accept unambiguous long-option abbreviations, so --ext-di reaches --ext-diff
    # and --out reaches --output. Any option a denied name could be abbreviated from is
    # refused too. This costs nothing in practice: real read options diverge from these
    # names within a character or two, so --oneline, --stat and --pretty are unaffected.
    if ($Name.StartsWith('--') -and $Name.Length -gt 2) {
        foreach ($denied in $script:DeniedOptionNames) {
            if ($denied.StartsWith($Name)) {
                return $true
            }
        }
    }
    return $false
}

function New-OpenPolicies {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Table,
        [Parameter(Mandatory = $true)][string[]]$Subcommands
    )

    foreach ($subcommand in $Subcommands) {
        $Table[$subcommand] = New-Policy -Model 'Open'
    }
}

function New-BlockedPolicies {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Table,
        [Parameter(Mandatory = $true)][hashtable]$Hints
    )

    foreach ($subcommand in $Hints.Keys) {
        $Table[$subcommand] = New-Policy -Model 'Blocked' -Hint ([string]$Hints[$subcommand])
    }
}

# --- Git policy table -------------------------------------------------------

$script:GitPolicies = @{}

# Subcommands with no mutating mode. Any option is accepted except the denylist above.
New-OpenPolicies $script:GitPolicies @(
    'annotate', 'blame', 'cat-file', 'check-attr', 'check-ignore', 'check-mailmap',
    'check-ref-format', 'cherry', 'count-objects', 'describe', 'diff', 'diff-files',
    'diff-index', 'diff-tree', 'for-each-ref', 'fsck', 'log', 'ls-files', 'ls-tree',
    'merge-base', 'name-rev', 'range-diff', 'rev-list', 'rev-parse', 'shortlog', 'show',
    'show-branch', 'show-ref', 'status', 'var', 'version', 'whatchanged'
)

# `git grep -O` opens the results in a pager or editor of the caller's choosing.
$script:GitPolicies['grep'] = New-Policy -Model 'Open' -BlockedShorts @('-O')

# Bare `git branch` lists. A bare positional creates a branch, so patterns require list mode.
# `-l` is excluded because it meant --create-reflog in older Git.
#
# --contains, --no-contains, --merged and --no-merged count as list mode: Git's own
# documentation says each "Implies --list", so a pattern following one is a filter and cannot
# be a branch name. --points-at and --sort are NOT included, because their documentation makes
# no such statement -- and if they do not switch mode, a trailing positional is a branch name.
# Each option follows what its own documentation says, rather than what looks consistent.
$script:GitPolicies['branch'] = New-Policy -Model 'Strict' `
    -Flags @('-a', '--all', '-r', '--remotes', '-v', '-vv', '--verbose', '-q', '--quiet',
             '--list', '--show-current', '-i', '--ignore-case', '--color', '--no-color',
             '--column', '--no-column', '--abbrev', '--no-abbrev', '--omit-empty') `
    -ValueOptions @('--contains', '--no-contains', '--points-at', '--sort', '--format') `
    -OptionalValueOptions @('--merged', '--no-merged', '--color', '--column', '--abbrev') `
    -ModeTokens @('--list', '--contains', '--no-contains', '--merged', '--no-merged') `
    -PositionalMode 'RequireMode' `
    -Hint 'lists branches only. Use "git branch", "git branch -a", "git branch --list <pattern>", or a filter such as "git branch --contains <commit> <pattern>". Creating, deleting, moving, or retargeting a branch moves a ref that "Undo Changes" cannot restore'

# Bare `git tag` lists. A bare positional creates a tag, so patterns require list mode.
#
# --contains, --no-contains, --points-at and -n<num> each count as list mode: Git's own
# documentation says every one of them "Implies --list", so a pattern following one is a
# filter and cannot be a tag name. --merged, --no-merged, --sort and --format are NOT
# included -- their documentation makes no such statement, and if they do not switch mode
# then `git tag --sort=x v2.0` creates the tag v2.0.
#
# Note this differs from the branch policy above, which includes --merged and excludes
# --points-at. That asymmetry is not an oversight: it is what each command's documentation
# says, and the two must not be harmonized toward each other.
$script:GitPolicies['tag'] = New-Policy -Model 'Strict' `
    -Flags @('-l', '--list', '-i', '--ignore-case', '--color', '--no-color', '--column',
             '--no-column', '--omit-empty') `
    -ValueOptions @('--contains', '--no-contains', '--points-at', '--sort', '--format') `
    -OptionalValueOptions @('--merged', '--no-merged', '--color', '--column') `
    -AttachedPatterns @('^-n\d*$') `
    -ModeTokens @('-l', '--list', '--contains', '--no-contains', '--points-at') `
    -ModePatterns @('^-n\d*$') `
    -PositionalMode 'RequireMode' `
    -Hint 'lists tags only. Use "git tag", "git tag -l <pattern>", or a filter such as "git tag --contains <commit> <pattern>". Creating or deleting a tag writes a ref'

# `git config <name> <value>` writes, so the first positional must be a read verb.
#
# --global, --local, --system and --worktree ARE permitted here, and that is deliberately the
# opposite of the hg config policy below. In Git these flags only select which file a read
# consults: `git config --global --get user.email` is a read, and the corpus asserts it. In
# Mercurial the same-looking flags each enable edit mode on their own. The two policies must
# not be harmonized in either direction -- they are correct because the CLIs differ.
$script:GitPolicies['config'] = New-Policy -Model 'Strict' `
    -Flags @('--list', '-l', '--show-origin', '--show-scope', '--show-names', '--null', '-z',
             '--name-only', '--global', '--local', '--system', '--worktree', '--includes',
             '--no-includes', '--fixed-value', '--all', '--url') `
    -ValueOptions @('--get', '--get-all', '--get-regexp', '--get-urlmatch', '--get-color',
                    '--get-colorbool', '--default', '--type', '--file', '-f', '--blob') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('get', 'list', 'get-all', 'get-regexp', 'get-urlmatch') `
    -MaxPositionals 2 `
    -Hint 'reads configuration only. Use "git config list", "git config get <name>", or "git config --get <name>", optionally with --global or --local. Configuration changes are invisible to "Undo Changes"'

# Local remote metadata only. `git remote show` contacts the network by default.
$script:GitPolicies['remote'] = New-Policy -Model 'Strict' `
    -Flags @('-v', '--verbose', '--all', '--push') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('get-url') `
    -MaxPositionals 2 `
    -Hint 'reads local remote configuration only. Use "git remote", "git remote -v", or "git remote get-url <name>"'

# Bare `git stash` is `stash push`, so a read verb is mandatory.
# --include-untracked and -u are `stash push` options with no meaning for list or show, and
# leaving them here let `git stash --include-untracked list` through as an implicit push.
$script:GitPolicies['stash'] = New-Policy -Model 'Strict' `
    -Flags @('-p', '--patch', '--stat', '--name-only', '--numstat') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('list', 'show') `
    -MinPositionals 1 `
    -MaxPositionals 2 `
    -RequireLeadingPositional $true `
    -Hint 'inspects the stash only. Use "git stash list" or "git stash show". Pushing or popping a stash moves your working-tree changes somewhere "Undo Changes" cannot see'

$script:GitPolicies['worktree'] = New-Policy -Model 'Strict' `
    -Flags @('-v', '--verbose', '--porcelain', '-z') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('list') `
    -MinPositionals 1 `
    -MaxPositionals 1 `
    -Hint 'lists worktrees only. Use "git worktree list"'

$script:GitPolicies['submodule'] = New-Policy -Model 'Strict' `
    -Flags @('--cached', '--recursive', '--files', '--quiet', '-q') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('status', 'summary') `
    -MinPositionals 1 `
    -MaxPositionals 2 `
    -Hint 'reports submodule state only. Use "git submodule status" or "git submodule summary"'

$script:GitPolicies['notes'] = New-Policy -Model 'Strict' `
    -Flags @('--porcelain') `
    -ValueOptions @('--ref') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('list', 'show', 'get-ref') `
    -MinPositionals 1 `
    -MaxPositionals 2 `
    -Hint 'reads notes only. Use "git notes list" or "git notes show <object>". Notes are refs, so adding or removing one writes to the repository'

# Bare `git reflog` is `reflog show`. `expire` and `delete` destroy the recovery record.
$script:GitPolicies['reflog'] = New-Policy -Model 'Strict' `
    -Flags @('--all', '--no-abbrev', '--abbrev', '--relative-date', '--date') `
    -ValueOptions @('--date', '--format', '-n', '--max-count') `
    -OptionalValueOptions @('--abbrev') `
    -AttachedPatterns @('^-\d+$') `
    -PositionalMode 'Allowlist' `
    -PositionalAllowlist @('show', 'list') `
    -MaxPositionals 2 `
    -Hint 'reads the reflog only. Use "git reflog" or "git reflog show <ref>". Expiring or deleting entries destroys the record that makes ref mistakes recoverable'

# Safe as a pure hash computation. `-w` would write the object store and is absent by design.
$script:GitPolicies['hash-object'] = New-Policy -Model 'Strict' `
    -Flags @('--stdin', '--no-filters', '--literally') `
    -ValueOptions @('-t', '--path') `
    -Hint 'computes an object id only. The -w form writes to object storage and is not permitted'

# Reading HEAD is fine; a second positional sets the ref.
$script:GitPolicies['symbolic-ref'] = New-Policy -Model 'Strict' `
    -Flags @('-q', '--quiet', '--short') `
    -MaxPositionals 1 `
    -Hint 'reads a symbolic ref only. Use "git symbolic-ref HEAD". Supplying a target value writes the ref'

New-BlockedPolicies $script:GitPolicies @{
    'add' = 'stages content. the agent should edit files directly instead, so the change stays visible as an unstaged diff'
    'am' = 'applies a mailbox and can leave an in-progress state that needs "git am --abort" to escape'
    'apply' = 'writes working-tree files outside the agent''s own edit stream. Use "git show" or "git diff" to read the patch instead'
    'archive' = 'writes an archive file. Use "git show <rev>:<path>" to read content'
    'bisect' = 'detaches HEAD and leaves the repository in bisect mode until "git bisect reset". "Undo Changes" would then restore files against the wrong commit. Use "git log", "git rev-list", or "git show" to inspect history'
    'checkout' = 'moves HEAD or overwrites files. Read the committed content with "git show <rev>:<path>" and write the file through the agent''s file tools so the edit is reviewable'
    'cherry-pick' = 'creates commits and can stop mid-sequence needing "git cherry-pick --abort"'
    'clean' = 'deletes untracked files. Nothing restores them and "Undo Changes" never sees them'
    'clone' = 'writes a new repository'
    'commit' = 'moves HEAD. The change becomes the baseline, so "Undo Changes" would show nothing to undo'
    'credential' = 'interacts with credential storage'
    'daemon' = 'starts a server'
    'fetch' = 'writes objects, remote-tracking refs, and FETCH_HEAD. Reading history does not require it'
    'filter-branch' = 'rewrites history'
    'gc' = 'rewrites object storage and can discard the dangling objects and reflog entries that make other mistakes recoverable'
    'init' = 'creates a repository'
    'ls-remote' = 'contacts the network and can stall on a credential or host-key prompt. Use "git remote get-url" and "git for-each-ref" for local remote-tracking data'
    'merge' = 'moves HEAD and can leave MERGE_HEAD set, so later commands behave oddly with no visible cause'
    'mergetool' = 'launches an external tool and writes files'
    'mv' = 'rewrites the index and moves files'
    'pack-objects' = 'writes object storage'
    'prune' = 'discards unreachable objects, removing the recovery path for ref mistakes'
    'pull' = 'fetches and then merges or rebases, moving HEAD'
    'push' = 'publishes to a remote'
    'read-tree' = 'overwrites the index'
    'rebase' = 'rewrites history, moves HEAD, and can leave an in-progress rebase that needs "git rebase --abort"'
    'reflog-expire' = 'destroys the reflog'
    'repack' = 'rewrites object storage'
    'replace' = 'creates replacement refs that silently change what later reads return'
    'reset' = 'moves HEAD or rewrites the index'
    'restore' = 'overwrites working-tree or staged content. Read with "git show <rev>:<path>" and write the file through the agent''s file tools instead'
    'revert' = 'creates a commit, which moves HEAD'
    'rm' = 'deletes files and rewrites the index'
    'send-email' = 'sends mail'
    'sparse-checkout' = 'rewrites the working tree and index'
    'stage' = 'stages content'
    'switch' = 'moves HEAD. "Undo Changes" would then restore against a different branch'
    'update-index' = 'rewrites the index directly'
    'update-ref' = 'writes refs'
    'write-tree' = 'writes object storage'
}

# --- Mercurial policy table -------------------------------------------------

$script:HgPolicies = @{}

New-OpenPolicies $script:HgPolicies @(
    'annotate', 'blame', 'branches', 'children', 'diff', 'files', 'glog', 'grep', 'heads',
    'id', 'identify', 'locate', 'log', 'manifest', 'parents', 'paths', 'root',
    'status', 'summary', 'tags', 'verify', 'version'
)

# Both write a file with -o/--output; the long form is already denied globally.
$script:HgPolicies['cat'] = New-Policy -Model 'Open' -BlockedShorts @('-o')
$script:HgPolicies['export'] = New-Policy -Model 'Open' -BlockedShorts @('-o')

# Bare `hg branch` prints the current branch name; one positional sets it.
$script:HgPolicies['branch'] = New-Policy -Model 'Strict' `
    -PositionalMode 'None' `
    -Hint 'prints the current branch only. Use "hg branch" with no arguments, or "hg branches" to list. Naming a branch writes .hg/branch'

# Bare `hg bookmarks` lists; one positional creates a bookmark.
$script:HgPolicies['bookmarks'] = New-Policy -Model 'Strict' `
    -Flags @('-l', '--list') `
    -PositionalMode 'None' `
    -Hint 'lists bookmarks only. Use "hg bookmarks" with no arguments'

# `hg config x.y=z` writes, so any positional carrying an assignment is refused. Every scope
# flag also enables edit mode on its own: Mercurial's find_edit_level returns a level when
# ANY of --edit/--local/--global/--shared/--non-shared is present, and edit_config then opens
# an editor and creates the file from a template when none exists. The flags select which
# file is edited; they do not decide whether an edit happens. Verified against Mercurial
# 7.2.3, mercurial/configuration/command.py.
#
# showconfig and debugconfig are aliases of this same command -- one implementation, one
# option set, declared as `config|showconfig|debugconfig` -- so they carry the same policy.
# Leaving showconfig on the Open model was the same hole through a different name.
$script:HgConfigPolicy = New-Policy -Model 'Strict' `
    -Flags @('-u', '--untrusted', '--debug', '--source') `
    -ValueOptions @('-T', '--template') `
    -BlockedShorts @('-e', '-l', '-g') `
    -PositionalRejectPattern '=' `
    -Hint 'reads configuration only. Use "hg config", "hg config <section.name>", or add --source. The --edit, --local, --global, --shared and --non-shared forms each open an editor and can create a config file, and the assignment form changes configuration invisibly to "Undo Changes"'

foreach ($configAlias in @('config', 'showconfig', 'debugconfig')) {
    $script:HgPolicies[$configAlias] = $script:HgConfigPolicy
}

# Reporting phases is a read; -p/-d/-s/-f change them.
$script:HgPolicies['phase'] = New-Policy -Model 'Strict' `
    -ValueOptions @('-r', '--rev') `
    -Hint 'reports phases only. Use "hg phase -r <rev>". The --public, --draft, --secret, and --force forms rewrite phase state'

$script:HgPolicies['resolve'] = New-Policy -Model 'Strict' `
    -Flags @('-l', '--list') `
    -ModeTokens @('-l', '--list') `
    -RequireMode $true `
    -PositionalMode 'None' `
    -Hint 'lists unresolved files only. Use "hg resolve --list". Other forms re-run merges and write files'

New-BlockedPolicies $script:HgPolicies @{
    'add' = 'schedules files for addition'
    'addremove' = 'schedules additions and removals'
    'backout' = 'creates a commit that reverses another'
    'bisect' = 'changes the working directory parent and leaves bisect state until "hg bisect --reset"'
    'branchmap' = 'rewrites branch state'
    'ci' = 'commits, which moves the working directory parent'
    'clone' = 'writes a new repository'
    'commit' = 'commits, which moves the working directory parent, so "Undo Changes" would show nothing to undo'
    'forget' = 'unschedules tracked files'
    'graft' = 'copies changesets and can leave an interrupted graft'
    'histedit' = 'rewrites history'
    'import' = 'applies patches and commits'
    'incoming' = 'contacts the network. Use "hg log" for local history'
    'init' = 'creates a repository'
    'merge' = 'sets a second parent and writes files'
    'outgoing' = 'contacts the network'
    'patch' = 'applies a patch to the working directory'
    'pull' = 'writes changesets into the repository'
    'purge' = 'deletes untracked files, which nothing restores'
    'push' = 'publishes to a remote'
    'qpop' = 'unapplies patches from the working directory'
    'qpush' = 'applies patches to the working directory'
    'recover' = 'rolls back an interrupted transaction'
    'remove' = 'deletes files and schedules the removal'
    'rename' = 'moves files and records the rename'
    'revert' = 'overwrites working-directory files. Read committed content with "hg cat -r <rev> <file>" and write the file through the agent''s file tools instead'
    'rm' = 'deletes files and schedules the removal'
    'rollback' = 'undoes the last transaction, changing the baseline'
    'serve' = 'starts a server'
    'shelve' = 'moves working-directory changes somewhere "Undo Changes" cannot see'
    'strip' = 'destroys changesets'
    'tag' = 'creates a tag and commits it'
    'transplant' = 'copies changesets'
    'unshelve' = 'restores shelved changes over the working directory'
    'up' = 'changes the working directory parent, so "Undo Changes" would restore against a different revision'
    'update' = 'changes the working directory parent, so "Undo Changes" would restore against a different revision'
}

# --- Shared evaluator -------------------------------------------------------

function Test-ShortOptionCluster {
    param(
        [string]$Token,
        [string[]]$BlockedShorts
    )

    if ($BlockedShorts.Count -eq 0 -or -not $Token.StartsWith('-') -or $Token.StartsWith('--')) {
        return $false
    }

    $cluster = $Token.Substring(1)
    if ($cluster -cnotmatch '^[A-Za-z]+$') {
        # An attached value: -o=out.txt, -o/tmp/out, -ofile. The option still takes effect,
        # so the leading option spelling decides, not the whole token. Matching only the
        # exact token here is what let "hg cat -o=out.txt" through.
        if ($Token -cin $BlockedShorts) {
            return $true
        }
        foreach ($blocked in $BlockedShorts) {
            if ($Token.StartsWith($blocked)) {
                return $true
            }
        }
        return $false
    }
    foreach ($blocked in $BlockedShorts) {
        $letter = $blocked.Substring(1)
        if ($cluster.Contains($letter)) {
            return $true
        }
    }
    return $false
}

function Test-SubcommandPolicy {
    param(
        [string]$Cli,
        [string]$Subcommand,
        [pscustomobject]$Policy,
        [string[]]$Arguments
    )

    # Hints are written to follow the subcommand name, so they read as a sentence whether
    # they stand alone or follow a rejection reason.
    $hintSentence = if ($Policy.Hint) { "$Cli $Subcommand $($Policy.Hint)." } else { '' }

    if ($Policy.Model -eq 'Blocked') {
        return New-Classification $false $hintSentence
    }

    # Some subcommands bind options appearing BEFORE the verb to an implicit write form:
    # `git stash --include-untracked list` is `stash push --include-untracked -- list`, which
    # stashes the working tree and treats the verb as a pathspec. Collecting options and
    # positionals without regard to order cannot see that, so those policies require the read
    # verb to come first.
    if ($Policy.RequireLeadingPositional) {
        if ($Arguments.Count -eq 0 -or $Arguments[0].StartsWith('-')) {
            return New-Classification $false "$Cli $Subcommand requires its read verb as the first argument; an option before the verb selects the write form. $hintSentence"
        }
    }

    $positionals = New-Object System.Collections.Generic.List[string]
    $modeSeen = $false
    $index = 0

    while ($index -lt $Arguments.Count) {
        $token = $Arguments[$index]

        if ($token -ceq '--') {
            if ($Policy.Model -ne 'Open') {
                return New-Classification $false "$Cli $Subcommand does not support a path separator in an approved read form. $hintSentence"
            }
            break
        }

        if (-not $token.StartsWith('-') -or $token -ceq '-') {
            $positionals.Add($token)
            $index++
            continue
        }

        if (Test-ShortOptionCluster $token $Policy.BlockedShorts) {
            return New-Classification $false "$Cli $Subcommand option '$token' can write output or run an external program. Re-run ""$Cli $Subcommand"" without it."
        }

        if ($token.StartsWith('--')) {
            $name = $token
            $hasAttachedValue = $false
            $separator = $token.IndexOf('=')
            if ($separator -ge 0) {
                $name = $token.Substring(0, $separator)
                $hasAttachedValue = $true
            }
            $name = $name.ToLowerInvariant()

            if (Test-DeniedOption $name) {
                # Naming the alternative matters: the standing framing tells the agent to use
                # the read form named above, and for an Open-model subcommand there is no
                # policy Hint to supply one. Without this the message sent the agent looking
                # for guidance that was not there, which is how thrashing starts.
                $alternative = if ($name -eq '--help' -or '--help'.StartsWith($name)) {
                    "Use ""$Cli $Subcommand -h"" for inline usage; '--help' hands off to the configured man or web viewer."
                } else {
                    "Re-run ""$Cli $Subcommand"" without it."
                }
                return New-Classification $false "$Cli $Subcommand option '$name' can write output or run an external program. $alternative"
            }

            if ($Policy.Model -eq 'Open') {
                $index++
                continue
            }

            if ($name -in $Policy.ValueOptions) {
                if ($hasAttachedValue) {
                    $index++
                } else {
                    if ($index + 1 -ge $Arguments.Count) {
                        return New-Classification $false "$Cli $Subcommand option '$name' is missing its value."
                    }
                    $index += 2
                }
            } elseif ($name -in $Policy.OptionalValueOptions) {
                $index++
            } elseif ($name -in $Policy.Flags) {
                if ($hasAttachedValue) {
                    return New-Classification $false "$Cli $Subcommand option '$name' does not take a value in an approved read form."
                }
                $index++
            } else {
                return New-Classification $false "$Cli $Subcommand option '$name' is not part of an approved read form. $hintSentence"
            }

            if ($name -in $Policy.ModeTokens) {
                $modeSeen = $true
            }
            continue
        }

        if ($Policy.Model -eq 'Open') {
            $index++
            continue
        }

        if ($token -cin $Policy.ValueOptions) {
            if ($index + 1 -ge $Arguments.Count) {
                return New-Classification $false "$Cli $Subcommand option '$token' is missing its value."
            }
            $index += 2
        } elseif ($token -cin $Policy.OptionalValueOptions -or $token -cin $Policy.Flags) {
            $index++
        } else {
            $matched = $false
            foreach ($pattern in $Policy.AttachedPatterns) {
                if ($token -cmatch $pattern) {
                    $matched = $true
                    break
                }
            }
            if (-not $matched) {
                return New-Classification $false "$Cli $Subcommand option '$token' is unrecognized, bundled, or not part of an approved read form. $hintSentence"
            }
            $index++
        }

        if ($token -cin $Policy.ModeTokens) {
            $modeSeen = $true
        }
        foreach ($modePattern in $Policy.ModePatterns) {
            if ($token -cmatch $modePattern) {
                $modeSeen = $true
                break
            }
        }
    }

    if ($Policy.Model -eq 'Open') {
        return New-Classification $true "approved read-only $Cli subcommand '$Subcommand'"
    }

    if ($Policy.RequireMode -and -not $modeSeen) {
        return New-Classification $false "$Cli $Subcommand requires an explicit read mode. $hintSentence"
    }

    switch ($Policy.PositionalMode) {
        'None' {
            if ($positionals.Count -gt 0) {
                return New-Classification $false "$Cli $Subcommand takes no arguments in an approved read form. $hintSentence"
            }
        }
        'RequireMode' {
            if ($positionals.Count -gt 0 -and -not $modeSeen) {
                return New-Classification $false "$Cli $Subcommand with a bare argument selects a write form. $hintSentence"
            }
        }
        'Allowlist' {
            if ($positionals.Count -gt 0 -and $positionals[0].ToLowerInvariant() -notin $Policy.PositionalAllowlist) {
                return New-Classification $false "$Cli $Subcommand '$($positionals[0])' is not an approved read form. $hintSentence"
            }
        }
    }

    if ($positionals.Count -lt $Policy.MinPositionals) {
        return New-Classification $false "$Cli $Subcommand requires an explicit read form. $hintSentence"
    }
    if ($positionals.Count -gt $Policy.MaxPositionals) {
        return New-Classification $false "$Cli $Subcommand has more arguments than an approved read form accepts. $hintSentence"
    }
    if ($Policy.PositionalRejectPattern -ne '') {
        foreach ($positional in $positionals) {
            if ($positional -match $Policy.PositionalRejectPattern) {
                return New-Classification $false "$Cli $Subcommand argument '$positional' selects a write form. $hintSentence"
            }
        }
    }

    New-Classification $true "approved read-only $Cli form '$Subcommand'"
}

# --- Command parsing --------------------------------------------------------

function Get-ExecutableKind {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)

    $name = $CommandAst.GetCommandName()
    if ([string]::IsNullOrWhiteSpace($name)) {
        return $null
    }

    # GetFileName does not treat \ as a separator off Windows, so a Windows path or a
    # PowerShell module qualifier would arrive whole and match nothing.
    $normalized = $name.Replace('\', '/')
    try {
        $leaf = [System.IO.Path]::GetFileName($normalized)
    } catch {
        $leaf = $normalized
    }
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        $leaf = $normalized
    }

    # chg is Mercurial's command-server client and runs the same commands. The git-* forms
    # are plumbing executables: git-update-ref and git-hash-object write refs and object
    # storage directly, taking arguments no subcommand policy here describes.
    #
    # Windows resolves several executable extensions from PATHEXT, so git.cmd and hg.bat reach
    # the same programs. .ps1 belongs here too: a PowerShell script is a routine wrapper
    # mechanism, and `git.ps1 commit` was classified as a non-VCS command and allowed outright
    # -- it slipped the text-pattern fallback as well, so nothing caught it.
    switch -Regex ($leaf.ToLowerInvariant()) {
        '^(git)(\.(exe|cmd|bat|com|ps1))?$' { return 'git' }
        '^(hg|chg)(\.(exe|cmd|bat|com|ps1))?$' { return 'hg' }
        '^git-[a-z0-9][a-z0-9-]*(\.(exe|cmd|bat|com|ps1))?$' { return 'git-plumbing' }
        default { return $null }
    }
}

function ConvertTo-LiteralArguments {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)

    $values = New-Object System.Collections.Generic.List[string]
    foreach ($element in $CommandAst.CommandElements) {
        # A parenthesised group is not decoration in PowerShell: --format=%(refname) parses
        # as an expression and would run "refname" as a command, so it is rejected here
        # rather than classified. The working form is quoted: --format='%(refname)'.
        $dynamic = @($element.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.VariableExpressionAst] -or
            $node -is [System.Management.Automation.Language.SubExpressionAst] -or
            $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -or
            $node -is [System.Management.Automation.Language.ParenExpressionAst] -or
            $node -is [System.Management.Automation.Language.CommandAst]
        }, $true))
        if ($dynamic.Count -gt 0) {
            # Name the fix. `--format=%(refname:short)` is an everyday Git idiom, and the
            # quoted spelling is permitted, so a refusal that does not say "quote it" leaves
            # the agent with a working command it cannot discover.
            $parenthesised = @($dynamic | Where-Object {
                $_ -is [System.Management.Automation.Language.ParenExpressionAst] -or
                $_ -is [System.Management.Automation.Language.SubExpressionAst]
            })
            if ($parenthesised.Count -gt 0) {
                throw "the argument '$($element.Extent.Text)' contains an unquoted parenthesised group, which PowerShell evaluates as a command instead of passing through. Quote the value -- for example --format=""%(refname:short)"" -- and the same command is permitted"
            }
            throw "the argument '$($element.Extent.Text)' is built at runtime, so it cannot be checked. Write the value out literally"
        }

        # A comma in an argument, as in "blame -L 10,40", parses as an array literal.
        # Constant elements carry no execution, so they are rejoined as the single literal
        # the native command would have received.
        if ($element -is [System.Management.Automation.Language.ArrayLiteralAst]) {
            $parts = New-Object System.Collections.Generic.List[string]
            foreach ($item in $element.Elements) {
                if ($item -isnot [System.Management.Automation.Language.ConstantExpressionAst] -or $null -eq $item.Value) {
                    throw "unsupported array element '$($item.Extent.Text)'"
                }
                $parts.Add([System.Convert]::ToString($item.Value, [System.Globalization.CultureInfo]::InvariantCulture))
            }
            $values.Add(($parts -join ','))
            continue
        }

        if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $values.Add([string]$element.Value)
            continue
        }
        if ($element -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and @($element.NestedExpressions).Count -eq 0) {
            $values.Add([string]$element.Value)
            continue
        }
        if ($element -is [System.Management.Automation.Language.ConstantExpressionAst] -and $null -ne $element.Value) {
            $values.Add([System.Convert]::ToString($element.Value, [System.Globalization.CultureInfo]::InvariantCulture))
            continue
        }
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $text = $element.Extent.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($text)) {
                throw 'empty command parameter'
            }
            $values.Add($text)
            continue
        }

        throw "unsupported executable command element '$($element.Extent.Text)'"
    }
    $values.ToArray()
}

function Get-GitInvocation {
    param([string[]]$Arguments)

    $index = 1
    while ($index -lt $Arguments.Count) {
        $arg = $Arguments[$index]
        $lower = $arg.ToLowerInvariant()

        # Matched by prefix, not equality. The attached spelling already failed the
        # unrecognized-option check at the end of this loop, but only incidentally: a future
        # permissive fallback there would reopen it silently. Say it explicitly instead.
        if ($arg -ceq '-c' -or $arg.StartsWith('-c')) {
            return New-Classification $false "git global option '$arg' can alter command behavior."
        }
        if ($arg -ceq '-C') {
            if ($index + 1 -ge $Arguments.Count) {
                return New-Classification $false "git global option '-C' is missing its path."
            }
            $index += 2
            continue
        }
        if ($lower -in @('--git-dir', '--work-tree', '--namespace')) {
            if ($index + 1 -ge $Arguments.Count) {
                return New-Classification $false "git global option '$arg' is missing its value."
            }
            $index += 2
            continue
        }
        if ($lower -match '^--(git-dir|work-tree|namespace)=') {
            $index++
            continue
        }
        if ($lower -in @('--config-env', '--exec-path') -or $lower -match '^--(config-env|exec-path)=') {
            return New-Classification $false "git global option '$arg' can alter command behavior or run an external program."
        }
        if ($lower -in @('-p', '--paginate')) {
            return New-Classification $false "git global option '$arg' launches a pager."
        }
        if ($lower -in @('--no-pager', '--no-optional-locks', '--no-replace-objects',
                         '--literal-pathspecs', '--glob-pathspecs', '--noglob-pathspecs',
                         '--icase-pathspecs', '--bare')) {
            $index++
            continue
        }
        if ($lower -in @('--version', '-v')) {
            if ($index -ne $Arguments.Count - 1) {
                return New-Classification $false 'git version option must be used alone.'
            }
            return [pscustomobject]@{ Allowed = $true; Reason = 'git version query'; Subcommand = 'version'; Remaining = @() }
        }
        if ($arg.StartsWith('-')) {
            return New-Classification $false "unrecognized git global option '$arg'."
        }
        break
    }

    if ($index -ge $Arguments.Count) {
        return New-Classification $false 'git subcommand is missing.'
    }

    $remaining = if ($index + 1 -lt $Arguments.Count) {
        @($Arguments[($index + 1)..($Arguments.Count - 1)])
    } else {
        @()
    }
    [pscustomobject]@{
        Allowed = $true
        Reason = 'git invocation parsed'
        Subcommand = $Arguments[$index].ToLowerInvariant()
        Remaining = $remaining
    }
}

function Get-HgInvocation {
    param([string[]]$Arguments)

    $index = 1
    while ($index -lt $Arguments.Count) {
        $arg = $Arguments[$index]
        $lower = $arg.ToLowerInvariant()

        if ($arg -ceq '-R' -or $lower -in @('--repository', '--cwd', '--encoding', '--encodingmode', '--color')) {
            if ($index + 1 -ge $Arguments.Count) {
                return New-Classification $false "hg global option '$arg' is missing its value."
            }
            $index += 2
            continue
        }
        if ($lower -match '^--(repository|cwd|encoding|encodingmode|color)=') {
            $index++
            continue
        }
        if ($lower -in @('--config', '--pager', '--profile', '--debugger') -or $lower -match '^--(config|pager|profile)=') {
            return New-Classification $false "hg global option '$arg' can alter command behavior or run an external program."
        }
        if ($lower -in @('--hidden', '--verbose', '-v', '--quiet', '-q', '--noninteractive', '-y',
                         '--debug', '--traceback', '--time', '--insecure')) {
            $index++
            continue
        }
        if ($lower -eq '--version') {
            if ($index -ne $Arguments.Count - 1) {
                return New-Classification $false 'hg version option must be used alone.'
            }
            return [pscustomobject]@{ Allowed = $true; Reason = 'hg version query'; Subcommand = 'version'; Remaining = @() }
        }
        if ($arg.StartsWith('-')) {
            return New-Classification $false "unrecognized hg global option '$arg'."
        }
        break
    }

    if ($index -ge $Arguments.Count) {
        return New-Classification $false 'hg subcommand is missing.'
    }

    $remaining = if ($index + 1 -lt $Arguments.Count) {
        @($Arguments[($index + 1)..($Arguments.Count - 1)])
    } else {
        @()
    }
    [pscustomobject]@{
        Allowed = $true
        Reason = 'hg invocation parsed'
        Subcommand = $Arguments[$index].ToLowerInvariant()
        Remaining = $remaining
    }
}

function Test-VcsReadOnly {
    param(
        [string]$Cli,
        [string[]]$Arguments
    )

    # Plumbing executables carry no subcommand token, so no policy row can describe them.
    # git-update-ref, git-hash-object and git-commit-tree each write state the invariant
    # protects, and the set is open-ended, so the whole family is refused.
    if ($Cli -eq 'git-plumbing') {
        return New-Classification $false "Git plumbing executables invoked directly bypass subcommand policy and can write refs, the index, and object storage. Use the porcelain read form through 'git' instead."
    }

    $invocation = if ($Cli -eq 'git') { Get-GitInvocation $Arguments } else { Get-HgInvocation $Arguments }
    if (-not $invocation.Allowed -or -not $invocation.PSObject.Properties['Subcommand']) {
        return $invocation
    }

    $policies = if ($Cli -eq 'git') { $script:GitPolicies } else { $script:HgPolicies }
    $subcommand = [string]$invocation.Subcommand
    if (-not $policies.ContainsKey($subcommand)) {
        # Name a few reads that are always available. An unrecognized subcommand is the one
        # rejection with no policy row to draw a Hint from, so without this the agent is told
        # only what it may not do.
        $available = if ($Cli -eq 'git') {
            'status, log, diff, show, branch, tag, and rev-parse'
        } else {
            'status, log, diff, annotate, summary, and heads'
        }
        return New-Classification $false "$Cli subcommand '$subcommand' is not a recognized read-only form. Only commands that leave HEAD, what is staged, refs, the stash, and object storage untouched are permitted. Reads that are available include $available."
    }

    Test-SubcommandPolicy $Cli $subcommand $policies[$subcommand] @($invocation.Remaining)
}

# The framing carries the standing instruction not to retry a variant, which is what stops
# an agent grinding through spellings of a blocked write. Both the standalone path and an
# in-process host must produce it, so it lives here rather than in either caller.
function Format-VcsBlockMessage {
    param([string]$Message)

    "VCS COMMAND BLOCKED. $Message This hook keeps Git and Mercurial read-only so an unwanted change is always a plain 'Undo Changes' on the affected file. Do not retry a variant; use the read form named above, or ask the user to run the write command themselves if the repository change is intentional."
}

function Stop-VcsCommand {
    param([string]$Message)

    [Console]::Error.WriteLine((Format-VcsBlockMessage $Message))
    exit 2
}

# --- Command-line classification --------------------------------------------

$script:VcsPattern = '(?i)(^|[\s;&|''"\\/])(?<name>git-[a-z0-9][a-z0-9-]*|git|hg|chg)(\.(exe|cmd|bat|com|ps1))?(?=\s|[''"]|$)'

# Names the CLI a rejection is about. Messages should say which of the two was refused,
# not both, even when the command could not be parsed far enough to classify it.
function Get-VcsNameFromText {
    param([string]$Text)

    if ($Text -match $script:VcsPattern) {
        if ($Matches['name'].ToLowerInvariant().StartsWith('git')) {
            return 'git'
        }
        return 'hg'
    }
    return ''
}

function Get-VcsVerdict {
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return New-Classification $true 'empty command line'
    }

    $vcsName = Get-VcsNameFromText $CommandLine
    $looksVcs = -not [string]::IsNullOrEmpty($vcsName)

    try {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($CommandLine, [ref]$tokens, [ref]$parseErrors)
        $commandAsts = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst]
        }, $true))
        # A command whose name is built at runtime -- `& $env:GITEXE status` -- resolves to
        # nothing, so it cannot be classified and the text pattern below may not name it
        # either. Unclassifiable is not the same as harmless.
        $unresolvable = @($commandAsts | Where-Object {
            [string]::IsNullOrWhiteSpace($_.GetCommandName())
        })
        if ($unresolvable.Count -gt 0) {
            return New-Classification $false 'A command whose name is built at runtime cannot be checked against this policy. Write the command out literally.'
        }

        $vcsCommands = @($commandAsts | Where-Object { $null -ne (Get-ExecutableKind $_) })
        if ($vcsCommands.Count -eq 0) {
            if ($looksVcs) {
                return New-Classification $false "Indirect or nested execution containing $vcsName is not allowed."
            }
            return New-Classification $true 'not a Git/Hg command'
        }

        # Prefer what the parser found over what the text pattern guessed. A line naming
        # both gets both, which is accurate rather than vague.
        $vcsName = @($vcsCommands | ForEach-Object { Get-ExecutableKind $_ } | Select-Object -Unique) -join ' and '

        if (@($parseErrors).Count -gt 0) {
            return New-Classification $false "The $vcsName command could not be parsed safely."
        }

        $topLevelStatements = @($ast.EndBlock.Statements)
        $simpleShape = $topLevelStatements.Count -eq 1 -and
            $topLevelStatements[0] -is [System.Management.Automation.Language.PipelineAst] -and
            @($topLevelStatements[0].PipelineElements).Count -eq 1 -and
            $topLevelStatements[0].PipelineElements[0] -is [System.Management.Automation.Language.CommandAst] -and
            $vcsCommands.Count -eq 1
        if (-not $simpleShape) {
            return New-Classification $false "A $vcsName command cannot be piped, chained, redirected, nested, or combined with other commands. Run the $vcsName command on its own -- it is the surrounding pipeline that was refused, not the command itself."
        }

        $redirections = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.RedirectionAst]
        }, $true))
        if ($redirections.Count -gt 0) {
            return New-Classification $false "Shell redirection of a $vcsName command is not allowed."
        }

        $commandAst = $vcsCommands[0]
        $kind = Get-ExecutableKind $commandAst
        $arguments = ConvertTo-LiteralArguments $commandAst
        return Test-VcsReadOnly $kind $arguments
    } catch {
        if ($looksVcs) {
            return New-Classification $false "The $vcsName policy failed closed: $($_.Exception.Message)"
        }
        return New-Classification $true 'not a Git/Hg command'
    }
}

# The host-facing entry point. Returns the same fully framed message the standalone path
# writes to stderr, so a policy evaluated in-process and one run as a child process are
# indistinguishable to the agent reading the refusal.
function Test-CommandLine {
    param(
        [string]$CommandLine,
        # Accepted so a host can call every policy through one signature. This policy
        # classifies command text alone, so the working directory is unused here.
        [string]$CommandCwd = ''
    )

    $verdict = Get-VcsVerdict $CommandLine
    if ($verdict.Allowed) {
        return $verdict
    }
    New-Classification $false (Format-VcsBlockMessage $verdict.Reason)
}

function Get-HookCommandLine {
    param([string]$RawInput)

    $payload = $RawInput | ConvertFrom-Json

    # Devin Local sends tool_input.command; the Cascade shape this policy was written for
    # sends tool_info.command_line. Accept either so the hook works with or without the
    # wrapper in front of it.
    if ($payload.PSObject.Properties['tool_input'] -and
        $payload.tool_input -and
        $payload.tool_input.PSObject.Properties['command']) {
        return [string]$payload.tool_input.command
    }
    if ($payload.PSObject.Properties['tool_info'] -and
        $payload.tool_info -and
        $payload.tool_info.PSObject.Properties['command_line']) {
        return [string]$payload.tool_info.command_line
    }
    return ''
}

# --- Entry point ------------------------------------------------------------
# Skipped when dot-sourced with -AsModule, so a host can load the tables and call
# Test-CommandLine directly instead of paying for a separate process.

if (-not $AsModule) {
    $rawInput = [Console]::In.ReadToEnd()

    # No payload is no command to govern, which is distinct from a payload that cannot be read.
    if ([string]::IsNullOrWhiteSpace($rawInput)) { exit 0 }

    $commandLine = ''
    $isExecCall = $true
    try {
        $payload = $rawInput | ConvertFrom-Json
        if ($payload.PSObject.Properties['tool_name'] -and
            -not [string]::IsNullOrWhiteSpace([string]$payload.tool_name) -and
            [string]$payload.tool_name -ne 'exec') {
            $isExecCall = $false
        }
        $commandLine = Get-HookCommandLine $rawInput
    } catch {
        $vcsName = Get-VcsNameFromText $rawInput
        if ($vcsName) {
            Stop-VcsCommand "The $vcsName policy failed closed: $($_.Exception.Message)"
        }
        exit 0
    }

    if (-not $isExecCall) { exit 0 }

    # A payload that parsed but carried no readable command is protocol drift, not evidence
    # the command is safe. devin-wrapper.ps1 already fails closed here; this policy has to do
    # the same, because it is documented as usable without the wrapper.
    if ([string]::IsNullOrWhiteSpace($commandLine)) {
        Stop-VcsCommand 'The hook payload carried no readable command, which usually means the agent changed its payload format.'
    }

    # Get-VcsVerdict rather than Test-CommandLine: Stop-VcsCommand applies the framing, and
    # taking the framed message from Test-CommandLine would apply it twice.
    $verdict = Get-VcsVerdict $commandLine
    if (-not $verdict.Allowed) {
        Stop-VcsCommand $verdict.Reason
    }
    exit 0
}
