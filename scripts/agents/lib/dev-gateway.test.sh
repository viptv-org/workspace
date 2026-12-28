#!/usr/bin/env bash
# Checks dev-gateway.sh against scratch git repos, a fake k8s-dev.sh and a fake
# docker: sync rolls out only when playback-gateway main is ahead of the
# deployed revision, starts a stopped gateway, keeps the old revision when a deploy fails and
# retries it on the next sync, and never moves anything in a dry run; check refuses a gateway behind main or behind the
# backend's pin and runs the backend's contract test on the deployed image, on
# podman by default; release refuses a backend clone behind origin/main and
# updates the dev backend only after a passing check, and does so when main moved
# on during the build while the rolled-out gateway still fits the backend's pin
# and contract test; check and release fail when the gateway refuses the key the
# backend registered, whatever the contract test says; and the backend
# gate releases the dev instance after every promotion and tells a held dev backend
# from a refused registration. What they build and test goes first in heavy.sh.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../dev-gateway.sh
tmp=$(mktemp -d)
trap 'kill "$services" 2>/dev/null; rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
git() { command git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/seed" 2>/dev/null
commit() { git -C "$tmp/seed" commit -q --allow-empty -m "$1" && git -C "$tmp/seed" push -q origin HEAD:main && git -C "$tmp/seed" rev-parse HEAD; }
c1=$(commit c1)
git clone -q "$tmp/origin.git" "$tmp/gateway"
c2=$(commit c2)
git -C "$tmp/seed" checkout -q -b side "$c1"
side=$(git -C "$tmp/seed" commit -q --allow-empty -m side && git -C "$tmp/seed" rev-parse HEAD)
git -C "$tmp/seed" push -q origin side
git -C "$tmp/seed" checkout -q main

state=$tmp/state
mkdir -p "$state" "$tmp/bin"
echo API_KEY=bootstrap-secret-value > "$state/env"
fake=$tmp/registration
mkdir "$fake"
python3 -I "$here/fake-registration.py" "$fake" &
services=$!
for _ in $(seq 100); do [ -s "$fake/gateway-host" ] && break; sleep 0.1; done
[ -s "$fake/gateway-host" ] || { echo "FAIL: the fake services did not start" >&2; exit 1; }
export SSL_CERT_FILE=$fake/cert.pem
post() { curl -sS -X POST "https://$(cat "$fake/backend-host")$1" -d "${2:-}"; }
post /test/seed > /dev/null
post /test/session '{"account":2}' > "$state/check-session.json"
cat > "$tmp/bin/k8s" <<'EOF'
#!/usr/bin/env bash
echo "k8s $*" >> "$FAKE_LOG"
case "$1" in
    ready) [ "${FAKE_RUNNING:-1}" = 1 ] ;;
    deploy-gateway)
        echo "deploy ${VIPTV_HEAVY_PRIORITY:-none}" >> "$FAKE_PRIORITY"
        [ -z "${FAKE_BUILD_FAIL:-}" ] || exit 1
        [ -z "${FAKE_MOVES_MAIN:-}" ] || "$FAKE_MOVES_MAIN"
        ;;
    gateway-image) echo sha256:0123456789abcdef0123 ;;
