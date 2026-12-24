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
  grep -qx "1 acme/widgets#42 hold decided=build-one" "$home/state/bridge-hold-applied/ids" || fail "the applied id was not recorded"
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
  for item in a1 a2; do
    assert_equals '"rel.check:7"' "$(hold_entry "$home" "$item" .auto)" "$item's owner survives a rebuild of the holds file"
    assert_equals '"1"' "$(hold_entry "$home" "$item" .auto_message)" "and so does the message that placed $item's hold"
  done

  # A plain Hold on the already held spec takes over every automatic hold.
  bridge_note "$home" 2 "hold acme/widgets#42 keep it" >/dev/null || fail "plain hold note failed"
  assert_equals null "$(hold_entry "$home" a1 .auto)" "a plain Hold takes over the first item"
  assert_equals null "$(hold_entry "$home" a2 .auto)" "and every other automatically held item"
  assert_contains "$(hold_entry "$home" a2 .hold_reason)" "the captain held acme/widgets#42" "the hold is now the plain Hold's"
  run_captain "$home" owner a1 >/dev/null 2>&1 && fail "a taken-over hold still has an automatic owner"
  rm -f "$home/state/holds.json"
  run_refresh "$home" || fail "refresh failed"
  for item in a1 a2; do
    assert_equals null "$(hold_entry "$home" "$item" .auto)" "$item's takeover survives a rebuild of the holds file"
    assert_equals null "$(hold_entry "$home" "$item" .auto_message)" "and $item names no placing message"
    assert_contains "$(hold_entry "$home" "$item" .hold_reason)" "the captain held acme/widgets#42 from the Bridge - keep it" \
      "$item shows the plain Hold's reason"
  done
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
  add_item "$home" g1 acme/widgets#5
  run_captain "$home" hold d1 --reason "a decision is waiting" >/dev/null || fail "decision hold failed"
  # A hold that is not a captain hold at all: an external wait.
  tasks_in "$home" hold g1 --reason "waiting on the vendor" --kind external >/dev/null || fail "external hold failed"
  bridge_note "$home" 1 "park acme/widgets#2 move mv-p" >/dev/null || fail "park note failed"
  bridge_note "$home" 2 "hold acme/widgets#3 not yet" >/dev/null || fail "plain hold failed"
  bridge_note "$home" 3 "hold acme/widgets#4 auto check-a first" >/dev/null || fail "first automatic hold failed"
  reason_before=$(jq -c '[.holds[] | {item, hold_reason, auto}]' "$home/state/holds.json")
  bridge_note "$home" 4 "hold acme/widgets#1 auto check-b" >/dev/null || fail "automatic hold on a decision failed"
  bridge_note "$home" 5 "hold acme/widgets#2 auto check-b" >/dev/null || fail "automatic hold on a Park failed"
  bridge_note "$home" 6 "hold acme/widgets#3 auto check-b" >/dev/null || fail "automatic hold on a plain Hold failed"
  bridge_note "$home" 7 "hold acme/widgets#4 auto check-b" >/dev/null || fail "automatic hold on another check failed"
  bridge_note "$home" 8 "hold acme/widgets#5 auto check-b" >/dev/null || fail "automatic hold on an external wait failed"
  assert_contains "$(tasks_in "$home" show g1)" "hold_kind: external" "the external wait keeps its kind"
  assert_contains "$(tasks_in "$home" show g1)" "waiting on the vendor" "and its reason"
  [ ! -e "$home/data/g1/hold-owner.json" ] || fail "the check recorded itself as owning an external wait"
  bridge_note "$home" 9 "resume acme/widgets#5 if-auto check-b" >/dev/null || fail "resume on an external wait failed"
  assert_contains "$(tasks_in "$home" show g1)" "held: yes" "the check's Resume leaves the external wait held"
  assert_equals "$reason_before" "$(jq -c '[.holds[] | {item, hold_reason, auto}]' "$home/state/holds.json")" \
    "no hold changed its reason or owner"
  assert_equals '"check-a"' "$(hold_entry "$home" c1 .auto)" "another check's hold stays that check's"
  assert_equals mv-p "$(jq -r '.holds[] | select(.item == "p1") | .move' "$home/state/holds.json")" "the Park keeps its tag"
  assert_equals 5 "$(grep -c ' auto:check-b held=0 kept=1$' "$home/state/bridge-hold-applied/ids")" \
    "each automatic Hold records that it kept the existing hold"
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  pass "an automatic Hold never takes over a decision, a Park, a plain Hold, another check's hold or an unrelated hold"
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

applied_line() {  # <home> <message-id>: that note's applied record
  awk -v m="$2" '$1 == m' "$1/state/bridge-hold-applied/ids" 2>/dev/null
}

test_auto_resume_lifts_only_its_own_hold() {
  local home
  home=$(make_home auto-resume-own)
  add_item "$home" o1 acme/widgets#1
  add_item "$home" o2 acme/widgets#1
  add_item "$home" t1 acme/widgets#2
  add_item "$home" d1 acme/widgets#3
  add_item "$home" k1 acme/widgets#4
  add_item "$home" p1 acme/widgets#5
  add_item "$home" n1 acme/widgets#6
  printf 'kind=ship\nbackend=herdr\nwindow=s:o1\nharness=claude\nspec=acme/widgets#1\n' > "$home/state/o1.meta"
  # Its own two holds, one a plain Hold took over, a decision, another
  # check's hold, a Park, and a hold that has no owner record at all.
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk-a" >/dev/null || fail "automatic hold failed"
  [ -f "$home/state/o1.hold-stop" ] || fail "the automatic hold left no stop marker"
  bridge_note "$home" 2 "hold acme/widgets#2 auto chk-a" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 3 "hold acme/widgets#2 mine now" >/dev/null || fail "plain takeover failed"
  run_captain "$home" hold d1 --reason "a decision is waiting" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 4 "hold acme/widgets#4 auto chk-b" >/dev/null || fail "other check's hold failed"
  bridge_note "$home" 5 "park acme/widgets#5 move mv-p" >/dev/null || fail "park failed"
  bridge_note "$home" 6 "hold acme/widgets#6 auto chk-a" >/dev/null || fail "automatic hold failed"
  rm -f "$home/data/n1/hold-owner.json"
  : > "$home/state/.wake-queue"

  bridge_note "$home" 10 "resume acme/widgets#1 if-auto chk-a" >/dev/null || fail "own resume failed"
  run_captain "$home" open o1 && fail "the check's own hold was not lifted"
  run_captain "$home" open o2 && fail "every item the check holds is lifted"
  [ ! -e "$home/state/o1.hold-stop" ] || fail "the lift left the stop marker"
  [ ! -e "$home/data/o1/hold-owner.json" ] || fail "the lift left the owner record"
  assert_equals "10 acme/widgets#1 resume auto:chk-a lifted=2 kept=0" "$(applied_line "$home" 10)" "the lift is recorded"

  bridge_note "$home" 11 "resume acme/widgets#2 if-auto chk-a" >/dev/null || fail "resume after takeover failed"
  bridge_note "$home" 12 "resume acme/widgets#3 if-auto chk-a" >/dev/null || fail "resume on a decision failed"
  bridge_note "$home" 13 "resume acme/widgets#4 if-auto chk-a" >/dev/null || fail "resume on another check failed"
  bridge_note "$home" 14 "resume acme/widgets#5 if-auto chk-a" >/dev/null || fail "resume on a Park failed"
  bridge_note "$home" 15 "resume acme/widgets#6 if-auto chk-a" >/dev/null || fail "resume with no owner failed"
  for item in t1 d1 k1 p1 n1; do
    run_captain "$home" open "$item" || fail "an automatic Resume lifted $item, which it does not own"
  done
  assert_equals '"chk-b"' "$(hold_entry "$home" k1 .auto)" "another check keeps its hold"
  assert_equals mv-p "$(hold_entry "$home" p1 .move | tr -d '"')" "the Park keeps its hold"
  for m in 11 12 13 14 15; do
    assert_contains "$(applied_line "$home" "$m")" "lifted=0 kept=1" "note $m is acknowledged as a no-op"
  done
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  [ ! -s "$home/state/.wake-queue" ] || fail "a no-op automatic Resume woke firstmate: $(cat "$home/state/.wake-queue")"
  pass "an automatic Resume lifts only its own check's holds"
}

test_auto_resume_after_takeover_between_read_and_apply() {
  local home pause pid
  home=$(make_home auto-resume-race)
  add_item "$home" r1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  pause="$home/pause"
  : > "$pause"
  FM_BRIDGE_HOLD_NOTE_TEST_PAUSE=$pause bridge_note "$home" 2 "resume acme/widgets#42 if-auto chk" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do [ -e "$pause.reached" ] && break; sleep 0.1; done
  [ -e "$pause.reached" ] || { kill "$pid" 2>/dev/null; fail "the resume never reached its pause"; }
  # The resume has read the item as held by its check; a decision takes it over.
  run_captain "$home" hold r1 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  rm -f "$pause"
  wait "$pid" || fail "the paused resume failed"
  run_captain "$home" open r1 || fail "the resume lifted a hold taken over after it read the item"
  assert_contains "$(hold_entry "$home" r1 .hold_reason)" "a decision arrived" "the decision's hold stands"
  assert_equals "2 acme/widgets#42 resume auto:chk lifted=0 kept=1" "$(applied_line "$home" 2)" "the no-op is recorded"
  pass "a takeover between an automatic Resume's read and its lift wins"
}

