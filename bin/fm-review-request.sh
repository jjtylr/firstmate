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
# one line per new gap for one `check: review-request:` wake. A pass has
# FM_REVIEW_REQUEST_SCAN_BUDGET seconds (25, at most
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
# (with "deliver on") saves the request notice as owed and sends it with
# bin/fm-send.sh --fire-and-forget to the reviewing mate, under a delivery id
# fixed per key, occurrence, notice and mate. Every notice (the request, each
# phase view, a verdict with its result link, an end, an escalation) is saved
# as owed before it is sent and marked told only on fm-send's receipt; a
# resend uses the same id and text, so it lands on the inbox record already
# written. Each owed notice is tried once a pass and reported once past three
# attempts; ending, rerouting or a route change never deletes one. With
# delivery off nothing is owed or sent, and every request is still found,
# kept and ended. A reviewer already started for the key (by hand, or from an
# earlier opening) is adopted: nothing is delivered for it.
#
# An open request ends, for good, and both mates are owed the end once its
# request was owed, when:
#   withdrawn: task gone | closed | draft | held | <stop verb> | review not required
#   superseded            the recorded or forge head moved (the new head is a new key)
#   route-changed         the route file is missing, unreadable or refused, the
#                         repository has no route, its route line changed, or a
#                         mate's home moved
# A request ended on a head that is ready again opens a new occurrence.
# A read that is not ok, or a save that fails, ends, sends and clears nothing
# for that request this pass; the gap is written and reported once
# (bin/fm-review-request-lib.sh). A failed record listing stops the pass.
#
# Time: each open request, each request with an owed notice and each
# discovered task has its own limit (FM_REVIEW_REQUEST_REQUEST_LIMIT, 8) inside
# the pass, sends included; requests are visited oldest visit first
# (state/review-requests/.visits), and one that runs out of time waits for the
# next pass and is reported once.
#
# Each pass works out an open request's phase from recorded facts alone:
# marked or changes-needed (the mark on the head), reviewer-started (a launch
# receipt for the key whose job's task record exists), waiting-capacity (a
# capacity wait in main's state/review-turns/waits for the claimed job in the
# reviewing home, deferred after the claim), picked-up (a claim, or the
# delivery's record in the inbox's handled/), requested or found. Each phase,
# and each guard state after a verdict, is owed to both mates as the same
# view (head, owner and next action, timestamps, the result link); the guard
# never counts as proof. A marked head whose guard passed ends the request as
# reviewed. The guard's state is the newest of its runs in the rollup read
# with the head; a missing rollup, or several runs that cannot be ordered, is
# unknown even with a mark present. No pickup one pickup window after the
# request was told (the route file's pickup line, 15 minutes) gets one re-wake
# on the same delivery id; a second window gets one escalation per stall to
# the reviewing mate, owed to both. No progress after a claim or start for
# FM_REVIEW_REQUEST_PROGRESS_STALL_LIMIT seconds (7200) is escalated the same
# way to the mate that owes the next action. A capacity wait is never a stall.
#
# show <key> reads the record once, lists the notices still owed, and names a
# verdict and its link only when the current route's login's review mark is
# read fresh on the live head, the request's, in that call.
# report [count] lists the newest <count> (10) delivered or adopted requests
# with their reviewer starts (every launch receipt of the key that recorded an
# endpoint, whatever its job or opening), unknown starts, whether each was
# ever claimed and the time from found to the first start, then the totals;
# it only reads, and fails when a mate's record cannot be read.
#
# The reviewing mate's side runs in its own home, finds main through its
# parent binding and writes only there. One admission lock,
# state/review-claims/.admit.lock, covers claim, every keyed start, every
# manual start of a routed repository and repair --release. claim and a keyed
# start reread the route file, the request record (whose own tuple must give
# its key), both mates' homes and every readiness fact, and the task's current
# pull request must be the key's. admit, run by bin/fm-spawn.sh as the last
# step before the endpoint, admits "Review request: <key>" only for the
# claim's job, only when the brief's "Review of:" names the key's pull
# request, and only while no reviewer of the key, from any opening, is
# running, starting or unknown, whatever its job. It writes
# state/review-launches/<job>.<epoch>.<pid>, then reads the pull request's head
# once more: it must be the key's commit, and it and its read time go into the
# receipt and into the launch brief ("Review head:"); any other answer refuses
# the start and marks the receipt refused. launched adds the endpoint once the
# task record is published. A receipt's reviewer is running while its job's
# task record exists, starting while its spawn runs, ended once it launched
# and was cleaned up or was settled gone, and unknown when its spawn ended
# before recording an endpoint; an unknown reviewer holds every start for the
# key until the reviewing mate settles it with repair <key> --release
# --endpoint-gone, never on a timeout. A start with only "Review of: <pull
# request>" is an ordinary start, with no lock, folder or receipt, when no
# route names its repository or this home is not the route's reviewing mate;
# when the route file or registry cannot be read it still runs and leaves a
# receipt with no key if it can. Otherwise, under the lock, it reads the live
# head, is refused while a reviewer holds that head's key, while another job
# holds its claim, or while open requests name the pull request only on other
# heads, adopts the open request on the live head when it can be claimed, and
# writes its receipt with the head before the same last head read. A relaunch
# is never gated. repair <key> shows the claim and the key's receipts;
# --release moves the claim aside only while no reviewer runs or starts.
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RR_CMD="$SCRIPT_DIR/fm-review-request.sh"

