#!/usr/bin/env bash
# fm-branch-report.sh - the supervision branch's report surface off Pi: the
# command twin of the Pi branch extension's fm_branch_report tool, for a
# branch session run by the supervision host (docs/supervision-host.md).
#
# It records exactly one handled fleet event in the durable outcome store
# (bin/fm-branch-outcome.sh owns the store) and gives the host the receipt it
# requires before it counts a wake handled. It enforces the same scoping the
# Pi tool does (docs/pi-supervision-branch.md "Components and their owners"):
# while the host's current turn claims signal or stale rows, only the tasks
# those rows resolve to may be reported - `fleet` and any remembered task are
# refused before the store is touched - and a claim that names no task (a
# heartbeat review, or a claimed heartbeat or check row) is unscoped. The
# claimed task set comes from .pi/extensions/lib/fm-branch-dispatch.ts through
# the host's turn record; this script only compares against it.
#
# Usage:
#   fm-branch-report.sh --task <id|fleet> --verdict routine|captain \
#       --summary <text> [--silent true|false] [--wake <text>] [--rows <seq,...>]
#
# The verdict criteria are owned by bin/fm-branch-prompt.sh ("Verdict: routine
# or captain"); --silent true is legal only for a routine outcome.
# --wake defaults to the wake reason the host recorded for the turn.
# --rows names the queued alerts (drain row numbers) this report answers;
# without it the report answers the wake's only alert, else the only alert of
# --task. The report reserves those exact alerts under the grant token its
# launch carries (FM_BRANCH_REPORT_GRANT, which the host exports beside the
# turn id and also records as grant= in the turn record), which mints its
# report id, then saves its outcome tagged with that id, then covers the
# reserved alerts (bin/fm-wake-grant.sh reserve, save and cover own the rules;
# actor "branch", launch the turn id). It prints the id: the branch's
# acknowledgement must name it (--report <id>) to clear those alerts.
#
# Only the branch actor of a live host turn may report: FM_SUPERVISION_ACTOR
# must be "branch", FM_BRANCH_REPORT_TURN must name the host's current turn
# record ($STATE/.supervision-host-turn), and FM_BRANCH_REPORT_GRANT must equal
# that record's grant=, so a report typed after its turn ended, or from any
# other shell, is refused. The launch (actor, turn and grant) is taken from the
# environment once and the turn record is read exactly once, into memory; every
# field is parsed from that one read, so a report delayed past a host turnover
# can never pair its own turn with the next turn's grant: it reserves under its
# own grant, which is no longer live, and reserves nothing. Exit codes: 0 recorded, 1 the
# store refused or failed (nothing recorded), or the outcome was recorded but
# is not bound to its alerts (they stay queued; the message says so and not to
# report again), 2 usage, 3 refused (actor, turn, scope, or alert binding; nothing
# recorded).
#
# A non-silent row an away turn recorded after the captain returned (the turn
# record says posture=away, or predates the posture field, and no away record
# remains: none, or quiet mode's, whose captain is present; bin/fm-afk-contract.sh
# AWAY OR QUIET) may be missing from the return brief, so it is also queued
# for MAIN as a durable check wake keyed supervision-host-return:<seq>,
# presented by the drain until MAIN acknowledges it. bin/fm-afk-return.sh
# archives the record before it reads the store and this check follows the
# append, so every visible row is in the brief, queued, or both: the relay does
# not depend on the host surviving its turn or on its owner delivering the
# host's own handback. Silent outcomes remain in the store but are not queued
# or relayed as notes. An attended turn queues nothing: its captain rows reach
# MAIN through the host's branch-outcome exit and the drain's BRANCH OUTCOMES
# section (bin/fm-wake-drain.sh), and its routine rows stay in the store.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
TURN_FILE="$STATE/.supervision-host-turn"
RECEIPTS="$STATE/.supervision-host-receipts"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

usage() {
  sed -n '/^# Usage:/,/^# --wake/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

refuse() {
  printf 'report refused: %s\n' "$1" >&2
  exit 3
}

TASK='' VERDICT='' SUMMARY='' SILENT=false WAKE='' WAKE_SET=0 ROWS=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --task) TASK=${2:-}; shift 2 || usage ;;
    --verdict) VERDICT=${2:-}; shift 2 || usage ;;
    --summary) SUMMARY=${2:-}; shift 2 || usage ;;
    --silent) SILENT=${2:-}; shift 2 || usage ;;
    --wake) WAKE=${2:-}; WAKE_SET=1; shift 2 || usage ;;
    --rows) ROWS=${2:-}; shift 2 || usage ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

TASK=$(printf '%s' "$TASK" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
SUMMARY=$(printf '%s' "$SUMMARY" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
case "$VERDICT" in routine|captain) ;; *) VERDICT= ;; esac
case "$SILENT" in true|false) ;; *) usage ;; esac
if [ -z "$TASK" ] || [ -z "$SUMMARY" ] || [ -z "$VERDICT" ]; then
  echo "invalid report: --task, --verdict (routine|captain), and --summary are required" >&2
  exit 2
fi
case "$ROWS" in
  '') ;;
  ,*|*,|*,,*|*[!0-9,]*) echo "invalid report: --rows takes comma-separated row numbers" >&2; exit 2 ;;
esac
if [ "$SILENT" = true ] && [ "$VERDICT" != routine ]; then
  echo "invalid report: --silent true requires the routine verdict" >&2
  exit 2
fi

[ "${FM_SUPERVISION_ACTOR:-}" = branch ] \
  || refuse "only the supervision branch reports outcomes; MAIN acts on them instead"
TURN=${FM_BRANCH_REPORT_TURN:-}
case "$TURN" in
  ''|*[!A-Za-z0-9._-]*) refuse "no supervision wake is being handled by this shell" ;;
