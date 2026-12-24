#!/usr/bin/env bash
# Behavior tests for the Claude limits gate (bin/fm-claude-limits-lib.sh and
# bin/fm-claude-limits.sh).
#
# Decide cases: a `claude-account-quota:` block, as bin/fm-claude-account-quota.sh
# prints it, is turned into readings by fm_claude_limits_readings and judged by
# fm_claude_limits_decide against a fixed clock.
#
# Tick and gate cases: bin/fm-claude-limits.sh tick runs in temporary homes on a
# moved clock (FM_CLAUDE_LIMITS_NOW), with a stand-in quota-axi that answers
# from each account root's quota.json and a stand-in claude whose sign-in check
# fails for a root holding signed-out. Nothing here reads a real account.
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
  assert_equals low "$(field state "$out")" "no environment variable moves the line: $out"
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

# --- tick and gate cases ---------------------------------------------------

TMP_ROOT=$(fm_test_tmproot fm-claude-limits)
TICK="$ROOT/bin/fm-claude-limits.sh"

# new_home <name> -> sets H (the home), A and B (two declared account roots).
new_home() {
  H="$TMP_ROOT/$1"
  A="$H/acct/a"
  B="$H/acct/b"
  mkdir -p "$H/config" "$H/state" "$H/data" "$H/fakebin" "$H/user-home" "$A" "$B"
  printf '%s\n%s\n' "$A" "$B" > "$H/config/claude-accounts"
  cat > "$H/fakebin/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$H/reads'
if [ "\$*" = '--provider claude --json --no-credential-refresh' ]; then
  # The ambient read of the ordinary login: the stand-in Keychain, if any.
  [ -f "\$HOME/keychain.json" ] || exit 1
  cat "\$HOME/keychain.json"
  exit
fi
[ -f "\$CLAUDE_CONFIG_DIR/quota.json" ] || exit 1
cat "\$CLAUDE_CONFIG_DIR/quota.json"
[ ! -f "\$CLAUDE_CONFIG_DIR/exit-1" ] || exit 1
SH
  cat > "$H/fakebin/claude" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$H/signins'
[ "\$*" = "auth status" ] || exit 2
[ ! -e "\${CLAUDE_CONFIG_DIR:-/nonexistent}/signed-out" ]
SH
  # Any other tool a read could reach is logged, so a case can prove none ran.
  for tool in op security curl; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/other-calls"\nexit 1\n' "$tool" "$H" > "$H/fakebin/$tool"
  done
  chmod +x "$H/fakebin/"*
}

# reading <root> <percent> <reset>: that root's account-wide reading, limited
# by one weekly window that resets at <reset>.
reading() {
  jq -n --argjson pct "$2" --arg r "$3" '{schemaVersion: 5, providers: [{provider: "claude",
    windows: [{id: "seven_day", resetsAt: $r}],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
       limitingWindowIds: ["seven_day"], runway: {status: "through_reset"},
       selection: {spendPriority: 0.5}}]}}]}' > "$1/quota.json"
}

# tick <now> [home]: one tick of <home> (default H) at <now>. HOME is the
# home's own user-home, so the ordinary account's root is its .claude.
tick() {
  local home=${2:-$H}
  HOME="$home/user-home" PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CLAUDE_LIMITS_NOW="$1" "$TICK" tick
}

# exception <from> <until> <line> <holds>: write the home's dated rule file.
exception() {
  printf '# a dated rule for this test home\nfrom=%s\nuntil=%s\nline=%s\nholds=%s\n' "$1" "$2" "$3" "$4" \
    > "$H/config/claude-limits-exception"
}

gate_field() { jq -r ".$1 | if . == null then \"null\" else tostring end" "$H/state/claude-limits.json"; }
read_count() { [ -f "$H/reads" ] && wc -l < "$H/reads" | tr -d ' ' || echo 0; }
gate() { fm_claude_limits_gate "$H/state" "$H/config" "$1"; }
iso() { jq -rn --argjson t "$1" '$t | todate'; }
# wake_count: the degraded (unknown) wakes; notice_wakes: the open and close ones.
wake_count() { [ -f "$H/state/.wake-queue" ] || { echo 0; return; }; grep -c 'claude-limits:unknown:' "$H/state/.wake-queue" || true; }
notice_wakes() { [ -f "$H/state/.wake-queue" ] || { echo 0; return; }; grep -Ec 'claude-limits:(open|close):' "$H/state/.wake-queue" || true; }
signin_count() { [ -f "$H/signins" ] && wc -l < "$H/signins" | tr -d ' ' || echo 0; }
account_field() { jq -r --arg a "$1" ".accounts[] | select(.account == \$a) | .$2 | tostring" "$H/state/claude-limits.json"; }

# listing <home>: every path under the home, with each file's checksum.
listing() {
  ( cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r p; do
      if [ -f "$p" ]; then printf '%s %s\n' "$p" "$(cksum < "$p")"; else printf '%s\n' "$p"; fi
    done )
}

test_tick_waits_for_next_check_and_reads_every_15_minutes() {
  new_home rhythm
  reading "$A" 40 "$LATER"
  reading "$B" 9 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals 2 "$(read_count)" "the first tick reads both accounts"
  assert_equals ok "$(gate_field state)" "one roomy account is ok"
  assert_equals "$((NOW + 900))" "$(gate_field next_check_at)" "the next read is 15 minutes away"
  local before signins
  before=$(listing "$H")
  signins=$(signin_count)
  tick "$((NOW + 899))" || fail "an early tick should exit 0"
  assert_equals 2 "$(read_count)" "a tick before next_check_at reads nothing"
  assert_equals "$NOW" "$(gate_field checked_at)" "a tick before next_check_at writes nothing"
  assert_equals "$before" "$(listing "$H")" "an early tick leaves the gate and every other file in the home unchanged"
  assert_equals "$signins" "$(signin_count)" "an early tick runs no sign-in check"
  [ ! -e "$H/other-calls" ] || fail "an early tick calls no other tool: $(cat "$H/other-calls")"
  tick "$((NOW + 900))" || fail "the due tick should run"
  assert_equals 4 "$(read_count)" "the tick reads again at 15 minutes"
  assert_equals "$((NOW + 900))" "$(gate_field checked_at)" "the due tick rewrites the gate"
  assert_equals go "$(gate "$((NOW + 900))")" "an ok gate reads go"
  pass "the tick reads nothing before next_check_at and reads again at 15 minutes"
}

test_tick_reads_every_5_minutes_in_the_hour_after_a_reset() {
  new_home after-reset
  reading "$A" 80 "$(iso "$((NOW - 600))")"
  reading "$B" 70 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals "$((NOW + 300))" "$(gate_field next_check_at)" "inside the hour after a reset the next read is 5 minutes away"
  tick "$((NOW + 300))" || fail "the tick should run"
  assert_equals 4 "$(read_count)" "the tick reads again at 5 minutes"
  tick "$((NOW + 3600))" || fail "the tick should run"
  assert_equals "$((NOW + 3600 + 900))" "$(gate_field next_check_at)" "past the hour the rhythm is 15 minutes again"
  pass "the tick reads every 5 minutes in the hour after a known reset"
}

test_low_then_reset_with_roomier_back_closes_the_episode() {
  local soon=$((NOW + 600))
  new_home low-ok
  reading "$A" 9 "$(iso "$soon")"
  reading "$B" 12 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "both under 15 is low"
  assert_equals 1 "$(gate_field episode)" "going low opens episode 1"
  assert_equals "$NOW" "$(gate_field low_since)" "low_since is the first low tick"
  assert_equals "$soon" "$(gate_field next_check_at)" "the next read is no later than the coming reset"
  assert_equals "low $(iso "$soon")" "$(gate "$NOW")" "a low gate reads low with the earliest reset"
  # The reset passes and account a is back at exactly the line, which is not low.
  reading "$A" 15 "$(iso "$((soon + 7 * 86400))")"
  tick "$soon" || fail "the tick should run"
  assert_equals ok "$(gate_field state)" "the roomier back at exactly 15 is ok"
  assert_equals 15 "$(gate_field best)" "the gate records the boundary reading"
  assert_equals null "$(gate_field low_since)" "ok closes the episode"
  assert_equals 1 "$(gate_field episode)" "closing keeps the episode number"
  assert_equals 0 "$(wake_count)" "low and ok send no degraded wake"
  pass "low, then a reset with the roomier back at 15 or more, goes ok and closes the episode"
}

test_low_then_reset_still_under_stays_low_with_the_new_reset() {
  local soon=$((NOW + 600)) next=$((NOW + 600 + 7 * 86400))
  new_home low-low
  reading "$A" 9 "$(iso "$soon")"
  reading "$B" 12 "$LATER"
  tick "$NOW" || fail "the tick should run"
  reading "$A" 5 "$(iso "$next")"
  tick "$soon" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "still under 15 after the reset stays low"
  assert_equals "$LATER" "$(gate_field reset)" "the gate takes the new earliest reset"
  assert_equals "$NOW" "$(gate_field low_since)" "the same episode keeps its low_since"
  assert_equals 1 "$(gate_field episode)" "no new episode opens"
  assert_equals "$(iso "$next")" "$(account_field "$A" resetsAt)" "the refreshed account records its newly reported reset"
  assert_equals 5 "$(account_field "$A" remaining)" "the refreshed account records its new reading"
  assert_equals "$soon" "$(account_field "$A" read_at)" "each reading's read_at is the moved tick time"
  assert_equals "$soon" "$(account_field "$B" read_at)" "the other account was read at the moved tick time too"
  pass "low, then a reset with the account still under 15, stays low with a new reset time"
}

test_low_then_no_fresh_read_after_the_reset_is_unknown_once() {
  local soon=$((NOW + 600))
  new_home low-unknown
  reading "$A" 9 "$(iso "$soon")"
  reading "$B" 12 "$LATER"
  tick "$NOW" || fail "the tick should run"
  rm -f "$A/quota.json"
  tick "$soon" || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "no fresh read after the reset is unknown"
  assert_equals "$NOW" "$(gate_field low_since)" "an unknown reading leaves the episode open"
  case "$(gate "$soon")" in unknown*) ;; *) fail "an unknown gate reads unknown: $(gate "$soon")" ;; esac
  assert_equals 1 "$(wake_count)" "the first unknown tick wakes firstmate once"
  tick "$((soon + 300))" || fail "the tick should run"
  assert_equals 1 "$(wake_count)" "a second unknown tick does not wake again"
  reading "$A" 100 "$(iso "$((soon + 7 * 86400))")"
  tick "$((soon + 600))" || fail "the tick should run"
  rm -f "$A/quota.json" "$B/quota.json"
  tick "$((soon + 1500))" || fail "the tick should run"
  assert_equals 2 "$(wake_count)" "unknown after a good reading wakes again"
  pass "low, then no fresh read after the reset, is unknown and wakes firstmate once per run"
}

test_a_signed_out_account_cannot_be_the_roomier() {
  new_home signed-out
  reading "$A" 90 "$LATER"
  reading "$B" 9 "$SOON"
  : > "$A/signed-out"
  tick "$NOW" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "an account that cannot launch is left out"
  assert_equals false "$(jq -r --arg a "$A" '.accounts[] | select(.account == $a) | .eligible' "$H/state/claude-limits.json")" \
    "the gate file records the failed sign-in check"
  pass "a signed-out account cannot be the roomier"
}

test_the_gate_reads_unknown_for_a_stale_missing_empty_or_invalid_file() {
  new_home gate-reader
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  case "$(gate "$NOW")" in "unknown no gate file") ;; *) fail "a missing file reads unknown: $(gate "$NOW")" ;; esac
  tick "$NOW" || fail "the tick should run"
  assert_equals "low $LATER" "$(gate "$((NOW + 1800))")" "a low gate file still reads while its readings are 30 minutes old"
  printf '{"state":"ok","checked_at":%s}\n' "$NOW" > "$H/state/claude-limits.json"
  assert_equals go "$(gate "$((NOW + 7200))")" "an ok gate file two hours old still reads"
  case "$(gate "$((NOW + 7201))")" in unknown*stale*) ;; *) fail "a gate file over two hours old reads unknown: $(gate "$((NOW + 7201))")" ;; esac
  : > "$H/state/claude-limits.json"
  case "$(gate "$NOW")" in unknown*) ;; *) fail "an empty file reads unknown" ;; esac
  printf '{"state": "low",' > "$H/state/claude-limits.json"
  case "$(gate "$NOW")" in unknown*JSON*) ;; *) fail "invalid JSON reads unknown: $(gate "$NOW")" ;; esac
  printf '{"state":"ok","checked_at":%s}\n{}\n' "$NOW" > "$H/state/claude-limits.json"
  case "$(gate "$NOW")" in unknown*) ;; *) fail "two documents read unknown" ;; esac
  printf '[]\n' > "$H/state/claude-limits.json"
  case "$(gate "$NOW")" in unknown*) ;; *) fail "a non-object reads unknown" ;; esac
  rm -f "$H/config/claude-accounts"
  case "$(gate "$NOW")" in unknown*declared*) ;; *) fail "a home with no account list reads unknown" ;; esac
  pass "a stale, missing, empty, or invalid gate file reads unknown"
}

test_the_tick_writes_only_its_own_file() {
  local before after
  new_home only-own
  reading "$A" 9 "$LATER"
  reading "$B" 40 "$LATER"
  before=$(listing "$H" | grep -v '^./reads' | grep -v '^./signins')
  tick "$NOW" || fail "the tick should run"
  after=$(listing "$H" | grep -v '^./reads' | grep -v '^./signins' | grep -v '^./state/claude-limits.json')
  assert_equals "$before" "$after" "the tick changes nothing in the home but its gate file"
  [ -s "$H/state/claude-limits.json" ] || fail "the tick should write its gate file"
  pass "the tick writes nothing but its own gate file"
}

# changed <before> <after>: the paths whose line differs between two listings.
changed() {
  diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") | sed -n 's/^[<>] \(\.[^ ]*\).*/\1/p' | LC_ALL=C sort -u
}

