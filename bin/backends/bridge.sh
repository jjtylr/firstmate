#!/usr/bin/env bash
# bin/backends/bridge.sh - the Bridge builder-runner adapter.
#
# A `bridge` task runs one Claude builder as one Agent SDK session inside a
# builder runner (ripplez's scripts/builder_sdk.py) that firstmate starts
# detached in the task's own launch context. There is no terminal: the runner
# serves a Unix socket and writes its state and transcript to files in the
# task folder, and every primitive here reads those files or speaks to that
# socket. The Bridge (ripplez's plane) watches the runner live and answers its
# permission asks; firstmate's view never needs it. docs/bridge-backend.md owns
# the operator contract and the runner contract this adapter pins.
#
# Target string shape: the task folder's absolute path, <state>/<id>.bridge.
# It holds runner.sock (one JSON object a line, verbs send, interrupt, close
# and state), state.json, capture.log, the runner's own logs, the launch shim
# `claude`, and runner.out (the runner's stdout and stderr).
#
# Selection is explicit only (`--backend bridge` or FM_BACKEND=bridge), never
# runtime auto-detection, and only for a Claude ship or scout.
#
# Config (gitignored config/ of the active home), config/bridge-backend, one
# key=value a line:
#   runner=<absolute path of a ripplez checkout>   required
#   url=<the Bridge's address>                     optional; absent runs
#                                                  without a Bridge
#   home=<this home's roster id>                   optional; default main
#
# Test seams (never set in production):
#   FM_BRIDGE_RUNNER_COMMAND  an executable that replaces the whole runner
#                             command (`uv run ... builder_sdk.py`); it gets
#                             the runner's arguments.
#   FM_BRIDGE_LAUNCHER        replaces bin/fm-claude-token-launch.sh inside the
#                             launch shim; it gets the same `launch <op ref>
#                             <claude args...>` arguments.

# The shared submit dispatcher in bin/fm-backend.sh prepares and reads the
# composer dialog sink around every adapter, so this adapter loads the same
# library every other backend does.
# shellcheck source=bin/fm-composer-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/../fm-composer-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/../fm-timeout-lib.sh"

# The builder contract this adapter speaks (ripplez's ripplez/builds/contract.py).
# Closed by default: a runner that prints another version is refused at spawn.
FM_BACKEND_BRIDGE_CONTRACT=1
# A Unix socket path's limit on macOS (sun_path less its terminator).
FM_BACKEND_BRIDGE_SOCKET_MAX=103
# How long a socket call waits for its answer. close answers only once the
# runner's own close is over, which it bounds at 30 s.
FM_BACKEND_BRIDGE_CALL_SECONDS=${FM_BRIDGE_CALL_SECONDS:-15}
FM_BACKEND_BRIDGE_CLOSE_SECONDS=${FM_BRIDGE_CLOSE_SECONDS:-60}
# How long a health probe (a `state` call) waits before reading the runner as
# not answering.
FM_BACKEND_BRIDGE_PROBE_SECONDS=${FM_BRIDGE_PROBE_SECONDS:-5}

# Sourced only through fm_backend_source in bin/fm-backend.sh, which owns
# FM_BACKEND_CONFIG_DIR.
fm_backend_bridge_config_file() {
  printf '%s/bridge-backend' "$FM_BACKEND_CONFIG_DIR"
}

# fm_backend_bridge_config <key>: the last value of <key>= in
# config/bridge-backend, or empty.
fm_backend_bridge_config() {  # <key>
  local file line value=''
  file=$(fm_backend_bridge_config_file)
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$1="*) value=${line#*=} ;;
    esac
  done < "$file"
  printf '%s' "$value"
}

fm_backend_bridge_home_id() {
  local home
  home=$(fm_backend_bridge_config home)
  printf '%s' "${home:-main}"
}

fm_backend_bridge_tool_check() {
  local tool
  for tool in uv jq perl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: backend=bridge selected but '$tool' is not installed" >&2; return 1; }
  done
  command -v treehouse >/dev/null 2>&1 || { echo "error: backend=bridge selected but 'treehouse' is not installed" >&2; return 1; }
}

