#!/usr/bin/env bash
# fm-review-request replay: every row of the review-request failure table run
# end to end through the real delivery (bin/fm-send.sh into the mate's inbox),
# the real claim, and the real bin/fm-spawn.sh in the reviewing mate's home,
# then the figures report, turning delivery off mid-flight, and the previous
# version reading this version's records.
#
# Each row prints one TAP comment line: its elapsed seconds, the reviewer
# starts the launch receipts record, and the request's final phase. Every row
# asserts at most one start and no clearance without the review mark, and a
# start count the report cannot give fails the row.
#
# The rollback case runs the previous version from FM_REVIEW_REQUEST_OLD_ROOT,
# a git checkout of ROLLBACK_BASE (the firstmate main this branch was last
# merged with). It fails when that checkout is missing or at another commit.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-request-replay)
# shellcheck source=tests/review-request-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-helpers.sh"

ROLLBACK_BASE=4a798185c034899eb4b62d16c5295c35ac25fc49

report() {  # <case> [args...]
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/main" bash "$RR" report "$@"
}

starts_of() {  # <case> <key>: recorded reviewer starts for the request
  report "$1" --last 100 | awk -F'\t' -v k="$2" '$1 == k { print $8 }'
}

# One row's line: elapsed time, recorded starts and final phase.
row_line() {  # <row> <case> <key> <start-epoch>
  local starts phase
  starts=$(starts_of "$2" "$3")
  phase=$(field "$2/main/state/review-requests/$3" phase)
  printf '# row %s: elapsed %ss, reviewer starts %s, final phase %s\n' "$1" "$(( $(date +%s) - $4 ))" "${starts:-missing}" "$phase"
  case "$starts" in ''|*[!0-9]*) fail "row $1 has no recorded start count ($starts)" ;; esac
  [ "$starts" -le 1 ] || fail "row $1 started $starts reviewers"
}

# Start the claimed reviewer for real, post the mark, and let main see it.
drive() {  # <case> <key> <job> <head>
  spawn_review "$1" "$3" "Review of: $PR7
Review request: $2" > "$1/spawn-$3.out" || fail "the claimed reviewer $3 did not start: $(cat "$1/spawn-$3.out")"
  scan "$1" || fail "scan failed"
  [ "$(field "$1/main/state/review-requests/$2" phase)" = reviewer-started ] || fail "the started reviewer was not seen"
  mark "$1" "$4" success
  scan "$1" || fail "scan failed"
  [ "$(field "$1/main/state/review-requests/$2" phase)" = marked ] || fail "the mark did not mark the request"
}

# Row 1: a ready build whose newest line is a working update, and no wake.
test_replay_row_1_lost_wake_or_buried() {
  local c key t0
  t0=$(date +%s)
  c=$(make_case row1)
  spawn_cleanup rp1
  spawn_world "$c"
  printf 'done [at=1000]: PR %s\nworking [at=1100]: writing up notes while the review runs\n' "$PR7" > "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ -n "$(field "$c/main/state/review-requests/$key" delivered_at)" ] || fail "a ready build under a working update was not delivered"
  claim "$c" "$key" rp1 > /dev/null || fail "claim failed"
  drive "$c" "$key" rp1 "$HEAD_A"
  row_line "1 (lost wake, ready report under a working update)" "$c" "$key" "$t0"
  pass "row 1: a lost wake or a ready report under a working update is found, sent and reviewed once"
}

