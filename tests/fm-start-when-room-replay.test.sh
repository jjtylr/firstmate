#!/usr/bin/env bash
# End-to-end replay of starting prepared builds once when the Mac has room
# (docs/configuration.md "Lane capacity", "Start queue", "Review turns"): local
# builds go through a capacity refusal, a restart of the watchers, one opening
# while a review waits, and recovery, with no model turn and a stand-in local
# retry script running beside the queue for a while.
#
# Two disposable homes: a root home (holding the builds, the lane admission
# lock, the room sample and the review-turn switch) and a local second mate
# (holding a waiting review). Everything runs through the real
# bin/fm-watch.sh, bin/fm-spawn.sh, bin/fm-capacity.sh, bin/fm-start-queue.sh
# and a real Bridge Hold note; GitHub, the terminal, the worktree pool and the
# host probes are stand-ins, and no worker runs. Each watcher is re-armed
# whenever it stops for a notification, as firstmate's supervision does, and
# the notifications are kept for the assertions. A start is counted by the
# terminal's new-window calls.
#
# The second case runs the version before this change (the branch's merge
# base with main, or FM_REPLAY_OLD_BIN, an unpacked bin/ of it) against the
# records the replay wrote, then rolls forward.
#
# FM_REPLAY_PROOF names a file the measures are appended to.
# Expected time: about four minutes, most of it waiting on the watchers.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
unset TASKS_AXI_BACKEND || :

TMP_ROOT=$(fm_test_tmproot fm-start-when-room-replay)
C="$TMP_ROOT/replay"
R="$C/root"
T="$C/mate"
SPEC_L=acme/widgets#10
SPEC_2=acme/widgets#11
SPEC_H=acme/widgets#12
PR_D=https://example.invalid/acme/tool/pull/7
REPLAY_PROOF=${FM_REPLAY_PROOF:-}

TEST_PID=$$
# Stop every loop this suite started, then the shared cleanup.
stop_loops() {
  local h
  : > "$C/stop-root" 2>/dev/null; : > "$C/stop-mate" 2>/dev/null; : > "$C/stop-retry" 2>/dev/null
  for h in "$R" "$T"; do
    [ -d "$h/state" ] && FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1
  done
  wait 2>/dev/null
  return 0
}
trap 'stop_loops; fm_test_cleanup' EXIT

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id> <spec or empty> [review-of]
  mkdir -p "$1/data/$2"
  {
    printf "# Task\n## Captain's intent\nBuild %s.\n\n## Firstmate spec\n" "$2"
    [ -z "$3" ] || printf 'Spec: %s\n' "$3"
    [ -z "${4:-}" ] || printf 'Review of: %s\n' "$4"
    printf 'Start it when there is room.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n'
  } > "$1/data/$2/brief.md"
  printf '{"task":"%s","status":"off"}\n' "$2" > "$1/data/$2/dispatch-resolution.json"
}

make_home() {  # <home>
  mkdir -p "$1/state" "$1/config" "$1/data" "$1/projects"
  touch "$1/state/.last-watcher-beat" "$1/config/quiet-empty-recovery"
  printf 'codex\n' > "$1/config/crew-harness"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
  fm_test_tasks_toml "$1/.tasks.toml"
  printf '40\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$1/config/lane-capacity"
}

add_task() {  # <home> <id> <spec or empty> [review-of]
  write_brief "$@"
  # The item names its spec, as a released item does, so a Bridge Hold finds it.
  tasks-axi add "$2" "item for $2" --kind ship ${3:+--body "Spec $3"} --file "$1/data/backlog.md" >/dev/null
  git -C "$C/project" worktree add --quiet -b "wt-$2" "$C/wt-$2"
  printf '%s\n' "$C/wt-$2" > "$C/panes/$2"
}

# The issue of spec <n>, open, released (its build label on).
issue() {  # <n>
  jq -cn --arg b "The spec body of $1." \
    '{state: "open", title: "Widgets", labels: [{name: "spec"}, {name: "build"}], body: $b}' > "$C/issue-$1.json"
}