# fm_backend_bridge_runner_command: the runner command as NUL-free words, one
# a line: the test seam's executable, or `uv run` on the configured checkout.
fm_backend_bridge_runner_command() {
  local runner
  if [ -n "${FM_BRIDGE_RUNNER_COMMAND:-}" ]; then
    printf '%s\n' "$FM_BRIDGE_RUNNER_COMMAND"
    return 0
  fi
  runner=$(fm_backend_bridge_config runner)
  case "$runner" in
    /*) ;;
    *)
      echo "error: backend=bridge needs runner=<absolute path of a ripplez checkout> in $(fm_backend_bridge_config_file)" >&2
      return 1
      ;;
  esac
  [ -f "$runner/scripts/builder_sdk.py" ] || {
    echo "error: backend=bridge: $runner/scripts/builder_sdk.py is missing (runner= in $(fm_backend_bridge_config_file))" >&2
    return 1
  }
  printf '%s\n' uv run --project "$runner" --frozen --quiet python "$runner/scripts/builder_sdk.py"
}

# Every spawn and control action checks the tools and the runner's place.
fm_backend_bridge_runtime_check() {
  fm_backend_bridge_tool_check || return 1
  fm_backend_bridge_runner_command >/dev/null
}

fm_backend_bridge_validate_harness() {  # <harness>
  case "$1" in
    claude) return 0 ;;
    *) echo "error: backend=bridge runs only the claude harness, not '$1'" >&2; return 1 ;;
  esac
}

# fm_backend_bridge_contract_check: run the runner's --contract, bounded, and
# refuse anything but this adapter's version. Prints one readable line on a
# refusal.
fm_backend_bridge_contract_check() {
  local -a cmd=()
  local line said rc=0
  while IFS= read -r line; do cmd+=("$line"); done < <(fm_backend_bridge_runner_command) || return 1
  [ "${#cmd[@]}" -gt 0 ] || return 1
  said=$(fm_run_timed "${FM_BRIDGE_CONTRACT_SECONDS:-60}" "${cmd[@]}" --contract </dev/null 2>/dev/null) || rc=$?
  said=$(printf '%s' "$said" | tr -d '[:space:]')
  if [ "$rc" -ne 0 ] || [ -z "$said" ]; then
    echo "error: the builder runner (${cmd[*]}) did not print its contract version (exit $rc); firstmate's bridge backend speaks contract $FM_BACKEND_BRIDGE_CONTRACT; refusing to start" >&2
    return 1
  fi
  if [ "$said" != "$FM_BACKEND_BRIDGE_CONTRACT" ]; then
    echo "error: the builder runner speaks contract $said; firstmate's bridge backend speaks contract $FM_BACKEND_BRIDGE_CONTRACT; refusing to start" >&2
    return 1
  fi
}

# fm_backend_bridge_folder_valid <folder>: one absolute path the target string
# and the runner's arguments can carry whole, short enough for its socket.
fm_backend_bridge_folder_valid() {  # <folder>
  case "$1" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[[:space:]:]*|*[[:cntrl:]]*) return 1 ;;
  esac
  # 12 is the length of "/runner.sock".
  [ "$(( ${#1} + 12 ))" -le "$FM_BACKEND_BRIDGE_SOCKET_MAX" ]
}

# fm_backend_bridge_call <folder> <json-line> [seconds]: one socket call. Prints
# the answer line. Exit 2: no connection (nothing was delivered); 3: connected
# and sent, but no answer in time (the outcome is unknown).
fm_backend_bridge_call() {  # <folder> <json-line> [seconds]
  local folder=$1 line=$2 seconds=${3:-$FM_BACKEND_BRIDGE_CALL_SECONDS}
  [ -S "$folder/runner.sock" ] || return 2
  perl -MIO::Socket::UNIX -MSocket -e '
    my ($path, $line, $secs) = @ARGV;
    my $s = IO::Socket::UNIX->new(Type => SOCK_STREAM(), Peer => $path) or exit 2;
    $SIG{ALRM} = sub { exit 3 };
    alarm $secs;
    print {$s} "$line\n" or exit 3;
    my $answer = <$s>;
    defined $answer or exit 3;
    print $answer;
    exit 0;
  ' "$folder/runner.sock" "$line" "$seconds"
}

# fm_backend_bridge_ok <answer-line>: 0 when the answer says ok.
fm_backend_bridge_ok() {
  printf '%s' "$1" | jq -e '.ok == true' >/dev/null 2>&1
}

# fm_backend_bridge_state_get <folder> <jq-filter>: one value from state.json,
# printed raw. Fails when the file is absent or unreadable.
fm_backend_bridge_state_get() {  # <folder> <jq-filter>
  [ -f "$1/state.json" ] || return 1
  jq -r "$2" "$1/state.json" 2>/dev/null
}

# fm_backend_bridge_pid_is_runner <pid> <folder>: the pid runs, is not a
# zombie, and is the runner for exactly this folder (its argv carries
# `--folder <folder>`), so a reused pid never reads as the runner.
fm_backend_bridge_pid_is_runner() {  # <pid> <folder>
  local pid=$1 folder=$2 stat cmd
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  stat=$(ps -o stat= -p "$pid" 2>/dev/null | tr -d '[:space:]') || return 1
  [ -n "$stat" ] || return 1
  case "$stat" in Z*) return 1 ;; esac
  cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) || return 1
  case " $cmd " in
    *" --folder $folder "*|*" --folder=$folder "*) return 0 ;;
  esac
  return 1
}

# fm_backend_bridge_lingering <folder>: print the pids the runner recorded
# (state.json processes, each with its start time) that still run as that same
# process. Prints nothing when none is left.
fm_backend_bridge_lingering() {  # <folder>
  [ -f "$1/state.json" ] || return 0
  fm_backend_bridge_still_alive "$(jq -r '(.processes // [])[] | select(type == "object") | "\(.pid)\t\(.started)"' "$1/state.json" 2>/dev/null)"
}

# fm_backend_bridge_probe <folder>: one word for the runner's state.
#   missing     no task folder or no state file
#   unreadable  a state file that does not parse
#   <turn>      the runner runs; its turn (starting idle working needs-you
#               stopped closing closed failed)
#   dead        the runner is gone and nothing it recorded still runs
#   lingering   the runner is gone but a process it recorded still runs
fm_backend_bridge_probe() {  # <folder>
  local folder=$1 pid turn
  [ -d "$folder" ] && [ -f "$folder/state.json" ] || { printf 'missing'; return 0; }
  pid=$(fm_backend_bridge_state_get "$folder" '.pid // empty') || { printf 'unreadable'; return 0; }
  turn=$(fm_backend_bridge_state_get "$folder" '.turn // empty') || { printf 'unreadable'; return 0; }
  case "$turn" in
    starting|idle|working|needs-you|stopped|closing|closed|failed) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  if fm_backend_bridge_pid_is_runner "$pid" "$folder"; then
    printf '%s' "$turn"
    return 0
  fi
  if [ -n "$(fm_backend_bridge_lingering "$folder")" ]; then
    printf 'lingering'
  else
    printf 'dead'
  fi
}

# The one status table: "<busy_state> <agent_state>" per probe word. An open
# ask (needs-you) is a turn still open, waiting on a person's answer to its card.
fm_backend_bridge_state_row() {  # <probe-word>
  case "$1" in
    starting|working|needs-you|closing) printf 'busy alive' ;;
    idle|stopped) printf 'idle alive' ;;
    closed|failed) printf 'unknown alive' ;;
    dead) printf 'unknown dead' ;;
    missing) printf 'unknown missing' ;;
    lingering) printf 'unknown ambiguous' ;;
    *) printf 'unknown unreadable' ;;
  esac
}

fm_backend_bridge_busy_state() {  # <folder>
  local row
  row=$(fm_backend_bridge_state_row "$(fm_backend_bridge_probe "$1")")
  printf '%s' "${row%% *}"
}

fm_backend_bridge_agent_state() {  # <folder>
  local row
  row=$(fm_backend_bridge_state_row "$(fm_backend_bridge_probe "$1")")
  printf '%s' "${row#* }"
}

fm_backend_bridge_target_exists() {  # <folder>
  case "$(fm_backend_bridge_agent_state "$1")" in
    alive|dead) return 0 ;;
  esac
  return 1
}

# The runner has no composer: it is ready for a message when its turn is idle.
fm_backend_bridge_composer_state() {  # <folder> [expected-label] -> empty|unknown
  case "$(fm_backend_bridge_probe "$1")" in
    idle|stopped) printf 'empty' ;;
    *) printf 'unknown' ;;
  esac
}

# The transcript, as the runner's redacted text lines.
fm_backend_bridge_capture() {  # <folder> <lines>
  local folder=$1 lines=${2:-40}
  [ -f "$folder/capture.log" ] || { [ -d "$folder" ] && return 0; return 1; }
  tail -n "$lines" "$folder/capture.log"
}

# empty: the runner took the message; unconfirmed: it was sent but no answer
# came back, so it may have landed; send-failed: proven not delivered.
fm_backend_bridge_send_text_submit() {  # <folder> <text> <retries> <enter-sleep> <settle>
  local folder=$1 line answer rc=0
  line=$(jq -cn --arg text "$2" '{verb: "send", text: $text}') || { printf 'send-failed'; return 0; }
  answer=$(fm_backend_bridge_call "$folder" "$line") || rc=$?
  case "$rc" in
    0) ;;
    3) printf 'unconfirmed'; return 0 ;;
    *) printf 'send-failed'; return 0 ;;
  esac
  if fm_backend_bridge_ok "$answer"; then
    printf 'empty'
  else
    echo "error: the builder runner refused the message: $(printf '%s' "$answer" | jq -r '.error // "no reason given"' 2>/dev/null)" >&2
    printf 'send-failed'
  fi
}

# fm_backend_bridge_native_interrupt <folder>: end the running turn; prints the
# turn the runner says it interrupted (`was`).
fm_backend_bridge_native_interrupt() {  # <folder>
  local answer
  answer=$(fm_backend_bridge_call "$1" '{"verb":"interrupt"}') || return 1
  fm_backend_bridge_ok "$answer" || {
    echo "error: the builder runner refused the interrupt: $(printf '%s' "$answer" | jq -r '.error // "no reason given"' 2>/dev/null)" >&2
    return 1
  }
  printf '%s' "$answer" | jq -r '.was // "unknown"'
}

# Escape and Ctrl-C are both the runner's interrupt; it has no other keys.
fm_backend_bridge_send_key() {  # <folder> <key>
  case "$2" in
    Escape|escape|Esc|esc|C-c|ctrl+c|Ctrl-c|Ctrl-C)
      fm_backend_bridge_native_interrupt "$1" >/dev/null
      ;;
    *)
      echo "error: backend=bridge has no key '$2'; only Escape and C-c, both an interrupt" >&2
      return 1
      ;;
  esac
}

# fm_backend_bridge_expected_incarnation <folder>: the runner incarnation this
# home's record names for the folder (<state>/<id>.meta beside <state>/<id>.bridge),
# or empty.
fm_backend_bridge_expected_incarnation() {  # <folder>
  local meta line value=''
  meta="${1%.bridge}.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in bridge_incarnation=*) value=${line#*=} ;; esac
  done < "$meta"
  printf '%s' "$value"
}

# fm_backend_bridge_lock_holder <folder>: the pid in runner.lock when it is
# still a runner for this folder; empty otherwise. A runner writes its pid there
# as it takes the lock, before its state file, so this sees one still starting.
fm_backend_bridge_lock_holder() {  # <folder>
  local pid=''
  { IFS= read -r pid < "$1/runner.lock"; } 2>/dev/null || return 0
  pid=$(printf '%s' "$pid" | tr -d '[:space:]')
  fm_backend_bridge_pid_is_runner "$pid" "$1" && printf '%s' "$pid"
  return 0
}

# fm_backend_bridge_process_lines <state-file>: print the state file's process
# list as "<pid>\t<lstart>" lines. Fails, printing nothing, when the file does
# not parse, has no `processes` array, or holds any entry that is not an object
# with a positive integer pid and a one-line start time: a list that cannot be
# read whole proves nothing about what still runs.
fm_backend_bridge_process_lines() {  # <state-file>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  jq -r '
    if (.processes | type) == "array"
       and all(.processes[];
         type == "object"
         and (.pid | type) == "number" and .pid > 0 and .pid == (.pid | floor)
         and (.started | type) == "string" and (.started | test("^[^\t\n]+$")))
    then .processes[] | "\(.pid)\t\(.started)"
    else error("not a valid process list") end' "$1" 2>/dev/null
}

# fm_backend_bridge_close_watch <folder>: print the folder's close-watch lines.
# An absent journal prints nothing; one that is a symlink, not a regular file,
# unreadable, or holding a line that is not "<pid>\t<lstart>" fails, since it
# may be the only record of a process an earlier close left running.
fm_backend_bridge_close_watch() {  # <folder>
  local file=$1/close-watch body
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 0
  fi
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  body=$(cat "$file" 2>/dev/null) || return 1
  if [ -n "$body" ] && printf '%s\n' "$body" | grep -qvE $'^[1-9][0-9]*\t[^\t]+$'; then
    return 1
  fi
  printf '%s' "$body"
}

# fm_backend_bridge_still_alive <pid-started-lines>: print each "<pid>\t<lstart>"
# line's pid that still runs as that same process.
fm_backend_bridge_still_alive() {  # <lines>
  local pid started now stat
  while IFS=$'\t' read -r pid started; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    stat=$(ps -o stat= -p "$pid" 2>/dev/null | tr -d '[:space:]') || continue
    [ -n "$stat" ] || continue
    case "$stat" in Z*) continue ;; esac
    now=$(ps -o lstart= -p "$pid" 2>/dev/null) || continue
    now=$(printf '%s' "$now" | sed 's/^ *//; s/ *$//')
    [ "$now" = "$started" ] || continue
    printf '%s\n' "$pid"
  done <<< "$1"
}

