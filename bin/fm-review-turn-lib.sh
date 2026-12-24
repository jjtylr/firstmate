#!/usr/bin/env bash
# fm-review-turn-lib.sh - give a review that machine pressure turned away one
# turn before another home's fresh build (sourced by bin/fm-spawn.sh; also a
# small command for the watcher and the yield timer, see CLI at the end).
#
# docs/configuration.md "Review turns (config/review-turns)" owns the switch
# and the behaviour in operator terms; this header owns the records and rules.
#
# SWITCH. config/review-turns in the local root home (fm_firstmate_root_home),
# so one file governs every home on this machine. Its first line that is
# neither blank nor a comment must be `on`; any later line may be
# `turn-seconds <N>` with 10 <= N <= 20 (default 20), so a build that yields is
# asked again within 30 s whatever the review does (ENDING A TURN). An absent, unreadable, or
# otherwise malformed file is off, never a refusal. Every spawn reads it fresh,
# again once it holds the lane lock, and again at the decision (DECISION), so
# switching off needs no restart. At
# or after FM_REVIEW_TURNS_HARD_END (2027-01-03T23:59:00Z) the feature is off
# whatever the file says and nothing is written. Tests only:
# FM_REVIEW_TURNS_NOW (or a file named by FM_REVIEW_TURNS_NOW_FILE) is the
# clock, FM_REVIEW_TURN_TIMER=0 stops the yield timer, and
# FM_REVIEW_TURN_TEST_KILL=before-turn|after-turn kills a granting spawn there
# and after-wake kills a sender between queuing a wake and removing its record;
# FM_REVIEW_TURN_TEST_PAUSE=<file> holds a grant before its commit while
# <file> exists.
#
# MACHINE PRESSURE. Only a lane-gate refusal (fm-capacity.sh --spawn-gate exit
# 75) whose every reason is a measured reading of a full machine (lanes full,
# memory, cpu, load, disk, swap, io, thermal, an external pressure level)
# counts. A refusal that names an unreadable or missing reading, a captain
# reserve, battery power, or a damped budget confers nothing
# (fm_review_turn_pressure), and so do project limits and the lock timeout.
#
# RECORDS, all under <root>/state/review-turns/ except the two per-home ones,
# each one key=value per line, written whole through a temporary file and mv:
#   waits/<home-key>--<task>  a fresh review turned away for machine pressure:
#     home=, task=, review_of=, brief=<cksum of its brief>, reviewed=<the
#     reviewed task, its pr= and its worktree head>, deferred_at= (first such
#     refusal). A later refusal with the same review_of, brief, and reviewed
#     work keeps deferred_at; anything else (replaced or re-scoped work, a new
#     head) starts a new wait. <home-key> is the cksum of the home's physical
#     path. Removed when that task starts or the wait stops holding.
#   waits/<home-key>--<task>.spent  that wait's grants: wait=<its deferred_at
#     and brief>, turn_id=, grants=N, prompted=0|1. A wait whose owner was
#     prompted, or that was granted FM_REVIEW_TURN_MAX_GRANTS times without a
#     prompt getting through, gets no further turn. A turn that ends with its
#     prompt never tried gives its grant back (turn_id becomes returned-<id>),
#     so a granting spawn killed before prompting costs the review nothing.
#   turn  the one live turn: turn_id=, home=, task=, wait=, granted_at=,
#     ends_at=, yielded_home=, yielded_task=.
#   prompts/<turn_id>  the owning home's prompt, until it is queued there:
#     turn_id=, home=, task=, deferred_at=, ends_at=, and tried=1 once a
#     delivery failed. Every home's watcher sends a pending one at its next
#     poll, so a prompt a killed spawn left reaches the owner within a poll;
#     one whose turn is not committed yet is left until its ends_at.
#   <home>/state/review-turn-yields/<task>  a build that yielded: turn_id=,
#     at=, review=. A build yields to at most one turn; removed when it starts.
#   <home>/state/review-turn-retry/<task>  the yielded build's retry: turn_id=,
#     due= (the turn's ends_at), review=. It and a prompt are removed once
#     their wake is queued (AT-LEAST-ONCE WAKES).
# A grant writes the yield, retry, prompt, and spent records before the turn
# itself, all under the lane lock, so a spawn killed at any point leaves the
# build's retry durable; a failed write grants nothing and the build launches.
#
# AT-LEAST-ONCE WAKES. The owning home's `check: review-turn` prompt and the
# yielded home's `check: review-turn-retry` are queued under that home's own
# wake-queue lock: the record is re-read, the wake is queued unless a queued
# row already carries it, and the record is removed after it, before the lock
# is released. A sender that dies before removing the record leaves it for the
# next sender, so a wake is never lost; one that died after queuing may cause
# a second copy once the first was acknowledged, and a second dispatch of a
# started task is refused (fm_review_turn_wake_once). A dead sender's lock is
# reclaimed by the next.
#
# ELIGIBILITY of a waiting review for a grant, all read fresh under the lane
# lock: the brief exists with the same `Review of:` fact and checksum; the task
# has no state/<task>.meta; the reviewed task resolves and keeps its state
# record, pr= and head; deferred_at is under 24 hours old; the wait is not
# spent; its backlog item reads queued and not held or blocked; and its home's
# watcher is healthy, so the prompt can reach it. Anything unreadable is
# ineligible, which restores ordinary ordering and never refuses a spawn.
# Backlog and watcher facts are read before the lock to rank the waits, then
# once more under it for the one review about to be granted.
#
# DECISION (fm_review_turn_decide, under the lane lock, after the lane gate
# admitted a fresh ship or scout; it reads the switch and clock again at the
# decision and once more just before writing a grant): a live turn naming this
# task is taken; a live turn for another review makes this build yield unless
# it already yielded to a different turn; with no live turn, a build that never
# yielded walks the eligible waits oldest first (earliest deferred_at, then
# home path, then task id): reaching its own wait it launches, otherwise it
# grants the first one a turn and yields.
# A turn is live while the switch is on, now < ends_at, and its wait still
# holds by its file facts; a hold or a stopped watcher after the grant does not
# end it early, since prompting the owner can itself stop that watcher.
#
# ENDING A TURN, and the yielded build's retry (T = turn-seconds <= 20):
#   taken      the review's record is published: its spawn removes the turn
#              under the lane lock and, once every lock is released, sends the
#              retry at once.
#   refused    the review's spawn exits without a record (any gate, any
#              failure): its EXIT path retakes the lane lock for up to 10 s,
#              removes the turn only if it still names this task, and sends
#              the retry at once. A start the start queue makes that was
#              refused only because another operation held a lock keeps the
#              turn instead: the queue tries the holder again on its next pass
#              (bin/fm-start-queue.sh), and expiry still bounds it.
#   anything else - cancelled, held, replaced, owner dead, the machine
#              restarted, expired, switched off or past the hard end - is
#              bounded by expiry: the yielding spawn leaves a one-shot timer
#              that sleeps until ends_at and runs `retry-scan` with the clock
#              pinned there, and the yielding home's watcher runs the same scan
#              when a retry record is due (after a restart, or when the timer
#              died).
# The timer's scan waits at most FM_REVIEW_TURN_WAKE_LOCK_WAIT (5 s) for the
# home's wake-queue lock, so a yielded build is asked again within T + 5 s plus
# a few file reads (at most about 26 s), or within one watcher poll after
# that when its timer was lost or the lock stayed busy. The lane lock is never held
# across a wake append or a lock wait; it covers file reads and writes and, at
# a grant, one bounded backlog read of the review being granted.

