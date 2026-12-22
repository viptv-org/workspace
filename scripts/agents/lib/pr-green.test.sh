#!/usr/bin/env bash
# Runs pr_green against a fake gh: only a listed, passed full check is green.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/pr-green.sh"
failures=0

gh() { [ -z "$note" ] || echo "$note" >&2; [ -z "$answer" ] || echo "$answer"; return "$status"; }

# says <what> <repo> <expected line> <name=bucket>...
says() {
    local what=$1 repo=$2 want=$3 got code expected=1; shift 3
    if [ "${1:-}" != unlisted ]; then
        answer=$(for c in "$@"; do jq -nc --arg c "$c" '$c | split("=") | {name: .[0], bucket: .[1]}'; done | jq -sc .)
    fi
    got=$(pr_green "$repo" 1); code=$?
    [ "$want" != green ] || expected=0
    echo "  $what: $got"
    [ "$got" = "$want" ] && [ "$code" = "$expected" ] || { echo "FAIL: $what: '$got' ($code), expected '$want' ($expected)" >&2; failures=$((failures + 1)); }
}

answer='' note='' status=0
says "green" app green "app checks=pass" "iOS simulator app and tests=skipping"
says "only the simulator jobs are listed" app "waiting: app checks has not reported" "end replaced simulator runs=pass" "iOS simulator app and tests=skipping"
says "the full check was skipped" app "waiting: app checks has not reported" "app checks=skipping" "x=pass"
says "nothing is listed" app "waiting: app checks has not reported"
status=8
says "a job is unfinished" app "waiting: b=pending" "a=fail" "b=pending"
status=1
says "a job failed" app "failed: a=fail, app checks=fail" "a=fail" "app checks=fail" "b=pass"
says "a job was cancelled" app "waiting: iOS simulator app and tests=cancel" "iOS simulator app and tests=cancel" "app checks=pass"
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

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo PASS
