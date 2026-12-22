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
# A gate whose workflow waits for a scarce runner sets GATE_CI_SCARCE to the
# workflow that needs that runner and GATE_CI_SCARCE_JOB to the job of <workflow>
# that fails or waits until that one has passed. GATE_CI is then failure as soon as
# any other job of <workflow> failed, success once all of them and the scarce run
# are green, and can also become:
#   waiting  every other job of <workflow> is green and the scarce run never got
#            a runner; not reported for the commit in GATE_CI_SEEN (or any, with
#            GATE_CI_SEEN=all), which is waited for like any other
#   starved  <workflow> failed, but only for want of the scarce run's result. A
#            queued or running scarce run is waited for first
# A scarce run that lost its place in the queue is re-queued, except in a dry run
# (GATE_DRY_RUN). GATE_CI_SCARCE_STATE and GATE_CI_SCARCE_RUN then hold what
# gate_ci_scarce_left found, for the gate's message.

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
# commit is doing, and its id. GitHub concludes a run that never got a runner as a
# failure, so the state comes from its jobs:
#   success    none    unreadable
#   waiting    no runner yet
#   lost       GitHub gave up looking for one, or a newer commit's run took its place
#   evicted    somebody cancelled it before it got a runner
#   running    on a runner
#   cancelled  somebody or a newer run cancelled it on its runner
#   rerunning  an attempt failed and another one is unfinished
#   failed     a job failed, or was stopped on its runner by anything but a cancel
gate_ci_run_state() {
    local slug=$1 workflow=$2 sha=$3 run id attempt status conclusion jobs failed ran idle stopped job notes
    run=$(${GATE_GH:-gh} api "repos/$slug/actions/runs?head_sha=$sha&per_page=100" \
        --jq "[.workflow_runs[] | select(.name == \"$workflow\" and .event != \"pull_request\")] | sort_by(.id) | (map(select(.conclusion == \"success\")) | last) // last // empty | \"\(.id) \(.run_attempt) \(.status) \(.conclusion // \"-\")\"") || { echo unreadable -; return; }
    [ -n "$run" ] || { echo none -; return; }
    read -r id attempt status conclusion <<< "$run"
    [ "$conclusion" != success ] || { echo "success $id"; return; }
    jobs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=all&per_page=100" \
        --jq '.jobs[] | select(.conclusion != "skipped") | "\(.run_attempt) \(.id) \(.conclusion // "-") \(if (.runner_id // 0) > 0 or ((.steps // []) | length) > 0 then "ran" else "idle" end)"') || { echo "unreadable $id"; return; }
    IFS=, read -r failed ran idle stopped <<< "$(awk -v attempt="$attempt" '
        $4 == "ran" && ($3 == "failure" || $3 == "timed_out") { failed = 1 }
        $1 == attempt && $4 == "ran" { ran = 1 }
        $1 == attempt && $4 == "idle" && $3 == "cancelled" { idle = idle " " $2 }
        $1 == attempt && $4 == "ran" && $3 == "cancelled" { stopped = stopped " " $2 }
        END { print failed + 0 "," ran + 0 "," idle "," stopped }' <<< "$jobs")"
    if [ "$status" != completed ]; then
        case $failed$ran in 00) echo "waiting $id" ;; 01) echo "running $id" ;; *) echo "rerunning $id" ;; esac
        return
    fi
    [ "$failed" = 0 ] || { echo "failed $id"; return; }
    for job in $idle; do
        notes=$(${GATE_GH:-gh} api "repos/$slug/check-runs/$job/annotations" --jq '.[].message') || { echo "unreadable $id"; return; }
        case $notes in *"was not acquired by Runner"*|*"higher priority waiting request"*) echo "lost $id"; return ;; esac
    done
    for job in $stopped; do
        notes=$(${GATE_GH:-gh} api "repos/$slug/check-runs/$job/annotations" --jq '.[].message') || { echo "unreadable $id"; return; }
        case $notes in *"The run was canceled"*|*"higher priority waiting request"*) echo "cancelled $id"; return ;; esac
    done
    case $conclusion$ran$idle in
        cancelled0) echo "lost $id" ;;
        cancelled0*) echo "evicted $id" ;;
        *) echo "failed $id" ;;
    esac
}

