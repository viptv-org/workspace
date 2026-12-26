#!/usr/bin/env bash
# Merge a /work PR and clean up its worktree and branches only once GitHub confirms the merge.
# An app merge into edge ends the CI runs of older edge commits, except the one the app gate tests
# and any whose iOS run already has a macOS runner; before the gate's commit only that iOS run goes on.
# If no commit after the gate's has such a runner, the oldest unfinished one that isn't red keeps its
# runs too, so the gate gets a newer green commit.
# Usage: scripts/agents/merge-pr.sh <repo> <pr>
set -euo pipefail
repo=$1 pr=$2
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
. "$here/lib/gate-run.sh"
. "$here/lib/gate-ci.sh"
. "$here/lib/pr-green.sh"
case $repo in
    app) export GATE_CI_SCARCE="iOS simulator" GATE_CI_SCARCE_JOB="wait for the iOS simulator run" GATE_CI_SCARCE_STEP="Build iOS simulator app" ;;
esac
read -r head branch base < <(gh pr view "$pr" -R "viptv-org/$repo" --json headRefOid,headRefName,baseRefName --jq '"\(.headRefOid) \(.headRefName) \(.baseRefName)"')
checks=$(pr_green "$repo" "$pr") || [ "${FORCE:-}" = 1 ] || { echo "NOT merged $repo#$pr: checks not green: $checks (FORCE=1 overrides)" >&2; exit 2; }
method=merge; case $repo in backend|design) method=squash ;; esac
merged=$(gh api -X PUT "repos/viptv-org/$repo/pulls/$pr/merge" -f merge_method=$method -f sha="$head" --jq '"\(.merged) \(.sha)"' 2>&1) || true
[ "${merged%% *}" = true ] || { echo "NOT merged $repo#$pr: $merged" >&2; exit 1; }
echo "merged $repo#$pr ($method)"
repo_dir=$ORG_ROOT/$repo; [ "$repo" = workspace ] && repo_dir=$WS_ROOT
cd "$repo_dir"
if [ "$repo/$base" = app/edge ]; then
    git_net fetch -q origin && gate_ci_end_older viptv-org/app edge "${merged#* }" "$repo_dir" "app checks" "iOS simulator" || true
fi
git_net push -q origin --delete "$branch" 2>/dev/null || true
wt=$(git worktree list --porcelain | awk -v b="refs/heads/$branch" '/^worktree /{w=$2} $0=="branch " b {print w}')
if [ -n "$wt" ]; then
    rc=0
    remove_agent_worktree "$repo" "$wt" || rc=$?
    case $rc in
        0|2) ;;
        *) echo "left $wt alone: not an agent worktree" >&2; wt= ;;
    esac
fi
git branch -D "$branch" >/dev/null 2>&1 || true
git worktree prune
"$WS_ROOT/scripts/agents/lib/prune-targets.sh" || true
"$WS_ROOT/scripts/agents/lib/prune-tmp.sh" || true
echo "cleaned ${wt:-no worktree} and $branch"
