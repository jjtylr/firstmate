#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_RR_* fields are output globals for sourcing callers.
# fm-review-request-lib.sh - the durable review request a main home keeps when
# a requesting mate's pull request needs a review the reviewing mate runs.
#
# ONE owner of the review-request record format, the route configuration
# parse, the request key, the readiness check, the reviewer derivation and the
# admission decision every claim and every reviewer start passes.
# bin/fm-review-request.sh owns the commands that use them;
# docs/configuration.md "Review requests" owns the operator switch.
#
# Route configuration (main home, config/review-route; absent = feature off):
#   deliver on|off        at most once; absent means off. Off still records.
#   route requester=<mate-id> reviewer=<mate-id> repo=<host>/<owner>/<repo>
#         review=<status-context> guard=<check-name> login=<forge-login>
# Blank or whitespace-only lines and lines starting with # are ignored. Every
# route field is one token of [A-Za-z0-9._/:@-], and each repository has at
# most one route. Any other line, a second route for one repository, or a file
# that is not a readable regular file makes the whole file refused, so a typo
# never quietly delivers to the wrong mate.
# review is the mark the reviewing mate posts (the only proof of review);
# guard is the required check that waits for that mark.
#
# Request key: the first 16 hex characters of
#   sha256(<repo> NUL <pull-request-number> NUL <full-head-sha> NUL <review>)
# so one repository, pull request, exact commit and review kind is one request,
# and a replaced head is a new request.
#
# Request record (main home, state/review-requests/<key>, key=value lines, one
# value per line, written whole through a temporary file and a rename):
#   schema=fm-review-request.v1
#   key repo pr_url pr_number head review guard login requester requester_task
#   reviewer ready_at found_at persisted_at phase phase_at occurrence
#   delivery_attempts last_send_at delivered_at escalated_stall withdrawn_reason
#   withdrawn_from missing_proof claim_task claimed_at adopted ambiguous picked_up_at
#   capacity_at reviewer_started_at launched checked_at mark_state mark_head
#   mark_ref mark_id verdict verdict_at verdict_ref guard_state guard_told guard_seq
#   stall stop_owed route ended, plus o<occurrence>_<notice>_attempts, _sent_at and
#   _escalated for each notice (see bin/fm-review-request.sh). stop_owed lists
#   the earlier occurrences whose stop notices are still to be sent. route
#   is the normalized route line the occurrence was made for (a record without
#   it reads its route from requester, reviewer, repo, review, guard and
#   login); ended=route-changed marks a withdrawal because that route is no
#   longer the current one.
# Times are Unix seconds. phase is one of requested, picked-up,
# waiting-capacity, reviewer-started, changes-needed, marked, withdrawn; scan
# derives it from facts on every pass and records it only for display, timing
# and notices, so a hand-edited phase is overwritten and proves nothing.
# occurrence counts the times the request opened on its head: a request
# withdrawn and found ready again on the same head is a new occurrence with its
# own delivery, claim and notices (a missing occurrence reads as 1).
# mark_state, mark_head, mark_ref, mark_id and checked_at are one mark record
# as the last pass read it: the newest status from the route's login with the
# review context on the request's head, in the forge's own order. A pass whose
# mark read fails empties the first four, so show presents no verdict without
# current proof, and show takes the state and the result link from these
# fields together, never from an older mark; verdict is set only while that
# proof is current.
# launched is the set of launch receipts (below) scan has seen start.
# A reader ignores fields it does not know, so later fields keep this version
# readable. state/review-requests/<key>.log takes one line per phase change:
# <epoch> TAB <phase> TAB <detail>. state/review-requests/<key>.d/ keeps the
# text of each notice as first sent, so a resend is the same text.
#
# Readiness (fm_rr_ready) reads only durable facts, never prose: the
# requesting mate's task record (state/<task>.meta: a ship task with pr=,
# pr_head= and branch=), that task's ready report (fm_dod_reported_pr_url over
# its typed status lines, where a later working update does not hide it), its
# backlog hold (state/holds.json, bin/fm-holds-refresh.sh), and the forge: the
# pull request is open, not a draft, on the task's branch, at the recorded
# head; the guard is a required check on its base branch and has not passed
# on that head (pending, failed, errored, cancelled or never run, whatever
# the reason); the review mark from the route's login is not already a success
# there; and every other check is settled green. The guard decides that a
# review is required; it never proves one.
#
# Claim (reviewing mate's home, state/review-claims/<key>/claim): fields key
# task claimed_at pr_url head review occurrence via. It is published whole: the
# claim file is written into a fresh directory that is then renamed into
# place. Claims are never removed automatically; a replaced or released claim
# is moved aside, never deleted.
#
# Launch receipt (reviewing mate's home, state/review-launches/<job>.<epoch>.<pid>):
# fields job pr_url head key admitted_at pid, written by the admission of every
# reviewer start a route covers. head is the pull request's head on the forge
# at admission. A receipt is never removed, so cleanup never lowers the count
# of starts. fm_rr_launch_state reads what became of a job's newest receipt:
# none (the spawn stopped before the job had a record), launching (the spawn
# is still running), live (the job's endpoint exists) or ended (the job has a
# record and its endpoint is gone); an older receipt of the same job is
# superseded.
#
# Admission (fm_rr_admit) is the one decision for `claim` and for a new
# reviewer's spawn, taken under the reviewing home's state/review-claims/.admit.lock.
# It rechecks the request's owner, route, head, open and not draft, hold and
# mark at that moment, and derives the request's reviewer with
# fm_rr_reviewer_for, the same derivation scan shows. With no route file in
# main it refuses nothing and writes nothing.
#
# Sourcing has no side effects beyond its sourced libraries.

_FM_RR_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# bin/fm-spawn.sh already holds these when it sources this library.
if ! declare -F fm_dod_reported_pr_url >/dev/null 2>&1; then
  # shellcheck source=bin/fm-dod-lib.sh
  . "$_FM_RR_LIB_DIR/fm-dod-lib.sh"
fi
if ! declare -F fm_secondmate_parent_record_parse >/dev/null 2>&1; then
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "$_FM_RR_LIB_DIR/fm-secondmate-parent-lib.sh"
fi
if ! declare -F secondmate_registry_line_for_id >/dev/null 2>&1; then
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$_FM_RR_LIB_DIR/fm-secondmate-registry-lib.sh"
fi
if ! declare -F fm_backend_target_exists >/dev/null 2>&1; then
  # shellcheck source=bin/fm-backend.sh
  . "$_FM_RR_LIB_DIR/fm-backend.sh"
fi

FM_RR_SCHEMA=fm-review-request.v1
FM_RR_ADMIT_WAIT=${FM_REVIEW_REQUEST_ADMIT_WAIT:-20}
case "$FM_RR_ADMIT_WAIT" in ''|*[!0-9]*) FM_RR_ADMIT_WAIT=20 ;; esac
FM_RR_CAPACITY_MAX_AGE=${FM_REVIEW_TURN_MAX_WAIT_AGE:-86400}

fm_rr_dir() { printf '%s/review-requests\n' "$1"; }  # <state>

fm_rr_token_valid() {  # <value>
  case "${1-}" in ''|*[!A-Za-z0-9._/:@-]*) return 1 ;; esac
}

