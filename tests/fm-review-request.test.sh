#!/usr/bin/env bash
# tests/fm-review-request.test.sh - a required review is found from durable
# facts, kept as one request and delivered once, and every read that is not a
# fresh, successful answer starts, sends and clears nothing.
#
# Each case is named after the spec row it proves (its failure cases and its
# table of seams), and each test_probe_ case after one variant of the rule at
# every seam. Name cases as arguments to run only those. FM_REVIEW_REQUEST_CODE_ROOT runs them against another
# version's copy of the code.
set -u

# shellcheck source=tests/review-request-fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/review-request-fixtures.sh"

H1=$(rr_sha head-one)
H2=$(rr_sha head-two)
RR_URL7=https://github.com/acme/widgets/pull/7

# The seam "the earlier build's test that required the opposite" and the hard limits for an
# unrouted repository and a head that is not current start the reviewer
# through the real bin/fm-spawn.sh, in tests/fm-review-request-replay.test.sh.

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
  assert_equals 5 "$(rr_owed_attempts "$key" requested)" "row 2: one attempt a pass, on the same delivery id"
  assert_equals 1 "$(rr_wake_count "not delivered to rev after")" "row 2: a delivery past its bound is reported exactly once"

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
  [ -n "$(rr_field_of "$key" sent_at)" ] || fail "row 2: the request is marked sent only once its receipt came back"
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
  rr_in_repo github.com/acme/gadgets rr_protect
  rr_in_repo github.com/acme/gadgets rr_task g1 7 "$H1"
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
  # shellcheck disable=SC2016 # expanded by the script it writes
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
  rr_in_repo github.com/acme/gizmos rr_protect
  rr_in_repo github.com/acme/gizmos rr_task z1 32 "$H1"
  k_repo=$(rr_test_key 32 "$H1" github.com/acme/gizmos)
  # A requesting-mate task in a routed repository whose base branch does not
  # require the guard.
  rr_in_repo github.com/acme/gadgets rr_protect build
  rr_in_repo github.com/acme/gadgets rr_task n1 33 "$H2" "working [at=1700000100]: this needs the required review, please review"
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

  # Two candidate requests for one pull request, neither on the live head:
  # refused before any start, with the question put to the reviewing mate.
  rr_world row3-ambiguous
  rr_task t1 7 "$H1"
  rr_scan
  k2=$(rr_test_key 7 "$H2")
  sed -e "s/^key=.*/key=$k2/" -e "s/^head=.*/head=$H2/" "$(rr_record "$key")" > "$(rr_record "$k2")"
  rr_pr 7 "$H3" fm/t1
  err=$(rr_admit m1 "$$" --review-of "$URL7" 2>&1 >/dev/null) && fail "row 3: candidates on other heads must refuse the start"
  assert_contains "$err" "2 open request(s) name $URL7 on a head other than the live $H3" "row 3: the refusal tells the reviewing mate what to resolve"
  [ ! -e "$REV/state/review-claims/$key/claim" ] || fail "row 3: an ambiguous start must claim nothing"
  assert_equals 0 "$(rr_receipts "$key")" "row 3: an ambiguous start must start nothing"
  # A manual start in a routed repository with no request still runs, and
  # leaves a receipt with the head it read, so no request is sent for it later.
  rr_pr 99 "$H2" fm/other
  out=$(rr_admit m3 "$$" --review-of https://github.com/acme/widgets/pull/99) || fail "row 3: an ordinary manual start must still work"
  [ -f "$out" ] && grep -qx "key=$(rr_test_key 99 "$H2")" "$out" || fail "row 3: a manual start where a route exists leaves its receipt"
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
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "row 4: not even the claiming job starts while its reviewer is unknown"
  assert_equals 1 "$(rr_receipts "$key")" "row 4: the refused start wrote no receipt"
  rr_rev repair "$key" --release --endpoint-gone >/dev/null || fail "row 4: the reviewing mate settles it under the lock"
  rr_rev claim "$key" j1 >/dev/null || fail "row 4: the settled request is claimed again"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "row 4: once settled, the claim's job starts"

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
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  assert_equals 0 "$(rr_inbox_count rev "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: requested")" "row 5: one window gives a re-wake, not an escalation"
  [ -n "$(rr_field_of "$k1" rewake_at)" ] || fail "row 5: one window with no pickup re-wakes the request"
  sleep 2
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  rr_scan FM_REVIEW_REQUEST_TEST_PICKUP=2
  assert_equals 1 "$(rr_inbox_count rev "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: requested")" "row 5: no pickup escalates once, after the re-wake"
  assert_equals 1 "$(rr_inbox_count req "$k1 (occurrence 1) for $URL7 at head $H1 has stalled: requested")" "row 5: the escalation is shown to both mates"
  assert_equals 1 "$(rr_wake_count "$k1: stall-requested")" "row 5: main is told once"
  rr_rev claim "$k1" j1 >/dev/null || fail "row 5: claim refused"
  rr_rev claim "$k2" j2 >/dev/null || fail "row 5: claim refused"
  mkdir -p "$MAIN/state/review-turns/waits"
  printf 'home=%s\ntask=j2\nreview_of=https://github.com/acme/widgets/pull/8\ndeferred_at=%s\n' "$REV" "$(date +%s)" > "$MAIN/state/review-turns/waits/rev--j2"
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
  # The passed rerun is shown on its own too, and the requesting mate merges.
  assert_equals 1 "$(rr_inbox_count req "never proof): SUCCESS")" "row 7: the passed rerun is shown separately"
  assert_contains "$(rr_inbox_body req "never proof): SUCCESS")" "next action owed by req: req merges" "row 7: the requesting mate still merges"
  ! grep -q 'merge' "$W/forge/argv" || fail "row 7: nothing here merges the pull request"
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
    if [ "$variant" = missing ]; then
      assert_equals "" "$out" "route start ($variant): with no route file the manual start is ordinary"
    else
      [ -f "$out" ] && grep -qx 'key=' "$out" && grep -qx "pr_url=$URL7" "$out" \
        || fail "route start ($variant): an unreadable route still leaves the manual start's receipt"
    fi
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
    # The readiness read inside the admission sees the head unchanged; only
    # the last read, after the claim and the receipt, sees the change.
    rr_head_after_readiness "$variant"
    FM_REVIEW_REQUEST_FINAL_HEAD_LIMIT=1 rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 \
      && fail "head ($variant): the start must be refused"
    assert_equals 1 "$(grep -c '^pr_7 FINAL_HEAD$' "$W/forge/seams")" "head ($variant): the head was read again after readiness"
    r=$(grep -lx "key=$key" "$REV/state/review-launches"/* 2>/dev/null | head -n 1)
    [ -n "$r" ] && grep -q '^refused=' "$r" || fail "head ($variant): the receipt written before the last read is marked refused"
    rr_scan
    [ "$(rr_field_of "$key" phase)" != reviewer-started ] || fail "head ($variant): a refused start is no reviewer"
  done
  rr_world head-ok
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "head: setup claim refused"
  r=$(rr_admit_line j1 "$(rr_dead_pid)" --key "$key") || fail "head: a current head must be admitted"
  assert_equals "$H1" "$(printf '%s' "$r" | cut -f2)" "head: admit hands the spawn the head it read last"
  grep -qx "head_read=$H1" "${r%%$'\t'*}" && grep -q '^head_read_at=.' "${r%%$'\t'*}" \
    || fail "head: the receipt carries the head read last and its time"
  pass "pull request head: moved, missing, raising or blocking at the last read refuses the start"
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
      sed -e "s/^phase=.*/phase=p$i/" -e "s/^phase_at=.*/phase_at=at$i/" "$(rr_record "$key")" > "$W/rec.tmp" && mv -f "$W/rec.tmp" "$(rr_record "$key")"
    done ) &
  for i in 1 2 3 4 5; do
    out=$(rr_show "$key")
    [ "$(printf '%s\n' "$out" | grep -c '^phase: ')" = 1 ] || fail "show: one record read gives one phase"
    case "$out" in *"phase: p"*) [ "at$(printf '%s\n' "$out" | sed -n 's/^phase: p//p')" = "$(printf '%s\n' "$out" | sed -n 's/^phase since: //p')" ] || fail "show: the phase and its time come from one read" ;; esac
  done
  wait
  pass "show: a verdict only for the mark on the live head, from one whole record read"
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
  # A status from the route's login on the head under another context.
  rr_world only-mark-context
  rr_task t1 7 "$H1"
  rr_scan
  printf '[{"context":"example/other","state":"success","creator":{"login":"%s"},"target_url":"https://example.invalid/other"}]\n' "$RR_LOGIN" \
    > "$W/forge/repos_acme_widgets_commits_${H1}_statuses.json"
  rr_scan
  rr_is_open "$key" || fail "only mark: another context from the login must not clear"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "only mark: another context sends no verdict"
  assert_contains "$(rr_show "$key")" "verdict: none (missing proof" "only mark: show finds no proof in another context"
  pass "only the review mark from the route's login on the head gives a verdict"
}

