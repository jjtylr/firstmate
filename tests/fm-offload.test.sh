#!/usr/bin/env bash
# Exercise the offload CLI against a private fake SSH host and simctl.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-offload)
fake_bin=$tmp/bin
repo=$tmp/repo
mkdir -p "$fake_bin" "$repo" "$tmp/remote"
export FAKE_HOME=$tmp/remote FAKE_SIM_LOG=$tmp/sim.log FAKE_SSH_LOG=$tmp/ssh.log
export FM_TASK_INBOX=$tmp/task.inbox
mkdir "$FM_TASK_INBOX"
touch "$FAKE_SSH_LOG"
export REAL_BASH; REAL_BASH=$(command -v bash)
cat > "$fake_bin/ssh" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 2 ]; do shift; done
printf '%s\n' "$1" >> "$FAKE_SSH_LOG"
case "$1" in
  smoak.siberian-alewife.ts.net)
    case ${FAKE_SMOAK:-} in
      battery) printf 'unavailable: smoak on battery\n' >&2; exit 1 ;;
      asleep) exit 255 ;;
    esac
    ;;
  stojack-agentz|fixture-agentz) ;;
  *) exit 99 ;;
esac
HOME=$FAKE_HOME exec "$REAL_BASH" -c "$2"
EOF
# FAKE_CLT_ONLY models a host whose selected tools are the Command Line Tools:
# simctl exists only when DEVELOPER_DIR names the full Xcode.
cat > "$fake_bin/xcrun" <<'EOF'
#!/usr/bin/env bash
set -eu
clt_only() { [ -n "${FAKE_CLT_ONLY:-}" ] && [ "${DEVELOPER_DIR:-}" != "$FM_OFFLOAD_REMOTE_XCODE" ]; }
if [ "$1" = --find ]; then ! clt_only; exit; fi
[ "$1" = simctl ]; shift
if clt_only; then printf 'xcrun: error: unable to find utility "simctl"\n' >&2; exit 72; fi
if [ "$1" = list ]; then exit "${MISSING_XCODE:-0}"; fi
[ "$1" = --set ]; shift
case "$1" in "$FAKE_HOME"/.fm-offload.*/devices) ;; *) exit 97 ;; esac
# Like real simctl, a --set path must already exist.
[ -d "$1" ] || { printf 'Provided set path does not exist: %s\n' "$1" >&2; exit 96; }
shift
printf '%s\n' "$1" >> "$FAKE_SIM_LOG"
case "$1" in
  create) printf '%s\n' fake-udid ;;
  boot|bootstatus|shutdown) [ "$2" = fake-udid ] ;;
  io) [ "$2" = fake-udid ] && [ "$3" = screenshot ]; printf 'fake image\n' > "$4" ;;
  *) exit 97 ;;
esac
EOF
# The argument belongs to the generated stub.
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n[ "$1" = -checkFirstLaunchStatus ]\n' > "$fake_bin/xcodebuild"
chmod +x "$fake_bin/ssh" "$fake_bin/xcrun" "$fake_bin/xcodebuild"
export PATH="$fake_bin:$PATH"
unset FM_OFFLOAD_TARGET DEVELOPER_DIR
# The fake host has no full Xcode unless a case creates this folder.
export FM_OFFLOAD_REMOTE_XCODE=$tmp/Xcode.app/Contents/Developer
# Never write the live run record. Each run-record case points at its own file.
export FM_OFFLOAD_RUN_RECORD=$tmp/records/default.jsonl
# Never run the live placement reader. Placement cases supply their own.
export FM_OFFLOAD_WHERE=$tmp/no-reader/where.py
unset FM_OFFLOAD_PYTHON FM_OFFLOAD_WHERE_TIMEOUT
export FM_HOME=$tmp/home FM_TASK_ID=fixture-task
mkdir -p "$FM_HOME/state"
printf 'project=/somewhere/fixtureproj\nkind=ship\n' > "$FM_HOME/state/fixture-task.meta"
fm_git_identity fmtest fmtest@example.invalid
git -C "$repo" init -q || fail 'git init'
printf 'old\n' > "$repo/edited"
touch "$repo/deleted"
printf 'ignored\n' > "$repo/.gitignore"
git -C "$repo" add . || fail 'fixture add'
git -C "$repo" commit -qm fixture || fail 'fixture commit'
printf 'new\n' > "$repo/edited"
rm "$repo/deleted"
touch "$repo/ignored" "$repo/untracked file"
ln -s edited "$repo/link"
mkdir "$repo/subdir"

