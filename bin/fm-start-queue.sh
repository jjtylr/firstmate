#!/usr/bin/env bash
# fm-start-queue.sh - start approved, prepared work once when its Mac has room.
#
# docs/configuration.md "Start queue" owns what a home sees; this header owns
# the record and the commands.
#
# WHY. A fresh ship or scout that bin/fm-spawn.sh defers for capacity (the
# Mac's room, the lane cap, the project's capacity, the lane admission lock or
# a review's turn) used to be forgotten: a model turn or a local retry script
# had to remember to dispatch it again. The spawn now leaves one queue entry,
# and the home's watcher starts it once, through the same spawn, when there is
# something new to judge.
#
# RECORD. state/start-queue/<task>.entry, key=value lines written whole
# through a temporary file and mv:
#   v=1 task= home=<physical home> spec=<owner/repo#N or empty>
#   argv=<the spawn's own arguments, a JSON array>
#   state=queued|starting|failed
#   reason_kind=full|unknown|lanes|project|lock|turn|priority|spec|other
#   reason=<the spawn's words> skip=held (set while the backlog item is held,
#   blocked or unreadable, so other homes do not wait behind it)
#   first_refused_at= first_full_at= last_try_at= last_sample_at= since_at= tries=
#   blocked_full_s= blocked_unknown_s= blocked_other_s= room_seen_at=
#   claim_pid= claim_at= error=
# blocked_full_s counts the seconds the entry waited on a full Mac,
# blocked_unknown_s on an unknown reading and blocked_other_s on everything
# else, each added when the reason changes or the entry ends. first_full_at is
# the first refusal for a full Mac; room_seen_at is the time of the sample the
# successful start judged under the lane admission lock (the spawn notes it in
# the claim as room-at), else the sample it was tried on.
# A claim, state/start-queue/<task>.claim/, holds pid (the tick, then the run),
# spawn-pid (the spawn names itself there), stage (the spawn writes it before it
# creates any endpoint, local copy or record) and room-at. A started
# entry moves to state/start-queue/done/<task>.entry with started_at= (kept 7
# days), so the timings stay readable. The local root home keeps a
# machine-wide index, state/start-queue-index/<home key>--<task> holding
# `<first_refused_at> <home>`, so homes take room in the order they were
# refused.
#
# DAMAGED. An entry that is empty, `null`, truncated, missing `v=1`, whose
# task= is not its file name, whose state= is not queued, starting or failed,
# whose argv= is not a non-empty JSON array of strings, or whose
# first_refused_at= or any other timing field is not a number, is never
# started, claimed, settled, ordered ahead of another, or counted by `ahead`
# or another home's yield. The tick reports it once (one
# `check: queued-start <task> unreadable: <why>` per distinct content) and
# leaves it for firstmate (`drop`). Only a file that is truly absent counts as
# no entry; a read that fails never does.
#
# REPORTED ONCE. A failure, an unreadable entry and each distinct spec reason
# reach firstmate once: state/start-queue/.told/<task>.<checksum> marks what
# was sent, and is cleared when the entry starts or is dropped.
#
# COMMANDS
#   fm-start-queue.sh note <task> <reason-kind> <reason> -- <spawn arguments...>
#       bin/fm-spawn.sh's capacity deferral of a fresh ship or scout, after its
#       brief and dispatch record passed and its backlog item (where the
#       backlog decides dispatch) proved dispatchable. Creates the entry, or updates its
#       reason and timings, keeping first_refused_at. One entry per task: the
#       find-or-create runs under this home's queue lock (state/start-queue/.lock),
#       so two receipts of the same task at once make one entry, and a second
#       receipt only updates it. An entry that exists but cannot be read
#       (DAMAGED below) is never written over, and one whose earlier start was
#       settled as uncertain is never replaced: both refuse, so the spawn says
#       nothing was recorded. A spawn the queue itself
#       runs (FM_START_QUEUE_CLAIM set) writes `<kind>\t<reason>` to
#       FM_START_QUEUE_REASON_FILE instead, and the tick records it.
#   fm-start-queue.sh started <task>
#       The spawn launched <task> by hand: its entry, if any, moves to done/.
#   fm-start-queue.sh tick [--wait]
#       The watcher's pass (no model turn; one directory test when empty).
#       First, an entry left `starting`, or left with a claim, whose tick,
#       run and spawn are all gone is reconciled before any retry: a task
#       record no older than the claim with its backlog item In flight (or no
#       backlog) means it started; no newer record, no stage and a Queued (or
#       absent) backlog item means nothing was made, so it is queued again;
#       anything else (a record never committed, or a start cut off after it
#       began creating its endpoint) fails with "start uncertain: <what was
#       found>" and is never retried blind. Then
#       at most one entry is tried, the first due one in order (open Sooners
#       through bin/fm-moves.sh pick --no-record, then oldest refusal): a room
#       wait (full, unknown) is due only on a root room sample newer than the
#       one it was last tried on, a lanes, project, lock or turn wait after
#       FM_START_QUEUE_BACKOFF (30) seconds, and a spec wait (the spec's read
#       blocked, failed, came back empty or lacked the build label) or a wait
#       the spawn deferred for another reason (an account under its floor)
#       after ten times that; a held or blocked backlog item is skipped and says so;
#       a room wait yields to an older one queued in another local home whose
#       watcher beat in the last 45 seconds, unless that one is skipped or was
#       already tried on the same sample. An entry whose task holds the live
#       review turn (bin/fm-review-turn-lib.sh) is tried first and yields to
#       none, so the review starts inside its turn. A sample time that is
#       missing its window or lies in the future is never the watermark. An entry whose task already
#       has its record (started by a launch outside the queue) moves to done/. The try claims the entry
#       (state=starting, claim_pid) and starts its run detached (`run`), so a
#       slow start never holds the tick; --wait stays until that run ends. The
#       run executes bin/fm-spawn.sh with the recorded arguments, bounded by
#       FM_START_QUEUE_SPAWN_SECS (900), waiting at most 30 seconds for the lane
#       admission lock and reading a spec build's spec once, bounded at 20
#       seconds (bin/fm-spawn.sh); the spawn rechecks room,
#       authorization, holds, priority (`ahead`) and review turns under its
#       own locks. Exit 0 moves the entry to done/ and queues one
#       `check: queued-start <task> started` wake so firstmate confirms the
#       worker; exit 75 queues it again with the new reason (a spec reason is
#       reported once per distinct reason, and the read is made again only
#       at that entry's next due pass, by a fresh spawn); a refusal only
#       because another spawn or a forced teardown holds this home's task set
#       (its role written or not yet) or another spawn holds the project's
#       worktree-pool lock (the spawn names that kind `lock` in
#       FM_START_QUEUE_REASON_FILE, so the words never decide), queues it
#       again as a lock wait; one because the item was held or blocked while
#       it waited queues it again; any other exit
#       marks it failed with the spawn's last error line and queues one
#       `check: queued-start <task> failed: <fact>` wake. While room waits are
#       queued and the root sample is older than its window plus 10 seconds,
#       the tick starts the one sampler (bin/fm-capacity.sh --sample-cpu, which
#       never runs two).
#   fm-start-queue.sh run <task> <sample-at>
#       One claimed entry's start and outcome (the tick starts it).
#   fm-start-queue.sh ahead <task>
#       For bin/fm-spawn.sh under the lane admission lock: prints the entry
#       that should start before <task> (the review turn's holder, then the
#       tick's order, or an older wait in another home) and exits 0, or exits 1.
#   fm-start-queue.sh list
#       Each entry, one key=value line per field, entries separated by a blank line.
#   fm-start-queue.sh drop <task>
#       Remove the entry (firstmate's choice; a failed entry stays until then).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
Q="$STATE/start-queue"
BACKOFF=${FM_START_QUEUE_BACKOFF:-30}
SPAWN_SECS=${FM_START_QUEUE_SPAWN_SECS:-900}
DONE_KEEP_DAYS=7

