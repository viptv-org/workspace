#!/usr/bin/env bash
# A fake GitHub for the gate tests. Source this file, then:
#
#   fake_github <dir>                          # exports GATE_GH and FAKE_GITHUB
#   fake_checks <sha> <id> <app checks> <ios>  # the commit's two workflow runs
#
# <app checks>: ios-left (only the job that waits for iOS is unfinished),
#   job-left, job-red, no-ios (that job failed for want of a result), no-ios-red
#   (another job failed too), green, red, cancelled.
# <ios>: queued, behind (its concurrency group is taken), lost (GitHub gave up
#   finding a runner), lost-again (the same on its third attempt), requeued (queued
#   again after that), running, green, red (its simulator tests failed),
#   red-requeued, setup (its job failed at checkout), setup-twice (the same on its
#   second attempt), setup-again (the same on its third attempt), evicted (a newer
#   commit's run replaced it), withdrawn (cancelled while its job was queued),
#   withdrawn-again (the same on its third attempt), stopped (cancelled on its
#   runner), overran (GitHub stopped it at its time limit), timeout (its simulator
#   tests hung), none.
#
# The jobs' steps come from ci-jobs.json next to this file: sim-setup, sim-tests,
# sim-timeout and sim-none are the simulator job's real steps with the failing,
# timed-out or missing attempt marked, and android-host, wait-ios and app-checks
# are real failed jobs of other work. red, setup and timeout use them; the rest get
# one step named "step" with the job's conclusion.
#
# $FAKE_GITHUB/reruns lists the runs that were re-queued, $FAKE_GITHUB/ended those
# that were force-cancelled. Every commit's runs are pushes to edge. A re-queue
# advances the run's attempt to queued, as GitHub does.
# $FAKE_GITHUB/at-<n>, when executable, runs before the n-th lookup of a commit's
# runs, so a test can change the answers while a gate waits.

ci_jobs=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ci-jobs.json

