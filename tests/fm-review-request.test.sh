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

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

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

# pr_json <state> <draft> <head> [build-status build-conclusion [guard-status guard-conclusion]]
pr_json() {
  printf '{"state":"%s","isDraft":%s,"headRefOid":"%s","baseRefName":"main","statusCheckRollup":[' "$1" "$2" "$3"
  printf '{"__typename":"CheckRun","name":"build","status":"%s","conclusion":%s,"startedAt":"2026-01-01T00:00:00Z"},' \
    "${4:-COMPLETED}" "${5:-\"SUCCESS\"}"
  printf '{"__typename":"CheckRun","name":"review-guard","status":"%s","conclusion":%s,"startedAt":"2026-01-01T00:00:00Z"}]}\n' \
    "${6:-IN_PROGRESS}" "${7:-null}"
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
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/main" > "$c/rv/.fm-secondmate-parent"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/main" > "$c/ui/.fm-secondmate-parent"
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
  [ "$(bodies "$c" rv | grep -c 'Before starting a reviewer')" = 2 ] || fail "expected the old delivery and one for the new head"
  assert_contains "$(bodies "$c" rv)" "is withdrawn: the pull request head is $HEAD_B" "the reviewing mate is told the old head is withdrawn"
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

# --- item 2: claim, start, verdict and the shared view ---------------------

claim() {  # <case> <args...>: claim in the reviewing mate's home
  local c=$1
  shift
  env PATH="$c/fakebin:$PATH" FAKE_FORGE="$c/forge" FM_HOME="$c/rv" bash "$RR" claim "$@"
}

key_of() { basename "$(records "$1" | head -1)"; }

# Every inbox body main sent to <mate>, one record after another.
bodies() {  # <case> <mate>
  local f
  for f in $(find "$1/main/state/$2.inbox" -name '*.msg' 2>/dev/null | sort); do
    bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$f"
    printf '\n====\n'
  done
}

# The one notice body for <phase> that main sent to <mate>.
notice() {  # <case> <mate> <phase>
  local f body
  for f in $(find "$1/main/state/$2.inbox" -name '*.msg' 2>/dev/null | sort); do
    body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$f")
    case "${body#*Review request }" in
      [0-9a-f]*": $3"$'\n'*) printf '%s\n' "$body"; return 0 ;;
    esac
  done
}

# A job in the reviewing mate's home, as a spawn records it.
reviewer_job() {  # <case> <job> <brief-text>
  fm_write_meta "$1/rv/state/$2.meta" "window=sess:fm-$2" "kind=ship" "review_of=$PR7"
  mkdir -p "$1/rv/data/$2"
  printf '%s\n' "$3" > "$1/rv/data/$2/launch-brief.md"
}

mark() {  # <case> <head> <state> [login]
  printf '[{"context":"acme/review","state":"%s","creator":{"login":"%s"},"created_at":"2026-01-02T00:00:00Z","target_url":"https://example.invalid/review/run-1"}]\n' \
    "$3" "${4:-review-bot}" > "$1/forge/statuses-$2.json"
}

# The reviewing mate's home made ready for the real bin/fm-spawn.sh.
spawn_world() {  # <case>
  local c=$1
  mkdir -p "$c/rv/data" "$c/rv/projects" "$c/rv/config"
  printf 'codex\n' > "$c/rv/config/crew-harness"
  printf -- '- project [direct-PR] - fixture (added 2026-01-01)\n' > "$c/rv/data/projects.md"
  touch "$c/rv/state/.last-watcher-beat"
  git init --quiet -b main "$c/project"
  printf 'base\n' > "$c/project/README.md"
  git -C "$c/project" add README.md
  git -C "$c/project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$c/project" "$c/origin.git"
  git -C "$c/project" remote add origin "file://$c/origin.git"
  git -C "$c/project" fetch --quiet origin
  git -C "$c/project" worktree add --quiet --detach "$c/pool" "$(git -C "$c/project" rev-parse HEAD)"
  make_spawn_fakebin "$c/spawnfake" > /dev/null
}

# The spawn compares a project's history with its code root's, so it runs from
# a copy of the code root that has a history of its own.
code_copy() {
  local dir="$TMP_ROOT/coderoot"
  if [ ! -d "$dir/bin" ]; then
    mkdir -p "$dir"
    cp -R "$ROOT/bin" "$dir/bin"
    [ ! -d "$ROOT/.agents" ] || cp -R "$ROOT/.agents" "$dir/.agents"
    fm_git_init_commit "$dir" > /dev/null
  fi
  printf '%s\n' "$dir"
}

