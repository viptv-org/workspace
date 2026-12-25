#!/usr/bin/env bash
# Checks prune-gradle-cache.sh: removes old entries of the app's Gradle version
# and modules from the build cache, keeps young entries, other versions, other
# modules, unreadable or broken entries and files Gradle keeps for itself, runs
# at most once an hour, prints what it freed and always exits 0.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/prune-gradle-cache.sh
tmp=$(mktemp -d)
cleanup() { chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
check() { if eval "$1"; then echo "ok: $2"; else fail "$2"; fi; }

t0=$(date +%s)
export GRADLE_CACHE_TRIM_DIR=$tmp/cache
export GRADLE_CACHE_TRIM_STAMP=$tmp/state/stamp
export GRADLE_CACHE_TRIM_WRAPPER=$tmp/gradle-wrapper.properties
mkdir -p "$GRADLE_CACHE_TRIM_DIR"
cat > "$GRADLE_CACHE_TRIM_WRAPPER" <<'EOF'
distributionBase=GRADLE_USER_HOME
distributionPath=wrapper/dists
distributionUrl=https\://services.gradle.org/distributions/gradle-9.3.1-bin.zip
EOF

name() { printf '%032x' "$1"; }
entry() {
    python3 - "$GRADLE_CACHE_TRIM_DIR/$1" "$2" "$3" <<'PY'
import io, sys, tarfile
path, version, identity = sys.argv[1], sys.argv[2], sys.argv[3]
data = ('#Generated origin information\n'
        'gradleVersion=%s\n'
        'identity=%s\n'
        'type=org.gradle.api.internal.tasks.execution.TaskExecution\n' % (version, identity)).encode()
with tarfile.open(path, 'w:gz') as tar:
    info = tarfile.TarInfo('METADATA')
    info.size = len(data)
    tar.addfile(info, io.BytesIO(data))
PY
}
age() { local at=$1; shift; touch -h -d "@$at" "$@"; }
run_at() {
    out=$(env GRADLE_CACHE_TRIM_NOW="$1" timeout 30 bash "$script" 2>"$tmp/err")
    code=$?
}

ours_old_compose=$(name 1)
ours_old_android=$(name 2)
ours_old_baseline=$(name 3)
ours_old_ffmpeg=$(name 4)
ours_just_over=$(name 5)
ours_new=$(name 6)
ours_just_under=$(name 7)
other_version=$(name 8)
other_module=$(name 9)
nested_module=$(name 10)
hashed_identity=$(name 11)
corrupt=$(name 12)
a_dir=$(name 13)
lock_file=build-cache-1.lock
gc_file=gc.properties
temp_file=$(name 14).tmp

entry "$ours_old_compose" 9.3.1 '\:composeApp\:compileKotlinDesktop'
entry "$ours_old_android" 9.3.1 '\:androidApp\:minifyQaWithR8'
entry "$ours_old_baseline" 9.3.1 '\:baselineprofile\:generateBaselineProfile'
entry "$ours_old_ffmpeg" 9.3.1 '\:media3-ffmpeg\:compile'
entry "$ours_just_over" 9.3.1 '\:composeApp\:compileKotlinWasmJs'
entry "$ours_new" 9.3.1 '\:composeApp\:desktopTest'
entry "$ours_just_under" 9.3.1 '\:composeApp\:desktopTest'
entry "$other_version" 9.3.0 '\:composeApp\:desktopTest'
entry "$other_module" 9.3.1 '\:playbackGateway\:compile'
entry "$nested_module" 9.3.1 '\:otherProject\:composeApp\:desktopTest'
entry "$hashed_identity" 9.3.1 '37e7a5fc7deec6bb4f765307f2c4bc37'
printf 'not a gzip tar' > "$GRADLE_CACHE_TRIM_DIR/$corrupt"
mkdir -p "$GRADLE_CACHE_TRIM_DIR/$a_dir"
printf x > "$GRADLE_CACHE_TRIM_DIR/$lock_file"
printf x > "$GRADLE_CACHE_TRIM_DIR/$gc_file"
printf x > "$GRADLE_CACHE_TRIM_DIR/$temp_file"
for f in "$ours_old_compose" "$ours_old_android" "$ours_old_baseline" "$ours_old_ffmpeg" \
    "$ours_just_over" "$other_version" "$other_module" "$nested_module" "$hashed_identity" \
    "$corrupt" "$a_dir" "$lock_file" "$gc_file" "$temp_file"; do
    age $((t0 - 25 * 3600)) "$GRADLE_CACHE_TRIM_DIR/$f"
done
age $((t0 - 24 * 3600 - 60)) "$GRADLE_CACHE_TRIM_DIR/$ours_just_over"
age $((t0 - 24 * 3600 + 60)) "$GRADLE_CACHE_TRIM_DIR/$ours_just_under"
age $((t0 - 3600)) "$GRADLE_CACHE_TRIM_DIR/$ours_new"

unreadable=$(name 15)
if [ "$(id -u)" != 0 ]; then
    entry "$unreadable" 9.3.1 '\:composeApp\:desktopTest'
    age $((t0 - 25 * 3600)) "$GRADLE_CACHE_TRIM_DIR/$unreadable"
    chmod 000 "$GRADLE_CACHE_TRIM_DIR/$unreadable"
fi

run_at "$t0"
check '[ "$code" = 0 ]' "mixed entries: exit 0"
for f in "$ours_old_compose" "$ours_old_android" "$ours_old_baseline" "$ours_old_ffmpeg" "$ours_just_over"; do
    check '[ ! -e "$GRADLE_CACHE_TRIM_DIR/$f" ]' "mixed entries: old app entry ${f:0:8} is removed"
done
for f in "$ours_new" "$ours_just_under" "$other_version" "$other_module" "$nested_module" \
    "$hashed_identity" "$corrupt" "$a_dir" "$lock_file" "$gc_file" "$temp_file"; do
    check '[ -e "$GRADLE_CACHE_TRIM_DIR/$f" ]' "mixed entries: kept ${f:0:12}"
done
if [ "$(id -u)" != 0 ]; then
    check '[ -e "$GRADLE_CACHE_TRIM_DIR/$unreadable" ]' "mixed entries: an unreadable entry stays"
fi
check 'grep -q "prune-gradle-cache: removed 5 entries, freed [1-9]" <<<"$out"' "mixed entries: says how many and how much it freed"

rm -f "$GRADLE_CACHE_TRIM_DIR/$ours_just_under"
later=$(name 20)
entry "$later" 9.3.1 '\:composeApp\:desktopTest'
age $((t0 - 25 * 3600)) "$GRADLE_CACHE_TRIM_DIR/$later"
run_at $((t0 + 1800))
check '[ "$code" = 0 ]' "within the hour: exit 0"
check '[ -e "$GRADLE_CACHE_TRIM_DIR/$later" ]' "within the hour: nothing is removed"
run_at $((t0 + 3600))
check '[ "$code" = 0 ]' "an hour later: exit 0"
check '[ ! -e "$GRADLE_CACHE_TRIM_DIR/$later" ]' "an hour later: the old app entry is removed"
check 'grep -q "prune-gradle-cache: removed 1 entries" <<<"$out"' "an hour later: says how much it freed"

GRADLE_CACHE_TRIM_STAMP=$tmp/state/stamp-lock GRADLE_CACHE_TRIM_DIR=$tmp/cache GRADLE_CACHE_TRIM_NOW=$((t0 + 7200)) \
    timeout 30 bash "$script" > /dev/null 2>&1
code=$?
check '[ "$code" = 0 ]' "fresh stamp: exit 0"

missing=$(name 21)
GRADLE_CACHE_TRIM_WRAPPER=$tmp/no-wrapper.properties GRADLE_CACHE_TRIM_STAMP=$tmp/state/missing-stamp \
    GRADLE_CACHE_TRIM_DIR=$tmp/cache GRADLE_CACHE_TRIM_NOW=$((t0 + 10800)) \
    timeout 30 bash "$script" > "$tmp/out" 2>"$tmp/err"
code=$?
check '[ "$code" = 0 ]' "no wrapper: exit 0"
check 'grep -q "no Gradle version" "$tmp/err"' "no wrapper: the missing version is reported"
check '[ ! -e "$tmp/state/missing-stamp" ]' "no wrapper: the hourly stamp is not touched"

mkdir -p "$GRADLE_CACHE_TRIM_DIR"
entry "$missing" 9.3.1 '\:composeApp\:desktopTest'
age $((t0 - 25 * 3600)) "$GRADLE_CACHE_TRIM_DIR/$missing"
GRADLE_CACHE_TRIM_WRAPPER=$tmp/no-wrapper.properties GRADLE_CACHE_TRIM_STAMP=$tmp/state/missing-stamp \
    GRADLE_CACHE_TRIM_NOW=$((t0 + 10800)) timeout 30 bash "$script" > /dev/null 2>&1
code=$?
check '[ "$code" = 0 ] && [ -e "$GRADLE_CACHE_TRIM_DIR/$missing" ]' "no wrapper: nothing is removed"

GRADLE_CACHE_TRIM_DIR=$tmp/no-cache GRADLE_CACHE_TRIM_STAMP=$tmp/no-cache-stamp \
    GRADLE_CACHE_TRIM_NOW=$((t0 + 14400)) timeout 30 bash "$script" > "$tmp/out" 2>"$tmp/err"
code=$?
check '[ "$code" = 0 ] && [ ! -s "$tmp/out" ]' "no cache dir: exit 0 and silent"
check '[ ! -e "$tmp/no-cache-stamp" ]' "no cache dir: no stamp is written"

mkdir -p "$tmp/bin-nopy"
for cmd in bash dirname grep tail flock mkdir git date; do
    p=$(command -v "$cmd" 2>/dev/null) || continue
    ln -sf "$p" "$tmp/bin-nopy/$cmd"
done
nopy=$(name 22)
entry "$nopy" 9.3.1 '\:composeApp\:desktopTest'
age $((t0 - 25 * 3600)) "$GRADLE_CACHE_TRIM_DIR/$nopy"
GRADLE_CACHE_TRIM_STAMP=$tmp/state/nopy-stamp GRADLE_CACHE_TRIM_NOW=$((t0 + 18000)) \
    env PATH="$tmp/bin-nopy" /bin/bash "$script" > "$tmp/out" 2>"$tmp/err"
code=$?
check '[ "$code" = 0 ]' "no python3: exit 0"
check '[ -e "$GRADLE_CACHE_TRIM_DIR/$nopy" ]' "no python3: nothing is removed"
check 'grep -q "python3 is not available" "$tmp/err"' "no python3: the missing interpreter is reported"

gate=$here/../app-batch-gate.sh
check 'grep -qF "lib/prune-gradle-cache.sh" "$gate"' "the app gate runs the trim"
check 'grep -qF "prune-gradle-cache.sh\" >> \"\$run/gradle-cache-trim.log\" 2>&1 </dev/null 8>&- &" "$gate"' "the trim runs detached and closes the gate lock"

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo "prune-gradle-cache: all checks passed"