# Every tick path: a measured ok, a measured low, an unknown reading (which
# also wakes firstmate), a report that fails as a whole, an early tick, a tick
# that finds the lock held, and a plain home. Each changes nothing in the home
# but its gate file, and the low one (which opens an episode) and the unknown
# ones add only the wake queue's own files; this home has no config/bridge-chat,
# so its notice is recorded unsent and nothing else is written.
test_every_tick_path_writes_only_the_gate_file_and_the_wake_queue() {
  local before diffs holder stray
  new_home inventory
  reading "$A" 40 "$LATER"
  reading "$B" 9 "$LATER"
  inventory_step() {  # <label> <now> <allowed-regex>
    before=$(listing "$H" | grep -v '^./reads' | grep -v '^./signins')
    tick "$2" || fail "$1: the tick should exit 0"
    diffs=$(changed "$before" "$(listing "$H" | grep -v '^./reads' | grep -v '^./signins')" | grep -Ev "$3" || true)
    assert_equals "" "$diffs" "$1: the tick wrote only what it may"
    stray=$(find "$H/state" -name '.claude-limits.json.*' -o -name '.claude-limits.lock' | head -1)
    assert_equals "" "$stray" "$1: no temporary file or lock is left behind"
  }
  local gate_only='^\./state/claude-limits\.json$' with_wake='^\./state/(claude-limits\.json|\.wake-queue[^/]*|\.watcher-down)$' nothing='^$'
  inventory_step "measured ok" "$NOW" "$gate_only"
  inventory_step "early" "$((NOW + 10))" "$nothing"
  reading "$A" 9 "$LATER"
  inventory_step "measured low" "$((NOW + 900))" "$with_wake"
  rm -f "$B/quota.json"
  inventory_step "unknown reading" "$((NOW + 1800))" "$with_wake"
  assert_equals 1 "$(wake_count)" "the unknown reading woke firstmate"
  reading "$B" 9 "$LATER"
  # A report that fails as a whole: quota-axi is gone and the list is unreadable.
  mv "$H/config/claude-accounts" "$H/config/claude-accounts.saved"
  printf 'not an account\n' > "$H/config/claude-accounts"
  inventory_step "failed report" "$((NOW + 2700))" "$with_wake"
  mv "$H/config/claude-accounts.saved" "$H/config/claude-accounts"
  # The lock is held by a live tick of another process.
  rm -f "$H/release"
  # shellcheck disable=SC2016 # The holder's own shell expands its arguments.
  STATE="$H/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2/state/.claude-limits.lock" || exit 1
    : > "$2/held"
    while [ ! -e "$2/release" ]; do sleep 0.1; done
    fm_lock_release "$2/state/.claude-limits.lock"
  ' _ "$ROOT" "$H" &
  holder=$!
  local i=0
  while [ ! -e "$H/held" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$H/held" ] || fail "the stand-in lock holder never took the lock"
  before=$(listing "$H" | grep -v '^./reads' | grep -v '^./signins' | grep -v '^./held')
  local reads_before
  reads_before=$(read_count)
  tick "$((NOW + 3600))" || fail "a tick that finds the lock held should exit 0"
  assert_equals "$before" "$(listing "$H" | grep -v '^./reads' | grep -v '^./signins' | grep -v '^./held')" \
    "a tick that finds the lock held writes nothing"
  assert_equals "$reads_before" "$(read_count)" "a tick that finds the lock held reads nothing"
  : > "$H/release"
  wait "$holder" || fail "the stand-in lock holder should release cleanly"
  rm -f "$H/held" "$H/release"
  mv "$H/config/claude-accounts" "$H/config/claude-accounts.saved"
  inventory_step "plain home" "$((NOW + 4500))" "$nothing"
  [ ! -e "$H/other-calls" ] || fail "no tick path calls another tool: $(cat "$H/other-calls")"
  pass "every tick path writes only its gate file, temporary files, and the wake queue"
}

test_a_home_with_no_account_list_reads_and_writes_nothing() {
  local before out
  new_home plain
  rm -f "$H/config/claude-accounts"
  reading "$A" 9 "$LATER"
  before=$(listing "$H")
  out=$(tick "$NOW" 2>&1) || fail "the tick should exit 0 in a plain home"
  assert_equals "" "$out" "a plain home prints nothing"
  assert_equals "$before" "$(listing "$H")" "a plain home writes nothing"
  assert_equals 0 "$(read_count)" "a plain home reads nothing"
  assert_equals 0 "$(signin_count)" "a plain home runs no sign-in check"
  [ ! -e "$H/other-calls" ] || fail "a plain home calls no other tool: $(cat "$H/other-calls")"
  pass "a home with no config/claude-accounts reads nothing and writes nothing"
}

test_two_homes_write_only_their_own_files() {
  local h1 h2
  new_home home-one
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  h1=$H
  new_home home-two
  reading "$A" 60 "$LATER"
  reading "$B" 9 "$LATER"
  h2=$H
  local other
  other=$(listing "$h2")
  tick "$NOW" "$h1" || fail "home one should tick"
  assert_equals "$other" "$(listing "$h2")" "home one's tick writes nothing in home two"
  other=$(listing "$h1")
  tick "$NOW" "$h2" || fail "home two should tick"
  assert_equals "$other" "$(listing "$h1")" "home two's tick writes nothing in home one"
  assert_equals low "$(jq -r .state "$h1/state/claude-limits.json")" "home one reads its own accounts"
  assert_equals ok "$(jq -r .state "$h2/state/claude-limits.json")" "home two reads its own accounts"
  assert_equals "" "$(grep -v "^$h1/" "$h1/reads")" "home one read only its own roots"
  assert_equals "" "$(grep -v "^$h2/" "$h2/reads")" "home two read only its own roots"
  pass "two homes with distinct overrides each write only their own gate file"
}

test_decide_reads_nothing_and_writes_nothing() {
  local box before after out readings
  box="$TMP_ROOT/decide-box"
  mkdir -p "$box/bin" "$box/home" "$box/tmp" "$box/cwd"
  for tool in quota-axi claude security op curl; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 1\n' "$tool" "$box" > "$box/bin/$tool"
    chmod +x "$box/bin/$tool"
  done
  readings="[{\"account\":\"a\",\"remaining\":9,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true},
    {\"account\":\"b\",\"remaining\":null,\"resetsAt\":null,\"read_at\":$NOW,\"error\":\"unread\",\"eligible\":null}]"
  before=$(listing "$box")
  out=$( cd "$box/cwd" && HOME="$box/home" TMPDIR="$box/tmp" PATH="$box/bin:$PATH" bash -c \
    '. "$1"; fm_claude_limits_decide "$2" "[]" "$3"; printf "claude-account-quota:\n  row: a  root=/r  scope=all_models  remaining=9%%  resetsAt=-\n" | fm_claude_limits_readings "$3"' \
    _ "$ROOT/bin/fm-claude-limits-lib.sh" "$readings" "$NOW" ) || fail "the decision should run"
  after=$(listing "$box")
  assert_equals "$before" "$after" "deciding writes no file, not even a temporary one"
  assert_absent "$box/calls" "deciding calls no quota, sign-in, Keychain, 1Password or network tool"
  assert_contains "$out" '"state":"unknown"' "the decision still answers: $out"
  pass "the decision and the reading parser read nothing and write nothing"
}

# decide_over_gate: fm_claude_limits_decide over the gate file's own accounts,
# as a first tick sees them (no previous accounts), under the home's rule.
decide_over_gate() {
  bash -c '. "$1"; fm_claude_limits_decide "$(jq -c .accounts "$2")" "[]" "$3" "$(fm_claude_limits_rule "$4" "$3")"' _ \
    "$ROOT/bin/fm-claude-limits-lib.sh" "$H/state/claude-limits.json" "$NOW" "$H/config" |
    jq -cS '{state, why, reset, best}'
}

test_the_tick_records_the_decision_unchanged() {
  local scenario want got
  for scenario in low ok exact unreadable signed-out no-reset moved-line; do
    new_home "verdict-$scenario"
    case "$scenario" in
      low) reading "$A" 9 "$LATER"; reading "$B" 12 "$SOON" ;;
      ok) reading "$A" 9 "$LATER"; reading "$B" 40 "$SOON" ;;
      exact) reading "$A" 15 "$LATER"; reading "$B" 3 "$SOON" ;;
      unreadable) reading "$A" 9 "$LATER" ;;
      signed-out) reading "$A" 90 "$LATER"; reading "$B" 9 "$SOON"; : > "$A/signed-out" ;;
      no-reset) reading "$A" 9 "$LATER"; reading "$B" 9 "-" ;;
      moved-line) reading "$A" 12 "$LATER"; reading "$B" 3 "$SOON"
        exception "$(iso $((NOW - 3600)))" "$(iso $((NOW + 86400)))" 10 yes ;;
    esac
    tick "$NOW" || fail "the $scenario tick should run"
    want=$(decide_over_gate)
    got=$(jq -cS '{state, why, reset, best}' "$H/state/claude-limits.json")
    assert_equals "$want" "$got" "the $scenario gate records exactly the decision over its own readings"
  done
  assert_equals ok "$(gate_field state)" "a dated rule's line is the tick's line too"
  pass "every gate the tick writes is fm_claude_limits_decide's verdict over the readings it records"
}

test_an_ordinary_login_with_no_keychain_grant_leaves_the_gate_unknown() {
  local u windowed
  new_home no-grant
  u="$H/user-home"
  printf 'ordinary\n' > "$H/config/claude-accounts"
  mkdir -p "$u/.claude"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude", state: {status: "auth_required", error: "Claude sign-in required"},
    quotaSemantics: {status: "unknown", effectiveAvailability: []}}]}' > "$u/.claude/quota.json"
  : > "$u/.claude/exit-1"
  jq -n '{schemaVersion: 5, providers: [{provider: "claude", state: {status: "unavailable", error: "keychain_prompt_required"},
    quotaSemantics: {status: "unknown", effectiveAvailability: []}}]}' > "$u/keychain.json"
  tick "$NOW" || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "an ordinary login the tick cannot read leaves the gate unknown"
  assert_contains "$(gate_field why)" "keychain_prompt_required" "why keeps quota-axi's own reason"
  case "$(gate "$NOW")" in unknown*keychain_prompt_required*) ;; *) fail "the gate reads unknown and fails open: $(gate "$NOW")" ;; esac
  assert_equals 1 "$(wake_count)" "firstmate is told once that the limits cannot be read"
  # With a grant, the same login measures under the line and the gate reads low.
  windowed=$(jq -n --arg r "$LATER" '{schemaVersion: 5, providers: [{provider: "claude", windows: [{id: "seven_day", resetsAt: $r}],
    quotaSemantics: {status: "known", effectiveAvailability: [{scope: "all_models", status: "known", effectivePercentRemaining: 9,
      limitingWindowIds: ["seven_day"], runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}]}}]}')
  printf '%s\n' "$windowed" > "$u/keychain.json"
  tick "$((NOW + 900))" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "the granted Keychain read measures the ordinary login"
  pass "an ordinary login with no Keychain grant leaves the gate unknown, so builds start as usual"
}

test_messages_show_central_time_and_the_roomier_percentage() {
  local d
  assert_equals "Sun 13 Dec, 5:00 PM Central" "$(fm_claude_limits_central 2026-12-13T23:00:00Z)" "standard time is UTC-6"
  assert_equals "Fri 3 Jul, 9:05 AM Central" "$(fm_claude_limits_central 2026-07-03T14:05:00.000Z)" "daylight time is UTC-5, with no leading zeros"
  assert_equals "not-a-time" "$(fm_claude_limits_central not-a-time)" "an unreadable time is shown as given"
  d="$TMP_ROOT/best"
  mkdir -p "$d"
  assert_equals "?" "$(fm_claude_limits_best "$d")" "no gate file has no best"
  printf '{"best": 12.34}\n' > "$d/claude-limits.json"
  assert_equals "12.3" "$(fm_claude_limits_best "$d")" "best is the roomier account's percentage"
  printf '{"best": null}\n' > "$d/claude-limits.json"
  assert_equals "?" "$(fm_claude_limits_best "$d")" "a gate with no best shows ?"
  pass "refusal messages show the reset in Central time and the roomier account's percentage"
}

test_the_gate_never_validates_the_account_list() {
  local d state list want got
  d="$TMP_ROOT/no-validate"
  mkdir -p "$d/state" "$d/config" "$d/fakebin"
  for tool in claude quota-axi op security; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 1\n' "$tool" "$d" > "$d/fakebin/$tool"
  done
  chmod +x "$d/fakebin/"*
  for state in low ok unknown; do
    jq -n --arg s "$state" --argjson c "$NOW" --arg r "$SOON" '{state: $s, why: (if $s == "unknown" then "a: no reading" else "" end),
      reset: (if $s == "low" then $r else null end), best: 9, low_since: null,
      accounts: [{account: "a", remaining: 9, resetsAt: $r, read_at: $c, error: null, eligible: true}],
      next_check_at: ($c + 900), checked_at: $c, episode: 1, notice: null}' > "$d/state/claude-limits.json"
    printf '%s\n' "default /abs/a" /abs/b > "$d/config/claude-accounts"
    want=$(PATH="$d/fakebin:$PATH" fm_claude_limits_gate "$d/state" "$d/config" "$NOW")
    for list in 'relative/path' 'default' 'default /a
default /b' '/same
/same' ''; do
      printf '%s\n' "$list" > "$d/config/claude-accounts"
      got=$(PATH="$d/fakebin:$PATH" fm_claude_limits_gate "$d/state" "$d/config" "$NOW")
      assert_equals "$want" "$got" "a $state gate read differently under the invalid account list '$list'"
    done
  done
  assert_absent "$d/calls" "the gate ran a sign-in check or a quota read"
  pass "the gate reads only its file: an invalid, duplicated, or empty config/claude-accounts never changes its verdict, and no account is checked"
}

# --- spawn and control cases ------------------------------------------------
# The two starts that read the gate, driven end to end: a fresh Claude ship
# from bin/fm-spawn.sh and a Claude relaunch from bin/fm-control.sh, each run
# from a copy of the code root whose fm_claude_limits_gate logs every call
# (tests/lib.sh fm_test_limits_gate_spy_root), so both are shown to take
# their verdict from that function. tests/fm-project-capacity.test.sh and
# tests/fm-control-relaunch.test.sh hold the wider spawn, batch, and relaunch
# cases.

# start_home <name>: a home whose Claude accounts are signed in (a stand-in
# claude), a project clone with an origin, a brief for task-l, a recorded
# Claude worker task-r whose pane runs claude, and a stand-in tmux that logs
# every call. Sets H.
start_home() {
  H="$TMP_ROOT/$1"
  mkdir -p "$H/home/config" "$H/home/state" "$H/home/data/task-l" "$H/home/data/task-r" "$H/fakebin" "$H/user-home" \
    "$H/acct-a" "$H/acct-b"
  : > "$H/acct-a/.credentials.json"
  : > "$H/acct-b/.credentials.json"
  touch "$H/home/state/.last-watcher-beat"
  printf '%s\n' "default $H/acct-a" "$H/acct-b" > "$H/home/config/claude-accounts"
  printf '# Task\n## Captain'"'"'s intent\nBuild it.\n\n## Firstmate spec\nBuild it.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' \
    | tee "$H/home/data/task-l/brief.md" > "$H/home/data/task-r/brief.md"
  fm_git_init_commit "$H/project"
  fm_git_add_origin "$H/project" "$H/project.origin.git"
  git -C "$H/project" worktree add --quiet -b task-r "$H/wt-r"
  fm_write_meta "$H/home/state/task-r.meta" "window=fmses:fm-task-r" "endpoint_task_id=task-r" "worktree=$H/wt-r" \
    "project=$H/project" "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" "model=default" "effort=default" \
    "account=$H/acct-b"
  cat > "$H/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  cat > "$H/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$H/tmux.log'
case "\$*" in
  *pane_current_command*) echo claude ;;
  *pane_current_path*) echo '$H/wt-r' ;;
  *cursor_y*) echo 1 ;;
esac
case "\${1:-}" in
  display-message) echo firstmate ;;
  list-windows) echo fm-task-r ;;
  capture-pane) printf '\xe2\x95\xad\xe2\x94\x80\xe2\x95\xae\n\xe2\x94\x82  \xe2\x94\x82\n\xe2\x95\xb0\xe2\x94\x80\xe2\x95\xaf\n' ;;
esac
exit 0
SH
  printf '#!/bin/sh\necho "treehouse $*" >> "%s/tmux.log"\n' "$H" > "$H/fakebin/treehouse"
  chmod +x "$H/fakebin/"*
  fm_fake_exit0 "$H/fakebin" gh gh-axi no-mistakes
}

# run_start <spawn|control> <args...>: that script from the spy root, in H.
run_start() {
  local script=fm-spawn.sh spy
  [ "$1" = spawn ] || script=fm-control.sh
  shift
  spy=$(fm_test_limits_gate_spy_root "$TMP_ROOT/spy-root")
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    FM_ROOT_OVERRIDE='' FM_HOME="$H/home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux HOME="$H/user-home" CLAUDE_CONFIG_DIR='' \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_TEST_GATE_LOG="$H/gate.log" PATH="$H/fakebin:$PATH" "$spy/bin/$script" "$@" 2>&1
}

plant_start_gate() {  # <low|ok> <reset-epoch>
  local now
  now=$(date +%s)
  jq -n --arg s "$1" --argjson c "$now" --argjson r "$2" '{state: $s, why: "", reset: (if $s == "low" then ($r | todate) else null end),
    best: 9, accounts: [{account: "a", remaining: 9, resetsAt: ($r | todate), read_at: $c, error: null, eligible: true}], low_since: $c, next_check_at: ($c + 900), checked_at: $c, episode: 1, notice: null}' \
    > "$H/home/state/claude-limits.json"
}

central_of() {
  local fmt='%a %-d %b, %-I:%M %p'
  TZ=America/Chicago date -r "$1" "+$fmt" 2>/dev/null || TZ=America/Chicago date -d "@$1" "+$fmt"
}

test_a_fresh_claude_spawn_and_a_claude_relaunch_wait_on_a_low_gate() {
  local out rc reset before
  start_home starts
  reset=$(( ($(date +%s) + 3 * 86400) / 60 * 60 ))
  plant_start_gate low "$reset"
  before=$(listing "$H/home")
  rc=0
  out=$(run_start spawn task-l "$H/project" --mode no-mistakes --yolo off --harness claude) || rc=$?
  expect_code 75 "$rc" "a fresh Claude spawn under a low gate was not deferred: $out"
  assert_contains "$out" "deferred: Claude limits are low (9% left on the roomier); no Claude build starts before about $(central_of "$reset") Central; task task-l was not launched and its backlog item stays queued" \
    "the spawn deferral is not the spec's line"
  assert_equals "$before" "$(listing "$H/home")" "a deferred spawn changed the home"
  assert_absent "$H/tmux.log" "a deferred spawn touched the terminal or the worktree pool"
  rc=0
  out=$(run_start control task-r relaunch --note "next session") || rc=$?
  expect_code 1 "$rc" "a Claude relaunch under a low gate was not refused: $out"
  assert_contains "$out" "refused: Claude limits are low until about $(central_of "$reset") Central; nothing was stopped" \
    "the relaunch refusal is not the spec's line"
  assert_equals "$before" "$(listing "$H/home")" "a refused relaunch changed the home"
  ! grep -Eq '^(send-keys|kill-|new-|respawn)' "$H/tmux.log" 2>/dev/null ||
    fail "a refused relaunch sent keys to or changed the old agent's pane: $(cat "$H/tmux.log")"
  assert_equals "$(printf '%s\tlow %s\n%s\tlow %s' "$H/home/state" "$(iso "$reset")" "$H/home/state" "$(iso "$reset")")" \
    "$(cat "$H/gate.log")" "the spawn and the relaunch each took their verdict from one fm_claude_limits_gate read"
  pass "a fresh Claude spawn defers (exit 75) and a Claude relaunch refuses before touching the agent, each on one fm_claude_limits_gate read"
}

test_a_fresh_claude_spawn_and_a_claude_relaunch_start_on_an_ok_gate() {
  local out rc
  start_home starts-ok
  plant_start_gate ok 0
  rc=0
  out=$(run_start spawn task-l "$H/project" --mode no-mistakes --yolo off --harness claude) || rc=$?
  assert_not_contains "$out" "deferred:" "a spawn under an ok gate was deferred"
  assert_not_contains "$out" "Claude limits" "a spawn under an ok gate printed a limits line"
  rc=0
  out=$(run_start control task-r relaunch --note "next session") || rc=$?
  assert_not_contains "$out" "Claude limits" "a relaunch under an ok gate printed a limits line"
  assert_equals "$(printf '%s\tgo\n%s\tgo' "$H/home/state" "$H/home/state")" "$(cat "$H/gate.log")" \
    "the spawn and the relaunch each read the ok gate once"
  pass "under an ok gate a fresh Claude spawn and a Claude relaunch read the gate once each and go on as before"
}

# status <now> [home]: the cached-only status view of <home> (default H).
status() {
  local home=${2:-$H}
  HOME="$home/user-home" PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CLAUDE_LIMITS_NOW="$1" "$TICK" status
}

