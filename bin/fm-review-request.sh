#!/usr/bin/env bash
# Track a required review from the requesting mate's ready pull request to the
# reviewing mate and back to its verdict, through main, without anyone
# relaying messages.
#
# bin/fm-review-request-lib.sh owns the route file, the request record, the
# claim record, the request key, the readiness check and the spawn check;
# docs/configuration.md "Review requests" owns the operator switch.
#
# scan (main home) - bin/fm-watch.sh runs it in every check sweep while
# config/review-route exists, so the normal path, a lost notification and a
# restart all reach the same readiness check. For each route it reads the
# requesting mate's local home (its data/secondmates.md record; a remote mate
# is skipped and noted once) and checks every task there.
#   Find or create: a ready task gets one durable request, created if absent
#   under the key's lock and written before any send. A request whose task
#   stopped being ready is withdrawn with the reason (closed, draft, replaced
#   head, a later status line, the task record gone), its reviewing mate is
#   told to stop when it was sent or claimed, and it is never sent again; a
#   replaced head is a new request. When a fact the check needs cannot be
#   read, nothing is created, withdrawn or advanced, and the missing proof is
#   kept for show.
#   Phase: every pass derives the phase of each request it found from facts
#   alone, never from messages or the record's own phase field. marked is a
#   success, and changes-needed a failure or error, of the route's review mark
#   posted by the route's login on the request's own head. Otherwise
#   reviewer-started is a job in the reviewing mate's home holding the claim
#   (or adopted) with "Review request: <key>" in its instructions;
#   waiting-capacity is a claim whose job has no record yet and that has a
#   review-turn wait in this home's state/review-turns/waits/; picked-up is any
#   other claim; requested is no claim. A head with a mark is a different
#   request from a newer head, so an old result never clears a new head. The
#   guard's state is read and shown separately and never proves anything.
#   Adoption: a request with no claim whose reviewing mate already runs
#   exactly one job with "Review of: <the pull request>" whose instructions
#   name the request's full head is adopted for that job. Two such jobs, or
#   one whose instructions do not name the head, is ambiguous: one notice to
#   the reviewing mate and one check wake, and claim refuses until the owner
#   claims one job with --resolve.
#   Delivery (only with "deliver on", only for a request this same pass found
#   ready or marked): the request goes to the reviewing mate through
#   bin/fm-send.sh --fire-and-forget with a delivery id fixed for the key and
#   a body fixed for the key, so a resend after a lost receipt lands on the
#   record already in the mate's inbox. Each phase is then told to both mates
#   once, the same view (head, owner of the next action, times, next action);
#   the requesting mate's notice for marked or changes-needed is the verdict
#   and points at the reviewing mate's result. Every send is counted in the
#   record before it is made and attempted at most FM_REVIEW_REQUEST_MAX_SENDS
#   (default 3) times, one per sweep; after the last failed attempt one check
#   wake names it and the request is kept.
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
#   Scan stops starting new work FM_CHECK_TIMEOUT (default 30) minus 5
#   seconds after it starts.
#
# claim <key> <job-id> [--resolve] (reviewing mate's home) - claim the request
# once before starting its reviewer. It reads main's request through this
# home's local parent binding and refuses unless the request is open, names
# this home's mate as the reviewer on a route main still has, is not adopted
# by another job, is not ambiguous (unless --resolve), and the readiness check
# still passes for the request's head. The claim is one atomic mkdir; a claim
# already held by the same job succeeds again, and one held by another job
# refuses naming it.
#
# show [<key> | --pr <url>] - print the requests (all open ones by default)
# with their head, phase, owner, next action, times, guard and any missing
# proof, plus each task whose last check found missing proof. It only reads.
#
# report [--last <n>] (main home) - the figures for the newest <n> requests by
# ready time (default 10): for each, the seconds from ready to delivered, to
# picked up (the ready-to-dispatch time) and to reviewer started, whether it
# was ever claimed, and how many reviewer jobs in the reviewing mate's home
# carry its key (an adopted job counts once); then the count, the median
# ready-to-dispatch time, the unclaimed requests and the duplicate starts (each
# start past the first). It only reads, and nothing on the merge path calls
# it. The live first handoff and the figures over ten eligible builds are read
# with it after the route is turned on in a live home.
#
# Usage: fm-review-request.sh scan
#        fm-review-request.sh claim <key> <job-id> [--resolve]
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
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

