#!/usr/bin/env bash
# A git whose connection drops on demand, for the script tests. Source this file, then:
#
#   fake_git <dir>                                      # writes <dir>/git and exports FAKE_GIT
#   git_fails <subcommand> <before|after> <message>     # its next call prints this and fails
#
# before: nothing reached the remote; after: the command worked and only its answer
# was lost. Calls of one subcommand fail in the order given, then work again.
# $FAKE_GIT/calls lists every call. Put <dir> first in PATH.

fake_git() {
    FAKE_GIT=$1/git-state REAL_GIT=$(command -v git)
    export FAKE_GIT REAL_GIT
    mkdir -p "$FAKE_GIT"
    cat > "$1/git" <<'SH'
#!/usr/bin/env bash
mkdir -p "$FAKE_GIT"
echo "$*" >> "$FAKE_GIT/calls"
args=("$@")
[ "${1:-}" != -C ] || args=("${@:3}")
queue=$FAKE_GIT/fail-${args[0]:-}
[ -s "$queue" ] || exec "$REAL_GIT" "$@"
IFS='|' read -r when message < "$queue"
sed -i 1d "$queue"
[ "$when" = before ] || "$REAL_GIT" "$@" || exit
echo "$message" >&2
exit 128
SH
    chmod +x "$1/git"
}

git_fails() { echo "$2|$3" >> "$FAKE_GIT/fail-$1"; }
git_calls() { grep -cE "(^| )$1 " "$FAKE_GIT/calls"; }
