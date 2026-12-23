#!/usr/bin/env bash
# Track a required review from the requesting mate's ready pull request to the
# reviewing mate and back to its verdict, through main, without anyone
# relaying messages.
#
# bin/fm-review-request-lib.sh owns the route file, the request, claim and
# launch records, the request key, the readiness check, the reviewer
# derivation and the admission decision; docs/configuration.md "Review
# requests" owns the operator switch.
#
# scan (main home) - bin/fm-watch.sh runs it in every check sweep while
# config/review-route exists, so the normal path, a lost notification and a
# restart all reach the same readiness check. For each route it reads the
# requesting mate's local home (its data/secondmates.md record; a remote mate
# is skipped and noted once) and checks every task there.
#   Order and budget: a pass has a budget of B = FM_REVIEW_REQUEST_SCAN_BUDGET
#   seconds (default 15, never past FM_CHECK_TIMEOUT minus 5). Finding newly
#   ready builds (tasks with no open request) keeps at least half of it: the
#   persisted side has the first B/2 seconds, the stop-notice retries and
#   withdrawals of requests whose task record is gone (no forge reads) at most
#   B/4 of them and the tasks with an open request the rest; discovery runs
#   from then to the end of the pass, and what it leaves goes back to the
#   tasks with an open request (with no newly ready candidates, they have the
#   whole pass). The retries and each side resume after their own cursor
#   (state/review-requests/.cursor-pre, .cursor-open and .cursor-new; a
#   cursor naming a task that is gone resumes at the next one that exists, in
#   stable order), and the cursor moves past every task whatever its check
#   did. Each task gets FM_REVIEW_REQUEST_TASK_BUDGET seconds (default 8) for
#   its forge reads and FM_REVIEW_REQUEST_SEND_BUDGET seconds (default 8) for
#   its sends, both cut at its side's end. Discovery always starts at least
#   one task per pass, so every newly ready build is checked within N passes
#   for N builds without an open request, and within one pass when their
#   checks fit in half the budget. Each
#   task runs on its own, so one damaged record or failed read stops only that
#   task; a failed forge read, a failed task, a damaged number in a record and
#   a scan that stops early are each reported once in a check wake.
#   Find or create: a ready task gets one durable request, created if absent
#   under the key's lock and written before any send. A request whose task
#   stopped being ready is withdrawn with the reason (closed, draft, replaced
#   head, held, the guard no longer required, a later stop, the task record
#   gone); a request found ready again on the same head opens a new
#   occurrence with its own delivery, claim and notices; a replaced head is a
#   new request. When a fact the check needs cannot be read, nothing is
#   created, withdrawn or advanced, the stall ladder still runs, and the
#   missing proof is kept for show.
#   Routes: each request saves the route it was made for (route=). A pass
#   ends an open request as route changed (withdrawn, ended=route-changed,
#   both mates told) when its repository's route is no longer that one, and
#   delivery and every phase or verdict notice reread the file first and do
#   the same, so nothing goes out on an old route; the next pass opens a new
#   occurrence on the current route. A refused file makes and delivers no
#   request, ends every open request as route changed and retries the stop
#   notices owed, and is reported once.
#   Phase: every pass derives the phase of each request from facts alone. The
#   review mark comes first: marked is a success, and changes-needed a failure
#   or error, of the route's mark posted by the route's login on the request's
#   own head, newest first in the forge's order. Otherwise fm_rr_reviewer_for
#   names the reviewer: reviewer-started is a claimed or adopted job whose
#   launch receipt shows it started (live or ended); picked-up is a claim with
#   no started launch (the launch in progress, stopped, or not yet made);
#   waiting-capacity is a claim whose job has no record yet and a valid,
#   unexpired review-turn wait in this home's state/review-turns/waits/ for
#   this pull request and this request; requested is no claim. The guard's
#   state is read and shown separately and never proves anything.
#   Delivery (only with "deliver on"): right after a task's readiness passes
#   in a pass, its request goes to the reviewing mate through bin/fm-send.sh
#   --fire-and-forget with a delivery id fixed for the key and occurrence and
#   a body fixed when first sent (kept in state/review-requests/<key>.d/), so
#   a resend after a lost receipt lands on the record already in the mate's
#   inbox. Each phase is then told to both mates once, the same view (head,
#   owner of the next action, times, next action); the requesting mate's
#   notice for marked or changes-needed is the verdict and points at the
#   reviewing mate's result; a later change of the guard is told to both; a
#   withdrawal is told to both mates when the request had been sent or
#   claimed and was not already marked. Every send is counted in the record before it is made; after
#   FM_REVIEW_REQUEST_MAX_SENDS (default 3) failed attempts one check wake
#   names it. A verdict keeps being retried each pass while its head is
#   current; other notices stop there.
#   Stalls (with delivery on): a request delivered and not picked up after
#   FM_REVIEW_REQUEST_PICKUP_GRACE seconds (default 1800), or picked up or
#   started with no new phase after FM_REVIEW_REQUEST_STALL seconds (default
#   7200), gets one reminder to the reviewing mate; after twice that time it
#   is escalated once per stall to the reviewing mate and in one check wake.
#   A capacity wait is reported once as a capacity wait, not a stall. Nothing
#   here starts, restarts or stops a reviewer, posts a mark, re-runs a check
#   or merges.
#   With "deliver off" (or no deliver line) scan still records, withdraws and
#   derives phases, sends nothing, and keeps every request, so turning
#   delivery back on sends what is outstanding.
#
# claim <key> <job-id> [--resolve] (reviewing mate's home) - claim the request
# once before starting its reviewer, through the admission decision
# (fm_rr_admit). It refuses unless main still routes the request to this home
# and the readiness check passes now for the request's head, and refuses a
# request another job claimed or already started. --resolve picks one of the
# jobs an ambiguous request names, and only one of those.
#
# repair <key> [--release] (reviewing mate's home) - print the request's claim
# and what became of its reviewer's launch. --release moves aside a claim that
# is incomplete or whose job has no live or launching endpoint, or marks the
# launch receipts of an ended adopted job released, so the request can be
# claimed again; it refuses while the reviewer is live or launching. Nothing
# is released on time alone.
#
# show [<key> | --pr <url>] - print the requests (all open ones by default)
# with their head, phase, owner, next action, times, guard and the review
# proof as last read, plus each task the last check skipped because a fact
# was missing or no review is required. A marked or changes-needed phase is
# shown only while the last read mark on this head backs it. It only reads.
#
# report [--last <n>] (main home) - the figures for the newest <n> requests by
# ready time (default 10): for each, the seconds from ready to delivered, to
# picked up (the ready-to-dispatch time) and to reviewer started, whether it
# was ever claimed, the recorded reviewer starts for its head (launch receipts
# seen started, kept after cleanup), and launches whose outcome is uncertain;
# then the count, the median ready-to-dispatch time, the unclaimed requests
# and the duplicate starts (each start past the first). It exits 1 when a
# reviewing home cannot be read, so a missing count never reads as zero. It
# only reads, and nothing on the merge path calls it. The live first handoff
# and the figures over ten eligible builds are read with it after the route is
# turned on in a live home.
#
# Usage: fm-review-request.sh scan
#        fm-review-request.sh claim <key> <job-id> [--resolve]
#        fm-review-request.sh repair <key> [--release]
#        fm-review-request.sh show [<key> | --pr <url>]
#        fm-review-request.sh report [--last <n>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_HOME

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-review-request-lib.sh
. "$SCRIPT_DIR/fm-review-request-lib.sh"

RR_DIR=$(fm_rr_dir "$STATE")
RR_DELIVER=off
RR_REFUSED=''
RR_TASK_DEADLINE=0
RR_PASS_DEADLINE=0
RR_PASS_BUDGET=0
RR_CHECKED=' '
num_or() {  # <value> <default>
  case "$1" in ''|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}
MAX_SENDS=$(num_or "${FM_REVIEW_REQUEST_MAX_SENDS:-}" 3)
[ "$MAX_SENDS" -gt 0 ] || MAX_SENDS=3
PICKUP_GRACE=$(num_or "${FM_REVIEW_REQUEST_PICKUP_GRACE:-}" 1800)
STALL=$(num_or "${FM_REVIEW_REQUEST_STALL:-}" 7200)
TASK_BUDGET=$(num_or "${FM_REVIEW_REQUEST_TASK_BUDGET:-}" 8)
SCAN_BUDGET=$(num_or "${FM_REVIEW_REQUEST_SCAN_BUDGET:-}" 15)
SEND_BUDGET=$(num_or "${FM_REVIEW_REQUEST_SEND_BUDGET:-}" 8)
SEND="$SCRIPT_DIR/fm-send.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_SEND:-}" ]; then
  SEND=$FM_REVIEW_REQUEST_SEND
fi

die() { echo "error: $*" >&2; exit 2; }

rr_now() { fm_rr_now; }

