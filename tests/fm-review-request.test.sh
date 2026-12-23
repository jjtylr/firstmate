#!/usr/bin/env bash
# fm-review-request: main finds or creates one durable review request when a
# requesting mate's pull request is ready for a required review, delivers it
# to the reviewing mate when its route says so, admits one reviewer for it, and
# carries where it stands and its verdict to both mates.
#
# Every case builds disposable homes (main, a requesting mate, a reviewing
# mate) with synthetic tasks and a fake forge served from files, in the real
# gate shape: the guard is a required check and the review mark is not.
# Delivery runs through the real bin/fm-send.sh into the mate's durable inbox,
# with a stubbed terminal, unless a case swaps in a send that fails on purpose.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-request)
# shellcheck source=tests/review-request-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-helpers.sh"

rec_of() { printf '%s/main/state/review-requests/%s\n' "$1" "$2"; }  # <case> <key>

# Item 1: a ready frozen commit yields one request and one delivery by the next
# pass, in the real gate shape; the stopped-twin shape with the same pending
# guard yields none.
test_ready_sweep_creates_one_request() {
  local c rec body
  c=$(make_case ready-sweep)
  grep -q acme/review "$c/forge/branch.json" && fail "the fixture requires the review mark itself"
  # The stopped twin: same repository, same pending guard, but stopped after its report.
  fm_write_meta "$c/ui/state/twin.meta" "window=sess:fm-twin" "kind=ship" "branch=$BRANCH" "pr=https://github.com/acme/app/pull/8" "pr_head=$HEAD_B"
  printf 'done [at=1000]: PR https://github.com/acme/app/pull/8\nblocked [at=1100]: stopped by the owner\n' > "$c/ui/state/twin.status"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-8.json"
  scan "$c" || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "expected one request, got: $(records "$c")"
  rec=$(records "$c")
  [ "$(field "$rec" pr_url)" = "$PR7" ] && [ "$(field "$rec" head)" = "$HEAD_A" ] \
    && [ "$(field "$rec" review)" = acme/review ] && [ "$(field "$rec" requester_task)" = t1 ] \
    || fail "the request does not name the ready pull request: $(cat "$rec")"
  [ "$(field "$rec" ready_at)" = 1000 ] || fail "ready_at is not the ready report's time"
  [ -n "$(field "$rec" delivered_at)" ] || fail "the request was not delivered"
  [ "$(inbox_count "$c")" = 1 ] || fail "expected one inbox record for the reviewing mate"
  body=$(cat "$c"/main/state/rv.inbox/*.msg)
  assert_contains "$body" "Review request ${rec##*/}" "message names the key"
  assert_contains "$body" "Head: $HEAD_A" "message names the full head"
  assert_contains "$body" "Owner of the next action: rv" "the request carries the shared view"
  scan "$c" || fail "second scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] && [ "$(inbox_count "$c")" = 1 ] \
    || fail "a second pass made another request or delivery"
  pass "a ready frozen commit in the real gate shape gets one request and one delivery; the stopped twin gets none"
}

# Failure row 1: no notification, and the newest line a working update after
# the ready report. Readiness comes from typed status and the forge, and the
# request is written before the send.
test_lost_wake_or_buried_request() {
  local c rec send
  c=$(make_case lost-wake)
  printf 'done [at=1000]: PR %s\nworking [at=1100]: tidying notes while the review runs\n' "$PR7" > "$c/ui/state/t1.status"
  send=$(failing_send "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  rec=$(records "$c")
  [ -n "$rec" ] || fail "a ready build whose newest line is a working update got no request"
  [ -n "$(field "$rec" persisted_at)" ] && [ "$(field "$rec" delivery_attempts)" = 1 ] \
    && [ -z "$(field "$rec" delivered_at)" ] || fail "the request was not persisted before the failed send: $(cat "$rec")"
  [ "$(inbox_count "$c")" = 0 ] || fail "the failed send reached the inbox"
  scan "$c" || fail "rerun failed"
  [ -n "$(field "$rec" delivered_at)" ] && [ "$(inbox_count "$c")" = 1 ] \
    || fail "the rerun did not send the persisted request once"
  # A later stop, unlike a working update, does withdraw it.
  printf 'blocked [at=1200]: stopped\n' >> "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = withdrawn ] || fail "a later stop did not withdraw the request"
  pass "a lost notification or a request under a working update is found from durable facts and sent once"
}

# Failure row 2: a lost receipt is retried with the same delivery up to the
# bound, concurrent scans make one request and one inbox record, and a restart
# after the enqueue does not enqueue a second.
test_lost_receipt_concurrent_restart() {
  local c rec send i
  c=$(make_case lost-receipt)
  send=$(lost_receipt_send "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  rec=$(records "$c")
  [ "$(field "$rec" delivery_attempts)" = 2 ] || fail "each unconfirmed send was not counted"
  [ "$(inbox_count "$c")" = 1 ] || fail "a resend after a lost receipt made a second inbox record: $(inbox_count "$c")"
  scan "$c" || fail "restart scan failed"
  [ -n "$(field "$rec" delivered_at)" ] && [ "$(inbox_count "$c")" = 1 ] \
    || fail "the confirmed resend did not land on the one record"

  c=$(make_case send-bound)
  send=$(failing_send "$c")
  for i in 1 2 3 4 5; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan $i failed"
  done
  [ "$(wc -l < "$c/sends.log" | tr -d ' ')" = 3 ] || fail "sends were not bounded at three: $(wc -l < "$c/sends.log")"
  rec=$(records "$c")
  [ "$(field "$rec" escalated_stall)" = delivery ] || fail "the exhausted delivery was not escalated"
  [ "$(grep -c 'check: review-request: request .* was not delivered' "$c/main/state/.wake-queue")" = 1 ] \
    || fail "the exhausted delivery did not wake main exactly once"
  [ "$(field "$rec" phase)" = requested ] || fail "an undelivered request was dropped"
  [ "$(sort -u "$c/sends.log" | wc -l | tr -d ' ')" = 1 ] || fail "retries did not reuse the same delivery and body"

  c=$(make_case concurrent)
  ( scan "$c" ) & ( scan "$c" ) & ( scan "$c" ) &
  wait
  scan "$c" || fail "settling scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "concurrent scans made more than one request"
  [ "$(inbox_count "$c")" = 1 ] || fail "concurrent scans delivered more than once: $(inbox_count "$c")"
  pass "lost receipts retry the same delivery with a bound, and concurrent or restarted scans send once"
}

# Failure row 6, dispatch part: closed, draft, a real backlog hold or a
# replaced head before dispatch sends nothing and withdraws the request; a
# request found ready again on its head is a new occurrence sent again.
test_withdrawn_before_dispatch() {
  local c rec new shape
  for shape in closed draft held; do
    c=$(make_case "withdraw-$shape")
    printf 'deliver off\nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
      > "$c/main/config/review-route"
    scan "$c" || fail "scan failed"
    rec=$(records "$c")
    [ -n "$rec" ] || fail "$shape: no request before the change"
    case "$shape" in
      closed) pr_json CLOSED false "$HEAD_A" > "$c/forge/pr-7.json" ;;
      draft) pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json" ;;
      held) hold_task "$c" t1 ;;
    esac
    sed -i.bak 's/^deliver off$/deliver on/' "$c/main/config/review-route"
    scan "$c" || fail "scan failed"
    [ "$(field "$rec" phase)" = withdrawn ] || fail "$shape: the request was not withdrawn"
    [ "$(inbox_count "$c")" = 0 ] || fail "$shape: a withdrawn request was sent"
    scan "$c" || fail "scan failed"
    [ "$(inbox_count "$c")" = 0 ] || fail "$shape: a withdrawn request was redelivered"
  done
  assert_contains "$(field "$rec" withdrawn_reason)" "held on its backlog" "the real hold is named"
  # The hold lifts on the same head: a new occurrence, delivered on its own.
  rm -f "$c/ui/state/holds.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] && [ "$(field "$rec" occurrence)" = 2 ] \
    || fail "a request ready again on its head is not a new occurrence: $(cat "$rec")"
  [ "$(inbox_count "$c")" = 1 ] || fail "the new occurrence was not delivered"

  c=$(make_case withdraw-replaced)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = withdrawn ] || fail "a forge head that moved did not withdraw the old request"
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  scan "$c" || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "the replaced head did not become a new request"
  for new in $(records "$c"); do [ "$new" = "$rec" ] || break; done
  [ "$(field "$new" head)" = "$HEAD_B" ] && [ "$(field "$new" phase)" = requested ] || fail "the new head's request is wrong"
  assert_contains "$(field "$rec" withdrawn_reason)" "head" "old request names the replaced head"
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 2 ] || fail "expected the old delivery and one for the new head"
  assert_contains "$(bodies "$c" rv)" "is withdrawn: the pull request head is $HEAD_B" "the reviewing mate is told the old head is withdrawn"
  assert_contains "$(bodies "$c" ui)" "is withdrawn: the pull request head is $HEAD_B" "the requesting mate is told too"
  rm -f "$c/ui/state/t1.meta"
  scan "$c" || fail "scan failed"
  [ "$(field "$new" phase)" = withdrawn ] || fail "a request whose task record is gone was not withdrawn"
  pass "closed, draft, held, replaced or vanished tasks are withdrawn before dispatch; a lifted hold opens a new occurrence"
}

