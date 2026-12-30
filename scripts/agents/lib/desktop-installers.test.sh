#!/usr/bin/env bash
# Runs publish-desktop-installers.sh and publish-desktop-update.sh in a scratch org
# against a fake gh and a scratch backend volume, with the real k8s-dev.sh put.
# Every feed the volume serves must name a file that is there with its checksum.
# PUBLISH_TOOL=<app checkout>/tools/publish_desktop_update.py uses the app's own
# tool instead of the stand-in. The scenes run in four lanes at once, each with its
# own org; pass a lane's number to run it alone.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ $# = 0 ]; then
    pids=() bad=0
    for lane in 1 2 3 4; do bash "$0" "$lane" > "$tmp/$lane" 2>&1 & pids+=($!); done
    for lane in 1 2 3 4; do wait "${pids[lane - 1]}" || bad=1; cat "$tmp/$lane"; done
    [ "$bad" = 0 ] || exit 1
    echo PASS
    exit 0
fi
failures=0 scene=
fail() { echo "FAIL: $scene: $*" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }

export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export FAKE=$tmp/github VIPTV_FAST_DISK_FILE=$tmp/none TMPDIR=$tmp/work K8S_DEV_CONFIG=$tmp/config.env
unset VIPTV_FAST_DISK RUSTUP_TOOLCHAIN VIPTV_NATIVE_IMAGE_CONTAINER
org=$tmp/org agents=$tmp/org/scripts/agents state=$tmp/state volume=$tmp/pv
mkdir -p "$HOME" "$org/scripts" "$tmp/bin" "$TMPDIR"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main
printf 'KMP_STATE=%q\nKMP_HOSTNAME=kmp.test.invalid\nKMP_GATEWAY_HOSTNAME=gw.test.invalid\n' "$state" > "$K8S_DEV_CONFIG"
git init -q "$org"
cp -r "$here/.." "$agents"

