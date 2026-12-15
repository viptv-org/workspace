#!/usr/bin/env bash
# Checks prune-targets.sh: a per-issue target dir survives while any repo clone
# under the org root has a worktree for that issue, and is removed once none does.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

org=$tmp/org
targets=$tmp/fast
mkdir -p "$org" "$targets"
repo() {
    git init -q "$org/$1"
    git -C "$org/$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}
repo live
repo playback-gateway
repo workspace
mkdir -p "$org/.worktrees/live-4" "$org/.worktrees/playback-gateway-7"
git -C "$org/live" worktree add -q "$org/.worktrees/live-4/live"
git -C "$org/playback-gateway" worktree add -q "$org/.worktrees/playback-gateway-7/playback-gateway"
mkdir -p "$targets"/rust-target-live-4 "$targets"/rust-target-live-5 \
    "$targets"/rust-target-pg-7 "$targets"/rust-target-app-gate "$targets"/rust-target-viptv

. "$here/prune-targets.sh"
PRUNE_TARGET_ROOT=$targets PRUNE_ORG_ROOT=$org PRUNE_WS_ROOT=$org/workspace PRUNE_DISK_THRESHOLD=101 \
    prune_targets > "$tmp/out" 2>&1

[ -d "$targets/rust-target-live-4" ] || fail "a live worktree's target was removed"
[ -d "$targets/rust-target-pg-7" ] || fail "the pg alias of a playback-gateway worktree was removed"
[ -d "$targets/rust-target-app-gate" ] || fail "a gate cache was removed"
[ -d "$targets/rust-target-viptv" ] || fail "the shared agent target was removed"
[ ! -d "$targets/rust-target-live-5" ] || fail "a target with no worktree was kept"

if [ "$failures" -gt 0 ]; then cat "$tmp/out"; exit 1; fi
echo "prune-targets: ok"
