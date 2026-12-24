#!/usr/bin/env bash
# tests/fm-wake-one-remover.test.sh - the one remover for queued alerts.
# A queued row leaves the wake queue only when main's drain presented it (with
# its content and task recorded then) or its own report is saved under a
# reservation that recorded its id, content and task, and in both cases its
# task still matches now. Every step that blocks past its wait, fails, finds
# its record missing or unreadable, or finds the row, task or grant changed
# removes nothing and says why. docs/watcher-continuity.md "One remover" owns
# the contract; bin/fm-wake-lib.sh fm_wake_remove_rows_locked is the remover.
#
# Run one test by naming it: bash tests/fm-wake-one-remover.test.sh <test>...
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
LIB="$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-one-remover-tests)

# --- helpers ------------------------------------------------------------------

queued() {  # <state> <seq>: 0 while a row with that sequence is queued
  awk -F '\t' -v seq="$2" '$2 == seq { found = 1 } END { exit !found }' "$1/.wake-queue" 2>/dev/null
}

drain_as() {  # <state> <main|branch> <out> <err>
  if [ "$2" = branch ]; then
    FM_STATE_OVERRIDE="$1" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$3" 2> "$4"
  else
    FM_STATE_OVERRIDE="$1" "$DRAIN" > "$3" 2> "$4"
  fi
}

ack_seq() { sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*$/\1/p' "$1"; }
ack_gen() { sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$1"; }

# ack_as <state> <main|branch> <seq> <generation> <err>: run one acknowledgement
# with a bounded remover lock wait, under a 20s watchdog so a blocked
# acknowledgement fails the test instead of hanging it. Returns 124 when the
# watchdog had to stop it.
ack_as() {
  local state=$1 actor=$2 seq=$3 generation=$4 err=$5 pid i
  if [ "$actor" = branch ]; then
    FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch FM_WAKE_REMOVE_LOCK_TIMEOUT=2 \
      FM_WAKE_REMOVE_STORE_TIMEOUT=2 "$DRAIN" --ack-through "$seq" --recovery-generation "$generation" \
      > /dev/null 2> "$err" &
  else
    FM_STATE_OVERRIDE="$state" FM_WAKE_REMOVE_LOCK_TIMEOUT=2 FM_WAKE_REMOVE_STORE_TIMEOUT=2 \
      "$DRAIN" --ack-through "$seq" --recovery-generation "$generation" > /dev/null 2> "$err" &
  fi
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 200 ]; then
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}

prune_as() {  # <state> <task> <target> <err>: task cleanup's removal, bounded like ack_as
  local pid i
  FM_STATE_OVERRIDE="$1" FM_WAKE_REMOVE_LOCK_TIMEOUT=2 FM_WAKE_REMOVE_STORE_TIMEOUT=2 \
    bash -c '. "$1"; fm_wake_queue_prune_task "$2" "$3" "$4"' _ "$LIB" "$1" "$2" "$3" 2> "$4" &
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 200 ]; then
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}

# main_presents <dir> <state>: run main's drain; sets SEQ and GEN from its
# acknowledgement line.
main_presents() {
  drain_as "$2" main "$1/main.out" "$1/main.err" || fail "main drain failed: $(cat "$1/main.err")"
  SEQ=$(ack_seq "$1/main.err")
  GEN=$(ack_gen "$1/main.err")
  [ -n "$SEQ" ] && [ -n "$GEN" ] || fail "main drain printed no acknowledgement: $(cat "$1/main.err")"
}

# branch_turn <dir> <state> <generation> <seq>...: activate and publish a branch
# grant for the rows, then run the branch drain; sets SEQ and GEN.
branch_turn() {
  local dir=$1 state=$2 generation=$3
  shift 3
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" "$generation" || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish "$generation" "$@" || fail "branch grant publication failed"
  drain_as "$state" branch "$dir/branch.out" "$dir/branch.err" || fail "branch drain failed: $(cat "$dir/branch.err")"
  SEQ=$(ack_seq "$dir/branch.err")
  GEN=$(ack_gen "$dir/branch.err")
  [ -n "$SEQ" ] && [ -n "$GEN" ] || fail "branch drain printed no acknowledgement: $(cat "$dir/branch.err")"
}

