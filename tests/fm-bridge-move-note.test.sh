#!/usr/bin/env bash
# Behavior tests for the Bridge's In flight moves (bin/fm-bridge-hold-note.sh as
# called by bin/fm-inbox.sh, bin/fm-moves.sh, docs/configuration.md "Bridge
# move notes"): order, sooner, park, unpark, model and account notes are
# recorded in state/moves.json with no model turn, main is woken with one line,
# nothing is started, and main's dispatch step (`fm-moves.sh pick`) marks them
# made. Real tasks-axi and real inbox; only external commands are stand-ins.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-bridge-move-note)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

bridge_note() {  # <home> <message-id> <text> [sender]
  local home=$1 mid=$2 text=$3 sender=${4:-bridge} json
  json=$(jq -cn --arg b "$text" --arg s "$sender" --arg id "$mid" \
    '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: $s, body: $b}')
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$mid" "$json"
}

moves() {  # <home> <fm-moves args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-moves.sh" "$@"
}

move() { jq -c --arg id "$2" '.moves[] | select(.id == $id)' "$1/state/moves.json"; }
field() { jq -r --arg id "$2" ".moves[] | select(.id == \$id) | $3" "$1/state/moves.json"; }
wakes() { grep -c "check: bridge-move" "$1/state/.wake-queue" 2>/dev/null || true; }
pending_notes() { find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '; }

test_order_is_recorded_kept_and_old_revisions_ignored() {
  local home
  home=$(make_home order)
  bridge_note "$home" 1 "order acme/widgets #7,#3,#9 rev 2 move=mv-o2" >/dev/null || fail "order note failed"
  assert_equals received "$(field "$home" mv-o2 .state)" "an order is received"
  assert_equals '["acme/widgets#7","acme/widgets#3","acme/widgets#9"]' "$(moves "$home" list | jq -sc '.[0].specs')" "its specs, in order"
  assert_equals "rev 2
acme/widgets#7
acme/widgets#3
acme/widgets#9" "$(moves "$home" order acme/widgets)" "the standing order"
  assert_equals 1 "$(wakes "$home")" "main is woken once"
  assert_equals 0 "$(pending_notes "$home")" "the note is acknowledged, not left to wake as a captain note"
  bridge_note "$home" 2 "order acme/widgets #3,#7 rev 1 move=mv-o1" >/dev/null || fail "old order note failed"
  assert_equals refused "$(field "$home" mv-o1 .state)" "an order for an old revision is not taken"
  assert_contains "$(field "$home" mv-o1 .reason)" "not newer" "and says why"
  assert_equals 2 "$(moves "$home" order acme/widgets | sed -n 1p | cut -d' ' -f2)" "the standing order is the newer revision"
  bridge_note "$home" 3 "order acme/widgets #9 rev 3 move=mv-o3" >/dev/null || fail "newer order note failed"
  assert_equals refused "$(field "$home" mv-o2 .state)" "an older order that never reached dispatch is replaced"
  assert_equals "rev 3
acme/widgets#9" "$(moves "$home" order acme/widgets)" "the newer order stands"
  bridge_note "$home" 4 "order acme/widgets #9 rev 3 move=mv-o3" >/dev/null || fail "redelivered order failed"
  assert_equals 1 "$(jq '[.moves[] | select(.id == "mv-o3")] | length' "$home/state/moves.json")" "a redelivered move makes no second record"
  bridge_note "$home" 5 "sooner acme/widgets#7 move mv-tail" >/dev/null || fail "tail-form note failed"
  assert_equals received "$(field "$home" mv-tail .state)" "the Bridge's trailing ' move <id>' form is read"
  assert_equals "acme/widgets" "$(field "$home" mv-tail .repo)" "a move names its repo"
  jq -e '.written_at and .order["acme/widgets"].specs == [9] and (.moves[0].at != null)' "$home/state/moves.json" >/dev/null \
    || fail "moves.json lacks written_at, numeric order specs or at: $(cat "$home/state/moves.json")"
  pass "an order is recorded per project and an old revision is ignored"
}

test_dispatch_picks_in_order_and_records_the_revision() {
  local home out
  home=$(make_home pick)
  bridge_note "$home" 1 "order acme/widgets #7,#3,#9 rev 4 move=mv-o" >/dev/null || fail "order note failed"
  out=$(moves "$home" pick acme/widgets --skip "acme/widgets#7=start-when not reached" -- acme/widgets#9 acme/widgets#3) || fail "pick failed"
  assert_equals "acme/widgets#3
acme/widgets#9" "$out" "the first eligible spec in the order comes first, the skipped one is left out"
  assert_equals made "$(field "$home" mv-o .state)" "dispatch marks the order made"
  assert_equals 4 "$(jq '.order["acme/widgets"].used_rev' "$home/state/moves.json")" "with the revision it used"
  pass "dispatch takes the first eligible spec in the order and records the revision"
}

test_sooner_goes_first_and_in_the_order_made() {
  local home out
  home=$(make_home sooner)
  bridge_note "$home" 1 "order acme/widgets #1,#2 rev 1 move=mv-o" >/dev/null || fail "order failed"
  bridge_note "$home" 2 "sooner acme/widgets#8 move=mv-s8" >/dev/null || fail "sooner failed"
  bridge_note "$home" 3 "sooner acme/widgets#5 move=mv-s5" >/dev/null || fail "second sooner failed"
  assert_equals 3 "$(wakes "$home")" "each move wakes main once"
  out=$(moves "$home" pick acme/widgets --skip "acme/widgets#5=blocked by acme/widgets#4" -- acme/widgets#1 acme/widgets#2 acme/widgets#8) || fail "pick failed"
  assert_equals "acme/widgets#8
acme/widgets#1
acme/widgets#2" "$out" "a Sooner spec is first among eligible specs"
  assert_equals made "$(field "$home" mv-s8 .state)" "the Sooner made first is marked made"
  assert_equals received "$(field "$home" mv-s5 .state)" "a Sooner the gates defer stays deferred"
  assert_equals "blocked by acme/widgets#4" "$(field "$home" mv-s5 .reason)" "with the reason"
  out=$(moves "$home" pick acme/widgets -- acme/widgets#1 acme/widgets#5) || fail "second pick failed"
  assert_equals "acme/widgets#5
acme/widgets#1" "$(printf '%s' "$out")" "the deferred Sooner goes first once it is eligible"
  pass "Sooner is a priority among eligible specs, in the order made"
}

test_park_and_unpark_hold_only_their_own_hold() {
  local home file
  home=$(make_home park)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  bridge_note "$home" 1 "park acme/widgets#42 move=mv-p" >/dev/null || fail "park failed"
  assert_equals made "$(field "$home" mv-p .state)" "a park is made at once"
  jq -e '.holds[0].move == "mv-p"' "$file" >/dev/null || fail "holds.json does not carry the park's move id"
  jq -e '(.holds | length) == 1 and (.holds[0].hold_reason | test("move mv-p"))' "$file" >/dev/null \
    || fail "the hold is not tagged with the move id: $(cat "$file")"
  bridge_note "$home" 2 "unpark acme/widgets#42 move=mv-u" >/dev/null || fail "unpark failed"
  jq -e '.holds | length == 0' "$file" >/dev/null || fail "unpark left the hold"
  assert_equals made "$(field "$home" mv-u .state)" "an unpark is made"
  assert_equals 0 "$(pending_notes "$home")" "both notes are acknowledged"
  pass "park holds the spec with the move's tag and unpark lifts it"
}

test_unpark_leaves_a_decision_hold_in_place() {
  local home
  home=$(make_home park-decision)
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  run_captain "$home" hold build-one --reason "which database?" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 1 "park acme/widgets#42 move=mv-p" >/dev/null || fail "park failed"
  assert_equals made "$(field "$home" mv-p .state)" "a park on a held spec is made"
  bridge_note "$home" 2 "unpark acme/widgets#42 move=mv-u" >/dev/null || fail "unpark failed"
  run_captain "$home" open build-one || fail "unpark lifted a hold it did not place"
  pass "unpark leaves a decision hold in place"
}

test_park_after_start_or_merge_is_refused() {
  local home
  home=$(make_home park-late)
  tasks_in "$home" add w1 "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  printf 'kind=ship\nbackend=herdr\nwindow=s:w1\nharness=claude\nspec=acme/widgets#42\n' > "$home/state/w1.meta"
  bridge_note "$home" 1 "park acme/widgets#42 move=mv-started" >/dev/null || fail "park failed"
  assert_equals refused "$(field "$home" mv-started .state)" "a park after the build started is refused"
  assert_contains "$(field "$home" mv-started .reason)" "already started" "with the reason"
  run_captain "$home" open w1 && fail "the started build was held"
  bridge_note "$home" 2 "park acme/widgets#99 move=mv-merged" >/dev/null || fail "park failed"
  assert_equals refused "$(field "$home" mv-merged .state)" "a park on a spec with no open item is refused"
  assert_contains "$(field "$home" mv-merged .reason)" "merged" "with the reason"
  pass "a park that arrives after the spec started or merged is refused with the reason"
}

test_model_and_account_moves_hold_per_spec() {
  local home
  home=$(make_home settings)
  printf 'default ordinary\nop://firstmate/claude-account-2/credential\n' > "$home/config/claude-accounts"
  bridge_note "$home" 1 "model acme/widgets#42 claude-sonnet-5-5 move=mv-m1" >/dev/null || fail "model failed"
  bridge_note "$home" 2 "account acme/widgets#42 op://firstmate/claude-account-2/credential move=mv-a1" >/dev/null || fail "account failed"
  assert_equals received "$(field "$home" mv-m1 .state)" "a model move is received"
  assert_equals claude-sonnet-5-5 "$(moves "$home" setting acme/widgets#42 model)" "and holds for the spec's next launch"
  assert_equals op://firstmate/claude-account-2/credential "$(moves "$home" setting acme/widgets#42 account)" "an account too"
  assert_equals "" "$(moves "$home" setting acme/widgets#43 model)" "another spec is unaffected"
  bridge_note "$home" 3 "model acme/widgets#42 claude-fable-5-2 move=mv-m2" >/dev/null || fail "fable failed"
  assert_equals refused "$(field "$home" mv-m2 .state)" "a Fable model is refused"
  assert_contains "$(field "$home" mv-m2 .reason)" "Fable" "with the reason"
  assert_equals claude-sonnet-5-5 "$(moves "$home" setting acme/widgets#42 model)" "the refused move changes nothing"
  bridge_note "$home" 4 "account acme/widgets#42 op://other/entry move=mv-a2" >/dev/null || fail "undeclared account failed"
  assert_equals refused "$(field "$home" mv-a2 .state)" "an account not in config/claude-accounts is refused"
  bridge_note "$home" 5 "model acme/widgets#42 claude-opus-5-5 move=mv-m3" >/dev/null || fail "newer model failed"
  assert_equals refused "$(field "$home" mv-m1 .state)" "a newer model move supersedes the older one"
  assert_equals claude-opus-5-5 "$(moves "$home" setting acme/widgets#42 model)" "and is the value in force"
  moves "$home" made mv-m3 >/dev/null || fail "made failed"
  assert_equals made "$(field "$home" mv-m3 .state)" "main marks it made"
  moves "$home" refused mv-m3 "late" >/dev/null 2>&1 && fail "a made move was changed to refused"
  pass "a model or account move holds for the spec, a Fable model and an undeclared account are refused"
}

test_other_senders_and_unknown_notes_are_left_alone() {
  local home
  home=$(make_home others)
  bridge_note "$home" 1 "sooner acme/widgets#42 move=mv-x" someone-else >/dev/null || fail "note failed"
  assert_equals 1 "$(pending_notes "$home")" "a move note from another sender is left for firstmate"
  [ ! -f "$home/state/moves.json" ] || fail "a note from another sender was recorded as a move"
  pass "only the Bridge's notes are taken as moves"
}

test_order_is_recorded_kept_and_old_revisions_ignored
test_dispatch_picks_in_order_and_records_the_revision
test_sooner_goes_first_and_in_the_order_made
test_park_and_unpark_hold_only_their_own_hold
test_unpark_leaves_a_decision_hold_in_place
test_park_after_start_or_merge_is_refused
test_model_and_account_moves_hold_per_spec
test_other_senders_and_unknown_notes_are_left_alone
