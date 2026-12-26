#!/usr/bin/env bash
# Runs pr_green against a fake gh: only a listed, passed full check on a head
# commit with no unfinished workflow run is green.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/pr-green.sh"
failures=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
calls=$tmp/calls
ci_jobs=$here/ci-jobs.json
# job_fixture <check name> <bucket> <fixture[@attempt]>: the check's job, with its
# name and the attempt it ran as (1 unless the fixture says otherwise).
job_fixture() {
    local name=$1 fixture=$3 attempt=1
    case $fixture in
        *@*) attempt=${fixture##*@}; fixture=${fixture%@*} ;;
    esac
    case $fixture in
        \{*) jq -c --arg n "$name" --argjson a "$attempt" '. + {name: $n, run_attempt: $a}' <<< "$fixture" ;;
        *) jq -c --arg n "$name" --arg k "$fixture" --argjson a "$attempt" '.[$k] + {name: $n, run_attempt: $a}' "$ci_jobs" ;;
    esac
}

gh() {
    printf '%s\n' "$*" >> "$calls"
    case "$*" in
    "pr checks "*)
        [ -z "$note" ] || echo "$note" >&2
        [ -z "$answer" ] || echo "$answer"
        return "$status" ;;
    "pr view "*)
        [ "$sha_status" = 0 ] || return "$sha_status"
        echo "$head" ;;
    "run list "*)
        [ -z "$run_note" ] || echo "$run_note" >&2
        [ "$run_status" = 0 ] && echo "$run_list"
        return "$run_status" ;;
    api\ repos/*/actions/jobs/*)
        [ "$job_status" = 0 ] || return "$job_status"
        id=${2##*/}
        if [ -f "$tmp/job-$id" ]; then cat "$tmp/job-$id"; else printf '%s\n' "$job"; fi ;;
    *) echo "fake gh: unsupported call: $*" >&2; return 1 ;;
    esac
}

# says <what> <repo> <expected line> <name=bucket[=job fixture]>...
# A failing check's job is the named fixture of ci-jobs.json, or JSON of its own,
# with the check's name for the job's name, as GitHub reports a job as a check.
says() {
    local what=$1 repo=$2 want=$3 got code expected=1; shift 3
    rm -f "$tmp"/job-*
    if [ "${1:-}" != unlisted ]; then
        answer=$(i=0; for c in "$@"; do
            i=$((i + 1))
            jq -nc --arg c "$c" --arg link "https://github.com/viptv-org/$repo/actions/runs/1/job/1$i" \
                '$c | split("=") | {name: .[0], bucket: .[1], link: $link}'
            case $c in
                *=fail) job_fixture "${c%%=*}" fail sim-tests > "$tmp/job-1$i" ;;
                *=fail=*) job_fixture "${c%%=*}" fail "${c#*=fail=}" > "$tmp/job-1$i" ;;
            esac
        done | jq -sc .)
    fi
    : > "$calls"
    got=$(pr_green "$repo" 1); code=$?
    [ "$want" != green ] || expected=0
    echo "  $what: $got"
    [ "$got" = "$want" ] && [ "$code" = "$expected" ] || { echo "FAIL: $what: '$got' ($code), expected '$want' ($expected)" >&2; failures=$((failures + 1)); }
}

answer='' note='' status=0 head=head sha_status=0 run_list='[]' run_status=0 run_note='' job='{}' job_status=0
says "green" app green "app checks=pass" "iOS simulator app and tests=skipping"
grep -q '^run list .*--commit head ' "$calls" || { echo "FAIL: did not read the head commit's workflow runs" >&2; failures=$((failures + 1)); }
says "only the simulator jobs are listed" app "waiting: app checks has not reported" "end replaced simulator runs=pass" "iOS simulator app and tests=skipping"
says "the full check was skipped" app "waiting: app checks has not reported" "app checks=skipping" "x=pass"
says "nothing is listed" app "waiting: app checks has not reported"
status=8
says "a job is unfinished" app "waiting: b=pending" "a=fail" "b=pending"
! grep -q '^run list' "$calls" || { echo "FAIL: read workflow runs while the checks were not green" >&2; failures=$((failures + 1)); }
status=1
says "a job failed" app "failed: a=fail, app checks=fail" "a=fail" "app checks=fail" "b=pass"
! grep -q '^run list' "$calls" || { echo "FAIL: read workflow runs while the checks were not green" >&2; failures=$((failures + 1)); }
says "a job was cancelled" app "waiting: iOS simulator app and tests=cancel" "iOS simulator app and tests=cancel" "app checks=pass"

