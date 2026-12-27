#!/usr/bin/env bash
# claim.sh and merge-pr.sh worktree layout and cleanup, with and without a fast
# disk. Run: bash scripts/agents/tests/worktree-disk.sh
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
agents=$(CDPATH='' cd -- "$here/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; [ -f "$tmp/out" ] && sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }
check() { if eval "$1"; then echo "ok: $2"; else fail "$2"; fi; }

export HOME=$tmp/home GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export FAKE=$tmp/fake VIPTV_BACKEND_WT_ROOT=$tmp/tmpwt
mkdir -p "$HOME" "$FAKE"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main

setup() {
    org=$tmp/org
    rm -rf "$org" "$tmp/bin" "$tmp/seed" "$tmp/fast" "$tmp/elsewhere" "$tmp/fake" "$tmp/tv-web.git" "$tmp/backend.git"
    mkdir -p "$org/design" "$org/scripts" "$tmp/bin" "$tmp/fake"
    cp -r "$agents" "$org/scripts/agents"
    printf '#!/usr/bin/env bash\n' > "$org/scripts/agents/lib/prune-targets.sh"
    git init -q "$org"
    git -C "$org" add -A
    git -C "$org" commit -q -m init
    git init -q "$tmp/seed"
    mkdir -p "$tmp/seed/scripts/agents/lib"
    cp "$org/scripts/agents/lib/root.sh" "$tmp/seed/scripts/agents/lib/"
    git -C "$tmp/seed" add -A
    git -C "$tmp/seed" commit -q -m seed
    local head repo
    head=$(git -C "$tmp/seed" rev-parse HEAD)
    for repo in tv-web backend; do
        git init -q --bare "$tmp/$repo.git"
        git -C "$tmp/seed" push -q "$tmp/$repo.git" "$head:refs/heads/main" "$head:refs/heads/edge"
        git clone -q "$tmp/$repo.git" "$org/$repo"
    done
    cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
"api user") echo tester ;;
"issue view") echo "" ;;
"issue develop")
    shift 2
    shift
    while [ $# -gt 0 ]; do
        case $1 in
            -R) repo=${2#viptv-org/}; shift 2 ;;
            --name) branch=$2; shift 2 ;;
            --base) base=$2; shift 2 ;;
            --worktree) wt=$2; shift 2 ;;
            *) shift ;;
        esac
    done
    git -C "$ORG_FAKE/$repo" worktree add -q -b "$branch" "$wt" "origin/$base" &&
        git -C "$ORG_FAKE/$repo" push -q -u origin "$branch" ;;
"issue edit") echo "$*" >> "$FAKE/edits" ;;
"issue comment") echo "$*" >> "$FAKE/comments" ;;
"pr checks") cat "$FAKE/checks" ;;
"pr view")
    case "$*" in
        *"--json headRefOid --jq"*) echo head ;;
        *) echo "head $(cat "$FAKE/branch") main" ;;
    esac ;;
