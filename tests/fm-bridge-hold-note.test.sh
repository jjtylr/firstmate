#!/usr/bin/env bash
# Behavior tests for Bridge hold notes (bin/fm-bridge-hold-note.sh as called by
# bin/fm-inbox.sh, docs/configuration.md "Bridge hold notes"): a note from the
# Bridge saying `hold <spec>` holds the spec's work-list item (creating a queued
# one when none exists), `resume <spec>` lifts it, and a resume for an unknown
# spec changes nothing and says so. A release check's automatic Hold holds a
# free spec and never takes over, and only the project lead's if-only Resume or
# a plain Resume lifts it (the release-check spec). Real tasks-axi and real inbox; only
# the external commands are stand-ins (tests/captain-hold-helpers.sh).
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

# ---- a release check's hold: the check may hold, nothing automatic lifts ----
# Option A of the release-check spec. A release check sends
#   hold <owner>/<repo>#N auto <occurrence> <reason>
# and the project lead's Resume is
#   resume <owner>/<repo>#N if-only <occurrence>
# Each case proves what it says through the note handler, the hold command and
# state/holds.json, in an isolated home with made-up tasks.

SPEC1=acme/widgets#1

add_spec_item() {  # <home> <id> <spec>
  tasks_in "$1" add "$2" "Build $2" --kind ship --repo widgets --body "Spec $3" >/dev/null \
    || fail "could not add $2"
}

refresh_holds() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    "$ROOT/bin/fm-holds-refresh.sh" || fail "holds refresh failed in $1"
}

