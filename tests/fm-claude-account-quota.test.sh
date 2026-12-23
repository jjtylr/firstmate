#!/usr/bin/env bash
# Behavior tests for bin/fm-claude-account-quota.sh: each account declared in
# config/claude-accounts is measured under its own CLAUDE_CONFIG_DIR and its
# quota facts and uncertainty are printed, never a choice.
#
# A fake quota-axi answers from <root>/quota.json, the way the real
# --profile-only read answers from that root's own credential file, and logs
# the root and arguments of every read. Without --profile-only it answers from
# the QUOTA_AXI_SNAPSHOT file, the way a 1Password token entry is read from its
# usage snapshot. Stub security, op, and curl stand in front of the real ones,
# so no case can reach a real token or spend a request.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-account-quota)
TOOL="$ROOT/bin/fm-claude-account-quota.sh"
CAPTURE="$ROOT/bin/fm-account-usage-capture.sh"
COLLECT="$ROOT/bin/fm-account-usage-collect.sh"
ACCT2=op://firstmate/claude-account-2/credential
ACCT2_SLUG=op-firstmate-claude-account-2-credential

# new_case <name> -> sets CASE HOME_DIR FAKEBIN
new_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  FAKEBIN="$CASE/fakebin"
  mkdir -p "$HOME_DIR/config" "$FAKEBIN" "$CASE/user-home"
  cat > "$FAKEBIN/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s %s %s token=%s securestorage=%s fmaccount=%s\n' "\${CLAUDE_CONFIG_DIR-unset}" "\${QUOTA_AXI_SNAPSHOT-unset}" "\$*" \
  "\${CLAUDE_CODE_OAUTH_TOKEN-unset}" "\${CLAUDE_SECURESTORAGE_CONFIG_DIR-unset}" "\${FM_CLAUDE_ACCOUNT-unset}" >> '$CASE/reads'
if [ "\$*" = '--provider claude --json' ]; then
  [ -f "\$QUOTA_AXI_SNAPSHOT" ] || exit 1
  jq '{schemaVersion: 5, providers: [.providers[] | {provider, quotaSemantics: {status: "known",
    effectiveAvailability: [{scope: "all_models", status: "known",
      effectivePercentRemaining: ([.windows[].percentRemaining] | min),
      runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}]}}]}' "\$QUOTA_AXI_SNAPSHOT"
  exit
fi
if [ "\$*" = '--provider claude --json --no-credential-refresh' ]; then
  # The ambient read: answers from the stand-in Keychain login, if any.
  [ -f "\$HOME/keychain.json" ] || exit 1
  cat "\$HOME/keychain.json"
  exit
fi
[ ! -f "\$CLAUDE_CONFIG_DIR/sleep" ] || sleep "\$(cat "\$CLAUDE_CONFIG_DIR/sleep")"
[ -f "\$CLAUDE_CONFIG_DIR/quota.json" ] || exit 1
cat "\$CLAUDE_CONFIG_DIR/quota.json"
[ ! -f "\$CLAUDE_CONFIG_DIR/exit-1" ] || exit 1
SH
  chmod +x "$FAKEBIN/quota-axi"
  # The token path's stubs fail by default and log every call.
  printf '#!/bin/sh\necho call >> "%s/security.calls"\nexit 1\n' "$CASE" > "$FAKEBIN/security"
  printf '#!/bin/sh\necho stub-oauth-value\n' > "$FAKEBIN/op"
  printf '#!/bin/sh\necho call >> "%s/curl.calls"\nexit 7\n' "$CASE" > "$FAKEBIN/curl"
  chmod +x "$FAKEBIN/security" "$FAKEBIN/op" "$FAKEBIN/curl"
}

# token_reading <five-used> <week-used> [age-seconds]: record a reading for the
# token account as its session's status line would, aged by the given seconds,
# then run the collector so its snapshot is written.
token_reading() {
  local now dir="$CASE/usage" f tmp
  now=$(date +%s)
  jq -cn --argjson f "$1" --argjson w "$2" --argjson now "$now" '{session_id: "s-two",
    rate_limits: {five_hour: {used_percentage: $f, resets_at: ($now + 9000)},
                  seven_day: {used_percentage: $w, resets_at: ($now + 90000)}}}' |
    FM_ACCOUNT_USAGE_DIR="$dir" FM_CLAUDE_ACCOUNT="$ACCT2" "$CAPTURE"
  f="$dir/captures/s-two.json"
  tmp=$(jq -c --argjson t "$((now - ${3:-0}))" '.captured_at = $t' "$f") && printf '%s\n' "$tmp" > "$f"
  FM_ACCOUNT_USAGE_DIR="$dir" "$COLLECT" run || fail "the collector should run"
}

