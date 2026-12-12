#!/usr/bin/env bash
# tests/fm-backend-bridge-supervision-live-e2e.test.sh - firstmate supervises a
# Bridge build's runner as it supervises any Claude builder (spec item 8, D11).
#
# One scenario runs twice, in two isolated firstmate homes, each with its own
# state, config, and fleet ledger:
#
#   bridge   the real bin/fm-spawn.sh --backend bridge, the hooks it really
#            writes, ripplez's real builder runner (scripts/builder_sdk.py) and
#            the real `claude` CLI against ripplez's stand-in Messages API
#            (tests/stand_in_api.py, a synthetic key, no account), and a
#            disposable Bridge (ripplez's plane, memory store, a roster fixture
#            naming the home) on a spare loopback port, so a permission ask can
#            open. Nothing reaches a model, an account, or a live Bridge.
#   default  the real bin/fm-spawn.sh on firstmate's default backend (tmux)
#            through the suites' fake pane, with Claude's hook commands from the
#            settings.local.json spawn wrote run for each event, as Claude runs
#            them on a pane.
#
# The steps: the first prompt (the launch instructions; no trust step), a
# prompt, a turn that leaves background work, an interrupt, a failed turn
# (StopFailure), and the close (SessionEnd). After each, the busy record the
# hooks keep, the busy reading, the turn-ended notification, the background
# record, the watcher's wake, and the fleet ledger's new records are compared
# by meaning: equal, with session ids, times, and backend wording aside. The
# bridge run then opens a permission ask: crew state reads blocked on the
# captain, the watcher writes the ledger's task.waiting bridge:ask:<id> on josh
# and, when the ask ends, its closing record, each with exactly the members the
# Bridge's own work-record test (ripplez tests/test_builds_work_record.py, D8a)
# writes.
#
# Runs wherever its tools are: FM_BRIDGE_TEST_RIPPLEZ names a ripplez checkout
# with scripts/builder_sdk.py and a synced environment, and `claude`, `uv`,
# `tmux`-free fakes, jq, perl, and python3 are installed. It is token-free
# (fm_live_gate default-on; FM_BRIDGE_SUPERVISION_LIVE=0 turns it off).
# Expect about six minutes: each watcher run takes up to half a minute to start.
# shellcheck disable=SC2016  # $1 inside single quotes belongs to the bash -c snippets.
set -u

unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS FM_BACKEND FM_CLAUDE_ACCOUNT

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate default-on FM_BRIDGE_SUPERVISION_LIVE claude uv jq perl python3 git
RZ=${FM_BRIDGE_TEST_RIPPLEZ:-}
if [ -z "$RZ" ] || [ ! -f "$RZ/scripts/builder_sdk.py" ] || [ ! -f "$RZ/tests/stand_in_api.py" ]; then
  echo "skip: FM_BRIDGE_TEST_RIPPLEZ does not name a ripplez checkout with scripts/builder_sdk.py"
  exit 0
fi
REAL_CLAUDE=$(command -v claude)

# The runner's socket path must fit 103 characters.
TMPDIR=/tmp
export TMPDIR
TMP_ROOT=$(fm_test_tmproot fmsv)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
# Longer than eight characters, as a real task id is: the runner's redaction
# replaces any environment value that long, and its registration must still
# carry the task id whole for the Bridge to take the ask below.
ID="svbridge$(printf '%04x' "$(( ($$ + RANDOM) % 65536 ))")"
SPEC='acme/sample#7'
SERVERS="$TMP_ROOT/servers"
cleanup() {
  local pid
  # Every runner, CLI, and server this suite started, by its own recorded pid.
  if [ -f "$TMP_ROOT/b/s/$ID.bridge/state.json" ]; then
    jq -r '.pid, (.processes // [])[].pid' "$TMP_ROOT/b/s/$ID.bridge/state.json" 2>/dev/null >> "$SERVERS"
  fi
  if [ -f "$SERVERS" ]; then
    while IFS= read -r pid; do
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      kill -9 "$pid" 2>/dev/null || true
    done < "$SERVERS"
  fi
  rm -rf "/tmp/fm-$ID"
  fm_test_cleanup
}
trap cleanup EXIT

