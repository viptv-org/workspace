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
        printf '%s\n' "$job" ;;
    *) echo "fake gh: unsupported call: $*" >&2; return 1 ;;
    esac
}

# says <what> <repo> <expected line> <name=bucket>...
says() {
    local what=$1 repo=$2 want=$3 got code expected=1; shift 3
    if [ "${1:-}" != unlisted ]; then
        answer=$(i=0; for c in "$@"; do
            i=$((i + 1))
            jq -nc --arg c "$c" --arg link "https://github.com/viptv-org/$repo/actions/runs/1/job/1$i" \
                '$c | split("=") | {name: .[0], bucket: .[1], link: $link}'
        done | jq -sc .)
    fi
    : > "$calls"
    got=$(pr_green "$repo" 1); code=$?
    [ "$want" != green ] || expected=0
    echo "  $what: $got"
    [ "$got" = "$want" ] && [ "$code" = "$expected" ] || { echo "FAIL: $what: '$got' ($code), expected '$want' ($expected)" >&2; failures=$((failures + 1)); }
}

red='{"steps": [{"number": 1, "name": "Run actions/checkout@v7", "conclusion": "success"}, {"number": 2, "name": "Build iOS simulator app", "conclusion": "success"}, {"number": 3, "name": "Run iOS simulator tests", "conclusion": "failure"}]}'
answer='' note='' status=0 head=head sha_status=0 run_list='[]' run_status=0 run_note='' job=$red job_status=0
export GATE_CI_SCARCE_STEP="Build iOS simulator app"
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

job='{"steps": []}'
says "a failing job that ran no step" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail" "app checks=pass"
job='{"steps": [{"number": 1, "name": "Set up job", "conclusion": "success"}, {"number": 2, "name": "Run actions/checkout@v7", "conclusion": "failure"}]}'
says "a job that failed at its checkout" app "waiting: iOS simulator app and tests says nothing about the commit" \
    "iOS simulator app and tests=fail" "app checks=pass"
job=$red
says "a job whose simulator tests failed" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail" "app checks=pass"
says "two jobs that failed" app "failed: a=fail, b=fail" \
    "a=fail" "b=fail" "app checks=pass"
job_status=1
says "a job GitHub does not list" app "failed: iOS simulator app and tests=fail" \
    "iOS simulator app and tests=fail" "app checks=pass"
job_status=0 job=$red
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