command -v jq >/dev/null 2>&1 || { echo "fm-start-queue: jq is required" >&2; exit 1; }
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
die() { printf 'fm-start-queue: %s\n' "$*" >&2; exit 1; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
valid_task() { [[ $1 =~ ^[A-Za-z0-9._-]{1,80}$ ]]; }
phys() { (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P); }
mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || printf '0\n'; }
home_key() { printf '%s' "$1" | cksum | awk '{print $1}'; }

# ---- the entry -------------------------------------------------------------

get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }  # <entry-file> <key>

# Write <entry-file> whole from key=value lines on stdin.
put() {  # <entry-file>
  local tmp="$1.tmp.$$"
  if cat > "$tmp" && mv -f "$tmp" "$1"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# The entry with <key>=<value> pairs set (each value one line).
with() {  # <entry-file> <key> <value> [<key> <value>]...
  local f=$1 k
  shift
  local -a keys=() vals=()
  while [ "$#" -ge 2 ]; do keys+=("$1"); vals+=("${2//$'\n'/ }"); shift 2; done
  {
    FM_SQ_DROP="${keys[*]}" awk -F= 'BEGIN { n = split(ENVIRON["FM_SQ_DROP"], d, " "); for (i = 1; i <= n; i++) skip[d[i]] = 1 }
      !($1 in skip)' "$f" 2>/dev/null
    for k in "${!keys[@]}"; do printf '%s=%s\n' "${keys[$k]}" "${vals[$k]}"; done
  } | put "$f"
}

# The seconds since since_at go to the bucket of the entry's current reason.
account() {  # <entry-file> <now>: prints "<key> <new value>" for the bucket
  local f=$1 now=$2 kind since bucket cur
  kind=$(get "$f" reason_kind)
  since=$(get "$f" since_at)
  is_uint "$since" || since=$now
  case "$kind" in
    full) bucket=blocked_full_s ;;
    unknown) bucket=blocked_unknown_s ;;
    *) bucket=blocked_other_s ;;
  esac
  cur=$(get "$f" "$bucket"); is_uint "$cur" || cur=0
  [ "$now" -ge "$since" ] || since=$now
  printf '%s %s\n' "$bucket" "$((cur + now - since))"
}

root_home() {
  fm_firstmate_root_home "$FM_HOME" 2>/dev/null
}

index_dir() {
  local root
  root=$(root_home) || return 1
  printf '%s/state/start-queue-index\n' "$root"
}

index_put() {  # <task> <first_refused_at>
  local dir home
  dir=$(index_dir) || return 0
  home=$(phys "$FM_HOME") || return 0
  mkdir -p "$dir" 2>/dev/null || return 0
  printf '%s %s\n' "$2" "$home" > "$dir/.$(home_key "$home")--$1.$$" \
    && mv -f "$dir/.$(home_key "$home")--$1.$$" "$dir/$(home_key "$home")--$1" 2>/dev/null || true
}

index_drop() {  # <task>
  local dir home
  dir=$(index_dir) || return 0
  home=$(phys "$FM_HOME") || return 0
  rm -f "$dir/$(home_key "$home")--$1" 2>/dev/null || true
}