# token_read_succeeds <five-utilization> <week-utilization>: the stub token
# path now answers, and curl returns those rate-limit headers.
token_read_succeeds() {
  local now
  now=$(date +%s)
  printf '#!/bin/sh\necho service-key\n' > "$FAKEBIN/security"
  cat > "$FAKEBIN/curl" <<SH
#!/bin/sh
echo call >> '$CASE/curl.calls'
cat > /dev/null
printf 'HTTP/2 200\r\nanthropic-ratelimit-unified-5h-utilization: $1\r\nanthropic-ratelimit-unified-5h-reset: $((now + 9000))\r\nanthropic-ratelimit-unified-7d-utilization: $2\r\nanthropic-ratelimit-unified-7d-reset: $((now + 90000))\r\n\r\n'
SH
}

# account <dir> <all_models-percent> <all_models-spendPriority> [runway] [model-scope-spendPriority] [usableRunwaySeconds]
# A Claude root whose profile-only read reports these numbers.
account() {
  local dir=$1 pct=$2 sp=$3 runway=${4:-through_reset} model_sp=${5:-} seconds=${6:-}
  mkdir -p "$dir"
  jq -n --argjson pct "$pct" --argjson sp "$sp" --arg runway "$runway" --arg model_sp "$model_sp" --arg seconds "$seconds" '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      quotaSemantics: {
        status: "known",
        effectiveAvailability: ([
          {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
           runway: ({status: $runway} + (if $seconds == "" then {} else {usableRunwaySeconds: ($seconds | tonumber), projectionConfidence: "established"} end)),
           selection: {spendPriority: $sp}}
        ] + (if $model_sp == "" then [] else [
          {scope: "model:opus", status: "known", effectivePercentRemaining: 50,
           runway: {status: "through_reset"}, selection: {spendPriority: ($model_sp | tonumber)}}
        ] end))
      }
    }]
  }' > "$dir/quota.json"
}

# windowed_account <file> <percent> <reset-1> [reset-2]: a snapshot whose
# all_models scope is limited by one or two windows with those reset times.
# Two windows the scope does not name reset one earlier (five_hour) and one
# later (seven_day_sonnet) than any limiting window, so a reset taken from the
# wrong windows shows in the row.
windowed_account() {
  mkdir -p "$(dirname "$1")"
  jq -n --argjson pct "$2" --arg r1 "$3" --arg r2 "${4:-}" '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      windows: ([{id: "seven_day", resetsAt: $r1}] + (if $r2 == "" then [] else [{id: "seven_day_opus", resetsAt: $r2}] end)
        + [{id: "five_hour", resetsAt: "2030-01-01T05:00:00Z"}, {id: "seven_day_sonnet", resetsAt: "2030-01-09T00:00:00Z"}]),
      quotaSemantics: {
        status: "known",
        effectiveAvailability: [
          {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
           limitingWindowIds: (["seven_day"] + (if $r2 == "" then [] else ["seven_day_opus"] end)),
           runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}
        ]
      }
    }]
  }' > "$1"
}

# signed_out_account <dir>: a root whose credential file quota-axi reads as
# signed out, the way a stale ~/.claude/.credentials.json reads.
signed_out_account() {
  mkdir -p "$1"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude",
    state: {status: "auth_required", error: "Claude sign-in required"},
    quotaSemantics: {status: "unknown", effectiveAvailability: []}}]}' > "$1/quota.json"
  : > "$1/exit-1"
}

# rate_limited_account <dir>: a root whose read the vendor rate-limits, which
# quota-axi reports with exit 1 and a snapshot naming that state.
rate_limited_account() {
  mkdir -p "$1"
  jq -n '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      state: {status: "rate_limited", error: "Claude quota endpoint rate limited"},
      quotaSemantics: {status: "unknown", effectiveAvailability: []}
    }]
  }' > "$1/quota.json"
  : > "$1/exit-1"
}