esac
EOF
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
case "$*" in
    contract*)
        echo "contract ${VIPTV_HEAVY_PRIORITY:-none}" >> "$FAKE_PRIORITY"
        n=$(( $(cat "$FAKE_CONTRACT_CALLS" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_CONTRACT_CALLS"
        [ -z "${FAKE_MOVES_BACKEND:-}" ] || "$FAKE_MOVES_BACKEND"
        [ -z "${FAKE_CONTRACT_FAIL:-}" ] || exit 1
        [ -z "${FAKE_CONTRACT_FAIL_SECOND:-}" ] || [ "$n" -lt 2 ] || exit 1
        ;;
esac
EOF
cat > "$tmp/bin/podman" <<'EOF'
#!/usr/bin/env bash
[ "$1" != unshare ] || { echo /builder/images; exit; }
echo "podman ${*:9}" >> "$FAKE_LOG"
EOF
cat > "$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$FAKE_LOG"
exit 1
EOF
chmod +x "$tmp/bin/"*

backend=$tmp/backend
mkdir -p "$backend/server/shared" "$backend/scripts"
git init -q --bare "$tmp/backend-origin.git"
git init -q "$backend" && git -C "$backend" remote add origin "$tmp/backend-origin.git"
git -C "$backend" commit -q --allow-empty -m b && git -C "$backend" push -q origin HEAD:main
pin() { printf '{"playback-gateway":{"revision":"%s"}}\n' "$1" > "$backend/server/shared/NATIVE_CONTRACTS.json"; }
pin "$c1"
printf '#!/usr/bin/env bash\ndocker contract "$1"\n' > "$backend/scripts/check-gateway-container.sh"
mkdir -p "$tmp/kmp" "$tmp/kmp-state"
cat > "$tmp/kmp/kmp.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
SELF=$(readlink -f "$0")
DIR=$(dirname "$SELF")
source "$DIR/config.env"
say() { printf '%s\n' "$*" >> "$KMP_STATE/kmp.log"; }
say "kmp $* KMP_BACKEND=$KMP_BACKEND"
case "${1:-} ${2:-}" in
    "build backend")
        [ -z "${FAKE_BUILD_FAIL:-}" ] || { echo "build failed" >&2; exit 1; }
        mkdir -p "$KMP_STATE/bin"
        git -C "$KMP_BACKEND" rev-parse HEAD > "$KMP_STATE/bin/REVISION"
        [ -z "${FAKE_REVISION:-}" ] || echo "$FAKE_REVISION" > "$KMP_STATE/bin/REVISION"
        say "built $(cat "$KMP_STATE/bin/REVISION")" ;;
    "backup update") say "backup update at $(cat "$KMP_STATE/bin/REVISION")" ;;
    "restart backend") say "restarted $(cat "$KMP_STATE/bin/REVISION")" ;;
    *) echo "kmp stub: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/kmp/kmp.sh"
cat > "$tmp/kmp/config.env" <<EOF
KMP_ROOT=$tmp
KMP_BACKEND=$backend
KMP_APP=$tmp/app
KMP_STATE=$tmp/kmp-state
KMP_JOBS=8
KMP_CARGO_TARGET=$tmp/target
KMP_HOSTNAME=$(cat "$fake/backend-host")
KMP_GATEWAY_HOSTNAME=$(cat "$fake/gateway-host")
EOF
kmp_log=$tmp/kmp-state/kmp.log
log() { grep -E -- "$@" "$kmp_log" 2>/dev/null; }
cat > "$tmp/move-main" <<EOF
#!/usr/bin/env bash
[ ! -e "$tmp/moved" ] || exit 0
: > "$tmp/moved"
git -c user.name=t -c user.email=t@example.invalid -C "$tmp/seed" commit -q --allow-empty -m "main moved on during the build" &&
    git -C "$tmp/seed" push -q origin HEAD:main
EOF
chmod +x "$tmp/move-main"

unset VIPTV_HEAVY_PRIORITY
export FAKE_LOG=$tmp/docker.log FAKE_PRIORITY=$tmp/priority VIPTV_HEAVY_SLOT=test DEV_GATEWAY_CHECKOUT=$tmp/gateway DEV_GATEWAY_STATE=$state \
    DEV_GATEWAY_K8S=$tmp/bin/k8s DEV_GATEWAY_DOCKER=$tmp/bin/docker DEV_BACKEND_KMP=$tmp/kmp/kmp.sh FAKE_BACKEND=$backend FAKE_CONTRACT_CALLS=$tmp/contract-calls
