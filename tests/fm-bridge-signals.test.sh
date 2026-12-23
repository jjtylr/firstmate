#!/usr/bin/env bash
# Behavior tests for config/bridge-signals (docs/configuration.md "Bridge
# signals"): who each hold waits on in state/holds.json and the ledger wait, the
# one-time classification of already open holds, and state/heartbeat.json from
# the wake drain and the watcher. Without the flag nothing changes. Real
# tasks-axi, inbox, drain and watcher; only external commands are stand-ins.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-bridge-signals)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

signals_home() {  # <name> <on|off>: a home with the ledger on, and bridge signals when on
  local home
  home=$(make_home "$1")
  : > "$home/config/fleet-ledger"
  [ "$2" = off ] || : > "$home/config/bridge-signals"
  # A hold on Josh names a card open on the Bridge (D9); these are the open cards.
  fake_board "$home" b/c1:open b/c2:open b/c3:open
  printf '%s\n' "$home"
}

add_item() {  # <home> <id> [extra tasks-axi args...]
  local home=$1 id=$2
  shift 2
  tasks_in "$home" add "$id" "Item $id" --kind ship --repo widgets "$@" >/dev/null || fail "could not add $id"
}

bridge_note() {  # <home> <message-id> <text>
  local home=$1 json
  json=$(jq -cn --arg b "$3" --arg id "$2" \
    '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: "bridge", body: $b}')
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$2" "$json" \
    >/dev/null || fail "bridge note failed: $3"
}

refresh_in() {  # <home>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    FM_DATA_OVERRIDE="$1/data" "$ROOT/bin/fm-holds-refresh.sh" || fail "holds refresh failed"
}

entry() {  # <home> <item>: its captain entry as [on, spec]
  jq -c --arg i "$2" '.holds[] | select(.item == $i and .hold_kind != "limits") | [.on, .spec]' \
    "$1/state/holds.json"
}

wait_on() {  # <home> <item>: whom the ledger's newest fm:hold record for the item is on, and its spec
  jq -sc --arg i "$2" '[.[] | select(.event == "task.waiting" and .task == $i and .key == "fm:hold")]
    | last | [.on, .spec]' "$1/state/fleet-ledger.jsonl"
}

test_each_hold_says_who_it_waits_on_and_its_spec() {
  local home
  home=$(signals_home on-field on)
  add_item "$home" spec-task
  printf 'spec=acme/widgets#7\n' > "$home/state/spec-task.meta"
  printf 'spec=acme/widgets#8\n' > "$home/state/scout.meta"
  add_item "$home" call-task
  add_item "$home" plain-task
  add_item "$home" dated-task
  add_item "$home" parked-task
  add_item "$home" mine-task

  run_captain "$home" hold spec-task --reason "pick one" --on josh --card b/c1 >/dev/null || fail "hold failed"
  assert_equals '["josh","acme/widgets#7"]' "$(entry "$home" spec-task)" "a captain hold on josh in holds.json"
  assert_equals '["josh","acme/widgets#7"]' "$(wait_on "$home" spec-task)" "a captain hold on josh in the ledger"

  run_captain "$home" hold call-task --origin scout --reason "pick" --on josh --card b/c2 >/dev/null || fail "origin hold failed"
  assert_equals '["josh","acme/widgets#8"]' "$(entry "$home" call-task)" "the origin's spec in holds.json"
  assert_equals '["josh","acme/widgets#8"]' "$(wait_on "$home" call-task)" "the origin's spec in the ledger"
  rm -f "$home/state/scout.meta"
  refresh_in "$home"
  assert_equals '["josh","acme/widgets#8"]' "$(entry "$home" call-task)" "the spec outlives the origin's task record"

  run_captain "$home" hold plain-task --reason "pick" --on josh --card b/c3 >/dev/null || fail "plain hold failed"
  assert_equals '["josh",null]' "$(entry "$home" plain-task)" "a hold whose task has no spec"
  run_captain "$home" hold dated-task --reason "later" --until 2999-01-01 >/dev/null || fail "dated hold failed"
  assert_equals '["parked",null]' "$(entry "$home" dated-task)" "a dated hold in holds.json"
  assert_equals '["parked",null]' "$(wait_on "$home" dated-task)" "a dated hold in the ledger"
  run_captain "$home" hold parked-task --reason "set aside" --on parked >/dev/null || fail "parked hold failed"
  assert_equals '["parked",null]' "$(entry "$home" parked-task)" "an undated --on parked hold in holds.json"
  assert_equals '["parked",null]' "$(wait_on "$home" parked-task)" "an undated --on parked hold in the ledger"
  run_captain "$home" hold mine-task --reason "follow up" >/dev/null || fail "follow-up hold failed"
  assert_equals '["firstmate",null]' "$(entry "$home" mine-task)" "a hold with no --on is firstmate's own"
  run_captain "$home" hold mine-task --reason "follow up" --on firstmate >/dev/null || fail "re-mark failed"
  assert_equals '["firstmate",null]' "$(entry "$home" mine-task)" "a re-marked follow-up in holds.json"
  assert_equals '["firstmate",null]' "$(wait_on "$home" mine-task)" "a re-marked follow-up in the ledger"
  run_captain "$home" hold mine-task --reason "x" --on nobody >/dev/null 2>&1 && fail "an unknown --on was accepted"

  # A later hold lifecycle does not inherit the earlier one's value.
  tasks_in "$home" unhold mine-task >/dev/null || fail "unhold failed"
  printf 'Done.\n' > "$home/decision.md"
  run_captain "$home" hold parked-task --reason "set aside" --on parked >/dev/null || fail "re-hold failed"
  run_captain "$home" answer parked-task --decision-file "$home/decision.md" --release >/dev/null \
    || fail "release failed"
  tasks_in "$home" hold parked-task --reason "held outside the script" --kind captain >/dev/null \
    || fail "direct hold failed"
  refresh_in "$home"
  assert_equals '["josh",null]' "$(entry "$home" parked-task)" "a new lifecycle does not inherit parked"
  pass "each hold says who it waits on and the task's spec, in holds.json and the ledger"
}

