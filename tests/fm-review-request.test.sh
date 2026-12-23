#!/usr/bin/env bash
# fm-review-request: main finds or creates one durable review request when a
# requesting mate's pull request is ready for a required review, and delivers
# it to the reviewing mate when its route says so.
#
# Every case builds disposable homes (main, a requesting mate, a reviewing
# mate) with synthetic tasks and a fake forge served from files. Delivery runs
# through the real bin/fm-send.sh into the reviewing mate's durable inbox, with
# a stubbed terminal, unless a case swaps in a send that fails on purpose.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RR="$ROOT/bin/fm-review-request.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-request)
HEAD_A=1111111111111111111111111111111111111111
HEAD_B=2222222222222222222222222222222222222222
PR7=https://github.com/acme/app/pull/7

make_fakebin() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FAKE_FORGE/gh.log"
last=
for a in "$@"; do case "$a" in -*) ;; *) last=$a ;; esac; done
case "${1:-} ${2:-}" in
  "pr view")
    n=${3##*/}
    [ ! -e "$FAKE_FORGE/fail-pr" ] && [ -f "$FAKE_FORGE/pr-$n.json" ] || exit 1
    cat "$FAKE_FORGE/pr-$n.json"; exit 0 ;;
esac
[ "${1:-}" = api ] || exit 1
case "$last" in
  repos/*/rules/branches/*) [ ! -e "$FAKE_FORGE/fail-branch" ] || exit 1; cat "$FAKE_FORGE/rules.json" 2>/dev/null || echo '[]' ;;
  repos/*/branches/*) [ ! -e "$FAKE_FORGE/fail-branch" ] || exit 1; cat "$FAKE_FORGE/branch.json" ;;
  repos/*/commits/*/statuses)
    [ ! -e "$FAKE_FORGE/fail-statuses" ] || exit 1
    sha=${last#repos/*/commits/}; sha=${sha%/statuses}
    cat "$FAKE_FORGE/statuses-$sha.json" 2>/dev/null || echo '[]' ;;
  repos/*/commits/*/check-runs) echo '{"check_runs":[]}' ;;
  *) exit 1 ;;
esac
SH
  # A terminal stub that lets fm-send ring the reviewing mate's doorbell.
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n' ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows) printf '%s\n' fm-rv fm-ui ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/sleep"
  chmod +x "$fb/gh" "$fb/tmux" "$fb/sleep"
  printf '%s\n' "$fb"
}

# pr_json <state> <draft> <head> [build-status build-conclusion]
pr_json() {
  printf '{"state":"%s","isDraft":%s,"headRefOid":"%s","baseRefName":"main","statusCheckRollup":[' "$1" "$2" "$3"
  printf '{"__typename":"CheckRun","name":"build","status":"%s","conclusion":%s,"startedAt":"2026-01-01T00:00:00Z"},' \
    "${4:-COMPLETED}" "${5:-\"SUCCESS\"}"
  printf '{"__typename":"CheckRun","name":"review-guard","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-01-01T00:00:00Z"}]}\n'
}

# make_case <name>: echoes the case dir holding main/, ui/, rv/ and forge/.
make_case() {
  local c="$TMP_ROOT/$1"
  mkdir -p "$c/main/state" "$c/main/data" "$c/main/config" "$c/ui/state" "$c/rv/state" "$c/forge"
  make_fakebin "$c" > /dev/null
  {
    printf -- '- ui - interface mate (home: %s; scope: interface work; projects: app; added 2026-12-01)\n' "$c/ui"
    printf -- '- rv - review mate (home: %s; scope: phone reviews; projects: app; added 2026-12-01)\n' "$c/rv"
  } > "$c/main/data/secondmates.md"
  fm_write_secondmate_meta "$c/main/state/rv.meta" "$c/rv" "sess:fm-rv"
  fm_write_secondmate_meta "$c/main/state/ui.meta" "$c/ui" "sess:fm-ui"
  {
    printf 'deliver on\n'
    printf 'route requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\n'
  } > "$c/main/config/review-route"
  printf '{"protected":true,"protection":{"required_status_checks":{"contexts":["build","acme/review","review-guard"],"checks":[]}}}\n' \
    > "$c/forge/branch.json"
  pr_json OPEN false "$HEAD_A" > "$c/forge/pr-7.json"
  ready_task "$c" t1 "$PR7" "$HEAD_A"
  printf '%s\n' "$c"
}

ready_task() {  # <case> <task> <url> <head>
  fm_write_meta "$1/ui/state/$2.meta" "window=sess:fm-$2" "kind=ship" "mode=direct-PR" "pr=$3" "pr_head=$4"
  printf 'working [at=900]: building\ndone [at=1000]: PR %s\n' "$3" > "$1/ui/state/$2.status"
}