make_fakes() {
  FAKEBIN=$(fm_fakebin "$C")
  : > "$C/calls.log"
  : > "$C/starts.log"
  mkdir -p "$C/panes"
  # The terminal: a window's pane path is its own task's worktree, so starts
  # running at once cannot cross. While <case>/close-on-start exists, every
  # start takes the opening: it leaves a fresh full sample behind, as the next
  # real sample would show.
  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
target=
previous=
for arg in "$@"; do [ "$previous" = -t ] && target=$arg; previous=$arg; done
case "$*" in
  *"#{pane_current_path}"*) cat "$FM_FAKE_CASE/panes/${target##*:fm-}" 2>/dev/null; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=; previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    printf '%s\n' "$name" >> "$window_file"
    printf '%s %s\n' "$name" "$(date +%s)" >> "$FM_FAKE_CASE/starts.log"
    if [ -e "$FM_FAKE_CASE/close-on-start" ]; then
      printf '10.0\n' > "$FM_FAKE_CASE/idle"
      printf 'idle=10.0 secs=1 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$(date +%s)" \
        > "$FM_FAKE_CASE/root/state/.cpu-idle.tmp" && mv -f "$FM_FAKE_CASE/root/state/.cpu-idle.tmp" "$FM_FAKE_CASE/root/state/.cpu-idle"
    fi
    ;;
esac
exit 0
SH
  cat > "$FAKEBIN/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
SH
  # GitHub: `gh api repos/<o>/<r>/issues/<n>` prints that spec's issue.
  cat > "$C/gh" <<'SH'
#!/usr/bin/env bash
cat "$FM_FAKE_CASE/issue-${2##*/}.json"
SH
  # Host probes: load 1, 60% memory free, 8 cores, plenty of disk, and a
  # processor window that prints the idle share in <case>/idle and counts runs.
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$FAKEBIN/uname"
  cat > "$FAKEBIN/sysctl" <<'SH'
#!/usr/bin/env bash
case "$2" in
  vm.loadavg) echo "{ 1.00 1.00 1.00 }" ;;
  kern.memorystatus_level) echo 60 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/getconf"
  printf '#!/usr/bin/env bash\necho "Filesystem 1024-blocks Used Available Capacity Mounted"\necho "/dev/fake 999999999 1 99999999 1%% /"\n' > "$FAKEBIN/df"
  cat > "$FAKEBIN/top" <<'SH'
#!/usr/bin/env bash
echo "run $(date +%s)" >> "$FM_FAKE_CASE/top.runs"
printf 'CPU usage: 1.0%% user, 1.0%% sys, 98.0%% idle\n'
printf 'CPU usage: 10.0%% user, 5.0%% sys, %s%% idle\n' "$(cat "$FM_FAKE_CASE/idle")"
SH
  chmod +x "$FAKEBIN"/* "$C/gh"
  fm_fake_exit0 "$FAKEBIN" gh-axi no-mistakes codex
}

# Every command of the case runs in this environment, the watchers included,
# so the queue's own spawns see the same stand-ins.
in_case() {  # <home> <command...>
  local home=$1
  shift
  FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_CALL_LOG="$C/calls.log" FM_FAKE_CASE="$C" \
    FM_SPEC_SNAPSHOT_GH="$C/gh" FM_CPU_IDLE_SAMPLE_SECS=1 FM_START_QUEUE_BACKOFF=5 \
    FM_REVIEW_TURN_TIMER=0 PATH="$FAKEBIN:$PATH" "$@"
}

# A hand dispatch, tried again while another spawn holds a lock it will not
# race (the queue may be running one), as firstmate would.
spawn_with() {  # <spawn script> <home> <id>: prints the output, then rc=<n>
  local out rc i=0
  while :; do
    rc=0
    out=$(in_case "$2" "$1" "$3" "$C/project" --mode no-mistakes --yolo off --harness codex \
      --dispatch-override replay 2>&1) || rc=$?
    case "$out" in *"refusing to race it"*|*"rather than racing it"*) [ "$i" -lt 30 ] && { i=$((i + 1)); sleep 1; continue; } ;; esac
    break
  done
  printf '%s\nrc=%s\n' "$out" "$rc"
}
spawn() { spawn_with "$ROOT/bin/fm-spawn.sh" "$@"; }

# A Bridge note delivered to <home> as the Bridge does.
bridge_note() {  # <home> <message-id> <text>
  local json
  json=$(jq -cn --arg b "$3" --arg id "$2" '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: "bridge", body: $b}')
  in_case "$1" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$2" "$json" >/dev/null 2>&1 \
    || fail "the Bridge note '$3' was not handled"
}

# Keep <home>'s real watcher running: it stops on every notification, by
# design, and is re-armed after its notifications are kept and handled.
supervise() {  # <home> <name>
  local home=$1 name=$2
  fm_test_track_watcher_state "$home/state"
  (
    while [ ! -e "$C/stop-$name" ] && kill -0 "$TEST_PID" 2>/dev/null; do
      in_case "$home" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1
      if [ -s "$home/state/.wake-queue" ]; then
        cat "$home/state/.wake-queue" >> "$C/wakes-$name.log"
        : > "$home/state/.wake-queue"
      fi
      sleep 0.3
    done
  ) &
  printf '%s\n' "$!" > "$C/supervisor-$name.pid"
}

unsupervise() {  # <home> <name>
  local pid
  : > "$C/stop-$2"
  in_case "$1" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  pid=$(cat "$C/supervisor-$2.pid" 2>/dev/null)
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  rm -f "$C/stop-$2"
}

starts_of() { grep -c "^fm-$1 " "$C/starts.log" 2>/dev/null || true; }
all_starts() { grep -c . "$C/starts.log" 2>/dev/null || true; }
entry() { sed -n "s/^$3=//p" "$1/state/start-queue/$2.entry" 2>/dev/null | head -n 1; }
done_entry() { sed -n "s/^$3=//p" "$1/state/start-queue/done/$2.entry" 2>/dev/null | head -n 1; }
wait_for() {  # <tenths> <command...>: until the command succeeds
  local n=$1 i=0
  shift
  while [ "$i" -lt "$n" ]; do "$@" && return 0; sleep 0.1; i=$((i + 1)); done
  return 1
}
# The case's live records, every entry's error= among them, for a failure's
# output: an assertion that fails prints them before the scratch is removed.
dump() {
  local f
  for f in "$R"/state/start-queue/*.entry "$T"/state/start-queue/*.entry "$R"/state/start-queue/done/*.entry \
    "$T"/state/start-queue/done/*.entry "$R"/state/review-turns/turn "$R"/state/review-turns/waits/* "$R/state/.cpu-idle"; do
    [ -f "$f" ] || continue
    echo "== ${f#"$C"/}"; grep -v '^argv=' "$f"
  done
  echo "== records"; for f in "$R"/state/*.meta "$T"/state/*.meta; do [ -f "$f" ] && echo "${f##*/}"; done
  echo "== starts"; cat "$C/starts.log"
  echo "== samples"; tail -n 5 "$C/top.runs" 2>/dev/null; cat "$C/idle"
  echo "== retry"; tail -n 6 "$C/retry.log" 2>/dev/null
  echo "== wakes"; tail -n 12 "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null
}
# An assertion on an entry's field that dumps every record when it fails.
expect_entry() {  # <expected> <home> <task> <key> <message>
  local got
  got=$(entry "$2" "$3" "$4")
  [ "$got" = "$1" ] || fail "$5: expected '$1', got '$got'; error=$(entry "$2" "$3" error)
$(dump)"
}

# A stand-in local retry script, as homes ran before the queue: it dispatches
# the three builds again every two seconds.
start_retry() {
  rm -f "$C/stop-retry"
  (
    while [ ! -e "$C/stop-retry" ] && kill -0 "$TEST_PID" 2>/dev/null; do
      for task in lb l2 hb; do
        in_case "$R" "$ROOT/bin/fm-spawn.sh" "$task" "$C/project" --mode no-mistakes --yolo off --harness codex \
          --dispatch-override replay >/dev/null 2>&1
        echo "$task $(date +%s)" >> "$C/retry.log"
      done
      sleep 2
    done
  ) &
  printf '%s\n' "$!" > "$C/retry.pid"
}
stop_retry() {
  : > "$C/stop-retry"
  wait "$(cat "$C/retry.pid")" 2>/dev/null || true
}

proof() { printf '%s\n' "$*"; [ -z "$REPLAY_PROOF" ] || printf '%s\n' "$*" >> "$REPLAY_PROOF"; }

setup() {
  mkdir -p "$C"
  make_fakes
  fm_git_init_commit "$C/project" >/dev/null
  # The project's origin is a forge repository, reached through a local copy.
  fm_git_add_origin "$C/project" "$C/acme/tool.git" >/dev/null
  git -C "$C/project" remote set-url origin https://github.com/acme/tool.git
  git -C "$C/project" config "url.file://$C/acme/tool.git.insteadOf" https://github.com/acme/tool.git
  make_home "$R"
  make_home "$T"
  printf 'on\n' > "$R/config/review-turns"
  printf -- '- mate - Reviews widgets. (home: %s; scope: Widgets; projects: project; added 2026-12-01)\n' "$T" > "$R/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$R" > "$T/.fm-secondmate-parent"
  # Three local builds in the root home, and a review of finished work in the mate.
  add_task "$R" lb "$SPEC_L"
  add_task "$R" l2 "$SPEC_2"
  add_task "$R" hb "$SPEC_H"
  add_task "$T" rv '' "$PR_D"
  printf 'kind=ship\npr=%s\n' "$PR_D" > "$T/state/rd.meta"
  printf '{"event":"dispatch.outcome","task":"rd","pr":"%s"}\n' "$PR_D" >> "$T/data/dispatch-record.jsonl"
  issue 10
  issue 11
  issue 12
  printf '10.0\n' > "$C/idle"
}

# --- the replay -------------------------------------------------------------

test_the_whole_path_starts_each_local_build_once() {
  local out task n tries samples at_room first_full first_start room_s
  setup
  proof "# replay of $(date -u +%Y-%m-%dT%H:%M:%SZ) at $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  supervise "$R" root
  supervise "$T" mate
  wait_for 300 test -s "$R/state/.cpu-idle" || fail "the watchers took no room sample"
  # Firstmate dispatches the three builds while the watchers run; the Mac is
  # full, so each is refused once and kept in the start queue. The review
  # waits in the mate.
  for task in lb l2 hb; do
    out=$(spawn "$R" "$task")
    assert_contains "$out" "rc=75" "a full Mac refuses $task"
    expect_entry full "$R" "$task" reason_kind "$task waits on room"
  done
  out=$(spawn "$T" rv)
  assert_contains "$out" "rc=75" "a full Mac refuses the review"
  expect_entry full "$T" rv reason_kind "the review waits on room"
  compgen -G "$R/state/review-turns/waits/*--rv" >/dev/null || fail "the review's wait for a turn was not recorded"
  # A personal Hold on one build, through a real Bridge Hold note.
  bridge_note "$R" 31 "hold $SPEC_H"
  # Restart: both watchers stop and come back; the queue survives.
  unsupervise "$R" root
  unsupervise "$T" mate
  # A try the queue had under way when its watcher stopped finishes on its own.
  wait_for 600 sh -c "! grep -qx 'state=starting' '$R/state/start-queue/'*.entry '$T/state/start-queue/'*.entry" \
    || fail "a try under way at the restart did not settle: $(dump)"
  for task in lb l2 hb; do expect_entry queued "$R" "$task" state "$task survives the restart"; done
  expect_entry queued "$T" rv state "the review survives the restart"
  supervise "$R" root
  supervise "$T" mate
  # No busy loop while the Mac is full: the queue tries an entry at most once
  # per sample (the retry script below adds its own tries, so this is
  # measured before it starts).
  sleep 20
  samples=$(wc -l < "$C/top.runs" | tr -d ' ')
  for task in lb l2; do
    tries=$(entry "$R" "$task" tries)
    [ "${tries:-0}" -le $((samples + 1)) ] || fail "$task was tried $tries times over $samples samples while the Mac was full: a busy loop"
  done
  proof "# while full: $samples samples taken, the queue tried lb $(entry "$R" lb tries) and l2 $(entry "$R" l2 tries) times (each counts its one dispatch), the held hb $(entry "$R" hb tries)"
  # A stand-in local retry script keeps dispatching all three beside the queue.
  start_retry
  sleep 10
  assert_equals 0 "$(all_starts)" "nothing starts on a full Mac"
  # The retry script is retired before the opening: its spawns hold the
  # project's worktree-pool lock, and a review refused inside its turn loses
  # the turn.
  stop_retry
  # One opening while the review waits: the review takes it.
  : > "$C/close-on-start"
  printf '80.0\n' > "$C/idle"
  wait_for 900 test -f "$T/state/rv.meta" || fail "the review did not take the opening: $(dump)"
  sleep 25
  for task in lb l2 hb; do
    assert_equals 0 "$(starts_of "$task")" "$task does not start in the review's opening"
  done
  # Recovery: room comes back for good. The retry script stays retired, so
  # only the queue can start the builds.
  rm -f "$C/close-on-start"
  printf '80.0\n' > "$C/idle"
  wait_for 1200 test -f "$R/state/lb.meta" -a -f "$R/state/l2.meta" \
    || fail "the builds did not start on recovery: $(dump)"
  # The same dispatch again after the start neither queues nor starts the build.
  out=$(spawn "$R" lb)
  assert_not_contains "$out" "rc=0" "a repeated dispatch of a started build does not start it"
  sleep 5
  assert_equals 1 "$(starts_of lb)" "a repeated dispatch does not start lb again"
  assert_absent "$R/state/start-queue/lb.entry" "nor queue it again"
  unsupervise "$R" root
  unsupervise "$T" mate
  wait_for 600 sh -c "! grep -qx 'state=starting' '$R/state/start-queue/'*.entry" \
    || fail "a try under way at the end did not settle"

  # One actual start per valid task, none after the Hold, no second copy.
  for task in lb l2 rv; do assert_equals 1 "$(starts_of "$task")" "$task starts exactly once"; done
  assert_equals 0 "$(starts_of hb)" "the held build never starts"
  assert_absent "$R/state/hb.meta" "and has no task record"
  expect_entry queued "$R" hb state "the held build stays queued and visible"
  expect_entry held "$R" hb skip "and says it is held"
  # The review went first, then the builds.
  first_start=$(head -n 1 "$C/starts.log")
  assert_equals fm-rv "${first_start%% *}" "the waiting review took the one opening"
  # The held build's entry waits, never a loop: its tries are its dispatch,
  # the retry script's spawns, and at most one queue try per back-off.
  tries=$(entry "$R" hb tries)
  n=$(grep -c '^hb ' "$C/retry.log")
  [ "${tries:-0}" -le $((n + 4)) ] || fail "the held build was tried $tries times beside $n retry-script spawns: a busy loop"
  proof "# in all: $(wc -l < "$C/top.runs" | tr -d ' ') samples; tries lb $(done_entry "$R" lb tries), l2 $(done_entry "$R" l2 tries), held hb $tries, of which the retry script ran $n spawns of each task"
  # Each build was started by the queue (its entry kept as started), within
  # 30 s of the fresh sample its own start judged under the lock. Its time
  # truly blocked for room counts only its waits on a full Mac, from each full
  # verdict until the reason changed and for the last until that sample; its
  # waits on an unknown reading and on locks, turns, the spec or anything else
  # are shown apart, and fresh room to start is measured on its own.
  for task in lb l2; do
    assert_equals started "$(done_entry "$R" "$task" state)" "$task was started by the queue"
    at_room=$(done_entry "$R" "$task" room_seen_at)
    first_full=$(done_entry "$R" "$task" first_full_at)
    room_s=$(done_entry "$R" "$task" blocked_full_s)
    n=$(sed -n "s/^fm-$task //p" "$C/starts.log")
    [ -n "$at_room" ] && [ -n "$n" ] && [ -n "$room_s" ] || fail "$task has no sample, start time or room wait to measure: $(dump)"
    [ -n "$first_full" ] || fail "$task has no first full verdict recorded"
    [ "$room_s" -le $((at_room - first_full)) ] \
      || fail "$task's room wait $room_s s is longer than its first full verdict to the sample its start judged ($((at_room - first_full)) s)"
    proof "# $task: truly blocked for room $room_s s (full-Mac waits only, the last ending at the fresh sample its start judged; first full verdict to that sample spans $((at_room - first_full)) s); shown apart: unknown reading $(done_entry "$R" "$task" blocked_unknown_s) s, lock, turn, spec and other waits $(done_entry "$R" "$task" blocked_other_s) s; fresh room to start $((n - at_room)) s"
    [ $((n - at_room)) -le 30 ] || fail "$task started $((n - at_room)) s after the fresh sample, more than 30 s"
  done
  assert_not_contains "$(cat "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null)" "queued-start lb failed" "no false failure"
  assert_not_contains "$(cat "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null)" "queued-start l2 failed" "no false failure"
  pass "local builds start once each through refusal, restart, a review's opening and recovery, and a held one never starts"
}

# --- the version before, mixed versions and rollback -------------------------

sample_line() {  # <idle>: a full sample line of this version, taken now
  printf 'idle=%s secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$1" "$(date +%s)" > "$R/state/.cpu-idle"
}

test_the_version_before_reads_the_records_and_versions_mix() {
  local base old out rc before sums i
  [ -d "$R/state/start-queue" ] || fail "the replay left no records to read"
  old="$TMP_ROOT/old"
  mkdir -p "$old"
  if [ -n "${FM_REPLAY_OLD_BIN:-}" ]; then
    cp -R "$FM_REPLAY_OLD_BIN" "$old/bin" || fail "could not copy the version before"
  else
    base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null || git -C "$ROOT" merge-base HEAD main 2>/dev/null) \
      || { pass "the version before cannot be found in this clone, so the mixed-version check did not run"; return 0; }
    git -C "$ROOT" archive "$base" bin | tar -x -C "$old" || fail "could not unpack the version before"
  fi
  [ ! -e "$old/bin/fm-start-queue.sh" ] || fail "the version before already has a start queue: wrong base"
  # A home's code is a checkout: the spawn's publishing check reads its history.
  if ! { git -C "$old" init -q && git -C "$old" add -A && git -C "$old" -c user.email=t@example.invalid -c user.name=t commit -qm old; }; then
    fail "could not make the version before a checkout"
  fi
  # Two more builds, queued by this version on a full Mac.
  add_task "$R" q1 ''
  add_task "$R" q2 ''
  sample_line 10.0
  for task in q1 q2; do
    out=$(spawn "$R" "$task")
    assert_contains "$out" "rc=75" "a full Mac refuses $task"
    expect_entry queued "$R" "$task" state "$task is queued"
  done
  # The version before judges the new sample line by its processor reading.
  sample_line 30.5
  in_case "$R" "$old/bin/fm-capacity.sh" --spawn-gate >/dev/null 2>&1 || fail "the version before refuses room on the new sample line"
  in_case "$R" "$ROOT/bin/fm-capacity.sh" --spawn-gate >/dev/null 2>&1 || fail "this version refuses the same sample"
  sample_line 20.5
  rc=0; out=$(in_case "$R" "$old/bin/fm-capacity.sh" --spawn-gate 2>&1) || rc=$?
  expect_code 75 "$rc" "the version before defers on a busy new sample line"
  assert_contains "$out" "20.5" "naming the new line's processor reading"
  # It publishes beside a document with the room member, and this version
  # publishes again after it.
  in_case "$R" env FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$ROOT/bin/fm-capacity.sh" --publish >/dev/null 2>&1
  jq -e '.room.decision' "$R/state/lane-capacity.json" >/dev/null || fail "this version published no room member"
  in_case "$R" env FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$old/bin/fm-capacity.sh" --publish >/dev/null 2>&1
  jq -e '.schema == "fm-lane-capacity.v1"' "$R/state/lane-capacity.json" >/dev/null || fail "the version before cannot publish over the new document"
  in_case "$R" env FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$ROOT/bin/fm-capacity.sh" --publish >/dev/null 2>&1
  jq -e '.room.decision' "$R/state/lane-capacity.json" >/dev/null || fail "this version cannot publish over the version before's document"
  # The version before's watcher runs beside queue entries and starts nothing,
  # leaving every entry as it was.
  sample_line 10.0
  before=$(all_starts)
  sums=$(cksum "$R"/state/start-queue/*.entry | awk '{print $1, $2}')
  fm_test_track_watcher_state "$R/state"
  in_case "$R" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$old/bin/fm-watch.sh" >/dev/null 2>&1 &
  sleep 5
  in_case "$R" "$old/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  wait 2>/dev/null
  assert_equals "$before" "$(all_starts)" "the version before's watcher starts nothing from the queue"
  assert_equals "$sums" "$(cksum "$R"/state/start-queue/*.entry | awk '{print $1, $2}')" "and leaves every entry as it was"
  # A root home on the version before writes the three-field line; this
  # version reads it as unknown and never admits, then judges again once its
  # own sampler has written a full line.
  rm -f "$R/state/.cpu-idle"
  printf '80.0\n' > "$C/idle"
  in_case "$R" "$old/bin/fm-capacity.sh" --sample-cpu
  assert_equals 'idle secs at' "$(tr ' ' '\n' < "$R/state/.cpu-idle" | cut -d= -f1 | paste -sd ' ' -)" "the version before writes its three fields"
  printf '10.0\n' > "$C/idle"
  rc=0; out=$(in_case "$R" "$ROOT/bin/fm-capacity.sh" --spawn-gate 2>&1) || rc=$?
  expect_code 75 "$rc" "this version never admits on the version before's line, though it says 80% idle"
  assert_contains "$out" "unknown: memory free missing" "it reads it as unknown"
  i=0
  while [ "$i" -lt 100 ] && ! grep -q 'mem_measure=' "$R/state/.cpu-idle"; do sleep 0.1; i=$((i + 1)); done
  rc=0; out=$(in_case "$R" "$ROOT/bin/fm-capacity.sh" --spawn-gate 2>&1) || rc=$?
  expect_code 75 "$rc" "on its own sampler's full line"
  assert_contains "$out" "cpu-idle: 10.0% of processors idle" "this version judges the full line it wrote (full)"
  # The version before's hand spawn of a queued task starts it once; this
  # version then settles the entry as started.
  sample_line 80.0
  out=$(spawn_with "$old/bin/fm-spawn.sh" "$R" q1)
  assert_contains "$out" "rc=0" "the version before starts a queued task by hand: $out"
  assert_equals 1 "$(starts_of q1)" "once"
  sleep 1; sample_line 80.0
  in_case "$R" "$ROOT/bin/fm-start-queue.sh" tick --wait
  assert_present "$R/state/start-queue/done/q1.entry" "this version settles that entry as started"
  assert_absent "$R/state/start-queue/q1.entry" "and keeps no entry for it"
  # Roll forward: this version starts the queued work the version before left,
  # once.
  i=0
  while [ "$i" -lt 5 ] && [ ! -f "$R/state/q2.meta" ]; do
    sleep 1; sample_line 80.0
    in_case "$R" "$ROOT/bin/fm-start-queue.sh" tick --wait
    i=$((i + 1))
  done
  assert_present "$R/state/q2.meta" "this version starts the work the version before left queued: $(dump)"
  sleep 1; sample_line 80.0
  in_case "$R" "$ROOT/bin/fm-start-queue.sh" tick --wait
  assert_equals 1 "$(starts_of q1)" "q1 started once in all"
  assert_equals 1 "$(starts_of q2)" "q2 started once in all"
  assert_equals 0 "$(starts_of hb)" "the held build still never starts"
  # A task record a queued spec build's start writes carries one more line,
  # spec_body_sha256=; the version before reads the record's other fields as
  # before.
  printf 'spec_body_sha256=%s\n' "$(printf 'body' | shasum -a 256 | awk '{print $1}')" >> "$R/state/q2.meta"
  # shellcheck disable=SC2016 # the library runs inside the quoted script
  out=$(bash -c '. "$1/bin/fm-backend.sh" >/dev/null 2>&1; printf "%s %s %s" "$(fm_meta_get "$2" harness)" "$(fm_meta_get "$2" kind)" "$(fm_meta_get "$2" endpoint_task_id)"' \
    _ "$old" "$R/state/q2.meta")
  assert_equals "codex ship q2" "$out" "the version before reads a task record with the new line"
  pass "the version before reads the new sample line, publishes beside the room member, leaves the queue alone, and this version takes over once"
}

fm_test_run \
  test_the_whole_path_starts_each_local_build_once \
  test_the_version_before_reads_the_records_and_versions_mix