rr_iso() {  # <epoch>: UTC time, or nothing for an empty epoch
  [ -n "${1:-}" ] || return 0
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s\n' "$1"
}

rr_log() { fm_rr_log "$1" "$2" "$3" || true; }  # <record> <phase> <detail>
rr_f() { fm_rr_f "$1" "$2"; }

rr_id() {  # <key> <name>: a 16-hex delivery id fixed for this key and notice
  printf '%s\0%s' "$1" "$2" | fm_pr_sha256 /dev/stdin | cut -c1-16
}

# Every forge read in a scan is bounded by the current task's budget, so one
# slow lookup costs only its own task.
rr_bound_forge() {
  gh() {
    local left
    left=$((RR_TASK_DEADLINE - $(date +%s)))
    [ "$left" -gt 0 ] || return 124
    fm_run_timed "$left" command gh "$@"
  }
}

# 0 while the current task (or prepass record) still has time; without a
# deadline (outside a scan) always 0.
rr_time_left() {
  [ "${RR_TASK_DEADLINE:-0}" -gt 0 ] || return 0
  [ "$((RR_TASK_DEADLINE - $(date +%s)))" -gt 0 ]
}

# One send, bounded by the same deadline as the forge reads, so a send that
# hangs costs only its own task. A send cut at the bound counts as unconfirmed;
# its fixed delivery id makes a retry land on the same inbox record.
rr_send_timed() {  # <send-args...>
  local left
  if [ "${RR_TASK_DEADLINE:-0}" -gt 0 ]; then
    left=$((RR_TASK_DEADLINE - $(date +%s)))
    [ "$left" -gt 0 ] || return 124
    fm_run_timed "$left" "$SEND" "$@"
  else
    "$SEND" "$@"
  fi
}

# Write <value> whole to the cursor file <path>.
rr_cursor_put() {  # <path> <value>
  local ctmp
  ctmp=$(mktemp "$RR_DIR/.cursor.XXXXXX") || return 0
  { printf '%s\n' "$2" > "$ctmp" && mv -f -- "$ctmp" "$1"; } || rm -f -- "$ctmp"
}

# Queue one check wake per distinct <marker-text> under <marker-name>.
rr_notice_once() {  # <marker-name> <marker-text> <wake-line>
  local marker="$RR_DIR/.notice-$1" tmp
  if [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(cat "$marker")" = "$2" ]; then
    return 0
  fi
  fm_wake_append check review-request "check: review-request: $3" || return 1
  tmp=$(mktemp "$RR_DIR/.notice.XXXXXX") || return 0
  { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$marker"; } || rm -f -- "$tmp"
}

rr_notice_clear() { rm -f -- "$RR_DIR/.notice-$1"; }  # <marker-name>

# A whole number field of a record, or empty. A damaged value is reported
# once and treated as unset.
rr_num() {  # <record> <field>
  local v
  v=$(rr_f "$1" "$2")
  case "$v" in
    '') printf '\n' ;;
    *[!0-9]*)
      rr_notice_once "damaged-${1##*/}-$2" "$v" \
        "request ${1##*/} has a damaged $2 ($v) in its record; the scan treats it as unset" || true
      printf '\n'
      ;;
    *) printf '%s\n' "$v" ;;
  esac
}

rr_occ() { local o; o=$(rr_num "$1" occurrence); printf '%s\n' "${o:-1}"; }  # <record>

rr_note_file() { printf '%s/.task-%s--%s\n' "$RR_DIR" "$1" "$2"; }  # <requester> <task>

# Keep the task's last readiness verdict for show.
rr_note() {  # <requester> <task>
  local f tmp
  f=$(rr_note_file "$1" "$2")
  tmp=$(mktemp "$RR_DIR/.note.XXXXXX") || return 0
  # Tab-separated, with "-" for an empty field, because read joins adjacent tabs.
  { printf '%s\t%s\t%s\t%s\t%s\n' "$(rr_now)" "$FM_RR_READY" "${FM_RR_PR_URL:--}" "${FM_RR_HEAD:--}" "${FM_RR_REASON:--}" > "$tmp" \
    && mv -f -- "$tmp" "$f"; } || rm -f -- "$tmp"
}

rr_open() {  # <record>: 0 when the request is not withdrawn
  local phase
  phase=$(fm_rr_get "$1" phase 2>/dev/null) || return 1
  [ "$phase" != withdrawn ]
}

rr_records() {  # every record path, one per line
  local rec name
  for rec in "$RR_DIR"/*; do
    name=${rec##*/}
    fm_rr_key_valid "$name" && [ -f "$rec" ] && [ ! -L "$rec" ] || continue
    printf '%s\n' "$rec"
  done
}

# Who owes the next action in a phase.
rr_owner_role() {  # <phase>
  case "$1" in
    requested|picked-up|waiting-capacity|reviewer-started) printf 'reviewer\n' ;;
    changes-needed|marked) printf 'requester\n' ;;
    *) printf 'none\n' ;;
  esac
}

rr_next_action() {  # <record> <phase>
  local rec=$1
  case "$2" in
    requested) printf 'claim the request, then start its reviewer\n' ;;
    picked-up) printf 'start the claimed reviewer with "Review request: %s" in its instructions\n' "${rec##*/}" ;;
    waiting-capacity) printf 'start the claimed reviewer when the machine has room\n' ;;
    reviewer-started) printf 'finish the review and post the %s mark on the head\n' "$(rr_f "$rec" review)" ;;
    changes-needed) printf 'fix the review findings and freeze a new head\n' ;;
    marked) printf 'rerun the %s check if it has not passed, then merge\n' "$(rr_f "$rec" guard)" ;;
    route-changed) printf 'nothing on the old route; main passes the review by hand until a healthy pass opens it on the current route\n' ;;
    *) printf 'none\n' ;;
  esac
}

rr_owner() {  # <record> <phase>: the mate that owes the next action
  case "$(rr_owner_role "$2")" in
    reviewer) rr_f "$1" reviewer ;;
    requester) rr_f "$1" requester ;;
    *) printf 'none\n' ;;
  esac
}

# The shared view both mates get for the request's current phase.
rr_view() {  # <record>
  local rec=$1 phase t v
  phase=$(rr_f "$rec" phase)
  printf 'Review request %s: %s\n' "${rec##*/}" "$phase"
  printf 'Pull request: %s\n' "$(rr_f "$rec" pr_url)"
  printf 'Head: %s\n' "$(rr_f "$rec" head)"
  printf 'Requested by: %s (task %s); reviewed by: %s\n' "$(rr_f "$rec" requester)" "$(rr_f "$rec" requester_task)" "$(rr_f "$rec" reviewer)"
  printf 'Owner of the next action: %s\n' "$(rr_owner "$rec" "$phase")"
  printf 'Next action: %s\n' "$(rr_next_action "$rec" "$phase")"
  for t in ready_at:Ready delivered_at:Delivered picked_up_at:'Picked up' capacity_at:'Waiting for capacity' \
    reviewer_started_at:'Reviewer started' verdict_at:Verdict; do
    v=$(rr_num "$rec" "${t%%:*}")
    [ -z "$v" ] || printf '%s: %s\n' "${t#*:}" "$(rr_iso "$v")"
  done
  [ -z "$(rr_f "$rec" claim_task)" ] || printf 'Reviewer job: %s\n' "$(rr_f "$rec" claim_task)"
  case "$phase" in
    marked|changes-needed)
      printf 'Result: %s\n' "$(rr_f "$rec" verdict_ref)"
      printf 'Guard %s at the verdict: %s (shown separately; only the %s mark proves the review)\n' \
        "$(rr_f "$rec" guard)" "$(rr_f "$rec" verdict_guard)" "$(rr_f "$rec" review)"
      ;;
  esac
}