# --- the two servers the bridge run talks to ---------------------------------

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# The stand-in Messages API, answering 401 while $TMP_ROOT/refuse exists.
start_stand_in() {
  cat > "$TMP_ROOT/stand_in.py" <<'PY'
import sys
import time
from pathlib import Path

clone, url_file, flag = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
sys.path.insert(0, str(Path(clone) / "tests"))
from stand_in_api import StandInApi  # noqa: E402

with StandInApi() as api:
    url_file.write_text(api.url + "\n")
    while True:
        api.refuse = flag.exists()
        time.sleep(0.1)
PY
  ( cd "$RZ" && exec uv run --frozen --quiet python "$TMP_ROOT/stand_in.py" "$RZ" "$TMP_ROOT/api.url" "$TMP_ROOT/refuse" ) \
    > "$TMP_ROOT/api.log" 2>&1 &
  printf '%s\n' "$!" >> "$SERVERS"
}

# A disposable Bridge: ripplez's plane with the memory store and no database,
# whose roster fixture names <home> as the primary mate `main`.
start_plane() {  # <port> <home>
  mkdir -p "$TMP_ROOT/b"
  cat > "$TMP_ROOT/plane.py" <<'PY'
import json
import sys
from pathlib import Path

import httpx
import uvicorn

from ripplez.plane.app import create_app
from ripplez.plane.settings import PlaneSecrets, PlaneSettings

port, home, work = int(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
work.mkdir(parents=True, exist_ok=True)
roster = work / "roster.json"
roster.write_text(json.dumps({"schema": "fm-roster.v1", "mates": [{
    "id": "main", "role": "primary", "computer": "X", "placement": "local", "home": home,
    "projects": [{"name": "scratch", "repo": "example/scratch"}]}]}))
registry = work / "repos.toml"
registry.write_text('[[repos]]\nname = "scratch"\ngithub = "example/scratch"\nenabled = true\n')
app = create_app(
    PlaneSettings(
        _env_file=None, registry_path=str(registry), static_dir="", board_store="memory",
        attachments_dir=str(work / "attachments"), use_database=False, roster_source="fixture",
        roster_fixture=str(roster), spec_check_seconds=0, workshop_check_seconds=0,
        work_record_seconds=0, video_notes=False,
    ),
    secrets_loader=lambda: PlaneSecrets(_env_file=None, github_token="t"),
    github_transport=httpx.MockTransport(lambda r: httpx.Response(404)),
)
uvicorn.run(app, host="127.0.0.1", port=port, log_level="warning")
PY
  ( cd "$RZ" && exec uv run --frozen --quiet python "$TMP_ROOT/plane.py" "$1" "$2" "$TMP_ROOT/plane" ) \
    > "$TMP_ROOT/plane.log" 2>&1 &
  printf '%s\n' "$!" >> "$SERVERS"
}

wait_servers() {  # <plane-port>
  local i
  for i in $(seq 1 300); do
    if [ -s "$TMP_ROOT/api.url" ] && curl -s -o /dev/null "http://127.0.0.1:$1/api/builds"; then
      return 0
    fi
    sleep 0.2
  done
  fail "the stand-in API or the disposable Bridge did not start: $(tail -n 5 "$TMP_ROOT/api.log" "$TMP_ROOT/plane.log")"
}

# --- the two homes -------------------------------------------------------------

# make_home <dir>: an isolated firstmate home with a project, a worktree the fake
# treehouse leases, the launch instructions, and the fleet ledger on.
make_home() {  # <dir>
  local d=$1
  mkdir -p "$d/h/state" "$d/h/data/$ID" "$d/uh" "$d/fb"
  ln -s "$d/h/state" "$d/s"
  fm_git_worktree "$d/p" "$d/wt" "fm/$ID" >/dev/null 2>&1
  mkdir -p "$d/h/config"
  : > "$d/h/config/fleet-ledger"
  printf 'claude\n' > "$d/h/config/crew-harness"
  touch "$d/h/state/.last-watcher-beat"
  printf '# Task\n## Captain'"'"'s intent\nAnswer briefly.\n\n## Firstmate spec\nNothing to build.\n' > "$d/h/data/$ID/brief.md"
}

setup_bridge_home() {  # <plane-port>
  local d="$TMP_ROOT/b" api
  make_home "$d"
  api=$(cat "$TMP_ROOT/api.url")
  printf 'default op://vault/item/field\n' > "$d/h/config/claude-accounts"
  printf 'runner=%s\nurl=http://127.0.0.1:%s\nhome=main\n' "$RZ" "$1" > "$d/h/config/bridge-backend"
  cat > "$d/fb/treehouse" <<SH
#!/usr/bin/env bash
case "\$1" in get) printf '%s\n' '$d/wt' ;; esac
exit 0
SH
  # The token launcher's sign-in check reads these; stubs keep it off any account.
  printf '#!/usr/bin/env bash\necho fake-service-key\n' > "$d/fb/security"
  printf '#!/usr/bin/env bash\necho fake-oauth-value\n' > "$d/fb/op"
  cat > "$d/fb/claude" <<'SH'
#!/usr/bin/env bash
[ "$*" = "auth status" ] && { echo '{"loggedIn":true,"authMethod":"oauth_token"}'; exit 0; }
exit 0
SH
  # The launch shim's launcher: the real CLI on the stand-in API with a
  # synthetic key, its own config folder, and no retries, so a refused request
  # fails its turn at once.
  mkdir -p "$d/cc"
  cat > "$d/launcher" <<SH
#!/bin/sh
shift 2
ANTHROPIC_BASE_URL='$api' ANTHROPIC_API_KEY='sk-ant-api03-synthetic-stand-in-key' CLAUDE_CONFIG_DIR='$d/cc'
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_MAX_RETRIES=0
export ANTHROPIC_BASE_URL ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC CLAUDE_CODE_MAX_RETRIES
exec '$REAL_CLAUDE' "\$@"
SH
  # A test policy: one command asks; everything else is allowed.
  cat > "$d/policy.toml" <<'TOML'
version = 1
test = true

[[rule]]
name = "check-asks"
verdict = "ask"
reason = "the supervision check asks before this command"
tools = ["Bash"]
commands = ['ASKME']

[[rule]]
name = "all"
verdict = "allow"
TOML
  chmod +x "$d/fb/treehouse" "$d/fb/security" "$d/fb/op" "$d/fb/claude" "$d/launcher"
}