# --- readers, run by rr_read under its time limit --------------------------
# Exit 0 with the answer on stdout, 3 when the thing is missing, any other
# status when the read failed. grep's 1 means no match; any other nonzero
# status, a failed sort or a failed awk fails the whole read.
if [ "${1:-}" = _read ]; then
  shift
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_TEST_DELAY:-}" ]; then
    for d in ${FM_REVIEW_REQUEST_TEST_DELAY//,/ }; do
      [ "${d%%=*}" != "${FM_RR_SEAM:-}" ] || sleep "${d#*=}"
    done
  fi
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_TEST_FAIL:-}" ]; then
    case ",$FM_REVIEW_REQUEST_TEST_FAIL," in *",${FM_RR_SEAM:-}:$1,"*) exit 1 ;; esac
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
      st=("${PIPESTATUS[@]}")
      [ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] || exit 1
      exit 0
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
      # Launch receipts for one key, from every opening of it, and the
      # manual receipts with no key for one pull request: one line each, its
      # fields separated by \037 so an empty field keeps its place.
      [ -d "$1" ] && [ ! -L "$1" ] || exit 3
      for f in "$1"/*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        awk -F= -v k="$2" -v u="$3" '{ v[$1] = substr($0, length($1) + 2) }
          END { if (v["key"] == k || (v["key"] == "" && u != "" && tolower(v["pr_url"]) == u))
            printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n", v["job"], v["pid"], v["pid_start"],
              v["endpoint"], v["head"], v["admitted_at"], v["refused"], v["settled"], v["launched_at"] }' "$f" || exit 1
      done
      exit 0
      ;;
    acked)
      # Whether a delivery's record sits in an inbox's handled/.
      [ -d "$1" ] || { echo no; exit 0; }
      set -- "$1" "$2" "$1"/*.msg
      [ -e "$3" ] || { echo no; exit 0; }
      rc=0
      grep -lF -- "$2" "${@:3}" >/dev/null 2>&1 || rc=$?
      case "$rc" in 0) echo yes ;; 1) echo no ;; *) exit 1 ;; esac
      exit 0
      ;;
    waits)
      # Whether a capacity wait of <home>'s <job>, deferred at or after
      # <since>, names <pull request>.
      [ -d "$1" ] || { echo no; exit 0; }
      for f in "$1"/*--"$2"; do
        [ -f "$f" ] || continue
        awk -F= -v u="$3" -v h="$4" -v s="$5" '{ v[$1] = substr($0, length($1) + 2) }
          END { exit !(tolower(v["review_of"]) == u && v["home"] == h && v["deferred_at"] + 0 >= s + 0) }' "$f" \
          && { echo yes; exit 0; }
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

# --- notices -----------------------------------------------------------------
# Every notice is saved as owed before it is sent, as
# <key>.notices/<n>-<epoch>.<delivery id>.owed, and renamed .told only on
# bin/fm-send.sh's receipt (exit 0). A resend uses the same delivery id and
# text, so it lands on the inbox record already written. Nothing deletes a
# notice: ending, rerouting or a route change leaves each owed one to be sent.
send_text() {  # <mate> <delivery-id> <text>
  local l rc=0
  l=$(capped SEND 8)
  [ "$l" -ge 1 ] || return 124
  fm_run_timed "$l" env FM_HOME="$MAIN" bash "$SEND_CMD" "$1" \
    --fire-and-forget "$2" "$3" >/dev/null 2>&1 || rc=$?
  return "$rc"
}

notice_dir() { printf '%s/%s.notices\n' "$RR_DIR" "$1"; }

notice_state() {  # <key> <delivery-id> -> owed, told or none
  local f
  for f in "$(notice_dir "$1")"/*."$2".told "$(notice_dir "$1")"/*."$2".owed; do
    [ -e "$f" ] || continue
    case "$f" in *.told) echo told ;; *) echo owed ;; esac
    return 0
  done
  echo none
}

# owe <mate> <tag> <text> [force]: save one notice of the request in RQ_* as
# owed, once per tag and mate. Without force it is saved only while delivery
# is on. 1 when it could not be saved; nothing is sent then.
owe() {
  local id d tmp n=0 f
  [ "$RR_DELIVER" = on ] || [ -n "${4:-}" ] || return 0
  id=$(rr_delivery_id "$RQ_key" "$RQ_occurrence" "$2" "$1") || return 1
  [ "$(notice_state "$RQ_key" "$id")" = none ] || return 0
  d=$(notice_dir "$RQ_key")
  for f in "$d"/*.owed "$d"/*.told; do [ ! -e "$f" ] || n=$((n + 1)); done
  tmp="$d/.owe.$$"
  if mkdir -p "$d" && printf 'schema=%s\nmate=%s\ntag=%s\nid=%s\nattempts=0\ntext=[rr %s] %s\n' \
      "$RR_SCHEMA" "$1" "$2" "$id" "$id" "$3" > "$tmp" \
    && mv -f "$tmp" "$d/$(printf '%05d' "$n")-$(rr_now).$id.owed"; then
    rr_gap_clear "$RQ_key" notice-save
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  rr_gap "$RQ_key" notice-save failed "a notice could not be saved, so nothing was sent"
  return 1
}

# flush_notices <key>: send each owed notice of <key> oldest first, at most
# once a pass each, while delivery is on or the route file cannot be used.
TRIED=' '
flush_notices() {
  local d f text mate id n msg tmp rc=0
  [ "$RR_DELIVER" = on ] || [ "${ROUTE_OK:-1}" = 0 ] || return 0
  d=$(notice_dir "$1")
  [ -d "$d" ] || return 0
  for f in "$d"/*.owed; do
    [ -f "$f" ] || continue
    case "$TRIED" in *" $f "*) continue ;; esac
    # A send needs room to finish; one cut short waits, uncounted, for the next pass.
    [ $((DEADLINE - $(rr_now))) -ge 2 ] || return 1
    TRIED="$TRIED$f "
    rr_read NOTICE "$(capped NOTICE 2)" text file "$f"
    [ "$RR_ANSWER" = ok ] || { rr_gap "$1" notice-read "$RR_ANSWER"; return 1; }
    mate=$(rr_field "$text" mate) id=$(rr_field "$text" id) msg=$(rr_field "$text" text)
    n=$(rr_field "$text" attempts) || n=0
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    # The attempt is counted before it is made.
    tmp="$d/.attempt.$$"
    if ! printf '%s\n' "$text" | sed "s/^attempts=.*/attempts=$((n + 1))/" > "$tmp" || ! mv -f "$tmp" "$f"; then
      rm -f "$tmp" 2>/dev/null
      rr_gap "$1" notice-save failed "an attempt could not be counted, so nothing was sent"
      return 1
    fi
    if send_text "$mate" "$id" "$msg"; then
      mv -f "$f" "${f%.owed}.told" || { rr_gap "$1" notice-told failed "sent; it is resent on the same delivery id"; return 1; }
      rr_gap_clear "$1" "notice-$id"
    else
      rc=1
      [ $((n + 1)) -lt "$SEND_MAX" ] \
        || rr_gap "$1" "notice-$id" failed "not delivered to $mate after $((n + 1)) attempts; still owed and tried each pass"
    fi
  done
  return "$rc"
}

# The request text, fixed when it is owed, so every resend is byte-identical.
request_text() {
  printf '%s Claim it with fm-review-request.sh claim %s <job> before starting the reviewer, and put "Review request: %s" and "Review of: %s" in its brief. Only the %s mark from %s on that head clears it.' \
    "$(view_text)" "$RQ_key" "$RQ_key" "$RQ_pr_url" "$RQ_kind" "$(route_login "$RQ_route")"
}

# The shared view: the same head, owner, timestamps and next action for both
# mates, fixed when the phase is written.
view_text() {
  printf 'review request %s (occurrence %s) for %s at head %s: %s since %s, found %s; next action owed by %s: %s.' \
    "$RQ_key" "$RQ_occurrence" "$RQ_pr_url" "$RQ_head" "$RQ_phase" "$RQ_phase_at" "$RQ_created_at" "${RQ_owner:-nobody}" "$RQ_next"
  [ -z "$RQ_result_url" ] || printf ' Result: %s.' "$RQ_result_url"
  [ -z "$RQ_guard_state" ] || printf ' Guard %s (shown separately, never proof): %s.' "$(route_field guard "$RQ_route")" "$RQ_guard_state"
}

route_field() { local w; for w in $2; do case "$w" in "$1"=*) echo "${w#"$1"=}"; return ;; esac; done; }
route_login() { route_field login "$1"; }

end_text() {
  printf 'review request %s (occurrence %s) for %s at head %s has ended: %s. Start no reviewer for it.' \
    "$RQ_key" "$RQ_occurrence" "$RQ_pr_url" "$RQ_head" "$RQ_end_reason"
}

# Deliver the open request in RQ_*: write the record, owe the request, send.
# A reviewer already started for the key, by hand or from an earlier opening,
# is adopted instead: nothing is delivered for it. 1 when this pass stops.
deliver_request() {
  local id
  [ "$RR_DELIVER" = on ] && [ -z "$RQ_sent_at" ] || return 0
  id=$(rr_delivery_id "$RQ_key" "$RQ_occurrence" requested "$RQ_reviewer") || return 1
  if [ "$(notice_state "$RQ_key" "$id")" = none ]; then
    reviewer_states "$RQ_reviewer_home/state" "$RQ_key" "$(rr_canon "$RQ_pr_url")" \
      || { rr_gap "$RQ_key" launches "$RR_ANSWER" "nothing is delivered while whether a reviewer runs is unknown"; return 1; }
    case "$(rstate_worst)" in running|starting|unknown) return 0 ;; esac
    RQ_delivery_id=$id
    [ "$RQ_phase" = requested ] || set_phase requested
    rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 1; }
    owe "$RQ_reviewer" requested "$(request_text)" || return 1
  fi
  flush_notices "$RQ_key" || true
  [ "$(notice_state "$RQ_key" "$id")" = told ] || return 0
  RQ_sent_at=$(rr_utc) RQ_sent_epoch=$(rr_now)
  rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 1; }
  rr_record_log "$RQ_key" "requested occurrence=$RQ_occurrence delivery=$id"
}

