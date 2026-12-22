#!/usr/bin/env bash
_app_desktop_tests_lib=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
_app_desktop_tests_agents=$(CDPATH='' cd -- "$_app_desktop_tests_lib/.." && pwd)
if ! declare -F gate_gradle >/dev/null; then
    . "$_app_desktop_tests_lib/kotlin-cache.sh"
fi

_app_desktop_slots() {
    local dir=${VIPTV_HEAVY_LOCK_DIR:-/tmp}
    printf '%s\n' "${VIPTV_HEAVY_SLOTS:-$(cat "$dir/viptv-heavy-slots" 2>/dev/null || echo 3)}"
}

_app_desktop_shard_tree() {
    local clone=$1 root=$2 path name
    mkdir -p "$root/composeApp/build/test-results" "$root/composeApp/build/reports" "$root/composeApp/build/tmp"
    for path in "$clone"/* "$clone"/.[!.]* "$clone"/..?*; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        name=${path##*/}
        case $name in composeApp|.gradle) continue ;; esac
        ln -s "$path" "$root/$name"
    done
    for path in "$clone/composeApp"/* "$clone/composeApp"/.[!.]* "$clone/composeApp"/..?*; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        name=${path##*/}
        [ "$name" = build ] && continue
        ln -s "$path" "$root/composeApp/$name"
    done
    for path in "$clone/composeApp/build"/* "$clone/composeApp/build"/.[!.]* "$clone/composeApp/build"/..?*; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        name=${path##*/}
        case $name in test-results|reports|tmp) continue ;; esac
        ln -s "$path" "$root/composeApp/build/$name"
    done
}

_app_desktop_run_shard() {
    local clone=$1 run=$2 heavy=$3 init=$4 base=$5 status=$6 index=$7
    local sroot=$base/$index log=$run/desktopTest-$index.log code
    local args=()
    while IFS= read -r cls; do
        [ -n "$cls" ] && args+=(--tests "$cls")
    done < "$base/$index.classes"
    cd "$clone" || { echo 127 > "$status/$index"; return 127; }
    gate_gradle "$clone" "$log" "$heavy" \
        ./gradlew --max-workers=1 -Dorg.gradle.daemon.idletimeout=900000 \
        --project-cache-dir "$sroot/project-cache" \
        -I "$init" -Dviptv.gate.shardRoot="$sroot" \
        :composeApp:desktopTest \
        -x compileKotlinDesktop -x compileTestKotlinDesktop \
        -x compileDesktopMainJava -x compileDesktopTestJava \
        -x desktopJar -x desktopProcessResources -x desktopTestProcessResources \
        -x desktopMainClasses -x desktopTestClasses \
        -x assembleDesktopMainResources -x assembleDesktopTestResources \
        -x buildDesktopMpv -x buildDesktopEngine -x buildDesktopTorrent \
        -x checkDesktopMainComposeLibrariesCompatibility \
        -x checkDesktopTestComposeLibrariesCompatibility \
        -x kmpPartiallyResolvedDependenciesChecker \
        "${args[@]}"
    code=$?
    echo "$code" > "$status/$index"
    return "$code"
}

