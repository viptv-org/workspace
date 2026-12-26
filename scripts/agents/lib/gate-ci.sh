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
# notes its commit, and gate_ci_covered <epoch> after it: merges that were on the
# branch by then are in the commit moved to (both lib/gate-run.sh).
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
# A scarce run that lost its place in the queue, was cancelled before it ran a
# step, or has its own job failed without reaching the build step named by
# GATE_CI_SCARCE_STEP, says nothing about the commit: it is re-queued on the
# gate's own initiative, except in a dry run (GATE_DRY_RUN), and then reported as
# no verdict with the job's link. A run that lost its place in the queue is
# re-queued as often as GitHub gives up on it: Macs are scarce and another place
# in line costs nothing. One cancelled before a step or failed at setup is
# re-queued only within its first GATE_CI_SETUP_ATTEMPTS attempts (2, as many as
# the app's macOS re-queue sweep reruns it).
# GATE_CI_SCARCE_STATE, GATE_CI_SCARCE_RUN, GATE_CI_SCARCE_ATTEMPT,
# GATE_CI_SCARCE_LINK and GATE_CI_SCARCE_LEFT then hold what gate_ci_scarce_left
# found, for the gate's message. A failure at or after that step is RED at once.
#
# While the commit in GATE_CI_SEEN still has no runner, gate_ci_follow moves on to
# a newer commit of the branch that contains it and whose every other job is green.
# It prefers one whose scarce run passed, then one whose run has a runner, then the
# newest, and reports it as waiting unless its scarce run passed. A newer commit
# that is red, unfinished or has no scarce run to wait for changes nothing. These
# moves don't count towards GATE_CI_MOVES. A scarce run that has a runner is never
# given up: its commit is kept, and neither that run nor the commit's other runs
# are force-cancelled.

GATE_CI_SETUP_ATTEMPTS=${GATE_CI_SETUP_ATTEMPTS:-2}