test_bridge_hold_resume_and_limits_entries() {
  local home now
  home=$(signals_home bridge on)
  add_item "$home" build-one --body "Spec acme/widgets#42"
  bridge_note "$home" 1 "hold acme/widgets#42"
  assert_equals '["parked","acme/widgets#42"]' "$(entry "$home" build-one)" "a Bridge Hold in holds.json"
  assert_equals parked "$(wait_on "$home" build-one | jq -r '.[0]')" "a Bridge Hold in the ledger"
  bridge_note "$home" 2 "resume acme/widgets#42"
  assert_equals '[]' "$(jq -c .holds "$home/state/holds.json")" "Resume lifts the Bridge Hold"
  assert_equals null "$(wait_on "$home" build-one | jq -r '.[0]')" "Resume closes the ledger wait"

  add_item "$home" queued-claude
  printf '%s\n' "$home/acct" > "$home/config/claude-accounts"
  printf 'claude\n' > "$home/config/crew-harness"
  now=$(date +%s)
  jq -n --argjson at "$now" '{state: "low", reset: (($at + 86400) | todate), best: 9, accounts: [{account: "a", remaining: 9, resetsAt: (($at + 86400) | todate), read_at: $at, error: null, eligible: true}],
    low_since: ($at - 600), checked_at: $at, episode: 1}' > "$home/state/claude-limits.json"
  refresh_in "$home"
  assert_equals '["held_at","hold_kind","hold_reason","hold_until","item","spec"]' \
    "$(jq -c '.holds[] | select(.item == "queued-claude") | keys' "$home/state/holds.json")" \
    "a limits entry keeps its fields"
  pass "Bridge Hold writes parked, Resume works, and limits entries are unchanged"
}

test_classify_records_already_open_holds_once() {
  local home out
  home=$(signals_home classify off)
  add_item "$home" asked
  add_item "$home" dated
  add_item "$home" bridged --body "Spec acme/widgets#42"
  add_item "$home" from-scout
  printf 'spec=acme/widgets#9\n' > "$home/state/scout.meta"
  run_captain "$home" hold asked --reason "pick one" >/dev/null || fail "hold failed"
  run_captain "$home" hold dated --reason "later" --until 2999-01-01 >/dev/null || fail "dated hold failed"
  run_captain "$home" hold from-scout --origin scout --reason "pick" >/dev/null || fail "origin hold failed"
  bridge_note "$home" 1 "hold acme/widgets#42"
  run_captain "$home" classify >/dev/null 2>&1 && fail "classify ran without the flag"

  : > "$home/config/bridge-signals"
  out=$(run_captain "$home" classify) || fail "classify failed: $out"
  assert_equals 'asked josh
bridged parked
dated parked
from-scout josh' "$(printf '%s\n' "$out" | awk -F '\t' '{print $1, $2}' | sort)" "classify lists each open hold"
  assert_equals '["josh",null]' "$(entry "$home" asked)" "an open captain hold"
  assert_equals '["parked",null]' "$(entry "$home" dated)" "an open dated hold"
  assert_equals '["parked","acme/widgets#42"]' "$(entry "$home" bridged)" "an open Bridge Hold"
  assert_equals '["josh","acme/widgets#9"]' "$(entry "$home" from-scout)" "an open hold raised from a task"
  assert_equals parked "$(wait_on "$home" bridged | jq -r '.[0]')" "classify rewrites a Bridge Hold's ledger wait"

  run_captain "$home" hold asked --reason "pick one" --on firstmate >/dev/null || fail "re-mark failed"
  run_captain "$home" classify >/dev/null || fail "a second classify failed"
  assert_equals '["firstmate",null]' "$(entry "$home" asked)" "a second classify keeps a recorded value"
  pass "classify records dated and Bridge holds as parked and the rest as josh, once"
}