"run list") echo '[]' ;;
"api -X") echo "true $(cat "$FAKE/merged")" ;;
*) echo "fake gh: unsupported call: $*" >&2; exit 1 ;;
esac
SH
    chmod +x "$tmp/bin/gh" "$org/scripts/agents"/*.sh "$org/scripts/agents/lib"/*.sh
    export PATH=$tmp/bin:$PATH ORG_FAKE=$org
    unset VIPTV_FAST_DISK
    export VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk
}

claim() { bash "$org/scripts/agents/claim.sh" "$@" > "$tmp/out" 2>&1; }

# --- unconfigured claims keep today's layout
setup
claim tv-web 7 fix/7-x
check '[ -e "$org/.worktrees/tv-web-7/tv-web/.git" ]' "unconfigured: worktree at .worktrees/tv-web-7/tv-web"
check '[ ! -L "$org/.worktrees/tv-web-7" ]' "unconfigured: the claim folder is a real directory"
check 'git -C "$org/tv-web" worktree list --porcelain | grep -qx "worktree $org/.worktrees/tv-web-7/tv-web"' "unconfigured: git records the documented path"

# --- claiming twice is refused and leaves the first claim alone
claim tv-web 7 fix/7-x
code=$?
check '[ "$code" = 3 ]' "claim twice: exit 3"
grep -q 'already has a worktree' "$tmp/out" || fail "claim twice: not reported"
check '[ -e "$org/.worktrees/tv-web-7/tv-web/.git" ]' "claim twice: the first claim survives"

echo '[{"name":"checks","bucket":"pass"}]' > "$FAKE/checks"
echo deadbeef > "$FAKE/merged"
echo fix/7-x > "$FAKE/branch"
bash "$org/scripts/agents/merge-pr.sh" tv-web 1 > "$tmp/out" 2>&1
code=$?
check '[ "$code" = 0 ]' "unconfigured merge: exit 0"
check '[ ! -e "$org/.worktrees/tv-web-7" ]' "unconfigured merge: the claim folder is gone"
check '! git -C "$org/tv-web" worktree list --porcelain | grep -q tv-web-7' "unconfigured merge: git no longer lists the worktree"

# --- a configured fast disk moves the claim folder and symlinks today's path
setup
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
claim tv-web 8 fix/8-x
check '[ -e "$tmp/fast/worktrees/tv-web-8/tv-web/.git" ]' "configured: worktree on the fast disk"
check '[ -L "$org/.worktrees/tv-web-8" ]' "configured: .worktrees/tv-web-8 is a symlink"
check '[ "$(readlink -f "$org/.worktrees/tv-web-8")" = "$tmp/fast/worktrees/tv-web-8" ]' "configured: the symlink points at the claim folder"
check '[ -e "$org/.worktrees/tv-web-8/tv-web/.git" ]' "configured: the documented path resolves"
check 'git -C "$org/tv-web" worktree list --porcelain | grep -qx "worktree $tmp/fast/worktrees/tv-web-8/tv-web"' "configured: git records the fast-disk path"
mkdir -p "$tmp/fast/worktrees/tv-web-8/design"
check '[ -d "$org/.worktrees/tv-web-8/design" ]' "configured: a sibling beside the worktree resolves through the symlink"

out=$(CDPATH='' cd -- "$org/.worktrees/tv-web-8/tv-web" && bash -c 'set -euo pipefail; . "$1"; printf "%s\n%s\n%s\n" "$ORG_ROOT" "$WS_ROOT" "$(readlink -f "$ORG_ROOT/design")"' _ "$org/.worktrees/tv-web-8/tv-web/scripts/agents/lib/root.sh")
check '[ "$(sed -n 1p <<<"$out")" = "$org" ]' "configured: ORG_ROOT resolves from the fast-disk worktree"
check '[ "$(readlink -f "$(sed -n 2p <<<"$out")")" = "$tmp/fast/worktrees/tv-web-8/tv-web" ]' "configured: WS_ROOT is the worktree"
check '[ "$(sed -n 3p <<<"$out")" = "$org/design" ]' "configured: ../design keeps resolving"

claim backend 9 fix/9-x
check '[ -e "$tmp/fast/worktrees/backend-9/backend/.git" ]' "configured backend: worktree on the fast disk"
check '[ -L "$tmp/tmpwt/backend-9" ]' "configured backend: the /tmp-styled path is a symlink"
check '[ -e "$tmp/tmpwt/backend-9/backend/.git" ]' "configured backend: the documented path resolves"

claim tv-web 8 fix/8-x
code=$?
check '[ "$code" = 3 ]' "configured claim twice: exit 3"
grep -q "already has a worktree at $tmp/fast/worktrees/tv-web-8/tv-web" "$tmp/out" || fail "configured claim twice: the worktree path is not named"

# --- merging removes the worktree, its fast-disk folder and the symlink
echo '[{"name":"checks","bucket":"pass"}]' > "$FAKE/checks"
echo deadbeef > "$FAKE/merged"
echo fix/8-x > "$FAKE/branch"
bash "$org/scripts/agents/merge-pr.sh" tv-web 1 > "$tmp/out" 2>&1
code=$?
check '[ "$code" = 0 ]' "merge: exit 0"
grep -q '^cleaned ' "$tmp/out" || fail "merge: not cleaned"
check '[ ! -e "$tmp/fast/worktrees/tv-web-8" ]' "merge: the claim folder on the fast disk is gone"
check '[ ! -L "$org/.worktrees/tv-web-8" ] && [ ! -e "$org/.worktrees/tv-web-8" ]' "merge: the symlink is gone"
check '[ -d "$tmp/fast/worktrees" ]' "merge: the worktrees root survives"
check '! git -C "$org/tv-web" worktree list --porcelain | grep -q tv-web-8' "merge: git no longer lists the worktree"

# --- a nested worktree (the old-code proof) keeps the claim folder
setup
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
claim tv-web 12 fix/12-x
git -C "$org/tv-web" worktree add -q --detach "$tmp/fast/worktrees/tv-web-12/old/tv-web" origin/main
echo '[{"name":"checks","bucket":"pass"}]' > "$FAKE/checks"
echo deadbeef > "$FAKE/merged"
echo fix/12-x > "$FAKE/branch"
bash "$org/scripts/agents/merge-pr.sh" tv-web 1 > "$tmp/out" 2>&1
code=$?
check '[ "$code" = 0 ]' "nested merge: exit 0"
grep -q "left $tmp/fast/worktrees/tv-web-12: it holds $tmp/fast/worktrees/tv-web-12/old/tv-web" "$tmp/out" || fail "nested merge: the nested worktree is not named"
check '[ ! -e "$tmp/fast/worktrees/tv-web-12/tv-web" ]' "nested merge: the merged worktree is gone"
check '[ -e "$tmp/fast/worktrees/tv-web-12/old/tv-web/.git" ]' "nested merge: the nested worktree survives"
check '[ -L "$org/.worktrees/tv-web-12" ]' "nested merge: the claim symlink stays while its folder is kept"

# --- a nested worktree registered through a symlink is found through the documented symlink
setup
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
claim tv-web 14 fix/14-x
ln -s "$tmp/fast/worktrees/tv-web-14" "$tmp/alias-14"
git -C "$org/tv-web" worktree add -q --detach "$tmp/alias-14/old/tv-web" origin/main
. "$org/scripts/agents/lib/worktree-disk.sh"
export ORG_ROOT=$org WS_ROOT=$org
remove_agent_worktree tv-web "$org/.worktrees/tv-web-14/tv-web" > "$tmp/out" 2>&1; rc=$?
check '[ "$rc" = 2 ]' "nested symlink: returns 2"
check '[ -e "$tmp/fast/worktrees/tv-web-14/old/tv-web/.git" ]' "nested symlink: the nested worktree survives"
grep -q "it holds $tmp/fast/worktrees/tv-web-14/old/tv-web" "$tmp/out" || fail "nested symlink: the nested worktree is not named"

# --- a worktree outside both roots is left alone
setup
export VIPTV_FAST_DISK=$tmp/fast
mkdir -p "$tmp/fast" "$tmp/elsewhere"
git -C "$org/tv-web" worktree add -q -b fix/10-x "$tmp/elsewhere/tv-web" origin/main
echo '[{"name":"checks","bucket":"pass"}]' > "$FAKE/checks"
echo deadbeef > "$FAKE/merged"
echo fix/10-x > "$FAKE/branch"
bash "$org/scripts/agents/merge-pr.sh" tv-web 1 > "$tmp/out" 2>&1
grep -q 'left .* alone: not an agent worktree' "$tmp/out" || fail "refusal: not reported"
check '[ -e "$tmp/elsewhere/tv-web/.git" ]' "refusal: a worktree outside both roots survives"

# --- cleanup never removes the workspace root, a foreign claim folder or the disk root
. "$org/scripts/agents/lib/worktree-disk.sh"
export ORG_ROOT=$org WS_ROOT=$org
export VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk
mkdir -p "$tmp/fast/worktrees/tv-web-13/tv-web" "$tmp/fast/worktrees/tv-web-13/backend" "$tmp/fast/worktrees/tv-web-5"
: > "$tmp/fast/worktrees/tv-web-13/tv-web/.git"
: > "$tmp/fast/worktrees/tv-web-13/backend/.git"
remove_agent_worktree tv-web "$tmp/fast/worktrees/tv-web-13/tv-web" 2>/dev/null; rc=$?
check '[ "$rc" = 2 ]' "cleanup: a claim folder holding another worktree returns 2"
check '[ -e "$tmp/fast/worktrees/tv-web-13/backend/.git" ]' "cleanup: the other worktree survives"
check '[ -d "$tmp/fast/worktrees/tv-web-13" ]' "cleanup: the shared claim folder survives"

ln -s "$org" "$tmp/fast/worktrees/tv-web-5/tv-web"
remove_agent_worktree tv-web "$tmp/fast/worktrees/tv-web-5/tv-web" 2>/dev/null; rc=$?
check '[ "$rc" = 1 ]' "cleanup: a claim folder pointing at the org root is refused"
check '[ -d "$org/design" ] && [ -d "$tmp/fast/worktrees/tv-web-5" ]' "cleanup: nothing of it was removed"

remove_agent_worktree tv-web "$org/tv-web" 2>/dev/null; rc=$?
check '[ "$rc" = 1 ]' "cleanup: a repo clone outside the worktree roots is refused"
check '[ -d "$org/tv-web/.git" ]' "cleanup: the main clone survives"

remove_agent_worktree tv-web "$tmp/fast/worktrees/tv-web" 2>/dev/null; rc=$?
check '[ "$rc" = 1 ]' "cleanup: a path at the worktrees root itself is refused"
check '[ -d "$tmp/fast/worktrees" ]' "cleanup: the worktrees root survives"

ln -s "$tmp/elsewhere" "$tmp/elsewhere/loop"
remove_agent_worktree tv-web "$tmp/elsewhere/loop/tv-web" 2>/dev/null; rc=$?
check '[ "$rc" = 1 ]' "cleanup: a path outside both roots is refused"
check '[ -d "$tmp/elsewhere/tv-web" ]' "cleanup: nothing outside the roots is removed"

fake_remove() {
    ( git() { rm -rf -- "${!#}"; }; timeout() { shift; "$@"; }; remove_agent_worktree "$@" )
}

mkdir -p "$org/.worktrees/tv-web-217/tv-web" "$org/.worktrees/tv-web-217/design"
: > "$org/.worktrees/tv-web-217/tv-web/.git"
: > "$org/.worktrees/tv-web-217/design/.git"
fake_remove design "$org/.worktrees/tv-web-217/design" 2>/dev/null; rc=$?
check '[ "$rc" = 0 ]' "cleanup: a worktree in another claim's folder returns 0"
check '[ ! -e "$org/.worktrees/tv-web-217/design" ]' "cleanup: that worktree is removed"
check '[ -e "$org/.worktrees/tv-web-217/tv-web/.git" ]' "cleanup: the sibling worktree survives"

mkdir -p "$org/.worktrees/scratch/design"
: > "$org/.worktrees/scratch/design/.git"
fake_remove design "$org/.worktrees/scratch/design" 2>/dev/null; rc=$?
check '[ ! -e "$org/.worktrees/scratch" ]' "cleanup: an empty foreign folder is removed"

mkdir -p "$org/.worktrees/app-1459/app"
: > "$org/.worktrees/app-1459/app/.git"
ln -s /nonexistent "$org/.worktrees/app-1459/design"
fake_remove app "$org/.worktrees/app-1459/app" 2>/dev/null; rc=$?
check '[ ! -e "$org/.worktrees/app-1459" ]' "cleanup: a claim folder holding only a leftover symlink is removed"

mkdir -p "$org/.worktrees/app-1460/app" "$org/.worktrees/app-1460/old/app"
: > "$org/.worktrees/app-1460/app/.git"
: > "$org/.worktrees/app-1460/old/app/.git"
fake_remove app "$org/.worktrees/app-1460/app" > "$tmp/out" 2>&1; rc=$?
check '[ "$rc" = 2 ]' "cleanup: a .git below the worktree keeps the claim folder"
check '[ -d "$org/.worktrees/app-1460" ]' "cleanup: that claim folder survives"
grep -q "it holds $org/.worktrees/app-1460/old/app/.git" "$tmp/out" || fail "cleanup: the unknown .git is not named"

mkdir -p "$org/.worktrees/app-1461/app" "$org/.worktrees/app-1461/notes"
: > "$org/.worktrees/app-1461/app/.git"
fake_remove app "$org/.worktrees/app-1461/app" > "$tmp/out" 2>&1; rc=$?
check '[ "$rc" = 0 ]' "cleanup: a claim folder with nothing nested returns 0"
check '[ ! -e "$org/.worktrees/app-1461" ]' "cleanup: that folder is removed with its notes"
! grep -q '^left ' "$tmp/out" || fail "cleanup: nothing nested still reports a left folder"

# --- a bad setting is reported instead of silently used
export VIPTV_FAST_DISK=$tmp/missing
disk=$(fast_disk 2>"$tmp/out")
check '[ -z "$disk" ]' "config: a missing fast disk is not used"
grep -q 'is not a directory' "$tmp/out" || fail "config: the missing fast disk is not reported"

# --- a leftover documented path is settled before anything is created
setup
mkdir -p "$tmp/fast" "$tmp/elsewhere"
export VIPTV_FAST_DISK=$tmp/fast
reset_fake() { : > "$FAKE/edits"; : > "$FAKE/comments"; }
no_claim() {
    local repo=$1 n=$2 label=$3
    git -C "$tmp/$repo.git" rev-parse --verify --quiet "fix/$n-x" > /dev/null && fail "$label: a branch was created on the remote"
    git -C "$org/$repo" worktree list --porcelain | grep -q "fix/$n-x" && fail "$label: a worktree was created"
    [ ! -e "$tmp/fast/worktrees/$repo-$n" ] || fail "$label: a fast-disk folder was created"
    [ ! -s "$FAKE/edits" ] || fail "$label: the issue was assigned"
    [ ! -s "$FAKE/comments" ] || fail "$label: the issue was commented"
    return 0
}

git -C "$org/tv-web" worktree add -q -b fix/12-x "$org/.worktrees/tv-web-12/tv-web" origin/main
reset_fake
claim tv-web 12 fix/12-x
code=$?
check '[ "$code" = 3 ]' "leftover live worktree at the documented path: exit 3"
grep -q "already has a worktree at $org/.worktrees/tv-web-12/tv-web" "$tmp/out" || fail "leftover live worktree: not reported"
check '[ -e "$org/.worktrees/tv-web-12/tv-web/.git" ] && [ ! -e "$tmp/fast/worktrees/tv-web-12" ]' "leftover live worktree: it and the fast disk are untouched"
check '[ ! -s "$FAKE/edits" ] && [ ! -s "$FAKE/comments" ]' "leftover live worktree: the issue is not touched"
rm -rf "$org/.worktrees/tv-web-12"
git -C "$org/tv-web" worktree prune

mkdir -p "$org/.worktrees/tv-web-13"
claim tv-web 13 fix/13-x
code=$?
check '[ "$code" = 0 ]' "empty documented folder: the claim goes on"
check '[ -L "$org/.worktrees/tv-web-13" ] && [ -e "$tmp/fast/worktrees/tv-web-13/tv-web/.git" ]' "empty documented folder: it is replaced by the symlink"

mkdir -p "$org/.worktrees/tv-web-14/tv-web"
reset_fake
claim tv-web 14 fix/14-x
code=$?
check '[ "$code" = 3 ]' "non-empty documented folder without a worktree: exit 3"
grep -q "user/worktrees/tv-web-14 holds no worktree" "$tmp/out" || grep -q "tv-web-14 holds no worktree" "$tmp/out" || fail "non-empty documented folder: the path is not named"
check '[ -d "$org/.worktrees/tv-web-14/tv-web" ]' "non-empty documented folder: nothing was deleted"
no_claim tv-web 14 "non-empty documented folder"

ln -s "$tmp/fast/worktrees/tv-web-15" "$org/.worktrees/tv-web-15"
claim tv-web 15 fix/15-x
code=$?
check '[ "$code" = 0 ]' "dangling symlink: the claim goes on"
check '[ -L "$org/.worktrees/tv-web-15" ] && [ -e "$tmp/fast/worktrees/tv-web-15/tv-web/.git" ]' "dangling symlink: it is replaced by the claim's symlink"

mkdir -p "$tmp/fast/worktrees/tv-web-16"
ln -s "$tmp/fast/worktrees/tv-web-16" "$org/.worktrees/tv-web-16"
claim tv-web 16 fix/16-x
code=$?
check '[ "$code" = 0 ]' "symlink at the claim's own fast folder: the claim goes on"
check '[ -e "$tmp/fast/worktrees/tv-web-16/tv-web/.git" ]' "symlink at the claim's own fast folder: the worktree is there"

ln -s "$tmp/elsewhere" "$org/.worktrees/tv-web-17"
reset_fake
claim tv-web 17 fix/17-x
code=$?
check '[ "$code" = 3 ]' "symlink elsewhere: exit 3"
grep -q "tv-web-17 points at $tmp/elsewhere" "$tmp/out" || fail "symlink elsewhere: the target is not named"
check '[ -L "$org/.worktrees/tv-web-17" ] && [ -d "$tmp/elsewhere" ]' "symlink elsewhere: it and its target are untouched"
no_claim tv-web 17 "symlink elsewhere"

# --- a claim made before the setting stays where it is and still merges
setup
claim tv-web 18 fix/18-x
check '[ -e "$org/.worktrees/tv-web-18/tv-web/.git" ]' "old claim: worktree at the documented path"
mkdir -p "$tmp/fast/worktrees/other-1" && : > "$tmp/fast/worktrees/other-1/keep"
export VIPTV_FAST_DISK=$tmp/fast
echo '[{"name":"checks","bucket":"pass"}]' > "$FAKE/checks"
echo deadbeef > "$FAKE/merged"
echo fix/18-x > "$FAKE/branch"
bash "$org/scripts/agents/merge-pr.sh" tv-web 1 > "$tmp/out" 2>&1
code=$?
check '[ "$code" = 0 ]' "old claim merge: exit 0"
check '[ ! -e "$org/.worktrees/tv-web-18" ]' "old claim merge: the documented folder is gone"
check '[ ! -e "$tmp/fast/worktrees/tv-web-18" ] && [ -e "$tmp/fast/worktrees/other-1/keep" ]' "old claim merge: the fast disk is untouched"

# --- gate and web-sync worktrees: unconfigured keep the old paths
setup
rm -rf "$tmp/tmpwt"
. "$agents/lib/worktree-disk.sh"
export ORG_ROOT=$org WS_ROOT=$org VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk
unset VIPTV_FAST_DISK
for spec in "gate-app app" "gate-backend backend" "web-sync app"; do
    set -- $spec; name=$1; repo=$2
    got=$(shared_worktree_path "$name" "$repo")
    check '[ "$got" = "$tmp/tmpwt/$name/$repo" ]' "unconfigured shared: $name keeps its documented path"
    check '[ ! -e "$tmp/tmpwt/$name" ]' "unconfigured shared: $name creates nothing"
done

# --- configured: a new gate/web-sync worktree goes on the fast disk behind a symlink
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
for spec in "gate-app app" "gate-backend backend" "web-sync app"; do
    set -- $spec; name=$1; repo=$2
    got=$(shared_worktree_path "$name" "$repo")
    check '[ "$got" = "$tmp/fast/worktrees/$name/$repo" ]' "configured shared: $name goes on the fast disk"
    check '[ -L "$tmp/tmpwt/$name" ]' "configured shared: $name documented parent is a symlink"
    check '[ "$(readlink -f "$tmp/tmpwt/$name")" = "$tmp/fast/worktrees/$name" ]' "configured shared: $name symlink points at the fast-disk parent"
    check '[ "$(shared_worktree_path "$name" "$repo")" = "$got" ]' "configured shared: $name resolves the same path again"
done

# --- a real old worktree stays where it is for every gate/web-sync name
setup
rm -rf "$tmp/tmpwt" "$tmp/fast"
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
for spec in "gate-app app" "gate-backend backend" "web-sync app"; do
    set -- $spec; name=$1; repo=$2
    mkdir -p "$tmp/tmpwt/$name/$repo"
    : > "$tmp/tmpwt/$name/$repo/.git"
    got=$(shared_worktree_path "$name" "$repo")
    check '[ "$got" = "$tmp/tmpwt/$name/$repo" ]' "old shared worktree: $name keeps the documented path"
    check '[ ! -L "$tmp/tmpwt/$name" ]' "old shared worktree: $name documented parent is untouched"
    check '[ ! -e "$tmp/fast/worktrees/$name" ]' "old shared worktree: $name creates no fast-disk folder"
done

# --- concurrent starts race on the symlink without nesting a link inside the fast folder
setup
rm -rf "$tmp/tmpwt" "$tmp/fast"
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast
for i in 1 2 3 4 5 6 7 8; do
    ( . "$agents/lib/worktree-disk.sh"; shared_worktree_path gate-app app > "$tmp/race-$i" ) &
done
wait
race_ok=1
for i in 1 2 3 4 5 6 7 8; do
    [ "$(cat "$tmp/race-$i")" = "$tmp/fast/worktrees/gate-app/app" ] || race_ok=0
done
check '[ "$race_ok" = 1 ]' "race shared: every start picks the fast-disk path"
check '[ -L "$tmp/tmpwt/gate-app" ] && [ "$(readlink -f "$tmp/tmpwt/gate-app")" = "$tmp/fast/worktrees/gate-app" ]' "race shared: the documented parent links to the fast parent"
check '[ ! -L "$tmp/fast/worktrees/gate-app/gate-app" ] && [ ! -e "$tmp/fast/worktrees/gate-app/gate-app" ]' "race shared: no link is created inside the fast-disk folder"

# --- remove_agent_worktree never removes a gate or web-sync worktree
setup
rm -rf "$tmp/tmpwt"
mkdir -p "$tmp/fast"
export VIPTV_FAST_DISK=$tmp/fast ORG_ROOT=$org WS_ROOT=$org
export VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk
for spec in "gate-app app" "gate-backend backend" "web-sync app"; do
    set -- $spec; name=$1; repo=$2
    mkdir -p "$tmp/fast/worktrees/$name/$repo"
    : > "$tmp/fast/worktrees/$name/$repo/.git"
    remove_agent_worktree "$repo" "$tmp/fast/worktrees/$name/$repo" 2>/dev/null; rc=$?
    check '[ "$rc" = 1 ]' "cleanup protected: $name on the fast disk is refused"
    check '[ -e "$tmp/fast/worktrees/$name/$repo/.git" ]' "cleanup protected: $name on the fast disk survives"
    mkdir -p "$tmp/tmpwt/$name/$repo"
    : > "$tmp/tmpwt/$name/$repo/.git"
    remove_agent_worktree "$repo" "$tmp/tmpwt/$name/$repo" 2>/dev/null; rc=$?
    check '[ "$rc" = 1 ]' "cleanup protected: $name at the documented path is refused"
    check '[ -e "$tmp/tmpwt/$name/$repo/.git" ]' "cleanup protected: $name at the documented path survives"
done

# --- every gate and web-sync script resolves its worktree through the shared helper
for pair in "app-batch-gate.sh GATE_WORKTREE gate-app" "backend-batch-gate.sh GATE_WORKTREE gate-backend" "web-sync.sh WEB_SYNC_WORKTREE web-sync"; do
    set -- $pair; script=$1 override=$2 name=$3
    grep -q 'shared_worktree_path' "$agents/$script" || fail "$script does not use the shared worktree path helper"
    grep -q "\[$override" "$agents/$script" || grep -q "$override" "$agents/$script" || fail "$script does not keep its worktree override"
    grep -q "$name" "$agents/$script" || fail "$script does not name $name"
done

[ "$failures" = 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo "worktree-disk: all checks passed"
