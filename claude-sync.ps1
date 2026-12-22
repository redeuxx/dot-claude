# Requires -Version 5.1
# claude-sync.ps1 - Syncs ~/.claude with a git repo. Without a switch it shows
# what differs between this machine and the remote, then a menu of what can be
# done now. Changes nothing until you pick an action.
#
# USAGE:
#   .\claude-sync.ps1 [-Verbose] [-Skills | -Plugins]
#   .\claude-sync.ps1 -Pull [-Force]
#   .\claude-sync.ps1 -Push [-Overwrite]
#   .\claude-sync.ps1 -Init
#
# OPTIONS:
#   -Verbose    List each changed file instead of just the count.
#   -Skills     List the synced skills and offer to delete some (from this
#               machine and the repo); only when fully in sync with the remote.
#   -Plugins    List this machine's plugins and offer to uninstall, disable or
#               enable some, then push the shared list; only when fully in
#               sync with the remote, plugins included.
#   -Pull       Pull only, no menu (e.g. for a scheduled task).
#   -Force      With -Pull: re-copy all files even if the remote matches the
#               last sync.
#   -Push       Push only, no menu.
#   -Overwrite  With -Push: when the remote has new commits, push without
#               asking; your files replace the remote's.
#   -Init       Set this machine up again (repo URL, clone, config), then show
#               the menu. A machine that is not set up is offered this anyway.
#
# NOTE: You may need to allow script execution first:
#   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    [switch]$Verbose,
    [switch]$Skills,
    [switch]$Plugins,
    [switch]$Pull,
    [switch]$Force,
    [switch]$Push,
    [switch]$Overwrite,
    [switch]$Init
)

$ErrorActionPreference = 'Stop'
# Written for PowerShell's default rules (a missing config property reads as
# $null, a single item has .Count 1); a strict mode set in the calling session
# would turn those into errors. Applies to this script's scope only.
Set-StrictMode -Off
. "$PSScriptRoot\_common.ps1"
# Once per run: the menu starts pull and push as child runs of this script,
# which see this variable through PowerShell's scope chain
if (-not $ClaudeSyncNoticeShown) {
    $ClaudeSyncNoticeShown = $true
    if (Update-SyncScripts $PSScriptRoot) {
        # Run the new version with the same switches
        & "$PSScriptRoot\claude-sync.ps1" @PSBoundParameters
        exit $LASTEXITCODE
    }
}

# SINGLE ACTIONS

if ($Pull) { Invoke-SyncPull -Force:$Force; exit 0 }
if ($Push) { Invoke-SyncPush -Overwrite:$Overwrite; exit 0 }
# A cancelled setup leaves no config: nothing to show, so stop here
if ($Init) { Invoke-SyncInit; if ($null -eq (Load-SyncConfig)) { exit 1 } }

# LOAD CONFIG

$config = Load-SyncConfig
if ($null -eq $config) {
    Write-Warn "Not set up on this machine yet."
    if (-not (Confirm-Prompt "Run setup now?")) { exit 0 }
    Invoke-SyncInit
    $config = Load-SyncConfig
    if ($null -eq $config) { exit 1 }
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
        # Host name characters only: the subject comes from the remote and is printed
        if ($remoteMsg -match '\bfrom\s+([A-Za-z0-9._-]+)$') {
            $pushedBy = $Matches[1]
        }
    } catch {}
}

Write-Host ""
Write-Heading "claude-sync"
Write-Field "Repo      " "$($config.repoUrl)"
if ($config.repoSubdir) {
    Write-Field "Subdir    " "$($config.repoSubdir)"
}
if ($null -ne $lastTime -and $lastTime -ne '') {
    Write-Field "Last sync " "$lastTime"
} else {
    Write-Field "Last sync " "never" Yellow
}
if ($null -ne $lastSync -and $lastSync -ne '') {
    Write-Field "Commit    " "$lastSync"
} else {
    Write-Field "Commit    " "none"
}
if ($null -ne $pushedBy) {
    Write-Field "Pushed by " "$pushedBy"
}
Write-Host ""

