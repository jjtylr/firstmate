#!/usr/bin/env bash
# tests/fm-review-request.test.sh - a required review is found from durable
# facts, kept as one request and delivered once, and every read that is not a
# fresh, successful answer starts, sends and clears nothing.
#
# Each case is named after the spec row it proves (the failure cases and the
# "Restart from main" seams of jjtylr/ripplez#1329). Name cases as arguments
# to run only those. FM_REVIEW_REQUEST_CODE_ROOT runs them against another
# version's copy of the code.
set -u

# shellcheck source=tests/review-request-fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-fixtures.sh"

H1=$(rr_sha head-one)
H2=$(rr_sha head-two)
RR_URL7=https://github.com/acme/widgets/pull/7

# Failure case: lost wake or request buried in a working update.
test_row1_lost_wake_buried_update() {
  local key
  rr_world row1
  rr_task t1 7 "$H1" "working [at=1700000100]: tidying the notes while the review waits"
  key=$(rr_test_key 7 "$H1")
  [ ! -e "$MAIN/state/.wake-queue" ] || fail "row 1: the fixture must start with no wake at all"
  rr_scan
  [ -f "$(rr_record "$key")" ] || fail "row 1: no request was recorded from the durable facts"
  assert_equals 1 "$(rr_inbox_count rev "$key")" "row 1: the reviewing mate should hold one request"
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "$key")" "row 1: a second pass must not send the request again"
  pass "row 1: a lost wake and a later working update still give one request, sent once"
}

# Failure case: lost receipt, concurrent sends, or restart after enqueue.
test_row2_lost_receipt_concurrent_restart() {
  local key i pid
  # A send that records the inbox message, then reports failure (lost receipt).
  rr_world row2-receipt
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  cat > "$W/send-lost.sh" <<SH
#!/usr/bin/env bash
bash "$RR_CODE/bin/fm-send.sh" "\$@" >/dev/null 2>&1
exit 1
SH
  chmod +x "$W/send-lost.sh"
  for i in 1 2 3 4 5; do rr_scan FM_REVIEW_REQUEST_SEND="$W/send-lost.sh"; done
  assert_equals 1 "$(rr_inbox_count rev "$key")" "row 2: a lost receipt must not give a second inbox record"
  [ "$(rr_field_of "$key" attempts)" -le 3 ] || fail "row 2: more than three delivery attempts"
  assert_equals 1 "$(rr_wake_count "$key: delivery")" "row 2: an exhausted delivery is reported exactly once"

  # Two scans at once.
  rr_world row2-concurrent
  rr_task t1 7 "$H1"
  rr_scan & pid=$!
  rr_scan
  wait "$pid"
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "$key")" "row 2: two concurrent scans must give one inbox record"

  # A restart between writing the request and sending it.
  rr_world row2-restart
  rr_task t1 7 "$H1"
  cat > "$W/send-kill.sh" <<'SH'
#!/usr/bin/env bash
kill -KILL "$(cat "$FM_RR_TEST_PIDFILE")"
exit 1
SH
  chmod +x "$W/send-kill.sh"
  # shellcheck disable=SC2016 # expanded by the inner shell
  rr_env FM_REVIEW_REQUEST_SEND="$W/send-kill.sh" FM_RR_TEST_PIDFILE="$W/scan.pid" \
    bash -c 'echo $$ > "$1"; exec bash "$2" scan' _ "$W/scan.pid" "$RR_CODE/bin/fm-review-request.sh" >/dev/null 2>&1 || true
  [ -f "$(rr_record "$key")" ] || fail "row 2: the request must be on disk before the send"
  assert_equals 0 "$(rr_inbox_count rev "$key")" "row 2: the killed pass sent nothing"
  rr_scan
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "$key")" "row 2: the pass after the restart sends the request once"
  [ "$(rr_field_of "$key" attempts)" -le 3 ] || fail "row 2: more than three delivery attempts after a restart"
  pass "row 2: a lost receipt, two scans at once and a restart after the write each give one pickup"
}

# Failure case: owner withdraws, replaces the commit, closes, holds or returns
# to draft - here before the request is delivered.
test_row6_withdraw_before_dispatch() {
  local key case_name new
  key=$(rr_test_key 7 "$H1")
  for case_name in withdraw replace close hold draft; do
    rr_world "row6-$case_name" off
    rr_task t1 7 "$H1"
    rr_scan
    rr_is_open "$key" || fail "row 6 ($case_name): the request should be open before the change"
    case "$case_name" in
      withdraw) printf 'blocked [at=1700000200]: the build needs a decision\n' >> "$REQ/state/t1.status" ;;
      replace)
        fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" \
          "pr=https://github.com/acme/widgets/pull/7" "pr_head=$H2"
        rr_pr 7 "$H2" fm/t1
        rr_statuses "$H2"
        ;;
      close) rr_pr 7 "$H1" fm/t1 CLOSED ;;
      hold) : > "$W/holds/t1" ;;
      draft) rr_pr 7 "$H1" fm/t1 OPEN true ;;
    esac
    { printf 'deliver on\n'; rr_route_line; } > "$MAIN/config/review-route"
    rr_scan
    rr_is_open "$key" && fail "row 6 ($case_name): the request must end before it is delivered"
    case "$case_name" in
      withdraw) assert_equals "withdrawn: blocked" "$(rr_field_of "$key" end_reason)" "row 6: reason" ;;
      replace) assert_equals superseded "$(rr_field_of "$key" end_reason)" "row 6: reason" ;;
      close) assert_equals "withdrawn: closed" "$(rr_field_of "$key" end_reason)" "row 6: reason" ;;
      hold) assert_equals "withdrawn: held" "$(rr_field_of "$key" end_reason)" "row 6: reason" ;;
      draft) assert_equals "withdrawn: draft" "$(rr_field_of "$key" end_reason)" "row 6: reason" ;;
    esac
    rr_scan
    assert_equals 0 "$(rr_inbox_count rev "$key")" "row 6 ($case_name): an ended request is never delivered"
    if [ "$case_name" = replace ]; then
      new=$(rr_test_key 7 "$H2")
      rr_is_open "$new" || fail "row 6: the replaced head should open a new request under its own key"
      assert_equals 1 "$(rr_inbox_count rev "$new")" "row 6: the new head's request is delivered once"
    fi
  done
  pass "row 6: a withdrawal, a new head, a close, a hold and a draft before delivery each end the request"
}

