#!/usr/bin/env bash
# Git over a connection that may drop, for the gate and promotion scripts.
# Source this file, then:
#
#   git_net <git arguments>            # fetch, ls-remote, submodule update, ...
#   git_push <remote> <object>:<ref>   # with the full ref, like refs/heads/main
#
# Only a dropped connection or a server error is tried again, GIT_NET_TRIES times
# in all (default 3) with GIT_NET_DELAY seconds (default 5) in between, longer
# each time. A rejected push, a refused login or a missing repository fails at
# once. A push whose answer was lost may have arrived, so git_push asks the remote
# before it pushes again: a ref already at the object is a success, and a remote
# that cannot be asked is not pushed to again. The test is lib/git-net.test.sh.

git_net_dropped() {
    ! grep -qiE 'rejected\]|(error:|HTTP) 4[0-9][0-9]' <<< "$1" &&
        grep -qiE "timed out|connection timeout|timeout was reached|could not resolve|(failed|couldn't|could not) (to )?connect|connection (was )?(reset|refused|closed|died)|network is unreachable|no route to host|empty reply|(recv|send) failure|early eof|hung up unexpectedly|unexpected disconnect|RPC failed|ssl_|gnutls|(error:|HTTP) 5[0-9][0-9]" <<< "$1"
}

git_net_pause() {
    echo "git: the connection dropped, trying again" >&2
    sleep $(( ${GIT_NET_DELAY:-5} * $1 ))
}

git_net() {
    local try code
    for (( try = 1; ; try++ )); do
        code=0
        { GIT_NET_SAID=$(LC_ALL=C git "$@" 2>&1 >&3 3>&-) || code=$?; } 3>&1
        [ -z "$GIT_NET_SAID" ] || printf '%s\n' "$GIT_NET_SAID" >&2
        [ "$code" != 0 ] || return 0
        [ "$try" -lt "${GIT_NET_TRIES:-3}" ] && git_net_dropped "$GIT_NET_SAID" || return "$code"
        git_net_pause "$try"
    done
}

git_push() {
    local try code want at
    want=$(git rev-parse -q --verify "${2%%:*}") || { echo "git: nothing to push at ${2%%:*}" >&2; return 1; }
    for (( try = 1; ; try++ )); do
        code=0
        GIT_NET_TRIES=1 git_net push -q "$1" "$2" || code=$?
        [ "$code" != 0 ] || return 0
        git_net_dropped "$GIT_NET_SAID" || return "$code"
        git_net_pause "$try"
        at=$(git_net ls-remote "$1" "${2#*:}") || return "$code"
        [ "${at%%[[:space:]]*}" != "$want" ] || return 0
        [ "$try" -lt "${GIT_NET_TRIES:-3}" ] || return "$code"
    done
}
