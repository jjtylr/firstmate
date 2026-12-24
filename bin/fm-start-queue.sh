#!/usr/bin/env bash
# fm-start-queue.sh - start a build that was refused for room, once, when this
# Mac has room, taking the builds of every home on this Mac in one order.
#
# Usage: fm-start-queue.sh list              what waits, oldest first
#        fm-start-queue.sh cancel <task>     take a waiting build out
#        fm-start-queue.sh tick              the watcher's pass
#        fm-start-queue.sh add <task> <since or ''> <directory> <spawn args...>
#        fm-start-queue.sh take <task>       both run by bin/fm-spawn.sh
#        fm-start-queue.sh ahead <task> <spec or ''> <since>   run by bin/fm-spawn.sh
#        fm-start-queue.sh start <task>      run by a pass, maybe another home's
#        fm-start-queue.sh can-start <task>  asked by `ahead`, maybe in another home
#
# WHAT WAITS. When the lane capacity gate refuses a fresh ship or scout,
# bin/fm-spawn.sh saves that command here and says so. No other refusal is
# saved. A line reading `off` in config/start-queue turns the queue off.
#
# RECORD. state/start-queue/<since>@<task>.waiting holds the directory and the
# arguments, each ended by a NUL; <since> is when it was first refused, so the
# names sort oldest first and a rename keeps the place. A pass claims an entry
# by renaming it to <since>@<task>.starting.<its own pid>. Beside it,
# state/start-queue/.line.<task> holds `key=value` lines: spec (FM_START_QUEUE_SPEC
# at `add`, maybe empty), home, config, data, script (this file) and review
# (FM_START_QUEUE_REVIEW at `add`: 1 for a review, a scout whose brief names
# what it reviews; empty for a build; an entry saved before this key is judged
# from its saved --scout and its brief, is_review), so a pass in another home can
# rank it and start it with this home's own code. A
# version without it never sees it (its names have no `@`), and its entries,
# having none, take no part in the shared line.
#
# THE SHARED LINE is the waiting entries of every home on this Mac: this home,
# the local root home and the local second mates below it
# (fm_local_firstmate_state_dirs), each other home's entries counted only with
# their .line file. They are ranked by one order (bin/fm-moves.sh rank):
# reviews, oldest first; then Josh's Sooners, earliest first, across homes; then the Lead Advisor's list
# (bin/fm-advisor-order.sh read) decides between projects while each project's
# standing order decides inside it; then the rest, longest wait first.
#
# A PASS holds the line lock (state/.start-line.lock in the local root home;
# when another pass holds it, it does nothing), starts at most one build, and
# tries at most once per published reading of room (state/lane-capacity.json,
# against state/.start-line.tried in the root home); a reading that admits no
# build still lets the reviews try, since a review's gate leaves the processor
# checks out (bin/fm-capacity.sh "A review's start"). Just before it starts it
# reads the moves, the switch and the list again; the build's own home reads
# its holds (`start`). A held build, or one whose hold cannot be read, is
# passed over and goes on waiting; a hold that cannot be read is reported once.
# The start runs the saved command through bin/fm-spawn.sh, so every check of
# an ordinary spawn applies again:
#   started           the entry goes, and the mate is told
#   refused for room  it waits again in the same place, nobody is told, and the
#                     opening passes to the next build in line (its own home
#                     may be full while another home has room)
#   anything else     the mate is told once, with the reason, and the entry goes
# An entry whose pass died is reported once and never tried again, because its
# worker may be running. FM_ADVISOR_PICK passes what the list gave to the
# start, which reports it once the build has really started (bin/fm-moves.sh
# started).
#
# A FRESH START checks the line too (`ahead`): it exits 0 and names the build
# when one that can start now ranks ahead of the new one, and bin/fm-spawn.sh
# then queues the new one as refused for room. A build can start now when its
# own home asked (`can-start`) finds it waiting, not held, and its lane gate
# (bin/fm-capacity.sh --spawn-gate, as a review's start for a review)
# admitting; FM_START_QUEUE_REVIEW=1 marks the fresh start as a review. When
# none ranks ahead, `ahead`
# exits 1 and prints `pick=<json>`, what the list gave this start, which
# bin/fm-spawn.sh passes on as FM_ADVISOR_PICK.
#
# A DISPATCH BY HAND of a waiting task takes the entry out (`take`) and goes on
# in its place; while a pass is starting the task it is refused (exit 75).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
Q=$STATE/start-queue
umask 077
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() { sed -n '5,12s/^# \{0,1\}//p' "$0" >&2; exit 2; }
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
  fm_wake_append check "start-queue:${1##*/}" "check: start-queue $(task_of "$1"): $2" && rm -f "$1" "$Q/.line.$(task_of "$1")" "$Q/.hold-unread.$(task_of "$1")"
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
  printf 'spec=%s\nhome=%s\nconfig=%s\ndata=%s\nscript=%s\nreview=%s\n' "${FM_START_QUEUE_SPEC:-}" "$FM_HOME" "$CONFIG" "$DATA" \
    "$SCRIPT_DIR/fm-start-queue.sh" "${FM_START_QUEUE_REVIEW:-}" > "$Q/.line.$id" &&
    printf '%s\0' "$@" > "$Q/.$id.$$" && mv -f "$Q/.$id.$$" "$f"
}