# A withdrawal notice whose send fails is retried on later passes.
test_withdrawal_notice_retried() {
  local c rec send
  c=$(make_case withdraw-retry)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  send=$(failing_send "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  [ "$(field "$rec" phase)" = withdrawn ] || fail "the draft did not withdraw the request"
  ! bodies "$c" rv | grep -qF "is withdrawn" || fail "the failed stop notice reached the inbox"
  scan "$c" || fail "scan failed"
  assert_contains "$(bodies "$c" rv)" "Review request ${rec##*/} is withdrawn" "the stop notice is retried and lands"

  # The stop fails again on the pass that reopens the same head: it stays owed.
  c=$(make_case withdraw-retry-reopen)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  send=$(failing_send "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  [ "$(field "$rec" occurrence)" = 2 ] || fail "the ready head did not reopen the request"
  [ "$(field "$rec" stop_owed)" = 1 ] || fail "the first occurrence's unsent stop was not kept owed"
  ! bodies "$c" rv | grep -qF "is withdrawn" || fail "the failed stop notice reached the inbox"
  scan "$c" || fail "scan failed"
  [ "$(bodies "$c" rv | grep -cF "Review request ${rec##*/} is withdrawn")" = 1 ] || fail "the owed stop was not sent once after the reopen"
  [ -z "$(field "$rec" stop_owed)" ] || fail "a sent stop stayed owed"
  scan "$c" || fail "scan failed"
  [ "$(bodies "$c" rv | grep -cF "Review request ${rec##*/} is withdrawn")" = 1 ] || fail "the stop was sent again"
  pass "a withdrawal notice whose send fails is retried on the next pass, also after its head reopens"
}

# Readiness: the guard decides a review is required, the mark alone proves it,
# and missing, stale or forged evidence makes no request; show names why.
test_missing_or_forged_evidence_readiness() {
  local c out
  c=$(make_case missing-head)
  fm_write_meta "$c/ui/state/t1.meta" "window=sess:fm-t1" "kind=ship" "branch=$BRANCH" "pr=$PR7"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a task with no recorded head made a request"
  assert_contains "$(show "$c")" "no full head commit" "show names the missing head"

  c=$(make_case unreadable-required)
  : > "$c/forge/fail-branch"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "unreadable required checks made a request"
  assert_contains "$(show "$c")" "required checks on main could not be read" "show names the unreadable proof"
  [ "$(grep -c 'could not check task t1' "$c/main/state/.wake-queue")" = 1 ] || fail "the failed read was not reported exactly once"

  c=$(make_case guard-not-required)
  printf '{"protected":true,"protection":{"required_status_checks":{"contexts":["build"],"checks":[]}}}\n' > "$c/forge/branch.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a pull request whose base does not require the guard made a request"
  out=$(show "$c")
  assert_contains "$out" "skipped, no review required" "show says the build was skipped"
  assert_contains "$out" "review-guard is not a required check" "show says why"

  c=$(make_case guard-green)
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"SUCCESS"' > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a guard that already passed made a request"
  assert_contains "$(show "$c")" "already passed on this head without the review mark" "show says the guard passed"

  c=$(make_case other-mate)
  rm -f "$c/ui/state/t1.meta" "$c/ui/state/t1.status"
  fm_write_meta "$c/rv/state/t9.meta" "window=sess:fm-t9" "kind=ship" "branch=$BRANCH" "pr=$PR7" "pr_head=$HEAD_A"
  printf 'done [at=1000]: PR %s\n' "$PR7" > "$c/rv/state/t9.status"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a task in another mate's home made a request"

  c=$(make_case other-branch)
  PR_BRANCH=someone-else pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a pull request on a branch the task does not own made a request"

  c=$(make_case scout-task)
  fm_write_meta "$c/ui/state/t1.meta" "window=sess:fm-t1" "kind=scout" "branch=$BRANCH" "pr=$PR7" "pr_head=$HEAD_A"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a task that is not a ship made a request"

  c=$(make_case other-pr)
  printf 'done [at=1000]: PR https://github.com/acme/app/pull/8\n' > "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a ready report naming another pull request made a request"

  c=$(make_case checks-pending)
  pr_json OPEN false "$HEAD_A" IN_PROGRESS null > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a pull request whose own checks are unfinished made a request"

  c=$(make_case already-marked)
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a head already marked made a request"

  c=$(make_case forged-mark)
  mark "$c" "$HEAD_A" success someone-else
  scan "$c" || fail "scan failed"
  [ -n "$(records "$c")" ] || fail "a mark from another login was taken as the review"

  c=$(make_case unreadable-later)
  scan "$c" || fail "scan failed"
  : > "$c/forge/fail-pr"
  scan "$c" || fail "scan failed"
  [ "$(field "$(records "$c")" phase)" = requested ] || fail "an unreadable forge withdrew a request"
  pass "the guard decides a review is required, and missing, conflicting or forged evidence makes no request"
}

# Delivery off records and keeps every request and sends nothing; turning it
# on sends each outstanding request once.
test_delivery_off_keeps_records() {
  local c rec
  c=$(make_case delivery-off)
  printf 'route requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
    > "$c/main/config/review-route"
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "delivery off did not record both requests"
  [ "$(inbox_count "$c")" = 0 ] || fail "delivery off sent something"
  for rec in $(records "$c"); do
    [ "$(field "$rec" delivery_attempts)" = 0 ] || fail "delivery off counted a send"
  done
  printf 'deliver on\n' >> "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ "$(inbox_count "$c")" = 2 ] || fail "turning delivery on did not send each request once"
  rm -f "$c/main/config/review-route"
  scan "$c" || fail "scan with no route file failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "removing the route file lost requests"
  pass "delivery off keeps every request and sends nothing; on sends each outstanding request once"
}

# An invalid route file makes no request and is reported once; a blank or
# whitespace-only line is just a blank line.
test_invalid_route_reported_once() {
  local c
  c=$(make_case invalid-route)
  printf 'deliver yes\n' > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "an invalid route file made a request"
  [ "$(grep -c 'config/review-route is refused' "$c/main/state/.wake-queue")" = 1 ] \
    || fail "an invalid route file was not reported exactly once"
  c=$(make_case blank-route-line)
  printf '   \t \ndeliver on\n  \nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
    > "$c/main/config/review-route"
  scan "$c" || fail "a whitespace-only route line stopped the scan"
  [ -n "$(records "$c")" ] || fail "a whitespace-only route line hid the route"
  pass "an invalid route file is reported once, and a whitespace-only line is ignored"
}

# Failure row 4 and the scan's own isolation: one slow forge read or one
# damaged record stops only its own task; the scan resumes from where it
# stopped; and a request already persisted is sent before new discovery.
test_scan_budget_and_isolation() {
  local c rec k9 out start
  c=$(make_case fair)
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  : > "$c/forge/slow-7"
  out=$(scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=2 FM_REVIEW_REQUEST_SCAN_BUDGET=12) || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "the slow lookup starved the other task: $(records "$c")"
  k9=$(records "$c")
  [ "$(field "$k9" pr_number)" = 9 ] && [ -n "$(field "$k9" delivered_at)" ] || fail "the other task was not delivered"
  assert_contains "$(show "$c")" "the pull request could not be read from the forge" "the slow read is shown as missing proof"
  rm -f "$c/forge/slow-7"
  scan "$c" || fail "scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "the slow task was not checked once the forge answered"

  # A damaged record field is reported once and its task still moves.
  c=$(make_case damaged)
  printf 'deliver off\nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
    > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  sed -i.bak 's/^phase_at=.*/phase_at=12x/' "$rec"
  printf 'delivered_at=garbage\n' >> "$rec"
  sed -i.bak 's/^deliver off$/deliver on/' "$c/main/config/review-route"
  scan "$c" || fail "a damaged record stopped the scan"
  scan "$c" || fail "a damaged record stopped the scan"
  [ "$(grep -c "request ${rec##*/} has a damaged delivered_at" "$c/main/state/.wake-queue")" = 1 ] \
    || fail "the damaged field was not reported exactly once"
  [ "$(inbox_count "$c")" = 1 ] || fail "the request with a damaged field was not delivered"

  # The cursor: a pass cut short resumes after the last task it checked.
  c=$(make_case cursor)
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  printf 'deliver off\nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
    > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  [ "$(cat "$c/main/state/review-requests/.cursor-new")" = "1 ui t2" ] || fail "the cursor does not name the last task checked"

  # A send that hangs costs only its own record or task, within the pass.
  c=$(make_case hanging-send)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$(failing_send "$c")" || fail "scan failed"
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  printf '#!/usr/bin/env bash\nperl -e "select(undef, undef, undef, 60)"\n' > "$c/hang-send"
  chmod +x "$c/hang-send"
  start=$(date +%s)
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$c/hang-send" FM_REVIEW_REQUEST_SEND_BUDGET=2 FM_REVIEW_REQUEST_SCAN_BUDGET=10 \
    || fail "a hanging send stopped the scan"
  [ "$(($(date +%s) - start))" -le 20 ] || fail "a hanging send held the scan past its budget"
  k9=$(records "$c" | grep -vFx "$rec")
  [ -n "$k9" ] && [ "$(field "$k9" pr_number)" = 9 ] || fail "the hanging stop notice starved the other task"
  [ "$(cat "$c/main/state/review-requests/.cursor-pre")" = "$rec" ] || fail "the stop-notice retries did not record their place"
  scan "$c" || fail "scan failed"
  assert_contains "$(bodies "$c" rv)" "Review request ${rec##*/} is withdrawn" "the stop notice lands once the send answers"
  [ -n "$(field "$k9" delivered_at)" ] || fail "the other request was not delivered once the send answered"
  pass "one slow read, hanging send or damaged record stops only its own task, and the scan resumes from its cursor"
}

# The normal path: the watcher's own check sweep runs the scan while
# config/review-route exists, with no notification from anyone.
test_watcher_sweep_runs_the_scan() {
  local c rc=0
  c=$(make_case watcher)
  printf '#!/usr/bin/env bash\nprintf "stop-cycle\\n"\n' > "$c/main/state/z-stop.check.sh"
  chmod 0700 "$c/main/state/z-stop.check.sh"
  FM_HOME="$c/main" "$ROOT/bin/fm-check-register.sh" z-stop > /dev/null || fail "could not register the stop check"
  perl -e 'alarm shift; exec @ARGV' 90 env -u FM_CHECK_TIMEOUT FM_HOME="$c/main" FM_ROOT_OVERRIDE="$c/main" \
    FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 FM_SEND_SETTLE=0 \
    FAKE_FORGE="$c/forge" PATH="$c/fakebin:$PATH" "$ROOT/bin/fm-watch.sh" > "$c/watch.out" 2> "$c/watch.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "the watcher failed ($rc): $(tail -5 "$c/watch.err")"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "the watcher sweep made no request"
  [ "$(inbox_count "$c")" = 1 ] || fail "the watcher sweep did not deliver the request"
  pass "the watcher's check sweep finds and delivers a ready request with no notification"
}

# Claim once before starting: one claim, a second job refused, a spawn without
# the claim refused, and a second reviewer for a claimed pull request refused.
test_claim_once_then_start() {
  local c key out rc
  c=$(make_case claim-start)
  spawn_cleanup rqrv-early rqrv-one rqrv-two rqrv-three
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  out=$(spawn_review "$c" rqrv-early "Review of: $PR7
Review request: $key") && fail "a reviewer started without a claim: $out"
  assert_contains "$out" "is not claimed by rqrv-early" "spawn names the missing claim"
  claim "$c" "$key" rqrv-one > /dev/null || fail "the first claim failed"
  [ -f "$c/rv/state/review-claims/$key/claim" ] || fail "the claim was not published whole"
  claim "$c" "$key" rqrv-one > /dev/null || fail "the same job's claim did not succeed again"
  rc=0; out=$(claim "$c" "$key" rqrv-two 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second job claimed the same request"
  assert_contains "$out" "already claimed by rqrv-one" "second claim names the holder"
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = picked-up ] || fail "a claim did not make the request picked up"
  out=$(spawn_review "$c" rqrv-two "Review of: $PR7
Review request: $key") && fail "a job without the claim started: $out"
  assert_contains "$out" "claimed by rqrv-one" "spawn names the holder"
  # The claim cannot start a reviewer for another pull request.
  out=$(spawn_review "$c" rqrv-one "Review of: https://github.com/acme/app/pull/8
Review request: $key") && fail "a claim for one pull request started a reviewer for another: $out"
  assert_contains "$out" "is for $PR7" "spawn names the request's own pull request"
  [ ! -f "$c/rv/state/rqrv-one.meta" ] || fail "the reviewer for the other pull request has a record"
  out=$(spawn_review "$c" rqrv-one "Review of: $PR7
Review request: $key") || fail "the claimed reviewer did not start: $out"
  [ -f "$c/rv/state/rqrv-one.meta" ] || fail "the claimed reviewer has no record"
  out=$(spawn_review "$c" rqrv-three "Review of: $PR7") && fail "a second reviewer for the claimed pull request started: $out"
  assert_contains "$out" "a second reviewer is not started" "spawn refuses the second reviewer"
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = reviewer-started ] || fail "the started reviewer was not seen"
  [ "$(find "$c/rv/state" -maxdepth 1 -name 'rqrv-*.meta' | wc -l | tr -d ' ')" = 1 ] || fail "more than one reviewer started"
  [ "$(receipts_for "$c" "$HEAD_A")" = 1 ] || fail "the start was not recorded as one launch"
  pass "one claim before starting, and one request never starts two reviewers"
}

# Failure row 3: a manual review started after delivery and before the next
# scan, by URL or by task id, is admitted as the request's reviewer and the
# delivered request cannot start a second; unproven jobs make the request
# ambiguous, and only one of them can resolve it.
test_manual_review_adopted() {
  local c key out rc
  c=$(make_case adopt-gap)
  spawn_cleanup rqm-manual rqm-requested rqm-task
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ -n "$(field "$(rec_of "$c" "$key")" delivered_at)" ] || fail "the request was not delivered"
  out=$(spawn_review "$c" rqm-manual "Review of: $PR7") || fail "the manual reviewer did not start: $out"
  [ "$(field "$c/rv/state/review-claims/$key/claim" task)" = rqm-manual ] || fail "the manual start was not admitted as the request's reviewer"
  rc=0; out=$(claim "$c" "$key" rqm-requested 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the delivered request was claimed beside the manual reviewer"
  out=$(spawn_review "$c" rqm-requested "Review of: $PR7
Review request: $key") && fail "the delivered request started a second reviewer: $out"
  # A task-id "Review of:" goes through the same decision.
  fm_write_meta "$c/rv/state/rqm-ref.meta" "kind=ship" "pr=$PR7"
  out=$(spawn_review "$c" rqm-task "Review of: rqm-ref") && fail "a task-id review started a second reviewer: $out"
  assert_contains "$out" "a second reviewer is not started" "the task-id start is refused"
  rm -f "$c/rv/state/rqm-ref.meta"
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" claim_task)" = rqm-manual ] && [ "$(field "$(rec_of "$c" "$key")" phase)" = reviewer-started ] \
    || fail "the manual reviewer is not shown as the request's started reviewer"
  [ "$(find "$c/rv/state" -maxdepth 1 -name 'rqm-*.meta' | wc -l | tr -d ' ')" = 1 ] || fail "more than one reviewer started"

  c=$(make_case adopt-ambiguous)
  reviewer_job "$c" manual1 "Review of: $PR7 at $HEAD_A"
  reviewer_job "$c" manual2 "Review of: $PR7"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ -z "$(field "$(rec_of "$c" "$key")" claim_task)" ] || fail "an unproven match was adopted from its instructions"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = requested ] || fail "an ambiguous match counted as started"
  assert_contains "$(bodies "$c" rv)" "Do not start another reviewer" "the owner is asked to choose"
  ! bodies "$c" rv | grep -qF 'Before starting a reviewer' || fail "an ambiguous request was delivered as a new request"
  [ "$(grep -c 'matches several or unproven review jobs' "$c/main/state/.wake-queue")" = 1 ] || fail "the ambiguity did not wake main once"
  rc=0; out=$(claim "$c" "$key" manual1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "claim did not refuse an ambiguous request"
  assert_contains "$out" "--resolve" "claim names how to resolve"
  rc=0; out=$(claim "$c" "$key" stranger --resolve 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "--resolve accepted a job that was never a candidate"
  claim "$c" "$key" manual1 --resolve > /dev/null || fail "the owner could not resolve the ambiguity"
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" claim_task)" = manual1 ] || fail "the owner's choice was not taken"
  pass "a manual start after delivery becomes the one reviewer, and an unproven match waits for its owner"
}

# Failure row 4: an interruption inside the claim or inside the launch, then a
# restart, reconciles the actual reviewer, never starts another on timeout
# alone, and has a supported repair.
test_restart_between_claim_launch_receipt() {
  local c key now out rc pid
  c=$(make_case restart-claim)
  spawn_cleanup rqr-two
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  # Inside the claim: the old version could leave a claim directory with no holder.
  mkdir -p "$c/rv/state/review-claims/$key"
  scan "$c" || fail "scan failed"
  assert_contains "$(field "$(rec_of "$c" "$key")" missing_proof)" "incomplete" "the incomplete claim is named"
  rc=0; out=$(claim "$c" "$key" rq1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && assert_contains "$out" "repair" "an incomplete claim points at repair"
  repair "$c" "$key" --release > /dev/null || fail "repair could not release the incomplete claim"
  claim "$c" "$key" rq1 > /dev/null || fail "claim after repair failed"
  # Inside the launch: the spawn stopped after its admission, before any record.
  receipt "$c" rq1 "$HEAD_A" "$key" 999999
  now=$(date +%s)
  for step in 100 8000 16000 24000; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + step)) || fail "scan failed"
  done
  [ "$(field "$(rec_of "$c" "$key")" phase)" = picked-up ] || fail "the stopped launch was not reconciled as picked up"
  assert_contains "$(field "$(rec_of "$c" "$key")" missing_proof)" "stopped before the job started" "the stopped launch is named"
  [ "$(field "$c/rv/state/review-claims/$key/claim" task)" = rq1 ] || fail "a timeout changed the claim"
  [ -z "$(find "$c/rv/state" -maxdepth 1 -name '*.meta')" ] || fail "a timeout started a reviewer"
  [ "$(grep -c "request $key .* has been picked-up" "$c/main/state/.wake-queue")" = 1 ] || fail "the stall was not escalated exactly once"
  # A launch still in progress blocks any other start.
  perl -e '$0 = "fm-spawn.sh rq1"; sleep 60' &
  pid=$!
  receipt "$c" rq1 "$HEAD_A" "$key" "$pid" "$(( $(date +%s) + 5 ))"
  out=$(spawn_review "$c" rqr-two "Review of: $PR7") && fail "a second reviewer started while a launch was in progress: $out"
  rc=0; out=$(repair "$c" "$key" --release 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && assert_contains "$out" "launching" "repair refuses while the launch is in progress"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  # Launched, then stopped before main saw it: the actual reviewer is found.
  fm_write_meta "$c/rv/state/rq1.meta" "window=sess:fm-rq1" "kind=ship" "review_of=$PR7"
  live_job "$c" rq1
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = reviewer-started ] || fail "the launched reviewer was not reconciled"
  [ "$(field "$(rec_of "$c" "$key")" claim_task)" = rq1 ] || fail "the reconciled reviewer is not the claim holder"
  pass "an interruption inside claim or launch finds the actual reviewer, never starts another, and repair needs proof"
}

# Failure row 5: no pickup or stale progress gets bounded recovery, then one
# escalation per stall to the owing mate; a valid capacity wait is reported
# apart and a stale one is not; unrelated work continues.
test_no_pickup_or_stale_escalates_once() {
  local c key now k2 n
  c=$(make_case stall)
  ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  now=$(date +%s)
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW="$now" || fail "scan failed"
  for key in $(records "$c"); do [ "$(field "$key" pr_number)" = 7 ] && break; done
  k2=$(basename "$(for r in $(records "$c"); do [ "$r" = "$key" ] || echo "$r"; done)")
  key=$(basename "$key")
  claim "$c" "$k2" rq9 > /dev/null || fail "claim of the other request failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 1000)) || fail "scan failed"
  ! bodies "$c" rv | grep -qF "Reminder: review request $key" || fail "a reminder came before the grace"
  # The reminder's first send fails and is retried.
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 1900)) FM_REVIEW_REQUEST_SEND="$(failing_send "$c")" || fail "scan failed"
  ! bodies "$c" rv | grep -qF "Reminder: review request $key" || fail "the failed reminder reached the inbox"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 2000)) || fail "scan failed"
  assert_contains "$(bodies "$c" rv)" "Reminder: review request $key" "the reminder is retried after a failed send"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 3700)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9000)) || fail "scan failed"
  [ "$(grep -c "request $key .* has been requested" "$c/main/state/.wake-queue")" = 1 ] || fail "no pickup was not escalated exactly once"
  n=$(bodies "$c" rv | grep -c "Reminder: review request $key")
  [ "$n" = 1 ] || fail "the reminder was sent $n times"
  assert_contains "$(bodies "$c" rv)" "Review request $key has been requested with no progress" "the owing mate hears of the escalation"
  [ "$(field "$(rec_of "$c" "$k2")" phase)" = picked-up ] || fail "the unrelated request did not progress"
  # A capacity wait for another pull request does not count.
  mkdir -p "$c/main/state/review-turns/waits" "$c/rv/data/rq9"
  printf 'Review request: %s\n' "$k2" > "$c/rv/data/rq9/brief.md"
  printf 'home=%s\ntask=rq9\nreview_of=https://github.com/acme/app/pull/99\ndeferred_at=%s\n' "$c/rv" "$((now + 9000))" > "$c/main/state/review-turns/waits/abc--rq9"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9100)) || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$k2")" phase)" = picked-up ] || fail "a capacity wait for another pull request was counted"
  # A valid, unexpired one does, and is reported once as a capacity wait.
  printf 'home=%s\ntask=rq9\nreview_of=https://github.com/acme/app/pull/9\ndeferred_at=%s\n' "$c/rv" "$((now + 9000))" > "$c/main/state/review-turns/waits/abc--rq9"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9200)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 30000)) || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$k2")" phase)" = waiting-capacity ] || fail "the capacity wait was not seen"
  [ "$(grep -c "request $k2 .* waiting for machine capacity" "$c/main/state/.wake-queue")" = 1 ] || fail "the capacity wait was not reported once"
  [ "$(grep -c "request $k2 .* has been" "$c/main/state/.wake-queue")" = 0 ] || fail "a capacity wait was reported as a stall"
  # An expired wait no longer counts.
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9000 + 90000)) || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$k2")" phase)" = picked-up ] || fail "an expired capacity wait was still counted"
  pass "no pickup or stale progress escalates once per stall, and only a valid capacity wait is reported apart"
}