# End the request in RQ_* for good; both mates are owed the end once its
# request was owed. 1 when the end could not be saved: nothing is sent, and
# the next pass, reading the same facts, ends it again.
end_request() {  # <reason>
  RQ_open=0 RQ_phase=ended RQ_end_reason=$1 RQ_ended_at=$(rr_utc)
  RQ_phase_at=$RQ_ended_at RQ_owner='' RQ_next="none: the request ended ($1)"
  rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed "the end ($1) is acted on again next pass"; return 1; }
  rr_record_log "$RQ_key" "ended occurrence=$RQ_occurrence reason=$1"
  if [ -n "$RQ_delivery_id" ]; then
    owe "$RQ_reviewer" end "$(end_text)" force && owe "$RQ_requester" end "$(end_text)" force || return 1
  fi
  flush_notices "$RQ_key" || true
}

# --- phases ------------------------------------------------------------------
set_phase() {  # <phase>: the phase, its time and who owes the next action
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

# Launch receipts in <state-dir> for <key> (every opening of it) and the
# manual receipts with no key for <canonical pull request>, into RSTATES, one
# "<job> <state>" line each: running (its task record exists, which stands
# for the reviewer because a terminal's absence cannot be proven everywhere),
# starting (its spawn still runs), ended (it launched and was cleaned up, or
# the reviewing mate settled it gone) or unknown (its spawn ended before any
# endpoint was recorded). A refused receipt launched nothing. 1 when a read
# was not ok, with RR_ANSWER.
RSTATES=
reviewer_states() {
  local text job pid pstart ep head at refused settled launched m
  RSTATES=
  rr_read LAUNCHES "$(capped LAUNCHES 2)" text receipts "$1/review-launches" "$2" "${3:-}"
  case "$RR_ANSWER" in ok) ;; missing) return 0 ;; *) return 1 ;; esac
  while IFS=$'\037' read -r job pid pstart ep head at refused settled launched; do
    [ -n "$job" ] && [ -z "$refused" ] || continue
    [ -z "$settled" ] || { RSTATES="$RSTATES$job ended"$'\n'; continue; }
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

rstate_worst() {
  printf '%s' "$RSTATES" | awk '
    BEGIN { r["none"] = 0; r["ended"] = 1; r["unknown"] = 2; r["starting"] = 3; r["running"] = 4; best = "none" }
    NF == 2 && r[$2] > r[best] { best = $2 }
    END { print best }'
}

# The phase of the open request in RQ_* from the reviewing mate's records.
# Sets PH and RJOB; 1 when a read leaves it unknown (the gap is written).
reviewer_phase() {
  local text r="$RQ_reviewer_home/state" st since
  RJOB='' since=0
  rr_read CLAIM "$(capped CLAIM 2)" text file "$r/review-claims/$RQ_key/claim"
  case "$RR_ANSWER" in
    ok) [ "$(rr_field "$text" occurrence)" != "$RQ_occurrence" ] || { RJOB=$(rr_field "$text" job); since=$(rr_field "$text" claimed_epoch) || since=0; } ;;
    missing) ;;
    *) rr_gap "$RQ_key" claim "$RR_ANSWER" "the review phase is unknown"; return 1 ;;
  esac
  rr_gap_clear "$RQ_key" claim
  reviewer_states "$r" "$RQ_key" "$(rr_canon "$RQ_pr_url")" \
    || { rr_gap "$RQ_key" launches "$RR_ANSWER" "whether a reviewer runs is unknown"; return 1; }
  rr_gap_clear "$RQ_key" launches
  st=$(rstate_worst)
  if [ "$st" = running ]; then
    [ -n "$RJOB" ] || RJOB=$(printf '%s' "$RSTATES" | awk '$2 == "running" { print $1; exit }')
    PH='reviewer-started'
    return 0
  fi
  if [ "$st" = unknown ]; then
    rr_gap "$RQ_key" reviewer unknown "a reviewer start left no task record and no running spawn"
    owe "$RQ_reviewer" "unknown" "review request $RQ_key for $RQ_pr_url at head $RQ_head: a reviewer start for it left no task record and no running spawn, so whether a reviewer runs is unknown. No reviewer starts for it, of any job, until you settle it: check that job's terminal, then run fm-review-request.sh repair $RQ_key --release --endpoint-gone once it is proven gone." || return 1
  fi
  if [ -n "$RJOB" ]; then
    rr_read WAITS "$(capped WAITS 2)" text waits "$MAIN/state/review-turns/waits" "$RJOB" "$(rr_canon "$RQ_pr_url")" "$RQ_reviewer_home" "${since:-0}"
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
  if [ -n "$RQ_delivery_id" ]; then PH=requested; else PH=found; fi
}

# Write the phase the facts give, owe both mates the same view once per phase
# (and per guard state after a verdict), and escalate a stall once.
settle_phase() {
  local changed=0 tag
  case "$READY" in
    marked) PH=marked RJOB=$RQ_job ;;
    changes-needed) PH=changes-needed RJOB=$RQ_job ;;
    *) reviewer_phase || return 1 ;;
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
    rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 1; }
    rr_record_log "$RQ_key" "phase $RQ_phase occurrence=$RQ_occurrence owner=$RQ_owner${RQ_guard_state:+ guard=$RQ_guard_state}"
  fi
  if [ "$PH" != found ]; then
    tag="$RQ_phase${RQ_guard_state:+/$RQ_guard_state}"
    owe "$RQ_reviewer" "$tag" "$(view_text)" && owe "$RQ_requester" "$tag" "$(view_text)" || return 1
    flush_notices "$RQ_key" || true
  fi
  # A verdict whose guard has passed ends the request: nothing is left to do.
  if [ "$PH" = marked ] && [ "$RQ_guard_state" = SUCCESS ]; then
    end_request "reviewed: the $RQ_kind mark is on the head and the guard passed"
    return
  fi
  stall_check
}

