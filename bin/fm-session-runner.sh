#!/usr/bin/env bash
# fm-session-runner.sh - run this home's session-by-session builds.
#
# Usage: fm-session-runner.sh tick
#        fm-session-runner.sh report <task-id>
#        fm-session-runner.sh review <task-id> <findings-file> [--spec <issue-url>] [--area <area>] [--review <reviewer-task>]...
#        fm-session-runner.sh check <task-id> <session> <item> <base-rev> <tip-rev> [<spec-file> [<recheck-copy>]]
#        fm-session-runner.sh fix-check <task-id>
#        fm-session-runner.sh fix-ruling <task-id> <ruling-file>
#        fm-session-runner.sh escalate <task-id>
#        fm-session-runner.sh proof <task-id>
#        fm-session-runner.sh spec-accept <task-id>
#        fm-session-runner.sh climb <task-id>
#        fm-session-runner.sh looked <task-id>
#        fm-session-runner.sh go-on <task-id> --stop <session> [--sessions <n>]
#        fm-session-runner.sh ask <task-id> <stop-session>
#
# tick is one pass: the watcher (bin/fm-watch.sh) starts one detached pass at
# most every FM_SESSION_RUNNER_TICK_SECS (default 60) seconds, and a pass that
# finds another still running exits at once. For each ship task opted in by
# the line bin/fm-brief.sh --session-by-session writes, it closes a stopped
# session and starts the next fresh one through bin/fm-control.sh relaunch, or
# stops the run at its stop rule and appends one `check: session-runner` wake.
# bin/fm-session-runner-lib.sh owns the rules and records;
# docs/configuration.md "Session-by-session builds" owns the opt-in, the spec
# lines, and the caps, and "Climbs" there owns a climb's.
# A secondmate's home runs its own builds from its own watcher, because every
# path here resolves from FM_HOME.
#
# report prints a run's summary (sessions, models, hours, tokens, items passed
# and reopened, quick checks, review rounds, then one row per item and one per
# session) from data/<task-id>/sessions.jsonl.
#
# review hands one review round's findings to a finished run: <findings-file>
# holds one `- ` line per finding, `- critical: ...` for a correctness,
# security, or data-loss one, in round two `- partial: ...` for one of round
# one's fixes found only partly done (critical too when round one had a
# critical finding), `- partial: critical: ...` in either order for a partly
# done fix that is critical, which is checked as critical whatever round one
# had, and indented lines continue the finding
# above; a file that says only `No findings.` records a clean round. Round one's findings all become the checklist a fresh session fixes;
# round two's critical and partial findings do, and the rest are filed as
# `bug` issues with gh-axi on the spec's tracker (--spec, else the brief's
# `Spec:` line) with the spec's Area (--area, else the brief's `Area:` line).
# A planned build's round two holding a partial finding runs its fix sessions
# one model up from the spec's builder, when the spec names one. A third round
# is refused, and so is a second at the light review level (bin/fm-moves.sh level). It prints what it did and exits 1 with the reason when the round
# cannot be taken. Any other finished ship build, spec build or not, takes the
# same command: its round is recorded and its checklist written, and the
# command delivers that checklist to the worker as one message in its steering
# inbox. A round is one list: --review <reviewer-task>, given once per review,
# names the reviews whose findings the file holds, and must name every review
# of the round not yet handed over; without it, the one review
# of that build and round whose findings are not yet handed over
# (bin/fm-review-proof-lib.sh), and two or more such reviews are refused until
# each is named. One review's findings are handed over once, and a review of a
# round already handed over is refused, naming that round's handover.
# A handover cut off part way keeps the build held from merging; run it again
# with the same findings file to finish that same round
# (bin/fm-review-proof-lib.sh "THE HANDOVER").
#
# check is the detached quick check a pass starts for each item a session
# passes; it writes data/<task-id>/quick-checks/s<session>-<item>.json. A pass
# gives it the spec copy the session was given, and for an item whose words
# changed the new copy and its number, which names the result
# s<session>-<item>-recheck-<copy>.json.
#
# fix-check checks the fixes of the last review round's critical findings at the
# pull request's head with a fresh reviewer (bin/fm-fix-check-lib.sh owns the
# check, its record, and what a pass and a failure do). A pass run detached
# finishes the run; firstmate runs it for a spec build run as one
# conversation. It prints what it decided, and exits 1 with the reason when
# the check could not run, is not due, or the build already stopped.
#
# fix-ruling records the spec's architect's ruling on some of those findings,
# deferred to another issue or settled, wholly or in part, as a file every
# later fix check of that round reads by itself (bin/fm-fix-check-lib.sh
# "A RULING" owns the file's lines, what it excuses, and the one more check a
# new ruling with proven authority grants). It exits 1 with the reason, storing nothing, when the
# ruling is refused.
#
# escalate sends, once more and at once, a stopped fix check's question to its
# architect that is not yet delivered (bin/fm-fix-check-lib.sh "ESCALATION"),
# with the same question id, and records its delivery; it prints the record's
# delivery state and exits 1 while it is still not delivered.
#
# proof prints, without changing anything, one Fixed, Accepted or Blocked line
# per critical finding of the build's checked review round at its pull
# request's current head, as the merge check judges them
# (bin/fm-review-proof-lib.sh "THE VERDICT"), then where the evidence is kept.
# It exits 0 when every finding is Fixed or Accepted or no check is asked
# for, 1 when any is Blocked.
#
# spec-accept answers a build held because its spec's Build shape line or
# Done-when numbering changed (bin/fm-spec-snapshot-lib.sh "STOP CASES"): it
# reads the spec once more and makes that line and numbering the ones the build
# expects, so the next pass closes the decision and starts the session. It
# exits 1 with the reason when the task takes no spec copy or the read fails.
#
# climb is the detached step a pass starts for a climb task: under the task's
# climb lock it runs one step of the climb (bin/fm-climb-lib.sh owns the
# steps), and exits at once when another step holds the lock.
#
# looked records the captain's look at a judged climb that changes a screen
# (bin/fm-climb-judge-lib.sh "THE SCREEN ENDING"): the next pass takes its
# preview down and finishes a delivered run, so its pull request can merge. It
# exits 1 with the reason when the task's climb is not waiting for a look.
#
# go-on is the answer "go on" from the spec's architect to a build stopped
# where only its plan can fix it (three empty sessions, the token limit, a plan
# never complete, or a spec naming no model an item needs); the question the
# runner sent carries this line to paste. Under the runner's lock it sets the
# run going and starts nothing itself: the next pass starts the session after
# the same limits gate, holds, and spec read. The count of sessions that
# finished nothing starts again, so the step-up is renewed (a step-up a token
# stop kept is given by the next session), and the token limit becomes the
# tokens used so far plus max-tokens. No session or hours limit remains, so no
# number is needed; a `--sessions <n>` still given is accepted and ignored. It
# exits 1 with the reason, changing nothing, when the run is not stopped,
# stopped where firstmate must act, a climb, or <session> is not its latest
# stop, so a late or repeated answer does nothing. The other answers: "the
# spec must change" goes to the architect with `tell --ask`, and once the issue
# is changed, spec-accept takes a changed shape or numbering, then go-on;
# "leave it stopped" needs nothing, the branch is kept and nothing merges.
#
# ask is the detached step a pass starts when it stops a build where only its
# plan can fix it: it sends only that stop's question to the spec's architect,
# with a 60-second limit, and records whether it was sent; the next pass tells
# firstmate, and moves the wait to firstmate when it was not sent or the step
# died (bin/fm-session-runner-lib.sh "STOPS").
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, and
# FM_DATA_OVERRIDE resolve the home as the other bin/ scripts do. tick,
# check, climb, and ask print nothing and exit 0; report exits 0; a usage error exits 2.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  echo "usage: fm-session-runner.sh tick | report <task-id> | review <task-id> <findings-file> [--spec <issue-url>] [--area <area>] [--review <reviewer-task>]... | check <task-id> <session> <item> <base-rev> <tip-rev> [<spec-file> [<recheck-copy>]] | fix-check <task-id> | fix-ruling <task-id> <ruling-file> | escalate <task-id> | proof <task-id> | spec-accept <task-id> | climb <task-id> | looked <task-id> | go-on <task-id> --stop <session> [--sessions <n>] | ask <task-id> <stop-session>" >&2
  exit 2
}

