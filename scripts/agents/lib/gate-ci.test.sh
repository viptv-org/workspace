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
scenario cancelled "$old" 0 cancelled app_checks-push-completed-cancelled \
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

echo "following edge:"
git init -q "$tmp/seed"
git -C "$tmp/seed" symbolic-ref HEAD refs/heads/edge
commit() { git -C "$tmp/seed" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"; git -C "$tmp/seed" rev-parse HEAD; }
c1=$(commit c1)
c2=$(commit c2)
c3=$(commit c3)
c4=$(commit c4)
git init -q --bare "$tmp/remote.git"
git --git-dir="$tmp/remote.git" symbolic-ref HEAD refs/heads/edge
git -C "$tmp/seed" remote add origin "$tmp/remote.git"
git -C "$tmp/seed" push -q origin "$c1:refs/heads/edge"

cat > "$tmp/fgh" <<'SH'
#!/usr/bin/env bash
STUB=$FGH_STUB
printf '%s\n' "$*" >> "$STUB/calls"
case " $* " in
*force-cancel*)
    id=
    for a in "$@"; do
        case $a in */actions/runs/*/force-cancel) id=${a#*/actions/runs/}; id=${id%%/*} ;; esac
    done
    echo "${id:-?}" >> "$STUB/cancels"
    exit 0 ;;
esac
url=$2
case $url in
*head_sha=*)
    sha=${url#*head_sha=}; sha=${sha%%&*}
    n=$(cat "$STUB/count-$sha" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB/count-$sha"
    [ -x "$STUB/advance-$sha" ] && "$STUB/advance-$sha"
    f=$STUB/poll-$sha-$n; [ -f "$f" ] || f=$STUB/poll-$sha
    [ -f "$f" ] || { echo "fgh: no poll answer for $sha" >&2; exit 1; }
    jq -r "$4" "$f" ;;
*'?branch='*)
    jq -r "$4" "$STUB/branch-runs" ;;
*)
    echo "fgh: unsupported call: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/fgh"

# scenario_dir <name>: fresh stub directory and a clone at c1.
scenario_dir() {
    local dir=$tmp/follow-$1
    mkdir -p "$dir"
    echo '{"workflow_runs":[]}' > "$dir/branch-runs"
    git --git-dir="$tmp/remote.git" update-ref refs/heads/edge "$c1"
    rm -rf "$tmp/clone-$1"
    git clone -q "$tmp/remote.git" "$tmp/clone-$1"
    echo "$dir"
}

# advance <dir> <sha> <next>: the stub moves edge to <next> after a poll for <sha>.
advance() {
    {
        echo '#!/usr/bin/env bash'
        printf 'git -C %q push -q origin %s:refs/heads/edge\n' "$tmp/seed" "$3"
    } > "$1/advance-$2"
    chmod +x "$1/advance-$2"
}

# follow <dir> <slug> <branch> <sha> <clone> <workflow...>
follow() {
    local dir=$1; shift
    FGH_STUB=$dir GATE_GH=$tmp/fgh GATE_CI_WAIT=0 GATE_CI_POLL=0 GATE_CI_MOVES=${MOVES:-2} \
        bash -c 'here=$1; shift; . "$here/gate-ci.sh"; gate_ci_follow "$@"; printf "state=%s sha=%s url=%s\n" "$GATE_CI" "$GATE_CI_SHA" "$GATE_CI_URL"' \
        _ "$here" "$@"
}

s=$(scenario_dir moved-once)
clone=$tmp/clone-moved-once
printf '%s\n' "$(runs 'app_checks push completed cancelled')" > "$s/poll-$c1"
printf '%s\n' "$(runs 'app_checks push completed success')" > "$s/poll-$c2"
advance "$s" "$c1" "$c2"
out=$(follow "$s" owner/app edge "$c1" "$clone" "app checks" "iOS simulator")
case $out in *"state=success sha=$c2 "*) ;; *) fail "moved-once: $out" ;; esac
[ "$(git -C "$clone" rev-parse HEAD)" = "$c2" ] || fail "moved-once: worktree is at $(git -C "$clone" rev-parse HEAD), expected $c2"
case $out in *"${c1:0:7}"*"${c2:0:7}"*) ;; *) fail "moved-once log does not name both commits: $out" ;; esac
case $out in *"moved to ${c2:0:7}"*) ;; *) fail "moved-once did not log the move: $out" ;; esac
echo "  moved-once: $out"

s=$(scenario_dir moved-limit)
clone=$tmp/clone-moved-limit
printf '%s\n' "$(runs 'app_checks push completed cancelled')" > "$s/poll-$c1"
printf '%s\n' "$(runs 'app_checks push completed cancelled')" > "$s/poll-$c2"
printf '%s\n' "$(runs 'app_checks push completed cancelled')" > "$s/poll-$c3"
printf '%s\n' "$(runs 'app_checks push completed success')" > "$s/poll-$c4"
advance "$s" "$c1" "$c2"
advance "$s" "$c2" "$c3"
advance "$s" "$c3" "$c4"
jq -n --arg c3 "$c3" --arg c4 "$c4" '{workflow_runs:[
 {"id":33,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c3,"status":"queued","conclusion":null,"html_url":"https://ci/33"},
 {"id":44,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c4,"status":"queued","conclusion":null,"html_url":"https://ci/44"}
]}' > "$s/branch-runs"
out=$(follow "$s" owner/app edge "$c1" "$clone" "app checks" "iOS simulator")
case $out in *"state=cancelled sha=$c3 "*) ;; *) fail "moved-limit: $out" ;; esac
[ "$(git -C "$clone" rev-parse HEAD)" = "$c3" ] || fail "moved-limit: worktree is at $(git -C "$clone" rev-parse HEAD), expected $c3"
case $out in *"moved to ${c2:0:7}"*) ;; *) fail "moved-limit first move: $out" ;; esac
case $out in *"moved to ${c3:0:7}"*) ;; *) fail "moved-limit second move: $out" ;; esac
case $out in *"moved to ${c4:0:7}"*) fail "moved-limit made a third move: $out" ;; esac
[ ! -f "$s/count-$c4" ] || fail "moved-limit polled $c4 after the move limit"
grep -qx 33 "$s/cancels" || fail "moved-limit did not end replaced run 33: $(cat "$s/cancels" 2>/dev/null)"
grep -qx 44 "$s/cancels" && fail "moved-limit ended the newer edge run 44"
echo "  moved-limit: $out"

s=$(scenario_dir cancelled-no-newer)
clone=$tmp/clone-cancelled-no-newer
printf '%s\n' "$(runs 'app_checks push completed cancelled')" > "$s/poll-$c1"
out=$(follow "$s" owner/app edge "$c1" "$clone" "app checks" "iOS simulator")
case $out in *"state=cancelled sha=$c1 "*) ;; *) fail "cancelled-no-newer: $out" ;; esac
[ "$(git -C "$clone" rev-parse HEAD)" = "$c1" ] || fail "cancelled-no-newer: worktree moved to $(git -C "$clone" rev-parse HEAD)"
case $out in *"moved to "*) fail "cancelled-no-newer moved: $out" ;; esac
echo "  cancelled-no-newer: $out"

s=$(scenario_dir failure)
clone=$tmp/clone-failure
printf '%s\n' "$(runs 'app_checks push completed failure')" > "$s/poll-$c1"
printf '%s\n' "$(runs 'app_checks push completed success')" > "$s/poll-$c2"
git --git-dir="$tmp/remote.git" update-ref refs/heads/edge "$c2"
out=$(follow "$s" owner/app edge "$c1" "$clone" "app checks" "iOS simulator")
case $out in *"state=failure sha=$c1 "*) ;; *) fail "failure: $out" ;; esac
[ "$(git -C "$clone" rev-parse HEAD)" = "$c1" ] || fail "failure: worktree moved to $(git -C "$clone" rev-parse HEAD)"
echo "  failure: $out"

s=$(scenario_dir success)
clone=$tmp/clone-success
printf '%s\n' "$(runs 'app_checks push completed success')" > "$s/poll-$c1"
git --git-dir="$tmp/remote.git" update-ref refs/heads/edge "$c2"
out=$(follow "$s" owner/app edge "$c1" "$clone" "app checks" "iOS simulator")
case $out in *"state=success sha=$c1 "*) ;; *) fail "success: $out" ;; esac
[ "$(git -C "$clone" rev-parse HEAD)" = "$c1" ] || fail "success: worktree moved to $(git -C "$clone" rev-parse HEAD)"
echo "  success: $out"

s=$(scenario_dir backend-move)
clone=$tmp/clone-backend-move
printf '%s\n' "$(runs 'backend_checks push completed cancelled')" > "$s/poll-$c1"
printf '%s\n' "$(runs 'backend_checks push completed success')" > "$s/poll-$c2"
advance "$s" "$c1" "$c2"
out=$(follow "$s" owner/backend edge "$c1" "$clone" "backend checks")
case $out in *"state=success sha=$c2 "*) ;; *) fail "backend-move: $out" ;; esac
echo "  moved-once backend: $out"

echo "ending replaced runs:"
s=$tmp/end-replaced; mkdir -p "$s"
jq -n --arg c1 "$c1" --arg c2 "$c2" --arg c3 "$c3" '{workflow_runs:[
 {"id":11,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c1,"status":"queued","conclusion":null,"html_url":"https://ci/11"},
 {"id":12,"name":"iOS simulator","event":"push","head_branch":"edge","head_sha":$c1,"status":"in_progress","conclusion":null,"html_url":"https://ci/12"},
 {"id":13,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c2,"status":"queued","conclusion":null,"html_url":"https://ci/13"},
 {"id":14,"name":"app checks","event":"push","head_branch":"main","head_sha":$c1,"status":"queued","conclusion":null,"html_url":"https://ci/14"},
 {"id":15,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c1,"status":"completed","conclusion":"cancelled","html_url":"https://ci/15"},
 {"id":16,"name":"Android release","event":"push","head_branch":"edge","head_sha":$c1,"status":"queued","conclusion":null,"html_url":"https://ci/16"},
 {"id":17,"name":"app checks","event":"pull_request","head_branch":"edge","head_sha":$c1,"status":"queued","conclusion":null,"html_url":"https://ci/17"},
 {"id":18,"name":"app checks","event":"push","head_branch":"edge","head_sha":$c3,"status":"queued","conclusion":null,"html_url":"https://ci/18"},
 {"id":19,"name":"iOS simulator","event":"push","head_branch":"edge","head_sha":$c1,"status":"queued","conclusion":null,"html_url":"https://ci/19"}
]}' > "$s/branch-runs"
out=$(FGH_STUB=$s GATE_GH=$tmp/fgh bash -c '. "$1/gate-ci.sh"; gate_ci_end_replaced "$2" "$3" "$4" "$5" "app checks" "iOS simulator"' \
    _ "$here" owner/app edge "$c2" "$tmp/seed")
[ "$(sort -n "$s/cancels" | tr '\n' ' ')" = "11 12 19 " ] || fail "end-replaced cancelled: $(sort -n "$s/cancels" | tr '\n' ' ') (expected 11 12 19)"
case $out in *"ended replaced app checks run for ${c1:0:7}"*) ;; *) fail "end-replaced log: $out" ;; esac
echo "  ended 11 12 19, kept 13 14 15 16 17 18"

echo "a run that lacks a runner is told apart:"
(
    . "$here/fake-github.sh"
    . "$here/gate-ci.sh"
    export GATE_CI_WAIT=0
    gate_ci_scarce_names app
    n=0 bad=0
    # expect <app checks> <ios> <run state> <verdict> <verdict once the commit was seen> [<re-queued run>]
    # Rows run eight at a time, each against its own fake GitHub.
    expect() {
        n=$((n + 1))
        row "$n" "$@" > "$tmp/row-$n" 2>&1 &
        [ $((n % 8)) != 0 ] || wait
    }
    row() {
        local state first seen reruns
        fake_github "$tmp/github-$1"; shift
        fake_checks "$old" 40 "$1" "$2"
        state=$(gate_ci_run_state owner/app "iOS simulator" "$old"); state=${state%% *}
        GATE_DRY_RUN=1 gate_ci owner/app "app checks" "$old" "$tmp/clone"; first=$GATE_CI
        [ ! -e "$FAKE_GITHUB/reruns" ] || echo "FAIL: $1 + $2: a dry run re-queued a run"
        GATE_CI_SEEN=$old gate_ci owner/app "app checks" "$old" "$tmp/clone" > /dev/null; seen=$GATE_CI
        reruns=$(cat "$FAKE_GITHUB/reruns" 2>/dev/null | tr '\n' ' ')
        echo "  $1 + $2: run $state, verdict $first, once seen $seen${reruns:+, re-queued $reruns}"
        [ "$state $first $seen ${reruns% }" = "$3 $4 $5 ${6:-}" ] || echo "FAIL: $1 + $2: expected $3 $4 $5 ${6:-}"
    }
    expect ios-left  queued       waiting   waiting   pending
    expect ios-left  behind       waiting   waiting   pending
    expect ios-left  lost         lost      waiting   pending 41
    expect ios-left  requeued     waiting   waiting   pending
    expect ios-left  running      running   pending   pending
    expect ios-left  red          failed    pending   pending
    expect ios-left  red-requeued rerunning pending   pending
    expect ios-left  evicted      lost      waiting   pending 41
    expect ios-left  withdrawn    unstarted waiting   pending 41
    expect ios-left  withdrawn-again unstarted pending pending
    expect ios-left  stopped      cancelled pending   pending
    expect ios-left  overran      failed    pending   pending
    expect ios-left  setup        setup     waiting   pending 41
    expect ios-left  setup-twice  setup     waiting   pending 41
    expect ios-left  setup-again  setup     pending   pending
    expect ios-left  lost-again   lost      waiting   pending 41
    expect ios-left  timeout      failed    pending   pending
    expect ios-left  green        success   pending   pending
    expect ios-left  none         none      pending   pending
    expect job-left  queued       waiting   pending   pending
    expect job-left  lost         lost      pending   pending
    expect job-red   queued       waiting   failure   failure
    expect job-red   lost         lost      failure   failure
    expect no-ios    lost         lost      waiting   starved 41
    expect no-ios    queued       waiting   waiting   starved
    expect no-ios    behind       waiting   waiting   starved
    expect no-ios    evicted      lost      waiting   starved 41
    expect no-ios    withdrawn    unstarted waiting   starved 41
    expect no-ios    withdrawn-again unstarted starved starved
    expect no-ios    running      running   starved   starved
    expect no-ios    stopped      cancelled starved   starved
    expect no-ios    green        success   success   success
    expect no-ios    none         none      starved   starved
    expect no-ios    red          failed    failure   failure
    expect no-ios    red-requeued rerunning failure   failure
    expect no-ios    overran      failed    failure   failure
    expect no-ios    setup        setup     waiting   starved 41
    expect no-ios    setup-twice  setup     waiting   starved 41
    expect no-ios    setup-again  setup     starved   starved
    expect no-ios    lost-again   lost      waiting   starved 41
    expect no-ios    timeout      failed    failure   failure
    expect no-ios-red queued      waiting   failure   failure
    expect no-ios-red running     running   failure   failure
    expect no-ios-red lost        lost      failure   failure
    expect no-ios-red evicted     lost      failure   failure
    expect no-ios-red green       success   failure   failure
    expect red       queued       waiting   failure   failure
    expect red       green        success   failure   failure
    expect cancelled queued       waiting   cancelled cancelled
    expect green     green        success   success   success

    wait
    rows=$(for r in $(seq "$n"); do cat "$tmp/row-$r"; done)
    echo "$rows"
    [ "$(grep -c 'once seen' <<< "$rows")" = "$n" ] || { echo "FAIL: some rows printed nothing" >&2; bad=1; }
    ! grep -q '^FAIL' <<< "$rows" || bad=1

    # side_by_side <old's app checks> <old's ios> <new's app checks> <new's ios> <old's verdict> <new's verdict>
    side_by_side() {
        local got
        n=$((n + 1))
        fake_github "$tmp/github-$n"
        fake_checks "$old" 40 "$1" "$2"
        fake_checks "$new" 50 "$3" "$4"
        gate_ci owner/app "app checks" "$old" "$tmp/clone"; got="$GATE_CI ${GATE_CI_URL##*/}"
        gate_ci owner/app "app checks" "$new" "$tmp/clone"; got="$got, $GATE_CI ${GATE_CI_URL##*/}"
        echo "  $1 + $2 next to a newer $3 + $4: $got"
        [ "$got" = "$5 40, $6 50" ] || { echo "FAIL: $1 + $2 next to $3 + $4: expected $5 40, $6 50" >&2; bad=1; }
    }
    side_by_side ios-left queued  ios-left behind  waiting waiting
    side_by_side ios-left running ios-left behind  pending waiting
    side_by_side ios-left lost    job-left behind  waiting pending
    side_by_side ios-left evicted ios-left queued  waiting waiting
    side_by_side no-ios   running no-ios   behind  starved waiting
    side_by_side no-ios   green   job-left behind  success pending
    side_by_side ios-left running red      behind  pending failure
    side_by_side red      queued  ios-left lost    failure waiting
    side_by_side green    green   job-left behind  success pending
    side_by_side cancelled evicted ios-left queued cancelled waiting

    fake_github "$tmp/github-unreadable"
    fake_checks "$old" 40 ios-left lost
    rm "$FAKE_GITHUB/notes-4101"
    gate_ci owner/app "app checks" "$old" "$tmp/clone" 2>/dev/null
    [ "$GATE_CI" = pending ] || { echo "FAIL: unreadable annotations gave $GATE_CI, expected pending" >&2; bad=1; }
    for missing in jobs-40 jobs-41 notes-4101; do
        fake_checks "$old" 40 no-ios stopped
        rm "$FAKE_GITHUB/$missing"
        gate_ci owner/app "app checks" "$old" "$tmp/clone" 2>/dev/null
        [ "$GATE_CI" = pending ] || { echo "FAIL: a failed run without a readable $missing gave $GATE_CI, expected pending" >&2; bad=1; }
    done
    fake_checks "$old" 40 ios-left queued
    GATE_CI_SEEN=all gate_ci owner/app "app checks" "$old" "$tmp/clone"
    [ "$GATE_CI" = pending ] || { echo "FAIL: with GATE_CI_SEEN=all the verdict is $GATE_CI, expected pending" >&2; bad=1; }

    # waits <ios while it waits> <ios in the end> <verdict>: app checks lack only the iOS result.
    waits() {
        fake_github "$tmp/github-waits"
        fake_checks "$old" 40 no-ios "$1"
        printf '#!/usr/bin/env bash\n. %q\nfake_checks %q 40 no-ios %q\n' "$here/fake-github.sh" "$old" "$2" > "$FAKE_GITHUB/at-5"
        chmod +x "$FAKE_GITHUB/at-5"
        GATE_CI_WAIT=30 GATE_CI_POLL=0 GATE_CI_SEEN=$old gate_ci owner/app "app checks" "$old" "$tmp/clone" > /dev/null
        echo "  iOS $1, then $2: $GATE_CI after $(cat "$FAKE_GITHUB/lookups") lookups"
        [ "$GATE_CI" = "$3" ] || { echo "FAIL: iOS $1, then $2: $GATE_CI, expected $3" >&2; bad=1; }
    }
    waits queued green success
    waits running green success
    waits lost green success
    waits running red failure
    waits queued stopped starved

    unset GATE_CI_SCARCE
    fake_checks "$old" 40 ios-left queued
    gate_ci owner/app "app checks" "$old" "$tmp/clone"
    [ "$GATE_CI" = pending ] || { echo "FAIL: without GATE_CI_SCARCE the verdict is $GATE_CI, expected pending" >&2; bad=1; }
    exit $bad
) || fail "runner states"

