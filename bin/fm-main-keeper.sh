#!/usr/bin/env bash
# fm-main-keeper.sh - start the main firstmate again when it is gone, and only
# then; write each local home's Bridge status file.
#
# Usage:
#   fm-main-keeper.sh tick                    one pass (what launchd runs)
#   fm-main-keeper.sh install [--dir <dir>]   write and load the LaunchAgent
#   fm-main-keeper.sh unload [--dir <dir>]    unload and remove the LaunchAgent
#   fm-main-keeper.sh stop [--reason <text>]  stop main on purpose
#   fm-main-keeper.sh resume                  end a stop on purpose
#   fm-main-keeper.sh status                  print the keeper's state
#
# Run it in main's home (FM_HOME). A secondmate home is never kept: every
# command there exits 0 doing nothing, because main restarts its second mates.
#
# THE LAUNCHAGENT. `install` writes <dir>/com.firstmate.main.keep.plist
# (default dir ~/Library/LaunchAgents) running `<this script> tick` at login
# and every 120 seconds, with FM_HOME, the installing shell's PATH, and its
# REX_SERVER and REX_BIN_DIR when set, and its output in
# state/main-keeper/launchd.log, then loads it with `launchctl bootstrap
# gui/<uid>`. Only `launchctl print`'s "could not find service" means the job
# is not loaded; any other failure to read it changes nothing. `install`
# writes the new plist beside the old one and puts it in place only after a
# loaded job is proven unloaded. `unload` unloads the job the same way and
# then removes the plist; a bootout that fails, a job still loaded after it,
# or a state that cannot be read is an error and keeps the plist. Both are
# idempotent. FM_KEEPER_LAUNCHCTL names the launchctl to run.
#
# A PASS (`tick`) runs in a child bounded by FM_KEEPER_PASS_SECONDS (300);
# that child takes state/main-keeper/.lock itself, so two passes never overlap
# even when only the outer tick is ended:
#   1. Main's session lock (bin/fm-session-lock-lib.sh fm_session_lock_inspect)
#      held by a live verified harness means main is alive: the keeper never
#      starts, kills, or types into it. If a start of the keeper's is pending
#      and Rex shows the lock's owner does not run inside the window the
#      keeper opened (the window is gone, or its processes were read and the
#      owner's ancestry never meets them), another start won (one typed by
#      hand, say): the keeper closes its own window and records
#      `lost-to-other`. A read that fails proves nothing: the pending start is
#      kept and nothing is closed. If the owner is the keeper's, the start
#      succeeds once `fm-inbox.sh ready` says can_receive.
#      A lock this pass cannot classify is left alone, and nothing is started.
#   2. state/main-keeper/stopped (from `stop`) means do nothing.
#   3. A pending start whose session has not taken the lock waits while its
#      window's agent is alive, up to FM_KEEPER_START_SECONDS (300); a window
#      that closed or holds only a shell, or the time passing, is a failed
#      start (Claude exiting before its session starts is one).
#   4. A session that ends within FM_KEEPER_SHORT_SECONDS (600) of its
#      successful start is recorded once as a short start.
#   5. Three failed or short starts in the last hour, or six in the last 24
#      hours, counted after the latest `reset`, stop the keeper: main is
#      `down` with the reason. The hour (or the day) passing ages them out;
#      a note from the Bridge in main's inbox (request id bridge-*) written
#      since main was last known up before the latest counted start records a
#      `reset` naming that note, and lets it try again; a note is used once.
#   Steps 3 and 6 close the keeper's window or open a new one only while
#   holding state/.lock.acquire (the fence below), after reading main's lock
#   once more; a session that took the lock meanwhile is left alone. A new
#   start is recorded (THE LAUNCH RECORD, below) before Rex is asked for it.
#   6. Otherwise it starts main: Rex's server is started if it is stopped; a
#      tab labeled `firstmate` opens in the Rex session of main's last
#      recorded endpoint (state/supervisor-clear/main.endpoint) while that
#      session exists, else in this home's labeled Rex session; it runs
#      bin/fm-claude-main.sh in main's home with the PATH captured at install,
#      the Claude account main last ran on (state/supervisor-clear/main.endpoint),
#      the wrapper's own model and flags (one given to the wrapper by hand
#      before is not carried over), and one first prompt, sent as an
#      operational-input doorbell so it never reads as typed by the captain. Before it
#      opens, a block carrying main's label that holds only a shell (as Rex
#      restores one) is closed; one with anything else in it stops the start.
#
# THE STATUS FILE. Each pass writes state/bridge-status.json, whole and by
# rename, in main's home and in each local second mate's home
# (data/secondmates.md, no host:) whose config/bridge-chat names a `lead=`.
# The contract is ripplez docs/BOARDS.md "Firstmate and the Bridge: who is
# right about what", version 1: every field is written, null where it has no
# value. `ready` is can_receive, cannot_receive, or unknown from `fm-inbox.sh
# ready`, read for the same lock owner the pass observed (an owner change
# between the two reads reads as not-listening, with no conversation), or null
# when that failed. `conversation` comes from the lock, a version 1
# state/start-page.json (bin/fm-session-start.sh) of the same lock owner with
# a well-formed past `began_at` (any other record reads as not known), and
# bin/fm-context-size.sh on main's own endpoint record or on main's record of
# the second mate (state/<id>.meta). A second mate is never `starting` or
# `stopped`: the keeper does not start mates.
#
# `stop` writes state/main-keeper/stopped first, closes a pending start of the
# keeper's, then sends SIGTERM to the lock's verified live harness pid and
# waits up to FM_KEEPER_STOP_SECONDS (30) for it to go. Only `stop` ever
# signals main, and it is only ever run by hand. `resume` removes the marker;
# the next pass starts main if it is still gone.
#
# State in state/main-keeper/: starts.log (`<epoch> <event> <detail>`, events
# started, ok, failed, short, lost-to-other, reset, stopped, resumed; newest
# 500 lines; a line that is not whole is ignored and dropped, see valid_log),
# pending, last-ok, alive-at, stopped, since.<mate>, .lock.
# docs/configuration.md "Main keeper" owns the operator contract.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="$FM_HOME/state"
export FM_HOME FM_ROOT STATE
DIR="$STATE/main-keeper"
LOG="$DIR/starts.log"
LABEL=com.firstmate.main.keep
TAB=firstmate
START_SECONDS=${FM_KEEPER_START_SECONDS:-300}
SHORT_SECONDS=${FM_KEEPER_SHORT_SECONDS:-600}
LISTEN_SECONDS=${FM_KEEPER_LISTEN_SECONDS:-600}
STOP_SECONDS=${FM_KEEPER_STOP_SECONDS:-30}
FIRST_PROMPT='The main keeper started this session because the last one had ended. Take the helm from the session-start report.'

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

