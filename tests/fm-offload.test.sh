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
cat > "$fake_bin/xcrun" <<'EOF'
#!/usr/bin/env bash
set -eu
[ "$1" = simctl ]; shift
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
unset FM_OFFLOAD_TARGET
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
# shellcheck disable=SC2016
with_approval sim --output "$tmp/sim" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- bash -ec '
  [[ $FM_SIMULATOR_UDID = fake-udid && -d $SIMULATOR_DEVICE_SET_PATH ]]
  exit 42
' > "$tmp/sim.out" 2>&1 || rc=$?
[ "$rc" = 42 ] || fail "simulator command returned $rc"
[ "$(<"$tmp/sim.log")" = $'create\nboot\nbootstatus\nio\nshutdown' ] || fail 'incorrect simulator lifecycle'
[ "$(<"$tmp/sim/simulator.png")" = 'fake image' ] || fail 'simulator screenshot not copied'
assert_clean
pass 'uses a private simulator, returns its screenshot and shuts down on job failure'

: > "$FAKE_SIM_LOG"
rc=0
# Signal the fake remote controller, not just the job process.
# shellcheck disable=SC2016
with_approval cancelled --output "$tmp/cancelled" --simulator com.apple.CoreSimulator.SimDeviceType.iPhone-16 com.apple.CoreSimulator.SimRuntime.iOS-18-5 -- bash -c 'kill -TERM "$PPID"' > "$tmp/cancelled.out" 2>&1 || rc=$?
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