test_malformed_conditional_resume_is_refused() {
  local home text
  home=$(make_home auto-resume-malformed)
  add_item "$home" m1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  for text in "resume acme/widgets#42 if-auto" "resume acme/widgets#42 if-auto bad/id" \
    "resume acme/widgets#42 if-auto chk extra" "resume acme/widgets#42 junk" \
    "resume acme/widgets#42 if-auto $(printf 'x%.0s' $(seq 1 65))" \
    "resume acme/widgets#42"$'\n'"if-auto" "resume acme/widgets#42"$'\n'"if-auto chk extra" \
    "resume acme/widgets#42"$'\r\n'"if-auto chk"; do
    bridge_note "$home" 2 "$text" >/dev/null 2>&1 || true
    rm -rf "$home/state/inbox/.requests"
  done
  run_captain "$home" open m1 || fail "a malformed resume lifted the hold"
  assert_equals '"chk"' "$(hold_entry "$home" m1 .auto)" "the owner is unchanged"
  assert_equals 8 "$(pending_notes "$home")" "each malformed note is left for firstmate"
  [ -z "$(applied_line "$home" 2)" ] || fail "a malformed note was recorded as applied"
  pass "a malformed automatic Resume, on one line or several, lifts nothing and is left for firstmate"
}

test_duplicate_and_older_notes_change_nothing() {
  local home
  home=$(make_home auto-resume-order)
  add_item "$home" q1 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 3 "hold acme/widgets#42 keep it" >/dev/null || fail "plain hold failed"
  # A delayed older automatic Resume after the plain Hold replaced the owner.
  bridge_note "$home" 2 "resume acme/widgets#42 if-auto chk" >/dev/null || fail "delayed resume failed"
  run_captain "$home" open q1 || fail "a delayed older Resume lifted the newer hold"
  assert_equals "2 acme/widgets#42 resume auto:chk lifted=0 kept=1" "$(applied_line "$home" 2)" \
    "the delayed Resume is recorded as a no-op"
  # The same check's newer Resume is a no-op: the plain Hold owns it now.
  bridge_note "$home" 4 "resume acme/widgets#42 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open q1 || fail "an automatic Resume lifted a plain Hold"
  # A plain resume lifts it; a delayed older automatic Hold cannot re-hold it,
  # and a redelivered automatic Resume changes nothing.
  bridge_note "$home" 5 "resume acme/widgets#42" >/dev/null || fail "plain resume failed"
  run_captain "$home" open q1 && fail "a plain resume did not lift the hold"
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "redelivered hold failed"
  run_captain "$home" open q1 && fail "a delayed older automatic Hold re-held the item"
  bridge_note "$home" 6 "hold acme/widgets#42 auto chk" >/dev/null || fail "new automatic hold failed"
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 4 "resume acme/widgets#42 if-auto chk" >/dev/null || fail "redelivered resume failed"
  run_captain "$home" open q1 || fail "a redelivered older Resume lifted a newer automatic Hold"
  assert_equals 1 "$(awk '$1 == 4' "$home/state/bridge-hold-applied/ids" | wc -l | tr -d ' ')" "a duplicate is recorded once"
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  pass "duplicate and older notes never change a newer hold"
}

test_partial_resume_retry_finishes_without_lifting_a_new_hold() {
  local home real
  home=$(make_home auto-resume-partial)
  add_item "$home" x1 acme/widgets#42
  add_item "$home" x2 acme/widgets#42
  add_item "$home" x3 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  # A stand-in tasks-axi refuses x2's lift once: the note stops part way.
  real=$TASKS_AXI_BIN
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = unhold ] && [ "\$2" = x2 ] && [ ! -e "$home/refused-once" ]; then
  : > "$home/refused-once"; echo "refused" >&2; exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  bridge_note "$home" 2 "resume acme/widgets#42 if-auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open x1 && fail "the first item was not lifted"
  run_captain "$home" open x2 || fail "the refused item was lifted"
  assert_equals 1 "$(pending_notes "$home")" "the interrupted note is left for a retry"
  [ -z "$(applied_line "$home" 2)" ] || fail "an interrupted note was recorded as applied"
  # Meanwhile a decision holds the item already lifted.
  run_captain "$home" hold x1 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  # The Bridge delivers the same request again: the saved note is handed over
  # again although its failure already woke firstmate.
  bridge_note "$home" 2 "resume acme/widgets#42 if-auto chk" >/dev/null || fail "the retry failed"
  assert_equals 0 "$(pending_notes "$home")" "the redelivered note is acknowledged once it finishes"
  assert_equals 2 "$(handled_notes "$home")" "the saved note itself was finished, not a fresh copy"
  run_captain "$home" open x1 || fail "the retry lifted the hold placed meanwhile"
  run_captain "$home" open x2 && fail "the retry did not finish the interrupted lift"
  run_captain "$home" open x3 && fail "the retry did not lift the last item"
  assert_equals "2 acme/widgets#42 resume auto:chk lifted=2 kept=1" "$(applied_line "$home" 2)" "the retry is recorded once"
  pass "an interrupted automatic Resume is finished by its retry without lifting a newer hold"
}

test_plain_resume_still_lifts_every_hold() {
  local home
  home=$(make_home plain-resume)
  add_item "$home" v1 acme/widgets#42
  add_item "$home" v2 acme/widgets#42
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 2 "resume acme/widgets#42" >/dev/null || fail "plain resume failed"
  run_captain "$home" open v1 && fail "a plain resume left an automatic hold"
  run_captain "$home" open v2 && fail "a plain resume left an automatic hold"
  [ ! -e "$home/data/v1/hold-owner.json" ] || fail "the plain resume left the owner record"
  pass "a plain resume still lifts every hold on the spec"
}

test_a_newer_note_of_another_stream_never_hides_an_older_one() {
  local home
  home=$(make_home auto-streams)
  add_item "$home" a1 acme/widgets#1
  add_item "$home" b1 acme/widgets#2
  add_item "$home" c1 acme/widgets#3
  add_item "$home" d1 acme/widgets#4
  # A newer automatic Hold that kept the hold does not hide the person's
  # delayed plain Hold: it still takes over, so the check's Resume leaves it.
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 4 "hold acme/widgets#1 auto chk2" >/dev/null || fail "other check's hold failed"
  assert_equals "4 acme/widgets#1 hold auto:chk2 held=0 kept=1" "$(applied_line "$home" 4)" "the newer hold was a no-op"
  bridge_note "$home" 3 "hold acme/widgets#1 keep it" >/dev/null || fail "delayed plain hold failed"
  assert_equals null "$(hold_entry "$home" a1 .auto)" "the delayed plain Hold took over"
  bridge_note "$home" 5 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open a1 || fail "the check's Resume lifted the person's Hold"
  # Another check's newer no-op Resume does not hide this check's delayed one.
  bridge_note "$home" 11 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 15 "resume acme/widgets#2 if-auto chk2" >/dev/null || fail "other check's resume failed"
  run_captain "$home" open b1 || fail "another check's Resume lifted the hold"
  bridge_note "$home" 14 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "delayed resume failed"
  run_captain "$home" open b1 && fail "the delayed Resume of the owning check was hidden"
  # The person's later Resume hides a delayed automatic Hold.
  bridge_note "$home" 22 "resume acme/widgets#3" >/dev/null || fail "plain resume failed"
  bridge_note "$home" 21 "hold acme/widgets#3 auto chk" >/dev/null || fail "delayed automatic hold failed"
  run_captain "$home" open c1 && fail "a delayed automatic Hold held after the person's later Resume"
  # A delayed plain Resume leaves a hold a check placed after it.
  bridge_note "$home" 32 "hold acme/widgets#4 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 31 "resume acme/widgets#4" >/dev/null || fail "delayed plain resume failed"
  run_captain "$home" open d1 || fail "a delayed plain Resume lifted a later automatic Hold"
  assert_equals '"chk"' "$(hold_entry "$home" d1 .auto)" "the later automatic Hold keeps its owner"
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  pass "a newer note from another stream never hides an older one, and order holds within a stream"
}

# Deliver a note that stops before it applies its change; a decision lands on
# <item> while it waits, then the note finishes.
note_with_decision_meanwhile() {  # <home> <message-id> <text> <item>
  local home=$1 pause="$1/pause" pid
  rm -f "$pause.reached"
  : > "$pause"
  FM_BRIDGE_HOLD_NOTE_TEST_PAUSE=$pause bridge_note "$home" "$2" "$3" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do [ -e "$pause.reached" ] && break; sleep 0.1; done
  [ -e "$pause.reached" ] || { kill "$pid" 2>/dev/null; fail "the note never reached its pause"; }
  run_captain "$home" hold "$4" --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  rm -f "$pause"
  wait "$pid" || fail "the paused note failed"
}

test_a_decision_placed_meanwhile_is_never_taken_over() {
  local home
  home=$(make_home auto-takeover-race)
  add_item "$home" h1 acme/widgets#1
  add_item "$home" p1 acme/widgets#2
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 2 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic hold failed"
  # A plain Hold read the item as the check's; a decision took it over first.
  note_with_decision_meanwhile "$home" 3 "hold acme/widgets#1 mine" h1
  assert_contains "$(hold_entry "$home" h1 .hold_reason)" "a decision arrived" "the plain Hold left the decision"
  # A Park read the item as the check's; a decision took it over first.
  note_with_decision_meanwhile "$home" 4 "park acme/widgets#2 move mv-p" p1
  assert_contains "$(hold_entry "$home" p1 .hold_reason)" "a decision arrived" "the Park left the decision"
  bridge_note "$home" 5 "unpark acme/widgets#2 move mv-u" >/dev/null || fail "unpark failed"
  run_captain "$home" open p1 || fail "the Unpark lifted the decision"
  assert_equals 0 "$(pending_notes "$home")" "every note is acknowledged"
  pass "a plain Hold or a Park never replaces a decision placed after it read the item"
}