# shellcheck disable=SC2034 # the FM_REVIEW_TURN_* results are read by bin/fm-spawn.sh, and the wake bindings by fm_wake_append_locked.
FM_REVIEW_TURNS_HARD_END=1799020740
FM_REVIEW_TURN_LIB_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || FM_REVIEW_TURN_LIB_DIR=
FM_REVIEW_TURN_MAX_WAIT_AGE=86400
FM_REVIEW_TURN_MAX_GRANTS=2
FM_REVIEW_TURN_LOCK_WAIT=10
FM_REVIEW_TURN_WAKE_LOCK_WAIT=5

fm_review_turns_now() {
  if [ -n "${FM_REVIEW_TURNS_NOW_FILE:-}" ] && [ -f "$FM_REVIEW_TURNS_NOW_FILE" ]; then
    head -1 "$FM_REVIEW_TURNS_NOW_FILE"
  elif [ -n "${FM_REVIEW_TURNS_NOW:-}" ]; then
    printf '%s\n' "$FM_REVIEW_TURNS_NOW"
  else
    date +%s
  fi
}

# fm_review_turns_on <root-home>: 0 when the switch is on and the hard end has
# not passed; sets FM_REVIEW_TURN_SECONDS.
fm_review_turns_on() {
  local file="$1/config/review-turns" line seen=0 now secs=20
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
        [ "${#secs}" -le 3 ] || return 1
        secs=$((10#$secs))
        [ "$secs" -ge 10 ] && [ "$secs" -le 20 ] || return 1
        ;;
      *) return 1 ;;
    esac
  done < "$file"
  [ "$seen" = 1 ] || return 1
  FM_REVIEW_TURN_SECONDS=$secs
}

# fm_review_turn_pressure <lane-gate stderr>: 0 when the refusal's every
# reason is a measured reading of a full machine.
fm_review_turn_pressure() {
  local text reason seen=0
  text=$(printf '%s\n' "$1" | sed -n 's/^deferred: .* does not admit another lane: //p' | head -1)
  [ -n "$text" ] || return 1
  while IFS= read -r reason; do
    reason=${reason#"${reason%%[![:space:]]*}"}
    [ -n "$reason" ] || continue
    case "$reason" in
      *unreadable*|*unmeasurable*|*'no processor-idle reading'*|'auto: '*|'captain reserve'*|*battery*|'damped: '*) return 1 ;;
      'full: '*|'ceiling: '*|'cpu: '*|'load: '*|'memory: '*|'memory-pressure: '*|'swap: '*|'io: '*|'disk: '*|'cpu-idle: '[0-9]*|'pressure '*|'thermal: '*|'host-memory: '*|'gpu: '*) seen=1 ;;
      *) return 1 ;;
    esac
  done < <(printf '%s\n' "$text" | sed 's/; /\n/g')
  [ "$seen" = 1 ]
}