cmd_take() {
  local f since
  if f=$(find_entry "$1" waiting) && mv "$f" "$Q/.taken.$$" 2>/dev/null; then
    rm -f "$Q/.taken.$$" "$Q/.line.$1" "$Q/.hold-unread.$1"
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
    rm -f "$Q/.line.$1" "$Q/.hold-unread.$1"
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

# line_value <file> <key>
line_value() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

# is_review <entry> <side file> <data dir> <task>: print 1 for a review. The
# side file's review= line decides; an entry saved before it had one is a
# review when its saved arguments say --scout and its brief has `Review of:`.
is_review() {
  if grep -q '^review=' "$2" 2>/dev/null; then line_value "$2" review; return; fi
  tr '\0' '\n' < "$1" 2>/dev/null | grep -qx -- --scout || return 0
  # shellcheck source=bin/fm-dispatch-facts-lib.sh
  . "$SCRIPT_DIR/fm-dispatch-facts-lib.sh"
  ! fm_facts_read < "$3/$4/brief.md" 2>/dev/null | grep -q "^review-of$(printf '\t')." || printf '1\n'
}

# The local root home's state, where the line's lock and marker live; this
# home's own when it cannot be resolved.
line_state() {
  local root
  root=$(fm_firstmate_root_home "$FM_HOME" 2>/dev/null) && [ -d "$root/state" ] && printf '%s' "$root/state" || printf '%s' "$STATE"
}

# candidates [<task to leave out>]: the line, one JSON object per line: key,
# spec, since, moves, review, and how to start it (script, home, state, config, data).
candidates() {
  local st f n id side spec script home config data review
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  fm_local_firstmate_state_dirs "$STATE" 2>/dev/null || FM_LOCAL_FIRSTMATE_STATES=("$STATE")
  for st in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for f in "$st"/start-queue/*@*.waiting; do
      [ -e "$f" ] || continue
      n=${f##*/} id=$(task_of "$f") side=$st/start-queue/.line.$id
      spec=$(line_value "$side" spec)
      if [ "$st" = "$STATE" ]; then
        [ "$id" != "${1:-}" ] || continue
        script=$SCRIPT_DIR/fm-start-queue.sh home=$FM_HOME config=$CONFIG data=$DATA
      else
        script=$(line_value "$side" script) home=$(line_value "$side" home)
        config=$(line_value "$side" config) data=$(line_value "$side" data)
        [ "${script##*/}" = fm-start-queue.sh ] && [ -x "$script" ] && [ -n "$home" ] || continue
      fi
      review=$(is_review "$f" "$side" "$data" "$id")
      jq -cn --arg k "$st|$id" --arg s "$spec" --arg n "${n%%@*}" --arg st "$st" --arg sc "$script" \
        --arg h "$home" --arg c "$config" --arg d "$data" --arg r "$review" \
        '{key: $k, spec: $s, since: ($n | tonumber? // 0), moves: ($st + "/moves.json"), review: ($r == "1"),
          script: $sc, home: $h, state: $st, config: $c, data: $d}'
    done
  done
}

