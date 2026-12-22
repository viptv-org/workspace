#!/usr/bin/env bash
# The batch gates' CI lookup: what GitHub Actions concluded for one workflow on
# one exact commit, moving a cancelled run to a newer commit of the branch, and
# ending replaced runs. Source this file, then:
#
#   gate_ci_follow <owner/repo> <branch> <sha> <clone> <workflow> [<replaced workflows>...]
#
# It sets GATE_CI to success, failure, cancelled, pending or none (and waiting or
# starved, see below), GATE_CI_URL to the deciding run and GATE_CI_SHA to the
# commit it ended on. A green run of the workflow on that SHA wins over any
# other run; while one is queued or running it waits (GATE_CI_WAIT seconds,
# default 3600, polling every GATE_CI_POLL, default 60) and returns pending if
# it outlasts that. A cancelled
# run moves the worktree to a newer commit of the branch that contains the
# gated commit, up to GATE_CI_MOVES (default 2) times; otherwise a cancelled
# run, like no run, is the gate's cue to run the suite itself. Unfinished runs
# of the branch for the named workflows that a newer commit replaced are
# force-cancelled, but never the run for the commit being waited for.
# gate_ci_target <choosing|sha> is called around every move, for a gate that
# notes its commit (lib/gate-run.sh).
# Pull-request runs never count:
# they test a merge commit, not the SHA. GATE_GH replaces the gh command; the
# test is lib/gate-ci.test.sh.
#
# A gate that can use a commit before a scarce runner is free sets
# GATE_CI_SCARCE to the workflow that needs that runner and GATE_CI_SCARCE_JOB
# to the job of <workflow> that waits for it. GATE_CI then also becomes:
#   waiting  every other job of <workflow> is green and the scarce run never got
#            a runner; not reported for the commit in GATE_CI_SEEN, which is
#            waited for like any other
#   starved  the same, but <workflow> gave up on the runner and failed: only
#            re-running its failed jobs can turn it green (GATE_CI_SEEN only)

gate_ci_poll() {
    local slug=$1 workflow=$2 sha=$3 runs
    runs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs?head_sha=$sha&per_page=100" \
        --jq ".workflow_runs[] | select(.name == \"$workflow\" and .event != \"pull_request\") | \"\(.status) \(.conclusion // \"-\") \(.html_url)\"") || {
        echo "pending unreadable"
        return
    }
    awk '
        $1 == "completed" && $2 == "success" { print "success", $3; found = 1; exit }
        $1 != "completed" && !pending { pending = $3 }
        $1 == "completed" && ($2 == "failure" || $2 == "timed_out") && !failed { failed = $3 }
        $1 == "completed" && $2 == "cancelled" && !cancelled { cancelled = $3 }
        END {
            if (found) exit
            if (pending) print "pending", pending
            else if (failed) print "failure", failed
            else if (cancelled) print "cancelled", cancelled
            else print "none", "-"
        }' <<< "$runs"
}

# gate_ci_run_state <slug> <workflow> <sha>: what the workflow's own run on that
# commit is doing, from its jobs: success, waiting (no runner yet, or GitHub gave
# up looking for one), running, failed, cancelled, none or unreadable. GitHub
# concludes a run that never got a runner as a failure, so the run's conclusion
# alone can't tell it from a red one. A failed attempt that is being re-run is
# running, whether or not the new attempt has a runner.
gate_ci_run_state() {
    local slug=$1 workflow=$2 sha=$3 run id attempt status conclusion jobs failed ran idle job notes
    run=$(${GATE_GH:-gh} api "repos/$slug/actions/runs?head_sha=$sha&per_page=100" \
        --jq "[.workflow_runs[] | select(.name == \"$workflow\" and .event != \"pull_request\")] | sort_by(.id) | (map(select(.conclusion == \"success\")) | last) // last // empty | \"\(.id) \(.run_attempt) \(.status) \(.conclusion // \"-\")\"") || { echo unreadable; return; }
    [ -n "$run" ] || { echo none; return; }
    read -r id attempt status conclusion <<< "$run"
    [ "$conclusion" != success ] || { echo success; return; }
    jobs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=all&per_page=100" \
        --jq '.jobs[] | select(.conclusion != "skipped") | "\(.run_attempt) \(.id) \(.conclusion // "-") \(if (.runner_id // 0) > 0 or ((.steps // []) | length) > 0 then "ran" else "idle" end)"') || { echo unreadable; return; }
    read -r failed ran idle <<< "$(awk -v attempt="$attempt" '
        $4 == "ran" && ($3 == "failure" || $3 == "timed_out") { failed = 1 }
        $1 == attempt && $4 == "ran" { ran = 1 }
        $1 == attempt && $4 == "idle" && $3 == "cancelled" { idle = idle " " $2 }
        END { print failed + 0, ran + 0, idle }' <<< "$jobs")"
    if [ "$status" != completed ]; then
        if [ "$failed$ran" = 00 ]; then echo waiting; else echo running; fi
        return
    fi
    [ "$failed" = 0 ] || { echo failed; return; }
    for job in $idle; do
        notes=$(${GATE_GH:-gh} api "repos/$slug/check-runs/$job/annotations" --jq '.[].message') || { echo unreadable; return; }
        case $notes in *"was not acquired by Runner"*) echo waiting; return ;; esac
    done
    if [ "$conclusion" = cancelled ]; then echo cancelled; else echo failed; fi
}

