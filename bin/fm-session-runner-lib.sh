#!/usr/bin/env bash
# fm-session-runner-lib.sh - run a long build one fresh session per Done-when
# item. Sourced, never executed; bin/fm-session-runner.sh is the entry point
# the watcher calls, and docs/configuration.md "Session-by-session builds" owns
# how a build opts in and the stop caps.
#
# WHY. A long build that keeps one conversation drifts as its context fills.
# A session-by-session build keeps its memory in PROGRESS.md on its own branch
# instead, so each item can start from a fresh conversation that reads the spec
# and that file.
#
# OPT-IN. Only a local ship task whose instructions (data/<id>/launch-brief.md,
# or data/<id>/brief.md before launch) hold the exact line
# FM_SESSION_RUNNER_LINE is run this way; bin/fm-brief.sh --session-by-session
# writes that line with the PROGRESS.md checklist shape below. Every other task
# is skipped before anything else is read. Pi is skipped too, because its
# relaunch keeps the conversation (bin/fm-control-lib.sh
# fm_control_relaunch_resume_flag), and so is a task on another host.
#
# PROGRESS.MD. The committed file at the tip of the task's branch, never the
# working copy. Its items are checklist lines, `- [x] 3. name` passing and
# `- [ ] 3. name` not, read under a `Done when` heading when the file has one
# and from the whole file otherwise. An item's key is its leading number when
# it has one, else its whole text with commas read as semicolons.
#
# A PASS (fm_session_runner_task) acts on a session only when it has stopped:
# its busy record reads idle with a turn ended in this session at least
# settle-seconds ago, the live classifier agrees, no status decision, blocker,
# pause, or failure of the worker's is open, and its steering inbox is empty.
# Then:
#   - a `done` status line or a recorded PR closes the session and finishes the
#     run; review and merge go on exactly as for any build;
#   - no branch, no PROGRESS.md, or no items in it stops the run;
#   - every item passing without a PR stops the run (the builder was told to go
#     straight on to its PR), so firstmate looks;
#   - otherwise the session is closed and recorded, the caps are checked, and
#     bin/fm-control.sh relaunch starts a fresh session on the same branch with
#     the same instructions and a short note naming the items still failing.
# A relaunch made by someone else (a new spawn_gen) closes the open session
# and opens the next one without a relaunch of the runner's own.
#
# CAPS (config/session-runner, all optional; defaults in parentheses):
#   max-sessions=<n>        (8)   sessions run before the run stops
#   max-hours=<n>           (12)  wall time since the first session started
#   max-tokens=<n>          (20000000) input + output + cache-write tokens of
#                                 all sessions; cache reads are recorded but
#                                 not counted
#   max-idle-sessions=<n>   (2)   sessions in a row that pass no new item
#   settle-seconds=<n>      (120) idle time before a stopped session is acted on
#   enabled=0                     turns the runner off for the whole home
# A stop appends one `check: session-runner` wake naming the task, the reason,
# and the report command, and never relaunches again.
#
# RECORDS. state/<id>.session-runner holds the run's current state (key=value).
# data/<id>/sessions.jsonl gets one JSON object per closed session: number,
# started, ended, tokens {input, output, cache_read, cache_write} or null,
# passed and reopened item keys, the items passing and failing at its end, the
# branch tip, and how it ended. "Reopened" are items some PROGRESS.md commit in
# the session turned from passing back to failing. data/<id>/session-runner-report.md
# is rewritten from those records whenever the run stops or finishes.

FM_SESSION_RUNNER_LINE='This build runs session by session.'