# branch_reports <state> <task>: save one branch report through the reservation
# path both report surfaces use.
branch_reports() {
  FM_STATE_OVERRIDE="$1" "$GRANT" report --task "$2" -- --verdict routine --summary "handled $2" \
    > "$1/../report.out" 2> "$1/../report.err" \
    || fail "branch report for $2 failed: $(cat "$1/../report.err")"
}

refused() {  # <err-file> <what>: the step must say which row it kept and why
  grep -Fq 'kept row' "$1" || fail "$2: the step did not report the row it kept: $(cat "$1")"
}

hold_lock() {  # <lockdir>: a live foreign holder (this test shell)
  mkdir "$1" || fail "could not take $1"
  printf '%s\n' "$$" > "$1/pid"
}

release_held_lock() { rm -rf -- "$1"; }

# --- (a) and (b) ---------------------------------------------------------------

# (a) A row that arrives after main's drain was never shown to main. A direct
# acknowledgement through any cutoff, including one that covers the new row,
# must leave it queued.
test_main_ack_never_removes_a_row_its_drain_never_presented() {
  local dir state
  dir=$(make_case main-never-presented); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  main_presents "$dir" "$state"
  append_wake "$state" signal "task-b.status" "signal: task-b" || fail "late append failed"
  queued "$state" 2 || fail "fixture: the late row was not queued"
  ack_as "$state" main 2 "$GEN" "$dir/ack.err" || fail "main acknowledgement failed: $(cat "$dir/ack.err")"
  queued "$state" 1 && fail "main's acknowledgement left the row it was shown"
  queued "$state" 2 || fail "main's acknowledgement removed a row its drain never presented"
  pass "(a) main's acknowledgement never removes a row its drain never presented"
}

# (b) Cleanup of task-a must not remove a row whose task changed after it was
# queued: the endpoint the stale row names now belongs to task-b.
test_cleanup_keeps_a_row_whose_task_changed() {
  local dir state
  dir=$(make_case cleanup-task-changed); state="$dir/state"
  printf 'window=win-1\nproject=demo\n' > "$state/task-a.meta"
  append_wake "$state" stale "win-1" "stale: win-1" || fail "append failed"
  main_presents "$dir" "$state"
  printf 'window=win-9\nproject=demo\n' > "$state/task-a.meta"
  printf 'window=win-1\nproject=demo\n' > "$state/task-b.meta"
  prune_as "$state" task-a win-1 "$dir/prune.err"
  queued "$state" 1 || fail "cleanup removed a row whose task changed after it was queued"
  refused "$dir/prune.err" "cleanup after a task change"
  pass "(b) cleanup keeps a row whose task changed after it was queued"
}

# --- seam: the drain record read --------------------------------------------

test_drain_record_missing_removes_nothing() {
  local dir state
  dir=$(make_case drain-record-missing); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  main_presents "$dir" "$state"
  rm -f "$state/.main-presented-evidence"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "main's acknowledgement removed a row with no presentation record"
  refused "$dir/ack.err" "missing presentation record"
  pass "seam drain record: a missing presentation record removes nothing"
}