says "the simulator job ran no step" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail=sim-none" "app checks=pass"
says "the simulator job failed at its checkout" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail=sim-setup" "app checks=pass"
says "the simulator job whose tests failed" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail=sim-tests" "app checks=pass"
says "a setup failure on its second attempt" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail=sim-setup@2" "app checks=pass"
says "a setup failure on its third attempt" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail=sim-setup@3" "app checks=pass"
says "a job with no steps on its fifth attempt" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail=sim-none@5" "app checks=pass"
says "the simulator job whose tests hung" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail=sim-timeout" "app checks=pass"
says "the simulator job with its build step renamed" app "failed: iOS simulator app and tests=fail" \
    'iOS simulator app and tests=fail={"name":"x","conclusion":"failure","steps":[{"name":"Check out","conclusion":"success"},{"name":"Build the app","conclusion":"failure"}]}' "app checks=pass"
says "the simulator job that hung in its build step" app "failed: iOS simulator app and tests=fail" \
    'iOS simulator app and tests=fail={"name":"x","conclusion":"timed_out","steps":[{"name":"Build iOS simulator app","conclusion":"cancelled"},{"name":"Run iOS simulator tests","conclusion":"skipped"}]}' "app checks=pass"
says "another job with the simulator's steps" app "failed: Android host tests=fail" \
    "Android host tests=fail=sim-setup" "app checks=pass"
says "a failed Android host tests job" app "failed: Android host tests=fail" \
    "Android host tests=fail=android-host" "app checks=pass"
says "two jobs that failed" app "failed: a=fail, b=fail" \
    "a=fail" "b=fail" "app checks=pass"
job_status=1
says "a job GitHub does not list" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail=sim-setup" "app checks=pass"
job_status=0

says "the summary job beside a quiet simulator job" app \
    "waiting: iOS simulator app and tests, wait for the iOS simulator run, app checks says nothing about the commit" \
    "iOS simulator app and tests=fail=sim-setup" "wait for the iOS simulator run=fail=wait-ios" "app checks=fail=app-checks" \
    "compile Wasm JS main=pass"
says "the summary job alone" app "failed: app checks=fail" "app checks=fail=app-checks"
says "the summary job next to a verdict" app "failed: Android host tests=fail, app checks=fail" \
    "Android host tests=fail=android-host" "app checks=fail=app-checks"
says "one job failed and another was cancelled" app "failed: a=fail, b=cancel" "a=fail" "b=cancel" "app checks=pass"
status=0
says "a matrix job that never expanded" app green 'build ${{ matrix.os }}=cancel' "app checks=pass"
says "backend" backend green "backend checks=pass"
says "core" core green "core checks=pass"
says "tv-web" tv-web green "checks=pass" "hosting=skipping"
says "workspace" workspace green "script tests=pass"
says "another repo's full check" backend "waiting: backend checks has not reported" "app checks=pass"
says "a repo without a full check, one listed" design green "links=pass"
says "a repo nobody listed" elsewhere "unreadable: no full check is known for elsewhere" "x=pass"
answer='' status=1 note="no checks reported on the 'x' branch"
says "a repo without checks" design green unlisted
says "no checks where some are required" app "unreadable: GitHub did not list the checks" unlisted
note='net/http: TLS handshake timeout'
says "GitHub is unreachable" app "unreadable: GitHub did not list the checks" unlisted
says "GitHub is unreachable for a repo without checks" design "unreadable: GitHub did not list the checks" unlisted

note='' status=0 answer=''
run_list='[{"workflowName":"app checks","status":"completed"},{"workflowName":"iOS simulator","status":"queued"}]'
says "a job missing while its run is queued" app "waiting: iOS simulator=queued" "app checks=pass"
run_list='[{"workflowName":"app checks","status":"in_progress"},{"workflowName":"iOS simulator","status":"queued"}]'
says "two unfinished runs" app "waiting: app checks=in_progress, iOS simulator=queued" "app checks=pass" "iOS simulator app and tests=skipping"
run_list='[{"workflowName":"skipped docs","status":"completed","conclusion":"skipped"},{"workflowName":"app checks","status":"completed"}]'
says "a skipped run" app green "app checks=pass" "iOS simulator app and tests=skipping"
run_list='[]'
says "a repo with no workflows" design green "links=pass"
run_status=1 run_note='HTTP 502'
says "the workflow runs are unreadable" app "unreadable: GitHub did not list the workflow runs" "app checks=pass"
run_status=0 run_note=''
sha_status=1
says "the head commit is unreadable" app "unreadable: GitHub did not list the workflow runs" "app checks=pass"
sha_status=0

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo PASS
