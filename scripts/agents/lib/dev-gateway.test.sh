#!/usr/bin/env bash
# Checks dev-gateway.sh against scratch git repos, a fake k8s-dev.sh and a fake
# docker: sync rolls out only when playback-gateway main is ahead of the
# deployed revision, starts a stopped gateway, keeps the old revision when a deploy fails and
# retries it on the next sync, and never moves anything in a dry run; check refuses a gateway behind main or behind the
# backend's pin and runs the backend's contract test on the deployed image, on
# podman by default; release refuses a backend clone behind origin/main and
# updates the dev backend only after a passing check, and does so when main moved
# on during the build while the rolled-out gateway still fits the backend's pin
# and contract test; and the backend
# gate releases the dev instance after every promotion. What they build and test
# goes first in heavy.sh.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../dev-gateway.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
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
echo API_KEY=x > "$state/env"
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
cat > "$tmp/update" <<EOF
#!/usr/bin/env bash
case "\${1:-update}" in
    update)
        echo "updated \$(git -C "$backend" rev-parse --short HEAD)" >> "$tmp/update.log"
        git -C "$backend" fetch -q origin main && git -C "$backend" merge -q --ff-only origin/main >> "$tmp/update.log" 2>&1
        echo "built \$(git -C "$backend" rev-parse HEAD)" >> "$tmp/update.log"
        timeout 10 "$script" sync >> "$tmp/update.log" 2>&1 || echo "nested sync failed" >> "$tmp/update.log" ;;
    build) echo "building \$(git -C "$backend" rev-parse HEAD)" >> "$tmp/update.log" ;;
    restart) echo "restarting \$(git -C "$backend" rev-parse HEAD)" >> "$tmp/update.log" ;;
    backup) echo "backup \$2 at \$(git -C "$backend" rev-parse HEAD)" >> "$tmp/update.log" ;;
esac
EOF
chmod +x "$tmp/update"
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
    DEV_GATEWAY_K8S=$tmp/bin/k8s DEV_GATEWAY_DOCKER=$tmp/bin/docker DEV_BACKEND_UPDATE=$tmp/update FAKE_BACKEND=$backend FAKE_CONTRACT_CALLS=$tmp/contract-calls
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
GATE_DRY_RUN=1 run check "$backend"
grep -q contract "$FAKE_LOG" && fail "a dry-run check ran the contract test"
pin "$side"
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*pinned' <<<"$out" || fail "a gateway without the backend's pin passed ($code): $out"
pin "$c1"
FAKE_CONTRACT_FAIL=1 run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*contract' <<<"$out" || fail "a failing contract test passed the check ($code): $out"

echo "release:"
rm -f "$tmp/update.log"
FAKE_CONTRACT_FAIL=1 run release "$backend"
[ $code = 1 ] || fail "release with a failing check exited $code: $out"
[ ! -e "$tmp/update.log" ] || fail "release updated the dev backend after a failing check"
GATE_DRY_RUN=1 run release "$backend"
[ ! -e "$tmp/update.log" ] || fail "a dry-run release updated the dev backend"
run release "$backend"
[ $code = 0 ] || fail "release exited $code: $out"
grep -q updated "$tmp/update.log" || fail "release did not update the dev backend: $out"
grep -q 'gateway current' "$tmp/update.log" || fail "the dev backend update could not sync the gateway: $(cat "$tmp/update.log")"

echo "release refuses a backend clone behind origin/main:"
rm -f "$tmp/update.log"
behind=$tmp/behind
git clone -q "$tmp/backend-origin.git" "$behind" 2>/dev/null
cp -r "$backend/server" "$backend/scripts" "$behind"
git -C "$backend" commit -q --allow-empty -m newer && git -C "$backend" push -q origin HEAD:main
run release "$behind"
[ $code = 2 ] || fail "release of a clone behind main exited $code: $out"
grep -qF "1 commit(s) behind origin/main" <<<"$out" && grep -qF "git -C $behind merge --ff-only origin/main" <<<"$out" ||
    fail "release did not say how to fast-forward the clone: $out"
[ ! -s "$FAKE_LOG" ] && [ ! -e "$tmp/update.log" ] || fail "release of a clone behind main went on: $(cat "$FAKE_LOG")"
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

echo "release when main moves on during the build:"
rm -f "$tmp/update.log" "$tmp/moved"
commit "built during a main that moves" > /dev/null
FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
moved=$(git -C "$tmp/seed" rev-parse HEAD)
[ $code = 0 ] || fail "release while main moved on exited $code: $out"
grep -q updated "$tmp/update.log" || fail "release held the dev backend back for a main that moved on: $out"
[ "$(grep -c 'moved on' <<<"$out")" = 1 ] || fail "release did not say in one line that main moved on: $out"
grep -qE "gateway main moved on to ${moved:0:7} during the build" <<<"$out" || fail "release did not name the main that moved on: $out"
[ "$(cat "$state/REVISION")" = "$moved" ] || fail "the sync after the release did not roll out ${moved:0:7}: $(cat "$state/REVISION")"