now() { date +%s; }
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# The start log is the keeper's retry state. A line counts only when it is a
# whole record of its own event: an epoch of digits no later than five minutes
# from now, then an event with the fields that event is always written with
# (valid_log's table below). Anything else - a torn or truncated row, a last
# line with no newline, a hand edit, an event this keeper does not write, a
# clock that ran ahead - is ignored by every reader and dropped by the next
# write, which rewrites the whole log to a temporary file and renames it over
# the old one, so a reader never sees half a line.
valid_log() {
  local whole
  [ -f "$LOG" ] || return 0
  # Lines before the last newline are the only ones the writer finished.
  whole=$(wc -l < "$LOG" 2>/dev/null | tr -d ' ')
  case "$whole" in ''|*[!0-9]*) return 0 ;; esac
  awk -v now="$(now)" -v whole="$whole" '
    NR > whole { exit }
    $1 !~ /^[0-9]+$/ || $1 > now + 300 { next }
    ($2 == "failed" || $2 == "short") && NF >= 4 && $3 ~ /^[0-9]+$/ { print; next }
    ($2 == "ok") && NF == 4 && $3 == "pid" && $4 ~ /^[0-9]+$/ { print; next }
    ($2 == "lost-to-other") && NF >= 4 && $3 == "pid" && $4 ~ /^[0-9]+$/ { print; next }
    ($2 == "started" || $2 == "closed-shell") && NF == 3 { print; next }
    ($2 == "reset") && NF == 3 && $3 ~ /[.]note$/ { print; next }
    ($2 == "stopped") && NF >= 2 { print; next }
    ($2 == "resumed" || $2 == "rex-server-started") && NF == 2 { print; next }
  ' "$LOG" 2>/dev/null
}

log_event() {  # <event> [detail]
  local tmp
  mkdir -p "$DIR" || return 1
  tmp=$(mktemp "$DIR/.log.XXXXXX") || return 1
  if { valid_log; printf '%s %s %s\n' "$(now)" "$1" "$(printf '%s' "${2:-}" | tr '\n' ' ')"; } \
    | tail -n 500 > "$tmp" && mv -f "$tmp" "$LOG"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

kv() {  # <file> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

# ------------------------------------------------------------------ lock and readiness

# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

# ready_json <home>: `fm-inbox.sh ready` for that home, or nothing on failure.
ready_json() {
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_SUPERVISION_MODEL \
    FM_HOME="$1" "$SCRIPT_DIR/fm-inbox.sh" ready 2>/dev/null
}

# ready_for <home> <owner-pid>: sets READY_JSON to `fm-inbox.sh ready` for
# that home, read for the same lock owner this pass observed. When its own lock
# read names another owner it is read once more, and if it still does,
# READY_JSON is empty and READY_SPLIT=1: readiness from one owner is never
# reported for another.
READY_SPLIT=0
READY_JSON=
ready_for() {
  local json n
  READY_SPLIT=0
  READY_JSON=
  for n in 1 2; do
    json=$(ready_json "$1")
    if printf '%s' "$json" | python3 -I -c '
import json, sys
try:
    row = json.load(sys.stdin)
    pid = row["lock"]["pid"]
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(pid, int) and not isinstance(pid, bool) and str(pid) == sys.argv[1] else 1)' "$2" 2>/dev/null; then
      READY_JSON=$json
      return 0
    fi
    [ "$n" -eq 2 ] || sleep 1
  done
  READY_SPLIT=1
}

# ready_word <json>: can_receive | cannot_receive | unknown, or empty.
ready_word() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
try:
    v = json.load(sys.stdin).get("can_receive")
except Exception:
    sys.exit(0)
print("can_receive" if v is True else "cannot_receive" if v is False else "unknown")' 2>/dev/null
}

# not_listening_reason <json>: plain words for why a live session can't take work.
not_listening_reason() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
try:
    row = json.load(sys.stdin)
except Exception:
    row = {}
reason = (row.get("wake_consumer") or {}).get("reason")
words = {
    "stale-beacon": "its session is alive, but its watcher has not checked in for over five minutes",
    "no-beacon": "its session is alive, but no watcher has started",
    "no-watcher": "its session is alive, but no watcher is running",
    "supervision-model-unknown-for-home": "its session is alive, but how it is supervised could not be read",
}
print(words.get(reason, "its session is alive, but whether it can take work is not known"))' 2>/dev/null \
    || printf 'its session is alive, but whether it can take work is not known'
}

# lock_owner <home>: sets OWNER_STATE to alive|gone|unclear, OWNER_PID, and,
# for a live owner, OWNER_INC: its process start time (fm_pid_start_time),
# which names this process and no later one reusing its pid.
OWNER_STATE=unclear
OWNER_PID=
OWNER_INC=
lock_owner() {
  fm_session_lock_inspect "$1/state"
  OWNER_PID=$FM_LOCK_INSPECT_PID
  OWNER_INC=
  if [ "$FM_LOCK_INSPECT_STATE" = held ]; then
    OWNER_STATE=alive
    OWNER_INC=$(fm_pid_start_time "$OWNER_PID" 2>/dev/null) || OWNER_INC=
  elif [ "$FM_LOCK_INSPECT_LIVE_HARNESS" = false ]; then
    # free, stale (the pid is gone, or names a process newer than the lock),
    # or a recorded pid now reused by something that is not a harness.
    OWNER_STATE=gone
  else
    OWNER_STATE=unclear
  fi
}

# THE FENCE. state/.lock.acquire is the session lock's own claim lock: every
# session takes it before it writes state/.lock (bin/fm-lock.sh). The keeper
# holds it, through the same owner-checked lock helpers, around every close of
# a window and around opening a new one, so no session can publish the lock
# between the keeper's last read of it and that close or start. A session's
# start waits for the fence, so the keeper holds it for at most
# FM_KEEPER_FENCE_HOLD_SECONDS (45), well inside a start's own deadline: every
# Rex call made while it is held runs bounded (fenced_op), and one that would
# not fit in what is left is not made - that close or start waits for the
# next pass. Both the hold and each call's bound are measured on the
# monotonic clock (fence_clock, fm_exec_timed), so a wall-clock step cannot
# stretch them.
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
STATE="$FM_HOME/state"
FENCE="$STATE/.lock.acquire"
FENCE_HELD=0
FENCE_AT=0
FENCE_HOLD_SECONDS=${FM_KEEPER_FENCE_HOLD_SECONDS:-45}
OP_SECONDS=${FM_KEEPER_REX_OP_SECONDS:-15}
# fence_clock: whole seconds on the monotonic clock, so a wall-clock step
# while the fence is held never stretches its hold; it fails when there is no
# monotonic clock to read, and then no fenced operation is made.
fence_clock() {
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC \
    -e 'printf "%d\n", clock_gettime(CLOCK_MONOTONIC)' 2>/dev/null
}
fence_take() {
  [ "$FENCE_HELD" -eq 0 ] || return 0
  fm_lock_acquire_wait_max "$FENCE" "${FM_KEEPER_FENCE_SECONDS:-20}" || return 1
  FENCE_HELD=1
  FENCE_AT=$(fence_clock) || FENCE_AT=
}
fence_release() {
  [ "$FENCE_HELD" -eq 1 ] || return 0
  fm_lock_release "$FENCE"
  FENCE_HELD=0
}

# bounded_op <op> <args...>: one keeper operation (op_dispatch) in a child of
# this process bounded to OP_SECONDS, killed with its process group at the
# bound or as soon as this process is gone (fm_exec_timed's owner watch), so
# it never outlives the pass that holds the locks. Prints the op's output.
bounded_op() {
  ( FM_EXEC_TIMED_OWNER_PID=$$ fm_exec_timed "$OP_SECONDS" 2 \
      env FM_KEEPER_IN_PASS=1 "$SCRIPT_DIR/fm-main-keeper.sh" __op "$@" )
}