. "$(dirname -- "${BASH_SOURCE[0]}")/git-net.sh"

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
# commit is doing, as "<state> <run id> <attempt> <job link>". GitHub concludes a
# run that never got a runner as a failure, so the state comes from its jobs:
#   success    none    unreadable
#   waiting    no runner yet
#   lost       GitHub gave up looking for one, or a newer commit's run took its place
#   unstarted  somebody cancelled it before it ran a step
#   running    on a runner
#   cancelled  somebody or a newer run cancelled it on its runner
#   rerunning  an attempt failed and another one is unfinished
#   setup      the workflow's own job failed before it reached the build step, so it
#              says nothing about the commit
#   failed     a job failed at or after the build step, or was stopped on its runner
#              by anything but a cancel
# gate_ci_scarce_names names the workflow, its waiting job, the job that does the
# work (GATE_CI_SCARCE_RUN_JOB) and the step where the commit's own build or test
# starts (GATE_CI_SCARCE_STEP); only that job may be setup for a step failure, and
# without the step named its step failures are failed.
gate_ci_run_state() {
    local slug=$1 workflow=$2 sha=$3 run id attempt status conclusion jobs failed ran idle stopped idleurl stopurl job notes
    run=$(${GATE_GH:-gh} api "repos/$slug/actions/runs?head_sha=$sha&per_page=100" \
        --jq "[.workflow_runs[] | select(.name == \"$workflow\" and .event != \"pull_request\")] | sort_by(.id) | (map(select(.conclusion == \"success\")) | last) // last // empty | \"\(.id) \(.run_attempt) \(.status) \(.conclusion // \"-\")\"") || { echo unreadable - - -; return; }
    [ -n "$run" ] || { echo none - - -; return; }
    read -r id attempt status conclusion <<< "$run"
    [ "$conclusion" != success ] || { echo "success $id $attempt -"; return; }
    jobs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=all&per_page=100" \
        --jq '.jobs[] | select(.conclusion != "skipped") | "\(.run_attempt) \(.id) \(.conclusion // "-") \(if (.runner_id // 0) > 0 or ((.steps // []) | length) > 0 then "ran" else "idle" end) \(.html_url // "-")"') || { echo "unreadable $id $attempt -"; return; }
    IFS=, read -r failed ran idle stopped idleurl stopurl <<< "$(awk -v attempt="$attempt" '
        $4 == "ran" && ($3 == "failure" || $3 == "timed_out") { failed = 1 }
        $1 == attempt && $4 == "ran" { ran = 1 }
        $1 == attempt && $4 == "idle" && $3 == "cancelled" { idle = idle " " $2; if (idleurl == "") idleurl = $5 }
        $1 == attempt && $4 == "ran" && $3 == "cancelled" { stopped = stopped " " $2; if (stopurl == "") stopurl = $5 }
        END { print failed + 0 "," ran + 0 "," idle "," stopped "," idleurl "," stopurl }' <<< "$jobs")"
    if [ "$status" != completed ]; then
        case $failed$ran in 00) echo "waiting $id $attempt -" ;; 01) echo "running $id $attempt -" ;; *) echo "rerunning $id $attempt -" ;; esac
        return
    fi
    if [ "$failed" != 0 ]; then
        job=$(gate_ci_setup_run "$slug" "$id" "$attempt")
        case $job in
            unreadable) echo "unreadable $id $attempt -" ;;
            '') echo "failed $id $attempt -" ;;
            *) echo "setup $id $attempt $job" ;;
        esac
        return
    fi
    for job in $idle; do
        notes=$(${GATE_GH:-gh} api "repos/$slug/check-runs/$job/annotations" --jq '.[].message') || { echo "unreadable $id $attempt -"; return; }
        case $notes in *"was not acquired by Runner"*|*"higher priority waiting request"*) echo "lost $id $attempt $idleurl"; return ;; esac
    done
    for job in $stopped; do
        notes=$(${GATE_GH:-gh} api "repos/$slug/check-runs/$job/annotations" --jq '.[].message') || { echo "unreadable $id $attempt -"; return; }
        case $notes in *"The run was canceled"*|*"higher priority waiting request"*) echo "cancelled $id $attempt $stopurl"; return ;; esac
    done
    case $conclusion$ran$idle in
        cancelled0) echo "lost $id $attempt -" ;;
        cancelled0*) echo "unstarted $id $attempt $idleurl" ;;
        *) echo "failed $id $attempt -" ;;
    esac
}

