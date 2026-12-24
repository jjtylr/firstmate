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
  printf 'req/t15\n' > "$MAIN/state/review-requests/.cursor" 2>/dev/null || {
    mkdir -p "$MAIN/state/review-requests"; printf 'req/t15\n' > "$MAIN/state/review-requests/.cursor"; }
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
    test_limit_no_request_lost
fi