# The default home's pane is the suites' tmux stub, behind a wrapper whose
# capture-pane prints <home>/pane.txt: the screen this check paints for each
# step, as Claude repaints a pane, so the watcher sees a pane change where a
# runner's transcript changes.
setup_default_home() {
  local d="$TMP_ROOT/t" stub f
  make_home "$d"
  stub=$(make_spawn_fakebin "$d/fake" claude)
  for f in "$stub"/*; do
    [ "${f##*/}" = tmux ] || ln -s "$f" "$d/fb/${f##*/}"
  done
  : > "$d/pane.txt"
  cat > "$d/fb/tmux" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = capture-pane ] && { cat '$d/pane.txt'; exit 0; }
exec '$stub/tmux' "\$@"
SH
  chmod +x "$d/fb/tmux"
}

t_paint() {  # <line>: what the pane shows next
  printf '%s\n' "$1" >> "$TMP_ROOT/t/pane.txt"
}

# in_home <b|t> <command...>: a firstmate entry point in one home.
in_home() {
  local d="$TMP_ROOT/$1"
  shift
  HOME="$d/uh" PATH="$d/fb:$PATH" CLAUDE_CONFIG_DIR='' \
    FM_BRIDGE_LAUNCHER="$d/launcher" RIPPLEZ_BUILDER_POLICY="$d/policy.toml" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$d/h" FM_STATE_OVERRIDE="$d/h/state" FM_DATA_OVERRIDE="$d/h/data" \
    FM_CONFIG_OVERRIDE="$d/h/config" FM_PROJECTS_OVERRIDE="$d/unused" FM_SPAWN_NO_GUARD=1 \
    FM_GUARD_DONE=1 FM_TEARDOWN_GUARD_DONE=1 FM_CONTROL_POLL=0.05 \
    "$@"
}

# The default home's fake pane: the suites' tmux stub on PATH and a fake TMUX.
in_t() {
  FM_FAKE_PANE_PATH="$TMP_ROOT/t/wt" TMUX=fake,1,0 in_home t "$@"
}

# --- reading a step -------------------------------------------------------------

