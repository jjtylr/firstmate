#!/usr/bin/env bash
# Tests for the Claude account usage capture: bin/fm-account-usage-capture.sh
# (run by the status line), bin/fm-account-usage-collect.sh (the collector and
# its LaunchAgent), bin/fm-account-usage.sh (the print), and the account label
# bin/fm-claude-token-launch.sh exports. Every case uses its own capture folder
# through FM_ACCOUNT_USAGE_DIR; no case reads a real account, credential, or
# status line, and the launcher case runs against stub security, op, and claude.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="$ROOT/bin/fm-account-usage-capture.sh"
COLLECT="$ROOT/bin/fm-account-usage-collect.sh"
PRINT="$ROOT/bin/fm-account-usage.sh"
LAUNCH="$ROOT/bin/fm-claude-token-launch.sh"
TMP_ROOT=$(fm_test_tmproot fm-account-usage)
ACCT2='op://firstmate/claude-account-2/credential'
ACCT2_SLUG='op-firstmate-claude-account-2-credential'
NOW=$(date +%s)

new_dir() {
  local dir="$TMP_ROOT/$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  printf '%s\n' "$dir"
}

# status_json <session> <five-used> <five-resets> <week-used> <week-resets>;
# an empty used value leaves that window out.
status_json() {
  local w='{}'
  [ -z "$2" ] || w=$(jq -c --argjson u "$2" --argjson r "$3" '. + {five_hour: {used_percentage: $u, resets_at: $r}}' <<<"$w")
  [ -z "$4" ] || w=$(jq -c --argjson u "$4" --argjson r "$5" '. + {seven_day: {used_percentage: $u, resets_at: $r}}' <<<"$w")
  jq -c -n --arg s "$1" --argjson w "$w" '{session_id: $s, model: {id: "x"}, rate_limits: $w}'
}

# capture <dir> <account-or-empty> <json>: run the capture as the status line
# would and fail on any output or a nonzero exit.
capture() {
  local dir=$1 account=$2 json=$3 out rc=0
  if [ -n "$account" ]; then
    out=$(printf '%s' "$json" | env -u CLAUDE_CONFIG_DIR FM_ACCOUNT_USAGE_DIR="$dir" FM_CLAUDE_ACCOUNT="$account" "$CAPTURE" 2>&1) || rc=$?
  else
    out=$(printf '%s' "$json" | env -u CLAUDE_CONFIG_DIR -u FM_CLAUDE_ACCOUNT FM_ACCOUNT_USAGE_DIR="$dir" "$CAPTURE" 2>&1) || rc=$?
  fi
  expect_code 0 "$rc" "the capture must always exit 0"
  assert_equals "" "$out" "the capture must print nothing"
}

# set_captured_at <dir> <session> <epoch>: age a capture as if written earlier.
set_captured_at() {
  local f="$1/captures/$2.json" tmp
  tmp=$(jq -c --argjson t "$3" '.captured_at = $t' "$f") && printf '%s\n' "$tmp" > "$f"
}

collect() {
  local out rc=0
  out=$(FM_ACCOUNT_USAGE_DIR="$1" "$COLLECT" run 2>&1) || rc=$?
  expect_code 0 "$rc" "the collector run should succeed: $out"
  assert_equals "" "$out" "a successful collector run prints nothing"
}

latest() { # <dir> <jq path>
  jq -c "$2" "$1/latest.json"
}

test_capture_records_each_account_label() {
  local dir rec
  dir=$(new_dir capture-labels)
  capture "$dir" "$ACCT2" "$(status_json s-two 36 $((NOW + 3000)) 45 $((NOW + 90000)))"
  capture "$dir" "" "$(status_json s-main 10 $((NOW + 3000)) 91 $((NOW + 90000)))"
  rec=$(cat "$dir/captures/s-two.json")
  assert_equals "$ACCT2" "$(jq -r .account <<<"$rec")" "FM_CLAUDE_ACCOUNT names the account"
  assert_equals '{"five_hour":{"used_percentage":36,"resets_at":'$((NOW + 3000))'},"seven_day":{"used_percentage":45,"resets_at":'$((NOW + 90000))'}}' \
    "$(jq -c .rate_limits <<<"$rec")" "the capture keeps both windows"
  jq -e '.captured_at | type == "number"' <<<"$rec" >/dev/null || fail "the capture records its time"
  assert_equals ordinary "$(jq -r .account "$dir/captures/s-main.json")" "no label means the ordinary account"
  printf '%s' "$(status_json s-cfg 1 $((NOW + 3000)) '' '')" |
    env -u FM_CLAUDE_ACCOUNT FM_ACCOUNT_USAGE_DIR="$dir" CLAUDE_CONFIG_DIR="$TMP_ROOT/work-claude" "$CAPTURE"
  assert_equals "$TMP_ROOT/work-claude" "$(jq -r .account "$dir/captures/s-cfg.json")" \
    "a non-default Claude config folder names its account"
  pass "capture: records the limits under the session's account label"
}