# --- one probe per variant of the rule at every seam --------------------------
# Each fails at the build before this round of fixes on its own assertion.

# Head: the last read is after the claim and the receipt (see the head seam);
# a push after it ends the old request and the old mark clears nothing new.

# Restart: once a receipt exists, nothing starts for any job until the
# actual reviewer is found or the reviewing mate settles it.
test_probe_unknown_blocks_every_job() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-unknown
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "probe: setup claim refused"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null || fail "probe: setup start refused"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "probe: the claiming job must not start again while its reviewer is unknown"
  assert_equals 1 "$(rr_receipts "$key")" "probe: one receipt only"
  pass "probe: an unknown reviewer holds every job, the claiming one included"
}

# One admission lock: a request opened again on the same key sees a reviewer
# still running from its earlier opening.
test_probe_reopened_sees_earlier_reviewer() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-reopen
  rr_task t1 7 "$H1"
  rr_scan
  rr_started "$key" j1
  { printf 'deliver on\n'; rr_route_line new-bot; } > "$MAIN/config/review-route"
  rr_scan
  assert_equals 2 "$(rr_field_of "$key" occurrence)" "probe: the route change reopened the key"
  assert_equals 0 "$(rr_inbox_count rev "$key (occurrence 2) for $URL7 at head $H1: requested")" "probe: no request is delivered while the earlier reviewer runs"
  rr_rev claim "$key" j2 >/dev/null 2>&1 || true
  rr_admit j2 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && fail "probe: a second reviewer must not start beside the earlier opening's"
  assert_equals 1 "$(rr_receipts "$key")" "probe: one reviewer for the key"
  pass "probe: a reopened request finds the reviewer still running from its earlier opening"
}