# Failure case: missing, stale, conflicting or forged evidence (readiness).
test_row8_evidence_readiness() {
  local k_forged k_text out
  rr_world row8
  # No recorded head.
  fm_write_meta "$REQ/state/nohead.meta" "kind=ship" "branch=fm/nohead" "pr=https://github.com/acme/widgets/pull/11"
  printf 'done [at=1700000000]: PR https://github.com/acme/widgets/pull/11\n' > "$REQ/state/nohead.status"
  rr_pr 11 "$H1" fm/nohead
  # A head the forge does not report.
  rr_task unknown 12 "$H1"
  rr_pr 12 "$H2" fm/unknown
  # A success mark from another login, and a builder's own "reviewed" text.
  rr_task forged 13 "$H1"
  rr_statuses "$H1" success someone-else
  rr_task text 14 "$H2" "working [at=1700000100]: reviewed and approved, ready to merge"
  rr_scan
  rr_scan
  ! grep -lE '^task=(nohead|unknown)$' "$MAIN"/state/review-requests/[0-9a-f]* >/dev/null 2>&1 \
    || fail "row 8: a task with no recorded head or an unreported head must make no request"
  assert_equals 1 "$(rr_wake_count "req/nohead: evidence read missing")" "row 8: the missing head is reported once"
  assert_equals 1 "$(rr_wake_count "req/unknown: evidence read stale")" "row 8: the unreported head is reported once"
  k_forged=$(rr_test_key 13 "$H1")
  k_text=$(rr_test_key 14 "$H2")
  rr_is_open "$k_forged" || fail "row 8: a mark from another login must not clear the review"
  rr_is_open "$k_text" || fail "row 8: a builder's text must not clear the review"
  out=$(rr_show "$k_forged")
  assert_contains "$out" "verdict: none (missing proof: no $RR_KIND mark from $RR_LOGIN on $H1)" \
    "row 8: show names the missing proof"
  pass "row 8: missing or stale evidence makes no request, and a forged mark or text clears nothing"
}

# Seam "Route file", scan part.
test_seam_route_final_pass() {
  local key variant
  key=$(rr_test_key 7 "$H1")
  for variant in missing unreadable directory fifo link two-routes; do
    rr_world "route-$variant"
    rr_task t1 7 "$H1"
    rr_scan
    assert_equals 1 "$(rr_inbox_count rev "$key")" "route ($variant): the request was delivered first"
    case "$variant" in
      missing) rm -f "$MAIN/config/review-route" ;;
      unreadable) chmod 000 "$MAIN/config/review-route" ;;
      directory) rm -f "$MAIN/config/review-route"; mkdir "$MAIN/config/review-route" ;;
      fifo) rm -f "$MAIN/config/review-route"; mkfifo "$MAIN/config/review-route" ;;
      link) printf 'deliver on\n%s\n' "$(rr_route_line)" > "$W/elsewhere"; rm -f "$MAIN/config/review-route"; ln -s "$W/elsewhere" "$MAIN/config/review-route" ;;
      two-routes) { printf 'deliver on\n'; rr_route_line; rr_route_line other-bot; } > "$MAIN/config/review-route" ;;
    esac
    rr_scan FM_REVIEW_REQUEST_ROUTE_LIMIT=1
    rr_scan FM_REVIEW_REQUEST_ROUTE_LIMIT=1
    rr_is_open "$key" && fail "route ($variant): an open request must end when the route read is not ok"
    case "$(rr_field_of "$key" end_reason)" in
      route-changed*) ;;
      *) fail "route ($variant): the end reason should be route-changed, got '$(rr_field_of "$key" end_reason)'" ;;
    esac
    assert_equals 1 "$(rr_inbox_count rev "ended: route-changed")" "route ($variant): the reviewing mate is told once"
    assert_equals 1 "$(rr_inbox_count req "ended: route-changed")" "route ($variant): the requesting mate is told once"
    chmod 644 "$MAIN/config/review-route" 2>/dev/null || true
  done
  # A changed route line ends the request and reopens it on the new route.
  rr_world route-changed-line
  rr_task t1 7 "$H1"
  rr_scan
  { printf 'deliver on\n'; rr_route_line new-bot; } > "$MAIN/config/review-route"
  rr_scan
  assert_equals 2 "$(rr_field_of "$key" occurrence)" "route: a changed route opens a new occurrence"
  rr_is_open "$key" || fail "route: the new occurrence should be open"
  assert_contains "$(rr_field_of "$key" route)" "login=new-bot" "route: the new occurrence saves the new route"
  assert_equals 1 "$(rr_inbox_count rev "ended: route-changed")" "route: the old occurrence's end is told once"
  assert_equals 1 "$(rr_inbox_count rev "(occurrence 2)")" "route: the new occurrence is delivered once"
  pass "route file: missing, unreadable, a directory, a FIFO, a link or two routes end every open request once"
}

# Seam "Guard and required checks".
test_seam_guard_unknown_recorded_first() {
  local key
  key=$(rr_test_key 7 "$H1")
  # The required checks cannot be read.
  rr_world guard-required
  rr_task t1 7 "$H1"
  rr_scan
  printf '1\n' > "$W/forge/repos_acme_widgets_branches_main.rc"
  rr_scan
  rr_scan
  rr_is_open "$key" || fail "guard: an unknown need must keep the request open"
  assert_equals 1 "$(rr_wake_count "req/t1: required-checks read failed")" "guard: the unknown need is reported once"
  # The guard's rollup read is cut by its limit.
  rr_world guard-blocked
  rr_task t1 7 "$H1"
  rr_scan
  printf '5\n' > "$W/forge/pr_7.sleep"
  rr_scan FM_REVIEW_REQUEST_FORGE_LIMIT=1
  rr_scan FM_REVIEW_REQUEST_FORGE_LIMIT=1
  rr_is_open "$key" || fail "guard: a blocked guard read must keep the request open"
  assert_equals 1 "$(rr_wake_count "req/t1: pull-request read blocked")" "guard: the blocked read is reported once"
  # The required checks cannot be read while a current success mark is present.
  rr_world guard-marked
  rr_task t1 7 "$H1"
  rr_scan
  rr_statuses "$H1" success "$RR_LOGIN"
  printf '1\n' > "$W/forge/repos_acme_widgets_branches_main.rc"
  rr_scan
  rr_is_open "$key" || fail "guard: an unknown need must keep the request open even with a mark"
  assert_equals 1 "$(rr_wake_count "req/t1: required-checks read failed")" "guard: the gap is written although a mark is present"
  [ -n "$(ls "$MAIN/state/review-requests/gaps" 2>/dev/null)" ] || fail "guard: the gap record must be on disk"
  pass "guard: unreadable or blocked checks keep the request open and are recorded once, even with a mark"
}