test_capture_writes_nothing_it_cannot_trust() {
  local dir
  dir=$(new_dir capture-refusals)
  capture "$dir" "" 'not json at all'
  capture "$dir" "" '{"session_id":"no-limits","model":{"id":"x"}}'
  capture "$dir" "" "$(status_json '../escape' 5 $((NOW + 3000)) '' '')"
  capture "$dir" "" '{"session_id":"bad-type","rate_limits":{"five_hour":{"used_percentage":"5","resets_at":9999999999}}}'
  capture "$dir" 'sk-ant-not-a-reference' "$(status_json token-label 5 $((NOW + 3000)) '' '')"
  capture "$dir" 'op://vault/item with space' "$(status_json spaced-label 5 $((NOW + 3000)) '' '')"
  assert_equals "" "$(find "$dir" -type f | sort)" "nothing untrusted may be written"
  : > "$TMP_ROOT/blocker"
  capture "$TMP_ROOT/blocker/inside" "" "$(status_json ok 5 $((NOW + 3000)) '' '')"
  pass "capture: stays silent, exits 0, and writes nothing for bad input, unsafe ids, wrong labels, or an unwritable folder"
}

test_collector_newest_reading_wins() {
  local dir
  dir=$(new_dir newest)
  capture "$dir" "$ACCT2" "$(status_json old 20 $((NOW + 3000)) 40 $((NOW + 90000)))"
  set_captured_at "$dir" old $((NOW - 600))
  capture "$dir" "$ACCT2" "$(status_json new 30 $((NOW + 3000)) 42 $((NOW + 90000)))"
  set_captured_at "$dir" new $((NOW - 60))
  collect "$dir"
  assert_equals 30 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "the newer five-hour reading wins"
  assert_equals 42 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the newer weekly reading wins"
  assert_equals $((NOW - 60)) "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.captured_at")" "the kept reading carries its capture time"
  # A later window supersedes the old one even though its use is lower.
  capture "$dir" "$ACCT2" "$(status_json next-window 2 $((NOW + 18000)) 43 $((NOW + 90000)))"
  collect "$dir"
  assert_equals "2 $((NOW + 18000))" "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour | \"\(.used) \(.resets_at)\"" | tr -d '"')" \
    "a new five-hour window replaces the previous one"
  # A newer but lower value inside the same week is a session re-showing old numbers.
  capture "$dir" "$ACCT2" "$(status_json stale-redisplay 3 $((NOW + 18000)) 41 $((NOW + 90000)))"
  collect "$dir"
  assert_equals 43 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a re-shown lower value never lowers the week"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "a higher newest value still wins"
  pass "collector: the newest reading per account and window wins, and use never goes down inside one window"
}

