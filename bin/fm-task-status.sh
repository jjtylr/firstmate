#!/usr/bin/env bash
# fm-task-status.sh - a ship or scout worker's short, checked status command.
#
# Usage:
#   fm-task-status.sh <state>/<task>.status <config-dir> <verb>
#                     [--key <slug>] [--on <value>] [--wait job]
#                     [--until <YYYY-MM-DDTHH:MMZ>] [--] <note>
#   fm-task-status.sh -h | --help
#
# New ship and scout launch briefs (bin/fm-brief.sh rule 4) render this command
# with the task's own status file and the home's config directory filled in,
# in place of the long echo-and-notify recipe older briefs carry. It writes
# exactly the line that recipe writes, so every reader, the previous version
# included, reads it unchanged:
#   <verb> [key=<slug>] [on=<value>] [wait=job] [closes=own] [at=<now>]: <note>[ until <time>]
# A brief written before this command keeps its recipe, which still works: the
# status file format did not change. Going the other way, a brief written with
# this command also gives a one-line plain append for when the command is gone
# because the home went back to a version without it (bin/fm-version.sh back);
# that version reads the line as it reads any recipe line.
#
# What it adds over the recipe:
#   - Firstmate stamps the time; the worker never types an epoch.
#   - The write is bound to the current task and launch. FM_TASK_ID must name
#     the status file's task, and FM_TASK_LAUNCH must equal the one spawn_gen=
#     in that task's state/<task>.meta. bin/fm-spawn.sh exports both into every
#     ship and scout launch, and every fresh spawn or relaunch writes a new
#     spawn_gen, so a worker left running from an earlier launch, another
#     task's worker, or a shell outside any launch is refused. A launch with no
#     FM_TASK_LAUNCH at all (one started by a version before this command) is
#     refused with the plain append line it can still use.
#   - <verb> is one of working, needs-decision, blocked, done, failed, the
#     resolve verb (FM_CLASSIFY_RESOLVE_VERB, default resolved), and the
#     declared-wait verb (FM_CLASSIFY_PAUSED_VERB, default paused).
#     --on takes one value of FM_CLASSIFY_WAIT_ON_VALUES in bin/fm-classify-lib.sh
#     and only on needs-decision, blocked, or the wait verb; --wait job and
#     --until only on the wait verb; --key only on needs-decision, blocked, or
#     the resolve verb, as a well-formed slug the task itself may raise (no
#     supervisor-reserved prefix). --until must name a time that exists (no
#     February 30 or hour 24). The resolve verb closes only a decision that
#     is open now: --key <slug>, or the keyless default decision.
#   - The note is one line: a newline, carriage return or any other control
#     character is refused, so a note can never inject a second status line,
#     and a note may not open with "[" so it cannot pose as a head tag.
#   - done and failed never close another decision. bin/fm-classify-lib.sh folds
#     a ship or scout's done or failed as clearing the task's own open
#     decisions, and that meaning stays for every reader (an older brief's
#     line included); this command instead refuses done or failed while a
#     decision the task raised itself is still open, naming each key. A
#     decision a supervisor raised about the task (its reserved namespaces) is
#     not the worker's to close, does not block completion, and stays open
#     after it: a done or failed line this command writes carries the
#     "[closes=own]" head tag, which the fold reads as closing only the task's
#     own decisions, while a terminal line without it (every line an older
#     recipe or version wrote) keeps closing all of them, as it always did.
#     The previous version ignores the tag and reads the line as done.
#
# The appended line is the record. After it is written the command runs the
# same opt-in notifications the recipe runs: the fleet ledger's `appended`
# capture when <config-dir>/fleet-ledger exists (docs/fleet-ledger.md), then
# the fast-wake doorbell when it is enabled (bin/fm-watch-doorbell.sh). If a
# notification fails, the command still exits 0, says so on stderr, and never
# appends again: the watcher's ordinary status scan and the ledger's
# offset-based capture pick the line up exactly once on their next pass.
#
# The launch and decision checks and the append run under the task record's
# lock (bin/fm-wake-lib.sh fm_meta_lock_path), the one bin/fm-spawn.sh holds
# while it publishes a relaunch's new launch token, so a write in flight lands
# before the relaunch or is refused by it; a busy lock past
# FM_TASK_STATUS_LOCK_WAIT seconds (default 120) writes nothing (exit 1). A
# writer that takes no lock (an older recipe, firstmate's own lines) is caught
# by re-reading the file's size just before the append and checking again.
#
# Exit status: 0 recorded; 1 the append itself failed (nothing written);
# 2 usage or validation refused (nothing written); 3 the task or launch
# binding refused (nothing written).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

