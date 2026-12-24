#!/usr/bin/env bash
# shellcheck disable=SC2034 # RQ_*, P_* and WHY are read indirectly or kept for show.
# fm-review-request.sh - track a required review from a frozen commit to its
# verdict, through the main home, without anyone relaying messages.
#
# Usage:
#   FM_HOME=<main home> fm-review-request.sh scan | show <key> | report [count]
#   FM_HOME=<reviewing mate home> fm-review-request.sh claim <key> <job> | repair <key> [--release [--endpoint-gone]]
#   (bin/fm-spawn.sh runs: admit <job> --pid <pid> [--key <key>] [--review-of <ref>], launched <receipt> <endpoint>)
#
# The route file, the key, the records and the read rule are owned by
# bin/fm-review-request-lib.sh; docs/configuration.md "Review requests
# (config/review-route)" owns turning delivery on and off.
#
# scan runs in the main home from bin/fm-watch.sh's check sweep while
# config/review-route or a request record exists, one at a time, and prints
# one line per new gap or exhausted delivery for one `check: review-request:`
# wake. A pass has FM_REVIEW_REQUEST_SCAN_BUDGET seconds (15, at most
# FM_CHECK_TIMEOUT minus 5): its first half reads the route file, the mate
# registry, every open request and each requesting mate's task listing (with
# its own limit inside that half); the second half, plus whatever the first
# left, discovers tasks with no open request after the last cursor written.
#
# A task is ready when every one of these durable facts reads ok in this pass:
# it is a ship task of the route's requesting mate with pr= and pr_head=
# recorded for the route's repository; its newest typed status verb is not
# needs-decision, blocked, failed or paused (no line's prose is read); it is not
# held (bin/fm-captain-hold.sh open in that mate's home); the forge reports the
# pull request open, not a draft, on the task's branch, with head pr_head; the
# route's guard is a required check on the base branch and has not passed on
# that head; every other check and status on the head is green; and no
# success or failure mark from the route's login under the review context is
# on that head. Proof of review is only that mark; a message, status text or
# record never clears anything.
#
# For a ready task with no open request the scan writes the request, then
# (with "deliver on") sends it with bin/fm-send.sh --fire-and-forget to the
# reviewing mate under a delivery id fixed per key, occurrence and phase, so a
# resend lands on the inbox record already written. The record is always
# written before the send; a failed or cut send is retried on later passes,
# three attempts in all, then reported once. With delivery off nothing is
# sent and every request is still found, kept and ended.
#
# An open request ends, for good, and both mates are told once, when:
#   withdrawn: task gone | closed | draft | held | <stop verb> | review not required
#   superseded            the recorded or forge head moved (the new head is a new key)
#   route-changed         the route file is missing, unreadable or refused, the
#                         repository has no route, its route line changed, or a
#                         mate's home moved
# A request ended on a head that is ready again opens a new occurrence.
# A read that is not ok on an open request ends nothing and sends nothing; the
# gap is written and reported once (bin/fm-review-request-lib.sh).
#
# Each pass works out an open request's phase from recorded facts alone:
# marked or changes-needed (the mark on the head), reviewer-started (a launch
# receipt whose job's task record exists), waiting-capacity (a capacity wait
# in main's state/review-turns/waits for the claimed job and pull request),
# picked-up (a claim, or the delivery's record in the inbox's handled/),
# requested or found. Each phase, and each guard state after a verdict, goes
# once to both mates as the same view (head, owner and next action,
# timestamps, the result link); the guard never counts as proof. A marked head
# whose guard passed ends the request as reviewed. No pickup after
# FM_REVIEW_REQUEST_PICKUP_STALL_LIMIT seconds (1800), or no progress after
# FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT (7200), is escalated once per stall
# to the mate that owes the next action; a capacity wait is never a stall.
#
# show <key> reads the record once and the live head once and names a verdict
# only when the route login's review mark is on the live head, the request's.
# report [count] lists the newest <count> (10) delivered requests with the
# time from found to the first reviewer start, whether each was claimed and
# its reviewer starts (launched receipts, one per job), then the totals; it
# only reads, and fails when either mate's record cannot be read.
#
# The reviewing mate's side runs in its own home, finds main through its
# parent binding and writes only there. claim and every reviewer start that
# names a request pass one admission check under state/review-claims/.admit.lock:
# the route file, the request record, both mates' homes and every readiness
# fact are read again, including the forge head, and any answer that is not a
# fresh ok refuses. claim takes an occurrence once. admit (from bin/fm-spawn.sh,
# before any endpoint) admits "Review request: <key>" only for the claim's job
# while no other reviewer of that occurrence is running, starting or unknown,
# and writes state/review-launches/<job>.<epoch>.<pid> with the head read
# there; launched adds the endpoint once the task record is published. A
# receipt's reviewer is running while its job's task record exists (a
# terminal's absence cannot be proven on every backend), starting while its
# spawn runs, ended once it launched and was cleaned up, and unknown when its
# spawn ended before recording an endpoint; an unknown reviewer is reported
# once and only its own job may start again. A start with only "Review of:
# <pull request>" adopts the one open request on the live head, is refused
# when several requests name the pull request, the one request is not on the
# live head, the head cannot be read or another reviewer holds that head, and
# is otherwise an ordinary manual start, as is any start while main or the
# route file cannot be read. A relaunch is never gated. repair <key> shows the
# claim and its receipts; --release moves the claim aside only when its
# reviewer has ended or never started, or with --endpoint-gone when it is unknown.
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RR_CMD="$SCRIPT_DIR/fm-review-request.sh"

