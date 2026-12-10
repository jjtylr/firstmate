#!/usr/bin/env bash
# fm-claude-limits.sh - the Claude limits gate: measure, and keep the gate file.
#
# Usage:
#   fm-claude-limits.sh tick
#
# The gate answers one question for this home: may a new Claude build start?
# docs/configuration.md "Several Claude accounts" owns the account list it reads;
# bin/fm-claude-limits-lib.sh owns the decision rules and the read side
# (fm_claude_limits_gate), which every other script uses instead of this file.
#
# tick
#   The watcher (bin/fm-watch.sh) runs one tick about once a minute as its own
#   detached job, bounded by FM_CLAUDE_LIMITS_TICK_TIMEOUT. A home with no
#   config/claude-accounts reads nothing, writes nothing, and exits 0. Before
#   the gate file's next_check_at the tick reads nothing and writes nothing.
#   Otherwise, under the home-local lock state/.claude-limits.lock (a tick that
#   finds it held exits 0), it measures every declared account with
#   bin/fm-claude-account-quota.sh, runs each account's launch sign-in check
#   (fm_worker_account_check, the check a launch makes; a check that times out
#   counts as not finished rather than as ineligible), decides low, ok, or
#   unknown with fm_claude_limits_decide, and rewrites the gate file whole.
#
#   Rhythm: the next read is FM_CLAUDE_LIMITS_RECHECK_SECONDS (900) later, or
#   300 seconds later while any known reset passed within the last hour, and
#   never later than the next known reset still to come, so the first read
#   after a reset happens at it. FM_CLAUDE_LIMITS_NOW moves the clock for tests.
#
#   Episodes: entering low with no episode open opens one (episode + 1,
#   low_since = now); ok closes it (low_since = null). An unknown reading leaves
#   an open episode open. A tick that reads unknown appends one
#   `check: claude-limits` wake for this home's firstmate, once per run of
#   unknown readings: unknown_told remembers it until a low or ok reading.
#
# state/claude-limits.json, written atomically (a unique temporary file in
# state/, then a rename) and only by the tick:
#   {state: low|ok|unknown, why, reset, best,
#    accounts: [{account, remaining, resetsAt, read_at, error, eligible}],
#    low_since, next_check_at, checked_at, episode, notice, unknown_told}
# Times are epoch seconds except reset and resetsAt (UTC ISO 8601). why names
# the reason for unknown; reset is the earliest reset while low; best is the
# highest remaining percentage measured on a launch-eligible account. An
# account whose new reading carries no reset keeps its last known resetsAt.
# notice is kept as the last tick left it.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE choose the home;
# FM_CLAUDE_LIMITS_LINE (15), FM_CLAUDE_LIMITS_RECHECK_SECONDS (900), and
# FM_CLAUDE_LIMITS_NOW tune the tick. The sign-in check runs `claude` from PATH.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GATE_FILE="$STATE/claude-limits.json"
GATE_LOCK="$STATE/.claude-limits.lock"
RECHECK=${FM_CLAUDE_LIMITS_RECHECK_SECONDS:-900}
case "$RECHECK" in '' | *[!0-9]* | 0) RECHECK=900 ;; esac
AFTER_RESET=300

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

case "${1:-}:$#" in
  tick:1) ;;
  -h:1 | --help:1 | help:1) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

