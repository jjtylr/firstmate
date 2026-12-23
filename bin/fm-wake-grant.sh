#!/usr/bin/env bash
# fm-wake-grant.sh - the supervision branch's wake-row grant, and the
# append-only report index that ties each saved report to the exact granted
# alerts it answers, by the report's own id
# (docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract).
#
# Usage:
#   fm-wake-grant.sh activate PID GENERATION
#   fm-wake-grant.sh publish GENERATION [--unscoped] SEQUENCE[=TASK]...
#   fm-wake-grant.sh token GENERATION
#   fm-wake-grant.sh reserve --grant TOKEN --task TASK --actor ACTOR --launch LAUNCH [SEQUENCE...]
#   fm-wake-grant.sh save ID --actor ACTOR --launch LAUNCH -- APPEND-ARGUMENTS...
#   fm-wake-grant.sh cover ID --actor ACTOR --launch LAUNCH
#   fm-wake-grant.sh bound GENERATION
#   fm-wake-grant.sh acted TASK ACTION
#   fm-wake-grant.sh release GENERATION
#   fm-wake-grant.sh deactivate PID GENERATION
#
# Grant. publish writes the granted sequences to $STATE/.branch-eligible-rows
# (one per line, the format every version reads) and, beside it, the row-task
# record $STATE/.branch-eligible-row-tasks: a header line
# "fm-branch-grant-tasks-v1<TAB><scoped 0|1><TAB><grant value>" and one
# "<seq><TAB><task or -><TAB><row checksum>" line per row, the checksum naming
# the whole queue row as it was granted (bin/fm-wake-lib.sh
# fm_wake_report_row_sum). The grant value is 32 lowercase hex characters from
# /dev/urandom, fresh for every record publish writes (publish writes nothing
# and exits 1 when it cannot read one). TASK is the task the dispatch owner
# (.pi/extensions/lib/fm-branch-dispatch.ts) resolved the row to; a row with
# none (heartbeat, check) is "-". A grant is scoped unless --unscoped is given
# or a row names no task. Publishing the identical live grant again (the same
# rows, and the same scope, task and row checksum for every row) keeps the
# record, its value and its token; every other publish over the same live
# rows - another task mapping, scope or row content - writes a new record with
# a new value (superseding reservations under the old token, see "Retiring")
# and exits 0, and a publish over a live grant of other rows changes nothing
# and exits 1. token prints the live grant token, "<owner generation>.<grant
# value>.<cksum of the row-task record>" (bin/fm-wake-lib.sh
# fm_wake_branch_grant_token_locked); a record with no valid value has none.
# The report surfaces record the token their turn was granted under.
#
# Report index. $STATE/.wake-report-index is append-only: one record per line,
# each "fm-wake-report-v1<TAB><kind><TAB>...", written only under the wake
# queue lock with one append per line (bin/fm-wake-lib.sh
# fm_wake_report_index_append_locked, the one writer), and never rewritten,
# truncated or removed; compacting it is a later change of its own. Kinds:
#   reserve <id> <token> <task> <actor> <launch> <epoch> <rows>
#       written before anything is saved. <id> is 32 lowercase hex characters
#       from /dev/urandom, minted here and never reused. <rows> is
#       "<seq>:<row checksum>:<task now>" joined by ",": the row's sequence,
#       the checksum of the whole queue row, and the task the live record
#       mapped it to at reserve; or "-" for a report that answers no alert (a
#       further report in the same wake, or a fleet follow-up).
#   saved <id> <outcome seq>
#       the report's outcome was saved while its reservation was live.
#   cover <id> <outcome seq> <seq>:<row checksum>
#       that report was the first found to answer that row; a record only,
#       never an answer by itself (see "The rule").
#   retired <id> <reason> <epoch>
#   superseded <id> <new token> <epoch>
#       the report's grant ended (reason activated, released, deactivated,
#       republished or reclaimed) or was replaced by the grant <new token>
#       before the report saved anything (see "Retiring" below).
#   late <id> <outcome seq>
#       the report's outcome was found in the store only after its grant
#       ended; it stays in the store and answers no alert.
#   acted <token> <task> <seq>:<row checksum> <epoch> <action>
#       the branch started ACTION on TASK while that row was granted under
#       <token> and no report answered it yet (see "Actions" below).
#   consumed <id> <live token> <reservation token> <seq>:<row checksum> <epoch>
#       a branch acknowledgement under <live token> consumed that row, answered
#       by report <id> reserved under <reservation token> (the two differ on a
#       replay under a later grant).
# A report's outcome row carries its id as the tag "[report=<id>]" at the end
# of its wake text (bin/fm-branch-outcome.sh append --report); the tag is the
# only way anything finds a report's saved outcome
# (bin/fm-wake-lib.sh fm_wake_report_outcome).
#
# The rule. A queued row is answered by report R only when, at the moment of
# the check: (a) the outcome store itself holds a row tagged with R, at the
# outcome sequence R's saved line names, for R's reserved task; (b) R's first
# saved line stands before any retired, superseded or late line for R; (c) R's
# reserve line names this row's sequence and its whole-row checksum as queued
# now, and a reserved task equal to the row's task in the live record now. One
# function decides it for every reader (bin/fm-wake-lib.sh
# fm_wake_report_answered_locked): the branch acknowledgement, the report ids
# its drain prints, the drain's REPORTED lines, the finisher's cover lines,
# cover, bound, and reserve's replay test. With no live grant no row is
# answered. A branch acknowledgement also needs (d): it names the live token
# at both of its lock phases and the row is in that live grant now. Every
# operation fails closed: one that blocks past its wait, cannot read or parse
# its records, or finds them missing or stale binds and consumes nothing.
#
# reserve requires TOKEN to be the live token, then chooses the rows one
# report on TASK answers: with SEQUENCEs those rows, else TASK's only presented
# row with no report yet, else, in an unscoped grant, the only presented row
# that names no task and has none. Each chosen row widens to the granted rows
# the drain's presentation folds into it (same kind and key; a check row also
# needs the same payload), because one acknowledgement consumes them together.
# A row already answered (as the rule reads it) by a report reserved under
# this same token is left out, and when every chosen row is, the report
# answers no alert ("-") but still saves. It refuses (exit 4, reason on
# stderr) a row not granted and queued, a row whose whole content is not the
# content the grant recorded, a row the grant records for another task (an
# unscoped grant only lets a report answer rows that name no task, such as its
# heartbeat), rows answered by a report reserved under another token (a
# replayed wake: acknowledge instead), or no single row to choose; and (exit
# 1) a minted id already present in the index, a record it cannot read, or an
# index it cannot write. It prints "<id> <seq>..." on one line.
# save takes the grant lock (the wake queue lock) with a bounded wait
# (SAVE_LOCK_TIMEOUT below) and holds it across its live check, the store
# append and the saved line, so no grant can end between them; the store's
# own lock is taken inside it, never the reverse. It refuses (exit 1, nothing
# saved) unless ID has exactly one reserve line, no saved, late, retired or
# superseded line, was made under the live token, and names ACTOR and LAUNCH;
# the append arguments' --task must be the reserved task. It then runs
# bin/fm-branch-outcome.sh append APPEND-ARGUMENTS --report ID and records
# "saved", and prints the outcome seq. When the saved line cannot be written
# it prints the seq and exits 1 (the next reader under a live grant records
# it, or "late" once the grant has ended).
# cover requires ID's reservation to name ACTOR and LAUNCH and to have a saved
# line whose outcome carries the tag for ID and the reserved task (else exit
# 4), and prints the granted rows the rule answers with ID.
# bound prints "<seq><TAB><outcome seq><TAB><id>" for each granted, queued row
# the rule answers.
#
# Replay. A report can stop between any two of its steps (reserve, the store
# append, the saved line). One finisher (bin/fm-wake-lib.sh
# fm_wake_report_finish_locked) runs first, under the queue lock, in every
# reader - reserve, save, cover, bound, and the drain's presentation and
# branch acknowledgement - and in every path that ends or replaces a grant
# (activate, publish of a new record, release, deactivate, and main's reclaim
# of a dead owner's grant), before the grant files change. It records "saved"
# for a reservation under the live token whose tagged outcome the store holds,
# "late" for one whose grant ended first, and a cover line for each row the
# rule answers. So whichever runs first after an interruption finishes the
# binding once, by the report's id alone; nothing is ever matched by summary,
# store position or time. A report saved while its grant was live keeps that
# link when the grant ends, so the next turn's drain shows its alert as
# REPORTED under a new grant (while its content and task are unchanged) and
# prints the report's id on its acknowledgement. A row a reservation named, or
# one with an acted line, that the rule does not answer is shown as UNCERTAIN
# REPORT and stays queued until a report answers it.
# Retiring. Reservation records are never rewritten. Every path that ends or
# replaces a grant - activate, release, deactivate, a publish that writes a new
# record, and main's reclaim of a dead owner's grant - first finishes its
# reports as above, then gives each reservation still open under the ending
# token (no saved, late, retired or superseded line) its saved line when the
# store already holds its tagged outcome, else a "retired" line, or a
# "superseded" line naming the new token when a publish replaces the record;
# when the store cannot be read the closing line is still written and the
# grant still ends. A tagged outcome found after that is "late" and never
# answers anything, so its alert stays queued and the drain shows it as an
# UNCERTAIN REPORT. Two reports on one row under one grant are two ids;
# neither ends the other.
# Other removers. Every path that removes a queued row other than an
# acknowledgement - task cleanup, main's repair of unusable rows and mail's
# rollback - keeps each row bin/fm-wake-lib.sh fm_wake_report_keep_rows_locked
# prints: a row a reserve or acted line names, unless a reservation naming it
# is saved (before any retired, superseded or late line) and its tagged
# outcome is in the store. When that check cannot read its records nothing is
# removed. Ending or replacing a grant removes grant files only, never a
# queued row or an index line.
# Actions. bin/fm-lease-lib.sh fm_lease_guard runs acted TASK ACTION for the
# supervision branch before every steer, lifecycle control, cleanup or
# approval failover it takes on TASK: each granted, queued row the row-task
# record names for TASK (in an unscoped grant with none, each row that names
# no task) gets an acted line under the live token. With no live grant it
# records nothing and succeeds; it fails only when it cannot write the index,
# and the guard then refuses the action.
# A branch acknowledgement (bin/fm-wake-drain.sh) consumes only granted rows
# the rule answers with a report id it names.
#
# Grant mutations run under the wake queue lock and require the recorded
# owner's GENERATION, so a stale grant changes nothing. Exit codes: 0 done,
# 1 stale grant or I/O failure, 2 usage, 3 rows already claimed by main
# (publish), 4 refused report binding.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

