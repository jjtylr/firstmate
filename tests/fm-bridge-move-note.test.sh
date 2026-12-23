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
  bridge_note "$home" 1 "order acme/widgets #7,#3,#9 rev 2 move mv-o2" >/dev/null || fail "order note failed"
  assert_equals received "$(field "$home" mv-o2 .state)" "an order is received"
  assert_equals '["acme/widgets#7","acme/widgets#3","acme/widgets#9"]' "$(moves "$home" list | jq -sc '.[0].specs')" "its specs, in order"
  assert_equals "rev 2
acme/widgets#7
acme/widgets#3
acme/widgets#9" "$(moves "$home" order acme/widgets)" "the standing order"
  assert_equals 1 "$(wakes "$home")" "main is woken once"
  assert_equals 0 "$(pending_notes "$home")" "the note is acknowledged, not left to wake as a captain note"
  bridge_note "$home" 2 "order acme/widgets #3,#7 rev 1 move mv-o1" >/dev/null || fail "old order note failed"
  assert_equals refused "$(field "$home" mv-o1 .state)" "an order for an old revision is not taken"
  assert_contains "$(field "$home" mv-o1 .reason)" "not newer" "and says why"
  assert_equals 2 "$(moves "$home" order acme/widgets | sed -n 1p | cut -d' ' -f2)" "the standing order is the newer revision"
  bridge_note "$home" 3 "order acme/widgets #9 rev 3 move mv-o3" >/dev/null || fail "newer order note failed"
  assert_equals refused "$(field "$home" mv-o2 .state)" "an older order that never reached dispatch is replaced"
  assert_equals "rev 3
acme/widgets#9" "$(moves "$home" order acme/widgets)" "the newer order stands"
  bridge_note "$home" 4 "order acme/widgets #9 rev 3 move mv-o3" >/dev/null || fail "redelivered order failed"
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
  bridge_note "$home" 1 "order acme/widgets #7,#3,#9 rev 4 move mv-o" >/dev/null || fail "order note failed"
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
  bridge_note "$home" 1 "order acme/widgets #1,#2 rev 1 move mv-o" >/dev/null || fail "order failed"
  bridge_note "$home" 2 "sooner acme/widgets#8 move mv-s8" >/dev/null || fail "sooner failed"
  bridge_note "$home" 3 "sooner acme/widgets#5 move mv-s5" >/dev/null || fail "second sooner failed"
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
  bridge_note "$home" 1 "park acme/widgets#42 move mv-p" >/dev/null || fail "park failed"
  assert_equals made "$(field "$home" mv-p .state)" "a park is made at once"
  jq -e '.holds[0].move == "mv-p"' "$file" >/dev/null || fail "holds.json does not carry the park's move id"
  jq -e '(.holds | length) == 1 and (.holds[0].hold_reason | test("move mv-p"))' "$file" >/dev/null \
    || fail "the hold is not tagged with the move id: $(cat "$file")"
  bridge_note "$home" 2 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "unpark failed"
  jq -e '.holds | length == 0' "$file" >/dev/null || fail "unpark left the hold"
  assert_equals made "$(field "$home" mv-u .state)" "an unpark is made"
  assert_equals 0 "$(pending_notes "$home")" "both notes are acknowledged"
  pass "park holds the spec with the move's tag and unpark lifts it"
}

