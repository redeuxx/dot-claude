# Requires -Version 5.1
# _common.ps1 - Shared functions for claude-sync scripts.
# Dot-source this file at the top of each script:
#   . "$PSScriptRoot\_common.ps1"

$ErrorActionPreference = 'Stop'

# OUTPUT STYLE
# Colors only on a console, and never when NO_COLOR is set (no-color.org).
# ConsoleColor names work the same in Windows PowerShell 5.1 and PowerShell 7.

$script:UiColor = (-not $env:NO_COLOR) -and -not [Console]::IsOutputRedirected

function Write-Ui {
    param([string]$Text = '', [string]$Color = '', [switch]$NoNewline)
    if ($script:UiColor -and $Color) { Write-Host $Text -ForegroundColor $Color -NoNewline:$NoNewline }
    else { Write-Host $Text -NoNewline:$NoNewline }
}
function Write-Heading { param([string]$Text) Write-Ui $Text Cyan }
function Write-Ok { param([string]$Text) Write-Ui $Text Green }
function Write-Warn { param([string]$Text) Write-Ui $Text Yellow }
function Write-Note { param([string]$Text) Write-Ui $Text DarkGray }
# A menu line: "  [key] text", the text optionally in a color
function Write-Option {
    param([string]$Key, [string]$Text, [string]$Color = '')
    Write-Ui "  [$Key]" Cyan -NoNewline
    Write-Ui " $Text" $Color
}
# A "Label : value" status line with a dimmed label
function Write-Field {
    param([string]$Label, [string]$Value, [string]$Color = '')
    Write-Ui "$Label :" DarkGray -NoNewline
    Write-Ui " $Value" $Color
}

# CONFIG

function Get-SyncConfigPath {
    return Join-Path $env:USERPROFILE '.claude-sync\config.json'
}

function Load-SyncConfig {
    $path = Get-SyncConfigPath
    if (-not (Test-Path $path)) {
        return $null
    }
    $raw = Get-Content $path -Raw -Encoding UTF8
    return $raw | ConvertFrom-Json
}

function Save-SyncConfig {
    param([Parameter(Mandatory)][PSCustomObject]$Config)
    $path = Get-SyncConfigPath
    $dir  = Split-Path $path -Parent
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $Config | ConvertTo-Json -Depth 10 | Set-Content $path -Encoding UTF8
}

# PATH RESOLUTION

function Get-ClaudeDir {
    return Join-Path $env:USERPROFILE '.claude'
}

function Get-RepoDir {
    return Join-Path $env:USERPROFILE '.claude-sync\repo'
}

# SYNC FILTER
# A file syncs only if its .claude-relative path matches an include pattern and
# no exclusion. Include patterns are globs matched against the full relative
# path (forward slashes, `*` spans directories), e.g. 'CLAUDE.md', 'skills/*'.

$script:DefaultIncludes = @(
    'CLAUDE.md'
    'skills/*'
    'statusline.ps1'
)

# Managed by Claude Code itself; never synced regardless of config.
$script:BuiltInExclusions = @(
    'skills/synced/*'
    'skills/.trash/*'
)

function Get-SyncFilter {
    param([Parameter(Mandatory)][PSCustomObject]$Config)
    $includes = if ($Config.PSObject.Properties.Name -contains 'includes' -and $null -ne $Config.includes) {
        @($Config.includes)
    } else {
        $script:DefaultIncludes
    }
    $exclusions = @($script:BuiltInExclusions) + @($Config.exclusions | Where-Object { $_ })
    return @{ Includes = @($includes); Exclusions = @($exclusions) }
}

function Test-IsIncluded {
    param(
        [Parameter(Mandatory)][string]$RelPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Includes
    )
    foreach ($pattern in $Includes) {
        if ($RelPath -like $pattern) { return $true }
    }
    return $false
}

function Test-IsSynced {
    param(
        [Parameter(Mandatory)][string]$RelPath,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    # Never touch git metadata, even if an include pattern would match it
    if ($RelPath -eq '.git' -or $RelPath.StartsWith('.git/')) { return $false }
    # The shared plugin list lives next to the synced files but is not one
    if ($RelPath -ceq $script:PluginsFile) { return $false }
    if (-not (Test-IsIncluded $RelPath $Filter.Includes)) { return $false }
    return -not (Test-IsExcluded $RelPath $Filter.Exclusions)
}

# Maps a repo-relative path to a .claude-relative path, or $null if the path
# lies outside the sync subdirectory.
function ConvertTo-ClaudeRelPath {
    param(
        [Parameter(Mandatory)][string]$RepoRel,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SubdirPrefix
    )
    if ($SubdirPrefix -eq '') { return $RepoRel }
    if ($RepoRel.StartsWith($SubdirPrefix)) { return $RepoRel.Substring($SubdirPrefix.Length) }
    return $null
}

# Summarizes changed repo-relative paths for a status line: skills by name
# (once each, however many of their files changed), other files by path, e.g.
# "skills: fastapi, react-expert; CLAUDE.md". Long lists end in "+N more".
function Format-ChangeSummary {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$RepoPaths,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SubdirPrefix
    )
    $skills = [System.Collections.Generic.List[string]]::new()
    $files  = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $RepoPaths) {
        $rel = ConvertTo-ClaudeRelPath $p $SubdirPrefix
        if ($null -eq $rel) { $rel = $p }
        if ($rel -match '^skills/([^/]+)/') {
            if (-not $skills.Contains($Matches[1])) { $skills.Add($Matches[1]) }
        } elseif (-not $files.Contains($rel)) {
            $files.Add($rel)
        }
    }
    $shorten = {
        param($list)
        if ($list.Count -le 6) { return ($list -join ', ') }
        return "$(($list | Select-Object -First 6) -join ', ') +$($list.Count - 6) more"
    }
    $parts = @()
    if ($skills.Count -gt 0) { $parts += "skills: $(& $shorten $skills)" }
    if ($files.Count -gt 0) { $parts += (& $shorten $files) }
    return ($parts -join '; ')
}

function Get-SubdirPrefix {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir
    )
    if ($SyncDir -eq $RepoDir) { return '' }
    return $SyncDir.Substring($RepoDir.Length).TrimStart('\', '/').Replace('\', '/') + '/'
}

function Test-IsExcluded {
    param(
        [Parameter(Mandatory)][string]$RelPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Exclusions
    )
    # $RelPath is always forward-slash separated, e.g. "cache/somefile.txt"
    $segments = $RelPath -split '/'
    foreach ($pattern in $Exclusions) {
        if ($pattern -like '*/*') {
            # Pattern contains a slash - match against full path
            if ($RelPath -like $pattern) { return $true }
        } else {
            # Match against each path segment individually
            foreach ($seg in $segments) {
                if ($seg -like $pattern) { return $true }
            }
        }
    }
    return $false
}

# FILE SYNC

