#!/usr/bin/env bash
# fm-session-runner.sh - run this home's session-by-session builds.
#
# Usage: fm-session-runner.sh tick
#        fm-session-runner.sh report <task-id>
#
# tick is one pass: the watcher (bin/fm-watch.sh) starts one detached pass at
# most every FM_SESSION_RUNNER_TICK_SECS (default 60) seconds, and a pass that
# finds another still running exits at once. For each ship task opted in by
# the line bin/fm-brief.sh --session-by-session writes, it closes a stopped
# session and starts the next fresh one through bin/fm-control.sh relaunch, or
# stops the run at a cap and appends one `check: session-runner` wake.
# bin/fm-session-runner-lib.sh owns the rules and records;
# docs/configuration.md "Session-by-session builds" owns the opt-in and caps.
# A secondmate's home runs its own builds from its own watcher, because every
# path here resolves from FM_HOME.
#
# report prints a run's summary (sessions, hours, tokens, items passed and
# reopened, one row per session) from data/<task-id>/sessions.jsonl.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, and
# FM_DATA_OVERRIDE resolve the home as the other bin/ scripts do. tick prints
# nothing and exits 0; report exits 0; a usage error exits 2.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() { echo "usage: fm-session-runner.sh tick | report <task-id>" >&2; exit 2; }

case "${1:-}:$#" in
  tick:1) ;;
  report:2)
    case "$2" in '' | */* | .*) usage ;; esac
    ;;
  *) usage ;;
esac
command -v jq >/dev/null 2>&1 || exit 0
[ -d "$STATE" ] || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-session-runner-lib.sh
. "$SCRIPT_DIR/fm-session-runner-lib.sh"

if [ "$1" = report ]; then
  fm_session_runner_report "$DATA" "$STATE" "$2"
  exit 0
fi

LOCK="$STATE/.session-runner.lock"
fm_lock_try_acquire "$LOCK" || exit 0
trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" || true
exit 0
