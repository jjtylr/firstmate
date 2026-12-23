#!/usr/bin/env bash
# tests/fm-version.test.sh - one command gives one home one exact version, and
# nothing else moves it (bin/fm-version.sh; spec jjtylr/ripplez#767, D2).
#
# Scratch clones laid out as on X: a stand-in GitHub (a bare repository), main's
# home cloned from it on its default branch, and the second mates rz, dpz and ui
# as detached linked worktrees of main's home, each in main's registry; or, as
# the homes on X really are, as standalone clones of main's home on branch main
# (fresh_fleet clones). Commits
# GOOD, SLOW (its mate's first turn lasts a while) and BROKEN (its mate never
# comes up) sit on the stand-in GitHub. The command runs from this checkout,
# which is outside every scratch home. Mates are stand-ins: the clone's `look`,
# restart and start are replaced (FM_TEST_SEAM) by scripts that read and write
# a small session file in the home and decide from the checked-out tree whether
# the mate comes up. Nothing here touches a live home, a live mate, launchd, or
# a process this test did not start. Covered:
#   - give rz moves only rz; status; the record and its history
#   - every other path leaves a recorded home where it is: the update, the
#     startup sweep's sync, a relaunch's sync, the project refresh after a merged
#     pull request and a firstmate build's cleanup (main's home behind
#     origin/main stays there), a local-only landing (refused, nothing moved)
#   - dpz and main refused before their time; --anyway records its reason
#   - each reason check can fail or not tell, alone; a mate that crashes and
#     comes back every few minutes never passes; a passing hour
#   - a new version whose mate never comes up ends with the old one running; a
#     12-minute first turn is not put back; no mate on either version
#   - give killed at each step and run again; two commands at once
#   - a watch coming due during a give and a back is armed again
#   - back with the mate killed, with a broken new version, and with a queued
#     note and a worker's record written by the new version
#   - two passes to a stand-in bliss, the first from an old copy
#   - a changed tracked file refuses; main's home moved and put back
#   - mates cloned from main's home, on branch main: give, back and a put-back
#     while main's home is still on the old version; a refused move is cleared,
#     and a refused put-back writes the mate down and exits 4
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }

has() { assert_contains "$1" "$2" "${3:-expected in the output}"; }
there() { assert_present "$1" "${2:-$1 should exist}"; }

unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE TMUX TMUX_PANE

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
W=$(fm_test_tmproot fm-version) || fail "no scratch root"
W=$(cd "$W" && pwd -P)
trap 'fm_test_cleanup' EXIT

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export FM_TEST_SEAM=1 FM_VERSION_POLL=0.05 FM_VERSION_CONFIRM_SECONDS=3 FM_VERSION_MAIN_ANSWER_SECONDS=2