# Manual start where a route exists: a receipt under the lock, adopted by the
# scan before anything is delivered for the key.
test_probe_manual_before_discovery() {
  local key out
  key=$(rr_test_key 7 "$H1")
  rr_world probe-manual
  rr_task t1 7 "$H1"
  out=$(rr_admit m1 "$$" --review-of "$URL7") || fail "probe: the manual start was refused"
  [ -n "$out" ] && grep -qx "key=$key" "$out" && grep -qx "head_read=$H1" "$out" || fail "probe: the manual start left no receipt with the head it read"
  rr_job_running m1
  rr_scan
  assert_equals 0 "$(rr_inbox_count rev "Review request: $key")" "probe: nothing is delivered for a key whose reviewer runs"
  assert_equals reviewer-started "$(rr_field_of "$key" phase)" "probe: the scan adopts the manual reviewer"
  pass "probe: a manual review started before discovery is adopted, not doubled"
}

# Manual start whose route file cannot be read: it runs and leaves a receipt
# with no key, and the scan adopts it once the route is back.
test_probe_manual_route_unreadable() {
  local key out
  key=$(rr_test_key 7 "$H1")
  rr_world probe-manual-unreadable
  rr_task t1 7 "$H1"
  chmod 000 "$MAIN/config/review-route"
  out=$(rr_admit m1 "$$" --review-of "$URL7") || fail "probe: the manual start must still run"
  chmod 644 "$MAIN/config/review-route"
  [ -n "$out" ] && grep -qx "pr_url=$URL7" "$out" || fail "probe: the start left no receipt although it could"
  rr_job_running m1
  rr_scan
  assert_equals 0 "$(rr_inbox_count rev "Review request: $key")" "probe: the scan adopts the receipt before delivering"
  pass "probe: a manual start during a route outage leaves a receipt the scan adopts"
}

