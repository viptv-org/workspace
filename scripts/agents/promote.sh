#!/usr/bin/env bash
# Promote a gate-tested edge commit to main (fast-forward only) and close the
# issues its PRs name. Closing keywords only fire on the default branch, so
# PRs merged into edge leave their issues open until this runs.
# Usage: scripts/agents/promote.sh <repo> <tested-sha> [<tag>]
set -euo pipefail
repo=$1 sha=$2 tag=${3:-}
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/git-net.sh"
cd "$ORG_ROOT/$repo"
git_net fetch -q origin
old=$(git rev-parse origin/main)
target=$(git rev-parse "$sha^{commit}")
git merge-base --is-ancestor "$old" "$target" || { echo "main ($old) is not an ancestor of $sha; refusing" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

gh_retry() {
    local label=$1 attempt err
    shift
    for attempt in 1 2 3; do
        if "$@" 2>"$tmp/gh.err"; then return 0; fi
        err=$(cat "$tmp/gh.err")
        [ "$attempt" = 3 ] || sleep "${PROMOTE_RETRY_DELAY:-1}"
    done
    echo "promote: GitHub failed for $label: ${err:-$*}" >&2
    return 1
}

close_issues() (
    set +e
    local repo=$1 target=$2 tag=${3:-}
    local prs open_json open_list pr num merged_at merge_sha head_sha oid contained body reopened events n issues
    prs=$(gh_retry "$repo merged PRs" gh pr list -R "viptv-org/$repo" --state merged --limit 200 \
        --search "sort:updated-desc" --json number,body,headRefName,headRefOid,mergeCommit,mergedAt) || return 0
    open_json=$(gh_retry "$repo open issues" gh issue list -R "viptv-org/$repo" \
        --state open --limit 1000 --json number) || return 0
    open_list=$(jq -r '.[].number' <<<"$open_json" | tr '\n' ' ')
    while IFS= read -r pr; do
        [ -n "$pr" ] || continue
        num=$(jq -r .number <<<"$pr")
        merged_at=$(jq -r '.mergedAt // ""' <<<"$pr")
        merge_sha=$(jq -r '.mergeCommit | if type == "object" then (.oid // "") else (. // "") end' <<<"$pr")
        head_sha=$(jq -r '.headRefOid // ""' <<<"$pr")
        contained=
        for oid in "$merge_sha" "$head_sha"; do
            [ -n "$oid" ] || continue
            if git cat-file -e "$oid^{commit}" 2>/dev/null &&
                git merge-base --is-ancestor "$oid" "$target" 2>/dev/null; then
                contained=1
                break
            fi
        done
        [ -n "$contained" ] || continue
        body=$(jq -r '.body // ""' <<<"$pr")
        issues=$(grep -oiE "(close[sd]?|fix(e[sd])?|resolve[sd]?):? (viptv-org/$repo)?#[0-9]+" <<<"$body" |
            grep -oE '[0-9]+$' | sort -u || true)
        [ -n "$issues" ] ||
            grep -qiE "\brefs:? (viptv-org/$repo)?#[0-9]+" <<<"$body" ||
            issues=$(jq -r '.headRefName // ""' <<<"$pr" | sed -nE 's#^[a-z]+/([0-9]+)-.*#\1#p')
        for n in $issues; do
            [ -n "$n" ] || continue
            case " $open_list " in *" $n "*) ;; *) continue ;; esac
            events=$(gh_retry "$repo issue #$n events" gh api --paginate \
                "repos/viptv-org/$repo/issues/$n/events" \
                --jq '.[] | select(.event == "reopened") | .created_at') || continue
            reopened=$(printf '%s\n' "$events" | sed '/^$/d' | sort | tail -n 1)
            if [ -n "$reopened" ] && [ -n "$merged_at" ] &&
                jq -en --arg r "$reopened" --arg m "$merged_at" \
                    '($r | fromdateiso8601) >= ($m | fromdateiso8601)' >/dev/null; then
                continue
            fi
            if gh_retry "$repo issue #$n close" gh issue close "$n" -R "viptv-org/$repo" \
                --comment "Promoted to main in ${target:0:7}${tag:+ ($tag)} via #$num." >/dev/null; then
                echo "closed $repo#$n (PR #$num)"
            fi
        done
    done < <(jq -c '.[]' <<<"$prs")
)

if [ "$old" = "$target" ]; then
    echo "main already at $sha"
else
    git_push origin "$target:refs/heads/main"
    echo "promoted $repo main ${old:0:7} -> ${target:0:7}"
fi
close_issues "$repo" "$target" "$tag" || true