# Seam "Task list and cursor".
test_seam_listing_and_cursor() {
  local key n t start elapsed first
  # A listing that blocks past its limit; discovery still runs on the next pass.
  rr_world list-blocked
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan FM_REVIEW_REQUEST_TEST_DELAY=LIST=5 FM_REVIEW_REQUEST_LIST_LIMIT=1
  [ ! -e "$(rr_record "$key")" ] || fail "listing: a blocked listing must discover nothing"
  assert_equals 1 "$(rr_wake_count "task-list read blocked")" "listing: the blocked listing is reported once"
  rr_scan
  rr_is_open "$key" || fail "listing: the next pass must discover the ready task"

  # Open requests whose reads all block cannot starve a newly ready task.
  rr_world list-starve
  for n in 21 22 23; do rr_task "s$n" "$n" "$(rr_sha "s$n")"; done
  rr_scan
  for n in 21 22 23; do printf '20\n' > "$W/forge/pr_$n.sleep"; done
  rr_task t9 9 "$H1"
  start=$(date +%s)
  rr_scan FM_REVIEW_REQUEST_SCAN_BUDGET=8
  elapsed=$(( $(date +%s) - start ))
  rr_is_open "$(rr_test_key 9 "$H1")" || fail "listing: blocked open requests starved a newly ready task"
  [ "$elapsed" -le 14 ] || fail "listing: the pass ran ${elapsed}s, well past its budget"

  # A failed cursor write is reported once; the next pass resumes from the last
  # cursor written, and a cursor naming a task that is gone resumes at the next.
  rr_world cursor
  for t in t1 t2 t3; do rr_task "$t" "${t#t}" "$(rr_sha "$t")"; rr_pr "${t#t}" "$(rr_sha "$t")" "fm/$t" OPEN true; done
  mkdir -p "$MAIN/state/review-requests"
  printf 'req/t15\n' > "$MAIN/state/review-requests/.cursor"
  rr_reset_forge_calls
  rr_scan FM_REVIEW_REQUEST_TEST_CURSOR_FAIL=1
  first=$(grep '^pr_' "$W/forge/calls" | head -n 1)
  assert_equals pr_2 "$first" "cursor: a cursor naming a gone task resumes at the next task in order"
  assert_equals "req/t15" "$(cat "$MAIN/state/review-requests/.cursor")" "cursor: a failed write keeps the last cursor written"
  rr_reset_forge_calls
  rr_scan FM_REVIEW_REQUEST_TEST_CURSOR_FAIL=1
  first=$(grep '^pr_' "$W/forge/calls" | head -n 1)
  assert_equals pr_2 "$first" "cursor: the next pass resumes from the last cursor written"
  assert_equals 1 "$(rr_wake_count "main: cursor-write read failed")" "cursor: a failed cursor write is reported once"
  pass "task list and cursor: discovery keeps its half, and a failed cursor write resumes from the last one written"
}

# Hard limit: no change can lose a request.
test_limit_no_request_lost() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world keep-off off
  rr_task t1 7 "$H1"
  rr_scan
  rr_is_open "$key" || fail "keep: delivery off must still record the request"
  assert_equals 0 "$(rr_inbox_count rev "$key")" "keep: delivery off sends nothing"
  { printf 'deliver on\n'; rr_route_line; } > "$MAIN/config/review-route"
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "$key")" "keep: turning delivery on sends the kept request once"

  rr_world keep-failed
  rr_task t1 7 "$H1"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$W/send-fail.sh"
  chmod +x "$W/send-fail.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  rr_is_open "$key" || fail "keep: failed sends must keep the request"

  rr_world keep-route
  rr_task t1 7 "$H1"
  rr_scan
  rm -f "$MAIN/config/review-route"
  rr_scan
  [ -f "$(rr_record "$key")" ] || fail "keep: a route change must keep the ended request on disk"
  [ -f "$(rr_record "$key").log" ] || fail "keep: the request's history must be kept"
  pass "no request is lost: delivery off, failed sends and a route change all keep the record"
}

# Item 1: once the requesting mate's build finishes its own checks and freezes
# a commit for the required review, one request goes through main to the
# reviewing mate; an unfinished build is refused at each stage.
test_item1_frozen_commit_requested() {
  local RR_KIND=example/phone-review key body
  rr_world frozen
  key=$(rr_test_key 7 "$H1")
  # Still building: no pull request recorded yet.
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1"
  printf 'working [at=1700000000]: building the phone screens\n' > "$REQ/state/t1.status"
  rr_scan
  # A pull request is open, but no commit is frozen for the review.
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=$RR_URL7"
  rr_pr 7 "$H1" fm/t1 OPEN false IN_PROGRESS/
  rr_statuses "$H1"
  rr_scan
  # The commit is frozen while the build's own checks still run.
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=$RR_URL7" "pr_head=$H1"
  rr_scan
  [ ! -e "$(rr_record "$key")" ] || fail "item 1: an unfinished build must make no request"
  assert_equals 0 "$(rr_inbox_count rev "$key")" "item 1: an unfinished build sends nothing"
  rr_rev claim "$key" j1 >/dev/null 2>&1 && fail "item 1: an unfinished build's key must not be claimable"
  # Its own checks finish and it reports the frozen commit ready.
  rr_pr 7 "$H1" fm/t1
  printf 'done [at=1700000300]: PR %s\n' "$RR_URL7" >> "$REQ/state/t1.status"
  rr_scan
  rr_is_open "$key" || fail "item 1: the frozen commit should have one open request"
  assert_equals "req rev t1 $H1 $RR_KIND" \
    "$(rr_field_of "$key" requester) $(rr_field_of "$key" reviewer) $(rr_field_of "$key" task) $(rr_field_of "$key" head) $(rr_field_of "$key" kind)" \
    "item 1: the request names both mates, the task, the frozen head and the review kind"
  assert_equals 1 "$(rr_inbox_count rev "$key")" "item 1: the request reaches the reviewing mate's inbox in main"
  body=$(rr_inbox_body rev "Review request: $key") || fail "item 1: the request tells the reviewer how to claim it"
  assert_contains "$body" "Only the $RR_KIND mark from $RR_LOGIN on that head clears it" "item 1: the request names its proof"
  pass "item 1: a build that finished its checks and froze a commit gets one request; unfinished stages get none"
}