# status reads only the gate file, the account list and the clock: every tool a
# read could reach fails loudly and logs, and the home is byte-identical after.
test_status_is_cached_only_and_shows_the_gate_and_each_account() {
  local before out tool
  new_home status
  # a is measured, b cannot be read, c is signed out: the gate reads unknown.
  mkdir -p "$H/acct/c"
  printf '%s\n' "$H/acct/c" >> "$H/config/claude-accounts"
  reading "$A" 9 "$LATER"
  rm -f "$B/quota.json"
  reading "$H/acct/c" 50 "$LATER"
  : > "$H/acct/c/signed-out"
  tick "$NOW" || fail "the tick should run"
  for tool in quota-axi claude op security curl python3; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/status-calls"\nexit 1\n' "$tool" "$H" > "$H/fakebin/$tool"
  done
  chmod +x "$H/fakebin/"*
  before=$(listing "$H")
  out=$(status "$((NOW + 600))") || fail "status should exit 0: $out"
  assert_equals "$before" "$(listing "$H")" "status changed the home"
  assert_absent "$H/status-calls" "status called a tool that could read an account"
  assert_contains "$out" "gate: unknown" "status shows what the gate tells a start now"
  assert_contains "$out" "claude-limits: unknown (" "status shows the recorded state and why"
  assert_contains "$out" "checked: 10 min ago; next check in 5 min" "status shows the last check's age and the next"
  assert_contains "$out" "account $A: 9% left, resets $LATER, read 10 min ago, can launch" "status shows a measured account's reading and its age"
  assert_contains "$out" "account $B: not measured, read 10 min ago, can launch, error:" "status shows an unmeasured account and its error"
  assert_contains "$out" "account $H/acct/c: 50% left, resets $LATER, read 10 min ago, cannot launch; evidence ineligible" "status shows a signed-out account and its evidence"
  assert_contains "$out" "rule: standing, each account's floor, 15% as the fallback, a low reading holds a start" "status shows the rule in force"
  assert_contains "$out" "code: $(git -C "$ROOT" rev-parse --short=12 HEAD)" "status shows the code the last tick ran"
  # A low gate, with an account declared since the last tick.
  new_home status-low
  reading "$A" 9 "$LATER"
  reading "$B" 12 "$LATER"
  tick "$NOW" || fail "the tick should run"
  printf '%s\n' "$H/acct/c" >> "$H/config/claude-accounts"
  printf '#!/bin/sh\necho "quota-axi $*" >> "%s/status-calls"\nexit 1\n' "$H" > "$H/fakebin/quota-axi"
  before=$(listing "$H")
  out=$(status "$((NOW + 60))") || fail "status should exit 0"
  assert_equals "$before" "$(listing "$H")" "status changed the low home"
  assert_absent "$H/status-calls" "status read an account"
  assert_contains "$out" "gate: low $LATER" "status shows the low verdict a start gets"
  assert_contains "$out" "claude-limits: low until $LATER; roomier account 12% left" "status shows the low state and the roomier"
  assert_contains "$out" "episode: 1, open since 60 s ago; last notice limits:status-low:1:open (unsent " "status shows the episode and its notice"
  assert_contains "$out" "account $H/acct/c: declared, never read" "status names a declared account no tick has read"
  # A stale gate file, a home with no gate file, and a plain home.
  out=$(status "$((NOW + 7300))")
  assert_contains "$out" "gate: unknown the gate file is stale" "status shows a stale gate as unknown"
  rm -f "$H/state/claude-limits.json"
  out=$(status "$NOW")
  assert_contains "$out" "gate: unknown no gate file" "status with no gate file says so"
  assert_contains "$out" "account $A: never read" "and lists the declared accounts"
  rm -f "$H/config/claude-accounts"
  before=$(listing "$H")
  out=$(status "$NOW")
  assert_equals "claude-limits: off (this home has no config/claude-accounts, so no Claude start waits)" "$out" "a plain home's gate is off"
  assert_equals "$before" "$(listing "$H")" "status changed the plain home"
  pass "status shows the gate, its verdict, the episode and each account's last reading and age, from cached files only, writing nothing"
}

# --- notice cases -----------------------------------------------------------
# Opening and closing an episode each tell the home's lead chat once, through
# bin/fm-bridge-chat.py `notice --key`, against a stand-in Bridge on 127.0.0.1
# (tests/fixtures/fm-bridge-standin.py), never the live one.

STANDIN="$ROOT/tests/fixtures/fm-bridge-standin.py"
SINK="$ROOT/bin/fm-bridge-chat.py"