RR_DIR=$(fm_rr_dir "$STATE")
RR_READY_KEYS=' '
RR_DELIVER=off
MAX_SENDS=${FM_REVIEW_REQUEST_MAX_SENDS:-3}
case "$MAX_SENDS" in ''|*[!0-9]*|0) MAX_SENDS=3 ;; esac
PICKUP_GRACE=${FM_REVIEW_REQUEST_PICKUP_GRACE:-1800}
case "$PICKUP_GRACE" in ''|*[!0-9]*) PICKUP_GRACE=1800 ;; esac
STALL=${FM_REVIEW_REQUEST_STALL:-7200}
case "$STALL" in ''|*[!0-9]*) STALL=7200 ;; esac
SEND="$SCRIPT_DIR/fm-send.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_SEND:-}" ]; then
  SEND=$FM_REVIEW_REQUEST_SEND
fi

die() { echo "error: $*" >&2; exit 2; }

rr_now() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_NOW:-}" ]; then
    printf '%s\n' "$FM_REVIEW_REQUEST_NOW"
  else
    date +%s
  fi
}

rr_iso() {  # <epoch>: UTC time, or nothing for an empty epoch
  [ -n "${1:-}" ] || return 0
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s\n' "$1"
}

rr_log() { fm_rr_log "$1" "$2" "$3"; }  # <record> <phase> <detail>

rr_id() {  # <key> <name>: a 16-hex delivery id fixed for this key and notice
  printf '%s\0%s' "$1" "$2" | fm_pr_sha256 /dev/stdin | cut -c1-16
}

rr_physical() { (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P); }

# The local home of a registered mate, or nonzero (remote or unregistered).
rr_mate_home() {  # <mate-id>
  secondmate_registry_line_for_id "$DATA/secondmates.md" "$1" || return 1
  [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] || return 1
  printf '%s\n' "$SECONDMATE_REGISTRY_HOME"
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
  phase=$(fm_rr_get "$1" phase) || return 1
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

rr_f() { fm_rr_get "$1" "$2" 2>/dev/null || true; }  # <record> <field>: value or empty

# Who owes the next action in a phase.
rr_owner_role() {  # <phase>
  case "$1" in
    requested|picked-up|waiting-capacity|reviewer-started) printf 'reviewer\n' ;;
    changes-needed|marked) printf 'requester\n' ;;
    *) printf 'none\n' ;;
  esac
}

rr_next_action() {  # <record>
  local rec=$1
  case "$(rr_f "$rec" phase)" in
    requested) printf 'claim the request, then start its reviewer\n' ;;
    picked-up) printf 'start the claimed reviewer with "Review request: %s" in its instructions\n' "${rec##*/}" ;;
    waiting-capacity) printf 'start the claimed reviewer when the machine has room\n' ;;
    reviewer-started) printf 'finish the review and post the %s mark on the head\n' "$(rr_f "$rec" review)" ;;
    changes-needed) printf 'fix the review findings and freeze a new head\n' ;;
    marked) printf 'rerun the %s check if it has not passed, then merge\n' "$(rr_f "$rec" guard)" ;;
    *) printf 'none\n' ;;
  esac
}

rr_owner() {  # <record>: the mate that owes the next action
  case "$(rr_owner_role "$(rr_f "$1" phase)")" in
    reviewer) rr_f "$1" reviewer ;;
    requester) rr_f "$1" requester ;;
    *) printf 'none\n' ;;
  esac
}