test_without_the_flag_nothing_changes() {
  local home
  home=$(signals_home off off)
  add_item "$home" call-task
  printf 'spec=acme/widgets#8\n' > "$home/state/scout.meta"
  run_captain "$home" hold call-task --origin scout --reason "pick" --on firstmate >/dev/null || fail "hold failed"
  assert_equals '["held_at","hold_kind","hold_reason","hold_until","item","spec"]' \
    "$(jq -c '.holds[0] | keys' "$home/state/holds.json")" "no on field without the flag"
  assert_equals null "$(jq -r '.holds[0].spec' "$home/state/holds.json")" "the spec is today's without the flag"
  assert_equals '["josh","acme/widgets#8"]' "$(wait_on "$home" call-task)" "the ledger wait is today's"
  assert_absent "$home/data/call-task/hold-on.json" "a record was written without the flag"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail "drain failed"
  assert_absent "$home/state/heartbeat.json" "a drain wrote a heartbeat without the flag"
  pass "without the flag neither file changes"
}

beat_ahead() {  # <state>: seconds from at to next_by
  jq -r 'select(.v == 1) | (.next_by | fromdateiso8601) - (.at | fromdateiso8601)' "$1/heartbeat.json"
}

drain_in() {  # <dir>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail "drain failed"
}