# --- stand-in mates --------------------------------------------------------
# state/fake/session holds the running session's id; state/fake/looks counts
# looks since it started. A tree with BROKEN never comes up; one with SLOW reads
# starting for its first three looks (its first turn), then working.
mkdir -p "$W/stub"
cat >"$W/stub/look" <<'SH'
#!/bin/bash
home=$1; f="$home/state/fake"
commit=$(git -C "$home" rev-parse HEAD)
mate=main; [ -f "$home/.fm-secondmate-home" ] && mate=$(head -n 1 "$home/.fm-secondmate-home")
if [ ! -s "$f/session" ]; then state=down; session=none
else
  session=$(cat "$f/session"); n=$(( $(cat "$f/looks" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$f/looks"
  if [ -e "$home/SLOW" ] && [ "$n" -le 3 ]; then state=starting; else state=working; fi
fi
printf 'mate=%s\nstate=%s\nreason=stand-in\nsince=0\nready=-\nsession=%s\ncommit=%s\naway=0\nowner_changed=0\n' "$mate" "$state" "$session" "$commit"
SH
cat >"$W/stub/up" <<'SH'
#!/bin/bash
# restart or start <mate>: a new session, unless the checked-out tree is BROKEN.
mate=$1; home=$(sed -n "/^- $mate - /s/.*home: \([^;]*\);.*/\1/p" "$FM_HOME/data/secondmates.md")
f="$home/state/fake"; mkdir -p "$f"
printf '%s %s\n' "$(basename "$0")" "$mate" >>"$FM_HOME/state/stub-calls"
n=$(( $(cat "$f/count" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$f/count"
if [ -e "$home/BROKEN" ]; then : >"$f/session"; else echo "s$n" >"$f/session"; fi
echo 0 >"$f/looks"
SH
chmod +x "$W/stub/look" "$W/stub/up"
ln -s up "$W/stub/restart"; ln -s up "$W/stub/start"
export FM_VERSION_LOOK="$W/stub/look" FM_VERSION_RESTART="$W/stub/restart" FM_VERSION_START="$W/stub/start"

# --- the scratch fleet -----------------------------------------------------
# fresh_fleet: a stand-in GitHub at BASE, main's home cloned from it, three mates.
# The old copy (a36a387b, before this build) and the new one (this checkout's
# working tree) are kept as plain snapshots of bin/, .gitignore and AGENTS.md;
# each fleet is built from them in a few seconds.
OLD_COMMIT=a36a387b
mkdir -p "$W/snap-old" "$W/snap-new"
git -C "$REPO" archive "$OLD_COMMIT" bin .gitignore AGENTS.md | tar -C "$W/snap-old" -xf - || fail "old snapshot"
( cd "$REPO" && tar -cf - bin .gitignore AGENTS.md ) | tar -C "$W/snap-new" -xf - || fail "new snapshot"
rm -rf "$W/snap-new/bin/__pycache__"
# Two test actions for watches: one whose bytes differ between the versions,
# and one the new version no longer has.
# shellcheck disable=SC2016 # $1 belongs to the written script
printf '#!/bin/sh\necho old >>"$1"\n' >"$W/snap-old/bin/fm-test-action.sh"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho new >>"$1"\n' >"$W/snap-new/bin/fm-test-action.sh"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho gone >>"$1"\n' >"$W/snap-old/bin/fm-test-gone.sh"
chmod +x "$W/snap-old/bin/fm-test-action.sh" "$W/snap-new/bin/fm-test-action.sh" "$W/snap-old/bin/fm-test-gone.sh"
F=$W/f
commit_tree() {  # <work> <snapshot-dir> <message> [marker...]
  local work=$1 snap=$2 msg=$3 m
  shift 3
  find "$work" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
  ( cd "$snap" && tar -cf - . ) | tar -C "$work" -xf -
  for m in "$@"; do echo "$m" >"$work/$m"; done
  git -C "$work" add -A && git -C "$work" commit -qm "$msg"
  git -C "$work" rev-parse HEAD
}
fresh_fleet() {  # [clones [fixture-mate]]
  local layout=${1:-worktrees}
  local -a mates=(rz dpz ui)
  [ -z "${2:-}" ] || mates=("$2")
  rm -rf "$F"; mkdir -p "$F"
  git init --quiet --bare -b main "$F/github.git"
  git init --quiet -b main "$F/work"
  BASE=$(commit_tree "$F/work" "$W/snap-old" base)
  GOOD=$(commit_tree "$F/work" "$W/snap-new" good GOOD)
  SLOW=$(commit_tree "$F/work" "$W/snap-new" slow GOOD SLOW)
  BROKEN=$(commit_tree "$F/work" "$W/snap-new" broken GOOD BROKEN)
  git -C "$F/work" push --quiet "$F/github.git" "$BROKEN:refs/heads/main" "$BASE:refs/heads/live"
  git clone --quiet "$F/github.git" "$F/main" || fail "main clone"
  git -C "$F/main" reset --quiet --keep "$BASE"
  MAIN=$F/main
  mkdir -p "$MAIN/state" "$MAIN/data" "$MAIN/config"
  : >"$MAIN/data/secondmates.md"
  for m in "${mates[@]}"; do
    if [ "$layout" = clones ]; then
      git clone --quiet -b main "$MAIN" "$F/$m" || fail "clone $m"
    else
      git -C "$MAIN" worktree add --quiet --detach "$F/$m" "$BASE" || fail "worktree $m"
    fi
    mkdir -p "$F/$m/state/fake" "$F/$m/data"
    printf '%s\n' "$m" >"$F/$m/.fm-secondmate-home"
    printf 'parent_home=%s\n' "$MAIN" >"$F/$m/.fm-secondmate-parent"
    echo s0 >"$F/$m/state/fake/session"
    printf -- '- %s - the %s mate. (home: %s; scope: %s work; projects: none; added 2026-12-13)\n' "$m" "$m" "$F/$m" "$m" >>"$MAIN/data/secondmates.md"
  done
  : >"$MAIN/state/stub-calls"
}

v() { "$REPO/bin/fm-version.sh" --home "$MAIN" --root "$MAIN" "$@"; }
head_of() { git -C "$1" rev-parse HEAD; }
rec() { python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$MAIN/state/versions.json" "$1"; }

# --- give rz moves only rz ---------------------------------------------------
t_give_rz_moves_only_rz() {
  fresh_fleet
  out=$(v give rz "$GOOD" 2>&1); rc=$?
  assert_equals 0 "$rc" "give rz exits 0: $out"
  has "$out" "given: rz is working on ${GOOD:0:12}"
  assert_equals "$GOOD" "$(head_of "$F/rz")" "rz moved"
  for m in dpz ui; do assert_equals "$BASE" "$(head_of "$F/$m")" "$m not moved"; done
  assert_equals "$BASE" "$(head_of "$MAIN")" "main not moved"
  assert_equals "$GOOD" "$(rec 'r["homes"]["rz"]["version"]')" "record: rz version"
  assert_equals "$BASE" "$(rec 'r["homes"]["rz"]["before"]')" "record: rz before"
  assert_equals None "$(rec 'r["move"]')" "record: no move under way"
  out=$(v status 2>&1)
  has "$out" "rz (local): version ${GOOD:0:12}, before ${BASE:0:12}"
  has "$out" "move under way: none"
  pass "give rz moves only rz, and status says so"

}

# --- a short commit id, an unknown mate, a changed tracked file -------------
t_a_short_commit_id_an_unknown_mate_a_chan() {
  out=$(v give rz "${GOOD:0:12}" 2>&1); expect_code 1 $? "short id refused"
  has "$out" "full id"
  out=$(v give nobody "$GOOD" 2>&1); expect_code 1 $? "unknown mate refused"
  echo changed >>"$F/ui/AGENTS.md"
  out=$(v give ui "$GOOD" --anyway "test" 2>&1); expect_code 1 $? "changed tracked file refused"
  has "$out" "changed tracked file"
  assert_equals "$BASE" "$(head_of "$F/ui")" "ui not moved"
  git -C "$F/ui" checkout --quiet -- AGENTS.md
  pass "a short id, an unknown mate and a changed tracked file refuse with nothing moved"

}

# --- dpz and main refused before their time; --anyway records -------------
t_dpz_and_main_refused_before_their_time_a() {
  out=$(v give dpz "$GOOD" 2>&1); expect_code 1 $? "dpz refused before rz's check"
  has "$out" "check rz"
  assert_equals "$BASE" "$(head_of "$F/dpz")" "dpz not moved"
  out=$(v give main "$GOOD" 2>&1); expect_code 1 $? "main refused before the mates"
  has "$out" "main needs every local second mate"
  assert_equals "$BASE" "$(head_of "$MAIN")" "main not moved"
  out=$(v give dpz "$GOOD" --anyway "urgent fix for dpz" 2>&1); expect_code 0 $? "dpz given anyway: $out"
  assert_equals "urgent fix for dpz" "$(rec 'r["homes"]["dpz"]["anyway"][0]["reason"]')" "anyway reason recorded"
  out=$(v back dpz 2>&1); expect_code 0 $? "dpz back: $out"
  assert_equals "$BASE" "$(head_of "$F/dpz")" "dpz back on base"
  out=$(v give dpz "$GOOD" 2>&1); expect_code 0 $? "a version dpz ran before is always allowed: $out"
  pass "dpz and main refused before their time; --anyway records; a version run before is allowed"

}

# --- a version whose mate never comes up ends with the old one running -------
t_a_version_whose_mate_never_comes_up_ends() {
  fresh_fleet
  out=$(v give rz "$BROKEN" 2>&1); rc=$?
  assert_equals 3 "$rc" "broken version put back: $out"
  has "$out" "put back: rz is running ${BASE:0:12} again"
  assert_equals "$BASE" "$(head_of "$F/rz")" "rz back on base"
  there "$F/rz/state/fake/session"
  [ -s "$F/rz/state/fake/session" ] || fail "rz has a running session after the put-back"
  assert_equals "$BASE" "$(rec 'r["homes"]["rz"]["version"]')" "record keeps base"
  pass "a new version whose mate never comes up ends with the old one running"

}

# --- a 12-minute first turn is not put back ----------------------------------
t_a_12_minute_first_turn_is_not_put_back() {
  fresh_fleet
  out=$(v give rz "$SLOW" 2>&1); rc=$?
  assert_equals 0 "$rc" "slow first turn given: $out"
  assert_equals "$SLOW" "$(head_of "$F/rz")" "rz stays on slow"
  pass "a long first turn (starting) is waited for, not put back"

}

# --- no mate on either version -----------------------------------------------
t_no_mate_on_either_version() {
  fresh_fleet
  v give rz "$BROKEN" --anyway "x" >/dev/null 2>&1 <<<'' || true
  # rz is back on BASE; now make BASE's start fail too by making every start fail.
  cat >"$W/stub/never" <<'SH'
#!/bin/bash
mate=$1; home=$(sed -n "s/^- $mate - .*(home: \([^;]*\);.*/\1/p" "$FM_HOME/data/secondmates.md"); : >"$home/state/fake/session"
SH
  chmod +x "$W/stub/never"
  out=$(FM_VERSION_RESTART="$W/stub/never" FM_VERSION_START="$W/stub/never" v give rz "$GOOD" 2>&1); rc=$?
  assert_equals 4 "$rc" "no mate on either version: $out"
  has "$out" "no mate: No rz is running"
  assert_contains "$(cat "$F/rz/state/bridge-status.json")" '"state": "down"'
  assert_equals no-mate "$(rec 'r["move"]["step"]')" "the move stays recorded"
  pass "no mate on either version is said on the status file and to main"

}

# --- give killed at each step and run again ----------------------------------
t_give_killed_at_each_step_and_run_again() {
  for step in checked snapshotted moved restarted; do
    fresh_fleet
    out=$(FM_VERSION_KILL_AT=$step v give rz "$GOOD" 2>&1); rc=$?
    assert_equals 137 "$rc" "killed after $step"
    assert_equals "$step" "$(rec 'r["move"]["step"]')" "step $step recorded"
    out=$(v give rz "$GOOD" 2>&1); rc=$?
    assert_equals 0 "$rc" "run again after $step finishes: $out"
    assert_equals "$GOOD" "$(head_of "$F/rz")" "rz on good after $step"
    assert_equals None "$(rec 'r["move"]')" "move cleared after $step"
    calls=$(grep -c "rz" "$MAIN/state/stub-calls" 2>/dev/null || echo 0)
    [ "$calls" -le 1 ] || fail "after $step the mate was restarted $calls times"
  done
  for step in put-back put-back-moved put-back-restarted; do
    fresh_fleet
    out=$(FM_VERSION_KILL_AT=$step v give rz "$BROKEN" 2>&1); rc=$?
    assert_equals 137 "$rc" "killed after $step"
    out=$(v resume 2>&1); rc=$?
    assert_equals 3 "$rc" "resume after $step finishes the put-back: $out"
    assert_equals "$BASE" "$(head_of "$F/rz")" "rz on base after $step"
    assert_equals None "$(rec 'r["move"]')" "move cleared after $step"
  done
  pass "give killed at each step and run again finishes, or finishes the put-back"

}

# --- two commands at once ----------------------------------------------------
t_two_commands_at_once() {
  fresh_fleet
  sleep 30 & holder=$!
  mkdir "$MAIN/state/versions.lock"
  printf '%s %s\n' "$holder" "$(LC_ALL=C TZ=UTC0 ps -p "$holder" -o lstart= | sed 's/^ *//')" >"$MAIN/state/versions.lock/owner"
  out=$(v give rz "$GOOD" 2>&1); expect_code 1 $? "second command refused"
  has "$out" "another fm-version command is running"
  assert_equals "$BASE" "$(head_of "$F/rz")" "nothing moved"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  out=$(v give rz "$GOOD" 2>&1); expect_code 0 $? "a gone holder is taken over: $out"
  has "$out" "is gone; taking it over"
  pass "two commands at once: the second refuses; a gone holder is taken over"

}

# --- a move under way refuses another move --------------------------------
t_a_move_under_way_refuses_another_move() {
  fresh_fleet
  FM_VERSION_KILL_AT=moved v give rz "$GOOD" >/dev/null 2>&1
  out=$(v give dpz "$GOOD" --anyway x 2>&1); expect_code 1 $? "another move refused while one is under way"
  has "$out" "is under way"
  pass "a move under way refuses another until it is finished"


}

# --- a watch coming due during a give and a back -----------------------------
t_a_watch_coming_due_during_a_give_and_a_b() {
  # The hook stands in for the generic runner firing a watch whose condition holds
  # while bin/ is changing: its fire is refused for the binding, captured, and the
  # watch retired, as fm-procevent.sh does.
  cat >"$W/stub/due" <<'SH'
#!/bin/bash
home=$1; sid=when-due
[ -f "$home/state/when/$sid.spec" ] || exit 0
mkdir -p "$home/state/procevent-inbox"
FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$home/bin/fm-procevent-when.sh" run "$sid" >"$home/state/procevent-inbox/$sid.1.result" 2>/dev/null
FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$home/bin/fm-procevent-when.sh" retire due >/dev/null 2>&1
SH
  chmod +x "$W/stub/due"
  arm() {  # <home> <name> <action>
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-procevent-when.sh" arm "$2" --interval 1 --stable 1 \
      --condition /usr/bin/true --action "$1/bin/$3" "$1/state/action-ran" >/dev/null 2>&1 || fail "arm $2: $(FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-procevent-when.sh" arm "$2" --condition /usr/bin/true --action "$1/bin/$3" 2>&1)"
  }
  fresh_fleet
  arm "$F/rz" due fm-test-action.sh
  arm "$F/rz" calm fm-test-action.sh
  arm "$F/rz" lost fm-test-gone.sh
  out=$(FM_VERSION_AFTER_CHECKOUT="$W/stub/due" v give rz "$GOOD" 2>&1); expect_code 0 $? "give with watches: $out"
  assert_contains "$(cat "$F/rz/state/procevent-inbox/when-due.1.result")" "status: rejected"
  has "$out" "watches: when-due armed again on rz"
  there "$F/rz/state/when/when-due-again.spec"
  there "$F/rz/state/when/when-calm.spec"
  has "$out" "watches: when-lost handed to rz as a note"
  assert_grep "the watch when-lost could not be armed again" "$(find "$F/rz/state/inbox" -maxdepth 1 -name '*.note' | head -1)" "the note names the watch"
  # The calm watch was rebound to the new bytes: its own runner accepts it now.
  outrun=$(FM_HOME="$F/rz" FM_ROOT_OVERRIDE="$F/rz" "$F/rz/bin/fm-procevent-when.sh" run when-calm 2>&1)
  has "$outrun" "status: fired"
  assert_equals new "$(tail -1 "$F/rz/state/action-ran")" "the calm watch ran the new action"
  # And back: the re-armed watch comes due during the back, and is armed again.
  rm -f "$F/rz/state/procevent-inbox/when-due.1.result"
  FM_HOME="$F/rz" FM_ROOT_OVERRIDE="$F/rz" "$F/rz/bin/fm-procevent-when.sh" retire due-again >/dev/null 2>&1
  arm "$F/rz" due fm-test-action.sh
  out=$(FM_VERSION_AFTER_CHECKOUT="$W/stub/due" v back rz 2>&1); expect_code 0 $? "back with a watch due: $out"
  has "$out" "watches: when-due armed again on rz"
  outrun=$(FM_HOME="$F/rz" FM_ROOT_OVERRIDE="$F/rz" "$F/rz/bin/fm-procevent-when.sh" run when-due-again 2>&1)
  has "$outrun" "status: fired"
  assert_equals old "$(tail -1 "$F/rz/state/action-ran")" "after back the old action runs"
  pass "a watch coming due during a give and a back is armed again; a calm one is rebound; a lost one becomes a note"
}

# --- check: each reason it fails or cannot tell, alone ------------------------
# make_hour <home> <commit> [mutation...] writes an hour that passes - a reading
# every minute for 62 minutes in one working session, a note from the Bridge and
# its reply, and a worker started and finished, all inside it - then applies each
# mutation: gap, away, allowance, noworker, nonote, down, notlistening, crashy,
# starting.
make_hour() {
  python3 -I - "$@" <<'PY'
import os, sys, time, json
home, commit, muts = sys.argv[1], sys.argv[2], set(sys.argv[3:])
now = int(time.time())
t0 = now - 3900
st = os.path.join(home, "state")
os.makedirs(os.path.join(st, "mate-status"), exist_ok=True)
rows = []
for i in range(63):
    t = t0 + 60 * i
    state, session, away = "working", "pid/42/Mon", 0
    if "gap" in muts and 20 <= i < 27:
        continue
    if "away" in muts and i == 30:
        away = 1
    if "down" in muts and i == 40:
        state = "down"
    if "notlistening" in muts and i == 41:
        state = "not-listening"
    if "crashy" in muts:
        session = "pid/%d/Mon" % (100 + i // 4)
        if i % 4 == 0:
            state = "starting"
    if "starting" in muts and i < 30:
        state = "starting"
    rows.append("%d\t%s\t%s\t%s\taway=%d\tready=%s" % (t, state, session, commit, away, "can_receive"))
with open(os.path.join(st, "mate-status", "readings.log"), "w") as f:
    f.write("\n".join(rows) + "\n")
iso = lambda e: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(e))
inbox = os.path.join(st, "inbox")
os.makedirs(os.path.join(inbox, "handled"), exist_ok=True)
os.makedirs(os.path.join(inbox, ".replies"), exist_ok=True)
if "nonote" not in muts:
    with open(os.path.join(inbox, "handled", "n1.note"), "w") as f:
        f.write("id=n1\nat=%s\nsource=bridge\nannounce_marker=1\nrequest_id=bridge-77\n--\nare you there\n" % iso(t0 + 600))
    with open(os.path.join(inbox, ".replies", "n1"), "w") as f:
        f.write("id=n1\nat=%s\nseq=1\n--\nyes\n" % iso(t0 + 660))
if "noworker" not in muts:
    with open(os.path.join(st, "w1.status"), "w") as f:
        f.write("working [at=%d]: started\ndone [at=%d]: PR none\n" % (t0 + 900, t0 + 2400))
if "allowance" in muts:
    with open(os.path.join(st, "fleet-ledger.jsonl"), "w") as f:
        f.write(json.dumps({"v": 2, "ts": t0 + 1200, "at": t0 + 1200, "event": "task.status", "task": "w1",
                            "state": "paused", "key": None, "text": "waiting for the usage limit to reset"}) + "\n")
PY
}
t_check_each_reason_alone() {
  fresh_fleet
  v init >/dev/null 2>&1 || fail "init"
  out=$(v check rz "$GOOD" 2>&1); expect_code 3 $? "no readings: $out"
  has "$out" "can't tell"
  make_hour "$F/rz" "$GOOD"
  out=$(v check rz "$GOOD" 2>&1); expect_code 0 $? "a passing hour: $out"
  has "$out" "passed: one hour working"
  for m in gap away allowance noworker nonote crashy starting; do
    rm -rf "$F/rz/state/inbox" "$F/rz/state/w1.status" "$F/rz/state/fleet-ledger.jsonl"
    make_hour "$F/rz" "$GOOD" "$m"
    out=$(v check rz "$GOOD" 2>&1); expect_code 3 $? "$m alone cannot tell: $out"
    has "$out" "can't tell" "$m"
    case $m in
      gap) has "$out" "gap in the readings" ;;
      away) has "$out" "away mode" ;;
      allowance) has "$out" "allowance ran out" ;;
      noworker) has "$out" "no worker started and finished"; has "$out" "small read-only job" ;;
      nonote) has "$out" "no note main sent through the Bridge" ;;
      crashy|starting) has "$out" "no hour of working readings in one session" ;;
    esac
  done
  for m in down notlistening; do
    rm -rf "$F/rz/state/inbox" "$F/rz/state/w1.status"
    make_hour "$F/rz" "$GOOD" "$m"
    out=$(v check rz "$GOOD" 2>&1); expect_code 1 $? "$m alone fails: $out"
    has "$out" "failed:"
  done
  # A worker live before the move, now neither there nor finished, fails it.
  rm -rf "$F/rz/state/inbox" "$F/rz/state/w1.status"
  make_hour "$F/rz" "$GOOD"
  python3 -I -c 'import json,sys; p=sys.argv[1]; r=json.load(open(p)); r["homes"]["rz"]["last_move"]={"to":sys.argv[2],"from":"x","at":0,"workers":["w0"]}; json.dump(r,open(p,"w"))' "$MAIN/state/versions.json" "$GOOD"
  out=$(v check rz "$GOOD" 2>&1); expect_code 1 $? "a lost worker fails: $out"
  has "$out" "neither there nor finished: w0"
  printf 'kind=worker\n' >"$F/rz/state/w0.meta"
  out=$(v check rz "$GOOD" 2>&1); expect_code 0 $? "a worker still there passes: $out"
  pass "check: each reason it fails or cannot tell, alone; a crashing mate and starting never pass"
}

# --- dpz is allowed once rz's check passes -----------------------------------
t_dpz_after_a_passing_check() {
  fresh_fleet
  v init >/dev/null 2>&1 || fail "init"
  make_hour "$F/rz" "$GOOD" nonote
  out=$(v give dpz "$GOOD" 2>&1); expect_code 1 $? "dpz refused while rz's check cannot tell: $out"
  has "$out" "check rz"
  rm -rf "$F/rz/state/inbox" "$F/rz/state/w1.status"
  make_hour "$F/rz" "$GOOD"
  out=$(v give dpz "$GOOD" 2>&1); expect_code 0 $? "dpz given once rz passed: $out"
  assert_equals "$GOOD" "$(head_of "$F/dpz")" "dpz moved"
  pass "dpz is refused until rz's check passes, then given"
}

# --- main's home: moved, never restarted, kept only when main answers --------
bridge_answer_later() {  # <home> <id>: a note through the Bridge and its reply, once give main waits for one
  ( for _ in $(seq 1 200); do
      grep -q '"step": "waiting-for-main"' "$1/state/versions.json" 2>/dev/null && break
      sleep 0.1
    done
    sleep 1.1
    mkdir -p "$1/state/inbox/handled" "$1/state/inbox/.replies"
    at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    printf 'id=%s\nat=%s\nsource=bridge\nannounce_marker=1\nrequest_id=bridge-%s\n--\nare you there\n' "$2" "$at" "$2" >"$1/state/inbox/handled/$2.note"
    printf 'id=%s\nat=%s\nseq=1\n--\nyes\n' "$2" "$at" >"$1/state/inbox/.replies/$2" ) &
}
t_main_moved_and_put_back() {
  fresh_fleet
  for m in rz dpz ui; do v give "$m" "$GOOD" --anyway "main's test" >/dev/null 2>&1 || fail "give $m"; done
  : >"$MAIN/state/stub-calls"
  out=$(v give main "$GOOD" 2>&1); rc=$?
  assert_equals 3 "$rc" "main not answering is put back: $out"
  has "$out" "main: read your instructions again"
  has "$out" "putting main's home back"
  assert_equals "$BASE" "$(head_of "$MAIN")" "main's home back on base"
  assert_equals main "$(git -C "$MAIN" symbolic-ref --short HEAD)" "main's home still on its branch"
  [ ! -s "$MAIN/state/stub-calls" ] || fail "nothing restarts main: $(cat "$MAIN/state/stub-calls")"
  bridge_answer_later "$MAIN" n9
  out=$(FM_VERSION_MAIN_ANSWER_SECONDS=10 v give main "$GOOD" 2>&1); rc=$?
  wait
  assert_equals 0 "$rc" "main answering keeps it: $out"
  has "$out" "given: main answered the Bridge note n9"
  assert_equals "$GOOD" "$(head_of "$MAIN")" "main's home on good"
  if git -C "$MAIN" diff --quiet "$BASE" "$GOOD" -- bin/fm-claude-main.sh; then
    assert_not_contains "$out" "changes how main is launched" "no launch change claimed"
  else
    has "$out" "changes how main is launched"
  fi
  out=$(v back main 2>&1); rc=$?
  has "$out" "moved: main ${GOOD:0:12}..${BASE:0:12}"
  pass "main's home is moved without a restart, kept when main answers a Bridge note, put back when not"
}

# --- nothing else moves a home -------------------------------------------------
# With rz on GOOD and main's home at BASE, while the stand-in GitHub's main is at
# BROKEN (ahead of both), every other path that moves a firstmate checkout runs
# from this checkout's scripts against the scratch fleet and moves nothing.
heads() { printf '%s %s %s %s' "$(head_of "$MAIN")" "$(head_of "$F/rz")" "$(head_of "$F/dpz")" "$(head_of "$F/ui")"; }
t_nothing_else_moves_a_home() {
  fresh_fleet
  v give rz "$GOOD" >/dev/null 2>&1 || fail "give rz"
  git -C "$MAIN" fetch --quiet origin
  before=$(heads)
  # The update.
  out=$(FM_HOME="$MAIN" FM_ROOT_OVERRIDE="$MAIN" "$REPO/bin/fm-update.sh" 2>&1); expect_code 0 $? "update: $out"
  has "$out" "held at its recorded version"
  has "$out" "restart-secondmates: none"
  has "$out" "rz (local): version ${GOOD:0:12}"
  assert_equals "$before" "$(heads)" "the update moved nothing"
  # The sweep at main's start and a launch's local sync (a relaunch and the
  # liveness recovery reach the same sync): both go through ff_target.
  out=$(FM_HOME="$MAIN" FM_ROOT="$MAIN" bash -c '. "$1/bin/fm-ff-lib.sh"; FF_SEEN_HOMES=""; process_secondmate rz "$2" "" "$3" yes; ff_target "$2" "secondmate rz" "$3" yes yes rz "$4/state"; echo "status=$FF_STATUS"' x "$REPO" "$F/rz" "$BROKEN" "$MAIN" 2>&1)
  has "$out" "secondmate rz: held at its recorded version"
  has "$out" "status=held"
  assert_absent "$MAIN/state/.secondmate-update-reconcile-rz" "no divergence record"
  assert_equals "$before" "$(heads)" "the sweep and the launch sync moved nothing"
  # The refresh after a merged pull request, and a firstmate build's cleanup
  # (fm-teardown.sh runs fm-fleet-sync.sh on the task's project, main's home),
  # with main's home behind origin/main.
  out=$(FM_HOME="$MAIN" FM_ROOT_OVERRIDE="$MAIN" "$REPO/bin/fm-fleet-sync.sh" "$MAIN" 2>&1)
  has "$out" "held at its recorded version"
  out=$(FM_HOME="$F/rz" FM_ROOT_OVERRIDE="$F/rz" "$REPO/bin/fm-fleet-sync.sh" "$F/rz" 2>&1)
  has "$out" "held at its recorded version"
  assert_equals "$before" "$(heads)" "the refresh moved nothing; main's home stays behind origin/main"
  # A local-only landing into main's home is refused with nothing moved.
  git -C "$MAIN" branch --quiet fm/local-task "$BROKEN"
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\nlocal_done_head=%s\n' \
    "$MAIN" "$MAIN" "$BROKEN" >"$MAIN/state/local-task.meta"
  tree_before=$(git -C "$MAIN" status --porcelain --untracked-files=no)
  out=$(FM_HOME="$MAIN" FM_ROOT_OVERRIDE="$MAIN" "$REPO/bin/fm-merge-local.sh" local-task 2>&1); expect_code 1 $? "landing refused: $out"
  has "$out" "fm-version.sh give"
  assert_equals "$before" "$(heads)" "the landing moved nothing"
  assert_equals main "$(git -C "$MAIN" symbolic-ref --short HEAD)" "main's home on its branch"
  assert_equals "$tree_before" "$(git -C "$MAIN" status --porcelain --untracked-files=no)" "working tree unchanged"
  # After a back, the same paths leave rz on BASE.
  v back rz >/dev/null 2>&1 || fail "back rz"
  FM_HOME="$MAIN" FM_ROOT_OVERRIDE="$MAIN" "$REPO/bin/fm-update.sh" >/dev/null 2>&1
  FM_HOME="$MAIN" FM_ROOT="$MAIN" bash -c '. "$1/bin/fm-ff-lib.sh"; ff_target "$2" "secondmate rz" "$3" yes yes rz "$4/state"' x "$REPO" "$F/rz" "$BROKEN" "$MAIN" >/dev/null 2>&1
  assert_equals "$BASE" "$(head_of "$F/rz")" "rz stays on base after a back"
  # Without the record, the same sync moves rz as before.
  mv "$MAIN/state/versions.json" "$MAIN/state/versions.json.off"
  out=$(FM_HOME="$MAIN" FM_ROOT="$MAIN" bash -c '. "$1/bin/fm-ff-lib.sh"; ff_target "$2" "secondmate rz" "$3" yes yes rz "$4/state"' x "$REPO" "$F/rz" "$GOOD" "$MAIN" 2>&1)
  assert_equals "$GOOD" "$(head_of "$F/rz")" "without the record the sync moves rz as before: $out"
  # A record that cannot be read holds every path.
  echo '{not json' >"$MAIN/state/versions.json"
  out=$(FM_HOME="$MAIN" FM_ROOT="$MAIN" bash -c '. "$1/bin/fm-ff-lib.sh"; ff_target "$2" "secondmate rz" "$3" yes yes rz "$4/state"' x "$REPO" "$F/rz" "$BASE" "$MAIN" 2>&1)
  has "$out" "held at its recorded version"
  assert_equals "$GOOD" "$(head_of "$F/rz")" "an unreadable record holds rz"
  pass "the update, the start sweep, a launch's sync, the refresh, a build's cleanup and a local-only landing leave a recorded home where it is"
}

# --- two passes to a stand-in bliss, the first from an old copy ---------------
# bliss's code root on its host is a clone of the stand-in GitHub following
# `live` (config/self-update-source), at BASE - the old copy, which has no
# give-version verb. fm-on.sh is replaced by a stand-in that runs the host
# root's own copy of the named command with the home as FM_HOME, as fm-on does.
t_two_passes_to_bliss() {
  fresh_fleet
  git clone --quiet "$F/github.git" "$F/host-root"
  git -C "$F/host-root" reset --quiet --keep "$BASE"
  mkdir -p "$F/host-root/config"; echo 'origin live' >"$F/host-root/config/self-update-source"
  git clone --quiet "$F/host-root" "$F/bliss"; git -C "$F/bliss" checkout --quiet --detach "$BASE"
  mkdir -p "$F/bliss/state/fake" "$F/bliss/data"; echo s0 >"$F/bliss/state/fake/session"
  printf 'bliss\n' >"$F/bliss/.fm-secondmate-home"
  printf -- '- bliss - the remote mate. (host: stojack; root: %s; home: %s; scope: bliss work; projects: none; added 2026-12-13)\n' "$F/host-root" "$F/bliss" >>"$MAIN/data/secondmates.md"
  cat >"$W/stub/on" <<'SH'
#!/bin/bash
mate=$1; shift; script=$1; shift
line=$(grep "^- $mate - " "$FM_HOME/data/secondmates.md")
root=$(printf '%s' "$line" | sed 's/.*root: \([^;]*\);.*/\1/'); home=$(printf '%s' "$line" | sed 's/.*home: \([^;]*\);.*/\1/')
env -u FM_ROOT_OVERRIDE FM_HOME="$home" "$root/bin/$script" "$@" </dev/null
SH
  chmod +x "$W/stub/on"
  export FM_VERSION_ON="$W/stub/on"
  out=$(v pass "$GOOD" 2>&1); expect_code 1 $? "pass refused before the local homes run it: $out"
  has "$out" "pass needs every local home"
  assert_equals "$BASE" "$(git -C "$F/github.git" rev-parse live)" "live not moved"
  for m in rz dpz ui; do v give "$m" "$GOOD" --anyway "bliss test" >/dev/null 2>&1 || fail "give $m"; done
  bridge_answer_later "$MAIN" n5
  FM_VERSION_MAIN_ANSWER_SECONDS=10 v give main "$GOOD" >/dev/null 2>&1 || fail "give main"; wait
  out=$(v pass "$GOOD" 2>&1); expect_code 0 $? "first pass, through the old copy's update: $out"
  has "$out" "live: moved to ${GOOD:0:12}"
  has "$out" "through update (an older copy on the host)"
  assert_equals "$GOOD" "$(git -C "$F/github.git" rev-parse live)" "live moved"
  assert_equals "$GOOD" "$(head_of "$F/host-root")" "bliss's code root on good"
  assert_equals "$GOOD" "$(head_of "$F/bliss")" "bliss's home on good"
  assert_equals "$GOOD" "$(rec 'r["homes"]["bliss"]["version"]')" "record: bliss on good"
  for m in rz dpz ui; do v give "$m" "$SLOW" --anyway "bliss test" >/dev/null 2>&1 || fail "give $m slow"; done
  bridge_answer_later "$MAIN" n6
  out=$(FM_VERSION_MAIN_ANSWER_SECONDS=10 v give main "$SLOW" 2>&1) || fail "give main slow: $out"; wait
  out=$(v pass "$SLOW" 2>&1); expect_code 0 $? "second pass, through give-version: $out"
  has "$out" "through give-version"
  assert_equals "$SLOW" "$(head_of "$F/host-root")" "bliss's code root on slow"
  assert_equals "$SLOW" "$(head_of "$F/bliss")" "bliss's home on slow"
  assert_equals "$GOOD" "$(rec 'r["homes"]["bliss"]["before"]')" "record: bliss before"
  # live never moves back.
  out=$(v pass "$GOOD" 2>&1); expect_code 1 $? "pass back refused"
  assert_equals "$SLOW" "$(git -C "$F/github.git" rev-parse live)" "live not moved back"
  unset FM_VERSION_ON
  pass "two passes to a stand-in bliss: the first through an old copy's update, the second through give-version; live only moves forward"
}

# --- back: the mate killed, a broken new version, records the new one wrote ---
t_back_in_hard_cases() {
  fresh_fleet
  # A new version whose own helpers are broken: back runs the clone's helpers.
  git -C "$F/work" checkout --quiet --detach "$GOOD"
  for f in fm-procevent-when.sh fm-inbox.sh fm-mate-status.sh fm-secondmate-restart.sh fm-spawn.sh; do
    printf '#!/bin/sh\nexit 3\n' >"$F/work/bin/$f"
  done
  git -C "$F/work" commit -qam "broken helpers"
  BADBIN=$(git -C "$F/work" rev-parse HEAD)
  git -C "$F/work" push --quiet "$F/github.git" "$BADBIN:refs/heads/badbin"
  git -C "$MAIN" fetch --quiet origin
  out=$(v give rz "$BADBIN" --anyway "broken helpers test" 2>&1); expect_code 0 $? "give badbin: $out"
  # The new version leaves a queued note and a worker's record behind.
  mkdir -p "$F/rz/state/inbox"
  printf 'id=q1\nat=%s\nsource=test\nannounce_marker=1\n--\nqueued under the new version\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$F/rz/state/inbox/q1.note"
  printf 'kind=ship\nproject=%s\nwindow=w9\n' "$F/rz" >"$F/rz/state/w9.meta"
  printf 'working [at=%s]: started under the new version\n' "$(date +%s)" >"$F/rz/state/w9.status"
  # And the mate is killed.
  : >"$F/rz/state/fake/session"
  : >"$MAIN/state/stub-calls"
  out=$(v back rz 2>&1); expect_code 0 $? "back with the mate killed and a broken new version: $out"
  assert_equals "$BASE" "$(head_of "$F/rz")" "rz back on base"
  assert_grep "start rz" "$MAIN/state/stub-calls" "a mate that is down is started, not restarted"
  # The old version handles what the new one wrote.
  out=$(FM_HOME="$F/rz" "$F/rz/bin/fm-inbox.sh" receipts 2>&1)
  has "$out" '"id":"q1"' "the old version reads the queued note"
  there "$F/rz/state/w9.meta" "the worker's record stays"
  assert_equals w9 "$(FM_HOME="$F/rz" bash -c '. "$1/bin/fm-backend.sh" >/dev/null 2>&1; fm_meta_get "$2" window' x "$F/rz" "$F/rz/state/w9.meta")" "the old version reads the worker's record"
  pass "back works with the mate killed, a new version whose helpers are broken, and records the new version wrote"
}

# --- mates cloned from main's home, on branch main, as on X -------------------
# A clone's remote branches are main's home's branches, which stay on BASE until
# main is given the new version; only main's code root (its origin) holds GOOD.
t_real_layout_back_and_put_back() {
  fresh_fleet clones
  assert_equals main "$(git -C "$F/rz" symbolic-ref --short HEAD)" "rz is a clone on branch main"
  out=$(v give rz "$GOOD" 2>&1); expect_code 0 $? "give rz: $out"
  assert_equals "$GOOD" "$(head_of "$F/rz")" "rz on good"
  out=$(v back rz 2>&1); expect_code 0 $? "back rz while main's home is on base: $out"
  assert_equals "$BASE" "$(head_of "$F/rz")" "rz back on base"
  assert_equals main "$(git -C "$F/rz" symbolic-ref --short HEAD)" "rz still on branch main"
  assert_equals None "$(rec 'r["move"]')" "no move under way after back"
  # A version whose mate never comes up is put back.
  out=$(v give rz "$BROKEN" 2>&1); expect_code 3 $? "broken version put back: $out"
  has "$out" "put back: rz is running ${BASE:0:12} again"
  assert_equals "$BASE" "$(head_of "$F/rz")" "rz on base after the put-back"
  assert_equals None "$(rec 'r["move"]')" "no move under way after the put-back"
  assert_equals "$BASE" "$(head_of "$MAIN")" "main's home never moved"
  # A commit only rz has is never lost: the move is refused, cleared, and holds nothing up.
  echo local >"$F/rz/LOCAL" && git -C "$F/rz" add LOCAL && git -C "$F/rz" commit -qm local
  mine=$(head_of "$F/rz")
  out=$(v give rz "$GOOD" 2>&1); expect_code 1 $? "a move that would lose rz's own commit refuses: $out"
  has "$out" "which no remote branch holds"
  has "$out" "is cleared; nothing was moved"
  assert_equals "$mine" "$(head_of "$F/rz")" "rz keeps its own commit"
  assert_equals None "$(rec 'r["move"]')" "the refused move is not left recorded"
  out=$(v give dpz "$GOOD" --anyway "after a refused move" 2>&1); expect_code 0 $? "the next give goes ahead: $out"
  git -C "$F/rz" reset --quiet --keep "$BASE"
  # A put-back that is refused: SIDE is a broken commit main's code root has only
  # on a local branch, so no remote branch holds it.
  SIDE=$(commit_tree "$F/work" "$W/snap-new" side GOOD BROKEN SIDE)
  git -C "$MAIN" fetch --quiet "$F/work" "$SIDE:refs/heads/side"
  out=$(v give rz "$SIDE" 2>&1); expect_code 4 $? "a refused put-back says no mate: $out"
  has "$out" "refused: putting it back on ${BASE:0:12} was refused"
  has "$out" "no mate: No rz is running"
  assert_equals "$SIDE" "$(head_of "$F/rz")" "rz is left on the new version, its commit kept"
  assert_contains "$(cat "$F/rz/state/bridge-status.json")" '"state": "down"'
  assert_equals no-mate "$(rec 'r["move"]["step"]')" "the move stays recorded for main"
  pass "mates cloned from main's home: back and the put-back work while main's home is on the old version; a refused move is cleared; a refused put-back writes the mate down"
}

# --- advance-self: this command's clone moves only after a day everywhere -----
t_advance_self() {
  fresh_fleet
  git clone --quiet "$REPO" "$W/clone" 2>/dev/null || fail "clone"
  ( cd "$REPO" && tar -cf - bin tests ) | tar -C "$W/clone" -xf -
  git -C "$W/clone" add -A && git -C "$W/clone" commit -qm "this build" --allow-empty
  # The clone's branch must be held by a remote branch before it may move back.
  git -C "$W/clone" push --quiet "$W/clone/.git" HEAD:refs/remotes/origin/held
  for m in rz dpz ui; do v give "$m" "$GOOD" --anyway "advance test" >/dev/null 2>&1 || fail "give $m"; done
  bridge_answer_later "$MAIN" n7
  out=$(FM_VERSION_MAIN_ANSWER_SECONDS=10 v give main "$GOOD" 2>&1) || fail "give main: $out"; wait
  cv() { "$W/clone/bin/fm-version.sh" --home "$MAIN" --root "$MAIN" "$@"; }
  out=$(cv advance-self "$GOOD" 2>&1); expect_code 1 $? "a version not run for a day refuses: $out"
  has "$out" "for a day"
  python3 -I -c 'import json,sys; p=sys.argv[1]; r=json.load(open(p))
for e in r["homes"].values():
    for h in e["history"]:
        if h["commit"]==sys.argv[2]: h["from"]-=90000
json.dump(r,open(p,"w"))' "$MAIN/state/versions.json" "$GOOD"
  out=$(cv status 2>&1)
  has "$out" "this command's clone: $W/clone"
  out=$(cv advance-self "$GOOD" 2>&1); expect_code 0 $? "a day everywhere: $out"
  assert_equals "$GOOD" "$(head_of "$W/clone")" "the clone moved"
  rm -rf "$W/clone"
  pass "advance-self moves this command's clone only once every local home has run the commit for a day"
}

t_scoped_progress_rollback() {
  local mate=fixture-mate home out
  fresh_fleet clones "$mate"
  home=$F/$mate
  printf '%s\n' "$mate" > "$MAIN/config/version-trial-mate"
  v give "$mate" "$GOOD" >/dev/null 2>&1 || fail 'deploy the reader with the feature off'
  mkdir -p "$home/config"
  printf 'widgets\n' > "$home/config/spec-progress-projects"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'back refuses the readerless version when configured'
  has "$out" 'lacks the scoped progress notes reader'
  assert_equals "$GOOD" "$(head_of "$home")" 'refusal keeps the reader'

  FM_HOME="$home" "$REPO/bin/fm-brief.sh" build widgets --spec-build --mode local-only >/dev/null || fail 'scaffold scoped build'
  printf 'kind=ship\n' > "$home/state/build.meta"
  rm "$home/config/spec-progress-projects"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'back still refuses after opt-out with a bound task'
  has "$out" 'lacks the scoped progress notes reader'
  assert_equals "$GOOD" "$(head_of "$home")" 'active binding keeps the reader'

  out=$(v give "$mate" "$SLOW" 2>&1); expect_code 0 $? "deploy a later reader: $out"
  out=$(v back "$mate" 2>&1); expect_code 0 $? "roll back to a reader with a bound task: $out"
  assert_equals "$GOOD" "$(head_of "$home")" 'back reaches the previous reader-capable version'
  pass 'version rollback preserves a scoped reader while opted in or an active build needs it'
}

# A home holding a reserved build (bin/fm-moves.sh "Reserved builds") is never
# given a version without them: that version would launch the spec with
# `--spec none` or another spelling, past the records' interlock.
t_reserved_build_rollback() {
  local mate=fixture-mate home out
  fresh_fleet clones "$mate"
  home=$F/$mate
  printf '%s\n' "$mate" > "$MAIN/config/version-trial-mate"
  v give "$mate" "$GOOD" >/dev/null 2>&1 || fail 'deploy reserved builds'
  mkdir -p "$home/state" "$MAIN/state"
  printf '{"v":1,"moves":[],"accepts":{"acme/widgets#42":{"tracker":"/elsewhere","task":"build-42","repo":"acme/tool"}}}\n' > "$home/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'back refuses a version without reserved builds while the home holds an acceptance'
  has "$out" 'lacks reserved builds'
  has "$out" 'has accepted acme/widgets#42'
  assert_equals "$GOOD" "$(head_of "$home")" 'refusal keeps reserved builds'
  out=$(v give "$mate" "$BASE" --anyway "testing" 2>&1); expect_code 1 $? '--anyway does not skip it'
  has "$out" 'lacks reserved builds'
  # No acceptance there, but main's home reserves a spec with it as the building home.
  printf '{"v":1,"moves":[]}\n' > "$home/state/moves.json"
  printf '{"v":1,"moves":[],"reservations":{"acme/widgets#42":{"rev":1,"builder":"%s","builder_key":"1","task":"build-42","repo":"acme/tool","state":"sent","seq":0}}}\n' "$home" > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'back refuses while another home reserves a build for it'
  has "$out" "reserves acme/widgets#42 for $home"
  : > "$home/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'an emptied (lost) record counts as a reserved build'
  has "$out" 'cannot be read'
  printf '{"v":1,"moves":[]}\n' > "$home/state/moves.json"
  printf '{"v":1,"moves":[],"reservations":{"acme/widgets#42":{"rev":1,"builder":"%s","builder_key":"1","task":"build-42","repo":"acme/tool","state":"retired","seq":0}}}\n' "$home" > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 0 $? "back goes once the reservation is retired: $out"
  assert_equals "$BASE" "$(head_of "$home")" 'the version before is given'
  pass 'a home holding a reserved build is never given a version without reserved builds'
}

# A moves record that is valid JSON but whose reservations section is damaged
# cannot be read, so it counts as a reserved build, in the home being moved or
# in another home. An absent section and unknown extra fields are read as before.
reserved_fleet() {  # sets mate and home
  mate=fixture-mate
  fresh_fleet clones "$mate"
  home=$F/$mate
  printf '%s\n' "$mate" > "$MAIN/config/version-trial-mate"
  v give "$mate" "$GOOD" >/dev/null 2>&1 || fail 'deploy reserved builds'
  mkdir -p "$home/state" "$MAIN/state"
}

t_reservations_section_of_the_wrong_type_rollback() {
  local mate home out
  reserved_fleet
  printf '{"v":1,"moves":[],"reservations":"unreadable reservation map"}\n' > "$home/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'a reservations section of the wrong type counts as a reserved build'
  has "$out" "$home/state/moves.json cannot be read"
  printf '{"v":1,"moves":[]}\n' > "$home/state/moves.json"
  printf '{"v":1,"moves":[],"reservations":"unreadable reservation map"}\n' > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? "another home's reservations section of the wrong type counts as one"
  has "$out" "$MAIN/state/moves.json cannot be read"
  assert_equals "$GOOD" "$(head_of "$home")" 'each refusal keeps reserved builds'
  printf '{"v":1,"moves":[],"later_top":true}\n' > "$home/state/moves.json"
  printf '{"v":1,"moves":[]}\n' > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 0 $? "an absent section and an unknown field are no reserved build: $out"
  assert_equals "$BASE" "$(head_of "$home")" 'the version before is given'
  pass 'a reservations section of the wrong type counts as a reserved build in either home'
}

t_one_damaged_reservation_entry_rollback() {
  local mate home out good
  reserved_fleet
  good='"acme/widgets#7":{"rev":1,"builder":"/elsewhere","builder_key":"1","task":"build-7","repo":"acme/tool","state":"retired","seq":0}'
  printf '{"v":1,"moves":[]}\n' > "$home/state/moves.json"
  printf '{"v":1,"moves":[],"reservations":{%s,"acme/widgets#42":"damaged"}}\n' "$good" > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? "another home's damaged reservation entry beside a good one counts as one"
  has "$out" "$MAIN/state/moves.json cannot be read"
  printf '{"v":1,"moves":[],"reservations":{%s,"acme/widgets#42":{"rev":1,"builder":5,"builder_key":"1","task":"build-42","repo":"acme/tool","state":"sent","seq":0}}}\n' "$good" > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 1 $? 'so does an entry whose field has the wrong type'
  has "$out" "$MAIN/state/moves.json cannot be read"
  assert_equals "$GOOD" "$(head_of "$home")" 'each refusal keeps reserved builds'
  printf '{"v":1,"moves":[],"reservations":{%s,"acme/widgets#42":{"rev":1,"builder":"%s","builder_key":"1","task":"build-42","repo":"acme/tool","state":"retired","seq":0,"later_field":{"x":1}}}}\n' "$good" "$home" > "$MAIN/state/moves.json"
  out=$(v back "$mate" 2>&1); expect_code 0 $? "a retired entry with an unknown field is no reserved build: $out"
  assert_equals "$BASE" "$(head_of "$home")" 'the version before is given'
  pass 'one damaged reservation entry beside a good one counts as a reserved build'
}

ALL_TESTS="t_reserved_build_rollback t_reservations_section_of_the_wrong_type_rollback t_one_damaged_reservation_entry_rollback t_scoped_progress_rollback t_give_rz_moves_only_rz t_a_short_commit_id_an_unknown_mate_a_chan t_dpz_and_main_refused_before_their_time_a t_a_version_whose_mate_never_comes_up_ends t_a_12_minute_first_turn_is_not_put_back t_no_mate_on_either_version t_give_killed_at_each_step_and_run_again t_two_commands_at_once t_a_move_under_way_refuses_another_move t_a_watch_coming_due_during_a_give_and_a_b t_check_each_reason_alone t_dpz_after_a_passing_check t_main_moved_and_put_back t_nothing_else_moves_a_home t_two_passes_to_bliss t_back_in_hard_cases t_real_layout_back_and_put_back t_advance_self"
read -r -a RUN <<<"${FM_VERSION_TESTS:-$ALL_TESTS}"
fm_test_run "${RUN[@]}"