# Failure row 6, later parts: a draft, a hold or a new head between claim and
# start stops the start with no scan in between, and a stale result cannot
# clear a newer head.
test_withdraw_at_claim_start_result() {
  local c key out rc newkey
  c=$(make_case withdraw-claim)
  spawn_cleanup rqw1
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  rc=0; out=$(claim "$c" "$key" rqw1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a claim went through for a replaced head"
  pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
  hold_task "$c" t1
  rc=0; out=$(claim "$c" "$key" rqw1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && assert_contains "$out" "held" "a claim on a held task is refused"
  rm -f "$c/ui/state/holds.json"
  claim "$c" "$key" rqw1 > /dev/null || fail "claim failed"
  # The pull request goes back to draft; the start comes before any scan.
  pr_json OPEN true "$HEAD_A" > "$c/forge/pr-7.json"
  out=$(spawn_review "$c" rqw1 "Review of: $PR7
Review request: $key") && fail "a reviewer started for a pull request back in draft: $out"
  assert_contains "$out" "draft" "spawn names the draft"
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = withdrawn ] || fail "the draft did not withdraw the request"
  assert_contains "$(bodies "$c" rv)" "Review request $key is withdrawn" "the reviewing mate is told to stop"
  # A result on the old head cannot clear the new head.
  mark "$c" "$HEAD_A" success
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  for newkey in $(records "$c"); do [ "$(field "$newkey" head)" = "$HEAD_B" ] && break; done
  [ "$(field "$newkey" phase)" = requested ] || fail "the old head's mark cleared the new head"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = withdrawn ] || fail "the old request came back"
  ! bodies "$c" ui | grep -qF ': marked' || fail "a stale result was sent as a verdict"
  pass "a draft, hold or new head stops claim and start with no scan between, and a stale result never clears a new head"
}

# Failure row 7: the requesting mate offline through every bounded attempt at
# the verdict still gets it when it comes back, without another review; a
# guard that changes after the verdict is told to both mates.
test_verdict_when_requester_offline_and_guard_fails() {
  local c key out i
  c=$(make_case verdict-offline)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqv1 > /dev/null || fail "claim failed"
  receipt "$c" rqv1 "$HEAD_A" "$key" 999999
  fm_write_meta "$c/rv/state/rqv1.meta" "window=sess:fm-rqv1" "kind=ship" "review_of=$PR7"
  live_job "$c" rqv1
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = reviewer-started ] || fail "the reviewer was not seen started"
  mark "$c" "$HEAD_A" success
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"FAILURE"' > "$c/forge/pr-7.json"
  # shellcheck disable=SC2016 # the stand-in's own arguments, expanded when it runs
  printf '#!/usr/bin/env bash\n[ "$1" != ui ] || exit 1\nexec "%s" "$@"\n' "$ROOT/bin/fm-send.sh" > "$c/offline-send"
  chmod +x "$c/offline-send"
  for i in 1 2 3 4 5; do
    scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$c/offline-send" || fail "scan failed"
  done
  [ "$(field "$(rec_of "$c" "$key")" phase)" = marked ] || fail "the mark did not make the request marked"
  [ -z "$(notice "$c" ui marked)" ] || fail "an offline mate received the verdict"
  grep -q "the requester_marked notice was not delivered" "$c/main/state/.wake-queue" || fail "the long outage was not reported"
  scan "$c" || fail "scan failed"
  out=$(notice "$c" ui marked)
  assert_contains "$out" "Result: https://example.invalid/review/run-1" "the verdict points at the reviewing mate's result"
  assert_contains "$out" "Guard review-guard at the verdict: red" "the failing guard is shown separately"
  assert_contains "$out" "Owner of the next action: ui" "the requesting mate owes the next action"
  [ "$(field "$c/rv/state/review-claims/$key/claim" task)" = rqv1 ] && [ "$(find "$c/rv/state" -maxdepth 1 -name '*.meta' | wc -l | tr -d ' ')" = 1 ] \
    || fail "recovering the verdict started another review"
  out=$(show "$c" "$key")
  assert_contains "$out" "guard_state: red" "show keeps the outstanding guard visible"
  assert_contains "$out" "next action: rerun the review-guard check" "show names the guard rerun"
  scan "$c" || fail "scan failed"
  [ "$(bodies "$c" ui | grep -c ": marked$")" = 1 ] || fail "the verdict was sent more than once"
  # The guard reruns green later: both mates hear of it.
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"SUCCESS"' > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  assert_contains "$(bodies "$c" ui)" "the review-guard check is now green" "the requesting mate hears the guard change"
  assert_contains "$(bodies "$c" rv)" "the review-guard check is now green" "the reviewing mate hears the guard change"
  # Changes needed is a failing mark from the same login.
  c=$(make_case verdict-changes)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqv2 > /dev/null || fail "claim failed"
  mark "$c" "$HEAD_A" failure
  scan "$c" || fail "scan failed"
  [ "$(field "$(rec_of "$c" "$key")" phase)" = changes-needed ] || fail "a failing mark did not mean changes needed"
  assert_contains "$(notice "$c" ui changes-needed)" "fix the review findings" "the requesting mate is told what it owes"
  pass "a verdict outlasts a long outage of the requesting mate, and a later guard change reaches both mates"
}