# scan <case> [env...]: one scan pass in main, as the watcher's check sweep runs it.
scan() {
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/main" FM_ROOT_OVERRIDE="$c/main" \
    FM_SEND_SETTLE=0 "$@" bash "$RR" scan
}

show() {  # <case> [args...]
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FM_HOME="$c/main" bash "$RR" show "$@"
}

records() { find "$1/main/state/review-requests" -maxdepth 1 -type f -name '[0-9a-f]*' ! -name '*.log' 2>/dev/null | sort; }
inbox_count() { find "$1/main/state/rv.inbox" "$1/main/state/rv.inbox/handled" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }
field() { sed -n "s/^$2=//p" "$1" | tail -1; }

# A send that fails before anything reaches the inbox (a stop before the send).
failing_send() {  # <case>
  printf '#!/usr/bin/env bash\nprintf "%%s" "$*" | shasum -a 256 >> "%s/sends.log"\nexit 1\n' "$1" > "$1/fail-send"
  chmod +x "$1/fail-send"
  printf '%s\n' "$1/fail-send"
}

# A send whose receipt is lost: the real send lands, then the caller sees a failure.
lost_receipt_send() {  # <case>
  printf '#!/usr/bin/env bash\n"%s" "$@" >/dev/null 2>&1\nexit 1\n' "$ROOT/bin/fm-send.sh" > "$1/lost-send"
  chmod +x "$1/lost-send"
  printf '%s\n' "$1/lost-send"
}

# Item 1: a ready frozen commit yields one request and one delivery by the next
# pass; the stopped-twin shape with the same pending guard yields none.
test_ready_sweep_creates_one_request() {
  local c rec body
  c=$(make_case ready-sweep)
  # The stopped twin: same repository, same pending guard, but stopped after its report.
  fm_write_meta "$c/ui/state/twin.meta" "window=sess:fm-twin" "kind=ship" "pr=https://github.com/acme/app/pull/8" "pr_head=$HEAD_B"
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
  scan "$c" || fail "second scan failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 1 ] && [ "$(inbox_count "$c")" = 1 ] \
    || fail "a second pass made another request or delivery"
  pass "a ready frozen commit gets one request and one delivery; the stopped twin gets none"
}

# Failure row 1: no notification, and the ready report buried under a later
# working update. Readiness comes from durable facts, not prose, and the
# request is written before the send.
test_lost_wake_or_buried_request() {
  local c rec send
  c=$(make_case lost-wake)
  # A working update after the ready report means the task is not ready.
  printf 'done [at=1000]: PR %s\nworking [at=1100]: PR %s is ready, please review it\n' "$PR7" "$PR7" > "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "prose naming the pull request made a request"
  # The review wait the worker declares after its report keeps it ready.
  printf 'done [at=1000]: PR %s\npaused [on=reviewer] [at=1100]: waiting for review of %s\n' "$PR7" "$PR7" > "$c/ui/state/t1.status"
  send=$(failing_send "$c")
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$send" || fail "scan failed"
  rec=$(records "$c")
  [ -n "$rec" ] || fail "a ready task with no notification got no request"
  [ -n "$(field "$rec" persisted_at)" ] && [ "$(field "$rec" delivery_attempts)" = 1 ] \
    && [ -z "$(field "$rec" delivered_at)" ] || fail "the request was not persisted before the failed send: $(cat "$rec")"
  [ "$(inbox_count "$c")" = 0 ] || fail "the failed send reached the inbox"
  scan "$c" || fail "rerun failed"
  [ -n "$(field "$rec" delivered_at)" ] && [ "$(inbox_count "$c")" = 1 ] \
    || fail "the rerun did not send the persisted request once"
  pass "a lost notification or a buried request is found from durable facts and sent once"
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
  # The restart: the real send now confirms and lands on the same record.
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

# Failure row 6, dispatch part: closed, draft, held or replaced head before
# dispatch sends nothing, withdraws the request and stops redelivery.
test_withdrawn_before_dispatch() {
  local c rec new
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
      held) printf 'paused [at=1200]: holding until the owner decides\n' >> "$c/ui/state/t1.status" ;;
    esac
    sed -i.bak 's/^deliver off$/deliver on/' "$c/main/config/review-route"
    scan "$c" || fail "scan failed"
    [ "$(field "$rec" phase)" = withdrawn ] || fail "$shape: the request was not withdrawn"
    [ "$(inbox_count "$c")" = 0 ] || fail "$shape: a withdrawn request was sent"
    scan "$c" || fail "scan failed"
    [ "$(inbox_count "$c")" = 0 ] || fail "$shape: a withdrawn request was redelivered"
  done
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
  [ "$(inbox_count "$c")" = 2 ] || fail "expected the old delivery and one for the new head"
  rm -f "$c/ui/state/t1.meta"
  scan "$c" || fail "scan failed"
  [ "$(field "$new" phase)" = withdrawn ] || fail "a request whose task record is gone was not withdrawn"
  pass "a closed, draft, held, replaced or vanished task is withdrawn before dispatch and never redelivered"
}