fm_rr_key() {  # <repo> <number> <head> <review>
  printf '%s\0%s\0%s\0%s' "$1" "$2" "$3" "$4" | fm_pr_sha256 /dev/stdin | cut -c1-16
}

fm_rr_key_valid() { printf '%s' "${1-}" | grep -Eq '^[a-f0-9]{16}$'; }

fm_rr_now() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_REVIEW_REQUEST_NOW:-}" ]; then
    printf '%s\n' "$FM_REVIEW_REQUEST_NOW"
  else
    date +%s
  fi
}

# Parse config/review-route. Sets FM_RR_DELIVER (on|off), FM_RR_ROUTES (one
# normalized "requester reviewer repo review guard login" line per route) and,
# on failure, FM_RR_ROUTE_ERROR. Returns 1 when the file is absent, 2 refused.
fm_rr_route_parse() {  # <config-file>
  local file=$1 line n=0 deliver_seen=0 tok k v requester reviewer repo review guard login
  FM_RR_DELIVER=off
  FM_RR_ROUTES=
  FM_RR_ROUTE_ERROR=
  [ -e "$file" ] || [ -L "$file" ] || return 1
  if [ ! -f "$file" ] || [ -L "$file" ] || [ ! -r "$file" ]; then
    FM_RR_ROUTE_ERROR="$file is not a readable regular file"
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case "$line" in '#'*) continue ;; esac
    # shellcheck disable=SC2086 # split the line into its tokens on purpose
    set -- $line
    [ "$#" -gt 0 ] || continue
    case "$1" in
      deliver)
        if [ "$#" -ne 2 ] || [ "$deliver_seen" = 1 ] || { [ "$2" != on ] && [ "$2" != off ]; }; then
          FM_RR_ROUTE_ERROR="line $n: expected one 'deliver on' or 'deliver off'"
          return 2
        fi
        deliver_seen=1
        FM_RR_DELIVER=$2
        ;;
      route)
        shift
        requester='' reviewer='' repo='' review='' guard='' login=''
        for tok in "$@"; do
          k=${tok%%=*}
          v=${tok#*=}
          if [ "$k" = "$tok" ] || ! fm_rr_token_valid "$v"; then
            FM_RR_ROUTE_ERROR="line $n: '$tok' is not a field=value token"
            return 2
          fi
          case "$k" in
            requester) requester=$v ;;
            reviewer) reviewer=$v ;;
            repo) repo=$v ;;
            review) review=$v ;;
            guard) guard=$v ;;
            login) login=$v ;;
            *) FM_RR_ROUTE_ERROR="line $n: unknown field '$k'"; return 2 ;;
          esac
        done
        if [ -z "$requester" ] || [ -z "$reviewer" ] || [ -z "$repo" ] || [ -z "$review" ] \
          || [ -z "$guard" ] || [ -z "$login" ]; then
          FM_RR_ROUTE_ERROR="line $n: a route needs requester, reviewer, repo, review, guard and login"
          return 2
        fi
        case "$requester$reviewer" in *[!A-Za-z0-9._-]*) FM_RR_ROUTE_ERROR="line $n: invalid mate id"; return 2 ;; esac
        [ "$requester" != "$reviewer" ] || { FM_RR_ROUTE_ERROR="line $n: requester and reviewer are the same mate"; return 2; }
        [ "$review" != "$guard" ] || { FM_RR_ROUTE_ERROR="line $n: the review mark and the guard must differ"; return 2; }
        printf '%s' "$repo" | grep -Eq '^[a-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' \
          || { FM_RR_ROUTE_ERROR="line $n: repo must be <host>/<owner>/<repo>"; return 2; }
        if printf '%s' "$FM_RR_ROUTES" | awk -v r="$repo" '$3 == r { f = 1 } END { exit !f }'; then
          FM_RR_ROUTE_ERROR="line $n: a second route for $repo; each repository has at most one route"
          return 2
        fi
        FM_RR_ROUTES="$FM_RR_ROUTES$requester $reviewer $repo $review $guard $login"$'\n'
        ;;
      *)
        FM_RR_ROUTE_ERROR="line $n: unknown line"
        return 2
        ;;
    esac
  done < "$file"
}

# The route a request was made for, as one normalized route line. A record
# with no route field (written before it was saved) reads from its own fields.
fm_rr_route_of() {  # <record>
  local r
  r=$(fm_rr_f "$1" route)
  [ -n "$r" ] || r="$(fm_rr_f "$1" requester) $(fm_rr_f "$1" reviewer) $(fm_rr_f "$1" repo) $(fm_rr_f "$1" review) $(fm_rr_f "$1" guard) $(fm_rr_f "$1" login)"
  printf '%s\n' "$r"
}

# 0 when the current route configuration (main's config/review-route) still names the route <record>
# was made for. Otherwise sets FM_RR_ROUTE_REASON (the configuration was
# removed or refused, the repository has no route, or its route changed) and
# returns 1. The file is read afresh on every call.
fm_rr_route_check() {  # <config-file> <record>
  local file=$1 rec=$2 rc=0 saved repo cur
  FM_RR_ROUTE_REASON=''
  saved=$(fm_rr_route_of "$rec")
  repo=$(fm_rr_f "$rec" repo)
  fm_rr_route_parse "$file" || rc=$?
  case "$rc" in
    0) ;;
    1) FM_RR_ROUTE_REASON="the review route configuration was removed"; return 1 ;;
    *) FM_RR_ROUTE_REASON="the review route configuration is refused ($FM_RR_ROUTE_ERROR)"; return 1 ;;
  esac
  cur=$(printf '%s' "$FM_RR_ROUTES" | awk -v r="$repo" '$3 == r')
  if [ -z "$cur" ]; then
    FM_RR_ROUTE_REASON="the configuration no longer routes $repo"
    return 1
  fi
  if [ "$cur" != "$saved" ]; then
    FM_RR_ROUTE_REASON="the route for $repo changed from ($saved) to ($cur)"
    return 1
  fi
}

# One field of a record, or nonzero when the record or field is absent.
fm_rr_get() {  # <record> <field>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2); found = 1 } END { if (!found) exit 1; print v }' "$1"
}

fm_rr_f() { fm_rr_get "$1" "$2" 2>/dev/null || true; }  # <record> <field>: value or empty

# Write <record> with the given field=value pairs set, keeping every other
# field (known or not) as it was. Values are made single-line. The caller holds
# the key's lock. The rename is the commit: a reader sees the old record or the
# new one, never a mix.
fm_rr_set() {  # <record> <field=value>...
  local rec=$1 tmp kv
  shift
  tmp=$(mktemp "${rec%/*}/.rr-write.XXXXXX") || return 1
  {
    if [ -f "$rec" ] && [ ! -L "$rec" ]; then
      cat "$rec"
    else
      printf 'schema=%s\n' "$FM_RR_SCHEMA"
    fi
    for kv in "$@"; do
      printf '%s\n' "$(printf '%s' "$kv" | tr '\n\r' '  ')"
    done
  } | awk '
    { i = index($0, "="); if (i == 0) next; k = substr($0, 1, i - 1)
      if (!(k in val)) order[++n] = k; val[k] = substr($0, i + 1) }
    END { for (j = 1; j <= n; j++) print order[j] "=" val[order[j]] }' > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$rec" || { rm -f -- "$tmp"; return 1; }
}