test_an_interrupted_automatic_hold_keeps_its_owner() {
  local home real reason rc
  home=$(make_home auto-hold-interrupted)
  add_item "$home" y1 acme/widgets#1
  add_item "$home" y2 acme/widgets#2
  add_item "$home" y3 acme/widgets#5
  add_item "$home" y4 acme/widgets#6
  add_item "$home" z1 acme/widgets#7
  real=$TASKS_AXI_BIN
  # $home/mode-<id> makes that item's next hold fail once: `kill` lands it and
  # kills the hold script outright, `landfail` lands it and reports a failure,
  # `refuse` fails without landing it.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = hold ] && [ -f "$home/mode-\$2" ]; then
  mode=\$(cat "$home/mode-\$2"); rm -f "$home/mode-\$2"
  case "\$mode" in
    refuse) echo "refused" >&2; exit 1 ;;
    landfail) "$real" "\$@" >/dev/null; echo "lost the reply" >&2; exit 1 ;;
    kill)
      "$real" "\$@" >/dev/null || exit 1
      p=\$PPID
      while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
        p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
      done
      [ "\$p" -le 1 ] || kill -9 "\$p"
      exit 1
      ;;
  esac
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  echo kill > "$home/mode-y1"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open y1 || fail "the killed placement did not land its hold"
  run_captain "$home" owner y1 >/dev/null 2>&1 && fail "a placement stopped before finishing already counts as an owner"
  assert_equals true "$(jq .pending "$home/data/y1/hold-owner.json")" "the stopped placement left its pending record"
  echo landfail > "$home/mode-y2"
  bridge_note "$home" 2 "hold acme/widgets#2 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open y2 || fail "the failed placement did not land its hold"
  assert_equals 2 "$(pending_notes "$home")" "both interrupted notes are left for a retry"
  [ ! -s "$home/state/bridge-hold-applied/ids" ] || fail "an interrupted note was recorded as applied"
  # Each note is redelivered: its retry finishes its own placement.
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "the first retry failed"
  bridge_note "$home" 2 "hold acme/widgets#2 auto chk" >/dev/null || fail "the second retry failed"
  assert_equals "chk 1" "$(run_captain "$home" owner y1)" "the retry finishes the killed placement"
  assert_equals "chk 2" "$(run_captain "$home" owner y2)" "the retry finishes the failed placement"
  assert_equals "2 acme/widgets#2 hold auto:chk held=1 kept=0" "$(applied_line "$home" 2)" "the retry counts its own hold"
  bridge_note "$home" 3 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "resume failed"
  bridge_note "$home" 4 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open y1 && fail "the check could not lift its own interrupted hold"
  run_captain "$home" open y2 && fail "the check could not lift its own retried hold"
  # The retry never claims a decision placed after the interruption.
  echo landfail > "$home/mode-y3"
  bridge_note "$home" 5 "hold acme/widgets#5 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" hold y3 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 5 "hold acme/widgets#5 auto chk" >/dev/null || fail "the retry failed"
  run_captain "$home" owner y3 >/dev/null 2>&1 && fail "the retry claimed the decision's hold"
  assert_contains "$(hold_entry "$home" y3 .hold_reason)" "a decision arrived" "the decision stands"
  # Nor a hold written straight into the backlog with the very same reason,
  # after a placement that failed without landing.
  echo refuse > "$home/mode-y4"
  bridge_note "$home" 6 "hold acme/widgets#6 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open y4 && fail "the refused placement held the item"
  [ ! -e "$home/data/y4/hold-owner.json" ] || fail "a placement that did not land kept its record"
  reason="Bridge Hold: automatic check chk held acme/widgets#6 from the Bridge"
  tasks_in "$home" hold y4 --reason "$reason" --kind captain >/dev/null || fail "raw hold failed"
  bridge_note "$home" 6 "hold acme/widgets#6 auto chk" >/dev/null || fail "the retry failed"
  run_captain "$home" owner y4 >/dev/null 2>&1 && fail "the retry claimed a raw hold with the same reason"
  assert_contains "$(applied_line "$home" 6)" "held=0 kept=1" "the retry kept the raw hold"
  # Nor a person's hold with the same reason that lands and then fails: the
  # check's older record is not put back beside it.
  bridge_note "$home" 7 "hold acme/widgets#7 auto chk" >/dev/null || fail "automatic hold failed"
  reason=$(jq -r .reason "$home/data/z1/hold-owner.json")
  echo landfail > "$home/mode-z1"
  rc=0
  run_captain "$home" hold z1 --reason "$reason" --on parked >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "the person's hold did not report its failure"
  run_captain "$home" open z1 || fail "the person's hold is not in place"
  [ ! -e "$home/data/z1/hold-owner.json" ] || fail "the check's older record was put back beside the person's hold"
  rc=0
  run_captain "$home" hold z1 --reason "$reason" --on parked --auto chk --auto-message 7 >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "a retry of the check's placement holds nothing"
  run_captain "$home" owner z1 >/dev/null 2>&1 && fail "the check claimed the person's hold"
  bridge_note "$home" 8 "resume acme/widgets#7 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open z1 || fail "the check's Resume lifted the person's hold"
  pass "an automatic Hold stopped part way is finished by its own retry and never claims another hold"
}

test_a_read_error_is_never_taken_as_free() {
  local home real
  home=$(make_home auto-probe-error)
  add_item "$home" e1 acme/widgets#1
  add_item "$home" e2 acme/widgets#2
  printf 'kind=ship\nbackend=herdr\nwindow=s:e1\nharness=claude\nspec=acme/widgets#1\n' > "$home/state/e1.meta"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note "$home" 2 "hold acme/widgets#2" >/dev/null || fail "plain hold failed"
  [ -f "$home/state/e1.hold-stop" ] || fail "the hold left no stop marker"
  # The backlog cannot read either item's row while the Resumes arrive.
  real=$TASKS_AXI_BIN
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = show ] && [ "\$3" != --full ] && [ -e "$home/unreadable" ]; then
  echo "backlog row unreadable"; exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  : > "$home/unreadable"
  bridge_note "$home" 3 "resume acme/widgets#1 if-auto chk" >/dev/null 2>&1 || true
  bridge_note "$home" 4 "resume acme/widgets#2" >/dev/null 2>&1 || true
  [ -f "$home/state/e1.hold-stop" ] || fail "a read error removed the worker's stop marker"
  [ -z "$(applied_line "$home" 3)" ] || fail "a read error was recorded as an applied no-op"
  [ -z "$(applied_line "$home" 4)" ] || fail "a read error was recorded as an applied plain Resume"
  assert_equals 2 "$(pending_notes "$home")" "both notes are left for firstmate and a retry"
  rm -f "$home/unreadable"
  bridge_note "$home" 3 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the retry failed"
  bridge_note "$home" 4 "resume acme/widgets#2" >/dev/null || fail "the retry failed"
  run_captain "$home" open e1 && fail "the retried automatic Resume did not lift its hold"
  run_captain "$home" open e2 && fail "the retried plain Resume did not lift its hold"
  assert_equals 0 "$(pending_notes "$home")" "both notes are acknowledged once applied"
  pass "a backlog read error fails the note instead of reading the item as free"
}

test_an_unrecorded_note_is_not_acknowledged() {
  local home
  home=$(make_home applied-unwritable)
  add_item "$home" u1 acme/widgets#42
  # The applied record cannot be written (its path is taken by a directory).
  mkdir -p "$home/state/bridge-hold-applied/ids"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null 2>&1 || true
  assert_equals 1 "$(pending_notes "$home")" "a note whose id could not be recorded is left pending"
  assert_equals 0 "$(handled_notes "$home")" "and is not acknowledged"
  rmdir "$home/state/bridge-hold-applied/ids"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "the redelivery failed"
  assert_equals "1 acme/widgets#42 hold auto:chk held=1 kept=0" "$(applied_line "$home" 1)" \
    "the redelivery records the note, counting the hold as its own"
  assert_equals "chk 1" "$(run_captain "$home" owner u1)" "the owner is the note's"
  assert_equals 0 "$(pending_notes "$home")" "the redelivered note is acknowledged"
  pass "a note whose applied record cannot be written is left for redelivery"
}

# Deliver a Bridge note with the message id <id-json> (`null` leaves it out).
bridge_note_with_id() {  # <home> <request-suffix> <id-json> <text>
  local home=$1 json
  json=$(jq -cn --arg b "$4" --argjson id "$3" \
    '{slug: "inbox", kind: "note", sender: "bridge", body: $b} + (if $id == null then {} else {id: $id} end)')
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$2" "$json"
}

test_an_automatic_note_needs_a_valid_message_id() {
  local home
  home=$(make_home auto-message-id)
  add_item "$home" i1 acme/widgets#42
  bridge_note_with_id "$home" a null "hold acme/widgets#42 auto chk" >/dev/null 2>&1 || true
  bridge_note_with_id "$home" b '"12a"' "hold acme/widgets#42 auto chk" >/dev/null 2>&1 || true
  bridge_note_with_id "$home" c '-4' "hold acme/widgets#42 auto chk" >/dev/null 2>&1 || true
  bridge_note_with_id "$home" d '1.5' "hold acme/widgets#42 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open i1 && fail "an automatic Hold without a valid message id held the item"
  [ ! -e "$home/data/i1/hold-owner.json" ] || fail "an automatic Hold without a valid message id recorded an owner"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null || fail "automatic hold failed"
  bridge_note_with_id "$home" e null "resume acme/widgets#42 if-auto chk" >/dev/null 2>&1 || true
  bridge_note_with_id "$home" f '"x"' "resume acme/widgets#42 if-auto chk" >/dev/null 2>&1 || true
  run_captain "$home" open i1 || fail "an automatic Resume without a valid message id lifted the hold"
  assert_equals 6 "$(pending_notes "$home")" "each note without a valid message id is left for firstmate"
  assert_equals 1 "$(wc -l < "$home/state/bridge-hold-applied/ids" | tr -d ' ')" "only the valid note was applied"
  pass "an automatic Hold or Resume with a missing or malformed message id changes nothing"
}