gate_app_desktop_tests() {
    local clone=$1 run=$2
    local tools=$clone/tools/desktop-test-shards.sh
    local heavy=${GATE_HEAVY:-$_app_desktop_tests_agents/heavy.sh}
    local init=$_app_desktop_tests_lib/app-desktop-tests.init.gradle
    local shards=${GATE_DESKTOP_SHARDS:-6}
    local base=$run/desktopTest-shards
    local status=$base/status
    local prepare_log=$run/desktopTest-prepare.log
    local i code slots concurrency next problem=0
    mkdir -p "$run"
    rm -rf "$base"
    mkdir -p "$base" "$status"
    rm -rf "$clone/composeApp/build/test-results/desktopTest"

    if ! SHARDS=$shards "$tools" check > "$run/desktopTest-shards.log" 2>&1; then
        cat "$run/desktopTest-shards.log"
        echo "tests=0 failed=0 []"
        cp "$run/desktopTest-shards.log" "$run/desktopTest.log"
        return 1
    fi

    ( cd "$clone" && gate_gradle "$clone" "$prepare_log" "$heavy" \
        ./gradlew --max-workers=1 -Dorg.gradle.daemon.idletimeout=900000 \
        :composeApp:desktopTestClasses :composeApp:desktopProcessResources \
        :composeApp:desktopTestProcessResources :composeApp:resolveDesktopTestRuntimeClasspath \
        :composeApp:compileKotlinWasmJs )
    code=$?
    if [ "$code" != 0 ]; then
        echo "tests=0 failed=0 []"
        cp "$prepare_log" "$run/desktopTest.log" 2>/dev/null || : > "$run/desktopTest.log"
        return "$code"
    fi

    for ((i = 0; i < shards; i++)); do
        if ! SHARDS=$shards SHARD=$i "$tools" list > "$base/$i.classes" 2> "$base/$i.classes.err"; then
            cat "$base/$i.classes.err"
            echo "tests=0 failed=0 []"
            cp "$prepare_log" "$run/desktopTest.log" 2>/dev/null || : > "$run/desktopTest.log"
            return 1
        fi
        if [ ! -s "$base/$i.classes" ]; then
            echo "shard $i: no test classes assigned"
            echo "tests=0 failed=0 []"
            cp "$prepare_log" "$run/desktopTest.log" 2>/dev/null || : > "$run/desktopTest.log"
            return 1
        fi
        _app_desktop_shard_tree "$clone" "$base/$i"
    done

    slots=$(_app_desktop_slots)
    concurrency=$((slots > 1 ? slots - 1 : 1))
    for ((next = 0; next < shards; next += concurrency)); do
        local -a wave=()
        for ((i = next; i < next + concurrency && i < shards; i++)); do
            _app_desktop_run_shard "$clone" "$run" "$heavy" "$init" "$base" "$status" "$i" &
            wave+=("$!")
        done
        wait "${wave[@]}" 2>/dev/null || true
    done

    for ((i = 0; i < shards; i++)); do
        code=$(cat "$status/$i" 2>/dev/null || echo 127)
        if [ "$code" != 0 ]; then
            echo "shard $i: gradle exited $code (see $run/desktopTest-$i.log)"
            problem=1
        fi
    done

    : > "$run/desktopTest.log"
    [ -f "$prepare_log" ] && cat "$prepare_log" >> "$run/desktopTest.log"
    for ((i = 0; i < shards; i++)); do
        if [ -f "$run/desktopTest-$i.log" ]; then
            printf '\n--- desktop test shard %s ---\n' "$i" >> "$run/desktopTest.log"
            cat "$run/desktopTest-$i.log" >> "$run/desktopTest.log"
        fi
    done

    CLONE=$clone SHARD_BASE=$base SHARDS=$shards python3 - <<'PY' || problem=1
import glob
import os
import shutil
import sys
import xml.etree.ElementTree as E

clone = os.environ['CLONE']
base = os.environ['SHARD_BASE']
shards = int(os.environ['SHARDS'])
main = os.path.join(clone, 'composeApp/build/test-results/desktopTest')
os.makedirs(main, exist_ok=True)
total = failed = 0
failed_classes = []
failed_tests = []
problems = []

for i in range(shards):
    expected = [line.strip() for line in open(f'{base}/{i}.classes') if line.strip()]
    directory = f'{base}/{i}/composeApp/build/test-results/desktopTest'
    files = sorted(glob.glob(directory + '/TEST-*.xml'))
    seen = set()
    shard_tests = 0
    for path in files:
        cls = os.path.basename(path)[5:-4]
        if cls in seen:
            problems.append(f'shard {i}: duplicate results for {cls}')
        seen.add(cls)
        if cls not in expected:
            problems.append(f'shard {i}: unexpected results for {cls}')
        try:
            root = E.parse(path).getroot()
        except Exception as error:
            problems.append(f'shard {i}: unreadable result {os.path.basename(path)}: {error}')
            continue
        tests = int(root.get('tests') or 0)
        failures = int(root.get('failures') or 0) + int(root.get('errors') or 0)
        shard_tests += tests
        total += tests
        failed += failures
        if tests == 0:
            problems.append(f'shard {i}: zero tests in {cls}')
        if failures:
            failed_classes.append(cls)
            for case in root.iter('testcase'):
                if case.find('failure') is not None or case.find('error') is not None:
                    failed_tests.append(f"{case.get('classname') or cls}.{case.get('name') or '?'}")
        destination = os.path.join(main, os.path.basename(path))
        if os.path.exists(destination):
            problems.append(f'duplicate result across shards: {os.path.basename(path)}')
        else:
            shutil.copyfile(path, destination)
    if not files:
        problems.append(f'shard {i}: no test results')
    else:
        missing = [name for name in expected if name not in seen]
        if missing:
            more = ' ...' if len(missing) > 5 else ''
            problems.append(f'shard {i}: missing {len(missing)} class result(s): ' + ', '.join(missing[:5]) + more)
        if shard_tests == 0:
            problems.append(f'shard {i}: reported zero tests')

print(f"tests={total} failed={failed} {sorted(set(failed_classes))}")
if failed_tests:
    print("failed tests: " + ", ".join(sorted(set(failed_tests))))
for problem in problems:
    print("ERROR: " + problem)
sys.exit(1 if problems or failed_classes or failed else 0)
PY

    return "$problem"
}