# The item's hold as holds.json shows it after a fresh refresh, or nothing when
# the item is free.
hold_entry() {  # <home> <id>
  refresh_holds "$1"
  jq -c --arg i "$2" '.holds[] | select(.item == $i and .hold_kind != "limits")
    | {kind: .hold_kind, check: (.check // null), held_by: (.held_by // null), until: .hold_until, reason: .hold_reason}' \
    "$1/state/holds.json"
}

# The work list's own record of the item's hold, exactly as stored.
hold_fields() {  # <home> <id>
  tasks_in "$1" show "$2" | grep -E '^  (held|hold_reason|hold_kind|hold_until):'
}

is_held() { tasks_in "$1" show "$2" | grep -qx '  held: yes'; }

applied_row() {  # <home> <message-id>: the applied record for that message
  awk -v m="$2" '$1 == m' "$1/state/bridge-hold-applied/ids" 2>/dev/null
}

# A tasks-axi in the home's fakebin that passes every call to the real one,
# except that it can stop the step calling it at one write (`stop`), or start a
# standalone release of an item while a step is between two moments (`release`).
install_shim() {  # <home>
  local home=$1
  mkdir -p "$home/shim"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
ctl=${FM_TEST_SHIM:-}
verb=${1:-}
case " $* " in *" --help "*|*" --version "*) exec "$REAL_TASKS_AXI" "$@" ;; esac
# Stop every hold step above this call at once, the way a kill would.
stop_steps() {
  local pid=$PPID cmd
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    cmd=$(ps -o command= -p "$pid" 2>/dev/null) || break
    case "$cmd" in *fm-captain-hold.sh*|*fm-bridge-hold-note.sh*) kill -9 "$pid" 2>/dev/null || true ;; esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
}
if [ -n "$ctl" ] && [ -f "$ctl/stop" ]; then
  read -r sverb sphase sn < "$ctl/stop"
  if [ "$verb" = "$sverb" ]; then
    n=$(( $(cat "$ctl/count" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" > "$ctl/count"
    if [ "$n" = "$sn" ]; then
      rm -f "$ctl/stop" "$ctl/count"
      : > "$ctl/stopped"
      if [ "$sphase" = before ]; then stop_steps; exit 137; fi
      "$REAL_TASKS_AXI" "$@"; rc=$?
      stop_steps
      exit "$rc"
    fi
  fi
fi
if [ -n "$ctl" ] && [ -f "$ctl/release" ]; then
  read -r rverb rid < "$ctl/release"
  if [ "$verb" = "$rverb" ]; then
    rm -f "$ctl/release"
    # Detached from this call's output, which the step may be reading to its end.
    ( "$ctl/release.sh" "$rid" > "$ctl/release.out" 2>&1; echo "$?" > "$ctl/release.rc" ) </dev/null >/dev/null 2>&1 &
    sleep 2
    [ ! -f "$ctl/release.rc" ] || : > "$ctl/release.overlapped"
  fi
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  printf 'resume (a standalone release)\n' > "$home/shim/decision"
  cat > "$home/shim/release.sh" <<EOF
#!/usr/bin/env bash
PATH="$home/fakebin:\$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_TEST_SHIM= \
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
  FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" answer "\$1" \
  --decision-file "$home/shim/decision" --release
EOF
  chmod +x "$home/shim/release.sh"
}

shim_captain() {  # <home> <command args...>: the hold command with the shim armed
  local home=$1
  shift
  FM_TEST_SHIM="$home/shim" run_captain "$home" "$@"
}

# Proof: the check holds a free spec; the lead's if-only Resume lifts it.
# With one fact changed (the captain pressed Hold after the check), the same Resume
# leaves it held and names the captain. The hold shows in holds.json across a restart.
test_auto_hold_holds_a_free_spec_and_shows_across_a_restart() {
  local home entry
  home=$(make_home auto-free)
  add_spec_item "$home" a1 "$SPEC1"
  bridge_note "$home" 10 "hold $SPEC1 auto chk-1 build is red" >/dev/null || fail "automatic Hold note failed"
  assert_equals 0 "$(pending_notes "$home")" "the automatic Hold is acknowledged"
  is_held "$home" a1 || fail "the automatic Hold left the free item free"
  entry=$(jq -c '.holds[] | select(.item == "a1")' "$home/state/holds.json")
  assert_equals '"chk-1"' "$(printf '%s' "$entry" | jq -c .check)" "holds.json names the check's occurrence: $entry"
  assert_equals '["check"]' "$(printf '%s' "$entry" | jq -c .held_by)" "only the check holds it: $entry"
  assert_contains "$(printf '%s' "$entry" | jq -r .hold_reason)" "build is red" "the reason shows"
  # A restart: the published file is gone and is rebuilt from the work list.
  rm -f "$home/state/holds.json"
  entry=$(hold_entry "$home" a1)
  assert_equals '"chk-1"' "$(printf '%s' "$entry" | jq -c .check)" "the occurrence survives a rebuild: $entry"
  assert_contains "$(applied_row "$home" 10)" "auto-hold chk-1" "the applied record names the occurrence"

  bridge_note "$home" 11 "resume $SPEC1 if-only chk-1" >/dev/null || fail "the lead's Resume note failed"
  assert_equals 0 "$(pending_notes "$home")" "the lead's Resume is acknowledged"
  is_held "$home" a1 && fail "the lead's Resume left the check's own hold in place"
  [ -z "$(hold_entry "$home" a1)" ] || fail "holds.json still lists the lifted hold"

  home=$(make_home auto-then-captain)
  add_spec_item "$home" a1 "$SPEC1"
  bridge_note "$home" 10 "hold $SPEC1 auto chk-1 build is red" >/dev/null || fail "automatic Hold note failed"
  bridge_note "$home" 12 "hold $SPEC1 not until I look" >/dev/null || fail "the captain's Hold note failed"
  entry=$(hold_entry "$home" a1)
  assert_equals '["check","captain"]' "$(printf '%s' "$entry" | jq -c .held_by)" "the captain's mark sits beside the check's: $entry"
  bridge_note "$home" 13 "resume $SPEC1 if-only chk-1" >/dev/null || fail "the lead's Resume note failed"
  assert_equals 0 "$(pending_notes "$home")" "the lead's no-op Resume is acknowledged"
  is_held "$home" a1 || fail "the lead's Resume lifted an item the captain also held"
  assert_contains "$(applied_row "$home" 13)" "captain" "the no-op names the captain as still holding it"
  pass "the check holds a free spec and the lead's Resume lifts it, but not once the captain has held it too"
}

# Proof: the check finds the spec already held by the captain, a decision, Park or an
# external vendor hold: each stays exactly as it was, kind and owner unchanged.
test_auto_hold_leaves_every_other_hold_exactly_as_it_was() {
  local home n spec before
  home=$(make_home auto-others)
  for n in 1 2 3 4; do add_spec_item "$home" "s$n" "acme/widgets#$n"; done
  bridge_note "$home" 1 "hold acme/widgets#1" >/dev/null || fail "the captain's Hold failed"
  run_captain "$home" hold s2 --reason "the captain must pick a direction" >/dev/null || fail "decision hold failed"
  bridge_note "$home" 2 "park acme/widgets#3 move mv-park-3" >/dev/null || fail "Park failed"
  tasks_in "$home" hold s4 --reason "waiting on the vendor" --kind external >/dev/null || fail "vendor hold failed"
  for n in 1 2 3 4; do
    spec="acme/widgets#$n"
    before=$(hold_fields "$home" "s$n")
    bridge_note "$home" $((10 + n)) "hold $spec auto chk-$n check failed" >/dev/null || fail "automatic Hold on $spec failed"
    assert_equals "$before" "$(hold_fields "$home" "s$n")" "the automatic Hold changed s$n's hold"
    assert_equals 0 "$(pending_notes "$home")" "the automatic Hold on a held s$n is acknowledged"
  done
  assert_contains "$(applied_row "$home" 14)" "external" "the acknowledgement names who holds it"
  pass "an automatic Hold leaves the captain's, a decision's, a Park's and a vendor's hold exactly as they were"
}

# Proof: finding R3.1's sequence under option A. A spec with two items; the
# check holds both, the lead lifts both, a vendor hold lands on the second, the
# check's Hold is delivered again and a new occurrence arrives, the captain holds and
# resumes. The vendor's hold is never changed and never lifted.
test_a_vendor_hold_survives_holds_retries_and_resumes() {
  local home before
  home=$(make_home vendor-sequence)
  add_spec_item "$home" p1 "$SPEC1"
  add_spec_item "$home" p2 "$SPEC1"
  bridge_note "$home" 30 "hold $SPEC1 auto chk-30 check failed" >/dev/null || fail "automatic Hold failed"
  { is_held "$home" p1 && is_held "$home" p2; } || fail "the automatic Hold did not hold both items"
  bridge_note "$home" 60 "resume $SPEC1 if-only chk-30" >/dev/null || fail "the lead's Resume failed"
  is_held "$home" p2 && fail "the lead's Resume left p2 held"
  tasks_in "$home" hold p2 --reason "waiting on the vendor" --kind external >/dev/null || fail "vendor hold failed"
  before=$(hold_fields "$home" p2)
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 30 "hold $SPEC1 auto chk-30 check failed" >/dev/null || fail "the redelivered Hold failed"
  assert_equals "$before" "$(hold_fields "$home" p2)" "the redelivered Hold changed the vendor hold"
  is_held "$home" p1 && fail "the redelivered Hold re-held p1"
  bridge_note "$home" 65 "hold $SPEC1 auto chk-65 check failed again" >/dev/null || fail "a new occurrence failed"
  assert_equals "$before" "$(hold_fields "$home" p2)" "a new occurrence changed the vendor hold"
  bridge_note "$home" 66 "hold $SPEC1" >/dev/null || fail "the captain's Hold failed"
  assert_equals "$before" "$(hold_fields "$home" p2)" "the captain's Hold changed the vendor hold"
  bridge_note "$home" 70 "resume $SPEC1" >/dev/null || fail "the captain's Resume failed"
  assert_equals "$before" "$(hold_fields "$home" p2)" "the captain's Resume changed the vendor hold"
  is_held "$home" p1 && fail "the captain's Resume left p1 held"
  pass "a vendor's hold is never changed or lifted by the check or its retry, nor by presses on another item"
}

# Proof: a delayed duplicate of the check's Hold after the lead's Resume changes
# nothing, whether it is the same message again or a new message carrying the
# same occurrence, and a Resume that overtook its Hold still wins.
test_delayed_duplicate_auto_hold_after_the_leads_resume_changes_nothing() {
  local home
  home=$(make_home auto-duplicate)
  add_spec_item "$home" a1 "$SPEC1"
  bridge_note "$home" 10 "hold $SPEC1 auto chk-1 build is red" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 11 "resume $SPEC1 if-only chk-1" >/dev/null || fail "the lead's Resume failed"
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 10 "hold $SPEC1 auto chk-1 build is red" >/dev/null || fail "the same message again failed"
  is_held "$home" a1 && fail "the same Hold delivered again re-held the spec"
  bridge_note "$home" 12 "hold $SPEC1 auto chk-1 build is red" >/dev/null || fail "a new copy failed"
  is_held "$home" a1 && fail "a new message with a lifted occurrence re-held the spec"
  assert_equals 0 "$(pending_notes "$home")" "the duplicates are acknowledged"
  assert_contains "$(applied_row "$home" 12)" "duplicate" "the copy is recorded as a duplicate"
  bridge_note "$home" 21 "resume $SPEC1 if-only chk-2" >/dev/null || fail "an early Resume failed"
  bridge_note "$home" 20 "hold $SPEC1 auto chk-2 overtaken" >/dev/null || fail "the overtaken Hold failed"
  is_held "$home" a1 && fail "a Hold overtaken by its own Resume held the spec"
  pass "a delayed copy of the check's Hold never re-holds a spec"
}

# Proof (R1.3): a kill at each step of each write leaves the old record or the
# new one, never a hold without its owner or an owner without its hold.
test_a_kill_at_each_write_leaves_the_old_record_or_the_new() {
  local home phase entry
  for phase in before after; do
    # The automatic Hold's one write.
    home=$(make_home "kill-auto-$phase")
    install_shim "$home"
    add_spec_item "$home" a1 "$SPEC1"
    printf 'hold %s 1\n' "$phase" > "$home/shim/stop"
    shim_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null 2>&1 || true
    [ -f "$home/shim/stopped" ] || fail "the automatic Hold made no write to stop ($phase)"
    rm -f "$home/shim/stopped"
    entry=$(hold_entry "$home" a1)
    case "$phase:$entry" in
      before:) ;;
      after:*'"check":"chk-1"'*'"held_by":["check"]'*) ;;
      *) fail "a kill $phase the automatic Hold's write left: ${entry:-free}" ;;
    esac
    # Done again after the kill: one outcome, the check's hold.
    run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null || fail "retry after a kill failed ($phase)"
    entry=$(hold_entry "$home" a1)
    assert_contains "$entry" '"held_by":["check"]' "the retry finishes the automatic Hold ($phase)"

    # the captain's mark beside the check's.
    printf 'hold %s 1\n' "$phase" > "$home/shim/stop"
    shim_captain "$home" hold a1 --reason "Bridge Hold: the captain held $SPEC1 from the Bridge" --on parked --beside-check >/dev/null 2>&1 || true
    [ -f "$home/shim/stopped" ] || fail "the captain's Hold beside the check made no write to stop ($phase)"
    rm -f "$home/shim/stopped"
    entry=$(hold_entry "$home" a1)
    case "$phase:$entry" in
      before:*'"held_by":["check"]'*|after:*'"held_by":["check","captain"]'*) ;;
      *) fail "a kill $phase the captain's write left: ${entry:-free}" ;;
    esac

    # The lead's Resume's one write, on a fresh check-only hold.
    home=$(make_home "kill-lead-$phase")
    install_shim "$home"
    add_spec_item "$home" a1 "$SPEC1"
    run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null || fail "setup hold failed"
    printf 'unhold %s 1\n' "$phase" > "$home/shim/stop"
    shim_captain "$home" check-release a1 chk-1 >/dev/null 2>&1 || true
    [ -f "$home/shim/stopped" ] || fail "the lead's Resume made no write to stop ($phase)"
    entry=$(hold_entry "$home" a1)
    case "$phase:$entry" in
      before:*'"check":"chk-1"'*'"held_by":["check"]'*|after:) ;;
      *) fail "a kill $phase the lead's write left: ${entry:-free}" ;;
    esac
  done

  # Through the handler: a spec with two items, killed at the second item's
  # write; the redelivered note finishes with both held by the check.
  home=$(make_home kill-handler)
  install_shim "$home"
  add_spec_item "$home" p1 "$SPEC1"
  add_spec_item "$home" p2 "$SPEC1"
  printf 'hold after 2\n' > "$home/shim/stop"
  FM_TEST_SHIM="$home/shim" bridge_note "$home" 40 "hold $SPEC1 auto chk-40 check failed" >/dev/null 2>&1 || true
  [ -f "$home/shim/stopped" ] || fail "the handler made no second write to stop"
  rm -rf "$home/state/inbox/.requests"
  bridge_note "$home" 40 "hold $SPEC1 auto chk-40 check failed" >/dev/null || fail "the redelivered note failed"
  assert_contains "$(hold_entry "$home" p1)" '"check":"chk-40"' "p1 is the check's after the retry"
  assert_contains "$(hold_entry "$home" p2)" '"check":"chk-40"' "p2 is the check's after the retry"
  assert_contains "$(applied_row "$home" 40)" "auto-hold chk-40" "the retry records the note once"
  pass "a kill at any write leaves the old record or the new one, and a retry finishes"
}

