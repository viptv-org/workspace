#!/usr/bin/env bash
# Checks k8s-dev.sh against a fake kubectl, ctr, podman, sudo, docker and
# cloudflared: the tracked manifests carry no hostnames or tunnel ids; rendering
# fills every placeholder; every workload is pinned to the amd64 node, uses local
# images and has startup, readiness and liveness probes; apply builds the Secrets
# from the private env files without putting a value on a command line, leaves
# the Ingresses alone until expose and removes Failed or Evicted pods; put stays
# inside the volume; rollback removes the Ingresses before it points DNS back at
# the named tunnel and never deletes it; deploy pins imported images and still
# prunes old ones; gateway-image reads the image ID from the builder alone;
# ensure-images restores missing images from the builder or the recorded commit,
# reports unready deployments, disk near the kubelet limit and stalled disk
# writes, and stays silent when all is well; deploy waits out a disk write stall
# before touching records or the Deployment and fails without changing them if
# it persists; the restore after a failed rollout never waits for the disk.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../k8s-dev.sh
manifests=$here/../../../deploy/k8s
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
git() { command git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

state=$tmp/state gateway_state=$tmp/gateway
mkdir -p "$state/k8s" "$gateway_state" "$tmp/bin" "$tmp/org/.kmp-dev"
cat > "$tmp/config.env" <<EOF
KMP_STATE=$state
KMP_ROOT=$tmp/org
KMP_HOSTNAME=kmp.test.invalid
KMP_GATEWAY_HOSTNAME=gw.test.invalid
KMP_TUNNEL=named-tunnel
KMP_TMUX=kmp-test
KMP_ANDROID_PACKAGE=dev.example.app
KMP_ANDROID_CERT_SHA256=AA:BB
EOF
printf "VIPTV_SECRETS_KEYRING='{\"active\":\"k\",\"keys\":{\"k\":\"keyring-secret-value\"}}'\nSIMKL_CLIENT_SECRET=simkl-secret-value\n" > "$state/private.env"
printf 'API_KEY=gateway-secret-value\nMEDIA_SPOOL_SIZE=2g\nTORRENT_ENABLED=true\n' > "$gateway_state/env"

cat > "$tmp/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$FAKE_LOG"
args=" $* "
if [ "${3:-}" = exec ] && [ "${4:-}" = deploy/backend ]; then
    shift 6
    if [ "$1" = rm ]; then
        rm -f "$FAKE_DIR/pv/$(basename "$3")"
        exit 0
    fi
    out=$(basename "${!#}")
    f=$FAKE_DIR/pv/$out
    python3 -I -c 'import sqlite3, sys
sqlite3.connect(sys.argv[1]).backup(sqlite3.connect(sys.argv[2]))' "$FAKE_DIR/pv/data/viptv.sqlite" "$f" || exit 1
    [ -z "${FAKE_BACKUP_CORRUPT:-}" ] || printf 'not sqlite' > "$f"
    printf '%s %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$(stat -c %s "$f")"
    exit 0
fi
case "$args" in
    *" create secret generic "*)
        name=$(sed -E 's/.* generic ([^ ]+) .*/\1/' <<<"$args")
        file=$(sed -E 's/.*--from-env-file=([^ ]+) .*/\1/' <<<"$args")
        cp "$file" "$FAKE_DIR/secret-$name.env"
        echo "kind: Secret" ;;
    *" apply -f - "*) n=$(ls "$FAKE_DIR" | grep -c '^applied-'); cat > "$FAKE_DIR/applied-$((n + 1))" ;;
    *" get ingress backend "*) [ -n "${FAKE_EXPOSED:-}" ] && echo ingress.networking.k8s.io/backend ;;
    *" get deploy backend "*nodeSelector*) echo threaderipper-server-nvme ;;
    *" get nodes "*) echo threaderipper-server-nvme ;;
    *" get --raw "*proxy/configz*) [ -f "$FAKE_DIR/configz.json" ] && cat "$FAKE_DIR/configz.json" || exit 1 ;;
    *" get deploy backend "*"spec.replicas"*) echo "${FAKE_BACKEND_REPLICAS:-1}" ;;
    *" get deploy gateway "*"spec.replicas"*) echo "${FAKE_GATEWAY_REPLICAS:-1}" ;;
    *" get deploy backend "*"readyReplicas"*) echo "${FAKE_BACKEND_READY:-${FAKE_READY:-1}}" ;;
    *" get deploy gateway "*"readyReplicas"*) echo "${FAKE_GATEWAY_READY:-${FAKE_READY:-1}}" ;;
    *" get deploy "*"readyReplicas"*) echo "${FAKE_READY:-1}" ;;
    *" rollout status "*)
        if [ -n "${FAKE_ROLLOUT_FAIL:-}" ] && [ ! -e "$FAKE_DIR/rollout-failed-once" ]; then
            touch "$FAKE_DIR/rollout-failed-once"
            [ -z "${FAKE_ROLLOUT_FAIL_STALLS:-}" ] || cp "$FAKE_DIR/stalled.vmstat" "$FAKE_DIR/vmstat"
            exit 1
        fi ;;
    *" get pods -o jsonpath="*) [ -f "$FAKE_DIR/pods.txt" ] && cat "$FAKE_DIR/pods.txt" ;;
    *" delete pod "*)
        pod=$(sed -E 's/.* delete pod ([^ ]+).*/\1/' <<<"$args")
        if [ -f "$FAKE_DIR/pods.txt" ]; then
            grep -v "^$pod " "$FAKE_DIR/pods.txt" > "$FAKE_DIR/pods.tmp" || true
            mv "$FAKE_DIR/pods.tmp" "$FAKE_DIR/pods.txt"
        fi ;;
    *" get pvc backend-state "*) echo pvc-1 ;;
    *" get pv pvc-1 "*) echo "$FAKE_DIR/pv" ;;
