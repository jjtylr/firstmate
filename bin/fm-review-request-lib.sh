#!/usr/bin/env bash
# shellcheck disable=SC2034 # RR_* are output globals for the sourcing command.
# fm-review-request-lib.sh - the single owner of review-request records, the
# route file, the request key, bounded reads and gap reporting.
#
# Sourced, never executed. bin/fm-review-request.sh is its command;
# docs/configuration.md "Review requests (config/review-route)" owns the
# operator view of the route file and the delivery switch.
#
# Route file (main home, config/review-route), one item per line:
#   route requester=<mate> reviewer=<mate> repo=<host>/<owner>/<name> review=<mark context> guard=<check name> login=<forge login>
#   deliver on|off           optional; anything but "deliver on" keeps delivery off
#   pickup <minutes>         optional pickup window (default 15, 1 to 1440)
#   # comment, or a blank line
# Every route field is required, appears once and holds no spaces. A line of
# any other shape, a second deliver or pickup line, or two routes for one
# repository refuses the whole file: no route is used from it. A repository
# is compared and kept in one canonical form, host, owner and name case-folded,
# so two spellings of one repository are two routes for it.
#
# Request key: the first 16 hex characters of
#   sha256(canonical repository NUL pull-request-number NUL full-head-sha NUL review-kind)
# where the review kind is the route's mark context. The route itself is saved
# in the record as a field and is never part of the key.
#
# Records (all key=value lines starting with schema=fm-review-request.v1,
# written whole through a temporary file and a rename):
#   state/review-requests/<key>        one request (fields: rr_record_write)
#   state/review-requests/<key>.log    one appended line per phase change
#   state/review-requests/<key>.notices/<epoch>.<delivery id>.owed|.told
#                                      one notice each, saved as owed before
#                                      it is sent and renamed told only on a
#                                      receipt; nothing ever deletes one
#   state/review-requests/.visits      when each request was last visited
#   state/review-requests/gaps/<hash>  one unreported-until-new read gap
#   state/review-requests/.cursor      the discovery cursor (<mate>/<task>)
# and, in the reviewing mate's home:
#   state/review-claims/<key>/claim    the one job that reviews an occurrence
#                                      (a released claim is moved aside)
#   state/review-launches/<job>.<epoch>.<pid>  one launch receipt per admitted
#                                      reviewer start, and per manual start
#                                      of a routed repository, kept after cleanup
#
# Bounded reads: rr_read <seam> <limit> <out-var> <reader> [args...] runs one
# reader of bin/fm-review-request.sh under fm_run_timed and sets RR_ANSWER to
# ok, failed (raised, nonzero, or not a readable regular file), missing (the
# thing does not exist) or blocked (the limit cut it). A caller that compares
# the answer with the head it is tied to calls the result stale itself. Only
# ok may lead to a start, a delivery or a clearance; every other answer goes
# to rr_gap, which writes the gap before the caller returns and prints one
# line only when that gap is new. rr_gap_clear removes it after the same read
# next succeeds, so a later failure is reported again.
# Each limit has an override FM_REVIEW_REQUEST_<SEAM>_LIMIT (seconds).

RR_LIB_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
. "$RR_LIB_DIR/fm-timeout-lib.sh"

RR_SCHEMA=fm-review-request.v1
RR_ANSWER=
RR_LAST_GAP=
RR_ROUTE_ERROR=
RR_DELIVER=off
RR_PICKUP=900
RR_ROUTE_COUNT=0

rr_now() { date +%s; }

rr_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

rr_sha256() {  # stdin -> full hex digest
  if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | awk '{print $1}'
}

rr_sha256_text() { printf '%s' "$1" | rr_sha256; }  # <text>: the exact bytes

# The one canonical form of a repository or pull request URL: case-folded.
rr_canon() { printf '%s\n' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'; }

rr_key() {  # <repo> <pr-number> <full-head-sha> <review-kind>
  local digest
  digest=$(printf '%s\0%s\0%s\0%s' "$(rr_canon "$1")" "$2" "$3" "$4" | rr_sha256)
  [ -n "$digest" ] || return 1
  printf '%s\n' "${digest:0:16}"
}

# A delivery id is 16 lowercase hex, as bin/fm-send.sh --fire-and-forget needs.
rr_delivery_id() {  # <key> <occurrence> <phase> <mate>
  local d
  d=$(rr_sha256_text "rr|$1|$2|$3|$4") || return 1
  printf '%s\n' "${d:0:16}"
}

rr_limit() {  # <SEAM> <default>
  local var="FM_REVIEW_REQUEST_${1}_LIMIT" v
  v=${!var:-$2}
  case "$v" in ''|*[!0-9]*|0) v=$2 ;; esac
  printf '%s\n' "$v"
}

