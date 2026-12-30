#!/usr/bin/env bash
# Checks lib/portable-runtime.sh: a runtime is built and verified once and then
# reused from the store, a failed verification stores nothing, a corrupt entry is
# rebuilt, the store keeps only the newest PORTABLE_RUNTIME_KEEP, two runs at once
# build once, and the cached GraalVM must include Native Image and AWT.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

app=$tmp/app
mkdir -p "$app/tools"
cat > "$app/tools/build_linux_mpv_runtime.py" <<'PY'
import argparse, os, pathlib, time
parser = argparse.ArgumentParser()
parser.add_argument("--print-cache-key", action="store_true")
parser.add_argument("--output")
parser.add_argument("--cache")
args = parser.parse_args()
if args.print_cache_key:
    print(os.environ.get("TEST_KEY", "linux-mpv-runtime-v2-aaa"))
    raise SystemExit
count = pathlib.Path(os.environ["TEST_COUNT"])
count.write_text(str(int(count.read_text()) + 1 if count.exists() else 1))
time.sleep(float(os.environ.get("TEST_SLEEP", "0")))
out = pathlib.Path(args.output)
out.mkdir(parents=True)
(out / "manifest.json").write_text('{"platform": "linux-x86-64", "abi_major": 2, "library": "libviptv-mpv"}')
(out / "libviptv-mpv").write_bytes(b"\x7fELF payload")
PY
cat > "$app/tools/verify_linux_mpv_runtime.py" <<'PY'
import argparse, os, pathlib
parser = argparse.ArgumentParser()
parser.add_argument("--runtime")
args = parser.parse_args()
runtime = pathlib.Path(args.runtime)
assert (runtime / "manifest.json").read_text() == os.environ["TEST_MANIFEST"], "wrong manifest"
assert os.environ.get("TEST_VERIFY") != "fail", "verification refused"
print("runtime verified")
PY
export TEST_COUNT=$tmp/builds
export TEST_MANIFEST='{"platform": "linux-x86-64", "abi_major": 2, "library": "libviptv-mpv"}'
store=$tmp/store
# shellcheck source=/dev/null
. "$here/portable-runtime.sh"

path=$(portable_runtime_mpv "$app" "$store")
[ "$(cat "$TEST_COUNT")" = 1 ] || fail "the first run did not build once"
[ -f "$store/linux-mpv-runtime-v2-aaa/manifest.json" ] || fail "the runtime was not stored under its key"
[ "$path" = "$store/linux-mpv-runtime-v2-aaa" ] || fail "printed '$path'"
again=$(portable_runtime_mpv "$app" "$store")
[ "$(cat "$TEST_COUNT")" = 1 ] || fail "a stored runtime was built again"
[ "$again" = "$path" ] || fail "the reused runtime printed '$again'"

printf 'broken' > "$store/linux-mpv-runtime-v2-aaa/manifest.json"
repaired=$(portable_runtime_mpv "$app" "$store")
[ "$(cat "$TEST_COUNT")" = 2 ] || fail "a runtime that fails verification was not rebuilt"
[ "$repaired" = "$path" ] || fail "the rebuilt runtime printed '$repaired'"

mkdir -p "$store/.build.linux-mpv-runtime-v2-killed.1/runtime"
TEST_KEY=linux-mpv-runtime-v2-killed portable_runtime_mpv "$app" "$store" >/dev/null
[ ! -e "$store/.build.linux-mpv-runtime-v2-killed.1" ] || fail "a killed build's stage was left behind"

TEST_KEY=linux-mpv-runtime-v2-fail TEST_VERIFY=fail portable_runtime_mpv "$app" "$store" 2>/dev/null
[ $? -ne 0 ] || fail "a failed verification returned success"
[ ! -e "$store/linux-mpv-runtime-v2-fail" ] || fail "a refused runtime was stored"
[ -z "$(find "$store" -maxdepth 1 -name '.build.*')" ] || fail "a refused build was left behind"

for key in b c d e; do
    mkdir -p "$store/linux-mpv-runtime-v2-$key"
    printf '{"platform": "linux-x86-64", "abi_major": 2, "library": "libviptv-mpv"}' > "$store/linux-mpv-runtime-v2-$key/manifest.json"
    printf '\x7fELF payload' > "$store/linux-mpv-runtime-v2-$key/libviptv-mpv"
    touch -d "2000-01-0$((RANDOM % 9 + 1))" "$store/linux-mpv-runtime-v2-$key"
done
PORTABLE_RUNTIME_KEEP=2
portable_runtime_mpv "$app" "$store" >/dev/null
count=$(find "$store" -maxdepth 1 -type d -name 'linux-mpv-runtime-*' | wc -l)
[ "$count" = 2 ] || fail "the store kept $count runtimes, expected 2"

TEST_KEY=linux-mpv-runtime-v2-par TEST_COUNT=$tmp/builds-parallel TEST_SLEEP=1 portable_runtime_mpv "$app" "$store" > "$tmp/one" &
one=$!
TEST_KEY=linux-mpv-runtime-v2-par TEST_COUNT=$tmp/builds-parallel TEST_SLEEP=1 portable_runtime_mpv "$app" "$store" > "$tmp/two" &
two=$!
wait "$one" "$two"
[ "$(cat "$tmp/builds-parallel")" = 1 ] || fail "two runs at once built $(cat "$tmp/builds-parallel") times"
[ "$(cat "$tmp/one")" = "$(cat "$tmp/two")" ] || fail "two runs at once printed different runtimes"

_portable_download() { echo "unexpected download" >&2; return 1; }
jdk=$store/graalvm-25.0.4-linux-x64-76007c309f82
mkdir -p "$jdk/bin" "$jdk/lib"
printf '#!/bin/sh\n' > "$jdk/bin/native-image"
chmod +x "$jdk/bin/native-image"
printf 'GRAALVM_VERSION="25.0.4"\n' > "$jdk/release"
printf 'AWT' > "$jdk/lib/libjawt.so"
[ "$(portable_runtime_graalvm "$store")" = "$jdk" ] || fail "a stored GraalVM was not reused"
rm "$jdk/lib/libjawt.so"
_portable_verify_graalvm "$jdk" && fail "a JDK without AWT passed verification"
printf 'AWT' > "$jdk/lib/libjawt.so"
printf 'GRAALVM_VERSION="24.0.2"\n' > "$jdk/release"
_portable_verify_graalvm "$jdk" && fail "a different GraalVM version passed verification"

[ "$failures" = 0 ] && echo "portable-runtime.sh: all checks passed"
exit "$failures"