esac
exit 0
EOF
cat > "$tmp/bin/log" <<'EOF'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$FAKE_LOG"
EOF
cat > "$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$FAKE_LOG"
case "$1" in
    bash) shift; "$FAKE_DIR/bin/run-unprivileged" "$@" ;;
    test) shift; test "$@" ;;
    cat)
        shift
        if [ -n "${FAKE_CAT_CORRUPT_ONCE:-}" ] && [ ! -e "$FAKE_DIR/corrupted" ]; then
            touch "$FAKE_DIR/corrupted"
            printf 'short'
            exit 0
        fi
        cat "$@" ;;
    rm) shift; rm -f "$@" ;;
esac
EOF
cat > "$tmp/bin/run-unprivileged" <<'EOF'
#!/usr/bin/env bash
script=${2//chown -R 1000:1000/true}
bash -c "$script" "${@:3}"
EOF
cat > "$tmp/bin/sqlite3" <<'EOF'
#!/usr/bin/env bash
echo "the host has no sqlite3 command" >&2
exit 127
EOF
cat > "$tmp/bin/cloudflared" <<'EOF'
#!/usr/bin/env bash
echo "cloudflared $*" >> "$FAKE_LOG"
EOF
cat > "$tmp/bin/ctr" <<'EOF'
#!/usr/bin/env bash
echo "ctr $*" >> "$FAKE_LOG"
case "$*" in
    "images ls -q")
        [ -z "${FAKE_CTR_LIST_FAIL:-}" ] || exit 1
        [ -f "$FAKE_DIR/ctr-images" ] && cat "$FAKE_DIR/ctr-images" ;;
    "images label "*) [ -z "${FAKE_LABEL_FAIL:-}" ] || exit 1 ;;
    "images rm "*)
        ref=${*##* }
        if [ -f "$FAKE_DIR/ctr-images" ]; then
            grep -vxF "$ref" "$FAKE_DIR/ctr-images" > "$FAKE_DIR/ctr.tmp" || true
            mv "$FAKE_DIR/ctr.tmp" "$FAKE_DIR/ctr-images"
        fi ;;
esac
exit 0
EOF
cat > "$tmp/bin/import" <<'EOF'
#!/usr/bin/env bash
echo "import $*" >> "$FAKE_LOG"
line=$(cat)
case $line in
    docker.io/*)
        grep -qxF "$line" "$FAKE_DIR/ctr-images" 2>/dev/null || printf '%s\n' "$line" >> "$FAKE_DIR/ctr-images" ;;
esac
exit 0
EOF
cat > "$tmp/bin/podman" <<'EOF'
#!/usr/bin/env bash
echo "podman $*" >> "$FAKE_LOG"
case "$1" in
    save)
        grep -qxF "$2" "$FAKE_DIR/builder-images" 2>/dev/null || exit 1
        printf '%s\n' "$2" ;;
    image)
        case "$2" in
            inspect)
                grep -qxF "${!#}" "$FAKE_DIR/builder-images" 2>/dev/null || exit 1
                echo 0123456789abcdef ;;
            rm)
                ref=$3
                if [ -f "$FAKE_DIR/builder-images" ]; then
                    grep -vxF "$ref" "$FAKE_DIR/builder-images" > "$FAKE_DIR/builder.tmp" || true
                    mv "$FAKE_DIR/builder.tmp" "$FAKE_DIR/builder-images"
                fi ;;
        esac ;;
    build)
        [ -z "${FAKE_BUILD_FAIL:-}" ] || exit 1
        ref=""; prev=""
        for a in "$@"; do [ "$prev" = "-t" ] && ref=$a; prev=$a; done
        grep -qxF "$ref" "$FAKE_DIR/builder-images" 2>/dev/null || printf '%s\n' "$ref" >> "$FAKE_DIR/builder-images" ;;
esac
exit 0
EOF
cat > "$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "sleep $*" >> "$FAKE_LOG"
if [ -n "${FAKE_SLEEP_CLEAR_VMSTAT:-}" ] && [ ! -e "$FAKE_DIR/cleared-once" ]; then
    touch "$FAKE_DIR/cleared-once"
    cp "$FAKE_DIR/calm.vmstat" "$FAKE_DIR/vmstat"
fi
EOF
chmod +x "$tmp/bin/"*
for t in docker systemctl; do ln -s "$tmp/bin/log" "$tmp/bin/$t"; done
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"1Mi"}}}\n' > "$tmp/configz.json"
mkdir -p "$tmp/pv/data" "$tmp/tmpdir"
python3 -I -c 'import sqlite3, sys
sqlite3.connect(sys.argv[1]).executescript("create table t(x); insert into t values (1), (2);")' "$tmp/pv/data/viptv.sqlite"
rows() { python3 -I -c 'import sqlite3, sys
print(sqlite3.connect(sys.argv[1]).execute("select count(*) from t").fetchone()[0])' "$1"; }
calm_vmstat() {
    printf 'nr_dirty 100\nnr_writeback 20\nnr_dirty_background_threshold 600\nnr_dirty_threshold 1200\n' > "$tmp/calm.vmstat"
    cp "$tmp/calm.vmstat" "$tmp/vmstat"
}
stalled_vmstat() {
    printf 'nr_dirty 1600\nnr_writeback 100\nnr_dirty_background_threshold 600\nnr_dirty_threshold 1200\n' > "$tmp/stalled.vmstat"
    cp "$tmp/stalled.vmstat" "$tmp/vmstat"
}
calm_vmstat
export PATH=$tmp/bin:$PATH
now=1767225600 disk_total=200 disk_free=100

export TMPDIR=$tmp/tmpdir FAKE_LOG=$tmp/log FAKE_DIR=$tmp K8S_DEV_CONFIG=$tmp/config.env DEV_GATEWAY_STATE=$gateway_state \
    K8S_DEV_KUBECTL=$tmp/bin/kubectl K8S_DEV_SUDO=$tmp/bin/sudo K8S_DEV_DOCKER=$tmp/bin/docker K8S_DEV_BUILDER=$tmp/bin/podman \
    K8S_DEV_CTR=$tmp/bin/ctr K8S_DEV_IMPORT=$tmp/bin/import K8S_DEV_CLOUDFLARED=$tmp/bin/cloudflared K8S_DEV_SYSTEMCTL=$tmp/bin/systemctl \
    K8S_DEV_NOW=$now K8S_DEV_DISK_TOTAL_BYTES=$((disk_total * 1024 ** 3)) K8S_DEV_DISK_FREE_BYTES=$((disk_free * 1024 ** 3)) \
    K8S_DEV_VMSTAT=$tmp/vmstat K8S_DEV_DIRTY_WAIT=4 K8S_DEV_DIRTY_POLL=1
run() { : > "$FAKE_LOG"; out=$(timeout 30 "$script" "$@" 2>&1); code=$?; }

echo "tracked manifests carry no private values:"
if grep -nE '[a-z0-9-]+\.(com|tech|gay|app|llc|net|org)\b|cfargotunnel|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-' "$manifests"/*; then
    fail "a hostname or tunnel id is inlined in deploy/k8s"
fi

echo "apply refuses before both images exist:"
run apply
[ $code = 2 ] || fail "apply without images exited $code: $out"
grep -q 'apply -f' "$FAKE_LOG" && fail "apply without images sent manifests"

printf 'viptv/backend:aaaa-1\n' > "$state/k8s/backend-image"
printf 'viptv/playback-gateway:bbbb\n' > "$state/k8s/gateway-image"

echo "render:"
run render
[ $code = 0 ] || fail "render exited $code: $out"
grep -q '\${' <<<"$out" && fail "render left a placeholder: $(grep '\${' <<<"$out")"
printf '%s\n' "$out" > "$tmp/rendered.yaml"
"$script" render ingress > "$tmp/ingress.yaml"
python3 -I - "$tmp/rendered.yaml" "$tmp/ingress.yaml" <<'PY' || fail "rendered manifests break a workload rule"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
ingress = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
bad = []
for d in docs:
    if d["kind"] != "Namespace" and d["metadata"].get("namespace") != "viptv":
        bad.append(f'{d["kind"]}/{d["metadata"]["name"]} outside viptv')
deploys = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Deployment"}
if set(deploys) != {"backend", "gateway"}:
    bad.append(f"deployments {sorted(deploys)}")
for name, d in deploys.items():
    spec = d["spec"]["template"]["spec"]
    if d["spec"]["strategy"]["type"] != "Recreate":
        bad.append(f"{name} strategy")
    if spec.get("nodeSelector", {}).get("kubernetes.io/hostname") != "threaderipper-server-nvme":
        bad.append(f"{name} not pinned")
    for c in spec.get("initContainers", []) + spec["containers"]:
        if c.get("imagePullPolicy") != "IfNotPresent":
            bad.append(f"{name}/{c['name']} pull policy")
        if not c["image"].startswith("viptv/"):
            bad.append(f"{name}/{c['name']} image {c['image']}")
        sc = c.get("securityContext", {})
        if not sc.get("readOnlyRootFilesystem") or sc.get("allowPrivilegeEscalation") is not False:
            bad.append(f"{name}/{c['name']} hardening")
    for c in spec["containers"]:
        for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
            if probe not in c:
                bad.append(f"{name}/{c['name']} has no {probe}")
gw = deploys["gateway"]["spec"]["template"]["spec"]
spools = {v["name"]: v["emptyDir"] for v in gw["volumes"] if "emptyDir" in v}
if spools.get("media", {}).get("sizeLimit") != "2Gi" or spools.get("media", {}).get("medium") != "Memory":
    bad.append(f"media spool {spools.get('media')}")
if spools.get("torrent-cache", {}).get("medium") != "Memory":
    bad.append("torrent cache not in memory")
if gw["securityContext"].get("runAsUser") != 10001:
    bad.append("gateway uid")
backend_env = {e["name"]: e.get("value") for e in deploys["backend"]["spec"]["template"]["spec"]["containers"][0]["env"]}
if backend_env.get("VIPTV_AUTH_ORIGIN") != "https://kmp.test.invalid":
    bad.append(f"auth origin {backend_env.get('VIPTV_AUTH_ORIGIN')}")
hosts = {i["metadata"]["name"]: (i["spec"]["ingressClassName"], i["spec"]["rules"][0]["host"]) for i in ingress}
if hosts != {"backend": ("cloudflare-tunnel", "kmp.test.invalid"), "gateway": ("cloudflare-tunnel", "gw.test.invalid")}:
    bad.append(f"ingresses {hosts}")
for b in bad:
    print("  " + b)
sys.exit(1 if bad else 0)
PY

echo "apply:"
rm -f "$tmp"/applied-* "$tmp"/secret-*
run apply
[ $code = 0 ] || fail "apply exited $code: $out"
grep -q 'secret-value' "$FAKE_LOG" && fail "a secret value reached a command line or the output"
grep -q 'secret-value' <<<"$out" && fail "apply printed a secret value"
grep -qx 'VIPTV_SECRETS_KEYRING={"active":"k","keys":{"k":"keyring-secret-value"}}' "$tmp/secret-backend-env.env" ||
    fail "the keyring reached the Secret quoted or changed: $(cut -c1-30 "$tmp/secret-backend-env.env")"
grep -qx 'API_KEY=gateway-secret-value' "$tmp/secret-gateway-env.env" || fail "the gateway Secret lost API_KEY"
grep -q 'kind: Ingress' "$tmp"/applied-* && fail "apply exposed the hostnames before expose"
[ -z "$(ls -A "$TMPDIR")" ] || fail "apply left a plaintext env file behind: $(ls -A "$TMPDIR")"
FAKE_EXPOSED=1 run apply
grep -q 'kind: Ingress' "$tmp"/applied-* || fail "apply dropped the Ingresses of an exposed namespace"

echo "apply removes leftover Failed and Evicted pods:"
printf 'backend-old Failed Evicted\nbackend-crash Failed Error\ngateway-done Succeeded \nbackend-live Running \n' > "$tmp/pods.txt"
run apply
[ $code = 0 ] || fail "apply with leftover pods exited $code: $out"
grep -q 'kubectl -n viptv delete pod backend-old --ignore-not-found' "$FAKE_LOG" || fail "apply kept an Evicted pod: $(cat "$FAKE_LOG")"
grep -q 'kubectl -n viptv delete pod backend-crash --ignore-not-found' "$FAKE_LOG" || fail "apply kept a Failed pod: $(cat "$FAKE_LOG")"
grep -q 'delete pod gateway-done' "$FAKE_LOG" && fail "apply deleted a Succeeded pod"
grep -q 'delete pod backend-live' "$FAKE_LOG" && fail "apply deleted a Running pod"
rm -f "$tmp/pods.txt"

echo "put:"
mkdir -p "$tmp/web-src" && echo new > "$tmp/web-src/REVISION"
mkdir -p "$tmp/pv/web" && echo old > "$tmp/pv/web/REVISION"
run put "$tmp/web-src" web
[ $code = 0 ] || fail "put exited $code: $out"
[ "$(cat "$tmp/pv/web/REVISION")" = new ] || fail "put did not replace the directory"
[ ! -e "$tmp/pv/web.old" ] && [ ! -e "$tmp/pv/web.new" ] || fail "put left a staging directory"
run put "$tmp/web-src" ../escape
[ $code = 2 ] || fail "put accepted a name outside the volume ($code)"

echo "backup-db:"
run backup-db "$tmp/backups/db.sqlite"
[ $code = 0 ] || fail "backup-db exited $code: $out"
[ "$(rows "$tmp/backups/db.sqlite")" = 2 ] || fail "backup-db did not copy the online backup: $out"
[ "$(stat -c %a "$tmp/backups/db.sqlite")" = 600 ] || fail "the backup is readable by others"
[ -z "$(find "$tmp/pv" -maxdepth 1 -name '.backup-*' -print -quit)" ] || fail "backup-db left a temp backup on the volume"
rm -f "$tmp/corrupted"
FAKE_CAT_CORRUPT_ONCE=1 run backup-db "$tmp/backups/db-retry.sqlite"
[ $code = 0 ] || fail "backup-db did not retry a failed copy: $out"
[ "$(rows "$tmp/backups/db-retry.sqlite")" = 2 ] || fail "backup-db retried with a bad copy"
[ -z "$(find "$tmp/pv" -maxdepth 1 -name '.backup-*' -print -quit)" ] || fail "a retried backup left a temp backup on the volume"
FAKE_BACKUP_CORRUPT=1 run backup-db "$tmp/backups/bad.sqlite"
[ $code != 0 ] || fail "backup-db accepted a backup that failed integrity_check"
[ ! -e "$tmp/backups/bad.sqlite" ] || fail "backup-db kept a backup that failed integrity_check"
[ -z "$(find "$tmp/pv" -maxdepth 1 -name '.backup-*' -print -quit)" ] || fail "a failed backup left a temp backup on the volume"

echo "rollback:"
mkdir -p "$state/data" && echo old-host-db > "$state/data/viptv.sqlite"
printf '#!/bin/sh\necho k8s\n' > "$tmp/org/.kmp-dev/kmp.sh"
printf '#!/bin/sh\necho tmux\n' > "$tmp/org/.kmp-dev/kmp.sh.pre-k8s"
chmod +x "$tmp/org/.kmp-dev/"*
: > "$FAKE_LOG"
FAKE_READY=0 timeout 30 "$script" rollback > "$tmp/rollback.out" 2>&1 || fail "rollback failed: $(cat "$tmp/rollback.out")"
first_dns=$(grep -n '^cloudflared tunnel route dns' "$FAKE_LOG" | head -1 | cut -d: -f1)
ingress_gone=$(grep -n 'delete ingress backend gateway' "$FAKE_LOG" | head -1 | cut -d: -f1)
[ -n "$ingress_gone" ] && [ -n "$first_dns" ] && [ "$ingress_gone" -lt "$first_dns" ] ||
    fail "rollback routed DNS before removing the Ingresses: $(cat "$FAKE_LOG")"
grep -q 'route dns named-tunnel kmp.test.invalid' "$FAKE_LOG" && grep -q 'route dns named-tunnel gw.test.invalid' "$FAKE_LOG" ||
    fail "rollback did not route both hostnames to the named tunnel"
grep -qE 'tunnel (delete|cleanup)' "$FAKE_LOG" && fail "rollback deleted the named tunnel"
grep -q 'delete namespace\|delete pvc' "$FAKE_LOG" && fail "rollback deleted cluster state"
[ "$("$tmp/org/.kmp-dev/kmp.sh")" = tmux ] || fail "rollback did not restore the tmux kmp.sh"
grep -q 'systemctl restart viptv-kmp.service' "$FAKE_LOG" || fail "rollback did not start the tmux instance"
ls -d "$state"/data.pre-rollback-* >/dev/null 2>&1 || fail "rollback overwrote the old host database instead of keeping it"
[ "$(rows "$state/data/viptv.sqlite")" = 2 ] || fail "rollback did not copy the cluster database back to the host"

reset_records() {
    rm -f "$state/k8s"/*-revision "$state/k8s"/*-unready-since "$tmp/pods.txt" "$tmp/cleared-once" "$tmp/rollout-failed-once"
    printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"1Mi"}}}\n' > "$tmp/configz.json"
    calm_vmstat
}
ref_b=viptv/backend:111111111111-aaaaaaaa
ref_g=viptv/playback-gateway:222222222222

echo "ensure-images is silent when all is well:"
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\ndocker.io/%s\n' "$ref_b" "$ref_g" > "$tmp/ctr-images"
: > "$tmp/builder-images"
run ensure-images
[ $code = 0 ] || fail "a healthy ensure-images exited $code: $out"
[ -z "$out" ] || fail "a healthy ensure-images printed: $out"
grep -qE 'images (label|rm)|podman (build|save)|^import ' "$FAKE_LOG" && fail "a healthy ensure-images changed the image stores: $(cat "$FAKE_LOG")"
[ -z "$(find "$state/k8s" -name '*-unready-since' -print -quit)" ] || fail "a healthy ensure-images left an unhealthy marker"

echo "ensure-images re-imports a deployed image missing from k3s and pins it:"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/ctr-images"
printf 'docker.io/%s\n' "$ref_b" > "$tmp/builder-images"
run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
grep -q 'restored backend viptv/backend' <<<"$out" || fail "ensure-images did not report the restore: $out"
grep -qF "ctr images label docker.io/$ref_b io.cri-containerd.pinned=pinned" "$FAKE_LOG" ||
    fail "a restored image was not pinned: $(cat "$FAKE_LOG")"
grep -qxF "docker.io/$ref_b" "$tmp/ctr-images" || fail "the restored image is not in k3s"

echo "a failed label is an error:"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/ctr-images"
printf 'docker.io/%s\n' "$ref_b" > "$tmp/builder-images"
FAKE_LABEL_FAIL=1 run ensure-images
[ $code != 0 ] || fail "ensure-images ignored a failed label: $out"
grep -q 'could not label' <<<"$out" || fail "a failed label was silent or unclear: $out"

echo "a failed image list aborts without importing:"
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/ctr-images"
printf 'docker.io/%s\n' "$ref_b" > "$tmp/builder-images"
FAKE_CTR_LIST_FAIL=1 run ensure-images
[ $code != 0 ] || fail "a failing image list was read as healthy: $out"
[ "$(wc -l <<<"$out")" = 1 ] || fail "expected one line when the image list cannot be read: $out"
grep -q 'could not read the k3s image list' <<<"$out" || fail "the image list failure is unclear: $out"
grep -qE '^podman (save|build)|^import ' "$FAKE_LOG" && fail "a failed image list still imported: $(cat "$FAKE_LOG")"

echo "ensure-images rebuilds a missing gateway from the recorded commit:"
gateway_src=$tmp/org/playback-gateway
git init -q "$gateway_src"
echo service > "$gateway_src/main.go"
git -C "$gateway_src" add main.go
git -C "$gateway_src" commit -q -m gateway
gw_rev=$(git -C "$gateway_src" rev-parse HEAD)
ref_g=viptv/playback-gateway:${gw_rev:0:12}
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\n' "$ref_b" > "$tmp/ctr-images"
: > "$tmp/builder-images"
run ensure-images
[ $code = 0 ] || fail "gateway rebuild exited $code: $out"
grep -q 'rebuilt and restored gateway' <<<"$out" || fail "ensure-images did not report the gateway rebuild: $out"
grep -qF "podman build -t docker.io/$ref_g" "$FAKE_LOG" || fail "the gateway image was not rebuilt: $(cat "$FAKE_LOG")"
grep -qF "ctr images label docker.io/$ref_g io.cri-containerd.pinned=pinned" "$FAKE_LOG" || fail "the rebuilt gateway was not pinned"
grep -qxF "docker.io/$ref_g" "$tmp/ctr-images" || fail "the rebuilt gateway is not in k3s"

echo "ensure-images rebuilds a missing backend from the recorded commit's binary:"
mkdir -p "$state/bin"
printf '#!/bin/sh\necho backend\n' > "$state/bin/viptv-server"
chmod +x "$state/bin/viptv-server"
be_rev=1234567890abcdef
printf '%s\n' "$be_rev" > "$state/bin/REVISION"
ref_b=viptv/backend:${be_rev:0:12}-$(sha256sum "$state/bin/viptv-server" | cut -c1-8)
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/ctr-images"
: > "$tmp/builder-images"
run ensure-images
[ $code = 0 ] || fail "backend rebuild exited $code: $out"
grep -q 'rebuilt and restored backend' <<<"$out" || fail "ensure-images did not report the backend rebuild: $out"
grep -q "podman build -q -t docker.io/$ref_b -f .*/deploy/k8s/backend\.Dockerfile " "$FAKE_LOG" ||
    fail "the backend image was not rebuilt from the recorded binary: $(cat "$FAKE_LOG")"
grep -qxF "docker.io/$ref_b" "$tmp/ctr-images" || fail "the rebuilt backend is not in k3s"

echo "ensure-images names the command when it cannot rebuild a missing image:"
printf 'booted\n' > "$state/bin/REVISION"
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/ctr-images"
: > "$tmp/builder-images"
run ensure-images
[ $code != 0 ] || fail "ensure-images hid an unrepairable image: $out"
grep -q 'missing from k3s and the builder' <<<"$out" || fail "ensure-images did not say the image is unrepairable: $out"
grep -q "deploy-backend <binary>" <<<"$out" || fail "ensure-images did not name the command to run: $out"

echo "ensure-images reports an unready Deployment after the grace period:"
ref_b=viptv/backend:333333333333-bbbbbbbb
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\ndocker.io/%s\n' "$ref_b" "$ref_g" > "$tmp/ctr-images"
FAKE_BACKEND_READY=0 FAKE_GATEWAY_READY=1 run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ -z "$out" ] || fail "ensure-images reported before the grace period: $out"
[ -s "$state/k8s/backend-unready-since" ] || fail "ensure-images did not record when the backend stopped being ready"
printf '%s\n' "$((now - 300))" > "$state/k8s/backend-unready-since"
FAKE_BACKEND_READY=0 FAKE_GATEWAY_READY=1 run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ "$out" = "k8s-dev: backend has no ready pod for 5m" ] || fail "the unready alert is unclear: $out"
FAKE_BACKEND_READY=1 FAKE_GATEWAY_READY=1 run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ -z "$out" ] || fail "a recovered deployment still alerted: $out"
[ ! -e "$state/k8s/backend-unready-since" ] || fail "a recovered deployment kept its unhealthy marker"