run() { : > "$FAKE_LOG"; out=$(timeout 30 "$script" "$@" 2>&1); code=$?; }
head_of() { git -C "$tmp/gateway" rev-parse HEAD; }

echo "dry run with an unknown deployed revision:"
GATE_DRY_RUN=1 run sync
[ $code = 0 ] || fail "dry-run sync exited $code: $out"
grep -q 'would fast-forward' <<<"$out" || fail "dry-run sync did not say what it would do: $out"
[ "$(head_of)" = "$c1" ] || fail "dry-run sync moved the gateway clone"
grep -v '^k8s ready' "$FAKE_LOG" | grep -q . && fail "dry-run sync changed the cluster: $(cat "$FAKE_LOG")"
[ ! -e "$state/REVISION" ] || fail "dry-run sync wrote a revision"

echo "sync builds when main is ahead:"
run sync
[ $code = 0 ] || fail "sync exited $code: $out"
[ "$(head_of)" = "$c2" ] || fail "sync did not fast-forward the clone to main"
grep -q "^k8s deploy-gateway $tmp/gateway $c2$" "$FAKE_LOG" || fail "sync did not roll out main: $(cat "$FAKE_LOG")"
[ "$(cat "$state/REVISION")" = "$c2" ] || fail "sync did not record the deployed revision"

echo "sync when current:"
run sync
grep -q "gateway current" <<<"$out" || fail "a current gateway was not reported current: $out"
grep -qE "^k8s (deploy|apply|restart)" "$FAKE_LOG" && fail "a current running gateway was rebuilt or restarted: $(cat "$FAKE_LOG")"

echo "sync when current but stopped:"
FAKE_RUNNING=0 run sync
grep -q "^k8s apply$" "$FAKE_LOG" && grep -q "^k8s restart gateway$" "$FAKE_LOG" || fail "a stopped gateway was not started: $(cat "$FAKE_LOG")"
grep -q "^k8s deploy-gateway" "$FAKE_LOG" && fail "starting a stopped current gateway rebuilt it"

echo "a failed rollout keeps the deployed revision and the next sync retries it:"
c3=$(commit c3)
FAKE_BUILD_FAIL=1 run sync
[ $code = 1 ] || fail "a failed rollout exited $code: $out"
grep -q 'rollout failed' <<<"$out" || fail "a failed rollout was reported as something else: $out"
[ "$(cat "$state/REVISION")" = "$c2" ] || fail "a failed rollout recorded $(cat "$state/REVISION")"

echo "check:"
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*main' <<<"$out" || fail "a gateway behind main passed the check ($code): $out"
run sync
[ $code = 0 ] || fail "the sync after a failed rollout exited $code: $out"
grep -q "^k8s deploy-gateway $tmp/gateway $c3$" "$FAKE_LOG" || fail "the next sync did not retry the rollout: $(cat "$FAKE_LOG")"
[ "$(cat "$state/REVISION")" = "$c3" ] || fail "the retried sync did not deploy main"
run check "$backend"
[ $code = 0 ] || fail "a current gateway failed the check ($code): $out"
grep -q '^contract sha256:0123456789abcdef0123$' "$FAKE_LOG" ||
    fail "the contract test did not run on the deployed image through docker: $(cat "$FAKE_LOG")"
(
    unset DEV_GATEWAY_DOCKER
    PATH=$tmp/bin:$PATH K8S_DEV_BUILDER=$tmp/bin/podman DEV_GATEWAY_STORE=$tmp/store run check "$backend"
    [ $code = 0 ] && grep -qx 'podman contract sha256:0123456789abcdef0123' "$FAKE_LOG" && ! grep -q sudo "$FAKE_LOG"
) || fail "by default the contract test did not run on podman: $(cat "$FAKE_LOG")"
grep -qx 'registered gateway ok: "Home gateway"' <<<"$out" || fail "check did not ask about the registered key: $out"
post /test/new-store > /dev/null
run check "$backend"
[ $code = 1 ] && grep -q '^gateway contract ok' <<<"$out" && grep -q '^DRIFT: .*integration key.*dev-gateway.sh repair$' <<<"$out" ||
    fail "a refused registered key passed the check behind a passing contract test ($code): $out"
