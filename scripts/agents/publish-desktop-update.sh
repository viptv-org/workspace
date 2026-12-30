#!/usr/bin/env bash
# publish-desktop-update.sh <app checkout> runs inside its caller's heavy.sh slot.
set -euo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
app=$(cd -- "${1:?usage: publish-desktop-update.sh <app checkout>}" && pwd)
. "$here/lib/desktop-feed.sh"
. "$here/lib/portable-runtime.sh"
tool=$app/tools/publish_desktop_update.py
builder=$app/tools/build_desktop_native_image.sh
[ -f "$builder" ] && [ -f "$tool" ] || { echo "no native desktop release tools; nothing published" >&2; exit 1; }
[ "$(git -C "$app" rev-parse --is-shallow-repository)" = false ] || { echo "full app history required" >&2; exit 1; }

export RUSTUP_TOOLCHAIN=1.98.0 LC_ALL=C JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
store=${VIPTV_PORTABLE_STORE:-$KMP_STATE/portable}
VIPTV_MPV_RUNTIME_DIR=$(portable_runtime_mpv "$app" "$store")
GRAALVM_HOME=$(portable_runtime_graalvm "$store")
export VIPTV_MPV_RUNTIME_DIR GRAALVM_HOME
export VIPTV_NATIVE_IMAGE_CONTAINER=${VIPTV_NATIVE_IMAGE_CONTAINER:-baseline}

count=$(git -C "$app" rev-list --count HEAD)
code=$((1000 + count))
sha=$(git -C "$app" rev-parse --short=7 HEAD)
(cd "$app" && bash "$builder" "-Pviptv.updateFallback=https://$KMP_HOSTNAME/updates/desktop/{slug}/update.json")
image=$app/composeApp/build/native-image
config=$image/lib/app/VIPTV.cfg
[ -x "$image/bin/VIPTV" ] && grep -Fxq "java-options=-Dviptv.version.code=$code" "$config" &&
    grep -Fxq "java-options=-Dviptv.version.name=0.1.$count+$sha" "$config" ||
    { echo "native image is missing or does not match $sha" >&2; exit 1; }
python3 "$app/tools/verify_desktop.py" --image "$image"

desktop_feed_lock
published=$(desktop_feed_code linux-x64)
if [ "$published" -ge "$code" ]; then
    if desktop_feed_unsent; then desktop_feed_send; fi
    echo "linux-x64: keeping $published"
    exit 0
fi
desktop_feed_publish "$tool" "$image" linux-x64
echo "published $sha to https://$KMP_HOSTNAME/updates/desktop/linux-x64/update.json"