# limits_bridge <name>: a stand-in Bridge with the leads main and dpz; prints
# its state file.
limits_bridge() {
  local dir="$TMP_ROOT/bridge-$1" i=0
  mkdir -p "$dir"
  jq -n '{boards: {}, leads: ["main", "dpz"], next_id: 7000}' > "$dir/state.json"
  python3 "$STANDIN" "$dir/state.json" "$dir/port" >/dev/null 2>&1 &
  while [ ! -s "$dir/port" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "the stand-in Bridge did not start"
    sleep 0.05
  done
  printf '%s\n' "$dir/state.json"
}

# chat <bridge-state> <lead>: the bodies posted to lead-<lead>, one per line.
chat() { jq -r --arg s "lead-$2" '(.boards[$s].messages // [])[] | .body' "$1"; }

# join_chat <home> <bridge-state> <lead>: point the home at the stand-in.
join_chat() {
  printf 'url=http://127.0.0.1:%s\nlead=%s\n' "$(cat "$(dirname "$2")/port")" "$3" > "$1/config/bridge-chat"
}

send_once() { FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_CONFIG_OVERRIDE="$H/config" python3 "$SINK" send --once; }

open_text() {  # <home-name> <reset-epoch>
  printf "%s's builds are waiting: every Claude account it can start a build on has under 15%% of the week left. New builds and new sessions wait until the limit resets, about %s Central; builds already running keep going." \
    "$1" "$(central_of "$2")"
}

epoch_of() { jq -rn --arg t "$1" '$t | fromdateiso8601'; }

# drain_wakes [home]: present the home's queued wakes through the watcher's wake
# drain, acknowledge them as firstmate does, and print the claude-limits lines.
drain_wakes() {
  local home=${1:-$H} out ack
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" PATH="$home/fakebin:$PATH" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || true
  ack=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED: .*fm-wake-drain\.sh \(--ack-through .*\)$/\1/p' | head -n 1)
  if [ -n "$ack" ]; then
    # shellcheck disable=SC2086 # the printed arguments, word for word
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_CONFIG_OVERRIDE="$home/config" PATH="$home/fakebin:$PATH" "$ROOT/bin/fm-wake-drain.sh" $ack >/dev/null 2>&1 ||
      fail "the wake acknowledgement failed: $ack"
  fi
  printf '%s\n' "$out" | grep -o 'check: claude-limits.*' || true
}

close_text() {  # <home-name> <best> <count>
  printf "%s's Claude limits are back (%s%% left). %s builds that were waiting may start again." "$1" "$2" "$3"
}

notice_json() { jq -cS '.notice' "$H/state/claude-limits.json"; }

test_five_blocked_starts_in_one_episode_tell_josh_once_each_way() {
  local bridge before open_notice close_notice wakes
  bridge=$(limits_bridge once)
  new_home notices
  join_chat "$H" "$bridge" main
  export FM_BRIDGE_CHAT_NO_SPAWN=1
  reading "$A" 9 "$LATER"
  reading "$B" 12 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "both accounts under the line read low"
  assert_equals "limits:main:1:open" "$(gate_field notice.key)" "the open notice is keyed by home, episode and kind"
  assert_equals queued "$(gate_field notice_state)" "the open notice is handed to the chat sink"
  open_notice=$(notice_json)
  assert_equals "$(jq -cnS --arg t "$(open_text main "$(epoch_of "$LATER")")" --argjson at "$NOW" \
    '{key: "limits:main:1:open", kind: "open", text: $t, at: $at}')" "$open_notice" "the stored open notice, whole"
  wakes=$(drain_wakes)
  assert_equals 1 "$(printf '%s\n' "$wakes" | grep -c .)" "the open wakes firstmate once: $wakes"
  assert_contains "$wakes" "check: claude-limits low: every Claude account this home can start a build on is under 15%" \
    "the open wake reaches the watcher's wake drain"
  # Five blocked starts by three builds, as the session runner marks them.
  mkdir -p "$H/state/claude-limits-blocked"
  for id in task-1 task-2 task-1 task-3 task-2; do : > "$H/state/claude-limits-blocked/$id"; done
  # Still low, with a moved reset: nothing new is said.
  reading "$A" 8 "$SOON"
  tick "$((NOW + 900))" || fail "the tick should run"
  assert_equals "$open_notice" "$(notice_json)" "a moved reset leaves the stored open notice exactly as it was"
  assert_equals "" "$(drain_wakes)" "a moved reset wakes nobody"
  # An unknown reading in the middle: firstmate's degraded wake only.
  mv "$B/quota.json" "$B/quota.saved"
  tick "$((NOW + 1800))" || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "an unreadable account reads unknown"
  assert_equals "$open_notice" "$(notice_json)" "an unknown reading leaves the stored open notice exactly as it was"
  wakes=$(drain_wakes)
  assert_equals 1 "$(printf '%s\n' "$wakes" | grep -c .)" "the unknown reading wakes firstmate once: $wakes"
  assert_contains "$wakes" "check: claude-limits cannot read this home's Claude limits" "the degraded wake reaches the watcher's wake drain"
  mv "$B/quota.saved" "$B/quota.json"
  reading "$B" 12 "$LATER"
  send_once || fail "the sender should post"
  assert_equals "$(open_text main "$(epoch_of "$LATER")")" "$(chat "$bridge" main)" \
    "the open notice names the home and the reset in Central clock time, once"
  # The roomier account comes back.
  reading "$A" 40 "$SOON"
  tick "$((NOW + 2700))" || fail "the tick should run"
  assert_equals ok "$(gate_field state)" "the gate reads ok"
  close_notice=$(notice_json)
  assert_equals "$(jq -cnS --arg t "$(close_text main 40 3)" --argjson at "$((NOW + 2700))" \
    '{key: "limits:main:1:close", kind: "close", text: $t, at: $at}')" "$close_notice" "the stored close notice, whole"
  wakes=$(drain_wakes)
  assert_equals 1 "$(printf '%s\n' "$wakes" | grep -c .)" "the close wakes firstmate once: $wakes"
  assert_contains "$wakes" "check: claude-limits back: Claude starts may go again (40% left on the roomier)" \
    "the close wake reaches the watcher's wake drain"
  send_once || fail "the sender should post"
  assert_equals "$(open_text main "$(epoch_of "$LATER")")
$(close_text main 40 3)" "$(chat "$bridge" main)" \
    "one open and one close notice, the close counting the three builds that waited"
  assert_equals "" "$(find "$H/state/claude-limits-blocked" -type f)" "the waiting marks are cleared when the episode closes"
  before=$(gate_field notice_state)
  tick "$((NOW + 3600))" || fail "the tick should run"
  assert_equals "queued sent" "$before $(gate_field notice_state)" "the next tick records the notice as sent"
  assert_equals "$close_notice" "$(notice_json)" "recording delivery leaves the stored close notice exactly as it was"
  tick "$((NOW + 4500))" || fail "the tick should run"
  assert_equals "$close_notice" "$(notice_json)" "a later ok tick leaves it exactly as it was"
  assert_equals "" "$(drain_wakes)" "and wakes nobody"
  # A later episode tells again, both ways.
  reading "$A" 9 "$LATER"
  tick "$((NOW + 5400))" || fail "the tick should run"
  assert_equals "limits:main:2:open" "$(gate_field notice.key)" "a second episode has its own notice"
  assert_contains "$(drain_wakes)" "check: claude-limits low:" "the second open wakes firstmate"
  send_once || fail "the sender should post"
  : > "$H/state/claude-limits-blocked/task-9"
  reading "$A" 55 "$LATER"
  tick "$((NOW + 6300))" || fail "the tick should run"
  assert_equals "limits:main:2:close" "$(gate_field notice.key)" "the second episode closes with its own notice"
  assert_contains "$(drain_wakes)" "check: claude-limits back: Claude starts may go again (55% left" "the second close wakes firstmate"
  send_once || fail "the sender should post"
  assert_equals "$(open_text main "$(epoch_of "$LATER")")
$(close_text main 40 3)
$(open_text main "$(epoch_of "$LATER")")
$(close_text main 55 1)" "$(chat "$bridge" main)" "the second episode tells the chat again, word for word, both ways"
  unset FM_BRIDGE_CHAT_NO_SPAWN
  pass "five blocked starts in one episode give one open and one close notice, each stored once and never changed, with one wake each through the drain; a second episode tells again"
}

# sender_gone <home>: wait until the home's sender has given up (its lock is
# free and it left its last error), or fail.
sender_gone() {
  local i=0
  until python3 -c 'import fcntl,sys; f=open(sys.argv[1],"a"); fcntl.flock(f, fcntl.LOCK_EX|fcntl.LOCK_NB)' \
      "$1/state/bridge-chat/sender.lock" 2>/dev/null && [ -s "$1/state/bridge-chat/last-error" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the sender never gave up"; sleep 0.1
  done
}

# requests <bridge-state>: how many requests the stand-in Bridge has answered.
requests() { [ -f "$1.log" ] && wc -l < "$1.log" | tr -d ' ' || echo 0; }

# quick_tick <now>: a tick whose sender retries every second and gives up
# after one, so a test watches a sender give up without waiting 30 minutes
# (the default itself is tests/fm-bridge-chat.test.sh's).
quick_tick() { FM_BRIDGE_CHAT_GIVE_UP_SECONDS=1 FM_BRIDGE_CHAT_BACKOFF_SECONDS=1 tick "$@"; }

# A sender that gave up while the Bridge was down, in a home with no later hook
# to start another: every next tick, before its next check too, starts it again,
# for as long as the Bridge stays down.
test_a_notice_reaches_the_chat_after_the_sender_gave_up() {
  local bridge gate_before seen round i
  bridge=$(limits_bridge rearm)
  new_home rearm
  join_chat "$H" "$bridge" main
  printf 'down\n' > "$bridge.mode"
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  quick_tick "$NOW" || fail "the tick should run"
  assert_equals queued "$(gate_field notice_state)" "the notice is queued"
  sender_gone "$H"
  gate_before=$(cksum < "$H/state/claude-limits.json")
  # The Bridge stays down: each early tick starts a sender that tries again and gives up again.
  for round in 1 2 3; do
    seen=$(requests "$bridge")
    rm -f "$H/state/bridge-chat/last-error"
    quick_tick "$((NOW + 60 * round))" || fail "an early tick should run"
    sender_gone "$H"
    [ "$(requests "$bridge")" -gt "$seen" ] || fail "early tick $round did not start a sender that tried the Bridge again"
    assert_equals "$gate_before" "$(cksum < "$H/state/claude-limits.json")" "early tick $round writes nothing"
    assert_equals 1 "$(find "$H/state/bridge-chat/queue" -name '*.json' | wc -l | tr -d ' ')" "the notice is queued once, still"
  done
  assert_equals "" "$(chat "$bridge" main)" "nothing posts while the Bridge is down"
  rm -f "$bridge.mode"
  sleep 1
  assert_equals "" "$(chat "$bridge" main)" "with the sender gone, nothing posts by itself"
  tick "$((NOW + 240))" || fail "an early tick should run"
  assert_equals "$gate_before" "$(cksum < "$H/state/claude-limits.json")" "an early tick still writes nothing"
  i=0
  until [ -n "$(chat "$bridge" main)" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the re-armed sender never posted"; sleep 0.1
  done
  assert_equals "$(open_text main "$(epoch_of "$LATER")")" "$(chat "$bridge" main)" "the notice reaches the chat once the Bridge is back"
  tick "$((NOW + 900))" || fail "the tick should run"
  assert_equals sent "$(gate_field notice_state)" "the next due tick records it sent"
  tick "$((NOW + 960))" || fail "an early tick should run"
  sleep 0.5
  assert_equals 1 "$(chat "$bridge" main | wc -l | tr -d ' ')" "a sent notice is never posted again"
  pass "a notice whose sender gave up is handed over again by every tick while the Bridge stays down, and posted once it is back"
}

# Notices still queued from earlier transitions (an open, then its close, then
# a new episode's open, all while the Bridge was down) are posted in order, once
# each, when the newest one's re-arm starts a sender after the Bridge returns.
test_older_queued_notices_go_out_in_order_when_a_later_one_re_arms() {
  local bridge i
  bridge=$(limits_bridge older)
  new_home older
  join_chat "$H" "$bridge" main
  printf 'down\n' > "$bridge.mode"
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  quick_tick "$NOW" || fail "the tick should run"
  sender_gone "$H"
  reading "$A" 30 "$LATER"
  quick_tick "$((NOW + 900))" || fail "the tick should run"
  assert_equals "limits:main:1:close" "$(gate_field notice.key)" "the close replaces the open in the gate file"
  sender_gone "$H"
  reading "$A" 9 "$LATER"
  quick_tick "$((NOW + 1800))" || fail "the tick should run"
  assert_equals "limits:main:2:open" "$(gate_field notice.key)" "a new episode's open replaces the close"
  sender_gone "$H"
  assert_equals 3 "$(find "$H/state/bridge-chat/queue" -name '*.json' | wc -l | tr -d ' ')" "all three notices wait in the queue"
  assert_equals "" "$(chat "$bridge" main)" "nothing posted while down"
  rm -f "$bridge.mode"
  tick "$((NOW + 1860))" || fail "an early tick should run"
  i=0
  until [ "$(chat "$bridge" main | wc -l | tr -d ' ')" -ge 3 ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the re-armed sender did not post all three: $(chat "$bridge" main)"; sleep 0.1
  done
  sleep 0.5
  assert_equals "$(open_text main "$(epoch_of "$LATER")")
$(close_text main 30 0)
$(open_text main "$(epoch_of "$LATER")")" "$(chat "$bridge" main)" "the older open and close go out first, in order, then the new open, once each"
  tick "$((NOW + 2700))" || fail "the tick should run"
  assert_equals sent "$(gate_field notice_state)" "the newest notice is recorded sent"
  pass "older notices still queued when a close or a new episode replaces them are posted in order, once each, by the newest one's re-arm"
}

test_a_home_without_a_chat_records_the_notice_unsent_and_still_wakes_firstmate() {
  local wakes
  new_home quiet-home
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals "limits:quiet-home:1:open" "$(gate_field notice.key)" "a home with no chat names itself by its folder"
  assert_contains "$(gate_field notice_state)" "unsent this home names no Bridge chat" "the notice is recorded unsent"
  assert_absent "$H/state/bridge-chat" "nothing is queued for a chat that does not exist"
  wakes=$(drain_wakes)
  assert_equals 1 "$(printf '%s\n' "$wakes" | grep -c .)" "the open wakes firstmate once: $wakes"
  assert_contains "$wakes" "check: claude-limits low: every Claude account this home can start a build on is under 15%" \
    "the open wake reaches firstmate through the watcher's wake drain"
  tick "$((NOW + 60))" || fail "an early tick should run"
  assert_absent "$H/state/bridge-chat" "an unsent notice is not handed over again"
  # The episode closes: the close is unsent too, and still wakes firstmate.
  reading "$A" 30 "$LATER"
  tick "$((NOW + 900))" || fail "the tick should run"
  assert_equals "limits:quiet-home:1:close" "$(gate_field notice.key)" "the close is keyed for the same episode"
  assert_equals "$(close_text quiet-home 30 0)" "$(gate_field notice.text)" "the close is recorded word for word"
  assert_contains "$(gate_field notice_state)" "unsent this home names no Bridge chat" "the close is recorded unsent"
  assert_absent "$H/state/bridge-chat" "nothing is queued for the close either"
  wakes=$(drain_wakes)
  assert_equals 1 "$(printf '%s\n' "$wakes" | grep -c .)" "the close wakes firstmate once: $wakes"
  assert_contains "$wakes" "check: claude-limits back: Claude starts may go again (30% left on the roomier)" \
    "the close wake reaches firstmate through the watcher's wake drain"
  tick "$((NOW + 960))" || fail "an early tick should run"
  assert_absent "$H/state/bridge-chat" "an unsent close is not handed over again"
  pass "a home with no config/bridge-chat records its open and close unsent, sends nothing, and still wakes firstmate each time"
}

# Five real fresh Claude spawns refused in one open episode: the episode's open
# notice is said once, and the refusals add no notice, no wake and no queue entry.
test_refused_dispatches_in_an_open_episode_say_nothing_more() {
  local bridge reset now gate_before queue_before i rc out
  bridge=$(limits_bridge refused)
  start_home refused
  join_chat "$H/home" "$bridge" main
  cat > "$H/fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
[ -f "${CLAUDE_CONFIG_DIR:-/nonexistent}/quota.json" ] || exit 1
cat "$CLAUDE_CONFIG_DIR/quota.json"
SH
  chmod +x "$H/fakebin/quota-axi"
  now=$(date +%s)
  reset=$(( (now + 3 * 86400) / 60 * 60 ))
  reading "$H/acct-a" 9 "$(iso "$reset")"
  reading "$H/acct-b" 11 "$(iso "$reset")"
  export FM_BRIDGE_CHAT_NO_SPAWN=1
  HOME="$H/user-home" PATH="$H/fakebin:$PATH" FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" \
    FM_CONFIG_OVERRIDE="$H/home/config" FM_DATA_OVERRIDE="$H/home/data" FM_CLAUDE_LIMITS_NOW="$now" "$TICK" tick ||
    fail "the tick should run"
  jq -e '.state == "low" and .notice.kind == "open"' "$H/home/state/claude-limits.json" >/dev/null ||
    fail "the tick should open an episode: $(cat "$H/home/state/claude-limits.json")"
  assert_equals 1 "$(drain_wakes "$H/home" | grep -c .)" "the open wakes firstmate once"
  gate_before=$(cksum < "$H/home/state/claude-limits.json")
  queue_before=$(listing "$H/home/state/bridge-chat")
  for i in 1 2 3 4 5; do
    rc=0
    out=$(run_start spawn task-l "$H/project" --mode no-mistakes --yolo off --harness claude) || rc=$?
    expect_code 75 "$rc" "refused start $i was not deferred: $out"
  done
  assert_equals 5 "$(wc -l < "$H/gate.log" | tr -d ' ')" "each of the five starts read the gate"
  assert_equals "$gate_before" "$(cksum < "$H/home/state/claude-limits.json")" "the refusals leave the gate file and its notice unchanged"
  assert_equals "$queue_before" "$(listing "$H/home/state/bridge-chat")" "the refusals queue nothing for the chat"
  assert_equals "" "$(drain_wakes "$H/home")" "the refusals wake nobody"
  FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" FM_CONFIG_OVERRIDE="$H/home/config" python3 "$SINK" send --once ||
    fail "the sender should post"
  for i in 1 2 3 4 5; do
    run_start spawn task-l "$H/project" --mode no-mistakes --yolo off --harness claude >/dev/null || true
  done
  FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" FM_CONFIG_OVERRIDE="$H/home/config" python3 "$SINK" send --once ||
    fail "the sender should run"
  assert_equals "$(open_text main "$reset")" "$(chat "$bridge" main)" "the chat holds the one open notice, nothing for the ten refusals"
  unset FM_BRIDGE_CHAT_NO_SPAWN
  pass "ten real refused Claude spawns in one open episode add no notice, no wake and no chat message"
}

test_two_homes_tell_their_own_chats() {
  local bridge main dpz
  bridge=$(limits_bridge two)
  export FM_BRIDGE_CHAT_NO_SPAWN=1
  new_home two-main
  main=$H
  join_chat "$H" "$bridge" main
  reading "$A" 9 "$LATER"
  reading "$B" 9 "$LATER"
  new_home two-dpz
  dpz=$H
  join_chat "$H" "$bridge" dpz
  reading "$A" 7 "$SOON"
  reading "$B" 7 "$SOON"
  tick "$NOW" "$main" || fail "main's tick should run"
  tick "$NOW" "$dpz" || fail "dpz's tick should run"
  H=$main send_once || fail "main's sender should post"
  H=$dpz send_once || fail "dpz's sender should post"
  assert_equals "$(open_text main "$(epoch_of "$LATER")")" "$(chat "$bridge" main)" "main's notice is on lead-main only"
  assert_equals "$(open_text dpz "$(epoch_of "$SOON")")" "$(chat "$bridge" dpz)" "dpz's notice is on lead-dpz only"
  # Each closes on its own reading.
  reading "$main/acct/a" 33 "$LATER"
  reading "$dpz/acct/a" 21 "$SOON"
  tick "$((NOW + 900))" "$main" || fail "main's tick should run"
  tick "$((NOW + 900))" "$dpz" || fail "dpz's tick should run"
  H=$main send_once || fail "main's sender should post"
  H=$dpz send_once || fail "dpz's sender should post"
  assert_equals "$(open_text main "$(epoch_of "$LATER")")
$(close_text main 33 0)" "$(chat "$bridge" main)" "main's close is on lead-main only"
  assert_equals "$(open_text dpz "$(epoch_of "$SOON")")
$(close_text dpz 21 0)" "$(chat "$bridge" dpz)" "dpz's close is on lead-dpz only"
  unset FM_BRIDGE_CHAT_NO_SPAWN
  pass "main and a second mate each tell their own lead chat, open and close, never each other's"
}

# --- The dated rule (config/claude-limits-exception) ---

# rule_of <home> <now>: the rule in force there, from a fresh process.
rule_of() { bash -c '. "$1"; fm_claude_limits_rule "$2" "$3"' _ "$ROOT/bin/fm-claude-limits-lib.sh" "$1/config" "$2"; }

test_the_dated_rule_file_is_validated_as_data() {
  local from until bad out
  new_home rule-parse
  from=$(iso $((NOW - 86400))); until=$(iso $((NOW + 3600)))
  exception "$from" "$until" 1 no
  out=$(rule_of "$H" "$NOW")
  assert_equals temporary "$(field kind "$out")" "a valid file in its window is the rule: $out"
  assert_equals false "$(jq -r .holds <<< "$out")" "holds=no reads false"
  assert_equals 1 "$(field line "$out")" "its line is the file's"
  assert_equals "$until" "$(field next_change "$out")" "the next change is its until"
  assert_equals "temporary:1:no:$from:$until" "$(field key "$out")" "the key names every decision field"
  printf 'from=%s\nuntil=%s\nline=1\nholds=no\n' "${from%:00Z}Z" "${until%:00Z}Z" > "$H/config/claude-limits-exception"
  assert_equals "$until" "$(field until "$(rule_of "$H" "$NOW")")" "a time without seconds reads the same"
  for bad in \
    "missing key until|from=$from\nline=1\nholds=no" \
    "a key is not from, until, line or holds|from=$from\nuntil=$until\nline=1\nholds=no\nprivate_ref=x" \
    "a line is not key=value|!/home/someone/private op://vault/item/field" \
    "a line is not key=value|!the exception file is over 4096 bytes" \
    "a key is repeated|from=$from\nuntil=$until\nline=1\nline=2\nholds=no" \
    "until is not a UTC time|from=$from\nuntil=/etc/passwd\nline=1\nholds=no" \
    "until is not a UTC time|from=$from\nuntil=2030-02-30T00:00Z\nline=1\nholds=no" \
    "a line is not key=value|from=$from\nuntil=$until\nline=1\nholds=no\n\$(touch $H/ran)" \
    "line is not a percentage from 0 to 100|from=$from\nuntil=$until\nline=150\nholds=no" \
    "holds is not yes or no|from=$from\nuntil=$until\nline=1\nholds=maybe" \
    "until is not after from|from=$until\nuntil=$from\nline=1\nholds=no" \
    "the window is longer than 31 days|from=$from\nuntil=$(iso $((NOW + 40 * 86400)))\nline=1\nholds=no"; do
    printf '%b\n' "${bad#*|}" > "$H/config/claude-limits-exception"
    out=$(rule_of "$H" "$NOW")
    assert_equals "${bad%%|*}" "$(field error "$out")" "a faulty file names its fault"
    assert_equals standing:15 "$(field key "$out")" "a faulty file is not used: $out"
  done
  head -c 5000 /dev/zero | tr '\0' '#' > "$H/config/claude-limits-exception"
  assert_equals "the exception file is over 4096 bytes" "$(field error "$(rule_of "$H" "$NOW")")" "a large file is refused"
  rm -f "$H/config/claude-limits-exception"
  out=$(rule_of "$H" "$NOW")
  assert_equals standing:15 "$(field key "$out")" "no file is the standing rule"
  assert_equals null "$(field error "$out")" "no file is not a fault"
  assert_absent "$H/ran" "the file is never run"
  # Whatever a faulty file holds, only a fixed sentence leaves the home: in the
  # rule's error, the published gate file, and the wake to firstmate.
  printf '%s\n' '!/home/someone/private op://vault/item/field' 'from=x' > "$H/config/claude-limits-exception"
  reading "$A" 40 "$LATER"
  reading "$B" 40 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals "a line is not key=value" "$(jq -r .rule.error "$H/state/claude-limits.json")" "the published error is the fixed sentence"
  assert_not_contains "$(cat "$H/state/claude-limits.json")" "someone" "no text of the file reaches the gate file"
  assert_not_contains "$(cat "$H/state/claude-limits.json")" "op://" "nor a reference in it"
  assert_not_contains "$(cat "$H/state/.wake-queue")" "someone" "nor the wake"
  assert_not_contains "$(cat "$H/state/.wake-queue")" "op://" "nor a reference in the wake"
  pass "the dated rule file is read as data, and a faulty one leaves the standing rule"
}

test_the_dated_rule_ends_at_until_and_never_returns() {
  local until=$((NOW + 3600)) t
  new_home rule-window
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  assert_equals temporary "$(field kind "$(rule_of "$H" $((until - 1)))")" "one second before until the exception applies"
  for t in "$until" $((until + 1)) $((until + 30 * 86400)); do
    assert_equals standing:15 "$(field key "$(rule_of "$H" "$t")")" "at or after until the standing rule is back ($t)"
  done
  assert_equals standing:15 "$(field key "$(rule_of "$H" $((NOW - 86400 - 1)))")" "before from the standing rule applies"
  # Installed late: a file whose window has passed is never applied.
  exception "$(iso $((NOW - 3 * 86400)))" "$(iso $((NOW - 60)))" 1 no
  t=$(rule_of "$H" "$NOW")
  assert_equals standing:15 "$(field key "$t")" "an expired exception installed late is not reinstated"
  assert_equals null "$(field error "$t")" "an expired exception is not a fault"
  pass "the dated rule applies only inside its window and an expired one never returns"
}

test_holds_no_never_decides_low() {
  local rule out
  new_home rule-decide
  exception "$(iso $((NOW - 86400)))" "$(iso $((NOW + 3600)))" 1 no
  rule=$(rule_of "$H" "$NOW")
  out=$(fm_claude_limits_decide "[{\"account\":\"a\",\"remaining\":0.5,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true}]" "[]" "$NOW" "$rule")
  assert_equals ok "$(field state "$out")" "a fresh 0.5% under holds=no is not low: $out"
  out=$(fm_claude_limits_decide "[{\"account\":\"a\",\"remaining\":null,\"resetsAt\":null,\"read_at\":$NOW,\"error\":\"rate limited\",\"eligible\":true}]" "[]" "$NOW" "$rule")
  assert_equals unknown "$(field state "$out")" "an unmeasured reading stays unknown, never zero: $out"
  out=$(fm_claude_limits_decide "[{\"account\":\"a\",\"remaining\":0.5,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true}]" "[]" "$NOW")
  assert_equals low "$(field state "$out")" "without a rule the standing rule holds: $out"
  pass "while holds=no is in force no reading decides low"
}

test_a_picked_account_follows_the_rule_in_force() {
  local until=$((NOW + 3600)) reset=$((NOW + 4 * 86400)) acct_missing
  new_home rule-picked
  printf 'ordinary\n' > "$H/config/claude-accounts"
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  # plant <remaining> <read_at>: one account's reading, checked at that time.
  plant() {
    jq -n --argjson left "$1" --argjson at "$2" --arg r "$(iso "$reset")" '{state: "ok", why: "", reset: null, best: 40,
      accounts: [{account: "picked", remaining: $left, resetsAt: $r, read_at: $at, error: null, eligible: true},
                 {account: "roomy", remaining: 40, resetsAt: $r, read_at: $at, error: null, eligible: true}],
      checked_at: $at, next_check_at: ($at + 900), episode: 0}' > "$H/state/claude-limits.json"
  }
  acct() { fm_claude_limits_account_low "$H/state" "$H/config" picked "$1"; }
  plant 0.5 "$((until - 60))"
  acct $((until - 1)) && fail "a picked account at 0.5% held a start while holds=no is in force"
  plant 8 "$((until - 60))"
  acct $((until - 1)) && fail "a picked account at 8% held a start while holds=no is in force"
  assert_equals "8 $(iso "$reset")" "$(acct "$until")" "at until the standing rule holds a picked account at 8%"
  plant 14.9 "$until"
  assert_equals "14.9 $(iso "$reset")" "$(acct "$until")" "14.9% is under the standing line"
  plant 15 "$until"
  acct "$until" && fail "exactly 15% is not low"
  plant 8 "$((until - 3 * 3600))"
  acct "$until" && fail "a three-hour-old reading held a picked account"
  plant 8 "$((until - 1801))"
  acct "$until" && fail "a reading older than 30 minutes held a picked account"
  acct_missing=$(fm_claude_limits_account_low "$H/state" "$H/config" absent "$until") &&
    fail "an account with no reading held a start: $acct_missing"
  assert_equals 15 "$(fm_claude_limits_line "$H/config" "$until")" "the line after until is the standing line"
  assert_equals 1 "$(fm_claude_limits_line "$H/config" $((until - 1)))" "the line before until is the file's"
  pass "a picked account waits only when the rule in force holds and its own fresh reading is under the line"
}

test_the_gate_and_tick_cross_until_without_a_new_reading() {
  local until=$((NOW + 3600)) reads
  new_home rule-cross
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  reading "$A" 8 "$LATER"
  reading "$B" 0.5 "$SOON"
  tick $((until - 300)) || fail "the tick should run"
  assert_equals ok "$(gate_field state)" "fresh 8% and 0.5% under holds=no are ok"
  assert_equals 0 "$(notice_wakes)" "no wait notice before until"
  assert_equals null "$(gate_field notice)" "no notice is recorded before until"
  assert_equals go "$(gate $((until - 1)))" "a start one second before until goes"
  assert_equals "low $SOON" "$(gate "$until")" "a start at until waits, before any tick"
  assert_equals "low $SOON" "$(bash -c '. "$1"; fm_claude_limits_gate "$2" "$3" "$4"' _ "$ROOT/bin/fm-claude-limits-lib.sh" "$H/state" "$H/config" "$until")" \
    "a fresh process at the same clock agrees (a restart changes nothing)"
  reads=$(read_count)
  tick "$until" || fail "the tick at until should run"
  assert_equals "$reads" "$(read_count)" "the boundary tick measures nothing"
  assert_equals low "$(gate_field state)" "the tick records low under the standing rule"
  assert_equals standing:15 "$(gate_field rule_key)" "and the rule it decided under"
  assert_equals 1 "$(gate_field episode)" "one episode opens"
  assert_equals 1 "$(notice_wakes)" "one open wake"
  assert_contains "$(jq -r .notice.text "$H/state/claude-limits.json")" "under 15% of the week left" "the notice names the standing line"
  tick $((until + 60)) || fail "the next tick should run"
  assert_equals 1 "$(notice_wakes)" "no second wake in the same episode"
  assert_equals "$reads" "$(read_count)" "still no extra reading before the next check"
  pass "launch and the tick both apply the standing rule from until, with no new reading and one notice"
}

test_a_low_gate_ages_with_its_readings_when_the_tick_stops() {
  local until=$((NOW + 3600)) one two
  new_home low-ages
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  tick "$until" || fail "the tick at until should run"
  assert_equals low "$(gate_field state)" "fresh 8% on both accounts at until is low"
  # The tick stops here: no later tick, the readings only age.
  one=$(gate $((until + 1800)))
  two=$(gate $((until + 1801)))
  assert_equals "low $LATER" "$one" "the low gate holds while the readings are 30 minutes old"
  assert_contains "$two" "unknown" "one second later the readings are too old to hold: $two"
  assert_equals "$two" "$(gate $((until + 1860)))" "and at 20:01 the same"
  assert_equals "$two" "$(bash -c '. "$1"; fm_claude_limits_gate "$2" "$3" "$4"' _ "$ROOT/bin/fm-claude-limits-lib.sh" "$H/state" "$H/config" $((until + 1801)))" \
    "a fresh process agrees"
  fm_claude_limits_account_low "$H/state" "$H/config" "$A" $((until + 1800)) >/dev/null || fail "the picked account holds at 30 minutes"
  ! fm_claude_limits_account_low "$H/state" "$H/config" "$A" $((until + 1801)) >/dev/null || fail "the picked account frees at the same second as the gate"
  pass "a recorded low holds only while its readings count, the same second for the gate and the picked account"
}

test_a_picked_account_with_an_unfinished_sign_in_check_never_holds() {
  new_home unfinished-check
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  tick "$NOW" || fail "the tick should run"
  # A sign-in check that times out (an op:// account whose read hangs) leaves
  # eligible null beside the number the quota read gave; plant exactly that.
  jq --arg a "$A" '(.accounts[] | select(.account == $a)) |= (.eligible = null | .evidence = "unchecked")' \
    "$H/state/claude-limits.json" > "$H/state/g" && mv "$H/state/g" "$H/state/claude-limits.json"
  assert_equals unchecked "$(account_field "$A" evidence)" "its fresh 8% is published as unchecked"
  assert_equals 8 "$(account_field "$A" remaining)" "beside the number it read"
  assert_contains "$(gate "$NOW")" "unknown" "the fleet reads that account as unknown"
  ! fm_claude_limits_account_low "$H/state" "$H/config" "$A" "$NOW" >/dev/null || fail "a picked account with an unfinished sign-in check holds nothing"
  assert_equals "8 $LATER" "$(fm_claude_limits_account_low "$H/state" "$H/config" "$B" "$NOW")" "a picked account whose check passed still holds at 8%"
  touch "$A/signed-out"
  tick $((NOW + 900)) || fail "the next tick should run"
  assert_equals ineligible "$(account_field "$A" evidence)" "a failed sign-in check is published as ineligible"
  ! fm_claude_limits_account_low "$H/state" "$H/config" "$A" $((NOW + 900)) >/dev/null || fail "a signed-out picked account is the sign-in check's refusal, not a low wait"
  pass "a picked account holds only on fresh evidence, as the fleet and the Bridge count it"
}

# observed <root> <epoch>: stamp that root's snapshot with the time the
# provider reading was taken (its state.refreshedAt).
observed() {
  jq --arg t "$(iso "$2")" '.providers[0].state.refreshedAt = $t' "$1/quota.json" > "$1/q" && mv "$1/q" "$1/quota.json"
}

test_a_reading_is_timed_by_its_provider_snapshot() {
  local seen=$((NOW - 1740))
  new_home observed-at
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  observed "$A" "$seen"
  observed "$B" "$seen"
  tick "$NOW" || fail "the tick should run"
  assert_equals "$seen" "$(account_field "$A" read_at)" "read_at is the snapshot's own time, not the tick's"
  assert_equals "$(iso "$seen")" "$(account_field "$A" observed_at)" "and is published as observed_at"
  assert_equals fresh "$(account_field "$A" evidence)" "a 29-minute-old snapshot is still fresh"
  assert_equals low "$(gate_field state)" "and two of them at 8% decide low"
  assert_equals "low $LATER" "$(gate $((NOW + 60)))" "the gate holds until the snapshot is 30 minutes old"
  assert_contains "$(gate $((NOW + 61)))" "unknown" "one second later, by the snapshot's age and not the tick's, it holds nothing"
  ! fm_claude_limits_account_low "$H/state" "$H/config" "$A" $((NOW + 61)) >/dev/null || fail "nor does the picked account"
  # A snapshot taken before a reset that has passed is not a reading of the new week.
  new_home observed-reset
  reading "$A" 8 "$(iso $((NOW - 60)))"
  reading "$B" 8 "$(iso $((NOW - 60)))"
  tick $((NOW - 3600)) || fail "the first tick should run"
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  observed "$A" $((NOW - 120))
  observed "$B" $((NOW - 120))
  tick "$NOW" || fail "the tick after the reset should run"
  assert_equals stale "$(account_field "$A" evidence)" "a snapshot from before the passed reset is stale, though the tick ran after it"
  assert_equals unknown "$(gate_field state)" "and decides nothing low"
  # A snapshot that claims a time after the clock counts as read now.
  new_home observed-future
  reading "$A" 8 "$LATER"
  observed "$A" $((NOW + 600))
  tick "$NOW" || fail "the tick should run"
  assert_equals "$NOW" "$(account_field "$A" read_at)" "a reading is never newer than the clock that judged it"
  pass "each reading carries its provider snapshot's time, and every reader ages it by that time on one clock"
}

test_installing_an_exception_lifts_a_low_gate_once() {
  local reads text
  new_home rule-install
  reading "$A" 8 "$LATER"
  reading "$B" 3 "$SOON"
  tick "$NOW" || fail "the tick should run"
  assert_equals "low $SOON" "$(gate "$NOW")" "the standing rule holds 8% and 3%"
  exception "$(iso $((NOW - 60)))" "$(iso $((NOW + 86400)))" 1 no
  assert_equals go "$(gate $((NOW + 60)))" "an installed exception lifts the gate at once"
  reads=$(read_count)
  tick $((NOW + 60)) || fail "the tick should run"
  assert_equals "$reads" "$(read_count)" "the re-decision measures nothing"
  assert_equals ok "$(gate_field state)" "the gate records ok"
  assert_equals close "$(jq -r .notice.kind "$H/state/claude-limits.json")" "the episode closes"
  text=$(jq -r .notice.text "$H/state/claude-limits.json")
  assert_contains "$text" "a temporary rule lets them start whatever the accounts have left" "the close notice names the temporary rule: $text"
  tick $((NOW + 120)) || fail "the tick should run"
  assert_equals 2 "$(notice_wakes)" "one open and one close wake, no more"
  pass "installing an exception closes a low episode with one notice and no new reading"
}

# chat_down <home>: the chat sink cannot be started, so every notice stays
# pending; chat_up undoes it. Each hand-over attempt is logged.
chat_down() {
  printf '#!/bin/sh\necho "$*" >> "%s/handovers"\nexit 1\n' "$1" > "$1/fakebin/python3"
  chmod +x "$1/fakebin/python3"
}
handovers() { [ -f "$H/handovers" ] && wc -l < "$H/handovers" | tr -d ' ' || echo 0; }

test_a_wait_the_rule_lifts_closes_with_aged_readings_and_its_pending_notice() {
  local until=$((NOW + 86400)) before
  new_home rule-lifts-aged
  chat_down "$H"
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_equals low "$(gate_field state)" "the standing rule holds fresh 8%"
  assert_equals pending "$(gate_field notice_state)" "the open notice could not be handed over"
  # The next read fails, so the episode stays open on readings that age out.
  rm -f "$A/quota.json" "$B/quota.json"
  tick $((NOW + 900)) || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "no fresh reading is unknown"
  assert_equals 1 "$(gate_field episode)" "the episode stays open"
  exception "$(iso $((NOW + 1000)))" "$(iso "$until")" 1 no
  before=$(handovers)
  tick $((NOW + 1000)) || fail "the tick under the new rule should run"
  assert_equals unknown "$(gate_field state)" "the readings are still unknown"
  assert_equals null "$(gate_field low_since)" "but the rule lifted the wait, so the episode closes"
  assert_equals open "$(jq -r .notice.kind "$H/state/claude-limits.json")" "no close notice is made"
  assert_equals superseded "$(gate_field notice_state)" "the open notice is superseded"
  assert_equals "$before" "$(handovers)" "and is never handed to the chat"
  case "$(gate $((NOW + 1000)))" in low*) fail "starts go under the rule" ;; esac
  # A restart, and later ticks under the rule, say nothing more.
  tick $((NOW + 1060)) || fail "a fresh tick should run"
  tick $((NOW + 1900)) || fail "a later tick should run"
  assert_equals "$before" "$(handovers)" "nothing is handed over after a restart"
  assert_equals superseded "$(gate_field notice_state)" "and the record stays superseded"
  assert_equals 2 "$(notice_wakes)" "firstmate had one open and one close wake"
  # At the rule's end a fresh low opens a new episode with its own open notice.
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  rm -f "$H/fakebin/python3"
  tick "$until" || fail "the tick at until should run"
  assert_equals low "$(gate_field state)" "after the end fresh 8% holds"
  assert_equals 2 "$(gate_field episode)" "in a new episode"
  assert_equals open "$(jq -r .notice.kind "$H/state/claude-limits.json")" "with its own open notice"
  assert_contains "$(gate_field notice.key)" ":2:open" "keyed to the new episode"
  assert_not_contains "$(gate_field notice_state)" "pending" "and handed over: $(gate_field notice_state)"
  pass "a wait the rule lifts closes though its readings aged out, its undelivered notice never goes out, and the next low after the rule opens anew"
}

test_a_wait_the_rule_lifts_after_its_notice_went_out_is_closed_once() {
  new_home rule-lifts-told
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  tick "$NOW" || fail "the tick should run"
  assert_contains "$(gate_field notice_state)" "unsent" "a home with no chat records its open notice as handed over"
  rm -f "$A/quota.json" "$B/quota.json"
  tick $((NOW + 900)) || fail "the tick should run"
  exception "$(iso $((NOW + 1000)))" "$(iso $((NOW + 86400)))" 1 no
  tick $((NOW + 1000)) || fail "the tick under the new rule should run"
  assert_equals close "$(jq -r .notice.kind "$H/state/claude-limits.json")" "an open notice that went out gets its close notice"
  assert_contains "$(jq -r .notice.text "$H/state/claude-limits.json")" "a temporary rule lets them start" "naming the rule"
  tick $((NOW + 1060)) || fail "a fresh tick should run"
  assert_equals 2 "$(notice_wakes)" "once"
  pass "a told wait the rule lifts is closed with one notice, though its readings aged out"
}

test_a_faulty_rule_file_wakes_firstmate_once_per_content() {
  new_home rule-fault
  reading "$A" 40 "$LATER"
  reading "$B" 40 "$SOON"
  printf 'from=x\n' > "$H/config/claude-limits-exception"
  tick "$NOW" || fail "the tick should run"
  tick $((NOW + 900)) || fail "the tick should run"
  assert_equals 1 "$(grep -c 'claude-limits:rule:' "$H/state/.wake-queue")" "one wake for one faulty file"
  assert_equals ok "$(gate_field state)" "the standing rule still decides"
  printf 'from=y\n' > "$H/config/claude-limits-exception"
  tick $((NOW + 1800)) || fail "the tick should run"
  assert_equals 2 "$(grep -c 'claude-limits:rule:' "$H/state/.wake-queue")" "a changed faulty file wakes once more"
  pass "a faulty rule file wakes firstmate once per distinct file and the standing rule applies"
}

# --- the published contract (docs/configuration.md "Bridge contract") ------

# --- the Bridge contract, read as docs/configuration.md "Bridge contract" says -
# A reader of the published record alone, written from the documented steps,
# so a case can show the Bridge and the home give the same answer.

# bridge_rule <record-json> <t>: the rule in force at <t>, by the contract's
# three steps, as {kind, from, until, holds, line, key}.
bridge_rule() {
  jq -c --argjson t "$2" '
    def ep: sub("\\.[0-9]+"; "") | fromdateiso8601;
    .rule as $r
    | (if $r.next_change != null and $t >= ($r.next_change | ep) then $r.next else $r end) as $c
    | if $c.kind == "temporary" and $t >= ($c.until | ep)
      then {kind: "standing", from: null, until: null, holds: true, line: $r.standing_line, key: "standing:\($r.standing_line)"}
      else $c | {kind, from, until, holds, line, key} end' <<< "$1"
}

# bridge_picked <record-json> <t> <id>: what the Bridge makes of a picked
# account at <t>: old (no version), unsupported (another version), unknown
# (no fresh reading), low, or room.
bridge_picked() {
  local rule=null
  if jq -e '.version == 1' <<< "$1" >/dev/null 2>&1; then rule=$(bridge_rule "$1" "$2"); fi
  jq -r --argjson t "$2" --arg id "$3" --argjson rule "$rule" '
    def ep: sub("\\.[0-9]+"; "") | fromdateiso8601;
    if has("version") | not then "old"
    elif .version != 1 then "unsupported"
    else .rule.max_age_seconds as $age
      | ([.accounts[] | select(.id == $id)] | first) as $a
      | if $a == null or $a.evidence != "fresh" or $a.observed_at == null or ($t - ($a.observed_at | ep)) > $age then "unknown"
        elif $rule.holds != true then "room"
        elif $a.remaining < $rule.line and $a.resetsAt != null and ($a.resetsAt | ep) > $t then "low"
        else "room" end
    end' <<< "$1"
}

# home_picked <t> <entry>: the home's own answer for that account, in the same words.
home_picked() {
  if fm_claude_limits_account_low "$H/state" "$H/config" "$2" "$1" >/dev/null; then echo low; else echo not-low; fi
}

test_the_bridge_switches_rules_at_each_boundary_from_the_record_alone() {
  local from=$((NOW + 600)) until=$((NOW + 4200)) record t want
  new_home bridge-boundary
  exception "$(iso "$from")" "$(iso "$until")" 1 no
  reading "$A" 8 "$LATER"
  reading "$B" 8 "$LATER"
  tick "$NOW" || fail "the tick before from should run"
  record=$(cat "$H/state/claude-limits.json")
  assert_equals standing "$(jq -r .rule.kind <<< "$record")" "the record before from is under the standing rule"
  assert_equals "$(rule_of "$H" "$from" | jq -c '{kind, from, until, holds, line, key}')" "$(jq -c .rule.next <<< "$record")" \
    "and already carries the dated rule that starts at from"
  for t in $((from - 1)) "$from"; do
    assert_equals "$(rule_of "$H" "$t" | jq -c '{kind, from, until, holds, line, key}')" "$(bridge_rule "$record" "$t")" \
      "at $(iso "$t") the Bridge reads the home's rule from a record written before it"
  done
  assert_equals low "$(bridge_picked "$record" $((from - 1)) a)" "a second before from, fresh 8% holds for the Bridge"
  assert_equals low "$(home_picked $((from - 1)) "$A")" "and for the home"
  assert_equals room "$(bridge_picked "$record" "$from" a)" "at from it holds nothing for the Bridge, with no new record"
  assert_equals not-low "$(home_picked "$from" "$A")" "nor for the home"
  # A record written under the dated rule carries the standing rule for its until.
  tick $((until - 1200)) || fail "a tick under the dated rule should run"
  record=$(cat "$H/state/claude-limits.json")
  assert_equals temporary "$(jq -r .rule.kind <<< "$record")" "the record under the dated rule names it"
  assert_equals '{"kind":"standing","from":null,"until":null,"holds":true,"line":15,"key":"standing:15"}' "$(jq -c .rule.next <<< "$record")" \
    "and the standing rule that follows it"
  for t in $((until - 1)) "$until"; do
    assert_equals "$(rule_of "$H" "$t" | jq -c '{kind, from, until, holds, line, key}')" "$(bridge_rule "$record" "$t")" \
      "at $(iso "$t") the Bridge reads the home's rule"
    want=$(home_picked "$t" "$A")
    case "$want:$(bridge_picked "$record" "$t" a)" in low:low | not-low:room) ;; *) fail "at $(iso "$t") the Bridge and the home disagree on the picked account" ;; esac
  done
  assert_equals low "$(bridge_picked "$record" "$until" a)" "at until fresh 8% holds again, before the home writes"
  # The key is a decision key: a coming rule, or a fault, does not change it.
  assert_equals standing:15 "$(rule_of "$H" "$NOW" | jq -r .key)" "a standing rule with a dated one ahead keeps the standing key"
  rm -f "$H/config/claude-limits-exception"
  assert_equals standing:15 "$(rule_of "$H" "$NOW" | jq -r .key)" "and has the same key as no dated rule at all"
  pass "a record written on either side of a boundary gives the Bridge the home's rule and answer at that boundary"
}

