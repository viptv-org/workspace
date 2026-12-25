#!/usr/bin/env bash
# Remove entries the app's builds wrote to the shared Gradle build cache more
# than 24 hours ago, at most once an hour. Only entries whose first tar member
# METADATA names the Gradle version in the app's gradle-wrapper.properties and a
# module of the app (composeApp, androidApp, baselineprofile, media3-ffmpeg) go;
# other projects' entries, unreadable entries and files Gradle keeps itself
# (*.lock, gc.properties, temporary files) stay. Age is the entry file's write
# time. Prints how much it freed and always exits 0, so it can run detached.
#
# Overrides for tests: GRADLE_CACHE_TRIM_DIR (default
# ${GRADLE_USER_HOME:-$HOME/.gradle}/caches/build-cache-1),
# GRADLE_CACHE_TRIM_WRAPPER (default
# $ORG_ROOT/app/gradle/wrapper/gradle-wrapper.properties),
# GRADLE_CACHE_TRIM_STAMP (default
# ${GRADLE_USER_HOME:-$HOME/.gradle}/viptv-gradle-cache-trim.stamp),
# GRADLE_CACHE_TRIM_NOW (default current epoch).

gradle_cache_trim_version() {
    local wrapper=$1 line url base
    [ -r "$wrapper" ] || return 1
    line=$(grep -E '^distributionUrl=' "$wrapper" 2>/dev/null | tail -n 1) || return 1
    url=${line#distributionUrl=}
    url=${url//\\:/:}
    base=${url##*/}
    case $base in
        gradle-*-bin.zip) base=${base#gradle-}; printf '%s\n' "${base%-bin.zip}" ;;
        gradle-*-all.zip) base=${base#gradle-}; printf '%s\n' "${base%-all.zip}" ;;
        *) return 1 ;;
    esac
}

prune_gradle_cache() {
    local gradle_home=${GRADLE_USER_HOME:-$HOME/.gradle}
    local cache_dir=${GRADLE_CACHE_TRIM_DIR:-$gradle_home/caches/build-cache-1}
    local wrapper=${GRADLE_CACHE_TRIM_WRAPPER:-$ORG_ROOT/app/gradle/wrapper/gradle-wrapper.properties}
    local stamp=${GRADLE_CACHE_TRIM_STAMP:-$gradle_home/viptv-gradle-cache-trim.stamp}
    local now=${GRADLE_CACHE_TRIM_NOW:-}
    [ -d "$cache_dir" ] || return 0
    local version
    if ! version=$(gradle_cache_trim_version "$wrapper"); then
        echo "prune-gradle-cache: no Gradle version in $wrapper; trimming nothing" >&2
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "prune-gradle-cache: python3 is not available; trimming nothing" >&2
        return 0
    fi
    case $now in ''|*[!0-9]*) now=$(date +%s) ;; esac
    mkdir -p -- "$(dirname -- "$stamp")" 2>/dev/null || return 0
    exec 9>>"$stamp" || return 0
    flock -n 9 || return 0
    local last
    last=$(tail -n 1 "$stamp" 2>/dev/null)
    case $last in ''|*[!0-9]*) last=0 ;; esac
    if [ "$now" -ge "$last" ] && [ $((now - last)) -lt 3600 ]; then
        return 0
    fi
    printf '%s\n' "$now" > "$stamp"
    python3 -I - "$cache_dir" "$((now - 86400))" "$version" \
        composeApp androidApp baselineprofile media3-ffmpeg <<'PY' || true
import os
import re
import sys
import tarfile
from concurrent.futures import ThreadPoolExecutor

cache_dir, cutoff, version = sys.argv[1], int(sys.argv[2]), sys.argv[3]
ours = frozenset(sys.argv[4:])
ENTRY = re.compile(r'[0-9a-f]{32}\Z')


def metadata(path):
    try:
        with tarfile.open(path, 'r|gz') as tar:
            member = next(iter(tar))
            if member.name != 'METADATA':
                return None, None
            text = tar.extractfile(member).read().decode('utf-8', 'replace')
    except Exception:
        return None, None
    found = {}
    for line in text.splitlines():
        key, sep, value = line.partition('=')
        if sep:
            found[key] = value
    return found.get('gradleVersion'), found.get('identity')


def module_of(identity):
    parts = identity.replace('\\', '').split(':')
    if parts and parts[0] == '':
        parts = parts[1:]
    return parts[0] if parts else ''


def ours_entry(entry):
    path, size = entry
    gradle_version, identity = metadata(path)
    keep = gradle_version == version and identity is not None and module_of(identity) in ours
    return path, size, keep


def human(n):
    for unit in 'BKMG':
        if n < 1024:
            return '%d%s' % (n, unit)
        n //= 1024
    return '%dT' % n


def main():
    entries = []
    for entry in os.scandir(cache_dir):
        try:
            if not entry.is_file(follow_symlinks=False) or not ENTRY.fullmatch(entry.name):
                continue
            st = entry.stat(follow_symlinks=False)
        except OSError:
            continue
        if st.st_mtime < cutoff:
            entries.append((entry.path, st.st_size))
    removed = freed = 0
    if entries:
        try:
            with ThreadPoolExecutor(min(6, len(entries))) as pool:
                found = list(pool.map(ours_entry, entries))
        except Exception:
            found = [ours_entry(entry) for entry in entries]
        for path, size, keep in found:
            if not keep:
                continue
            try:
                os.unlink(path)
            except OSError:
                continue
            removed += 1
            freed += size
    print('prune-gradle-cache: removed %d entries, freed %s' % (removed, human(freed)))


try:
    main()
except Exception as failure:
    print('prune-gradle-cache: %s' % failure, file=sys.stderr)
    sys.exit(0)
PY
    return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
    . "$here/root.sh"
    prune_gradle_cache
fi