fm_rr_log() {  # <record> <phase> <detail>
  printf '%s\t%s\t%s\n' "$(fm_rr_now)" "$2" "$(printf '%s' "$3" | tr '\t\n\r' '   ')" >> "$1.log"
}

fm_rr_lock() {  # <state> <key>: try once; nonzero when another pass holds it
  fm_lock_try_acquire "$(fm_rr_dir "$1")/.$2.lock"
}

fm_rr_unlock() {  # <state> <key>
  fm_lock_release "$(fm_rr_dir "$1")/.$2.lock"
}

fm_rr_meta() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }  # <meta> <field>

# The ready report's pull request URL from the typed status lines, ignoring
# working updates: a worker's later progress note never hides that it reported
# the pull request ready. Every other later state (blocked, failed, a wait that
# names another pull request) still does.
fm_rr_ready_url() {  # <status-file>
  local tmp rc=0
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-rr-status.XXXXXX") || return 1
  awk '{ w = $0; sub(/[ :].*/, "", w); if (w != "working") print }' "$1" > "$tmp" || rc=1
  [ "$rc" -ne 0 ] || fm_dod_reported_pr_url "$tmp" || rc=1
  rm -f -- "$tmp"
  return "$rc"
}

# The at= epoch of the newest done: line naming <url>, or nonzero.
fm_rr_ready_at() {  # <status-file> <url>
  local line
  line=$(grep -E '^done( |:)' "$1" 2>/dev/null | grep -F -- "$2" | tail -1) || return 1
  [ -n "$line" ] || return 1
  status_line_at_epoch "$line"
}

# 0 when the task is held on its backlog (state/holds.json, any hold but the
# display-only limits entry); 1 when not; 2 when the record cannot be read.
fm_rr_held() {  # <state> <task>
  local f="$1/holds.json" n
  [ -e "$f" ] || return 1
  n=$(jq -r --arg t "$2" '[ .holds[] | select(.item == $t and (.hold_kind // "") != "limits") ] | length' "$f" 2>/dev/null) || return 2
  case "$n" in ''|*[!0-9]*) return 2 ;; 0) return 1 ;; esac
  return 0
}

