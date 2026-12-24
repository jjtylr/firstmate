#!/usr/bin/env bash
# fm-claude-limits.sh - the Claude limits gate: measure, and keep the gate file.
#
# Usage:
#   fm-claude-limits.sh tick
#   fm-claude-limits.sh status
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
#   unknown with fm_claude_limits_decide under the rule in force (each reading
#   timed by its provider snapshot's observation, on the tick's one clock,
#   which it hands the report as FM_ACCOUNT_QUOTA_NOW)
#   (fm_claude_limits_rule: the standing rule, each account's floor from the
#   Bridge, or a dated config/claude-limits-exception while it is in force),
#   and rewrites the gate file whole.
#
#   Floors: every tick of a home with config/claude-accounts, before anything
#   else and before next_check_at too, reads the Bridge's floors with
#   `bin/fm-bridge-chat.py floors` (its FLOORS), bounded to 5 seconds, and
#   rewrites state/claude-limits-floors.json:
#     {version: 1, revision, ids, floors, read_at, tried_at, error}
#   ids ({<account id>: <percentage>}, matched first), floors (by the Bridge's
#   key, {<account entry>: <percentage>}), revision and read_at are the last
#   good read and are kept as they were when a read fails, the Bridge names no
#   address, or it answers a revision this home does not know; tried_at is the
#   latest attempt and error why it failed (null when it did not). With no good
#   read ever, floors is null and every account's line is 15; a home that names
#   no Bridge and never read one writes no floors file. A floor that
#   changed changes the rule's key, so the next tick judges the stored
#   readings again under it (Rule boundaries, below). A tick whose clock is
#   behind the file's tried_at (an overlapping, older tick) leaves it as it is.
#   fm_claude_limits_floors owns how a floor finds its account.
#
#   Rule boundaries: when the gate file was decided under a rule other than the
#   one in force (its rule_key differs, as just after an exception is installed
#   or right after its until), a tick before next_check_at still runs, under the
#   lock: it judges the stored readings again under the rule in force, measures
#   nothing, runs no sign-in check, keeps checked_at and next_check_at, and
#   handles episodes and notices as any tick does. A dated rule file that
#   cannot be used (its error) appends one `check: claude-limits` wake per
#   distinct file content (rule_error_told remembers its checksum); the
#   standing rule applies meanwhile.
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
#   Notices: opening an episode and closing it each record one immutable
#   notice in the gate file, {key, kind: open|close, text, at}, with key
#   `limits:<home>:<episode>:<kind>`, and hand it to bin/fm-bridge-chat.py
#   `notice --key <key>` for this home's lead chat. <home> is config/bridge-chat's
#   lead= when set, else the home folder's name. Texts, in Central time:
#     open:  <home>'s builds are waiting: every Claude account it can start a
#            build on has under <line> of the week left. New builds and new
#            sessions wait until the limit resets, about <Central time>; builds
#            already running keep going.
#     close: <home>'s Claude limits are back (<best>% left). <k> builds that
#            were waiting may start again.
#     close while a temporary rule with holds=no is in force:
#            <home>'s builds no longer wait on Claude limits: a temporary rule
#            lets them start whatever the accounts have left, until about
#            <Central time of until>. <k> builds that were waiting may start
#            again.
#   <line> is the line of the rule in force (`15%`), or `its floor` when the
#   accounts' lines differ.
#   <k> counts state/claude-limits-blocked/ (one empty file per task the session
#   runner held at a session boundary); the tick empties that folder when an
#   episode opens and again after the close notice is recorded. Each also
#   appends one `check: claude-limits` wake (key claude-limits:<kind>:<episode>,
#   skipped while that key is still queued). Nothing is said for an unknown
#   reading, a moved reset, or another refused start in the same episode.
#   An episode also closes, whatever the readings say, on the first tick under
#   a rule that lets no low reading hold (holds=no), so a wait the rule lifted
#   never outlives it and the next low after that rule ends opens a new
#   episode with its own open notice. When that episode's open notice was never
#   handed over (notice_state pending), its notice_state becomes superseded and
#   no close notice is made: the captain hears of neither; firstmate still gets
#   the close wake.
#   notice_state records the delivery: pending until handed over, then what
#   `notice --key` printed (queued, sent, refused <why>, or unsent <why> for a
#   home with no config/bridge-chat), or superseded (above). While it reads pending or queued every
#   tick hands the notice over again, before next_check_at too (the one thing
#   an early tick does; it writes nothing then), which restarts a sender that
#   gave up after 30 minutes of failure; the key keeps it from being queued
#   twice. Delivery is at least once, rarely twice (bin/fm-bridge-chat.py
#   "KEYED NOTICES").
#
# status
#   Prints, from the gate file, config/claude-accounts, the dated rule file and
#   the clock only, what fm_claude_limits_gate answers a start now, the rule in
#   force (kind, until, line, whether a low reading holds, any fault in the
#   rule file), where the floors come from (the latest read, the last good
#   read after a failed one, or 15 with no good read ever), the gate's state, the code commit the last tick ran, when it was
#   last checked and is next due, the episode and its last notice, and each
#   declared account's last reading (remaining percentage, reset, the reading's
#   age, whether it can launch, any error, its evidence, and its line with
#   where it came from). It is cached-only: it calls no
#   quota-axi, reads no 1Password entry or Keychain, makes no request, takes
#   no lock and writes nothing. A home with no config/claude-accounts says the
#   gate is off. Exits 0.
#
# state/claude-limits.json, written atomically (a unique temporary file in
# state/, then a rename) and only by the tick:
#   {version: 1, state: low|ok|unknown, why, reset, best, best_account,
#    accounts: [{account, id, remaining, resetsAt, read_at, observed_at,
#                evidence, error, eligible}],
#    low_since, next_check_at, checked_at, episode, notice, notice_state,
#    unknown_told, rule, rule_key, code, rule_error_told}
# version, best_account, rule, code and each account's id, observed_at and
# evidence are the published contract the Bridge reads; docs/configuration.md
# "Bridge contract" owns their meaning, and every other field keeps the meaning
# it had before them, so an older reader reads a new file unchanged. rule is
# fm_claude_limits_rule's object plus home (the notices' <home>) and scope,
# with floors keyed by each read account's safe id instead of its entry;
# code is the short commit of this code root, or null when git cannot say.
# fm_claude_limits_evidence fills each account's id, observed_at and evidence.
# Times are epoch seconds except reset and resetsAt (UTC ISO 8601). why names
# the reason for unknown; reset is the earliest reset while low; best is the
# highest remaining percentage measured on a launch-eligible account. An
# account whose new reading carries no reset keeps its last known resetsAt.
# notice and notice_state are kept as the last tick left them until the next
# episode opens or closes. rule.key (and rule_key, the same value) is the key of
# the rule the state was decided under; a file with neither counts as
# `standing:15`, and a reader whose rule in force has another key decides again
# rather than trusting state.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE choose the home;
# state/claude-limits-floors.json is written atomically, only by the tick, and
# read through fm_claude_limits_floors; the version before floors ignores it.
#
# FM_CLAUDE_LIMITS_RECHECK_SECONDS (900) and FM_CLAUDE_LIMITS_NOW tune the
# tick; no environment variable moves the line. The sign-in check runs `claude` from PATH.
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
  tick:1 | status:1) ;;
  -h:1 | --help:1 | help:1) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