BRANCH_ROWS="$STATE/.branch-eligible-rows"
# How long save waits for the grant lock before saving nothing (whole
# seconds; FM_WAKE_REPORT_SAVE_LOCK_TIMEOUT overrides, default 30).
SAVE_LOCK_TIMEOUT=${FM_WAKE_REPORT_SAVE_LOCK_TIMEOUT:-30}
case "$SAVE_LOCK_TIMEOUT" in ''|*[!0-9]*|0) SAVE_LOCK_TIMEOUT=30 ;; esac
BRANCH_TASKS="$STATE/.branch-eligible-row-tasks"
BRANCH_OWNER="$STATE/.branch-eligible-owner"
REPORT_INDEX="$STATE/.wake-report-index"
OUTCOME_STORE="$STATE/branch-outcomes.jsonl"
MAIN_ROWS="$STATE/.main-eligible-rows"
TASKS_VERSION=fm-branch-grant-tasks-v1
IV=$FM_WAKE_REPORT_INDEX_VERSION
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

lock() { fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1; LOCK_HELD=true; }
unlock() { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; LOCK_HELD=false; }

# fm-wake-lib.sh owns both the grant row-list shape and the owner-record read.
rows_valid() { fm_wake_grant_rows_valid "$1"; }

owner_matches() { # [<pid>] [<generation>]
  fm_wake_branch_owner_matches "$BRANCH_OWNER" "${1:-}" "${2:-}"
}

