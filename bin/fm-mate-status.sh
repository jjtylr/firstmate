#!/usr/bin/env bash
# fm-mate-status.sh - say whether this home's mate is up, for the Bridge.
#
# Usage:
#   fm-mate-status.sh tick                           one pass in FM_HOME (what launchd runs)
#   fm-mate-status.sh look <home>                    one reading, printed, nothing written
#   fm-mate-status.sh install <home> [--dir <dir>]   write and load the home's LaunchAgent
#   fm-mate-status.sh remove <home> [--dir <dir>]    unload it and remove its plist
#   fm-mate-status.sh show <home> [--dir <dir>]      the last reading and the job it runs
#
# It only looks. A pass never starts, stops, signals or types into anything,
# opens no window, and takes none of the locks a session, the watcher or a
# delivery uses: not the session lock (state/.lock) or its claim lock
# (state/.lock.acquire, .steal), not the watcher's, the wake queue's, a
# control, liveness, relaunch, away-mode, inbox-reply or Bridge-chat lock.
# `fm-inbox.sh ready` takes no lock either; its one possible write is creating
# a missing state/, so a pass checks state/ exists before it runs it.
#
# THE MATE is the home's roster id: the id in .fm-secondmate-home, or `main`
# for a home without that marker.
#
# A PASS (`tick`) runs in a child bounded by one deadline of 30 seconds
# (fm_exec_timed: 28 seconds, then TERM to its process group and KILL two
# seconds later), so a pass and everything it started end by then. The child
# takes state/mate-status/.lock (bin/fm-wake-lib.sh's owner-checked mkdir
# lock); a live holder makes a second pass exit 0 at once, and a holder that
# is gone is taken over. One pass:
#   1. The owner: fm_session_lock_inspect (read-only) gives a live harness
#      (its pid and process start time), no live owner, or a holder that
#      cannot be identified.
#   2. Readiness: `fm-inbox.sh ready` (bounded to 8 seconds), believed only
#      for the same owner; a ready whose own lock read names another pid is
#      read once more, and if it still does the pass writes nothing.
#   3. The state, with each clock counted from the first pass that saw that
#      session (state/mate-status/seen):
#        working        a live owner and ready says can_receive
#        starting       no session, or a live session not yet seen working
#                       that is not can_receive, for five minutes; a live
#                       session still in its first turn (no wake recorded for
#                       its pid in state/.claude-autoarm-epoch, the record the
#                       long-turn allowance fm_autoarm_midturn_healthy needs)
#                       stays starting for up to 30 minutes
#        down           no live owner, after those five minutes
#        not-listening  a live owner that is not can_receive after those
#                       windows, one seen working before that is not
#                       can_receive now, or a holder that cannot be identified
#                       after five minutes
#      `stopped` is never written. Away or quiet mode (ready's posture) is not
#      a fault: a live session ready calls unready then reads working, and its
#      log line carries away=1.
#   4. The conversation (null with no session): began_at is when
#      state/.lock-session was written, counted only while
#      state/.main-presented-session names the same lock pid and conversation
#      id; read_page is null, as no record gives it; context_tokens and
#      context_percent come from bin/fm-context-size.sh on the endpoint record
#      main keeps for the mate (state/supervisor-clear/main.endpoint in main's
#      home, state/<id>.meta in its parent's), else null.
#   5. The owner is read again; if its pid or start time changed, the pass
#      writes nothing and the next pass decides.
#   6. state/bridge-status.json is written whole (a temporary file, then a
#      rename) to ripplez docs/BOARDS.md "The status file", version 1, every
#      field written and null where it has no value; skipped when state/ or the
#      file is a link. A state/ that cannot be written makes the pass write
#      nothing and exit 0 with one line in its launchd log.
#   7. state/mate-status/readings.log gets one line, tab-separated:
#      <epoch> <state> <session> <commit> away=<0|1> ready=<word|->, where
#      <session> is `none`, `pid/<pid>/<start time>` or `unclear/<pid>` and
#      <commit> is the home's checked-out commit. Lines older than two days, or
#      not whole, are dropped by a whole-file rewrite and rename.
#
# THE REASON (start.reason) is written for the captain. Main down: nothing
# starts it by itself, and the line to type to start it. A second mate down:
# main starts it again only while its watcher's own record in the parent home
# (.fm-secondmate-parent's parent_home=) says it is still trying - main's
# state/<id>.meta of kind secondmate with no state/.secondmate-relaunch-bound-<id>;
# otherwise that main has stopped trying, since when, and why.
#
# THE LAUNCHAGENT. `install <home>` writes <dir>/com.firstmate.<mate>.status.plist
# (default dir ~/Library/LaunchAgents) running <home>/bin/fm-mate-status.sh tick
# - the home's own copy, so a version given to the home brings its own job -
# with FM_HOME=<home> and the installing shell's PATH, at load and every 60
# seconds, its output in <home>/state/mate-status/launchd.log, then loads it
# with `launchctl bootstrap gui/<uid>`. The new plist is put in place only
# after a loaded job is proven unloaded. `remove <home>` unloads the job and
# proves it gone, then removes the plist and the home's
# state/bridge-status.json, leaving the home as it was before install; the
# readings log is kept. A bootout that fails, a job still loaded, or a state
# launchctl cannot read is an error and keeps the plist. Only `launchctl
# print`'s "could not find service" means not loaded. `show <home>` prints the
# last reading, the plist's path, the program it runs, and whether launchd has
# it loaded. FM_MATE_STATUS_LAUNCHCTL names the launchctl to run.
#
# Test seams, read only under FM_TEST_SEAM=1: FM_MATE_STATUS_NOW stands in for
# the clock, and FM_MATE_STATUS_PASS_SECONDS shortens the pass deadline.
#
# `look <home>` computes one reading with this copy's code and prints it as
# key=value lines (mate, state, reason, since, ready, session, commit, away,
# owner_changed), writing nothing; bin/fm-version.sh reads a home with its own
# clone's copy this way.
#
# docs/configuration.md "Mate status job" owns the operator contract.
set -u

