#!/usr/bin/env bash
# Present durable watcher wake records, retire rows no actor could ever consume,
# optionally acknowledge handled records,
# annotate every unread line for validated signal status keys, surface unread
# informational status lines, latest captain-facing statuses not covered by a
# newer branch outcome, OPEN DECISIONS, captain-call record divergence, and on
# a supervision-host home the supervision session's new and unprocessed
# outcomes (BRANCH OUTCOMES), then assert liveness.
#
# Keep sequence-bound row consumption independent from generation-bound episode
# retirement; docs/watcher-continuity.md owns the recovery contract.
# Every scratch file this script mints (.main-eligible-rows.tmp.*,
# .main-presented-rows.tmp.*, .main-presented-session.tmp.*,
# .wake-rows.consume.*, .wake-queue.retire.*, .wake-queue.ack.*,
# .wake-queue.actor-view.*) is created and removed under the queue lock, so one
# found while taking that lock was left by a drain that died mid-write; each
# locked drain rotates such leftovers away before doing anything else.
# FM_WAKE_DRAIN_TEST_DELAY_IN_ACK (tests only) sleeps that many seconds while an
# acknowledgement has dropped the queue lock to retire receipts.
# FM_STATUS_PRESENTATION_LOCK_TIMEOUT sets the positive whole-second wait for
# presentation-path locks (default 10); queue mutation locks remain blocking.
# With config/bridge-signals, every drain first writes the home's heartbeat
# with the next one due within an hour (docs/configuration.md "Bridge signals").
# With config/wake-packet, append at most 1900 bytes of current local worker
# context after ordinary main presentation; discard it on error or a 4s bound.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

DRAIN_TMP=
DRAIN_VIEW_TMP=
DRAIN_LOCK_HELD=false
RAW_ROWS=
RECOVERY_MARKER="$STATE/.watcher-down"
RECOVERY_MARKER_TOKEN=
RECOVERY_ACK_REQUIRED=false
RECOVERY_ACK_MOVED=false
ACK_THROUGH=
ACK_GENERATION=
ACK_REMOVED=0
PRESENTED_MAX=0
ACK_FINGERPRINTS=
ACK_NOTICE_FINGERPRINTS=
PRESENTATION_LOCK_TIMEOUT=${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}
BRANCH_OUTCOMES_RC=0
case "$PRESENTATION_LOCK_TIMEOUT" in ''|*[!0-9]*|0) PRESENTATION_LOCK_TIMEOUT=10 ;; esac

# --- per-actor consume (docs/watcher-continuity.md "Per-actor acknowledgement") --
# main (FM_SUPERVISION_ACTOR unset or "main", via fm-lease-lib.sh's fm_lease_actor
# - the same actor identity fm-send.sh/fm-control.sh/fm-teardown.sh already use)
# claims every row not already granted to branch, then drains and acks only
# that claimed set. branch (FM_SUPERVISION_ACTOR=branch, injected
# deterministically by the Pi branch extension's bash tool - never agent
# memory) drains and acks only the row set the extension granted to it.
# .pi/extensions/lib/fm-branch-dispatch.ts is the single owner of that
# eligibility classification (which signal/stale rows resolve to a known
# project, and the existing all-unread-rows-safe rule for a heartbeat); this
# script never reclassifies a row itself, it only consumes the extension's
# already-computed verdict. The extension writes the exact eligible sequence
# numbers to ELIGIBLE_ROWS_FILE under the queue lock, immediately before every
# branch prompt, so the file is always fresh for the one wake that prompt is about to
# handle (the branch drains and acks exactly once per prompt, serialized by
# its own branchChain, before the next wake can overwrite the file).
# A row whose sequence number is not in that file is left completely
# untouched by a branch-actor drain or ack, no matter its sequence number
# relative to what the branch presents or consumes - that per-row scoping,
# not a cutoff comparison, is what makes a mixed main-only + task-local queue
# safe to split: the branch's ack can never remove a row it was not granted,
# so it can never swallow a main-owned row still waiting for main.
# A branch ack further consumes only the granted rows a report id it names
# answers (--report <id>, any number of times, anywhere on the line), as the
# one shared check reads it (bin/fm-wake-lib.sh fm_wake_report_answered_locked;
# the rule, the report index and its formats are owned by
# bin/fm-wake-grant.sh's header): the report's outcome is confirmed in the
# outcome store itself, and the row's whole content and its task now are what
# the report reserved, at both of the ack's lock phases. An ack naming no
# report id, or an id the index holds no reservation for, consumes nothing and
# exits 1, as does one whose check cannot read the store, the index, the queue
# or the grant's record; a granted row at or below the cutoff that no named
# report answers stays queued and granted, and the ack names it and exits 3,
# so no alert is cleared before its own report is saved. Before replacing the
# queue it appends one "consumed" line per row to the report index, and a
# failed append consumes nothing. A branch ack must also name the grant its
# drain printed (--grant, first on the WAKE_ACK_REQUIRED line); one naming no
# grant or another grant consumes nothing and exits 1, so it can never adopt a
# grant published after its drain.
# Main's acknowledgement is the one exemption from the report rule (its own
# drain, escalation and silent routine outcomes keep their meaning), with
# these limits: it applies only when the actor is main (an actor missing or
# unparseable exits 2 before anything) and the line names no grant; one naming
# a grant follows the report rule, which main cannot meet, so it consumes
# nothing (exit 2), and --report from main is a usage error that consumes
# nothing. It never takes a row a live branch grant holds
# (claim_main_rows_locked excludes the live grant's rows, and publish refuses
# rows main claimed). It consumes the unreserved rows through its cutoff as it
# always has, except a row the report index names (a reserve or acted line, by
# sequence and whole-row checksum) that main's drain did not present: that row
# stays queued until main's next drain shows it, with its UNCERTAIN REPORT
# line (drop_unshown_report_rows_locked).
# Every presentation and branch ack first finishes interrupted reports by
# their ids (bin/fm-wake-grant.sh "Replay"); after the presented rows, a
# presentation prints "REPORTED: row N ..." for an alert the shared check
# answers under the live grant (the branch's printed ack then names that
# report; main's view has no live grant, so main never reads REPORTED) and
# "UNCERTAIN REPORT: row N ..." for one a report or an action was started on
# that the check does not answer - nothing saved, saved late, or saved for a
# task or content the row no longer has - never inside the row lines
# themselves.
ACTOR=$(fm_lease_actor) || exit 2
ELIGIBLE_ROWS_FILE="$STATE/.branch-eligible-rows"
ELIGIBLE_OWNER_FILE="$STATE/.branch-eligible-owner"
MAIN_ROWS_FILE="$STATE/.main-eligible-rows"
# Which saved report answers which granted row (bin/fm-wake-grant.sh).
REPORT_INDEX_FILE="$STATE/.wake-report-index"
BRANCH_TASKS_FILE="$STATE/.branch-eligible-row-tasks"
OUTCOME_STORE_FILE="$STATE/branch-outcomes.jsonl"
ACK_REPORTS=
ACK_ROWS_TMP=
ACK_TAKE_TMP=
ACK_COVERED=
ACK_GRANT_NOW=
UNREPORTED_ROWS=
# The rows main was actually shown with their WAKE_ACK_REQUIRED line. The claim
# above is written before presentation, so only this record proves main saw them.
MAIN_PRESENTED_FILE="$STATE/.main-presented-rows"
# The session those rows were shown to; fm_wake_main_presented_count ignores the
# record once the session lock names another session.
MAIN_PRESENTED_SESSION_FILE="$STATE/.main-presented-session"

rows_file_valid() { fm_wake_grant_rows_valid "$1"; }

# rotate_scratch_locked: remove scratch a dead drain left behind (header).
rotate_scratch_locked() {
  local scratch
  for scratch in "$STATE"/.main-eligible-rows.tmp.* "$STATE"/.main-presented-rows.tmp.* \
    "$STATE"/.main-presented-session.tmp.* \
    "$STATE"/.wake-rows.consume.* \
    "$STATE"/.wake-queue.retire.* "$STATE"/.wake-queue.ack.* "$STATE"/.wake-queue.actor-view.*; do
    [ -e "$scratch" ] || [ -L "$scratch" ] || continue
    rm -f -- "$scratch"
  done
}

# Finish every interrupted report by its own id (bin/fm-wake-grant.sh
# "Replay"), under the queue lock. A store that cannot be read only leaves the
# unfinished reports' alerts queued and shown as uncertain.
finish_reports_locked() {
  local live
  live=$(fm_wake_branch_grant_token_locked "$BRANCH_TASKS_FILE" "$ELIGIBLE_OWNER_FILE" 2>/dev/null) || live=
  fm_wake_report_finish_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" "$live" "${live:+$BRANCH_TASKS_FILE}" \
    || echo "wake drain: the outcome store could not be read to finish an interrupted report; its alert stays queued and is shown as an uncertain report" >&2
}

# After the presented rows, one line per presented alert the report index has
# something to say about (bin/fm-wake-grant.sh "Replay"): an alert a saved
# report already answers is acknowledged, never reported or acted on again;
# one a report or an action was started on without a saved report is checked
# before acting again.
# The live branch grant's row-task record, for the shared check
# (bin/fm-wake-lib.sh fm_wake_report_answered_locked), or "-" when this actor
# has no live grant: main's view answers no row, so main never reads an alert
# as REPORTED.
live_record_locked() {
  [ "$ACTOR" = branch ] || { printf '%s\n' -; return 0; }
  if fm_wake_branch_grant_token_locked "$BRANCH_TASKS_FILE" "$ELIGIBLE_OWNER_FILE" >/dev/null 2>&1; then
    printf '%s\n' "$BRANCH_TASKS_FILE"
  else
    printf '%s\n' -
  fi
}