# fenced_op <op> <args...>: bounded_op while the fence is held, only when it
# fits in what is left of the fence's hold; returns 125 when it does not.
fenced_op() {
  local at
  [ "$FENCE_HELD" -eq 1 ] || return 125
  case "$FENCE_AT" in ''|*[!0-9]*) return 125 ;; esac
  at=$(fence_clock) || return 125
  case "$at" in ''|*[!0-9]*) return 125 ;; esac
  [ "$at" -ge "$FENCE_AT" ] || return 125
  [ $(( at - FENCE_AT + OP_SECONDS )) -le "$FENCE_HOLD_SECONDS" ] || return 125
  bounded_op "$@"
}

# ------------------------------------------------------------------ Rex

rex_loaded=0
rex_load() {
  [ "$rex_loaded" -eq 0 ] || return 0
  unset REX_SESSION REX_BLOCK
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" || return 1
  fm_backend_source rex || return 1
  rex_loaded=1
}

# owner_in_block <pid> <target>: prints `in` when <pid> or one of its
# ancestors is a process of the block, `out` only on positive evidence that it
# is not (Rex says the block is gone, or the block's processes were read in
# full - at least one, with any harness below a shell foreground - and the
# pid's whole ancestry was walked without meeting one), and `unknown`
# otherwise: a failed read, an empty process view, or a harness search below a
# shell that failed. Only `out` lets a pass close the block it opened.
owner_in_block() {
  local pid=$1 chain below live n=0 parent
  if ! fm_backend_rex_process_chain "$2"; then
    if [ "${FM_BACKEND_REX_READ_CLASS:-}" = missing ]; then
      printf 'out'
    else
      printf 'unknown'
    fi
    return 0
  fi
  chain=$(printf '%s\n' "$FM_BACKEND_REX_CHAIN" | cut -f2 | grep -E '^[0-9]+$')
  [ -n "$chain" ] || { printf 'unknown'; return 0; }
  below=$(fm_backend_rex_shell_harness_pids) || { printf 'unknown'; return 0; }
  live=$(printf '%s\n%s\n' "$chain" "$below" | grep -E '^[0-9]+$')
  while [ "$n" -lt 64 ]; do
    case "$pid" in ''|*[!0-9]*) printf 'unknown'; return 0 ;; 0|1) printf 'out'; return 0 ;; esac
    if printf '%s\n' "$live" | grep -qx "$pid"; then
      printf 'in'
      return 0
    fi
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$parent" in ''|*[!0-9]*) printf 'unknown'; return 0 ;; esac
    pid=$parent
    n=$((n + 1))
  done
  printf 'unknown'
}

close_block() {  # <target>
  fm_backend_rex_kill "$1" >/dev/null 2>&1
}

# op_dispatch <op> <args...>: what bounded_op runs, in its own process.
#   state <target>          the block's agent state
#   where <pid> <target>    owner_in_block
#   close <target>          close the block; fails unless it is gone
#   shut <target>           the same, leaving its session alone (for a caller
#                           already holding the Rex session lock, which
#                           retiring an emptied session takes)
#   view <session>          the session's view
#   labeled <session> <name> ids of the session's blocks labeled <name>
#   rex <args...>           one rex CLI call
#   owner <home>            lock_owner's state, pid and start time, a line each
op_dispatch() {
  local op=${1:-} out
  shift || true
  if [ "$op" = owner ]; then
    lock_owner "$1"
    printf '%s\n%s\n%s\n' "$OWNER_STATE" "$OWNER_PID" "$OWNER_INC"
    return 0
  fi
  rex_load || return 1
  case "$op" in
    state) fm_backend_rex_agent_state "$1" ;;
    where) owner_in_block "$1" "$2" ;;
    close) close_block "$1" ;;
    shut)
      fm_backend_rex_parse_target "$1" || return 1
      fm_backend_rex_cli block close -s "$FM_BACKEND_REX_SESSION" "$FM_BACKEND_REX_BLOCK" >/dev/null 2>&1 || true
      [ "$(fm_backend_rex_block_presence "$1")" = missing ]
      ;;
    view) fm_backend_rex_session_view "$1" ;;
    labeled)
      out=$(fm_backend_rex_session_view "$1") || return 1
      printf '%s' "$out" | jq -r --arg n "$2" '(.windows // [])[]?.layers[]?.blocks[]? | select(.label == $n) | .block_id'
      ;;
    rex) fm_backend_rex_cli "$@" ;;
    *) return 2 ;;
  esac
}

# ------------------------------------------------------------------ limits

# counted_since: the epoch of the latest reset, or 0.
counted_since() {
  valid_log | awk '$2 == "reset" { t = $1 } END { print t + 0 }'
}

# limit_reason: prints why the keeper is held back, or nothing.
limit_reason() {
  local t since hour day
  [ -f "$LOG" ] || return 0
  t=$(now)
  since=$(counted_since)
  hour=$(valid_log | awk -v s="$since" -v c=$((t - 3600)) '($2 == "failed" || $2 == "short") && $1 > s && $1 > c { n++ } END { print n + 0 }')
  day=$(valid_log | awk -v s="$since" -v c=$((t - 86400)) '($2 == "failed" || $2 == "short") && $1 > s && $1 > c { n++ } END { print n + 0 }')
  if [ "$hour" -ge 3 ]; then
    printf 'it failed to start %s times in the last hour, so the keeper stopped trying until the hour passes; write anything in its chat and it tries again' "$hour"
  elif [ "$day" -ge 6 ]; then
    printf 'it failed to start %s times in the last day, so the keeper stopped trying until the day passes; write anything in its chat and it tries again' "$day"
  fi
}

# A failed or short start is logged as `<epoch> failed|short <down> <detail>`,
# where <down> is when main was last known to be up: the start's own time for
# a start that never took the lock, and the last pass that saw the session
# alive (state/main-keeper/alive-at) for a short start. A note the captain
# sent after that moment is a request to try again, even when the pass that
# counted the failure ran later.

# last_down: <down> of the latest failed or short start after the latest
# reset, or 0.
last_down() {
  valid_log | awk -v s="$(counted_since)" '($2 == "failed" || $2 == "short") && $1 > s { t = ($3 ~ /^[0-9]+$/) ? $3 : $1 } END { print t + 0 }'
}

# bridge_note_since <epoch>: prints the name of a note from the Bridge in
# main's inbox written at or after <epoch> that no earlier reset used.
bridge_note_since() {
  local f name
  for f in "$STATE"/inbox/*.note "$STATE"/inbox/handled/*.note; do
    [ -f "$f" ] || continue
    name=${f##*/}
    case "$(sed -n '/^--$/q;s/^request_id=//p' "$f" | head -n 1)" in bridge-*) ;; *) continue ;; esac
    [ "$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo 0)" -ge "$1" ] || continue
    valid_log | awk -v n="$name" '$2 == "reset" && $3 == n { found = 1 } END { exit !found }' && continue
    printf '%s' "$name"
    return 0
  done
  return 1
}

alive_at() {
  local a
  a=$(cat "$DIR/alive-at" 2>/dev/null)
  case "$a" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$a" ;; esac
}

# ------------------------------------------------------------------ starting main

# THE LAUNCH RECORD. state/main-keeper/pending is written, and read back,
# before Rex is asked for a window, naming the launch (`launch=<id>`; the
# window is created labeled `firstmate-k<id>`) and the session asked
# (`session=`, empty for a new session of this home's label). Once Rex's
# answer names the block, `target=` and `window=` are added and, only once
# that is recorded, the window is relabeled `firstmate`. A pass that finds a record with no target looks for
# that label (pending_resolve), and gets one of three answers: found, the
# record is completed; no such window - every view Rex returned with exit 0,
# parsed, had its windows list, and the label is not in it - once
# LAUNCH_GRACE_SECONDS have passed, Rex made no window and it is a failed
# start; anything else (a failed call, or a reply cut short, empty, not JSON,
# or with no windows list) is not known, past the grace period too: the record
# stays, no window is asked for, and the status file says why. So a lost or late
# answer never leads to a second window, and a record that cannot be written
# means no window is asked for.
LAUNCH_GRACE_SECONDS=${FM_KEEPER_LAUNCH_GRACE_SECONDS:-60}

