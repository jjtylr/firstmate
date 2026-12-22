#!/usr/bin/env bash
# fm-review-turn-lib.sh - give a review that machine pressure turned away one
# turn before another home's fresh build (sourced by bin/fm-spawn.sh).
#
# docs/configuration.md "Review turns (config/review-turns)" owns the switch
# and the behaviour in operator terms; this header owns the records and rules.
#
# SWITCH. config/review-turns in the local root home (fm_firstmate_root_home),
# so one file governs every home on this machine. Its first line that is
# neither blank nor a comment must be `on`; any later line may be
# `turn-seconds <N>` with 10 <= N <= 300 (default 90). An absent, unreadable,
# or otherwise malformed file is off, never a refusal. Every spawn reads it
# fresh, so switching off needs no restart. At or after
# FM_REVIEW_TURNS_HARD_END (2027-01-03T23:59:00Z) the feature is off whatever
# the file says and nothing is written. FM_REVIEW_TURNS_NOW is a test clock.
#
# RECORDS, all under <root>/state/review-turns/ except the two per-home ones,
# each one key=value per line, written whole through a temporary file and mv:
#   waits/<home-key>--<task>  a fresh review whose lane gate (fm-capacity.sh
#     --spawn-gate exit 75, the one refusal that proves machine pressure)
#     turned it away: home=, task=, review_of=, deferred_at= (first such
#     refusal), turn= (empty until granted; one turn per wait, ever). A later
#     refusal with the same review_of keeps deferred_at and turn; a different
#     review_of (replaced work) starts a new record. <home-key> is the cksum of
#     the home's physical path. Removed when that task starts.
#   turn  the one live turn: turn_id=, home=, task=, granted_at=, ends_at=,
#     yielded_home=, yielded_task=.
#   <home>/state/review-turn-yields/<task>  a build that yielded: turn_id=, at=.
#     A build yields to at most one turn; removed when it starts.
#   <home>/state/review-turn-retry/<task>  the yielded build's retry: turn_id=,
#     due= (the turn's ends_at), review= (the review it yielded to). Whoever
#     first renames it to <task>.claimed.<pid> sends that home's one
#     `check: review-turn-retry <task>` wake and removes it, so a retry is
#     sent once; a claim over a minute old (its sender died mid-send) is
#     returned by the next scan.
#
# ELIGIBILITY of a waiting review. File facts (cheap, re-checked under the lane
# lock): the brief exists and its `Review of:` fact equals review_of; the task
# has no state/<task>.meta (not started); the reviewed task resolves and keeps
# its state record; deferred_at is under 24 hours old. Live facts (read before
# the lane lock, since they run subprocesses): the review's backlog item reads
# queued and not held or blocked, and the owning home's watcher is healthy.
# Anything unreadable is ineligible, which restores ordinary ordering and never
# refuses a spawn.
#
# DECISION (fm_review_turn_decide, under the lane lock, after the lane gate
# admitted a fresh ship or scout): a live turn naming this task is taken; a
# live turn for another review makes this build yield unless it already
# yielded to a different turn; with no live turn, a build that never yielded
# grants the oldest eligible waiting review (earliest deferred_at, then home
# path, then task id) a turn and yields; otherwise it launches as before.
# A turn is live while now < ends_at and its review is still eligible.
#
# ENDING A TURN, and the yielded build's retry (T = turn-seconds, P = the
# yielding home's watcher poll):
#   taken      the review's record is published: its spawn removes the turn
#              under the lane lock and, once the lock is released, sends the
#              retry at once.
#   refused    the review's spawn, holding the turn, exits without a record
#              (any gate, any failure): its EXIT path removes the turn, keeps
#              the wait's turn= so no second turn is granted, and sends the
#              retry at once.
#   cancelled, held, replaced, owner dead (its watcher is not healthy), the
#   machine restarted (ends_at passed or the owner's watcher not yet up),
#   expired (now >= ends_at), switched off or past the hard end: the turn reads
#              ended to every reader. The yielding home's watcher runs
#              `fm-review-turn-lib.sh retry-scan <home>` each poll while it holds
#              a retry record, and sends the retry within P; a contender under
#              the lane lock removes the ended turn file.
# The longest a yielded build waits is T + P, when the review's home never
# dispatches it. The lane lock is never held across a wake, a backlog read, or
# a watcher check.