# gate_ci_only_scarce <slug> <workflow> <sha> <run id>: whether that run of the
# workflow lacks nothing but the scarce run, and that one has no runner.
gate_ci_only_scarce() {
    local slug=$1 workflow=$2 sha=$3 id=$4 ready
    [ -n "${GATE_CI_SCARCE:-}" ] && [ -n "${GATE_CI_SCARCE_JOB:-}" ] || return 1
    case $id in ''|*[!0-9]*) return 1 ;; esac
    ready=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=latest&per_page=100" \
        --jq "(.jobs | length) == .total_count and any(.jobs[]; .name == \"$GATE_CI_SCARCE_JOB\") and ([.jobs[] | select(.name != \"$GATE_CI_SCARCE_JOB\" and .name != \"$workflow\")] | length > 0 and all(.[]; .conclusion == \"success\" or .conclusion == \"skipped\"))") || return 1
    [ "$ready" = true ] || return 1
    [ "$(gate_ci_run_state "$slug" "$GATE_CI_SCARCE" "$sha")" = waiting ]
}

gate_ci() {
    local slug=$1 workflow=$2 sha=$3 clone=$4 committed deadline result
    committed=$(git -C "$clone" log -1 --format=%ct "$sha" 2>/dev/null || echo 0)
    deadline=$(( $(date +%s) + ${GATE_CI_WAIT:-3600} ))
    while :; do
        result=$(gate_ci_poll "$slug" "$workflow" "$sha")
        GATE_CI=${result%% *}
        GATE_CI_URL=${result#* }
        if [ "$GATE_CI" = none ] && [ $(( $(date +%s) - committed )) -lt "${GATE_CI_APPEAR:-600}" ]; then
            GATE_CI=pending
        fi
        case $GATE_CI in
        pending|failure)
            if gate_ci_only_scarce "$slug" "$workflow" "$sha" "${GATE_CI_URL##*/}"; then
                if [ "${GATE_CI_SEEN:-}" != "$sha" ]; then GATE_CI=waiting
                elif [ "$GATE_CI" = failure ]; then GATE_CI=starved; fi
            fi ;;
        esac
        [ "$GATE_CI" = pending ] || break
        [ "$(date +%s)" -lt "$deadline" ] || break
        sleep "${GATE_CI_POLL:-60}"
    done
    export GATE_CI GATE_CI_URL
}

gate_ci_newer() {
    local clone=$1 branch=$2 sha=$3 newer
    git -C "$clone" fetch -q origin 2>/dev/null || return 1
    newer=$(git -C "$clone" rev-parse -q --verify "origin/$branch" 2>/dev/null) || return 1
    [ "$newer" != "$sha" ] || return 1
    git -C "$clone" merge-base --is-ancestor "$sha" "$newer" 2>/dev/null || return 1
    printf '%s\n' "$newer"
}

gate_ci_end_replaced() {
    local slug=$1 branch=$2 tested=$3 clone=$4 runs id sha name url wanted w branchjq
    shift 4
    [ $# -gt 0 ] || return 0
    branchjq=${branch//\"/\\\"}
    runs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs?branch=$branch&event=push&per_page=100" \
        --jq ".workflow_runs[] | select(.status != \"completed\" and .event == \"push\" and .head_branch == \"$branchjq\") | \"\(.id)\t\(.head_sha)\t\(.name)\t\(.html_url)\"") || return 0
    while IFS=$'\t' read -r id sha name url; do
        [ -n "$id" ] || continue
        [ "$sha" != "$tested" ] && [ "$sha" != "${GATE_CI_KEEP:-}" ] || continue
        wanted=
        for w in "$@"; do
            [ "$name" = "$w" ] && wanted=1 && break
        done
        [ -n "$wanted" ] || continue
        git -C "$clone" merge-base --is-ancestor "$sha" "$tested" 2>/dev/null || continue
        ${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/force-cancel" -X POST >/dev/null 2>&1 || continue
        echo "gate $branch: ended replaced $name run for ${sha:0:7} ($url)"
    done <<< "$runs"
}

# gate_ci_end_older <owner/repo> <branch> <merged sha> <clone> <workflow>...: after
# a merge, ends the runs of the commits before it, except the one the repo's gate
# tests. Ends nothing while that commit isn't known.
gate_ci_end_older() {
    local noted
    noted=$(gate_noted "${1#*/}")
    case $noted in ''|choosing) return 0 ;; esac
    GATE_CI_KEEP=$noted gate_ci_end_replaced "$@"
}

gate_ci_target() { :; }

gate_ci_checkout() {
    git -C "$1" checkout -q --detach "$3"
}

gate_ci_follow() {
    local slug=$1 branch=$2 sha=$3 clone=$4 workflow moves=0 limit=${GATE_CI_MOVES:-2} old newer
    shift 4
    workflow=$1
    shift
    gate_ci_end_replaced "$slug" "$branch" "$sha" "$clone" "$workflow" "$@"
    while :; do
        gate_ci "$slug" "$workflow" "$sha" "$clone"
        [ "$GATE_CI" = cancelled ] || break
        [ "$moves" -lt "$limit" ] || break
        gate_ci_target choosing
        newer=$(gate_ci_newer "$clone" "$branch" "$sha") || { gate_ci_target "$sha"; break; }
        old=$sha
        gate_ci_checkout "$clone" "$old" "$newer" || return 2
        echo "gate $branch: $workflow run for ${old:0:7} was cancelled on CI; moved to ${newer:0:7}"
        sha=$newer
        gate_ci_target "$sha"
        moves=$((moves + 1))
        gate_ci_end_replaced "$slug" "$branch" "$sha" "$clone" "$workflow" "$@"
    done
    case $GATE_CI in
        success|failure|pending|waiting|starved) ;;
        *) newer=$(gate_ci_newer "$clone" "$branch" "$sha") && gate_ci_end_replaced "$slug" "$branch" "$newer" "$clone" "$workflow" "$@" ;;
    esac
    GATE_CI_SHA=$sha
    export GATE_CI GATE_CI_URL GATE_CI_SHA
}
