#!/usr/bin/env bash
# Tests for the Claude account usage capture: bin/fm-account-usage-capture.sh
# (run by the status line), bin/fm-account-usage-collect.sh (the collector and
# its LaunchAgent), bin/fm-account-usage.sh (the print), the account label
# bin/fm-claude-token-launch.sh exports, and the dispatch-time fallback read
# bin/fm-account-usage-fallback.sh. Every case uses its own capture folder
# through FM_ACCOUNT_USAGE_DIR; no case reads a real account, credential, or
# status line, and the launcher and fallback cases run against stub security,
# op, curl, and claude, so no request is ever sent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="$ROOT/bin/fm-account-usage-capture.sh"
COLLECT="$ROOT/bin/fm-account-usage-collect.sh"
PRINT="$ROOT/bin/fm-account-usage.sh"
LAUNCH="$ROOT/bin/fm-claude-token-launch.sh"
FALLBACK="$ROOT/bin/fm-account-usage-fallback.sh"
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

# set_changed_at <dir> <session> <epoch>: date every window of a capture as if
# its session had seen the reading change then.
set_changed_at() {
  local f="$1/captures/$2.json" tmp
  tmp=$(jq -c --argjson t "$3" '.rate_limits |= map_values(del(.seen_at) | .changed_at = $t)' "$f") &&
    printf '%s\n' "$tmp" > "$f"
}

# set_seen_at <dir> <session> <epoch>: date every window of a capture as if
# its session had first shown it then.
set_seen_at() {
  local f="$1/captures/$2.json" tmp
  tmp=$(jq -c --argjson t "$3" '.rate_limits |= map_values(del(.changed_at) | .seen_at = $t)' "$f") &&
    printf '%s\n' "$tmp" > "$f"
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
    "$(jq -c '.rate_limits | map_values({used_percentage, resets_at})' <<<"$rec")" "the capture keeps both windows"
  jq -e '.captured_at | type == "number"' <<<"$rec" >/dev/null || fail "the capture records its time"
  jq -e '.captured_at as $t | [.rate_limits[] | .seen_at >= $t and .seen_at < $t + 5 and .changed_at == null]
    == [true, true]' <<<"$rec" >/dev/null ||
    fail "a session's first capture marks each window first seen at its capture time, not changed"
  assert_equals ordinary "$(jq -r .account "$dir/captures/s-main.json")" "no label means the ordinary account"
  printf '%s' "$(status_json s-cfg 1 $((NOW + 3000)) '' '')" |
    env -u FM_CLAUDE_ACCOUNT FM_ACCOUNT_USAGE_DIR="$dir" CLAUDE_CONFIG_DIR="$TMP_ROOT/work-claude" "$CAPTURE"
  assert_equals "$TMP_ROOT/work-claude" "$(jq -r .account "$dir/captures/s-cfg.json")" \
    "a non-default Claude config folder names its account"
  pass "capture: records the limits under the session's account label"
}

test_capture_keeps_first_time_for_each_account_stretch() {
  local dir rec input first next aged
  dir=$(new_dir capture-stretches)
  rec="$dir/captures/s.json"
  input=$(status_json s 10 $((NOW + 3000)) '' '')
  capture "$dir" "" "$input"
  jq -e '.accounts == [{account: "ordinary", since: .captured_at}]' "$rec" >/dev/null ||
    fail "the first capture starts one ordinary stretch at its capture time"

  # Age the first capture so a reset of its start time cannot pass within the same second.
  first=$((NOW - 600))
  aged=$(jq -c --argjson t "$first" '.captured_at = $t | .accounts[0].since = $t' "$rec")
  printf '%s\n' "$aged" > "$rec"
  capture "$dir" "" "$input"
  jq -e --argjson first "$first" '.accounts == [{account: "ordinary", since: $first}] and .captured_at > $first' \
    "$rec" >/dev/null || fail "another ordinary capture updates captured_at but keeps one stretch with its first time"

  capture "$dir" "$ACCT2" "$input"
  next=$(jq -r .captured_at "$rec")
  jq -e --argjson first "$first" --arg label "$ACCT2" '
    .accounts == [{account: "ordinary", since: $first}, {account: $label, since: .captured_at}]' \
    "$rec" >/dev/null || fail "the account switch appends a stretch at the new capture time"
  assert_equals "1 s $ACCT2" "$(jq -r '"\(.schema) \(.session_id) \(.account)"' "$rec")" \
    "schema and session id are unchanged and account is the latest label"

  capture "$dir" "" "$input"
  jq -e --argjson first "$first" --arg label "$ACCT2" --argjson next "$next" '
    .accounts == [{account: "ordinary", since: $first}, {account: $label, since: $next},
                  {account: "ordinary", since: .captured_at}]' "$rec" >/dev/null ||
    fail "returning to an earlier account starts a distinct stretch"
  pass "capture: repeated captures keep the first time and each switch adds a stretch"
}

