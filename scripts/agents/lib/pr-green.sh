#!/usr/bin/env bash
# Whether a PR's checks allow a merge. Source this file, then:
#
#   pr_green <repo> <pr>   prints one line, exits 0 only for "green"
#
# "waiting: ..."     a check is unfinished or cancelled, the repo's full check isn't listed, a workflow run for the head commit is unfinished, or the only failing checks say nothing about the commit
# "failed: ..."      everything finished and something isn't green
# "unreadable: ..."  GitHub didn't list the checks or the head commit's workflow runs
#
# A failing check that says nothing about the commit is waited for instead of
# failed: a job that ran no step, the scarce workflow's own job when it failed
# before its build step (lib/gate-ci.sh gate_ci_no_verdict, the same rule as the
# gates), and the checks that only relay other results, the repo's full check and
# the job that waits for the scarce run, when every other failing check says
# nothing either. A setup failure is waited for only while the run is within its
# first GATE_CI_SETUP_ATTEMPTS attempts: the macOS re-queue sweep reruns it that
# often, after that it is failed.
#
# GitHub lists no jobs of a workflow run that waits for its concurrency group, so
# passing checks prove nothing until the full check is among them. A job that never
# got a runner shows as cancelled until it is re-queued.
#
# The head commit's workflow runs are read only once the checks look green, so a
# run that isn't completed still blocks even when GitHub has dropped its jobs.

. "$(dirname -- "${BASH_SOURCE[0]}")/gate-ci.sh"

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

# pr_quiet_failures <repo> <full check> <checks json>: the failing checks that say
# nothing about the commit, separated by commas; nothing when one of them is a
# verdict, or when a job can't be read.
pr_quiet_failures() {
    local repo=$1 full=$2 checks=$3 quiet= name link id json relay= others=0
    while IFS=$'\t' read -r name link; do
        case $name in
            "$full"|"${GATE_CI_SCARCE_JOB:-$full}")
                relay="$relay, $name"
                continue ;;
        esac
        others=1
        case $link in */actions/runs/*/job/*) id=${link##*/} ;; *) return 0 ;; esac
        json=$(gh api "repos/viptv-org/$repo/actions/jobs/$id" 2>/dev/null) || return 0
        gate_ci_no_verdict "$json" || return 0
        if jq -e --argjson n "$GATE_CI_SETUP_ATTEMPTS" '((.steps // []) | length) > 0 and ((.run_attempt // 1) > $n)' >/dev/null 2>&1 <<< "$json"; then return 0; fi
        quiet="$quiet, $name"
    done <<< "$(jq -r '.[] | select(.bucket == "fail") | "\(.name)\t\(.link)"' <<< "$checks")"
    if [ "$others" = 1 ]; then quiet="$quiet$relay"; fi
    printf '%s' "${quiet#, }"
}

pr_green() {
    local repo=$1 pr=$2 full list error line sha runs
    full=$(pr_full_check "$repo") || { echo "unreadable: no full check is known for $repo"; return 1; }
    gate_ci_scarce_names "$repo"
    error=$(mktemp)
    list=$(gh pr checks "$pr" -R "viptv-org/$repo" --json name,bucket,link 2>"$error") || true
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
    case $line in
        failed:*)
            quiet=$(pr_quiet_failures "$repo" "$full" "$list")
            [ -z "$quiet" ] || line="waiting: $quiet says nothing about the commit" ;;
    esac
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
