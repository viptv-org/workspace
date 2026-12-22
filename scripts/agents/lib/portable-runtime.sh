# Portable Linux desktop packaging inputs that outlive one app checkout: the app's
# glibc-2.31 libmpv runtime and a pinned Temurin JDK with jmods. Both live under
# <store>/<key>, outside the app checkout, keyed on what the app build reads.
#
#   portable_runtime_mpv <app checkout> <store>   # prints the runtime directory
#   portable_runtime_jdk <store>                  # prints the JDK home
#   portable_runtime_check_image_jdk <image> <jdk home>
#
# A run holds <store>/.locks/<key>.lock while it resolves or builds one, verifies
# before it stores it, and keeps the newest PORTABLE_RUNTIME_KEEP (default 3)
# entries of a kind; it skips a directory whose lock another run holds.

PORTABLE_RUNTIME_KEEP=${PORTABLE_RUNTIME_KEEP:-3}
PORTABLE_MPV_PREFIX=linux-mpv-runtime-
PORTABLE_JDK_VERSION='21.0.13.1+2'
PORTABLE_JDK_RUNTIME_VERSION='21.0.13.1+2-LTS'
PORTABLE_JDK_SHA256=bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e
PORTABLE_JDK_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz"

_portable_lock() {
    mkdir -p "$1/.locks"
    exec 5>>"$1/.locks/$2.lock" || return 1
    flock 5 || return 1
}

_portable_unlock() {
    exec 5>&-
}

_portable_prune() {
    local store=$1 prefix=$2 current=$3 path kept=1
    while IFS= read -r path; do
        [ "${path##*/}" = "$current" ] && continue
        if [ "$kept" -ge "$PORTABLE_RUNTIME_KEEP" ]; then
            exec 6>>"$store/.locks/${path##*/}.lock" || continue
            if flock -n 6; then rm -rf -- "$path"; fi
            exec 6>&-
            continue
        fi
        kept=$((kept + 1))
    done < <(find "$store" -mindepth 1 -maxdepth 1 -type d -name "$prefix*" -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
}

_portable_download() {
    local url=$1 path=$2 checksum=$3
    command -v curl >/dev/null || { echo "curl is required to download $url" >&2; return 1; }
    curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 30 -o "$path" "$url" || return 1
    echo "$checksum  $path" | sha256sum -c --status - || { echo "$url does not match the pinned sha256" >&2; return 1; }
}

_portable_verify_mpv() {
    [ -f "$2/manifest.json" ] || return 1
    python3 "$1/tools/verify_linux_mpv_runtime.py" --runtime "$2" >&2
}

portable_runtime_mpv() {
    local app=$1 store=$2 key stage
    key=$(cd -- "$app" && python3 tools/build_linux_mpv_runtime.py --print-cache-key) || return 1
    mkdir -p "$store"
    _portable_lock "$store" "$key" || return 1
    if [ -d "$store/$key" ] && ! _portable_verify_mpv "$app" "$store/$key"; then
        echo "portable-runtime: $key failed verification; building it again" >&2
        rm -rf -- "${store:?}/$key"
    fi
    if [ ! -d "$store/$key" ]; then
        stage=$store/.build.$key.$$
        rm -rf -- "${store:?}/.build.$key".*
        mkdir -p "$stage"
        if ! (cd -- "$app" && python3 tools/build_linux_mpv_runtime.py \
                --output "$stage/runtime" --cache "$store/sources/linux-mpv") >&2 || \
           ! _portable_verify_mpv "$app" "$stage/runtime"; then
            rm -rf -- "$stage"
            _portable_unlock
            return 1
        fi
        if ! mv -- "$stage/runtime" "$store/$key"; then
            rm -rf -- "$stage"
            _portable_unlock
            return 1
        fi
        rm -rf -- "$stage"
    fi
    touch -- "$store/$key"
    _portable_prune "$store" "$PORTABLE_MPV_PREFIX" "$key"
    _portable_unlock
    printf '%s\n' "$store/$key"
}

_portable_verify_jdk() {
    local jdk=$1
    [ -x "$jdk/bin/java" ] && [ -x "$jdk/bin/jpackage" ] && [ -f "$jdk/jmods/java.base.jmod" ] || return 1
    grep -qx 'IMPLEMENTOR="Eclipse Adoptium"' "$jdk/release" || return 1
    grep -qx "JAVA_RUNTIME_VERSION=\"$PORTABLE_JDK_RUNTIME_VERSION\"" "$jdk/release" || return 1
}

portable_runtime_jdk() {
    local store=$1 key stage top
    key="jdk-temurin-${PORTABLE_JDK_VERSION//+/_}-linux-x64-${PORTABLE_JDK_SHA256:0:12}"
    mkdir -p "$store"
    _portable_lock "$store" "$key" || return 1
    if [ -d "$store/$key" ] && ! _portable_verify_jdk "$store/$key"; then
        echo "portable-runtime: $key failed verification; downloading it again" >&2
        rm -rf -- "${store:?}/$key"
    fi
    if [ ! -d "$store/$key" ]; then
        stage=$store/.build.$key.$$
        rm -rf -- "${store:?}/.build.$key".*
        mkdir -p "$stage"
        if ! _portable_download "$PORTABLE_JDK_URL" "$stage/$(basename "$PORTABLE_JDK_URL")" "$PORTABLE_JDK_SHA256" || \
           ! tar -xzf "$stage/$(basename "$PORTABLE_JDK_URL")" -C "$stage" || \
           ! top=$(find "$stage" -mindepth 1 -maxdepth 1 -type d -name 'jdk-*' | head -1) || \
           ! _portable_verify_jdk "$top"; then
            rm -rf -- "$stage"
            _portable_unlock
            return 1
        fi
        if ! mv -- "$top" "$store/$key"; then
            rm -rf -- "$stage"
            _portable_unlock
            return 1
        fi
        rm -rf -- "$stage"
    fi
    touch -- "$store/$key"
    _portable_prune "$store" jdk-temurin- "$key"
    _portable_unlock
    printf '%s\n' "$store/$key"
}

portable_runtime_check_image_jdk() {
    local image=$1 jdk=$2 source packaged
    source=$jdk/lib/server/libjvm.so
    [ -f "$source" ] || { echo "$jdk is not a JDK home: no lib/server/libjvm.so" >&2; return 1; }
    packaged=$(find "$image" -path '*/lib/runtime/lib/server/libjvm.so' -type f | head -1)
    [ -n "$packaged" ] || { echo "no packaged Java runtime under $image" >&2; return 1; }
    if [ "$(sha256sum "$packaged" | cut -d' ' -f1)" != "$(sha256sum "$source" | cut -d' ' -f1)" ]; then
        echo "$packaged is not the portable JDK's libjvm.so: the image bundled another JDK" >&2
        return 1
    fi
}
