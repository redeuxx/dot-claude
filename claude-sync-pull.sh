#!/usr/bin/env bash
# claude-sync-pull.sh - Fetch remote repo and sync contents into local ~/.claude.
#
# USAGE:
#   bash claude-sync-pull.sh [--force]
#
# OPTIONS:
#   --force   Re-copy all files even if the remote commit matches the last sync.

set -euo pipefail
source "$(dirname "$0")/_common.sh"
show_script_update_notice "$(dirname "$0")"

# PARSE ARGS

force=false
for arg in "$@"; do
    [[ "$arg" == --force || "$arg" == -f ]] && force=true
done

# LOAD CONFIG

if ! config=$(load_sync_config 2>/dev/null); then
    echo "Error: Not initialized. Run claude-sync-init.sh first." >&2
    exit 1
fi

claude_dir=$(jq -r '.claudeDir'             <<< "$config")
repo_dir=$(jq -r   '.repoDir'              <<< "$config")
repo_subdir=$(jq -r '.repoSubdir // ""'     <<< "$config")
last_sync=$(jq -r   '.lastSyncCommit // ""' <<< "$config")

if [[ -n "$repo_subdir" ]]; then
    sync_dir="$repo_dir/$repo_subdir"
else
    sync_dir="$repo_dir"
fi

load_sync_filter "$config"

assert_git_available
assert_jq_available

# FETCH

echo "Fetching from remote..."
invoke_git "$repo_dir" fetch origin > /dev/null

# CHECK IF REMOTE HAS ANYTHING NEW

if ! remote_head=$(get_remote_head_commit "$repo_dir" 2>/dev/null); then
    echo "Error: Could not determine remote HEAD. The repo may be empty or unreachable." >&2
    exit 1
fi
remote_head="${remote_head// /}"

if [[ "$remote_head" == "$last_sync" && "$force" == false ]]; then
    echo "Already up to date."
    sync_plugins_after_pull "$claude_dir" "$sync_dir"
    exit 0
fi

# CONFLICT DETECTION

# Merged copies wait here until they are written to .claude; holds copies of
# synced files, so it is always removed
merge_tmp=$(mktemp -d)
trap 'rm -rf "$merge_tmp"' EXIT

_CS_KEEP=()
_CS_MERGED_FROM=()
_CS_MERGED_TO=()

if [[ -n "$last_sync" && -d "$claude_dir" ]]; then
    echo "Checking for conflicts..."
    test_conflict_exists "$claude_dir" "$repo_dir" "$sync_dir" "$last_sync"

    # Local-only changes are overwritten by pull, so confirm those first
    local_only=()
    for f in "${_CS_LOCAL_CHANGED[@]+"${_CS_LOCAL_CHANGED[@]}"}"; do
        _in_list "$f" "${_CS_CONFLICT_FILES[@]+"${_CS_CONFLICT_FILES[@]}"}" || local_only+=("$f")
    done
    if [[ ${#local_only[@]} -gt 0 ]]; then
        echo ""
        echo "You have local changes that have not been pushed:"
        for f in "${local_only[@]}"; do
            echo "  $f"
        done
        echo ""
        if ! confirm_prompt "Pull anyway? (local changes will be overwritten)"; then
            echo "Aborted. Run claude-sync-push.sh to upload your local changes first."
            exit 0
        fi
    fi

    if [[ "$_CS_HAS_CONFLICT" == true ]]; then
        resolve_conflict_files "$claude_dir" "$repo_dir" "$sync_dir" "$last_sync" "$merge_tmp" "${_CS_CONFLICT_FILES[@]}"
    fi
fi

# OVERWRITE PROTECTION (first sync or user hasn't been asked yet)

if [[ -d "$claude_dir" ]]; then
    if [[ -z "$last_sync" ]]; then
        echo ""
        echo "WARNING: $claude_dir already exists and no previous sync baseline was found."
        if ! confirm_prompt "Overwrite files in $claude_dir with repo contents?"; then
            echo "Aborted."
            exit 0
        fi
    fi
else
    mkdir -p "$claude_dir"
fi

# MERGE REPO TO REMOTE HEAD

if ! invoke_git "$repo_dir" merge --ff-only FETCH_HEAD > /dev/null 2>&1; then
    # Fast-forward failed (diverged history) - reset hard; the repo is only a
    # mirror, and kept or merged files are pushed from .claude afterwards.
    echo "Fast-forward merge not possible; resetting to remote HEAD..."
    invoke_git "$repo_dir" reset --hard FETCH_HEAD > /dev/null
fi

# COPY REPO -> .CLAUDE

copied=()
while IFS= read -r line; do
    [[ -n "$line" ]] && copied+=("$line")
done < <(copy_repo_to_claude "$sync_dir" "$claude_dir" "${_CS_KEEP[@]+"${_CS_KEEP[@]}"}")

deleted=()
while IFS= read -r line; do
    [[ -n "$line" ]] && deleted+=("$line")
done < <(remove_stale_claude_files "$claude_dir" "$sync_dir" "${_CS_KEEP[@]+"${_CS_KEEP[@]}"}")

# Files resolved as local stay untouched; merged ones get the merged copy
for ((i = 0; i < ${#_CS_MERGED_TO[@]}; i++)); do
    mkdir -p "$(dirname "$claude_dir/${_CS_MERGED_TO[$i]}")"
    cp -f "${_CS_MERGED_FROM[$i]}" "$claude_dir/${_CS_MERGED_TO[$i]}"
done

echo "Pulled   : ${#copied[@]} file(s) to $claude_dir."
if [[ ${#deleted[@]} -gt 0 ]]; then
    echo "Removed  : ${#deleted[@]} stale file(s) from $claude_dir."
fi
if [[ ${#_CS_KEEP[@]} -gt 0 ]]; then
    echo "Kept     : ${#_CS_KEEP[@]} conflicting file(s) as local or merged."
fi

# UPDATE CONFIG

now=$(date '+%Y-%m-%dT%H:%M:%S%z')
config=$(jq --arg commit "$remote_head" --arg time "$now" \
    '.lastSyncCommit = $commit | .lastSyncTime = $time' <<< "$config")
save_sync_config "$config"

# PLUGINS

sync_plugins_after_pull "$claude_dir" "$sync_dir"

echo "Pull complete."

# Kept and merged files now differ from the remote; until pushed, other
# machines do not get them
if [[ ${#_CS_KEEP[@]} -gt 0 ]]; then
    echo ""
    if confirm_prompt "Push the ${#_CS_KEEP[@]} kept or merged file(s) now?" true; then
        bash "$(dirname "$0")/claude-sync-push.sh"
    else
        echo "Run claude-sync-push.sh later to upload them."
    fi
fi