# The report path runs in the branch's own shell, whose sandbox may not be
# able to inspect the owner's process (the drain skips that check for the
# branch for the same reason), so reading the token checks only that the
# recorded owner is still this generation's.
owner_generation_is() { # <generation>
  local version generation
  [ -f "$BRANCH_OWNER" ] && [ ! -L "$BRANCH_OWNER" ] || return 1
  version=$(sed -n '1p' "$BRANCH_OWNER" 2>/dev/null) || return 1
  generation=$(sed -n '4p' "$BRANCH_OWNER" 2>/dev/null) || return 1
  [ "$version" = fm-branch-eligible-owner-v1 ] && [ "$generation" = "$1" ]
}

live_token() { fm_wake_branch_grant_token_locked "$BRANCH_TASKS" "$BRANCH_OWNER"; }

# A fresh 32-character lowercase hex value from /dev/urandom (a grant value or
# a report id), never reused. Fails when it cannot be read.
# A row-task record with its grant value left out: the header's version and
# scope, then every row line, byte for byte (publish compares two of these).
record_without_value() {  # <record>
  awk -F '\t' 'NR == 1 { printf "%s\t%s\n", $1, $2; next } { print }' "$1" 2>/dev/null
}

fresh_value() {
  local value source=/dev/urandom
  # Tests only: FM_WAKE_REPORT_ID_SOURCE stands in for /dev/urandom.
  [ "${FM_TEST_MODE:-}" != 1 ] || [ -z "${FM_WAKE_REPORT_ID_SOURCE:-}" ] || source=$FM_WAKE_REPORT_ID_SOURCE
  value=$(od -An -N16 -tx1 "$source" 2>/dev/null | tr -d ' \n') || return 1
  fm_wake_report_id_valid "$value" || return 1
  printf '%s\n' "$value"
}