# rr_read <seam> <limit> <out-var> <reader> [args...]
rr_read() {
  local seam=$1 limit=$2 __out=$3 __text rc=0
  shift 3
  RR_ANSWER=blocked
  printf -v "$__out" '%s' ''
  case "$limit" in ''|*[!0-9]*|0) return 0 ;; esac
  __text=$(FM_RR_SEAM="$seam" fm_run_timed "$limit" bash "$RR_CMD" _read "$@" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    RR_ANSWER=ok
    printf -v "$__out" '%s' "$__text"
  elif fm_timed_out "$rc"; then
    RR_ANSWER=blocked
  elif [ "$rc" -eq 3 ]; then
    RR_ANSWER=missing
  else
    RR_ANSWER=failed
  fi
  return 0
}

rr_gap_file() {  # <subject> <seam>
  local h
  h=$(rr_sha256_text "$1|$2") || return 1
  printf '%s/gaps/%s\n' "$RR_DIR" "${h:0:20}"
}

# A new gap is queued as a check wake (when the wake queue is loaded), then
# written, then printed; a gap already written is silent. A failed queue
# leaves the gap unwritten, so the next pass reports it again.
rr_gap() {  # <subject> <seam> <answer> [detail]
  local f tmp line
  f=$(rr_gap_file "$1" "$2") || return 1
  [ ! -e "$f" ] || return 0
  line=$(printf 'review-request: %s: %s read %s%s' "$1" "$2" "$3" "${4:+: $4}")
  # The reviewing mate's commands write nothing into main: they keep the line.
  [ -z "${RR_GAP_QUIET:-}" ] || { RR_LAST_GAP=$line; return 0; }
  if declare -F fm_wake_append >/dev/null; then
    fm_wake_append check review-request "check: $line" || return 1
  fi
  mkdir -p "$RR_DIR/gaps" || return 1
  tmp="$f.tmp.$$"
  printf 'schema=%s\nsubject=%s\nseam=%s\nanswer=%s\ndetail=%s\nat=%s\n' \
    "$RR_SCHEMA" "$1" "$2" "$3" "${4:-}" "$(rr_utc)" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  printf '%s\n' "$line"
}

rr_gap_clear() {  # <subject> <seam>
  local f
  [ -z "${RR_GAP_QUIET:-}" ] || return 0
  f=$(rr_gap_file "$1" "$2") || return 0
  [ ! -e "$f" ] || rm -f "$f"
}

# rr_field <text> <name>: the first value of name= in a key=value text.
rr_field() {
  local line
  while IFS= read -r line; do
    case "$line" in "$2="*) printf '%s\n' "${line#"$2="}"; return 0 ;; esac
  done <<< "$1"
  return 1
}