print_report_state_locked() {
  local states seq kind value detail extra when
  states=$(fm_wake_report_row_states_locked "$ACTOR_ROWS_FILE" "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" "$(live_record_locked)" 2>/dev/null) || return 0
  [ -n "$states" ] || return 0
  while IFS=$'\t' read -r seq kind value detail extra; do
    printf '%s\n' "$RAW_ROWS" | awk -F '\t' -v s="$seq" '$2 == s { found = 1 } END { exit !found }' || continue
    case "$kind" in
      reported)
        printf 'REPORTED: row %s is already answered by saved outcome %s (report %s); acknowledge it, and do not report or act on it again\n' "$seq" "$value" "$detail"
        ;;
      acted)
        when=$(date -u -r "$value" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$value" +%Y-%m-%dT%H:%MZ 2>/dev/null || printf '%s' "$value")
        printf 'UNCERTAIN REPORT: row %s had an action (%s) started at %s and no report saved; check whether it already happened before acting again, then report it\n' "$seq" "$detail" "$when"
        ;;
      saved)
        printf 'UNCERTAIN REPORT: row %s had a report saved as outcome %s (report %s) for task %s, not confirmed for this alert as it is now; check whether what it handled already happened before acting again, then report it\n' "$seq" "$value" "$detail" "$extra"
        ;;
      late)
        printf 'UNCERTAIN REPORT: row %s had a report saved as outcome %s after its grant ended, so it answers no alert; check whether what it handled already happened before acting again, then report it\n' "$seq" "$value"
        ;;
      started)
        when=$(date -u -r "$value" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$value" +%Y-%m-%dT%H:%MZ 2>/dev/null || printf '%s' "$value")
        printf 'UNCERTAIN REPORT: row %s had a report started at %s that is not confirmed saved; check whether what it handled already happened before acting again, then report it\n' "$seq" "$when"
        ;;
    esac
  done <<EOF
$states
EOF
}

# Main reclaims stale grants. A branch drain uses the grant just published for
# its turn, and its sandbox may not be able to inspect the host's PID via ps.
# Reclaiming from that actor would delete its own snapshot before it can drain.
reclaim_stale_branch_grant_locked() {
  [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ] || return 0
  if ! fm_wake_branch_grant_live "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"; then
    # A dead owner's grant ends here: finish its reports first, while its
    # token is still readable, then retire the ones still open
    # (bin/fm-wake-grant.sh "Replay" and "Retiring").
    finish_reports_locked
    fm_wake_report_retire_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" \
      "$(fm_wake_branch_grant_token_locked "$BRANCH_TASKS_FILE" "$ELIGIBLE_OWNER_FILE" 2>/dev/null)" retired reclaimed \
      || echo "wake drain: an open report could not be retired as its dead owner's grant ended; a save under it still binds nothing" >&2
    rm -f -- "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"
  fi
}