test_drain_record_unreadable_removes_nothing() {
  local dir state
  dir=$(make_case drain-record-unreadable); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  main_presents "$dir" "$state"
  printf 'not a presentation record\n' > "$state/.main-presented-evidence"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "main's acknowledgement removed a row on a malformed presentation record"
  refused "$dir/ack.err" "malformed presentation record"
  [ -e "$state/.main-presented-evidence" ] || fail "fixture: record vanished"
  printf 'x\n' > "$dir/probe" && chmod 000 "$dir/probe"
  if ! cat "$dir/probe" >/dev/null 2>&1; then
    main_presents "$dir" "$state"
    chmod 000 "$state/.main-presented-evidence"
    ack_as "$state" main "$SEQ" "$GEN" "$dir/ack2.err"
    chmod 600 "$state/.main-presented-evidence"
    queued "$state" 1 || fail "main's acknowledgement removed a row on an unreadable presentation record"
    refused "$dir/ack2.err" "unreadable presentation record"
  fi
  pass "seam drain record: a malformed or unreadable presentation record removes nothing"
}

test_drain_record_for_another_session_removes_nothing() {
  local dir state
  dir=$(make_case drain-record-session); state="$dir/state"
  printf 'session-one\n' > "$state/.lock-session"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  main_presents "$dir" "$state"
  printf 'session-two\n' > "$state/.lock-session"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "a new session's acknowledgement removed a row only the earlier session was shown"
  refused "$dir/ack.err" "presentation to another session"
  pass "seam drain record: a row shown to another session is not removed"
}

test_drain_record_row_changed_removes_nothing() {
  local dir state tmp
  dir=$(make_case drain-record-row-changed); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a first" || fail "append failed"
  main_presents "$dir" "$state"
  # The same sequence now carries other content (a reused sequence).
  tmp="$dir/queue.new"
  awk -F '\t' 'BEGIN { OFS = "\t" } $2 == 1 { $5 = "signal: task-a second" } { print }' "$state/.wake-queue" > "$tmp"
  cat "$tmp" > "$state/.wake-queue"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "main's acknowledgement removed a row whose content changed since it was shown"
  refused "$dir/ack.err" "changed row"
  pass "seam drain record: a row whose content changed since presentation is not removed"
}

test_drain_record_task_changed_removes_nothing() {
  local dir state
  dir=$(make_case drain-record-task-changed); state="$dir/state"
  printf 'window=win-1\nproject=demo\n' > "$state/task-a.meta"
  append_wake "$state" stale "win-1" "stale: win-1" || fail "append failed"
  main_presents "$dir" "$state"
  printf 'window=win-9\nproject=demo\n' > "$state/task-a.meta"
  printf 'window=win-1\nproject=demo\n' > "$state/task-b.meta"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "main's acknowledgement removed a row whose task changed since it was shown"
  refused "$dir/ack.err" "changed task"
  pass "seam drain record: a row whose task changed since presentation is not removed"
}

# --- seam: the lock ---------------------------------------------------------

test_queue_lock_past_its_wait_removes_nothing() {
  local dir state rc
  dir=$(make_case queue-lock-wait); state="$dir/state"
  printf 'window=win-1\nproject=demo\n' > "$state/task-a.meta"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  append_wake "$state" stale "win-1" "stale: win-1" || fail "append failed"
  main_presents "$dir" "$state"
  hold_lock "$state/.wake-queue.lock"
  rc=0; ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err" || rc=$?
  [ "$rc" -ne 124 ] || { release_held_lock "$state/.wake-queue.lock"; fail "main's acknowledgement blocked on a held queue lock instead of giving up"; }
  [ "$rc" -ne 0 ] || { release_held_lock "$state/.wake-queue.lock"; fail "main's acknowledgement reported success while the queue lock was held"; }
  grep -Fq 'lock' "$dir/ack.err" || { release_held_lock "$state/.wake-queue.lock"; fail "the acknowledgement did not say the lock wait ran out: $(cat "$dir/ack.err")"; }
  rc=0; prune_as "$state" task-a win-1 "$dir/prune.err" || rc=$?
  release_held_lock "$state/.wake-queue.lock"
  [ "$rc" -ne 124 ] || fail "cleanup blocked on a held queue lock instead of giving up"
  grep -Fq 'lock' "$dir/prune.err" || fail "cleanup did not say the lock wait ran out: $(cat "$dir/prune.err")"
  if ! queued "$state" 1 || ! queued "$state" 2; then
    fail "a step that could not take the queue lock removed a row"
  fi
  pass "seam lock: a held queue lock past its wait removes nothing and says so"
}