echo "ensure-images reports disk near the kubelet eviction limit:"
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\ndocker.io/%s\n' "$ref_b" "$ref_g" > "$tmp/ctr-images"
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"%sMi"}}}\n' "$(( (disk_free + 2) * 1024 ))" > "$tmp/configz.json"
run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ "$out" = "k8s-dev: disk free ${disk_free}.0 GiB at or below the kubelet eviction limit $((disk_free + 2)).0 GiB (nodefs.available $(( (disk_free + 2) * 1024 ))Mi on threaderipper-server-nvme)" ] ||
    fail "an at-limit disk alert is unclear: $out"
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"%sMi"}}}\n' "$(( (disk_free - 2) * 1024 ))" > "$tmp/configz.json"
run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ "$out" = "k8s-dev: disk free ${disk_free}.0 GiB, 2.0 GiB above the kubelet eviction limit $((disk_free - 2)).0 GiB (nodefs.available $(( (disk_free - 2) * 1024 ))Mi on threaderipper-server-nvme)" ] ||
    fail "an above-limit disk warning is unclear: $out"
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"%sMi"}}}\n' "$(( (disk_free - 40) * 1024 ))" > "$tmp/configz.json"
run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ -z "$out" ] || fail "disk above the warning line still alerted: $out"

echo "ensure-images reports stalled disk writes next to the disk alert:"
reset_records
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'docker.io/%s\ndocker.io/%s\n' "$ref_b" "$ref_g" > "$tmp/ctr-images"
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"%sMi"}}}\n' "$(( (disk_free + 2) * 1024 ))" > "$tmp/configz.json"
stalled_vmstat
run ensure-images
[ $code = 0 ] || fail "ensure-images exited $code: $out"
[ "$out" = "k8s-dev: disk free ${disk_free}.0 GiB at or below the kubelet eviction limit $((disk_free + 2)).0 GiB (nodefs.available $(( (disk_free + 2) * 1024 ))Mi on threaderipper-server-nvme); disk write backlog 1700 pages (nr_dirty 1600 + nr_writeback 100) above 900 (between nr_dirty_background_threshold 600 and nr_dirty_threshold 1200)" ] ||
    fail "the disk and stall alerts are unclear: $out"
