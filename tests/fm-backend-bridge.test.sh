#!/usr/bin/env bash
# tests/fm-backend-bridge.test.sh - the bridge backend (bin/backends/bridge.sh)
# at its dispatcher seam, against tests/bridge-fake-runner.py, a stand-in for
# ripplez's builder runner that speaks its socket verbs and writes its state and
# capture files. Spawn, control, the watcher's busy read, crew state, and
# teardown run through their normal entry points. No model, no CLI, no Bridge:
# the 1Password and Keychain reads the token launcher's sign-in check makes are
# stubs on PATH, so nothing reaches a real account.
# shellcheck disable=SC2016  # $1 inside single quotes belongs to the bash -c snippet br_run forwards.
set -u

unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS FM_BACKEND FM_CLAUDE_ACCOUNT

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 absent"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq absent"; exit 0; }
command -v perl >/dev/null 2>&1 || { echo "skip: perl absent"; exit 0; }

# The runner's socket path must fit 103 characters, so the fixture lives under
# a short temp root rather than a long per-user TMPDIR.
TMPDIR=/tmp
export TMPDIR
TMP_ROOT=$(fm_test_tmproot fmbr)
FAKE_RUNNER="$ROOT/tests/bridge-fake-runner.py"
RUN_TAG=$(printf '%04x' "$(( ($$ + RANDOM) % 65536 ))")
TASK_IDS="$TMP_ROOT/task-ids"
cleanup() {
  local pidfile pid id
  # Every runner and child a case started, by its own recorded pid.
  for pidfile in "$TMP_ROOT"/*/pids; do
    [ -f "$pidfile" ] || continue
    while IFS= read -r pid; do
      [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
    done < "$pidfile"
  done
  if [ -f "$TASK_IDS" ]; then
    while IFS= read -r id; do
      [ -z "$id" ] || rm -rf "/tmp/fm-$id"
    done < "$TASK_IDS"
  fi
  fm_test_cleanup
}
trap cleanup EXIT

# br_case <name> <id-base>: a fresh home with a project, a worktree the fake
# treehouse leases, a brief, a 1Password-reference default account, and stubs
# for the token launcher's Keychain, 1Password, and Claude sign-in reads.
# Sets C (case dir), ID, PROJ, WT, DATA, STATE, CFG, HOMEDIR, FB.
br_case() {
  C="$TMP_ROOT/$1"
  ID="$2$RUN_TAG"
  printf '%s\n' "$ID" >> "$TASK_IDS"
  PROJ="$C/p"; WT="$C/wt"; DATA="$C/d"; STATE="$C/s"; CFG="$C/c"; HOMEDIR="$C/h"; FB="$C/fb"
  mkdir -p "$C"
  fm_git_worktree "$PROJ" "$WT" "fm/$ID" >/dev/null 2>&1
  mkdir -p "$DATA/$ID" "$STATE" "$CFG" "$HOMEDIR/state" "$FB" "$C/uh"
  cat > "$DATA/$ID/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Bridge dispatch.

## Firstmate spec
Verify the bridge lifecycle under test.
EOF
  touch "$STATE/.last-watcher-beat"
  printf 'default op://vault/item/field\n' > "$CFG/claude-accounts"
  cat > "$FB/treehouse" <<SH
#!/usr/bin/env bash
printf 'treehouse %s\n' "\$*" >> '$C/treehouse.log'
case "\$1" in get) printf '%s\n' '$WT' ;; esac
exit 0
SH
  printf '#!/usr/bin/env bash\necho fake-service-key\n' > "$FB/security"
  printf '#!/usr/bin/env bash\necho fake-oauth-value\n' > "$FB/op"
  cat > "$FB/claude" <<'SH'
#!/usr/bin/env bash
[ "$*" = "auth status" ] && { echo '{"loggedIn":true,"authMethod":"oauth_token"}'; exit 0; }
exit 0
SH
  chmod +x "$FB/treehouse" "$FB/security" "$FB/op" "$FB/claude"
}

# br_env <command...>: run a firstmate entry point in the case's home.
br_env() {
  HOME="$C/uh" PATH="$FB:$PATH" FM_BRIDGE_RUNNER_COMMAND="${BR_RUNNER-$FAKE_RUNNER}" \
    FM_BRIDGE_FAKE_LOG="$C/fake.log" FM_BRIDGE_FAKE_TOKEN_FILE="$C/fake.token" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOMEDIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CFG" FM_PROJECTS_OVERRIDE="$C/unused" FM_SPAWN_NO_GUARD=1 \
    FM_GUARD_DONE=1 FM_TEARDOWN_GUARD_DONE=1 FM_CONTROL_POLL=0.05 \
    "$@"
}

br_spawn() {
  br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout --backend bridge 2>&1
}

# Record every pid the case's runner and its child hold, for cleanup.
br_track() {
  local folder="$STATE/$ID.bridge"
  [ -f "$folder/state.json" ] || return 0
  jq -r '.pid, (.processes // [])[].pid' "$folder/state.json" 2>/dev/null >> "$C/pids"
}

br_state() {  # <jq filter>
  jq -r "$1" "$STATE/$ID.bridge/state.json"
}

# br_run <snippet> [args...]: a snippet run with bin/fm-backend.sh and the
# bridge adapter loaded, in the case's home.
br_run() {
  local snippet=$1
  shift
  br_env bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source bridge || exit 1; '"$snippet" "$ROOT" "$@"
}

br_no_start() {  # <label>
  assert_absent "$STATE/$ID.meta" "$1: a refused spawn records nothing"
  [ ! -s "$C/fake.log" ] || fail "$1: a refused spawn must start no runner: $(cat "$C/fake.log")"
  ! grep -q 'treehouse get' "$C/treehouse.log" 2>/dev/null || fail "$1: a refused spawn must lease nothing"
}

test_capability_row() {
  local out marker
  out=$(bash -c '. "$0/bin/fm-backend.sh"
    for c in visible-capture push keys state-verified exit relaunch secondmate remote-secondmate supervisor required-tools; do
      printf "%s=%s\n" "$c" "$(fm_backend_capability bridge "$c")"
    done' "$ROOT") || fail "every capability must answer for bridge: $out"
  [ "$out" = "visible-capture=no
push=no
keys=Escape C-c
state-verified=yes
exit=yes
relaunch=yes
secondmate=no
remote-secondmate=no
supervisor=no
required-tools=uv jq treehouse" ] || fail "bridge capability row differs: $out"
  bash -c '. "$0/bin/fm-backend.sh"; fm_backend_is_known bridge && fm_backend_validate_spawn bridge' "$ROOT" \
    || fail "bridge must be a known, spawn-capable backend"
  # Nothing the runtime carries selects it: only an explicit choice does.
  out=$(env -u TMUX -u HERDR_ENV -u CMUX_WORKSPACE_ID -u TERM_PROGRAM -u REX_BLOCK \
    bash -c '. "$0/bin/fm-backend.sh"; FM_BACKEND_CONFIG_DIR=/nonexistent; unset FM_BACKEND; fm_backend_resolve; printf %s "$FM_BACKEND_RESOLVED"' "$ROOT")
  [ "$out" != bridge ] || fail "bridge must never be auto-detected"
  # Every runtime marker the detector reads, set at once and one at a time,
  # never selects it.
  for marker in TMUX=/tmp/x,1,0 HERDR_ENV=1 CMUX_WORKSPACE_ID=w TERM_PROGRAM=tmux REX_BLOCK=b HC_SESSION=s HC_TERMINAL_ID=t \
    "TMUX=/tmp/x,1,0 HERDR_ENV=1 CMUX_WORKSPACE_ID=w REX_BLOCK=b HC_SESSION=s HC_TERMINAL_ID=t"; do
    # shellcheck disable=SC2086  # each marker word is one NAME=VALUE.
    out=$(env -u FM_BACKEND $marker bash -c '. "$0/bin/fm-backend.sh"; FM_BACKEND_CONFIG_DIR=/nonexistent; fm_backend_resolve 2>/dev/null; printf %s "$FM_BACKEND_RESOLVED"' "$ROOT")
    [ "$out" != bridge ] || fail "runtime marker(s) $marker must never select bridge"
  done
  out=$(FM_BACKEND=bridge bash -c '. "$0/bin/fm-backend.sh"; fm_backend_resolve; printf %s "$FM_BACKEND_RESOLVED"' "$ROOT")
  [ "$out" = bridge ] || fail "FM_BACKEND=bridge must select it, got '$out'"
  # A home's standing config/backend cannot choose it.
  mkdir -p "$TMP_ROOT/cfgsel"
  printf 'bridge\n' > "$TMP_ROOT/cfgsel/backend"
  out=$(env -u FM_BACKEND bash -c '. "$0/bin/fm-backend.sh"; FM_BACKEND_CONFIG_DIR=$1; fm_backend_resolve; printf "rc=%s resolved=%s" "$?" "$FM_BACKEND_RESOLVED"' "$ROOT" "$TMP_ROOT/cfgsel" 2>&1)
  assert_contains "$out" "names bridge, which is chosen per task only: pass --backend bridge or set FM_BACKEND=bridge" "config/backend=bridge is refused with a readable line"
  assert_contains "$out" "rc=1 resolved=" "and resolves to nothing rather than another backend"
  case "$out" in *"resolved=tmux"*|*"resolved=bridge"*) fail "config/backend=bridge must resolve to nothing: $out" ;; esac
  bash -c '. "$0/bin/fm-control-lib.sh"; fm_control_backend_supports_key bridge Escape && fm_control_backend_supports_key bridge C-c && ! fm_control_backend_supports_key bridge Enter && ! fm_control_backend_supports_key bridge C-u && fm_control_backend_state_verified bridge && fm_control_backend_exit_supported bridge && fm_control_backend_relaunch_supported bridge' "$ROOT" \
    || fail "control-lib must read bridge's keys (Escape, C-c), state-verified, exit and relaunch answers"
  pass "bridge: capability row answers every capability, is spawn-capable, and is selected only explicitly"
}

test_spawn_records_and_hides_the_token() {
  local out rc meta folder sha token
  br_case spawn sp
  printf 'url=http://127.0.0.1:9/\nhome=main\n' > "$CFG/bridge-backend"
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "a bridge spawn on the fake runner should succeed"$'\n'"$out"
  assert_contains "$out" "spawned $ID harness=claude kind=scout" "spawn reports the task"
  meta="$STATE/$ID.meta"; folder=$(cd "$STATE" && pwd -P)/$ID.bridge
  assert_grep "backend=bridge" "$meta" "the record names the backend"
  assert_grep "endpoint_task_id=$ID" "$meta" "the record binds the task"
  assert_grep "window=fm-$ID" "$meta" "the record keeps the task label"
  assert_grep "bridge_folder=$folder" "$meta" "the record names the task folder"
  assert_grep "bridge_socket=$folder/runner.sock" "$meta" "the record names the socket"
  assert_grep "bridge_pid=$(br_state .pid)" "$meta" "the record names the runner's own pid"
  assert_grep "bridge_sdk_session_id=$(br_state .sdk_session_id)" "$meta" "the record names the SDK session"
  assert_grep "bridge_incarnation=$(br_state .incarnation)" "$meta" "the record names the runner's incarnation"
  assert_grep "account=op://vault/item/field" "$meta" "the record names the 1Password account"
  [ "$(stat -f %Lp "$meta" 2>/dev/null || stat -c %a "$meta")" = 600 ] || fail "the task record must be mode 600"
  [ "$(stat -f %Lp "$folder" 2>/dev/null || stat -c %a "$folder")" = 700 ] || fail "the task folder must be mode 700"
  sha=$(jq -r .token_sha256 "$C/fake.log")
  [ "${#sha}" -eq 64 ] || fail "the runner must get a per-build token: $(cat "$C/fake.log")"
  assert_grep "bridge_token_sha256=$sha" "$meta" "the record carries the token's SHA-256"
  token=$(cat "$C/fake.token")
  [ "${#token}" -eq 64 ] || fail "the token is 32 bytes as hex"
  if grep -rlF --exclude=fake.token --exclude=fake.log -- "$token" "$C" "/tmp/fm-$ID" 2>/dev/null; then
    fail "the token itself must reach no file"
  fi
  case "$(jq -r '.argv | join(" ")' "$C/fake.log")" in *"$token"*) fail "the token must never ride the runner's argv" ;; esac
  [ "$(jq -r .token_left_in_env "$C/fake.log")" = false ] || fail "nothing else in the runner's environment may carry the token"
  [ "$(jq -r .pgid_is_pid "$C/fake.log")" = true ] || fail "the runner must lead its own process group"
  [ "$(jq -r .cwd "$C/fake.log")" = "$WT" ] || [ "$(jq -r .cwd "$C/fake.log")" = "$(cd "$WT" && pwd -P)" ] \
    || fail "the runner must start in the worktree"
  assert_contains "$(jq -r '.argv | join(" ")' "$C/fake.log")" \
    "--task $ID --home main --worktree $WT --folder $folder --cli $folder/claude --account op://vault/item/field --repo p --bridge http://127.0.0.1:9/" \
    "the runner gets the task, home, worktree, folder, shim, account, repo and Bridge"
  [ "$(jq -r '.env.FM_TASK_ID' "$C/fake.log")" = "$ID" ] || fail "the runner's environment carries FM_TASK_ID"
  [ "$(jq -r '.env.CLAUDE_CONFIG_DIR' "$C/fake.log")" = null ] || fail "a 1Password account runs with CLAUDE_CONFIG_DIR unset"
  [ "$(jq -r '.env.CLAUDE_CODE_SEND_FEEDBACK' "$C/fake.log")" = 0 ] || fail "the feedback flow is off for the CLI"
  [ "$(sed -n 3p "$folder/claude")" = "exec '$ROOT/bin/fm-claude-token-launch.sh' launch 'op://vault/item/field' \"\$@\"" ] \
    || fail "the launch shim runs the token launcher with the SDK's arguments: $(cat "$folder/claude")"
  [ -x "$folder/claude" ] || fail "the launch shim is executable"
  head -n 1 "$folder/fake-sends.log" | jq -e '.text | contains("FIRSTMATE_OP: v1 launch-brief") and contains("Exercise Bridge dispatch.")' >/dev/null \
    || fail "the launch brief must arrive as the runner's first message"
  jq -e '.disableClaudeAiConnectors == true and .feedbackDrafts == "off" and (.permissions.additionalDirectories | length) == 4 and (.hooks.Stop | length) == 1 and (.hooks | has("PermissionRequest") | not)' \
    "$WT/.claude/settings.local.json" >/dev/null || fail "the worktree settings carry the launch's session keys and busy hooks, and no PermissionRequest hook: $(cat "$WT/.claude/settings.local.json")"
  assert_present "$WT/CLAUDE.local.md" "the task-worker channel statement rides CLAUDE.local.md"
  [ "$(git -C "$WT" status --porcelain)" = "" ] || fail "every per-task file is git-excluded"
  # The trust step is skipped: no trust store was written for the worktree.
  [ ! -e "$C/uh/.claude.json" ] || ! grep -qF "$WT" "$C/uh/.claude.json" || fail "a bridge spawn registers no workspace trust"
  pass "fm-spawn --backend bridge: records the runner, its folder, session, and token hash (mode 600), never the token, and sends the brief first"
}

test_refusals_start_nothing() {
  local out rc
  br_case refuse-codex rc
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" codex --scout --backend bridge 2>&1); rc=$?
  expect_code 1 "$rc" "a codex bridge spawn must refuse"$'\n'"$out"
  assert_contains "$out" "backend=bridge runs only the claude harness" "the refusal names the harness"
  br_no_start codex

  br_case refuse-config-backend rb
  printf 'bridge\n' > "$CFG/backend"
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout 2>&1); rc=$?
  expect_code 1 "$rc" "config/backend=bridge must refuse a spawn with no --backend"$'\n'"$out"
  assert_contains "$out" "names bridge, which is chosen per task only" "the config refusal is readable"
  br_no_start config-backend

  br_case refuse-raw rr
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" "claude --model x" --scout --backend bridge 2>&1); rc=$?
  expect_code 1 "$rc" "a raw-command bridge spawn must refuse"$'\n'"$out"
  br_no_start raw

  br_case refuse-ordinary ro
  printf 'default ordinary\n' > "$CFG/claude-accounts"
  printf '{"oauthAccount":{}}' > /dev/null
  out=$(br_spawn); rc=$?
  expect_code 1 "$rc" "an ordinary account must refuse"$'\n'"$out"
  assert_contains "$out" "needs a 1Password-reference Claude account in this pilot; ordinary account 'ordinary' is refused" "the ordinary refusal is readable"
  br_no_start ordinary

  br_case refuse-folder rf
  mkdir -p "$C/acct"
  printf 'default %s\n' "$C/acct" > "$CFG/claude-accounts"
  out=$(br_spawn); rc=$?
  expect_code 1 "$rc" "a folder account must refuse"$'\n'"$out"
  assert_contains "$out" "folder account '$C/acct' is refused" "the folder refusal is readable"
  br_no_start folder

  br_case refuse-none rn
  rm -f "$CFG/claude-accounts"
  out=$(br_spawn); rc=$?
  expect_code 1 "$rc" "no account must refuse"$'\n'"$out"
  assert_contains "$out" "declares no Claude account" "the missing-account refusal is readable"
  br_no_start none

  br_case refuse-contract rk
  out=$(FM_BRIDGE_FAKE_CONTRACT=2 br_spawn); rc=$?
  expect_code 1 "$rc" "a contract mismatch must refuse"$'\n'"$out"
  assert_contains "$out" "the builder runner speaks contract 2; firstmate's bridge backend speaks contract 1; refusing to start" "the contract refusal is readable"
  br_no_start contract

  br_case refuse-config rg
  out=$(BR_RUNNER='' br_spawn); rc=$?
  expect_code 1 "$rc" "a home with no runner= must refuse"$'\n'"$out"
  assert_contains "$out" "needs runner=<absolute path of a ripplez checkout>" "the config refusal names the file's key"
  br_no_start config

  br_case refuse-permission rp
  printf 'auto\n' > "$CFG/claude-permission-mode"
  out=$(br_spawn); rc=$?
  expect_code 1 "$rc" "a non-bypass permission mode must refuse"$'\n'"$out"
  assert_contains "$out" "cannot honor config/claude-permission-mode=auto" "the permission refusal is readable"
  br_no_start permission

  br_case refuse-runner rs
  out=$(FM_BRIDGE_FAKE_REFUSE='another runner holds the lock' br_spawn); rc=$?
  expect_code 1 "$rc" "a runner that refuses to start fails the spawn"$'\n'"$out"
  assert_contains "$out" "builder: another runner holds the lock" "the runner's own refusal line reaches the operator"
  assert_absent "$STATE/$ID.meta" "a failed start leaves no record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "a failed start returns the clean lease"
  pass "fm-spawn --backend bridge: refuses codex, raw commands, ordinary, folder and missing accounts, a contract mismatch, a missing runner, and a non-bypass mode before starting anything"
}

test_failed_start_cleans_up() {
  local out rc lockpid
  # The runner never writes its state before the deadline: the launched
  # process is stopped, nothing stays recorded, and the clean lease goes back.
  br_case slow-start ss
  out=$(FM_BRIDGE_FAKE_START_DELAY=60 FM_BRIDGE_READY_SECONDS=2 br_spawn); rc=$?
  expect_code 1 "$rc" "a runner not ready by the deadline fails the spawn"$'\n'"$out"
  assert_contains "$out" "did not become ready" "the failure is readable"
  lockpid=$(tr -d '[:space:]' < "$STATE/$ID.bridge/runner.lock")
  printf '%s\n' "$lockpid" >> "$C/pids"
  ! kill -0 "$lockpid" 2>/dev/null || fail "the runner launched before its state file must be stopped (pid $lockpid)"
  assert_absent "$STATE/$ID.meta" "a failed start leaves no record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "the clean lease goes back"

  # The runner wrote this start's state but never became ready: it is closed
  # through the close proof against the incarnation it wrote, though the
  # record never named one.
  br_case never-ready nr
  out=$(FM_BRIDGE_FAKE_NEVER_READY=1 FM_BRIDGE_READY_SECONDS=2 br_spawn); rc=$?
  br_track
  expect_code 1 "$rc" "a runner never ready fails the spawn"$'\n'"$out"
  [ "$(br_state .close)" = clean ] || fail "the runner that never became ready was closed cleanly: $out"
  assert_absent "$STATE/$ID.meta" "its proven close undoes the record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "and returns the lease"

  # The runner was ready and its record published, then the start failed: a
  # proven close undoes the record and the lease.
  br_case refused-brief rb
  out=$(FM_BRIDGE_FAKE_REFUSE_SEND=1 br_spawn); rc=$?
  br_track
  expect_code 1 "$rc" "a refused launch brief fails the spawn"$'\n'"$out"
  assert_contains "$out" "refused its launch brief" "the failure is readable"
  [ "$(br_state .close)" = clean ] || fail "the runner was closed cleanly"
  assert_absent "$STATE/$ID.meta" "a proven close undoes the published record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "and returns the lease"

  # The same failure with a close that cannot be proven keeps a record that
  # names the runner, and the lease, so exit and teardown still reach it.
  br_case refused-uncertain ru
  out=$(FM_BRIDGE_FAKE_REFUSE_SEND=1 FM_BRIDGE_FAKE_CHILD=1 FM_BRIDGE_FAKE_CLOSE=uncertain br_spawn); rc=$?
  br_track
  expect_code 1 "$rc" "a refused launch brief fails the spawn"$'\n'"$out"
  assert_contains "$out" "could not be proven closed after the failed spawn" "the kept record is explained"
  assert_grep "bridge_incarnation=$(br_state .incarnation)" "$STATE/$ID.meta" "the kept record names the runner's incarnation"
  ! grep -q 'treehouse return' "$C/treehouse.log" || fail "an unproven close keeps the lease"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  expect_code 1 "$rc" "exit reaches the kept record and refuses the uncertain close"$'\n'"$out"
  assert_contains "$out" "the builder's close was uncertain" "exit names the uncertain close"
  pass "fm-spawn --backend bridge: a failed start stops what it launched, undoes a proven-closed start's record and lease, and keeps a usable record when the close is unproven"
}

# br_backlog_refuses_start: give the case's home a real markdown backlog
# holding its task, and a tasks-axi that refuses the move to In flight.
br_backlog_refuses_start() {
  local real
  real=$(command -v tasks-axi)
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "d/backlog.md"' > "$C/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$DATA/backlog.md"
  ( cd "$C" && "$real" add "$ID" "item for $ID" --kind scout --file "$DATA/backlog.md" >/dev/null ) || fail "add the backlog item"
  cat > "$FB/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "backlog is unwritable"' >&2
  exit 1
fi
exec '$real' "\$@"
SH
  chmod +x "$FB/tasks-axi"
}

test_backlog_failure_closes_before_rollback() {
  local out rc
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped: tasks-axi is not installed"; return 0; }
  # The backlog refuses the move after the runner took its brief, and the
  # runner's close cannot be proven: the record stays for the recovery the
  # message names, with the lease.
  br_case backlog-uncertain bu
  br_backlog_refuses_start
  out=$(FM_BRIDGE_FAKE_CHILD=1 FM_BRIDGE_FAKE_CLOSE=uncertain br_spawn); rc=$?
  br_track
  [ "$rc" -ne 0 ] || fail "a refused backlog move fails the spawn: $out"
  assert_contains "$out" "could not be moved to In flight" "the backlog failure is named"
  assert_contains "$out" "could not be proven closed; its task record and the lease on $WT stay" "the kept record is explained"
  assert_present "$STATE/$ID.meta" "an unproven close keeps the task record"
  assert_grep "bridge_incarnation=$(br_state .incarnation)" "$STATE/$ID.meta" "the kept record names the runner"
  ! grep -q 'treehouse return' "$C/treehouse.log" || fail "an unproven close keeps the lease"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  expect_code 1 "$rc" "the recovery command finds the task and refuses the uncertain close"$'\n'"$out"
  assert_contains "$out" "the builder's close was uncertain" "exit reaches the kept record"
  kill -9 "$(br_state '.left[0]')" 2>/dev/null || true

  # The same failure with a close that is proven undoes the record and lease.
  br_case backlog-clean bk
  br_backlog_refuses_start
  out=$(FM_BRIDGE_FAKE_CHILD=1 br_spawn); rc=$?
  br_track
  [ "$rc" -ne 0 ] || fail "a refused backlog move fails the spawn: $out"
  assert_contains "$out" "its builder runner was closed and the close proven, and its record removed" "the proven close is named"
  [ "$(br_state .close)" = clean ] || fail "the runner was closed cleanly"
  assert_absent "$STATE/$ID.meta" "a proven close undoes the record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "and returns the lease"
  pass "fm-spawn --backend bridge: a backlog failure after the brief closes the runner before the rollback, keeping the record and lease when the close is unproven"
}

test_record_private_with_tracing() {
  local out rc
  br_case tracing tr
  # This home's frozen session decision turns tracing on (bin/fm-trace-context-lib.sh).
  printf '%s\n' "$$" > "$STATE/.lock"
  printf '%s on\n' "$$" > "$STATE/.trace-context-effective"
  out=$( (umask 022; br_spawn) ); rc=$?
  br_track
  expect_code 0 "$rc" "a traced bridge spawn"$'\n'"$out"
  grep -Eq '^traceparent=00-[0-9a-f]{32}-[0-9a-f]{16}-01$' "$STATE/$ID.meta" || fail "the record carries the trace: $(cat "$STATE/$ID.meta")"
  [ "$(jq -r .env.TRACEPARENT "$C/fake.log")" != null ] || fail "the runner's environment carries the trace"
  [ "$(jq -r .meta_mode "$C/fake.log")" = 0o600 ] || fail "the record is mode 600 as the runner starts, tracing on: $(jq -r .meta_mode "$C/fake.log")"
  br_env "$ROOT/bin/fm-control.sh" "$ID" exit >/dev/null 2>&1 || fail "exit"
  pass "fm-spawn --backend bridge: with tracing on, the record is mode 600 when the runner starts"
}

test_secondmate_refused() {
  local out rc
  br_case refuse-mate rm
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$C/matehome" claude --secondmate --backend bridge 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a bridge secondmate must refuse"
  assert_contains "$out" "backend=bridge does not support --secondmate" "the secondmate refusal is readable"
  assert_absent "$STATE/$ID.meta" "a refused secondmate records nothing"
  pass "fm-spawn --backend bridge --secondmate: refused by the capability row"
}

test_remote_secondmate_refused() {
  local out rc
  br_case refuse-remote rm
  printf '%s\n' "- rmate$RUN_TAG - a remote mate (host: farhost; root: /r; home: /r/h; scope: tests; projects: none; added 2026-12-12)" > "$DATA/secondmates.md"
  for tool in ssh scp rsync; do
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" %s "$*" >> %q\nexit 0\n' "$tool" "$C/remote.log" > "$FB/$tool"
    chmod +x "$FB/$tool"
  done
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "rmate$RUN_TAG" --secondmate --backend bridge 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a remote bridge secondmate must refuse"$'\n'"$out"
  assert_contains "$out" "a remote secondmate runs only on the herdr or rex backend, not 'bridge'" "the remote refusal is readable"
  [ ! -s "$C/remote.log" ] || fail "a refused remote secondmate makes no remote call, sync or launch: $(cat "$C/remote.log")"
  [ ! -s "$C/fake.log" ] || fail "no runner starts"
  assert_absent "$STATE/rmate$RUN_TAG.meta" "a refused remote secondmate records nothing"
  pass "fm-spawn --backend bridge on a remote secondmate: refused by the capability row before any remote call, sync or launch"
}

test_long_folder_refused() {
  local out rc long
  br_case long-folder lf
  long=$(printf 'x%.0s' $(seq 1 90))
  mkdir -p "$C/$long/s"
  out=$(br_env env FM_STATE_OVERRIDE="$C/$long/s" "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout --backend bridge 2>&1); rc=$?
  expect_code 1 "$rc" "a task folder too long for the socket must refuse"$'\n'"$out"
  assert_contains "$out" "too long for the runner's socket" "the refusal names the socket limit"
  [ ! -s "$C/fake.log" ] || fail "nothing starts"
  pass "fm-spawn --backend bridge: refuses a task folder whose socket path would not fit"
}

test_control_and_crew_state() {
  local out rc
  br_case control ct
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  out=$(br_run 'printf "%s %s %s" "$(fm_backend_busy_state bridge "$1")" "$(fm_backend_agent_state bridge "$1")" "$(fm_backend_composer_state bridge "$1")"' "$STATE/$ID.bridge")
  [ "$out" = "idle alive empty" ] || fail "an idle runner reads idle, alive, ready; got '$out'"
  out=$(br_run 'fm_backend_send_text_submit bridge "$1" "HOLD this turn" 1 0 0' "$STATE/$ID.bridge")
  [ "$out" = empty ] || fail "a message reaches the runner, got '$out'"
  [ "$(br_state .turn)" = working ] || fail "a held turn is working"
  out=$(br_env "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  assert_contains "$out" "state: working" "crew state reads a working runner as working"
  assert_contains "$out" "bridge-native" "crew state names the runner's own state as its source"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" interrupt 2>&1); rc=$?
  expect_code 0 "$rc" "interrupt"$'\n'"$out"
  assert_contains "$out" "cancel=was=working" "the interrupt reaches the socket and ends the working turn"
  [ "$(br_state .turn)" = stopped ] || fail "the interrupted turn is stopped"
  br_run 'fm_backend_send_text_submit bridge "$1" "HOLD again" 1 0 0 >/dev/null; fm_backend_send_key bridge "$1" C-c' "$STATE/$ID.bridge" \
    || fail "C-c is an interrupt too"
  [ "$(br_state .turn)" = stopped ] || fail "C-c ends the turn"
  br_run 'fm_backend_send_key bridge "$1" Enter' "$STATE/$ID.bridge" 2>/dev/null && fail "no other key is delivered"
  # The ordinary steer: fm-send.sh records the message in the task's inbox and
  # rings the idle runner (its composer verdict reads ready) with the doorbell.
  out=$(br_env "$ROOT/bin/fm-send.sh" "$ID" "please also check the docs" 2>&1); rc=$?
  expect_code 0 "$rc" "an fm-send steer to an idle runner"$'\n'"$out"
  ls "$STATE/$ID.inbox"/*.msg >/dev/null 2>&1 || fail "the steer is a durable inbox record"
  grep -q 'please also check the docs' "$STATE/$ID.inbox"/*.msg || fail "the inbox record holds the steer"
  tail -n 1 "$STATE/$ID.bridge/fake-sends.log" | jq -e '.text | contains("instruction") or contains("inbox")' >/dev/null \
    || fail "the runner got the doorbell line: $(tail -n 1 "$STATE/$ID.bridge/fake-sends.log")"
  # Escape through fm-send's key path is the runner's interrupt.
  for _ in $(seq 1 50); do [ "$(br_state .turn)" = idle ] && break; sleep 0.1; done
  br_run 'fm_backend_send_text_submit bridge "$1" "HOLD for escape" 1 0 0 >/dev/null' "$STATE/$ID.bridge"
  [ "$(br_state .turn)" = working ] || fail "a held turn is working"
  out=$(br_env "$ROOT/bin/fm-send.sh" "$ID" --key Escape 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send --key Escape"$'\n'"$out"
  [ "$(br_state .turn)" = stopped ] || fail "Escape through fm-send ends the turn: $(br_state .turn)"
  assert_contains "$(br_run 'fm_backend_capture bridge "$1" 5' "$STATE/$ID.bridge")" "[user] HOLD again" "capture reads the transcript"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  expect_code 0 "$rc" "exit"$'\n'"$out"
  assert_contains "$out" "stopped $ID" "exit stops the runner"
  [ "$(br_state .close)" = clean ] || fail "exit is the runner's clean close"
  [ "$(br_run 'fm_backend_agent_state bridge "$1"' "$STATE/$ID.bridge")" = dead ] || fail "a closed runner reads dead"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  expect_code 0 "$rc" "a second exit"$'\n'"$out"
  pass "fm-control.sh and fm-send.sh on bridge: Escape and C-c interrupt through the socket, an ordinary steer rings an idle runner, exit is a confirmed close, crew state reads the runner"
}

test_relaunch_fresh_and_resume() {
  local out rc first fresh
  br_case relaunch rl
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  first=$(br_state .sdk_session_id)
  [ -n "$first" ] && [ "$first" != null ] || fail "the first start records a session"
  # The record is the authority for the session to carry on: make it differ
  # from what the runner's own state file says, as after a session the record
  # kept while the state file moved on.
  sed -i.bak "s/^bridge_sdk_session_id=.*/bridge_sdk_session_id=recorded-session-1/" "$STATE/$ID.meta" && rm -f "$STATE/$ID.meta.bak"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "carry on" 2>&1); rc=$?
  br_track
  expect_code 0 "$rc" "a relaunch without --fresh-conversation"$'\n'"$out"
  assert_contains "$(tail -n 1 "$C/fake.log" | jq -r '.argv | join(" ")')" "--resume recorded-session-1" \
    "it carries on the session the record names, not the state file's $first"
  assert_grep "bridge_sdk_session_id=recorded-session-1" "$STATE/$ID.meta" "the session stays recorded"
  [ "$(tail -n 2 "$C/fake.log" | jq -sr '.[0].token_sha256 != .[1].token_sha256')" = true ] || fail "each start gets a new token"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "fresh" --fresh-conversation 2>&1); rc=$?
  br_track
  expect_code 0 "$rc" "a relaunch with --fresh-conversation"$'\n'"$out"
  case "$(tail -n 1 "$C/fake.log" | jq -r '.argv | join(" ")')" in *--resume*) fail "a fresh conversation starts a new SDK session" ;; esac
  fresh=$(sed -n 's/^bridge_sdk_session_id=//p' "$STATE/$ID.meta" | tail -n 1)
  [ -n "$fresh" ] || fail "the fresh session is recorded: $(cat "$STATE/$ID.meta")"
  [ "$fresh" = "$(br_state .sdk_session_id)" ] || fail "the record names the new runner's session"
  [ "$fresh" != recorded-session-1 ] && [ "$fresh" != "$first" ] || fail "the fresh session differs from every earlier one, got '$fresh'"
  assert_grep "bridge_token_sha256=$(tail -n 1 "$C/fake.log" | jq -r .token_sha256)" "$STATE/$ID.meta" "the record carries the newest token's hash"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" resume 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-control resume stays refused"
  br_env "$ROOT/bin/fm-control.sh" "$ID" exit >/dev/null 2>&1 || fail "exit"
  pass "fm-control.sh relaunch on bridge: resumes the session the record names, or records a new, different one with --fresh-conversation"
}

