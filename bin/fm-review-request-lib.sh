#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_RR_* fields are output globals for sourcing callers.
# fm-review-request-lib.sh - the durable review request a main home keeps when
# a requesting mate's pull request needs a review the reviewing mate runs.
#
# ONE owner of the review-request record format, the route configuration
# parse, the request key, and the readiness check. bin/fm-review-request.sh
# owns the commands that use them; docs/configuration.md "Review requests"
# owns the operator switch.
#
# Route configuration (main home, config/review-route; absent = feature off):
#   deliver on|off        at most once; absent means off. Off still records.
#   route requester=<mate-id> reviewer=<mate-id> repo=<host>/<owner>/<repo>
#         review=<status-context> guard=<check-name> login=<forge-login>
# Blank lines and lines starting with # are ignored. Every route field is one
# token of [A-Za-z0-9._/:@-]. Any other line makes the whole file invalid, so a
# typo never quietly delivers to the wrong mate.
#
# Request key: the first 16 hex characters of
#   sha256(<repo> NUL <pull-request-number> NUL <full-head-sha> NUL <review>)
# so one repository, pull request, exact commit and review kind is one request,
# and a replaced head is a new request.
#
# Record (state/review-requests/<key>, key=value lines, one value per line,
# written whole through a temporary file and a rename):
#   schema=fm-review-request.v1
#   key repo pr_url pr_number head review guard login requester requester_task
#   reviewer ready_at found_at persisted_at phase phase_at delivery_attempts
#   last_send_at delivered_at escalated_stall withdrawn_reason missing_proof
#   claim_task claimed_at adopted ambiguous picked_up_at capacity_at
#   reviewer_started_at verdict verdict_at verdict_ref guard_state stall
#   plus <name>_attempts and <name>_sent_at for each notice sent (see
#   bin/fm-review-request.sh).
# Times are Unix seconds. phase is one of requested, picked-up,
# waiting-capacity, reviewer-started, changes-needed, marked, withdrawn; scan
# derives it from facts on every pass and records it only for display, timing
# and notices, so a hand-edited phase is overwritten and proves nothing. A reader ignores fields it does not know, so later fields keep
# this version readable. state/review-requests/<key>.log takes one line per
# phase change: <epoch> TAB <phase> TAB <detail>.
#
# Readiness (fm_rr_ready) reads only durable facts, never prose: the
# requesting mate's task record (state/<task>.meta: a ship task with pr= and
# pr_head=), that task's ready report (fm_dod_reported_pr_url), and the forge:
# the pull request is open, not a draft, its head is the recorded head, the
# review context is required on its base branch, the review mark from the
# route's login is not already a success on that head, and every other check
# is settled green apart from the review context and the guard.
#
# Claim (reviewing mate's home, state/review-claims/<key>/): the directory is
# made with one atomic mkdir, so one task holds a key; its claim file holds
# key= task= claimed_at= pr_url= head= review=. Claims are never removed
# automatically. fm_rr_spawn_gate is the check bin/fm-spawn.sh runs on a new
# job's brief.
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

FM_RR_SCHEMA=fm-review-request.v1
FM_RR_FIELDS='key repo pr_url pr_number head review guard login requester requester_task reviewer ready_at found_at persisted_at phase phase_at delivery_attempts last_send_at delivered_at escalated_stall withdrawn_reason missing_proof'

fm_rr_dir() { printf '%s/review-requests\n' "$1"; }  # <state>

fm_rr_token_valid() {  # <value>
  case "${1-}" in ''|*[!A-Za-z0-9._/:@-]*) return 1 ;; esac
}

fm_rr_key() {  # <repo> <number> <head> <review>
  printf '%s\0%s\0%s\0%s' "$1" "$2" "$3" "$4" | fm_pr_sha256 /dev/stdin | cut -c1-16
}

fm_rr_key_valid() { printf '%s' "${1-}" | grep -Eq '^[a-f0-9]{16}$'; }

# Parse config/review-route. Sets FM_RR_DELIVER (on|off), FM_RR_ROUTES (one
# normalized "requester reviewer repo review guard login" line per route) and,
# on failure, FM_RR_ROUTE_ERROR. Returns 1 when the file is absent, 2 invalid.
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
    case "$line" in ''|'#'*) continue ;; esac
    # shellcheck disable=SC2086 # split the line into its tokens on purpose
    set -- $line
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
        printf '%s' "$repo" | grep -Eq '^[a-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' \
          || { FM_RR_ROUTE_ERROR="line $n: repo must be <host>/<owner>/<repo>"; return 2; }
        FM_RR_ROUTES="$FM_RR_ROUTES$requester $reviewer $repo $review $guard $login"$'\n'
        ;;
      *)
        FM_RR_ROUTE_ERROR="line $n: unknown line"
        return 2
        ;;
    esac
  done < "$file"
}