# fm_backend_bridge_kill <folder> [incarnation]: close the session and prove it
# closed. Success needs positive proof, all of it:
#   - the folder is a real directory (never a symlink) holding a state file
#     that parses and records the processes the runner started (an array);
#   - the state file belongs to the expected runner incarnation: the one named,
#     else the one this home's task record names;
#   - that runner is gone, and no runner holds the folder's lock;
#   - its close is recorded `clean` (an orderly exit always records one; a
#     runner killed without its close records none);
#   - nothing it recorded, before or after this or any earlier close (kept in
#     <folder>/close-watch), still runs.
# Anything else returns 1 with one readable line, so cleanup never hands the
# worktree on while anything the builder started may still hold it. A runner
# already closed cleanly passes again, so a rerun is idempotent.
fm_backend_bridge_kill() {  # <folder> [incarnation]
  local folder=$1 expected=${2-} probe pid answer exit_deadline close left id inc before='' after holder watched
  id=${folder##*/}
  id=${id%.bridge}
  if [ -L "$folder" ] || [ ! -d "$folder" ]; then
    echo "error: task $id: the builder's task folder $folder is missing or not a real directory; refusing to claim its session closed" >&2
    return 1
  fi
  probe=$(fm_backend_bridge_probe "$folder")
  case "$probe" in
    missing)
      echo "error: task $id: the builder's state file $folder/state.json is missing, so nothing proves its session closed; refusing cleanup" >&2
      return 1
      ;;
    unreadable)
      echo "error: task $id: the builder's state file $folder/state.json is unreadable; refusing to claim its session closed" >&2
      return 1
      ;;
  esac
  [ -n "$expected" ] || expected=$(fm_backend_bridge_expected_incarnation "$folder")
  inc=$(fm_backend_bridge_state_get "$folder" '.incarnation // empty') || inc=
  if [ -z "$expected" ] || [ "$inc" != "$expected" ]; then
    echo "error: task $id: the builder's state file describes runner incarnation '${inc:-none}', not the recorded '${expected:-none}'; refusing to claim the recorded runner closed" >&2
    return 1
  fi
  if ! before=$(fm_backend_bridge_process_lines "$folder/state.json"); then
    echo "error: task $id: the builder's state file holds no valid process list; refusing to claim its session closed" >&2
    return 1
  fi
  # Read (and so check) the journal before writing to it.
  if ! watched=$(fm_backend_bridge_close_watch "$folder"); then
    echo "error: task $id: firstmate's record of the builder's earlier processes ($folder/close-watch) is unreadable or damaged; refusing to claim its session closed" >&2
    return 1
  fi
  # The runner rewrites its process list at the close, so what it recorded
  # before is kept in firstmate's own file in the folder, and every later
  # close checks it too: a refused close stays refused on a rerun.
  if [ -n "$before" ]; then
    printf '%s\n' "$before" >> "$folder/close-watch" || {
      echo "error: task $id: could not record the builder's processes before its close; refusing cleanup" >&2
      return 1
    }
  fi
  before="$before"$'\n'"$watched"
  pid=$(fm_backend_bridge_state_get "$folder" '.pid // empty') || pid=
  answer=
  if fm_backend_bridge_pid_is_runner "$pid" "$folder"; then
    answer=$(fm_backend_bridge_call "$folder" '{"verb":"close"}' "$FM_BACKEND_BRIDGE_CLOSE_SECONDS") || answer=
    # After replying, the builder SDK can spend up to 15 seconds withdrawing asks.
    # Give it 25 seconds to exit so that cleanup has 10 seconds of headroom.
    exit_deadline=$((SECONDS + 25))
    while (( SECONDS < exit_deadline )); do
      fm_backend_bridge_pid_is_runner "$pid" "$folder" || break
      sleep 0.2
    done
    if fm_backend_bridge_pid_is_runner "$pid" "$folder"; then
      echo "error: task $id: the builder runner (pid $pid) did not exit after close; refusing cleanup while it may still hold its worktree" >&2
      return 1
    fi
  fi
  holder=$(fm_backend_bridge_lock_holder "$folder")
  if [ -n "$holder" ]; then
    echo "error: task $id: another builder runner (pid $holder) holds $folder; refusing cleanup while it may still hold its worktree" >&2
    return 1
  fi
  inc=$(fm_backend_bridge_state_get "$folder" '.incarnation // empty') || inc=
  if [ "$inc" != "$expected" ]; then
    echo "error: task $id: the builder's state file changed to runner incarnation '${inc:-none}' during the close; refusing cleanup" >&2
    return 1
  fi
  # The final state must read whole: a list that fails to read is never an
  # empty one.
  if ! after=$(fm_backend_bridge_process_lines "$folder/state.json"); then
    echo "error: task $id: the builder's state file after the close holds no valid process list; refusing to claim its session closed" >&2
    return 1
  fi
  close=$(fm_backend_bridge_state_get "$folder" '.close // empty') || close=
  [ -n "$close" ] || close=$(printf '%s' "$answer" | jq -r '.close // empty' 2>/dev/null) || close=
  left=$(fm_backend_bridge_still_alive "$before"$'\n'"$after" | sort -un | tr '\n' ' ')
  left=${left% }
  if [ "$close" != clean ]; then
    [ -n "$left" ] || left=$(fm_backend_bridge_state_get "$folder" '(.left // []) | map(tostring) | join(" ")') || left=
    case "$close" in
      uncertain) echo "error: task $id: the builder's close was uncertain; pids ${left:-unknown} may still hold its worktree; refusing cleanup" >&2 ;;
      *) echo "error: task $id: the builder runner ended without recording a clean close, so what it started may still hold its worktree${left:+ (pids $left)}; refusing cleanup" >&2 ;;
    esac
    return 1
  fi
  # A clean close as the runner writes it: the turn ended (closed, or failed
  # for a session that ended on its own), and nothing left in its list.
  if ! fm_backend_bridge_state_get "$folder" \
      '.close == "clean" and (.turn == "closed" or .turn == "failed") and .left == [] and .processes == []' | grep -qx true; then
    echo "error: task $id: the builder's state file records a clean close that does not hold together (its turn has not ended, or it still lists processes); refusing to claim its session closed" >&2
    return 1
  fi
  if [ -n "$left" ]; then
    echo "error: task $id: the builder reported a clean close, but pids $left it recorded still run and may hold its worktree; refusing cleanup" >&2
    return 1
  fi
  return 0
}