# Item 1: one durable record per repository, pull request, full commit and
# review kind; changing the repository or the review kind is another key.
test_item1_one_record_per_tuple() {
  local key kg kk pid
  rr_world tuple
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan & pid=$!
  rr_scan
  wait "$pid"
  rr_scan
  rr_scan
  assert_equals 1 "$(rr_records_for "$RR_REPO" 7 "$H1" "$RR_KIND")" "item 1: one record for the tuple after four passes"
  # The same pull request number and commit in another repository.
  { printf 'deliver on\n'; rr_route_line
    printf 'route requester=req reviewer=rev repo=github.com/acme/gadgets review=%s guard=%s login=%s\n' "$RR_KIND" "$RR_GUARD" "$RR_LOGIN"
  } > "$MAIN/config/review-route"
  ( RR_REPO=github.com/acme/gadgets; rr_protect; rr_task g1 7 "$H1" )
  kg=$(rr_test_key 7 "$H1" github.com/acme/gadgets)
  rr_scan
  rr_scan
  [ "$kg" != "$key" ] || fail "item 1: another repository must give another key"
  rr_is_open "$kg" || fail "item 1: the other repository's request should be open"
  rr_is_open "$key" || fail "item 1: the first request stays open beside it"
  assert_equals 1 "$(rr_records_for github.com/acme/gadgets 7 "$H1" "$RR_KIND")" "item 1: one record for the other repository"
  assert_equals 1 "$(rr_records_for "$RR_REPO" 7 "$H1" "$RR_KIND")" "item 1: still one record for the first"
  # The route's review kind changes for the first repository.
  { printf 'deliver on\n'; rr_route_line | sed "s#review=$RR_KIND#review=example/other-review#"
    printf 'route requester=req reviewer=rev repo=github.com/acme/gadgets review=%s guard=%s login=%s\n' "$RR_KIND" "$RR_GUARD" "$RR_LOGIN"
  } > "$MAIN/config/review-route"
  kk=$(rr_test_key 7 "$H1" "$RR_REPO" example/other-review)
  rr_scan
  rr_scan
  [ "$kk" != "$key" ] || fail "item 1: another review kind must give another key"
  rr_is_open "$kk" || fail "item 1: the new review kind's request should be open"
  rr_is_open "$key" && fail "item 1: the old review kind's request ends with its route"
  assert_equals 1 "$(rr_records_for "$RR_REPO" 7 "$H1" example/other-review)" "item 1: one record for the new kind"
  assert_equals 1 "$(rr_records_for "$RR_REPO" 7 "$H1" "$RR_KIND")" "item 1: the old kind's record is kept, not doubled"
  pass "item 1: one durable record per tuple, and a new repository or review kind is a new key"
}

# Item 1: the normal path, the existing watcher poll and a restart reach the
# same readiness check; the next real poll sends a request no notice named.
test_item1_one_readiness_on_every_path() {
  local key err
  key=$(rr_test_key 7 "$H1")
  # No wake and no notice: the next watcher poll sends the request.
  rr_world poll
  rr_task t1 7 "$H1"
  [ ! -e "$MAIN/state/.wake-queue" ] || fail "item 1: the fixture must start with no wake at all"
  rr_watch_poll
  rr_is_open "$key" || fail "item 1: the watcher's poll should record the request: $(tail -n 3 "$W/watch.err")"
  assert_equals 1 "$(rr_inbox_count rev "$key")" "item 1: the watcher's poll sends the request once"
  # A restart between the write and the send: the next poll sends it.
  rr_world poll-restart
  rr_task t1 7 "$H1"
  printf '#!/usr/bin/env bash\nkill -KILL "$(cat "$FM_RR_TEST_PIDFILE")"\nexit 1\n' > "$W/send-kill.sh"
  chmod +x "$W/send-kill.sh"
  # shellcheck disable=SC2016 # expanded by the inner shell
  rr_env FM_REVIEW_REQUEST_SEND="$W/send-kill.sh" FM_RR_TEST_PIDFILE="$W/scan.pid" \
    bash -c 'echo $$ > "$1"; exec bash "$2" scan' _ "$W/scan.pid" "$RR_CODE/bin/fm-review-request.sh" >/dev/null 2>&1 || true
  assert_equals 0 "$(rr_inbox_count rev "$key")" "item 1: the killed pass sent nothing"
  rr_watch_poll
  assert_equals 1 "$(rr_inbox_count rev "$key")" "item 1: the first poll after the restart sends the request"
  # One readiness check: a hold is refused with the same reason by a claim, a
  # reviewer start and the watcher's poll.
  rr_world poll-hold off
  rr_task t1 7 "$H1"
  rr_scan
  : > "$W/holds/t1"
  err=$(rr_rev claim "$key" j1 2>&1) && fail "item 1: a claim of a held task must be refused"
  assert_contains "$err" "withdrawn: held" "item 1: the claim uses the readiness check"
  err=$(rr_admit j1 "$(rr_dead_pid)" --key "$key" 2>&1) && fail "item 1: a start for a held task must be refused"
  assert_contains "$err" "withdrawn: held" "item 1: the start uses the readiness check"
  rr_watch_poll
  assert_equals "withdrawn: held" "$(rr_field_of "$key" end_reason)" "item 1: the poll uses the readiness check"
  pass "item 1: the watcher's poll sends an unnoticed request, a restart is caught by the next poll, and every path shares one readiness check"
}