test_a_stale_owner_never_owns_a_later_hold_with_the_same_reason() {
  local home reason decision rc=0
  home=$(make_home auto-stale-owner)
  add_item "$home" s1 acme/widgets#42
  FM_CAPTAIN_HOLD_NOW=2026-01-01T00:00:00Z bridge_note "$home" 1 "hold acme/widgets#42 auto chk" >/dev/null \
    || fail "automatic hold failed"
  cp "$home/data/s1/hold-owner.json" "$home/stale-owner.json"
  reason=$(jq -r .reason "$home/stale-owner.json")
  bridge_note "$home" 2 "resume acme/widgets#42" >/dev/null || fail "plain resume failed"
  # Later, a hold with the very same reason but its own hold-set stamp, and
  # the earlier lifecycle's owner record put back beside it.
  FM_CAPTAIN_HOLD_NOW=2026-01-02T00:00:00Z run_captain "$home" hold s1 --reason "$reason" --on parked >/dev/null \
    || fail "later hold failed"
  cp "$home/stale-owner.json" "$home/data/s1/hold-owner.json"
  assert_equals "$reason" "$(hold_entry "$home" s1 .hold_reason | jq -r .)" "the later hold has the same reason"
  run_captain "$home" owner s1 >/dev/null 2>&1 && fail "a stale owner owns a later hold with the same reason"
  run_refresh "$home" || fail "refresh failed"
  assert_equals null "$(hold_entry "$home" s1 .auto)" "the holds file shows no owner for the later hold"
  decision="$home/decision"
  printf 'resume\n' > "$decision"
  run_captain "$home" answer s1 --decision-file "$decision" --release --if-auto chk >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "the check's conditional lift refuses the later hold"
  bridge_note "$home" 3 "resume acme/widgets#42 if-auto chk" >/dev/null || fail "automatic resume failed"
  run_captain "$home" open s1 || fail "the check's Resume lifted a later hold through a stale owner"
  pass "an owner record from an earlier hold never owns a later hold with the same reason"
}

test_a_newer_resume_lifts_its_check_stranded_hold() {
  local home real
  home=$(make_home auto-stranded)
  add_item "$home" w1 acme/widgets#1
  add_item "$home" w2 acme/widgets#2
  real=$TASKS_AXI_BIN
  # $home/kill-<id>: that item's next hold lands, then the hold script is killed.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = hold ] && [ -f "$home/kill-\$2" ]; then
  rm -f "$home/kill-\$2"
  "$real" "\$@" >/dev/null || exit 1
  p=\$PPID
  while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
    p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
  done
  [ "\$p" -le 1 ] || kill -9 "\$p"
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  # The Hold lands but stops before its owner is finished; the same check's
  # newer Resume arrives before the Hold's retry.
  : > "$home/kill-w1"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null 2>&1 || true
  assert_equals true "$(jq .pending "$home/data/w1/hold-owner.json")" "the Hold stopped with a pending owner"
  bridge_note "$home" 2 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w1 && fail "the check's newer Resume left its own stranded hold"
  assert_equals "2 acme/widgets#1 resume auto:chk lifted=1 kept=0" "$(applied_line "$home" 2)" "the lift is recorded"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "the Hold's retry failed"
  run_captain "$home" open w1 && fail "the Hold's retry held the item again"
  # A hold someone else places in between stays.
  : > "$home/kill-w2"
  bridge_note "$home" 11 "hold acme/widgets#2 auto chk" >/dev/null 2>&1 || true
  run_captain "$home" hold w2 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 12 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w2 || fail "the check's Resume lifted a decision placed after its stranded Hold"
  assert_contains "$(hold_entry "$home" w2 .hold_reason)" "a decision arrived" "the decision stands"
  assert_equals "12 acme/widgets#2 resume auto:chk lifted=0 kept=1" "$(applied_line "$home" 12)" "the no-op is recorded"
  pass "a check's newer Resume lifts its own stranded Hold, and never a hold placed in between"
}

test_a_newer_hold_finishes_its_check_stranded_hold() {
  local home real
  home=$(make_home auto-stranded-hold)
  add_item "$home" w1 acme/widgets#1
  add_item "$home" w2 acme/widgets#2
  real=$TASKS_AXI_BIN
  # $home/kill-<id>: that item's next hold lands, then the hold script is killed.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = hold ] && [ -f "$home/kill-\$2" ]; then
  rm -f "$home/kill-\$2"
  "$real" "\$@" >/dev/null || exit 1
  p=\$PPID
  while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
    p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
  done
  [ "\$p" -le 1 ] || kill -9 "\$p"
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  # The Hold lands but stops before its owner is finished; the same check's
  # newer Hold arrives before the first Hold's retry.
  : > "$home/kill-w1"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null 2>&1 || true
  assert_equals true "$(jq .pending "$home/data/w1/hold-owner.json")" "the Hold stopped with a pending owner"
  bridge_note "$home" 2 "hold acme/widgets#1 auto chk" >/dev/null || fail "the newer Hold failed"
  assert_equals "chk 1" "$(run_captain "$home" owner w1)" "the newer Hold finished the earlier placement's owner"
  assert_contains "$(hold_entry "$home" w1 .auto)" "chk" "holds.json shows the check's owner"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "the first Hold's retry failed"
  assert_equals "chk 1" "$(run_captain "$home" owner w1)" "the skipped retry left the owner finished"
  bridge_note "$home" 3 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w1 && fail "the check's Resume left its own hold"
  # Another check's newer Hold never finishes it, and a decision placed in
  # between is never claimed.
  : > "$home/kill-w2"
  bridge_note "$home" 11 "hold acme/widgets#2 auto chk" >/dev/null 2>&1 || true
  bridge_note "$home" 12 "hold acme/widgets#2 auto other" >/dev/null || fail "the other check's Hold failed"
  assert_equals true "$(jq .pending "$home/data/w2/hold-owner.json")" "another check's Hold left the record pending"
  run_captain "$home" hold w2 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 13 "hold acme/widgets#2 auto chk" >/dev/null || fail "the later Hold failed"
  run_captain "$home" owner w2 >/dev/null && fail "a later Hold claimed the decision"
  bridge_note "$home" 14 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w2 || fail "the check's Resume lifted a decision"
  pass "a check's newer Hold finishes its own stranded Hold, and never another hold"
}

test_a_delayed_plain_hold_takes_over_a_pending_automatic_hold() {
  local home real
  home=$(make_home plain-over-pending)
  add_item "$home" w1 acme/widgets#1
  add_item "$home" w2 acme/widgets#1
  add_item "$home" w3 acme/widgets#3
  real=$TASKS_AXI_BIN
  # $home/kill-<id>: that item's next hold lands, then the hold script is killed.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$1" = hold ] && [ -f "$home/kill-\$2" ]; then
  rm -f "$home/kill-\$2"
  "$real" "\$@" >/dev/null || exit 1
  p=\$PPID
  while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
    p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
  done
  [ "\$p" -le 1 ] || kill -9 "\$p"
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  # The check's Hold lands on both items, the second one left pending; a
  # newer note from another check changes nothing; then the person's plain
  # Hold, sent before that newer note, arrives.
  : > "$home/kill-w2"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null 2>&1 || true
  assert_equals true "$(jq .pending "$home/data/w2/hold-owner.json")" "the second item's owner was left pending"
  bridge_note "$home" 3 "hold acme/widgets#1 auto other" >/dev/null || fail "the other check's Hold failed"
  assert_equals "3 acme/widgets#1 hold auto:other held=0 kept=2" "$(applied_line "$home" 3)" "the newer note changed nothing"
  bridge_note "$home" 2 "hold acme/widgets#1" >/dev/null || fail "the delayed plain Hold failed"
  bridge_note "$home" 4 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w1 || fail "the check's Resume lifted the first item the person held"
  run_captain "$home" open w2 || fail "the check's Resume lifted a pending hold the person took over"
  assert_equals "4 acme/widgets#1 resume auto:chk lifted=0 kept=2" "$(applied_line "$home" 4)" "the Resume kept both"
  # A single item whose only hold is pending is taken over too.
  : > "$home/kill-w3"
  bridge_note "$home" 11 "hold acme/widgets#3 auto chk" >/dev/null 2>&1 || true
  assert_equals true "$(jq .pending "$home/data/w3/hold-owner.json")" "the item's owner was left pending"
  bridge_note "$home" 13 "hold acme/widgets#3 auto other" >/dev/null || fail "the other check's Hold failed"
  bridge_note "$home" 12 "hold acme/widgets#3" >/dev/null || fail "the delayed plain Hold failed"
  bridge_note "$home" 14 "resume acme/widgets#3 if-auto chk" >/dev/null || fail "resume failed"
  run_captain "$home" open w3 || fail "the check's Resume lifted a pending hold the person took over"
  pass "a delayed plain Hold takes over a pending automatic hold after a newer no-op"
}

