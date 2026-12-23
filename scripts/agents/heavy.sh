#!/usr/bin/env bash
# Run a heavy Gradle/cargo command in one of VIPTV_HEAVY_SLOTS lock slots
# (else the number in <lock dir>/viptv-heavy-slots, else 3); cargo gets
# CARGO_BUILD_JOBS (else <lock dir>/viptv-cargo-jobs, else 8). Slot 1 is /tmp/viptv-heavy-build.lock, so plain
# `flock /tmp/viptv-heavy-build.lock …` callers still take a slot.
# The command sees VIPTV_HEAVY_SLOT=<lock path>; a nested heavy.sh, or a tool
# that checks it (app tools/dev-build.sh), reuses that slot instead of taking a
# second one. Each start appends "<utc> slot=<n> waited=<s>s <cwd> <command>"
# to VIPTV_HEAVY_LOG (default /tmp/viptv-heavy.log), with "priority" before the
# cwd for a release step.
# Callers wait in line in <lock dir>/viptv-heavy-queue: release steps first
# (VIPTV_HEAVY_PRIORITY=1, set by the batch gates, dev-gateway.sh and
# web-sync.sh, never by hand), then whoever waits longest. Only the first in line
# looks for a free slot, every VIPTV_HEAVY_POLL seconds (default 1). A place in
# line counts while its caller holds the lock on it, so a killed caller loses it.
# With CARGO_TARGET_DIR set to the shared VIPTV_SHARED_TARGET, the command runs
# under that dir's lock, and a switch of worktree first touches the worktree's
# .rs and Cargo.toml files: cargo's fingerprints ignore the worktree path.
# With a fast disk configured (lib/worktree-disk.sh), the command gets TMPDIR on
# it and JVMs get java.io.tmpdir there, which ignores TMPDIR.
# The command gets VIPTV_PLAYBACK_GATEWAY=<org root>/playback-gateway when that
# clone exists: app builds need it and can't find it from a fast-disk worktree.
# Usage: scripts/agents/heavy.sh ./gradlew --max-workers=1 :composeApp:desktopTest
set -u
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
if disk=$(fast_disk); then
    TMPDIR=${TMPDIR:-$disk/tmp}
    export TMPDIR
    mkdir -p -- "$TMPDIR"
    case ${JAVA_TOOL_OPTIONS:-} in
        *-Djava.io.tmpdir=*) ;;
        *) export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }-Djava.io.tmpdir=$TMPDIR" ;;
    esac
fi
if [ -z "${VIPTV_PLAYBACK_GATEWAY:-}" ] && [ -e "$ORG_ROOT/playback-gateway/.git" ]; then
    export VIPTV_PLAYBACK_GATEWAY=$ORG_ROOT/playback-gateway
fi
dir=${VIPTV_HEAVY_LOCK_DIR:-/tmp}
export CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-$(cat "$dir/viptv-cargo-jobs" 2>/dev/null || echo 8)}
log=${VIPTV_HEAVY_LOG:-/tmp/viptv-heavy.log}
[ $# -gt 0 ] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }
[ -z "${VIPTV_HEAVY_SLOT:-}" ] || exec "$@"
start=$SECONDS rank=1 priority= held=
[ "${VIPTV_HEAVY_PRIORITY:-}" != 1 ] || { rank=0; priority="priority "; }
queue=$dir/viptv-heavy-queue
place=$queue/$rank-$(date +%s%N)-$$
shared=${VIPTV_SHARED_TARGET:-/srv/fast/rust-target-viptv}
if [ "${CARGO_TARGET_DIR:-}" = "$shared" ]; then
    mkdir -p "$shared"
    exec 8>>"$shared/.worktree.lock"
    flock 8
    top=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    if [ "$(cat "$shared/.worktree" 2>/dev/null)" != "$top" ]; then
        (cd "$top" && git ls-files -z '*.rs' Cargo.toml '*/Cargo.toml' | xargs -0 -r touch)
        printf '%s\n' "$top" > "$shared/.worktree"
    fi
fi
close_place() { [ -z "$held" ] || exec {held}>&-; }
get_in_line() {
    mkdir -p "$queue"
    while exec {held}>>"$place"; do
        flock "$held"
        [ ! "$place" -ef "/dev/fd/$held" ] || return 0
        close_place
    done
}
first_in_line() {
    local other
    for other in "$queue"/*; do
        [[ $other < $place ]] || continue
        flock -n -E 75 "$other" rm -f -- "$other"
        [ $? != 75 ] || return 1
    done
}

get_in_line
while :; do
    slots=0
    ! first_in_line || slots=${VIPTV_HEAVY_SLOTS:-$(cat "$dir/viptv-heavy-slots" 2>/dev/null || echo 3)}
    for i in $(seq 1 "$slots"); do
        lock=$dir/viptv-heavy-build.lock; [ "$i" -gt 1 ] && lock=$dir/viptv-heavy-build-$i.lock
        exec 9>>"$lock"
        if flock -n 9; then
            rm -f -- "$place"
            close_place
            printf '%s slot=%s waited=%ss %s%s %s\n' "$(date -u +%FT%TZ)" "$i" "$((SECONDS - start))" "$priority" "$PWD" "$*" >> "$log" 2>/dev/null
            export VIPTV_HEAVY_SLOT=$lock
            exec "$@"   # the command inherits fd 9 and holds the slot until it exits
        fi
        exec 9>&-
    done
    (close_place; exec sleep "${VIPTV_HEAVY_POLL:-1}")
done