task_ok() { case "$1" in ''|-|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
label_ok() { case "$1" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac; }
token_ok() { case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

# Append one record to the index (callers hold the queue lock).
index_append() {  # <field>...
  fm_wake_report_index_append_locked "$REPORT_INDEX" "$@"
}

# Finish every interrupted report by its id (header "Replay"); callers hold
# the queue lock. Non-zero when the store or index could not be read.
finish_reports() {
  local live
  live=$(live_token 2>/dev/null) || live=
  fm_wake_report_finish_locked "$REPORT_INDEX" "$OUTCOME_STORE" "$live" "${live:+$BRANCH_TASKS}"
}

# The shared check (bin/fm-wake-lib.sh fm_wake_report_answered_locked) against
# the live grant's record; with no live grant nothing is answered.
answered() {  # [<ids|-> [<rows-file|-> [<cutoff>]]]
  local live
  live=$(live_token 2>/dev/null) || live=
  [ -n "$live" ] || return 0
  fm_wake_report_answered_locked "$REPORT_INDEX" "$OUTCOME_STORE" "$BRANCH_TASKS" "$@"
}

# The paths that end or replace a grant finish its reports first, while its
# token is still live, so a save that landed while its reservation was live is
# recorded as saved; one that cannot be finished leaves its alert queued and
# shown as an uncertain report, and never blocks the grant from ending. Each
# reservation still open under the ending token is then retired or superseded
# (header "Retiring"). Nothing is pruned: the index is append-only.
finish_before_grant_ends() {  # retired <reason> | superseded <new-token>
  local ending
  ending=$(live_token 2>/dev/null) || ending=
  finish_reports \
    || echo "fm-wake-grant: an interrupted report could not be finished before its grant ended; its alert stays queued and is shown as an uncertain report" >&2
  fm_wake_report_retire_locked "$REPORT_INDEX" "$OUTCOME_STORE" "$ending" "$1" "$2" \
    || echo "fm-wake-grant: an open report could not be retired as its grant ended; a save under it still finds its grant ended and binds nothing" >&2
}

# The reserve record for <id>, as "<token>\t<task>\t<actor>\t<launch>\t<rows>",
# then "\t<saved outcome seq or ->\t<retired|superseded or ->\t<late outcome
# seq or ->".
reservation_of() {  # <id>
  [ -f "$REPORT_INDEX" ] || return 1
  awk -F '\t' -v v="$IV" -v id="$1" '
    $1 == v && $3 == id && $2 == "reserve" && NF == 9 && !have { r = $4 "\t" $5 "\t" $6 "\t" $7 "\t" $9; have = 1 }
    $1 == v && $3 == id && $2 == "saved" && NF == 4 && saved == "" { saved = $4 }
    $1 == v && $3 == id && ($2 == "retired" || $2 == "superseded") && NF == 5 && ended == "" { ended = $2 }
    $1 == v && $3 == id && $2 == "late" && NF == 4 && late == "" { late = $4 }
    END { if (!have) exit 1; print r "\t" (saved == "" ? "-" : saved) "\t" (ended == "" ? "-" : ended) "\t" (late == "" ? "-" : late) }
  ' "$REPORT_INDEX"
}

# select_rows_locked <task> <live-token> [<seq>...]: the reserve rule in the
# header. Prints the chosen rows as "<seq>:<row checksum>:<task now>" (space
# separated; empty when the report answers no alert); exits 4 with the reason
# on stderr when refused, 1 when a record cannot be read.
select_rows_locked() {
  local task=$1 live=$2 sums recrows answers
  shift 2
  rows_valid "$BRANCH_ROWS" || { echo "report refused: no live wake grant to report against" >&2; return 1; }
  recrows=$(fm_wake_branch_grant_record_rows "$BRANCH_TASKS") \
    || { echo "report refused: this wake grant's row-task record is missing or malformed, so no report can be bound to its rows" >&2; return 1; }
  sums=$(fm_wake_report_row_sums_locked "$(cat -- "$BRANCH_ROWS")") \
    || { echo "report refused: the wake queue could not be read" >&2; return 1; }
  # Which granted rows a saved report already answers, and under which token
  # it was reserved: the shared check, never a private match.
  answers=$(answered - "$BRANCH_ROWS") \
    || { echo "report refused: the outcome store or report index could not be read, so nothing was reserved" >&2; return 1; }
  FM_REPORT_SUMS=$sums FM_REPORT_RECORD=$recrows FM_REPORT_ANSWERS=$answers awk -F '\t' -v rows="$BRANCH_ROWS" -v index_file="$REPORT_INDEX" \
    -v version="$TASKS_VERSION" -v iv="$IV" -v live="$live" -v task="$task" -v named="$*" -v tasks="$BRANCH_TASKS" '
    function fold(i) {
      if (kind[i] == "heartbeat") return "heartbeat"
      if (kind[i] == "check") return kind[i] SUBSEP key[i] SUBSEP payload[i]
      return kind[i] SUBSEP key[i]
    }
    function refuse(msg) { print msg > "/dev/stderr"; failed = 1; exit 4 }
    function none() { print ""; done = 1; exit 0 }
    # "now": answered by a report reserved under this grant; "old": by one
    # reserved under another (the wake is a replay); "": not answered.
    function answered_by(s) {
      if (!(s in ansid)) return ""
      return (rtoken[ansid[s]] == live) ? "now" : "old"
    }
    BEGIN {
      while ((getline line < rows) > 0) granted[line] = 1
      n = split(ENVIRON["FM_REPORT_SUMS"], sl, "\n"); for (i = 1; i <= n; i++) { split(sl[i], p, "\t"); if (p[1] != "") sum[p[1]] = p[2] }
      n = split(ENVIRON["FM_REPORT_RECORD"], rl, "\n"); for (i = 1; i <= n; i++) { split(rl[i], p, "\t"); if (p[1] != "") { owner[p[1]] = p[2]; rsum[p[1]] = p[3] } }
      n = split(ENVIRON["FM_REPORT_ANSWERS"], al, "\n"); for (i = 1; i <= n; i++) { split(al[i], p, "\t"); if (p[1] != "") { ansid[p[1]] = p[4]; ansseq[p[1]] = p[3] } }
      if ((getline line < tasks) > 0) { split(line, h, "\t"); scoped = h[2] }
      while ((getline line < index_file) > 0) {
        n = split(line, f, "\t")
        if (f[1] == iv && f[2] == "reserve" && n == 9 && !(f[3] in rtoken)) rtoken[f[3]] = f[4]
      }
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in granted) {
      s = $2; queued[s] = 1; order[++count] = s
      kind[s] = $3; key[s] = $4; payload[s] = $5
      g = fold(s); group[s] = g
      if (!(g in rep) || s + 0 > rep[g] + 0) rep[g] = s
    }
    END {
      if (failed || done) exit (failed ? 4 : 0)
      for (i = 1; i <= count; i++) if (!(order[i] in owner)) { print "report refused: the wake grant row-task record does not name row " order[i] > "/dev/stderr"; exit 1 }
      m = split(named, want, " ")
      if (m == 0) {
        mine = 0; free = 0; listing = ""
        for (i = 1; i <= count; i++) {
          r = order[i]; g = group[r]
          if (rep[g] != r) continue
          t = owner[r]
          listing = listing (listing == "" ? "" : ", ") "row " r " (" (t == "-" ? "no task" : t) ")"
          a = answered_by(r)
          if (t == task) {
            if (a == "") { mine++; minegroup = g }
            else if (a == "now") answerednow = 1
            else { answered = r; answeredby = ansseq[r] }
          } else if (t == "-" && a == "") { free++; freegroup = g }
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
        a = answered_by(s)
        if (a == "now") { answerednow = 1; continue }
        if (a == "old") { answered = s; answeredby = ansseq[s]; continue }
        if (!(s in sum)) { print "report refused: row " s " could not be read whole" > "/dev/stderr"; exit 1 }
        if (sum[s] != rsum[s]) refuse("report refused: row " s " is not the alert this wake was granted (its content changed since), so it was not reserved")
        out = out (out == "" ? "" : " ") s ":" sum[s] ":" owner[s]
      }
      if (out == "" && answered != "") refuse("report refused: row " answered " is already reported as outcome " answeredby "; acknowledge it instead of reporting again")
      print out
    }
  ' "$FM_WAKE_QUEUE"
}

# Parse "--actor A --launch L" for save and cover into ACTOR and LAUNCH;
# leaves the rest in REST_ARGS.
parse_actor_launch() {
  ACTOR=
  LAUNCH=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --actor) ACTOR=${2:-}; shift 2 || exit 2 ;;
      --launch) LAUNCH=${2:-}; shift 2 || exit 2 ;;
      --) shift; break ;;
      *) exit 2 ;;
    esac
  done
  label_ok "$ACTOR" && label_ok "$LAUNCH" || exit 2
  REST_ARGS=("$@")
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
    lock
    [ "$(fm_pid_identity "$pid" 2>/dev/null || true)" = "$identity" ] || exit 1
    finish_before_grant_ends retired activated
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
    nonce=$(fresh_value) || { echo "fm-wake-grant: could not read a fresh grant value from /dev/urandom; nothing was published" >&2; exit 1; }
    lock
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
    # Each row line records the whole row's checksum as granted, so a report
    # can only reserve, and the shared check only answer, the alert this
    # grant was given; a different alert reusing a sequence also makes a new
    # record and so a new token.
    sums=$(fm_wake_report_row_sums_locked "$(cat -- "$TMP")") || exit 1
    {
      printf '%s\t%s\t%s\n' "$TASKS_VERSION" "$scoped" "$nonce"
      printf '%s' "$pairs" | while IFS=$'\t' read -r seq row_task; do
        [ -n "$seq" ] || continue
        row_sum=$(printf '%s\n' "$sums" | awk -F '\t' -v s="$seq" '$1 == s { print $2; exit }')
        [ -n "$row_sum" ] || exit 1
        printf '%s\t%s\t%s\n' "$seq" "$row_task" "$row_sum"
      done
    } > "$TMP_TASKS" || exit 1
    chmod 0600 "$TMP_TASKS" || exit 1
    # A republished identical live grant keeps its row-task record, and so its
    # grant value and token: identical means the same rows file and a live
    # record whose version, scope and every "<seq><TAB><task><TAB><row
    # checksum>" line are byte for byte the candidate's. Every other publish - a new grant, one after a
    # release or after its rows were consumed, one with another task mapping
    # or scope, or over a record carrying no valid grant value - writes a
    # fresh record with a fresh value, so nothing reserved or printed under an
    # earlier publication matches it.
    if [ "$replace" -eq 1 ] || [ ! -f "$BRANCH_TASKS" ] || ! fm_wake_branch_grant_nonce "$BRANCH_TASKS" >/dev/null \
      || ! cmp -s <(record_without_value "$BRANCH_TASKS") <(record_without_value "$TMP_TASKS"); then
      new_token=$(fm_wake_branch_grant_token_locked "$TMP_TASKS" "$BRANCH_OWNER") || new_token=
      if [ -n "$new_token" ]; then finish_before_grant_ends superseded "$new_token"; else finish_before_grant_ends retired republished; fi
      _fm_atomic_replace "$TMP_TASKS" "$BRANCH_TASKS" || exit 1
      TMP_TASKS=
    fi
    if [ "$replace" -eq 1 ]; then
      _fm_atomic_replace "$TMP" "$BRANCH_ROWS" || exit 1
      TMP=
    fi
    ;;
  token)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    lock
    owner_generation_is "$generation" || exit 1
    live_token || exit 1
    ;;
  reserve)
    shift
    token='' task='' ACTOR='' LAUNCH=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --grant) token=${2:-}; shift 2 || exit 2 ;;
        --task) task=${2:-}; shift 2 || exit 2 ;;
        --actor) ACTOR=${2:-}; shift 2 || exit 2 ;;
        --launch) LAUNCH=${2:-}; shift 2 || exit 2 ;;
        --*) exit 2 ;;
        *) break ;;
      esac
    done
    token_ok "$token" && task_ok "$task" && label_ok "$ACTOR" && label_ok "$LAUNCH" || exit 2
    for seq in "$@"; do case "$seq" in ''|*[!0-9]*) exit 2 ;; esac; done
    id=$(fresh_value) || { echo "report refused: could not mint a report id from /dev/urandom" >&2; exit 1; }
    lock
    live=$(live_token) || live=
    [ -n "$live" ] && [ "$live" = "$token" ] \
      || { echo "report refused: the wake grant this report belongs to is no longer current" >&2; exit 1; }
    finish_reports \
      || { echo "report refused: the outcome store could not be read to finish an interrupted report on these alerts, so nothing was reserved" >&2; exit 1; }
    if [ -e "$REPORT_INDEX" ] && awk -F '\t' -v v="$IV" -v id="$id" '$1 == v && index("\t" $0 "\t", "\t" id "\t") { f = 1; exit } END { exit !f }' "$REPORT_INDEX"; then
      echo "report refused: the report id just minted is already in the report index (the random source is not random), so nothing was reserved" >&2
      exit 1
    fi
    chosen=$(select_rows_locked "$task" "$live" "$@") || exit "$?"
    rows=-
    [ -z "$chosen" ] || rows=${chosen// /,}
    index_append reserve "$id" "$token" "$task" "$ACTOR" "$LAUNCH" "$(date +%s)" "$rows" \
      || { echo "report refused: the report index could not be written" >&2; exit 1; }
    seqs=
    for row in $chosen; do seqs="$seqs ${row%%:*}"; done
    printf '%s%s\n' "$id" "$seqs"
    ;;
  save)
    id=${2:-}
    fm_wake_report_id_valid "$id" || exit 2
    shift 2
    parse_actor_launch "$@"
    set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}
    [ "$#" -gt 0 ] || exit 2
    out_task=
    prev=
    for arg in "$@"; do
      [ "$prev" != --task ] || out_task=$arg
      [ "$arg" != --report ] || exit 2
      prev=$arg
    done
    # The live check, the store append and the saved line all run under the
    # one grant lock (the wake queue lock every path that ends a grant takes),
    # so a grant cannot end between the check and the save; the store's own
    # lock is taken inside it, never the other way round.
    fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$SAVE_LOCK_TIMEOUT" \
      || { echo "report refused: the wake grant stayed busy for ${SAVE_LOCK_TIMEOUT}s, so nothing was saved and its alert stays queued" >&2; exit 1; }
    LOCK_HELD=true
    finish_reports \
      || { echo "report refused: the outcome store could not be read to check report $id, so nothing was saved" >&2; exit 1; }
    record=$(reservation_of "$id") \
      || { echo "report refused: report $id has no reservation, so nothing was saved" >&2; exit 1; }
    [ "$(awk -F '\t' -v v="$IV" -v id="$id" '$1 == v && $2 == "reserve" && $3 == id { n++ } END { print n + 0 }' "$REPORT_INDEX")" = 1 ] \
      || { echo "report refused: report $id does not have exactly one reservation, so nothing was saved" >&2; exit 1; }
    IFS=$'\t' read -r r_token r_task r_actor r_launch _ r_saved r_ended r_late <<EOF
