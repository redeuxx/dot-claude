# Requires -Version 5.1
# claude-sync-pull.ps1 - Fetch remote repo and sync contents into local ~/.claude.
#
# USAGE:
#   .\claude-sync-pull.ps1 [-Force]
#
# OPTIONS:
#   -Force    Re-copy all files even if the remote commit matches the last sync.
#
# NOTE: You may need to allow script execution first:
#   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
# Written for PowerShell's default rules (a missing config property reads as
# $null, a single item has .Count 1); a strict mode set in the calling session
# would turn those into errors. Applies to this script's scope only.
Set-StrictMode -Off
. "$PSScriptRoot\_common.ps1"
Show-ScriptUpdateNotice $PSScriptRoot

# LOAD CONFIG

$config = Load-SyncConfig
if ($null -eq $config) {
    Write-Error "Not initialized. Run claude-sync-init.ps1 first."
    exit 1
}

$claudeDir  = $config.claudeDir
$repoDir    = $config.repoDir
$syncDir    = if ($config.repoSubdir) { Join-Path $repoDir $config.repoSubdir.Replace('/', '\') } else { $repoDir }
$filter     = Get-SyncFilter $config
$lastSync   = $config.lastSyncCommit

Assert-GitAvailable

# FETCH

Write-Host "Fetching from remote..."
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
    Write-Host "Already up to date."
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
    Write-Host "Checking for conflicts..."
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
        Write-Host "WARNING: $claudeDir already exists and no previous sync baseline was found."
        if (-not (Confirm-Prompt "Overwrite files in $claudeDir with repo contents?")) {
            Write-Host "Aborted."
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
    Write-Host "Fast-forward merge not possible; resetting to remote HEAD..."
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

Write-Host "Pulled   : $($copied.Count) file(s) to $claudeDir."
if ($deleted.Count -gt 0) {
    Write-Host "Removed  : $($deleted.Count) stale file(s) from $claudeDir."
}
if ($keep.Count -gt 0) {
    Write-Host "Kept     : $($keep.Count) local change(s), not on the remote yet. Run claude-sync-push.ps1 to upload them."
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

Write-Host "Pull complete."
