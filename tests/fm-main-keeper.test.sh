#!/usr/bin/env bash
# tests/fm-main-keeper.test.sh - the main keeper (bin/fm-main-keeper.sh): main
# started again when it is gone, and only then, and the Bridge status file.
#
# Every case runs the real keeper directly against scratch homes, a private Rex
# server (tests/rex-test-safety.sh, its own socket and state), and a stand-in
# `claude` first on PATH whose process name is claude, so the real session lock
# and the real session start see a verified harness. Nothing here touches a
# live home, the user's Rex server, launchd, or a process this test did not
# start. Covered:
#   - killed, main is back once, and a wake queued before the kill is handled;
#     its first prompt is operational input, never the captain's
#   - a start by hand at the same moment leaves one session and one window;
#     a window whose processes cannot be read, or read as none, is no proof
#     another start won;
#     a session taking the lock while a pass decides is neither closed nor
#     doubled
#   - a lock whose pid now names another process incarnation is not main
#   - a restored window holding only a shell is not taken for main; one with
#     something else running in it stops the start
#   - Rex's server stopped is started again
#   - the pass lock is never taken from a live holder, and a hanging pass
#     ends at its bound
#   - main alive and busy for an hour: nothing is started or typed
#   - Claude failing before its session starts is a failed start
#   - three failures in an hour, and six in a day, stop it as down with the
#     reason; the hour or the day passing, and a note from the Bridge (sent
#     any time after main went down), end that
#   - the conversation is read only from a sound start-page record
#   - a damaged start log is ignored and dropped by the next write
#   - stop on purpose ends main and holds it; resume ends that
#   - install and unload write and remove the plist and call launchctl once each
#   - each status file written passes the Bridge's reader (ripplez
#     plane/work/mate_status.py) when FM_TEST_RIPPLEZ names a private ripplez
#     clone; a local second mate gets its own file
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/rex-test-safety.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-test-safety.sh"

command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

# A clean environment: nothing of the session running this test leaks into the
# private server or the stand-in.
for v in $(env | sed -n 's/^\(CLAUDE[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE \
  FM_TASK_ID FM_TASK_INBOX FM_SUPERVISION_MODEL FM_CLAUDE_ACCOUNT TMUX TMUX_PANE

KEEPER="$ROOT/bin/fm-main-keeper.sh"
trap rex_test_cleanup EXIT
rc=0
rex_test_prepare || rc=$?
[ "$rc" -eq 0 ] || { [ "$rc" -eq 1 ] && exit 0; exit 1; }
W=$REX_TEST_WORK

# A wrapper in front of the safety guard: `server start` restarts this run's own
# private server (the guard refuses every server command), and everything else
# goes through the guard.
mkdir -p "$W/rexbin"
cat >"$W/rexbin/rex" <<SH
#!/usr/bin/env bash
while [ -e "$W/hang-rex" ]; do sleep 0.2; done
case " \$* " in
  *" block call "*" process "*)
    [ ! -e "$W/fail-process-read" ] || { echo "error: test: process read refused" >&2; exit 1; }
    # A read that succeeds with an empty process view.
    [ ! -e "$W/empty-process-read" ] || { printf '{"foreground": null, "ancestors": []}\n'; exit 0; }
    # Whether main's claim lock (the keeper's fence) is held at each read.
    if probe=\$(cat "$W/fence-probe" 2>/dev/null); then
      if [ -d "\$probe/state/.lock.acquire" ]; then echo fenced; else echo open; fi >>"$W/fence-probe.log"
    fi
    # One read ends a named process first, as if it exited at that moment.
    if victim=\$(cat "$W/kill-on-read" 2>/dev/null) && rm -f "$W/kill-on-read"; then
      kill "\$victim" 2>/dev/null
      while kill -0 "\$victim" 2>/dev/null; do sleep 0.1; done
    fi
    # One read of a window's processes lets a waiting stand-in take its lock
    # first, and returns once the lock names it.
    if race=\$(cat "$W/race-on-read" 2>/dev/null) && rm -f "$W/race-on-read"; then
      : >"\$race/go"
      for _ in \$(seq 1 150); do
        [ -s "\$race/state/.lock" ] && break
        sleep 0.1
      done
    fi ;;
esac
case " \$* " in
  *" session.view "*)
    # A session view that answers, with exit 0, something other than a sound
    # view: cut short, empty, HTML, or JSON with no windows list.
    if [ -f "$W/view-reply" ]; then cat "$W/view-reply"; exit 0; fi ;;
esac
case " \$* " in
  *" window new "*)
    # A launch that hangs before Rex sees it, or whose answer is lost after
    # Rex opened the window.
    while [ -e "$W/hang-launch" ]; do sleep 0.2; done
    # Once, Rex opens the window and answers, and then the named folder
    # refuses the keeper's next write of its launch record.
    if blockdir=\$(cat "$W/block-pending-write" 2>/dev/null) && rm -f "$W/block-pending-write"; then
      rc=0
      "$W/guard/rex" "\$@" || rc=\$?
      mkdir -p "\$blockdir/.pending.tmp"
      exit "\$rc"
    fi
    if [ -e "$W/lose-launch-reply" ]; then
      "$W/guard/rex" "\$@" >/dev/null 2>&1
      exit 1
    fi ;;
esac
case " \$* " in
  *" server start "*)
    "$REX_TEST_REAL" --autostart=false server run --listen "$REX_TEST_ENDPOINT" \
      --state-dir "$W/server-state" --config "$W/rex-config.lua" --exit-empty \
      >>"$W/server.log" 2>&1 </dev/null &
    printf '%s\n' "\$!" >>"$W/restarted-pids"
    for _ in \$(seq 1 100); do
      "$REX_TEST_REAL" --autostart=false -S "$REX_TEST_ENDPOINT" api call server.status >/dev/null 2>&1 && exit 0
      sleep 0.1
    done
    exit 1 ;;
esac
exec "$W/guard/rex" "\$@"
SH
chmod +x "$W/rexbin/rex"
export REX_BIN_DIR="$W/rexbin"
stop_restarted_servers() {
  local pid
  [ -f "$W/restarted-pids" ] || return 0
  while read -r pid; do kill "$pid" 2>/dev/null || true; done <"$W/restarted-pids"
  rm -f "$W/restarted-pids"
}
trap 'stop_restarted_servers; kill_standins; sleep 2; rex_test_cleanup' EXIT

# The stand-in claude: an interpreter whose own name is claude runs the script,
# so ps names the process claude, as the session lock requires.
mkdir -p "$W/interp" "$W/standin"
ln -s /bin/bash "$W/interp/claude"
cat >"$W/standin/claude" <<SH
#!$W/interp/claude
# Stand-in for claude. Modes (\$FM_HOME/standin-mode): run, exit, slow, deaf,
# late (waits for \$FM_HOME/go before its session starts).
for v in \$(env | sed -n 's/^\\(CLAUDE[A-Z_]*\\)=.*/\\1/p'); do unset "\$v"; done
mode=\$(cat "\$FM_HOME/standin-mode" 2>/dev/null || echo run)
last=
for a in "\$@"; do last=\$a; done
[ "\$last" = by-hand ] && [ "\$mode" = slow ] && mode=run
printf '%s %s\n' "\$\$" "\$last" >>"\$FM_HOME/standin.log"
case "\$mode" in
  exit) exit 1 ;;
  slow) sleep 4 ;;
  late) while [ ! -e "\$FM_HOME/go" ]; do sleep 0.2; done ;;