# --- seam: the task check -----------------------------------------------------

test_task_check_ambiguous_or_unreadable_removes_nothing() {
  local dir state
  dir=$(make_case task-check-ambiguous); state="$dir/state"
  printf 'window=win-1\nproject=demo\n' > "$state/task-a.meta"
  append_wake "$state" stale "win-1" "stale: win-1" || fail "append failed"
  main_presents "$dir" "$state"
  # Two task records now claim the one endpoint: the row's task cannot be told.
  printf 'window=win-1\nproject=demo\n' > "$state/task-b.meta"
  ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "main's acknowledgement removed a row whose task cannot be told now"
  refused "$dir/ack.err" "ambiguous task"
  rm -f "$state/task-b.meta"
  main_presents "$dir" "$state"
  printf 'x\n' > "$dir/probe" && chmod 000 "$dir/probe"
  if ! cat "$dir/probe" >/dev/null 2>&1; then
    printf 'window=win-5\n' > "$state/task-c.meta"
    chmod 000 "$state/task-c.meta"
    ack_as "$state" main "$SEQ" "$GEN" "$dir/ack2.err"
    chmod 600 "$state/task-c.meta"
    queued "$state" 1 || fail "main's acknowledgement removed a row while task records could not be read"
    refused "$dir/ack2.err" "unreadable task records"
  fi
  pass "seam task check: an ambiguous or unreadable task check removes nothing"
}

# --- seam: the removal --------------------------------------------------------

test_failed_removal_removes_nothing() {
  local dir state
  dir=$(make_case removal-fails); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  main_presents "$dir" "$state"
  printf 'x\n' > "$dir/probe" && chmod 000 "$dir/probe"
  if cat "$dir/probe" >/dev/null 2>&1; then
    pass "seam removal: skipped (permissions are not enforced for this user)"
    return 0
  fi
  # The queue's directory refuses the replacement file; the lock lives outside
  # it, so the lock step itself still succeeds and only the removal fails.
  chmod 555 "$state"
  FM_WAKE_QUEUE_LOCK="$dir/queue.lock" ack_as "$state" main "$SEQ" "$GEN" "$dir/ack.err"
  chmod 755 "$state"
  queued "$state" 1 || fail "a failed removal still removed the row"
  grep -Fq 'kept' "$dir/ack.err" || fail "a failed removal did not say the rows stayed queued: $(cat "$dir/ack.err")"
  pass "seam removal: a removal that cannot be written removes nothing and says so"
}

# --- the branch: one report, its own rows -------------------------------------

test_branch_ack_without_a_saved_report_removes_nothing() {
  local dir state
  dir=$(make_case branch-no-report); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  branch_turn "$dir" "$state" gen-1 1
  ack_as "$state" branch "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 || fail "a branch acknowledgement removed a row with no saved report"
  refused "$dir/ack.err" "branch acknowledgement with no report"
  pass "a branch acknowledgement with no saved report removes nothing"
}

test_branch_ack_after_its_report_removes_its_row() {
  local dir state
  dir=$(make_case branch-report-clears); state="$dir/state"
  append_wake "$state" check "main-only.check.sh" "check: main-only" || fail "append failed"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  branch_turn "$dir" "$state" gen-1 2
  branch_reports "$state" task-a
  ack_as "$state" branch "$SEQ" "$GEN" "$dir/ack.err" || fail "branch acknowledgement failed: $(cat "$dir/ack.err")"
  queued "$state" 2 && fail "a branch acknowledgement after its saved report left the row queued"
  queued "$state" 1 || fail "a branch acknowledgement removed a row it was not granted"
  pass "a branch acknowledgement after its own saved report removes exactly its row"
}