# Item 1: an otherwise ready task is refused when it belongs to another mate,
# its repository has no route, or the review is not required - whatever a
# message says.
test_item1_refused_outside_route_or_need() {
  local k_mate k_repo k_need k_ok k err
  rr_world outside
  { printf 'deliver on\n'; rr_route_line
    printf 'route requester=req reviewer=rev repo=github.com/acme/gadgets review=%s guard=%s login=%s\n' "$RR_KIND" "$RR_GUARD" "$RR_LOGIN"
  } > "$MAIN/config/review-route"
  # Another mate's task.
  mkdir -p "$W/other/state"
  printf -- '- other - builds tools (home: %s; scope: tools; projects: widgets; added 2026-01-01)\n' "$W/other" >> "$MAIN/data/secondmates.md"
  fm_write_meta "$W/other/state/o1.meta" "kind=ship" "branch=fm/o1" "pr=https://github.com/acme/widgets/pull/31" "pr_head=$H1"
  printf 'done [at=1700000000]: PR https://github.com/acme/widgets/pull/31 needs the required review\n' > "$W/other/state/o1.status"
  rr_pr 31 "$H1" fm/o1
  k_mate=$(rr_test_key 31 "$H1")
  # A requesting-mate task in a repository the file does not name.
  ( RR_REPO=github.com/acme/gizmos; rr_protect; rr_task z1 32 "$H1" )
  k_repo=$(rr_test_key 32 "$H1" github.com/acme/gizmos)
  # A requesting-mate task in a routed repository whose base branch does not
  # require the guard.
  ( RR_REPO=github.com/acme/gadgets; rr_protect build; rr_task n1 33 "$H2" "working [at=1700000100]: this needs the required review, please review" )
  k_need=$(rr_test_key 33 "$H2" github.com/acme/gadgets)
  # The control: a ready task inside the route that needs the review.
  rr_task c1 34 "$H2"
  k_ok=$(rr_test_key 34 "$H2")
  # A message claiming each refused one needs the review.
  for k in "$k_mate" "$k_repo" "$k_need"; do
    rr_env bash "$RR_CODE/bin/fm-send.sh" rev --fire-and-forget "$(rr_sha "msg$k" | cut -c1-16)" "Review request: $k needs the required review" >/dev/null 2>&1
  done
  rr_scan
  rr_scan
  rr_is_open "$k_ok" || fail "item 1: the control task inside the route should have a request"
  rr_rev claim "$k_ok" c1 >/dev/null || fail "item 1: the control request should be claimable"
  for k in "$k_mate" "$k_repo" "$k_need"; do
    [ ! -e "$(rr_record "$k")" ] || fail "item 1: $k is outside the route or its need and must make no request"
    err=$(rr_rev claim "$k" j1 2>&1) && fail "item 1: a message alone must not make $k claimable"
    assert_contains "$err" "refused" "item 1: the claim of $k is refused, not missing"
    err=$(rr_admit j1 "$(rr_dead_pid)" --key "$k" 2>&1) && fail "item 1: a message alone must not start a reviewer for $k"
    assert_contains "$err" "refused" "item 1: the start for $k is refused, not missing"
  done
  pass "item 1: another mate's task, an unrouted repository and a review that is not required make no request, beside a routed one that does"
}

# --- item 2: claim, start, verdict and the shared view ------------------------

H3=$(rr_sha head-three)
URL7=https://github.com/acme/widgets/pull/7

rr_started() {  # <key> <job>: claimed, admitted and launched, its task record published
  rr_rev claim "$1" "$2" >/dev/null || fail "setup: the claim of $1 by $2 was refused"
  RECEIPT=$(rr_admit "$2" "$(rr_dead_pid)" --key "$1") || fail "setup: the start of $2 was refused"
  rr_rev launched "$RECEIPT" "tmux:fm-$2" || fail "setup: the receipt did not take its endpoint"
  rr_job_running "$2"
}

# Failure case: a manual review already reached the reviewing mate through another inbox.
test_row3_manual_review_adopted() {
  local key k2 out err claim
  rr_world row3
  rr_task t1 7 "$H1"
  key=$(rr_test_key 7 "$H1")
  rr_scan
  claim="$REV/state/review-claims/$key/claim"
  out=$(rr_admit m1 "$$" --review-of "$URL7") || fail "row 3: a manual start matching the open request should be adopted"
  [ -f "$out" ] || fail "row 3: the adopted start must write its launch receipt"
  assert_equals m1 "$(sed -n 's/^job=//p' "$claim")" "row 3: the adopted start holds the claim"
  assert_equals 1 "$(sed -n 's/^adopted=//p' "$claim")" "row 3: the claim records the adoption"
  rr_admit m2 "$$" --review-of "$URL7" >/dev/null 2>&1 && fail "row 3: a second manual start for the same head must be refused"
  rr_admit k1 "$$" --key "$key" >/dev/null 2>&1 && fail "row 3: a keyed start must not take an adopted request"
  assert_equals 1 "$(rr_receipts "$key")" "row 3: one reviewer start for the adopted request"
  rr_job_running m1
  rr_scan
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "row 3: the adopted reviewer is the request's reviewer"

  # Two candidate requests for one pull request: refused before any start.
  rr_world row3-ambiguous
  rr_task t1 7 "$H1"
  rr_scan
  k2=$(rr_test_key 7 "$H2")
  sed -e "s/^key=.*/key=$k2/" -e "s/^head=.*/head=$H2/" "$(rr_record "$key")" > "$(rr_record "$k2")"
  err=$(rr_admit m1 "$$" --review-of "$URL7" 2>&1 >/dev/null) && fail "row 3: two candidate requests must refuse the start"
  assert_contains "$err" "2 open requests name $URL7" "row 3: the refusal tells the reviewing mate what to resolve"
  [ ! -e "$REV/state/review-claims/$key/claim" ] || fail "row 3: an ambiguous start must claim nothing"
  assert_equals 0 "$(rr_receipts "$key")" "row 3: an ambiguous start must start nothing"
  # The one open request is not on the live head: also refused.
  rm -f "$(rr_record "$k2")"
  rr_pr 7 "$H2" fm/t1
  err=$(rr_admit m1 "$$" --review-of "$URL7" 2>&1 >/dev/null) && fail "row 3: a request not on the live head must refuse the start"
  assert_contains "$err" "not on the live head" "row 3: the stale match is named"
  # A manual start for a pull request with no request is an ordinary start.
  out=$(rr_admit m3 "$$" --review-of https://github.com/acme/widgets/pull/99) || fail "row 3: an ordinary manual start must still work"
  assert_equals "" "$out" "row 3: an ordinary manual start writes no receipt"
  pass "row 3: a matching manual start is adopted as the one reviewer; ambiguity refuses the start"
}

# Failure case: restart between claim, launch and receipt.
test_row4_restart_claim_launch_receipt() {
  local key out
  key=$(rr_test_key 7 "$H1")
  # Killed after the claim, before any receipt.
  rr_world row4-claim
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "row 4: the claim was refused"
  rr_scan
  assert_equals picked-up "$(rr_field_of "$key" phase)" "row 4: a claim with no start reads as picked up"
  rr_admit j2 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "row 4: another job must not start a claimed request"
  rr_admit j2 "$(rr_dead_pid)" --review-of "$URL7" >/dev/null 2>&1 && fail "row 4: a manual start must not take a claimed request"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "row 4: the claim's own job starts after the restart"

  # Killed after the receipt, before the endpoint was recorded: an endpoint may
  # have opened before its task record, so the reviewer is unknown.
  rr_world row4-receipt
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "row 4: the claim was refused"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "row 4: the start was refused"
  rr_scan
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "whether a reviewer runs is unknown")" "row 4: the reviewing mate is told once"
  rr_admit j2 "$(rr_dead_pid)" --review-of "$URL7" >/dev/null 2>&1 && fail "row 4: no other reviewer starts while one is unknown"
  out=$(rr_rev repair "$key" --release 2>&1) && fail "row 4: an unknown reviewer must not be released"
  assert_contains "$out" "unknown" "row 4: repair names the unknown reviewer"
  [ -f "$REV/state/review-claims/$key/claim" ] || fail "row 4: the claim must hold"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "row 4: the same job may start again"
  assert_equals 2 "$(rr_receipts "$key")" "row 4: each admitted start keeps its receipt"

  # Killed after the launch: the reviewer is reconciled from its record.
  rr_world row4-launch
  rr_task t1 7 "$H1"
  rr_scan
  rr_started "$key" j1
  rr_scan
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "row 4: the launched reviewer is found"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "row 4: a running reviewer must not start again"
  rr_admit j2 "$(rr_dead_pid)" --review-of "$URL7" >/dev/null 2>&1 && fail "row 4: no second reviewer for a running one"
  sleep 2
  rr_scan FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT=1
  [ -f "$REV/state/review-claims/$key/claim" ] || fail "row 4: nothing is released on a timeout"
  rr_rev repair "$key" --release >/dev/null 2>&1 && fail "row 4: a running reviewer must not be released"
  # Cleaned up: the reviewer has ended and the claim may be released.
  rr_job_cleaned j1
  rr_rev repair "$key" --release >/dev/null || fail "row 4: an ended reviewer's claim is released"
  pass "row 4: a restart after the claim, the receipt or the launch reconciles the one reviewer"
}