# See tests/lib.sh: an unset LANG can crash bash on macOS.
case "${OSTYPE:-}:${LANG:-}" in darwin*:) export LANG=C ;; esac
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SCRIPT_DIR/fm-mate-status.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="$FM_HOME/state"
export FM_HOME FM_ROOT STATE

PASS_SECONDS=28
PASS_GRACE=2
# A test may shorten the deadline, only under the test seam.
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_MATE_STATUS_PASS_SECONDS:-}" in ''|0*|*[!0-9]*) ;; *) PASS_SECONDS=$FM_MATE_STATUS_PASS_SECONDS ;; esac
fi
READY_SECONDS=8
CONTEXT_SECONDS=5
STARTING_SECONDS=300
FIRST_TURN_SECONDS=1800
KEEP_SECONDS=172800
INTERVAL=60

usage() { sed -n '2,9p' "$SELF" | sed 's/^# \{0,1\}//'; }

# The clock. FM_MATE_STATUS_NOW stands in for it only under the test seam.
now() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_MATE_STATUS_NOW:-}" ]; then
    printf '%s\n' "$FM_MATE_STATUS_NOW"
  else
    date +%s
  fi
}
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
STATE="$FM_HOME/state"

kv() {  # <file> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

# bounded <seconds> <command...>: the command in its own process group, ended
# at the bound or as soon as this process is gone.
bounded() {
  local seconds=$1
  shift
  ( FM_EXEC_TIMED_OWNER_PID=$$ fm_exec_timed "$seconds" 1 "$@" )
}

# ------------------------------------------------------------------ the mate

# mate_id <home>: prints the roster id; fails on a marker it cannot read.
mate_id() {
  local id
  if [ ! -e "$1/.fm-secondmate-home" ]; then
    printf 'main\n'
    return 0
  fi
  id=$(head -n 1 "$1/.fm-secondmate-home" 2>/dev/null) || return 1
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s\n' "$id"
}

# ------------------------------------------------------------------ lock and readiness (PR 86)

# lock_owner <home>: sets OWNER_STATE to alive|gone|unclear, OWNER_PID, and,
# for a live owner, OWNER_INC, its process start time (fm_pid_start_time),
# which names this process and no later one reusing its pid. A live owner
# whose start time cannot be read is unclear.
OWNER_STATE=unclear
OWNER_PID=
OWNER_INC=
lock_owner() {
  fm_session_lock_inspect "$1/state"
  OWNER_PID=$FM_LOCK_INSPECT_PID
  OWNER_INC=
  if [ "$FM_LOCK_INSPECT_STATE" = held ]; then
    OWNER_INC=$(fm_pid_start_time "$OWNER_PID" 2>/dev/null) || OWNER_INC=
    if [ -n "$OWNER_INC" ]; then OWNER_STATE=alive; else OWNER_STATE=unclear; fi
  elif [ "$FM_LOCK_INSPECT_LIVE_HARNESS" = false ]; then
    # free, stale, or a recorded pid now reused by something that is not a harness.
    OWNER_STATE=gone
  else
    OWNER_STATE=unclear
  fi
}

# ready_json <home>: `fm-inbox.sh ready` for that home, bounded, or nothing.
ready_json() {
  bounded "$READY_SECONDS" env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_SUPERVISION_MODEL \
    FM_HOME="$1" "$SCRIPT_DIR/fm-inbox.sh" ready 2>/dev/null
}

# ready_pid <json>: the lock pid ready read, `none` when it parsed with no
# pid, or nothing when it is not ready's JSON at all.
ready_pid() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
try:
    row = json.load(sys.stdin)
    lock = row["lock"]
except Exception:
    sys.exit(0)
pid = lock.get("pid") if isinstance(lock, dict) else None
print(pid if isinstance(pid, int) and not isinstance(pid, bool) else "none")' 2>/dev/null
}

