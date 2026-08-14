<#
.SYNOPSIS
Verifies enforce-vcs-readonly.ps1 against a corpus of command lines that must be allowed or blocked.

.DESCRIPTION
Classification cases dot-source the hook with -AsModule and call Test-CommandLine in-process, so the whole corpus runs in about a second rather than paying for a PowerShell start per case.

A short set of protocol cases still runs the hook as a real child process, covering what in-process calls cannot reach: reading standard input, parsing both the Devin Local and Cascade payload shapes, and the exit codes the wrapper reads back. Exit code 0 means allowed; exit code 2 means blocked.

Every case that encodes a specific policy decision carries a note explaining what would break if the result flipped. Add a case here before widening the policy tables; the extension guidance in enforce-vcs-readonly.ps1 describes what a new policy row needs.

A new read form wants two cases, not one: the form being admitted, and the adjacent write form still being refused. The gaps in the previous version of the policy were all of the second kind, where an approved first argument admitted the trailing arguments behind it.

.PARAMETER HookPath
Path to enforce-vcs-readonly.ps1. Defaults to ../hooks/enforce-vcs-readonly.ps1, relative to this script.

.PARAMETER ShowReasons
Print the hook's stderr for blocked cases, so the operator-facing wording can be reviewed.

.PARAMETER Quiet
Suppress the per-case progress lines and print only the summary.

.PARAMETER TimeoutSeconds
Per-case limit before the hook process is killed and the case reported as a timeout. Defaults to 20.

.PARAMETER Filter
Run only cases whose command line contains this substring, for quick iteration on one policy.

.PARAMETER LogPath
Where to write the full run log, including the hook's own message for every blocked case. Defaults to tmp/vcs-policy-test-results.log at the repository root, creating tmp/ if needed. The log is written even if the run is interrupted.

.OUTPUTS
One line per failing case plus a summary. Exit code 0 when every case matches, 1 otherwise.
#>

[CmdletBinding()]
param(
    [string]$HookPath = '',
    [switch]$ShowReasons,
    [switch]$Quiet,
    [int]$TimeoutSeconds = 20,
    [string]$Filter = '',
    [string]$LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDirectory = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDirectory) -and $MyInvocation.MyCommand.Definition) {
    $scriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Definition
}
if ([string]::IsNullOrWhiteSpace($scriptDirectory)) {
    $scriptDirectory = (Get-Location).Path
}

if ([string]::IsNullOrWhiteSpace($HookPath)) {
    $repositoryRoot = Split-Path -Parent $scriptDirectory
    $HookPath = Join-Path (Join-Path $repositoryRoot 'hooks') 'enforce-vcs-readonly.ps1'
}
if ([string]::IsNullOrWhiteSpace($LogPath)) {
    # Run artifacts belong under tmp/, not in the source tree. Keeping them there means the
    # published .gitignore carries no rule for them at all.
    $logDirectory = Join-Path (Split-Path -Parent $scriptDirectory) 'tmp'
    if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $logDirectory -Force
    }
    $LogPath = Join-Path $logDirectory 'vcs-policy-test-results.log'
} elseif (-not [System.IO.Path]::IsPathRooted($LogPath)) {
    $LogPath = Join-Path (Get-Location).Path $LogPath
}

if (-not (Test-Path -LiteralPath $HookPath -PathType Leaf)) {
    throw "Hook not found at '$HookPath'. Pass -HookPath to point at enforce-vcs-readonly.ps1."
}

$hostExecutable = if ($PSVersionTable.PSEdition -eq 'Core') {
    (Get-Process -Id $PID).Path
} else {
    Join-Path $PSHOME 'powershell.exe'
}
if (-not (Test-Path -LiteralPath $hostExecutable -PathType Leaf)) {
    throw "Could not locate a PowerShell executable to host the hook (tried '$hostExecutable')."
}

function New-Case {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][ValidateSet('allow', 'block')][string]$Expect,
        [string]$Note = ''
    )

    [pscustomobject]@{
        Command = $Command
        Expect = $Expect
        Note = $Note
    }
}

