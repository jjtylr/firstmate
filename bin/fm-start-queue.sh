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
#   reason_kind=full|unknown|lanes|project|lock|turn|other reason=<the spawn's words>
#   first_refused_at= last_try_at= last_sample_at= since_at= tries=
#   blocked_full_s= blocked_unknown_s= blocked_other_s= room_seen_at=
#   claim_pid= claim_at= error=
# blocked_full_s counts the seconds the entry waited on a full Mac,
# blocked_unknown_s on an unknown reading and blocked_other_s on everything
# else, each added when the reason changes or the entry ends. room_seen_at is
# the time of the sample the start that succeeded was tried on. A started
# entry moves to state/start-queue/done/<task>.entry with started_at= (kept 7
# days), so the timings stay readable. The local root home keeps a
# machine-wide index, state/start-queue-index/<home key>--<task> holding
# `<first_refused_at> <home>`, so homes take room in the order they were
# refused.
#
# COMMANDS
#   fm-start-queue.sh note <task> <reason-kind> <reason> -- <spawn arguments...>
#       bin/fm-spawn.sh's capacity deferral of a fresh ship or scout, after its
#       brief and dispatch record passed. Creates the entry, or updates its
#       reason and timings, keeping first_refused_at. A spawn the queue itself
#       runs (FM_START_QUEUE_CLAIM set) writes `<kind>\t<reason>` to
#       FM_START_QUEUE_REASON_FILE instead, and the tick records it.
#   fm-start-queue.sh started <task>
#       The spawn launched <task> by hand: its entry, if any, moves to done/.
#   fm-start-queue.sh tick
#       The watcher's pass (no model turn; one directory test when empty).
#       First, an entry left `starting` by a claim whose process is gone is
#       reconciled before any retry: a task record newer than the claim means
#       it started; no record and a Queued (or absent) backlog item means
#       nothing started, so it is queued again; anything else fails with
#       "start uncertain: <what was found>" and is never retried blind. Then
#       at most one entry is tried, the first due one in order (open Sooners
#       through bin/fm-moves.sh pick --no-record, then oldest refusal): a room
#       wait (full, unknown) is due only on a root room sample newer than the
#       one it was last tried on, a lanes, project, lock or turn wait after
#       FM_START_QUEUE_BACKOFF (30) seconds, and a wait the spawn deferred for
#       another reason (an account under its floor, a tracking home's release
#       choices) after ten times that; a held or blocked backlog item is skipped and says so;
#       a room wait yields to an older one queued in another local home whose
#       watcher beat in the last 45 seconds. An entry whose task holds the live
#       review turn (bin/fm-review-turn-lib.sh) is due at once and yields to
#       none, so the review starts inside its turn. An entry whose task already
#       has its record (started by a launch outside the queue) moves to done/. The try claims the entry
#       (state=starting, claim_pid) and runs bin/fm-spawn.sh with the recorded
#       arguments, bounded by FM_START_QUEUE_SPAWN_SECS (900); the spawn
#       rechecks room, authorization, holds, priority and review turns under
#       its own locks. Exit 0 moves the entry to done/ and queues one
#       `check: queued-start <task> started` wake so firstmate confirms the
#       worker; exit 75 queues it again with the new reason; a refusal only
#       because another spawn holds this home's task set or the project's
#       worktree-pool lock queues it again to wait out that lock; any other exit
#       marks it failed with the spawn's last error line and queues one
#       `check: queued-start <task> failed: <fact>` wake. While room waits are
#       queued and the root sample is older than its window plus 10 seconds,
#       the tick starts the one sampler (bin/fm-capacity.sh --sample-cpu, which
#       never runs two).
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
  find "$Q/done" -name '*.entry' -mtime +"$DONE_KEEP_DAYS" -delete 2>/dev/null || true
}

# ---- note and started ------------------------------------------------------