spawn_review() {  # <case> <job> <brief-lines>: run the real spawn in the reviewing mate's home
  local c=$1 id=$2
  mkdir -p "$c/rv/data/$id"
  cat > "$c/rv/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Review the pull request.
$3

## Firstmate spec
Run the review.

# Definition of done
Delivery contract: mode=direct-PR
Ship branch: fm/$id
EOF
  mkdir -p "$c/rv/user-home"
  FAKE_FORGE="$c/forge" FM_ROOT_OVERRIDE='' FM_HOME="$c/rv" HOME="$c/rv/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$c/rv/state" FM_DATA_OVERRIDE="$c/rv/data" FM_PROJECTS_OVERRIDE="$c/rv/projects" \
    FM_CONFIG_OVERRIDE="$c/rv/config" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$c/pool" TMUX="${TMUX:-fake,1,0}" \
    PATH="$c/spawnfake/fakebin:$c/fakebin:$PATH" \
    "$(code_copy)/bin/fm-spawn.sh" "$id" "$c/project" --mode direct-PR --yolo off 2>&1
}
# bin/fm-spawn.sh makes /tmp/fm-<id> for each job; the suite removes them.
spawn_cleanup() {  # <job>...
  local id
  for id in "$@"; do FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$id"); done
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
  assert_contains "$out" "no job here has claimed" "spawn names the missing claim"
  claim "$c" "$key" rqrv-one > /dev/null || fail "the first claim failed"
  claim "$c" "$key" rqrv-one > /dev/null || fail "the same job's claim did not succeed again"
  rc=0; out=$(claim "$c" "$key" rqrv-two 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second job claimed the same request"
  assert_contains "$out" "already claimed by rqrv-one" "second claim names the holder"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = picked-up ] || fail "a claim did not make the request picked up"
  out=$(spawn_review "$c" rqrv-two "Review of: $PR7
Review request: $key") && fail "a job without the claim started: $out"
  assert_contains "$out" "claimed by rqrv-one" "spawn names the holder"
  out=$(spawn_review "$c" rqrv-one "Review of: $PR7
Review request: $key") || fail "the claimed reviewer did not start: $out"
  [ -f "$c/rv/state/rqrv-one.meta" ] || fail "the claimed reviewer has no record"
  out=$(spawn_review "$c" rqrv-three "Review of: $PR7") && fail "a second reviewer for the claimed pull request started: $out"
  assert_contains "$out" "a second reviewer is not started" "spawn refuses the second reviewer"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = reviewer-started ] || fail "the started reviewer was not seen"
  [ "$(find "$c/rv/state" -maxdepth 1 -name 'rqrv-*.meta' | wc -l | tr -d ' ')" = 1 ] || fail "more than one reviewer started"
  pass "one claim before starting, and one request never starts two reviewers"
}

# Failure row 3: a review that reached the reviewing mate another way is
# adopted when it is a proven match; ambiguity goes to the owner before any start.
test_manual_review_adopted() {
  local c key out rc
  c=$(make_case adopt-one)
  reviewer_job "$c" manual1 "Review of: $PR7 at $HEAD_A"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ "$(field "$c/main/state/review-requests/$key" adopted)" = 1 ] \
    && [ "$(field "$c/main/state/review-requests/$key" claim_task)" = manual1 ] || fail "the proven manual review was not adopted"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = reviewer-started ] || fail "the adopted review is not shown as started"
  rc=0; claim "$c" "$key" other > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "another job claimed an adopted request"
  if bodies "$c" rv | grep -qF 'Before starting a reviewer'; then
    fail "an adopted request was also delivered as a new request"
  fi

  c=$(make_case adopt-ambiguous)
  reviewer_job "$c" manual1 "Review of: $PR7 at $HEAD_A"
  reviewer_job "$c" manual2 "Review of: $PR7"
  scan "$c" || fail "scan failed"
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  [ -z "$(field "$c/main/state/review-requests/$key" adopted)" ] || fail "an ambiguous match was adopted"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = requested ] || fail "an ambiguous match counted as started"
  assert_contains "$(bodies "$c" rv)" "Do not start another reviewer" "the owner is asked to choose"
  [ "$(grep -c 'matches several or unproven review jobs' "$c/main/state/.wake-queue")" = 1 ] || fail "the ambiguity did not wake main once"
  rc=0; out=$(claim "$c" "$key" manual1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "claim did not refuse an ambiguous request"
  assert_contains "$out" "--resolve" "claim names how to resolve"
  claim "$c" "$key" manual1 --resolve > /dev/null || fail "the owner could not resolve the ambiguity"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" claim_task)" = manual1 ] || fail "the owner's choice was not taken"
  pass "a proven manual review is adopted, and an ambiguous one waits for its owner"
}

