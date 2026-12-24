#!/usr/bin/env bash
# The docker commands of the backend's gateway contract test, on the builder of
# the dev images (K8S_DEV_BUILDER, default rootless podman). It covers only what
# podman does differently: image IDs without "sha256:", local tags listed under
# localhost/, no tar build context on stdin, no Docker Hub short names, a layer
# cache that keeps a LABEL whose build argument changed, and a "wait" that lasts
# until the unmount has flushed the whole disk unless the mount is volatile.
#
# The builder's images are read-only here. What the test writes goes to a store
# of its own: <fast disk>/podman-contract (lib/worktree-disk.sh), else
# podman-contract in DEV_GATEWAY_STATE. The test removes its older images;
# whatever an interrupted run left goes when the next one starts, and a store
# still over DEV_GATEWAY_STORE_MAX_MB (default 5120) is emptied then.
# DEV_GATEWAY_STORE names another store directory.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/root.sh"
. "$here/worktree-disk.sh"
read -ra builder <<<"${K8S_DEV_BUILDER:-podman}"
export CONTAINERS_REGISTRIES_CONF=$here/registries.conf
images=$("${builder[@]}" unshare printenv CONTAINERS_GRAPHROOT) ||
    { echo "docker-on-podman: ${builder[*]} names no image store" >&2; exit 1; }
disk=$(fast_disk) || disk=${DEV_GATEWAY_STATE:-$HOME/.local/state/viptv-gateway}
store=${DEV_GATEWAY_STORE:-$disk/podman-contract}
in_store() {
    "${builder[@]}" --root "$store" --runroot "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/${store##*/}" \
        --storage-opt "additionalimagestore=$images" --storage-opt overlay.mountopt=volatile "$@"
}

inspect_image() {
    local out
    out=$(in_store "$@") || return
    case " $* " in *'{{.Id}}'* | *'{{.Parent}}'*) [ -z "$out" ] || out=sha256:${out#sha256:} ;; esac
    printf '%s\n' "$out"
}

build_from_tar() (
    args=("${@:1:$#-1}")
    ctx=$(mktemp -d) || exit
    trap 'rm -rf "$ctx"' EXIT
    tar -xf - -C "$ctx" || exit
    for i in "${!args[@]}"; do
        [ "${args[i]}" != --file ] || args[i + 1]=$ctx/${args[i + 1]}
    done
    in_store build --layers=false "${args[@]:1}" "$ctx"
)

clear_leftovers() {
    local ids size
    ids=$(in_store ps --all --external --quiet)
    [ -z "$ids" ] || in_store rm --force --volumes $ids
    in_store image prune --force
    size=$("${builder[@]}" unshare du -sm "$store" | cut -f1)
    [ "${size:-0}" -le "${DEV_GATEWAY_STORE_MAX_MB:-5120}" ] || in_store image prune --all --force
}

case "${1:-} ${2:-}" in
    'image inspect') inspect_image "$@" ;;
    'image ls') in_store "$@" | sed 's#^localhost/##' ;;
    # Safe only here: the test tags the gateway image first, and holds its lock from then on.
    'image tag') clear_leftovers >/dev/null; in_store "$@" ;;
    'build '*) if [ "${!#}" = - ]; then build_from_tar "$@"; else in_store "$@"; fi ;;
    *) in_store "$@" ;;
esac
