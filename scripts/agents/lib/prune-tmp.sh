#!/usr/bin/env bash
# Prune top-level entries in <fast disk>/tmp older than 3 days by the newest
# mtime inside them, owned by the current user and open by no process. A
# symlink is checked and removed by itself, never followed; unreadable or
# unverifiable entries stay. Without lsof or fuser nothing is pruned.
#
# Overrides for tests: PRUNE_TMP_UID (default current uid), VIPTV_FAST_DISK and
# VIPTV_FAST_DISK_FILE as in worktree-disk.sh.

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
    local entry=$1 cutoff=$2 newer
    newer=$(find -P "$entry" -newermt "@$cutoff" -print -quit 2>/dev/null) || return 1
    [ -z "$newer" ]
}

proc_references_path() {
    local path=$1
    {
        cat /proc/[0-9]*/maps 2>/dev/null
        find -P /proc -mindepth 3 -maxdepth 3 -path '/proc/[0-9]*/fd/*' -type l -printf '%l\n' 2>/dev/null
    } | awk -v p="$path" '
        function matches(line,   i, c) {
            while (1) {
                i = index(line, p)
                if (i == 0) return 0
                c = substr(line, i + length(p), 1)
                if (c == "" || c == "/" || c == " " || c == "\t") return 1
                line = substr(line, i + length(p))
            }
        }
        matches($0) { found = 1; exit }
        END { exit(found ? 0 : 1) }
    '
}

entry_in_use() {
    local entry=$1 out
    if command -v lsof >/dev/null 2>&1; then
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            out=$(lsof -t +D "$entry" 2>/dev/null) || true
        else
            out=$(lsof -t "$entry" 2>/dev/null) || true
        fi
        [ -z "$out" ] || return 0
    fi
    if command -v fuser >/dev/null 2>&1; then
        fuser -s "$entry" >/dev/null 2>&1 && return 0
    fi
    proc_references_path "$entry"
}

entry_size() {
    local entry=$1 k
    if [ -d "$entry" ] && [ ! -L "$entry" ]; then
        k=$(du -sk -- "$entry" 2>/dev/null | cut -f1) || return 1
        [ -n "$k" ] || return 1
        printf '%s\n' "$((k * 1024))"
    else
        stat -c %s -- "$entry" 2>/dev/null
    fi
}

freed_bytes() {
    numfmt --to=iec "$1" 2>/dev/null || printf '%s\n' "$1"
}

prune_tmp() {
    local tmp_dir
    tmp_dir=$(prune_tmp_root) || return 0
    if ! command -v lsof >/dev/null 2>&1 && ! command -v fuser >/dev/null 2>&1; then
        echo "prune-tmp: neither lsof nor fuser is available; pruning nothing" >&2
        return 0
    fi
    local uid=${PRUNE_TMP_UID:-$(id -u)}
    local now cutoff saved tmp_dev
    now=$(date +%s)
    cutoff=$((now - 3 * 86400))
    tmp_dev=$(stat -c %d -- "$tmp_dir" 2>/dev/null) || return 0
    local -a entries=()
    saved=$(shopt -p nullglob dotglob)
    shopt -s nullglob dotglob
    entries=("$tmp_dir"/*)
    eval "$saved"
    local entry name owner size total=0
    for entry in "${entries[@]}"; do
        [ "$entry" != "$tmp_dir" ] || continue
        owner=$(stat -c %u -- "$entry" 2>/dev/null) || continue
        [ "$owner" = "$uid" ] || continue
        if [ -L "$entry" ]; then
            :
        elif [ -d "$entry" ]; then
            [ -r "$entry" ] && [ -x "$entry" ] || continue
            [ "$(stat -c %d -- "$entry" 2>/dev/null)" = "$tmp_dev" ] || continue
        elif [ -f "$entry" ]; then
            [ -r "$entry" ] || continue
        else
            continue
        fi
        entry_old_enough "$entry" "$cutoff" || continue
        entry_in_use "$entry" && continue
        size=$(entry_size "$entry") || continue
        name=${entry##*/}
        if [ -L "$entry" ]; then
            rm -f -- "$entry" || continue
        else
            rm -rf -- "$entry" || continue
        fi
        total=$((total + size))
        echo "prune-tmp: removed $name ($(freed_bytes "$size"))"
    done
    echo "prune-tmp: total freed $(freed_bytes "$total")"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
    . "$here/root.sh"
    . "$here/worktree-disk.sh"
    prune_tmp
fi