# fm_backend_bridge_shim_write <folder> <op-ref>: the per-task launch shim the
# runner hands the SDK as its CLI. It runs the token launcher with the SDK's
# arguments, so the account's credential reaches only the CLI's own process.
fm_backend_bridge_shim_write() {  # <folder> <op-ref>
  local folder=$1 ref=$2 launcher tmp
  launcher=${FM_BRIDGE_LAUNCHER:-$FM_BACKEND_LIB_DIR/fm-claude-token-launch.sh}
  tmp=$(mktemp "$folder/.claude.XXXXXX") || return 1
  {
    printf '#!/bin/sh\n'
    printf '# The launch shim firstmate wrote for this Bridge build (bin/backends/bridge.sh).\n'
    printf 'exec %s launch %s "$@"\n' "$(fm_backend_bridge_quote "$launcher")" "$(fm_backend_bridge_quote "$ref")"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  if ! chmod 700 "$tmp" || ! mv -f "$tmp" "$folder/claude"; then
    rm -f "$tmp"
    return 1
  fi
}

fm_backend_bridge_quote() {  # <word>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# fm_backend_bridge_token_new: 32 random bytes as hex. Printed for the caller's
# own variable only: never put it on an argv, in a file, or in a log.
fm_backend_bridge_token_new() {
  od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
}

fm_backend_bridge_sha256() {
  shasum -a 256 | cut -d' ' -f1
}

# fm_backend_bridge_start <folder> <worktree> <runner-args...>: start the runner
# detached, in its own session and process group, in <worktree>, with this
# shell's environment plus RIPPLEZ_BUILD_TOKEN from FM_BACKEND_BRIDGE_TOKEN (a
# variable the caller sets but never exports). Its stdout and stderr go to
# <folder>/runner.out. Prints the launched process's pid.
fm_backend_bridge_start() {  # <folder> <worktree> <runner-args...>
  local folder=$1 wt=$2 line
  shift 2
  local -a cmd=()
  while IFS= read -r line; do cmd+=("$line"); done < <(fm_backend_bridge_runner_command) || return 1
  [ "${#cmd[@]}" -gt 0 ] || return 1
  (
    cd "$wt" || exit 1
    if [ -n "${FM_BACKEND_BRIDGE_TOKEN:-}" ]; then
      RIPPLEZ_BUILD_TOKEN=$FM_BACKEND_BRIDGE_TOKEN
      export RIPPLEZ_BUILD_TOKEN
    fi
    unset FM_BACKEND_BRIDGE_TOKEN
    exec perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV or exit 127' -- "${cmd[@]}" "$@"
  ) </dev/null >>"$folder/runner.out" 2>&1 &
  printf '%s' "$!"
}

# fm_backend_bridge_wait_ready <folder> <launched-pid> <old-incarnation>
# <seconds>: wait for this start's runner to report idle. Prints the runner's
# own pid. On a runner that exits, fails, or misses the deadline, prints one
# error line naming the runner's last words and returns 1.
fm_backend_bridge_wait_ready() {  # <folder> <launched-pid> <old-incarnation> <seconds>
  local folder=$1 launched=$2 old=$3 seconds=$4 deadline incarnation turn pid said
  deadline=$(( $(date +%s) + seconds ))
  while :; do
    incarnation=$(fm_backend_bridge_state_get "$folder" '.incarnation // empty' 2>/dev/null) || incarnation=
    if [ -n "$incarnation" ] && [ "$incarnation" != "$old" ]; then
      turn=$(fm_backend_bridge_state_get "$folder" '.turn // empty') || turn=
      pid=$(fm_backend_bridge_state_get "$folder" '.pid // empty') || pid=
      case "$turn" in
        idle)
          if fm_backend_bridge_pid_is_runner "$pid" "$folder"; then
            printf '%s' "$pid"
            return 0
          fi
          ;;
        failed|closed) break ;;
      esac
    fi
    kill -0 "$launched" 2>/dev/null || break
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 0.2
  done
  said=$(tail -n 3 "$folder/runner.out" 2>/dev/null | tr '\n' ' ')
  echo "error: the builder runner did not become ready in $folder (turn ${turn:-none}): ${said:-it said nothing}" >&2
  return 1
}

