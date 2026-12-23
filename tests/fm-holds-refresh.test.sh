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

# limits_gate_file <home> <state> <checked-at> <reset-epoch> <low-since>: the
# gate file bin/fm-claude-limits.sh tick writes, with the roomier at 9%.
limits_gate_file() {
  jq -n --arg s "$2" --argjson at "$3" --argjson r "$4" --argjson since "$5" '{state: $s,
    why: (if $s == "unknown" then "an account could not be read" else null end),
    reset: ($r | todate), best: 9, accounts: [{account: "a", remaining: 9, resetsAt: ($r | todate), read_at: $at, error: null, eligible: true}], low_since: $since, next_check_at: ($at + 900),
    checked_at: $at, episode: 1, notice: null, notice_state: null, unknown_told: false}' > "$1/state/claude-limits.json"
}

refresh_in() {  # <home>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    FM_DATA_OVERRIDE="$1/data" "$ROOT/bin/fm-holds-refresh.sh"
}

limits_entries() {  # <holds-file>
  jq -cS '[.holds[] | select(.hold_kind == "limits")] | sort_by(.item)' "$1"
}

test_a_low_gate_shows_each_waiting_claude_item() {
  local home file now reset since reason until gate_sum expect
  home=$(make_home holds-limits)
  file="$home/state/holds.json"
  printf '%s\n' "$home/acct" > "$home/config/claude-accounts"
  printf 'claude\n' > "$home/config/crew-harness"
  # Queued: one never dispatched (the crew harness is Claude), one recorded on
  # Codex, and one recorded on Claude with a captain hold.
  tasks_in "$home" add q-new "Build a new spec" --kind ship --repo sample \
    --body "Spec https://github.com/acme/widgets/issues/42" >/dev/null || fail "could not add q-new"
  tasks_in "$home" add q-codex "Build on Codex" --kind ship --repo sample >/dev/null || fail "could not add q-codex"
  printf 'harness=codex\nspec=acme/widgets#43\n' > "$home/state/q-codex.meta"
  tasks_in "$home" add q-held "Build a held spec" --kind ship --repo sample >/dev/null || fail "could not add q-held"
  printf 'harness=claude\nspec=acme/widgets#44\n' > "$home/state/q-held.meta"
  run_captain "$home" hold q-held --reason "wait for the captain" >/dev/null || fail "could not hold q-held"
  # In flight: one waiting between sessions, one with a running turn, one the
  # runner never marked, and one on Codex.
  local id
  for id in f-wait f-run f-unmarked f-codex; do
    tasks_in "$home" add "$id" "Build $id" --kind ship --repo sample >/dev/null || fail "could not add $id"
    tasks_in "$home" start "$id" >/dev/null || fail "could not start $id"
    printf 'harness=claude\nspec=acme/widgets#%s\n' "${#id}" > "$home/state/$id.meta"
    printf 'v1 gen=g1 seq=4 state=idle source=claude-hook event=stop ts=1\n' > "$home/state/$id.busy-state"
  done
  printf 'harness=codex\n' > "$home/state/f-codex.meta"
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=2\n' > "$home/state/f-run.busy-state"
  mkdir -p "$home/state/claude-limits-blocked"
  : > "$home/state/claude-limits-blocked/f-wait"
  : > "$home/state/claude-limits-blocked/f-run"
  : > "$home/state/claude-limits-blocked/f-codex"

  now=$(date +%s)
  reset=$(( (now / 60 + 3 * 1440) * 60 ))
  since=$((now - 600))
  limits_gate_file "$home" low "$now" "$reset" "$since"
  gate_sum=$(cksum < "$home/state/claude-limits.json")
  refresh_in "$home" || fail "refresh with a low gate failed"
  reason="Claude limits low: 9% left, resets $(TZ=America/Chicago date -r "$reset" '+%a %-d %b, %-I:%M %p' 2>/dev/null \
    || TZ=America/Chicago date -d "@$reset" '+%a %-d %b, %-I:%M %p') Central"
  until=$(TZ=America/Chicago date -r "$reset" +%Y-%m-%d 2>/dev/null || TZ=America/Chicago date -d "@$reset" +%Y-%m-%d)
  expect=$(jq -cSn --arg r "$reason" --arg u "$until" --arg h "$(jq -rn --argjson t "$since" '$t | todate')" '
    [["f-wait", "acme/widgets#6"], ["q-held", "acme/widgets#44"], ["q-new", "acme/widgets#42"]]
    | map({item: .[0], spec: .[1], hold_kind: "limits", hold_reason: $r, hold_until: $u, held_at: $h})')
  assert_equals "$expect" "$(limits_entries "$file")" \
    "a low gate lists the queued Claude items and the one waiting between sessions, each with its spec, reason, date and time"
  jq -e '[.holds[] | select(.item == "q-held") | .hold_kind] | sort == ["captain", "limits"]' "$file" >/dev/null \
    || fail "a captain-held item keeps its captain entry beside the limits one: $(cat "$file")"
  jq -e '(.holds | map(select(.hold_kind == "captain")) | length) == 1' "$file" >/dev/null \
    || fail "only the captain hold is a captain entry: $(cat "$file")"
  assert_equals "$gate_sum" "$(cksum < "$home/state/claude-limits.json")" "the refresh never writes the gate file"

  limits_gate_file "$home" ok "$now" "$reset" "$since"
  refresh_in "$home" || fail "refresh with an ok gate failed"
  assert_equals '[]' "$(limits_entries "$file")" "an ok gate adds no limits entry"
  limits_gate_file "$home" unknown "$now" "$reset" "$since"
  refresh_in "$home" || fail "refresh with an unknown gate failed"
  assert_equals '[]' "$(limits_entries "$file")" "an unknown gate adds no limits entry"
  limits_gate_file "$home" low $((now - 7201)) "$reset" "$since"
  refresh_in "$home" || fail "refresh with a stale gate failed"
  assert_equals '[]' "$(limits_entries "$file")" "a stale low gate adds no limits entry"
  limits_gate_file "$home" low "$now" "$reset" "$since"
  rm -f "$home/config/claude-accounts"
  refresh_in "$home" || fail "refresh in a home with no account list failed"
  assert_equals '[]' "$(limits_entries "$file")" "a home with no account list adds no limits entry"
  jq -e '[.holds[] | .item] == ["q-held"]' "$file" >/dev/null || fail "the captain hold is still listed: $(cat "$file")"
  pass "a low gate shows each waiting Claude item in the holds file, and ok, unknown, stale or undeclared shows none"
}

test_hold_set_and_release_rewrite_the_holds_file
test_hold_release_through_the_script_rewrites_the_file
test_a_low_gate_shows_each_waiting_claude_item
echo "fm-holds-refresh tests passed"