# --- readers, run by rr_read under its time limit --------------------------
# Exit 0 with the answer on stdout, 3 when the thing is missing, any other
# status when the read failed.
if [ "${1:-}" = _read ]; then
  shift
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_TEST_DELAY:-}" ]; then
    for d in ${FM_REVIEW_REQUEST_TEST_DELAY//,/ }; do
      [ "${d%%=*}" != "${FM_RR_SEAM:-}" ] || sleep "${d#*=}"
    done
  fi
  kind=$1
  shift
  case "$kind" in
    file)
      [ -e "$1" ] || [ -L "$1" ] || exit 3
      [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ] || exit 1
      exec cat -- "$1"
      ;;
    list)
      [ -d "$1" ] && [ ! -L "$1" ] || exit 3
      for f in "$1"/*.meta; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        b=${f##*/}
        printf '%s\n' "${b%.meta}"
      done | LC_ALL=C sort
      exit "${PIPESTATUS[0]}"
      ;;
    pr)
      # The pull request and its check rollup, as the merge path reads them.
      err=$(mktemp "${TMPDIR:-/tmp}/fm-rr-gh.XXXXXX") || exit 1
      rc=0
      gh pr view "$1" --json state,isDraft,headRefOid,headRefName,baseRefName,statusCheckRollup 2>"$err" || rc=$?
      if [ "$rc" -ne 0 ] && grep -Eq 'HTTP 404|Could not resolve' "$err"; then rc=3; fi
      rm -f "$err"
      exit "$rc"
      ;;
    required)
      # The base branch's required checks (bin/fm-pr-lib.sh owns the rules).
      # shellcheck source=bin/fm-pr-lib.sh
      . "$SCRIPT_DIR/fm-pr-lib.sh" || exit 1
      export GH_HOST=$1
      PR_OWNER=$2 PR_REPO=$3
      github_read_required_contexts "$4" || exit 1
      printf '%s' "$FM_PR_GITHUB_REQUIRED" | jq -r '.[].context'
      exit "${PIPESTATUS[1]}"
      ;;
    statuses)
      # Commit statuses on one head, newest first in the forge's order.
      GH_HOST=$1 gh api --paginate "repos/$2/$3/commits/$4/statuses" \
        --jq '.[] | "\(.context)\t\(.state)\t\(.creator.login // "")\t\(.target_url // "")"'
      exit $?
      ;;
    receipts)
      # Launch receipts for one key and occurrence: job, pid, pid start,
      # endpoint, head, admitted at, one line each, separated by \037 so an
      # empty field keeps its place.
      [ -d "$1" ] && [ ! -L "$1" ] || exit 3
      for f in "$1"/*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        if ! grep -qx "key=$2" "$f" || ! grep -qx "occurrence=$3" "$f"; then continue; fi
        awk -F= '{ v[$1] = substr($0, length($1) + 2) }
          END { printf "%s\037%s\037%s\037%s\037%s\037%s\n", v["job"], v["pid"], v["pid_start"], v["endpoint"], v["head"], v["admitted_at"] }' "$f" || exit 1
      done
      exit 0
      ;;
    claims)
      # Claims in one home for one pull request: key, occurrence, job, head.
      [ -d "$1" ] && [ ! -L "$1" ] || exit 3
      for f in "$1"/*/claim; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        grep -qx "pr_url=$2" "$f" || continue
        awk -F= '{ v[$1] = substr($0, length($1) + 2) }
          END { printf "%s\t%s\t%s\t%s\n", v["key"], v["occurrence"], v["job"], v["head"] }' "$f" || exit 1
      done
      exit 0
      ;;
    acked)
      # Whether a delivery's record sits in an inbox's handled/.
      [ -d "$1" ] || { echo no; exit 0; }
      if grep -lF -- "$2" "$1"/*.msg >/dev/null 2>&1; then echo yes; else echo no; fi
      exit 0
      ;;
    waits)
      # Whether a capacity wait for <job> names <pull request>.
      [ -d "$1" ] || { echo no; exit 0; }
      for f in "$1"/*--"$2"; do
        [ -f "$f" ] || continue
        ! grep -qxF -- "review_of=$3" "$f" || { echo yes; exit 0; }
      done
      echo no
      exit 0
      ;;
    hold)
      home=$1 task=$2 hold_cmd="$SCRIPT_DIR/fm-captain-hold.sh"
      [ "${FM_TEST_SEAM:-}" != 1 ] || hold_cmd=${FM_REVIEW_REQUEST_HOLD_CMD:-$hold_cmd}
      rc=0
      FM_HOME="$home" bash "$hold_cmd" open "$task" --distinguish-absent >/dev/null 2>&1 || rc=$?
      case "$rc" in
        0) echo held ;;
        1|3) echo free ;;
        *) exit 1 ;;
      esac
      exit 0
      ;;
  esac
  exit 2
fi

[ -n "${FM_HOME:-}" ] || { echo "fm-review-request: FM_HOME must name the main home" >&2; exit 2; }
MAIN=$FM_HOME
STATE=${FM_STATE_OVERRIDE:-$MAIN/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$MAIN/config}
DATA=${FM_DATA_OVERRIDE:-$MAIN/data}

# shellcheck source=bin/fm-review-request-lib.sh
. "$SCRIPT_DIR/fm-review-request-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"

usage() {
  sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//'
}

RR_DIR="$STATE/review-requests"
ROUTE_FILE="$CONFIG/review-route"
SEND_CMD="$SCRIPT_DIR/fm-send.sh"
[ "${FM_TEST_SEAM:-}" != 1 ] || SEND_CMD=${FM_REVIEW_REQUEST_SEND:-$SEND_CMD}
SEND_LIMIT=$(rr_limit SEND 8)
SEND_MAX=3
TMPD=

cleanup() { [ -z "$TMPD" ] || rm -rf "$TMPD"; }
trap cleanup EXIT

# --- deadline-capped limits --------------------------------------------------
DEADLINE=0
capped() {  # <seam> <default> -> limit, never past DEADLINE
  local l left
  l=$(rr_limit "$1" "$2")
  left=$((DEADLINE - $(rr_now)))
  [ "$left" -ge 1 ] || { echo 0; return; }
  [ "$l" -le "$left" ] || l=$left
  echo "$l"
}

# --- sends -------------------------------------------------------------------
send_text() {  # <mate> <delivery-id> <text>
  local rc=0
  fm_run_timed "$SEND_LIMIT" env FM_HOME="$MAIN" bash "$SEND_CMD" "$1" \
    --fire-and-forget "$2" "$3" >/dev/null 2>&1 || rc=$?
  return "$rc"
}

# Every message starts with its delivery token, so its pickup can be read from
# the inbox's handled/ and a resend is byte-identical.
request_text() {  # <delivery-id>
  printf '[rr %s] %s Claim it with fm-review-request.sh claim %s <job> before starting the reviewer, and put "Review request: %s" in its brief. Only the %s mark from %s on that head clears it.' \
    "$1" "$(view_text)" "$RQ_key" "$RQ_key" "$RQ_kind" "$(route_login "$RQ_route")"
}

# The shared view: the same head, owner, timestamps and next action for both
# mates and for show. RQ_view is fixed when the phase is written.
view_text() {
  printf 'review request %s (occurrence %s) for %s at head %s: %s since %s, found %s; next action owed by %s: %s.' \
    "$RQ_key" "$RQ_occurrence" "$RQ_pr_url" "$RQ_head" "$RQ_phase" "$RQ_phase_at" "$RQ_created_at" "${RQ_owner:-nobody}" "$RQ_next"
  [ -z "$RQ_result_url" ] || printf ' Result: %s.' "$RQ_result_url"
  [ -z "$RQ_guard_state" ] || printf ' Guard %s (shown separately, never proof): %s.' "$(route_field guard "$RQ_route")" "$RQ_guard_state"
}

route_field() { local w; for w in $2; do case "$w" in "$1"=*) echo "${w#"$1"=}"; return ;; esac; done; }
route_login() { route_field login "$1"; }

end_text() {
  printf '[rr %s] review request %s (occurrence %s) for %s at head %s has ended: %s. Start no reviewer for it.' \
    "$1" "$RQ_key" "$RQ_occurrence" "$RQ_pr_url" "$RQ_head" "$RQ_end_reason"
}

# Deliver the open request in RQ_* (persist before every send).
deliver_request() {
  [ "$RR_DELIVER" = on ] || return 0
  [ -z "$RQ_sent_at" ] || return 0
  local n=${RQ_attempts:-0} id
  [ "$n" -lt "$SEND_MAX" ] || { rr_gap "$RQ_key" delivery failed "no delivery after $SEND_MAX attempts"; return 0; }
  [ -n "$RQ_delivery_id" ] || RQ_delivery_id=$(rr_delivery_id "$RQ_key" "$RQ_occurrence" requested "$RQ_reviewer")
  id=$RQ_delivery_id
  RQ_attempts=$((n + 1))
  # The phase and its time are written with the first attempt, so every
  # resend carries byte-identical text.
  [ "$RQ_phase" = requested ] || set_phase requested
  rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 0; }
  if send_text "$RQ_reviewer" "$id" "$(request_text "$id")"; then
    RQ_sent_at=$(rr_utc)
    RQ_notices="$RQ_notices requested:$RQ_reviewer"
    rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 0; }
    rr_record_log "$RQ_key" "requested occurrence=$RQ_occurrence delivery=$id"
    rr_gap_clear "$RQ_key" delivery
  elif [ "$RQ_attempts" -ge "$SEND_MAX" ]; then
    rr_gap "$RQ_key" delivery failed "no delivery after $SEND_MAX attempts"
  fi
}

# Tell both mates the request in RQ_* ended (each once, bounded). A request
# never delivered (delivery was off) ends without notices.
tell_end() {
  local who mate flag id n
  [ -n "$RQ_sent_at" ] || { RQ_end_told_requester=1 RQ_end_told_reviewer=1; rr_record_write "$RQ_key"; return 0; }
  for who in requester reviewer; do
    flag="RQ_end_told_$who"
    [ "${!flag}" != 1 ] || continue
    mate="RQ_$who"
    mate=${!mate}
    n=${RQ_end_attempts:-0}
    [ "$n" -lt $((SEND_MAX * 2)) ] || { rr_gap "$RQ_key" end-notice failed "both mates not told after $n attempts"; return 0; }
    RQ_end_attempts=$((n + 1))
    rr_record_write "$RQ_key" || return 0
    id=$(rr_delivery_id "$RQ_key" "$RQ_occurrence" "end" "$mate")
    if send_text "$mate" "$id" "$(end_text "$id")"; then
      printf -v "$flag" '%s' 1
      rr_record_write "$RQ_key" || return 0
    fi
  done
}

end_request() {  # <reason>
  RQ_open=0
  RQ_phase=ended
  RQ_end_reason=$1
  RQ_ended_at=$(rr_utc)
  RQ_phase_at=$RQ_ended_at
  RQ_owner=
  RQ_next="none: the request ended ($1)"
  RQ_end_told_requester=0
  RQ_end_told_reviewer=0
  RQ_end_attempts=0
  rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 0; }
  rr_record_log "$RQ_key" "ended occurrence=$RQ_occurrence reason=$1"
  tell_end
}

# --- phases ------------------------------------------------------------------
# set_phase <phase>: the phase, its time and who owes the next action.
set_phase() {
  RQ_phase=$1
  RQ_phase_at=$(rr_utc)
  RQ_phase_epoch=$(rr_now)
  phase_owner_next
}

phase_owner_next() {
  local rv=$RQ_reviewer rq=$RQ_requester j=${RQ_job:-the reviewer}
  RQ_owner=$rv
  case "$RQ_phase" in
    found)
      if [ "$RR_DELIVER" = on ]; then
        RQ_owner=main RQ_next="main delivers the request to $rv"
      else
        RQ_owner=$rq RQ_next="automatic delivery is off: ask $rv for the review by hand or turn delivery on"
      fi ;;
    requested) RQ_next="$rv claims the request and starts one reviewer" ;;
    picked-up) RQ_next="$rv starts the claimed reviewer $j" ;;
    waiting-capacity) RQ_next="$rv's reviewer $j waits for machine capacity" ;;
    reviewer-started) RQ_next="reviewer $j posts the $RQ_kind mark on the head" ;;
    changes-needed) RQ_owner=$rq RQ_next="$rq fixes the change; its new head is a new request" ;;
    marked)
      RQ_owner=$rq
      case "$RQ_guard_state" in
        SUCCESS) RQ_next="$rq merges" ;;
        FAILURE|ERROR) RQ_next="$rq reruns the guard; no other review is needed" ;;
        *) RQ_next="the guard reruns, then $rq merges" ;;
      esac ;;
  esac
}

# tell_once <mate> <tag> <text>: one inbox record per tag, its text fixed by
# the record; a failed send is retried on later passes and reported once.
tell_once() {
  local id
  [ "$RR_DELIVER" = on ] || return 0
  case " $RQ_notices " in *" $2 "*) return 0 ;; esac
  id=$(rr_delivery_id "$RQ_key" "$RQ_occurrence" "$2" "$1") || return 0
  if send_text "$1" "$id" "[rr $id] $3"; then
    RQ_notices="${RQ_notices:+$RQ_notices }$2"
    rr_record_write "$RQ_key" || return 0
    rr_gap_clear "$RQ_key" "notice-$2"
  else
    rr_gap "$RQ_key" "notice-$2" failed "retried on the next pass"
  fi
}

# Launch receipts of <state-dir> for <key> <occurrence> into RSTATES, one
# "<job> <state>" line each: running (its task record exists, which stands
# for the reviewer because a terminal's absence cannot be proven everywhere),
# starting (its spawn still runs), ended (it launched and was cleaned up) or
# unknown (its spawn ended before any endpoint was recorded). 1 when a read
# was not ok, with RR_ANSWER.
RSTATES=
reviewer_states() {
  local text job pid pstart ep head at m
  RSTATES=
  rr_read LAUNCHES "$(capped LAUNCHES 2)" text receipts "$1/review-launches" "$2" "$3"
  case "$RR_ANSWER" in ok) ;; missing) return 0 ;; *) return 1 ;; esac
  while IFS=$'\037' read -r job pid pstart ep head at; do
    [ -n "$job" ] || continue
    rr_read META "$(capped META 2)" m file "$1/$job.meta"
    case "$RR_ANSWER" in
      ok) RSTATES="$RSTATES$job running"$'\n' ;;
      missing)
        if [ -n "$pid" ] && [ -n "$pstart" ] && [ "$(fm_pid_start_time "$pid" 2>/dev/null)" = "$pstart" ]; then
          RSTATES="$RSTATES$job starting"$'\n'
        elif [ -n "$ep" ]; then
          RSTATES="$RSTATES$job ended"$'\n'
        else
          RSTATES="$RSTATES$job unknown"$'\n'
        fi ;;
      *) return 1 ;;
    esac
  done <<< "$text"
}

rstate_worst() {  # [only-job] [except-job]
  printf '%s' "$RSTATES" | awk -v j="${1:-}" -v x="${2:-}" '
    BEGIN { r["none"] = 0; r["ended"] = 1; r["unknown"] = 2; r["starting"] = 3; r["running"] = 4; best = "none" }
    NF == 2 && (j == "" || $1 == j) && (x == "" || $1 != x) && r[$2] > r[best] { best = $2 }
    END { print best }'
}

# The phase of the open request in RQ_* from the reviewing mate's records.
# Sets PH and RJOB; 1 when a read leaves it unknown (the gap is written).
reviewer_phase() {
  local text r="$RQ_reviewer_home/state" st
  RJOB=
  rr_read CLAIM "$(capped CLAIM 2)" text file "$r/review-claims/$RQ_key/claim"
  case "$RR_ANSWER" in
    ok) [ "$(rr_field "$text" occurrence)" != "$RQ_occurrence" ] || RJOB=$(rr_field "$text" job) ;;
    missing) ;;
    *) rr_gap "$RQ_key" claim "$RR_ANSWER" "the review phase is unknown"; return 1 ;;
  esac
  rr_gap_clear "$RQ_key" claim
  reviewer_states "$r" "$RQ_key" "$RQ_occurrence" \
    || { rr_gap "$RQ_key" launches "$RR_ANSWER" "whether a reviewer runs is unknown"; return 1; }
  rr_gap_clear "$RQ_key" launches
  st=$(rstate_worst)
  [ "$st" != running ] || { PH='reviewer-started'; return 0; }
  if [ "$st" = unknown ]; then
    rr_gap "$RQ_key" reviewer unknown "a reviewer start left no task record and no running spawn"
    tell_once "$RQ_reviewer" "unknown:$RQ_reviewer" "review request $RQ_key (occurrence $RQ_occurrence): a reviewer start for it left no task record and no running spawn, so whether a reviewer runs is unknown. No other reviewer starts for it. Check that job's terminal, then start the same job again, or run fm-review-request.sh repair $RQ_key --release --endpoint-gone once it is proven gone."
  fi
  if [ -n "$RJOB" ]; then
    rr_read WAITS "$(capped WAITS 2)" text waits "$MAIN/state/review-turns/waits" "$RJOB" "$RQ_pr_url"
    case "$RR_ANSWER" in
      ok) rr_gap_clear "$RQ_key" capacity-wait; [ "$text" != yes ] || { PH=waiting-capacity; return 0; } ;;
      *) rr_gap "$RQ_key" capacity-wait "$RR_ANSWER" ;;
    esac
    PH=picked-up
    return 0
  fi
  if [ -n "$RQ_sent_at" ]; then
    rr_read ACK "$(capped ACK 2)" text acked "$MAIN/state/$RQ_reviewer.inbox/handled" "[rr $RQ_delivery_id]"
    [ "$RR_ANSWER" != ok ] || [ "$text" != yes ] || { PH=picked-up; return 0; }
  fi
  if [ "${RQ_attempts:-0}" -gt 0 ]; then PH=requested; else PH=found; fi
}

# Write the phase the facts give, tell both mates the same view once per
# phase (and per guard state after a verdict), and escalate a stall once.
settle_phase() {
  local changed=0 tag
  case "$READY" in
    marked) PH=marked RJOB=$RQ_job ;;
    changes-needed) PH=changes-needed RJOB=$RQ_job ;;
    *) reviewer_phase || return 0 ;;
  esac
  if [ -n "$RJOB" ] && [ "$RJOB" != "$RQ_job" ]; then RQ_job=$RJOB changed=1; fi
  if [ "$PH" = marked ] || [ "$PH" = changes-needed ]; then
    if [ "$RQ_result_url" != "$P_result" ] || [ "$RQ_guard_state" != "$P_guard" ]; then
      RQ_result_url=$P_result RQ_guard_state=$P_guard changed=1
    fi
  fi
  if [ "$PH" != "$RQ_phase" ]; then
    set_phase "$PH"
    changed=1
  elif [ "$changed" = 1 ]; then
    phase_owner_next
  fi
  if [ "$changed" = 1 ]; then
    rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 0; }
    rr_record_log "$RQ_key" "phase $RQ_phase occurrence=$RQ_occurrence owner=$RQ_owner${RQ_guard_state:+ guard=$RQ_guard_state}"
  fi
  [ -n "$RQ_sent_at" ] || [ "$PH" = marked ] || [ "$PH" = changes-needed ] || return 0
  tag="$RQ_phase${RQ_guard_state:+/$RQ_guard_state}"
  tell_once "$RQ_reviewer" "$tag:$RQ_reviewer" "$(view_text)"
  tell_once "$RQ_requester" "$tag:$RQ_requester" "$(view_text)"
  # A verdict whose guard has passed ends the request: nothing is left to do.
  if [ "$PH" = marked ] && [ "$RQ_guard_state" = SUCCESS ]; then
    end_request "reviewed: the $RQ_kind mark is on the head and the guard passed"
    return 0
  fi
  stall_check
}

# One escalation per stall to the mate that owes the next action. A capacity
# wait is its own phase and notice, never a stall.
stall_check() {
  local limit
  case "$RQ_phase" in
    requested) limit=$(rr_limit PICKUP_STALL 1800) ;;
    picked-up|reviewer-started) limit=$(rr_limit PROGRESS_STALL 7200) ;;
    *) return 0 ;;
  esac
  [ $(( $(rr_now) - ${RQ_phase_epoch:-0} )) -ge "$limit" ] || return 0
  rr_gap "$RQ_key" "stall-$RQ_phase-$RQ_phase_epoch" stalled "$RQ_owner owes: $RQ_next"
  tell_once "$RQ_owner" "stall-$RQ_phase-$RQ_phase_epoch:$RQ_owner" "review request $RQ_key (occurrence $RQ_occurrence) for $RQ_pr_url at head $RQ_head has stalled: $RQ_phase since $RQ_phase_at with no progress. $RQ_owner owes the next action: $RQ_next."
}

# --- mates -------------------------------------------------------------------
REGISTRY_TEXT=
REGISTRY_ANSWER=
mate_home() {  # <mate> -> home, or 1 when unknown
  local f="$TMPD/registry"
  [ "$REGISTRY_ANSWER" = ok ] || return 1
  printf '%s' "$REGISTRY_TEXT" > "$f" || return 1
  secondmate_registry_line_for_id "$f" "$1" || return 1
  [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] && [ -n "$SECONDMATE_REGISTRY_HOME" ] || return 1
  printf '%s\n' "$SECONDMATE_REGISTRY_HOME"
}

# Route n's mates' homes into ROUTE_HOME_REQ_n / ROUTE_HOME_REV_n ('' = unknown).
resolve_route_homes() {
  local i=1 rq rv
  while [ "$i" -le "$RR_ROUTE_COUNT" ]; do
    rq=$(mate_home "$(rr_route_get requester "$i")") || rq=
    rv=$(mate_home "$(rr_route_get reviewer "$i")") || rv=
    printf -v "ROUTE_HOME_REQ_$i" '%s' "$rq"
    printf -v "ROUTE_HOME_REV_$i" '%s' "$rv"
    if [ -n "$rq" ] && [ -n "$rv" ]; then
      rr_gap_clear "route-$(rr_route_get repo "$i")" mates
    else
      rr_gap "route-$(rr_route_get repo "$i")" mates "${REGISTRY_ANSWER:-failed}" "a mate's home is not in the registry"
    fi
    i=$((i + 1))
  done
}

# --- readiness ---------------------------------------------------------------
# rr_ready <route-n> <home> <task>: sets READY to ready, not or unknown, with
# END (an end reason for an open request, or empty), and P_* facts. Every read
# that is not ok records its gap before this returns.
READY='' END='' WHY=''
rr_ready() {
  local n=$1 home=$2 task=$3 subj="$2/$3" text l verb repo host owner name
  local kind pr head branch number st draft fhead fref base required statuses facts
  local guard review login mark guard_state other
  READY=unknown END='' WHY='' P_pr='' P_head='' P_number='' P_branch='' P_guard='' P_result=''
  repo=$(rr_route_get repo "$n")
  guard=$(rr_route_get guard "$n")
  review=$(rr_route_get review "$n")
  login=$(rr_route_get login "$n")
  host=${repo%%/*} owner=${repo#*/} name=${owner#*/} owner=${owner%%/*}

  rr_read META "$(capped META 2)" text file "$home/state/$task.meta"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" meta ;;
    missing) READY=not END="withdrawn: task gone"; return ;;
    *) rr_gap "$subj" meta "$RR_ANSWER"; return ;;
  esac
  kind=$(rr_field "$text" kind) || kind=
  pr=$(rr_field "$text" pr) || pr=
  head=$(rr_field "$text" pr_head) || head=
  branch=$(rr_field "$text" branch) || branch=
  [ "$kind" = ship ] || { READY=not WHY="not a ship task"; return; }
  case "$pr" in
    "https://$host/$owner/$name/pull/"[0-9]*) number=${pr##*/} ;;
    *) READY=not WHY="no pull request for $repo recorded"; return ;;
  esac
  case "$number" in *[!0-9]*) READY=not WHY="malformed pull request"; return ;; esac
  P_pr=$pr P_number=$number P_branch=$branch
  if ! printf '%s' "$head" | grep -Eq '^[0-9a-f]{40}$'; then
    rr_gap "$subj" evidence missing "no full pr_head recorded for $pr"
    READY=not WHY="no recorded head"
    return
  fi
  P_head=$head

  rr_read STATUS "$(capped STATUS 2)" text file "$home/state/$task.status"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" status ;;
    *) rr_gap "$subj" status "$RR_ANSWER"; return ;;
  esac
  printf '%s\n' "$text" > "$TMPD/status"
  l=$(last_crew_status_line "$TMPD/status")
  verb=$(status_line_verb "$l")
  case "$verb" in
    needs-decision|blocked|failed|paused) READY=not END="withdrawn: $verb"; return ;;
  esac

  rr_read HOLD "$(capped HOLD 5)" text hold "$home" "$task"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" hold ;;
    *) rr_gap "$subj" hold "$RR_ANSWER"; return ;;
  esac
  [ "$text" != held ] || { READY=not END="withdrawn: held"; return; }

  rr_read FORGE "$(capped FORGE 8)" text pr "$pr"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" pull-request ;;
    *) rr_gap "$subj" pull-request "$RR_ANSWER"; return ;;
  esac
  if ! facts=$(printf '%s' "$text" | jq -r '"\(.state)\t\(.isDraft)\t\(.headRefOid // "")\t\(.headRefName // "")\t\(.baseRefName // "")"' 2>/dev/null) \
    || [ -z "$facts" ]; then
    rr_gap "$subj" pull-request failed "the forge answer could not be read"; return
  fi
  IFS=$'\t' read -r st draft fhead fref base <<< "$facts"
  case "$st" in OPEN) ;; *) READY=not END="withdrawn: closed"; return ;; esac
  [ "$draft" != true ] || { READY=not END="withdrawn: draft"; return; }
  if [ -z "$fhead" ] || [ -z "$base" ]; then
    rr_gap "$subj" pull-request failed "the forge gave no head or base"; return
  fi
  if [ "$fhead" != "$head" ]; then
    rr_gap "$subj" evidence stale "the forge head $fhead is not the recorded head $head"
    READY=not END=superseded WHY="the forge head moved"
    return
  fi
  if [ -n "$branch" ] && [ "$fref" != "$branch" ]; then
    rr_gap "$subj" evidence stale "the pull request branch $fref is not the task branch $branch"
    READY=not END="withdrawn: branch changed"
    return
  fi
  rr_gap_clear "$subj" evidence

  # The guard's need is written down before anything else can return,
  # including when a current success mark is present.
  rr_read CHECKS "$(capped CHECKS 8)" required required "$host" "$owner" "$name" "$base"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" required-checks ;;
    *) rr_gap "$subj" required-checks "$RR_ANSWER" "whether $guard is required is unknown"; return ;;
  esac
  rr_read CHECKS "$(capped CHECKS 8)" statuses statuses "$host" "$owner" "$name" "$head"
  case "$RR_ANSWER" in
    ok) rr_gap_clear "$subj" statuses ;;
    *) rr_gap "$subj" statuses "$RR_ANSWER" "the mark on $head is unknown"; return ;;
  esac
  if ! printf '%s\n' "$required" | grep -Fxq -- "$guard"; then
    READY=not END="withdrawn: review not required" WHY="$guard is not a required check on $base"
    return
  fi
  guard_state=$(printf '%s' "$text" | jq -r --arg g "$guard" \
    '[.statusCheckRollup[]? | select((.context // .name) == $g) | (.state // .conclusion // .status // "")] | first // ""' 2>/dev/null) \
    || { rr_gap "$subj" pull-request failed "the guard state could not be read"; return; }
  P_guard=${guard_state:-none}
  # Newest first, in the forge's own order: the first mark from the login counts.
  mark=$(printf '%s\n' "$statuses" | awk -F '\t' -v c="$review" -v l="$login" '$1 == c && $3 == l { print $2 "\t" $4; exit }')
  P_result=${mark#*$'\t'}
  case "${mark%%$'\t'*}" in
    success) READY=marked; return ;;
    failure|error) READY=changes-needed; return ;;
  esac
  case "$guard_state" in
    SUCCESS) READY=not END="withdrawn: review not required" WHY="$guard passed"; return ;;
  esac
  if ! other=$(github_checks_not_green "$text"); then
    rr_gap "$subj" pull-request failed "the check rollup could not be read"; return
  fi
  other=$(printf '%s\n' "$other" | grep -Fxv -e "$guard" -e "$review" | grep -v '^$' || true)
  [ -z "$other" ] || { READY=not WHY="other checks are not green: $other"; return; }
  READY=ready
}