# ledger_mark <b|t>: remember how many ledger records exist, so a step's own
# records can be read after it.
ledger_mark() {
  local n=0
  [ ! -f "$TMP_ROOT/$1/s/fleet-ledger.jsonl" ] || n=$(wc -l < "$TMP_ROOT/$1/s/fleet-ledger.jsonl" | tr -d ' ')
  printf '%s\n' "$n" > "$TMP_ROOT/$1/ledger.mark"
}

ledger_since() {  # <b|t>: the events written since the mark, one word each
  local n
  n=$(cat "$TMP_ROOT/$1/ledger.mark" 2>/dev/null || echo 0)
  tail -n +"$((n + 1))" "$TMP_ROOT/$1/s/fleet-ledger.jsonl" 2>/dev/null \
    | jq -r 'if .event == "task.waiting" then "\(.event):\(.key):\(.on)" else .event end' | paste -sd, -
}

# watch_once <b|t> <seconds> [until]: run fm-watch.sh in the home until it
# wakes, <seconds> pass, or the command <until> succeeds. Prints the wake's
# reason with this run's task id and paths taken out, or `none`.
watch_once() {
  local side=$1 seconds=$2 until=${3:-} out="$TMP_ROOT/$1/watch.out" wpid i reason
  : > "$out"
  if [ "$side" = b ]; then set -- in_home b; else set -- in_t; fi
  "$@" env FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  wpid=$!
  printf '%s\n' "$wpid" >> "$SERVERS"
  for i in $(seq 1 $((seconds * 10))); do
    kill -0 "$wpid" 2>/dev/null || break
    [ -z "$until" ] || ! "$until" || break
    sleep 0.1
  done
  if kill -0 "$wpid" 2>/dev/null; then
    kill "$wpid" 2>/dev/null || true
    wait "$wpid" 2>/dev/null || true
    printf 'none'
    return 0
  fi
  wait "$wpid" 2>/dev/null || true
  drain_and_ack "$side"
  reason=$(grep -E '^(signal|stale|check|heartbeat):' "$out" | tail -n 1)
  [ -n "$reason" ] || reason="exit: $(tail -n 1 "$out")"
  # The endpoint is backend wording: a task folder, or a tmux window.
  printf '%s' "$reason" | sed -e "s#$ID#<task>#g" -e "s#$TMP_ROOT/[bt]/[^ ]*#<endpoint>#g" \
    -e 's#[A-Za-z0-9_-]*:fm-<task>#<endpoint>#g'
}

# drain_and_ack <b|t>: what firstmate does with each wake: drain the home's
# wake queue, then run the acknowledgement the drain asks for, so the next
# watcher run starts from a handled queue.
drain_and_ack() {
  local side=$1 out seq gen
  if [ "$side" = b ]; then set -- in_home b; else set -- in_t; fi
  out=$("$@" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "the wake drain: $out"
  seq=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\).*/\1/p' | tail -n 1)
  gen=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\).*/\1/p' | tail -n 1)
  [ -n "$seq" ] || return 0
  "$@" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" ${gen:+--recovery-generation "$gen"} >/dev/null 2>&1 \
    || fail "the wake acknowledgement: $out"
}

# The busy record the hooks keep: "<state> <source> <event>", and whether its
# generation is the one this incarnation armed.
record_of() {  # <b|t>
  local s="$TMP_ROOT/$1/s" rec gen armed
  rec=$(cat "$s/$ID.busy-state" 2>/dev/null) || { printf 'none'; return 0; }
  gen=$(printf '%s' "$rec" | sed -n 's/.* gen=\([^ ]*\).*/\1/p')
  armed=$(cat "$s/$ID.busy-gen" 2>/dev/null)
  printf '%s' "$rec" | awk -v ok="$([ -n "$gen" ] && [ "$gen" = "$armed" ] && echo gen-current || echo gen-other)" '{
    for (i = 1; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
    printf "%s %s %s %s", v["state"], v["source"], v["event"], ok }'
}

busy_word() {  # <b|t>: the busy reading's first word (busy, idle, unknown)
  local out
  if [ "$1" = b ]; then
    out=$(in_home b bash -c '. "$0/bin/fm-backend.sh"; . "$0/bin/fm-busy-lib.sh"; fm_busy_classify bridge "$1" claude "$2" "$3"' \
      "$ROOT" "$TMP_ROOT/b/h/state/$ID.bridge" "$ID" "$TMP_ROOT/b/h/state")
  else
    out=$(in_t bash -c '. "$0/bin/fm-backend.sh"; . "$0/bin/fm-busy-lib.sh"; fm_busy_classify tmux fake:w claude "$1" "$2"' \
      "$ROOT" "$ID" "$TMP_ROOT/t/h/state")
  fi
  printf '%s' "${out%% *}"
}