# fm_session_runner_config <config-dir>: set the caps; fail when the home
# turned the runner off.
fm_session_runner_config() {
  local file=$1/session-runner line key value
  FM_SR_MAX_SESSIONS=8
  FM_SR_MAX_HOURS=12
  FM_SR_MAX_TOKENS=20000000
  FM_SR_MAX_IDLE=2
  FM_SR_SETTLE=120
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    [ "$key:$value" != enabled:0 ] || return 1
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      max-sessions) FM_SR_MAX_SESSIONS=$value ;;
      max-hours) FM_SR_MAX_HOURS=$value ;;
      max-tokens) FM_SR_MAX_TOKENS=$value ;;
      max-idle-sessions) FM_SR_MAX_IDLE=$value ;;
      settle-seconds) FM_SR_SETTLE=$value ;;
    esac
  done < "$file"
  return 0
}

# fm_session_runner_opted_in <data-dir> <id>
fm_session_runner_opted_in() {
  local brief
  for brief in "$1/$2/launch-brief.md" "$1/$2/brief.md"; do
    [ -f "$brief" ] || continue
    grep -qxF "$FM_SESSION_RUNNER_LINE" "$brief" 2>/dev/null
    return
  done
  return 1
}

# fm_session_runner_items: PROGRESS.md on stdin -> "<key>\t<1|0>" per item,
# nonzero when it lists none.
fm_session_runner_items() {
  awk '
    { lines[NR] = $0 }
    /^#+[[:space:]]+.*[Dd]one when/ { scoped = 1 }
    END {
      inside = !scoped
      for (i = 1; i <= NR; i++) {
        line = lines[i]
        if (line ~ /^#+[[:space:]]/) {
          if (scoped) inside = (line ~ /[Dd]one when/)
          continue
        }
        if (!inside) continue
        if (line !~ /^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+[^[:space:]]/) continue
        mark = line; sub(/^[[:space:]]*[-*][[:space:]]+\[/, "", mark); mark = substr(mark, 1, 1)
        text = line; sub(/^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+/, "", text)
        sub(/[[:space:]]+$/, "", text)
        key = text
        if (match(text, /^(Item[[:space:]]+)?[0-9]+/)) {
          key = substr(text, RSTART, RLENGTH); sub(/^Item[[:space:]]+/, "", key)
        }
        gsub(/\t/, " ", key); gsub(/,/, ";", key)
        if (key in seen) continue
        seen[key] = 1
        printf "%s\t%d\n", key, (mark == " " ? 0 : 1)
        n++
      }
      exit(n ? 0 : 1)
    }'
}

# fm_session_runner_items_at <worktree> <rev>: the items of PROGRESS.md at rev.
fm_session_runner_items_at() {
  git -C "$1" show "$2:PROGRESS.md" 2>/dev/null | fm_session_runner_items
}

# Sorted item keys with the given mark, one per line.
_fm_sr_keys() {  # <items> <1|0>
  printf '%s\n' "$1" | awk -F '\t' -v m="$2" 'NF == 2 && $2 == m { print $1 }' | LC_ALL=C sort
}

_fm_sr_minus() {  # <list-a> <list-b> -> keys in a and not in b
  LC_ALL=C comm -23 <(printf '%s\n' "$1" | grep . | LC_ALL=C sort -u) <(printf '%s\n' "$2" | grep . | LC_ALL=C sort -u)
}

_fm_sr_csv() { grep . | paste -sd, - ; }

# fm_session_runner_history <worktree> <base-rev|-> <tip-rev> prints
#   passed=<keys>  reopened=<keys>  passing=<keys>  failing=<keys>
# (comma-joined, one per line). passed is passing at tip and not at base;
# reopened is every item a PROGRESS.md commit after base turned from passing to
# not passing. Fails when the tip lists no items.
fm_session_runner_history() {
  local wt=$1 base=$2 tip=$3 items start_pass prev cur commit reopened='' range
  items=$(fm_session_runner_items_at "$wt" "$tip") || return 1
  start_pass=
  if [ "$base" != - ]; then
    start_pass=$(_fm_sr_keys "$(fm_session_runner_items_at "$wt" "$base")" 1)
    range="$base..$tip"
  else
    range=$tip
  fi
  prev=$start_pass
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    cur=$(fm_session_runner_items_at "$wt" "$commit") || continue
    cur=$(_fm_sr_keys "$cur" 1)
    reopened=$(printf '%s\n%s\n' "$reopened" "$(_fm_sr_minus "$prev" "$cur")")
    prev=$cur
  done < <(git -C "$wt" log --reverse --format=%H "$range" -- PROGRESS.md 2>/dev/null)
  printf 'passed=%s\n' "$(_fm_sr_minus "$(_fm_sr_keys "$items" 1)" "$start_pass" | _fm_sr_csv)"
  printf 'reopened=%s\n' "$(printf '%s\n' "$reopened" | grep . | LC_ALL=C sort -u | _fm_sr_csv)"
  printf 'passing=%s\n' "$(_fm_sr_keys "$items" 1 | _fm_sr_csv)"
  printf 'failing=%s\n' "$(_fm_sr_keys "$items" 0 | _fm_sr_csv)"
}

# --- run record -----------------------------------------------------------

_fm_sr_rec() { printf '%s/%s.session-runner' "$1" "$2"; }

fm_session_runner_get() {  # <state> <id> <key>
  sed -n "s/^$3=//p" "$(_fm_sr_rec "$1" "$2")" 2>/dev/null | head -n 1
}

# fm_session_runner_set <state> <id> <key=value>...: rewrite the record with
# the given keys replaced.
fm_session_runner_set() {
  local state=$1 id=$2 rec tmp kv
  shift 2
  rec=$(_fm_sr_rec "$state" "$id")
  tmp=$(mktemp "$rec.tmp.XXXXXX") || return 1
  {
    [ -f "$rec" ] && awk -F= -v keys="$(for kv in "$@"; do printf '%s ' "${kv%%=*}"; done)" '
      BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
      !($1 in drop)' "$rec"
    for kv in "$@"; do printf '%s\n' "$kv"; done
  } > "$tmp" && mv -f "$tmp" "$rec" && return 0
  rm -f "$tmp"
  return 1
}

_fm_sr_gen_epoch() {  # <spawn_gen> -> its launch epoch
  printf '%s\n' "$1" | sed -n 's/^s\([0-9][0-9]*\)\..*/\1/p'
}

_fm_sr_json_keys() {  # <csv> -> JSON array of strings
  printf '%s\n' "$1" | tr , '\n' | grep . | jq -R . | jq -sc .
}

# fm_session_runner_close <state> <data> <meta> <id> <ended> <how>: record the
# open session and update the run totals; prints the session's history lines.
fm_session_runner_close() {
  local state=$1 data=$2 meta=$3 id=$4 ended=$5 how=$6
  local n started base wt branch tip hist usage fresh=0 total streak passed
  n=$(fm_session_runner_get "$state" "$id" session)
  started=$(fm_session_runner_get "$state" "$id" started)
  base=$(fm_session_runner_get "$state" "$id" base)
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  hist=
  [ -z "$tip" ] || hist=$(fm_session_runner_history "$wt" "${base:--}" "$tip") || hist=
  usage=$("${FM_SESSION_RUNNER_CONTEXT_SIZE:-$FM_SR_BIN/fm-context-size.sh}" --usage "$meta" "$started" "$ended" 2>/dev/null \
    | jq -c 'select(.status == "read") | {input, output, cache_read, cache_write}' 2>/dev/null)
  [ -n "$usage" ] || usage=null
  [ "$usage" = null ] || fresh=$(printf '%s' "$usage" | jq '.input + .output + .cache_write')
  passed=$(printf '%s\n' "$hist" | sed -n 's/^passed=//p')
  mkdir -p "$data/$id"
  jq -nc --argjson session "$n" --argjson started "$started" --argjson ended "$ended" \
    --argjson tokens "$usage" --arg tip "$tip" --arg how "$how" \
    --argjson passed "$(_fm_sr_json_keys "$passed")" \
    --argjson reopened "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^reopened=//p')")" \
    --argjson passing "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^passing=//p')")" \
    --argjson failing "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^failing=//p')")" \
    '{session: $session, started: $started, ended: $ended, tokens: $tokens, passed: $passed,
      reopened: $reopened, passing: $passing, failing: $failing, tip: $tip, ended_by: $how}' \
    >> "$data/$id/sessions.jsonl"
  total=$(( $(fm_session_runner_get "$state" "$id" tokens) + fresh ))
  streak=$(fm_session_runner_get "$state" "$id" idle_streak)
  if [ -n "$passed" ]; then streak=0; else streak=$((streak + 1)); fi
  fm_session_runner_set "$state" "$id" open=0 "tokens=$total" "idle_streak=$streak" "tip=$tip"
  printf '%s\n' "$hist"
}

