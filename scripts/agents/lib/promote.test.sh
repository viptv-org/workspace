#!/usr/bin/env bash
# Runs promote.sh in a scratch org against a fake gh: the promoted PRs come from
# GitHub's merged list, including carried-in and direct-to-main PRs, reopened
# issues stay open, Refs-only PRs close nothing, and GitHub failures are retried.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }

export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export FAKE=$tmp/fake PROMOTE_RETRY_DELAY=0
org=$tmp/org
mkdir -p "$HOME" "$FAKE" "$org/scripts" "$tmp/bin"
git config --global user.name t
git config --global user.email t@example.invalid
git init -q "$org"
cp -r "$here/.." "$org/scripts/agents"

cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
fail() { echo "${1:-fake gh failure}" >&2; exit 1; }
maybe_fail() {
    local key=$1
    [ ! -e "$FAKE/fail-$key" ] || fail "HTTP 504"
    if [ -e "$FAKE/flaky-$key" ]; then
        local n
        n=$(( $(cat "$FAKE/flaky-$key" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$FAKE/flaky-$key"
        [ "$n" -gt "$(cat "$FAKE/flaky-$key.limit")" ] || fail "HTTP 504"
    fi
}
case "$1 $2" in
"pr list")
    maybe_fail list
    cat "$FAKE/prs.json" ;;
"pr view")
    maybe_fail "pr-$3"
    jq -c --argjson n "$3" '.[] | select(.number == $n) | {body, headRefName}' "$FAKE/prs.json" ;;
"issue view")
    maybe_fail "issue-$3"
    cat "$FAKE/issue-$3.state" ;;
"issue close")
    maybe_fail "close-$3"
    echo "$3" >> "$FAKE/closed" ;;
"api "*)
    shift
    path='' expr='' slurp=0
    while [ $# -gt 0 ]; do
        case "$1" in
        --paginate) shift ;;
        --slurp) slurp=1; shift ;;
        --jq) expr=$2; shift 2 ;;
        repos/*) path=$1; shift ;;
        *) fail "fake gh unsupported api arg $1" ;;
        esac
    done
    [ "$slurp" = 0 ] || [ -z "$expr" ] ||
        fail "the --slurp option is not supported with --jq or --template"
    case "$path" in
    repos/viptv-org/*/issues/*/events)
        n=${path#*/issues/}; n=${n%/events}
        maybe_fail "events-$n"
        page=$(cat "$FAKE/events-$n.json" 2>/dev/null || echo '[]')
        if [ -n "$expr" ]; then jq -r "$expr" <<< "$page"; else cat "$FAKE/events-$n.json" 2>/dev/null || echo '[]'; fi ;;
    *) fail "fake gh unsupported api $path" ;;
    esac ;;
