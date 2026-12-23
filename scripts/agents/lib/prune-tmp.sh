#!/usr/bin/env bash
# Prune top-level entries in <fast disk>/tmp older than 3 days by the newest
# mtime or ctime inside them, owned by the current user, holding no socket or
# fifo and not referenced by any process. The open paths are snapshotted once
# after selection; an empty or unavailable snapshot deletes nothing. Symlinks
# are checked and removed by themselves, never followed; unreadable or
# unverifiable entries stay. Without lsof or fuser nothing is pruned.
#
# Overrides for tests: PRUNE_TMP_NOW (default current epoch), PRUNE_TMP_UID
# (default current uid), VIPTV_FAST_DISK and VIPTV_FAST_DISK_FILE as in
# worktree-disk.sh.

prune_tmp_root() {
    local disk tmp_dir
    disk=$(fast_disk) || return 1
    if [ "$disk" = / ]; then
        echo "prune-tmp: refusing / as the fast disk" >&2
        return 2
    fi
    tmp_dir=$disk/tmp
    [ -d "$tmp_dir" ] && [ ! -L "$tmp_dir" ] || return 1
    [ "$(realpath -m -- "$tmp_dir")" = "$tmp_dir" ] || return 1
    printf '%s\n' "$tmp_dir"
}

entry_old_enough() {
    local entry=$1 cutoff=$2 hit
    hit=$(find -P "$entry" \( -newermt "@$cutoff" -o -newerct "@$cutoff" -o -type s -o -type p \) -print -quit 2>/dev/null) || return 1
    [ -z "$hit" ]
}

human_size() {
    local b=$1
    if [ "$b" -ge 1073741824 ]; then
        size_text="$((b / 1073741824))G"
    elif [ "$b" -ge 1048576 ]; then
        size_text="$((b / 1048576))M"
    elif [ "$b" -ge 1024 ]; then
        size_text="$((b / 1024))K"
    else
        size_text="${b}B"
    fi
}

snapshot_under() {
    local prefix=$1 snap
    command -v find >/dev/null 2>&1 || return 1
    command -v awk >/dev/null 2>&1 || return 1
    [ -d /proc ] && [ -r /proc ] || return 1
    snap=$(
        {
            find -P /proc -mindepth 2 -maxdepth 2 -path '/proc/[0-9]*/maps' -type f -readable -exec cat {} + 2>/dev/null
            find -P /proc -maxdepth 3 \( -path '/proc/[0-9]*/cwd' -o -path '/proc/[0-9]*/root' -o -path '/proc/[0-9]*/fd/*' \) -type l -printf '%l\n' 2>/dev/null
        } | awk -v p="$prefix/" '
            { seen = 1; if (index($0, p) > 0) print $0 " " }
            END { exit(seen ? 0 : 1) }
        '
    ) || return 1
    printf '%s\n' "$snap"
}

prune_tmp() {
    local tmp_dir
    tmp_dir=$(prune_tmp_root) || return 0
    local uid=${PRUNE_TMP_UID:-$(id -u)}
    local now cutoff tmp_dev
    now=${PRUNE_TMP_NOW:-$(date +%s)}
    case $now in ''|*[!0-9]*) now=$(date +%s) ;; esac
    cutoff=$((now - 3 * 86400))
    tmp_dev=$(stat -c %d -- "$tmp_dir" 2>/dev/null) || return 0
    local -a candidates=()
    local record owner dev type entry size_text
    while IFS= read -r -d '' record; do
        owner=${record%% *}; record=${record#* }
        dev=${record%% *}; record=${record#* }
        type=${record%% *}; entry=${record#* }
        [ "$owner" = "$uid" ] || continue
        case $type in
            l) ;;
            d)
                [ -r "$entry" ] && [ -x "$entry" ] || continue
                [ "$dev" = "$tmp_dev" ] || continue
                ;;
            f)
                [ -r "$entry" ] || continue
                ;;
            *) continue ;;
        esac
        entry_old_enough "$entry" "$cutoff" || continue
        candidates+=("$entry")
    done < <(find -P "$tmp_dir" -mindepth 1 -maxdepth 1 -printf '%U %D %y %p\0' 2>/dev/null)
    if [ "${#candidates[@]}" = 0 ]; then
        human_size 0
        echo "prune-tmp: total freed $size_text"
        return 0
    fi
    if ! command -v lsof >/dev/null 2>&1 && ! command -v fuser >/dev/null 2>&1; then
        echo "prune-tmp: neither lsof nor fuser is available; pruning nothing" >&2
        return 0
    fi
    local -A sizes=()
    local raw k p
    raw=$(du -sk -- "${candidates[@]}" 2>/dev/null) || true
    while IFS=$'\t' read -r k p; do
        case $k in ''|*[!0-9]*) continue ;; esac
        sizes["$p"]=$((k * 1024))
    done <<< "$raw"
    local relevant
    relevant=$(snapshot_under "$tmp_dir") || {
        echo "prune-tmp: could not take the open-path snapshot; pruning nothing" >&2
        return 0
    }
    local -A in_use=()
    if [ -n "$relevant" ]; then
        local line
        while IFS= read -r line; do
            for entry in "${candidates[@]}"; do
                case $line in
                    *"$entry/"*|*"$entry "*) in_use["$entry"]=1 ;;
                esac
            done
        done <<< "$relevant"
    fi
    local name total=0
    for entry in "${candidates[@]}"; do
        [ -z "${in_use[$entry]:-}" ] || continue
        size=${sizes[$entry]:-}
        [ -n "$size" ] || continue
        name=${entry##*/}
        if [ -L "$entry" ]; then
            rm -f -- "$entry" || continue
        else
            rm -rf -- "$entry" || continue
        fi
        total=$((total + size))
        human_size "$size"
        echo "prune-tmp: removed $name ($size_text)"
    done
    human_size "$total"
    echo "prune-tmp: total freed $size_text"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
    . "$here/root.sh"
    . "$here/worktree-disk.sh"
    prune_tmp
fi
