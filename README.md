# Claude Code Settings Sync

Sync your `~/.claude` directory across multiple machines via a private GitHub repo. Scripts are available for Windows (PowerShell) and Linux/macOS (Bash).

## Prerequisites

| Tool | Windows | Linux | macOS |
|---|---|---|---|
| Git | [git-scm.com](https://git-scm.com/) | `sudo apt install git` | `brew install git` |
| GitHub CLI | [cli.github.com](https://cli.github.com/) | [install guide](https://github.com/cli/cli/blob/trunk/docs/install_linux.md) | `brew install gh` |
| jq *(Bash only)* | n/a | `sudo apt install jq` | `brew install jq` |
| PowerShell 5.1+ *(Windows only)* | built-in | n/a | n/a |

After installing GitHub CLI, authenticate once:

```sh
gh auth login
```

On Windows you may also need to allow script execution:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

If a required tool is missing, the scripts will print platform-specific install instructions and exit.

## First-Time Setup

Run `claude-sync` on the new machine. When it is not set up yet, it offers to run setup:

```powershell
# Windows
.\claude-sync.ps1
```

```bash
# Linux / macOS
bash claude-sync.sh
```

You will be prompted for:

- **Repo URL**: your private GitHub repo (e.g. `https://github.com/you/claude-settings.git`)
- **Subdirectory**: an optional path within the repo to sync into (e.g. `claude`). Leave blank to use the repo root.

Setup clones the repo to `~/.claude-sync/repo/` and writes a local config to `~/.claude-sync/config.json`, then goes straight on to the menu for the first sync: **Pull** takes the repo's settings (from another machine), **Push** uploads this machine's (offered alone when the repo is brand new and empty).

To set a machine up again later, run `claude-sync -Init` / `claude-sync.sh --init`. It asks before replacing the existing config and repo clone.

## Usage

### Sync (default)

```powershell
# Windows
.\claude-sync.ps1 [-Verbose] [-Skills]
```

```bash
# Linux / macOS
bash claude-sync.sh [--verbose|-v] [--skills]
```

The everyday command. Reports whether there are local changes to push or remote changes to pull since the last sync, plus plugin differences, and highlights any conflicts. It then shows a menu with what is possible right now, so you rarely need to call pull or push directly:

```
What next?
  [1] Pull, then push
  [2] Pull only (your local changes are kept for a later push)
  [3] Push only (overwrites the remote's changes made on other machines)
  [D] Diff the conflicting files (- remote, + local)
  [R] Diff the remote's changes (- last sync, + remote)
  [M] Diff the local changes (- last sync, + local)
  [L] List the changed files
  [S] Skills: list them, delete when in sync
  [P] Plugins: list them, uninstall, disable or enable when in sync
  [Q] Quit (default)
```

Options that do not apply are left out, and the numbers never change meaning: [1] needs changes on both sides, [2] remote changes (files or shared plugins), [3] local changes, [D] conflicts, [R] remote file changes, [M] local file changes, [L] any change. Pull and push are offered only when the remote can be reached. [D], [R], [M] and [L] show the menu again afterwards. On a machine that is not set up yet, it offers to run init.

By default the status shows counts with a short summary that names changed skills and other files, for example `Local  : 3 file(s) changed (skills: fastapi, react-expert; CLAUDE.md)`. Pass `-Verbose` / `--verbose` to list each changed file, or choose [L].

The skills menu ([S], or `-Skills` / `--skills` to go straight to it) lists the synced skills (and the skill folders that are never synced). When this machine is fully in sync with the remote (no local or remote changes, so no conflicts), you can pick skills to delete:

```
Synced skills:
  [1] caveman
  [2] fastapi

Not part of the sync:
  synced/  skills from claude.ai (claude.ai keeps them up to date)

Delete which skill(s)? Number(s) like 2 or 1,3; Enter to go back:
```

After you confirm, the folders are deleted here and a push sends the deletion. Other machines remove them on their next pull, and the repo history keeps a copy. A skill folder that is a link is removed as a link only. When not in sync, the list is shown without the delete option; pull or push from the main menu first.

In both the skills and plugins menus, Enter (or answering no) goes back to the main menu. After a deletion or plugin change and its push, the run ends.

The plugins menu ([P], or `-Plugins` / `--plugins`) lists this machine's plugins with their state here and in the shared list:

```
Plugins on this machine:
  [1] cloudflare@claude-plugins-official  (here: enabled, shared: enabled)
  [2] feature-dev@claude-plugins-official  (here: disabled, shared: disabled)

Which plugin(s)? Number(s) like 2 or 1,3; Enter to go back:
[U]ninstall / [D]isable / [E]nable; Enter to go back:
```

After you confirm, the change is made here with the `claude plugin` CLI (uninstall keeps the plugin's data) and a push updates the shared list. Other machines are asked about it on their next pull, as with any plugin change (see [Plugins](#plugins)). This needs the same full sync as deleting skills, plus no plugin differences waiting, and `claude` on PATH.

### Download settings from GitHub

Menu option [2], or directly (no menu, e.g. for a scheduled task):

```powershell
# Windows
.\claude-sync.ps1 -Pull [-Force]
```

```bash
# Linux / macOS
bash claude-sync.sh --pull [--force]
```

Fetches the latest commits and copies the synced files into `~/.claude`. Files in `~/.claude` that no longer exist in the repo are removed. Files you changed only locally since the last sync (edited, added or deleted) are left alone, so your next push uploads them. If both local and remote have changed the same file since the last sync, you choose for each such file whether to merge, keep yours or take the remote's (see [Conflict Resolution](#conflict-resolution)).

Use `-Force` / `--force` to re-copy all files even when the remote commit matches the last sync (useful if files are missing from `~/.claude` without any new commits).

### Upload local settings to GitHub

Menu option [3], or directly (no menu):

```powershell
# Windows
.\claude-sync.ps1 -Push [-Overwrite]
```

```bash
# Linux / macOS
bash claude-sync.sh --push [--overwrite]
```

Copies the synced files from `~/.claude` into the local repo clone, removes any repo files that no longer exist locally, commits with a timestamp and machine name, and pushes to GitHub.

If the remote has new commits since your last sync, push asks first:

```
Remote has new commits since your last sync.
  [1] Pull first, then push (default): conflicts are resolved file by file
  [2] Push anyway: your files replace the remote's, including changes made on other machines
  [3] Abort
```

Pull first is the safe choice: it brings in the other machines' changes, asks about each conflicting file (see [Conflict Resolution](#conflict-resolution)), and then the push continues. `-Overwrite` / `--overwrite` skips the question and pushes anyway. Without a terminal, push aborts here and changes nothing. If the remote cannot be reached, push stops before committing anything; run it again when online.


## File Layout

```
~/.claude-sync/
  config.json   # local config, never synced to GitHub
  repo/         # git clone of your settings repo (staging area)
```

The config is always local to each machine and is never uploaded. The `repo/` directory is purely a staging area; your settings live in `~/.claude`.

## What Gets Synced

Only an allowlist of paths is synced. Everything else in `~/.claude` (plugin files, sessions, `settings.json`, `.claude.json`, caches and other machine-specific state) is never pushed, pulled or deleted. Which plugins you use syncs separately, see [Plugins](#plugins). Defaults:

```
CLAUDE.md
skills/*
statusline.ps1
```

`skills/synced/` (skills synced from your claude.ai account) and `skills/.trash/` are always excluded, since Claude Code manages them on each machine.

To customize, edit `~/.claude-sync/config.json`:

- `includes`: glob patterns matched against the full path relative to `~/.claude` (`*` spans directories, e.g. `skills/*`). If the key is missing, the defaults above apply.
- `exclusions`: patterns removed from the included set. A pattern with a `/` matches the full path; one without matches any single path segment (e.g. `*.log`).

Files in the repo that fall outside the allowlist (e.g. left over from older versions of these scripts) are ignored, not deleted.

## Conflict Resolution

Conflicts are detected using the `lastSyncCommit` recorded after each successful push or pull. If a file changed both locally and on the remote since that commit, pull asks about each such file in turn:

```
CONFLICT: 2 file(s) changed both locally and remotely.

[1/2] CLAUDE.md
[M]erge / [L]ocal / [R]emote / [D]iff:
```

- **Merge** combines both sides' changes against the version from the last sync (a three-way merge). It only succeeds when the two sides changed different lines. When they touched the same lines, or the file is binary or was deleted on one side, you are asked to pick Local or Remote instead. No conflict markers are ever written.
- **Local** keeps your version of that file.
- **Remote** replaces your version with the repo's.
- **Diff** shows the remote (-) vs local (+) diff of that file, then asks again.

The rest of the pull then goes ahead. Files kept as local or merged now differ from the remote, so push them afterwards. `claude-sync` does both in one step: its conflict menu offers pull then push, pull only, or push only, plus a **[D]** option that shows the diff of every conflicting file first.

## Plugins

Which plugins you use is synced through a shared list, `plugins.json` in the repo: each plugin (`name@marketplace`) as enabled or disabled, plus the source of each marketplace they come from. Plugin files themselves are never copied; each machine installs its own with the `claude plugin` CLI.

**Push** adds the plugin changes made on this machine since its last sync (installed, uninstalled, enabled, disabled) to the shared list. Entries this machine did not change are left as they are, so a push never undoes another machine's changes.

**Pull** asks about each plugin that differs between this machine and the shared list, one at a time:

```
cloudflare@claude-plugins-official (shared: enabled, here: not installed)
  [I]nstall / [S]kip / [N]ever on this machine:
```

| Shared | Here | Choices |
|---|---|---|
| enabled | not installed | Install, Skip, Never |
| enabled | disabled | Enable, Skip, Never |
| disabled | enabled | Disable, Skip, Never |
| not listed | enabled | Uninstall, Disable, Push back to shared list, Skip, Never (local-only) |

- **Skip** changes nothing and asks again next pull. A push leaves the shared entry alone.
- **Never** stops asking about that plugin on this machine only, and this machine never pushes it. Never choices are kept in `pluginIgnore` in `~/.claude-sync/config.json`, which is not synced; remove an id there to be asked again.
- **Uninstall** keeps the plugin's data directory (`--keep-data`).
- When several plugins need the same kind of answer, you are offered to reuse your answer for the rest.
- Before installing from a marketplace this machine does not know, pull shows its source and asks first, since its plugins can run code on this machine. Only GitHub `owner/repo`, `https://` and `git@` sources are accepted.
- A plugin that is off on both sides (disabled in the shared list and not installed here, or the other way round) is not asked about.
- Plugins from a local marketplace (a `directory` or `file` source, or anything but a GitHub repo, `https://`, or `git@` URL) are never synced: other machines could not install them. They are left out of push, pull, status, and the plugins menu, and any already in the shared list are ignored.
- Changes you made here and have not pushed yet are listed, not asked about.

Without a terminal (e.g. a scheduled pull), or without `claude` on PATH, pull lists the differences and changes nothing. `claude-sync` shows the plugin differences too. Changes take effect in new Claude Code sessions.

The first push from any machine creates the shared list. Until one exists, pull leaves plugins alone. A machine's first push only adds plugins the shared list does not have yet; it never changes entries that are already there.

If `plugins.json` or this machine's plugin files are not valid JSON, the plugin step is skipped with a warning and the file sync carries on. The bash scripts need jq 1.6 or newer.

## Script Updates

When the scripts themselves are a git clone, `claude-sync` first fetches that clone. If newer versions exist upstream, it fast-forwards to them and restarts with the same options, including for direct runs such as a scheduled pull:

```
Scripts updated (2 new commit(s)). Restarting...
```

This runs whatever is on the branch's upstream, so only track a remote you trust. If the clone has local commits, or local edits that the update would overwrite, nothing is changed and you are told to update by hand. The check is skipped silently when offline, when the scripts are not a git clone, or when the branch has no upstream.

## Typical Workflow

**Setting up a new machine:** run `claude-sync`, accept setup, then choose Pull in the menu.

**Day to day (before and after making changes):**

```powershell
# Windows
.\claude-sync.ps1
```

```bash
# Linux / macOS
bash claude-sync.sh
```

It shows what changed on each side and a menu to pull, push or both.

**Upgrading from the separate scripts:** `claude-sync-init`, `claude-sync-pull` and `claude-sync-push` are now part of `claude-sync` (`-Init`, `-Pull`, `-Push`). Update anything that called them by name, such as a scheduled task.
