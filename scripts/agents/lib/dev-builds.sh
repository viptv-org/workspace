#!/usr/bin/env bash
# What commit each dev build target carries, so the app gate never puts the
# same commit out twice nor an older one over a newer one. Source this file,
# set DEV_BUILDS_STATE to the dev instance's state directory, then:
#
#   dev_build_due <target> <sha> <clone>   # says why and fails when it isn't
#   dev_build_done <target> <sha>          # record a finished install/publish
#   dev_builds_at <sha>                    # the targets that carry the commit
#
# Targets are tv, android-feed, desktop-feed and web. The web app names its own
# commit in web/REVISION, which web-sync.sh writes too; the others are recorded
# in <DEV_BUILDS_STATE>/dev-builds/<target>. The test is lib/app-gate.test.sh.
DEV_BUILD_TARGETS="tv android-feed desktop-feed web"

dev_build_file() {
    if [ "$1" = web ]; then echo "$DEV_BUILDS_STATE/web/REVISION"
    else echo "$DEV_BUILDS_STATE/dev-builds/$1"; fi
}

dev_build_due() {
    local target=$1 sha=$2 clone=$3 at
    at=$(cat "$(dev_build_file "$target")" 2>/dev/null)
    [ -n "$at" ] || return 0
    if [ "$at" = "$sha" ]; then
        echo "$target already carries ${sha:0:7}"
        return 1
    fi
    if git -C "$clone" merge-base --is-ancestor "$sha" "$at" 2>/dev/null; then
        echo "$target carries the newer ${at:0:7}; ${sha:0:7} does not replace it"
        return 1
    fi
}

dev_build_done() {
    local file
    file=$(dev_build_file "$1")
    mkdir -p "$(dirname "$file")" && printf '%s\n' "$2" > "$file.new" && mv -f "$file.new" "$file"
}

dev_builds_at() {
    local target found=
    for target in $DEV_BUILD_TARGETS; do
        [ "$(cat "$(dev_build_file "$target")" 2>/dev/null)" != "$1" ] || found="$found${found:+, }$target"
    done
    echo "$found"
}