# Send one notice of the record's current occurrence (or of <occurrence>). Its
# text is fixed when first sent; each attempt is counted first, and a scan
# pass tries each notice at most once. After MAX_SENDS failed attempts
# one check wake names it, and only a retry notice is tried again. The caller
# holds the key's lock and delivery is on.
rr_send() {  # <record> <name> <target> <body> [retry] [<occurrence>]
  local rec=$1 name=$2 target=$3 body=$4 retry=${5:-} key occ n attempts rc=0 snap tmp id
  key=${rec##*/}
  occ=${6:-$(rr_occ "$rec")}
  n="o${occ}_$name"
  [ -z "$(rr_f "$rec" "${n}_sent_at")" ] || return 0
  # One attempt per notice per pass, however many steps of the pass reach it.
  [ -z "${RR_PASS_START:-}" ] || [ "$(rr_num "$rec" "${n}_tried_at")" != "$RR_PASS_START" ] || return 0
  rr_time_left || return 0
  attempts=$(rr_num "$rec" "${n}_attempts")
  attempts=${attempts:-0}
  if [ "$attempts" -ge "$MAX_SENDS" ]; then
    if [ -z "$(rr_f "$rec" "${n}_escalated")" ] && fm_wake_append check review-request \
      "check: review-request: request $key for $(rr_f "$rec" pr_url): the $name notice was not delivered to $target after $attempts attempts; the request is kept"; then
      fm_rr_set "$rec" "${n}_escalated=1" || true
    fi
    [ "$retry" = retry ] || return 0
  fi
  snap="$rec.d/$occ-$name"
  if [ ! -f "$snap" ]; then
    mkdir -p "$rec.d" || return 0
    tmp=$(mktemp "$rec.d/.new.XXXXXX") || return 0
    { printf '%s' "$body" > "$tmp" && mv -f -- "$tmp" "$snap"; } || { rm -f -- "$tmp"; return 0; }
  fi
  body=$(cat "$snap")
  fm_rr_set "$rec" "${n}_attempts=$((attempts + 1))" ${RR_PASS_START:+"${n}_tried_at=$RR_PASS_START"} || return 0
  if [ "$occ" = 1 ]; then id=$(rr_id "$key" "$name"); else id=$(rr_id "$key" "$occ-$name"); fi
  rr_send_timed "$target" --fire-and-forget "$id" "$body" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    fm_rr_set "$rec" "${n}_sent_at=$(rr_now)" && rr_log "$rec" "$(rr_f "$rec" phase)" "$name sent to $target" || true
  else
    rr_log "$rec" "$(rr_f "$rec" phase)" "$name attempt $((attempts + 1)) to $target unconfirmed"
  fi
}

# 0 when the current occurrence, withdrawn, owes its mates a stop notice: it
# had been sent or claimed, and was not already marked (a marked request needs
# no stop notice when its pull request moves on).
rr_stop_owed() {  # <record>
  local rec=$1 attempts
  [ "$(rr_f "$rec" phase)" = withdrawn ] && [ "$(rr_f "$rec" withdrawn_from)" != marked ] || return 1
  attempts=$(rr_num "$rec" delivery_attempts)
  [ "${attempts:-0}" -gt 0 ] || [ -n "$(rr_f "$rec" claim_task)" ]
}

# The fixed text of the current occurrence's stop notices, written once.
rr_stop_text() {  # <record>
  local rec=$1 occ name snap tmp body
  occ=$(rr_occ "$rec")
  body=$(printf 'Review request %s is withdrawn: %s\nPull request: %s\nHead: %s\nRequested by: %s (task %s); reviewed by: %s\nNo reviewer is started for this head now; a review already running is no longer needed for it.' \
    "${rec##*/}" "$(rr_f "$rec" withdrawn_reason)" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)" \
    "$(rr_f "$rec" requester)" "$(rr_f "$rec" requester_task)" "$(rr_f "$rec" reviewer)")
  mkdir -p "$rec.d" || return 1
  for name in reviewer_withdrawn requester_withdrawn; do
    snap="$rec.d/$occ-$name"
    [ ! -f "$snap" ] || continue
    tmp=$(mktemp "$rec.d/.new.XXXXXX") || return 1
    { printf '%s' "$body" > "$tmp" && mv -f -- "$tmp" "$snap"; } || { rm -f -- "$tmp"; return 1; }
  done
}

# 0 when the <occurrence>'s stop notice <name> is settled: sent, or given up
# on and reported.
rr_stop_settled() {  # <record> <occurrence> <name>
  [ -n "$(rr_f "$1" "o$2_$3_sent_at")" ] || [ -n "$(rr_f "$1" "o$2_$3_escalated")" ]
}

# The stop notices of a withdrawn request, to both mates when it had been sent
# or claimed, and those an earlier occurrence still owes (stop_owed lists
# them; a request reopened on its head keeps owing the stop it could not
# send). Retried on later passes like any notice. Lock held.
rr_withdraw_notices() {  # <record>
  local rec=$1 occ owed left='' o
  [ "$RR_DELIVER" = on ] || [ "$RR_DELIVER" = stops ] || return 0
  owed=$(rr_f "$rec" stop_owed)
  for o in $owed; do
    rr_send "$rec" reviewer_withdrawn "$(rr_f "$rec" reviewer)" '' '' "$o"
    rr_send "$rec" requester_withdrawn "$(rr_f "$rec" requester)" '' '' "$o"
    rr_stop_settled "$rec" "$o" reviewer_withdrawn && rr_stop_settled "$rec" "$o" requester_withdrawn \
      || left="$left${left:+ }$o"
  done
  [ "$left" = "$owed" ] || fm_rr_set "$rec" "stop_owed=$left" || true
  rr_stop_owed "$rec" || return 0
  rr_stop_text "$rec" || return 0
  occ=$(rr_occ "$rec")
  rr_send "$rec" reviewer_withdrawn "$(rr_f "$rec" reviewer)" '' '' "$occ"
  rr_send "$rec" requester_withdrawn "$(rr_f "$rec" requester)" '' '' "$occ"
}

# Withdraw an open request (lock held), with [<ended>] naming a special end
# such as route-changed.
rr_withdraw_held() {  # <record> <reason> [<ended>]
  local rec=$1
  rr_open "$rec" || return 0
  fm_rr_set "$rec" phase=withdrawn "phase_at=$(rr_now)" "withdrawn_reason=$2" "withdrawn_from=$(rr_f "$rec" phase)" \
    "ended=${3:-}" verdict= verdict_at= verdict_ref= && rr_log "$rec" withdrawn "$2" || true
}

rr_withdraw() {  # <record> <reason>
  local rec=$1 key
  key=${rec##*/}
  fm_rr_lock "$STATE" "$key" || return 0
  rr_withdraw_held "$rec" "$2"
  rr_withdraw_notices "$rec"
  fm_rr_unlock "$STATE" "$key" || true
}

# End an open request whose saved route is no longer the current one (lock
# held). Both mates are told; nothing starts on the old route, and the next
# healthy pass opens a new occurrence on the current route. A reviewer already
# running is not stopped: the new occurrence reconciles it, and only the mark
# proves its review.
rr_end_route() {  # <record> <reason>
  rr_withdraw_held "$1" "route changed: $2" route-changed
  rr_withdraw_notices "$1"
}

# 0 when the configuration, read afresh, still names the record's saved
# route; otherwise the request ends as route changed (lock held) and 1.
rr_route_holds() {  # <record>
  fm_rr_route_check "$CONFIG/review-route" "$1" && return 0
  rr_end_route "$1" "$FM_RR_ROUTE_REASON"
  return 1
}

# Create the request for the ready task just checked, or open a new
# occurrence of a withdrawn one on the same head.
rr_ensure() {  # <requester> <reviewer> <repo> <review> <guard> <login> <task> <key>
  local key=$8 rec now occ owed route
  rec="$RR_DIR/$key"
  route="$1 $2 $3 $4 $5 $6"
  fm_rr_lock "$STATE" "$key" || return 0
  now=$(rr_now)
  if [ ! -e "$rec" ]; then
    fm_rr_set "$rec" "key=$key" "repo=$3" "pr_url=$FM_RR_PR_URL" "pr_number=$FM_RR_PR_NUMBER" \
      "head=$FM_RR_HEAD" "review=$4" "guard=$5" "login=$6" "requester=$1" "requester_task=$7" \
      "reviewer=$2" "route=$route" "ready_at=${FM_RR_READY_AT:-$now}" "found_at=$now" "persisted_at=$now" \
      phase=requested "phase_at=$now" occurrence=1 "opened_at=$now" delivery_attempts=0 \
      && rr_log "$rec" requested "found ready" || true
  elif rr_open "$rec" && [ "$(fm_rr_route_of "$rec")" != "$route" ]; then
    # Made for another route: it ends here, and the next pass reopens it on this one.
    rr_end_route "$rec" "the route for $3 is now ($route), not ($(fm_rr_route_of "$rec"))"
  elif [ "$(fm_rr_get "$rec" phase 2>/dev/null)" = withdrawn ]; then
    occ=$(rr_occ "$rec")
    owed=$(rr_f "$rec" stop_owed)
    # A stop this occurrence still owes stays owed after the request reopens.
    if rr_stop_owed "$rec" && rr_stop_text "$rec" \
      && ! { rr_stop_settled "$rec" "$occ" reviewer_withdrawn && rr_stop_settled "$rec" "$occ" requester_withdrawn; }; then
      owed="$owed${owed:+ }$occ"
    fi
    fm_rr_set "$rec" phase=requested "phase_at=$now" "occurrence=$((occ + 1))" "opened_at=$now" "stop_owed=$owed" \
      "requester=$1" "reviewer=$2" "guard=$5" "login=$6" "route=$route" ended= \
      "requester_task=$7" "ready_at=${FM_RR_READY_AT:-$now}" withdrawn_reason= withdrawn_from= missing_proof= \
      delivery_attempts=0 last_send_at= delivered_at= escalated_stall= stall= claim_task= claimed_at= \
      adopted= ambiguous= picked_up_at= capacity_at= reviewer_started_at= verdict= verdict_at= \
      verdict_ref= verdict_guard= guard_told= \
      && rr_log "$rec" requested "ready again: occurrence $((occ + 1))" || true
  fi
  fm_rr_unlock "$STATE" "$key" || true
}

rr_brief_names() {  # <home> <job> <fixed-text>: 0 when the job's instructions carry it
  local f
  for f in "$1/data/$2/launch-brief.md" "$1/data/$2/brief.md"; do
    [ -f "$f" ] && grep -qF -- "$3" "$f" && return 0
  done
  return 1
}

# A valid capacity wait for the request's claimed job: the existing
# review-turn wait record (bin/fm-review-turn-lib.sh) for that home and job,
# for this pull request, unexpired, with the job not yet started and its
# instructions naming this request.
rr_capacity_valid() {  # <record> <reviewer-home> <job>
  local rec=$1 rvhome=$2 job=$3 w deferred now
  now=$(rr_now)
  for w in "$STATE/review-turns/waits/"*"--$job"; do
    [ -f "$w" ] && [ ! -L "$w" ] || continue
    [ "$(fm_rr_physical "$(fm_rr_f "$w" home)")" = "$(fm_rr_physical "$rvhome")" ] || continue
    [ "$(fm_rr_f "$w" task)" = "$job" ] && [ "$(fm_rr_f "$w" review_of)" = "$(rr_f "$rec" pr_url)" ] || continue
    deferred=$(fm_rr_f "$w" deferred_at)
    case "$deferred" in ''|*[!0-9]*) continue ;; esac
    [ "$((now - deferred))" -lt "$FM_RR_CAPACITY_MAX_AGE" ] || continue
    [ ! -e "$rvhome/state/$job.meta" ] || continue
    rr_brief_names "$rvhome" "$job" "Review request: ${rec##*/}" || continue
    return 0
  done
  return 1
}

# Derive the request's phase from this pass's facts. The caller holds the lock.
rr_derive() {  # <record> <reviewer-home>
  local rec=$1 rvhome=$2 now phase old job missing='' ref sets=() launched w
  now=$(rr_now)
  old=$(rr_f "$rec" phase)
  fm_rr_reviewer_for "$rvhome" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)" "${rec##*/}" "$(rr_occ "$rec")" "$(rr_num "$rec" opened_at)"
  job=$FM_RR_REVIEWER_JOB
  if [ "$job" != "$(rr_f "$rec" claim_task)" ]; then
    sets+=("claim_task=$job")
    if [ -n "$job" ]; then sets+=("claimed_at=$now"); else sets+=(claimed_at=); fi
  fi
  if [ "$FM_RR_REVIEWER_HOW" = adopted ]; then sets+=(adopted=1); else sets+=(adopted=); fi
  sets+=("ambiguous=$FM_RR_AMBIGUOUS" "extra_starts=$FM_RR_EXTRA_STARTS")
  launched=$(rr_f "$rec" launched)
  for w in $FM_RR_STARTED; do launched=$(_fm_rr_word_add "$launched" "$w"); done
  sets+=("launched=$launched")
  case "$FM_RR_MARK" in
    success) phase=marked ;;
    failure|error) phase='changes-needed' ;;
    *)
      if [ "$FM_RR_CLAIM_STATE" = incomplete ]; then
        phase='picked-up'
        missing="the claim for this request is incomplete; run bin/fm-review-request.sh repair ${rec##*/} in the reviewing home"
      elif [ -z "$job" ]; then
        phase=requested
      else
        case "$FM_RR_REVIEWER_LAUNCH" in
          live|ended) phase='reviewer-started' ;;
          launching) phase='picked-up'; missing="the launch of reviewer job $job is still in progress" ;;
          none) phase='picked-up'; missing="the launch of reviewer job $job stopped before the job started; the claim stands (bin/fm-review-request.sh repair releases it)" ;;
          *)
            if rr_capacity_valid "$rec" "$rvhome" "$job"; then
              phase='waiting-capacity'
            else
              phase='picked-up'
            fi
            ;;
        esac
      fi
      ;;
  esac
  sets+=("missing_proof=$missing")
  [ -z "$job" ] || [ -n "$(rr_num "$rec" picked_up_at)" ] || sets+=("picked_up_at=$now")
  [ "$phase" != waiting-capacity ] || [ -n "$(rr_num "$rec" capacity_at)" ] || sets+=("capacity_at=$now")
  [ "$phase" != reviewer-started ] || [ -n "$(rr_num "$rec" reviewer_started_at)" ] || sets+=("reviewer_started_at=$now")
  # State, head, id and link all come from the one mark record just read.
  sets+=("checked_at=$now" "mark_state=${FM_RR_MARK:-none}" "mark_head=$(rr_f "$rec" head)" "mark_ref=$FM_RR_MARK_URL" \
    "mark_id=$FM_RR_MARK_ID")
  case "$phase" in
    marked|changes-needed)
      ref=$FM_RR_MARK_URL
      [ -n "$ref" ] || ref="missing (the $(rr_f "$rec" review) mark from $(rr_f "$rec" login) on $(rr_f "$rec" head) has no result link)"
      if [ "$(rr_f "$rec" verdict)" != "$phase" ]; then
        sets+=("verdict=$phase" "verdict_at=$now" "verdict_ref=$ref" "verdict_guard=${FM_RR_GUARD:-unread}" "guard_told=${FM_RR_GUARD:-unread}")
      else
        # A newer mark with the same state replaces the result it points at.
        sets+=("verdict_ref=$ref")
      fi
      ;;
    *) sets+=(verdict= verdict_at= verdict_ref= verdict_guard=) ;;
  esac
  sets+=("guard_state=${FM_RR_GUARD:-unread}")
  [ "$phase" = "$old" ] || sets+=("phase=$phase" "phase_at=$now")
  fm_rr_set "$rec" "${sets[@]}" || return 0
  [ "$phase" = "$old" ] || rr_log "$rec" "$phase" "from $old"
}

