#!/usr/bin/env bash
# Gradle runs in the gates with Kotlin incremental compilation on. A corrupted
# <module>/build/kotlin cache fails a compile with "Incremental compilation
# failed" and no source error, so the gate reports RED for a commit that builds;
# deleting those caches is the fix. gate_gradle builds as usual and, when the log
# shows a cache fault rather than a source error, keeps that log, deletes the
# clone's Kotlin caches and runs the command once more, so the gate reports the
# build's result rather than the cache's. A build that timed out waiting for a
# Gradle lock another build held, or in which Android lint itself crashed, also
# runs once more, with its caches kept. A source error, a failing test or a real
# lint finding beside either is the build's result and is not retried. build_crash
# is the list of what is retried. A client killed from outside (exit 143, 137 or
# 130 with no failure text in the log) is retried once too; the gate's own
# stop signal (TERM, INT or HUP) cancels that retry so a stopping gate does not
# start a build again. Source this file, then:
#
#   gate_gradle <clone> <log> <command...>
#
# A retry costs a full rebuild (2m02s for a desktop compile, against 1m14s
# incremental), so it only happens when the first build failed. Both attempts
# write through the log path a gate greps afterwards: a retry moves the first log
# to <log>-cache-fault.log, <log>-lock-timeout.log, <log>-lint-crash.log or
# <log>-stopped-from-outside.log and prints why it retried, and a run that never
# faults leaves only <log>.
#
# Agent runs (scripts/agents/heavy.sh and app tools/dev-build.sh) use
# agent_gradle for the same single retry: Gradle's local build cache is locked
# for the whole read or write of an entry, and under many concurrent builds a
# big entry on the shared disk can hold it past Gradle's fixed 60 s wait, which
# fails the run with "Timeout waiting to lock". agent_gradle streams the run's
# stdout and stderr to the caller separately while logging both, runs the
# command in its own process group so a TERM, INT or HUP to the wrapper reaches
# the command (and its children), and when the run failed only on that message
# keeps the first log as <log>-lock-timeout.log and runs the command once more.
# A source error or failing test beside the message, or a second timeout, is the
# run's result. The log tail stops a second after the command exits even when a
# background process still holds its output, so heavy.sh does not wait on that
# process. A nested wrapper sees VIPTV_GRADLE_LOCK_RETRY and runs its command
# without wrapping, so heavy.sh -> dev-build.sh retries the run once, not twice.
# Source this file, then:
#
#   agent_gradle <log> <command...>
#
# gate_gradle sets VIPTV_GRADLE_LOCK_RETRY for its attempts too, so a gate that
# runs heavy.sh keeps the gate's single retry rather than one per wrapper.
#
# The test is lib/kotlin-cache.test.sh.

kotlin_cache_fault() {
    local log=$1
    grep -q 'Incremental compilation failed' "$log" 2>/dev/null && return 0
    grep -q 'Kotlin compiler error' "$log" 2>/dev/null && ! grep -q '^e: file:' "$log" 2>/dev/null
}

real_failure() {
    grep -qE '^e: file:|There were failing tests|Lint found (fatal )?errors' "$1" 2>/dev/null
}

build_crash() {
    local log=$1
    if grep -q 'Timeout waiting to lock' "$log" 2>/dev/null && ! real_failure "$log"; then
        echo "lock-timeout another build held a Gradle lock"
    elif grep -q 'this is a bug in lint' "$log" 2>/dev/null && ! real_failure "$log"; then
        echo "lint-crash Android lint itself crashed"
    elif kotlin_cache_fault "$log"; then
        echo "cache-fault Kotlin incremental cache fault"
    fi
}

failure_text() {
    local log=$1
    real_failure "$log" && return 0
    grep -qE '^(FAILURE: Build failed|BUILD FAILED|\* What went wrong:|> There were failing tests)' "$log" 2>/dev/null
}

client_stopped() {
    local log=$1 code=$2
    case $code in 130|137|143) ;; *) return 1 ;; esac
    ! failure_text "$log"
}

lock_timeout_only() {
    grep -q 'Timeout waiting to lock' "$1" 2>/dev/null && ! real_failure "$1"
}

