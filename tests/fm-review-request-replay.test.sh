#!/usr/bin/env bash
# fm-review-request replay: every row of the review-request failure table run
# end to end through the real delivery (bin/fm-send.sh into the mate's inbox),
# the real claim, and the real bin/fm-spawn.sh in the reviewing mate's home,
# then the figures report, turning delivery off mid-flight, and the previous
# version reading this version's records.
#
# Each row prints one TAP comment line: its elapsed seconds, the reviewer jobs
# that actually started, and the request's final phase. Every row asserts at
# most one start and no clearance without the review mark.
#
# The rollback case runs the previous version from FM_REVIEW_REQUEST_OLD_ROOT
# (a checkout of the commit before this feature); without it the case says it
# was skipped.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-request-replay)
# shellcheck source=tests/review-request-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-helpers.sh"

report() {  # <case> [args...]
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FM_HOME="$c/main" bash "$RR" report "$@"
}

starts_of() {  # <case> <key>: reviewer jobs that started for the request
  report "$1" --last 100 | awk -F'\t' -v k="$2" '$1 == k { print $8 }'
}

# One row's line: elapsed time, actual starts and final phase.
row_line() {  # <row> <case> <key> <start-epoch>
  local starts phase
  starts=$(starts_of "$2" "$3")
  phase=$(field "$2/main/state/review-requests/$3" phase)
  printf '# row %s: elapsed %ss, reviewer starts %s, final phase %s\n' "$1" "$(( $(date +%s) - $4 ))" "${starts:-0}" "$phase"
  [ "${starts:-0}" -le 1 ] || fail "row $1 started $starts reviewers"
}

# Claim, start the real reviewer, post the mark, and let main see it.
drive() {  # <case> <key> <job> <head>
  claim "$1" "$2" "$3" > /dev/null || fail "claim of $2 by $3 failed"
  spawn_review "$1" "$3" "Review of: $PR7
Review request: $2" > "$1/spawn-$3.out" || fail "the claimed reviewer $3 did not start: $(cat "$1/spawn-$3.out")"
  scan "$1" || fail "scan failed"
  [ "$(field "$1/main/state/review-requests/$2" phase)" = reviewer-started ] || fail "the started reviewer was not seen"
  mark "$1" "$4" success
  scan "$1" || fail "scan failed"
  [ "$(field "$1/main/state/review-requests/$2" phase)" = marked ] || fail "the mark did not mark the request"
}

test_replay_row_1_lost_wake_or_buried() {
  local c key t0
  t0=$(date +%s)
  c=$(make_case row1)
  spawn_cleanup rp1
  spawn_world "$c"
  printf 'done [at=1000]: PR %s\npaused [on=reviewer] [at=1100]: waiting for review of %s\n' "$PR7" "$PR7" > "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ -n "$(field "$c/main/state/review-requests/$key" delivered_at)" ] || fail "a buried ready report with no notification was not delivered"
  drive "$c" "$key" rp1 "$HEAD_A"
  row_line "1 (lost wake or buried request)" "$c" "$key" "$t0"
  pass "row 1: a lost wake or buried request is found, sent and reviewed once"
}

test_replay_row_2_lost_receipt_concurrent_restart() {
  local c key t0
  t0=$(date +%s)
  c=$(make_case row2)
  spawn_cleanup rp2
  spawn_world "$c"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$(lost_receipt_send "$c")" || fail "scan failed"
  ( scan "$c" ) & ( scan "$c" ) & ( scan "$c" ) &
  wait
  key=$(key_of "$c")
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 1 ] || fail "lost receipts and concurrent sends made more than one inbox request"
  drive "$c" "$key" rp2 "$HEAD_A"
  row_line "2 (lost receipt, concurrent sends, restart after enqueue)" "$c" "$key" "$t0"
  pass "row 2: a lost receipt, concurrent sends and a restart give one inbox request and one pickup"
}