echo "a newer commit takes over from one that waits for a runner:"
(
    . "$here/fake-github.sh"
    . "$here/gate-ci.sh"
    export GATE_CI_POLL=0
    gate_ci_scarce_names app
    export GATE_CI_SCARCE GATE_CI_SCARCE_JOB GATE_CI_SCARCE_RUN_JOB GATE_CI_SCARCE_STEP
    bad=0
    # held <what> <c1> <c2> <c3> <verdict> <commit> <ended runs> <re-queued runs>
    # c1, whose dev builds are out, is held and edge is at c3. A commit is written as
    # <app checks>+<ios>; its runs are 10 and 11, 20 and 21, 30 and 31.
    held() {
        local what=$1 want="$5 $6 ended=$7 requeued=$8" got n=0 commit
        fake_github "$tmp/github-held"
        for commit in "$2" "$3" "$4"; do
            n=$((n + 1))
            fake_checks "$(eval echo "\$c$n")" "${n}0" "${commit%+*}" "${commit#*+}"
        done
        [ -z "${AT:-}" ] || { printf '#!/usr/bin/env bash\n. %q\n%s\n' "$here/fake-github.sh" "${AT#*:}" > "$FAKE_GITHUB/at-${AT%%:*}"; chmod +x "$FAKE_GITHUB/at-${AT%%:*}"; }
        git --git-dir="$tmp/remote.git" update-ref refs/heads/edge "${EDGE:-$c3}"
        git -C "$tmp/clone-held" checkout -q --detach "$c1"
        got=$(GATE_CI_WAIT=${WAIT:-0} GATE_CI_SEEN=${SEEN-$c1} timeout 30 bash -c '. "$1/gate-ci.sh"; gate_ci_follow owner/app edge "$2" "$3" "app checks" "iOS simulator" >&2; echo "$GATE_CI $GATE_CI_SHA"' \
            _ "$here" "$c1" "$tmp/clone-held" 2> "$tmp/held.log")
        [ "$(git -C "$tmp/clone-held" rev-parse HEAD)" = "${got#* }" ] || { echo "FAIL: $what: the worktree is not at the gated commit" >&2; bad=1; }
        for n in 1 2 3; do got=${got/$(eval echo "\$c$n")/c$n}; done
        got="$got ended=$(sort -un "$FAKE_GITHUB/ended" 2>/dev/null | paste -sd,) requeued=$(paste -sd, "$FAKE_GITHUB/reruns" 2>/dev/null)"
        echo "  $what: $got"
        [ "$got" = "$want" ] || { echo "FAIL: $what: expected $want" >&2; sed 's/^/    /' "$tmp/held.log" >&2; bad=1; }
    }
    git --git-dir="$tmp/remote.git" update-ref refs/heads/edge "$c3"
    git clone -q "$tmp/remote.git" "$tmp/clone-held"
    gone=cancelled+withdrawn

    held "its other checks are green"        no-ios+queued  $gone no-ios+queued   waiting c3 11 ""
    held "only the iOS wait is unfinished"   ios-left+queued $gone ios-left+behind waiting c3 10,11 ""
    held "its iOS run lost its place"        no-ios+queued  no-ios+lost no-ios+lost waiting c3 11 31
    held "its iOS run already has a runner"  no-ios+queued  $gone no-ios+running  waiting c3 11 ""
    held "everything is green"               no-ios+queued  $gone green+green     success c3 11 ""
    held "it is still running"               no-ios+queued  $gone job-left+behind starved c1 "" ""
    for red in job-red+queued no-ios-red+queued red+green no-ios+red cancelled+withdrawn; do
        held "it is $red"                    no-ios+queued  $gone "$red"          starved c1 "" ""
    done
    for ios in stopped none; do
        held "its iOS run is $ios"           no-ios+queued  $gone "no-ios+$ios"   starved c1 "" ""
    done
    held "its iOS run was withdrawn"         no-ios+queued  $gone no-ios+withdrawn waiting c3 11 31
    held "its iOS run failed at setup"       no-ios+queued  $gone no-ios+setup     waiting c3 11 31
    held "its iOS run failed at setup twice" no-ios+queued  $gone no-ios+setup-again starved c1 "" ""
    held "its iOS run is lost a third time"  no-ios+queued  $gone no-ios+lost-again waiting c3 11 31
    held "the newest still runs, the one before is ready" no-ios+queued no-ios+queued job-left+behind waiting c2 11 ""
    held "a runner beats a newer commit without one" no-ios+queued no-ios+running no-ios+behind waiting c2 11 ""
    held "a passed iOS run beats one that runs" no-ios+queued green+green no-ios+running success c2 11 ""
    held "the held commit's iOS run has a runner" no-ios+running $gone green+green starved c1 "" ""
    held "the held commit's iOS run passed"  no-ios+green   $gone green+green     success c1 "" ""
    AT="3:fake_checks $c1 10 no-ios running" \
        held "a Mac picks up the held commit while the newer one is weighed" no-ios+queued $gone no-ios+queued starved c1 "" ""
    AT="6:fake_checks $c1 10 no-ios green" WAIT=30 \
        held "a red newer commit does not end the wait" no-ios+queued $gone job-red+queued success c1 "" ""
    side=$(git -C "$tmp/seed" -c user.name=t -c user.email=t@t commit-tree -m side "$c1^{tree}")
    git -C "$tmp/seed" push -q "$tmp/remote.git" "$side:refs/heads/side"
    c2=$side EDGE=$side held "edge no longer contains the held commit" no-ios+queued green+green green+green starved c1 "" ""
    SEEN= held "its own dev builds are not out yet" no-ios+queued $gone green+green waiting c1 "" ""
    SEEN=all held "early dev builds are off" no-ios+queued $gone green+green starved c1 "" ""

    echo "a run that has a runner is not ended:"
    # ends <what> <c1> <c2> <ended runs>: the runs of c1 and c2 end for c3.
    ends() {
        local got
        fake_github "$tmp/github-ends"
        fake_checks "$c1" 10 "${2%+*}" "${2#*+}"
        fake_checks "$c2" 20 "${3%+*}" "${3#*+}"
        fake_checks "$c3" 30 job-left behind
        [ -z "${LOSE:-}" ] || rm "$FAKE_GITHUB/$LOSE"
        bash -c '. "$1/gate-ci.sh"; gate_ci_end_replaced owner/app edge "$2" "$3" "app checks" "iOS simulator"' _ "$here" "$c3" "$tmp/seed" > /dev/null 2>&1
        got=$(sort -n "$FAKE_GITHUB/ended" 2>/dev/null | paste -sd,)
        echo "  $1: ended ${got:-nothing}"
        [ "$got" = "$4" ] || { echo "FAIL: $1: expected $4" >&2; bad=1; }
    }
    ends "nobody has a runner"               ios-left+queued  job-left+behind 10,11,20,21
    ends "the oldest iOS run has a runner"   ios-left+running job-left+behind 20,21
    ends "another one is queued after a failure" no-ios+red-requeued job-left+behind 11,20,21
    LOSE=jobs-11 ends "GitHub does not list its jobs" ios-left+queued job-left+behind 20,21

    echo "merges faster than the checks still give the gate a newer green commit:"
    for n in $(seq 0 12); do
        git -C "$tmp/seed" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "m$n"
    done
    read -ra merge <<< "$(git -C "$tmp/seed" rev-list --reverse -n 13 HEAD | paste -sd' ')"
    # What <commit>'s checks say at <merge>, when nobody ended them: three merges until they are green.
    checks_pass() { if [ $(($2 - $1)) -lt 3 ]; then echo job-left queued; else echo no-ios queued; fi; }
    first_two_red() { case $1:$2 in 1:1|2:2) checks_pass "$@" ;; [12]:*) echo job-red queued ;; *) checks_pass "$@" ;; esac; }
    second_on_mac() { case $1:$2 in 2:[34]) echo job-left running ;; 2:5) echo no-ios running ;; 2:2) checks_pass "$@" ;; 2:*) echo green green ;; *) checks_pass "$@" ;; esac; }
    # steady <what the checks say>: twelve merges, one between two looks of a gate that
    # holds the commit before them, whose iOS run never gets a runner.
    steady() (
        export GATE_LOCK_ROOT=$tmp/steady-$1
        GATE_LOCK=$GATE_LOCK_ROOT/viptv-gate-app.lock most=0 moves=0 held=0 is=()
        git clone -q --bare "$tmp/seed" "$GATE_LOCK_ROOT/remote.git"
        git clone -q "$GATE_LOCK_ROOT/remote.git" "$GATE_LOCK_ROOT/clone"
        . "$here/gate-run.sh"
        . "$here/gate-ci.sh"
        fake_github "$GATE_LOCK_ROOT/github"
        # becomes <commit> <app checks> <ios>
        becomes() { [ "${is[$1]:-}" = "$2 $3" ] || { is[$1]="$2 $3"; fake_checks "${merge[$1]}" "$((100 + $1))0" "$2" "$3"; }; }
        apply_ended() {
            local id
            for id in $(cat "$FAKE_GITHUB/ended" 2>/dev/null); do becomes $((id / 10 - 100)) cancelled withdrawn; done
        }
        gate_note "${merge[0]}"
        for n in $(seq 0 12); do
            git --git-dir="$GATE_LOCK_ROOT/remote.git" update-ref refs/heads/edge "${merge[n]}"
            git -C "$GATE_LOCK_ROOT/clone" fetch -q origin
            becomes 0 no-ios queued
            for i in $(seq 1 "$n"); do
                [ "${is[i]:-}" = "cancelled withdrawn" ] || becomes "$i" $($1 "$i" "$n")
            done
            gate_ci_end_older owner/app edge "${merge[n]}" "$GATE_LOCK_ROOT/clone" "app checks" "iOS simulator"
            apply_ended
            busy=$(cat "$FAKE_GITHUB"/runs-* | jq -s '[.[].workflow_runs[] | select(.status != "completed") | .head_sha] | unique | length')
            [ "$busy" -le "$most" ] || most=$busy
            gate_ci_next owner/app edge "${merge[held]}" "$GATE_LOCK_ROOT/clone" "app checks" || continue
            while [ "${merge[held]}" != "$GATE_CI_NEXT" ]; do held=$((held + 1)); done
            moves=$((moves + 1))
            gate_note "$GATE_CI_NEXT"
            gate_ci_end_replaced owner/app edge "$GATE_CI_NEXT" "$GATE_LOCK_ROOT/clone" "app checks" "iOS simulator"
            apply_ended
        done
        echo "  $1: the gate moved $moves times, up to merge $held; at most $most commits kept runs"
        [ "$moves" -ge 2 ] && [ "$held" -ge 6 ] || echo "FAIL: $1: the gate stayed behind"
        [ "$most" -le 3 ] || echo "FAIL: $1: $most commits kept runs"
    )
    for says in checks_pass first_two_red second_on_mac; do steady $says > "$tmp/$says.log" 2>&1 & done
    wait
    for says in checks_pass first_two_red second_on_mac; do
        grep -E "^(  $says: |FAIL)" "$tmp/$says.log" || echo "FAIL: $says printed nothing"
        ! grep -q '^FAIL' "$tmp/$says.log" && grep -q "^  $says: " "$tmp/$says.log" || { bad=1; cat "$tmp/$says.log"; }
    done
    exit $bad
) || fail "taking over"

