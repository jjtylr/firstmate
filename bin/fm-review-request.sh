#!/usr/bin/env bash
# Track a required review from the requesting mate's ready pull request to the
# reviewing mate, through main, without anyone relaying messages.
#
# Runs in the main home. config/review-route turns it on and names each route
# (bin/fm-review-request-lib.sh owns the file format, the record format, the
# request key and the readiness check; docs/configuration.md "Review requests"
# owns the operator switch).
#
# scan - bin/fm-watch.sh runs it in every check sweep while config/review-route
# exists, so the normal path, a lost notification and a restart all reach the
# same readiness check. For each route it reads the requesting mate's local
# home (its data/secondmates.md record; a remote mate is skipped and noted
# once) and checks every task there. A ready task gets one durable request,
# created if absent under the key's lock; the record is written before any
# send. A request whose task stopped being ready is withdrawn with the reason
# (closed, draft, replaced head, a later status line, the task record gone)
# and is never redelivered; a replaced head is a new request. When a fact the
# check needs cannot be read, nothing is created or withdrawn and the missing
# proof is kept for show.
# With "deliver on", each open request not yet delivered is sent to the
# reviewing mate through bin/fm-send.sh --fire-and-forget <key>: the same
# delivery id and the same body every time, so a resend after a lost receipt
# lands on the record already in the mate's inbox. A send is attempted at most
# FM_REVIEW_REQUEST_MAX_SENDS times (default 3), one per sweep, each attempt
# counted in the record before it is made; after the last failed attempt one
# check wake names the request. With "deliver off" (or no deliver line) scan
# still records and withdraws, sends nothing, and keeps every request, so
# turning delivery back on sends what is outstanding. Scan stops starting new
# work FM_CHECK_TIMEOUT (default 30) minus 5 seconds after it starts.
#
# show [<key> | --pr <url>] - print the requests (all open ones by default)
# with their head, phase, times and any missing proof, plus each task whose
# last check found missing proof. It only reads.
#
# Usage: fm-review-request.sh scan
#        fm-review-request.sh show [<key> | --pr <url>]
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
MAX_SENDS=${FM_REVIEW_REQUEST_MAX_SENDS:-3}
case "$MAX_SENDS" in ''|*[!0-9]*|0) MAX_SENDS=3 ;; esac
SEND="$SCRIPT_DIR/fm-send.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_SEND:-}" ]; then
  SEND=$FM_REVIEW_REQUEST_SEND
fi