cmd_note() {
  local task=${1:-} kind=${2:-} reason=${3:-} f now argv spec='' acc first tries
  [ "$#" -ge 4 ] && [ "$4" = -- ] || { usage >&2; exit 2; }
  shift 4
  valid_task "$task" || die "note needs a task id, got: $task"
  case "$kind" in full|unknown|lanes|project|lock|turn) ;; *) die "not a capacity reason: $kind" ;; esac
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
  if [ -f "$f" ] && [ "$(get "$f" state)" != failed ]; then
    acc=$(account "$f" "$now")
    tries=$(get "$f" tries); is_uint "$tries" || tries=0
    with "$f" "${acc% *}" "${acc#* }" since_at "$now" reason_kind "$kind" reason "$reason" argv "$argv" \
      last_try_at "$now" tries "$((tries + 1))" state queued spec "$spec" || die "could not update $f"
    first=$(get "$f" first_refused_at)
  else
    printf 'v=1\ntask=%s\nhome=%s\nspec=%s\nargv=%s\nstate=queued\nreason_kind=%s\nreason=%s\nfirst_refused_at=%s\nlast_try_at=%s\nlast_sample_at=%s\nsince_at=%s\ntries=1\nblocked_full_s=0\nblocked_unknown_s=0\nblocked_other_s=0\n' \
      "$task" "$(phys "$FM_HOME")" "$spec" "$argv" "$kind" "${reason//$'\n'/ }" "$now" "$now" "$(sample_at)" "$now" | put "$f" \
      || die "could not write $f"
    first=$now
  fi
  index_put "$task" "$first"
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
sample_at() {
  local at
  at=$(sample_line | tr ' ' '\n' | sed -n 's/^at=//p' | head -n 1)
  is_uint "$at" && printf '%s\n' "$at" || printf '0\n'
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

# An entry left `starting` by a claim whose process is gone.
reconcile() {  # <entry-file> <now>
  local f=$1 now=$2 task pid at row meta_m
  task=$(get "$f" task)
  pid=$(get "$f" claim_pid)
  if is_uint "$pid" && kill -0 "$pid" 2>/dev/null; then return 0; fi
  at=$(get "$f" claim_at); is_uint "$at" || at=0
  if [ -f "$STATE/$task.meta" ]; then
    meta_m=$(mtime "$STATE/$task.meta")
    if [ "$meta_m" -ge "$at" ]; then
      finish_started "$task" "$now" "$(get "$f" room_seen_at)"
      tell "$task" "started:$at" "started (its start was confirmed after the queue's own process ended); confirm the worker is processing its instructions"
      return 0
    fi
  fi
  row=$(row_of "$task")
  case "$row" in
    none|"queued "*)
      if [ ! -f "$STATE/$task.meta" ]; then
        with "$f" state queued claim_pid '' reason "its start was interrupted before it launched anything; it is tried again" \
          || return 1
        rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
        return 0
      fi
      ;;
  esac
  with "$f" state failed claim_pid '' error "start uncertain: backlog item reads '$row'$([ -f "$STATE/$task.meta" ] && printf ', and an older task record exists' || printf ' with no task record')" \
    || return 1
  rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
  tell "$task" "uncertain:$at" "failed: $(get "$f" error); check its endpoint and local copy before dispatching it again"
}