# ready_for <home> <owner-pid>: sets READY_JSON to ready for that home, read
# for the same owner. A ready that names another owner is read once more, and
# if it still does READY_SPLIT=1: readiness from one owner is never reported
# for another. A ready that hangs, fails or prints something else leaves
# READY_JSON empty with READY_SPLIT=0: it was not read.
READY_SPLIT=0
READY_JSON=
ready_for() {
  local json n got
  READY_SPLIT=0
  READY_JSON=
  for n in 1 2; do
    json=$(ready_json "$1")
    got=$(ready_pid "$json")
    if [ -z "$got" ]; then
      return 0
    fi
    if [ "$got" = "$2" ]; then
      READY_JSON=$json
      return 0
    fi
    [ "$n" -eq 2 ] || sleep 1
  done
  READY_SPLIT=1
}

# ready_field <json> <word|posture>: can_receive | cannot_receive | unknown,
# or ready's posture word; empty when it cannot be read.
ready_field() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
try:
    row = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(row, dict):
    sys.exit(0)
if sys.argv[1] == "word":
    v = row.get("can_receive")
    print("can_receive" if v is True else "cannot_receive" if v is False else "unknown")
else:
    p = row.get("posture")
    s = p.get("state") if isinstance(p, dict) else None
    print(s if isinstance(s, str) else "")' "$2" 2>/dev/null
}

# not_listening_reason <json>: plain words for why a live session can't take work.
not_listening_reason() {
  if [ -z "$1" ]; then
    printf 'its session is alive, but fm-inbox.sh ready could not be read, so whether it can take work is not known'
    return 0
  fi
  printf '%s' "$1" | python3 -I -c '
import json, sys
try:
    row = json.load(sys.stdin)
except Exception:
    row = {}
reason = (row.get("wake_consumer") or {}).get("reason") if isinstance(row, dict) else None
words = {
    "stale-beacon": "its session is alive, but its watcher has not checked in for over five minutes",
    "no-beacon": "its session is alive, but no watcher has started",
    "no-watcher": "its session is alive, but no watcher is running",
    "supervision-model-unknown-for-home": "its session is alive, but how it is supervised could not be read",
}
print(words.get(reason, "its session is alive, but whether it can take work is not known"))' 2>/dev/null \
    || printf 'its session is alive, but whether it can take work is not known'
}

# first_turn <home> <pid>: true while no wake is recorded for this session's
# pid, the record the long-turn allowance needs (fm_autoarm_midturn_healthy).
first_turn() {
  fm_autoarm_ledger_read "$1/state" 2>/dev/null || return 0
  [ "${FM_AUTOARM_SESSION:-}" != "$2" ]
}