# No route: an ordinary start takes no lock and writes no folder or receipt.
test_probe_no_route_no_lock() {
  local out
  rr_world probe-no-route
  rm -f "$MAIN/config/review-route"
  mkdir -p "$REV/state/review-claims/.admit.lock"
  printf '%s\n' "$$" > "$REV/state/review-claims/.admit.lock/pid"
  out=$(FM_REVIEW_REQUEST_ADMIT_LOCK_LIMIT=1 rr_admit m1 "$$" --review-of "$URL7") || fail "probe: an ordinary start with no route was refused"
  assert_equals "" "$out" "probe: no receipt with no route"
  rm -rf "$REV/state/review-claims"
  rr_admit m1 "$$" --review-of "$URL7" >/dev/null || fail "probe: the second ordinary start was refused"
  [ ! -e "$REV/state/review-claims" ] && [ ! -e "$REV/state/review-launches" ] || fail "probe: an ordinary start with no route made folders"
  pass "probe: with no route an ordinary start takes no lock and writes nothing"
}

# Identity: two spellings of one repository are two routes for it; one route
# in another spelling still names the repository.
test_probe_repository_spelling() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-spelling
  rr_task t1 7 "$H1"
  { printf 'deliver on\n'; rr_route_line; rr_route_line | sed 's#acme/widgets#Acme/Widgets#'; } > "$MAIN/config/review-route"
  rr_scan
  [ ! -e "$(rr_record "$key")" ] || fail "probe: a file naming one repository twice must be refused whole"
  assert_equals 1 "$(rr_wake_count "two routes for one repository")" "probe: the refusal is reported"
  { printf 'deliver on\n'; rr_route_line | sed 's#acme/widgets#Acme/Widgets#'; } > "$MAIN/config/review-route"
  rr_scan
  rr_is_open "$key" || fail "probe: a route in another spelling names the same repository and key"
  pass "probe: repositories compare in one canonical form"
}

# Identity: a keyed start needs the brief's and the task's current pull
# request to be the key's.
test_probe_keyed_start_identity() {
  local key err
  key=$(rr_test_key 7 "$H1")
  rr_world probe-identity
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "probe: setup claim refused"
  err=$(rr_admit j1 "$(rr_dead_pid)" --key "$key" --review-of https://github.com/acme/widgets/pull/8 2>&1) \
    && fail "probe: a brief naming another pull request must be refused"
  assert_contains "$err" "the brief's pull request" "probe: the brief's pull request is named"
  err=$(rr_admit j1 "$(rr_dead_pid)" --key "$key" --review-of '' 2>&1) && fail "probe: a brief naming no pull request must be refused"
  # The task now records another pull request that has the same head.
  fm_write_meta "$REQ/state/t1.meta" "kind=ship" "branch=fm/t1" "pr=https://github.com/acme/widgets/pull/8" "pr_head=$H1"
  rr_pr 8 "$H1" fm/t1
  err=$(rr_admit j1 "$(rr_dead_pid)" --key "$key" 2>&1) && fail "probe: a task now on another pull request must be refused"
  assert_equals 0 "$(rr_receipts "$key")" "probe: nothing started"
  pass "probe: a keyed start is admitted only for the key's own repository and pull request"
}

# Notices: a verdict owed to a mate who cannot be reached stays owed and is
# delivered with its link, even when the guard is already green.
test_probe_verdict_owed_when_guard_green() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-owed-verdict
  rr_task t1 7 "$H1"
  rr_scan
  rr_started "$key" j1
  rr_scan
  printf '#!/usr/bin/env bash\n[ "$1" != req ] || exit 1\nexec bash %q "$@"\n' "$RR_CODE/bin/fm-send.sh" > "$W/send-req-off.sh"
  chmod +x "$W/send-req-off.sh"
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_guard 7 "$H1" fm/t1 SUCCESS
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-req-off.sh"
  rr_is_open "$key" && fail "probe: the reviewed request ends"
  assert_contains "$(rr_show "$key")" "owed: marked/SUCCESS to req" "probe: the verdict stays owed and visible"
  rr_scan
  rr_scan
  assert_contains "$(rr_inbox_body req ": marked since")" "Result: https://example.invalid/result/$RR_LOGIN" "probe: the owed verdict reaches the mate with its link"
  pass "probe: an owed verdict outlives the end of its request"
}