# The queued entries in the order they are tried: open Sooners first (per
# project, bin/fm-moves.sh pick --no-record), then the oldest refusal.
ordered() {
  local f rows ranked project specs first
  rows=$(for f in "$Q"/*.entry; do
    [ -f "$f" ] && [ "$(get "$f" state)" = queued ] || continue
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
yields_to_older() {  # <task> <first_refused_at>
  local dir me f first home task beat now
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
    [ "$(get "$home/state/start-queue/$task.entry" state)" = queued ] || continue
    case "$(get "$home/state/start-queue/$task.entry" reason_kind)" in full|unknown) ;; *) continue ;; esac
    [ -e "$home/state/.last-watcher-beat" ] || continue
    beat=$(mtime "$home/state/.last-watcher-beat")
    [ $((now - beat)) -le 45 ] && return 0
  done
  return 1
}

# Run one claimed entry's spawn; record the outcome.
try_start() {  # <entry-file> <sample-at>
  local f=$1 sat=$2 task argv_json rc=0 why_file err_file pid now kind reason acc err
  local -a argv=()
  task=$(get "$f" task)
  argv_json=$(get "$f" argv)
  while IFS= read -r a; do argv+=("$a"); done < <(printf '%s' "$argv_json" | jq -r '.[]')
  [ "${#argv[@]}" -gt 0 ] || { with "$f" state failed error "the recorded spawn arguments are empty"; tell "$task" "argv" "failed: its recorded spawn arguments are empty"; return 0; }
  mkdir "$Q/$task.claim" 2>/dev/null || return 0
  now=$(date +%s)
  why_file=$(mktemp "${TMPDIR:-/tmp}/fm-start-queue-why.XXXXXX") || { rmdir "$Q/$task.claim"; return 1; }
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-start-queue-err.XXXXXX") || { rm -f "$why_file"; rmdir "$Q/$task.claim"; return 1; }
  with "$f" state starting claim_at "$now" last_try_at "$now" last_sample_at "$sat" room_seen_at "$sat" || return 1
  FM_START_QUEUE_CLAIM="$task:$now" FM_START_QUEUE_REASON_FILE=$why_file FM_HOME=$FM_HOME \
    FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA \
    fm_run_timed "$SPAWN_SECS" "$SCRIPT_DIR/fm-spawn.sh" "${argv[@]}" </dev/null >/dev/null 2>"$err_file" &
  pid=$!
  printf '%s\n' "$pid" > "$Q/$task.claim/pid"
  with "$f" claim_pid "$pid" || true
  wait "$pid" || rc=$?
  now=$(date +%s)
  case "$rc" in
    0)
      finish_started "$task" "$now" "$sat"
      tell "$task" "started:$now" "started from the start queue; confirm the worker is processing its instructions"
      ;;
    75)
      kind=$(cut -f1 "$why_file" 2>/dev/null); reason=$(cut -f2- "$why_file" 2>/dev/null)
      [ -n "$kind" ] || { kind=other; reason=$(grep -m 1 '^deferred:' "$err_file" | cut -c1-400); }
      acc=$(account "$f" "$now")
      with "$f" "${acc% *}" "${acc#* }" since_at "$now" state queued claim_pid '' reason_kind "$kind" reason "$reason" \
        tries "$(( $(get "$f" tries) + 1 ))" || true
      rmdir "$Q/$task.claim" 2>/dev/null || rm -rf "$Q/$task.claim"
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
      case "$err" in
        *"task set is locked by another spawn"*|*"slot allocation or return is in progress"*|*"holds the shared project lock"*)
          # Another spawn or cleanup in this home or on this project holds a
          # lock the spawn will not race: not this task's failure.
          with "$f" state queued claim_pid '' last_try_at "$now" reason "$err" || true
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
  local f now sat lock row kind room_waits=0 holder why any_due turn_task turn
  [ -d "$Q" ] && compgen -G "$Q/*.entry" >/dev/null || return 0
  lock="$Q/.tick.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    holder=$(cat "$lock/pid" 2>/dev/null) || holder=
    if is_uint "$holder" && kill -0 "$holder" 2>/dev/null; then return 0; fi
    rm -rf "$lock"
    mkdir "$lock" 2>/dev/null || return 0
  fi
  printf '%s\n' "$$" > "$lock/pid"
  # shellcheck disable=SC2064
  trap "rm -rf '$lock'" EXIT
  now=$(date +%s)
  for f in "$Q"/*.entry; do
    [ -f "$f" ] && [ "$(get "$f" state)" = starting ] || continue
    reconcile "$f" "$now"
  done
  sat=$(sample_at)
  turn_task=$(live_turn_task)
  # Only an entry whose wait may have cleared is worth the backlog read and the
  # ordering below; a full Mac between samples costs these file reads alone.
  any_due=0
  for f in "$Q"/*.entry; do
    [ -f "$f" ] && [ "$(get "$f" state)" = queued ] || continue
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
    [ -n "$f" ] && [ -f "$f" ] || continue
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
        [ "$(get "$f" reason)" = "$why" ] || with "$f" reason "$why"
        continue ;;
    esac
    case "$turn:$kind" in
      0:full|0:unknown)
        if yields_to_older "$(get "$f" task)" "$(get "$f" first_refused_at)"; then
          with "$f" last_sample_at "$sat"
          continue
        fi ;;
    esac
    try_start "$f" "$sat"
    break
  done < <(ordered)
  sampler_if_needed "$room_waits" "$sat"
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
    full|unknown) last=$(get "$1" last_sample_at); is_uint "$last" || last=0; [ "$3" -gt "$last" ] ;;
    other) last=$(get "$1" last_try_at); is_uint "$last" || last=0; [ $(($4 - last)) -ge $((BACKOFF * 10)) ] ;;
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
  tick) shift; cmd_tick ;;
  list) shift; cmd_list ;;
  drop) shift; cmd_drop "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
