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
# to <log>-cache-fault.log, <log>-lock-timeout.log or <log>-lint-crash.log and
# prints why it retried, and a run that never faults leaves only <log>.
#
# Agent runs (scripts/agents/heavy.sh and app tools/dev-build.sh) use
# agent_gradle for the same single retry: Gradle's local build cache is locked
# for the whole read or write of an entry, and under many concurrent builds a
# big entry on the shared disk can hold it past Gradle's fixed 60 s wait, which
# fails the run with "Timeout waiting to lock". agent_gradle streams the run's
# output through tee, and when the run failed only on that message it keeps the
# first log as <log>-lock-timeout.log and runs the command once more. A source
# error or failing test beside the message, or a second timeout, is the run's
# result. A nested wrapper sees VIPTV_GRADLE_LOCK_RETRY and runs its command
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

agent_gradle() {
    local log=$1 code=0 first had_pipefail=0
    shift
    if [ -n "${VIPTV_GRADLE_LOCK_RETRY:-}" ]; then
        "$@"
        return
    fi
    shopt -qo pipefail && had_pipefail=1
    set -o pipefail
    VIPTV_GRADLE_LOCK_RETRY=1 "$@" 2>&1 | tee "$log" || code=${PIPESTATUS[0]}
    [ "$had_pipefail" = 1 ] || set +o pipefail
    [ "$code" = 0 ] && return 0
    lock_timeout_only "$log" || return "$code"
    first=${log%.log}-lock-timeout.log
    [ "$first" != "$log" ] || first=$log.lock-timeout
    mv -f "$log" "$first"
    echo "gradle: another process held a Gradle lock past the wait (its log is $first); retried once"
    code=0
    set -o pipefail
    VIPTV_GRADLE_LOCK_RETRY=1 "$@" 2>&1 | tee "$log" || code=${PIPESTATUS[0]}
    [ "$had_pipefail" = 1 ] || set +o pipefail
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
    eval "$old_term"
    eval "$old_int"
    eval "$old_hup"
    if [ -n "$sig" ]; then
        kill -s "$sig" "$$" 2>/dev/null
        return "$code"
    fi
    [ $code = 0 ] && return 0
    read -r crash reason <<< "$(build_crash "$log")"
    if [ -z "$crash" ] && client_stopped "$log" "$code"; then
        crash=stopped-from-outside
    fi
    [ -n "$crash" ] || return $code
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
}