# gate_ci_no_verdict <job json>: the job says nothing about the commit when it ran
# no step at all, or when it is the scarce workflow's own job and its build step
# GATE_CI_SCARCE_STEP is listed as skipped or not concluded. Any other job, and a
# job whose steps no longer list that step, is a verdict. Shared with
# lib/pr-green.sh.
gate_ci_no_verdict() {
    jq -e --arg job "${GATE_CI_SCARCE_RUN_JOB:-}" --arg build "${GATE_CI_SCARCE_STEP:-}" '
        ((.steps // []) | length) as $n
        | ([.steps // [] | .[] | select(.name == $build)] | first) as $build_step
        | if $n == 0 then true
          elif $job == "" or .name != $job or $build == "" then false
          elif $build_step == null then false
          else ($build_step.conclusion == null or $build_step.conclusion == "skipped") end' >/dev/null 2>&1 <<< "$1"
}

# gate_ci_setup_run <slug> <run id> <attempt>: the link of the first job that
# failed in <attempt>, when every one of them says nothing about the commit
# (gate_ci_no_verdict); nothing when one is a verdict, and unreadable when GitHub
# did not list them.
gate_ci_setup_run() {
    local slug=$1 id=$2 attempt=$3 jobs job link=
    case $attempt in ''|*[!0-9]*) return 0 ;; esac
    jobs=$(${GATE_GH:-gh} api "repos/$slug/actions/runs/$id/jobs?filter=all&per_page=100" \
        --jq ".jobs[] | select(.run_attempt == $attempt) | select(.conclusion == \"failure\" or .conclusion == \"timed_out\") | @json") || { echo unreadable; return; }
    while IFS= read -r job; do
        [ -n "$job" ] || continue
        gate_ci_no_verdict "$job" || return 0
        [ -n "$link" ] || link=$(jq -r '.html_url // ""' <<< "$job")
    done <<< "$jobs"
    echo "$link"
}

# gate_ci_scarce_names <repo>: the names of the repo's scarce workflow, the job of
# the main workflow that waits for it, the job of the scarce workflow that does the
# work, and the step where that job's own build or test starts. Unset for a repo
# without a scarce runner.
gate_ci_scarce_names() {
    case $1 in
        app) GATE_CI_SCARCE="iOS simulator" GATE_CI_SCARCE_JOB="wait for the iOS simulator run" GATE_CI_SCARCE_RUN_JOB="iOS simulator app and tests" GATE_CI_SCARCE_STEP="Build iOS simulator app" ;;
        *) unset GATE_CI_SCARCE GATE_CI_SCARCE_JOB GATE_CI_SCARCE_RUN_JOB GATE_CI_SCARCE_STEP ;;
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
    local why="it never got a runner"
    case ${3:-lost} in
        unstarted) why="it was cancelled before it ran a step" ;;
        setup) why="it failed before its build step" ;;
    esac
    [ -z "${GATE_DRY_RUN:-}" ] || return 0
    ${GATE_GH:-gh} api "repos/$1/actions/runs/$2/rerun" -X POST >/dev/null 2>&1 || return 0
    echo "gate: re-queued $GATE_CI_SCARCE run $2, $why"
}

gate_ci_weigh_scarce() {
    local seen= requeue=
    GATE_CI_SCARCE_STATE= GATE_CI_SCARCE_RUN= GATE_CI_SCARCE_ATTEMPT= GATE_CI_SCARCE_LINK= GATE_CI_SCARCE_LEFT=
    [ -n "${GATE_CI_SCARCE:-}" ] && [ -n "${GATE_CI_SCARCE_JOB:-}" ] || return 0
    case ${GATE_CI_SEEN:-} in "$3"|all) seen=1 ;; esac
    read -r GATE_CI_SCARCE_STATE GATE_CI_SCARCE_RUN GATE_CI_SCARCE_ATTEMPT GATE_CI_SCARCE_LINK <<< "$(gate_ci_scarce_left "$1" "$2" "$3" "${GATE_CI_URL##*/}")"
    case $GATE_CI_SCARCE_STATE in
        lost) requeue=1 ;;
        unstarted|setup) if [ "${GATE_CI_SCARCE_ATTEMPT:-1}" -le "$GATE_CI_SETUP_ATTEMPTS" ]; then requeue=1; fi ;;
    esac
    if [ -n "${requeue:-}" ]; then
        gate_ci_requeue "$1" "$GATE_CI_SCARCE_RUN" "$GATE_CI_SCARCE_STATE"
        GATE_CI_SCARCE_LEFT=$GATE_CI_SCARCE_STATE
        GATE_CI_SCARCE_STATE=waiting
    fi
    case $GATE_CI:$GATE_CI_SCARCE_STATE in
        *:waiting)
            if [ -z "$seen" ]; then GATE_CI=waiting
            elif [ "$GATE_CI" = failure ]; then GATE_CI=starved; fi ;;
        *:running)
            if [ -z "$seen" ] && [ "${GATE_CI_NEXT:-}" = "$3" ]; then GATE_CI=waiting
            elif [ "$GATE_CI" = failure ]; then GATE_CI=starved; fi ;;
        pending:broken) GATE_CI=failure ;;
        failure:unreadable) GATE_CI=pending ;;
        failure:success) GATE_CI=success ;;
        failure:lost|failure:unstarted|failure:setup|failure:cancelled|failure:none) GATE_CI=starved ;;
    esac
}