# Retire rows no actor can ever consume. A claim, a presentation, and an
# acknowledgement all require the five appended fields and a numeric sequence,
# so a truncated or corrupted row is counted as queued while it can never be
# presented and can never be named by an --ack-through cutoff: left alone it
# wedges the queue for good. Main owns that repair - a branch grant can only
# name sequences that were structurally valid when it was published - and it
# runs under the queue lock, so no concurrent append is observed half-written.
# A repair that cannot be written (state/ full, unwritable, unreadable) is
# reported and never fatal: the usable rows are still presentable and
# acknowledgeable, and failing the whole drain would strand them too.
retire_unconsumable_rows_locked() {
  local retired unusable queued kept held
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  # The keep check (bin/fm-wake-lib.sh fm_wake_report_keep_rows_locked)
  # applies here too, so no remover is outside it: a row a report reserved
  # or an action named stays queued unless its report is saved and confirmed.
  # When it cannot read the queue, index or store nothing is retired.
  if ! held=$(fm_wake_report_keep_rows_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE"); then
    printf 'wake drain: unusable queue row(s), if any, were not retired: the report index or outcome store could not be read; continuing with the rows that remain usable\n' >&2
    return 0
  fi
  if DRAIN_TMP=$(mktemp "$STATE/.wake-queue.retire.XXXXXX") \
    && chmod 0600 "$DRAIN_TMP" \
    && unusable=$(FM_REPORT_KEEP=$held awk -F '\t' -v keep="$DRAIN_TMP" '
      BEGIN { n = split(ENVIRON["FM_REPORT_KEEP"], kl, "\n"); for (i = 1; i <= n; i++) if (kl[i] != "") held[kl[i]] = 1 }
      ($0 in held) { print > keep; next }
      NF >= 5 && $2 ~ /^[0-9]+$/ { print > keep; next }
      { shown++; if (shown <= 20) printf "wake drain:   %s\n", $0 }
      END { if (shown > 20) printf "wake drain:   ... %d further unusable row(s) not shown\n", shown - 20 }
    ' "$FM_WAKE_QUEUE"); then
    queued=$(awk 'END { print NR }' "$FM_WAKE_QUEUE")
    kept=$(awk 'END { print NR }' "$DRAIN_TMP")
    retired=$(( queued - kept ))
    if [ "$retired" -eq 0 ]; then
      rm -f -- "$DRAIN_TMP"
      DRAIN_TMP=
      return 0
    fi
    if _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
      DRAIN_TMP=
      printf 'wake drain: retired %s unusable queue row(s) that carried no sequence to present or acknowledge:\n%s\n' \
        "$retired" "$unusable" >&2
      return 0
    fi
  fi
  printf 'wake drain: unusable queue row(s) could not be retired (check that %s is readable and %s is writable); continuing with the rows that remain usable\n' \
    "$FM_WAKE_QUEUE" "$STATE" >&2
}

# One bounded line naming the rows a live branch grant is holding, so a main
# drain with nothing of its own never looks like a silently swallowed wake.
print_branch_held_notice() {
  local held seqs
  held=$(fm_wake_actor_pending_count branch "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE") || return 0
  [ "$held" -gt 0 ] || return 0
  seqs=$(fm_wake_grant_rows_valid "$ELIGIBLE_ROWS_FILE" \
    && awk 'NR <= 20 { printf "%s%s", (NR > 1 ? "," : ""), $1 } END { if (NR > 20) printf ",..." }' \
      "$ELIGIBLE_ROWS_FILE")
  printf 'WAKE ROWS HELD BY SUPERVISION BRANCH: %s queued row(s) (%s) are granted to the live supervision branch, which presents and acknowledges them.\n' \
    "$held" "${seqs:-unknown}"
}

write_rows_file_locked() { # <target> <source>
  local target=$1 source=$2
  if [ ! -s "$source" ]; then
    rm -f -- "$target" "$source"
    return
  fi
  chmod 0600 "$source" || return 1
  _fm_atomic_replace "$source" "$target"
}

# claim_main_rows_locked [<cutoff>]: claim every unreserved queued row for main,
# or with a cutoff only the unreserved rows at or below it. Rows main already
# owns stay owned either way.
claim_main_rows_locked() {
  DRAIN_TMP=$(mktemp "$STATE/.main-eligible-rows.tmp.XXXXXX") || return 1
  awk -F '\t' -v branch="$ELIGIBLE_ROWS_FILE" -v main="$MAIN_ROWS_FILE" -v cutoff="${1:-}" '
    BEGIN {
      while ((getline line < branch) > 0) reserved[line]=1
      while ((getline line < main) > 0) owned[line]=1
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ {
      present[$2]=1
      if (!($2 in reserved) && (cutoff == "" || $2 + 0 <= cutoff + 0)) owned[$2]=1
    }
    END { for (seq in owned) if (seq in present) print seq }
  ' "$FM_WAKE_QUEUE" | LC_ALL=C sort -n > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

# Take out of main's claim every row the report index names (a reserve or
# acted line, by sequence and whole-row checksum) that main's presented-row
# record does not hold. Fails when the claim, the index or the queue cannot be
# read, and main's acknowledgement then consumes nothing.
drop_unshown_report_rows_locked() {
  local named sums keep
  [ -f "$REPORT_INDEX_FILE" ] || return 0
  [ -r "$REPORT_INDEX_FILE" ] && [ ! -L "$REPORT_INDEX_FILE" ] || return 1
  [ -s "$MAIN_ROWS_FILE" ] || return 0
  named=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" '
    $1 != v { next }
    $2 == "reserve" && NF == 9 && $9 != "-" { k = split($9, r, ","); for (j = 1; j <= k; j++) { split(r[j], p, ":"); print p[1] ":" p[2] } }
    $2 == "acted" && NF == 7 { print $5 }
  ' "$REPORT_INDEX_FILE") || return 1
  [ -n "$named" ] || return 0
  sums=$(fm_wake_report_row_sums_locked "$(cat -- "$MAIN_ROWS_FILE")") || return 1
  DRAIN_TMP=$(mktemp "$STATE/.main-eligible-rows.tmp.XXXXXX") || return 1
  FM_REPORT_NAMED=$named FM_REPORT_SUMS=$sums awk -v shown="$MAIN_PRESENTED_FILE" '
    BEGIN {
      while ((getline line < shown) > 0) presented[line] = 1
      n = split(ENVIRON["FM_REPORT_NAMED"], nl, "\n"); for (i = 1; i <= n; i++) if (nl[i] != "") named[nl[i]] = 1
      n = split(ENVIRON["FM_REPORT_SUMS"], sl, "\n"); for (i = 1; i <= n; i++) { split(sl[i], p, "\t"); if (p[1] != "") key[p[1]] = p[1] ":" p[2] }
    }
    $1 ~ /^[0-9]+$/ && !(($1 in key) && (key[$1] in named) && !($1 in presented)) { print $1 }
  ' "$MAIN_ROWS_FILE" > "$DRAIN_TMP" || return 1
  if [ -s "$DRAIN_TMP" ]; then
    write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || return 1
  else
    rm -f -- "$DRAIN_TMP" "$MAIN_ROWS_FILE" || return 1
  fi
  DRAIN_TMP=
}

# record_main_presented_rows_locked: after main's WAKE_ACK_REQUIRED line is
# printed, record the claimed rows as presented to the current session. Until
# then a claim proves nothing, so the guard keeps its drain warning for rows
# main never saw. The session stamp is written first, so a record never pairs
# these rows with an earlier session's stamp.
record_main_presented_rows_locked() {
  DRAIN_TMP=$(mktemp "$STATE/.main-presented-session.tmp.XXXXXX") || return 1
  fm_wake_main_session_stamp > "$DRAIN_TMP" || return 1
  chmod 0600 "$DRAIN_TMP" || return 1
  _fm_atomic_replace "$DRAIN_TMP" "$MAIN_PRESENTED_SESSION_FILE" || return 1
  DRAIN_TMP=$(mktemp "$STATE/.main-presented-rows.tmp.XXXXXX") || return 1
  cat -- "$MAIN_ROWS_FILE" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$MAIN_PRESENTED_FILE" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

# Write the sequences of the in-memory bound-row set (ACK_COVERED, whole queue
# rows) to a scratch file for awk.
write_ack_rows_locked() {
  ACK_ROWS_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || return 1
  [ -z "$ACK_COVERED" ] || printf '%s\n' "$ACK_COVERED" | awk -F '\t' '{ print $2 }' > "$ACK_ROWS_TMP" || return 1
}

# The branch acknowledgement is bound to one grant: the one its drain printed
# (--grant), and the same one on both sides of the point where it drops the
# queue lock. Prints the refusal and fails when the grant is another.
branch_grant_unchanged_locked() {  # <expected-token>
  local now
  if [ -z "$1" ]; then
    echo "wake drain: this acknowledgement names no wake grant (--grant), so it cannot prove it belongs to the current one and nothing was acknowledged; run bin/fm-wake-drain.sh again and use the WAKE_ACK_REQUIRED command it prints" >&2
    return 1
  fi
  now=$(fm_wake_branch_grant_token_locked "$BRANCH_TASKS_FILE" "$ELIGIBLE_OWNER_FILE") || now=
  if [ -z "$now" ] || [ "$now" != "$1" ]; then
    echo "wake drain: this acknowledgement belongs to a wake grant that is no longer current, so nothing was acknowledged; run bin/fm-wake-drain.sh again and use the WAKE_ACK_REQUIRED command it prints" >&2
    return 1
  fi
  ACK_GRANT_NOW=$now
}

# A branch acknowledgement names the reports that answer its alerts
# (--report). One naming none, or an id the report index holds no reservation
# for, consumes nothing. Prints the refusal and fails.
branch_reports_known_locked() {
  local id
  if [ -z "$ACK_REPORTS" ]; then
    echo "wake drain: this acknowledgement names no saved report (--report <id>), so nothing was acknowledged; report each alert with the report surface your instructions name, then run the WAKE_ACK_REQUIRED command with --report <id> for every report it printed" >&2
    return 1
  fi
  for id in $ACK_REPORTS; do
    fm_wake_report_known_locked "$REPORT_INDEX_FILE" "$id" && continue
    echo "wake drain: report $id is not a report this home holds, so nothing was acknowledged; name only the report ids the report surface printed" >&2
    return 1
  done
}

# The whole queue rows this branch acknowledgement may consume: granted rows
# at or below its cutoff that a report id it names answers under the shared
# check (bin/fm-wake-lib.sh fm_wake_report_answered_locked), which confirms
# each report's outcome is in the store itself, never from the index alone,
# and that each row's content and task now are what its report reserved.
# The acknowledgement has already proved the grant it names is the live one
# (branch_grant_unchanged_locked). Fails, printing nothing, when the check
# cannot read the index, the store, the queue or the grant's record.
answered_rows_locked() {
  local answered
  answered=$(fm_wake_report_answered_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" "$BRANCH_TASKS_FILE" \
    "$ACK_REPORTS" "$ELIGIBLE_ROWS_FILE" "$ACK_THROUGH") || {
    echo "wake drain: the outcome store, report index or wake grant could not be read to confirm the named reports, so nothing was acknowledged" >&2
    return 1
  }
  printf '%s\n' "$answered" | fm_wake_report_whole_rows_locked
}

# Before the queue is replaced, record each row this acknowledgement consumes
# in the report index: "consumed <id> <live token> <reservation token>
# <seq>:<row checksum> <epoch>", so the trail shows a replay under a later
# grant. Fails (and the caller consumes nothing) when it cannot be written.
record_consumed_rows_locked() {
  local answered seq sum out_seq id r_token now
  [ -n "$ACK_COVERED" ] || return 0
  answered=$(fm_wake_report_answered_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" "$BRANCH_TASKS_FILE" \
    "$ACK_REPORTS" "$ELIGIBLE_ROWS_FILE" "$ACK_THROUGH") || return 1
  now=$(date +%s)
  while IFS=$'\t' read -r seq sum out_seq id; do
    [ -n "$seq" ] || continue
    printf '%s\n' "$ACK_COVERED" | awk -F '\t' -v s="$seq" '$2 == s { f = 1 } END { exit !f }' || continue
    r_token=$(awk -F '\t' -v v="$FM_WAKE_REPORT_INDEX_VERSION" -v id="$id" '$1 == v && $2 == "reserve" && NF == 9 && $3 == id { print $4; exit }' "$REPORT_INDEX_FILE") || return 1
    fm_wake_report_index_append_locked "$REPORT_INDEX_FILE" consumed "$id" "$ACK_GRANT_NOW" "${r_token:--}" "$seq:$sum" "$now" || return 1
  done <<< "$answered"
}

# Remove exactly the sequences listed in <taken-file> from <rows-file>.
consume_named_rows_locked() { # <rows-file> <taken-file>
  local rows=$1 taken=$2
  if [ ! -e "$rows" ] && [ ! -L "$rows" ]; then
    return 0
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || return 1
  awk -v taken="$taken" '
    BEGIN { while ((getline line < taken) > 0) gone[line] = 1 }
    $1 ~ /^[0-9]+$/ && !($1 in gone) { print $1 }
  ' "$rows" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$rows" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

consume_actor_rows_locked() { # <rows-file> <cutoff>
  local rows=$1 cutoff=$2
  if [ ! -e "$rows" ] && [ ! -L "$rows" ]; then
    return 0
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || return 1
  awk -v cutoff="$cutoff" '$1 ~ /^[0-9]+$/ && $1 > cutoff { print $1 }' "$rows" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$rows" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

# A branch-actor drain or ack requires a snapshot to already exist and name at
# least one row. The extension always writes a non-empty snapshot before it
# ever prompts the branch (an empty eligible set means no prompt at all), and
# the branch's own ack removes the snapshot once it consumes every granted row.
# So a missing file with a live owner means this turn's grant was already
# consumed, and otherwise this ran outside that handoff - a wiring bug. Either
# way this must fail loudly rather than silently draining or acking nothing.
require_branch_eligible_rows() {
  rows_file_valid "$ELIGIBLE_ROWS_FILE" && return 0
  if [ ! -e "$ELIGIBLE_ROWS_FILE" ] && [ ! -L "$ELIGIBLE_ROWS_FILE" ] \
    && fm_wake_branch_owner_matches "$ELIGIBLE_OWNER_FILE"; then
    echo "wake drain: this branch's grant was already consumed by its acknowledgement; nothing is left to drain or acknowledge, so do not acknowledge again" >&2
  else
    echo "wake drain: no branch-eligible row snapshot at $ELIGIBLE_ROWS_FILE; refusing to guess what this actor may consume" >&2
  fi
  return 1
}

# The highest sequence this actor has already been presented: the branch's
# grant is exactly its current prompt's rows, and main's claim file is what its
# last drain printed. Read BEFORE an ack re-claims, so a row that arrived since
# presentation is never named as "the current wake" the caller may acknowledge
# unseen. 0 when nothing is on record.
presented_max_row() { # <rows-file>
  if rows_file_valid "$1" 2>/dev/null; then
    awk '$1 ~ /^[0-9]+$/ && $1 > max { max=$1 } END { print (max == "" ? 0 : max) }' "$1"
  else
    printf '0\n'
  fi
}

# --report <id> may appear any number of times anywhere on an acknowledgement
# line, so a model that appends it after the printed command still works; it
# is taken out here and every reader of the rest of the line is unchanged.
ARGS=()
while [ "$#" -gt 0 ]; do
  if [ "$1" = --report ]; then
    fm_wake_report_id_valid "${2:-}" || { echo "wake drain: invalid report id" >&2; exit 2; }
    case " $ACK_REPORTS " in *" $2 "*) ;; *) ACK_REPORTS="${ACK_REPORTS:+$ACK_REPORTS }$2" ;; esac
    shift 2
  else
    ARGS+=("$1")
    shift
  fi
done
set -- ${ARGS[@]+"${ARGS[@]}"}
if [ -n "$ACK_REPORTS" ] && [ "$ACTOR" != branch ]; then
  echo "wake drain: --report belongs to a supervision-branch acknowledgement; nothing was acknowledged" >&2
  exit 2
fi
ACK_GRANT=
if [ "${1:-}" = --grant ]; then
  ACK_GRANT=${2:-}
  case "$ACK_GRANT" in ''|*[!A-Za-z0-9._-]*) echo "wake drain: invalid grant" >&2; exit 2 ;; esac
  [ "${3:-}" = --ack-through ] || { echo "wake drain: --grant belongs to an acknowledgement" >&2; exit 2; }
  # An acknowledgement naming a grant follows the report rule, even from
  # main; main's own acknowledgement names none, and main cannot name the
  # report ids the rule needs, so this consumes nothing.
  if [ "$ACTOR" != branch ]; then
    echo "wake drain: this acknowledgement names a wake grant, so it follows the supervision branch's report rule, which main's acknowledgement does not use; nothing was acknowledged" >&2
    exit 2
  fi
  shift 2
fi
case "${1:-}" in
  '') ;;
  --ack-through)
    ACK_THROUGH=${2:-}
    case "$ACK_THROUGH" in ''|*[!0-9]*) echo "wake drain: invalid acknowledgement sequence" >&2; exit 2 ;; esac
    [ "${3:-}" = --recovery-generation ] \
      || { echo "wake drain: acknowledgement requires its recovery generation" >&2; exit 2; }
    ACK_GENERATION=${4:-}
    case "$ACK_GENERATION" in ''|*[!A-Za-z0-9._-]*) echo "wake drain: invalid recovery generation" >&2; exit 2 ;; esac
    [ "$#" -eq 4 ] || { echo "wake drain: unexpected acknowledgement arguments" >&2; exit 2; }
    ;;
  *) echo "usage: fm-wake-drain.sh [[--grant GRANT] [--report ID]... --ack-through SEQUENCE --recovery-generation GENERATION]" >&2; exit 2 ;;