if (-not $fetchOk) {
    Write-Warn "Could not reach the remote. Showing local status only."
    Write-Host ""
}

# REMOTE STATUS

$remoteChanged = @()
if ($fetchOk) {
    if ($null -eq $lastSync -or $lastSync -eq '') {
        Write-Field "Remote " "no baseline sync yet, cannot compare" Yellow
    } else {
        try {
            $remoteChanged = @(Get-RemoteChangedFiles $repoDir $syncDir $lastSync $filter)
            if ($remoteChanged.Count -eq 0) {
                Write-Field "Remote " "nothing to pull" Green
            } else {
                Write-Field "Remote " "$($remoteChanged.Count) file(s) changed ($(Format-ChangeSummary $remoteChanged (Get-SubdirPrefix $repoDir $syncDir)))" Yellow
                if ($Verbose) {
                    foreach ($f in $remoteChanged) { Write-Ui "  [remote]" DarkGray -NoNewline; Write-Host " $f" }
                }
            }
        } catch {
            Write-Field "Remote " "could not determine (error: $_)" Red
        }
    }
}

# LOCAL STATUS

$localChanged = @()
$localKnown = $false
if ($null -eq $lastSync -or $lastSync -eq '') {
    Write-Field "Local  " "no baseline sync yet, cannot compare" Yellow
} elseif (-not (Test-Path $claudeDir)) {
    Write-Field "Local  " ".claude directory not found at $claudeDir" Red
} else {
    try {
        $localChanged = @(Get-LocalChangedFiles $claudeDir $repoDir $syncDir $lastSync $filter)
        $localKnown = $true
        if ($localChanged.Count -eq 0) {
            Write-Field "Local  " "nothing to push" Green
        } else {
            Write-Field "Local  " "$($localChanged.Count) file(s) changed ($(Format-ChangeSummary $localChanged (Get-SubdirPrefix $repoDir $syncDir)))" Yellow
            if ($Verbose) {
                foreach ($f in $localChanged) { Write-Ui "  [local]" DarkGray -NoNewline; Write-Host " $f" }
            }
        }
    } catch {
        Write-Field "Local  " "could not determine (error: $_)" Red
    }
}

# PLUGIN STATUS

$pluginAsk  = @()
$pluginPush = @()
$pluginKnown = $false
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
        $localPlugins = Get-LocalPlugins $claudeDir
        $localOnly = Get-LocalOnlyMarketplaces (Get-LocalMarketplaces $claudeDir)
        $pluginDiffs = Get-PluginDifferences $remotePlugins $localPlugins $config $localOnly
        $pluginAsk  = @($pluginDiffs | Where-Object { $_.Kind -eq 'ask' })
        $pluginPush = @($pluginDiffs | Where-Object { $_.Kind -eq 'push' })
        $pluginKnown = $true
        if ($pluginDiffs.Count -eq 0) {
            Write-Field "Plugins" "match the shared list" Green
        } else {
            if ($pluginAsk.Count -gt 0) { Write-Field "Plugins" "$($pluginAsk.Count) difference(s) to review (pull asks about them)" Yellow }
            if ($pluginPush.Count -gt 0) { Write-Field "Plugins" "$($pluginPush.Count) local change(s) to push" Yellow }
            if ($Verbose) {
                foreach ($d in $pluginDiffs) {
                    Write-Ui "  [plugin]" DarkGray -NoNewline; Write-Host " $($d.Id): shared $(Get-PluginStateLabel $d.Remote), here $(Get-PluginStateLabel $d.Local)"
                }
            }
        }
    } catch {
        Write-Field "Plugins" "could not determine (error: $_)" Red
    }
} else {
    Write-Field "Plugins" "no shared plugin list yet (the next push creates it)" Yellow
}

# CONFLICT SUMMARY