test_only_a_deciding_plain_note_hides_a_delayed_plain_hold() {
  local home
  home=$(make_home plain-decided)
  add_item "$home" w1 acme/widgets#1
  add_item "$home" w2 acme/widgets#2
  # Automatic Hold; then the person's newer Resume, which leaves the hold
  # because the check placed it with a later message (it changed nothing);
  # then the person's delayed plain Hold; then the check's Resume.
  bridge_note "$home" 5 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 4 "resume acme/widgets#1" >/dev/null || fail "plain Resume failed"
  assert_equals "4 acme/widgets#1 resume decided=" "$(applied_line "$home" 4)" "the newer Resume changed nothing"
  run_captain "$home" open w1 || fail "the plain Resume lifted a later automatic hold"
  bridge_note "$home" 3 "hold acme/widgets#1" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "3 acme/widgets#1 hold decided=w1" "$(applied_line "$home" 3)" "the delayed plain Hold was applied"
  bridge_note "$home" 7 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open w1 || fail "the check's Resume lifted the person's delayed Hold"
  run_captain "$home" owner w1 >/dev/null && fail "the check still owns the hold the person took over"
  assert_contains "$(hold_entry "$home" w1 .hold_reason)" "the captain held" "the hold shows the person"
  assert_equals null "$(hold_entry "$home" w1 .auto)" "holds.json shows no automatic owner"
  # One fact changed: the in-between note is the person's later Resume that
  # took effect. The delayed Hold is skipped; the item stays free.
  bridge_note "$home" 15 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 16 "resume acme/widgets#2" >/dev/null || fail "plain Resume failed"
  assert_equals "16 acme/widgets#2 resume decided=w2" "$(applied_line "$home" 16)" "the person's Resume took effect"
  bridge_note "$home" 13 "hold acme/widgets#2" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "" "$(applied_line "$home" 13)" "the delayed plain Hold was skipped"
  bridge_note "$home" 17 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open w2 && fail "a delayed Hold older than the person's own Resume held the item"
  pass "a delayed plain Hold is hidden only by the person's later note that decided the hold"
}

test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided() {
  local home
  home=$(make_home plain-per-item)
  add_item "$home" x1 acme/widgets#1
  add_item "$home" x2 acme/widgets#1
  add_item "$home" y1 acme/widgets#2
  add_item "$home" y2 acme/widgets#2
  add_item "$home" z1 acme/widgets#3
  add_item "$home" z2 acme/widgets#3
  add_item "$home" v1 acme/widgets#4
  add_item "$home" v2 acme/widgets#4
  add_item "$home" p1 acme/widgets#5
  add_item "$home" p2 acme/widgets#5
  write_once_stand_in "$home"
  # The person's Hold holds x1; the person's newer Resume frees x1 only; the
  # check's later Hold lands on x1 and x2; the person's delayed Hold arrives;
  # then the check's Resume.
  bridge_note "$home" 5 "hold acme/widgets#1" >/dev/null || fail "plain Hold failed"
  bridge_note "$home" 20 "resume acme/widgets#1" >/dev/null || fail "plain Resume failed"
  assert_equals "20 acme/widgets#1 resume decided=x1" "$(applied_line "$home" 20)" "the Resume names the item it freed"
  bridge_note "$home" 30 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic Hold failed"
  assert_equals "30 acme/widgets#1 hold auto:chk held=2 kept=0" "$(applied_line "$home" 30)" "the check held both items"
  bridge_note "$home" 10 "hold acme/widgets#1" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "10 acme/widgets#1 hold decided=x2" "$(applied_line "$home" 10)" "the delayed Hold decided only the item no later note decided"
  bridge_note "$home" 40 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open x1 && fail "the check's Resume left its own hold on the item the person freed"
  run_captain "$home" open x2 || fail "the check's Resume lifted the item the person's delayed Hold took over"
  run_captain "$home" owner x2 >/dev/null && fail "the check still owns the hold the person took over"
  assert_contains "$(hold_entry "$home" x2 .hold_reason)" "the captain held" "the hold shows the person"
  assert_equals null "$(hold_entry "$home" x2 .auto)" "holds.json shows no automatic owner"
  assert_equals "40 acme/widgets#1 resume auto:chk lifted=1 kept=1" "$(applied_line "$home" 40)" "the Resume lifted one and kept one"
  # One fact changed: the person's Resume also freed the second item, so the
  # delayed Hold is skipped on both and the second item stays free.
  bridge_note "$home" 105 "hold acme/widgets#2" >/dev/null || fail "plain Hold failed"
  bridge_note "$home" 106 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  run_captain "$home" open y2 || fail "the check did not hold the second item"
  bridge_note "$home" 120 "resume acme/widgets#2" >/dev/null || fail "plain Resume failed"
  assert_equals "120 acme/widgets#2 resume decided=y1,y2" "$(applied_line "$home" 120)" "the Resume names both items it freed"
  bridge_note "$home" 130 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  assert_equals "chk 130" "$(run_captain "$home" owner y1)" "the check's later Hold re-held the first item"
  assert_equals "chk 130" "$(run_captain "$home" owner y2)" "the check's later Hold re-held the second item"
  bridge_note "$home" 110 "hold acme/widgets#2" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "chk 130" "$(run_captain "$home" owner y2)" "the skipped Hold left the second item to the check"
  assert_equals "" "$(applied_line "$home" 110)" "the delayed Hold was skipped on every item"
  bridge_note "$home" 140 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open y1 && fail "the first item stayed held"
  run_captain "$home" open y2 && fail "a delayed Hold older than the person's Resume of the same item held it"
  # A plain record from the version before, with no per-item field, still
  # counts as deciding every item of a spec with several.
  mkdir -p "$home/state/bridge-hold-applied"
  echo "220 acme/widgets#3 resume" >> "$home/state/bridge-hold-applied/ids"
  bridge_note "$home" 230 "hold acme/widgets#3 auto chk" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 210 "hold acme/widgets#3" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "" "$(applied_line "$home" 210)" "an older-version Resume hides the delayed Hold on every item"
  assert_equals "chk 230" "$(run_captain "$home" owner z1)" "the check still owns its hold on the first item"
  assert_equals "chk 230" "$(run_captain "$home" owner z2)" "the check still owns its hold on the second item"
  # A plain Hold that takes over two automatic holds names both it decided.
  bridge_note "$home" 300 "hold acme/widgets#4 auto chk" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 310 "hold acme/widgets#4" >/dev/null || fail "plain Hold failed"
  assert_equals "310 acme/widgets#4 hold decided=v1,v2" "$(applied_line "$home" 310)" "the Hold names both items it held"
  run_captain "$home" owner v1 >/dev/null && fail "the check still owns the first item the person held"
  run_captain "$home" owner v2 >/dev/null && fail "the check still owns the second item the person held"
  # The finding's sequence with the later automatic hold still pending on
  # the second item (its placement stopped right after the hold landed): the
  # delayed plain Hold takes it over just the same.
  bridge_note "$home" 405 "hold acme/widgets#5" >/dev/null || fail "plain Hold failed"
  bridge_note "$home" 420 "resume acme/widgets#5" >/dev/null || fail "plain Resume failed"
  echo kill > "$home/mode-p2"
  bridge_note "$home" 430 "hold acme/widgets#5 auto chk" >/dev/null 2>&1 || true
  assert_equals true "$(jq .pending "$home/data/p2/hold-owner.json")" "the second item's automatic hold is pending"
  assert_equals "chk 430" "$(run_captain "$home" owner p2 --placed)" "the pending hold is the check's"
  bridge_note "$home" 410 "hold acme/widgets#5" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "410 acme/widgets#5 hold decided=p2" "$(applied_line "$home" 410)" "the delayed Hold took over the pending item"
  bridge_note "$home" 440 "resume acme/widgets#5 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open p1 && fail "the check's Resume left its own hold on the item the person freed"
  run_captain "$home" open p2 || fail "the check's Resume lifted the pending item the person took over"
  run_captain "$home" owner p2 --placed >/dev/null && fail "the check still owns the pending item the person took over"
  assert_contains "$(hold_entry "$home" p2 .hold_reason)" "the captain held" "the hold shows the person"
  pass "a delayed plain Hold is hidden only on items a later plain note decided"
}

# The kill stand-ins for test_a_killed_owner_retry_never_leaves_a_hold_without_owner.
# Inside an fm-captain-hold.sh process, every tasks-axi call and every mv or rm
# naming hold-owner.json is one step. With $home/step-target holding
# `<K> before|after`, step K kills that fm-captain-hold.sh with kill -9, before
# doing the step or right after it; $home/step-count counts the steps seen.
# $home/landkill-<id> instead lands that item's next hold and then kills.
write_owner_retry_stand_ins() {  # <home>
  local home=$1 real=$TASKS_AXI_BIN tool
  cat > "$home/fakebin/owner-step" <<SH
#!/usr/bin/env bash
# owner-step <real-command> <args...>
real=\$1; shift
hold_script() {
  p=\$PPID
  while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
    p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
  done
  [ "\$p" -gt 1 ] && echo "\$p"
}
if [ "\${real##*/}" = tasks-axi ] && [ "\$1" = hold ] && [ -f "$home/landkill-\$2" ]; then
  rm -f "$home/landkill-\$2"
  "\$real" "\$@" >/dev/null || exit 1
  p=\$(hold_script) && kill -9 "\$p"
  exit 1
fi
if [ -f "$home/step-target" ]; then
  case "\${real##*/}" in
    tasks-axi) counted=1 ;;
    *) counted=0; case " \$* " in *hold-owner.json*) counted=1 ;; esac ;;
  esac
  if [ "\$counted" = 1 ] && p=\$(hold_script); then
    n=\$(( \$(cat "$home/step-count" 2>/dev/null || echo 0) + 1 ))
    echo "\$n" > "$home/step-count"
    read -r k when < "$home/step-target"
    if [ "\$n" = "\$k" ]; then
      if [ "\$when" = before ]; then kill -9 "\$p"; exit 1; fi
      "\$real" "\$@"; rc=\$?
      kill -9 "\$p"
      exit "\$rc"
    fi
  fi
