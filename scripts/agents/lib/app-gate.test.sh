#!/usr/bin/env bash
# Runs app-batch-gate.sh in a scratch org against a fake GitHub, with doubles
# for the emulator, the feeds and every build: dev builds may go out while iOS
# has no runner, main and good/ tags never move before app checks are green, no
# target gets a commit twice or an older one over a newer one, and a newer green
# commit takes over from one that waits for a runner. The scenes run in five
# lanes at once, each with its own org; pass a lane's number to run it alone.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ $# = 0 ]; then
    pids=() bad=0
    for lane in 1 2 3 4 5; do bash "$0" "$lane" > "$tmp/$lane" 2>&1 & pids+=($!); done
    for lane in 1 2 3 4 5; do wait "${pids[lane - 1]}" || bad=1; cat "$tmp/$lane"; done
    [ "$bad" = 0 ] || exit 1
    echo PASS
    exit 0
fi
. "$here/fake-github.sh"
failures=0
fail() { echo "FAIL: $scene: $*" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }

export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GATE_WORKTREE=$tmp/gate/app GATE_EMULATOR_LOCK=$tmp/emulator.lock GATE_LOCK_ROOT=$tmp/locks GATE_LOG_ROOT=$tmp/logs
export GATE_CI_POLL=0 GIT_NET_DELAY=0 PUT_OUT=$tmp/ledger STATE=$HOME/.local/state/viptv-kmp APP_REMOTE=$tmp/app.git
unset VIPTV_HEAVY_PRIORITY GATE_BRANCH GATE_DRY_RUN GATE_CI_WAIT GATE_EARLY_DEV_BUILD
org=$tmp/org agents=$tmp/org/scripts/agents
mkdir -p "$HOME/.local/android-sdk/platform-tools" "$GATE_LOCK_ROOT" "$org/scripts" "$org/.kmp-dev" "$tmp/bin"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main
git config --global protocol.file.allow always

git init -q "$org"
cp -r "$here/.." "$agents"
# Merge trains wait while a process named after the real gate runs.
mv "$agents/app-batch-gate.sh" "$agents/gate-under-test.sh"
printf '#!/usr/bin/env bash\necho "${VIPTV_HEAVY_PRIORITY:-none}" >> "%s"\nexec "$@"\n' "$tmp/priority" > "$agents/heavy.sh"
printf '#!/usr/bin/env bash\n' | tee "$agents/lib/prune-targets.sh" "$HOME/.local/android-sdk/platform-tools/adb" "$tmp/bin/gh" > /dev/null
cat > "$tmp/put-out.sh" <<'SH'
# put_out <target> <sha>: records it with the commit main was at.
put_out() {
    [ ! -e "$PUT_OUT.fail-$1" ] || { rm "$PUT_OUT.fail-$1"; echo "$1 broke"; exit 1; }
    main=$(git --git-dir="$APP_REMOTE" rev-parse main)
    echo "$1 ${2:0:12} main=${main:0:12}" >> "$PUT_OUT"
}
SH
cat > "$agents/publish-desktop-update.sh" <<SH
#!/usr/bin/env bash
. "$tmp/put-out.sh"
put_out desktop-feed "\$(git -C "\$1" rev-parse HEAD)"
SH
touch "$org/.kmp-dev/config.env"
cat > "$org/.kmp-dev/kmp.sh" <<SH
#!/usr/bin/env bash
. "\$(dirname "\$0")/config.env"
. "$tmp/put-out.sh"
sha=\$(git -C "\$KMP_APP" rev-parse HEAD)
latest() { local apk; apk=\$(readlink "\$STATE/apk/latest.apk"); apk=\${apk#viptv-kmp-}; echo "\${apk%.apk}"; }
case "\$1 \${2:-}" in
"build apk")
    put_out apk "\$sha"
    mkdir -p "\$STATE/apk" && touch "\$STATE/apk/viptv-kmp-\${sha:0:12}.apk"
    if [ "\${VIPTV_ANDROID_ABI_SPLITS:-}" = true ] && [ -z "\${FAKE_APP_NO_SPLITS:-}" ]; then
        out="\$KMP_APP/androidApp/build/outputs/apk/qa"
        mkdir -p "\$out"
        for abi in arm64-v8a armeabi-v7a x86_64; do echo "split-\$abi" > "\$out/androidApp-\$abi-qa.apk"; done
        echo universal > "\$out/androidApp-universal-qa.apk"
        echo split-picked > "\$STATE/apk/viptv-kmp-\${sha:0:12}.apk"
    fi
    ln -sfn "viptv-kmp-\${sha:0:12}.apk" "\$STATE/apk/latest.apk" ;;
"install-apk emulator-5580") put_out tv "\$(latest)" ;;
"publish-update ")
    put_out android-feed "\$(latest)"
    printf 'latest=%s\nsplits=%s\n' "\$(cat "\$STATE/apk/\$(readlink "\$STATE/apk/latest.apk")")" "\${VIPTV_ANDROID_SPLIT_APKS:-}" > "\$STATE/apk/publish-record" ;;