# Failure row 8, proof part: a forged mark, a mark on another head, statuses
# that conflict at one time, a record set to marked by hand, or a builder line
# saying it was reviewed never clears, and show presents only current proof.
test_forged_evidence_never_clears() {
  local c key rec out
  c=$(make_case forged-clear)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  rec=$(rec_of "$c" "$key")
  mark "$c" "$HEAD_A" success someone-else
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a mark from another login cleared the review"
  rm -f "$c/forge/statuses-$HEAD_A.json"
  mark "$c" "$HEAD_B" success
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a mark on another head cleared the review"
  # A newer failure and an older success at the same time: the forge lists the
  # newer one first.
  printf '[{"context":"acme/review","state":"failure","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z","target_url":"https://example.invalid/review/run-2"},{"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z","target_url":"https://example.invalid/review/run-1"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = changes-needed ] || fail "an older success beat a newer failure at the same time: $(field "$rec" phase)"
  rm -f "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] && [ -z "$(field "$rec" verdict)" ] || fail "a verdict survived a pass with no proof"
  # Set to marked by hand: show does not present it, and the next pass undoes it.
  sed -i.bak 's/^phase=.*/phase=marked/' "$rec"
  printf 'verdict=marked\n' >> "$rec"
  out=$(show "$c" "$key")
  ! printf '%s\n' "$out" | grep -qE 'phase: marked|verdict: marked' || fail "show presented a hand-written verdict: $out"
  assert_contains "$out" "phase: unproven" "show says the hand-written phase is unproven"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a hand-edited record kept its marked phase"
  ! show "$c" "$key" | grep -qE 'phase: marked|verdict: marked' || fail "show presented a verdict after the pass"
  printf 'done [at=1500]: PR %s reviewed and approved\n' "$PR7" >> "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" != marked ] || fail "builder text counted as a review"
  ! bodies "$c" ui | grep -qF ': marked' || fail "forged evidence sent a verdict"
  # A real mark, then a pass whose forge read fails: show presents no verdict.
  c=$(make_case stale-proof)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  assert_contains "$(show "$c" "$key")" "phase: marked" "show presents the current mark"
  : > "$c/forge/fail-statuses"
  scan "$c" || fail "scan failed"
  out=$(show "$c" "$key")
  ! printf '%s\n' "$out" | grep -qE 'phase: marked' || fail "show presented a verdict after a failed read: $out"
  assert_contains "$out" "phase: unproven" "show says the verdict is unproven after a failed read"
  assert_contains "$out" "commit statuses on the head could not be read" "show names the proof it could not read"
  rm -f "$c/forge/fail-statuses"
  scan "$c" || fail "scan failed"
  assert_contains "$(show "$c" "$key")" "phase: marked" "show presents the mark again once it is read"
  pass "forged, misplaced, conflicting or hand-written evidence never clears a review, and show presents only current proof"
}

