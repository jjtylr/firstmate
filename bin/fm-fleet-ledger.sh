#!/usr/bin/env bash
# fm-fleet-ledger.sh - append records to the opt-in fleet activity ledger.
#
# docs/fleet-ledger.md owns the public record contract (file, events, fields,
# limits). This header owns only the writer mechanics.
#
# Off by default. Every producer guards its call with one file test on the
# home's config/fleet-ledger flag, so while the flag is absent this script is
# never run. It repeats that test so a direct invocation writes nothing.
#
# Producers:
#   bin/fm-brief.sh              appended (in every worker's status command,
#                                right after its unchanged plain append)
#   bin/fm-spawn.sh              dispatched (fresh spawns), relaunched,
#                                review_started (a fresh worker whose
#                                instructions carry "Review of:"), waiting
#                                fm:capacity (a launch deferred for capacity)
#   bin/fm-watch.sh              capture, once per poll cycle
#   bin/fm-pr-check.sh           pr_ready (a PR registered for review, not the
#                                merge-time re-record from bin/fm-pr-merge.sh),
#                                then waiting fm:merge when the task's merges
#                                need the captain
#   bin/fm-merge-outcome-lib.sh  merged ... pr (a recorded PR merge)
#   bin/fm-merge-local.sh        merged ... local (a local-only landing)
#   bin/fm-teardown.sh           cleaned_up
#   bin/fm-session-runner-lib.sh phase, progress, check_started, check_done,
#                                step_up, stopped, review_findings, waiting
#                                fm:run, and review_started and
#                                review_findings of kind fix-check (a fix check)
#   bin/fm-tier.sh               step_up (a whole job moved one tier up)
#   bin/fm-captain-hold.sh       waiting fm:hold
#   bin/backends/bridge.sh       waiting bridge:ask:<tool-use id> (a Bridge
#                                build's open permission ask, read by
#                                bin/fm-watch.sh from the runner's state)
#
# Usage:
#   fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model>
#                      [--spec-model <model>] [--model-why <why>]
#   fm-fleet-ledger.sh relaunched <task> <harness> <model> <via>
#                      [--spec-model <model>] [--model-why <why>]
#   fm-fleet-ledger.sh pr_ready <task> <url>
#   fm-fleet-ledger.sh merged <task> pr <url> [detected]
#   fm-fleet-ledger.sh merged <task> local
#   fm-fleet-ledger.sh cleaned_up <task>
#   fm-fleet-ledger.sh capture
#   fm-fleet-ledger.sh appended <config> <state>/<task>.status
#   fm-fleet-ledger.sh phase <task> <plan|build> [<at>]
#   fm-fleet-ledger.sh progress <task> <passing> <total> [<at>]
#   fm-fleet-ledger.sh check_started <task> <session> <item> [<at>]
#   fm-fleet-ledger.sh check_done <task> <session> <item> <status> [<at>]
#   fm-fleet-ledger.sh step_up <task> <item|-> <from-model> <to-model> [<at>]
#   fm-fleet-ledger.sh stopped <task> <reason> [<at>]
#   fm-fleet-ledger.sh review_started <task> <reviewed-task|-> <pr-url|-> <round|->
#                      [--kind <review|fix-check>] [--attempt <id>] [--head <sha>]
#                      [--link <proven|missing|ambiguous|not-independent>]
#                      [--harness <harness>] [--model <model>]
#   fm-fleet-ledger.sh review_findings <task> <round> <to-fix> <filed> <partial> [<at>]
#                      [--kind <review|fix-check>] [--attempt <id>] [--head <sha>]
#                      [--critical <n>] [--joined <attempt>,...] [--list <attempt>]
#   fm-fleet-ledger.sh waiting <task> <fm:name|bridge:ask:<id>> <on|clear>
#                      [--spec <spec>] [--origin <task>] [--until <YYYY-MM-DD>] [--at <at>]
#
# Every record's spec is the task's spec= line in state/<task>.meta, which
# bin/fm-spawn.sh writes; waiting --spec names it for a task with no record yet.
# <at> is the Unix time the thing happened: absent means now, and `detected`
# on a merge means the producer only noticed it, so the record's at is null.
# dispatched and relaunched take the spec_model and model_why members
# bin/fm-spawn.sh works out, and leave out either one that is not given.
# dispatched and relaunched are timed by the launch the task record names
# (the epoch in its spawn_gen= line), which is the time a session-by-session
# build's first phase and session start from, so neither is timed after them.
#
# capture appends one task.status record for every complete (newline-ended)
# line added to a state/<task>.status log since that task's byte offset in
# state/.<task>.fleet-ledger-offset. An absent offset reads from byte 0, and a
# log shorter than its offset is re-read from byte 0. A partial last line waits
# for a later capture. Records are appended before the offset is saved, so an
# interrupted capture repeats records rather than losing them. Without any
# grown log, capture returns after one size listing and sources nothing.
# appended captures only that task, so a worker's status line is recorded as
# soon as the worker writes it; the byte offset keeps the per-poll capture from
# recording it again. Its arguments name the home, because a worker has no
# firstmate environment: the flag lives in <config> and the state directory is
# the status file's directory.
# pr_ready, merged, review_findings, and cleaned_up first capture their own
# task, so its status records precede them. dispatched deletes the task's
# leftover ledger files so a reused task id starts at byte 0 of its fresh log.
#
# WAITS. A captured status line also opens and closes the task.waiting records
# its line implies, by the status reader's own rules (bin/fm-classify-lib.sh).
# What was open at the offset is kept in state/.<task>.fleet-ledger-fold, saved
# with the offset it holds for just before the offset itself; when the two
# disagree or the file is missing, the lines before the offset are folded
# again, silently, so a lost or stale file costs time and never a wrong wait.
# A needs-decision
# or blocked line the task raised about its own work opens a wait under its
# key; resolved, captain-held, and a ship's or scout's done or failed close it.
# A paused line opens the one wait fm:pause, which the next event closes unless
# it is a resolved line for another key. waiting records a wait a firstmate
# script knows, under a key that begins fm: or bridge:ask:, which a status key
# cannot; a bridge:ask: key ends in a tool-use id of [A-Za-z0-9_-]. Those
# are remembered in state/.<task>.fleet-ledger-waits (key, on, spec, origin),
# so opening an open wait again with the same `on` and clearing one that is not
# open write nothing, and a clearing record carries its opening's spec.
# dispatched clears fm:capacity, merged clears fm:merge, and cleaned_up clears
# every wait of the task still open.
# The optional review pairs (bin/fm-review-proof-lib.sh is their producer) add
# the members kind, attempt, head, link and reviewer {harness, model} to
# review.started, and kind, attempt, head, critical and joined (the other
# reviews of the same round whose findings this one list holds) and list (the
# review whose record stands for the round's one list) to review.findings; a
# pair not given is left out. Each review of a round gets its own
# review.findings; one whose list names another review, like a review_findings
# of kind fix-check (the verdict of one fix check), opens and closes no review
# round.
# review_findings with something to fix saves the round in
# state/.<task>.fleet-ledger-review; the next captured done line of that task
# writes review.done and removes it. A round with nothing to fix is done at once.
# cleaned_up removes every state/.<task>.fleet-ledger-* file.
# Every write holds state/.fleet-ledger.lock. A review_started or
# review_findings given --attempt is written once per event and attempt: one
# already in the ledger is left as it is (exit 0), so a restart between the
# write and its caller's own record of it writes no second line. A
# review_findings with --error <why> is the record of an attempt that ended
# with no verdict; its to-fix counts every finding it was given.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE resolve the
# home exactly as the other bin/ scripts do.
#
# Exit status: 0 on success or when off, 2 on a usage error, 1 when a record
# could not be written. Producers ignore a failure so it never changes theirs.
set -u
# Byte semantics for offsets and lengths; jq still reads the text as UTF-8.
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LEDGER="$STATE/fleet-ledger.jsonl"
LOCK="$STATE/.fleet-ledger.lock"
TEXT_MAX_CHARS=2000