# No pickup: one re-wake on the same delivery id after one pickup window, then
# one escalation per stall after a second. No progress after a claim or start:
# one escalation per stall. Each escalation goes to the mate that owes the next
# action and is shown to both. A capacity wait is its own phase, never a stall.
stall_check() {
  local now since text f tag
  now=$(rr_now)
  case "$RQ_phase" in
    requested)
      [ -n "$RQ_sent_epoch" ] || return 0
      since=$((now - RQ_sent_epoch))
      [ "$since" -ge "$RR_PICKUP" ] || return 0
      if [ -z "$RQ_rewake_at" ]; then
        RQ_rewake_at=$(rr_utc)
        rr_record_write "$RQ_key" || { rr_gap "$RQ_key" record-write failed; return 1; }
        rr_record_log "$RQ_key" "re-wake occurrence=$RQ_occurrence delivery=$RQ_delivery_id"
        for f in "$(notice_dir "$RQ_key")"/*."$RQ_delivery_id".told; do
          [ -f "$f" ] || continue
          rr_read NOTICE "$(capped NOTICE 2)" text file "$f"
          [ "$RR_ANSWER" != ok ] || send_text "$RQ_reviewer" "$RQ_delivery_id" "$(rr_field "$text" text)" || true
        done
        return 0
      fi
      [ "$since" -ge $((2 * RR_PICKUP)) ] || return 0 ;;
    picked-up|reviewer-started)
      [ $((now - ${RQ_phase_epoch:-0})) -ge "$(rr_limit PROGRESS_STALL 7200)" ] || return 0 ;;
    *) return 0 ;;
  esac
  tag="stall-$RQ_phase-$RQ_phase_epoch"
  rr_gap "$RQ_key" "$tag" stalled "$RQ_owner owes: $RQ_next"
  text="review request $RQ_key (occurrence $RQ_occurrence) for $RQ_pr_url at head $RQ_head has stalled: $RQ_phase since $RQ_phase_at with no progress. $RQ_owner owes the next action: $RQ_next."
  owe "$RQ_owner" "$tag" "$text" || return 1
  [ "$RQ_owner" = "$RQ_requester" ] || owe "$RQ_requester" "$tag" "$text" || return 1
  [ "$RQ_owner" = "$RQ_reviewer" ] || owe "$RQ_reviewer" "$tag" "$text" || return 1
  flush_notices "$RQ_key" || true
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
# rr_ready <route-n> <home> <task>: sets READY to ready, not, unknown, marked
# or changes-needed, with END (an end reason for an open request, or empty)
# and the P_* facts. Every read that is not ok records its gap before this
# returns.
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
  case "$(rr_canon "$pr")" in
    "https://$repo/pull/"[0-9]*) number=${pr##*/} ;;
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
  # The typed verb is read from a scratch copy; a copy that fails is unknown.
  if { [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_TEST_SCRATCH_FAIL:-}" ]; } \
    || ! printf '%s\n' "$text" > "$TMPD/status" 2>/dev/null; then
    rr_gap "$subj" status failed "its scratch copy could not be written"; return
  fi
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

  # The guard's need and its run on this head are settled before any mark is
  # read: a missing list, a failed read or a guard run that cannot be told
  # apart from an older one is unknown, even with a success mark present.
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
  # The rollup comes in the same answer as headRefOid, so it is this head's;
  # of several runs of the guard the newest by its start counts.
  guard_state=$(printf '%s' "$text" | jq -r --arg g "$guard" '
    if (.statusCheckRollup | type) != "array" then "?missing" else
    [.statusCheckRollup[] | select((.context // .name) == $g)] as $r |
    def st: if (.conclusion // "") != "" then .conclusion else (.state // .status // "") end;
    if ($r | length) == 0 then "none"
    elif ($r | length) == 1 then ($r[0] | st)
    elif all($r[]; (.startedAt // "") != "") then ($r | sort_by(.startedAt) | last | st)
    else "?ambiguous" end end' 2>/dev/null) || guard_state='?unreadable'
  case "$guard_state" in
    '?missing') rr_gap "$subj" checks missing "the check list of $head is missing"; return ;;
    '?'*|'') rr_gap "$subj" guard failed "which $guard run on $head is current is unknown (${guard_state#\?})"; return ;;
  esac
  rr_gap_clear "$subj" checks
  rr_gap_clear "$subj" guard
  if ! printf '%s\n' "$required" | grep -Fxq -- "$guard"; then
    READY=not END="withdrawn: review not required" WHY="$guard is not a required check on $base"
    return
  fi
  P_guard=$guard_state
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
REQ_LIMIT=$(rr_limit REQUEST 8)
VISITS='' VISITED=''

# Keys to visit, oldest visit first: every open request and every request
# with an owed notice. 1 when the records could not be listed.
visit_order() {
  local keys f k o
  keys=$(rr_open_keys) || return 1
  for f in "$RR_DIR"/*.notices; do
    [ -d "$f" ] || continue
    for o in "$f"/*.owed; do [ ! -e "$o" ] || { k=${f##*/}; keys="$keys"$'\n'"${k%.notices}"; break; }; done
  done
  printf '%s\n' "$keys" | awk 'NR == FNR { if ($2 != "") v[$2] = $1; next }
    $1 != "" && !seen[$1]++ { printf "%d %s\n", v[$1] + 0, $1 }' <(printf '%s\n' "$VISITS") - \
    | LC_ALL=C sort -k1,1n -k2,2 | cut -d' ' -f2
}

# Visit one key inside its own time limit, never past <until>.
visit() {  # <key> <until> <what: recheck|final <why>>
  local key=$1 stop
  stop=$(( $(rr_now) + REQ_LIMIT ))
  [ "$stop" -le "$2" ] || stop=$2
  DEADLINE=$stop
  shift 2
  case "$1" in
    recheck) recheck_open "$key" ;;
    final) final_one "$key" "$2" ;;
  esac
  flush_notices "$key" || true
  if [ "$(rr_now)" -ge "$stop" ]; then
    rr_gap "$key" scan blocked "its time ran out; it waits for the next pass"
  else
    rr_gap_clear "$key" scan
  fi
  VISITED="$VISITED$(rr_now) $key"$'\n'
}

save_visits() {
  local tmp="$RR_DIR/.visits.tmp.$$"
  if printf '%s\n%s\n' "$VISITED" "$VISITS" | awk 'NF == 2 && !seen[$2]++' > "$tmp" && mv -f "$tmp" "$RR_DIR/.visits"; then
    rr_gap_clear main visits-write
  else
    rm -f "$tmp" 2>/dev/null
    rr_gap main visits-write failed "the next pass orders requests by key"
  fi
}

final_one() {  # <key> <why>: end an open request as route-changed
  local text
  rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$1"
  [ "$RR_ANSWER" = ok ] || { rr_gap "$1" record "$RR_ANSWER"; return 0; }
  rr_record_load "$text"
  [ "$RQ_open" = 1 ] || return 0
  end_request "route-changed: $2"
}

# Open (or reopen as a new occurrence) the request for a ready task.
# 1 when it could not be saved.
open_request() {  # <route-n> <task>
  local n=$1 task=$2 repo kind key text occ=1 f
  repo=$(rr_route_get repo "$n")
  kind=$(rr_route_get review "$n")
  key=$(rr_key "$repo" "$P_number" "$P_head" "$kind") || return 1
  if [ -e "$RR_DIR/$key" ]; then
    rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$key"
    [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER" "not rewritten from a guess"; return 1; }
    rr_gap_clear "$key" record
    rr_record_load "$text"
    if [ "$RQ_open" = 1 ]; then
      deliver_request || return 1
      settle_phase
      return
    fi
    occ=$(( ${RQ_occurrence:-1} + 1 ))
  fi
  for f in $RR_RECORD_FIELDS; do printf -v "RQ_$f" '%s' ''; done
  RQ_key=$key RQ_occurrence=$occ RQ_open=1
  RQ_repo=$repo RQ_pr=$P_number RQ_pr_url=$P_pr RQ_head=$P_head RQ_kind=$kind
  RQ_route=$(rr_route_get line "$n")
  RQ_requester=$(rr_route_get requester "$n") RQ_reviewer=$(rr_route_get reviewer "$n")
  local hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  RQ_requester_home=${!hq} RQ_reviewer_home=${!hv}
  RQ_task=$task RQ_created_at=$(rr_utc)
  set_phase found
  rr_record_write "$key" || { rr_gap "$key" record-write failed; return 1; }
  rr_record_log "$key" "found occurrence=$occ head=$P_head task=$RQ_requester/$task"
  deliver_request || return 1
  settle_phase
}

# Re-check one open request.
recheck_open() {  # <key>
  local key=$1 text n line hq hv task
  rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER" "not rewritten from a guess"; return 0; }
  rr_gap_clear "$key" record
  rr_record_load "$text"
  [ "$RQ_open" = 1 ] || return 0
  if ! n=$(rr_route_for_repo "$RQ_repo"); then
    end_request "route-changed: no route for $RQ_repo"
    return
  fi
  line=$(rr_route_get line "$n")
  hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  [ -n "${!hq}" ] && [ -n "${!hv}" ] || return 0
  task=$RQ_task
  if [ "$line" != "$RQ_route" ] || [ "${!hq}" != "$RQ_requester_home" ] || [ "${!hv}" != "$RQ_reviewer_home" ]; then
    end_request "route-changed: the route or a mate's home changed" || return 1
    rr_ready "$n" "${!hq}" "$task"
    [ "$READY" != ready ] || open_request "$n" "$task"
    return
  fi
  rr_ready "$n" "$RQ_requester_home" "$task"
  if [ -n "$P_head" ] && [ "$P_head" != "$RQ_head" ]; then
    end_request superseded || return 1
    [ "$READY" != ready ] || open_request "$n" "$task"
    return
  fi
  case "$READY" in
    ready) deliver_request || return 1; settle_phase ;;
    marked|changes-needed) settle_phase ;;
    not) [ -z "$END" ] || end_request "$END" ;;
  esac
}