# Both mates get the same head, owner, times and next action for each phase,
# and show prints the same view.
test_shared_view_same_for_both() {
  local c key a b out
  c=$(make_case shared-view)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqs1 > /dev/null || fail "claim failed"
  scan "$c" || fail "scan failed"
  a=$(notice "$c" ui picked-up)
  a="Review request ${a#*Review request }"
  b=$(notice "$c" rv picked-up)
  b="Review request ${b#*Review request }"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "the two mates got different views"$'\n'"$a"$'\n----\n'"$b"
  assert_contains "$a" "Head: $HEAD_A" "the view names the head"
  assert_contains "$a" "Owner of the next action: rv" "the view names the owner"
  assert_contains "$a" "Picked up: " "the view carries the times"
  assert_contains "$a" "Next action: start the claimed reviewer" "the view names the next action"
  out=$(show "$c" "$key")
  assert_contains "$out" "owner: rv" "show names the same owner"
  assert_contains "$out" "next action: start the claimed reviewer" "show names the same next action"
  pass "both mates and show carry the same head, owner, times and next action"
}

# With config/review-route removed, leftover claim and launch records refuse
# no ordinary reviewer; turned on again, a live claim still holds.
test_route_removed_refuses_nothing() {
  local c key out
  c=$(make_case route-off)
  spawn_cleanup rqo-one rqo-two rqo-three rqo-four rqo-five rqo-six
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqo-one > /dev/null || fail "claim failed"
  mv "$c/main/config/review-route" "$c/main/config/review-route.off"
  out=$(spawn_review "$c" rqo-two "Review of: $PR7") || fail "an ordinary reviewer was refused with the route off: $out"
  out=$(spawn_review "$c" rqo-three "Review of: $PR7
Review request: $key") || fail "a reviewer naming an old request was refused with the route off: $out"
  out=$(spawn_review "$c" rqo-five "Review of: $PR7
Review request: $key
Review request: 0123456789abcdef") || fail "a reviewer naming several old requests was refused with the route off: $out"
  [ ! -d "$c/rv/state/review-launches" ] || [ -z "$(find "$c/rv/state/review-launches" -type f \( -name 'rqo-t*' -o -name 'rqo-five*' \))" ] \
    || fail "the gate wrote launch records with the route off"
  mv "$c/main/config/review-route.off" "$c/main/config/review-route"
  out=$(spawn_review "$c" rqo-four "Review of: $PR7") && fail "turned on again, a second reviewer started beside the claim: $out"
  [ "$(field "$c/rv/state/review-claims/$key/claim" task)" = rqo-one ] || fail "turning the route off and on lost the claim"
  out=$(spawn_review "$c" rqo-six "Review of: $PR7
Review request: $key
Review request: 0123456789abcdef") && fail "turned on again, a brief naming two requests started: $out"
  assert_contains "$out" "more than one review request" "spawn names the extra request"
  # In a home with no records at all, an ordinary start is untouched.
  c=$(make_case route-off-clean)
  spawn_cleanup rqo-clean
  spawn_world "$c"
  rm -f "$c/main/config/review-route"
  out=$(spawn_review "$c" rqo-clean "Review of: $PR7") || fail "an ordinary reviewer was refused in a clean home: $out"
  pass "with no route the gate refuses nothing, and a claim made before still holds when it is turned on again"
}

# Ruling 41925 R0: one route per repository. A configuration that names two
# routes for one repository, or that cannot be read (unreadable, a directory,
# a pipe that would block a read), is refused whole: it makes and delivers
# nothing, takes no claims and no keyed start, ends every open request as
# route changed with both mates told, and keeps every record.
test_route_config_refused() {
  local c key rec out variant
  for variant in two-routes unreadable directory pipe; do
    c=$(make_case "route-refused-$variant")
    scan "$c" || fail "scan failed"
    key=$(key_of "$c")
    rec=$(rec_of "$c" "$key")
    case "$variant" in
      two-routes)
        printf 'deliver on\nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\nroute requester=ui reviewer=rv2 repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
          > "$c/main/config/review-route" ;;
      unreadable) chmod 000 "$c/main/config/review-route" ;;
      directory) rm -f "$c/main/config/review-route"; mkdir "$c/main/config/review-route" ;;
      pipe) rm -f "$c/main/config/review-route"; mkfifo "$c/main/config/review-route" ;;
    esac
    ready_task "$c" t2 https://github.com/acme/app/pull/9 "$HEAD_B"
    pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
    scan "$c" || fail "$variant: scan failed"
    [ "$(field "$rec" phase)" = withdrawn ] && [ "$(field "$rec" ended)" = route-changed ] \
      || fail "$variant: a refused configuration left the request open: $(field "$rec" phase)"
    assert_contains "$(field "$rec" withdrawn_reason)" "route configuration is refused" "$variant: the end names the refusal"
    assert_contains "$(bodies "$c" rv)" "is withdrawn: route changed" "$variant: the reviewing mate is told"
    assert_contains "$(bodies "$c" ui)" "is withdrawn: route changed" "$variant: the requesting mate is told"
    [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "$variant: a refused configuration made a request"
    grep -q 'config/review-route is refused' "$c/main/state/.wake-queue" || fail "$variant: the refusal was not reported"
    out=$(claim "$c" "$key" rqr-one 2>&1) && fail "$variant: a refused configuration took a claim: $out"
    assert_contains "$out" "refused" "$variant: the claim names the refusal"
    assert_contains "$(show "$c" "$key")" "phase: route changed" "$variant: show says the request ended as route changed"
    [ -f "$rec" ] || fail "$variant: the record was not kept"
    [ "$variant" != unreadable ] || chmod 600 "$c/main/config/review-route"
  done
  pass "a configuration with two routes for one repository, or one that cannot be read, is refused whole and ends open requests as route changed"
}

