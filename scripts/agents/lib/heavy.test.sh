#!/usr/bin/env bash
# Checks heavy.sh: a command sees the slot it holds, a nested heavy.sh reuses
# that slot instead of taking another, a busy slot sends the command to the
# next one, every start is logged with its wait, release steps go first and the
# rest first come first served, a killed waiter blocks nobody, the slot limit
# holds next to callers that don't queue, --status reports free, taken and
# waiting callers without taking a slot or writing to the log, a plain flock
# holder is unknown, --help prints usage and bad options are refused, the shared
# cargo target touches a worktree's sources only when it switches to that
# worktree, a configured fast disk gives the command TMPDIR and JVMs
# java.io.tmpdir there, a Gradle lock timeout is retried once through the shared
# helper while a source error is not, stdout and stderr stay apart, a signal to
# heavy.sh reaches the command and frees the slot, and a background process does
# not hold heavy.sh. A playback-gateway clone in the org root reaches the
# command as VIPTV_PLAYBACK_GATEWAY.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
heavy=$here/../heavy.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export VIPTV_HEAVY_LOCK_DIR=$tmp VIPTV_HEAVY_LOG=$tmp/heavy.log VIPTV_HEAVY_SLOTS=2
export VIPTV_HEAVY_POLL=0.1
unset VIPTV_HEAVY_SLOT VIPTV_HEAVY_PRIORITY
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
free() { flock -n "$1" true; }

slot=$("$heavy" bash -c 'echo "$VIPTV_HEAVY_SLOT"')
[ "$slot" = "$tmp/viptv-heavy-build.lock" ] || fail "the command saw slot '$slot'"

nested=$("$heavy" "$heavy" bash -c 'flock -n "$0" true && echo free || echo held' "$tmp/viptv-heavy-build-2.lock")
[ "$nested" = free ] || fail "a nested heavy.sh took the second slot"

flock "$tmp/viptv-heavy-build.lock" sleep 2 &
holder=$!
sleep 0.3
second=$("$heavy" bash -c 'echo "$VIPTV_HEAVY_SLOT"')
[ "$second" = "$tmp/viptv-heavy-build-2.lock" ] || fail "with slot 1 busy the command got '$second'"
wait "$holder"
free "$tmp/viptv-heavy-build.lock" || fail "slot 1 stayed held"

lines=$(grep -c ' waited=[0-9]*s ' "$tmp/heavy.log")
[ "$lines" = 3 ] || fail "expected 3 logged starts, got $lines: $(cat "$tmp/heavy.log")"
grep -q 'slot=2 waited=[0-9]*s ' "$tmp/heavy.log" || fail "the busy-slot start was not logged as slot 2: $(cat "$tmp/heavy.log")"