test_capture_upgrades_a_legacy_capture() {
  local dir rec first
  dir=$(new_dir capture-legacy)
  mkdir "$dir/captures"
  rec="$dir/captures/s.json"
  first=$((NOW - 600))
  printf '{"schema":1,"captured_at":%s,"session_id":"s","account":"ordinary","rate_limits":{"five_hour":{"used_percentage":5,"resets_at":%s}}}\n' \
    "$first" "$((NOW + 3000))" > "$rec"
  capture "$dir" "$ACCT2" "$(status_json s 10 $((NOW + 3000)) '' '')"
  jq -e --argjson first "$first" --arg label "$ACCT2" '
    .accounts == [{account: "ordinary", since: $first}, {account: $label, since: .captured_at}]' \
    "$rec" >/dev/null || fail "the legacy account and captured_at seed the first stretch"
  pass "capture: upgrades an old-format capture with its previous account and time"
}

test_capture_keeps_only_the_last_sixteen_stretches() {
  local dir input i expected
  dir=$(new_dir capture-bound)
  input=$(status_json s 10 $((NOW + 3000)) '' '')
  for ((i=1; i<=17; i++)); do
    capture "$dir" "$ACCT2-$i" "$input"
  done
  expected=$(jq -nc --arg label "$ACCT2" '[range(2; 18) | "\($label)-\(.)"]')
  assert_equals "$expected" "$(jq -c '[.accounts[].account]' "$dir/captures/s.json")" \
    "the oldest stretch is dropped and the other sixteen stay in order"
  pass "capture: bounds the history to the newest sixteen stretches"
}

test_capture_replaces_an_unparseable_capture() {
  local dir rec
  dir=$(new_dir capture-corrupt)
  mkdir "$dir/captures"
  rec="$dir/captures/s.json"
  printf '%s\n' '{"account":"ordinary","captured_at":1} trailing garbage' > "$rec"
  capture "$dir" "$ACCT2" "$(status_json s 10 $((NOW + 3000)) '' '')"
  jq -e --arg label "$ACCT2" '.accounts == [{account: $label, since: .captured_at}] and .account == $label' \
    "$rec" >/dev/null || fail "an unparseable old file must be replaced with a fresh capture"
  pass "capture: starts a fresh record when the old file cannot be parsed"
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

test_collector_uses_current_account_on_a_capture_with_stretches() {
  local dir rec reset
  dir=$(new_dir collect-stretches)
  rec="$dir/captures/s.json"
  reset=$((NOW + 3000))
  capture "$dir" "" "$(status_json s 10 "$reset" '' '')"
  capture "$dir" "$ACCT2" "$(status_json s 20 "$reset" '' '')"
  assert_equals 2 "$(jq -r '.accounts | length' "$rec")" "the collector fixture contains both stretches"
  collect "$dir"
  assert_equals "[\"$ACCT2\"]" "$(latest "$dir" '.accounts | keys')" "only the current account gets a reading"
  assert_equals 20 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "the latest rate limit is unchanged"
  pass "collector: a capture with stretches still supplies limits only for the current account"
}

test_collector_newest_reading_wins() {
  local dir
  dir=$(new_dir newest)
  capture "$dir" "$ACCT2" "$(status_json old 20 $((NOW + 3000)) 40 $((NOW + 90000)))"
  set_captured_at "$dir" old $((NOW - 600))
  set_changed_at "$dir" old $((NOW - 600))
  capture "$dir" "$ACCT2" "$(status_json new 30 $((NOW + 3000)) 42 $((NOW + 90000)))"
  set_captured_at "$dir" new $((NOW - 60))
  set_changed_at "$dir" new $((NOW - 60))
  collect "$dir"
  assert_equals 30 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "the newer five-hour reading wins"
  assert_equals 42 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the newer weekly reading wins"
  assert_equals $((NOW - 60)) "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.captured_at")" "the kept reading carries its capture time"
  # A later window supersedes the old one even though its use is lower.
  capture "$dir" "$ACCT2" "$(status_json next-window 2 $((NOW + 18000)) 43 $((NOW + 90000)))"
  set_changed_at "$dir" next-window "$NOW"
  collect "$dir"
  assert_equals "2 $((NOW + 18000))" "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour | \"\(.used) \(.resets_at)\"" | tr -d '"')" \
    "a new five-hour window replaces the previous one"
  # A session re-showing its own older, lower numbers keeps the time they last
  # changed, so its newer capture does not lower the week.
  capture "$dir" "$ACCT2" "$(status_json old 20 $((NOW + 3000)) 40 $((NOW + 90000)))"
  collect "$dir"
  assert_equals 43 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a re-shown lower value never lowers the week"
  capture "$dir" "$ACCT2" "$(status_json next-window 3 $((NOW + 18000)) 43 $((NOW + 90000)))"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "a higher newest value still wins"
  pass "collector: the most recently changed reading per account and window wins, and a re-shown older value never lowers it"
}

