#!/usr/bin/env bash
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

clone=$tmp/app
mkdir -p "$clone/tools" "$clone/composeApp/src/commonTest/kotlin" \
    "$clone/composeApp/build/classes/kotlin/desktop/test" \
    "$clone/composeApp/build/processedResources/desktop/main" \
    "$clone/native/core"
echo keep > "$clone/composeApp/build/classes/kotlin/desktop/test/Keep.class"
echo keep > "$clone/composeApp/build/processedResources/desktop/main/keep"
echo sub > "$clone/native/core/marker"
cat > "$clone/tools/desktop-test-shards.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case ${1:-} in
    check)
        [ "${FAKE_CHECK_FAIL:-}" != 1 ] || { echo "bad split" >&2; exit 1; }
        echo "${SHARDS} test classes"
        ;;
    list)
        echo "Fake${SHARD}Test"
        ;;
    *) exit 2 ;;
esac
SH
chmod +x "$clone/tools/desktop-test-shards.sh"
cat > "$clone/gradlew" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
state=${FAKE_STATE:?}
mkdir -p "$state"
if printf '%s\n' "$@" | grep -qx ':composeApp:desktopTestClasses'; then
    printf 'prepare %s\n' "$*" >> "$state/events"
    exit 0
fi
sroot=
cache=
tests=()
while [ $# -gt 0 ]; do
    case $1 in
        -Dviptv.gate.shardRoot=*) sroot=${1#*=} ;;
        --project-cache-dir) cache=$2; shift ;;
        --tests) tests+=("$2"); shift ;;
    esac
    shift
done
index=${sroot##*/}
[ -n "$sroot" ] && [ "$cache" = "$sroot/project-cache" ] && [ -f "$state/init.gradle" ] || {
    echo "bad shard args: sroot=$sroot cache=$cache" >&2
    exit 90
}
printf 'start %s %s %s\n' "$$" "$index" "$sroot" >> "$state/events"
sleep "${FAKE_SLEEP:-0.15}"
if [ "${FAKE_DIE_SHARD:-}" = "$index" ]; then
    printf 'end %s %s\n' "$$" "$index" >> "$state/events"
    exit 137
fi
dir=$sroot/composeApp/build/test-results/desktopTest
mkdir -p "$dir"
for cls in "${tests[@]}"; do
    file=$dir/TEST-$cls.xml
    if [ "${FAKE_FAIL_SHARD:-}" = "$index" ] && [ "$cls" = "${tests[0]}" ]; then
        printf '<testsuite name="%s" tests="1" failures="1" errors="0"><testcase classname="%s" name="broken"><failure message="no"/></testcase></testsuite>\n' "$cls" "$cls" > "$file"
    elif [ "${FAKE_ZERO_SHARD:-}" = "$index" ]; then
        printf '<testsuite name="%s" tests="0" failures="0" errors="0"></testsuite>\n' "$cls" > "$file"
    else
        printf '<testsuite name="%s" tests="1" failures="0" errors="0"><testcase classname="%s" name="ok"/></testsuite>\n' "$cls" "$cls" > "$file"
    fi
done
printf 'end %s %s\n' "$$" "$index" >> "$state/events"
if [ "${FAKE_FAIL_SHARD:-}" = "$index" ]; then exit 1; fi
exit 0
SH
chmod +x "$clone/gradlew"
cat > "$tmp/heavy" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/heavy.log"
exec "$@"
SH
chmod +x "$tmp/heavy"
cp "$here/app-desktop-tests.init.gradle" "$tmp/init.gradle"

export GATE_HEAVY=$tmp/heavy GATE_DESKTOP_SHARDS=6
export VIPTV_HEAVY_LOCK_DIR=$tmp/heavy-lock VIPTV_HEAVY_SLOTS=3
. "$here/app-desktop-tests.sh"

run_case() {
    local name=$1
    export FAKE_STATE=$tmp/$name
    mkdir -p "$FAKE_STATE"
    cp "$tmp/init.gradle" "$FAKE_STATE/init.gradle"
    out=$(gate_app_desktop_tests "$clone" "$tmp/run-$name" 2>&1)
    code=$?
}

max_concurrency() {
    python3 - "$1/events" <<'PY'
import sys
active = peak = 0
for line in open(sys.argv[1]):
    parts = line.split()
    if not parts or parts[0] == 'prepare':
        continue
    if parts[0] == 'start':
        active += 1
        peak = max(peak, active)
    elif parts[0] == 'end':
        active -= 1
print(peak)
PY
}

echo "all parts pass:"
unset FAKE_FAIL_SHARD FAKE_DIE_SHARD FAKE_ZERO_SHARD FAKE_CHECK_FAIL
run_case pass
[ "$code" = 0 ] || fail "all pass returned $code: $out"
case $out in *"tests=6 failed=0"*) ;; *) fail "all pass summary: $out" ;; esac
[ "$(grep -c '^prepare ' "$FAKE_STATE/events")" = 1 ] || fail "prepare ran more than once"
[ "$(grep -c '^start ' "$FAKE_STATE/events")" = 6 ] || fail "not all 6 shards ran"
[ "$(grep -c '\./gradlew' "$FAKE_STATE/heavy.log")" = 7 ] || fail "gradle calls did not all go through heavy: $(cat "$FAKE_STATE/heavy.log")"
[ "$(max_concurrency "$FAKE_STATE")" = 2 ] || fail "peak concurrency was $(max_concurrency "$FAKE_STATE"), expected 2 (slots - 1)"
run=$tmp/run-pass
[ "$(find "$clone/composeApp/build/test-results/desktopTest" -name 'TEST-*.xml' | wc -l)" = 6 ] || fail "main results were not merged"
[ "$(readlink "$run/desktopTest-shards/0/composeApp/src")" = "$clone/composeApp/src" ] || fail "shard working tree lacks src symlink"
[ "$(readlink "$run/desktopTest-shards/0/composeApp/build/classes")" = "$clone/composeApp/build/classes" ] || fail "shard build lacks prebuilt classes symlink"
[ "$(readlink "$run/desktopTest-shards/0/native")" = "$clone/native" ] || fail "shard working tree lacks parent symlink"
[ -f "$run/desktopTest.log" ] || fail "no combined desktopTest log"
echo "  6 shards, peak 2, 7 heavy calls"

