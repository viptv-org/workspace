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
#                                          build an image, import and pin it in k3s,
#                                          wait out a disk write stall, roll out, undo
#                                          the record on a failed rollout
#   k8s-dev.sh ensure-images               re-import or rebuild deployed images missing
#                                          from k3s and log one line when a Deployment
#                                          has no ready pod, disk is near eviction or
#                                          disk writes are stalled; silent when all is
#                                          well
#   k8s-dev.sh gateway-image               deployed gateway image ID, from the builder's store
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
# tests: K8S_DEV_KUBECTL, K8S_DEV_SUDO, K8S_DEV_DOCKER, K8S_DEV_BUILDER,
# K8S_DEV_CTR, K8S_DEV_IMPORT, K8S_DEV_CLOUDFLARED, K8S_DEV_SYSTEMCTL,
# K8S_DEV_NOW (epoch seconds), K8S_DEV_DISK_TOTAL_BYTES and
# K8S_DEV_DISK_FREE_BYTES (root filesystem readings of the backend node),
# K8S_DEV_VMSTAT (/proc/vmstat), K8S_DEV_DIRTY_WAIT and K8S_DEV_DIRTY_POLL
# (seconds).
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
export CONTAINERS_REGISTRIES_CONF=$here/lib/registries.conf
read -ra ctr <<<"${K8S_DEV_CTR:-${K8S_DEV_SUDO:-sudo} k3s ctr -n k8s.io}"
read -ra import <<<"${K8S_DEV_IMPORT:-${K8S_DEV_SUDO:-sudo} k3s ctr -n k8s.io images import -}"
read -ra cloudflared <<<"${K8S_DEV_CLOUDFLARED:-cloudflared}"
read -ra systemctl <<<"${K8S_DEV_SYSTEMCTL:-systemctl --user}"

die() { echo "k8s-dev: $*" >&2; exit "${2:-1}"; }
[ -r "$config" ] || die "no config at $config" 2
# shellcheck disable=SC1090
. "$config"
: "${KMP_STATE:?}" "${KMP_HOSTNAME:?}" "${KMP_GATEWAY_HOSTNAME:?}"
records=$KMP_STATE/k8s
vmstat=${K8S_DEV_VMSTAT:-/proc/vmstat}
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
    remove_failed_pods
    echo "applied namespace $ns"
}

remove_failed_pods() {
    local name phase reason
    while read -r name phase reason; do
        [ -n "$name" ] || continue
        if [ "$phase" = Failed ] || [ "$reason" = Evicted ]; then
            k delete pod "$name" --ignore-not-found >/dev/null
        fi
    done < <(k get pods -o jsonpath='{range .items[*]}{.metadata.name} {.status.phase} {.status.reason}{"\n"}{end}' 2>/dev/null || true)
}

cmd_expose() {
    render ingress | "${kubectl[@]}" apply -f - >/dev/null
    echo "Ingresses applied for both hostnames"
}

wait_rollout() { k rollout status "deploy/$1" --timeout="${2:-300s}" >/dev/null; }

# Podman names an unqualified tag localhost/..., which the pod's image ref would not match.
import_image() {
    local ref=$1
    "${builder[@]}" save "docker.io/$ref" | "${import[@]}" >/dev/null || die "could not import $ref into k3s"
    "${ctr[@]}" images label "docker.io/$ref" io.cri-containerd.pinned=pinned >/dev/null ||
        die "could not label $ref pinned in k3s"
}

# Keep the deployed image and the two before it; the rest only fill the disk.
prune_images() {
    local history=$records/$1-history keep old
    tail -n 3 "$history" > "$history.keep"
    keep=$(cat "$history.keep")
    sort -u "$history" | while read -r old; do
        grep -qxF "$old" <<<"$keep" && continue
        "${ctr[@]}" images rm "docker.io/$old" >/dev/null 2>&1 || true
        "${builder[@]}" image rm "docker.io/$old" >/dev/null 2>&1 || true
    done
    mv "$history.keep" "$history"
}

