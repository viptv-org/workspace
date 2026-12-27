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
# The command runs through lib/kotlin-cache.sh's agent_gradle, so a run that
# failed only on "Timeout waiting to lock" is retried once with the first log
# kept as <mktemp log>-lock-timeout.log. agent_gradle keeps stdout and stderr
# apart on the way out, logs both, passes TERM/INT/HUP on to the command's
# process group, and returns after a background process still holding the pipe
# (it stops the log tail a second after the command exits). The command is
# started through setpriv --pdeathsig TERM when setpriv is available, so a KILL
# of heavy.sh still ends it instead of leaving it with the slot. When an outer
# wrapper (a gate, or a nested heavy.sh) set VIPTV_GRADLE_LOCK_RETRY, the command
# is exec'd directly and that wrapper keeps the single retry and the signals.
# --status prints the slots and the waiting line without taking a slot; --help
# prints the usage.
# Usage: scripts/agents/heavy.sh ./gradlew --max-workers=1 :composeApp:desktopTest
set -u
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
. "$here/lib/kotlin-cache.sh"
dir=${VIPTV_HEAVY_LOCK_DIR:-/tmp}
log=${VIPTV_HEAVY_LOG:-/tmp/viptv-heavy.log}
usage() { echo "usage: $0 --status | --help | <command> [args...]"; }

slot_taken() {
    local lock=$1 fd
    [ -e "$lock" ] || return 1
    exec {fd}<"$lock" || return 1
    if flock -n "$fd" 2>/dev/null; then
        flock -u "$fd"
        exec {fd}<&-
        return 1
    fi
    exec {fd}<&-
    return 0
}

holder_alive() {
    local pid=$1 lock=$2 path want target
    kill -0 "$pid" 2>/dev/null || return 1
    [ -d "/proc/$pid/fd" ] || return 0
    want=$(stat -Lc %d:%i -- "$lock" 2>/dev/null) || return 1
    for path in "/proc/$pid/fd"/*; do
        target=$(stat -Lc %d:%i -- "$path" 2>/dev/null) || continue
        [ "$target" = "$want" ] && return 0
    done
    return 1
}

show_slot() {
    local i=$1 lock=$2 now=$3 hpid start cwd cmd age
    if ! slot_taken "$lock"; then
        printf 'slot %s: free\n' "$i"
        return
    fi
    if [ -f "$lock.holder" ]; then
        {
            IFS= read -r hpid
            IFS= read -r start
            IFS= read -r cwd
            IFS= read -r cmd
        } < "$lock.holder"
    fi
    if [ -n "${hpid:-}" ] && holder_alive "$hpid" "$lock" && [[ ${start:-} =~ ^[0-9]+$ ]]; then
        age=$((now - start))
        [ "$age" -ge 0 ] || age=0
        printf 'slot %s: taken %ss by %s: %s\n' "$i" "$age" "$cwd" "$cmd"
    else
        printf 'slot %s: taken by unknown caller\n' "$i"
    fi
}

queue_entry_live() {
    local file=$1 fd
    exec {fd}<"$file" || return 1
    if flock -n "$fd" 2>/dev/null; then
        flock -u "$fd"
        exec {fd}<&-
        return 1
    fi
    exec {fd}<&-
    return 0
}

show_status() {
    local now slots i lock queue entry base rank rest ts pid cwd cmd joined waited n=0
    now=$(date +%s)
    slots=${VIPTV_HEAVY_SLOTS:-$(cat "$dir/viptv-heavy-slots" 2>/dev/null || echo 3)}
    for i in $(seq 1 "$slots"); do
        lock=$dir/viptv-heavy-build.lock
        [ "$i" -gt 1 ] && lock=$dir/viptv-heavy-build-$i.lock
        show_slot "$i" "$lock" "$now"
    done
    queue=$dir/viptv-heavy-queue
    for entry in "$queue"/*; do
        [ -e "$entry" ] || continue
        queue_entry_live "$entry" || continue
        n=$((n + 1))
        if [ "$n" = 1 ]; then
            printf 'waiting:\n'
        fi
        base=${entry##*/}
        rank=${base%%-*}
        rest=${base#*-}
        ts=${rest%%-*}
        pid=${rest#*-}
        if [ "${#ts}" -gt 9 ]; then
            joined=${ts:0:${#ts}-9}
        else
            joined=$ts
        fi
        waited=$((now - joined))
        [ "$waited" -ge 0 ] || waited=0
        cwd= cmd=
        {
            IFS= read -r cwd || true
            IFS= read -r cmd || true
        } < "$entry"
        if [ "$rank" = 0 ]; then
            printf '  %s. priority %ss %s: %s\n' "$n" "$waited" "$cwd" "$cmd"
        else
            printf '  %s. %ss %s: %s\n' "$n" "$waited" "$cwd" "$cmd"
        fi
    done
    [ "$n" -gt 0 ] || printf 'waiting: none\n'
}

if [ $# -gt 0 ]; then
    case $1 in
        --status) show_status; exit 0 ;;
        --help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
    esac
else
    usage >&2
    exit 2
fi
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
export CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-$(cat "$dir/viptv-cargo-jobs" 2>/dev/null || echo 8)}
[ -z "${VIPTV_HEAVY_SLOT:-}" ] || exec "$@"
start=$SECONDS rank=1 priority= held= cmdline=$*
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
        if [ ! "$place" -ef "/dev/fd/$held" ]; then
            close_place
            continue
        fi
        printf '%s\n%s\n' "$PWD" "$cmdline" >&$held
        return 0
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
            printf '%s\n%s\n%s\n%s\n' "$$" "$(date +%s)" "$PWD" "$cmdline" > "$lock.holder" 2>/dev/null || true
            printf '%s slot=%s waited=%ss %s%s %s\n' "$(date -u +%FT%TZ)" "$i" "$((SECONDS - start))" "$priority" "$PWD" "$cmdline" >> "$log" 2>/dev/null
            export VIPTV_HEAVY_SLOT=$lock
            [ -z "${VIPTV_GRADLE_LOCK_RETRY:-}" ] || exec "$@"
            agent_log=$(mktemp "${TMPDIR:-/tmp}/viptv-agent-gradle-XXXXXX.log")
            code=0
            if command -v setpriv >/dev/null 2>&1; then
                agent_gradle "$agent_log" setpriv --pdeathsig TERM "$@" || code=$?
            else
                agent_gradle "$agent_log" "$@" || code=$?
            fi
            if [ ! -e "${agent_log%.log}-lock-timeout.log" ]; then
                rm -f "$agent_log"
            fi
            exit "$code"   # the command inherits fd 9 and holds the slot until it exits
        fi
        exec 9>&-
    done
    (close_place; exec sleep "${VIPTV_HEAVY_POLL:-1}")
done
