#!/usr/bin/env bash
# Publish the Windows and Mac installers that the app's platform-builds.yml built
# from main as the dev instance's desktop update feeds, windows-x64 and
# macos-arm64 (app docs/APP_UPDATES.md). deploy/systemd/viptv-desktop-installers.timer
# runs it every 10 minutes.
#
#   publish-desktop-installers.sh [--dry-run]
#
# Each feed gets the highest main version whose own job succeeded in a push run,
# whatever the other platform did. Nothing at or below the published version is
# downloaded. An installer whose packaged version is not its commit's is refused:
# installed, it would be offered the same update forever. A refused version is kept
# in $KMP_STATE/desktop-installers/<slug>.refused and waits for a newer build.
# A second copy exits at once. Silent when there is nothing to do.
#
# --dry-run downloads and checks the installers, prints what it would publish and
# changes nothing.
#
# Exit: 0 done or nothing to do, 1 a refusal or a failure; failures are retried by
# the next run, 2 setup problem.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
. "$here/lib/desktop-feed.sh" || exit 2
case ${1:-} in
    '') dry= ;;
    --dry-run) dry=1 ;;
    *) echo "usage: publish-desktop-installers.sh [--dry-run]" >&2; exit 2 ;;
esac
repo=viptv-org/app
app=$ORG_ROOT/app
refusals=$KMP_STATE/desktop-installers
feeds=("windows-x64 msi windows-latest" "macos-arm64 dmg macos-15")

if [ -z "$dry" ]; then
    exec 9>"$KMP_STATE/.desktop-installers.lock" || exit 2
    flock -n 9 || exit 0
fi
disk=$(fast_disk 2>/dev/null) && mkdir -p "$disk/tmp" && export TMPDIR=$disk/tmp
work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT

note() { echo "$slug: $*"; }
actions() { timeout 60 gh api "repos/$repo/actions/$1"; }

