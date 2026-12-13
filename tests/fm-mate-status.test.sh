#!/usr/bin/env bash
# tests/fm-mate-status.test.sh - the mate status job (bin/fm-mate-status.sh):
# each home's state/bridge-status.json, read from its session lock and
# `fm-inbox.sh ready`, and the job's LaunchAgent (spec jjtylr/ripplez#767, D1).
#
# Every case runs the home's own copy of the script against scratch homes: a
# stand-in session is a process whose name is claude (fm_agent_standin) named
# by the scratch home's state/.lock, readiness is the real `fm-inbox.sh ready`
# unless a case makes it hang, fail or print rubbish, time is moved with the
# test clock FM_MATE_STATUS_NOW, and the LaunchAgent goes to a scratch folder
# with a scratch label through a fake launchctl. Nothing here touches a live
# home, launchd, or a process this test did not start. Covered:
#   - no session: starting for five minutes, then down, at the edge; main's
#     reason says nothing starts it and the line to type
#   - a live session not can_receive: starting for five minutes, then
#     not-listening, at the edge; one seen working is not-listening at once
#   - a session replaced after four minutes gets its own five minutes
#   - a first turn of 12 minutes stays starting; one of 31 does not
#   - the lock gone at the first read and back at the second writes nothing
#   - a reused pid (a live process that is not a harness) is not a session,
#     and a new process start time is a new session
#   - ready hanging, failing, printing rubbish, or naming another owner
#   - a hung pass while a session takes its lock and a note is delivered
#   - two passes at once; a read-only state/
#   - a second mate's down reasons from main's watcher records
#   - away mode is not a fault; the conversation's start time
#   - the readings log keeps two days and drops lines that are not whole
#   - look writes nothing; install, show and remove
#   - every file written passes the Bridge's reader (ripplez
#     plane/work/mate_status.py read_file) with the state meant, when
#     FM_TEST_RIPPLEZ names a ripplez checkout to read it from
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }
command -v perl >/dev/null 2>&1 || { printf 'skip: perl absent\n'; exit 0; }

for v in $(env | sed -n 's/^\(CLAUDE[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE \
  FM_SUPERVISION_MODEL FM_GUARD_GRACE TMUX TMUX_PANE

W=$(fm_test_tmproot fm-mate-status) || fail "no scratch root"
STANDIN=$(fm_agent_standin "$W/standin-src") || {
  printf 'skip: no long-running stand-in survives a rename\n'
  exit 0
}
mkdir -p "$W/bin" "$W/fakebin" "$W/agents"
ln -s "$STANDIN" "$W/bin/claude"
ln -s "$STANDIN" "$W/bin/notaharness"

# A git that hangs while $W/hang-git exists, recording its pid.
cat >"$W/fakebin/git" <<SH
#!/bin/bash
if [ -e "$W/hang-git" ]; then
  printf '%s\n' "\$\$" >>"$W/git-hung"
  exec /bin/sleep 600
fi
exec $(command -v git) "\$@"
SH
chmod +x "$W/fakebin/git"
TEST_PATH="$W/fakebin:$PATH"

# A fake launchctl: `print` answers from $W/launchd/<label>, bootstrap and
# bootout change it, every call is logged; $W/launchd-refuse makes bootout fail.
mkdir -p "$W/launchd"
cat >"$W/fakebin/launchctl" <<SH
#!/bin/bash
printf '%s\n' "\$*" >>"$W/launchctl.log"
case "\$1" in
  print) label=\${2##*/}; [ -e "$W/launchd/\$label" ] && exit 0; echo "Could not find service" >&2; exit 113 ;;
  bootstrap) label=\$(basename "\$3" .plist); : >"$W/launchd/\$label" ;;
  bootout) [ ! -e "$W/launchd-refuse" ] || exit 5; rm -f "$W/launchd/\${2##*/}" ;;
esac
exit 0
SH
chmod +x "$W/fakebin/launchctl"

# Every stand-in this test starts is listed in $W/pids (a session is started
# inside a command substitution, so a shell array would not see it).
cleanup_pids() {
  local p
  [ -f "$W/pids" ] || return 0
  while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null; done <"$W/pids"
  : >"$W/pids"
}
trap 'cleanup_pids; fm_test_cleanup' EXIT