# Row 2: a lost receipt, concurrent sends, two pickups racing, and a restart
# after the enqueue.
test_replay_row_2_lost_receipt_concurrent_restart() {
  local c key t0 a b wins
  t0=$(date +%s)
  c=$(make_case row2)
  spawn_cleanup rp2a rp2b
  spawn_world "$c"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$(lost_receipt_send "$c")" || fail "scan failed"
  ( scan "$c" ) & ( scan "$c" ) & ( scan "$c" ) &
  wait
  key=$(key_of "$c")
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 1 ] || fail "lost receipts and concurrent sends made more than one inbox request"
  a=0; b=0
  ( claim "$c" "$key" rp2a > /dev/null 2>&1 ) & pa=$!
  ( claim "$c" "$key" rp2b > /dev/null 2>&1 ) & pb=$!
  wait "$pa" || a=$?
  wait "$pb" || b=$?
  wins=0
  [ "$a" -ne 0 ] || wins=$((wins + 1))
  [ "$b" -ne 0 ] || wins=$((wins + 1))
  [ "$wins" = 1 ] || fail "two racing pickups gave $wins claims"
  if [ "$a" -eq 0 ]; then drive "$c" "$key" rp2a "$HEAD_A"; else drive "$c" "$key" rp2b "$HEAD_A"; fi
  if [ "$a" -eq 0 ]; then out=$(spawn_review "$c" rp2b "Review of: $PR7
Review request: $key"); else out=$(spawn_review "$c" rp2a "Review of: $PR7
Review request: $key"); fi && fail "the losing pickup started a reviewer: $out"
  row_line "2 (lost receipt, concurrent sends and pickups, restart after enqueue)" "$c" "$key" "$t0"
  pass "row 2: a lost receipt, concurrent sends and racing pickups give one inbox request and one start"
}

# Row 3: a manual review reaches the reviewing mate through another path
# after delivery and before the next scan.
test_replay_row_3_manual_review_adopted() {
  local c key t0 out
  t0=$(date +%s)
  c=$(make_case row3)
  spawn_cleanup rp3m rp3r
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  out=$(spawn_review "$c" rp3m "Review of: $PR7") || fail "the manual reviewer did not start: $out"
  out=$(claim "$c" "$key" rp3r 2>&1) && fail "the delivered request was claimed beside the manual reviewer: $out"
  out=$(spawn_review "$c" rp3r "Review of: $PR7
Review request: $key") && fail "a second reviewer started beside the manual one: $out"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" claim_task)" = rp3m ] || fail "the manual review is not the request's reviewer"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the manual review's mark was not seen"
  row_line "3 (manual review started after delivery, before the scan)" "$c" "$key" "$t0"
  pass "row 3: a manual review started between delivery and scan is the one reviewer, and no second starts"
}

# Row 4: interrupted inside the claim and inside the launch, then restarted.
test_replay_row_4_restart_between_claim_launch_receipt() {
  local c key t0 now
  t0=$(date +%s)
  c=$(make_case row4)
  spawn_cleanup rp4 rp4x
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  mkdir -p "$c/rv/state/review-claims/$key"
  claim "$c" "$key" rp4 > /dev/null 2>&1 && fail "an incomplete claim was claimed over"
  repair "$c" "$key" --release > /dev/null || fail "repair could not release the incomplete claim"
  claim "$c" "$key" rp4 > /dev/null || fail "claim failed"
  receipt "$c" rp4 "$HEAD_A" "$key" 999999
  now=$(date +%s)
  for step in 100 8000 16000 24000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ -z "$(find "$c/rv/state" -maxdepth 1 -name 'rp*.meta')" ] || fail "a timeout started a reviewer"
  spawn_review "$c" rp4x "Review of: $PR7" > /dev/null && fail "another reviewer started beside the stopped launch's claim"
  drive "$c" "$key" rp4 "$HEAD_A"
  row_line "4 (interrupted inside claim and inside launch, then restarted)" "$c" "$key" "$t0"
  pass "row 4: an interruption inside claim or launch starts nothing on timeout, and the holder starts once"
}

