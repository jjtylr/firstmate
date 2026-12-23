#!/usr/bin/env bash
# tests/fm-wake-report-replay.test.sh - a supervision-branch turn interrupted
# between saving its report, acknowledging its alert and releasing its lease is
# finished once on replay: no second report, no alert lost, nothing done twice
# that the records already prove, and an unconfirmed report stays visible
# (bin/fm-wake-grant.sh "Replay", docs/watcher-continuity.md).
#
# Each step of a branch turn is atomic on disk (the reservation, the outcome
# append, the binding, the acknowledgement, the lease release), so a turn
# killed between two steps leaves exactly the records the earlier steps wrote.
# Each case runs the real scripts up to one such boundary, then replays the way
# a restarted host does: a fresh grant generation over the same queued alert,
# its leases released, and the branch draining, reporting and acknowledging.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
OUTCOMES="$ROOT/bin/fm-branch-outcome.sh"
LEASE="$ROOT/bin/fm-lease.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-report-replay)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Activate a grant generation owned by this shell (as a restarted host does,
# which drops the old generation's row list), publish the queued alerts, and
# write the host's turn record for it.
grant_turn() {  # <dir> <generation> <tasks> <publish-row-args...>
  local dir=$1 generation=$2 tasks=$3 rows
  shift 3
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" "$generation" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish "$generation" "$@" || fail "fixture: grant publication failed"
  rows=$(printf '%s\n' "$@" | sed -n 's/=.*//; /^[0-9]/p' | tr '\n' ' ' | sed 's/ $//')
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=0\nwake=fixture wake\nposture=attended\ngeneration=%s\n' \
    "$generation.1" "$rows" "$tasks" "$generation" > "$dir/state/.supervision-host-turn"
}

as_branch() {  # <dir> <generation> <command> [args...]
  local dir=$1 generation=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch \
    FM_BRANCH_REPORT_TURN="$generation.1" FM_LEASE_HOLDER_PID=$$ "$@"
}

# The branch drain; leaves its output in branch.out/branch.err and the printed
# acknowledgement arguments in ACK_ARGS.
branch_drain() {  # <dir> <generation>
  as_branch "$1" "$2" "$DRAIN" > "$1/branch.out" 2> "$1/branch.err" || fail "branch drain failed: $(cat "$1/branch.err")"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1/branch.err")
  [ -n "$ACK_ARGS" ] || fail "branch drain printed no acknowledgement: $(cat "$1/branch.err")"
}

branch_ack() {  # <dir> <generation>
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_branch "$1" "$2" "$DRAIN" $ACK_ARGS 2> "$1/ack.err"
}

