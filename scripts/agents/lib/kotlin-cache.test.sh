#!/usr/bin/env bash
# Checks the gates' Kotlin cache recovery (lib/kotlin-cache.sh): a build that
# fails on the incremental cache is retried once with the clone's build/kotlin
# deleted and the retry's result is the gate's result, a real compile error is
# reported once with its caches kept, other build output survives the clear, a
# lost Gradle lock or a crash of Android lint itself is retried once with the
# caches kept, every gradle run a gate makes goes through gate_gradle, and an
# agent run's lock timeout is retried once through agent_gradle while a source
# error is not and a nested wrapper does not retry twice.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

clone=$tmp/app
cache=$clone/composeApp/build/kotlin/compileTestKotlinDesktop
plant() {   # the caches a corrupted run leaves behind, beside output it must not touch
    mkdir -p "$cache/caches-jvm" "$clone/androidApp/build/kotlin/compileAndroidMain" \
        "$clone/composeApp/build/classes/kotlin/desktopTest" "$clone/native/core/build"
    echo stale > "$cache/caches-jvm/lookups"
    echo stale > "$clone/androidApp/build/kotlin/compileAndroidMain/last-build-info"
    echo kept > "$clone/composeApp/build/classes/kotlin/desktopTest/Kept.class"
}
plant

# A stand-in for ./gradlew. cache is the failure this is about: the compiler
# reports the cache fault and no source error for as long as build/kotlin is
# there, and the build is green once it is gone. cache-stuck keeps failing, and
# compiler-error is the same fault as the compiler prints it inside Gradle's
# failure block.
cat > "$tmp/gradlew" <<'GRADLE'
#!/usr/bin/env bash
attempts=$(( $(cat "$FAKE_ATTEMPTS" 2>/dev/null || echo 0) + 1 ))
echo "$attempts" > "$FAKE_ATTEMPTS"
echo "attempt $attempts: gradlew $*"
fault() {
    echo "e: Incremental compilation failed: The following FqNames can't be derived from DirtyData.dirtyLookupSymbols: org.viptv.app.player.mpv.MpvNative."
    echo "* What went wrong:"
    echo "  > Kotlin compiler error"
    echo "BUILD FAILED"
}
cached() { [ -d "$FAKE_CLONE/composeApp/build/kotlin" ]; }
case $FAKE_MODE in
    cache) cached && { fault; exit 1; }; echo "BUILD SUCCESSFUL"; exit 0 ;;
    cache-stuck) fault; exit 1 ;;
    compiler-error)
        cached || { echo "BUILD SUCCESSFUL"; exit 0; }
        echo "* What went wrong:"
        echo "  > Kotlin compiler error"
        echo "BUILD FAILED"
        exit 1 ;;
    source)
        echo "e: file:///src/commonMain/kotlin/Broken.kt:3:1 unresolved reference: nope"
        echo "* What went wrong:"
        echo "  > Kotlin compiler error"
        echo "BUILD FAILED"
        exit 1 ;;
    broken) echo "BUILD FAILED"; exit 1 ;;
    lint-unrelated)
        echo "Execution failed for task ':androidApp:lintVitalAnalyzeQa'."
        echo "> Could not resolve all files for configuration ':androidApp:qaRuntimeClasspath'."
        echo "BUILD FAILED"
        exit 1 ;;
    lock|lock-stuck|lock-source|lock-tests)
        [ "$FAKE_MODE$attempts" != lock2 ] || { echo "BUILD SUCCESSFUL"; exit 0; }
        [ "$FAKE_MODE" != lock-source ] || echo "e: file:///src/commonMain/kotlin/Broken.kt:3:1 unresolved reference: nope"
        [ "$FAKE_MODE" != lock-tests ] || echo "> There were failing tests. See the report"
        echo "> Timeout waiting to lock Build cache (/home/me/.gradle/caches/build-cache-1). It is currently in use by another process."
        echo "BUILD FAILED"
        exit 1 ;;
    stopped|stopped-stuck|stopped-source|stopped-failure|stopped-int|stopped-kill)
        case $FAKE_MODE in
            stopped|stopped-int|stopped-kill) [ "$attempts" != 2 ] || { echo "BUILD SUCCESSFUL"; exit 0; } ;;
        esac
        [ "$FAKE_MODE" != stopped-source ] || echo "e: file:///src/commonMain/kotlin/Broken.kt:3:1 unresolved reference: nope"
        [ "$FAKE_MODE" != stopped-failure ] || echo "FAILURE: Build failed with an exception."
        case $FAKE_MODE in
            stopped-int) kill -INT $$ ;;
            stopped-kill) kill -KILL $$ ;;
            *) kill -TERM $$ ;;
        esac
        exit 143 ;;
    gate-stop)
        echo "gate stopping"
        kill -TERM "$PPID"
        sleep 1
        exit 143 ;;
    lint|lint-stuck|lint-source|lint-tests|lint-finding|lint-finding-crash)
        [ "$FAKE_MODE$attempts" != lint2 ] || { echo "BUILD SUCCESSFUL"; exit 0; }
        [ "$FAKE_MODE" != lint-source ] || echo "e: file:///src/commonMain/kotlin/Broken.kt:3:1 unresolved reference: nope"
        [ "$FAKE_MODE" != lint-tests ] || echo "> There were failing tests. See the report"
        echo "* What went wrong:"
        case $FAKE_MODE in lint-finding*)
            echo "Execution failed for task ':androidApp:lintVitalQa'."
            echo "> Lint found ${FAKE_FINDING:?}" ;;
        esac
        [ "$FAKE_MODE" = lint-finding ] || {
            echo "Execution failed for task ':androidApp:lintVitalAnalyzeQa'."
            echo "> A failure occurred while executing com.android.build.gradle.internal.lint.AndroidLintWorkAction"
            echo "   > Unexpected failure during lint analysis (this is a bug in lint or one of the libraries it depends on)"
        }
        echo "BUILD FAILED"
        exit 1 ;;
    *) echo "BUILD SUCCESSFUL"; exit 0 ;;