usage() {
  echo "usage: fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model> [--spec-model <model>] [--model-why <why>] | relaunched <task> <harness> <model> <via> [--spec-model <model>] [--model-why <why>] | pr_ready <task> <url> | merged <task> pr <url> [detected] | merged <task> local | cleaned_up <task> | capture | appended <config> <state>/<task>.status | phase <task> <plan|build> [<at>] | progress <task> <passing> <total> [<at>] | check_started <task> <session> <item> [<at>] | check_done <task> <session> <item> <status> [<at>] | step_up <task> <item|-> <from-model> <to-model> [<at>] | stopped <task> <reason> [<at>] | review_started <task> <reviewed-task|-> <pr-url|-> <round|-> [--kind <k>] [--attempt <id>] [--head <sha>] [--link <l>] [--harness <h>] [--model <m>] | review_findings <task> <round> <to-fix> <filed> <partial> [<at>] [--kind <k>] [--attempt <id>] [--head <sha>] [--critical <n>] [--joined <attempts>] [--list <attempt>] | waiting <task> <fm:name|bridge:ask:<id>> <on|clear> [--spec <spec>] [--origin <task>] [--until <YYYY-MM-DD>] [--at <at>]" >&2
  exit 2
}

task_ok() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

num_ok() {
  case "$1" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  [ "${#1}" -le 12 ]
}

# The values of a wait's `on`; bin/fm-classify-lib.sh's FM_CLASSIFY_WAIT_ON_VALUES
# is the same list for the status tag, and docs/fleet-ledger.md owns the meanings.
on_ok() {
  case "$1" in
    josh|parked|architect|reviewer|firstmate|job|other-work|capacity|external|unstated) return 0 ;;
  esac
  return 1
}

# at_arg <argument-count> <position-of-the-optional-at> <value>: sets AT.
AT=now
at_arg() {
  [ "$1" -le "$2" ] || return 1
  [ "$1" -eq "$2" ] || return 0
  num_ok "$3" || return 1
  AT=$3
}