# The stall ladder for one open request. Lock held, delivery on.
rr_stalls() {  # <record>
  local rec=$1 key phase phase_at reviewer now base grace age stall_id sid
  key=${rec##*/}
  phase=$(rr_f "$rec" phase)
  phase_at=$(rr_num "$rec" phase_at)
  reviewer=$(rr_f "$rec" reviewer)
  now=$(rr_now)
  case "$phase" in
    requested) base=$(rr_num "$rec" delivered_at); grace=$PICKUP_GRACE ;;
    picked-up|reviewer-started) base=$phase_at; grace=$STALL ;;
    waiting-capacity)
      rr_notice_once "capacity-$key" "$phase_at" \
        "request $key for $(rr_f "$rec" pr_url) is claimed by $reviewer and waiting for machine capacity to start its reviewer; this is a capacity wait, not a stall" || true
      return 0
      ;;
    *) return 0 ;;
  esac
  [ -n "$base" ] || return 0
  age=$((now - base))
  stall_id="$phase@$phase_at"
  sid="${phase}-${phase_at}"
  case "$(rr_f "$rec" stall)" in
    "$stall_id:escalated")
      rr_send "$rec" "escalate-$sid" "$reviewer" "$(printf 'Review request %s has been %s with no progress and was escalated to main.\n%s' "$key" "$phase" "$(rr_view "$rec")")"
      ;;
    "$stall_id:reminded")
      rr_send "$rec" "remind-$sid" "$reviewer" "$(printf 'Reminder: review request %s has been %s since %s.\n%s' "$key" "$phase" "$(rr_iso "$base")" "$(rr_view "$rec")")"
      [ "$age" -ge $((2 * grace)) ] || return 0
      fm_wake_append check review-request \
        "check: review-request: request $key for $(rr_f "$rec" pr_url) has been $phase for ${age}s with no progress; $reviewer owes the next action ($(rr_next_action "$rec" "$phase")); nothing was restarted" || return 0
      fm_rr_set "$rec" "stall=$stall_id:escalated" && rr_log "$rec" "$phase" "stall escalated" || true
      rr_send "$rec" "escalate-$sid" "$reviewer" "$(printf 'Review request %s has been %s with no progress and was escalated to main.\n%s' "$key" "$phase" "$(rr_view "$rec")")"
      ;;
    *)
      [ "$age" -ge "$grace" ] || return 0
      fm_rr_set "$rec" "stall=$stall_id:reminded" && rr_log "$rec" "$phase" "stall reminder" || return 0
      rr_send "$rec" "remind-$sid" "$reviewer" "$(printf 'Reminder: review request %s has been %s since %s.\n%s' "$key" "$phase" "$(rr_iso "$base")" "$(rr_view "$rec")")"
      ;;
  esac
}