test_the_tick_publishes_the_rule_each_account_and_the_code() {
  local until=$((NOW + 3600)) out
  new_home publish
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  reading "$A" 8 "$LATER"
  reading "$B" 0.5 "$SOON"
  tick "$NOW" || fail "the tick should run"
  out=$(jq -c '{version, best_account, code, rule: (.rule | {home, scope, kind, from, until, holds, line, standing_line, max_age_seconds, next_change, error})}' "$H/state/claude-limits.json")
  assert_equals "$(jq -cn --arg until "$(iso "$until")" --arg from "$(iso $((NOW - 86400)))" --arg code "$(git -C "$ROOT" rev-parse --short=12 HEAD)" '{version: 1, best_account: "a", code: $code,
    rule: {home: "publish", scope: "account-wide", kind: "temporary", from: $from, until: $until, holds: false, line: 1,
           standing_line: 15, max_age_seconds: 1800, next_change: $until, error: null}}')" "$out" "the record publishes the rule, the best account and the code"
  assert_equals "a fresh $(iso "$NOW") 8|b fresh $(iso "$NOW") 0.5" \
    "$(jq -r '[.accounts[] | "\(.id) \(.evidence) \(.observed_at) \(.remaining)"] | join("|")' "$H/state/claude-limits.json")" \
    "each account carries its safe id, its evidence and when it was read"
  tick "$until" || fail "the boundary tick should run"
  out=$(jq -c '{state, best_account, kind: .rule.kind, holds: .rule.holds, line: .rule.line, key: .rule.key, rule_key}' "$H/state/claude-limits.json")
  assert_equals '{"state":"low","best_account":"a","kind":"standing","holds":true,"line":15,"key":"standing:15","rule_key":"standing:15"}' "$out" \
    "after until the record publishes the standing rule it was decided under"
  pass "a tick publishes the rule in force, each account's safe id and evidence, the best account and the code it ran"
}