# Failure case: no pickup or stale progress.
test_row5_stall_escalates_once() {
  local k1 k2 k3
  rr_world row5
  rr_task t1 7 "$H1"
  rr_task t2 8 "$H2"
  k1=$(rr_test_key 7 "$H1") k2=$(rr_test_key 8 "$H2")
  rr_scan
  sleep 2
  rr_scan FM_REVIEW_REQUEST_PICKUP_STALL_LIMIT=1
  rr_scan FM_REVIEW_REQUEST_PICKUP_STALL_LIMIT=1
  assert_equals 1 "$(rr_inbox_count rev "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: requested")" "row 5: no pickup escalates once"
  assert_equals 1 "$(rr_wake_count "$k1: stall-requested")" "row 5: main is told once"
  rr_rev claim "$k1" j1 >/dev/null || fail "row 5: claim refused"
  rr_rev claim "$k2" j2 >/dev/null || fail "row 5: claim refused"
  mkdir -p "$MAIN/state/review-turns/waits"
  printf 'home=%s\ntask=j2\nreview_of=https://github.com/acme/widgets/pull/8\n' "$REV" > "$MAIN/state/review-turns/waits/rev--j2"
  rr_scan
  assert_equals waiting-capacity "$(rr_field_of "$k2" phase)" "row 5: a capacity wait is its own phase"
  sleep 2
  rr_task t3 9 "$H3"
  k3=$(rr_test_key 9 "$H3")
  rr_scan FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT=1
  rr_scan FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT=1
  assert_equals 1 "$(rr_inbox_count rev "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: picked-up")" "row 5: stale progress escalates once"
  assert_equals 0 "$(rr_inbox_count rev "$k2 (occurrence 1) for https://github.com/acme/widgets/pull/8 at head $H2 has stalled: waiting-capacity")" "row 5: a capacity wait is not a stall"
  assert_equals 1 "$(rr_inbox_count req "$k2 (occurrence 1) for https://github.com/acme/widgets/pull/8 at head $H2: waiting-capacity")" "row 5: the capacity wait is reported once"
  assert_equals 1 "$(rr_inbox_count rev "$k3")" "row 5: an unrelated request is still delivered"
  pass "row 5: each stall escalates once to the mate that owes the next action; a capacity wait is reported apart"
}

# Failure case: owner withdraws, replaces the commit, closes, holds or returns
# to draft - between delivery and claim, claim and start, start and verdict.
test_row6_recheck_claim_start_result() {
  local key new err
  key=$(rr_test_key 7 "$H1")
  rr_world row6-claim
  rr_task t1 7 "$H1"
  rr_scan
  rr_pr 7 "$H1" fm/t1 OPEN true
  rr_rev claim "$key" j1 >/dev/null 2>&1 && fail "row 6: a claim after a return to draft must be refused"
  rr_scan
  rr_scan
  assert_equals "withdrawn: draft" "$(rr_field_of "$key" end_reason)" "row 6: the scan ends it"
  assert_equals 1 "$(rr_inbox_count rev "$key (occurrence 1) for $URL7 at head $H1: requested")" "row 6: no redelivery after the change"

  rr_world row6-start
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "row 6: claim refused"
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=$URL7" "pr_head=$H2"
  rr_pr 7 "$H2" fm/t1
  rr_statuses "$H2"
  err=$(rr_admit j1 "$(rr_dead_pid)" --key "$key" 2>&1 >/dev/null) && fail "row 6: a start after the commit was replaced must be refused"
  assert_contains "$err" "refused" "row 6: the refusal is said"
  assert_equals 0 "$(rr_receipts "$key")" "row 6: nothing started"

  rr_world row6-result
  rr_task t1 7 "$H1"
  rr_scan
  rr_started "$key" j1
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=$URL7" "pr_head=$H2"
  rr_pr 7 "$H2" fm/t1
  rr_statuses "$H2"
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_scan
  new=$(rr_test_key 7 "$H2")
  assert_equals superseded "$(rr_field_of "$key" end_reason)" "row 6: the old head's request ends"
  rr_is_open "$new" || fail "row 6: the new head is a new request"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "row 6: the old head's mark sends no verdict"
  assert_contains "$(rr_show "$new")" "verdict: none" "row 6: the old verdict does not clear the new head"
  pass "row 6: a change between delivery, claim, start and verdict refuses the next step"
}

# Failure case: the requesting mate is offline at the verdict, or the guard rerun fails.
test_row7_verdict_offline_guard_fails() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world row7
  rr_task t1 7 "$H1"
  rr_scan
  rr_started "$key" j1
  rr_scan
  cat > "$W/send-req-offline.sh" <<SH
