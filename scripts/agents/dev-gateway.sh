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
#                                       revision, passes the backend's
#                                       isolated gateway contract test, run on
#                                       the dev images' builder (rootless podman),
#                                       and is `registered`
#   dev-gateway.sh registered           the gateway takes the integration key the
#                                       live dev backend has registered for it: the
#                                       path playback uses, which the contract test
#                                       does not (lib/registered-gateway.py). It
#                                       asks through a session a person approved
#                                       once; without one it fails as UNVERIFIED.
#                                       Both are reached at their HTTPS origins,
#                                       KMP_HOSTNAME and KMP_GATEWAY_HOSTNAME
#   dev-gateway.sh repair               a new key for a registration whose key the
#                                       gateway does not know (gateway_key_rejected),
#                                       through the backend's gateway API;
#                                       prints a code to approve from the account
#                                       that owns the registration when it has no
#                                       session yet. A new key whose answer was lost
#                                       stays active (UNSETTLED) until a later repair:
#                                       it revokes one that was never offered to the
#                                       backend at once, any other after it has
#                                       registered another one for certain
#   dev-gateway.sh release <backend-dir>  sync, then build and restart the dev
#                                       backend from <backend-dir> when the
#                                       rolled-out gateway contains the backend's
#                                       pinned gateway revision and passes that
#                                       contract test; a gateway main that moved on
#                                       during the build is reported and waits for
#                                       the next sync or gate; refuses a
#                                       <backend-dir> behind origin/main, one whose
#                                       commit moved or whose tracked files changed
#                                       during the contract test, and a dev backend
#                                       whose revision after the restart is not the
#                                       tested one. The last line names the deployed
#                                       commit; a backend main that moved on is
#                                       named and left to the next gate. The lines
#                                       before say whether the new backend's
#                                       gateway is `registered`.
#
# Exit: 0 ok, 1 build or check failed, 2 setup problem, 3 release updated the dev
# backend but its registered gateway is refused or unverified.
# GATE_DRY_RUN=1 fetches and compares but never moves the clone, builds, rolls
# out or tests an image, and never touches the dev backend.
#
# Overrides: DEV_GATEWAY_CHECKOUT (default <org>/playback-gateway),
# DEV_GATEWAY_STATE (gateway env file `env`, REVISION, logs, the approved
# check-session.json and next to it the record of UNSETTLED keys; default
# ~/.local/state/viptv-gateway), DEV_GATEWAY_K8S (default k8s-dev.sh next to
# this script), DEV_GATEWAY_DOCKER (the contract test's docker command, default
# lib/docker-on-podman.sh, which says where its images go), DEV_BACKEND_KMP (the
# kmp.sh that builds and restarts the dev backend, default
# "<org>/.kmp-dev/kmp.sh", whose config.env next to it is the dev config),
# DEV_GATEWAY_RETRY_DELAY (seconds between tries when the gateway is unreachable).
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
. "$here/lib/git-net.sh"
checkout=${DEV_GATEWAY_CHECKOUT:-$ORG_ROOT/playback-gateway}
state=${DEV_GATEWAY_STATE:-$HOME/.local/state/viptv-gateway}
read -ra k8s <<<"${DEV_GATEWAY_K8S:-$here/k8s-dev.sh}"
read -ra docker <<<"${DEV_GATEWAY_DOCKER:-$here/lib/docker-on-podman.sh}"
kmp=${DEV_BACKEND_KMP:-$ORG_ROOT/.kmp-dev/kmp.sh}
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
    compatible "$backend" && registered check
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

# kmp_config <config.env> <name>: the value the dev config gives <name>.
kmp_config() {
    bash -c '. "$1" >/dev/null 2>&1; printf "%s" "${!2}"' _ "$1" "$2"
}

# backend_kmp <backend-dir> <kmp-sh>: a copy of kmp.sh beside a config.env that
# sources the dev config and points KMP_BACKEND at <backend-dir>, so that build and
# restart work from that checkout and not the main backend clone. Prints its path.
backend_kmp() {
    local backend=$1 real dir=$state/kmp-backend
    real=$(dirname "$(readlink -f "$2")")/config.env
    [ -f "$real" ] || return 2
    rm -rf "$dir" && mkdir -p "$dir" || return 2
    cp "$2" "$dir/kmp.sh" && printf 'source %q\nKMP_BACKEND=%q\n' "$real" "$backend" > "$dir/config.env" || return 2
    echo "$dir/kmp.sh"
}