# One field of a record, or nonzero when the record or field is absent.
fm_rr_get() {  # <record> <field>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2); found = 1 } END { if (!found) exit 1; print v }' "$1"
}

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
  printf '%s\t%s\t%s\n' "$(date +%s)" "$2" "$(printf '%s' "$3" | tr '\t\n\r' '   ')" >> "$1.log"
}

fm_rr_lock() {  # <state> <key>: try once; nonzero when another pass holds it
  fm_lock_try_acquire "$(fm_rr_dir "$1")/.$2.lock"
}

fm_rr_unlock() {  # <state> <key>
  fm_lock_release "$(fm_rr_dir "$1")/.$2.lock"
}

# The at= epoch of the newest done: line naming <url>, or nonzero.
fm_rr_ready_at() {  # <status-file> <url>
  local line
  line=$(grep -E '^done( |:)' "$1" 2>/dev/null | grep -F -- "$2" | tail -1) || return 1
  [ -n "$line" ] || return 1
  status_line_at_epoch "$line"
}

# The readiness check. Sets:
#   FM_RR_READY     ready | not-ready | missing | marked | elsewhere
#   FM_RR_REASON    why, in plain words (empty when ready)
#   FM_RR_PR_URL FM_RR_PR_NUMBER FM_RR_HEAD FM_RR_READY_AT
#   FM_RR_MARK      the newest review mark from the login on the head:
#                   success | failure | error | pending | none (empty unread)
#   FM_RR_MARK_URL  that mark's target URL, when it has one
#   FM_RR_GUARD     the guard's state on the head: green | pending | red | absent
# elsewhere means the task is not a candidate for this route at all (another
# repository, no pull request, a secondmate or scout record) and is skipped
# quietly. missing means a fact this check needs could not be read or proven;
# nothing is requested or withdrawn on it. Returns 0 only when ready.
fm_rr_ready() {  # <requester-state> <task> <repo> <review> <guard> <login>
  local state=$1 task=$2 repo=$3 review=$4 guard=$5 login=$6
  local meta kind url head json fields st draft live base statuses mark reds missing
  FM_RR_READY=elsewhere FM_RR_REASON='' FM_RR_PR_URL='' FM_RR_PR_NUMBER='' FM_RR_HEAD='' FM_RR_READY_AT=''
  FM_RR_MARK='' FM_RR_MARK_URL='' FM_RR_GUARD=''
  meta="$state/$task.meta"
  fm_pr_task_id_valid "$task" && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  kind=$(sed -n 's/^kind=//p' "$meta" | tail -1)
  case "$kind" in secondmate|scout) return 1 ;; esac
  url=$(sed -n 's/^pr=//p' "$meta" | tail -1)
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = github ] \
    && [ "$FM_PR_HOST/$FM_PR_PATH" = "$repo" ] || return 1
  FM_RR_PR_URL=$FM_PR_URL
  FM_RR_PR_NUMBER=$FM_PR_NUMBER
  PR_OWNER=$FM_PR_OWNER
  PR_REPO=$FM_PR_REPO
  if [ "$(fm_dod_reported_pr_url "$state/$task.status" 2>/dev/null)" != "$url" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the task's newest status is not a ready report for this pull request"
    return 1
  fi
  FM_RR_READY_AT=$(fm_rr_ready_at "$state/$task.status" "$url") || FM_RR_READY_AT=
  head=$(sed -n 's/^pr_head=//p' "$meta" | tail -1)
  if ! fm_pr_head_valid "$head"; then
    FM_RR_READY=missing FM_RR_REASON="the task record has no full head commit (pr_head)"
    return 1
  fi
  FM_RR_HEAD=$head
  fm_pr_github_host_export "$FM_PR_HOST"
  if ! json=$(gh pr view "$url" --json state,isDraft,headRefOid,baseRefName,statusCheckRollup 2>/dev/null) \
    || ! fields=$(printf '%s' "$json" | jq -er '[.state, (.isDraft | tostring), .headRefOid, .baseRefName] | map(tostring) | join(" ")' 2>/dev/null); then
    FM_RR_READY=missing FM_RR_REASON="the pull request could not be read from the forge"
    return 1
  fi
  read -r st draft live base <<EOF_FIELDS
$fields
EOF_FIELDS
  FM_RR_GUARD=$(printf '%s' "$json" | jq -r --arg g "$guard" '
    [ .statusCheckRollup[]? | select((.name // .context) == $g) ] | last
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
  if [ "$live" != "$head" ]; then
    FM_RR_READY=not-ready FM_RR_REASON="the pull request head is $live, not the recorded head"
    return 1
  fi
  if ! github_read_required_contexts "$base"; then
    FM_RR_READY=missing FM_RR_REASON="the required checks on $base could not be read"
    return 1
  fi
  if ! printf '%s' "$FM_PR_GITHUB_REQUIRED" | jq -e --arg c "$review" 'any(.[]; .context == $c)' >/dev/null 2>&1; then
    FM_RR_READY=not-ready FM_RR_REASON="$review is not a required check on $base"
    return 1
  fi
  if ! statuses=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/commits/$head/statuses" 2>/dev/null) \
    || ! mark=$(printf '%s' "$statuses" | jq -sr --arg c "$review" --arg l "$login" '
        [ .[] | if type == "array" then .[] else error("bad") end
          | select(.context == $c and (.creator.login // "") == $l) ]
        | sort_by(.created_at // "") | last
        | (.state // "none") + " " + (.target_url // "")' 2>/dev/null); then
    FM_RR_READY=missing FM_RR_REASON="the commit statuses on the head could not be read"
    return 1
  fi
  FM_RR_MARK_URL=${mark#* }
  mark=${mark%% *}
  case "$mark" in success|failure|error|pending) ;; *) mark=none ;; esac
  FM_RR_MARK=$mark
  if [ "$mark" = success ]; then
    FM_RR_READY=marked FM_RR_REASON="$review from $login is already a success on this head"
    return 1
  fi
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

fm_rr_claim_task() {  # <home> <key>: the task holding the claim, or nonzero
  local f="$1/state/review-claims/$2/claim" t
  [ -d "$1/state/review-claims/$2" ] || return 1
  t=$(fm_rr_get "$f" task 2>/dev/null) || t=
  printf '%s\n' "${t:-unknown}"
}

# The check a new job's spawn runs in the reviewing mate's home. A brief line
# "Review request: <key>" needs that key's claim held by this job and main's
# request still open; a "Review of: <pull request URL>" whose open request is
# claimed or adopted by another job is refused, so one request never starts
# two reviewers. A home with no parent binding and no such line is untouched.
fm_rr_spawn_gate() {  # <home> <job-id> <brief> <review-of>
  local home=$1 id=$2 brief=$3 review_of=$4 main='' keys key holder rec dir
  keys=$(sed -n 's/^Review request: \([a-f0-9]\{16\}\)[[:space:]]*$/\1/p' "$brief" 2>/dev/null | sort -u)
  [ -n "$keys" ] || [ -n "$review_of" ] || return 0
  main=$(fm_rr_parent_home "$home" 2>/dev/null) || main=
  for key in $keys; do
    holder=$(fm_rr_claim_task "$home" "$key") || {
      echo "error: $brief names review request $key, which no job here has claimed; run bin/fm-review-request.sh claim $key $id first" >&2
      return 1
    }
    [ "$holder" = "$id" ] || {
      echo "error: review request $key is claimed by $holder, not $id; one request starts one reviewer" >&2
      return 1
    }
    rec="$main/state/review-requests/$key"
    if [ -z "$main" ] || [ ! -f "$rec" ] || [ "$(fm_rr_get "$rec" phase 2>/dev/null)" = withdrawn ]; then
      echo "error: review request $key is withdrawn or unknown to main; do not start its reviewer" >&2
      return 1
    fi
  done
  case "$review_of" in *://*) ;; *) return 0 ;; esac
  for dir in "$home/state/review-claims"/*; do
    [ -f "$dir/claim" ] || continue
    [ "$(fm_rr_get "$dir/claim" pr_url 2>/dev/null)" = "$review_of" ] || continue
    holder=$(fm_rr_get "$dir/claim" task 2>/dev/null) || holder=unknown
    [ "$holder" != "$id" ] || continue
    rec="$main/state/review-requests/${dir##*/}"
    [ -n "$main" ] && [ -f "$rec" ] && [ "$(fm_rr_get "$rec" phase 2>/dev/null)" = withdrawn ] && continue
    echo "error: $review_of has review request ${dir##*/} claimed by $holder; a second reviewer is not started" >&2
    return 1
  done
  [ -n "$main" ] || return 0
  for rec in "$main/state/review-requests"/*; do
    fm_rr_key_valid "${rec##*/}" && [ -f "$rec" ] || continue
    [ "$(fm_rr_get "$rec" pr_url)" = "$review_of" ] && [ "$(fm_rr_get "$rec" adopted 2>/dev/null)" = 1 ] || continue
    [ "$(fm_rr_get "$rec" phase)" != withdrawn ] || continue
    holder=$(fm_rr_get "$rec" claim_task)
    [ "$holder" != "$id" ] || continue
    echo "error: $review_of has review request ${rec##*/} adopted by $holder; a second reviewer is not started" >&2
    return 1
  done
}
