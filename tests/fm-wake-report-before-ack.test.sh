#!/usr/bin/env bash
# tests/fm-wake-report-before-ack.test.sh - a supervision-branch acknowledgement
# clears only the granted alerts a saved report answers
# (docs/watcher-continuity.md "Per-actor acknowledgement").
#
# Each case runs the real grant (bin/fm-wake-grant.sh), report surface
# (bin/fm-branch-report.sh), outcome store (bin/fm-branch-outcome.sh) and drain
# (bin/fm-wake-drain.sh) in a fixture home with fabricated alerts. The grant
# owner is this test's own shell, as the supervision host would be.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
OUTCOMES="$ROOT/bin/fm-branch-outcome.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-report-before-ack)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Publish a grant owned by this shell and write the host's turn record for it.
grant_turn() {  # <dir> <generation> <tasks> <unscoped> <publish-row-args...>
  local dir=$1 generation=$2 tasks=$3 unscoped=$4 rows
  shift 4
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" "$generation" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish "$generation" "$@" || fail "fixture: grant publication failed"
  rows=$(printf '%s\n' "$@" | sed -n 's/=.*//; /^[0-9]/p' | tr '\n' ' ' | sed 's/ $//')
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=%s\nwake=fixture wake\nposture=attended\ngeneration=%s\n' \
    "$generation.1" "$rows" "$tasks" "$unscoped" "$generation" > "$dir/state/.supervision-host-turn"
}

report() {  # <dir> <generation> <report-args...>
  local dir=$1 generation=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN="$generation.1" \
    "$REPORT" "$@"
}

# Run the branch drain, then its printed acknowledgement; prints the ack's
# stderr and returns its exit status.
branch_drain_and_ack() {  # <dir>
  local dir=$1 rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed: $(cat "$dir/branch.err")"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  [ -n "$ACK_ARGS" ] || fail "branch drain printed no acknowledgement: $(cat "$dir/branch.err")"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS 2> "$dir/ack.err" || rc=$?
  cat "$dir/ack.err"
  return "$rc"
}

queued_seqs() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

test_acknowledgement_without_a_saved_report_keeps_the_alert() {
  local dir out rc=0
  dir=$(make_case no-report)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha

  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 3 "$rc" "a direct acknowledgement with no saved report must refuse"
  assert_contains "$out" "row(s) 1 have no saved report" "the refusal must name the unreported alert"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement with no saved report cleared the alert"
  [ "$(cat "$dir/state/.branch-eligible-rows")" = 1 ] || fail "the unreported alert left the branch's grant"

  out=$(report "$dir" g1 --task alpha --verdict routine --summary "alpha is healthy" 2>&1) \
    || fail "the report failed: $out"
  # Before the acknowledgement: the verdict is in the durable store, and that
  # exact alert (its whole queued row) is bound to it.
  [ "$(jq -c '[.seq, .task, .verdict, .summary]' "$dir/state/branch-outcomes.jsonl")" = '[1,"alpha","routine","alpha is healthy"]' ] \
    || fail "the saved verdict is not in the store as reported: $(cat "$dir/state/branch-outcomes.jsonl")"
  [ "$(awk -F '\t' '{ print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $5 }' "$dir/state/.wake-queue")" \
    = "$(awk -F '\t' '$1 == "fm-wake-row-outcome-v1" && $7 == 1 && $8 == "alpha" { print $3 "\t" $2 "\t" $4 "\t" $5 "\t" $6 }' "$dir/state/.wake-row-outcomes")" ] \
    || fail "the saved verdict is not bound to the exact queued alert: $(cat "$dir/state/.wake-row-outcomes")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the report itself must not clear the alert"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 0 "$rc" "the acknowledgement after a saved report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "the report-to-alert index kept a line for a consumed alert"
  pass "a branch acknowledgement with no saved report keeps its alert queued and granted, and clears it once reported"
}

test_one_report_clears_only_the_alerts_it_names() {
  local dir out rc=0
  dir=$(make_case two-alerts)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha 2=alpha

  out=$(report "$dir" g1 --task alpha --verdict routine --summary "which one" 2>&1) || rc=$?
  expect_code 3 "$rc" "a report over two alerts that names neither must be refused"
  assert_contains "$out" "name the alert(s) this report answers" "the refusal must ask for the rows"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"

  report "$dir" g1 --task alpha --verdict routine --summary "the signal is handled" --rows 1 >/dev/null \
    || fail "a report naming one alert failed"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 3 "$rc" "an acknowledgement must keep the alert the report did not name"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "one report cleared another alert: queue holds $(queued_seqs "$dir")"

  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  append_wake "$dir/state" stale fm-beta "stale: fm-beta (idle)" || fail "append failed"
  grant_turn "$dir" g2 beta 0 3=beta 4=beta
  report "$dir" g2 --task beta --verdict routine --summary "both beta alerts handled" --rows 3,4 >/dev/null \
    || fail "a report naming both alerts failed"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 0 "$rc" "a report that names both alerts must let both clear: $out"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the two named alerts were not both cleared: $(queued_seqs "$dir")"
  pass "one saved report clears only the alerts it names, and clears both when it names both"
}

