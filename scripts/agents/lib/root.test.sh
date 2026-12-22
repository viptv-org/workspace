#!/usr/bin/env bash
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root_sh=$here/root.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
gitx() { command git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

seed() {
    local ws=$1
    mkdir -p "$ws/scripts/agents/lib"
    cp "$root_sh" "$ws/scripts/agents/lib/root.sh"
    gitx init -q "$ws"
    gitx -C "$ws" add scripts/agents/lib/root.sh
    gitx -C "$ws" commit -q -m init
}

probe() {
    local ws=$1 org=$2 label=$3 got got_org got_ws
    got=$(CDPATH='' cd -- "$ws" && bash -c 'set -euo pipefail; . "$1"; printf "%s\n%s\n" "$ORG_ROOT" "$WS_ROOT"' _ "$ws/scripts/agents/lib/root.sh") ||
        { fail "$label: sourcing root.sh failed"; return; }
    got_org=$(sed -n 1p <<<"$got")
    got_ws=$(sed -n 2p <<<"$got")
    [ "$got_org" = "$org" ] || fail "$label: ORG_ROOT=$got_org, expected $org"
    [ "$got_ws" = "$ws" ] || fail "$label: WS_ROOT=$got_ws, expected $ws"
    [ -f "$got_org/.kmp-dev/config.env" ] || fail "$label: private config not under ORG_ROOT"
}

for base in "$tmp/plain" "$tmp/with space"; do
    mkdir -p "$base"

    org=$base/root-layout
    mkdir -p "$org/design" "$org/.kmp-dev"
    : > "$org/.kmp-dev/config.env"
    seed "$org"
    probe "$org" "$org" "$base workspace as root"

    org=$base/beside-layout/org
    mkdir -p "$org/design" "$org/workspace" "$org/.kmp-dev"
    : > "$org/.kmp-dev/config.env"
    seed "$org/workspace"
    probe "$org/workspace" "$org" "$base workspace beside design"

    org=$base/worktree-root/org
    mkdir -p "$org/design" "$org/.kmp-dev" "$org/.worktrees/x"
    : > "$org/.kmp-dev/config.env"
    seed "$org"
    gitx -C "$org" worktree add -q -b work "$org/.worktrees/x/workspace"
    probe "$org/.worktrees/x/workspace" "$org" "$base worktree of root-layout main"
    [ ! -e "$org/.worktrees/x/workspace/.kmp-dev" ] || fail "$base worktree grew its own .kmp-dev"

    org=$base/worktree-beside/org
    mkdir -p "$org/design" "$org/workspace" "$org/.kmp-dev" "$org/.worktrees/x"
    : > "$org/.kmp-dev/config.env"
    seed "$org/workspace"
    gitx -C "$org/workspace" worktree add -q -b work "$org/.worktrees/x/workspace"
    probe "$org/.worktrees/x/workspace" "$org" "$base worktree of beside-design main"
    [ ! -e "$org/.worktrees/x/workspace/.kmp-dev" ] || fail "$base worktree grew its own .kmp-dev"
done

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "root: ok"
