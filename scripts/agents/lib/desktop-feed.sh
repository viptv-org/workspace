#!/usr/bin/env bash
# The dev instance's desktop update feeds, <web root>/updates/desktop/<slug>/
# (app docs/APP_UPDATES.md). Source after root.sh; it reads KMP_STATE and
# KMP_HOSTNAME from K8S_DEV_CONFIG (default <org>/.kmp-dev/config.env).
#
#   desktop_feed_lock                  hold the web root until the shell exits;
#                                      kmp.sh stages it under the same lock and
#                                      carries updates/ across rebuilds
#   desktop_feed_code <slug>           version code the feed offers, 0 without one
#   desktop_feed_publish <tool> <artifact> <slug> [tool option...]
#                                      add the artifact with the app's
#                                      publish_desktop_update.py and upload it
#   desktop_feed_unsent                an earlier publish was not uploaded
#   desktop_feed_send                  upload every feed as it is
#
# Publish and send need the lock.
export K8S_DEV_CONFIG=${K8S_DEV_CONFIG:-$ORG_ROOT/.kmp-dev/config.env}
# shellcheck source=/dev/null
. "$K8S_DEV_CONFIG" || return
: "${KMP_STATE:?}" "${KMP_HOSTNAME:?}"
_desktop_feed_unsent=$KMP_STATE/desktop-feed-unsent

desktop_feed_lock() { exec 7>"$KMP_STATE/.web-stage.lock" && flock 7; }

desktop_feed_code() {
    local feed=$KMP_STATE/web/updates/desktop/$1/update.json
    [ -e "$feed" ] || { echo 0; return; }
    jq -e '.version_code | numbers' "$feed"
}

desktop_feed_unsent() { [ -e "$_desktop_feed_unsent" ]; }

desktop_feed_send() {
    "$WS_ROOT/scripts/agents/k8s-dev.sh" put "$KMP_STATE/web/updates" web/updates && rm -f "$_desktop_feed_unsent"
}

desktop_feed_publish() {
    local tool=$1 artifact=$2 slug=$3
    shift 3
    touch "$_desktop_feed_unsent" &&
        python3 "$tool" "$artifact" "$KMP_STATE/web/updates/desktop/$slug" \
            --base-url "https://$KMP_HOSTNAME/updates/desktop/$slug" "$@" &&
        desktop_feed_send
}