gate_ci_read() {
    local slug=$1 workflow=$2 sha=$3 clone=$4 committed result
    committed=$(git -C "$clone" log -1 --format=%ct "$sha" 2>/dev/null || echo 0)
    result=$(gate_ci_poll "$slug" "$workflow" "$sha")
    GATE_CI_SCARCE_STATE= GATE_CI_SCARCE_RUN= GATE_CI_SCARCE_ATTEMPT= GATE_CI_SCARCE_LINK= GATE_CI_SCARCE_LEFT=
    GATE_CI=${result%% *}
    GATE_CI_URL=${result#* }
    if [ "$GATE_CI" = none ] && [ $(( $(date +%s) - committed )) -lt "${GATE_CI_APPEAR:-600}" ]; then
        GATE_CI=pending
    fi
    case $GATE_CI in pending|failure) gate_ci_weigh_scarce "$slug" "$workflow" "$sha" ;; esac
}

# gate_ci <slug> <workflow> <sha> <clone> [<branch>]: with a branch it can also end
# as overtaken, with the commit that takes over in GATE_CI_NEXT.
gate_ci() {
    local slug=$1 workflow=$2 sha=$3 clone=$4 branch=${5:-} deadline
    deadline=$(( $(date +%s) + ${GATE_CI_WAIT:-3600} ))
    while :; do
        gate_ci_read "$slug" "$workflow" "$sha" "$clone"
        case $GATE_CI:$GATE_CI_SCARCE_STATE in pending:*|starved:waiting|starved:running) ;; *) break ;; esac
        if [ -n "$branch" ] && [ "${GATE_CI_SEEN:-}" = "$sha" ] && [ "$GATE_CI_SCARCE_STATE" = waiting ]; then
            gate_ci_target choosing
            if gate_ci_next "$slug" "$branch" "$sha" "$clone" "$workflow" &&
                gate_ci_end_run "$slug" "$GATE_CI_SCARCE_RUN" "$GATE_CI_SCARCE"; then
                GATE_CI=overtaken
                break
            fi
            gate_ci_target "$sha"
        fi
        [ "$(date +%s)" -lt "$deadline" ] || break
        sleep "${GATE_CI_POLL:-60}"
    done
    export GATE_CI GATE_CI_URL GATE_CI_SCARCE_STATE GATE_CI_SCARCE_RUN GATE_CI_SCARCE_ATTEMPT GATE_CI_SCARCE_LINK GATE_CI_SCARCE_LEFT
}

gate_ci_newer() {
    local clone=$1 branch=$2 sha=$3 newer
    git_net -C "$clone" fetch -q origin 2>/dev/null || return 1
    newer=$(git -C "$clone" rev-parse -q --verify "origin/$branch" 2>/dev/null) || return 1
    [ "$newer" != "$sha" ] || return 1
    git -C "$clone" merge-base --is-ancestor "$sha" "$newer" 2>/dev/null || return 1
    printf '%s\n' "$newer"
}

# gate_ci_next <slug> <branch> <sha> <clone> <workflow>: sets GATE_CI_NEXT to the
# commit that takes over from <sha>, and GATE_CI_NEXT_COVERS to the time up to which
# the branch's merges are in it. Fails when there is none.
gate_ci_next() {
    local slug=$1 branch=$2 sha=$3 clone=$4 workflow=$5 commit rank best=0 covers
    local GATE_CI GATE_CI_URL GATE_CI_SCARCE_STATE GATE_CI_SCARCE_RUN
    GATE_CI_NEXT=
    covers=$(date +%s.%N)
    gate_ci_newer "$clone" "$branch" "$sha" >/dev/null || return 1
    for commit in $(git -C "$clone" rev-list --first-parent "$sha..origin/$branch"); do
        git -C "$clone" merge-base --is-ancestor "$sha" "$commit" 2>/dev/null || continue
        GATE_DRY_RUN=1 gate_ci_read "$slug" "$workflow" "$commit" "$clone"
        case $GATE_CI:$GATE_CI_SCARCE_STATE in
            success:*|pending:success) rank=3 ;;
            *:running) rank=2 ;;
            waiting:*) rank=1 ;;
            *) rank=0 ;;
        esac
        if [ "$rank" -gt "$best" ]; then
            best=$rank GATE_CI_NEXT=$commit GATE_CI_NEXT_COVERS=$covers
        fi
        covers=$(git -C "$clone" log -1 --format=%ct "$commit")
    done
    [ -n "$GATE_CI_NEXT" ]
}