# Notices, verdict and guard changes for one request found this pass, then
# its stalls. Lock held, delivery on.
rr_notify() {  # <record>
  local rec=$1 key phase reviewer requester body ambiguous seq guard
  key=${rec##*/}
  # Results and phase notices go only on the saved route while it is current.
  rr_open "$rec" || return 0
  rr_route_holds "$rec" || return 0
  phase=$(rr_f "$rec" phase)
  reviewer=$(rr_f "$rec" reviewer)
  requester=$(rr_f "$rec" requester)
  body=$(rr_view "$rec")
  case "$phase" in
    requested)
      [ -z "$(rr_num "$rec" delivered_at)" ] || rr_send "$rec" requester_requested "$requester" "$body"
      ;;
    picked-up|waiting-capacity|reviewer-started)
      rr_send "$rec" "requester_${phase//-/_}" "$requester" "$body"
      rr_send "$rec" "reviewer_${phase//-/_}" "$reviewer" "$body"
      ;;
    changes-needed|marked)
      # The verdict is retried while this head is current.
      rr_send "$rec" "requester_${phase//-/_}" "$requester" "$body" retry
      rr_send "$rec" "reviewer_${phase//-/_}" "$reviewer" "$body"
      guard=$(rr_f "$rec" guard_state)
      if [ -n "$guard" ] && [ "$guard" != "$(rr_f "$rec" guard_told)" ]; then
        seq=$(rr_num "$rec" guard_seq)
        seq=$(( ${seq:-0} + 1 ))
        fm_rr_set "$rec" "guard_seq=$seq" "guard_told=$guard" || true
        rr_log "$rec" "$phase" "guard $(rr_f "$rec" guard) is now $guard"
      fi
      seq=$(rr_num "$rec" guard_seq)
      if [ -n "$seq" ]; then
        body=$(printf 'Review request %s: the %s check is now %s on head %s (only the %s mark proves the review).\n%s' \
          "$key" "$(rr_f "$rec" guard)" "$(rr_f "$rec" guard_told)" "$(rr_f "$rec" head)" "$(rr_f "$rec" review)" "$body")
        rr_send "$rec" "requester_guard_$seq" "$requester" "$body" retry
        rr_send "$rec" "reviewer_guard_$seq" "$reviewer" "$body"
      fi
      ;;
  esac
  ambiguous=$(rr_f "$rec" ambiguous)
  if [ -n "$ambiguous" ] && [ -z "$(rr_f "$rec" claim_task)" ]; then
    rr_send "$rec" reviewer_ambiguous "$reviewer" \
      "$(printf 'Review request %s for %s (head %s) matches review jobs already here (%s), and which one reviews this head cannot be proven.\nDo not start another reviewer. Claim the one that reviews this head: bin/fm-review-request.sh claim %s <job-id> --resolve' \
        "$key" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)" "$ambiguous" "$key")"
    rr_notice_once "ambiguous-$key" "$ambiguous" \
      "request $key for $(rr_f "$rec" pr_url) matches several or unproven review jobs at $reviewer ($ambiguous); $reviewer was asked to claim one, and no reviewer is started for it until then" || true
  fi
  if [ -n "$(rr_f "$rec" extra_starts)" ]; then
    rr_notice_once "extra-$key" "$(rr_f "$rec" extra_starts)" \
      "request $key for $(rr_f "$rec" pr_url) has more than one reviewer job running for its head at $reviewer ($(rr_f "$rec" claim_task) and $(rr_f "$rec" extra_starts)); nothing was stopped" || true
  fi
  rr_stalls "$rec"
}

rr_message() {  # <record>: the request as the reviewing mate gets it
  local rec=$1 key
  key=${rec##*/}
  rr_view "$rec"
  printf 'Review: %s\n' "$(rr_f "$rec" review)"
  printf 'Before starting a reviewer, claim it: bin/fm-review-request.sh claim %s <review-task-id>\n' "$key"
  printf "Put this line in that reviewer's instructions: Review request: %s\n" "$key"
  printf 'Only a %s success from %s on that head proves the review; this message proves nothing.\n' \
    "$(rr_f "$rec" review)" "$(rr_f "$rec" login)"
}

# Send the request itself when it is open, requested and not yet delivered.
# Called right after this pass's readiness check of its task. Lock held.
rr_deliver() {  # <record>
  local rec=$1 key attempts reviewer msg err rc=0 occ id snap tmp
  key=${rec##*/}
  [ "$(rr_f "$rec" phase)" = requested ] && [ -z "$(rr_num "$rec" delivered_at)" ] \
    && [ -z "$(rr_f "$rec" claim_task)" ] && [ -z "$(rr_f "$rec" ambiguous)" ] || return 0
  rr_time_left || return 0
  # Dispatch goes only to the saved route, and only while it is the current one.
  rr_route_holds "$rec" || return 0
  attempts=$(rr_num "$rec" delivery_attempts)
  attempts=${attempts:-0}
  reviewer=$(rr_f "$rec" reviewer)
  if [ "$attempts" -ge "$MAX_SENDS" ]; then
    if [ -z "$(rr_f "$rec" escalated_stall)" ] && fm_wake_append check review-request \
      "check: review-request: request $key for $(rr_f "$rec" pr_url) was not delivered to $reviewer after $attempts attempts; the request is kept"; then
      fm_rr_set "$rec" escalated_stall=delivery && rr_log "$rec" requested "delivery escalated" || true
    fi
    return 0
  fi
  occ=$(rr_occ "$rec")
  snap="$rec.d/$occ-request"
  if [ ! -f "$snap" ]; then
    mkdir -p "$rec.d" || return 0
    tmp=$(mktemp "$rec.d/.new.XXXXXX") || return 0
    { rr_message "$rec" > "$tmp" && mv -f -- "$tmp" "$snap"; } || { rm -f -- "$tmp"; return 0; }
  fi
  msg=$(cat "$snap")
  # Count the attempt before making it, so a stop mid-send never makes one free.
  fm_rr_set "$rec" "delivery_attempts=$((attempts + 1))" "last_send_at=$(rr_now)" || return 0
  if [ "$occ" = 1 ]; then id=$key; else id=$(rr_id "$key" "request-$occ"); fi
  err=$(rr_send_timed "$reviewer" --fire-and-forget "$id" "$msg" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    fm_rr_set "$rec" "delivered_at=$(rr_now)" && rr_log "$rec" requested "delivered to $reviewer" || true
  else
    rr_log "$rec" requested "send attempt $((attempts + 1)) unconfirmed: $(printf '%s' "$err" | head -1)"
  fi
}

# This task's open requests other than <keep>, one path per line.
rr_task_records() {  # <requester> <task> <review> [<keep-key>]
  local rec
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    [ "$(rr_f "$rec" requester)" = "$1" ] && [ "$(rr_f "$rec" requester_task)" = "$2" ] \
      && [ "$(rr_f "$rec" review)" = "$3" ] || continue
    [ "${rec##*/}" != "${4:-}" ] || continue
    rr_open "$rec" || continue
    printf '%s\n' "$rec"
  done <<EOF_RECS
$(rr_records)
EOF_RECS
}

# Check one task of one route, with its own forge budget, and act on it.
rr_process_task() {  # <requester> <reviewer> <repo> <review> <guard> <login> <rvhome> <rstate> <task> <deadline>
  local requester=$1 reviewer=$2 repo=$3 review=$4 guard=$5 login=$6 rvhome=$7 rstate=$8 task=$9 deadline=${10}
  local key='' rec now
  # Test seam: a check that raises, for the cursor and report tests.
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ "${FM_REVIEW_REQUEST_RAISE_TASK:-}" = "$9" ]; then
    exit 3
  fi
  now=$(date +%s)
  RR_TASK_DEADLINE=$((now + TASK_BUDGET))
  [ "$RR_TASK_DEADLINE" -le "$deadline" ] || RR_TASK_DEADLINE=$deadline
  fm_rr_ready "$rstate" "$task" "$repo" "$review" "$guard" "$login" || true
  # The sends that follow get a budget of their own, still within the pass.
  now=$(date +%s)
  RR_TASK_DEADLINE=$((now + SEND_BUDGET))
  [ "$RR_TASK_DEADLINE" -le "$deadline" ] || RR_TASK_DEADLINE=$deadline
  case "$FM_RR_READY" in
    elsewhere) return 0 ;;
    ready|marked)
      rm -f -- "$(rr_note_file "$requester" "$task")"
      rr_notice_clear "read-$requester-$task"
      key=$(fm_rr_key "$repo" "$FM_RR_PR_NUMBER" "$FM_RR_HEAD" "$review")
      [ "$FM_RR_READY" = marked ] || rr_ensure "$requester" "$reviewer" "$repo" "$review" "$guard" "$login" "$task" "$key"
      rec="$RR_DIR/$key"
      if [ -f "$rec" ] && rr_open "$rec" && fm_rr_lock "$STATE" "$key"; then
        rr_derive "$rec" "$rvhome"
        if [ "$RR_DELIVER" = on ]; then
          # A stop an earlier occurrence still owes goes before the new request.
          rr_withdraw_notices "$rec"
          rr_deliver "$rec"
          rr_notify "$rec"
        fi
        fm_rr_unlock "$STATE" "$key" || true
      fi
      while IFS= read -r rec; do
        [ -z "$rec" ] || rr_withdraw "$rec" "head replaced by $FM_RR_HEAD"
      done <<EOF_RECS
$(rr_task_records "$requester" "$task" "$review" "$key")
EOF_RECS
      ;;
    missing)
      rr_note "$requester" "$task"
      rr_notice_once "read-$requester-$task" "$FM_RR_REASON" \
        "could not check task $task of $requester${FM_RR_PR_URL:+ for $FM_RR_PR_URL}: $FM_RR_REASON; nothing was created or withdrawn, and it is checked again each sweep" || true
      while IFS= read -r rec; do
        [ -n "$rec" ] || continue
        fm_rr_lock "$STATE" "${rec##*/}" || continue
        # The need is unknown: the request stays open. A mark read in this
        # pass is kept as read; one that could not be read is not current, so
        # show presents no verdict on it.
        if rr_open "$rec"; then
          if [ -n "$FM_RR_MARK" ] && [ "$FM_RR_HEAD" = "$(rr_f "$rec" head)" ]; then
            fm_rr_set "$rec" "mark_state=$FM_RR_MARK" "mark_head=$FM_RR_HEAD" "mark_ref=$FM_RR_MARK_URL" "mark_id=$FM_RR_MARK_ID" "checked_at=$(rr_now)" \
              "missing_proof=$FM_RR_REASON" || true
          else
            fm_rr_set "$rec" mark_state= mark_head= mark_ref= mark_id= "missing_proof=$FM_RR_REASON" || true
          fi
        fi
        [ "$RR_DELIVER" != on ] || rr_stalls "$rec"
        fm_rr_unlock "$STATE" "${rec##*/}" || true
      done <<EOF_RECS