esac
GRADLE
chmod +x "$tmp/gradlew"

# run_gate <mode>: runs the lib's gate_gradle the way a gate does, in the fake
# clone with the fake gradle; leaves its exit code in $code.
run_gate() {
    rm -f "$tmp/attempts" "$tmp/desktopTest"*.log
    FAKE_MODE=$1 FAKE_ATTEMPTS=$tmp/attempts FAKE_CLONE=$clone \
        bash -c '. "$1/kotlin-cache.sh"; shift; gate_gradle "$@"' \
        _ "$here" "$clone" "$tmp/desktopTest.log" "$tmp/gradlew" --max-workers=1 \
        > "$tmp/gate.out" 2>&1
    code=$?
}
attempts() { cat "$tmp/attempts" 2>/dev/null || echo 0; }

echo "a cache fault is retried with the Kotlin caches deleted:"
run_gate cache
[ "$code" = 0 ] || fail "a cache fault still failed the gate: exit $code $(cat "$tmp/gate.out")"
[ "$(attempts)" = 2 ] || fail "the cache fault ran the build $(attempts) time(s), expected 2"
grep -q 'cache fault' "$tmp/gate.out" || fail "the gate did not say it retried: $(cat "$tmp/gate.out")"
grep -q 'build/kotlin' "$tmp/gate.out" || fail "the gate did not say what it deleted"
grep -q 'Incremental compilation failed' "$tmp/desktopTest-cache-fault.log" ||
    fail "the fault's log was not kept"
grep -q 'BUILD SUCCESSFUL' "$tmp/desktopTest.log" || fail "the retry's log is not the gate's log"
grep -q 'Incremental compilation failed' "$tmp/desktopTest.log" &&
    fail "the gate's log still carries the cache fault"
[ -d "$clone/composeApp/build/kotlin" ] && fail "composeApp's build/kotlin survived the retry"
[ -d "$clone/androidApp/build/kotlin" ] && fail "androidApp's build/kotlin survived the retry"
[ -f "$clone/composeApp/build/classes/kotlin/desktopTest/Kept.class" ] ||
    fail "the retry deleted build/classes as well as build/kotlin"
[ -d "$clone/native/core/build" ] || fail "the retry deleted a native/ build directory"
echo "  attempts $(attempts), retried and green"