calm_vmstat
printf '{"kubeletconfig":{"evictionHard":{"nodefs.available":"1Mi"}}}\n' > "$tmp/configz.json"
run ensure-images
[ $code = 0 ] && [ -z "$out" ] || fail "calm disk writes still alerted: $out"

echo "deploy pins the imported image and still prunes old ones:"
reset_records
printf 'viptv/backend:old1\nviptv/backend:old2\nviptv/backend:old3\nviptv/backend:old4\n' > "$state/k8s/backend-history"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-history"
printf 'docker.io/%s\ndocker.io/viptv/backend:old1\ndocker.io/viptv/backend:old2\n' "$ref_g" > "$tmp/ctr-images"
: > "$tmp/builder-images"
mkdir -p "$tmp/deploy"
printf '#!/bin/sh\necho hi\n' > "$tmp/deploy/viptv-server"
chmod +x "$tmp/deploy/viptv-server"
be_rev=abcdefabcdef1234
ref_b=viptv/backend:${be_rev:0:12}-$(sha256sum "$tmp/deploy/viptv-server" | cut -c1-8)
run deploy-backend "$tmp/deploy/viptv-server" "$be_rev"
[ $code = 0 ] || fail "deploy-backend exited $code: $out"
[ "$(cat "$state/k8s/backend-image")" = "$ref_b" ] || fail "deploy-backend recorded $(cat "$state/k8s/backend-image")"
grep -qF "ctr images label docker.io/$ref_b io.cri-containerd.pinned=pinned" "$FAKE_LOG" || fail "deploy-backend did not pin its image: $(cat "$FAKE_LOG")"
grep -qF "ctr images rm docker.io/viptv/backend:old1" "$FAKE_LOG" || fail "prune did not remove the oldest k3s image: $(cat "$FAKE_LOG")"
grep -qF "ctr images rm docker.io/viptv/backend:old2" "$FAKE_LOG" || fail "prune did not remove the second oldest k3s image: $(cat "$FAKE_LOG")"
grep -qF "podman image rm docker.io/viptv/backend:old1" "$FAKE_LOG" || fail "prune did not remove the oldest builder image: $(cat "$FAKE_LOG")"

