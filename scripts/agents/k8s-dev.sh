#!/usr/bin/env bash
# The KMP dev instance in the k3s namespace `viptv`: backend, playback gateway,
# and Ingresses on the cluster's cloudflare-tunnel controller.
#
#   k8s-dev.sh apply                       namespace, volumes, Secrets (from the
#                                          private files), Deployments, Services;
#                                          re-applies the Ingresses once exposed
#   k8s-dev.sh expose                      apply the Ingresses: the controller points
#                                          both hostnames' DNS at the cluster tunnel
#   k8s-dev.sh render [ingress]            print the manifests apply would send
#   k8s-dev.sh deploy-backend <binary> <revision>
#   k8s-dev.sh deploy-gateway <checkout> <revision>
#                                          build an image, import it into k3s,
#                                          roll out, undo the record on a failed rollout
#   k8s-dev.sh gateway-image               deployed gateway image ID, loaded into docker
#   k8s-dev.sh ready [backend|gateway]     Deployment has a ready pod
#   k8s-dev.sh restart [backend|gateway|all]
#   k8s-dev.sh scale <replicas>            both Deployments
#   k8s-dev.sh put <host-path> <name>      replace <name> in the backend volume
#   k8s-dev.sh backup-db <dest>            consistent copy of the live sqlite db
#   k8s-dev.sh url                         in-cluster backend URL, reachable from this host
#   k8s-dev.sh status
#   k8s-dev.sh rollback                    back to tmux + docker gateway + named tunnel
#
# Config: K8S_DEV_CONFIG (default <org>/.kmp-dev/config.env) gives the hostnames,
# KMP_STATE and the Android values; DEV_GATEWAY_STATE (default
# ~/.local/state/viptv-gateway) holds the gateway env file. Deployed image refs
# live in $KMP_STATE/k8s. Images are built with K8S_DEV_BUILDER (default
# rootless podman: docker's data root sits on a slow SMR disk). Overrides for
# tests: K8S_DEV_KUBECTL, K8S_DEV_SUDO, K8S_DEV_DOCKER, K8S_DEV_IMPORT,
# K8S_DEV_CLOUDFLARED, K8S_DEV_SYSTEMCTL.
set -euo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
manifests=${K8S_DEV_MANIFESTS:-$here/../../deploy/k8s}
config=${K8S_DEV_CONFIG:-$ORG_ROOT/.kmp-dev/config.env}
gateway_state=${DEV_GATEWAY_STATE:-$HOME/.local/state/viptv-gateway}
ns=viptv
read -ra kubectl <<<"${K8S_DEV_KUBECTL:-kubectl}"
read -ra sudo <<<"${K8S_DEV_SUDO:-sudo}"
read -ra docker <<<"${K8S_DEV_DOCKER:-sudo docker}"
read -ra builder <<<"${K8S_DEV_BUILDER:-podman}"
# Dockerfiles name Docker Hub images by short name; podman resolves those only through a search list.
registries=$(mktemp)
trap 'rm -f "$registries"' EXIT
printf 'unqualified-search-registries = ["docker.io"]\nshort-name-mode = "permissive"\n' > "$registries"
export CONTAINERS_REGISTRIES_CONF=$registries
read -ra import <<<"${K8S_DEV_IMPORT:-sudo k3s ctr -n k8s.io images import -}"
read -ra cloudflared <<<"${K8S_DEV_CLOUDFLARED:-cloudflared}"
read -ra systemctl <<<"${K8S_DEV_SYSTEMCTL:-systemctl --user}"

die() { echo "k8s-dev: $*" >&2; exit "${2:-1}"; }
[ -r "$config" ] || die "no config at $config" 2
# shellcheck disable=SC1090
. "$config"
: "${KMP_STATE:?}" "${KMP_HOSTNAME:?}" "${KMP_GATEWAY_HOSTNAME:?}"
records=$KMP_STATE/k8s
k() { "${kubectl[@]}" -n "$ns" "$@"; }

# Values are sourced the way kmp.sh and compose read them, then written unquoted for kubectl.
plain_env() {
    (
        set -a
        # shellcheck disable=SC1090
        . "$1"
        set +a
        grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$1" | tr -d = | sort -u | while read -r key; do
            printf '%s=%s\n' "$key" "${!key}"
        done
    )
}