# Row 5: no pickup with a failed reminder, then a stale started review.
test_replay_row_5_no_pickup_or_stale() {
  local c key t0 now
  t0=$(date +%s)
  c=$(make_case row5)
  spawn_cleanup rp5
  spawn_world "$c"
  now=$(date +%s)
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW="$now" || fail "scan failed"
  key=$(key_of "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 1900)) FM_REVIEW_REQUEST_SEND="$(failing_send "$c")" || fail "scan failed"
  for step in 2000 3700 9000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ "$(grep -c "request $key .* has been requested" "$c/main/state/.wake-queue")" = 1 ] || fail "no pickup was not escalated once"
  assert_contains "$(bodies "$c" rv)" "Reminder: review request $key" "the failed reminder was retried"
  claim "$c" "$key" rp5 > /dev/null || fail "claim failed"
  spawn_review "$c" rp5 "Review of: $PR7
Review request: $key" > /dev/null || fail "the reviewer did not start"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9100)) || fail "scan failed"
  for step in 17000 25000 33000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ "$(grep -c "request $key .* has been reviewer-started" "$c/main/state/.wake-queue")" = 1 ] || fail "the stale review was not escalated once"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  row_line "5 (no pickup with a failed reminder, then a stale review)" "$c" "$key" "$t0"
  pass "row 5: no pickup and a stale review are each escalated once, a failed reminder is retried, and one reviewer starts"
}

# Row 6: a real hold, a start with no scan first after a draft, and a
# replaced head.
test_replay_row_6_owner_withdraws_or_replaces() {
  local c key newkey t0 out
  t0=$(date +%s)
  c=$(make_case row6)
  spawn_cleanup rp6a rp6b
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  hold_task "$c" t1
  out=$(claim "$c" "$key" rp6a 2>&1) && fail "a held task's request was claimed: $out"
  rm -f "$c/ui/state/holds.json"
  claim "$c" "$key" rp6a > /dev/null || fail "claim failed"
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  out=$(spawn_review "$c" rp6a "Review of: $PR7
Review request: $key") && fail "a reviewer started for a pull request back in draft, before any scan: $out"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = withdrawn ] || fail "a draft did not withdraw the request"
  mark "$c" "$HEAD_A" success
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  for newkey in $(records "$c"); do [ "$(field "$newkey" head)" = "$HEAD_B" ] && break; done
  newkey=$(basename "$newkey")
  [ "$(field "$c/main/state/review-requests/$newkey" phase)" = requested ] || fail "the old head's mark cleared the new head"
  claim "$c" "$newkey" rp6b > /dev/null || fail "claim of the new head failed"
  drive "$c" "$newkey" rp6b "$HEAD_B"
  row_line "6 (held, drafted before the start, then a replaced head; old request)" "$c" "$key" "$t0"
  row_line "6 (held, drafted before the start, then a replaced head; new request)" "$c" "$newkey" "$t0"
  [ "$(starts_of "$c" "$key")" = 0 ] || fail "the withdrawn request started a reviewer"
  pass "row 6: a hold or a draft stops claim and start with no scan between, and a stale result never clears the new head"
}

# Row 7: the requesting mate offline through every bounded attempt at the
# verdict, back later, and the guard rerun changing afterwards.
test_replay_row_7_requester_offline_guard_fails() {
  local c key t0 i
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
  for i in 1 2 3 4 5 6; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$c/offline-send" || fail "scan failed"
  done
  [ -z "$(notice "$c" ui marked)" ] || fail "an offline mate received the verdict"
  scan "$c" || fail "scan failed"
  assert_contains "$(notice "$c" ui marked)" "at the verdict: red" "the verdict arrives after the outage with the failing guard"
  assert_contains "$(show "$c" "$key")" "guard_state: red" "the outstanding guard stays visible"
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"SUCCESS"' > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  assert_contains "$(bodies "$c" ui)" "the review-guard check is now green" "the guard change reaches the requesting mate"
  assert_contains "$(bodies "$c" rv)" "the review-guard check is now green" "the guard change reaches the reviewing mate"
  row_line "7 (requesting mate offline through every attempt, guard changing later)" "$c" "$key" "$t0"
  pass "row 7: the verdict outlasts the outage without another review, and the later guard change reaches both mates"
}

# Row 8: a forged mark, builder text, and statuses that conflict at one time.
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
  printf '[{"context":"acme/review","state":"error","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z"},{"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = changes-needed ] || fail "an older success beat a newer error at one time"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the real mark did not clear the review"
  row_line "8 (forged mark, builder text and conflicting statuses, then the real mark)" "$c" "$key" "$t0"
  pass "row 8: forged and conflicting evidence clears nothing, and only the real current mark does"
}