refuse() {  # <code> <message>
  printf 'fm-task-status: %s\n' "$2" >&2
  exit "$1"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"

[ "$#" -ge 3 ] || refuse 2 "usage: fm-task-status.sh <state>/<task>.status <config-dir> <verb> [--key <slug>] [--on <value>] [--wait job] [--until <YYYY-MM-DDTHH:MMZ>] [--] <note>"
STATUS_FILE=$1 CONFIG=$2 VERB=$3
shift 3
case "$STATUS_FILE" in
  /*/*.status) ;;
  *) refuse 2 "the status file must be an absolute <state>/<task>.status path: $STATUS_FILE" ;;
esac
case "$CONFIG" in
  /*) ;;
  *) refuse 2 "the config directory must be an absolute path: $CONFIG" ;;
esac
TASK=${STATUS_FILE##*/}
TASK=${TASK%.status}
STATE=${STATUS_FILE%/*}
case "$TASK" in
  ''|*[!A-Za-z0-9._-]*|.*) refuse 2 "not a task status file: $STATUS_FILE" ;;
esac

KEY='' ON='' WAIT='' UNTIL='' NOTE='' NOTE_SET=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --key|--on|--wait|--until)
      [ "$#" -ge 2 ] || refuse 2 "$1 needs a value"
      case "$1" in
        --key) KEY=$2 ;;
        --on) ON=$2 ;;
        --wait) WAIT=$2 ;;
        --until) UNTIL=$2 ;;
      esac
      shift 2
      ;;
    --)
      shift
      [ "$#" -eq 1 ] || refuse 2 "give exactly one note after --, quoted as one argument"
      NOTE=$1 NOTE_SET=1
      shift
      ;;
    -*) refuse 2 "unknown option: $1" ;;
    *)
      [ "$NOTE_SET" -eq 0 ] || refuse 2 "give exactly one note, quoted as one argument"
      NOTE=$1 NOTE_SET=1
      shift
      ;;
  esac
done
[ "$NOTE_SET" -eq 1 ] || refuse 2 "a note is required"

PAUSED=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
RESOLVE=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
case "$VERB" in
  working|needs-decision|blocked|done|failed|"$PAUSED"|"$RESOLVE") ;;
  *) refuse 2 "unknown state '$VERB': use working, needs-decision, blocked, $PAUSED, done, failed, or $RESOLVE" ;;
esac

# The note: one line of printable text that cannot pose as a head tag.
LC_ALL=C
case "$NOTE" in
  *[[:cntrl:]]*) refuse 2 "the note must be one line with no newline, carriage return, or other control character" ;;
esac
NOTE=${NOTE#"${NOTE%%[![:space:]]*}"}
NOTE=${NOTE%"${NOTE##*[![:space:]]}"}
[ -n "$NOTE" ] || refuse 2 "the note is empty"
case "$NOTE" in
  \[*) refuse 2 "the note may not open with '[': put tags in --key, --on, or --wait" ;;
esac
[ "${#NOTE}" -le 2000 ] || refuse 2 "the note is longer than 2000 characters"

if [ -n "$ON" ]; then
  case "$VERB" in
    needs-decision|blocked|"$PAUSED") ;;
    *) refuse 2 "--on goes only on needs-decision, blocked, or $PAUSED" ;;
  esac
  case "$ON" in ''|*[!a-z-]*) refuse 2 "--on '$ON' is not one of: $FM_CLASSIFY_WAIT_ON_VALUES" ;; esac
  case " $FM_CLASSIFY_WAIT_ON_VALUES " in
    *" $ON "*) ;;
    *) refuse 2 "--on '$ON' is not one of: $FM_CLASSIFY_WAIT_ON_VALUES" ;;
  esac
fi
if [ -n "$WAIT" ]; then
  [ "$WAIT" = job ] || refuse 2 "--wait takes only 'job'"
  [ "$VERB" = "$PAUSED" ] || refuse 2 "--wait job goes only on $PAUSED"
fi
if [ -n "$UNTIL" ]; then
  [ "$VERB" = "$PAUSED" ] || refuse 2 "--until goes only on $PAUSED"
  case "$UNTIL" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]Z) ;;
    *) refuse 2 "--until must be a UTC time written YYYY-MM-DDTHH:MMZ" ;;
  esac
  # A date parser may roll an impossible date forward (February 30 to March 2)
  # rather than refuse it, so the time must also read back as written.
  until_epoch=$(fm_utc_iso_to_epoch "$UNTIL" 2>/dev/null) || refuse 2 "--until is not a real time: $UNTIL"
  until_back=$(date -u -r "$until_epoch" +%Y-%m-%dT%H:%MZ 2>/dev/null \
    || date -u -d "@$until_epoch" +%Y-%m-%dT%H:%MZ 2>/dev/null) || until_back=
  [ "$until_back" = "$UNTIL" ] || refuse 2 "--until is not a real time: $UNTIL"
fi
if [ -n "$KEY" ]; then
  case "$VERB" in
    needs-decision|blocked|"$RESOLVE") ;;
    *) refuse 2 "--key goes only on needs-decision, blocked, or $RESOLVE" ;;
  esac
  _fm_decision_slug_ok "$KEY" || refuse 2 "--key '$KEY' must use only letters, digits, '.', '_' and '-'"
  _fm_decision_key_own "$KEY" || refuse 2 "--key '$KEY' is in a namespace firstmate reserves; the task may not raise or close it"
fi

# The binding: this task, this launch.
[ -n "${FM_TASK_ID:-}" ] || refuse 3 "refused: this shell is not a firstmate task launch (FM_TASK_ID is unset)"
[ "$FM_TASK_ID" = "$TASK" ] || refuse 3 "refused: this launch is task '$FM_TASK_ID', not '$TASK'"
META="$STATE/$TASK.meta"
[ -d "$STATE" ] || refuse 1 "state directory is missing; nothing written"
# The checks below and the append run under the task record's own lock, the
# one a spawn or relaunch holds while it publishes a new launch token
# (bin/fm-spawn.sh), so a write in flight either lands before a relaunch
# replaces its launch or sees the new token and is refused.
# shellcheck source=bin/fm-wake-lib.sh
FM_STATE_OVERRIDE=$STATE . "$SCRIPT_DIR/fm-wake-lib.sh"
META_LOCK=$(fm_meta_lock_path "$META") || refuse 2 "not a task status file: $STATUS_FILE"
fm_lock_acquire_wait_bounded "$META_LOCK" "${FM_TASK_STATUS_LOCK_WAIT:-120}" \
  || refuse 1 "the task record stayed busy (a launch or relaunch is under way); nothing written, so run the command again"
trap 'fm_lock_release "$META_LOCK"' EXIT
{ [ -f "$META" ] && [ ! -L "$META" ] && [ -r "$META" ]; } || refuse 3 "refused: task '$TASK' has no readable task record"
GEN_COUNT=$(awk -F= '$1 == "spawn_gen" { n++ } END { print n + 0 }' "$META" 2>/dev/null) || GEN_COUNT=0
[ "$GEN_COUNT" = 1 ] || refuse 3 "refused: task record for '$TASK' does not carry exactly one launch"
GEN=$(awk -F= '$1 == "spawn_gen" { sub(/^[^=]*=/, ""); print }' "$META" 2>/dev/null) || GEN=
if [ -z "${FM_TASK_LAUNCH:-}" ]; then
  # A launch made before this command existed carries no launch token. Name
  # the plain append it can still use rather than leaving it with no report.
  printf 'fm-task-status: refused: this launch carries no FM_TASK_LAUNCH (started by an earlier version).\n' >&2
  # shellcheck disable=SC2016 # The $(date) is literal text for the worker to run.
  printf 'fm-task-status: append the line directly instead: echo "%s [at=$(date +%%s)]: <note>" >> %q\n' "$VERB" "$STATUS_FILE" >&2
  exit 3
fi
[ -n "$GEN" ] && [ "$FM_TASK_LAUNCH" = "$GEN" ] || refuse 3 "refused: this is an earlier launch of '$TASK' (a newer launch replaced it); stop and leave reporting to the current one"

KIND=$(awk -F= '$1 == "kind" { sub(/^[^=]*=/, ""); print; exit }' "$META" 2>/dev/null) || KIND=

# Decision rules against the task's current open set. A writer that does not
# take the task record's lock (an older brief's recipe, firstmate's own lines)
# can still append while the rules are checked, so the status file's size is
# read before them and again just before the append, and any change runs the
# rules again over what it added.
status_size() { if [ -e "$STATUS_FILE" ]; then wc -c < "$STATUS_FILE" | tr -d ' '; else printf 0; fi; }
check_decision_rules() {
if [ "$VERB" = 'done' ] || [ "$VERB" = failed ] || [ "$VERB" = "$RESOLVE" ]; then
  OPEN=$(status_open_decisions "$STATUS_FILE" "$KIND")
fi
if [ "$VERB" = "$RESOLVE" ]; then
  want=${KEY:-default}
  found=0
  while IFS=$'\t' read -r okey _; do
    [ "$okey" = "$want" ] && found=1
  done <<EOF
$OPEN
EOF
  [ "$found" = 1 ] || refuse 2 "nothing to resolve: decision '$want' is not open for '$TASK'"
fi
if [ "$VERB" = 'done' ] || [ "$VERB" = failed ]; then
  own=
  while IFS=$'\t' read -r okey _; do
    [ -n "$okey" ] || continue
    _fm_decision_key_own "$okey" && own="${own:+$own, }$okey"
  done <<EOF
$OPEN
EOF
  [ -z "$own" ] || refuse 2 "$VERB would close open decision(s): $own; get the answer, or record '$RESOLVE --key <key>' for each, first"
fi
}

HEAD=$VERB
[ -z "$KEY" ] || HEAD="$HEAD [key=$KEY]"
[ -z "$ON" ] || HEAD="$HEAD [on=$ON]"
[ -z "$WAIT" ] || HEAD="$HEAD [wait=job]"
# A completion this command writes closes only the task's own decisions
# (bin/fm-classify-lib.sh FM_CLASSIFY_CLOSES_OWN_TAG); one without the tag keeps
# the older meaning, so history written before it folds as it always did.
case "$VERB" in 'done'|failed) HEAD="$HEAD $FM_CLASSIFY_CLOSES_OWN_TAG" ;; esac
BODY=$NOTE
[ -z "$UNTIL" ] || BODY="$BODY until $UNTIL"
EPOCH=$(date +%s) || refuse 1 "cannot read the clock; nothing written"
case "$EPOCH" in ''|*[!0-9]*) refuse 1 "cannot read the clock; nothing written" ;; esac
LINE="$HEAD [at=$EPOCH]: $BODY"

[ ! -L "$STATUS_FILE" ] || refuse 1 "the status file is a symlink; nothing written"
checked=0
while :; do
  size=$(status_size)
  check_decision_rules
  case "${FM_TASK_STATUS_TEST_DELAY_BEFORE_APPEND:-0}" in 0|''|*[!0-9]*) ;; *) sleep "$FM_TASK_STATUS_TEST_DELAY_BEFORE_APPEND" ;; esac
  [ "$(status_size)" != "$size" ] || break
  checked=$((checked + 1))
  [ "$checked" -lt 5 ] || refuse 1 "the status file kept changing while the line was checked; nothing written, so run the command again"
done
# One write of one newline-ended line to an append-only file.
printf '%s\n' "$LINE" >> "$STATUS_FILE" || refuse 1 "could not append to $STATUS_FILE; nothing written"
trap - EXIT
fm_lock_release "$META_LOCK"
printf 'recorded: %s\n' "$LINE"

notify_failed=
if [ -e "$CONFIG/fleet-ledger" ]; then
  "${FM_TASK_STATUS_LEDGER:-$SCRIPT_DIR/fm-fleet-ledger.sh}" appended "$CONFIG" "$STATUS_FILE" >/dev/null 2>&1 \
    || notify_failed="fleet ledger"
fi
# shellcheck source=bin/fm-watch-doorbell.sh
. "$SCRIPT_DIR/fm-watch-doorbell.sh"
if fm_watcher_fast_wake_enabled "$CONFIG"; then
  "${FM_TASK_STATUS_DOORBELL:-$SCRIPT_DIR/fm-watch-doorbell.sh}" "$STATE" "$CONFIG" >/dev/null 2>&1 \
    || notify_failed="${notify_failed:+$notify_failed and }doorbell"
fi
if [ -n "$notify_failed" ]; then
  printf 'fm-task-status: the line is recorded, but the %s did not run; the watcher picks it up on its next scan, so do not report it again.\n' "$notify_failed" >&2
fi
exit 0