# Register one more local reviewing mate, rv2.
add_rv2() {  # <case>
  local c=$1
  mkdir -p "$c/rv2/state"
  printf -- '- rv2 - second review mate (home: %s; scope: phone reviews; projects: app; added 2026-12-01)\n' "$c/rv2" >> "$c/main/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/main" > "$c/rv2/.fm-secondmate-parent"
  fm_write_secondmate_meta "$c/main/state/rv2.meta" "$c/rv2" "sess:fm-rv2"
  printf '@%s|0|fm-rv2\n' "$(printf 'fm-rv2' | cksum | cut -d' ' -f1)" >> "$c/forge/windows"
}

route_line() {  # <reviewer> <login> [<review>]
  printf 'route requester=ui reviewer=%s repo=github.com/acme/app review=%s guard=review-guard login=%s\n' "$1" "${3:-acme/review}" "$2"
}

# Ruling 41925 R0: each request keeps the route it was made for. At dispatch,
# claim, start and result the saved route must be the current one; a changed
# route, a removed route line or a removed file ends it as route changed,
# nothing is sent or started on the old route, and a healthy pass opens it on
# the current route.
test_route_change_ends_request() {
  local c key rec out
  # Changed reviewer before dispatch: the old reviewer is never sent the request.
  c=$(make_case route-changed-dispatch)
  add_rv2 "$c"
  { printf 'deliver off\n'; route_line rv review-bot; } > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  rec=$(rec_of "$c" "$key")
  { printf 'deliver on\n'; route_line rv2 review-bot; } > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ "$(inbox_count "$c")" = 0 ] || fail "the request went to the old reviewer after its route changed"
  assert_contains "$(field "$rec" route)" "ui rv2 github.com/acme/app" "the request saves its route"
  assert_contains "$(bodies "$c" rv2)" "Review request $key: requested" "the request goes to the current route's reviewer"
  [ "$(field "$rec" reviewer)" = rv2 ] && [ "$(field "$rec" occurrence)" = 2 ] || fail "the request was not opened on the current route"
  grep -q 'route changed' "$rec.log" || fail "the old occurrence did not end as route changed"

  # Changed login after delivery and a claim: both mates are told, and the old claim starts nothing.
  c=$(make_case route-changed-claimed)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  rec=$(rec_of "$c" "$key")
  claim "$c" "$key" rqc-one > /dev/null || fail "claim failed"
  { printf 'deliver on\n'; route_line rv other-bot; } > "$c/main/config/review-route"
  out=$(claim "$c" "$key" rqc-one 2>&1) && fail "a claim held on a changed route: $out"
  assert_contains "$out" "route changed" "the claim names the route change"
  assert_contains "$(show "$c" "$key")" "phase: route changed" "show says route changed before any pass"
  scan "$c" || fail "scan failed"
  assert_contains "$(bodies "$c" rv)" "is withdrawn: route changed" "the reviewing mate hears the route change"
  assert_contains "$(bodies "$c" ui)" "is withdrawn: route changed" "the requesting mate hears the route change"
  [ "$(field "$rec" login)" = other-bot ] || fail "the next pass did not open the request on the current route"

  # The repository's route line removed: the request ends.
  c=$(make_case route-line-removed)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  { printf 'deliver on\n'; printf 'route requester=ui reviewer=rv repo=github.com/acme/other review=acme/review guard=review-guard login=review-bot\n'; } \
    > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = withdrawn ] && [ "$(field "$rec" ended)" = route-changed ] || fail "a request whose route was removed stayed open"
  assert_contains "$(field "$rec" withdrawn_reason)" "no longer routes github.com/acme/app" "the end names the removed route"

  # The file removed: show says route changed, and nothing is claimed.
  c=$(make_case route-file-removed)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  rm -f "$c/main/config/review-route"
  assert_contains "$(show "$c" "$key")" "route configuration was removed" "show says the route file was removed"
  out=$(claim "$c" "$key" rqc-two 2>&1) && fail "a claim was taken with the route file removed: $out"

  # A verdict on a changed route goes nowhere on the old route.
  c=$(make_case route-changed-result)
  add_rv2 "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqc-three > /dev/null || fail "claim failed"
  scan "$c" || fail "scan failed"
  mark "$c" "$HEAD_A" success
  { printf 'deliver on\n'; route_line rv2 review-bot; } > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  ! bodies "$c" rv | grep -qF "$key: marked" || fail "the verdict went to the old reviewer"
  pass "a changed, removed or missing route ends the request as route changed, and nothing is sent or started on the old route"
}