cmd_scan() {
  local start budget cap half lock text key keys i list task cursor tasks t u pos total started phase_end
  start=$(rr_now)
  budget=$(rr_limit SCAN_BUDGET 25)
  [ -n "${FM_REVIEW_REQUEST_SCAN_BUDGET:-}" ] && budget=$FM_REVIEW_REQUEST_SCAN_BUDGET
  case "$budget" in ''|*[!0-9]*|0) budget=25 ;; esac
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
  if [ -e "$RR_DIR/.visits" ]; then
    rr_read VISITS "$(capped VISITS 2)" VISITS file "$RR_DIR/.visits"
    [ "$RR_ANSWER" = ok ] || { VISITS=; rr_gap main visits "$RR_ANSWER" "requests are visited in key order"; }
  fi

  # Read 1: the route file. Anything but ok ends every open request.
  ROUTE_OK=1
  if [ ! -e "$ROUTE_FILE" ] && [ ! -L "$ROUTE_FILE" ]; then
    RR_ANSWER=missing
  else
    rr_read ROUTE "$(rr_limit ROUTE 2)" text file "$ROUTE_FILE"
    if [ "$RR_ANSWER" = ok ] && ! rr_route_parse "$text"; then
      RR_ANSWER=failed
    fi
  fi
  if [ "$RR_ANSWER" != ok ]; then
    ROUTE_OK=0 RR_DELIVER=off
    local why="the route file read $RR_ANSWER${RR_ROUTE_ERROR:+ ($RR_ROUTE_ERROR)}"
    if ! keys=$(visit_order); then
      rr_gap main records failed "the request records could not be listed"
    else
      [ -z "$keys" ] && [ ! -e "$ROUTE_FILE" ] && [ ! -L "$ROUTE_FILE" ] || rr_gap main route "$RR_ANSWER" "$RR_ROUTE_ERROR"
      for key in $keys; do
        [ $(( start + budget - $(rr_now) )) -ge 1 ] || break
        visit "$key" $((start + budget)) final "$why"
      done
      save_visits
    fi
    fm_lock_release "$lock"
    return 0
  fi
  rr_gap_clear main route

  # Read 2: the mate registry.
  rr_read REGISTRY "$(capped REGISTRY 2)" REGISTRY_TEXT file "$DATA/secondmates.md"
  REGISTRY_ANSWER=$RR_ANSWER
  resolve_route_homes

  # First half: every open request and every owed notice, oldest visit
  # first, each inside its own limit; the listing's limit is kept back.
  phase_end=$((half - $(rr_limit LIST 3)))
  if ! keys=$(visit_order); then
    rr_gap main records failed "the request records could not be listed; nothing is found or delivered this pass"
    fm_lock_release "$lock"
    return 0
  fi
  rr_gap_clear main records
  for key in $keys; do
    [ $((phase_end - $(rr_now))) -ge 1 ] || break
    visit "$key" "$phase_end" recheck
  done
  save_visits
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

  # Second half: discovery in stable order, resuming after the cursor. A
  # task that could not be saved stops discovery, so the cursor never passes it.
  cursor=
  if [ -e "$RR_DIR/.cursor" ]; then
    rr_read CURSOR "$(capped CURSOR 2)" cursor file "$RR_DIR/.cursor"
    [ "$RR_ANSWER" = ok ] || cursor=
  fi
  OPEN_TASKS=
  for key in $(rr_open_keys || echo '?'); do
    [ "$key" != '?' ] || { fm_lock_release "$lock"; return 0; }
    rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
    [ "$RR_ANSWER" = ok ] || { rr_gap "$key" record "$RR_ANSWER"; fm_lock_release "$lock"; return 0; }
    OPEN_TASKS="$OPEN_TASKS $(rr_field "$text" requester)/$(rr_field "$text" task) "
  done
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
    [ $((start + budget - $(rr_now))) -ge 1 ] || break
    i=$(( (pos + started) % total + 1 ))
    t=${!i}
    started=$((started + 1))
    DEADLINE=$(( $(rr_now) + REQ_LIMIT ))
    [ "$DEADLINE" -le $((start + budget)) ] || DEADLINE=$((start + budget))
    discover "${t#*:}" "${t%%:*}" || break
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
# 1 when the request could not be saved.
discover() {  # <route-n> <mate/task>
  local n=$1 home
  case "$OPEN_TASKS" in *" $2 "*) return 0 ;; esac
  home="ROUTE_HOME_REQ_$n"
  home=${!home}
  rr_ready "$n" "$home" "${2#*/}"
  [ "$READY" = ready ] || return 0
  open_request "$n" "${2#*/}"
}

# --- the reviewing mate's side ------------------------------------------------
# claim, admit, launched and repair run with FM_HOME set to the reviewing
# mate's home; they find main through its parent binding and write only in
# their own home. They print refusals and never write main's gaps. One
# admission lock, state/review-claims/.admit.lock, covers claim, every keyed
# start, every manual start of a routed repository and repair.
R_HOME='' R_STATE='' ADM_ERR='' RECEIPT='' FINAL_HEAD='' FINAL_AT=''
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
  printf '%s\n' "$text" > "$TMPD/binding" || { ADM_ERR="the parent binding could not be copied"; return 1; }
  if ! fm_secondmate_parent_record_parse "$TMPD/binding" || [ "$FM_SECONDMATE_PARENT_ROUTE" != local ]; then
    ADM_ERR="the parent binding names no local main home"
    return 1
  fi
  MAIN=$FM_SECONDMATE_PARENT_HOME STATE=$MAIN/state CONFIG=$MAIN/config DATA=$MAIN/data
  RR_DIR=$STATE/review-requests ROUTE_FILE=$CONFIG/review-route
}

load_route() {  # read 1: 0 on an ok, accepted file; RR_ANSWER missing when there is none
  local text
  rr_read ROUTE "$(rr_limit ROUTE 2)" text file "$ROUTE_FILE"
  [ "$RR_ANSWER" != ok ] || rr_route_parse "$text" || RR_ANSWER=failed
  [ "$RR_ANSWER" = ok ]
}

# Whether this home is route n's reviewing mate: 0 yes, 1 no, 2 unknown.
this_reviews() {  # <route-n>
  local hv
  rr_read REGISTRY "$(rr_limit REGISTRY 2)" REGISTRY_TEXT file "$DATA/secondmates.md"
  REGISTRY_ANSWER=$RR_ANSWER
  [ "$REGISTRY_ANSWER" = ok ] || return 2
  resolve_route_homes
  hv="ROUTE_HOME_REV_$1"
  [ -n "${!hv}" ] || return 2
  [ "$(phys "${!hv}")" = "$R_HOME" ] || return 1
}