# Proof (R3.3): a release by a standalone `answer --release` between any two
# moments of a step waits for the step; the step never writes on a read the
# release made stale.
test_a_release_during_a_step_is_never_overwritten() {
  local home moment
  for moment in show hold; do
    home=$(make_home "release-beside-$moment")
    install_shim "$home"
    add_spec_item "$home" a1 "$SPEC1"
    run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null || fail "setup hold failed"
    printf '%s a1\n' "$moment" > "$home/shim/release"
    shim_captain "$home" hold a1 --reason "Bridge Hold: the captain held $SPEC1 from the Bridge" --on parked --beside-check >/dev/null \
      || fail "the captain's Hold failed while a release waited ($moment)"
    [ ! -f "$home/shim/release" ] || fail "no release was started at the $moment moment"
    [ ! -f "$home/shim/release.overlapped" ] || fail "a release ran inside the captain's Hold step ($moment)"
    wait_for_file "$home/shim/release.rc"
    assert_equals 0 "$(cat "$home/shim/release.rc")" "the release ran after the step ($moment): $(cat "$home/shim/release.out")"
    is_held "$home" a1 && fail "the step's write outlived the later release ($moment)"
  done
  for moment in show unhold; do
    home=$(make_home "release-lead-$moment")
    install_shim "$home"
    add_spec_item "$home" a1 "$SPEC1"
    run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null || fail "setup hold failed"
    printf '%s a1\n' "$moment" > "$home/shim/release"
    shim_captain "$home" check-release a1 chk-1 >/dev/null || fail "the lead's Resume failed ($moment)"
    [ ! -f "$home/shim/release.overlapped" ] || fail "a release ran inside the lead's step ($moment)"
    wait_for_file "$home/shim/release.rc"
    is_held "$home" a1 && fail "the item is held after the lead's Resume and a release ($moment)"
  done
  home=$(make_home release-auto)
  install_shim "$home"
  add_spec_item "$home" a1 "$SPEC1"
  bridge_note "$home" 1 "hold $SPEC1" >/dev/null || fail "the captain's Hold failed"
  printf 'show a1\n' > "$home/shim/release"
  shim_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null 2>&1
  [ "$?" -eq 3 ] || fail "the automatic Hold did not leave the captain's hold as it found it"
  [ ! -f "$home/shim/release.overlapped" ] || fail "a release ran inside the automatic Hold's step"
  wait_for_file "$home/shim/release.rc"
  is_held "$home" a1 && fail "the automatic Hold wrote on a read the release made stale"
  pass "a release waits for a step that is under way and is never overwritten by it"
}

