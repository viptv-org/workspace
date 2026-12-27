#!/usr/bin/env bash
# Where a claim, gate or web-sync worktree puts its worktree and its build temp
# files. VIPTV_FAST_DISK, else the first non-comment line of
# <org>/.local-fast-disk, names a directory on a fast disk: a claim's parent
# folder lives at <disk>/worktrees/<repo>-<n> and the documented <repo>-<n> path
# is a symlink to it; gate and web-sync worktrees live at
# <disk>/worktrees/<name>/<repo> with /tmp/viptv-wt/<name> as the symlink;
# heavy.sh puts TMPDIR at <disk>/tmp; and docker-on-podman.sh keeps the gateway
# contract test's images at <disk>/podman-contract. Unconfigured, all keep
# today's paths.
# Source after root.sh.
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

is_shared_worktree_name() {
    case $1 in
        gate-app|gate-backend|web-sync) return 0 ;;
    esac
    return 1
}

# A gate's or web-sync's documented path, and the fast-disk parent it gets
# when the fast disk is configured and no worktree exists at the old path yet.
shared_worktree_path() {
    local name=$1 repo=$2 old_parent old_wt disk fast_parent fast_wt
    old_parent=$(backend_wt_root)/$name
    old_wt=$old_parent/$repo
    if ! disk=$(fast_disk); then
        printf '%s\n' "$old_wt"
        return 0
    fi
    fast_parent=$disk/worktrees/$name
    fast_wt=$fast_parent/$repo
    if [ -L "$old_parent" ]; then
        if [ "$(realpath -m -- "$old_parent")" = "$(realpath -m -- "$fast_parent")" ]; then
            printf '%s\n' "$fast_wt"
        else
            printf '%s\n' "$old_wt"
        fi
        return 0
    fi
    if [ -e "$old_wt" ] || [ -L "$old_wt" ]; then
        printf '%s\n' "$old_wt"
        return 0
    fi
    if [ -e "$old_parent" ]; then
        if [ ! -d "$old_parent" ] || [ -n "$(ls -A -- "$old_parent" 2>/dev/null)" ]; then
            printf '%s\n' "$old_wt"
            return 0
        fi
        rmdir -- "$old_parent" 2>/dev/null || { printf '%s\n' "$old_wt"; return 0; }
    fi
    mkdir -p -- "$(dirname -- "$old_parent")" "$fast_parent" || return 1
    if ! ln -sT -- "$fast_parent" "$old_parent" 2>/dev/null; then
        if [ -L "$old_parent" ] && [ "$(realpath -m -- "$old_parent")" = "$(realpath -m -- "$fast_parent")" ]; then
            printf '%s\n' "$fast_wt"
        else
            printf '%s\n' "$old_wt"
        fi
        return 0
    fi
    printf '%s\n' "$fast_wt"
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

# Another registered worktree of one of the org's repositories below a folder,
# at any depth. The removed worktree itself and the main clones do not count.
registered_worktree_below() {
    local folder=$1 skip=$2 main d wt real
    for main in "${WS_ROOT:-$ORG_ROOT}" "$ORG_ROOT"/*/; do
        d=${main%/}
        { [ -d "$d/.git" ] || [ -f "$d/.git" ]; } || continue
        while IFS= read -r wt; do
            real=$(realpath -m -- "$wt")
            [ "$real" = "$skip" ] && continue
            case $real in
                "$folder"/*) printf '%s\n' "$real"; return 0 ;;
            esac
        done < <(git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
    done
    return 1
}

# Remove a claim: its worktree, its parent folder and the symlink naming it.
# 0 removed; 1 not an agent worktree, left alone; 2 parent folder kept because
# it holds another worktree.
remove_agent_worktree() {
    local repo=$1 wt=$2 real parent base n root roots ok=0 link other
    real=$(realpath -m -- "$wt")
    parent=$(dirname -- "$real")
    base=$(basename -- "$parent")
    [ "$(basename -- "$real")" = "$repo" ] || return 1
    ! is_shared_worktree_name "$base" || return 1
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
    if other=$(registered_worktree_below "$parent" "$real"); then
        echo "left $parent: it holds $other" >&2
        return 2
    fi
    other=$(find "$parent" -mindepth 1 -name .git -print -quit 2>/dev/null)
    if [ -n "$other" ]; then
        echo "left $parent: it holds $other" >&2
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