# Failure row 4: a restart between claim, launch and receipt reconciles the
# actual reviewer and never starts another on timeout alone.
test_restart_between_claim_launch_receipt() {
  local c key now
  c=$(make_case restart-claim)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rq1 > /dev/null || fail "claim failed"
  # Stopped before launch: the claim stands, nothing is started.
  now=$(date +%s)
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 100)) || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = picked-up ] || fail "the claim before launch was not reconciled"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 8000)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 16000)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 24000)) || fail "scan failed"
  [ "$(field "$c/rv/state/review-claims/$key/claim" task)" = rq1 ] || fail "a timeout changed the claim"
  [ -z "$(find "$c/rv/state" -maxdepth 1 -name '*.meta')" ] || fail "a timeout started a reviewer"
  [ "$(grep -c "request $key .* has been picked-up" "$c/main/state/.wake-queue")" = 1 ] || fail "the stall was not escalated exactly once"
  # Launched, then stopped before any receipt: the actual reviewer is found.
  reviewer_job "$c" rq1 "Review request: $key"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = reviewer-started ] || fail "the launched reviewer was not reconciled"
  [ "$(field "$c/main/state/review-requests/$key" claim_task)" = rq1 ] || fail "the reconciled reviewer is not the claim holder"
  pass "a restart between claim, launch and receipt finds the actual reviewer and never starts another"
}

# Failure row 5: no pickup or stale progress gets bounded recovery, then one
# escalation per stall to the owing mate; a capacity wait is reported apart;
# unrelated work continues.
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
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 1900)) || fail "scan failed"
  assert_contains "$(bodies "$c" rv)" "Reminder: review request $key" "one reminder after the grace"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 3700)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9000)) || fail "scan failed"
  [ "$(grep -c "request $key .* has been requested" "$c/main/state/.wake-queue")" = 1 ] || fail "no pickup was not escalated exactly once"
  n=$(bodies "$c" rv | grep -c "Reminder: review request $key")
  [ "$n" = 1 ] || fail "the reminder was sent $n times"
  assert_contains "$(bodies "$c" rv)" "Review request $key has been requested" "the owing mate hears of the escalation"
  [ "$(field "$c/main/state/review-requests/$k2" phase)" = picked-up ] || fail "the unrelated request did not progress"
  # A capacity wait is reported once, as a capacity wait.
  mkdir -p "$c/main/state/review-turns/waits"
  printf 'home=%s\ntask=rq9\nreview_of=x\ndeferred_at=1\n' "$c/rv" > "$c/main/state/review-turns/waits/abc--rq9"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 9100)) || fail "scan failed"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_NOW=$((now + 30000)) || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$k2" phase)" = waiting-capacity ] || fail "the capacity wait was not seen"
  [ "$(grep -c "request $k2 .* waiting for machine capacity" "$c/main/state/.wake-queue")" = 1 ] || fail "the capacity wait was not reported once"
  [ "$(grep -c "request $k2 .* has been" "$c/main/state/.wake-queue")" = 0 ] || fail "a capacity wait was reported as a stall"
  pass "no pickup or stale progress escalates once per stall, and a capacity wait is reported apart"
}

# Failure row 6, later parts: withdrawal or a new head between claim, start
# and result stops each step, and a stale result cannot clear a newer head.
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
  claim "$c" "$key" rqw1 > /dev/null || fail "claim failed"
  printf 'paused [at=1300]: holding until the owner decides\n' >> "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = withdrawn ] || fail "a held task did not withdraw its request"
  assert_contains "$(bodies "$c" rv)" "Review request $key is withdrawn" "the reviewing mate is told to stop"
  out=$(spawn_review "$c" rqw1 "Review of: $PR7
Review request: $key") && fail "a reviewer started for a withdrawn request: $out"
  assert_contains "$out" "withdrawn" "spawn names the withdrawal"
  # A result on the old head cannot clear the new head.
  mark "$c" "$HEAD_A" success
  ready_task "$c" t1 "$PR7" "$HEAD_B"
  pr_json OPEN false "$HEAD_B" > "$c/forge/pr-7.json"
  scan "$c" || fail "scan failed"
  for newkey in $(records "$c"); do [ "$(field "$newkey" head)" = "$HEAD_B" ] && break; done
  [ "$(field "$newkey" phase)" = requested ] || fail "the old head's mark cleared the new head"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = withdrawn ] || fail "the old request came back"
  ! bodies "$c" ui | grep -qF ': marked' || fail "a stale result was sent as a verdict"
  pass "withdrawal or a new head stops claim, start and result, and a stale result never clears a new head"
}

