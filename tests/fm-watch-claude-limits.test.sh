#!/usr/bin/env bash
# tests/fm-watch-claude-limits.test.sh - the watcher runs the Claude limits gate
# tick (bin/fm-claude-limits.sh) as its own detached job.
#
# The tick must not ride the home summary and holds refresh: while a holds
# refresh is stuck (a stand-in tasks-axi that never answers) the tick keeps
# running, and while a tick is stuck (a stand-in quota-axi that never answers)
# the summary and holds refresh keep running. A tick that lives is not started
# again, and fm_run_timed ends one that outlives FM_CLAUDE_LIMITS_TICK_TIMEOUT.
# The tick gets the watcher's resolved state, config and data paths, an idle
# home re-reads at a known reset, and no other watcher job writes the gate
# file. Two homes with distinct FM_HOME, FM_STATE_OVERRIDE, and
# FM_CONFIG_OVERRIDE each tick their own accounts into their own gate file, and
# a home with no config/claude-accounts gets no job at all. Each case drives the
# real watcher with stand-in quota-axi, claude, and tasks-axi; nothing reads a
# real account.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-claude-limits)
PIDS=()

# new_home <name> [accounts=1] [state-dir] [config-dir] -> prints the home.
# A declared account at 9% and one at 40%, one-second watcher cadences, and
# stand-ins that log to <home>/events:
#   quota-axi  logs `quota <root> <tick-pid>` and its FM_* paths to <home>/env; it
#              hangs until <home>/stop while <home>/hang-quota exists, and an
#              account root holding flip-at answers from quota-after.json once
#              the clock reaches that epoch.
#   tasks-axi  logs `tasks-axi`; it hangs until <home>/stop while
#              <home>/hang-tasks exists, and otherwise fails at once.
new_home() {
  local h="$TMP_ROOT/$1" with_accounts=${2:-1} d
  local state=${3:-$h/state} config=${4:-$h/config}
  mkdir -p "$config" "$state" "$h/data" "$h/fakebin" "$h/acct/a" "$h/acct/b"
  fm_test_track_watcher_state "$state"
  [ "$with_accounts" -eq 0 ] || printf '%s\n%s\n' "$h/acct/a" "$h/acct/b" > "$config/claude-accounts"
  for d in a:9 b:40; do
    account_reading "$h/acct/${d%%:*}/quota.json" "${d#*:}" 2030-01-05T08:00:00Z
  done
  cat > "$h/fakebin/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$h/reads'
# The tick's own pid: the nearest ancestor running bin/fm-claude-limits.sh.
tick_pid= p=\$PPID
while [ -n "\$p" ] && [ "\$p" -gt 1 ]; do
  case "\$(ps -o command= -p "\$p" 2>/dev/null)" in *fm-claude-limits.sh*) tick_pid=\$p; break ;; esac
  p=\$(ps -o ppid= -p "\$p" 2>/dev/null | tr -d ' ')
done
printf 'quota %s %s\n' "\${CLAUDE_CONFIG_DIR-unset}" "\${tick_pid:-none}" >> '$h/events'
printf 'home=%s state=%s config=%s data=%s\n' "\${FM_HOME-}" "\${FM_STATE_OVERRIDE-}" \
  "\${FM_CONFIG_OVERRIDE-}" "\${FM_DATA_OVERRIDE-}" >> '$h/env'
while [ -e '$h/hang-quota' ] && [ ! -e '$h/stop' ]; do sleep 0.2; done
if [ -f "\$CLAUDE_CONFIG_DIR/flip-at" ] && [ "\$(date +%s)" -ge "\$(cat "\$CLAUDE_CONFIG_DIR/flip-at")" ]; then
  cat "\$CLAUDE_CONFIG_DIR/quota-after.json"
else
  cat "\$CLAUDE_CONFIG_DIR/quota.json"
fi
SH
  printf '#!/bin/sh\n[ "$*" = "auth status" ]\n' > "$h/fakebin/claude"
  cat > "$h/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$h/tasks-axi.calls'
printf 'tasks-axi\n' >> '$h/events'
while [ -e '$h/hang-tasks' ] && [ ! -e '$h/stop' ]; do sleep 0.2; done
exit 1
SH
  cat > "$h/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$h/fakebin/"*
  printf '%s\n' "$h"
}

