# Requires -Version 5.1
# _common.ps1 - Shared functions for claude-sync scripts.
# Dot-source this file at the top of each script:
#   . "$PSScriptRoot\_common.ps1"

$ErrorActionPreference = 'Stop'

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
            foreach ($repoRel in ($atCommit -split "`n" | Where-Object { $_ -ne '' })) {
                $claudeRel = ConvertTo-ClaudeRelPath $repoRel $subdirPrefix
                if ($null -eq $claudeRel -or -not (Test-IsSynced $claudeRel $Filter)) { continue }
                $localFull = Join-Path $ClaudeDir ($claudeRel.Replace('/', '\'))
                if (-not (Test-Path $localFull)) {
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

# Prints the remote (-) vs local (+) diff of one repo-relative file. The local
# copy is placed in the repo working tree so .gitattributes normalization applies,
# then the working tree is restored.
function Show-ConflictDiff {
    param(
        [Parameter(Mandatory)][string]$ClaudeDir,
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][string]$SyncDir,
        [Parameter(Mandatory)][string]$RepoRel
    )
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
            & git -C $RepoDir -c core.safecrlf=false add -N -- $RepoRel 2>&1 | Out-Null
        } elseif (Test-Path -LiteralPath $repoFull) {
            Remove-Item -LiteralPath $repoFull -Force
        }
        Write-Host ""
        Write-Host "Diff of ${RepoRel} (- remote, + local):"
        # File content is untrusted: control characters become '?' so escape
        # sequences cannot drive the terminal. The diff goes through a file
        # because PowerShell splits native output on a lone CR, which would let
        # content forge diff lines. Write-Host keeps the output out of the
        # caller's return value and supplies the colour
        $tmp = [IO.Path]::GetTempFileName()
        & git -C $RepoDir -c core.safecrlf=false --no-pager diff --no-color "--output=$tmp" FETCH_HEAD -- $RepoRel 2>&1 | Out-Host
        $text = [IO.File]::ReadAllText($tmp, [Text.UTF8Encoding]::new($false)) -replace '\r\n', "`n"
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
    } finally {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        & git -C $RepoDir reset -q -- $RepoRel 2>&1 | Out-Null
        & git -C $RepoDir checkout -- $RepoRel 2>&1 | Out-Null
        & git -C $RepoDir clean -fq -- $RepoRel 2>&1 | Out-Null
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
    Write-Host "CONFLICT: $($ConflictFiles.Count) file(s) changed both locally and remotely."
    for ($i = 0; $i -lt $ConflictFiles.Count; $i++) {
        $repoRel   = $ConflictFiles[$i]
        $claudeRel = ConvertTo-ClaudeRelPath $repoRel $prefix
        Write-Host ""
        Write-Host "[$($i + 1)/$($ConflictFiles.Count)] $repoRel"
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
                Write-Host "[$($i + 1)/$($ConflictFiles.Count)] $repoRel"
                continue
            }
            if ($response -match '^[Mm]') {
                $merge = Merge-ConflictFile $ClaudeDir $RepoDir $SyncDir $repoRel $BaseCommit $TmpDir
                if ($merge.Path) {
                    Write-Host "Merged cleanly."
                    $result[$claudeRel] = $merge.Path
                    break
                }
                Write-Host "Cannot merge automatically ($($merge.Reason)). Choose L or R."
                continue
            }
            Write-Host "Please enter M, L, R or D."
        }
    }
    return $result
}

# SCRIPT UPDATE CHECK

# Tells the user when the scripts' own git checkout is behind its upstream.
# Notify only, never auto-update. Silent when git is missing, the scripts are
# not a git checkout, there is no upstream, or the fetch fails or takes over
# 5 seconds (offline, dropped packets), so it can never block a sync.
function Show-ScriptUpdateNotice {
    param([Parameter(Mandatory)][string]$ScriptDir)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return }
    $names = 'GIT_TERMINAL_PROMPT', 'GCM_INTERACTIVE', 'GIT_SSH_COMMAND'
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        # Only check a checkout that actually tracks these scripts
        & git -C $ScriptDir ls-files --error-unmatch _common.ps1 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { return }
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
            return
        }
        if ($p.ExitCode -ne 0) { return }
        $counts = (& git -C $ScriptDir rev-list --left-right --count 'HEAD...@{upstream}' 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $counts -notmatch '^(\d+)\s+(\d+)$') { return }
        $ahead  = [int]$Matches[1]
        $behind = [int]$Matches[2]
        if ($behind -eq 0) { return }
        if ($ahead -gt 0) {
            Write-Host "Script updates available: $behind new commit(s) upstream, but your checkout also has $ahead local commit(s)."
            Write-Host "  Merge or rebase in `"$ScriptDir`" to update."
        } else {
            Write-Host "Script updates available: $behind new commit(s) upstream. To update, run:"
            Write-Host "  git -C `"$ScriptDir`" pull --ff-only"
        }
        Write-Host ""
    } catch {
        return
    } finally {
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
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

function Get-SortedIds {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tables)
    $set = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($t in $Tables) { foreach ($k in $t.Keys) { [void]$set.Add($k) } }
    return , @($set)
}

# This machine's user-scope plugins as id -> $true (enabled) / $false (disabled).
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

# Keeps only well-formed entries of a parsed plugins.json.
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