# shellcheck disable=SC2034 # the FM_REVIEW_TURN_* results are read by bin/fm-spawn.sh, and the wake bindings by fm_wake_append.
FM_REVIEW_TURNS_HARD_END=1799020740
FM_REVIEW_TURN_LIB_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || FM_REVIEW_TURN_LIB_DIR=
FM_REVIEW_TURN_MAX_WAIT_AGE=86400

fm_review_turns_now() {
  if [ -n "${FM_REVIEW_TURNS_NOW:-}" ]; then
    printf '%s\n' "$FM_REVIEW_TURNS_NOW"
  else
    date +%s
  fi
}

# fm_review_turns_on <root-home>: 0 when the switch is on and the hard end has
# not passed; sets FM_REVIEW_TURN_SECONDS.
fm_review_turns_on() {
  local file="$1/config/review-turns" line seen=0 now secs=90
  FM_REVIEW_TURN_SECONDS=
  [ -f "$file" ] && [ -r "$file" ] || return 1
  now=$(fm_review_turns_now)
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  [ "$now" -lt "$FM_REVIEW_TURNS_HARD_END" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    if [ "$seen" = 0 ]; then
      [ "$line" = on ] || return 1
      seen=1
      continue
    fi
    case "$line" in
      turn-seconds\ *)
        secs=${line#turn-seconds }
        secs=${secs#"${secs%%[![:space:]]*}"}
        case "$secs" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#secs}" -le 3 ] && [ "$secs" -ge 10 ] && [ "$secs" -le 300 ] || return 1
        ;;
      *) return 1 ;;
    esac
  done < "$file"
  [ "$seen" = 1 ] || return 1
  FM_REVIEW_TURN_SECONDS=$secs
}

fm_review_turn_kv() {  # <file> <key>: print the value; 1 when the file is unreadable
  [ -f "$1" ] || return 1
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

fm_review_turn_write() {  # <file>: stdin becomes the file, whole
  local tmp
  mkdir -p "$(dirname "$1")" 2>/dev/null || return 1
  tmp="$1.tmp.$$"
  cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$1" 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null
  return 1
}

fm_review_turn_home_key() {  # <home>
  printf '%s' "$1" | cksum | awk '{print $1}'
}

fm_review_turn_wait_path() {  # <root> <home> <task>
  printf '%s/state/review-turns/waits/%s--%s\n' "$1" "$(fm_review_turn_home_key "$2")" "$3"
}

fm_review_turn_brief_review_of() {  # <home> <task>
  local brief="$1/data/$2/brief.md" fact value
  [ -f "$brief" ] || return 1
  while IFS=$'\t' read -r fact value _; do
    [ "$fact" = review-of ] && { printf '%s\n' "$value"; return 0; }
  done < <(fm_facts_read < "$brief")
  return 1
}

# fm_review_turn_note_wait <root> <home> <task> <review_of> <now>: record a
# machine-pressure refusal of a fresh review (under the lane lock).
fm_review_turn_note_wait() {
  local root=$1 home=$2 task=$3 review_of=$4 now=$5 path deferred turn=
  path=$(fm_review_turn_wait_path "$root" "$home" "$task")
  deferred=$now
  if [ "$(fm_review_turn_kv "$path" review_of)" = "$review_of" ] &&
    [ "$(fm_review_turn_kv "$path" home)" = "$home" ]; then
    deferred=$(fm_review_turn_kv "$path" deferred_at)
    case "$deferred" in ''|*[!0-9]*) deferred=$now ;; esac
    turn=$(fm_review_turn_kv "$path" turn)
  fi
  printf 'home=%s\ntask=%s\nreview_of=%s\ndeferred_at=%s\nturn=%s\n' \
    "$home" "$task" "$review_of" "$deferred" "$turn" | fm_review_turn_write "$path"
}

# fm_review_turn_files_ok <wait-file> <now>: the cheap file facts above.
fm_review_turn_files_ok() {
  local file=$1 now=$2 home task review_of deferred reviewed
  home=$(fm_review_turn_kv "$file" home) || return 1
  task=$(fm_review_turn_kv "$file" task) || return 1
  review_of=$(fm_review_turn_kv "$file" review_of) || return 1
  deferred=$(fm_review_turn_kv "$file" deferred_at) || return 1
  [ -n "$home" ] && [ -n "$task" ] && [ -n "$review_of" ] || return 1
  case "$deferred" in ''|*[!0-9]*) return 1 ;; esac
  [ "$((now - deferred))" -lt "$FM_REVIEW_TURN_MAX_WAIT_AGE" ] || return 1
  [ "${file##*/}" = "$(fm_review_turn_home_key "$home")--$task" ] || return 1
  [ ! -e "$home/state/$task.meta" ] || return 1
  [ "$(fm_review_turn_brief_review_of "$home" "$task")" = "$review_of" ] || return 1
  reviewed=$(fm_facts_review_task "$home/data" "$home/state" "$review_of") || return 1
  [ -n "$reviewed" ] && [ -f "$home/state/$reviewed.meta" ] || return 1
}