offload() { ( cd "$repo/subdir" && "$ROOT/bin/fm-offload.sh" "$@" ); }
request_run() {
  local id=$1 rc=0
  shift
  offload --run "$id" --project fixture --jobs 'two checks' --duration '5 minutes' "$@" > "$tmp/request" 2>&1 || rc=$?
  [ "$rc" = 75 ] || fail "run $id did not stop for approval: $(<"$tmp/request")"
}
approve_run() {
  local id=$1 request_binding
  request_binding=$(grep -F "paused [key=smoak-run-$id] " "$tmp/task.status") || fail "missing request for $id"
  printf 'fm-offload-approve-v1 %s\n' "${request_binding##*binding=}" > "$FM_TASK_INBOX/smoak-run-$id/approved"
}
with_approval() {
  local id=$1
  shift
  request_run "$id" "$@"
  approve_run "$id"
  offload --run "$id" --project fixture --jobs 'two checks' --duration '5 minutes' "$@"
}
assert_clean() {
  [ -z "$(find "$FAKE_HOME" -mindepth 1 -maxdepth 1 -name '.fm-offload.*' -print)" ] || fail 'remote scratch leaked'
}

set -o pipefail
rc=0
arg="two words; a quote's here"
# The quoted Bash program expands on the fake remote host.
# shellcheck disable=SC2016
out=$(offload --output "$tmp/out" --result 'screens/phone check.png' --result missing --result escape/file -- bash -ec '
  [[ $(<edited) = new && $(<link) = new && -f "untracked file" && ! -e deleted && ! -e ignored && ! -e .git ]]
  [[ $HOME = */home && -d $TMPDIR ]]
  mkdir screens
  ln -s "$TMPDIR" escape
  printf not-a-result > "$TMPDIR/file"
  printf "image\n" > "screens/phone check.png"
  printf "job: %s\n" "$1"
  exit 37
' _ "$arg" | tee "$tmp/streamed") || rc=$?
[ "$rc" = 37 ] || fail "unexpected job exit=$rc, output=$out"
grep -Fxq "job: $arg" "$tmp/streamed" || fail 'command output was not streamed'
[ "$(<"$tmp/out/screens/phone check.png")" = image ] || fail 'named result was not copied'
[ ! -e "$tmp/out/escape" ] || fail 'symlink result accepted'
grep -q 'not a regular file path: escape/file' "$tmp/streamed" || fail 'symlink diagnostic not shown'
assert_clean
pass 'offloads the dirty Git snapshot, streams output, copies results and keeps command status'

rc=0
status_before=$(cat "$tmp/task.status" 2>/dev/null || :)
: > "$FAKE_SSH_LOG"
# shellcheck disable=SC2016
offload --output "$tmp/sim" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- bash -ec '
  [[ $FM_SIMULATOR_UDID = fake-udid && -d $SIMULATOR_DEVICE_SET_PATH && -z ${DEVELOPER_DIR:-} ]]
  exit 42
' > "$tmp/sim.out" 2>&1 || rc=$?
[ "$rc" = 42 ] || fail "simulator command returned $rc: $(<"$tmp/sim.out")"
[ "$(<"$FAKE_SSH_LOG")" = stojack-agentz ] || fail "simulator job did not default to stojack: $(<"$FAKE_SSH_LOG")"
[ "$(cat "$tmp/task.status" 2>/dev/null || :)" = "$status_before" ] || fail 'default simulator job asked for approval'
[ "$(<"$tmp/sim.log")" = $'create\nboot\nbootstatus\nio\nshutdown' ] || fail 'incorrect simulator lifecycle'
[ "$(<"$tmp/sim/simulator.png")" = 'fake image' ] || fail 'simulator screenshot not copied'
assert_clean
pass 'sends a simulator job to stojack without approval, uses a private simulator, returns its screenshot and shuts down on job failure'

: > "$FAKE_SIM_LOG"
rc=0
mkdir -p "$FM_OFFLOAD_REMOTE_XCODE"
# shellcheck disable=SC2016
FAKE_CLT_ONLY=1 offload --output "$tmp/clt" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- bash -ec '
  [[ $DEVELOPER_DIR = "$FM_OFFLOAD_REMOTE_XCODE" ]]
  xcrun simctl --set "$SIMULATOR_DEVICE_SET_PATH" io "$FM_SIMULATOR_UDID" screenshot app.png
' > "$tmp/clt.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "Command Line Tools host did not fall back to full Xcode ($rc): $(<"$tmp/clt.out")"
[ "$(<"$FAKE_SIM_LOG")" = $'create\nboot\nbootstatus\nio\nio\nshutdown' ] || fail 'fallback simulator lifecycle incomplete'
rc=0
# shellcheck disable=SC2016
FAKE_CLT_ONLY=1 offload -- bash -c '[ -z "${DEVELOPER_DIR:-}" ]' > "$tmp/clt-plain.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail 'a non-simulator job got DEVELOPER_DIR'
rmdir "$FM_OFFLOAD_REMOTE_XCODE"
rc=0
FAKE_CLT_ONLY=1 offload --output "$tmp/clt-missing" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- true > "$tmp/clt-missing.out" 2>&1 || rc=$?
[ "$rc" != 0 ] || fail 'missing full Xcode was accepted'
grep -q 'stojack has no Xcode yet' "$tmp/clt-missing.out" || fail 'missing full Xcode diagnostic not shown'
assert_clean
pass 'uses the installed full Xcode for simulator jobs only when the selected tools lack simctl'

: > "$FAKE_SSH_LOG"
request_run simgate --target smoak --output "$tmp/simgate" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- true
[ ! -s "$FAKE_SSH_LOG" ] || fail 'unapproved smoak simulator request contacted SSH'
grep -Fq 'paused [key=smoak-run-simgate] ' "$tmp/task.status" || fail 'smoak simulator job did not ask for approval'
pass 'still asks for approval before a simulator job on smoak'

: > "$FAKE_SIM_LOG"
rc=0
# Signal the fake remote controller, not just the job process.
# shellcheck disable=SC2016
with_approval cancelled --target smoak --output "$tmp/cancelled" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- bash -c 'kill -TERM "$PPID"' > "$tmp/cancelled.out" 2>&1 || rc=$?
[ "$rc" = 143 ] || fail "interrupted simulator session returned $rc"
[ "$(<"$FAKE_SIM_LOG")" = $'create\nboot\nbootstatus\nshutdown' ] || fail 'interrupted simulator did not shut down'
assert_clean
pass 'shuts down its simulator and removes scratch when the remote session is interrupted'

if MISSING_XCODE=72 offload --target stojack-agentz --output "$tmp/no-xcode" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- true > "$tmp/no-xcode.out" 2>&1; then
  fail 'missing Xcode was accepted'
fi
grep -q 'stojack has no Xcode yet' "$tmp/no-xcode.out" || fail 'missing Xcode diagnostic not shown'
if offload --output "$tmp/unsafe" --result ../oops -- true > "$tmp/unsafe.out" 2>&1; then fail 'unsafe result path accepted'; fi
assert_clean
pass 'refuses unavailable Xcode and path traversal'

out=$(FM_OFFLOAD_TARGET=fixture-agentz offload -- printf 'selected host\n') || fail 'SSH alias override did not run'
[ "$out" = 'selected host' ] || fail 'selected target did not return output'
rc=0
FAKE_SMOAK=battery with_approval battery --target smoak -- printf 'must not run\n' > "$tmp/refusal" 2>&1 || rc=$?
[ "$rc" = 75 ] || fail "battery refusal returned $rc, not unavailable"
[ "$(<"$tmp/refusal")" = 'unavailable: smoak on battery' ] || fail 'target refusal was not reported'
rc=0
FAKE_SMOAK=asleep with_approval asleep --target smoak -- printf 'must not run\n' > "$tmp/asleep" 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail 'unreachable host returned success'
grep -q 'smoak unreachable or asleep' "$tmp/asleep" || fail 'SSH timeout was not reported'
rc=0
with_approval exit255 --target smoak -- bash -c 'exit 255' > "$tmp/exit255" 2>&1 || rc=$?
[ "$rc" = 255 ] && [ ! -s "$tmp/exit255" ] || fail 'job exit 255 treated as a connection loss'
assert_clean
pass 'selects a configured SSH alias and never falls back after a refusal'

: > "$FAKE_SSH_LOG"
gate_args=(--target smoak --run gate --project fixture --jobs 'two checks' --duration '5 minutes')
request_run gate --target smoak -- printf 'approved output'
request_run gate --target smoak -- printf 'approved output'
[ ! -s "$FAKE_SSH_LOG" ] || fail 'unapproved request contacted SSH'
[ "$(grep -cF 'paused [key=smoak-run-gate] ' "$tmp/task.status")" = 1 ] || fail 'paused request was duplicated'
grep -Fq 'smoak approval requested for fixture: two checks (about 5 minutes)' "$tmp/task.status" || fail 'request summary missing'
printf 'fm-offload-approve-v1 another-binding\n' > "$FM_TASK_INBOX/smoak-run-gate/approved"
if offload "${gate_args[@]}" -- printf 'approved output' > "$tmp/wrong" 2>&1; then fail 'wrong approval was accepted'; fi
approve_run gate
if offload "${gate_args[@]}" -- printf 'changed output' > "$tmp/changed" 2>&1; then fail 'approval covered a different command'; fi
[ ! -s "$FAKE_SSH_LOG" ] || fail 'invalid approval contacted SSH'
out=$(offload "${gate_args[@]}" -- printf 'approved output') || fail 'approved run was refused'
[ "$out" = 'approved output' ] || fail 'approved run output missing'
if offload "${gate_args[@]}" -- printf 'approved output' > "$tmp/reused" 2>&1; then fail 'approval was reused'; fi
[ "$(wc -l < "$FAKE_SSH_LOG" | tr -d '[:space:]')" = 1 ] || fail 'smoak was contacted more than once'
assert_clean
pass 'requests approval once and admits only the exact approved run, once'

# --- run record ---
record_dir=$tmp/records
# Print the run IDs of a record, one per line, in order.
record_ids() { sed -n 's/^{"record":"fm-offload-run-v1","event":"[a-z]*","run_id":"\([^"]*\)".*}$/\1/p' "$1"; }
# Every line must be one whole record line.
assert_whole_lines() {
  local file=$1 line
  while IFS= read -r line; do
    [[ $line =~ ^\{\"record\":\"fm-offload-run-v1\",\"event\":\"(start|end)\",\"run_id\":\"offload-[0-9TZ]+-[0-9a-f]{12}\",.*,\"answer\":\{\"answer\":\"(yes|not\ now|unknown)\",.*\}\}$ ]] ||
      fail "broken record line in $file: $line"
  done < "$file"
}

rc=0
FM_OFFLOAD_RUN_RECORD=$record_dir/ok.jsonl offload --kind tests -- true > "$tmp/rec-ok.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "recorded run failed: $(<"$tmp/rec-ok.out")"
assert_whole_lines "$record_dir/ok.jsonl"
[ "$(wc -l < "$record_dir/ok.jsonl" | tr -d ' ')" = 2 ] || fail 'a successful run did not write two lines'
ids=$(record_ids "$record_dir/ok.jsonl")
[ "$(sort -u <<<"$ids" | wc -l | tr -d ' ')" = 1 ] || fail 'start and end lines have different run IDs'
start=$(sed -n 1p "$record_dir/ok.jsonl") end=$(sed -n 2p "$record_dir/ok.jsonl")
iso='"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
[[ $start =~ \"event\":\"start\" && $start == *"\"home\":\"$FM_HOME\",\"task\":\"fixture-task\",\"project\":\"fixtureproj\",\"kind\":\"tests\",\"mac\":\"stojack\""* ]] ||
  fail "start line fields: $start"
unread='"answer":{"answer":"unknown","reason":"no placement reader at '"$FM_OFFLOAD_WHERE"'","mac":"stojack","kinds":["tests"],"answers":null}}'
[[ $start =~ \"decided_at_utc\":$iso,\"started_at_utc\":$iso,\"answer\": && $start == *",$unread" ]] || fail "start line times or answer: $start"
[[ $end =~ \"event\":\"end\" && $end =~ \"started_at_utc\":$iso,\"ended_at_utc\":$iso,\"exit\":0,\"answer\": && $end == *",$unread" ]] || fail "end line: $end"
[ "$(stat -f %Lp "$record_dir" 2>/dev/null || stat -c %a "$record_dir")" = 755 ] || fail 'record folder is not readable by every login'
[ "$(stat -f %Lp "$record_dir/ok.jsonl" 2>/dev/null || stat -c %a "$record_dir/ok.jsonl")" = 644 ] || fail 'record file is not readable by every login'
grep -q 'true' "$record_dir/ok.jsonl" && fail 'command text was recorded'

rc=0
FM_OFFLOAD_RUN_RECORD=$record_dir/failed.jsonl offload --project 'my "proj"' -- bash -c 'exit 37' > "$tmp/rec-failed.out" 2>&1 || rc=$?
[ "$rc" = 37 ] || fail "failed recorded run returned $rc"
assert_whole_lines "$record_dir/failed.jsonl"
[ "$(record_ids "$record_dir/failed.jsonl" | sort -u | wc -l | tr -d ' ')" = 1 ] && [ "$(wc -l < "$record_dir/failed.jsonl" | tr -d ' ')" = 2 ] ||
  fail 'a failed run did not write two lines with one ID'
grep -q '"event":"end".*"exit":37,' "$record_dir/failed.jsonl" || fail 'end line does not carry the exit the caller sees'
grep -Fq '"project":"my \"proj\"","kind":"kind not given"' "$record_dir/failed.jsonl" || fail 'missing kind or escaped project not recorded'
pass 'records a start and an end line with one run ID for a successful and a failed job'

FM_OFFLOAD_RUN_RECORD=$record_dir/paused.jsonl request_run recpause --target smoak -- true
rc=0
FAKE_SMOAK=battery FM_OFFLOAD_RUN_RECORD=$record_dir/paused.jsonl with_approval recbattery --target smoak -- true > /dev/null 2>&1 || rc=$?
[ "$rc" = 75 ] || fail "battery refusal returned $rc"
if FM_OFFLOAD_RUN_RECORD=$record_dir/paused.jsonl offload --kind phone -- true > /dev/null 2>&1; then fail 'an unknown kind was accepted'; fi
[ ! -e "$record_dir/paused.jsonl" ] || fail 'a run that never started wrote a record'
pass 'writes nothing for an approval pause, a battery refusal or a bad argument'

# An uncaught kill leaves the start line only.
rc=0
mkdir "$tmp/killed-tmp"
( cd "$repo/subdir" && FM_OFFLOAD_RUN_RECORD=$record_dir/killed.jsonl TMPDIR=$tmp/killed-tmp exec "$ROOT/bin/fm-offload.sh" --kind build -- sleep 30 ) > "$tmp/killed.out" 2>&1 &
killed=$!
for _ in $(seq 1 100); do grep -q '"event":"start"' "$record_dir/killed.jsonl" 2>/dev/null && break; sleep 0.1; done
kill -KILL "$killed"
wait "$killed" 2>/dev/null || :
# The remote side sees its input close and unwinds on its own.
for _ in $(seq 1 100); do [ -z "$(find "$FAKE_HOME" -mindepth 1 -maxdepth 1 -name '.fm-offload.*' -print)" ] && break; sleep 0.1; done
assert_clean
sleep 0.5
assert_whole_lines "$record_dir/killed.jsonl"
if [ "$(wc -l < "$record_dir/killed.jsonl" | tr -d ' ')" != 1 ] || ! grep -q '"event":"start".*"kind":"build"' "$record_dir/killed.jsonl"; then
  fail "an uncaught kill did not leave only the start line: $(cat "$record_dir/killed.jsonl" 2>&1)"
fi
pass 'leaves only the start line after an uncaught kill'

pids=()
for n in 1 2 3 4; do
  FM_OFFLOAD_RUN_RECORD=$record_dir/busy.jsonl offload -- bash -c "sleep 0.$n; exit $n" > "$tmp/busy.$n.out" 2>&1 &
  pids+=("$!")
done
for n in 1 2 3 4; do
  rc=0; wait "${pids[n-1]}" || rc=$?
  [ "$rc" = "$n" ] || fail "concurrent run $n returned $rc"
done
assert_whole_lines "$record_dir/busy.jsonl"
[ "$(wc -l < "$record_dir/busy.jsonl" | tr -d ' ')" = 8 ] || fail 'concurrent runs did not write eight lines'
for id in $(record_ids "$record_dir/busy.jsonl" | sort -u); do
  [ "$(grep -c "\"event\":\"start\",\"run_id\":\"$id\"" "$record_dir/busy.jsonl")" = 1 ] &&
    [ "$(grep -c "\"event\":\"end\",\"run_id\":\"$id\"" "$record_dir/busy.jsonl")" = 1 ] || fail "run $id lacks one start and one end"
done
[ "$(record_ids "$record_dir/busy.jsonl" | sort -u | wc -l | tr -d ' ')" = 4 ] || fail 'concurrent runs share a run ID'
assert_clean
pass 'keeps whole lines and distinct run IDs when runs overlap'

touch "$tmp/not-a-folder"
rc=0
FM_OFFLOAD_RUN_RECORD=$tmp/not-a-folder/runs.jsonl offload -- bash -c 'printf ran; exit 37' > "$tmp/unwritable.out" 2>&1 || rc=$?
[ "$rc" = 37 ] || fail "an unwritable record changed the exit to $rc"
[ "$(grep -c 'warning: run record not written' "$tmp/unwritable.out")" = 1 ] || fail "expected one warning: $(<"$tmp/unwritable.out")"
grep -q ran "$tmp/unwritable.out" || fail 'the job did not run'
: > "$tmp/elsewhere.jsonl"
ln -s "$tmp/elsewhere.jsonl" "$record_dir/link.jsonl"
rc=0
FM_OFFLOAD_RUN_RECORD=$record_dir/link.jsonl offload -- true > "$tmp/link.out" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ ! -s "$tmp/elsewhere.jsonl" ] && [ "$(grep -c 'warning: run record not written' "$tmp/link.out")" = 1 ] ||
  fail "a symlinked record was followed or changed the exit ($rc): $(<"$tmp/link.out")"
assert_clean
pass 'warns once and keeps the job exit when the record cannot be written or is a symlink'

# --- process cleanup ---
# Each command leaves a grandchild that would outlive it. Its output goes to
# /dev/null so a leftover cannot hold the job's output stream open.
leftover_alive() { [ -s "$1" ] && ps -o stat= -p "$(<"$1")" 2>/dev/null | grep -qv '^Z'; }
fail_leftover() {
  [ ! -s "$1" ] || kill -KILL "$(<"$1")" 2>/dev/null || :
  fail "$2"
}
# Start a job in the background, wait for its grandchild, then drop the client
# the way a stopped worker does, with a hard kill.
disconnect_with_leftover() {
  local pidfile=$1 client i
  shift
  ( cd "$repo/subdir" && exec "$ROOT/bin/fm-offload.sh" -- "$@" ) > "$pidfile.out" 2>&1 &
  client=$!
  for i in $(seq 1 100); do [ -s "$pidfile" ] && break; sleep 0.1; done
  [ -s "$pidfile" ] || { kill -KILL "$client" 2>/dev/null; fail "the job did not start: $(<"$pidfile.out")"; }
  kill -KILL "$client"
  wait "$client" 2>/dev/null || :
}
# Poll until the grandchild is gone, for up to the given tenths of a second.
await_gone() {
  local i
  for i in $(seq 1 "$2"); do leftover_alive "$1" || return 0; sleep 0.1; done
  ! leftover_alive "$1"
}

# shellcheck disable=SC2016
disconnect_with_leftover "$tmp/gc-term.pid" bash -c 'sleep 300 > /dev/null 2>&1 & printf "%s\n" "$!" > "$1"; wait' _ "$tmp/gc-term.pid"
await_gone "$tmp/gc-term.pid" 50 || fail_leftover "$tmp/gc-term.pid" 'a grandchild outlived its job after the client disconnected'
for _ in $(seq 1 100); do [ -z "$(find "$FAKE_HOME" -mindepth 1 -maxdepth 1 -name '.fm-offload.*' -print)" ] && break; sleep 0.1; done
assert_clean
pass 'stops the processes a job started when its client disconnects'

# The ignored TERM is inherited by the shell and its sleep; only KILL works.
# shellcheck disable=SC2016
disconnect_with_leftover "$tmp/gc-kill.pid" bash -c 'trap "" TERM; sleep 300 > /dev/null 2>&1 & printf "%s\n" "$!" > "$1"; wait' _ "$tmp/gc-kill.pid"
await_gone "$tmp/gc-kill.pid" 150 || fail_leftover "$tmp/gc-kill.pid" 'a grandchild that ignores TERM outlived its job'
for _ in $(seq 1 100); do [ -z "$(find "$FAKE_HOME" -mindepth 1 -maxdepth 1 -name '.fm-offload.*' -print)" ] && break; sleep 0.1; done
assert_clean
pass 'kills a leftover that ignores TERM after a short wait'

rc=0
# shellcheck disable=SC2016
offload -- bash -c 'sleep 300 > /dev/null 2>&1 & printf "%s\n" "$!" > "$1"; exit 7' _ "$tmp/gc-end.pid" > "$tmp/gc-end.out" 2>&1 || rc=$?
[ "$rc" = 7 ] || fail_leftover "$tmp/gc-end.pid" "a job with a leftover returned $rc: $(<"$tmp/gc-end.out")"
! leftover_alive "$tmp/gc-end.pid" || fail_leftover "$tmp/gc-end.pid" 'a grandchild outlived a command that ended normally'
assert_clean
pass 'stops leftovers when the command ends normally and keeps its exit status'

# --- placement answer ---
# A stand-in placement reader: it prints FAKE_WHERE_ANSWERS as its answers,
# logs the kinds it was asked for, and sleeps first when told to.
mkdir -p "$tmp/reader"
cat > "$tmp/reader/where.py" <<'PYEOF'
import json, os, sys, time
with open(os.environ["FAKE_WHERE_LOG"], "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
time.sleep(float(os.environ.get("FAKE_WHERE_SLEEP", "0")))
answers = json.loads(os.environ["FAKE_WHERE_ANSWERS"])
kinds = [sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == "--kind"] or ["tests", "build", "simulator"]
print(json.dumps({"read_at": "2026-12-23T12:00:00Z", "answers": [a for a in answers if a["kind"] in kinds]}, indent=1))
PYEOF
export FAKE_WHERE_LOG=$tmp/reader/calls.log
# Usage: where_answers KIND=ANSWER:RULE[:CORES]... for stojack, as one JSON list.
where_answers() {
  local spec k rest value rule cores sep='' out='['
  for spec in "$@"; do
    k=${spec%%=*} rest=${spec#*=}
    IFS=: read -r value rule cores <<< "$rest"
    out+="$sep{\"mac\":\"stojack\",\"kind\":\"$k\",\"where_toml\":\"abc123def456\",\"answer\":\"$value\",\"rule\":\"$rule\""
    [ -z "$cores" ] || out+=",\"room\":{\"cores\":4.0,\"gb\":8.0},\"size\":{\"cores\":$cores,\"gb\":1.0}"
    out+='}'
    sep=,
  done
  printf '%s]' "$out"
}
placed() { FM_OFFLOAD_WHERE=$tmp/reader/where.py offload "$@"; }
swapping=$(where_answers tests=no:swapping build=no:swapping simulator=no:swapping)

for kind_args in '--kind tests' '--kind build' '--kind simulator' ''; do
  : > "$FAKE_SSH_LOG"
  rc=0
  # The word split of kind_args is the point.
  # shellcheck disable=SC2086
  FAKE_WHERE_ANSWERS=$swapping FM_OFFLOAD_RUN_RECORD=$record_dir/refused.jsonl placed $kind_args --output "$tmp/refused-out" -- printf 'must not run\n' > "$tmp/refused.out" 2> "$tmp/refused.err" || rc=$?
  [ "$rc" = 75 ] || fail "a hard no for ${kind_args:-no kind} returned $rc: $(<"$tmp/refused.out") $(<"$tmp/refused.err")"
  grep -q '^unavailable: stojack is a hard no for .*: swapping$' "$tmp/refused.out" || fail "refusal reason missing: $(<"$tmp/refused.out")"
  [ ! -s "$FAKE_SSH_LOG" ] || fail "a hard no for ${kind_args:-no kind} contacted SSH"
  [ ! -e "$tmp/refused-out" ] || fail 'a refused job created its output folder'
  [ ! -e "$record_dir/refused.jsonl" ] || fail 'a refused job wrote a run record'
done
grep -Fxq 'unavailable: stojack is a hard no for tests, build and simulator: swapping' "$tmp/refused.out" || fail "no-kind refusal reason: $(<"$tmp/refused.out")"
grep -q 'no --kind given' "$tmp/refused.err" || fail 'a missing kind was not pointed out'
[ "$(grep -c '' "$FAKE_WHERE_LOG")" = 4 ] && [[ $(tail -1 "$FAKE_WHERE_LOG") == *'--kind tests --kind build --kind simulator' ]] ||
  fail "the reader was not asked for every possible kind: $(<"$FAKE_WHERE_LOG")"
pass 'refuses with the reason and starts nothing when stojack is a hard no for every kind the job could be'

: > "$FAKE_SSH_LOG"
rc=0
FAKE_WHERE_ANSWERS=$swapping placed --target stojack-agentz --kind build -- true > "$tmp/explicit.out" 2>&1 || rc=$?
[ "$rc" = 75 ] && [ "$(<"$tmp/explicit.out")" = 'unavailable: stojack is a hard no for build: swapping' ] || fail "an explicit target with a hard no returned $rc: $(<"$tmp/explicit.out")"
rc=0
FAKE_WHERE_ANSWERS=$swapping FM_OFFLOAD_TARGET=stojack-agentz placed -- true > "$tmp/explicit-env.out" 2>&1 || rc=$?
[ "$rc" = 75 ] || fail "FM_OFFLOAD_TARGET with a hard no returned $rc: $(<"$tmp/explicit-env.out")"
[ ! -s "$FAKE_SSH_LOG" ] || fail 'an explicit target with a hard no contacted SSH'
pass 'keeps a hard no with an explicit target'

# Return the answer object of a record's start line.
# Usage: record_answer FILE [LINE]: the answer object of that line (default the start line).
record_answer() { sed -n "${2:-1}"'s/.*,"answer":\({.*}\)}$/\1/p' "$1"; }
: > "$FAKE_SSH_LOG"
rc=0
FAKE_WHERE_ANSWERS=$(where_answers tests=no:swapping build=unknown:no-limits simulator=no:swapping) FM_OFFLOAD_RUN_RECORD=$record_dir/mixed.jsonl \
  placed -- printf 'ran\n' > "$tmp/mixed.out" 2> "$tmp/mixed.err" || rc=$?
[ "$rc" = 0 ] && [ "$(<"$tmp/mixed.out")" = ran ] || fail "one unknown kind did not run on stojack ($rc): $(<"$tmp/mixed.err")"
[ "$(<"$FAKE_SSH_LOG")" = stojack-agentz ] || fail 'one unknown kind did not go to stojack'
[ "$(grep -c 'no --kind given' "$tmp/mixed.err")" = 1 ] || fail 'a missing kind was not pointed out once'
assert_whole_lines "$record_dir/mixed.jsonl"
answer=$(record_answer "$record_dir/mixed.jsonl")
[[ $answer == '{"answer":"unknown","reason":"stojack build: unknown (no-limits)","mac":"stojack","kinds":["tests","build","simulator"],"answers":[{"mac":"stojack","kind":"tests",'* ]] ||
  fail "one unknown kind was not recorded as unknown: $answer"
[ "$(record_answer "$record_dir/mixed.jsonl" 2)" = "$answer" ] || fail 'the end line carries another answer'
pass 'runs on stojack and records unknown when one possible kind is unknown'

rc=0
FM_OFFLOAD_RUN_RECORD=$record_dir/missing.jsonl offload --kind tests -- true > /dev/null 2>&1 || rc=$?
[ "$rc" = 0 ] && [[ $(record_answer "$record_dir/missing.jsonl") == '{"answer":"unknown","reason":"no placement reader at '* ]] ||
  fail "a missing reader did not run as unknown ($rc)"
rc=0
started=$SECONDS
FAKE_WHERE_SLEEP=30 FM_OFFLOAD_WHERE_TIMEOUT=1 FAKE_WHERE_ANSWERS=$swapping FM_OFFLOAD_RUN_RECORD=$record_dir/slow.jsonl \
  placed --kind tests -- true > "$tmp/slow.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "a reader that timed out stopped the job ($rc): $(<"$tmp/slow.out")"
[ $((SECONDS - started)) -lt 10 ] || fail 'the reader was not stopped at its time limit'
[[ $(record_answer "$record_dir/slow.jsonl") == '{"answer":"unknown","reason":"the placement reader did not answer within 1 seconds",'*'"answers":null}' ]] ||
  fail "a timed-out reader was not recorded as unknown: $(record_answer "$record_dir/slow.jsonl")"
pass 'keeps the default and records unknown when the reader is missing or times out'

rc=0
FAKE_WHERE_ANSWERS=$(where_answers build=yes:room:0.0) FM_OFFLOAD_RUN_RECORD=$record_dir/zero.jsonl placed --kind build -- true > "$tmp/zero.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "a 0.00-core yes did not run ($rc): $(<"$tmp/zero.out")"
answer=$(record_answer "$record_dir/zero.jsonl")
[[ $answer == '{"answer":"unknown","reason":"stojack build: yes (room), counted as unknown: its size is not above 0.00 cores",'* ]] ||
  fail "a 0.00-core yes was not recorded as unknown: $answer"
rc=0
FAKE_WHERE_ANSWERS=$(where_answers build=yes:room:1.5) FM_OFFLOAD_RUN_RECORD=$record_dir/yes.jsonl placed --kind build -- true > /dev/null 2>&1 || rc=$?
[ "$rc" = 0 ] && [[ $(record_answer "$record_dir/yes.jsonl") == '{"answer":"yes","reason":"stojack build: yes (room)",'*'"size":{"cores":1.5,"gb":1.0}}]}' ]] ||
  fail "a sized yes was not recorded whole ($rc): $(record_answer "$record_dir/yes.jsonl")"
assert_clean
pass 'records a yes that rests on a 0.00-core size as unknown, and a sized yes as yes'