dirty_stall() {
    python3 -I - "$vmstat" <<'PY'
import sys
values = {}
try:
    with open(sys.argv[1]) as f:
        for line in f:
            parts = line.split()
            if len(parts) == 2 and parts[0] in ("nr_dirty", "nr_writeback", "nr_dirty_background_threshold", "nr_dirty_threshold"):
                values[parts[0]] = int(parts[1])
    dirty = values["nr_dirty"]
    writeback = values["nr_writeback"]
    background = values["nr_dirty_background_threshold"]
    threshold = values["nr_dirty_threshold"]
except Exception:
    sys.exit(1)
if threshold <= background or threshold <= 0:
    sys.exit(1)
point = background + (threshold - background) // 2
pending = dirty + writeback
if pending <= point:
    sys.exit(1)
print(f"disk write backlog {pending} pages (nr_dirty {dirty} + nr_writeback {writeback}) above {point} (between nr_dirty_background_threshold {background} and nr_dirty_threshold {threshold})")
PY
}

wait_disk_writes() {
    local kind=$1 reason wait=${K8S_DEV_DIRTY_WAIT:-180} poll=${K8S_DEV_DIRTY_POLL:-5} attempts attempt
    reason=$(dirty_stall || true)
    [ -n "$reason" ] || return 0
    case $poll in ''|*[!0-9]*|0) poll=1 ;; esac
    case $wait in ''|*[!0-9]*) wait=180 ;; esac
    attempts=$(((wait + poll - 1) / poll))
    echo "k8s-dev: $kind not deployed: $reason; waiting up to ${wait}s for dirty pages to write back" >&2
    for ((attempt = 0; attempt < attempts; attempt++)); do
        sleep "$poll"
        reason=$(dirty_stall || true)
        [ -n "$reason" ] || return 0
    done
    echo "k8s-dev: $kind not deployed: $reason; still stalled after ${wait}s" >&2
    return 1
}

roll_out() {
    local kind=$1 ref=$2 revision=${3:-} previous previous_revision
    previous=$(cat "$records/$kind-image" 2>/dev/null || true)
    previous_revision=$(cat "$records/$kind-revision" 2>/dev/null || true)
    import_image "$ref"
    wait_disk_writes "$kind" || return 1
    printf '%s\n' "$ref" > "$records/$kind-image"
    [ -z "$revision" ] || printf '%s\n' "$revision" > "$records/$kind-revision"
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
            if [ -n "$previous_revision" ]; then
                printf '%s\n' "$previous_revision" > "$records/$kind-revision"
            else
                rm -f "$records/$kind-revision"
            fi
            cmd_apply >/dev/null
            wait_rollout "$kind" || true
        fi
        return 1
    fi
    printf '%s\n' "$ref" >> "$records/$kind-history"
    prune_images "$kind"
    echo "$kind running $ref"
}

build_backend_image() {
    local binary=$1 revision=$2 ctx ref
    ctx=$(mktemp -d)
    cp "$binary" "$ctx/viptv-server"
    printf '%s\n' "$revision" > "$ctx/REVISION"
    ref=viptv/backend:${revision:0:12}-$(sha256sum "$binary" | cut -c1-8)
    if ! "${builder[@]}" build -q -t "docker.io/$ref" -f "$manifests/backend.Dockerfile" "$ctx" >/dev/null; then
        rm -rf "$ctx"
        return 1
    fi
    rm -rf "$ctx"
    printf '%s\n' "$ref"
}

build_gateway_image() {
    local checkout=$1 revision=$2 ctx ref
    ctx=$(mktemp -d)
    if ! git -C "$checkout" archive "$revision" 2>/dev/null | tar -x -C "$ctx" 2>/dev/null; then
        rm -rf "$ctx"
        return 1
    fi
    ref=viptv/playback-gateway:${revision:0:12}
    if ! "${builder[@]}" build -t "docker.io/$ref" "$ctx" >/dev/null; then
        rm -rf "$ctx"
        return 1
    fi
    rm -rf "$ctx"
    printf '%s\n' "$ref"
}