# --- the scan ----------------------------------------------------------------
final_pass() {  # <why>: end every open request as route-changed
  local key text
  for key in $(rr_open_keys); do
    rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
    [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER"; continue; }
    rr_record_load "$text"
    end_request "route-changed: $1"
  done
}

# Finish ended requests whose end notices did not all land.
retell_ended() {
  local f key text
  for f in "$RR_DIR"/*; do
    key=${f##*/}
    case "$key" in *.*|*[!0-9a-f]*) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    grep -qx 'open=0' "$f" 2>/dev/null || continue
    grep -qx 'end_told_requester=0' "$f" 2>/dev/null || grep -qx 'end_told_reviewer=0' "$f" 2>/dev/null || continue
    rr_read RECORD "$(capped RECORD 2)" text file "$f"
    [ "$RR_ANSWER" = ok ] || continue
    rr_record_load "$text"
    tell_end
  done
}

# Open (or reopen as a new occurrence) the request for a ready task.
open_request() {  # <route-n> <task>
  local n=$1 task=$2 repo kind key text occ=1
  repo=$(rr_route_get repo "$n")
  kind=$(rr_route_get review "$n")
  key=$(rr_key "$repo" "$P_number" "$P_head" "$kind") || return 0
  if [ -e "$RR_DIR/$key" ]; then
    rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$key"
    [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER" "not rewritten from a guess"; return 0; }
    rr_gap_clear "$key" record
    rr_record_load "$text"
    if [ "$RQ_open" = 1 ]; then
      deliver_request
      settle_phase
      return 0
    fi
    occ=$(( ${RQ_occurrence:-1} + 1 ))
  fi
  local f
  for f in $RR_RECORD_FIELDS; do printf -v "RQ_$f" '%s' ''; done
  RQ_key=$key RQ_occurrence=$occ RQ_open=1
  RQ_repo=$repo RQ_pr=$P_number RQ_pr_url=$P_pr RQ_head=$P_head RQ_kind=$kind
  RQ_route=$(rr_route_get line "$n")
  RQ_requester=$(rr_route_get requester "$n") RQ_reviewer=$(rr_route_get reviewer "$n")
  local hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  RQ_requester_home=${!hq} RQ_reviewer_home=${!hv}
  RQ_task=$task RQ_created_at=$(rr_utc) RQ_attempts=0
  set_phase found
  rr_record_write "$key" || { rr_gap "$key" record-write failed; return 0; }
  rr_record_log "$key" "found occurrence=$occ head=$P_head task=$RQ_requester/$task"
  deliver_request
  settle_phase
}

# Re-check one open request.
recheck_open() {  # <key>
  local key=$1 text n line hq hv
  rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER" "not rewritten from a guess"; return 0; }
  rr_gap_clear "$key" record
  rr_record_load "$text"
  [ "$RQ_open" = 1 ] || return 0
  if ! n=$(rr_route_for_repo "$RQ_repo"); then
    end_request "route-changed: no route for $RQ_repo"
    return 0
  fi
  line=$(rr_route_get line "$n")
  hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  [ -n "${!hq}" ] && [ -n "${!hv}" ] || return 0
  if [ "$line" != "$RQ_route" ] || [ "${!hq}" != "$RQ_requester_home" ] || [ "${!hv}" != "$RQ_reviewer_home" ]; then
    end_request "route-changed: the route or a mate's home changed"
    rr_ready "$n" "${!hq}" "$RQ_task"
    [ "$READY" != ready ] || open_request "$n" "$RQ_task"
    return 0
  fi
  local task=$RQ_task
  rr_ready "$n" "$RQ_requester_home" "$task"
  if [ -n "$P_head" ] && [ "$P_head" != "$RQ_head" ]; then
    end_request superseded
    [ "$READY" != ready ] || open_request "$n" "$task"
    return 0
  fi
  case "$READY" in
    ready) deliver_request; settle_phase ;;
    marked|changes-needed) settle_phase ;;
    not) [ -z "$END" ] || end_request "$END" ;;
  esac
}