# RUN_ENV holds extra space-separated NAME=value pairs for the tool's environment.
run_tool() {
  # shellcheck disable=SC2086  # RUN_ENV is split into separate assignments.
  env -i HOME="$CASE/user-home" PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" \
    FM_ACCOUNT_USAGE_DIR="$CASE/usage" CLAUDE_CODE_OAUTH_TOKEN=ambient-token \
    QUOTA_AXI_SNAPSHOT="$CASE/shared-fixture.json" ${RUN_ENV:-} "$TOOL" "$@" 2>&1
}

assert_no_choice() {
  assert_not_contains "$1" "--account" "the tool must not print a chosen account"
  assert_not_contains "$1" "status: " "the tool must not print a verdict status"
  assert_not_contains "$1" "eligible" "the tool must not judge eligibility"
}

test_two_accounts_print_their_own_rows() {
  local out rc
  new_case two
  account "$CASE/a" 70 0.2
  account "$CASE/b" 60 0.5
  printf '%s\n%s\n' "$CASE/a" "$CASE/b" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "measuring two declared accounts should succeed: $out"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2  runway=through_reset" "account a's own row should be shown"
  assert_contains "$out" "row: $CASE/b  root=$CASE/b  scope=all_models  status=known  remaining=60%  spendPriority=0.5  runway=through_reset" "account b's own row should be shown"
  assert_no_choice "$out"
  assert_grep "$CASE/a unset --provider claude --profile-only --json" "$CASE/reads" "account a should be read in isolation under its own root"
  assert_grep "$CASE/b unset --provider claude --profile-only --json" "$CASE/reads" "account b should be read in isolation under its own root"
  pass "each declared account prints its own quota row, read under its own root"
}

test_the_model_scope_is_printed() {
  local out
  new_case model
  account "$CASE/a" 70 0.2 through_reset 0.9
  printf '%s\n' "$CASE/a" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool --model opus)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2" "the all_models scope applies to the model"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=model:opus  status=known  remaining=50%  spendPriority=0.9" "the model scope should be printed"
  out=$(run_tool)
  assert_not_contains "$out" "scope=model:opus" "a model scope does not apply without --model"
  assert_no_choice "$out"
  pass "a model-specific scope is printed only for that model"
}

test_exhausted_and_unreadable_accounts_print_facts() {
  local out
  new_case gates
  account "$CASE/spent" 0 0.9
  account "$CASE/dry" 40 0.8 exhausted_now
  mkdir -p "$CASE/unread"
  printf '%s\n' "$CASE/spent" "$CASE/dry" "$CASE/unread" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/spent  root=$CASE/spent  scope=all_models  status=known  remaining=0%  spendPriority=0.9  runway=through_reset" "a 0% account prints its facts"
  assert_contains "$out" "row: $CASE/dry  root=$CASE/dry  scope=all_models  status=known  remaining=40%  spendPriority=0.8  runway=exhausted_now" "an exhausted account prints its runway"
  assert_contains "$out" "row: $CASE/unread  root=$CASE/unread  uncertainty: quota-axi could not read this account" "an unreadable account is disclosed uncertainty"
  assert_no_choice "$out"
  pass "exhausted, 0%, and unreadable accounts print facts and uncertainty without a verdict"
}

test_the_claude_read_timeout_is_honored() {
  local out
  new_case timeout
  account "$CASE/slow" 70 0.2
  printf '3\n' > "$CASE/slow/sleep"
  printf '%s\n' "$CASE/slow" > "$HOME_DIR/config/claude-accounts"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  uncertainty: quota-axi could not read this account" \
    "a read slower than FM_CLAUDE_ACCOUNT_QUOTA_SECONDS should be cut off as unreadable"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1 FM_ACCOUNT_QUOTA_SECONDS=10" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  scope=all_models  status=known  remaining=70%" \
    "FM_ACCOUNT_QUOTA_SECONDS should take precedence over FM_CLAUDE_ACCOUNT_QUOTA_SECONDS"
  pass "FM_CLAUDE_ACCOUNT_QUOTA_SECONDS bounds a Claude read unless FM_ACCOUNT_QUOTA_SECONDS overrides it"
}