function Copy-ClaudeToRepo {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    $copied = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path $ClaudeDir)) { return $copied.ToArray() }

    Get-ChildItem -Path $ClaudeDir -Recurse -File | ForEach-Object {
        $fullPath = $_.FullName
        $relPath  = $fullPath.Substring($ClaudeDir.Length).TrimStart('\', '/').Replace('\', '/')
        if (-not (Test-IsSynced $relPath $Filter)) { return }

        $dest = Join-Path $RepoDir ($relPath.Replace('/', '\'))
        $destDir = Split-Path $dest -Parent
        if (-not (Test-Path $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        Copy-Item $fullPath $dest -Force
        $copied.Add($relPath)
    }
    return $copied.ToArray()
}

# $Skip: .claude-relative paths to leave alone (conflicts resolved as local or merged)
function Copy-RepoToClaude {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][hashtable]$Filter,
        [string[]]$Skip = @()
    )
    $copied = [System.Collections.Generic.List[string]]::new()

    # Test-IsSynced rejects .git and anything outside the include list
    Get-ChildItem -Path $RepoDir -Recurse -File | ForEach-Object {
        $fullPath = $_.FullName
        $relPath  = $fullPath.Substring($RepoDir.Length).TrimStart('\', '/').Replace('\', '/')
        if (-not (Test-IsSynced $relPath $Filter)) { return }
        if ($Skip -contains $relPath) { return }

        $dest = Join-Path $ClaudeDir ($relPath.Replace('/', '\'))
        $destDir = Split-Path $dest -Parent
        if (-not (Test-Path $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        Copy-Item $fullPath $dest -Force
        $copied.Add($relPath)
    }
    return $copied.ToArray()
}

function Remove-StaleRepoFiles {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    $deleted = [System.Collections.Generic.List[string]]::new()

    Get-ChildItem -Path $RepoDir -Recurse -File | ForEach-Object {
        $fullPath = $_.FullName
        $relPath  = $fullPath.Substring($RepoDir.Length).TrimStart('\', '/').Replace('\', '/')
        if (-not (Test-IsSynced $relPath $Filter)) { return }

        $source = Join-Path $ClaudeDir ($relPath.Replace('/', '\'))
        if (-not (Test-Path $source)) {
            Remove-Item $fullPath -Force
            $deleted.Add($relPath)
        }
    }
    return $deleted.ToArray()
}

function Remove-StaleClaudeFiles {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][hashtable]$Filter,
        [string[]]$Skip = @()
    )
    $deleted = [System.Collections.Generic.List[string]]::new()

    Get-ChildItem -Path $ClaudeDir -Recurse -File | ForEach-Object {
        $fullPath = $_.FullName
        $relPath  = $fullPath.Substring($ClaudeDir.Length).TrimStart('\', '/').Replace('\', '/')
        if (-not (Test-IsSynced $relPath $Filter)) { return }
        if ($Skip -contains $relPath) { return }

        $repoFile = Join-Path $SyncDir ($relPath.Replace('/', '\'))
        if (-not (Test-Path $repoFile)) {
            Remove-Item $fullPath -Force
            $deleted.Add($relPath)
        }
    }
    return $deleted.ToArray()
}

# CONFLICT DETECTION

function Get-LocalChangedFiles {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$CommitHash,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    # Prefix to strip when mapping repo-relative paths back to .claude-relative paths
    $subdirPrefix = Get-SubdirPrefix $RepoDir $SyncDir

    # Runs git keeping stdout only. Windows PowerShell 5.1 would otherwise turn
    # harmless stderr (CRLF warnings, "Updated N paths") into terminating errors.
    $git = { $ErrorActionPreference = 'Continue'; & git @args 2>$null }

    # Copy .claude into the repo working tree, ask git what changed vs CommitHash,
    # then restore the working tree. This lets git handle binary files correctly.
    try {
        Copy-ClaudeToRepo $ClaudeDir $SyncDir $Filter | Out-Null

        $diffOutput = & $git -C $RepoDir diff --name-only $CommitHash
        if ($LASTEXITCODE -ne 0) {
            throw "git diff failed"
        }
        # Also include untracked files (new files not yet committed)
        $untrackedOutput = & $git -C $RepoDir ls-files --others --exclude-standard
        $changed = @(
            @($diffOutput) + @($untrackedOutput) | Where-Object {
                if (-not $_) { return $false }
                $claudeRel = ConvertTo-ClaudeRelPath $_ $subdirPrefix
                $null -ne $claudeRel -and (Test-IsSynced $claudeRel $Filter)
            }
        )

        # Also detect files deleted locally (present in repo at CommitHash but not in .claude)
        $atCommit = & $git -C $RepoDir ls-tree -r --name-only $CommitHash
        if ($LASTEXITCODE -eq 0) {
            $atCommit = @($atCommit -split "`n" | Where-Object { $_ -ne '' })
            # Gone locally and absent at CommitHash: unchanged since the last sync,
            # only left in the work tree by a newer HEAD (e.g. a push that failed)
            $inCommit = [Collections.Generic.HashSet[string]]::new([string[]]$atCommit, [StringComparer]::Ordinal)
            $changed = @($changed | Where-Object {
                $claudeRel = ConvertTo-ClaudeRelPath $_ $subdirPrefix
                $inCommit.Contains($_) -or (Test-Path -LiteralPath (Join-Path $ClaudeDir ($claudeRel.Replace('/', '\'))))
            })
            foreach ($repoRel in $atCommit) {
                $claudeRel = ConvertTo-ClaudeRelPath $repoRel $subdirPrefix
                if ($null -eq $claudeRel -or -not (Test-IsSynced $claudeRel $Filter)) { continue }
                $localFull = Join-Path $ClaudeDir ($claudeRel.Replace('/', '\'))
                if (-not (Test-Path -LiteralPath $localFull)) {
                    if ($changed -notcontains $repoRel) {
                        $changed += $repoRel
                    }
                }
            }
        }
        return $changed
    } finally {
        # Always restore the repo working tree, including removing the untracked
        # copies, so a later push's `git add -A` cannot pick them up
        & $git -C $RepoDir checkout -- . | Out-Null
        & $git -C $RepoDir clean -fdq -e /.gitattributes -- $SyncDir | Out-Null
    }
}

function Get-RemoteChangedFiles {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][AllowNull()][string]$CommitHash,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    if ($null -eq $CommitHash -or $CommitHash -eq '') {
        return @()
    }
    $remoteHead = & git -C $RepoDir rev-parse FETCH_HEAD 2>&1
    if ($LASTEXITCODE -ne 0) { return @() }
    $remoteHead = $remoteHead.Trim()
    if ($remoteHead -eq $CommitHash) { return @() }

    $diffOutput = & git -C $RepoDir diff --name-only $CommitHash $remoteHead 2>&1
    if ($LASTEXITCODE -ne 0) { return @() }
    $subdirPrefix = Get-SubdirPrefix $RepoDir $SyncDir
    return $diffOutput -split "`n" | Where-Object {
        if (-not $_) { return $false }
        $claudeRel = ConvertTo-ClaudeRelPath $_ $subdirPrefix
        $null -ne $claudeRel -and (Test-IsSynced $claudeRel $Filter)
    }
}

function Test-ConflictExists {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$CommitHash,
        [Parameter(Mandatory)][hashtable]$Filter
    )
    $localChanged  = @(Get-LocalChangedFiles  $ClaudeDir $RepoDir $SyncDir $CommitHash $Filter)
    $remoteChanged = @(Get-RemoteChangedFiles $RepoDir $SyncDir $CommitHash $Filter)
    $conflictFiles = $localChanged | Where-Object { $remoteChanged -contains $_ }

    return @{
        HasConflict    = ($conflictFiles.Count -gt 0)
        LocalChanged   = $localChanged
        RemoteChanged  = $remoteChanged
        ConflictFiles  = $conflictFiles
    }
}

# GIT HELPERS

function Invoke-Git {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    # Windows PowerShell 5.1 turns any native stderr (fetch progress, CRLF
    # warnings) into a terminating error under Stop. git reports failure
    # through its exit code, so judge by that and keep stderr as plain text.
    $ErrorActionPreference = 'Continue'
    $output = & git -C $RepoDir @Arguments 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed:`n$output"
    }
    return ($output | Out-String).Trim()
}

function Get-RepoCurrentCommit {
    param([Parameter(Mandatory)][string]$RepoDir)
    return Invoke-Git $RepoDir @('rev-parse', 'HEAD')
}

function Get-RemoteHeadCommit {
    param([Parameter(Mandatory)][string]$RepoDir)
    return (Invoke-Git $RepoDir @('rev-parse', 'FETCH_HEAD')).Trim()
}

# PREREQUISITE CHECKS

function Assert-GitAvailable {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw "git is not installed or not on PATH. Install Git for Windows: https://git-scm.com/"
    }
}

function Assert-GhAvailable {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw "GitHub CLI (gh) is not installed or not on PATH. Install from: https://cli.github.com/"
    }
}

function Assert-GhAuthenticated {
    & gh auth status 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "GitHub CLI is not authenticated. Run: gh auth login"
    }
}

# USER PROMPTS

function Confirm-Prompt {
    param(
        [Parameter(Mandatory)][string]$Message,
        [bool]$Default = $false
    )
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    $response = Read-Host "$Message $hint"
    if ($response -eq '') { return $Default }
    return $response -match '^[Yy]'
}

# Prints a diff git wrote to $Path, coloured. File content is untrusted:
# control characters become '?' so escape sequences cannot drive the terminal.
# The diff goes through a file because PowerShell splits native output on a
# lone CR, which would let content forge diff lines. Write-Host keeps the
# output out of the caller's return value and supplies the colour.
function Write-DiffFile {
    param([Parameter(Mandatory)][string]$Path)
    $text = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false)) -replace '\r\n', "`n"
    $header = $false
    foreach ($raw in ($text.TrimEnd("`n") -split "`n")) {
        if ($raw -eq '') { continue }
        $line = $raw -replace '[\x00-\x08\x0B-\x1F\x7F-\x9F]', '?'
        if ($line.StartsWith('diff --git')) { $header = $true }
        if ($header -and $line.StartsWith('@@')) { $header = $false }
        $color = if ($header) { $null }
                 elseif ($line.StartsWith('@@')) { 'Cyan' }
                 elseif ($line.StartsWith('-')) { 'Red' }
                 elseif ($line.StartsWith('+')) { 'Green' }
        if ($color) { Write-Host $line -ForegroundColor $color } else { Write-Host $line }
    }
}

# Prints what the remote changed since the last sync: the diff of $BaseCommit
# (- last sync) vs FETCH_HEAD (+ remote) for each repo-relative file.
function Show-RemoteDiff {
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$BaseCommit,
        [Parameter(Mandatory)][string[]]$RepoRels
    )
    $ErrorActionPreference = 'Continue'
    $oldEncoding = [Console]::OutputEncoding
    $tmp = $null
    try {
        try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
        Write-Host ""
        Write-Ui "Remote changes since the last sync" Cyan -NoNewline
        Write-Host " (- last sync, + remote):"
        $tmp = [IO.Path]::GetTempFileName()
        foreach ($rel in $RepoRels) {
            # Literal pathspecs: names come from the remote, so no glob or :(magic)
            & git --literal-pathspecs -C $RepoDir --no-pager diff --no-color "--output=$tmp" $BaseCommit FETCH_HEAD -- $rel 2>&1 | Out-Host
            Write-DiffFile $tmp
        }
    } finally {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        try { [Console]::OutputEncoding = $oldEncoding } catch { }
    }
}

# Prints the remote (-) vs local (+) diff of one repo-relative file, or with
# $Base set to the last sync commit, what changed locally since then. The local
# copy is placed in the repo working tree so .gitattributes normalization applies,
# then the working tree is restored.
function Show-ConflictDiff {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$RepoRel,
        [string]$Base = 'FETCH_HEAD'
    )
    $label = if ($Base -eq 'FETCH_HEAD') { '- remote, + local' } else { '- last sync, + local' }
    # Windows PowerShell 5.1 turns redirected native stderr into terminating
    # errors under Stop; expected git noise (e.g. checkout of an untracked path
    # during cleanup) must not abort the pull
    $ErrorActionPreference = 'Continue'
    $claudeRel = ConvertTo-ClaudeRelPath $RepoRel (Get-SubdirPrefix $RepoDir $SyncDir)
    $localFull = Join-Path $ClaudeDir ($claudeRel.Replace('/', '\'))
    $repoFull  = Join-Path $RepoDir ($RepoRel.Replace('/', '\'))
    # git writes UTF-8; decode it as such so non-ASCII text is not garbled
    $oldEncoding = [Console]::OutputEncoding
    try {
        try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
        if (Test-Path -LiteralPath $localFull) {
            New-Item -ItemType Directory -Force -Path (Split-Path $repoFull) | Out-Null
            Copy-Item -LiteralPath $localFull -Destination $repoFull -Force
            # Intent-to-add so a file that is new on both sides still shows in the diff
            # Literal pathspecs throughout: names can come from the remote, so no glob or :(magic)
            & git --literal-pathspecs -C $RepoDir -c core.safecrlf=false add -N -- $RepoRel 2>&1 | Out-Null
        } elseif (Test-Path -LiteralPath $repoFull) {
            Remove-Item -LiteralPath $repoFull -Force
        }
        Write-Host ""
        Write-Ui "Diff of ${RepoRel}" Cyan -NoNewline
        Write-Host " (${label}):"
        $tmp = [IO.Path]::GetTempFileName()
        & git --literal-pathspecs -C $RepoDir -c core.safecrlf=false --no-pager diff --no-color "--output=$tmp" $Base -- $RepoRel 2>&1 | Out-Host
        Write-DiffFile $tmp
    } finally {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        & git --literal-pathspecs -C $RepoDir reset -q -- $RepoRel 2>&1 | Out-Null
        & git --literal-pathspecs -C $RepoDir checkout -- $RepoRel 2>&1 | Out-Null
        & git --literal-pathspecs -C $RepoDir clean -fq -- $RepoRel 2>&1 | Out-Null
        try { [Console]::OutputEncoding = $oldEncoding } catch { }
    }
}

# Three-way merges one conflicting repo-relative file (base = $BaseCommit,
# remote = FETCH_HEAD, local = .claude) into $TmpDir\merged. Base and remote are
# checked out with the repo's filters, so line endings match what pull copies.
# Returns @{ Path = merged file } on a clean merge, else @{ Reason = why not }.
function Merge-ConflictFile {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$RepoRel,
        [Parameter(Mandatory)][string]$BaseCommit,
        [Parameter(Mandatory)][string]$TmpDir
    )
    $ErrorActionPreference = 'Continue'
    $claudeRel = ConvertTo-ClaudeRelPath $RepoRel (Get-SubdirPrefix $RepoDir $SyncDir)
    $localFull = Join-Path $ClaudeDir ($claudeRel.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $localFull)) { return @{ Reason = 'deleted locally' } }
    $file = @{}
    foreach ($side in 'base', 'remote', 'merged') {
        New-Item -ItemType Directory -Force -Path (Join-Path $TmpDir $side) | Out-Null
        $file[$side] = Join-Path (Join-Path $TmpDir $side) ($RepoRel.Replace('/', '\'))
    }
    & git -C $RepoDir "--work-tree=$(Join-Path $TmpDir 'remote')" restore --source=FETCH_HEAD -- $RepoRel 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return @{ Reason = 'deleted remotely' } }
    & git -C $RepoDir "--work-tree=$(Join-Path $TmpDir 'base')" restore "--source=$BaseCommit" -- $RepoRel 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        # New on both sides: merge against an empty base
        New-Item -ItemType Directory -Force -Path (Split-Path $file.base) | Out-Null
        [IO.File]::WriteAllBytes($file.base, [byte[]]@())
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $file.merged) | Out-Null
    Copy-Item -LiteralPath $localFull -Destination $file.merged -Force
    # Merge with LF endings so a CRLF vs LF difference is not a conflict, then
    # give the result CRLF again if the local copy used it. Latin-1 maps bytes
    # 1:1, so the file's own encoding passes through untouched
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $crlf = $false
    foreach ($side in 'base', 'remote', 'merged') {
        $text = $latin1.GetString([IO.File]::ReadAllBytes($file[$side]))
        if ($side -eq 'merged') { $crlf = $text.Contains("`r`n") }
        [IO.File]::WriteAllBytes($file[$side], $latin1.GetBytes($text.Replace("`r`n", "`n")))
    }
    & git merge-file -q $file.merged $file.base $file.remote 2>&1 | Out-Null
    $rc = $LASTEXITCODE
    if ($rc -eq 0) {
        if ($crlf) {
            $text = $latin1.GetString([IO.File]::ReadAllBytes($file.merged))
            [IO.File]::WriteAllBytes($file.merged, $latin1.GetBytes($text.Replace("`n", "`r`n")))
        }
        return @{ Path = $file.merged }
    }
    if ($rc -gt 0 -and $rc -lt 128) { return @{ Reason = 'both sides changed the same lines' } }
    return @{ Reason = 'binary or unreadable file' }
}

# Asks file by file how to resolve each conflict. Returns a hashtable of
# .claude-relative path -> 'local', 'remote', or the path of a merged copy.
function Resolve-ConflictFiles {
    param(
        [Parameter(Mandatory)][string[]]$ConflictFiles,
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$BaseCommit,
        [Parameter(Mandatory)][string]$TmpDir
    )
    $prefix = Get-SubdirPrefix $RepoDir $SyncDir
    $result = @{}
    Write-Host ""
    Write-Ui "CONFLICT: $($ConflictFiles.Count) file(s) changed both locally and remotely." Red
    for ($i = 0; $i -lt $ConflictFiles.Count; $i++) {
        $repoRel   = $ConflictFiles[$i]
        $claudeRel = ConvertTo-ClaudeRelPath $repoRel $prefix
        Write-Host ""
        Write-Ui "[$($i + 1)/$($ConflictFiles.Count)]" Cyan -NoNewline
        Write-Host " $repoRel"
        while ($true) {
            $response = Read-Host "[M]erge / [L]ocal / [R]emote / [D]iff"
            # No console input left: stop rather than loop forever
            if ($null -eq $response) { throw "No input for conflict resolution; nothing was changed." }
            if ($response -match '^[Ll]') { $result[$claudeRel] = 'local'; break }
            if ($response -match '^[Rr]') { $result[$claudeRel] = 'remote'; break }
            if ($response -match '^[Dd]') {
                Show-ConflictDiff $ClaudeDir $RepoDir $SyncDir $repoRel
                # Name the file again: a long diff scrolls the header away
                Write-Host ""
                Write-Ui "[$($i + 1)/$($ConflictFiles.Count)]" Cyan -NoNewline
                Write-Host " $repoRel"
                continue
            }
            if ($response -match '^[Mm]') {
                $merge = Merge-ConflictFile $ClaudeDir $RepoDir $SyncDir $repoRel $BaseCommit $TmpDir
                if ($merge.Path) {
                    Write-Ok "Merged cleanly."
                    $result[$claudeRel] = $merge.Path
                    break
                }
                Write-Warn "Cannot merge automatically ($($merge.Reason)). Choose L or R."
                continue
            }
            Write-Warn "Please enter M, L, R or D."
        }
    }
    return $result
}

# SCRIPT UPDATE CHECK

# Fast-forwards the scripts' own git checkout when it is behind its upstream.
# Returns $true when it was updated, so the caller restarts. Only tells the user
# when it cannot fast-forward (local commits, or local edits in the way). Silent
# when git is missing, the scripts are not a git checkout, there is no upstream,
# or the fetch fails or takes over 5 seconds (offline, dropped packets), so it
# can never block a sync.
function Update-SyncScripts {
    param([Parameter(Mandatory)][string]$ScriptDir)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $false }
    $names = 'GIT_TERMINAL_PROMPT', 'GCM_INTERACTIVE', 'GIT_SSH_COMMAND'
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        # Only check a checkout that actually tracks these scripts
        & git -C $ScriptDir ls-files --error-unmatch _common.ps1 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        # Never prompt for credentials, passphrases or host keys just for an update check
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE     = 'never'
        $configSsh = & git -C $ScriptDir config core.sshCommand 2>$null
        if (-not $saved['GIT_SSH_COMMAND'] -and -not $configSsh) {
            $env:GIT_SSH_COMMAND = 'ssh -o BatchMode=yes -o ConnectTimeout=5'
        }
        # Hard 5 second cap, since git has no connect timeout of its own.
        # ponytail: Kill() stops git.exe only; a stuck child helper exits on its own timeout
        $p = Start-Process git -ArgumentList "-C `"$ScriptDir`" fetch --quiet" -WindowStyle Hidden -PassThru
        $null = $p.Handle  # 5.1 needs the handle cached to read ExitCode later
        if (-not $p.WaitForExit(5000)) {
            try { $p.Kill() } catch { }
            return $false
        }
        if ($p.ExitCode -ne 0) { return $false }
        $counts = (& git -C $ScriptDir rev-list --left-right --count 'HEAD...@{upstream}' 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $counts -notmatch '^(\d+)\s+(\d+)$') { return $false }
        $ahead  = [int]$Matches[1]
        $behind = [int]$Matches[2]
        if ($behind -eq 0) { return $false }
        if ($ahead -gt 0) {
            Write-Warn "Script updates available: $behind new commit(s) upstream, but your checkout also has $ahead local commit(s)."
            Write-Host "  Merge or rebase in `"$ScriptDir`" to update."
        } else {
            # 5.1 turns redirected stderr into an error, which Stop would throw
            $ErrorActionPreference = 'Continue'
            $edits = & git -C $ScriptDir status --porcelain --untracked-files=no 2>$null
            $clean = $LASTEXITCODE -eq 0 -and -not $edits
            # status hides edits to assume-unchanged files (lowercase in ls-files -v)
            $tracked = @(& git -C $ScriptDir ls-files -v -- ':/' 2>$null)
            if ($LASTEXITCODE -ne 0 -or ($tracked -cmatch '^[a-z]')) { $clean = $false }
            & git -C $ScriptDir merge --ff-only --quiet '@{upstream}' 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Write-Note "Scripts updated ($behind new commit(s)). Restarting..."
                Write-Host ""
                return $true
            }
            # A file locked by another program can stop git halfway: put the old
            # versions back, but never over the user's own edits
            if ($clean) { & git -C $ScriptDir checkout --quiet -- ':/' 2>&1 | Out-Null }
            Write-Warn "Script updates available: $behind new commit(s) upstream, but updating failed. To see why, run:"
            Write-Host "  git -C `"$ScriptDir`" pull --ff-only"
        }
        Write-Host ""
        return $false
    } catch {
        return $false
    } finally {
        # Newer PowerShell versions set an empty variable when given $null, and an
        # empty GIT_SSH_COMMAND breaks git over ssh, so remove those instead
        foreach ($name in $names) {
            if ($null -eq $saved[$name]) { Remove-Item "env:$name" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
    }
}

# PLUGIN SYNC
# The shared plugin list is <syncDir>\plugins.json:
#   {"plugins": {"name@marketplace": true|false}, "marketplaces": {"name": <source>}}
# true = enabled, false = installed but disabled, missing = not installed.
# Plugins are never copied as files; pull asks per plugin and applies each
# answer with the `claude plugin` CLI. Per machine, config.json keeps:
#   pluginBaseline - states last agreed with the remote, so a push only sends
#                    what changed on this machine and a pull does not ask
#                    about changes still waiting to be pushed
#   pluginIgnore   - ids this machine never asks about or pushes ("Never")
# plugins.json comes from a shared repo, so it is untrusted: every id and
# marketplace source is validated before it reaches the CLI or the terminal,
# and a file of the wrong shape is read as an empty list.
# Mirrors the bash version in _common.sh; keep the two in step.

$script:PluginsFile = 'plugins.json'
# Leading alphanumeric so an id or source can never be read as a CLI option.
# \z because .NET's $ also matches before a trailing newline. The URL allows
# printable ASCII only, so a source shown in the confirm prompt cannot carry
# terminal escape sequences.
$script:PluginIdRe   = '^[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9._-]*\z'
$script:GithubRepoRe = '^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+\z'
$script:GitUrlRe     = '^(https://|git@)[!-~]+\z'

# Plugin ids are case-sensitive, PowerShell hashtables are not by default.
function New-OrdinalTable {
    return , ([System.Collections.Hashtable]::new([StringComparer]::Ordinal))
}

function ConvertTo-OrdinalTable {
    param([AllowNull()]$Object)
    $table = New-OrdinalTable
    if ($Object -is [PSCustomObject]) {
        foreach ($p in $Object.PSObject.Properties) { $table[$p.Name] = $p.Value }
    }
    return , $table
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [IO.File]::ReadAllText($Path).Trim()
    # Every file read here is a JSON object. Anything else (blank, or an array,
    # which pwsh 7 would unwrap when it has one element) reads as $null.
    if (-not $raw.StartsWith('{')) { return $null }
    return $raw | ConvertFrom-Json
}

# PowerShell's -eq coerces the right side to the left side's type, so
# $false -eq $null is true. Plugin states need exact true / false / null.
function Test-PluginStateEqual {
    param([AllowNull()]$A, [AllowNull()]$B)
    if ($null -eq $A -or $null -eq $B) { return ($null -eq $A -and $null -eq $B) }
    return ($A -is [bool] -and $B -is [bool] -and $A -eq $B)
}

# A marketplace source another machine can add: a GitHub repo or a git/https
# URL. Anything else (a local directory or file) exists on one machine only.
function Test-ShareableSource {
    param([AllowNull()]$Source)
    if ($Source -isnot [PSCustomObject] -or $Source.source -isnot [string]) { return $false }
    $arg = $null
    if ($Source.source -ceq 'github') { $arg = $Source.repo }
    elseif ($Source.source -ceq 'git' -or $Source.source -ceq 'url') { $arg = $Source.url }
    return ($arg -is [string] -and ($arg -cmatch $script:GithubRepoRe -or $arg -cmatch $script:GitUrlRe))
}

# Names of the marketplaces in Markets whose source is not shareable.
function Get-LocalOnlyMarketplaces {
    param([Parameter(Mandatory)][hashtable]$Markets)
    return , [string[]]@($Markets.Keys | Where-Object { -not (Test-ShareableSource $Markets[$_]) })
}

# True when the plugin id comes from one of the LocalOnly marketplaces.
function Test-LocalOnlyPlugin {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$LocalOnly)
    return ($LocalOnly -ccontains $Id.Substring($Id.IndexOf('@') + 1))
}

# Drops from Plugins every id from one of the LocalOnly marketplaces, so
# plugins from local marketplaces stay on their machine.
function Remove-LocalOnlyPlugins {
    param([Parameter(Mandatory)][hashtable]$Plugins, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$LocalOnly)
    foreach ($id in @($Plugins.Keys)) {
        if (Test-LocalOnlyPlugin $id $LocalOnly) { $Plugins.Remove($id) }
    }
}

function Get-SortedIds {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tables)
    $set = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($t in $Tables) { foreach ($k in $t.Keys) { [void]$set.Add($k) } }
    return , @($set)
}

# This machine's user-scope plugins as id -> $true (enabled) / $false (disabled),
# leaving out plugins from local marketplaces, which are never synced.
function Get-LocalPlugins {
    param([Parameter(Mandatory)][string]$ClaudeDir)
    $inst = Read-JsonFile (Join-Path $ClaudeDir 'plugins\installed_plugins.json')
    $set  = Read-JsonFile (Join-Path $ClaudeDir 'settings.json')
    $enabled = if ($null -ne $set) { ConvertTo-OrdinalTable $set.enabledPlugins } else { New-OrdinalTable }
    $result = New-OrdinalTable
    if ($null -ne $inst -and $inst.plugins -is [PSCustomObject]) {
        foreach ($p in $inst.plugins.PSObject.Properties) {
            if (@($p.Value | Where-Object { $_.scope -eq 'user' }).Count -gt 0) {
                $result[$p.Name] = ($enabled[$p.Name] -is [bool] -and $enabled[$p.Name])
            }
        }
    }
    Remove-LocalOnlyPlugins $result (Get-LocalOnlyMarketplaces (Get-LocalMarketplaces $ClaudeDir))
    return , $result
}

# This machine's known marketplaces as name -> source object.
function Get-LocalMarketplaces {
    param([Parameter(Mandatory)][string]$ClaudeDir)
    $known = Read-JsonFile (Join-Path $ClaudeDir 'plugins\known_marketplaces.json')
    $result = New-OrdinalTable
    if ($known -is [PSCustomObject]) {
        foreach ($p in $known.PSObject.Properties) {
            if ($p.Value.source -is [PSCustomObject]) { $result[$p.Name] = $p.Value.source }
        }
    }
    return , $result
}

# Keeps only well-formed entries of a parsed plugins.json. Local marketplaces
# (from a list an older version pushed) and their plugins are dropped.
function ConvertTo-PluginList {
    param([AllowNull()]$Object)
    $plugins = New-OrdinalTable
    $markets = New-OrdinalTable
    if ($Object -is [PSCustomObject]) {
        if ($Object.plugins -is [PSCustomObject]) {
            foreach ($p in $Object.plugins.PSObject.Properties) {
                if ($p.Name -cmatch $script:PluginIdRe -and $p.Value -is [bool]) { $plugins[$p.Name] = $p.Value }
            }
        }
        if ($Object.marketplaces -is [PSCustomObject]) {
            foreach ($p in $Object.marketplaces.PSObject.Properties) {
                if ($p.Value -is [PSCustomObject]) { $markets[$p.Name] = $p.Value }
            }
        }
    }
    $localOnly = Get-LocalOnlyMarketplaces $markets
    Remove-LocalOnlyPlugins $plugins $localOnly
    foreach ($m in $localOnly) { $markets.Remove($m) }
    return @{ Plugins = $plugins; Marketplaces = $markets }
}

function Read-RepoPluginList {
    param([Parameter(Mandatory)][string]$SyncDir)
    return ConvertTo-PluginList (Read-JsonFile (Join-Path $SyncDir $script:PluginsFile))
}

# JSON with keys sorted (two levels into marketplace sources), so equal lists
# serialize equally.
function ConvertTo-PluginListJson {
    param([Parameter(Mandatory)][hashtable]$List, [switch]$Compress)
    $markets = [ordered]@{}
    foreach ($k in (Get-SortedIds @(, $List.Marketplaces))) {
        $src = [ordered]@{}
        foreach ($p in ($List.Marketplaces[$k].PSObject.Properties | Sort-Object Name -CaseSensitive)) { $src[$p.Name] = $p.Value }
        $markets[$k] = $src
    }
    $plugins = [ordered]@{}
    foreach ($k in (Get-SortedIds @(, $List.Plugins))) { $plugins[$k] = $List.Plugins[$k] }
    $json = [ordered]@{ marketplaces = $markets; plugins = $plugins } | ConvertTo-Json -Depth 10 -Compress:$Compress
    return $json -replace "`r`n", "`n"
}

function Get-PluginBaseline {
    param([Parameter(Mandatory)][PSCustomObject]$Config)
    $base = New-OrdinalTable
    $raw = ConvertTo-OrdinalTable $Config.pluginBaseline
    foreach ($k in $raw.Keys) { if ($raw[$k] -is [bool]) { $base[$k] = $raw[$k] } }
    return , $base
}

function Get-PluginIgnore {
    param([Parameter(Mandatory)][PSCustomObject]$Config)
    if ($Config.pluginIgnore -isnot [array]) { return , @() }
    return , @($Config.pluginIgnore | Where-Object { $_ -is [string] -and $_ -ne '' })
}

# pluginBaseline, or on a machine that has none yet, its local state for ids
# already in the shared list, so a first push adds what is new without
# overwriting other machines' entries.
function Get-EffectiveBaseline {
    param(
        [Parameter(Mandatory)][PSCustomObject]$Config,
        [Parameter(Mandatory)][hashtable]$LocalPlugins,
        [Parameter(Mandatory)][hashtable]$Remote
    )
    if ($Config.PSObject.Properties.Name -contains 'pluginBaseline') { return , (Get-PluginBaseline $Config) }
    $base = New-OrdinalTable
    foreach ($k in $LocalPlugins.Keys) {
        if ($Remote.Plugins.ContainsKey($k)) { $base[$k] = $LocalPlugins[$k] }
    }
    return , $base
}

# Reads the shared list, this machine's plugins, and the names of its local
# marketplaces (LocalOnly). Warns and returns $null
# when any of them is not valid JSON, so callers skip the plugin step instead of
# aborting the sync or writing a broken list.
function Get-PluginState {
    param([Parameter(Mandatory)][string]$ClaudeDir, [Parameter(Mandatory)][string]$SyncDir)
    try {
        return @{
            Remote    = (Read-RepoPluginList $SyncDir)
            Local     = (Get-LocalPlugins $ClaudeDir)
            LocalOnly = (Get-LocalOnlyMarketplaces (Get-LocalMarketplaces $ClaudeDir))
        }
    } catch {
        Write-Warning "Plugin sync skipped, $(Join-Path $SyncDir $script:PluginsFile) or this machine's plugin files could not be read: $_"
        return $null
    }
}

# One entry per plugin whose state here differs from the remote list. Kind is
# 'push' when only this machine changed it since the baseline (the next push
# sends it), 'ask' otherwise. Ignored ids are skipped, and so are plugins that
# are off on both sides (disabled on one, not installed on the other), and
# plugins from a marketplace that is local on this machine (LocalOnly).
# Without a baseline (first plugin sync on this machine) every difference is 'ask'.
function Get-PluginDifferences {
    param(
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][hashtable]$LocalPlugins,
        [Parameter(Mandatory)][PSCustomObject]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$LocalOnly
    )
    $ignore  = Get-PluginIgnore $Config
    $hasBase = $Config.PSObject.Properties.Name -contains 'pluginBaseline'
    $base    = Get-EffectiveBaseline $Config $LocalPlugins $Remote
    $diffs = [System.Collections.Generic.List[object]]::new()
    foreach ($id in (Get-SortedIds @($Remote.Plugins, $LocalPlugins))) {
        if ($id -cnotmatch $script:PluginIdRe -or $ignore -ccontains $id -or (Test-LocalOnlyPlugin $id $LocalOnly)) { continue }
        $rv = $Remote.Plugins[$id]
        $lv = $LocalPlugins[$id]
        if (Test-PluginStateEqual $rv $lv) { continue }
        if ($rv -is [bool] -and -not $rv -and $null -eq $lv) { continue }
        if ($lv -is [bool] -and -not $lv -and $null -eq $rv) { continue }
        $kind = if ($hasBase -and (Test-PluginStateEqual $rv $base[$id])) { 'push' } else { 'ask' }
        $diffs.Add([PSCustomObject]@{ Kind = $kind; Id = $id; Remote = $rv; Local = $lv })
    }
    return , $diffs.ToArray()
}

# The plugin list a push writes: the remote list with this machine's changes
# since the baseline applied, plus the marketplaces those plugins need. Shared
# entries from a marketplace that is local here are left as they are, and
# local marketplaces are never added.
function Build-PushedPluginList {
    param(
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][hashtable]$LocalPlugins,
        [Parameter(Mandatory)][hashtable]$LocalMarketplaces,
        [Parameter(Mandatory)][PSCustomObject]$Config
    )
    $base   = Get-EffectiveBaseline $Config $LocalPlugins $Remote
    $ignore = Get-PluginIgnore $Config
    $plugins = New-OrdinalTable
    foreach ($k in $Remote.Plugins.Keys) { $plugins[$k] = $Remote.Plugins[$k] }
    $localOnly = Get-LocalOnlyMarketplaces $LocalMarketplaces
    foreach ($id in (Get-SortedIds @($LocalPlugins, $base))) {
        if ($id -cnotmatch $script:PluginIdRe -or $ignore -ccontains $id -or (Test-LocalOnlyPlugin $id $localOnly)) { continue }
        if (Test-PluginStateEqual $LocalPlugins[$id] $base[$id]) { continue }
        if ($null -eq $LocalPlugins[$id]) { $plugins.Remove($id) } else { $plugins[$id] = $LocalPlugins[$id] }
    }
    $markets = New-OrdinalTable
    foreach ($src in @($LocalMarketplaces, $Remote.Marketplaces)) {
        foreach ($m in $src.Keys) {
            if (-not (Test-ShareableSource $src[$m])) { continue }
            $used = @($plugins.Keys | Where-Object { $_.EndsWith("@$m", [StringComparison]::Ordinal) }).Count -gt 0
            if ($used) { $markets[$m] = $src[$m] }
        }
    }
    return @{ Plugins = $plugins; Marketplaces = $markets }
}

function Set-ConfigProperty {
    param([Parameter(Mandatory)][PSCustomObject]$Config, [Parameter(Mandatory)][string]$Name, [AllowNull()]$Value)
    $Config | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

# Updates pluginBaseline: an id where this machine now matches the remote
# takes that state, the rest keep their old baseline. An ignored id records
# this machine's state, so removing it from pluginIgnore later does not turn
# it into a local change that a push would send.
function Update-PluginBaseline {
    param(
        [Parameter(Mandatory)][PSCustomObject]$Config,
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][hashtable]$LocalPlugins
    )
    $base   = Get-EffectiveBaseline $Config $LocalPlugins $Remote
    $ignore = Get-PluginIgnore $Config
    foreach ($id in (Get-SortedIds @($base, $LocalPlugins, $Remote.Plugins))) {
        $agreed = Test-PluginStateEqual $LocalPlugins[$id] $Remote.Plugins[$id]
        if (-not $agreed -and $ignore -cnotcontains $id) { continue }
        if ($null -eq $LocalPlugins[$id]) { $base.Remove($id) } else { $base[$id] = $LocalPlugins[$id] }
    }
    Set-PluginBaseline $Config $base
}

function Set-PluginBaseline {
    param([Parameter(Mandatory)][PSCustomObject]$Config, [Parameter(Mandatory)][hashtable]$Base)
    $sorted = [ordered]@{}
    foreach ($k in (Get-SortedIds @(, $Base))) { $sorted[$k] = $Base[$k] }
    Set-ConfigProperty $Config 'pluginBaseline' ([PSCustomObject]$sorted)
}

# Push: writes plugins.json into SyncDir when the shared list changes.
function Write-PluginList {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][PSCustomObject]$Config
    )
    $path  = Join-Path $SyncDir $script:PluginsFile
    $state = Get-PluginState $ClaudeDir $SyncDir
    if ($null -eq $state) { return }
    $remote = $state.Remote
    try {
        $markets = Get-LocalMarketplaces $ClaudeDir
    } catch {
        $markets = New-OrdinalTable
    }
    $new    = Build-PushedPluginList $remote $state.Local $markets $Config
    if ((Test-Path -LiteralPath $path) -and
        (ConvertTo-PluginListJson $new -Compress) -ceq (ConvertTo-PluginListJson $remote -Compress)) { return }
    New-Item -ItemType Directory -Force -Path $SyncDir | Out-Null
    [IO.File]::WriteAllText($path, (ConvertTo-PluginListJson $new) + "`n", [Text.UTF8Encoding]::new($false))
    Write-Field "  Plugins " "shared plugin list updated"
}

# Push and pull: records the plugin states now agreed with the remote.
function Save-PluginBaseline {
    param([Parameter(Mandatory)][string]$ClaudeDir, [Parameter(Mandatory)][string]$SyncDir)
    $state = Get-PluginState $ClaudeDir $SyncDir
    if ($null -eq $state) { return }
    $config = Load-SyncConfig
    Update-PluginBaseline $config $state.Remote $state.Local
    Save-SyncConfig $config
}

function Get-PluginStateLabel {
    param([AllowNull()]$State)
    if ($State -is [bool]) { if ($State) { return 'enabled' } else { return 'disabled' } }
    return 'not installed'
}

# Runs `claude plugin ...` with empty stdin, so it can never hang on a prompt.
# Returns $true on success.
function Invoke-ClaudePlugin {
    param([Parameter(Mandatory)][string[]]$Arguments)
    # Windows PowerShell 5.1 turns native stderr into terminating errors under Stop
    $ErrorActionPreference = 'Continue'
    # claude writes UTF-8; the console's legacy code page would garble it (a
    # check mark shows as "Γ£ö")
    $oldEncoding = [Console]::OutputEncoding
    try {
        try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
        # Piped, claude leaves "Installing plugin..." without a newline, so the
        # check mark starts its own line here, in green
        $check = [string][char]0x2714
        $null | & claude plugin @Arguments 2>&1 | ForEach-Object {
            $line = "$_"
            $i = $line.IndexOf($check)
            # Split only after real text, so an indented check mark keeps its line
            if ($i -gt 0 -and $line.Substring(0, $i).Trim()) {
                Write-Host $line.Substring(0, $i).TrimEnd()
                $line = $line.Substring($i)
                $i = 0
            }
            if ($i -ge 0) {
                Write-Host $line.Substring(0, $i) -NoNewline
                Write-Host $check -ForegroundColor Green -NoNewline
                Write-Host $line.Substring($i + 1)
            } else {
                Write-Host $line
            }
        }
        return ($LASTEXITCODE -eq 0)
    } finally {
        try { [Console]::OutputEncoding = $oldEncoding } catch { }
    }
}

# Adds the marketplace a plugin id needs, if this machine lacks it, after the
# user confirms its source. Returns $false if it is unavailable.
function Confirm-PluginMarketplace {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][string]$ClaudeDir
    )
    $mk = $Id.Substring($Id.IndexOf('@') + 1)
    try {
        $known = Get-LocalMarketplaces $ClaudeDir
    } catch {
        $known = New-OrdinalTable
    }
    if ($known.ContainsKey($mk)) { return $true }
    $src = $Remote.Marketplaces[$mk]
    $arg = $null
    if ($null -ne $src) {
        if ($src.source -ceq 'github') { $arg = $src.repo }
        elseif ($src.source -ceq 'git' -or $src.source -ceq 'url') { $arg = $src.url }
    }
    if (-not ($arg -is [string] -and ($arg -cmatch $script:GithubRepoRe -or $arg -cmatch $script:GitUrlRe))) {
        Write-Host "  Marketplace '$mk' is not known here and the shared list has no usable source for it."
        Write-Host "  Add it by hand with: claude plugin marketplace add <source>"
        return $false
    }
    if (-not (Confirm-Prompt "  Add marketplace '$mk' from $arg? Its plugins can run code on this machine.")) { return $false }
    return (Invoke-ClaudePlugin @('marketplace', 'add', $arg))
}

# Saves plugin state after a pull. Never: ids added to pluginIgnore. Push: ids
# dropped from the baseline so the next push sends this machine's state.
# Hold: asked ids that were skipped or applied; each records this machine's
# current state, so a push leaves the shared entry alone and, if they still
# differ, the next pull asks again.
function Save-PullPluginState {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Hold,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Never,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Push
    )
    $localPlugins = Get-LocalPlugins $ClaudeDir
    $config = Load-SyncConfig
    $ignore = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    # Assign first: the function returns the list wrapped, and @(...) around
    # the call would keep that wrapper as a single element
    $existing = Get-PluginIgnore $config
    foreach ($id in @($existing) + $Never) { if ($id) { [void]$ignore.Add($id) } }
    Set-ConfigProperty $config 'pluginIgnore' @($ignore)
    Update-PluginBaseline $config $Remote $localPlugins
    $base = Get-PluginBaseline $config
    foreach ($id in $Hold) {
        if ($null -eq $localPlugins[$id]) { $base.Remove($id) } else { $base[$id] = $localPlugins[$id] }
    }
    foreach ($id in $Push) { $base.Remove($id) }
    Set-PluginBaseline $config $base
    Save-SyncConfig $config
}

# Pull: asks about each plugin that differs from the shared list and applies
# the answers. Prints the differences instead when there is no console input.
function Sync-PluginsAfterPull {
    param([Parameter(Mandatory)][string]$ClaudeDir, [Parameter(Mandatory)][string]$SyncDir)
    if (-not (Test-Path -LiteralPath (Join-Path $SyncDir $script:PluginsFile))) { return }
    $state = Get-PluginState $ClaudeDir $SyncDir
    if ($null -eq $state) { return }
    $config = Load-SyncConfig
    $remote = $state.Remote
    $diffs  = Get-PluginDifferences $remote $state.Local $config $state.LocalOnly
    $pending = @($diffs | Where-Object { $_.Kind -eq 'push' })
    $ask     = @($diffs | Where-Object { $_.Kind -eq 'ask' })

    if ($pending.Count -gt 0) {
        Write-Heading "Plugin changes on this machine, sent on next push:"
        foreach ($d in $pending) {
            Write-Host "  $($d.Id): $(Get-PluginStateLabel $d.Local) here, $(Get-PluginStateLabel $d.Remote) in shared list"
        }
    }
    if ($ask.Count -eq 0) {
        Save-PluginBaseline $ClaudeDir $SyncDir
        return
    }

    Write-Host ""
    Write-Heading "Plugins differ between this machine and the shared list:"
    foreach ($d in $ask) {
        Write-Host "  $($d.Id): shared $(Get-PluginStateLabel $d.Remote), here $(Get-PluginStateLabel $d.Local)"
    }
    $askIds = [string[]]@($ask | ForEach-Object { $_.Id })
    # -NonInteractive (e.g. a scheduled task) keeps a console but Read-Host fails
    $nonInteractive = @([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^(--?|/|[\u2013\u2014\u2015])noni' }).Count -gt 0
    if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive -or $nonInteractive) {
        Write-Warn "No console input, so no plugin changes were made. Run the pull in a terminal to choose."
        Save-PullPluginState $ClaudeDir $remote $askIds @() @()
        return
    }
    if (-not (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Warn "claude CLI not found on PATH, so no plugin changes were made."
        Save-PullPluginState $ClaudeDir $remote $askIds @() @()
        return
    }

    $hold  = [System.Collections.Generic.List[string]]::new()
    $never = [System.Collections.Generic.List[string]]::new()
    $push  = [System.Collections.Generic.List[string]]::new()
    $auto  = @{}
    for ($i = 0; $i -lt $ask.Count; $i++) {
        $d = $ask[$i]
        $cat = "$(Get-PluginStateLabel $d.Remote)/$(Get-PluginStateLabel $d.Local)"
        $choices = switch ($cat) {
            'enabled/not installed' { '[I]nstall / [S]kip / [N]ever on this machine' }
            'enabled/disabled'      { '[E]nable / [S]kip / [N]ever on this machine' }
            'disabled/enabled'      { '[D]isable / [S]kip / [N]ever on this machine' }
            'not installed/enabled' { '[U]ninstall / [D]isable / [P]ush back to shared list / [S]kip / [N]ever (local-only)' }
            default { $null }
        }
        if ($null -eq $choices) { continue }
        $answer = $auto[$cat]
        if (-not $answer) {
            Write-Host ""
            Write-Ui "$($d.Id)" Cyan -NoNewline
            Write-Host " (shared: $(Get-PluginStateLabel $d.Remote), here: $(Get-PluginStateLabel $d.Local))"
            while ($true) {
                $answer = (Read-Host "  $choices")
                $answer = if ($answer.Length -gt 0) { $answer.Substring(0, 1).ToUpperInvariant() } else { '' }
                if ($answer -ne '' -and $choices.Contains("[$answer]")) { break }
                Write-Warn "  Please enter one of the bracketed letters."
            }
            $remaining = 0
            for ($j = $i + 1; $j -lt $ask.Count; $j++) {
                if ("$(Get-PluginStateLabel $ask[$j].Remote)/$(Get-PluginStateLabel $ask[$j].Local)" -eq $cat) { $remaining++ }
            }
            if ($remaining -gt 0 -and (Confirm-Prompt "  Use the same answer for the $remaining other plugin(s) like this?")) {
                $auto[$cat] = $answer
            }
        }
        $id = $d.Id
        switch ($answer) {
            'I' {
                $ok = (Confirm-PluginMarketplace $id $remote $ClaudeDir) -and
                      (Invoke-ClaudePlugin @('install', '--scope', 'user', $id))
                if (-not $ok) { Write-Warn "  Install of $id failed or was skipped." }
            }
            'E' { if (-not (Invoke-ClaudePlugin @('enable', '--scope', 'user', $id))) { Write-Warn "  Enable of $id failed." } }
            'D' { if (-not (Invoke-ClaudePlugin @('disable', '--scope', 'user', $id))) { Write-Warn "  Disable of $id failed." } }
            'U' { if (-not (Invoke-ClaudePlugin @('uninstall', '--scope', 'user', '--keep-data', $id))) { Write-Warn "  Uninstall of $id failed." } }
            'P' { $push.Add($id) }
            'N' { $never.Add($id) }
        }
        if ($answer -ne 'P' -and $answer -ne 'N') { $hold.Add($id) }
    }

    Save-PullPluginState $ClaudeDir $remote $hold.ToArray() $never.ToArray() $push.ToArray()
    if ($push.Count -gt 0) {
        Write-Host "Run claude-sync -Push to send kept plugins back to the shared list."
    }
    Write-Host "Plugin changes take effect in new Claude Code sessions."
}

# SYNC ACTIONS
# The bodies of claude-sync -Init, -Pull and -Push. Each is the whole action
# of one claude-sync run, so xit ends that run; the menu starts them as
# child runs (& claude-sync.ps1 -Pull), which keeps an early exit contained.

# First-run setup: prompt for repo URL, clone, write config.
function Invoke-SyncInit {
    # CHECKS

    Assert-GitAvailable

    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Write-Host "GitHub CLI (gh) is required but was not found on this machine."
        Write-Host ""
        Write-Host "Download it from: https://cli.github.com/"
        Write-Host ""
        Write-Host "After installing, run: gh auth login"
        exit 1
    }

    Assert-GhAuthenticated

    # RE-INIT WARNING

    $existing = Load-SyncConfig
    if ($null -ne $existing) {
        Write-Host "Config already exists at $(Get-SyncConfigPath)."
        Write-Host "Re-running init will re-clone the repo and overwrite the current config."
        if (-not (Confirm-Prompt "Continue?")) {
            # Back to the caller, which shows the menu with the current config
            Write-Note "Aborted."
            return
        }
    }

    # REPO URL

    $repoUrl = ''
    while ($repoUrl -eq '') {
        $repoUrl = (Read-Host "Enter the GitHub repo URL (e.g. https://github.com/user/repo.git)").Trim()
        if ($repoUrl -eq '') {
            Write-Host "Repo URL cannot be empty."
        }
    }

    # REPO SUBDIR

    $rawSubdir  = (Read-Host "Subdirectory in repo to sync into (leave blank for root)").Trim()
    $repoSubdir = if ($rawSubdir -ne '') { $rawSubdir.Trim('/\').Replace('\', '/') } else { '' }

    # RESOLVE PATHS

    $claudeDir = Get-ClaudeDir
    $repoDir   = Get-RepoDir
    $syncDir   = if ($repoSubdir -ne '') { Join-Path $repoDir $repoSubdir.Replace('/', '\') } else { $repoDir }
    $syncRoot  = Split-Path $repoDir -Parent

    Write-Host ""
    Write-Field "Claude dir " $claudeDir
    Write-Field "Repo cache " $repoDir
    if ($repoSubdir -ne '') {
        Write-Field "Sync subdir" $repoSubdir
    }
    Write-Field "Config     " (Get-SyncConfigPath)
    Write-Host ""

    # ENSURE SYNC ROOT EXISTS

    if (-not (Test-Path $syncRoot)) {
        New-Item -ItemType Directory -Path $syncRoot -Force | Out-Null
    }

    # HANDLE EXISTING REPO DIR

    if (Test-Path $repoDir) {
        Write-Host "Repo dir already exists: $repoDir"
        if (Confirm-Prompt "Delete and re-clone?") {
            Remove-Item $repoDir -Recurse -Force
        } else {
            # Nothing changed yet; the caller shows the menu if a config exists
            Write-Note "Aborted."
            return
        }
    }

    # CLONE

    Write-Note "Cloning $repoUrl ..."
    & git clone $repoUrl $repoDir
    if ($LASTEXITCODE -ne 0) {
        Write-Error "git clone failed."
        exit 1
    }

    # CREATE .gitattributes IF REPO IS EMPTY (normalise line endings)
    # Only a brand-new repo with no commits gets one; an existing repo keeps
    # its own, which a later push would otherwise overwrite.

    $isEmpty = $false
    try { Invoke-Git $repoDir @('rev-parse', '--verify', '--quiet', 'HEAD') | Out-Null } catch { $isEmpty = $true }
    if ($isEmpty) {
        $gitattributes = Join-Path $repoDir '.gitattributes'
        # No byte-order mark (Windows PowerShell's UTF8 adds one): git would
        # read the first pattern as "﻿*" and never match it
        [IO.File]::WriteAllText($gitattributes, "* text=auto`n", [Text.UTF8Encoding]::new($false))
        Write-Host "Created .gitattributes in empty repo (line-ending normalisation)."
    }

    # ENSURE SYNC SUBDIR EXISTS IN REPO

    if ($repoSubdir -ne '' -and -not (Test-Path $syncDir)) {
        New-Item -ItemType Directory -Path $syncDir -Force | Out-Null
        Write-Host "Created sync subdirectory: $repoSubdir"
    }

    # WRITE CONFIG
    # No sync baseline yet: init clones but copies nothing into .claude, so the
    # first pull or push starts from scratch.

    $config = [PSCustomObject]@{
        repoUrl        = $repoUrl
        repoSubdir     = $repoSubdir
        repoDir        = $repoDir
        claudeDir      = $claudeDir
        lastSyncCommit = $null
        lastSyncTime   = $null
        # Only paths matching an include (and no exclusion) are synced
        includes       = @($script:DefaultIncludes)
        exclusions     = @('*.log')
    }
    Save-SyncConfig $config

    Write-Host ""
    Write-Ok "Init complete."
    if ($isEmpty) {
        Write-Host "The repo is empty, so the first sync is a push of this machine's files."
    } else {
        Write-Host "The repo has content: pull to start from it, or push to replace it with this machine's files."
    }
    Write-Host ""
}

# Fetch the remote repo and sync its contents into ~/.claude.
# -Force re-copies all files even if the remote commit matches the last sync.
function Invoke-SyncPull {
    param([switch]$Force)

    # LOAD CONFIG

    $config = Load-SyncConfig
    if ($null -eq $config) {
        Write-Error "Not set up yet. Run claude-sync -Init first."
        exit 1
    }

    $claudeDir  = $config.claudeDir
    $repoDir    = $config.repoDir
    $syncDir    = if ($config.repoSubdir) { Join-Path $repoDir $config.repoSubdir.Replace('/', '\') } else { $repoDir }
    $filter     = Get-SyncFilter $config
    $lastSync   = $config.lastSyncCommit

    Assert-GitAvailable

    # FETCH

    Write-Note "Fetching from remote..."
    Invoke-Git $repoDir @('fetch', 'origin')

    # CHECK IF REMOTE HAS ANYTHING NEW

    $remoteHead = $null
    try {
        $remoteHead = Get-RemoteHeadCommit $repoDir
    } catch {
        Write-Error "Could not determine remote HEAD. The repo may be empty or unreachable."
        exit 1
    }

    if ($remoteHead -eq $lastSync -and -not $Force) {
        Write-Ok "Already up to date."
        Sync-PluginsAfterPull $claudeDir $syncDir
        exit 0
    }

    # Merged copies wait here until they are written to .claude; holds copies of
    # synced files, so it is always removed
    $mergeTmp = Join-Path ([IO.Path]::GetTempPath()) ("claude-sync-merge-" + [guid]::NewGuid().ToString('N'))
    try {

    # CONFLICT DETECTION

    # .claude-relative path -> 'local', 'remote' or merged copy path
    $resolutions = @{}

    if ($null -ne $lastSync -and (Test-Path $claudeDir)) {
        Write-Note "Checking for conflicts..."
        $conflictInfo = Test-ConflictExists $claudeDir $repoDir $syncDir $lastSync $filter

        if ($conflictInfo.HasConflict) {
            $resolutions = Resolve-ConflictFiles @($conflictInfo.ConflictFiles) $claudeDir $repoDir $syncDir $lastSync $mergeTmp
        }

        # Files changed only locally (edited, added or deleted) are newer than the
        # remote's copy, so pull leaves them for the next push
        $prefix = Get-SubdirPrefix $repoDir $syncDir
        foreach ($f in $conflictInfo.LocalChanged) {
            if ($conflictInfo.ConflictFiles -notcontains $f) {
                $resolutions[(ConvertTo-ClaudeRelPath $f $prefix)] = 'local'
            }
        }
    }
    $keep = @($resolutions.Keys | Where-Object { $resolutions[$_] -ne 'remote' })

    # OVERWRITE PROTECTION (first sync or user hasn't been asked yet)

    if (Test-Path $claudeDir) {
        if ($null -eq $lastSync) {
            # First sync: .claude exists but we have no baseline - be extra careful
            Write-Host ""
            Write-Warn "WARNING: $claudeDir already exists and no previous sync baseline was found."
            if (-not (Confirm-Prompt "Overwrite files in $claudeDir with repo contents?")) {
                Write-Note "Aborted."
                exit 0
            }
        }
    } else {
        New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    }

    # MERGE REPO TO REMOTE HEAD

    try {
        Invoke-Git $repoDir @('merge', '--ff-only', 'FETCH_HEAD') | Out-Null
    } catch {
        # Fast-forward failed (diverged history) - reset hard; the repo is only a
        # mirror, and kept or merged files are pushed from .claude afterwards
        Write-Note "Fast-forward merge not possible; resetting to remote HEAD..."
        Invoke-Git $repoDir @('reset', '--hard', 'FETCH_HEAD') | Out-Null
    }

    # COPY REPO -> .CLAUDE

    $copied  = Copy-RepoToClaude       $syncDir $claudeDir $filter $keep
    $deleted = Remove-StaleClaudeFiles $claudeDir $syncDir $filter $keep

    # Files resolved as local stay untouched; merged ones get the merged copy
    foreach ($rel in $keep) {
        if ($resolutions[$rel] -eq 'local') { continue }
        $dest = Join-Path $claudeDir ($rel.Replace('/', '\'))
        New-Item -ItemType Directory -Force -Path (Split-Path $dest) | Out-Null
        Copy-Item -LiteralPath $resolutions[$rel] -Destination $dest -Force
    }

    Write-Field "Pulled  " "$($copied.Count) file(s) to $claudeDir." Green
    if ($deleted.Count -gt 0) {
        Write-Field "Removed " "$($deleted.Count) stale file(s) from $claudeDir."
    }
    if ($keep.Count -gt 0) {
        Write-Field "Kept    " "$($keep.Count) local change(s), not on the remote yet. Run claude-sync -Push to upload them." Yellow
    }

    # UPDATE CONFIG

    $config.lastSyncCommit = $remoteHead
    $config.lastSyncTime   = (Get-Date -Format 'o')
    Save-SyncConfig $config

    } finally {
        Remove-Item -LiteralPath $mergeTmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    # PLUGINS

    Sync-PluginsAfterPull $claudeDir $syncDir

    Write-Ok "Pull complete."
}

# Copy ~/.claude to the repo, commit, and push.
# -Overwrite pushes without asking when the remote has new commits.
function Invoke-SyncPush {
    param([switch]$Overwrite)

    # LOAD CONFIG

    $config = Load-SyncConfig
    if ($null -eq $config) {
        Write-Error "Not set up yet. Run claude-sync -Init first."
        exit 1
    }

    $claudeDir  = $config.claudeDir
    $repoDir    = $config.repoDir
    $syncDir    = if ($config.repoSubdir) { Join-Path $repoDir $config.repoSubdir.Replace('/', '\') } else { $repoDir }
    $filter     = Get-SyncFilter $config
    $lastSync   = $config.lastSyncCommit

    Assert-GitAvailable

    # CHECK .CLAUDE EXISTS

    if (-not (Test-Path $claudeDir)) {
        Write-Error ".claude directory not found at $claudeDir"
        exit 1
    }

    # CHECK IF REMOTE IS AHEAD

    Write-Note "Fetching remote status..."
    # Offline: stop before committing, so no local-only commit is left behind
    # that a later push would not send. Nothing has been changed at this point.
    try {
        Invoke-Git $repoDir @('fetch', 'origin') | Out-Null
    } catch {
        Write-Warn "Could not reach the remote, so nothing was pushed. Your files are unchanged; run push again when online."
        exit 1
    }
    # An empty remote has no head yet: that is the first push, not an error
    $remoteHead = $null
    try { $remoteHead = Get-RemoteHeadCommit $repoDir } catch { }

    if ($null -ne $remoteHead -and $null -ne $lastSync -and $remoteHead -ne $lastSync) {
        if (-not $Overwrite) {
            Write-Host ""
            Write-Warn "Remote has new commits since your last sync."
            Write-Option 1 "Pull first, then push (default): conflicts are resolved file by file"
            Write-Option 2 "Push anyway: your files replace the remote's, including changes made on other machines" Yellow
            Write-Option 3 "Abort"
            $choice = Read-Host "Choice [1]"
            # No input left: abort, nothing changes
            if ($null -eq $choice) { $choice = '3' }
            switch ($choice.Trim()) {
                { $_ -in '', '1' } {
                    & "$PSScriptRoot\claude-sync.ps1" -Pull
                    # Start over: the sync baseline now matches the remote
                    & "$PSScriptRoot\claude-sync.ps1" -Push
                    exit 0
                }
                '2' { }
                default {
                    Write-Note "Aborted."
                    exit 0
                }
            }
        }
        # Build the commit on top of the remote tip so the push fast-forwards:
        # local .claude wins for synced files and remote history is kept (no
        # force push).
        Invoke-Git $repoDir @('reset', '--hard', 'FETCH_HEAD') | Out-Null
    }

    # STAGE FILES

    Write-Note "Copying $claudeDir to repo..."
    $copied  = Copy-ClaudeToRepo     $claudeDir $syncDir $filter
    $deleted = Remove-StaleRepoFiles $syncDir   $claudeDir $filter

    if ($copied.Count -gt 0 -or $deleted.Count -gt 0) {
        Write-Field "  Staged  " "$($copied.Count) file(s)"
        Write-Field "  Removed " "$($deleted.Count) stale file(s)"
    }
    Write-PluginList $claudeDir $syncDir $config

    # CHECK FOR ACTUAL GIT CHANGES

    $status = Invoke-Git $repoDir @('status', '--porcelain')
    if ($status -eq '') {
        Write-Ok "Nothing to commit - local .claude already matches the repo."
        Save-PluginBaseline $claudeDir $syncDir
        exit 0
    }

    # COMMIT

    Invoke-Git $repoDir @('add', '-A') | Out-Null
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Invoke-Git $repoDir @('commit', '-m', "sync: $timestamp from $env:COMPUTERNAME") | Out-Null
    Write-Ok "Committed."

    # PUSH

    Write-Note "Pushing to remote..."
    $pushed = $false
    try {
        Invoke-Git $repoDir @('push', 'origin') | Out-Null
        $pushed = $true
    } catch {
        # First push to empty repo needs --set-upstream
        $branch = (Invoke-Git $repoDir @('branch', '--show-current')).Trim()
        if ($branch -eq '') { $branch = 'main' }
        try {
            Invoke-Git $repoDir @('push', '--set-upstream', 'origin', $branch) | Out-Null
            $pushed = $true
        } catch {
            Write-Error "Push failed: $_"
            exit 1
        }
    }

    # UPDATE CONFIG

    $config.lastSyncCommit = Get-RepoCurrentCommit $repoDir
    $config.lastSyncTime   = (Get-Date -Format 'o')
    Save-SyncConfig $config
    Save-PluginBaseline $claudeDir $syncDir

    Write-Ok "Push complete."
}