write_pending() {  # <key=value lines>
  local launch
  launch=$(printf '%s\n' "$1" | sed -n 's/^launch=//p')
  { printf '%s\n' "$1" > "$DIR/.pending.tmp" && mv -f "$DIR/.pending.tmp" "$DIR/pending"; } 2>/dev/null \
    && [ -n "$launch" ] && [ "$(kv "$DIR/pending" launch)" = "$launch" ] && return 0
  rm -f -- "$DIR/.pending.tmp" 2>/dev/null
  return 1
}

# finish_window <session> <window> <block>: label the window and the block as
# main's, outside the fence; a failure only leaves the launch label showing.
finish_window() {
  bounded_op rex window rename -s "$1" "$2" "$TAB" >/dev/null 2>&1 || true
  bounded_op rex block rename -s "$1" "$3" "$(fm_backend_rex_scoped_name "$TAB")" >/dev/null 2>&1 || true
}

# pending_resolve: for a launch record with no target, look for its window.
# Returns 0 when the record has (or now has) a target, 1 when every candidate
# session was read and none holds it, and 2 when that is not known. Only a
# view Rex returned with exit 0 that parsed and has its windows list counts
# as read; a reply cut short, empty, not JSON, or with no windows list is not
# known, so it never lets a lost launch be taken for one that failed.
pending_resolve() {
  local launch session at sessions sid view found wid bid unread=0
  [ -z "$(kv "$DIR/pending" target)" ] || return 0
  launch=$(kv "$DIR/pending" launch)
  session=$(kv "$DIR/pending" session)
  at=$(kv "$DIR/pending" at)
  [ -n "$launch" ] || return 1
  rex_load || return 2
  if [ -n "$session" ]; then
    sessions=$session
  else
    sessions=$(fm_backend_rex_home_sessions "$(fm_backend_rex_home_label)") || return 2
  fi
  for sid in $sessions; do
    if ! view=$(bounded_op view "$sid"); then
      unread=1
      continue
    fi
    if ! found=$(printf '%s' "$view" | jq -er --arg l "$TAB-k$launch" '
        if type == "object" and (.windows | type) == "array" then
          ([.windows[] | select(type == "object" and .label == $l)
            | [(.window_id // ""), ([.layers[]?.blocks[]?.block_id][0] // "")] | join(" ")][0]
           // "none") | "window \(.)"
        else error("no windows list") end' 2>/dev/null) \
      || [ "$(printf '%s\n' "$found" | grep -c .)" -ne 1 ]; then
      unread=1
      continue
    fi
    found=${found#window }
    [ "$found" != none ] || continue
    read -r wid bid <<<"$found"
    [ -n "$bid" ] || { unread=1; continue; }
    write_pending "$(printf 'at=%s\nlaunch=%s\nsession=%s\ntarget=%s\nwindow=%s' \
      "${at:-$(now)}" "$launch" "$session" "$(fm_backend_rex_target "$sid" "$bid")" "$wid")" || return 2
    finish_window "$sid" "$wid" "$bid"
    return 0
  done
  [ "$unread" -eq 0 ] || return 2
  return 1
}

# log_closed <block ids>: log each leftover shell window start_main closed,
# once the fence is released.
log_closed() {
  local husk
  for husk in $1; do log_event closed-shell "$husk"; done
}

# start_main: open main's tab and record the pending start. Sets DOWN_REASON
# and returns 1 when it could not start, and returns 2 when a live session
# took main's lock first (read again under the fence just before opening).
DOWN_REASON=
start_main() {
  local endpoint sid='' label name husks husk closed='' state out wid bid target cmd account rc prompt launch pending
  rex_load || { DOWN_REASON="the Rex adapter could not be loaded"; return 1; }
  fm_backend_rex_tool_check >/dev/null 2>&1 || { DOWN_REASON="the rex command or jq was not found"; return 1; }
  if ! fm_backend_rex_read api call server.status >/dev/null 2>&1; then
    fm_backend_rex_cli server start >/dev/null 2>&1 || true
    fm_backend_rex_read api call server.status >/dev/null 2>&1 \
      || { DOWN_REASON="Rex's server was stopped and could not be started"; return 1; }
    log_event rex-server-started
  fi
  # The first prompt is Firstmate's operational input, not the captain's:
  # Claude drops the invisible envelope mark from a launch prompt, so it goes
  # as the constant doorbell naming a record in this home's operational inbox
  # (bin/fm-operational-input.sh record), which the dialog mirror and the
  # Bridge chat recognize and never show as typed by the captain. Writing the
  # record also cleans out old ones, a walk with no bound, so it is written
  # here, before any lock is taken; a record left unused is cleaned out later.
  if ! prompt=$(printf '%s' "$FIRST_PROMPT" \
    | env FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-operational-input.sh" record session-start 2>/dev/null) \
    || [ -z "$prompt" ]; then
    DOWN_REASON="the keeper could not record main's first prompt as operational input"
    return 1
  fi
  endpoint="$STATE/supervisor-clear/main.endpoint"
  account=ordinary
  if [ -f "$endpoint" ]; then
    account=$(kv "$endpoint" account)
    if [ "$(kv "$endpoint" backend)" = rex ]; then
      target=$(kv "$endpoint" target)
      sid="session:${target%%:*}"
      fm_backend_rex_session_view "$sid" >/dev/null 2>&1 || sid=
    fi
  fi
  fm_backend_rex_session_lock || { DOWN_REASON="the Rex session lock could not be taken"; return 1; }
  if [ -z "$sid" ]; then
    label=$(fm_backend_rex_home_label)
    out=$(fm_backend_rex_home_sessions "$label") || {
      fm_backend_rex_session_unlock
      DOWN_REASON="Rex's sessions could not be read"
      return 1
    }
    case "$(printf '%s' "$out" | grep -c .)" in
      0) ;;
      1) sid=$out ;;
      *)
        fm_backend_rex_session_unlock
        DOWN_REASON="several Rex sessions carry this home's label, so the keeper will not guess which"
        return 1
        ;;
    esac
  fi
  # Everything the start needs is worked out before the fence is taken, so
  # that under it only bounded steps run: the lock's re-read and every Rex
  # call as fenced_ops, and the few-byte write of the launch record into this
  # home's own state folder, the same kind of step as taking the fence itself.
  # Logging, which reads the whole start log, and parsing Rex's answers wait
  # until the fence is released.
  name=$(fm_backend_rex_scoped_name "$TAB")
  label=$(fm_backend_rex_home_label)
  cmd=(/usr/bin/env "PATH=$PATH" "FM_HOME=$FM_HOME")
  case "$account" in ordinary|'') ;; *) cmd+=("CLAUDE_CONFIG_DIR=$account") ;; esac
  cmd+=("$FM_ROOT/bin/fm-claude-main.sh" "$prompt")
  launch="$(now)$$${RANDOM}"
  pending=$(printf 'at=%s\nlaunch=%s\nsession=%s' "$(now)" "$launch" "$sid")
  if ! still_no_owner; then
    fm_backend_rex_session_unlock
    if [ "$FENCE_FAILED" -eq 1 ]; then
      DOWN_REASON="the session lock's claim stayed busy, so the keeper did not start main"
      return 1
    fi
    [ "$OWNER_STATE" = alive ] && return 2
    if [ "$OWNER_READ_FAILED" -eq 1 ]; then
      DOWN_REASON="main's session lock could not be read in time under its claim, so the keeper did not start main"
      return 1
    fi
    DOWN_REASON="its session lock is held by a process that could not be identified"
    return 1
  fi
  # Under the fence no session can take main's lock. A block carrying main's
  # label is read here, and closed only while it still holds a bare shell.
  if [ -n "$sid" ]; then
    husks=$(fenced_op labeled "$sid" "$name") || {
      fence_release
      fm_backend_rex_session_unlock
      DOWN_REASON="Rex session $sid could not be read"
      return 1
    }
    while IFS= read -r husk; do
      [ -n "$husk" ] || continue
      state=$(fenced_op state "$(fm_backend_rex_target "$sid" "$husk")") || state=unreadable
      case "$state" in
        missing) continue ;;
        dead)
          fenced_op shut "$(fm_backend_rex_target "$sid" "$husk")" >/dev/null 2>&1 || {
            fence_release
            fm_backend_rex_session_unlock
            log_closed "$closed"
            DOWN_REASON="a leftover window labeled as main could not be closed"
            return 1
          }
          closed="$closed $husk"
          ;;
        *)
          fence_release
          fm_backend_rex_session_unlock
          log_closed "$closed"
          DOWN_REASON="a window labeled as main is open with something other than a shell in it ($state), so the keeper will not start a second"
          return 1
          ;;
      esac
    done <<EOF