test_collector_drops_expired_windows() {
  local dir snap
  dir=$(new_dir expired)
  capture "$dir" "" "$(status_json main 10 $((NOW - 5)) 91 $((NOW + 50000)))"
  collect "$dir"
  assert_equals null "$(latest "$dir" '.accounts.ordinary.five_hour')" "an expired five-hour window is dropped"
  assert_equals 91 "$(latest "$dir" '.accounts.ordinary.seven_day.used')" "the current week is kept"
  snap="$dir/snapshots/ordinary.json"
  assert_equals '["seven_day"]' "$(jq -c '[.providers[0].windows[].id]' "$snap")" "the snapshot omits the expired window"
  # A window that was current at the last run and has since reset is dropped too.
  jq --argjson t $((NOW - 1)) '.accounts.ordinary.seven_day.resets_at = $t' "$dir/latest.json" > "$dir/latest.tmp" &&
    mv "$dir/latest.tmp" "$dir/latest.json"
  rm -f "$dir"/captures/*.json
  collect "$dir"
  assert_equals '{}' "$(latest "$dir" '.accounts.ordinary')" "a window whose reset passed since the last run is dropped"
  assert_equals '[]' "$(jq -c .providers "$snap")" "an account with no current window has no provider reading"
  pass "collector: drops a window whose reset has passed, in the record and the snapshot"
}

test_collector_history_records_changes_only() {
  local dir
  dir=$(new_dir history)
  capture "$dir" "$ACCT2" "$(status_json s 36 $((NOW + 3000)) 45 $((NOW + 90000)))"
  collect "$dir"
  assert_equals 2 "$(wc -l < "$dir/history.jsonl" | tr -d ' ')" "the first run records both windows"
  collect "$dir"
  assert_equals 2 "$(wc -l < "$dir/history.jsonl" | tr -d ' ')" "an unchanged reading adds no history"
  capture "$dir" "$ACCT2" "$(status_json s 37 $((NOW + 3000)) 45 $((NOW + 90000)))"
  collect "$dir"
  assert_equals 3 "$(wc -l < "$dir/history.jsonl" | tr -d ' ')" "a changed value adds one line"
  assert_equals "five_hour 37" "$(tail -1 "$dir/history.jsonl" | jq -r '"\(.window) \(.used)"')" "the line names the changed window"
  pass "collector: appends one history line per changed value"
}

test_snapshot_is_accepted_by_quota_axi() {
  local dir snap out
  dir=$(new_dir snapshot)
  capture "$dir" "$ACCT2" "$(status_json s 30 $((NOW + 3000)) 40 $((NOW + 90000)))"
  collect "$dir"
  snap="$dir/snapshots/$ACCT2_SLUG.json"
  assert_equals "3 cli claude" "$(jq -r '"\(.schemaVersion) \(.providers[0].source) \(.providers[0].provider)"' "$snap")" \
    "the snapshot uses quota-axi's cache format"
  if ! command -v quota-axi >/dev/null 2>&1; then
    pass "collector: snapshot has quota-axi's cache shape (quota-axi not installed; its own read skipped)"
    return
  fi
  out=$(QUOTA_AXI_SNAPSHOT="$snap" quota-axi --provider claude --json) || fail "quota-axi rejected the snapshot: $out"
  assert_equals "fresh 70 60" "$(jq -r '.providers[0] | "\(.state.status) \(.windows[] | select(.id == "five_hour") | .percentRemaining) \(.windows[] | select(.id == "seven_day") | .percentRemaining)"' <<<"$out")" \
    "quota-axi reads both windows from the snapshot"
  jq -e '.providers[0].quotaSemantics.effectiveAvailability[0].selection.spendPriority | type == "number"' <<<"$out" >/dev/null ||
    fail "quota-axi should rank the snapshot reading: $out"
  pass "collector: QUOTA_AXI_SNAPSHOT=<snapshot> quota-axi --provider claude --json accepts the snapshot"
}

test_print_shows_each_account() {
  local dir out
  dir=$(new_dir print)
  out=$(FM_ACCOUNT_USAGE_DIR="$dir" "$PRINT")
  assert_equals "no Claude usage captured yet" "$out" "an empty folder says so"
  capture "$dir" "$ACCT2" "$(status_json s 36 $((NOW + 3000)) 45 $((NOW + 90000)))"
  capture "$dir" "" "$(status_json m 10 $((NOW - 5)) 91 $((NOW + 50000)))"
  out=$(FM_ACCOUNT_USAGE_DIR="$dir" "$PRINT")
  assert_equals 2 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "one line per account: $out"
  assert_contains "$out" "$ACCT2  5h 36% (resets " "the second account's five-hour window is shown"
  assert_contains "$out" "week 45% (resets " "its week is shown"
  assert_contains "$out" "ordinary  5h -  week 91%" "an expired window prints as -"
  assert_contains "$out" "ago" "the reading's age is shown"
  assert_absent "$dir/latest.json"
  pass "print: one line per account with both windows, resets, and age, without writing"
}

test_launchagent_runs_the_collector_every_300s() {
  local plist
  plist=$("$COLLECT" plist) || fail "the property list should render"
  assert_contains "$plist" "<string>dev.firstmate.account-usage</string>" "the LaunchAgent has its label"
  assert_contains "$plist" "<string>$ROOT/bin/fm-account-usage-collect.sh</string>" "it runs this collector"
  assert_contains "$plist" "<key>StartInterval</key>"$'\n'"	<integer>300</integer>" "it runs every 300 seconds"
  if command -v plutil >/dev/null 2>&1; then
    printf '%s\n' "$plist" > "$TMP_ROOT/agent.plist"
    plutil -lint "$TMP_ROOT/agent.plist" >/dev/null || fail "the property list should lint"
  fi
  pass "collector: renders a LaunchAgent that runs it every 300 seconds"
}

test_token_launcher_exports_the_account_reference() {
  local bin out
  bin=$(fm_fakebin "$TMP_ROOT/launcher")
  printf '#!/bin/sh\necho service-key\n' > "$bin/security"
  printf '#!/bin/sh\necho stub-oauth-value\n' > "$bin/op"
  # shellcheck disable=SC2016 # the stub expands these when it runs
  printf '#!/bin/sh\nprintf "%%s|%%s\\n" "$FM_CLAUDE_ACCOUNT" "$*"\n' > "$bin/claude"
  chmod +x "$bin/security" "$bin/op" "$bin/claude"
  out=$(env -u FM_CLAUDE_ACCOUNT PATH="$bin:$PATH" "$LAUNCH" launch "$ACCT2" --flag 2>&1) ||
    fail "the stubbed launch should run: $out"
  assert_equals "$ACCT2|--flag" "$out" "the launched session sees the reference as FM_CLAUDE_ACCOUNT"
  pass "token launcher: exports FM_CLAUDE_ACCOUNT with the op:// reference it launched with"
}

fm_test_run \
  test_capture_records_each_account_label \
  test_capture_writes_nothing_it_cannot_trust \
  test_collector_newest_reading_wins \
  test_collector_drops_expired_windows \
  test_collector_history_records_changes_only \
  test_snapshot_is_accepted_by_quota_axi \
  test_print_shows_each_account \
  test_launchagent_runs_the_collector_every_300s \
  test_token_launcher_exports_the_account_reference