# The shared view both mates get for the request's current phase. Every value
# in it is set once, so a resend of the same notice has the same body.
rr_view() {  # <record>
  local rec=$1 phase t
  phase=$(rr_f "$rec" phase)
  printf 'Review request %s: %s\n' "${rec##*/}" "$phase"
  printf 'Pull request: %s\n' "$(rr_f "$rec" pr_url)"
  printf 'Head: %s\n' "$(rr_f "$rec" head)"
  printf 'Requested by: %s (task %s); reviewed by: %s\n' "$(rr_f "$rec" requester)" "$(rr_f "$rec" requester_task)" "$(rr_f "$rec" reviewer)"
  printf 'Owner of the next action: %s\n' "$(rr_owner "$rec")"
  printf 'Next action: %s\n' "$(rr_next_action "$rec")"
  for t in ready_at:Ready delivered_at:Delivered picked_up_at:'Picked up' capacity_at:'Waiting for capacity' \
    reviewer_started_at:'Reviewer started' verdict_at:Verdict; do
    [ -z "$(rr_f "$rec" "${t%%:*}")" ] || printf '%s: %s\n' "${t#*:}" "$(rr_iso "$(rr_f "$rec" "${t%%:*}")")"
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

# Send one notice at most MAX_SENDS times, each attempt counted first, then
# report it once. The caller holds the key's lock and delivery is on.
rr_send() {  # <record> <name> <target> <body>
  local rec=$1 name=$2 target=$3 body=$4 key attempts rc=0
  key=${rec##*/}
  [ -z "$(rr_f "$rec" "${name}_sent_at")" ] || return 0
  attempts=$(rr_f "$rec" "${name}_attempts")
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  if [ "$attempts" -ge "$MAX_SENDS" ]; then
    if [ -z "$(rr_f "$rec" "${name}_escalated")" ] && fm_wake_append check review-request \
      "check: review-request: request $key for $(rr_f "$rec" pr_url): the $name notice was not delivered to $target after $attempts attempts; the request is kept"; then
      fm_rr_set "$rec" "${name}_escalated=1" || true
    fi
    return 0
  fi
  fm_rr_set "$rec" "${name}_attempts=$((attempts + 1))" || return 0
  FM_HOME="$FM_HOME" "$SEND" "$target" --fire-and-forget "$(rr_id "$key" "$name")" "$body" > /dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    fm_rr_set "$rec" "${name}_sent_at=$(rr_now)" && rr_log "$rec" "$(rr_f "$rec" phase)" "$name sent to $target" || true
  else
    rr_log "$rec" "$(rr_f "$rec" phase)" "$name attempt $((attempts + 1)) to $target unconfirmed" || true
  fi
}

rr_withdraw() {  # <record> <reason>
  local rec=$1 key
  key=${rec##*/}
  fm_rr_lock "$STATE" "$key" || return 0
  if rr_open "$rec"; then
    fm_rr_set "$rec" phase=withdrawn "phase_at=$(rr_now)" "withdrawn_reason=$2" \
      && rr_log "$rec" withdrawn "$2" || true
  fi
  # Tell a reviewing mate that has the request to stop.
  if [ "$RR_DELIVER" = on ] && [ "$(rr_f "$rec" phase)" = withdrawn ] \
    && { [ -n "$(rr_f "$rec" delivered_at)" ] || [ -n "$(rr_f "$rec" claim_task)" ]; }; then
    rr_send "$rec" n_reviewer_withdrawn "$(rr_f "$rec" reviewer)" \
      "$(printf 'Review request %s is withdrawn: %s\nPull request: %s\nHead: %s\nDo not start its reviewer; a review already running is no longer needed for this head.' \
        "$key" "$(rr_f "$rec" withdrawn_reason)" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)")"
  fi
  fm_rr_unlock "$STATE" "$key" || true
}

# Create or reopen the request for the ready task just checked.
rr_ensure() {  # <requester> <reviewer> <repo> <review> <guard> <login> <task> <key>
  local key=$8 rec now
  rec="$RR_DIR/$key"
  fm_rr_lock "$STATE" "$key" || return 0
  now=$(rr_now)
  if [ ! -e "$rec" ]; then
    fm_rr_set "$rec" "key=$key" "repo=$3" "pr_url=$FM_RR_PR_URL" "pr_number=$FM_RR_PR_NUMBER" \
      "head=$FM_RR_HEAD" "review=$4" "guard=$5" "login=$6" "requester=$1" "requester_task=$7" \
      "reviewer=$2" "ready_at=${FM_RR_READY_AT:-$now}" "found_at=$now" "persisted_at=$now" \
      phase=requested "phase_at=$now" delivery_attempts=0 \
      && rr_log "$rec" requested "found ready" || true
  elif [ "$(fm_rr_get "$rec" phase 2>/dev/null)" = withdrawn ]; then
    fm_rr_set "$rec" phase=requested "phase_at=$now" withdrawn_reason= missing_proof= \
      && rr_log "$rec" requested "ready again" || true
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

# Adopt a review the reviewing mate started some other way, or flag ambiguity.
rr_adopt() {  # <record> <reviewer-home>
  local rec=$1 rvhome=$2 meta job url head cands='' proven='' n=0 p=0
  url=$(rr_f "$rec" pr_url)
  head=$(rr_f "$rec" head)
  for meta in "$rvhome/state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    case "$(sed -n 's/^kind=//p' "$meta" | tail -1)" in secondmate|scout) continue ;; esac
    [ "$(sed -n 's/^review_of=//p' "$meta" | tail -1)" = "$url" ] || continue
    job=${meta##*/}
    job=${job%.meta}
    cands="$cands${cands:+ }$job"
    n=$((n + 1))
    if rr_brief_names "$rvhome" "$job" "$head"; then
      proven=$job
      p=$((p + 1))
    fi
  done
  [ "$n" -gt 0 ] || return 0
  if [ "$n" -eq 1 ] && [ "$p" -eq 1 ]; then
    fm_rr_set "$rec" adopted=1 "claim_task=$proven" "claimed_at=$(rr_now)" ambiguous= \
      && rr_log "$rec" "$(rr_f "$rec" phase)" "adopted reviewer job $proven" || true
    return 0
  fi
  [ "$(rr_f "$rec" ambiguous)" != "$cands" ] || return 0
  fm_rr_set "$rec" "ambiguous=$cands" && rr_log "$rec" "$(rr_f "$rec" phase)" "ambiguous reviewer jobs: $cands" || true
}

# Derive the request's phase from this pass's facts. The caller holds the lock.
rr_derive() {  # <record> <reviewer-home>
  local rec=$1 rvhome=$2 now phase old claim='' claimed='' ref w sets=()
  now=$(rr_now)
  old=$(rr_f "$rec" phase)
  claim=$(fm_rr_claim_task "$rvhome" "${rec##*/}" 2>/dev/null) || claim=
  if [ -n "$claim" ]; then
    claimed=$(fm_rr_get "$rvhome/state/review-claims/${rec##*/}/claim" claimed_at 2>/dev/null) || claimed=
    [ "$(rr_f "$rec" claim_task)" = "$claim" ] || sets+=("claim_task=$claim" "claimed_at=${claimed:-$now}" adopted= ambiguous=)
  elif [ "$(rr_f "$rec" adopted)" = 1 ]; then
    claim=$(rr_f "$rec" claim_task)
  else
    rr_adopt "$rec" "$rvhome"
    [ "$(rr_f "$rec" adopted)" != 1 ] || claim=$(rr_f "$rec" claim_task)
  fi
  case "$FM_RR_MARK" in
    success) phase=marked ;;
    failure|error) phase='changes-needed' ;;
    *)
      if [ -z "$claim" ]; then
        phase=requested
      elif [ -f "$rvhome/state/$claim.meta" ]; then
        if [ "$(rr_f "$rec" adopted)" = 1 ] || rr_brief_names "$rvhome" "$claim" "Review request: ${rec##*/}"; then
          phase='reviewer-started'
        else
          phase='picked-up'
          sets+=("missing_proof=reviewer job $claim does not carry Review request: ${rec##*/}")
        fi
      else
        phase='picked-up'
        for w in "$STATE/review-turns/waits/"*"--$claim"; do
          [ -f "$w" ] || continue
          [ "$(rr_physical "$(fm_rr_get "$w" home 2>/dev/null || echo /nonexistent)")" = "$(rr_physical "$rvhome")" ] || continue
          phase='waiting-capacity'
        done
      fi
      ;;
  esac
  [ -z "$claim" ] || [ -n "$(rr_f "$rec" picked_up_at)" ] || sets+=("picked_up_at=$now")
  [ "$phase" != waiting-capacity ] || [ -n "$(rr_f "$rec" capacity_at)" ] || sets+=("capacity_at=$now")
  [ "$phase" != reviewer-started ] || [ -n "$(rr_f "$rec" reviewer_started_at)" ] || sets+=("reviewer_started_at=$now")
  case "$phase" in
    marked|changes-needed)
      if [ "$(rr_f "$rec" verdict)" != "$phase" ]; then
        ref=$FM_RR_MARK_URL
        [ -n "$ref" ] || ref="the $(rr_f "$rec" review) mark from $(rr_f "$rec" login) on $(rr_f "$rec" head)"
        sets+=("verdict=$phase" "verdict_at=$now" "verdict_ref=$ref" "verdict_guard=${FM_RR_GUARD:-unread}")
      fi
      ;;
  esac
  sets+=("guard_state=${FM_RR_GUARD:-unread}")
  [ "$phase" = "$old" ] || sets+=("phase=$phase" "phase_at=$now")
  fm_rr_set "$rec" "${sets[@]}" || return 0
  [ "$phase" = "$old" ] || rr_log "$rec" "$phase" "from $old"
}

