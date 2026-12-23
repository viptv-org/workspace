#!/usr/bin/env bash
# Checks lib/git-net.sh against a git whose connection drops: only a dropped
# connection is tried again, a push whose answer was lost counts when it arrived,
# and every Git network command of the gate and promotion scripts goes through it.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }
export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file GIT_NET_DELAY=0
mkdir -p "$HOME" "$tmp/bin"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main
. "$here/fake-git.sh"
. "$here/git-net.sh"

git init -q --bare "$tmp/remote.git"
git init -q "$tmp/clone"
cd "$tmp/clone" || exit 1
git remote add origin "$tmp/remote.git"
commit() { git commit -q --allow-empty -m "$1" && git rev-parse HEAD; }
c1=$(commit c1) c2=$(commit c2)
side=$(git commit-tree -p "$c1" -m side "$c1^{tree}")
fake_git "$tmp/bin"
export PATH=$tmp/bin:$PATH
timeout_message="fatal: unable to access 'https://github.com/o/r.git/': SSL connection timeout"

# try <what> <exit code> <calls of the subcommand> <subcommand> <command...>
try() {
    local what=$1 want=$2 calls=$3 sub=$4 code=0; shift 4
    "$@" > "$tmp/out" 2>&1 || code=$?
    echo "  $what: exit $code after $(git_calls "$sub") $sub"
    [ "$code" = "$want" ] || fail "$what: exit $code, expected $want"
    [ "$(git_calls "$sub")" = "$calls" ] || fail "$what: $(git_calls "$sub") $sub calls, expected $calls"
    rm -f "$FAKE_GIT"/*
}
remote() { "$REAL_GIT" --git-dir="$tmp/remote.git" rev-parse -q --verify "$1"; }
reset_remote() { "$REAL_GIT" push -q -f origin "$c1:refs/heads/main"; }
reset_remote

echo "a dropped connection:"
while IFS= read -r message; do
    git_fails fetch before "$message"
    try "$message" 0 2 fetch git_net fetch -q origin
done <<MESSAGES
$timeout_message
fatal: unable to access 'https://github.com/o/r.git/': Could not resolve host: github.com
fatal: unable to access 'https://github.com/o/r.git/': Failed to connect to github.com port 443 after 21 ms: Couldn't connect to server
fatal: unable to access 'https://github.com/o/r.git/': OpenSSL SSL_read: Connection reset by peer, errno 104
fatal: unable to access 'https://github.com/o/r.git/': GnuTLS recv error (-110): The TLS connection was non-properly terminated.
fatal: unable to access 'https://github.com/o/r.git/': Empty reply from server
fatal: unable to access 'https://github.com/o/r.git/': The requested URL returned error: 502
error: RPC failed; curl 56 Recv failure: Connection timed out
fatal: early EOF
fatal: the remote end hung up unexpectedly
MESSAGES
for _ in 1 2 3; do git_fails fetch before "$timeout_message"; done
try "it never comes back" 128 3 fetch git_net fetch -q origin
git_fails ls-remote before "$timeout_message"
try "ls-remote" 0 2 ls-remote git_net ls-remote origin refs/heads/main
git_fails fetch before "$timeout_message"
try "in another directory" 0 2 fetch git_net -C "$tmp/clone" fetch -q origin

echo "anything else fails at once:"
while IFS= read -r message; do
    git_fails fetch before "$message"
    try "$message" 128 1 fetch git_net fetch -q origin
done <<'MESSAGES'
fatal: unable to access 'https://github.com/o/r.git/': The requested URL returned error: 403
error: RPC failed; HTTP 403 curl 22 The requested URL returned error: 403
fatal: Authentication failed for 'https://github.com/o/r.git/'
fatal: repository 'https://github.com/o/timeout.git/' not found
fatal: couldn't find remote ref refs/heads/fix/1-timeout
error: unable to delete 'fix/110-timeout': remote ref does not exist
MESSAGES
try "a real missing remote" 128 1 fetch git_net fetch -q "$tmp/missing.git"

echo "output:"
[ "$(git_net ls-remote origin refs/heads/main 2>/dev/null | cut -f1)" = "$c1" ] || fail "ls-remote output is lost"
rm -f "$FAKE_GIT"/*

echo "pushes:"
git_fails push before "$timeout_message"
try "a push that did not arrive" 0 2 push git_push origin "$c2:refs/heads/main"
[ "$(remote refs/heads/main)" = "$c2" ] || fail "main is not at the pushed commit"
reset_remote
git_fails push after "$timeout_message"
try "a push whose answer was lost" 0 1 push git_push origin "$c2:refs/heads/main"
[ "$(remote refs/heads/main)" = "$c2" ] || fail "main is not at the pushed commit"
git tag -a good/1 -m good "$c2"
git_fails push after "$timeout_message"
try "a tag whose answer was lost" 0 1 push git_push origin refs/tags/good/1:refs/tags/good/1
[ "$(remote refs/tags/good/1)" = "$("$REAL_GIT" rev-parse refs/tags/good/1)" ] || fail "the tag is not on the remote"
try "a push that is not a fast-forward" 1 1 push git_push origin "$side:refs/heads/main"
grep -q rejected "$tmp/out" || fail "the rejection is not shown"
git tag -f -a good/1 -m other "$c1" > /dev/null
try "a tag that exists" 1 1 push git_push origin refs/tags/good/1:refs/tags/good/1
reset_remote
for _ in 1 2 3; do git_fails push before "$timeout_message"; done
try "a push that never gets through" 128 3 push git_push origin "$c2:refs/heads/main"
[ "$(remote refs/heads/main)" = "$c1" ] || fail "a failed push moved main"
git_fails push before "$timeout_message"
for _ in 1 2 3; do git_fails ls-remote before "$timeout_message"; done
try "no push again while the remote cannot be asked" 128 1 push git_push origin "$c2:refs/heads/main"

echo "every gate and promotion script uses it:"
for script in app-batch-gate.sh backend-batch-gate.sh promote.sh merge-pr.sh queue-check.sh dev-gateway.sh lib/gate-ci.sh; do
    bare=$(grep -nE '(^|[^_[:alnum:]])git( -C [^ ]+)? (fetch|push|ls-remote|submodule update)' "$here/../$script" | grep -vE '^[0-9]+:[[:space:]]*#')
    [ -z "$bare" ] || { : > "$tmp/out"; fail "$script calls git without a retry: $bare"; }
done

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo PASS
