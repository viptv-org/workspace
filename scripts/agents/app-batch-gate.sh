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
# Logs go to a per-run directory, printed as "logs <dir>"; a second app gate
# refuses while one runs. GATE_DRY_RUN=1 prepares the worktree, prints the SHA
# and the CI verdict without waiting, and stops.
set -o pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/gate-run.sh"
. "$here/lib/kotlin-cache.sh"
. "$here/lib/gate-ci.sh"
gate_ci_checkout() {
    git -C "$1" checkout -q --detach "$3" && git -C "$1" submodule update -q --init native/core
}
app=$ORG_ROOT/app
branch=${GATE_BRANCH:-edge}
wt=/tmp/viptv-wt/gate-app/app
state=$HOME/.local/state/viptv-kmp
apk_dir=$state/apk
gate_lock app || exit
git -C "$app" fetch -q origin || exit 2
if [ -d "$wt" ]; then git -C "$wt" checkout -q --detach "origin/$branch" || exit 2
else mkdir -p "$(dirname "$wt")" && git -C "$app" worktree add -q --detach "$wt" "origin/$branch" || exit 2; fi
cd "$wt" && git submodule update -q --init native/core || exit 2
[ -f local.properties ] || cp "$app/local.properties" local.properties || exit 2
sha=$(git rev-parse HEAD); rev=${sha:0:7}
if [ -n "${GATE_DRY_RUN:-}" ]; then
    GATE_CI_WAIT=0 gate_ci viptv-org/app "app checks" "$sha" "$wt"
    echo "dry run: would gate and build $branch $sha in $wt (CI app checks: $GATE_CI $GATE_CI_URL; APK viptv-kmp-${sha:0:12}.apk, web REVISION $sha)"
    exit 0
fi
gate_ci_follow viptv-org/app "$branch" "$sha" "$wt" "app checks" "iOS simulator" || exit 2
sha=$GATE_CI_SHA
rev=${sha:0:7}
case $GATE_CI in
    failure) echo "RED $rev: app checks failed on CI ($GATE_CI_URL)"; exit 1 ;;
    pending) echo "gate $branch $rev: app checks still running on CI ($GATE_CI_URL); main untouched, rerun the gate once it finishes"; exit 5 ;;
esac
gate_logs app "$sha" || exit 2
run=$GATE_LOG_DIR

# kmp.sh reads the app checkout from its config; this copy's config points it at the gate worktree.
mkdir -p "$run/kmp" && cp "$WS_ROOT/.kmp-dev/kmp.sh" "$run/kmp/" || exit 2
printf 'source %q\nKMP_APP=%q\n' "$WS_ROOT/.kmp-dev/config.env" "$wt" > "$run/kmp/config.env" || exit 2
kmp="$run/kmp/kmp.sh"

"$WS_ROOT/scripts/agents/lib/prune-targets.sh" || true
export RUSTUP_TOOLCHAIN=1.98.0 JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 LC_ALL=C VIPTV_PLAYBACK_GATEWAY=$ORG_ROOT/playback-gateway
if [ "$GATE_CI" = success ]; then
    echo "gate $branch $rev: app checks green on CI ($GATE_CI_URL)"
    passed="CI app checks ($GATE_CI_URL)"
else
    echo "gate $branch $rev: desktopTest + compileKotlinWasmJs"
    rm -rf composeApp/build/test-results/desktopTest
    gate_gradle "$wt" "$run/desktopTest.log" "$WS_ROOT/scripts/agents/heavy.sh" ./gradlew --max-workers=1 -Dorg.gradle.daemon.idletimeout=900000 :composeApp:desktopTest :composeApp:compileKotlinWasmJs
    code=$?
    APP=$wt python3 - <<'PY'
import glob,os,xml.etree.ElementTree as E
t=f=0;fl=[]
for p in glob.glob(os.environ['APP']+'/composeApp/build/test-results/desktopTest/*.xml'):
    r=E.parse(p).getroot();t+=int(r.get('tests'));n=int(r.get('failures'))+int(r.get('errors'));f+=n
    if n:fl.append(r.get('name'))
print(f"tests={t} failed={f} {fl}")
PY
    grep -E "^e: " "$run/desktopTest.log" | sort -u | head -20
    [ $code = 0 ] || { echo "RED $rev: desktopTest or web compile failed (see $run/desktopTest.log)"; exit 1; }
    passed="desktopTest, web compile"
fi
export RUSTUP_TOOLCHAIN=1.98
gate_gradle "$wt" "$run/apk.log" "$WS_ROOT/scripts/agents/heavy.sh" bash "$kmp" build apk || { echo "RED $rev: APK build failed (see $run/apk.log)"; exit 3; }
[ "$(readlink "$apk_dir/latest.apk")" = "viptv-kmp-${sha:0:12}.apk" ] || { echo "RED $rev: latest.apk is $(readlink "$apk_dir/latest.apk"), not the tested $sha"; exit 3; }
echo "APK built from $sha"
n=$(( $(git tag -l "good/$(date -u +%F)-*" | wc -l) + 1 )); tag=good/$(date -u +%F)-$n
git tag -a $tag -m "Green batch: $passed and APK passed at $rev" "$sha" && git push -q origin $tag && echo "GREEN $rev tagged $tag"
"$WS_ROOT/scripts/agents/promote.sh" app "$sha" "$tag" || echo "Promote failed: main not moved"
# A daemon started under flock inherits the lock fd and holds it forever.
"$HOME/.local/android-sdk/platform-tools/adb" start-server >/dev/null 2>&1 8>&-
flock /tmp/viptv-emulator.lock bash "$kmp" install-apk emulator-5580 > "$run/install.log" 2>&1 && echo "TV installed $(readlink "$apk_dir/latest.apk")" || echo "TV install failed: $(tail -1 "$run/install.log") (systemctl --user is-active serve-avd-emulator.service)"
bash "$kmp" publish-update > "$run/publish.log" 2>&1 && echo "Published update feed: $(tail -1 "$run/publish.log")" || echo "Publish failed: see $run/publish.log"
gate_gradle "$wt" "$run/desktop-publish.log" "$WS_ROOT/scripts/agents/heavy.sh" bash "$WS_ROOT/scripts/agents/publish-desktop-update.sh" "$wt" \
    && echo "Desktop feed: $(tail -1 "$run/desktop-publish.log")" || echo "Desktop publish failed: see $run/desktop-publish.log"

export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 RUSTUP_TOOLCHAIN=1.98.0
(
    exec 6>>"$state/.web-build.lock"
    flock 6
    gate_gradle "$wt" "$run/web.log" "$WS_ROOT/scripts/agents/heavy.sh" bash "$kmp" build web
) || echo "Web build failed: see $run/web.log"
[ "$(cat "$state/web/REVISION" 2>/dev/null)" = "$sha" ] && echo "Web app rebuilt from $sha" || echo "Web REVISION is $(cat "$state/web/REVISION" 2>/dev/null), not the tested $sha"