# Notices: a crash after a send but before its record resends on the same
# delivery id, and an ended request still tells both mates.
test_probe_crash_after_send() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-crash
  rr_task t1 7 "$H1"
  printf '#!/usr/bin/env bash\nbash %q "$@" >/dev/null 2>&1\nkill -KILL "$(cat "$FM_RR_TEST_PIDFILE")"\n' "$RR_CODE/bin/fm-send.sh" > "$W/send-crash.sh"
  chmod +x "$W/send-crash.sh"
  # shellcheck disable=SC2016 # expanded by the inner shell
  rr_env FM_REVIEW_REQUEST_SEND="$W/send-crash.sh" FM_RR_TEST_PIDFILE="$W/scan.pid" \
    bash -c 'echo $$ > "$1"; exec bash "$2" scan' _ "$W/scan.pid" "$RR_CODE/bin/fm-review-request.sh" >/dev/null 2>&1 || true
  assert_equals 1 "$(rr_inbox_count rev "Review request: $key")" "probe: the send landed before the crash"
  rr_pr 7 "$H1" fm/t1 CLOSED
  rr_scan
  rr_scan
  rr_scan
  assert_equals 1 "$(rr_inbox_count rev "Review request: $key")" "probe: the resend landed on the same inbox record"
  assert_equals 1 "$(rr_inbox_count rev "has ended: withdrawn: closed")" "probe: the reviewing mate is told the end"
  assert_equals 1 "$(rr_inbox_count req "has ended: withdrawn: closed")" "probe: the requesting mate is told the end"
  pass "probe: a crash between send and record never marks a mate told"
}

# Notices: rerouting never drops a notice still owed.
test_probe_reroute_keeps_owed() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-reroute
  rr_task t1 7 "$H1"
  rr_scan
  printf '#!/usr/bin/env bash\nexit 1\n' > "$W/send-fail.sh"
  chmod +x "$W/send-fail.sh"
  { printf 'deliver on\n'; rr_route_line new-bot; } > "$MAIN/config/review-route"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  { printf 'deliver on\n'; rr_route_line other-bot; } > "$MAIN/config/review-route"
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-fail.sh"
  rr_scan
  rr_scan
  rr_scan
  rr_scan
  assert_equals 1 "$(rr_inbox_count req "(occurrence 1) for $URL7 at head $H1 has ended: route-changed")" "probe: the first opening's end still reaches the requesting mate"
  assert_equals 1 "$(rr_inbox_count rev "(occurrence 2) for $URL7 at head $H1 has ended: route-changed")" "probe: the second opening's end reaches the reviewing mate"
  pass "probe: owed notices survive a reroute"
}

# Guard: a missing check list is unknown, even with a success mark present.
test_probe_missing_rollup_unknown() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-rollup
  rr_task t1 7 "$H1"
  rr_scan
  printf '{"state":"OPEN","isDraft":false,"headRefOid":"%s","headRefName":"fm/t1","baseRefName":"main"}\n' "$H1" > "$W/forge/pr_7.json"
  rr_statuses "$H1" success "$RR_LOGIN"
  rr_scan
  rr_is_open "$key" || fail "probe: a missing check list must keep the request open"
  [ "$(rr_field_of "$key" phase)" != marked ] || fail "probe: no verdict from a pass whose check list is missing"
  assert_equals 0 "$(rr_inbox_count req ": marked since")" "probe: no verdict is sent"
  assert_equals 1 "$(rr_wake_count "req/t1: checks read missing")" "probe: the missing list is reported once"
  pass "probe: a missing check list is unknown, never a pass"
}

