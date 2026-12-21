#!/usr/bin/env bash
# Usage: fm-offload.sh [--target SSH_ALIAS] [--output NEW_DIR [--result REL_PATH]...]
#                      [--simulator DEVICE_TYPE RUNTIME]
#                      [--run ID --project NAME --jobs SUMMARY --duration ESTIMATE]
#                      -- COMMAND [ARG...]
# Run from a worker's isolated Git copy. See --help for the scratch contract.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-offload.sh [--target SSH_ALIAS] [--output NEW_DIR [--result REL_PATH]...]
                     [--simulator DEVICE_TYPE RUNTIME]
                     [--run ID --project NAME --jobs SUMMARY --duration ESTIMATE]
                     -- COMMAND [ARG...]

Run a trusted, noninteractive command from your isolated Git worktree over
SSH. Builds and tests default to stojack-agentz; simulator jobs default to
smoak. Override with FM_OFFLOAD_TARGET or --target. Additional targets are
OpenSSH Host entries with their own HostName, User, and IdentityFile. The
built-in smoak target uses ~/.ssh/agentz_smoak and requires a trusted host key.
A battery refusal prints "unavailable: smoak on battery" and returns 75
without starting a job or falling back to another host.

Smoak requires a fresh run ID and a one-line project, jobs summary, and rough
length. Put a batch of jobs in one COMMAND to request a single approval.
The first call records one paused status and returns 75 without contacting
smoak. Wait for Firstmate to obtain Bridge approval, then repeat the exact
invocation from the same worktree without changing HEAD. Approval is single
use, including if SSH fails. Stojack does not require approval.

Approval handoff: the paused status names the run key and its binding. Only
after a yes, Firstmate atomically writes the line `fm-offload-approve-v1 BINDING`
to `$FM_TASK_INBOX/smoak-run-ID/approved` and resolves the matching key.

Tracked and nonignored untracked files are copied as they are on disk,
including edits and deletions. Git metadata, ignored files, and submodule
contents are not transferred. Don't send secrets. The command runs with
scratch HOME and TMPDIR. This is not an OS sandbox: keep the command and
its writes inside the job's scratch space. Job stdout and stderr are streamed
as one output stream.

Repeat --result for regular files relative to the copied root; they are copied
to a new local --output directory even if the command fails. No symlink paths
or overwrites. A nonzero command status takes precedence over transfer errors.

--simulator requires --output, full Xcode and the specified runtime. Pass
simctl identifiers (e.g. com.apple.CoreSimulator.SimDeviceType.iPhone-16 and
com.apple.CoreSimulator.SimRuntime.iOS-18-5). The command gets FM_SIMULATOR_UDID
and SIMULATOR_DEVICE_SET_PATH for its private device set; use xcrun simctl
--set "$SIMULATOR_DEVICE_SET_PATH" for app install/launch. The wrapper takes
simulator.png after the check and shuts down only its device. Ordinary errors
and disconnects trigger cleanup, on wake if the host was asleep. A hard kill
or host failure can leave scratch; the connection error names the job.
EOF
}

die() { printf 'fm-offload: %s\n' "$*" >&2; exit 1; }
output='' device='' runtime='' option_end=0
target=${FM_OFFLOAD_TARGET:-}
run='' project='' jobs='' duration=''
results=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --target) [ "$#" -ge 2 ] && [ -n "$2" ] || die '--target needs an SSH alias'; target=$2; shift 2 ;;
    --run|--project|--jobs|--duration)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [[ ! $2 =~ [[:cntrl:]] ]] || die "$1 needs a nonempty, single-line value"
      case "$1" in
        --run) run=$2 ;;
        --project) project=$2 ;;
        --jobs) jobs=$2 ;;
        --duration) duration=$2 ;;
      esac
      shift 2 ;;
    --output) [ "$#" -ge 2 ] && [ -n "$2" ] || die '--output needs a new directory'; output=$2; shift 2 ;;
    --result)
      [ "$#" -ge 2 ] || die '--result needs a relative path'
      case "/$2/" in *//*|*/./*|*/../*) die "unsafe result path: $2" ;; esac
      results+=("$2"); shift 2 ;;
    --simulator)
      [ "$#" -ge 3 ] || die '--simulator needs a device type and runtime'
      [[ $2 == com.apple.CoreSimulator.SimDeviceType.* && $3 == com.apple.CoreSimulator.SimRuntime.* ]] ||
        die '--simulator needs full simctl device type and runtime identifiers'
      device=$2; runtime=$3; shift 3 ;;
    --) shift; option_end=1; break ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done