cat > "$tmp/bin/kubectl" <<SH
#!/usr/bin/env bash
case " \$* " in
*" get pvc backend-state "*) echo pvc-1 ;;
*" get pv pvc-1 "*) echo "$volume" ;;
esac
SH
cat > "$tmp/bin/sudo" <<SH
#!/usr/bin/env bash
[ ! -e "$tmp/put-fails" ] || exit 1
echo put >> "$tmp/puts"
bash -c "\${3//chown -R 1000:1000/true}" "\${@:4}"
SH
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
[ ! -e "$FAKE/down" ] || { echo "HTTP 502" >&2; exit 1; }
url=${2#repos/viptv-org/app/actions/}
id=${url#*/}; id=${id%%/*}
case $1:$url in
api:workflows/platform-builds.yml/runs\?*) jq -s '{workflow_runs: .}' "$FAKE/runs" ;;
api:runs/*/jobs\?*) cat "$FAKE/jobs-$id" ;;
api:runs/*/artifacts\?*) jq -s '{artifacts: .}' "$FAKE/artifacts-$id" ;;
api:artifacts/*/zip)
    sleep "${FAKE_DOWNLOAD_SECONDS:-0}"
    [ ! -x "$FAKE/while-downloading" ] || "$FAKE/while-downloading"
    [ ! -e "$FAKE/cut-$id" ] || { head -c 300 "$FAKE/zip-$id"; exit "$(cat "$FAKE/cut-$id")"; }
    cat "$FAKE/zip-$id" ;;
*) echo "fake gh: unsupported call: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/bin"/*
export PATH=$tmp/bin:$PATH

cat > "$tmp/tool.py" <<'PY'
import argparse, glob, hashlib, json, os, re, shutil, tarfile
parser = argparse.ArgumentParser()
parser.add_argument("artifact")
parser.add_argument("feed_dir")
parser.add_argument("--base-url")
parser.add_argument("--version-code", type=int)
parser.add_argument("--version-name")
args = parser.parse_args()
code, name = args.version_code, args.version_name
os.makedirs(args.feed_dir, exist_ok=True)
if os.path.isdir(args.artifact):
    text = open(glob.glob(os.path.join(args.artifact, "lib/app/*.cfg"))[0]).read()
    code = int(re.search(r"version\.code=(\d+)", text)[1])
    name = re.search(r"version\.name=(\S+)", text)[1]
    kind, target = "archive", os.path.join(args.feed_dir, f"viptv-{code}.tar.gz")
    with tarfile.open(target, "w:gz") as archive:
        archive.add(args.artifact, arcname="VIPTV")
else:
    kind = args.artifact.rsplit(".", 1)[1]
    target = os.path.join(args.feed_dir, f"viptv-{code}.{kind}")
    shutil.copyfile(args.artifact, target)
feed = {"version_code": code, "version_name": name, "url": f"{args.base_url}/{os.path.basename(target)}",
        "sha256": hashlib.sha256(open(target, "rb").read()).hexdigest(), "size": os.path.getsize(target), "kind": kind}
with open(os.path.join(args.feed_dir, "update.json"), "w") as out:
    json.dump(feed, out)
version = lambda path: int(re.search(r"viptv-(\d+)", path)[1])
for stale in sorted(glob.glob(os.path.join(args.feed_dir, "viptv-*")), key=version)[:-2]:
    os.remove(stale)
PY

seed=$tmp/seed
commits() {
    local n
    for n in $(seq "$1" "$2"); do
        printf 'commit refs/heads/main\ncommitter t <t@example.invalid> %s +0000\ndata %s\n%s\n' $((1700000000 + n)) ${#n} "$n"
        [ "$n" != "$1" ] || printf 'from refs/heads/main^0\n'
    done | git -C "$seed" fast-import --quiet
}
git init -q "$seed"
mkdir "$seed/tools" && cp "${PUBLISH_TOOL:-$tmp/tool.py}" "$seed/tools/publish_desktop_update.py"
git -C "$seed" add -A && git -C "$seed" commit -qm 1
commits 2 20
git clone -q --bare "$seed" "$tmp/app.git"
git clone -q "$tmp/app.git" "$org/app"
git -C "$seed" remote add origin "$tmp/app.git"
commits 21 22
git -C "$seed" push -q origin main

sha_of() { git -C "$seed" rev-parse "main~$((22 - $1))"; }

# artifact <run> <os> <commit count in the installer> <short sha>; PACKAGED_CODE,
# PACKAGED_NAME and PACKAGED_FILE replace one of its version fields.
artifact() {
    local run=$1 os=$2 count=$3 short=$4 id=$1${#2} box cfg kind
    box=$(mktemp -d)
    case $os in
        windows-latest)
            kind=msi cfg=. installer=viptv-desktop-native-windows-x64-0.1.${PACKAGED_FILE:-$count}+$short.msi
            if [ -n "${LEGACY:-}" ]; then cfg=app/VIPTV/app installer=msi/VIPTV-0.1.$count.msi; fi ;;
        macos-15) kind=dmg cfg=app/VIPTV.app/Contents/app installer=dmg/VIPTV-1.0.${PACKAGED_FILE:-$count}.dmg ;;
    esac
    mkdir -p "$box/$cfg" "$(dirname "$box/$installer")"
    printf '[JavaOptions]\r\njava-options=-Dviptv.version.code=%s\r\njava-options=-Dviptv.version.name=%s\r\n' \
        "${PACKAGED_CODE:-$((1000 + count))}" "${PACKAGED_NAME:-0.1.$count+$short}" > "$box/$cfg/VIPTV.cfg"
    { echo "$kind of run $run"; head -c 2000 /dev/urandom; } > "$box/$installer"
    rm -f "$FAKE/zip-$id"
    python3 -c 'import shutil, sys; shutil.make_archive(sys.argv[1], "zip", sys.argv[2])' "$FAKE/zip-$id" "$box"
    mv "$FAKE/zip-$id.zip" "$FAKE/zip-$id"
    rm -rf "$box"
    jq -nc --argjson id "$id" --arg name "desktop-$os" --arg digest "sha256:$(sha256sum < "$FAKE/zip-$id" | cut -d' ' -f1)" \
        --argjson size "$(stat -c %s "$FAKE/zip-$id")" \
        '{id: $id, name: $name, expired: false, digest: $digest, size_in_bytes: $size}' >> "$FAKE/artifacts-$run"
}

job() {
    local status=completed conclusion=$2
    case $2 in in_progress|queued) status=$2 conclusion= ;; esac
    jq -nc --arg name "desktop ($1)" --arg status "$status" --arg conclusion "$conclusion" \
        '{name: $name, status: $status, conclusion: (if $conclusion == "" then null else $conclusion end)}'
}

# build <run> <commit count> <windows job> <mac job> [event] [branch] [count in the installers]
build() {
    local run=$1 count=$2 windows=$3 mac=$4 event=${5:-push} branch=${6:-main} packaged=${7:-$2} sha
    sha=$(sha_of "$count")
    jq -nc --argjson id "$run" --arg sha "$sha" --arg event "$event" --arg branch "$branch" \
        '{id: $id, head_sha: $sha, event: $event, head_branch: $branch, head_repository: {full_name: "viptv-org/app"}}' >> "$FAKE/runs"
    { job ubuntu-latest success; job windows-latest "$windows"; job macos-15 "$mac"; } | jq -s '{jobs: .}' > "$FAKE/jobs-$run"
    : > "$FAKE/artifacts-$run"
    [ "$windows" != success ] || artifact "$run" windows-latest "$packaged" "${sha:0:7}"
    [ "$mac" != success ] || artifact "$run" macos-15 "$packaged" "${sha:0:7}"
}

begin() {
    scene=$1
    rm -rf "$FAKE" "$state" "$volume" "$tmp/puts" "$tmp/put-fails"
    mkdir -p "$FAKE" "$state/web/updates/android" "$volume/web"
    echo android > "$state/web/updates/android/update.json"
    : > "$FAKE/runs"; : > "$FAKE/calls"; : > "$tmp/puts"; : > "$tmp/out"
}

publish() {
    "$agents/publish-desktop-installers.sh" "$@" > "$tmp/out" 2>&1
    code=$?
    [ -z "$(ls -A "$TMPDIR")" ] || { fail "left files in the temp directory"; rm -rf "${TMPDIR:?}"/*; }
}

downloads() { grep -c '/zip$' "$FAKE/calls"; }

served() {
    local dir=$volume/web/updates/desktop/$1 file
    [ -f "$dir/update.json" ] || { echo none; return; }
    file=$dir/$(jq -r '.url | split("/") | last' "$dir/update.json")
    [ "$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)" = "$(jq -r .sha256 "$dir/update.json")" ] || { echo "broken: $file"; return; }
    [ "$(jq -r .url "$dir/update.json")" = "https://kmp.test.invalid/updates/desktop/$1/$(basename "$file")" ] || { echo "wrong url"; return; }
    jq -r '"\(.version_code) \(.version_name) \(.kind)"' "$dir/update.json"
}

expect() {
    local windows=none
    [ "$1" = none ] || windows="$((1000 + $1)) 0.1.$1+$(sha_of "$1" | cut -c1-7) msi"
    [ "$(served windows-x64)" = "$windows" ] || fail "Windows serves '$(served windows-x64)', not '$windows'"
    [ "$(served macos-arm64)" = none ] || fail "Published a JVM-only Mac feed"
}

lane_1() {
begin "Windows native and Mac JVM installers"
build 100 10 success success
publish
[ $code = 0 ] || fail "exit $code"
expect 10
[ "$(cat "$volume/web/updates/android/update.json")" = android ] || fail "the Android feed was lost"
[ "$(served macos-x64)" = none ] || fail "an Intel Mac feed appeared"

scene="nothing new"
: > "$FAKE/calls"; : > "$tmp/puts"
publish
[ $code = 0 ] || fail "exit $code"
[ "$(downloads)" = 0 ] || fail "downloaded a published version again"
[ ! -s "$tmp/puts" ] || fail "uploaded without a change"
[ ! -s "$tmp/out" ] || fail "was not silent"

begin "a late Mac JVM installer cannot advance the feed"
build 100 10 success queued
publish
[ $code = 0 ] || fail "exit $code"
expect 10
build 100 10 success success; sed -i 1d "$FAKE/runs"
: > "$FAKE/calls"
publish
expect 10
[ "$(downloads)" = 0 ] || fail "downloaded the late Mac JVM build"

begin "a previously published Mac version stays available"
mac=$state/web/updates/desktop/macos-arm64
mkdir -p "$mac"
printf 'old disk image' > "$mac/viptv-1007.dmg"
digest=$(sha256sum "$mac/viptv-1007.dmg" | cut -d' ' -f1)
jq -n --arg digest "$digest" '{version_code:1007,version_name:"0.1.7+abcdef0",kind:"dmg",
    url:"https://kmp.test.invalid/updates/desktop/macos-arm64/viptv-1007.dmg",sha256:$digest}' > "$mac/update.json"
build 101 11 success success
publish
[ "$code" = 0 ] || fail "exit $code"
[ "$(served macos-arm64)" = "1007 0.1.7+abcdef0 dmg" ] || fail "lost the existing Mac feed"

begin "Windows JVM release"
LEGACY=1 build 100 10 success success
publish
[ "$code" = 1 ] || fail "accepted a JVM installer"
expect none

begin "one failed"
build 100 10 success success
publish
build 101 11 success failure
publish
[ $code = 0 ] || fail "exit $code"
expect 11
build 102 12 cancelled success
publish
expect 11
}

lane_2() {
begin "older run finishing after a newer one"
build 101 11 success success
build 100 10 in_progress in_progress
publish
expect 11
rm "$FAKE/artifacts-100"; sed -i '$d' "$FAKE/runs"
build 100 10 success success
: > "$FAKE/calls"
publish
[ $code = 0 ] || fail "exit $code"
expect 11
[ "$(downloads)" = 0 ] || fail "downloaded an older version"

begin "newest build of several"
build 100 10 success success
build 102 12 success success
build 101 11 success success
publish
expect 12
[ "$(downloads)" = 1 ] || fail "$(downloads) downloads for the Windows feed"

for how in 1 0; do
    begin "download failing half way, gh exit $how"
    build 100 10 success success
    publish
    build 101 11 success success
    echo $how > "$FAKE/cut-10114"
    publish
    [ $code = 1 ] || fail "exit $code"
    expect 10
    rm "$FAKE/cut-10114"
    publish
    [ $code = 0 ] || fail "exit $code after the retry"
    expect 11
done
}

lane_3() {
begin "GitHub down"
build 100 10 success success
touch "$FAKE/down"
publish
[ $code = 1 ] || fail "exit $code"
expect none

begin "only push runs on main"
build 100 10 success success
build 101 11 success success workflow_dispatch
build 102 12 success success push experiment/kmp-v2
publish
expect 10

begin "commit the clone has not fetched"
build 100 22 success success
publish
[ $code = 0 ] || fail "exit $code"
expect 22

begin "installer version is not its commit's"
build 100 9 success success
build 101 10 success success push main 1
publish
[ $code = 1 ] || fail "exit $code"
expect none
grep -q 'windows-x64: refused .*1001.*1010' "$tmp/out" || fail "did not say which versions differ"
: > "$FAKE/calls"
publish
[ $code = 0 ] || fail "exit $code when the refused build is still the newest"
[ "$(downloads)" = 0 ] || fail "downloaded a refused build again"
build 102 11 success success
publish
expect 11

for field in PACKAGED_CODE=1001 PACKAGED_NAME=0.1.1+$(sha_of 10 | cut -c1-7) PACKAGED_NAME=0.1.10+0000000 PACKAGED_NAME=0.1.10 PACKAGED_FILE=1; do
    begin "only $field is wrong"
    export "${field?}"
    build 100 10 success success
    unset "${field%%=*}"
    publish
    [ $code = 1 ] || fail "exit $code"
    expect none
done

begin "artifact expired or without a digest"
build 100 10 success success
build 101 11 success success
sed -i 's/"expired":false/"expired":true/' "$FAKE/artifacts-100"
sed -i 's/"digest":"[^"]*"/"digest":null/' "$FAKE/artifacts-101"
publish
[ $code = 0 ] || fail "exit $code"
expect none
[ "$(downloads)" = 0 ] || fail "downloaded an artifact it can't check"

begin "artifact that is no zip"
build 100 10 success failure
echo broken > "$FAKE/zip-10014"
sed -i "s/sha256:[0-9a-f]*/sha256:$(sha256sum < "$FAKE/zip-10014" | cut -d' ' -f1)/" "$FAKE/artifacts-100"
publish
[ $code = 1 ] || fail "exit $code"
: > "$FAKE/calls"
publish
[ $code = 0 ] || fail "exit $code for the same artifact"
[ "$(downloads)" = 0 ] || fail "downloaded it again"
expect none
}