echo "a compiler error without a source error is the same fault:"
plant
run_gate compiler-error
[ "$code" = 0 ] || fail "a compiler error without a source error failed the gate: exit $code"
[ "$(attempts)" = 2 ] || fail "it ran the build $(attempts) time(s), expected 2"
echo "  attempts $(attempts), retried and green"

echo "a real compile error is reported once and keeps its caches:"
plant
run_gate source
[ "$code" = 1 ] || fail "a source error exited $code, expected 1"
[ "$(attempts)" = 1 ] || fail "a source error ran the build $(attempts) time(s), expected 1"
grep -q 'unresolved reference' "$tmp/desktopTest.log" || fail "the source error is not in the gate's log"
[ -d "$clone/composeApp/build/kotlin" ] || fail "a source error deleted the Kotlin caches"
[ -e "$tmp/desktopTest-cache-fault.log" ] && fail "a source error kept a fault log"
echo "  attempts $(attempts), RED with its caches"

echo "a failure without a compiler error is not retried:"
plant
run_gate broken
[ "$code" = 1 ] || fail "an unrelated failure exited $code, expected 1"
[ "$(attempts)" = 1 ] || fail "an unrelated failure ran the build $(attempts) time(s), expected 1"
echo "  attempts $(attempts)"

echo "a clean build runs once:"
run_gate ok
[ "$code" = 0 ] || fail "a clean build exited $code"
[ "$(attempts)" = 1 ] || fail "a clean build ran $(attempts) time(s), expected 1"
echo "  attempts $(attempts)"

echo "a fault that survives the cache clear is not retried forever:"
run_gate cache-stuck
[ "$code" = 1 ] || fail "an unfixable cache fault exited $code, expected 1"
[ "$(attempts)" = 2 ] || fail "an unfixable cache fault ran the build $(attempts) time(s), expected 2"
echo "  attempts $(attempts), RED"

echo "a lock another build held is retried once with the caches kept:"
plant
run_gate lock
[ "$code" = 0 ] || fail "a lock timeout still failed the gate: exit $code $(cat "$tmp/gate.out")"
[ "$(attempts)" = 2 ] || fail "a lock timeout ran the build $(attempts) time(s), expected 2"
grep -q 'held a Gradle lock' "$tmp/gate.out" || fail "the gate did not say it retried: $(cat "$tmp/gate.out")"
grep -q 'Timeout waiting to lock' "$tmp/desktopTest-lock-timeout.log" || fail "the lock timeout's log was not kept"
grep -q 'BUILD SUCCESSFUL' "$tmp/desktopTest.log" || fail "the retry's log is not the gate's log"
[ -d "$clone/composeApp/build/kotlin" ] || fail "a lock timeout deleted the Kotlin caches"
run_gate lock-stuck
[ "$code" = 1 ] || fail "a lock that stays held exited $code, expected 1"
[ "$(attempts)" = 2 ] || fail "a lock that stays held ran the build $(attempts) time(s), expected 2"
for mode in lock-source lock-tests; do
    run_gate $mode
    [ "$code" = 1 ] || fail "$mode exited $code, expected 1"
    [ "$(attempts)" = 1 ] || fail "$mode ran the build $(attempts) time(s), expected 1"
done
echo "  retried once; a source error or a failing test beside it is not retried"

echo "a client killed from outside is retried once when the log holds no failure:"
for mode in stopped stopped-int stopped-kill; do
    run_gate $mode
    [ "$code" = 0 ] || fail "$mode still failed the gate: exit $code $(cat "$tmp/gate.out")"
    [ "$(attempts)" = 2 ] || fail "$mode ran the build $(attempts) time(s), expected 2"
    grep -q 'the build was stopped from outside; trying once more' "$tmp/gate.out" ||
        fail "$mode did not say it was stopped from outside: $(cat "$tmp/gate.out")"
    grep -q 'attempt 1' "$tmp/desktopTest-stopped-from-outside.log" ||
        fail "$mode did not keep the stopped attempt's log"
    grep -q 'BUILD SUCCESSFUL' "$tmp/desktopTest.log" || fail "$mode's retry is not the gate's log"
