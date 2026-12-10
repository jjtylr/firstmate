#!/usr/bin/env bash
# Behavior tests for the Claude limits gate (bin/fm-claude-limits-lib.sh).
#
# Decide cases: a `claude-account-quota:` block, as bin/fm-claude-account-quota.sh
# prints it, is turned into readings by fm_claude_limits_readings and judged by
# fm_claude_limits_decide against a fixed clock. Nothing here reads an account.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-claude-limits-lib.sh
. "$ROOT/bin/fm-claude-limits-lib.sh"

NOW=1893456000 # 2030-01-01T00:00:00Z
SOON=2030-01-03T12:00:00Z
LATER=2030-01-05T08:00:00Z
PAST=2029-12-31T20:00:00Z

# row <account> <scope> <remaining> <resetsAt>: one measured report row.
row() {
  printf '  row: %s  root=/r/%s  scope=%s  status=known  remaining=%s%%  spendPriority=0.5  runway=through_reset  resetsAt=%s\n' \
    "$1" "$1" "$2" "$3" "$4"
}

# uncertain <account> <why>: one uncertainty report row.
uncertain() {
  printf '  row: %s  root=/r/%s  uncertainty: %s\n' "$1" "$1" "$2"
}

# decide <report> [eligibility-json] [previous-accounts-json] [read-age-seconds]
# Prints the decision. eligibility-json maps account to true, false or null;
# an account it does not name is eligible.
decide() {
  local readings eligible=${2:-'{}'} previous=${3:-'[]'} age=${4:-0}
  readings=$(printf 'claude-account-quota:\n%s\n' "$1" | fm_claude_limits_readings "$((NOW - age))") ||
    fail "the readings should parse"
  readings=$(jq -c --argjson e "$eligible" 'map(.account as $a | . + {eligible: (if $e | has($a) then $e[$a] else true end)})' <<< "$readings")
  fm_claude_limits_decide "$readings" "$previous" "$NOW" || fail "the decision should run"
}

field() { jq -r ".$1 // \"null\"" <<< "$2"; }