test_a_failed_report_leaves_its_alert_pending() {
  local dir out rc=0
  dir=$(make_case report-fails)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  mkdir "$dir/state/branch-outcomes.jsonl"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "cannot be stored" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report the store cannot save must fail"
  ! grep -q '^fm-wake-row-outcome-v1' "$dir/state/.wake-row-outcomes" 2>/dev/null || fail "a failed report bound an alert"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "a report that was started but not saved must stay visible"
  expect_code 3 "$rc" "the acknowledgement after a failed report must refuse"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a failed report let its alert clear"
  pass "a report the store cannot save leaves its alert pending"
}

test_a_stale_grant_binds_nothing() {
  local dir out rc=0 seq
  dir=$(make_case stale-grant)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  # A new owner takes supervision; the old turn's record still names g1.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "from the old turn" 2>&1) || rc=$?
  expect_code 3 "$rc" "a report under a stale grant must be refused"
  assert_contains "$out" "no longer current" "the stale-grant refusal must say why"
  [ "$(store_rows "$dir")" = 0 ] || fail "a report under a stale grant was saved"
  seq=$(FM_STATE_OVERRIDE="$dir/state" "$OUTCOMES" append --task alpha --verdict routine --summary "saved elsewhere") \
    || fail "fixture: outcome append failed"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover g1 "$seq" alpha 1 2>/dev/null || rc=$?
  expect_code 1 "$rc" "binding under a stale grant must be refused"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "a stale grant bound an alert"
  rc=0
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS 2> "$dir/ack.err" || rc=$?
  expect_code 1 "$rc" "the old turn's acknowledgement under a stale grant must be refused"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a stale grant let its alert clear"
  pass "a stale grant refuses the report, the binding and the acknowledgement, and its alert stays pending"
}

test_an_alert_arriving_after_the_grant_survives() {
  local dir out rc=0
  dir=$(make_case late-alert)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  append_wake "$dir/state" signal alpha.status "signal: alpha again" || fail "append failed"
  report "$dir" g1 --task alpha --verdict routine --summary "handled the first" >/dev/null || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --grant "$(fm_test_ack_grant "$dir/branch.err")" --ack-through 2 \
    --recovery-generation "$(recovery_marker_generation "$dir/state/.watcher-down")" 2>/dev/null || rc=$?
  expect_code 0 "$rc" "the acknowledgement of the reported alert must succeed"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "an alert that arrived after the grant was cleared: $(queued_seqs "$dir")"
  pass "an alert arriving after the grant survives the branch acknowledgement"
}

test_a_report_binds_only_its_own_task_and_grant() {
  local dir out rc=0 early
  dir=$(make_case own-task)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  early=$(FM_STATE_OVERRIDE="$dir/state" "$OUTCOMES" append --task alpha --verdict routine --summary "before the wake") \
    || fail "fixture: outcome append failed"
  grant_turn "$dir" g1 "alpha beta" 0 1=alpha 2=beta
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "beta's alert" --rows 2 2>&1) || rc=$?
  expect_code 3 "$rc" "a report naming another task's alert must be refused"
  assert_contains "$out" "row 2 belongs to beta, not alpha" "the refusal must name the alert's task"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover g1 "$early" alpha 1 2>/dev/null || rc=$?
  expect_code 4 "$rc" "an outcome saved before the grant must not bind its alerts"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" 2>&1) || fail "alpha's report failed: $out"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover g1 2 beta 2 2>/dev/null || rc=$?
  expect_code 4 "$rc" "alpha's outcome must not bind beta's alert"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 3 "$rc" "beta's unreported alert must keep the acknowledgement from finishing"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the acknowledgement cleared another task's alert"
  pass "a report binds only alerts of its own task, saved after its grant was published"
}