test_projected_runway_prints_its_seconds() {
  local out
  new_case runway
  account "$CASE/long" 80 0.4 projected_exhaustion "" 241920
  account "$CASE/short" 30 0.9 projected_exhaustion "" 2700
  account "$CASE/unknown" 50 0.5 projected_exhaustion
  printf '%s\n' "$CASE/long" "$CASE/short" "$CASE/unknown" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/long  root=$CASE/long  scope=all_models  status=known  remaining=80%  spendPriority=0.4  runway=projected_exhaustion  usableRunwaySeconds=241920  confidence=established" \
    "a projected exhaustion should carry its runway seconds"
  assert_contains "$out" "row: $CASE/short  root=$CASE/short  scope=all_models  status=known  remaining=30%  spendPriority=0.9  runway=projected_exhaustion  usableRunwaySeconds=2700  confidence=established" \
    "each account should carry its own runway seconds"
  assert_contains "$out" "row: $CASE/unknown  root=$CASE/unknown  scope=all_models  status=known  remaining=50%  spendPriority=0.5  runway=projected_exhaustion  usableRunwaySeconds=-" \
    "a projection without seconds should show that it is missing"
  assert_not_contains "$out" "runway=through_reset  usableRunwaySeconds" "through_reset carries no runway seconds"
  assert_no_choice "$out"
  pass "a projected exhaustion prints each account's own runway seconds and confidence without a verdict"
}

test_a_rate_limited_account_names_the_vendor_reason() {
  local out
  new_case rate-limited
  rate_limited_account "$CASE/limited"
  printf '%s\n' "$CASE/limited" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/limited  root=$CASE/limited  uncertainty: quota unknown (rate_limited: Claude quota endpoint rate limited)" \
    "a rate-limited read should keep quota-axi's own reason, not report an unreadable account"
  assert_not_contains "$out" "could not read" "a rate-limited snapshot is not an unreadable root"
  assert_no_choice "$out"
  pass "a rate-limited account names the vendor's reason"
}

test_ordinary_is_measured_from_the_default_root() {
  local out
  new_case ordinary
  account "$CASE/user-home/.claude" 50 0.3
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=50%  spendPriority=0.3" "the ordinary account should be measurable"
  assert_no_choice "$out"
  assert_grep "$CASE/user-home/.claude unset" "$CASE/reads" "ordinary should be read from ~/.claude"
  pass "ordinary is measured from the default ~/.claude root"
}

test_each_scope_row_carries_its_latest_reset() {
  local out
  new_case resets
  windowed_account "$CASE/a/quota.json" 40 2030-01-03T12:00:00Z 2030-01-05T08:00:00.000Z
  windowed_account "$CASE/b/quota.json" 30 2030-01-04T09:30:00Z
  account "$CASE/c" 50 0.5
  printf '%s\n' "$CASE/a" "$CASE/b" "$CASE/c" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=40%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-05T08:00:00Z" \
    "two limiting windows give the later reset"
  assert_contains "$out" "row: $CASE/b  root=$CASE/b  scope=all_models  status=known  remaining=30%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-04T09:30:00Z" \
    "one limiting window gives its own reset, not another window's"
  assert_contains "$out" "row: $CASE/c  root=$CASE/c  scope=all_models  status=known  remaining=50%  spendPriority=0.5  runway=through_reset  resetsAt=-" \
    "a scope with no limiting window shows no reset"
  assert_no_choice "$out"
  pass "each scope row carries the latest reset among its limiting windows"
}

test_each_scope_takes_only_its_own_limiting_windows() {
  local out
  new_case scope-resets
  mkdir -p "$CASE/a" "$CASE/p"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude",
    windows: [{id: "seven_day", resetsAt: "2030-01-03T12:00:00Z"}, {id: "seven_day_opus", resetsAt: "2030-01-06T00:00:00Z"},
              {id: "five_hour", resetsAt: "2030-01-01T05:00:00Z"}],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known", effectivePercentRemaining: 40, limitingWindowIds: ["seven_day"],
       runway: {status: "through_reset"}, selection: {spendPriority: 0.5}},
      {scope: "model:opus", status: "known", effectivePercentRemaining: 20, limitingWindowIds: ["five_hour"],
       runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}]}}]}' > "$CASE/a/quota.json"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude",
    windows: [{id: "seven_day", resetsAt: "2030-01-04T09:30:00Z"}, {id: "seven_day_opus", resetsAt: "2030-01-08T00:00:00Z"}],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_products", status: "known", effectivePercentRemaining: 30, limitingWindowIds: ["seven_day"],
       runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}]}}]}' > "$CASE/p/quota.json"
  printf '%s\n' "$CASE/a" "$CASE/p" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool --model opus)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=40%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-03T12:00:00Z" \
    "the account-wide scope takes its own limiting window, not the later model window"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=model:opus  status=known  remaining=20%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-01T05:00:00Z" \
    "a model scope takes its own limiting window, not the account-wide one"
  assert_contains "$out" "row: $CASE/p  root=$CASE/p  scope=all_products  status=known  remaining=30%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-04T09:30:00Z" \
    "an all_products scope carries its own limiting window's reset"
  pass "each scope's reset comes only from the windows its own limitingWindowIds name"
}

