#!/usr/bin/env bash
# Batch gate for viptv-org/backend (/work step 5). PRs merge unbuilt into edge;
# this gates edge's head commit in its own worktree (the main clone stays on
# main for the dev instance). The checks are GitHub Actions' "backend checks"
# run on that exact SHA: red -> RED; still running -> wait (lib/gate-ci.sh);
# cancelled with a newer edge commit -> move to it and wait for its run (up to
# GATE_CI_MOVES, default 2); no result -> run them here. Green -> promote edge
# to main (fast-forward, closing the promoted PRs' issues). Red -> main is
# untouched.
# Logs go to a per-run directory, printed as "logs <dir>"; a second backend gate
# refuses while one runs. After a promotion, dev-gateway.sh release brings the
# dev gateway to playback-gateway main, checks it against the promoted backend
# and only then updates the dev backend; if that fails main stays promoted and
# the gate exits 6, or 7 when the dev backend was updated but the dev gateway does
# not take the key registered for it. GATE_DRY_RUN=1 prints the SHA, the CI verdict
# and what the dev release would do, without waiting, and stops. GATE_WORKTREE
# overrides the gate's worktree.
set -o pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/worktree-disk.sh"
. "$here/lib/gate-run.sh"
. "$here/lib/gate-ci.sh"
gate_ci_covered() { gate_covers backend "$1"; }
branch=${GATE_BRANCH:-edge}
if [ -n "${GATE_WORKTREE:-}" ]; then wt=$GATE_WORKTREE
else
    # outside the workspace: Zeron port probes break backend tests there
    wt=$(shared_worktree_path gate-backend backend) || exit 2
fi
gate_lock backend || exit
export VIPTV_HEAVY_PRIORITY=1
release_dev() {
    "$WS_ROOT/scripts/agents/dev-gateway.sh" release "$wt" 8>&-
    case $? in
        0) exit 0 ;;
        3) echo "DEV GATEWAY ${sha:0:7}: main promoted and dev updated, but the registered gateway is refused or unverified"; exit 7 ;;
        *) echo "DEV HELD ${sha:0:7}: main promoted, dev not updated"; exit 6 ;;
    esac
}
cd "$ORG_ROOT/backend" && git_net fetch -q origin || exit 2
if [ -d "$wt" ]; then git -C "$wt" checkout -q --detach "origin/$branch" || exit 2
else mkdir -p "$(dirname "$wt")" && git worktree add -q --detach "$wt" "origin/$branch" || exit 2; fi
cd "$wt"; sha=$(git rev-parse HEAD); rev=${sha:0:7}
if [ -n "${GATE_DRY_RUN:-}" ]; then
    GATE_CI_WAIT=0 gate_ci viptv-org/backend "backend checks" "$sha" "$wt"
    echo "dry run: would gate $branch $sha in $wt (CI backend checks: $GATE_CI $GATE_CI_URL)"
    "$WS_ROOT/scripts/agents/dev-gateway.sh" release "$wt"
    exit 0
fi
gate_ci_follow viptv-org/backend "$branch" "$sha" "$wt" "backend checks" || exit 2
sha=$GATE_CI_SHA
rev=${sha:0:7}
case $GATE_CI in
    failure) echo "RED $rev: backend checks failed on CI ($GATE_CI_URL)"; exit 1 ;;
    pending) echo "gate backend $branch $rev: backend checks still running on CI ($GATE_CI_URL); main untouched, rerun the gate once it finishes"; exit 5 ;;
    success)
        echo "GREEN $rev: backend checks green on CI ($GATE_CI_URL)"
        "$WS_ROOT/scripts/agents/promote.sh" backend "$sha" || { echo "Promote failed: main not moved"; exit 3; }
        release_dev ;;
esac
gate_logs backend "$sha" || exit 2
run=$GATE_LOG_DIR
"$WS_ROOT/scripts/agents/lib/prune-targets.sh" || true
"$WS_ROOT/scripts/agents/lib/prune-tmp.sh" || true
export RUSTUP_TOOLCHAIN=1.98 CARGO_TARGET_DIR=/srv/fast/rust-target-backend-gate
echo "gate backend $branch $rev: cargo test + live-runtime tests + engine sync check"
python3 scripts/sync-engine.py check > "$run/sync.log" 2>&1 || { echo "RED $rev: engine snapshot check failed (see $run/sync.log)"; exit 1; }
"$WS_ROOT/scripts/agents/heavy.sh" bash -c 'cargo test --manifest-path server/Cargo.toml && cargo test --manifest-path server/Cargo.toml --features live-runtime' > "$run/test.log" 2>&1
code=$?
grep -E '^test result:' "$run/test.log" | awk '{p+=$4; f+=$6} END {print "passed=" p " failed=" f}'
[ $code = 0 ] || { echo "RED $rev: cargo test or live-runtime tests failed (see $run/test.log)"; grep -E '^test .* FAILED|^error' "$run/test.log" | head -10; exit 1; }
echo "GREEN $rev"
"$WS_ROOT/scripts/agents/promote.sh" backend "$sha" || { echo "Promote failed: main not moved"; exit 3; }
release_dev