echo "one part fails:"
export FAKE_FAIL_SHARD=2
run_case fail
[ "$code" != 0 ] || fail "failing shard did not fail the gate: $out"
case $out in *"failed tests: Fake2Test.broken"*) ;; *) fail "failed test name missing: $out" ;; esac
case $out in *"tests=6 failed=1 ['Fake2Test']"*) ;; *) fail "failure summary wrong: $out" ;; esac
echo "  $(echo "$out" | head -2 | tr '\n' ' ')"

echo "one part dies without results:"
unset FAKE_FAIL_SHARD
export FAKE_DIE_SHARD=3
run_case die
[ "$code" != 0 ] || fail "dead shard did not fail the gate: $out"
case $out in *"gradle exited 137"*) ;; *) fail "dead shard exit not reported: $out" ;; esac
case $out in *"shard 3: no test results"*) ;; *) fail "missing results not reported: $out" ;; esac
case $out in *"tests=5 failed=0"*) ;; *) fail "dead shard still counted tests: $out" ;; esac
echo "  $(echo "$out" | grep -E 'gradle exited|no test results|tests=' | tr '\n' ' ')"

echo "one part reports zero tests:"
unset FAKE_DIE_SHARD
export FAKE_ZERO_SHARD=4
run_case zero
[ "$code" != 0 ] || fail "zero-test shard did not fail the gate: $out"
case $out in *"zero tests"*) ;; *) fail "zero-test shard not reported: $out" ;; esac
case $out in *"tests=5 failed=0"*) ;; *) fail "zero-test summary wrong: $out" ;; esac
echo "  $(echo "$out" | grep -E 'zero tests|tests=' | tr '\n' ' ')"

echo "a bad split fails before running gradle:"
unset FAKE_ZERO_SHARD
export FAKE_CHECK_FAIL=1
run_case badsplit
[ "$code" != 0 ] || fail "bad split returned 0: $out"
[ ! -e "$FAKE_STATE/heavy.log" ] || fail "bad split still ran heavy"
case $out in *"tests=0 failed=0"*) ;; *) fail "bad split summary wrong: $out" ;; esac
echo "  $(echo "$out" | head -2 | tr '\n' ' ')"

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "PASS"