# gate_ci_no_runner <slug> <run id>: the run never got a runner. Fails when it has
# one, or when GitHub doesn't say.
gate_ci_no_runner() {
    local ran
    ran=$(${GATE_GH:-gh} api "repos/$1/actions/runs/$2/jobs?filter=latest&per_page=100" \
        --jq '[.jobs[] | select((.runner_id // 0) > 0 or ((.steps // []) | length) > 0)] | length') || return 1
    [ "$ran" = 0 ]
}

# gate_ci_end_run <slug> <run id> <its workflow>: force-cancels the run, unless it
# is a scarce run that has or may have a runner.
gate_ci_end_run() {
    [ "$3" != "${GATE_CI_SCARCE:-}" ] || gate_ci_no_runner "$1" "$2" || return 1
    ${GATE_GH:-gh} api "repos/$1/actions/runs/$2/force-cancel" -X POST >/dev/null 2>&1
}

# gate_ci_unfinished <slug> <branch> <sha> <clone> <workflow>...: the id, commit,
# workflow and address of each unfinished run of the commits before <sha>, the
# scarce workflow's first.
gate_ci_unfinished() {
    local slug=$1 branch=$2 tested=$3 clone=$4 id sha name url w
    shift 4
    ${GATE_GH:-gh} api "repos/$slug/actions/runs?branch=$branch&event=push&per_page=100" \
        --jq "[.workflow_runs[] | select(.status != \"completed\" and .event == \"push\" and .head_branch == \"${branch//\"/\\\"}\")] | sort_by(.name != \"${GATE_CI_SCARCE:-}\") | .[] | \"\(.id)\t\(.head_sha)\t\(.name)\t\(.html_url)\"" |
        while IFS=$'\t' read -r id sha name url; do
            [ "$sha" != "$tested" ] || continue
            for w in "$@"; do
                [ "$name" = "$w" ] || continue
                ! git -C "$clone" merge-base --is-ancestor "$sha" "$tested" 2>/dev/null || printf '%s\t%s\t%s\t%s\n' "$id" "$sha" "$name" "$url"
            done
        done
}

gate_ci_end_replaced() {
    local slug=$1 branch=$2 id sha name url kept=${GATE_CI_KEEP:-}
    while IFS=$'\t' read -r id sha name url; do
        [ -n "$id" ] || continue
        case $kept in *"$sha"*) continue ;; esac
        gate_ci_end_run "$slug" "$id" "$name" || {
            [ "$name" != "${GATE_CI_SCARCE:-}" ] || git -C "$4" merge-base --is-ancestor "$sha" "${GATE_CI_PASSED:-}" 2>/dev/null || kept="$kept $sha"
            continue
        }
        echo "gate $branch: ended replaced $name run for ${sha:0:7} ($url)"
    done <<< "$(gate_ci_unfinished "$@")"
}