post /test/seed > /dev/null
GATE_DRY_RUN=1 run check "$backend"
grep -q contract "$FAKE_LOG" && fail "a dry-run check ran the contract test"
pin "$side"
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*pinned' <<<"$out" || fail "a gateway without the backend's pin passed ($code): $out"
pin "$c1"
FAKE_CONTRACT_FAIL=1 run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*contract' <<<"$out" || fail "a failing contract test passed the check ($code): $out"

echo "release:"
rm -f "$kmp_log"
FAKE_CONTRACT_FAIL=1 run release "$backend"
[ $code = 1 ] || fail "release with a failing check exited $code: $out"
[ ! -e "$kmp_log" ] || fail "release updated the dev backend after a failing check"
GATE_DRY_RUN=1 run release "$backend"
[ ! -e "$kmp_log" ] || fail "a dry-run release updated the dev backend"
run release "$backend"
[ $code = 0 ] || fail "release exited $code: $out"
grep -q "^kmp build backend KMP_BACKEND=$backend$" "$kmp_log" || fail "the build did not run from the tested checkout: $(cat "$kmp_log" 2>/dev/null)"
grep -q "^backup update at " "$kmp_log" || fail "release did not back the dev database up before the restart: $(cat "$kmp_log" 2>/dev/null)"
grep -q "^restarted " "$kmp_log" || fail "release did not restart the dev backend: $(cat "$kmp_log" 2>/dev/null)"
[ "$(tail -1 <<<"$out")" = "dev backend updated to $(git -C "$backend" rev-parse HEAD)" ] || fail "release did not name the deployed commit last: $out"

echo "release reports a refused registered key and still updates the dev backend:"
rm -f "$kmp_log"
post /test/new-store > /dev/null
run release "$backend"
[ $code = 3 ] && grep -q '^DRIFT: .*integration key.*dev-gateway.sh repair$' <<<"$out" || fail "release called a refused registered key healthy ($code): $out"
grep -q "^restarted " "$kmp_log" && [ "$(tail -1 <<<"$out")" = "dev backend updated to $(git -C "$backend" rev-parse HEAD)" ] ||
    fail "release held the dev backend back for a refused registered key: $out"
post /test/seed > /dev/null
run release "$backend"
[ $code = 0 ] && grep -qx 'registered gateway ok: "Home gateway"' <<<"$out" || fail "release did not recover with an accepted key ($code): $out"

echo "release refuses a backend clone behind origin/main:"
rm -f "$kmp_log"
behind=$tmp/behind
git clone -q "$tmp/backend-origin.git" "$behind" 2>/dev/null
cp -r "$backend/server" "$backend/scripts" "$behind"
git -C "$backend" commit -q --allow-empty -m newer && git -C "$backend" push -q origin HEAD:main
run release "$behind"
[ $code = 2 ] || fail "release of a clone behind main exited $code: $out"
grep -qF "1 commit(s) behind origin/main" <<<"$out" && grep -qF "git -C $behind merge --ff-only origin/main" <<<"$out" ||
    fail "release did not say how to fast-forward the clone: $out"
[ ! -s "$FAKE_LOG" ] && [ ! -e "$kmp_log" ] || fail "release of a clone behind main went on: $(cat "$FAKE_LOG")"
git -C "$behind" merge -q --ff-only origin/main
git -C "$behind" commit -q --allow-empty -m "ahead of main"
run release "$behind"
[ $code = 0 ] || fail "release of a clone ahead of main exited $code: $out"
git -C "$behind" remote set-url origin "$tmp/gone.git"
run release "$behind"
[ $code = 2 ] && [ ! -s "$FAKE_LOG" ] || fail "release went on without knowing origin/main ($code): $out"