# Ruling 41925 R0: the spawn gate looks up claims by repository, pull request,
# full head and review kind, never by route, so a start by pull request alone
# is refused whenever another job's claim covers that head; a refused
# configuration refuses a keyed start, while a review by hand still starts.
test_url_start_checks_every_claim() {
  local c key out
  c=$(make_case url-claims)
  spawn_cleanup rqu-one rqu-two rqu-three rqu-four
  spawn_world "$c"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqu-one > /dev/null || fail "claim failed"
  # The route's review kind changes, so the route's key no longer names the claim.
  { printf 'deliver on\n'; route_line rv review-bot acme/review2; } > "$c/main/config/review-route"
  out=$(spawn_review "$c" rqu-two "Review of: $PR7") && fail "a start by pull request alone began beside another route's claim: $out"
  assert_contains "$out" "already claimed here by rqu-one" "the start names the claim"
  # Refused configuration: the claim still refuses a second reviewer, a keyed start is refused,
  # and a review by hand of another pull request starts.
  { printf 'deliver on\n'; route_line rv review-bot; route_line rv2 review-bot; } > "$c/main/config/review-route"
  out=$(spawn_review "$c" rqu-three "Review of: $PR7") && fail "a refused configuration let a second reviewer start: $out"
  out=$(spawn_review "$c" rqu-one "Review of: $PR7
Review request: $key") && fail "a refused configuration let a keyed start begin: $out"
  assert_contains "$out" "refused" "the keyed start names the refusal"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-9.json"
  out=$(spawn_review "$c" rqu-four "Review of: https://github.com/acme/app/pull/9") || fail "a review by hand was refused: $out"
  [ "$(find "$c/rv/state" -maxdepth 1 -name 'rqu-*.meta' | wc -l | tr -d ' ')" = 1 ] || fail "more than the review by hand started"
  pass "a start by pull request alone is refused by any claim on its head, and a refused configuration starts no keyed reviewer"
}

# Ruling 41925 R1: a review is owed while the required guard has not passed on
# the current head and no current mark is there, whatever the reason; only a
# guard pass or a current mark ends the need. A guard or required-checks read
# that is missing, raised or blocked to its timeout leaves the need unknown:
# the open request stays open, nothing is cleared, the gap is reported once
# and the next poll reads again. A mark on an older head is ignored.
test_review_owed_until_guard_passes() {
  local c variant rec
  for variant in absent failed cancelled errored pending; do
    c=$(make_case "owed-$variant")
    case "$variant" in
      absent)
        printf '{"state":"OPEN","isDraft":false,"headRefOid":"%s","headRefName":"%s","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"}]}\n' \
          "$HEAD_A" "$BRANCH" > "$c/forge/pr-7.json" ;;
      failed) pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"FAILURE"' > "$c/forge/pr-7.json" ;;
      cancelled) pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"CANCELLED"' > "$c/forge/pr-7.json" ;;
      errored)
        printf '{"state":"OPEN","isDraft":false,"headRefOid":"%s","headRefName":"%s","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"},{"__typename":"StatusContext","context":"review-guard","state":"ERROR"}]}\n' \
          "$HEAD_A" "$BRANCH" > "$c/forge/pr-7.json" ;;
      pending) ;;
    esac
    scan "$c" || fail "$variant: scan failed"
    [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "$variant: a guard that has not passed made no request"
  done

  # A guard pass ends the need.
  c=$(make_case owed-then-pass)
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"SUCCESS"' > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = withdrawn ] || fail "a guard pass did not end the need"

  # Unknown need: the guard read raised, the required checks missing, the
  # required checks or the pull request blocked to their timeout.
  for variant in guard-raised required-missing required-blocked pr-blocked; do
    c=$(make_case "unknown-$variant")
    scan "$c" || fail "$variant: scan failed"
    rec=$(records "$c")
    case "$variant" in
      guard-raised)
        printf '{"state":"OPEN","isDraft":false,"headRefOid":"%s","headRefName":"%s","baseRefName":"main","statusCheckRollup":"unreadable"}\n' \
          "$HEAD_A" "$BRANCH" > "$c/forge/pr-7.json" ;;
      required-missing) : > "$c/forge/fail-branch" ;;
      required-blocked) : > "$c/forge/slow-branch" ;;
      pr-blocked) : > "$c/forge/slow-7" ;;
    esac
    scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=2 || fail "$variant: scan failed"
    scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=2 || fail "$variant: scan failed"
    [ "$(field "$rec" phase)" = requested ] || fail "$variant: an unknown need changed the request: $(field "$rec" phase)"
    [ -n "$(field "$rec" missing_proof)" ] || fail "$variant: the gap was not recorded"
    [ "$(grep -c 'could not check task t1' "$c/main/state/.wake-queue")" = 1 ] || fail "$variant: the gap was not reported exactly once"
    rm -f "$c/forge/fail-branch" "$c/forge/slow-branch" "$c/forge/slow-7"
    pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
    scan "$c" || fail "$variant: scan failed"
    [ "$(field "$rec" phase)" = requested ] && [ -z "$(field "$rec" missing_proof)" ] || fail "$variant: the next poll did not read again"
  done

  # A mark on an older head is ignored.
  c=$(make_case older-head-mark)
  mark "$c" "$HEAD_A" success
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  rec=$(records "$c")
  [ "$(field "$rec" head)" = "$HEAD_B" ] && [ "$(field "$rec" phase)" = requested ] || fail "a mark on an older head ended the need"
  pass "a review is owed until the guard passes or a current mark lands, and an unreadable guard or required-checks read leaves the request open"
}