cmd_scan() {
  local start budget cap half lock text keys key i list task cursor tasks t u pos total started
  start=$(rr_now)
  budget=$(rr_limit SCAN_BUDGET 15)
  [ -n "${FM_REVIEW_REQUEST_SCAN_BUDGET:-}" ] && budget=$FM_REVIEW_REQUEST_SCAN_BUDGET
  case "$budget" in ''|*[!0-9]*|0) budget=15 ;; esac
  cap=$(( ${FM_CHECK_TIMEOUT:-30} - 5 ))
  [ "$cap" -ge 2 ] || cap=2
  [ "$budget" -le "$cap" ] || budget=$cap
  half=$((start + budget / 2))
  [ -e "$ROUTE_FILE" ] || [ -L "$ROUTE_FILE" ] || [ -d "$RR_DIR" ] || return 0
  mkdir -p "$RR_DIR" || { echo "review-request: cannot create $RR_DIR"; return 1; }
  lock="$RR_DIR/.scan.lock"
  fm_lock_try_acquire "$lock" || return 0
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  DEADLINE=$half

  # Read 1: the route file. Anything but ok ends every open request.
  if [ ! -e "$ROUTE_FILE" ] && [ ! -L "$ROUTE_FILE" ]; then
    RR_ANSWER=missing
  else
    rr_read ROUTE "$(rr_limit ROUTE 2)" text file "$ROUTE_FILE"
    if [ "$RR_ANSWER" = ok ] && ! rr_route_parse "$text"; then
      RR_ANSWER=failed
    fi
  fi
  if [ "$RR_ANSWER" != ok ]; then
    keys=$(rr_open_keys)
    if [ -n "$keys" ] || [ -e "$ROUTE_FILE" ] || [ -L "$ROUTE_FILE" ]; then
      rr_gap main route "$RR_ANSWER" "$RR_ROUTE_ERROR"
    fi
    final_pass "the route file read $RR_ANSWER${RR_ROUTE_ERROR:+ ($RR_ROUTE_ERROR)}"
    retell_ended
    fm_lock_release "$lock"
    return 0
  fi
  rr_gap_clear main route

  # Read 2: the mate registry.
  rr_read REGISTRY "$(capped REGISTRY 2)" REGISTRY_TEXT file "$DATA/secondmates.md"
  REGISTRY_ANSWER=$RR_ANSWER
  resolve_route_homes

  # First half: every open request, then the listings, whose own limit is
  # kept back from the open requests so discovery always has its tasks.
  DEADLINE=$((half - $(rr_limit LIST 3)))
  for key in $(rr_open_keys); do
    [ $((DEADLINE - $(rr_now))) -ge 1 ] || break
    recheck_open "$key"
  done
  retell_ended
  DEADLINE=$half
  tasks=
  i=1
  while [ "$i" -le "$RR_ROUTE_COUNT" ]; do
    t="ROUTE_HOME_REQ_$i" u="ROUTE_HOME_REV_$i"
    if [ -n "${!t}" ] && [ -n "${!u}" ]; then
      rr_read LIST "$(capped LIST 3)" list list "${!t}/state"
      if [ "$RR_ANSWER" = ok ]; then
        rr_gap_clear "route-$(rr_route_get repo "$i")" task-list
        for task in $list; do tasks="$tasks$(rr_route_get requester "$i")/$task $i"$'\n'; done
      else
        rr_gap "route-$(rr_route_get repo "$i")" task-list "$RR_ANSWER"
      fi
    fi
    i=$((i + 1))
  done

  # Second half: discovery in stable order, resuming after the cursor.
  DEADLINE=$((start + budget))
  cursor=
  if [ -e "$RR_DIR/.cursor" ]; then
    rr_read CURSOR "$(capped CURSOR 2)" cursor file "$RR_DIR/.cursor"
    [ "$RR_ANSWER" = ok ] || cursor=
  fi
  # shellcheck disable=SC2046 # ids hold no spaces
  set -- $(printf '%s' "$tasks" | LC_ALL=C sort | tr ' ' ':')
  total=$#
  pos=0
  if [ -n "$cursor" ]; then
    for t in "$@"; do
      [ "$(printf '%s\n%s\n' "${t%%:*}" "$cursor" | LC_ALL=C sort | head -n 1)" = "${t%%:*}" ] || break
      pos=$((pos + 1))
    done
    [ "$pos" -lt "$total" ] || pos=0
  fi
  started=0
  while [ "$started" -lt "$total" ]; do
    [ $((DEADLINE - $(rr_now))) -ge 1 ] || break
    i=$(( (pos + started) % total + 1 ))
    t=${!i}
    started=$((started + 1))
    discover "${t#*:}" "${t%%:*}"
    write_cursor "${t%%:*}"
  done
  fm_lock_release "$lock"
}