# Figures over a synthetic history of eleven builds, reported for the newest
# ten, counted from the launch receipts real spawns write: ready-to-dispatch
# time, unclaimed requests and duplicate starts, kept after cleanup; and a
# count the report cannot read fails.
test_report_figures() {
  local c i head url key out rc
  c=$(make_case figures)
  rm -f "$c/ui/state/t1.meta" "$c/ui/state/t1.status"
  for i in 1 2 3 4 5 6 7 8 9 10 11; do
    head=$(printf '%040d' "$i")
    url="https://github.com/acme/app/pull/$((10 + i))"
    fm_write_meta "$c/ui/state/b$i.meta" "window=sess:fm-b$i" "kind=ship" "branch=$BRANCH" "pr=$url" "pr_head=$head"
    printf 'done [at=%s]: PR %s\n' "$((1000 + i * 10))" "$url" > "$c/ui/state/b$i.status"
    pr_json OPEN false "$head" > "$c/forge/pr-$((10 + i)).json"
  done
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=4000 FM_CHECK_TIMEOUT=120 FM_REVIEW_REQUEST_SCAN_BUDGET=110 || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 11 ] || fail "not every build got a request: $(records "$c" | wc -l)"
  for key in $(records "$c"); do
    i=$(( $(field "$key" pr_number) - 10 ))
    head=$(field "$key" head)
    url=$(field "$key" pr_url)
    key=$(basename "$key")
    case "$i" in 1|5) continue ;; esac
    claim "$c" "$key" "rv$i" > /dev/null || fail "claim $i failed"
    # Each claimed build's reviewer launches: a receipt and a record, as a spawn writes them.
    mkdir -p "$c/rv/state/review-launches"
    printf 'job=rv%s\npr_url=%s\nhead=%s\nkey=%s\nadmitted_at=4500\npid=999999\n' "$i" "$url" "$head" "$key" > "$c/rv/state/review-launches/rv$i.4500.1"
    fm_write_meta "$c/rv/state/rv$i.meta" "window=sess:fm-rv$i" "kind=ship" "review_of=$url"
  done
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=5000 FM_CHECK_TIMEOUT=120 FM_REVIEW_REQUEST_SCAN_BUDGET=110 || fail "scan failed"
  # Build 7's reviewer launches again under the same name: a duplicate start.
  key=$(for key in $(records "$c"); do [ "$(field "$key" pr_number)" = 17 ] && basename "$key"; done)
  printf 'job=rv7\npr_url=%s\nhead=%s\nkey=%s\nadmitted_at=4600\npid=999999\n' "https://github.com/acme/app/pull/17" "$(printf '%040d' 7)" "$key" \
    > "$c/rv/state/review-launches/rv7.4600.2"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=5100 FM_CHECK_TIMEOUT=120 FM_REVIEW_REQUEST_SCAN_BUDGET=110 || fail "scan failed"
  # Cleanup removes the reviewers' records; the starts stay counted.
  rm -f "$c"/rv/state/rv*.meta
  out=$(report "$c") || fail "report failed: $out"
  printf '%s\n' "$out" | sed 's/^/# /'
  assert_contains "$out" "requests: 10" "the report covers the newest ten"
  assert_contains "$out" "unclaimed requests: 1" "the older unclaimed build is outside the ten"
  assert_contains "$out" "duplicate starts: 1" "the second launch under one name counts as a duplicate, after cleanup"
  assert_contains "$out" "median ready-to-dispatch seconds: 3930" "the median is over the claimed builds"
  mv "$c/rv" "$c/rv.gone"
  rc=0; out=$(report "$c") || rc=$?
  [ "$rc" -ne 0 ] && assert_contains "$out" "starts unreadable" "a missing count fails the report"
  pass "the report counts recorded launches over the newest ten builds, keeps them after cleanup, and fails on a missing count"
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
  [ -f "$c/rv/state/review-claims/$key/claim" ] || fail "the claim was lost"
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

