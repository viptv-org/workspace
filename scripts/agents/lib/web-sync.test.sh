#!/usr/bin/env bash
# Checks web-sync.sh against scratch app repositories and a fake kmp.sh: it
# builds the dev web app from the latest good/* tag, never from untested main;
# keeps a web app the gate built from a newer commit; leaves the main app clone untouched; skips when the web app already carries
# that revision; skips while the gate holds the web build lock; leaves the
# staged revision alone when a build fails or no good tag exists; and the app
# gate takes the same lock around its web build.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../web-sync.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
git() { command git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

origin=$tmp/origin.git
seed=$tmp/seed
app=$tmp/app
state=$tmp/state
wt=$tmp/worktree/app
mkdir -p "$tmp/bin" "$state/logs" "$state/web"
git init -q --bare "$origin"
git clone -q "$origin" "$seed" 2>/dev/null
commit() { git -C "$seed" commit -q --allow-empty -m "$1" && git -C "$seed" push -q origin HEAD:main && git -C "$seed" rev-parse HEAD; }
c1=$(commit c1)
c2=$(commit c2)
c3=$(commit c3)
git clone -q "$origin" "$app" 2>/dev/null
git -C "$seed" tag -a good/2026-12-15-99 -m old "$c1"
git -C "$seed" tag -a good/2026-12-16-9 -m nine "$c1"
git -C "$seed" tag -a good/2026-12-16-10 -m ten "$c2"
git -C "$seed" push -q origin --tags

cat > "$tmp/config.env" <<EOF
KMP_STATE=$state
KMP_APP=$app
KMP_HOSTNAME=kmp.test.invalid
KMP_GATEWAY_HOSTNAME=gw.test.invalid
EOF
cat > "$tmp/kmp.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$DIR/config.env"
echo "kmp build web app=$KMP_APP state=$KMP_STATE" >> "$FAKE_LOG"
[ -z "${FAKE_BUILD_FAIL:-}" ] || { echo "build failed" >&2; exit 1; }
rev=$(git -C "$KMP_APP" rev-parse HEAD)
rm -rf "$KMP_STATE/web"
mkdir -p "$KMP_STATE/web"
printf '%s\n' "$rev" > "$KMP_STATE/web/REVISION"
EOF
cat > "$tmp/bin/heavy" <<'EOF'
#!/usr/bin/env bash
echo "heavy priority=${VIPTV_HEAVY_PRIORITY:-none} $*" >> "$FAKE_LOG"
exec "$@"
EOF
chmod +x "$tmp/kmp.sh" "$tmp/bin/heavy"

unset VIPTV_HEAVY_PRIORITY
export FAKE_LOG=$tmp/build.log WEB_SYNC_APP=$app WEB_SYNC_STATE=$state WEB_SYNC_WORKTREE=$wt \
    WEB_SYNC_KMP=$tmp/kmp.sh WEB_SYNC_KMP_CONFIG=$tmp/config.env WEB_SYNC_HEAVY=$tmp/bin/heavy
run() { : > "$FAKE_LOG"; out=$(timeout 30 "$script" "$@" 2>&1); code=$?; }
main_head() { git -C "$app" rev-parse HEAD; }
main_status() { git -C "$app" status --porcelain --untracked-files=no; }
main_branch() { git -C "$app" symbolic-ref --short HEAD; }

echo "builds the latest good tag, not untested main:"
run
[ $code = 0 ] || fail "web-sync exited $code: $out"
[ "$(cat "$state/web/REVISION" 2>/dev/null)" = "$c2" ] ||
    fail "web REVISION is $(cat "$state/web/REVISION" 2>/dev/null), expected the latest good tag $c2 (main is $c3)"
[ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$c2" ] ||
    fail "the web worktree is at $(git -C "$wt" rev-parse HEAD 2>/dev/null), expected $c2"
grep -q "kmp build web app=$wt " "$FAKE_LOG" || fail "kmp.sh did not build from the web worktree: $(cat "$FAKE_LOG")"
grep -q "^heavy priority=1 " "$FAKE_LOG" || fail "the web build is no release step for heavy.sh: $(cat "$FAKE_LOG")"
grep -q "app=$app " "$FAKE_LOG" && fail "kmp.sh built from the main app clone: $(cat "$FAKE_LOG")"
[ "$(main_head)" = "$c3" ] && [ "$(main_branch)" = main ] && [ -z "$(main_status)" ] ||
    fail "web-sync changed the main app clone (head $(main_head), branch $(main_branch))"

echo "with a fast disk the web worktree goes on it behind a symlink:"
mkdir -p "$tmp/fast"
printf 'old\n' > "$state/web/REVISION"
: > "$FAKE_LOG"
env -u WEB_SYNC_WORKTREE VIPTV_FAST_DISK=$tmp/fast VIPTV_BACKEND_WT_ROOT=$tmp/tmpwt \
    timeout 30 "$script" > "$tmp/out" 2>&1; code=$?
[ $code = 0 ] || fail "web-sync with a fast disk exited $code: $(cat "$tmp/out")"
[ -e "$tmp/fast/worktrees/web-sync/app/.git" ] || fail "the web worktree is not on the fast disk"
[ -L "$tmp/tmpwt/web-sync" ] || fail "the documented web-sync parent is not a symlink"
[ "$(readlink -f "$tmp/tmpwt/web-sync")" = "$tmp/fast/worktrees/web-sync" ] || fail "the web-sync symlink points elsewhere"
grep -q "kmp build web app=$tmp/fast/worktrees/web-sync/app " "$FAKE_LOG" ||
    fail "kmp.sh did not build from the fast-disk web worktree: $(cat "$FAKE_LOG")"

printf 'old\n' > "$state/web/REVISION"
: > "$FAKE_LOG"
env WEB_SYNC_WORKTREE=$tmp/explicit/app VIPTV_FAST_DISK=$tmp/fast VIPTV_BACKEND_WT_ROOT=$tmp/tmpwt \
    timeout 30 "$script" > "$tmp/out" 2>&1; code=$?
[ $code = 0 ] || fail "web-sync with an explicit worktree exited $code: $(cat "$tmp/out")"
[ -e "$tmp/explicit/app/.git" ] || fail "the explicit worktree was not used"
grep -q "kmp build web app=$tmp/explicit/app " "$FAKE_LOG" ||
    fail "kmp.sh did not build from the explicit worktree: $(cat "$FAKE_LOG")"

echo "skips when the web app already carries the latest good tag:"
run
[ $code = 0 ] || fail "web-sync exited $code: $out"
grep -q "kmp build web" "$FAKE_LOG" && fail "web-sync rebuilt a current web app: $(cat "$FAKE_LOG")"
grep -qi 'current' <<<"$out" || fail "web-sync did not report the current revision: $out"

echo "keeps a web app the gate built from a commit newer than the tag:"
printf '%s\n' "$c3" > "$state/web/REVISION"
run
[ $code = 0 ] || fail "web-sync exited $code: $out"
grep -q "kmp build web" "$FAKE_LOG" && fail "web-sync put $c2 over the newer $c3: $(cat "$FAKE_LOG")"
[ "$(cat "$state/web/REVISION")" = "$c3" ] || fail "web-sync moved the web app back to $(cat "$state/web/REVISION")"
printf '%s\n' "$c1" > "$state/web/REVISION"
run
[ "$(cat "$state/web/REVISION")" = "$c2" ] || fail "web-sync left the older $c1 in place of $c2"

echo "skips while the gate holds the web build lock:"
printf 'old\n' > "$state/web/REVISION"
( exec 7>>"$state/.web-build.lock"; flock 7; sleep 2 ) &
holder=$!
sleep 0.3
run
[ $code = 0 ] || fail "a locked web-sync exited $code: $out"
grep -q "kmp build web" "$FAKE_LOG" && fail "web-sync built while the web build lock was held: $(cat "$FAKE_LOG")"
grep -q old "$state/web/REVISION" || fail "web-sync replaced the revision while locked"
wait "$holder"

echo "a good tag moved upstream does not stop the sync:"
git -C "$seed" tag -f -a good/2026-12-16-9 -m moved "$c3" >/dev/null
git -C "$seed" push -q -f origin refs/tags/good/2026-12-16-9
printf 'old\n' > "$state/web/REVISION"
run
[ $code = 0 ] || fail "a moved upstream tag made web-sync exit $code: $out"
[ "$(cat "$state/web/REVISION")" = "$c2" ] || fail "after a moved tag web REVISION is $(cat "$state/web/REVISION"), expected $c2"
printf 'old\n' > "$state/web/REVISION"

echo "a failed build keeps the previous revision:"
FAKE_BUILD_FAIL=1 run
[ $code = 1 ] || fail "a failed build exited $code: $out"
[ "$(cat "$state/web/REVISION")" = old ] || fail "a failed build changed the web revision to $(cat "$state/web/REVISION")"
grep -q "kmp build web" "$FAKE_LOG" || fail "the failed build never reached kmp.sh"

echo "without a good tag the web app is left alone:"
git -C "$seed" push -q origin --delete refs/tags/good/2026-12-15-99 refs/tags/good/2026-12-16-9 refs/tags/good/2026-12-16-10
for tag in good/2026-12-15-99 good/2026-12-16-9 good/2026-12-16-10; do git -C "$app" tag -d "$tag" >/dev/null 2>&1 || true; done
run
[ $code = 0 ] || fail "web-sync without tags exited $code: $out"
grep -q "kmp build web" "$FAKE_LOG" && fail "web-sync built untested main without a good tag: $(cat "$FAKE_LOG")"
[ "$(cat "$state/web/REVISION")" = old ] || fail "web-sync changed the revision without a good tag"

echo "the app gate shares the web build lock:"
gate=$here/../app-batch-gate.sh
grep -q '\.web-build\.lock' "$gate" || fail "app-batch-gate.sh does not take the web build lock"
grep -q 'flock' "$gate" || fail "app-batch-gate.sh does not lock its web build"

[ "$failures" = 0 ] || exit 1
echo "web-sync: ok"
