#!/usr/bin/env bash
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

clone=$tmp/app
mkdir -p "$clone/tools"
cat > "$clone/tools/desktop-test-shards.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case ${1:-} in
    check)
        [ "${FAKE_CHECK_FAIL:-}" != 1 ] || { echo "bad split" >&2; exit 1; }
        echo "3 test classes"
        ;;
    list)
        [ "${FAKE_LIST_FAIL:-}" != 1 ] || { echo "bad list" >&2; exit 1; }
        [ "${FAKE_LIST_EMPTY:-}" != 1 ] || exit 0
        printf 'FakeATest\nFakeBTest\nFakeCTest\n'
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
printf '%s\n' "$*" >> "$state/gradle.log"
[ "${FAKE_GRADLE_FAIL:-}" != 1 ] || exit 99
printf 'start %s\n' "$$" >> "$state/events"
sleep "${FAKE_SLEEP:-0.05}"
dir=$FAKE_APP/composeApp/build/test-results/desktopTest
mkdir -p "$dir"
write_ok() {
    local cls=$1
    printf '<testsuite name="%s" tests="1" failures="0" errors="0"><testcase classname="%s" name="ok"/></testsuite>\n' "$cls" "$cls" > "$dir/TEST-$cls.xml"
}
if [ "${FAKE_DIE:-}" = 1 ]; then
    write_ok FakeATest
    printf 'end %s\n' "$$" >> "$state/events"
    exit 137
fi
for cls in FakeATest FakeBTest FakeCTest; do
    if [ "${FAKE_ZERO_CLASS:-}" = "$cls" ]; then
        printf '<testsuite name="%s" tests="0" failures="0" errors="0"></testsuite>\n' "$cls" > "$dir/TEST-$cls.xml"
    elif [ "${FAKE_FAIL_CLASS:-}" = "$cls" ]; then
        printf '<testsuite name="%s" tests="1" failures="1" errors="0"><testcase classname="%s" name="broken"><failure message="no"/></testcase></testsuite>\n' "$cls" "$cls" > "$dir/TEST-$cls.xml"
    else
        write_ok "$cls"
    fi
done
printf 'end %s\n' "$$" >> "$state/events"
[ -z "${FAKE_FAIL_CLASS:-}" ] || exit 1
exit 0
SH
chmod +x "$clone/gradlew"
cat > "$tmp/heavy" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/heavy.log"
exec "$@"
SH
chmod +x "$tmp/heavy"

export FAKE_APP=$clone GATE_HEAVY=$tmp/heavy
unset GATE_DESKTOP_TEST_FORKS
. "$here/app-desktop-tests.sh"

run_case() {
    local name=$1
    export FAKE_STATE=$tmp/$name
    mkdir -p "$FAKE_STATE"
    mkdir -p "$clone/composeApp/build/test-results/desktopTest"
    echo stale > "$clone/composeApp/build/test-results/desktopTest/TEST-FakeStaleTest.xml"
    out=$(gate_app_desktop_tests "$clone" "$tmp/run-$name" 2>&1)
    code=$?
}

echo "all pass:"
unset FAKE_CHECK_FAIL FAKE_LIST_FAIL FAKE_LIST_EMPTY FAKE_GRADLE_FAIL FAKE_DIE FAKE_ZERO_CLASS FAKE_FAIL_CLASS
run_case pass
[ "$code" = 0 ] || fail "all pass returned $code: $out"
case $out in *"tests=3 failed=0"*) ;; *) fail "all pass summary: $out" ;; esac
[ "$(grep -c . "$FAKE_STATE/gradle.log")" = 1 ] || fail "expected one gradle call: $(cat "$FAKE_STATE/gradle.log")"
[ "$(grep -c '\./gradlew' "$FAKE_STATE/heavy.log")" = 1 ] || fail "gradle did not go through heavy"
grep -q -- '--max-workers=6 -Pviptv.desktopTestForks=6 --continue' "$FAKE_STATE/gradle.log" || fail "fork arguments missing: $(cat "$FAKE_STATE/gradle.log")"
grep -q ':composeApp:desktopTest :composeApp:compileKotlinWasmJs' "$FAKE_STATE/gradle.log" || fail "tasks missing: $(cat "$FAKE_STATE/gradle.log")"
[ ! -e "$clone/composeApp/build/test-results/desktopTest/TEST-FakeStaleTest.xml" ] || fail "stale result was not removed"
[ -f "$tmp/run-pass/desktopTest.log" ] || fail "no desktopTest log"
echo "  1 gradle call, 1 heavy call, forks 6"

echo "forks are overridable:"
export GATE_DESKTOP_TEST_FORKS=4
run_case forks
[ "$code" = 0 ] || fail "override run returned $code: $out"
grep -q -- '--max-workers=4 -Pviptv.desktopTestForks=4' "$FAKE_STATE/gradle.log" || fail "override not used: $(cat "$FAKE_STATE/gradle.log")"
unset GATE_DESKTOP_TEST_FORKS
echo "  forks 4"

echo "one test fails:"
export FAKE_FAIL_CLASS=FakeBTest
run_case fail
[ "$code" != 0 ] || fail "failing test did not fail the gate: $out"
case $out in *"gradle exited 1"*) ;; *) fail "gradle exit not reported: $out" ;; esac
case $out in *"failed tests: FakeBTest.broken"*) ;; *) fail "failed test name missing: $out" ;; esac
case $out in *"tests=3 failed=1 ['FakeBTest']"*) ;; *) fail "failure summary wrong: $out" ;; esac
echo "  $(echo "$out" | grep -E 'gradle exited|failed tests|tests=' | tr '\n' ' ')"

echo "gradle dies leaving classes without results:"
unset FAKE_FAIL_CLASS
export FAKE_DIE=1
run_case die
[ "$code" != 0 ] || fail "dead gradle did not fail the gate: $out"
case $out in *"gradle exited 137"*) ;; *) fail "dead exit not reported: $out" ;; esac
case $out in *"missing 2 class result(s): FakeBTest, FakeCTest"*) ;; *) fail "missing results not reported: $out" ;; esac
case $out in *"tests=1 failed=0"*) ;; *) fail "partial results summary wrong: $out" ;; esac
echo "  $(echo "$out" | grep -E 'gradle exited|missing|tests=' | tr '\n' ' ')"

echo "one class reports zero tests:"
unset FAKE_DIE
export FAKE_ZERO_CLASS=FakeCTest
run_case zero
[ "$code" != 0 ] || fail "zero-test class did not fail the gate: $out"
case $out in *"zero tests in FakeCTest"*) ;; *) fail "zero-test class not reported: $out" ;; esac
case $out in *"tests=2 failed=0"*) ;; *) fail "zero-test summary wrong: $out" ;; esac
echo "  $(echo "$out" | grep -E 'zero tests|tests=' | tr '\n' ' ')"

echo "a bad split fails before running gradle:"
unset FAKE_ZERO_CLASS
export FAKE_CHECK_FAIL=1
run_case badsplit
[ "$code" != 0 ] || fail "bad split returned 0: $out"
[ ! -e "$FAKE_STATE/gradle.log" ] || fail "bad split still ran gradle"
[ ! -e "$FAKE_STATE/heavy.log" ] || fail "bad split still ran heavy"
case $out in *"tests=0 failed=0"*) ;; *) fail "bad split summary wrong: $out" ;; esac
echo "  $(echo "$out" | head -2 | tr '\n' ' ')"

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "PASS"