$record
EOF
    [ "$r_actor" = "$ACTOR" ] && [ "$r_launch" = "$LAUNCH" ] \
      || { echo "report refused: report $id was reserved by another actor or launch, so nothing was saved" >&2; exit 1; }
    [ "$r_task" = "$out_task" ] \
      || { echo "report refused: report $id was reserved for $r_task, not ${out_task:-no task}, so nothing was saved" >&2; exit 1; }
    [ "$r_saved" = - ] \
      || { echo "report refused: report $id is already saved as outcome $r_saved; do not report it again" >&2; exit 1; }
    [ "$r_late" = - ] \
      || { echo "report refused: report $id already saved outcome $r_late after its wake grant ended; do not report it again" >&2; exit 1; }
    live=$(live_token) || live=
    [ "$r_ended" = - ] && [ -n "$live" ] && [ "$live" = "$r_token" ] \
      || { echo "report refused: the wake grant report $id was reserved under is no longer current, so nothing was saved" >&2; exit 1; }
    seq=$("$SCRIPT_DIR/fm-branch-outcome.sh" append "$@" --report "$id") || exit 1
    index_append saved "$id" "$seq" || {
      echo "outcome $seq was saved, but report $id could not be recorded as saved, so its alerts stay queued until a later reader records it; do not report it again" >&2
      printf '%s\n' "$seq"
      exit 1
    }
    printf '%s\n' "$seq"
    ;;
  cover)
    id=${2:-}
    fm_wake_report_id_valid "$id" || exit 2
    shift 2
    parse_actor_launch "$@"
    [ "${#REST_ARGS[@]}" -eq 0 ] || exit 2
    lock
    record=$(reservation_of "$id") \
      || { echo "report refused: report $id has no reservation" >&2; exit 4; }
    IFS=$'\t' read -r _ r_task r_actor r_launch r_rows r_saved _ <<EOF
