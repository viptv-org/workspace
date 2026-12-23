#!/usr/bin/env bash
# Runs merge-pr.sh in a scratch org against a fake gh: an app merge into edge ends
# the unfinished runs of older edge commits, never those of the merged commit or
# of the commit the app gate noted, nor of a commit whose iOS run has a runner, and
# nothing while the gate's commit isn't known.
# A PR whose full check hasn't passed is not merged.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }

export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export FAKE=$tmp/fake GATE_LOCK_ROOT=$tmp/locks
unset GATE_GH FORCE
org=$tmp/org note=$GATE_LOCK_ROOT/viptv-gate-app.lock.commit
mkdir -p "$HOME" "$GATE_LOCK_ROOT" "$FAKE" "$org/scripts" "$tmp/bin"
git config --global user.name t
git config --global user.email t@example.invalid
git init -q "$org"
cp -r "$here/.." "$org/scripts/agents"
printf '#!/usr/bin/env bash\n' > "$org/scripts/agents/lib/prune-targets.sh"

git init -q "$tmp/seed"
commit() { git -C "$tmp/seed" commit -q --allow-empty -m "$1" && git -C "$tmp/seed" rev-parse HEAD; }
c1=$(commit c1) c2=$(commit c2) c3=$(commit c3) c4=$(commit c4)
for repo in app backend; do
    git init -q --bare "$tmp/$repo.git"
    git -C "$tmp/seed" push -q "$tmp/$repo.git" "$c1:refs/heads/edge" "$c1:refs/heads/main"
    git clone -q -b edge "$tmp/$repo.git" "$org/$repo"
    git -C "$tmp/seed" push -q "$tmp/$repo.git" "$c4:refs/heads/edge"
done

cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
"pr view "*"--json headRefOid --jq .headRefOid") echo head ;;
"pr view "*) jq -nr --arg base "$(cat "$FAKE/base")" '{headRefOid: "head", headRefName: "feat/1", baseRefName: $base} | "\(.headRefOid) \(.headRefName) \(.baseRefName)"' ;;
"pr checks "*) cat "$FAKE/checks" ;;
"run list "*) echo '[]' ;;
"api -X PUT "*/merge*) [ ! -e "$FAKE/refuse" ] || { echo 'HTTP 409'; exit 1; }; echo "true $(cat "$FAKE/merged")" ;;
"api "*/jobs*) id=${2%/jobs*}; id=${id##*/}
    [ "$(cat "$FAKE/on-runner" 2>/dev/null)" != unreadable ] || exit 1
    runner=0; ! grep -qx "$id" "$FAKE/on-runner" 2>/dev/null || runner=7
    jq -n --argjson runner "$runner" '{jobs: [{runner_id: 0, steps: []}, {runner_id: $runner, steps: []}]}' | jq -r "$4" ;;
*/force-cancel*) id=${2%/force-cancel}; echo "${id##*/}" >> "$FAKE/ended" ;;
"api "*'?branch='*) [ ! -e "$FAKE/unreadable" ] || exit 1; jq -r "$4" "$FAKE/runs" ;;
*) echo "fake gh: unsupported call: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/bin/gh" "$org/scripts/agents"/*.sh "$org/scripts/agents/lib"/*.sh
export PATH=$tmp/bin:$PATH

i=0
for c in "$c1" "$c2" "$c3" "$c4"; do
    i=$((i + 1))
    for w in "0 app checks" "1 iOS simulator" "2 app real-player"; do
        jq -nc --argjson id "$i${w%% *}" --arg name "${w#* }" --arg sha "$c" \
            '{id: $id, name: $name, head_sha: $sha, event: "push", head_branch: "edge", status: "in_progress", html_url: "https://ci/\($id)"}'
    done
done | jq -s '{workflow_runs: .}' > "$FAKE/runs"

# merges <what> <repo> <base> <merged sha> <note, - for none> <ended runs>
merges() {
    local what=$1 repo=$2 want=$6 ended
    echo "$3" > "$FAKE/base"; echo "$4" > "$FAKE/merged"
    if [ -n "${CHECKS+x}" ]; then echo "$CHECKS"; else jq -nc --arg name "$repo checks" '[{name: $name, bucket: "pass"}]'; fi > "$FAKE/checks"
    rm -f "$FAKE/ended" "$note"; [ "$5" = - ] || echo "$5" > "$note"
    timeout 60 bash "$org/scripts/agents/merge-pr.sh" "$repo" 1 > "$tmp/out" 2>&1; code=$?
    ended=$(sort -n "$FAKE/ended" 2>/dev/null | tr '\n' ' ')
    echo "  $what: ended ${ended:-nothing}"
    [ "${ended% }" = "$want" ] || fail "$what: ended '${ended% }', expected '$want'"
    [ "$code" = "${EXPECT:-0}" ] || fail "$what: exit $code, expected ${EXPECT:-0}"
}

merges "no gate runs" app edge "$c3" idle "10 11 20 21"
merges "the gate tests the oldest commit" app edge "$c3" "$c1" "20 21"
merges "the gate tests a commit in the middle" app edge "$c3" "$c2" "10 11"
merges "the gate tests the merged commit" app edge "$c3" "$c3" "10 11 20 21"
merges "the gate already tests a newer commit" app edge "$c3" "$c4" "10 11 20 21"
echo 11 > "$FAKE/on-runner"
merges "iOS of an older commit has a runner" app edge "$c3" idle "20 21"
merges "iOS of an older commit has a runner while the gate tests another" app edge "$c3" "$c2" ""
echo 20 > "$FAKE/on-runner"
merges "another workflow having a runner spares nothing" app edge "$c3" idle "10 11 20 21"
echo unreadable > "$FAKE/on-runner"
merges "GitHub does not say whether iOS has a runner" app edge "$c3" idle ""
rm "$FAKE/on-runner"
merges "the gate is choosing" app edge "$c3" choosing ""
merges "no gate ever noted a commit" app edge "$c3" - ""
merges "a merge into main" app main "$c3" idle ""
merges "another repo" backend edge "$c3" idle ""
touch "$FAKE/unreadable"
merges "GitHub does not list the runs" app edge "$c3" idle ""
rm "$FAKE/unreadable"
mv "$tmp/app.git" "$tmp/away.git"
merges "the fetch after the merge fails" app edge "$c3" idle ""
grep -q '^cleaned ' "$tmp/out" || fail "a failed fetch stopped the cleanup"
mv "$tmp/away.git" "$tmp/app.git"
touch "$FAKE/refuse"
EXPECT=1 merges "a refused merge" app edge "$c3" idle ""
rm "$FAKE/refuse"
CHECKS='[{"name":"iOS simulator app and tests","bucket":"skipping"}]' EXPECT=2 merges "the test suite is not listed yet" app edge "$c3" idle ""
grep -q 'app checks has not reported' "$tmp/out" || fail "the missing check is not named"
CHECKS= EXPECT=2 merges "the checks are unreadable" app edge "$c3" idle ""
FORCE=1 CHECKS= merges "a forced merge" app edge "$c3" idle "10 11 20 21"

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo PASS
