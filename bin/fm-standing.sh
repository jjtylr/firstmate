#!/usr/bin/env bash
# fm-standing.sh - keep what every later session of a task must be told.
#
# Usage: fm-standing.sh <task-id> add <text>
#        fm-standing.sh <task-id> resolve <entry-id> [<how>]
#        fm-standing.sh <task-id> list [--all]
#
# A relaunch carries only its latest progress note, so an instruction that must
# outlive one session goes here instead: a model change, a hold, an added item.
# Every launch and relaunch of the task puts each open entry into the worker's
# instructions (bin/fm-spawn.sh), until `resolve` closes it.
#
# add records one standing instruction and prints its id (I1, I2, ...).
# resolve closes one open entry by id, an instruction or a quick-check gap
# (G1, G2, ...), and exits 1 when no open entry has that id. A session-by-session
# build's gaps are added and resolved by its runner
# (bin/fm-session-runner-lib.sh "QUICK CHECK"); resolve one by hand only when
# the gap is not to be fixed.
# list prints the open entries, one per line, or with --all every entry.
#
# bin/fm-standing-lib.sh owns the record, data/<task-id>/standing.jsonl.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_DATA_OVERRIDE resolve the
# home as the other bin/ scripts do. A usage error exits 2.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  echo "usage: fm-standing.sh <task-id> add <text> | <task-id> resolve <entry-id> [<how>] | <task-id> list [--all]" >&2
  exit 2
}

[ "$#" -ge 2 ] || usage
ID=$1 VERB=$2
shift 2
case "$ID" in '' | */* | .*) usage ;; esac
command -v jq >/dev/null 2>&1 || { echo "error: fm-standing.sh needs jq" >&2; exit 1; }
[ -f "$STATE/$ID.meta" ] || [ -d "$DATA/$ID" ] || { echo "error: no task $ID in this home" >&2; exit 1; }

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-standing-lib.sh
. "$SCRIPT_DIR/fm-standing-lib.sh"

locked() {
  LOCK="$STATE/.session-runner.lock"
  fm_lock_acquire_wait_bounded "$LOCK" 120 || { echo "error: a session-runner pass held its lock for two minutes; try again" >&2; exit 1; }
  trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
}

case "$VERB" in
  add)
    [ "$#" -eq 1 ] && [ -n "$1" ] || usage
    locked
    entry=$(fm_standing_add "$DATA" "$ID" instruction '' "$1" firstmate) || { echo "error: could not record the instruction for $ID" >&2; exit 1; }
    echo "recorded $entry for $ID; every later session gets it until: fm-standing.sh $ID resolve $entry"
    ;;
  resolve)
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
    locked
    fm_standing_resolve "$DATA" "$ID" "$1" "${2:-resolved by firstmate}" \
      || { echo "error: $ID has no open standing entry $1" >&2; exit 1; }
    echo "resolved $1 for $ID"
    ;;
  list)
    case "${1:-}:$#" in :0 | --all:1) ;; *) usage ;; esac
    file="$DATA/$ID/standing.jsonl"
    [ -f "$file" ] || exit 0
    jq -r --arg all "${1:-}" 'select($all != "" or .resolved == null)
      | "\(.id)\t\(if .resolved == null then "open" else "resolved" end)\t\(if .item == "" then "-" else "item " + .item end)\t\(.text)"' "$file"
    ;;
  *) usage ;;
esac
