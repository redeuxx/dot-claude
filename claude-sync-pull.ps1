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

    # Local-only changes are overwritten by pull, so confirm those first
    $localOnly = @($conflictInfo.LocalChanged | Where-Object { $conflictInfo.ConflictFiles -notcontains $_ })
    if ($localOnly.Count -gt 0) {
        Write-Host ""
        Write-Host "You have local changes that have not been pushed:"
        foreach ($f in $localOnly) {
            Write-Host "  $f"
        }
        Write-Host ""
        if (-not (Confirm-Prompt "Pull anyway? (local changes will be overwritten)")) {
            Write-Host "Aborted. Run claude-sync-push.ps1 to upload your local changes first."
            exit 0
        }
    }

    if ($conflictInfo.HasConflict) {
        $resolutions = Resolve-ConflictFiles @($conflictInfo.ConflictFiles) $claudeDir $repoDir $syncDir $lastSync $mergeTmp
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
    Write-Host "Kept     : $($keep.Count) conflicting file(s) as local or merged."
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

# Kept and merged files now differ from the remote; until pushed, other
# machines do not get them
if ($keep.Count -gt 0) {
    Write-Host ""
    if (Confirm-Prompt "Push the $($keep.Count) kept or merged file(s) now?" $true) {
        & "$PSScriptRoot\claude-sync-push.ps1"
    } else {
        Write-Host "Run claude-sync-push.ps1 later to upload them."
    }
}