registered() {
    local config name host origins=()
    config=$(dirname "$(readlink -f "$kmp")")/config.env
    for name in KMP_HOSTNAME KMP_GATEWAY_HOSTNAME; do
        host=$(kmp_config "$config" "$name")
        [ -n "$host" ] || { echo "registered gateway: no $name in $config" >&2; return 2; }
        origins+=("https://$host")
    done
    [ -n "$dry" ] && { echo "dry run: would $1 the dev backend's registered gateway"; return 0; }
    [ -r "$state/env" ] || { echo "gateway: no env file at $state/env" >&2; return 2; }
    API_KEY=$(kmp_config "$state/env" API_KEY) python3 -I "$here/lib/registered-gateway.py" "$1" \
        --backend "${origins[0]}" --gateway "${origins[1]}" --session "$state/check-session.json"
}

cmd_repair() {
    local code
    registered repair
    code=$?
    [ $code = 3 ] || return $code
    registered pair && registered repair
}

cmd_release() {
    local backend=${1:?usage: dev-gateway.sh release <backend-dir>} have want tested main moved env deployed code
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
    [ -x "$kmp" ] || { echo "dev backend: no $kmp; skipped"; return 0; }
    [ -n "$dry" ] && { echo "dry run: would build backend ${tested:0:7} and restart the dev backend from it"; return 0; }
    [ "$(git -C "$backend" rev-parse HEAD)" = "$tested" ] ||
        { echo "dev backend: $backend moved to $(git -C "$backend" rev-parse --short HEAD) during the contract test; not deploying it" >&2; return 2; }
    [ -z "$(git -C "$backend" status --porcelain --untracked-files=no)" ] ||
        { echo "dev backend: $backend has changes to tracked files; refusing to build it" >&2; return 2; }
    env=$(backend_kmp "$backend" "$kmp") || { echo "dev backend: no config.env beside $kmp" >&2; return 2; }
    exec 7>&-   # kmp.sh must not inherit the sync lock
    if ! "$env" build backend > "$state/backend-update.log" 2>&1; then
        echo "dev backend build failed for ${tested:0:7} (see $state/backend-update.log)"; return 1
    fi
    "$env" backup update >> "$state/backend-update.log" 2>&1 ||
        { echo "dev backend database backup failed (see $state/backend-update.log)"; return 1; }
    "$env" restart backend >> "$state/backend-update.log" 2>&1 ||
        { echo "dev backend restart failed for ${tested:0:7} (see $state/backend-update.log)"; return 1; }
    deployed=$(cat "$(kmp_config "${env%/*}/config.env" KMP_STATE)/bin/REVISION" 2>/dev/null)
    if [ "$deployed" != "$tested" ]; then
        echo "dev backend: what went out is ${deployed:-nothing}, not the tested ${tested:0:7} (see $state/backend-update.log)" >&2
        return 1
    fi
    main=$(kmp_config "$(dirname "$(readlink -f "$kmp")")/config.env" KMP_BACKEND)
    if [ -n "$main" ] && [ "$main" != "$backend" ] &&
        [ "$(git -C "$main" symbolic-ref -q --short HEAD 2>/dev/null)" = main ] &&
        [ -z "$(git -C "$main" status --porcelain --untracked-files=no)" ]; then
        { git_net -C "$main" fetch -q origin main && git -C "$main" merge --ff-only -q origin/main; } || true
    fi
    moved=$(git_net -C "$backend" fetch -q origin main && git -C "$backend" rev-parse origin/main) || moved=
    if [ -n "$moved" ] && [ "$moved" != "$tested" ] && git -C "$backend" merge-base --is-ancestor "$tested" "$moved" 2>/dev/null; then
        echo "backend main has moved on to ${moved:0:7}; the next gate deploys it"
    fi
    registered check
    code=$?
    echo "dev backend updated to $deployed"
    [ $code = 0 ] || return 3
}

mkdir -p "$state" || exit 2
case "${1:-}" in   # without the sync lock: a release must not wait for a person
    registered) registered check; exit ;;
    repair) cmd_repair; exit ;;
esac
exec 7>>"$state/.sync.lock" && flock 7
case "${1:-}" in
    sync) cmd_sync ;;
    check) cmd_check "${2:-}" ;;
    release) cmd_release "${2:-}" ;;
    *) sed -n '2,63p' "$0"; exit 2 ;;
esac