test_replay_row_3_manual_review_adopted() {
  local c key t0 out
  t0=$(date +%s)
  c=$(make_case row3)
  spawn_cleanup rp3
  spawn_world "$c"
  reviewer_job "$c" manual1 "Review of: $PR7 at $HEAD_A"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ "$(field "$c/main/state/review-requests/$key" adopted)" = 1 ] || fail "the manual review was not adopted"
  out=$(spawn_review "$c" rp3 "Review of: $PR7") && fail "a second reviewer started beside the adopted one: $out"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the adopted review's mark was not seen"
  row_line "3 (manual review already at the reviewing mate)" "$c" "$key" "$t0"
  pass "row 3: a manual review that already reached the reviewing mate is adopted, and no second one starts"
}

test_replay_row_4_restart_between_claim_launch_receipt() {
  local c key t0 now
  t0=$(date +%s)
  c=$(make_case row4)
  spawn_cleanup rp4
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rp4 > /dev/null || fail "claim failed"
  now=$(date +%s)
  for step in 100 8000 16000 24000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ -z "$(find "$c/rv/state" -maxdepth 1 -name 'rp*.meta')" ] || fail "a timeout started a reviewer"
  spawn_review "$c" rp4 "Review of: $PR7
Review request: $key" > /dev/null || fail "the claim holder could not start after the restart"
  scan "$c" || fail "scan failed"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  row_line "4 (restart between claim, launch and receipt)" "$c" "$key" "$t0"
  pass "row 4: a restart between claim, launch and receipt starts nothing on timeout, and the holder starts once"
}

test_replay_row_5_no_pickup_or_stale() {
  local c key t0 now
  t0=$(date +%s)
  c=$(make_case row5)
  spawn_cleanup rp5
  spawn_world "$c"
  now=$(date +%s)
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW="$now" || fail "scan failed"
  key=$(key_of "$c")
  for step in 1900 3700 9000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ "$(grep -c "request $key .* has been requested" "$c/main/state/.wake-queue")" = 1 ] || fail "no pickup was not escalated once"
  drive "$c" "$key" rp5 "$HEAD_A"
  row_line "5 (no pickup, then stale progress)" "$c" "$key" "$t0"
  pass "row 5: no pickup is reminded, then escalated once, and the review still completes with one start"
}

test_replay_row_6_owner_withdraws_or_replaces() {
  local c key newkey t0 out
  t0=$(date +%s)
  c=$(make_case row6)
  spawn_cleanup rp6a rp6b
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rp6a > /dev/null || fail "claim failed"
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = withdrawn ] || fail "a draft did not withdraw the request"
  out=$(spawn_review "$c" rp6a "Review of: $PR7
Review request: $key") && fail "a reviewer started for a withdrawn request: $out"
  mark "$c" "$HEAD_A" success
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  for newkey in $(records "$c"); do [ "$(field "$newkey" head)" = "$HEAD_B" ] && break; done
  newkey=$(basename "$newkey")
  [ "$(field "$c/main/state/review-requests/$newkey" phase)" = requested ] || fail "the old head's mark cleared the new head"
  drive "$c" "$newkey" rp6b "$HEAD_B"
  row_line "6 (withdrawn, then replaced head; old request)" "$c" "$key" "$t0"
  row_line "6 (withdrawn, then replaced head; new request)" "$c" "$newkey" "$t0"
  [ "$(starts_of "$c" "$key")" = 0 ] || fail "the withdrawn request started a reviewer"
  pass "row 6: a withdrawn request starts nothing, and a stale result never clears the new head"
}

test_replay_row_7_requester_offline_guard_fails() {
  local c key t0
  t0=$(date +%s)
  c=$(make_case row7)
  spawn_cleanup rp7
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rp7 > /dev/null || fail "claim failed"
  spawn_review "$c" rp7 "Review of: $PR7
Review request: $key" > /dev/null || fail "the reviewer did not start"
  scan "$c" || fail "scan failed"
  mark "$c" "$HEAD_A" success
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"FAILURE"' > "$c/forge/pr-7.json"
  # shellcheck disable=SC2016 # the stand-in's own arguments, expanded when it runs
  printf '#!/usr/bin/env bash\n[ "$1" != ui ] || exit 1\nexec "%s" "$@"\n' "$ROOT/bin/fm-send.sh" > "$c/offline-send"
  chmod +x "$c/offline-send"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$c/offline-send" || fail "scan failed"
  [ -z "$(notice "$c" ui marked)" ] || fail "an offline mate received the verdict"
  scan "$c" || fail "scan failed"
  assert_contains "$(notice "$c" ui marked)" "at the verdict: red" "the verdict arrives later with the failing guard"
  assert_contains "$(show "$c" "$key")" "guard_state: red" "the outstanding guard stays visible"
  row_line "7 (requesting mate offline at the verdict, guard rerun failing)" "$c" "$key" "$t0"
  pass "row 7: the verdict reaches an offline requesting mate later without another review, and the failing guard stays visible"
}