# row <b|t> <step> [watch-seconds]: one line of meaning for a step.
row() {
  local side=$1 step=$2 seconds=${3:-0} te=no bg wake=none
  [ -e "$TMP_ROOT/$side/s/$ID.turn-ended" ] && te=yes
  bg=$(sed -n 's/.* count=\([0-9]*\).*/\1/p' "$TMP_ROOT/$side/s/$ID.background" 2>/dev/null)
  local started=$SECONDS
  [ "$seconds" -eq 0 ] || wake=$(watch_once "$side" "$seconds")
  printf '%s %s: watched %ss\n' "$side" "$step" "$((SECONDS - started))" >> "$TMP_ROOT/times"
  printf '%s | busy=%s | record=%s | turn-ended=%s | background=%s | wake=%s | ledger=%s\n' \
    "$step" "$(busy_word "$side")" "$(record_of "$side")" "$te" "${bg:-none}" "$wake" "$(ledger_since "$side")" \
    >> "$TMP_ROOT/$side/rows"
  rm -f "$TMP_ROOT/$side/s/$ID.turn-ended"
  ledger_mark "$side"
}

# --- the bridge run ---------------------------------------------------------------

# watch_until_wait <josh|null>: run the bridge home's watcher, a run at a time,
# until the ledger's last record is a bridge:ask: wait with that `on` (at most
# about three minutes). Prints each run's wake, space-separated.
WANT_ON=
ask_wait_is() {
  [ "$(tail -n 1 "$TMP_ROOT/b/s/fleet-ledger.jsonl" \
    | jq -r 'select(.event == "task.waiting" and (.key | startswith("bridge:ask:"))) | .on')" = "$WANT_ON" ]
}
watch_until_wait() {
  local i wakes=''
  WANT_ON=$1
  for i in 1 2 3; do
    wakes="$wakes${wakes:+ }$(watch_once b 60 ask_wait_is)"
    ! ask_wait_is || { printf '%s' "$wakes"; return 0; }
  done
  fail "the watcher wrote no bridge:ask: wait on $WANT_ON; its wakes: $wakes; the runner: $(jq -c '{turn, on, ask}' "$(b_folder)/state.json"); remembered: $(cat "$(b_folder)/ledger-ask" 2>/dev/null)"
}

b_folder() { printf '%s' "$TMP_ROOT/b/h/state/$ID.bridge"; }
b_turn() { jq -r '.turn // empty' "$(b_folder)/state.json" 2>/dev/null; }

b_send() {  # <text>
  local out
  out=$(in_home b bash -c '. "$0/bin/fm-backend.sh"; fm_backend_send_text_submit bridge "$1" "$2" 1 0 0' \
    "$ROOT" "$(b_folder)" "$1")
  [ "$out" = empty ] || fail "the runner did not take '$1': $out"
}

b_wait() {  # <turn-regex> <seconds>
  local i
  for i in $(seq 1 $(($2 * 10))); do
    b_turn | grep -Eqx "$1" && { sleep 1; return 0; }
    sleep 0.1
  done
  fail "the runner's turn did not reach $1 in $2 s (it is $(b_turn)): $(tail -n 5 "$(b_folder)/capture.log")"
}

b_wait_step() {  # <seconds>: a tool call is running
  local i
  for i in $(seq 1 $(($1 * 10))); do
    [ "$(jq -r '.step // empty' "$(b_folder)/state.json" 2>/dev/null)" != "" ] \
      && [ "$(b_turn)" = working ] && { sleep 1; return 0; }
    sleep 0.1
  done
  fail "no tool call started in $1 s: $(tail -n 5 "$(b_folder)/capture.log")"
}