echo "deploy waits while disk writes are stalled, then deploys when they clear:"
reset_records
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf '%s\n' "$ref_g" > "$state/k8s/gateway-history"
printf 'viptv/backend:previous\n' > "$state/k8s/backend-image"
printf 'previous-revision\n' > "$state/k8s/backend-revision"
printf 'viptv/backend:previous\n' > "$state/k8s/backend-history"
: > "$tmp/ctr-images"
: > "$tmp/builder-images"
rm -f "$tmp"/applied-* "$tmp/cleared-once"
be_rev=1111aaaa1111aaaa
ref_b=viptv/backend:${be_rev:0:12}-$(sha256sum "$tmp/deploy/viptv-server" | cut -c1-8)
stalled_vmstat
FAKE_SLEEP_CLEAR_VMSTAT=1 run deploy-backend "$tmp/deploy/viptv-server" "$be_rev"
[ $code = 0 ] || fail "deploy with a clearing disk stall exited $code: $out"
grep -q 'disk write backlog 1700 pages' <<<"$out" && grep -q 'waiting up to 4s' <<<"$out" ||
    fail "the waiting deploy did not say why it waited: $out"
grep -qx 'sleep 1' "$FAKE_LOG" || fail "the stalled deploy did not wait: $(cat "$FAKE_LOG")"
[ "$(cat "$state/k8s/backend-image")" = "$ref_b" ] || fail "the waited deploy recorded $(cat "$state/k8s/backend-image")"
[ "$(cat "$state/k8s/backend-revision")" = "$be_rev" ] || fail "the waited deploy recorded revision $(cat "$state/k8s/backend-revision")"
[ -n "$(ls "$tmp"/applied-* 2>/dev/null)" ] || fail "the waited deploy did not apply the Deployment"