test_replay_row_8_forged_evidence() {
  local c key t0
  t0=$(date +%s)
  c=$(make_case row8)
  spawn_cleanup rp8
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rp8 > /dev/null || fail "claim failed"
  spawn_review "$c" rp8 "Review of: $PR7
Review request: $key" > /dev/null || fail "the reviewer did not start"
  mark "$c" "$HEAD_A" success someone-else
  printf 'done [at=1500]: PR %s reviewed\n' "$PR7" >> "$c/rv/state/rp8.status"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = reviewer-started ] || fail "forged evidence cleared the review"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the real mark did not clear the review"
  row_line "8 (forged mark and builder text, then the real mark)" "$c" "$key" "$t0"
  pass "row 8: forged evidence clears nothing, and only the real mark does"
}

# Figures over a synthetic history of eleven builds, reported for the newest
# ten: ready-to-dispatch time, unclaimed requests and duplicate starts.
test_report_figures() {
  local c i head url key out
  c=$(make_case figures)
  rm -f "$c/ui/state/t1.meta" "$c/ui/state/t1.status"
  for i in 1 2 3 4 5 6 7 8 9 10 11; do
    head=$(printf '%040d' "$i")
    url="https://github.com/acme/app/pull/$((10 + i))"
    fm_write_meta "$c/ui/state/b$i.meta" "window=sess:fm-b$i" "kind=ship" "pr=$url" "pr_head=$head"
    printf 'done [at=%s]: PR %s\n' "$((1000 + i * 10))" "$url" > "$c/ui/state/b$i.status"
    pr_json OPEN false "$head" > "$c/forge/pr-$((10 + i)).json"
  done
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=4000 || fail "scan failed"
  for key in $(records "$c"); do
    i=$(( $(field "$key" pr_number) - 10 ))
    key=$(basename "$key")
    case "$i" in 1|5) continue ;; esac
    claim "$c" "$key" "rv$i" > /dev/null || fail "claim $i failed"
    reviewer_job "$c" "rv$i" "Review request: $key"
    [ "$i" != 7 ] || reviewer_job "$c" "rv${i}x" "Review request: $key"
  done
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=5000 || fail "scan failed"
  out=$(report "$c")
  printf '%s\n' "$out" | sed 's/^/# /'
  assert_contains "$out" "requests: 10" "the report covers the newest ten"
  assert_contains "$out" "unclaimed requests: 1" "the older unclaimed build is outside the ten"
  assert_contains "$out" "duplicate starts: 1" "the second start counts as a duplicate"
  assert_contains "$out" "median ready-to-dispatch seconds: 3930" "the median is over the claimed builds"
  pass "the report gives ready-to-dispatch time, unclaimed requests and duplicate starts over the newest ten builds"
}

# Turning delivery off mid-flight keeps every request and claim and sends
# nothing; turning it on again sends what is outstanding, once.
test_disable_keeps_requests() {
  local c key k2 before
  c=$(make_case disable)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rd1 > /dev/null || fail "claim failed"
  sed -i.orig 's/^deliver on$/deliver off/' "$c/main/config/review-route"
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  before=$(bodies "$c" ui | grep -c 'Review request')
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "a request was lost or not recorded with delivery off"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = picked-up ] || fail "the claimed request was not kept"
  [ -d "$c/rv/state/review-claims/$key" ] || fail "the claim was lost"
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 1 ] || fail "delivery off sent a request"
  [ "$(bodies "$c" ui | grep -c 'Review request')" = "$before" ] || fail "delivery off sent a notice"
  sed -i.orig 's/^deliver off$/deliver on/' "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 2 ] || fail "turning delivery on did not send the outstanding request once"
  for k2 in $(records "$c"); do
    [ "$(field "$k2" delivery_attempts)" -le 1 ] || fail "a request was sent more than once"
  done
  pass "turning delivery off mid-flight keeps every request and claim; on again sends the outstanding one once"
}