# Guard: of two guard runs on the head the newest counts; runs that cannot be
# ordered are unknown.
test_probe_guard_newest_run() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-guard-runs
  rr_task t1 7 "$H1"
  rr_scan
  rr_statuses "$H1" success "$RR_LOGIN"
  cat > "$W/forge/pr_7.json" <<JSON
{"state":"OPEN","isDraft":false,"headRefOid":"$H1","headRefName":"fm/t1","baseRefName":"main","statusCheckRollup":[
 {"__typename":"CheckRun","name":"$RR_GUARD","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"},
 {"__typename":"CheckRun","name":"$RR_GUARD","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T01:00:00Z"},
 {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"}]}
JSON
  rr_scan
  rr_is_open "$key" || fail "probe: an older passing guard run must not end the request"
  assert_equals FAILURE "$(rr_field_of "$key" guard_state)" "probe: the newest guard run counts"
  sed -i.bak 's/"startedAt":"2026-01-01T01:00:00Z"//; s/,}/}/' "$W/forge/pr_7.json" && rm -f "$W/forge/pr_7.json.bak"
  rr_scan
  rr_is_open "$key" || fail "probe: guard runs that cannot be ordered keep the request open"
  assert_equals 1 "$(rr_wake_count "req/t1: guard read failed")" "probe: the unordered runs are reported once"
  pass "probe: the current guard run is the newest; unordered runs are unknown"
}

# Show: no verdict view or link before the current route's login's mark is
# read fresh on the live head; owed notices are listed.
test_probe_show_withholds_unproven() {
  local key rec out
  key=$(rr_test_key 7 "$H1")
  rr_world probe-show
  rr_task t1 7 "$H1"
  rr_scan
  rec=$(rr_record "$key")
  sed -i.bak -e 's/^phase=.*/phase=marked/' -e 's#^result_url=.*#result_url=https://example.invalid/forged#' "$rec" && rm -f "$rec.bak"
  out=$(rr_show "$key")
  assert_not_contains "$out" "example.invalid/forged" "probe: show prints no stored result before proof"
  assert_not_contains "$out" "phase: marked" "probe: show prints no stored verdict phase before proof"
  # A record saying another login posts the mark is not believed.
  sed -i.bak 's/login=review-bot/login=someone-else/' "$rec" && rm -f "$rec.bak"
  rr_statuses "$H1" success someone-else
  out=$(rr_show "$key")
  assert_contains "$out" "verdict: none (missing proof: no $RR_KIND mark from $RR_LOGIN" "probe: show uses the current route's login"
  pass "probe: show gives a verdict and link only from a fresh read of the mark"
}

# Reads: a receipt that cannot be read is unknown, never "none".
test_probe_unreadable_receipt() {
  local key f
  key=$(rr_test_key 7 "$H1")
  rr_world probe-receipt-read
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "probe: setup claim refused"
  mkdir -p "$REV/state/review-launches"
  f="$REV/state/review-launches/x1.1.1"
  printf 'schema=fm-review-request.v1\nkey=%s\noccurrence=1\njob=x1\nendpoint=tmux:fm-x1\n' "$key" > "$f"
  rr_job_running x1
  chmod 000 "$f"
  rr_admit j1 "$(rr_dead_pid)" --key "$key" >/dev/null 2>&1 && { chmod 644 "$f"; fail "probe: an unreadable receipt must refuse the start"; }
  chmod 644 "$f"
  assert_equals 1 "$(rr_receipts "$key")" "probe: nothing started"
  pass "probe: a failed receipt read is unknown"
}

# Reads: a request record that cannot be read stops the pass, reported once.
test_probe_unreadable_record_listing() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-record-read
  rr_task t1 7 "$H1"
  rr_scan
  chmod 000 "$(rr_record "$key")"
  rr_scan
  rr_scan
  chmod 644 "$(rr_record "$key")"
  assert_equals 1 "$(rr_wake_count "main: records read failed")" "probe: the unreadable records are reported once"
  assert_equals 1 "$(rr_inbox_count rev "Review request: $key")" "probe: nothing was delivered again"
  pass "probe: grep's error is unknown, not absence"
}

# Repair takes the admission lock.
test_probe_repair_takes_lock() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-repair-lock
  rr_task t1 7 "$H1"
  rr_scan
  rr_rev claim "$key" j1 >/dev/null || fail "probe: setup claim refused"
  sleep 600 & local holder=$!
  mkdir -p "$REV/state/review-claims/.admit.lock"
  printf '%s\n' "$holder" > "$REV/state/review-claims/.admit.lock/pid"
  FM_REVIEW_REQUEST_ADMIT_LOCK_LIMIT=1 rr_rev repair "$key" --release >/dev/null 2>&1 && { kill "$holder"; fail "probe: repair --release must wait for the admission lock"; }
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  [ -f "$REV/state/review-claims/$key/claim" ] || fail "probe: nothing was released without the lock"
  pass "probe: repair --release takes the admission lock"
}

