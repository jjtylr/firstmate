#!/usr/bin/env bash
# fm-wake-grant.sh - the supervision branch's wake-row grant, and the report
# reservation that lets a branch acknowledgement remove the rows a saved report
# answers (docs/watcher-continuity.md "Per-actor acknowledgement" and "One
# remover").
#
# Usage:
#   fm-wake-grant.sh activate PID GENERATION
#   fm-wake-grant.sh publish GENERATION SEQUENCE...
#   fm-wake-grant.sh release GENERATION [--cleanup]
#   fm-wake-grant.sh deactivate PID GENERATION [--cleanup]
#   fm-wake-grant.sh report --task TASK -- APPEND-ARGUMENTS...
#
# report saves one branch report. Under the queue lock (bounded wait,
# FM_WAKE_REMOVE_LOCK_TIMEOUT seconds, default 30) it mints a 32-hex report id
# and appends a reservation to $STATE/.wake-reservations naming the granted
# rows this report answers, each with its task and whole content now
# (bin/fm-wake-lib.sh owns the record format): the granted rows whose task is
# TASK, or every granted row when no granted row names a task (a heartbeat or
# away check review). It releases the lock, runs bin/fm-branch-outcome.sh
# append --task TASK APPEND-ARGUMENTS unchanged, reads the saved outcome row
# back under the store's lock (same bounded wait), then appends "saved <id>
# <outcome seq> <outcome digest>" under the queue lock again, and prints the
# outcome seq as append does. With no grant the reservation names
# no row. When the reservation or its saved line cannot be written the report
# is still saved and says so on stderr; its rows then stay queued for main
# (reported twice at worst, never removed unseen). Exit 1 when the store
# append fails (nothing saved), 2 on usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

BRANCH_ROWS="$STATE/.branch-eligible-rows"
BRANCH_OWNER="$STATE/.branch-eligible-owner"
MAIN_ROWS="$STATE/.main-eligible-rows"
RESERVATIONS="$STATE/.wake-reservations"
REPORT_LOCK_TIMEOUT=${FM_WAKE_REMOVE_LOCK_TIMEOUT:-30}
case "$REPORT_LOCK_TIMEOUT" in ''|*[!0-9]*|0) REPORT_LOCK_TIMEOUT=30 ;; esac
TMP=
LOCK_HELD=false