test_teardown_clean_and_uncertain() {
  local out rc child folder
  br_case teardown td
  out=$(FM_BRIDGE_FAKE_CHILD=1 br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  folder="$STATE/$ID.bridge"
  # The runner and a child it started in a session of its own: both must be
  # gone by the time Treehouse gets the slot back.
  br_state '.pid, .processes[0].pid' > "$C/watch-pids"
  [ "$(wc -l < "$C/watch-pids" | tr -d ' ')" = 2 ] || fail "the runner and its child are recorded"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  expect_code 0 "$rc" "teardown"$'\n'"$out"
  ! grep -q 'alive at return' "$C/treehouse.log" || fail "the runner and its child must be gone before the slot returns: $(cat "$C/treehouse.log")"
  assert_absent "$folder" "teardown removes the runner's folder"
  assert_absent "$STATE/$ID.meta" "teardown removes the record"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "teardown returns the lease"
  case "$out" in *"reaping leaked"*) fail "the runner closes before any reaping: $out" ;; esac

  br_case teardown-uncertain tu
  out=$(FM_BRIDGE_FAKE_CHILD=1 FM_BRIDGE_FAKE_CLOSE=uncertain br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  child=$(br_state '.processes[0].pid')
  out=$(FM_BRIDGE_FAKE_CLOSE=uncertain br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  expect_code 1 "$rc" "an uncertain close must refuse teardown, even forced"$'\n'"$out"
  assert_contains "$out" "the builder's close was uncertain; pids $child may still hold its worktree; refusing cleanup" "the refusal names the pid left"
  assert_present "$STATE/$ID.meta" "an uncertain close keeps the record"
  ! grep -q 'treehouse return' "$C/treehouse.log" || fail "an uncertain close keeps the lease"
  kill -0 "$child" 2>/dev/null || fail "the child the close left is the case's to clean"
  kill -9 "$child" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done
  # The pid is gone now, but nothing proves the close was clean: the record
  # and lease stay for a person to inspect.
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  expect_code 1 "$rc" "an uncertain close stays refused once its pids are gone"$'\n'"$out"
  assert_contains "$out" "the builder's close was uncertain" "the refusal still names the uncertain close"
  ! grep -q 'treehouse return' "$C/treehouse.log" || fail "the lease stays"
  pass "fm-teardown.sh on bridge: a clean close ends the runner and a child in its own session before the slot returns; an uncertain one refuses, naming the pids, and stays refused"
}

# br_refused <label> <out> <rc> <expected line>: exit or teardown refused and
# kept the record and the lease.
br_refused() {
  expect_code 1 "$3" "$1 must refuse"$'\n'"$2"
  assert_contains "$2" "$4" "$1: the refusal says why"
  assert_present "$STATE/$ID.meta" "$1: the record stays"
  ! grep -q 'treehouse return' "$C/treehouse.log" || fail "$1: the lease stays"
}

test_close_waits_for_runner_exit() {
  local out rc
  br_case slow-close sc
  out=$(FM_BRIDGE_FAKE_EXIT_DELAY=15 br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"

  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  expect_code 0 "$rc" "exit waits for a runner that replies to close and takes 15 seconds to exit"$'\n'"$out"
  assert_contains "$out" "stopped $ID" "exit reports the confirmed stop"
  pass "bridge exit waits for a runner that takes 15 seconds to exit after its close reply"
}

test_close_refuses_runner_still_alive() {
  local out rc pid
  br_case stuck-close sk
  out=$(FM_BRIDGE_FAKE_EXIT_DELAY=60 br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  pid=$(br_state .pid)

  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  br_refused "teardown of a runner still alive after close" "$out" "$rc" "the builder runner (pid $pid) did not exit after close"
  [ "$(br_state .close)" = clean ] || fail "the still-live runner reported a clean close"
  kill -0 "$pid" 2>/dev/null || fail "the refused runner is still alive"
  pass "bridge teardown refuses cleanup when the runner stays alive after its close reply"
}

test_close_needs_positive_proof() {
  local out rc pid child folder
  # A runner killed without its close: no close recorded, nothing left running.
  br_case killed kl
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  pid=$(br_state .pid)
  kill -9 "$pid" 2>/dev/null
  for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  [ "$(br_state .close)" = null ] || fail "a killed runner records no close"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit of a runner killed without a close" "$out" "$rc" "ended without recording a clean close"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  br_refused "forced teardown of a runner killed without a close" "$out" "$rc" "ended without recording a clean close"

  # A missing state file proves nothing.
  br_case nostate ns
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  folder="$STATE/$ID.bridge"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1) || fail "a clean exit: $out"
  rm -f "$folder/state.json"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit with no state file" "$out" "$rc" "state.json is missing"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  br_refused "forced teardown with no state file" "$out" "$rc" "state.json is missing"

  # A runner that reports clean while a process it recorded still runs.
  br_case lie li
  out=$(FM_BRIDGE_FAKE_CHILD=1 FM_BRIDGE_FAKE_CLOSE=lie br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  child=$(br_state '.processes[0].pid')
  out=$(FM_BRIDGE_FAKE_CLOSE=lie br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit after a clean report with a recorded process alive" "$out" "$rc" "reported a clean close, but pids $child it recorded still run"
  [ "$(br_state .close)" = clean ] || fail "the fake did report clean"
  kill -0 "$child" 2>/dev/null || fail "the recorded child is still running"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  br_refused "forced teardown after a clean report with a recorded process alive" "$out" "$rc" "pids $child it recorded still run"
  # The runner's final list is empty now, so firstmate's close-watch is the
  # only record of that child: a journal that cannot be read whole refuses.
  folder="$STATE/$ID.bridge"
  [ "$(br_state '.processes | length')" = 0 ] || fail "the lying close dropped the child from its list"
  assert_grep "$child"$'\t' "$folder/close-watch" "close-watch keeps the child the close dropped"
  cp "$folder/close-watch" "$C/close-watch.keep"
  chmod 000 "$folder/close-watch"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  chmod 600 "$folder/close-watch"
  br_refused "exit with an unreadable close-watch" "$out" "$rc" "close-watch) is unreadable or damaged"
  printf 'not a pid line\n' >> "$folder/close-watch"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  br_refused "forced teardown with a damaged close-watch" "$out" "$rc" "close-watch) is unreadable or damaged"
  rm -f "$folder/close-watch"
  ln -s "$C/close-watch.keep" "$folder/close-watch"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit with a symlinked close-watch" "$out" "$rc" "close-watch) is unreadable or damaged"
  rm -f "$folder/close-watch"
  cp "$C/close-watch.keep" "$folder/close-watch"
  # A process list with an entry that is not a process proves nothing.
  cp "$folder/state.json" "$C/state.keep"
  jq '.processes = ["sleep"]' "$C/state.keep" > "$folder/state.json"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit with a malformed process entry" "$out" "$rc" "holds no valid process list"
  kill -9 "$child" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done
  # A clean close must hold together: its turn ended and nothing listed.
  jq '.turn = "idle"' "$C/state.keep" > "$folder/state.json"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1); rc=$?
  br_refused "exit with a clean close whose turn never ended" "$out" "$rc" "records a clean close that does not hold together"
  # With the child gone and the files whole, the same close is proven.
  cp "$C/state.keep" "$folder/state.json"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1) || fail "a whole, clean close with nothing left passes: $out"
  pass "bridge exit and teardown each refuse without positive proof: a runner killed without a close, a missing state file, a clean report while a recorded process runs, an unreadable, damaged or symlinked close-watch, a malformed process entry, and a clean close that does not hold together"
}

# br_view <label>: firstmate's view of the case's build through its normal
# entry points, with the task id and times taken out: crew state, then the
# busy, agent and composer readings, then exit's outcome.
br_view() {
  local out
  out=$(br_env "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  printf '%s\n' "$out" | sed -e "s/$ID/<id>/g" -e 's/[0-9][0-9]*s\b/<n>s/g' -e 's/[0-9]\{4\}-[0-9-]*T[0-9:.+Z-]*/<t>/g' \
    -e "s#$C/#<case>/#g" -e "s#$(cd "$C" && pwd -P)/#<case>/#g"
  br_run 'printf "%s %s %s\n" "$(fm_backend_busy_state bridge "$1")" "$(fm_backend_agent_state bridge "$1")" "$(fm_backend_composer_state bridge "$1")"' "$STATE/$ID.bridge"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1) || out="refused: $out"
  printf '%s\n' "$out" | sed -e "s/$ID/<id>/g" -e "s#$C/#<case>/#g" -e "s#$(cd "$C" && pwd -P)/#<case>/#g"
}

test_bridge_unreachable_same_view() {
  local out rc port spid up down
  # The Bridge up: a stand-in that answers every runner route.
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  python3 - "$port" > "$TMP_ROOT/bridge-up.log" 2>&1 <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(b'{"ok": true, "acked": 0}')
    def log_message(self, *a):
        sys.stdout.write(self.path + "\n"); sys.stdout.flush()
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
  spid=$!
  mkdir -p "$TMP_ROOT/bridge-up-server"
  echo "$spid" >> "$TMP_ROOT/bridge-up-server/pids"
  for _ in $(seq 1 50); do grep -q . "$TMP_ROOT/bridge-up.log" 2>/dev/null && break; python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', $port), 0.2)" 2>/dev/null && break; sleep 0.1; done

  br_case bridge-up bu
  printf 'url=http://127.0.0.1:%s/\n' "$port" > "$CFG/bridge-backend"
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "a spawn with the Bridge up"$'\n'"$out"
  for _ in $(seq 1 50); do grep -q '"register' "$STATE/$ID.bridge/fake-bridge.log" 2>/dev/null && break; sleep 0.1; done
  assert_contains "$(cat "$STATE/$ID.bridge/fake-bridge.log")" '"route": "/api/builds/register", "said": "http 200"' "the runner registers with the Bridge up"
  up=$(br_view)

  br_case bridge-down bd
  printf 'url=http://127.0.0.1:1/\n' > "$CFG/bridge-backend"
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "a spawn with the Bridge down still runs"$'\n'"$out"
  for _ in $(seq 1 50); do grep -q '"register' "$STATE/$ID.bridge/fake-bridge.log" 2>/dev/null && break; sleep 0.1; done
  assert_contains "$(cat "$STATE/$ID.bridge/fake-bridge.log")" '"route": "/api/builds/register", "said": "unreachable' "the runner really tries to register with the Bridge down"
  down=$(br_view)
  kill "$spid" 2>/dev/null || true
  wait "$spid" 2>/dev/null || true

  assert_equals "$up" "$down" "firstmate's view is the same with the Bridge up and down"
  assert_contains "$up" "stopped <id>" "and exit closes the runner either way"
  pass "bridge: firstmate's view (crew state, busy, agent and composer readings, exit) is the same with the Bridge up and down, while the runner really registers or fails to"
}

test_endpoint_validation() {
  local meta out real
  mkdir -p "$TMP_ROOT/vs" "$TMP_ROOT/elsewhere/v1.bridge"
  meta="$TMP_ROOT/vs/v1.meta"
  real=$(cd "$TMP_ROOT/vs" && pwd -P)
  br_validate() {
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "$1" v1 && printf "%s|%s" "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"' "$ROOT" "$meta" 2>&1
  }
  fm_write_meta "$meta" "window=fm-v1" "endpoint_task_id=v1" "worktree=/w" "project=/p" "backend=bridge" "bridge_folder=$real/v1.bridge"
  out=$(br_validate) || fail "a well-formed bridge record validates: $out"
  [ "$out" = "bridge|$real/v1.bridge" ] || fail "the validated target is the folder, got '$out'"
  fm_write_meta "$meta" "window=fm-v1" "endpoint_task_id=v1" "worktree=/w" "project=/p" "backend=bridge" "bridge_folder=$real/other.bridge"
  br_validate >/dev/null && fail "a folder that is not the task's own must refuse"
  # Another home's folder for the same task id: the basename matches, the place does not.
  fm_write_meta "$meta" "window=fm-v1" "endpoint_task_id=v1" "worktree=/w" "project=/p" "backend=bridge" "bridge_folder=$(cd "$TMP_ROOT/elsewhere" && pwd -P)/v1.bridge"
  out=$(br_validate) && fail "a same-named folder in another place must refuse: $out"
  assert_contains "$out" "Bridge endpoint metadata for task v1 is malformed or inconsistent" "the foreign folder refusal is readable"
  # The task's own place, but a symlink to elsewhere.
  ln -s "$TMP_ROOT/elsewhere/v1.bridge" "$real/v1.bridge"
  fm_write_meta "$meta" "window=fm-v1" "endpoint_task_id=v1" "worktree=/w" "project=/p" "backend=bridge" "bridge_folder=$real/v1.bridge"
  br_validate >/dev/null && fail "a symlinked task folder must refuse"
  rm -f "$real/v1.bridge"
  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_meta_for_window "$1" "$2"' "$ROOT" "$real/v1.bridge" "$TMP_ROOT/vs")
  [ "$out" = "$meta" ] || fail "a recorded folder maps back to its record, got '$out'"
  pass "fm-backend.sh: validates a bridge record only against its own canonical task folder beside it, never another place or a symlink, and maps the folder back"
}

test_misplaced_folder_resolves_nothing() {
  local out rc a_vars a_folder sends b_meta
  # Home A runs the task's runner.
  br_case foreign-a fo
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  br_run 'fm_backend_send_text_submit bridge "$1" "first message" 1 0 0 >/dev/null' "$STATE/$ID.bridge"
  a_vars=("$C" "$STATE" "$DATA" "$CFG" "$HOMEDIR" "$FB")
  a_folder=$(sed -n 's/^bridge_folder=//p' "$STATE/$ID.meta")
  sends=$(wc -l < "$a_folder/fake-sends.log" 2>/dev/null | tr -d ' ')
  # Home B holds a record for the same task id whose pointer names A's folder.
  br_case foreign-b fo
  b_meta="$STATE/$ID.meta"
  cp "${a_vars[1]}/$ID.meta" "$b_meta"
  chmod 600 "$b_meta"
  out=$(br_run 'fm_backend_target_of_meta "$1"; echo "rc=$?"' "$b_meta")
  [ "$out" = "rc=0" ] || fail "the shared resolver gives a misplaced pointer no target, got '$out'"
  out=$(br_run 'fm_backend_resolve_selector "$1" "$2"' "$ID" "$STATE" 2>&1) && fail "selector resolution must refuse a misplaced pointer: $out"
  out=$(br_env "$ROOT/bin/fm-send.sh" "$ID" "steer for B only" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-send.sh must not deliver through a misplaced pointer: $out"
  [ "$(wc -l < "$a_folder/fake-sends.log" 2>/dev/null | tr -d ' ')" = "$sends" ] || fail "A's runner received nothing from B"
  out=$(br_env "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  case "$out" in *"state: idle"*|*"bridge-native"*) fail "B's crew state must not read A's runner: $out" ;; esac
  # A's own record, beside its folder, resolves.
  out=$(br_run 'fm_backend_target_of_meta "$1"' "${a_vars[1]}/$ID.meta")
  [ "$out" = "$a_folder" ] || fail "A's own record resolves to its folder, got '$out'"
  C=${a_vars[0]}; STATE=${a_vars[1]}; DATA=${a_vars[2]}; CFG=${a_vars[3]}; HOMEDIR=${a_vars[4]}; FB=${a_vars[5]}
  br_env "$ROOT/bin/fm-control.sh" "$ID" exit >/dev/null 2>&1 || fail "exit A"
  pass "bridge: a record whose folder pointer names another home's runner resolves to no target, so fm-send.sh and crew state never reach that runner"
}

test_failed_relaunch_keeps_a_close_binding() {
  local out rc inc
  br_case relaunch-refused rr
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  # The replacement refuses before it writes any state: the record keeps the
  # binding to the runner the relaunch closed, whose state file is still there.
  out=$(FM_BRIDGE_FAKE_REFUSE="refused for the test" br_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note again --fresh-conversation 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a refused replacement fails the relaunch: $out"
  [ "$(br_state .close)" = clean ] || fail "the old runner was closed cleanly by the relaunch"
  inc=$(br_state .incarnation)
  assert_grep "bridge_incarnation=$inc" "$STATE/$ID.meta" "the record still binds the closed runner"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1) || fail "exit proves the kept binding's clean close: $out"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "after the refusal" --fresh-conversation 2>&1); rc=$?
  br_track
  expect_code 0 "$rc" "a later relaunch is not stranded"$'\n'"$out"

  # The replacement writes its state, never becomes ready, and its close is
  # proven: the record binds it, so exit and teardown still prove the close.
  out=$(FM_BRIDGE_FAKE_NEVER_READY=1 FM_BRIDGE_READY_SECONDS=2 br_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note again --fresh-conversation 2>&1); rc=$?
  br_track
  [ "$rc" -ne 0 ] || fail "a replacement never ready fails the relaunch: $out"
  [ "$(br_state .close)" = clean ] || fail "the replacement was closed cleanly: $out"
  inc=$(br_state .incarnation)
  assert_grep "bridge_incarnation=$inc" "$STATE/$ID.meta" "the record binds the replacement whose close was proven"
  out=$(br_env "$ROOT/bin/fm-teardown.sh" "$ID" --force 2>&1); rc=$?
  expect_code 0 "$rc" "teardown proves the replacement's close"$'\n'"$out"
  assert_grep "treehouse return --force $WT" "$C/treehouse.log" "and returns the lease"
  pass "fm-control.sh relaunch on bridge: a replacement that fails before writing state keeps the prior close binding, and one closed with proof before ready is recorded, so neither strands the lease"
}

test_watcher_reports_a_dead_runner() {
  local out rc key folder pid wpid i
  br_case watcher wt
  out=$(br_spawn); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  folder="$STATE/$ID.bridge"
  pid=$(br_state .pid)
  # The runner dies without a close: its state file still says idle.
  kill -9 "$pid" 2>/dev/null
  for i in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  [ "$(br_run 'fm_backend_agent_state bridge "$1"' "$folder")" = dead ] || fail "a runner gone without a close reads dead"
  key=$(bash -c '. "$0/bin/fm-watch-key-lib.sh"; window_key "$1"' "$ROOT" "$folder")
  printf '1\n' > "$STATE/.stale-since-$key"
  touch -t 200001010000 "$STATE/$ID.meta"
  out="$C/watch.out"
  br_env env FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_STALE_ESCALATE_SECS=1 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  wpid=$!
  printf '%s\n' "$wpid" >> "$C/pids"
  for i in $(seq 1 300); do kill -0 "$wpid" 2>/dev/null || break; sleep 0.1; done
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  assert_contains "$(cat "$out")" "agent dead - the endpoint is still there with no agent running in it, so this is not a wedge" \
    "the watcher reports a dead runner once, as a dead agent rather than a wedge"
  pass "fm-watch.sh on bridge: a runner gone without a close wakes firstmate once as a dead agent, not a wedge"
}

test_open_ask_is_a_wait_on_the_captain() {
  local out rc folder wpid i
  br_case ask ak
  : > "$CFG/fleet-ledger"
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout --backend bridge --spec acme/sample#7 2>&1); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  folder="$STATE/$ID.bridge"
  out=$(br_run 'fm_backend_send_text_submit bridge "$1" "ASK toolu_01Fake-ask_9" 1 0 0' "$folder")
  [ "$out" = empty ] || fail "the message reaches the runner, got '$out'"
  [ "$(br_state .turn)" = needs-you ] || fail "the fake opened its ask"
  out=$(br_env "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  assert_contains "$out" "state: blocked" "crew state reads an open ask as blocked"
  assert_contains "$out" "on=josh" "crew state says whom the build waits on"
  assert_contains "$out" "toolu_01Fake-ask_9" "crew state names the ask"
  # One watcher run: its per-poll read writes the wait; nothing else wakes it.
  br_env env FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$C/watch1.out" 2>&1 &
  wpid=$!
  printf '%s\n' "$wpid" >> "$C/pids"
  for i in $(seq 1 100); do
    [ -f "$folder/ledger-ask" ] && break
    kill -0 "$wpid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  assert_equals "{\"event\":\"task.waiting\",\"task\":\"$ID\",\"spec\":\"acme/sample#7\",\"key\":\"bridge:ask:toolu_01Fake-ask_9\",\"on\":\"josh\"}" \
    "$(jq -c 'select(.event == "task.waiting") | del(.v, .ts, .at)' "$STATE/fleet-ledger.jsonl")" \
    "the watcher records the open ask as the ledger's wait on josh"
  # A second read with the ask still open writes nothing more.
  br_run 'fm_backend_bridge_ask_sync "$2" "$3" "$4" "$1"' "$folder" "$STATE" "$CFG" "$ID" || fail "a repeated read failed"
  [ "$(jq -c 'select(.event == "task.waiting")' "$STATE/fleet-ledger.jsonl" | wc -l | tr -d ' ')" = 1 ] \
    || fail "an ask still open is recorded once"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" interrupt 2>&1); rc=$?
  expect_code 0 "$rc" "interrupt"$'\n'"$out"
  assert_contains "$out" "cancel=was=needs-you" "the interrupt ends the waiting turn"
  br_run 'fm_backend_bridge_ask_sync "$2" "$3" "$4" "$1"' "$folder" "$STATE" "$CFG" "$ID" || fail "the closing read failed"
  assert_equals "{\"event\":\"task.waiting\",\"task\":\"$ID\",\"spec\":\"acme/sample#7\",\"key\":\"bridge:ask:toolu_01Fake-ask_9\",\"on\":null}" \
    "$(jq -c 'select(.event == "task.waiting") | del(.v, .ts, .at)' "$STATE/fleet-ledger.jsonl" | tail -n 1)" \
    "the ask's end closes the wait"
  assert_absent "$folder/ledger-ask" "nothing is remembered once the ask closed"
  out=$(br_env "$ROOT/bin/fm-crew-state.sh" "$ID" 2>&1)
  case "$out" in *"state: blocked"*) fail "an ended ask no longer blocks: $out" ;; esac
  br_env "$ROOT/bin/fm-control.sh" "$ID" exit >/dev/null 2>&1 || fail "exit"
  pass "bridge: an open ask is crew state blocked on josh and the ledger wait bridge:ask:<id>, closed once when it ends"
}

# br_watch_once <out-file> [env...]: one bounded watcher run in the case's
# home, with the wedge threshold crossed at once: the window's stale timer is
# old and its record untouched for years.
br_watch_once() {
  local out=$1 key wpid i
  shift
  key=$(bash -c '. "$0/bin/fm-watch-key-lib.sh"; window_key "$1"' "$ROOT" "$STATE/$ID.bridge")
  printf '1\n' > "$STATE/.stale-since-$key"
  touch -t 200001010000 "$STATE/$ID.meta"
  br_env env FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_STALE_ESCALATE_SECS=1 \
    FM_BRIDGE_PROBE_SECONDS=2 "$@" "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  wpid=$!
  printf '%s\n' "$wpid" >> "$C/pids"
  for i in $(seq 1 "${BR_WATCH_POLLS:-300}"); do kill -0 "$wpid" 2>/dev/null || break; sleep 0.1; done
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
}

# br_drain_ack: what firstmate does with each wake: drain the home's wake
# queue and run the acknowledgement it asks for, so the next watcher run
# starts from a handled queue.
br_drain_ack() {
  local out seq gen
  out=$(br_env "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "the wake drain: $out"
  seq=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\).*/\1/p' | tail -n 1)
  gen=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\).*/\1/p' | tail -n 1)
  [ -n "$seq" ] || return 0
  br_env "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" ${gen:+--recovery-generation "$gen"} >/dev/null 2>&1 \
    || fail "the wake acknowledgement: $out"
}

test_ask_wait_against_the_wedge_threshold() {
  local out rc folder pid
  br_case ask-wedge aw
  : > "$CFG/fleet-ledger"
  out=$(br_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout --backend bridge --spec acme/sample#7 2>&1); rc=$?
  br_track
  expect_code 0 "$rc" "spawn"$'\n'"$out"
  folder="$STATE/$ID.bridge"
  pid=$(br_state .pid)
  [ "$(br_run 'fm_backend_send_text_submit bridge "$1" "ASK toolu_01Wedge" 1 0 0' "$folder")" = empty ] || fail "the ask message lands"
  # A healthy runner waiting on its ask, past the wedge threshold: the
  # deferral takes it, so firstmate is not woken about a wedge.
  br_watch_once "$C/watch-healthy.out"
  assert_contains "$(cat "$STATE/.watch-triage.log" 2>/dev/null)" "waiting on the captain's answer to ask toolu_01Wedge" \
    "the wedge threshold's deferral absorbs a healthy runner's open ask"
  case "$(cat "$C/watch-healthy.out")" in *"possible wedge"*) fail "a healthy waiting runner is not a wedge: $(cat "$C/watch-healthy.out")" ;; esac
  [ "$(jq -c 'select(.event == "task.waiting") | .on' "$STATE/fleet-ledger.jsonl")" = '"josh"' ] || fail "the wait is recorded on josh"
  # The same runner frozen (it still runs, its file still says needs-you, but
  # it answers nothing): never a wait, so the threshold escalates a wedge, and
  # the open wait stays as it was rather than closing.
  kill -STOP "$pid"
  : > "$STATE/.watch-triage.log"
  # Each run wakes once and exits; a wake unrelated to the window (a rearm)
  # is handled as firstmate would before the next run.
  for _ in 1 2 3; do
    br_drain_ack
    br_watch_once "$C/watch-hung.out"
    grep -q "possible wedge" "$C/watch-hung.out" && break
  done
  kill -CONT "$pid"
  [ "$(br_run 'fm_backend_bridge_open_ask "$1"; echo "rc=$?"' "$folder")" = "toolu_01Wedgerc=0" ] || fail "the thawed runner reads healthy again"
  case "$(cat "$STATE/.watch-triage.log" 2>/dev/null)" in *"answer to ask toolu_01Wedge"*) fail "a frozen runner must not be absorbed as a wait" ;; esac
  assert_contains "$(cat "$C/watch-hung.out")" "possible wedge" "the threshold escalates a frozen runner as a possible wedge"
  [ "$(jq -c 'select(.event == "task.waiting")' "$STATE/fleet-ledger.jsonl" | wc -l | tr -d ' ')" = 1 ] \
    || fail "a frozen runner neither closes nor reopens the wait"
  # An unreadable state file is no proof the ask ended: the wait stays open.
  cp "$folder/state.json" "$C/state.keep"
  printf '{not json' > "$folder/state.json"
  br_run 'fm_backend_bridge_ask_sync "$2" "$3" "$4" "$1"' "$folder" "$STATE" "$CFG" "$ID" || fail "an unreadable read fails nothing"
  [ "$(jq -c 'select(.event == "task.waiting")' "$STATE/fleet-ledger.jsonl" | wc -l | tr -d ' ')" = 1 ] \
    || fail "an unreadable state file must not close the wait"
  assert_present "$folder/ledger-ask" "the remembered wait stays"
  cp "$C/state.keep" "$folder/state.json"
  # A missing state file is no proof either: the runner's own socket answer,
  # still showing the ask, keeps the wait; a runner that does not answer is
  # unknown and changes nothing.
  mv "$folder/state.json" "$C/state.moved"
  [ "$(br_run 'fm_backend_bridge_open_ask "$1"; echo "rc=$?"' "$folder")" = "toolu_01Wedgerc=0" ] \
    || fail "with the state file gone, the runner's socket answer shows the ask open"
  br_run 'fm_backend_bridge_ask_sync "$2" "$3" "$4" "$1"' "$folder" "$STATE" "$CFG" "$ID" || fail "a read with no state file fails nothing"
  [ "$(jq -c 'select(.event == "task.waiting")' "$STATE/fleet-ledger.jsonl" | wc -l | tr -d ' ')" = 1 ] \
    || fail "a missing state file must not close a wait the runner still shows"
  kill -STOP "$pid"
  out=$(FM_BRIDGE_PROBE_SECONDS=1 br_run 'fm_backend_bridge_open_ask "$1"; echo "rc=$?"' "$folder")
  kill -CONT "$pid"
  [ "$out" = "rc=2" ] || fail "with no state file and no socket answer, the ask is unknown, got '$out'"
  FM_BRIDGE_PROBE_SECONDS=1 br_run 'fm_backend_bridge_ask_sync "$2" "$3" "$4" "$1"' "$folder" "$STATE" "$CFG" "$ID" || true
  assert_present "$folder/ledger-ask" "an unknown reading keeps the remembered wait"
  mv "$C/state.moved" "$folder/state.json"
  out=$(br_env "$ROOT/bin/fm-control.sh" "$ID" exit 2>&1) || fail "exit: $out"
  pass "bridge: past the wedge threshold, a healthy runner's open ask is deferred as a wait on the captain, a frozen one escalates as a possible wedge, and neither a frozen runner nor an unreadable or missing state file closes the wait"
}

BR_TESTS=(
  test_capability_row
  test_endpoint_validation
  test_misplaced_folder_resolves_nothing
  test_spawn_records_and_hides_the_token
  test_refusals_start_nothing
  test_failed_start_cleans_up
  test_backlog_failure_closes_before_rollback
  test_record_private_with_tracing
  test_secondmate_refused
  test_remote_secondmate_refused
  test_long_folder_refused
  test_control_and_crew_state
  test_relaunch_fresh_and_resume
  test_failed_relaunch_keeps_a_close_binding
  test_watcher_reports_a_dead_runner
  test_open_ask_is_a_wait_on_the_captain
  test_ask_wait_against_the_wedge_threshold
  test_teardown_clean_and_uncertain
  test_close_needs_positive_proof
  test_close_waits_for_runner_exit
  test_close_refuses_runner_still_alive
  test_bridge_unreachable_same_view
)
# BR_ONLY="test_a test_b" runs only those cases.
[ -z "${BR_ONLY:-}" ] || read -ra BR_TESTS <<< "$BR_ONLY"
fm_test_run "${BR_TESTS[@]}"