run_bridge() {
  local out rc used
  ledger_mark b
  out=$(in_home b "$ROOT/bin/fm-spawn.sh" "$ID" "$TMP_ROOT/b/p" claude --scout --backend bridge --spec "$SPEC" 2>&1); rc=$?
  expect_code 0 "$rc" "the bridge spawn$'\n'$out"
  case "$out" in *trust*|*Trust*) fail "a bridge spawn has no trust step: $out" ;; esac
  b_wait idle 60
  grep -q '^\[result\] success' "$(b_folder)/capture.log" \
    || fail "the first prompt ran: $(cat "$(b_folder)/capture.log")"
  row b first-prompt 20

  b_send 'M1 WAIT3'
  b_wait working 10
  row b prompt-running
  b_wait idle 30
  row b prompt-ended 20

  b_send "TOOL Bash {\"command\":\"sh -c 'sleep 600'\",\"run_in_background\":true,\"description\":\"background\"}"
  b_wait working 10
  b_wait idle 30
  row b background-left 20

  b_send "TOOL Bash {\"command\":\"sh -c 'sleep 300'\",\"description\":\"long\"}"
  b_wait_step 30
  row b interrupt-running
  out=$(in_home b "$ROOT/bin/fm-control.sh" "$ID" interrupt 2>&1) || fail "the interrupt: $out"
  b_wait stopped 10
  row b interrupted 8

  touch "$TMP_ROOT/refuse"
  b_send 'M2 refused'
  b_wait 'idle|stopped' 60
  rm -f "$TMP_ROOT/refuse"
  grep -q 'api_error' "$(b_folder)/capture.log" || fail "the refused turn failed: $(tail -n 3 "$(b_folder)/capture.log")"
  row b failed-turn 8

  # The ask, bridge only.
  ledger_mark b
  b_send 'TOOL Bash {"command":"echo ASKME","description":"asks first"}'
  b_wait needs-you 30
  used=$(jq -r '.ask.tool_use_id' "$(b_folder)/state.json")
  out=$(in_home b "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  assert_contains "$out" "state: blocked" "crew state reads the open ask as blocked"
  assert_contains "$out" "(on=josh)" "crew state says the build waits on josh"
  assert_contains "$out" "$used" "crew state names the ask"
  watch_until_wait josh > "$TMP_ROOT/b/ask.wake"
  tail -n 1 "$TMP_ROOT/b/s/fleet-ledger.jsonl" > "$TMP_ROOT/b/ask.lines"
  out=$(in_home b "$ROOT/bin/fm-control.sh" "$ID" interrupt 2>&1) || fail "the interrupt of the ask: $out"
  b_wait stopped 10
  watch_until_wait null >/dev/null
  tail -n 1 "$TMP_ROOT/b/s/fleet-ledger.jsonl" >> "$TMP_ROOT/b/ask.lines"
  printf '%s\n' "$used" > "$TMP_ROOT/b/ask.used"
  rm -f "$TMP_ROOT/b/s/$ID.turn-ended"
  ledger_mark b

  # The close: the runner's own close, as exit and cleanup make it.
  in_home b bash -c '. "$0/bin/fm-backend.sh"; fm_backend_kill bridge "$1"' "$ROOT" "$(b_folder)" \
    || fail "the runner's close"
  row b closed
  # .status stays the builder's own report: supervision wrote none.
  assert_absent "$TMP_ROOT/b/s/$ID.status" "nothing but the builder writes its status log"
  out=$(in_home b "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1) || fail "cleanup after the close: $out"
}

# --- the default run ---------------------------------------------------------------

t_settings() { printf '%s' "$TMP_ROOT/t/wt/.claude/settings.local.json"; }

t_hook() {  # <event> [stdin-json]
  local cmd
  cmd=$(jq -r ".hooks[\"$1\"][0].hooks[0].command" "$(t_settings)")
  [ -n "$cmd" ] && [ "$cmd" != null ] || fail "no $1 hook in $(t_settings)"
  printf '%s' "${2:-{\}}" | sh -c "$cmd" || fail "the $1 hook failed"
}

run_default() {
  local out rc
  ledger_mark t
  out=$(in_t "$ROOT/bin/fm-spawn.sh" "$ID" "$TMP_ROOT/t/p" claude --scout --spec "$SPEC" 2>&1); rc=$?
  expect_code 0 "$rc" "the default spawn$'\n'$out"
  assert_present "$(t_settings)" "the default spawn wrote Claude's hooks"
  # Claude takes the launch instructions as its first prompt.
  t_paint '> the launch instructions'
  t_hook UserPromptSubmit
  t_paint 'ok'
  t_hook Stop '{"background_tasks":[],"session_crons":[]}'
  row t first-prompt 20

  t_paint '> M1'
  t_hook UserPromptSubmit
  row t prompt-running
  t_paint 'answered M1'
  t_hook Stop '{"background_tasks":[],"session_crons":[]}'
  row t prompt-ended 20

  t_paint '> start a background command'
  t_hook UserPromptSubmit
  t_paint 'Bash(sleep 600) running in the background'
  t_hook Stop '{"background_tasks":[{"id":"b1","status":"running"}],"session_crons":[]}'
  row t background-left 20

  t_paint '> run a long command'
  t_hook UserPromptSubmit
  t_paint 'Bash(sleep 300) running'
  row t interrupt-running
  # firstmate's Claude Escape path (bin/fm-send.sh fm_send_record_interrupt):
  # Claude fires no hook for an interrupt.
  in_t "$ROOT/bin/fm-busy-event.sh" apply "$TMP_ROOT/t/s" "$ID" idle \
    --current-gen --source fm-interrupt --event interrupt >/dev/null || fail "the interrupt record"
  t_paint 'Interrupted by user'
  row t interrupted 8

  t_paint '> M2'
  t_hook UserPromptSubmit
  t_paint 'API Error: 401 invalid x-api-key'
  t_hook StopFailure
  row t failed-turn 8

  t_hook SessionEnd
  row t closed
}

# --- the check ----------------------------------------------------------------------

test_bridge_runner_is_supervised_as_any_builder() {
  local port used
  port=$(free_port)
  start_stand_in
  setup_default_home
  start_plane "$port" "$TMP_ROOT/b/h"
  wait_servers "$port"
  setup_bridge_home "$port"
  run_bridge
  run_default
  printf '# bridge\n%s\n# default\n%s\n# times\n%s\n' "$(cat "$TMP_ROOT/b/rows")" "$(cat "$TMP_ROOT/t/rows")" "$(cat "$TMP_ROOT/times")"
  assert_equals "$(cat "$TMP_ROOT/t/rows")" "$(cat "$TMP_ROOT/b/rows")" \
    "the bridge run reads as the default run, step by step"
  pass "a Bridge build's runner is supervised as a pane builder: the same busy record, busy reading, notifications, background record, wakes, and ledger at each step"
}

# The ask's two ledger lines are the ones the Bridge's own work-record test (D8a)
# writes as firstmate's: v, ts, at, event, task, spec, key, on, in that order,
# with at equal to ts, the key bridge:ask:<tool-use id>, and on josh then null.
test_ask_wait_matches_the_bridge_work_record() {
  local used lines
  used=$(cat "$TMP_ROOT/b/ask.used")
  lines=$(cat "$TMP_ROOT/b/ask.lines")
  printf '# the ask\n%s\nwake while it waited: %s\n' "$lines" "$(cat "$TMP_ROOT/b/ask.wake")"
  assert_equals "[\"v\",\"ts\",\"at\",\"event\",\"task\",\"spec\",\"key\",\"on\"]
[\"v\",\"ts\",\"at\",\"event\",\"task\",\"spec\",\"key\",\"on\"]" \
    "$(printf '%s\n' "$lines" | jq -c 'keys_unsorted')" "each line's members, in D8a's order"
  assert_equals "[2,true,\"task.waiting\",\"$ID\",\"$SPEC\",\"bridge:ask:$used\",\"josh\"]
[2,true,\"task.waiting\",\"$ID\",\"$SPEC\",\"bridge:ask:$used\",null]" \
    "$(printf '%s\n' "$lines" | jq -c '[.v, (.at == .ts), .event, .task, .spec, .key, .on]')" "the ask's opening and closing lines"
  case " $(cat "$TMP_ROOT/b/ask.wake") " in
    *" none "*) ;;
    *) fail "the watcher ran past an open ask without waking: $(cat "$TMP_ROOT/b/ask.wake")" ;;
  esac
  case "$(cat "$TMP_ROOT/b/ask.wake")" in
    *stale*|*signal*) fail "an ask waiting on the captain wakes nobody: $(cat "$TMP_ROOT/b/ask.wake")" ;;
  esac
  pass "an open ask is crew state blocked on josh, and its ledger wait opens and closes with exactly D8a's members"
}

fm_test_run test_bridge_runner_is_supervised_as_any_builder test_ask_wait_matches_the_bridge_work_record