$record
EOF
    [ "$r_actor" = "$ACTOR" ] && [ "$r_launch" = "$LAUNCH" ] \
      || { echo "report refused: report $id was reserved by another actor or launch" >&2; exit 4; }
    [ "$r_saved" != - ] || { echo "report refused: report $id has no saved outcome" >&2; exit 4; }
    found=$(fm_wake_report_outcome "$OUTCOME_STORE" "$id") \
      || { echo "report refused: the outcome store could not be read" >&2; exit 1; }
    [ "$found" = "$r_saved	$r_task" ] \
      || { echo "report refused: outcome $r_saved does not carry report $id for $r_task" >&2; exit 4; }
    # The finisher records a cover line for every row the shared check
    # answers; print the rows that check answers with this report.
    finish_reports || { echo "report refused: the outcome store could not be read" >&2; exit 1; }
    covered=$(answered "$id" "$BRANCH_ROWS") || { echo "report refused: the outcome store could not be read" >&2; exit 1; }
    printf '%s\n' "$covered" | awk -F '\t' 'NF >= 4 { printf "%s%s", sep, $1; sep = " " } END { print "" }'
    ;;
  bound)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    lock
    owner_generation_is "$generation" || exit 1
    rows_valid "$BRANCH_ROWS" || exit 1
    [ -f "$REPORT_INDEX" ] || exit 0
    finish_reports || echo "fm-wake-grant: an interrupted report could not be finished; its alert stays queued" >&2
    bound_rows=$(answered - "$BRANCH_ROWS") || exit 1
    [ -z "$bound_rows" ] || printf '%s\n' "$bound_rows" | awk -F '\t' '{ print $1 "\t" $3 "\t" $4 }'
    ;;
  acted)
    task=${2:-}
    action=${3:-}
    [ "$#" -eq 3 ] || exit 2
    task_ok "$task" || exit 2
    # One field: no tab, newline or other control character.
    action=$(printf '%s' "$action" | LC_ALL=C tr -c '[:print:]' ' ')
    [ -n "$action" ] || exit 2
    lock
    live=$(live_token 2>/dev/null) || live=
    # No live grant: no alert is being handled, so there is nothing to record.
    [ -n "$live" ] && rows_valid "$BRANCH_ROWS" || exit 0
    sums=$(fm_wake_report_row_sums_locked "$(cat -- "$BRANCH_ROWS")") || exit 1
    targets=$(FM_REPORT_SUMS=$sums awk -F '\t' -v task="$task" '
      BEGIN { n = split(ENVIRON["FM_REPORT_SUMS"], sl, "\n"); for (i = 1; i <= n; i++) { split(sl[i], p, "\t"); if (p[1] != "") sum[p[1]] = p[2] } }
      NR == 1 { scoped = $2; next }
      NF == 3 && ($1 in sum) && $3 == sum[$1] { if ($2 == task) mine[++m] = $1 ":" sum[$1]; else if ($2 == "-") free[++f] = $1 ":" sum[$1] }
      END {
        if (m > 0) { for (i = 1; i <= m; i++) print mine[i] }
        else if (scoped == 0) { for (i = 1; i <= f; i++) print free[i] }
      }
    ' "$BRANCH_TASKS") || exit 1
    now=$(date +%s)
    for row in $targets; do
      index_append acted "$live" "$task" "$row" "$now" "$action" || exit 1
    done
    ;;
  release)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    lock
    owner_matches '' "$generation" || exit 1
    finish_before_grant_ends retired released
    rm -f -- "$BRANCH_ROWS" "$BRANCH_TASKS" || exit 1
    ;;
  deactivate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    lock
    owner_matches "$pid" "$generation" || exit 1
    finish_before_grant_ends retired deactivated
    rm -f -- "$BRANCH_ROWS" "$BRANCH_TASKS" "$BRANCH_OWNER" || exit 1
    ;;
  *)
    sed -n '/^# Usage:/,/^# *$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
esac

[ "$LOCK_HELD" = false ] || unlock
exit 0
