#!/usr/bin/env bash
# Build the Linux x64 desktop app image of an app checkout and publish it as the dev
# instance's desktop update feed, <web root>/updates/desktop/linux-x64/ (app docs/APP_UPDATES.md).
#
#   publish-desktop-update.sh <app checkout>
#
# Reads KMP_STATE and KMP_HOSTNAME from K8S_DEV_CONFIG (default <org>/.kmp-dev/config.env).
# Exits 0 without publishing when the checkout predates the desktop updater.
set -euo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/lib/root.sh"
app=$(cd -- "${1:?usage: publish-desktop-update.sh <app checkout>}" && pwd)
config=${K8S_DEV_CONFIG:-$WS_ROOT/.kmp-dev/config.env}
# shellcheck source=/dev/null
. "$config"
export K8S_DEV_CONFIG=$config
tool=$app/tools/publish_desktop_update.py
[ -f "$tool" ] || { echo "no $tool: this app commit has no desktop updater; nothing published"; exit 0; }

export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64} RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-1.98.0} LC_ALL=C
(cd "$app" && ./gradlew --max-workers=1 -Dorg.gradle.daemon.idletimeout=900000 :composeApp:createDistributable)
image=$app/composeApp/build/compose/binaries/main/app/VIPTV
launcher=$image/bin/VIPTV
if [ ! -x "$launcher" ]; then
    image=$app/composeApp/build/compose/binaries/main/app/VIPTV-Experiment
    launcher=$image/bin/VIPTV-Experiment
fi
[ -x "$launcher" ] || { echo "no app image at $image" >&2; exit 1; }

# kmp.sh stages the web root under the same lock and carries updates/ across rebuilds.
exec 7>"$KMP_STATE/.web-stage.lock"
flock 7
python3 "$tool" "$image" "$KMP_STATE/web/updates/desktop/linux-x64" \
    --base-url "https://$KMP_HOSTNAME/updates/desktop/linux-x64"
"$here/k8s-dev.sh" put "$KMP_STATE/web/updates" web/updates
echo "published $(git -C "$app" rev-parse --short HEAD) to https://$KMP_HOSTNAME/updates/desktop/linux-x64/update.json"