*) fail "fake gh unsupported call: $*" ;;
esac
SH
chmod +x "$tmp/bin/gh" "$org/scripts/agents"/*.sh "$org/scripts/agents/lib"/*.sh
export PATH=$tmp/bin:$PATH

gitx() { command git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }
gitx init -q "$tmp/seed"
gitx -C "$tmp/seed" commit -q --allow-empty -m base
base=$(gitx -C "$tmp/seed" rev-parse HEAD)
tree=$(gitx -C "$tmp/seed" rev-parse "$base^{tree}")
mk() { local msg=$1; shift; printf '%s\n' "$msg" | gitx -C "$tmp/seed" commit-tree "$tree" "$@"; }
git init -q --bare "$tmp/app.git"
gitx -C "$tmp/seed" push -q "$tmp/app.git" "$base:refs/heads/main" "$base:refs/heads/edge"
git clone -q -b main "$tmp/app.git" "$org/app"

pr() {
    jq -nc --argjson number "$1" --arg body "$2" --arg headRefName "$3" --arg headRefOid "$4" --arg merge "$5" --arg mergedAt "$6" \
        '{number: $number, body: $body, headRefName: $headRefName, headRefOid: $headRefOid, mergeCommit: {oid: $merge}, mergedAt: $mergedAt}'
}
issue() {
    printf '%s\n' "$2" > "$FAKE/issue-$1.state"
    printf '%s\n' "${3:-[]}" > "$FAKE/events-$1.json"
}
new_case() {
    rm -rf "$FAKE"
    mkdir -p "$FAKE"
    : > "$FAKE/closed"
    : > "$FAKE/calls"
}
run_promote() {
    local what=$1 old=$2 target=$3
    gitx -C "$tmp/seed" push -q -f "$tmp/app.git" "$old:refs/heads/main" "$target:refs/heads/edge" ||
        { fail "$what: cannot seed the bare repo"; return; }
    : > "$FAKE/calls"
    timeout 60 bash "$org/scripts/agents/promote.sh" app "$target" > "$tmp/out" 2>&1
    code=$?
    echo "$code" > "$tmp/code"
}
closed() { sort -n "$FAKE/closed" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
expect_closed() {
    local what=$1 want=$2 got
    got=$(closed)
    echo "  $what: closed ${got:-nothing}"
    [ "$got" = "$want" ] || fail "$what: closed '$got', expected '$want'"
}
expect_ok() {
    local what=$1
    [ "$(cat "$tmp/code")" = 0 ] || fail "$what: exit $(cat "$tmp/code"), expected 0"
}

new_case
f1=$(mk "fix: normal" -p "$base")
m1=$(mk "Merge pull request #1 from viptv-org/fix/101-normal" -p "$base" -p "$f1")
pr 1 "Closes viptv-org/app#101" fix/101-normal "$f1" "$m1" "2026-12-01T09:00:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 101 OPEN
run_promote "normal merge" "$base" "$m1"
expect_closed "normal merge" 101
expect_ok "normal merge"

new_case
f2=$(mk "fix: squash original" -p "$base")
s2=$(mk "fix: squash (#2)" -p "$base")
pr 2 "Closes viptv-org/app#102" fix/102-squash "$f2" "$s2" "2026-12-01T09:01:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 102 OPEN
run_promote "squash" "$base" "$s2"
expect_closed "squash" 102
expect_ok "squash"

new_case
f3=$(mk "fix: inner" -p "$base")
c3=$(mk "Merge branch 'fix/103-inner' into fix/104-outer" -p "$base" -p "$f3")
c4=$(mk "Merge pull request #4 from viptv-org/fix/104-outer" -p "$base" -p "$c3")
{
    pr 3 "Closes viptv-org/app#103" fix/103-inner "$f3" "$c3" "2026-12-01T09:02:00Z"
    pr 4 "Refs viptv-org/app#104" fix/104-outer "$c3" "$c4" "2026-12-01T09:03:00Z"
} | jq -s . > "$FAKE/prs.json"
issue 103 OPEN
issue 104 OPEN
run_promote "carried-in PR" "$base" "$c4"
expect_closed "carried-in PR" 103
expect_ok "carried-in PR"

new_case
f5=$(mk "fix: direct" -p "$base")
d5=$(mk "Merge pull request #5 from viptv-org/fix/105-direct" -p "$base" -p "$f5")
t5=$(mk "Merge branch 'main' into edge" -p "$d5" -p "$f5")
pr 5 "Closes viptv-org/app#105" fix/105-direct "$f5" "$d5" "2026-12-01T09:04:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 105 OPEN
run_promote "direct-to-main PR" "$d5" "$t5"
expect_closed "direct-to-main PR" 105
expect_ok "direct-to-main PR"

new_case
f6=$(mk "fix: already main" -p "$base")
d6=$(mk "Merge pull request #6 from viptv-org/fix/106-main" -p "$base" -p "$f6")
pr 6 "Closes viptv-org/app#106" fix/106-main "$f6" "$d6" "2026-12-01T09:05:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 106 OPEN
run_promote "main already at sha" "$d6" "$d6"
expect_closed "main already at sha" 106
expect_ok "main already at sha"

new_case
f7=$(mk "fix: reopened" -p "$base")
m7=$(mk "Merge pull request #7 from viptv-org/fix/107-reopened" -p "$base" -p "$f7")
pr 7 "Closes viptv-org/app#107" fix/107-reopened "$f7" "$m7" "2026-12-01T10:00:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 107 OPEN '[{"event":"reopened","created_at":"2026-12-01T11:00:00Z"}]'
run_promote "reopened issue" "$base" "$m7"
expect_closed "reopened issue" ""
expect_ok "reopened issue"

new_case
f8=$(mk "fix: refs only" -p "$base")
m8=$(mk "Merge pull request #8 from viptv-org/fix/108-refs" -p "$base" -p "$f8")
pr 8 "Refs viptv-org/app#108" fix/108-refs "$f8" "$m8" "2026-12-01T09:06:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 108 OPEN
run_promote "Refs-only PR" "$base" "$m8"
expect_closed "Refs-only PR" ""
expect_ok "Refs-only PR"

new_case
f9=$(mk "fix: fallback" -p "$base")
m9=$(mk "Merge pull request #9 from viptv-org/fix/109-fallback" -p "$base" -p "$f9")
pr 9 "No issue named in the body" fix/109-fallback "$f9" "$m9" "2026-12-01T09:07:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 109 OPEN
run_promote "branch-name fallback" "$base" "$m9"
expect_closed "branch-name fallback" 109
expect_ok "branch-name fallback"

new_case
f10=$(mk "fix: timeout" -p "$base")
m10=$(mk "Merge pull request #10 from viptv-org/fix/110-timeout" -p "$base" -p "$f10")
f11=$(mk "fix: after timeout" -p "$m10")
m11=$(mk "Merge pull request #11 from viptv-org/fix/111-after" -p "$m10" -p "$f11")
{
    pr 10 "Closes viptv-org/app#110" fix/110-timeout "$f10" "$m10" "2026-12-01T09:08:00Z"
    pr 11 "Closes viptv-org/app#111" fix/111-after "$f11" "$m11" "2026-12-01T09:09:00Z"
} | jq -s . > "$FAKE/prs.json"
issue 110 OPEN
issue 111 OPEN
: > "$FAKE/fail-issue-110"
run_promote "GitHub timeout" "$base" "$m11"
expect_closed "GitHub timeout" 111
expect_ok "GitHub timeout"
grep -q '110' "$tmp/out" || fail "GitHub timeout: the failed issue is not named"
[ "$(grep -c '^issue view 110 ' "$FAKE/calls")" = 3 ] || fail "GitHub timeout: issue #110 was not retried three times"

new_case
f12=$(mk "fix: flaky" -p "$base")
m12=$(mk "Merge pull request #12 from viptv-org/fix/112-flaky" -p "$base" -p "$f12")
pr 12 "Closes viptv-org/app#112" fix/112-flaky "$f12" "$m12" "2026-12-01T09:10:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 112 OPEN
: > "$FAKE/flaky-issue-112"
echo 1 > "$FAKE/flaky-issue-112.limit"
run_promote "GitHub failure retried" "$base" "$m12"
expect_closed "GitHub failure retried" 112
expect_ok "GitHub failure retried"

new_case
f13=$(mk "fix: list timeout" -p "$base")
m13=$(mk "Merge pull request #13 from viptv-org/fix/113-list" -p "$base" -p "$f13")
pr 13 "Closes viptv-org/app#113" fix/113-list "$f13" "$m13" "2026-12-01T09:11:00Z" |
    jq -s . > "$FAKE/prs.json"
issue 113 OPEN
: > "$FAKE/fail-list"
run_promote "merged list timeout" "$base" "$m13"
expect_closed "merged list timeout" ""
expect_ok "merged list timeout"
grep -qi 'merged PRs\|lists merged' "$tmp/out" || fail "merged list timeout: the failure is not named"
! grep -q '^pr view ' "$FAKE/calls" || fail "used one pr view call per PR"

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo PASS
