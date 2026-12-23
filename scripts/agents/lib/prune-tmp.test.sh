#!/usr/bin/env bash
# Checks prune-tmp.sh: removes old top-level entries owned by the current user
# that no process holds, keeps young entries (mtime or ctime), sockets and
# fifos, unreadable or foreign-owned ones, never follows a symlink out of
# <disk>/tmp, deletes nothing on an empty snapshot or without lsof or fuser,
# and refuses a missing or / fast disk setting.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/prune-tmp.sh
tmp=$(mktemp -d)
cleanup() { chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT
mkdir -p "$tmp/home" "$tmp/no-file-dir"
export HOME=$tmp/home
export VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk
export VIPTV_FAST_DISK=$tmp/fast
unset PRUNE_TMP_UID
base=$(date +%s)
RUN_NOW=$((base + 4 * 86400))
export PRUNE_TMP_NOW=$RUN_NOW
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
check() { if eval "$1"; then echo "ok: $2"; else fail "$2"; fi; }
old() { touch -h -d "@$((base - 4 * 86400))" "$@"; }
young() { touch -h -d "@$((base + 2 * 86400))" "$@"; }

reset_fast() {
    rm -rf "$tmp/fast"
    mkdir -p "$tmp/fast/tmp" "$tmp/fast/other"
}

run() {
    out=$(timeout 30 bash "$script" 2>"$tmp/err")
    code=$?
}

# --- old top-level files and folders go, young ones, the tmp dir and its siblings stay
reset_fast
printf x > "$tmp/fast/tmp/oldfile"
old "$tmp/fast/tmp/oldfile"
printf x > "$tmp/fast/tmp/newfile"
young "$tmp/fast/tmp/newfile"
mkdir -p "$tmp/fast/tmp/olddir/sub"
printf x > "$tmp/fast/tmp/olddir/sub/oldchild"
old "$tmp/fast/tmp/olddir/sub/oldchild" "$tmp/fast/tmp/olddir/sub" "$tmp/fast/tmp/olddir"
mkdir -p "$tmp/fast/tmp/newdir"
printf x > "$tmp/fast/tmp/newdir/f"
young "$tmp/fast/tmp/newdir/f"
mkdir -p "$tmp/fast/other/oldoutside"
printf x > "$tmp/fast/other/oldoutside/f"
old "$tmp/fast/other/oldoutside/f" "$tmp/fast/other/oldoutside" "$tmp/fast/other"
old "$tmp/fast/tmp"
run
check '[ "$code" = 0 ]' "old entries: exit 0"
check '[ ! -e "$tmp/fast/tmp/oldfile" ]' "old entries: an old file is removed"
check '[ ! -e "$tmp/fast/tmp/olddir" ]' "old entries: an old folder and its contents are removed"
check '[ -e "$tmp/fast/tmp/newfile" ]' "old entries: a young file stays"
check '[ -e "$tmp/fast/tmp/newdir/f" ]' "old entries: a young folder stays"
check '[ -d "$tmp/fast/tmp" ]' "old entries: the tmp dir itself stays"
check '[ -e "$tmp/fast/other/oldoutside/f" ]' "old entries: a sibling outside tmp stays"
check 'grep -q "prune-tmp: removed oldfile" <<<"$out"' "old entries: the removed file is printed"
check 'grep -q "prune-tmp: removed olddir" <<<"$out"' "old entries: the removed folder is printed"
check '[ "$(grep -c "prune-tmp: removed " <<<"$out")" = 2 ]' "old entries: one line per removed entry"
check 'grep -q "prune-tmp: total freed " <<<"$out"' "old entries: a total is printed"

# --- age is the newest mtime or ctime inside, and only top-level entries are considered
reset_fast
mkdir -p "$tmp/fast/tmp/oldwithyoung"
printf x > "$tmp/fast/tmp/oldwithyoung/young"
young "$tmp/fast/tmp/oldwithyoung/young"
old "$tmp/fast/tmp/oldwithyoung"
mkdir -p "$tmp/fast/tmp/youngwithold"
printf x > "$tmp/fast/tmp/youngwithold/oldchild"
old "$tmp/fast/tmp/youngwithold/oldchild"
young "$tmp/fast/tmp/youngwithold"
mkdir -p "$tmp/fast/tmp/olddeep/a/b"
printf x > "$tmp/fast/tmp/olddeep/a/b/oldchild"
old "$tmp/fast/tmp/olddeep/a/b/oldchild" "$tmp/fast/tmp/olddeep/a/b" "$tmp/fast/tmp/olddeep/a" "$tmp/fast/tmp/olddeep"
run
check '[ -e "$tmp/fast/tmp/oldwithyoung/young" ]' "newest mtime: a young file inside an old folder keeps it"
check '[ -e "$tmp/fast/tmp/youngwithold/oldchild" ]' "top-level only: an old file inside a young folder stays"
check '[ ! -e "$tmp/fast/tmp/olddeep" ]' "newest mtime: an all-old nested folder is removed"

# --- old mtimes on everything, but ctime just now, keeps the entry
reset_fast
mkdir -p "$tmp/fast/tmp/justcreated"
printf x > "$tmp/fast/tmp/justcreated/f"
old "$tmp/fast/tmp/justcreated/f" "$tmp/fast/tmp/justcreated"
out=$(env PRUNE_TMP_NOW=$base timeout 30 bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "ctime: exit 0"
check '[ -e "$tmp/fast/tmp/justcreated/f" ]' "ctime: old mtimes with a fresh ctime stay"

# --- a symlink is removed by itself; its target outside tmp is never touched
reset_fast
mkdir -p "$tmp/outside/target"
printf x > "$tmp/outside/target/young"
young "$tmp/outside/target/young"
old "$tmp/outside/target"
ln -s "$tmp/outside/target" "$tmp/fast/tmp/oldlink"
old "$tmp/fast/tmp/oldlink"
run
check '[ ! -L "$tmp/fast/tmp/oldlink" ]' "symlink: an old link is removed"
check '[ -e "$tmp/outside/target/young" ]' "symlink: the folder it points at and its content stay"

reset_fast
rm -rf "$tmp/fast/tmp" "$tmp/outside-tmp"
mkdir -p "$tmp/outside-tmp"
printf x > "$tmp/outside-tmp/old"
old "$tmp/outside-tmp/old" "$tmp/outside-tmp"
ln -s "$tmp/outside-tmp" "$tmp/fast/tmp"
run
check '[ -e "$tmp/outside-tmp/old" ]' "symlink: a tmp dir that is itself a symlink is not followed"

# --- open files, open directories and mappings are kept
reset_fast
printf x > "$tmp/fast/tmp/openfile"
old "$tmp/fast/tmp/openfile"
( exec 9>>"$tmp/fast/tmp/openfile"; sleep 30 ) &
holder=$!
for _ in $(seq 1 100); do
    [ -n "$(lsof -t "$tmp/fast/tmp/openfile" 2>/dev/null)" ] && break
    sleep 0.05
done
run
check '[ -e "$tmp/fast/tmp/openfile" ]' "open file: an open old file stays"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
run
check '[ ! -e "$tmp/fast/tmp/openfile" ]' "open file: the file goes once it is closed"

reset_fast
mkdir -p "$tmp/fast/tmp/opendir"
printf x > "$tmp/fast/tmp/opendir/f"
old "$tmp/fast/tmp/opendir/f" "$tmp/fast/tmp/opendir"
( cd "$tmp/fast/tmp/opendir" && exec sleep 30 ) &
holder=$!
for _ in $(seq 1 100); do
    [ "$(readlink "/proc/$holder/cwd" 2>/dev/null)" = "$tmp/fast/tmp/opendir" ] && break
    sleep 0.05
done
run
check '[ -d "$tmp/fast/tmp/opendir" ]' "open directory: a directory used as a working dir stays"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
run
check '[ ! -e "$tmp/fast/tmp/opendir" ]' "open directory: the directory goes once unused"

if command -v python3 >/dev/null 2>&1; then
    reset_fast
    mkdir -p "$tmp/fast/tmp/mapped"
    python3 - "$tmp/fast/tmp/mapped/f" "$tmp/ready" <<'PY' &
import mmap, os, sys, time
path, marker = sys.argv[1], sys.argv[2]
with open(path, 'w+b') as fh:
    fh.write(b'x' * 4096)
    fh.flush()
    mapped = mmap.mmap(fh.fileno(), 4096)
    os.unlink(path)
    with open(marker, 'w') as mh:
        mh.write('1')
    time.sleep(30)
PY
    mapper=$!
    for _ in $(seq 1 100); do [ -e "$tmp/ready" ] && break; sleep 0.05; done
    rm -f "$tmp/ready"
    old "$tmp/fast/tmp/mapped"
    run
    check '[ -d "$tmp/fast/tmp/mapped" ]' "deleted mapping: a directory holding a deleted mapped file stays"
    kill "$mapper" 2>/dev/null
    wait "$mapper" 2>/dev/null
    run
    check '[ ! -e "$tmp/fast/tmp/mapped" ]' "deleted mapping: the directory goes once the mapping ends"
fi

# --- folders holding a socket or a fifo stay
reset_fast
mkdir -p "$tmp/fast/tmp/withfifo"
mkfifo "$tmp/fast/tmp/withfifo/pipe"
old "$tmp/fast/tmp/withfifo"
mkdir -p "$tmp/fast/tmp/withsocket"
if command -v python3 >/dev/null 2>&1; then
python3 - "$tmp/fast/tmp/withsocket/sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.close()
PY
fi
old "$tmp/fast/tmp/withsocket"
mkdir -p "$tmp/fast/tmp/plainold"
printf x > "$tmp/fast/tmp/plainold/f"
old "$tmp/fast/tmp/plainold/f" "$tmp/fast/tmp/plainold"
run
check '[ -d "$tmp/fast/tmp/withfifo" ]' "special files: a folder holding a fifo stays"
if command -v python3 >/dev/null 2>&1; then
    check '[ -d "$tmp/fast/tmp/withsocket" ]' "special files: a folder holding a socket stays"
fi
check '[ ! -e "$tmp/fast/tmp/plainold" ]' "special files: a plain old folder still goes"

# --- entries owned by another user are kept
reset_fast
printf x > "$tmp/fast/tmp/mine"
printf x > "$tmp/fast/tmp/foreign"
old "$tmp/fast/tmp/mine" "$tmp/fast/tmp/foreign"
chown 1 "$tmp/fast/tmp/foreign" 2>/dev/null || sudo -n chown 1 "$tmp/fast/tmp/foreign" 2>/dev/null || true
if [ "$(stat -c %u "$tmp/fast/tmp/foreign" 2>/dev/null)" != "$(id -u)" ]; then
    run
    check '[ -e "$tmp/fast/tmp/foreign" ]' "ownership: a foreign-owned entry stays"
    check '[ ! -e "$tmp/fast/tmp/mine" ]' "ownership: the current user's entry is removed"
else
    out=$(env PRUNE_TMP_UID=1 VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
        timeout 30 bash "$script" 2>"$tmp/err")
    code=$?
    check '[ "$code" = 0 ] && [ -e "$tmp/fast/tmp/mine" ] && [ -e "$tmp/fast/tmp/foreign" ]' \
        "ownership: entries not owned by the pruning uid stay"
fi

# --- unreadable entries are kept
reset_fast
mkdir -p "$tmp/fast/tmp/locked"
printf x > "$tmp/fast/tmp/locked/f"
old "$tmp/fast/tmp/locked/f" "$tmp/fast/tmp/locked"
chmod 000 "$tmp/fast/tmp/locked"
printf x > "$tmp/fast/tmp/unreadable"
old "$tmp/fast/tmp/unreadable"
chmod 000 "$tmp/fast/tmp/unreadable"
run
check '[ -d "$tmp/fast/tmp/locked" ]' "unreadable: an unreadable directory stays"
check '[ -f "$tmp/fast/tmp/unreadable" ]' "unreadable: an unreadable file stays"
chmod 700 "$tmp/fast/tmp/locked"
chmod 600 "$tmp/fast/tmp/unreadable"

# --- without lsof and fuser nothing is pruned
reset_fast
printf x > "$tmp/fast/tmp/nolsof"
old "$tmp/fast/tmp/nolsof"
mkdir -p "$tmp/bin"
for cmd in bash dirname realpath mkdir find stat awk date du rm numfmt id ls cut; do
    p=$(command -v "$cmd" 2>/dev/null) || continue
    ln -sf "$p" "$tmp/bin/$cmd"
done
out=$(timeout 30 env PATH="$tmp/bin" VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
    /bin/bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "no lsof/fuser: exit 0"
check '[ -e "$tmp/fast/tmp/nolsof" ]' "no lsof/fuser: nothing is removed"
check '[ ! -e "$tmp/bin/lsof" ] && [ ! -e "$tmp/bin/fuser" ]' "no lsof/fuser: the test PATH hides lsof and fuser"

# --- no old entries prints the total without looking at lsof
reset_fast
printf x > "$tmp/fast/tmp/youngonly"
young "$tmp/fast/tmp/youngonly"
mkdir -p "$tmp/bin-openlog"
for cmd in lsof fuser; do
    cat > "$tmp/bin-openlog/$cmd" <<SH
#!/usr/bin/env bash
printf '%s\n' "$cmd" >> "$tmp/open.called"
exit 1
SH
    chmod +x "$tmp/bin-openlog/$cmd"
done
: > "$tmp/open.called"
out=$(timeout 30 env PATH="$tmp/bin-openlog:$PATH" VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
    bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "no candidates: exit 0"
check 'grep -q "prune-tmp: total freed 0" <<<"$out"' "no candidates: the total is printed"
check '[ ! -s "$tmp/open.called" ]' "no candidates: lsof and fuser are not called"

# --- an empty snapshot deletes nothing
reset_fast
printf x > "$tmp/fast/tmp/unsnapshotted"
old "$tmp/fast/tmp/unsnapshotted"
mkdir -p "$tmp/shim-nofind"
real_find=$(command -v find)
cat > "$tmp/shim-nofind/find" <<SH
#!/usr/bin/env bash
case " \$* " in
    *" /proc "*) exit 0 ;;
esac
exec "$real_find" "\$@"
SH
chmod +x "$tmp/shim-nofind/find"
out=$(timeout 30 env PATH="$tmp/shim-nofind:$PATH" VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
    bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "empty snapshot: exit 0"
check '[ -e "$tmp/fast/tmp/unsnapshotted" ]' "empty snapshot: nothing is removed"
check 'grep -q "could not take the open-path snapshot" "$tmp/err"' "empty snapshot: the failure is reported"

reset_fast
printf x > "$tmp/fast/tmp/noawk"
old "$tmp/fast/tmp/noawk"
mkdir -p "$tmp/bin-noawk"
for cmd in bash dirname realpath mkdir find stat date du rm id lsof fuser; do
    p=$(command -v "$cmd" 2>/dev/null) || continue
    ln -sf "$p" "$tmp/bin-noawk/$cmd"
done
out=$(timeout 30 env PATH="$tmp/bin-noawk" VIPTV_FAST_DISK=$tmp/fast VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk \
    /bin/bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "unavailable snapshot: exit 0"
check '[ -e "$tmp/fast/tmp/noawk" ]' "unavailable snapshot: nothing is removed"
check 'grep -q "could not take the open-path snapshot" "$tmp/err"' "unavailable snapshot: the failure is reported"

# --- a missing fast disk setting does nothing
reset_fast
printf x > "$tmp/fast/tmp/missing-setting"
old "$tmp/fast/tmp/missing-setting"
out=$(env -u VIPTV_FAST_DISK VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk timeout 30 bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "missing setting: exit 0"
check '[ -e "$tmp/fast/tmp/missing-setting" ]' "missing setting: nothing is removed"

# --- / as the fast disk is refused before anything is scanned or removed
mkdir -p "$tmp/shim"
cat > "$tmp/shim/find" <<'SH'
#!/usr/bin/env bash
printf 'find %s\n' "$*" >> "$SHIM_LOG"
exit 1
SH
cat > "$tmp/shim/rm" <<'SH'
#!/usr/bin/env bash
printf 'rm %s\n' "$*" >> "$SHIM_LOG"
exit 1
SH
chmod +x "$tmp/shim/find" "$tmp/shim/rm"
: > "$tmp/shim.log"
out=$(timeout 30 env VIPTV_FAST_DISK=/ VIPTV_FAST_DISK_FILE=$tmp/no-fast-disk SHIM_LOG=$tmp/shim.log \
    PATH="$tmp/shim:$PATH" bash "$script" 2>"$tmp/err")
code=$?
check '[ "$code" = 0 ]' "root setting: exit 0"
check '[ ! -s "$tmp/shim.log" ]' "root setting: neither find nor rm is called"
check 'grep -q "refusing /" "$tmp/err"' "root setting: the refusal is reported"

for script_name in app-batch-gate.sh backend-batch-gate.sh merge-pr.sh; do
    check 'grep -q "lib/prune-tmp.sh" "$here/../$script_name"' "prune-tmp runs wherever prune-targets runs: $script_name"
done

[ "$failures" = 0 ] || exit 1
echo "prune-tmp: all checks passed"