test_each_evidence_class_is_told_apart_from_zero() {
  local readings got want
  new_home evidence
  printf 'plain-name\nop://Vault/item-one/credential\n/x/folder-two/\nop://Vault/item-one/other\n' > "$H/config/claude-accounts"
  assert_equals "$(printf 'plain-name\tplain-name\nitem-one\top://Vault/item-one/credential\nfolder-two\t/x/folder-two/\nitem-one\top://Vault/item-one/other')" \
    "$(fm_claude_limits_account_rows "$H/config")" "each entry gets its safe id"
  readings=$(printf 'claude-account-quota:\n%s\n' "$(
    row plain-name all_models 0 "$SOON"
    uncertain rate "quota unknown (rate_limited: slow down)"
    uncertain old "reading is 3h0m old (reported 2029-12-31T21:00:00Z); use can only have grown since"
    uncertain noscope "no applicable quota scope"
    row wide all_models 150 "$SOON"
    row twice all_models 20 "$SOON"; row twice all_models 30 "$SOON"
    uncertain broken "quota-axi could not read this account"
    row signedout all_models 40 "$SOON"
    row unfinished all_models 40 "$SOON"
    row aged all_models 40 "$SOON")" | fm_claude_limits_readings "$NOW")
  readings=$(jq -c --argjson now "$NOW" 'map(. + {eligible: (if .account == "signedout" then false elif .account == "unfinished" then null else true end)}
    | if .account == "aged" then .read_at = ($now - 3 * 3600) else . end)' <<< "$readings")
  readings=$(jq -c '. + [{account: "*", remaining: null, resetsAt: null, read_at: 1, error: "quota-axi not installed", eligible: true}]' <<< "$readings")
  got=$(fm_claude_limits_evidence "$readings" "[]" "$NOW" "$FM_CLAUDE_LIMITS_STANDING_RULE" "$H/config" |
    jq -r '[.[] | "\(.account)=\(.evidence):\(.remaining)"] | join(" ")')
  want="plain-name=fresh:0 rate=rate-limited:null old=stale:null noscope=missing:null wide=contradictory:null twice=contradictory:null broken=error:null signedout=ineligible:40 unfinished=unchecked:40 aged=stale:40 *=missing:null"
  assert_equals "$want" "$got" "every class is told apart, and only a fresh reading of 0 reads as 0"
  got=$(fm_claude_limits_evidence "$readings" "[]" "$NOW" "$FM_CLAUDE_LIMITS_STANDING_RULE" "$H/config")
  assert_equals plain-name "$(jq -r '.[0].id' <<< "$got")" "a plain name is its own id"
  assert_equals null "$(jq -r '[.[] | .id | strings] | map(select(. != "plain-name")) | first' <<< "$got")" "unlisted accounts have no id"
  case "$got" in *op://*) fail "an op:// reference reached the published accounts" ;; esac
  got=$(fm_claude_limits_evidence '[{"account":"op://Vault/item-one/credential","remaining":40,"resetsAt":null,"read_at":1,"error":null,"eligible":true}]' "[]" "$NOW" "$FM_CLAUDE_LIMITS_STANDING_RULE" "$H/config")
  assert_equals null "$(jq -r '.[0].id' <<< "$got")" "an id two entries share is not published"
  got=$(fm_claude_limits_evidence "[{\"account\":\"plain-name\",\"remaining\":40,\"resetsAt\":null,\"read_at\":$((NOW - 10)),\"error\":null,\"eligible\":true}]" \
    "[{\"account\":\"plain-name\",\"resetsAt\":\"$(iso $((NOW - 5)))\"}]" "$NOW" "$FM_CLAUDE_LIMITS_STANDING_RULE" "$H/config")
  assert_equals stale "$(jq -r '.[0].evidence' <<< "$got")" "a reading from before a passed reset is stale"
  assert_equals unknown "$(field state "$(fm_claude_limits_decide "$(printf 'claude-account-quota:\n%s\n' "$(row wide all_models 150 "$SOON")" | fm_claude_limits_readings "$NOW" | jq -c 'map(. + {eligible: true})')" "[]" "$NOW")")" \
    "a contradictory reading decides nothing"
  pass "stale, missing, rate-limited, contradictory, ineligible, unchecked and failed readings are each named, and none reads as zero"
}

# contract_fields <record-json>: only the fields docs/configuration.md "Bridge
# contract" names, as the Bridge reads them.
contract_fields() {
  jq -c '{version, code, checked_at, best_account,
    rule: (.rule | {home, scope, kind, from, until, next_change, next, holds, line, standing_line, max_age_seconds, key, error}),
    accounts: [.accounts[] | {id, remaining, resetsAt, observed_at, eligible, evidence}]}' <<< "$1"
}

test_a_tick_publishes_every_evidence_class_and_only_safe_ids() {
  local root record bridge id want got
  new_home publish-classes
  for root in fresh rate noscope wide broken old signed; do mkdir -p "$H/acct/$root"; done
  { printf '%s\n' "$H/acct/fresh" "$H/acct/rate" "$H/acct/noscope" "$H/acct/wide" "$H/acct/broken" "$H/acct/old" "$H/acct/signed"
    printf 'op://Private-Vault/item-one/credential\n'; } > "$H/config/claude-accounts"
  reading "$H/acct/fresh" 40 "$LATER"
  rate_limited "$H/acct/rate"
  reading "$H/acct/noscope" 30 "$LATER"
  jq '.providers[0].quotaSemantics.effectiveAvailability[0].scope = "model:opus"' "$H/acct/noscope/quota.json" > "$H/q" && mv "$H/q" "$H/acct/noscope/quota.json"
  reading "$H/acct/wide" 30 "$LATER"
  jq '.providers[0].quotaSemantics.effectiveAvailability += [.providers[0].quotaSemantics.effectiveAvailability[0] | .effectivePercentRemaining = 40]' \
    "$H/acct/wide/quota.json" > "$H/q" && mv "$H/q" "$H/acct/wide/quota.json"
  reading "$H/acct/old" 30 "$LATER"
  observed "$H/acct/old" $((NOW - 3 * 3600))
  reading "$H/acct/signed" 40 "$SOON"
  touch "$H/acct/signed/signed-out"
  tick "$NOW" || fail "the tick should run"
  record=$(cat "$H/state/claude-limits.json")
  want="fresh=fresh:40:true rate=rate-limited:null:true noscope=missing:null:true wide=contradictory:null:true broken=error:null:true old=stale:30:true signed=ineligible:40:false item-one=ineligible:null:false"
  got=$(jq -r '[.accounts[] | "\(.id)=\(.evidence):\(.remaining):\(.eligible)"] | join(" ")' <<< "$record")
  assert_equals "$want" "$got" "the tick publishes each class, its percentage only beside the evidence, and each sign-in result"
  assert_equals "$LATER" "$(jq -r '.accounts[] | select(.id == "fresh") | .resetsAt' <<< "$record")" "a fresh reading publishes its reset"
  assert_equals "$SOON" "$(jq -r '.accounts[] | select(.id == "signed") | .resetsAt' <<< "$record")" "every reading with a reset publishes it"
  assert_equals "$(iso $((NOW - 3 * 3600)))" "$(jq -r '.accounts[] | select(.id == "old") | .observed_at' <<< "$record")" "a stale reading publishes when it was taken"
  assert_equals fresh "$(jq -r .best_account <<< "$record")" "the best account is the fresh one's id"
  assert_equals ok "$(jq -r .state <<< "$record")" "and the fleet is ok on it"
  for id in rate noscope wide broken old signed item-one; do
    assert_equals unknown "$(bridge_picked "$record" "$NOW" "$id")" "the Bridge reads $id as unknown, never as zero or low"
  done
  assert_equals room "$(bridge_picked "$record" "$NOW" fresh)" "and the fresh one as a measurement"
  # The Bridge's fields carry safe ids only: no path, no credential reference,
  # and the rule is plain values from a fixed set of names.
  bridge=$(contract_fields "$record")
  case "$bridge" in *op://* | *Private-Vault* | */* ) fail "a path or a credential reference reached the Bridge's fields: $bridge" ;; esac
  assert_contains "$record" "op://Private-Vault/item-one/credential" "the home's own account field still names its entry"
  assert_equals '["error","floors","from","holds","home","key","kind","line","max_age_seconds","next","next_change","scope","standing_line","until","version"]' \
    "$(jq -c '.rule | keys' <<< "$record")" "the published rule has exactly the documented names"
  jq -e '.rule | [to_entries[] | select(.value | type == "object" or type == "array") | .key] - ["next", "floors"] | length == 0' <<< "$record" >/dev/null || fail "the rule holds no nested policy but next and floors"
  jq -e '.rule.key | test("^(standing:[0-9.]+(:floors-[0-9]+)?|temporary:[0-9.]+:(yes|no):[0-9TZ:-]+:[0-9TZ:-]+)$")' <<< "$record" >/dev/null || fail "the key is a plain decision key"
  pass "a tick publishes every evidence class with its reset and sign-in result, the Bridge reads each but fresh as unknown, and its fields carry only safe ids"
}

# documented <kind>: the names docs/configuration.md "Bridge contract" lists:
# fields (top level and rule.), account (accounts[] fields) or evidence.
# shellcheck disable=SC2016 # backquotes in the patterns are Markdown, not shell.
documented() {
  awk '/^#### Bridge contract/ { on = 1; next } on && /^#/ { exit } on { print }' "$ROOT/docs/configuration.md" |
    case "$1" in
      fields) awk '/^`evidence` is one of:/ { exit } /^- `/ { sub(/:.*/, ""); n = split($0, w, "`"); for (i = 2; i <= n; i += 2) print w[i] }' |
        grep -v '^accounts\[\]$' | LC_ALL=C sort -u ;;
      account) sed -n 's/^  - `\([a-z_A-Z]*\)`:.*/\1/p' | LC_ALL=C sort -u ;;
      evidence) awk '/^`evidence` is one of:/ { e = 1; next } e && /^- `/ { sub(/^- `/, ""); sub(/`.*/, ""); print; next } e && /^$/ && n++ { exit }' | LC_ALL=C sort -u ;;
    esac
}

test_the_documented_bridge_contract_is_the_published_record() {
  local record want got
  new_home documented
  exception "$(iso $((NOW + 600)))" "$(iso $((NOW + 4200)))" 1 no
  reading "$A" 30 "$LATER"
  reading "$B" 8 "$SOON"
  tick "$NOW" || fail "the tick should run"
  record=$(cat "$H/state/claude-limits.json")
  want=$(documented fields)
  got=$(jq -r '(["version", "code", "checked_at", "best_account"][] as $k | select(has($k)) | $k),
    (.rule | keys[] | "rule.\(.)")' <<< "$record" | LC_ALL=C sort -u)
  assert_equals "$want" "$got" "every documented field is published, and every published rule field is documented"
  assert_equals "$(documented account)" "$(jq -r '.accounts[0] | keys[] | select(IN("id", "remaining", "resetsAt", "observed_at", "eligible", "evidence"))' <<< "$record" | LC_ALL=C sort -u)" \
    "each documented account field is on every reading"
  assert_equals "$(documented evidence)" "$(printf '%s\n' "$FM_CLAUDE_LIMITS_EVIDENCE_JQ" | grep -o '"[a-z-]*" *$\|then "[a-z-]*"\|else "[a-z-]*"' | grep -o '"[a-z-]*"' | tr -d '"' | LC_ALL=C sort -u)" \
    "the documented evidence classes are the ones the home can publish"
  pass "the Bridge contract in docs/configuration.md lists exactly the fields and evidence classes the record publishes"
}

# shape <record-json>: every path in the record, with array positions folded.
shape() { jq -r '[paths | map(if type == "number" then "[]" else . end) | join(".")] | unique[]' <<< "$1"; }

test_the_example_records_for_the_bridge_match_what_each_version_writes() {
  local ex="$ROOT/docs/examples/claude-limits" record t
  for f in old temporary standing unsupported; do
    [ -s "$ex/$f.json" ] || fail "the $f example record is supplied"
    assert_contains "$(cat "$ROOT/docs/configuration.md")" "(examples/claude-limits/$f.json)" "the Bridge contract links the $f example"
    case "$(cat "$ex/$f.json")" in *op://* | */Users/* | */var/* | */tmp/*) fail "the $f example names only neutral accounts" ;; esac
  done
  # Each new example has exactly the shape a tick of this version writes.
  new_home example-shape
  exception "$(iso $((NOW - 3600)))" "$(iso $((NOW + 3600)))" 1 no
  reading "$A" 8 "$LATER"
  reading "$B" 30 "$SOON"
  tick "$NOW" || fail "the tick should run"
  record=$(cat "$H/state/claude-limits.json")
  assert_equals "$(shape "$record")" "$(shape "$(cat "$ex/temporary.json")")" "the temporary example has the shape this version writes"
  t=$(jq -rn '"2026-12-29T19:31:00Z" | fromdateiso8601')
  assert_equals "$(jq -c '.rule | {kind, holds, line, key}' "$ex/standing.json")" '{"kind":"standing","holds":true,"line":15,"key":"standing:15"}' "the standing example is under the standing rule"
  # The old example is the older code's own record, read by the older reader.
  old_root
  assert_equals false "$(jq 'has("version") or has("rule")' "$ex/old.json")" "the old example has no published fields"
  assert_equals "$(jq -r '.accounts[0] | keys | sort | join(",")' "$ex/old.json")" "account,eligible,error,read_at,remaining,resetsAt" "and the older reading fields only"
  # What the Bridge makes of each, by its contract, a minute after the last write.
  assert_equals old "$(bridge_picked "$(cat "$ex/old.json")" $((t + 60)) claude-one)" "an old record is judged by nothing"
  assert_equals unsupported "$(bridge_picked "$(cat "$ex/unsupported.json")" $((t + 60)) claude-one)" "a version 2 record is unreadable"
  assert_equals room "$(bridge_picked "$(cat "$ex/temporary.json")" "$(jq -rn '"2026-12-29T19:29:00Z" | fromdateiso8601')" claude-one)" "under the dated rule 8% holds nothing"
  assert_equals low "$(bridge_picked "$(cat "$ex/temporary.json")" "$(jq -rn '"2026-12-29T19:30:00Z" | fromdateiso8601')" claude-one)" "at its end the same record holds 8%"
  assert_equals low "$(bridge_picked "$(cat "$ex/standing.json")" $((t + 60)) claude-one)" "and the standing record holds it"
  assert_equals unknown "$(bridge_picked "$(cat "$ex/standing.json")" $((t + 1801)) claude-one)" "until its reading is over 30 minutes old"
  mkdir -p "$TMP_ROOT/old-example/state" "$TMP_ROOT/old-example/config"
  cp "$ex/old.json" "$TMP_ROOT/old-example/state/claude-limits.json"
  printf '/home/builder/claude-one\n/home/builder/claude-two\n' > "$TMP_ROOT/old-example/config/claude-accounts"
  assert_equals "$(printf 'low 2027-01-02T08:00:00Z\n8 2027-01-02T08:00:00Z')" "$(old_read "$TMP_ROOT/old-example" $((t + 60)) unset /home/builder/claude-one)" \
    "the older reader reads the old example as it wrote it"
  pass "the old, new and unsupported example records are supplied beside the contract and match what each version writes"
}

test_an_older_reader_reads_a_new_record_unchanged() {
  local old="$TMP_ROOT/old-reader.sh" scenario t new_answer old_answer stripped line
  git -C "$ROOT" show ddcb2bdd:bin/fm-claude-limits-lib.sh > "$old" || fail "the older reader should be in the history"
  for scenario in low ok unknown temporary; do
    new_home "older-$scenario"
    case "$scenario" in
      low) reading "$A" 9 "$LATER"; reading "$B" 12 "$SOON" ;;
      ok) reading "$A" 9 "$LATER"; reading "$B" 40 "$SOON" ;;
      unknown) reading "$A" 9 "$LATER" ;;
      temporary) reading "$A" 8 "$LATER"; reading "$B" 0.5 "$SOON"
        exception "$(iso $((NOW - 3600)))" "$(iso $((NOW + 86400)))" 1 no ;;
    esac
    tick "$NOW" || fail "the $scenario tick should run"
    t=$((NOW + 60))
    new_answer=$(gate "$t")
    # shellcheck disable=SC2016 # the script expands its own arguments.
    # Under the dated rule the older code runs with the rollback line of 0
    # (docs/configuration.md "Rolling back"); otherwise with no line set.
    line=15
    [ "$scenario" != temporary ] || line=0
    old_answer=$(FM_CLAUDE_LIMITS_LINE=$line bash -c '. "$1"; fm_claude_limits_gate "$2" "$3" "$4"; fm_claude_limits_best "$2"; fm_claude_limits_account_low "$2" "$3" "$5" "$4" || echo none' _ \
      "$old" "$H/state" "$H/config" "$t" "$A")
    assert_equals "$new_answer" "$(head -n 1 <<< "$old_answer")" "the older reader gives the $scenario record's gate answer"
    assert_equals "$(fm_claude_limits_best "$H/state")" "$(sed -n 2p <<< "$old_answer")" "the older reader gives the $scenario record's best"
    assert_equals "$(fm_claude_limits_account_low "$H/state" "$H/config" "$A" "$t" || echo none)" "$(sed -n 3p <<< "$old_answer")" \
      "the older reader judges the $scenario record's account alike"
    # The new reader reads the record with every published field removed (an old record) the same way.
    stripped=$(jq -c 'del(.version, .rule, .rule_key, .code, .best_account) | .accounts |= map(del(.id, .evidence, .observed_at))' "$H/state/claude-limits.json")
    printf '%s\n' "$stripped" > "$H/state/claude-limits.json"
    assert_equals "$new_answer" "$(gate "$t")" "the new reader reads the $scenario record without its published fields alike"
  done
  pass "a record this version writes reads the same to the version before it, and an old record reads the same to this one"
}

# --- rolling back to the code before dated rules -----------------------------
# The older code (ddcb2bdd) runs from its own copy of bin/, with the rollback
# steps docs/configuration.md "Rolling back" gives: while the dated rule is in
# force, FM_CLAUDE_LIMITS_LINE=0 in every process; at its until, that line
# removed and the gate file's next_check_at set to 0, so the older tick decides
# again under 15 at once.
OLD_ROOT="$TMP_ROOT/old-root"
old_root() {
  [ -x "$OLD_ROOT/bin/fm-claude-limits.sh" ] && return 0
  mkdir -p "$OLD_ROOT"
  git -C "$ROOT" archive ddcb2bdd bin | tar -x -C "$OLD_ROOT" || fail "the older code should be in the history"
}

# old_tick <now> <home> <line|unset>: one tick of the older code.
old_tick() {
  local home=$2
  if [ "$3" = unset ]; then
    env -u FM_CLAUDE_LIMITS_LINE HOME="$home/user-home" PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" FM_CLAUDE_LIMITS_NOW="$1" "$OLD_ROOT/bin/fm-claude-limits.sh" tick
  else
    HOME="$home/user-home" PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CLAUDE_LIMITS_LINE="$3" \
      FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" FM_CLAUDE_LIMITS_NOW="$1" "$OLD_ROOT/bin/fm-claude-limits.sh" tick
  fi
}

# old_read <home> <now> <line|unset> <entry>: the older gate and picked-account
# answers for that home, one per line.
old_read() {
  # shellcheck disable=SC2016 # the script expands its own arguments.
  local script='. "$1"; fm_claude_limits_gate "$2/state" "$2/config" "$3"; fm_claude_limits_account_low "$2/state" "$2/config" "$4" "$3" || echo none'
  if [ "$3" = unset ]; then
    env -u FM_CLAUDE_LIMITS_LINE bash -c "$script" _ "$OLD_ROOT/bin/fm-claude-limits-lib.sh" "$1" "$2" "$4"
  else
    FM_CLAUDE_LIMITS_LINE=$3 bash -c "$script" _ "$OLD_ROOT/bin/fm-claude-limits-lib.sh" "$1" "$2" "$4"
  fi
}

