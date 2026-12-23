#!/usr/bin/env bash
# Where a claim puts its worktree and its build temp files.
# VIPTV_FAST_DISK, else the first non-comment line of <org>/.local-fast-disk,
# names a directory on a fast disk: a claim's parent folder lives at
# <disk>/worktrees/<repo>-<n> and the documented <repo>-<n> path is a symlink
# to it, and heavy.sh puts TMPDIR at <disk>/tmp. Unconfigured, both keep
# today's paths. Source after root.sh.
# VIPTV_FAST_DISK_FILE and VIPTV_BACKEND_WT_ROOT are the test overrides.

fast_disk_setting() {
    if [ -n "${VIPTV_FAST_DISK:-}" ]; then
        printf '%s\n' "$VIPTV_FAST_DISK"
        return 0
    fi
    local file=${VIPTV_FAST_DISK_FILE:-$ORG_ROOT/.local-fast-disk}
    [ -f "$file" ] || return 1
    local line
    line=$(grep -m1 -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$file") || return 1
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || return 1
    printf '%s\n' "$line"
}

fast_disk() {
    local disk
    disk=$(fast_disk_setting) || return 1
    case $disk in
        /*) ;;
        *) echo "VIPTV_FAST_DISK is not an absolute path: $disk" >&2; return 1 ;;
    esac
    if [ ! -d "$disk" ]; then
        echo "VIPTV_FAST_DISK is not a directory: $disk" >&2
        return 1
    fi
    realpath -m -- "$disk"
}

backend_wt_root() {
    realpath -m -- "${VIPTV_BACKEND_WT_ROOT:-/tmp/viptv-wt}"
}

# A claim's documented path. It is a symlink to the claim's parent when the
# parent sits on the fast disk.
# Backend claims live in /tmp: Zeron probes new localhost ports inside the
# workspace and breaks backend tests.
worktree_link() {
    local repo=$1 n=$2
    if [ "$repo" = backend ]; then
        printf '%s/backend-%s\n' "$(backend_wt_root)" "$n"
    else
        printf '%s/.worktrees/%s-%s\n' "$(realpath -m -- "$ORG_ROOT")" "$repo" "$n"
    fi
}

# The folder that holds the claim's worktree and its siblings.
worktree_parent() {
    local repo=$1 n=$2 disk
    if disk=$(fast_disk); then
        printf '%s/worktrees/%s-%s\n' "$disk" "$repo" "$n"
    else
        worktree_link "$repo" "$n"
    fi
}

worktree_path() {
    printf '%s/%s\n' "$(worktree_parent "$1" "$2")" "$1"
}

worktree_roots() {
    printf '%s\n' "$(realpath -m -- "$ORG_ROOT/.worktrees")" "$(backend_wt_root)"
    local disk
    disk=$(fast_disk) && printf '%s/worktrees\n' "$disk"
    return 0
}

# Remove a claim: its worktree, its parent folder and the symlink naming it.
# 0 removed; 1 not an agent worktree, left alone; 2 parent folder kept because
# it holds another worktree.
remove_agent_worktree() {
    local repo=$1 wt=$2 real parent base n root roots ok=0 link
    real=$(realpath -m -- "$wt")
    parent=$(dirname -- "$real")
    base=$(basename -- "$parent")
    [ "$(basename -- "$real")" = "$repo" ] || return 1
    roots=$(worktree_roots)
    while IFS= read -r root; do
        [ "$(dirname -- "$parent")" = "$root" ] && ok=1
    done <<< "$roots"
    [ "$ok" = 1 ] || return 1
    case $parent in
        "$(realpath -m -- "$ORG_ROOT")"|"$(realpath -m -- "${WS_ROOT:-$ORG_ROOT}")"|/) return 1 ;;
    esac
    timeout 110 git worktree remove --force "$real" || true
    n=${base#"$repo"-}
    if [ "$n" = "$base" ] || ! [[ $n =~ ^[0-9]+$ ]]; then
        rmdir -- "$parent" 2>/dev/null || true
        return 0
    fi
    if [ -n "$(find "$parent" -mindepth 2 -maxdepth 2 -name .git 2>/dev/null)" ]; then
        echo "left $parent: it holds another worktree" >&2
        return 2
    fi
    rm -rf -- "$parent"
    while IFS= read -r root; do
        link=$root/$repo-$n
        if [ -L "$link" ] && [ "$(realpath -m -- "$link")" = "$parent" ]; then
            rm -f -- "$link"
        fi
    done <<< "$roots"
    return 0
}