fi
exec "\$real" "\$@"
SH
  chmod +x "$home/fakebin/owner-step"
  printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "$home/fakebin/owner-step" "$real" > "$home/fakebin/tasks-axi"
  for tool in mv rm; do
    printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "$home/fakebin/owner-step" "/bin/$tool" > "$home/fakebin/$tool"
  done
  chmod +x "$home/fakebin/tasks-axi" "$home/fakebin/mv" "$home/fakebin/rm"
}

test_a_killed_owner_retry_never_leaves_a_hold_without_owner() {
  local home when k n item spec hold_mid resume_mid file reached
  home=$(make_home owner-retry-kill)
  write_owner_retry_stand_ins "$home"
  # A kill right after step K leaves what a kill right before step K+1 does, so
  # one kill before the first step and one after every step cover each point.
  n=0
  for when in before after; do
    k=0
    while :; do
      k=$((k + 1)) n=$((n + 1))
      [ "$when:$k" != before:2 ] || break
      [ "$k" -le 60 ] || fail "the retry never ran to its end ($when)"
      item=k$n spec="acme/widgets#$n" hold_mid=$((n * 10 + 1)) resume_mid=$((n * 10 + 2))
      file="$home/data/$item/hold-owner.json"
      add_item "$home" "$item" "$spec"
      # The check's placement lands its hold and is killed before finishing.
      : > "$home/landkill-$item"
      bridge_note "$home" "$hold_mid" "hold $spec auto chk" >/dev/null 2>&1 || true
      assert_equals true "$(jq .pending "$file")" "the first placement stopped with a pending owner ($when $k)"
      # Its retry is killed at step K.
      echo 0 > "$home/step-count"
      echo "$k $when" > "$home/step-target"
      bridge_note "$home" "$hold_mid" "hold $spec auto chk" >/dev/null 2>&1 || true
      /bin/rm -f "$home/step-target"
      reached=$(cat "$home/step-count")
      run_captain "$home" open "$item" || fail "the hold was lost at step $k ($when)"
      [ -f "$file" ] || fail "a kill at step $k ($when) of the retry left the hold with no owner"
      jq -e . "$file" >/dev/null 2>&1 || fail "a kill at step $k ($when) left an unreadable owner record"
      assert_equals "chk $hold_mid" "$(run_captain "$home" owner "$item" --placed)" \
        "after a kill at step $k ($when) the record still names the check for this hold"
      if [ $((k % 2)) = 1 ]; then
        bridge_note "$home" "$hold_mid" "hold $spec auto chk" >/dev/null || fail "the last retry failed ($when $k)"
        assert_equals "chk $hold_mid" "$(run_captain "$home" owner "$item")" "the retry finishes the hold ($when $k)"
      fi
      bridge_note "$home" "$resume_mid" "resume $spec if-auto chk" >/dev/null || fail "the check's Resume failed ($when $k)"
      run_captain "$home" open "$item" && fail "the check's Resume left its own hold after a kill at step $k ($when)"
      [ "$reached" -ge "$k" ] || break
    done
  done
  pass "a kill at any step of an owner retry leaves the old or the new owner record, and the check finishes or lifts it"
}


# A tasks-axi stand-in for the cases below: $home/mode-<id> makes that item's
# next `hold` or `unhold` act once as the file says: `refuse` fails without
# changing anything, `kill` lands it and then kills the fm-captain-hold.sh
# that ran it, `killbefore` kills that fm-captain-hold.sh before it lands.
write_once_stand_in() {  # <home>
  local home=$1 real=$TASKS_AXI_BIN
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if { [ "\$1" = hold ] || [ "\$1" = unhold ]; } && [ -f "$home/mode-\$2" ]; then
  mode=\$(cat "$home/mode-\$2"); /bin/rm -f "$home/mode-\$2"
  hold_script() {
    p=\$PPID
    while [ "\$p" -gt 1 ] && ! ps -o command= -p "\$p" | grep -q 'fm-captain-hold[.]sh'; do
      p=\$(ps -o ppid= -p "\$p" | tr -d ' ')
    done
    [ "\$p" -gt 1 ] && echo "\$p"
  }
  case "\$mode" in
    refuse) echo "refused" >&2; exit 1 ;;
    kill) "$real" "\$@" >/dev/null || exit 1; p=\$(hold_script) && kill -9 "\$p"; exit 1 ;;
    killbefore) p=\$(hold_script) && kill -9 "\$p"; exit 1 ;;
  esac
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
}

test_an_older_resume_never_lifts_a_newer_hold_of_its_check() {
  local home decision rc
  home=$(make_home auto-newer-hold-unrecorded)
  add_item "$home" r1 acme/widgets#1
  add_item "$home" r2 acme/widgets#1
  write_once_stand_in "$home"
  # The check's newer Hold lands on the first item and fails on the second,
  # so it is not yet in the applied record.
  echo refuse > "$home/mode-r2"
  bridge_note "$home" 3 "hold acme/widgets#1 auto chk" >/dev/null 2>&1 || true
  assert_equals "chk 3" "$(run_captain "$home" owner r1)" "the newer Hold finished on the first item"
  run_captain "$home" open r2 && fail "the refused item was held"
  [ -z "$(applied_line "$home" 3)" ] || fail "the interrupted Hold was recorded as applied"
  # Under the item's lock, a Resume from an older message of the same check
  # lifts nothing: the finished owner names a later message.
  decision="$home/decision"
  printf 'resume acme/widgets#1 if-auto chk (from the Bridge, message 2)\n' > "$decision"
  rc=0
  run_captain "$home" answer r1 --decision-file "$decision" --release --if-auto chk --auto-message 2 >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "an older Resume of the same check lifts nothing under the lock"
  run_captain "$home" open r1 || fail "an older Resume lifted the newer Hold's item"
  # The delayed older Resume note changes nothing either.
  bridge_note "$home" 2 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the delayed Resume failed"
  run_captain "$home" open r1 || fail "the delayed older Resume lifted the newer Hold's item"
  assert_equals "chk 3" "$(run_captain "$home" owner r1)" "the newer Hold still owns the first item"
  # The Hold's retry finishes, and the check's next Resume lifts both.
  bridge_note "$home" 3 "hold acme/widgets#1 auto chk" >/dev/null || fail "the Hold's retry failed"
  assert_equals "chk 3" "$(run_captain "$home" owner r2)" "the retry held the second item"
  bridge_note "$home" 4 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open r1 && fail "the check's newer Resume left the first item held"
  run_captain "$home" open r2 && fail "the check's newer Resume left the second item held"
  pass "an older Resume never lifts a newer Hold of its check that is not yet recorded"
}

test_a_retried_plain_note_keeps_each_item_it_decided() {
  local home ident
  home=$(make_home plain-retry-per-item)
  add_item "$home" a1 acme/widgets#1
  add_item "$home" a2 acme/widgets#1
  add_item "$home" b1 acme/widgets#2
  add_item "$home" b2 acme/widgets#2
  add_item "$home" c1 acme/widgets#3
  add_item "$home" c2 acme/widgets#4
  write_once_stand_in "$home"
  # The person's newer Resume frees the first item and fails on the second.
  bridge_note "$home" 5 "hold acme/widgets#1" >/dev/null || fail "plain Hold failed"
  bridge_note "$home" 6 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic Hold failed"
  run_captain "$home" open a2 || fail "the check did not hold the second item"
  echo refuse > "$home/mode-a2"
  bridge_note "$home" 20 "resume acme/widgets#1" >/dev/null 2>&1 || true
  run_captain "$home" open a1 && fail "the Resume did not free the first item"
  run_captain "$home" open a2 || fail "the refused item was freed"
  [ -z "$(applied_line "$home" 20)" ] || fail "the interrupted Resume was recorded as applied"
  # A decision holds the freed item meanwhile; the retry leaves it held and
  # still counts the item as decided.
  run_captain "$home" hold a1 --reason "a decision arrived" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 20 "resume acme/widgets#1" >/dev/null || fail "the Resume's retry failed"
  run_captain "$home" open a1 || fail "the retry released the decision placed after it freed the item"
  assert_contains "$(hold_entry "$home" a1 .hold_reason)" "a decision arrived" "the decision stands"
  run_captain "$home" open a2 && fail "the retry did not free the second item"
  assert_equals "20 acme/widgets#1 resume decided=a1,a2" "$(applied_line "$home" 20)" \
    "the retry records both items the Resume decided"
  # So a delayed older plain Hold is skipped on both.
  bridge_note "$home" 10 "hold acme/widgets#1" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "" "$(applied_line "$home" 10)" "the delayed Hold was skipped on both items"
  assert_contains "$(hold_entry "$home" a1 .hold_reason)" "a decision arrived" "the decision still stands"
  run_captain "$home" open a2 && fail "the delayed Hold re-held the item the person's Resume freed"
  # The person's plain Hold takes over the first item and fails on the
  # second; its retry still names both.
  bridge_note "$home" 30 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  echo refuse > "$home/mode-b2"
  bridge_note "$home" 50 "hold acme/widgets#2" >/dev/null 2>&1 || true
  run_captain "$home" owner b1 >/dev/null && fail "the plain Hold did not take over the first item"
  [ -z "$(applied_line "$home" 50)" ] || fail "the interrupted Hold was recorded as applied"
  bridge_note "$home" 50 "hold acme/widgets#2" >/dev/null || fail "the Hold's retry failed"
  assert_equals "50 acme/widgets#2 hold decided=b1,b2" "$(applied_line "$home" 50)" \
    "the retry records both items the Hold decided"
  run_captain "$home" owner b2 >/dev/null && fail "the retry did not take over the second item"
  # A Resume that stopped right after releasing an item, before noting it:
  # its retry finds a hold placed since (a new stamp) and leaves it.
  bridge_note "$home" 61 "hold acme/widgets#3" >/dev/null || fail "plain Hold failed"
  ident=$(run_captain "$home" open c1 --identity) || fail "could not read the hold"
  printf 'released by hand\n' > "$home/released"
  run_captain "$home" answer c1 --decision-file "$home/released" --release >/dev/null || fail "release failed"
  FM_CAPTAIN_HOLD_NOW=2099-01-01T00:00:00Z run_captain "$home" hold c1 --reason "a later decision" >/dev/null \
    || fail "decision hold failed"
  printf '70 acme/widgets#3 resume try=c1 %s\n' "$ident" >> "$home/state/bridge-hold-applied/partial"
  bridge_note "$home" 70 "resume acme/widgets#3" >/dev/null || fail "the Resume's retry failed"
  run_captain "$home" open c1 || fail "the retry released a hold placed after its own release"
  assert_equals "70 acme/widgets#3 resume decided=c1" "$(applied_line "$home" 70)" "the retry counts the item it freed"
  # One that stopped before its release landed: the hold is the one it saw,
  # and the retry releases it.
  bridge_note "$home" 81 "hold acme/widgets#4" >/dev/null || fail "plain Hold failed"
  ident=$(run_captain "$home" open c2 --identity) || fail "could not read the hold"
  printf '90 acme/widgets#4 resume try=c2 %s\n' "$ident" >> "$home/state/bridge-hold-applied/partial"
  bridge_note "$home" 90 "resume acme/widgets#4" >/dev/null || fail "the Resume's retry failed"
  run_captain "$home" open c2 && fail "the retry did not release the hold it had not yet released"
  assert_equals "90 acme/widgets#4 resume decided=c2" "$(applied_line "$home" 90)" "the retry counts the item it freed"
  [ -z "$(awk '$1 == 20 || $1 == 50 || $1 == 70 || $1 == 90' "$home/state/bridge-hold-applied/partial")" ] \
    || fail "a recorded note left its progress lines"
  pass "a retried plain note keeps every item it decided and never releases a hold placed since"
}