done
run_gate stopped-stuck
[ "$code" = 143 ] || fail "a second stop exited $code, expected 143"
[ "$(attempts)" = 2 ] || fail "a second stop ran the build $(attempts) time(s), expected 2"
for mode in stopped-source stopped-failure; do
    run_gate $mode
    [ "$code" = 143 ] || fail "$mode exited $code, expected 143"
    [ "$(attempts)" = 1 ] || fail "$mode ran the build $(attempts) time(s), expected 1"
    [ ! -e "$tmp/desktopTest-stopped-from-outside.log" ] || fail "$mode kept a stop log"
done
echo "  retried once on 143/130/137; failure text or a second stop is the result"

echo "a gate that is stopped itself does not start the build again:"
rm -f "$tmp/attempts" "$tmp/gate.out" "$tmp/desktopTest"*.log
( FAKE_MODE=gate-stop FAKE_ATTEMPTS=$tmp/attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; gate_gradle "$@"' _ "$here" \
    "$clone" "$tmp/desktopTest.log" "$tmp/gradlew" --max-workers=1 > "$tmp/gate.out" 2>&1 ) 2>/dev/null
code=$?
[ "$code" = 143 ] || fail "a stopped gate exited $code, expected 143"
[ "$(attempts)" = 1 ] || fail "a stopped gate ran the build $(attempts) time(s), expected 1"
grep -q 'stopped from outside' "$tmp/gate.out" && fail "a stopped gate said it retried: $(cat "$tmp/gate.out")"
[ ! -e "$tmp/desktopTest-stopped-from-outside.log" ] || fail "a stopped gate kept a stop log"
echo "  one attempt, then the gate's signal"

echo "gate_gradle gives the shell its signal handling back after a build:"
term_after() {  # term_after <mode> <signal>: gate_gradle, then signal the shell
    rm -f "$tmp/attempts" "$tmp/trap.out" "$tmp/desktopTest"*.log
    ( FAKE_MODE=$1 FAKE_ATTEMPTS=$tmp/attempts \
        bash -c '. "$1/kotlin-cache.sh"; shift; gate_gradle "$@"; kill -s '"$2"' $$; echo still-alive' _ "$here" \
        "$clone" "$tmp/desktopTest.log" "$tmp/gradlew" --max-workers=1 > "$tmp/trap.out" 2>&1 ) 2>/dev/null
    code=$?
}
for sig in TERM INT HUP; do
    case $sig in TERM) want=143 ;; INT) want=130 ;; HUP) want=129 ;; esac
    for mode in ok source lock; do
        term_after "$mode" "$sig"
        [ "$code" = "$want" ] || fail "after a $mode build, $sig exited $code, expected $want"
        grep -q 'still-alive' "$tmp/trap.out" && fail "after a $mode build, the shell survived $sig"
    done