# ------------------------------------------------------------------ why a mate is down

down_reason() {  # <home> <mate>
  local home=$1 mate=$2 parent meta bound at was
  if [ "$mate" = main ]; then
    printf 'no session holds main'\''s lock, and nothing starts main by itself; to start it, type on X: cd %s && bin/fm-claude-main.sh' "$home"
    return 0
  fi
  parent=$(kv "$home/.fm-secondmate-parent" parent_home)
  meta="$parent/state/$mate.meta"
  if [ -z "$parent" ] || [ ! -f "$meta" ] || [ "$(kv "$meta" kind)" != secondmate ]; then
    printf 'no session holds its lock, and main has no record of this mate to start it again; main must start it by hand'
    return 0
  fi
  bound="$parent/state/.secondmate-relaunch-bound-$mate"
  if [ -e "$bound" ] || [ -L "$bound" ]; then
    IFS=$'\t' read -r at was < "$bound" 2>/dev/null || true
    case "${at:-}" in
      ''|*[!0-9]*) printf 'no session holds its lock, and main has stopped trying to start it again after too many tries in a row; main must start it by hand' ;;
      *) printf 'no session holds its lock, and main stopped trying to start it again at %s after too many tries in a row (its window was %s); main must start it by hand' "$(iso "$at")" "${was:-not known}" ;;
    esac
    return 0
  fi
  printf 'no session holds its lock; main is starting it again, and keeps trying while its watcher runs'
}

# ------------------------------------------------------------------ one reading

# reading <home>: sets R_* for the home's mate as it is now. R_SKIP=1 means
# nothing is to be believed this pass (ready named another owner twice).
reading() {
  local home=$1 json='' key first ever elapsed posture line
  R_SKIP=0 R_STATE='' R_REASON='' R_WORD='' R_PID='' R_INC='' R_KEY='' R_AWAY=0
  R_FIRST='' R_EVER=0 R_NOW=$(now) R_OWNER_STATE=''
  R_MATE=$(mate_id "$home") || return 1
  lock_owner "$home"
  R_OWNER_STATE=$OWNER_STATE R_PID=$OWNER_PID R_INC=$OWNER_INC
  case "$OWNER_STATE" in
    alive)
      key="pid/$OWNER_PID/$OWNER_INC"
      ready_for "$home" "$OWNER_PID"
      if [ "$READY_SPLIT" -eq 1 ]; then
        R_SKIP=1
        return 0
      fi
      json=$READY_JSON
      ;;
    gone)
      key=none
      json=$(ready_json "$home")
      [ -n "$(ready_pid "$json")" ] || json=
      ;;
    *) key="unclear/$OWNER_PID" ;;
  esac
  R_KEY=$key
  R_WORD=$(ready_field "$json" word)
  posture=$(ready_field "$json" posture)
  # The clock for this session: from the first pass that saw it.
  first='' ever=0
  if [ -f "$home/state/mate-status/seen" ]; then
    line=$(head -n 1 "$home/state/mate-status/seen" 2>/dev/null) || line=
    if [ "${line%%$'\t'*}" = "$key" ]; then
      first=$(printf '%s' "$line" | cut -f2)
      ever=$(printf '%s' "$line" | cut -f3)
    fi
  fi
  case "$first" in ''|*[!0-9]*) first=$R_NOW ever=0 ;; esac
  case "$ever" in 1) ;; *) ever=0 ;; esac
  [ "$first" -le "$R_NOW" ] || first=$R_NOW
  elapsed=$((R_NOW - first))
  case "$OWNER_STATE" in
    alive)
      if [ "$R_WORD" = can_receive ]; then
        R_STATE=working ever=1
      elif [ -n "$json" ] && { [ "$posture" = away ] || [ "$posture" = quiet ]; }; then
        R_STATE=working R_AWAY=1
      elif [ "$ever" -eq 0 ] && [ "$elapsed" -lt "$STARTING_SECONDS" ]; then
        R_STATE=starting
      elif [ "$ever" -eq 0 ] && [ "$elapsed" -lt "$FIRST_TURN_SECONDS" ] && first_turn "$home" "$OWNER_PID"; then
        R_STATE=starting
      else
        R_STATE=not-listening R_REASON=$(not_listening_reason "$json")
      fi
      ;;
    gone)
      if [ "$elapsed" -lt "$STARTING_SECONDS" ]; then
        R_STATE=starting
      else
        R_STATE=down R_REASON=$(down_reason "$home" "$R_MATE")
      fi
      ;;
    *)
      if [ "$elapsed" -lt "$STARTING_SECONDS" ]; then
        R_STATE=starting
      else
        R_STATE=not-listening R_REASON="its session lock is held by a process that could not be identified"
      fi
      ;;
  esac
  R_FIRST=$first R_EVER=$ever
  R_COMMIT=$(git -C "$home" rev-parse --verify -q HEAD 2>/dev/null) || R_COMMIT=
}