# Parse the route file's text. Sets RR_DELIVER and RR_ROUTE_<field>_<n> for
# n in 1..RR_ROUTE_COUNT; returns 1 with RR_ROUTE_ERROR when the file is
# refused whole.
rr_route_parse() {  # <text>
  local line n=0 word name value delivers=0 pickups=0 f i seen
  local requester reviewer repo review guard login
  RR_DELIVER=off
  RR_PICKUP=900
  RR_ROUTE_ERROR=
  RR_ROUTE_COUNT=0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      'deliver on'|'deliver off')
        delivers=$((delivers + 1))
        [ "$delivers" -eq 1 ] || { RR_ROUTE_ERROR="more than one deliver line"; return 1; }
        RR_DELIVER=${line#deliver }
        continue
        ;;
      'pickup '*)
        pickups=$((pickups + 1)) value=${line#pickup }
        [ "$pickups" -eq 1 ] || { RR_ROUTE_ERROR="more than one pickup line"; return 1; }
        case "$value" in ''|*[!0-9]*|0*) RR_ROUTE_ERROR="malformed pickup line"; return 1 ;; esac
        [ "$value" -le 1440 ] || { RR_ROUTE_ERROR="malformed pickup line"; return 1; }
        RR_PICKUP=$((value * 60))
        continue
        ;;
      'route '*) ;;
      *) RR_ROUTE_ERROR="unrecognised line"; return 1 ;;
    esac
    requester='' reviewer='' repo='' review='' guard='' login='' seen=' '
    for word in ${line#route }; do
      name=${word%%=*}
      value=${word#*=}
      [ "$name" != "$word" ] && [ -n "$value" ] || { RR_ROUTE_ERROR="malformed route field"; return 1; }
      case "$seen" in *" $name "*) RR_ROUTE_ERROR="repeated route field $name"; return 1 ;; esac
      seen="$seen$name "
      case "$name" in
        requester|reviewer)
          case "$value" in *[!A-Za-z0-9._-]*) RR_ROUTE_ERROR="malformed mate id"; return 1 ;; esac ;;
        repo)
          case "$value" in */*/*/*|*[!A-Za-z0-9._/-]*) RR_ROUTE_ERROR="malformed repository"; return 1 ;; */*/*) ;; *) RR_ROUTE_ERROR="malformed repository"; return 1 ;; esac ;;
        review|guard|login) ;;
        *) RR_ROUTE_ERROR="unknown route field $name"; return 1 ;;
      esac
      [ "$name" != repo ] || value=$(rr_canon "$value")
      printf -v "$name" '%s' "$value"
    done
    for f in requester reviewer repo review guard login; do
      [ -n "${!f}" ] || { RR_ROUTE_ERROR="route missing $f"; return 1; }
    done
    i=1
    while [ "$i" -le "$n" ]; do
      f="RR_ROUTE_repo_$i"
      [ "${!f}" != "$repo" ] || { RR_ROUTE_ERROR="two routes for one repository"; return 1; }
      i=$((i + 1))
    done
    n=$((n + 1))
    for f in requester reviewer repo review guard login; do
      printf -v "RR_ROUTE_${f}_$n" '%s' "${!f}"
    done
    printf -v "RR_ROUTE_line_$n" 'route requester=%s reviewer=%s repo=%s review=%s guard=%s login=%s' \
      "$requester" "$reviewer" "$repo" "$review" "$guard" "$login"
  done <<< "$1"
  RR_ROUTE_COUNT=$n
  # Tests give the pickup window in seconds.
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_REVIEW_REQUEST_TEST_PICKUP:-}" ] || RR_PICKUP=$FM_REVIEW_REQUEST_TEST_PICKUP
}

rr_route_get() {  # <field> <n>
  local v="RR_ROUTE_${1}_$2"
  printf '%s\n' "${!v}"
}

# The route index for a repository, in any spelling, or nothing.
rr_route_for_repo() {  # <repo>
  local i=1 want
  want=$(rr_canon "$1")
  while [ "$i" -le "$RR_ROUTE_COUNT" ]; do
    [ "$(rr_route_get repo "$i")" != "$want" ] || { printf '%s\n' "$i"; return 0; }
    i=$((i + 1))
  done
  return 1
}

# Write a request record whole from the RQ_* variables.
RR_RECORD_FIELDS="key occurrence phase open owner next repo pr pr_url head kind route requester reviewer requester_home reviewer_home task created_at phase_at sent_at sent_epoch rewake_at delivery_id end_reason ended_at phase_epoch job guard_state result_url"

rr_record_load() {  # <text>: sets RQ_<field> for every field
  local f
  for f in $RR_RECORD_FIELDS; do
    printf -v "RQ_$f" '%s' "$(rr_field "$1" "$f" || true)"
  done
}

rr_record_write() {  # <key>
  local f v tmp="$RR_DIR/.$1.tmp.$$"
  mkdir -p "$RR_DIR" || return 1
  {
    printf 'schema=%s\n' "$RR_SCHEMA"
    for f in $RR_RECORD_FIELDS; do
      v="RQ_$f"
      printf '%s=%s\n' "$f" "${!v}"
    done
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$RR_DIR/$1" || { rm -f "$tmp"; return 1; }
}

rr_record_log() {  # <key> <text>
  printf '%s %s\n' "$(rr_utc)" "$2" >> "$RR_DIR/$1.log" 2>/dev/null || true
}

# Open request keys, in stable order. 1 when a record could not be read:
# grep's 1 means not open, any other status is unknown, never "none".
rr_open_keys() {
  local f rc
  [ -d "$RR_DIR" ] || return 0
  for f in "$RR_DIR"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    case "${f##*/}" in *.*|*[!0-9a-f]*) continue ;; esac
    rc=0
    grep -qx 'open=1' "$f" 2>/dev/null || rc=$?
    case "$rc" in 0) printf '%s\n' "${f##*/}" ;; 1) ;; *) return 1 ;; esac
  done
}