# The previous version, pinned to ROLLBACK_BASE, runs its watcher sweep, wake
# drain, inbox reader and current-state read over homes that hold every
# record this version writes, and changes none of them.
test_rollback_reads_records() {
  local c old key rc i sum_before sum_after
  old=${FM_REVIEW_REQUEST_OLD_ROOT:-}
  [ -n "$old" ] && [ -x "$old/bin/fm-watch.sh" ] || fail "set FM_REVIEW_REQUEST_OLD_ROOT to a git checkout of $ROLLBACK_BASE"
  [ "$(git -C "$old" rev-parse HEAD 2>/dev/null)" = "$ROLLBACK_BASE" ] \
    || fail "FM_REVIEW_REQUEST_OLD_ROOT is at $(git -C "$old" rev-parse HEAD 2>/dev/null || echo 'no commit'), not $ROLLBACK_BASE"
  [ ! -e "$old/bin/fm-review-request.sh" ] || fail "FM_REVIEW_REQUEST_OLD_ROOT already has this feature"
  c=$(make_case rollback)
  spawn_cleanup rb1
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rb1 > /dev/null || fail "claim failed"
  spawn_review "$c" rb1 "Review of: $PR7
Review request: $key" > /dev/null || fail "the reviewer did not start"
  scan "$c" || fail "scan failed"
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  for i in 1 2 3 4; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$(failing_send "$c")" || fail "scan failed"
  done
  [ -d "$c/rv/state/review-launches" ] && [ -d "$c/main/state/review-requests/$key.d" ] || fail "the fixture lacks this version's records"
  grep -q 'check: review-request:' "$c/main/state/.wake-queue" || fail "the fixture queued no review-request wake"
  sum_before=$(find "$c/main/state/review-requests" "$c/rv/state/review-claims" "$c/rv/state/review-launches" -type f ! -name '.*' -exec cksum {} + | sort)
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
  # The previous inbox reader reads every notice this version delivered.
  for i in "$c"/main/state/rv.inbox/*.msg "$c"/main/state/ui.inbox/*.msg; do
    [ -f "$i" ] || continue
    bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$old/bin/fm-task-inbox-lib.sh" "$i" > /dev/null \
      || fail "the previous inbox reader could not read $(basename "$i")"
  done
  # The previous current-state read in both mates' homes.
  for i in "ui t1" "rv rb1"; do
    rc=0
    env PATH="$c/fakebin:$PATH" FM_HOME="$c/${i% *}" FM_ROOT_OVERRIDE="$c/${i% *}" FM_CREW_STATE_NO_FORGE=1 \
      "$old/bin/fm-crew-state.sh" "${i#* }" > "$c/old-state.out" 2> "$c/old-state.err" || rc=$?
    [ "$rc" -eq 0 ] && [ -s "$c/old-state.out" ] || fail "the previous current-state read failed in ${i% *} ($rc): $(tail -3 "$c/old-state.err")"
  done
  sum_after=$(find "$c/main/state/review-requests" "$c/rv/state/review-claims" "$c/rv/state/review-launches" -type f ! -name '.*' -exec cksum {} + | sort)
  [ "$sum_before" = "$sum_after" ] || fail "the previous version changed this version's records"
  pass "rollback: the previous watcher, wake drain, inbox reader and current-state read run cleanly over this version's records"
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