echo "a deploy refused by a stalled disk leaves records and the Deployment untouched:"
reset_records
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$be_rev" > "$state/k8s/backend-revision"
printf '%s\n' "$ref_b" > "$state/k8s/backend-history"
rm -f "$tmp"/applied-* "$tmp/cleared-once"
stalled_vmstat
refused_rev=2222bbbb2222bbbb
refused_ref=viptv/backend:${refused_rev:0:12}-$(sha256sum "$tmp/deploy/viptv-server" | cut -c1-8)
run deploy-backend "$tmp/deploy/viptv-server" "$refused_rev"
[ $code != 0 ] || fail "a permanently stalled deploy succeeded: $out"
grep -q 'still stalled after 4s' <<<"$out" || fail "the refused deploy did not say the disk stayed stalled: $out"
[ "$(cat "$state/k8s/backend-image")" = "$ref_b" ] || fail "a refused deploy recorded $(cat "$state/k8s/backend-image")"
[ "$(cat "$state/k8s/backend-revision")" = "$be_rev" ] || fail "a refused deploy recorded revision $(cat "$state/k8s/backend-revision")"
[ "$(cat "$state/k8s/backend-history")" = "$ref_b" ] || fail "a refused deploy changed the history: $(cat "$state/k8s/backend-history")"
[ -z "$(ls "$tmp"/applied-* 2>/dev/null)" ] || fail "a refused deploy applied the Deployment"
grep -qE ' rollout status | apply -f ' "$FAKE_LOG" && fail "a refused deploy touched the Deployment: $(cat "$FAKE_LOG")"