done
rm -f "$tmp/attempts" "$tmp/trap.out" "$tmp/desktopTest"*.log
( FAKE_MODE=ok FAKE_ATTEMPTS=$tmp/attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; trap "echo own-term; exit 7" TERM; gate_gradle "$@"; kill -TERM $$; echo still-alive' _ "$here" \
    "$clone" "$tmp/desktopTest.log" "$tmp/gradlew" --max-workers=1 > "$tmp/trap.out" 2>&1 ) 2>/dev/null
code=$?
[ "$code" = 7 ] || fail "a gate's own TERM handler did not run: exit $code"
grep -q 'own-term' "$tmp/trap.out" || fail "the gate's own TERM handler did not print"
grep -q 'still-alive' "$tmp/trap.out" && fail "the shell survived after the gate's own handler"
echo "  TERM/INT/HUP reach the gate again; its own handler runs"

( bash -c '. "$1/kotlin-cache.sh"; gate_gradle /x "$1/green.log" true; kill -TERM $$; echo still-alive' _ "$tmp" ) > "$tmp/green.out" 2>/dev/null
code=$?
[ "$code" = 143 ] || fail "a green true build left TERM trapped: exit $code"
grep -q 'still-alive' "$tmp/green.out" && fail "a green true build left the shell alive"

echo "a crash of Android lint itself is retried once with the caches kept:"
plant
run_gate lint
[ "$code" = 0 ] || fail "a lint crash still failed the gate: exit $code $(cat "$tmp/gate.out")"
[ "$(attempts)" = 2 ] || fail "a lint crash ran the build $(attempts) time(s), expected 2"
grep -q 'lint itself crashed.*retried' "$tmp/gate.out" || fail "the gate did not say it retried and why: $(cat "$tmp/gate.out")"
grep -q 'this is a bug in lint' "$tmp/desktopTest-lint-crash.log" || fail "the lint crash's log was not kept"
grep -q 'BUILD SUCCESSFUL' "$tmp/desktopTest.log" || fail "the retry's log is not the gate's log"
[ -d "$clone/composeApp/build/kotlin" ] || fail "a lint crash deleted the Kotlin caches"
run_gate lint-stuck
[ "$code" = 1 ] || fail "a second lint crash exited $code, expected 1"
[ "$(attempts)" = 2 ] || fail "a repeated lint crash ran the build $(attempts) time(s), expected 2"
grep -q 'this is a bug in lint' "$tmp/desktopTest.log" || fail "the second crash is not in the gate's log"
echo "  retried once; a second crash is RED"

echo "a lint finding or any other real failure is not retried, beside a lint crash or not:"
red_at_once() {
    run_gate "$1"
    [ "$code" = 1 ] || fail "$* exited $code, expected 1"
    [ "$(attempts)" = 1 ] || fail "$* ran the build $(attempts) time(s), expected 1"
    [ ! -s "$tmp/gate.out" ] || fail "$* said it retried: $(cat "$tmp/gate.out")"
}
for finding in "fatal errors while assembling a release target." "errors in the project; aborting build."; do
    export FAKE_FINDING=$finding
    red_at_once lint-finding "$finding"
    red_at_once lint-finding-crash "$finding"
done
red_at_once lint-source
red_at_once lint-tests
red_at_once lint-unrelated
echo "  RED after one attempt"

echo "an agent run retries a Gradle lock timeout once, streaming both attempts:"
cat > "$tmp/agent-gradlew" <<'GRADLE'
#!/usr/bin/env bash
attempts=$(( $(cat "$FAKE_ATTEMPTS" 2>/dev/null || echo 0) + 1 ))
echo "$attempts" > "$FAKE_ATTEMPTS"
echo "attempt $attempts: $*"
echo "stderr attempt $attempts" >&2
case $FAKE_MODE in
    lock)
        [ "$attempts" != 1 ] || {
            echo "> Timeout waiting to lock Build cache (/home/me/.gradle/caches/build-cache-1). It is currently in use by another process."
            echo "BUILD FAILED"
            exit 1
        }
        echo "BUILD SUCCESSFUL"; exit 0 ;;
    lock-stuck)
        echo "> Timeout waiting to lock Build cache (/home/me/.gradle/caches/build-cache-1). It is currently in use by another process."
        echo "BUILD FAILED"; exit 1 ;;
    source)
        echo "e: file:///src/commonMain/kotlin/Broken.kt:3:1 unresolved reference: nope"
        echo "BUILD FAILED"; exit 1 ;;
    *) echo "BUILD SUCCESSFUL"; exit 0 ;;
esac
GRADLE
chmod +x "$tmp/agent-gradlew"

# run_agent <mode>: runs the lib's agent_gradle the way heavy.sh does, with the
# fake gradle; leaves its exit code in $code and its attempts in agent-attempts.
run_agent() {
    rm -f "$tmp/agent-attempts" "$tmp/agent.log" "$tmp/agent-lock-timeout.log"
    FAKE_MODE=$1 FAKE_ATTEMPTS=$tmp/agent-attempts \
        bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" \
        "$tmp/agent.log" "$tmp/agent-gradlew" > "$tmp/agent.out" 2>&1
    code=$?
}
agent_attempts() { cat "$tmp/agent-attempts" 2>/dev/null || echo 0; }