test_report_for_one_alert_never_clears_the_other() {
  local dir state
  dir=$(make_case two-alert-grant); state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  append_wake "$state" signal "task-b.status" "signal: task-b" || fail "append failed"
  branch_turn "$dir" "$state" gen-1 1 2
  branch_reports "$state" task-a
  ack_as "$state" branch "$SEQ" "$GEN" "$dir/ack.err"
  queued "$state" 1 && fail "the report for task-a did not clear its own alert"
  queued "$state" 2 || fail "a report saved for task-a cleared task-b's alert"
  refused "$dir/ack.err" "the other alert"
  pass "two-alert grant: a report saved for one alert does not clear the other"
}

# --- seam: the reservation read ---------------------------------------------

reservation_case() {  # <name>: a granted, reported row; sets DIR STATE SEQ GEN
  DIR=$(make_case "$1"); STATE="$DIR/state"
  printf 'window=win-1\nproject=demo\n' > "$STATE/task-a.meta"
  append_wake "$STATE" stale "win-1" "stale: win-1" || fail "append failed"
  branch_turn "$DIR" "$STATE" gen-1 1
  branch_reports "$STATE" task-a
  [ -s "$STATE/.wake-reservations" ] || fail "the report wrote no reservation"
}

test_reservation_missing_removes_nothing() {
  reservation_case reservation-missing
  rm -f "$STATE/.wake-reservations"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row with no reservation record"
  refused "$DIR/ack.err" "missing reservation"
  pass "seam reservation: a missing reservation record removes nothing"
}

test_reservation_unreadable_removes_nothing() {
  reservation_case reservation-unreadable
  printf 'x\n' > "$DIR/probe" && chmod 000 "$DIR/probe"
  if cat "$DIR/probe" >/dev/null 2>&1; then
    printf 'garbage\n' > "$STATE/.wake-reservations"
  else
    chmod 000 "$STATE/.wake-reservations"
  fi
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  chmod 600 "$STATE/.wake-reservations"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row on an unreadable reservation record"
  refused "$DIR/ack.err" "unreadable reservation"
  pass "seam reservation: an unreadable reservation record removes nothing"
}

test_reservation_not_saved_removes_nothing() {
  reservation_case reservation-not-saved
  grep -v '^saved	' "$STATE/.wake-reservations" > "$DIR/res.new"
  cat "$DIR/res.new" > "$STATE/.wake-reservations"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row whose reservation was never saved"
  refused "$DIR/ack.err" "unsaved reservation"
  pass "seam reservation: a reservation with no saved report removes nothing"
}

test_reservation_grant_changed_removes_nothing() {
  reservation_case reservation-grant-changed
  FM_STATE_OVERRIDE="$STATE" "$GRANT" activate "$$" gen-2 || fail "re-activation failed"
  FM_STATE_OVERRIDE="$STATE" "$GRANT" publish gen-2 1 || fail "re-publication failed"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row reserved under a grant that has since changed"
  refused "$DIR/ack.err" "changed grant"
  pass "seam reservation: a row reserved under a grant that changed is not removed"
}

test_reservation_row_changed_removes_nothing() {
  reservation_case reservation-row-changed
  awk -F '\t' 'BEGIN { OFS = "\t" } $2 == 1 { $5 = "stale: win-1 again" } { print }' "$STATE/.wake-queue" > "$DIR/q.new"
  cat "$DIR/q.new" > "$STATE/.wake-queue"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row whose content changed since it was reserved"
  refused "$DIR/ack.err" "changed reserved row"
  pass "seam reservation: a row whose content changed since its reservation is not removed"
}

