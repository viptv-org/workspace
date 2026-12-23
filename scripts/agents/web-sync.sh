#!/usr/bin/env bash
# Keep the dev web app on the latest gate-tested app revision (the newest
# good/* tag), building in its own detached worktree so the main app clone
# stays on main; the dev kmp.sh stages the bundle into the k3s backend volume.
# A web app the gate already built from a commit newer than that tag stays.
# Shares <state>/.web-build.lock with the app gate, so neither builder can
# overwrite the other's staged bundle; a held lock skips the timer.
#
# Exit: 0 ok or skipped, 1 fetch or build failed, 2 setup problem.
# Overrides: WEB_SYNC_APP (default <org>/app), WEB_SYNC_STATE (default
# ~/.local/state/viptv-kmp), WEB_SYNC_WORKTREE (default
# /tmp/viptv-wt/web-sync/app, or <fast disk>/worktrees/web-sync/app when the
# fast disk is configured), WEB_SYNC_KMP (default <org>/.kmp-dev/kmp.sh),
# WEB_SYNC_KMP_CONFIG (default <org>/.kmp-dev/config.env), WEB_SYNC_HEAVY
# (default heavy.sh next to this script), WEB_SYNC_LOG (default
# <state>/logs/web-sync.log).
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
app=${WEB_SYNC_APP:-$ORG_ROOT/app}
state=${WEB_SYNC_STATE:-$HOME/.local/state/viptv-kmp}
if [ -n "${WEB_SYNC_WORKTREE:-}" ]; then wt=$WEB_SYNC_WORKTREE
else wt=$(shared_worktree_path web-sync app) || exit 2; fi
kmp=${WEB_SYNC_KMP:-$ORG_ROOT/.kmp-dev/kmp.sh}
kmp_config=${WEB_SYNC_KMP_CONFIG:-$ORG_ROOT/.kmp-dev/config.env}
heavy=${WEB_SYNC_HEAVY:-$here/heavy.sh}
log=${WEB_SYNC_LOG:-$state/logs/web-sync.log}

mkdir -p "$state/logs" || exit 2
exec 6>>"$state/.web-build.lock" || exit 2
if ! flock -n 6; then
    echo "web sync: another web build holds $state/.web-build.lock; skipping"
    exit 0
fi
[ -r "$kmp" ] || { echo "web sync: no kmp.sh at $kmp" >&2; exit 2; }
[ -r "$kmp_config" ] || { echo "web sync: no kmp config at $kmp_config" >&2; exit 2; }

git -C "$app" fetch -q --force origin --tags || { echo "web sync: fetch failed in $app" >&2; exit 1; }
tag=$(git -C "$app" tag -l 'good/*' --sort=-version:refname | head -1)
[ -n "$tag" ] || { echo "web sync: no good/* tags in $app; leaving the dev web app alone"; exit 0; }
target=$(git -C "$app" rev-parse --verify "refs/tags/$tag^{commit}") || exit 1
rev=$(cat "$state/web/REVISION" 2>/dev/null || true)
if [ "$rev" = "$target" ]; then
    echo "web sync: current $tag ${target:0:7}"
    exit 0
fi
if [ -n "$rev" ] && git -C "$app" merge-base --is-ancestor "$target" "$rev" 2>/dev/null; then
    echo "web sync: dev web is at ${rev:0:7}, newer than $tag ${target:0:7}; leaving it"
    exit 0
fi

if [ -d "$wt" ]; then
    git -C "$wt" checkout -q --detach "$target" || { echo "web sync: cannot check out $tag in $wt" >&2; exit 1; }
else
    mkdir -p "$(dirname "$wt")" || exit 2
    git -C "$app" worktree add -q --detach "$wt" "$target" || { echo "web sync: cannot add worktree $wt at $tag" >&2; exit 1; }
fi
if [ -f "$wt/.gitmodules" ]; then
    git -C "$wt" submodule update -q --init native/core || { echo "web sync: submodule update failed in $wt" >&2; exit 1; }
fi
if [ -f "$app/local.properties" ]; then
    cp "$app/local.properties" "$wt/local.properties" || exit 2
fi

run=$(mktemp -d) || exit 2
trap 'rm -rf "$run"' EXIT
cp "$kmp" "$run/kmp.sh" && chmod +x "$run/kmp.sh" || exit 2
printf 'source %q\nKMP_APP=%q\nKMP_STATE=%q\n' "$kmp_config" "$wt" "$state" > "$run/config.env" || exit 2

export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
export RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-1.98.0}
export LC_ALL=C
export VIPTV_HEAVY_PRIORITY=1
if [ -d "$ORG_ROOT/playback-gateway" ]; then
    export VIPTV_PLAYBACK_GATEWAY=${VIPTV_PLAYBACK_GATEWAY:-$ORG_ROOT/playback-gateway}
fi

echo "web sync: building $tag ${target:0:7} in $wt (log $log)"
if ! "$heavy" bash "$run/kmp.sh" build web > "$log" 2>&1; then
    echo "web sync: build failed for $tag ${target:0:7}; dev web stays ${rev:-unknown} (see $log)" >&2
    exit 1
fi
built=$(cat "$state/web/REVISION" 2>/dev/null || true)
if [ "$built" != "$target" ]; then
    echo "web sync: staged REVISION is ${built:-none}, expected ${target:0:7}; refusing" >&2
    exit 1
fi
printf '%s\n' "$target" > "$state/web-built-from" 2>/dev/null || true
echo "web sync: dev web is $tag ${target:0:7}"