run_agent lock
[ "$code" = 0 ] || fail "a lock timeout still failed the agent run: exit $code $(cat "$tmp/agent.out")"
[ "$(agent_attempts)" = 2 ] || fail "a lock timeout ran the build $(agent_attempts) time(s), expected 2"
grep -q 'attempt 1' "$tmp/agent.out" || fail "the first attempt's output was not streamed: $(cat "$tmp/agent.out")"
grep -q 'attempt 2' "$tmp/agent.out" || fail "the retry's output was not streamed"
grep -q 'retried once' "$tmp/agent.out" || fail "the run did not say it retried: $(cat "$tmp/agent.out")"
grep -q 'Timeout waiting to lock' "$tmp/agent-lock-timeout.log" || fail "the timed-out attempt's log was not kept"
grep -q 'BUILD SUCCESSFUL' "$tmp/agent.log" || fail "the retry's log is not the agent's log"
grep -q 'Timeout waiting to lock' "$tmp/agent.log" && fail "the agent's log still carries the timeout"
echo "  attempts $(agent_attempts), retried and green"

run_agent lock-stuck
[ "$code" = 1 ] || fail "a lock that stays held exited $code, expected 1"
[ "$(agent_attempts)" = 2 ] || fail "a lock that stays held ran the build $(agent_attempts) time(s), expected 2"
grep -q 'Timeout waiting to lock' "$tmp/agent.log" || fail "the second timeout is not in the agent's log"
echo "  attempts $(agent_attempts), RED"

run_agent source
[ "$code" = 1 ] || fail "a source error exited $code, expected 1"
[ "$(agent_attempts)" = 1 ] || fail "a source error ran the build $(agent_attempts) time(s), expected 1"
grep -q 'retried once' "$tmp/agent.out" && fail "a source error was retried: $(cat "$tmp/agent.out")"
echo "  attempts $(agent_attempts), RED"

echo "a nested agent wrapper does not retry the same run twice:"
rm -f "$tmp/agent-attempts" "$tmp/nested.log"
FAKE_MODE=lock FAKE_ATTEMPTS=$tmp/agent-attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" "$tmp/agent.log" \
    bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" "$tmp/nested.log" "$tmp/agent-gradlew" \
    > "$tmp/agent.out" 2>&1
code=$?
[ "$code" = 0 ] || fail "the nested wrapper exited $code: $(cat "$tmp/agent.out")"
[ "$(agent_attempts)" = 2 ] || fail "the nested wrapper ran the build $(agent_attempts) time(s), expected 2"
echo "  attempts $(agent_attempts), one retry"

echo "a run already inside the wrapper is not wrapped again:"
rm -f "$tmp/agent-attempts" "$tmp/agent.log"
VIPTV_GRADLE_LOCK_RETRY=1 FAKE_MODE=lock FAKE_ATTEMPTS=$tmp/agent-attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" \
    "$tmp/agent.log" "$tmp/agent-gradlew" > "$tmp/agent.out" 2>&1
code=$?
[ "$code" = 1 ] || fail "a wrapped run exited $code, expected 1"
[ "$(agent_attempts)" = 1 ] || fail "a wrapped run ran the build $(agent_attempts) time(s), expected 1"
[ ! -e "$tmp/agent.log" ] || fail "a wrapped run wrote the outer log"
echo "  attempts $(agent_attempts), the outer wrapper retries"

echo "the agent wrapper keeps stdout and stderr apart and logs both:"
rm -f "$tmp/agent-attempts" "$tmp/agent.log" "$tmp/agent.out" "$tmp/agent.err"
FAKE_MODE=ok FAKE_ATTEMPTS=$tmp/agent-attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" \
    "$tmp/agent.log" "$tmp/agent-gradlew" > "$tmp/agent.out" 2> "$tmp/agent.err"
code=$?
[ "$code" = 0 ] || fail "a clean run exited $code"
grep -q '^attempt 1' "$tmp/agent.out" || fail "stdout did not reach stdout: $(cat "$tmp/agent.out")"
grep -q '^stderr attempt 1' "$tmp/agent.err" || fail "stderr did not reach stderr: $(cat "$tmp/agent.err")"
grep -q 'stderr' "$tmp/agent.out" && fail "stderr was mixed into stdout"
grep -q '^attempt 1' "$tmp/agent.err" && fail "stdout was mixed into stderr"
grep -q '^attempt 1' "$tmp/agent.log" || fail "stdout is missing from the log"
grep -q '^stderr attempt 1' "$tmp/agent.log" || fail "stderr is missing from the log"
echo "  separated on the way out, together in the log"