test_a_stopped_resume_never_lifts_a_hold_placed_in_the_same_second() {
  local home t before after
  home=$(make_home plain-retry-same-second)
  add_item "$home" e1 acme/widgets#5
  add_item "$home" e2 acme/widgets#6
  write_once_stand_in "$home"
  # Every hold below is stamped in one second, as if all of it happened at once.
  t=2030-01-01T00:00:00Z
  # The Resume stops right after its release has freed the item, before it
  # notes the item as decided.
  FM_CAPTAIN_HOLD_NOW=$t bridge_note "$home" 101 "hold acme/widgets#5" >/dev/null || fail "plain Hold failed"
  before=$(run_captain "$home" open e1 --identity) || fail "could not read the hold"
  echo kill > "$home/mode-e1"
  bridge_note "$home" 110 "resume acme/widgets#5" >/dev/null 2>&1 || true
  run_captain "$home" open e1 && fail "the stopped Resume did not free the item"
  [ -z "$(applied_line "$home" 110)" ] || fail "the stopped Resume was recorded as applied"
  # A decision holds the freed item in that same second: its stamp is the
  # stamp the Resume found and it carries one record more.
  FM_CAPTAIN_HOLD_NOW=$t run_captain "$home" hold e1 --reason "a later decision" >/dev/null \
    || fail "decision hold failed"
  after=$(run_captain "$home" open e1 --identity) || fail "could not read the new hold"
  assert_equals "${before%%#*}#$(( ${before##*#} + 1 ))" "$after" "the new hold looks like a stopped release"
  [ ! -e "$home/data/e1/bridge-release" ] || fail "the new hold kept the Resume's release mark"
  bridge_note "$home" 110 "resume acme/widgets#5" >/dev/null || fail "the Resume's retry failed"
  run_captain "$home" open e1 || fail "the retry released the hold placed in the same second"
  assert_contains "$(hold_entry "$home" e1 .hold_reason)" "a later decision" "the decision stands"
  assert_equals "110 acme/widgets#5 resume decided=e1" "$(applied_line "$home" 110)" "the retry counts the item it freed"
  # The Resume stops after writing its release record but before the hold is
  # lifted: the same stamp and one record more, with its mark, so the retry
  # lifts it.
  FM_CAPTAIN_HOLD_NOW=$t bridge_note "$home" 121 "hold acme/widgets#6" >/dev/null || fail "plain Hold failed"
  before=$(run_captain "$home" open e2 --identity) || fail "could not read the hold"
  echo refuse > "$home/mode-e2"
  bridge_note "$home" 130 "resume acme/widgets#6" >/dev/null 2>&1 || true
  after=$(run_captain "$home" open e2 --identity) || fail "the stopped release freed the item"
  assert_equals "${before%%#*}#$(( ${before##*#} + 1 ))" "$after" "the stopped release wrote its record"
  bridge_note "$home" 130 "resume acme/widgets#6" >/dev/null || fail "the Resume's retry failed"
  run_captain "$home" open e2 && fail "the retry did not finish its own release"
  assert_equals "130 acme/widgets#6 resume decided=e2" "$(applied_line "$home" 130)" "the retry counts the item it freed"
  [ ! -e "$home/data/e1/bridge-release" ] && [ ! -e "$home/data/e2/bridge-release" ] \
    || fail "a recorded Resume left its release mark"
  pass "a stopped Resume never lifts a hold placed in the same second, and still finishes its own release"
}

test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner() {
  local home rc
  home=$(make_home takeover-stop)
  add_item "$home" d1 acme/widgets#1
  add_item "$home" d2 acme/widgets#2
  add_item "$home" d3 acme/widgets#3
  add_item "$home" d4 acme/widgets#4
  write_once_stand_in "$home"
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 2 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  # A decision taking over the hold stops before its hold lands: the check
  # still owns its hold and its Resume lifts it.
  echo killbefore > "$home/mode-d1"
  rc=0
  run_captain "$home" hold d1 --reason "a decision arrived" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "the stopped decision reported success"
  assert_equals "chk 1" "$(run_captain "$home" owner d1)" "the check still owns the hold the decision never replaced"
  bridge_note "$home" 11 "resume acme/widgets#1 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open d1 && fail "the check could not lift its own hold after a stopped takeover"
  # One that stops right after its hold lands: the decision is in place and
  # the check owns nothing.
  echo kill > "$home/mode-d2"
  rc=0
  run_captain "$home" hold d2 --reason "a decision arrived" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "the stopped decision reported success"
  run_captain "$home" owner d2 >/dev/null 2>&1 && fail "the check still owns a hold the decision replaced"
  bridge_note "$home" 12 "resume acme/widgets#2 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open d2 || fail "the check's Resume lifted the decision"
  # A Park over the check's hold, stopped before and after its hold lands.
  bridge_note "$home" 3 "hold acme/widgets#3 auto chk" >/dev/null || fail "automatic Hold failed"
  echo killbefore > "$home/mode-d3"
  bridge_note "$home" 4 "park acme/widgets#3 move mv-a" >/dev/null 2>&1 || true
  assert_equals "chk 3" "$(run_captain "$home" owner d3)" "the check still owns the hold the Park never replaced"
  bridge_note "$home" 4 "park acme/widgets#3 move mv-a" >/dev/null || fail "the Park's retry failed"
  run_captain "$home" owner d3 >/dev/null 2>&1 && fail "the Park's retry left the check owning its hold"
  bridge_note "$home" 5 "hold acme/widgets#4 auto chk" >/dev/null || fail "automatic Hold failed"
  echo kill > "$home/mode-d4"
  bridge_note "$home" 6 "park acme/widgets#4 move mv-b" >/dev/null 2>&1 || true
  run_captain "$home" open d4 || fail "the Park's hold did not land"
  run_captain "$home" owner d4 >/dev/null 2>&1 && fail "the check still owns the Park's hold"
  bridge_note "$home" 6 "park acme/widgets#4 move mv-b" >/dev/null || fail "the Park's retry failed"
  assert_equals mv-b "$(jq -r .park "$home/data/d4/hold-owner.json")" "the Park's retry recorded its own hold"
  bridge_note "$home" 13 "resume acme/widgets#4 if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_captain "$home" open d4 || fail "the check's Resume lifted the Park"
  bridge_note "$home" 7 "unpark acme/widgets#4 move mv-c" >/dev/null || fail "unpark failed"
  run_captain "$home" open d4 && fail "the Unpark did not lift its Park's hold"
  pass "a takeover stopped before or after its hold lands leaves the old owner or the new hold, never an ownerless hold"
}