# Failed writes: a request that cannot be saved stops discovery there, so the
# cursor never passes it; a status copy that fails is unknown, not ready.
test_probe_failed_save_stops() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-save
  rr_task t1 7 "$H1"
  mkdir -p "$(rr_record "$key")"
  chmod 555 "$(rr_record "$key")"
  rr_scan
  chmod 755 "$(rr_record "$key")"
  [ "$(cat "$MAIN/state/review-requests/.cursor" 2>/dev/null)" != req/t1 ] || fail "probe: the cursor passed a task whose request could not be saved"
  rr_world probe-scratch off
  rr_task t1 7 "$H1"
  rr_scan FM_REVIEW_REQUEST_TEST_SCRATCH_FAIL=1
  [ ! -e "$(rr_record "$key")" ] || fail "probe: a failed status copy must make no request"
  pass "probe: a failed save stops the request for this pass"
}

# Scan time: a slow request cannot keep later ones from being visited, and
# sends stay inside the budget.
test_probe_scan_fairness_and_sends() {
  local k1 k2 start elapsed
  rr_world probe-fair
  rr_task t1 7 "$H1"
  rr_task t2 8 "$H2"
  k1=$(rr_test_key 7 "$H1") k2=$(rr_test_key 8 "$H2")
  rr_scan
  # The request whose key sorts first is the slow one; the other closes.
  if [[ "$k1" < "$k2" ]]; then
    printf '30\n' > "$W/forge/pr_7.sleep"; rr_pr 8 "$H2" fm/t2 CLOSED
  else
    printf '30\n' > "$W/forge/pr_8.sleep"; rr_pr 7 "$H1" fm/t1 CLOSED; k2=$k1
  fi
  rr_scan FM_REVIEW_REQUEST_SCAN_BUDGET=12
  rr_scan FM_REVIEW_REQUEST_SCAN_BUDGET=12
  rr_is_open "$k2" && fail "probe: the later request was never visited behind a slow first one"
  rm -f "$W/forge/pr_7.sleep" "$W/forge/pr_8.sleep"
  rr_world probe-send-time
  for n in 1 2 3; do rr_task "t$n" "$((60 + n))" "$(rr_sha "s$n")"; done
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$W/send-slow.sh"
  chmod +x "$W/send-slow.sh"
  start=$(date +%s)
  rr_scan FM_REVIEW_REQUEST_SEND="$W/send-slow.sh" FM_REVIEW_REQUEST_SCAN_BUDGET=12
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -le 16 ] || fail "probe: sends ran the pass ${elapsed}s, past its 12s budget"
  pass "probe: each request has its own limit and the oldest unvisited goes first"
}

# Pickup: the window is settable in the route file.
test_probe_pickup_line() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-pickup
  rr_task t1 7 "$H1"
  { printf 'deliver on\npickup 20\n'; rr_route_line; } > "$MAIN/config/review-route"
  rr_scan
  rr_is_open "$key" || fail "probe: a route file with a pickup line must be accepted"
  pass "probe: the pickup window is settable in the route file"
}

# Capacity: a wait counts only for the claimed job in the reviewing home,
# deferred after that claim.
test_probe_capacity_head() {
  local key
  key=$(rr_test_key 7 "$H1")
  rr_world probe-capacity
  rr_task t1 7 "$H1"
  rr_scan
  mkdir -p "$MAIN/state/review-turns/waits"
  printf 'home=%s\ntask=j1\nreview_of=%s\ndeferred_at=1000\n' "$REV" "$URL7" > "$MAIN/state/review-turns/waits/rev--j1"
  rr_rev claim "$key" j1 >/dev/null || fail "probe: setup claim refused"
  rr_scan
  assert_equals picked-up "$(rr_field_of "$key" phase)" "probe: a wait from before the claim is not this request's"
  pass "probe: a capacity wait must be for this claim"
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
    test_limit_one_reviewer_per_change \
    test_limit_only_mark_clears \
    test_probe_unknown_blocks_every_job test_probe_reopened_sees_earlier_reviewer \
    test_probe_manual_before_discovery test_probe_manual_route_unreadable test_probe_no_route_no_lock \
    test_probe_repository_spelling test_probe_keyed_start_identity \
    test_probe_verdict_owed_when_guard_green test_probe_crash_after_send test_probe_reroute_keeps_owed \
    test_probe_missing_rollup_unknown test_probe_guard_newest_run test_probe_show_withholds_unproven \
    test_probe_unreadable_receipt test_probe_unreadable_record_listing test_probe_repair_takes_lock \
    test_probe_failed_save_stops test_probe_scan_fairness_and_sends test_probe_pickup_line test_probe_capacity_head
fi
