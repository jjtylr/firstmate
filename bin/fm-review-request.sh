#!/usr/bin/env bash
# shellcheck disable=SC2034 # RQ_*, P_* and WHY are read indirectly or kept for show.
# fm-review-request.sh - track a required review from a frozen commit to its
# verdict, through the main home, without anyone relaying messages.
#
# Usage:
#   FM_HOME=<main home> fm-review-request.sh scan
#   FM_HOME=<main home> fm-review-request.sh show <key>
#
# The route file, the key, the records and the read rule are owned by
# bin/fm-review-request-lib.sh; docs/configuration.md "Review requests
# (config/review-route)" owns turning delivery on and off.
#
# scan runs in the main home from bin/fm-watch.sh's check sweep, whenever
# config/review-route exists or a request record exists, and prints one line
# per new gap or exhausted delivery (the watcher turns them into one
# `check: review-request:` wake). One scan runs at a time; a scan that finds
# another running exits quietly. A pass has FM_REVIEW_REQUEST_SCAN_BUDGET
# seconds (default 15, never more than FM_CHECK_TIMEOUT minus 5). Its first
# half covers the route file, the mate registry, every open request and the
# listing of each requesting mate's tasks (the listing has its own limit and
# never runs past the first half); the second half is reserved for discovering
# tasks with no open request, resuming after the last cursor written, and it
# also gets whatever the first half left.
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
# show <key> reads the record once and the live head once and prints the
# request; it names a verdict only when the review mark from the route's login
# is on the live head, and otherwise names the missing proof.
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

usage() {
  sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//'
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

request_text() {
  printf 'review request %s (occurrence %s): %s needs the %s review of %s at head %s, built by %s task %s. Claim it with fm-review-request.sh claim %s <job> before starting the reviewer, and put "Review request: %s" in its brief. Only the %s mark from %s on that head clears it.' \
    "$RQ_key" "$RQ_occurrence" "$RQ_repo" "$RQ_kind" "$RQ_pr_url" "$RQ_head" "$RQ_requester" "$RQ_task" \
    "$RQ_key" "$RQ_key" "$RQ_kind" "$(route_login "$RQ_route")"
}

route_login() { local w; for w in $1; do case "$w" in login=*) echo "${w#login=}"; return ;; esac; done; }

end_text() {
  printf 'review request %s (occurrence %s) for %s at head %s has ended: %s. Start no reviewer for it.' \
    "$RQ_key" "$RQ_occurrence" "$RQ_pr_url" "$RQ_head" "$RQ_end_reason"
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
  rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 0; }
  if send_text "$RQ_reviewer" "$id" "$(request_text)"; then
    RQ_sent_at=$(rr_utc)
    RQ_phase=requested
    RQ_phase_at=$RQ_sent_at
    RQ_owner=$RQ_reviewer
    RQ_next="$RQ_reviewer claims the request and starts one reviewer"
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
    if send_text "$mate" "$id" "$(end_text)"; then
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
  READY=unknown END='' WHY='' P_pr='' P_head='' P_number='' P_branch=''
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
  # Newest first, in the forge's own order: the first mark from the login counts.
  mark=$(printf '%s\n' "$statuses" | awk -F '\t' -v c="$review" -v l="$login" '$1 == c && $3 == l { print $2; exit }')
  case "$mark" in
    success) READY=marked; return ;;
    failure|error) READY=changes-needed; return ;;
  esac
  guard_state=$(printf '%s' "$text" | jq -r --arg g "$guard" \
    '[.statusCheckRollup[]? | select((.context // .name) == $g) | (.state // .conclusion // .status // "")] | first // ""' 2>/dev/null) \
    || { rr_gap "$subj" pull-request failed "the guard state could not be read"; return; }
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
      return 0
    fi
    occ=$(( ${RQ_occurrence:-1} + 1 ))
  fi
  local f
  for f in $RR_RECORD_FIELDS; do printf -v "RQ_$f" '%s' ''; done
  RQ_key=$key RQ_occurrence=$occ RQ_open=1 RQ_phase=found
  RQ_repo=$repo RQ_pr=$P_number RQ_pr_url=$P_pr RQ_head=$P_head RQ_kind=$kind
  RQ_route=$(rr_route_get line "$n")
  RQ_requester=$(rr_route_get requester "$n") RQ_reviewer=$(rr_route_get reviewer "$n")
  local hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  RQ_requester_home=${!hq} RQ_reviewer_home=${!hv}
  RQ_task=$task RQ_created_at=$(rr_utc) RQ_phase_at=$RQ_created_at RQ_attempts=0
  if [ "$RR_DELIVER" = on ]; then
    RQ_owner=main RQ_next="main delivers the request to $RQ_reviewer"
  else
    RQ_owner=$RQ_requester RQ_next="automatic delivery is off: ask $RQ_reviewer for the review by hand or turn delivery on"
  fi
  rr_record_write "$key" || { rr_gap "$key" record-write failed; return 0; }
  rr_record_log "$key" "found occurrence=$occ head=$P_head task=$RQ_requester/$task"
  deliver_request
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
    ready) deliver_request ;;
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
  [ "$live" = "$RQ_head" ] || echo "note: the live head is not the request's head"
}

case "${1:-}" in
  scan) cmd_scan ;;
  show) shift; cmd_show "$@" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
