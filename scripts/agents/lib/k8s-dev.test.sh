#!/usr/bin/env bash
# Checks k8s-dev.sh against a fake kubectl, sudo, docker and cloudflared: the
# tracked manifests carry no hostnames or tunnel ids; rendering fills every
# placeholder; every workload is pinned to the amd64 node, uses local images and
# has startup, readiness and liveness probes; apply builds the Secrets from the
# private env files without putting a value on a command line, and leaves the
# Ingresses alone until expose; put stays inside the volume; rollback removes the
# Ingresses before it points DNS back at the named tunnel and never deletes it.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../k8s-dev.sh
manifests=$here/../../../deploy/k8s
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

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
    *" get deploy "*"readyReplicas"*) echo "${FAKE_READY:-1}" ;;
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
chmod +x "$tmp/bin/"*
for t in docker import systemctl; do ln -s "$tmp/bin/log" "$tmp/bin/$t"; done
mkdir -p "$tmp/pv/data" "$tmp/tmpdir"
python3 -I -c 'import sqlite3, sys
sqlite3.connect(sys.argv[1]).executescript("create table t(x); insert into t values (1), (2);")' "$tmp/pv/data/viptv.sqlite"
rows() { python3 -I -c 'import sqlite3, sys
print(sqlite3.connect(sys.argv[1]).execute("select count(*) from t").fetchone()[0])' "$1"; }
export PATH=$tmp/bin:$PATH

export TMPDIR=$tmp/tmpdir FAKE_LOG=$tmp/log FAKE_DIR=$tmp K8S_DEV_CONFIG=$tmp/config.env DEV_GATEWAY_STATE=$gateway_state \
    K8S_DEV_KUBECTL=$tmp/bin/kubectl K8S_DEV_SUDO=$tmp/bin/sudo K8S_DEV_DOCKER=$tmp/bin/docker K8S_DEV_BUILDER=$tmp/bin/docker \
    K8S_DEV_IMPORT=$tmp/bin/import K8S_DEV_CLOUDFLARED=$tmp/bin/cloudflared K8S_DEV_SYSTEMCTL=$tmp/bin/systemctl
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

[ "$failures" = 0 ] || exit 1
echo "k8s-dev: ok"