secret_from_env_file() {
    local name=$1 file=$2 tmp
    [ -r "$file" ] || die "no env file for Secret $name at $file" 2
    tmp=$(umask 077 && mktemp -d)
    plain_env "$file" > "$tmp/env"
    if ! k create secret generic "$name" --from-env-file="$tmp/env" --dry-run=client -o yaml | "${kubectl[@]}" apply -f - >/dev/null; then
        rm -rf "$tmp"
        die "could not apply Secret $name"
    fi
    rm -rf "$tmp"
}

quantity() {
    local v=${1:-$2}
    case $v in *[gG]) echo "${v%?}Gi" ;; *[mM]) echo "${v%?}Mi" ;; *[kK]) echo "${v%?}Ki" ;; *) echo "$v" ;; esac
}

gateway_value() { sed -n "s/^$1=//p" "$gateway_state/env" 2>/dev/null | tail -1 | tr -d "\"'"; }

render() {
    local file=$manifests/viptv-dev.yaml
    [ "${1:-}" = ingress ] && file=$manifests/viptv-dev-ingress.yaml
    BACKEND_IMAGE=$(cat "$records/backend-image" 2>/dev/null) \
    GATEWAY_IMAGE=$(cat "$records/gateway-image" 2>/dev/null) \
    MEDIA_SPOOL_SIZE=$(quantity "$(gateway_value MEDIA_SPOOL_SIZE)" 256m) \
    TORRENT_SPOOL_SIZE=$(quantity "$(gateway_value TORRENT_SPOOL_SIZE)" 2g) \
    KMP_HOSTNAME=$KMP_HOSTNAME KMP_GATEWAY_HOSTNAME=$KMP_GATEWAY_HOSTNAME \
    KMP_ANDROID_PACKAGE=${KMP_ANDROID_PACKAGE:-} KMP_ANDROID_CERT_SHA256=${KMP_ANDROID_CERT_SHA256:-} \
        envsubst '${BACKEND_IMAGE} ${GATEWAY_IMAGE} ${MEDIA_SPOOL_SIZE} ${TORRENT_SPOOL_SIZE} ${KMP_HOSTNAME} ${KMP_GATEWAY_HOSTNAME} ${KMP_ANDROID_PACKAGE} ${KMP_ANDROID_CERT_SHA256}' < "$file"
}

exposed() { [ -n "$(k get ingress backend --ignore-not-found -o name 2>/dev/null)" ]; }

cmd_apply() {
    [ -s "$records/backend-image" ] || die "no backend image recorded; run deploy-backend first" 2
    [ -s "$records/gateway-image" ] || die "no gateway image recorded; run deploy-gateway first" 2
    "${kubectl[@]}" get namespace "$ns" >/dev/null 2>&1 || "${kubectl[@]}" create namespace "$ns" --save-config >/dev/null
    render | "${kubectl[@]}" apply -f - --dry-run=server >/dev/null || die "manifests rejected"
    secret_from_env_file backend-env "$KMP_STATE/private.env"
    secret_from_env_file gateway-env "$gateway_state/env"
    render | "${kubectl[@]}" apply -f - >/dev/null
    if exposed; then render ingress | "${kubectl[@]}" apply -f - >/dev/null; fi
    echo "applied namespace $ns"
}

cmd_expose() {
    render ingress | "${kubectl[@]}" apply -f - >/dev/null
    echo "Ingresses applied for both hostnames"
}

wait_rollout() { k rollout status "deploy/$1" --timeout="${2:-300s}" >/dev/null; }

# Podman names an unqualified tag localhost/..., which the pod's image ref would not match.
import_image() { "${builder[@]}" save "docker.io/$1" | "${import[@]}" >/dev/null; }

# Keep the deployed image and the two before it; the rest only fill the disk.
prune_images() {
    local history=$records/$1-history keep old
    tail -n 3 "$history" > "$history.keep"
    keep=$(cat "$history.keep")
    sort -u "$history" | while read -r old; do
        grep -qxF "$old" <<<"$keep" && continue
        "${sudo[@]}" k3s ctr -n k8s.io images rm "docker.io/$old" >/dev/null 2>&1 || true
        "${builder[@]}" image rm "docker.io/$old" >/dev/null 2>&1 || true
    done
    mv "$history.keep" "$history"
}