# Notices, verdict and stalls for one request found this pass. Lock held.
rr_notify() {  # <record>
  local rec=$1 key phase phase_at reviewer requester now base grace age stall_id body ambiguous
  key=${rec##*/}
  phase=$(rr_f "$rec" phase)
  phase_at=$(rr_f "$rec" phase_at)
  reviewer=$(rr_f "$rec" reviewer)
  requester=$(rr_f "$rec" requester)
  now=$(rr_now)
  case "$phase" in
    requested)
      [ -z "$(rr_f "$rec" delivered_at)" ] || rr_send "$rec" n_requester_requested "$requester" "$(rr_view "$rec")"
      ;;
    picked-up|waiting-capacity|reviewer-started|changes-needed|marked)
      body=$(rr_view "$rec")
      rr_send "$rec" "n_requester_${phase//-/_}" "$requester" "$body"
      rr_send "$rec" "n_reviewer_${phase//-/_}" "$reviewer" "$body"
      ;;
  esac
  ambiguous=$(rr_f "$rec" ambiguous)
  if [ -n "$ambiguous" ] && [ "$(rr_f "$rec" adopted)" != 1 ] && [ -z "$(rr_f "$rec" claim_task)" ]; then
    rr_send "$rec" n_reviewer_ambiguous "$reviewer" \
      "$(printf 'Review request %s for %s (head %s) matches review jobs already here (%s), and which one reviews this head cannot be proven.\nDo not start another reviewer. Claim the one that reviews this head: bin/fm-review-request.sh claim %s <job-id> --resolve' \
        "$key" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)" "$ambiguous" "$key")"
    rr_notice_once "ambiguous-$key" "$ambiguous" \
      "request $key for $(rr_f "$rec" pr_url) matches several or unproven review jobs at $reviewer ($ambiguous); $reviewer was asked to claim one, and no reviewer is started for it until then" || true
  fi
  case "$phase" in
    requested) base=$(rr_f "$rec" delivered_at); grace=$PICKUP_GRACE ;;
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
  case "$(rr_f "$rec" stall)" in
    "$stall_id:escalated") return 0 ;;
    "$stall_id:reminded")
      [ "$age" -ge $((2 * grace)) ] || return 0
      fm_wake_append check review-request \
        "check: review-request: request $key for $(rr_f "$rec" pr_url) has been $phase for ${age}s with no progress; $reviewer owes the next action ($(rr_next_action "$rec")); nothing was restarted" || return 0
      fm_rr_set "$rec" "stall=$stall_id:escalated" && rr_log "$rec" "$phase" "stall escalated" || true
      FM_HOME="$FM_HOME" "$SEND" "$reviewer" --fire-and-forget "$(rr_id "$key" "escalate-$stall_id")" \
        "$(printf 'Review request %s has been %s for %ss with no progress and was escalated to main.\n%s' "$key" "$phase" "$age" "$(rr_view "$rec")")" \
        > /dev/null 2>&1 || true
      ;;
    *)
      [ "$age" -ge "$grace" ] || return 0
      fm_rr_set "$rec" "stall=$stall_id:reminded" && rr_log "$rec" "$phase" "stall reminder" || return 0
      FM_HOME="$FM_HOME" "$SEND" "$reviewer" --fire-and-forget "$(rr_id "$key" "remind-$stall_id")" \
        "$(printf 'Reminder: review request %s has been %s for %ss.\n%s' "$key" "$phase" "$age" "$(rr_view "$rec")")" \
        > /dev/null 2>&1 || true
      ;;
  esac
}