test_collector_same_second_reset_is_not_lost() {
  local dir week
  dir=$(new_dir same-second)
  week=$((NOW + 90000))
  # Two sessions whose changes carry the same time: inside one window the
  # lower can only be the reading after a reset.
  capture "$dir" "$ACCT2" "$(status_json high '' '' 80 "$week")"
  capture "$dir" "$ACCT2" "$(status_json low '' '' 3 "$week")"
  set_changed_at "$dir" high $((NOW - 60))
  set_changed_at "$dir" low $((NOW - 60))
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a tie in change time goes to the lower reading"
  capture "$dir" "$ACCT2" "$(status_json low '' '' 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a later redraw keeps it"
  # The same order on the real clock, one capture straight after another.
  dir=$(new_dir same-second-clock)
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 79 "$week")"
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 80 "$week")"
  capture "$dir" "$ACCT2" "$(status_json other '' '' 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" \
    "a reset reading right after the last high one, within the same second, is kept"
  pass "collector: an early reset reported in the same second as the last high reading is not lost"
}

test_collector_cached_first_line_cannot_undo_a_reset() {
  local dir week
  dir=$(new_dir cached-first-line)
  week=$((NOW + 90000))
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 80 "$week")"
  set_changed_at "$dir" busy $((NOW - 600))
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the session saw the reset"
  # A new or resumed session with no capture of its own shows the pre-reset line.
  capture "$dir" "$ACCT2" "$(status_json resumed '' '' 80 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a cached first line does not undo the reset"
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 3 "$week")"
  set_captured_at "$dir" busy $((NOW + 1))
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "nor do later runs"
  # A session that switched to another account and back shows its cached line for this one.
  capture "$dir" "$ACCT2" "$(status_json switcher '' '' 80 "$week")"
  set_changed_at "$dir" switcher $((NOW - 900))
  capture "$dir" "" "$(status_json switcher '' '' 10 "$week")"
  capture "$dir" "$ACCT2" "$(status_json switcher '' '' 80 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "switching back with a cached line does not undo it"
  # The busy session's next change still counts.
  capture "$dir" "$ACCT2" "$(status_json busy '' '' 4 "$week")"
  collect "$dir"
  assert_equals 4 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "a seen change moves it on"
  pass "collector: a cached first line from a new, resumed, or switched-back session cannot undo a reset"
}

test_collector_rejected_older_reading_stays_rejected() {
  local dir week
  dir=$(new_dir rejected-older)
  week=$((NOW + 90000))
  capture "$dir" "$ACCT2" "$(status_json idle '' '' 1 "$week")"
  set_seen_at "$dir" idle $((NOW - 900))
  capture "$dir" "$ACCT2" "$(status_json base '' '' 80 "$week")"
  set_changed_at "$dir" base $((NOW - 600))
  capture "$dir" "$ACCT2" "$(status_json third '' '' 3 "$week")"
  set_seen_at "$dir" third $((NOW - 300))
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the newest lower first sighting leads"
  # The session that saw 80 moves to another account, so its capture no longer counts here.
  capture "$dir" "" "$(status_json base '' '' 10 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" \
    "a reading older than the one it lost to stays rejected once that one is gone"
  rm -f "$dir/captures/idle.json"
  capture "$dir" "$ACCT2" "$(status_json third '' '' 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "and later runs keep it"
  pass "collector: a reading once rejected as older stays rejected after the reading that beat it is gone"
}