wait_for_file() {  # <path>
  local n=0
  while [ ! -f "$1" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
  [ -f "$1" ] || fail "timed out waiting for $1"
}

# Proof (R3.4): a person's hold placed through the hold command with the same
# reason and a future --until, stopped part way, is never lifted by the lead's
# if-only Resume. A stop before the person's hold lands leaves only the
# check's hold, which the lead may lift; once it lands, nothing matches.
test_a_same_reason_hold_through_the_hold_command_is_never_lifted_by_the_leads_resume() {
  local home stop entry reason until=2099-01-01
  for stop in "update before 1" "update after 1" "hold before 1" "hold after 1" none; do
    home=$(make_home "same-reason-${stop// /-}")
    install_shim "$home"
    add_spec_item "$home" a1 "$SPEC1"
    FM_CAPTAIN_HOLD_NOW=2026-12-24T06:00:00Z run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null \
      || fail "setup hold failed"
    reason=$(hold_entry "$home" a1 | jq -r .reason)
    [ "$stop" = none ] || printf '%s\n' "$stop" > "$home/shim/stop"
    FM_CAPTAIN_HOLD_NOW=2026-12-24T06:00:00Z shim_captain "$home" hold a1 --reason "$reason" --until "$until" >/dev/null 2>&1 || true
    entry=$(hold_entry "$home" a1)
    run_captain "$home" check-release a1 chk-1 >/dev/null 2>&1 || true
    case "$entry" in
      *"\"until\":\"$until\""*)
        is_held "$home" a1 || fail "the lead's Resume lifted a person's hold (stop: $stop)" ;;
      *'"held_by":["check"]'*) ;;
      *) fail "stop $stop left an unexpected record: ${entry:-free}" ;;
    esac
  done
  # The exact stored form of a check's hold, typed as a reason, is only text.
  home=$(make_home same-reason-forged)
  add_spec_item "$home" a1 "$SPEC1"
  run_captain "$home" check-hold a1 chk-1 --reason "build is red" >/dev/null || fail "setup hold failed"
  reason=$(tasks_in "$home" show a1 | sed -n 's/^  hold_reason: "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')
  run_captain "$home" hold a1 --reason "$reason" >/dev/null || fail "the forged-looking hold failed"
  run_captain "$home" check-release a1 chk-1 >/dev/null 2>&1 || true
  is_held "$home" a1 || fail "a reason typed to look like the check's record was lifted"
  pass "a person's hold through the hold command is never lifted by the lead's Resume"
}