# A plain home: no read, no file, no output.
[ -e "$CONFIG/claude-accounts" ] || exit 0
[ -d "$STATE" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-claude-limits-lib.sh
. "$SCRIPT_DIR/fm-claude-limits-lib.sh"

NOW=${FM_CLAUDE_LIMITS_NOW:-$(date +%s)}

# previous_gate: the last gate file as one JSON object, else {}.
previous_gate() {
  local out
  out=$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else {} end' "$GATE_FILE" 2>/dev/null) || out='{}'
  printf '%s\n' "$out"
}

# due <gate-json>: succeed when the gate's next check has come.
due() {
  jq -e --argjson now "$NOW" '(.next_check_at | numbers) as $n | $now < $n | not' <<< "$1" >/dev/null 2>&1 && return 0
  # No usable next_check_at reads as due.
  jq -e '(.next_check_at | type) == "number"' <<< "$1" >/dev/null 2>&1 && return 1
  return 0
}

PREV=$(previous_gate)
due "$PREV" || exit 0

LOCK_HELD=0
TMP=
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
cleanup() {
  [ -z "$TMP" ] || rm -f -- "$TMP" 2>/dev/null || true
  [ "$LOCK_HELD" -eq 0 ] || fm_lock_release "$GATE_LOCK" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
fm_lock_try_acquire "$GATE_LOCK" >/dev/null 2>&1 || exit 0
LOCK_HELD=1
# Another tick may have run while this one waited to start.
PREV=$(previous_gate)
due "$PREV" || exit 0

# Measure. A report that fails as a whole is one unreadable reading.
if report=$(FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-claude-account-quota.sh" 2>&1); then
  readings=$(printf '%s\n' "$report" | fm_claude_limits_readings "$NOW") || readings=
else
  readings=
fi
if ! jq -e 'type == "array"' <<< "${readings:-null}" >/dev/null 2>&1; then
  why=$(printf '%s' "${report:-the account report failed}" | tr '\n' ' ' | cut -c1-200)
  readings=$(jq -cn --arg why "$why" --argjson now "$NOW" '[{account: "*", remaining: null, resetsAt: null, read_at: $now, error: $why}]')
fi

# Sign-in checks, one per declared account. The `*` reading (no report at
# all) has no account to check and counts as eligible, so it reads unknown.
eligibility='{}'
if listed=$(fm_worker_account_list claude "$CONFIG" 2>/dev/null); then
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    root=$entry
    if [ "$entry" = ordinary ] || fm_worker_account_is_op_ref "$entry"; then root=; fi
    if err=$(fm_worker_account_check claude "$entry" "$root" claude 2>&1 >/dev/null); then
      verdict=true
    elif [[ "$err" == *"timed out"* ]]; then
      verdict=null
    else
      verdict=false
    fi
    eligibility=$(jq -c --arg a "$entry" --argjson v "$verdict" '. + {($a): $v}' <<< "$eligibility")
  done <<< "$listed"
fi
readings=$(jq -c --argjson e "$eligibility" '
  map(.account as $a | . + {eligible: (if $a == "*" then true elif $e | has($a) then $e[$a] else null end)})
' <<< "$readings")

previous_accounts=$(jq -c '.accounts // [] | if type == "array" then . else [] end' <<< "$PREV")
decision=$(fm_claude_limits_decide "$readings" "$previous_accounts" "$NOW") ||
  decision='{"state":"unknown","why":"the decision could not run","reset":null,"best":null}'

gate=$(jq -c -n --argjson prev "$PREV" --argjson d "$decision" --argjson r "$readings" \
  --argjson pa "$previous_accounts" --argjson now "$NOW" \
  --argjson recheck "$RECHECK" --argjson after "$AFTER_RESET" '
  def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null)
    elif type == "number" then . else null end;
  # Each account keeps its last known reset when the new reading has none.
  [$r[] | .account as $a |
    if .resetsAt == null then
      . + {resetsAt: ([$pa[] | select(.account == $a) | .resetsAt | strings] | first)}
    else . end] as $accounts |
  [$accounts[] | .resetsAt | epoch | numbers] as $resets |
  (if any($resets[]; . <= $now and . > $now - 3600) then $now + $after else $now + $recheck end) as $next |
  ([$resets[] | select(. > $now)] | min) as $upcoming |
  (if $upcoming != null and $upcoming < $next then $upcoming else $next end) as $next |
  ([$prev.low_since | numbers] | first) as $low_since |
  (($prev.episode | numbers) // 0) as $episode |
  {state: $d.state, why: $d.why, reset: $d.reset, best: $d.best,
   accounts: $accounts,
   low_since: (if $d.state == "low" then ($low_since // $now)
               elif $d.state == "ok" then null
               else $low_since end),
   next_check_at: $next,
   checked_at: $now,
   episode: (if $d.state == "low" and $low_since == null then $episode + 1 else $episode end),
   notice: ($prev.notice // null),
   unknown_told: (if $d.state == "unknown" then ($prev.unknown_told == true) else false end)}
')

tell_unknown=0
if jq -e '.state == "unknown"' <<< "$gate" >/dev/null && ! jq -e '.unknown_told == true' <<< "$gate" >/dev/null; then
  tell_unknown=1
  gate=$(jq -c '.unknown_told = true' <<< "$gate")
fi

# The wake goes first, so a tick that dies before its write repeats the wake
# rather than losing it.
if [ "$tell_unknown" -eq 1 ]; then
  why=$(jq -r '.why' <<< "$gate")
  fm_wake_append check "claude-limits:unknown:$NOW" \
    "check: claude-limits cannot read this home's Claude limits ($why); builds start as usual until a reading can be trusted" \
    2>/dev/null || true
fi

TMP=$(umask 077; mktemp "$STATE/.claude-limits.json.XXXXXX") || exit 1
printf '%s\n' "$gate" > "$TMP" || exit 1
mv -f -- "$TMP" "$GATE_FILE" || exit 1
TMP=
exit 0