# fm_backend_bridge_open_ask <folder>: whether the runner has a permission
# ask open, read so that a hung runner never passes for one waiting on a
# person. Prints the ask's tool-use id on 0.
#   0  open, and the runner is healthy: it runs, its state file shows the ask
#      (turn needs-you, on josh, an id a ledger key can carry), and the runner
#      itself answers a `state` call on its socket, within
#      FM_BRIDGE_PROBE_SECONDS, showing the same ask. The runner writes its
#      state file only on change, so that answer, not the file's age, is the
#      proof it is alive and waiting.
#   1  none: the runner shows no ask, or it is gone (a runner gone with an ask
#      still in its file has none open).
#   2  unknown: the state file is unreadable, or the runner did not answer its
#      socket in time or answered otherwise (it may be hung). Callers change
#      nothing on this answer.
# A task folder whose state file is absent proves nothing by itself: the
# runner's own answer on its socket decides (an ask it shows is open, none
# shown is none), and no answer is unknown.
fm_backend_bridge_open_ask() {  # <folder>
  local folder=$1 probe used answer said
  probe=$(fm_backend_bridge_probe "$folder")
  case "$probe" in
    needs-you) ;;
    missing)
      [ -d "$folder" ] || return 1
      answer=$(fm_backend_bridge_call "$folder" '{"verb":"state"}' "$FM_BACKEND_BRIDGE_PROBE_SECONDS") || return 2
      said=$(printf '%s' "$answer" | jq -r '
        if .ok != true or (.state | type) != "object" then ""
        elif .state.turn == "needs-you" and .state.on == "josh" then (.state.ask.tool_use_id // "")
        else "-" end' 2>/dev/null) || return 2
      case "$said" in
        -) return 1 ;;
        ''|*[!A-Za-z0-9_-]*) return 2 ;;
      esac
      printf '%s' "$said"
      return 0
      ;;
    unreadable|lingering) return 2 ;;
    *) return 1 ;;
  esac
  used=$(fm_backend_bridge_state_get "$folder" \
    'if .on == "josh" and (.ask | type) == "object" then (.ask.tool_use_id // empty) else empty end') || return 2
  case "$used" in ''|*[!A-Za-z0-9_-]*) return 2 ;; esac
  answer=$(fm_backend_bridge_call "$folder" '{"verb":"state"}' "$FM_BACKEND_BRIDGE_PROBE_SECONDS") || return 2
  said=$(printf '%s' "$answer" | jq -r \
    'if .ok == true and .state.turn == "needs-you" and .state.on == "josh" then (.state.ask.tool_use_id // empty) else empty end' 2>/dev/null) || return 2
  [ "$said" = "$used" ] || return 2
  printf '%s' "$used"
}