# fm_review_turn_live_ok <wait-file>: the live facts above (subprocesses).
fm_review_turn_live_ok() {
  local file=$1 home task watch_path
  home=$(fm_review_turn_kv "$file" home) || return 1
  task=$(fm_review_turn_kv "$file" task) || return 1
  fm_backlog_row_probe "$home/data" "$task" >/dev/null 2>&1 || return 1
  [ "$FM_BACKLOG_ROW_RESULT" = found ] && [ "$FM_BACKLOG_ROW_STATE" = "queued no no" ] || return 1
  watch_path=$(cat "$home/state/.watch.lock/watcher-path" 2>/dev/null) || return 1
  [ -n "$watch_path" ] || return 1
  fm_watcher_healthy "$home/state" "$watch_path" "${FM_GUARD_GRACE:-300}" "$home" || return 1
}

# fm_review_turn_prepare <root> <now>: before the lane lock, list the waiting
# reviews that pass every eligibility fact, best first, in FM_REVIEW_TURN_ELIGIBLE
# (one wait-file path per line).
fm_review_turn_prepare() {
  local root=$1 now=$2 file rows=''
  FM_REVIEW_TURN_ELIGIBLE=
  for file in "$root/state/review-turns/waits"/*; do
    [ -f "$file" ] || continue
    case "$file" in *.tmp.*) continue ;; esac
    fm_review_turn_files_ok "$file" "$now" || continue
    fm_review_turn_live_ok "$file" || continue
    rows="$rows$(fm_review_turn_kv "$file" deferred_at)	$(fm_review_turn_kv "$file" home)	$(fm_review_turn_kv "$file" task)	$file
"
  done
  [ -n "$rows" ] || return 0
  FM_REVIEW_TURN_ELIGIBLE=$(printf '%s' "$rows" | LC_ALL=C sort -t "$(printf '\t')" -k1,1n -k2,2 -k3,3 | cut -f4)
}

fm_review_turn_in_eligible() {  # <wait-file>
  [ -n "$FM_REVIEW_TURN_ELIGIBLE" ] && printf '%s\n' "$FM_REVIEW_TURN_ELIGIBLE" | grep -qxF -- "$1"
}

# fm_review_turn_live <root> <now>: 0 when the turn file names a live turn;
# sets FM_REVIEW_TURN_ID, FM_REVIEW_TURN_HOME, FM_REVIEW_TURN_TASK,
# FM_REVIEW_TURN_ENDS. Under the lane lock: the review's live facts come from
# fm_review_turn_prepare's list, its file facts are read again now.
fm_review_turn_live() {
  local root=$1 now=$2 turn="$1/state/review-turns/turn" wait
  FM_REVIEW_TURN_ID='' FM_REVIEW_TURN_HOME='' FM_REVIEW_TURN_TASK='' FM_REVIEW_TURN_ENDS=''
  [ -f "$turn" ] || return 1
  FM_REVIEW_TURN_ID=$(fm_review_turn_kv "$turn" turn_id)
  FM_REVIEW_TURN_HOME=$(fm_review_turn_kv "$turn" home)
  FM_REVIEW_TURN_TASK=$(fm_review_turn_kv "$turn" task)
  FM_REVIEW_TURN_ENDS=$(fm_review_turn_kv "$turn" ends_at)
  [ -n "$FM_REVIEW_TURN_ID" ] && [ -n "$FM_REVIEW_TURN_HOME" ] && [ -n "$FM_REVIEW_TURN_TASK" ] || return 1
  case "$FM_REVIEW_TURN_ENDS" in ''|*[!0-9]*) return 1 ;; esac
  [ "$now" -lt "$FM_REVIEW_TURN_ENDS" ] || return 1
  wait=$(fm_review_turn_wait_path "$root" "$FM_REVIEW_TURN_HOME" "$FM_REVIEW_TURN_TASK")
  [ "$(fm_review_turn_kv "$wait" turn)" = "$FM_REVIEW_TURN_ID" ] || return 1
  fm_review_turn_files_ok "$wait" "$now" || return 1
  fm_review_turn_in_eligible "$wait"
}

# fm_review_turn_decide <root> <home> <task> <now>: under the lane lock, after
# the lane gate admitted this fresh spawn. Sets FM_REVIEW_TURN_DECISION to
# launch, take, or yield (and the FM_REVIEW_TURN_* fields of the turn involved).
fm_review_turn_decide() {
  local root=$1 home=$2 task=$3 now=$4 file mine yielded='' wait granted
  FM_REVIEW_TURN_DECISION=launch
  mine=$(fm_review_turn_wait_path "$root" "$home" "$task")
  # A wait whose file facts no longer hold (started, replaced, reviewed work
  # gone, too old) confers nothing; drop it.
  for file in "$root/state/review-turns/waits"/*; do
    [ -f "$file" ] || continue
    case "$file" in *.tmp.*) continue ;; esac
    fm_review_turn_files_ok "$file" "$now" || rm -f "$file" 2>/dev/null || true
  done
  [ -f "$home/state/review-turn-yields/$task" ] && yielded=$(fm_review_turn_kv "$home/state/review-turn-yields/$task" turn_id)
  if fm_review_turn_live "$root" "$now"; then
    if [ "$FM_REVIEW_TURN_HOME" = "$home" ] && [ "$FM_REVIEW_TURN_TASK" = "$task" ]; then
      FM_REVIEW_TURN_DECISION=take
    elif [ -z "$yielded" ] || [ "$yielded" = "$FM_REVIEW_TURN_ID" ]; then
      FM_REVIEW_TURN_DECISION=yield
    fi
    return 0
  fi
  # No live turn: an ended one confers nothing.
  [ ! -f "$root/state/review-turns/turn" ] || rm -f "$root/state/review-turns/turn" 2>/dev/null || true
  FM_REVIEW_TURN_ID='' FM_REVIEW_TURN_HOME='' FM_REVIEW_TURN_TASK='' FM_REVIEW_TURN_ENDS=''
  [ -z "$yielded" ] || return 0
  [ -n "$FM_REVIEW_TURN_ELIGIBLE" ] || return 0
  while IFS= read -r wait; do
    [ -n "$wait" ] && [ "$wait" != "$mine" ] || continue
    [ -f "$wait" ] && [ -z "$(fm_review_turn_kv "$wait" turn)" ] || continue
    fm_review_turn_files_ok "$wait" "$now" || continue
    granted=$wait
    break
  done <<< "$FM_REVIEW_TURN_ELIGIBLE"
  [ -n "${granted:-}" ] || return 0
  FM_REVIEW_TURN_HOME=$(fm_review_turn_kv "$granted" home)
  FM_REVIEW_TURN_TASK=$(fm_review_turn_kv "$granted" task)
  FM_REVIEW_TURN_ID="$now-$(fm_review_turn_home_key "$FM_REVIEW_TURN_HOME")-$FM_REVIEW_TURN_TASK"
  FM_REVIEW_TURN_ENDS=$((now + FM_REVIEW_TURN_SECONDS))
  FM_REVIEW_TURN_DEFERRED_AT=$(fm_review_turn_kv "$granted" deferred_at)
  printf 'turn_id=%s\nhome=%s\ntask=%s\ngranted_at=%s\nends_at=%s\nyielded_home=%s\nyielded_task=%s\n' \
    "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_HOME" "$FM_REVIEW_TURN_TASK" "$now" "$FM_REVIEW_TURN_ENDS" "$home" "$task" |
    fm_review_turn_write "$root/state/review-turns/turn" || return 0
  sed "s/^turn=.*/turn=$FM_REVIEW_TURN_ID/" "$granted" | fm_review_turn_write "$granted" || {
    rm -f "$root/state/review-turns/turn" 2>/dev/null || true
    return 0
  }
  FM_REVIEW_TURN_GRANTED=1
  FM_REVIEW_TURN_DECISION=yield
}