$cases = @(
    # --- Git reads that must stay available -------------------------------
    New-Case 'git status' 'allow'
    New-Case 'git log --oneline -20' 'allow'
    New-Case 'git log -5' 'allow' 'bare -<number> count'
    New-Case 'git log --stat --since=2.weeks' 'allow'
    New-Case 'git show HEAD:src/app.ts' 'allow' 'the supported way to read committed content before rewriting a file'
    New-Case 'git diff' 'allow'
    New-Case 'git diff -w' 'allow' '-w is ignore-whitespace here, not a write flag; short options must stay per-subcommand'
    New-Case 'git diff --stat HEAD~3' 'allow'
    New-Case 'git grep -n TODO' 'allow'
    New-Case 'git rev-parse HEAD' 'allow'
    New-Case 'git rev-list --count HEAD' 'allow'
    New-Case 'git describe --tags' 'allow'
    New-Case 'git merge-base main HEAD' 'allow'
    New-Case 'git ls-files -o' 'allow' '-o is --others here; a global short denylist would wrongly break this'
    New-Case 'git ls-tree -r HEAD' 'allow'
    New-Case 'git show-ref' 'allow'
    New-Case "git for-each-ref --format='%(refname)'" 'allow' 'quoted is the form that actually works in PowerShell'
    New-Case 'git blame -L 10,40 src/app.cs' 'allow' 'a comma argument parses as an array literal, not a string'
    New-Case 'git shortlog -sn' 'allow'
    New-Case 'git cat-file -p HEAD' 'allow'
    New-Case 'git diff-tree --no-commit-id --name-only -r HEAD' 'allow'
    New-Case 'git whatchanged -3' 'allow'
    New-Case 'git range-diff main...HEAD' 'allow'
    New-Case 'git version' 'allow'
    New-Case 'git --version' 'allow'
    New-Case 'git --no-pager log' 'allow'
    New-Case 'git -C C:\repo status' 'allow' '-C selects a repo without changing behaviour'
    New-Case 'git symbolic-ref HEAD' 'allow'

    # --- Git subcommands with both read and write modes -------------------
    New-Case 'git branch' 'allow'
    New-Case 'git branch -a' 'allow' 'blocked by the old first-arg gate; a very common read'
    New-Case 'git branch -r -v' 'allow'
    New-Case 'git branch --list feature/*' 'allow'
    New-Case 'git branch --contains HEAD' 'allow'
    New-Case 'git branch --merged=main' 'allow' 'attached form of an optional-value option'
    New-Case 'git branch --sort=-committerdate --list' 'allow'
    New-Case 'git tag' 'allow'
    New-Case 'git tag -l v1.*' 'allow'
    New-Case 'git tag --contains HEAD' 'allow' 'blocked by the old first-arg gate'
    New-Case 'git tag --points-at HEAD' 'allow'
    New-Case 'git tag --sort=-creatordate -l' 'allow' 'read option before the mode flag'
    New-Case 'git tag -n5' 'allow' 'attached numeric short option'

    # --- Filters that Git documents as implying --list ----------------------
    # A pattern following one of these is a filter, not a name: the option has already put
    # Git in list mode, so the command cannot create anything. Refusing these is the costly
    # kind of mistake -- a wrongly blocked read makes the agent hunt for a spelling.
    New-Case 'git tag --contains HEAD "RELEASE*"' 'allow' 'documented: --contains implies --list'
    New-Case 'git tag --no-contains HEAD "v1.*"' 'allow'
    New-Case 'git tag --points-at HEAD "v*"' 'allow'
    New-Case 'git tag -n5 "RELEASE*"' 'allow' '-n<num> implies --list too'
    New-Case 'git branch --contains HEAD "feature/*"' 'allow'
    New-Case 'git branch --no-contains HEAD "feature/*"' 'allow'
    New-Case 'git branch --merged main "topic/*"' 'allow'
    New-Case 'git branch --no-merged main "topic/*"' 'allow'

    # The adjacent write forms must still be refused. These are the cases that make the
    # widening safe: options whose documentation does NOT say "implies --list" leave a
    # trailing positional meaning a name, so it still selects the write form.
    New-Case 'git tag v2.0' 'block' 'a bare positional is still a tag name'
    New-Case 'git tag --sort=-creatordate v2.0' 'block' '--sort does not imply --list, so v2.0 is a name'
    New-Case 'git tag --format="%(refname)" v2.0' 'block'
    New-Case 'git tag --merged HEAD v2.0' 'block' 'git tag --merged is not documented as implying --list'
    New-Case 'git branch newbranch' 'block'
    New-Case 'git branch --sort=-committerdate newbranch' 'block' '--sort does not imply --list'
    New-Case 'git branch --points-at HEAD newbranch' 'block' 'git branch --points-at is not documented as implying --list'
    New-Case 'git config list' 'allow'
    New-Case 'git config get user.name' 'allow'
    New-Case 'git config --get user.name' 'allow'
    New-Case 'git config --global --get user.email' 'allow' 'blocked by the old first-arg gate'
    New-Case 'git config --show-origin --list' 'allow'
    New-Case 'git remote' 'allow'
    New-Case 'git remote -v' 'allow'
    New-Case 'git remote get-url origin' 'allow'
    New-Case 'git stash list' 'allow'
    New-Case 'git stash show' 'allow'
    New-Case 'git worktree list' 'allow'
    New-Case 'git submodule status' 'allow'
    New-Case 'git submodule summary' 'allow'
    New-Case 'git notes list' 'allow'
    New-Case 'git reflog' 'allow' 'the record that makes ref mistakes diagnosable'
    New-Case 'git reflog show HEAD' 'allow'

    # --- Git writes that move the baseline --------------------------------
    New-Case 'git commit -m wip' 'block' 'moves HEAD, so Undo Changes would show nothing to undo'
    New-Case 'git checkout main' 'block' 'moves HEAD, so Undo Changes silently restores the wrong baseline'
    New-Case 'git switch feature' 'block'
    New-Case 'git checkout -- src/app.ts' 'block' 'write surface removed; read with git show and write the file through the editor'
    New-Case 'git checkout HEAD -- src/app.ts' 'block' 'a tree-ish form updates the index as well as the working tree'
    New-Case 'git restore src/app.ts' 'block'
    New-Case 'git restore --staged src/app.ts' 'block'
    New-Case 'git reset --hard' 'block'
    New-Case 'git add .' 'block'
    New-Case 'git rm src/app.ts' 'block'
    New-Case 'git mv a.txt b.txt' 'block'
    New-Case 'git clean -fd' 'block' 'deletes untracked files that nothing restores'
    New-Case 'git stash' 'block' 'bare stash is stash push'
    New-Case 'git stash push' 'block'
    New-Case 'git stash pop' 'block'
    New-Case 'git bisect start' 'block' 'detaches HEAD and leaves bisect mode'
    New-Case 'git rebase main' 'block'
    New-Case 'git merge feature' 'block'
    New-Case 'git cherry-pick abc123' 'block'
    New-Case 'git revert abc123' 'block'
    New-Case 'git apply fix.patch' 'block'
    New-Case 'git fetch' 'block' 'writes objects and remote-tracking refs'
    New-Case 'git pull' 'block'
    New-Case 'git push origin main' 'block'
    New-Case 'git gc' 'block' 'discards the objects and reflog entries other recoveries depend on'
    New-Case 'git prune' 'block'
    New-Case 'git update-ref refs/heads/x HEAD' 'block'
    New-Case 'git worktree add ../wt' 'block'
    New-Case 'git submodule update --init' 'block'
    New-Case 'git archive HEAD' 'block'
    New-Case 'git ls-remote origin' 'block' 'network read; can stall on a credential prompt'

    # --- Git holes the previous first-arg gate left open -------------------
    New-Case 'git tag --list -d v1.0' 'block' 'trailing mutation option after an approved first argument'
    New-Case 'git tag -l -d oldtag' 'block'
    New-Case 'git tag v2.0' 'block' 'a bare positional creates a tag'
    New-Case 'git branch --list -u origin/main main' 'block' 'short -u was absent from the old mutation denylist'
    New-Case 'git branch --list -t upstream topic' 'block' 'short -t was absent from the old mutation denylist'
    New-Case 'git branch newfeature' 'block' 'a bare positional creates a branch'
    New-Case 'git branch -d oldbranch' 'block'
    New-Case 'git branch -m old new' 'block'
    New-Case 'git config user.email dev@example.com' 'block'
    New-Case 'git config --global user.name Devin' 'block' 'scope flag before a write form'
    New-Case 'git config --unset user.name' 'block'
    New-Case 'git remote add upstream https://example.com/r.git' 'block'
    New-Case 'git remote set-url origin https://example.com/r.git' 'block'
    New-Case 'git notes add -m note' 'block'
    New-Case 'git reflog expire --all' 'block' '--all is a valid read flag, so the verb must be checked too'
    New-Case 'git symbolic-ref HEAD refs/heads/other' 'block' 'a second positional writes the ref'
    New-Case 'git hash-object -w file.txt' 'block' '-w writes object storage'

    # --- Options that run an external program ------------------------------
    New-Case 'git grep -O vim TODO' 'block' 'short -O opens results in an external pager or editor'
    New-Case 'git grep -nO vim TODO' 'block' 'the same option inside a bundled short cluster'
    New-Case 'git log --ext-diff' 'block'
    New-Case 'git show --textconv HEAD' 'block'
    New-Case 'git cat-file --filters HEAD:a.txt' 'block'
    New-Case 'git log --output=out.txt' 'block' 'denied even on an Open-model subcommand'
    New-Case 'git log --show-signature' 'block' 'invokes gpg'
    New-Case 'git fsck --lost-found' 'block' 'writes recovered objects into the repository'
    New-Case 'git -c core.pager=cmd log' 'block' 'global -c can redefine behaviour'
    New-Case 'git -ccore.pager=cmd log' 'block' 'the attached spelling of the same global option'
    New-Case 'git --config-env=core.pager=EVIL log' 'block' 'the env-indirect form of the same hazard'
    New-Case 'hg --config=ui.merge=vim status' 'block' 'attached form of the hg global --config'
    New-Case 'git --exec-path=C:\tmp log' 'block'
    New-Case 'git --paginate log' 'block'

    # --- Command shape -----------------------------------------------------
    New-Case 'git status; git commit -m x' 'block' 'chained statements'
    # Chain operators parse differently per edition: a parse error under Windows
    # PowerShell 5.1, a PipelineChainAst under PowerShell 7. Both paths must refuse,
    # or the policy's verdict would depend on which host the hook runs under.
    New-Case 'git status && git commit -m x' 'block' 'chain operator hiding a write'
    New-Case 'git log || git push' 'block' 'the other chain operator'
    New-Case 'git status && git log' 'block' 'shape rejection stands even when both halves are reads'
    New-Case 'npm install && git push' 'block' 'the write trails a command this policy does not govern'
    New-Case 'npm install && dotnet build' 'allow' 'a compound shape naming no VCS belongs to the aikit policy, not this one'
    New-Case 'git log | Out-File x.txt' 'block' 'piped'
    New-Case 'hg log | Out-File x.txt' 'block' 'shape rejection must name hg alone, not both CLIs'
    New-Case 'git log > out.txt' 'block' 'redirected'
    New-Case 'git $subcommand' 'block' 'dynamic argument cannot be classified'
    New-Case 'git for-each-ref --format=%(refname)' 'block' 'unquoted parentheses would run refname as a command in PowerShell'
    # The quoted spelling is the working form and must stay available -- refusing both would
    # make a common Git idiom unreachable rather than merely spelled differently.
    New-Case 'git for-each-ref --format="%(refname:short)" refs/heads/' 'allow' 'quoted, so PowerShell passes it through'
    New-Case 'git branch --format="%(refname:short)"' 'allow'
    New-Case 'git tag --format="%(refname:short)" -l' 'allow'
    New-Case 'git log --pretty=format:%h%d' 'allow' 'no parentheses, so nothing to quote'
    New-Case 'git log --format=(Get-Content secret.txt)' 'block' 'the injection the parenthesis rule exists to stop'
    New-Case 'powershell -c "git commit -m x"' 'block' 'nested shell hiding a write'
    New-Case 'git frobnicate' 'block' 'unrecognized subcommand fails closed'

    # --- Mercurial reads ---------------------------------------------------
    New-Case 'hg status' 'allow'
    New-Case 'hg log -l 20' 'allow'
    New-Case 'hg diff' 'allow'
    New-Case 'hg annotate src/app.py' 'allow'
    New-Case 'hg cat -r tip src/app.py' 'allow' 'the supported way to read committed content'
    New-Case 'hg manifest' 'allow'
    New-Case 'hg heads' 'allow'
    New-Case 'hg branches' 'allow'
    New-Case 'hg tags' 'allow'
    New-Case 'hg summary' 'allow'
    New-Case 'hg paths' 'allow'
    New-Case 'hg files' 'allow'
    New-Case 'hg export tip' 'allow'
    New-Case 'hg verify' 'allow'
    New-Case 'hg branch' 'allow' 'bare form prints the current branch'
    New-Case 'hg bookmarks' 'allow'
    New-Case 'hg config ui.merge' 'allow'
    New-Case 'hg showconfig' 'allow'
    New-Case 'hg phase -r tip' 'allow'
    New-Case 'hg resolve --list' 'allow'
    New-Case 'hg -R C:\repo status' 'allow'

    # --- Mercurial writes --------------------------------------------------
    New-Case 'hg branch newbranch' 'block' 'one positional sets the branch name'
    New-Case 'hg bookmarks newbook' 'block' 'one positional creates a bookmark'
    New-Case 'hg config ui.merge=vim' 'block' 'assignment form writes configuration'
    New-Case 'hg phase -p -f tip' 'block'
    New-Case 'hg resolve' 'block' 'without --list it re-runs merges and writes files'
    New-Case 'hg update tip' 'block' 'changes the working directory parent'
    New-Case 'hg up' 'block'
    New-Case 'hg commit -m wip' 'block'
    New-Case 'hg revert src/app.py' 'block'
    New-Case 'hg add src/app.py' 'block'
    New-Case 'hg remove src/app.py' 'block'
    New-Case 'hg merge' 'block'
    New-Case 'hg rebase -d tip' 'block'
    New-Case 'hg shelve' 'block'
    New-Case 'hg strip -r tip' 'block'
    New-Case 'hg purge' 'block' 'deletes untracked files'
    New-Case 'hg pull' 'block'
    New-Case 'hg push' 'block'
    New-Case 'hg incoming' 'block' 'network read'
    New-Case 'hg cat -o out.txt src/app.py' 'block' 'short -o writes a file'
    New-Case 'hg --config ui.merge=vim status' 'block' 'global --config can redefine behaviour'
    New-Case 'hg frobnicate' 'block' 'unrecognized subcommand fails closed'

    # --- Alternate VCS entry points ----------------------------------------
    # Plumbing executables take no subcommand token, so no policy row describes them.
    New-Case 'git-update-ref refs/heads/main HEAD' 'block' 'writes a ref with no subcommand to classify'
    New-Case 'git-hash-object -w file.txt' 'block'
    New-Case 'git-commit-tree -m x abc123' 'block'
    New-Case '/usr/lib/git-core/git-update-ref refs/heads/main HEAD' 'block' 'path-qualified plumbing is the realistic form, since these are not on PATH; the leaf decides'
    New-Case 'C:\Program Files\Git\mingw64\libexec\git-core\git-update-ref refs/heads/main HEAD' 'block' 'an unquoted path with spaces parses as a different command, so this is caught by the indirect-execution guard rather than the plumbing rule -- both must refuse it'
    New-Case 'chg status' 'allow' 'chg is a Mercurial client, so its reads stay available'
    New-Case 'git.cmd status' 'allow' 'PATHEXT resolves .cmd to the same program'
    New-Case 'git.cmd commit -m x' 'block' 'so the write form must be refused through that spelling too'
    New-Case 'hg.bat commit -m x' 'block'
    New-Case '& $env:GITEXE status' 'block' 'a name built at runtime cannot be classified, and unclassifiable is not harmless'
    New-Case 'git.ps1 status' 'allow' 'a PowerShell wrapper is still git, so its reads stay available'
    New-Case 'git.ps1 commit -m x' 'block' 'and its writes are refused; this was allowed outright, slipping the text fallback too'
    New-Case 'hg.ps1 commit -m x' 'block'
    New-Case 'git-update-ref.ps1 refs/heads/main HEAD' 'block' 'wrapper around a plumbing executable'

    # --- Help delegates to an external viewer -------------------------------
    New-Case 'git status --help' 'block' 'Git hands --help to the man or web viewer, which is an external program'
    New-Case 'git log --help' 'block'
    New-Case 'hg log --help' 'block'
    New-Case 'git log --hel' 'block' 'and the abbreviation reaches the same place'

    # --- Options before a stash verb select the write form ------------------
    New-Case 'git stash --include-untracked list' 'block' 'git binds this to an implicit push and treats list as a pathspec'
    New-Case 'git stash -p list' 'block' 'any option before the verb, not just the push-only ones'
    New-Case 'git stash list' 'allow' 'the verb-first read form still works'
    New-Case 'git stash show -p' 'allow' 'options after the verb are fine'
    New-Case 'chg commit -m x' 'block' 'and its writes are refused like hg'

    # --- hg config: every scope flag enables edit mode ----------------------
    # Verified against Mercurial 7.2.3: find_edit_level returns a level when any of
    # --edit/--local/--global/--shared/--non-shared is present, with no --edit required.
    New-Case 'hg config --local' 'block' 'enables edit mode on its own and can create .hg/hgrc'
    New-Case 'hg config --global' 'block'
    New-Case 'hg config --shared' 'block'
    New-Case 'hg config --non-shared' 'block'
    New-Case 'hg config -l' 'block' 'short form of --local'
    New-Case 'hg config -g' 'block' 'short form of --global'
    New-Case 'hg config -e' 'block' 'short form of --edit'
    New-Case 'hg config --source' 'allow' 'a genuine read that must survive the tightening'
    New-Case 'hg showconfig --local' 'block' 'showconfig is an alias of config with the same options'
    New-Case 'hg debugconfig --local' 'block' 'so is debugconfig'
    New-Case 'hg showconfig' 'allow'
    New-Case 'hg log -l 20' 'allow' 'the -l block is scoped to config; here it means limit'

    # --- Abbreviated long options ------------------------------------------
    # Both CLIs accept unambiguous abbreviations, so a denied option can be reached by a
    # shorter spelling that never matches its full name.
    New-Case 'git log --ext-di' 'block' 'abbreviates --ext-diff'
    New-Case 'git show --textc HEAD' 'block' 'abbreviates --textconv'
    New-Case 'git log --out=x.txt' 'block' 'abbreviates --output'
    New-Case 'git log --show-sig' 'block' 'abbreviates --show-signature'
    New-Case 'git log --oneline' 'allow' 'a common read that no denied option abbreviates from'
    # The denied-prefix rule caught these too, and they are ordinary diff formatting: they
    # change one character of the markers, write nothing, and run nothing.
    New-Case 'git diff --output-indicator-new=+' 'allow' 'shares a prefix with --output but is a read'
    New-Case 'git diff --output-indicator-old=-' 'allow'
    New-Case 'git diff --output=out.txt' 'block' 'the option the prefix rule is actually for'
    New-Case 'git diff --output-directory=x' 'block' 'a denied name in its own right, so the exception must not re-admit it'
    New-Case 'git diff --stat' 'allow'
    New-Case 'git log --pretty=oneline' 'allow'
    New-Case 'git log --color' 'allow'

    # --- Attached values on blocked short options --------------------------
    New-Case 'hg cat -o=out.txt src/app.py' 'block' 'attached value still writes the file'
    New-Case 'hg cat -o/tmp/out src/app.py' 'block' 'attached path form'
    New-Case 'hg export -o=out.patch tip' 'block'
    New-Case 'git grep -O=less TODO' 'block' 'attached value still launches the pager'

    # --- Commands outside the policy ---------------------------------------
    New-Case 'npm install' 'allow'
    New-Case 'dotnet build' 'allow'
    New-Case 'Get-Content .gitignore' 'allow' 'a filename containing git must not trip the indirect-execution guard'
    # Every command reaches this policy, not only VCS ones, so the shape record-session runs
    # for its timestamp has to be pinned here as well as in the aikit corpus.
    New-Case "Get-Date -Format 'yyyy-MM-dd HH:mm'" 'allow' 'the bare form record-session depends on; quoted, so the parenthesis and quoting rules leave it alone'
)