test_capture_partial_prior_is_a_first_sighting() {
  local dir week
  dir=$(new_dir partial-prior)
  mkdir "$dir/captures"
  week=$((NOW + 90000))
  capture "$dir" "$ACCT2" "$(status_json s '' '' 3 "$week")"
  set_changed_at "$dir" s $((NOW - 60))
  printf '{"schema":1,"captured_at":%s,"session_id":"p","account":"%s","rate_limits":{"seven_day":{}}}\n' \
    "$((NOW - 600))" "$ACCT2" > "$dir/captures/p.json"
  capture "$dir" "$ACCT2" "$(status_json p '' '' 80 "$week")"
  jq -e '.rate_limits.seven_day | (.seen_at | type) == "number" and .changed_at == null' "$dir/captures/p.json" >/dev/null ||
    fail "a prior window with no usable pair makes the new line a first sighting"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "so its cached high does not undo the reset"
  pass "capture: a prior capture whose window has no usable pair counts as a first sighting"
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

# fallback_bin <case> [curl-delay] -> prints a fakebin whose security and op
# hand out a stub token and whose curl logs each call, its arguments, its
# environment, and its stdin, then answers with rate-limit headers (36% of the
# five-hour window and 45% of the week used). A file `no-headers` in the case
# makes it answer without them.
fallback_bin() {
  local case_dir=$1 delay=${2:-0} bin
  bin=$(fm_fakebin "$case_dir")
  printf '#!/bin/sh\necho service-key\n' > "$bin/security"
  printf '#!/bin/sh\necho stub-oauth-value\n' > "$bin/op"
  cat > "$bin/curl" <<SH
#!/bin/sh
echo call >> '$case_dir/curl.calls'
printf '%s\n' "\$*" >> '$case_dir/curl.args'
printf '%s|%s\n' "\${CLAUDE_CONFIG_DIR-unset}" "\${CLAUDE_CODE_OAUTH_TOKEN-unset}" >> '$case_dir/curl.env'
cat >> '$case_dir/curl.stdin'
sleep $delay
if [ -f '$case_dir/no-headers' ]; then printf 'HTTP/2 400\r\n\r\n'; exit 0; fi
printf 'HTTP/2 200\r\nanthropic-ratelimit-unified-5h-utilization: 0.36\r\nanthropic-ratelimit-unified-5h-reset: $((NOW + 9000))\r\nanthropic-ratelimit-unified-7d-utilization: 0.45\r\nanthropic-ratelimit-unified-7d-reset: $((NOW + 90000))\r\n\r\n'
SH
  chmod +x "$bin/security" "$bin/op" "$bin/curl"
  printf '%s\n' "$bin"
}

# fallback <case> <bin> [VAR=value...]: run the fallback for account 2 with
# a Claude config folder and token in the caller's environment, which the
# read must not use.
fallback() {
  local case_dir=$1 bin=$2
  shift 2
  env PATH="$bin:$PATH" FM_ACCOUNT_USAGE_DIR="$case_dir/usage" CLAUDE_CONFIG_DIR="$case_dir/main-login" \
    CLAUDE_CODE_OAUTH_TOKEN=ambient-token "$@" "$FALLBACK" "$ACCT2"
}

curl_calls() {
  if [ -f "$1/curl.calls" ]; then wc -l < "$1/curl.calls" | tr -d ' '; else echo 0; fi
}

test_fallback_reads_a_stale_account_once() {
  local dir bin out rec
  dir=$(new_dir fallback-read)
  bin=$(fallback_bin "$dir")
  out=$(fallback "$dir" "$bin") || fail "the fallback read should succeed: $out"
  assert_equals read "$out" "an account with no reading is read"
  assert_equals 1 "$(curl_calls "$dir")" "exactly one request is sent"
  rec="$dir/usage/captures/fm-fallback-$ACCT2_SLUG.json"
  assert_equals "$ACCT2" "$(jq -r .account "$rec")" "the reading is recorded under the account's reference"
  assert_equals '[36,45]' "$(jq -c '[.rate_limits.five_hour.used_percentage, .rate_limits.seven_day.used_percentage]' "$rec")" \
    "the header fractions become used percents"
  assert_equals '[36,45]' "$(jq -c '[.providers[0].windows[].percentUsed]' "$dir/usage/snapshots/$ACCT2_SLUG.json")" \
    "the collector has already written the account's snapshot"
  assert_grep 'header = "Authorization: Bearer stub-oauth-value"' "$dir/curl.stdin" "the token reaches curl as config on stdin"
  if grep -q stub-oauth-value "$dir/curl.args"; then fail "the token must never be a curl argument"; fi
  assert_equals 'unset|unset' "$(cat "$dir/curl.env")" "the read runs with no Claude config folder and no environment token"
  if grep -rq stub-oauth-value "$dir/usage"; then fail "the token must never be written to the usage folder"; fi
  pass "fallback: a stale account is read once, recorded as a capture, and its snapshot refreshed"
}

test_fallback_skips_a_fresh_account() {
  local dir bin out
  dir=$(new_dir fallback-fresh)
  bin=$(fallback_bin "$dir")
  capture "$dir/usage" "$ACCT2" "$(status_json s-two 36 $((NOW + 3000)) 45 $((NOW + 90000)))"
  set_captured_at "$dir/usage" s-two $(($(date +%s) - 1700))
  out=$(fallback "$dir" "$bin") || fail "the fallback should succeed: $out"
  assert_equals fresh "$out" "a reading under 30 minutes old needs no read"
  set_captured_at "$dir/usage" s-two $((NOW - 1900))
  out=$(fallback "$dir" "$bin") || fail "the fallback should succeed: $out"
  assert_equals read "$out" "a reading over 30 minutes old is refreshed"
  assert_equals 1 "$(curl_calls "$dir")" "only the stale reading spent a request"
  pass "fallback: a session's reading under 30 minutes old is used without a request"
}

test_fallback_runs_at_most_once_in_ten_minutes() {
  local dir bin out stamp
  dir=$(new_dir fallback-limit)
  bin=$(fallback_bin "$dir")
  : > "$dir/no-headers"
  out=$(fallback "$dir" "$bin"); expect_code 1 $? "a response without limits fails"
  assert_contains "$out" "failed: Claude account $ACCT2: the response carried no usage limits" "the failure names its reason"
  assert_absent "$dir/usage/captures/fm-fallback-$ACCT2_SLUG.json" "a failed read records nothing"
  rm -f "$dir/no-headers"
  out=$(fallback "$dir" "$bin") || fail "a limited fallback exits 0: $out"
  assert_equals limited "$out" "a failed attempt still counts toward the ten minutes"
  assert_equals 1 "$(curl_calls "$dir")" "no second request inside ten minutes"
  stamp="$dir/usage/fallback/$ACCT2_SLUG.last"
  printf '%s\n' $(($(date +%s) - 590)) > "$stamp"
  out=$(fallback "$dir" "$bin")
  assert_equals limited "$out" "nine minutes fifty after the last attempt is still inside the limit"
  printf '%s\n' $(($(date +%s) - 601)) > "$stamp"
  out=$(fallback "$dir" "$bin") || fail "the fallback should read again: $out"
  assert_equals read "$out" "ten minutes after the last attempt the account may be read again"
  assert_equals 2 "$(curl_calls "$dir")" "two requests in all"
  rm -rf "$dir/usage/captures" "$dir/usage/latest.json"
  out=$(fallback "$dir" "$bin")
  assert_equals limited "$out" "a reading gone stale right after a read still waits out the ten minutes"
  assert_equals 2 "$(curl_calls "$dir")" "no third request"
  pass "fallback: at most one read per account in ten minutes, counting failed attempts"
}

test_fallback_concurrent_dispatches_share_one_read() {
  local dir bin a b
  dir=$(new_dir fallback-concurrent)
  bin=$(fallback_bin "$dir" 2)
  fallback "$dir" "$bin" > "$dir/a.out" &
  a=$!
  fallback "$dir" "$bin" > "$dir/b.out" &
  b=$!
  wait "$a" || fail "the first concurrent fallback should succeed"
  wait "$b" || fail "the second concurrent fallback should succeed"
  assert_equals 1 "$(curl_calls "$dir")" "two concurrent dispatches send one request"
  assert_equals 'fresh read' "$(cat "$dir/a.out" "$dir/b.out" | sort | tr '\n' ' ' | sed 's/ $//')" \
    "one caller reads and the other waits for the lock and finds the reading fresh"
  assert_absent "$dir/usage/fallback/$ACCT2_SLUG.lock" "the lock is released"
  pass "fallback: concurrent dispatches share one read under the account's lock"
}

test_fallback_gives_up_on_a_held_lock() {
  local dir bin out
  dir=$(new_dir fallback-busy)
  bin=$(fallback_bin "$dir")
  mkdir -p "$dir/usage/fallback/$ACCT2_SLUG.lock"
  out=$(fallback "$dir" "$bin" FM_ACCOUNT_USAGE_FALLBACK_WAIT=1) || fail "a busy fallback exits 0: $out"
  assert_equals busy "$out" "a lock held past the wait gives up"
  assert_equals 0 "$(curl_calls "$dir")" "no request while another read holds the lock"
  touch -t "$(date -r $((NOW - 300)) +%Y%m%d%H%M.%S 2>/dev/null || date -d @$((NOW - 300)) +%Y%m%d%H%M.%S)" \
    "$dir/usage/fallback/$ACCT2_SLUG.lock"
  out=$(fallback "$dir" "$bin" FM_ACCOUNT_USAGE_FALLBACK_WAIT=1) || fail "a stale lock is taken over: $out"
  assert_equals read "$out" "a lock older than two minutes is taken over"
  pass "fallback: a held lock makes the caller give up, and an abandoned one is taken over"
}

# An account reset before its reset time keeps the same resets_at, so only
# when each reading last changed can tell the new low reading from the old.
test_collector_early_reset_lowers_the_number() {
  local dir week snap out
  dir=$(new_dir early-reset)
  week=$((NOW + 90000))
  capture "$dir" "$ACCT2" "$(status_json busy 40 $((NOW + 3000)) 80 "$week")"
  set_changed_at "$dir" busy $((NOW - 600))
  collect "$dir"
  assert_equals 80 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the week starts at 80"
  capture "$dir" "$ACCT2" "$(status_json fresh 1 $((NOW + 3000)) 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" \
    "a new reading after an early reset lowers the week though its reset time is unchanged"
  assert_equals 1 "$(latest "$dir" ".accounts[\"$ACCT2\"].five_hour.used")" "the five-hour window follows it too"
  snap="$dir/snapshots/$ACCT2_SLUG.json"
  assert_equals '[1,3]' "$(jq -c '[.providers[0].windows[].percentUsed]' "$snap")" "the snapshot shows the lower use"
  out=$(FM_ACCOUNT_USAGE_DIR="$dir" "$PRINT")
  assert_contains "$out" "$ACCT2  5h 1% (resets " "the print shows the lower five-hour use"
  assert_contains "$out" "week 3% (resets " "the print shows the lower week"
  # The dispatch quota read (bin/fm-account-quota-lib.sh) reads a token account through this snapshot.
  if command -v quota-axi >/dev/null 2>&1; then
    out=$(QUOTA_AXI_SNAPSHOT="$snap" quota-axi --provider claude --json) || fail "quota-axi rejected the snapshot: $out"
    assert_equals 97 "$(jq -r '.providers[0].windows[] | select(.id == "seven_day") | .percentRemaining' <<<"$out")" \
      "the quota read sees the week's lower use"
  fi
  # The session that saw the old number replies after the reset: its own change lowers it too.
  capture "$dir" "$ACCT2" "$(status_json busy 2 $((NOW + 3000)) 4 "$week")"
  collect "$dir"
  assert_equals 4 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the old session's next reply is the newest change"
  pass "collector: an early reset with the same reset time lowers the number in the record, snapshot, and print"
}

test_collector_idle_reshow_does_not_raise_again() {
  local dir week latest_capture
  dir=$(new_dir idle-reshow)
  week=$((NOW + 90000))
  capture "$dir" "$ACCT2" "$(status_json idle 40 $((NOW + 3000)) 80 "$week")"
  set_changed_at "$dir" idle $((NOW - 600))
  set_captured_at "$dir" idle $((NOW - 600))
  capture "$dir" "$ACCT2" "$(status_json fresh 1 $((NOW + 3000)) 3 "$week")"
  set_changed_at "$dir" fresh $((NOW - 300))
  set_captured_at "$dir" fresh $((NOW - 300))
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the newest change wins"
  # The idle session redraws its old numbers later, with a newer capture time.
  capture "$dir" "$ACCT2" "$(status_json idle 40 $((NOW + 3000)) 80 "$week")"
  assert_equals $((NOW - 600)) "$(jq -r .rate_limits.seven_day.changed_at "$dir/captures/idle.json")" \
    "a redraw of the same numbers keeps the time they last changed"
  latest_capture=$(jq -r .captured_at "$dir/captures/idle.json")
  [ "$latest_capture" -gt $((NOW - 300)) ] || fail "the redraw carries a newer capture time"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "an idle redraw of the old number does not raise it again"
  assert_equals "$latest_capture" "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.captured_at")" \
    "captured_at is still the newest capture of the window"
  pass "collector: an idle session re-showing the old number with a newer capture time does not raise it again"
}