# owner_unchanged <home>: the owner read again names the same process.
owner_unchanged() {
  local st=$R_OWNER_STATE pid=$R_PID inc=$R_INC
  lock_owner "$1"
  [ "$OWNER_STATE" = "$st" ] && [ "$OWNER_PID" = "$pid" ] && [ "$OWNER_INC" = "$inc" ]
}

# since_of <home> <state>: when the mate came into <state>, by the since record.
since_of() {
  local f="$1/state/mate-status/since" old_state old_at
  if [ -f "$f" ]; then
    read -r old_state old_at < "$f" 2>/dev/null || true
    if [ "${old_state:-}" = "$2" ]; then
      case "${old_at:-}" in ''|*[!0-9]*) ;; *) printf '%s' "$old_at"; return 0 ;; esac
    fi
  fi
  printf '%s' "$R_NOW"
}

# ------------------------------------------------------------------ the conversation

# conversation <home>: sets C_BEGAN (epoch or empty) and C_CTX (fm-context-size
# JSON or empty) for the live owner R_PID.
conversation() {
  local home=$1 session stamp record parent
  C_BEGAN='' C_CTX=''
  [ "$R_OWNER_STATE" = alive ] || return 0
  if [ -f "$home/state/.lock-session" ] && [ -f "$home/state/.main-presented-session" ]; then
    IFS= read -r session < "$home/state/.lock-session" 2>/dev/null || session=
    stamp=$(cat "$home/state/.main-presented-session" 2>/dev/null) || stamp=
    if [ -n "$session" ] && [ "$stamp" = "$(printf 'lock=%s\nsession=%s' "$R_PID" "$session")" ]; then
      C_BEGAN=$(fm_path_mtime "$home/state/.lock-session") || C_BEGAN=
    fi
  fi
  if [ "$R_MATE" = main ]; then
    record="$home/state/supervisor-clear/main.endpoint"
  else
    parent=$(kv "$home/.fm-secondmate-parent" parent_home)
    record=${parent:+$parent/state/$R_MATE.meta}
  fi
  if [ -n "$record" ] && [ -f "$record" ] && [ ! -L "$record" ]; then
    C_CTX=$(bounded "$CONTEXT_SECONDS" "$SCRIPT_DIR/fm-context-size.sh" "$record" 2>/dev/null) || C_CTX=
  fi
}

# ------------------------------------------------------------------ writing

# write_status <home> <since>: state/bridge-status.json, whole and by rename.
write_status() {
  local home=$1 since=$2 pid=''
  [ "$R_OWNER_STATE" = alive ] && pid=$R_PID
  python3 -I - "$home/state" "$R_MATE" "$R_STATE" "$R_REASON" "$since" "$R_WORD" "$pid" \
    "$C_BEGAN" "$C_CTX" "$R_NOW" <<'PY'
import json, os, sys, tempfile, time
state_dir, mate, state, reason, since, word, pid, began, ctx, now = sys.argv[1:11]
now = int(now)
def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
since_t = min(int(since), now) if since.isdigit() else now
conversation = None
if pid.isdigit():
    tokens = percent = None
    began_at = iso(int(began)) if began.isdigit() and int(began) <= now else None
    try:
        row = json.loads(ctx) if ctx else {}
        t, p = row.get("tokens"), row.get("percentage")
        if row.get("status") == "read" and isinstance(t, int) and not isinstance(t, bool) and t >= 0:
            tokens = t
        if (row.get("status") == "read" and isinstance(p, (int, float)) and not isinstance(p, bool)
                and 0 <= p <= 100):
            percent = p
    except (ValueError, AttributeError):
        pass
    conversation = {"began_at": began_at, "read_page": None,
                    "context_tokens": tokens, "context_percent": percent}
doc = {
    "v": 1,
    "mate": mate,
    "written_at": iso(now),
    "start": {"state": state, "reason": reason or None, "since": iso(since_t)},
    "ready": word or None,
    "conversation": conversation,
}
fd, tmp = tempfile.mkstemp(prefix=".bridge-status.", dir=state_dir)
try:
    with os.fdopen(fd, "w") as fh:
        json.dump(doc, fh, indent=2)
        fh.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(state_dir, "bridge-status.json"))
