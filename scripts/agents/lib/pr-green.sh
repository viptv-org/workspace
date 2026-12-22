#!/usr/bin/env bash
# Whether a PR's checks allow a merge. Source this file, then:
#
#   pr_green <repo> <pr>   prints one line, exits 0 only for "green"
#
# "waiting: ..."     a check is unfinished or cancelled, the repo's full check isn't listed, or a workflow run for the head commit is unfinished
# "failed: ..."      everything finished and something isn't green
# "unreadable: ..."  GitHub didn't list the checks or the head commit's workflow runs
#
# GitHub lists no jobs of a workflow run that waits for its concurrency group, so
# passing checks prove nothing until the full check is among them. A job that never
# got a runner shows as cancelled until it is re-queued.
#
# The head commit's workflow runs are read only once the checks look green, so a
# run that isn't completed still blocks even when GitHub has dropped its jobs.

pr_full_check() {
    case $1 in
        app) echo 'app checks' ;;
        backend) echo 'backend checks' ;;
        core) echo 'core checks' ;;
        tv-web) echo checks ;;
        workspace) echo 'script tests' ;;
        design|playback-gateway|video) ;;
        *) return 1 ;;
    esac
}

pr_green() {
    local repo=$1 pr=$2 full list error line sha runs
    full=$(pr_full_check "$repo") || { echo "unreadable: no full check is known for $repo"; return 1; }
    error=$(mktemp)
    list=$(gh pr checks "$pr" -R "viptv-org/$repo" --json name,bucket 2>"$error") || true
    if [ -z "$list" ] && [ -z "$full" ] && grep -q '^no checks reported' "$error"; then list='[]'; fi
    rm -f "$error"
    line=$(jq -r --arg full "$full" '
        map(select((.bucket == "cancel" and (.name | contains("${{"))) | not)) as $all
        | def named($buckets): [$all[] | select(.bucket as $b | $buckets | index($b)) | "\(.name)=\(.bucket)"] | join(", ");
        if any($all[]; .bucket == "pending") then "waiting: " + named(["pending"])
        elif any($all[]; .bucket == "fail") then "failed: " + named(["fail", "cancel"])
        elif any($all[]; .bucket == "cancel") then "waiting: " + named(["cancel"])
        elif $full != "" and (any($all[]; .name == $full and .bucket == "pass") | not) then "waiting: \($full) has not reported"
        else "green" end' 2>/dev/null <<<"$list") || line=
    [ -n "$line" ] || line='unreadable: GitHub did not list the checks'
    if [ "$line" = green ]; then
        sha=$(gh pr view "$pr" -R "viptv-org/$repo" --json headRefOid --jq .headRefOid 2>/dev/null) || sha=
        runs=
        [ -z "$sha" ] || runs=$(gh run list --commit "$sha" -R "viptv-org/$repo" --json status,workflowName --limit 100 2>/dev/null) || runs=
        line=$(jq -r '
            if type != "array" then empty
            else
                [.[] | select(.status != "completed" and .status != "skipped")] as $open
                | if ($open | length) == 0 then "green"
                  else "waiting: " + ([$open[] | "\(.workflowName // "workflow")=\(.status // "unknown")"] | join(", ")) end
            end' 2>/dev/null <<<"$runs") || line=
        [ -n "$line" ] || line='unreadable: GitHub did not list the workflow runs'
    fi
    echo "$line"
    [ "$line" = green ]
}