test_park_takes_over_an_automatic_hold() {
  local home file
  home=$(make_home park-auto)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk-1" >/dev/null || fail "automatic hold failed"
  jq -e '.holds[0].auto == "chk-1"' "$file" >/dev/null || fail "the automatic hold has no owner: $(cat "$file")"
  bridge_note "$home" 2 "park acme/widgets#42 move mv-p" >/dev/null || fail "park failed"
  assert_equals made "$(field "$home" mv-p .state)" "a park on an automatically held spec is made"
  jq -e '(.holds | length) == 1 and .holds[0].move == "mv-p" and (.holds[0].auto == null)' "$file" >/dev/null \
    || fail "the park did not take the hold over: $(cat "$file")"
  # A restart: the holds file is rebuilt from the durable records alone.
  rm -f "$file"
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-holds-refresh.sh" || fail "refresh failed"
  jq -e '.holds[0].move == "mv-p" and (.holds[0].auto == null)' "$file" >/dev/null \
    || fail "the park's ownership did not survive a rebuild: $(cat "$file")"
  # A delayed automatic Hold, redelivered or from another check, cannot take it back.
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 1 "hold acme/widgets#42 auto chk-1" >/dev/null || fail "redelivered automatic hold failed"
  bridge_note "$home" 3 "hold acme/widgets#42 auto chk-2" >/dev/null || fail "new automatic hold failed"
  jq -e '(.holds | length) == 1 and .holds[0].move == "mv-p" and (.holds[0].auto == null)' "$file" >/dev/null \
    || fail "a delayed automatic Hold took the park over: $(cat "$file")"
  # The old check's Resume leaves the park in place and is a recorded no-op.
  bridge_note "$home" 5 "resume acme/widgets#42 if-auto chk-1" >/dev/null || fail "automatic resume failed"
  jq -e '(.holds | length) == 1 and .holds[0].move == "mv-p"' "$file" >/dev/null \
    || fail "the old check's Resume lifted the park: $(cat "$file")"
  grep -qx "5 acme/widgets#42 resume auto:chk-1 lifted=0 kept=1" "$home/state/bridge-hold-applied/ids" \
    || fail "the no-op Resume was not recorded: $(cat "$home/state/bridge-hold-applied/ids")"
  bridge_note "$home" 6 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "unpark failed"
  jq -e '.holds | length == 0' "$file" >/dev/null || fail "unpark did not lift the park's own hold: $(cat "$file")"
  pass "a park takes over an automatic hold, keeps it across a restart, outlasts that check's Resume, and unpark lifts it"
}

test_unpark_leaves_a_decision_hold_in_place() {
  local home
  home=$(make_home park-decision)
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  run_captain "$home" hold build-one --reason "which database?" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 1 "park acme/widgets#42 move mv-p" >/dev/null || fail "park failed"
  assert_equals made "$(field "$home" mv-p .state)" "a park on a held spec is made"
  bridge_note "$home" 2 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "unpark failed"
  run_captain "$home" open build-one || fail "unpark lifted a hold it did not place"
  pass "unpark leaves a decision hold in place"
}

test_park_after_start_or_merge_is_refused() {
  local home
  home=$(make_home park-late)
  tasks_in "$home" add w1 "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  printf 'kind=ship\nbackend=herdr\nwindow=s:w1\nharness=claude\nspec=acme/widgets#42\n' > "$home/state/w1.meta"
  bridge_note "$home" 1 "park acme/widgets#42 move mv-started" >/dev/null || fail "park failed"
  assert_equals refused "$(field "$home" mv-started .state)" "a park after the build started is refused"
  assert_contains "$(field "$home" mv-started .reason)" "already started" "with the reason"
  run_captain "$home" open w1 && fail "the started build was held"
  bridge_note "$home" 2 "park acme/widgets#99 move mv-merged" >/dev/null || fail "park failed"
  assert_equals refused "$(field "$home" mv-merged .state)" "a park on a spec with no open item is refused"
  assert_contains "$(field "$home" mv-merged .reason)" "merged" "with the reason"
  pass "a park that arrives after the spec started or merged is refused with the reason"
}

