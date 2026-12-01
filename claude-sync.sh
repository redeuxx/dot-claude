#!/usr/bin/env bash
# claude-sync.sh - Syncs ~/.claude with a git repo. Without an option it shows
# what differs between this machine and the remote, then a menu of what can be
# done now. Changes nothing until you pick an action.
#
# USAGE:
#   bash claude-sync.sh [--verbose|-v] [--skills | --plugins]
#   bash claude-sync.sh --pull [--force]
#   bash claude-sync.sh --push [--overwrite]
#   bash claude-sync.sh --init
#
# OPTIONS:
#   --verbose, -v  List each changed file instead of just the count.
#   --skills       List the synced skills and offer to delete some (from this
#                  machine and the repo); only when fully in sync with the remote.
#   --plugins      List this machine's plugins and offer to uninstall, disable
#                  or enable some, then push the shared list; only when fully
#                  in sync with the remote, plugins included.
#   --pull        Pull only, no menu (e.g. for a scheduled job).
#   --force, -f    With --pull: re-copy all files even if the remote matches
#                  the last sync.
#   --push         Push only, no menu.
#   --overwrite    With --push: when the remote has new commits, push without
#                  asking; your files replace the remote's.
#   --init         Set this machine up again (repo URL, clone, config), then
#                  show the menu. A machine that is not set up is offered this.

set -euo pipefail
source "$(dirname "$0")/_common.sh"
# Once per run: the menu starts pull and push as child runs, which inherit this
if [[ -z "${CLAUDE_SYNC_NOTICE_SHOWN:-}" ]]; then
    show_script_update_notice "$(dirname "$0")"
    export CLAUDE_SYNC_NOTICE_SHOWN=1
fi

# PARSE ARGS

verbose=false skills=false plugins=false do_pull=false force=false do_push=false overwrite=false do_init=false
for arg in "$@"; do
    case "$arg" in
        --verbose|-v) verbose=true ;;
        --skills)     skills=true ;;
        --plugins)    plugins=true ;;
        --pull)       do_pull=true ;;
        --force|-f)   force=true ;;
        --push)       do_push=true ;;
        --overwrite)  overwrite=true ;;
        --init)       do_init=true ;;
    esac
done

# SINGLE ACTIONS

if [[ "$do_pull" == true ]]; then sync_pull "$force"; exit 0; fi
if [[ "$do_push" == true ]]; then sync_push "$overwrite"; exit 0; fi
[[ "$do_init" == true ]] && sync_init

# LOAD CONFIG

if ! config=$(load_sync_config 2>/dev/null); then
    echo "Not set up on this machine yet."
    read -r -p "Run setup now? [y/N] " answer || answer=N
    [[ "$answer" =~ ^[Yy] ]] || exit 0
    sync_init
    config=$(load_sync_config) || exit 1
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
            echo "Remote : ${#remote_changed[@]} file(s) changed ($(format_change_summary "$(get_subdir_prefix "$repo_dir" "$sync_dir")" "${remote_changed[@]}"))"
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
        echo "Local  : ${#local_changed[@]} file(s) changed ($(format_change_summary "$(get_subdir_prefix "$repo_dir" "$sync_dir")" "${local_changed[@]}"))"
        if [[ "$verbose" == true ]]; then
            for f in "${local_changed[@]}"; do echo "  [local] $f"; done
        fi
    fi
fi

# PLUGIN STATUS

plugin_ask=() plugin_push=() plugin_known=false
plugin_ref=HEAD
[[ "$fetch_ok" == true ]] && plugin_ref=FETCH_HEAD
if ! remote_plugins=$(git -C "$repo_dir" show "$plugin_ref:$(get_subdir_prefix "$repo_dir" "$sync_dir")$PLUGINS_FILE" 2>/dev/null); then
    echo "Plugins: no shared plugin list yet (the next push creates it)"