except OSError:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(1)
PY
}

# replace <file> <content-command...>: the command's output, whole, by rename.
replace() {
  local file=$1 tmp
  shift
  tmp=$(mktemp "${file%/*}/.${file##*/}.XXXXXX" 2>/dev/null) || return 1
  if "$@" > "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# log_lines <log> <cutoff>: the whole, well-formed lines at or after <cutoff>.
log_lines() {
  local whole
  [ -f "$1" ] || return 0
  whole=$(wc -l < "$1" 2>/dev/null | tr -d ' ')
  case "$whole" in ''|*[!0-9]*) return 0 ;; esac
  awk -F '\t' -v cutoff="$2" -v whole="$whole" '
    NR > whole { exit }
    NF == 6 && $1 ~ /^[0-9]+$/ && $1 >= cutoff && $2 ~ /^(working|starting|not-listening|down)$/ \
      && $5 ~ /^away=[01]$/ && $6 ~ /^ready=/ { print }
  ' "$1" 2>/dev/null
}

new_log() {  # <log>
  log_lines "$1" "$((R_NOW - KEEP_SECONDS))"
  printf '%s\t%s\t%s\t%s\taway=%s\tready=%s\n' "$R_NOW" "$R_STATE" "$R_KEY" "${R_COMMIT:--}" "$R_AWAY" "${R_WORD:--}"
}

say() { printf '%s fm-mate-status: %s\n' "$(iso "$(now)")" "$*" >&2; }

cmd_pass() {
  local home=$FM_HOME dir since
  dir="$home/state/mate-status"
  reading "$home" || { say "the mate's marker .fm-secondmate-home cannot be read; nothing written"; return 0; }
  [ "$R_SKIP" -eq 0 ] || return 0
  conversation "$home"
  owner_unchanged "$home" || return 0
  [ ! -L "$home/state/bridge-status.json" ] || { say "state/bridge-status.json is a link; nothing written"; return 0; }
  since=$(since_of "$home" "$R_STATE")
  if ! write_status "$home" "$since"; then
    say "state/bridge-status.json could not be written; nothing written"
    return 0
  fi
  replace "$dir/seen" printf '%s\t%s\t%s\n' "$R_KEY" "$R_FIRST" "$R_EVER" || say "the seen record could not be written"
  replace "$dir/since" printf '%s %s\n' "$R_STATE" "$since" || say "the since record could not be written"
  replace "$dir/readings.log" new_log "$dir/readings.log" || say "the readings log could not be written"
  return 0
}

# with_pass_lock: run one pass in this process under state/mate-status/.lock.
cmd_locked_pass() {
  local dir="$FM_HOME/state/mate-status"
  if [ ! -d "$FM_HOME/state" ] || [ -L "$FM_HOME/state" ]; then
    say "no state folder at $FM_HOME/state (or it is a link); nothing written"
    return 0
  fi
  if [ -L "$dir" ] || ! mkdir -p "$dir" 2>/dev/null; then
    say "state/mate-status could not be made; nothing written"
    return 0
  fi
  fm_lock_try_acquire "$dir/.lock" 2>/dev/null || return 0
  trap 'fm_lock_release "$FM_HOME/state/mate-status/.lock" 2>/dev/null' EXIT
  cmd_pass
}