# The newest review mark from <login> in the forge's own order (GitHub lists a
# commit's statuses newest first; two statuses with one timestamp keep that
# order), chosen by its identity (context and creator) and never by its
# state. Prints "<state> US <id> US <target-url>" (US the 0x1f separator, so
# an empty field keeps its place) from that one status, with
# empty fields for what it lacks, or fails on an unreadable payload.
fm_rr_mark_from() {  # <statuses-json-pages> <context> <login>
  printf '%s' "$1" | jq -sr --arg c "$2" --arg l "$3" '
    [ .[] | if type == "array" then .[] else error("bad") end
      | select(.context == $c and (.creator.login // "") == $l) ]
    | first
    | [ (.state // "none"), ((.id // "") | tostring), (.target_url // "") ] | join("\u001f")' 2>/dev/null
}

# The readiness check. Sets:
#   FM_RR_READY     ready | not-ready | not-required | missing | marked | elsewhere
#   FM_RR_REASON    why, in plain words (empty when ready)
#   FM_RR_PR_URL FM_RR_PR_NUMBER FM_RR_HEAD FM_RR_READY_AT
#   FM_RR_MARK      the newest review mark from the login on the head:
#                   success | failure | error | pending | none (empty unread)
#   FM_RR_MARK_URL  that mark's target URL, when it has one
#   FM_RR_MARK_ID   that mark's forge id, when it has one
#   FM_RR_GUARD     the guard's state on the head: green | pending | red | absent
# elsewhere means the task is not a candidate for this route at all (another
# repository, no pull request, not a ship) and is skipped quietly. not-required
# means no review is owed: the base branch does not require the guard, or the
# guard passed on the head. When the guard or the required checks cannot be
# read the need is unknown (missing): an open request stays open. missing means a fact this check needs could
# not be read or proven; nothing is requested or withdrawn on it. Returns 0
# only when ready.
fm_rr_ready() {  # <requester-state> <task> <repo> <review> <guard> <login>
  local state=$1 task=$2 repo=$3 review=$4 guard=$5 login=$6
  local meta kind url head branch json fields st draft live base ref statuses mark reds missing held_rc=0
  FM_RR_READY=elsewhere FM_RR_REASON='' FM_RR_PR_URL='' FM_RR_PR_NUMBER='' FM_RR_HEAD='' FM_RR_READY_AT=''
  FM_RR_MARK='' FM_RR_MARK_URL='' FM_RR_MARK_ID='' FM_RR_GUARD=''
  meta="$state/$task.meta"
  fm_pr_task_id_valid "$task" && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  kind=$(fm_rr_meta "$meta" kind)
  case "$kind" in ''|ship) ;; *) return 1 ;; esac
  url=$(fm_rr_meta "$meta" pr)
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = github ] \
    && [ "$FM_PR_HOST/$FM_PR_PATH" = "$repo" ] || return 1
  FM_RR_PR_URL=$FM_PR_URL
  FM_RR_PR_NUMBER=$FM_PR_NUMBER
  PR_OWNER=$FM_PR_OWNER
  PR_REPO=$FM_PR_REPO
  if [ "$(fm_rr_ready_url "$state/$task.status" 2>/dev/null)" != "$url" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the task has not reported this pull request ready since its last stop or wait"
    return 1
  fi
  FM_RR_READY_AT=$(fm_rr_ready_at "$state/$task.status" "$url") || FM_RR_READY_AT=
  fm_rr_held "$state" "$task" || held_rc=$?
  case "$held_rc" in
    0) FM_RR_READY=not-ready FM_RR_REASON="the task is held on its backlog"; return 1 ;;
    2) FM_RR_READY=missing FM_RR_REASON="the task's backlog holds could not be read"; return 1 ;;
  esac
  head=$(fm_rr_meta "$meta" pr_head)
  if ! fm_pr_head_valid "$head"; then
    FM_RR_READY=missing FM_RR_REASON="the task record has no full head commit (pr_head)"
    return 1
  fi
  FM_RR_HEAD=$head
  branch=$(fm_rr_meta "$meta" branch)
  if [ -z "$branch" ]; then
    FM_RR_READY=missing FM_RR_REASON="the task record names no branch, so its ownership of the pull request cannot be proven"
    return 1
  fi
  fm_pr_github_host_export "$FM_PR_HOST"
  if ! json=$(gh pr view "$url" --json state,isDraft,headRefOid,headRefName,baseRefName,statusCheckRollup 2>/dev/null) \
    || ! fields=$(printf '%s' "$json" | jq -er '[.state, (.isDraft | tostring), .headRefOid, .baseRefName, .headRefName] | map(tostring) | join(" ")' 2>/dev/null); then
    FM_RR_READY=missing FM_RR_REASON="the pull request could not be read from the forge"
    return 1
  fi
  read -r st draft live base ref <<EOF_FIELDS
$fields
EOF_FIELDS
  FM_RR_GUARD=$(printf '%s' "$json" | jq -r --arg g "$guard" '
    if (.statusCheckRollup | type) != "array" then error("no checks") else . end
    | [ .statusCheckRollup[] | select((.name // .context) == $g) ] | first
    | if . == null then "absent"
      elif .__typename == "CheckRun" then
        (if .status != "COMPLETED" then "pending"
         elif (.conclusion == "SUCCESS" or .conclusion == "NEUTRAL" or .conclusion == "SKIPPED") then "green"
         else "red" end)
      else (if .state == "SUCCESS" then "green" elif (.state == "PENDING" or .state == "EXPECTED") then "pending" else "red" end) end' 2>/dev/null) || FM_RR_GUARD=
  if [ "$st" != OPEN ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the pull request is $(printf '%s' "$st" | tr '[:upper:]' '[:lower:]')"
    return 1
  fi
  if [ "$draft" != false ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the pull request is a draft"
    return 1
  fi
  if [ "$ref" != "$branch" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the pull request's branch is $ref, not the task's branch $branch"
    return 1
  fi
  if [ "$live" != "$head" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the pull request head is $live, not the recorded head"
    return 1
  fi
  if ! github_read_required_contexts "$base"; then
    FM_RR_READY=missing FM_RR_REASON="the required checks on $base could not be read"
    return 1
  fi
  if ! printf '%s' "$FM_PR_GITHUB_REQUIRED" | jq -e --arg c "$guard" 'any(.[]; .context == $c)' >/dev/null 2>&1; then
    FM_RR_READY=not-required FM_RR_REASON="$guard is not a required check on $base, so no review is required"
    return 1
  fi
  if ! statuses=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/commits/$head/statuses" 2>/dev/null) \
    || ! mark=$(fm_rr_mark_from "$statuses" "$review" "$login"); then
    FM_RR_READY=missing FM_RR_REASON="the commit statuses on the head could not be read"
    return 1
  fi
  IFS=$'\037' read -r mark FM_RR_MARK_ID FM_RR_MARK_URL <<EOF_MARK
$mark
EOF_MARK
  case "$mark" in success|failure|error|pending) ;; *) mark=none ;; esac
  FM_RR_MARK=$mark
  if [ "$mark" = success ]; then
    FM_RR_READY=marked FM_RR_REASON="$review from $login is already a success on this head"
    return 1
  fi
  # A review is owed while the required guard has not passed on this head
  # and no current mark is there. Why the guard has not passed is never read:
  # pending, failed, errored, cancelled or no run at all are all not passed.
  # Only a guard pass (or a current mark, above) ends the need; an unreadable
  # guard leaves it unknown.
  case "$FM_RR_GUARD" in
    '') FM_RR_READY=missing FM_RR_REASON="the $guard check could not be read"; return 1 ;;
    green) FM_RR_READY=not-required FM_RR_REASON="the required $guard check already passed on this head without the review mark, so no review is asked"; return 1 ;;
  esac
  if ! reds=$(github_checks_not_green "$json"); then
    FM_RR_READY=missing FM_RR_REASON="the pull request's checks could not be read"
    return 1
  fi
  if ! github_read_required_producers "$head" \
    || ! missing=$(github_required_checks_missing "$json" "$FM_PR_GITHUB_REQUIRED" "$FM_PR_GITHUB_PRODUCERS"); then
    FM_RR_READY=missing FM_RR_REASON="the required checks' producers could not be read"
    return 1
  fi
  reds=$(printf '%s\n%s\n' "$reds" "$missing" | grep -vFx -e "$review" -e "$guard" -e '' | sort -u | paste -sd, - | sed 's/,/, /g')
  if [ -n "$reds" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="checks not yet green: $reds"
    return 1
  fi
  FM_RR_READY=ready
  return 0
}

# The main home a reviewing mate's home reports to, from its local parent
# binding, or nonzero.
fm_rr_parent_home() {  # <home>
  fm_secondmate_parent_record_parse "$1/.fm-secondmate-parent" || return 1
  [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || return 1
  printf '%s\n' "$FM_SECONDMATE_PARENT_HOME"
}

# The local home of a mate registered in <main>, or nonzero (remote or unregistered).
fm_rr_mate_home() {  # <main> <mate-id>
  secondmate_registry_line_for_id "$1/data/secondmates.md" "$2" || return 1
  [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] || return 1
  printf '%s\n' "$SECONDMATE_REGISTRY_HOME"
}

fm_rr_physical() { (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P); }

# The claim on <key> in a reviewing home. Sets FM_RR_CLAIM (none | complete |
# incomplete), FM_RR_CLAIM_TASK and FM_RR_CLAIM_OCC (1 when unrecorded).
fm_rr_claim_read() {  # <home> <key>
  local dir="$1/state/review-claims/$2" occ
  FM_RR_CLAIM=none FM_RR_CLAIM_TASK='' FM_RR_CLAIM_OCC=''
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  FM_RR_CLAIM_TASK=$(fm_rr_get "$dir/claim" task 2>/dev/null) || FM_RR_CLAIM_TASK=
  if [ -z "$FM_RR_CLAIM_TASK" ] || ! fm_pr_task_id_valid "$FM_RR_CLAIM_TASK"; then
    FM_RR_CLAIM=incomplete FM_RR_CLAIM_TASK=''
    return 0
  fi
  occ=$(fm_rr_f "$dir/claim" occurrence)
  case "$occ" in ''|*[!0-9]*) occ=1 ;; esac
  FM_RR_CLAIM=complete FM_RR_CLAIM_OCC=$occ
}

# What became of one launch receipt: none | launching | live | ended |
# superseded. Only a job's newest receipt can be read from its current record;
# an older one is superseded, and counts as a start only where scan saw it
# start (the request's launched field).
fm_rr_launch_state() {  # <home> <receipt>
  local home=$1 r=$2 job pid meta backend target cmd newest
  job=$(fm_rr_f "$r" job)
  pid=$(fm_rr_f "$r" pid)
  newest=$(fm_rr_newest_receipt "$home" "$job")
  [ "$newest" = "$r" ] || { printf 'superseded\n'; return 0; }
  meta="$home/state/$job.meta"
  if fm_pr_task_id_valid "$job" && [ -f "$meta" ] && [ ! -L "$meta" ]; then
    fm_backend_of_meta_to backend "$meta"
    fm_backend_target_of_meta_to target "$meta" || target=
    if [ -n "$target" ] && fm_backend_target_exists "$backend" "$target" "fm-$job" >/dev/null 2>&1; then
      printf 'live\n'
    else
      printf 'ended\n'
    fi
    return 0
  fi
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null; then
        cmd=$(ps -o command= -p "$pid" 2>/dev/null) || cmd=
        case "$cmd" in *fm-spawn*) printf 'launching\n'; return 0 ;; esac
      fi
      ;;
  esac
  printf 'none\n'
}

# A job's newest launch receipt, by admission time and then name.
fm_rr_newest_receipt() {  # <home> <job>
  local r at best='' best_at=-1
  for r in "$1/state/review-launches/$2".*; do
    [ -f "$r" ] && [ ! -L "$r" ] || continue
    at=$(fm_rr_f "$r" admitted_at)
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    if [ "$at" -gt "$best_at" ] || { [ "$at" -eq "$best_at" ] && [[ "$r" > "$best" ]]; }; then
      best=$r best_at=$at
    fi
  done
  printf '%s\n' "$best"
}

# Every launch receipt for <url> at <head>, one "<path> <job> <state>" per line.
fm_rr_receipts_for() {  # <home> <url> <head>
  local r
  for r in "$1/state/review-launches"/*; do
    [ -f "$r" ] && [ ! -L "$r" ] || continue
    [ "$(fm_rr_f "$r" pr_url)" = "$2" ] && [ "$(fm_rr_f "$r" head)" = "$3" ] || continue
    printf '%s %s %s\n' "$r" "$(fm_rr_f "$r" job)" "$(fm_rr_launch_state "$1" "$r")"
  done
}

# 0 when <job> has a launch receipt for <url> at a head other than <head>.
fm_rr_receipt_other_head() {  # <home> <job> <url> <head>
  local r
  for r in "$1/state/review-launches/$2".*; do
    [ -f "$r" ] || continue
    [ "$(fm_rr_f "$r" pr_url)" = "$3" ] && [ "$(fm_rr_f "$r" head)" != "$4" ] && return 0
  done
  return 1
}

# Derive who reviews a request, from the reviewing home's own records. This is
# the one derivation both admission and scan use. Sets:
#   FM_RR_REVIEWER_JOB     the job, or empty
#   FM_RR_REVIEWER_HOW     claim | adopted | none
#   FM_RR_REVIEWER_LAUNCH  none | launching | live | ended, or empty with no receipt
#   FM_RR_AMBIGUOUS        candidate jobs, space-separated, when none can be proven
#   FM_RR_CLAIM_STATE      none | complete | incomplete | stale
#   FM_RR_EXTRA_STARTS     other jobs launching or live for the same head
#   FM_RR_STARTED          receipt names for this head whose job had a record
# A claim from an earlier occurrence is stale unless its job is still
# launching or live. With no claim, the one job whose receipt for this exact
# head is launching or live, or ended after <opened-at>, is the adopted
# reviewer; a released receipt (repair) never is. A job with a live endpoint
# reviewing the pull request with no receipt for any head (started before
# admission covered it) cannot be proven and is ambiguous.
fm_rr_reviewer_for() {  # <home> <url> <head> <key> <occurrence> [<opened-at>]
  local home=$1 url=$2 head=$3 key=$4 occ=$5 opened=${6:-0} path job st jobs=' ' states=' ' cur meta best='' cand='' at
  local backend target
  FM_RR_REVIEWER_JOB='' FM_RR_REVIEWER_HOW=none FM_RR_REVIEWER_LAUNCH='' FM_RR_AMBIGUOUS=''
  FM_RR_EXTRA_STARTS='' FM_RR_STARTED=''
  case "$occ" in ''|*[!0-9]*) occ=1 ;; esac
  case "$opened" in ''|*[!0-9]*) opened=0 ;; esac
  fm_rr_claim_read "$home" "$key"
  FM_RR_CLAIM_STATE=$FM_RR_CLAIM
  # states holds " job=state " with each job's strongest state
  # (live, launching, ended, none; superseded reads as none); only adoptable
# receipts become candidates.
  while read -r path job st; do
    [ -n "$path" ] || continue
    case "$st" in live|ended) FM_RR_STARTED="$FM_RR_STARTED${FM_RR_STARTED:+ }${path##*/}" ;; esac
    case "$jobs" in *" $job "*) ;; *) jobs="$jobs$job " ;; esac
    cur=$(_fm_rr_state_of "$states" "$job")
    states=$(_fm_rr_state_put "$states" "$job" "$(_fm_rr_stronger "$cur" "$st")")
    if [ "$(fm_rr_f "$path" released)" != 1 ]; then
      at=$(fm_rr_f "$path" admitted_at)
      case "$at" in ''|*[!0-9]*) at=0 ;; esac
      case "$st" in
        live|launching) cand=$(_fm_rr_word_add "$cand" "$job") ;;
        ended) [ "$at" -lt "$opened" ] || cand=$(_fm_rr_word_add "$cand" "$job") ;;
      esac
    fi
  done <<EOF_RECEIPTS