$(rr_task_records "$requester" "$task" "$review")
EOF_RECS
      ;;
    *)
      rr_note "$requester" "$task"
      rr_notice_clear "read-$requester-$task"
      while IFS= read -r rec; do
        [ -z "$rec" ] || rr_withdraw "$rec" "$FM_RR_REASON"
      done <<EOF_RECS
$(rr_task_records "$requester" "$task" "$review")
EOF_RECS
      ;;
  esac
}

# <lines> rotated to start after <cursor> (lines sort as text).
rr_rotate() {  # <cursor>
  sort -u | awk -v c="$1" '$0 > c { print; next } { rest[++n] = $0 } END { for (i = 1; i <= n; i++) print rest[i] }'
}

# The no-forge part of a pass for one record: withdraw it when its task
# record is gone, and retry the stop notices it owes.
rr_prepass_one() {  # <record>
  local rec=$1 home cur
  if rr_open "$rec"; then
    if [ -n "$RR_REFUSED" ]; then
      fm_rr_lock "$STATE" "${rec##*/}" || return 0
      rr_end_route "$rec" "the review route configuration is refused ($RR_REFUSED)"
      fm_rr_unlock "$STATE" "${rec##*/}" || true
      return 0
    fi
    cur=$(printf '%s' "$FM_RR_ROUTES" | awk -v r="$(rr_f "$rec" repo)" '$3 == r')
    if [ "$cur" != "$(fm_rr_route_of "$rec")" ]; then
      fm_rr_lock "$STATE" "${rec##*/}" || return 0
      if [ -z "$cur" ]; then
        rr_end_route "$rec" "the configuration no longer routes $(rr_f "$rec" repo)"
      else
        rr_end_route "$rec" "the route for $(rr_f "$rec" repo) is now ($cur), not ($(fm_rr_route_of "$rec"))"
      fi
      fm_rr_unlock "$STATE" "${rec##*/}" || true
      return 0
    fi
    home=$(fm_rr_mate_home "$FM_HOME" "$(rr_f "$rec" requester)") || return 0
    if [ ! -f "$home/state/$(rr_f "$rec" requester_task).meta" ]; then
      rr_withdraw "$rec" "the task record is gone (head $(rr_f "$rec" head))"
    elif [ "$RR_DELIVER" = on ] && [ -n "$(rr_f "$rec" stop_owed)" ] && fm_rr_lock "$STATE" "${rec##*/}"; then
      rr_withdraw_notices "$rec"
      fm_rr_unlock "$STATE" "${rec##*/}" || true
    fi
  elif { [ "$RR_DELIVER" = on ] || [ "$RR_DELIVER" = stops ]; } && fm_rr_lock "$STATE" "${rec##*/}"; then
    rr_withdraw_notices "$rec"
    fm_rr_unlock "$STATE" "${rec##*/}" || true
  fi
}

rr_scan() {
  local rc=0 start deadline other_deadline pre_deadline pre_cut=0 now budget requester reviewer repo review guard login rec home rvhome line task cursor
  local first='' rest='' n=0 entry
  fm_rr_route_parse "$CONFIG/review-route" || rc=$?
  [ "$rc" -ne 1 ] || return 0
  mkdir -p "$RR_DIR"
  trap 'rr_scan_exit $?' EXIT
  if [ "$rc" -ne 0 ]; then
    # A refused configuration makes no request, delivers and admits nothing,
    # and ends every open request as route changed, telling both mates; every
    # record is kept, and main passes reviews by hand until it is fixed.
    rr_notice_once route-invalid "$FM_RR_ROUTE_ERROR" \
      "config/review-route is refused ($FM_RR_ROUTE_ERROR); no review requests are made or delivered and open ones end as route changed until it is fixed, so pass reviews by hand" || true
    RR_REFUSED=$FM_RR_ROUTE_ERROR
    RR_DELIVER=stops
  else
    rr_notice_clear route-invalid
    RR_DELIVER=$FM_RR_DELIVER
  fi
  rr_bound_forge
  budget=$(num_or "${FM_CHECK_TIMEOUT:-}" 30)
  budget=$((budget - 5))
  [ "$budget" -le "$SCAN_BUDGET" ] || budget=$SCAN_BUDGET
  [ "$budget" -gt 0 ] || budget=1
  start=$(date +%s)
  deadline=$((start + budget))
  RR_PASS_START=$start$$
  RR_PASS_DEADLINE=$deadline
  RR_PASS_BUDGET=$budget
  # Shares of the pass (see the header's Order and budget): finding newly
  # ready builds keeps at least half; the persisted side (stop-notice retries,
  # then tasks with an open request) has the first half, the retries at most
  # a quarter of the pass.
  other_deadline=$((start + budget / 2))
  # No forge reads: stop notices still owed, and requests whose task is gone.
  # Each record has its own send budget, and the retries resume after the
  # record they last finished.
  pre_deadline=$((start + budget / 4))
  [ "$pre_deadline" -gt "$start" ] || pre_deadline=$other_deadline
  cursor=$(cat "$RR_DIR/.cursor-pre" 2>/dev/null || true)
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    now=$(date +%s)
    if [ "$now" -ge "$pre_deadline" ]; then
      rr_notice_once prepass-cut "cut" \
        "the scan's stop-notice retries reached their share of the budget; they resume from there next sweep, and the tasks were still checked" || true
      pre_cut=1
      break
    fi
    RR_TASK_DEADLINE=$((now + SEND_BUDGET))
    [ "$RR_TASK_DEADLINE" -le "$pre_deadline" ] || RR_TASK_DEADLINE=$pre_deadline
    rc=0
    ( rr_prepass_one "$rec" ) || rc=$?
    if [ "$rc" -ne 0 ]; then
      rr_notice_once "pre-failed-${rec##*/}" "$rc" \
        "retrying the notices of request ${rec##*/} stopped with exit $rc; the other requests were still handled" || true
    else
      rr_notice_clear "pre-failed-${rec##*/}"
    fi
    rr_cursor_put "$RR_DIR/.cursor-pre" "$rec"
  done <<EOF_RECS
$(rr_records | rr_rotate "$cursor")
EOF_RECS
  RR_TASK_DEADLINE=0
  [ "$pre_cut" = 1 ] || rr_notice_clear prepass-cut
  [ -z "$RR_REFUSED" ] || return 0
  # The tasks to check: those with an open request first, then the rest.
  while read -r requester reviewer repo review guard login; do
    [ -n "$requester" ] || continue
    n=$((n + 1))
    if ! rvhome=$(fm_rr_mate_home "$FM_HOME" "$reviewer") || ! secondmate_registry_line_for_id "$DATA/secondmates.md" "$requester"; then
      rr_notice_once "route-$requester-$reviewer" "unusable" \
        "route from $requester to $reviewer names a mate with no single local record in data/secondmates.md; no requests are made for it" || true
      continue
    fi
    if [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ]; then
      rr_notice_once "route-$requester-$reviewer" "remote" \
        "route names requester $requester, a remote home; review requests cover local homes only" || true
      continue
    fi
    home=$SECONDMATE_REGISTRY_HOME
    [ -d "$home/state" ] && [ ! -L "$home/state" ] || continue
    for rec in "$home/state"/*.meta; do
      [ -f "$rec" ] && [ ! -L "$rec" ] || continue
      task=${rec##*/}
      task=${task%.meta}
      entry="$n $requester $task"
      if [ -n "$(rr_task_records "$requester" "$task" "$review")" ]; then
        first="$first$entry"$'\n'
      else
        rest="$rest$entry"$'\n'
      fi
    done
  done <<EOF_ROUTES
