#!/usr/bin/env bash
# Claim an issue for /work: linked branch + worktree, assignee, claim comment.
# Usage: scripts/agents/claim.sh <repo> <issue> <kind>/<issue>-<slug>
set -euo pipefail
repo=$1 n=$2 branch=$3
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
wt=$(worktree_path "$repo" "$n")
link=$(worktree_link "$repo" "$n")
repo_dir=$ORG_ROOT/$repo; [ "$repo" = workspace ] && repo_dir=$WS_ROOT
me=$(gh api user -q .login)
others=$(gh issue view "$n" -R "viptv-org/$repo" --json assignees -q "[.assignees[].login | select(. != \"$me\")] | join(\",\")")
[ -z "$others" ] || { echo "$repo#$n is already claimed by $others; not claiming" >&2; exit 3; }
[ ! -e "$wt/.git" ] || { echo "$repo#$n already has a worktree at $wt ($(git -C "$wt" branch --show-current)); not claiming" >&2; exit 3; }
mkdir -p -- "$(dirname -- "$wt")"
cd "$repo_dir"
git fetch -q origin
# app and backend take unbuilt merges on edge; the batch gate promotes green edge to main.
base=main; case $repo in app|backend) base=edge ;; esac
if ! gh issue develop "$n" -R "viptv-org/$repo" --name "$branch" --base "$base" --checkout --worktree "$wt" >/dev/null; then
    echo "gh issue develop failed for $repo#$n; falling back to git worktree + push" >&2
    mkdir -p -- "$(dirname "$wt")"
    git worktree add -q -b "$branch" "$wt" "origin/$base" || { echo "fallback worktree add failed" >&2; exit 1; }
    git -C "$wt" push -q -u origin "$branch" || { echo "fallback push failed" >&2; exit 1; }
fi
if [ "$link" != "$(dirname -- "$wt")" ]; then
    [ -L "$link" ] && rm -f -- "$link"
    [ ! -e "$link" ] || { echo "$link exists and is not a symlink; not claiming" >&2; exit 3; }
    mkdir -p -- "$(dirname -- "$link")"
    ln -s -- "$(dirname -- "$wt")" "$link"
fi
gh issue edit "$n" -R "viptv-org/$repo" --add-assignee @me >/dev/null
gh issue comment "$n" -R "viptv-org/$repo" --body "Claimed by /work; branch $branch." >/dev/null
if [ "$repo" = app ]; then
    cp local.properties "$wt/"
    git -C "$wt" submodule update -q --init native/core
fi
echo "$repo#$n -> $wt ($(git -C "$wt" branch --show-current))"