# fm_review_turn_started <root> <home> <task>: this task's record is published;
# its wait and yield records go, and a turn naming it is used up.
# A turn it held is captured for fm_review_turn_notify_yielded, which runs
# once the lane lock is released.
fm_review_turn_started() {
  local root=$1 home=$2 task=$3
  rm -f "$(fm_review_turn_wait_path "$root" "$home" "$task")" "$home/state/review-turn-yields/$task" 2>/dev/null || true
  fm_review_turn_release "$root" "$home" "$task" || true
}

# fm_review_turn_release <root> <home> <task>: when the turn names this task,
# remove it and keep who yielded to it in FM_REVIEW_TURN_RELEASED_* (the wait's
# turn= stays, so the review never gets a second turn). 1 when it held none.
fm_review_turn_release() {
  local root=$1 home=$2 task=$3 turn="$1/state/review-turns/turn"
  FM_REVIEW_TURN_RELEASED_ID='' FM_REVIEW_TURN_RELEASED_HOME='' FM_REVIEW_TURN_RELEASED_TASK=''
  [ -f "$turn" ] || return 1
  [ "$(fm_review_turn_kv "$turn" home)" = "$home" ] && [ "$(fm_review_turn_kv "$turn" task)" = "$task" ] || return 1
  FM_REVIEW_TURN_RELEASED_ID=$(fm_review_turn_kv "$turn" turn_id)
  FM_REVIEW_TURN_RELEASED_HOME=$(fm_review_turn_kv "$turn" yielded_home)
  FM_REVIEW_TURN_RELEASED_TASK=$(fm_review_turn_kv "$turn" yielded_task)
  rm -f "$turn" 2>/dev/null || true
}