test_model_and_account_moves_hold_per_spec() {
  local home
  home=$(make_home settings)
  printf 'default ordinary\nop://firstmate/claude-account-2/credential\n' > "$home/config/claude-accounts"
  dispatch_rules "$home"
  bridge_note "$home" 1 "model acme/widgets#42 claude-sonnet-5-5 move mv-m1" >/dev/null || fail "model failed"
  bridge_note "$home" 2 "account acme/widgets#42 claude-account-2 move mv-a1" >/dev/null || fail "account failed"
  assert_equals received "$(field "$home" mv-m1 .state)" "a model move is received"
  assert_equals claude-sonnet-5-5 "$(moves "$home" setting acme/widgets#42 model)" "and holds for the spec's next launch"
  assert_equals claude-account-2 "$(moves "$home" setting acme/widgets#42 account)" "an account too, held by its id"
  assert_equals "" "$(moves "$home" setting acme/widgets#43 model)" "another spec is unaffected"
  bridge_note "$home" 3 "model acme/widgets#42 claude-fable-5-2 move mv-m2" >/dev/null || fail "fable failed"
  assert_equals refused "$(field "$home" mv-m2 .state)" "a Fable model is refused"
  assert_contains "$(field "$home" mv-m2 .reason)" "Fable" "with the reason"
  assert_equals claude-sonnet-5-5 "$(moves "$home" setting acme/widgets#42 model)" "the refused move changes nothing"
  bridge_note "$home" 4 "account acme/widgets#42 op://other/entry move mv-a2" >/dev/null || fail "undeclared account failed"
  assert_equals refused "$(field "$home" mv-a2 .state)" "an account not in config/claude-accounts is refused"
  bridge_note "$home" 5 "model acme/widgets#42 claude-opus-5-5 move mv-m3" >/dev/null || fail "newer model failed"
  assert_equals refused "$(field "$home" mv-m1 .state)" "a newer model move supersedes the older one"
  assert_equals claude-opus-5-5 "$(moves "$home" setting acme/widgets#42 model)" "and is the value in force"
  moves "$home" made mv-m3 >/dev/null || fail "made failed"
  assert_equals made "$(field "$home" mv-m3 .state)" "main marks it made"
  moves "$home" refused mv-m3 "late" >/dev/null 2>&1 && fail "a made move was changed to refused"
  pass "a model or account move holds for the spec, a Fable model and an undeclared account are refused"
}

dispatch_rules() {  # <home>: rules that run two Claude models and one Codex model
  cat > "$1/config/crew-dispatch.json" <<'JSON'
{"rules": [{"when": "big work", "use": [{"harness": "claude", "model": "claude-opus-5-5"}, {"harness": "codex", "model": "gpt-5.5"}]}],
 "default": {"harness": "claude", "model": "claude-sonnet-5-5"}}
JSON
}

test_a_model_must_be_one_the_dispatch_rules_allow() {
  local home
  home=$(make_home models)
  printf 'default ordinary\nop://firstmate/claude-account-2/credential\n' > "$home/config/claude-accounts"
  bridge_note "$home" 1 "model acme/widgets#42 nonexistent-model move mv-x" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-x .state)" "a model with no dispatch rules is refused"
  assert_contains "$(field "$home" mv-x .reason)" "crew-dispatch.json" "with the reason"
  dispatch_rules "$home"
  bridge_note "$home" 2 "model acme/widgets#42 nonexistent-model move mv-y" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-y .state)" "a model the dispatch rules never name is refused"
  assert_contains "$(field "$home" mv-y .reason)" "allow builds" "with the reason"
  assert_equals "" "$(moves "$home" setting acme/widgets#42 model)" "and sets nothing"
  bridge_note "$home" 3 "account acme/widgets#42 ordinary move mv-a" >/dev/null || fail "note failed"
  bridge_note "$home" 4 "model acme/widgets#42 gpt-5.5 move mv-g" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-g .state)" "a model off claude cannot join a Claude account set on the spec"
  assert_contains "$(field "$home" mv-g .reason)" "takes no Claude account" "with the reason"
  bridge_note "$home" 5 "model acme/widgets#43 gpt-5.5 move mv-g2" >/dev/null || fail "note failed"
  assert_equals received "$(field "$home" mv-g2 .state)" "a model the rules run on codex is allowed alone"
  pass "a model move must name a model the dispatch rules allow, and a Claude account only with a Claude model"
}

test_a_refresh_creates_the_moves_record() {
  local home
  home=$(make_home fresh)
  [ ! -e "$home/state/moves.json" ] || fail "the fixture started with a moves record"
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-holds-refresh.sh" >/dev/null 2>&1 \
    || fail "the holds refresh failed"
  jq -e '.v == 1 and .moves == [] and .order == {} and (.written_at | type == "string")' "$home/state/moves.json" >/dev/null \
    || fail "a refresh in a freshly upgraded home did not create the empty moves record: $(cat "$home/state/moves.json" 2>&1)"
  pass "a holds refresh creates the empty moves record, so the Bridge sees the home takes moves"
}