esac
[ -n "$ACK_THROUGH" ] || [ -z "$ACK_REPORTS" ] \
  || { echo "wake drain: --report belongs to an acknowledgement" >&2; exit 2; }

# First thing in a handling turn, before any acknowledgement: the watcher may be
# stopped for as long as this turn runs.
fm_bridge_heartbeat "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" 3600

[ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1

# Defense in depth for the supervision chain: this script runs at the top of
# every wake-handling and recovery turn, so assert supervision health here too. A
# lapsed supervision chain then surfaces on a plain drain-and-handle turn, not
# only when a guarded supervision script (fm-peek/fm-send/...) happens to run.
# Reuse fm-guard.sh's model-aware alarm and FM_GUARD_GRACE instead of duplicating
# its supervision verdict. Under Claude's between-turns auto-arm model, a normal
# fire leaves a recent beacon well inside grace and stays silent mid-turn. Under
# the Pi extension model, a fresh beacon also stays silent during a genuinely
# unheld-lock hand-off only while the live session proves extension ownership.
# Persistent-watcher models still require the live identity-matched watcher.
# Never let a guard hiccup change the drain's exit status.
assert_watcher_liveness() {
  FM_GUARD_CALLER=wake-drain "$SCRIPT_DIR/fm-guard.sh" || true
}

# Mark presentation-stage inactive terminal outcomes only after the handling
# turn has completed and before this acknowledgement consumes its queue rows.
# The helper ignores non-presentation and legacy keys, so this is a narrow
# receipt path rather than a second interpretation of general check wakes.
inactive_outcome_fingerprints() { # <sequence> <key-prefix> [<rows-file>]
  local cutoff=$1 prefix=$2 rows=${3:-} epoch seq kind key payload
  while IFS=$(printf '\t') read -r epoch seq kind key payload; do
    [ "$kind" = check ] || continue
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    [ "$seq" -le "$cutoff" ] || continue
    if [ -n "$rows" ] && ! grep -qxF "$seq" "$rows"; then continue; fi
    case "$key" in
      "$prefix"*) printf '%s\n' "${key#"$prefix"}" ;;
    esac
  done < "$FM_WAKE_QUEUE"
}

acknowledge_inactive_outcomes() { # <mode> <newline-separated-fingerprints>
  local mode=$1 fingerprints=$2 fingerprint
  while IFS= read -r fingerprint; do
    [ -n "$fingerprint" ] || continue
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" "$mode" "$fingerprint" || return 1
  done <<< "$fingerprints"
}