test_main_drain_and_acknowledgement_keep_their_meaning() {
  local dir rc=0
  dir=$(make_case main-unchanged)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the report failed"
  # The branch stops before acknowledging; its grant is released, and main
  # takes every row with no report of its own, exactly as before.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  grep -q $'\tsignal\talpha.status\t' "$dir/main.out" || fail "main did not present the released alert"
  grep -q $'\tcheck\tmerge.check.sh\t' "$dir/main.out" || fail "main did not present its own alert"
  ack_drain_err "$dir/state" "$dir/main.err" 2>/dev/null || rc=$?
  expect_code 0 "$rc" "main's acknowledgement must not need a saved report"
  [ -z "$(queued_seqs "$dir")" ] || fail "main's acknowledgement left alerts queued"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "main's acknowledgement kept an index line for a consumed alert"
  pass "main's drain and acknowledgement keep their meaning and prune the index"
}

test_cleanup_keeps_a_granted_alert_until_it_is_reported() {
  local dir out rc=0
  dir=$(make_case cleanup-before-report)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  # The branch cleans the task up while handling its alert, as the prompt
  # orders (cleanup, then report): bin/fm-teardown.sh prunes the task's rows.
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_queue_prune_task "$2" alpha fm-alpha' \
    prune "$ROOT" "$dir/state" || fail "the cleanup's queue prune failed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "cleanup removed the granted alert or kept the ungranted one: $(queued_seqs "$dir")"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "alpha cleaned up" 2>&1) \
    || fail "the report after cleanup could not bind its alert: $out"
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 0 "$rc" "the acknowledgement after cleanup and report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "cleanup then report must save exactly one outcome"
  pass "cleanup during a branch turn keeps the granted alert until its report is saved and acknowledged"
}

test_an_unscoped_grant_still_binds_only_the_reported_task() {
  local dir out rc=0
  dir=$(make_case unscoped-own-task)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  append_wake "$dir/state" heartbeat heartbeat "heartbeat: fleet review" || fail "append failed"
  grant_turn "$dir" g1 "alpha beta" 1 --unscoped 1=alpha 2=beta 3
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "beta's alert" --rows 2 2>&1) || rc=$?
  expect_code 3 "$rc" "a whole-fleet report naming another task's alert must be refused"
  assert_contains "$out" "row 2 belongs to beta, not alpha" "the refusal must name the alert's task"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$OUTCOMES" append --task alpha --verdict routine --summary "fixture" >/dev/null \
    || fail "fixture: outcome append failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover g1 1 alpha 2 2>/dev/null || rc=$?
  expect_code 4 "$rc" "binding alpha's outcome to beta's alert must be refused in an unscoped grant"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "fleet reviewed" --rows 1,3 2>&1) \
    || fail "a report naming its own alert and the heartbeat failed: $out"
  out=$(report "$dir" g1 --task beta --verdict routine --summary "beta handled" --rows 2 2>&1) \
    || fail "beta's own report failed: $out"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 0 "$rc" "each alert answered by its own task's report must clear: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "alerts stayed queued: $(queued_seqs "$dir")"
  pass "an unscoped grant lets a report answer its own task's alerts and those naming no task, never another task's"
}

test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row() {
  local dir rc=0 pid
  dir=$(make_case ack-grant)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  assert_contains "$ACK_ARGS" "--grant g1." "the branch acknowledgement must name its grant"
  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the report failed"

  # A later grant replaces this one: the old turn's acknowledgement is refused.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS 2> "$dir/ack.err" || rc=$?
  expect_code 1 "$rc" "an acknowledgement printed under a replaced grant must be refused"
  assert_contains "$(cat "$dir/ack.err")" "no longer current" "the refusal must say the grant changed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a replaced grant's acknowledgement consumed the alert"
  # The same acknowledgement without its grant cannot adopt the replacement.
  rc=0
  # shellcheck disable=SC2086 # The printed acknowledgement arguments, less the grant.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" ${ACK_ARGS#--grant * } 2> "$dir/ack.err" || rc=$?
  expect_code 1 "$rc" "an acknowledgement naming no grant must be refused"
  assert_contains "$(cat "$dir/ack.err")" "names no wake grant" "the refusal must say the acknowledgement names no grant"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement naming no grant consumed the alert under the replacement grant"

  # The grant is replaced while the acknowledgement has dropped the lock.
  dir=$(make_case ack-grant-gap)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_WAKE_DRAIN_TEST_DELAY_IN_ACK=2 FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS \
    2> "$dir/ack.err" &
  pid=$!
  sleep 1
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  rc=0
  wait "$pid" || rc=$?
  expect_code 1 "$rc" "a grant replaced during the acknowledgement must stop it"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the acknowledgement consumed a row under a replaced grant"

  # The bound alert leaves and a different alert takes its sequence while the
  # acknowledgement has dropped the lock: the new alert stays.
  dir=$(make_case ack-row-reused)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_WAKE_DRAIN_TEST_DELAY_IN_ACK=2 FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS \
    2> "$dir/ack.err" &
  pid=$!
  sleep 1
  awk -F '\t' -v OFS='\t' '$2 == 1 { $5 = "signal: alpha (a different alert)" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" || fail "fixture: replacing the row failed"
  mv "$dir/queue.new" "$dir/state/.wake-queue" || fail "fixture: replacing the row failed"
  rc=0
  wait "$pid" || rc=$?
  grep -q 'a different alert' "$dir/state/.wake-queue" \
    || fail "the acknowledgement consumed a different alert that took the bound alert's sequence (exit $rc)"
  pass "a branch acknowledgement consumes nothing under another grant, and only the whole rows it read as bound"
}