write_cursor() {  # <mate/task>
  local tmp="$RR_DIR/.cursor.tmp.$$" fail=0
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_TEST_CURSOR_FAIL:-}" ]; then
    fail=1
  fi
  if [ "$fail" = 0 ] && printf '%s\n' "$1" > "$tmp" 2>/dev/null && mv -f "$tmp" "$RR_DIR/.cursor" 2>/dev/null; then
    rr_gap_clear main cursor-write
  else
    rm -f "$tmp" 2>/dev/null
    rr_gap main cursor-write failed "the next pass resumes from the last cursor written"
  fi
}

# One task of route n: open its request when it is ready and has none open.
discover() {  # <route-n> <mate/task>
  local n=$1 task=${2#*/} home key
  home="ROUTE_HOME_REQ_$n"
  home=${!home}
  # A task whose request is already open was handled in the first half.
  for key in $(rr_open_keys); do
    grep -qx "task=$task" "$RR_DIR/$key" 2>/dev/null \
      && grep -qx "requester=${2%%/*}" "$RR_DIR/$key" 2>/dev/null && return 0
  done
  rr_ready "$n" "$home" "$task"
  [ "$READY" = ready ] || return 0
  open_request "$n" "$task"
}

# --- the reviewing mate's side ------------------------------------------------
# claim, admit, launched and repair run with FM_HOME set to the reviewing
# mate's home; they find main through its parent binding and write only in
# their own home. They print refusals and never write main's gaps.
R_HOME='' R_STATE='' ADM_ERR=''
phys() { (CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P); }

reviewer_side() {  # 0 bound, 3 no parent binding, 1 the binding cannot be used
  local text
  RR_GAP_QUIET=1
  DEADLINE=$(( $(rr_now) + $(rr_limit ADMIT 60) ))
  R_HOME=$(phys "$MAIN") || { ADM_ERR="this home cannot be resolved"; return 1; }
  R_STATE=$STATE
  rr_read BINDING "$(rr_limit BINDING 2)" text file "$R_HOME/.fm-secondmate-parent"
  case "$RR_ANSWER" in
    ok) ;;
    missing) ADM_ERR="this home has no parent binding"; return 3 ;;
    *) ADM_ERR="the parent binding read $RR_ANSWER"; return 1 ;;
  esac
  printf '%s\n' "$text" > "$TMPD/binding"
  if ! fm_secondmate_parent_record_parse "$TMPD/binding" || [ "$FM_SECONDMATE_PARENT_ROUTE" != local ]; then
    ADM_ERR="the parent binding names no local main home"
    return 1
  fi
  MAIN=$FM_SECONDMATE_PARENT_HOME STATE=$MAIN/state CONFIG=$MAIN/config DATA=$MAIN/data
  RR_DIR=$STATE/review-requests ROUTE_FILE=$CONFIG/review-route
}