test_collector_old_format_idle_capture_does_not_win() {
  local dir week
  dir=$(new_dir old-format-capture)
  mkdir "$dir/captures"
  week=$((NOW + 90000))
  # A capture written before the change: no time of last change.
  printf '{"schema":1,"captured_at":%s,"session_id":"idle","account":"%s","rate_limits":{"seven_day":{"used_percentage":80,"resets_at":%s}}}\n' \
    "$((NOW - 600))" "$ACCT2" "$week" > "$dir/captures/idle.json"
  capture "$dir" "$ACCT2" "$(status_json fresh '' '' 3 "$week")"
  set_changed_at "$dir" fresh $((NOW - 300))
  capture "$dir" "$ACCT2" "$(status_json idle '' '' 80 "$week")"
  assert_equals null "$(jq -c .rate_limits.seven_day.changed_at "$dir/captures/idle.json")" \
    "an old-format capture redrawn with the same numbers is not marked as a new reading"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the old-format reading ranks below a dated one"
  # When that session's numbers do change, the change is dated.
  capture "$dir" "$ACCT2" "$(status_json idle '' '' 5 "$week")"
  jq -e '.rate_limits.seven_day.changed_at | type == "number"' "$dir/captures/idle.json" >/dev/null ||
    fail "a changed reading in an old-format capture gets its time of change"
  collect "$dir"
  assert_equals 5 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "its new reading is now the newest change"
  pass "collector: an old-format idle capture redrawn after the update does not win"
}