fm_review_turn_test_pause() {  # tests only: hold a grant before its commit while the named file exists (10 s at most)
  local n=0
  [ -n "${FM_REVIEW_TURN_TEST_PAUSE:-}" ] || return 0
  : > "$FM_REVIEW_TURN_TEST_PAUSE.reached"
  while [ -e "$FM_REVIEW_TURN_TEST_PAUSE" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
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

fm_review_turn_brief_sum() {  # <home> <task>
  [ -f "$1/data/$2/brief.md" ] || return 1
  cksum < "$1/data/$2/brief.md" 2>/dev/null | awk '{print $1 "-" $2}'
}

# fm_review_turn_reviewed <home> <review_of>: the reviewed work's identity -
# its task, its pr=, and its worktree's head - or 1 when it cannot be read.
fm_review_turn_reviewed() {
  local home=$1 reviewed meta pr wt head=''
  reviewed=$(fm_facts_review_task "$home/data" "$home/state" "$2") || return 1
  meta="$home/state/$reviewed.meta"
  [ -n "$reviewed" ] && [ -f "$meta" ] || return 1
  pr=$(fm_review_turn_kv "$meta" pr)
  wt=$(fm_review_turn_kv "$meta" worktree)
  [ -z "$wt" ] || [ ! -d "$wt" ] || head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || head=
  printf '%s|%s|%s\n' "$reviewed" "$pr" "$head"
}

# fm_review_turn_note_wait <root> <home> <task> <review_of> <now>: record a
# machine-pressure refusal of a fresh review (under the lane lock).
fm_review_turn_note_wait() {
  local root=$1 home=$2 task=$3 review_of=$4 now=$5 path deferred brief reviewed
  path=$(fm_review_turn_wait_path "$root" "$home" "$task")
  brief=$(fm_review_turn_brief_sum "$home" "$task") || return 1
  reviewed=$(fm_review_turn_reviewed "$home" "$review_of") || return 1
  deferred=$now
  if [ "$(fm_review_turn_kv "$path" home)" = "$home" ] &&
    [ "$(fm_review_turn_kv "$path" review_of)" = "$review_of" ] &&
    [ "$(fm_review_turn_kv "$path" brief)" = "$brief" ] &&
    [ "$(fm_review_turn_kv "$path" reviewed)" = "$reviewed" ]; then
    deferred=$(fm_review_turn_kv "$path" deferred_at)
    case "$deferred" in ''|*[!0-9]*) deferred=$now ;; esac
  fi
  [ "$deferred" != "$now" ] || rm -f "$path.spent" 2>/dev/null || true
  printf 'home=%s\ntask=%s\nreview_of=%s\nbrief=%s\nreviewed=%s\ndeferred_at=%s\n' \
    "$home" "$task" "$review_of" "$brief" "$reviewed" "$deferred" | fm_review_turn_write "$path"
}

fm_review_turn_wait_id() {  # <wait-file>: deferred_at and brief, which a replaced wait changes
  printf '%s-%s\n' "$(fm_review_turn_kv "$1" deferred_at)" "$(fm_review_turn_kv "$1" brief)"
}

# fm_review_turn_files_ok <wait-file> <now>: the cheap file facts above.
fm_review_turn_files_ok() {
  local file=$1 now=$2 home task review_of deferred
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
  [ "$(fm_review_turn_brief_sum "$home" "$task")" = "$(fm_review_turn_kv "$file" brief)" ] || return 1
  [ "$(fm_review_turn_reviewed "$home" "$review_of")" = "$(fm_review_turn_kv "$file" reviewed)" ] || return 1
}

# fm_review_turn_spent <wait-file>: 0 when the wait may get no further turn.
fm_review_turn_spent() {
  local spent="$1.spent" grants
  [ -f "$spent" ] || return 1
  [ "$(fm_review_turn_kv "$spent" wait)" = "$(fm_review_turn_wait_id "$1")" ] || return 1
  [ "$(fm_review_turn_kv "$spent" prompted)" != 1 ] || return 0
  grants=$(fm_review_turn_kv "$spent" grants)
  case "$grants" in ''|*[!0-9]*) return 0 ;; esac
  [ "$grants" -ge "$FM_REVIEW_TURN_MAX_GRANTS" ]
}

# fm_review_turn_live_ok <wait-file>: the live facts above (one bounded backlog
# read and a watcher check).
fm_review_turn_live_ok() {
  local file=$1 home task watch_path
  home=$(fm_review_turn_kv "$file" home) || return 1
  task=$(fm_review_turn_kv "$file" task) || return 1
  FM_BACKLOG_ROW_TIMEOUT_SECS=5 fm_backlog_row_probe "$home/data" "$task" >/dev/null 2>&1 || return 1
  [ "$FM_BACKLOG_ROW_RESULT" = found ] && [ "$FM_BACKLOG_ROW_STATE" = "queued no no" ] || return 1
  watch_path=$(cat "$home/state/.watch.lock/watcher-path" 2>/dev/null) || return 1
  [ -n "$watch_path" ] || return 1
  fm_watcher_healthy "$home/state" "$watch_path" "${FM_GUARD_GRACE:-300}" "$home" || return 1
}