# launch_opts <option arguments...>: sets SPEC_MODEL and MODEL_WHY from the
# optional --spec-model and --model-why pairs of dispatched and relaunched.
SPEC_MODEL=''
MODEL_WHY=''
launch_opts() {
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] && [ -n "$2" ] || return 1
    case "$1" in
      --spec-model) SPEC_MODEL=$2 ;;
      --model-why) MODEL_WHY=$2 ;;
      *) return 1 ;;
    esac
    shift 2
  done
}

# review_opts <allowed-names> <option arguments...>: sets REVIEW_EXTRA, a JSON
# object of the optional review members, and REVIEW_KIND.
REVIEW_EXTRA='{}'
REVIEW_KIND=review
REVIEW_LIST=''
REVIEW_ATTEMPT=''
review_opts() {
  local allowed=$1 key
  shift
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] && [ -n "$2" ] || return 1
    key=${1#--}
    case " $allowed " in *" $key "*) ;; *) return 1 ;; esac
    case "$key" in
      kind) case "$2" in review|fix-check) REVIEW_KIND=$2 ;; *) return 1 ;; esac ;;
      list) REVIEW_LIST=$2 ;;
      attempt) REVIEW_ATTEMPT=$2 ;;
      link) case "$2" in proven|missing|ambiguous|not-independent) ;; *) return 1 ;; esac ;;
      head) case "$2" in *[!0-9a-f]*) return 1 ;; esac ;;
      critical) num_ok "$2" || return 1 ;;
      error) [ "${#2}" -le 400 ] || return 1 ;;
    esac
    case "$key" in
      harness|model)
        REVIEW_EXTRA=$(jq -cn --argjson x "$REVIEW_EXTRA" --arg k "$key" --arg v "$2" '$x | .reviewer = ((.reviewer // {}) + {($k): $v})') || return 1 ;;
      critical)
        REVIEW_EXTRA=$(jq -cn --argjson x "$REVIEW_EXTRA" --arg v "$2" '$x + {critical: ($v | tonumber)}') || return 1 ;;
      error)
        REVIEW_EXTRA=$(jq -cn --argjson x "$REVIEW_EXTRA" --arg v "$2" '$x + {error: $v}') || return 1 ;;
      joined)
        REVIEW_EXTRA=$(jq -cn --argjson x "$REVIEW_EXTRA" --arg v "${2:0:1000}" '$x + {joined: ($v | split(","))}') || return 1 ;;
      *)
        REVIEW_EXTRA=$(jq -cn --argjson x "$REVIEW_EXTRA" --arg k "$key" --arg v "${2:0:200}" '$x + {($k): $v}') || return 1 ;;
    esac
    shift 2
  done
}

