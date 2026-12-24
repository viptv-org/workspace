#!/usr/bin/env bash
# Checks docker-on-podman.sh against a fake podman: image and parent IDs carry
# sha256:, local tags lose localhost/, a tar context reaches podman as a
# directory with its Dockerfile and is built without the layer cache, short names
# resolve, and every other command
# and exit status passes through; the images go to a store on the fast disk, or
# in the gateway state directory without one, with the builder's own store
# read-only next to it; tagging the gateway image first clears what an
# interrupted run left and empties a store over its limit; and neither docker nor
# sudo is ever called.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/docker-on-podman.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

mkdir -p "$tmp/bin" "$tmp/fast" "$tmp/tmpdir"
id=$(printf 'a%.0s' {1..64})
cat > "$tmp/bin/podman" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "unshare printenv CONTAINERS_GRAPHROOT") [ -z "${FAKE_NO_STORE:-}" ] || exit 125; echo /builder/images; exit ;;
    "unshare du -sm "*) printf '%s\t%s\n' "${FAKE_STORE_MB:-10}" "$4"; exit ;;
esac
echo "${@:1:8}" > "$FAKE_DIR/store"
shift 8
echo "$*" >> "$FAKE_DIR/log"
case "$1 ${2:-}" in
    "image inspect")
        [ "$3" != missing ] || { echo "no such image" >&2; exit 125; }
        case "$5" in
            "{{.Id}}") echo "$FAKE_ID" ;;
            "{{.Parent}}") echo "${FAKE_PARENT:-}" ;;
            *) echo "2026-01-02 03:04:05 +0000 UTC" ;;
        esac ;;
    "image ls") printf 'localhost/fixture:one\ndocker.io/viptv/playback-gateway:two\n' ;;
    "ps --all") printf '%s' "${FAKE_CONTAINERS:-}" ;;
    "build "*)
        ctx=${!#}
        while [ $# -gt 0 ]; do [ "$1" != --file ] || cat "$2" > "$FAKE_DIR/dockerfile"; shift; done
        cat "$ctx/server/main" > "$FAKE_DIR/source"
        echo "$ctx" > "$FAKE_DIR/context"
        cat "$CONTAINERS_REGISTRIES_CONF" > "$FAKE_DIR/registries"
        exit "${FAKE_BUILD_EXIT:-0}" ;;
    "wait "*) echo 101; exit 7 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "$0 $*" >> "$FAKE_DIR/forbidden"\nexit 1\n' > "$tmp/bin/docker"
cp "$tmp/bin/docker" "$tmp/bin/sudo"
chmod +x "$tmp/bin/"*

export PATH=$tmp/bin:$PATH FAKE_DIR=$tmp FAKE_ID=$id TMPDIR=$tmp/tmpdir XDG_RUNTIME_DIR=$tmp/run \
    VIPTV_FAST_DISK=$tmp/fast DEV_GATEWAY_STATE=$tmp/state
unset K8S_DEV_BUILDER DEV_GATEWAY_STORE DEV_GATEWAY_STORE_MAX_MB
run() { : > "$tmp/log"; out=$(timeout 30 "$script" "$@" 2>"$tmp/err"); code=$?; }

echo "image IDs:"
run image inspect some-image --format '{{.Id}}'
[ "$code $out" = "0 sha256:$id" ] || fail "the image ID came back as ($code): $out"
FAKE_ID=sha256:$id run image inspect some-image --format '{{.Id}}'
[ "$out" = "sha256:$id" ] || fail "a prefixed image ID came back as: $out"
FAKE_PARENT=$id run image inspect some-image --format '{{.Parent}}'
[ "$out" = "sha256:$id" ] || fail "the parent ID came back as: $out"
run image inspect some-image --format '{{.Parent}}'
[ "$code$out" = 0 ] || fail "an image without a parent reported ($code): $out"
run image inspect some-image --format '{{.Created}}'
[ "$out" = "2026-01-02 03:04:05 +0000 UTC" ] || fail "a creation time came back as: $out"
run image inspect missing --format '{{.Id}}'
[ $code != 0 ] && [ -z "$out" ] || fail "a missing image reported ($code): $out"

echo "tags:"
run image ls --filter 'reference=fixture:*' --format '{{.Repository}}:{{.Tag}}'
[ "$out" = $'fixture:one\ndocker.io/viptv/playback-gateway:two' ] || fail "the tags came back as: $out"

echo "build from a tar on stdin:"
mkdir -p "$tmp/src/server" "$tmp/src/scripts"
echo code > "$tmp/src/server/main"
echo 'FROM rust' > "$tmp/src/scripts/fixture.Dockerfile"
tar -cf "$tmp/context.tar" -C "$tmp/src" server scripts
run build --pull=false --build-arg A=b --file scripts/fixture.Dockerfile --tag fixture:one - < "$tmp/context.tar"
[ $code = 0 ] || fail "the build exited $code: $(cat "$tmp/err")"
[ "$(cat "$tmp/dockerfile" "$tmp/source")" = $'FROM rust\ncode' ] || fail "podman did not get the Dockerfile and sources from the tar"
context=$(cat "$tmp/context")
[ "$(cat "$tmp/log")" = "build --layers=false --pull=false --build-arg A=b --file $context/scripts/fixture.Dockerfile --tag fixture:one $context" ] ||
    fail "the build arguments changed: $(cat "$tmp/log")"
grep -q '^unqualified-search-registries = \["docker.io"\]$' "$tmp/registries" || fail "short image names have no search list"
FAKE_BUILD_EXIT=3 run build --file scripts/fixture.Dockerfile - < "$tmp/context.tar"
[ $code = 3 ] || fail "a failed build exited $code"
run build --file scripts/fixture.Dockerfile - < /dev/null
[ $code != 0 ] && [ ! -s "$tmp/log" ] || fail "a build without a context ran ($code): $(cat "$tmp/log")"
[ -z "$(ls -A "$TMPDIR")" ] || fail "a build left its context behind: $(ls -A "$TMPDIR")"

echo "everything else:"
run run --detach --network none --read-only --cap-drop ALL --cap-add NET_ADMIN --tmpfs /tmp:rw,size=512m fixture:one
[ "$(cat "$tmp/log")" = "run --detach --network none --read-only --cap-drop ALL --cap-add NET_ADMIN --tmpfs /tmp:rw,size=512m fixture:one" ] ||
    fail "the isolation flags changed: $(cat "$tmp/log")"
run wait some-container
[ "$code $out" = "7 101" ] || fail "an exit status did not pass through ($code): $out"

echo "store:"
used() { [ "$(cat "$tmp/store")" = "--root $1 --runroot $tmp/run/${1##*/} --storage-opt additionalimagestore=/builder/images --storage-opt overlay.mountopt=volatile" ] || fail "$2: $(cat "$tmp/store")"; }
used "$tmp/fast/podman-contract" "with a fast disk the images go to"
VIPTV_FAST_DISK='' VIPTV_FAST_DISK_FILE=$tmp/none run logs some-container
used "$tmp/state/podman-contract" "without a fast disk the images go to"
DEV_GATEWAY_STORE=$tmp/named run logs some-container
used "$tmp/named" "a named store was not used"
FAKE_NO_STORE=1 run logs some-container
[ $code != 0 ] && [ ! -s "$tmp/log" ] || fail "a builder without a store still ran the command ($code)"

echo "leftovers of an interrupted run:"
FAKE_CONTAINERS=$'one\ntwo\n' run image tag "sha256:$id" parent:one
[ "$code$out" = 0 ] || fail "the tag exited $code: $out"
[ "$(cat "$tmp/log")" = "ps --all --external --quiet
rm --force --volumes one two
image prune --force
image tag sha256:$id parent:one" ] || fail "the leftovers were cleared with: $(cat "$tmp/log")"
run image tag "sha256:$id" parent:one
grep -q '^rm' "$tmp/log" && fail "a clean store removed containers: $(cat "$tmp/log")"
DEV_GATEWAY_STORE_MAX_MB=100 FAKE_STORE_MB=100 run image tag "sha256:$id" parent:one
grep -q -- '--all --force' "$tmp/log" && fail "a store at its limit was emptied"
DEV_GATEWAY_STORE_MAX_MB=100 FAKE_STORE_MB=101 run image tag "sha256:$id" parent:one
[ "$(tail -n 2 "$tmp/log")" = "image prune --all --force
image tag sha256:$id parent:one" ] || fail "a store over its limit was not emptied first: $(cat "$tmp/log")"

[ ! -e "$tmp/forbidden" ] || fail "docker or sudo was called: $(cat "$tmp/forbidden")"
[ "$failures" = 0 ] || exit 1
echo "docker-on-podman: ok"