test_collector_stuck_old_format_record_clears() {
  local dir week
  dir=$(new_dir old-format-latest)
  mkdir "$dir/captures"
  week=$((NOW + 90000))
  # A record and a capture written before the change, both without a time of last change.
  printf '{"schema":1,"accounts":{"%s":{"seven_day":{"used":80,"resets_at":%s,"captured_at":%s,"session":"gone"}}}}\n' \
    "$ACCT2" "$week" "$((NOW - 900))" > "$dir/latest.json"
  printf '{"schema":1,"captured_at":%s,"session_id":"older","account":"%s","rate_limits":{"seven_day":{"used_percentage":60,"resets_at":%s}}}\n' \
    "$((NOW - 600))" "$ACCT2" "$week" > "$dir/captures/older.json"
  collect "$dir"
  assert_equals 80 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "with no dated reading the highest still wins"
  capture "$dir" "$ACCT2" "$(status_json fresh '' '' 3 "$week")"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the first dated reading clears the stuck number"
  latest "$dir" ".accounts[\"$ACCT2\"].seven_day" | jq -e '.seen_at | type == "number"' >/dev/null ||
    fail "the record carries the kept reading's time"
  assert_equals 1 "$(latest "$dir" .schema)" "the record keeps schema 1"
  collect "$dir"
  assert_equals 3 "$(latest "$dir" ".accounts[\"$ACCT2\"].seven_day.used")" "the next run keeps the dated reading"
  pass "collector: a stuck old-format record clears at the first dated reading"
}