# fm_session_runner_report <data> <state> <id>: the run's summary in Markdown.
fm_session_runner_report() {
  local data=$1 state=$2 id=$3 log=$1/$3/sessions.jsonl
  [ -s "$log" ] || { printf 'No session of %s has been recorded.\n' "$id"; return 0; }
  jq -rs --arg id "$id" --arg outcome "$(fm_session_runner_get "$state" "$id" outcome)" \
    --arg reason "$(fm_session_runner_get "$state" "$id" reason)" '
    def tok(f): [.[] | .tokens | select(. != null) | f] | add // 0;
    def keys(f): [.[] | f[]] | unique;
    def list(a): if (a | length) == 0 then "none" else (a | join(", ")) end;
    def hm(s): "\(s / 3600 | floor)h \(s % 3600 / 60 | floor)m";
    (map(select(.tokens == null)) | length) as $unread
    | (last.passing | length) as $pass | ((last.passing + last.failing) | length) as $all
    | "# Session-by-session build \($id)\n",
      "- Outcome: \(if $outcome == "" then "running" else $outcome end)\(if $reason != "" then " (\($reason))" else "" end)",
      "- Sessions: \(length)",
      "- Hours: \(hm(last.ended - first.started)) from the first session start to the last session end",
      "- Tokens: input \(tok(.input)), output \(tok(.output)), cache read \(tok(.cache_read)), cache write \(tok(.cache_write))\(if $unread > 0 then "; \($unread) session(s) unreadable, not counted" else "" end)",
      "- Items passing at the end: \($pass) of \($all)",
      "- Items passed: \(keys(.passed) | length) (\(list(keys(.passed))))",
      "- Items reopened: \(keys(.reopened) | length) (\(list(keys(.reopened))))",
      "",
      "| Session | Minutes | Input | Output | Cache read | Cache write | Passed | Reopened | Ended by |",
      "|---|---|---|---|---|---|---|---|---|",
      (.[] | "| \(.session) | \((.ended - .started) / 60 | floor) | \(.tokens.input // "-") | \(.tokens.output // "-") | \(.tokens.cache_read // "-") | \(.tokens.cache_write // "-") | \(list(.passed)) | \(list(.reopened)) | \(.ended_by) |")
  ' "$log"
}