echo "a gate's retry is not doubled by a nested agent wrapper:"
rm -f "$tmp/agent-attempts" "$tmp/nested.log" "$tmp/gate.log"
FAKE_MODE=lock FAKE_ATTEMPTS=$tmp/agent-attempts \
    bash -c '. "$1/kotlin-cache.sh"; shift; gate_gradle "$@"' _ "$here" "$clone" "$tmp/gate.log" \
    bash -c '. "$1/kotlin-cache.sh"; shift; agent_gradle "$@"' _ "$here" "$tmp/nested.log" "$tmp/agent-gradlew" \
    > "$tmp/gate.out" 2>&1
code=$?
[ "$code" = 0 ] || fail "the nested gate run exited $code: $(cat "$tmp/gate.out")"
[ "$(agent_attempts)" = 2 ] || fail "the nested gate run ran the build $(agent_attempts) time(s), expected 2"
echo "  attempts $(agent_attempts), the gate retries once"

logical_lines() {
    awk '
        /^[[:space:]]*#/ { next }
        {
            if (sub(/\\[[:space:]]*$/, "")) { buf = buf $0 " "; next }
            print buf $0
            buf = ""
        }
    ' "$1"
}
is_gradle_run() {
    grep -qE '(^|[[:space:](])\./gradlew([[:space:]]|$)|(^|[[:space:]/=])kmp\.sh[[:space:]]+build([[:space:]]|$)|"?\$\{?kmp\}?"?[[:space:]]+build([[:space:]]|$)' <<< "$1"
}
audit_gates() {
    local dir=$1 gate name line runs through bad=0
    local gate_call='(^|[[:space:](;&])gate_gradle[[:space:]]+[^[:space:]>]'
    for gate in "$dir"/*-batch-gate.sh "$dir"/lib/*.sh; do
        [ -f "$gate" ] || continue
        case $gate in *.test.sh) continue ;; esac
        name=$(basename "$gate")
        runs=0 through=0
        while IFS= read -r line; do
            if [[ $line =~ $gate_call ]]; then
                through=$((through + 1))
                runs=$((runs + 1))
            elif is_gradle_run "$line"; then
                runs=$((runs + 1))
            fi
        done < <(logical_lines "$gate")
        [ "$runs" -gt 0 ] || continue
        if [ "$(dirname "$gate")" = "$dir" ] && ! grep -q 'lib/kotlin-cache.sh' "$gate"; then
            echo "FAIL: $name does not source lib/kotlin-cache.sh"
            bad=1
        fi
        if [ "$through" = "$runs" ]; then
            echo "  $name: $runs gradle run(s), all through gate_gradle"
        else
            echo "FAIL: $name runs gradle $runs time(s) but gate_gradle $through time(s)"
            bad=1
        fi
    done
    return $bad
}

echo "every gradle run in a gate goes through gate_gradle:"
audit_gates "$here/.." > "$tmp/gates.txt"
while IFS= read -r line; do
    case $line in
        FAIL:*) fail "${line#FAIL: }" ;;
        *) echo "$line" ;;
    esac
done < "$tmp/gates.txt"

echo "a gate with an unguarded gradle run is caught:"
fake=$tmp/fake-gates
mkdir -p "$fake"
cat > "$fake/fake-batch-gate.sh" <<'GATE'
#!/usr/bin/env bash
. "$here/lib/kotlin-cache.sh"
./gradlew --max-workers=1 :composeApp:desktopTest
bash tools/kmp.sh build apk
kmp=$run/kmp/kmp.sh
bash "$kmp" build web
GATE
chmod +x "$fake/fake-batch-gate.sh"
if audit_gates "$fake" > "$tmp/fake.txt"; then
    fail "a gate with unguarded gradle runs passed the audit"
fi
grep -q 'runs gradle 3 time(s) but gate_gradle 0 time(s)' "$tmp/fake.txt" ||
    fail "the fake gate's unguarded runs were not reported: $(cat "$tmp/fake.txt")"
[ "$(grep -c '^FAIL: ' "$tmp/fake.txt")" = 1 ] ||
    fail "the fake gate reported $(grep -c '^FAIL: ' "$tmp/fake.txt") failures, expected 1"
echo "  fake-batch-gate.sh: 3 unguarded runs caught"

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "PASS"