# rank <candidates> <advisor>: the keys first to last.
rank() {
  printf '%s\n' "$1" | FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-moves.sh" rank "$2" 2>/dev/null
}

advisor() {  # <candidates>: the list in force, read only when a build names a spec
  if printf '%s\n' "$1" | jq -e 'select(.spec != "")' >/dev/null 2>&1; then
    "$SCRIPT_DIR/fm-advisor-order.sh" read
  else
    printf '{"use":"none","reason":"unread"}\n'
  fi
}

# run_in <candidate-json> <subcommand> [env...]: that home's own fm-start-queue.sh.
run_in() {
  local c=$1 sub=$2
  shift 2
  env "$@" FM_HOME="$(jq -r .home <<<"$c")" FM_STATE_OVERRIDE="$(jq -r .state <<<"$c")" \
    FM_CONFIG_OVERRIDE="$(jq -r .config <<<"$c")" FM_DATA_OVERRIDE="$(jq -r .data <<<"$c")" \
    "$(jq -r .script <<<"$c")" "$sub" "$(jq -r '.key | sub("^.*[|]"; "")' <<<"$c")" </dev/null >/dev/null 2>&1
}

# held <task>: exit 0 when its work item is held or its hold cannot be read
# (reported once), 1 when it may start. Read from the backlog, just now.
held() {
  local hk why
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship 2>/dev/null || return 1
  if fm_backlog_row_probe "$DATA" "$1" 2>/dev/null; then
    rm -f "$Q/.hold-unread.$1"
    hk=$FM_BACKLOG_ROW_HOLD_KIND
    [ -n "$hk" ] || [ "$(printf '%s' "$FM_BACKLOG_ROW_STATE" | cut -d' ' -f2)" = yes ]
    return
  fi
  [ "${FM_BACKLOG_ROW_RESULT:-}" != not_found ] || return 1
  why=${FM_BACKLOG_ROW_ERROR:-its work item could not be read}
  if [ ! -e "$Q/.hold-unread.$1" ]; then
    fm_wake_append check "start-queue:hold:$1" "check: start-queue $1: waits and is not started, because whether its work item is held cannot be read: $why" \
      && : > "$Q/.hold-unread.$1"
  fi
  return 0
}