line=$tmp/viptv-heavy-queue
until_true() { local n; for n in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
waiting() { [ "$(find "$line" -type f 2>/dev/null | wc -l)" = "$1" ]; }
ran() { [ "$(paste -sd' ' "$tmp/ran" 2>/dev/null)" = "$1" ]; }
# all_ran <names>: these ran in this order, and nobody is left waiting.
all_ran() {
    until_true ran "$1" || { fail "$scene: ran $(paste -sd' ' "$tmp/ran" 2>/dev/null)"; kill $(jobs -p); }
    wait 2>/dev/null
}
# scene <name> <slots>: an empty ledger, line and log.
scene() { scene=$1; export VIPTV_HEAVY_SLOTS=$2; rm -rf "$tmp/ran" "$tmp/go" "$line"; : > "$VIPTV_HEAVY_LOG"; echo "$1"; }
# joins <n> <name>: starts a caller that notes its name, and waits until n are in line.
joins() {
    "$heavy" bash -c 'echo "$1" >> "$0"' "$tmp/ran" "$2" &
    until_true waiting "$1" || fail "$scene: $2 did not get in line as number $1"
}
holds() { "$heavy" bash -c 'until [ -e "$0/go" ]; do sleep 0.05; done; "$1" bash -c "echo nested >> $0/ran"' "$tmp" "$heavy" & }

scene "status reports free, taken and waiting callers without touching the queue or log" 1
out=$(timeout 3 "$heavy" --status)
rc=$?
[ "$rc" = 0 ] || fail "$scene: --status exited $rc"
grep -q '^slot 1: free$' <<< "$out" || fail "$scene: free slot not shown: $out"
grep -q '^waiting: none$' <<< "$out" || fail "$scene: empty waiting line not shown: $out"
[ ! -s "$VIPTV_HEAVY_LOG" ] || fail "$scene: --status wrote to the log"
[ ! -e "$line" ] || fail "$scene: --status joined the line"
holds
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
sleep 1.2
out=$(timeout 3 "$heavy" --status)
rc=$?
[ "$rc" = 0 ] || fail "$scene: --status with a holder exited $rc"
grep -Eq '^slot 1: taken [1-9][0-9]*s by .*: bash -c ' <<< "$out" || fail "$scene: holder not shown with its age and command: $out"
grep -q "by $PWD: bash -c " <<< "$out" || fail "$scene: holder checkout not shown: $out"
joins 1 a
joins 2 b
VIPTV_HEAVY_PRIORITY=1 joins 3 release-1
before_log=$(cat "$VIPTV_HEAVY_LOG")
out=$(timeout 3 "$heavy" --status)
rc=$?
[ "$rc" = 0 ] || fail "$scene: --status with waiters exited $rc"
grep -Eq '^slot 1: taken [1-9][0-9]*s by .*: bash -c ' <<< "$out" || fail "$scene: holder missing with waiters: $out"
waiters=$(grep '^  [0-9]' <<< "$out")
[ "$(wc -l <<< "$waiters")" = 3 ] || fail "$scene: expected 3 waiters, got: $out"
first=$(sed -n 1p <<< "$waiters")
second=$(sed -n 2p <<< "$waiters")
third=$(sed -n 3p <<< "$waiters")
[[ $first == *priority* && $first == *release-1 ]] || fail "$scene: priority caller not first: $out"
[[ $second != *priority* && $second == *ran\ a ]] || fail "$scene: second caller wrong: $out"
[[ $third == *ran\ b ]] || fail "$scene: third caller wrong: $out"
[[ $first =~ [0-9]+s ]] || fail "$scene: waiting time not shown: $out"
[ "$(cat "$VIPTV_HEAVY_LOG")" = "$before_log" ] || fail "$scene: --status wrote to the log"
waiting 3 || fail "$scene: --status changed the line: $(ls "$line")"
nested_status=$(VIPTV_HEAVY_SLOT=$tmp/viptv-heavy-build.lock timeout 3 "$heavy" --status)
rc=$?
[ "$rc" = 0 ] || fail "$scene: nested --status exited $rc"
grep -Eq '^slot 1: taken [1-9][0-9]*s by .*: bash -c ' <<< "$nested_status" || fail "$scene: nested --status did not report the holder: $nested_status"
[ "$(grep -c '^  [0-9]' <<< "$nested_status")" = 3 ] || fail "$scene: nested --status did not report the waiters: $nested_status"
touch "$tmp/go"
all_ran "nested release-1 a b"
waiting 0 || fail "$scene: left in line after release: $(ls "$line")"
out=$(timeout 3 "$heavy" --status)
grep -q '^slot 1: free$' <<< "$out" || fail "$scene: slot 1 not free after release: $out"
grep -q '^waiting: none$' <<< "$out" || fail "$scene: waiting line not empty after release: $out"
flock "$tmp/viptv-heavy-build.lock" sleep 2 &
holder=$!
until ! free "$tmp/viptv-heavy-build.lock"; do sleep 0.05; done
out=$(timeout 3 "$heavy" --status)
grep -q '^slot 1: taken by unknown caller$' <<< "$out" || fail "$scene: plain flock caller not shown as unknown: $out"
wait "$holder"
out=$(timeout 3 "$heavy" --status)
grep -q '^slot 1: free$' <<< "$out" || fail "$scene: slot 1 not free after plain flock: $out"

scene "help and bad options answer at once without the line or log" 1
out=$(timeout 3 "$heavy" --help 2>"$tmp/err")
rc=$?
[ "$rc" = 0 ] || fail "$scene: --help exited $rc"
grep -q '^usage:' <<< "$out" || fail "$scene: --help did not print usage: $out"
[ ! -s "$tmp/err" ] || fail "$scene: --help wrote to stderr: $(cat "$tmp/err")"
holds
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
before_log=$(cat "$VIPTV_HEAVY_LOG")
for opt in --bogus -x; do
    out=$(timeout 3 "$heavy" "$opt" 2>"$tmp/err")
    rc=$?
    [ "$rc" = 2 ] || fail "$scene: $opt exited $rc"
    [ -z "$out" ] || fail "$scene: $opt wrote to stdout: $out"
    grep -q '^usage:' "$tmp/err" || fail "$scene: $opt did not print usage: $(cat "$tmp/err")"
done
out=$(VIPTV_HEAVY_SLOT=$tmp/viptv-heavy-build.lock timeout 3 "$heavy" --bogus 2>"$tmp/err")
rc=$?
[ "$rc" = 2 ] || fail "$scene: nested bad option exited $rc"
[ "$(cat "$VIPTV_HEAVY_LOG")" = "$before_log" ] || fail "$scene: a bad option wrote to the log"
waiting 0 || fail "$scene: a bad option joined the line: $(ls "$line")"
touch "$tmp/go"
all_ran "nested"
waiting 0 || fail "$scene: left in line: $(ls "$line")"

scene "release steps go first, then first come first served; a nested call doesn't queue" 1
holds
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
joins 1 a
joins 2 b
VIPTV_HEAVY_PRIORITY=1 joins 3 release-1
VIPTV_HEAVY_PRIORITY=1 joins 4 release-2
joins 5 c
touch "$tmp/go"
all_ran "nested release-1 release-2 a b c"
[ "$(grep -c ' waited=[0-9]*s priority /.* release-[12]$' "$VIPTV_HEAVY_LOG")" = 2 ] && [ "$(grep -c priority "$VIPTV_HEAVY_LOG")" = 2 ] ||
    fail "$scene: the log does not name exactly the two release steps: $(cat "$VIPTV_HEAVY_LOG")"
waiting 0 || fail "$scene: left in line: $(ls "$line")"

scene "a killed waiter blocks nobody" 1
holds
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
export VIPTV_HEAVY_POLL=20
VIPTV_HEAVY_PRIORITY=1 joins 1 killed-release
killed=($!)
joins 2 killed
killed+=($!)
joins 3 terminated
killed+=($!)
export VIPTV_HEAVY_POLL=0.1
joins 4 next
until_true pgrep -P "${killed[2]}" -x sleep > /dev/null || fail "$scene: the waiters don't sleep between looks"
sleepers=$(for pid in "${killed[@]}"; do pgrep -P "$pid"; done)
kill -9 "${killed[0]}" "${killed[1]}"
kill "${killed[2]}"
touch "$tmp/go"
all_ran "nested next"
kill $sleepers 2>/dev/null
waiting 0 || fail "$scene: left in line: $(ls "$line")"

scene "the slot limit holds for many waiters, old ones and plain flock callers" 3
mkdir -p "$tmp/now"
cat > "$tmp/work" <<'SH'
#!/usr/bin/env bash
# Runs until three have been at work together, and notes how many it saw.
touch "$1/now/$$"
for n in $(seq 100); do
    seen=$(ls "$1/now" | wc -l)
    echo "$seen" >> "$1/seen"
    [ "$seen" -lt 3 ] || touch "$1/three"
    [ ! -e "$1/three" ] || break
    sleep 0.05
done
sleep 0.1
rm "$1/now/$$"
echo ran >> "$1/ran"
SH
chmod +x "$tmp/work"
# polls: takes any free slot without getting in line.
polls() {
    while :; do
        for lock in "$tmp"/viptv-heavy-build{,-2,-3}.lock; do
            exec 9>>"$lock"
            flock -n 9 && exec "$@"
            exec 9>&-
        done
        sleep 0.1
    done
}
for n in 1 2 3 4; do
    "$heavy" "$tmp/work" "$tmp" &
    VIPTV_HEAVY_PRIORITY=1 "$heavy" "$tmp/work" "$tmp" &
    polls "$tmp/work" "$tmp" &
    "$heavy" "$tmp/work" "$tmp" &
    flock "$tmp/viptv-heavy-build.lock" "$tmp/work" "$tmp" &
done
all_ran "$(yes ran | head -20 | paste -sd' ')"
[ "$(sort -n "$tmp/seen" | tail -1)" = 3 ] || fail "$scene: $(sort -n "$tmp/seen" | tail -1) ran at once"
waiting 0 || fail "$scene: left in line: $(ls "$line")"

scene "a caller that waits for the shared cargo target holds nobody up" 2
git init -q "$tmp/sharing"
sharing() { (cd "$tmp/sharing" && VIPTV_SHARED_TARGET=$tmp/one CARGO_TARGET_DIR=$tmp/one "$heavy" "$@"); }
sharing bash -c 'until [ -e "$0/go" ]; do sleep 0.05; done' "$tmp" &
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
VIPTV_HEAVY_PRIORITY=1 sharing bash -c 'echo second >> "$0"' "$tmp/ran" &
sleep 0.5
"$heavy" bash -c 'echo other >> "$0"' "$tmp/ran" &
until_true ran other || fail "$scene: ran $(paste -sd' ' "$tmp/ran" 2>/dev/null)"
touch "$tmp/go"
all_ran "other second"

scene "a changed slot count reaches the callers in line" 1
echo 1 > "$tmp/viptv-heavy-slots"
unset VIPTV_HEAVY_SLOTS
holds
until_true grep -q slot=1 "$VIPTV_HEAVY_LOG" || fail "$scene: slot 1 was not taken"
joins 1 a
echo 2 > "$tmp/viptv-heavy-slots"
until_true ran a || fail "$scene: the caller in line did not take the new slot"
touch "$tmp/go"
all_ran "a nested"
export VIPTV_HEAVY_SLOTS=2

shared=$tmp/shared
untouched_epoch=946684800
for w in a b; do
    git init -q "$tmp/$w"; mkdir -p "$tmp/$w/src"; touch "$tmp/$w/src/lib.rs" "$tmp/$w/Cargo.toml"
    git -C "$tmp/$w" add -A
    touch -d "@$untouched_epoch" "$tmp/$w/src/lib.rs" "$tmp/$w/Cargo.toml"
done
age() { stat -c %Y "$1"; }
(cd "$tmp/a" && VIPTV_SHARED_TARGET=$shared CARGO_TARGET_DIR=$shared "$heavy" true)
[ "$(age "$tmp/a/src/lib.rs")" -gt "$untouched_epoch" ] || fail "the first worktree on the shared dir was not touched"
touch -d "@$untouched_epoch" "$tmp/a/src/lib.rs"
(cd "$tmp/a" && VIPTV_SHARED_TARGET=$shared CARGO_TARGET_DIR=$shared "$heavy" true)
[ "$(age "$tmp/a/src/lib.rs")" = "$untouched_epoch" ] || fail "the same worktree was touched again"
(cd "$tmp/b" && VIPTV_SHARED_TARGET=$shared CARGO_TARGET_DIR=$shared "$heavy" true)
[ "$(age "$tmp/b/src/lib.rs")" -gt "$untouched_epoch" ] && [ "$(age "$tmp/b/Cargo.toml")" -gt "$untouched_epoch" ] \
    || fail "switching worktree did not touch its .rs and Cargo.toml"
(cd "$tmp/b" && CARGO_TARGET_DIR=$tmp/own VIPTV_SHARED_TARGET=$shared "$heavy" true)
[ "$(cat "$shared/.worktree")" = "$tmp/b" ] || fail "a private target dir changed the shared marker"

fast=$tmp/fast
mkdir -p "$fast"
seen=$(env -u TMPDIR -u JAVA_TOOL_OPTIONS VIPTV_FAST_DISK=$fast VIPTV_FAST_DISK_FILE=$tmp/no-file \
    "$heavy" bash -c 'printf "%s|%s" "$TMPDIR" "${JAVA_TOOL_OPTIONS:-}"')
[ "$seen" = "$fast/tmp|-Djava.io.tmpdir=$fast/tmp" ] || fail "a configured fast disk gave '$seen'"
[ -d "$fast/tmp" ] || fail "the fast disk tmpdir was not created"
seen=$(env TMPDIR=$tmp/own JAVA_TOOL_OPTIONS= VIPTV_FAST_DISK=$fast "$heavy" bash -c 'printf "%s|%s" "$TMPDIR" "$JAVA_TOOL_OPTIONS"')
[ "$seen" = "$tmp/own|-Djava.io.tmpdir=$tmp/own" ] || fail "an existing TMPDIR gave '$seen'"
seen=$(env -u TMPDIR -u JAVA_TOOL_OPTIONS VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
    "$heavy" bash -c 'printf "%s|%s" "${TMPDIR-}" "${JAVA_TOOL_OPTIONS-}"')
[ "$seen" = "|" ] || fail "without a fast disk the command got '$seen'"
if java=$(command -v java); then
    seen=$(env -u TMPDIR -u JAVA_TOOL_OPTIONS VIPTV_FAST_DISK=$fast VIPTV_FAST_DISK_FILE=$tmp/no-file \
        "$heavy" "$java" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.io.tmpdir = //p')
    [ "$seen" = "$fast/tmp" ] || fail "a JVM under heavy.sh saw java.io.tmpdir '$seen'"
fi

scene "a Gradle lock timeout is retried once through the shared helper" 1
cat > "$tmp/gradlew" <<'GRADLE'
#!/usr/bin/env bash
attempts=$(( $(cat "$ATTEMPTS" 2>/dev/null || echo 0) + 1 ))
echo "$attempts" > "$ATTEMPTS"
echo "attempt $attempts"
[ "$attempts" != 1 ] || {
    echo "> Timeout waiting to lock Build cache (/home/me/.gradle/caches/build-cache-1). It is currently in use by another process."
    exit 1
}
GRADLE
chmod +x "$tmp/gradlew"
export ATTEMPTS=$tmp/attempts
rm -f "$ATTEMPTS"
out=$(env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp timeout 10 "$heavy" "$tmp/gradlew" 2>"$tmp/err")
rc=$?
[ "$rc" = 0 ] || fail "$scene: exit $rc: $(cat "$tmp/err")"
[ "$(cat "$ATTEMPTS")" = 2 ] || fail "$scene: ran $(cat "$ATTEMPTS") time(s), expected 2"
grep -q 'attempt 1' <<< "$out" || fail "$scene: the first attempt's output was lost: $out"
grep -q 'attempt 2' <<< "$out" || fail "$scene: the retry's output was lost: $out"
grep -q 'retried once' <<< "$out" || fail "$scene: no retry message: $out"
grep -rq 'Timeout waiting to lock' "$tmp" || fail "$scene: the timed-out attempt's log was not kept"
rm -f "$ATTEMPTS"
VIPTV_GRADLE_LOCK_RETRY=1 env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp \
    timeout 10 "$heavy" "$tmp/gradlew" > /dev/null 2>"$tmp/err"
rc=$?
[ "$rc" = 1 ] || fail "$scene: a marked run exited $rc, expected 1"
[ "$(cat "$ATTEMPTS")" = 1 ] || fail "$scene: a marked run was wrapped again"
rm -f "$ATTEMPTS"
cat > "$tmp/gradlew" <<'GRADLE'
#!/usr/bin/env bash
echo "source error" >&2
echo "e: file:///src/Broken.kt:1:1 unresolved reference: nope"
exit 1
GRADLE
chmod +x "$tmp/gradlew"
env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp timeout 10 "$heavy" "$tmp/gradlew" > /dev/null 2>"$tmp/err"
rc=$?
[ "$rc" = 1 ] || fail "$scene: a source error exited $rc, expected 1"
grep -q 'retried once' "$tmp/err" && fail "$scene: a source error was retried"

scene "a signal exit code reaches the caller once" 1
cat > "$tmp/term" <<'SH'
#!/usr/bin/env bash
attempts=$(( $(cat "$ATTEMPTS" 2>/dev/null || echo 0) + 1 ))
echo "$attempts" > "$ATTEMPTS"
kill -TERM $$
SH
chmod +x "$tmp/term"
for marker in '' 1; do
    rm -f "$ATTEMPTS"
    ( VIPTV_GRADLE_LOCK_RETRY=$marker env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp \
        timeout 10 "$heavy" "$tmp/term" > /dev/null 2>"$tmp/err" ) 2>/dev/null
    rc=$?
    [ "$rc" = 143 ] || fail "$scene: marker '$marker' exited $rc, expected 143"
    [ "$(cat "$ATTEMPTS")" = 1 ] || fail "$scene: marker '$marker' ran the command $(cat "$ATTEMPTS") time(s), expected 1"
done

scene "stdout and stderr stay apart on the way out" 1
cat > "$tmp/both" <<'SH'
#!/usr/bin/env bash
echo "on stdout"
echo "on stderr" >&2
SH
chmod +x "$tmp/both"
out=$(env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp "$heavy" "$tmp/both" 2>"$tmp/err")
rc=$?
[ "$rc" = 0 ] || fail "$scene: exit $rc"
[ "$out" = "on stdout" ] || fail "$scene: stdout was '$out'"
[ "$(cat "$tmp/err")" = "on stderr" ] || fail "$scene: stderr was '$(cat "$tmp/err")'"
env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp "$heavy" "$tmp/both" > "$tmp/out" 2>"$tmp/err"
[ "$(cat "$tmp/out")" = "on stdout" ] || fail "$scene: stdout redirection got '$(cat "$tmp/out")'"
[ "$(cat "$tmp/err")" = "on stderr" ] || fail "$scene: stderr redirection got '$(cat "$tmp/err")'"

scene "a signal to heavy.sh reaches the command and frees the slot" 1
cat > "$tmp/long" <<'SH'
#!/usr/bin/env bash
echo $$ > "$LONG_PID"
sleep 60 &
echo $! > "$SLEEP_PID"
wait
SH
chmod +x "$tmp/long"
export LONG_PID=$tmp/long.pid SLEEP_PID=$tmp/sleep.pid
rm -f "$LONG_PID" "$SLEEP_PID"
env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp "$heavy" "$tmp/long" > /dev/null 2>"$tmp/err" &
hp=$!
until_true test -s "$LONG_PID" || fail "$scene: the command did not start"
child=$(cat "$LONG_PID" 2>/dev/null)
sleeper=$(cat "$SLEEP_PID" 2>/dev/null)
kill -TERM "$hp"
wait "$hp"
rc=$?
[ "$rc" = 143 ] || fail "$scene: heavy exited $rc, expected 143"
for i in $(seq 50); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done
kill -0 "$child" 2>/dev/null && fail "$scene: the command survived the signal"
kill -0 "$sleeper" 2>/dev/null && fail "$scene: the command's child survived the signal"
flock -n "$tmp/viptv-heavy-build.lock" true || fail "$scene: the slot is still held"

scene "a background process does not hold heavy.sh" 1
cat > "$tmp/bg" <<'SH'
#!/usr/bin/env bash
sleep 60 &
echo $! > "$BGPID"
echo started
SH
chmod +x "$tmp/bg"
export BGPID=$tmp/bg.pid
rm -f "$BGPID"
start=$SECONDS
env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp timeout 15 "$heavy" "$tmp/bg" > "$tmp/out" 2>"$tmp/err"
rc=$?
elapsed=$((SECONDS - start))
[ "$rc" = 0 ] || fail "$scene: exit $rc: $(cat "$tmp/err")"
[ "$elapsed" -lt 5 ] || fail "$scene: heavy waited $elapsed s for the background process"
[ "$(cat "$tmp/out")" = started ] || fail "$scene: output was '$(cat "$tmp/out")'"
sleep 0.2
bg=$(cat "$BGPID" 2>/dev/null)
kill -0 "$bg" 2>/dev/null || fail "$scene: the background process did not start"
kill "$bg" 2>/dev/null
for i in $(seq 50); do flock -n "$tmp/viptv-heavy-build.lock" true 2>/dev/null && break; sleep 0.1; done
flock -n "$tmp/viptv-heavy-build.lock" true || fail "$scene: the slot is still held"

scene "a KILLed heavy.sh takes its command and frees the slot" 1
if command -v setpriv >/dev/null 2>&1; then
    cat > "$tmp/exec-long" <<'SH'
#!/usr/bin/env bash
echo $$ > "$CHILD_PID"
exec sleep 60
SH
    chmod +x "$tmp/exec-long"
    export CHILD_PID=$tmp/child.pid
    rm -f "$CHILD_PID"
    env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk TMPDIR=$tmp "$heavy" "$tmp/exec-long" > /dev/null 2>"$tmp/err" &
    hp=$!
    until_true test -s "$CHILD_PID" || fail "$scene: the command did not start"
    child=$(cat "$CHILD_PID" 2>/dev/null)
    kill -KILL "$hp"
    wait "$hp"
    rc=$?
    [ "$rc" = 137 ] || fail "$scene: heavy exited $rc, expected 137"
    for i in $(seq 50); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$child" 2>/dev/null && fail "$scene: the command survived the killed wrapper"
    for i in $(seq 50); do flock -n "$tmp/viptv-heavy-build.lock" true 2>/dev/null && break; sleep 0.1; done
    flock -n "$tmp/viptv-heavy-build.lock" true || fail "$scene: the slot is still held"
else
    echo "  (setpriv is not available; skipped)"
fi

org=$tmp/org
mkdir -p "$org/scripts/agents/lib"
cp "$heavy" "$org/scripts/agents/"
cp "$here/root.sh" "$here/worktree-disk.sh" "$here/kotlin-cache.sh" "$org/scripts/agents/lib/"
gateway() { (cd "$tmp" && env -u VIPTV_PLAYBACK_GATEWAY "$@" "$org/scripts/agents/heavy.sh" bash -c 'echo "${VIPTV_PLAYBACK_GATEWAY-unset}"'); }
seen=$(gateway)
[ "$seen" = unset ] || fail "without a gateway clone the command got '$seen'"
git init -q "$org/playback-gateway"
seen=$(gateway)
[ "$seen" = "$org/playback-gateway" ] || fail "with a gateway clone the command got '$seen'"
seen=$(gateway VIPTV_PLAYBACK_GATEWAY=/own)
[ "$seen" = /own ] || fail "the caller's own gateway path became '$seen'"

[ "$failures" = 0 ] && echo "heavy.sh: all checks passed"
exit "$failures"