echo "release steps for heavy.sh:"
[ "$(sort -u "$FAKE_PRIORITY" | paste -sd,)" = "contract 1,deploy 1" ] ||
    fail "the gateway build and the contract test ran as: $(sort "$FAKE_PRIORITY" | uniq -c)"
gate=$here/../backend-batch-gate.sh
grep -B99 'heavy.sh' "$gate" | grep -q '^export VIPTV_HEAVY_PRIORITY=1$' || fail "the backend gate's suite is no release step"

echo "backend gate releases the dev instance after each promotion:"
promotes=$(grep -c 'promote.sh" backend' "$gate")
released=$(grep -A1 'promote.sh" backend' "$gate" | grep -c release_dev)
[ "$promotes" -gt 0 ] && [ "$promotes" = "$released" ] ||
    fail "backend gate promotes $promotes times but releases the dev instance after $released"
grep -A3 'GATE_DRY_RUN' "$gate" | grep -q 'dev-gateway.sh" release' || fail "the backend gate's dry run skips the dev release"

echo "the backend gate names a held dev backend and a refused registration apart:"
mkdir -p "$tmp/ws/scripts/agents"
printf '#!/usr/bin/env bash\nexit "$FAKE_RELEASE"\n' > "$tmp/ws/scripts/agents/dev-gateway.sh"
chmod +x "$tmp/ws/scripts/agents/dev-gateway.sh"
sed -n '/^release_dev() {$/,/^}$/p' "$gate" > "$tmp/release-dev"
for expected in "0 0 " "1 6 DEV HELD 0123456: main promoted, dev not updated" "2 6 DEV HELD 0123456: main promoted, dev not updated" \
    "3 7 DEV GATEWAY 0123456: main promoted and dev updated, but the registered gateway is refused or unverified"; do
    read -r released code text <<<"$expected"
    out=$(FAKE_RELEASE=$released WS_ROOT=$tmp/ws sha=0123456789 wt=$tmp bash -c '. "$1"; release_dev' _ "$tmp/release-dev")
    [ "$? $out" = "$code $text" ] || fail "the gate answered a release that exited $released with: $out"
done

echo "release when main moves on during the build:"
rm -f "$kmp_log" "$tmp/moved"
commit "built during a main that moves" > /dev/null
FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
moved=$(git -C "$tmp/seed" rev-parse HEAD)
[ $code = 0 ] || fail "release while main moved on exited $code: $out"
grep -q "^restarted " "$kmp_log" || fail "release held the dev backend back for a main that moved on: $out"
[ "$(grep -c 'moved on' <<<"$out")" = 1 ] || fail "release did not say in one line that main moved on: $out"
grep -qE "gateway main moved on to ${moved:0:7} during the build" <<<"$out" || fail "release did not name the main that moved on: $out"
run sync
[ $code = 0 ] || fail "the sync after the release exited $code: $out"
[ "$(cat "$state/REVISION")" = "$moved" ] || fail "the sync after the release did not roll out ${moved:0:7}: $(cat "$state/REVISION")"

commit "main after the build" > /dev/null
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*main' <<<"$out" || fail "check hid a gateway behind main that moved on ($code): $out"
run sync
[ "$(cat "$state/REVISION")" = "$(git -C "$tmp/seed" rev-parse HEAD)" ] || fail "the next sync did not roll out the main that moved on"

pin "$side"
rm -f "$kmp_log" "$tmp/moved"
commit "a main without the pin" > /dev/null
FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*pinned' <<<"$out" || fail "a build-time main that lacks the backend's pin passed ($code): $out"
[ ! -e "$kmp_log" ] || fail "release updated the dev backend while main moved on without the pin"

