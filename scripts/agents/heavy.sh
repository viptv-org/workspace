#!/usr/bin/env bash
# Run a heavy Gradle/cargo command in one of VIPTV_HEAVY_SLOTS lock slots
# (default 3). Slot 1 is /tmp/viptv-heavy-build.lock, so plain
# `flock /tmp/viptv-heavy-build.lock …` callers still take a slot.
# The command sees VIPTV_HEAVY_SLOT=<lock path>; a nested heavy.sh, or a tool
# that checks it (app tools/dev-build.sh), reuses that slot instead of taking a
# second one. Each start appends "<utc> slot=<n> waited=<s>s <cwd> <command>"
# to VIPTV_HEAVY_LOG (default /tmp/viptv-heavy.log).
# Usage: scripts/agents/heavy.sh ./gradlew --max-workers=1 :composeApp:desktopTest
set -u
slots=${VIPTV_HEAVY_SLOTS:-3}
dir=${VIPTV_HEAVY_LOCK_DIR:-/tmp}
log=${VIPTV_HEAVY_LOG:-/tmp/viptv-heavy.log}
[ $# -gt 0 ] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }
[ -z "${VIPTV_HEAVY_SLOT:-}" ] || exec "$@"
start=$SECONDS
while :; do
    for i in $(seq 1 "$slots"); do
        lock=$dir/viptv-heavy-build.lock; [ "$i" -gt 1 ] && lock=$dir/viptv-heavy-build-$i.lock
        exec 9>>"$lock"
        if flock -n 9; then
            printf '%s slot=%s waited=%ss %s %s\n' "$(date -u +%FT%TZ)" "$i" "$((SECONDS - start))" "$PWD" "$*" >> "$log" 2>/dev/null
            export VIPTV_HEAVY_SLOT=$lock
            exec "$@"   # the command inherits fd 9 and holds the slot until it exits
        fi
        exec 9>&-
    done
    sleep 5
done