# fm_review_turn_notify_yielded <review task> <why>: after every lock is
# released, send the build that yielded to the released turn its retry.
fm_review_turn_notify_yielded() {
  [ -n "${FM_REVIEW_TURN_RELEASED_HOME:-}" ] && [ -n "${FM_REVIEW_TURN_RELEASED_TASK:-}" ] || return 0
  fm_review_turn_send_retry "$FM_REVIEW_TURN_RELEASED_HOME" "$FM_REVIEW_TURN_RELEASED_TASK" \
    "$FM_REVIEW_TURN_RELEASED_ID" "review $1 $2" >/dev/null || true
  FM_REVIEW_TURN_RELEASED_HOME='' FM_REVIEW_TURN_RELEASED_TASK=''
}

# fm_review_turn_send_retry <home> <task> <turn_id> <why>: claim the build's
# retry record (one rename, so the retry is sent once) and queue that home's
# `check: review-turn-retry` wake; prints the wake line. 1 when the record is
# gone, names another turn, or was claimed by another sender.
fm_review_turn_send_retry() {
  local home=$1 task=$2 id=$3 why=$4 file="$1/state/review-turn-retry/$2" claimed line review
  [ -f "$file" ] || return 1
  [ -z "$id" ] || [ "$(fm_review_turn_kv "$file" turn_id)" = "$id" ] || return 1
  claimed="$file.claimed.$$"
  mv "$file" "$claimed" 2>/dev/null || return 1
  review=$(fm_review_turn_kv "$claimed" review)
  line="check: review-turn-retry $task: the review turn it yielded to has ended ($why); dispatch it again now"
  if ! fm_review_turn_wake "$home" "review-turn-retry:$task" "$line"; then
    mv -f "$claimed" "$file" 2>/dev/null || true
    return 1
  fi
  rm -f "$claimed" 2>/dev/null || true
  if [ -e "$home/config/fleet-ledger" ] && [ -n "${FM_REVIEW_TURN_LIB_DIR:-}" ]; then
    FM_HOME=$home FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      "$FM_REVIEW_TURN_LIB_DIR/fm-fleet-ledger.sh" waiting "$task" fm:capacity capacity ${review:+--origin "$review"} >/dev/null 2>&1 || true
  fi
  printf '%s\n' "$line"
}

# fm_review_turn_end_why <root> <turn_id> <now>: 0 with the reason on stdout
# when that turn has ended for every reader; 1 while it is live.
fm_review_turn_end_why() {
  local root=$1 id=$2 now=$3 turn="$1/state/review-turns/turn" ends home task wait
  fm_review_turns_on "$root" || { printf 'review turns are off\n'; return 0; }
  if [ ! -f "$turn" ] || [ "$(fm_review_turn_kv "$turn" turn_id)" != "$id" ]; then
    printf 'the turn was taken or cleared\n'
    return 0
  fi
  ends=$(fm_review_turn_kv "$turn" ends_at)
  case "$ends" in ''|*[!0-9]*) printf 'the turn record is unreadable\n'; return 0 ;; esac
  [ "$now" -lt "$ends" ] || { printf 'the turn expired\n'; return 0; }
  home=$(fm_review_turn_kv "$turn" home)
  task=$(fm_review_turn_kv "$turn" task)
  wait=$(fm_review_turn_wait_path "$root" "$home" "$task")
  if [ "$(fm_review_turn_kv "$wait" turn)" != "$id" ] || ! fm_review_turn_files_ok "$wait" "$now"; then
    printf 'review %s was cancelled, replaced, or started\n' "$task"
    return 0
  fi
  fm_review_turn_live_ok "$wait" || {
    printf 'review %s is held or blocked, or its home is not running\n' "$task"
    return 0
  }
  return 1
}