rr_message() {  # <record>
  local rec=$1
  printf 'Review request %s\n' "$(fm_rr_get "$rec" key)"
  printf 'Pull request: %s\n' "$(fm_rr_get "$rec" pr_url)"
  printf 'Head: %s\n' "$(fm_rr_get "$rec" head)"
  printf 'Review: %s\n' "$(fm_rr_get "$rec" review)"
  printf 'Requested by: %s (task %s)\n' "$(fm_rr_get "$rec" requester)" "$(fm_rr_get "$rec" requester_task)"
  printf 'Before starting a reviewer, claim it: bin/fm-review-request.sh claim %s <review-task-id>\n' "$(fm_rr_get "$rec" key)"
  printf "Put this line in that reviewer's instructions: Review request: %s\n" "$(fm_rr_get "$rec" key)"
  printf 'Only a %s success from %s on that head proves the review; this message proves nothing.\n' \
    "$(fm_rr_get "$rec" review)" "$(fm_rr_get "$rec" login)"
}

rr_deliver() {  # <record>
  local rec=$1 key attempts reviewer msg err rc=0
  key=${rec##*/}
  fm_rr_lock "$STATE" "$key" || return 0
  if ! rr_open "$rec"; then
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  if [ "$(fm_rr_get "$rec" phase)" != requested ] || [ -n "$(rr_f "$rec" delivered_at)" ] \
    || [ -n "$(rr_f "$rec" claim_task)" ] || [ -n "$(rr_f "$rec" ambiguous)" ]; then
    rr_notify "$rec"
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  attempts=$(rr_f "$rec" delivery_attempts)
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  reviewer=$(rr_f "$rec" reviewer)
  if [ "$attempts" -ge "$MAX_SENDS" ]; then
    if [ -z "$(rr_f "$rec" escalated_stall)" ]; then
      if fm_wake_append check review-request \
        "check: review-request: request $key for $(rr_f "$rec" pr_url) was not delivered to $reviewer after $attempts attempts; the request is kept"; then
        fm_rr_set "$rec" escalated_stall=delivery && rr_log "$rec" requested "delivery escalated" || true
      fi
    fi
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  # Count the attempt before making it, so a stop mid-send never makes one free.
  if ! fm_rr_set "$rec" "delivery_attempts=$((attempts + 1))" "last_send_at=$(rr_now)"; then
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  msg=$(rr_message "$rec")
  err=$(FM_HOME="$FM_HOME" "$SEND" "$reviewer" --fire-and-forget "$key" "$msg" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    fm_rr_set "$rec" "delivered_at=$(rr_now)" && rr_log "$rec" requested "delivered to $reviewer" || true
    rr_notify "$rec"
  else
    rr_log "$rec" requested "send attempt $((attempts + 1)) unconfirmed: $(printf '%s' "$err" | head -1)" || true
  fi
  fm_rr_unlock "$STATE" "$key" || true
}

rr_scan_route() {  # <requester> <reviewer> <repo> <review> <guard> <login> <deadline>
  local requester=$1 reviewer=$2 repo=$3 review=$4 guard=$5 login=$6 deadline=$7
  local home rvhome rstate meta task key rec rtask rhead
  if ! rvhome=$(rr_mate_home "$reviewer") || ! secondmate_registry_line_for_id "$DATA/secondmates.md" "$requester"; then
    rr_notice_once "route-$requester-$reviewer" "unusable" \
      "route from $requester to $reviewer names a mate with no single local record in data/secondmates.md; no requests are made for it" || true
    return 0
  fi
  if [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ]; then
    rr_notice_once "route-$requester-$reviewer" "remote" \
      "route names requester $requester, a remote home; review requests cover local homes only" || true
    return 0
  fi
  home=$SECONDMATE_REGISTRY_HOME
  rstate="$home/state"
  [ -d "$rstate" ] && [ ! -L "$rstate" ] || return 0
  for meta in "$rstate"/*.meta; do
    [ "$(date +%s)" -lt "$deadline" ] || return 0
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    fm_rr_ready "$rstate" "$task" "$repo" "$review" "$guard" "$login" || true
    case "$FM_RR_READY" in
      elsewhere) continue ;;
      ready|marked)
        rm -f -- "$(rr_note_file "$requester" "$task")"
        key=$(fm_rr_key "$repo" "$FM_RR_PR_NUMBER" "$FM_RR_HEAD" "$review") || continue
        [ "$FM_RR_READY" = marked ] || rr_ensure "$requester" "$reviewer" "$repo" "$review" "$guard" "$login" "$task" "$key"
        rec="$RR_DIR/$key"
        if [ -f "$rec" ] && rr_open "$rec" && fm_rr_lock "$STATE" "$key"; then
          RR_READY_KEYS="$RR_READY_KEYS$key "
          rr_derive "$rec" "$rvhome" || true
          fm_rr_unlock "$STATE" "$key" || true
        elif [ -f "$rec" ]; then
          # Another pass holds the key; do not withdraw it as replaced.
          RR_READY_KEYS="$RR_READY_KEYS$key "
        fi
        ;;
      *) rr_note "$requester" "$task" ;;
    esac
    # Withdraw this task's other open requests, unless a fact was unreadable.
    [ "$FM_RR_READY" != missing ] || continue
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      [ "$(rr_f "$rec" requester)" = "$requester" ] && [ "$(rr_f "$rec" requester_task)" = "$task" ] \
        && [ "$(rr_f "$rec" review)" = "$review" ] || continue
      case "$RR_READY_KEYS" in *" ${rec##*/} "*) continue ;; esac
      rr_open "$rec" || continue
      if [ "$FM_RR_READY" = ready ] || [ "$FM_RR_READY" = marked ]; then
        rr_withdraw "$rec" "head replaced by $FM_RR_HEAD"
      else
        rr_withdraw "$rec" "$FM_RR_REASON"
      fi
    done <<EOF_RECS
$(rr_records)
EOF_RECS
  done
  # A request whose task record is gone is withdrawn too.
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    [ "$(rr_f "$rec" requester)" = "$requester" ] && [ "$(rr_f "$rec" review)" = "$review" ] || continue
    rr_open "$rec" || continue
    rtask=$(rr_f "$rec" requester_task)
    rhead=$(rr_f "$rec" head)
    [ -f "$rstate/$rtask.meta" ] || rr_withdraw "$rec" "the task record is gone (head $rhead)"
  done <<EOF_RECS
$(rr_records)
EOF_RECS
}

rr_scan() {
  local rc=0 budget start deadline requester reviewer repo review guard login rec
  fm_rr_route_parse "$CONFIG/review-route" || rc=$?
  [ "$rc" -ne 1 ] || return 0
  mkdir -p "$RR_DIR"
  if [ "$rc" -ne 0 ]; then
    rr_notice_once route-invalid "$FM_RR_ROUTE_ERROR" \
      "config/review-route is invalid ($FM_RR_ROUTE_ERROR); no review requests are made until it is fixed" || true
    return 0
  fi
  rm -f -- "$RR_DIR/.notice-route-invalid"
  RR_DELIVER=$FM_RR_DELIVER
  budget=${FM_CHECK_TIMEOUT:-30}
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  start=$(date +%s)
  deadline=$((start + budget - 5))
  while read -r requester reviewer repo review guard login; do
    [ -n "$requester" ] || continue
    rr_scan_route "$requester" "$reviewer" "$repo" "$review" "$guard" "$login" "$deadline"
  done <<EOF_ROUTES
$FM_RR_ROUTES
EOF_ROUTES
  [ "$RR_DELIVER" = on ] || return 0
  # Send only for what this same pass found: the recheck before dispatch.
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    case "$RR_READY_KEYS" in *" ${rec##*/} "*) ;; *) continue ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || return 0
    rr_deliver "$rec"
  done <<EOF_RECS