cmd_tick() {
  local rc=0
  ( FM_EXEC_TIMED_OWNER_PID=$$ fm_exec_timed "$PASS_SECONDS" "$PASS_GRACE" \
      env FM_MATE_STATUS_IN_PASS=1 "$SELF" __pass ) || rc=$?
  case "$rc" in
    0) ;;
    124|137) say "pass stopped after $((PASS_SECONDS + PASS_GRACE)) seconds" ;;
    *) say "pass ended with status $rc" ;;
  esac
  return 0
}

# ------------------------------------------------------------------ look and show

home_arg() {  # <home>: an absolute home with a state folder
  case "${1:-}" in
    /*) ;;
    *) echo "error: name the home as an absolute path" >&2; exit 2 ;;
  esac
  [ -d "$1/state" ] || { echo "error: $1 has no state folder" >&2; exit 1; }
  (cd "$1" && pwd -P)
}

cmd_look() {
  local home since changed=0
  home=$(home_arg "${1:-}") || exit $?
  reading "$home" || { echo "error: $home/.fm-secondmate-home cannot be read" >&2; exit 1; }
  if [ "$R_SKIP" -eq 1 ]; then
    changed=1
  else
    owner_unchanged "$home" || changed=1
  fi
  since=$(since_of "$home" "$R_STATE")
  printf 'mate=%s\nstate=%s\nreason=%s\nsince=%s\nready=%s\nsession=%s\ncommit=%s\naway=%s\nowner_changed=%s\n' \
    "$R_MATE" "$R_STATE" "$R_REASON" "$since" "$R_WORD" "$R_KEY" "$R_COMMIT" "$R_AWAY" "$changed"
}

plist_dir() { printf '%s' "${1:-$HOME/Library/LaunchAgents}"; }

# job_state <label>: loaded, absent, or unknown, from `launchctl print`.
job_state() {
  local err rc=0
  err=$("${FM_MATE_STATUS_LAUNCHCTL:-launchctl}" print "gui/$(id -u)/$1" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'loaded'
  elif [ "$rc" -eq 113 ] || printf '%s' "$err" | grep -qi 'could not find service'; then
    printf 'absent'
  else
    printf 'unknown'
  fi
}

# job_bootout <label>: unload a loaded job and prove it is gone; prints why not.
job_bootout() {
  local lc=${FM_MATE_STATUS_LAUNCHCTL:-launchctl}
  case "$(job_state "$1")" in
    absent) return 0 ;;
    unknown) printf 'launchctl could not say whether %s is loaded' "$1"; return 1 ;;
  esac
  "$lc" bootout "gui/$(id -u)/$1" >/dev/null || { printf 'launchctl could not unload %s' "$1"; return 1; }
  case "$(job_state "$1")" in
    absent) return 0 ;;
    loaded) printf '%s is still loaded after launchctl bootout' "$1" ;;
    *) printf 'launchctl could not say whether %s is unloaded after bootout' "$1" ;;
  esac
  return 1
}

job_label() {  # <home>
  local mate
  mate=$(mate_id "$1") || { echo "error: $1/.fm-secondmate-home cannot be read" >&2; exit 1; }
  printf 'com.firstmate.%s.status' "$mate"
}

cmd_install() {
  local home dir label plist tmp why program
  home=$(home_arg "${1:-}") || exit $?
  dir=$(plist_dir "${2:-}")
  label=$(job_label "$home") || exit 1
  plist="$dir/$label.plist"
  program="$home/bin/fm-mate-status.sh"
  [ -x "$program" ] || { echo "error: $program is not there to run; this home's version has no status job" >&2; exit 1; }
  mkdir -p "$dir" "$home/state/mate-status" || exit 1
  tmp=$(mktemp "$dir/.$label.XXXXXX") || exit 1
  python3 -I - "$tmp" "$label" "$program" "$home" "$PATH" "$home/state/mate-status/launchd.log" "$INTERVAL" <<'PY' \
    || { rm -f -- "$tmp"; exit 1; }
import os, plistlib, sys
path, label, program, home, path_env, log, interval = sys.argv[1:8]
doc = {
    "Label": label,
    "ProgramArguments": [program, "tick"],
    "RunAtLoad": True,
    "StartInterval": int(interval),
    "EnvironmentVariables": {"FM_HOME": home, "PATH": path_env},
    "StandardOutPath": log,
    "StandardErrorPath": log,
}
with open(path, "wb") as fh:
    plistlib.dump(doc, fh)
os.chmod(path, 0o644)
PY
  if ! why=$(job_bootout "$label"); then
    rm -f -- "$tmp"
    echo "error: $why; the installed plist and job are unchanged" >&2
    exit 1
  fi
  mv -f "$tmp" "$plist" || { rm -f -- "$tmp"; echo "error: could not write $plist" >&2; exit 1; }
  "${FM_MATE_STATUS_LAUNCHCTL:-launchctl}" bootstrap "gui/$(id -u)" "$plist" || {
    echo "error: launchctl could not load $plist; it is written but not loaded, so run install again" >&2
    exit 1
  }
  echo "installed: $label runs $program every minute for $home"
}

cmd_remove() {
  local home dir label plist why
  home=$(home_arg "${1:-}") || exit $?
  dir=$(plist_dir "${2:-}")
  label=$(job_label "$home") || exit 1
  plist="$dir/$label.plist"
  if ! why=$(job_bootout "$label"); then
    echo "error: $why; its plist is kept" >&2
    exit 1
  fi
  rm -f -- "$plist"
  [ ! -e "$plist" ] || { echo "error: $label is unloaded, but $plist could not be removed" >&2; exit 1; }
  if [ -e "$home/state/bridge-status.json" ] && [ ! -L "$home/state/bridge-status.json" ]; then
    rm -f -- "$home/state/bridge-status.json" \
      || { echo "error: $label is removed, but $home/state/bridge-status.json could not be" >&2; exit 1; }
  fi
  echo "removed: $label; $home is as it was before install (its readings log is kept)"
}

cmd_show() {
  local home dir label plist program=''
  home=$(home_arg "${1:-}") || exit $?
  dir=$(plist_dir "${2:-}")
  label=$(job_label "$home") || exit 1
  plist="$dir/$label.plist"
  printf 'label: %s\n' "$label"
  printf 'plist: %s%s\n' "$plist" "$([ -f "$plist" ] || printf ' (not there)')"
  if [ -f "$plist" ]; then
    program=$(python3 -I -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["ProgramArguments"][0])' "$plist" 2>/dev/null) \
      || program='(unreadable)'
  fi
  printf 'runs: %s\n' "${program:-(nothing)}"
  printf 'launchd: %s\n' "$(job_state "$label")"
  if [ -f "$home/state/bridge-status.json" ]; then
    python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    s = d["start"]
    print("last reading: %s since %s, written %s" % (s["state"], s["since"], d["written_at"]))
    if s.get("reason"):
        print("reason: %s" % s["reason"])
    print("ready: %s" % d.get("ready"))
except Exception as exc:
    print("last reading: state/bridge-status.json cannot be read (%s)" % exc)' "$home/state/bridge-status.json"
  else
    printf 'last reading: none written\n'
  fi
  if [ -f "$home/state/mate-status/readings.log" ]; then
    log_lines "$home/state/mate-status/readings.log" 0 | tail -n 1 \
      | awk -F '\t' '{ printf "last log line: %s %s session %s commit %s %s %s\n", $1, $2, $3, $4, $5, $6 }'
  fi
}

# ------------------------------------------------------------------ main

dir_arg() {  # parses an optional --dir <dir>
  case "${1:-}" in
    '') printf '' ;;
    --dir) [ -n "${2:-}" ] || { usage >&2; exit 2; }; printf '%s' "$2" ;;
    *) usage >&2; exit 2 ;;
  esac
}

case "${1:-}" in
  -h|--help) usage ;;
  tick) cmd_tick ;;
  __pass) [ "${FM_MATE_STATUS_IN_PASS:-}" = 1 ] || { usage >&2; exit 2; }; cmd_locked_pass ;;
  look) shift; cmd_look "${1:-}" ;;
  install|remove|show)
    cmd=$1
    shift
    home=${1:-}
    [ -n "$home" ] || { usage >&2; exit 2; }
    shift
    dir=$(dir_arg "$@") || exit 2
    "cmd_$cmd" "$home" "$dir"
    ;;
  *) usage >&2; exit 2 ;;
esac