pin "$(git -C "$tmp/seed" rev-parse HEAD)"
rm -f "$kmp_log" "$tmp/moved"
FAKE_CONTRACT_FAIL=1 FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*contract' <<<"$out" || fail "a failing contract test during a build passed ($code): $out"
[ ! -e "$kmp_log" ] || fail "release updated the dev backend after a failing contract test"

echo "the dev backend is built from the tested checkout:"
wtb=$tmp/backend-wt
git -C "$backend" worktree add -q --detach "$wtb" origin/main 2>/dev/null
cp -r "$backend/server" "$backend/scripts" "$wtb/"
printf 'tracked\n' > "$wtb/server/TRACKED"
git -c user.name=t -c user.email=t@example.invalid -C "$wtb" add server/TRACKED
git -c user.name=t -c user.email=t@example.invalid -C "$wtb" commit -q -m "tracked file"
git -C "$wtb" push -q origin HEAD:main
git -C "$backend" fetch -q origin main && git -C "$backend" merge -q --ff-only origin/main
pin "$c1"
cp "$backend/server/shared/NATIVE_CONTRACTS.json" "$wtb/server/shared/"
git init -q "$tmp/backend-seed"
git -C "$tmp/backend-seed" remote add origin "$tmp/backend-origin.git"
git -C "$tmp/backend-seed" fetch -q origin main
git -C "$tmp/backend-seed" checkout -q -B main FETCH_HEAD
# move_backend <message> [<clone>]: main moves while the contract test runs; the
# main clone follows it when named.
move_backend() {
    printf '#!/usr/bin/env bash\n[ ! -e %q ] || exit 0\n: > %q\ngit -c user.name=t -c user.email=t@example.invalid -C %q commit -q --allow-empty -m %q &&\ngit -C %q push -q origin HEAD:main\n%s\n' \
        "$tmp/backend-moved" "$tmp/backend-moved" "$tmp/backend-seed" "$1" "$tmp/backend-seed" \
        "$([ -n "${2:-}" ] && printf 'git -C %q fetch -q origin main && git -C %q merge -q --ff-only origin/main' "$2" "$2")" > "$tmp/move-backend"
    chmod +x "$tmp/move-backend"
}

rm -f "$kmp_log" "$tmp/backend-moved" "$tmp/contract-calls"
move_backend "merged during the contract test" "$backend"
tested=$(git -C "$wtb" rev-parse HEAD)
FAKE_MOVES_BACKEND=$tmp/move-backend run release "$wtb"
moved=$(git -C "$backend" rev-parse HEAD)
[ $code = 0 ] || fail "release of a worktree while main moved exited $code: $out"
[ "$moved" != "$tested" ] || fail "the fixture did not move main: $tested"
[ "$(grep -c "^restarted " "$kmp_log")" = 1 ] || fail "the dev backend was not restarted once: $(cat "$kmp_log" 2>/dev/null)"
grep -q "^kmp build backend KMP_BACKEND=$wtb$" "$kmp_log" ||
    fail "the build did not run from the tested worktree: $(cat "$kmp_log" 2>/dev/null)"
grep -q "^built $tested$" "$kmp_log" || fail "the tested commit was not what got built: $(cat "$kmp_log" 2>/dev/null)"
grep -q "^restarted $tested$" "$kmp_log" || fail "the tested commit was not what got restarted: $(cat "$kmp_log" 2>/dev/null)"
[ "$(tail -1 <<<"$out")" = "dev backend updated to $tested" ] || fail "release did not name the deployed commit last: $out"
grep -q "backend main has moved on to ${moved:0:7}" <<<"$out" || fail "release did not say main had moved on: $out"
[ "$(git -C "$backend" rev-parse HEAD)" = "$moved" ] || fail "the main backend clone was not fast-forwarded to $moved"
[ "$(git -C "$wtb" rev-parse HEAD)" = "$tested" ] || fail "the worktree moved"