echo "the next deploy of the refused revision works once disk writes are calm:"
calm_vmstat
run deploy-backend "$tmp/deploy/viptv-server" "$refused_rev"
[ $code = 0 ] || fail "the retried deploy exited $code: $out"
[ "$(cat "$state/k8s/backend-image")" = "$refused_ref" ] || fail "the retried deploy recorded $(cat "$state/k8s/backend-image")"
ref_b=$refused_ref be_rev=$refused_rev
[ "$(cat "$state/k8s/backend-revision")" = "$be_rev" ] || fail "the retried deploy recorded revision $(cat "$state/k8s/backend-revision")"

calm_vmstat
echo "a vmstat without the dirty thresholds deploys as before:"
reset_records
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf '%s\n' "$ref_b" > "$state/k8s/backend-image"
printf '%s\n' "$be_rev" > "$state/k8s/backend-revision"
rm -f "$tmp"/applied-*
printf 'nr_dirty 999999\nnr_writeback 999999\n' > "$tmp/vmstat"
missing_rev=3333cccc3333cccc
missing_ref=viptv/backend:${missing_rev:0:12}-$(sha256sum "$tmp/deploy/viptv-server" | cut -c1-8)
run deploy-backend "$tmp/deploy/viptv-server" "$missing_rev"
[ $code = 0 ] || fail "a deploy without vmstat fields exited $code: $out"
grep -q 'disk write backlog' <<<"$out" && fail "a deploy without vmstat fields reported a stall: $out"
grep -qx 'sleep 1' "$FAKE_LOG" && fail "a deploy without vmstat fields waited: $(cat "$FAKE_LOG")"
[ "$(cat "$state/k8s/backend-image")" = "$missing_ref" ] || fail "the deploy without vmstat fields recorded $(cat "$state/k8s/backend-image")"
ref_b=$missing_ref be_rev=$missing_rev