test_a_move_that_cannot_be_saved_is_not_acknowledged() {
  local home rc
  home=$(make_home unsaved)
  cat > "$home/fakebin/mv" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do last=$a; done
case "$last" in */moves.json) echo "mv: refused by the test" >&2; exit 1 ;; esac
exec /bin/mv "$@"
SH
  chmod +x "$home/fakebin/mv"
  rc=0
  PATH="$home/fakebin:$PATH" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-moves.sh" record mv-1 sooner acme/widgets#1 >/dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "a record that cannot be written fails"
  bridge_note "$home" 1 "sooner acme/widgets#7 move mv-s" >/dev/null 2>&1
  assert_equals 1 "$(pending_notes "$home")" "the unsaved move's note is left for firstmate, not acknowledged"
  jq -e '[.moves[]? | select(.id == "mv-s")] | length == 0' "$home/state/moves.json" >/dev/null 2>&1 \
    || [ ! -s "$home/state/moves.json" ] || fail "the unsaved move appears saved"
  pass "a move that cannot be saved fails and its note is not acknowledged"
}

test_an_interrupted_park_or_unpark_is_finished_on_redelivery() {
  local home file
  home=$(make_home resume)
  file="$home/state/holds.json"
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  # The handler recorded the park and stopped before holding.
  moves "$home" record mv-p park acme/widgets#42 >/dev/null || fail "record"
  bridge_note "$home" 1 "park acme/widgets#42 move mv-p" >/dev/null || fail "redelivered park failed"
  assert_equals made "$(field "$home" mv-p .state)" "the redelivered park is finished"
  run_captain "$home" open build-one || fail "the redelivered park placed no hold"
  assert_equals build-one "$(field "$home" mv-p .hold_item)" "and names its hold"
  bridge_note "$home" 2 "park acme/widgets#42 move mv-p" >/dev/null || fail "repeat park failed"
  assert_equals 1 "$(jq '[.holds[] | select(.item == "build-one")] | length' "$file")" "a finished park redelivered places nothing more"
  # The handler recorded the unpark and stopped before lifting.
  moves "$home" record mv-u unpark acme/widgets#42 >/dev/null || fail "record"
  bridge_note "$home" 3 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "redelivered unpark failed"
  assert_equals made "$(field "$home" mv-u .state)" "the redelivered unpark is finished"
  run_captain "$home" open build-one && fail "the redelivered unpark left the park's hold"
  pass "a park or unpark interrupted before its hold changed is finished when the note comes again"
}

test_unpark_lifts_only_a_hold_still_tagged() {
  local home decision rc
  home=$(make_home tagged)
  tasks_in "$home" add build-one "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  bridge_note "$home" 1 "park acme/widgets#42 move mv-p" >/dev/null || fail "park failed"
  run_captain "$home" hold build-one --reason "which database?" >/dev/null || fail "replacing hold failed"
  decision="$home/decision"
  printf 'unpark\n' > "$decision"
  rc=0
  run_captain "$home" answer build-one --decision-file "$decision" --release --if-tagged "[move mv-p]" >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "a conditional answer on a hold that lost the tag lifts nothing"
  bridge_note "$home" 2 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "unpark failed"
  assert_equals made "$(field "$home" mv-u .state)" "the unpark is made"
  run_captain "$home" open build-one || fail "unpark lifted the hold that replaced the park's"
  pass "unpark lifts a hold only while it still carries the park's tag"
}