# Proof (R2.2): a malformed or multi-line automatic Hold or if-only Resume is
# refused and left for firstmate, never applied as plain.
test_malformed_or_multiline_auto_notes_are_refused() {
  local home note before after pending
  home=$(make_home malformed)
  add_spec_item "$home" a1 "$SPEC1"
  add_spec_item "$home" b1 acme/widgets#2
  bridge_note "$home" 1 "hold acme/widgets#2" >/dev/null || fail "the captain's Hold failed"
  before=$(hold_fields "$home" b1)
  pending=0
  local -a holds=(
    "hold $SPEC1 auto"
    "hold $SPEC1 auto chk-1"
    "hold $SPEC1 auto bad/id the build is red"
    "hold $SPEC1 auto chk-1 the build"$'\n'"is red"
    "hold $SPEC1"$'\n'"auto chk-1 the build is red"
    "hold $SPEC1 auto chk-1 the build is red"$'\n'
  )
  local -a resumes=(
    "resume acme/widgets#2 if-only"
    "resume acme/widgets#2 if-only chk-1 extra"
    "resume acme/widgets#2"$'\n'"if-only chk-1"
    "resume acme/widgets#2 if-only chk-1"$'\n'
    "resume acme/widgets#2 if-auto chk-1"
  )
  local n=100
  for note in "${holds[@]}"; do
    n=$((n + 1)); pending=$((pending + 1))
    bridge_note "$home" "$n" "$note" >/dev/null 2>&1 || true
    is_held "$home" a1 && fail "a malformed automatic Hold was applied: $(printf '%q' "$note")"
    assert_equals "$pending" "$(pending_notes "$home")" "the malformed note is left for firstmate: $(printf '%q' "$note")"
  done
  for note in "${resumes[@]}"; do
    n=$((n + 1)); pending=$((pending + 1))
    bridge_note "$home" "$n" "$note" >/dev/null 2>&1 || true
    assert_equals "$before" "$(hold_fields "$home" b1)" "a malformed Resume changed the captain's hold: $(printf '%q' "$note")"
    assert_equals "$pending" "$(pending_notes "$home")" "the malformed Resume is left for firstmate: $(printf '%q' "$note")"
  done
  # An automatic Hold needs the message id its duplicate check rests on.
  after=$(jq -cn --arg b "hold $SPEC1 auto chk-1 the build is red" '{slug: "inbox", kind: "note", sender: "bridge", body: $b}')
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" note --request-id bridge-noid "$after" >/dev/null 2>&1 || true
  is_held "$home" a1 && fail "an automatic Hold with no message id was applied"
  # Only a note signed by the Bridge carries a check's authority.
  bridge_note "$home" 200 "hold $SPEC1 auto chk-1 the build is red" someone-else >/dev/null 2>&1 || true
  is_held "$home" a1 && fail "an automatic Hold from another sender was applied"
  pass "a malformed, multi-line, unsigned or id-less automatic note is refused, never applied as plain"
}

