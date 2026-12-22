#!/usr/bin/env bash
# Merge a /work PR and clean up its worktree and branches only once GitHub confirms the merge.
# An app PR merges only when "app checks" is among its checks and every check passed or was skipped.
# An app merge into edge ends the CI runs of older edge commits, except the one the app gate tests.
# Usage: scripts/agents/merge-pr.sh <repo> <pr>
set -euo pipefail
repo=$1 pr=$2
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/gate-run.sh"
. "$here/lib/gate-ci.sh"
read -r head branch base < <(gh pr view "$pr" -R "viptv-org/$repo" --json headRefOid,headRefName,baseRefName --jq '"\(.headRefOid) \(.headRefName) \(.baseRefName)"')
read -r summary checks < <(gh pr checks "$pr" -R "viptv-org/$repo" --json name,bucket --jq '(any(.[]; .name == "app checks" and .bucket == "pass") | tostring) + " " + ([.[]|select(.bucket!="pass" and .bucket!="skipping" and ((.bucket=="cancel" and (.name|contains("${{"))) | not))|"\(.name)=\(.bucket)"]|join(" "))' 2>/dev/null) || true
[ "$repo" != app ] || [ "${summary:-}" = true ] || checks="${checks:-app checks=missing}"
[ -z "$checks" ] || [ "${FORCE:-}" = 1 ] || { echo "NOT merged $repo#$pr: checks not green: $checks (FORCE=1 overrides)" >&2; exit 2; }
method=merge; case $repo in backend|design) method=squash ;; esac
merged=$(gh api -X PUT "repos/viptv-org/$repo/pulls/$pr/merge" -f merge_method=$method -f sha="$head" --jq '"\(.merged) \(.sha)"' 2>&1) || true
[ "${merged%% *}" = true ] || { echo "NOT merged $repo#$pr: $merged" >&2; exit 1; }
echo "merged $repo#$pr ($method)"
repo_dir=$ORG_ROOT/$repo; [ "$repo" = workspace ] && repo_dir=$WS_ROOT
cd "$repo_dir"
if [ "$repo/$base" = app/edge ]; then
    git fetch -q origin && gate_ci_end_older viptv-org/app edge "${merged#* }" "$repo_dir" "app checks" "iOS simulator" || true
fi
git push -q origin --delete "$branch" 2>/dev/null || true
wt=$(git worktree list --porcelain | awk -v b="refs/heads/$branch" '/^worktree /{w=$2} $0=="branch " b {print w}')
case $wt in
    "$ORG_ROOT"/.worktrees/?*/"$repo"|/tmp/viptv-wt/?*/"$repo")
        timeout 110 git worktree remove --force "$wt" || true
        parent=$(dirname "$wt")
        if [ -n "$(find "$parent" -mindepth 2 -maxdepth 2 -name .git 2>/dev/null)" ]; then
            echo "left $parent: it holds another worktree" >&2
        else
            case ${parent##*/} in
                "$repo"-*) rm -rf -- "$parent" ;;
                *) rmdir -- "$parent" 2>/dev/null || true ;;
            esac
        fi ;;
    "$ORG_ROOT"/.worktrees/?*)
        timeout 110 git worktree remove --force "$wt" || true ;;
    "") ;;
    *) echo "left $wt alone: not an agent worktree" >&2; wt= ;;
esac
git branch -D "$branch" >/dev/null 2>&1 || true
git worktree prune
"$WS_ROOT/scripts/agents/lib/prune-targets.sh" || true
echo "cleaned ${wt:-no worktree} and $branch"