$(rr_records)
EOF_RECS
}

rr_claim() {  # <key> <job> [--resolve]
  local key=${1:-} job=${2:-} resolve=${3:-} main rec reviewer rvhome requester rhome holder dir tmp
  fm_rr_key_valid "$key" || die "not a request key: $key"
  fm_pr_task_id_valid "$job" || die "not a job id: $job"
  [ -z "$resolve" ] || [ "$resolve" = --resolve ] || die "unknown option: $resolve"
  main=$(fm_rr_parent_home "$FM_HOME") || die "this home has no local parent home to read the request from"
  rec="$main/state/review-requests/$key"
  [ -f "$rec" ] && [ ! -L "$rec" ] || die "main has no review request $key"
  [ "$(rr_f "$rec" phase)" != withdrawn ] || die "review request $key is withdrawn: $(rr_f "$rec" withdrawn_reason)"
  reviewer=$(rr_f "$rec" reviewer)
  requester=$(rr_f "$rec" requester)
  DATA="$main/data"
  rvhome=$(rr_mate_home "$reviewer") || die "main does not record $reviewer as a local mate"
  [ "$(rr_physical "$rvhome")" = "$(rr_physical "$FM_HOME")" ] || die "review request $key is for $reviewer, not this home"
  fm_rr_route_parse "$main/config/review-route" || die "main has no valid review route"
  printf '%s' "$FM_RR_ROUTES" | grep -qxF "$requester $reviewer $(rr_f "$rec" repo) $(rr_f "$rec" review) $(rr_f "$rec" guard) $(rr_f "$rec" login)" \
    || die "main no longer routes this review from $requester to $reviewer"
  if [ "$(rr_f "$rec" adopted)" = 1 ] && [ "$(rr_f "$rec" claim_task)" != "$job" ]; then
    die "review request $key is already adopted by job $(rr_f "$rec" claim_task)"
  fi
  if [ -n "$(rr_f "$rec" ambiguous)" ] && [ -z "$resolve" ]; then
    die "review request $key matches jobs already here ($(rr_f "$rec" ambiguous)); claim the one that reviews this head with --resolve, and start no other"
  fi
  rhome=$(rr_mate_home "$requester") || die "main does not record $requester as a local mate"
  fm_rr_ready "$rhome/state" "$(rr_f "$rec" requester_task)" "$(rr_f "$rec" repo)" "$(rr_f "$rec" review)" \
    "$(rr_f "$rec" guard)" "$(rr_f "$rec" login)" || true
  case "$FM_RR_READY" in
    ready) ;;
    marked) die "review request $key is already marked on its head" ;;
    *) die "review request $key is not ready now: ${FM_RR_REASON:-the task is no longer a candidate}" ;;
  esac
  [ "$(fm_rr_key "$(rr_f "$rec" repo)" "$FM_RR_PR_NUMBER" "$FM_RR_HEAD" "$(rr_f "$rec" review)")" = "$key" ] \
    || die "review request $key is for head $(rr_f "$rec" head), but the pull request is now at $FM_RR_HEAD"
  dir="$STATE/review-claims/$key"
  mkdir -p "$STATE/review-claims"
  if mkdir "$dir" 2>/dev/null; then
    tmp=$(mktemp "$dir/.claim.XXXXXX")
    printf 'key=%s\ntask=%s\nclaimed_at=%s\npr_url=%s\nhead=%s\nreview=%s\n' \
      "$key" "$job" "$(rr_now)" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" head)" "$(rr_f "$rec" review)" > "$tmp"
    mv -f -- "$tmp" "$dir/claim"
    printf 'claimed review request %s for %s; start it with "Review request: %s" in its instructions\n' "$key" "$job" "$key"
    return 0
  fi
  holder=$(fm_rr_claim_task "$FM_HOME" "$key") || holder=unknown
  [ "$holder" = "$job" ] || { echo "error: review request $key is already claimed by $holder" >&2; exit 1; }
  printf 'review request %s is already claimed by %s\n' "$key" "$job"
}

