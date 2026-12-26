#!/usr/bin/env bash
# Batch gate for viptv-org/app (/work step 5). PRs merge unbuilt into edge;
# this gates edge's head commit in its own worktree, detached at that commit
# (the main clone is never checked out). The suite is GitHub Actions' "app
# checks" run on that exact SHA: green -> build the release APK there; red ->
# RED; still running -> wait (lib/gate-ci.sh); cancelled with a newer edge
# commit -> move to it and wait for its run (up to GATE_CI_MOVES, default 2);
# no result -> run desktopTest and the web compile here first. Replaced edge
# runs of app checks and iOS simulator are ended. A green APK build -> tag
# good/<date>-<n>, promote edge to main (fast-forward, closing the promoted
# PRs' issues), then the private post-merge steps (TV emulator install, Android
# update feed, web app, via the ignored .kmp-dev tooling) and the Linux desktop
# update feed (publish-desktop-update.sh). Red -> main is untouched.
#
# When every other check of the commit is green and its iOS simulator run never
# got a macOS runner, was cancelled before it ran a step, or failed before its
# "Build iOS simulator app" step, that run says nothing about the commit: the gate
# re-queues it (lib/gate-ci.sh: a lost place in the queue every time GitHub gives
# it up, a cancellation or setup failure within its first two attempts), the APK
# build and those dev builds go first, and the gate keeps waiting for iOS within
# the same GATE_CI_WAIT. Once a setup failure is past its two attempts it ends as
# no verdict and names the job. A failure at or after the build step is RED at
# once. The good/ tag and main still need app checks green on
# that commit: iOS red after the dev builds went out is RED, names where they
# stay, and the next gate covers the fix; a commit whose dev builds went out this
# way never falls back to the local suite. An iOS run that started and then failed
# or was cancelled on its runner gets no early dev build.
# While the iOS run says nothing about the commit, a newer edge commit that
# contains this one takes over as soon as its own other checks are green: its dev
# builds go out, the gate goes on with it, and the merge trains it covers start no
# gate of their own (lib/gate-ci.sh, lib/gate-run.sh). A newer commit that is red
# or unfinished doesn't end the wait, and an iOS run that has a runner is never
# given up.
# App checks that failed only for want of an iOS result are green once iOS passed.
# Until then the gate waits, re-queues a run that says nothing about the commit,
# and ends without a verdict when the time is up: exit 5 with what is missing.
# iOS that failed at or after its build step, or any other job that ran and
# failed, is RED.
# GATE_EARLY_DEV_BUILD=0 turns the early dev build off. No target gets the same
# commit twice, nor an older commit over a newer one (lib/dev-builds.sh).
#
# Exit: 0 green, 1 checks red, 2 setup problem, 3 APK build failed, 4 another
# app gate runs, 5 no verdict yet: main untouched, rerun the gate later.
# Logs go to a per-run directory, printed as "logs <dir>"; a second app gate
# refuses while one runs. GATE_DRY_RUN=1 prepares the worktree, prints the SHA
# and the CI verdict without waiting, and stops. GATE_WORKTREE and
# GATE_EMULATOR_LOCK move the gate's worktree and the emulator lock for
# lib/app-gate.test.sh.
set -o pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
. "$here/lib/gate-run.sh"
. "$here/lib/kotlin-cache.sh"
. "$here/lib/app-desktop-tests.sh"
. "$here/lib/gate-ci.sh"
. "$here/lib/dev-builds.sh" || exit 2
gate_ci_checkout() {
    git -C "$1" checkout -q --detach "$3" && git_net -C "$1" submodule update -q --init native/core
}
gate_ci_target() { gate_note "$1"; }
gate_ci_covered() { gate_covers app "$1"; }
app=$ORG_ROOT/app
branch=${GATE_BRANCH:-edge}
if [ -n "${GATE_WORKTREE:-}" ]; then wt=$GATE_WORKTREE
else wt=$(shared_worktree_path gate-app app) || exit 2; fi
state=$HOME/.local/state/viptv-kmp
apk_dir=$state/apk
split_dir=$apk_dir/splits
DEV_BUILDS_STATE=$state
gate_ci_scarce_names app
GATE_CI_SEEN=
[ "${GATE_EARLY_DEV_BUILD:-1}" != 0 ] || GATE_CI_SEEN=all
gate_lock app || exit
export VIPTV_HEAVY_PRIORITY=1
[ -n "${GATE_DRY_RUN:-}" ] || { trap 'gate_note idle' EXIT; gate_note choosing; }
git_net -C "$app" fetch -q origin || exit 2
if [ -d "$wt" ]; then git -C "$wt" checkout -q --detach "origin/$branch" || exit 2
else mkdir -p "$(dirname "$wt")" && git -C "$app" worktree add -q --detach "$wt" "origin/$branch" || exit 2; fi
cd "$wt" && git_net submodule update -q --init native/core || exit 2
[ -f local.properties ] || cp "$app/local.properties" local.properties || exit 2
sha=$(git rev-parse HEAD); rev=${sha:0:7}
if [ -n "${GATE_DRY_RUN:-}" ]; then
    GATE_CI_WAIT=0 gate_ci viptv-org/app "app checks" "$sha" "$wt"
    echo "dry run: would gate and build $branch $sha in $wt (CI app checks: $GATE_CI $GATE_CI_URL; APK viptv-kmp-${sha:0:12}.apk, web REVISION $sha)"
    exit 0