$hasConflicts = $false
if ($localChanged.Count -gt 0 -and $remoteChanged.Count -gt 0) {
    $conflicts = $localChanged | Where-Object { $remoteChanged -contains $_ }
    if ($conflicts.Count -gt 0) {
        $hasConflicts = $true
        Write-Host ""
        Write-Ui "CONFLICTS: $($conflicts.Count) file(s) changed in both local and remote." Red
    }
}

Write-Host ""

# SKILLS AND PLUGINS MENUS

# True when this machine, the repo and the remote all match the last sync, so
# a push after a change carries that change and nothing else. The remote check
# compares heads directly, since a failed diff reads as "no changes".
function Test-FullySynced {
    $remoteHead = $null
    if ($fetchOk) { try { $remoteHead = Get-RemoteHeadCommit $repoDir } catch { } }
    return ($fetchOk -and $localKnown -and $null -ne $remoteHead -and $remoteHead -eq $lastSync -and
            $localChanged.Count -eq 0 -and $remoteChanged.Count -eq 0)
}

# Asks for list numbers like "2" or "1,3" (1..$Max). Returns them sorted and
# unique, or nothing when the answer is empty (quit).
function Read-NumberList {
    param([Parameter(Mandatory)][string]$Prompt, [Parameter(Mandatory)][int]$Max)
    while ($true) {
        $answer = "$(Read-Host "$Prompt Number(s) like 2 or 1,3; Enter to go back")".Trim()
        if ($answer -eq '') { return }
        $picks = @($answer -split '[,\s]+' | Where-Object { $_ -ne '' })
        $bad = @($picks | Where-Object { $_ -notmatch '^\d{1,4}$' -or [int]$_ -lt 1 -or [int]$_ -gt $Max })
        if ($bad.Count -eq 0) { return @($picks | ForEach-Object { [int]$_ } | Sort-Object -Unique) }
        Write-Warn "Please enter numbers from 1 to $Max."
    }
}

# Pushes a change just made here; says so when the push did not complete.
function Invoke-PushAfterChange {
    param([Parameter(Mandatory)][string]$What)
    try { & "$PSScriptRoot\claude-sync.ps1" -Push } catch { Write-Warn "Push failed: $_" }
    if ((Load-SyncConfig).lastSyncCommit -eq $lastSync) {
        Write-Warn "The push did not complete; the $What stays here and goes up with your next push."
    }
}

# Starts the run over, so the status and the menu show what just changed.
# Only Quit ends the run.
# Each restart nests one script call, which is fine for an interactive session
function Restart-Menu {
    Write-Host ""
    & "$PSScriptRoot\claude-sync.ps1" -Verbose:$Verbose
    exit 0
}

# Runs a pull or push child; a failure is shown and the menu comes back.
function Invoke-SyncChild {
    param([Parameter(Mandatory)][hashtable]$Switches)
    # Out-Host: the child's output is shown, so only the result is returned
    try { & "$PSScriptRoot\claude-sync.ps1" @Switches | Out-Host; $LASTEXITCODE -eq 0 }
    catch { Write-Warn "Failed: $_"; $false }
}