fm_review_turn_wait_files() {  # <root>: every wait record
  local file
  for file in "$1/state/review-turns/waits"/*; do
    [ -f "$file" ] || continue
    case "$file" in *.tmp.*|*.spent) continue ;; esac
    printf '%s\n' "$file"
  done
}

# fm_review_turn_prepare <root> <now>: before the lane lock, rank the waits
# that pass every eligibility fact, best first, in FM_REVIEW_TURN_ELIGIBLE (one
# wait-file path per line).
fm_review_turn_prepare() {
  local root=$1 now=$2 file rows=''
  FM_REVIEW_TURN_ELIGIBLE=
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    fm_review_turn_files_ok "$file" "$now" || continue
    ! fm_review_turn_spent "$file" || continue
    fm_review_turn_live_ok "$file" || continue
    rows="$rows$(fm_review_turn_kv "$file" deferred_at)	$(fm_review_turn_kv "$file" home)	$(fm_review_turn_kv "$file" task)	$file
"
  done < <(fm_review_turn_wait_files "$root")
  [ -n "$rows" ] || return 0
  FM_REVIEW_TURN_ELIGIBLE=$(printf '%s' "$rows" | LC_ALL=C sort -t "$(printf '\t')" -k1,1n -k2,2 -k3,3 | cut -f4)
}

# fm_review_turn_live <root> <now>: 0 when the turn file names a live turn;
# sets FM_REVIEW_TURN_ID, FM_REVIEW_TURN_HOME, FM_REVIEW_TURN_TASK,
# FM_REVIEW_TURN_ENDS. File facts only, read now.
fm_review_turn_live() {
  local root=$1 now=$2 turn="$1/state/review-turns/turn" wait
  FM_REVIEW_TURN_ID='' FM_REVIEW_TURN_HOME='' FM_REVIEW_TURN_TASK='' FM_REVIEW_TURN_ENDS=''
  [ -f "$turn" ] || return 1
  fm_review_turns_on "$root" || return 1
  FM_REVIEW_TURN_ID=$(fm_review_turn_kv "$turn" turn_id)
  FM_REVIEW_TURN_HOME=$(fm_review_turn_kv "$turn" home)
  FM_REVIEW_TURN_TASK=$(fm_review_turn_kv "$turn" task)
  FM_REVIEW_TURN_ENDS=$(fm_review_turn_kv "$turn" ends_at)
  [ -n "$FM_REVIEW_TURN_ID" ] && [ -n "$FM_REVIEW_TURN_HOME" ] && [ -n "$FM_REVIEW_TURN_TASK" ] || return 1
  case "$FM_REVIEW_TURN_ENDS" in ''|*[!0-9]*) return 1 ;; esac
  [ "$now" -lt "$FM_REVIEW_TURN_ENDS" ] || return 1
  wait=$(fm_review_turn_wait_path "$root" "$FM_REVIEW_TURN_HOME" "$FM_REVIEW_TURN_TASK")
  [ -f "$wait" ] && [ "$(fm_review_turn_wait_id "$wait")" = "$(fm_review_turn_kv "$turn" wait)" ] || return 1
  fm_review_turn_files_ok "$wait" "$now" || return 1
  # The clock again after the file checks, which take time: the answer holds
  # at the moment it is given. A pinned clock (the yield timer) reads the same.
  fm_review_turn_still_before "$root" "$now" "$FM_REVIEW_TURN_ENDS"
}

# fm_review_turn_still_before <root> <now> <ends>: 0 when the switch is still on
# and the clock, read now (never earlier than <now>), is before both <ends>
# and the hard end. That one reading is compared with both.
fm_review_turn_still_before() {
  local fresh
  fm_review_turns_on "$1" || return 1
  fresh=$(fm_review_turns_now)
  case "$fresh" in ''|*[!0-9]*) return 1 ;; esac
  [ "$fresh" -ge "$2" ] || fresh=$2
  [ "$fresh" -lt "$3" ] && [ "$fresh" -lt "$FM_REVIEW_TURNS_HARD_END" ]
}

# fm_review_turn_note_yield <home> <task> <now>: this build's yield and retry
# records for the turn in FM_REVIEW_TURN_*, written before it yields.
fm_review_turn_note_yield() {
  local home=$1 task=$2 now=$3
  [ -f "$home/state/review-turn-yields/$task" ] ||
    printf 'turn_id=%s\nat=%s\nreview=%s\n' "$FM_REVIEW_TURN_ID" "$now" "$FM_REVIEW_TURN_TASK" |
    fm_review_turn_write "$home/state/review-turn-yields/$task" || return 1
  [ "$(fm_review_turn_kv "$home/state/review-turn-retry/$task" turn_id)" = "$FM_REVIEW_TURN_ID" ] ||
    printf 'turn_id=%s\ndue=%s\nreview=%s\n' "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_ENDS" "$FM_REVIEW_TURN_TASK" |
    fm_review_turn_write "$home/state/review-turn-retry/$task"
}

# fm_review_turn_commit_grant <root> <wait-file> <home> <task> <now>: after
# the build's yield and retry records, write the owner's prompt, the wait's
# spent count, and last the turn itself. 1 when any write fails.
fm_review_turn_commit_grant() {
  local root=$1 granted=$2 home=$3 task=$4 now=$5 spent="$2.spent" grants=0 wait_id old_spent='' had_spent=0
  wait_id=$(fm_review_turn_wait_id "$granted")
  [ ! -f "$spent" ] || { old_spent=$(cat "$spent" 2>/dev/null) && had_spent=1; }
  printf 'turn_id=%s\nhome=%s\ntask=%s\ndeferred_at=%s\nends_at=%s\n' "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_HOME" \
    "$FM_REVIEW_TURN_TASK" "$FM_REVIEW_TURN_DEFERRED_AT" "$FM_REVIEW_TURN_ENDS" |
    fm_review_turn_write "$root/state/review-turns/prompts/$FM_REVIEW_TURN_ID" || return 1
  if [ "$(fm_review_turn_kv "$spent" wait)" = "$wait_id" ]; then
    grants=$(fm_review_turn_kv "$spent" grants)
    case "$grants" in ''|*[!0-9]*) grants=0 ;; esac
  fi
  printf 'wait=%s\nturn_id=%s\ngrants=%s\nprompted=0\n' "$wait_id" "$FM_REVIEW_TURN_ID" "$((grants + 1))" |
    fm_review_turn_write "$spent" || return 1
  fm_review_turn_test_pause
  # The clock once more, right before the commit: no turn is committed at or
  # after the hard end or across a switch-off, and its spent count goes back.
  if ! fm_review_turn_still_before "$root" "$now" "$FM_REVIEW_TURN_ENDS"; then
    if [ "$had_spent" = 1 ]; then printf '%s\n' "$old_spent" | fm_review_turn_write "$spent" || true
    else rm -f "$spent" 2>/dev/null || true; fi
    return 1
  fi
  printf 'turn_id=%s\nhome=%s\ntask=%s\nwait=%s\ngranted_at=%s\nends_at=%s\nyielded_home=%s\nyielded_task=%s\n' \
    "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_HOME" "$FM_REVIEW_TURN_TASK" "$wait_id" \
    "$now" "$FM_REVIEW_TURN_ENDS" "$home" "$task" | fm_review_turn_write "$root/state/review-turns/turn"
}

# fm_review_turn_decide <root> <home> <task> <now>: under the lane lock, after
# the lane gate admitted this fresh spawn. Sets FM_REVIEW_TURN_DECISION to
# launch, take, or yield (and the FM_REVIEW_TURN_* fields of the turn involved).
fm_review_turn_decide() {
  local root=$1 home=$2 task=$3 now=$4 file mine yielded="" wait granted="" tries=0
  local turn="$1/state/review-turns/turn" prompt
  FM_REVIEW_TURN_DECISION=launch FM_REVIEW_TURN_GRANTED=0
  mine=$(fm_review_turn_wait_path "$root" "$home" "$task")
  # A wait whose file facts no longer hold (started, replaced, reviewed work
  # gone or moved, too old) confers nothing; drop it.
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    fm_review_turn_files_ok "$file" "$now" || rm -f "$file" "$file.spent" 2>/dev/null || true
  done < <(fm_review_turn_wait_files "$root")
  [ -f "$home/state/review-turn-yields/$task" ] && yielded=$(fm_review_turn_kv "$home/state/review-turn-yields/$task" turn_id)
  # The switch and clock at the decision itself, not as the spawn took the
  # lock: the lane gate and the sweep above take time.
  fm_review_turns_on "$root" || return 0
  now=$(fm_review_turns_now)
  if fm_review_turn_live "$root" "$now"; then
    if [ "$FM_REVIEW_TURN_HOME" = "$home" ] && [ "$FM_REVIEW_TURN_TASK" = "$task" ]; then
      FM_REVIEW_TURN_DECISION=take
    elif { [ -z "$yielded" ] || [ "$yielded" = "$FM_REVIEW_TURN_ID" ]; } &&
      fm_review_turn_note_yield "$home" "$task" "$now"; then
      FM_REVIEW_TURN_DECISION=yield
    fi
    return 0
  fi
  # No live turn: an ended one confers nothing, and a prompt it never sent
  # gives its grant back.
  rm -f "$turn" 2>/dev/null || true
  for prompt in "$root/state/review-turns/prompts"/*; do
    [ -f "$prompt" ] || continue
    case "$prompt" in *.tmp.*|*.drop.*) continue ;; esac
    fm_review_turn_drop_prompt "$root" "$prompt"
  done
  rm -rf "$root/state/review-turns/prompts" 2>/dev/null || true
  FM_REVIEW_TURN_ID='' FM_REVIEW_TURN_HOME='' FM_REVIEW_TURN_TASK='' FM_REVIEW_TURN_ENDS=''
  [ -z "$yielded" ] || return 0
  [ -n "${FM_REVIEW_TURN_ELIGIBLE:-}" ] || return 0
  while IFS= read -r wait; do
    [ -n "$wait" ] || continue
    # This task's own wait comes first: it is the oldest, so it simply launches.
    [ "$wait" != "$mine" ] || return 0
    [ -f "$wait" ] || continue
    fm_review_turn_files_ok "$wait" "$now" || continue
    ! fm_review_turn_spent "$wait" || continue
    # Fresh backlog and watcher facts for the one review about to be granted.
    tries=$((tries + 1))
    [ "$tries" -le 3 ] || return 0
    fm_review_turn_live_ok "$wait" || continue
    granted=$wait
    break
  done <<< "$FM_REVIEW_TURN_ELIGIBLE"
  [ -n "$granted" ] || return 0
  # Once more after the backlog and watcher reads: a grant never crosses a
  # switch-off or the hard end, and its turn starts now.
  fm_review_turns_on "$root" || return 0
  now=$(fm_review_turns_now)
  FM_REVIEW_TURN_HOME=$(fm_review_turn_kv "$granted" home)
  FM_REVIEW_TURN_TASK=$(fm_review_turn_kv "$granted" task)
  FM_REVIEW_TURN_ID="$now-$(fm_review_turn_home_key "$FM_REVIEW_TURN_HOME")-$FM_REVIEW_TURN_TASK"
  FM_REVIEW_TURN_ENDS=$((now + FM_REVIEW_TURN_SECONDS))
  FM_REVIEW_TURN_DEFERRED_AT=$(fm_review_turn_kv "$granted" deferred_at)
  # Every durable obligation first, the turn last: a spawn killed in between
  # leaves the build's retry and grants nothing that blocks anyone.
  fm_review_turn_note_yield "$home" "$task" "$now" || {
    rm -f "$home/state/review-turn-yields/$task" "$home/state/review-turn-retry/$task" 2>/dev/null || true
    return 0
  }
  [ "${FM_REVIEW_TURN_TEST_KILL:-}" != before-turn ] || kill -KILL $$
  if ! fm_review_turn_commit_grant "$root" "$granted" "$home" "$task" "$now"; then
    rm -f "$root/state/review-turns/prompts/$FM_REVIEW_TURN_ID" "$home/state/review-turn-yields/$task" \
      "$home/state/review-turn-retry/$task" 2>/dev/null || true
    FM_REVIEW_TURN_ID='' FM_REVIEW_TURN_HOME='' FM_REVIEW_TURN_TASK='' FM_REVIEW_TURN_ENDS=''
    return 0
  fi
  [ "${FM_REVIEW_TURN_TEST_KILL:-}" != after-turn ] || kill -KILL $$
  FM_REVIEW_TURN_GRANTED=1
  FM_REVIEW_TURN_DECISION=yield
}

# fm_review_turn_started <root> <home> <task>: under the lane lock, this
# task's record is published: its wait, spent, yield, and retry records go,
# and a turn naming it is used up. A turn it held is captured for
# fm_review_turn_notify_yielded, which runs once every lock is released.
fm_review_turn_started() {
  local root=$1 home=$2 task=$3 wait
  wait=$(fm_review_turn_wait_path "$root" "$home" "$task")
  rm -f "$wait" "$wait.spent" "$home/state/review-turn-yields/$task" "$home/state/review-turn-retry/$task" 2>/dev/null || true
  fm_review_turn_release "$root" "$home" "$task" || true
}

# fm_review_turn_release <root> <home> <task>: under the lane lock, when the
# turn names this task, remove it and keep who yielded to it in
# FM_REVIEW_TURN_RELEASED_* (the wait's spent record stays, so the review gets
# no further turn). 1 when it held none.
fm_review_turn_release() {
  local root=$1 home=$2 task=$3 turn="$1/state/review-turns/turn"
  FM_REVIEW_TURN_RELEASED_ID='' FM_REVIEW_TURN_RELEASED_HOME='' FM_REVIEW_TURN_RELEASED_TASK=''
  [ -f "$turn" ] || return 1
  [ "$(fm_review_turn_kv "$turn" home)" = "$home" ] && [ "$(fm_review_turn_kv "$turn" task)" = "$task" ] || return 1
  FM_REVIEW_TURN_RELEASED_ID=$(fm_review_turn_kv "$turn" turn_id)
  FM_REVIEW_TURN_RELEASED_HOME=$(fm_review_turn_kv "$turn" yielded_home)
  FM_REVIEW_TURN_RELEASED_TASK=$(fm_review_turn_kv "$turn" yielded_task)
  rm -f "$turn" "$root/state/review-turns/prompts/$FM_REVIEW_TURN_RELEASED_ID" 2>/dev/null || true
}

# fm_review_turn_notify_yielded <review task> <why>: after every lock is
# released, send the build that yielded to the released turn its retry.
fm_review_turn_notify_yielded() {
  [ -n "${FM_REVIEW_TURN_RELEASED_HOME:-}" ] && [ -n "${FM_REVIEW_TURN_RELEASED_TASK:-}" ] || return 0
  fm_review_turn_send_retry "$FM_REVIEW_TURN_RELEASED_HOME" "$FM_REVIEW_TURN_RELEASED_TASK" \
    "$FM_REVIEW_TURN_RELEASED_ID" "review $1 $2" >/dev/null || true
  FM_REVIEW_TURN_RELEASED_HOME='' FM_REVIEW_TURN_RELEASED_TASK=''
}

# fm_review_turn_wake_once <home> <key> <payload> <needle> <record>: under that
# home's wake-queue lock (waited for at most FM_REVIEW_TURN_WAKE_LOCK_WAIT s,
# holding no other lock), queue one check wake while <record> still exists,
# then remove <record>. 1 when the record is gone or nothing could be queued.
# At least once, never lost: the record is removed only after its wake is
# queued, so a sender that dies before queuing leaves it for the next sender.
# A row for the key that already carries <needle> is not queued twice; a
# sender that dies after queuing and before removing the record may have its
# wake queued again once the first was acknowledged, which is harmless (a
# second dispatch of a started task is refused by fm-spawn).
fm_review_turn_wake_once() {
  local FM_HOME=$1 STATE="$1/state" CONFIG="$1/config"
  local FM_WAKE_QUEUE="$1/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$1/state/.wake-queue.lock"
  local key=$2 payload=$3 needle=$4 record=$5 status=0
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" "$FM_REVIEW_TURN_WAKE_LOCK_WAIT" || return 1
  if [ ! -f "$record" ]; then
    status=1
  elif ! fm_wake_queued_carries_locked check "$key" "$needle" &&
    ! fm_wake_append_locked check "$key" "$payload" >/dev/null 2>&1; then
    status=1
  fi
  [ "$status" -ne 0 ] || [ "${FM_REVIEW_TURN_TEST_KILL:-}" != after-wake ] || kill -KILL $$
  [ "$status" -ne 0 ] || rm -f "$record" 2>/dev/null || true
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || true
  return "$status"
}

# fm_review_turn_send_retry <home> <task> <turn_id> <why>: queue the yielded
# build's one `check: review-turn-retry` wake; prints the wake line. 1 when
# the record is gone, names another turn, or nothing could be queued.
fm_review_turn_send_retry() {
  local home=$1 task=$2 id=$3 why=$4 file="$1/state/review-turn-retry/$2" line review
  [ -f "$file" ] || return 1
  [ -z "$id" ] || [ "$(fm_review_turn_kv "$file" turn_id)" = "$id" ] || return 1
  id=$(fm_review_turn_kv "$file" turn_id)
  review=$(fm_review_turn_kv "$file" review)
  line="check: review-turn-retry $task: the review turn it yielded to has ended ($why; turn $id); dispatch it again now"
  fm_review_turn_wake_once "$home" "review-turn-retry:$task" "$line" "turn $id)" "$file" || return 1
  printf '%s\n' "$line"
  # The scan writes its ledger lines after every retry is queued.
  if [ "${FM_REVIEW_TURN_LEDGER_LATER:-0}" = 1 ]; then
    FM_REVIEW_TURN_LEDGER_PENDING="${FM_REVIEW_TURN_LEDGER_PENDING:-}$task	$review
"
  else
    fm_review_turn_ledger_waiting "$home" "$task" "$review"
  fi
}

# fm_review_turn_ledger_waiting <home> <task> <review>: the build waits for
# capacity again, in that home's fleet ledger when it keeps one.
fm_review_turn_ledger_waiting() {
  [ -e "$1/config/fleet-ledger" ] && [ -n "${FM_REVIEW_TURN_LIB_DIR:-}" ] || return 0
  FM_HOME=$1 FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    "$FM_REVIEW_TURN_LIB_DIR/fm-fleet-ledger.sh" waiting "$2" fm:capacity capacity ${3:+--origin "$3"} >/dev/null 2>&1 || true
}

fm_review_turn_iso() {  # <epoch>
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s\n' "$1"
}

# fm_review_turn_drop_prompt <root> <prompt-file>: remove the prompt of a turn
# that ended before it was sent. Its grant is given back unless a delivery was
# tried and failed, so a granting spawn killed before prompting never uses up
# the review's turn. A rename claims the prompt, so the grant is given back
# at most once.
fm_review_turn_drop_prompt() {
  local root=$1 prompt=$2 claim id home task tried spent grants
  claim="$prompt.drop.$$"
  mv "$prompt" "$claim" 2>/dev/null || return 0
  id=$(fm_review_turn_kv "$claim" turn_id)
  home=$(fm_review_turn_kv "$claim" home)
  task=$(fm_review_turn_kv "$claim" task)
  tried=$(fm_review_turn_kv "$claim" tried)
  if [ -n "$id" ] && [ -n "$home" ] && [ -n "$task" ] && [ "$tried" != 1 ]; then
    spent="$(fm_review_turn_wait_path "$root" "$home" "$task").spent"
    grants=$(fm_review_turn_kv "$spent" grants)
    if [ "$(fm_review_turn_kv "$spent" turn_id)" = "$id" ] && [ "$(fm_review_turn_kv "$spent" prompted)" != 1 ]; then
      case "$grants" in ''|*[!0-9]*) ;; *)
        [ "$grants" -lt 1 ] ||
          sed "s/^grants=.*/grants=$((grants - 1))/; s/^turn_id=.*/turn_id=returned-$id/" "$spent" |
          fm_review_turn_write "$spent" || true ;;
      esac
    fi
  fi
  rm -f "$claim" 2>/dev/null || true
}

