#!/usr/bin/env bash
# Behavior tests for Bridge hold notes (bin/fm-bridge-hold-note.sh as called by
# bin/fm-inbox.sh, docs/configuration.md "Bridge hold notes"): a note from the
# Bridge saying `hold <spec>` holds the spec's work-list item (creating a queued
# one when none exists), `resume <spec>` lifts it, and a resume for an unknown
# spec changes nothing and says so. Real tasks-axi and real inbox; only the
# external commands are stand-ins (tests/captain-hold-helpers.sh).
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-bridge-hold-note)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# Deliver a Bridge note whose message body is <text>, as the Bridge does.
bridge_note() {  # <home> <message-id> <text> [sender]
  local home=$1 mid=$2 text=$3 sender=${4:-bridge} json
  json=$(jq -cn --arg b "$text" --arg s "$sender" --arg id "$mid" \
    '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: $s, body: $b}')
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$mid" "$json"
}

pending_notes() { find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '; }
handled_notes() { find "$1/state/inbox/handled" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '; }

test_hold_note_holds_the_item_and_creating_one_when_missing() {
  local home file
  home=$(make_home hold-note)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets \
    --body "Spec https://github.com/acme/widgets/issues/42" >/dev/null || fail "could not add the item"

  bridge_note "$home" 1 "hold acme/widgets#42 not now" >/dev/null || fail "hold note failed"
  jq -e '(.holds | length) == 1 and .holds[0].item == "build-one" and .holds[0].spec == "acme/widgets#42"
    and (.holds[0].hold_reason | test("Bridge Hold")) and (.holds[0].hold_reason | test("not now"))' "$file" >/dev/null \
    || fail "the hold did not reach holds.json: $(cat "$file" 2>&1)"
  assert_equals 0 "$(pending_notes "$home")" "a handled hold note leaves no pending note"
  assert_equals 1 "$(handled_notes "$home")" "a handled hold note is acknowledged"
  [ ! -s "$home/state/.wake-queue" ] || fail "a handled hold note must not wake firstmate"

  bridge_note "$home" 2 "hold acme/gadgets#7" >/dev/null || fail "hold note for a spec with no item failed"
  jq -e '(.holds | length) == 2 and (.holds | map(select(.spec == "acme/gadgets#7"))[0].hold_kind == "captain")' "$file" >/dev/null \
    || fail "a hold for a spec with no item did not create a held item: $(cat "$file" 2>&1)"
  tasks_in "$home" list 2>&1 | grep -q "Build acme/gadgets#7" || fail "no queued item was created for the spec"
  pass "a hold note holds the spec's item, creating a queued one when none exists"
}

test_resume_note_lifts_the_hold() {
  local home file
  home=$(make_home resume-note)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets \
    --body "Spec acme/widgets#42" >/dev/null || fail "could not add the item"
  bridge_note "$home" 1 "hold acme/widgets#42" >/dev/null || fail "hold note failed"
  bridge_note "$home" 2 "resume acme/widgets#42" >/dev/null || fail "resume note failed"
  jq -e '.holds | length == 0' "$file" >/dev/null || fail "resume left the hold in holds.json: $(cat "$file" 2>&1)"
  assert_equals 0 "$(pending_notes "$home")" "a handled resume note is acknowledged"
  run_captain "$home" open build-one && fail "the item is still held after resume"
  pass "a resume note lifts the hold"
}

test_resume_for_an_unknown_spec_changes_nothing() {
  local home file
  home=$(make_home resume-unknown)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets \
    --body "Spec acme/widgets#42" >/dev/null || fail "could not add the item"
  bridge_note "$home" 1 "hold acme/widgets#42" >/dev/null || fail "hold note failed"
  bridge_note "$home" 2 "resume acme/nothing#9" >/dev/null || fail "resume note failed"
  jq -e '(.holds | length) == 1 and .holds[0].item == "build-one"' "$file" >/dev/null \
    || fail "an unknown resume changed the holds: $(cat "$file" 2>&1)"
  assert_contains "$(cat "$home/state/.wake-queue")" "no held work-list item names that spec" \
    "an unknown resume reports itself to firstmate"
  assert_equals 0 "$(pending_notes "$home")" "the unknown resume note is acknowledged"
  pass "a resume for an unknown spec changes nothing and reports"
}

test_duplicate_hold_after_resume_changes_nothing() {
  local home file before after
  home=$(make_home duplicate-note)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets \
    --body "Spec acme/widgets#42" >/dev/null || fail "could not add the item"
  bridge_note "$home" 1 "hold acme/widgets#42" >/dev/null || fail "hold note failed"
  bridge_note "$home" 2 "resume acme/widgets#42" >/dev/null || fail "resume note failed"
  # The same Hold delivered again (a lost confirmation, a restart): the saved
  # note is gone, so a fresh copy is queued, and it must not re-hold.
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 1 "hold acme/widgets#42" >/dev/null || fail "redelivered hold failed"
  jq -e '.holds | length == 0' "$file" >/dev/null || fail "a redelivered Hold re-held the item: $(cat "$file" 2>&1)"
  run_captain "$home" open build-one && fail "the item is held again"
  assert_equals 0 "$(pending_notes "$home")" "the redelivered note is acknowledged"
  grep -qx "1 acme/widgets#42 hold" "$home/state/bridge-hold-applied/ids" || fail "the applied id was not recorded"
  # An applied note rewrites holds.json with a fresh written_at, even a no-op.
  before=$(jq -r .written_at "$file")
  sleep 1
  bridge_note "$home" 3 "resume acme/widgets#42" >/dev/null || fail "resume note failed"
  after=$(jq -r .written_at "$file")
  [ "$before" != "$after" ] || fail "holds.json was not rewritten when a note was applied"
  pass "a Hold delivered again after a Resume changes nothing"
}

test_hold_stops_a_running_worker_at_turn_end() {
  local home
  home=$(make_home hold-stop)
  tasks_in "$home" add w1 "Build one" --kind ship --repo widgets \
    --body "Spec acme/widgets#42" >/dev/null || fail "could not add the item"
  printf 'kind=ship\nbackend=herdr\nwindow=s:w1\nharness=claude\nspec=acme/widgets#42\n' > "$home/state/w1.meta"
  bridge_note "$home" 1 "hold acme/widgets#42" >/dev/null || fail "hold note failed"
  [ -f "$home/state/w1.hold-stop" ] || fail "a hold on a running build left no stop marker"
  bridge_note "$home" 2 "resume acme/widgets#42" >/dev/null || fail "resume note failed"
  [ ! -f "$home/state/w1.hold-stop" ] || fail "resume left the stop marker"
  pass "a hold on a running build marks the worker to stop at its turn end"
}

test_other_notes_still_wake() {
  local home
  home=$(make_home other-note)
  bridge_note "$home" 1 "hold acme/widgets#42" "someone-else" >/dev/null || fail "note failed"
  assert_equals 1 "$(pending_notes "$home")" "a hold note from another sender is left for firstmate"
  assert_contains "$(cat "$home/state/.wake-queue")" "captain inbox note" "and wakes firstmate"
  pass "a note from another sender is not acted on"
}

test_hold_note_holds_the_item_and_creating_one_when_missing
test_resume_note_lifts_the_hold
test_resume_for_an_unknown_spec_changes_nothing
test_duplicate_hold_after_resume_changes_nothing
test_hold_stops_a_running_worker_at_turn_end
test_other_notes_still_wake