test_fallback_repeat_vendor_read_counts_as_new() {
  local dir bin out fb
  dir=$(new_dir fallback-repeat)
  bin=$(fallback_bin "$dir")
  fb="fm-fallback-$ACCT2_SLUG"
  out=$(fallback "$dir" "$bin") || fail "the first fallback read should succeed: $out"
  jq -e '[.rate_limits[] | .changed_at | type] == ["number", "number"]' "$dir/usage/captures/$fb.json" >/dev/null ||
    fail "a vendor read counts as a changed reading"
  set_changed_at "$dir/usage" "$fb" $((NOW - 3600))
  set_captured_at "$dir/usage" "$fb" $((NOW - 3600))
  # A session later saw the week reach 80, then the account was reset early.
  capture "$dir/usage" "$ACCT2" "$(status_json s 50 $((NOW + 9000)) 80 $((NOW + 90000)))"
  set_changed_at "$dir/usage" s $((NOW - 1900))
  set_captured_at "$dir/usage" s $((NOW - 1900))
  printf '%s\n' $((NOW - 700)) > "$dir/usage/fallback/$ACCT2_SLUG.last"
  # Rebuild the record from the aged captures, as a collector run would.
  rm -f "$dir/usage/latest.json"
  collect "$dir/usage"
  assert_equals 80 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.used")" "the session's newer change leads"
  # The vendor now answers 45% again, the same pair as its first read.
  out=$(fallback "$dir" "$bin") || fail "the second fallback read should succeed: $out"
  assert_equals read "$out" "the stale reading is read again"
  assert_equals 45 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.used")" \
    "a vendor read repeating an earlier pair still replaces the higher reading"
  assert_equals 36 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].five_hour.used")" "and the five-hour window too"
  pass "fallback: a vendor read that repeats an earlier answer still counts as the newest reading"
}