# Failure row 8, readiness part: missing, stale, conflicting or forged evidence
# makes no request, and show names the missing proof.
test_missing_or_forged_evidence_readiness() {
  local c out
  c=$(make_case missing-head)
  fm_write_meta "$c/ui/state/t1.meta" "window=sess:fm-t1" "kind=ship" "pr=$PR7"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a task with no recorded head made a request"
  out=$(show "$c")
  assert_contains "$out" "no full head commit" "show names the missing head"

  c=$(make_case unreadable-required)
  : > "$c/forge/fail-branch"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "unreadable required checks made a request"
  assert_contains "$(show "$c")" "required checks on main could not be read" "show names the unreadable proof"

  c=$(make_case not-required)
  printf '{"protected":true,"protection":{"required_status_checks":{"contexts":["build"],"checks":[]}}}\n' > "$c/forge/branch.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a pull request that does not require the review made a request"

  c=$(make_case other-mate)
  rm -f "$c/ui/state/t1.meta" "$c/ui/state/t1.status"
  fm_write_meta "$c/rv/state/t9.meta" "window=sess:fm-t9" "kind=ship" "pr=$PR7" "pr_head=$HEAD_A"
  printf 'done [at=1000]: PR %s\n' "$PR7" > "$c/rv/state/t9.status"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a task in another mate's home made a request"

  c=$(make_case other-pr)
  printf 'done [at=1000]: PR https://github.com/acme/app/pull/8\n' > "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a ready report naming another pull request made a request"

  c=$(make_case checks-pending)
  pr_json OPEN false "$HEAD_A" IN_PROGRESS null > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a pull request whose own checks are unfinished made a request"

  c=$(make_case already-marked)
  printf '[{"context":"acme/review","state":"success","creator":{"login":"review-bot"},"created_at":"2026-01-02T00:00:00Z"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "a head already marked made a request"

  c=$(make_case forged-mark)
  printf '[{"context":"acme/review","state":"success","creator":{"login":"someone-else"},"created_at":"2026-01-02T00:00:00Z"}]\n' \
    > "$c/forge/statuses-$HEAD_A.json"
  scan "$c" || fail "scan failed"
  [ -n "$(records "$c")" ] || fail "a mark from another login was taken as the review"

  c=$(make_case unreadable-later)
  scan "$c" || fail "scan failed"
  : > "$c/forge/fail-pr"
  scan "$c" || fail "scan failed"
  [ "$(field "$(records "$c")" phase)" = requested ] || fail "an unreadable forge withdrew a request"
  pass "missing, conflicting or forged evidence makes no request, and show names what is missing"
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
  printf 'route requester=ui reviewer=rv repo=github.com/acme/app review=acme/review guard=review-guard login=review-bot\ndeliver off\n' \
    > "$c/main/config/review-route"
  ready_task "$c" t1 "$PR7" "$HEAD_A"
  rm -f "$c/main/config/review-route"
  scan "$c" || fail "scan with no route file failed"
  [ "$(records "$c" | wc -l | tr -d ' ')" = 2 ] || fail "removing the route file lost requests"
  pass "delivery off keeps every request and sends nothing; on sends each outstanding request once"
}

# An invalid route file makes no request and is reported once.
test_invalid_route_reported_once() {
  local c
  c=$(make_case invalid-route)
  printf 'deliver yes\n' > "$c/main/config/review-route"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  [ -z "$(records "$c")" ] || fail "an invalid route file made a request"
  [ "$(grep -c 'config/review-route is invalid' "$c/main/state/.wake-queue")" = 1 ] \
    || fail "an invalid route file was not reported exactly once"
  pass "an invalid route file makes no request and is reported once"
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

fm_test_run \
  test_watcher_sweep_runs_the_scan \
  test_ready_sweep_creates_one_request \
  test_lost_wake_or_buried_request \
  test_lost_receipt_concurrent_restart \
  test_withdrawn_before_dispatch \
  test_missing_or_forged_evidence_readiness \
  test_delivery_off_keeps_records \
  test_invalid_route_reported_once