cmd=${1:-}
SPEC_OVERRIDE=''
WAIT_ORIGIN=''
WAIT_UNTIL=''
WAIT_AT=now
case "$cmd" in
  dispatched) { [ "$#" -ge 6 ] && task_ok "$2" && launch_opts "${@:7}"; } || usage ;;
  relaunched) { [ "$#" -ge 5 ] && task_ok "$2" && launch_opts "${@:6}"; } || usage ;;
  pr_ready) { [ "$#" -eq 3 ] && task_ok "$2" && [ -n "$3" ]; } || usage ;;
  merged)
    task_ok "${2:-}" || usage
    case "$#:${3:-}" in
      4:pr) [ -n "$4" ] || usage ;;
      5:pr) { [ -n "$4" ] && [ "$5" = detected ]; } || usage; AT=unknown ;;
      3:local) ;;
      *) usage ;;
    esac
    ;;
  cleaned_up) { [ "$#" -eq 2 ] && task_ok "$2"; } || usage ;;
  capture) [ "$#" -eq 1 ] || usage ;;
  appended)
    [ "$#" -eq 3 ] && [ -n "$2" ] || usage
    case "$3" in /*/*.status) ;; *) usage ;; esac
    APPENDED_TASK=${3##*/}
    APPENDED_TASK=${APPENDED_TASK%.status}
    task_ok "$APPENDED_TASK" || usage
    CONFIG=$2
    STATE=${3%/*}
    LEDGER="$STATE/fleet-ledger.jsonl"
    LOCK="$STATE/.fleet-ledger.lock"
    ;;
  phase)
    { [ "$#" -ge 3 ] && task_ok "$2" && at_arg "$#" 4 "${4:-}"; } || usage
    case "$3" in plan|build) ;; *) usage ;; esac
    ;;
  progress)
    { [ "$#" -ge 4 ] && task_ok "$2" && num_ok "$3" && num_ok "$4" && at_arg "$#" 5 "${5:-}"; } || usage
    ;;
  check_started)
    { [ "$#" -ge 4 ] && task_ok "$2" && num_ok "$3" && [ -n "$4" ] && at_arg "$#" 5 "${5:-}"; } || usage
    ;;
  check_done)
    { [ "$#" -ge 5 ] && task_ok "$2" && num_ok "$3" && [ -n "$4" ] && at_arg "$#" 6 "${6:-}"; } || usage
    case "$5" in clear|gaps|skipped|failed) ;; *) usage ;; esac
    ;;
  step_up)
    { [ "$#" -ge 5 ] && task_ok "$2" && [ -n "$3" ] && [ -n "$5" ] && at_arg "$#" 6 "${6:-}"; } || usage
    ;;
  stopped) { [ "$#" -ge 3 ] && task_ok "$2" && at_arg "$#" 4 "${4:-}"; } || usage ;;
  review_started)
    { [ "$#" -ge 5 ] && task_ok "$2" && [ -n "$3" ] && [ -n "$4" ]; } || usage
    [ "$3" = - ] || task_ok "$3" || usage
    [ "$5" = - ] || num_ok "$5" || usage
    review_opts 'kind attempt head link harness model' "${@:6}" || usage
    ;;
  review_findings)
    { [ "$#" -ge 6 ] && task_ok "$2" && num_ok "$3" && num_ok "$4" && num_ok "$5" && num_ok "$6"; } || usage
    if [ "$#" -ge 7 ] && [ "${7#--}" = "$7" ]; then
      num_ok "$7" || usage
      AT=$7
      review_opts 'kind attempt head critical joined list error' "${@:8}" || usage
    else
      review_opts 'kind attempt head critical joined list error' "${@:7}" || usage
    fi
    ;;
  waiting)
    { [ "$#" -ge 4 ] && task_ok "$2"; } || usage
    case "$3" in
      fm:?*) case "${3#fm:}" in *[!a-z0-9-]*) usage ;; esac ;;
      bridge:ask:?*) case "${3#bridge:ask:}" in *[!A-Za-z0-9_-]*) usage ;; esac ;;
      *) usage ;;
    esac
    [ "$4" = clear ] || on_ok "$4" || usage
    WAIT_TASK=$2 WAIT_KEY=$3 WAIT_ON=$4
    shift 4
    while [ "$#" -gt 0 ]; do
      [ "$#" -ge 2 ] || usage
      case "$1" in
        --spec) SPEC_OVERRIDE=$2 ;;
        --origin) task_ok "$2" || usage; WAIT_ORIGIN=$2 ;;
        --until) WAIT_UNTIL=$2 ;;
        --at) num_ok "$2" || usage; WAIT_AT=$2 ;;
        *) usage ;;
      esac
      shift 2
    done
    case "$SPEC_OVERRIDE" in *[[:space:]]*) usage ;; esac
    case "$WAIT_UNTIL" in ''|[0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]) ;; *) usage ;; esac
    set -- waiting "$WAIT_TASK"
    ;;
  *) usage ;;
esac

[ -e "$CONFIG/fleet-ledger" ] || exit 0
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1

offset_path() { printf '%s/.%s.fleet-ledger-offset' "$STATE" "$1"; }
waits_path() { printf '%s/.%s.fleet-ledger-waits' "$STATE" "$1"; }
review_path() { printf '%s/.%s.fleet-ledger-review' "$STATE" "$1"; }
fold_path() { printf '%s/.%s.fleet-ledger-fold' "$STATE" "$1"; }

read_offset() { # <task> <out-var>: saved byte offset, 0 when absent or malformed
  local value=0
  { IFS= read -r value < "$STATE/.$1.fleet-ledger-offset"; } 2>/dev/null || value=0
  case "$value" in ''|*[!0-9]*) value=0 ;; esac
  printf -v "$2" '%s' "$value"
}

# Print "<task>\t<size>" for every status log whose size differs from its
# saved offset, using one wc call for the whole state directory.
grown_logs() {
  local -a logs=()
  local f size path id saved
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    id=${f##*/}
    task_ok "${id%.status}" || continue
    logs+=("$f")
  done
  [ "${#logs[@]}" -gt 0 ] || return 0
  wc -c -- "${logs[@]}" 2>/dev/null | while read -r size path; do
    case "$path" in "$STATE"/*.status) ;; *) continue ;; esac
    id=${path##*/}
    id=${id%.status}
    read_offset "$id" saved
    [ "$size" = "$saved" ] || printf '%s\t%s\n' "$id" "$size"
  done
}

LIBS_LOADED=0
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  LIBS_LOADED=1
}