# Lists the synced skills and, when fully in sync, offers to delete some and
# push, then starts over at the main menu.
function Invoke-SkillsMenu {
    $skillsDir = Join-Path $claudeDir 'skills'
    $dirs = @(Get-ChildItem -LiteralPath $skillsDir -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)
    # A folder counts as synced when the sync filter takes files inside it
    $synced    = @($dirs | Where-Object { Test-IsSynced "skills/$($_.Name)/SKILL.md" $filter })
    $notSynced = @($dirs | Where-Object { -not (Test-IsSynced "skills/$($_.Name)/SKILL.md" $filter) })
    Write-Heading "Synced skills:"
    if ($synced.Count -eq 0) { Write-Note "  (none)" }
    for ($i = 0; $i -lt $synced.Count; $i++) { Write-Option ($i + 1) $synced[$i].Name }
    if ($notSynced.Count -gt 0) {
        Write-Host ""
        Write-Heading "Not part of the sync:"
        foreach ($d in $notSynced) {
            $why = switch -CaseSensitive ($d.Name) {
                'synced' { 'skills from claude.ai (claude.ai keeps them up to date)' }
                '.trash' { "skills Claude Code moved to its trash" }
                default  { 'excluded in ~/.claude-sync/config.json' }
            }
            Write-Host "  $($d.Name)/  " -NoNewline
            Write-Note $why
        }
    }
    Write-Host ""

    if (-not (Test-FullySynced)) {
        Write-Warn "Deleting skills needs this machine fully in sync with the remote (no local or remote changes)."
        Write-Note "Pull or push from the main menu first, then try again."
        return
    }
    if ($synced.Count -eq 0) { return }

    $picks = @(Read-NumberList "Delete which skill(s)?" $synced.Count)
    if ($picks.Count -eq 0) { Write-Note "Back to the main menu."; return }
    $chosen = @($picks | ForEach-Object { $synced[$_ - 1] })
    Write-Host ""
    Write-Warn "This deletes from this machine and the repo:"
    foreach ($d in $chosen) { Write-Host "  $($d.Name)" }
    Write-Note "Other machines remove them on their next pull. The repo history keeps a copy."
    if (-not (Confirm-Prompt "Delete and push?")) { Write-Note "Back to the main menu."; return }

    foreach ($d in $chosen) {
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            # A linked folder: remove the link only, never what it points to
            [IO.Directory]::Delete($d.FullName)
        } else {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
        }
        Write-Field "Deleted" $d.Name Green
    }
    Invoke-PushAfterChange 'deletion'
    Restart-Menu
}

# Writes a plugin state label with no newline: enabled green, disabled red.
function Write-PluginState {
    param([string]$Label)
    switch ($Label) {
        'enabled'  { Write-Ui $Label Green -NoNewline }
        'disabled' { Write-Ui $Label Red -NoNewline }
        default    { Write-Ui $Label -NoNewline }
    }
}