test_unpark_lifts_only_its_own_park_occurrence() {
  local home
  home=$(make_home park-occurrence)
  tasks_in "$home" add p1 "Build one" --kind ship --repo widgets --body "Spec acme/widgets#42" >/dev/null || fail "add"
  tasks_in "$home" add p2 "Build two" --kind ship --repo widgets --body "Spec acme/widgets#43" >/dev/null || fail "add"
  tasks_in "$home" add p3 "Build three" --kind ship --repo widgets --body "Spec acme/widgets#44" >/dev/null || fail "add"
  bridge_note "$home" 1 "park acme/widgets#42 move mv-p" >/dev/null || fail "park failed"
  assert_equals mv-p "$(jq -r .park "$home/data/p1/hold-owner.json")" "the park records its own hold"
  # A decision replaces the Park, its prose naming the Park's tag.
  run_captain "$home" hold p1 --reason "which database? see [move mv-p]" >/dev/null || fail "decision hold failed"
  assert_equals null "$(jq '.holds[] | select(.item == "p1") | .move' "$home/state/holds.json")" \
    "prose never reads as a Park's tag"
  bridge_note "$home" 2 "unpark acme/widgets#42 move mv-u" >/dev/null || fail "unpark failed"
  run_captain "$home" open p1 || fail "the unpark lifted a decision whose prose named the park"
  # A hold written straight into the backlog, carrying the tag word for word,
  # is not the Park's occurrence either.
  bridge_note "$home" 3 "park acme/widgets#43 move mv-q" >/dev/null || fail "park failed"
  tasks_in "$home" hold p2 --reason "Bridge Park: copied [move mv-q]" --kind captain >/dev/null || fail "raw hold failed"
  bridge_note "$home" 4 "unpark acme/widgets#43 move mv-v" >/dev/null || fail "unpark failed"
  run_captain "$home" open p2 || fail "the unpark lifted a hold that only copied the park's tag"
  # A Park from before records were kept is still lifted by its tag.
  bridge_note "$home" 5 "park acme/widgets#44 move mv-r" >/dev/null || fail "park failed"
  rm -f "$home/data/p3/hold-owner.json"
  bridge_note "$home" 6 "unpark acme/widgets#44 move mv-w" >/dev/null || fail "unpark failed"
  run_captain "$home" open p3 && fail "the unpark left an older Park's own hold"
  # A hold placed after an older Park's hold was lifted, with no record and
  # the Park's own sentence word for word, is not that Park's: its stamp is
  # later than the Park was made.
  tasks_in "$home" add p5 "Build five" --kind ship --repo widgets --body "Spec acme/widgets#46" >/dev/null || fail "add"
  bridge_note "$home" 9 "park acme/widgets#46 move mv-s" >/dev/null || fail "park failed"
  printf 'released by hand\n' > "$home/released"
  run_captain "$home" answer p5 --decision-file "$home/released" --release >/dev/null || fail "release failed"
  FM_CAPTAIN_HOLD_NOW=2099-01-01T00:00:00Z run_captain "$home" hold p5 --reason "a later hold" >/dev/null \
    || fail "later hold failed"
  tasks_in "$home" hold p5 --reason "Bridge Park: the captain parked acme/widgets#46 from the Bridge [move mv-s]" \
    --kind captain >/dev/null || fail "raw reason failed"
  rm -f "$home/data/p5/hold-owner.json"
  bridge_note "$home" 10 "unpark acme/widgets#46 move mv-z" >/dev/null || fail "unpark failed"
  run_captain "$home" open p5 || fail "the unpark lifted a later hold that only copied an older Park's sentence"
  # An older decision, with no record, whose reason merely contains the tag.
  tasks_in "$home" add p4 "Build four" --kind ship --repo widgets --body "Spec acme/widgets#45" >/dev/null || fail "add"
  bridge_note "$home" 7 "park acme/widgets#45 move mv-x" >/dev/null || fail "park failed"
  tasks_in "$home" hold p4 --reason "which database? see [move mv-x]" --kind captain >/dev/null || fail "older decision failed"
  rm -f "$home/data/p4/hold-owner.json"
  bridge_note "$home" 8 "unpark acme/widgets#45 move mv-y" >/dev/null || fail "unpark failed"
  run_captain "$home" open p4 || fail "the unpark lifted an older decision that only contained the park's tag"
  pass "unpark lifts only the hold its own Park placed, never one that names its tag"
}

test_a_note_without_its_move_tail_is_not_taken() {
  local home
  home=$(make_home tail)
  bridge_note "$home" 1 "sooner acme/widgets#42" >/dev/null 2>&1
  bridge_note "$home" 2 "sooner acme/widgets#42 move mv-1 extra" >/dev/null 2>&1
  bridge_note "$home" 3 "order acme/widgets #7,x rev 2 move mv-2" >/dev/null 2>&1
  bridge_note "$home" 4 "order acme/widgets * rev 2 move mv-3" >/dev/null 2>&1
  assert_equals 4 "$(pending_notes "$home")" "each malformed move note is left for firstmate"
  jq -e '.moves | length == 0' "$home/state/moves.json" >/dev/null 2>&1 || [ ! -e "$home/state/moves.json" ] \
    || fail "a malformed note was recorded: $(cat "$home/state/moves.json")"
  bridge_note "$home" 5 "sooner acme/widgets#42 move mv-ok" >/dev/null || fail "well-formed note failed"
  assert_equals received "$(field "$home" mv-ok .state)" "the exact Bridge form is taken"
  pass "a move note is taken only in its exact form, ending in ' move <id>'"
}