cmd_deploy_backend() {
    local binary=${1:?usage: deploy-backend <binary> <revision>} revision=${2:?usage: deploy-backend <binary> <revision>} ref
    [ -x "$binary" ] || die "no backend binary at $binary" 2
    mkdir -p "$records"
    ref=$(build_backend_image "$binary" "$revision") || die "backend image build failed"
    roll_out backend "$ref" "$revision"
}

cmd_deploy_gateway() {
    local checkout=${1:?usage: deploy-gateway <checkout> <revision>} revision=${2:?usage: deploy-gateway <checkout> <revision>} ref
    mkdir -p "$records"
    ref=$(build_gateway_image "$checkout" "$revision") || die "gateway image build failed"
    roll_out gateway "$ref" "$revision"
}

recorded_revision() {
    local kind=$1 ref=$2 revision tag
    revision=$(cat "$records/$kind-revision" 2>/dev/null || true)
    if [ -n "$revision" ]; then printf '%s\n' "$revision"; return 0; fi
    tag=${ref##*:}
    printf '%s\n' "${tag%%-*}"
}

build_from_recorded() {
    local kind=$1 ref=$2 revision=$3 binary have built
    case $kind in
    backend)
        binary=$KMP_STATE/bin/viptv-server
        [ -x "$binary" ] || return 1
        have=$(cat "$KMP_STATE/bin/REVISION" 2>/dev/null || true)
        [ "${have#"$revision"}" != "$have" ] || return 1
        [ "viptv/backend:${have:0:12}-$(sha256sum "$binary" | cut -c1-8)" = "$ref" ] || return 1
        built=$(build_backend_image "$binary" "$have") || return 1
        ;;
    gateway)
        [ "viptv/playback-gateway:${revision:0:12}" = "$ref" ] || return 1
        built=$(build_gateway_image "${KMP_ROOT:-$ORG_ROOT}/playback-gateway" "$revision") || return 1
        ;;
    esac
    [ "$built" = "$ref" ]
}

rebuild_hint() {
    local kind=$1 revision=$3
    case $kind in
    backend) echo "build viptv-server at $revision and run: scripts/agents/k8s-dev.sh deploy-backend <binary> $revision" ;;
    gateway) echo "run: scripts/agents/k8s-dev.sh deploy-gateway ${KMP_ROOT:-$ORG_ROOT}/playback-gateway $revision" ;;
    esac
}