# gate_ci_spared <gate's commit> <slug> <branch> <merged sha> <clone> <workflow>...:
# prints the commit that keeps its runs next to the gate's and the merged one: the
# oldest between them that is unfinished and not red. Prints none when the scarce run
# of a commit between them has a runner, because that commit keeps its runs already.
gate_ci_spared() {
    local noted=$1 slug=$2 merged=$4 clone=$5 workflow=$6 runs id sha name url
    local GATE_CI GATE_CI_URL GATE_CI_SCARCE_STATE GATE_CI_SCARCE_RUN
    shift
    runs=$(gate_ci_unfinished "$@")
    while IFS=$'\t' read -r id sha name url; do
        [ "$name" = "${GATE_CI_SCARCE:-}" ] && ! git -C "$clone" merge-base --is-ancestor "$sha" "$noted" 2>/dev/null || continue
        gate_ci_no_runner "$slug" "$id" || return 0
    done <<< "$runs"
    for sha in $(git -C "$clone" rev-list --first-parent --reverse "$noted..$merged" 2>/dev/null); do
        case $runs in *"$sha"*) ;; *) continue ;; esac
        git -C "$clone" merge-base --is-ancestor "$noted" "$sha" 2>/dev/null || continue
        GATE_DRY_RUN=1 gate_ci_read "$slug" "$workflow" "$sha" "$clone"
        case $GATE_CI in pending|waiting) echo "$sha"; return ;; esac
    done
}

# gate_ci_end_older <owner/repo> <branch> <merged sha> <clone> <workflow>...: after
# a merge, ends the runs of the commits before it, except the one the repo's gate
# tests, those whose scarce run has a runner, and gate_ci_spared's: merges faster
# than the checks then still leave a running gate a newer green commit to move to.
# The gate can't go back to a commit before its own, so of such a commit only a
# scarce run that has a runner goes on.
# Ends nothing while the gate's commit isn't known or when it changes meanwhile.
gate_ci_end_older() {
    local noted spared=
    noted=$(gate_noted "${1#*/}")
    case $noted in
        ''|choosing) return 0 ;;
        idle) ;;
        *) spared=$(gate_ci_spared "$noted" "$@") ;;
    esac
    [ "$(gate_noted "${1#*/}")" = "$noted" ] || return 0
    GATE_CI_KEEP="$noted $spared" GATE_CI_PASSED=$noted gate_ci_end_replaced "$@"
}

gate_ci_target() { :; }
gate_ci_covered() { :; }

gate_ci_checkout() {
    git -C "$1" checkout -q --detach "$3"
}

gate_ci_follow() {
    local slug=$1 branch=$2 sha=$3 clone=$4 workflow moves=0 limit=${GATE_CI_MOVES:-2} old newer covers why
    shift 4
    workflow=$1
    shift
    gate_ci_end_replaced "$slug" "$branch" "$sha" "$clone" "$workflow" "$@"
    while :; do
        gate_ci "$slug" "$workflow" "$sha" "$clone" "$branch"
        case $GATE_CI in
            overtaken)
                newer=$GATE_CI_NEXT covers=$GATE_CI_NEXT_COVERS
                why="$GATE_CI_SCARCE has no runner for ${sha:0:7}; moved to ${newer:0:7}, whose other checks are green" ;;
            cancelled)
                [ "$moves" -lt "$limit" ] || break
                gate_ci_target choosing
                covers=$(date +%s.%N)
                newer=$(gate_ci_newer "$clone" "$branch" "$sha") || { gate_ci_target "$sha"; break; }
                why="$workflow run for ${sha:0:7} was cancelled on CI; moved to ${newer:0:7}"
                moves=$((moves + 1)) ;;
            *) break ;;
        esac
        old=$sha
        gate_ci_checkout "$clone" "$old" "$newer" || return 2
        echo "gate $branch: $why"
        sha=$newer
        gate_ci_target "$sha"
        gate_ci_covered "$covers"
        gate_ci_end_replaced "$slug" "$branch" "$sha" "$clone" "$workflow" "$@"
    done
    case $GATE_CI in
        success|failure|pending|waiting|starved) ;;
        *) newer=$(gate_ci_newer "$clone" "$branch" "$sha") && gate_ci_end_replaced "$slug" "$branch" "$newer" "$clone" "$workflow" "$@" ;;
    esac
    GATE_CI_SHA=$sha
    export GATE_CI GATE_CI_URL GATE_CI_SHA
}