BRANCH_OUTCOME_INDEX_VERSION=fm-branch-outcome-index-v1
BRANCH_OUTCOME_INDEX_MAX_BYTES=512
BRANCH_OUTCOME_INDEX_STATE=ok
BRANCH_OUTCOME_INDEX_ENDPOINT=
BRANCH_OUTCOME_INDEX_IDENT=
STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
outcome_index_ready_ok() { # <ready-path>
  local seq
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || return 1
  seq=$(LC_ALL=C command cat "$1" 2>/dev/null) || return 1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

load_branch_outcome_index() { # <task>
  local task=$1 path data version seq endpoint ident extra size
  BRANCH_OUTCOME_INDEX_STATE=ok
  BRANCH_OUTCOME_INDEX_ENDPOINT=
  BRANCH_OUTCOME_INDEX_IDENT=
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  path="$STATE/.$task.branch-outcome-index"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ ! -r "$path" ] || [ -L "$path" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  size=$(_fm_status_file_size "$path") || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  if [ "$size" -gt "$BRANCH_OUTCOME_INDEX_MAX_BYTES" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  data=$(LC_ALL=C command cat "$path" 2>/dev/null) \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  case "$data" in *$'\n'*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  IFS=$(printf '\t') read -r version seq endpoint ident extra <<EOF
$data
EOF
  if [ "$version" != "$BRANCH_OUTCOME_INDEX_VERSION" ] || [ -n "$extra" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  case "$seq:$endpoint" in *[!0-9:]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  [ -n "$seq" ] && [ -n "$endpoint" ] && [ -n "$ident" ] \
    && [ "${#seq}" -le 16 ] && [ "${#endpoint}" -le 16 ] \
    && [ "$seq" -le 9007199254740991 ] && [ "$endpoint" -le 9007199254740991 ] \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  BRANCH_OUTCOME_INDEX_ENDPOINT=$endpoint
  BRANCH_OUTCOME_INDEX_IDENT=$ident
}

print_status_outcome_backstop_section() {  # <task-and-endpoint-snapshot>
  local snapshot=$1 task endpoint ident event event_endpoint line verb key receipt store lock ready
  local output='' used=0 shown=0 omitted=0 bytes item_bytes=220 global_bytes=4000 rc=0
  [ "$ACTOR" = main ] || return 0

  store="$STATE/branch-outcomes.jsonl"
  lock="$STATE/.branch-outcomes.lock"
  if [ -e "$store" ] || [ -L "$store" ]; then
    if [ ! -f "$store" ] || [ ! -r "$store" ] || [ -L "$store" ]; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history could not be read safely; repair it before relying on drain recovery.\n'
      return 0
    fi
    if ! fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history is busy; retry on the next drain.\n'
      return 0
    fi
    ready="$STATE/.branch-outcome-index-ready"
    if ! outcome_index_ready_ok "$ready"; then
      if ! "$SCRIPT_DIR/fm-branch-outcome.sh" processed-init --held-lock >/dev/null 2>&1 \
        || ! outcome_index_ready_ok "$ready"; then
        fm_lock_release "$lock"
        printf 'STATUS OUTCOME BACKSTOP SKIPPED: bounded outcome indexes could not be rebuilt because the outcome store is unsafe; repair it before relying on drain recovery.\n'
        return 0
      fi
    fi
  fi

  STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    receipt=$(status_outcome_backstop_cursor_offset "$STATE/$task.status") || { rc=1; break; }
    [ "$receipt" -lt "$endpoint" ] || continue
    status_snapshot_latest_event "$STATE/$task.status" "$endpoint" "$ident" || continue
    event=$FM_STATUS_SNAPSHOT_EVENT_LINE
    event_endpoint=$FM_STATUS_SNAPSHOT_EVENT_ENDPOINT
    [ "$receipt" -lt "$event_endpoint" ] || continue
    status_is_captain_relevant "$event" || continue
    verb=$(status_line_verb "$event")
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$event") || key=
        # Parseable decisions belong exclusively to the durable fold. That
        # includes reserved-key transitions the fold rejects; resurfacing one
        # here would let a foreign writer bypass the namespace guard. A line
        # with malformed key syntax has no fold representation, so the
        # captain-facing backstop remains its only safe presentation path.
        [ -z "$key" ] || continue
        ;;
    esac
    load_branch_outcome_index "$task"
    if [ "$BRANCH_OUTCOME_INDEX_STATE" != ok ]; then
      rc=2
      break
    fi
    if [ -n "$BRANCH_OUTCOME_INDEX_ENDPOINT" ] \
      && [ "$BRANCH_OUTCOME_INDEX_IDENT" = "$ident" ] \
      && [ "$BRANCH_OUTCOME_INDEX_ENDPOINT" -ge "$event_endpoint" ]; then
      continue
    fi

    line="$task $event"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED="$STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED$task$(printf '\t')$event_endpoint
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$snapshot
EOF

  if [ -e "$store" ] || [ -L "$store" ]; then fm_lock_release "$lock"; fi
  if [ "$rc" -eq 1 ]; then return 1; fi
  if [ "$rc" -eq 2 ]; then
    printf 'STATUS OUTCOME BACKSTOP SKIPPED: a bounded task outcome index could not be read safely; repair it before relying on drain recovery.\n'
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
    return 0
  fi
  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'STATUS OUTCOME BACKSTOP (newest captain-facing task event has no covering branch outcome):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'STATUS OUTCOME BACKSTOP: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
}

# Print still-unread informational status lines (note: answers and pending-reply
# resolutions) that the OPEN DECISIONS fold never carries. Uses the same
# cursor-backed unread span as the annotation path, and runs on every drain -
# including the empty-queue fast path - so a buried answer cannot be swallowed
# when the fold later advances the cursor. Prints nothing when nothing is
# unread, which is the common case.
print_unread_status_section() {
  local snapshot=${1:-} unread task line shown=0

  if [ -n "$snapshot" ]; then
    unread=$(scan_unread_surface_snapshot "$STATE" "$snapshot") || return 1
  else
    unread=$(scan_unread_surface_lines "$STATE") || return 1
  fi
  [ -n "$unread" ] || return 0

  while IFS=$(printf '\t') read -r task line; do
    [ -n "$task" ] || continue
    [ -n "$line" ] || continue
    line="$task $line"
    if [ "$shown" -eq 0 ]; then
      printf 'UNREAD STATUS (new since last drain, not re-printed after this presentation):\n' || return 1
    fi
    printf '%s\n' "$line" || return 1
    shown=$((shown + 1))
  done <<EOF
$unread
EOF

  [ "$shown" -gt 0 ] || return 0
}

# Print the consolidated OPEN DECISIONS section: every still-open
# needs-decision/blocked, fleet-wide, folded from the durable status logs by
# fm-classify-lib.sh's status_open_decisions fold (via its cursor-backed
# scan_open_decisions_incremental wrapper) rather than from the annotations
# above, so a decision buried under later unrelated appends cannot be silently
# missed. Informational `note:` lines and pending-reply resolutions are not
# decisions; print_unread_status_section owns their one-shot surface. Runs on
# every drain - including the empty-queue fast path - because the decision can
# still be open even when nothing new is queued for
# its task this turn. The incremental wrapper bounds this scan's cost to bytes
# appended to each task's status log since the LAST drain, not that log's whole
# lifetime, while still never dropping an old buried decision (see
# fm-classify-lib.sh's "incremental (cursor-backed) open-decisions fold").
# Bounded and silent: prints nothing when no decision is open, which is the
# common case.
#
# Start-up repeat: the session-start digest runs this drain with
# FM_WAKE_DRAIN_SESSION_START=1, and the supervisor's own first drain usually
# follows within the same turn. The start drain keeps a copy of the listing it
# printed (OPEN_DECISIONS_START_COPY); the next main-actor drain compares its own
# listing with that copy and deletes it. Identical means nothing changed since
# the start-up report, so it prints one line saying so instead of the same
# listing again; any difference, a missing copy, or any later drain prints the
# listing in full. Only that single unchanged repeat is ever dropped.
OPEN_DECISIONS_START_COPY="$STATE/.open-decisions-start-copy"
print_open_decisions_section() {
  local snapshot=${1:-} open task key verb note line item_bytes=220 global_bytes=4000
  local output='' used=0 shown=0 omitted=0 bytes

  if [ -n "$snapshot" ]; then
    open=$(scan_open_decisions_snapshot "$STATE" "$snapshot") || return 1
  else
    open=$(scan_open_decisions_incremental "$STATE") || return 1
  fi
  [ -n "$open" ] || return 0

  while IFS=$(printf '\t') read -r task key verb note; do
    [ -n "$task" ] || continue
    # State the folded key on EVERY entry, "default" included. This section's
    # own hint asks the operator to pass that key to fm-send, and the note is
    # unedited worker prose that may itself carry a "[key=...]" token the key
    # grammar reads as prose rather than a stated key. Suppressing the key for
    # "default" left exactly one bracket token visible on such a line - the one
    # that is NOT the key - so the listing read as naming a key it had not
    # folded, and the advised command then refused. An entry must always carry
    # the token that closes it.
    line="$task [key=$key] $verb: $note"
    # The shared cut counts the item's own characters; the trailing newline this
    # section's global budget also pays for is this caller's, so the per-item
    # allowance passed down is one short of the cap.
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$open
EOF

  local start_copy=0 repeat=0 listing
  if [ "$ACTOR" = main ]; then
    if [ "${FM_WAKE_DRAIN_SESSION_START:-0}" = 1 ]; then
      start_copy=1
    elif [ -f "$OPEN_DECISIONS_START_COPY" ] && [ ! -L "$OPEN_DECISIONS_START_COPY" ]; then
      listing="$output|omitted=$omitted"
      [ "$listing" = "$(cat "$OPEN_DECISIONS_START_COPY" 2>/dev/null)" ] && repeat=1
    fi
    [ "$start_copy" -eq 1 ] || rm -f -- "$OPEN_DECISIONS_START_COPY" 2>/dev/null || true
  fi
  if [ "$shown" -eq 0 ] && [ "$omitted" -eq 0 ]; then
    [ "$start_copy" -eq 0 ] || rm -f -- "$OPEN_DECISIONS_START_COPY" 2>/dev/null || true
    return 0
  fi
  if [ "$start_copy" -eq 1 ]; then
    printf '%s|omitted=%s' "$output" "$omitted" > "$OPEN_DECISIONS_START_COPY" 2>/dev/null \
      || rm -f -- "$OPEN_DECISIONS_START_COPY" 2>/dev/null || true
  fi
  if [ "$repeat" -eq 1 ]; then
    printf 'OPEN DECISIONS: the %d decision(s) listed in the start-up report are still open and unchanged; not repeated here, and still to be handled.\n' \
      "$((shown + omitted))" || return 1
    return 0
  fi
  printf 'OPEN DECISIONS (still open, folded from the durable status logs - not just the latest line):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'OPEN DECISIONS: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  # Answerer-closes hint, printed at exactly the moment an answer gets written:
  # the send that answers a listed decision also closes it, so closure never
  # depends on the busy worker writing a matching resolved line (contract:
  # bin/fm-send.sh header).
  printf "OPEN DECISIONS: close one by answering it: bin/fm-send.sh <task> --resolve-key <key> '<answer>'\n" || return 1
  printf 'OPEN DECISIONS: <key> is the [key=...] printed before the verb; a token inside a note is prose, not a key.\n' || return 1
}

# Print the RECORD DIVERGENCE section: every captain call whose two records
# contradict each other - the status log says a key was resolved outright while
# the task held for the captain is still open. Nothing here closes anything; the
# section exists because posting the resolution alone reads as complete on the
# status side, so the durable record can keep saying the captain owes an answer
# with no warning at all. bin/fm-captain-hold.sh's `diverged` owns which pairs
# count and why; this prints what it reports.
#
# Bounded and silent like OPEN DECISIONS above: nothing prints when the two
# records agree, which is the common case. If tasks-axi is unavailable, the
# guard cannot read the structured record and stays silent. A guard failure
# never changes the drain's exit status - a supervision turn must still present
# its wakes when the backlog tool is having a bad day.
print_record_divergence_section() {
  local diverged task origin key title line shown=0 omitted=0 bound
  local output='' used=0 bytes item_bytes=220 global_bytes=2000

  # Apply bin/fm-timeout-lib.sh's bound contract, defaulting a bad override.
  bound=${FM_DIVERGENCE_TIMEOUT:-20}
  case "$bound" in ''|*[!0-9]*|0) bound=20 ;; esac

  # Bounded, because this runs at the top of every supervision turn: a backlog
  # tool having a bad day must cost the drain a few seconds at worst, never the
  # presentation of the wakes it exists to deliver.
  diverged=$(fm_run_timed "$bound" "$SCRIPT_DIR/fm-captain-hold.sh" diverged 2>/dev/null) || return 0
  [ -n "$diverged" ] || return 0

  while IFS=$(printf '\t') read -r task origin key title; do
    [ -n "$task" ] || continue
    line="$task [key=$key] reads resolved in $origin's status log but is still held for the captain"
    [ -z "$title" ] || line="$line: $title"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$diverged
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'RECORD DIVERGENCE (answered in the status log, still held in the backlog - nothing was closed automatically):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'RECORD DIVERGENCE: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  # Both directions, deliberately. The status resolution is not proof the
  # captain ruled: a call can dissolve, or turn out to have been a question of
  # fact. Reconcile with what actually happened - never by closing on the
  # strength of this line.
  printf 'RECORD DIVERGENCE: reconcile each one - record the captain'"'"'s own words with bin/fm-captain-hold.sh answer <task> --decision-file <path>, or re-open the status decision when that resolution was not the captain'"'"'s word.\n' || return 1
}

# Print BRANCH OUTCOMES: what the supervision host's session recorded since
# main last drained (docs/supervision-host.md "Captain outcomes"). Off Pi this
# presentation is what the Pi branch's transcript entries are. It runs only for
# main, only where fm_supervision_host_outcomes_drained holds (the Pi branch
# extension owns this path on Pi), and never while an away record exists,
# because those outcomes wait for the return; quiet mode's record is a present
# captain (bin/fm-afk-contract.sh AWAY OR QUIET). Bounded, and silent when
# nothing is new or unprocessed.
#   - Captain outcomes come first and never wait behind routine ones. Every
#     unprocessed captain row is presented on every drain until main
#     acknowledges it, collapsed to one line per task: the task's newest
#     presented summary, naming how many unprocessed captain outcomes it
#     carries, with tasks in order of their oldest unprocessed row. The byte
#     cap presents only the oldest contiguous run of captain rows and counts
#     the newer ones it holds back, so the printed bin/fm-branch-outcome.sh
#     mark-processed target, the newest presented row, acknowledges exactly
#     what was presented and always at least the oldest row. An unprocessed
#     captain row is never adopted as processed, so a home that opts in
#     mid-session cannot lose its first captain outcome. Each line names how
#     long ago its row was recorded (the store's "recordedAgo"), because a row
#     main never acknowledged can come back long after its situation settled
#     (after a harness or posture switch, or an upgrade whose earlier
#     presenter never advanced the read cursor), and the section asks main to
#     check the task's current state first and reply to the captain only
#     about outcomes still open, as if settled ones had never been listed,
#     then acknowledge every presented outcome, settled and open alike.
#   - Visible routine outcomes are listed once, for awareness, the way the Pi
#     branch's routine notes reach main's transcript without a turn; silent
#     routine outcomes never appear. The newest visible rows that fit a byte
#     cap are listed, and older visible rows collapse into a count, since
#     bin/fm-branch-outcome.sh list keeps them all.
# Once the section is printed, the store's read cursor advances through every
# presented row, which is what lets mark-processed accept main's
# acknowledgement and keeps a routine row from repeating; a drain stopped
# before it prints leaves every row unread. The budgets count bytes. When jq is
# missing, the store cannot be read or projected, the section cannot be printed, or its read
# cursor cannot advance, the section says so on stderr and fails, and the drain exits
# nonzero after the rest of its presentation, so a caller such as the return
# (bin/fm-afk-return.sh) keeps its catch-up gated instead of clearing over
# outcomes a later drain would present again.
print_branch_outcomes_section() {
  local config rows through captain routine line seq task task_line target i
  local text='' used=0 shown=0 held=0 bytes item_bytes=600 captain_bytes=4000 routine_bytes=2000
  local routine_lines='' routine_count=0 routine_shown=0
  local -a captain_tasks=() captain_lines=() captain_line_bytes=()
  [ "$ACTOR" = main ] || return 0
  config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  fm_supervision_host_outcomes_drained "$config" || return 0
  [ -s "$STATE/branch-outcomes.jsonl" ] || return 0
  ! fm_afk_contract_away_present "$STATE" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES SKIPPED: jq is not installed, so the outcome store cannot be presented; nothing was marked read, and these outcomes are presented once jq is back.\n' >&2
    return 1
  fi
  if ! rows=$("$SCRIPT_DIR/fm-branch-outcome.sh" present 2>/dev/null); then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be read safely; repair it before relying on this section.\n' >&2
    return 1
  fi
  [ -n "$rows" ] || return 0
  if ! through=$(printf '%s\n' "$rows" | jq -s 'map(select(.unread) | .seq) | max // 0' 2>/dev/null) \
    || ! captain=$(printf '%s\n' "$rows" | jq -rs '
      map(select(.verdict == "captain")) | sort_by(.seq)
      | reduce .[] as $r ({count: {}, lines: []};
          .count[$r.task] += 1
          | .lines += ["\($r.seq)\t\($r.task)\t[seq \($r.seq)\(if .count[$r.task] > 1 then ", newest of \(.count[$r.task]) for this task" else "" end), recorded \($r.recordedAgo) ago] \($r.task): \($r.summary | gsub("[\t\n\r]"; " "))"])
      | .lines[]' 2>/dev/null) \
    || ! routine=$(printf '%s\n' "$rows" | jq -rs 'map(select(.unread and .verdict == "routine" and .silent != true)) | sort_by(.seq) | reverse | .[]
      | "[seq \(.seq)] \(.task): \(.summary | gsub("[\t\n\r]"; " "))"' 2>/dev/null) \
    || case "$through" in ''|*[!0-9]*) true ;; *) false ;; esac; then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be projected safely; nothing was marked read, so these outcomes are presented again on the next drain.\n' >&2
    return 1
  fi

  target=0
  while IFS=$(printf '\t') read -r seq task task_line; do
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    if [ "$held" -gt 0 ]; then
      held=$((held + 1))
      continue
    fi
    cap_outcome_line "$task_line" $((item_bytes - 1))
    i=0
    while [ "$i" -lt "$shown" ] && [ "${captain_tasks[$i]}" != "$task" ]; do i=$((i + 1)); done
    bytes=$(( used + OUTCOME_LINE_BYTES + 1 ))
    [ "$i" -eq "$shown" ] || bytes=$(( bytes - captain_line_bytes[i] - 1 ))
    if [ "$bytes" -gt "$captain_bytes" ]; then
      held=1
      continue
    fi
    captain_tasks[i]=$task
    captain_lines[i]=$OUTCOME_LINE
    captain_line_bytes[i]=$OUTCOME_LINE_BYTES
    [ "$i" -lt "$shown" ] || shown=$((shown + 1))
    used=$bytes
    target=$seq
  done <<ROWS
$captain
ROWS
  if [ "$shown" -gt 0 ]; then
    text="BRANCH OUTCOMES (captain outcomes the supervision session recorded for you, one line per task, oldest first; each says what was true when it was recorded, so check the task's current state first, including its still-open decisions listed above under OPEN DECISIONS, and sort them into still open and already settled, such as a decision since answered, a PR since merged, or a task since finished - process the still-open ones as firstmate: tell the captain, land or merge what is ready, answer or escalate a decision, or act on a blocker; your reply to the captain covers only those, as if the settled ones had never been listed, and a settled one needs only the acknowledgement):
"
    for line in "${captain_lines[@]}"; do
      text="$text$line
"
    done
    [ "$held" -eq 0 ] || text="${text}BRANCH OUTCOMES: $held newer captain outcome(s) are held back (byte cap); they follow on the next drain once these are acknowledged
"
    text="${text}BRANCH OUTCOMES: after processing them run bin/fm-branch-outcome.sh mark-processed --through $target; until then every drain presents them again
"
  fi

  used=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    routine_count=$((routine_count + 1))
  done <<ROWS
$routine
ROWS
  # Newest first against the cap, printed oldest first.
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    cap_outcome_line "$line" $((item_bytes - 1))
    bytes=$(( OUTCOME_LINE_BYTES + 1 ))
    [ $((used + bytes)) -le "$routine_bytes" ] || break
    routine_lines="$OUTCOME_LINE
$routine_lines"
    used=$((used + bytes))
    routine_shown=$((routine_shown + 1))
  done <<ROWS
$routine
ROWS
  if [ "$routine_count" -gt 0 ]; then
    text="${text}BRANCH OUTCOMES, ROUTINE (handled by the supervision session since your last drain; for your awareness, nothing to acknowledge):
"
    [ "$routine_shown" -eq "$routine_count" ] || text="${text}($((routine_count - routine_shown)) earlier routine outcome(s) not shown; bin/fm-branch-outcome.sh list keeps them)
"
    text="$text$routine_lines"
  fi
  if [ -n "$text" ]; then
    printf '%s' "$text" || return 1
  fi
  [ "$through" -gt 0 ] || return 0
  if ! "$SCRIPT_DIR/fm-branch-outcome.sh" mark-read --through "$through" >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES: the store could not record this presentation, so these outcomes are presented again on the next drain and an acknowledgement above is refused until then.\n' >&2
    return 1
  fi
}

# BRANCH OUTCOMES' per-item cut: the shared digest marker in place of the
# tail once the line passes <max> bytes, cut bytewise whatever the caller's
# locale and backed off to the last whole UTF-8 character, so a multibyte
# summary keeps the section inside its byte budgets and stays valid text. Sets
# OUTCOME_LINE and OUTCOME_LINE_BYTES.
cap_outcome_line() {  # <line> <max-bytes>
  local LC_ALL=C line=$1 max=$2 keep body tail rest need
  if [ "${#line}" -le "$max" ]; then
    OUTCOME_LINE=$line
    OUTCOME_LINE_BYTES=${#line}
    return 0
  fi
  keep=$((max - ${#FM_LINE_CAP_SUFFIX}))
  [ "$keep" -ge 0 ] || keep=0
  body=${line:0:keep}
  tail=${body##*[!$'\x80'-$'\xbf']}
  rest=${body%"$tail"}
  case "${rest: -1}" in
    [$'\xc0'-$'\xdf']) need=1 ;;
    [$'\xe0'-$'\xef']) need=2 ;;
    [$'\xf0'-$'\xf7']) need=3 ;;
    *) need=0 ;;
  esac
  [ "${#tail}" -ge "$need" ] || body=${rest%?}
  OUTCOME_LINE=$body$FM_LINE_CAP_SUFFIX
  OUTCOME_LINE_BYTES=${#OUTCOME_LINE}
}

print_status_sections() {
  local snapshot=${1:-} fully_presented=${2:-} acknowledged prepared
  if [ -z "$snapshot" ]; then snapshot=$(status_presentation_snapshot "$STATE") || return 1; fi
  [ -n "$snapshot" ] || return 0
  acknowledged=$(status_acknowledge_presented_snapshot "$STATE" "$snapshot" "$fully_presented") || return 1
  prepared=$(mktemp "$STATE/.status-presentation.prepared.XXXXXX") || return 1
  if ! {
    print_unread_status_section "$snapshot" \
      && print_status_outcome_backstop_section "$snapshot" \
      && print_open_decisions_section "$snapshot" \
      && print_record_divergence_section
  } > "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  # Prepare every section before presentation, but do not commit its receipt
  # until the prepared bytes reach stdout. If the consumer closes or fails,
  # leave the receipt behind so the next drain can recover the presentation.
  if ! command cat "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  if ! status_commit_presentation_snapshot "$STATE" "$acknowledged"; then
    rm -f -- "$prepared"
    return 1
  fi
  rm -f -- "$prepared"
}

print_status_presentation() {  # [<deduped-raw-rows>]
  local rows=${1:-} lock="$STATE/.status-presentation-lock" snapshot annotation_manifest fully_presented='' rc=0
  local lock_rc holder_pid
  if fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
    :
  else
    lock_rc=$?
    if [ "$lock_rc" -eq 124 ]; then
      holder_pid=${FM_LOCK_HELD_PID:-unknown}
      printf 'STATUS PRESENTATION SKIPPED: lock remains held by live pid %s after %ss; retry on the next drain.\n' \
        "$holder_pid" "$PRESENTATION_LOCK_TIMEOUT"
    else
      printf 'wake drain: status presentation lock could not be acquired safely\n' >&2
    fi
    return 1
  fi
  snapshot=$(status_presentation_snapshot "$STATE") || {
    printf 'STATUS PRESENTATION INCOMPLETE: status snapshot could not be read.\n'
    rc=1
  }
  if [ "$rc" -eq 0 ] && [ -n "$rows" ]; then
    fm_wake_print_annotations "$rows" "$snapshot" || rc=1
    if [ "$rc" -eq 0 ]; then
      annotation_manifest=$(fm_wake_annotation_manifest "$rows") || rc=1
      fully_presented=$(printf '%s\n' "$annotation_manifest" | awk -F '\t' '$2 == "direct" { sub(/\.status$/, "", $1); print $1 }') || rc=1
    fi
  fi
  if [ "$rc" -eq 0 ] && [ -n "$snapshot" ]; then print_status_sections "$snapshot" "$fully_presented" || rc=1; fi
  fm_lock_release "$lock"
  return "$rc"
}

# shellcheck disable=SC2317,SC2329 # Invoked by trap handlers below.
cleanup() {
  local status=$?
  [ -z "$DRAIN_TMP" ] || rm -f -- "$DRAIN_TMP" 2>/dev/null || true
  [ -z "$DRAIN_VIEW_TMP" ] || rm -f -- "$DRAIN_VIEW_TMP" 2>/dev/null || true
  [ -z "$ACK_ROWS_TMP" ] || rm -f -- "$ACK_ROWS_TMP" 2>/dev/null || true
  [ -z "$ACK_TAKE_TMP" ] || rm -f -- "$ACK_TAKE_TMP" 2>/dev/null || true
  if [ "$DRAIN_LOCK_HELD" = true ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  fi
  exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$ACK_THROUGH" ]; then
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
elif fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT"; then
  :
else
  lock_rc=$?
  if [ "$lock_rc" -eq 124 ]; then
    printf 'WAKE DRAIN SKIPPED: queue lock remains held by live pid %s after %ss; retry on the next drain.\n' \
      "${FM_LOCK_HELD_PID:-unknown}" "$PRESENTATION_LOCK_TIMEOUT"
    exit 0
  fi
  printf 'wake drain: queue lock could not be acquired safely\n' >&2
  exit 1
fi
DRAIN_LOCK_HELD=true
rotate_scratch_locked
[ "$ACTOR" = branch ] || reclaim_stale_branch_grant_locked || exit 1
[ "$ACTOR" != main ] || retire_unconsumable_rows_locked
[ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1

if [ -n "$ACK_THROUGH" ]; then
  if [ "$ACTOR" = branch ]; then
    PRESENTED_MAX=$(presented_max_row "$ELIGIBLE_ROWS_FILE") || exit 1
  else
    PRESENTED_MAX=$(presented_max_row "$MAIN_ROWS_FILE") || exit 1
  fi
  if [ "$ACTOR" = main ]; then
    # Preserve main's original whole-cutoff acknowledgement contract: a direct
    # or replayed main ack still owns every unreserved row through its cutoff,
    # so claim those again under the queue lock and none is stranded merely
    # because it was not present during the earlier drain. A row above the
    # cutoff arrived after presentation and was never shown to main, so it
    # stays unowned for whichever actor presents it next; claiming it here
    # would hand every later away-session wake back to main. A live branch
    # grant remains excluded by claim_main_rows_locked.
    claim_main_rows_locked "$ACK_THROUGH" || exit 1
    # A row a report or an action was started on (the report index names it,
    # by sequence and whole-row checksum, in a reserve or acted line) that
    # main's drain did not present stays queued: main clears such a row only
    # after it was shown, with its UNCERTAIN REPORT or REPORTED line, by its
    # next drain.
    drop_unshown_report_rows_locked || exit 1
  fi
  if [ "$ACTOR" = branch ]; then
    # An away-posture grant can name check-kind rows - the attended
    # partition's check/decision exclusions lift under the away record
    # (docs/pi-supervision-branch.md "Postures") - so a branch ack must retire
    # the inactive-outcome and notice receipts carried by the exact granted
    # sequences it consumes. Otherwise the receipt stays pending and every
    # later reconcile scan re-queues the same fingerprint. Attended, a grant
    # names no check row and both scans find nothing.
    # Only the granted rows a named report covers are consumed, so only
    # their receipts are retired. The set is kept in memory, because the lock
    # is dropped below and a starting drain sweeps this script's scratch files.
    branch_grant_unchanged_locked "$ACK_GRANT" || exit 1
    branch_reports_known_locked || exit 1
    # A report interrupted between saving and covering is finished first, so
    # its alert is consumed once without a second report.
    finish_reports_locked
    ACK_COVERED=$(answered_rows_locked) || exit 1
    write_ack_rows_locked || exit 1
    ACK_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-outcome:' "$ACK_ROWS_TMP") || exit 1
    ACK_NOTICE_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-reconcile:' "$ACK_ROWS_TMP") || exit 1
    rm -f -- "$ACK_ROWS_TMP"
    ACK_ROWS_TMP=
  else
    if { [ -e "$MAIN_ROWS_FILE" ] || [ -L "$MAIN_ROWS_FILE" ]; } \
      && ! rows_file_valid "$MAIN_ROWS_FILE"; then
      echo "wake drain: main acknowledgement has an invalid presented-row claim" >&2
      exit 1
    fi
    ACK_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-outcome:' "$MAIN_ROWS_FILE") || exit 1
    ACK_NOTICE_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-reconcile:' "$MAIN_ROWS_FILE") || exit 1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  case "${FM_WAKE_DRAIN_TEST_DELAY_IN_ACK:-0}" in
    0|''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_DRAIN_TEST_DELAY_IN_ACK" ;;
  esac
  if ! acknowledge_inactive_outcomes acknowledge "$ACK_FINGERPRINTS" \
    || ! acknowledge_inactive_outcomes acknowledge-notice "$ACK_NOTICE_FINGERPRINTS"; then
    echo "wake drain: inactive outcome receipt could not be recorded safely" >&2
    exit 1
  fi
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=true
  DRAIN_TMP=$(mktemp "$STATE/.wake-queue.ack.XXXXXX") || exit 1
  chmod 0600 "$DRAIN_TMP" || exit 1
  if [ "$ACTOR" = branch ]; then
    require_branch_eligible_rows || exit 1
    # The lock was dropped while the receipts were retired: consume only rows
    # still under the same grant, still queued and still bound, each compared
    # as the whole row read before, never by its sequence alone.
    branch_grant_unchanged_locked "$ACK_GRANT_NOW" || exit 1
    ACK_TAKE_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || exit 1
    answered_rows_locked > "$ACK_TAKE_TMP" || exit 1
    ACK_COVERED=$(printf '%s\n' "$ACK_COVERED" | awk -v still_rows="$ACK_TAKE_TMP" '
      BEGIN { while ((getline line < still_rows) > 0) still[line] = 1 }
      $0 != "" && ($0 in still)
    ') || exit 1
    write_ack_rows_locked || exit 1
    # Delete a row only when its sequence is <= cutoff, it is named in the
    # extension's eligible snapshot, AND a report id this acknowledgement
    # names covers it whole; every other row - including one whose
    # sequence is below cutoff but not in the snapshot - is kept untouched.
    # A granted row at or below the cutoff with no saved outcome stays queued
    # and granted, and the acknowledgement names it. The bound set is the one
    # read above, before the receipts were retired.
    UNREPORTED_ROWS=$(awk -F '\t' -v cutoff="$ACK_THROUGH" -v seqs="$ELIGIBLE_ROWS_FILE" -v done_rows="$ACK_ROWS_TMP" '
      BEGIN {
        while ((getline line < seqs) > 0) if (line ~ /^[0-9]+$/) keep[line] = 1
        while ((getline line < done_rows) > 0) covered[line] = 1
      }
      NF >= 5 && $2 ~ /^[0-9]+$/ && $2 <= cutoff && ($2 in keep) && !($2 in covered) { printf "%s%s", sep, $2; sep = " " }
    ' "$FM_WAKE_QUEUE") || exit 1
    : > "$ACK_TAKE_TMP" || exit 1
    [ -z "$ACK_COVERED" ] || printf '%s\n' "$ACK_COVERED" > "$ACK_TAKE_TMP" || exit 1
    awk -v take_rows="$ACK_TAKE_TMP" '
      BEGIN { while ((getline line < take_rows) > 0) take[line] = 1 }
      !($0 in take) { print }
    ' "$FM_WAKE_QUEUE" > "$DRAIN_TMP" || exit 1
    rm -f -- "$ACK_TAKE_TMP"
    ACK_TAKE_TMP=
    fm_wake_commit_secondmate_stall_receipts_through "$ACK_THROUGH" "$ACK_ROWS_TMP" || {
      echo "wake drain: secondmate stall receipt could not be recorded safely" >&2
      exit 1
    }
  else
    awk -F '\t' -v cutoff="$ACK_THROUGH" -v seqs="$MAIN_ROWS_FILE" '
      BEGIN { while ((getline line < seqs) > 0) owned[line]=1 }
      NF < 5 || $2 !~ /^[0-9]+$/ || $2 > cutoff || !($2 in owned) { print }
    ' "$FM_WAKE_QUEUE" > "$DRAIN_TMP" || exit 1
    fm_wake_commit_secondmate_stall_receipts_through "$ACK_THROUGH" "$MAIN_ROWS_FILE" || {
      echo "wake drain: secondmate stall receipt could not be recorded safely" >&2
      exit 1
    }
  fi
  HANDOFF_ACK=
  if [ "$ACTOR" = main ] && [ -f "$STATE/.supervision-handoff-pending" ]; then
    HANDOFF_TOKEN=$(cat "$STATE/.supervision-handoff-pending") || exit 1
    if awk -F '\t' -v key="supervision-handoff:$HANDOFF_TOKEN" '$3 == "check" && $4 == key { found=1 } END { exit !found }' "$FM_WAKE_QUEUE" \
      && ! awk -F '\t' -v key="supervision-handoff:$HANDOFF_TOKEN" '$3 == "check" && $4 == key { found=1 } END { exit !found }' "$DRAIN_TMP"; then
      HANDOFF_ACK=$HANDOFF_TOKEN
    fi
  fi
  ACK_REMOVED=$(( $(awk 'END { print NR }' "$FM_WAKE_QUEUE") - $(awk 'END { print NR }' "$DRAIN_TMP") ))
  if [ ! -s "$DRAIN_TMP" ]; then
    fm_recovery_marker_ack "$RECOVERY_MARKER" "$ACK_GENERATION"
    RECOVERY_ACK_STATUS=$?
    case "$RECOVERY_ACK_STATUS" in
      0) ;;
      3) RECOVERY_ACK_MOVED=true ;;
      *)
        echo "wake drain: recovery episode could not be retired safely; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command" >&2
        exit 1
        ;;
    esac
  else
    fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
    RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
    if [ "${RECOVERY_MARKER_TOKEN##*:}" != "$ACK_GENERATION" ]; then
      RECOVERY_ACK_MOVED=true
    fi
  fi
  if [ "$ACTOR" = branch ] && ! record_consumed_rows_locked; then
    echo "wake drain: the report index could not record what this acknowledgement consumes, so nothing was acknowledged" >&2
    exit 1
  fi
  if ! _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
    echo "wake drain: acknowledged wakes could not be consumed safely" >&2
    exit 1
  fi
  DRAIN_TMP=
  if [ -n "$HANDOFF_ACK" ] && [ "$(cat "$STATE/.supervision-handoff-pending" 2>/dev/null)" = "$HANDOFF_ACK" ]; then
    rm -f "$STATE/.supervision-handoff-pending" || exit 1
  fi
  if [ "$ACTOR" = branch ]; then
    consume_named_rows_locked "$ELIGIBLE_ROWS_FILE" "$ACK_ROWS_TMP" || exit 1
    rm -f -- "$ACK_ROWS_TMP"
    ACK_ROWS_TMP=
  else
    consume_actor_rows_locked "$MAIN_ROWS_FILE" "$ACK_THROUGH" || exit 1
    consume_actor_rows_locked "$MAIN_PRESENTED_FILE" "$ACK_THROUGH" || exit 1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  if [ -n "$UNREPORTED_ROWS" ]; then
    printf 'wake drain: row(s) %s have no saved report among the report ids this acknowledgement names, so they stay queued: report each with the report surface your instructions name (naming the row when the wake holds several), then run this acknowledgement again with --report <id> for every report it printed\n' \
      "$UNREPORTED_ROWS" >&2
    exit 3
  fi
  if [ "$ACK_REMOVED" -eq 0 ] && [ "$PRESENTED_MAX" -gt "$ACK_THROUGH" ]; then
    # Nothing at or below the cutoff was this actor's to consume, while a
    # presented row above it is still waiting: the caller acknowledged an
    # earlier wake, not the one it is handling. Say so, and name the exact
    # command for the current wake, so the remedy is never "drain again" (which
    # re-presents the same row and invites the same stale acknowledgement).
    # The generation is the marker's current one; only a retired marker cannot
    # be named because the next drain opens a fresh generation for it.
    case "$RECOVERY_MARKER_TOKEN" in
      pending:*|announced:*)
        # A branch acknowledgement reaching here named the current grant.
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: run bin/fm-wake-drain.sh %s--ack-through %s --recovery-generation %s after handling it\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" "${ACK_GRANT:+--grant $ACK_GRANT }$(for id in $ACK_REPORTS; do printf -- '--report %s ' "$id"; done)" "$PRESENTED_MAX" "${RECOVERY_MARKER_TOKEN##*:}" >&2
        ;;
      *)
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: re-run bin/fm-wake-drain.sh and use the WAKE_ACK_REQUIRED command it prints\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" >&2
        ;;
    esac
  elif [ "$RECOVERY_ACK_MOVED" = true ]; then
    printf 'wake drain: acknowledged wakes through %s (%s row(s) consumed), but a newer recovery episode is pending; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command\n' \
      "$ACK_THROUGH" "$ACK_REMOVED" >&2
  fi
  exit 0
fi

if [ ! -s "$FM_WAKE_QUEUE" ]; then
  : > "$FM_WAKE_QUEUE"
  fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
  RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  case "$RECOVERY_MARKER_TOKEN" in
    pending:downtime:*|announced:downtime:*)
      fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
        echo "wake drain: decision recovery could not begin handling safely" >&2
        exit 1
      }
      RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
      RECOVERY_ACK_REQUIRED=true
      ;;
    pending:handling:*|announced:handling:*) RECOVERY_ACK_REQUIRED=true ;;
  esac
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  (print_status_presentation) || true
  print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
  if [ "$RECOVERY_ACK_REQUIRED" = true ]; then
    printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through 0 --recovery-generation %s\n' "${RECOVERY_MARKER_TOKEN##*:}" >&2
  fi
  assert_watcher_liveness
  exit "$BRANCH_OUTCOMES_RC"
fi

if [ "$ACTOR" = main ]; then
  if [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ]; then
    require_branch_eligible_rows || exit 1
  fi
  claim_main_rows_locked || exit 1
  if [ ! -s "$MAIN_ROWS_FILE" ]; then
    # Every remaining row is reserved by the live branch grant, which presents
    # and acknowledges them itself. Say so rather than exiting silently: a
    # drain that prints nothing while the queue is visibly non-empty reads as a
    # lost wake, and leaves the caller with no idea who owns what is queued.
    print_branch_held_notice
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    (print_status_presentation) || true
    print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
    assert_watcher_liveness
    exit "$BRANCH_OUTCOMES_RC"
  fi
fi

fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
if [ -z "$RECOVERY_MARKER_TOKEN" ]; then
  if [ -e "$RECOVERY_MARKER" ] || [ -L "$RECOVERY_MARKER" ]; then
    echo "wake drain: durable wakes have invalid recovery state" >&2
    exit 1
  fi
  fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
    echo "wake drain: legacy durable wakes could not be adopted safely" >&2
    exit 1
  }
elif [ "${RECOVERY_MARKER_TOKEN%%:*}" = acked ]; then
  fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
    echo "wake drain: durable wakes could not enter a fresh recovery generation" >&2
    exit 1
  }
fi
fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
  echo "wake drain: durable wakes could not begin handling safely" >&2
  exit 1
}
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN

# Finish any interrupted report before presenting, so an answered alert reads
# as answered and its report id is named on the acknowledgement below.
finish_reports_locked
DRAIN_VIEW_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || exit 1
if [ "$ACTOR" = branch ]; then
  ACTOR_ROWS_FILE=$ELIGIBLE_ROWS_FILE
else
  ACTOR_ROWS_FILE=$MAIN_ROWS_FILE
fi
awk -F '\t' -v seqs="$ACTOR_ROWS_FILE" '
  BEGIN { while ((getline line < seqs) > 0) keep[line]=1 }
  NF >= 5 && ($2 in keep)
' "$FM_WAKE_QUEUE" > "$DRAIN_VIEW_TMP" || exit 1
RAW_ROWS=$(fm_wake_print_deduped "$DRAIN_VIEW_TMP") || exit "$?"
rm -f -- "$DRAIN_VIEW_TMP" || exit 1
DRAIN_VIEW_TMP=
ACK_THROUGH=$(printf '%s\n' "$RAW_ROWS" | awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print (max == "" ? 0 : max) }') || exit 1
case "${FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT:-0}" in
  0) ;;
  ''|*[!0-9]*) ;;
  *) sleep "$FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT" ;;
esac
if [ -n "$RAW_ROWS" ]; then
  printf '%s\n' "$RAW_ROWS" || exit "$?"
  print_report_state_locked