disk_alert() {
    local node config rootfs
    node=$(k get deploy backend -o jsonpath='{.spec.template.spec.nodeSelector.kubernetes\.io/hostname}' 2>/dev/null || true)
    [ -n "$node" ] || node=$("${kubectl[@]}" get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [ -n "$node" ] || return 0
    config=$("${kubectl[@]}" get --raw "/api/v1/nodes/$node/proxy/configz" 2>/dev/null || true)
    [ -n "$config" ] || return 0
    rootfs=/
    [ -d /var/lib/kubelet ] && rootfs=/var/lib/kubelet
    printf '%s' "$config" | python3 -I -c '
import json, os, re, sys
node, rootfs = sys.argv[1], sys.argv[2]
try:
    hard = json.load(sys.stdin)["kubeletconfig"]["evictionHard"]["nodefs.available"]
except Exception:
    sys.exit(0)
st = os.statvfs(rootfs)
total = os.environ.get("K8S_DEV_DISK_TOTAL_BYTES")
free = os.environ.get("K8S_DEV_DISK_FREE_BYTES")
total = int(total) if total else st.f_frsize * st.f_blocks
free = int(free) if free else st.f_frsize * st.f_bavail
m = re.fullmatch(r"([0-9.]+)%", hard)
if m:
    limit = total * float(m.group(1)) / 100
else:
    m = re.fullmatch(r"([0-9.]+)([KMGTPE]i?)?", hard)
    if not m:
        sys.exit(0)
    units = {"Ki": 1024, "Mi": 1024**2, "Gi": 1024**3, "Ti": 1024**4, "Pi": 1024**5, "Ei": 1024**6,
             "K": 1000, "M": 1000**2, "G": 1000**3, "T": 1000**4, "P": 1000**5, "E": 1000**6}
    limit = float(m.group(1)) * units.get(m.group(2) or "", 1)
margin = max(10 * 1024**3, limit * 0.2)
tail = f"(nodefs.available {hard} on {node})"
if free <= limit:
    print(f"disk free {free / 1024**3:.1f} GiB at or below the kubelet eviction limit {limit / 1024**3:.1f} GiB {tail}")
elif free <= limit + margin:
    print(f"disk free {free / 1024**3:.1f} GiB, {(free - limit) / 1024**3:.1f} GiB above the kubelet eviction limit {limit / 1024**3:.1f} GiB {tail}")
' "$node" "$rootfs"
}

check_health() {
    local alerts=() d spec ready since now age disk dirty joined
    now=${K8S_DEV_NOW:-$(date +%s)}
    for d in backend gateway; do
        spec=$(k get deploy "$d" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
        [ -n "$spec" ] || continue
        ready=$(k get deploy "$d" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
        if [ "${spec:-0}" -gt 0 ] && [ "${ready:-0}" -lt 1 ]; then
            since=$(cat "$records/$d-unready-since" 2>/dev/null || true)
            if [ -z "$since" ]; then
                mkdir -p "$records"
                printf '%s\n' "$now" > "$records/$d-unready-since"
                since=$now
            fi
            age=$((now - since))
            [ "$age" -ge 180 ] && alerts+=("$d has no ready pod for $((age / 60))m")
        else
            rm -f "$records/$d-unready-since"
        fi
    done
    disk=$(disk_alert || true)
    [ -n "$disk" ] && alerts+=("$disk")
    dirty=$(dirty_stall || true)
    [ -n "$dirty" ] && alerts+=("$dirty")
    if [ "${#alerts[@]}" -gt 0 ]; then
        printf -v joined '%s; ' "${alerts[@]}"
        echo "k8s-dev: ${joined%; }"
    fi
}

cmd_ensure_images() {
    local kind ref revision images
    if ! images=$("${ctr[@]}" images ls -q 2>/dev/null); then
        echo "k8s-dev: could not read the k3s image list; importing nothing" >&2
        return 1
    fi
    for kind in backend gateway; do
        [ -s "$records/$kind-image" ] || continue
        ref=$(cat "$records/$kind-image")
        if grep -qxF "docker.io/$ref" <<<"$images"; then continue; fi
        revision=$(recorded_revision "$kind" "$ref")
        if "${builder[@]}" image inspect "docker.io/$ref" >/dev/null 2>&1; then
            import_image "$ref"
            echo "k8s-dev: restored $kind $ref from the builder"
        elif build_from_recorded "$kind" "$ref" "$revision"; then
            import_image "$ref"
            echo "k8s-dev: rebuilt and restored $kind $ref from commit $revision"
        else
            echo "k8s-dev: $kind image $ref is missing from k3s and the builder; $(rebuild_hint "$kind" "$ref" "$revision")" >&2
            return 1
        fi
    done
    check_health
}

cmd_gateway_image() {
    local ref id
    ref=$(cat "$records/gateway-image" 2>/dev/null) || die "no gateway image recorded" 2
    id=$("${builder[@]}" image inspect --format '{{.Id}}' "docker.io/$ref" 2>/dev/null) ||
        die "$ref is not in the builder's store; $(rebuild_hint gateway "$ref" "$(recorded_revision gateway "$ref")")" 2
    echo "sha256:${id#sha256:}"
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
    ensure-images) cmd_ensure_images ;;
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
    *) sed -n '2,37p' "$0"; exit 2 ;;
esac