test_a_plain_hold_asks_each_taken_over_worker_to_stop() {
  local home
  home=$(make_home plain-hold-stop-each)
  add_item "$home" s1 acme/widgets#1
  add_item "$home" s2 acme/widgets#1
  add_item "$home" u1 acme/widgets#2
  add_item "$home" u2 acme/widgets#2
  printf 'kind=ship\nspec=acme/widgets#1\n' > "$home/state/s1.meta"
  printf 'kind=ship\nspec=acme/widgets#1\n' > "$home/state/s2.meta"
  printf 'kind=ship\nspec=acme/widgets#2\n' > "$home/state/u1.meta"
  printf 'kind=ship\nspec=acme/widgets#2\n' > "$home/state/u2.meta"
  # The check's Hold stopped before asking the second worker to stop.
  bridge_note "$home" 1 "hold acme/widgets#1 auto chk" >/dev/null || fail "automatic Hold failed"
  /bin/rm -f "$home/state/s2.hold-stop"
  bridge_note "$home" 2 "hold acme/widgets#1" >/dev/null || fail "plain Hold failed"
  [ -e "$home/state/s2.hold-stop" ] || fail "the plain Hold took over the second item without asking its worker to stop"
  # The same when the first item is hidden by the person's later Resume.
  bridge_note "$home" 5 "hold acme/widgets#2" >/dev/null || fail "plain Hold failed"
  bridge_note "$home" 20 "resume acme/widgets#2" >/dev/null || fail "plain Resume failed"
  bridge_note "$home" 30 "hold acme/widgets#2 auto chk" >/dev/null || fail "automatic Hold failed"
  /bin/rm -f "$home/state/u1.hold-stop" "$home/state/u2.hold-stop"
  bridge_note "$home" 10 "hold acme/widgets#2" >/dev/null || fail "the delayed plain Hold failed"
  assert_equals "10 acme/widgets#2 hold decided=u2" "$(applied_line "$home" 10)" "the delayed Hold took over only the second item"
  [ -e "$home/state/u2.hold-stop" ] || fail "the delayed Hold took over the second item without asking its worker to stop"
  [ ! -e "$home/state/u1.hold-stop" ] || fail "the delayed Hold asked the hidden item's worker to stop"
  pass "a plain Hold asks the worker of every item it takes over to stop"
}


# A plain Hold over two items takes over the check's hold on the first and
# stops on the second, either just after its hold lands (kill) or just before
# (killbefore). The second item is then released (<release>: `answer`, a
# release outside the Bridge's plain notes; `resume`, the person's plain
# Resume; `check`, the check's own automatic Resume), the Hold is retried, a
# still older plain Hold arrives, then the check's Resume.
retried_hold_case() {  # <home> <spec> <first> <second> <base-id> <kill|killbefore> <answer|resume|check>
  local home=$1 spec=$2 a=$3 b=$4 n=$5 stop=$6 release=$7 decision
  bridge_note "$home" $((n + 30)) "hold $spec auto chk" >/dev/null || fail "automatic Hold failed"
  echo "$stop" > "$home/mode-$b"
  bridge_note "$home" $((n + 50)) "hold $spec" >/dev/null 2>&1 || true
  [ -z "$(applied_line "$home" $((n + 50)))" ] || fail "the stopped plain Hold was recorded as applied"
  awk -v m=$((n + 50)) -v f="try=$b" '$1 == m && $4 == f { found = 1 } END { exit !found }' \
    "$home/state/bridge-hold-applied/partial" || fail "the stopped plain Hold did not note its try on $b"
  awk -v m=$((n + 50)) -v f="decided=$b" '$1 == m && $4 == f { found = 1 } END { exit found }' \
    "$home/state/bridge-hold-applied/partial" || fail "the stopped plain Hold noted $b as decided"
  if [ "$stop" = kill ]; then
    run_captain "$home" open "$b" || fail "the takeover's hold did not land on $b"
    run_refresh "$home" || fail "refresh failed"
    assert_contains "$(hold_entry "$home" "$b" .hold_reason)" "the captain held" "the person's hold landed on $b"
    run_captain "$home" owner "$b" >/dev/null 2>&1 && fail "the check could still lift the person's hold on $b"
  else
    assert_equals "chk $((n + 30))" "$(run_captain "$home" owner "$b")" "the check still owns $b"
  fi
  case "$release" in
    answer)
      decision="$home/decision-$b.txt"
      printf 'go\n' > "$decision"
      run_captain "$home" answer "$b" --decision-file "$decision" --release >/dev/null || fail "release failed" ;;
    resume)
      bridge_note "$home" $((n + 60)) "resume $spec" >/dev/null || fail "plain Resume failed"
      run_captain "$home" open "$a" && fail "the plain Resume left $a held"
      assert_equals "$((n + 60)) $spec resume decided=$a,$b" "$(applied_line "$home" $((n + 60)))" "the plain Resume decided both items" ;;
    check)
      bridge_note "$home" $((n + 60)) "resume $spec if-auto chk" >/dev/null || fail "the check's Resume failed"
      run_captain "$home" open "$a" || fail "the check's Resume lifted the person's hold on $a" ;;
  esac
  run_captain "$home" open "$b" && fail "the release left $b held"
  bridge_note "$home" $((n + 50)) "hold $spec" >/dev/null || fail "the plain Hold's retry failed"
  bridge_note "$home" $((n + 10)) "hold $spec" >/dev/null || fail "the older plain Hold failed"
  bridge_note "$home" $((n + 70)) "resume $spec if-auto chk" >/dev/null || fail "the check's Resume failed"
  run_refresh "$home" || fail "refresh failed"
}

retried_hold_held() {  # <home> <spec> <second> <base-id> <first>: the retry held the second item again
  local home=$1 spec=$2 b=$3 n=$4 a=$5
  run_captain "$home" open "$b" || fail "the retried Hold left $b free"
  assert_contains "$(hold_entry "$home" "$b" .hold_reason)" "the captain held" "the person holds $b"
  run_captain "$home" owner "$b" >/dev/null 2>&1 && fail "the check owns $b"
  assert_equals null "$(hold_entry "$home" "$b" .auto)" "the holds file shows no automatic owner on $b"
  assert_equals "$((n + 50)) $spec hold decided=$a,$b" "$(applied_line "$home" $((n + 50)))" "the retry's record names $b"
  [ -z "$(applied_line "$home" $((n + 10)))" ] || fail "the older plain Hold was applied"
}

two_items() {  # <home> <spec> <first> <second>
  add_item "$1" "$3" "$2"
  add_item "$1" "$4" "$2"
  write_once_stand_in "$1"
}

test_a_retried_plain_hold_holds_again_an_item_released_after_its_takeover() {
  local home
  home=$(make_home plain-hold-retry-a)
  two_items "$home" acme/widgets#11 p1 p2
  retried_hold_case "$home" acme/widgets#11 p1 p2 0 kill answer
  retried_hold_held "$home" acme/widgets#11 p2 0 p1
  pass "case A: a retried plain Hold holds again an item released after its takeover landed"
}

test_a_retried_plain_hold_leaves_an_item_a_later_plain_resume_freed() {
  local home
  home=$(make_home plain-hold-retry-b)
  two_items "$home" acme/widgets#12 q1 q2
  retried_hold_case "$home" acme/widgets#12 q1 q2 100 kill resume
  run_captain "$home" open q2 && fail "the retried Hold re-held q2 after the person's later Resume"
  case "$(applied_line "$home" 150)" in
    "150 acme/widgets#12 hold decided=q1") ;;
    *) fail "the retry's record is not 'decided=q1': $(applied_line "$home" 150)" ;;
  esac
  [ -z "$(applied_line "$home" 110)" ] || fail "the older plain Hold was applied"
  pass "case B: a retried plain Hold leaves free an item the person's later plain Resume freed"
}

test_a_retried_plain_hold_holds_again_an_item_whose_takeover_never_landed() {
  local home
  home=$(make_home plain-hold-retry-c)
  two_items "$home" acme/widgets#13 s1 s2
  retried_hold_case "$home" acme/widgets#13 s1 s2 200 killbefore answer
  retried_hold_held "$home" acme/widgets#13 s2 200 s1
  # Case C2: the same stop, released by the check's own automatic Resume.
  home=$(make_home plain-hold-retry-c2)
  two_items "$home" acme/widgets#14 t1 t2
  retried_hold_case "$home" acme/widgets#14 t1 t2 300 killbefore check
  retried_hold_held "$home" acme/widgets#14 t2 300 t1
  pass "case C: a retried plain Hold holds again an item whose takeover never landed"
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
test_auto_resume_lifts_only_its_own_hold
test_auto_resume_after_takeover_between_read_and_apply
test_malformed_conditional_resume_is_refused
test_duplicate_and_older_notes_change_nothing
test_partial_resume_retry_finishes_without_lifting_a_new_hold
test_plain_resume_still_lifts_every_hold
test_a_newer_note_of_another_stream_never_hides_an_older_one
test_a_decision_placed_meanwhile_is_never_taken_over
test_an_interrupted_automatic_hold_keeps_its_owner
test_a_read_error_is_never_taken_as_free
test_an_unrecorded_note_is_not_acknowledged
test_an_automatic_note_needs_a_valid_message_id
test_a_stale_owner_never_owns_a_later_hold_with_the_same_reason
test_a_newer_resume_lifts_its_check_stranded_hold
test_a_newer_hold_finishes_its_check_stranded_hold
test_a_delayed_plain_hold_takes_over_a_pending_automatic_hold
test_only_a_deciding_plain_note_hides_a_delayed_plain_hold
test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided
test_a_killed_owner_retry_never_leaves_a_hold_without_owner
test_an_older_resume_never_lifts_a_newer_hold_of_its_check
test_a_retried_plain_note_keeps_each_item_it_decided
test_a_stopped_resume_never_lifts_a_hold_placed_in_the_same_second
test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner
test_a_plain_hold_asks_each_taken_over_worker_to_stop
test_a_retried_plain_hold_holds_again_an_item_released_after_its_takeover
test_a_retried_plain_hold_leaves_an_item_a_later_plain_resume_freed
test_a_retried_plain_hold_holds_again_an_item_whose_takeover_never_landed