test_fallback_checks_a_higher_first_reading() {
  local dir bin out i
  dir=$(new_dir fallback-unconfirmed)
  bin=$(fallback_bin "$dir")
  # The account was confirmed at 3% after a reset and that session closed;
  # a new session is the only one showing its real 45%.
  capture "$dir/usage" "$ACCT2" "$(status_json s 1 $((NOW + 9000)) 3 $((NOW + 90000)))"
  set_changed_at "$dir/usage" s $((NOW - 60))
  collect "$dir/usage"
  rm -f "$dir/usage/captures/s.json"
  capture "$dir/usage" "$ACCT2" "$(status_json n 36 $((NOW + 9000)) 45 $((NOW + 90000)))"
  collect "$dir/usage"
  assert_equals 3 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.used")" "a higher first sighting does not raise it alone"
  latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day" | jq -e '.unconfirmed_at | type == "number"' >/dev/null ||
    fail "the window is marked for a check"
  for i in 1 2 3; do
    set_captured_at "$dir/usage" n $((NOW - 400))
    capture "$dir/usage" "$ACCT2" "$(status_json n 36 $((NOW + 9000)) 45 $((NOW + 90000)))"
    collect "$dir/usage"
    latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day" | jq -e '.unconfirmed_at | type == "number"' >/dev/null ||
      fail "unchanged redraw $i does not confirm the older number"
  done
  out=$(fallback "$dir" "$bin") || fail "the fallback should read: $out"
  assert_equals read "$out" "a pending check is read though every capture is fresh"
  assert_equals 45 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.used")" \
    "a vendor read agreeing with the higher reading corrects the number without a percent change"
  assert_equals null "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.unconfirmed_at")" "and clears the check"
  out=$(fallback "$dir" "$bin")
  assert_equals fresh "$out" "once confirmed, the next dispatch needs no read"
  # A real first reading of 100% cannot rise again; the vendor read confirms it.
  dir=$(new_dir fallback-unconfirmed-full)
  bin=$(fallback_bin "$dir")
  sed 's/7d-utilization: 0.45/7d-utilization: 1/' "$bin/curl" > "$bin/curl.new" && mv "$bin/curl.new" "$bin/curl" && chmod +x "$bin/curl"
  capture "$dir/usage" "$ACCT2" "$(status_json s '' '' 3 $((NOW + 90000)))"
  set_changed_at "$dir/usage" s $((NOW - 60))
  collect "$dir/usage"
  rm -f "$dir/usage/captures/s.json"
  capture "$dir/usage" "$ACCT2" "$(status_json full '' '' 100 $((NOW + 90000)))"
  out=$(fallback "$dir" "$bin") || fail "the fallback should read: $out"
  assert_equals read "$out" "a pending 100% first reading is read too"
  assert_equals 100 "$(latest "$dir/usage" ".accounts[\"$ACCT2\"].seven_day.used")" "and the vendor's 100% is shown"
  pass "fallback: a newer, higher first reading is checked by a vendor read, which corrects the number"
}

fm_test_run \
  test_capture_records_each_account_label \
  test_capture_keeps_first_time_for_each_account_stretch \
  test_capture_upgrades_a_legacy_capture \
  test_capture_keeps_only_the_last_sixteen_stretches \
  test_capture_replaces_an_unparseable_capture \
  test_capture_writes_nothing_it_cannot_trust \
  test_collector_uses_current_account_on_a_capture_with_stretches \
  test_collector_newest_reading_wins \
  test_collector_early_reset_lowers_the_number \
  test_collector_idle_reshow_does_not_raise_again \
  test_collector_old_format_idle_capture_does_not_win \
  test_collector_stuck_old_format_record_clears \
  test_collector_same_second_reset_is_not_lost \
  test_collector_cached_first_line_cannot_undo_a_reset \
  test_collector_rejected_older_reading_stays_rejected \
  test_capture_partial_prior_is_a_first_sighting \
  test_collector_drops_expired_windows \
  test_collector_history_records_changes_only \
  test_snapshot_is_accepted_by_quota_axi \
  test_print_shows_each_account \
  test_launchagent_runs_the_collector_every_300s \
  test_token_launcher_exports_the_account_reference \
  test_fallback_reads_a_stale_account_once \
  test_fallback_skips_a_fresh_account \
  test_fallback_runs_at_most_once_in_ten_minutes \
  test_fallback_concurrent_dispatches_share_one_read \
  test_fallback_gives_up_on_a_held_lock \
  test_fallback_repeat_vendor_read_counts_as_new \
  test_fallback_checks_a_higher_first_reading
