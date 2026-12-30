# Portable Linux desktop packaging inputs that outlive one app checkout: the app's
# glibc-2.31 libmpv runtime and GraalVM Native Image. Both live under
# <store>/<key>, outside the app checkout, keyed on what the app build reads.
#
#   portable_runtime_mpv <app checkout> <store>   # prints the runtime directory
#   portable_runtime_graalvm <store>              # prints the GraalVM home
#
# A run holds <store>/.locks/<key>.lock while it resolves or builds one, verifies
# before it stores it, and keeps the newest PORTABLE_RUNTIME_KEEP (default 3)
# entries of a kind; it skips a directory whose lock another run holds.

PORTABLE_RUNTIME_KEEP=${PORTABLE_RUNTIME_KEEP:-3}
PORTABLE_MPV_PREFIX=linux-mpv-runtime-
PORTABLE_GRAAL_VERSION=25.0.4
PORTABLE_GRAAL_SHA256=76007c309f821aaf435bce63162ea0395587fc77350801c81643fe7feea37276
PORTABLE_GRAAL_URL="https://download.oracle.com/graalvm/25/archive/graalvm-jdk-${PORTABLE_GRAAL_VERSION}_linux-x64_bin.tar.gz"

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

_portable_verify_graalvm() {
    local jdk=$1
    [ -x "$jdk/bin/native-image" ] && [ -s "$jdk/lib/libjawt.so" ] || return 1
    grep -qx "GRAALVM_VERSION=\"$PORTABLE_GRAAL_VERSION\"" "$jdk/release"
}

portable_runtime_graalvm() {
    local store=$1 key stage top
    key="graalvm-$PORTABLE_GRAAL_VERSION-linux-x64-${PORTABLE_GRAAL_SHA256:0:12}"
    mkdir -p "$store"
    _portable_lock "$store" "$key" || return 1
    if [ -d "$store/$key" ] && ! _portable_verify_graalvm "$store/$key"; then
        echo "portable-runtime: $key failed verification; downloading it again" >&2
        rm -rf -- "${store:?}/$key"
    fi
    if [ ! -d "$store/$key" ]; then
        stage=$store/.build.$key.$$
        rm -rf -- "${store:?}/.build.$key".*
        mkdir -p "$stage"
        if ! _portable_download "$PORTABLE_GRAAL_URL" "$stage/$(basename "$PORTABLE_GRAAL_URL")" "$PORTABLE_GRAAL_SHA256" || \
           ! tar -xzf "$stage/$(basename "$PORTABLE_GRAAL_URL")" -C "$stage" || \
           ! top=$(find "$stage" -mindepth 1 -maxdepth 1 -type d -name 'graalvm-jdk-*' | head -1) || \
           ! _portable_verify_graalvm "$top"; then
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
    _portable_prune "$store" graalvm- "$key"
    _portable_unlock
    printf '%s\n' "$store/$key"
}