# the captain's plain Hold, Resume, Park and Unpark behave as on main; a plain Resume
# lifts the item whatever holds it, the check's hold included.
test_plain_presses_behave_as_on_main() {
  local home entry
  home=$(make_home plain-presses)
  add_spec_item "$home" a1 "$SPEC1"
  bridge_note "$home" 1 "hold $SPEC1 not now" >/dev/null || fail "plain Hold failed"
  entry=$(hold_entry "$home" a1)
  assert_contains "$entry" '"kind":"captain"' "a plain Hold is a captain hold"
  assert_contains "$entry" "Bridge Hold" "with the Bridge Hold reason"
  bridge_note "$home" 2 "resume $SPEC1" >/dev/null || fail "plain Resume failed"
  is_held "$home" a1 && fail "a plain Resume left the item held"
  bridge_note "$home" 3 "hold $SPEC1 auto chk-3 build is red" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 4 "resume $SPEC1" >/dev/null || fail "plain Resume of the check's hold failed"
  is_held "$home" a1 && fail "a plain Resume left the check's hold in place"
  bridge_note "$home" 5 "hold $SPEC1 auto chk-5 build is red" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 6 "hold $SPEC1" >/dev/null || fail "the captain's Hold failed"
  bridge_note "$home" 7 "resume $SPEC1" >/dev/null || fail "plain Resume of both holds failed"
  is_held "$home" a1 && fail "a plain Resume left the check's and the captain's hold in place"
  bridge_note "$home" 8 "park $SPEC1 move mv-8" >/dev/null || fail "Park failed"
  assert_contains "$(hold_entry "$home" a1)" "mv-8" "Park holds with its tag"
  bridge_note "$home" 9 "unpark $SPEC1 move mv-9" >/dev/null || fail "Unpark failed"
  is_held "$home" a1 && fail "Unpark left its Park's hold"
  # A Park finding the check's hold places no second hold, as for any held
  # spec, and its Unpark lifts nothing of the check's.
  bridge_note "$home" 20 "hold $SPEC1 auto chk-20 build is red" >/dev/null || fail "automatic Hold failed"
  bridge_note "$home" 21 "park $SPEC1 move mv-21" >/dev/null || fail "Park on the check's hold failed"
  assert_contains "$(hold_entry "$home" a1)" '"held_by":["check"]' "Park left the check's hold as it was"
  bridge_note "$home" 22 "unpark $SPEC1 move mv-22" >/dev/null || fail "Unpark failed"
  assert_contains "$(hold_entry "$home" a1)" '"held_by":["check"]' "Unpark lifted nothing of the check's"
  pass "plain Hold, Resume, Park and Unpark behave as on main"
}