$FM_RR_ROUTES
EOF_ROUTES
  [ -n "$rest" ] || other_deadline=$deadline
  RR_CHECKED=' '
  # The persisted side to its share, then discovery to the end of the pass,
  # then whatever discovery left back to the persisted side.
  rr_scan_side open "$first" "$other_deadline" || true
  rr_scan_side new "$rest" "$deadline" || true
  rr_scan_side open "$first" "$deadline" || true
}

# Check one side's tasks (open: tasks with an open request; new: the rest) in
# stable order, resuming after the side's cursor (state/review-requests/
# .cursor-<side>; a cursor naming a task that is gone resumes at the next one
# that exists), until <side-deadline>. Every task's own reads and sends stop
# at that deadline. The cursor moves past each task whatever its check did
# (passed, failed, blocked to its timeout, or raised), and a raised check is
# reported once. A task already checked in this pass is not checked again.
# Returns 1 when the side was cut before it checked every task.
rr_scan_side() {  # open|new <entries> <side-deadline>
  local side=$1 entries=$2 sdeadline=$3 cursor n requester task line reviewer repo review guard login rvhome home rc
  [ -n "$entries" ] || return 0
  cursor=$(cat "$RR_DIR/.cursor-$side" 2>/dev/null || true)
  while read -r n requester task; do
    [ -n "$n" ] || continue
    case "$RR_CHECKED" in *" $n/$requester/$task "*) continue ;; esac
    if [ "$(date +%s)" -ge "$sdeadline" ]; then
      [ "$sdeadline" -lt "$RR_PASS_DEADLINE" ] || rr_notice_once "scan-cut-$side" "cut" \
        "the scan reached its ${RR_PASS_BUDGET}s budget before checking every $([ "$side" = new ] && echo 'task without an open request' || echo 'task with an open request'); it resumes from there next sweep" || true
      return 1
    fi
    RR_CHECKED="$RR_CHECKED$n/$requester/$task "
    line=$(printf '%s' "$FM_RR_ROUTES" | sed -n "${n}p")
    read -r requester reviewer repo review guard login <<EOF_LINE
$line
EOF_LINE
    rvhome=$(fm_rr_mate_home "$FM_HOME" "$reviewer") || continue
    home=$(fm_rr_mate_home "$FM_HOME" "$requester") || continue
    rc=0
    if [ -f "$home/state/$task.meta" ]; then
      ( rr_process_task "$requester" "$reviewer" "$repo" "$review" "$guard" "$login" "$rvhome" "$home/state" "$task" "$sdeadline" ) || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
      rr_notice_once "task-failed-$requester-$task" "$rc" \
        "checking task $task of $requester stopped with exit $rc; the other tasks were still checked" || true
    else
      rr_notice_clear "task-failed-$requester-$task"
    fi
    rr_cursor_put "$RR_DIR/.cursor-$side" "$n $requester $task"
  done <<EOF_TASKS
$(printf '%s' "$entries" | rr_rotate "$cursor")
EOF_TASKS
  [ "$sdeadline" -lt "$RR_PASS_DEADLINE" ] || rr_notice_clear "scan-cut-$side"
  return 0
}

rr_scan_exit() {  # <status>
  trap - EXIT
  [ "$1" -eq 0 ] && return 0
  rr_notice_once scan-failed "$1" "the review-request scan stopped with exit $1; requests are kept and it runs again next sweep" || true
  exit "$1"
}

rr_claim() {  # <key> <job> [--resolve]
  local key=${1:-} job=${2:-} resolve=${3:-}
  fm_rr_key_valid "$key" || die "not a request key: $key"
  fm_pr_task_id_valid "$job" || die "not a job id: $job"
  [ -z "$resolve" ] || [ "$resolve" = --resolve ] || die "unknown option: $resolve"
  fm_rr_admit "$FM_HOME" "$job" claim "$key" "$resolve" || exit 1
}

rr_repair() {  # <key> [--release]
  local key=${1:-} release=${2:-} main rec url head occ opened r rc=0
  fm_rr_key_valid "$key" || die "not a request key: $key"
  [ -z "$release" ] || [ "$release" = --release ] || die "unknown option: $release"
  main=$(fm_rr_parent_home "$FM_HOME") || die "this home has no local parent home holding review requests"
  rec="$main/state/review-requests/$key"
  url=$(fm_rr_f "$rec" pr_url) head=$(fm_rr_f "$rec" head) occ=$(fm_rr_f "$rec" occurrence) opened=$(fm_rr_f "$rec" opened_at)
  if [ -z "$url" ]; then
    url=$(fm_rr_f "$STATE/review-claims/$key/claim" pr_url) head=$(fm_rr_f "$STATE/review-claims/$key/claim" head)
  fi
  fm_rr_admit_lock "$FM_HOME" || die "the review admission lock is busy; try again"
  fm_rr_reviewer_for "$FM_HOME" "$url" "$head" "$key" "$occ" "$opened"
  printf 'request %s\n  claim: %s\n  reviewer: %s (%s)\n  launch: %s\n' "$key" "$FM_RR_CLAIM_STATE" \
    "${FM_RR_REVIEWER_JOB:-none}" "$FM_RR_REVIEWER_HOW" "${FM_RR_REVIEWER_LAUNCH:-no launch recorded}"
  [ -z "$FM_RR_AMBIGUOUS" ] || printf '  ambiguous: %s\n' "$FM_RR_AMBIGUOUS"
  if [ -n "$release" ]; then
    case "$FM_RR_REVIEWER_LAUNCH" in
      live|launching)
        echo "error: reviewer job $FM_RR_REVIEWER_JOB is $FM_RR_REVIEWER_LAUNCH; stop it before releasing its request" >&2
        rc=1
        ;;
      *)
        if [ "$FM_RR_CLAIM_STATE" != none ]; then
          mv -- "$STATE/review-claims/$key" "$STATE/review-claims/.released-$key-$(rr_now)-$$" || rc=1
          [ "$rc" -ne 0 ] || printf 'released the claim on %s\n' "$key"
        elif [ "$FM_RR_REVIEWER_HOW" = adopted ]; then
          for r in "$STATE/review-launches/$FM_RR_REVIEWER_JOB".*; do
            [ -f "$r" ] && [ "$(fm_rr_f "$r" pr_url)" = "$url" ] && [ "$(fm_rr_f "$r" head)" = "$head" ] || continue
            fm_rr_set "$r" released=1 || rc=1
          done
          [ "$rc" -ne 0 ] || printf 'released adopted job %s from %s\n' "$FM_RR_REVIEWER_JOB" "$key"
        else
          printf 'nothing to release on %s\n' "$key"
        fi
        ;;
    esac
  fi
  fm_rr_admit_unlock "$FM_HOME"
  return "$rc"
}

# The phase show presents: a verdict phase only while the last read mark on
# this head backs it.
rr_shown_phase() {  # <record>
  local rec=$1 phase ms
  phase=$(rr_f "$rec" phase)
  # An open request whose saved route is no longer the current one has ended,
  # even before a pass records it (with the file removed, none will).
  if rr_open "$rec" && ! fm_rr_route_check "$CONFIG/review-route" "$rec"; then
    printf 'route-changed\n'
    return 0
  fi
  ms=$(rr_f "$rec" mark_state)
  if [ "$(rr_f "$rec" mark_head)" != "$(rr_f "$rec" head)" ]; then ms=''; fi
  case "$phase:$ms" in
    marked:success|changes-needed:failure|changes-needed:error) printf '%s\n' "$phase" ;;
    marked:*|changes-needed:*) printf 'unproven\n' ;;
    *) printf '%s\n' "$phase" ;;
  esac
}

