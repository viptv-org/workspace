#!/usr/bin/env bash
# The batch gates' CI lookup: what GitHub Actions concluded for one workflow on
# one exact commit. Source this file, then:
#
#   gate_ci <owner/repo> <workflow name> <sha> <clone>
#
# It sets GATE_CI to success, failure, pending or none and GATE_CI_URL to the
# deciding run. A green run of the workflow on that SHA wins over any other run;
# while one is queued or running it waits (GATE_CI_WAIT seconds, default 3600,
# polling every GATE_CI_POLL, default 60) and returns pending if it outlasts
# that. A commit younger than GATE_CI_APPEAR seconds (default 600) with no run
# yet is treated as one whose run has not been created. Pull-request runs never
# count: they test a merge commit, not the SHA. Cancelled or skipped runs mean
# none, the gate's cue to run the suite itself.
# GATE_GH replaces the gh command; the test is lib/gate-ci.test.sh.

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
        END {
            if (found) exit
            if (pending) print "pending", pending
            else if (failed) print "failure", failed
            else print "none", "-"
        }' <<< "$runs"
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
        [ "$GATE_CI" = pending ] || break
        [ "$(date +%s)" -lt "$deadline" ] || break
        sleep "${GATE_CI_POLL:-60}"
    done
    export GATE_CI GATE_CI_URL
}