esac
"\$FM_HOME/bin/fm-session-start.sh" --source startup >"\$FM_HOME/standin.digest.\$\$" 2>&1
FM_STATE_OVERRIDE="\$FM_HOME/state" "\$FM_HOME/bin/fm-wake-drain.sh" >"\$FM_HOME/standin.drain.\$\$" 2>"\$FM_HOME/standin.drain-err.\$\$"
seq=\$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \\([0-9][0-9]*\\) --recovery-generation .*\$/\\1/p' "\$FM_HOME/standin.drain-err.\$\$")
gen=\$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \\([A-Za-z0-9._-][A-Za-z0-9._-]*\\)\$/\\1/p' "\$FM_HOME/standin.drain-err.\$\$")
if [ -n "\$seq" ] && [ -n "\$gen" ]; then
  FM_STATE_OVERRIDE="\$FM_HOME/state" "\$FM_HOME/bin/fm-wake-drain.sh" --ack-through "\$seq" --recovery-generation "\$gen" >/dev/null 2>&1
fi
trap 'exit 0' TERM
while :; do
  [ "\$mode" = deaf ] || touch "\$FM_HOME/state/.last-watcher-beat"
  sleep 1
done
SH
chmod +x "$W/standin/claude"

# A stand-in find: inside a keeper pass, while $W/hang-find exists, a walk of
# the operational inbox (its clean-up of old records) hangs.
cat >"$W/standin/find" <<SH
#!/bin/bash
if [ "\${FM_KEEPER_IN_PASS:-}" = 1 ]; then
  case " \$* " in
    *operational-inbox*)
      : >"$W/find-hung"
      while [ -e "$W/hang-find" ]; do sleep 0.2; done ;;
  esac
fi
exec /usr/bin/find "\$@"
SH
chmod +x "$W/standin/find"

PYTHON_DIR=$(dirname "$(command -v python3)")
JQ_DIR=$(dirname "$(command -v jq)")
GIT_DIR_BIN=$(dirname "$(command -v git)")
TEST_PATH="$W/standin:/usr/bin:/bin:/usr/sbin:/sbin:$PYTHON_DIR:$JQ_DIR:$GIT_DIR_BIN"

# new_home <name> [lead] [secondmate-id]: a firstmate root that is its own home,
# with a Bridge chat named (an address nothing answers) and, for main, a Rex
# session of this test recorded as main's last endpoint. Prints the home.
new_home() {
  local name=$1 lead=${2:-main} mate=${3:-} home pair sid bid
  home="$W/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  git init -q -b main "$home"
  git -C "$home" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q --allow-empty -m init
  : >"$home/AGENTS.md"
  ln -s "$ROOT/bin" "$home/bin"
  printf 'url=http://127.0.0.1:1\nlead=%s\n' "$lead" >"$home/config/bridge-chat"
  if [ -n "$mate" ]; then
    printf '%s\n' "$mate" >"$home/.fm-secondmate-home"
  else
    pair=$(FM_HOME="$home" FM_ROOT="$home" rex_test_new_session "$name") || fail "could not create the test Rex session"
    read -r sid bid <<<"$pair"
    mkdir -p "$home/state/supervisor-clear"
    printf 'backend=rex\ntarget=%s\nharness=claude\nworktree=%s\naccount=ordinary\nrecorded_at=%s\n' \
      "$(fm_backend_rex_target "$sid" "$bid")" "$home" "$(date +%s)" >"$home/state/supervisor-clear/main.endpoint"
    printf '%s\n' "$sid" >"$home/.rex-session"
  fi
  printf '%s\n' "$home"
}

keeper() {  # <home> <args...>
  local home=$1
  shift
  env FM_HOME="$home" FM_ROOT_OVERRIDE="$home" PATH="$TEST_PATH" \
    FM_KEEPER_START_SECONDS="${START_SECONDS:-300}" FM_KEEPER_SHORT_SECONDS="${SHORT_SECONDS:-600}" \
    FM_KEEPER_STOP_SECONDS=15 "$KEEPER" "$@"
}