# A grant republished under the same generation with the same sequence, task
# and outcome-store tail is still another publication: an acknowledgement
# printed under the first consumes nothing under the second, even once the
# second's row is bound; the second's own acknowledgement consumes it once.
test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant() {
  local dir rc=0 ack_a ack_b token_a token_b token_again
  dir=$(make_case ack-republished)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed: $(cat "$dir/branch.err")"
  ack_a=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  token_a=$(printf '%s\n' "$ack_a" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ -n "$token_a" ] || fail "grant A's acknowledgement names no grant: $ack_a"

  # An identical live republish (no release between) is the same publication.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "fixture: identical republish failed"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed: $(cat "$dir/branch.err")"
  token_again=$(sed -n 's/^WAKE_ACK_REQUIRED: .* --grant \([^ ]*\).*/\1/p' "$dir/branch.err")
  [ "$token_again" = "$token_a" ] || fail "an identical live republish changed the grant token ($token_a -> $token_again)"

  # Grant B: released, a different alpha alert reuses sequence 1, published again.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  awk -F '\t' -v OFS='\t' '$2 == 1 { $5 = "signal: alpha (a different alert)" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" || fail "fixture: replacing the row failed"
  mv "$dir/queue.new" "$dir/state/.wake-queue" || fail "fixture: replacing the row failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "fixture: grant B publication failed"
  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled under B" >/dev/null || fail "the report under B failed"

  # shellcheck disable=SC2086 # Grant A's printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ack_a 2> "$dir/ack.err" || rc=$?
  expect_code 1 "$rc" "grant A's acknowledgement must be refused under grant B"
  assert_contains "$(cat "$dir/ack.err")" "no longer current" "the refusal must say the grant changed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "grant A's acknowledgement consumed grant B's row"
  [ -n "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1)" ] || fail "grant B's row is no longer bound after the refusal"

  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain under B failed: $(cat "$dir/branch.err")"
  ack_b=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  token_b=$(printf '%s\n' "$ack_b" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ -n "$token_b" ] && [ "$token_b" != "$token_a" ] || fail "grants A and B carry the same token ($token_a)"
  rc=0
  # shellcheck disable=SC2086 # Grant B's printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ack_b 2> "$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "grant B's own acknowledgement must succeed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "grant B's acknowledgement left its bound row queued"
  rc=0
  # shellcheck disable=SC2086 # Grant B's printed acknowledgement arguments, again.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ack_b 2> "$dir/ack.err" || rc=$?
  [ -z "$(queued_seqs "$dir")" ] || fail "a repeated acknowledgement changed the queue"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected exactly one saved outcome, found $(store_rows "$dir")"
  pass "an acknowledgement printed under one publication consumes nothing under a republished grant"
}