# status_report: the cached-only status view (see the header).
status_report() {
  local now declared verdict rule floors source_of line_jq
  if [ ! -e "$CONFIG/claude-accounts" ]; then
    printf 'claude-limits: off (this home has no config/claude-accounts, so no Claude start waits)\n'
    return 0
  fi
  command -v jq >/dev/null 2>&1 || { printf 'claude-limits: jq is not installed, so the gate cannot be shown\n'; return 0; }
  # shellcheck source=bin/fm-worker-account-lib.sh
  . "$SCRIPT_DIR/fm-worker-account-lib.sh"
  # shellcheck source=bin/fm-claude-limits-lib.sh
  . "$SCRIPT_DIR/fm-claude-limits-lib.sh"
  now=${FM_CLAUDE_LIMITS_NOW:-$(date +%s)}
  verdict=$(fm_claude_limits_gate "$STATE" "$CONFIG" "$now")
  declared=$(fm_worker_account_list claude "$CONFIG" 2>/dev/null) || declared=
  printf 'gate: %s\n' "$verdict"
  rule=$(fm_claude_limits_rule "$CONFIG" "$now" "$STATE")
  jq -r '
    "rule: " + (if .kind == "temporary" then "temporary until \(.until), line \(.line)%"
      else "standing, each account'"'"'s floor, \(.line)% as the fallback" end)
      + ", " + (if .holds then "a low reading holds a start" else "a low reading holds nothing" end)
      + (if .next_change and .kind == "standing" then ", a dated rule starts \(.next_change)" else "" end)
      + (if .error then "; config/claude-limits-exception is not used: \(.error)" else "" end)' <<< "$rule"
  floors=$(jq -c 'objects' "$STATE/claude-limits-floors.json" 2>/dev/null) || floors=
  jq -rn --argjson now "$now" --argjson f "${floors:-null}" '
    def ago($t): if ($t | type) != "number" then "never" else "\(($now - $t) / 60 | floor) min ago" end;
    "floors: " + if ($f.floors | type) != "object" then
        "none read from the Bridge yet" + (if $f.error then " (\($f.error))" elif $f == null then " (none tried)" else "" end)
        + ", so 15% is the fallback floor"
      elif $f.error then "the last good read, \(ago($f.read_at)); the latest read failed: \($f.error)"
      else "from the Bridge, read \(ago($f.read_at))" end'
  # line_jq: an account's line in force and where it came from, over $rule and $src.
  # shellcheck disable=SC2016 # jq variables, not shell ones.
  line_jq='def line($a): if $rule.kind == "temporary" then "line \($rule.line)% (dated rule)"
    elif ($rule.floors | has($a)) then "floor \($rule.floors[$a])% (\($src))"
    else "floor \($rule.line)% (fallback)" end;'
  source_of=$(jq -rn --argjson f "${floors:-null}" 'if ($f.floors | type) != "object" then "fallback"
    elif $f.error then "last good read" else "Bridge" end')
  if [ ! -s "$GATE_FILE" ]; then
    printf 'claude-limits: no gate file yet (the watcher'"'"'s tick has not written one)\n'
    jq -rn --arg declared "$declared" --argjson rule "$rule" --arg src "$source_of" "$line_jq"'
      $declared | split("\n")[] | select(length > 0) | "account \(.): never read; \(line(.))"'
    return 0
  fi
  jq -rs --argjson now "$now" --arg declared "$declared" --argjson rule "$rule" --arg src "$source_of" "$line_jq"'
    def ago($t): if ($t | type) != "number" then "never"
      else ($now - $t) as $d |
        if $d < 0 then "in \(-$d / 60 | floor) min"
        elif $d < 120 then "\($d) s ago"
        elif $d < 7200 then "\($d / 60 | floor) min ago"
        else "\($d / 3600 * 10 | floor / 10) h ago" end end;
    def until($t): if ($t | type) != "number" then "unknown"
      elif $t <= $now then "now" else "in \(($t - $now + 59) / 60 | floor) min" end;
    if length != 1 or (.[0] | type) != "object" then "claude-limits: the gate file is not one JSON object"
    else .[0] as $g |
      ([$g.accounts // [] | .[]? | objects]) as $accounts |
      "claude-limits: \($g.state // "none")"
        + (if $g.state == "low" then " until \($g.reset // "an unknown reset")"
           elif $g.state == "unknown" then " (\($g.why // "no reason recorded"))" else "" end)
        + (if ($g.best | type) == "number" then "; roomier account \($g.best)% left" else "" end),
      "code: \($g.code // "not recorded")",
      "checked: \(ago($g.checked_at)); next check \(until($g.next_check_at))",
      "episode: \($g.episode // 0)" + (if ($g.low_since | type) == "number" then ", open since \(ago($g.low_since))" else ", none open" end)
        + (if ($g.notice | type) == "object" then "; last notice \($g.notice.key) (\($g.notice_state // "unrecorded"))" else "" end),
      ($accounts[] |
        "account \(.account): "
        + (if (.remaining | type) == "number" then "\(.remaining)% left" else "not measured" end)
        + (if .resetsAt then ", resets \(.resetsAt)" else "" end)
        + ", read \(ago(.read_at))"
        + (if .eligible == true then ", can launch" elif .eligible == false then ", cannot launch" else ", launch check unfinished" end)
        + (if .error then ", error: \(.error)" else "" end)
        + (if .evidence then "; evidence \(.evidence)" else "" end) + "; \(line(.account))"),
      ($declared | split("\n")[] | select(length > 0) as $d |
        select([$accounts[] | .account] | index($d) | not) | "account \($d): declared, never read; \(line($d))")
    end' "$GATE_FILE" 2>/dev/null || printf 'claude-limits: the gate file is not valid JSON\n'
}

if [ "$1" = status ]; then
  status_report
  exit 0
fi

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
FLOORS_FILE="$STATE/claude-limits-floors.json"

# read_floors: read the Bridge's floors and rewrite the floors file, keeping
# the last good read when this one fails (Floors, in the header).
read_floors() {
  local out err rc prev tmp
  err=$(mktemp "$STATE/.claude-limits-floors.err.XXXXXX") || return 0
  if [ ! -e "$CONFIG/bridge-chat" ]; then
    out=; rc=3
  elif command -v python3 >/dev/null 2>&1; then
    out=$(fm_run_timed 5 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      python3 "$SCRIPT_DIR/fm-bridge-chat.py" floors 2>"$err"); rc=$?
  else
    out=; rc=1; printf 'python3 is not installed\n' > "$err"
  fi
  case "$rc" in
    0) ;;
    3) printf 'this home names no Bridge address (config/bridge-chat)\n' > "$err" ;;
    124 | 137 | 143) printf 'the Bridge did not answer within 5 seconds\n' > "$err" ;;
  esac
  prev=$(jq -c 'objects' "$FLOORS_FILE" 2>/dev/null) || prev=
  # A home that names no Bridge and never read one keeps no floors file.
  [ "$rc" -ne 3 ] || [ -n "$prev" ] || { rm -f -- "$err"; return 0; }
  tmp=$(umask 077; mktemp "$STATE/.claude-limits-floors.json.XXXXXX") || { rm -f -- "$err"; return 0; }
  if jq -cn --argjson prev "${prev:-null}" --argjson now "$NOW" --argjson rc "$rc" --arg out "$out" \
      --arg err "$(head -n 1 "$err" | cut -c1-200)" '
      ($out | try fromjson catch null) as $read |
      if (($prev.tried_at | numbers) // 0) > $now then $prev
      elif $rc == 0 and ($read.floors | type) == "object" and ($read.ids | type) == "object" then
        {version: 1, revision: $read.revision, ids: $read.ids, floors: $read.floors, read_at: $now, tried_at: $now, error: null}
      else
        {version: 1, revision: ($prev.revision // null), ids: ($prev.ids // null), floors: ($prev.floors // null),
         read_at: ($prev.read_at // null), tried_at: $now,
         error: (if $err != "" then $err else "the floors could not be read" end)}
      end' > "$tmp" 2>/dev/null; then
    mv -f -- "$tmp" "$FLOORS_FILE" || rm -f -- "$tmp"
  else
    rm -f -- "$tmp"
  fi
  rm -f -- "$err"
}
read_floors

RULE=$(fm_claude_limits_rule "$CONFIG" "$NOW" "$STATE") || RULE=$FM_CLAUDE_LIMITS_STANDING_RULE
RULE_KEY=$(jq -r '.key' <<< "$RULE")
LINE=$(jq -r 'if ([.floors[]?] | all(. == 15)) then "\(.line)%" else "its floor" end' <<< "$RULE")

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

# rule_moved <gate-json>: succeed when the gate holds readings decided under a
# rule other than the one in force now.
rule_moved() {
  jq -e --arg key "$RULE_KEY" '(.accounts | type) == "array" and (.accounts | length) > 0
    and ((.rule | objects | .key) // .rule_key // "standing:15") != $key' <<< "$1" >/dev/null 2>&1
}

BLOCKED="$STATE/claude-limits-blocked"
BRIDGE_CHAT="$SCRIPT_DIR/fm-bridge-chat.py"

# home_name: the name this home's notices use - its lead chat's roster id,
# else the home folder's name.
home_name() {
  local lead
  lead=$(sed -n 's/^[[:space:]]*lead[[:space:]]*=[[:space:]]*\([A-Za-z0-9-]*\)[[:space:]]*$/\1/p' "$CONFIG/bridge-chat" 2>/dev/null | head -n 1)
  [ -n "$lead" ] || lead=$(basename "$FM_HOME")
  printf '%s\n' "$lead"
}

# notice_pending <gate-json>: succeed when its notice still needs handing over.
notice_pending() {
  jq -e '(.notice | type) == "object" and (.notice_state == "pending" or .notice_state == "queued")' <<< "$1" >/dev/null 2>&1
}

# hand_over <gate-json>: give its notice to the chat sink; print what it said.
hand_over() {
  local key text out
  key=$(jq -r '.notice.key' <<< "$1")
  text=$(jq -r '.notice.text' <<< "$1")
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'unsent python3 is not installed\n'
    return 0
  fi
  out=$(fm_run_timed 30 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    python3 "$BRIDGE_CHAT" notice --key "$key" <<< "$text" 2>/dev/null | head -n 1) || out=
  case "$out" in
    sent | queued | 'refused '* | 'unsent '*) printf '%s\n' "$out" ;;
    *) printf 'pending\n' ;;
  esac
}

# clear_blocked: empty state/claude-limits-blocked/ of the runner's markers.
clear_blocked() {
  [ -d "$BLOCKED" ] || return 0
  find "$BLOCKED" -mindepth 1 -maxdepth 1 -type f -exec rm -f -- {} + 2>/dev/null || true
}

# write_gate <gate-json>: replace the gate file whole.
write_gate() {
  TMP=$(umask 077; mktemp "$STATE/.claude-limits.json.XXXXXX") || exit 1
  printf '%s\n' "$1" > "$TMP" || exit 1
  mv -f -- "$TMP" "$GATE_FILE" || exit 1
  TMP=
}

PREV=$(previous_gate)
if ! due "$PREV" && ! rule_moved "$PREV"; then
  # Before the next check only an undelivered notice is handed over again.
  notice_pending "$PREV" && hand_over "$PREV" >/dev/null
  exit 0
fi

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
REDECIDE=0
if ! due "$PREV"; then
  rule_moved "$PREV" || exit 0
  REDECIDE=1
fi

if [ "$REDECIDE" -eq 1 ]; then
  # The rule changed before the next check: judge the stored readings again
  # under it, measuring nothing and running no sign-in check.
  readings=$(jq -c '.accounts | [.[] | objects]' <<< "$PREV")
elif report=$(FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG FM_ACCOUNT_QUOTA_NOW=$NOW "$SCRIPT_DIR/fm-claude-account-quota.sh" 2>&1); then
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
if [ "$REDECIDE" -eq 0 ] && listed=$(fm_worker_account_list claude "$CONFIG" 2>/dev/null); then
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
[ "$REDECIDE" -eq 1 ] || readings=$(jq -c --argjson e "$eligibility" '
  map(.account as $a | . + {eligible: (if $a == "*" then true elif $e | has($a) then $e[$a] else null end)})
' <<< "$readings")

previous_accounts=$(jq -c '.accounts // [] | if type == "array" then . else [] end' <<< "$PREV")
decision=$(fm_claude_limits_decide "$readings" "$previous_accounts" "$NOW" "$RULE") ||
  decision='{"state":"unknown","why":"the decision could not run","reset":null,"best":null}'
# The published fields: each reading's id, evidence and observation time, the
# rule with this home's name, and the commit this code root runs.
readings=$(fm_claude_limits_evidence "$readings" "$previous_accounts" "$NOW" "$RULE" "$CONFIG") || exit 1
# The floors go out by safe id, so no account entry is published.
published_rule=$(jq -c --arg home "$(home_name)" --argjson r "$readings" '
  ([$r[] | select((.id | type) == "string") | {(.account): .id}] | add // {}) as $ids
  | {home: $home, scope: "account-wide"} + .
  | .floors = ([.floors // {} | to_entries[] | select($ids[.key]) | {($ids[.key]): .value}] | add // {})' <<< "$RULE")
code=$(git -C "$FM_ROOT" rev-parse --short=12 HEAD 2>/dev/null) || code=

gate=$(jq -c -n --argjson prev "$PREV" --argjson d "$decision" --argjson r "$readings" \
  --argjson pa "$previous_accounts" --argjson now "$NOW" --arg key "$RULE_KEY" --argjson redecide "$REDECIDE" \
  --argjson rule "$published_rule" --arg code "$code" --argjson holds "$(jq '.holds' <<< "$RULE")" \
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
  {version: 1,
   state: $d.state, why: $d.why, reset: $d.reset, best: $d.best,
   best_account: (if ($d.best | type) == "number" then
     ([$accounts[] | select(.evidence == "fresh" and .remaining == $d.best) | .id] | first) else null end),
   accounts: $accounts,
   low_since: (if $d.state == "low" then ($low_since // $now)
               elif $d.state == "ok" or $holds == false then null
               else $low_since end),
   next_check_at: (if $redecide == 1 then $prev.next_check_at else $next end),
   checked_at: (if $redecide == 1 then $prev.checked_at else $now end),
   rule: $rule,
   rule_key: $key,
   code: (if $code == "" then null else $code end),
   rule_error_told: ($prev.rule_error_told // null),
   episode: (if $d.state == "low" and $low_since == null then $episode + 1 else $episode end),
   notice: ($prev.notice // null),
   notice_state: ($prev.notice_state // null),
   unknown_told: (if $d.state == "unknown" then ($prev.unknown_told == true) else false end)}
')

# Opening and closing an episode: one immutable notice each.
# A rule that lets no low reading hold closes an open episode whatever the
# readings say, so a wait the rule lifted never outlives it.
transition=$(jq -r --argjson prev "$PREV" --argjson rule "$RULE" '
  ([$prev.low_since | numbers] | length > 0) as $open |
  if .state == "low" and ($open | not) then "open"
  elif (.state == "ok" or $rule.holds == false) and $open then "close"
  else "" end' <<< "$gate")
# An open notice never handed over is superseded by its episode's close: the
# wait it would announce is already over, so neither goes to the chat.
superseded=0
if [ "$transition" = close ] && jq -e '.episode as $e | .notice.kind == "open" and .notice_state == "pending"
    and (.notice.key | endswith(":\($e):open"))' <<< "$gate" >/dev/null 2>&1; then
  superseded=1
fi
if [ "$superseded" -eq 1 ]; then
  gate=$(jq -c '.notice_state = "superseded"' <<< "$gate")
  episode=$(jq -r '.episode' <<< "$gate")
  wake_key="claude-limits:close:$episode"
  if ! fm_wake_queued_keys check 2>/dev/null | grep -Fxq -- "$wake_key"; then
    fm_wake_append check "$wake_key" \
      "check: claude-limits back: Claude starts may go again before the wait notice reached the chat, so the captain is told nothing" \
      2>/dev/null || true
  fi
elif [ -n "$transition" ]; then
  home=$(home_name)
  episode=$(jq -r '.episode' <<< "$gate")
  if [ "$transition" = open ]; then
    clear_blocked
    text="$home's builds are waiting: every Claude account it can start a build on has under $LINE of the week left. New builds and new sessions wait until the limit resets, about $(fm_claude_limits_central "$(jq -r '.reset' <<< "$gate")"); builds already running keep going."
  else
    waited=$(find "$BLOCKED" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
    best=$(jq -r '.best | if type == "number" then (. * 10 | round / 10 | tostring) else "?" end' <<< "$gate")
    if jq -e '.kind == "temporary" and .holds == false' <<< "$RULE" >/dev/null; then
      text="$home's builds no longer wait on Claude limits: a temporary rule lets them start whatever the accounts have left, until about $(fm_claude_limits_central "$(jq -r '.until' <<< "$RULE")"). ${waited:-0} builds that were waiting may start again."
    else
      text="$home's Claude limits are back ($best% left). ${waited:-0} builds that were waiting may start again."
    fi
  fi
  gate=$(jq -c --arg key "limits:$(printf '%s' "$home" | tr -c 'A-Za-z0-9._-' '-'):$episode:$transition" \
    --arg kind "$transition" --arg text "$text" --argjson now "$NOW" \
    '.notice = {key: $key, kind: $kind, text: $text, at: $now} | .notice_state = "pending"' <<< "$gate")
  wake_key="claude-limits:$transition:$episode"
  if ! fm_wake_queued_keys check 2>/dev/null | grep -Fxq -- "$wake_key"; then
    if [ "$transition" = open ]; then
      wake_text="check: claude-limits low: every Claude account this home can start a build on is under $LINE, so new Claude starts wait until about $(fm_claude_limits_central "$(jq -r '.reset' <<< "$gate")"); the captain is told by chat notice"
    else
      wake_text="check: claude-limits back: Claude starts may go again ($best% left on the roomier); the captain is told by chat notice"
    fi
    fm_wake_append check "$wake_key" "$wake_text" 2>/dev/null || true
  fi
fi

tell_unknown=0
if jq -e '.state == "unknown"' <<< "$gate" >/dev/null && ! jq -e '.unknown_told == true' <<< "$gate" >/dev/null; then
  tell_unknown=1
  gate=$(jq -c '.unknown_told = true' <<< "$gate")
fi

# A dated rule file that cannot be read tells firstmate once per distinct file.
rule_error=$(jq -r '.error // empty' <<< "$RULE")
if [ -n "$rule_error" ]; then
  sum=$(cksum < "$CONFIG/claude-limits-exception" 2>/dev/null | awk '{print $1 "-" $2}')
  sum=${sum:-unreadable}
  if ! jq -e --arg s "$sum" '.rule_error_told == $s' <<< "$gate" >/dev/null; then
    fm_wake_append check "claude-limits:rule:$sum" \
      "check: claude-limits config/claude-limits-exception is not used ($rule_error), so the standing rule (each account's floor) applies; fix or remove the file" \
      2>/dev/null || true
    gate=$(jq -c --arg s "$sum" '.rule_error_told = $s' <<< "$gate")
  fi
fi

# The wake goes first, so a tick that dies before its write repeats the wake
# rather than losing it.
if [ "$tell_unknown" -eq 1 ]; then
  why=$(jq -r '.why' <<< "$gate")
  fm_wake_append check "claude-limits:unknown:$NOW" \
    "check: claude-limits cannot read this home's Claude limits ($why); builds start as usual until a reading can be trusted" \
    2>/dev/null || true
fi

write_gate "$gate"
[ "$transition" != close ] || clear_blocked

# Hand over a notice not yet delivered, and record what the sink said.
if notice_pending "$gate"; then
  said=$(hand_over "$gate")
  if [ "$said" != "$(jq -r '.notice_state' <<< "$gate")" ]; then
    write_gate "$(jq -c --arg s "$said" '.notice_state = $s' <<< "$gate")"
  fi
fi
exit 0