# The previous version runs its watcher sweep, wake drain and current-state
# read over homes that hold every record this version writes.
test_rollback_reads_records() {
  local c old key rc i
  old=${FM_REVIEW_REQUEST_OLD_ROOT:-}
  if [ -z "$old" ] || [ ! -x "$old/bin/fm-watch.sh" ]; then
    printf '# rollback case skipped: set FM_REVIEW_REQUEST_OLD_ROOT to a checkout of the version before this feature\n'
    pass "rollback: skipped, no previous version given"
    return 0
  fi
  [ ! -e "$old/bin/fm-review-request.sh" ] || fail "FM_REVIEW_REQUEST_OLD_ROOT already has this feature"
  c=$(make_case rollback)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rb1 > /dev/null || fail "claim failed"
  reviewer_job "$c" rb1 "Review request: $key"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  for i in 1 2 3 4; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$(failing_send "$c")" || fail "scan failed"
  done
  grep -q 'check: review-request:' "$c/main/state/.wake-queue" || fail "the fixture queued no review-request wake"
  # The previous watcher's check sweep over main.
  printf '#!/usr/bin/env bash\nprintf "stop-cycle\\n"\n' > "$c/main/state/z-stop.check.sh"
  chmod 0700 "$c/main/state/z-stop.check.sh"
  FM_HOME="$c/main" "$old/bin/fm-check-register.sh" z-stop > /dev/null || fail "the previous version could not register a check"
  rc=0
  perl -e 'alarm shift; exec @ARGV' 90 env -u FM_CHECK_TIMEOUT FM_HOME="$c/main" FM_ROOT_OVERRIDE="$c/main" \
    FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 FM_SEND_SETTLE=0 \
    FAKE_FORGE="$c/forge" PATH="$c/fakebin:$PATH" "$old/bin/fm-watch.sh" > "$c/old-watch.out" 2> "$c/old-watch.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "the previous watcher failed over this version's records ($rc): $(tail -5 "$c/old-watch.err")"
  # The previous wake drain presents this version's wakes as ordinary checks.
  rc=0
  env PATH="$c/fakebin:$PATH" FM_HOME="$c/main" FM_ROOT_OVERRIDE="$c/main" "$old/bin/fm-wake-drain.sh" > "$c/old-drain.out" 2> "$c/old-drain.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "the previous wake drain failed ($rc): $(tail -5 "$c/old-drain.err")"
  grep -q 'review-request' "$c/old-drain.out" || fail "the previous wake drain did not show the review-request wake"
  # The previous current-state read in both mates' homes.
  for i in "ui t1" "rv rb1"; do
    rc=0
    env PATH="$c/fakebin:$PATH" FM_HOME="$c/${i% *}" FM_ROOT_OVERRIDE="$c/${i% *}" FM_CREW_STATE_NO_FORGE=1 \
      "$old/bin/fm-crew-state.sh" "${i#* }" > "$c/old-state.out" 2> "$c/old-state.err" || rc=$?
    [ "$rc" -eq 0 ] && [ -s "$c/old-state.out" ] || fail "the previous current-state read failed in ${i% *} ($rc): $(tail -3 "$c/old-state.err")"
  done
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the previous version changed a request record"
  [ -d "$c/rv/state/review-claims/$key" ] || fail "the previous version removed a claim"
  pass "rollback: the previous watcher, wake drain and current-state read run cleanly over this version's records"
}

fm_test_run \
  test_replay_row_1_lost_wake_or_buried \
  test_replay_row_2_lost_receipt_concurrent_restart \
  test_replay_row_3_manual_review_adopted \
  test_replay_row_4_restart_between_claim_launch_receipt \
  test_replay_row_5_no_pickup_or_stale \
  test_replay_row_6_owner_withdraws_or_replaces \
  test_replay_row_7_requester_offline_guard_fails \
  test_replay_row_8_forged_evidence \
  test_report_figures \
  test_disable_keeps_requests \
  test_rollback_reads_records
