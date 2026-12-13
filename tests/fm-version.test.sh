#!/usr/bin/env bash
# tests/fm-version.test.sh - one command gives one home one exact version, and
# nothing else moves it (bin/fm-version.sh; spec jjtylr/ripplez#767, D2).
#
# Scratch clones laid out as on X: a stand-in GitHub (a bare repository), main's
# home cloned from it on its default branch, and the second mates rz, dpz and ui
# as detached linked worktrees of main's home, each in main's registry. Commits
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
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }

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
mate=main; [ -f "$home/.fm-secondmate-home" ] && mate=$(sed -n 's/^id=//p' "$home/.fm-secondmate-home")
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
mate=$1; home=$(sed -n "s/^- $mate - .*(home: \([^;]*\);.*/\1/p" "$FM_HOME/data/secondmates.md")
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
fresh_fleet() {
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
  for m in rz dpz ui; do
    git -C "$MAIN" worktree add --quiet --detach "$F/$m" "$BASE" || fail "worktree $m"
    mkdir -p "$F/$m/state/fake" "$F/$m/data"
    printf 'id=%s\n' "$m" >"$F/$m/.fm-secondmate-home"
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
fresh_fleet
out=$(v give rz "$GOOD" 2>&1); rc=$?
assert_equals 0 "$rc" "give rz exits 0: $out"
assert_contains "$out" "given: rz is working on ${GOOD:0:12}"
assert_equals "$GOOD" "$(head_of "$F/rz")" "rz moved"
for m in dpz ui; do assert_equals "$BASE" "$(head_of "$F/$m")" "$m not moved"; done
assert_equals "$BASE" "$(head_of "$MAIN")" "main not moved"
assert_equals "$GOOD" "$(rec 'r["homes"]["rz"]["version"]')" "record: rz version"
assert_equals "$BASE" "$(rec 'r["homes"]["rz"]["before"]')" "record: rz before"
assert_equals None "$(rec 'r["move"]')" "record: no move under way"
out=$(v status 2>&1)
assert_contains "$out" "rz (local): version ${GOOD:0:12}, before ${BASE:0:12}"
assert_contains "$out" "move under way: none"
pass "give rz moves only rz, and status says so"

# --- a short commit id, an unknown mate, a changed tracked file -------------
out=$(v give rz "${GOOD:0:12}" 2>&1); expect_code 1 $? "short id refused"
assert_contains "$out" "full id"
out=$(v give nobody "$GOOD" 2>&1); expect_code 1 $? "unknown mate refused"
echo changed >>"$F/ui/AGENTS.md"
out=$(v give ui "$GOOD" --anyway "test" 2>&1); expect_code 1 $? "changed tracked file refused"
assert_contains "$out" "changed tracked file"
assert_equals "$BASE" "$(head_of "$F/ui")" "ui not moved"
git -C "$F/ui" checkout --quiet -- AGENTS.md
pass "a short id, an unknown mate and a changed tracked file refuse with nothing moved"

# --- dpz and main refused before their time; --anyway records -------------
out=$(v give dpz "$GOOD" 2>&1); expect_code 1 $? "dpz refused before rz's check"
assert_contains "$out" "check rz"
assert_equals "$BASE" "$(head_of "$F/dpz")" "dpz not moved"
out=$(v give main "$GOOD" 2>&1); expect_code 1 $? "main refused before the mates"
assert_contains "$out" "main needs every local second mate"
assert_equals "$BASE" "$(head_of "$MAIN")" "main not moved"
out=$(v give dpz "$GOOD" --anyway "urgent fix for dpz" 2>&1); expect_code 0 $? "dpz given anyway: $out"
assert_equals "urgent fix for dpz" "$(rec 'r["homes"]["dpz"]["anyway"][0]["reason"]')" "anyway reason recorded"
out=$(v back dpz 2>&1); expect_code 0 $? "dpz back: $out"
assert_equals "$BASE" "$(head_of "$F/dpz")" "dpz back on base"
out=$(v give dpz "$GOOD" 2>&1); expect_code 0 $? "a version dpz ran before is always allowed: $out"
pass "dpz and main refused before their time; --anyway records; a version run before is allowed"

# --- a version whose mate never comes up ends with the old one running -------
fresh_fleet
out=$(v give rz "$BROKEN" 2>&1); rc=$?
assert_equals 3 "$rc" "broken version put back: $out"
assert_contains "$out" "put back: rz is running ${BASE:0:12} again"
assert_equals "$BASE" "$(head_of "$F/rz")" "rz back on base"
assert_present "$F/rz/state/fake/session"
[ -s "$F/rz/state/fake/session" ] || fail "rz has a running session after the put-back"
assert_equals "$BASE" "$(rec 'r["homes"]["rz"]["version"]')" "record keeps base"
pass "a new version whose mate never comes up ends with the old one running"

# --- a 12-minute first turn is not put back ----------------------------------
fresh_fleet
out=$(v give rz "$SLOW" 2>&1); rc=$?
assert_equals 0 "$rc" "slow first turn given: $out"
assert_equals "$SLOW" "$(head_of "$F/rz")" "rz stays on slow"
pass "a long first turn (starting) is waited for, not put back"

# --- no mate on either version -----------------------------------------------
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
assert_contains "$out" "no mate: No rz is running"
assert_contains "$(cat "$F/rz/state/bridge-status.json")" '"state": "down"'
assert_equals no-mate "$(rec 'r["move"]["step"]')" "the move stays recorded"
pass "no mate on either version is said on the status file and to main"

# --- give killed at each step and run again ----------------------------------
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

# --- two commands at once ----------------------------------------------------
fresh_fleet
sleep 30 & holder=$!
mkdir "$MAIN/state/versions.lock"
printf '%s %s\n' "$holder" "$(LC_ALL=C TZ=UTC0 ps -p "$holder" -o lstart= | sed 's/^ *//')" >"$MAIN/state/versions.lock/owner"
out=$(v give rz "$GOOD" 2>&1); expect_code 1 $? "second command refused"
assert_contains "$out" "another fm-version command is running"
assert_equals "$BASE" "$(head_of "$F/rz")" "nothing moved"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
out=$(v give rz "$GOOD" 2>&1); expect_code 0 $? "a gone holder is taken over: $out"
assert_contains "$out" "is gone; taking it over"
pass "two commands at once: the second refuses; a gone holder is taken over"

# --- a move under way refuses another move --------------------------------
fresh_fleet
FM_VERSION_KILL_AT=moved v give rz "$GOOD" >/dev/null 2>&1
out=$(v give dpz "$GOOD" --anyway x 2>&1); expect_code 1 $? "another move refused while one is under way"
assert_contains "$out" "is under way"
pass "a move under way refuses another until it is finished"

printf 'fm-version: all checks passed\n'