roll_out() {
    local kind=$1 ref=$2 previous
    previous=$(cat "$records/$kind-image" 2>/dev/null || true)
    import_image "$ref" || die "could not import $ref into k3s"
    printf '%s\n' "$ref" > "$records/$kind-image"
    if [ -s "$records/backend-image" ] && [ -s "$records/gateway-image" ]; then
        cmd_apply >/dev/null
    else
        echo "$kind image $ref imported; the namespace is applied once both images exist"
        printf '%s\n' "$ref" >> "$records/$kind-history"
        return 0
    fi
    if ! wait_rollout "$kind"; then
        echo "k8s-dev: $kind $ref did not become ready; restoring ${previous:-nothing}" >&2
        k logs "deploy/$kind" --tail=20 >&2 || true
        if [ -n "$previous" ]; then
            printf '%s\n' "$previous" > "$records/$kind-image"
            cmd_apply >/dev/null
            wait_rollout "$kind" || true
        fi
        return 1
    fi
    printf '%s\n' "$ref" >> "$records/$kind-history"
    prune_images "$kind"
    echo "$kind running $ref"
}

cmd_deploy_backend() {
    local binary=${1:?usage: deploy-backend <binary> <revision>} revision=${2:?usage: deploy-backend <binary> <revision>} ctx ref
    [ -x "$binary" ] || die "no backend binary at $binary" 2
    mkdir -p "$records"
    ctx=$(mktemp -d)
    cp "$binary" "$ctx/viptv-server"
    printf '%s\n' "$revision" > "$ctx/REVISION"
    ref=viptv/backend:${revision:0:12}-$(sha256sum "$binary" | cut -c1-8)
    "${builder[@]}" build -q -t "docker.io/$ref" -f "$manifests/backend.Dockerfile" "$ctx" >/dev/null || { rm -rf "$ctx"; die "backend image build failed"; }
    rm -rf "$ctx"
    roll_out backend "$ref"
}

cmd_deploy_gateway() {
    local checkout=${1:?usage: deploy-gateway <checkout> <revision>} revision=${2:?usage: deploy-gateway <checkout> <revision>} ctx ref
    mkdir -p "$records"
    ctx=$(mktemp -d)
    git -C "$checkout" archive "$revision" | tar -x -C "$ctx" || { rm -rf "$ctx"; die "could not export $revision from $checkout"; }
    ref=viptv/playback-gateway:${revision:0:12}
    "${builder[@]}" build -t "docker.io/$ref" "$ctx" || { rm -rf "$ctx"; die "gateway image build failed"; }
    rm -rf "$ctx"
    roll_out gateway "$ref"
}

cmd_gateway_image() {
    local ref id
    ref=$(cat "$records/gateway-image" 2>/dev/null) || die "no gateway image recorded" 2
    if ! id=$("${docker[@]}" image inspect -f '{{.Id}}' "$ref" 2>/dev/null); then
        "${builder[@]}" save "docker.io/$ref" | "${docker[@]}" load >/dev/null ||
            die "$ref is neither in docker nor in the builder's store" 2
        id=$("${docker[@]}" image inspect -f '{{.Id}}' "$ref")
    fi
    echo "$id"
}