esac

LAUNCH_GRANT=${FM_BRANCH_REPORT_GRANT:-}
case "$LAUNCH_GRANT" in
  ''|*[!A-Za-z0-9._-]*) refuse "this shell's wake names no grant, so this report cannot be bound to its alerts" ;;
esac

[ -f "$TURN_FILE" ] && [ ! -L "$TURN_FILE" ] \
  || refuse "the wake this shell was handling is over; report only while handling a wake"
# The one read of the turn record; every field below comes from this copy.
TURN_SNAPSHOT=$(cat -- "$TURN_FILE" 2>/dev/null) \
  || refuse "the wake this shell was handling could not be read; report only while handling a wake"

turn_field() {  # <name>
  printf '%s\n' "$TURN_SNAPSHOT" | sed -n "s/^$1=//p" | head -n 1
}

[ "$(turn_field turn)" = "$TURN" ] \
  || refuse "the wake this shell was handling is over; report only while handling a wake"
[ "$(turn_field grant)" = "$LAUNCH_GRANT" ] \
  || refuse "the wake this shell was handling is over (its grant changed); report only while handling a wake"

if [ "$(turn_field unscoped)" != 1 ]; then
  TASKS=$(turn_field tasks)
  case " $TASKS " in
    *" $TASK "*) ;;
    *)
      refuse "the wake being handled (row $(turn_field rows)) names ${TASKS:-no task}, not $TASK; report only that task, never fleet or a task from memory"
      ;;
  esac
fi

[ "$WAKE_SET" -eq 1 ] || WAKE=$(turn_field wake)

# Strip any report tag text from a defaulted wake reason, so a status line
# quoted in it cannot be refused as a forged tag (bin/fm-branch-outcome.sh).
[ "$WAKE_SET" -eq 1 ] || WAKE=${WAKE//\[report=/(report=}

GRANT=$LAUNCH_GRANT
# Reserve first: it mints this report's id and records the exact alerts it
# answers before anything is saved (bin/fm-wake-grant.sh owns the rule).
# shellcheck disable=SC2086 # ROWS is a comma list of digits, split on purpose.
if ! RESERVED=$("$SCRIPT_DIR/fm-wake-grant.sh" reserve --grant "$GRANT" --task "$TASK" --actor branch --launch "$TURN" \
  ${ROWS//,/ } 2>&1); then
  refuse "${RESERVED:-the alerts this report answers could not be checked}"
fi
ID=${RESERVED%% *}
COVER_ROWS=
[ "$ID" = "$RESERVED" ] || COVER_ROWS=${RESERVED#* }

set -- --task "$TASK" --verdict "$VERDICT" --summary "$SUMMARY" --silent "$SILENT"
[ -z "$WAKE" ] || set -- "$@" --wake "$WAKE"
if ! SEQ=$("$SCRIPT_DIR/fm-wake-grant.sh" save "$ID" --actor branch --launch "$TURN" -- "$@"); then
  if [ -n "$SEQ" ]; then
    echo "recorded seq $SEQ as report $ID, but it is not bound to its alerts, so they stay queued; do not report it again" >&2
  else
    echo "outcome store append failed (nothing recorded)" >&2
  fi
  exit 1
fi
printf '%s\t%s\t%s\t%s\n' "$TURN" "$SEQ" "$VERDICT" "$TASK" >> "$RECEIPTS" || {
  echo "recorded seq $SEQ as report $ID, but the host receipt could not be written; the host will hand this wake to MAIN" >&2
  exit 1
}
if ! COVER_OUT=$("$SCRIPT_DIR/fm-wake-grant.sh" cover "$ID" --actor branch --launch "$TURN" 2>&1); then
  printf 'recorded seq %s as report %s, but it could not be bound to row(s) %s yet (%s); do not report it again, and leave its alerts for the next wake\n' \
    "$SEQ" "$ID" "${COVER_ROWS:-none}" "${COVER_OUT:-the binding failed}" >&2
  exit 1
fi
ACK_NOTE="as report $ID; add --report $ID to the WAKE_ACK_REQUIRED command"
if [ "$SILENT" = true ]; then
  printf 'recorded seq %s [routine] %s; silent outcome remains in the outcome store\n' "$SEQ" "$ACK_NOTE"
  exit 0
fi
if [ "$(turn_field posture)" = attended ]; then
  if [ "$VERDICT" = captain ] && ! fm_afk_contract_away_present "$STATE"; then
    printf 'recorded seq %s [captain] %s; MAIN processes it from its next drain\n' "$SEQ" "$ACK_NOTE"
  else
    printf 'recorded seq %s [%s] %s; it waits in the outcome store for MAIN\n' "$SEQ" "$VERDICT" "$ACK_NOTE"
  fi
  exit 0
fi
if ! fm_afk_contract_away_present "$STATE"; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  if ! fm_wake_append check "supervision-host-return:$SEQ" \
    "check: supervision-host outcome $SEQ for $TASK [$VERDICT] was recorded after the captain returned, so the return brief may not show it; relay it to the captain: $SUMMARY"; then
    printf 'recorded seq %s [%s] %s, but the captain has returned and its relay to MAIN could not be queued; the host hands this turn to MAIN\n' "$SEQ" "$VERDICT" "$ACK_NOTE" >&2
    exit 0
  fi
  printf 'recorded seq %s [%s] %s; the captain has returned, so it is queued for MAIN to relay\n' "$SEQ" "$VERDICT" "$ACK_NOTE"
  exit 0
fi
printf 'recorded seq %s [%s] %s; it waits in the outcome store for MAIN\n' "$SEQ" "$VERDICT" "$ACK_NOTE"