# admission <key> [brief pull request]: the one admission check for every
# claim and keyed start. Rereads the route, the request record, both mates'
# homes and every readiness fact, including the forge head, and checks that
# the record's own tuple gives this key and that the task's current pull
# request (and the brief's, for a start) name the key's repository and
# number. 1 with ADM_ERR on any answer that is not a fresh ok.
admission() {
  local key=$1 brief=${2:-} text n hq hv
  load_route || { ADM_ERR="the route file read $RR_ANSWER${RR_ROUTE_ERROR:+ ($RR_ROUTE_ERROR)}"; return 1; }
  rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { ADM_ERR="the request record read $RR_ANSWER"; return 1; }
  rr_record_load "$text"
  [ "$RQ_key" = "$key" ] && [ "$RQ_open" = 1 ] || { ADM_ERR="the request is not open${RQ_end_reason:+ ($RQ_end_reason)}"; return 1; }
  [ "$(rr_key "$RQ_repo" "$RQ_pr" "$RQ_head" "$RQ_kind")" = "$key" ] \
    && [ "$(rr_canon "$RQ_pr_url")" = "https://$(rr_canon "$RQ_repo")/pull/$RQ_pr" ] \
    || { ADM_ERR="the request record does not give its own key"; return 1; }
  n=$(rr_route_for_repo "$RQ_repo") || { ADM_ERR="no route names $RQ_repo"; return 1; }
  [ "$(rr_route_get line "$n")" = "$RQ_route" ] || { ADM_ERR="the route changed since the request was made"; return 1; }
  this_reviews "$n"
  case $? in 0) ;; 1) ADM_ERR="this home is not the route's reviewing mate"; return 1 ;;
    *) ADM_ERR="the route's mates are not in the registry (read $REGISTRY_ANSWER)"; return 1 ;; esac
  hq="ROUTE_HOME_REQ_$n" hv="ROUTE_HOME_REV_$n"
  [ "${!hq}" = "$RQ_requester_home" ] && [ "${!hv}" = "$RQ_reviewer_home" ] || { ADM_ERR="a mate's home moved"; return 1; }
  RR_LAST_GAP=
  rr_ready "$n" "$RQ_requester_home" "$RQ_task"
  [ "$READY" = ready ] || { ADM_ERR="the change is not ready for review now: ${END:-${WHY:-${RR_LAST_GAP:-$READY}}}"; return 1; }
  [ "$P_head" = "$RQ_head" ] || { ADM_ERR="the head moved from $RQ_head to $P_head"; return 1; }
  [ "$(rr_canon "$P_pr")" = "$(rr_canon "$RQ_pr_url")" ] || { ADM_ERR="the task's pull request is now $P_pr, not $RQ_pr_url"; return 1; }
  [ "$#" -lt 2 ] || [ "$(rr_canon "$brief")" = "$(rr_canon "$RQ_pr_url")" ] \
    || { ADM_ERR="the brief's pull request (${brief:-none}) is not the request's $RQ_pr_url"; return 1; }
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

# The claim for RQ_*'s occurrence; an older claim is kept aside, linked
# before the new one replaces it.
write_claim() {  # <key> <job> <adopted 0|1>
  local d="$R_STATE/review-claims/$1" tmp
  mkdir -p "$d" || return 1
  tmp="$d/.claim.tmp.$$"
  printf 'schema=%s\nkey=%s\noccurrence=%s\njob=%s\nhead=%s\npr_url=%s\nadopted=%s\nclaimed_at=%s\nclaimed_epoch=%s\n' \
    "$RR_SCHEMA" "$1" "$RQ_occurrence" "$2" "$RQ_head" "$RQ_pr_url" "$3" "$(rr_utc)" "$(rr_now)" > "$tmp" \
    || { rm -f "$tmp"; return 1; }
  if [ -e "$d/claim" ]; then ln "$d/claim" "$d/claim.replaced.$(rr_now).$$" || { rm -f "$tmp"; return 1; }; fi
  mv -f "$tmp" "$d/claim" || { rm -f "$tmp"; return 1; }
}

claim_locked() {  # <key> <job> <adopted>: once per occurrence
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

# Write a launch receipt: <key> may be empty for a manual start whose route
# could not be read. Sets RECEIPT.
write_receipt() {  # <key> <job> <pid> <pull request> <head> <occurrence> <manual>
  local f tmp start
  start=$(fm_pid_start_time "$3" 2>/dev/null) || start=
  f="$R_STATE/review-launches/$2.$(rr_now).$3"
  tmp="$R_STATE/review-launches/.$2.tmp.$$"
  if ! printf 'schema=%s\nkey=%s\noccurrence=%s\njob=%s\nhead=%s\npr_url=%s\npid=%s\npid_start=%s\nmanual=%s\nadmitted_at=%s\nendpoint=\n' \
    "$RR_SCHEMA" "$1" "$6" "$2" "$5" "$(rr_canon "$4")" "$3" "$start" "$7" "$(rr_utc)" > "$tmp" \
    || ! mv -f "$tmp" "$f"; then
    rm -f "$tmp"
    ADM_ERR="the launch receipt could not be written"
    return 1
  fi
  RECEIPT=$f
}

receipt_add() {  # <receipt> <line>...: rewrite the receipt with lines added
  local f=$1 tmp="$1.tmp.$$"
  shift
  if { cat -- "$f" && printf '%s\n' "$@"; } > "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# The last read before the endpoint: the pull request's head, read under the
# lock after the claim and the receipt are written. It must be <head>; it and
# its read time go into the receipt. Anything else refuses the start and marks
# the receipt refused (one that cannot be marked stays unknown, so it holds).
final_head() {  # <pull request> <head>
  local text live
  rr_read FINAL_HEAD "$(rr_limit FINAL_HEAD 8)" text pr "$1"
  live=
  [ "$RR_ANSWER" != ok ] || live=$(printf '%s' "$text" | jq -r '.headRefOid // ""' 2>/dev/null) || live=
  FINAL_AT=$(rr_utc)
  if [ -n "$live" ] && [ "$live" = "$2" ] && receipt_add "$RECEIPT" "head_read=$live" "head_read_at=$FINAL_AT"; then
    FINAL_HEAD=$live
    return 0
  fi
  ADM_ERR="the head of $1 read just before launch was ${live:-not read ($RR_ANSWER)}, not $2"
  receipt_add "$RECEIPT" "refused=$ADM_ERR" || true
  return 1
}

# No reviewer may run, be starting or be unknown for <key> (from any opening)
# or for <pull request> by hand, whatever its job.
no_other_reviewer() {  # <key> <pull request>
  local st
  reviewer_states "$R_STATE" "$1" "$(rr_canon "$2")" || { ADM_ERR="the launch receipts read $RR_ANSWER"; return 1; }
  st=$(rstate_worst)
  case "$st" in
    running|starting|unknown)
      ADM_ERR="a reviewer for $2 is $st ($(printf '%s' "$RSTATES" | awk -v s="$st" '$2 == s { print $1; exit }'))"
      [ "$st" != unknown ] || ADM_ERR="$ADM_ERR; settle it with fm-review-request.sh repair $1 --release --endpoint-gone"
      return 1 ;;
  esac
}

# A start that names <key>: its job holds the claim, the brief's pull request
# is the request's, and no reviewer holds the key.
admit_keyed() {  # <key> <job> <pid> <brief pull request>
  admission "$1" "$4" || return 1
  read_claim "$1" || return 1
  [ "$CL_occ" = "$RQ_occurrence" ] || { ADM_ERR="occurrence $RQ_occurrence is not claimed; run fm-review-request.sh claim $1 $2 first"; return 1; }
  [ "$CL_job" = "$2" ] || { ADM_ERR="occurrence $RQ_occurrence is claimed by $CL_job, not $2"; return 1; }
  no_other_reviewer "$1" "$RQ_pr_url" || return 1
  write_receipt "$1" "$2" "$3" "$RQ_pr_url" "$RQ_head" "$RQ_occurrence" 0 || return 1
  final_head "$RQ_pr_url" "$RQ_head"
}

# A start with only "Review of: <pull request>". With no route for its
# repository it is an ordinary start: no lock, no folder, no receipt. When
# the route file or registry cannot be read it still runs and leaves a
# receipt with no key if it can. Otherwise, under the lock: the live head is
# read, no reviewer may hold that head's key, an open request on another head
# is a question for the reviewing mate first, the open request on the live
# head is adopted when it can be claimed, and a receipt with the head read is
# written before the final head read.
admit_manual() {  # <url> <job> <pid>
  local url job=$2 repo n text live key k found=0 other=0 b=0
  url=$(rr_canon "$1")
  case "$url" in https://*/*/*/pull/[0-9]*) ;; *) return 0 ;; esac
  repo=${url#https://} repo=${repo%/pull/*}
  reviewer_side || b=$?
  case "$b" in 0) ;; 3) return 0 ;; *) manual_unrouted "$1" "$job" "$3"; return 0 ;; esac
  if ! load_route; then
    [ "$RR_ANSWER" = missing ] || manual_unrouted "$1" "$job" "$3"
    return 0
  fi
  n=$(rr_route_for_repo "$repo") || return 0
  this_reviews "$n"
  case $? in 0) ;; 1) return 0 ;; *) manual_unrouted "$1" "$job" "$3"; return 0 ;; esac
  admit_lock || return 1
  rr_read FORGE "$(rr_limit FORGE 8)" text pr "$1"
  live=
  [ "$RR_ANSWER" != ok ] || live=$(printf '%s' "$text" | jq -r '.headRefOid // ""' 2>/dev/null) || live=
  [ -n "$live" ] || { ADM_ERR="the live head of $1 read ${RR_ANSWER}; no start until it can be read"; return 1; }
  key=$(rr_key "$repo" "${url##*/}" "$live" "$(rr_route_get review "$n")") || { ADM_ERR="no key"; return 1; }
  no_other_reviewer "$key" "$1" || return 1
  read_claim "$key" || return 1
  keys=$(rr_open_keys) || { ADM_ERR="the request records could not be listed"; return 1; }
  for k in $keys; do
    rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$k"
    [ "$RR_ANSWER" = ok ] || { ADM_ERR="the request record $k read $RR_ANSWER"; return 1; }
    [ "$(rr_canon "$(rr_field "$text" pr_url)")" = "$url" ] || continue
    if [ "$k" = "$key" ]; then found=1; else other=$((other + 1)); fi
  done
  if [ "$found" = 0 ] && [ "$other" -gt 0 ]; then
    ADM_ERR="$other open request(s) name $1 on a head other than the live $live; resolve it with fm-review-request.sh claim before any start"
    return 1
  fi
  if [ "$found" = 1 ]; then
    rr_record_load "$(cat -- "$RR_DIR/$key" 2>/dev/null)"
    if [ -n "$CL_job" ] && [ "$CL_occ" = "$RQ_occurrence" ] && [ "$CL_job" != "$job" ]; then
      ADM_ERR="request $key is claimed by $CL_job; start that job with Review request: $key"
      return 1
    fi
    claim_locked "$key" "$job" 1 || ADM_ERR=
  fi
  write_receipt "$key" "$job" "$3" "$1" "$live" "${RQ_occurrence:-}" 1 || return 1
  final_head "$1" "$live"
}