# Lists this machine's plugins and, when fully in sync with no plugin
# differences, offers to uninstall, disable or enable some and push the shared
# list. Other machines are asked about the change on their next pull. Starts
# over at the main menu after a change.
function Invoke-PluginsMenu {
    if (-not $pluginKnown) {
        Write-Warn "Plugins: the shared plugin list is missing or could not be read; push once to create it."
        return
    }
    # Assign first: Get-SortedIds returns its list wrapped, and @(...) around
    # the call would keep the wrapper as one element holding every id.
    # Only well-formed ids: they are passed to the claude CLI
    $allIds = Get-SortedIds @(, $localPlugins)
    $ids = @($allIds | Where-Object { $_ -cmatch $script:PluginIdRe })
    Write-Heading "Plugins on this machine:"
    if ($ids.Count -eq 0) { Write-Note "  (none)" }
    for ($i = 0; $i -lt $ids.Count; $i++) {
        $id = $ids[$i]
        Write-Ui "  [$($i + 1)]" Cyan -NoNewline
        Write-Host " $id  (here: " -NoNewline
        Write-PluginState (Get-PluginStateLabel $localPlugins[$id])
        Write-Host ", shared: " -NoNewline
        Write-PluginState (Get-PluginStateLabel $remotePlugins.Plugins[$id])
        Write-Host ")"
    }
    Write-Host ""

    if (-not (Test-FullySynced) -or $pluginAsk.Count -gt 0 -or $pluginPush.Count -gt 0) {
        Write-Warn "Changing plugins here needs this machine fully in sync with the remote (no file or plugin differences)."
        Write-Note "Pull or push from the main menu first, then try again."
        return
    }
    if (-not (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Warn "The claude CLI is not on PATH, so plugins cannot be changed from here."
        return
    }
    if ($ids.Count -eq 0) { return }

    $picks = @(Read-NumberList "Which plugin(s)?" $ids.Count)
    if ($picks.Count -eq 0) { Write-Note "Back to the main menu."; return }
    $chosen = @($picks | ForEach-Object { $ids[$_ - 1] })
    while ($true) {
        $action = "$(Read-Host "[U]ninstall / [D]isable / [E]nable; Enter to go back")".Trim().ToUpperInvariant()
        if ($action -eq '') { Write-Note "Back to the main menu."; return }
        if ($action -in 'U', 'D', 'E') { break }
        Write-Warn "Please enter U, D or E."
    }
    $verb = @{ U = 'Uninstall'; D = 'Disable'; E = 'Enable' }[$action]
    # Already in the chosen state: nothing to do for those
    $todo = @($chosen | Where-Object {
        -not (($action -eq 'D' -and $localPlugins[$_] -eq $false) -or ($action -eq 'E' -and $localPlugins[$_] -eq $true))
    })
    foreach ($id in @($chosen | Where-Object { $todo -cnotcontains $_ })) { Write-Note "Already $($verb.ToLowerInvariant())d: $id" }
    if ($todo.Count -eq 0) { Write-Note "Back to the main menu."; return }
    Write-Host ""
    Write-Warn "$verb on this machine and in the shared plugin list:"
    foreach ($id in $todo) { Write-Host "  $id" }
    Write-Note "Other machines are asked about it on their next pull."
    if ($action -eq 'U') { Write-Note "Uninstall keeps the plugin's data directory." }
    if (-not (Confirm-Prompt "$verb and push?")) { Write-Note "Back to the main menu."; return }

    # Record the agreed state first, so the push sends exactly this change
    Save-PluginBaseline $claudeDir $syncDir
    $changed = 0
    foreach ($id in $todo) {
        $cliArgs = switch ($action) {
            'U' { @('uninstall', '--scope', 'user', '--keep-data', $id) }
            'D' { @('disable', '--scope', 'user', $id) }
            'E' { @('enable', '--scope', 'user', $id) }
        }
        if (Invoke-ClaudePlugin $cliArgs) { $changed++ } else { Write-Warn "  $verb of $id failed." }
    }
    if ($changed -eq 0) { Write-Note "Nothing changed, so nothing to push."; return }
    Invoke-PushAfterChange 'plugin change'
    Write-Note "Plugin changes take effect in new Claude Code sessions."
    Restart-Menu
}

if ($Skills) { Invoke-SkillsMenu; Write-Host "" }
if ($Plugins) { Invoke-PluginsMenu; Write-Host "" }

# MENU

# Only what is possible now is offered; the numbers stay fixed so an option
# never changes meaning between runs. Pull and push need the remote. Plugin
# differences count too: pull asks about the shared list's, push sends ours.
$canPull = $fetchOk -and ($remoteChanged.Count -gt 0 -or $pluginAsk.Count -gt 0)
$canPush = $fetchOk -and ($localChanged.Count -gt 0 -or $pluginPush.Count -gt 0)
$anyChange = $remoteChanged.Count -gt 0 -or $localChanged.Count -gt 0 -or $pluginAsk.Count -gt 0 -or $pluginPush.Count -gt 0
# First sync after setup: nothing to compare against, so either direction is
# offered (pull only when the repo has something), and not both in a row
$firstSync = $fetchOk -and ($null -eq $lastSync -or $lastSync -eq '')
$repoHasContent = $false
if ($firstSync) {
    try { $null = Get-RemoteHeadCommit $repoDir; $repoHasContent = $true } catch { }
    $canPull = $repoHasContent
    $canPush = $true
}
$canBoth = $canPull -and $canPush -and -not $firstSync

# Shown again after a diff or a file list, which can scroll it out of view
while ($true) {
    if ($hasConflicts) {
        Write-Ui "Both local and remote changed:" Red
        foreach ($f in $conflicts) { Write-Host "  $f" }
        Write-Host ""
    }
    Write-Heading "What next?"
    if ($canBoth) {
        if ($hasConflicts) { Write-Option 1 "Pull (merge, local or remote for each conflicting file), then push" }
        else { Write-Option 1 "Pull, then push" }
    }
    if ($canPull) {
        if ($firstSync) { Write-Option 2 "Pull (first sync: replace this machine's synced files with the repo's)" Yellow }
        elseif ($canPush) { Write-Option 2 "Pull only (your local changes are kept for a later push)" }
        else { Write-Option 2 "Pull" }
    }
    if ($canPush) {
        if ($firstSync -and $repoHasContent) { Write-Option 3 "Push (first sync: replace the repo's files with this machine's)" Yellow }
        elseif ($firstSync) { Write-Option 3 "Push (first sync: upload this machine's files)" }
        elseif ($remoteChanged.Count -gt 0) { Write-Option 3 "Push only (overwrites the remote's changes made on other machines)" Yellow }
        elseif ($canPull) { Write-Option 3 "Push only" }
        else { Write-Option 3 "Push" }
    }
    if ($hasConflicts) { Write-Option D "Diff the conflicting files (- remote, + local)" }
    if ($remoteChanged.Count -gt 0) { Write-Option R "Diff the remote's changes (- last sync, + remote)" }
    if ($localChanged.Count -gt 0) { Write-Option M "Diff the local changes (- last sync, + local)" }
    if ($anyChange) { Write-Option L "List the changed files" }
    Write-Option S "Skills: list them, delete when in sync"
    Write-Option P "Plugins: list them, uninstall, disable or enable when in sync"
    Write-Option Q "Quit (default)"
    # "$()" turns $null (no input left) into '', which means quit
    $choice = "$(Read-Host "Choice [Q]")".Trim().ToUpperInvariant()
    Write-Host ""
    if ($choice -eq '' -or $choice -eq 'Q') { Write-Note "No action taken."; break }
    # A failed or cancelled pull or push also comes back to the menu
    if ($choice -eq '1' -and $canBoth) {
        if (Invoke-SyncChild @{ Pull = $true }) { $null = Invoke-SyncChild @{ Push = $true } }
        Restart-Menu
    }
    if ($choice -eq '2' -and $canPull) { $null = Invoke-SyncChild @{ Pull = $true }; Restart-Menu }
    if ($choice -eq '3' -and $canPush) {
        # The user picked the option that says it overwrites; otherwise push
        # asks itself when the remote turns out to be ahead
        $null = Invoke-SyncChild @{ Push = $true; Overwrite = ($remoteChanged.Count -gt 0) }
        Restart-Menu
    }
    if ($choice -eq 'D' -and $hasConflicts) {
        foreach ($f in $conflicts) { Show-ConflictDiff $claudeDir $repoDir $syncDir $f }
        Write-Host ""
        continue
    }
    if ($choice -eq 'R' -and $remoteChanged.Count -gt 0) {
        Show-RemoteDiff $repoDir $lastSync $remoteChanged
        Write-Host ""
        continue
    }
    if ($choice -eq 'M' -and $localChanged.Count -gt 0) {
        foreach ($f in $localChanged) { Show-ConflictDiff $claudeDir $repoDir $syncDir $f -Base $lastSync }
        Write-Host ""
        continue
    }
    if ($choice -eq 'L' -and $anyChange) {
        foreach ($f in $remoteChanged) { Write-Ui "  [remote]" DarkGray -NoNewline; Write-Host " $f" }
        foreach ($f in $localChanged) { Write-Ui "  [local]" DarkGray -NoNewline; Write-Host "  $f" }
        foreach ($d in @($pluginAsk) + @($pluginPush)) {
            Write-Ui "  [plugin]" DarkGray -NoNewline; Write-Host " $($d.Id): shared $(Get-PluginStateLabel $d.Remote), here $(Get-PluginStateLabel $d.Local)"
        }
        Write-Host ""
        continue
    }
    # The submenus start over after a change; otherwise they come back here
    if ($choice -eq 'S') { Invoke-SkillsMenu; Write-Host ""; continue }
    if ($choice -eq 'P') { Invoke-PluginsMenu; Write-Host ""; continue }
    Write-Warn "Please choose one of the listed options."
    Write-Host ""
}
# Explicit, so a restarted run never reports a leftover git exit code
exit 0
