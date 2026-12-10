#!/usr/bin/env bash
# Checks lib/gate-ci.sh against a stub gh that answers from a script of runs.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

git init -q "$tmp/clone"
GIT_COMMITTER_DATE=@$(( $(date +%s) - 172800 )) git -C "$tmp/clone" -c user.name=t -c user.email=t@t commit -q --allow-empty -m old
old=$(git -C "$tmp/clone" rev-parse HEAD)
git -C "$tmp/clone" -c user.name=t -c user.email=t@t commit -q --allow-empty -m new
new=$(git -C "$tmp/clone" rev-parse HEAD)

# Each call to the stub prints the next answer file's runs as gh's --jq would.
cat > "$tmp/gh" <<'SH'
#!/usr/bin/env bash
n=$(cat "$STUB/calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB/calls"
echo "$@" >> "$STUB/args"
f=$STUB/answer-$n; [ -f "$f" ] || f=$(ls "$STUB"/answer-* | sort -V | tail -1)
[ "$(cat "$f")" = ERROR ] && exit 1
jq -r "$4" "$f"
SH
chmod +x "$tmp/gh"
export GATE_GH=$tmp/gh GATE_CI_POLL=0

runs() {
    local out='{"workflow_runs":['
    local sep=
    for r in "$@"; do
        read -r name event status conclusion <<< "$r"
        [ "$conclusion" = null ] && c=null || c="\"$conclusion\""
        out+="$sep{\"name\":\"${name//_/ }\",\"event\":\"$event\",\"status\":\"$status\",\"conclusion\":$c,\"html_url\":\"https://ci/$name-$event-$status-$conclusion\"}"
        sep=,
    done
    echo "$out]}"
}

# scenario <name> <sha> <wait> <expected state> <expected url fragment> <answers...>
scenario() {
    local name=$1 sha=$2 wait=$3 want=$4 url=$5; shift 5
    export STUB=$tmp/$name; mkdir -p "$STUB"
    local i=0
    for a in "$@"; do i=$((i + 1)); printf '%s\n' "$a" > "$STUB/answer-$i"; done
    out=$(GATE_CI_WAIT=$wait bash -c '. "$1/gate-ci.sh"; gate_ci owner/app "app checks" "$2" "$3"; echo "$GATE_CI $GATE_CI_URL"' _ "$here" "$sha" "$tmp/clone")
    [ "${out%% *}" = "$want" ] || fail "$name: got '$out', expected $want"
    case $out in *"$url"*) ;; *) fail "$name: url '$out' lacks $url" ;; esac
    echo "  $name: $out ($(cat "$STUB/calls") calls)"
}

echo "verdicts:"
scenario green "$old" 0 success app_checks-push-completed-success \
    "$(runs 'app_checks push completed success')"
scenario red "$old" 0 failure app_checks-push-completed-failure \
    "$(runs 'app_checks push completed failure')"
scenario timed-out "$old" 0 failure timed_out \
    "$(runs 'app_checks push completed timed_out')"
scenario rerun-green "$old" 0 success completed-success \
    "$(runs 'app_checks push completed failure' 'app_checks workflow_dispatch completed success')"
scenario cancelled "$old" 0 none - \
    "$(runs 'app_checks push completed cancelled')"
scenario no-run "$old" 0 none - "$(runs)"
scenario other-workflow "$old" 0 none - \
    "$(runs 'Android_release push completed success' 'Experimental_KMP_platforms push completed failure')"
scenario pr-run-ignored "$old" 0 none - \
    "$(runs 'app_checks pull_request completed success')"

echo "waiting:"
scenario waits-for-running "$old" 60 success completed-success \
    "$(runs 'app_checks push in_progress null')" "$(runs 'app_checks push queued null')" \
    "$(runs 'app_checks push completed success')"
[ "$(cat "$tmp/waits-for-running/calls")" = 3 ] || fail "waits-for-running polled $(cat "$tmp/waits-for-running/calls") times, expected 3"
scenario running-past-deadline "$old" 0 pending in_progress \
    "$(runs 'app_checks push in_progress null')"
scenario young-commit-waits-for-run "$new" 60 success completed-success \
    "$(runs)" "$(runs 'app_checks push completed success')"
scenario young-commit-no-run-yet "$new" 0 pending - "$(runs)"
scenario gh-error-retried "$old" 60 success completed-success \
    ERROR "$(runs 'app_checks push completed success')"
scenario gh-error-to-deadline "$old" 0 pending unreadable ERROR

grep -q "head_sha=$old" "$tmp/green/args" || fail "the query does not name the exact SHA: $(cat "$tmp/green/args")"

echo "every gate asks CI first:"
for gate in "$here"/../*-batch-gate.sh; do
    grep -q 'lib/gate-ci.sh' "$gate" || fail "$(basename "$gate") does not source lib/gate-ci.sh"
    grep -q 'gate_ci ' "$gate" || fail "$(basename "$gate") does not call gate_ci"
done

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "PASS"
