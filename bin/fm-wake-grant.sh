#!/usr/bin/env bash
# fm-wake-grant.sh - the supervision branch's wake-row grant and the record
# that binds each granted row to the saved outcome answering it
# (docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract).
#
# Usage:
#   fm-wake-grant.sh activate PID GENERATION
#   fm-wake-grant.sh publish GENERATION [--unscoped] SEQUENCE[=TASK]...
#   fm-wake-grant.sh cover-check GENERATION TASK [--reserve SUMMARY] [SEQUENCE...]
#   fm-wake-grant.sh cover GENERATION OUTCOME-SEQ TASK SEQUENCE...
#   fm-wake-grant.sh bound GENERATION
#   fm-wake-grant.sh acted TASK ACTION
#   fm-wake-grant.sh release GENERATION
#   fm-wake-grant.sh deactivate PID GENERATION
#
# publish writes the granted sequences to $STATE/.branch-eligible-rows (one per
# line, the format every version reads) and, beside it, the row-task record
# $STATE/.branch-eligible-row-tasks: a header line
# "fm-branch-grant-tasks-v1<TAB><scoped 0|1><TAB><outcome-store last seq><TAB>
# <grant value>" and one "<seq><TAB><task or ->" line per row. The grant value
# is 32 lowercase hex characters read from /dev/urandom, fresh for every
# record publish writes (publish fails and writes nothing when it cannot be
# read); it is part of the grant token the branch acknowledgement names
# (bin/fm-wake-lib.sh fm_wake_branch_grant_token_locked), so an acknowledgement
# printed under one publication never matches another. Publishing the identical
# live grant again keeps the record, its value and its token; every other
# publish (after a release, after its rows were consumed, or over a record with
# no valid value) writes a new one. A record with no valid value is refused for
# binding and yields no token, so its acknowledgement consumes nothing. TASK is the task the dispatch owner
# (.pi/extensions/lib/fm-branch-dispatch.ts) resolved the row to; a row with
# none (heartbeat, check) is "-". A grant is scoped unless --unscoped is given
# or a row names no task.
#
# cover-check prints the granted rows one report on TASK answers, space
# separated, and changes nothing. With SEQUENCEs it is those rows. Without, it
# is TASK's only presented row with no outcome yet; failing that, in an
# unscoped grant, the only presented row that names no task and has no outcome
# yet, else an empty line: the report answers no alert (a heartbeat review
# reporting a further task).
# Each named row widens to the granted rows the drain's presentation folds into
# it (same kind and key; a check row also needs the same payload), because one
# acknowledgement consumes them together; rows already bound to an outcome are
# left out, so each row is bound once. When every chosen row is already bound
# by an outcome saved under this grant, the line is empty: a further report in
# the same wake (a later escalation) is saved but binds nothing. It refuses
# (exit 4, reason on stderr) a row not granted and queued, a row the grant
# records for another task (in any grant: an unscoped grant only lets a report
# answer rows that name no task, such as its heartbeat), rows bound by an outcome saved before this grant (a
# replayed wake: acknowledge instead), or no single row to choose.
# cover re-runs that check for the exact SEQUENCEs and binds each to
# OUTCOME-SEQ in $STATE/.wake-row-outcomes, one line per row:
# "fm-wake-row-outcome-v1<TAB><seq><TAB><epoch><TAB><kind><TAB><key><TAB>
# <payload><TAB><outcome seq><TAB><task>", the row fields copied from the
# queue. OUTCOME-SEQ must be a stored outcome for TASK appended after the grant
# was published. Lines whose row is no longer queued are dropped.
# A branch acknowledgement (bin/fm-wake-drain.sh) consumes only bound rows.
#
# Replay. cover-check --reserve SUMMARY, run by a report before it saves its
# outcome, also writes for each chosen row a reservation line
# "fm-wake-row-reserve-v1<TAB><seq><TAB><epoch><TAB><kind><TAB><key><TAB>
# <payload><TAB><store last seq><TAB><task><TAB><summary checksum><TAB>
# <epoch now>" (replacing an earlier one for that row), and cover replaces it
# with the binding. Whatever reads the index - cover-check, cover, bound, and
# the drain's presentation and acknowledgement - first finishes each
# reservation whose outcome was saved (bin/fm-wake-lib.sh
# fm_wake_coverage_resolve_locked): the first stored outcome after the
# recorded store tail with the same task and summary checksum binds the row.
# When a report reserves while another report on the same task with the same
# summary is still unconfirmed, a saved outcome could belong to either, so the
# two collide whenever they share any row or none, in either order: every
# reservation line of both records "-<summary checksum>" as its checksum.
# Neither is then finished by matching the store, each binds only through its
# own cover, and an interrupted one stays an uncertain report rather than a
# guess; the checksum kept behind the marker makes a third such report collide
# too, and a bare "-" left by an earlier version collides with every report on
# its task. Resolution also refuses to finish any (task, checksum) group whose
# lines carry more than one report's store tail and start time. A further
# report whose alerts an outcome under this grant already answers binds
# nothing but still saves an outcome, so cover-check --reserve writes its
# reservation on those answered rows (they read as answered whatever else the
# index holds), and the same-summary rule applies to it in either order.
# So a report interrupted after its save is finished once on replay and its
# alert reads as already reported, never reported twice; a reservation with
# no saved outcome stays and the drain shows the alert as an uncertain report
# to reconcile before acting again. cover-check refuses (exit 1) when the
# store cannot be read to finish a reservation.
# Actions before the report. bin/fm-lease-lib.sh fm_lease_guard runs
# acted TASK ACTION for the supervision branch before every steer, lifecycle
# control, cleanup or approval failover it takes on TASK: each queued row of
# the current grant recorded for TASK (in an unscoped grant with none, each
# row that names no task) gets the line "fm-wake-row-acted-v1<TAB><seq><TAB>
# <epoch><TAB><kind><TAB><key><TAB><payload><TAB><task><TAB><epoch now><TAB>
# <action>", replacing an earlier one for that row. A binding removes it. A
# turn interrupted after acting and before its report is therefore replayed
# with the alert shown as an uncertain report naming the action, never as an
# untouched wake that invites the same action again. With no grant it records
# nothing and succeeds; it fails only when it cannot write the index.
# bound prints "<seq><TAB><outcome seq>" for each granted, queued row already
# bound, so a host can count a replayed wake whose alerts were all reported
# before it began.
#
# Every mutation runs under the wake queue lock and requires the recorded
# owner's GENERATION, so a stale grant changes nothing; cover-check and cover
# compare only the generation, since they run in the branch's shell.
# Exit codes: 0 done, 1 stale grant or I/O failure, 2 usage, 3 rows already
# claimed by main (publish), 4 refused report binding.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