block_is_shell() { [ "$(fm_backend_rex_agent_state "$1")" = dead ]; }
lock_pid() { cat "$1/state/.lock" 2>/dev/null; }
lock_live() {  # <home>: the lock is held by a live stand-in
  local pid
  pid=$(lock_pid "$1")
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && grep -q "^$pid " "$1/standin.log" 2>/dev/null
}
lock_gone() { ! lock_live "$1"; }
events() {  # <home> <event>: how many times the keeper logged <event>
  [ -f "$1/state/main-keeper/starts.log" ] || { printf '0'; return 0; }
  awk -v e="$2" '$2 == e { n++ } END { print n + 0 }' "$1/state/main-keeper/starts.log"
}
status_field() {  # <home> <python expression on d>
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1/state/bridge-status.json" "$2"
}
main_blocks() {  # <home>: blocks labeled as main in its Rex session
  local sid name
  sid=$(cat "$1/.rex-session")
  name=$(FM_HOME="$1" FM_ROOT="$1" bash -c '. "$0/bin/fm-backend-hometag-lib.sh"; printf "fm-%s-firstmate" "$(fm_backend_hometag)"' "$ROOT")
  rex_test_cli api call -s "$sid" session.view | jq -r --arg n "$name" '[(.windows // [])[]?.layers[]?.blocks[]? | select(.label == $n)] | length'
}
launch_windows() {  # <home>: windows in its Rex session labeled firstmate or firstmate-k<launch>
  rex_test_cli api call -s "$(cat "$1/.rex-session")" session.view \
    | jq -r '[(.windows // [])[]? | select((.label // "") | test("^firstmate(-k[0-9]+)?$"))] | length'
}
kill_standins() {
  local f pid
  for f in "$W"/*/standin.log; do
    [ -f "$f" ] || continue
    while read -r pid _; do kill "$pid" 2>/dev/null || true; done <"$f"
  done
}

# settle <home>: passes until main reads as working, or about 20 seconds.
settle() {
  local i
  for i in $(seq 1 20); do
    keeper "$1" tick || fail "a keeper pass failed"
    [ "$(status_field "$1" 'd["start"]["state"]')" != working ] || return 0
    sleep 1
  done
}

# start_and_settle <home>: one pass starts main; once its session holds the
# lock, the next pass records the start as a success.
start_and_settle() {
  local home=$1
  keeper "$home" tick || fail "a keeper pass failed"
  [ -f "$home/state/main-keeper/pending" ] || fail "the keeper did not start main: $(tail -n 3 "$home/state/main-keeper/starts.log" 2>/dev/null)"
  rex_test_wait_for 150 lock_live "$home" || fail "the started stand-in never took main's lock"
  settle "$home"
  [ "$(status_field "$home" 'd["start"]["state"]')" = working ] \
    || fail "main did not read as working once its session took the lock: $(cat "$home/state/bridge-status.json"; FM_HOME="$home" PATH="$TEST_PATH" "$home/bin/fm-inbox.sh" ready; tail -n 5 "$home/state/main-keeper/starts.log")"
}

# ---------------------------------------------------------------- the Bridge's reader

RIPPLEZ=${FM_TEST_RIPPLEZ:-}
check_with_reader() {  # <home> <expected state>
  local out
  [ -n "$RIPPLEZ" ] || return 0
  out=$(python3 -I - "$RIPPLEZ/ripplez/plane/work/mate_status.py" "$1/state/bridge-status.json" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("mate_status", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
sys.modules["mate_status"] = mod
spec.loader.exec_module(mod)
print(json.dumps(mod.read_file(json.load(open(sys.argv[2]))), default=str))
PY
  ) || fail "the Bridge's reader raised on $1/state/bridge-status.json"
  assert_not_contains "$out" '"error"' "the Bridge's reader refused the file ($2): $out"
  assert_contains "$out" "\"$2\"" "the Bridge's reader did not read state $2: $out"
  READER_CHECKED="$READER_CHECKED $2"
}
READER_CHECKED=

# ---------------------------------------------------------------- cases

test_killed_main_is_back_once_and_handles_a_queued_wake() {
  local home first second prompt key=queued-before-kill
  home=$(new_home killed)
  start_and_settle "$home"
  check_with_reader "$home" working
  assert_equals 1 "$(main_blocks "$home")" "one window should be labeled as main"
  first=$(lock_pid "$home")
  # Its first prompt is Firstmate's operational input, never text the captain
  # typed: the doorbell names a record in this home's operational inbox.
  prompt=$(sed -n "s/^$first //p" "$home/standin.log")
  assert_equals session-start "$(printf '%s' "$prompt" | FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-operational-input.sh" doorbell-kind)" \
    "the keeper's first prompt is not operational input: $prompt"
  status_field "$home" 'd["conversation"]["began_at"] is not None' | grep -qx True \
    || fail "a working main's conversation did not give when it began"
  append_wake "$home/state" check "$key" "$key"
  kill "$first"
  rex_test_wait_for 100 lock_gone "$home" || fail "the killed stand-in still holds the lock"
  # Rex's server ending too: the keeper starts it again.
  rex_test_stop_server
  keeper "$home" tick || fail "a keeper pass failed"
  assert_equals 1 "$(events "$home" short)" "a session ending minutes after its start was not a short start"
  [ -s "$W/restarted-pids" ] || fail "the keeper did not start Rex's server again"
  rex_test_wait_for 150 lock_live "$home" || fail "main was not started again after it was killed"
  second=$(lock_pid "$home")
  assert_not_equals "$first" "$second" "the lock still names the killed session"
  settle "$home"
  keeper "$home" tick
  assert_equals 2 "$(events "$home" started)" "main was not started exactly once after the kill"
  assert_equals 1 "$(events "$home" short)" "the short start was counted more than once"
  assert_equals 1 "$(main_blocks "$home")" "one window should be labeled as main after the restart"
  rex_test_wait_for 150 grep -qs "$key" "$home/standin.drain.$second" \
    || fail "the new session did not handle the wake queued before the kill"
  assert_not_contains "$(cat "$home/standin.drain.$first" 2>/dev/null)" "$key" "the killed session had already seen the wake"
  pass "killed, main is back once (Rex's server too) and handles the wake queued before the kill"
}

test_the_conversation_is_read_only_from_a_sound_record() {
  local home pid rec st soon
  home=$(new_home record)
  start_and_settle "$home"
  pid=$(lock_pid "$home")
  rec="$home/state/start-page.json"
  # The record main's own start wrote names its process, not only its pid.
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["lock_pid"])' "$rec")" = "$pid" ] \
    || fail "main's start did not record its lock pid"
  st=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["lock_start"] or "")' "$rec")
  [ -n "$st" ] || fail "main's start did not record its process start time"
  soon=$(date -u -r $(( $(date +%s) + 30 )) +%Y-%m-%dT%H:%M:%SZ)
  check() {  # <json> <expected began_at> <what>
    printf '%s\n' "$1" >"$rec"
    keeper "$home" tick
    assert_equals "$2" "$(status_field "$home" 'd["conversation"]["began_at"]')" "$3"
  }
  check "{\"v\": 2, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"$st\"}" None "a record of an unknown version was trusted"
  check "{\"v\": true, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"$st\"}" None "a record whose version is true was trusted"
  check "{\"v\": 1, \"began_at\": \"yesterday\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"$st\"}" None "a began_at that is not a time was trusted"
  check "{\"v\": 1, \"began_at\": \"$soon\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"$st\"}" None "a began_at seconds in the future was trusted"
  check "{\"v\": 1, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": \"yes\", \"lock_pid\": \"$pid\", \"lock_start\": \"$st\"}" None "a record naming its owner as a string was trusted"
  check "{\"v\": 1, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": true, \"lock_pid\": $pid}" None "a record without its owner's start time was trusted"
  check "{\"v\": 1, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"Thu Jan  1 00:00:00 2026\"}" None "a record of an earlier process with the same pid was trusted"
  check "{\"v\": 1, \"began_at\": \"2026-01-01T00:00:00Z\", \"read_page\": true, \"lock_pid\": $pid, \"lock_start\": \"$st\"}" 2026-01-01T00:00:00Z "a sound record was not read"
  assert_equals True "$(status_field "$home" 'd["conversation"]["read_page"]')" "a sound record's read was not reported"
  kill "$pid" 2>/dev/null
  rex_test_wait_for 100 lock_gone "$home" || true
  pass "the conversation is reported only from a version 1 record of the same process, with a well-formed start not in the future"
}

test_a_start_by_hand_at_the_same_moment_leaves_one_session() {
  local home hand
  home=$(new_home byhand)
  printf 'slow\n' >"$home/standin-mode"
  keeper "$home" tick
  [ -f "$home/state/main-keeper/pending" ] || fail "the keeper did not start main"
  env FM_HOME="$home" PATH="$TEST_PATH" "$W/standin/claude" by-hand >/dev/null 2>&1 &
  hand=$!
  rex_test_wait_for 150 lock_live "$home" || fail "the start by hand did not take the lock"
  assert_equals "$hand" "$(lock_pid "$home")" "the start by hand should hold the lock"
  sleep 5
  keeper "$home" tick
  assert_equals 1 "$(events "$home" lost-to-other)" "the keeper did not see its start lose to another"
  assert_equals 0 "$(main_blocks "$home")" "the keeper did not close the window it opened"
  kill -0 "$hand" 2>/dev/null || fail "the keeper ended the session started by hand"
  assert_equals "$hand" "$(lock_pid "$home")" "the session started by hand lost the lock"
  keeper "$home" tick
  assert_equals 1 "$(events "$home" started)" "the keeper started main again while the hand-started one was alive"
  kill "$hand" 2>/dev/null
  wait "$hand" 2>/dev/null || true
  pass "a start by hand at the same moment leaves one session and one window"
}

test_an_unreadable_window_is_not_proof_another_start_won() {
  local home hand
  home=$(new_home unreadable)
  printf 'slow\n' >"$home/standin-mode"
  keeper "$home" tick
  [ -f "$home/state/main-keeper/pending" ] || fail "the keeper did not start main"
  env FM_HOME="$home" PATH="$TEST_PATH" "$W/standin/claude" by-hand >/dev/null 2>&1 &
  hand=$!
  rex_test_wait_for 150 lock_live "$home" || fail "the start by hand did not take the lock"
  : >"$W/fail-process-read"
  keeper "$home" tick
  keeper "$home" tick
  rm -f "$W/fail-process-read"
  assert_equals 0 "$(events "$home" lost-to-other)" "a failed read of the keeper's window was taken as proof another start won"
  assert_equals 1 "$(main_blocks "$home")" "the keeper closed its window on a failed read"
  [ -f "$home/state/main-keeper/pending" ] || fail "a failed read discarded the pending start"
  : >"$W/empty-process-read"
  keeper "$home" tick
  rm -f "$W/empty-process-read"
  assert_equals 0 "$(events "$home" lost-to-other)" "an empty process view of the keeper's window was taken as proof another start won"
  assert_equals 1 "$(main_blocks "$home")" "the keeper closed its window on an empty process view"
  [ -f "$home/state/main-keeper/pending" ] || fail "an empty process view discarded the pending start"
  keeper "$home" tick
  assert_equals 1 "$(events "$home" lost-to-other)" "once the window could be read, the lost start was not seen"
  assert_equals 0 "$(main_blocks "$home")" "once the window could be read, the keeper did not close it"
  kill "$hand" 2>/dev/null
  wait "$hand" 2>/dev/null || true
  pass "a window whose processes cannot be read, or read as none, is never taken as proof another start won"
}

test_a_session_taking_the_lock_mid_pass_is_not_closed() {
  local home pid
  home=$(new_home midpass)
  printf 'late\n' >"$home/standin-mode"
  keeper "$home" tick
  [ -f "$home/state/main-keeper/pending" ] || fail "the keeper did not start main"
  # The start has run out of time, and its session takes the lock while the
  # pass is reading its window, after the pass found the lock free.
  printf '%s\n' "$home" >"$W/race-on-read"
  START_SECONDS=0 keeper "$home" tick
  [ ! -e "$W/race-on-read" ] || fail "the pass never read its window"
  rex_test_wait_for 150 lock_live "$home" || fail "the late session never took the lock"
  pid=$(lock_pid "$home")
  START_SECONDS=0 keeper "$home" tick
  assert_equals 0 "$(events "$home" failed)" "a start whose session took the lock mid-pass was counted as failed"
  assert_equals 1 "$(main_blocks "$home")" "the keeper closed a window whose session had just taken the lock"
  kill -0 "$pid" 2>/dev/null || fail "the keeper ended a session that had just taken the lock"
  assert_equals 1 "$(events "$home" started)" "the keeper started a second main"
  pass "a session that takes the lock while a pass is deciding is neither closed nor doubled"
}

test_a_recycled_pid_of_another_harness_is_not_main() {
  local home other
  home=$(new_home recycled)
  # Main's recorded pid now names another harness, started seconds after the
  # lock was written (a fast restart): the file's time proves nothing, and the
  # incarnation recorded with the lock is a different process.
  "$W/interp/claude" -c 'while :; do sleep 1; done' &
  other=$!
  printf '%s\n' "$other" >"$home/state/.lock"
  printf '%s Thu Jan  1 00:00:00 2026\n' "$other" >"$home/state/.lock-incarnation"
  start_and_settle "$home"
  assert_not_equals "$other" "$(lock_pid "$home")" "main's new session did not take the lock from the recycled pid"
  kill -0 "$other" 2>/dev/null || fail "the keeper or main's start ended the unrelated harness"
  kill "$other" 2>/dev/null
  wait "$other" 2>/dev/null || true
  pass "a lock whose pid now names another incarnation, even with a fresh file, reads as gone, and main starts and takes it"
}

test_a_restored_shell_window_is_not_taken_for_main() {
  local home sid out bid name
  home=$(new_home restored)
  sid=$(cat "$home/.rex-session")
  name=$(FM_HOME="$home" FM_ROOT="$home" bash -c '. "$0/bin/fm-backend-hometag-lib.sh"; printf "fm-%s-firstmate" "$(fm_backend_hometag)"' "$ROOT")
  out=$(rex_test_cli window new -s "$sid" firstmate --focus=false --cwd "$W" --json) || fail "could not open a shell window"
  bid=$(printf '%s' "$out" | jq -r '.block_ids[0]')
  rex_test_cli block rename -s "$sid" "$bid" "$name" >/dev/null || fail "could not label the shell window"
  rex_test_wait_for 50 block_is_shell "$(fm_backend_rex_target "$sid" "$bid")" || fail "the labeled shell window never read as a bare shell"
  printf '%s\n' "$home" >"$W/fence-probe"
  : >"$W/fence-probe.log"
  keeper "$home" tick
  rm -f "$W/fence-probe"
  # The window's state is read again, with main's claim lock held, before
  # anything is closed: no session can take the lock between that read and the
  # close.
  assert_equals fenced "$(tail -n 1 "$W/fence-probe.log")" "the shell window was read last without the claim lock held"
  assert_equals 1 "$(events "$home" closed-shell)" "the shell window labeled as main was not closed"
  rex_test_wait_for 150 lock_live "$home" || fail "the started stand-in never took main's lock"
  settle "$home"
  assert_equals 1 "$(main_blocks "$home")" "the shell window was taken for main, or main got no window"
  lock_live "$home" || fail "main is not running after the shell window was cleared"
  pass "a restored window holding only a shell is closed and not taken for main"
}

test_a_labeled_window_running_something_else_stops_the_start() {
  local home sid out bid name
  home=$(new_home occupied)
  sid=$(cat "$home/.rex-session")
  name=$(FM_HOME="$home" FM_ROOT="$home" bash -c '. "$0/bin/fm-backend-hometag-lib.sh"; printf "fm-%s-firstmate" "$(fm_backend_hometag)"' "$ROOT")
  out=$(rex_test_cli window new -s "$sid" firstmate --focus=false --cwd "$W" --shell none --json -- /bin/sleep 300) \
    || fail "could not open a window running sleep"
  bid=$(printf '%s' "$out" | jq -r '.block_ids[0]')
  rex_test_cli block rename -s "$sid" "$bid" "$name" >/dev/null || fail "could not label the sleep window"
  keeper "$home" tick
  assert_equals 0 "$(events "$home" started)" "main was started beside a labeled window running something else"
  assert_equals down "$(status_field "$home" 'd["start"]["state"]')" "a refused start should read as down"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "will not start a second" "the refusal gave no reason"
  check_with_reader "$home" down
  rex_test_cli block close -s "$sid" "$bid" >/dev/null 2>&1 || true
  pass "a window labeled as main with something other than a shell in it stops the start"
}

test_busy_main_is_left_alone() {
  local home pid i before
  home=$(new_home busy)
  start_and_settle "$home"
  pid=$(lock_pid "$home")
  # An hour of passes: the success is an hour old, and the watcher stops beating.
  printf 'at=%s\npid=%s\n' "$(( $(date +%s) - 3600 ))" "$pid" >"$home/state/main-keeper/last-ok"
  before=$(wc -l <"$W/calls")
  touch -t 202001010000 "$home/state/.last-watcher-beat"
  printf 'deaf\n' >"$home/standin-mode"
  kill "$pid"
  rex_test_wait_for 100 lock_gone "$home" || fail "the stand-in did not stop"
  keeper "$home" tick
  rex_test_wait_for 150 lock_live "$home" || fail "main was not started"
  pid=$(lock_pid "$home")
  before=$(wc -l <"$W/calls")
  touch -t 202001010000 "$home/state/.last-watcher-beat"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    START_SECONDS=0 SHORT_SECONDS=0 FM_KEEPER_LISTEN_SECONDS=0 keeper "$home" tick
  done
  assert_equals "$pid" "$(lock_pid "$home")" "a busy main was replaced"
  kill -0 "$pid" 2>/dev/null || fail "a busy main was ended"
  assert_equals 2 "$(events "$home" started)" "a pass started main while it was alive"
  if sed -n "$((before + 1)),\$p" "$W/calls" | grep -Eq $'\t''(send|send-key|do) '; then
    fail "a pass typed into a live main"
  fi
  assert_equals not-listening "$(status_field "$home" 'd["start"]["state"]')" "an alive main whose watcher stopped should read as not listening"
  check_with_reader "$home" not-listening
  pass "main alive and busy for an hour: nothing is started, killed, or typed"
}

test_the_pass_lock_is_never_taken_from_a_live_holder() {
  local home holder started
  home=$(new_home passlock)
  mkdir -p "$home/state/main-keeper"
  # A live holder of the pass lock, twenty minutes old.
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  env STATE="$home/state" FM_HOME="$home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : >"$3"; exec sleep 300' \
    _ "$ROOT" "$home/state/main-keeper/.lock" "$home/held" &
  holder=$!
  rex_test_wait_for 50 test -e "$home/held" || fail "the test could not take the pass lock"
  touch -t "$(date -r $(( $(date +%s) - 1200 )) +%Y%m%d%H%M.%S)" "$home/state/main-keeper/.lock"
  keeper "$home" tick
  assert_equals 0 "$(events "$home" started)" "a pass ran while a live holder had the pass lock"
  [ -e "$home/state/main-keeper/.lock" ] || fail "a pass removed a live holder's pass lock"
  kill "$holder"
  wait "$holder" 2>/dev/null || true
  keeper "$home" tick
  assert_equals 1 "$(events "$home" started)" "once its holder was gone, the pass lock was not reaped"
  rex_test_wait_for 150 lock_live "$home" || fail "main did not start"
  # A pass that hangs ends at its bound and frees the lock for the next.
  kill "$(lock_pid "$home")"
  rex_test_wait_for 100 lock_gone "$home" || fail "the stand-in did not stop"
  : >"$W/hang-rex"
  started=$(date +%s)
  FM_KEEPER_PASS_SECONDS=3 keeper "$home" tick
  rm -f "$W/hang-rex"
  [ $(( $(date +%s) - started )) -lt 15 ] || fail "a hanging pass was not stopped at its bound"
  keeper "$home" tick
  assert_equals 2 "$(events "$home" started)" "the pass after a hanging one did not run"
  pass "the pass lock is never taken from a live holder, and a hanging pass ends at its bound"
}

test_a_lost_start_is_closed_only_while_the_other_owner_holds() {
  local home hand
  home=$(new_home recheck)
  printf 'slow\n' >"$home/standin-mode"
  keeper "$home" tick
  [ -f "$home/state/main-keeper/pending" ] || fail "the keeper did not start main"
  env FM_HOME="$home" PATH="$TEST_PATH" "$W/standin/claude" by-hand >/dev/null 2>&1 &
  hand=$!
  rex_test_wait_for 150 lock_live "$home" || fail "the start by hand did not take the lock"
  # The hand-started session ends right after the pass first reads where it
  # runs, so under the claim lock the owner it saw is gone.
  printf '%s\n' "$hand" >"$W/kill-on-read"
  keeper "$home" tick
  rm -f "$W/kill-on-read"
  wait "$hand" 2>/dev/null || true
  assert_equals 0 "$(events "$home" lost-to-other)" "the keeper closed its window after the owner it saw had gone"
  assert_equals 1 "$(main_blocks "$home")" "the keeper's window was closed although its start could still win"
  rex_test_wait_for 150 lock_live "$home" || fail "the keeper's own start never took the lock"
  settle "$home"
  assert_equals 1 "$(events "$home" ok)" "the keeper's own start was not recorded once its session took the lock"
  assert_equals 1 "$(events "$home" started)" "the keeper started main twice"
  pass "a start that seemed lost is closed only while the other owner still holds the lock"
}

test_the_pass_lock_belongs_to_the_process_doing_the_pass() {
  local home tick holder
  home=$(new_home passowner)
  : >"$W/hang-rex"
  env FM_HOME="$home" FM_ROOT_OVERRIDE="$home" PATH="$TEST_PATH" "$KEEPER" tick &
  tick=$!
  rex_test_wait_for 100 test -s "$home/state/main-keeper/.lock/pid" || fail "the pass never took its lock"
  holder=$(cat "$home/state/main-keeper/.lock/pid")
  assert_not_equals "$tick" "$holder" "the pass lock names the outer tick, not the pass"
  # Only the outer tick ends; the pass it started is still at work.
  kill -KILL "$tick"
  wait "$tick" 2>/dev/null || true
  kill -0 "$holder" 2>/dev/null || fail "the pass ended with its outer tick"
  keeper "$home" tick
  assert_equals "$holder" "$(cat "$home/state/main-keeper/.lock/pid" 2>/dev/null)" "another pass took the lock while the first still ran"
  assert_equals 0 "$(events "$home" started)" "another pass ran while the first still ran"
  rm -f "$W/hang-rex"
  # shellcheck disable=SC2016 # $1 expands in the child shell.
  rex_test_wait_for 300 bash -c '! kill -0 "$1" 2>/dev/null' _ "$holder" || fail "the first pass never finished"
  assert_equals 1 "$(events "$home" started)" "the first pass did not finish its start"
  [ ! -e "$home/state/main-keeper/.lock" ] || fail "the pass did not release its lock"
  rex_test_wait_for 150 lock_live "$home" || fail "main did not start"
  pass "the pass lock belongs to the process doing the pass, so ending the outer tick never lets a second pass in"
}

test_the_claim_lock_is_held_only_briefly_around_a_hanging_launch() {
  local home started held=0
  home=$(new_home hanglaunch)
  : >"$W/hang-launch"
  started=$(date +%s)
  FM_KEEPER_REX_OP_SECONDS=3 FM_KEEPER_LAUNCH_GRACE_SECONDS=0 keeper "$home" tick &
  local tick=$!
  rex_test_wait_for 100 test -d "$home/state/.lock.acquire" || fail "the keeper never took main's claim lock"
  while [ -d "$home/state/.lock.acquire" ]; do
    held=$(( $(date +%s) - started ))
    [ "$held" -lt 30 ] || break
    sleep 0.2
  done
  [ "$held" -lt 12 ] || fail "the claim lock was held ${held}s around a launch that hung, past its bound"
  wait "$tick" 2>/dev/null || true
  rm -f "$W/hang-launch"
  [ -f "$home/state/main-keeper/pending" ] || fail "a launch whose answer never came lost its record"
  assert_equals 0 "$(launch_windows "$home")" "a launch that hung before Rex saw it opened a window"
  # Rex never saw it: the next pass finds no window, counts the failed start,
  # and starts again.
  FM_KEEPER_LAUNCH_GRACE_SECONDS=0 keeper "$home" tick
  assert_equals 1 "$(events "$home" failed)" "a launch Rex never saw was not counted as a failed start"
  assert_equals 2 "$(events "$home" started)" "the keeper did not start again after a launch Rex never saw"
  rex_test_wait_for 150 lock_live "$home" || fail "main did not start after the hung launch"
  pass "main's claim lock is held only for a bounded time around a launch that hangs, and the launch is accounted for"
}

# Nothing unbounded runs under main's claim lock: the clean-up of the
# operational inbox, which walks every old record, hangs here, and a real start
# made meanwhile still gets the claim and the session lock inside its own
# start-up limit; the keeper then sees it and starts nothing.
test_a_hanging_cleanup_never_holds_the_claim_lock() {
  local home tick hand
  home=$(new_home hangclean)
  : >"$W/hang-find"
  rm -f "$W/find-hung"
  keeper "$home" tick &
  tick=$!
  rex_test_wait_for 150 test -e "$W/find-hung" || { rm -f "$W/hang-find"; fail "the keeper never cleaned the operational inbox"; }
  env FM_HOME="$home" PATH="$TEST_PATH" "$W/standin/claude" by-hand >/dev/null 2>&1 &
  hand=$!
  if ! rex_test_wait_for 150 lock_live "$home"; then
    rm -f "$W/hang-find"
    wait "$tick" 2>/dev/null || true
    kill "$hand" 2>/dev/null
    fail "a start made while the clean-up hung did not get main's lock within 30 seconds"
  fi
  [ -e "$W/hang-find" ] || fail "the clean-up stopped hanging before the start was checked"
  assert_equals "$hand" "$(lock_pid "$home")" "the start by hand should hold the lock"
  rm -f "$W/hang-find"
  wait "$tick" 2>/dev/null || true
  assert_equals 0 "$(events "$home" started)" "the keeper started main beside a live session"
  assert_equals 0 "$(launch_windows "$home")" "the keeper opened a window beside a live session"
  kill "$hand" 2>/dev/null
  wait "$hand" 2>/dev/null || true
  pass "a hanging clean-up of the operational inbox never holds main's claim lock, so a real start gets in"
}

# The same hanging launch under a wall clock that steps backward the whole
# time: the fence's hold and the launch call's bound are measured on the
# monotonic clock, so the claim lock is still let go within its bound.
test_a_backward_wall_clock_does_not_stretch_the_claim_lock() {
  local home started held=0 tick
  home=$(new_home backclock)
  cat > "$W/BackwardClock.pm" <<'PERL'
package BackwardClock;
use Time::HiRes ();
my $real = \&Time::HiRes::clock_gettime;
my $start = $real->(Time::HiRes::CLOCK_MONOTONIC());
no warnings 'redefine';
*Time::HiRes::time = sub { 1e12 - 1000 * ($real->(Time::HiRes::CLOCK_MONOTONIC()) - $start) };
*main::time = \&Time::HiRes::time;
1;
PERL
  : >"$W/hang-launch"
  started=$SECONDS
  PERL5LIB="$W" PERL5OPT=-MBackwardClock FM_KEEPER_REX_OP_SECONDS=3 FM_KEEPER_LAUNCH_GRACE_SECONDS=0 \
    keeper "$home" tick &
  tick=$!
  rex_test_wait_for 100 test -d "$home/state/.lock.acquire" || fail "the keeper never took main's claim lock"
  while [ -d "$home/state/.lock.acquire" ]; do
    held=$(( SECONDS - started ))
    [ "$held" -lt 30 ] || break
    sleep 0.2
  done
  [ "$held" -lt 12 ] || fail "under a backward wall clock the claim lock was held ${held}s around a hanging launch"
  wait "$tick" 2>/dev/null || true
  rm -f "$W/hang-launch"
  [ -f "$home/state/main-keeper/pending" ] || fail "a launch whose answer never came lost its record"
  pass "a wall clock stepping backward does not stretch the claim lock's hold around a hanging launch"
}

test_a_launch_whose_answer_is_lost_is_found_not_repeated() {
  local home
  home=$(new_home lostreply)
  : >"$W/lose-launch-reply"
  keeper "$home" tick
  rm -f "$W/lose-launch-reply"
  [ -f "$home/state/main-keeper/pending" ] || fail "a launch whose answer was lost left no record"
  [ -z "$(sed -n 's/^target=//p' "$home/state/main-keeper/pending")" ] || fail "a lost answer still named a window"
  rex_test_wait_for 150 lock_live "$home" || fail "the window Rex opened never ran main"
  settle "$home"
  assert_equals 1 "$(events "$home" started)" "a lost answer led to a second start"
  assert_equals 1 "$(launch_windows "$home")" "a lost answer led to a second window"
  assert_equals 1 "$(main_blocks "$home")" "the found window was not labeled as main"
  assert_equals 1 "$(events "$home" ok)" "the found start was not recorded as a success"
  pass "a launch whose answer is lost is found by its label, never repeated"
}

# Whether a lost launch opened a window has three answers, not two: "no such
# window" only from a view Rex returned with exit 0 that parsed and had its
# windows list without the label. A reply cut short, empty, HTML, or JSON with
# no windows list is "not known": past the grace period the record stays, no
# second window opens, and the status file says why.
test_an_unparsable_window_list_is_not_proof_the_launch_failed() {
  local home reply n=0
  home=$(new_home badview)
  printf 'late\n' >"$home/standin-mode"
  : >"$W/lose-launch-reply"
  keeper "$home" tick
  rm -f "$W/lose-launch-reply"
  [ -f "$home/state/main-keeper/pending" ] || fail "a launch whose answer was lost left no record"
  for reply in '{"session_id": "x", "windows": [' '' '<html><body>502 Bad Gateway</body></html>' '{"session_id": "x"}'; do
    n=$((n + 1))
    printf '%s' "$reply" >"$W/view-reply"
    FM_KEEPER_LAUNCH_GRACE_SECONDS=0 keeper "$home" tick
    rm -f "$W/view-reply"
    [ -f "$home/state/main-keeper/pending" ] || fail "view reply $n dropped the launch record"
    [ -z "$(sed -n 's/^target=//p' "$home/state/main-keeper/pending")" ] || fail "view reply $n named a window"
    assert_equals 0 "$(events "$home" failed)" "view reply $n counted the launch as failed"
    assert_equals 1 "$(events "$home" started)" "view reply $n led to a second start"
    assert_equals 1 "$(launch_windows "$home")" "view reply $n led to a second window"
    assert_equals starting "$(status_field "$home" 'd["start"]["state"]')" "view reply $n: the start should still read as starting"
    assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "could not be read" "view reply $n: the status file did not say why"
    check_with_reader "$home" starting
  done
  : >"$home/go"
  rex_test_wait_for 150 lock_live "$home" || fail "the window Rex opened never ran main"
  settle "$home"
  assert_equals 1 "$(events "$home" started)" "the found launch was started again"
  assert_equals 1 "$(launch_windows "$home")" "the found launch has a second window"
  assert_equals 1 "$(events "$home" ok)" "the found start was not recorded as a success"
  pass "a window list that is cut short, empty, HTML, or has no windows is not known, never proof the launch failed"
}

launch_labeled() {  # <home>: windows still carrying a launch label firstmate-k<launch>
  rex_test_cli api call -s "$(cat "$1/.rex-session")" session.view \
    | jq -r '[(.windows // [])[]? | select((.label // "") | test("^firstmate-k[0-9]+$"))] | length'
}

test_a_failed_record_after_launch_keeps_the_window_findable() {
  local home
  home=$(new_home lostwrite)
  printf '%s\n' "$home/state/main-keeper" >"$W/block-pending-write"
  keeper "$home" tick
  [ -d "$home/state/main-keeper/.pending.tmp" ] || fail "the stand-in did not block the record's write"
  [ -z "$(sed -n 's/^target=//p' "$home/state/main-keeper/pending")" ] || fail "a record that could not be written still named a window"
  assert_equals 1 "$(launch_labeled "$home")" "a window whose record could not be written lost the label that finds it"
  rmdir "$home/state/main-keeper/.pending.tmp"
  rex_test_wait_for 150 lock_live "$home" || fail "the window Rex opened never ran main"
  settle "$home"
  assert_equals 1 "$(events "$home" started)" "a failed record after the launch led to a second start"
  assert_equals 1 "$(launch_windows "$home")" "a failed record after the launch led to a second window"
  assert_equals 1 "$(main_blocks "$home")" "the found window was not labeled as main"
  assert_equals 1 "$(events "$home" ok)" "the found start was not recorded as a success"
  pass "a launch whose record cannot be written after Rex answers keeps its label, and is found, never repeated"
}

test_no_launch_without_its_record() {
  local home
  home=$(new_home norecord)
  # Something that is not a file stands where the record goes.
  mkdir -p "$home/state/main-keeper/pending"
  keeper "$home" tick
  assert_equals 0 "$(launch_windows "$home")" "a window was opened although its start could not be recorded"
  assert_equals down "$(status_field "$home" 'd["start"]["state"]')" "an unrecorded start should read as down"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "could not record the start" "the reason did not say why"
  pass "no window is asked for when the start cannot first be recorded"
}

age_log() {  # <home> <seconds>: move every event back by <seconds>
  local f="$1/state/main-keeper/starts.log"
  awk -v d="$2" '{ $1 = $1 - d; print }' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

pass_and_wait() {  # <home>: one pass, then time for an exiting stand-in to go
  keeper "$1" tick
  sleep 2
}

test_failed_starts_and_their_limits() {
  local home t i
  home=$(new_home failing)
  printf 'exit\n' >"$home/standin-mode"
  for i in 1 2 3 4; do pass_and_wait "$home"; done
  assert_equals 3 "$(events "$home" failed)" "Claude exiting before its session started was not a failed start"
  assert_equals 3 "$(events "$home" started)" "the keeper did not try exactly three times"
  assert_equals down "$(status_field "$home" 'd["start"]["state"]')" "three failures in an hour should read as down"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "3 times in the last hour" "the hour's limit gave no reason"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "write anything in its chat and it tries again" "the limit did not say how to end it"
  check_with_reader "$home" down
  pass_and_wait "$home"
  assert_equals 3 "$(events "$home" started)" "the keeper started a fourth time inside the hour"

  # The hour passing.
  age_log "$home" 3700
  for i in 1 2 3 4; do pass_and_wait "$home"; done
  assert_equals 6 "$(events "$home" started)" "the hour passing did not let it try again"
  assert_equals 6 "$(events "$home" failed)" "the next hour's failures were not counted"
  assert_equals down "$(status_field "$home" 'd["start"]["state"]')" "three more failures should read as down again"
  pass_and_wait "$home"
  assert_equals 6 "$(events "$home" started)" "the keeper started past the limit"

  # A note from the Bridge.
  mkdir -p "$home/state/inbox"
  printf 'request_id=bridge-4242\n--\nhello\n' >"$home/state/inbox/20260101-000000-1.note"
  pass_and_wait "$home"
  assert_equals 1 "$(events "$home" reset)" "a note from the Bridge did not reset the count"
  assert_equals 7 "$(events "$home" started)" "a note from the Bridge did not let it try again"
  pass_and_wait "$home"
  assert_equals 1 "$(events "$home" reset)" "the same note reset the count twice"
  pass "a failed start counts; three in an hour stop it, and the hour passing or a Bridge note ends that"

  # A note sent after main went down, before a pass noticed and counted it.
  home=$(new_home note-before-count)
  mkdir -p "$home/state/main-keeper" "$home/state/inbox"
  t=$(date +%s)
  printf '%s failed %s stand-in\n%s failed %s stand-in\n' "$((t - 900))" "$((t - 960))" "$((t - 600))" "$((t - 660))" \
    >"$home/state/main-keeper/starts.log"
  start_and_settle "$home"
  kill "$(lock_pid "$home")"
  rex_test_wait_for 100 lock_gone "$home" || fail "the stand-in did not stop"
  sleep 1
  printf 'request_id=bridge-5151\n--\nare you there?\n' >"$home/state/inbox/20260101-000000-2.note"
  keeper "$home" tick
  assert_equals 1 "$(events "$home" short)" "the session ending was not a short start"
  assert_equals 1 "$(events "$home" reset)" "a note sent after main went down, before the pass counted it, did not let it try again"
  assert_equals 2 "$(events "$home" started)" "the note did not let the keeper start main again"
  pass "a note sent after main went down lets it try again, even when the pass that counted the failure ran later"

  # Six in a day, none in the last hour, and the day passing.
  home=$(new_home failing-day)
  mkdir -p "$home/state/main-keeper"
  t=$(date +%s)
  for i in 1 2 3 4 5 6; do
    printf '%s failed %s stand-in\n' "$((t - 3700 - i * 600))" "$((t - 3700 - i * 600))" >>"$home/state/main-keeper/starts.log"
  done
  keeper "$home" tick
  assert_equals 0 "$(events "$home" started)" "the keeper started past the day's limit"
  assert_equals down "$(status_field "$home" 'd["start"]["state"]')" "six failures in a day should read as down"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "6 times in the last day" "the day's limit gave no reason"
  age_log "$home" 86400
  keeper "$home" tick
  rex_test_wait_for 150 lock_live "$home" || fail "the day passing did not let it start main"
  settle "$home"
  assert_equals working "$(status_field "$home" 'd["start"]["state"]')" "main did not read as working after the day passed"
  pass "six failed starts in a day stop it, and the day passing ends that"
}

test_a_damaged_start_log_is_ignored_and_dropped() {
  local home f t
  home=$(new_home damaged)
  f="$home/state/main-keeper/starts.log"
  mkdir -p "$home/state/main-keeper"
  t=$(date +%s)
  # Rows that are not whole: stamps that are not numbers, a clock far ahead,
  # failures cut before their fields (enough to trip the hour's limit), and a
  # torn last line with no newline that is otherwise a whole failure.
  printf 'x failed a\nnow failed b\n12ab failed c\n%s failed ahead\n%s failed\n%s failed\n%s failed\n%s failed %s Claude exited' \
    "$((t + 86400))" "$t" "$t" "$t" "$t" "$t" >"$f"
  start_and_settle "$home"
  assert_equals 1 "$(events "$home" started)" "a damaged log held the keeper back"
  assert_equals 0 "$(grep -cv '^[0-9][0-9]* [a-z][a-z-]*' "$f")" "the next write kept a damaged row: $(cat "$f")"
  assert_equals 0 "$(events "$home" failed)" "a damaged or future row still counts as a failed start"
  pass "a damaged start log neither holds the keeper back nor survives the next write"
}

test_stop_and_resume() {
  local home pid
  home=$(new_home stopping)
  start_and_settle "$home"
  pid=$(lock_pid "$home")
  keeper "$home" stop --reason "maintenance" >/dev/null || fail "stop failed"
  kill -0 "$pid" 2>/dev/null && fail "stop did not end main"
  keeper "$home" tick
  keeper "$home" tick
  assert_equals 1 "$(events "$home" started)" "the keeper started main while it was stopped on purpose"
  assert_equals stopped "$(status_field "$home" 'd["start"]["state"]')" "a stop on purpose should read as stopped"
  assert_contains "$(status_field "$home" 'd["start"]["reason"]')" "maintenance" "the stop's reason was not shown"
  assert_equals None "$(status_field "$home" 'd["conversation"]')" "a stopped main has no conversation"
  check_with_reader "$home" stopped
  assert_equals 0 "$(events "$home" short)" "a stop on purpose counted as a short start"
  keeper "$home" resume >/dev/null || fail "resume failed"
  keeper "$home" tick
  assert_equals 2 "$(events "$home" started)" "resume did not let the keeper start main"
  check_with_reader "$home" starting
  rex_test_wait_for 150 lock_live "$home" || fail "main did not start after resume"
  pass "stop ends main and holds it until resume"

  # A marker that cannot be written or removed: nothing ends, and nothing
  # claims it worked.
  pid=$(lock_pid "$home")
  mkdir -p "$home/state/main-keeper/stopped"
  : >"$home/state/main-keeper/stopped/keep"
  keeper "$home" stop --reason "cannot write" >/dev/null 2>&1 && fail "stop said it worked when its marker could not be written"
  kill -0 "$pid" 2>/dev/null || fail "stop ended main though its marker could not be written"
  keeper "$home" resume >/dev/null 2>&1 && fail "resume said it worked when the marker could not be removed"
  rm -rf "$home/state/main-keeper/stopped"
  kill "$pid" 2>/dev/null
  rex_test_wait_for 100 lock_gone "$home" || true
  pass "stop and resume refuse, and end nothing, when their marker cannot be changed"
}

test_second_mate_gets_its_own_file() {
  local main mate
  main=$(new_home mates)
  mate=$(new_home mate-ui ui fmtest-ui)
  printf -- '- fmtest-ui - test mate (home: %s; scope: tests; projects: none; added 2026-01-01)\n' "$mate" >"$main/data/secondmates.md"
  start_and_settle "$main"
  assert_equals ui "$(status_field "$mate" 'd["mate"]')" "the second mate's file does not name its own mate"
  assert_equals down "$(status_field "$mate" 'd["start"]["state"]')" "a second mate with no session should read as down"
  assert_contains "$(status_field "$mate" 'd["start"]["reason"]')" "main restarts its second mates" "the mate's reason is missing"
  check_with_reader "$mate" down
  keeper "$mate" tick
  assert_equals 0 "$(events "$mate" started)" "a second mate's home started itself"
  pass "a local second mate gets its own status file, and its home is never kept"
}

test_install_and_unload() {
  local home dir plist
  home=$(new_home installing)
  dir="$W/LaunchAgents"
  mkdir -p "$W/fakebin"
  cat >"$W/fakebin/launchctl" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$W/launchctl.log"
case "\$1" in
  print)
    [ ! -e "$W/launchd-print-broken" ] || { echo "Could not read: 5: Input/output error" >&2; exit 5; }
    [ -e "$W/launchd-loaded" ] || { echo "Bad request. Could not find service" >&2; exit 113; } ;;
  bootstrap) : >"$W/launchd-loaded" ;;
  bootout)
    [ ! -e "$W/launchd-stuck" ] || { echo "Boot-out failed: 5: Input/output error" >&2; exit 5; }
    rm -f "$W/launchd-loaded" ;;
esac
exit 0
SH
  chmod +x "$W/fakebin/launchctl"
  plist="$dir/com.firstmate.main.keep.plist"
  REX_SERVER="$W/chosen.sock" FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" install --dir "$dir" >/dev/null || fail "install failed"
  [ -f "$plist" ] || fail "install wrote no plist"
  plutil -lint "$plist" >/dev/null 2>&1 || ! command -v plutil >/dev/null || fail "the plist is not valid"
  assert_equals "$KEEPER tick" "$(python3 -c 'import plistlib,sys; print(" ".join(plistlib.load(open(sys.argv[1],"rb"))["ProgramArguments"]))' "$plist")" "the plist does not run a pass"
  assert_equals "120 True $home" "$(python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); print(d["StartInterval"], d["RunAtLoad"], d["EnvironmentVariables"]["FM_HOME"])' "$plist")" "the plist does not run at login and every two minutes in this home"
  assert_equals 1 "$(grep -c '^bootstrap gui/' "$W/launchctl.log")" "install did not load the agent once"
  assert_equals "$W/chosen.sock" "$(python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["EnvironmentVariables"].get("REX_SERVER"))' "$plist")" "the plist dropped the Rex server the installing shell chose"
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" unload --dir "$dir" >/dev/null || fail "unload failed"
  [ ! -e "$plist" ] || fail "unload left the plist"
  assert_equals 1 "$(grep -c '^bootout gui/.*/com.firstmate.main.keep$' "$W/launchctl.log")" "unload did not unload the agent"
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" unload --dir "$dir" >/dev/null || fail "a second unload failed"
  assert_equals 1 "$(grep -c '^bootout gui/.*/com.firstmate.main.keep$' "$W/launchctl.log")" "unloading a job that is not loaded ran bootout"
  # A bootout that fails is an error, and the plist stays.
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" install --dir "$dir" >/dev/null || fail "install failed"
  : >"$W/launchd-stuck"
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" unload --dir "$dir" >/dev/null 2>&1 && fail "unload said it worked when the job stayed loaded"
  [ -f "$plist" ] || fail "a failed unload removed the plist"
  rm -f "$W/launchd-stuck"
  # A state launchctl cannot read is no proof the job is gone: unload keeps
  # the plist, and an install over a loaded job changes nothing.
  : >"$W/launchd-print-broken"
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" unload --dir "$dir" >/dev/null 2>&1 && fail "unload said it worked when the job's state could not be read"
  [ -f "$plist" ] || fail "an unload that could not read the job's state removed the plist"
  cp "$plist" "$W/plist-before"
  REX_SERVER="$W/other.sock" FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" install --dir "$dir" >/dev/null 2>&1 \
    && fail "install said it worked when the loaded job's state could not be read"
  cmp -s "$plist" "$W/plist-before" || fail "a failed install replaced the plist of the job still loaded"
  rm -f "$W/launchd-print-broken"
  : >"$W/launchd-stuck"
  REX_SERVER="$W/other.sock" FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" install --dir "$dir" >/dev/null 2>&1 \
    && fail "install said it worked when the loaded job would not unload"
  cmp -s "$plist" "$W/plist-before" || fail "an install whose bootout failed replaced the plist of the job still loaded"
  rm -f "$W/launchd-stuck"
  FM_KEEPER_LAUNCHCTL="$W/fakebin/launchctl" keeper "$home" unload --dir "$dir" >/dev/null || fail "unload failed once bootout worked"
  [ ! -e "$plist" ] || fail "unload left the plist"
  [ -z "$(find "$dir" -name '.com.firstmate.main.keep.*')" ] || fail "a failed install left its new plist behind"
  pass "install and unload write and remove the plist and call launchctl; a failed or unreadable unload says so and keeps the plist, and a failed install keeps the old one"
}