# The captain's own Hold, or Park, on an item a vendor holds replaces the
# vendor's hold with a captain hold in one write, naming what it replaced, so
# the spec stays held after the vendor's wait ends (its date no longer applies).
test_captain_hold_replaces_a_vendor_hold_and_stays_held() {
  local home entry
  home=$(make_home captain-vendor)
  add_spec_item "$home" v1 "$SPEC1"
  tasks_in "$home" hold v1 --reason "waiting on the vendor" --kind external --until 2099-01-01 >/dev/null || fail "vendor hold failed"
  bridge_note "$home" 1 "hold $SPEC1" >/dev/null || fail "the captain's Hold failed"
  assert_equals 0 "$(pending_notes "$home")" "the Hold is acknowledged"
  entry=$(hold_entry "$home" v1)
  assert_contains "$entry" '"kind":"captain"' "the captain's Hold replaced the vendor's"
  assert_contains "$entry" '"until":null' "the spec stays held when the vendor's date passes"
  assert_contains "$entry" "Bridge Hold" "the reason is the captain's"
  assert_contains "$entry" "external" "the reason names the kind it replaced"
  assert_contains "$entry" "waiting on the vendor" "the reason keeps the vendor's reason"
  assert_contains "$entry" "2099-01-01" "the reason keeps the vendor's date"
  is_held "$home" v1 || fail "the spec is free after the captain's Hold"
  pass "the captain's Hold replaces a vendor's hold, keeps what it said, and the spec stays held"
}