load_route() {  # read 1; 0 only on an ok, accepted route file
  local text
  rr_read ROUTE "$(rr_limit ROUTE 2)" text file "$ROUTE_FILE"
  [ "$RR_ANSWER" != ok ] || rr_route_parse "$text" || RR_ANSWER=failed
  [ "$RR_ANSWER" = ok ]
}

# admission <key>: the one admission check, run under the admission lock for
# every claim and reviewer start that names a request. Rereads the route, the
# request record, both mates' homes and every readiness fact, including the
# forge head. 1 with ADM_ERR on any answer that is not a fresh ok.
admission() {
  local key=$1 text n hq hv
  load_route || { ADM_ERR="the route file read $RR_ANSWER${RR_ROUTE_ERROR:+ ($RR_ROUTE_ERROR)}"; return 1; }
  rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { ADM_ERR="the request record read $RR_ANSWER"; return 1; }
  rr_record_load "$text"
  [ "$RQ_key" = "$key" ] && [ "$RQ_open" = 1 ] || { ADM_ERR="the request is not open${RQ_end_reason:+ ($RQ_end_reason)}"; return 1; }
  n=$(rr_route_for_repo "$RQ_repo") || { ADM_ERR="no route names $RQ_repo"; return 1; }
  [ "$(rr_route_get line "$n")" = "$RQ_route" ] || { ADM_ERR="the route changed since the request was made"; return 1; }
  rr_read REGISTRY "$(rr_limit REGISTRY 2)" REGISTRY_TEXT file "$DATA/secondmates.md"
  REGISTRY_ANSWER=$RR_ANSWER
  resolve_route_homes
  hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  [ -n "${!hq}" ] && [ -n "${!hv}" ] || { ADM_ERR="the route's mates are not in the registry (read $REGISTRY_ANSWER)"; return 1; }
  [ "$(phys "${!hv}")" = "$R_HOME" ] || { ADM_ERR="this home is not the route's reviewing mate"; return 1; }
  [ "${!hq}" = "$RQ_requester_home" ] && [ "${!hv}" = "$RQ_reviewer_home" ] || { ADM_ERR="a mate's home moved"; return 1; }
  RR_LAST_GAP=
  rr_ready "$n" "$RQ_requester_home" "$RQ_task"
  [ "$READY" = ready ] || { ADM_ERR="the change is not ready for review now: ${END:-${WHY:-${RR_LAST_GAP:-$READY}}}"; return 1; }
  [ "$P_head" = "$RQ_head" ] || { ADM_ERR="the head moved from $RQ_head to $P_head"; return 1; }
}

admit_lock() {
  mkdir -p "$R_STATE/review-claims" "$R_STATE/review-launches" || { ADM_ERR="cannot create the claim folders"; return 1; }
  fm_lock_acquire_wait_max "$R_STATE/review-claims/.admit.lock" "$(rr_limit ADMIT_LOCK 60)" \
    || { ADM_ERR="another admission held the lock"; return 1; }
  ADMIT_LOCKED=1
}

admit_unlock() {
  [ "${ADMIT_LOCKED:-0}" = 1 ] || return 0
  ADMIT_LOCKED=0
  fm_lock_release "$R_STATE/review-claims/.admit.lock" || true
}

# The claim of <key> into CL_job/CL_occ ('' = none); 1 when it cannot be read.
read_claim() {
  local text
  CL_job='' CL_occ=''
  rr_read CLAIM "$(rr_limit CLAIM 2)" text file "$R_STATE/review-claims/$1/claim"
  case "$RR_ANSWER" in
    ok) CL_job=$(rr_field "$text" job) || CL_job=; CL_occ=$(rr_field "$text" occurrence) || CL_occ= ;;
    missing) ;;
    *) ADM_ERR="the claim read $RR_ANSWER"; return 1 ;;
  esac
}

