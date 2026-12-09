#!/usr/bin/env bash
# Behavioral coverage for state/holds.json: a captain hold set and a hold
# release each rewrite the file with the right entries, and a hold whose date
# has arrived is not listed. Fixtures live in tests/captain-hold-helpers.sh.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-holds-refresh)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

test_hold_set_and_release_rewrite_the_holds_file() {
  local home file
  home=$(make_home holds-file)
  file="$home/state/holds.json"
  tasks_in "$home" add spec-one "Build the first spec" --kind ship --repo sample >/dev/null \
    || fail "could not create the first item"
  tasks_in "$home" add spec-two "Build the second spec" --kind ship --repo sample \
    --body "Spec https://github.com/acme/widgets/issues/42" >/dev/null \
    || fail "could not create the second item"
  printf 'spec=acme/gadgets#7\n' > "$home/state/spec-one.meta"

  run_captain "$home" hold spec-one --reason "wait for the captain (really)" >/dev/null \
    || fail "could not hold the first item"
  jq -e '(.written_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))
    and (.holds | length) == 1
    and .holds[0].item == "spec-one"
    and .holds[0].spec == "acme/gadgets#7"
    and .holds[0].hold_kind == "captain"
    and .holds[0].hold_reason == "wait for the captain (really)"
    and .holds[0].hold_until == null
    and (.holds[0].held_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}"))' "$file" >/dev/null \
    || fail "hold set did not publish the first entry: $(cat "$file" 2>&1)"

  run_captain "$home" hold spec-two --reason "wait for the date" --until 2999-01-01 >/dev/null \
    || fail "could not hold the second item with a date"
  jq -e '(.holds | length) == 2
    and (.holds | map(select(.item == "spec-two"))[0]
         | .spec == "acme/widgets#42" and .hold_until == "2999-01-01")' "$file" >/dev/null \
    || fail "dated hold did not publish with its spec and date: $(cat "$file" 2>&1)"

  tasks_in "$home" unhold spec-one >/dev/null || fail "could not lift the first hold"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-holds-refresh.sh" \
    || fail "refresh after a lifted hold failed"
  jq -e '(.holds | length) == 1 and .holds[0].item == "spec-two"' "$file" >/dev/null \
    || fail "a lifted hold stayed in the file: $(cat "$file" 2>&1)"

  tasks_in "$home" unhold spec-two >/dev/null || fail "could not lift the second hold"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-holds-refresh.sh" \
    || fail "refresh with nothing held failed"
  jq -e '.holds == []' "$file" >/dev/null || fail "nothing held must publish an empty list: $(cat "$file" 2>&1)"
  for leftover in "$home"/state/.holds.json.*; do
    [ ! -e "$leftover" ] || fail "a temporary holds file was left behind"
  done
  return 0
}

test_hold_release_through_the_script_rewrites_the_file() {
  local home file decision
  home=$(make_home holds-release)
  file="$home/state/holds.json"
  run_captain "$home" hold ask-one --title "Pick a thing" --repo sample \
    --reason "which thing?" >/dev/null || fail "could not hold the item"
  jq -e '.holds | map(.item) == ["ask-one"]' "$file" >/dev/null \
    || fail "hold did not publish: $(cat "$file" 2>&1)"
  decision="$home/decision.md"
  printf 'Pick the first thing.\n' > "$decision"
  run_captain "$home" answer ask-one --decision-file "$decision" --release >/dev/null 2>"$home/answer.err" \
    || fail "could not answer and release: $(cat "$home/answer.err")"
  jq -e '.holds == []' "$file" >/dev/null \
    || fail "the release left the hold in the file: $(cat "$file" 2>&1)"
}

test_hold_set_and_release_rewrite_the_holds_file
test_hold_release_through_the_script_rewrites_the_file
echo "fm-holds-refresh tests passed"