running() {
    local stat state
    read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    stat=${stat##*) }
    state=${stat%% *}
    [ "$state" != Z ]
}

alive() { kill -0 "$1" 2>/dev/null; }

restore_signal_traps() {
    local term=$1 int=$2 hup=$3
    if [ -n "$term" ]; then eval "$term"; else trap - TERM; fi
    if [ -n "$int" ]; then eval "$int"; else trap - INT; fi
    if [ -n "$hup" ]; then eval "$hup"; else trap - HUP; fi
}

agent_gradle() {
    local log=$1 code=0 first= dir= pout= perr= cmd_pid= sig= grace=0 attempt=1 had_m=0
    local old_term old_int old_hup
    shift
    if [ -n "${VIPTV_GRADLE_LOCK_RETRY:-}" ]; then
        "$@"
        return
    fi
    case $- in *m*) had_m=1 ;; esac
    old_term=$(trap -p TERM)
    old_int=$(trap -p INT)
    old_hup=$(trap -p HUP)
    trap 'sig=TERM; [ -z "$cmd_pid" ] || ! alive "$cmd_pid" || kill -s TERM -- "-$cmd_pid" 2>/dev/null || kill -s TERM "$cmd_pid" 2>/dev/null' TERM
    trap 'sig=INT; [ -z "$cmd_pid" ] || ! alive "$cmd_pid" || kill -s INT -- "-$cmd_pid" 2>/dev/null || kill -s INT "$cmd_pid" 2>/dev/null' INT
    trap 'sig=HUP; [ -z "$cmd_pid" ] || ! alive "$cmd_pid" || kill -s HUP -- "-$cmd_pid" 2>/dev/null || kill -s HUP "$cmd_pid" 2>/dev/null' HUP
    : > "$log"
    while :; do
        if [ -n "$sig" ]; then break; fi
        dir=$(mktemp -d "${TMPDIR:-/tmp}/viptv-agent-gradle-XXXXXX") || { code=1; break; }
        mkfifo "$dir/out" "$dir/err" || { rm -rf "$dir"; code=1; break; }
        tee -a "$log" < "$dir/out" &
        pout=$!
        tee -a "$log" < "$dir/err" >&2 &
        perr=$!
        grace=0
        set -m
        VIPTV_GRADLE_LOCK_RETRY=1 "$@" > "$dir/out" 2> "$dir/err" <&0 &
        cmd_pid=$!
        [ "$had_m" = 1 ] || set +m
        if [ -n "$sig" ]; then kill -s "$sig" -- "-$cmd_pid" 2>/dev/null || true; fi
        while :; do
            if wait "$cmd_pid"; then code=0; else code=$?; fi
            if [ "$code" -gt 128 ] && alive "$cmd_pid"; then continue; fi
            break
        done
        cmd_pid=
        while running "$pout" || running "$perr"; do
            if [ "$grace" -ge 20 ]; then break; fi
            sleep 0.05
            grace=$((grace + 1))
        done
        kill -TERM "$pout" "$perr" 2>/dev/null || true
        wait "$pout" "$perr" 2>/dev/null || true
        rm -rf "$dir"
        if [ -n "$sig" ]; then break; fi
        if [ "$code" = 0 ]; then break; fi
        if [ "$attempt" != 1 ]; then break; fi
        if ! lock_timeout_only "$log"; then break; fi
        first=${log%.log}-lock-timeout.log
        if [ "$first" = "$log" ]; then first=$log.lock-timeout; fi
        mv -f "$log" "$first"
        echo "gradle: another process held a Gradle lock past the wait (its log is $first); retried once"
        attempt=2
        : > "$log"
    done
    restore_signal_traps "$old_term" "$old_int" "$old_hup"
    if [ -n "$sig" ]; then kill -s "$sig" "$$" 2>/dev/null; fi
    return "$code"
}

clear_kotlin_caches() {
    [ -d "$1" ] || return 0
    find "$1" -mindepth 2 -maxdepth 3 -type d -path '*/build/kotlin' -exec rm -rf {} + 2>/dev/null
}

gate_gradle() {
    local clone=$1 log=$2 code crash reason first cleared= sig= old_term old_int old_hup
    shift 2
    old_term=$(trap -p TERM)
    old_int=$(trap -p INT)
    old_hup=$(trap -p HUP)
    trap 'sig=TERM' TERM
    trap 'sig=INT' INT
    trap 'sig=HUP' HUP
    VIPTV_GRADLE_LOCK_RETRY=1 "$@" > "$log" 2>&1
    code=$?
    if [ -n "$sig" ]; then
        restore_signal_traps "$old_term" "$old_int" "$old_hup"
        kill -s "$sig" "$$" 2>/dev/null
        return "$code"
    fi
    if [ "$code" != 0 ]; then
        read -r crash reason <<< "$(build_crash "$log")"
        if [ -z "$crash" ] && client_stopped "$log" "$code"; then
            crash=stopped-from-outside
        fi
        if [ -n "$crash" ]; then
            first=${log%.log}-$crash.log
            mv -f "$log" "$first"
            if [ "$crash" = cache-fault ]; then
                clear_kotlin_caches "$clone"
                cleared="deleted $clone's build/kotlin caches and "
            fi
            if [ "$crash" = stopped-from-outside ]; then
                echo "gate: the build was stopped from outside; trying once more (its log is $first)"
            else
                echo "gate: $reason (its log is $first); ${cleared}retried"
            fi
            VIPTV_GRADLE_LOCK_RETRY=1 "$@" > "$log" 2>&1
            code=$?
        fi
    fi
    if [ -n "$sig" ]; then
        restore_signal_traps "$old_term" "$old_int" "$old_hup"
        kill -s "$sig" "$$" 2>/dev/null
    else
        restore_signal_traps "$old_term" "$old_int" "$old_hup"
    fi
    return "$code"
}