# Protocol cases exercise what in-process classification cannot reach: reading standard
# input, parsing both payload shapes, and the exit codes the wrapper reads back.
$protocolCases = @(
    [pscustomobject]@{ Name = 'devin payload, allowed'; Payload = '{"tool_name":"exec","tool_input":{"command":"git status"}}'; Expect = 'allow' }
    [pscustomobject]@{ Name = 'devin payload, blocked'; Payload = '{"tool_name":"exec","tool_input":{"command":"git commit -m x"}}'; Expect = 'block' }
    [pscustomobject]@{ Name = 'cascade payload, allowed'; Payload = '{"tool_info":{"command_line":"git log"}}'; Expect = 'allow' }
    [pscustomobject]@{ Name = 'cascade payload, blocked'; Payload = '{"tool_info":{"command_line":"git push origin main"}}'; Expect = 'block' }
    [pscustomobject]@{ Name = 'empty payload'; Payload = ''; Expect = 'allow' }
    [pscustomobject]@{ Name = 'unparseable payload naming git'; Payload = '{"tool_input":{"command":"git push"'; Expect = 'block' }
    [pscustomobject]@{ Name = 'unparseable payload without vcs'; Payload = '{"tool_input":{"command":"npm install"'; Expect = 'allow' }
)

if ($Filter) {
    $cases = @($cases | Where-Object { $_.Command -like "*$Filter*" })
    $protocolCases = @($protocolCases | Where-Object { $_.Name -like "*$Filter*" })
    if ($cases.Count -eq 0 -and $protocolCases.Count -eq 0) {
        throw "No cases matched filter '$Filter'."
    }
}