# gate_ci_scarce_left <slug> <workflow> <sha> <run id>: gate_ci_run_state of the
# scarce run when that run of the workflow lacks nothing else; otherwise broken
# (another job failed), other (another job isn't green) or unreadable.
gate_ci_scarce_left() {
    local slug=$1 workflow=$2 sha=$3 id=$4 rest
    case $id in ''|*[!0-9]*) echo other -; return ;; esac
    rest=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=latest&per_page=100" \
        --jq "[.jobs[] | select(.name != \"$GATE_CI_SCARCE_JOB\" and .name != \"$workflow\")] as \$rest | if any(\$rest[]; .conclusion == \"failure\" or .conclusion == \"timed_out\") then \"broken\" elif (.jobs | length) == .total_count and any(.jobs[]; .name == \"$GATE_CI_SCARCE_JOB\") and (\$rest | length > 0 and all(.[]; .conclusion == \"success\" or .conclusion == \"skipped\")) then \"green\" else \"other\" end") || rest=unreadable
    [ "$rest" = green ] || { echo "$rest -"; return; }
    gate_ci_run_state "$slug" "$GATE_CI_SCARCE" "$sha"
}

gate_ci_requeue() {
    [ -z "${GATE_DRY_RUN:-}" ] || return 0
    ${GATE_GH:-gh} api "repos/$1/actions/runs/$2/rerun" -X POST >/dev/null 2>&1 || return 0
    echo "gate: re-queued $GATE_CI_SCARCE run $2, it never got a runner"
}

gate_ci_weigh_scarce() {
    local seen=
    GATE_CI_SCARCE_STATE= GATE_CI_SCARCE_RUN=
    [ -n "${GATE_CI_SCARCE:-}" ] && [ -n "${GATE_CI_SCARCE_JOB:-}" ] || return 0
    case ${GATE_CI_SEEN:-} in "$3"|all) seen=1 ;; esac
    read -r GATE_CI_SCARCE_STATE GATE_CI_SCARCE_RUN <<< "$(gate_ci_scarce_left "$1" "$2" "$3" "${GATE_CI_URL##*/}")"
    if [ "$GATE_CI_SCARCE_STATE" = lost ]; then
        gate_ci_requeue "$1" "$GATE_CI_SCARCE_RUN"
        GATE_CI_SCARCE_STATE=waiting
    fi
    case $GATE_CI:$GATE_CI_SCARCE_STATE in
        *:waiting)
            if [ -z "$seen" ]; then GATE_CI=waiting
            elif [ "$GATE_CI" = failure ]; then GATE_CI=starved; fi ;;
        pending:broken) GATE_CI=failure ;;
        failure:unreadable) GATE_CI=pending ;;
        failure:success) GATE_CI=success ;;
        failure:evicted|failure:running|failure:cancelled|failure:none) GATE_CI=starved ;;
    esac
}

gate_ci() {
    local slug=$1 workflow=$2 sha=$3 clone=$4 committed deadline result
    committed=$(git -C "$clone" log -1 --format=%ct "$sha" 2>/dev/null || echo 0)
    deadline=$(( $(date +%s) + ${GATE_CI_WAIT:-3600} ))
    while :; do
        result=$(gate_ci_poll "$slug" "$workflow" "$sha")
        GATE_CI_SCARCE_STATE= GATE_CI_SCARCE_RUN=
        GATE_CI=${result%% *}
        GATE_CI_URL=${result#* }
        if [ "$GATE_CI" = none ] && [ $(( $(date +%s) - committed )) -lt "${GATE_CI_APPEAR:-600}" ]; then
            GATE_CI=pending
        fi
        case $GATE_CI in pending|failure) gate_ci_weigh_scarce "$slug" "$workflow" "$sha" ;; esac
        case $GATE_CI:$GATE_CI_SCARCE_STATE in pending:*|starved:waiting|starved:running) ;; *) break ;; esac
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