test_reservation_task_changed_removes_nothing() {
  reservation_case reservation-task-changed
  printf 'window=win-9\nproject=demo\n' > "$STATE/task-a.meta"
  printf 'window=win-1\nproject=demo\n' > "$STATE/task-b.meta"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row whose task changed since it was reserved"
  refused "$DIR/ack.err" "changed reserved task"
  prune_as "$STATE" task-a win-1 "$DIR/prune.err"
  queued "$STATE" 1 || fail "cleanup removed a reserved row whose task changed since it was reserved"
  pass "seam reservation: a row whose task changed since its reservation is not removed, by acknowledgement or cleanup"
}

# --- seam: the store read -----------------------------------------------------

test_store_missing_or_unreadable_removes_nothing() {
  reservation_case store-missing
  mv "$STATE/branch-outcomes.jsonl" "$DIR/store.saved"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row whose saved report is missing from the store"
  refused "$DIR/ack.err" "missing store"
  # A kept row leaves the branch's grant for main, so the unreadable case
  # needs a fresh turn of its own.
  reservation_case store-unreadable
  printf 'x\n' > "$DIR/probe" && chmod 000 "$DIR/probe"
  if ! cat "$DIR/probe" >/dev/null 2>&1; then
    chmod 000 "$STATE/branch-outcomes.jsonl"
    ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack2.err"
    chmod 600 "$STATE/branch-outcomes.jsonl"
    queued "$STATE" 1 || fail "a branch acknowledgement removed a row while the store could not be read"
    refused "$DIR/ack2.err" "unreadable store"
  fi
  pass "seam store: a missing or unreadable outcome store removes nothing"
}

test_store_row_changed_removes_nothing() {
  reservation_case store-row-changed
  sed 's/"task":"task-a"/"task":"task-z"/' "$STATE/branch-outcomes.jsonl" > "$DIR/store.new"
  cat "$DIR/store.new" > "$STATE/branch-outcomes.jsonl"
  ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row whose stored report no longer matches its reservation"
  refused "$DIR/ack.err" "changed stored report"
  pass "seam store: a stored report that no longer matches its reservation removes nothing"
}

test_store_lock_past_its_wait_removes_nothing() {
  local rc
  reservation_case store-lock-wait
  hold_lock "$STATE/.branch-outcomes.lock"
  rc=0; ack_as "$STATE" branch "$SEQ" "$GEN" "$DIR/ack.err" || rc=$?
  release_held_lock "$STATE/.branch-outcomes.lock"
  [ "$rc" -ne 124 ] || fail "a branch acknowledgement blocked on a held store lock instead of giving up"
  queued "$STATE" 1 || fail "a branch acknowledgement removed a row while the store lock was held"
  refused "$DIR/ack.err" "held store lock"
  pass "seam store: a held store lock past its wait removes nothing"
}

ALL_TESTS=(
  test_main_ack_never_removes_a_row_its_drain_never_presented
  test_cleanup_keeps_a_row_whose_task_changed
  test_drain_record_missing_removes_nothing
  test_drain_record_unreadable_removes_nothing
  test_drain_record_for_another_session_removes_nothing
  test_drain_record_row_changed_removes_nothing
  test_drain_record_task_changed_removes_nothing
  test_queue_lock_past_its_wait_removes_nothing
  test_task_check_ambiguous_or_unreadable_removes_nothing
  test_failed_removal_removes_nothing
  test_branch_ack_without_a_saved_report_removes_nothing
  test_branch_ack_after_its_report_removes_its_row
  test_report_for_one_alert_never_clears_the_other
  test_reservation_missing_removes_nothing
  test_reservation_unreadable_removes_nothing
  test_reservation_not_saved_removes_nothing
  test_reservation_grant_changed_removes_nothing
  test_reservation_row_changed_removes_nothing
  test_reservation_task_changed_removes_nothing
  test_store_missing_or_unreadable_removes_nothing
  test_store_row_changed_removes_nothing
  test_store_lock_past_its_wait_removes_nothing
)

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
else
  fm_test_run "${ALL_TESTS[@]}"
fi
