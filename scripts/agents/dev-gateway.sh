#!/usr/bin/env bash
# Keep the dev playback gateway on playback-gateway main and prove the backend
# can talk to it before the dev backend is redeployed.
#
#   dev-gateway.sh sync                 fast-forward the gateway clone and roll the
#                                       dev gateway (k3s namespace viptv) out when
#                                       origin/main is ahead of the deployed
#                                       revision; apply the namespace if it is down
#   dev-gateway.sh check <backend-dir>  deployed gateway == gateway origin/main,
#                                       contains the backend's pinned gateway
#                                       revision, and passes the backend's
#                                       isolated gateway contract test, run on
#                                       the dev images' builder (rootless podman)
#   dev-gateway.sh release <backend-dir>  sync, then update the dev backend when
#                                       the rolled-out gateway contains the
#                                       backend's pinned gateway revision and
#                                       passes that contract test; a main that
#                                       moved on during the build is reported and
#                                       waits for the next sync or gate; refuses a
#                                       <backend-dir> behind origin/main. The
#                                       update builds whatever the backend's main
#                                       is by then, so a commit it moved to is
#                                       tested again, and when that fails the
#                                       tested commit is put back: the last line
#                                       names the deployed commit.
#
# Exit: 0 ok, 1 build or check failed, 2 setup problem.
# GATE_DRY_RUN=1 fetches and compares but never moves the clone, builds, rolls
# out or tests an image, and never touches the dev backend.
#
# Overrides: DEV_GATEWAY_CHECKOUT (default <org>/playback-gateway),
# DEV_GATEWAY_STATE (gateway env file `env`, REVISION, logs; default
# ~/.local/state/viptv-gateway), DEV_GATEWAY_K8S (default k8s-dev.sh next to
# this script), DEV_GATEWAY_DOCKER (the contract test's docker command, default
# lib/docker-on-podman.sh, which says where its images go), DEV_BACKEND_UPDATE
# (default "<org>/.kmp-dev/kmp.sh update backend").
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/git-net.sh"
checkout=${DEV_GATEWAY_CHECKOUT:-$ORG_ROOT/playback-gateway}
state=${DEV_GATEWAY_STATE:-$HOME/.local/state/viptv-gateway}
read -ra k8s <<<"${DEV_GATEWAY_K8S:-$here/k8s-dev.sh}"
read -ra docker <<<"${DEV_GATEWAY_DOCKER:-$here/lib/docker-on-podman.sh}"
dry=${GATE_DRY_RUN:-}
export VIPTV_HEAVY_PRIORITY=1

deployed() { cat "$state/REVISION" 2>/dev/null; }
short() { if [ -n "$1" ]; then echo "${1:0:7}"; else echo unknown; fi; }
running() { "${k8s[@]}" ready gateway >/dev/null 2>&1; }
fetch_main() {
    git_net -C "$checkout" fetch -q origin main || { echo "gateway: fetch failed in $checkout" >&2; return 2; }
    git -C "$checkout" rev-parse origin/main
}

cmd_sync() {
    local want have
    want=$(fetch_main) || return 2
    have=$(deployed)
    if [ -n "$have" ] && git -C "$checkout" merge-base --is-ancestor "$want" "$have" 2>/dev/null; then
        running && { echo "gateway current ${have:0:7}"; return 0; }
        [ -n "$dry" ] && { echo "dry run: gateway ${have:0:7} is current but stopped; would start it"; return 0; }
        [ -r "$state/env" ] || { echo "gateway: no env file at $state/env" >&2; return 2; }
        "${k8s[@]}" apply > "$state/up.log" 2>&1 && "${k8s[@]}" restart gateway >> "$state/up.log" 2>&1 ||
            { echo "gateway: start failed (see $state/up.log)"; return 1; }
        echo "gateway started ${have:0:7}"
        return 0
    fi
    if [ -n "$dry" ]; then
        echo "dry run: would fast-forward playback-gateway to ${want:0:7} and rebuild the dev gateway (deployed $(short "$have"))"
        return 0
    fi
    [ -r "$state/env" ] || { echo "gateway: no env file at $state/env" >&2; return 2; }
    [ "$(git -C "$checkout" symbolic-ref -q --short HEAD)" = main ] ||
        { echo "gateway: $checkout is not on main; refusing" >&2; return 2; }
    git -C "$checkout" merge --ff-only -q "$want" || { echo "gateway: $checkout does not fast-forward to origin/main" >&2; return 2; }
    echo "gateway: building ${want:0:7} (log $state/build.log)"
    if ! "$here/heavy.sh" "${k8s[@]}" deploy-gateway "$checkout" "$want" > "$state/build.log" 2>&1; then
        echo "gateway: rollout failed for ${want:0:7} (see $state/build.log); deployed stays $(short "$have")"
        return 1
    fi
    printf '%s\n' "$want" > "$state/REVISION"
    echo "gateway deployed ${want:0:7}"
}

cmd_check() {
    local backend=${1:?usage: dev-gateway.sh check <backend-dir>} have want
    have=$(deployed)
    [ -n "$have" ] || { echo "DRIFT: deployed gateway revision unknown ($state/REVISION); run dev-gateway.sh sync"; return 1; }
    want=$(fetch_main) || return 2
    [ "$have" = "$want" ] || { echo "DRIFT: dev gateway runs ${have:0:7}, playback-gateway main is ${want:0:7}"; return 1; }
    compatible "$backend"
}