rr_show_one() {  # <record>
  local rec=$1 f v phase ms
  phase=$(rr_shown_phase "$rec")
  printf 'request %s\n' "${rec##*/}"
  for f in pr_url head review requester requester_task reviewer occurrence; do
    v=$(rr_f "$rec" "$f")
    [ -z "$v" ] || printf '  %s: %s\n' "$f" "$v"
  done
  printf '  route: %s\n' "$(fm_rr_route_of "$rec")"
  if [ "$phase" = route-changed ]; then
    fm_rr_route_check "$CONFIG/review-route" "$rec" || true
    printf '  phase: route changed (%s; the record says %s, and nothing starts on the old route)\n' "$FM_RR_ROUTE_REASON" "$(rr_f "$rec" phase)"
  elif [ "$(rr_f "$rec" ended)" = route-changed ]; then
    printf '  phase: route changed (%s)\n' "$(rr_f "$rec" withdrawn_reason)"
  elif [ "$phase" = unproven ]; then
    printf '  phase: unproven (the record says %s, but no current %s mark on this head backs it)\n' "$(rr_f "$rec" phase)" "$(rr_f "$rec" review)"
  else
    printf '  phase: %s\n' "$phase"
  fi
  [ -z "$(rr_f "$rec" phase_at)" ] || printf '  phase_at: %s\n' "$(rr_f "$rec" phase_at)"
  printf '  owner: %s\n' "$(rr_owner "$rec" "$phase")"
  printf '  next action: %s\n' "$(rr_next_action "$rec" "$phase")"
  ms=$(rr_f "$rec" mark_state)
  if [ -n "$ms" ] && [ "$(rr_f "$rec" mark_head)" = "$(rr_f "$rec" head)" ]; then
    printf '  proof: the %s mark from %s is %s on this head, as read at %s\n' "$(rr_f "$rec" review)" \
      "$(rr_f "$rec" login)" "$ms" "$(rr_iso "$(rr_num "$rec" checked_at)")"
  else
    printf '  proof: no %s mark read for this head\n' "$(rr_f "$rec" review)"
  fi
  # The result link comes from the same mark record as the state shown,
  # never from an older one.
  case "$phase" in
    marked|changes-needed)
      if [ -n "$(rr_f "$rec" mark_ref)" ]; then
        printf '  result: %s\n' "$(rr_f "$rec" mark_ref)"
      else
        printf '  result: link missing (the %s mark on this head has no result link)\n' "$(rr_f "$rec" review)"
      fi
      ;;
  esac
  for f in ready_at found_at persisted_at delivery_attempts delivered_at claim_task claimed_at adopted ambiguous \
    extra_starts picked_up_at capacity_at reviewer_started_at guard_state stall escalated_stall \
    withdrawn_reason missing_proof; do
    v=$(rr_f "$rec" "$f")
    [ -z "$v" ] || printf '  %s: %s\n' "$f" "$v"
  done
}

rr_show() {
  local want_key='' want_pr='' rec f at verdict url head reason shown=0
  case "${1:-}" in
    '') ;;
    --pr) [ -n "${2:-}" ] || die "show --pr needs a pull request URL"; want_pr=$2 ;;
    *) fm_rr_key_valid "$1" || die "not a request key: $1"; want_key=$1 ;;
  esac
  [ -d "$RR_DIR" ] || { echo "no review requests"; return 0; }
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    if [ -n "$want_key" ]; then
      [ "${rec##*/}" = "$want_key" ] || continue
    elif [ -n "$want_pr" ]; then
      [ "$(rr_f "$rec" pr_url)" = "$want_pr" ] || continue
    else
      rr_open "$rec" || continue
    fi
    rr_show_one "$rec"
    shown=1
  done <<EOF_RECS
$(rr_records)
EOF_RECS
  [ -z "$want_key" ] || [ "$shown" = 1 ] || die "no request $want_key"
  for f in "$RR_DIR"/.task-*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    IFS=$'\t' read -r at verdict url head reason < "$f" || continue
    case "$verdict" in
      missing) ;;
      not-required) verdict='skipped, no review required' ;;
      *) [ -n "$want_pr" ] || continue ;;
    esac
    [ -z "$want_key" ] || continue
    [ -z "$want_pr" ] || [ "$url" = "$want_pr" ] || continue
    f=${f##*/.task-}
    printf 'task %s (%s): %s at %s (head %s): %s\n' "${f#*--}" "${f%%--*}" "$verdict" "$at" "$head" "$reason"
    shown=1
  done
  [ "$shown" = 1 ] || echo "no review requests"
}

# The recorded reviewer starts for the request's head: launch receipts scan
# saw start (kept in the record after cleanup) and any receipt started now;
# then the uncertain ones (no record seen, the spawn gone). Prints
# "<starts> <uncertain>", or fails when the reviewing home cannot be read.
rr_starts() {  # <record>
  local rec=$1 rvhome launched path job st uncertain=0 n=0 w
  rvhome=$(fm_rr_mate_home "$FM_HOME" "$(rr_f "$rec" reviewer)") || return 1
  [ -d "$rvhome/state" ] || return 1
  launched=$(rr_f "$rec" launched)
  while read -r path job st; do
    [ -n "$path" ] || continue
    case "$st" in
      live|ended|launching) launched=$(_fm_rr_word_add "$launched" "${path##*/}") ;;
      none|superseded) case " $launched " in *" ${path##*/} "*) ;; *) uncertain=$((uncertain + 1)) ;; esac ;;
    esac
  done <<EOF_RECEIPTS
$(fm_rr_receipts_for "$rvhome" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)")
EOF_RECEIPTS
  for w in $launched; do n=$((n + 1)); done
  printf '%s %s\n' "$n" "$uncertain"
}

rr_since() {  # <record> <from-field> <to-field>: seconds, or -
  local a b
  a=$(rr_num "$1" "$2")
  b=$(rr_num "$1" "$3")
  if [ -n "$a" ] && [ -n "$b" ]; then printf '%s\n' "$((b - a))"; else printf -- '-\n'; fi
}

rr_report() {
  local last=10 rec n=0 unclaimed=0 dups=0 starts uncertain unreadable=0 dispatch times='' median claimed newest
  case "${1:-}" in
    '') ;;
    --last) last=${2:-}; case "$last" in ''|*[!0-9]*|0) die "--last needs a positive number" ;; esac ;;
    *) die "usage: fm-review-request.sh report [--last <n>]" ;;
  esac
  [ -d "$RR_DIR" ] || { echo "no review requests"; return 0; }
  # The newest <last> requests by ready time.
  newest=$(rr_records | while IFS= read -r rec; do printf '%s\t%s\n' "$(rr_num "$rec" ready_at)" "$rec"; done \
    | sort -rn | head -n "$last" | cut -f2-)
  printf 'request\tpull request\tphase\tready->delivered\tready->picked up\tready->reviewer started\tclaimed\tstarts\tuncertain launches\n'
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    if read -r starts uncertain <<EOF_STARTS
$(rr_starts "$rec" || printf '? ?\n')
EOF_STARTS
    then :; fi
    if [ "$starts" = '?' ]; then
      unreadable=$((unreadable + 1))
    elif [ "$starts" -gt 1 ]; then
      dups=$((dups + starts - 1))
    fi
    claimed=yes
    [ -n "$(rr_f "$rec" picked_up_at)" ] || { claimed=no; unclaimed=$((unclaimed + 1)); }
    dispatch=$(rr_since "$rec" ready_at picked_up_at)
    [ "$dispatch" = - ] || times="$times$dispatch"$'\n'
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${rec##*/}" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" phase)" \
      "$(rr_since "$rec" ready_at delivered_at)" "$dispatch" "$(rr_since "$rec" ready_at reviewer_started_at)" "$claimed" "$starts" "$uncertain"
  done <<EOF_RECS
$newest
EOF_RECS
  median=$(printf '%s' "$times" | sort -n | awk 'NF { a[++n] = $1 } END { if (!n) print "-"; else if (n % 2) print a[(n + 1) / 2]; else print int((a[n / 2] + a[n / 2 + 1]) / 2) }')
  printf 'requests: %s\nmedian ready-to-dispatch seconds: %s\nunclaimed requests: %s\nduplicate starts: %s\n' "$n" "$median" "$unclaimed" "$dups"
  if [ "$unreadable" -gt 0 ]; then
    printf 'starts unreadable: %s requests (their reviewing home could not be read)\n' "$unreadable"
    return 1
  fi
}

case "${1:-}" in
  report) shift; rr_report "$@" ;;
  scan) [ "$#" -eq 1 ] || die "usage: fm-review-request.sh scan"; rr_scan ;;
  claim) shift; { [ "$#" -ge 2 ] && [ "$#" -le 3 ]; } || die "usage: fm-review-request.sh claim <key> <job-id> [--resolve]"; rr_claim "$@" ;;
  repair) shift; { [ "$#" -ge 1 ] && [ "$#" -le 2 ]; } || die "usage: fm-review-request.sh repair <key> [--release]"; rr_repair "$@" ;;
  show) shift; rr_show "$@" ;;
  *) die "usage: fm-review-request.sh scan | claim <key> <job-id> [--resolve] | repair <key> [--release] | show [<key> | --pr <url>] | report [--last <n>]" ;;
esac