elif ! plugin_remote=$( (grep -q '[^[:space:]]' <<< "$remote_plugins" && printf '%s' "$remote_plugins" || echo '{}') | normalize_plugin_list 2>/dev/null) ||
    ! plugin_local=$(get_local_plugins "$claude_dir" 2>/dev/null) ||
    ! plugin_diffs=$(get_plugin_differences "$plugin_remote" "$plugin_local" "$config" 2>/dev/null); then
    echo "Plugins: could not compare, the shared plugin list or local plugin files are not valid JSON"
else
    plugin_ask=() plugin_push=() plugin_known=true
    while IFS= read -r line; do
        [[ "$line" == ask$'\t'* ]] && plugin_ask+=("${line#*$'\t'}")
        [[ "$line" == push$'\t'* ]] && plugin_push+=("${line#*$'\t'}")
    done <<< "$plugin_diffs"
    if [[ ${#plugin_ask[@]} -eq 0 && ${#plugin_push[@]} -eq 0 ]]; then
        echo "Plugins: match the shared list"
    else
        [[ ${#plugin_ask[@]} -gt 0 ]] && echo "Plugins: ${#plugin_ask[@]} difference(s) to review (pull asks about them)"
        [[ ${#plugin_push[@]} -gt 0 ]] && echo "Plugins: ${#plugin_push[@]} local change(s) to push"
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

echo ""

# SKILLS AND PLUGINS MENUS

# Returns 0 when this machine, the repo and the remote all match the last
# sync, so a push after a change carries that change and nothing else. The
# remote check compares heads directly, since a failed diff reads as "no changes".
fully_synced() {
    local remote_head=""
    [[ "$fetch_ok" == true ]] && remote_head=$(git -C "$repo_dir" rev-parse FETCH_HEAD 2>/dev/null || true)
    [[ "$fetch_ok" == true && "$local_known" == true && -n "$remote_head" && "$remote_head" == "$last_sync" &&
       ${#local_changed[@]} -eq 0 && ${#remote_changed[@]} -eq 0 ]]
}

# Asks for list numbers like "2" or "1,3" (1..max). Sets _CS_PICKS to them,
# sorted and unique; empty when the answer is empty (quit).
# Args: prompt max
read_number_list() {
    local prompt="$1" max="$2" answer p ok
    local -a picks sorted
    while true; do
        _CS_PICKS=()
        read -r -p "$prompt Number(s) like 2 or 1,3; Enter to go back: " answer || answer=""
        [[ -z "${answer// /}" ]] && return 0
        IFS=', ' read -r -a picks <<< "$answer"
        ok=true
        for p in "${picks[@]}"; do
            [[ -z "$p" ]] && continue
            # No leading zero (bash would read it as octal), at most 4 digits
            if [[ "$p" =~ ^[1-9][0-9]{0,3}$ ]] && (( p <= max )); then
                _in_list "$p" "${_CS_PICKS[@]+"${_CS_PICKS[@]}"}" || _CS_PICKS+=("$p")
            else
                ok=false
            fi
        done
        if [[ "$ok" == true && ${#_CS_PICKS[@]} -gt 0 ]]; then
            # No mapfile: macOS ships bash 3.2
            sorted=()
            while IFS= read -r p; do sorted+=("$p"); done < <(printf '%s\n' "${_CS_PICKS[@]}" | sort -n)
            _CS_PICKS=("${sorted[@]}")
            return 0
        fi
        echo "Please enter numbers from 1 to $max."
    done
}

# Pushes a change just made here; says so when the push did not complete.
# Arg: what (e.g. "deletion")
push_after_change() {
    bash "$0" --push || true
    if [[ "$(load_sync_config | jq -r '.lastSyncCommit // ""')" == "$last_sync" ]]; then
        echo "The push did not complete; the $1 stays here and goes up with your next push."
    fi
}

# Starts the run over, so the status and the menu show what just changed.
# Only Quit ends the run.
restart_menu() {
    echo ""
    if [[ "$verbose" == true ]]; then exec bash "$0" -v; else exec bash "$0"; fi
}

# Lists the synced skills and, when fully in sync, offers to delete some and
# push, then starts over at the main menu.
skills_menu() {
    local synced=() not_synced=() path name why i p confirm target
    local -a chosen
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
        echo ""
        echo "Not part of the sync:"
        for name in "${not_synced[@]}"; do
            case "$name" in
                synced) why="skills from claude.ai (claude.ai keeps them up to date)" ;;
                .trash) why="skills Claude Code moved to its trash" ;;
                *)      why="excluded in ~/.claude-sync/config.json" ;;
            esac
            echo "  $name/  $why"
        done
    fi
    echo ""

    if ! fully_synced; then
        echo "Deleting skills needs this machine fully in sync with the remote (no local or remote changes)."
        echo "Pull or push from the main menu first, then try again."
        return 0
    fi
    [[ ${#synced[@]} -eq 0 ]] && return 0

    read_number_list "Delete which skill(s)?" "${#synced[@]}"
    [[ ${#_CS_PICKS[@]} -eq 0 ]] && { echo "Back to the main menu."; return 0; }
    chosen=()
    for p in "${_CS_PICKS[@]}"; do chosen+=("${synced[$((p - 1))]}"); done
    echo ""
    echo "This deletes from this machine and the repo:"
    for name in "${chosen[@]}"; do echo "  $name"; done
    echo "Other machines remove them on their next pull. The repo history keeps a copy."
    read -r -p "Delete and push? [y/N] " confirm || confirm=N
    [[ "$confirm" =~ ^[Yy] ]] || { echo "Back to the main menu."; return 0; }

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
    push_after_change deletion
    restart_menu
}

# Prints a plugin state label, on a terminal enabled green and disabled red.
# Args: label on_tty (true/false)
paint_state() {
    [[ "$2" == true ]] || { echo "$1"; return 0; }
    case "$1" in
        enabled)  printf '\033[32m%s\033[0m\n' "$1" ;;
        disabled) printf '\033[31m%s\033[0m\n' "$1" ;;
        *)        echo "$1" ;;
    esac
}

# Lists this machine's plugins and, when fully in sync with no plugin
# differences, offers to uninstall, disable or enable some and push the shared
# list. Other machines are asked about the change on their next pull. Starts
# over at the main menu after a change.
plugins_menu() {
    local ids=() todo=() id i p action verb done_word here confirm changed=0 tty=false
    [[ -t 1 ]] && tty=true
    if [[ "$plugin_known" != true ]]; then
        echo "Plugins: the shared plugin list is missing or could not be read; push once to create it."
        return 0
    fi
    # Only well-formed ids: they are passed to the claude CLI
    while IFS= read -r id; do [[ -n "$id" ]] && ids+=("$id"); done \
        < <(jq -r --arg re "$PLUGIN_ID_RE" 'keys[] | select(test($re))' <<< "$plugin_local")
    echo "Plugins on this machine:"
    [[ ${#ids[@]} -eq 0 ]] && echo "  (none)"
    for ((i = 0; i < ${#ids[@]}; i++)); do
        id="${ids[$i]}"
        echo "  [$((i + 1))] $id  (here: $(paint_state "$(_plugin_state_label "$(jq -r --arg id "$id" '.[$id]' <<< "$plugin_local")")" "$tty"), shared: $(paint_state "$(_plugin_state_label "$(jq -r --arg id "$id" '.plugins[$id]' <<< "$plugin_remote")")" "$tty"))"
    done
    echo ""

    if ! fully_synced || [[ ${#plugin_ask[@]} -gt 0 || ${#plugin_push[@]} -gt 0 ]]; then
        echo "Changing plugins here needs this machine fully in sync with the remote (no file or plugin differences)."
        echo "Pull or push from the main menu first, then try again."
        return 0
    fi
    if ! command -v claude &>/dev/null; then
        echo "The claude CLI is not on PATH, so plugins cannot be changed from here."
        return 0
    fi
    [[ ${#ids[@]} -eq 0 ]] && return 0

    read_number_list "Which plugin(s)?" "${#ids[@]}"
    [[ ${#_CS_PICKS[@]} -eq 0 ]] && { echo "Back to the main menu."; return 0; }
    while true; do
        read -r -p "[U]ninstall / [D]isable / [E]nable; Enter to go back: " action || action=""
        action=$(printf '%s' "$action" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
        [[ -z "$action" ]] && { echo "Back to the main menu."; return 0; }
        [[ "$action" == U || "$action" == D || "$action" == E ]] && break
        echo "Please enter U, D or E."
    done
    case "$action" in U) verb=Uninstall done_word=uninstalled ;; D) verb=Disable done_word=disabled ;; E) verb=Enable done_word=enabled ;; esac
    for p in "${_CS_PICKS[@]}"; do
        id="${ids[$((p - 1))]}"
        here=$(jq -r --arg id "$id" '.[$id]' <<< "$plugin_local")
        # Already in the chosen state: nothing to do for those
        if [[ ("$action" == D && "$here" == false) || ("$action" == E && "$here" == true) ]]; then
            echo "Already $done_word: $id"
        else
            todo+=("$id")
        fi
    done
    [[ ${#todo[@]} -eq 0 ]] && { echo "Back to the main menu."; return 0; }
    echo ""
    echo "$verb on this machine and in the shared plugin list:"
    for id in "${todo[@]}"; do echo "  $id"; done
    echo "Other machines are asked about it on their next pull."
    [[ "$action" == U ]] && echo "Uninstall keeps the plugin's data directory."
    read -r -p "$verb and push? [y/N] " confirm || confirm=N
    [[ "$confirm" =~ ^[Yy] ]] || { echo "Back to the main menu."; return 0; }

    # Record the agreed state first, so the push sends exactly this change
    save_plugin_baseline "$claude_dir" "$sync_dir"
    for id in "${todo[@]}"; do
        case "$action" in
            U) _claude_plugin uninstall --scope user --keep-data "$id" && changed=$((changed + 1)) || echo "  $verb of $id failed." ;;
            D) _claude_plugin disable --scope user "$id" && changed=$((changed + 1)) || echo "  $verb of $id failed." ;;
            E) _claude_plugin enable --scope user "$id" && changed=$((changed + 1)) || echo "  $verb of $id failed." ;;
        esac
    done
    [[ $changed -eq 0 ]] && { echo "Nothing changed, so nothing to push."; return 0; }
    push_after_change "plugin change"
    echo "Plugin changes take effect in new Claude Code sessions."
    restart_menu
}

script_dir="$(dirname "$0")"

if [[ "$skills" == true ]]; then skills_menu; echo ""; fi
if [[ "$plugins" == true ]]; then plugins_menu; echo ""; fi

# MENU

# Only what is possible now is offered; the numbers stay fixed so an option
# never changes meaning between runs. Pull and push need the remote. Plugin
# differences count too: pull asks about the shared list's, push sends ours.
can_pull=false can_push=false any_change=false
[[ "$fetch_ok" == true && ( ${#remote_changed[@]} -gt 0 || ${#plugin_ask[@]} -gt 0 ) ]] && can_pull=true
[[ "$fetch_ok" == true && ( ${#local_changed[@]} -gt 0 || ${#plugin_push[@]} -gt 0 ) ]] && can_push=true
[[ ${#remote_changed[@]} -gt 0 || ${#local_changed[@]} -gt 0 || ${#plugin_ask[@]} -gt 0 || ${#plugin_push[@]} -gt 0 ]] && any_change=true
# First sync after setup: nothing to compare against, so either direction is
# offered (pull only when the repo has something), and not both in a row
first_sync=false repo_has_content=false
if [[ "$fetch_ok" == true && -z "$last_sync" ]]; then
    first_sync=true
    git -C "$repo_dir" rev-parse --verify --quiet FETCH_HEAD > /dev/null 2>&1 && repo_has_content=true
    can_pull="$repo_has_content"
    can_push=true
fi
can_both=false
[[ "$can_pull" == true && "$can_push" == true && "$first_sync" == false ]] && can_both=true

# Shown again after a diff or a file list, which can scroll it out of view
while true; do
    if [[ "$has_conflicts" == true ]]; then
        echo "Both local and remote changed:"
        for f in "${conflicts[@]}"; do echo "  $f"; done
        echo ""
    fi
    echo "What next?"
    if [[ "$can_both" == true ]]; then
        if [[ "$has_conflicts" == true ]]; then
            echo "  [1] Pull (merge, local or remote for each conflicting file), then push"
        else
            echo "  [1] Pull, then push"
        fi
    fi
    if [[ "$can_pull" == true ]]; then
        if [[ "$first_sync" == true ]]; then
            echo "  [2] Pull (first sync: replace this machine's synced files with the repo's)"
        elif [[ "$can_push" == true ]]; then
            echo "  [2] Pull only (your local changes are kept for a later push)"
        else
            echo "  [2] Pull"
        fi
    fi
    if [[ "$can_push" == true ]]; then
        if [[ "$first_sync" == true && "$repo_has_content" == true ]]; then
            echo "  [3] Push (first sync: replace the repo's files with this machine's)"
        elif [[ "$first_sync" == true ]]; then
            echo "  [3] Push (first sync: upload this machine's files)"
        elif [[ ${#remote_changed[@]} -gt 0 ]]; then
            echo "  [3] Push only (overwrites the remote's changes made on other machines)"
        elif [[ "$can_pull" == true ]]; then
            echo "  [3] Push only"
        else
            echo "  [3] Push"
        fi
    fi
    [[ "$has_conflicts" == true ]] && echo "  [D] Diff the conflicting files (- remote, + local)"
    [[ "$any_change" == true ]] && echo "  [L] List the changed files"
    echo "  [S] Skills: list them, delete when in sync"
    echo "  [P] Plugins: list them, uninstall, disable or enable when in sync"
    echo "  [Q] Quit (default)"
    # No input left (EOF) means quit
    read -r -p "Choice [Q]: " choice || choice=Q
    choice=$(printf '%s' "$choice" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
    echo ""
    case "$choice" in
        ''|Q) echo "No action taken."; break ;;
        # A failed or cancelled pull or push also comes back to the menu
        1) if [[ "$can_both" == true ]]; then
               { bash "$0" --pull && bash "$0" --push; } || true
               restart_menu
           fi ;;
        2) if [[ "$can_pull" == true ]]; then bash "$0" --pull || true; restart_menu; fi ;;
        3) if [[ "$can_push" == true ]]; then
               # The user picked the option that says it overwrites; otherwise
               # push asks itself when the remote turns out to be ahead
               if [[ ${#remote_changed[@]} -gt 0 ]]; then
                   bash "$0" --push --overwrite || true
               else
                   bash "$0" --push || true
               fi
               restart_menu
           fi ;;
        D) if [[ "$has_conflicts" == true ]]; then
               for f in "${conflicts[@]}"; do show_conflict_diff "$claude_dir" "$repo_dir" "$sync_dir" "$f"; done
               echo ""
               continue
           fi ;;
        L) if [[ "$any_change" == true ]]; then
               for f in "${remote_changed[@]+"${remote_changed[@]}"}"; do echo "  [remote] $f"; done
               for f in "${local_changed[@]+"${local_changed[@]}"}"; do echo "  [local]  $f"; done
               for line in "${plugin_ask[@]+"${plugin_ask[@]}"}" "${plugin_push[@]+"${plugin_push[@]}"}"; do
                   IFS=$'\t' read -r id rv lv <<< "$line"
                   echo "  [plugin] $id: shared $(_plugin_state_label "$rv"), here $(_plugin_state_label "$lv")"
               done
               echo ""
               continue
           fi ;;
        # The submenus start over after a change; otherwise they come back here
        S) skills_menu; echo ""; continue ;;
        P) plugins_menu; echo ""; continue ;;
    esac
    echo "Please choose one of the listed options."
    echo ""
done