# A manual start whose route cannot be read: it runs, and leaves a receipt
# with no key if it can, so the scan adopts it before delivering anything.
manual_unrouted() {  # <url> <job> <pid>
  R_STATE=${R_STATE:-$STATE}
  if ! mkdir -p "$R_STATE/review-launches" 2>/dev/null || ! write_receipt '' "$2" "$3" "$1" '' '' 1 2>/dev/null; then
    RECEIPT=
    echo "fm-review-request: warning: the review route could not be read ($ADM_ERR${RR_ROUTE_ERROR:+; $RR_ROUTE_ERROR}) and no launch receipt could be written for $2; a request for $1 may still be delivered" >&2
  fi
}

cmd_admit() {  # <job> --pid <pid> [--key <key>] [--review-of <ref>]
  local job=${1:-} pid='' key='' ref='' rc=0 b=0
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
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  RECEIPT=
  if [ -n "$key" ]; then
    case "$key" in
      *[!0-9a-f]*|????????????????????*) echo "fm-review-request: start of $job refused: the brief's Review request line ($key) names no single request key" >&2; return 1 ;;
    esac
    [ "${#key}" = 16 ] || { echo "fm-review-request: start of $job refused: the brief's Review request line ($key) names no single request key" >&2; return 1; }
    reviewer_side || b=$?
    if [ "$b" = 0 ] && load_route; then
      admit_lock && admit_keyed "$key" "$job" "$pid" "$ref" || rc=1
    else
      [ "$b" != 0 ] || ADM_ERR="the route file read $RR_ANSWER${RR_ROUTE_ERROR:+ ($RR_ROUTE_ERROR)}"
      rc=1
    fi
  else
    admit_manual "$ref" "$job" "$pid" || rc=1
  fi
  admit_unlock
  [ "$rc" = 0 ] || { echo "fm-review-request: start of $job${key:+ for review request $key} refused: $ADM_ERR" >&2; return 1; }
  [ -z "$RECEIPT" ] || printf '%s\t%s\t%s\n' "$RECEIPT" "$FINAL_HEAD" "$FINAL_AT"
}