# Failure row 7: with the requesting mate offline at the verdict, the verdict is
# recovered without another review; a failing guard stays visible.
test_verdict_when_requester_offline_and_guard_fails() {
  local c key send out
  c=$(make_case verdict-offline)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqv1 > /dev/null || fail "claim failed"
  reviewer_job "$c" rqv1 "Review request: $key"
  scan "$c" || fail "scan failed"
  mark "$c" "$HEAD_A" success
  pr_json OPEN false "$HEAD_A" COMPLETED '"SUCCESS"' COMPLETED '"FAILURE"' > "$c/forge/pr-7.json"
  # shellcheck disable=SC2016 # the stand-in's own arguments, expanded when it runs
  printf '#!/usr/bin/env bash\n[ "$1" != ui ] || exit 1\nexec "%s" "$@"\n' "$ROOT/bin/fm-send.sh" > "$c/offline-send"
  chmod +x "$c/offline-send"
  scan "$c" FM_TEST_SEAM=1 FM_REVIEW_REQUEST_SEND="$c/offline-send" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = marked ] || fail "the mark did not make the request marked"
  [ -z "$(notice "$c" ui marked)" ] || fail "an offline mate received the verdict"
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
  # Changes needed is a failing mark from the same login.
  c=$(make_case verdict-changes)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  claim "$c" "$key" rqv2 > /dev/null || fail "claim failed"
  mark "$c" "$HEAD_A" failure
  scan "$c" || fail "scan failed"
  [ "$(field "$c/main/state/review-requests/$key" phase)" = changes-needed ] || fail "a failing mark did not mean changes needed"
  assert_contains "$(notice "$c" ui changes-needed)" "fix the review findings" "the requesting mate is told what it owes"
  pass "a verdict reaches an offline requesting mate later without another review, and a failing guard stays visible"
}

# Failure row 8, proof part: a forged mark, a mark on another head, a record set
# to marked by hand, or a builder line saying it was reviewed never clears.
test_forged_evidence_never_clears() {
  local c key rec
  c=$(make_case forged-clear)
  scan "$c" || fail "scan failed"
  key=$(key_of "$c")
  rec="$c/main/state/review-requests/$key"
  mark "$c" "$HEAD_A" success someone-else
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a mark from another login cleared the review"
  rm -f "$c/forge/statuses-$HEAD_A.json"
  mark "$c" "$HEAD_B" success
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a mark on another head cleared the review"
  sed -i.bak 's/^phase=.*/phase=marked/' "$rec"
  printf 'verdict=marked\n' >> "$rec"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" = requested ] || fail "a hand-edited record kept its marked phase"
  printf 'done [at=1500]: PR %s reviewed and approved\n' "$PR7" >> "$c/ui/state/t1.status"
  scan "$c" || fail "scan failed"
  [ "$(field "$rec" phase)" != marked ] || fail "builder text counted as a review"
  ! bodies "$c" ui | grep -qF ': marked' || fail "forged evidence sent a verdict"
  pass "forged, misplaced or hand-written evidence never clears a review"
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
  # Each mate's copy has its own delivery id before the view; the view is shared.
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

fm_test_run \
  test_watcher_sweep_runs_the_scan \
  test_ready_sweep_creates_one_request \
  test_lost_wake_or_buried_request \
  test_lost_receipt_concurrent_restart \
  test_withdrawn_before_dispatch \
  test_missing_or_forged_evidence_readiness \
  test_delivery_off_keeps_records \
  test_invalid_route_reported_once \
  test_claim_once_then_start \
  test_manual_review_adopted \
  test_restart_between_claim_launch_receipt \
  test_no_pickup_or_stale_escalates_once \
  test_withdraw_at_claim_start_result \
  test_verdict_when_requester_offline_and_guard_fails \
  test_forged_evidence_never_clears \
  test_shared_view_same_for_both