fi
fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
case "$RECOVERY_MARKER_TOKEN" in
  pending:*|announced:*|acked:*) ;;
  *) echo "wake drain: durable wakes have no recovery generation" >&2; exit 1 ;;
esac
# Record main's rows as presented only once their acknowledgement line is out;
# a failed print or record only keeps the guard on its ordinary drain warning.
# The branch's command names its grant (branch_grant_unchanged_locked), first,
# so every reader of the line's --ack-through and --recovery-generation tail
# reads it unchanged.
PRESENTED_GRANT=
if [ "$ACTOR" = branch ]; then
  PRESENTED_GRANT=$(fm_wake_branch_grant_token_locked "$BRANCH_TASKS_FILE" "$ELIGIBLE_OWNER_FILE" 2>/dev/null) || PRESENTED_GRANT=
  [ -z "$PRESENTED_GRANT" ] || PRESENTED_GRANT="--grant $PRESENTED_GRANT "
  # A report already saved and covering a presented row (an earlier turn
  # reported, then stopped before acknowledging) is named, so this turn's
  # acknowledgement consumes it without a second report.
  for id in $(fm_wake_report_answering_ids_locked "$REPORT_INDEX_FILE" "$OUTCOME_STORE_FILE" "$(live_record_locked)" "$ELIGIBLE_ROWS_FILE" 2>/dev/null); do
    PRESENTED_GRANT="$PRESENTED_GRANT--report $id "
  done
fi
if printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh %s--ack-through %s --recovery-generation %s\n' \
  "$PRESENTED_GRANT" "$ACK_THROUGH" "${RECOVERY_MARKER_TOKEN##*:}" >&2 && [ "$ACTOR" = main ]; then
  record_main_presented_rows_locked || rm -f -- "$MAIN_PRESENTED_FILE" || true
fi
fm_lock_release "$FM_WAKE_QUEUE_LOCK"
DRAIN_LOCK_HELD=false

(print_status_presentation "$RAW_ROWS") || true
print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
if [ "$ACTOR" = main ] && [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/wake-packet" ] \
  && DRAIN_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-wake-packet.XXXXXX"); then
  if fm_run_timed 4 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-wake-packet.sh" <<< "$RAW_ROWS" > "$DRAIN_TMP" 2>/dev/null; then
    command cat "$DRAIN_TMP" || true
  fi
  rm -f -- "$DRAIN_TMP"
  DRAIN_TMP=
fi
assert_watcher_liveness
exit "$BRANCH_OUTCOMES_RC"