# fm_review_turn_send_prompt <root> <turn_id> <now>: queue the owning home's
# one prompt for that turn while the turn is live, and mark the wait prompted.
# A delivery that fails while the prompt is still owed marks it tried.
fm_review_turn_send_prompt() {
  local root=$1 id=$2 now=$3 prompt="$1/state/review-turns/prompts/$2" home task since='' ends wait live=0 seen
  local FM_REVIEW_TURN_ID FM_REVIEW_TURN_HOME FM_REVIEW_TURN_TASK FM_REVIEW_TURN_ENDS FM_REVIEW_TURN_SECONDS
  [ -f "$prompt" ] || return 1
  # The committed turn's id is read before liveness: a grant committed after
  # this read is never taken for a committed turn that has ended.
  seen=$(fm_review_turn_kv "$root/state/review-turns/turn" turn_id) || seen=
  # The liveness read is local: the caller's FM_REVIEW_TURN_* stay as they were.
  fm_review_turn_live "$root" "$now" && [ "$FM_REVIEW_TURN_ID" = "$id" ] && live=1
  if [ "$live" = 0 ]; then
    # A grant writes its prompt before its turn, under the lane lock, which
    # this reader does not hold: a prompt whose turn is not committed yet is
    # left for its granting spawn. It goes only once its own end has passed,
    # its committed turn (seen before the liveness read) has ended, or the
    # switch is off (a grant still being written then commits nothing).
    ends=$(fm_review_turn_kv "$prompt" ends_at)
    case "$ends" in ''|*[!0-9]*) ends=0 ;; esac
    if ! fm_review_turns_on "$root" || [ "$now" -ge "$ends" ] || [ "$seen" = "$id" ]; then
      fm_review_turn_drop_prompt "$root" "$prompt"
    fi
    return 1
  fi
  home=$(fm_review_turn_kv "$prompt" home)
  task=$(fm_review_turn_kv "$prompt" task)
  ends=$(fm_review_turn_kv "$prompt" ends_at)
  [ -z "$(fm_review_turn_kv "$prompt" deferred_at)" ] || since=" since $(fm_review_turn_iso "$(fm_review_turn_kv "$prompt" deferred_at)")"
  fm_review_turn_wake_once "$home" "review-turn:$task" \
    "check: review-turn $task: this review was turned away for machine pressure$since and now holds the next opening until $(fm_review_turn_iso "$ends") (turn $id); dispatch it again now exactly as it was dispatched" \
    "turn $id)" "$prompt" || {
    [ ! -f "$prompt" ] || [ "$(fm_review_turn_kv "$prompt" tried)" = 1 ] ||
      { cat "$prompt"; printf 'tried=1\n'; } 2>/dev/null | fm_review_turn_write "$prompt" || true
    return 1
  }
  wait=$(fm_review_turn_wait_path "$root" "$home" "$task")
  [ "$(fm_review_turn_kv "$wait.spent" turn_id)" != "$id" ] ||
    sed 's/^prompted=.*/prompted=1/' "$wait.spent" | fm_review_turn_write "$wait.spent" || true
}