commit "main after the build" > /dev/null
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*main' <<<"$out" || fail "check hid a gateway behind main that moved on ($code): $out"
run sync
[ "$(cat "$state/REVISION")" = "$(git -C "$tmp/seed" rev-parse HEAD)" ] || fail "the next sync did not roll out the main that moved on"

pin "$side"
rm -f "$tmp/update.log" "$tmp/moved"
commit "a main without the pin" > /dev/null
FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*pinned' <<<"$out" || fail "a build-time main that lacks the backend's pin passed ($code): $out"
[ ! -e "$tmp/update.log" ] || fail "release updated the dev backend while main moved on without the pin"

pin "$(git -C "$tmp/seed" rev-parse HEAD)"
rm -f "$tmp/update.log" "$tmp/moved"
FAKE_CONTRACT_FAIL=1 FAKE_MOVES_MAIN=$tmp/move-main run release "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*contract' <<<"$out" || fail "a failing contract test during a build passed ($code): $out"
[ ! -e "$tmp/update.log" ] || fail "release updated the dev backend after a failing contract test"

echo "the commit that goes out is the commit the contract test saw:"
git clone -q "$tmp/backend-origin.git" "$tmp/backend-seed" 2>/dev/null
git -C "$backend" fetch -q origin main && git -C "$backend" merge -q --ff-only origin/main
pin "$c1"
# move_backend <message>: a backend main commit appears while the contract test runs.
move_backend() {
    printf '#!/usr/bin/env bash\n[ ! -e %q ] || exit 0\n: > %q\ngit -c user.name=t -c user.email=t@example.invalid -C %q commit -q --allow-empty -m %q &&\n    git -C %q push -q origin HEAD:main\n' \
        "$tmp/backend-moved" "$tmp/backend-moved" "$tmp/backend-seed" "$1" "$tmp/backend-seed" > "$tmp/move-backend"
    chmod +x "$tmp/move-backend"
}

rm -f "$tmp/update.log" "$tmp/backend-moved" "$tmp/contract-calls"
move_backend "merged during the contract test"
tested=$(git -C "$backend" rev-parse HEAD)
FAKE_MOVES_BACKEND=$tmp/move-backend run release "$backend"
moved=$(git -C "$tmp/backend-seed" rev-parse HEAD)
[ $code = 0 ] || fail "release with a backend main that moved exited $code: $out"
[ "$(grep -c '^contract' "$FAKE_LOG")" = 2 ] || fail "the contract test ran $(grep -c '^contract' "$FAKE_LOG") times, expected twice: $(cat "$FAKE_LOG")"
grep -qE "backend main moved to ${moved:0:7} during the contract test of ${tested:0:7}" <<<"$out" ||
    fail "release did not say which commit went out untested: $out"
grep -q "dev backend updated to $moved" <<<"$out" || fail "release did not name the deployed commit: $out"
[ "$(git -C "$backend" rev-parse HEAD)" = "$moved" ] || fail "the clone is not at main's $moved"

rm -f "$tmp/update.log" "$tmp/backend-moved" "$tmp/contract-calls"
move_backend "merged during the second contract test"
second=$(git -C "$backend" rev-parse HEAD)
FAKE_MOVES_BACKEND=$tmp/move-backend FAKE_CONTRACT_FAIL_SECOND=1 run release "$backend"
third=$(git -C "$tmp/backend-seed" rev-parse HEAD)
[ $code = 1 ] || fail "release whose tested commit failed the contract test exited $code: $out"
grep -qE "dev backend ${third:0:7} failed the gateway contract test; putting the tested ${second:0:7} back" <<<"$out" ||
    fail "release did not put the tested commit back: $out"
grep -q "dev backend updated to $second" <<<"$out" || fail "release did not name the commit it put back: $out"
grep -q "^building $second$" "$tmp/update.log" || fail "the tested commit was not built: $(cat "$tmp/update.log")"
grep -q "^restarting $second$" "$tmp/update.log" || fail "the tested commit was not restarted: $(cat "$tmp/update.log")"
grep -q "^backup release-${second:0:7} at $second$" "$tmp/update.log" || fail "the tested commit was not backed up first: $(cat "$tmp/update.log")"
[ "$(git -C "$backend" rev-parse HEAD)" = "$third" ] || fail "the clone was left at $(git -C "$backend" rev-parse HEAD), not main's $third"

[ "$failures" = 0 ] || exit 1
echo "dev-gateway: ok"