[ "$option_end" = 1 ] && [ "$#" -gt 0 ] || die 'give a command after --'
if [ -z "$target" ]; then
  if [ -n "$device" ]; then target=smoak; else target=stojack-agentz; fi
fi
[[ $target =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die 'target must be an SSH host alias'
if [ -n "$device" ] || [ "${#results[@]}" -gt 0 ]; then
  [ -n "$output" ] || die '--result and --simulator require --output'
fi
if [ -n "$device" ]; then
  for result in ${results[@]+"${results[@]}"}; do
    case "$result" in simulator.png|simulator.png/*) die 'simulator.png is reserved for the simulator screenshot' ;; esac
  done
fi
root=$(git rev-parse --show-toplevel) || die 'run this from the job Git worktree'

require_smoak_approval() {
  local inbox=${FM_TASK_INBOX:-} key record status_file head binding
  [[ $run =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$ ]] && [ -n "$project" ] && [ -n "$jobs" ] && [ -n "$duration" ] ||
    die 'smoak needs --run ID, --project NAME, --jobs SUMMARY, and --duration ESTIMATE'
  [[ $inbox == /*.inbox && -d $inbox && ! -L $inbox ]] || die 'smoak approval requires the worker FM_TASK_INBOX'
  key=smoak-run-$run
  record=$inbox/$key
  status_file=${inbox%.inbox}.status
  [ ! -L "$status_file" ] || die 'worker status path is a symlink'
  head=$(git -C "$root" rev-parse --verify HEAD) || die 'smoak approval needs a committed HEAD'
  # Bind the approval to this invocation, not only the human-readable card.
  # Do not put the command arguments in the status or approval record.
  binding=$(printf '%s\0' fm-offload-v1 "$root" "$head" "$key" "$project" "$jobs" "$duration" \
    "$output" "$device" "$runtime" "${#results[@]}" ${results[@]+"${results[@]}"} "$@" | shasum -a 256)
  binding=${binding%% *}
  if mkdir -m 700 -- "$record" 2>/dev/null; then
    printf '%s\n' "$binding" > "$record/binding"
    printf 'paused [key=%s] [at=%s]: smoak approval requested for %s: %s (about %s); binding=%s\n' \
      "$key" "$(date +%s)" "$project" "$jobs" "$duration" "$binding" >> "$status_file"
  fi
  [ -d "$record" ] && [ ! -L "$record" ] && [ -f "$record/binding" ] && [ ! -L "$record/binding" ] ||
    die "invalid or incomplete smoak request record: $key"
  cmp -s "$record/binding" <(printf '%s\n' "$binding") || die "smoak request changed: use a new run ID ($key)"
  if [ ! -f "$record/approved" ]; then
    printf 'fm-offload: waiting for Firstmate to confirm Bridge approval (%s)\n' "$key" >&2
    exit 75
  fi
  if [ -L "$record/approved" ] || ! cmp -s "$record/approved" <(printf 'fm-offload-approve-v1 %s\n' "$binding"); then
    die "approval does not match $key"
  fi
  mkdir -m 700 -- "$record/started" 2>/dev/null || die "smoak approval already used: $key"
}

case "$(printf '%s' "$target" | LC_ALL=C tr '[:upper:]' '[:lower:]')" in
  smoak|smoak-agentz|smoak.siberian-alewife.ts.net|smoak.siberian-alewife.ts.net.)
    target=smoak
    require_smoak_approval "$@"
    ;;
esac
if [ -n "$output" ]; then mkdir -m 700 -- "$output" || die '--output must be a new directory'; fi

# One non-PTY SSH session owns the whole job. A forced SSH wrapper can deny
# admission without starting Bash; it cannot deny a second connection needed
# for results or cleanup because there is no second connection.
read -r -d '' remote_program <<'REMOTE' || :
set -euo pipefail
umask 077
label=$1 token=$2 bytes=$3 device=$4 runtime=$5 count=$6; shift 6
results=()
while [ "$count" -gt 0 ]; do results+=("$1"); shift; count=$((count - 1)); done
[[ $token =~ ^fm-offload\.[a-zA-Z0-9]+$ && $bytes =~ ^[0-9]+$ ]] || exit 1
printf 'fm-offload-v1\n'
exec 3>&1 >&2

job=$HOME/.$token
udid= child= watcher=
sim=(xcrun simctl --set "$job/devices")
finish() {
  local rc=$? shutdown_failed=0 clean_failed=0
  trap '' HUP INT TERM
  if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || :; fi
  if [ -n "$child" ]; then kill -TERM "$child" 2>/dev/null || :; fi
  if [ -n "$udid" ] && ! "${sim[@]}" shutdown "$udid" >/dev/null 2>&1; then shutdown_failed=1; fi
  rm -rf -- "$job" 2>/dev/null || clean_failed=1
  if [ "$shutdown_failed" = 1 ]; then
    printf 'fm-offload: could not shut down job simulator %s\n' "$udid" >&2
    [ "$rc" -ne 0 ] || rc=1
  fi
  if [ "$clean_failed" = 1 ]; then
    printf 'fm-offload: could not remove %s\n' "$job" >&2
    [ "$rc" -ne 0 ] || rc=1
  fi
  # Distinguish a completed command that returned 255 from a dropped SSH channel.
  if [ "$rc" = 255 ]; then printf 'fm-offload-exit-255\n' >&3; fi
  exit "$rc"
}

if [ -n "$device" ]; then
  if ! xcrun simctl list >/dev/null; then
    printf 'fm-offload: %s has no Xcode yet, or Xcode simctl is unavailable; keep phone checks off X.\n' "$label" >&2
    exit 1
  fi
  if ! xcodebuild -checkFirstLaunchStatus; then
    printf 'fm-offload: Xcode first launch is not complete on %s.\n' "$label" >&2
    exit 1
  fi
fi
mkdir -- "$job"
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -- "$job/tree" "$job/home" "$job/tmp" "$job/results" "$job/devices"
# Read exactly the length of the archive, leaving stdin open as the lease.
head -c "$bytes" > "$job/input.tar"
COPYFILE_DISABLE=1 tar -xf "$job/input.tar" -C "$job/tree"
rm -- "$job/input.tar"
owner=$$
# Explicit stdin prevents Bash from replacing it with /dev/null for the
# background reader. EOF means the client went away; unwind owned resources.
( IFS= read -r unused || kill -TERM "$owner" 2>/dev/null ) <&0 &
watcher=$!

if [ -n "$device" ]; then
  udid=$("${sim[@]}" create "Firstmate $token" "$device" "$runtime")
  "${sim[@]}" boot "$udid"
  "${sim[@]}" bootstatus "$udid" </dev/null &
  child=$!
  wait "$child"
  child=
  export FM_SIMULATOR_UDID=$udid SIMULATOR_DEVICE_SET_PATH=$job/devices
fi
(
  cd -- "$job/tree"
  export HOME=$job/home TMPDIR=$job/tmp
  exec "$@"
) </dev/null 3>&- &
child=$!
rc=0
wait "$child" || rc=$?
child=
if [ -n "$udid" ] && ! "${sim[@]}" io "$udid" screenshot "$job/results/simulator.png"; then
  printf 'fm-offload: simulator screenshot failed\n' >&2
  [ "$rc" -ne 0 ] || rc=1
fi
cd -- "$job/tree"
for path in ${results[@]+"${results[@]}"}; do
  # Reject a symlink at any component, not just the leaf.
  part=$path
  while [ ! -L "$part" ] && [[ $part == */* ]]; do part=${part%/*}; done
  if [ -L "$part" ] || [ ! -f "$path" ]; then
    printf 'fm-offload: result is missing or not a regular file path: %s\n' "$path" >&2
    [ "$rc" -ne 0 ] || rc=1
    continue
  fi
  directory=.
  if [[ $path == */* ]]; then directory=${path%/*}; fi
  if ! mkdir -p -- "$job/results/$directory" || ! ln -f -- "$path" "$job/results/$path"; then
    printf 'fm-offload: could not stage result: %s\n' "$path" >&2
    [ "$rc" -ne 0 ] || rc=1
  fi
done
if [ -n "$device" ] || [ "${#results[@]}" -gt 0 ]; then
  if ! COPYFILE_DISABLE=1 tar -cf - -C "$job/results" . >&3; then [ "$rc" -ne 0 ] || rc=1; fi
fi
exit "$rc"
REMOTE

ssh_options=(-T -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=2
  -o ControlPath=none -o ClearAllForwardings=yes -o ForwardAgent=no -o ForwardX11=no -o StrictHostKeyChecking=yes)
ssh_host=$target label=$target
case "$target" in
  stojack-agentz) label=stojack ;;
  smoak)
    ssh_host=smoak.siberian-alewife.ts.net
    ssh_options+=(-l agentz -o HostKeyAlias=smoak -o IdentitiesOnly=yes -i "$HOME/.ssh/agentz_smoak")
    ;;
esac

local_tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-offload.XXXXXXXX")
token=${local_tmp##*/}
active='' uploader='' display='' detector=''
# Invoked by the EXIT trap.
# shellcheck disable=SC2329
cleanup() {
  trap '' HUP INT TERM
  local pid
  for pid in "$uploader" "$active" "$display" "$detector"; do
    if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  done
  rm -rf -- "$local_tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

git -C "$root" ls-files -z --cached --others --exclude-standard > "$local_tmp/git-files"
(
  cd -- "$root"
  while IFS= read -r -d '' path; do
    # Skip deleted files and submodules. Don't copy through a tracked
    # directory that was replaced by a symlink in the working tree.
    parent=$path
    while [[ $parent == */* ]]; do
      parent=${parent%/*}
      [ ! -L "$parent" ] || continue 2
    done
    if [ -L "$path" ] || [ -f "$path" ]; then printf '%s\0' "$path"; fi
  done < "$local_tmp/git-files"
) > "$local_tmp/files"
COPYFILE_DISABLE=1 tar -cf "$local_tmp/tree.tar" -C "$root" --no-recursion --null -T "$local_tmp/files"
bytes=$(wc -c < "$local_tmp/tree.tar" | tr -d '[:space:]')

# SSH reassembles arguments into a shell command. Single-quote every word
# for the login shell before the explicit Bash entry point.
remote_command='exec bash -c'
for arg in "$remote_program" fm-offload "$label" "$token" "$bytes" "$device" "$runtime" "${#results[@]}" ${results[@]+"${results[@]}"} "$@"; do
  quoted=${arg//\'/\'\\\'\'}
  remote_command+=" '$quoted'"
done

mkfifo "$local_tmp/input" "$local_tmp/stream" "$local_tmp/inspect"
# Keep input open without a background sleep. SSH detects local interruption
# as a closed stream on the remote side; no username-wide kill is needed.
exec 4<> "$local_tmp/input"
# Only remember the exact admission message if it appears on stderr. Don't
# log the check's output just to detect a battery refusal.
grep -aFx 'unavailable: smoak on battery' < "$local_tmp/inspect" > "$local_tmp/battery" 4>&- &
detector=$!
tee "$local_tmp/inspect" < "$local_tmp/stream" 4>&- &
display=$!
# The SSH command string is intentionally assembled and quoted on the client.
# shellcheck disable=SC2029
ssh "${ssh_options[@]}" "$ssh_host" "$remote_command" < "$local_tmp/input" > "$local_tmp/received" 2> "$local_tmp/stream" 4>&- &
active=$!
cat "$local_tmp/tree.tar" >&4 &
uploader=$!
status=0
wait "$active" || status=$?
active=''
kill -TERM "$uploader" 2>/dev/null || :
wait "$uploader" 2>/dev/null || :
uploader=''
exec 4>&-
wait "$display" || :
display=''
wait "$detector" || :
detector=''
exec 5< "$local_tmp/received"
header=''
IFS= read -r header <&5 || :
if [ "$status" = 255 ] && [ "$label" = smoak ] && ! tail -c 20 "$local_tmp/received" | grep -qx 'fm-offload-exit-255'; then
  printf 'fm-offload: smoak unreachable or asleep (SSH status 255; scratch token %s if admitted)\n' "$token" >&2
fi
if [ "$header" != fm-offload-v1 ]; then
  if [ "$label" = smoak ] && { [ "$header" = 'unavailable: smoak on battery' ] || [ -s "$local_tmp/battery" ]; }; then
    [ -s "$local_tmp/battery" ] || printf '%s\n' 'unavailable: smoak on battery'
    exit 75
  fi
  [ ! -s "$local_tmp/received" ] || cat "$local_tmp/received" >&2
  die "$label did not admit the offload session (SSH status $status)"
fi
if [ -n "$device" ] || [ "${#results[@]}" -gt 0 ]; then
  if [ "$status" = 0 ] || [ "$(wc -c < "$local_tmp/received")" -gt "$(( ${#header} + 1 ))" ]; then
    if ! COPYFILE_DISABLE=1 tar -xf - -C "$output" <&5; then
      printf 'fm-offload: could not copy result files into %s\n' "$output" >&2
      [ "$status" -ne 0 ] || status=1
    fi
  fi
fi
exit "$status"
