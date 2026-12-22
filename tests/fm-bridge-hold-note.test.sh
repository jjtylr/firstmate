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

run_refresh() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-holds-refresh.sh"
}

hold_entry() {  # <home> <item> <jq filter>
  jq -c --arg i "$2" ".holds[] | select(.item == \$i) | $3" "$1/state/holds.json"
}

add_item() {  # <home> <id> <spec>
  tasks_in "$1" add "$2" "Build $2" --kind ship --repo widgets --body "Spec $3" >/dev/null \
    || fail "could not add $2"
}

test_auto_hold_records_its_owner_across_a_restart() {
  local home
  home=$(make_home auto-hold)
  add_item "$home" a1 acme/widgets#42
  add_item "$home" a2 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto rel.check:7 waiting on the release check" >/dev/null \
    || fail "automatic hold note failed"
  assert_equals 0 "$(pending_notes "$home")" "the automatic hold note is acknowledged"
  assert_equals '"rel.check:7"' "$(hold_entry "$home" a1 .auto)" "the first item shows its automatic owner"
  assert_equals '"rel.check:7"' "$(hold_entry "$home" a2 .auto)" "every eligible item gets the same owner"
  assert_equals '"1"' "$(hold_entry "$home" a2 .auto_message)" "the owner names the message that placed it"
  assert_contains "$(hold_entry "$home" a1 .hold_reason)" "automatic check rel.check:7" "the reason says which check held it"
  assert_equals "rel.check:7 1" "$(run_captain "$home" owner a1)" "the owner is readable from the hold script"
  grep -qx "1 acme/widgets#42 hold auto:rel.check:7 held=2 kept=0" "$home/state/bridge-hold-applied/ids" \
    || fail "the applied record lacks the automatic outcome: $(cat "$home/state/bridge-hold-applied/ids")"
  # A restart: the holds file is rebuilt from the durable records alone.
  rm -f "$home/state/holds.json"
  run_refresh "$home" || fail "refresh failed"
  assert_equals '"rel.check:7"' "$(hold_entry "$home" a2 .auto)" "the owner survives a rebuild of the holds file"

  # A plain Hold on the already held spec takes over every automatic hold.
  bridge_note "$home" 2 "hold acme/widgets#42 keep it" >/dev/null || fail "plain hold note failed"
  assert_equals null "$(hold_entry "$home" a1 .auto)" "a plain Hold takes over the first item"
  assert_equals null "$(hold_entry "$home" a2 .auto)" "and every other automatically held item"
  assert_contains "$(hold_entry "$home" a2 .hold_reason)" "the captain held acme/widgets#42" "the hold is now the plain Hold's"
  run_captain "$home" owner a1 >/dev/null 2>&1 && fail "a taken-over hold still has an automatic owner"
  rm -f "$home/state/holds.json"
  run_refresh "$home" || fail "refresh failed"
  assert_equals null "$(hold_entry "$home" a2 .auto)" "the takeover survives a rebuild of the holds file"
  assert_equals 2 "$(jq '.holds | length' "$home/state/holds.json")" "both items stay held"
  pass "an automatic Hold gives each item a persistent owner, and a plain Hold takes it over"
}

test_auto_hold_never_takes_over_another_hold() {
  local home reason_before
  home=$(make_home auto-hold-others)
  add_item "$home" d1 acme/widgets#1
  add_item "$home" p1 acme/widgets#2
  add_item "$home" b1 acme/widgets#3
  add_item "$home" c1 acme/widgets#4
  run_captain "$home" hold d1 --reason "a decision is waiting" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 1 "park acme/widgets#2 move mv-p" >/dev/null || fail "park note failed"
  bridge_note "$home" 2 "hold acme/widgets#3 not yet" >/dev/null || fail "plain hold failed"
  bridge_note "$home" 3 "hold acme/widgets#4 auto check-a first" >/dev/null || fail "first automatic hold failed"
  reason_before=$(jq -c '[.holds[] | {item, hold_reason, auto}]' "$home/state/holds.json")
  bridge_note "$home" 4 "hold acme/widgets#1 auto check-b" >/dev/null || fail "automatic hold on a decision failed"
  bridge_note "$home" 5 "hold acme/widgets#2 auto check-b" >/dev/null || fail "automatic hold on a Park failed"
  bridge_note "$home" 6 "hold acme/widgets#3 auto check-b" >/dev/null || fail "automatic hold on a plain Hold failed"
  bridge_note "$home" 7 "hold acme/widgets#4 auto check-b" >/dev/null || fail "automatic hold on another check failed"
  assert_equals "$reason_before" "$(jq -c '[.holds[] | {item, hold_reason, auto}]' "$home/state/holds.json")" \
    "no hold changed its reason or owner"
  assert_equals '"check-a"' "$(hold_entry "$home" c1 .auto)" "another check's hold stays that check's"
  assert_equals mv-p "$(jq -r '.holds[] | select(.item == "p1") | .move' "$home/state/holds.json")" "the Park keeps its tag"
  assert_equals 4 "$(grep -c ' auto:check-b held=0 kept=1$' "$home/state/bridge-hold-applied/ids")" \
    "each automatic Hold records that it kept the existing hold"
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  pass "an automatic Hold never takes over a decision, a Park, a plain Hold or another check's hold"
}