# spec_of <task> <out-var>: the task's recorded spec, or empty.
SPEC_TASK=''
SPEC_VALUE=''
spec_of() {
  local line
  if [ -n "$SPEC_OVERRIDE" ]; then
    printf -v "$2" '%s' "$SPEC_OVERRIDE"
    return 0
  fi
  if [ "$SPEC_TASK" != "$1" ]; then
    SPEC_TASK=$1
    SPEC_VALUE=''
    if [ -f "$STATE/$1.meta" ] && [ ! -L "$STATE/$1.meta" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in spec=*) SPEC_VALUE=${line#spec=} ;; esac
      done < "$STATE/$1.meta"
    fi
  fi
  printf -v "$2" '%s' "$SPEC_VALUE"
}

# launch_at <task> <out-var>: the epoch of the launch the task record names, or `now`.
launch_at() {
  local line gen=''
  if [ -f "$STATE/$1.meta" ] && [ ! -L "$STATE/$1.meta" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in spawn_gen=s[0-9]*.*) gen=${line#spawn_gen=s}; gen=${gen%%.*} ;; esac
    done < "$STATE/$1.meta"
  fi
  num_ok "$gen" || gen=now
  printf -v "$2" '%s' "$gen"
}

# append <event> <task> <at> <jq-object-of-extra-members> [jq --arg pairs...]
# <at> is an epoch, `now` for the moment of writing, or `unknown` for null.
append() {
  local event=$1 task=$2 at=$3 extra=$4 line spec
  shift 4
  spec_of "$task" spec
  line=$(jq -cn --arg event "$event" --arg task "$task" --arg at "$at" --arg spec "$spec" "$@" \
    "def n: if . == \"\" then null else . end; def num: if . == \"\" or . == \"-\" then null else tonumber end;
     (now | floor) as \$ts
     | {v: 2, ts: \$ts, at: (if \$at == \"now\" then \$ts elif \$at == \"unknown\" then null else (\$at | tonumber) end),
        event: \$event, task: \$task, spec: (\$spec | n)} + ($extra)") \
    || return 1
  printf '%s\n' "$line" >> "$LEDGER"
}

# The optional launch members as one JSON object: {} when neither was given.
launch_members() {
  jq -cn --arg sm "$SPEC_MODEL" --arg why "$MODEL_WHY" \
    '(if $sm == "" then {} else {spec_model: $sm} end) + (if $why == "" then {} else {model_why: $why[0:'"$TEXT_MAX_CHARS"']} end)'
}

# review_recorded <event> <attempt>: the ledger already holds that event for
# that attempt (caller holds the lock).
review_recorded() {
  [ -n "$2" ] && [ -f "$LEDGER" ] || return 1
  grep -F -- "$(jq -cn --arg a "$2" '$a')" "$LEDGER" 2>/dev/null \
    | jq -c --arg e "$1" --arg a "$2" 'select(.event == $e and .attempt == $a)' 2>/dev/null | grep -q .
}

# --- waits a firstmate script knows -------------------------------------------

wait_row() { # <task> <key>: print the saved "<key>\t<on>\t<spec>\t<origin>" row
  local file row
  file=$(waits_path "$1")
  [ -f "$file" ] || return 1
  while IFS= read -r row || [ -n "$row" ]; do
    case "$row" in "$2"$'\t'*) printf '%s\n' "$row"; return 0 ;; esac
  done < "$file"
  return 1
}

wait_save() { # <task> <key> [<row>]: replace the key's row, or drop it
  local file row keep=''
  file=$(waits_path "$1")
  if [ -f "$file" ]; then
    while IFS= read -r row || [ -n "$row" ]; do
      case "$row" in ''|"$2"$'\t'*) ;; *) keep="$keep$row"$'\n' ;; esac
    done < "$file"
  fi
  [ -z "${3:-}" ] || keep="$keep$3"$'\n'
  if [ -z "$keep" ]; then
    rm -f -- "$file"
  else
    printf '%s' "$keep" > "$file.tmp" && mv -f "$file.tmp" "$file"
  fi
}

# shellcheck disable=SC2016 # $names in the jq text are jq variables.
wait_open() { # <task> <key> <on> <origin> <until>
  local task=$1 key=$2 on=$3 origin=$4 until=$5 row spec='' old_on old_spec old_origin
  if row=$(wait_row "$task" "$key"); then
    IFS=$'\t' read -r _ old_on old_spec old_origin <<< "$row"
    [ -n "$origin" ] || origin=${old_origin#-}
    # A captain hold named under another spec moves: the old spec's wait is
    # closed first, so no reader of that spec keeps it open.
    if [ "$key" = fm:hold ] && [ -n "$SPEC_OVERRIDE" ] && [ "$SPEC_OVERRIDE" != "${old_spec#-}" ]; then
      spec=$SPEC_OVERRIDE
      wait_clear "$task" "$key" || return 1
      SPEC_OVERRIDE=$spec
    else
      [ "$old_on" != "$on" ] || return 0
      spec=${old_spec#-}
    fi
  fi
  # The spec named for this wait, else the task's own, else its origin's.
  [ -z "$SPEC_OVERRIDE" ] || spec=$SPEC_OVERRIDE
  [ -n "$spec" ] || spec_of "$task" spec
  [ -n "$spec" ] || [ -z "$origin" ] || spec_of "$origin" spec
  SPEC_OVERRIDE=$spec
  append task.waiting "$task" "$WAIT_AT" \
    '{key: $key, on: $on} + (if $origin == "" then {} else {origin: $origin} end) + (if $until == "" then {} else {until: $until} end)' \
    --arg key "$key" --arg on "$on" --arg origin "$origin" --arg until "$until" || return 1
  wait_save "$task" "$key" "$key"$'\t'"$on"$'\t'"${spec:--}"$'\t'"${origin:--}"
}

# shellcheck disable=SC2016 # $names in the jq text are jq variables.
wait_clear() { # <task> <key>
  local task=$1 key=$2 row spec origin status=0
  row=$(wait_row "$task" "$key") || return 0
  IFS=$'\t' read -r _ _ spec origin <<< "$row"
  SPEC_OVERRIDE=${spec#-}
  origin=${origin#-}
  append task.waiting "$task" "$WAIT_AT" \
    '{key: $key, on: null} + (if $origin == "" then {} else {origin: $origin} end)' \
    --arg key "$key" --arg origin "$origin" || status=1
  SPEC_OVERRIDE=''
  [ "$status" -eq 0 ] || return 1
  wait_save "$task" "$key"
}

wait_clear_all() { # <task>
  local file row keys='' key
  file=$(waits_path "$1")
  [ -f "$file" ] || return 0
  while IFS= read -r row || [ -n "$row" ]; do
    [ -z "$row" ] || keys="$keys${row%%$'\t'*}"$'\n'
  done < "$file"
  while IFS= read -r key; do
    [ -z "$key" ] || wait_clear "$1" "$key" || return 1
  done <<< "$keys"
}

# --- waits read from status lines ---------------------------------------------
# The status-line grammar and the open and close rules belong to
# bin/fm-classify-lib.sh; this folds a task's lines through them and writes a
# record when the set of open waits changes.

W_EMIT=0        # 1 while folding lines this capture is recording
W_OPEN=''       # the status reader's open-decision set
W_ON=''         # "<key>\t<on>" for each wait open under a decision key
W_PAUSE_OPEN=0  # 1 while a pause is the task's declared wait
W_PAUSE=''      # that pause's phase key
W_PAUSE_ON=''

wait_fold_reset() { W_OPEN=''; W_ON=''; W_PAUSE_OPEN=0; W_PAUSE=''; W_PAUSE_ON=''; }

# shellcheck disable=SC2016 # $names in the jq text are jq variables.
wait_emit() { # <task> <key> <on-or-empty> <at>
  [ "$W_EMIT" = 1 ] || return 0
  append task.waiting "$1" "$4" '{key: $key, on: ($on | n)}' --arg key "$2" --arg on "$3"
}

wait_fold() { # <task> <status-line> <kind>
  local task=$1 line=$2 kind=$3 verb at key on prev folded old
  local resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  local held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  local paused=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  status_line_verb "$line" verb
  _fm_status_at_epoch "$line" at || at=unknown
  case "$verb" in
    needs-decision|blocked|done|failed|"$resolve"|"$held")
      prev=$W_OPEN
      _fm_decision_fold_line "$W_OPEN" "$line" "$resolve" "$held" "$kind" '' folded
      W_OPEN=$folded
      while IFS=$'\t' read -r key _; do
        [ -n "$key" ] || continue
        ! _fm_open_set_has "$W_OPEN" "$key" || continue
        _fm_open_set_has "$W_ON" "$key" || continue
        wait_emit "$task" "$key" '' "$at" || return 1
        _fm_decision_drop "$W_ON" "$key" W_ON
      done <<< "$prev"
      case "$verb" in
        needs-decision|blocked)
          if _fm_decision_key "$line" default key && _fm_decision_key_own "$key" \
            && _fm_open_set_has "$W_OPEN" "$key"; then
            status_line_on "$line" on || on=firstmate
            old=$(_fm_open_set_verb "$W_ON" "$key")
            if [ "$old" != "$on" ]; then
              wait_emit "$task" "$key" "$on" "$at" || return 1
              _fm_decision_drop "$W_ON" "$key" W_ON
              W_ON="${W_ON:+$W_ON$'\n'}$key"$'\t'"$on"
            fi
          fi
          ;;
      esac
      ;;
  esac
  _fm_status_line_is_event "$line" \
    "^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})" || return 0
  if [ "$verb" = "$paused" ]; then
    status_line_on "$line" on || on=unstated
    _fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE" key || key=''
    if [ "$W_PAUSE_OPEN" != 1 ] || [ "$W_PAUSE_ON" != "$on" ]; then
      wait_emit "$task" fm:pause "$on" "$at" || return 1
    fi
    W_PAUSE_OPEN=1 W_PAUSE=$key W_PAUSE_ON=$on
  elif [ "$W_PAUSE_OPEN" = 1 ]; then
    if [ "$verb" = "$resolve" ]; then
      _fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE" key || key=''
      [ "$key" = "$W_PAUSE" ] || return 0
    fi
    wait_emit "$task" fm:pause '' "$at" || return 1
    W_PAUSE_OPEN=0
  fi
}

# wait_fold_save <task> <offset>: keep the fold as it stands after <offset> bytes.
wait_fold_save() {
  local file key value
  file=$(fold_path "$1")
  {
    printf 'offset\t%s\n' "$2"
    printf 'pause\t%s\t%s\t=%s\n' "$W_PAUSE_OPEN" "${W_PAUSE_ON:--}" "$W_PAUSE"
    while IFS=$'\t' read -r key value _; do
      [ -z "$key" ] || printf 'open\t%s\t%s\n' "$key" "$value"
    done <<< "$W_OPEN"
    while IFS=$'\t' read -r key value _; do
      [ -z "$key" ] || printf 'on\t%s\t%s\n' "$key" "$value"
    done <<< "$W_ON"
  } > "$file.tmp" && mv -f "$file.tmp" "$file"
}

# wait_fold_load <task> <offset>: 0 with the kept fold when it is the one for
# exactly <offset> bytes; otherwise 1 with an empty fold.
wait_fold_load() {
  local file kind a b c matched=0
  file=$(fold_path "$1")
  wait_fold_reset
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS=$'\t' read -r kind a b c || [ -n "$kind" ]; do
    case "$kind" in
      offset) [ "$a" = "$2" ] && matched=1 ;;
      pause) W_PAUSE_OPEN=$a W_PAUSE_ON=${b#-} W_PAUSE=${c#=} ;;
      open) W_OPEN="${W_OPEN:+$W_OPEN$'\n'}$a"$'\t'"$b"$'\t' ;;
      on) W_ON="${W_ON:+$W_ON$'\n'}$a"$'\t'"$b" ;;
    esac
  done < "$file"
  [ "$matched" = 1 ] && return 0
  wait_fold_reset
  return 1
}