# fm_review_turn_after_yield <root> <home> <task>: after every lock is
# released, prompt the owning home of a turn this build granted and leave the
# one-shot timer that asks for this build again at the turn's end.
fm_review_turn_after_yield() {
  local root=$1 home=$2 task=$3 delay
  [ "${FM_REVIEW_TURN_GRANTED:-0}" != 1 ] || fm_review_turn_send_prompt "$root" "$FM_REVIEW_TURN_ID" "$(fm_review_turns_now)" || true
  [ "${FM_REVIEW_TURN_TIMER:-1}" = 1 ] && [ -n "$FM_REVIEW_TURN_LIB_DIR" ] || return 0
  # Sleep exactly to the turn's end; the scan reads the clock pinned there.
  delay=$((FM_REVIEW_TURN_ENDS - $(fm_review_turns_now)))
  [ "$delay" -ge 0 ] || delay=0
  [ "$delay" -le 20 ] || delay=20
  # shellcheck disable=SC2016 # the timer's script expands its own arguments.
  FM_REVIEW_TURNS_NOW_FILE='' FM_REVIEW_TURNS_NOW=$FM_REVIEW_TURN_ENDS nohup bash -c 'sleep "$1"; exec "$2" retry-scan "$3"' _ \
    "$delay" "$FM_REVIEW_TURN_LIB_DIR/fm-review-turn-lib.sh" "$home" </dev/null >/dev/null 2>&1 &
}