fake_github() {
    FAKE_GITHUB=$1 GATE_GH=$1/gh
    export FAKE_GITHUB GATE_GH
    rm -rf "$1" && mkdir -p "$1"
    cat > "$GATE_GH" <<'SH'
#!/usr/bin/env bash
answer() { [ -f "$1" ] || { echo "fake gh: no $1" >&2; exit 1; }; jq -r "$2" "$1"; }
echo "$*" >> "$FAKE_GITHUB/calls"
url=${2#repos/*/*/}
case $url in
actions/runs\?head_sha=*)
    n=$(( $(cat "$FAKE_GITHUB/lookups" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_GITHUB/lookups"
    [ ! -x "$FAKE_GITHUB/at-$n" ] || "$FAKE_GITHUB/at-$n"
    sha=${url#*head_sha=}; answer "$FAKE_GITHUB/runs-${sha%%&*}" "$4" ;;
actions/runs\?branch=*) cat "$FAKE_GITHUB"/runs-* 2>/dev/null | jq -s '{workflow_runs: map(.workflow_runs[])}' | jq -r "$4" ;;
actions/runs/*/force-cancel) id=${url#actions/runs/}; echo "${id%%/*}" >> "$FAKE_GITHUB/ended" ;;
actions/runs/*/jobs\?filter=all*) id=${url#actions/runs/}; answer "$FAKE_GITHUB/jobs-${id%%/*}" "$4" ;;
actions/runs/*/jobs\?filter=latest*)
    id=${url#actions/runs/}; id=${id%%/*}
    jq '(.jobs | map(.run_attempt) | max) as $last | .jobs |= map(select(.run_attempt == $last)) | .total_count = (.jobs | length)' \
        "$FAKE_GITHUB/jobs-$id" > "$FAKE_GITHUB/latest-$id" && answer "$FAKE_GITHUB/latest-$id" "$4" ;;
actions/runs/*/rerun)
    id=${url#actions/runs/}; id=${id%%/*}
    echo "$id" >> "$FAKE_GITHUB/reruns"
    f=$FAKE_GITHUB/jobs-$id
    if [ -f "$f" ]; then
        jq '(.jobs | map(.run_attempt) | max) as $a
            | .jobs |= map(.run_attempt = ($a + 1)
                           | if .conclusion == "skipped" then . else .status = "queued" | .conclusion = null | .runner_id = 0 | .steps = [] end)' \
            "$f" > "$f.new" && mv "$f.new" "$f"
    fi
    for r in "$FAKE_GITHUB"/runs-*; do
        jq --argjson id "$id" 'if any(.workflow_runs[]; .id == $id)
            then .workflow_runs |= map(if .id == $id then .run_attempt += 1 | .status = "queued" | .conclusion = null else . end)
            else . end' "$r" > "$r.new" && mv "$r.new" "$r"
    done ;;
check-runs/*/annotations) id=${url#check-runs/}; answer "$FAKE_GITHUB/notes-${id%%/*}" "$4" ;;
*) echo "fake gh: unsupported call: $*" >&2; exit 1 ;;
esac
SH
    chmod +x "$GATE_GH"
}

_fake_run() {
    jq -nc --argjson id "$1" --arg name "$2" --argjson attempt "$3" --arg status "$4" --arg conclusion "$5" --arg sha "$6" \
        '{id: $id, name: $name, event: "push", head_branch: "edge", head_sha: $sha, run_attempt: $attempt, status: $status,
          conclusion: (if $conclusion == "-" then null else $conclusion end), html_url: "https://ci/runs/\($id)"}'
}

fake_job_steps() { if [ -z "$1" ]; then echo '[]'; else jq -c --arg k "$1" '.[$k].steps' "$ci_jobs"; fi; }

_fake_job() {
    jq -nc --argjson id "$1" --argjson attempt "$2" --arg status "$3" --arg conclusion "$4" --argjson runner "$5" --arg name "$6" --argjson steps "${7:-[]}" \
        '{id: $id, run_attempt: $attempt, status: $status, name: $name, runner_id: $runner,
          conclusion: (if $conclusion == "-" then null else $conclusion end),
          html_url: "https://ci/jobs/\($id)",
          steps: (if $runner == 0 then []
                  elif ($steps | length) > 0 then $steps
                  else [{number: 1, name: "step", conclusion: (if $conclusion == "-" then null else $conclusion end)}] end)}'
}

_fake_jobs() { jq -s '{total_count: length, jobs: .}' > "$FAKE_GITHUB/jobs-$1.new" && mv "$FAKE_GITHUB/jobs-$1.new" "$FAKE_GITHUB/jobs-$1"; }

fake_checks() {
    local sha=$1 id=$2 app=$3 ios=$4 status=in_progress conclusion=- job='completed success 7' wait='in_progress - 7' summary='' run
    local ios_id=$(( $2 + 1 )) sim='iOS simulator app and tests'
    case $app in
        ios-left) ;;
        job-left) job='in_progress - 7' ;;
        job-red) job='completed failure 7' ;;
        no-ios) status=completed conclusion=failure wait='completed failure 7' summary='completed failure 7' ;;
        no-ios-red) status=completed conclusion=failure job='completed failure 7' wait='completed failure 7' summary='completed failure 7' ;;
        red) status=completed conclusion=failure job='completed failure 7' wait='completed success 7' summary='completed failure 7' ;;
        green) status=completed conclusion=success wait='completed success 7' summary='completed success 7' ;;
        cancelled) status=completed conclusion=cancelled wait='completed cancelled 7' ;;
    esac
    {
        _fake_job "${id}01" 1 completed success 7 'compile Wasm JS main'
        _fake_job "${id}02" 1 $job 'desktop test shard 0'
        _fake_job "${id}03" 1 completed skipped 0 'native/core forward only'
        _fake_job "${id}04" 1 $wait 'wait for the iOS simulator run'
        [ -z "$summary" ] || _fake_job "${id}05" 1 $summary 'app checks'
    } | _fake_jobs "$id"
    run=$(_fake_run "$id" 'app checks' 1 "$status" "$conclusion" "$sha")

    local attempt=1 first='' last='queued - 0' how=
    status=queued conclusion=-
    echo '[{"message":"macOS runners may experience longer queue times"}]' > "$FAKE_GITHUB/notes-${ios_id}01"
    case $ios in
        queued) ;;
        behind) status=pending last= ;;
        lost) status=completed conclusion=failure last='completed cancelled 0' ;;
        lost-again) attempt=3 status=completed conclusion=failure last='completed cancelled 0' ;;
        requeued) attempt=2 first='completed cancelled 0' ;;
        running) status=in_progress last='in_progress - 7' ;;
        green) status=completed conclusion=success last='completed success 7' ;;
        red) status=completed conclusion=failure last='completed failure 7' how=sim-tests ;;
        red-requeued) attempt=2 first='completed failure 7' how=sim-tests ;;
        setup) status=completed conclusion=failure last='completed failure 7' how=sim-setup ;;
        setup-twice) attempt=2 status=completed conclusion=failure last='completed failure 7' how=sim-setup ;;
        setup-again) attempt=3 status=completed conclusion=failure last='completed failure 7' how=sim-setup ;;
        timeout) status=completed conclusion=failure last='completed timed_out 7' how=sim-timeout ;;
        evicted) status=completed conclusion=cancelled last= ;;
        withdrawn) status=completed conclusion=cancelled last='completed cancelled 0' ;;
        withdrawn-again) attempt=3 status=completed conclusion=cancelled last='completed cancelled 0' ;;
        stopped|overran) status=completed conclusion=cancelled last='completed cancelled 7' ;;
        none) echo "$run" | jq -s '{workflow_runs: .}' > "$FAKE_GITHUB/runs-$sha"; return ;;
    esac
    case $ios in stopped|withdrawn)
        echo '[{"message":"The run was canceled by @someone."}]' > "$FAKE_GITHUB/notes-${ios_id}01" ;;
    esac
    case $ios in lost|requeued)
        echo '[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]' > "$FAKE_GITHUB/notes-${ios_id}01" ;;
    esac
    case $ios in withdrawn-again)
        echo '[{"message":"The run was canceled by @someone."}]' > "$FAKE_GITHUB/notes-${ios_id}03" ;;
    esac
    case $ios in lost-again)
        echo '[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]' > "$FAKE_GITHUB/notes-${ios_id}03" ;;
    esac
    {
        [ -z "$first" ] || _fake_job "${ios_id}01" 1 $first "$sim" "$(fake_job_steps "$how")"
        [ -z "$last" ] || _fake_job "${ios_id}0$attempt" "$attempt" $last "$sim" "$(fake_job_steps "$how")"
        [ -z "$last" ] || _fake_job "${ios_id}09" "$attempt" completed skipped 0 'end replaced simulator runs'
    } | _fake_jobs "$ios_id"
    { echo "$run"; _fake_run "$ios_id" 'iOS simulator' "$attempt" "$status" "$conclusion" "$sha"; } |
        jq -s '{workflow_runs: .}' > "$FAKE_GITHUB/runs-$sha"
}
