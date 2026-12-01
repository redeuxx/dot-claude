# Requires -Version 5.1
# claude-sync-push.ps1 - Copy local ~/.claude to repo, commit, and push to GitHub.
#
# USAGE:
#   .\claude-sync-push.ps1 [-Overwrite]
#
# OPTIONS:
#   -Overwrite  When the remote has new commits, push without asking: your
#               files replace the remote's, including other machines' changes.
#
# NOTE: You may need to allow script execution first:
#   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    [switch]$Overwrite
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

# CHECK .CLAUDE EXISTS

if (-not (Test-Path $claudeDir)) {
    Write-Error ".claude directory not found at $claudeDir"
    exit 1
}

# CHECK IF REMOTE IS AHEAD

Write-Host "Fetching remote status..."
# Offline: stop before committing, so no local-only commit is left behind
# that a later push would not send. Nothing has been changed at this point.
try {
    Invoke-Git $repoDir @('fetch', 'origin') | Out-Null
} catch {
    Write-Host "Could not reach the remote, so nothing was pushed. Your files are unchanged; run push again when online."
    exit 1
}
# An empty remote has no head yet: that is the first push, not an error
$remoteHead = $null
try { $remoteHead = Get-RemoteHeadCommit $repoDir } catch { }

if ($null -ne $remoteHead -and $null -ne $lastSync -and $remoteHead -ne $lastSync) {
    if (-not $Overwrite) {
        Write-Host ""
        Write-Host "Remote has new commits since your last sync."
        Write-Host "  [1] Pull first, then push (default): conflicts are resolved file by file"
        Write-Host "  [2] Push anyway: your files replace the remote's, including changes made on other machines"
        Write-Host "  [3] Abort"
        $choice = Read-Host "Choice [1]"
        # No input left: abort, nothing changes
        if ($null -eq $choice) { $choice = '3' }
        switch ($choice.Trim()) {
            { $_ -in '', '1' } {
                & "$PSScriptRoot\claude-sync-pull.ps1"
                # Start over: the sync baseline now matches the remote
                & $PSCommandPath
                exit 0
            }
            '2' { }
            default {
                Write-Host "Aborted."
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

Write-Host "Copying $claudeDir to repo..."
$copied  = Copy-ClaudeToRepo     $claudeDir $syncDir $filter
$deleted = Remove-StaleRepoFiles $syncDir   $claudeDir $filter

if ($copied.Count -gt 0 -or $deleted.Count -gt 0) {
    Write-Host "  Staged   : $($copied.Count) file(s)"
    Write-Host "  Removed  : $($deleted.Count) stale file(s)"
}
Write-PluginList $claudeDir $syncDir $config

# CHECK FOR ACTUAL GIT CHANGES

$status = Invoke-Git $repoDir @('status', '--porcelain')
if ($status -eq '') {
    Write-Host "Nothing to commit - local .claude already matches the repo."
    Save-PluginBaseline $claudeDir $syncDir
    exit 0
}

# COMMIT

Invoke-Git $repoDir @('add', '-A') | Out-Null
$timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
Invoke-Git $repoDir @('commit', '-m', "sync: $timestamp from $env:COMPUTERNAME") | Out-Null
Write-Host "Committed."

# PUSH

Write-Host "Pushing to remote..."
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

Write-Host "Push complete."