test_ordinary_in_the_keychain_is_read_as_the_ambient_account() {
  local out
  new_case ordinary-keychain
  signed_out_account "$CASE/user-home/.claude"
  windowed_account "$CASE/user-home/keychain.json" 12 2030-01-03T12:00:00Z
  account "$CASE/b" 60 0.5
  printf '%s\n' ordinary "$CASE/b" > "$HOME_DIR/config/claude-accounts"
  out=$(RUN_ENV="CLAUDE_CONFIG_DIR=$CASE/b CLAUDE_SECURESTORAGE_CONFIG_DIR=$CASE/b FM_CLAUDE_ACCOUNT=$CASE/b" run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=12%  spendPriority=0.5  runway=through_reset  resetsAt=2030-01-03T12:00:00Z" \
    "an ordinary login kept in the Keychain should be measured by the ambient read"
  assert_not_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  uncertainty" "the measured ambient read replaces the signed-out file's reason"
  assert_grep "unset unset --provider claude --json --no-credential-refresh token=unset securestorage=unset fmaccount=unset" "$CASE/reads" \
    "the ambient read names no profile, no snapshot and no environment token, and refreshes nothing"
  assert_equals 1 "$(grep -c -- '--no-credential-refresh' "$CASE/reads")" "only ordinary gets the ambient read"
  assert_no_grep "allow-keychain-prompt" "$CASE/reads" "the ambient read must never prompt for the Keychain"
  assert_no_grep "allow-claude-inference" "$CASE/reads" "the ambient read must never spend inference"
  assert_no_choice "$out"
  pass "an ordinary login kept in the Keychain is read as the ambient account, with no token in its environment"
}

test_ordinary_without_a_keychain_grant_stays_unmeasured() {
  local out
  new_case ordinary-no-grant
  signed_out_account "$CASE/user-home/.claude"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude",
    state: {status: "unavailable", error: "keychain_access_required"},
    quotaSemantics: {status: "unknown", effectiveAvailability: []}}]}' > "$CASE/user-home/keychain.json"
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  uncertainty: quota unknown (unavailable: keychain_access_required)" \
    "without a Keychain grant the ordinary row keeps quota-axi's own reason"
  assert_not_contains "$out" "scope=" "no numbers are invented"
  rm "$CASE/user-home/keychain.json"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  uncertainty: quota unknown (auth_required: Claude sign-in required)" \
    "an ambient read that prints nothing keeps the profile read's reason"
  pass "an ordinary account the ambient read cannot measure stays unmeasured with its reason"
}

test_a_rate_limited_ordinary_is_not_read_twice() {
  local out
  new_case ordinary-rate-limited
  signed_out_account "$CASE/user-home/.claude"
  windowed_account "$CASE/user-home/keychain.json" 50 2030-01-03T12:00:00Z
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  # The same home, first signed out: the ambient read answers.
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=50%" \
    "a signed-out credential file is read again as the ambient account"
  assert_equals 1 "$(grep -c -- '--no-credential-refresh' "$CASE/reads")" "the signed-out read is followed by one ambient read"
  # Then rate-limited: the vendor would only refuse a second read too.
  rm -f "$CASE/user-home/.claude/exit-1"
  rate_limited_account "$CASE/user-home/.claude"
  out=$(run_tool)
  assert_contains "$out" "uncertainty: quota unknown (rate_limited: Claude quota endpoint rate limited)" "the vendor's rate limit is kept"
  assert_not_contains "$out" "remaining=50%" "the ambient reading does not stand in for a rate-limited one"
  assert_equals 1 "$(grep -c -- '--no-credential-refresh' "$CASE/reads")" "a rate-limited ordinary read is not repeated"
  pass "a rate-limited ordinary read is not repeated as an ambient read, while a signed-out one is"
}