# A report whose verdict is saved but whose binding then fails: the report
# says so and not to report again, the alert stays queued until the
# acknowledgement, which finishes the binding and consumes the alert once.
test_a_failure_after_the_save_keeps_the_alert_until_the_binding() {
  local dir out rc=0 root
  dir=$(make_case bind-fails)
  root="$dir/root"
  mkdir -p "$root"
  cp -R "$ROOT/bin" "$root/bin" || fail "fixture: copying the scripts failed"
  # The copy's grant script fails only the binding step.
  mv "$root/bin/fm-wake-grant.sh" "$root/bin/fm-wake-grant-real.sh" || fail "fixture: wrapping failed"
  # shellcheck disable=SC2016 # Expanded by the wrapper.
  printf '#!/usr/bin/env bash\n[ "$1" != cover ] || { echo "binding failed (fixture)" >&2; exit 1; }\nexec "${0%%/*}/fm-wake-grant-real.sh" "$@"\n' \
    > "$root/bin/fm-wake-grant.sh" || fail "fixture: wrapping failed"
  chmod +x "$root/bin/fm-wake-grant.sh" || fail "fixture: wrapping failed"
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=g1.1 \
    "$root/bin/fm-branch-report.sh" --task alpha --verdict routine --summary "alpha handled" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report whose binding failed must say so"
  assert_contains "$out" "do not report it again" "the failure must tell the branch not to report again"
  [ "$(store_rows "$dir")" = 1 ] || fail "the verdict must stay saved"
  ! grep -q '^fm-wake-row-outcome-v1' "$dir/state/.wake-row-outcomes" 2>/dev/null || fail "fixture: the binding must have failed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert left the queue before its binding"
  rc=0
  out=$(branch_drain_and_ack "$dir") || rc=$?
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "the saved verdict must be recognised before acknowledging"
  expect_code 0 "$rc" "the acknowledgement must finish the binding and consume the alert: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "finishing the binding must not save a second verdict"
  pass "a failure after the save keeps the alert queued until the acknowledgement finishes the binding, once"
}

# The existing guards still refuse: a report from a shell that is not the
# branch, or from a turn that is over; an acknowledgement with the wrong
# recovery generation; a grant over rows main already claimed; and a branch
# action on a task main holds the lease for (nothing is recorded or cleared).
test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse() {
  local dir out rc=0 sequence
  dir=$(make_case existing-checks)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=main FM_BRANCH_REPORT_TURN=g1.1 \
    "$REPORT" --task alpha --verdict routine --summary "from main" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a report from an actor that is not the branch must be refused"
  rc=0
  report "$dir" g0 --task alpha --verdict routine --summary "from an old turn" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a report from a turn that is over must be refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"

  report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$dir/branch.err")
  # Recovery: consuming a reported row is bound to its sequence, and retiring
  # the recovery episode to its generation, so a wrong generation consumes
  # the reported alert but leaves the episode pending.
  cp "$dir/state/.watcher-down" "$dir/marker.before" || fail "fixture: no recovery episode"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --grant "$(fm_test_ack_grant "$dir/branch.err")" --ack-through "$sequence" \
    --recovery-generation not-the-generation > /dev/null 2> "$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "the reported alert's acknowledgement must succeed"
  assert_contains "$(cat "$dir/ack.err")" "a newer recovery episode is pending" "a wrong generation must not retire the episode"
  cmp -s "$dir/marker.before" "$dir/state/.watcher-down" || fail "a wrong recovery generation retired the recovery episode"
  append_wake "$dir/state" signal alpha.status "signal: alpha again" || fail "append failed"
  grant_turn "$dir" g2 alpha 0 2=alpha

  # Lease: main holds alpha's lease, so the branch's action on alpha is
  # refused before anything is recorded against its alert.
  printf '%s\n' "$$" > "$dir/state/.lock"
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ \
    "$ROOT/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || fail "fixture: main's lease claim failed"
  rc=0
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ \
    bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)"' guard "$ROOT" 2>&1) || rc=$?
  expect_code 6 "$rc" "a branch action on a task main holds must be refused: $out"
  ! grep -q '^fm-wake-row-acted-v1' "$dir/state/.wake-row-outcomes" 2>/dev/null || fail "a refused action was recorded"
  # Claim: main already holds a row, so a branch grant over it is refused.
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  printf '3\n' > "$dir/state/.main-eligible-rows"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g3 || fail "fixture: activation failed"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g3 3=beta 2>/dev/null || rc=$?
  expect_code 3 "$rc" "a grant over a row main claimed must be refused"
  rm -f "$dir/state/.main-eligible-rows"

  [ "$(queued_seqs "$dir")" = "2 3" ] || fail "refused attempts changed the queue: $(queued_seqs "$dir")"
  pass "the existing claim, lease, actor, turn and recovery checks still refuse, and refused attempts save or clear nothing"
}

test_acknowledgement_without_a_saved_report_keeps_the_alert
test_one_report_clears_only_the_alerts_it_names
test_a_failed_report_leaves_its_alert_pending
test_a_stale_grant_binds_nothing
test_an_alert_arriving_after_the_grant_survives
test_a_report_binds_only_its_own_task_and_grant
test_main_drain_and_acknowledgement_keep_their_meaning
test_cleanup_keeps_a_granted_alert_until_it_is_reported
test_an_unscoped_grant_still_binds_only_the_reported_task
test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row
test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant
test_a_failure_after_the_save_keeps_the_alert_until_the_binding
test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse
