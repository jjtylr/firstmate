#!/usr/bin/env bash
# Usage: fm-offload.sh [--target SSH_ALIAS] [--kind tests|build|simulator]
#                      [--output NEW_DIR [--result REL_PATH]...]
#                      [--simulator DEVICE_TYPE RUNTIME]
#                      [--run ID --project NAME --jobs SUMMARY --duration ESTIMATE]
#                      -- COMMAND [ARG...]
# Run from a worker's isolated Git copy. See --help for the scratch contract.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-offload.sh [--target SSH_ALIAS] [--kind tests|build|simulator]
                     [--output NEW_DIR [--result REL_PATH]...]
                     [--simulator DEVICE_TYPE RUNTIME]
                     [--run ID --project NAME --jobs SUMMARY --duration ESTIMATE]
                     -- COMMAND [ARG...]

Run a trusted, noninteractive command from your isolated Git worktree over
SSH. Every job, simulator checks included, defaults to stojack-agentz.
Override with FM_OFFLOAD_TARGET or --target. Additional targets are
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

--simulator requires --output, full Xcode and the specified runtime. When the
host's selected developer tools lack simctl (Command Line Tools only) and
DEVELOPER_DIR is unset, a simulator job uses
/Applications/Xcode.app/Contents/Developer as DEVELOPER_DIR for the checks, the
simulator and the command, without changing xcode-select. Pass
simctl identifiers (e.g. com.apple.CoreSimulator.SimDeviceType.iPhone-16 and
com.apple.CoreSimulator.SimRuntime.iOS-18-5). The command gets FM_SIMULATOR_UDID
and SIMULATOR_DEVICE_SET_PATH for its private device set; use xcrun simctl
--set "$SIMULATOR_DEVICE_SET_PATH" for app install/launch. The wrapper takes
simulator.png after the check and shuts down only its device. Ordinary errors
and disconnects trigger cleanup, on wake if the host was asleep. A hard kill
or host failure can leave scratch; the connection error names the job.

Process cleanup: the command runs in its own process group. When the command
ends, or the job ends early (client disconnect, HUP, INT or TERM), every
process still in that group gets TERM, then KILL after 5 seconds. Only that
group is signalled, never a match by name, user or path. A process that leaves
the group (for example by starting its own session) is out of reach and can
outlive the job.

Run record: every run is logged to /Users/Shared/firstmate/offload-runs.jsonl
(FM_OFFLOAD_RUN_RECORD overrides the path), one file shared by every home on
this Mac. The folder (mode 755) and file (mode 644) are created on first use,
readable by every login and writable by the login that runs Firstmate; a
symlink at the folder, the file or its lock is refused. A run starts when the
remote host admits the job: a call that ends earlier (approval pause, battery
refusal, unreachable host, bad argument) writes nothing. Then one JSON line
with "event":"start" is appended, and one with "event":"end" when the call
ends normally, fails, or catches HUP, INT or TERM. A hard kill leaves only the
start line, so an unmatched start is a run still going or one that was killed.
Both lines carry: record ("fm-offload-run-v1"), event, run_id (the same on
both lines), home (FM_HOME), task (FM_TASK_ID), project (--project, else the
task record's project folder name), kind (--kind as given, else "kind not
given"), mac (the target's label, e.g. stojack or smoak), decided_at_utc,
started_at_utc and answer (the placement answer acted on; null until Firstmate
reads one). The end line adds ended_at_utc and exit (the status this call
returns). Times are UTC, ISO 8601 with a Z. Unknown values are null. The
command text is never recorded. Each line is appended whole while holding a
kernel file lock on offload-runs.lock beside the file, so a killed holder
never leaves it stuck. A record that cannot be written prints one warning and
never changes the job or its exit status.
EOF
}

die() { printf 'fm-offload: %s\n' "$*" >&2; exit 1; }
output='' device='' runtime='' option_end=0
target=${FM_OFFLOAD_TARGET:-}
run='' project='' jobs='' duration='' kind=''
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
    --kind)
      [ "$#" -ge 2 ] && [[ $2 == tests || $2 == build || $2 == simulator ]] || die '--kind needs tests, build or simulator'
      kind=$2; shift 2 ;;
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
  target=stojack-agentz
fi
[[ $target =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die 'target must be an SSH host alias'
decided_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if [ -n "$device" ] || [ "${#results[@]}" -gt 0 ]; then
  [ -n "$output" ] || die '--result and --simulator require --output'
fi
if [ -n "$device" ]; then
  for result in ${results[@]+"${results[@]}"}; do
    case "$result" in simulator.png|simulator.png/*) die 'simulator.png is reserved for the simulator screenshot' ;; esac
  done
fi
root=$(git rev-parse --show-toplevel) || die 'run this from the job Git worktree'

# Run record (see --help). The lock and append functions are kept separate so
# a caller can hold one lock across reading the record and appending a line.
run_record=${FM_OFFLOAD_RUN_RECORD:-/Users/Shared/firstmate/offload-runs.jsonl}
run_record_lock_fd=''
run_record_warned=''

run_record_warn() {
  # One warning per invocation, across the subshell that writes the start line.
  if [ -n "$run_record_warned" ] && [ -e "$run_record_warned" ]; then return 0; fi
  if [ -n "$run_record_warned" ]; then : > "$run_record_warned" 2>/dev/null || :; fi
  printf 'fm-offload: warning: run record not written (%s): %s\n' "$1" "$run_record" >&2
}

# Create the folder and file if absent; refuse symlinks and non-regular files.
run_record_prepare() {
  local dir=${run_record%/*}
  [ "$dir" != "$run_record" ] && [ -n "$dir" ] || return 1
  [ ! -L "$dir" ] || return 1
  if [ ! -e "$dir" ]; then mkdir -m 755 -- "$dir" 2>/dev/null || :; fi
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  local path
  for path in "$run_record" "${run_record%.jsonl}.lock"; do
    [ ! -L "$path" ] || return 1
    if [ ! -e "$path" ]; then ( umask 022; set -C; : > "$path" ) 2>/dev/null || :; fi
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
  done
}

# Take the shared lock on fd 8. The kernel releases it when every copy of the
# descriptor closes, so a killed holder never leaves it stuck. Start no child
# process while holding it, or the child keeps the lock alive.
run_record_lock() {
  local lock=${run_record%.jsonl}.lock
  run_record_prepare || return 1
  exec 8>> "$lock" || return 1
  run_record_lock_fd=8
  if command -v lockf >/dev/null 2>&1; then
    lockf -s -t 10 8 && return 0
  elif command -v flock >/dev/null 2>&1; then
    flock -w 10 8 && return 0
  fi
  run_record_unlock
  return 1
}

run_record_unlock() {
  if [ -n "$run_record_lock_fd" ]; then exec 8>&-; run_record_lock_fd=''; fi
}

# Append one whole line; the caller holds the lock.
run_record_append() {
  [ -n "$run_record_lock_fd" ] && [ ! -L "$run_record" ] && [ -f "$run_record" ] || return 1
  printf '%s\n' "$1" >> "$run_record"
}

json_string() {
  local s=$1 out='' i c
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  if [[ $s =~ [[:cntrl:]] ]]; then
    for ((i = 0; i < ${#s}; i++)); do
      c=${s:i:1}
      if [[ $c =~ [[:cntrl:]] ]]; then printf -v c '\\u%04x' "'$c"; fi
      out+=$c
    done
    s=$out
  fi
  printf '"%s"' "$s"
}
json_or_null() { if [ -n "$1" ]; then json_string "$1"; else printf null; fi; }

# The project: --project as given, else the folder name in the task's record.
run_record_project() {
  local meta line
  if [ -n "$project" ]; then printf '%s' "$project"; return 0; fi
  [ -n "${FM_HOME:-}" ] && [[ ${FM_TASK_ID:-} =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 0
  meta=$FM_HOME/state/$FM_TASK_ID.meta
  [ -f "$meta" ] && [ -r "$meta" ] || return 0
  line=$(grep -m1 '^project=' "$meta" 2>/dev/null) || return 0
  line=${line#project=}
  line=${line%/}
  [ -n "$line" ] && printf '%s' "${line##*/}"
}

# Usage: run_record_line start STARTED | end STARTED ENDED EXIT
run_record_line() {
  local line
  line="{\"record\":\"fm-offload-run-v1\",\"event\":\"$1\",\"run_id\":$(json_string "$run_id")"
  line+=",\"home\":$(json_or_null "${FM_HOME:-}"),\"task\":$(json_or_null "${FM_TASK_ID:-}")"
  line+=",\"project\":$(json_or_null "$record_project"),\"kind\":$(json_string "${kind:-kind not given}")"
  line+=",\"mac\":$(json_string "$label"),\"decided_at_utc\":\"$decided_at\",\"started_at_utc\":\"$2\""
  if [ "$1" = end ]; then line+=",\"ended_at_utc\":\"$3\",\"exit\":$4"; fi
  line+=',"answer":null}'
  printf '%s' "$line"
}