# One "<version code> <run> <sha>" per push run on main, highest version first.
main_builds() {
    local runs run sha count
    runs=$(actions "workflows/platform-builds.yml/runs?branch=main&event=push&per_page=30" | jq -r --arg repo "$repo" '
        .workflow_runs[] | select(.event == "push" and .head_branch == "main" and .head_repository.full_name == $repo)
        | "\(.id) \(.head_sha)"') || return 1
    while read -r run sha; do
        git -C "$app" cat-file -e "$sha^{commit}" 2>/dev/null ||
            { git -C "$app" fetch -q --no-write-fetch-head origin main || return 1; break; }
    done <<< "$runs"
    while read -r run sha; do
        count=$(git -C "$app" rev-list --count "$sha" 2>/dev/null) || continue
        echo "$((1000 + count)) $run $sha"
    done <<< "$runs" | sort -k1,1nr -k2,2nr
}

job_state() {
    actions "runs/$1/jobs?filter=latest&per_page=100" | jq -r --arg name "desktop ($2)" '
        [.jobs[] | select(.name == $name)][0]
        | if . == null then "missing" elif .status == "completed" then .conclusion else .status end'
}

newest_artifact() {
    actions "runs/$1/artifacts?name=desktop-$2&per_page=100" | jq -r --arg name "desktop-$2" '
        [.artifacts[] | select(.name == $name and .digest and (.expired | not))] | max_by(.id) // empty | "\(.id) \(.digest)"'
}

option() { tr -d '\r' < "$box/VIPTV.cfg" | sed -n "s/^java-options=-Dviptv\.version\.$1=//p"; }

# Leaves the installer in $box and its version in $name, or says why it must not be published.
check_installer() {
    local members installer config packaged
    members=$(unzip -Z1 "$box/artifact.zip" 2>/dev/null)
    installer=$(grep -xE "$kind/VIPTV-[0-9.]+\.$kind" <<< "$members")
    config=$(grep -xE 'app/VIPTV(/app|\.app/Contents/app)/VIPTV\.cfg' <<< "$members")
    [ "$(grep -c . <<< "$installer")" = 1 ] && [ "$(grep -c . <<< "$config")" = 1 ] ||
        { refusal="the artifact does not hold one installer and one app"; return 0; }
    unzip -p "$box/artifact.zip" "$config" > "$box/VIPTV.cfg" || return 1
    packaged=$(option code) name=$(option name)
    if [ "$packaged" != "$code" ] || [ "${name%+*}" != "0.1.$((code - 1000))" ] || [ "${sha#"${name##*+}"}" = "$sha" ]; then
        refusal="the app says it is ${packaged:-unversioned} (${name:-no name}), its commit ${sha:0:7} is $code"
        return 0
    fi
    [[ $installer = *".$((code - 1000)).$kind" ]] ||
        { refusal="$installer does not carry the version of its commit ${sha:0:7}, $code"; return 0; }
    unzip -p "$box/artifact.zip" "$installer" > "$box/installer.$kind"
}

publish_build() {
    local box=$work/$slug name= refusal= id digest
    read -r id digest <<< "$artifact"
    mkdir -p "$box/tool" || return 1
    git -C "$app" show "$sha:tools/publish_desktop_update.py" > "$box/tool/publish_desktop_update.py" ||
        { note "could not read the publish tool of $code"; return 1; }
    if ! timeout 900 gh api "repos/$repo/actions/artifacts/$id/zip" > "$box/artifact.zip" ||
        [ "sha256:$(sha256sum < "$box/artifact.zip" | cut -d' ' -f1)" != "$digest" ]; then
        note "the download of $code from run $run is incomplete"
        return 1
    fi
    check_installer || { note "could not unpack $code from run $run"; return 1; }
    if [ -n "$refusal" ]; then
        note "refused run $run: $refusal"
        [ -n "$dry" ] || { mkdir -p "$refusals" && echo "$code" > "$refusals/$slug.refused"; }
        return 1
    fi
    if [ -n "$dry" ]; then
        note "would publish $name ($code, $(($(stat -c %s "$box/installer.$kind") / 1000000)) MB) from run $run over $(desktop_feed_code "$slug")"
        return 0
    fi
    (
        desktop_feed_lock && published=$(desktop_feed_code "$slug") || exit 1
        [ "$code" -gt "$published" ] || exit 0
        desktop_feed_publish "$box/tool/publish_desktop_update.py" "$box/installer.$kind" "$slug" \
            --version-code "$code" --version-name "$name" > /dev/null || exit 1
        note "published $name from run $run"
    ) || { note "could not publish $name from run $run"; return 1; }
}

publish_newest() {
    local floor refused build code run sha state artifact
    floor=$(desktop_feed_code "$slug") || { note "its update.json is unreadable"; return 1; }
    refused=$(cat "$refusals/$slug.refused" 2>/dev/null || echo 0)
    [ "$refused" -le "$floor" ] || floor=$refused
    for build in "${builds[@]}"; do
        read -r code run sha <<< "$build"
        [ "$code" -gt "$floor" ] || break
        state=$(job_state "$run" "$os") || { note "GitHub did not list the jobs of run $run"; return 1; }
        [ "$state" = success ] || { note "$code has no installer: desktop ($os) is $state in run $run"; continue; }
        artifact=$(newest_artifact "$run" "$os") || { note "GitHub did not list the artifacts of run $run"; return 1; }
        [ -n "$artifact" ] || { note "$code has no installer: run $run has no artifact to check it against"; continue; }
        publish_build
        return
    done
    [ -z "$dry" ] || note "nothing newer than $floor"
}

failed=0
if [ -z "$dry" ] && desktop_feed_unsent; then
    (desktop_feed_lock && { ! desktop_feed_unsent || desktop_feed_send; }) || { echo "could not upload the feeds"; failed=1; }
fi
list=$(main_builds) || { echo "could not list the platform builds of main"; exit 1; }
mapfile -t builds < <(grep . <<< "$list")
for feed in "${feeds[@]}"; do
    read -r slug kind os <<< "$feed"
    publish_newest || failed=1
    rm -rf "${work:?}/$slug"
done
exit "$failed"