echo "a failed rollout restores the previous image without waiting for the disk:"
reset_records
printf '%s\n' "$ref_g" > "$state/k8s/gateway-image"
printf 'viptv/backend:keepprevious\n' > "$state/k8s/backend-image"
printf 'keep-revision\n' > "$state/k8s/backend-revision"
printf 'viptv/backend:keepprevious\n' > "$state/k8s/backend-history"
rm -f "$tmp"/applied-* "$tmp"/rollout-failed-once "$tmp/cleared-once"
calm_vmstat
fail_rev=4444dddd4444dddd
fail_ref=viptv/backend:${fail_rev:0:12}-$(sha256sum "$tmp/deploy/viptv-server" | cut -c1-8)
FAKE_ROLLOUT_FAIL=1 FAKE_ROLLOUT_FAIL_STALLS=1 run deploy-backend "$tmp/deploy/viptv-server" "$fail_rev"
[ $code != 0 ] || fail "a failed rollout succeeded: $out"
grep -q 'restoring viptv/backend:keepprevious' <<<"$out" || fail "the failed rollout did not restore the previous image: $out"
[ "$(cat "$state/k8s/backend-image")" = "viptv/backend:keepprevious" ] || fail "a failed rollout kept $(cat "$state/k8s/backend-image")"
[ "$(cat "$state/k8s/backend-revision")" = "keep-revision" ] || fail "a failed rollout kept revision $(cat "$state/k8s/backend-revision")"
[ "$(grep -c 'kubectl -n viptv rollout status deploy/backend' "$FAKE_LOG")" = 2 ] || fail "the failed rollout did not retry the restored Deployment: $(cat "$FAKE_LOG")"
grep -q 'keepprevious' "$tmp"/applied-* || fail "the failed rollout did not apply the restored image"
grep -q 'waiting up to' <<<"$out" && fail "the restore waited for the disk: $out"
grep -qx 'sleep 1' "$FAKE_LOG" && fail "the restore slept for the disk: $(cat "$FAKE_LOG")"
ref_b=viptv/backend:keepprevious be_rev=keep-revision

echo "gateway-image:"
printf 'docker.io/%s\n' "$ref_g" > "$tmp/builder-images"
run gateway-image
[ "$code $out" = "0 sha256:0123456789abcdef" ] || fail "gateway-image returned ($code): $out"
[ "$(cat "$FAKE_LOG")" = "podman image inspect --format {{.Id}} docker.io/$ref_g" ] ||
    fail "gateway-image used more than the builder's store: $(cat "$FAKE_LOG")"
: > "$tmp/builder-images"
run gateway-image
[ $code = 2 ] && grep -q "not in the builder's store; run: scripts/agents/k8s-dev.sh deploy-gateway" <<<"$out" ||
    fail "gateway-image did not say how to restore a missing image ($code): $out"

echo "a failed pin aborts the deploy without recording the new image:"
be_rev=9999999999999999
FAKE_LABEL_FAIL=1 run deploy-backend "$tmp/deploy/viptv-server" "$be_rev"
[ $code != 0 ] || fail "deploy-backend ignored a failed label: $out"
grep -q 'could not label' <<<"$out" || fail "a failed deploy label was silent or unclear: $out"
[ "$(cat "$state/k8s/backend-image")" = "$ref_b" ] || fail "a failed pin recorded $(cat "$state/k8s/backend-image")"

[ "$failures" = 0 ] || exit 1
echo "k8s-dev: ok"