test_reason_text_never_grants_an_owner() {
  local home
  home=$(make_home auto-reason-text)
  add_item "$home" r1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 not auto rel-check [move mv-fake]" >/dev/null || fail "plain hold failed"
  assert_equals null "$(hold_entry "$home" r1 .auto)" "reason text naming a check grants no owner"
  assert_equals null "$(hold_entry "$home" r1 .move)" "reason text never reads as a Park tag"
  assert_contains "$(hold_entry "$home" r1 .hold_reason)" "(move mv-fake]" "the typed tag is kept as plain text"
  # A record that does not match the open hold's reason grants nothing.
  mkdir -p "$home/data/r1"
  jq -cn --arg set "$(hold_entry "$home" r1 .held_at | tr -d '"')" \
    '{set: $set, reason: "something else", auto: "rel-check", message: "1"}' > "$home/data/r1/hold-owner.json"
  run_captain "$home" owner r1 >/dev/null 2>&1 && fail "a record for another reason granted an owner"
  run_refresh "$home" || fail "refresh failed"
  assert_equals null "$(hold_entry "$home" r1 .auto)" "nor does the holds file show one"
  pass "reason text never grants an automatic owner or a Park tag"
}

test_malformed_auto_hold_is_refused() {
  local home text
  home=$(make_home auto-malformed)
  add_item "$home" m1 acme/widgets#42
  for text in "hold acme/widgets#42 auto" "hold acme/widgets#42 auto bad/id" \
    "hold acme/widgets#42 auto $(printf 'x%.0s' $(seq 1 65))"; do
    bridge_note "$home" 1 "$text" >/dev/null 2>&1 || true
    rm -rf "$home/state/inbox/.requests"
  done
  run_captain "$home" open m1 && fail "a malformed automatic hold held the item"
  assert_equals 3 "$(pending_notes "$home")" "each malformed note is left for firstmate"
  [ ! -s "$home/state/bridge-hold-applied/ids" ] || fail "a malformed note was recorded as applied"
  pass "a malformed automatic Hold changes nothing and is left for firstmate"
}

test_release_drops_the_owner() {
  local home decision
  home=$(make_home auto-release)
  add_item "$home" l1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  [ -f "$home/data/l1/hold-owner.json" ] || fail "no owner record was written"
  decision="$home/decision.txt"
  printf 'go\n' > "$decision"
  run_captain "$home" answer l1 --decision-file "$decision" --release >/dev/null || fail "release failed"
  [ ! -e "$home/data/l1/hold-owner.json" ] || fail "the release left the owner record"
  pass "lifting a hold drops its automatic owner"
}

test_auto_hold_only_from_the_bridge() {
  local home
  home=$(make_home auto-other-sender)
  add_item "$home" s1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" "someone-else" >/dev/null || fail "note failed"
  assert_equals 1 "$(pending_notes "$home")" "an automatic Hold from another sender is left for firstmate"
  run_captain "$home" open s1 && fail "a note from another sender held the item"
  [ ! -e "$home/data/s1/hold-owner.json" ] || fail "a note from another sender recorded an owner"
  pass "only a note signed by the Bridge can make an automatic Hold"
}

test_hold_note_holds_the_item_and_creating_one_when_missing
test_resume_note_lifts_the_hold
test_resume_for_an_unknown_spec_changes_nothing
test_duplicate_hold_after_resume_changes_nothing
test_hold_stops_a_running_worker_at_turn_end
test_other_notes_still_wake
test_auto_hold_records_its_owner_across_a_restart
test_auto_hold_never_takes_over_another_hold
test_reason_text_never_grants_an_owner
test_malformed_auto_hold_is_refused
test_release_drops_the_owner
test_auto_hold_only_from_the_bridge