test_other_senders_and_unknown_notes_are_left_alone() {
  local home
  home=$(make_home others)
  bridge_note "$home" 1 "sooner acme/widgets#42 move mv-x" someone-else >/dev/null || fail "note failed"
  assert_equals 1 "$(pending_notes "$home")" "a move note from another sender is left for firstmate"
  [ ! -f "$home/state/moves.json" ] || fail "a note from another sender was recorded as a move"
  pass "only the Bridge's notes are taken as moves"
}

# A home with two accounts and rules that run two Claude models and one Codex model.
choices_home() {  # <name>
  local home
  home=$(make_home "$1")
  printf 'default ordinary\nop://firstmate/claude-account-3/credential\n' > "$home/config/claude-accounts"
  dispatch_rules "$home"
  printf '%s\n' "$home"
}

test_choices_name_what_a_move_may_choose() {
  local home
  home=$(choices_home choices)
  moves "$home" touch || fail "touch failed"
  assert_equals '{"models":["claude-opus-5-5","claude-sonnet-5-5","gpt-5.5"],"accounts":[{"id":"ordinary","name":"ordinary","models":["claude-opus-5-5","claude-sonnet-5-5"]},{"id":"claude-account-3","name":"claude-account-3","models":["claude-opus-5-5","claude-sonnet-5-5"]}],"levels":["standard"]}' \
    "$(jq -c .choices "$home/state/moves.json")" "a refresh writes the levels, the models and the accounts, each with the models it runs"
  jq -e '.v == 1 and .written_at' "$home/state/moves.json" >/dev/null || fail "the existing fields are kept"
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules": [{"when": "x", "use": [{"harness": "claude", "model": "claude-fable-5-2"}, {"harness": "claude", "model": "claude-opus-5-5"}]}]}
JSON
  moves "$home" touch || fail "touch failed"
  assert_equals '["claude-opus-5-5"]' "$(jq -c .choices.models "$home/state/moves.json")" "a Fable model is never offered, and a config change shows at the next refresh"
  pass "choices lists the models a move may name and each account with the models it runs"
}

test_an_account_id_reaches_the_launch_as_the_lists_own_entry() {
  local home out
  home=$(choices_home launch)
  bridge_note "$home" 1 "account acme/widgets#42 claude-account-3 move mv-a" >/dev/null || fail "account note failed"
  assert_equals received "$(field "$home" mv-a .state)" "an id from choices is taken by the handler"
  assert_equals claude-account-3 "$(field "$home" mv-a .value)" "and recorded as the id"
  bridge_note "$home" 2 "model acme/widgets#42 claude-opus-5-5 move mv-m" >/dev/null || fail "model note failed"
  assert_equals received "$(field "$home" mv-m .state)" "a model the account runs goes with it"
  out=$(moves "$home" launch acme/widgets#42 claude claude-sonnet-5-5 ordinary) || fail "launch refused: $out"
  assert_equals "model=claude-opus-5-5
account=op://firstmate/claude-account-3/credential" "$out" "the launch is handed the list's own entry"
  assert_equals "made made" "$(jq -r '[.moves[] | .state] | join(" ")' "$home/state/moves.json")" "and marks the moves made"
  bridge_note "$home" 3 "account acme/widgets#43 ordinary move mv-p" >/dev/null || fail "plain note failed"
  assert_equals "model=m
account=ordinary" "$(moves "$home" launch acme/widgets#43 claude m x)" "a plain name is its own id and entry"
  assert_equals 0 "$(grep -c 'op://' "$home/state/moves.json")" "no op:// text is in the file after a record and a launch"
  pass "an account id is resolved to the list's own entry for the launch"
}

test_a_model_an_account_cannot_run_and_a_raw_reference_are_refused_without_the_reference() {
  local home
  home=$(choices_home refuse)
  bridge_note "$home" 1 "account acme/widgets#42 claude-account-3 move mv-a" >/dev/null || fail "note failed"
  bridge_note "$home" 2 "model acme/widgets#42 gpt-5.5 move mv-g" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-g .state)" "a model the account cannot run is refused"
  assert_contains "$(field "$home" mv-g .reason)" "takes no Claude account" "with the reason"
  bridge_note "$home" 3 "account acme/widgets#44 op://firstmate/claude-account-3/credential move mv-r" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-r .state)" "a raw reference is not an id and is refused"
  bridge_note "$home" 4 "model acme/widgets#44 op://x/y/z move mv-r2" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-r2 .state)" "a reference named as a model is refused"
  bridge_note "$home" 5 "account acme/widgets#44 nobody move mv-n" >/dev/null || fail "note failed"
  assert_contains "$(field "$home" mv-n .reason)" "nobody is not an account id" "an unknown id says so"
  assert_equals 0 "$(grep -c 'op://' "$home/state/moves.json")" "no op:// text is in the file after a refusal"
  pass "a model an account cannot run is refused, and no refusal carries a secret reference"
}