write_claim() {  # <key> <job> <adopted 0|1>: the claim for RQ_*'s occurrence
  local d="$R_STATE/review-claims/$1" tmp
  mkdir -p "$d" || return 1
  [ ! -e "$d/claim" ] || mv -f "$d/claim" "$d/claim.replaced.$(rr_now).$$" || return 1
  tmp="$d/.claim.tmp.$$"
  if ! printf 'schema=%s\nkey=%s\noccurrence=%s\njob=%s\nhead=%s\npr_url=%s\nadopted=%s\nclaimed_at=%s\n' \
    "$RR_SCHEMA" "$1" "$RQ_occurrence" "$2" "$RQ_head" "$RQ_pr_url" "$3" "$(rr_utc)" > "$tmp" \
    || ! mv -f "$tmp" "$d/claim"; then
    rm -f "$tmp"
    return 1
  fi
}

# Claim <key> for <job> under the lock: once per occurrence.
claim_locked() {  # <key> <job> <adopted>
  admission "$1" || return 1
  read_claim "$1" || return 1
  if [ "$CL_occ" = "$RQ_occurrence" ]; then
    [ "$CL_job" = "$2" ] || { ADM_ERR="occurrence $RQ_occurrence is already claimed by $CL_job"; return 1; }
    return 0
  fi
  write_claim "$1" "$2" "$3" || { ADM_ERR="the claim could not be written"; return 1; }
}

cmd_claim() {  # <key> <job>
  local key=${1:-} job=${2:-} rc=0
  case "$key" in ''|*[!0-9a-f]*) usage >&2; return 2 ;; esac
  case "$job" in ''|*[!A-Za-z0-9._-]*) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  reviewer_side && admit_lock && claim_locked "$key" "$job" 0 || rc=1
  admit_unlock
  [ "$rc" = 0 ] || { echo "fm-review-request: claim of $key refused: $ADM_ERR" >&2; return 1; }
  echo "claimed: review request $key (occurrence $RQ_occurrence) for $RQ_pr_url at head $RQ_head by $job"
}

# Write the launch receipt of RQ_*'s occurrence for <job> started by <pid>.
write_receipt() {  # <key> <job> <pid>
  local f tmp start
  start=$(fm_pid_start_time "$3" 2>/dev/null) || start=
  f="$R_STATE/review-launches/$2.$(rr_now).$3"
  tmp="$R_STATE/review-launches/.$2.tmp.$$"
  if ! printf 'schema=%s\nkey=%s\noccurrence=%s\njob=%s\nhead=%s\npr_url=%s\npid=%s\npid_start=%s\nadmitted_at=%s\nendpoint=\n' \
    "$RR_SCHEMA" "$1" "$RQ_occurrence" "$2" "$P_head" "$RQ_pr_url" "$3" "$start" "$(rr_utc)" > "$tmp" \
    || ! mv -f "$tmp" "$f"; then
    rm -f "$tmp"
    ADM_ERR="the launch receipt could not be written"
    return 1
  fi
  RECEIPT=$f
}

# A start that names <key>: its job must hold the claim, and no other
# reviewer may be running, starting or unknown for that occurrence.
admit_keyed() {  # <key> <job> <pid>
  local mine
  admission "$1" || return 1
  read_claim "$1" || return 1
  [ "$CL_occ" = "$RQ_occurrence" ] || { ADM_ERR="occurrence $RQ_occurrence is not claimed; run fm-review-request.sh claim $1 $2 first"; return 1; }
  [ "$CL_job" = "$2" ] || { ADM_ERR="occurrence $RQ_occurrence is claimed by $CL_job, not $2"; return 1; }
  reviewer_states "$R_STATE" "$1" "$RQ_occurrence" || { ADM_ERR="the launch receipts read $RR_ANSWER"; return 1; }
  case "$(rstate_worst "" "$2")" in
    running|starting|unknown) ADM_ERR="another reviewer holds occurrence $RQ_occurrence"; return 1 ;;
  esac
  # The same job again is the same reviewer; one whose spawn still runs or
  # whose task record exists is refused (the spawn's own guard covers the rest).
  mine=$(rstate_worst "$2")
  case "$mine" in running|starting) ADM_ERR="reviewer $2 is already $mine"; return 1 ;; esac
  write_receipt "$1" "$2" "$3"
}

# A start with only "Review of: <pull request>": adopt the one open request
# on that pull request's live head; refuse on ambiguity or while another
# reviewer holds that head; otherwise it is an ordinary manual start.
admit_manual() {  # <url> <job> <pid>
  local url=$1 job=$2 text repo n keys k count=0 cand='' live claims ck cocc cjob chead st
  case "$url" in https://*/*/*/pull/[0-9]*) ;; *) return 0 ;; esac
  load_route || return 0
  repo=${url#https://} repo=${repo%/pull/*}
  n=$(rr_route_for_repo "$repo") || return 0
  for k in $(rr_open_keys); do
    grep -qxF "pr_url=$url" "$RR_DIR/$k" 2>/dev/null || continue
    count=$((count + 1)) cand=$k
  done
  rr_read CLAIM "$(rr_limit CLAIM 2)" claims claims "$R_STATE/review-claims" "$url"
  case "$RR_ANSWER" in ok|missing) ;; *) ADM_ERR="this home's claims read $RR_ANSWER"; return 1 ;; esac
  [ "$count" -gt 0 ] || [ -n "$claims" ] || return 0
  rr_read FORGE "$(rr_limit FORGE 8)" text pr "$url"
  live=
  [ "$RR_ANSWER" != ok ] || live=$(printf '%s' "$text" | jq -r '.headRefOid // ""' 2>/dev/null) || live=
  [ -n "$live" ] || { ADM_ERR="the live head of $url read ${RR_ANSWER}; resolve it with fm-review-request.sh claim"; return 1; }
  while IFS=$'\t' read -r ck cocc cjob chead; do
    [ -n "$ck" ] && [ "$chead" = "$live" ] || continue
    reviewer_states "$R_STATE" "$ck" "$cocc" || { ADM_ERR="the launch receipts read $RR_ANSWER"; return 1; }
    st=$(rstate_worst)
    case "$st" in
      running|starting|unknown) ADM_ERR="reviewer $cjob already holds $url at $live ($st)"; return 1 ;;
      none) [ "$ck" != "$cand" ] || [ "$cjob" = "$job" ] || { ADM_ERR="request $ck is claimed by $cjob; start that job with Review request: $ck"; return 1; } ;;
    esac
  done <<< "$claims"
  [ "$count" -gt 0 ] || return 0
  [ "$count" -eq 1 ] || { ADM_ERR="$count open requests name $url; resolve which one with fm-review-request.sh claim before any start"; return 1; }
  grep -qxF "head=$live" "$RR_DIR/$cand" 2>/dev/null \
    || { ADM_ERR="the open request $cand is not on the live head $live; resolve it with fm-review-request.sh claim before any start"; return 1; }
  claim_locked "$cand" "$job" 1 || return 1
  admit_keyed "$cand" "$job" "$3"
}

cmd_admit() {  # <job> --pid <pid> [--key <key>] [--review-of <ref>]
  local job=${1:-} pid='' key='' ref='' rc=0 b
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --pid) pid=${2:-}; shift 2 ;;
      --key) key=${2:-}; shift 2 ;;
      --review-of) ref=${2:-}; shift 2 ;;
      *) usage >&2; return 2 ;;
    esac
  done
  case "$job" in ''|*[!A-Za-z0-9._-]*) usage >&2; return 2 ;; esac
  case "$pid" in ''|*[!0-9]*) usage >&2; return 2 ;; esac
  case "$key" in *[!0-9a-f]*) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  RECEIPT=
  reviewer_side || b=$?
  if [ "${b:-0}" != 0 ]; then
    # Without main, only a start that names a request is refused.
    [ -z "$key" ] && return 0
    echo "fm-review-request: start of $job for review request $key refused: $ADM_ERR" >&2
    return 1
  fi
  admit_lock || rc=1
  if [ "$rc" = 0 ]; then
    if [ -n "$key" ]; then admit_keyed "$key" "$job" "$pid" || rc=1
    else admit_manual "$ref" "$job" "$pid" || rc=1; fi
  fi
  admit_unlock
  [ "$rc" = 0 ] || { echo "fm-review-request: start of $job refused: $ADM_ERR" >&2; return 1; }
  [ -z "$RECEIPT" ] || printf '%s\n' "$RECEIPT"
}

