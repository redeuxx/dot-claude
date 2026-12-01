#!/usr/bin/env bash
# claude-sync.sh - The default command: show what differs between local ~/.claude
# and the remote repo, then offer to pull or push.
# Changes nothing itself until you pick an action (or delete skills with --skills).
#
# USAGE:
#   bash claude-sync.sh [--verbose|-v] [--skills]
#
# OPTIONS:
#   --verbose, -v  List each changed file instead of just the count.
#   --skills       List the synced skills and offer to delete some (from this
#                  machine and the repo); only when fully in sync with the remote.

set -euo pipefail
source "$(dirname "$0")/_common.sh"
show_script_update_notice "$(dirname "$0")"

# PARSE ARGS

verbose=false
skills=false
for arg in "$@"; do
    [[ "$arg" == --verbose || "$arg" == -v ]] && verbose=true
    [[ "$arg" == --skills ]] && skills=true
done

# LOAD CONFIG

if ! config=$(load_sync_config 2>/dev/null); then
    echo "Not initialized. Run claude-sync-init.sh first."
    exit 0
fi

claude_dir=$(jq -r '.claudeDir'             <<< "$config")
repo_dir=$(jq -r   '.repoDir'              <<< "$config")
repo_subdir=$(jq -r '.repoSubdir // ""'     <<< "$config")
last_sync=$(jq -r   '.lastSyncCommit // ""' <<< "$config")
last_time=$(jq -r   '.lastSyncTime // ""'   <<< "$config")
repo_url=$(jq -r    '.repoUrl'             <<< "$config")

if [[ -n "$repo_subdir" ]]; then
    sync_dir="$repo_dir/$repo_subdir"
else
    sync_dir="$repo_dir"
fi

load_sync_filter "$config"

assert_git_available
assert_jq_available

# FETCH REMOTE (best-effort - offline is fine, done before header so we can show machine name)

fetch_ok=false
if invoke_git "$repo_dir" fetch origin --quiet > /dev/null 2>&1; then
    fetch_ok=true
fi

# SUMMARY HEADER

pushed_by=""
if [[ "$fetch_ok" == true ]]; then
    remote_msg=$(git -C "$repo_dir" log -1 --format="%s" FETCH_HEAD 2>/dev/null || true)
    if [[ "$remote_msg" =~ [[:space:]]from[[:space:]]([^[:space:]]+)$ ]]; then
        pushed_by="${BASH_REMATCH[1]}"
    fi
fi

echo ""
echo "Repo       : $repo_url"
[[ -n "$repo_subdir" ]] && echo "Subdir     : $repo_subdir"
if [[ -n "$last_time" ]]; then
    echo "Last sync  : $last_time"
else
    echo "Last sync  : never"
fi
if [[ -n "$last_sync" ]]; then
    echo "Commit     : $last_sync"
else
    echo "Commit     : none"
fi
[[ -n "$pushed_by" ]] && echo "Pushed by  : $pushed_by"
echo ""

if [[ "$fetch_ok" == false ]]; then
    echo "[WARNING] Could not reach remote. Showing local status only."
    echo ""
fi

# REMOTE STATUS

