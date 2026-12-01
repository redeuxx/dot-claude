# Requires -Version 5.1
# claude-sync.ps1 - The default command: show what differs between local ~/.claude
# and the remote repo, then offer to pull or push.
# Changes nothing itself until you pick an action (or delete skills with -Skills).
#
# USAGE:
#   .\claude-sync.ps1 [-Verbose] [-Skills]
#
# OPTIONS:
#   -Verbose  List each changed file instead of just the count.
#   -Skills   List the synced skills and offer to delete some (from this
#             machine and the repo); only when fully in sync with the remote.
#
# NOTE: You may need to allow script execution first:
#   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    [switch]$Verbose,
    [switch]$Skills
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
    Write-Host "Not initialized. Run claude-sync-init.ps1 first."
    exit 0
}

$claudeDir  = $config.claudeDir
$repoDir    = $config.repoDir
$syncDir    = if ($config.repoSubdir) { Join-Path $repoDir $config.repoSubdir.Replace('/', '\') } else { $repoDir }
$filter     = Get-SyncFilter $config
$lastSync   = $config.lastSyncCommit
$lastTime   = $config.lastSyncTime

Assert-GitAvailable

# FETCH REMOTE (best-effort - offline is fine, done before header so we can show machine name)

$fetchOk = $false
try {
    Invoke-Git $repoDir @('fetch', 'origin', '--quiet') | Out-Null
    $fetchOk = $true
} catch {}

# SUMMARY HEADER

$pushedBy = $null
if ($fetchOk) {
    try {
        $remoteMsg = Invoke-Git $repoDir @('log', '-1', '--format=%s', 'FETCH_HEAD')
        if ($remoteMsg -match '\bfrom\s+(\S+)') {
            $pushedBy = $Matches[1]
        }
    } catch {}
}

Write-Host ""
Write-Host "Repo       : $($config.repoUrl)"
if ($config.repoSubdir) {
    Write-Host "Subdir     : $($config.repoSubdir)"
}
if ($null -ne $lastTime -and $lastTime -ne '') {
    Write-Host "Last sync  : $lastTime"
} else {
    Write-Host "Last sync  : never"
}
if ($null -ne $lastSync -and $lastSync -ne '') {
    Write-Host "Commit     : $lastSync"
} else {
    Write-Host "Commit     : none"
}
if ($null -ne $pushedBy) {
    Write-Host "Pushed by  : $pushedBy"
}
Write-Host ""

if (-not $fetchOk) {
    Write-Host "[WARNING] Could not reach remote. Showing local status only."
    Write-Host ""
}

# REMOTE STATUS

$remoteChanged = @()
if ($fetchOk) {
    if ($null -eq $lastSync -or $lastSync -eq '') {
        Write-Host "Remote : no baseline sync yet - cannot compare"
    } else {
        try {
            $remoteChanged = @(Get-RemoteChangedFiles $repoDir $syncDir $lastSync $filter)
            if ($remoteChanged.Count -eq 0) {
                Write-Host "Remote : nothing to pull"
            } else {
                Write-Host "Remote : $($remoteChanged.Count) file(s) changed -> run .\claude-sync-pull.ps1"
                if ($Verbose) {
                    foreach ($f in $remoteChanged) { Write-Host "  [remote] $f" }
                }
            }
        } catch {
            Write-Host "Remote : could not determine (error: $_)"
        }
    }
}

# LOCAL STATUS

$localChanged = @()
$localKnown = $false
if ($null -eq $lastSync -or $lastSync -eq '') {
    Write-Host "Local  : no baseline sync yet - cannot compare"
} elseif (-not (Test-Path $claudeDir)) {
    Write-Host "Local  : .claude directory not found at $claudeDir"
} else {
    try {
        $localChanged = @(Get-LocalChangedFiles $claudeDir $repoDir $syncDir $lastSync $filter)
        $localKnown = $true
        if ($localChanged.Count -eq 0) {
            Write-Host "Local  : nothing to push"
        } else {
            Write-Host "Local  : $($localChanged.Count) file(s) changed -> run .\claude-sync-push.ps1"
            if ($Verbose) {
                foreach ($f in $localChanged) { Write-Host "  [local] $f" }
            }
        }
    } catch {
        Write-Host "Local  : could not determine (error: $_)"
    }
}

# PLUGIN STATUS

$pluginRef = if ($fetchOk) { 'FETCH_HEAD' } else { 'HEAD' }
$remotePluginsText = $null
try {
    $remotePluginsText = Invoke-Git $repoDir @('show', "${pluginRef}:$(Get-SubdirPrefix $repoDir $syncDir)$script:PluginsFile")
} catch {}
if ($null -ne $remotePluginsText) {
    try {
        # Anything but a JSON object reads as an empty list, as in Read-JsonFile
        $parsed = if ($remotePluginsText.Trim().StartsWith('{')) { $remotePluginsText | ConvertFrom-Json } else { $null }
        $remotePlugins = ConvertTo-PluginList $parsed
        $pluginDiffs = Get-PluginDifferences $remotePlugins (Get-LocalPlugins $claudeDir) $config
        $pluginAsk  = @($pluginDiffs | Where-Object { $_.Kind -eq 'ask' })
        $pluginPush = @($pluginDiffs | Where-Object { $_.Kind -eq 'push' })
        if ($pluginDiffs.Count -eq 0) {
            Write-Host "Plugins: match the shared list"
        } else {
            if ($pluginAsk.Count -gt 0) { Write-Host "Plugins: $($pluginAsk.Count) difference(s) to review -> run .\claude-sync-pull.ps1" }
            if ($pluginPush.Count -gt 0) { Write-Host "Plugins: $($pluginPush.Count) local change(s) -> run .\claude-sync-push.ps1" }
            if ($Verbose) {
                foreach ($d in $pluginDiffs) {
                    Write-Host "  [plugin] $($d.Id): shared $(Get-PluginStateLabel $d.Remote), here $(Get-PluginStateLabel $d.Local)"
                }
            }
        }
    } catch {
        Write-Host "Plugins: could not determine (error: $_)"
    }
} else {
    Write-Host "Plugins: no shared plugin list yet -> run .\claude-sync-push.ps1 to create one"
}

# CONFLICT SUMMARY

$hasConflicts = $false
if ($localChanged.Count -gt 0 -and $remoteChanged.Count -gt 0) {
    $conflicts = $localChanged | Where-Object { $remoteChanged -contains $_ }
    if ($conflicts.Count -gt 0) {
        $hasConflicts = $true
        Write-Host ""
        Write-Host "CONFLICTS: $($conflicts.Count) file(s) changed in both local and remote."
    }
}

if (-not $Verbose) {
    Write-Host "Tip: run with -Verbose to list changed files."
}
Write-Host ""

# SKILLS

if ($Skills) {
    $skillsDir = Join-Path $claudeDir 'skills'
    $dirs = @(Get-ChildItem -LiteralPath $skillsDir -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)
    # A folder counts as synced when the sync filter takes files inside it
    $synced    = @($dirs | Where-Object { Test-IsSynced "skills/$($_.Name)/SKILL.md" $filter })
    $notSynced = @($dirs | Where-Object { -not (Test-IsSynced "skills/$($_.Name)/SKILL.md" $filter) })
    Write-Host "Synced skills:"
    if ($synced.Count -eq 0) { Write-Host "  (none)" }
    for ($i = 0; $i -lt $synced.Count; $i++) { Write-Host "  [$($i + 1)] $($synced[$i].Name)" }
    if ($notSynced.Count -gt 0) {
        Write-Host "Not synced: $(($notSynced | ForEach-Object { $_.Name }) -join ', ')"
    }
    Write-Host ""

    # Deleting is offered only when this machine, the repo and the remote all
    # match the last sync, so the push carries the deletion and nothing else.
    # The remote check compares heads directly, since a failed diff reads as
    # "no changes"
    $remoteHead = $null
    if ($fetchOk) { try { $remoteHead = Get-RemoteHeadCommit $repoDir } catch { } }
    $inSync = $fetchOk -and $localKnown -and $null -ne $remoteHead -and $remoteHead -eq $lastSync -and
              $localChanged.Count -eq 0 -and $remoteChanged.Count -eq 0
    if (-not $inSync) {
        Write-Host "Deleting skills needs this machine fully in sync with the remote (no local or remote changes)."
        Write-Host "Run .\claude-sync.ps1 to pull or push first, then try again."
        exit 0
    }
    if ($synced.Count -eq 0) { exit 0 }

    while ($true) {
        $answer = "$(Read-Host "Delete which skill(s)? Number(s) like 2 or 1,3; Enter to quit")".Trim()
        if ($answer -eq '') { Write-Host "No action taken."; exit 0 }
        $picks = @($answer -split '[,\s]+' | Where-Object { $_ -ne '' })
        $bad = @($picks | Where-Object { $_ -notmatch '^\d{1,4}$' -or [int]$_ -lt 1 -or [int]$_ -gt $synced.Count })
        if ($bad.Count -eq 0) { break }
        Write-Host "Please enter numbers from 1 to $($synced.Count)."
    }
    $chosen = @($picks | ForEach-Object { [int]$_ } | Sort-Object -Unique | ForEach-Object { $synced[$_ - 1] })
    Write-Host ""
    Write-Host "This deletes from this machine and the repo:"
    foreach ($d in $chosen) { Write-Host "  $($d.Name)" }
    Write-Host "Other machines remove them on their next pull. The repo history keeps a copy."
    if (-not (Confirm-Prompt "Delete and push?")) { Write-Host "No action taken."; exit 0 }

    foreach ($d in $chosen) {
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            # A linked folder: remove the link only, never what it points to
            [IO.Directory]::Delete($d.FullName)
        } else {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
        }
        Write-Host "Deleted  : $($d.Name)"
    }
    try { & "$PSScriptRoot\claude-sync-push.ps1" } catch { Write-Host "Push failed: $_" }
    if ((Load-SyncConfig).lastSyncCommit -eq $lastSync) {
        Write-Host "The push did not complete; the deletion stays here and goes up with your next push."
    }
    exit 0
}

# ACTION PROMPTS

if ($hasConflicts) {
    # Shown again after a diff, which can scroll the menu out of view
    while ($true) {
        Write-Host "Both local and remote changed:"
        foreach ($f in $conflicts) { Write-Host "  $f" }
        Write-Host ""
        Write-Host "  [1] Pull (merge, local or remote for each conflicting file), then push"
        Write-Host "  [2] Pull only (your local changes are kept for a later push)"
        Write-Host "  [3] Push only (overwrites remote with your local changes)"
        Write-Host "  [4] Do nothing (default)"
        Write-Host "  [D] Diff the conflicting files (- remote, + local)"
        # "$()" turns $null (no input left) into '', which means do nothing
        $choice = "$(Read-Host "Choice [4]")"
        if ($choice.Trim() -match '^[Dd]$') {
            foreach ($f in $conflicts) { Show-ConflictDiff $claudeDir $repoDir $syncDir $f }
            Write-Host ""
            continue
        }
        switch ($choice.Trim()) {
            '1' {
                & "$PSScriptRoot\claude-sync-pull.ps1"
                & "$PSScriptRoot\claude-sync-push.ps1"
            }
            '2' { & "$PSScriptRoot\claude-sync-pull.ps1" }
            '3' { & "$PSScriptRoot\claude-sync-push.ps1" -Overwrite }
            default { Write-Host "No action taken." }
        }
        break
    }
} elseif ($remoteChanged.Count -gt 0 -and $localChanged.Count -gt 0) {
    # Non-conflicting changes on both sides - pull first is the safe order
    Write-Host "Remote and local both have changes (no file conflicts)."
    Write-Host "  [1] Pull from remote first, then push local changes"
    Write-Host "  [2] Pull only (your local changes are kept for a later push)"
    Write-Host "  [3] Push only (overwrites the remote's changes made on other machines)"
    Write-Host "  [4] Do nothing (default)"
    $choice = "$(Read-Host "Choice [4]")"
    switch ($choice.Trim()) {
        '1' {
            & "$PSScriptRoot\claude-sync-pull.ps1"
            & "$PSScriptRoot\claude-sync-push.ps1"
        }
        '2' { & "$PSScriptRoot\claude-sync-pull.ps1" }
        '3' { & "$PSScriptRoot\claude-sync-push.ps1" -Overwrite }
        default { Write-Host "No action taken." }
    }
} elseif ($remoteChanged.Count -gt 0) {
    $answer = "$(Read-Host "Pull $($remoteChanged.Count) remote change(s) now? [y/N]")"
    if ($answer.Trim() -match '^[Yy]') {
        & "$PSScriptRoot\claude-sync-pull.ps1"
    }
} elseif ($localChanged.Count -gt 0) {
    $answer = "$(Read-Host "Push $($localChanged.Count) local change(s) now? [y/N]")"
    if ($answer.Trim() -match '^[Yy]') {
        & "$PSScriptRoot\claude-sync-push.ps1"
    }
}
