#!/usr/bin/env bash
# Behavior tests for the card a hold on Josh names (bin/fm-captain-hold.sh,
# docs/configuration.md "Bridge signals"): in a home with config/bridge-signals,
# a hold with no --on is firstmate's own, --on josh needs --card <board>/<key>
# naming a card open on the Bridge (a steps card for a hold on steps), and
# answering the card lifts that hold and no other. A refusal holds nothing.
# Real tasks-axi; the Bridge's board tool is a stand-in (tests/captain-hold-helpers.sh).
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-captain-hold-card)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

card_home() {  # <name>
  local home
  home=$(make_home "$1")
  : > "$home/config/bridge-signals"
  fake_board "$home" b/ask1:open b/ask2:open b/done1:answered b/steps1:open:steps
  tasks_in "$home" add t1 "One" --kind ship --repo widgets >/dev/null || fail "add t1"
  tasks_in "$home" add t2 "Two" --kind ship --repo widgets >/dev/null || fail "add t2"
  printf '%s\n' "$home"
}

held() { run_captain "$1" open "$2" >/dev/null 2>&1; }
on_of() { jq -r --arg i "$2" '.holds[] | select(.item == $i) | .on' "$1/state/holds.json"; }

test_no_on_is_firstmates_own_hold() {
  local home
  home=$(card_home own)
  run_captain "$home" hold t1 --reason "follow up" >/dev/null || fail "hold failed"
  assert_equals firstmate "$(on_of "$home" t1)" "a hold with no --on waits on firstmate"
  pass "a hold with no --on is firstmate's own"
}

test_hold_on_josh_needs_an_open_card() {
  local home err
  home=$(card_home needs-card)
  err=$(run_captain "$home" hold t1 --reason "pick" --on josh 2>&1) && fail "a hold on josh with no card was made"
  assert_contains "$err" "needs --card" "the refusal says what is missing"
  held "$home" t1 && fail "the refused hold left t1 held"
  run_captain "$home" hold t1 --reason "pick" --on josh --card b/done1 >/dev/null 2>&1 && fail "an answered card was accepted"
  run_captain "$home" hold t1 --reason "pick" --on josh --card b/missing >/dev/null 2>&1 && fail "an unknown card was accepted"
  run_captain "$home" hold t1 --reason "pick" --on josh --card nobody/ask1 >/dev/null 2>&1 && fail "an unknown board was accepted"
  run_captain "$home" hold t1 --reason "pick" --on josh --card ask1 >/dev/null 2>&1 && fail "a card with no board was accepted"
  held "$home" t1 && fail "a refused hold left t1 held"
  run_captain "$home" hold t1 --reason "pick" --on josh --card b/ask1 >/dev/null || fail "an open card was refused"
  assert_equals josh "$(on_of "$home" t1)" "the hold waits on josh"
  assert_equals b/ask1 "$(jq -r .card "$home/data/t1/hold-on.json")" "the card is recorded with the hold"
  pass "a hold on josh needs a card open on the Bridge"
}

test_card_is_for_a_hold_on_josh_only() {
  local home
  home=$(card_home card-only)
  run_captain "$home" hold t1 --reason "x" --card b/ask1 >/dev/null 2>&1 && fail "a card on a firstmate hold was accepted"
  run_captain "$home" hold t1 --reason "x" --on parked --card b/ask1 >/dev/null 2>&1 && fail "a card on a parked hold was accepted"
  held "$home" t1 && fail "a refused hold left t1 held"
  pass "a card goes only with a hold on josh"
}

test_a_hold_on_steps_names_a_steps_card() {
  local home
  home=$(card_home steps)
  run_captain "$home" hold t1 --reason "do these" --on josh --card b/steps1 >/dev/null 2>&1 && fail "a steps card held as a decision"
  run_captain "$home" hold t1 --reason "do these" --on josh --card b/ask1 --steps >/dev/null 2>&1 && fail "a decision card held as steps"
  run_captain "$home" hold t1 --reason "do these" --on josh --card b/steps1 --steps >/dev/null || fail "a steps card was refused for steps"
  pass "a hold on steps names a steps card, and a decision names another kind"
}

test_answering_the_card_lifts_that_hold_and_no_other() {
  local home
  home=$(card_home answer)
  run_captain "$home" hold t1 --reason "one" --on josh --card b/ask1 >/dev/null || fail "hold t1"
  run_captain "$home" hold t2 --reason "two" --on josh --card b/ask2 >/dev/null || fail "hold t2"
  run_captain "$home" hold t2 --reason "two" --on josh --card b/ask1 >/dev/null 2>&1 && fail "one card was given to two holds"
  printf 'Go with the first.\n' > "$home/decision.md"
  run_captain "$home" card-answer b/nothing --decision-file "$home/decision.md" --release >/dev/null 2>&1 && fail "an answer for no hold lifted something"
  held "$home" t1 || fail "t1 lost its hold to an unrelated answer"
  run_captain "$home" card-answer b/ask1 --decision-file "$home/decision.md" --release >/dev/null || fail "card-answer failed"
  held "$home" t1 && fail "the card's hold was not lifted"
  held "$home" t2 || fail "another hold was lifted by the card's answer"
  assert_equals '["t2"]' "$(jq -c '[.holds[].item]' "$home/state/holds.json")" "only the other hold is left in holds.json"
  pass "answering a card lifts that hold and no other"
}

test_a_board_that_cannot_be_read_holds_nothing() {
  local home
  home=$(card_home unreadable)
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/board-tool"
  run_captain "$home" hold t1 --reason "pick" --on josh --card b/ask1 >/dev/null 2>&1 && fail "a hold was made with the Bridge unreadable"
  held "$home" t1 && fail "an unreadable board left t1 held"
  pass "a card that cannot be read holds nothing"
}

test_a_home_without_the_flag_is_unchanged() {
  local home
  home=$(make_home plain)
  tasks_in "$home" add t1 "One" --kind ship --repo widgets >/dev/null || fail "add t1"
  run_captain "$home" hold t1 --reason "pick" >/dev/null || fail "an ordinary hold failed"
  run_captain "$home" hold t1 --reason "pick" --card b/ask1 >/dev/null 2>&1 && fail "--card was taken without the flag"
  pass "without config/bridge-signals holds are unchanged"
}

test_no_on_is_firstmates_own_hold
test_hold_on_josh_needs_an_open_card
test_card_is_for_a_hold_on_josh_only
test_a_hold_on_steps_names_a_steps_card
test_answering_the_card_lifts_that_hold_and_no_other
test_a_board_that_cannot_be_read_holds_nothing
test_a_home_without_the_flag_is_unchanged