lane_4() {
begin "pruning"
for n in 10 11 12; do build "1$n" "$n" success success; publish; done
[ "$(ls "$volume/web/updates/desktop/windows-x64" | tr '\n' ' ')" = "update.json viptv-1011.msi viptv-1012.msi " ] ||
    fail "Windows keeps $(ls "$volume/web/updates/desktop/windows-x64" | tr '\n' ' ')"

begin "upload failing"
build 100 10 success success
touch "$tmp/put-fails"
publish
[ $code = 1 ] || fail "exit $code"
expect none
rm "$tmp/put-fails"
publish
[ $code = 0 ] || fail "exit $code after the retry"
expect 10

begin "two copies at once"
build 100 10 success success
FAKE_DOWNLOAD_SECONDS=0.5 "$agents/publish-desktop-installers.sh" > "$tmp/one" 2>&1 & one=$!
FAKE_DOWNLOAD_SECONDS=0.5 "$agents/publish-desktop-installers.sh" > "$tmp/two" 2>&1 & two=$!
wait $one || fail "the first copy failed: $(cat "$tmp/one")"
wait $two || fail "the second copy failed: $(cat "$tmp/two")"
expect 10
[ "$(downloads)" = 1 ] || fail "$(downloads) downloads for the Windows feed"

begin "newer version published during the download"
build 100 10 success failure
feed=$state/web/updates/desktop/windows-x64
printf '#!/bin/sh\nmkdir -p %s && echo "{\\"version_code\\": 1015}" > %s/update.json\n' "$feed" "$feed" > "$FAKE/while-downloading"
chmod +x "$FAKE/while-downloading"
publish
[ $code = 0 ] || fail "exit $code"
[ "$(jq .version_code "$feed/update.json")" = 1015 ] || fail "the feed went back to $(jq .version_code "$feed/update.json")"

begin "web root being staged"
build 100 10 success success
(exec 7> "$state/.web-stage.lock"; flock 7; touch "$tmp/staging"; sleep 1.5; served windows-x64 > "$tmp/while-staging"; rm "$tmp/staging") & holder=$!
until [ -e "$tmp/staging" ]; do sleep 0.05; done
publish
wait $holder
[ "$(cat "$tmp/while-staging")" = none ] || fail "published while the web root was being staged"
expect 10

begin "dry run"
build 100 10 success success
build 101 11 success queued
publish --dry-run
[ $code = 0 ] || fail "exit $code"
expect none
[ "$(find "$state" -type f | wc -l)" = 1 ] || fail "changed the state directory: $(find "$state" -type f)"
grep -q 'windows-x64: would publish 0.1.11+' "$tmp/out" || fail "did not name the Windows build"
! grep -q test.invalid "$tmp/out" || fail "printed the server's address"

begin "Linux native image"
checkout=$tmp/checkout
git clone -q "$tmp/app.git" "$checkout"
cat > "$checkout/tools/build_linux_mpv_runtime.py" <<'PY'
import pathlib, sys
if '--print-cache-key' in sys.argv:
    print('linux-mpv-runtime-test')
else:
    out = pathlib.Path(sys.argv[sys.argv.index('--output') + 1])
    out.mkdir()
    (out / 'manifest.json').write_text('{}')
PY
printf 'import sys\n' > "$checkout/tools/verify_linux_mpv_runtime.py"
cat > "$checkout/tools/verify_desktop.py" <<'PY'
import os, sys
sys.exit(int(os.getenv("VERIFY_FAIL", "0")))
PY
jdk=$state/portable/graalvm-25.0.4-linux-x64-76007c309f82
mkdir -p "$jdk/bin" "$jdk/lib"
printf '#!/bin/sh\n' > "$jdk/bin/native-image"
chmod +x "$jdk/bin/native-image"
printf 'GRAALVM_VERSION="25.0.4"\n' > "$jdk/release"
printf 'AWT' > "$jdk/lib/libjawt.so"
cat > "$checkout/tools/build_desktop_native_image.sh" <<'SH'
#!/usr/bin/env bash
set -eu
test "$VIPTV_NATIVE_IMAGE_CONTAINER" = baseline
test -x "$GRAALVM_HOME/bin/native-image"
test -d "$VIPTV_MPV_RUNTIME_DIR"
printf '%s\n' "$@" > gradle-args
image=composeApp/build/native-image
mkdir -p "$image/bin" "$image/lib/app"
printf '#!/bin/sh\n' > "$image/bin/VIPTV" && chmod +x "$image/bin/VIPTV"
printf '[JavaOptions]\njava-options=-Dviptv.version.code=1022\njava-options=-Dviptv.version.name=0.1.22+%s\n' "$(git rev-parse --short=7 HEAD)" > "$image/lib/app/VIPTV.cfg"
SH
VERIFY_FAIL=1 "$agents/publish-desktop-update.sh" "$checkout" > "$tmp/out" 2>&1 && fail "an unverified app passed"
[ "$(served linux-x64)" = none ] || fail "published a failed build"
"$agents/publish-desktop-update.sh" "$checkout" > "$tmp/out" 2>&1 || fail "exit $?"
[ "$(served linux-x64)" = "1022 0.1.22+$(sha_of 22 | cut -c1-7) archive" ] || fail "Linux serves '$(served linux-x64)'"
grep -Eq '^-Pviptv\.updateFallback=https://[^/{]+/updates/desktop/\{slug\}/update\.json$' "$checkout/gradle-args" ||
    fail "the build got no update address of its own"
tail -1 "$tmp/out" | grep -q '^published ' || fail "the last line does not name the published build"
rm "$state/web/updates/desktop/linux-x64/update.json"
touch "$tmp/put-fails"
"$agents/publish-desktop-update.sh" "$checkout" > "$tmp/out" 2>&1 && fail "a failed upload passed"
rm "$tmp/put-fails"
echo '{"version_code":1023}' > "$state/web/updates/desktop/linux-x64/update.json"
"$agents/publish-desktop-update.sh" "$checkout" > "$tmp/out" 2>&1 || fail "an older build failed"
[ "$(jq .version_code "$state/web/updates/desktop/linux-x64/update.json")" = 1023 ] || fail "Linux feed went backwards"
}

"lane_$1"
exit "$((failures > 0))"