echo "which job failures say nothing about the commit:"
(
    . "$here/gate-ci.sh"
    . "$here/fake-github.sh"
    bad=0
    # quiet <fixture> <quiet|red> [<without the scarce job's name>]
    quiet() {
        local fixture=$1 want=$2 how=${3:-} got=red
        [ "$how" = without ] && { unset GATE_CI_SCARCE_RUN_JOB GATE_CI_SCARCE_STEP; } || gate_ci_scarce_names app
        gate_ci_no_verdict "$(jq -c --arg k "$fixture" '.[$k]' "$ci_jobs")" && got=quiet
        echo "  $fixture${how:+ $how}: $got"
        [ "$got" = "$want" ] || { echo "FAIL: $fixture${how:+ $how}: $got, expected $want" >&2; bad=1; }
    }
    quiet sim-setup quiet
    quiet sim-tests red
    quiet sim-timeout red
    quiet sim-none quiet
    quiet android-host red
    quiet wait-ios red
    quiet app-checks red
    quiet sim-setup red without
    quiet sim-none quiet without
    exit $bad
) || fail "job verdicts"

echo "every gate asks CI first:"
for gate in "$here"/../*-batch-gate.sh; do
    grep -q 'lib/gate-ci.sh' "$gate" || fail "$(basename "$gate") does not source lib/gate-ci.sh"
    grep -q 'gate_ci_follow ' "$gate" || fail "$(basename "$gate") does not call gate_ci_follow"
done

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "PASS"