# Reads the shared list and this machine's plugins. Warns and returns $null
# when either is not valid JSON, so callers skip the plugin step instead of
# aborting the sync or writing a broken list.
function Get-PluginState {
    param([Parameter(Mandatory)][string]$ClaudeDir, [Parameter(Mandatory)][string]$SyncDir)
    try {
        return @{ Remote = (Read-RepoPluginList $SyncDir); Local = (Get-LocalPlugins $ClaudeDir) }
    } catch {
        Write-Warning "Plugin sync skipped, $(Join-Path $SyncDir $script:PluginsFile) or this machine's plugin files could not be read: $_"
        return $null
    }
}

# One entry per plugin whose state here differs from the remote list. Kind is
# 'push' when only this machine changed it since the baseline (the next push
# sends it), 'ask' otherwise. Ignored ids are skipped, and so are plugins that
# are off on both sides (disabled on one, not installed on the other).
# Without a baseline (first plugin sync on this machine) every difference is 'ask'.
function Get-PluginDifferences {
    param(
        [Parameter(Mandatory)][hashtable]$Remote,
        [Parameter(Mandatory)][hashtable]$LocalPlugins,
        [Parameter(Mandatory)][PSCustomObject]$Config
    )
    $ignore  = Get-PluginIgnore $Config
    $hasBase = $Config.PSObject.Properties.Name -contains 'pluginBaseline'
    $base    = Get-EffectiveBaseline $Config $LocalPlugins $Remote
    $diffs = [System.Collections.Generic.List[object]]::new()
    foreach ($id in (Get-SortedIds @($Remote.Plugins, $LocalPlugins))) {
        if ($id -cnotmatch $script:PluginIdRe -or $ignore -ccontains $id) { continue }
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
# since the baseline applied, plus the marketplaces those plugins need.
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
    foreach ($id in (Get-SortedIds @($LocalPlugins, $base))) {
        if ($id -cnotmatch $script:PluginIdRe -or $ignore -ccontains $id) { continue }
        if (Test-PluginStateEqual $LocalPlugins[$id] $base[$id]) { continue }
        if ($null -eq $LocalPlugins[$id]) { $plugins.Remove($id) } else { $plugins[$id] = $LocalPlugins[$id] }
    }
    $markets = New-OrdinalTable
    foreach ($src in @($LocalMarketplaces, $Remote.Marketplaces)) {
        foreach ($m in $src.Keys) {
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
    Write-Host "  Plugins  : shared plugin list updated"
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
        $null | & claude plugin @Arguments 2>&1 | ForEach-Object { "$_" } | Out-Host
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
    $diffs  = Get-PluginDifferences $remote $state.Local $config
    $pending = @($diffs | Where-Object { $_.Kind -eq 'push' })
    $ask     = @($diffs | Where-Object { $_.Kind -eq 'ask' })

    if ($pending.Count -gt 0) {
        Write-Host "Plugin changes on this machine, sent on next push:"
        foreach ($d in $pending) {
            Write-Host "  $($d.Id): $(Get-PluginStateLabel $d.Local) here, $(Get-PluginStateLabel $d.Remote) in shared list"
        }
    }
    if ($ask.Count -eq 0) {
        Save-PluginBaseline $ClaudeDir $SyncDir
        return
    }

    Write-Host ""
    Write-Host "Plugins differ between this machine and the shared list:"
    foreach ($d in $ask) {
        Write-Host "  $($d.Id): shared $(Get-PluginStateLabel $d.Remote), here $(Get-PluginStateLabel $d.Local)"
    }
    $askIds = [string[]]@($ask | ForEach-Object { $_.Id })
    # -NonInteractive (e.g. a scheduled task) keeps a console but Read-Host fails
    $nonInteractive = @([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^(--?|/|[\u2013\u2014\u2015])noni' }).Count -gt 0
    if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive -or $nonInteractive) {
        Write-Host "No console input, so no plugin changes were made. Run the pull in a terminal to choose."
        Save-PullPluginState $ClaudeDir $remote $askIds @() @()
        return
    }
    if (-not (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Host "claude CLI not found on PATH, so no plugin changes were made."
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
            Write-Host "$($d.Id) (shared: $(Get-PluginStateLabel $d.Remote), here: $(Get-PluginStateLabel $d.Local))"
            while ($true) {
                $answer = (Read-Host "  $choices")
                $answer = if ($answer.Length -gt 0) { $answer.Substring(0, 1).ToUpperInvariant() } else { '' }
                if ($answer -ne '' -and $choices.Contains("[$answer]")) { break }
                Write-Host "  Please enter one of the bracketed letters."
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
                if (-not $ok) { Write-Host "  Install of $id failed or was skipped." }
            }
            'E' { if (-not (Invoke-ClaudePlugin @('enable', '--scope', 'user', $id))) { Write-Host "  Enable of $id failed." } }
            'D' { if (-not (Invoke-ClaudePlugin @('disable', '--scope', 'user', $id))) { Write-Host "  Disable of $id failed." } }
            'U' { if (-not (Invoke-ClaudePlugin @('uninstall', '--scope', 'user', '--keep-data', $id))) { Write-Host "  Uninstall of $id failed." } }
            'P' { $push.Add($id) }
            'N' { $never.Add($id) }
        }
        if ($answer -ne 'P' -and $answer -ne 'N') { $hold.Add($id) }
    }

    Save-PullPluginState $ClaudeDir $remote $hold.ToArray() $never.ToArray() $push.ToArray()
    if ($push.Count -gt 0) {
        Write-Host "Run claude-sync-push.ps1 to send kept plugins back to the shared list."
    }
    Write-Host "Plugin changes take effect in new Claude Code sessions."
}