cmd_launched() {  # <receipt> <endpoint>: record the endpoint the start opened
  local f=${1:-} tmp
  case "$f" in "$STATE"/review-launches/*) ;; *) usage >&2; return 2 ;; esac
  [ -f "$f" ] && [ ! -L "$f" ] && [ -n "${2:-}" ] || return 1
  tmp="$f.tmp.$$"
  if ! { grep -v '^endpoint=' "$f"; printf 'endpoint=%s\n' "$2"; } > "$tmp" || ! mv -f "$tmp" "$f"; then
    rm -f "$tmp"
    return 1
  fi
}

cmd_repair() {  # <key> [--release [--endpoint-gone]]
  local key=${1:-} release=0 gone=0 st d
  case "$key" in ''|*[!0-9a-f]*) usage >&2; return 2 ;; esac
  shift
  for a in "$@"; do case "$a" in --release) release=1 ;; --endpoint-gone) gone=1 ;; *) usage >&2; return 2 ;; esac; done
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  RR_GAP_QUIET=1
  R_STATE=$STATE
  DEADLINE=$(( $(rr_now) + $(rr_limit ADMIT 60) ))
  read_claim "$key" || { echo "review request $key: $ADM_ERR" >&2; return 1; }
  [ -n "$CL_job" ] || { echo "review request $key: no claim in this home"; return 0; }
  reviewer_states "$R_STATE" "$key" "$CL_occ" || { echo "review request $key: the launch receipts read $RR_ANSWER" >&2; return 1; }
  st=$(rstate_worst)
  printf 'claim: %s occurrence %s by %s\nreviewer: %s\n' "$key" "$CL_occ" "$CL_job" "$st"
  printf '%s' "$RSTATES" | sed 's/^/receipt: /'
  [ "$release" = 1 ] || return 0
  case "$st" in
    none|ended) ;;
    unknown) [ "$gone" = 1 ] || { echo "not released: whether $CL_job runs is unknown; check its terminal and pass --endpoint-gone once it is proven gone" >&2; return 1; } ;;
    *) echo "not released: reviewer $CL_job is $st" >&2; return 1 ;;
  esac
  d="$R_STATE/review-claims/$key"
  mv -f "$d/claim" "$d/claim.released.$(rr_now).$$" || return 1
  echo "released: the claim of $key by $CL_job (kept as a released claim)"
}

cmd_show() {  # <key>
  local key=${1:-} text repo host owner name live mark login n
  case "$key" in ''|*[!0-9a-f]*) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { echo "review request $key: the record read $RR_ANSWER; no verdict"; return 1; }
  rr_record_load "$text"
  printf 'request: %s (occurrence %s)\nrepository: %s\npull request: %s\nhead: %s\nphase: %s\nowner: %s\nnext: %s\nfound: %s\nphase since: %s\n' \
    "$RQ_key" "$RQ_occurrence" "$RQ_repo" "$RQ_pr_url" "$RQ_head" "$RQ_phase" "${RQ_owner:-none}" "$RQ_next" "$RQ_created_at" "$RQ_phase_at"
  [ -z "$RQ_end_reason" ] || printf 'ended: %s\n' "$RQ_end_reason"
  printf 'view: %s\n' "$(view_text)"
  repo=$RQ_repo host=${repo%%/*} owner=${repo#*/} name=${owner#*/} owner=${owner%%/*}
  login=$(route_login "$RQ_route")
  rr_read FORGE "$(rr_limit FORGE 8)" text pr "$RQ_pr_url"
  live=
  [ "$RR_ANSWER" != ok ] || live=$(printf '%s' "$text" | jq -r '.headRefOid // ""' 2>/dev/null) || live=
  if [ -z "$live" ]; then
    echo "verdict: none (the live head read ${RR_ANSWER}; no proof)"
    return 0
  fi
  echo "live head: $live"
  if [ "$live" != "$RQ_head" ]; then
    echo "verdict: none (the live head is not this request's head $RQ_head)"
    return 0
  fi
  rr_read CHECKS "$(rr_limit CHECKS 8)" text statuses "$host" "$owner" "$name" "$live"
  if [ "$RR_ANSWER" != ok ]; then
    echo "verdict: none (the marks on $live read $RR_ANSWER; no proof)"
    return 0
  fi
  mark=$(printf '%s\n' "$text" | awk -F '\t' -v c="$RQ_kind" -v l="$login" '$1 == c && $3 == l { print $2 "\t" $4; exit }')
  n=${mark%%$'\t'*}
  case "$n" in
    success) printf 'verdict: reviewed (%s from %s on %s) result: %s\n' "$RQ_kind" "$login" "$live" "${mark#*$'\t'}" ;;
    failure|error) printf 'verdict: changes needed (%s from %s on %s) result: %s\n' "$RQ_kind" "$login" "$live" "${mark#*$'\t'}" ;;
    *) printf 'verdict: none (missing proof: no %s mark from %s on %s)\n' "$RQ_kind" "$login" "$live" ;;
  esac
}

cmd_report() {  # [count]
  local want=${1:-10} f k text c r line rows=''
  case "$want" in *[!0-9]*|0) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  DEADLINE=$(( $(rr_now) + $(rr_limit REPORT 60) ))
  for k in $(for f in "$RR_DIR"/*; do
      case "${f##*/}" in *.*|*[!0-9a-f]*) continue ;; esac
      grep -q '^sent_at=.' "$f" 2>/dev/null && printf '%s %s\n' "$(sed -n 's/^created_at=//p' "$f")" "${f##*/}"
    done | sort -r | head -n "$want" | cut -d' ' -f2); do
    rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$k"
    [ "$RR_ANSWER" = ok ] || { echo "report: the request $k read $RR_ANSWER" >&2; return 1; }
    rr_record_load "$text"
    rr_read CLAIM "$(capped CLAIM 2)" c file "$RQ_reviewer_home/state/review-claims/$k/claim"
    case "$RR_ANSWER" in ok|missing) ;; *) echo "report: the claim of $k read $RR_ANSWER" >&2; return 1 ;; esac
    rr_read LAUNCHES "$(capped LAUNCHES 2)" r receipts "$RQ_reviewer_home/state/review-launches" "$k" "$RQ_occurrence"
    case "$RR_ANSWER" in ok|missing) ;; *) echo "report: the receipts of $k read $RR_ANSWER" >&2; return 1 ;; esac
    line=$(printf '%s\n' "$r" | awk -F '\037' -v found="$RQ_created_at" -v claimed="$( [ "$(rr_field "$c" occurrence)" = "$RQ_occurrence" ] && echo yes || echo no)" '
      $4 != "" && !seen[$1]++ { n++; if (first == "" || $6 < first) first = $6 }
      END { printf "%s\t%s\t%d\t%s\n", found, claimed, n, first }')
    rows="$rows$k $RQ_occurrence $RQ_pr_url $RQ_head $RQ_phase"$'\t'"$line"$'\n'
  done
  printf '%s' "$rows" | jq -Rrs 'split("\n") | map(select(. != "") | split("\t")) |
    map({id: .[0], claimed: .[2], starts: (.[3] | tonumber),
         secs: (if .[4] == "" then null else ((.[4] | fromdate) - (.[1] | fromdate)) end)}) as $r |
    ($r[] | "\(.id): claimed \(.claimed), reviewer starts \(.starts), ready to start \(if .secs == null then "not started" else "\(.secs)s" end)"),
    "requests: \($r | length), unclaimed: \([$r[] | select(.claimed == "no")] | length), duplicate starts: \([$r[] | .starts - 1 | select(. > 0)] | add // 0), longest ready to start: \([$r[] | .secs // empty] | max | if . == null then "none" else "\(.)s" end)"'
}

case "${1:-}" in
  scan) cmd_scan ;;
  report) shift; cmd_report "$@" ;;
  show) shift; cmd_show "$@" ;;
  claim) shift; cmd_claim "$@" ;;
  admit) shift; cmd_admit "$@" ;;
  launched) shift; cmd_launched "$@" ;;
  repair) shift; cmd_repair "$@" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