test_token_entry_reads_its_fresh_snapshot() {
  local out snap attempt
  new_case token-fresh
  account "$CASE/user-home/.claude" 50 0.3
  printf '%s\n' "$ACCT2" 'default ordinary' > "$HOME_DIR/config/claude-accounts"
  token_reading 36 45 600
  snap="$CASE/usage/snapshots/$ACCT2_SLUG.json"
  for attempt in 1 2; do
    out=$(run_tool)
    assert_contains "$out" "row: $ACCT2  root=$snap  scope=all_models  status=known  remaining=55%  spendPriority=0.5  runway=through_reset" \
      "a token entry should print the same rows as any other entry, from its own snapshot"
    assert_contains "$out" "row: $ACCT2  root=$snap  uncertainty: number not checked live at this dispatch (fallback read: " \
      "a refused live read is disclosed even for a ten-minute-old reading (dispatch $attempt)"
  done
  assert_contains "$out" "(fallback read: limited)" "a retry inside ten minutes still says the number was not checked live"
  assert_not_contains "$out" "unmeasured" "a token entry is no longer unmeasured"
  assert_contains "$out" 'row: ordinary' 'other entries should still be measured'
  assert_grep " $snap --provider claude --json token=unset" "$CASE/reads" \
    "the token entry is read from its snapshot alone, with no environment token"
  if grep -q "^$CASE/user-home/.claude $snap" "$CASE/reads"; then
    fail "the snapshot read must not use the ordinary Claude config"
  fi
  assert_equals 1 "$(wc -l < "$CASE/security.calls" | tr -d ' ')" "a fresh session reading still gets one live read attempt"
  assert_absent "$CASE/curl.calls" "a failed token fetch spends no request"
  assert_no_choice "$out"
  pass "a token entry with a fresh session reading still gets a live read, and a refused one is disclosed on every retry"
}

test_token_entry_five_hour_only_reply_is_uncertain() {
  local out attempt now
  new_case token-five-only
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  token_reading 36 45 600
  token_read_succeeds 0.5 0.7
  now=$(date +%s)
  cat > "$FAKEBIN/curl" <<SH
#!/bin/sh
echo call >> '$CASE/curl.calls'
cat > /dev/null
printf 'HTTP/2 200\r\nanthropic-ratelimit-unified-5h-utilization: 0.5\r\nanthropic-ratelimit-unified-5h-reset: $((now + 9000))\r\n\r\n'
SH
  chmod +x "$FAKEBIN/curl"
  for attempt in 1 2; do
    out=$(run_tool)
    assert_contains "$out" "uncertainty: number not checked live at this dispatch (fallback read: " \
      "a reply without the weekly window is disclosed (dispatch $attempt)"
  done
  assert_contains "$out" "(fallback read: limited)" "and so is the retry inside ten minutes"
  assert_equals 1 "$(wc -l < "$CASE/curl.calls" | tr -d ' ')" "one request in ten minutes"
  assert_no_lingering_token "$CASE"
  pass "a live read that carried no weekly window is disclosed as uncertainty on every retry"
}

test_token_entry_first_sight_reaches_dispatch_through_the_live_read() {
  local out now
  new_case token-first-sight
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  now=$(date +%s)
  # A session saw its number change to 3%: the confirmed reading.
  token_reading 36 2 0
  token_reading 36 3 0
  # A new session's first sight shows the account full; the merge cannot tell it from a cached line.
  jq -cn --argjson now "$now" '{session_id: "s-new",
    rate_limits: {five_hour: {used_percentage: 36, resets_at: ($now + 9000)},
                  seven_day: {used_percentage: 100, resets_at: ($now + 90000)}}}' |
    FM_ACCOUNT_USAGE_DIR="$CASE/usage" FM_CLAUDE_ACCOUNT="$ACCT2" "$CAPTURE"
  FM_ACCOUNT_USAGE_DIR="$CASE/usage" "$COLLECT" run || fail "the collector should run"
  assert_equals 3 "$(jq -r --arg a "$ACCT2" '.accounts[$a].seven_day.used' "$CASE/usage/latest.json")" \
    "between dispatches the confirmed number stays"
  token_read_succeeds 0.36 1.0
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  scope=all_models  status=known  remaining=0%" \
    "the live read at dispatch shows the account full"
  assert_not_contains "$out" "uncertainty" "a live read leaves nothing uncertain"
  assert_no_lingering_token "$CASE"
  pass "a genuine full first sight behind a confirmed low reading reaches dispatch through the live read"
}