# Lock, append one line, unlock. Never fails the caller.
run_record_write() {
  local line
  line=$(run_record_line "$@") || { run_record_warn 'could not format the line'; return 0; }
  if ! run_record_lock; then run_record_warn 'could not open or lock it'; return 0; fi
  run_record_append "$line" 2>/dev/null || run_record_warn 'could not append'
  run_record_unlock
  return 0
}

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
udid= child= watcher= group=
sim=(xcrun simctl --set "$job/devices")
# True while a process other than a zombie is in the command's group.
group_alive() {
  ps -A -o pgid=,stat= | awk -v g="$group" '$1 == g && $2 !~ /^Z/ { found = 1 } END { exit !found }'
}
# Stop what is left in the command's own group: TERM, up to 5 seconds, KILL.
stop_group() {
  local i
  [ -n "$group" ] || return 0
  if kill -TERM -- "-$group" 2>/dev/null; then
    for ((i = 0; i < 50; i++)); do
      group_alive || break
      sleep 0.1
    done
    if group_alive; then kill -KILL -- "-$group" 2>/dev/null || :; fi
  fi
  group=
}
finish() {
  local rc=$? shutdown_failed=0 clean_failed=0
  trap '' HUP INT TERM
  if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || :; fi
  if [ -n "$group" ]; then stop_group
  elif [ -n "$child" ]; then kill -TERM "$child" 2>/dev/null || :; fi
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
  # FM_OFFLOAD_REMOTE_XCODE is a test seam; real SSH sessions do not carry it.
  xcode=${FM_OFFLOAD_REMOTE_XCODE:-/Applications/Xcode.app/Contents/Developer}
  if [ -z "${DEVELOPER_DIR:-}" ] && ! xcrun --find simctl >/dev/null 2>&1 && [ -d "$xcode" ]; then
    export DEVELOPER_DIR=$xcode
  fi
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
own_group=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ') || own_group=
# Job control gives the command a process group of its own, led by $child
# (macOS has no setsid command), so cleanup reaches what it started.
set -m
(
  cd -- "$job/tree"
  export HOME=$job/home TMPDIR=$job/tmp
  exec "$@"
) </dev/null 3>&- &
child=$!
set +m
# A reaped child no longer shows; Bash already made it the group leader.
child_group=$(ps -o pgid= -p "$child" 2>/dev/null | tr -d ' ') || child_group=$child
if [ -n "$own_group" ] && [ "$child" != "$own_group" ] && [ "${child_group:-$child}" = "$child" ]; then
  group=$child
else
  printf 'fm-offload: the command has no process group of its own; only it will be stopped\n' >&2
fi
rc=0
wait "$child" || rc=$?
child=
stop_group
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
run_id=offload-$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
record_project=$(run_record_project) || record_project=''
run_record_warned=$local_tmp/record-warned
active='' uploader='' display='' detector='' reader=''
# Invoked by the EXIT trap.
# shellcheck disable=SC2329
cleanup() {
  local rc=$? pid started
  trap '' HUP INT TERM
  for pid in "$uploader" "$active" "$reader" "$display" "$detector"; do
    if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  done
  # The end line carries the exit status this call returns.
  if [ -f "$local_tmp/started" ] && started=$(<"$local_tmp/started"); then
    run_record_write end "$started" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc"
  fi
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

mkfifo "$local_tmp/input" "$local_tmp/stream" "$local_tmp/inspect" "$local_tmp/reply"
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
ssh "${ssh_options[@]}" "$ssh_host" "$remote_command" < "$local_tmp/input" > "$local_tmp/reply" 2> "$local_tmp/stream" 4>&- &
active=$!
# The run starts when the remote host admits the job and is about to read it.
# A refusal before that (battery, unreachable host) leaves no record. Bash reads
# a FIFO one byte at a time, so the first line is copied byte for byte and the
# rest, including the results archive, is left to cat.
(
  header='' read_status=0
  IFS= read -r header || read_status=$?
  if [ "$read_status" = 0 ]; then printf '%s\n' "$header"; else printf '%s' "$header"; fi
  if [ "$read_status" = 0 ] && [ "$header" = fm-offload-v1 ]; then
    started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    run_record_write start "$started"
    printf '%s\n' "$started" > "$local_tmp/started"
  fi
  exec cat
) < "$local_tmp/reply" > "$local_tmp/received" 4>&- &
reader=$!
cat "$local_tmp/tree.tar" >&4 &
uploader=$!
status=0
wait "$active" || status=$?
active=''
wait "$reader" || :
reader=''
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
