#!/usr/bin/env bash
# _common.sh - Shared functions for claude-sync scripts.
# Source this file at the top of each script:
#   source "$(dirname "$0")/_common.sh"

set -euo pipefail

# OUTPUT STYLE
# Colors only on a terminal, and never when NO_COLOR is set (no-color.org).

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    UI_RESET=$'\033[0m' UI_BOLD=$'\033[1m' UI_DIM=$'\033[2m'
    UI_RED=$'\033[31m' UI_GREEN=$'\033[32m' UI_YELLOW=$'\033[33m' UI_CYAN=$'\033[36m'
else
    UI_RESET='' UI_BOLD='' UI_DIM='' UI_RED='' UI_GREEN='' UI_YELLOW='' UI_CYAN=''
fi

ui_heading() { printf '%s%s%s\n' "$UI_BOLD$UI_CYAN" "$*" "$UI_RESET"; }
ui_ok()      { printf '%s%s%s\n' "$UI_GREEN" "$*" "$UI_RESET"; }
ui_warn()    { printf '%s%s%s\n' "$UI_YELLOW" "$*" "$UI_RESET"; }
ui_note()    { printf '%s%s%s\n' "$UI_DIM" "$*" "$UI_RESET"; }
# Messages for stderr: colored only when stderr itself is a terminal, so a
# redirected log gets plain text
_ui_err_color() { [[ -t 2 && -z "${NO_COLOR:-}" ]]; }
ui_error() {
    if _ui_err_color; then
        printf '\033[1;31mError:\033[0m %s\n' "$*" >&2
    else
        printf 'Error: %s\n' "$*" >&2
    fi
}
ui_warn_err() {
    if _ui_err_color; then printf '\033[33m%s\033[0m\n' "$*" >&2; else printf '%s\n' "$*" >&2; fi
}
# Prints $1 with control characters (C0, DEL, UTF-8 C1) as '?', for names
# from the repo that must not drive the terminal. Display only.
ui_safe() { printf '%s' "$1" | tr '\n' '?' | LC_ALL=C sed $'s/[\001-\037\177]/?/g; s/\302[\200-\237]/?/g'; }
# A menu line: "  [key] text", the text optionally in a color.
# Args: key text [color]
ui_option() { printf '  %s[%s]%s %s%s%s\n' "$UI_BOLD$UI_CYAN" "$1" "$UI_RESET" "${3:-}" "$2" "$UI_RESET"; }
# A "Label : value" status line with a dimmed label.
# Args: label value [color]
ui_field() { printf '%s%s :%s %s%s%s\n' "$UI_DIM" "$1" "$UI_RESET" "${3:-}" "$2" "$UI_RESET"; }

# CONFIG

get_sync_config_path() {
    echo "$HOME/.claude-sync/config.json"
}

# Prints config JSON to stdout, returns 1 if not found.
load_sync_config() {
    local path
    path="$(get_sync_config_path)"
    [[ -f "$path" ]] || return 1
    cat "$path"
}

save_sync_config() {
    local config="$1"
    local path
    path="$(get_sync_config_path)"
    # Never replace the config with anything but a single JSON object
    if ! jq -se 'length == 1 and (.[0] | type == "object")' <<< "$config" >/dev/null 2>&1; then
        ui_error "refusing to write an invalid sync config to $path"
        return 1
    fi
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$config" > "$path"
}

# PATH RESOLUTION

get_claude_dir() {
    echo "$HOME/.claude"
}

get_repo_dir() {
    echo "$HOME/.claude-sync/repo"
}

# SYNC FILTER
# A file syncs only if its .claude-relative path matches an include pattern and
# no exclusion. Include patterns are globs matched against the full relative
# path (`*` spans directories), e.g. 'CLAUDE.md', 'skills/*'.

DEFAULT_INCLUDES=(
    'CLAUDE.md'
    'skills/*'
    'statusline.ps1'
)

# Managed by Claude Code itself; never synced regardless of config.
BUILTIN_EXCLUSIONS=(
    'skills/synced/*'
    'skills/.trash/*'
)

# Sets globals _CS_INCLUDES and _CS_EXCLUSIONS from the config JSON in $1.
load_sync_filter() {
    local config="$1" line
    _CS_INCLUDES=()
    if jq -e 'has("includes") and .includes != null' <<< "$config" >/dev/null; then
        while IFS= read -r line; do
            [[ -n "$line" ]] && _CS_INCLUDES+=("$line")
        done < <(jq -r '.includes[]' <<< "$config")
    else
        _CS_INCLUDES=("${DEFAULT_INCLUDES[@]}")
    fi
    _CS_EXCLUSIONS=("${BUILTIN_EXCLUSIONS[@]}")
    while IFS= read -r line; do
        [[ -n "$line" ]] && _CS_EXCLUSIONS+=("$line")
    done < <(jq -r '.exclusions // [] | .[]' <<< "$config")
}

is_included() {
    local rel_path="$1" pattern
    for pattern in "${_CS_INCLUDES[@]+"${_CS_INCLUDES[@]}"}"; do
        # shellcheck disable=SC2254
        case "$rel_path" in
            $pattern) return 0 ;;
        esac
    done
    return 1
}