$(fm_rr_receipts_for "$home" "$url" "$head")
EOF_RECEIPTS
  if [ "$FM_RR_CLAIM" = complete ] && [ "$FM_RR_CLAIM_OCC" -lt "$occ" ]; then
    case "$(_fm_rr_state_of "$states" "$FM_RR_CLAIM_TASK")" in
      live|launching) ;;
      *) FM_RR_CLAIM_STATE=stale ;;
    esac
  fi
  if [ "$FM_RR_CLAIM_STATE" = complete ]; then
    FM_RR_REVIEWER_JOB=$FM_RR_CLAIM_TASK FM_RR_REVIEWER_HOW=claim
    FM_RR_REVIEWER_LAUNCH=$(_fm_rr_state_of "$states" "$FM_RR_CLAIM_TASK")
  elif [ "$FM_RR_CLAIM_STATE" = incomplete ]; then
    FM_RR_REVIEWER_HOW=claim
  else
    case "$cand" in
      '') ;;
      *' '*) FM_RR_AMBIGUOUS=$cand ;;
      *) FM_RR_REVIEWER_JOB=$cand FM_RR_REVIEWER_HOW=adopted FM_RR_REVIEWER_LAUNCH=$(_fm_rr_state_of "$states" "$cand") ;;
    esac
  fi
  for job in $jobs; do
    [ "$job" != "$FM_RR_REVIEWER_JOB" ] || continue
    case "$(_fm_rr_state_of "$states" "$job")" in
      live|launching) FM_RR_EXTRA_STARTS=$(_fm_rr_word_add "$FM_RR_EXTRA_STARTS" "$job") ;;
    esac
  done
  [ "$FM_RR_REVIEWER_HOW" = none ] && [ -z "$FM_RR_AMBIGUOUS" ] || return 0
  # Live jobs reviewing this pull request with no receipt at all cannot be proven.
  for meta in "$home/state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    case "$(fm_rr_meta "$meta" kind)" in secondmate|scout) continue ;; esac
    [ "$(fm_rr_meta "$meta" review_of)" = "$url" ] || continue
    job=${meta##*/}
    job=${job%.meta}
    case "$jobs" in *" $job "*) continue ;; esac
    fm_rr_receipt_other_head "$home" "$job" "$url" "$head" && continue
    fm_backend_of_meta_to backend "$meta"
    fm_backend_target_of_meta_to target "$meta" || target=
    if [ -z "$target" ] || ! fm_backend_target_exists "$backend" "$target" "fm-$job" >/dev/null 2>&1; then
      continue
    fi
    best=$(_fm_rr_word_add "$best" "$job")
  done
  [ -z "$best" ] || FM_RR_AMBIGUOUS=$best
}

_fm_rr_word_add() {  # <words> <word>: the words with <word> once
  case " $1 " in *" $2 "*) printf '%s\n' "$1" ;; *) printf '%s\n' "$1${1:+ }$2" ;; esac
}