#!/usr/bin/env bash
[ "\$1" != req ] || exit 1
exec bash "$RR_CODE/bin/fm-send.sh" "\$@"
SH
  chmod +x "$W/send-req-offline.sh"
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-req-offline.sh"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-req-offline.sh"
  assert_equals marked "$(rr_field_of "$key" phase)" "row 7: the verdict is recorded while the requesting mate is offline"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "row 7: nothing reached the offline mate"
  rr_scan
  assert_equals 1 "$(rr_inbox_count req ": marked since")" "row 7: the verdict is recovered once the mate is back"
  assert_contains "$(rr_inbox_body req ": marked since")" "Result: https://example.invalid/result/$RR_LOGIN" "row 7: the verdict points at the result"
  assert_equals 1 "$(rr_receipts "$key")" "row 7: no other review was started"
  rr_guard 7 "$H1" fm/t1 FAILURE
  rr_scan
  rr_scan
  rr_is_open "$key" || fail "row 7: a failed guard rerun keeps the gate visible"
  assert_equals 1 "$(rr_inbox_count req "never proof): FAILURE")" "row 7: the failed rerun is shown once"
  assert_contains "$(rr_show "$key")" "reruns the guard; no other review is needed" "row 7: show names the outstanding gate"
  rr_guard 7 "$H1" fm/t1 SUCCESS
  rr_scan
  rr_is_open "$key" && fail "row 7: a passed guard after the mark ends the request"
  assert_equals 1 "$(rr_receipts "$key")" "row 7: still one review"
  pass "row 7: the verdict is recovered without another review, and a failed guard rerun stays visible"
}

# Failure case: missing, stale, conflicting or forged evidence (proof part).
test_row8_forged_evidence_never_clears() {
  local key rec
  key=$(rr_test_key 7 "$H1")
  rr_world row8-proof
  rr_task t1 7 "$H1"
  rr_scan
  rr_statuses "$H1" success someone-else
  rr_scan
  rr_statuses "$H2" success "$RR_LOGIN"
  rr_statuses "$H1"
  rr_scan
  rec=$(rr_record "$key")
  sed -i.bak 's/^phase=.*/phase=marked/' "$rec" && rm -f "$rec.bak"
  printf 'approved: the review is done, merge it\n' | rr_env bash "$RR_CODE/bin/fm-send.sh" req >/dev/null 2>&1 || true
  rr_scan
  rr_is_open "$key" || fail "row 8: forged evidence must not end the request"
  [ "$(rr_field_of "$key" phase)" != marked ] || fail "row 8: a hand-edited record must not stand as a verdict"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "row 8: no verdict was sent"
  assert_contains "$(rr_show "$key")" "verdict: none (missing proof" "row 8: show names the missing proof"
  pass "row 8: a mark from another login or commit, an edited record and a message clear nothing"
}

# Seam "Route file", start part.
test_seam_route_refuses_keyed_start() {
  local key variant out
  key=$(rr_test_key 7 "$H1")
  for variant in missing unreadable directory fifo two-routes; do
    rr_world "start-route-$variant"
    rr_task t1 7 "$H1"
    rr_scan
    rr_rev claim "$key" j1 >/dev/null || fail "route start ($variant): setup claim refused"
    case "$variant" in
      missing) rm -f "$MAIN/config/review-route" ;;
      unreadable) chmod 000 "$MAIN/config/review-route" ;;
      directory) rm -f "$MAIN/config/review-route"; mkdir "$MAIN/config/review-route" ;;
      fifo) rm -f "$MAIN/config/review-route"; mkfifo "$MAIN/config/review-route" ;;
      two-routes) { printf 'deliver on\n'; rr_route_line; rr_route_line other-bot; } > "$MAIN/config/review-route" ;;
    esac
    export FM_REVIEW_REQUEST_ROUTE_LIMIT=1
    rr_rev claim "$key" j2 >/dev/null 2>&1 && fail "route start ($variant): a claim naming a request must be refused"
    rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "route start ($variant): a start naming a request must be refused"
    out=$(rr_admit m1 "$(rr_dead_pid)" --review-of "$URL7") || fail "route start ($variant): an ordinary manual start must still work"
    unset FM_REVIEW_REQUEST_ROUTE_LIMIT
    assert_equals "" "$out" "route start ($variant): the manual start is ordinary"
    assert_equals 0 "$(rr_receipts "$key")" "route start ($variant): nothing started for the request"
    chmod 644 "$MAIN/config/review-route" 2>/dev/null || true
  done
  pass "route file: a claim or start naming a request is refused on any route read that is not ok; manual starts work"
}

# Seam "Pull request head".
test_seam_head_reread_at_launch() {
  local key variant r
  key=$(rr_test_key 7 "$H1")
  for variant in moved missing raises blocks; do
    rr_world "head-$variant"
    rr_task t1 7 "$H1"
    rr_scan
    rr_rev claim "$key" j1 >/dev/null || fail "head ($variant): setup claim refused"
    case "$variant" in
      moved) rr_pr 7 "$H2" fm/t1 ;;
      missing) printf '404\n' > "$W/forge/pr_7.rc" ;;
      raises) printf '1\n' > "$W/forge/pr_7.rc" ;;
      blocks) printf '5\n' > "$W/forge/pr_7.sleep" ;;
    esac
    FM_REVIEW_REQUEST_FORGE_LIMIT=1 rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 \
      && fail "head ($variant): the start must be refused"
    assert_equals 0 "$(rr_receipts "$key")" "head ($variant): no receipt"
  done
  rr_world head-ok
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "head: setup claim refused"
  r=$(rr_admit j1 "$(rr_dead_pid)" --key "$key") || fail "head: a current head must be admitted"
  grep -qx "head=$H1" "$r" || fail "head: the receipt must carry the head read under the lock"
  pass "pull request head: moved, missing, raising or blocking at the re-read refuses the start"
}

# Seam "Show".
test_seam_show_live_head() {
  local key out i
  key=$(rr_test_key 7 "$H1")
  rr_world show
  rr_task t1 7 "$H1"
  rr_scan
  rr_statuses "$H1" success "$RR_LOGIN"
  assert_contains "$(rr_show "$key")" "verdict: reviewed" "show: a mark on the live head is shown"
  rr_pr 7 "$H2" fm/t1
  out=$(rr_show "$key")
  assert_contains "$out" "verdict: none" "show: after the head moves, no verdict"
  [[ "$out" != *"verdict: reviewed"* ]] || fail "show: no verdict for a head that is not live"
  rr_pr 7 "$H1" fm/t1
  ( for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      sed "s/^phase=.*/phase=p$i/" "$(rr_record "$key")" > "$W/rec.tmp" && mv -f "$W/rec.tmp" "$(rr_record "$key")"
    done ) &
  for i in 1 2 3 4 5; do
    out=$(rr_show "$key")
    [ "$(printf '%s\n' "$out" | grep -c '^phase: ')" = 1 ] || fail "show: one record read gives one phase"
    case "$out" in *"phase: p"*) [[ "$out" == *"view: "*": $(printf '%s\n' "$out" | sed -n 's/^phase: //p') since"* ]] || fail "show: the view and the phase come from one read" ;; esac
  done
  wait
  pass "show: a verdict only for the mark on the live head, from one whole record read"
}