# new_read <home> <now> <entry>: this version's answers, in the same shape.
new_read() {
  fm_claude_limits_gate "$1/state" "$1/config" "$2"
  fm_claude_limits_account_low "$1/state" "$1/config" "$3" "$2" || echo none
}

# rollback_end <home>: the rollback step at the rule's until.
rollback_end() {
  jq '.next_check_at = 0' "$1/state/claude-limits.json" > "$1/state/g" && mv "$1/state/g" "$1/state/claude-limits.json"
}

test_a_rollback_gives_the_same_decisions_on_both_sides_of_the_rule_end() {
  local until=$((NOW + 3600)) pct t1 t2 hn ho hc an ao
  old_root
  for pct in 0.5 8 14.9 15; do
    t1=$((until - 600)); t2=$until
    # The same accounts in three homes: one on this version, one rolled back
    # before the rule began (its records are the older code's own, the old
    # baseline), one rolled back from this version's records just before until.
    for home in new old cached; do
      new_home "rollback-$home-${pct/./-}"
      exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
      reading "$A" "$pct" "$LATER"
      reading "$B" "$pct" "$LATER"
      case "$home" in new) hn=$H ;; old) ho=$H ;; cached) hc=$H ;; esac
    done
    # While the rule is in force: this version beside the older code at line 0.
    tick "$t1" "$hn" || fail "the tick should run"
    tick "$t1" "$hc" || fail "the tick should run"
    old_tick "$t1" "$ho" 0 || fail "the older tick should run"
    an=$(new_read "$hn" "$t1" "$hn/acct/a")
    assert_equals "$an" "$(old_read "$ho" "$t1" 0 "$ho/acct/a")" "$pct% before until: the older code on its own records decides alike"
    assert_equals "$an" "$(old_read "$hc" "$t1" 0 "$hc/acct/a")" "$pct% before until: the older code on this version's records decides alike"
    # At until: this version needs no step; the rolled-back homes take theirs.
    tick "$t2" "$hn" || fail "the tick at until should run"
    an=$(new_read "$hn" "$t2" "$hn/acct/a")
    if [ "$pct" != 15 ]; then
      assert_equals go "$(old_read "$hc" "$t2" unset "$hc/acct/a" | head -n 1)" \
        "$pct% at until: without the step the older code trusts the cached record, which is why the step exists"
    fi
    for ho_or_hc in "$ho" "$hc"; do
      rollback_end "$ho_or_hc"
      old_tick "$t2" "$ho_or_hc" unset || fail "the older tick at until should run"
    done
    ao=$(old_read "$ho" "$t2" unset "$ho/acct/a")
    assert_equals "$an" "$ao" "$pct% at until: the older code on its own records decides alike after the step"
    assert_equals "$an" "$(old_read "$hc" "$t2" unset "$hc/acct/a")" "$pct% at until: and on records this version wrote"
    case "$pct:$(head -n 1 <<< "$an")" in 15:go | 0.5:low* | 8:low* | 14.9:low*) ;; *) fail "$pct% at until reads $an" ;; esac
  done
  pass "rolled back with the documented steps, the older code makes the same fleet and picked-account decisions on both sides of the rule's end"
}

# --- the replay across the rule's end -----------------------------------------
# The rule a home installs at rollout (docs/configuration.md "Dated rule"):
# below any reading, low allowance holds nothing until 29 December 2026 at
# 19:30 UTC, and the standing 15% rule is back from that second on. The values
# are the approved instruction's; the file the operator writes from it is the
# one thing every reader consults.
ROLLOUT_FROM=2026-12-22T00:00Z
ROLLOUT_UNTIL=2026-12-29T19:30Z
ROLLOUT_END=$(jq -rn '"2026-12-29T19:30:00Z" | fromdateiso8601')
ROLLOUT_RESET=$((ROLLOUT_END + 2 * 86400))

rollout_rule() {
  printf '# the dated rule written at rollout\nfrom=%s\nuntil=%s\nline=1\nholds=no\n' "$ROLLOUT_FROM" "$ROLLOUT_UNTIL" > "$1/claude-limits-exception"
}

test_the_rollout_rule_ends_on_29_december_at_19_30_utc() {
  local out t
  new_home rollout-rule
  rollout_rule "$H/config"
  out=$(rule_of "$H" $((ROLLOUT_END - 1)))
  assert_equals "temporary false 1 2026-12-29T19:30:00Z" "$(jq -r '"\(.kind) \(.holds) \(.line) \(.until)"' <<< "$out")" \
    "one second before 19:30 UTC on 29 December no reading can hold a start"
  for t in "$ROLLOUT_END" $((ROLLOUT_END + 1)) $((ROLLOUT_END + 86400)); do
    out=$(rule_of "$H" "$t")
    assert_equals "standing true 15 null" "$(jq -r '"\(.kind) \(.holds) \(.line) \(.error)"' <<< "$out")" "from 19:30 UTC the standing 15% rule is back ($t)"
  done
  # A restart is a fresh process reading the same file at the same clock.
  assert_equals standing:15 "$(field key "$(bash -c '. "$1"; fm_claude_limits_rule "$2" "$3"' _ "$ROOT/bin/fm-claude-limits-lib.sh" "$H/config" "$ROLLOUT_END")")" \
    "a restarted reader agrees at the expiry"
  # Installed late, after it ended, the same file is never in force.
  new_home rollout-late
  rollout_rule "$H/config"
  assert_equals standing:15 "$(field key "$(rule_of "$H" $((ROLLOUT_END + 60)))")" "the rule installed after its end is not reinstated"
  pass "the rollout rule holds nothing until 29 December 2026 at 19:30 UTC, then the standing rule is back, across a restart and a late install"
}

# rate_limited <root>: the provider refuses that root's read, as quota-axi
# reports a vendor rate limit (exit 1 with the state named).
rate_limited() {
  jq -n '{schemaVersion: 5, providers: [{provider: "claude",
    state: {status: "rate_limited", error: "Claude quota endpoint rate limited"},
    quotaSemantics: {status: "unknown", effectiveAvailability: []}}]}' > "$1/quota.json"
  : > "$1/exit-1"
}

test_a_provider_refusal_under_the_rule_stays_a_refusal_with_no_retry() {
  local until=$((NOW + 3600))
  new_home refusal
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  rate_limited "$A"
  rate_limited "$B"
  tick "$NOW" || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "a refused read is not room: the gate is unknown"
  assert_equals "rate-limited null|rate-limited null" "$(jq -r '[.accounts[] | "\(.evidence) \(.remaining)"] | join("|")' "$H/state/claude-limits.json")" \
    "each refused read is published as rate-limited, never as a percentage"
  assert_equals "$((NOW + 900))" "$(gate_field next_check_at)" "the next read keeps the normal rhythm"
  tick $((NOW + 60)) || fail "an early tick should run"
  tick $((NOW + 600)) || fail "an early tick should run"
  assert_equals 2 "$(read_count)" "no read is retried before the normal next check"
  case "$(gate $((NOW + 60)))" in unknown*) ;; *) fail "the gate reads the refusal as unknown: $(gate $((NOW + 60)))" ;; esac
  assert_equals 0 "$(notice_wakes)" "a refusal opens no wait and sends no wait notice"
  assert_equals 1 "$(wake_count)" "firstmate is told once that the limits cannot be read"
  # The same refusal beside a fresh 0.5% reading after the rule's end decides
  # nothing low on its own: the refused account could be the roomier.
  rm -f "$B/exit-1"
  reading "$B" 0.5 "$SOON"
  tick "$until" || fail "the tick after until should run"
  assert_equals unknown "$(gate_field state)" "a refusal beside a fresh low reading is unknown after the rule's end"
  case "$(gate "$until")" in unknown*) ;; *) fail "a start after the end is not held by a refusal: $(gate "$until")" ;; esac
  assert_equals 0 "$(notice_wakes)" "still no wait notice"
  pass "a provider refusal under the dated rule stays an unknown, unmeasured read with no retry before the normal next check, and never makes a wait"
}

test_recovery_after_the_rule_end_tells_once_per_episode() {
  local until=$((NOW + 3600)) soon=$((NOW + 2 * 3600)) next
  next=$((soon + 7 * 86400))
  new_home recovery
  exception "$(iso $((NOW - 86400)))" "$(iso "$until")" 1 no
  reading "$A" 8 "$(iso "$soon")"
  reading "$B" 0.5 "$(iso "$soon")"
  tick $((until - 300)) || fail "the tick before until should run"
  assert_equals ok "$(gate_field state)" "before the end fresh 8% and 0.5% are ok"
  tick "$until" || fail "the tick at until should run"
  assert_equals low "$(gate_field state)" "at the end the same readings are low"
  assert_equals 1 "$(notice_wakes)" "one wait notice opens the episode"
  # In between: one account's reading goes stale (no read), then a refused read.
  rm -f "$A/quota.json"
  tick $((until + 900)) || fail "the tick should run"
  assert_equals unknown "$(gate_field state)" "a missing reading beside a low one is unknown, not low"
  rate_limited "$A"
  tick $((until + 1800)) || fail "the tick should run"
  assert_equals 1 "$(notice_wakes)" "stale and refused reads add no notice"
  # The reset passes and both accounts read fresh at or over 15%.
  rm -f "$A/exit-1"
  reading "$A" 15 "$(iso "$next")"
  reading "$B" 40 "$(iso "$next")"
  tick "$soon" || fail "the tick at the reset should run"
  assert_equals ok "$(gate_field state)" "fresh readings at or over 15% after the reset are ok"
  assert_equals 2 "$(notice_wakes)" "one close notice ends the episode"
  tick $((soon + 900)) || fail "the next tick should run"
  tick $((soon + 1800)) || fail "the next tick should run"
  assert_equals go "$(bash -c '. "$1"; fm_claude_limits_gate "$2" "$3" "$4"' _ "$ROOT/bin/fm-claude-limits-lib.sh" "$H/state" "$H/config" $((soon + 1800)))" \
    "a restarted reader agrees"
  assert_equals 2 "$(notice_wakes)" "later ticks and a restart add no notice"
  assert_equals 1 "$(gate_field episode)" "it was one episode"
  pass "after the rule's end, stale and refused reads make no wait and recovery tells once per episode"
}

# replay_home <name>: a start_home whose accounts a stand-in quota-axi reads
# from each root's quota.json, with the rollout rule, and a spec whose account
# move picked acct-b. Sets H.
replay_home() {
  start_home "$1"
  cat > "$H/fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
[ -f "${CLAUDE_CONFIG_DIR:-/nonexistent}/quota.json" ] || exit 1
cat "$CLAUDE_CONFIG_DIR/quota.json"
SH
  chmod +x "$H/fakebin/quota-axi"
  # The project admits one worker and task-r holds it, so a spawn the limits
  # gate lets go on stops at the capacity check just after it (exit 75 with the
  # capacity line), launching nothing.
  printf 'project 1\n' > "$H/home/config/project-capacity"
  rollout_rule "$H/home/config"
  jq -n '{v: 1, order: {}, moves: [{id: "a", kind: "account", spec: "acme/widgets#42", project: "acme/widgets", state: "made", seq: 1, value: "acct-b"}]}' \
    > "$H/home/state/moves.json"
}

# replay_tick <now>: the real tick of the replay home at <now>.
replay_tick() {
  HOME="$H/user-home" PATH="$H/fakebin:$PATH" FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" \
    FM_CONFIG_OVERRIDE="$H/home/config" FM_DATA_OVERRIDE="$H/home/data" FM_BRIDGE_CHAT_NO_SPAWN=1 \
    FM_CLAUDE_LIMITS_NOW="$1" "$TICK" tick
}

# replay_moves <now> <floor|launch>: the picked account's own answer, from the
# real fm-moves.sh, as `wait` or `go`.
replay_moves() {
  local rc=0
  if [ "$2" = floor ]; then
    FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" FM_CONFIG_OVERRIDE="$H/home/config" FM_CLAUDE_LIMITS_NOW="$1" \
      "$ROOT/bin/fm-moves.sh" floor 'acme/widgets#42' >/dev/null 2>&1 || rc=$?
    [ "$rc" = 0 ] && echo wait || echo go
  else
    FM_HOME="$H/home" FM_STATE_OVERRIDE="$H/home/state" FM_CONFIG_OVERRIDE="$H/home/config" FM_CLAUDE_LIMITS_NOW="$1" \
      "$ROOT/bin/fm-moves.sh" launch 'acme/widgets#42' claude default acct-b >/dev/null 2>&1 || rc=$?
    case "$rc" in 75) echo wait ;; 0) echo go ;; *) echo "error $rc" ;; esac
  fi
}

# replay_starts <now> <n>: a fresh Claude spawn of task <n> and a relaunch of
# task-r, each from the spy root at <now>. Prints `<spawn verdict>|<relaunch
# verdict>` as each took it from its one fm_claude_limits_gate read, with
# `waited` when the limits held it and `went-on` when they let it go on.
replay_starts() {
  local out rc spawn relaunch
  mkdir -p "$H/home/data/$2"
  cp "$H/home/data/task-l/brief.md" "$H/home/data/$2/brief.md"
  : > "$H/gate.log"
  rc=0
  out=$(FM_CLAUDE_LIMITS_NOW=$1 run_start spawn "$2" "$H/project" --mode no-mistakes --yolo off --harness claude) || rc=$?
  case "$rc:$out" in
    75:*"deferred: Claude limits are low"*) spawn=waited ;;
    *"Claude limits"*) spawn="odd: $out" ;;
    75:*"deferred: project project admits 1 worker(s)"*) spawn=went-on ;;
    *) spawn="failed: $out" ;;
  esac
  rc=0
  out=$(FM_CLAUDE_LIMITS_NOW=$1 run_start control task-r relaunch --note "next session") || rc=$?
  # A relaunch the gate lets go on is then stopped by the stand-in pane, whose
  # composer cannot be proven empty; that refusal comes after the gate.
  case "$rc:$out" in 1:*"refused: Claude limits are low"*) relaunch=waited ;; *"Claude limits"*) relaunch="odd: $out" ;; *) relaunch=went-on ;; esac
  [ "$(wc -l < "$H/gate.log" | tr -d ' ')" = 2 ] || fail "the spawn and the relaunch should each read the gate once at $1: $(cat "$H/gate.log")"
  printf '%s %s|%s %s\n' "$spawn" "$(sed -n 1p "$H/gate.log" | cut -f2 | cut -d' ' -f1)" "$relaunch" "$(sed -n 2p "$H/gate.log" | cut -f2 | cut -d' ' -f1)"
}

# The replay: two homes with the same rule, the same clock on each side of the
# rule's end, fresh readings of 0.5%, 8%, 14.9% and exactly 15% on both
# accounts, and a reading three hours old. At each clock it records the real
# tick, a fresh Claude spawn, a relaunch, and the picked account's floor and
# launch, and checks that they agree with each other and across the homes.
test_replay_both_sides_of_the_rule_end_in_two_homes() {
  local home pct t n=0 want starts tick_state wakes old bridge answers='' main_answers=''
  [ -s "$TMP_ROOT/old-reader.sh" ] || git -C "$ROOT" show ddcb2bdd:bin/fm-claude-limits-lib.sh > "$TMP_ROOT/old-reader.sh" ||
    fail "the older reader should be in the history"
  for home in main mate; do
    replay_home "replay-$home"
    for pct in 0.5 8 14.9 15 old; do
      rm -f "$H/home/state/claude-limits.json" "$H/home/state/.wake-queue" "$H/home/state/.wake-queue.seq" "$H/home/state/.account-low-told"
      if [ "$pct" = old ]; then
        reading "$H/acct-a" 0.5 "$(iso "$ROLLOUT_RESET")"
        reading "$H/acct-b" 0.5 "$(iso "$ROLLOUT_RESET")"
        replay_tick $((ROLLOUT_END - 60 - 3 * 3600)) || fail "the early tick should run"
      else
        reading "$H/acct-a" "$pct" "$(iso "$ROLLOUT_RESET")"
        reading "$H/acct-b" "$pct" "$(iso "$ROLLOUT_RESET")"
      fi
      for t in $((ROLLOUT_END - 60)) "$ROLLOUT_END" $((ROLLOUT_END + 60)); do
        n=$((n + 1))
        [ "$pct" = old ] || replay_tick "$t" || fail "the $pct% tick at $t should run"
        tick_state=$(jq -r .state "$H/home/state/claude-limits.json")
        starts=$(replay_starts "$t" "task-$n")
        if [ "$pct" = old ]; then
          want="went-on unknown|went-on unknown go go"
        elif [ "$t" -lt "$ROLLOUT_END" ] || [ "$pct" = 15 ]; then
          want="went-on go|went-on go go go"
        else
          want="waited low|waited low wait wait"
        fi
        assert_equals "$want" "$starts $(replay_moves "$t" floor) $(replay_moves "$t" launch)" \
          "$home home, $pct% at $(iso "$t"): the spawn, the relaunch and the picked account agree"
        # The Bridge, reading only the published record by its contract, agrees.
        case "$pct:$want" in old:*) bridge=unknown ;; *:waited*) bridge=low ;; *) bridge=room ;; esac
        assert_equals "$bridge" "$(bridge_picked "$(cat "$H/home/state/claude-limits.json")" "$t" acct-b)" \
          "$home home, $pct% at $(iso "$t"): the Bridge's reading of the picked account agrees"
        [ "$pct" = old ] || [ "$tick_state" = "$(case "$want" in waited*) echo low ;; *) echo ok ;; esac)" ] ||
          fail "$home home, $pct% at $(iso "$t"): the tick recorded $tick_state"
        wakes=$(cut -f5 "$H/home/state/.wake-queue" 2>/dev/null)
        if [ "$t" -lt "$ROLLOUT_END" ] || [ "$pct" = 15 ] || [ "$pct" = old ]; then
          assert_not_contains "$wakes" 'account-low' "$home home, $pct% at $(iso "$t"): no card is asked for the picked account"
          assert_not_contains "$wakes" 'claude-limits' "$home home, $pct% at $(iso "$t"): no limits alert goes out"
        else
          assert_equals 1 "$(grep -c 'account-low' <<< "$wakes")" "$home home, $pct% at $(iso "$t"): the picked account is told of once"
          assert_equals 1 "$(grep -Ec 'claude-limits:open:' "$H/home/state/.wake-queue")" "$home home, $pct% at $(iso "$t"): one wait alert in the episode"
        fi
        # Rollback: the reader before dated rules gives the fleet answer the
        # new one gives, on the record the tick wrote at this clock.
        if [ "$pct" != old ]; then
          # shellcheck disable=SC2016 # the script expands its own arguments.
          old=$(env -u FM_CLAUDE_LIMITS_LINE bash -c '. "$1"; fm_claude_limits_gate "$2" "$3" "$4"' _ "$TMP_ROOT/old-reader.sh" "$H/home/state" "$H/home/config" "$t")
          assert_equals "$(fm_claude_limits_gate "$H/home/state" "$H/home/config" "$t")" "$old" "$home home, $pct% at $(iso "$t"): the older reader agrees"
        fi
        answers="$answers$pct@$t=$starts;"
      done
    done
    [ "$home" = main ] && n=0 && main_answers=$answers && answers=''
  done
  assert_equals "$main_answers" "$answers" "the two homes give the same answers at the same clock"
  pass "on both sides of the rule's end, launch, relaunch, the tick, the picked account and the Bridge's reading agree in two homes, and the older reader agrees with each record"
}