# wait_fold_at <task> <kind> <log> <offset>: the fold as it stands after the
# log's first <offset> bytes, from the kept file or by folding them again.
wait_fold_at() {
  W_EMIT=0
  wait_fold_load "$1" "$4" && return 0
  [ "$4" -eq 0 ] || wait_fold_lines "$1" "$2" "$(head -c "$4" "$3")"
}

wait_fold_lines() { # <task> <kind> <lines>
  local line
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    wait_fold "$1" "$line" "$2" || return 1
  done <<< "$3"
}

# Close every status-line wait the task's whole log leaves open.
wait_fold_close_all() { # <task>; caller holds the lock
  local task=$1 log key size
  log="$STATE/$task.status"
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  size=$(wc -c < "$log") || return 1
  wait_fold_at "$task" "$(_fm_status_kind "$log")" "$log" "${size//[[:space:]]/}" || return 1
  W_EMIT=1
  while IFS=$'\t' read -r key _; do
    [ -z "$key" ] || wait_emit "$task" "$key" '' now || return 1
  done <<< "$W_ON"
  [ "$W_PAUSE_OPEN" != 1 ] || wait_emit "$task" fm:pause '' now || return 1
  W_EMIT=0
}

# The status-line grammar belongs to bin/fm-classify-lib.sh; this only projects it.
# shellcheck disable=SC2016 # $names in the jq text are jq variables.
append_status() { # <task> <status-line>
  local task=$1 line=$2 verb key text at round
  status_line_verb "$line" verb
  case "$verb" in [a-z]*) case "$verb" in *[!a-z-]*) verb='' ;; esac ;; *) verb='' ;; esac
  key=$(_fm_decision_key "$line" 2>/dev/null) || key=''
  [ "$key" != default ] || key=''
  _fm_status_at_epoch "$line" at || at=unknown
  text=${line#*:}
  append task.status "$task" "$at" \
    "{state: (\$state | n), key: (\$key | n), text: \$text[0:$TEXT_MAX_CHARS]}" \
    --arg state "$verb" --arg key "$key" --arg text "$text" || return 1
  if [ "$verb" = "done" ] && [ -f "$(review_path "$task")" ]; then
    { IFS= read -r round < "$(review_path "$task")"; } 2>/dev/null || round=''
    if num_ok "$round"; then
      append review.done "$task" "$at" '{round: ($round | tonumber)}' --arg round "$round" || return 1
    fi
    rm -f -- "$(review_path "$task")"
  fi
}