BRANCH_ROWS="$STATE/.branch-eligible-rows"
BRANCH_TASKS="$STATE/.branch-eligible-row-tasks"
BRANCH_OWNER="$STATE/.branch-eligible-owner"
ROW_OUTCOMES="$STATE/.wake-row-outcomes"
MAIN_ROWS="$STATE/.main-eligible-rows"
TASKS_VERSION=fm-branch-grant-tasks-v1
TMP=
TMP_TASKS=
LOCK_HELD=false

# shellcheck disable=SC2329 # Registered by the EXIT trap below.
cleanup() {
  local status=$?
  [ -z "$TMP" ] || rm -f -- "$TMP" 2>/dev/null || true
  [ -z "$TMP_TASKS" ] || rm -f -- "$TMP_TASKS" 2>/dev/null || true
  [ "$LOCK_HELD" = false ] || fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# fm-wake-lib.sh owns both the grant row-list shape and the owner-record read.
rows_valid() { fm_wake_grant_rows_valid "$1"; }

owner_matches() { # [<pid>] [<generation>]
  fm_wake_branch_owner_matches "$BRANCH_OWNER" "${1:-}" "${2:-}"
}

# The report path runs in the branch's own shell, whose sandbox may not be
# able to inspect the owner's process (the drain skips that check for the
# branch for the same reason), so binding checks only that the recorded owner
# is still this generation's. A replaced owner records another generation, and
# a dead owner's grant is reclaimed by main's drain, leaving no rows to bind.
owner_generation_is() { # <generation>
  local version generation
  [ -f "$BRANCH_OWNER" ] && [ ! -L "$BRANCH_OWNER" ] || return 1
  version=$(sed -n '1p' "$BRANCH_OWNER" 2>/dev/null) || return 1
  generation=$(sed -n '4p' "$BRANCH_OWNER" 2>/dev/null) || return 1
  [ "$version" = fm-branch-eligible-owner-v1 ] && [ "$generation" = "$1" ]
}

# A fresh grant value: 32 lowercase hex characters (128 bits) from
# /dev/urandom, so no two publications share one. Fails when it cannot be read.
grant_nonce() {
  local nonce
  nonce=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
  case "$nonce" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#nonce}" -eq 32 ] || return 1
  printf '%s\n' "$nonce"
}

# The row-task record's header carries a valid grant value (fourth field).
record_nonce_valid() {  # <row-tasks-file>
  fm_wake_branch_grant_nonce "$1" >/dev/null
}

task_ok() { case "$1" in ''|-|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

# The newest outcome-store sequence, read without the store lock: it is only a
# lower bound a covering outcome must exceed, so a torn read errs low.
store_last_seq() {
  local last
  last=$(tail -n 1 "$STATE/branch-outcomes.jsonl" 2>/dev/null | sed -n 's/^{"seq":\([0-9][0-9]*\),.*/\1/p')
  printf '%s\n' "${last:-0}"
}

# select_rows_locked <task> [<seq>...]: the cover-check rule in the header.
# Prints the chosen rows; exits 4 with the reason on stderr when refused.
# When SELECT_ANSWERED names a file, the rows this report targets that an
# outcome saved under this grant already answers are written there.
SELECT_ANSWERED=
select_rows_locked() {
  local task=$1
  shift
  rows_valid "$BRANCH_ROWS" || { echo "no live wake grant to report against" >&2; return 1; }
  [ -f "$BRANCH_TASKS" ] && [ ! -L "$BRANCH_TASKS" ] \
    || { echo "this wake grant has no row-task record, so no report can be bound to its rows" >&2; return 1; }
  awk -F '\t' -v rows="$BRANCH_ROWS" -v tasks="$BRANCH_TASKS" -v cover="$ROW_OUTCOMES" \
    -v version="$TASKS_VERSION" -v cover_version="$FM_WAKE_ROW_OUTCOMES_VERSION" \
    -v task="$task" -v named="$*" -v answered_file="$SELECT_ANSWERED" '
    function none() { if (answered_file != "") print nowrows > answered_file; print ""; exit 0 }
    function fold(i) {
      if (kind[i] == "heartbeat") return "heartbeat"
      if (kind[i] == "check") return kind[i] SUBSEP key[i] SUBSEP payload[i]
      return kind[i] SUBSEP key[i]
    }
    function refuse(msg) { print msg > "/dev/stderr"; failed = 1; exit 4 }
    BEGIN {
      while ((getline line < rows) > 0) granted[line] = 1
      if ((getline line < tasks) <= 0) { bad = 1 } else {
        n = split(line, h, "\t")
        if (n != 4 || h[1] != version || h[2] !~ /^[01]$/ || h[4] !~ /^[0-9a-f]+$/ || length(h[4]) != 32) bad = 1
        scoped = h[2]; floor = h[3]
      }
      while ((getline line < tasks) > 0) {
        n = split(line, f, "\t")
        if (n != 2 || f[1] !~ /^[0-9]+$/) bad = 1
        owner[f[1]] = f[2]
      }
      while ((getline line < cover) > 0) {
        n = split(line, f, "\t")
        if (n == 8 && f[1] == cover_version) bound[f[2] SUBSEP f[3] SUBSEP f[4] SUBSEP f[5] SUBSEP f[6]] = f[7]
      }
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in granted) {
      s = $2; queued[s] = 1; order[++count] = s
      epoch[s] = $1; kind[s] = $3; key[s] = $4; payload[s] = $5
      g = fold(s); group[s] = g
      if (!(g in rep) || s + 0 > rep[g] + 0) rep[g] = s
    }
    END {
      if (failed) exit 4
      if (bad) { print "the wake grant row-task record is malformed, so no report can be bound to its rows" > "/dev/stderr"; exit 1 }
      for (i = 1; i <= count; i++) if (!(order[i] in owner)) { print "the wake grant row-task record does not name row " order[i] > "/dev/stderr"; exit 1 }
      m = split(named, want, " ")
      if (m == 0) {
        # The presented rows (one per folded group), split into the reported task rows
        # and those that name no task, each listed for a refusal.
        mine = 0; free = 0; listing = ""
        for (i = 1; i <= count; i++) {
          r = order[i]; g = group[r]
          if (rep[g] != r) continue
          t = owner[r]
          listing = listing (listing == "" ? "" : ", ") "row " r " (" (t == "-" ? "no task" : t) ")"
          b = r SUBSEP epoch[r] SUBSEP kind[r] SUBSEP key[r] SUBSEP payload[r]
          if (t == task) {
            if (!(b in bound)) { mine++; minegroup = g }
            else if (bound[b] + 0 > floor + 0) { answerednow = 1; nowrows = nowrows (nowrows == "" ? "" : " ") r }
            else { answered = r; answeredby = bound[b] }
          } else if (t == "-" && !(b in bound)) { free++; freegroup = g }
        }
        if (mine == 1) pick[minegroup] = 1
        else if (mine > 1) refuse("report refused: this wake holds " mine " unreported alerts for " task " (" listing "); name the alert(s) this report answers with their row number(s)")
        else if (answered != "") refuse("report refused: row " answered " is already reported as outcome " answeredby "; acknowledge it instead of reporting again")
        else if (answerednow) none()
        else if (scoped == 1) refuse("report refused: this wake holds no alert for " task " (" listing ")")
        else if (free == 1) pick[freegroup] = 1
        else if (free > 1) refuse("report refused: this wake holds " free " alerts that name no task (" listing "); name the alert(s) this report answers with their row number(s)")
        else none()
      } else {
        for (j = 1; j <= m; j++) {
          if (want[j] !~ /^[0-9]+$/ || !(want[j] in queued)) refuse("report refused: row " want[j] " is not a queued alert this wake was granted")
          pick[group[want[j]]] = 1
        }
      }
      out = ""
      for (i = 1; i <= count; i++) {
        s = order[i]
        if (!(group[s] in pick)) continue
        if (owner[s] != task && (scoped == 1 || owner[s] != "-")) refuse("report refused: row " s " belongs to " (owner[s] == "-" ? "no task" : owner[s]) ", not " task "; a report answers only its own task\047s alerts")
        b = s SUBSEP epoch[s] SUBSEP kind[s] SUBSEP key[s] SUBSEP payload[s]
        if (b in bound) {
          if (bound[b] + 0 > floor + 0) { answerednow = 1; nowrows = nowrows (nowrows == "" ? "" : " ") s }
          else { answered = s; answeredby = bound[b] }
          continue
        }
        out = out (out == "" ? "" : " ") s
      }
      if (out == "" && answered == "" && answerednow) none()
      if (out == "") refuse("report refused: row " answered " is already reported as outcome " answeredby "; acknowledge it instead of reporting again")
      print out
    }
  ' "$FM_WAKE_QUEUE"
}

case "${1:-}" in
  activate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    case "$pid" in ''|*[!0-9]*|1) exit 2 ;; esac
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    identity=$(fm_pid_identity "$pid" 2>/dev/null) || exit 1
    [ -n "$identity" ] || exit 1
    TMP=$(mktemp "$STATE/.branch-eligible-owner.tmp.XXXXXX") || exit 1
    printf '%s\n%s\n%s\n%s\n' fm-branch-eligible-owner-v1 "$pid" "$identity" "$generation" > "$TMP" || exit 1
    chmod 0600 "$TMP" || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    [ "$(fm_pid_identity "$pid" 2>/dev/null || true)" = "$identity" ] || exit 1
    rm -f -- "$BRANCH_ROWS" "$BRANCH_TASKS" || exit 1
    _fm_atomic_replace "$TMP" "$BRANCH_OWNER" || exit 1
    TMP=
    ;;
  publish)
    generation=${2:-}
    [ "$#" -gt 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    shift 2
    scoped=1
    if [ "${1:-}" = --unscoped ]; then
      scoped=0
      shift
      [ "$#" -gt 0 ] || exit 2
    fi
    TMP=$(mktemp "$STATE/.branch-eligible-rows.tmp.XXXXXX") || exit 1
    TMP_TASKS=$(mktemp "$STATE/.branch-eligible-row-tasks.tmp.XXXXXX") || exit 1
    pairs=
    for row in "$@"; do
      seq=${row%%=*}
      row_task=-
      [ "$seq" = "$row" ] || row_task=${row#*=}
      [ "$row_task" = - ] || task_ok "$row_task" || exit 2
      [ "$row_task" != - ] || scoped=0
      printf '%s\n' "$seq" >> "$TMP" || exit 1
      pairs="$pairs$seq	$row_task
"
    done
    chmod 0600 "$TMP" || exit 1
    rows_valid "$TMP" || exit 2
    nonce=$(grant_nonce) || { echo "fm-wake-grant: could not read a fresh grant value from /dev/urandom; nothing was published" >&2; exit 1; }
    { printf '%s\t%s\t%s\t%s\n' "$TASKS_VERSION" "$scoped" "$(store_last_seq)" "$nonce"; printf '%s' "$pairs"; } > "$TMP_TASKS" || exit 1
    chmod 0600 "$TMP_TASKS" || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_matches '' "$generation" || exit 1
    replace=1
    if [ -e "$BRANCH_ROWS" ] || [ -L "$BRANCH_ROWS" ]; then
      rows_valid "$BRANCH_ROWS" && cmp -s "$TMP" "$BRANCH_ROWS" || exit 1
      replace=0
    fi
    awk -F '\t' -v requested="$TMP" -v main="$MAIN_ROWS" '
      BEGIN {
        while ((getline line < requested) > 0) wanted[line]=1
        while ((getline line < main) > 0) owned[line]=1
      }
      NF >= 5 && $2 ~ /^[0-9]+$/ && $2 in wanted { present[$2]=1 }
      END {
        for (seq in wanted) if (seq in owned) exit 3
        for (seq in wanted) if (!(seq in present)) exit 1
      }
    ' "$FM_WAKE_QUEUE"
    rc=$?
    [ "$rc" -eq 0 ] || exit "$rc"
    # A republished identical live grant keeps its row-task record, and so its
    # grant value and token, so an outcome saved under it still binds. Every
    # other publish - a new grant, one after a release or after its rows were
    # consumed, or over a record naming other rows or carrying no valid grant
    # value (left by an earlier version) - writes a fresh record with a fresh
    # value, so no acknowledgement printed under an earlier publication
    # matches it.
    if [ "$replace" -eq 1 ] || [ ! -f "$BRANCH_TASKS" ] || ! record_nonce_valid "$BRANCH_TASKS" \
      || [ "$(awk -F '\t' 'NR > 1 { print $1 }' "$BRANCH_TASKS" 2>/dev/null)" != "$(cat -- "$TMP")" ]; then
      _fm_atomic_replace "$TMP_TASKS" "$BRANCH_TASKS" || exit 1
      TMP_TASKS=
    fi
    if [ "$replace" -eq 1 ]; then
      _fm_atomic_replace "$TMP" "$BRANCH_ROWS" || exit 1
      TMP=
    fi
    ;;
  cover-check)
    generation=${2:-}
    task=${3:-}
    [ "$#" -ge 3 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    task_ok "$task" || exit 2
    shift 3
    reserve=
    if [ "${1:-}" = --reserve ]; then
      [ "$#" -ge 2 ] && [ -n "$2" ] || exit 2
      reserve=$(fm_wake_summary_sum "$2") || exit 1
      shift 2
    fi
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_generation_is "$generation" || { echo "report refused: the wake grant this report belongs to is no longer current" >&2; exit 1; }
    fm_wake_coverage_resolve_locked "$ROW_OUTCOMES" \
      || { echo "report refused: the outcome store could not be read to tell whether an earlier report on these alerts was saved" >&2; exit 1; }
    if [ -n "$reserve" ]; then
      TMP_TASKS=$(mktemp "$ROW_OUTCOMES.tmp.XXXXXX") || exit 1
      SELECT_ANSWERED=$TMP_TASKS
    fi
    chosen=$(select_rows_locked "$task" "$@") || exit "$?"
    if [ -n "$reserve" ]; then
      # The rows this report's reservation stands on: the rows it will bind,
      # or, for a further report whose alerts an outcome under this grant
      # already answers, those answered rows. The second kind binds nothing,
      # but it still saves an outcome a replay could mistake for another
      # report's, so it reserves too (bound rows read as answered whatever
      # else the index holds, and the line goes when its outcome is saved).
      anchor=$chosen
      [ -n "$anchor" ] || anchor=$(cat -- "$TMP_TASKS") || exit 1
      rm -f -- "$TMP_TASKS"
      TMP_TASKS=
      # Another unfinished report on this task with the same summary could
      # not be told apart from this one by its saved outcome. Any such
      # reservation collides, on any row, inside this report's rows or
      # outside them, whichever reserved first: equal, subset, superset and
      # partial overlaps alike. Every line of both is then marked
      # "-<checksum>", so neither is finished by matching the store; each
      # binds only through its own cover or stays an uncertain report. The
      # checksum stays behind the marker so a third report with the same
      # summary collides too. A bare "-" (written before the checksum was
      # kept) names no summary, so it collides with every report on its task.
      if [ -f "$ROW_OUTCOMES" ] && awk -F '\t' -v resv="$FM_WAKE_ROW_RESERVE_VERSION" -v task="$task" -v sum="$reserve" '
          $1 == resv && NF == 10 && $8 == task && ($9 == sum || $9 == "-" sum || $9 == "-") { found = 1 }
          END { exit !found }
        ' "$ROW_OUTCOMES"; then
        alike=$reserve
        reserve=-$reserve
      else
        alike=
      fi
      if [ -n "$anchor" ] || [ -n "$alike" ]; then
        TMP=$(mktemp "$ROW_OUTCOMES.tmp.XXXXXX") || exit 1
        { [ ! -f "$ROW_OUTCOMES" ] || awk -F '\t' -v OFS='\t' -v chosen="$anchor" -v resv="$FM_WAKE_ROW_RESERVE_VERSION" -v task="$task" -v alike="$alike" '
            BEGIN { n = split(chosen, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
            $1 == resv && ($2 in want) { next }
            alike != "" && $1 == resv && NF == 10 && $8 == task && $9 == alike { $9 = "-" alike }
            { print }
          ' "$ROW_OUTCOMES"; } > "$TMP" || exit 1
        [ -z "$anchor" ] || awk -F '\t' -v chosen="$anchor" -v floor="$(store_last_seq)" -v task="$task" -v sum="$reserve" \
          -v now="$(date +%s)" -v version="$FM_WAKE_ROW_RESERVE_VERSION" '
          BEGIN { n = split(chosen, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
          NF >= 5 && ($2 in want) { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", version, $2, $1, $3, $4, $5, floor, task, sum, now }
        ' "$FM_WAKE_QUEUE" >> "$TMP" || exit 1
        chmod 0600 "$TMP" || exit 1
        _fm_atomic_replace "$TMP" "$ROW_OUTCOMES" || exit 1
        TMP=
      fi
    fi
    printf '%s\n' "$chosen"
    ;;
  cover)
    generation=${2:-}
    outcome=${3:-}
    task=${4:-}
    [ "$#" -ge 5 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    case "$outcome" in ''|0|*[!0-9]*) exit 2 ;; esac
    task_ok "$task" || exit 2
    shift 4
    # The outcome store has its own lock, so it is read before the queue lock.
    stored_task=$("$SCRIPT_DIR/fm-branch-outcome.sh" lookup --seqs "$outcome" 2>/dev/null | jq -r '.task' 2>/dev/null) || stored_task=
    [ "$stored_task" = "$task" ] \
      || { echo "report refused: outcome $outcome is not a saved outcome for $task" >&2; exit 4; }
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_generation_is "$generation" || { echo "report refused: the wake grant this report belongs to is no longer current" >&2; exit 1; }
    floor=$(awk -F '\t' -v version="$TASKS_VERSION" 'NR == 1 && $1 == version && $3 ~ /^[0-9]+$/ { print $3 }' "$BRANCH_TASKS" 2>/dev/null)
    [ -n "$floor" ] && [ "$outcome" -gt "$floor" ] \
      || { echo "report refused: outcome $outcome was saved before this wake was granted" >&2; exit 4; }
    # A drain may already have finished this report's reservation, binding
    # these rows to this same outcome; the selection then chooses none.
    fm_wake_coverage_resolve_locked "$ROW_OUTCOMES" || true
    chosen=$(select_rows_locked "$task" "$@") || exit "$?"
    TMP=$(mktemp "$ROW_OUTCOMES.tmp.XXXXXX") || exit 1
    { [ ! -f "$ROW_OUTCOMES" ] || awk -F '\t' -v chosen="$chosen" -v resv="$FM_WAKE_ROW_RESERVE_VERSION" -v actv="$FM_WAKE_ROW_ACTED_VERSION" '
        BEGIN { n = split(chosen, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
        !(($1 == resv || $1 == actv) && ($2 in want)) { print }
      ' "$ROW_OUTCOMES"; } > "$TMP" || exit 1
    awk -F '\t' -v chosen="$chosen" -v outcome="$outcome" -v task="$task" -v version="$FM_WAKE_ROW_OUTCOMES_VERSION" '
      BEGIN { n = split(chosen, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
      NF >= 5 && ($2 in want) { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", version, $2, $1, $3, $4, $5, outcome, task }
    ' "$FM_WAKE_QUEUE" >> "$TMP" || exit 1
    chmod 0600 "$TMP" || exit 1
    _fm_atomic_replace "$TMP" "$ROW_OUTCOMES" || exit 1
    TMP=
    fm_wake_coverage_prune_locked "$ROW_OUTCOMES" || exit 1
    printf '%s\n' "$chosen"
    ;;
  bound)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_generation_is "$generation" || exit 1
    rows_valid "$BRANCH_ROWS" || exit 1
    fm_wake_coverage_resolve_locked "$ROW_OUTCOMES" || true
    fm_wake_coverage_state_locked "$BRANCH_ROWS" "$ROW_OUTCOMES" | awk -F '\t' '$2 == "outcome" { print $1 "\t" $3 }'
    ;;
  acted)
    task=${2:-}
    action=${3:-}
    [ "$#" -eq 3 ] || exit 2
    task_ok "$task" || exit 2
    action=$(printf '%s' "$action" | tr '\t\r\n' '   ')
    [ -n "$action" ] || exit 2
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    rows_valid "$BRANCH_ROWS" && [ -f "$BRANCH_TASKS" ] && [ ! -L "$BRANCH_TASKS" ] || {
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"; LOCK_HELD=false; exit 0; }
    TMP=$(mktemp "$ROW_OUTCOMES.tmp.XXXXXX") || exit 1
    TMP_TASKS=$(mktemp "$ROW_OUTCOMES.tmp.XXXXXX") || exit 1
    awk -F '\t' -v rows="$BRANCH_ROWS" -v tasks="$BRANCH_TASKS" -v version="$TASKS_VERSION" -v task="$task" \
      -v now="$(date +%s)" -v action="$action" -v actv="$FM_WAKE_ROW_ACTED_VERSION" '
      BEGIN {
        while ((getline line < rows) > 0) granted[line] = 1
        if ((getline line < tasks) > 0) { split(line, h, "\t"); scoped = (h[1] == version ? h[2] : 1) }
        while ((getline line < tasks) > 0) { split(line, f, "\t"); owner[f[1]] = f[2] }
      }
      NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in granted) {
        if (owner[$2] == task) mine[++m] = $0
        else if (owner[$2] == "-" && scoped == 0) free[++n] = $0
      }
      END {
        if (m == 0) for (i = 1; i <= n; i++) mine[++m] = free[i]
        for (i = 1; i <= m; i++) {
          split(mine[i], q, "\t")
          printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", actv, q[2], q[1], q[3], q[4], q[5], task, now, action
        }
      }
    ' "$FM_WAKE_QUEUE" > "$TMP_TASKS" || exit 1
    if [ -s "$TMP_TASKS" ]; then
      { [ ! -f "$ROW_OUTCOMES" ] || awk -F '\t' -v marks="$TMP_TASKS" -v actv="$FM_WAKE_ROW_ACTED_VERSION" '
          BEGIN { while ((getline line < marks) > 0) { split(line, f, "\t"); want[f[2]] = 1 } }
          !($1 == actv && ($2 in want)) { print }
        ' "$ROW_OUTCOMES"; cat -- "$TMP_TASKS"; } > "$TMP" || exit 1
      chmod 0600 "$TMP" || exit 1
      _fm_atomic_replace "$TMP" "$ROW_OUTCOMES" || exit 1
      TMP=
    fi
    ;;
  release)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_matches '' "$generation" || exit 1
    rm -f -- "$BRANCH_ROWS" "$BRANCH_TASKS" || exit 1
    ;;
  deactivate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_matches "$pid" "$generation" || exit 1
    rm -f -- "$BRANCH_ROWS" "$BRANCH_TASKS" "$BRANCH_OWNER" || exit 1
    ;;
  *)
    sed -n '/^# Usage:/,/^# *$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
esac

fm_lock_release "$FM_WAKE_QUEUE_LOCK"
LOCK_HELD=false
exit 0