# shellcheck disable=SC2329 # Registered by the EXIT trap below.
cleanup() {
  local status=$?
  [ -z "$TMP" ] || rm -f -- "$TMP" 2>/dev/null || true
  [ "$LOCK_HELD" = false ] || fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# fm-wake-lib.sh owns both the grant row-list shape and the owner-record read.
rows_valid() { fm_wake_grant_rows_valid "$1"; }

owner_matches() { # [<pid>] [<generation>]
  fm_wake_branch_owner_matches "$BRANCH_OWNER" "${1:-}" "${2:-}"
}

# reserve_locked <id> <task>: append one complete reservation for the granted
# rows a report on <task> answers. Fails, writing nothing, on any unreadable
# record or a reused id.
reserve_locked() {
  local id=$1 task=$2 generation rows=/dev/null body count queue=$FM_WAKE_QUEUE
  [ -e "$queue" ] || queue=/dev/null
  if [ -e "$RESERVATIONS" ] || [ -L "$RESERVATIONS" ]; then
    _fm_wake_reservations_readable "$RESERVATIONS" || return 1
    ! awk -F '\t' -v id="$id" '$2 == id { found = 1 } END { exit !found }' "$RESERVATIONS" || return 1
  fi
  TMP=$(mktemp "${TMPDIR:-/tmp}/fm-wake-reserve.XXXXXX") || return 1
  _fm_wake_task_aliases_locked > "$TMP" || return 1
  if generation=$(_fm_wake_grant_generation "$BRANCH_OWNER" 2>/dev/null) && rows_valid "$BRANCH_ROWS"; then
    rows=$BRANCH_ROWS
  else
    generation=-
  fi
  body=$(awk -F '\t' -v rows="$rows" -v aliases="$TMP" -v state="$STATE" -v id="$id" -v task="$task" "$_FM_WAKE_ROW_TASK_AWK"'
    BEGIN { load_aliases(aliases); while ((getline l < rows) > 0) granted[l] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in granted) {
      n++; line[n] = $0; rt[n] = row_task($3, $4, $5)
      if (rt[n] != "-") scoped = 1
    }
    END { for (i = 1; i <= n; i++) if (!scoped || rt[i] == task) printf "row\t%s\t%s\t%s\n", id, rt[i], line[i] }
  ' "$queue" 2>/dev/null) || return 1
  rm -f -- "$TMP"
  TMP=
  count=0
  [ -z "$body" ] || count=$(printf '%s\n' "$body" | awk 'END { print NR }')
  if [ -n "$body" ]; then
    printf 'reserve\t%s\t%s\t%s\t%s\n%s\n' "$id" "$generation" "$task" "$count" "$body" >> "$RESERVATIONS" || return 1
  else
    printf 'reserve\t%s\t%s\t%s\t0\n' "$id" "$generation" "$task" >> "$RESERVATIONS" || return 1
  fi
  chmod 0600 "$RESERVATIONS" 2>/dev/null || true
}

acquire_release_lock() { # [--cleanup]
  if [ "${1:-}" = --cleanup ]; then
    fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 2
  else
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fi
}

case "${1:-}" in
  activate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    case "$pid" in ''|*[!0-9]*|1) exit 2 ;; esac
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    identity=$(fm_pid_identity "$pid" 2>/dev/null) || exit 1
    [ -n "$identity" ] || exit 1
    TMP=$(mktemp "$STATE/.branch-eligible-owner.tmp.XXXXXX") || exit 1
    printf '%s\n%s\n%s\n%s\n' fm-branch-eligible-owner-v1 "$pid" "$identity" "$generation" > "$TMP" || exit 1
    chmod 0600 "$TMP" || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    [ "$(fm_pid_identity "$pid" 2>/dev/null || true)" = "$identity" ] || exit 1
    rm -f -- "$BRANCH_ROWS" || exit 1
    _fm_atomic_replace "$TMP" "$BRANCH_OWNER" || exit 1
    TMP=
    ;;
  publish)
    generation=${2:-}
    [ "$#" -gt 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    shift 2
    TMP=$(mktemp "$STATE/.branch-eligible-rows.tmp.XXXXXX") || exit 1
    printf '%s\n' "$@" > "$TMP" || exit 1
    chmod 0600 "$TMP" || exit 1
    rows_valid "$TMP" || exit 2
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    LOCK_HELD=true
    owner_matches '' "$generation" || exit 1
    replace=1
    if [ -e "$BRANCH_ROWS" ] || [ -L "$BRANCH_ROWS" ]; then
      rows_valid "$BRANCH_ROWS" && cmp -s "$TMP" "$BRANCH_ROWS" || exit 1
      replace=0
    fi
    awk -F '\t' -v requested="$TMP" -v main="$MAIN_ROWS" '
      BEGIN {
        while ((getline line < requested) > 0) wanted[line]=1
        while ((getline line < main) > 0) owned[line]=1
      }
      NF >= 5 && $2 ~ /^[0-9]+$/ && $2 in wanted { present[$2]=1 }
      END {
        for (seq in wanted) if (seq in owned) exit 3
        for (seq in wanted) if (!(seq in present)) exit 1
      }
    ' "$FM_WAKE_QUEUE"
    rc=$?
    [ "$rc" -eq 0 ] || exit "$rc"
    if [ "$replace" -eq 1 ]; then
      _fm_atomic_replace "$TMP" "$BRANCH_ROWS" || exit 1
      TMP=
    fi
    ;;
  release)
    generation=${2:-}
    { [ "$#" -eq 2 ] || { [ "$#" -eq 3 ] && [ "$3" = --cleanup ]; }; } || exit 2
    acquire_release_lock "${3:-}" || exit 1
    LOCK_HELD=true
    owner_matches '' "$generation" || exit 1
    rm -f -- "$BRANCH_ROWS" || exit 1
    ;;
  deactivate)
    pid=${2:-}
    generation=${3:-}
    { [ "$#" -eq 3 ] || { [ "$#" -eq 4 ] && [ "$4" = --cleanup ]; }; } || exit 2
    acquire_release_lock "${4:-}" || exit 1
    LOCK_HELD=true
    owner_matches "$pid" "$generation" || exit 1
    rm -f -- "$BRANCH_ROWS" "$BRANCH_OWNER" || exit 1
    ;;
  report)
    [ "${2:-}" = --task ] && [ "${4:-}" = -- ] || exit 2
    task=${3:-}
    [ -n "$task" ] || exit 2
    shift 4
    append_args=()
    while [ "$#" -gt 0 ]; do
      [ "$#" -ge 2 ] || exit 2
      case "$1" in
        --task) exit 2 ;;
        *) append_args+=("$1" "$2") ;;
      esac
      shift 2
    done
    id=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    reserved=0
    case "$task" in *[!A-Za-z0-9._-]*) id= ;; esac
    if [ "${#id}" -eq 32 ] && [ -z "${id//[0-9a-f]/}" ] \
      && fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$REPORT_LOCK_TIMEOUT"; then
      LOCK_HELD=true
      if reserve_locked "$id" "$task"; then reserved=1; fi
      [ -z "$TMP" ] || rm -f -- "$TMP"
      TMP=
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      LOCK_HELD=false
    fi
    [ "$reserved" -eq 1 ] \
      || echo "report: its alerts could not be reserved, so this report is saved without clearing them; they stay queued for main" >&2
    seq=$("$SCRIPT_DIR/fm-branch-outcome.sh" append --task "$task" ${append_args[@]+"${append_args[@]}"}) || exit 1
    digest=
    if [ "$reserved" -eq 1 ]; then
      case "$seq" in ''|*[!0-9]*) reserved=0 ;; esac
    fi
    if [ "$reserved" -eq 1 ] \
      && fm_lock_acquire_wait_bounded "$STATE/.branch-outcomes.lock" "$REPORT_LOCK_TIMEOUT"; then
      digest=$(_fm_wake_store_rows_locked "$STATE/branch-outcomes.jsonl" "$seq" 2>/dev/null \
        | awk -F '\t' -v seq="$seq" -v task="$task" '$1 == seq && $3 == task { print $2 }')
      fm_lock_release "$STATE/.branch-outcomes.lock"
    fi
    if [ "$reserved" -eq 1 ] && [ -z "$digest" ]; then
      echo "report: saved seq $seq, but the saved outcome could not be read back, so its alerts stay queued for main" >&2
      reserved=0
    fi
    if [ "$reserved" -eq 1 ]; then
      if fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$REPORT_LOCK_TIMEOUT"; then
        LOCK_HELD=true
        printf 'saved\t%s\t%s\t%s\n' "$id" "$seq" "$digest" >> "$RESERVATIONS" \
          || echo "report: saved seq $seq, but its reservation could not be marked saved; its alerts stay queued for main" >&2
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        LOCK_HELD=false
      else
        echo "report: saved seq $seq, but the queue lock stayed held, so its alerts stay queued for main" >&2
      fi
    fi
    printf '%s\n' "$seq"
    exit 0
    ;;
  *)
    echo "usage: fm-wake-grant.sh activate PID GENERATION | publish GENERATION SEQUENCE... | release GENERATION [--cleanup] | deactivate PID GENERATION [--cleanup] | report --task TASK -- APPEND-ARGUMENTS..." >&2
    exit 2
    ;;
esac

fm_lock_release "$FM_WAKE_QUEUE_LOCK"
LOCK_HELD=false
exit 0