test_both_accounts_under_the_line_is_low_with_the_earliest_reset() {
  local out
  out=$(decide "$(row ordinary all_models 9 "$LATER")
$(row /acct/b all_models 12 "$SOON")")
  assert_equals low "$(field state "$out")" "every account under 15 is low: $out"
  assert_equals "$SOON" "$(field reset "$out")" "the gate reopens at the earliest reset"
  assert_equals 12 "$(field best "$out")" "best is the roomier account's percentage"
  pass "both accounts under the line read low, with the earliest reset"
}

test_one_account_over_the_line_is_ok() {
  local out
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(row /acct/b all_models 40 "$LATER")")
  assert_equals ok "$(field state "$out")" "one roomy account is ok: $out"
  assert_equals 40 "$(field best "$out")" "best is the roomy account"
  pass "one account under and one over the line reads ok"
}

test_exactly_the_line_is_ok_and_one_under_is_low() {
  local out
  out=$(decide "$(row ordinary all_models 15 "$SOON")")
  assert_equals ok "$(field state "$out")" "exactly 15 is not low: $out"
  out=$(decide "$(row ordinary all_models 14 "$SOON")")
  assert_equals low "$(field state "$out")" "14 is low: $out"
  out=$(FM_CLAUDE_LIMITS_LINE=10 bash -c '. "$1"; fm_claude_limits_decide "$2" "[]" "$3"' _ \
    "$ROOT/bin/fm-claude-limits-lib.sh" \
    "[{\"account\":\"a\",\"remaining\":14,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true}]" "$NOW")
  assert_equals ok "$(field state "$out")" "the line is one named constant a test can move: $out"
  pass "exactly 15 reads ok and 14 reads low"
}

test_an_unreadable_account_beside_a_low_one_is_unknown() {
  local out
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(uncertain /acct/b 'quota-axi could not read this account')")
  assert_equals unknown "$(field state "$out")" "an unreadable account could be the roomier: $out"
  assert_contains "$(field why "$out")" "/acct/b: quota-axi could not read this account" "why names the account"
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(uncertain /acct/b 'quota-axi could not read this account')
$(row /acct/c all_models 60 "$SOON")")
  assert_equals ok "$(field state "$out")" "one good roomy reading is enough for ok: $out"
  pass "an unreadable account beside a low one reads unknown"
}

test_an_old_or_pre_reset_low_reading_is_unknown() {
  local out previous
  out=$(decide "$(row ordinary all_models 9 "$SOON")" '{}' '[]' 1801)
  assert_equals unknown "$(field state "$out")" "a reading older than 30 minutes is unknown: $out"
  out=$(decide "$(row ordinary all_models 9 "$SOON")" '{}' '[]' 1800)
  assert_equals low "$(field state "$out")" "a 30-minute-old reading still counts: $out"
  previous=$(jq -cn --argjson r $((NOW - 600)) '[{account: "ordinary", remaining: 9, resetsAt: ($r | todate)}]')
  out=$(decide "$(row ordinary all_models 9 "$SOON")" '{}' "$previous" 900)
  assert_equals unknown "$(field state "$out")" "a reading taken before the account's last reset is unknown: $out"
  assert_contains "$(field why "$out")" "no reading since its last reset" "why names the reset"
  out=$(decide "$(row ordinary all_models 9 "$SOON")" '{}' "$previous" 300)
  assert_equals low "$(field state "$out")" "a reading taken after the last reset counts: $out"
  pass "a low reading older than 30 minutes, or taken before its reset, reads unknown"
}

test_a_low_reading_whose_reset_passed_is_unknown() {
  local out
  out=$(decide "$(row ordinary all_models 9 "$PAST")")
  assert_equals unknown "$(field state "$out")" "a past reset is unknown: $out"
  out=$(decide "$(row ordinary all_models 9 "$PAST")
$(row /acct/b all_models 5 "$SOON")")
  assert_equals unknown "$(field state "$out")" "the earliest reset having passed is unknown: $out"
  pass "a low reading whose reset has passed reads unknown"
}

test_a_missing_or_malformed_reset_is_unknown() {
  local out
  out=$(decide "$(row ordinary all_models 9 -)")
  assert_equals unknown "$(field state "$out")" "a missing reset is unknown: $out"
  out=$(decide "$(row ordinary all_models 9 next-tuesday)")
  assert_equals unknown "$(field state "$out")" "a malformed reset is unknown: $out"
  assert_contains "$(field why "$out")" "no usable reset time" "why names the reset"
  pass "a missing or malformed reset on a low reading reads unknown"
}

test_missing_quota_axi_rate_limit_and_no_eligible_account_are_unknown() {
  local out
  out=$(decide '  error: quota-axi not installed')
  assert_equals unknown "$(field state "$out")" "quota-axi missing is unknown: $out"
  assert_contains "$(field why "$out")" "quota-axi not installed" "why names quota-axi"
  out=$(decide "$(uncertain ordinary 'quota unknown (rate_limited: Claude quota endpoint rate limited)')")
  assert_equals unknown "$(field state "$out")" "a vendor rate limit is unknown: $out"
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(row /acct/b all_models 40 "$SOON")" '{"ordinary": false, "/acct/b": false}')
  assert_equals unknown "$(field state "$out")" "no launch-eligible account is unknown: $out"
  assert_contains "$(field why "$out")" "no launch-eligible" "why names eligibility"
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(row /acct/b all_models 40 "$SOON")" '{"/acct/b": false}')
  assert_equals low "$(field state "$out")" "an account that cannot launch cannot be the roomier: $out"
  out=$(decide "$(row ordinary all_models 9 "$SOON")
$(row /acct/b all_models 40 "$SOON")" '{"/acct/b": null}')
  assert_equals unknown "$(field state "$out")" "an unfinished sign-in check is unknown, not ineligible: $out"
  pass "quota-axi missing, a vendor rate limit, and no launch-eligible account read unknown"
}

test_a_model_scope_is_ignored() {
  local out
  out=$(decide "$(row ordinary all_models 40 "$SOON")
$(row ordinary model:opus 3 "$SOON")")
  assert_equals ok "$(field state "$out")" "a model scope below all_models is ignored: $out"
  out=$(decide "$(row ordinary model:opus 3 "$SOON")")
  assert_equals unknown "$(field state "$out")" "an account with only a model scope has no account-wide reading: $out"
  out=$(decide "$(row ordinary all_products 9 "$SOON")")
  assert_equals low "$(field state "$out")" "all_products is the account-wide scope too: $out"
  pass "model and product scopes are ignored; only the account-wide scope counts"
}

test_report_rows_feed_the_decision() {
  local readings
  readings=$(printf 'claude-account-quota:\n%s\n%s\n' "$(row ordinary all_models 9 "$SOON")" \
    "$(uncertain /acct/b 'reading is 2h5m old')" | fm_claude_limits_readings "$NOW")
  assert_equals 2 "$(jq length <<< "$readings")" "one reading per account: $readings"
  assert_equals "9|$SOON|$NOW|null" "$(jq -r '.[0] | "\(.remaining)|\(.resetsAt)|\(.read_at)|\(.error)"' <<< "$readings")" "a measured row's fields"
  assert_equals "null|reading is 2h5m old" "$(jq -r '.[1] | "\(.remaining)|\(.error)"' <<< "$readings")" "an uncertain row's fields"
  pass "report rows become one reading per account"
}

test_both_accounts_under_the_line_is_low_with_the_earliest_reset
test_one_account_over_the_line_is_ok
test_exactly_the_line_is_ok_and_one_under_is_low
test_an_unreadable_account_beside_a_low_one_is_unknown
test_an_old_or_pre_reset_low_reading_is_unknown
test_a_low_reading_whose_reset_passed_is_unknown
test_a_missing_or_malformed_reset_is_unknown
test_missing_quota_axi_rate_limit_and_no_eligible_account_are_unknown
test_a_model_scope_is_ignored
test_report_rows_feed_the_decision

echo "# all fm-claude-limits tests passed"