tell() {  # <task> <key-suffix> <payload>
  fm_wake_append check "queued-start:$1:$2" "check: queued-start $1 $3" 2>/dev/null || true
}

# tell, at most once for <what> (any text naming the distinct fact).
tell_once() {  # <task> <what> <key-suffix> <payload>
  local mark
  mark="$Q/.told/$1.$(printf '%s' "$2" | cksum | awk '{print $1}')"
  [ ! -e "$mark" ] || return 0
  mkdir -p "$Q/.told" 2>/dev/null || true
  tell "$1" "$3" "$4"
  : > "$mark" 2>/dev/null || true
}

told_clear() {  # <task>
  rm -f "$Q/.told/$1".* 2>/dev/null || true
}

# Why an entry file cannot be used (DAMAGED in the header), or nothing when it
# can. Exits 0 when it is usable.
entry_damage() {  # <entry-file>
  local f=$1 name task state argv k v
  name=${f##*/}
  name=${name%.entry}
  if [ ! -r "$f" ]; then printf 'it cannot be read\n'; return 1; fi
  if [ ! -s "$f" ]; then printf 'it is empty\n'; return 1; fi
  [ "$(get "$f" v)" = 1 ] || { printf 'it has no v=1 line (null or truncated)\n'; return 1; }
  task=$(get "$f" task)
  [ "$task" = "$name" ] || { printf "its task '%s' is not its file name\n" "$task"; return 1; }
  state=$(get "$f" state)
  case "$state" in queued|starting|failed) ;; *) printf "its state '%s' is not queued, starting or failed\n" "$state"; return 1 ;; esac
  argv=$(get "$f" argv)
  printf '%s' "$argv" | jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' >/dev/null 2>&1 \
    || { printf 'its argv is not a non-empty list of arguments\n'; return 1; }
  is_uint "$(get "$f" first_refused_at)" || { printf 'its first_refused_at is not a number\n'; return 1; }
  for k in last_try_at last_sample_at since_at tries blocked_full_s blocked_unknown_s blocked_other_s \
    first_full_at room_seen_at claim_at claim_pid; do
    v=$(get "$f" "$k")
    [ -z "$v" ] || is_uint "$v" || { printf "its %s '%s' is not a number\n" "$k" "$v"; return 1; }
  done
  return 0
}

entry_ok() { entry_damage "$1" >/dev/null; }

# Report an unusable entry once per distinct content.
report_damaged() {  # <entry-file> <why>
  local task sum
  task=${1##*/}
  task=${task%.entry}
  valid_task "$task" || return 0
  sum=$(cksum < "$1" 2>/dev/null | awk '{print $1}')
  tell_once "$task" "unreadable:${sum:-none}:$2" "unreadable:${sum:-none}" \
    "unreadable: its start-queue entry cannot be used ($2); nothing starts it until firstmate checks it and runs bin/fm-start-queue.sh drop $task"
}

# This home's queue lock, around an entry's find-or-create.
NOTE_LOCK_HELD=0
note_lock() {
  fm_lock_acquire_wait_max "$Q/.lock" "${FM_START_QUEUE_LOCK_SECS:-30}" || return 1
  NOTE_LOCK_HELD=1
}
note_unlock() {
  [ "$NOTE_LOCK_HELD" = 1 ] || return 0
  NOTE_LOCK_HELD=0
  fm_lock_release "$Q/.lock" || true
}

finish_started() {  # <task> <now> [room_seen_at]
  local f="$Q/$1.entry" acc
  [ -f "$f" ] || return 0
  acc=$(account "$f" "$2")
  mkdir -p "$Q/done"
  with "$f" "${acc% *}" "${acc#* }" since_at "$2" state started started_at "$2" claim_pid '' \
    ${3:+room_seen_at "$3"} || return 1
  mv -f "$f" "$Q/done/$1.entry"
  rmdir "$Q/$1.claim" 2>/dev/null || rm -rf "$Q/$1.claim"
  index_drop "$1"
  told_clear "$1"
  find "$Q/done" -name '*.entry' -mtime +"$DONE_KEEP_DAYS" -delete 2>/dev/null || true
}

# The first time the entry was refused because the Mac was full: kept once set.
first_full() {  # <entry-file> <reason-kind> <now>
  local cur
  cur=$(get "$1" first_full_at)
  if is_uint "$cur"; then printf '%s' "$cur"; elif [ "$2" = full ]; then printf '%s' "$3"; fi
}

# ---- note and started ------------------------------------------------------

cmd_note() {
  local task=${1:-} kind=${2:-} reason=${3:-} f now argv spec='' acc first tries
  [ "$#" -ge 4 ] && [ "$4" = -- ] || { usage >&2; exit 2; }
  shift 4
  valid_task "$task" || die "note needs a task id, got: $task"
  case "$kind" in full|unknown|lanes|project|lock|turn|priority|spec) ;; *) die "not a capacity reason: $kind" ;; esac
  if [ -n "${FM_START_QUEUE_CLAIM:-}" ]; then
    [ -z "${FM_START_QUEUE_REASON_FILE:-}" ] || printf '%s\t%s\n' "$kind" "${reason//$'\n'/ }" > "$FM_START_QUEUE_REASON_FILE"
    return 0
  fi
  now=$(date +%s)
  argv=$(printf '%s\n' "$@" | jq -R . | jq -sc .) || die "could not record the spawn's arguments"
  if [ -f "$DATA/$task/brief.md" ]; then
    # shellcheck source=bin/fm-dispatch-facts-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-dispatch-facts-lib.sh"
    spec=$(fm_facts_brief_spec "$DATA/$task/brief.md" 2>/dev/null) || spec=
  fi
  mkdir -p "$Q" || die "cannot create $Q"
  f="$Q/$task.entry"
  note_lock || die "this home's start-queue lock stayed held; task $task was not recorded"
  trap note_unlock EXIT
  if [ -e "$f" ] || [ -L "$f" ]; then
    local why
    if ! why=$(entry_damage "$f"); then
      report_damaged "$f" "$why"
      die "task $task already has a start-queue entry that cannot be used ($why); nothing was written over it"
    fi
    if [ "$(get "$f" state)" = failed ] && case "$(get "$f" error)" in "start uncertain"*) true ;; *) false ;; esac; then
      die "task $task's earlier queued start is uncertain ($(get "$f" error)); firstmate checks it and drops the entry first"
    fi
  fi
  if [ -f "$f" ] && [ "$(get "$f" state)" != failed ]; then
    acc=$(account "$f" "$now")
    tries=$(get "$f" tries); is_uint "$tries" || tries=0
    with "$f" "${acc% *}" "${acc#* }" since_at "$now" reason_kind "$kind" reason "$reason" argv "$argv" \
      last_try_at "$now" tries "$((tries + 1))" state queued spec "$spec" \
      first_full_at "$(first_full "$f" "$kind" "$now")" || die "could not update $f"
    first=$(get "$f" first_refused_at)
  else
    printf 'v=1\ntask=%s\nhome=%s\nspec=%s\nargv=%s\nstate=queued\nreason_kind=%s\nreason=%s\nfirst_refused_at=%s\nlast_try_at=%s\nlast_sample_at=%s\nsince_at=%s\ntries=1\nblocked_full_s=0\nblocked_unknown_s=0\nblocked_other_s=0\nfirst_full_at=%s\n' \
      "$task" "$(phys "$FM_HOME")" "$spec" "$argv" "$kind" "${reason//$'\n'/ }" "$now" "$now" "$(sample_at)" "$now" \
      "$([ "$kind" = full ] && printf '%s' "$now")" | put "$f" \
      || die "could not write $f"
    first=$now
  fi
  index_put "$task" "$first"
  note_unlock
}