fi
gate_note "$sha"

prepare_run() {
    [ "${prepared:-}" != "$sha" ] || return 0
    gate_logs app "$sha" || exit 2
    run=$GATE_LOG_DIR
    # kmp.sh reads the app checkout from its config; this copy's config points it at the gate worktree.
    mkdir -p "$run/kmp" && cp "$ORG_ROOT/.kmp-dev/kmp.sh" "$run/kmp/" || exit 2
    printf 'source %q\nKMP_APP=%q\n' "$ORG_ROOT/.kmp-dev/config.env" "$wt" > "$run/kmp/config.env" || exit 2
    kmp="$run/kmp/kmp.sh"
    "$WS_ROOT/scripts/agents/lib/prune-targets.sh" || true
    "$WS_ROOT/scripts/agents/lib/prune-tmp.sh" || true
    # The detached trim must not inherit the gate lock on fd 8.
    GRADLE_CACHE_TRIM_WRAPPER=$wt/gradle/wrapper/gradle-wrapper.properties \
        "$WS_ROOT/scripts/agents/lib/prune-gradle-cache.sh" >> "$run/gradle-cache-trim.log" 2>&1 </dev/null 8>&- &
    export RUSTUP_TOOLCHAIN=1.98.0 JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 LC_ALL=C VIPTV_PLAYBACK_GATEWAY=$ORG_ROOT/playback-gateway
    prepared=$sha
}

