#!/usr/bin/env bash
# Keep the dev playback gateway on playback-gateway main and prove the backend
# can talk to it before the dev backend is redeployed.
#
#   dev-gateway.sh sync                 fast-forward the gateway clone and rebuild
#                                       the dev gateway when origin/main is ahead
#                                       of the deployed revision; start it if stopped
#   dev-gateway.sh check <backend-dir>  deployed gateway == gateway origin/main,
#                                       contains the backend's pinned gateway
#                                       revision, and passes the backend's
#                                       isolated gateway contract test
#   dev-gateway.sh release <backend-dir>  sync, check, then update the dev backend
#
# Exit: 0 ok, 1 build or check failed, 2 setup problem.
# GATE_DRY_RUN=1 fetches and compares but never moves the clone, builds, starts
# or tests a container, and never touches the dev backend.
#
# Overrides: DEV_GATEWAY_CHECKOUT (default <org>/playback-gateway),
# DEV_GATEWAY_STATE (compose env file `env`, REVISION, logs; default
# ~/.local/state/viptv-gateway), DEV_GATEWAY_PROJECT (compose project,
# default viptv-gateway), DEV_GATEWAY_DOCKER (default "sudo docker"),
# DEV_BACKEND_UPDATE (default "<org>/.kmp-dev/kmp.sh update backend").
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
checkout=${DEV_GATEWAY_CHECKOUT:-$ORG_ROOT/playback-gateway}
state=${DEV_GATEWAY_STATE:-$HOME/.local/state/viptv-gateway}
project=${DEV_GATEWAY_PROJECT:-viptv-gateway}
read -ra docker <<<"${DEV_GATEWAY_DOCKER:-sudo docker}"
dry=${GATE_DRY_RUN:-}

compose() { "${docker[@]}" compose -p "$project" --env-file "$state/env" -f "$checkout/compose.yaml" "$@"; }
deployed() { cat "$state/REVISION" 2>/dev/null; }
short() { if [ -n "$1" ]; then echo "${1:0:7}"; else echo unknown; fi; }
container() {
    "${docker[@]}" ps -a -q --filter "label=com.docker.compose.project=$project" \
        --filter label=com.docker.compose.service=gateway | head -1
}
running() {
    [ -n "$("${docker[@]}" ps -q --filter "label=com.docker.compose.project=$project" \
        --filter label=com.docker.compose.service=gateway --filter status=running)" ]
}
# compose.yaml sets no restart policy; a recreated container comes up with "no".
keep_restarting() {
    local id
    id=$(container)
    [ -n "$id" ] && "${docker[@]}" update --restart unless-stopped "$id" >/dev/null
}
fetch_main() {
    git -C "$checkout" fetch -q origin main || { echo "gateway: fetch failed in $checkout" >&2; return 2; }
    git -C "$checkout" rev-parse origin/main
}

cmd_sync() {
    local want have
    want=$(fetch_main) || return 2
    have=$(deployed)
    if [ -n "$have" ] && git -C "$checkout" merge-base --is-ancestor "$want" "$have" 2>/dev/null; then
        running && { echo "gateway current ${have:0:7}"; return 0; }
        [ -n "$dry" ] && { echo "dry run: gateway ${have:0:7} is current but stopped; would start it"; return 0; }
        [ -r "$state/env" ] || { echo "gateway: no compose env file at $state/env" >&2; return 2; }
        compose up -d > "$state/up.log" 2>&1 || { echo "gateway: start failed (see $state/up.log)"; return 1; }
        keep_restarting || echo "gateway: could not set restart policy" >&2
        echo "gateway started ${have:0:7}"
        return 0
    fi
    if [ -n "$dry" ]; then
        echo "dry run: would fast-forward playback-gateway to ${want:0:7} and rebuild the dev gateway (deployed $(short "$have"))"
        return 0
    fi
    [ -r "$state/env" ] || { echo "gateway: no compose env file at $state/env" >&2; return 2; }
    [ "$(git -C "$checkout" symbolic-ref -q --short HEAD)" = main ] ||
        { echo "gateway: $checkout is not on main; refusing" >&2; return 2; }
    git -C "$checkout" merge --ff-only -q "$want" || { echo "gateway: $checkout does not fast-forward to origin/main" >&2; return 2; }
    echo "gateway: building ${want:0:7} (log $state/build.log)"
    if ! "$here/heavy.sh" "${docker[@]}" compose -p "$project" --env-file "$state/env" -f "$checkout/compose.yaml" \
        up -d --build > "$state/build.log" 2>&1; then
        echo "gateway: build failed for ${want:0:7} (see $state/build.log); deployed stays $(short "$have")"
        return 1
    fi
    printf '%s\n' "$want" > "$state/REVISION"
    keep_restarting || echo "gateway: could not set restart policy" >&2
    echo "gateway deployed ${want:0:7}"
}

cmd_check() {
    local backend=${1:?usage: dev-gateway.sh check <backend-dir>} have want pinned image shim code
    have=$(deployed)
    [ -n "$have" ] || { echo "DRIFT: deployed gateway revision unknown ($state/REVISION); run dev-gateway.sh sync"; return 1; }
    want=$(fetch_main) || return 2
    [ "$have" = "$want" ] || { echo "DRIFT: dev gateway runs ${have:0:7}, playback-gateway main is ${want:0:7}"; return 1; }
    pinned=$(jq -r '."playback-gateway".revision // empty' "$backend/server/shared/NATIVE_CONTRACTS.json" 2>/dev/null)
    [ -n "$pinned" ] || { echo "gateway check: no playback-gateway pin in $backend/server/shared/NATIVE_CONTRACTS.json" >&2; return 2; }
    git -C "$checkout" merge-base --is-ancestor "$pinned" "$have" 2>/dev/null ||
        { echo "DRIFT: dev gateway ${have:0:7} predates the backend's pinned gateway ${pinned:0:7}"; return 1; }
    [ -f "$backend/scripts/check-gateway-container.sh" ] ||
        { echo "gateway check: $backend has no scripts/check-gateway-container.sh" >&2; return 2; }
    if [ -n "$dry" ]; then
        echo "dry run: gateway ${have:0:7} matches main and the backend pin; would run the backend's gateway contract test against the deployed image"
        return 0
    fi
    image=$(c=$(container) && [ -n "$c" ] && "${docker[@]}" inspect -f '{{.Image}}' "$c")
    [ -n "$image" ] || { echo "gateway check: no deployed $project gateway container" >&2; return 2; }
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

cmd_release() {
    local backend=${1:?usage: dev-gateway.sh release <backend-dir>} update
    cmd_sync || return
    cmd_check "$backend" || { echo "dev backend not updated: it would talk to an incompatible gateway"; return 1; }
    read -ra update <<<"${DEV_BACKEND_UPDATE:-$ORG_ROOT/.kmp-dev/kmp.sh update backend}"
    [ -x "${update[0]}" ] || { echo "dev backend: no ${update[0]}; skipped"; return 0; }
    [ -n "$dry" ] && { echo "dry run: would run ${update[*]}"; return 0; }
    exec 7>&-   # the update syncs the gateway itself and would wait on this lock
    "${update[@]}" > "$state/backend-update.log" 2>&1 ||
        { echo "dev backend update failed (see $state/backend-update.log)"; return 1; }
    echo "dev backend updated"
}

mkdir -p "$state" || exit 2
exec 7>>"$state/.sync.lock" && flock 7
case "${1:-}" in
    sync) cmd_sync ;;
    check) cmd_check "${2:-}" ;;
    release) cmd_release "${2:-}" ;;
    *) sed -n '2,22p' "$0"; exit 2 ;;
esac