# account_reading <file> <percent> <reset>: one account-wide weekly reading.
account_reading() {
  jq -n --argjson pct "$2" --arg r "$3" '{schemaVersion: 5, providers: [{provider: "claude",
    windows: [{id: "seven_day", resetsAt: $r}],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
       limitingWindowIds: ["seven_day"], runway: {status: "through_reset"},
       selection: {spendPriority: 0.5}}]}}]}' > "$1"
}

# start_watcher <home> [state-dir] [config-dir] [VAR=value...]: the real
# watcher with one-second cadences. FM_DATA_OVERRIDE is never set, so the data
# path the tick sees is the one the watcher resolved itself.
start_watcher() {
  local h=$1 state=${2:-$1/state} config=${3:-$1/config}
  shift
  [ $# -eq 0 ] || shift
  [ $# -eq 0 ] || shift
  env -u FM_DATA_OVERRIDE PATH="$h/fakebin:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    FM_CREW_STATE_BIN="$h/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_HOME_SUMMARY_INTERVAL=1 FM_HOLDS_REFRESH_TIMEOUT=600 \
    FM_CLAUDE_LIMITS_TICK_SECS=1 "$@" "$WATCH" > "$h/watch.out" 2>&1 &
  PIDS+=("$!")
}

stop_all() {
  local pid h
  for h in "$TMP_ROOT"/*; do [ ! -d "$h" ] || : > "$h/stop"; done
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  PIDS=()
}

# wait_for <file> <seconds>: succeed once <file> exists and is not empty;
# an empty marker such as the watcher beacon is enough when its name ends in -beat.
wait_for() {
  local i=0
  while [ "$i" -lt "$(($2 * 5))" ]; do
    if [ -s "$1" ] || { [ -e "$1" ] && [ "${1%-beat}" != "$1" ]; }; then return 0; fi
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

# count <file> <pattern>: lines of <file> matching <pattern>, 0 when absent.
count() { [ -f "$1" ] && grep -c -- "$2" "$1" || echo 0; }

# wait_count <file> <pattern> <at-least> <seconds>
wait_count() {
  local i=0
  while [ "$i" -lt "$(($4 * 5))" ]; do
    [ "$(count "$1" "$2")" -lt "$3" ] || return 0
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

test_a_stuck_holds_refresh_does_not_delay_the_tick() {
  local h
  h=$(new_home stuck-holds)
  : > "$h/hang-tasks"
  # A one-second recheck, so the tick has a reason to read again while the
  # refresh is stuck.
  start_watcher "$h" "" "" FM_CLAUDE_LIMITS_RECHECK_SECONDS=1
  wait_for "$h/tasks-axi.calls" 15 || { stop_all; fail "the holds refresh never started, so the case proves nothing: $(cat "$h/watch.out")"; }
  # Readings that start after the refresh became stuck: two whole ticks.
  after() { sed -n '/^tasks-axi$/,$p' "$h/events" | grep -c '^quota '; }
  local i=0
  while [ "$(after)" -lt 4 ] && [ "$i" -lt 75 ]; do sleep 0.2; i=$((i + 1)); done
  stop_all
  [ "$(after)" -ge 4 ] || fail "the tick should read again after the holds refresh became stuck: $(cat "$h/events")"
  assert_equals 1 "$(count "$h/events" '^tasks-axi$')" "the stuck refresh was never started again, so the ticks ran outside it"
  [ ! -e "$h/state/holds.json" ] || fail "the holds refresh should still be stuck"
  assert_equals ok "$(jq -r .state "$h/state/claude-limits.json")" "the watcher's tick measured this home's accounts"
  pass "a stuck holds refresh does not delay the gate tick, which keeps ticking on its own"
}

test_a_stuck_tick_is_not_started_again_and_is_ended_at_its_timeout() {
  local h first second
  h=$(new_home stuck-tick)
  : > "$h/hang-quota"
  start_watcher "$h" "" "" FM_CLAUDE_LIMITS_TICK_TIMEOUT=4
  wait_count "$h/events" '^quota ' 1 15 || { stop_all; fail "the tick never started: $(cat "$h/watch.out")"; }
  first=$(grep -m1 '^quota ' "$h/events" | awk '{print $3}')
  # The watcher polls every second while the tick lives; none starts another.
  sleep 2.5
  assert_equals 1 "$(count "$h/events" '^quota ')" "no second tick starts while the first lives"
  # Meanwhile the summary and holds refresh run again and again.
  wait_count "$h/events" '^tasks-axi$' 2 10 || { stop_all; fail "a stuck tick delayed the summary and holds refresh: $(cat "$h/events")"; }
  # fm_run_timed ends the tick at its timeout and the next one starts.
  wait_count "$h/events" '^quota ' 2 15 || { stop_all; fail "the stuck tick was never ended at its timeout: $(cat "$h/events")"; }
  second=$(grep '^quota ' "$h/events" | sed -n 2p | awk '{print $3}')
  [ "$first" != none ] || { stop_all; fail "the stand-in could not find the tick process"; }
  [ "$first" != "$second" ] || { stop_all; fail "the second reading should come from a new tick"; }
  if kill -0 "$first" 2>/dev/null; then
    stop_all
    fail "the first tick should be ended at its timeout before the next starts (pid $first, then $second)"
  fi
  stop_all
  [ ! -e "$h/state/claude-limits.json" ] || fail "a tick ended at its timeout writes no gate file"
  pass "a live tick is not started again, fm_run_timed ends it at its timeout, and it never delays the summary refresh"
}

test_the_tick_gets_the_watchers_resolved_paths() {
  local h state config
  h="$TMP_ROOT/elsewhere"
  state="$h/moved/st"
  config="$h/moved/cfg"
  h=$(new_home elsewhere 1 "$state" "$config")
  start_watcher "$h" "$state" "$config"
  wait_for "$state/claude-limits.json" 15 || { stop_all; fail "the tick never wrote under the moved state: $(cat "$h/watch.out")"; }
  stop_all
  [ ! -e "$h/state/claude-limits.json" ] || fail "the tick must not fall back to FM_HOME/state"
  [ ! -e "$h/config" ] || fail "nothing reads or makes FM_HOME/config"
  assert_equals ok "$(jq -r .state "$state/claude-limits.json")" "the tick read the moved config's accounts"
  assert_equals "home=$h state=$state config=$config data=$h/data" "$(sort -u "$h/env")" \
    "the tick was handed the watcher's resolved home, state, config, and data paths"
  pass "the tick gets the watcher's resolved state, config, and data paths"
}

test_an_idle_home_reads_again_at_a_known_reset() {
  local h reset
  h=$(new_home idle-reset)
  reset=$(($(date +%s) + 10))
  # Both accounts low until the reset, then account a is roomy again.
  account_reading "$h/acct/a/quota.json" 9 "$(jq -rn --argjson t "$reset" '$t | todate')"
  account_reading "$h/acct/b/quota.json" 5 2030-01-05T08:00:00Z
  account_reading "$h/acct/a/quota-after.json" 80 2030-01-12T08:00:00Z
  printf '%s\n' "$reset" > "$h/acct/a/flip-at"
  start_watcher "$h"
  wait_for "$h/state/claude-limits.json" 8 || { stop_all; fail "the first tick never wrote: $(cat "$h/watch.out")"; }
  assert_equals low "$(jq -r .state "$h/state/claude-limits.json")" "both accounts under the line read low"
  assert_equals "$reset" "$(jq -r .next_check_at "$h/state/claude-limits.json")" "the next read is at the reset"
  # Opening the episode woke firstmate, and the watcher returns on a wake;
  # supervision arms it again, as this loop does.
  local i=0
  while [ "$(jq -r .state "$h/state/claude-limits.json")" != ok ] && [ "$i" -lt 100 ]; do
    kill -0 "${PIDS[${#PIDS[@]}-1]}" 2>/dev/null || start_watcher "$h"
    sleep 0.2; i=$((i + 1))
  done
  stop_all
  assert_equals ok "$(jq -r .state "$h/state/claude-limits.json")" "the idle home read again at the reset and reopened"
  assert_equals 4 "$(count "$h/reads" .)" "the idle home read once at the start and once at the reset, nothing between"
  [ "$(jq -r .checked_at "$h/state/claude-limits.json")" -ge "$reset" ] || fail "the reopening read was taken at or after the reset"
  pass "an idle home's watcher reads again at a known reset"
}

test_no_other_watcher_job_writes_the_gate_file() {
  local h before
  h=$(new_home only-writer)
  # A gate file not due for a long time: the tick reads nothing and leaves it.
  printf '{"state":"low","sentinel":true,"next_check_at":%s,"checked_at":%s}\n' \
    "$(($(date +%s) + 86400))" "$(date +%s)" > "$h/state/claude-limits.json"
  before=$(cksum < "$h/state/claude-limits.json")
  start_watcher "$h"
  # The summary and holds refresh, the session runner, and the tick all get
  # several turns.
  wait_count "$h/events" '^tasks-axi$' 3 15 || { stop_all; fail "the summary refresh never ran repeatedly: $(cat "$h/watch.out")"; }
  [ -e "$h/state/.claude-limits-tick" ] || { stop_all; fail "the tick job never ran"; }
  stop_all
  assert_equals "$before" "$(cksum < "$h/state/claude-limits.json")" "no other watcher job wrote the gate file"
  [ ! -e "$h/reads" ] || fail "a tick before next_check_at reads nothing"
  pass "no other watcher job writes the gate file"
}

test_two_homes_tick_into_their_own_files_and_a_plain_home_gets_no_job() {
  local h1 h2 plain
  h1=$(new_home home-one)
  h2=$(new_home home-two)
  plain=$(new_home plain 0)
  : > "$h1/hang-tasks"
  : > "$h2/hang-tasks"
  # Home two's roomy account is low too, so the two gate files differ.
  account_reading "$h2/acct/b/quota.json" 5 2030-01-05T08:00:00Z
  start_watcher "$h1"
  start_watcher "$h2"
  start_watcher "$plain"
  wait_for "$h1/state/claude-limits.json" 15 || { stop_all; fail "home one never ticked: $(cat "$h1/watch.out")"; }
  wait_for "$h2/state/claude-limits.json" 15 || { stop_all; fail "home two never ticked: $(cat "$h2/watch.out")"; }
  wait_for "$plain/state/.last-watcher-beat" 15 || { stop_all; fail "the plain home's watcher never ran"; }
  sleep 3
  stop_all
  assert_equals ok "$(jq -r .state "$h1/state/claude-limits.json")" "home one reads its own accounts"
  assert_equals low "$(jq -r .state "$h2/state/claude-limits.json")" "home two reads its own accounts"
  assert_equals "" "$(grep -v "^$h1/" "$h1/reads")" "home one read only its own roots"
  assert_equals "" "$(grep -v "^$h2/" "$h2/reads")" "home two read only its own roots"
  assert_equals "$h1/acct/a $h1/acct/b" "$(jq -r '[.accounts[].account] | join(" ")' "$h1/state/claude-limits.json")" \
    "home one's gate file records only home one's accounts"
  assert_equals "$h2/acct/a $h2/acct/b" "$(jq -r '[.accounts[].account] | join(" ")' "$h2/state/claude-limits.json")" \
    "home two's gate file records only home two's accounts"
  assert_equals "home=$h1 state=$h1/state config=$h1/config data=$h1/data" "$(sort -u "$h1/env")" "home one's tick ran on home one's paths"
  assert_equals "home=$h2 state=$h2/state config=$h2/config data=$h2/data" "$(sort -u "$h2/env")" "home two's tick ran on home two's paths"
  [ ! -e "$plain/state/claude-limits.json" ] || fail "a home with no config/claude-accounts gets no gate file"
  [ ! -e "$plain/state/.claude-limits-tick" ] || fail "a home with no config/claude-accounts gets no gate job"
  [ ! -e "$plain/reads" ] || fail "a home with no config/claude-accounts reads no account"
  pass "two homes tick into their own gate files and a plain home gets no gate job"
}

test_a_stuck_holds_refresh_does_not_delay_the_tick
test_a_stuck_tick_is_not_started_again_and_is_ended_at_its_timeout
test_the_tick_gets_the_watchers_resolved_paths
test_an_idle_home_reads_again_at_a_known_reset
test_no_other_watcher_job_writes_the_gate_file
test_two_homes_tick_into_their_own_files_and_a_plain_home_gets_no_job
printf 'ok - all watcher Claude limits tests passed\n'