rr_show_one() {  # <record>
  local rec=$1 f v
  printf 'request %s\n' "${rec##*/}"
  for f in pr_url head review requester requester_task reviewer phase phase_at; do
    v=$(rr_f "$rec" "$f")
    [ -z "$v" ] || printf '  %s: %s\n' "$f" "$v"
  done
  printf '  owner: %s\n' "$(rr_owner "$rec")"
  printf '  next action: %s\n' "$(rr_next_action "$rec")"
  for f in ready_at found_at persisted_at delivery_attempts delivered_at claim_task claimed_at adopted ambiguous \
    picked_up_at capacity_at reviewer_started_at verdict verdict_at verdict_ref guard_state stall escalated_stall \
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
    [ "$verdict" = missing ] || [ -n "$want_pr" ] || continue
    [ -z "$want_key" ] || continue
    [ -z "$want_pr" ] || [ "$url" = "$want_pr" ] || continue
    f=${f##*/.task-}
    printf 'task %s (%s): %s at %s (head %s): %s\n' "${f#*--}" "${f%%--*}" "$verdict" "$at" "$head" "$reason"
    shown=1
  done
  [ "$shown" = 1 ] || echo "no review requests"
}

rr_starts() {  # <record>: reviewer jobs carrying the key in the reviewing mate's home
  local rec=$1 rvhome meta job n=0 adopted
  rvhome=$(rr_mate_home "$(rr_f "$rec" reviewer)") || { printf '0\n'; return 0; }
  adopted=$(rr_f "$rec" adopted)
  for meta in "$rvhome/state"/*.meta; do
    [ -f "$meta" ] || continue
    job=${meta##*/}
    job=${job%.meta}
    if rr_brief_names "$rvhome" "$job" "Review request: ${rec##*/}" \
      || { [ "$adopted" = 1 ] && [ "$job" = "$(rr_f "$rec" claim_task)" ]; }; then
      n=$((n + 1))
    fi
  done
  printf '%s\n' "$n"
}