$failures = New-Object System.Collections.Generic.List[string]
$blockedReasons = New-Object System.Collections.Generic.List[string]
$mismatchCount = 0

$hookArguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $HookPath + '"'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$startedAt = Get-Date
$totalCases = $cases.Count + $protocolCases.Count

$log = New-Object System.Collections.Generic.List[string]
$log.Add('vcs read-only policy test run')
$log.Add("started   : $($startedAt.ToString('yyyy-MM-dd HH:mm:ss'))")
$log.Add("hook      : $HookPath")
$log.Add("host      : $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))")
$caseSummary = "$($cases.Count) classification + $($protocolCases.Count) protocol"
if ($Filter) {
    $caseSummary = "$caseSummary (filter '$Filter')"
}
$log.Add("cases     : $caseSummary")
$log.Add('')
$log.Add('Each entry is PASS or FAIL, the expected and actual verdicts, and the command.')
$log.Add("The hook's own message follows any case it rejected, so the operator-facing wording can be reviewed.")
$log.Add('')
$completedCases = 0

# Loading the policy with -AsModule defines the tables and Test-CommandLine without
# reading standard input or exiting, so classification runs here instead of in a separate
# PowerShell per case.
. $HookPath -AsModule

function Add-Result {
    param(
        [string]$Label,
        [string]$Expect,
        [string]$Actual,
        [string]$Output,
        [string]$Note
    )

    $status = if ($Actual -eq $Expect) { 'PASS' } else { 'FAIL' }

    if (-not $Quiet) {
        if ($status -eq 'PASS') {
            Write-Host "PASS ($Actual)" -ForegroundColor Green
        } else {
            Write-Host "FAIL ($Actual, expected $Expect)" -ForegroundColor Red
        }
    }

    $script:log.Add("$status  expected=$Expect actual=$Actual  $Label")
    if ($Note) {
        $script:log.Add("        note: $Note")
    }
    if ($Output) {
        foreach ($line in ($Output -split "`r?`n")) {
            if ($line.Trim()) {
                $script:log.Add("        hook: $($line.Trim())")
            }
        }
    }

    if ($status -eq 'FAIL') {
        $script:mismatchCount++
        $detail = "expected $Expect, got $Actual"
        if ($Note) {
            $detail = "$detail -- $Note"
        }
        $script:failures.Add("  $Label`n      $detail")
        if ($Output) {
            $script:failures.Add("      hook said: $Output")
        }
    } elseif ($Actual -eq 'block' -and $ShowReasons) {
        $script:blockedReasons.Add("  $Label`n      $Output")
    }
}