# fm_backend_bridge_ask_sync <state-dir> <config-dir> <id> <folder>: keep the
# fleet ledger's wait for a Bridge build's open ask in step with the runner's
# state file (docs/fleet-ledger.md, "Waits firstmate's scripts know"). An ask
# that opens writes task.waiting bridge:ask:<tool-use id> on josh; one that
# ends, or is replaced by another, writes its closing record. The key last
# written is kept in <folder>/ledger-ask, so a change is written once and
# nothing else is read from the ledger's own files. An unknown reading
# (fm_backend_bridge_open_ask's 2) changes nothing. bin/fm-watch.sh calls this
# once a poll for each bridge task; with config/fleet-ledger absent the ledger
# writes nothing.
fm_backend_bridge_ask_sync() {  # <state-dir> <config-dir> <id> <folder>
  local state=$1 config=$2 id=$3 folder=$4 now='' was='' ledger rc=0
  [ -d "$folder" ] || return 0
  now=$(fm_backend_bridge_open_ask "$folder") || rc=$?
  # Only a proven reading moves the ledger: an unreadable state file or a
  # runner that does not answer leaves an open wait open and opens none.
  [ "$rc" -ne 2 ] || return 0
  [ "$rc" -eq 0 ] || now=
  { IFS= read -r was < "$folder/ledger-ask"; } 2>/dev/null || was=
  [ "$now" != "$was" ] || return 0
  ledger="$FM_BACKEND_LIB_DIR/fm-fleet-ledger.sh"
  if [ -n "$was" ]; then
    FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config \
      "$ledger" waiting "$id" "bridge:ask:$was" clear >/dev/null 2>&1 || return 1
  fi
  if [ -n "$now" ]; then
    FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config \
      "$ledger" waiting "$id" "bridge:ask:$now" josh >/dev/null 2>&1 || return 1
    printf '%s\n' "$now" > "$folder/ledger-ask"
  else
    rm -f "$folder/ledger-ask"
  fi
}

# There is no pane: bin/fm-spawn.sh's launch-time typing helpers land here.
fm_backend_bridge_send_literal() {
  echo "error: backend=bridge has no pane to type into" >&2
  return 1
}