cmd_ready() {
    local d ready
    for d in ${1:-backend gateway}; do
        ready=$(k get deploy "$d" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
        [ "${ready:-0}" -ge 1 ] || return 1
    done
}

cmd_restart() {
    local d targets=${1:-all}
    [ "$targets" = all ] && targets="backend gateway"
    for d in $targets; do
        k rollout restart "deploy/$d" >/dev/null
        wait_rollout "$d" || die "$d did not become ready after a restart"
        echo "$d restarted"
    done
}

cmd_scale() { k scale deploy/backend deploy/gateway --replicas="${1:?usage: scale <replicas>}" >/dev/null; }

state_dir() {
    local pv path
    pv=$(k get pvc backend-state -o jsonpath='{.spec.volumeName}')
    [ -n "$pv" ] || die "backend-state is not bound yet" 2
    path=$("${kubectl[@]}" get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}')
    [ -n "$path" ] || die "no host path for $pv" 2
    echo "$path"
}

cmd_put() {
    local src=${1:?usage: put <host-path> <name>} name=${2:?usage: put <host-path> <name>} dest
    [ -e "$src" ] || die "nothing at $src" 2
    case $name in /*|*..*) die "name must stay inside the volume: $name" 2 ;; esac
    dest=$(state_dir)/$name
    "${sudo[@]}" bash -c 'set -e; mkdir -p "$(dirname "$2")"; rm -rf "$2.new" "$2.old"; cp -a "$1" "$2.new"; chown -R 1000:1000 "$2.new"
        if [ -e "$2" ]; then mv "$2" "$2.old"; fi; mv "$2.new" "$2"; rm -rf "$2.old"' _ "$src" "$dest"
}

drop_backup_temp() {
    k exec deploy/backend -- rm -f "$1" >/dev/null 2>&1 || true
    "${sudo[@]}" rm -f "$2" >/dev/null 2>&1 || true
}

sqlite_backup() {
    python3 -I -c 'import sqlite3, sys
source, target = sqlite3.connect(sys.argv[1]), sqlite3.connect(sys.argv[2])
source.backup(target)
target.close()' "$1" "$2"
}
sqlite_intact() {
    python3 -I -c 'import sqlite3, sys
sys.exit(sqlite3.connect(sys.argv[1]).execute("PRAGMA integrity_check").fetchall() != [("ok",)])' "$1" 2>/dev/null
}

cmd_backup_db() {
    local dest=${1:?usage: backup-db <dest>} dir name pod_path host_path meta sum size attempt copied tmpdir
    mkdir -p "$(dirname "$dest")"
    if cmd_ready backend; then
        name=.backup-$$-$(date +%s%N).sqlite
        pod_path=/state/$name
        host_path=$(state_dir)/$name
        if ! meta=$(k exec deploy/backend -- sh -c '
            set -e
            out=$1
            rm -f "$out"
            sqlite3 /state/data/viptv.sqlite ".backup $out"
            [ -s "$out" ] || exit 1
            printf "%s %s\n" "$(sha256sum "$out" | cut -d" " -f1)" "$(stat -c %s "$out")"
        ' sh "$pod_path"); then
            drop_backup_temp "$pod_path" "$host_path"
            die "database backup failed"
        fi
        read -r sum size <<<"$meta" || true
        copied=0
        for attempt in 1 2 3; do
            if "${sudo[@]}" cat "$host_path" > "$dest.tmp" 2>/dev/null &&
                [ "$(stat -c %s "$dest.tmp")" = "$size" ] &&
                [ "$(sha256sum "$dest.tmp" | cut -d' ' -f1)" = "$sum" ]; then
                copied=1
                break
            fi
            sleep 1
        done
        drop_backup_temp "$pod_path" "$host_path"
        [ "$copied" = 1 ] || { rm -f "$dest.tmp"; die "database backup copy did not match the checksum and size reported in the pod"; }
    else
        dir=$(state_dir)/data
        "${sudo[@]}" test -f "$dir/viptv.sqlite" || die "no database in the backend volume" 2
        tmpdir=$(mktemp -d)
        if ! "${sudo[@]}" cat "$dir/viptv.sqlite" > "$tmpdir/viptv.sqlite"; then
            rm -rf "$tmpdir"
            die "could not read the database from the backend volume"
        fi
        if "${sudo[@]}" test -s "$dir/viptv.sqlite-wal"; then "${sudo[@]}" cat "$dir/viptv.sqlite-wal" > "$tmpdir/viptv.sqlite-wal"; fi
        if ! sqlite_backup "$tmpdir/viptv.sqlite" "$dest.tmp"; then
            rm -rf "$tmpdir" "$dest.tmp"
            die "database backup failed"
        fi
        rm -rf "$tmpdir"
    fi
    [ -s "$dest.tmp" ] || { rm -f "$dest.tmp"; die "database backup is empty"; }
    sqlite_intact "$dest.tmp" ||
        { rm -f "$dest.tmp"; die "database backup failed integrity_check"; }
    chmod 600 "$dest.tmp" && mv "$dest.tmp" "$dest"
}

cmd_url() { echo "http://$(k get svc backend -o jsonpath='{.spec.clusterIP}')"; }

cmd_status() {
    k get deploy,pods -o wide 2>/dev/null || echo "namespace $ns not reachable"
    printf 'cluster %s/api/health -> ' "$(cmd_url 2>/dev/null)"
    curl -sS -m 5 -o /dev/null -w '%{http_code}\n' "$(cmd_url)/api/health" 2>/dev/null || echo down
    printf 'public  https://%s/api/health -> ' "$KMP_HOSTNAME"
    curl -sS -m 10 -o /dev/null -w '%{http_code}\n' "https://$KMP_HOSTNAME/api/health" || true
    printf 'gateway https://%s/ready -> ' "$KMP_GATEWAY_HOSTNAME"
    curl -sS -m 10 -o /dev/null -w '%{http_code}\n' "https://$KMP_GATEWAY_HOSTNAME/ready" || true
    printf 'images  %s %s\n' "$(cat "$records/backend-image" 2>/dev/null)" "$(cat "$records/gateway-image" 2>/dev/null)"
}

route_to_named_tunnel() {
    local host=$1 _
    for _ in $(seq 30); do
        "${cloudflared[@]}" tunnel route dns "$KMP_TUNNEL" "$host" >/dev/null 2>&1 && return 0
        sleep 5
    done
    echo "k8s-dev: $host still has a DNS record after 150 s; overwriting it" >&2
    "${cloudflared[@]}" tunnel route dns --overwrite-dns "$KMP_TUNNEL" "$host"
}

cmd_rollback() {
    : "${KMP_TUNNEL:?}" "${KMP_ROOT:?}"
    local data=$KMP_STATE/data kmp=$KMP_ROOT/.kmp-dev/kmp.sh stamp
    stamp=$(date +%Y%m%dT%H%M%S)
    [ -x "$kmp.pre-k8s" ] || die "no $kmp.pre-k8s to restore" 2
    echo "rollback: removing the Ingresses (the controller deletes their DNS records)"
    k delete ingress backend gateway --ignore-not-found >/dev/null
    echo "rollback: stopping the namespace's pods and copying the live database out"
    k scale deploy/backend --replicas=0 >/dev/null
    k wait --for=delete pod -l app=viptv-backend --timeout=120s >/dev/null 2>&1 || true
    [ -d "$data" ] && mv "$data" "$data.pre-rollback-$stamp"
    mkdir -p "$data" && chmod 700 "$data"
    cmd_backup_db "$data/viptv.sqlite"
    k scale deploy/gateway --replicas=0 >/dev/null
    cp -a "$kmp" "$kmp.k8s-$stamp" && cp -a "$kmp.pre-k8s" "$kmp"
    "${systemctl[@]}" enable viptv-kmp.service >/dev/null 2>&1
    "${systemctl[@]}" restart viptv-kmp.service
    echo "rollback: pointing both hostnames back at the named tunnel"
    route_to_named_tunnel "$KMP_HOSTNAME"
    route_to_named_tunnel "$KMP_GATEWAY_HOSTNAME"
    echo "rollback: starting the docker gateway (builds the image when docker has none)"
    "${docker[@]}" compose -p viptv-gateway --env-file "$gateway_state/env" -f "$KMP_ROOT/playback-gateway/compose.yaml" up -d --build \
        > "$gateway_state/rollback-up.log" 2>&1 || echo "rollback: docker gateway failed to start (see $gateway_state/rollback-up.log)"
    echo "rollback done: tmux $KMP_TMUX serves https://$KMP_HOSTNAME; the namespace is scaled to 0 and kept"
}

case "${1:-}" in
    apply) cmd_apply ;;
    expose) cmd_expose ;;
    render) render "${2:-}" ;;
    deploy-backend) cmd_deploy_backend "${2:-}" "${3:-}" ;;
    deploy-gateway) cmd_deploy_gateway "${2:-}" "${3:-}" ;;
    gateway-image) cmd_gateway_image ;;
    ready) cmd_ready "${2:-}" ;;
    restart) cmd_restart "${2:-all}" ;;
    scale) cmd_scale "${2:-}" ;;
    put) cmd_put "${2:-}" "${3:-}" ;;
    backup-db) cmd_backup_db "${2:-}" ;;
    state-dir) state_dir ;;
    url) cmd_url ;;
    status) cmd_status ;;
    rollback) cmd_rollback ;;
    *) sed -n '2,27p' "$0"; exit 2 ;;
esac