test_killed_main_is_back_once_and_handles_a_queued_wake
test_the_conversation_is_read_only_from_a_sound_record
test_a_start_by_hand_at_the_same_moment_leaves_one_session
test_an_unreadable_window_is_not_proof_another_start_won
test_a_session_taking_the_lock_mid_pass_is_not_closed
test_a_recycled_pid_of_another_harness_is_not_main
test_a_restored_shell_window_is_not_taken_for_main
test_a_labeled_window_running_something_else_stops_the_start
test_busy_main_is_left_alone
test_the_pass_lock_is_never_taken_from_a_live_holder
test_a_lost_start_is_closed_only_while_the_other_owner_holds
test_the_pass_lock_belongs_to_the_process_doing_the_pass
test_the_claim_lock_is_held_only_briefly_around_a_hanging_launch
test_a_backward_wall_clock_does_not_stretch_the_claim_lock
test_a_hanging_cleanup_never_holds_the_claim_lock
test_a_launch_whose_answer_is_lost_is_found_not_repeated
test_a_failed_record_after_launch_keeps_the_window_findable
test_an_unparsable_window_list_is_not_proof_the_launch_failed
test_no_launch_without_its_record
test_failed_starts_and_their_limits
test_a_damaged_start_log_is_ignored_and_dropped
test_stop_and_resume
test_second_mate_gets_its_own_file
test_install_and_unload
kill_standins
rex_test_assert_isolated
if [ -n "$RIPPLEZ" ]; then
  pass "the Bridge's reader took the files written as:$READER_CHECKED"
else
  printf 'note: FM_TEST_RIPPLEZ is not set, so no status file was run through the Bridge reader\n'
fi