compatible() {
    local backend=$1 have pinned image shim code
    have=$(deployed)
    [ -n "$have" ] || { echo "DRIFT: deployed gateway revision unknown ($state/REVISION); run dev-gateway.sh sync"; return 1; }
    pinned=$(jq -r '."playback-gateway".revision // empty' "$backend/server/shared/NATIVE_CONTRACTS.json" 2>/dev/null)
    [ -n "$pinned" ] || { echo "gateway check: no playback-gateway pin in $backend/server/shared/NATIVE_CONTRACTS.json" >&2; return 2; }
    git -C "$checkout" merge-base --is-ancestor "$pinned" "$have" 2>/dev/null ||
        { echo "DRIFT: dev gateway ${have:0:7} predates the backend's pinned gateway ${pinned:0:7}"; return 1; }
    [ -f "$backend/scripts/check-gateway-container.sh" ] ||
        { echo "gateway check: $backend has no scripts/check-gateway-container.sh" >&2; return 2; }
    if [ -n "$dry" ]; then
        echo "dry run: gateway ${have:0:7} contains the backend's pinned gateway ${pinned:0:7}; would run the backend's gateway contract test against the deployed image"
        return 0
    fi
    image=$("${k8s[@]}" gateway-image)
    [ -n "$image" ] || { echo "gateway check: no deployed gateway image" >&2; return 2; }
    shim=$(mktemp -d) || return 2
    printf '#!/usr/bin/env bash\nexec %s "$@"\n' "${docker[*]}" > "$shim/docker"
    chmod +x "$shim/docker"
    echo "gateway: contract test of backend $(git -C "$backend" rev-parse --short HEAD) against ${image:7:12} (log $state/contract.log)"
    PATH="$shim:$PATH" "$here/heavy.sh" bash "$backend/scripts/check-gateway-container.sh" "$image" > "$state/contract.log" 2>&1
    code=$?
    rm -rf "$shim"
    [ $code = 0 ] || { echo "DRIFT: the backend's gateway contract test failed against the dev gateway (see $state/contract.log)"; tail -5 "$state/contract.log"; return 1; }
    echo "gateway contract ok ${have:0:7}"
}

backend_current() {
    local backend=$1
    git_net -C "$backend" fetch -q origin main || { echo "backend: fetch failed in $backend" >&2; return 2; }
    git -C "$backend" merge-base --is-ancestor origin/main HEAD && return 0
    echo "backend: $backend is $(git -C "$backend" rev-list --count HEAD..origin/main) commit(s) behind origin/main; refusing. Fast-forward it first: git -C $backend merge --ff-only origin/main" >&2
    return 2
}

# deploy_tested <backend-dir> <sha> <kmp>: build and restart the dev backend from
# <sha>, and leave the clone on its branch at origin/main so the next release has a
# commit it can test.
deploy_tested() {
    local backend=$1 sha=$2 kmp=$3 branch
    branch=$(git -C "$backend" symbolic-ref -q --short HEAD) || branch=main
    git -C "$backend" checkout -q --detach "$sha" || return 1
    "$kmp" backup "release-${sha:0:7}" >> "$state/backend-update.log" 2>&1
    if ! "$kmp" build backend >> "$state/backend-update.log" 2>&1 ||
        ! "$kmp" restart backend >> "$state/backend-update.log" 2>&1; then
        echo "dev backend: could not put the tested ${sha:0:7} back (see $state/backend-update.log)"
        git -C "$backend" checkout -q "$branch"
        return 1
    fi
    git -C "$backend" checkout -q "$branch" || return 1
    git_net -C "$backend" fetch -q origin "$branch" || return 1
    git -C "$backend" merge --ff-only -q "origin/$branch"
}

cmd_release() {
    local backend=${1:?usage: dev-gateway.sh release <backend-dir>} update have want tested deployed
    backend_current "$backend" || return
    cmd_sync || return
    tested=$(git -C "$backend" rev-parse HEAD)
    compatible "$backend" || { echo "dev backend not updated: it would talk to an incompatible gateway"; return 1; }
    if [ -z "$dry" ]; then
        have=$(deployed)
        if ! want=$(fetch_main); then
            echo "gateway: main may have moved on during the build; cannot tell"
        elif [ "$have" != "$want" ]; then
            echo "gateway main moved on to ${want:0:7} during the build; the next sync or gate rolls it out"
        fi
    fi
    read -ra update <<<"${DEV_BACKEND_UPDATE:-$ORG_ROOT/.kmp-dev/kmp.sh update backend}"
    [ -x "${update[0]}" ] || { echo "dev backend: no ${update[0]}; skipped"; return 0; }
    [ -n "$dry" ] && { echo "dry run: would run ${update[*]}"; return 0; }
    exec 7>&-   # the update syncs the gateway itself and would wait on this lock
    "${update[@]}" > "$state/backend-update.log" 2>&1 ||
        { echo "dev backend update failed (see $state/backend-update.log)"; return 1; }
    deployed=$(git -C "$backend" rev-parse HEAD)
    if [ "$deployed" != "$tested" ]; then
        echo "backend main moved to ${deployed:0:7} during the contract test of ${tested:0:7}; testing what went out"
        if ! compatible "$backend"; then
            echo "dev backend ${deployed:0:7} failed the gateway contract test; putting the tested ${tested:0:7} back"
            deploy_tested "$backend" "$tested" "${update[0]}" || return 1
            echo "dev backend updated to $tested"
            return 1
        fi
        tested=$deployed
    fi
    echo "dev backend updated to $tested"
}

mkdir -p "$state" || exit 2
exec 7>>"$state/.sync.lock" && flock 7
case "${1:-}" in
    sync) cmd_sync ;;
    check) cmd_check "${2:-}" ;;
    release) cmd_release "${2:-}" ;;
    *) sed -n '2,36p' "$0"; exit 2 ;;
esac