keep_apk_splits() {
    local apk=$1 marker=$2 output universal rev split
    output=$wt/androidApp/build/outputs/apk
    universal=$(ls -t "$output"/*/*-universal-*.apk 2>/dev/null | head -n1)
    [ -n "$universal" ] && [ "$universal" -nt "$marker" ] || return 0
    cp -f "$universal" "$apk_dir/$apk"
    rm -rf "$split_dir"
    mkdir -p "$split_dir"
    rev=${apk#viptv-kmp-}
    rev=${rev%.apk}
    for split in "$(dirname "$universal")"/*.apk; do
        [ "$split" = "$universal" ] && continue
        cp -f "$split" "$split_dir/$rev-$(basename "$split")"
    done
}

build_apk() {
    local apk=viptv-kmp-${sha:0:12}.apk
    if [ "$(readlink "$apk_dir/latest.apk")" = "$apk" ] && [ -f "$apk_dir/$apk" ]; then
        echo "APK already built from $sha"
        return
    fi
    touch "$run/apk.stamp"
    RUSTUP_TOOLCHAIN=1.98 gate_gradle "$wt" "$run/apk.log" env VIPTV_ANDROID_ABI_SPLITS=true "$WS_ROOT/scripts/agents/heavy.sh" bash "$kmp" build apk || { echo "RED $rev: APK build failed (see $run/apk.log)"; exit 3; }
    [ "$(readlink "$apk_dir/latest.apk")" = "$apk" ] || { echo "RED $rev: latest.apk is $(readlink "$apk_dir/latest.apk"), not the tested $sha"; exit 3; }
    keep_apk_splits "$apk" "$run/apk.stamp"
    echo "APK built from $sha"
}

dev_builds() {
    if dev_build_due tv "$sha" "$wt"; then
        # A daemon started under flock inherits the lock fd and holds it forever.
        "$HOME/.local/android-sdk/platform-tools/adb" start-server >/dev/null 2>&1 8>&-
        if flock "${GATE_EMULATOR_LOCK:-/tmp/viptv-emulator.lock}" bash "$kmp" install-apk emulator-5580 > "$run/install.log" 2>&1; then
            dev_build_done tv "$sha"
            echo "TV installed $(readlink "$apk_dir/latest.apk")"
        else
            echo "TV install failed: $(tail -1 "$run/install.log") (systemctl --user is-active serve-avd-emulator.service)"
        fi
    fi
    if dev_build_due android-feed "$sha" "$wt"; then
        local split_apks=
        if [ -d "$split_dir" ]; then
            split_apks=$(find "$split_dir" -maxdepth 1 -name "${sha:0:12}-*.apk" -print | sort | paste -sd:)
        fi
        if VIPTV_ANDROID_SPLIT_APKS="$split_apks" bash "$kmp" publish-update > "$run/publish.log" 2>&1; then
            dev_build_done android-feed "$sha"
            echo "Published update feed: $(tail -1 "$run/publish.log")"
        else
            echo "Publish failed: see $run/publish.log"
        fi
    fi
    if dev_build_due desktop-feed "$sha" "$wt"; then
        if RUSTUP_TOOLCHAIN=1.98 gate_gradle "$wt" "$run/desktop-publish.log" "$WS_ROOT/scripts/agents/heavy.sh" bash "$WS_ROOT/scripts/agents/publish-desktop-update.sh" "$wt"; then
            dev_build_done desktop-feed "$sha"
            echo "Desktop feed: $(tail -1 "$run/desktop-publish.log")"
        else
            echo "Desktop publish failed: see $run/desktop-publish.log"
        fi
    fi
    (
        exec 6>>"$state/.web-build.lock"
        flock 6
        dev_build_due web "$sha" "$wt" || exit 0
        gate_gradle "$wt" "$run/web.log" "$WS_ROOT/scripts/agents/heavy.sh" bash "$kmp" build web || echo "Web build failed: see $run/web.log"
        at=$(cat "$state/web/REVISION" 2>/dev/null)
        [ "$at" = "$sha" ] && echo "Web app rebuilt from $sha" || echo "Web REVISION is $at, not the tested $sha"
    )
}

deadline=$(( $(date +%s) + ${GATE_CI_WAIT:-3600} ))
while :; do
    gate_ci_follow viptv-org/app "$branch" "$sha" "$wt" "app checks" "iOS simulator" || exit 2
    sha=$GATE_CI_SHA
    rev=${sha:0:7}
    [ "$GATE_CI" = waiting ] || break
    mac="no macOS runner yet"
    [ "$GATE_CI_SCARCE_STATE" != running ] || mac="it runs on a Mac now"
    echo "gate $branch $rev: iOS still pending, $mac; every other check is green ($GATE_CI_URL). Dev builds go out now, main waits for iOS"
    prepare_run
    build_apk
    dev_build_done before-ios "$sha" || exit 2
    dev_builds
    GATE_CI_SEEN=$sha
    GATE_CI_WAIT=$(( deadline - $(date +%s) ))
done
early=
if [ "$(cat "$(dev_build_file before-ios)" 2>/dev/null)" = "$sha" ]; then
    early=$(dev_builds_at "$sha")
    early=${early:-no target}
fi
running="still running on CI"
[ "$GATE_CI_SCARCE_STATE" != unreadable ] || running="unknown, GitHub did not answer"
rerun="gh run rerun $GATE_CI_SCARCE_RUN -R viptv-org/app, then rerun the gate"
ios_state=${GATE_CI_SCARCE_LEFT:-$GATE_CI_SCARCE_STATE}
case $ios_state in
    running) why="iOS is still running on a Mac"; rerun="rerun the gate once it finishes" ;;
    unstarted) why="iOS was cancelled before it ran a step" ;;
    setup) why="iOS failed before its build step" ;;
    cancelled) why="iOS was cancelled after it had started on a Mac" ;;
    none) why="this commit has no iOS run"; rerun="a newer $branch commit gets its own, then rerun the gate" ;;
    *) why="iOS still waits for a macOS runner"; rerun="rerun the gate later" ;;
esac
[ -z "$GATE_CI_SCARCE_LINK" ] || why="$why (${GATE_CI_SCARCE_LINK})"
ios=
[ "$GATE_CI_SCARCE_STATE" != success ] || ios=", iOS passed in run $GATE_CI_SCARCE_RUN"
case $GATE_CI in
    failure) echo "RED $rev: app checks failed on CI ($GATE_CI_URL)${early:+; its dev builds went out while iOS was pending and stay on $early until the next gate; main stays where it is}"; exit 1 ;;
    pending) echo "gate $branch $rev: app checks $running ($GATE_CI_URL)${early:+; dev builds are out on $early}; main untouched, rerun the gate once it finishes"; exit 5 ;;
    starved) echo "gate $branch $rev: no verdict yet, $why and every other check is green ($GATE_CI_URL)${early:+; dev builds are out on $early}; main untouched: $rerun"; exit 5 ;;
    success) ;;
    *) [ -z "$early" ] || { echo "gate $branch $rev: app checks are $GATE_CI on CI ($GATE_CI_URL) and iOS never passed; dev builds are out on $early; main untouched: re-run app checks for this commit, then rerun the gate"; exit 5; } ;;
esac
prepare_run
if [ "$GATE_CI" = success ]; then
    echo "gate $branch $rev: app checks green on CI ($GATE_CI_URL)$ios"
    passed="CI app checks ($GATE_CI_URL)$ios"
else
    echo "gate $branch $rev: desktopTest + compileKotlinWasmJs"
    gate_app_desktop_tests "$wt" "$run"
    code=$?
    grep -E "^e: " "$run/desktopTest.log" | sort -u | head -20
    [ $code = 0 ] || { echo "RED $rev: desktopTest or web compile failed (see $run/desktopTest.log)"; exit 1; }
    passed="desktopTest, web compile"
fi
build_apk
n=$(( $(git tag -l "good/$(date -u +%F)-*" | wc -l) + 1 )); tag=good/$(date -u +%F)-$n
git tag -a $tag -m "Green batch: $passed and APK passed at $rev" "$sha" && git_push origin "refs/tags/$tag:refs/tags/$tag" && echo "GREEN $rev tagged $tag"
"$WS_ROOT/scripts/agents/promote.sh" app "$sha" "$tag" || echo "Promote failed: main not moved"
dev_builds