cmd_started() {
  { [ "$#" -eq 1 ] && valid_task "$1"; } || { usage >&2; exit 2; }
  [ -f "$Q/$1.entry" ] || return 0
  finish_started "$1" "$(date +%s)"
}

cmd_drop() {
  { [ "$#" -eq 1 ] && valid_task "$1"; } || { usage >&2; exit 2; }
  rm -f "$Q/$1.entry"
  rm -rf "$Q/$1.claim"
  index_drop "$1"
  told_clear "$1"
  printf 'dropped\n'
}

cmd_list() {
  local f
  for f in "$Q"/*.entry; do
    [ -f "$f" ] || continue
    cat "$f"
    printf '\n'
  done
}

# ---- the tick --------------------------------------------------------------

# The `at` of the root home's room sample, or 0 (bin/fm-capacity.sh writes it).
sample_line() {
  local root line=''
  root=$(root_home) || return 0
  { IFS= read -r line < "$root/state/.cpu-idle"; } 2>/dev/null || true
  printf '%s\n' "$line"
}
# The sample's time, only when it can be a watermark: a line with its window
# and a time not in the future. Anything else is 0, so a far-future or garbled
# stamp is never recorded as last_sample_at and never stops the sampler from
# being started (bin/fm-capacity.sh judges the same line unknown).
sample_at() {
  local line at secs
  line=$(sample_line)
  at=$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^at=//p' | head -n 1)
  secs=$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^secs=//p' | head -n 1)
  if is_uint "$at" && is_uint "$secs" && [ "$secs" -gt 0 ] && [ "$at" -le "$(date +%s)" ]; then
    printf '%s\n' "$at"
  else
    printf '0\n'
  fi
}

# The backlog row of <task> as "state held blocked", "none" when this home has
# no backlog or no such item, or "error <why>".
row_of() {  # <task>
  local rc=0
  if ! declare -F fm_backlog_row_probe >/dev/null; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fi
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    1) printf 'none\n'; return 0 ;;
    *) printf 'error %s\n' "${FM_BACKLOG_TRANSITION_ERROR:-the backlog could not be read}"; return 0 ;;
  esac
  if fm_backlog_row_probe "$DATA" "$1" >/dev/null 2>&1; then
    printf '%s\n' "$FM_BACKLOG_ROW_STATE"
  elif [ "${FM_BACKLOG_ROW_RESULT:-}" = not_found ]; then
    printf 'none\n'
  else
    printf 'error %s\n' "${FM_BACKLOG_ROW_ERROR:-the backlog could not be read}"
  fi
}

# Whether a claim's tick or spawn is still running: either process alive, or
# a claim made under 10 seconds ago whose tick has not yet written its pid.
claim_live() {  # <task>
  local c="$Q/$1.claim" p m
  [ -d "$c" ] || return 1
  for p in "$(cat "$c/pid" 2>/dev/null)" "$(cat "$c/spawn-pid" 2>/dev/null)"; do
    is_uint "$p" && kill -0 "$p" 2>/dev/null && return 0
  done
  if [ ! -e "$c/pid" ] && [ ! -e "$c/spawn-pid" ]; then
    m=$(mtime "$c"); [ $(( $(date +%s) - m )) -lt 10 ] && return 0
  fi
  return 1
}

# An entry whose start was cut off: left `starting`, or left `queued` with a
# claim (a tick that died between claiming and recording it). Settled before
# any retry, from the facts the spawn leaves at each step:
# - a task record no older than the claim with its backlog item In flight (or
#   no backlog) is the start, committed: started;
# - no newer record, no `stage` in the claim (the spawn writes it before it
#   creates any endpoint, local copy or record) and a Queued or absent backlog
#   item: nothing was made, so it is queued again;
# - anything else (a record whose item is not In flight, which the spawn
#   publishes before it commits; or a stage with no committed record, so an
#   endpoint or local copy may exist) fails as "start uncertain" with what was
#   found, and is never retried blind.
reconcile() {  # <entry-file> <now>
  local f=$1 now=$2 task pid at row meta_new=0 stage c why
  task=$(get "$f" task)
  c="$Q/$task.claim"
  pid=$(get "$f" claim_pid)
  if is_uint "$pid" && kill -0 "$pid" 2>/dev/null; then return 0; fi
  if [ -d "$c" ]; then
    ! claim_live "$task" || return 0
  elif [ "$(get "$f" state)" != starting ]; then
    return 0
  fi
  at=$(get "$f" claim_at)
  if [ "$(get "$f" state)" != starting ] || ! is_uint "$at"; then at=$(mtime "$c"); fi
  is_uint "$at" || at=0
  stage=$(cat "$c/stage" 2>/dev/null) || stage=
  [ ! -f "$STATE/$task.meta" ] || [ "$(mtime "$STATE/$task.meta")" -lt "$at" ] || meta_new=1
  row=$(row_of "$task")
  if [ "$meta_new" = 1 ]; then
    case "$row" in
      none|"in_flight "*)
        finish_started "$task" "$now" "$(get "$f" room_seen_at)"
        tell "$task" "started:$at" "started (its start was confirmed after the queue's own process ended); confirm the worker is processing its instructions"
        return 0 ;;
    esac
    why="start uncertain: a task record was published but its backlog item reads '$row', so the start was cut off before it committed"
  elif [ -z "$stage" ]; then
    case "$row" in
      none|"queued "*)
        with "$f" state queued claim_pid '' reason "its start was interrupted before it created anything; it is tried again" \
          || return 1
        rm -rf "$c"
        return 0 ;;
    esac
    why="start uncertain: backlog item reads '$row'$([ -f "$STATE/$task.meta" ] && printf ', and an older task record exists' || printf ' with no task record')"
  else
    why="start uncertain: the start was cut off after it began creating its endpoint and local copy (${stage%% *}), with $([ -f "$STATE/$task.meta" ] && printf 'only an older task record' || printf 'no task record') and backlog item '$row'"
  fi
  with "$f" state failed claim_pid '' error "$why" || return 1
  rm -rf "$c"
  index_drop "$task"
  tell "$task" "uncertain:$at" "failed: $why; check its endpoint and local copy before dispatching it again"
}

# The queued entries in the order they are tried: open Sooners first (per
# project, bin/fm-moves.sh pick --no-record), then the oldest refusal.
ordered() {  # [<task> to include whatever its state]
  local f rows ranked project specs first
  rows=$(for f in "$Q"/*.entry; do
    if ! { [ -f "$f" ] && entry_ok "$f"; }; then continue; fi
    [ "$(get "$f" state)" = queued ] || [ "$(get "$f" task)" = "${1:-}" ] || continue
    printf '%s\t%s\t%s\n' "$(get "$f" first_refused_at)" "$(get "$f" spec)" "$f"
  done | sort -n)
  [ -n "$rows" ] || return 0
  ranked=
  if [ -f "$STATE/moves.json" ]; then
    for project in $(printf '%s\n' "$rows" | cut -f2 | grep '#' | sed 's/#.*//' | sort -u); do
      specs=$(printf '%s\n' "$rows" | awk -F'\t' -v p="$project" 'index($2, p "#") == 1 { print $2 }')
      # shellcheck disable=SC2086 # one spec per word
      first=$(FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-moves.sh" pick "$project" --no-record -- $specs 2>/dev/null) \
        || first=
      ranked="$ranked$first"$'\n'
    done
  fi
  # Within a project the ranked order replaces the oldest-first order; other
  # entries keep their place.
  printf '%s\n' "$rows" | FM_SQ_RANKED=$(printf '%s' "$ranked" | tr '\n' ' ') awk -F'\t' '
    BEGIN { n = split(ENVIRON["FM_SQ_RANKED"], r, " "); for (i = 1; i <= n; i++) if (r[i] != "") { rank[r[i]] = i } }
    { line[NR] = $0; spec[NR] = $2; proj[NR] = $2; sub(/#.*/, "", proj[NR]) }
    END {
      for (i = 1; i <= NR; i++) if (spec[i] in rank) { slots[proj[i]] = slots[proj[i]] " " i; members[proj[i]] = members[proj[i]] " " i }
      for (p in slots) {
        m = split(members[p], mem, " "); s = split(slots[p], sl, " ")
        for (a = 1; a <= m; a++) for (b = a + 1; b <= m; b++) if (rank[spec[mem[b]]] < rank[spec[mem[a]]]) { t = mem[a]; mem[a] = mem[b]; mem[b] = t }
        for (k = 1; k <= s; k++) out[sl[k]] = line[mem[k]]
      }
      for (i = 1; i <= NR; i++) print ((i in out) ? out[i] : line[i])
    }' | cut -f3
}

# Whether an older room wait is queued in another local home that is alive.
yields_to_older() {  # <task> <first_refused_at> <sample-at>
  local dir me f first home task beat now e last
  dir=$(index_dir) || return 1
  [ -d "$dir" ] || return 1
  me=$(home_key "$(phys "$FM_HOME")")
  now=$(date +%s)
  for f in "$dir"/*--*; do
    [ -f "$f" ] || continue
    case "${f##*/}" in "$me--"*) continue ;; esac
    read -r first home < "$f" 2>/dev/null || continue
    is_uint "$first" && [ "$first" -lt "$2" ] || continue
    task=${f##*--}
    [ -f "$home/state/start-queue/$task.entry" ] || { rm -f "$f"; continue; }
    e="$home/state/start-queue/$task.entry"
    entry_ok "$e" || continue
    [ "$(get "$e" state)" = queued ] || continue
    case "$(get "$e" reason_kind)" in full|unknown) ;; *) continue ;; esac
    # One its home skipped (held, blocked or unreadable) is not ahead, and one
    # already tried on this sample has had its turn.
    [ -z "$(get "$e" skip)" ] || continue
    last=$(get "$e" last_sample_at); is_uint "$last" && [ "$last" -le "$now" ] || last=0
    [ "${3:-0}" -gt "$last" ] || continue
    [ -e "$home/state/.last-watcher-beat" ] || continue
    beat=$(mtime "$home/state/.last-watcher-beat")
    [ $((now - beat)) -le 45 ] && return 0
  done
  return 1
}

# Claim one entry and start its run detached, so a slow or stuck spawn never
# holds the tick (and the home's other entries) for its whole bound. The claim
# carries the tick's pid from its first moment and the run's once it exists; a
# claim already there is live (another starter) or cut off, which reconcile
# settles.
RUN_PID=
try_start() {  # <entry-file> <sample-at>
  local f=$1 sat=$2 task now
  task=$(get "$f" task)
  [ "$(get "$f" argv)" != '[]' ] && [ -n "$(get "$f" argv)" ] || {
    with "$f" state failed error "the recorded spawn arguments are empty"; index_drop "$task"
    tell "$task" "argv" "failed: its recorded spawn arguments are empty"; return 0; }
  if ! mkdir "$Q/$task.claim" 2>/dev/null; then
    reconcile "$f" "$(date +%s)"
    return 0
  fi
  printf '%s\n' "$$" > "$Q/$task.claim/pid" || { rm -rf "$Q/$task.claim"; return 1; }
  now=$(date +%s)
  with "$f" state starting claim_at "$now" last_try_at "$now" last_sample_at "$sat" room_seen_at "$sat" skip '' \
    || { rm -rf "$Q/$task.claim"; return 1; }
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA \
    nohup "$SCRIPT_DIR/fm-start-queue.sh" run "$task" "$sat" </dev/null >/dev/null 2>&1 &
  RUN_PID=$!
  printf '%s\n' "$RUN_PID" > "$Q/$task.claim/pid"
}

# The run of one claimed entry: its spawn, then the outcome.
cmd_run() {  # <task> <sample-at>
  local task=${1:-} sat=${2:-0} f
  valid_task "$task" || { usage >&2; exit 2; }
  f="$Q/$task.entry"
  [ -f "$f" ] && [ -d "$Q/$task.claim" ] && [ "$(get "$f" state)" = starting ] || exit 0
  printf '%s\n' "$$" > "$Q/$task.claim/pid"
  run_start "$f" "$sat"
}

run_start() {  # <entry-file> <sample-at>
  local f=$1 sat=$2 task argv_json rc=0 why_file err_file pid now kind reason acc err room
  local -a argv=()
  task=$(get "$f" task)
  argv_json=$(get "$f" argv)
  while IFS= read -r a; do argv+=("$a"); done < <(printf '%s' "$argv_json" | jq -r '.[]')
  now=$(get "$f" claim_at)
  why_file=$(mktemp "${TMPDIR:-/tmp}/fm-start-queue-why.XXXXXX") || return 1
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-start-queue-err.XXXXXX") || { rm -f "$why_file"; return 1; }
  FM_START_QUEUE_CLAIM="$task:$now" FM_START_QUEUE_REASON_FILE=$why_file FM_HOME=$FM_HOME \
    FM_LANE_ADMISSION_WAIT_SECS=${FM_START_QUEUE_LANE_WAIT_SECS:-30} \
    FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA \
    fm_run_timed "$SPAWN_SECS" "$SCRIPT_DIR/fm-spawn.sh" "${argv[@]}" </dev/null >/dev/null 2>"$err_file" &
  pid=$!
  printf '%s\n' "$pid" > "$Q/$task.claim/spawn-pid"
  with "$f" claim_pid "$pid" || true
  wait "$pid" || rc=$?
  now=$(date +%s)
  case "$rc" in
    0)
      # The sample the spawn itself judged under the lane admission lock, when
      # it noted one; else the one this try was made on.
      room=$(cat "$Q/$task.claim/room-at" 2>/dev/null) || room=
      is_uint "$room" || room=$sat
      finish_started "$task" "$now" "$room"
      tell "$task" "started:$now" "started from the start queue; confirm the worker is processing its instructions"
      ;;
    75)
      kind=$(cut -f1 "$why_file" 2>/dev/null); reason=$(cut -f2- "$why_file" 2>/dev/null)
      [ -n "$kind" ] || { kind=other; reason=$(grep -m 1 '^deferred:' "$err_file" | cut -c1-400); }
      acc=$(account "$f" "$now")
      with "$f" "${acc% *}" "${acc#* }" since_at "$now" state queued claim_pid '' reason_kind "$kind" reason "$reason" \
        tries "$(( $(get "$f" tries) + 1 ))" first_full_at "$(first_full "$f" "$kind" "$now")" || true
      rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
      # The spec could not confirm this start: firstmate hears each distinct
      # reason once, and the entry waits for its next due pass.
      [ "$kind" != spec ] || tell_once "$task" "spec:$reason" "spec:$now" \
        "waits: $reason; it is read again at its next pass and starts only on a read that holds"
      ;;
    *)
      err=$(grep -E '^(error|fm-[a-z-]+):' "$err_file" | tail -n 1 | cut -c1-400)
      [ -n "$err" ] || err=$(tail -n 1 "$err_file" | cut -c1-400)
      [ -n "$err" ] || err="bin/fm-spawn.sh exited $rc with no message"
      if [ -f "$STATE/$task.meta" ] && [ "$(mtime "$STATE/$task.meta")" -ge "$(get "$f" claim_at)" ]; then
        # Another launch of the task (by hand) got there first: one start.
        finish_started "$task" "$now"
        rm -f "$why_file" "$err_file"
        return 0
      fi
      if [ "$(cut -f1 "$why_file" 2>/dev/null)" = lock ]; then
        # Another spawn, teardown or cleanup in this home or on this project
        # holds a lock the spawn will not race (the spawn names the kind, so a
        # lock it met in any words waits): not this task's failure.
        reason=$(cut -f2- "$why_file" 2>/dev/null)
        acc=$(account "$f" "$now")
        with "$f" "${acc% *}" "${acc#* }" since_at "$now" state queued claim_pid '' last_try_at "$now" \
          reason_kind lock reason "${reason:-$err}" tries "$(( $(get "$f" tries) + 1 ))" || true
        rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
        rm -f "$why_file" "$err_file"
        return 0
      fi
      # A hold or block that landed while the start waited for its locks is
      # not a failure: the entry waits again, skipped until it clears.
      case "$(row_of "$task")" in
        *" yes "*|*" yes")
          with "$f" state queued claim_pid '' last_try_at "$now" skip held \
            reason "held or blocked in the backlog ($(row_of "$task")); it starts after that clears" || true
          rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
          rm -f "$why_file" "$err_file"
          return 0 ;;
      esac
      acc=$(account "$f" "$now")
      with "$f" "${acc% *}" "${acc#* }" since_at "$now" state failed claim_pid '' error "$err" \
        tries "$(( $(get "$f" tries) + 1 ))" || true
      rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
      index_drop "$task"
      tell "$task" "failed:$now" "failed: $err"
      ;;
  esac
  rm -f "$why_file" "$err_file"
}