remote_changed=()
if [[ "$fetch_ok" == true ]]; then
    if [[ -z "$last_sync" ]]; then
        echo "Remote : no baseline sync yet - cannot compare"
    else
        while IFS= read -r line; do
            [[ -n "$line" ]] && remote_changed+=("$line")
        done < <(get_remote_changed_files "$repo_dir" "$sync_dir" "$last_sync" 2>/dev/null || true)

        if [[ ${#remote_changed[@]} -eq 0 ]]; then
            echo "Remote : nothing to pull"
        else
            echo "Remote : ${#remote_changed[@]} file(s) changed -> run ./claude-sync-pull.sh"
            if [[ "$verbose" == true ]]; then
                for f in "${remote_changed[@]}"; do echo "  [remote] $f"; done
            fi
        fi
    fi
fi

# LOCAL STATUS

local_changed=()
local_known=false
if [[ -z "$last_sync" ]]; then
    echo "Local  : no baseline sync yet - cannot compare"
elif [[ ! -d "$claude_dir" ]]; then
    echo "Local  : .claude directory not found at $claude_dir"
elif ! local_out=$(get_local_changed_files "$claude_dir" "$repo_dir" "$sync_dir" "$last_sync" 2>/dev/null); then
    echo "Local  : could not determine (git could not compare with the last sync commit)"
else
    local_known=true
    while IFS= read -r line; do
        [[ -n "$line" ]] && local_changed+=("$line")
    done <<< "$local_out"

    if [[ ${#local_changed[@]} -eq 0 ]]; then
        echo "Local  : nothing to push"
    else
        echo "Local  : ${#local_changed[@]} file(s) changed -> run ./claude-sync-push.sh"
        if [[ "$verbose" == true ]]; then
            for f in "${local_changed[@]}"; do echo "  [local] $f"; done
        fi
    fi
fi

# PLUGIN STATUS

plugin_ref=HEAD
[[ "$fetch_ok" == true ]] && plugin_ref=FETCH_HEAD
if ! remote_plugins=$(git -C "$repo_dir" show "$plugin_ref:$(get_subdir_prefix "$repo_dir" "$sync_dir")$PLUGINS_FILE" 2>/dev/null); then
    echo "Plugins: no shared plugin list yet -> run ./claude-sync-push.sh to create one"
elif ! plugin_remote=$( (grep -q '[^[:space:]]' <<< "$remote_plugins" && printf '%s' "$remote_plugins" || echo '{}') | normalize_plugin_list 2>/dev/null) ||
    ! plugin_local=$(get_local_plugins "$claude_dir" 2>/dev/null) ||
    ! plugin_diffs=$(get_plugin_differences "$plugin_remote" "$plugin_local" "$config" 2>/dev/null); then
    echo "Plugins: could not compare, the shared plugin list or local plugin files are not valid JSON"
else
    plugin_ask=() plugin_push=()
    while IFS= read -r line; do
        [[ "$line" == ask$'\t'* ]] && plugin_ask+=("${line#*$'\t'}")
        [[ "$line" == push$'\t'* ]] && plugin_push+=("${line#*$'\t'}")
    done <<< "$plugin_diffs"
    if [[ ${#plugin_ask[@]} -eq 0 && ${#plugin_push[@]} -eq 0 ]]; then
        echo "Plugins: match the shared list"
    else
        [[ ${#plugin_ask[@]} -gt 0 ]] && echo "Plugins: ${#plugin_ask[@]} difference(s) to review -> run ./claude-sync-pull.sh"
        [[ ${#plugin_push[@]} -gt 0 ]] && echo "Plugins: ${#plugin_push[@]} local change(s) -> run ./claude-sync-push.sh"
        if [[ "$verbose" == true ]]; then
            for line in "${plugin_ask[@]+"${plugin_ask[@]}"}" "${plugin_push[@]+"${plugin_push[@]}"}"; do
                IFS=$'\t' read -r id rv lv <<< "$line"
                echo "  [plugin] $id: shared $(_plugin_state_label "$rv"), here $(_plugin_state_label "$lv")"
            done
        fi
    fi
fi

# CONFLICT SUMMARY

has_conflicts=false
if [[ ${#local_changed[@]} -gt 0 && ${#remote_changed[@]} -gt 0 ]]; then
    conflicts=()
    for lf in "${local_changed[@]}"; do
        for rf in "${remote_changed[@]}"; do
            [[ "$lf" == "$rf" ]] && { conflicts+=("$lf"); break; }
        done
    done
    if [[ ${#conflicts[@]} -gt 0 ]]; then
        has_conflicts=true
        echo ""
        echo "CONFLICTS: ${#conflicts[@]} file(s) changed in both local and remote."
    fi
fi

if [[ "$verbose" == false ]]; then
    echo "Tip: run with --verbose to list changed files."
fi
echo ""

# SKILLS

if [[ "$skills" == true ]]; then
    synced=() not_synced=()
    while IFS= read -r -d '' path; do
        [[ -d "$path" ]] || continue
        name="${path##*/}"
        # A folder counts as synced when the sync filter takes files inside it
        if is_synced "skills/$name/SKILL.md"; then synced+=("$name"); else not_synced+=("$name"); fi
    done < <(find "$claude_dir/skills" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) -print0 2>/dev/null | sort -z)
    echo "Synced skills:"
    [[ ${#synced[@]} -eq 0 ]] && echo "  (none)"
    for ((i = 0; i < ${#synced[@]}; i++)); do echo "  [$((i + 1))] ${synced[$i]}"; done
    if [[ ${#not_synced[@]} -gt 0 ]]; then
        list="${not_synced[0]}"
        for ((i = 1; i < ${#not_synced[@]}; i++)); do list+=", ${not_synced[$i]}"; done
        echo "Not synced: $list"
    fi
    echo ""

    # Deleting is offered only when this machine, the repo and the remote all
    # match the last sync, so the push carries the deletion and nothing else.
    # The remote check compares heads directly, since a failed diff reads as
    # "no changes"
    remote_head=""
    [[ "$fetch_ok" == true ]] && remote_head=$(git -C "$repo_dir" rev-parse FETCH_HEAD 2>/dev/null || true)
    if [[ "$fetch_ok" != true || "$local_known" != true || -z "$remote_head" || "$remote_head" != "$last_sync" ||
          ${#local_changed[@]} -gt 0 || ${#remote_changed[@]} -gt 0 ]]; then
        echo "Deleting skills needs this machine fully in sync with the remote (no local or remote changes)."
        echo "Run ./claude-sync.sh to pull or push first, then try again."
        exit 0
    fi
    [[ ${#synced[@]} -eq 0 ]] && exit 0

    while true; do
        read -r -p "Delete which skill(s)? Number(s) like 2 or 1,3; Enter to quit: " answer || answer=""
        [[ -z "${answer// /}" ]] && { echo "No action taken."; exit 0; }
        IFS=', ' read -r -a picks <<< "$answer"
        ok=true chosen=()
        for p in "${picks[@]}"; do
            [[ -z "$p" ]] && continue
            # No leading zero (bash would read it as octal), at most 4 digits
            if [[ "$p" =~ ^[1-9][0-9]{0,3}$ ]] && (( p <= ${#synced[@]} )); then
                _in_list "${synced[$((p - 1))]}" "${chosen[@]+"${chosen[@]}"}" || chosen+=("${synced[$((p - 1))]}")
            else
                ok=false
            fi
        done
        [[ "$ok" == true && ${#chosen[@]} -gt 0 ]] && break
        echo "Please enter numbers from 1 to ${#synced[@]}."
    done
    echo ""
    echo "This deletes from this machine and the repo:"
    for name in "${chosen[@]}"; do echo "  $name"; done
    echo "Other machines remove them on their next pull. The repo history keeps a copy."
    read -r -p "Delete and push? [y/N] " confirm || confirm=N
    [[ "$confirm" =~ ^[Yy] ]] || { echo "No action taken."; exit 0; }

    for name in "${chosen[@]}"; do
        target="$claude_dir/skills/$name"
        if [[ -L "$target" ]]; then
            # A linked folder: remove the link only, never what it points to
            rm -f -- "$target"
        else
            rm -rf -- "$target"
        fi
        echo "Deleted  : $name"
    done
    bash "$(dirname "$0")/claude-sync-push.sh" || true
    if [[ "$(load_sync_config | jq -r '.lastSyncCommit // ""')" == "$last_sync" ]]; then
        echo "The push did not complete; the deletion stays here and goes up with your next push."
    fi
    exit 0
fi

# ACTION PROMPTS

script_dir="$(dirname "$0")"

if [[ "$has_conflicts" == true ]]; then
    # Shown again after a diff, which can scroll the menu out of view
    while true; do
        echo "Both local and remote changed:"
        for f in "${conflicts[@]}"; do echo "  $f"; done
        echo ""
        echo "  [1] Pull (merge, local or remote for each conflicting file), then push"
        echo "  [2] Pull only (your local changes are kept for a later push)"
        echo "  [3] Push only (overwrites remote with your local changes)"
        echo "  [4] Do nothing (default)"
        echo "  [D] Diff the conflicting files (- remote, + local)"
        # No input left (EOF) means do nothing
        read -r -p "Choice [4]: " choice || choice=4
        case "${choice:-4}" in
            [Dd])
                for f in "${conflicts[@]}"; do show_conflict_diff "$claude_dir" "$repo_dir" "$sync_dir" "$f"; done
                echo ""
                continue ;;
            1) bash "$script_dir/claude-sync-pull.sh" && bash "$script_dir/claude-sync-push.sh" ;;
            2) bash "$script_dir/claude-sync-pull.sh" ;;
            3) bash "$script_dir/claude-sync-push.sh" --overwrite ;;
            *) echo "No action taken." ;;
        esac
        break
    done
elif [[ ${#remote_changed[@]} -gt 0 && ${#local_changed[@]} -gt 0 ]]; then
    echo "Remote and local both have changes (no file conflicts)."
    echo "  [1] Pull from remote first, then push local changes"
    echo "  [2] Pull only (your local changes are kept for a later push)"
    echo "  [3] Push only (overwrites the remote's changes made on other machines)"
    echo "  [4] Do nothing (default)"
    read -r -p "Choice [4]: " choice || choice=4
    case "${choice:-4}" in
        1) bash "$script_dir/claude-sync-pull.sh" && bash "$script_dir/claude-sync-push.sh" ;;
        2) bash "$script_dir/claude-sync-pull.sh" ;;
        3) bash "$script_dir/claude-sync-push.sh" --overwrite ;;
        *) echo "No action taken." ;;
    esac
elif [[ ${#remote_changed[@]} -gt 0 ]]; then
    read -r -p "Pull ${#remote_changed[@]} remote change(s) now? [y/N]: " answer || answer=N
    [[ "${answer:-N}" =~ ^[Yy] ]] && bash "$script_dir/claude-sync-pull.sh"
elif [[ ${#local_changed[@]} -gt 0 ]]; then
    read -r -p "Push ${#local_changed[@]} local change(s) now? [y/N]: " answer || answer=N
    [[ "${answer:-N}" =~ ^[Yy] ]] && bash "$script_dir/claude-sync-push.sh"
fi