# Ruling 41925 R4: each pass has a stated budget, and finding newly ready
# builds keeps at least half of it with its own cursor, so open requests that
# would fill every pass never starve discovery. Each side's cursor moves on
# whether a check passes, fails, blocks to its timeout or raises; a task that
# is gone is skipped, a stale cursor resumes at the next task that exists, and
# each failure is reported once.
test_discovery_keeps_its_share() {
  local c i head n rec out
  c=$(make_case share)
  for i in 2 3 4; do
    head=$(printf '%040d' "$i")
    ready_task "$c" "t$i" "https://github.com/acme/app/pull/1$i" "$head"
    pr_json OPEN false "$head" > "$c/forge/pr-1$i.json"
  done
  for i in 1 2 3; do
    [ "$(records "$c" | wc -l | tr -d ' ')" = 4 ] && break
    scan "$c" FM_CHECK_TIMEOUT=60 FM_REVIEW_REQUEST_SCAN_BUDGET=50 || fail "scan failed"
  done
  [ "$(records "$c" | wc -l | tr -d ' ')" = 4 ] || fail "the four open requests were not made"
  # Every open request's lookup now blocks to its timeout, enough to fill the pass.
  : > "$c/forge/slow-7"
  for i in 2 3 4; do : > "$c/forge/slow-1$i"; done
  head=$(printf '%040d' 9)
  ready_task "$c" t9 https://github.com/acme/app/pull/19 "$head"
  pr_json OPEN false "$head" > "$c/forge/pr-19.json"
  scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=3 FM_REVIEW_REQUEST_SCAN_BUDGET=8 || fail "scan failed"
  n=$(records "$c" | while read -r rec; do field "$rec" pr_number; done | grep -c '^19$' || true)
  [ "$n" = 1 ] || fail "open requests filling the pass starved the newly ready build"
  [ -s "$c/main/state/review-requests/.cursor-open" ] || fail "the open side kept no cursor"
  out=$(cat "$c/main/state/review-requests/.cursor-open")
  scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=3 FM_REVIEW_REQUEST_SCAN_BUDGET=8 || fail "scan failed"
  [ "$(cat "$c/main/state/review-requests/.cursor-open")" != "$out" ] || fail "the open side's cursor did not move past a check that blocked"

  # A check that raises: reported once, and the cursor moves past it.
  c=$(make_case share-raise)
  ready_task "$c" t2 https://github.com/acme/app/pull/12 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-12.json"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_RAISE_TASK=t1 || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_RAISE_TASK=t1 || fail "scan failed"
  [ "$(grep -c 'checking task t1 of ui stopped with exit 3' "$c/main/state/.wake-queue")" = 1 ] || fail "a raised check was not reported exactly once"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] || fail "a raised check stopped the other task"

  # A stale cursor names a task that is gone: the pass resumes at the next task that exists.
  c=$(make_case share-stale)
  printf 'deliver off\nroute requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n' \
    > "$c/main/config/review-route"
  ready_task "$c" t2 https://github.com/acme/app/pull/12 "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-12.json"
  printf '1 ui t15\n' > "$c/main/state/review-requests/.cursor-new" 2>/dev/null || { mkdir -p "$c/main/state/review-requests"; printf '1 ui t15\n' > "$c/main/state/review-requests/.cursor-new"; }
  : > "$c/forge/gh.log"
  scan "$c" || fail "scan failed"
  [ "$(grep '^pr view' "$c/forge/gh.log" | head -1)" = "pr view https://github.com/acme/app/pull/12 --json state,isDraft,headRefOid,headRefName,baseRefName,statusCheckRollup" ] \
    || fail "a stale cursor did not resume at the next task that exists: $(grep '^pr view' "$c/forge/gh.log" | head -1)"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "a stale cursor lost a task"
  pass "discovery keeps at least half of every pass with its own cursor, and each cursor moves on past a failed, blocked or raised check"
}

# Ruling 41925 R5: show takes the state, head and result link from one mark
# record, the newest mark on the current head in the forge's order, chosen by
# its identity and never by its state. A newer mark with the same state shows
# its own link; a mark with no link shows the link missing, never an older
# one; a mark read that blocks or raises, or no mark on the head, shows no
# verdict.
test_show_takes_one_mark_record() {
  local c key out variant
  c=$(make_case one-mark)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  mark "$c" "$HEAD_A" success
  scan "$c" || fail "scan failed"
  assert_contains "$(show "$c" "$key")" "result: https://example.invalid/review/run-1" "show links the mark's own result"
  # A newer success with its own link.
  printf '[{"id":2,"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-03T00:00:00Z","target_url":"https://example.invalid/review/run-2"},{"id":1,"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z","target_url":"https://example.invalid/review/run-1"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  out=$(show "$c" "$key")
  assert_contains "$out" "result: https://example.invalid/review/run-2" "show links the newest mark with the same state"
  ! printf '%s\n' "$out" | grep -qF "run-1" || fail "show kept an older mark's link: $out"
  # A newer success with no link: the link is missing, never the older one.
  printf '[{"id":3,"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-04T00:00:00Z"},{"id":2,"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-03T00:00:00Z","target_url":"https://example.invalid/review/run-2"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  out=$(show "$c" "$key")
  assert_contains "$out" "phase: marked" "a mark with no link still shows its state"
  assert_contains "$out" "result: link missing" "show says the newest mark has no link"
  ! printf '%s\n' "$out" | grep -qF "run-2" || fail "show fell back to an older mark's link: $out"
  # A newer mark from another login with the same context is not the mark.
  printf '[{"id":4,"context":"acme/review","state":"success","creator":{"login":"someone-else"},"target_url":"https://example.invalid/review/forged"},{"id":2,"context":"acme/review","state":"success","creator":{"login":"review-bot"},"target_url":"https://example.invalid/review/run-2"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  out=$(show "$c" "$key")
  assert_contains "$out" "result: https://example.invalid/review/run-2" "show takes the route's own mark"
  ! printf '%s\n' "$out" | grep -qF "forged" || fail "show took another login's mark: $out"
  # Reads that block or raise, and a mark missing from the head: no verdict.
  for variant in blocked raised missing; do
    case "$variant" in
      blocked) : > "$c/forge/slow-statuses" ;;
      raised) printf '{"message":"not a list"}\n' > "$c/forge/statuses-$HEAD_A.json" ;;
      missing) printf '[]\n' > "$c/forge/statuses-$HEAD_A.json" ;;
    esac
    scan "$c" FM_REVIEW_REQUEST_TASK_BUDGET=2 || fail "$variant: scan failed"
    out=$(show "$c" "$key")
    ! printf '%s\n' "$out" | grep -qE 'phase: (marked|changes-needed)|result: ' || fail "$variant: show presented a verdict: $out"
    rm -f "$c/forge/slow-statuses"
    mark "$c" "$HEAD_A" success
    scan "$c" || fail "$variant: scan failed"
  done
  pass "show takes state and result link from one current mark record, and shows no verdict without one"
}

fm_test_run \
  test_watcher_sweep_runs_the_scan \
  test_ready_sweep_creates_one_request \
  test_lost_wake_or_buried_request \
  test_lost_receipt_concurrent_restart \
  test_withdrawn_before_dispatch \
  test_withdrawal_notice_retried \
  test_missing_or_forged_evidence_readiness \
  test_delivery_off_keeps_records \
  test_invalid_route_reported_once \
  test_scan_budget_and_isolation \
  test_claim_once_then_start \
  test_manual_review_adopted \
  test_restart_between_claim_launch_receipt \
  test_no_pickup_or_stale_escalates_once \
  test_withdraw_at_claim_start_result \
  test_verdict_when_requester_offline_and_guard_fails \
  test_forged_evidence_never_clears \
  test_shared_view_same_for_both \
  test_route_removed_refuses_nothing \
  test_route_config_refused \
  test_route_change_ends_request \
  test_url_start_checks_every_claim \
  test_review_owed_until_guard_passes \
  test_discovery_keeps_its_share \
  test_show_takes_one_mark_record
