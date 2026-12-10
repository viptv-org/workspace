#!/usr/bin/env bash
# Checks heavy.sh: a command sees the slot it holds, a nested heavy.sh reuses
# that slot instead of taking another, a busy slot sends the command to the
# next one, and every start is logged with its wait.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
heavy=$here/../heavy.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export VIPTV_HEAVY_LOCK_DIR=$tmp VIPTV_HEAVY_LOG=$tmp/heavy.log VIPTV_HEAVY_SLOTS=2
unset VIPTV_HEAVY_SLOT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
free() { flock -n "$1" true; }

slot=$("$heavy" bash -c 'echo "$VIPTV_HEAVY_SLOT"')
[ "$slot" = "$tmp/viptv-heavy-build.lock" ] || fail "the command saw slot '$slot'"

nested=$("$heavy" "$heavy" bash -c 'flock -n "$0" true && echo free || echo held' "$tmp/viptv-heavy-build-2.lock")
[ "$nested" = free ] || fail "a nested heavy.sh took the second slot"

flock "$tmp/viptv-heavy-build.lock" sleep 2 &
holder=$!
sleep 0.3
second=$("$heavy" bash -c 'echo "$VIPTV_HEAVY_SLOT"')
[ "$second" = "$tmp/viptv-heavy-build-2.lock" ] || fail "with slot 1 busy the command got '$second'"
wait "$holder"
free "$tmp/viptv-heavy-build.lock" || fail "slot 1 stayed held"

lines=$(grep -c ' waited=[0-9]*s ' "$tmp/heavy.log")
[ "$lines" = 3 ] || fail "expected 3 logged starts, got $lines: $(cat "$tmp/heavy.log")"
grep -q 'slot=2 waited=0s' "$tmp/heavy.log" || fail "the busy-slot start was not logged as slot 2"

[ "$failures" = 0 ] && echo "heavy.sh: all checks passed"
exit "$failures"