try {
    $caseNumber = 0
    foreach ($case in $cases) {
        $caseNumber++
        if (-not $Quiet) {
            Write-Host ("[{0,3}/{1}] {2} ... " -f $caseNumber, $totalCases, $case.Command) -NoNewline
        }

        $verdict = Test-CommandLine $case.Command
        $actual = if ($verdict.Allowed) { 'allow' } else { 'block' }
        $output = if ($verdict.Allowed) { '' } else { [string]$verdict.Reason }

        Add-Result $case.Command $case.Expect $actual $output $case.Note
        $completedCases++
    }

    foreach ($case in $protocolCases) {
        $caseNumber++
        $label = "[protocol] $($case.Name)"
        if (-not $Quiet) {
            Write-Host ("[{0,3}/{1}] {2} ... " -f $caseNumber, $totalCases, $label) -NoNewline
        }

        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $hostExecutable
        $startInfo.Arguments = $hookArguments
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        try {
            $null = $process.Start()
            $process.StandardInput.Write($case.Payload)
            $process.StandardInput.Close()

            # The hook writes at most one short line, so reading each stream to completion
            # in turn cannot fill a pipe buffer and deadlock.
            $standardOutput = $process.StandardOutput.ReadToEnd()
            $standardError = $process.StandardError.ReadToEnd()

            if ($process.WaitForExit($TimeoutSeconds * 1000)) {
                $exitCode = $process.ExitCode
            } else {
                try { $process.Kill() } catch { }
                $exitCode = -1
            }
        } finally {
            $process.Dispose()
        }

        $output = (([string]$standardOutput) + ([string]$standardError)).Trim()
        $actual = if ($exitCode -eq 0) {
            'allow'
        } elseif ($exitCode -eq 2) {
            'block'
        } elseif ($exitCode -eq -1) {
            "timeout after $TimeoutSeconds s"
        } else {
            "exit:$exitCode"
        }

        Add-Result $label $case.Expect $actual $output ''
        $completedCases++
    }
} finally {
    $log.Add('')
    if ($completedCases -lt $totalCases) {
        $log.Add("INTERRUPTED after $completedCases of $totalCases cases.")
    }
    $log.Add("$mismatchCount mismatch(es) across $completedCases completed case(s).")
    $log.Add("finished  : $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))")
    try {
        [System.IO.File]::WriteAllLines($LogPath, $log, $utf8NoBom)
        Write-Host ''
        Write-Host "Log written to $LogPath"
    } catch {
        Write-Host "Could not write log to '$LogPath': $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

$elapsed = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)

if ($ShowReasons -and $blockedReasons.Count -gt 0) {
    Write-Host ''
    Write-Host 'Block messages:' -ForegroundColor Cyan
    $blockedReasons | ForEach-Object { Write-Host $_ }
}

Write-Host ''
if ($mismatchCount -eq 0) {
    Write-Host "PASS: all $totalCases cases matched in ${elapsed}s." -ForegroundColor Green
    exit 0
}

Write-Host "FAIL: $mismatchCount mismatch(es) out of $totalCases cases in ${elapsed}s." -ForegroundColor Red
$failures | ForEach-Object { Write-Host $_ -ForegroundColor Red }
exit 1