# new_home <name> [mate-id parent-home]: a home whose bin/ is this checkout's,
# except fm-inbox.sh, a wrapper whose `ready` obeys $home/ready-mode.
new_home() {
  local name=$1 mate=${2:-} parent=${3:-} home f
  home="$W/$name"
  mkdir -p "$home/state" "$home/bin"
  git -C "$home" init -q -b main
  git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  for f in "$ROOT"/bin/*; do ln -s "$f" "$home/bin/${f##*/}"; done
  rm -f "$home/bin/fm-inbox.sh"
  cat >"$home/bin/fm-inbox.sh" <<SH
#!/bin/bash
if [ "\${1:-}" = ready ]; then
  case "\$(cat "\$FM_HOME/ready-mode" 2>/dev/null)" in
    hang) printf '%s\n' "\$\$" >>"\$FM_HOME/ready-hung"; exec /bin/sleep 600 ;;
    fail) exit 1 ;;
    rubbish) printf 'this is not {json\n'; exit 0 ;;
    other) printf '{"lock":{"pid":1},"can_receive":true,"posture":{"state":"present"}}\n'; exit 0 ;;
    take-lock) cp "\$FM_HOME/take-lock" "\$FM_HOME/state/.lock" ;;
  esac
fi
exec "$ROOT/bin/fm-inbox.sh" "\$@"
SH
  chmod +x "$home/bin/fm-inbox.sh"
  if [ -n "$mate" ]; then
    printf '%s\n' "$mate" >"$home/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" >"$home/.fm-secondmate-parent"
  fi
  printf '%s\n' "$home"
}