cmd_tick() {
  local f now sat lock row kind room_waits=0 holder why any_due turn_task turn wait=0
  [ "${1:-}" != --wait ] || wait=1
  [ -d "$Q" ] && compgen -G "$Q/*.entry" >/dev/null || return 0
  lock="$Q/.tick.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    holder=$(cat "$lock/pid" 2>/dev/null) || holder=
    if is_uint "$holder" && kill -0 "$holder" 2>/dev/null; then return 0; fi
    # A lock made under 10 seconds ago whose owner has not written its pid yet
    # is live, not stale.
    if ! is_uint "$holder" && [ $(( $(date +%s) - $(mtime "$lock") )) -lt 10 ]; then return 0; fi
    rm -rf "$lock"
    mkdir "$lock" 2>/dev/null || return 0
  fi
  printf '%s\n' "$$" > "$lock/pid"
  # shellcheck disable=SC2064
  trap "rm -rf '$lock'" EXIT
  now=$(date +%s)
  for f in "$Q"/*.entry; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    if ! why=$(entry_damage "$f"); then
      report_damaged "$f" "$why"
      continue
    fi
    { [ "$(get "$f" state)" = starting ] || [ -d "$Q/$(get "$f" task).claim" ]; } || continue
    reconcile "$f" "$now"
  done
  sat=$(sample_at)
  turn_task=$(live_turn_task)
  # Only an entry whose wait may have cleared is worth the backlog read and the
  # ordering below; a full Mac between samples costs these file reads alone.
  any_due=0
  for f in "$Q"/*.entry; do
    [ -f "$f" ] && entry_ok "$f" && [ "$(get "$f" state)" = queued ] || continue
    # A task with its record was started by a launch outside the queue.
    if [ -f "$STATE/$(get "$f" task).meta" ]; then
      finish_started "$(get "$f" task)" "$now"
      continue
    fi
    kind=$(get "$f" reason_kind)
    case "$kind" in full|unknown) room_waits=1 ;; esac
    { [ -n "$turn_task" ] && [ "$(get "$f" task)" = "$turn_task" ]; } || is_due "$f" "$kind" "$sat" "$now" && any_due=1
  done
  [ "$any_due" = 1 ] || { sampler_if_needed "$room_waits" "$sat"; return 0; }
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] && entry_ok "$f" && [ "$(get "$f" state)" = queued ] || continue
    kind=$(get "$f" reason_kind)
    turn=0
    [ -z "$turn_task" ] || [ "$(get "$f" task)" != "$turn_task" ] || turn=1
    [ "$turn" = 1 ] || is_due "$f" "$kind" "$sat" "$now" || continue
    row=$(row_of "$(get "$f" task)")
    case "$row" in
      error*|*" yes "*|*" yes")
        case "$row" in
          error*) why="its backlog item cannot be read (${row#error }); it is not started until it can" ;;
          *) why="held or blocked in the backlog ($row); it starts after that clears" ;;
        esac
        [ "$(get "$f" reason)" = "$why" ] && [ -n "$(get "$f" skip)" ] || with "$f" reason "$why" skip held
        continue ;;
    esac
    [ -z "$(get "$f" skip)" ] || with "$f" skip ''
    case "$turn:$kind" in
      0:full|0:unknown)
        if yields_to_older "$(get "$f" task)" "$(get "$f" first_refused_at)" "$sat"; then
          with "$f" last_sample_at "$sat"
          continue
        fi ;;
    esac
    try_start "$f" "$sat"
    break
  done < <(
    # The live review turn's holder goes first: its turn is short.
    [ -z "$turn_task" ] || printf '%s\n' "$Q/$turn_task.entry"
    if [ -z "$turn_task" ]; then ordered; else ordered | grep -vxF "$Q/$turn_task.entry"; fi)
  sampler_if_needed "$room_waits" "$sat"
  # --wait: stay until the run this pass started has recorded its outcome.
  if [ "$wait" = 1 ] && [ -n "$RUN_PID" ]; then
    while kill -0 "$RUN_PID" 2>/dev/null; do sleep 0.2; done
  fi
}

# Whether another queued entry should start before <task> (bin/fm-spawn.sh
# asks under the lane admission lock for a start the queue makes): prints it
# and exits 0, or exits 1. The turn holder, then the tick's order; an entry
# skipped as held, already tried on this sample, or claimed is not ahead.
cmd_ahead() {  # <task>
  local task=${1:-} f sat now turn_task t
  valid_task "$task" || { usage >&2; exit 2; }
  [ -f "$Q/$task.entry" ] || exit 1
  sat=$(sample_at); now=$(date +%s); turn_task=$(live_turn_task)
  if [ -n "$turn_task" ] && [ "$turn_task" != "$task" ] && entry_ok "$Q/$turn_task.entry" \
    && [ "$(get "$Q/$turn_task.entry" state)" = queued ] \
    && [ ! -d "$Q/$turn_task.claim" ]; then
    printf '%s\n' "$turn_task"; exit 0
  fi
  [ -z "$turn_task" ] || [ "$turn_task" != "$task" ] || exit 1
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] || continue
    t=$(get "$f" task)
    [ "$t" != "$task" ] || break
    [ -z "$(get "$f" skip)" ] && [ ! -d "$Q/$t.claim" ] || continue
    is_due "$f" "$(get "$f" reason_kind)" "$sat" "$now" || continue
    printf '%s\n' "$t"; exit 0
  done < <(ordered "$task")
  case "$(get "$Q/$task.entry" reason_kind)" in
    full|unknown)
      if yields_to_older "$task" "$(get "$Q/$task.entry" first_refused_at)" "$sat"; then
        printf 'an older wait in another home\n'; exit 0
      fi ;;
  esac
  exit 1
}

# The task of this home that holds the live review turn (bin/fm-review-turn-lib.sh
# owns the turn record), or nothing.
live_turn_task() {
  local root file home task ends
  root=$(fm_firstmate_root_home "$FM_HOME" 2>/dev/null) || return 0
  file="$root/state/review-turns/turn"
  [ -f "$file" ] || return 0
  home=$(sed -n 's/^home=//p' "$file" | head -n 1)
  task=$(sed -n 's/^task=//p' "$file" | head -n 1)
  ends=$(sed -n 's/^ends_at=//p' "$file" | head -n 1)
  [ "$home" = "$(phys "$FM_HOME")" ] && is_uint "$ends" && [ "$ends" -gt "$(date +%s)" ] || return 0
  [ -f "$Q/$task.entry" ] && printf '%s\n' "$task"
}

# Whether an entry's wait may have cleared (the rule in the header).
is_due() {  # <entry-file> <reason-kind> <sample-at> <now>
  local last
  case "$2" in
    full|unknown)
      # A watermark from the future (an older version took an invalid stamp)
      # would hold the entry forever: it counts as never tried.
      last=$(get "$1" last_sample_at); is_uint "$last" && [ "$last" -le "$4" ] || last=0; [ "$3" -gt "$last" ] ;;
    other|spec) last=$(get "$1" last_try_at); is_uint "$last" || last=0; [ $(($4 - last)) -ge $((BACKOFF * 10)) ] ;;
    *) last=$(get "$1" last_try_at); is_uint "$last" || last=0; [ $(($4 - last)) -ge "$BACKOFF" ] ;;
  esac
}

# A room wait needs a fresh sample to be judged: start the one sampler.
sampler_if_needed() {  # <room-waits 0|1> <sample-at>
  local secs
  [ "$1" = 1 ] || return 0
  secs=$(sample_line | tr ' ' '\n' | sed -n 's/^secs=//p' | head -n 1)
  is_uint "$secs" || secs=60
  if [ $(( $(date +%s) - $2 )) -ge $((secs + 10)) ]; then
    FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
      nohup "$SCRIPT_DIR/fm-capacity.sh" --sample-cpu </dev/null >/dev/null 2>&1 &
  fi
}

case "${1:-}" in
  note) shift; cmd_note "$@" ;;
  started) shift; cmd_started "$@" ;;
  tick) shift; cmd_tick "$@" ;;
  run) shift; cmd_run "$@" ;;
  ahead) shift; cmd_ahead "$@" ;;
  list) shift; cmd_list ;;
  drop) shift; cmd_drop "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