test_park_replaces_a_vendor_hold_and_stays_held() {
  local home entry
  home=$(make_home park-vendor)
  add_spec_item "$home" v1 "$SPEC1"
  tasks_in "$home" hold v1 --reason "waiting on the vendor" --kind external --until 2099-01-01 >/dev/null || fail "vendor hold failed"
  bridge_note "$home" 1 "park $SPEC1 move mv-park-v" >/dev/null || fail "Park failed"
  entry=$(hold_entry "$home" v1)
  assert_contains "$entry" '"kind":"captain"' "Park replaced the vendor's hold"
  assert_contains "$entry" '"until":null' "the spec stays held when the vendor's date passes"
  assert_contains "$entry" "mv-park-v" "the hold is the park's"
  assert_contains "$entry" "waiting on the vendor" "the reason keeps the vendor's reason"
  is_held "$home" v1 || fail "the spec is free after Park"
  pass "Park replaces a vendor's hold, keeps what it said, and the spec stays held"
}

test_hold_note_holds_the_item_and_creating_one_when_missing
test_resume_note_lifts_the_hold
test_resume_for_an_unknown_spec_changes_nothing
test_duplicate_hold_after_resume_changes_nothing
test_hold_stops_a_running_worker_at_turn_end
test_other_notes_still_wake
test_auto_hold_holds_a_free_spec_and_shows_across_a_restart
test_auto_hold_leaves_every_other_hold_exactly_as_it_was
test_a_vendor_hold_survives_holds_retries_and_resumes
test_delayed_duplicate_auto_hold_after_the_leads_resume_changes_nothing
test_a_kill_at_each_write_leaves_the_old_record_or_the_new
test_a_release_during_a_step_is_never_overwritten
test_a_same_reason_hold_through_the_hold_command_is_never_lifted_by_the_leads_resume
test_malformed_or_multiline_auto_notes_are_refused
test_plain_presses_behave_as_on_main
test_captain_hold_replaces_a_vendor_hold_and_stays_held
test_park_replaces_a_vendor_hold_and_stays_held