# Seam "the PR 139 test at lines 769-781": a request-naming start after the
# route file is removed is refused (that test asserted it succeeds).
test_route_removed_keyed_start_refused() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world route-removed
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "route removed: setup claim refused"
  rm -f "$MAIN/config/review-route"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "route removed: the start naming the request must be refused"
  assert_equals 0 "$(rr_receipts "$key")" "route removed: nothing started"
  pass "route removed: a start naming a claimed request is refused"
}

# Hard limit: one reviewer per change.
test_limit_one_reviewer_per_change() {
  local key p1 p2 n
  key=$(rr_test_key 7 "$H1")
  rr_world one-reviewer
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "one reviewer: claim refused"
  rr_admit j1 "$$" --key "$key" > "$W/a1" 2>/dev/null & p1=$!
  rr_admit j1 "$$" --key "$key" > "$W/a2" 2>/dev/null & p2=$!
  wait "$p1" || true
  wait "$p2" || true
  assert_equals 1 "$(rr_receipts "$key")" "one reviewer: two starts at once admit one"
  rr_admit m1 "$$" --review-of "$URL7" >/dev/null 2>&1 && fail "one reviewer: a manual start beside a keyed one must be refused"
  rr_rev claim "$key" j2 >/dev/null 2>&1 && fail "one reviewer: a second claim must be refused"
  n=$(rr_receipts "$key")
  assert_equals 1 "$n" "one reviewer: still one start"
  pass "one reviewer per change: concurrent, manual and second claims admit only one"
}

# Hard limit: only the review mark clears.
test_limit_only_mark_clears() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world only-mark
  rr_task t1 7 "$H1"
  rr_scan
  rr_statuses "$H1" failure "$RR_LOGIN"
  rr_scan
  assert_equals changes-needed "$(rr_field_of "$key" phase)" "only mark: a failure mark asks for changes"
  rr_is_open "$key" || fail "only mark: changes needed does not clear"
  rr_statuses "$H1" success "$RR_LOGIN" failure "$RR_LOGIN"
  rr_scan
  assert_equals marked "$(rr_field_of "$key" phase)" "only mark: the newest mark from the login counts"
  assert_equals 1 "$(rr_inbox_count req ": marked since")" "only mark: the verdict is sent on the mark"
  rr_world only-mark-guard
  rr_task t1 7 "$H1"
  rr_scan
  rr_guard 7 "$H1" fm/t1 SUCCESS
  rr_scan
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "only mark: a passed guard without the mark sends no verdict"
  pass "only the review mark from the route's login on the head gives a verdict"
}

# Hard limit: no start for a repository or route the configuration does not name.
test_limit_unrouted_repo_refused() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world unrouted
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "unrouted: setup claim refused"
  printf 'deliver on\nroute requester=req reviewer=rev repo=github.com/acme/other review=%s guard=%s login=%s\n' \
    "$RR_KIND" "$RR_GUARD" "$RR_LOGIN" > "$MAIN/config/review-route"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "unrouted: a start for an unrouted repository must be refused"
  rr_world unrouted-home
  rr_task t1 7 "$H1"
  rr_scan
  rr_env FM_HOME="$REQ" bash "$RR_CODE/bin/fm-review-request.sh" claim "$key" j1 >/dev/null 2>&1 \
    && fail "unrouted: a home that is not the route's reviewer must not claim"
  assert_equals 0 "$(rr_receipts "$key")" "unrouted: nothing started"
  pass "a start for a repository or a home the route does not name is refused"
}

# Hard limit: no start for a commit that is not the pull request's current head.
test_limit_not_current_head_refused() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world not-current
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "not current: setup claim refused"
  rr_pr 7 "$H3" fm/t1
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "not current: a start for a head that is not current must be refused"
  assert_equals 0 "$(rr_receipts "$key")" "not current: nothing started"
  pass "a start for a commit that is not the current head is refused"
}

# The shared view: both mates see the same head, owner, timestamps and next action.
test_shared_view_same_for_both() {
  local key phase a b
  key=$(rr_test_key 7 "$H1")
  rr_world shared
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "shared: claim refused"
  rr_scan
  RECEIPT=$(rr_admit j1 "$(rr_dead_pid)" --key "$key") || fail "shared: start refused"
  rr_rev launched "$RECEIPT" tmux:fm-j1
  rr_job_running j1
  rr_scan
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_scan
  for phase in requested picked-up reviewer-started marked; do
    a=$(rr_inbox_body rev "$key (occurrence 1) for $URL7 at head $H1: $phase since") || fail "shared: the reviewing mate has no $phase view"
    b=$(rr_inbox_body req "$key (occurrence 1) for $URL7 at head $H1: $phase since") || fail "shared: the requesting mate has no $phase view"
    [[ "$a" == "$b"* ]] || fail "shared: the $phase views differ: '$a' / '$b'"
    assert_contains "$b" "next action owed by" "shared: the $phase view names who owes the next action"
  done
  assert_equals "view: $b" "$(rr_show "$key" | grep '^view: ')" "shared: show prints the same view"
  pass "shared view: both mates get the same head, owner, timestamps and next action as show"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
else
  fm_test_run \
    test_row1_lost_wake_buried_update \
    test_row2_lost_receipt_concurrent_restart \
    test_row6_withdraw_before_dispatch \
    test_row8_evidence_readiness \
    test_seam_route_final_pass \
    test_seam_guard_unknown_recorded_first \
    test_seam_listing_and_cursor \
    test_limit_no_request_lost \
    test_item1_frozen_commit_requested \
    test_item1_one_record_per_tuple \
    test_item1_one_readiness_on_every_path \
    test_item1_refused_outside_route_or_need \
    test_row3_manual_review_adopted \
    test_row4_restart_claim_launch_receipt \
    test_row5_stall_escalates_once \
    test_row6_recheck_claim_start_result \
    test_row7_verdict_offline_guard_fails \
    test_row8_forged_evidence_never_clears \
    test_seam_route_refuses_keyed_start \
    test_seam_head_reread_at_launch \
    test_seam_show_live_head \
    test_route_removed_keyed_start_refused \
    test_limit_one_reviewer_per_change \
    test_limit_only_mark_clears \
    test_limit_unrouted_repo_refused \
    test_limit_not_current_head_refused \
    test_shared_view_same_for_both
fi