# fm_review_turn_end_why <root> <turn_id> <now>: 0 with the reason on stdout
# when that turn has ended for every reader; 1 while it is live.
fm_review_turn_end_why() {
  local root=$1 id=$2 now=$3 turn="$1/state/review-turns/turn"
  fm_review_turns_on "$root" || { printf 'review turns are off\n'; return 0; }
  if [ ! -f "$turn" ] || [ "$(fm_review_turn_kv "$turn" turn_id)" != "$id" ]; then
    printf 'the turn was taken or cleared\n'
    return 0
  fi
  # Live only when the turn liveness read is the same one: a turn that
  # replaced it in between means this one ended.
  { ! fm_review_turn_live "$root" "$now" || [ "$FM_REVIEW_TURN_ID" != "$id" ]; } && {
    case "$(fm_review_turn_kv "$turn" ends_at)" in
      ''|*[!0-9]*) printf 'the turn record is unreadable\n' ;;
      *) if [ "$now" -ge "$(fm_review_turn_kv "$turn" ends_at)" ]; then printf 'the turn expired\n'
         else printf 'review %s was cancelled, replaced, or started\n' "$(fm_review_turn_kv "$turn" task)"; fi ;;
    esac
    return 0
  }
  return 1
}

# fm_review_turn_retry_scan <home> <now>: a home's check, run by the yield
# timer and by the watcher when a retry is due or a prompt is pending. Sends a
# prompt a killed yielder left unsent while its turn is live (and gives back
# the grant of one whose turn ended), then each of this home's retries whose turn
# has ended. Prints each retry line sent. A home whose root cannot be resolved
# reads every turn as ended, which restores ordinary ordering.
fm_review_turn_retry_scan() {
  local home=$1 now=$2 root file task id why review
  local FM_REVIEW_TURN_LEDGER_LATER=1 FM_REVIEW_TURN_LEDGER_PENDING=''
  root=$(fm_firstmate_root_home "$home" 2>/dev/null) || root=
  if [ -n "$root" ]; then
    for file in "$root/state/review-turns/prompts"/*; do
      [ -f "$file" ] || continue
      case "$file" in *.tmp.*|*.drop.*) continue ;; esac
      fm_review_turn_send_prompt "$root" "${file##*/}" "$now" || true
    done
  fi
  [ -d "$home/state/review-turn-retry" ] || return 0
  for file in "$home/state/review-turn-retry"/*; do
    [ -f "$file" ] || continue
    case "$file" in *.tmp.*) continue ;; esac
    task=${file##*/}
    id=$(fm_review_turn_kv "$file" turn_id) || continue
    if [ -n "$root" ]; then
      why=$(fm_review_turn_end_why "$root" "$id" "$now") || continue
    else
      why='its root home cannot be resolved'
    fi
    fm_review_turn_send_retry "$home" "$task" "$id" "$why" || true
  done
  # Every due retry is queued first; a slow ledger write holds none of them up.
  while IFS=$'\t' read -r task review; do
    [ -z "$task" ] || fm_review_turn_ledger_waiting "$home" "$task" "$review"
  done <<< "$FM_REVIEW_TURN_LEDGER_PENDING"
}

# CLI for the watcher and the yield timer: `fm-review-turn-lib.sh retry-scan
# <home>` prints the retry lines it queued in that home. Sourcing the file
# defines functions only.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  [ -n "$FM_REVIEW_TURN_LIB_DIR" ] || exit 1
  # shellcheck source=bin/fm-wake-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-dispatch-facts-lib.sh
  . "$FM_REVIEW_TURN_LIB_DIR/fm-dispatch-facts-lib.sh"
  case "${1:-}" in
    retry-scan)
      [ -n "${2:-}" ] && [ -d "$2" ] || { echo "usage: fm-review-turn-lib.sh retry-scan <home>" >&2; exit 2; }
      fm_review_turn_retry_scan "$(CDPATH='' cd -- "$2" && pwd -P)" "$(fm_review_turns_now)"
      ;;
    *) echo "usage: fm-review-turn-lib.sh retry-scan <home>" >&2; exit 2 ;;
  esac
fi