"build web") put_out web "\$sha"; mkdir -p "\$STATE/web"; echo "\$sha" > "\$STATE/web/REVISION" ;;
*) echo "kmp double: \$*" >&2; exit 1 ;;
esac
SH
chmod +x "$agents"/*.sh "$agents/lib/prune-targets.sh" "$HOME/.local/android-sdk/platform-tools/adb" "$tmp/bin/gh"
export PATH=$tmp/bin:$PATH

git init -q "$tmp/core" && git -C "$tmp/core" commit -q --allow-empty -m core
git init -q "$tmp/seed"
git -C "$tmp/seed" submodule --quiet add "$tmp/core" native/core
mkdir -p "$tmp/seed/tools"
printf '#!/usr/bin/env bash\necho local-suite >> "$PUT_OUT"\nexit 1\n' > "$tmp/seed/tools/desktop-test-shards.sh"
chmod +x "$tmp/seed/tools/desktop-test-shards.sh"
git -C "$tmp/seed" add -A
born=$(( $(date +%s) - 400 ))
commit() { GIT_COMMITTER_DATE="@$((born + 100 * ${1#c})) +0000" git -C "$tmp/seed" commit -q --allow-empty -m "$1" && git -C "$tmp/seed" rev-parse HEAD; }
c0=$(commit c0) c1=$(commit c1) c2=$(commit c2) c3=$(commit c3)
git init -q --bare "$APP_REMOTE"
git -C "$tmp/seed" remote add origin "$APP_REMOTE"
git -C "$tmp/seed" push -q origin "$c0:refs/heads/main" "$c0:refs/heads/edge"
git clone -q "$APP_REMOTE" "$org/app"
touch "$org/app/local.properties"

edge() { git -C "$tmp/seed" push -q -f origin "$1:refs/heads/edge"; }
main() { git --git-dir="$APP_REMOTE" rev-parse main; }
tags() { git --git-dir="$APP_REMOTE" tag -l | wc -l; }
gate() { timeout 60 bash "$agents/gate-under-test.sh" > "$tmp/out" 2>&1; code=$?; }

# scene <name>: main and edge at c0 and c1, nothing built, a new fake GitHub.
scene() {
    scene=$1
    git -C "$tmp/seed" push -q -f origin "$c0:refs/heads/main" "$c1:refs/heads/edge"
    git --git-dir="$APP_REMOTE" tag -l | xargs -r git --git-dir="$APP_REMOTE" tag -d > /dev/null
    git -C "$org/app" tag -l | xargs -r git -C "$org/app" tag -d > /dev/null
    rm -rf "$STATE" "$PUT_OUT"* && mkdir -p "$STATE/apk" && : > "$PUT_OUT"
    fake_github "$tmp/github"
    echo "$scene"
}
# at <lookup> <command...>: changes the world while the gate polls.
at() {
    local n=$1; shift
    { echo '#!/usr/bin/env bash'; echo ". $(printf %q "$here/fake-github.sh")"; printf '%q ' "$@"; echo; } > "$FAKE_GITHUB/at-$n"
    chmod +x "$FAKE_GITHUB/at-$n"
}
exits() { [ "$code" = "$1" ] || fail "exit $code, expected $1"; }
says() { grep -qE -- "$1" "$tmp/out" || fail "the log lacks: $1"; }
main_at() { [ "$(main)" = "$1" ] || fail "main is at $(main), expected $1"; }
tagged() { [ "$(tags)" = "$1" ] || fail "$(tags) good/ tags, expected $1"; }
# went_out <sha> <main at that time> <target...>: exactly these, once each.
went_out() {
    local sha=${1:0:12} main=${2:0:12} want; shift 2
    want=$(for t in "$@"; do echo "$t $sha main=$main"; done | sort)
    [ "$(sort "$PUT_OUT")" = "$want" ] || fail "went out: $(sort "$PUT_OUT" | tr '\n' ';') expected: $(tr '\n' ';' <<< "$want")"
}
all="apk tv android-feed desktop-feed web"
# went_out_in_order <sha...>: every target of the first, then every target of the next, main still at c0.
went_out_in_order() {
    local want
    want=$(for sha in "$@"; do for t in $all; do echo "$t ${sha:0:12} main=${c0:0:12}"; done; done)
    [ "$(cat "$PUT_OUT")" = "$want" ] || fail "went out: $(tr '\n' ';' < "$PUT_OUT") expected: $(tr '\n' ';' <<< "$want")"
}
# lands <sha> <id> <app checks> <ios>: the commands for `at` that merge a commit with these checks.
lands() { echo "git -C $(printf %q "$tmp/seed") push -q origin $1:refs/heads/edge; fake_checks $*;"; }
at_run() { at "$1" bash -c ". $(printf %q "$here/fake-github.sh"); $2"; }
ended() { [ "$(sort -un "$FAKE_GITHUB/ended" 2>/dev/null | paste -sd,)" = "$1" ] || fail "ended runs $(paste -sd, "$FAKE_GITHUB/ended" 2>/dev/null), expected ${1:-none}"; }
train=$GATE_LOCK_ROOT/viptv-train-app.pending

case $1 in
1)
    scene "green checks promote first, then the dev builds go out"
    fake_checks "$c1" 10 green green
    gate; exits 0; main_at "$c1"; tagged 1
    grep -v '^apk' "$PUT_OUT" > "$PUT_OUT.x"; mv "$PUT_OUT.x" "$PUT_OUT"
    went_out "$c1" "$c1" tv android-feed desktop-feed web

    for ios in queued behind lost requeued evicted withdrawn setup; do
        scene "iOS without a runner ($ios), later green: dev builds first, main after iOS, nothing twice"
        fake_checks "$c1" 10 ios-left "$ios"
        at 4 fake_checks "$c1" 10 ios-left running
        at 5 fake_checks "$c1" 10 green green
        GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1
        says 'iOS still pending'; says "GREEN ${c1:0:7} tagged"
        went_out "$c1" "$c0" $all
    done
    ;;
2)
    for ios in running red red-requeued stopped none; do
        scene "iOS $ios: nothing goes out"
        fake_checks "$c1" 10 ios-left "$ios"
        GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; tagged 0; went_out "$c1" "$c0"
    done

    for app in job-left:5 job-red:1 no-ios-red:1 red:1; do
        scene "another check not green (${app%:*}): nothing goes out"
        fake_checks "$c1" 10 "${app%:*}" queued
        GATE_CI_WAIT=0 gate; exits "${app#*:}"; main_at "$c0"; tagged 0; went_out "$c1" "$c0"
    done

    scene "the APK build keeps the universal file as latest and hands the splits to the publisher"
    fake_checks "$c1" 10 ios-left queued
    GATE_CI_WAIT=0 gate; exits 5
    [ "$(cat "$STATE/apk/$(readlink "$STATE/apk/latest.apk")")" = universal ] || fail "latest.apk is not the universal APK"
    [ "$(ls "$STATE/apk/splits" | sort | tr '\n' ' ')" = "${c1:0:12}-androidApp-arm64-v8a-qa.apk ${c1:0:12}-androidApp-armeabi-v7a-qa.apk ${c1:0:12}-androidApp-x86_64-qa.apk " ] || fail "splits: $(ls "$STATE/apk/splits")"
    record=$(cat "$STATE/apk/publish-record")
    [ "$(grep -o "${c1:0:12}-androidApp-" <<< "$record" | wc -l)" = 3 ] || fail "$record"

    scene "an app commit without ABI splits publishes the universal feed only"
    fake_checks "$c1" 10 ios-left queued
    FAKE_APP_NO_SPLITS=1 GATE_CI_WAIT=0 gate; exits 5
    [ ! -e "$STATE/apk/splits" ] || fail "splits were copied for a commit without them"
    [ "$(grep '^splits=' "$STATE/apk/publish-record")" = "splits=" ] || fail "$(cat "$STATE/apk/publish-record")"
    ;;
3)
    scene "iOS red after the dev builds: loud, main stays, the next gate covers the fix"
    fake_checks "$c1" 10 ios-left queued
    at 4 fake_checks "$c1" 10 red red
    GATE_CI_WAIT=30 gate; exits 1; main_at "$c0"; tagged 0; went_out "$c1" "$c0" $all
    says "^RED ${c1:0:7}: app checks failed on CI .*went out while iOS was pending and stay on tv, android-feed, desktop-feed, web .*main stays"
    edge "$c2"; : > "$PUT_OUT"; rm "$FAKE_GITHUB/lookups"
    fake_checks "$c2" 20 ios-left queued
    at 4 fake_checks "$c2" 20 green green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"; tagged 1; went_out "$c2" "$c0" $all

    scene "a second gate on the same commit repeats nothing and promotes once iOS is green"
    fake_checks "$c1" 10 ios-left queued
    GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; went_out "$c1" "$c0" $all
    says 'dev builds are out on tv, android-feed, desktop-feed, web; main untouched'
    GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; went_out "$c1" "$c0" $all
    fake_checks "$c1" 10 green green
    gate; exits 0; main_at "$c1"; tagged 1; went_out "$c1" "$c0" $all

    scene "a target that failed early is the only one tried again"
    fake_checks "$c1" 10 ios-left queued
    touch "$PUT_OUT.fail-tv"
    GATE_CI_WAIT=0 gate; exits 5; went_out "$c1" "$c0" apk android-feed desktop-feed web
    says 'TV install failed: tv broke'
    : > "$PUT_OUT"
    fake_checks "$c1" 10 green green
    gate; exits 0; went_out "$c1" "$c1" tv

    scene "an older commit replaces nothing newer"
    edge "$c2"
    fake_checks "$c2" 20 ios-left queued
    GATE_CI_WAIT=0 gate; exits 5; went_out "$c2" "$c0" $all
    edge "$c1"
    fake_checks "$c1" 10 ios-left queued
    GATE_CI_WAIT=0 gate; exits 5
    grep -vE '^apk' "$PUT_OUT" > "$PUT_OUT.x"; mv "$PUT_OUT.x" "$PUT_OUT"
    went_out "$c2" "$c0" tv android-feed desktop-feed web
    says "tv carries the newer ${c2:0:7}"
    ;;
4)
    scene "GATE_EARLY_DEV_BUILD=0 waits for iOS before anything goes out"
    fake_checks "$c1" 10 ios-left queued
    GATE_EARLY_DEV_BUILD=0 GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; went_out "$c1" "$c0"
    fake_checks "$c1" 10 no-ios lost
    GATE_EARLY_DEV_BUILD=0 GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; went_out "$c1" "$c0"
    says 'no verdict yet, iOS still waits for a macOS runner'

    scene "no runner until the time is up: dev builds out, not RED, main stays"
    fake_checks "$c1" 10 no-ios lost
    GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; tagged 0; went_out "$c1" "$c0" $all
    says 'no verdict yet, iOS still waits for a macOS runner .*main untouched: rerun the gate later'
    grep -q '^RED' "$tmp/out" && fail "a commit without a runner was called RED"

    ios_rerun='main untouched: gh run rerun 11 -R viptv-org/app, then rerun the gate'
    while IFS='|' read -r ios text; do
        scene "app checks lack the iOS result, iOS $ios: no verdict, nothing goes out"
        fake_checks "$c1" 10 no-ios "$ios"
        GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; tagged 0; went_out "$c1" "$c0"; says "$text"
        grep -qE '^(RED|GREEN)' "$tmp/out" && fail "a commit without an iOS result got a verdict"
    done <<SCENES
running|no verdict yet, iOS is still running on a Mac .*main untouched: rerun the gate once it finishes
stopped|no verdict yet, iOS was cancelled after it had started on a Mac .*$ios_rerun
none|no verdict yet, this commit has no iOS run .*a newer edge commit gets its own
SCENES

    scene "app checks lack the iOS result and iOS runs, later green: promotes, then the dev builds"
    fake_checks "$c1" 10 no-ios running
    at 5 fake_checks "$c1" 10 no-ios green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1
    says 'app checks green on CI .*, iOS passed in run 11'
    grep -v '^apk' "$PUT_OUT" > "$PUT_OUT.x"; mv "$PUT_OUT.x" "$PUT_OUT"
    went_out "$c1" "$c1" tv android-feed desktop-feed web

    scene "the same without a runner: dev builds first, the run is re-queued, main after iOS"
    fake_checks "$c1" 10 no-ios lost
    at 4 fake_checks "$c1" 10 no-ios running
    at 7 fake_checks "$c1" 10 no-ios green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out "$c1" "$c0" $all
    says 're-queued iOS simulator run 11, it never got a runner'

    scene "iOS was cancelled before it ran a step: no verdict, re-queued, main after iOS"
    fake_checks "$c1" 10 no-ios withdrawn
    at 4 fake_checks "$c1" 10 no-ios requeued
    at 7 fake_checks "$c1" 10 no-ios green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out "$c1" "$c0" $all
    says 're-queued iOS simulator run 11, it was cancelled before it ran a step'
    grep -qE '^(RED)' "$tmp/out" && fail "a run cancelled before it ran a step was called RED"

    scene "iOS failed at its checkout: no verdict, re-queued, main after iOS"
    fake_checks "$c1" 10 no-ios setup
    at 4 fake_checks "$c1" 10 no-ios requeued
    at 7 fake_checks "$c1" 10 no-ios green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out "$c1" "$c0" $all
    says 're-queued iOS simulator run 11, it failed before its build step'
    grep -qE '^(RED)' "$tmp/out" && fail "a job that failed at its checkout was called RED"

    scene "iOS lost its place in the queue a third time: re-queued again"
    fake_checks "$c1" 10 no-ios lost-again
    at 4 fake_checks "$c1" 10 no-ios requeued
    at 7 fake_checks "$c1" 10 no-ios green
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out "$c1" "$c0" $all
    says 're-queued iOS simulator run 11, it never got a runner'

    for ios in setup-again withdrawn-again; do
        scene "iOS $ios after two re-queues: no verdict with the job's link"
        fake_checks "$c1" 10 no-ios "$ios"
        GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; tagged 0; went_out "$c1" "$c0"
        says "no verdict yet, .* [(]https://ci/jobs/1103[)] .*main untouched"
        grep -qE '^(RED|GREEN)' "$tmp/out" && fail "a commit past its re-queues got a verdict"
        [ ! -e "$FAKE_GITHUB/reruns" ] || fail "a run past its two re-queues was re-queued again"
    done

    for ios in red red-requeued overran timeout; do
        scene "app checks lack the iOS result, iOS $ios: RED"
        fake_checks "$c1" 10 no-ios "$ios"
        GATE_CI_WAIT=0 gate; exits 1; main_at "$c0"; tagged 0; went_out "$c1" "$c0"; says "^RED ${c1:0:7}: app checks failed on CI"
    done

    scene "app checks failed but GitHub does not list its jobs: not RED"
    fake_checks "$c1" 10 no-ios running
    rm "$FAKE_GITHUB/jobs-10"
    GATE_CI_WAIT=0 gate; exits 5; went_out "$c1" "$c0"; says 'app checks unknown, GitHub did not answer'

    scene "app checks cancelled after the dev builds: no local suite, main stays"
    fake_checks "$c1" 10 ios-left queued
    at 4 fake_checks "$c1" 10 cancelled queued
    GATE_CI_WAIT=30 gate; exits 5; main_at "$c0"; tagged 0; went_out "$c1" "$c0" $all

    scene "the same without a dev build still runs the local suite"
    fake_checks "$c1" 10 cancelled queued
    gate; exits 1; main_at "$c0"; grep -qx local-suite "$PUT_OUT" || fail "the local suite did not run"

    scene "cancelled for a newer commit after the dev builds: moves on to it"
    fake_checks "$c1" 10 ios-left queued
    fake_checks "$c2" 20 green green
    at 4 bash -c ". $(printf %q "$here/fake-github.sh"); fake_checks $c1 10 cancelled evicted; git -C $(printf %q "$tmp/seed") push -q origin $c2:refs/heads/edge"
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"; tagged 1
    says "moved to ${c2:0:7}"
    [ "$(grep -c "^tv" "$PUT_OUT")" = 2 ] || fail "expected one TV install for each commit: $(cat "$PUT_OUT")"

    scene "the gate notes the commit it tests, through a move, and that it chooses while it fetches"
    note=$GATE_LOCK_ROOT/viptv-gate-app.lock.commit real_git=$(command -v git)
    cat > "$tmp/bin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" fetch -q origin "*) cat "$note" >> "$tmp/notes" ;; esac
exec "$real_git" "\$@"
SH
    chmod +x "$tmp/bin/git"
    rm -f "$tmp/notes" "$note"
    fake_checks "$c1" 10 cancelled queued
    fake_checks "$c2" 20 green green
    at 1 bash -c "cat $(printf %q "$note") >> $(printf %q "$tmp/notes"); git -C $(printf %q "$tmp/seed") push -q origin $c2:refs/heads/edge"
    at 2 bash -c "cat $(printf %q "$note") >> $(printf %q "$tmp/notes")"
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"
    rm "$tmp/bin/git"
    [ "$(head -4 "$tmp/notes" | tr '\n' ' ')" = "choosing $c1 choosing $c2 " ] || fail "noted $(tr '\n' ' ' < "$tmp/notes")"
    [ "$(cat "$note")" = idle ] || fail "after the gate the note is $(cat "$note")"
    echo "$c1" > "$note"
    GATE_DRY_RUN=1 gate; [ "$(cat "$note")" = "$c1" ] || fail "a dry run changed the note"

    scene "a failed APK build is RED before anything goes out"
    fake_checks "$c1" 10 ios-left queued
    touch "$PUT_OUT.fail-apk"
    GATE_CI_WAIT=30 gate; exits 3; main_at "$c0"; went_out "$c1" "$c0"

    scene "a dry run names the state and changes nothing"
    fake_checks "$c1" 10 ios-left queued
    GATE_DRY_RUN=1 gate; exits 0; main_at "$c0"; went_out "$c1" "$c0"; says 'CI app checks: waiting'

    scene "with a fast disk the gate worktree goes on it behind a symlink"
    fake_checks "$c1" 10 green green
    mkdir -p "$tmp/fast"
    env -u GATE_WORKTREE VIPTV_FAST_DISK=$tmp/fast VIPTV_BACKEND_WT_ROOT=$tmp/tmpwt \
        timeout 60 bash "$agents/gate-under-test.sh" > "$tmp/out" 2>&1; code=$?
    exits 0; main_at "$c1"; tagged 1
    [ -e "$tmp/fast/worktrees/gate-app/app/.git" ] || fail "the gate worktree is not on the fast disk"
    [ -L "$tmp/tmpwt/gate-app" ] || fail "the documented gate-app parent is not a symlink"
    [ "$(readlink -f "$tmp/tmpwt/gate-app")" = "$tmp/fast/worktrees/gate-app" ] || fail "the gate-app symlink points elsewhere"
    ;;
5)
    # The held commit is read at lookups 1 and 2, its dev builds go out, and the wait starts at lookup 3.
    for ios in behind lost running; do
        scene "a newer green commit takes over ($ios): its dev builds go out, main waits for its iOS"
        fake_checks "$c1" 10 no-ios queued
        at_run 3 "$(lands "$c2" 20 no-ios "$ios")"
        at_run 9 "fake_checks $c2 20 green green"
        GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"; tagged 1
        says "no runner for ${c1:0:7}; moved to ${c2:0:7}"; says "GREEN ${c2:0:7} tagged"
        went_out_in_order "$c1" "$c2"; ended 11
    done

    scene "a newer commit without a verdict in time: its dev builds are out, main stays"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios queued)"
    GATE_CI_WAIT=0 gate; exits 5; main_at "$c0"; tagged 0; went_out_in_order "$c1" "$c2"
    says "^gate edge ${c2:0:7}: no verdict yet"

    scene "a newer commit whose iOS then fails is RED, main stays"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios queued)"
    at_run 9 "fake_checks $c2 20 no-ios red"
    GATE_CI_WAIT=30 gate; exits 1; main_at "$c0"; tagged 0; went_out_in_order "$c1" "$c2"; says "^RED ${c2:0:7}"

    for app in job-left job-red red cancelled; do
        scene "a newer commit that is not green ($app) does not end the wait"
        fake_checks "$c1" 10 no-ios queued
        at_run 3 "$(lands "$c2" 20 "$app" behind)"
        at_run 9 "fake_checks $c1 10 no-ios green"
        GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out_in_order "$c1"; ended ""
    done

    scene "an iOS run that got a runner is not given up for a newer green commit"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios queued) fake_checks $c1 10 no-ios running"
    at_run 7 "fake_checks $c1 10 no-ios green"
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c1"; tagged 1; went_out_in_order "$c1"; ended ""

    scene "steady merges: the commit whose iOS run has a runner is taken and kept"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios running)"
    at_run 9 "$(lands "$c3" 30 no-ios behind)"
    at_run 13 "fake_checks $c2 20 no-ios green"
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"; tagged 1; went_out_in_order "$c1" "$c2"; ended 11

    scene "a move covers the trains whose merges it contains, not a later one"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios queued) touch $(printf %q "$train.app-1")"
    at_run 9 "fake_checks $c2 20 green green; $(lands "$c3" 30 job-left behind) touch $(printf %q "$train.app-2")"
    GATE_CI_WAIT=30 gate; exits 0; main_at "$c2"
    [ ! -e "$train.app-1" ] || fail "the covered train still waits for a gate of its own"
    [ -e "$train.app-2" ] || fail "a train merged after the move lost its gate"
    says 'covers the waiting trains app-1$'
    rm -f "$train".*

    scene "a move to a commit before edge's newest covers only the trains up to it"
    fake_checks "$c1" 10 no-ios queued
    at_run 3 "$(lands "$c2" 20 no-ios queued) $(lands "$c3" 30 job-left behind) touch -d @$((born + 250)) $(printf %q "$train.app-1"); touch -d @$((born + 350)) $(printf %q "$train.app-2")"
    GATE_CI_WAIT=0 gate; exits 5; went_out_in_order "$c1" "$c2"
    [ ! -e "$train.app-1" ] || fail "the covered train still waits for a gate of its own"
    [ -e "$train.app-2" ] || fail "the train of the newest commit lost its gate"
    rm -f "$train".*

    scene "without a move no waiting train is covered"
    fake_checks "$c1" 10 green green
    touch "$train.app-1"
    gate; exits 0; [ -e "$train.app-1" ] || fail "a gate that did not move covered a train"
    rm -f "$train".*

    scene "dropped Git connections do not stop a green commit"
    . "$here/fake-git.sh"
    fake_git "$tmp/bin"
    dropped="fatal: unable to access 'https://github.com/viptv-org/app.git/': SSL connection timeout"
    git_fails fetch before "$dropped"; git_fails submodule before "$dropped"
    git_fails push after "$dropped"; git_fails push before "$dropped"
    fake_checks "$c1" 10 green green
    gate; exits 0; main_at "$c1"; tagged 1; says "GREEN ${c1:0:7} tagged"
    [ -z "$(cat "$FAKE_GIT"/fail-*)" ] || fail "a planned failure was not reached"
    rm "$tmp/bin/git"
    ;;
*) echo "no lane $1" >&2; exit 2 ;;
esac
scene="every build is a release step for heavy.sh"
[ "$(sort -u "$tmp/priority")" = 1 ] || fail "priorities: $(sort "$tmp/priority" | uniq -c)"
[ "$failures" = 0 ]
