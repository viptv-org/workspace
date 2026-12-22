#!/usr/bin/env bash
_app_desktop_tests_lib=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
_app_desktop_tests_agents=$(CDPATH='' cd -- "$_app_desktop_tests_lib/.." && pwd)
if ! declare -F gate_gradle >/dev/null; then
    . "$_app_desktop_tests_lib/kotlin-cache.sh"
fi

gate_app_desktop_tests() {
    local clone=$1 run=$2
    local tools=$clone/tools/desktop-test-shards.sh
    local heavy=${GATE_HEAVY:-$_app_desktop_tests_agents/heavy.sh}
    local forks=${GATE_DESKTOP_TEST_FORKS:-6}
    local log=$run/desktopTest.log
    local expected=$run/desktopTest-classes.txt
    local code problem=0

    mkdir -p "$run"
    rm -rf "$clone/composeApp/build/test-results/desktopTest"

    if ! SHARDS=1 "$tools" check > "$run/desktopTest-classes.log" 2>&1; then
        cat "$run/desktopTest-classes.log"
        echo "tests=0 failed=0 []"
        cp "$run/desktopTest-classes.log" "$log"
        return 1
    fi
    if ! SHARDS=1 SHARD=0 "$tools" list > "$expected" 2> "$run/desktopTest-classes.err"; then
        cat "$run/desktopTest-classes.err"
        echo "tests=0 failed=0 []"
        cp "$run/desktopTest-classes.err" "$log"
        return 1
    fi
    if [ ! -s "$expected" ]; then
        echo "no desktop test classes found"
        echo "tests=0 failed=0 []"
        : > "$log"
        return 1
    fi

    ( cd "$clone" && gate_gradle "$clone" "$log" "$heavy" \
        ./gradlew --max-workers="$forks" -Pviptv.desktopTestForks="$forks" --continue \
        -Dorg.gradle.daemon.idletimeout=900000 \
        :composeApp:desktopTest :composeApp:compileKotlinWasmJs )
    code=$?
    if [ "$code" != 0 ]; then
        echo "gradle exited $code (see $log)"
        problem=1
    fi

    APP=$clone EXPECTED=$expected python3 - <<'PY' || problem=1
import glob
import os
import sys
import xml.etree.ElementTree as E

app = os.environ['APP']
expected = [line.strip() for line in open(os.environ['EXPECTED']) if line.strip()]
expected_set = set(expected)
directory = os.path.join(app, 'composeApp/build/test-results/desktopTest')
files = sorted(glob.glob(directory + '/TEST-*.xml'))
seen = set()
total = failed = 0
failed_classes = []
failed_tests = []
problems = []

for path in files:
    cls = os.path.basename(path)[5:-4]
    if cls in seen:
        problems.append(f'duplicate results for {cls}')
    seen.add(cls)
    if cls not in expected_set:
        problems.append(f'unexpected results for {cls}')
    try:
        root = E.parse(path).getroot()
    except Exception as error:
        problems.append(f'unreadable result {os.path.basename(path)}: {error}')
        continue
    tests = int(root.get('tests') or 0)
    failures = int(root.get('failures') or 0) + int(root.get('errors') or 0)
    total += tests
    failed += failures
    if tests == 0:
        problems.append(f'zero tests in {cls}')
    if failures:
        failed_classes.append(cls)
        for case in root.iter('testcase'):
            if case.find('failure') is not None or case.find('error') is not None:
                failed_tests.append(f"{case.get('classname') or cls}.{case.get('name') or '?'}")

if not files:
    problems.append('no test results')
else:
    missing = [name for name in expected if name not in seen]
    if missing:
        more = ' ...' if len(missing) > 5 else ''
        problems.append(f'missing {len(missing)} class result(s): ' + ', '.join(missing[:5]) + more)

print(f"tests={total} failed={failed} {sorted(set(failed_classes))}")
if failed_tests:
    print("failed tests: " + ", ".join(sorted(set(failed_tests))))
for problem in problems:
    print("ERROR: " + problem)
sys.exit(1 if problems or failed_classes or failed else 0)
PY

    return "$problem"
}