_fm_rr_state_of() {  # <states> <job>
  local rest=${1#* "$2"=}
  [ "$rest" != "$1" ] || { printf '\n'; return 0; }
  printf '%s\n' "${rest%% *}"
}

_fm_rr_state_put() {  # <states> <job> <state>
  local cur
  cur=$(_fm_rr_state_of "$1" "$2")
  if [ -n "$cur" ]; then
    printf '%s\n' "${1/ $2=$cur / $2=$3 }"
  else
    printf '%s\n' "$1$2=$3 "
  fi
}

_fm_rr_stronger() {  # <state> <state>: live, launching, ended, none in that order
  case "$1:$2" in
    live:*|*:live) printf 'live\n' ;;
    launching:*|*:launching) printf 'launching\n' ;;
    ended:*|*:ended) printf 'ended\n' ;;
    *) printf 'none\n' ;;
  esac
}

# The recheck at claim, dispatch, start and result: main's current
# configuration still names the route the request was made for
# (fm_rr_route_check; FM_RR_RECHECK_ROUTE=1 when it does not), the requesting
# mate is local, and the readiness check passes now for the request's own
# head. Sets the fm_rr_ready globals and FM_RR_RECHECK_REASON.
fm_rr_recheck() {  # <main> <record>
  local main=$1 rec=$2 requester reviewer repo review guard login rhome key
  FM_RR_RECHECK_REASON=''
  FM_RR_RECHECK_ROUTE=''
  FM_RR_READY=''
  if ! fm_rr_route_check "$main/config/review-route" "$rec"; then
    FM_RR_RECHECK_ROUTE=1
    FM_RR_RECHECK_REASON="route changed: $FM_RR_ROUTE_REASON; nothing starts on the old route"
    return 1
  fi
  read -r requester reviewer repo review guard login <<EOF_ROUTE
$(fm_rr_route_of "$rec")
EOF_ROUTE
  rhome=$(fm_rr_mate_home "$main" "$requester") || { FM_RR_RECHECK_REASON="main does not record $requester as a local mate"; return 1; }
  fm_rr_ready "$rhome/state" "$(fm_rr_f "$rec" requester_task)" "$repo" "$review" "$guard" "$login" || true
  case "$FM_RR_READY" in
    ready) ;;
    marked) FM_RR_RECHECK_REASON="the review is already marked on its head"; return 1 ;;
    *) FM_RR_RECHECK_REASON=${FM_RR_REASON:-the requesting task is no longer a candidate}; return 1 ;;
  esac
  key=$(fm_rr_key "$repo" "$FM_RR_PR_NUMBER" "$FM_RR_HEAD" "$review")
  [ "$key" = "${rec##*/}" ] || { FM_RR_RECHECK_REASON="the pull request is now at $FM_RR_HEAD, not the request's head"; return 1; }
}

# Publish a claim whole: written in a fresh directory renamed into place. An
# existing claim directory is moved aside first, never deleted. The caller
# holds the admission lock.
fm_rr_claim_publish() {  # <home> <key> <job> <record> <via>
  local home=$1 key=$2 job=$3 rec=$4 via=$5 dir tmp occ
  dir="$home/state/review-claims/$key"
  mkdir -p "$home/state/review-claims" || return 1
  occ=$(fm_rr_f "$rec" occurrence)
  case "$occ" in ''|*[!0-9]*) occ=1 ;; esac
  tmp=$(mktemp -d "$home/state/review-claims/.new.XXXXXX") || return 1
  printf 'key=%s\ntask=%s\nclaimed_at=%s\npr_url=%s\nhead=%s\nreview=%s\noccurrence=%s\nvia=%s\n' \
    "$key" "$job" "$(fm_rr_now)" "$(fm_rr_f "$rec" pr_url)" "$(fm_rr_f "$rec" head)" "$(fm_rr_f "$rec" review)" \
    "$occ" "$via" > "$tmp/claim" || { rm -rf -- "$tmp"; return 1; }
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    mv -- "$dir" "$home/state/review-claims/.replaced-$key-$(fm_rr_now)-$$" || { rm -rf -- "$tmp"; return 1; }
  fi
  mv -- "$tmp" "$dir" || { rm -rf -- "$tmp"; return 1; }
}

fm_rr_receipt_write() {  # <home> <job> <url> <head> <key>
  local dir="$1/state/review-launches" now tmp
  mkdir -p "$dir" || return 1
  now=$(fm_rr_now)
  tmp=$(mktemp "$dir/.new.XXXXXX") || return 1
  if ! printf 'job=%s\npr_url=%s\nhead=%s\nkey=%s\nadmitted_at=%s\npid=%s\n' "$2" "$3" "$4" "$5" "$now" "$$" > "$tmp" \
    || ! mv -f -- "$tmp" "$dir/$2.$now.$$"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# The claims in <home> for <url>, by their own record and never by route: one
# "<key> <task> <head>" line each, with task and head empty for an incomplete
# claim. A released or replaced claim is moved aside and is not listed.
fm_rr_claims_for_url() {  # <home> <url>
  local d c
  for d in "$1/state/review-claims"/*; do
    fm_rr_key_valid "${d##*/}" || continue
    [ -d "$d" ] || [ -L "$d" ] || continue
    c="$d/claim"
    if [ ! -f "$c" ] || [ -L "$c" ]; then
      printf '%s  \n' "${d##*/}"
      continue
    fi
    [ "$(fm_rr_f "$c" pr_url)" = "$2" ] || continue
    printf '%s %s %s\n' "${d##*/}" "$(fm_rr_f "$c" task)" "$(fm_rr_f "$c" head)"
  done
}

# 0 when no claim held by another job covers <url> at <live> (the pull
# request's head on the forge, or empty when it could not be read). Any claim
# for the pull request blocks a start whose head cannot be read, and an
# incomplete claim blocks every start. Sets FM_RR_CLAIM_BLOCK on refusal.
fm_rr_claims_allow() {  # <home> <job> <url> <live>
  local k t h
  FM_RR_CLAIM_BLOCK=''
  while read -r k t h; do
    [ -n "$k" ] || continue
    if [ -z "$t" ]; then
      FM_RR_CLAIM_BLOCK="the claim $k here is incomplete; run bin/fm-review-request.sh repair $k"
      return 1
    fi
    [ "$t" != "$2" ] || continue
    if [ -z "$4" ]; then
      FM_RR_CLAIM_BLOCK="$3 has a claim here ($k, by $t), and its head cannot be read from the forge now; no reviewer is started without that proof"
      return 1
    fi
    if [ "$h" = "$4" ]; then
      FM_RR_CLAIM_BLOCK="$3 at $4 is already claimed here by $t ($k); a second reviewer is not started"
      return 1
    fi
  done <<EOF_CLAIMS
$(fm_rr_claims_for_url "$1" "$3")
EOF_CLAIMS
}

fm_rr_admit_lock() {  # <home>
  mkdir -p "$1/state/review-claims" || return 1
  fm_lock_acquire_wait_max "$1/state/review-claims/.admit.lock" "$FM_RR_ADMIT_WAIT"
}

fm_rr_admit_unlock() { fm_lock_release "$1/state/review-claims/.admit.lock" || true; }  # <home>