test_two_entries_with_one_id_are_offered_under_neither() {
  local home
  home=$(choices_home clash)
  printf 'default ordinary\nop://firstmate/ordinary/credential\nop://firstmate/claude-account-3/credential\n' > "$home/config/claude-accounts"
  moves "$home" touch || fail "touch failed"
  assert_equals '["claude-account-3"]' "$(jq -c '[.choices.accounts[].id]' "$home/state/moves.json")" "neither entry that would share an id is offered"
  bridge_note "$home" 1 "account acme/widgets#42 ordinary move mv-c" >/dev/null || fail "note failed"
  assert_equals refused "$(field "$home" mv-c .state)" "a note naming the shared id is refused"
  assert_contains "$(field "$home" mv-c .reason)" "more than one account" "with the reason"
  pass "an id two entries would share resolves to neither"
}

test_a_level_note_is_kept_and_needs_no_work_item() {
  local home
  home=$(make_home level)
  printf '%s\n' '{"rules":[{"use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol"},"facts":["review:claude"]}]}' > "$home/config/crew-dispatch.json"
  bridge_note "$home" 1 "level acme/widgets#42 light move mv-l" >/dev/null || fail "level note failed"
  assert_equals "received light" "$(field "$home" mv-l '.state + " " + .value')" "a level for a spec with no work item here is received"
  assert_equals 0 "$(pending_notes "$home")" "and the note is acknowledged"
  assert_equals 1 "$(wakes "$home")" "waking main once"
  assert_equals light "$(moves "$home" level Acme/Widgets#42)" "the level is read whatever case the name is in"
  assert_equals standard "$(moves "$home" level acme/widgets#43)" "a spec with no note is at standard"
  bridge_note "$home" 2 "level acme/widgets#42 thorough move mv-x" >/dev/null || fail "level note failed"
  assert_equals refused "$(field "$home" mv-x .state)" "an unknown level is refused"
  assert_equals '["light","standard"]' "$(jq -c .choices.levels "$home/state/moves.json")" "a home that can hold no card for the captain does not offer heavy"
  bridge_note "$home" 3 "level acme/widgets#42 heavy move mv-h" >/dev/null || fail "level note failed"
  assert_contains "$(field "$home" mv-h .reason)" "cannot follow heavy" "and refuses it with the reason"
  assert_equals light "$(moves "$home" level acme/widgets#42)" "a refused level changes nothing"
  : > "$home/config/bridge-signals"
  bridge_note "$home" 4 "level acme/widgets#42 heavy move mv-h2" >/dev/null || fail "level note failed"
  assert_equals '["light","standard","heavy"]' "$(jq -c .choices.levels "$home/state/moves.json")" "a home with Bridge signals offers all three"
  assert_equals refused "$(field "$home" mv-l .state)" "a newer level replaces one not yet used"
  moves "$home" launch acme/widgets#42 claude m '' >/dev/null || fail "launch refused"
  assert_equals "made heavy" "$(field "$home" mv-h2 '.state + " " + .value')" "the spec's launch marks the level made"
  bridge_note "$home" 4 "level acme/widgets#42 heavy move mv-h2" >/dev/null || fail "redelivered note failed"
  assert_equals 4 "$(jq '.moves | length' "$home/state/moves.json")" "a redelivered note adds nothing"
  pass "a level note is recorded, settled and read back, and a level this home cannot follow is refused"
}