cmd_launched() {  # <receipt> <endpoint>: record the endpoint the start opened
  local f=${1:-} tmp rc=0
  case "$f" in "$STATE"/review-launches/*) ;; *) usage >&2; return 2 ;; esac
  [ -f "$f" ] && [ ! -L "$f" ] && [ -n "${2:-}" ] || return 1
  tmp="$f.tmp.$$"
  { grep -v -e '^endpoint=' -e '^launched_at=' "$f" || rc=$?; printf 'endpoint=%s\nlaunched_at=%s\n' "$2" "$(rr_utc)"; } > "$tmp" || rc=2
  if [ "$rc" -gt 1 ] || ! mv -f "$tmp" "$f"; then
    rm -f "$tmp"
    return 1
  fi
}

# repair <key>: show the claim and every receipt for the key. --release, under
# the admission lock, moves the claim aside only when no reviewer for the key
# runs or is starting; an unknown one needs --endpoint-gone, after the
# reviewing mate has checked its terminal, which settles those receipts gone.
cmd_repair() {  # <key> [--release [--endpoint-gone]]
  local key=${1:-} release=0 gone=0 st d f a text rc=0
  case "$key" in ''|*[!0-9a-f]*) usage >&2; return 2 ;; esac
  shift
  for a in "$@"; do case "$a" in --release) release=1 ;; --endpoint-gone) gone=1 ;; *) usage >&2; return 2 ;; esac; done
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  RR_GAP_QUIET=1
  R_STATE=$STATE
  DEADLINE=$(( $(rr_now) + $(rr_limit ADMIT 60) ))
  if [ "$release" = 1 ]; then admit_lock || { echo "review request $key: $ADM_ERR" >&2; return 1; }; fi
  repair_locked "$key" "$release" "$gone" || rc=1
  admit_unlock
  return "$rc"
}

repair_locked() {  # <key> <release> <gone>
  local key=$1 st d f text pr=''
  read_claim "$key" || { echo "review request $key: $ADM_ERR" >&2; return 1; }
  [ ! -f "$R_STATE/review-claims/$key/claim" ] || pr=$(sed -n 's/^pr_url=//p' "$R_STATE/review-claims/$key/claim")
  reviewer_states "$R_STATE" "$key" "$(rr_canon "$pr")" || { echo "review request $key: the launch receipts read $RR_ANSWER" >&2; return 1; }
  st=$(rstate_worst)
  printf 'claim: %s\nreviewer: %s\n' "${CL_job:+$key occurrence $CL_occ by $CL_job}" "$st"
  printf '%s' "$RSTATES" | sed 's/^/receipt: /'
  [ "$2" = 1 ] || return 0
  case "$st" in
    none|ended) ;;
    unknown)
      [ "$3" = 1 ] || { echo "not released: whether a reviewer runs is unknown; check its terminal and pass --endpoint-gone once it is proven gone" >&2; return 1; }
      for f in "$R_STATE/review-launches"/*; do
        [ -f "$f" ] || continue
        text=$(cat -- "$f") || return 1
        { [ "$(rr_field "$text" key)" = "$key" ] && [ -z "$(rr_field "$text" endpoint)" ] && [ -z "$(rr_field "$text" refused)" ] && [ -z "$(rr_field "$text" settled)" ]; } || continue
        receipt_add "$f" "settled=gone: checked by the reviewing mate at $(rr_utc)" || { echo "not released: $f could not be settled" >&2; return 1; }
      done ;;
    *) echo "not released: a reviewer is $st" >&2; return 1 ;;
  esac
  d="$R_STATE/review-claims/$key"
  if [ -e "$d/claim" ]; then mv -f "$d/claim" "$d/claim.released.$(rr_now).$$" || return 1; fi
  echo "released: review request $key${CL_job:+ (the claim by $CL_job is kept as a released claim)}"
}

# show <key>: the record's facts, the notices still owed, and a verdict and
# its link only once the current route's login's mark has been read fresh on
# the live head in this call.
cmd_show() {  # <key>
  local key=${1:-} text repo host owner name live mark login review n f proven=0 verdict
  case "$key" in ''|*[!0-9a-f]*) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  rr_read RECORD "$(rr_limit RECORD 2)" text file "$RR_DIR/$key"
  [ "$RR_ANSWER" = ok ] || { echo "review request $key: the record read $RR_ANSWER; no verdict"; return 1; }
  rr_record_load "$text"
  printf 'request: %s (occurrence %s)\nrepository: %s\npull request: %s\nhead: %s\nfound: %s\n' \
    "$RQ_key" "$RQ_occurrence" "$RQ_repo" "$RQ_pr_url" "$RQ_head" "$RQ_created_at"
  for f in "$(notice_dir "$key")"/*.owed; do
    [ -f "$f" ] || continue
    printf 'owed: %s to %s\n' "$(sed -n 's/^tag=//p' "$f")" "$(sed -n 's/^mate=//p' "$f")"
  done
  repo=$RQ_repo host=${repo%%/*} owner=${repo#*/} name=${owner#*/} owner=${owner%%/*}
  verdict="none (the route file read $RR_ANSWER; no proof)"
  if load_route && n=$(rr_route_for_repo "$repo"); then
    login=$(rr_route_get login "$n") review=$(rr_route_get review "$n")
    rr_read FORGE "$(rr_limit FORGE 8)" text pr "$RQ_pr_url"
    live=
    [ "$RR_ANSWER" != ok ] || live=$(printf '%s' "$text" | jq -r '.headRefOid // ""' 2>/dev/null) || live=
    if [ -z "$live" ]; then
      verdict="none (the live head read ${RR_ANSWER}; no proof)"
    elif [ "$live" != "$RQ_head" ]; then
      verdict="none (the live head $live is not this request's head $RQ_head)"
    else
      rr_read CHECKS "$(rr_limit CHECKS 8)" text statuses "$host" "$owner" "$name" "$live"
      if [ "$RR_ANSWER" != ok ]; then
        verdict="none (the marks on $live read $RR_ANSWER; no proof)"
      else
        mark=$(printf '%s\n' "$text" | awk -F '\t' -v c="$review" -v l="$login" '$1 == c && $3 == l { print $2 "\t" $4; exit }')
        case "${mark%%$'\t'*}" in
          success) proven=1 verdict="reviewed ($review from $login on $live) result: ${mark#*$'\t'}" ;;
          failure|error) proven=1 verdict="changes needed ($review from $login on $live) result: ${mark#*$'\t'}" ;;
          *) verdict="none (missing proof: no $review mark from $login on $live)" ;;
        esac
      fi
    fi
  elif [ "$RR_ANSWER" = ok ]; then
    verdict="none (no route names $repo; no proof)"
  fi
  if [ "$proven" = 1 ] || { [ "$RQ_phase" != marked ] && [ "$RQ_phase" != changes-needed ]; }; then
    printf 'phase: %s\nowner: %s\nnext: %s\nphase since: %s\n' "$RQ_phase" "${RQ_owner:-none}" "$RQ_next" "$RQ_phase_at"
    [ "$proven" = 0 ] || [ -z "$RQ_guard_state" ] || printf 'guard (shown separately, never proof): %s\n' "$RQ_guard_state"
  else
    printf 'phase: not proven now (the record says %s)\n' "$RQ_phase"
  fi
  [ -z "$RQ_end_reason" ] || printf 'ended: %s\n' "$RQ_end_reason"
  echo "verdict: $verdict"
}

# report [count]: the newest <count> (10) requests that were delivered or
# adopted, each with its reviewer starts counted from every launch receipt of
# its key that recorded an endpoint (whatever its job), the receipts whose
# start is unknown, whether it was ever claimed, and the time from being found
# to its first start; then the totals.
cmd_report() {  # [count]
  local want=${1:-10} f k text r line rows='' claimed d
  case "$want" in *[!0-9]*|0) usage >&2; return 2 ;; esac
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-rr.XXXXXX") || return 1
  DEADLINE=$(( $(rr_now) + $(rr_limit REPORT 60) ))
  for k in $(for f in "$RR_DIR"/*; do
      case "${f##*/}" in *.*|*[!0-9a-f]*) continue ;; esac
      grep -q '^delivery_id=.' "$f" 2>/dev/null || grep -q '^phase=reviewer-started' "$f" 2>/dev/null || [ -d "$f.notices" ] || continue
      printf '%s %s\n' "$(sed -n 's/^created_at=//p' "$f")" "${f##*/}"
    done | sort -r | head -n "$want" | cut -d' ' -f2); do
    rr_read RECORD "$(capped RECORD 2)" text file "$RR_DIR/$k"
    [ "$RR_ANSWER" = ok ] || { echo "report: the request $k read $RR_ANSWER" >&2; return 1; }
    rr_record_load "$text"
    d="$RQ_reviewer_home/state/review-claims/$k"
    claimed=no
    for f in "$d"/claim "$d"/claim.*; do [ ! -e "$f" ] || claimed=yes; done
    rr_read LAUNCHES "$(capped LAUNCHES 2)" r receipts "$RQ_reviewer_home/state/review-launches" "$k" ''
    case "$RR_ANSWER" in ok|missing) ;; *) echo "report: the receipts of $k read $RR_ANSWER" >&2; return 1 ;; esac
    line=$(printf '%s\n' "$r" | awk -F '\037' -v found="$RQ_created_at" -v claimed="$claimed" '
      $1 != "" && $7 == "" && $4 != "" { n++; t = ($9 != "" ? $9 : $6); if (first == "" || t < first) first = t }
      $1 != "" && $7 == "" && $4 == "" && $8 == "" { u++ }
      END { printf "%s\t%s\t%d\t%d\t%s\n", found, claimed, n, u, first }')
    rows="$rows$k $RQ_pr_url $RQ_head"$'\t'"$line"$'\n'
  done
  printf '%s' "$rows" | jq -Rrs 'split("\n") | map(select(. != "") | split("\t")) |
    map({id: .[0], claimed: .[2], starts: (.[3] | tonumber), unknown: (.[4] | tonumber),
         secs: (if .[5] == "" then null else ((.[5] | fromdate) - (.[1] | fromdate)) end)}) as $r |
    ($r[] | "\(.id): claimed \(.claimed), reviewer starts \(.starts), unknown starts \(.unknown), ready to start \(if .secs == null then "not started" else "\(.secs)s" end)"),
    "requests: \($r | length), unclaimed: \([$r[] | select(.claimed == "no")] | length), duplicate starts: \([$r[] | .starts - 1 | select(. > 0)] | add // 0), unknown starts: \([$r[] | .unknown] | add // 0), longest ready to start: \([$r[] | .secs // empty] | max | if . == null then "none" else "\(.)s" end)"'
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