# Returns 0 if the .claude-relative path should be synced.
is_synced() {
    local rel_path="$1"
    # Never touch git metadata, even if an include pattern would match it.
    [[ "$rel_path" == .git || "$rel_path" == .git/* ]] && return 1
    # The shared plugin list lives next to the synced files but is not one
    [[ "$rel_path" == "$PLUGINS_FILE" ]] && return 1
    is_included "$rel_path" || return 1
    ! is_excluded "$rel_path" "${_CS_EXCLUSIONS[@]+"${_CS_EXCLUSIONS[@]}"}"
}

# Prints the repo-relative path prefix of sync_dir ("" when syncing the repo root).
get_subdir_prefix() {
    local repo_dir="$1" sync_dir="$2" prefix
    [[ "$sync_dir" == "$repo_dir" ]] && return 0
    prefix="${sync_dir#"$repo_dir/"}"
    printf '%s/' "${prefix%/}"
}

# Prints the .claude-relative path for a repo-relative path; returns 1 if the
# path lies outside the sync subdirectory.
to_claude_rel() {
    local repo_rel="$1" prefix="$2"
    if [[ -z "$prefix" ]]; then
        printf '%s' "$repo_rel"
    elif [[ "$repo_rel" == "$prefix"* ]]; then
        printf '%s' "${repo_rel#"$prefix"}"
    else
        return 1
    fi
}

# Summarizes changed repo-relative paths for a status line: skills by name
# (once each, however many of their files changed), other files by path, e.g.
# "skills: fastapi, react-expert; CLAUDE.md". Long lists end in "+N more".
# Args: prefix path...
format_change_summary() {
    local prefix="$1" p rel name out=""
    shift
    local -a skills=() files=()
    for p in "$@"; do
        rel=$(to_claude_rel "$p" "$prefix") || rel="$p"
        if [[ "$rel" == skills/*/* ]]; then
            name="${rel#skills/}"; name="${name%%/*}"
            _in_list "$name" "${skills[@]+"${skills[@]}"}" || skills+=("$name")
        else
            _in_list "$rel" "${files[@]+"${files[@]}"}" || files+=("$rel")
        fi
    done
    if [[ ${#skills[@]} -gt 0 ]]; then out="skills: $(_join_shortened "${skills[@]}")"; fi
    if [[ ${#files[@]} -gt 0 ]]; then out="${out:+$out; }$(_join_shortened "${files[@]}")"; fi
    printf '%s' "$out"
}

# Joins args with ", ", at most 6 of them, then "+N more".
_join_shortened() {
    local out="$1" i
    for ((i = 2; i <= $# && i <= 6; i++)); do out+=", ${!i}"; done
    (( $# > 6 )) && out+=" +$(( $# - 6 )) more"
    printf '%s' "$out"
}

# Reads repo-relative paths on stdin, prints those whose .claude-relative path is synced.
filter_synced_repo_paths() {
    local prefix="$1" line claude_rel
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        claude_rel=$(to_claude_rel "$line" "$prefix") || continue
        is_synced "$claude_rel" && printf '%s\n' "$line"
    done
    return 0
}

is_excluded() {
    local rel_path="$1"
    shift
    # Remaining args are exclusion patterns.
    local pattern seg
    for pattern in "$@"; do
        if [[ "$pattern" == */* ]]; then
            # Pattern contains slash - match against full path.
            # shellcheck disable=SC2254
            case "$rel_path" in
                $pattern) return 0 ;;
            esac
        else
            # Match against each path segment individually.
            local -a segs
            IFS='/' read -ra segs <<< "$rel_path"
            for seg in "${segs[@]+"${segs[@]}"}"; do
                # shellcheck disable=SC2254
                case "$seg" in
                    $pattern) return 0 ;;
                esac
            done
        fi
    done
    return 1
}

# FILE SYNC

# Copies files from claude_dir to repo_dir, printing each relative path to stdout.
copy_claude_to_repo() {
    local claude_dir="$1"
    local repo_dir="$2"

    [[ -d "$claude_dir" ]] || return 0

    while IFS= read -r -d '' full_path; do
        local rel_path="${full_path#"$claude_dir/"}"
        is_synced "$rel_path" || continue
        local dest="$repo_dir/$rel_path"
        mkdir -p "$(dirname "$dest")"
        cp -f "$full_path" "$dest"
        echo "$rel_path"
    done < <(find "$claude_dir" -type f -print0)
}

# Returns 0 if $1 equals any of the remaining args.
_in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# Copies files from repo_dir to claude_dir, printing each relative path to stdout.
# Extra args: .claude-relative paths to leave alone (conflicts kept or merged).
copy_repo_to_claude() {
    local repo_dir="$1"
    local claude_dir="$2"
    shift 2

    while IFS= read -r -d '' full_path; do
        local rel_path="${full_path#"$repo_dir/"}"
        is_synced "$rel_path" || continue
        _in_list "$rel_path" "$@" && continue
        local dest="$claude_dir/$rel_path"
        mkdir -p "$(dirname "$dest")"
        cp -f "$full_path" "$dest"
        echo "$rel_path"
    done < <(find "$repo_dir" -type f -print0)
}

# Removes files in repo_dir that no longer exist in claude_dir, printing each path.
remove_stale_repo_files() {
    local repo_dir="$1"
    local claude_dir="$2"

    while IFS= read -r -d '' full_path; do
        local rel_path="${full_path#"$repo_dir/"}"
        is_synced "$rel_path" || continue
        if [[ ! -f "$claude_dir/$rel_path" ]]; then
            rm -f "$full_path"
            echo "$rel_path"
        fi
    done < <(find "$repo_dir" -type f -print0)
}

# Removes files in claude_dir that no longer exist in sync_dir, printing each path.
# Extra args: .claude-relative paths to leave alone (conflicts kept or merged).
remove_stale_claude_files() {
    local claude_dir="$1"
    local sync_dir="$2"
    shift 2

    while IFS= read -r -d '' full_path; do
        local rel_path="${full_path#"$claude_dir/"}"
        is_synced "$rel_path" || continue
        _in_list "$rel_path" "$@" && continue
        if [[ ! -f "$sync_dir/$rel_path" ]]; then
            rm -f "$full_path"
            echo "$rel_path"
        fi
    done < <(find "$claude_dir" -type f -print0)
}

# CONFLICT DETECTION

# Prints changed file paths to stdout, one per line.
# Temporarily copies .claude into the repo working tree to let git detect changes,
# then always restores the working tree before returning.
get_local_changed_files() {
    local claude_dir="$1"
    local repo_dir="$2"
    local sync_dir="$3"
    local commit_hash="$4"

    local subdir_prefix
    subdir_prefix=$(get_subdir_prefix "$repo_dir" "$sync_dir")

    # Inner subshell so the EXIT trap is always scoped here, even if called directly.
    (
        # Restore the working tree, including removing untracked copies, so a
        # later push's `git add -A` cannot pick them up.
        trap 'git -C "$repo_dir" checkout -- . 2>/dev/null || true; git -C "$repo_dir" clean -fdq -e /.gitattributes -- "$sync_dir" 2>/dev/null || true' EXIT

        copy_claude_to_repo "$claude_dir" "$sync_dir" > /dev/null

        local -a changed=()
        local line

        local diff_out
        # A failed diff (e.g. the commit is missing) must not read as "no changes"
        diff_out=$(git -C "$repo_dir" diff --name-only "$commit_hash" 2>/dev/null) || exit 1
        local untracked_out
        untracked_out=$(git -C "$repo_dir" ls-files --others --exclude-standard 2>/dev/null) || true
        local at_commit_out at_commit_ok=true
        at_commit_out=$(git -C "$repo_dir" ls-tree -r --name-only "$commit_hash" 2>/dev/null) || at_commit_ok=false
        local repo_rel claude_rel
        while IFS= read -r line; do
            # Gone locally and absent at commit_hash: unchanged since the last
            # sync, only left in the work tree by a newer HEAD (e.g. a push that failed)
            if [[ "$at_commit_ok" == true ]] && claude_rel=$(to_claude_rel "$line" "$subdir_prefix") &&
               [[ ! -f "$claude_dir/$claude_rel" ]] && ! grep -Fxq -- "$line" <<< "$at_commit_out"; then
                continue
            fi
            changed+=("$line")
        done < <(printf '%s\n%s\n' "$diff_out" "$untracked_out" | filter_synced_repo_paths "$subdir_prefix")

        # Also detect files deleted locally (present at commit but missing in .claude).
        while IFS= read -r repo_rel; do
            [[ -z "$repo_rel" ]] && continue
            claude_rel=$(to_claude_rel "$repo_rel" "$subdir_prefix") || continue
            is_synced "$claude_rel" || continue

            if [[ ! -f "$claude_dir/$claude_rel" ]]; then
                local found=0 c
                for c in "${changed[@]+"${changed[@]}"}"; do
                    [[ "$c" == "$repo_rel" ]] && { found=1; break; }
                done
                [[ $found -eq 0 ]] && changed+=("$repo_rel")
            fi
        done <<< "$at_commit_out"

        printf '%s\n' "${changed[@]+"${changed[@]}"}"
    )
}

# Prints synced file paths changed on the remote since commit_hash, one per line.
get_remote_changed_files() {
    local repo_dir="$1"
    local sync_dir="$2"
    local commit_hash="${3:-}"

    [[ -z "$commit_hash" ]] && return 0

    local remote_head
    remote_head=$(git -C "$repo_dir" rev-parse FETCH_HEAD 2>/dev/null) || return 0
    remote_head="${remote_head// /}"
    [[ "$remote_head" == "$commit_hash" ]] && return 0

    local diff_out
    diff_out=$(git -C "$repo_dir" diff --name-only "$commit_hash" "$remote_head" 2>/dev/null) || true
    printf '%s\n' "$diff_out" | filter_synced_repo_paths "$(get_subdir_prefix "$repo_dir" "$sync_dir")"
}

# Sets globals (all prefixed _CS_):
#   _CS_HAS_CONFLICT   - "true" or "false"
#   _CS_LOCAL_CHANGED  - array of locally changed file paths
#   _CS_REMOTE_CHANGED - array of remotely changed file paths
#   _CS_CONFLICT_FILES - array of files changed in both
test_conflict_exists() {
    local claude_dir="$1"
    local repo_dir="$2"
    local sync_dir="$3"
    local commit_hash="$4"

    _CS_LOCAL_CHANGED=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && _CS_LOCAL_CHANGED+=("$line")
    done < <(get_local_changed_files "$claude_dir" "$repo_dir" "$sync_dir" "$commit_hash")

    _CS_REMOTE_CHANGED=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && _CS_REMOTE_CHANGED+=("$line")
    done < <(get_remote_changed_files "$repo_dir" "$sync_dir" "$commit_hash")

    _CS_CONFLICT_FILES=()
    _CS_HAS_CONFLICT=false
    local lf rf
    for lf in "${_CS_LOCAL_CHANGED[@]+"${_CS_LOCAL_CHANGED[@]}"}"; do
        for rf in "${_CS_REMOTE_CHANGED[@]+"${_CS_REMOTE_CHANGED[@]}"}"; do
            if [[ "$lf" == "$rf" ]]; then
                _CS_CONFLICT_FILES+=("$lf")
                _CS_HAS_CONFLICT=true
                break
            fi
        done
    done
}

# GIT HELPERS

invoke_git() {
    local repo_dir="$1"
    shift
    local output
    if ! output=$(git -C "$repo_dir" "$@" 2>&1); then
        printf 'git %s failed:\n%s\n' "$*" "$output" >&2
        return 1
    fi
    echo "$output"
}

get_repo_current_commit() {
    local repo_dir="$1"
    invoke_git "$repo_dir" rev-parse HEAD
}

get_remote_head_commit() {
    local repo_dir="$1"
    invoke_git "$repo_dir" rev-parse FETCH_HEAD
}

# PREREQUISITE CHECKS

_install_hint() {
    local tool="$1"
    local os
    os="$(uname -s)"

    case "$tool" in
        git)
            echo "  Install git:" >&2
            if [[ "$os" == Darwin ]]; then
                echo "    macOS (Homebrew) : brew install git" >&2
                echo "    macOS (Xcode)    : xcode-select --install" >&2
            else
                _linux_pkg_hint "git" "git" "git"
            fi
            echo "    Download         : https://git-scm.com/downloads" >&2
            ;;
        gh)
            echo "  Install GitHub CLI (gh):" >&2
            if [[ "$os" == Darwin ]]; then
                echo "    macOS (Homebrew) : brew install gh" >&2
            else
                _linux_pkg_hint "gh" "gh" "github-cli"
                echo "    Linux (manual)   : https://github.com/cli/cli/blob/trunk/docs/install_linux.md" >&2
            fi
            echo "    Download         : https://cli.github.com/" >&2
            ;;
        jq)
            echo "  Install jq:" >&2
            if [[ "$os" == Darwin ]]; then
                echo "    macOS (Homebrew) : brew install jq" >&2
            else
                _linux_pkg_hint "jq" "jq" "jq"
            fi
            echo "    Download         : https://jqlang.github.io/jq/download/" >&2
            ;;
    esac
}

# Prints distro-appropriate package manager commands for a package.
# Args: apt_pkg dnf_pkg pacman_pkg
_linux_pkg_hint() {
    local apt_pkg="$1" dnf_pkg="$2" pacman_pkg="$3"
    # Detect distro from /etc/os-release if available.
    local distro_id=""
    if [[ -f /etc/os-release ]]; then
        distro_id=$(. /etc/os-release && echo "${ID_LIKE:-$ID}" | tr '[:upper:]' '[:lower:]')
    fi
    case "$distro_id" in
        *debian*|*ubuntu*)
            echo "    Debian/Ubuntu    : sudo apt install $apt_pkg" >&2 ;;
        *fedora*|*rhel*|*centos*)
            echo "    Fedora/RHEL      : sudo dnf install $dnf_pkg" >&2 ;;
        *arch*)
            echo "    Arch             : sudo pacman -S $pacman_pkg" >&2 ;;
        *)
            # Unknown or no /etc/os-release - show all three.
            echo "    Debian/Ubuntu    : sudo apt install $apt_pkg" >&2
            echo "    Fedora/RHEL      : sudo dnf install $dnf_pkg" >&2
            echo "    Arch             : sudo pacman -S $pacman_pkg" >&2
            ;;
    esac
}

assert_git_available() {
    if ! command -v git &>/dev/null; then
        ui_error "git is not installed or not on PATH."
        echo "" >&2
        _install_hint git
        exit 1
    fi
}

assert_gh_available() {
    if ! command -v gh &>/dev/null; then
        ui_error "GitHub CLI (gh) is not installed or not on PATH."
        echo "" >&2
        _install_hint gh
        exit 1
    fi
}

assert_gh_authenticated() {
    # Empty stdin: a check must not swallow input typed ahead for the next
    # prompt (in WSL, gh may run the Windows gh.exe, which reads the terminal)
    if ! gh auth status </dev/null &>/dev/null; then
        ui_error "GitHub CLI is not authenticated. Run: gh auth login"
        exit 1
    fi
}

assert_jq_available() {
    if ! command -v jq &>/dev/null; then
        ui_error "jq is not installed or not on PATH."
        echo "" >&2
        _install_hint jq
        exit 1
    fi
    # IN and $ARGS need jq 1.6
    if ! jq -n 'IN(1; 1) and ($ARGS | type == "object")' >/dev/null 2>&1; then
        ui_error "jq 1.6 or newer is required (found $(jq --version 2>&1))."
        exit 1
    fi
}

# USER PROMPTS

# Returns 0 (true) or 1 (false). Always reads from /dev/tty.
confirm_prompt() {
    local message="$1"
    local default="${2:-false}"
    local hint response
    [[ "$default" == true ]] && hint="[Y/n]" || hint="[y/N]"
    read -r -p "$message $hint " response </dev/tty
    if [[ -z "$response" ]]; then
        [[ "$default" == true ]] && return 0 || return 1
    fi
    [[ "$response" =~ ^[Yy] ]]
}

# Prints the remote (-) vs local (+) diff of one repo-relative file to /dev/tty,
# or with base set to the last sync commit, what changed locally since then.
# The local copy is placed in the repo working tree so .gitattributes
# normalization applies, then the working tree is restored.
# Args: claude_dir repo_dir sync_dir repo_rel [base]
show_conflict_diff() {
    local claude_dir="$1" repo_dir="$2" sync_dir="$3" repo_rel="$4" base="${5:-FETCH_HEAD}" claude_rel label
    claude_rel=$(to_claude_rel "$repo_rel" "$(get_subdir_prefix "$repo_dir" "$sync_dir")") || return 0
    if [[ "$base" == FETCH_HEAD ]]; then label="- remote, + local"; else label="- last sync, + local"; fi
    (
        # Literal pathspecs throughout: names can come from the remote, so no glob or :(magic)
        trap 'git --literal-pathspecs -C "$repo_dir" reset -q -- "$repo_rel" 2>/dev/null || true; git --literal-pathspecs -C "$repo_dir" checkout -- "$repo_rel" 2>/dev/null || true; git --literal-pathspecs -C "$repo_dir" clean -fq -- "$repo_rel" 2>/dev/null || true' EXIT
        if [[ -f "$claude_dir/$claude_rel" ]]; then
            mkdir -p "$(dirname "$repo_dir/$repo_rel")"
            cp "$claude_dir/$claude_rel" "$repo_dir/$repo_rel"
            # Intent-to-add so a file that is new on both sides still shows in the diff
            git --literal-pathspecs -C "$repo_dir" -c core.safecrlf=false add -N -- "$repo_rel" 2>/dev/null || true
        else
            rm -f "$repo_dir/$repo_rel"
        fi
        printf '\n%sDiff of %s%s (%s):\n' "$UI_BOLD$UI_CYAN" "$repo_rel" "$UI_RESET" "$label"
        git --literal-pathspecs -C "$repo_dir" -c core.safecrlf=false --no-pager diff --no-color "$base" -- "$repo_rel" \
            | print_safe_diff || true
    ) >/dev/tty
}

# Colours the diff on stdin. File content is untrusted: control characters
# (C0, DEL, UTF-8 C1) become '?' so escape sequences cannot drive the
# terminal, then colour is added here.
print_safe_diff() {
    LC_ALL=C sed $'s/\r$//; s/[\001-\010\013-\037\177]/?/g; s/\302[\200-\237]/?/g' \
        | awk -v e=$'\033' '
            /^diff --git/ { h = 1 }
            h && /^@@/    { h = 0 }
            { c = "" }
            h             { c = "1" }
            !h && /^@@/   { c = "36" }
            !h && /^-/    { c = "31" }
            !h && /^\+/   { c = "32" }
            c != ""       { print e "[" c "m" $0 e "[0m"; next }
            { print }'
}

# Prints what the remote changed since the last sync: the diff of base_commit
# (- last sync) vs FETCH_HEAD (+ remote) for each repo-relative file.
# Args: repo_dir base_commit repo_rel...
show_remote_diff() {
    local repo_dir="$1" base_commit="$2" f
    shift 2
    {
        printf '\n%sRemote changes since the last sync%s (- last sync, + remote):\n' "$UI_BOLD$UI_CYAN" "$UI_RESET"
        for f in "$@"; do
            # Literal pathspecs: names come from the remote, so no glob or :(magic)
            git --literal-pathspecs -C "$repo_dir" --no-pager diff --no-color "$base_commit" FETCH_HEAD -- "$f" \
                | print_safe_diff || true
        done
    } >/dev/tty
}

# Three-way merges one conflicting repo-relative file (base = base_commit,
# remote = FETCH_HEAD, local = .claude) into tmp_dir/merged/<repo_rel>. Base and
# remote are checked out with the repo's filters, so line endings match what
# pull copies. Returns 0 on a clean merge, else prints why not and returns 1.
# Args: claude_dir repo_dir sync_dir repo_rel base_commit tmp_dir
merge_conflict_file() {
    local claude_dir="$1" repo_dir="$2" sync_dir="$3" repo_rel="$4" base_commit="$5" tmp_dir="$6"
    local claude_rel rc=0
    claude_rel=$(to_claude_rel "$repo_rel" "$(get_subdir_prefix "$repo_dir" "$sync_dir")") || return 1
    if [[ ! -f "$claude_dir/$claude_rel" ]]; then
        echo "deleted locally"
        return 1
    fi
    mkdir -p "$tmp_dir/base" "$tmp_dir/remote" "$tmp_dir/merged"
    if ! git -C "$repo_dir" --work-tree="$tmp_dir/remote" restore --source=FETCH_HEAD -- "$repo_rel" 2>/dev/null; then
        echo "deleted remotely"
        return 1
    fi
    if ! git -C "$repo_dir" --work-tree="$tmp_dir/base" restore --source="$base_commit" -- "$repo_rel" 2>/dev/null; then
        # New on both sides: merge against an empty base
        mkdir -p "$(dirname "$tmp_dir/base/$repo_rel")"
        : > "$tmp_dir/base/$repo_rel"
    fi
    mkdir -p "$(dirname "$tmp_dir/merged/$repo_rel")"
    local merged="$tmp_dir/merged/$repo_rel" crlf=false f
    cp "$claude_dir/$claude_rel" "$merged"
    # Merge with LF endings so a CRLF vs LF difference is not a conflict, then
    # give the result CRLF again if the local copy used it
    LC_ALL=C grep -q $'\r$' "$merged" && crlf=true
    for f in "$tmp_dir/base/$repo_rel" "$tmp_dir/remote/$repo_rel" "$merged"; do
        LC_ALL=C sed $'s/\r$//' "$f" > "$f.lf" && mv -f "$f.lf" "$f"
    done
    git merge-file -q "$merged" "$tmp_dir/base/$repo_rel" "$tmp_dir/remote/$repo_rel" 2>/dev/null || rc=$?
    if [[ $rc -eq 0 ]]; then
        if [[ "$crlf" == true ]]; then
            # A last line without a newline gets no CR either
            if [[ -n "$(tail -c 1 "$merged")" ]]; then
                LC_ALL=C sed $'$!s/$/\r/' "$merged" > "$merged.crlf"
            else
                LC_ALL=C sed $'s/$/\r/' "$merged" > "$merged.crlf"
            fi
            mv -f "$merged.crlf" "$merged"
        fi
        return 0
    elif [[ $rc -lt 128 ]]; then
        echo "both sides changed the same lines"
    else
        echo "binary or unreadable file"
    fi
    return 1
}

# Asks file by file how to resolve each conflict. All prompts use /dev/tty.
# Sets globals (.claude-relative paths):
#   _CS_KEEP        - conflicts resolved as local or merged (pull leaves them alone)
#   _CS_MERGED_FROM - merged copies, written over _CS_MERGED_TO after the pull
#   _CS_MERGED_TO
# Args: claude_dir repo_dir sync_dir base_commit tmp_dir conflict_file...
resolve_conflict_files() {
    local claude_dir="$1" repo_dir="$2" sync_dir="$3" base_commit="$4" tmp_dir="$5"
    shift 5
    local prefix i=1 repo_rel claude_rel response reason
    prefix=$(get_subdir_prefix "$repo_dir" "$sync_dir")
    _CS_KEEP=()
    _CS_MERGED_FROM=()
    _CS_MERGED_TO=()
    printf '\n%sCONFLICT: %d file(s) changed both locally and remotely.%s\n' "$UI_BOLD$UI_RED" "$#" "$UI_RESET" >/dev/tty
    for repo_rel in "$@"; do
        claude_rel=$(to_claude_rel "$repo_rel" "$prefix") || continue
        printf '\n%s[%d/%d]%s %s\n' "$UI_BOLD$UI_CYAN" "$i" "$#" "$UI_RESET" "$repo_rel" >/dev/tty
        i=$((i + 1))
        while true; do
            # No input left (EOF): stop rather than loop forever
            if ! read -r -p "[M]erge / [L]ocal / [R]emote / [D]iff " response </dev/tty; then
                ui_warn_err "No input for conflict resolution; nothing was changed."
                exit 1
            fi
            if [[ "$response" =~ ^[Ll] ]]; then
                _CS_KEEP+=("$claude_rel")
                break
            elif [[ "$response" =~ ^[Rr] ]]; then
                break
            elif [[ "$response" =~ ^[Dd] ]]; then
                show_conflict_diff "$claude_dir" "$repo_dir" "$sync_dir" "$repo_rel"
                # Name the file again: a long diff scrolls the header away
                printf '\n%s[%d/%d]%s %s\n' "$UI_BOLD$UI_CYAN" "$((i - 1))" "$#" "$UI_RESET" "$repo_rel" >/dev/tty
            elif [[ "$response" =~ ^[Mm] ]]; then
                if reason=$(merge_conflict_file "$claude_dir" "$repo_dir" "$sync_dir" "$repo_rel" "$base_commit" "$tmp_dir"); then
                    ui_ok 'Merged cleanly.' >/dev/tty
                    _CS_KEEP+=("$claude_rel")
                    _CS_MERGED_FROM+=("$tmp_dir/merged/$repo_rel")
                    _CS_MERGED_TO+=("$claude_rel")
                    break
                fi
                ui_warn "Cannot merge automatically ($reason). Choose L or R." >/dev/tty
            else
                printf 'Please enter M, L, R or D.\n' >/dev/tty
            fi
        done
    done
}

# SCRIPT UPDATE CHECK

# Fast-forwards the scripts' own git checkout when it is behind its upstream.
# Returns 0 when it was updated, so the caller restarts, and 1 otherwise. Only
# tells the user (on stderr) when it cannot fast-forward (local commits, or
# local edits in the way). Silent when git is missing, the scripts are not a git
# checkout, there is no upstream, or the fetch fails or takes over 5 seconds
# (offline, dropped packets), so it can never block a sync.
update_sync_scripts() {
    local script_dir="$1" ssh_cmd pid i counts ahead behind edits clean=false
    command -v git &>/dev/null || return 1
    # Only check a checkout that actually tracks these scripts
    git -C "$script_dir" ls-files --error-unmatch _common.sh &>/dev/null || return 1
    # Never prompt for credentials, passphrases or host keys just for an update check
    ssh_cmd="${GIT_SSH_COMMAND:-}"
    if [[ -z "$ssh_cmd" ]] && ! git -C "$script_dir" config core.sshCommand &>/dev/null; then
        ssh_cmd='ssh -o BatchMode=yes -o ConnectTimeout=5'
    fi
    (
        export GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never
        if [[ -n "$ssh_cmd" ]]; then export GIT_SSH_COMMAND="$ssh_cmd"; fi
        exec git -C "$script_dir" fetch --quiet
    ) </dev/null &>/dev/null &
    pid=$!
    # Hard 5 second cap, since git has no connect timeout of its own (and
    # macOS has no timeout(1)).
    # ponytail: kills git only; a stuck child helper exits on its own timeout
    for ((i = 0; i < 50; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 1
    fi
    wait "$pid" 2>/dev/null || return 1
    counts=$(git -C "$script_dir" rev-list --left-right --count 'HEAD...@{upstream}' 2>/dev/null) || return 1
    read -r ahead behind <<< "$counts" || return 1
    [[ "$ahead" =~ ^[0-9]+$ && "$behind" =~ ^[0-9]+$ ]] || return 1
    (( behind > 0 )) || return 1
    local y='' r=''
    _ui_err_color && { y=$'\033[33m'; r=$'\033[0m'; }
    # status hides edits to assume-unchanged files (lowercase in ls-files -v)
    if edits=$(git -C "$script_dir" status --porcelain --untracked-files=no 2>/dev/null) && [[ -z "$edits" ]] &&
        edits=$(git -C "$script_dir" ls-files -v -- ':/' 2>/dev/null) && ! LC_ALL=C grep -q '^[a-z]' <<< "$edits"; then
        clean=true
    fi
    if (( ahead > 0 )); then
        printf '%sScript updates available:%s %s new commit(s) upstream, but your checkout also has %s local commit(s).\n  Merge or rebase in "%s" to update.\n\n' \
            "$y" "$r" "$behind" "$ahead" "$script_dir" >&2
    elif git -C "$script_dir" merge --ff-only --quiet '@{upstream}' </dev/null &>/dev/null; then
        printf 'Scripts updated (%s new commit(s)). Restarting...\n\n' "$behind" >&2
        return 0
    else
        # A file locked by another program can stop git halfway: put the old
        # versions back, but never over the user's own edits
        if [[ "$clean" == true ]]; then git -C "$script_dir" checkout --quiet -- ':/' &>/dev/null || true; fi
        printf '%sScript updates available:%s %s new commit(s) upstream, but updating failed. To see why, run:\n  git -C "%s" pull --ff-only\n\n' \
            "$y" "$r" "$behind" "$script_dir" >&2
    fi
    return 1
}

# PLUGIN SYNC
# The shared plugin list is <sync_dir>/plugins.json:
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
# Mirrored in _common.ps1; keep the two in step.

PLUGINS_FILE='plugins.json'
# Leading alphanumeric so an id or source can never be read as a CLI option.
# \A and \z: jq's regex engine treats ^ and $ as line anchors.
PLUGIN_ID_RE='\A[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9._-]*\z'
GITHUB_REPO_RE='^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$'
# Printable ASCII only (matched under LC_ALL=C), so a source shown in the
# confirm prompt cannot carry escape sequences or invisible Unicode.
GIT_URL_RE='^(https://|git@)[!-~]+$'
# The same two for jq
GITHUB_REPO_JQ_RE='\A[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+\z'
GIT_URL_JQ_RE='\A(https://|git@)[!-~]+\z'

# Shared jq helpers. one: input read with -s must be exactly one JSON value
# (several concatenated documents are an error, not a list).
# obj: anything that is not an object becomes {}.
# ignored: the pluginIgnore list. baseline: pluginBaseline, or on a machine
# that has none yet, its local state for ids already in the shared list, so a
# first push adds what is new without overwriting other machines' entries.
# off: a pair that needs no action because the plugin is off on both sides.
PLUGIN_JQ_DEFS='
def one: if length == 1 then .[0] else error("expected one JSON value") end;
def obj: if type == "object" then . else {} end;
def ignored($cfg): $cfg.pluginIgnore | if type == "array" then map(select(type == "string")) else [] end;
def baseline($cfg; $local; $remote):
    if ($cfg | has("pluginBaseline"))
    then ($cfg.pluginBaseline | obj | with_entries(select(.value | type == "boolean")))
    else ($local | with_entries(select(.key as $k | $remote.plugins | has($k)))) end;
def off: . == [false, null] or . == [null, false];
# shareable: a marketplace source another machine can add (a GitHub repo or a
# git/https URL); a local directory or file exists on one machine only.
# shared($mk): drops plugins whose marketplace in $mk is not shareable.
def shareable($gh; $git): type == "object" and (
    if .source == "github" then .repo elif .source == "git" or .source == "url" then .url else null end
    | type == "string" and (test($gh) or test($git)));
def shared($mk; $gh; $git): with_entries(select(
    (.key | sub("^[^@]*@"; "")) as $m | ($mk | has($m) | not) or ($mk[$m] | shareable($gh; $git))));
# localonly($lo): the plugin id comes from one of the marketplaces named in $lo.
def localonly($lo): sub("^[^@]*@"; "") as $m | any($lo[]; . == $m);
'

# Prints the file, or {} when it is missing or blank.
_read_json_or_empty() {
    if [[ -f "$1" ]] && grep -q '[^[:space:]]' "$1"; then cat "$1"; else echo '{}'; fi
}

# Prints this machine's user-scope plugins as {"id": true|false}, leaving out
# plugins from local marketplaces, which are never synced.
get_local_plugins() {
    local claude_dir="$1" inst set mk
    inst=$(_read_json_or_empty "$claude_dir/plugins/installed_plugins.json")
    set=$(_read_json_or_empty "$claude_dir/settings.json")
    mk=$(get_local_marketplaces "$claude_dir") || return 1
    jq -n -S --argjson inst "$inst" --argjson set "$set" --argjson mk "$mk" \
        --arg gh "$GITHUB_REPO_JQ_RE" --arg git "$GIT_URL_JQ_RE" "$PLUGIN_JQ_DEFS"'
        ($set | obj | .enabledPlugins | obj) as $en
        | $inst | obj | .plugins | obj
        | with_entries(
            select(.value | type == "array" and any(.[]; type == "object" and .scope == "user"))
            | .value = ($en[.key] == true))
        | shared($mk; $gh; $git)'
}

# Prints this machine's known marketplaces as {"name": <source>}.
get_local_marketplaces() {
    local claude_dir="$1"
    jq -s -S "$PLUGIN_JQ_DEFS"'one | obj | map_values(obj | .source) | with_entries(select(.value | type == "object"))' \
        <<< "$(_read_json_or_empty "$claude_dir/plugins/known_marketplaces.json")"
}

# Reads plugins.json text on stdin, prints it keeping only well-formed entries.
# Local marketplaces (from a list an older version pushed) and their plugins
# are dropped.
normalize_plugin_list() {
    jq -s -S --arg re "$PLUGIN_ID_RE" --arg gh "$GITHUB_REPO_JQ_RE" --arg git "$GIT_URL_JQ_RE" "$PLUGIN_JQ_DEFS"'
        one | obj | (.marketplaces | obj | with_entries(select(.value | type == "object"))) as $mk | {
        plugins: (.plugins | obj | with_entries(select((.key | test($re)) and (.value | type == "boolean")))
            | shared($mk; $gh; $git)),
        marketplaces: ($mk | with_entries(select(.value | shareable($gh; $git))))
    }'
}

read_repo_plugin_list() {
    _read_json_or_empty "$1/$PLUGINS_FILE" | normalize_plugin_list
}

# Prints the names of this machine's local marketplaces as a JSON array.
get_local_only_marketplaces() {
    get_local_marketplaces "$1" | jq -c --arg gh "$GITHUB_REPO_JQ_RE" --arg git "$GIT_URL_JQ_RE" "$PLUGIN_JQ_DEFS"'
        with_entries(select(.value | shareable($gh; $git) | not)) | keys'
}

# Sets globals _CS_REMOTE_PLUGINS, _CS_LOCAL_PLUGINS, and _CS_LOCAL_ONLY. Returns
# 1, with a warning, when any cannot be read (e.g. invalid JSON), so callers
# skip the plugin step instead of aborting the sync or writing a broken list.
_load_plugin_state() {
    local claude_dir="$1" sync_dir="$2"
    if _CS_REMOTE_PLUGINS=$(read_repo_plugin_list "$sync_dir" 2>/dev/null) &&
        _CS_LOCAL_PLUGINS=$(get_local_plugins "$claude_dir" 2>/dev/null) &&
        _CS_LOCAL_ONLY=$(get_local_only_marketplaces "$claude_dir" 2>/dev/null); then
        return 0
    fi
    ui_warn_err "Warning: plugin sync skipped, $sync_dir/$PLUGINS_FILE or this machine's plugin files are not valid JSON."
    return 1
}

# Prints "kind<TAB>id<TAB>remote<TAB>local" for each plugin whose state here
# differs from the remote list (states: true, false, null). kind is "push" when
# only this machine changed it since the baseline (the next push sends it),
# "ask" otherwise. Ignored ids are skipped, and so are plugins that are off on
# both sides (disabled on one, not installed on the other), and plugins from
# a marketplace that is local on this machine (local_only, a JSON array of
# names). Without a baseline (first plugin sync on this machine) every
# difference is "ask".
get_plugin_differences() {
    local remote="$1" local_plugins="$2" config="$3" local_only="$4"
    jq -nr --arg re "$PLUGIN_ID_RE" --argjson remote "$remote" --argjson lo "$local_only" \
        --argjson local "$local_plugins" --argjson cfg "$config" "$PLUGIN_JQ_DEFS"'
        ignored($cfg) as $ign | ($cfg | has("pluginBaseline")) as $hasBase
        | baseline($cfg; $local; $remote) as $base | $remote.plugins as $rp
        | ($rp + $local) | keys[] | select(test($re) and (IN($ign[]) | not) and (localonly($lo) | not))
        | [., $rp[.], $local[.], $base[.]] | select(.[1] != .[2] and (.[1:3] | off | not))
        | [(if $hasBase and .[1] == .[3] then "push" else "ask" end)] + .[0:3]
        | map(tostring) | join("\t")'
}

# Prints the plugins.json a push writes: the remote list with this machine's
# changes since the baseline applied, plus the marketplaces those plugins need.
# Shared entries from a marketplace that is local here are left as they are,
# and local marketplaces are never added.
build_pushed_plugin_list() {
    local remote="$1" local_plugins="$2" marketplaces="$3" config="$4"
    jq -n -S --arg re "$PLUGIN_ID_RE" --argjson remote "$remote" \
        --arg gh "$GITHUB_REPO_JQ_RE" --arg git "$GIT_URL_JQ_RE" \
        --argjson local "$local_plugins" --argjson mk "$marketplaces" --argjson cfg "$config" "$PLUGIN_JQ_DEFS"'
        baseline($cfg; $local; $remote) as $base | ignored($cfg) as $ign
        | ($mk | with_entries(select(.value | shareable($gh; $git)))) as $smk
        | ($mk | keys - ($smk | keys)) as $lo
        | reduce (($local + $base) | keys[] | select(test($re) and (IN($ign[]) | not) and (localonly($lo) | not))) as $id
            ($remote.plugins;
             if $local[$id] == $base[$id] then .
             elif $local[$id] == null then del(.[$id])
             else .[$id] = $local[$id] end)
        | . as $p
        | {plugins: $p,
           marketplaces: (($smk + $remote.marketplaces)
               | with_entries(select(.key as $m | $p | keys | any(endswith("@" + $m)))))}'
}

# Prints config with pluginBaseline updated: an id where this machine now
# matches the remote takes that state, the rest keep their old baseline. An
# ignored id records this machine's state, so removing it from pluginIgnore
# later does not turn it into a local change that a push would send.
update_plugin_baseline() {
    local config="$1" remote="$2" local_plugins="$3"
    jq --argjson remote "$remote" --argjson local "$local_plugins" "$PLUGIN_JQ_DEFS"'
        . as $cfg | baseline($cfg; $local; $remote) as $base | ignored($cfg) as $ign
        | .pluginBaseline = reduce (($base + $local + $remote.plugins) | keys[]) as $id
            ($base;
             if ($id | IN($ign[])) or $local[$id] == $remote.plugins[$id] then
                 (if $local[$id] == null then del(.[$id]) else .[$id] = $local[$id] end)
             else . end)' <<< "$config"
}

# Push: writes plugins.json into sync_dir when the shared list changes.
write_plugin_list() {
    local claude_dir="$1" sync_dir="$2" config="$3" new
    _load_plugin_state "$claude_dir" "$sync_dir" || return 0
    new=$(build_pushed_plugin_list "$_CS_REMOTE_PLUGINS" "$_CS_LOCAL_PLUGINS" \
        "$(get_local_marketplaces "$claude_dir" 2>/dev/null || echo '{}')" "$config")
    [[ "$new" == "$_CS_REMOTE_PLUGINS" && -f "$sync_dir/$PLUGINS_FILE" ]] && return 0
    mkdir -p "$sync_dir"
    printf '%s\n' "$new" > "$sync_dir/$PLUGINS_FILE"
    ui_field "  Plugins " "shared plugin list updated"
}

# Push and pull: records the plugin states now agreed with the remote.
save_plugin_baseline() {
    local claude_dir="$1" sync_dir="$2" config new
    _load_plugin_state "$claude_dir" "$sync_dir" || return 0
    config=$(load_sync_config)
    new=$(update_plugin_baseline "$config" "$_CS_REMOTE_PLUGINS" "$_CS_LOCAL_PLUGINS")
    save_sync_config "$new"
}

_plugin_state_label() {
    case "$1" in
        true) echo enabled ;;
        false) echo disabled ;;
        *) echo "not installed" ;;
    esac
}

# Runs `claude plugin ...` with no stdin, so it can never hang on a prompt.
# Piped, claude leaves "Installing plugin..." without a newline, so the check
# mark starts its own line here, green on a terminal.
_claude_plugin() {
    local tty=""
    [[ -t 1 ]] && tty=1
    claude plugin "$@" </dev/null | LC_ALL=C awk -v m='✔' -v e=$'\033' -v tty="$tty" '{
        i = index($0, m)
        # Split only after real text, so an indented check mark keeps its line
        if (i > 1 && substr($0, 1, i - 1) ~ /[^ ]/) {
            pre = substr($0, 1, i - 1); sub(/ +$/, "", pre); print pre
            $0 = substr($0, i); i = 1
        }
        if (i && tty) $0 = substr($0, 1, i - 1) e "[32m" m e "[0m" substr($0, i + length(m))
        print
    }'
    return "${PIPESTATUS[0]}"
}

# Adds the marketplace a plugin id needs, if this machine lacks it, after the
# user confirms its source. Returns 1 if it is unavailable.
_ensure_marketplace() {
    local id="$1" remote="$2" claude_dir="$3" mk arg
    # Byte-wise regex ranges, whatever the user's locale
    local LC_ALL=C
    mk="${id#*@}"
    jq -e --arg m "$mk" 'has($m)' <<< "$(get_local_marketplaces "$claude_dir" 2>/dev/null || echo '{}')" >/dev/null && return 0
    arg=$(jq -r --arg m "$mk" '.marketplaces[$m] // {}
        | if .source == "github" then .repo
          elif .source == "git" or .source == "url" then .url
          else null end
        | strings' <<< "$remote")
    if ! [[ "$arg" =~ $GITHUB_REPO_RE || "$arg" =~ $GIT_URL_RE ]]; then
        echo "  Marketplace '$mk' is not known here and the shared list has no usable source for it."
        echo "  Add it by hand with: claude plugin marketplace add <source>"
        return 1
    fi
    confirm_prompt "  Add marketplace '$mk' from $arg? Its plugins can run code on this machine." || return 1
    _claude_plugin marketplace add "$arg"
}

# Pull: asks about each plugin that differs from the shared list and applies
# the answers. Prints the differences instead when there is no terminal.
sync_plugins_after_pull() {
    local claude_dir="$1" sync_dir="$2"
    [[ -f "$sync_dir/$PLUGINS_FILE" ]] || return 0
    _load_plugin_state "$claude_dir" "$sync_dir" || return 0
    local config remote local_plugins diffs line id rv lv
    config=$(load_sync_config)
    remote="$_CS_REMOTE_PLUGINS"
    local_plugins="$_CS_LOCAL_PLUGINS"
    diffs=$(get_plugin_differences "$remote" "$local_plugins" "$config" "$_CS_LOCAL_ONLY")

    local -a ask=() pending=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ "$line" == push$'\t'* ]]; then
            pending+=("${line#*$'\t'}")
        else
            ask+=("${line#*$'\t'}")
        fi
    done <<< "$diffs"

    if [[ ${#pending[@]} -gt 0 ]]; then
        ui_heading "Plugin changes on this machine, sent on next push:"
        for line in "${pending[@]}"; do
            IFS=$'\t' read -r id rv lv <<< "$line"
            echo "  $id: $(_plugin_state_label "$lv") here, $(_plugin_state_label "$rv") in shared list"
        done
    fi
    if [[ ${#ask[@]} -eq 0 ]]; then
        save_plugin_baseline "$claude_dir" "$sync_dir"
        return 0
    fi

    echo ""
    ui_heading "Plugins differ between this machine and the shared list:"
    for line in "${ask[@]}"; do
        IFS=$'\t' read -r id rv lv <<< "$line"
        echo "  $id: shared $(_plugin_state_label "$rv"), here $(_plugin_state_label "$lv")"
    done
    local -a ask_ids=()
    for line in "${ask[@]}"; do ask_ids+=("${line%%$'\t'*}"); done
    if ! { : </dev/tty; } 2>/dev/null; then
        ui_warn "No terminal, so no plugin changes were made. Run the pull in a terminal to choose."
        _save_pull_plugin_state "$claude_dir" "$remote" "$(_json_array "${ask_ids[@]}")" '[]' '[]'
        return 0
    fi
    if ! command -v claude &>/dev/null; then
        ui_warn "claude CLI not found on PATH, so no plugin changes were made."
        _save_pull_plugin_state "$claude_dir" "$remote" "$(_json_array "${ask_ids[@]}")" '[]' '[]'
        return 0
    fi

    local -a push_ids=() never_ids=() hold_ids=()
    local i j n=${#ask[@]} cat choices answer auto_var remaining rv2 lv2
    for ((i = 0; i < n; i++)); do
        IFS=$'\t' read -r id rv lv <<< "${ask[$i]}"
        cat="${rv}_${lv}"
        case "$cat" in
            true_null)  choices='[I]nstall / [S]kip / [N]ever on this machine' ;;
            true_false) choices='[E]nable / [S]kip / [N]ever on this machine' ;;
            false_true) choices='[D]isable / [S]kip / [N]ever on this machine' ;;
            null_true)  choices='[U]ninstall / [D]isable / [P]ush back to shared list / [S]kip / [N]ever (local-only)' ;;
            *) continue ;;
        esac
        # Indirect variable instead of an associative array: macOS ships bash 3.2
        auto_var="_cs_auto_$cat"
        answer="${!auto_var:-}"
        if [[ -z "$answer" ]]; then
            echo ""
            echo "$UI_BOLD$UI_CYAN$id$UI_RESET (shared: $(_plugin_state_label "$rv"), here: $(_plugin_state_label "$lv"))"
            while true; do
                read -r -p "  $choices: " answer </dev/tty
                answer=$(printf '%s' "${answer:0:1}" | tr '[:lower:]' '[:upper:]')
                [[ -n "$answer" && "$choices" == *"[$answer]"* ]] && break
                echo "  Please enter one of the bracketed letters."
            done
            remaining=0
            for ((j = i + 1; j < n; j++)); do
                IFS=$'\t' read -r _ rv2 lv2 <<< "${ask[$j]}"
                [[ "${rv2}_${lv2}" == "$cat" ]] && remaining=$((remaining + 1))
            done
            if (( remaining > 0 )) && confirm_prompt "  Use the same answer for the $remaining other plugin(s) like this?"; then
                printf -v "$auto_var" '%s' "$answer"
            fi
        fi
        case "$answer" in
            I) { _ensure_marketplace "$id" "$remote" "$claude_dir" && _claude_plugin install --scope user "$id"; } || ui_warn "  Install of $id failed or was skipped." ;;
            E) _claude_plugin enable --scope user "$id" || ui_warn "  Enable of $id failed." ;;
            D) _claude_plugin disable --scope user "$id" || ui_warn "  Disable of $id failed." ;;
            U) _claude_plugin uninstall --scope user --keep-data "$id" || ui_warn "  Uninstall of $id failed." ;;
            P) push_ids+=("$id") ;;
            N) never_ids+=("$id") ;;
        esac
        [[ "$answer" == P || "$answer" == N ]] || hold_ids+=("$id")
    done

    _save_pull_plugin_state "$claude_dir" "$remote" "$(_json_array "${hold_ids[@]+"${hold_ids[@]}"}")" \
        "$(_json_array "${never_ids[@]+"${never_ids[@]}"}")" "$(_json_array "${push_ids[@]+"${push_ids[@]}"}")"
    if [[ ${#push_ids[@]} -gt 0 ]]; then
        echo "Run claude-sync.sh --push to send kept plugins back to the shared list."
    fi
    echo "Plugin changes take effect in new Claude Code sessions."
    return 0
}

_json_array() {
    jq -n '$ARGS.positional' --args "$@"
}

# Saves plugin state after a pull. never: ids added to pluginIgnore. push: ids
# dropped from the baseline so the next push sends this machine's state. hold:
# asked ids that were skipped or applied; each records this machine's current
# state, so a push leaves the shared entry alone and, if they still differ,
# the next pull asks again.
_save_pull_plugin_state() {
    local claude_dir="$1" remote="$2" hold="$3" never="$4" push="$5" config local_plugins
    local_plugins=$(get_local_plugins "$claude_dir")
    config=$(load_sync_config)
    config=$(jq --argjson never "$never" "$PLUGIN_JQ_DEFS"'.pluginIgnore = (ignored(.) + $never | unique)' <<< "$config")
    config=$(update_plugin_baseline "$config" "$remote" "$local_plugins")
    config=$(jq --argjson hold "$hold" --argjson push "$push" --argjson local "$local_plugins" '
        .pluginBaseline |= (
            reduce $hold[] as $id (.; if $local[$id] == null then del(.[$id]) else .[$id] = $local[$id] end)
            | del(.[$push[]]))' <<< "$config")
    save_sync_config "$config"
}

# SYNC ACTIONS
# The bodies of claude-sync --init, --pull and --push. Each is the whole action
# of one claude-sync run, so xit ends that run; the menu starts them as
# child runs (bash claude-sync.sh --pull), which keeps an early exit contained.

# First-run setup: prompt for repo URL, clone, write config.
sync_init() {
    # CHECKS

    assert_jq_available
    assert_git_available

    assert_gh_available
    assert_gh_authenticated

    # RE-INIT WARNING

    if load_sync_config > /dev/null 2>&1; then
        echo "Config already exists at $(get_sync_config_path)."
        echo "Re-running init will re-clone the repo and overwrite the current config."
        if ! confirm_prompt "Continue?"; then
            # Back to the caller, which shows the menu with the current config
            ui_note "Aborted."
            return 0
        fi
    fi

    # REPO URL

    repo_url=""
    while [[ -z "$repo_url" ]]; do
        read -r -p "Enter the GitHub repo URL (e.g. https://github.com/user/repo.git): " repo_url </dev/tty
        repo_url="${repo_url## }"
        repo_url="${repo_url%% }"
        if [[ -z "$repo_url" ]]; then
            echo "Repo URL cannot be empty."
        fi
    done

    # REPO SUBDIR

    read -r -p "Subdirectory in repo to sync into (leave blank for root): " raw_subdir </dev/tty
    repo_subdir="${raw_subdir## }"
    repo_subdir="${repo_subdir%% }"
    repo_subdir="${repo_subdir#/}"
    repo_subdir="${repo_subdir%/}"

    # RESOLVE PATHS

    claude_dir="$(get_claude_dir)"
    repo_dir="$(get_repo_dir)"
    if [[ -n "$repo_subdir" ]]; then
        sync_dir="$repo_dir/$repo_subdir"
    else
        sync_dir="$repo_dir"
    fi
    sync_root="$(dirname "$repo_dir")"

    echo ""
    ui_field "Claude dir " "$claude_dir"
    ui_field "Repo cache " "$repo_dir"
    [[ -n "$repo_subdir" ]] && ui_field "Sync subdir" "$repo_subdir"
    ui_field "Config     " "$(get_sync_config_path)"
    echo ""

    # ENSURE SYNC ROOT EXISTS

    mkdir -p "$sync_root"

    # HANDLE EXISTING REPO DIR

    if [[ -d "$repo_dir" ]]; then
        echo "Repo dir already exists: $repo_dir"
        if confirm_prompt "Delete and re-clone?"; then
            rm -rf "$repo_dir"
        else
            # Nothing changed yet; the caller shows the menu if a config exists
            ui_note "Aborted."
            return 0
        fi
    fi

    # CLONE

    ui_note "Cloning $repo_url ..."
    if ! git clone "$repo_url" "$repo_dir"; then
        ui_error "git clone failed."
        exit 1
    fi

    # CREATE .gitattributes IF REPO IS EMPTY (normalise line endings)
    # Only a brand-new repo with no commits gets one; an existing repo keeps
    # its own, which a later push would otherwise overwrite.

    local is_empty=false
    git -C "$repo_dir" rev-parse --verify --quiet HEAD > /dev/null 2>&1 || is_empty=true
    if [[ "$is_empty" == true ]]; then
        printf '* text=auto\n' > "$repo_dir/.gitattributes"
        echo "Created .gitattributes in empty repo (line-ending normalisation)."
    fi

    # ENSURE SYNC SUBDIR EXISTS IN REPO

    if [[ -n "$repo_subdir" && ! -d "$sync_dir" ]]; then
        mkdir -p "$sync_dir"
        echo "Created sync subdirectory: $repo_subdir"
    fi

    # WRITE CONFIG
    # No sync baseline yet: init clones but copies nothing into .claude, so the
    # first pull or push starts from scratch.

    config=$(jq -n \
        --arg repoUrl    "$repo_url" \
        --arg repoSubdir "$repo_subdir" \
        --arg repoDir    "$repo_dir" \
        --arg claudeDir  "$claude_dir" \
        --args \
        '{
            repoUrl:        $repoUrl,
            repoSubdir:     $repoSubdir,
            repoDir:        $repoDir,
            claudeDir:      $claudeDir,
            lastSyncCommit: null,
            lastSyncTime:   null,
            includes:       $ARGS.positional,
            exclusions:     ["*.log"]
        }' "${DEFAULT_INCLUDES[@]}")

    save_sync_config "$config"

    echo ""
    ui_ok "Init complete."
    if [[ "$is_empty" == true ]]; then
        echo "The repo is empty, so the first sync is a push of this machine's files."
    else
        echo "The repo has content: pull to start from it, or push to replace it with this machine's files."
    fi
    echo ""
}

# Fetch the remote repo and sync its contents into ~/.claude.
# Arg: force (true re-copies all files even if the remote matches the last sync).
sync_pull() {
    local force="${1:-false}"

    # LOAD CONFIG

    if ! config=$(load_sync_config 2>/dev/null); then
        ui_error "Not set up yet. Run claude-sync.sh --init first."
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

    ui_note "Fetching from remote..."
    invoke_git "$repo_dir" fetch origin > /dev/null

    # CHECK IF REMOTE HAS ANYTHING NEW

    if ! remote_head=$(get_remote_head_commit "$repo_dir" 2>/dev/null); then
        ui_error "Could not determine remote HEAD. The repo may be empty or unreachable."
        exit 1
    fi
    remote_head="${remote_head// /}"

    if [[ "$remote_head" == "$last_sync" && "$force" == false ]]; then
        ui_ok "Already up to date."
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
        ui_note "Checking for conflicts..."
        test_conflict_exists "$claude_dir" "$repo_dir" "$sync_dir" "$last_sync"

        if [[ "$_CS_HAS_CONFLICT" == true ]]; then
            resolve_conflict_files "$claude_dir" "$repo_dir" "$sync_dir" "$last_sync" "$merge_tmp" "${_CS_CONFLICT_FILES[@]}"
        fi

        # Files changed only locally (edited, added or deleted) are newer than the
        # remote's copy, so pull leaves them for the next push
        prefix=$(get_subdir_prefix "$repo_dir" "$sync_dir")
        for f in "${_CS_LOCAL_CHANGED[@]+"${_CS_LOCAL_CHANGED[@]}"}"; do
            _in_list "$f" "${_CS_CONFLICT_FILES[@]+"${_CS_CONFLICT_FILES[@]}"}" && continue
            rel=$(to_claude_rel "$f" "$prefix") && _CS_KEEP+=("$rel")
        done
    fi

    # OVERWRITE PROTECTION (first sync or user hasn't been asked yet)

    if [[ -d "$claude_dir" ]]; then
        if [[ -z "$last_sync" ]]; then
            echo ""
            ui_warn "WARNING: $claude_dir already exists and no previous sync baseline was found."
            if ! confirm_prompt "Overwrite files in $claude_dir with repo contents?"; then
                ui_note "Aborted."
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
        ui_note "Fast-forward merge not possible; resetting to remote HEAD..."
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

    ui_field "Pulled  " "${#copied[@]} file(s) to $claude_dir." "$UI_GREEN"
    if [[ ${#deleted[@]} -gt 0 ]]; then
        ui_field "Removed " "${#deleted[@]} stale file(s) from $claude_dir."
    fi
    if [[ ${#_CS_KEEP[@]} -gt 0 ]]; then
        ui_field "Kept    " "${#_CS_KEEP[@]} local change(s), not on the remote yet. Run claude-sync.sh --push to upload them." "$UI_YELLOW"
    fi

    # UPDATE CONFIG

    now=$(date '+%Y-%m-%dT%H:%M:%S%z')
    config=$(jq --arg commit "$remote_head" --arg time "$now" \
        '.lastSyncCommit = $commit | .lastSyncTime = $time' <<< "$config")
    save_sync_config "$config"

    # PLUGINS

    sync_plugins_after_pull "$claude_dir" "$sync_dir"

    ui_ok "Pull complete."
}

# Copy ~/.claude to the repo, commit, and push.
# Arg: overwrite (true pushes without asking when the remote has new commits).
sync_push() {
    local overwrite="${1:-false}"

    # LOAD CONFIG

    if ! config=$(load_sync_config 2>/dev/null); then
        ui_error "Not set up yet. Run claude-sync.sh --init first."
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

    # CHECK .CLAUDE EXISTS

    if [[ ! -d "$claude_dir" ]]; then
        ui_error ".claude directory not found at $claude_dir"
        exit 1
    fi

    # CHECK IF REMOTE IS AHEAD

    ui_note "Fetching remote status..."
    remote_head=""
    # Offline: stop before committing, so no local-only commit is left behind
    # that a later push would not send. Nothing has been changed at this point.
    if ! invoke_git "$repo_dir" fetch origin > /dev/null 2>&1; then
        ui_warn "Could not reach the remote, so nothing was pushed. Your files are unchanged; run push again when online."
        exit 1
    fi
    # An empty remote has no head yet: that is the first push, not an error
    if remote_head=$(get_remote_head_commit "$repo_dir" 2>/dev/null); then
        remote_head="${remote_head// /}"
    else
        remote_head=""
    fi

    if [[ -n "$remote_head" && -n "$last_sync" && "$remote_head" != "$last_sync" ]]; then
        if [[ "$overwrite" == false ]]; then
            echo ""
            ui_warn "Remote has new commits since your last sync."
            ui_option 1 "Pull first, then push (default): conflicts are resolved file by file"
            ui_option 2 "Push anyway: your files replace the remote's, including changes made on other machines" "$UI_YELLOW"
            ui_option 3 "Abort"
            # No terminal or no input left: abort, nothing changes
            read -r -p "Choice [1]: " choice </dev/tty || choice=3
            case "${choice:-1}" in
                1)
                    bash "$0" --pull || exit 1
                    # Start over: the sync baseline now matches the remote
                    exec bash "$0" --push
                    ;;
                2) ;;
                *)
                    ui_note "Aborted."
                    exit 0
                    ;;
            esac
        fi
        # Build the commit on top of the remote tip so the push fast-forwards:
        # local .claude wins for synced files and remote history is kept (no
        # force push).
        invoke_git "$repo_dir" reset --hard FETCH_HEAD > /dev/null
    fi

    # STAGE FILES

    ui_note "Copying $claude_dir to repo..."
    copied=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && copied+=("$line")
    done < <(copy_claude_to_repo "$claude_dir" "$sync_dir")

    deleted=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && deleted+=("$line")
    done < <(remove_stale_repo_files "$sync_dir" "$claude_dir")

    if [[ ${#copied[@]} -gt 0 || ${#deleted[@]} -gt 0 ]]; then
        ui_field "  Staged  " "${#copied[@]} file(s)"
        ui_field "  Removed " "${#deleted[@]} stale file(s)"
    fi
    write_plugin_list "$claude_dir" "$sync_dir" "$config"

    # CHECK FOR ACTUAL GIT CHANGES

    status=$(invoke_git "$repo_dir" status --porcelain)
    if [[ -z "$status" ]]; then
        ui_ok "Nothing to commit - local .claude already matches the repo."
        save_plugin_baseline "$claude_dir" "$sync_dir"
        exit 0
    fi

    # COMMIT

    invoke_git "$repo_dir" add -A > /dev/null
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    invoke_git "$repo_dir" commit -m "sync: $timestamp from $(hostname)" > /dev/null
    ui_ok "Committed."

    # PUSH

    ui_note "Pushing to remote..."
    if ! invoke_git "$repo_dir" push origin > /dev/null 2>&1; then
        # First push to an empty repo needs --set-upstream.
        branch=$(invoke_git "$repo_dir" branch --show-current)
        branch="${branch// /}"
        [[ -z "$branch" ]] && branch="main"
        if ! invoke_git "$repo_dir" push --set-upstream origin "$branch" > /dev/null; then
            ui_error "Push failed."
            exit 1
        fi
    fi

    # UPDATE CONFIG

    new_commit=$(get_repo_current_commit "$repo_dir")
    now=$(date '+%Y-%m-%dT%H:%M:%S%z')
    config=$(jq --arg commit "$new_commit" --arg time "$now" \
        '.lastSyncCommit = $commit | .lastSyncTime = $time' <<< "$config")
    save_sync_config "$config"
    save_plugin_baseline "$claude_dir" "$sync_dir"

    ui_ok "Push complete."
}
