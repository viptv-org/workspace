#!/usr/bin/env bash
# merge-pr.sh worktree cleanup must never delete another worktree. Run: bash scripts/agents/tests/merge-pr-cleanup.sh
set -u
block=$(awk '/^case \$wt in/,/^esac/' "$(dirname "$0")/../merge-pr.sh")
run() {
    local repo=$1 wt=$2
    ORG_ROOT=$T
    git() { rm -rf -- "$wt"; }
    timeout() { shift; "$@"; }
    eval "$block"
}
fail=0
check() { if eval "$1"; then echo "ok: $2"; else echo "FAIL: $2"; fail=1; fi; }

T=$(mktemp -d)
mkdir -p "$T/.worktrees/tv-web-217/tv-web" "$T/.worktrees/tv-web-217/design"
touch "$T/.worktrees/tv-web-217/tv-web/.git" "$T/.worktrees/tv-web-217/design/.git"
run design "$T/.worktrees/tv-web-217/design" 2>/dev/null
check '[ -e "$T/.worktrees/tv-web-217/tv-web/.git" ]' "sibling worktree in a foreign folder survives"
check '[ ! -e "$T/.worktrees/tv-web-217/design" ]' "the merged worktree itself is removed"

T=$(mktemp -d)
mkdir -p "$T/.worktrees/app-1459/app"; touch "$T/.worktrees/app-1459/app/.git"
ln -s /nonexistent "$T/.worktrees/app-1459/design"
run app "$T/.worktrees/app-1459/app"
check '[ ! -e "$T/.worktrees/app-1459" ]' "claim folder with only a leftover symlink is deleted"

T=$(mktemp -d)
mkdir -p "$T/.worktrees/app-1459/app" "$T/.worktrees/app-1459/backend"
touch "$T/.worktrees/app-1459/app/.git" "$T/.worktrees/app-1459/backend/.git"
run app "$T/.worktrees/app-1459/app" 2>/dev/null
check '[ -e "$T/.worktrees/app-1459/backend/.git" ]' "claim folder holding another worktree is kept"

T=$(mktemp -d)
mkdir -p "$T/.worktrees/scratch/design"; touch "$T/.worktrees/scratch/design/.git"
run design "$T/.worktrees/scratch/design"
check '[ ! -e "$T/.worktrees/scratch" ]' "empty foreign parent is removed"
exit $fail