rr_since() {  # <record> <from-field> <to-field>: seconds, or -
  local a b
  a=$(rr_f "$1" "$2")
  b=$(rr_f "$1" "$3")
  if [ -n "$a" ] && [ -n "$b" ]; then printf '%s\n' "$((b - a))"; else printf -- '-\n'; fi
}

rr_report() {
  local last=10 rec n=0 unclaimed=0 dups=0 starts dispatch times='' median claimed newest
  case "${1:-}" in
    '') ;;
    --last) last=${2:-}; case "$last" in ''|*[!0-9]*|0) die "--last needs a positive number" ;; esac ;;
    *) die "usage: fm-review-request.sh report [--last <n>]" ;;
  esac
  [ -d "$RR_DIR" ] || { echo "no review requests"; return 0; }
  # The newest <last> requests by ready time.
  newest=$(rr_records | while IFS= read -r rec; do printf '%s\t%s\n' "$(rr_f "$rec" ready_at)" "$rec"; done \
    | sort -rn | head -n "$last" | cut -f2-)
  printf 'request\tpull request\tphase\tready->delivered\tready->picked up\tready->reviewer started\tclaimed\tstarts\n'
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    starts=$(rr_starts "$rec")
    [ "$starts" -le 1 ] || dups=$((dups + starts - 1))
    claimed=yes
    [ -n "$(rr_f "$rec" claim_task)" ] || { claimed=no; unclaimed=$((unclaimed + 1)); }
    dispatch=$(rr_since "$rec" ready_at picked_up_at)
    [ "$dispatch" = - ] || times="$times$dispatch"$'\n'
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${rec##*/}" "$(rr_f "$rec" pr_url)" "$(rr_f "$rec" phase)" \
      "$(rr_since "$rec" ready_at delivered_at)" "$dispatch" "$(rr_since "$rec" ready_at reviewer_started_at)" "$claimed" "$starts"
  done <<EOF_RECS
$newest
EOF_RECS
  median=$(printf '%s' "$times" | sort -n | awk 'NF { a[++n] = $1 } END { if (!n) print "-"; else if (n % 2) print a[(n + 1) / 2]; else print int((a[n / 2] + a[n / 2 + 1]) / 2) }')
  printf 'requests: %s\nmedian ready-to-dispatch seconds: %s\nunclaimed requests: %s\nduplicate starts: %s\n' "$n" "$median" "$unclaimed" "$dups"
}

case "${1:-}" in
  report) shift; rr_report "$@" ;;
  scan) [ "$#" -eq 1 ] || die "usage: fm-review-request.sh scan"; rr_scan ;;
  claim) shift; { [ "$#" -ge 2 ] && [ "$#" -le 3 ]; } || die "usage: fm-review-request.sh claim <key> <job-id> [--resolve]"; rr_claim "$@" ;;
  show) shift; rr_show "$@" ;;
  *) die "usage: fm-review-request.sh scan | claim <key> <job-id> [--resolve] | show [<key> | --pr <url>] | report [--last <n>]" ;;
esac
