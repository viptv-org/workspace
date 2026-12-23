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
parent=$(dirname -- "$wt")
# A refused claim leaves no branch, worktree, folder or assignment behind.
for p in "$wt" "$link/$repo"; do
    [ ! -e "$p/.git" ] || { echo "$repo#$n already has a worktree at $p ($(git -C "$p" branch --show-current)); not claiming" >&2; exit 3; }
done
if [ -L "$link" ]; then
    if [ "$link" = "$parent" ]; then
        echo "$link is a symlink, not a claim folder; not claiming" >&2
        exit 3
    fi
    if [ -e "$link" ] && [ "$(realpath -m -- "$link")" != "$(realpath -m -- "$parent")" ]; then
        echo "$link points at $(realpath -m -- "$link"); not claiming" >&2
        exit 3
    fi
    rm -f -- "$link"
elif [ -e "$link" ]; then
    if [ -d "$link" ] && [ -z "$(ls -A -- "$link")" ]; then
        rmdir -- "$link" || { echo "$link could not be removed; not claiming" >&2; exit 3; }
    else
        echo "$link holds no worktree; not claiming" >&2
        exit 3
    fi
fi
mkdir -p -- "$parent"
cd "$repo_dir"
git fetch -q origin
# app and backend take unbuilt merges on edge; the batch gate promotes green edge to main.
base=main; case $repo in app|backend) base=edge ;; esac
if ! gh issue develop "$n" -R "viptv-org/$repo" --name "$branch" --base "$base" --checkout --worktree "$wt" >/dev/null; then
    echo "gh issue develop failed for $repo#$n; falling back to git worktree + push" >&2
    git worktree add -q -b "$branch" "$wt" "origin/$base" || { echo "fallback worktree add failed" >&2; exit 1; }
    git -C "$wt" push -q -u origin "$branch" || { echo "fallback push failed" >&2; exit 1; }
fi
if [ "$link" != "$parent" ]; then
    mkdir -p -- "$(dirname -- "$link")"
    ln -s -- "$parent" "$link"
fi
gh issue edit "$n" -R "viptv-org/$repo" --add-assignee @me >/dev/null
gh issue comment "$n" -R "viptv-org/$repo" --body "Claimed by /work; branch $branch." >/dev/null
if [ "$repo" = app ]; then
    cp local.properties "$wt/"
    git -C "$wt" submodule update -q --init native/core
fi
echo "$repo#$n -> $wt ($(git -C "$wt" branch --show-current))"