# The admission decision for one claim or one reviewer start in a reviewing
# home, taken under that home's admission lock. Prints the refusal and returns
# 1 when the start or claim must not happen.
#   claim <key> [--resolve]   claim the request for <job>
#   spawn <key|-> <url|->     admit a new job naming a request, or reviewing <url>
fm_rr_admit() {  # <home> <job> claim|spawn ...
  local home=$1 job=$2 mode=$3 key='' url='' resolve='' main rec occ rc=0 routes line rq rv repo review guard login
  local rvhome json fields st draft live number k
  case "$mode" in
    claim) key=$4; resolve=${5:-} ;;
    spawn) key=${4:--}; url=${5:--}; [ "$key" != - ] || key=''; [ "$url" != - ] || url='' ;;
    *) echo "error: unknown admission mode $mode" >&2; return 1 ;;
  esac
  main=$(fm_rr_parent_home "$home" 2>/dev/null) || main=
  if [ -z "$main" ]; then
    [ "$mode" = spawn ] && [ -z "$key" ] && return 0
    echo "error: this home has no local parent home holding review requests" >&2
    return 1
  fi
  fm_rr_route_parse "$main/config/review-route" || rc=$?
  case "$rc:$mode" in
    0:*) ;;
    # With no route file the gate refuses no start and writes nothing.
    1:spawn) return 0 ;;
    1:*) echo "error: main has no review route, so it takes no claims" >&2; return 1 ;;
    *:claim) echo "error: main's review route configuration is refused ($FM_RR_ROUTE_ERROR), so it takes no claims" >&2; return 1 ;;
    *)
      if [ -n "$key" ]; then
        echo "error: main's review route configuration is refused ($FM_RR_ROUTE_ERROR), so review request $key starts nothing; a review by hand names only its pull request" >&2
        return 1
      fi
      ;;
  esac
  routes=$FM_RR_ROUTES
  if [ -n "$key" ]; then
    rec="$main/state/review-requests/$key"
    [ -f "$rec" ] && [ ! -L "$rec" ] || { echo "error: main has no review request $key" >&2; return 1; }
    [ "$(fm_rr_f "$rec" phase)" != withdrawn ] || {
      echo "error: review request $key is withdrawn ($(fm_rr_f "$rec" withdrawn_reason)); do not start its reviewer" >&2
      return 1
    }
    rvhome=$(fm_rr_mate_home "$main" "$(fm_rr_f "$rec" reviewer)") \
      && [ "$(fm_rr_physical "$rvhome")" = "$(fm_rr_physical "$home")" ] || {
      echo "error: review request $key is for $(fm_rr_f "$rec" reviewer), not this home" >&2
      return 1
    }
    # A keyed start reviews the request's own pull request: a Review of: that
    # names another one would use this claim to start an unadmitted reviewer.
    if [ -n "$url" ]; then
      if ! fm_pr_url_parse "$url" || [ "$FM_PR_URL" != "$(fm_rr_f "$rec" pr_url)" ]; then
        echo "error: the reviewer reviews $url, but review request $key is for $(fm_rr_f "$rec" pr_url); start it with the request's own pull request" >&2
        return 1
      fi
    fi
    occ=$(fm_rr_f "$rec" occurrence)
    fm_rr_admit_lock "$home" || { echo "error: the review admission lock is busy; try again" >&2; return 1; }
    if ! fm_rr_recheck "$main" "$rec"; then
      fm_rr_admit_unlock "$home"
      echo "error: review request $key cannot start now: $FM_RR_RECHECK_REASON" >&2
      return 1
    fi
    fm_rr_reviewer_for "$home" "$(fm_rr_f "$rec" pr_url)" "$(fm_rr_f "$rec" head)" "$key" "$occ" "$(fm_rr_f "$rec" opened_at)"
    fm_rr_admit_request "$home" "$job" "$mode" "$key" "$rec" "$resolve" || rc=$?
    fm_rr_admit_unlock "$home"
    return "$rc"
  fi
  # A start reviewing a pull request with no request line. Every claim here
  # for the pull request is found by its own record, never by route, and a
  # claim by another job on the live head refuses the start.
  [ -n "$url" ] && fm_pr_url_parse "$url" || return 0
  url=$FM_PR_URL
  line=''
  if [ "$rc" -eq 0 ]; then
    line=$(printf '%s' "$routes" | awk -v r="$FM_PR_HOST/$FM_PR_PATH" '$3 == r')
    if [ -n "$line" ]; then
      read -r rq rv repo review guard login <<EOF_LINE
$line
EOF_LINE
      rvhome=$(fm_rr_mate_home "$main" "$rv") && [ "$(fm_rr_physical "$rvhome")" = "$(fm_rr_physical "$home")" ] || line=''
    fi
  fi
  [ -n "$line" ] || [ -n "$(fm_rr_claims_for_url "$home" "$url")" ] || return 0
  number=$FM_PR_NUMBER
  fm_pr_github_host_export "$FM_PR_HOST"
  fm_rr_admit_lock "$home" || { echo "error: the review admission lock is busy; try again" >&2; return 1; }
  live=''
  if json=$(gh pr view "$url" --json state,isDraft,headRefOid 2>/dev/null) \
    && fields=$(printf '%s' "$json" | jq -er '[.state, (.isDraft | tostring), .headRefOid] | map(tostring) | join(" ")' 2>/dev/null); then
    read -r st draft live <<EOF_FIELDS
$fields
EOF_FIELDS
    fm_pr_head_valid "$live" || live=''
  fi
  if ! fm_rr_claims_allow "$home" "$job" "$url" "$live"; then
    fm_rr_admit_unlock "$home"
    echo "error: $FM_RR_CLAIM_BLOCK" >&2
    return 1
  fi
  if [ -z "$line" ]; then
    # Not a route this home reviews now (or the configuration is refused): an
    # ordinary review, recorded as a launch so later starts can see it.
    if ! fm_rr_receipt_write "$home" "$job" "$url" "$live" ''; then
      fm_rr_admit_unlock "$home"
      echo "error: could not record the reviewer's launch" >&2
      return 1
    fi
    fm_rr_admit_unlock "$home"
    return 0
  fi
  if [ -z "$live" ]; then
    for rec in "$main/state/review-requests"/*; do
      fm_rr_key_valid "${rec##*/}" && [ -f "$rec" ] || continue
      [ "$(fm_rr_f "$rec" pr_url)" = "$url" ] && [ "$(fm_rr_f "$rec" phase)" != withdrawn ] || continue
      fm_rr_admit_unlock "$home"
      echo "error: $url has open review request ${rec##*/}, and its head cannot be read from the forge now; no reviewer is started without that proof" >&2
      return 1
    done
    fm_rr_receipt_write "$home" "$job" "$url" '' '' || rc=1
    fm_rr_admit_unlock "$home"
    [ "$rc" -eq 0 ] || echo "error: could not record the reviewer's launch" >&2
    return "$rc"
  fi
  k=$(fm_rr_key "$repo" "$number" "$live" "$review")
  rec="$main/state/review-requests/$k"
  occ=$(fm_rr_f "$rec" occurrence)
  fm_rr_reviewer_for "$home" "$url" "$live" "$k" "$occ" "$(fm_rr_f "$rec" opened_at)"
  if [ -f "$rec" ] && [ "$(fm_rr_f "$rec" phase)" != withdrawn ]; then
    fm_rr_admit_request "$home" "$job" spawn-url "$k" "$rec" '' || rc=$?
  else
    # No open request for this head: an ordinary review, recorded as a launch
    # so a later request on this head adopts it instead of starting another.
    if [ -n "$FM_RR_REVIEWER_JOB" ] && [ "$FM_RR_REVIEWER_JOB" != "$job" ] \
      && { [ "$FM_RR_REVIEWER_HOW" = claim ] || [ "$FM_RR_REVIEWER_LAUNCH" = live ] || [ "$FM_RR_REVIEWER_LAUNCH" = launching ]; }; then
      echo "error: $url at $live is already reviewed by job $FM_RR_REVIEWER_JOB; a second reviewer is not started" >&2
      rc=1
    elif [ "$FM_RR_CLAIM_STATE" = incomplete ]; then
      echo "error: the claim for $url at $live is incomplete; run bin/fm-review-request.sh repair $k" >&2
      rc=1
    else
      fm_rr_receipt_write "$home" "$job" "$url" "$live" "$k" || { echo "error: could not record the reviewer's launch" >&2; rc=1; }
    fi
  fi
  fm_rr_admit_unlock "$home"
  return "$rc"
}