cmd_tick() {
  local f rs room=$STATE/lane-capacity.json cands advisor ranked key c used builds=1
  for f in "$Q"/*@*.starting.*; do
    [ -e "$f" ] || continue
    ! pass_lives "$f" || return 0
    cut_off "$f"
  done
  queue_on || return 0
  rs=$(line_state)
  # Global, because the EXIT trap that releases it runs after this function.
  LINE_LOCK=$rs/.start-line.lock
  fm_lock_try_acquire "$LINE_LOCK" || return 0
  trap 'fm_lock_release "$LINE_LOCK" || true' EXIT
  cands=$(candidates)
  [ -n "$cands" ] || return 0
  # A reading that admits nothing still lets a review try: its own gate leaves
  # the processor checks out (bin/fm-capacity.sh "A review's start").
  if [ -e "$CONFIG/lane-capacity" ]; then
    [ "$room" -nt "$rs/.start-line.tried" ] || return 0
    jq -e '.verdict.admit == true' "$room" >/dev/null 2>&1 || builds=0
    [ "$builds" = 1 ] || jq -e 'select(.review)' <<<"$cands" >/dev/null 2>&1 || return 0
  fi
  touch "$rs/.start-line.tried"
  advisor=$(advisor "$cands")
  used=$(jq -c 'if .use == "list" then {used_revision: .revision, reason: null} else {used_revision: null, reason: .reason} end' <<<"$advisor")
  ranked=$(rank "$cands" "$advisor") || ranked=
  [ -n "$ranked" ] || ranked=$(jq -r .key <<<"$cands")
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    c=$(jq -c --arg k "$key" 'select(.key == $k)' <<<"$cands")
    [ -n "$c" ] || continue
    [ "$builds" = 1 ] || jq -e .review <<<"$c" >/dev/null || continue
    # 0: it was tried, whatever came of it. Anything else (3: held, off or no
    # longer waiting; 4: refused for room in its own home, and waiting again;
    # a home whose code has no `start`) passes the opening to the next.
    run_in "$c" start FM_ADVISOR_PICK="$used" && break
  done <<<"$ranked"
}

# start <task>: start this home's waiting <task> now. Exits 3, leaving it
# waiting, when it no longer waits, the queue is off, or it is held; 4 when
# its spawn was refused for room and it waits again in its place.
cmd_start() {
  local f id claim why err rc=0 words
  local -a saved=()
  queue_on && f=$(find_entry "$1" waiting) || return 3
  ! held "$1" || return 3
  id=$1
  claim=${f%.waiting}.starting.$$
  mv "$f" "$claim" 2>/dev/null || return 3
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
    rm -f "$why" "$err"
    return 4
  elif [ "$rc" -ge 124 ]; then
    cut_off "$claim"
  else
    settle "$claim" "was not started and no longer waits: ${words:-bin/fm-spawn.sh exited $rc}; dispatch it again once that is settled"
  fi
  rm -f "$why" "$err"
  [ -n "$id" ]
}

# ahead <task> <spec or ''> <since>: exit 0 naming the first build on the line
# that can start now and ranks ahead of a fresh start of <task>; else exit 1,
# printing `pick=<json>` ({used_revision, reason}) when the start names a spec.
cmd_ahead() {
  local cands self advisor key c
  queue_on || return 1
  cands=$(candidates "$1")
  self=$(jq -cn --arg s "$2" --arg n "$3" --arg st "$STATE" --arg r "${FM_START_QUEUE_REVIEW:-}" \
    '{key: "", spec: $s, since: ($n | tonumber? // 0), moves: ($st + "/moves.json"), review: ($r == "1")}')
  advisor=$(advisor "${cands:+$cands$'\n'}$self")
  if [ -n "$cands" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || break
      c=$(jq -c --arg k "$key" 'select(.key == $k)' <<<"$cands")
      [ -n "$c" ] || continue
      ! run_in "$c" can-start || { printf '%s\n' "${key##*|}"; return 0; }
    done < <(rank "$cands"$'\n'"$self" "$advisor")
  fi
  [ -z "$2" ] || jq -c '"pick=" + ({used_revision: (if .use == "list" then .revision else null end),
    reason: (if .use == "list" then null else .reason end)} | tojson)' -r <<<"$advisor"
  return 1
}

# can-start <task>: exit 0 when this home's <task> waits, is not held, and its
# lane gate admits a spawn now; 1 otherwise. It changes nothing but the once-only
# note of a hold that cannot be read.
cmd_can_start() {
  local f
  queue_on && f=$(find_entry "$1" waiting) && ! held "$1" || return 1
  FM_CAPACITY_REVIEW=$(is_review "$f" "$Q/.line.$1" "$DATA" "$1") "$SCRIPT_DIR/fm-capacity.sh" --spawn-gate </dev/null >/dev/null 2>&1
}

case "${1:-}:$#" in
  list:1) cmd_list ;;
  tick:1) cmd_tick ;;
  cancel:2 | take:2 | start:2) "cmd_$1" "$2" ;;
  can-start:2) cmd_can_start "$2" ;;
  ahead:4) cmd_ahead "$2" "$3" "$4" ;;
  add:*) shift; cmd_add "$@" ;;
  *) usage ;;
esac