test_token_entry_held_collector_keeps_the_uncertainty() {
  local out snap attempt
  new_case token-held-collector
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  snap="$CASE/usage/snapshots/$ACCT2_SLUG.json"
  token_reading 36 3 0
  # Another collector run has merged these inputs and still holds the lock.
  mkdir "$CASE/usage/.collect.lock"
  token_read_succeeds 0.36 1.0
  for attempt in 1 2; do
    out=$(run_tool)
    assert_contains "$out" "row: $ACCT2  root=$snap  scope=all_models  status=known  remaining=64%" \
      "the snapshot still holds the older number (dispatch $attempt)"
    assert_contains "$out" "row: $ACCT2  root=$snap  uncertainty: number not checked live at this dispatch (fallback read: " \
      "a live read the snapshot does not carry yet is not called checked (dispatch $attempt)"
  done
  assert_contains "$out" "(fallback read: limited)" "the throttled retry still says the number was not checked live"
  assert_equals 1 "$(wc -l < "$CASE/curl.calls" | tr -d ' ')" "one request in ten minutes"
  rmdir "$CASE/usage/.collect.lock"
  FM_ACCOUNT_USAGE_DIR="$CASE/usage" "$COLLECT" run || fail "the collector should run"
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$snap  scope=all_models  status=known  remaining=0%" \
    "once a collector run carries the live reading, dispatch shows it"
  assert_not_contains "$out" "uncertainty" "and then calls it checked"
  assert_equals 1 "$(wc -l < "$CASE/curl.calls" | tr -d ' ')" "still one request"
  assert_no_lingering_token "$CASE"
  pass "a live read is called checked only once the snapshot dispatch reads carries it"
}

test_token_entry_collector_failure_after_the_live_read_keeps_the_uncertainty() {
  local out attempt
  new_case token-collector-fails
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  token_reading 36 3 0
  # The collector now fails after it has merged: it cannot append its history.
  rm -f "$CASE/usage/history.jsonl"
  mkdir "$CASE/usage/history.jsonl"
  token_read_succeeds 0.36 1.0
  for attempt in 1 2; do
    out=$(run_tool)
    assert_contains "$out" "uncertainty: number not checked live at this dispatch (fallback read: " \
      "a live read whose collector run failed is not called checked (dispatch $attempt)"
  done
  assert_contains "$out" "(fallback read: limited)" "nor is it on the throttled retry"
  assert_equals 1 "$(wc -l < "$CASE/curl.calls" | tr -d ' ')" "one request in ten minutes"
  assert_no_lingering_token "$CASE"
  pass "a live read recorded before the collector failed keeps its uncertainty on every retry"
}

test_token_entries_sharing_a_file_name_never_share_a_number() {
  local out other=op://firstmate-claude/account-2/credential snap
  new_case token-collision
  printf '%s\n' "$ACCT2" "$other" > "$HOME_DIR/config/claude-accounts"
  snap="$CASE/usage/snapshots/$ACCT2_SLUG.json"
  token_reading 36 45 0
  token_read_succeeds 0.36 0.45
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$snap  scope=all_models  status=known  remaining=55%" \
    "the account the reading came from shows it"
  assert_not_contains "$out" "row: $other  root=$snap  scope=" "the other account never shows that number"
  assert_contains "$out" "row: $other  root=$snap  uncertainty: " "the other account is disclosed as uncertain"
  assert_contains "$out" "belongs to another account" "the uncertainty names the shared file"
  assert_no_lingering_token "$CASE"
  pass "two references that shorten to one file name never use each other's reading"
}

test_token_entry_unparseable_snapshot_keeps_the_fallback_reason() {
  local out
  new_case token-broken-snapshot
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  token_reading 36 45 0
  printf 'not json\n' > "$CASE/usage/snapshots/$ACCT2_SLUG.json"
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  uncertainty: " \
    "an unparseable snapshot is uncertainty"
  assert_contains "$out" "(fallback read: failed: Claude account $ACCT2: login Keychain item" \
    "and still says why the live read did not happen"
  assert_not_contains "$out" "scope=" "no number is shown"
  pass "an unparseable snapshot keeps the fallback's reason in its uncertainty"
}

