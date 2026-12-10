#!/usr/bin/env bash
# tests/fm-watch-claude-limits.test.sh - the watcher runs the Claude limits gate
# tick (bin/fm-claude-limits.sh) as its own detached job.
#
# The tick must not ride the home summary and holds refresh: a stuck holds
# refresh (a stand-in tasks-axi that never answers) must not delay it. Two homes
# with distinct FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE each tick
# their own accounts into their own gate file, and a home with no
# config/claude-accounts gets no job at all. Each case drives the real watcher
# with stand-in quota-axi, claude, and tasks-axi; nothing reads a real account.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-claude-limits)
PIDS=()

# new_home <name> [accounts=1] -> prints the home. A declared account at
# 9% and one at 40%, a stand-in tasks-axi that hangs until <home>/stop exists,
# and one-second watcher cadences.
new_home() {
  local h="$TMP_ROOT/$1" with_accounts=${2:-1} d
  mkdir -p "$h/config" "$h/state" "$h/data" "$h/fakebin" "$h/acct/a" "$h/acct/b"
  fm_test_track_watcher_state "$h/state"
  [ "$with_accounts" -eq 0 ] || printf '%s\n%s\n' "$h/acct/a" "$h/acct/b" > "$h/config/claude-accounts"
  for d in a:9 b:40; do
    jq -n --argjson pct "${d#*:}" '{schemaVersion: 5, providers: [{provider: "claude",
      windows: [{id: "seven_day", resetsAt: "2030-01-05T08:00:00Z"}],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
         limitingWindowIds: ["seven_day"], runway: {status: "through_reset"},
         selection: {spendPriority: 0.5}}]}}]}' > "$h/acct/${d%%:*}/quota.json"
  done
  cat > "$h/fakebin/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$h/reads'
cat "\$CLAUDE_CONFIG_DIR/quota.json"
SH
  printf '#!/bin/sh\n[ "$*" = "auth status" ]\n' > "$h/fakebin/claude"
  cat > "$h/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$h/tasks-axi.calls'
while [ ! -e '$h/stop' ]; do sleep 0.2; done
exit 1
SH
  cat > "$h/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$h/fakebin/"*
  printf '%s\n' "$h"
}

start_watcher() {  # <home>
  local h=$1
  PATH="$h/fakebin:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" \
    FM_DATA_OVERRIDE="$h/data" FM_CREW_STATE_BIN="$h/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_HOME_SUMMARY_INTERVAL=1 FM_HOLDS_REFRESH_TIMEOUT=600 \
    FM_CLAUDE_LIMITS_TICK_SECS=1 "$WATCH" > "$h/watch.out" 2>&1 &
  PIDS+=("$!")
}

stop_all() {
  local pid h
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  PIDS=()
  for h in "$TMP_ROOT"/*; do [ ! -d "$h" ] || : > "$h/stop"; done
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

test_a_stuck_holds_refresh_does_not_delay_the_tick() {
  local h
  h=$(new_home stuck-holds)
  start_watcher "$h"
  wait_for "$h/tasks-axi.calls" 15 || { stop_all; fail "the holds refresh never started, so the case proves nothing: $(cat "$h/watch.out")"; }
  wait_for "$h/state/claude-limits.json" 15 || { stop_all; fail "the gate tick never wrote while the holds refresh was stuck: $(cat "$h/watch.out")"; }
  [ ! -e "$h/state/holds.json" ] || { stop_all; fail "the holds refresh should still be stuck"; }
  stop_all
  assert_equals ok "$(jq -r .state "$h/state/claude-limits.json")" "the watcher's tick measured this home's accounts"
  pass "a stuck holds refresh does not delay the gate tick"
}

test_two_homes_tick_into_their_own_files_and_a_plain_home_gets_no_job() {
  local h1 h2 plain
  h1=$(new_home home-one)
  h2=$(new_home home-two)
  plain=$(new_home plain 0)
  # Home two's roomy account is low too, so the two gate files differ.
  jq '.providers[0].quotaSemantics.effectiveAvailability[0].effectivePercentRemaining = 5' \
    "$h2/acct/b/quota.json" > "$h2/acct/b/q" && mv "$h2/acct/b/q" "$h2/acct/b/quota.json"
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
  [ ! -e "$plain/state/claude-limits.json" ] || fail "a home with no config/claude-accounts gets no gate file"
  [ ! -e "$plain/state/.claude-limits-tick" ] || fail "a home with no config/claude-accounts gets no gate job"
  [ ! -e "$plain/reads" ] || fail "a home with no config/claude-accounts reads no account"
  pass "two homes tick into their own gate files and a plain home gets no gate job"
}

test_a_stuck_holds_refresh_does_not_delay_the_tick
test_two_homes_tick_into_their_own_files_and_a_plain_home_gets_no_job
printf 'ok - all watcher Claude limits tests passed\n'