# session <home> [harness]: start a stand-in session holding the home's lock,
# with a fresh watcher beat; prints its pid.
session() {
  local home=$1 bin=${2:-claude} pid
  "$W/bin/$bin" >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >>"$W/pids"
  printf '%s\n' "$pid" >"$home/state/.lock"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$pid"
}
# deaf <home>: the watcher beat is old, so ready says cannot_receive.
deaf() { fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$1/state/.last-watcher-beat"; }
hear() { touch "$1/state/.last-watcher-beat"; }
# turn_ended <home> <pid>: a wake is recorded for that session's pid.
turn_ended() { printf 'epoch=1 owner_pid=1 outcome=rewake session_pid=%s\n' "$2" >"$1/state/.claude-autoarm-epoch"; }
stop_session() { kill "$1" 2>/dev/null; while kill -0 "$1" 2>/dev/null; do sleep 0.05; done; }

ms() {  # <home> <clock> <args...>
  local home=$1 at=$2
  shift 2
  env FM_HOME="$home" FM_MATE_STATUS_NOW="$at" PATH="$TEST_PATH" FM_MATE_STATUS_LAUNCHCTL="$W/fakebin/launchctl" \
    "$home/bin/fm-mate-status.sh" "$@"
}
tick() { ms "$1" "$2" tick 2>>"$W/tick.err" || fail "a pass exited non-zero"; }

field() {  # <home> <python expression on d>
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1/state/bridge-status.json" "$2"
}

RIPPLEZ=${FM_TEST_RIPPLEZ:-}
READ_BY_BRIDGE=0
# reader_state <home>: the state the Bridge's reader reads from the file.
reader_state() {
  python3 -I - "$RIPPLEZ/ripplez/plane/work/mate_status.py" "$1/state/bridge-status.json" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("mate_status", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
sys.modules["mate_status"] = mod
spec.loader.exec_module(mod)
out = mod.read_file(json.load(open(sys.argv[2])))
print(out.get("state") if "error" not in out else "error: " + out["error"])
PY
}

# is <home> <state> <why>: the file says <state>, and so does the Bridge's reader.
is() {
  local got
  [ -f "$1/state/bridge-status.json" ] || fail "$3: no status file written"
  got=$(field "$1" 'd["start"]["state"]')
  assert_equals "$2" "$got" "$3: the file says $got, not $2"
  if [ -n "$RIPPLEZ" ]; then
    got=$(reader_state "$1") || fail "$3: the Bridge's reader raised"
    assert_equals "$2" "$got" "$3: the Bridge's reader says $got, not $2"
    READ_BY_BRIDGE=$((READ_BY_BRIDGE + 1))
  fi
}

T0=$(date +%s)

# ---------------------------------------------------------------- cases

test_no_session_starting_then_down_at_five_minutes() {
  local home pid
  home=$(new_home nosession)
  tick "$home" "$T0"
  is "$home" starting "no session at first"
  assert_equals None "$(field "$home" 'd["conversation"]')" "no session has a conversation"
  tick "$home" $((T0 + 299))
  is "$home" starting "no session at 4:59"
  tick "$home" $((T0 + 300))
  is "$home" down "no session at 5:00"
  assert_contains "$(field "$home" 'd["start"]["reason"]')" "nothing starts main by itself" "main's down reason"
  assert_contains "$(field "$home" 'd["start"]["reason"]')" "cd $home && bin/fm-claude-main.sh" "main's down reason gives the line to type"
  assert_equals main "$(field "$home" 'd["mate"]')" "main's home is mate main"
  pid=$(session "$home")
  tick "$home" $((T0 + 400))
  is "$home" working "a session that can receive"
  assert_equals can_receive "$(field "$home" 'd["ready"]')" "ready's word"
  assert_not_equals None "$(field "$home" 'd["conversation"]')" "a session has a conversation"
  stop_session "$pid"
  tick "$home" $((T0 + 500))
  is "$home" starting "a session that ended starts the five minutes again"
  cleanup_pids
  pass "no session is starting for five minutes, then down; main's reason gives the line to type"
}

test_live_session_not_ready_then_not_listening_at_five_minutes() {
  local home pid
  home=$(new_home deafsession)
  pid=$(session "$home")
  turn_ended "$home" "$pid"
  deaf "$home"
  tick "$home" "$T0"
  is "$home" starting "a live session not can_receive at first"
  assert_equals cannot_receive "$(field "$home" 'd["ready"]')" "ready says cannot_receive"
  tick "$home" $((T0 + 299))
  is "$home" starting "at 4:59"
  tick "$home" $((T0 + 300))
  is "$home" not-listening "at 5:00"
  assert_contains "$(field "$home" 'd["start"]["reason"]')" "watcher has not checked in" "the not-listening reason"
  hear "$home"
  tick "$home" $((T0 + 360))
  is "$home" working "it hears again"
  deaf "$home"
  tick "$home" $((T0 + 420))
  is "$home" not-listening "a session seen working that stops hearing is not starting"
  cleanup_pids
  pass "a live session not can_receive is starting for five minutes, then not-listening"
}

test_session_replaced_after_four_minutes_gets_its_own_five() {
  local home a b
  home=$(new_home replaced)
  a=$(session "$home")
  turn_ended "$home" "$a"
  deaf "$home"
  tick "$home" "$T0"
  is "$home" starting "the first session"
  stop_session "$a"
  b=$(session "$home")
  turn_ended "$home" "$b"
  deaf "$home"
  tick "$home" $((T0 + 240))
  is "$home" starting "the replacement at 4:00"
  tick "$home" $((T0 + 360))
  is "$home" starting "the replacement at 6:00, two minutes into its own clock"
  tick "$home" $((T0 + 539))
  is "$home" starting "the replacement at 4:59 of its own"
  tick "$home" $((T0 + 540))
  is "$home" not-listening "the replacement at 5:00 of its own"
  cleanup_pids
  pass "a session replaced after four minutes is counted from its own first reading"
}

test_first_turn_of_12_minutes_stays_starting_and_31_does_not() {
  local home pid
  home=$(new_home firstturn)
  pid=$(session "$home")
  deaf "$home"
  tick "$home" "$T0"
  is "$home" starting "a first turn at its start"
  tick "$home" $((T0 + 720))
  is "$home" starting "a first turn at 12 minutes"
  tick "$home" $((T0 + 1799))
  is "$home" starting "a first turn at 29:59"
  tick "$home" $((T0 + 1860))
  is "$home" not-listening "a first turn at 31 minutes"
  # The same session at 12 minutes once its first turn has ended is not starting.
  home=$(new_home turnended)
  pid=$(session "$home")
  deaf "$home"
  tick "$home" "$T0"
  turn_ended "$home" "$pid"
  tick "$home" $((T0 + 720))
  is "$home" not-listening "a session past its first turn at 12 minutes"
  cleanup_pids
  pass "a first turn of 12 minutes stays starting and one of 31 does not"
}

test_lock_gone_at_first_read_and_back_at_second_writes_nothing() {
  local home pid
  home=$(new_home lockback)
  # A session that has not yet written the lock: started, then its lock moved aside.
  pid=$(session "$home")
  mv "$home/state/.lock" "$home/take-lock"
  # ready runs between the two reads of the owner, and the session takes the lock then.
  printf 'take-lock\n' >"$home/ready-mode"
  tick "$home" "$T0"
  assert_absent "$home/state/bridge-status.json" "an owner that changed between the reads wrote a file"
  assert_absent "$home/state/mate-status/readings.log" "an owner that changed between the reads logged a reading"
  rm -f "$home/ready-mode"
  tick "$home" $((T0 + 60))
  is "$home" working "the next pass decides"
  cleanup_pids
  pass "the lock gone at the first read and back at the second writes nothing; the next pass decides"
}

test_reused_pid_is_not_a_session() {
  local home pid
  home=$(new_home reused)
  # The lock names a live process that is not a harness: its pid was reused.
  session "$home" notaharness >/dev/null
  tick "$home" "$T0"
  is "$home" starting "a reused pid at first"
  tick "$home" $((T0 + 300))
  is "$home" down "a reused pid is no session"
  assert_equals None "$(field "$home" 'd["conversation"]')" "a reused pid has no conversation"
  cleanup_pids
  # A pid whose process start time differs from the one seen is a new session.
  home=$(new_home newstart)
  pid=$(session "$home")
  turn_ended "$home" "$pid"
  mkdir -p "$home/state/mate-status"
  printf 'pid/%s/Mon Jan  1 00:00:00 2024\t%s\t1\n' "$pid" "$((T0 - 3600))" >"$home/state/mate-status/seen"
  deaf "$home"
  tick "$home" "$T0"
  is "$home" starting "the same pid with a new start time is a new session"
  cleanup_pids
  pass "a reused pid is not a session, and a new process start time is a new session"
}

test_ready_hanging_failing_rubbish_and_another_owner() {
  local home pid mode started took hung
  for mode in hang fail rubbish; do
    home=$(new_home "ready-$mode")
    pid=$(session "$home")
    turn_ended "$home" "$pid"
    printf '%s\n' "$mode" >"$home/ready-mode"
    started=$(date +%s)
    tick "$home" "$T0"
    took=$(( $(date +%s) - started ))
    [ "$took" -lt 25 ] || fail "ready $mode: the pass took ${took}s"
    is "$home" starting "ready $mode at first"
    assert_equals None "$(field "$home" 'd["ready"]')" "ready $mode: no word"
    tick "$home" $((T0 + 300))
    is "$home" not-listening "ready $mode at 5:00"
    assert_contains "$(field "$home" 'd["start"]["reason"]')" "fm-inbox.sh ready could not be read" "ready $mode: the reason"
    if [ "$mode" = hang ]; then
      while read -r hung; do
        ! kill -0 "$hung" 2>/dev/null || fail "a hung ready ($hung) outlived its pass"
      done <"$home/ready-hung"
    fi
    cleanup_pids
  done
  home=$(new_home ready-other)
  session "$home" >/dev/null
  printf 'other\n' >"$home/ready-mode"
  tick "$home" "$T0"
  assert_absent "$home/state/bridge-status.json" "ready naming another owner wrote a file"
  cleanup_pids
  pass "ready hanging, failing or printing rubbish is not read; naming another owner writes nothing"
}

test_hung_pass_while_a_session_takes_its_lock_and_a_note_is_delivered() {
  local home tickpid i hung newpid started
  home=$(new_home hungpass)
  : >"$W/hang-git"
  rm -f "$W/git-hung"
  started=$(date +%s)
  env FM_HOME="$home" FM_MATE_STATUS_NOW="$T0" FM_MATE_STATUS_PASS_SECONDS=6 PATH="$TEST_PATH" \
    "$home/bin/fm-mate-status.sh" tick 2>>"$W/tick.err" &
  tickpid=$!
  for i in $(seq 1 100); do [ -s "$W/git-hung" ] && break; sleep 0.1; done
  [ -s "$W/git-hung" ] || fail "the pass never reached its hung step"
  # While the pass hangs: the session's claim lock and the lock itself are
  # free to take, and a note is delivered.
  bash -c '. "$1/bin/fm-wake-lib.sh" && fm_lock_try_acquire "$2" && fm_lock_release "$2"' \
    _ "$ROOT" "$home/state/.lock.acquire" || fail "the session's claim lock was not free during a hung pass"
  newpid=$(session "$home")
  env FM_HOME="$home" "$ROOT/bin/fm-inbox.sh" note "delivered during a hung pass" >/dev/null \
    || fail "a note could not be delivered during a hung pass"
  ls "$home/state/inbox/"*.note >/dev/null 2>&1 || fail "the note is not in the inbox"
  kill -0 "$tickpid" 2>/dev/null || fail "the pass ended before the lock and the note were taken"
  wait "$tickpid"
  [ $(( $(date +%s) - started )) -le 12 ] || fail "the hung pass outlived its deadline"
  while read -r hung; do
    ! kill -0 "$hung" 2>/dev/null || fail "a step the hung pass started ($hung) outlived it"
  done <"$W/git-hung"
  assert_equals "$newpid" "$(cat "$home/state/.lock")" "the session's lock was changed by the pass"
  rm -f "$W/hang-git"
  tick "$home" $((T0 + 60))
  is "$home" working "the next pass after a hung one"
  cleanup_pids
  pass "a hung pass blocks neither a session taking its lock nor a note, and ends at its deadline with all it started"
}

test_two_passes_at_once() {
  local home first started took
  home=$(new_home twopasses)
  : >"$W/hang-git"
  rm -f "$W/git-hung"
  env FM_HOME="$home" FM_MATE_STATUS_NOW="$T0" FM_MATE_STATUS_PASS_SECONDS=6 PATH="$TEST_PATH" \
    "$home/bin/fm-mate-status.sh" tick 2>>"$W/tick.err" &
  first=$!
  for _ in $(seq 1 100); do [ -s "$W/git-hung" ] && break; sleep 0.1; done
  [ -s "$W/git-hung" ] || fail "the first pass never reached its hung step"
  rm -f "$W/hang-git"
  started=$(date +%s)
  tick "$home" "$T0"
  took=$(( $(date +%s) - started ))
  [ "$took" -le 2 ] || fail "a second pass waited ${took}s for the first"
  assert_absent "$home/state/bridge-status.json" "a second pass ran beside the first"
  wait "$first"
  tick "$home" $((T0 + 60))
  is "$home" starting "a pass after the first was stopped"
  pass "a second pass at once exits at once; the lock of a stopped pass is taken over"
}

test_read_only_state() {
  local home out
  home=$(new_home readonly)
  chmod 555 "$home/state"
  out=$(ms "$home" "$T0" tick 2>&1) || fail "a pass over a read-only state/ exited non-zero"
  chmod 755 "$home/state"
  assert_absent "$home/state/bridge-status.json" "a read-only state/ got a file"
  assert_equals 1 "$(printf '%s\n' "$out" | grep -c 'nothing written')" "one line says nothing was written: $out"
  # state/mate-status already there, state/ read-only: the file cannot be written.
  mkdir -p "$home/state/mate-status"
  chmod 555 "$home/state"
  out=$(ms "$home" "$T0" tick 2>&1) || fail "a pass over a read-only state/ exited non-zero"
  chmod 755 "$home/state"
  assert_absent "$home/state/bridge-status.json" "a read-only state/ got a file"
  assert_equals 1 "$(printf '%s\n' "$out" | grep -c 'nothing written')" "one line says nothing was written: $out"
  pass "a read-only state/ writes nothing, exits 0 and says so in one line"
}

test_second_mate_down_reasons() {
  local main mate reason
  main=$(new_home mainhome)
  mate=$(new_home rzhome zz767rz "$main")
  printf 'kind=secondmate\nhome=%s\n' "$mate" >"$main/state/zz767rz.meta"
  tick "$mate" "$T0"
  tick "$mate" $((T0 + 300))
  is "$mate" down "a second mate with no session"
  assert_equals zz767rz "$(field "$mate" 'd["mate"]')" "a second mate's id"
  assert_contains "$(field "$mate" 'd["start"]["reason"]')" "main is starting it again" "while main's watcher tries"
  printf '%s\tdead\n' "$((T0 - 100))" >"$main/state/.secondmate-relaunch-bound-zz767rz"
  tick "$mate" $((T0 + 360))
  is "$mate" down "after main stopped trying"
  reason=$(field "$mate" 'd["start"]["reason"]')
  assert_contains "$reason" "main stopped trying to start it again at $(date -u -r "$((T0 - 100))" +%Y-%m-%dT%H:%M:%SZ)" "when main stopped"
  assert_contains "$reason" "its window was dead" "why main stopped"
  rm -f "$main/state/.secondmate-relaunch-bound-zz767rz" "$main/state/zz767rz.meta"
  tick "$mate" $((T0 + 420))
  is "$mate" down "with no record in main"
  assert_contains "$(field "$mate" 'd["start"]["reason"]')" "main has no record of this mate" "no record"
  pass "a second mate down says whether main is still starting it, or that it stopped and why"
}

test_away_mode_is_not_a_fault() {
  local home pid
  home=$(new_home away)
  pid=$(session "$home")
  turn_ended "$home" "$pid"
  deaf "$home"
  printf 'quiet\n' >"$home/state/.afk"
  tick "$home" "$T0"
  tick "$home" $((T0 + 600))
  is "$home" working "a deaf session in quiet mode"
  assert_equals "away=1" "$(tail -n 1 "$home/state/mate-status/readings.log" | cut -f5)" "the log marks away mode"
  cleanup_pids
  pass "away mode is not a fault, and the log marks it"
}

test_conversation_began_at() {
  local home pid
  home=$(new_home conversation)
  pid=$(session "$home")
  printf 'abc-123\n' >"$home/state/.lock-session"
  fm_touch_epoch "$((T0 - 120))" "$home/state/.lock-session"
  printf 'lock=%s\nsession=abc-123\n' "$pid" >"$home/state/.main-presented-session"
  tick "$home" "$T0"
  is "$home" working "a session with a conversation"
  assert_equals "$(date -u -r "$((T0 - 120))" +%Y-%m-%dT%H:%M:%SZ)" "$(field "$home" 'd["conversation"]["began_at"]')" "began_at"
  assert_equals None "$(field "$home" 'd["conversation"]["read_page"]')" "read_page is not known"
  printf 'lock=%s\nsession=other\n' "$pid" >"$home/state/.main-presented-session"
  tick "$home" $((T0 + 60))
  assert_equals None "$(field "$home" 'd["conversation"]["began_at"]')" "began_at of another conversation"
  cleanup_pids
  pass "the conversation's start is read only for the same lock and conversation"
}

test_readings_log_keeps_two_days() {
  local home head log
  home=$(new_home readings)
  mkdir -p "$home/state/mate-status"
  log="$home/state/mate-status/readings.log"
  {
    printf '%s\tworking\tnone\t-\taway=0\tready=-\n' "$((T0 - 172801))"
    printf '%s\tworking\tnone\t-\taway=0\tready=-\n' "$((T0 - 172800))"
    printf '%s\tworking\tnone\t-\taway=0\tready=-\n' "$((T0 - 10))"
    printf '%s\tworking\tnone\t-' "$((T0 - 5))"
  } >"$log"
  tick "$home" "$T0"
  head=$(git -C "$home" rev-parse HEAD)
  assert_equals 3 "$(wc -l <"$log" | tr -d ' ')" "the log after one pass: $(cat "$log")"
  assert_equals "$((T0 - 172800))" "$(head -n 1 "$log" | cut -f1)" "a line two days old is kept, one older dropped"
  assert_equals "$T0	starting	none	$head	away=0	ready=cannot_receive" "$(tail -n 1 "$log")" "the new line"
  pass "the readings log keeps two days, with the commit, and drops lines that are not whole"
}

test_look_writes_nothing() {
  local home out
  home=$(new_home look)
  session "$home" >/dev/null
  out=$(ms "$home" "$T0" look "$home") || fail "look failed"
  assert_contains "$out" "state=working" "look's reading"
  assert_contains "$out" "commit=$(git -C "$home" rev-parse HEAD)" "look's commit"
  assert_absent "$home/state/bridge-status.json" "look wrote the status file"
  assert_absent "$home/state/mate-status" "look wrote records"
  cleanup_pids
  pass "look prints one reading and writes nothing"
}

test_install_show_and_remove() {
  local main home plist out
  main=$(new_home installmain)
  home=$(new_home installed zz767job "$main")
  plist="$W/agents/com.firstmate.zz767job.status.plist"
  : >"$W/launchctl.log"
  out=$(ms "$home" "$T0" install "$home" --dir "$W/agents") || fail "install failed: $out"
  assert_present "$plist" "install wrote no plist"
  assert_equals "$home/bin/fm-mate-status.sh tick 60 $home True" \
    "$(python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); print(" ".join(d["ProgramArguments"]), d["StartInterval"], d["EnvironmentVariables"]["FM_HOME"], d["RunAtLoad"])' "$plist")" \
    "the job runs the home's own copy every minute"
  assert_grep "bootstrap gui/$(id -u) $plist" "$W/launchctl.log" "install loaded the job"
  out=$(ms "$home" "$T0" show "$home" --dir "$W/agents")
  assert_contains "$out" "runs: $home/bin/fm-mate-status.sh" "show names the program"
  assert_contains "$out" "plist: $plist" "show names the plist"
  assert_contains "$out" "launchd: loaded" "show says it is loaded"
  tick "$home" "$T0"
  out=$(ms "$home" "$T0" show "$home" --dir "$W/agents")
  assert_contains "$out" "last reading: starting" "show gives the last reading"
  # A bootout that fails keeps the plist.
  : >"$W/launchd-refuse"
  ms "$home" "$T0" remove "$home" --dir "$W/agents" 2>/dev/null && fail "remove succeeded with bootout refused"
  assert_present "$plist" "a refused bootout removed the plist"
  rm -f "$W/launchd-refuse"
  out=$(ms "$home" "$T0" remove "$home" --dir "$W/agents") || fail "remove failed: $out"
  assert_absent "$plist" "remove left the plist"
  assert_absent "$W/launchd/com.firstmate.zz767job.status" "remove left the job loaded"
  assert_absent "$home/state/bridge-status.json" "remove left the status file"
  assert_present "$home/state/mate-status/readings.log" "remove dropped the readings log"
  pass "install writes and loads the home's job, show prints it, remove unloads it and leaves the home as before"
}

fm_test_run \
  test_no_session_starting_then_down_at_five_minutes \
  test_live_session_not_ready_then_not_listening_at_five_minutes \
  test_session_replaced_after_four_minutes_gets_its_own_five \
  test_first_turn_of_12_minutes_stays_starting_and_31_does_not \
  test_lock_gone_at_first_read_and_back_at_second_writes_nothing \
  test_reused_pid_is_not_a_session \
  test_ready_hanging_failing_rubbish_and_another_owner \
  test_hung_pass_while_a_session_takes_its_lock_and_a_note_is_delivered \
  test_two_passes_at_once \
  test_read_only_state \
  test_second_mate_down_reasons \
  test_away_mode_is_not_a_fault \
  test_conversation_began_at \
  test_readings_log_keeps_two_days \
  test_look_writes_nothing \
  test_install_show_and_remove
if [ -n "$RIPPLEZ" ]; then
  printf '# the Bridge reader read %s status files with the state meant\n' "$READ_BY_BRIDGE"
else
  printf '# FM_TEST_RIPPLEZ unset: the Bridge reader check did not run\n'
fi