# fm_review_turn_retry_scan <home> <now>: the yielding home's per-poll check.
# For each retry record whose turn has ended, send its retry. Prints each wake
# line sent. A home whose root cannot be resolved reads every turn as ended,
# which restores ordinary ordering.
fm_review_turn_retry_scan() {
  local home=$1 now=$2 root file task id why
  [ -d "$home/state/review-turn-retry" ] || return 0
  root=$(fm_firstmate_root_home "$home" 2>/dev/null) || root=
  # A claim over a minute old belongs to a sender that died before its wake
  # (a crash or restart mid-send); it goes back to be sent here.
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    [ -e "${file%.claimed.*}" ] || mv "$file" "${file%.claimed.*}" 2>/dev/null || true
  done < <(find "$home/state/review-turn-retry" -maxdepth 1 -type f -name '*.claimed.*' -mmin +1 2>/dev/null)
  for file in "$home/state/review-turn-retry"/*; do
    [ -f "$file" ] || continue
    case "$file" in *.tmp.*|*.claimed.*) continue ;; esac
    task=${file##*/}
    id=$(fm_review_turn_kv "$file" turn_id) || continue
    if [ -n "$root" ]; then
      why=$(fm_review_turn_end_why "$root" "$id" "$now") || continue
    else
      why='its root home cannot be resolved'
    fi
    fm_review_turn_send_retry "$home" "$task" "$id" "$why" || true
  done
}

fm_review_turn_iso() {  # <epoch>
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s\n' "$1"
}

# fm_review_turn_yield_records <home> <task> <now>: after the lane lock is
# released, record this build's yield and retry and prompt the owning home.
fm_review_turn_yield_records() {
  local home=$1 task=$2 now=$3 owner=$FM_REVIEW_TURN_HOME review=$FM_REVIEW_TURN_TASK since=''
  [ -f "$home/state/review-turn-yields/$task" ] ||
    printf 'turn_id=%s\nat=%s\n' "$FM_REVIEW_TURN_ID" "$now" | fm_review_turn_write "$home/state/review-turn-yields/$task" || true
  printf 'turn_id=%s\ndue=%s\nreview=%s\n' "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_ENDS" "$review" |
    fm_review_turn_write "$home/state/review-turn-retry/$task" || true
  [ "${FM_REVIEW_TURN_GRANTED:-0}" = 1 ] || return 0
  [ -z "${FM_REVIEW_TURN_DEFERRED_AT:-}" ] || since=" since $(fm_review_turn_iso "$FM_REVIEW_TURN_DEFERRED_AT")"
  fm_review_turn_wake "$owner" "review-turn:$review" \
    "check: review-turn $review: this review was turned away for machine pressure$since and now holds the next opening until $(fm_review_turn_iso "$FM_REVIEW_TURN_ENDS"); dispatch it again now exactly as it was dispatched" || true
}

# fm_review_turn_wake <home> <key> <payload>: one check wake in another home's
# queue, its paths bound only for this call.
fm_review_turn_wake() {
  local FM_HOME=$1 STATE="$1/state" CONFIG="$1/config"
  local FM_WAKE_QUEUE="$1/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$1/state/.wake-queue.lock"
  fm_wake_append check "$2" "$3" >/dev/null 2>&1
}

# CLI for the watcher: `fm-review-turn-lib.sh retry-scan <home>` prints the
# wake lines it queued in that home. Sourcing the file defines functions only.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  [ -n "$FM_REVIEW_TURN_LIB_DIR" ] || exit 1
  # shellcheck source=bin/fm-wake-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-dispatch-facts-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-dispatch-facts-lib.sh"
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-backlog-transition-lib.sh"
  case "${1:-}" in
    retry-scan)
      [ -n "${2:-}" ] && [ -d "$2" ] || { echo "usage: fm-review-turn-lib.sh retry-scan <home>" >&2; exit 2; }
      fm_review_turn_retry_scan "$(CDPATH='' cd -- "$2" && pwd -P)" "$(fm_review_turns_now)"
      ;;
    *) echo "usage: fm-review-turn-lib.sh retry-scan <home>" >&2; exit 2 ;;
  esac
fi