test_a_home_without_its_lists_has_no_choices_and_other_moves_work() {
  local home
  home=$(make_home nolists)
  moves "$home" touch || fail "touch failed"
  jq -e '.choices == {"levels": ["standard"]}' "$home/state/moves.json" >/dev/null || fail "models or accounts offered with no lists"
  dispatch_rules "$home"
  moves "$home" touch || fail "touch failed"
  jq -e '.choices == {"levels": ["standard"]}' "$home/state/moves.json" >/dev/null || fail "models offered with no accounts"
  printf 'ordinary\n' > "$home/config/claude-accounts"
  moves "$home" touch || fail "touch failed"
  jq -e '.choices.accounts[0].id == "ordinary"' "$home/state/moves.json" >/dev/null || fail "choices missing once both lists exist"
  : > "$home/config/claude-accounts"
  moves "$home" touch || fail "touch failed"
  jq -e '.choices == {"levels": ["standard"]}' "$home/state/moves.json" >/dev/null || fail "accounts offered from an empty list"
  printf 'not json' > "$home/config/crew-dispatch.json"
  printf 'ordinary\n' > "$home/config/claude-accounts"
  moves "$home" touch || fail "touch failed"
  jq -e '.choices == {"levels": ["standard"]}' "$home/state/moves.json" >/dev/null || fail "accounts offered beside an unreadable list"
  bridge_note "$home" 1 "sooner acme/widgets#42 move mv-s" >/dev/null || fail "note failed"
  assert_equals received "$(field "$home" mv-s .state)" "the other moves keep working"
  pass "a home with a missing, empty or unreadable list offers its levels and nothing else"
}

test_a_record_from_before_choices_still_loads_and_loses_its_reference() {
  local home
  home=$(choices_home legacy)
  printf '%s\n' '{"v":1,"moves":[{"id":"old","kind":"account","spec":"acme/widgets#42","project":"acme/widgets","state":"received","received_at":"2026-01-01T00:00:00Z","applied_at":null,"reason":null,"seq":1,"value":"op://firstmate/claude-account-3/credential"}],"order":{}}' > "$home/state/moves.json"
  assert_equals "account=op://firstmate/claude-account-3/credential" "$(moves "$home" launch acme/widgets#42 claude m x | sed -n 2p)" "an old move still launches on its entry"
  assert_equals claude-account-3 "$(field "$home" old .value)" "and the file now holds its id"
  assert_equals 0 "$(grep -c 'op://' "$home/state/moves.json")" "with no reference left"
  pass "a moves.json written before choices loads and is rewritten without its reference"
}


test_order_is_recorded_kept_and_old_revisions_ignored
test_dispatch_picks_in_order_and_records_the_revision
test_sooner_goes_first_and_in_the_order_made
test_park_and_unpark_hold_only_their_own_hold
test_park_takes_over_an_automatic_hold
test_unpark_leaves_a_decision_hold_in_place
test_park_after_start_or_merge_is_refused
test_model_and_account_moves_hold_per_spec
test_other_senders_and_unknown_notes_are_left_alone
test_a_model_must_be_one_the_dispatch_rules_allow
test_a_refresh_creates_the_moves_record
test_a_move_that_cannot_be_saved_is_not_acknowledged
test_an_interrupted_park_or_unpark_is_finished_on_redelivery
test_unpark_lifts_only_a_hold_still_tagged
test_unpark_lifts_only_its_own_park_occurrence
test_a_note_without_its_move_tail_is_not_taken
test_choices_name_what_a_move_may_choose
test_an_account_id_reaches_the_launch_as_the_lists_own_entry
test_a_model_an_account_cannot_run_and_a_raw_reference_are_refused_without_the_reference
test_two_entries_with_one_id_are_offered_under_neither
test_a_level_note_is_kept_and_needs_no_work_item
test_a_home_without_its_lists_has_no_choices_and_other_moves_work
test_a_record_from_before_choices_still_loads_and_loses_its_reference
