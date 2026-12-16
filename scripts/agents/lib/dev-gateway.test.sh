#!/usr/bin/env bash
# Checks dev-gateway.sh against scratch git repos and a fake docker: sync
# rebuilds only when playback-gateway main is ahead of the deployed revision,
# starts a stopped gateway, keeps the old revision when a build fails and never
# moves anything in a dry run; check refuses a gateway behind main or behind the
# backend's pin and runs the backend's contract test on the deployed image;
# release updates the dev backend only after a passing check; and the backend
# gate releases the dev instance after every promotion.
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
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
case "$*" in
    *"status=running"*) [ "${FAKE_RUNNING:-1}" = 1 ] && echo running-id ;;
    "ps -a -q"*) echo container-id ;;
    "inspect -f"*) echo sha256:0123456789abcdef0123 ;;
    compose*--build*) [ -z "${FAKE_BUILD_FAIL:-}" ] ;;
    contract*) [ -z "${FAKE_CONTRACT_FAIL:-}" ] ;;
esac
EOF
chmod +x "$tmp/bin/docker"

backend=$tmp/backend
mkdir -p "$backend/server/shared" "$backend/scripts"
git init -q "$backend" && git -C "$backend" commit -q --allow-empty -m b
pin() { printf '{"playback-gateway":{"revision":"%s"}}\n' "$1" > "$backend/server/shared/NATIVE_CONTRACTS.json"; }
pin "$c1"
printf '#!/usr/bin/env bash\ndocker contract "$1"\n' > "$backend/scripts/check-gateway-container.sh"
cat > "$tmp/update" <<EOF
#!/usr/bin/env bash
echo updated >> "$tmp/update.log"
timeout 10 "$script" sync >> "$tmp/update.log" 2>&1 || echo "nested sync failed" >> "$tmp/update.log"
EOF
chmod +x "$tmp/update"

export FAKE_LOG=$tmp/docker.log VIPTV_HEAVY_SLOT=test DEV_GATEWAY_CHECKOUT=$tmp/gateway DEV_GATEWAY_STATE=$state \
    DEV_GATEWAY_DOCKER=$tmp/bin/docker DEV_BACKEND_UPDATE=$tmp/update
run() { : > "$FAKE_LOG"; out=$(timeout 30 "$script" "$@" 2>&1); code=$?; }
head_of() { git -C "$tmp/gateway" rev-parse HEAD; }

echo "dry run with an unknown deployed revision:"
GATE_DRY_RUN=1 run sync
[ $code = 0 ] || fail "dry-run sync exited $code: $out"
grep -q 'would fast-forward' <<<"$out" || fail "dry-run sync did not say what it would do: $out"
[ "$(head_of)" = "$c1" ] || fail "dry-run sync moved the gateway clone"
[ ! -s "$FAKE_LOG" ] || fail "dry-run sync called docker: $(cat "$FAKE_LOG")"
[ ! -e "$state/REVISION" ] || fail "dry-run sync wrote a revision"

echo "sync builds when main is ahead:"
run sync
[ $code = 0 ] || fail "sync exited $code: $out"
[ "$(head_of)" = "$c2" ] || fail "sync did not fast-forward the clone to main"
grep -q 'up -d --build' "$FAKE_LOG" || fail "sync did not rebuild: $(cat "$FAKE_LOG")"
[ "$(cat "$state/REVISION")" = "$c2" ] || fail "sync did not record the deployed revision"
grep -q "^update --restart unless-stopped container-id$" "$FAKE_LOG" || fail "a rebuilt gateway kept restart policy no: $(cat "$FAKE_LOG")"

echo "sync when current:"
run sync
grep -q "gateway current" <<<"$out" || fail "a current gateway was not reported current: $out"
grep -q "^compose" "$FAKE_LOG" && fail "a current running gateway was rebuilt or restarted: $(cat "$FAKE_LOG")"

echo "sync when current but stopped:"
FAKE_RUNNING=0 run sync
grep -q "^compose .* up -d$" "$FAKE_LOG" || fail "a stopped gateway was not started: $(cat "$FAKE_LOG")"
grep -q -- '--build' "$FAKE_LOG" && fail "starting a stopped current gateway rebuilt it"
grep -q "^update --restart unless-stopped container-id$" "$FAKE_LOG" || fail "a restarted gateway kept restart policy no: $(cat "$FAKE_LOG")"

echo "a failed build keeps the deployed revision:"
c3=$(commit c3)
FAKE_BUILD_FAIL=1 run sync
[ $code = 1 ] || fail "a failed build exited $code: $out"
[ "$(cat "$state/REVISION")" = "$c2" ] || fail "a failed build recorded $(cat "$state/REVISION")"

echo "check:"
run check "$backend"
[ $code = 1 ] && grep -q 'DRIFT.*main' <<<"$out" || fail "a gateway behind main passed the check ($code): $out"
run sync
[ "$(cat "$state/REVISION")" = "$c3" ] || fail "the retried sync did not deploy main"
run check "$backend"
[ $code = 0 ] || fail "a current gateway failed the check ($code): $out"
grep -q '^contract sha256:0123456789abcdef0123$' "$FAKE_LOG" ||
    fail "the contract test did not run on the deployed image through docker: $(cat "$FAKE_LOG")"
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

echo "backend gate releases the dev instance after each promotion:"
gate=$here/../backend-batch-gate.sh
promotes=$(grep -c 'promote.sh" backend' "$gate")
released=$(grep -A1 'promote.sh" backend' "$gate" | grep -c release_dev)
[ "$promotes" -gt 0 ] && [ "$promotes" = "$released" ] ||
    fail "backend gate promotes $promotes times but releases the dev instance after $released"
grep -A3 'GATE_DRY_RUN' "$gate" | grep -q 'dev-gateway.sh" release' || fail "the backend gate's dry run skips the dev release"

[ "$failures" = 0 ] || exit 1
echo "dev-gateway: ok"