case "${1:-}:$#" in
  tick:1) ;;
  report:2 | go-on:4 | go-on:6 | review:[3-9] | review:[1-9][0-9] | check:[6-8] | fix-check:2 | fix-ruling:3 | escalate:2 | proof:2 | spec-accept:2 | climb:2 | looked:2 | ask:3) ;;
  *) usage ;;
esac
[ "$1" = tick ] || case "$2" in '' | */* | .*) usage ;; esac
if ! command -v jq >/dev/null 2>&1 || [ ! -d "$STATE" ]; then
  case "$1" in review | looked | spec-accept | fix-check | fix-ruling | escalate | proof | go-on) ;; *) exit 0 ;; esac
  echo "error: $1 needs jq and this home's state directory ($STATE)" >&2
  exit 1
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-session-runner-lib.sh
. "$SCRIPT_DIR/fm-session-runner-lib.sh"
# shellcheck source=bin/fm-climb-lib.sh
. "$SCRIPT_DIR/fm-climb-lib.sh"
# shellcheck source=bin/fm-climb-judge-lib.sh
. "$SCRIPT_DIR/fm-climb-judge-lib.sh"

case "$1" in
  report)
    fm_session_runner_report "$DATA" "$STATE" "$2"
    exit 0
    ;;
  review)
    id=$2 file=$3 spec='' area='' reviewer=''
    shift 3
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --spec) [ "$#" -ge 2 ] || usage; spec=$2; shift 2 ;;
        --area) [ "$#" -ge 2 ] || usage; area=$2; shift 2 ;;
        --review) [ "$#" -ge 2 ] || usage; case "$2" in '' | *[[:space:]]*) usage ;; esac; reviewer="${reviewer:+$reviewer }$2"; shift 2 ;;
        *) usage ;;
      esac
    done
    [ -f "$file" ] || { echo "error: no findings file at $file" >&2; exit 1; }
    # shellcheck source=bin/fm-quota-axi-lib.sh
    . "$SCRIPT_DIR/fm-quota-axi-lib.sh"
    [ -f "$STATE/$id.meta" ] || { echo "error: no task $id in this home" >&2; exit 1; }
    LOCK="$STATE/.session-runner.lock"
    fm_lock_acquire_wait_bounded "$LOCK" 120 || { echo "error: a session-runner pass held its lock for two minutes; try again" >&2; exit 1; }
    trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
    fm_session_runner_review "$CONFIG" "$STATE" "$DATA" "$STATE/$id.meta" "$id" "$file" "$spec" "$area" "$(date +%s)" "$reviewer"
    exit $?
    ;;
  go-on)
    id=$2 stop='' more=''
    shift 2
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --stop) stop=$2; shift 2 ;;
        --sessions) more=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    case "$stop" in '' | *[!0-9]*) usage ;; esac
    case "$more" in '' | [1-9]*) ;; *) usage ;; esac
    case "$more" in *[!0-9]*) usage ;; esac
    [ -f "$STATE/$id.meta" ] || { echo "error: no task $id in this home" >&2; exit 1; }
    LOCK="$STATE/.session-runner.lock"
    fm_lock_acquire_wait_bounded "$LOCK" 120 || { echo "error: a session-runner pass held its lock for two minutes; try again" >&2; exit 1; }
    trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
    if ! out=$(fm_session_runner_go_on "$CONFIG" "$STATE" "$DATA" "$id" "$stop" "$more" "$(date +%s)"); then
      echo "error: $out" >&2
      exit 1
    fi
    printf '%s\n' "$out"
    exit 0
    ;;
  ask)
    case "$3" in '' | *[!0-9]*) usage ;; esac
    [ -f "$STATE/$2.meta" ] || exit 0
    fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" "$2" "$3" || true
    exit 0
    ;;
  climb)
    [ -f "$STATE/$2.meta" ] || exit 0
    fm_climb_locked_step "$CONFIG" "$STATE" "$DATA" "$2" "$(date +%s)" >/dev/null || true
    exit 0
    ;;
  looked)
    if ! why=$(fm_climb_looked "$STATE" "$2"); then echo "error: $why" >&2; exit 1; fi
    echo "the captain's look at $2 is recorded; the next pass takes its preview down and finishes a delivered climb"
    exit 0
    ;;
  check)
    # shellcheck source=bin/fm-quota-axi-lib.sh
    . "$SCRIPT_DIR/fm-quota-axi-lib.sh"
    [ -f "$STATE/$2.meta" ] || exit 0
    case "$3" in '' | *[!0-9]*) usage ;; esac
    fm_session_runner_config "$CONFIG" || true
    case "${8:-}" in *[!0-9]*) usage ;; esac
    fm_session_runner_check "$CONFIG" "$STATE" "$DATA" "$STATE/$2.meta" "$2" "$3" "$4" "$5" "$6" "${7:-}" "${8:-}" || true
    exit 0
    ;;
  fix-check)
    # shellcheck source=bin/fm-quota-axi-lib.sh
    . "$SCRIPT_DIR/fm-quota-axi-lib.sh"
    [ -f "$STATE/$2.meta" ] || { echo "error: no task $2 in this home" >&2; exit 1; }
    fm_session_runner_config "$CONFIG" || true
    fm_fix_check_run "$CONFIG" "$STATE" "$DATA" "$STATE/$2.meta" "$2" "$(date +%s)"
    exit $?
    ;;
  fix-ruling)
    [ -f "$STATE/$2.meta" ] || { echo "error: no task $2 in this home" >&2; exit 1; }
    _fm_fc_locked "$STATE" fm_fix_check_rule "$CONFIG" "$STATE" "$DATA" "$2" "$3"
    exit $?
    ;;
  escalate)
    [ -f "$STATE/$2.meta" ] || { echo "error: no task $2 in this home" >&2; exit 1; }
    [ "$(fm_fix_check_get "$STATE" "$2" state)" = stopped ] && [ -n "$(fm_fix_check_get "$STATE" "$2" escalation)" ] \
      || { echo "error: $2 has no stopped fix check with a question to send" >&2; exit 1; }
    _fm_fc_locked "$STATE" fm_fix_check_escalate "$CONFIG" "$STATE" "$DATA" "$STATE/$2.meta" "$2" force || exit 1
    if [ -n "$(fm_fix_check_get "$STATE" "$2" escalation_sent)" ]; then
      echo "$(fm_fix_check_get "$STATE" "$2" escalation) is delivered to $(fm_fix_check_get "$STATE" "$2" escalation_to)"
      exit 0
    fi
    echo "error: $(fm_fix_check_get "$STATE" "$2" escalation) is still not delivered: $(fm_fix_check_get "$STATE" "$2" escalation_failed)" >&2
    exit 1
    ;;
  proof)
    [ -f "$STATE/$2.meta" ] || { echo "error: no task $2 in this home" >&2; exit 1; }
    url=$(fm_meta_get "$STATE/$2.meta" pr)
    head=
    [ -z "$url" ] || head=$(fm_run_timed 60 gh pr view "$url" --json headRefOid --jq .headRefOid 2>/dev/null) || head=
    printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' || head=
    out=$(fm_review_proof_verdict "$CONFIG" "$STATE" "$DATA" "$2" "$STATE/$2.meta" "$url" "$head") && rc=0 || rc=1
    printf '%s at %s:\n' "$2" "${head:-(head unread)}"
    printf '%s\n' "$out" | sed 's/^/  /'
    printf 'evidence: %s/review-links.jsonl, %s/%s/review-<n>.md, %s/%s/fix-check/, %s/%s/fix-ruling, %s/%s.fix-check\n' \
      "$DATA" "$DATA" "$2" "$DATA" "$2" "$DATA" "$2" "$STATE" "$2"
    exit "$rc"
    ;;
  spec-accept)
    id=$2
    [ -f "$STATE/$id.meta" ] || { echo "error: no task $id in this home" >&2; exit 1; }
    ref=$(fm_meta_get "$STATE/$id.meta" spec)
    brief=$(fm_session_runner_brief "$DATA" "$id") || brief=
    fm_spec_snapshot_applies "$brief" "$ref" \
      || { echo "error: $id is not a spec build of a tracker issue, so it takes no spec copy" >&2; exit 1; }
    LOCK="$STATE/.session-runner.lock"
    fm_lock_acquire_wait_bounded "$LOCK" 120 || { echo "error: a session-runner pass held its lock for two minutes; try again" >&2; exit 1; }
    trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
    fm_spec_snapshot_pending "$DATA" "$id" "$ref" wait \
      || { echo "error: $ref could not be read from its tracker; nothing changed" >&2; exit 1; }
    fm_spec_snapshot_baseline_set "$DATA" "$id" "$DATA/$id/spec/pending.md" \
      || { echo "error: could not record what $id's build expects of its spec" >&2; exit 1; }
    echo "$id's build now expects $ref as it stands: Build shape '$(sed -n 's/^shape=//p' "$DATA/$id/spec/baseline")', Done-when items $(sed -n 's/^items=//p' "$DATA/$id/spec/baseline"); the next pass goes on"
    exit 0
    ;;
esac

LOCK="$STATE/.session-runner.lock"
fm_lock_try_acquire "$LOCK" || exit 0
trap 'fm_lock_release "$LOCK" >/dev/null 2>&1 || true' EXIT
fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" || true
exit 0