# --- account floors from the Bridge ------------------------------------------
# The tick reads each account's floor from a stand-in Bridge on 127.0.0.1 and
# keeps the last good read; a picked account is low under its own floor.

# floors_bridge <name> <floors-json>: a stand-in Bridge serving <floors-json>
# (null for none) as the floors contract; sets FB (its state file) and FB_PID.
floors_bridge() {
  local dir="$TMP_ROOT/floors-$1" i=0
  mkdir -p "$dir"
  jq -n --argjson f "$2" '{boards: {}, leads: ["main"], next_id: 1} + (if $f == null then {} else {floors: $f} end)' > "$dir/state.json"
  python3 "$STANDIN" "$dir/state.json" "$dir/port" >/dev/null 2>&1 &
  FB_PID=$!
  while [ ! -s "$dir/port" ]; do
    i=$((i + 1)); [ "$i" -lt 100 ] || fail "the stand-in Bridge did not start"; sleep 0.05
  done
  FB="$dir/state.json"
}

# floors <revision> <floor of A> <floor of B>: the contract's data for the two
# accounts, as the Bridge serves it: firstmate's account id, and the key in the
# Bridge's own form of the entry, which need not be the home's.
floors() {
  jq -cn --arg r "$1" --argjson a "$2" --argjson b "$3" '{revision: $r, accounts: [
    {id: "a", name: "Main", key: "/on-the-bridge/a", floor: $a, changed_at: null},
    {id: "b", name: "Second", key: "/on-the-bridge/b", floor: $b, changed_at: "2030-01-01T00:00:00.000000Z"}]}'
}

set_floors() { jq --argjson f "$1" '.floors = $f' "$FB" > "$FB.new" && mv -f "$FB.new" "$FB"; }
floors_tick() { FM_BRIDGE_CHAT_NO_SPAWN=1 tick "$@"; }
held() { fm_claude_limits_account_low "$H/state" "$H/config" "$1" "$2" >/dev/null; }

# floors_of <config-dir> <floors-file-json>: fm_claude_limits_floors of a home.
floors_of() {
  local d
  d=$(mktemp -d "$TMP_ROOT/floors-of.XXXXXX")
  printf '%s\n' "$2" > "$d/claude-limits-floors.json"
  fm_claude_limits_floors "$d" "$1"
}

test_a_floor_finds_its_account_by_id_and_never_by_an_ambiguous_one() {
  local c="$TMP_ROOT/floors-match"
  mkdir -p "$c"
  printf 'ordinary\ndefault op://Private/claude-account-2/credential\n' > "$c/claude-accounts"
  # The Bridge's own answer: its key names another vault for the same account.
  assert_equals '{"ordinary":15,"op://Private/claude-account-2/credential":3}' \
    "$(floors_of "$c" '{"version":1,"ids":{"ordinary":15,"claude-account-2":3},"floors":{"ordinary":15,"op://firstmate/claude-account-2/credential":3}}' | jq -c .)" \
    "each entry takes its account id's floor, whatever vault the Bridge's key names"
  printf 'op://Private/claude-account-2/credential\nop://Other/claude-account-2/credential\n' > "$c/claude-accounts"
  assert_equals '{"op://Other/claude-account-2/credential":20}' \
    "$(floors_of "$c" '{"version":1,"ids":{"claude-account-2":3},"floors":{"op://Other/claude-account-2/credential":20}}' | jq -c .)" \
    "an id two entries share matches neither; only an exact key still does"
  assert_equals '{}' "$(floors_of "$c" '{"version":1,"ids":{"claude-account-2":"3"},"floors":{}}' | jq -c .)" "a file that is not whole gives no floors"
  pass "a floor finds its account by firstmate's id, never by an id two entries share, else by its exact key"
}

test_a_picked_account_follows_its_floor_from_the_bridge_and_keeps_the_last_good_read() {
  local out
  new_home floors-proof
  floors_bridge proof "$(floors v1 15 3)"
  join_chat "$H" "$FB" main
  reading "$A" 40 "$LATER"
  reading "$B" 10 "$LATER"
  floors_tick "$NOW" || fail "the tick should run"
  assert_equals go "$(gate "$NOW")" "the fleet reads ok with Main at 40"
  held "$B" "$NOW" && fail "Second at 10% with its floor 3 should start"
  held "$A" "$NOW" && fail "Main at 40% should start"
  assert_equals '{"a":15,"b":3}' "$(jq -cS '.rule.floors' "$H/state/claude-limits.json")" "the floors are published by safe id"
  ! grep -qF "$H/acct" <<< "$(jq -c '.rule' "$H/state/claude-limits.json")" || fail "no account entry is published in the rule"
  set_floors "$(floors v1 15 12)"
  floors_tick "$((NOW + 60))" || fail "the next tick should run"
  held "$B" "$((NOW + 60))" || fail "Second at 10% with its floor raised to 12 should hold at the next tick"
  held "$A" "$((NOW + 60))" && fail "Main at 40% should still start"
  assert_equals go "$(gate "$((NOW + 60))")" "the fleet still reads ok"
  kill "$FB_PID" 2>/dev/null; wait "$FB_PID" 2>/dev/null
  floors_tick "$((NOW + 120))" || fail "a tick with the Bridge stopped should run"
  held "$B" "$((NOW + 120))" || fail "with the Bridge stopped Second still holds on its last good floor of 12"
  out=$(status "$((NOW + 120))")
  assert_contains "$out" "floors: the last good read, 1 min ago; the latest read failed: the Bridge could not be reached" "status says the floors are the last good read"
  assert_contains "$out" "account $B: 10% left" "status shows Second"
  assert_contains "$out" "floor 12% (last good read)" "Second's floor in use is the last good read, not 15"
  assert_contains "$out" "floor 15% (last good read)" "Main's floor in use is the last good read"
  pass "a picked account starts under its old floor, holds at the next tick under a raised one while the other starts, and keeps the last good floor with the Bridge stopped"
}

test_a_revision_it_does_not_know_keeps_the_last_good_floors_or_15() {
  local out
  new_home floors-revision
  floors_bridge revision "$(floors v2 15 3)"
  join_chat "$H" "$FB" main
  reading "$A" 40 "$LATER"
  reading "$B" 10 "$LATER"
  floors_tick "$NOW" || fail "the tick should run"
  held "$B" "$NOW" || fail "with no good read ever Second at 10% is under the fallback 15"
  out=$(status "$NOW")
  assert_contains "$out" "floors: none read from the Bridge yet (the answer carried no revision this home knows), so 15% is the fallback floor" "status says nothing was read"
  assert_contains "$out" "floor 15% (fallback)" "each account's floor is the fallback"
  set_floors "$(floors v1 15 3)"
  floors_tick "$((NOW + 60))" || fail "the tick should run"
  held "$B" "$((NOW + 60))" && fail "a good read of floor 3 lets Second start"
  set_floors "$(floors v2 15 50)"
  floors_tick "$((NOW + 120))" || fail "the tick should run"
  held "$B" "$((NOW + 120))" && fail "an unknown revision is not read: Second keeps its last good floor of 3"
  assert_contains "$(status "$((NOW + 120))")" "the latest read failed: the answer carried no revision this home knows" "status names the unknown revision"
  kill "$FB_PID" 2>/dev/null; wait "$FB_PID" 2>/dev/null
  pass "an answer with a revision this home does not know is not read: the last good floors stay, or 15 with none"
}

test_a_home_with_no_bridge_uses_15_for_every_account() {
  local out
  new_home floors-none
  reading "$A" 40 "$LATER"
  reading "$B" 14.9 "$LATER"
  floors_tick "$NOW" || fail "the tick should run"
  assert_absent "$H/state/claude-limits-floors.json" "a home that names no Bridge keeps no floors file"
  held "$B" "$NOW" || fail "14.9% is under the fallback 15"
  reading "$B" 15 "$LATER"
  floors_tick "$((NOW + 900))" || fail "the tick should run"
  held "$B" "$((NOW + 900))" && fail "exactly 15% is not under the fallback 15"
  out=$(status "$((NOW + 900))")
  assert_contains "$out" "floors: none read from the Bridge yet (none tried), so 15% is the fallback floor" "status says no floors were read"
  assert_contains "$out" "floor 15% (fallback)" "each account's floor is the fallback"
  pass "with no good read ever every account's floor is 15"
}

test_exactly_the_floor_is_not_low() {
  local readings
  readings="[{\"account\":\"a\",\"remaining\":10,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true},
    {\"account\":\"b\",\"remaining\":3,\"resetsAt\":\"$SOON\",\"read_at\":$NOW,\"error\":null,\"eligible\":true}]"
  rule() { jq -c --argjson f "$1" '. + {floors: $f}' <<< "$FM_CLAUDE_LIMITS_STANDING_RULE"; }
  assert_equals ok "$(field state "$(fm_claude_limits_decide "$readings" '[]' "$NOW" "$(rule '{"a":12,"b":3}')")")" "b exactly at its floor 3 is not low"
  assert_equals low "$(field state "$(fm_claude_limits_decide "$readings" '[]' "$NOW" "$(rule '{"a":12,"b":3.1}')")")" "both under their own floors read low"
  assert_equals ok "$(field state "$(fm_claude_limits_decide "$readings" '[]' "$NOW" "$(rule '{"a":10,"b":50}')")")" "a exactly at its floor 10 is not low"
  assert_equals ok "$(field state "$(fm_claude_limits_decide "$readings" '[]' "$NOW" "$(rule '{"a":0,"b":0}')")")" "a floor of 0 is no floor"
  new_home floors-exact
  floors_bridge exact "$(floors v1 15 10)"
  join_chat "$H" "$FB" main
  reading "$A" 40 "$LATER"
  reading "$B" 10 "$LATER"
  floors_tick "$NOW" || fail "the tick should run"
  held "$B" "$NOW" && fail "Second exactly at its floor 10 should start"
  set_floors "$(floors v1 15 10.1)"
  floors_tick "$((NOW + 60))" || fail "the tick should run"
  held "$B" "$((NOW + 60))" || fail "Second under its floor 10.1 should hold"
  set_floors "$(floors v1 15 3)"
  floors_tick "$((NOW + 30))" || fail "an overlapping older tick should run"
  held "$B" "$((NOW + 60))" || fail "an older tick never replaces a newer read of the floors"
  kill "$FB_PID" 2>/dev/null; wait "$FB_PID" 2>/dev/null
  pass "exactly an account's own floor is not low, a tenth under it is"
}

test_the_dated_rule_wins_over_the_floors() {
  local from until
  new_home floors-dated
  floors_bridge dated "$(floors v1 15 12)"
  join_chat "$H" "$FB" main
  from=$(iso "$((NOW - 3600))"); until=$(iso "$((NOW + 86400))")
  exception "${from%:00Z}Z" "${until%:00Z}Z" 1 no
  reading "$A" 40 "$LATER"
  reading "$B" 10 "$LATER"
  floors_tick "$NOW" || fail "the tick should run"
  held "$B" "$NOW" && fail "a dated rule with holds=no lets Second start whatever its floor"
  assert_contains "$(status "$NOW")" "account $B: 10% left" "status shows Second"
  assert_contains "$(status "$NOW")" "line 1% (dated rule)" "status says the dated rule's line is in use"
  exception "${from%:00Z}Z" "${until%:00Z}Z" 5 yes
  held "$B" "$NOW" && fail "a dated line of 5 lets Second at 10% start though its floor is 12"
  reading "$B" 4 "$LATER"
  floors_tick "$((NOW + 900))" || fail "the tick should run"
  held "$B" "$((NOW + 900))" || fail "Second at 4% is under the dated line of 5"
  rm -f "$H/config/claude-limits-exception"
  reading "$B" 10 "$LATER"
  floors_tick "$((NOW + 1800))" || fail "the tick should run"
  held "$B" "$((NOW + 1800))" || fail "with the dated rule gone Second at 10% holds under its floor 12"
  kill "$FB_PID" 2>/dev/null; wait "$FB_PID" 2>/dev/null
  pass "a dated rule in force sets every account's line and wins over the floors"
}

test_a_bridge_that_hangs_delays_a_tick_by_at_most_5_seconds() {
  local started took
  new_home floors-hang
  floors_bridge hang "$(floors v1 15 3)"
  join_chat "$H" "$FB" main
  printf 'hang\n' > "$FB.floors-mode"
  reading "$A" 40 "$LATER"
  reading "$B" 10 "$LATER"
  started=$(date +%s)
  floors_tick "$NOW" || fail "the tick should run"
  took=$(( $(date +%s) - started ))
  [ "$took" -le 8 ] || fail "a hung Bridge held the tick for $took seconds"
  assert_equals go "$(gate "$NOW")" "the tick still decided"
  assert_contains "$(status "$NOW")" "the Bridge could not be reached: timed out" "status says why the floors were not read"
  kill "$FB_PID" 2>/dev/null; wait "$FB_PID" 2>/dev/null
  pass "a Bridge that does not answer delays a tick by its bound only, and the tick still decides"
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
test_tick_waits_for_next_check_and_reads_every_15_minutes
test_tick_reads_every_5_minutes_in_the_hour_after_a_reset
test_low_then_reset_with_roomier_back_closes_the_episode
test_low_then_reset_still_under_stays_low_with_the_new_reset
test_low_then_no_fresh_read_after_the_reset_is_unknown_once
test_a_signed_out_account_cannot_be_the_roomier
test_the_gate_reads_unknown_for_a_stale_missing_empty_or_invalid_file
test_the_tick_writes_only_its_own_file
test_every_tick_path_writes_only_the_gate_file_and_the_wake_queue
test_a_home_with_no_account_list_reads_and_writes_nothing
test_two_homes_write_only_their_own_files
test_decide_reads_nothing_and_writes_nothing
test_the_tick_records_the_decision_unchanged
test_an_ordinary_login_with_no_keychain_grant_leaves_the_gate_unknown
test_messages_show_central_time_and_the_roomier_percentage
test_the_gate_never_validates_the_account_list
test_a_fresh_claude_spawn_and_a_claude_relaunch_wait_on_a_low_gate
test_a_fresh_claude_spawn_and_a_claude_relaunch_start_on_an_ok_gate
test_status_is_cached_only_and_shows_the_gate_and_each_account
test_five_blocked_starts_in_one_episode_tell_josh_once_each_way
test_a_notice_reaches_the_chat_after_the_sender_gave_up
test_older_queued_notices_go_out_in_order_when_a_later_one_re_arms
test_a_home_without_a_chat_records_the_notice_unsent_and_still_wakes_firstmate
test_refused_dispatches_in_an_open_episode_say_nothing_more
test_two_homes_tell_their_own_chats
test_the_dated_rule_file_is_validated_as_data
test_the_dated_rule_ends_at_until_and_never_returns
test_holds_no_never_decides_low
test_a_picked_account_follows_the_rule_in_force
test_the_gate_and_tick_cross_until_without_a_new_reading
test_a_low_gate_ages_with_its_readings_when_the_tick_stops
test_a_picked_account_with_an_unfinished_sign_in_check_never_holds
test_a_reading_is_timed_by_its_provider_snapshot
test_installing_an_exception_lifts_a_low_gate_once
test_a_wait_the_rule_lifts_closes_with_aged_readings_and_its_pending_notice
test_a_wait_the_rule_lifts_after_its_notice_went_out_is_closed_once
test_a_faulty_rule_file_wakes_firstmate_once_per_content
test_the_bridge_switches_rules_at_each_boundary_from_the_record_alone
test_the_tick_publishes_the_rule_each_account_and_the_code
test_each_evidence_class_is_told_apart_from_zero
test_a_tick_publishes_every_evidence_class_and_only_safe_ids
test_the_documented_bridge_contract_is_the_published_record
test_an_older_reader_reads_a_new_record_unchanged
test_the_example_records_for_the_bridge_match_what_each_version_writes
test_a_rollback_gives_the_same_decisions_on_both_sides_of_the_rule_end
test_the_rollout_rule_ends_on_29_december_at_19_30_utc
test_a_provider_refusal_under_the_rule_stays_a_refusal_with_no_retry
test_recovery_after_the_rule_end_tells_once_per_episode
test_replay_both_sides_of_the_rule_end_in_two_homes
test_a_picked_account_follows_its_floor_from_the_bridge_and_keeps_the_last_good_read
test_a_revision_it_does_not_know_keeps_the_last_good_floors_or_15
test_a_home_with_no_bridge_uses_15_for_every_account
test_exactly_the_floor_is_not_low
test_the_dated_rule_wins_over_the_floors
test_a_bridge_that_hangs_delays_a_tick_by_at_most_5_seconds
test_a_floor_finds_its_account_by_id_and_never_by_an_ambiguous_one

echo "# all fm-claude-limits tests passed"