# The part of admission that concerns one open request, after the reviewer
# derivation. The caller holds the admission lock.
fm_rr_admit_request() {  # <home> <job> claim|spawn|spawn-url <key> <record> <resolve>
  local home=$1 job=$2 mode=$3 key=$4 rec=$5 resolve=$6 url head c
  url=$(fm_rr_f "$rec" pr_url)
  head=$(fm_rr_f "$rec" head)
  if [ "$FM_RR_CLAIM_STATE" = incomplete ]; then
    echo "error: the claim for review request $key is incomplete; run bin/fm-review-request.sh repair $key" >&2
    return 1
  fi
  if [ -n "$FM_RR_REVIEWER_JOB" ] && [ "$FM_RR_REVIEWER_JOB" != "$job" ]; then
    echo "error: review request $key is already $( [ "$FM_RR_REVIEWER_HOW" = claim ] && echo claimed || echo started ) by $FM_RR_REVIEWER_JOB; a second reviewer is not started" >&2
    return 1
  fi
  for c in $FM_RR_EXTRA_STARTS; do
    [ "$c" = "$job" ] && continue
    echo "error: job $c is already reviewing $url at $head; a second reviewer is not started" >&2
    return 1
  done
  case "$mode" in
    claim)
      if [ "$FM_RR_REVIEWER_JOB" = "$job" ]; then
        [ "$FM_RR_REVIEWER_HOW" = claim ] || fm_rr_claim_publish "$home" "$key" "$job" "$rec" adopted || return 1
        printf 'review request %s is already claimed by %s\n' "$key" "$job"
        return 0
      fi
      if [ -n "$FM_RR_AMBIGUOUS" ]; then
        if [ "$resolve" != --resolve ]; then
          echo "error: review request $key matches jobs already here ($FM_RR_AMBIGUOUS); claim the one that reviews this head with --resolve, and start no other" >&2
          return 1
        fi
        case " $FM_RR_AMBIGUOUS " in
          *" $job "*) ;;
          *) echo "error: $job is not one of the jobs that may be reviewing this head ($FM_RR_AMBIGUOUS)" >&2; return 1 ;;
        esac
        fm_rr_claim_publish "$home" "$key" "$job" "$rec" resolve || return 1
      else
        [ -z "$resolve" ] || { echo "error: review request $key has nothing to resolve; claim it without --resolve" >&2; return 1; }
        fm_rr_claim_publish "$home" "$key" "$job" "$rec" claim || return 1
      fi
      printf 'claimed review request %s for %s; start it with "Review request: %s" in its instructions\n' "$key" "$job" "$key"
      ;;
    spawn)
      if [ "$FM_RR_REVIEWER_JOB" != "$job" ] || [ "$FM_RR_REVIEWER_HOW" != claim ]; then
        echo "error: review request $key is not claimed by $job; run bin/fm-review-request.sh claim $key $job first" >&2
        return 1
      fi
      fm_rr_receipt_write "$home" "$job" "$url" "$head" "$key" || { echo "error: could not record the reviewer's launch" >&2; return 1; }
      ;;
    spawn-url)
      if [ -n "$FM_RR_AMBIGUOUS" ]; then
        echo "error: review request $key matches jobs already here ($FM_RR_AMBIGUOUS); the owner claims one with --resolve before any other reviewer starts" >&2
        return 1
      fi
      if ! fm_rr_recheck "$(fm_rr_parent_home "$home")" "$rec"; then
        case "$FM_RR_READY" in
          missing) echo "error: review request $key is open and cannot be rechecked now: $FM_RR_RECHECK_REASON" >&2; return 1 ;;
        esac
        # The request no longer holds: an ordinary review of the pull request.
        fm_rr_receipt_write "$home" "$job" "$url" "$head" "$key" || { echo "error: could not record the reviewer's launch" >&2; return 1; }
        return 0
      fi
      [ "$FM_RR_REVIEWER_JOB" = "$job" ] || fm_rr_claim_publish "$home" "$key" "$job" "$rec" spawn || return 1
      fm_rr_receipt_write "$home" "$job" "$url" "$head" "$key" || { echo "error: could not record the reviewer's launch" >&2; return 1; }
      ;;
  esac
}

# The check a new job's spawn runs. A brief line "Review request: <key>" must
# be the job's own claim, and a "Review of:" beside it must name that
# request's pull request; a "Review of:" naming a pull request (by URL, or by a
# task id whose record names it) on a route this home reviews is admitted by
# the same decision, which adopts an open, unclaimed request for that head as
# this job's claim or refuses a second reviewer. Nothing is checked or written
# when main has no route file.
fm_rr_spawn_gate() {  # <home> <job-id> <brief> <review-of> [<review-of-task>]
  local home=$1 id=$2 brief=$3 review_of=$4 review_task=${5:-} keys n url='' main
  keys=$(sed -n 's/^Review request: \([a-f0-9]\{16\}\)[[:space:]]*$/\1/p' "$brief" 2>/dev/null | sort -u)
  n=$(printf '%s' "$keys" | grep -c . || true)
  case "$review_of" in
    *://*) url=$review_of ;;
    '') ;;
    *) [ -z "$review_task" ] || url=$(fm_rr_meta "$home/state/$review_task.meta" pr) ;;
  esac
  [ "$n" -gt 0 ] || [ -n "$url" ] || return 0
  # With no route file in main (or no main), the gate refuses nothing. A
  # refused configuration still refuses a start that names a request.
  main=$(fm_rr_parent_home "$home" 2>/dev/null) || return 0
  [ -e "$main/config/review-route" ] || [ -L "$main/config/review-route" ] || return 0
  if [ "$n" -gt 1 ]; then
    echo "error: $brief names more than one review request; one reviewer reviews one request" >&2
    return 1
  fi
  fm_rr_admit "$home" "$id" spawn "${keys:--}" "${url:--}"
}