wait_ahead() {  # <state> <seconds-ahead>
  local i=0
  while [ "$i" -lt 100 ]; do
    [ "$(beat_ahead "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_drain_and_watcher_write_the_heartbeat() {
  local dir state first pid
  dir=$(make_case heartbeat)
  state="$dir/state"
  mkdir -p "$dir/config"
  : > "$dir/config/bridge-signals"

  drain_in "$dir"
  assert_equals 3600 "$(beat_ahead "$state")" "a drain beat's next_by is the turn bound"
  # The newest at wins: an older writer leaves a later beat alone.
  printf '{"v":1,"at":"2999-01-01T00:00:00Z","next_by":"2999-01-01T00:05:00Z"}\n' > "$state/heartbeat.json"
  drain_in "$dir"
  assert_equals 2999-01-01T00:00:00Z "$(jq -r .at "$state/heartbeat.json")" "an older at replaced a newer one"
  rm -f "$state/heartbeat.json"

  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  pid=$!
  wait_ahead "$state" 300 || { kill "$pid"; fail "the watcher wrote no beat 5 minutes ahead: $(cat "$dir/watch.out")"; }
  first=$(cat "$state/heartbeat.json")
  sleep 3
  assert_equals "$first" "$(cat "$state/heartbeat.json")" "the watcher rewrote the beat within a minute"

  drain_in "$dir"
  assert_equals 3600 "$(beat_ahead "$state")" "a drain beat after a watcher beat wins"
  # Once the watcher's own minute has passed, its newer beat is written again.
  touch -t 200001010000 "$state/.last-bridge-beat"
  wait_ahead "$state" 300 || { kill "$pid"; fail "the watcher did not rewrite the beat after a minute"; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "the drain writes the turn bound and the watcher beats at most once a minute"
}

# An older writer paused just before its rename, with a newer drain beat started
# meanwhile, must not put the older beat back.
test_a_late_older_beat_never_replaces_a_newer_one() {
  local dir older newer i=0
  dir="$TMP_ROOT/beat-race"
  mkdir -p "$dir/state" "$dir/config"
  : > "$dir/config/bridge-signals"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    mv() {
      case "$*" in */heartbeat.json) : > "$FM_HOME/paused"; while [ ! -e "$FM_HOME/go" ]; do sleep 0.1; done ;; esac
      command mv "$@"
    }
    fm_bridge_heartbeat "$FM_HOME/config" 300 yield' _ "$ROOT" &
  older=$!
  while [ ! -e "$dir/paused" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  assert_present "$dir/paused" "the older writer never reached its rename"
  sleep 1
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_bridge_heartbeat "$FM_HOME/config" 3600' _ "$ROOT" &
  newer=$!
  sleep 1
  : > "$dir/go"
  wait "$older" "$newer"
  assert_equals 3600 "$(beat_ahead "$dir/state")" "an older beat replaced a newer one"
  pass "a late older beat never replaces a newer one"
}

# The release Bridge Resume runs, landing between classify's list of open holds
# and its work on that task.
test_classify_leaves_a_hold_released_meanwhile() {
  local home real_jq
  home=$(signals_home classify-race on)
  add_item "$home" build-one
  printf 'spec=acme/widgets#42\n' > "$home/state/build-one.meta"
  run_captain "$home" hold build-one --reason "pick one" --on josh --card b/c1 >/dev/null || fail "hold failed"
  printf 'Go.\n' > "$home/decision.md"
  real_jq=$(command -v jq)
  cat > "$home/release.sh" <<EOF
PATH="$home/fakebin:\$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" \
  FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
  "$ROOT/bin/fm-captain-hold.sh" answer build-one --decision-file "$home/decision.md" --release >/dev/null
EOF
  cat > "$home/fakebin/jq" <<EOF
#!/usr/bin/env bash
"$real_jq" "\$@"
rc=\$?
case "\$*" in
  *'.hold_kind == "captain"'*)
    if mv "$home/release.sh" "$home/release.run" 2>/dev/null; then
      PATH="\${PATH#"$home/fakebin:"}" bash "$home/release.run" >&2 || exit 1
    fi
    ;;
esac
exit \$rc
EOF
  chmod +x "$home/fakebin/jq"
  run_captain "$home" classify >/dev/null || fail "classify failed"
  assert_present "$home/release.run" "the release never ran during classify"
  assert_equals '[]' "$(jq -c .holds "$home/state/holds.json")" "the release did not lift the hold"
  assert_equals null "$(wait_on "$home" build-one | jq -r '.[0]')" "classify reopened a released hold's wait"
  pass "classify leaves a hold released while it runs"
}

test_a_re_hold_moves_the_wait_to_the_new_spec() {
  local home
  home=$(signals_home spec-move on)
  add_item "$home" build-one
  printf 'spec=acme/widgets#41\n' > "$home/state/source.meta"
  run_captain "$home" hold build-one --reason "pick one" --origin source --on josh --card b/c1 >/dev/null || fail "hold failed"
  printf 'spec=acme/widgets#42\n' > "$home/state/build-one.meta"
  run_captain "$home" hold build-one --reason "follow up" --on firstmate >/dev/null || fail "re-hold failed"
  assert_equals '["firstmate","acme/widgets#42"]' "$(entry "$home" build-one)" "the new spec in holds.json"
  assert_equals '["firstmate","acme/widgets#42"]' "$(wait_on "$home" build-one)" "the new spec in the ledger"
  assert_equals null "$(jq -sr '[.[] | select(.event == "task.waiting" and .key == "fm:hold"
    and .spec == "acme/widgets#41")] | last | .on' "$home/state/fleet-ledger.jsonl")" \
    "the old spec's wait is still open"
  pass "a re-hold under a new spec moves the ledger wait"
}

test_classify_keeps_a_recorded_spec_when_the_origin_changes() {
  local home
  home=$(signals_home classify-origin on)
  add_item "$home" build-one
  printf 'spec=acme/widgets#41\n' > "$home/state/source.meta"
  run_captain "$home" hold build-one --reason "pick one" --origin source --on josh --card b/c1 >/dev/null || fail "hold failed"
  assert_equals '["josh","acme/widgets#41"]' "$(entry "$home" build-one)" "the hold records its origin's spec"
  printf 'spec=acme/widgets#42\n' > "$home/state/source.meta"
  run_captain "$home" classify >/dev/null || fail "first classify failed"
  run_captain "$home" classify >/dev/null || fail "second classify failed"
  assert_equals '["josh","acme/widgets#41"]' "$(entry "$home" build-one)" "classify keeps the recorded spec in holds.json"
  assert_equals '["josh","acme/widgets#41"]' "$(wait_on "$home" build-one)" "classify keeps the recorded spec in the ledger"
  pass "classify keeps a recorded spec when the held item has none of its own and its origin changed"
}

test_each_hold_says_who_it_waits_on_and_its_spec
test_bridge_hold_resume_and_limits_entries
test_classify_keeps_a_recorded_spec_when_the_origin_changes
test_classify_records_already_open_holds_once
test_without_the_flag_nothing_changes
test_drain_and_watcher_write_the_heartbeat
test_a_late_older_beat_never_replaces_a_newer_one
test_classify_leaves_a_hold_released_meanwhile
test_a_re_hold_moves_the_wait_to_the_new_spec
echo "fm-bridge-signals tests passed"