die() { echo "error: $*" >&2; exit 2; }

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
  { printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$FM_RR_READY" "${FM_RR_PR_URL:--}" "${FM_RR_HEAD:--}" "${FM_RR_REASON:--}" > "$tmp" \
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

rr_withdraw() {  # <record> <reason>
  local rec=$1 key now
  key=${rec##*/}
  fm_rr_lock "$STATE" "$key" || return 0
  if rr_open "$rec"; then
    now=$(date +%s)
    fm_rr_set "$rec" phase=withdrawn "phase_at=$now" "withdrawn_reason=$2" \
      && fm_rr_log "$rec" withdrawn "$2" || true
  fi
  fm_rr_unlock "$STATE" "$key" || true
}

# Create or reopen the request for the ready task just checked.
rr_ensure() {  # <requester> <reviewer> <repo> <review> <guard> <login> <task> <key>
  local key=$8 rec now
  rec="$RR_DIR/$key"
  fm_rr_lock "$STATE" "$key" || return 0
  now=$(date +%s)
  if [ ! -e "$rec" ]; then
    fm_rr_set "$rec" "key=$key" "repo=$3" "pr_url=$FM_RR_PR_URL" "pr_number=$FM_RR_PR_NUMBER" \
      "head=$FM_RR_HEAD" "review=$4" "guard=$5" "login=$6" "requester=$1" "requester_task=$7" \
      "reviewer=$2" "ready_at=${FM_RR_READY_AT:-$now}" "found_at=$now" "persisted_at=$now" \
      phase=requested "phase_at=$now" delivery_attempts=0 \
      && fm_rr_log "$rec" requested "found ready" || true
  elif [ "$(fm_rr_get "$rec" phase 2>/dev/null)" = withdrawn ]; then
    fm_rr_set "$rec" phase=requested "phase_at=$now" withdrawn_reason= missing_proof= \
      && fm_rr_log "$rec" requested "ready again" || true
  else
    [ -z "$(fm_rr_get "$rec" missing_proof 2>/dev/null)" ] || fm_rr_set "$rec" missing_proof= || true
  fi
  fm_rr_unlock "$STATE" "$key" || true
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
  local rec=$1 key attempts reviewer now msg err rc=0
  key=${rec##*/}
  fm_rr_lock "$STATE" "$key" || return 0
  if ! rr_open "$rec" || [ "$(fm_rr_get "$rec" phase)" != requested ] \
    || [ -n "$(fm_rr_get "$rec" delivered_at 2>/dev/null)" ]; then
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  attempts=$(fm_rr_get "$rec" delivery_attempts 2>/dev/null || echo 0)
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  reviewer=$(fm_rr_get "$rec" reviewer)
  if [ "$attempts" -ge "$MAX_SENDS" ]; then
    if [ -z "$(fm_rr_get "$rec" escalated_stall 2>/dev/null)" ]; then
      if fm_wake_append check review-request \
        "check: review-request: request $key for $(fm_rr_get "$rec" pr_url) was not delivered to $reviewer after $attempts attempts; the request is kept"; then
        fm_rr_set "$rec" escalated_stall=delivery && fm_rr_log "$rec" requested "delivery escalated" || true
      fi
    fi
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  now=$(date +%s)
  # Count the attempt before making it, so a stop mid-send never makes one free.
  if ! fm_rr_set "$rec" "delivery_attempts=$((attempts + 1))" "last_send_at=$now"; then
    fm_rr_unlock "$STATE" "$key" || true
    return 0
  fi
  msg=$(rr_message "$rec")
  err=$(FM_HOME="$FM_HOME" "$SEND" "$reviewer" --fire-and-forget "$key" "$msg" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    now=$(date +%s)
    fm_rr_set "$rec" "delivered_at=$now" && fm_rr_log "$rec" requested "delivered to $reviewer" || true
  else
    fm_rr_log "$rec" requested "send attempt $((attempts + 1)) unconfirmed: $(printf '%s' "$err" | head -1)" || true
  fi
  fm_rr_unlock "$STATE" "$key" || true
}

rr_scan_route() {  # <requester> <reviewer> <repo> <review> <guard> <login> <deadline>
  local requester=$1 reviewer=$2 repo=$3 review=$4 guard=$5 login=$6 deadline=$7
  local home rstate meta task key rec rtask rhead
  if ! secondmate_registry_line_for_id "$DATA/secondmates.md" "$requester"; then
    rr_notice_once "route-$requester" "unregistered" \
      "route names requester $requester, which has no single local record in data/secondmates.md; no requests are made for it" || true
    return 0
  fi
  if [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ]; then
    rr_notice_once "route-$requester" "remote" \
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
      ready)
        rm -f -- "$(rr_note_file "$requester" "$task")"
        key=$(fm_rr_key "$repo" "$FM_RR_PR_NUMBER" "$FM_RR_HEAD" "$review") || continue
        RR_READY_KEYS="$RR_READY_KEYS$key "
        rr_ensure "$requester" "$reviewer" "$repo" "$review" "$guard" "$login" "$task" "$key"
        ;;
      *) rr_note "$requester" "$task" ;;
    esac
    # Withdraw this task's other open requests, unless a fact was unreadable
    # or the review already landed on the recorded head.
    case "$FM_RR_READY" in missing|marked) continue ;; esac
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      [ "$(fm_rr_get "$rec" requester)" = "$requester" ] && [ "$(fm_rr_get "$rec" requester_task)" = "$task" ] \
        && [ "$(fm_rr_get "$rec" review)" = "$review" ] || continue
      case "$RR_READY_KEYS" in *" ${rec##*/} "*) continue ;; esac
      rr_open "$rec" || continue
      if [ "$FM_RR_READY" = ready ]; then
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
    [ "$(fm_rr_get "$rec" requester)" = "$requester" ] && [ "$(fm_rr_get "$rec" review)" = "$review" ] || continue
    rr_open "$rec" || continue
    rtask=$(fm_rr_get "$rec" requester_task)
    rhead=$(fm_rr_get "$rec" head)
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
  [ "$FM_RR_DELIVER" = on ] || return 0
  # Deliver only what this same pass found ready: the recheck before dispatch.
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    case "$RR_READY_KEYS" in *" ${rec##*/} "*) ;; *) continue ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || return 0
    rr_deliver "$rec"
  done <<EOF_RECS
$(rr_records)
EOF_RECS
}

rr_show_one() {  # <record>
  local rec=$1 f v
  printf 'request %s\n' "${rec##*/}"
  for f in pr_url head review requester requester_task reviewer phase phase_at ready_at found_at \
    persisted_at delivery_attempts delivered_at escalated_stall withdrawn_reason missing_proof; do
    v=$(fm_rr_get "$rec" "$f" 2>/dev/null) || continue
    [ -n "$v" ] || continue
    printf '  %s: %s\n' "$f" "$v"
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
      [ "$(fm_rr_get "$rec" pr_url)" = "$want_pr" ] || continue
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
    printf 'task %s (%s): %s at %s: %s\n' "${f#*--}" "${f%%--*}" "$verdict" "$at" "$reason"
    shown=1
  done
  [ "$shown" = 1 ] || echo "no review requests"
}

case "${1:-}" in
  scan) [ "$#" -eq 1 ] || die "usage: fm-review-request.sh scan"; rr_scan ;;
  show) shift; rr_show "$@" ;;
  *) die "usage: fm-review-request.sh scan | show [<key> | --pr <url>]" ;;
esac