echo "a clone ahead of main is what goes out:"
rm -f "$kmp_log" "$tmp/backend-moved"
git -C "$wtb" fetch -q origin main && git -C "$wtb" checkout -q --detach origin/main
git -c user.name=t -c user.email=t@example.invalid -C "$wtb" commit -q --allow-empty -m "edge ahead of main"
ahead=$(git -C "$wtb" rev-parse HEAD)
main=$(git -C "$backend" rev-parse HEAD)
[ "$ahead" != "$main" ] || fail "the worktree is not ahead of the main clone"
run release "$wtb"
[ $code = 0 ] || fail "release of a worktree ahead of main exited $code: $out"
grep -q "^built $ahead$" "$kmp_log" || fail "the worktree's commit was not what got built: $(cat "$kmp_log" 2>/dev/null)"
[ "$(tail -1 <<<"$out")" = "dev backend updated to $ahead" ] || fail "release did not name the deployed commit: $out"
[ "$(git -C "$backend" rev-parse HEAD)" = "$main" ] || fail "the main clone moved to something other than main"
grep -q "backend main has moved on" <<<"$out" && fail "release called main moved on when it was behind: $out"

echo "a build failure leaves the dev backend alone:"
rm -f "$kmp_log" "$tmp/backend-moved"
FAKE_BUILD_FAIL=1 run release "$wtb"
[ $code = 1 ] || fail "release with a failing build exited $code: $out"
grep -q "dev backend build failed for ${ahead:0:7}" <<<"$out" || fail "release did not report the failed build: $out"
grep -q "^backup update" "$kmp_log" && fail "the database was backed up after a failed build: $(cat "$kmp_log")"
grep -q "^restarted " "$kmp_log" && fail "the dev backend was restarted after a failed build: $(cat "$kmp_log")"
grep -q "^dev backend updated" <<<"$out" && fail "release named a deployed commit after a failed build: $out"

echo "a deployed revision that is not the tested one is an error:"
rm -f "$kmp_log" "$tmp/backend-moved"
FAKE_REVISION=$main run release "$wtb"
[ $code = 1 ] || fail "release whose deployed revision differs exited $code: $out"
grep -q "what went out is $main, not the tested ${ahead:0:7}" <<<"$out" || fail "release did not report the wrong revision: $out"
grep -q "^dev backend updated" <<<"$out" && fail "release named a deployed commit that was not the tested one: $out"

echo "a checkout that moved during the contract test is refused:"
rm -f "$kmp_log" "$tmp/backend-moved"
printf '#!/usr/bin/env bash\n[ ! -e %q ] || exit 0\n: > %q\ngit -c user.name=t -c user.email=t@example.invalid -C %q commit -q --allow-empty -m "worktree moved"\n' \
    "$tmp/backend-moved" "$tmp/backend-moved" "$wtb" > "$tmp/move-worktree"
chmod +x "$tmp/move-worktree"
FAKE_MOVES_BACKEND=$tmp/move-worktree run release "$wtb"
[ $code = 2 ] || fail "release of a checkout that moved exited $code: $out"
grep -q "moved to .* during the contract test; not deploying it" <<<"$out" || fail "release did not say the checkout moved: $out"
[ ! -s "$kmp_log" ] || fail "release built a checkout that had moved: $(cat "$kmp_log")"

echo "a checkout with changed tracked files is refused:"
rm -f "$kmp_log" "$tmp/backend-moved"
printf 'changed\n' >> "$wtb/server/TRACKED"
run release "$wtb"
[ $code = 2 ] || fail "release of a dirty checkout exited $code: $out"
grep -q "has changes to tracked files; refusing to build it" <<<"$out" || fail "release did not report the dirty tree: $out"
[ ! -s "$kmp_log" ] || fail "release built a dirty checkout: $(cat "$kmp_log")"
git -C "$wtb" checkout -q -- server/TRACKED

[ "$failures" = 0 ] || exit 1
echo "dev-gateway: ok"