test_token_entry_flags_a_stale_reading_with_its_age() {
  local out
  new_case token-stale
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  token_reading 36 45 7500
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  uncertainty: reading is 2h5m old" \
    "a reading over 30 minutes old should carry an uncertainty row naming its age"
  assert_contains "$out" "(fallback read: failed: Claude account $ACCT2: login Keychain item" \
    "the uncertainty should say why the fallback read did not refresh it"
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  scope=all_models  status=known  remaining=55%" \
    "the stale reading's numbers are still printed"
  assert_grep call "$CASE/security.calls" "a stale reading should attempt the fallback read"
  assert_absent "$CASE/curl.calls" "a failed token fetch spends no request"
  assert_no_lingering_token "$CASE"
  pass "a stale token reading prints its age and the fallback's outcome as uncertainty"
}

test_token_entry_is_refreshed_by_the_fallback_read() {
  local out
  new_case token-refresh
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  token_reading 36 45 7500
  token_read_succeeds 0.5 0.7
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  scope=all_models  status=known  remaining=30%" \
    "the fallback's reading should reach the snapshot dispatch reads"
  assert_not_contains "$out" "uncertainty" "a refreshed reading is current"
  out=$(run_tool)
  assert_equals 1 "$(wc -l < "$CASE/curl.calls" | tr -d ' ')" "a second dispatch right after shares the first read"
  assert_no_lingering_token "$CASE"
  pass "a stale token reading is refreshed by one fallback read before dispatch reads it"
}

test_token_entry_without_a_reading_is_uncertain() {
  local out
  new_case token-missing
  printf '%s\n' "$ACCT2" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $ACCT2  root=$CASE/usage/snapshots/$ACCT2_SLUG.json  uncertainty: no usage reading for this account yet (fallback read: failed:" \
    "a token entry with no snapshot should be disclosed uncertainty"
  assert_not_contains "$out" "scope=" "no numbers are invented for it"
  if [ -f "$CASE/reads" ] && grep -q -- "--provider claude --json" "$CASE/reads"; then
    fail "with no snapshot, quota-axi must not be asked to read one"
  fi
  assert_no_choice "$out"
  pass "a token entry with no reading at all is disclosed uncertainty"
}

# assert_no_lingering_token <case>: no file the case wrote holds the stub token.
assert_no_lingering_token() {
  if grep -rq stub-oauth-value "$1/usage" 2>/dev/null; then
    fail "the token must never be written to the usage folder"
  fi
}

test_absent_or_malformed_lists_refuse() {
  local out rc
  new_case refuse
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "an absent list must refuse"
  assert_contains "$out" "declares no config/claude-accounts" "the refusal should name the missing list"
  printf 'relative\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "a malformed list must refuse"
  assert_contains "$out" "config/claude-accounts must hold one account per line" "the refusal should name the format"
  assert_absent "$CASE/reads" "a refused list must not read any quota"
  pass "an absent or malformed list refuses before any quota read"
}

test_two_accounts_print_their_own_rows
test_the_model_scope_is_printed
test_exhausted_and_unreadable_accounts_print_facts
test_the_claude_read_timeout_is_honored
test_projected_runway_prints_its_seconds
test_a_rate_limited_account_names_the_vendor_reason
test_ordinary_is_measured_from_the_default_root
test_each_scope_row_carries_its_latest_reset
test_each_scope_takes_only_its_own_limiting_windows
test_ordinary_in_the_keychain_is_read_as_the_ambient_account
test_ordinary_without_a_keychain_grant_stays_unmeasured
test_a_rate_limited_ordinary_is_not_read_twice
test_token_entry_reads_its_fresh_snapshot
test_token_entry_five_hour_only_reply_is_uncertain
test_token_entry_first_sight_reaches_dispatch_through_the_live_read
test_token_entry_held_collector_keeps_the_uncertainty
test_token_entry_collector_failure_after_the_live_read_keeps_the_uncertainty
test_token_entries_sharing_a_file_name_never_share_a_number
test_token_entry_unparseable_snapshot_keeps_the_fallback_reason
test_token_entry_flags_a_stale_reading_with_its_age
test_token_entry_is_refreshed_by_the_fallback_read
test_token_entry_without_a_reading_is_uncertain
test_absent_or_malformed_lists_refuse

echo "# all fm-claude-account-quota tests passed"