$husks
EOF
  fi
  if ! write_pending "$pending"; then
    fence_release
    fm_backend_rex_session_unlock
    log_closed "$closed"
    DOWN_REASON="the keeper could not record the start it was about to make, so it made none"
    return 1
  fi
  rc=0
  if [ -n "$sid" ]; then
    out=$(fenced_op rex window new -s "$sid" "$TAB-k$launch" --focus=false --cwd "$FM_HOME" --shell none --json -- "${cmd[@]}" 2>/dev/null) || rc=$?
  else
    out=$(fenced_op rex new "$label" --window "$TAB-k$launch" --cwd "$FM_HOME" --shell none --json -- "${cmd[@]}" 2>/dev/null) || rc=$?
  fi
  fence_release
  fm_backend_rex_session_unlock
  log_closed "$closed"
  log_event started "launch:$launch"
  if [ -n "$sid" ]; then
    wid=$(printf '%s' "$out" | jq -r '.window_id // empty' 2>/dev/null)
    bid=$(printf '%s' "$out" | jq -r '.block_ids[0] // empty' 2>/dev/null)
  else
    sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
    wid=$(printf '%s' "$out" | jq -r '.initial_windows[0].window_id // empty' 2>/dev/null)
    bid=$(printf '%s' "$out" | jq -r '.initial_windows[0].block_ids[0] // empty' 2>/dev/null)
  fi
  if [ "$rc" -ne 0 ] || [ -z "$bid" ] || [ -z "$sid" ]; then
    # Rex's answer was lost or refused: the launch record stays, and a later
    # pass finds the window by its label or counts the failed start.
    return 0
  fi
  write_pending "$(printf 'at=%s\nlaunch=%s\nsession=%s\ntarget=%s\nwindow=%s' \
    "$(kv "$DIR/pending" at)" "$launch" "$(kv "$DIR/pending" session)" "$(fm_backend_rex_target "$sid" "$bid")" "$wid")" \
    || return 0  # Unrecorded: the window keeps its launch label, so a later pass finds it.
  finish_window "$sid" "$wid" "$bid"
  return 0
}

# ------------------------------------------------------------------ the status file

# since_for <mate> <state>: the epoch the mate came into <state>.
since_for() {
  local f="$DIR/since.$1" old_state old_at
  if [ -f "$f" ]; then
    read -r old_state old_at < "$f" || true
    if [ "$old_state" = "$2" ] && [ -n "${old_at:-}" ]; then
      printf '%s' "$old_at"
      return 0
    fi
  fi
  old_at=$(now)
  printf '%s %s\n' "$2" "$old_at" > "$f"
  printf '%s' "$old_at"
}

# write_status <home> <mate> <state> <reason> <ready-word> <lock-pid|''>
#   <lock-pid's start time|''> <context-record|''>
# The conversation is one observation of one process: start-page.json is read
# once, and it, the readiness word, and the context size count only when, after
# all of them were read, the lock still names the same pid and that pid the
# same process start time, which the record must carry too. Otherwise the
# conversation reads as not known and readiness as unknown.
write_status() {
  local home=$1 mate=$2 state=$3 reason=$4 word=$5 pid=$6 inc=$7 record=$8 since ctx='' page=''
  [ -d "$home/state" ] && [ ! -L "$home/state" ] || return 0
  [ ! -L "$home/state/bridge-status.json" ] || return 0
  since=$(since_for "$mate" "$state")
  if [ -n "$pid" ]; then
    if [ -f "$home/state/start-page.json" ] && [ ! -L "$home/state/start-page.json" ]; then
      page=$(head -c 4096 "$home/state/start-page.json" 2>/dev/null) || page=
    fi
    if [ -n "$record" ] && [ -f "$record" ]; then
      ctx=$("$SCRIPT_DIR/fm-context-size.sh" "$record" 2>/dev/null || true)
    fi
    if [ -z "$inc" ] || [ "$(cat "$home/state/.lock" 2>/dev/null)" != "$pid" ] \
      || [ "$(fm_pid_start_time "$pid" 2>/dev/null)" != "$inc" ]; then
      pid='' inc='' page='' ctx=''
      [ -z "$word" ] || word=unknown
    fi
  fi
  python3 -I - "$home/state" "$mate" "$state" "$reason" "$since" "$word" "$pid" "$ctx" "$inc" "$page" <<'PY'
import calendar, json, os, sys, tempfile, time
state_dir, mate, state, reason, since, word, pid, ctx, inc, page = sys.argv[1:11]
now = int(time.time())
def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
since_t = min(int(since), now) if since.isdigit() else now
conversation = None
if pid.isdigit():
    began = read_page = tokens = percent = None
    try:
        record = json.loads(page)
        # Only a version 1 record (the integer 1) of this very lock owner -
        # the same pid and the same process start time - counts, and only
        # fields of the right shape: a time not after now as ISO 8601 UTC, and
        # a true or false read. Anything else reads as not known.
        v, lp = record.get("v"), record.get("lock_pid")
        if (type(v) is int and v == 1 and type(lp) is int and lp == int(pid)
                and inc and record.get("lock_start") == inc):
            b = record.get("began_at")
            if isinstance(b, str) and len(b) == 20:
                try:
                    bt = calendar.timegm(time.strptime(b, "%Y-%m-%dT%H:%M:%SZ"))
                    if bt <= now:
                        began = b
                except ValueError:
                    pass
            rp = record.get("read_page")
            read_page = rp if isinstance(rp, bool) else None
    except (OSError, ValueError, AttributeError, OverflowError, TypeError):
        pass
    try:
        row = json.loads(ctx) if ctx else {}
        t, p = row.get("tokens"), row.get("percentage")
        if row.get("status") == "read" and isinstance(t, int) and not isinstance(t, bool) and t >= 0:
            tokens = t
        if row.get("status") == "read" and isinstance(p, (int, float)) and not isinstance(p, bool) and 0 <= p <= 100:
            percent = p
    except (ValueError, AttributeError):
        pass
    conversation = {"began_at": began, "read_page": read_page,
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
PY
}

home_lead() {  # <home>
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$1" python3 -I "$SCRIPT_DIR/fm-bridge-chat.py" lead 2>/dev/null
}

# mate_status <id> <home>: one local second mate's status file.
mate_status() {
  local id=$1 home=$2 lead json word state reason pid=''
  lead=$(home_lead "$home") || return 0
  [ -n "$lead" ] || return 0
  lock_owner "$home"
  READY_SPLIT=0
  if [ "$OWNER_STATE" = alive ]; then
    ready_for "$home" "$OWNER_PID"
    json=$READY_JSON
  else
    json=$(ready_json "$home")
  fi
  word=$(ready_word "$json")
  case "$OWNER_STATE" in
    alive)
      pid=$OWNER_PID
      if [ "$READY_SPLIT" -eq 1 ]; then
        pid='' word=unknown
        state=not-listening reason="its session lock changed hands while it was being read"
      elif [ "$word" = can_receive ]; then
        state=working reason=
      else
        state=not-listening reason=$(not_listening_reason "$json")
      fi
      ;;
    gone) state=down reason="no session holds its lock; main restarts its second mates" ;;
    *) state=not-listening reason="its session lock is held by a process that could not be identified" ;;
  esac
  write_status "$home" "$lead" "$state" "$reason" "$word" "$pid" "$OWNER_INC" "$STATE/$id.meta"
}

mates_status() {
  local reg="$FM_HOME/data/secondmates.md" line
  [ -f "$reg" ] && [ ! -L "$reg" ] || return 0
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "- "*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
    case "$SECONDMATE_REGISTRY_HOME" in /*) ;; *) continue ;; esac
    [ -d "$SECONDMATE_REGISTRY_HOME/state" ] || continue
    mate_status "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME"
  done < "$reg"
}

# ------------------------------------------------------------------ one pass

# alive_pass: main's lock has a live owner (lock_owner just said so). Sets
# state, reason, pid, json, and word.
alive_pass() {
  local where sampled lost
  pid=$OWNER_PID
  printf '%s\n' "$t" > "$DIR/.alive-at.tmp" && mv -f "$DIR/.alive-at.tmp" "$DIR/alive-at"
  ready_for "$FM_HOME" "$OWNER_PID"
  json=$READY_JSON
  if [ "$READY_SPLIT" -eq 1 ]; then
    # The lock changed hands while it was being read: report nothing about a
    # conversation or readiness that may belong to another owner.
    word=unknown pid=
    state=not-listening reason="its session lock changed hands while it was being read"
    return 0
  fi
  word=$(ready_word "$json")
  if [ -f "$DIR/pending" ]; then
    [ -n "$(kv "$DIR/pending" target)" ] || pending_resolve || true
    target=$(kv "$DIR/pending" target)
    pending_at=$(kv "$DIR/pending" at)
    where=unknown
    if [ -n "$target" ] && rex_load; then
      where=$(bounded_op where "$OWNER_PID" "$target") || where=unknown
    fi
    case "$where" in
      in)
        if [ "$word" = can_receive ]; then
          log_event ok "pid $OWNER_PID"
          printf 'at=%s\npid=%s\n' "$t" "$OWNER_PID" > "$DIR/last-ok"
          rm -f -- "$DIR/pending"
          state=working reason=
        elif [ $((t - ${pending_at:-0})) -lt "$LISTEN_SECONDS" ]; then
          state=starting reason=
        else
          state=not-listening reason=$(not_listening_reason "$json")
        fi
        ;;
      out)
        # Another session won. Under the fence the lock cannot change hands,
        # so the owner and where it runs are read once more there, and the
        # keeper's window is closed only while both still hold.
        # The log is written, and the record dropped, after the fence is
        # released: logging reads the whole start log.
        sampled=$OWNER_PID
        if fence_take; then
          lost=0
          fenced_lock_owner "$FM_HOME"
          if [ "$OWNER_STATE" = alive ] && [ "$OWNER_PID" = "$sampled" ] \
            && [ "$(fenced_op where "$OWNER_PID" "$target")" = out ] \
            && fenced_op close "$target" >/dev/null 2>&1; then
            lost=1
          fi
          fence_release
          OWNER_PID=$sampled
          if [ "$lost" -eq 1 ]; then
            log_event lost-to-other "pid $OWNER_PID holds the lock"
            rm -f -- "$DIR/pending"
          fi
        fi
        ;;
      *)
        # Which window the owner runs in could not be read: keep the pending
        # start, close nothing, and decide on a later pass.
        if [ "$word" != can_receive ] && [ $((t - ${pending_at:-0})) -lt "$LISTEN_SECONDS" ]; then
          state=starting reason=
        fi
        ;;
    esac
  fi
  if [ -z "${state:-}" ]; then
    if [ "$word" = can_receive ]; then
      state=working reason=
    else
      state=not-listening reason=$(not_listening_reason "$json")
    fi
  fi
}

# still_no_owner: take the fence and read main's lock again. True, with the
# fence held, only when the lock still has no live owner; otherwise the fence
# is released (FENCE_FAILED=1 when it could not be taken at all).
FENCE_FAILED=0
still_no_owner() {
  FENCE_FAILED=0
  fence_take || { FENCE_FAILED=1; return 1; }
  fenced_lock_owner "$FM_HOME"
  [ "$OWNER_STATE" = gone ] && return 0
  fence_release
  return 1
}

# fenced_lock_owner <home>: lock_owner, read under the fence as a fenced_op
# (it reads processes, which can stall), so it is bounded like a Rex call.
# A read that fails or does not fit leaves OWNER_STATE unclear and
# OWNER_READ_FAILED=1, which never counts as a lock with no owner.
OWNER_READ_FAILED=0
fenced_lock_owner() {
  local out st pid inc
  OWNER_READ_FAILED=0
  OWNER_STATE=unclear OWNER_PID='' OWNER_INC=''
  if out=$(fenced_op owner "$1"); then
    { IFS= read -r st; IFS= read -r pid; IFS= read -r inc; } <<<"$out"
    case "$st" in
      alive|gone|unclear) OWNER_STATE=$st OWNER_PID=$pid OWNER_INC=$inc; return 0 ;;
    esac
  fi
  OWNER_READ_FAILED=1
  return 1
}

# pending_no_owner: a start of the keeper's is pending and main's lock has no
# live owner. Every close happens under the fence, with the window's state
# read again there; a failed start is counted only once its window is gone.
pending_no_owner() {
  local block_state prc=0 failed
  target=$(kv "$DIR/pending" target)
  pending_at=$(kv "$DIR/pending" at)
  if [ -z "$target" ]; then
    pending_resolve || prc=$?
    target=$(kv "$DIR/pending" target)
    if [ -z "$target" ]; then
      if [ "$prc" -eq 1 ] && [ $((t - ${pending_at:-0})) -ge "$LAUNCH_GRACE_SECONDS" ]; then
        log_event failed "${pending_at:-$t} Rex did not open a window for it"
        rm -f -- "$DIR/pending"
      elif [ "$prc" -eq 2 ]; then
        state=starting
        reason="whether Rex opened a window for its start could not be read, so the keeper waits rather than open a second"
      else
        state=starting reason=
      fi
      return 0
    fi
  fi
  if rex_load; then
    block_state=$(bounded_op state "$target") || block_state=unreadable
  else
    block_state=unreadable
  fi
  case "$block_state" in
    missing|dead)
      # Under the fence only the window is read and closed; the failure is
      # logged, and the record dropped, once the fence is released, so a pass
      # ended in between leaves the record for the next pass to count.
      still_no_owner || return 0
      failed=
      block_state=$(fenced_op state "$target") || block_state=unreadable
      case "$block_state" in
        missing) failed="its window closed before its session started" ;;
        dead)
          if fenced_op close "$target" >/dev/null 2>&1; then
            failed="Claude exited before its session started"
          fi
          ;;
      esac
      fence_release
      if [ -n "$failed" ]; then
        log_event failed "${pending_at:-$t} $failed"
        rm -f -- "$DIR/pending"
      fi
      ;;
    *)
      if [ $((t - ${pending_at:-0})) -lt "$START_SECONDS" ]; then
        state=starting reason=
      elif still_no_owner; then
        failed=
        if fenced_op close "$target" >/dev/null 2>&1; then
          failed="no session took the lock within $START_SECONDS seconds"
        fi
        fence_release
        if [ -n "$failed" ]; then
          log_event failed "${pending_at:-$t} $failed"
          rm -f -- "$DIR/pending"
        fi
      fi
      ;;
  esac
}

cmd_tick() {
  local ok_at ok_pid limit rc down note
  local t json='' word='' state='' reason='' pid='' target='' pending_at=''
  t=$(now)
  DOWN_REASON=
  lock_owner "$FM_HOME"

  # A session that ended soon after its start is a short start, once.
  if [ -f "$DIR/last-ok" ]; then
    ok_at=$(kv "$DIR/last-ok" at)
    ok_pid=$(kv "$DIR/last-ok" pid)
    if [ "$OWNER_STATE" = gone ]; then
      if [ $((t - ${ok_at:-0})) -lt "$SHORT_SECONDS" ]; then
        down=$(alive_at)
        [ "$down" -ge "${ok_at:-0}" ] || down=${ok_at:-0}
        log_event short "$down its session ended $((t - ${ok_at:-0})) seconds after it started"
      fi
      rm -f -- "$DIR/last-ok"
    elif [ "$OWNER_STATE" = alive ] && [ "$OWNER_PID" != "$ok_pid" ]; then
      rm -f -- "$DIR/last-ok"
    elif [ $((t - ${ok_at:-0})) -ge "$SHORT_SECONDS" ]; then
      rm -f -- "$DIR/last-ok"
    fi
  fi

  if [ "$OWNER_STATE" = alive ]; then
    alive_pass
  elif [ "$OWNER_STATE" = unclear ]; then
    state=not-listening reason="its session lock is held by a process that could not be identified"
  elif [ -f "$DIR/stopped" ]; then
    state=stopped
    reason=$(kv "$DIR/stopped" reason)
    [ -n "$reason" ] || reason="stopped on purpose"
    reason="stopped on purpose: $reason; fm-main-keeper.sh resume ends that"
  else
    # No live owner. Every close of the keeper's own window and every new
    # start happens under the fence, after reading the lock once more: a
    # session that publishes its lock meanwhile waits for the fence, and one
    # that published it first is seen.
    if [ -f "$DIR/pending" ]; then
      pending_no_owner
      if [ -z "$state" ] && [ -f "$DIR/pending" ]; then
        case "$OWNER_STATE" in
          alive) alive_pass ;;
          unclear) state=not-listening reason="its session lock is held by a process that could not be identified" ;;
          *) state=starting reason= ;;  # the fence stayed busy, or a close failed; next pass
        esac
      fi
    fi
    if [ -z "$state" ]; then
      limit=$(limit_reason)
      if [ -n "$limit" ] && note=$(bridge_note_since "$(last_down)"); then
        log_event reset "$note"
        limit=
      fi
      if [ -n "$limit" ]; then
        state=down reason=$limit
      else
        rc=0
        start_main || rc=$?
        case "$rc" in
          0) state=starting reason= ;;
          2) alive_pass ;;
          *) state=down reason=$DOWN_REASON ;;
        esac
      fi
    fi
  fi

  local lead
  if lead=$(home_lead "$FM_HOME") && [ -n "$lead" ]; then
    [ -n "$pid" ] || [ "$READY_SPLIT" -eq 1 ] || word=$(ready_word "$(ready_json "$FM_HOME")")
    write_status "$FM_HOME" "$lead" "$state" "$reason" "$word" "$pid" "$OWNER_INC" "$STATE/supervisor-clear/main.endpoint"
  fi
  mates_status
  return 0
}

# with_pass_lock <wait|skip> <command...>: run the command in this very process
# under state/main-keeper/.lock, taken and released through the same
# owner-checked helpers as the fence, so the lock names the process doing the
# work for as long as it can change anything: a holder is reaped only once
# its recorded process is gone (or its pid now names a newer process), never
# for being slow, and only the holder removes it. A pass skips when another
# holds it; stop and resume wait up to a minute.
PASS_LOCK="$DIR/.lock"
PASS_LOCK_HELD=0
with_pass_lock() {
  local mode=$1
  shift
  mkdir -p "$DIR" || exit 1
  if [ "$mode" = skip ]; then
    fm_lock_try_acquire "$PASS_LOCK" || exit 0
  elif ! fm_lock_acquire_wait_max "$PASS_LOCK" 60; then
    echo "error: another keeper pass is still running; try again" >&2
    exit 1
  fi
  PASS_LOCK_HELD=1
  trap 'fence_release; [ "$PASS_LOCK_HELD" -eq 0 ] || fm_lock_release "$PASS_LOCK"' EXIT
  "$@"
}

# timed_pass: one pass in a child bounded by FM_KEEPER_PASS_SECONDS (300), so
# a pass that hangs (a Rex call that never answers) ends. The child takes the
# pass lock itself, so ending only this outer process leaves the lock with the
# pass still running; a lock or fence the child held when its bound ended it
# is reaped as its owner is gone.
timed_pass() {
  fm_run_timed "${FM_KEEPER_PASS_SECONDS:-300}" env FM_KEEPER_IN_PASS=1 "$SCRIPT_DIR/fm-main-keeper.sh" __pass
  case $? in
    0) ;;
    124) printf '%s pass stopped after %s seconds\n' "$(now)" "${FM_KEEPER_PASS_SECONDS:-300}" >&2 ;;
  esac
  return 0
}

# ------------------------------------------------------------------ stop, resume, status

cmd_stop() {
  local reason=${1:-} n=0 at
  mkdir -p "$DIR" || exit 1
  # The marker first, and only once it is surely written does anything end:
  # without it the next pass would start main again.
  at=$(now)
  if [ -d "$DIR/stopped" ] || [ -L "$DIR/stopped" ] \
    || ! { printf 'at=%s\nreason=%s\n' "$at" "$(printf '%s' "$reason" | tr '\n' ' ')" > "$DIR/.stopped.tmp" \
      && mv -f "$DIR/.stopped.tmp" "$DIR/stopped"; } 2>/dev/null \
    || [ "$(kv "$DIR/stopped" at)" != "$at" ]; then
    rm -f "$DIR/.stopped.tmp" 2>/dev/null
    echo "error: could not write $DIR/stopped, so main was left running" >&2
    exit 1
  fi
  log_event stopped "$reason"
  # Ending main on purpose is not a short start.
  rm -f "$DIR/last-ok"
  if [ -f "$DIR/pending" ] && rex_load; then
    pending_resolve || true
    close_block "$(kv "$DIR/pending" target)" || true
    rm -f "$DIR/pending"
  fi
  lock_owner "$FM_HOME"
  if [ "$OWNER_STATE" = alive ]; then
    kill -TERM "$OWNER_PID" 2>/dev/null || true
    while [ "$n" -lt "$STOP_SECONDS" ]; do
      lock_owner "$FM_HOME"
      [ "$OWNER_STATE" = alive ] || break
      sleep 1
      n=$((n + 1))
    done
    if [ "$OWNER_STATE" = alive ]; then
      echo "stopped: marked, but main (pid $OWNER_PID) was still running after ${STOP_SECONDS}s" >&2
      exit 1
    fi
  fi
  echo "stopped: main is not started again until fm-main-keeper.sh resume"
}

cmd_resume() {
  if [ -e "$DIR/stopped" ] || [ -L "$DIR/stopped" ]; then
    rm -f "$DIR/stopped" 2>/dev/null
    if [ -e "$DIR/stopped" ] || [ -L "$DIR/stopped" ]; then
      echo "error: could not remove $DIR/stopped, so main is still stopped on purpose" >&2
      exit 1
    fi
    log_event resumed
  fi
  echo "resumed: the next pass starts main if it is gone"
}

cmd_status() {
  local limit
  lock_owner "$FM_HOME"
  printf 'main: %s%s\n' "$OWNER_STATE" "${OWNER_PID:+ (lock pid $OWNER_PID)}"
  [ ! -f "$DIR/stopped" ] || printf 'stopped on purpose: %s\n' "$(kv "$DIR/stopped" reason)"
  [ ! -f "$DIR/pending" ] || printf 'start pending since %s in %s\n' "$(iso "$(kv "$DIR/pending" at)")" "$(kv "$DIR/pending" target)"
  limit=$(limit_reason)
  [ -z "$limit" ] || printf 'held back: %s\n' "$limit"
  if [ -f "$LOG" ]; then
    printf 'recent events:\n'
    valid_log | tail -n 10 | while read -r at event detail; do
      printf '  %s %s %s\n' "$(iso "$at")" "$event" "$detail"
    done
  fi
}

# ------------------------------------------------------------------ install, unload

plist_dir() { printf '%s' "${1:-$HOME/Library/LaunchAgents}"; }

# job_state: loaded, absent, or unknown for the LaunchAgent, from
# `launchctl print`: only its "could not find service" answer (exit 113) is
# absence; any other failure is unknown, and nothing is changed on it.
job_state() {
  local err rc=0
  err=$("${FM_KEEPER_LAUNCHCTL:-launchctl}" print "gui/$(id -u)/$LABEL" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'loaded'
  elif [ "$rc" -eq 113 ] || printf '%s' "$err" | grep -qi 'could not find service'; then
    printf 'absent'
  else
    printf 'unknown'
  fi
}

# job_bootout: unload a loaded job and prove it is gone; prints why not.
job_bootout() {
  local lc=${FM_KEEPER_LAUNCHCTL:-launchctl}
  case "$(job_state)" in
    absent) return 0 ;;
    unknown) printf 'launchctl could not say whether %s is loaded' "$LABEL"; return 1 ;;
  esac
  "$lc" bootout "gui/$(id -u)/$LABEL" >/dev/null || { printf 'launchctl could not unload %s' "$LABEL"; return 1; }
  case "$(job_state)" in
    absent) return 0 ;;
    loaded) printf '%s is still loaded after launchctl bootout' "$LABEL" ;;
    *) printf 'launchctl could not say whether %s is unloaded after bootout' "$LABEL" ;;
  esac
  return 1
}

# install: the new plist is written beside the old one first, and replaces it
# only once any loaded job is proven unloaded, so a failure leaves the old
# plist and the job that runs it as they were.
cmd_install() {
  local dir plist uid tmp why
  dir=$(plist_dir "${1:-}")
  plist="$dir/$LABEL.plist"
  uid=$(id -u)
  mkdir -p "$dir" "$DIR" || exit 1
  tmp=$(mktemp "$dir/.$LABEL.XXXXXX") || exit 1
  python3 -I - "$tmp" "$LABEL" "$SCRIPT_DIR/fm-main-keeper.sh" "$FM_HOME" "$PATH" "$DIR/launchd.log" \
    "${REX_SERVER:-}" "${REX_BIN_DIR:-}" <<'PY' || { rm -f -- "$tmp"; exit 1; }
import os, plistlib, sys
path, label, script, home, path_env, log, rex_server, rex_bin_dir = sys.argv[1:9]
env = {"FM_HOME": home, "PATH": path_env}
# Which Rex server and which rex the installing shell uses, when it chose one.
if rex_server:
    env["REX_SERVER"] = rex_server
if rex_bin_dir:
    env["REX_BIN_DIR"] = rex_bin_dir
doc = {
    "Label": label,
    "ProgramArguments": [script, "tick"],
    "RunAtLoad": True,
    "StartInterval": 120,
    "EnvironmentVariables": env,
    "StandardOutPath": log,
    "StandardErrorPath": log,
}
with open(path, "wb") as fh:
    plistlib.dump(doc, fh)
os.chmod(path, 0o644)
PY
  if ! why=$(job_bootout); then
    rm -f -- "$tmp"
    echo "error: $why; the installed plist and job are unchanged" >&2
    exit 1
  fi
  mv -f "$tmp" "$plist" || { rm -f -- "$tmp"; echo "error: could not write $plist" >&2; exit 1; }
  "${FM_KEEPER_LAUNCHCTL:-launchctl}" bootstrap "gui/$uid" "$plist" || {
    echo "error: launchctl could not load $plist; it is written but not loaded, so run install again" >&2
    exit 1
  }
  echo "installed: $LABEL runs at login and every 2 minutes"
}

cmd_unload() {
  local dir plist why
  dir=$(plist_dir "${1:-}")
  plist="$dir/$LABEL.plist"
  # Unloaded means launchd is proven not to have the job; when that cannot be
  # shown, the plist is kept.
  if ! why=$(job_bootout); then
    echo "error: $why; its plist is kept" >&2
    exit 1
  fi
  rm -f -- "$plist"
  if [ -e "$plist" ]; then
    echo "error: $LABEL is unloaded, but $plist could not be removed" >&2
    exit 1
  fi
  echo "unloaded: $LABEL"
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
  -h|--help) usage; exit 0 ;;
esac
if [ -e "$FM_HOME/.fm-secondmate-home" ]; then
  exit 0
fi
case "${1:-}" in
  tick) timed_pass ;;
  __pass) [ "${FM_KEEPER_IN_PASS:-}" = 1 ] || { usage >&2; exit 2; }; with_pass_lock skip cmd_tick ;;
  __op) [ "${FM_KEEPER_IN_PASS:-}" = 1 ] || { usage >&2; exit 2; }; shift; op_dispatch "$@" ;;
  install) shift; cmd_install "$(dir_arg "$@")" ;;
  unload) shift; cmd_unload "$(dir_arg "$@")" ;;
  stop)
    shift
    case "${1:-}" in
      '') with_pass_lock wait cmd_stop "" ;;
      --reason) with_pass_lock wait cmd_stop "${2:-}" ;;
      *) usage >&2; exit 2 ;;
    esac
    ;;
  resume) with_pass_lock wait cmd_resume ;;
  status) cmd_status ;;
  *) usage >&2; exit 2 ;;
esac