_fm_sr_write_report() {  # <data> <state> <id>
  fm_session_runner_report "$1" "$2" "$3" > "$1/$3/session-runner-report.md" 2>/dev/null || true
}

# _fm_sr_stop <state> <data> <id> <reason>: end the run and tell firstmate once.
_fm_sr_stop() {
  local state=$1 data=$2 id=$3 reason=$4 n
  n=$(fm_session_runner_get "$state" "$id" session)
  fm_session_runner_set "$state" "$id" outcome=stopped "reason=$reason" open=0
  _fm_sr_write_report "$data" "$state" "$id"
  fm_wake_append check "session-runner:$id:$n" \
    "check: session-runner $id stopped after session $n: $reason; no further session starts; summary: bin/fm-session-runner.sh report $id" \
    2>/dev/null || true
}

# fm_session_runner_held <state> <id>: succeed when a worker decision,
# blocker, pause, failure, or unread steer means the session is not ours.
fm_session_runner_held() {
  local f=$1/$2.status verb
  [ -z "$(status_own_open_decisions "$f" 2>/dev/null)" ] || return 0
  [ -z "$(status_declared_wait_line "$f" 2>/dev/null)" ] || return 0
  status_line_verb "$(last_status_line "$f" 2>/dev/null)" verb 2>/dev/null || verb=
  [ "$verb" != failed ] || return 0
  compgen -G "$1/$2.inbox/*.msg" >/dev/null && return 0
  return 1
}

