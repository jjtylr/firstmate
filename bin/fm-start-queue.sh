#!/usr/bin/env bash
# fm-start-queue.sh - start a build that was refused for room, once, when this
# Mac has room.
#
# Usage: fm-start-queue.sh list              what waits, oldest first
#        fm-start-queue.sh cancel <task>     take a waiting build out
#        fm-start-queue.sh tick              the watcher's pass
#        fm-start-queue.sh add <task> <since or ''> <directory> <spawn args...>
#        fm-start-queue.sh take <task>       both run by bin/fm-spawn.sh
#
# WHAT WAITS. When the lane capacity gate refuses a fresh ship or scout,
# bin/fm-spawn.sh saves that command here and says so. No other refusal is
# saved. A line reading `off` in config/start-queue turns the queue off.
#
# RECORD. state/start-queue/<since>@<task>.waiting holds the directory and the
# arguments, each ended by a NUL; <since> is when it was first refused, so the
# names sort oldest first and a rename keeps the place. A pass claims an entry
# by renaming it to <since>@<task>.starting.<its own pid>.
#
# A PASS starts at most one build, and tries at most once per published reading
# of room (state/lane-capacity.json). It runs the saved command through
# bin/fm-spawn.sh, so every check of an ordinary spawn applies again:
#   started           the entry goes, and the mate is told
#   refused for room  it waits again in the same place; nobody is told
#   anything else     the mate is told once, with the reason, and the entry goes
# An entry whose pass died is reported once and never tried again, because its
# worker may be running.
#
# A DISPATCH BY HAND of a waiting task takes the entry out (`take`) and goes on
# in its place; while a pass is starting the task it is refused (exit 75).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
Q=$STATE/start-queue
umask 077

usage() { sed -n '5,10s/^# \{0,1\}//p' "$0" >&2; exit 2; }
queue_on() { ! grep -qx '[[:space:]]*off[[:space:]]*' "$CONFIG/start-queue" 2>/dev/null; }
task_of() { local n=${1##*/}; n=${n#*@}; n=${n%.waiting}; printf '%s' "${n%.starting.*}"; }

# find <task> <waiting|starting.*>: that task's entry, or nothing.
find_entry() {
  local f
  # shellcheck disable=SC2231 # $2 is a pattern
  for f in "$Q"/*"@$1".$2; do [ ! -e "$f" ] || { printf '%s\n' "$f"; return 0; }; done
  return 1
}

# The pass that claimed <entry> still runs; a reused pid is another program.
pass_lives() {
  kill -0 "${1##*.}" 2>/dev/null && ps -p "${1##*.}" -o command= 2>/dev/null | grep -q fm-start-queue
}

# settle <entry> <words>: tell the mate and drop the entry; one that could not
# be told stays claimed by this dead pass, and the next pass reports it.
settle() {
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_wake_append check "start-queue:${1##*/}" "check: start-queue $(task_of "$1"): $2" && rm -f "$1"
}

cut_off() {
  local id
  id=$(task_of "$1")
  settle "$1" "its start was cut off part-way and is not tried again; $( [ -e "$STATE/$id.meta" ] && printf 'it has a task record, so check its worker' || printf 'it left no task record, so check for a leftover window or local copy, then dispatch it again')"
}

cmd_add() {
  [ "$#" -ge 4 ] || usage
  local id=$1 since=$2 f
  shift 2
  queue_on || return 1
  mkdir -p "$Q" || return 1
  f=$Q/${since:-$(date +%s)}@$id.waiting
  printf '%s\0' "$@" > "$Q/.$id.$$" && mv -f "$Q/.$id.$$" "$f"
}

cmd_take() {
  local f since
  if f=$(find_entry "$1" waiting) && mv "$f" "$Q/.taken.$$" 2>/dev/null; then
    rm -f "$Q/.taken.$$"
    since=${f##*/}
    printf '%s\n' "${since%%@*}"
    return 0
  fi
  f=$(find_entry "$1" 'starting.*') || return 0
  ! pass_lives "$f" || return 75
  cut_off "$f" >/dev/null 2>&1 || true
}

cmd_cancel() {
  local f
  if f=$(find_entry "$1" waiting) && rm "$f"; then
    printf '%s no longer waits for room\n' "$1"
  elif f=$(find_entry "$1" 'starting.*'); then
    printf 'error: %s is being started now, so it cannot be taken out\n' "$1" >&2
    return 1
  else
    printf '%s was not waiting\n' "$1"
  fi
}

cmd_list() {
  local f n
  for f in "$Q"/*@*; do
    [ -e "$f" ] || continue
    n=${f##*/}
    printf '%s %s since %s\n' "$(task_of "$f")" "$(case "$f" in *.waiting) echo waits ;; *) echo starting ;; esac)" "${n%%@*}"
  done
}

cmd_tick() {
  local f id claim why err rc=0 room=$STATE/lane-capacity.json words
  local -a saved=()
  for f in "$Q"/*@*.starting.*; do
    [ -e "$f" ] || continue
    ! pass_lives "$f" || return 0
    cut_off "$f"
  done
  queue_on || return 0
  if [ -e "$CONFIG/lane-capacity" ]; then
    [ "$room" -nt "$Q/.tried" ] && jq -e '.verdict.admit == true' "$room" >/dev/null 2>&1 || return 0
  fi
  f=
  for f in "$Q"/*@*.waiting; do break; done
  [ -e "$f" ] || return 0
  touch "$Q/.tried"
  id=$(task_of "$f")
  claim=${f%.waiting}.starting.$$
  mv "$f" "$claim" 2>/dev/null || return 0
  while IFS= read -r -d '' words; do saved+=("$words"); done < "$claim"
  why=$Q/.why.$$ err=$Q/.err.$$
  : > "$why"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  ( cd "${saved[0]:-/nonexistent}" 2>/dev/null || { echo "error: the directory it was dispatched from is gone" >&2; exit 1; }
    export FM_START_QUEUE_RUN=1 FM_SPAWN_DEFER_REASON_FILE=$why
    fm_run_timed "${FM_START_QUEUE_SPAWN_SECS:-900}" "$SCRIPT_DIR/fm-spawn.sh" "${saved[@]:1}"
  ) </dev/null >/dev/null 2>"$err" || rc=$?
  words=$(grep -E '^(error|deferred):' "$err" | tail -n 1 | cut -c1-400)
  [ -n "$words" ] || words=$(tail -n 1 "$err" | cut -c1-400)
  if [ "$rc" = 0 ]; then
    settle "$claim" "started, now that there is room; confirm its worker is on its instructions"
  elif [ "$rc" = 75 ] && grep -qx room "$why"; then
    mv "$claim" "$f"
  elif [ "$rc" -ge 124 ]; then
    cut_off "$claim"
  else
    settle "$claim" "was not started and no longer waits: ${words:-bin/fm-spawn.sh exited $rc}; dispatch it again once that is settled"
  fi
  rm -f "$why" "$err"
}

case "${1:-}:$#" in
  list:1) cmd_list ;;
  tick:1) cmd_tick ;;
  cancel:2 | take:2) "cmd_$1" "$2" ;;
  add:*) shift; cmd_add "$@" ;;
  *) usage ;;
esac