report() {  # <dir> <generation> <summary>
  as_branch "$1" "$2" "$REPORT" --task alpha --verdict captain --summary "$3"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

queued() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

new_case() {  # <name>
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  printf '%s\n' "$$" > "$dir/state/.lock"
  grant_turn "$dir" g1 alpha 1=alpha
  printf '%s\n' "$dir"
}

# The replay a restarted host makes: its activation releases the branch's
# leases, and a fresh generation grants the same queued alert.
replay_grant() {  # <dir>
  as_branch "$1" g2 "$LEASE" release-actor --actor branch || fail "replay: releasing the branch leases failed"
  grant_turn "$1" g2 alpha 1=alpha
}

# Interrupted after the reservation, before the outcome was saved: nothing was
# saved, so the alert is shown as an uncertain report and reported once.
test_interrupt_before_the_save_reports_once_on_replay() {
  local dir out rc=0
  dir=$(new_case before-save)
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "PR is ready" >/dev/null || fail "the reservation step failed"
  [ "$(store_rows "$dir")" = 0 ] || fail "fixture: the interrupted report must not have saved"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "an unconfirmed report must stay visible on replay"
  branch_ack "$dir" g2 || rc=$?
  expect_code 3 "$rc" "the replay must not acknowledge an alert whose report was never saved"
  [ "$(queued "$dir")" = 1 ] || fail "an alert with no saved report left the queue"

  out=$(report "$dir" g2 "PR is ready" 2>&1) || fail "the replayed report failed: $out"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the acknowledgement after the replayed report must succeed: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay must leave exactly one outcome, got $(store_rows "$dir")"
  [ -z "$(queued "$dir")" ] || fail "the alert was not consumed"
  pass "replay: a report interrupted before its save shows as uncertain, is reported once, and its alert is consumed once"
}

# Interrupted after the outcome was saved, before it was bound: the replay
# finishes the binding, refuses a second report, and consumes the alert once.
test_interrupt_after_the_save_finishes_without_a_second_report() {
  local dir out rc=0 seq
  dir=$(new_case after-save)
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "PR is ready" >/dev/null || fail "the reservation step failed"
  seq=$(as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "PR is ready") \
    || fail "the save step failed"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome $seq" \
    "the replay must show the alert as already reported"
  out=$(report "$dir" g2 "PR is ready" 2>&1) || rc=$?
  expect_code 3 "$rc" "a second report on the replayed alert must be refused"
  assert_contains "$out" "already reported as outcome $seq" "the refusal must name the saved outcome"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the replay's acknowledgement must consume the reported alert: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay saved a second outcome"
  [ -z "$(queued "$dir")" ] || fail "the reported alert was not consumed"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "the index kept a line for a consumed alert"
  pass "replay: a report interrupted after its save is finished once, never reported again, and its alert consumed once"
}

# The same interruption, but the first thing to touch the index on replay is
# the acknowledgement itself: it finishes the binding and consumes the alert.
test_acknowledgement_alone_finishes_an_interrupted_report() {
  local dir rc=0
  dir=$(new_case ack-finishes)
  branch_drain "$dir" g1
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "PR is ready" >/dev/null || fail "the reservation step failed"
  as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "PR is ready" >/dev/null \
    || fail "the save step failed"
  branch_ack "$dir" g1 || rc=$?
  expect_code 0 "$rc" "an acknowledgement must finish an interrupted report and consume its alert: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the alert was not consumed"
  [ "$(store_rows "$dir")" = 1 ] || fail "finishing the report must not save another"
  pass "replay: the acknowledgement alone finishes an interrupted report, once"
}

# Interrupted after the binding, before the acknowledgement; then after the
# acknowledgement, before the lease release.
test_interrupt_after_binding_and_after_ack() {
  local dir out rc=0
  dir=$(new_case after-bind)
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  report "$dir" g1 "PR is ready" >/dev/null 2>&1 || fail "the report failed"

  replay_grant "$dir"
  FM_HOME="$dir" "$LEASE" check alpha >/dev/null 2>&1 && fail "the restart must release the interrupted turn's lease"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "a bound alert must show as already reported"
  out=$(report "$dir" g2 "PR is ready" 2>&1) || rc=$?
  expect_code 3 "$rc" "a second report on a bound alert must be refused: $out"
  as_branch "$dir" g2 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the bound alert must be acknowledged: $(cat "$dir/ack.err")"

  # Interrupted after the acknowledgement, before the lease release.
  replay_grant_after_ack "$dir"
  FM_HOME="$dir" "$LEASE" check alpha >/dev/null 2>&1 && fail "the restart must release the lease left after the acknowledgement"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replays saved another outcome"
  [ -z "$(queued "$dir")" ] || fail "an acknowledged alert came back"
  pass "replay: after the binding the alert is acknowledged without a second report, and a lease left after the acknowledgement is released once"
}

# After the acknowledgement nothing is queued, so a restart only releases the
# leases; its grant has no alert to publish.
replay_grant_after_ack() {  # <dir>
  as_branch "$1" g3 "$LEASE" release-actor --actor branch || fail "replay: releasing the branch leases failed"
  as_branch "$1" g3 "$LEASE" release-actor --actor branch || fail "replay: a second release must be a no-op"
  FM_STATE_OVERRIDE="$1/state" "$GRANT" activate "$$" g3 || fail "replay: activation failed"
  FM_STATE_OVERRIDE="$1/state" "$GRANT" publish g3 1=alpha >/dev/null 2>&1 \
    && fail "replay: an acknowledged alert must not be grantable again"
  return 0
}

# Two alerts in one grant, one report saved for the first then interrupted:
# the replay finishes only that alert, and the other still needs its own report.
test_interrupted_report_finishes_only_its_own_alert() {
  local dir rc=0
  dir=$(make_case two-alerts)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  printf '%s\n' "$$" > "$dir/state/.lock"
  grant_turn "$dir" g1 alpha 1=alpha 2=alpha
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "signal handled" 1 >/dev/null || fail "reservation failed"
  as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict routine --summary "signal handled" >/dev/null || fail "save failed"

  as_branch "$dir" g2 "$LEASE" release-actor --actor branch || true
  grant_turn "$dir" g2 alpha 1=alpha 2=alpha
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "the finished alert must show as reported"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 2" "the other alert must not read as reported"
  branch_ack "$dir" g2 || rc=$?
  expect_code 3 "$rc" "the alert with no saved report must stay"
  [ "$(queued "$dir")" = 2 ] || fail "the finished report cleared the other alert: $(queued "$dir")"
  as_branch "$dir" g2 "$REPORT" --task alpha --verdict routine --summary "stale handled" >/dev/null 2>&1 \
    || fail "the second alert's own report failed"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "both alerts must clear once each has its report: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 2 ] || fail "expected exactly one outcome per alert, got $(store_rows "$dir")"
  pass "replay: an interrupted report finishes only the alert it named; the other still needs its own report"
}

# A reservation the store cannot confirm (the store cannot be read) is never
# consumed and is shown to both drains; the report path refuses rather than
# risk a second outcome.
test_unreadable_store_keeps_the_alert_visible() {
  local dir out rc=0
  dir=$(new_case unreadable)
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "PR is ready" >/dev/null || fail "the reservation step failed"
  as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "PR is ready" >/dev/null || fail "save failed"
  printf 'not json\n' >> "$dir/state/branch-outcomes.jsonl"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "an unconfirmable report must stay visible to the branch"
  out=$(report "$dir" g2 "PR is ready" 2>&1) || rc=$?
  expect_code 3 "$rc" "a report must be refused while an earlier one cannot be confirmed: $out"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 3 "$rc" "an unconfirmed alert must not be acknowledged"
  [ "$(queued "$dir")" = 1 ] || fail "the unconfirmed alert left the queue"

  # Main reclaims the grant once its owner is gone and sees the same.
  rm -f "$dir/state/.branch-eligible-owner"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || true
  assert_contains "$(cat "$dir/main.out")" "UNCERTAIN REPORT: row 1" "main's drain must show the uncertain report too"
  pass "replay: an unconfirmable report keeps its alert queued and visible to both drains, and no second report is saved"
}

# An interrupted report on one alert, then a report on another alert of the
# same task with the same summary: the saved outcome could be either, so it
# binds only the alert its own report named, and the first stays uncertain.
test_same_summary_on_another_alert_binds_only_its_own() {
  local dir out rc=0
  dir=$(make_case same-summary)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  printf '%s\n' "$$" > "$dir/state/.lock"
  grant_turn "$dir" g1 alpha 1=alpha 2=alpha
  as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "nothing to do" 1 >/dev/null || fail "reservation failed"
  out=$(as_branch "$dir" g1 "$REPORT" --task alpha --verdict routine --summary "nothing to do" --rows 2 2>&1) \
    || fail "the report on the second alert failed: $out"
  branch_drain "$dir" g1
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "the first alert must stay an uncertain report"
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 2" "the second alert must read as reported"
  rc=0
  branch_ack "$dir" g1 || rc=$?
  expect_code 3 "$rc" "the alert whose report was never confirmed must stay queued"
  [ "$(queued "$dir")" = 1 ] || fail "the second report cleared the first alert: queue holds $(queued "$dir")"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected one saved outcome, got $(store_rows "$dir")"
  pass "replay: a report with the same summary on another alert binds only the alert it named"
}

# A further report on an alert its own outcome already answers binds nothing,
# but still saves an outcome. An interrupted report on another alert of the
# same task with the same summary must not be finished by it on replay,
# whether the interrupted report reserved before the further report or while
# the further report was between its check and its save.
test_follow_up_report_never_finishes_another_alert() {
  local dir out rc=0 order
  for order in interrupted-first follow-up-first; do
    dir=$(make_case "follow-up-$order")
    append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
    append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
    printf '%s\n' "$$" > "$dir/state/.lock"
    grant_turn "$dir" g1 alpha 1=alpha 2=alpha
    out=$(as_branch "$dir" g1 "$REPORT" --task alpha --verdict routine --summary "nothing to do" --rows 2 2>&1) \
      || fail "the report on the second alert failed: $out"
    if [ "$order" = interrupted-first ]; then
      as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "nothing to do" 1 >/dev/null || fail "reservation failed"
      out=$(as_branch "$dir" g1 "$REPORT" --task alpha --verdict routine --summary "nothing to do" --rows 2 2>&1) \
        || fail "the further report on the answered alert failed: $out"
    else
      out=$(as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "nothing to do" 2) || fail "the further report's check failed"
      [ -z "$out" ] || fail "a further report on an answered alert must bind nothing, chose: $out"
      as_branch "$dir" g1 "$GRANT" cover-check g1 alpha --reserve "nothing to do" 1 >/dev/null || fail "reservation failed"
      as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict routine --summary "nothing to do" >/dev/null \
        || fail "the further report's save failed"
    fi
    [ "$(store_rows "$dir")" = 2 ] || fail "$order: expected two saved outcomes, got $(store_rows "$dir")"
    branch_drain "$dir" g1
    assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "$order: the interrupted alert must stay an uncertain report"
    assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "$order: the further report must not answer the interrupted alert"
    rc=0
    branch_ack "$dir" g1 || rc=$?
    expect_code 3 "$rc" "$order: the alert whose report was never confirmed must stay queued"
    [ "$(queued "$dir")" = 1 ] || fail "$order: the further report cleared the interrupted alert: queue holds $(queued "$dir")"
  done
  pass "replay: a further report that binds nothing never finishes another alert's interrupted report"
}

# Interrupted after an action (a steer) and before its report started: the
# replay shows the alert as an uncertain report naming that action, never as
# an untouched wake, so the branch checks before steering again.
test_interrupt_after_an_action_before_the_report() {
  local dir out rc=0
  dir=$(new_case after-action)
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  # Every steer, control, cleanup and approval failover passes this guard
  # before acting (bin/fm-send.sh, bin/fm-control.sh, bin/fm-teardown.sh).
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  as_branch "$dir" g1 bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)" && fm_lease_guard_release' \
    guard "$ROOT" || fail "the branch's guarded action was refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "fixture: no report was made"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had an action (steer (fm-send))" \
    "an action taken before the report must stay visible on replay"
  branch_ack "$dir" g2 || rc=$?
  expect_code 3 "$rc" "an alert acted on but never reported must not be acknowledged"
  out=$(report "$dir" g2 "steered alpha once" 2>&1) || fail "the replayed report failed: $out"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the acknowledgement after the report must succeed: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected one outcome, got $(store_rows "$dir")"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "the index kept a line for a consumed alert"

  # Main's own actions record nothing against a branch grant.
  dir=$(new_case main-action)
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=main \
    bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)" && fm_lease_guard_release' guard "$ROOT" \
    || fail "main's guarded action was refused"
  [ ! -e "$dir/state/.wake-row-outcomes" ] || fail "main's action was recorded against the branch's alert"
  pass "replay: an action taken before the report is shown as an uncertain report, never as an untouched wake"
}

fm_test_run \
  test_interrupt_after_an_action_before_the_report \
  test_same_summary_on_another_alert_binds_only_its_own \
  test_follow_up_report_never_finishes_another_alert \
  test_interrupt_before_the_save_reports_once_on_replay \
  test_interrupt_after_the_save_finishes_without_a_second_report \
  test_acknowledgement_alone_finishes_an_interrupted_report \
  test_interrupt_after_binding_and_after_ack \
  test_interrupted_report_finishes_only_its_own_alert \
  test_unreadable_store_keeps_the_alert_visible