capture_task() { # <task>; caller holds the lock
  local task=$1 log offset data complete tail line saved kind
  log="$STATE/$task.status"
  saved=$(offset_path "$task")
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  read_offset "$task" offset
  data=$(wc -c < "$log") || return 1
  data=${data//[[:space:]]/}
  [ "$data" -ge "$offset" ] || offset=0
  [ "$data" -gt "$offset" ] || return 0
  # The trailing x keeps a final newline that command substitution would strip.
  data=$(tail -c "+$((offset + 1))" "$log"; printf x) || return 1
  data=${data%x}
  tail=${data##*$'\n'}
  complete=${data%"$tail"}
  [ -n "$complete" ] || return 0
  kind=$(_fm_status_kind "$log")
  wait_fold_at "$task" "$kind" "$log" "$offset" || return 1
  W_EMIT=1
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    append_status "$task" "$line" || return 1
    wait_fold "$task" "$line" "$kind" || return 1
  done <<< "${complete%$'\n'}"
  W_EMIT=0
  offset=$((offset + ${#complete}))
  wait_fold_save "$task" "$offset" || return 1
  printf '%s\n' "$offset" > "$saved.tmp" && mv -f "$saved.tmp" "$saved"
}

if [ "$cmd" = capture ]; then
  grown=$(grown_logs) || exit 1
  [ -n "$grown" ] || exit 0
fi

load_libs || exit 1
fm_lock_acquire_wait "$LOCK" || exit 1
trap 'fm_lock_release "$LOCK"' EXIT
rc=0
# shellcheck disable=SC2016 # $names below are jq variables, not shell ones.
case "$cmd" in
  capture)
    while IFS=$'\t' read -r task _; do
      capture_task "$task" || rc=1
    done <<< "$grown"
    ;;
  appended)
    capture_task "$APPENDED_TASK" || rc=1
    # shellcheck source=bin/fm-watch-doorbell.sh
    . "$SCRIPT_DIR/fm-watch-doorbell.sh"
    fm_watcher_ring_doorbell "$STATE" "$CONFIG" >/dev/null 2>&1 || true
    ;;
  dispatched)
    capacity=$(wait_row "$2" fm:capacity) || capacity=''
    rm -f -- "$STATE/.$2".fleet-ledger-*
    launch_at "$2" AT
    append task.dispatched "$2" "$AT" \
      '{kind: ($kind | n), project: ($project | n), harness: ($harness | n), model: ($model | n)} + $launch' \
      --arg kind "$3" --arg project "$4" --arg harness "$5" --arg model "$6" --argjson launch "$(launch_members)" || rc=1
    if [ -n "$capacity" ]; then
      spec_of "$2" spec
      # A task record without a spec keeps the one its deferral named.
      [ -n "$spec" ] || { IFS=$'\t' read -r _ _ spec _ <<< "$capacity"; SPEC_OVERRIDE=${spec#-}; }
      append task.waiting "$2" now '{key: "fm:capacity", on: null}' || rc=1
      SPEC_OVERRIDE=''
    fi
    ;;
  relaunched)
    launch_at "$2" AT
    append task.relaunched "$2" "$AT" \
      '{harness: ($harness | n), model: ($model | n), via: ($via | n)} + $launch' \
      --arg harness "$3" --arg model "$4" --arg via "$5" --argjson launch "$(launch_members)" || rc=1
    ;;
  pr_ready)
    capture_task "$2" || rc=1
    append task.pr_ready "$2" now '{pr: $pr}' --arg pr "$3" || rc=1
    ;;
  merged)
    capture_task "$2" || rc=1
    if [ "$3" = pr ]; then
      append task.merged "$2" "$AT" '{via: "pr", pr: $pr}' --arg pr "$4" || rc=1
    else
      append task.merged "$2" now '{via: "local"}' || rc=1
    fi
    wait_clear "$2" fm:merge || rc=1
    ;;
  cleaned_up)
    capture_task "$2" || rc=1
    wait_fold_close_all "$2" || rc=1
    wait_clear_all "$2" || rc=1
    append task.cleaned_up "$2" now '{}' || rc=1
    [ "$rc" -ne 0 ] || rm -f -- "$STATE/.$2".fleet-ledger-*
    ;;
  phase)
    append build.phase "$2" "$AT" '{phase: $phase}' --arg phase "$3" || rc=1
    ;;
  progress)
    append build.progress "$2" "$AT" '{passing: ($passing | tonumber), total: ($total | tonumber)}' \
      --arg passing "$3" --arg total "$4" || rc=1
    ;;
  check_started)
    append check.started "$2" "$AT" '{session: ($session | tonumber), item: $item}' \
      --arg session "$3" --arg item "$4" || rc=1
    ;;
  check_done)
    append check.done "$2" "$AT" '{session: ($session | tonumber), item: $item, status: $status}' \
      --arg session "$3" --arg item "$4" --arg status "$5" || rc=1
    ;;
  step_up)
    append build.step_up "$2" "$AT" '{item: ($item | if . == "-" then null else . end), from: ($from | n), to: $to}' \
      --arg item "$3" --arg from "$4" --arg to "$5" || rc=1
    ;;
  stopped)
    append build.stopped "$2" "$AT" "{reason: \$reason[0:$TEXT_MAX_CHARS]}" --arg reason "$3" || rc=1
    ;;
  review_started)
    review_recorded review.started "$REVIEW_ATTEMPT" && exit 0
    append review.started "$2" now \
      '{of: ($of | if . == "-" then null else . end), pr: ($pr | if . == "-" then null else . end), round: ($round | num)} + $extra' \
      --arg of "$3" --arg pr "$4" --arg round "$5" --argjson extra "$REVIEW_EXTRA" || rc=1
    ;;
  review_findings)
    review_recorded review.findings "$REVIEW_ATTEMPT" && exit 0
    capture_task "$2" || rc=1
    append review.findings "$2" "$AT" \
      '{round: ($round | tonumber), to_fix: ($fix | tonumber), filed: ($filed | tonumber), partial: ($partial | tonumber)} + $extra' \
      --arg round "$3" --arg fix "$4" --arg filed "$5" --arg partial "$6" --argjson extra "$REVIEW_EXTRA" || rc=1
    if [ "$REVIEW_KIND" = fix-check ] || { [ -n "$REVIEW_LIST" ] && [ "$REVIEW_LIST" != "$REVIEW_ATTEMPT" ]; }; then
      :
    elif [ "$4" -gt 0 ]; then
      printf '%s\n' "$3" > "$(review_path "$2")" || rc=1
    else
      rm -f -- "$(review_path "$2")"
      append review.done "$2" "$AT" '{round: ($round | tonumber)}' --arg round "$3" || rc=1
    fi
    ;;
  waiting)
    if [ "$WAIT_ON" = clear ]; then
      wait_clear "$WAIT_TASK" "$WAIT_KEY" || rc=1
    else
      wait_open "$WAIT_TASK" "$WAIT_KEY" "$WAIT_ON" "$WAIT_ORIGIN" "$WAIT_UNTIL" || rc=1
    fi
    ;;
esac
[ "$rc" -eq 0 ] || echo "fm-fleet-ledger: could not record $cmd${2:+ for $2}; the ledger may be missing records" >&2
exit "$rc"