_fm_sr_done() {  # <state> <meta> <id>
  local verb
  [ -z "$(fm_meta_get "$2" pr)" ] || return 0
  status_line_verb "$(last_status_line "$1/$3.status" 2>/dev/null)" verb 2>/dev/null || verb=
  [ "$verb" = "done" ]
}

# fm_session_runner_task <config> <state> <data> <meta> <id> <now> prints
# skip|off|finished|stopped|held|busy|settling|relaunched|<stopped reason>.
fm_session_runner_task() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6
  local gen rgen outcome busy ts started wt branch tip items failing hist n note
  local backend target newgen sessions
  [ "$(fm_meta_get "$meta" kind)" = ship ] || { printf 'skip\n'; return 0; }
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || { printf 'skip\n'; return 0; }
  case "$(fm_meta_get "$meta" harness)" in pi | pi-signed) printf 'skip\n'; return 0 ;; esac
  fm_session_runner_opted_in "$data" "$id" || { printf 'skip\n'; return 0; }
  fm_session_runner_config "$config" || { printf 'off\n'; return 0; }
  gen=$(fm_meta_get "$meta" spawn_gen)
  if [ ! -f "$(_fm_sr_rec "$state" "$id")" ]; then
    started=$(_fm_sr_gen_epoch "$gen")
    fm_session_runner_set "$state" "$id" session=1 "started=${started:-$now}" base=- "gen=$gen" \
      "first=${started:-$now}" idle_streak=0 tokens=0 open=1 outcome=running || return 1
  fi
  outcome=$(fm_session_runner_get "$state" "$id" outcome)
  [ "$outcome" != finished ] || { printf 'finished\n'; return 0; }
  if _fm_sr_done "$state" "$meta" "$id"; then
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" pr >/dev/null
    fm_session_runner_set "$state" "$id" outcome=finished reason=
    _fm_sr_write_report "$data" "$state" "$id"
    printf 'finished\n'
    return 0
  fi
  [ "$outcome" != stopped ] || { printf 'stopped\n'; return 0; }
  # A relaunch someone else made starts the next session.
  rgen=$(fm_session_runner_get "$state" "$id" gen)
  if [ -n "$gen" ] && [ "$gen" != "$rgen" ]; then
    started=$(_fm_sr_gen_epoch "$gen")
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "${started:-$now}" relaunched-by-firstmate >/dev/null
    fm_session_runner_set "$state" "$id" "session=$(( $(fm_session_runner_get "$state" "$id" session) + 1 ))" \
      "started=${started:-$now}" "base=$(fm_session_runner_get "$state" "$id" tip)" "gen=$gen" open=1
  fi
  fm_session_runner_held "$state" "$id" && { printf 'held\n'; return 0; }
  busy=$(fm_busy_record_read "$state" "$id" 2>/dev/null) || { printf 'busy\n'; return 0; }
  case "$busy" in idle\ *) ;; *) printf 'busy\n'; return 0 ;; esac
  ts=$(sed -n 's/.* ts=\([0-9][0-9]*\).*/\1/p' "$(fm_busy_record_path "$state" "$id")" 2>/dev/null | head -n 1)
  started=$(fm_session_runner_get "$state" "$id" started)
  case "$ts" in '' | *[!0-9]*) printf 'busy\n'; return 0 ;; esac
  [ "$ts" -ge "$started" ] || { printf 'busy\n'; return 0; }
  [ $((now - ts)) -ge "$FM_SR_SETTLE" ] || { printf 'settling\n'; return 0; }
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  case "$(fm_busy_classify_live "$backend" "$target" "$(fm_meta_get "$meta" harness)" "$id" "$state" 2>/dev/null)" in
    idle\ *) ;;
    *) printf 'busy\n'; return 0 ;;
  esac
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  items=
  [ -z "$tip" ] || items=$(fm_session_runner_items_at "$wt" "$tip") || items=
  n=$(fm_session_runner_get "$state" "$id" session)
  if [ -z "$items" ]; then
    fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" no-progress-file >/dev/null
    _fm_sr_stop "$state" "$data" "$id" "session $n stopped with no Done-when checklist in a committed PROGRESS.md on $branch"
    printf 'no-progress-file\n'
    return 0
  fi
  failing=$(_fm_sr_keys "$items" 0 | _fm_sr_csv)
  if [ -z "$failing" ]; then
    fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" all-passing >/dev/null
    _fm_sr_stop "$state" "$data" "$id" "every Done-when item passes but session $n stopped without opening its PR"
    printf 'all-passing\n'
    return 0
  fi
  hist=$(fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" items-failing)
  sessions=$n
  if [ "$sessions" -ge "$FM_SR_MAX_SESSIONS" ]; then
    _fm_sr_stop "$state" "$data" "$id" "the $FM_SR_MAX_SESSIONS-session cap is reached with items $failing still failing"
    printf 'max-sessions\n'; return 0
  fi
  if [ $((now - $(fm_session_runner_get "$state" "$id" first))) -ge $((FM_SR_MAX_HOURS * 3600)) ]; then
    _fm_sr_stop "$state" "$data" "$id" "the $FM_SR_MAX_HOURS-hour cap is reached with items $failing still failing"
    printf 'max-hours\n'; return 0
  fi
  if [ "$(fm_session_runner_get "$state" "$id" tokens)" -ge "$FM_SR_MAX_TOKENS" ]; then
    _fm_sr_stop "$state" "$data" "$id" "the $FM_SR_MAX_TOKENS-token cap is reached with items $failing still failing"
    printf 'max-tokens\n'; return 0
  fi
  if [ "$(fm_session_runner_get "$state" "$id" idle_streak)" -ge "$FM_SR_MAX_IDLE" ]; then
    _fm_sr_stop "$state" "$data" "$id" "$FM_SR_MAX_IDLE sessions in a row passed no new item; items $failing still failing"
    printf 'no-progress\n'; return 0
  fi
  note="Session-by-session build: session $n ended with items ${failing//,/, } still failing$(printf '%s\n' "$hist" | sed -n 's/^passed=\(..*\)/ (it passed \1)/p' | sed 's/,/, /g'). This is session $((n + 1)), a fresh session on the same branch with the same instructions: read the spec and the committed PROGRESS.md, then take the next item that is not passing."
  if ! FM_HOME=$FM_HOME "${FM_SESSION_RUNNER_CONTROL:-$FM_SR_BIN/fm-control.sh}" "$id" relaunch --note "$note" >/dev/null 2>&1; then
    _fm_sr_stop "$state" "$data" "$id" "the relaunch for session $((n + 1)) failed (bin/fm-control.sh $id relaunch)"
    printf 'relaunch-failed\n'
    return 0
  fi
  newgen=$(fm_meta_get "$meta" spawn_gen)
  fm_session_runner_set "$state" "$id" "session=$((n + 1))" "started=$now" "base=$tip" "gen=$newgen" open=1
  printf 'relaunched\n'
}

# fm_session_runner_tick <config> <state> <data> [now]: one pass over the
# home's recorded tasks. Needs fm-backend.sh, fm-busy-lib.sh,
# fm-classify-lib.sh, and fm-wake-lib.sh sourced, and FM_HOME set.
fm_session_runner_tick() {
  local config=$1 state=$2 data=$3 now=${4:-$(date +%s)} meta id
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    fm_session_runner_task "$config" "$state" "$data" "$meta" "$id" "$now" >/dev/null || true
  done
}

FM_SR_BIN=${FM_SR_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
