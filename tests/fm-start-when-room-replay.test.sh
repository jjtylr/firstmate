#!/usr/bin/env bash
# End-to-end replay of starting released builds once when the Mac has room
# (docs/configuration.md "Reserved builds", "Lane capacity", "Start queue",
# "Review turns"): one local build and two reserved builds go through Release,
# a capacity refusal, a restart of both homes' watchers, one opening while a
# review waits, and recovery, all at once, with no model turn and a stand-in
# local retry script running beside the queue.
#
# Two disposable homes: a root home (the building home, also the local
# build's own home, holding the lane admission lock, the room sample and the
# review-turn switch) and a local second mate (the tracking home of the two
# reserved specs, and the home of the waiting review). Everything runs through
# the real bin/fm-watch.sh, bin/fm-spawn.sh, bin/fm-moves.sh,
# bin/fm-capacity.sh, bin/fm-start-queue.sh and Bridge notes; GitHub, the
# terminal, the worktree pool and the host probes are stand-ins, and no worker
# runs. Each watcher is re-armed whenever it stops for a notification, as
# firstmate's supervision does, and the notifications are kept for the
# assertions. A start is counted by the terminal's new-window calls.
#
# The second case runs the version before this change (the branch's merge base
# with main) against the records the replay wrote, and mixes the two versions
# across the two homes.
#
# Expected time: about four minutes, most of it waiting on the watchers'
# 30-second publish cadence.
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
SPEC_1=acme/widgets#11
SPEC_2=acme/widgets#12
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
  mkdir -p "$1/state" "$1/config" "$1/data" "$1/projects" "$1/bin"
  # The home's installed version is this one (a home's checkout carries its bin/).
  ln -s "$ROOT/bin/fm-moves.sh" "$1/bin/fm-moves.sh"
  touch "$1/state/.last-watcher-beat" "$1/config/quiet-empty-recovery"
  printf 'codex\n' > "$1/config/crew-harness"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
  fm_test_tasks_toml "$1/.tasks.toml"
  printf '40\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$1/config/lane-capacity"
  cat > "$1/config/crew-dispatch.json" <<'JSON'
{"rules": [{"when": "big work", "use": [{"harness": "claude", "model": "claude-opus-5-5"}]}],
 "default": {"harness": "claude", "model": "claude-sonnet-5-5"}}
JSON
}

add_task() {  # <home> <id> <spec or empty> [review-of]
  write_brief "$@"
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
  git -C "$C/project" worktree add --quiet -b "wt-$2" "$C/wt-$2"
  printf '%s\n' "$C/wt-$2" > "$C/panes/$2"
}

# The issue of spec <n>, open, with <labels> and <body>.
issue() {  # <n> <labels-json> [body]
  jq -cn --argjson l "$2" --arg b "${3:-The spec body of $1.}" \
    '{state: "open", title: "Widgets", labels: ($l | map({name: .})), body: $b}' > "$C/issue-$1.json"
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
  # GitHub: `gh api repos/<o>/<r>/issues/<n>` prints that spec's issue, and
  # the Release read (`gh api graphql ... -F number=<n>`) the same issue in
  # GraphQL's shape, its build label added before any edit.
  cat > "$C/gh" <<'SH'
#!/usr/bin/env bash
if [ "${2:-}" = graphql ]; then
  for a in "$@"; do case "$a" in number=*) n=${a#number=} ;; esac; done
  jq '{data: {repository: {issue: {state: (.state | ascii_upcase), body, lastEditedAt: (.edited_at // null),
  labels: {nodes: .labels}, timelineItems: {nodes: (if (.labels | map(.name) | index("build")) then
  [{createdAt: (.labeled_at // "2026-12-23T00:00:00Z"), label: {name: "build"}}] else [] end)}}}}}' "$FM_FAKE_CASE/issue-$n.json"
else
  cat "$FM_FAKE_CASE/issue-${2##*/}.json"
fi
SH
  # Host probes: load 1, 60%% memory free, 8 cores, plenty of disk, and a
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

moves() {  # <home> <fm-moves args...>
  local home=$1
  shift
  in_case "$home" "$ROOT/bin/fm-moves.sh" "$@"
}

# A hand dispatch, tried again while another spawn holds the project's lock
# (the queue may be running one), as firstmate would.
spawn() {  # <home> <id>: prints the output, then rc=<n>
  local out rc i=0
  while :; do
    rc=0
    out=$(in_case "$1" "$ROOT/bin/fm-spawn.sh" "$2" "$C/project" --mode no-mistakes --yolo off --harness codex \
      --dispatch-override replay 2>&1) || rc=$?
    case "$out" in *"refusing to race it"*) [ "$i" -lt 30 ] && { i=$((i + 1)); sleep 1; continue; } ;; esac
    break
  done
  printf '%s\nrc=%s\n' "$out" "$rc"
}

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
entry() { sed -n "s/^$3=//p" "$1/state/start-queue/$2.entry" 2>/dev/null | head -n 1; }
done_entry() { sed -n "s/^$3=//p" "$1/state/start-queue/done/$2.entry" 2>/dev/null | head -n 1; }
res() { jq -r --arg s "$2" ".reservations[\$s]$3" "$1/state/moves.json"; }
epoch_of() { date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || date -u -d "$1" +%s; }
wait_for() {  # <tenths> <command...>: until the command succeeds
  local n=$1 i=0
  shift
  while [ "$i" -lt "$n" ]; do "$@" && return 0; sleep 0.1; i=$((i + 1)); done
  return 1
}
# The case's live records, for a failure's output.
dump() {
  local f
  for f in "$R"/state/start-queue/*.entry "$T"/state/start-queue/*.entry "$R"/state/start-queue/done/*.entry \
    "$R"/state/review-turns/turn "$R"/state/review-turns/waits/* "$C/root/state/.cpu-idle"; do
    [ -f "$f" ] || continue
    echo "== ${f#"$C"/}"; grep -v '^argv=' "$f"
  done
  echo "== records"; for f in "$R"/state/*.meta "$T"/state/*.meta; do [ -f "$f" ] && echo "${f##*/}"; done
  echo "== starts"; cat "$C/starts.log"
  echo "== samples"; tail -n 5 "$C/top.runs"; cat "$C/idle"
  echo "== retry"; tail -n 6 "$C/retry.log" 2>/dev/null
  echo "== wakes"; tail -n 12 "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null
}

# A stand-in local retry script, as homes ran before the queue: it dispatches
# all three builds again every two seconds.
start_retry() {
  rm -f "$C/stop-retry"
  (
    while [ ! -e "$C/stop-retry" ] && kill -0 "$TEST_PID" 2>/dev/null; do
      for task in lb b1 b2; do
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
  # The project's origin is the repository the reservations name.
  fm_git_add_origin "$C/project" "$C/acme/tool.git" >/dev/null
  git -C "$C/project" remote set-url origin https://github.com/acme/tool.git
  git -C "$C/project" config "url.file://$C/acme/tool.git.insteadOf" https://github.com/acme/tool.git
  make_home "$R"
  make_home "$T"
  printf 'on\n' > "$R/config/review-turns"
  printf -- '- mate - Tracks widgets. (home: %s; scope: Widgets; projects: project; added 2026-12-01)\n' "$T" > "$R/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$R" > "$T/.fm-secondmate-parent"
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[]}\n' > "$T/state/holds.json"
  # The local build, the two reserved builds, and a review of finished work.
  add_task "$R" lb "$SPEC_L"
  add_task "$R" b1 "$SPEC_1"
  add_task "$R" b2 "$SPEC_2"
  add_task "$T" rv '' "$PR_D"
  printf 'kind=ship\npr=%s\n' "$PR_D" > "$T/state/rd.meta"
  printf '{"event":"dispatch.outcome","task":"rd","pr":"%s"}\n' "$PR_D" >> "$T/data/dispatch-record.jsonl"
  issue 10 '["spec"]'
  issue 11 '["spec"]'
  issue 12 '["spec"]'
  printf '10.0\n' > "$C/idle"
}

# --- the replay -------------------------------------------------------------

test_the_whole_path_starts_each_valid_build_once() {
  local t_rel out task n tries samples at_room first_start i
  setup
  proof "# replay of $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # Before Release: the reservations and the choices, the way firstmate and the
  # Bridge make them; the local build's choice is its own home's. The workers
  # here are codex, so the choice carried is the review level (an account
  # choice needs a Claude start: tests/fm-move-forward.test.sh covers it).
  for pair in "$SPEC_1 b1" "$SPEC_2 b2"; do
    set -- "${pair% *}" "${pair#* }"
    moves "$T" reserve "$1" --builder "$R" --task "$2" --repo acme/tool >/dev/null || fail "reserve $1 failed"
    moves "$R" accept "$1" --tracker "$T" --task "$2" --repo acme/tool >/dev/null || fail "accept $1 failed"
    FM_MOVES_NO_AUTO_FORWARD=1 moves "$T" record "mv-l-$2" level "$1" --value standard >/dev/null || fail "level $1"
  done
  moves "$R" record mv-l-lb level "$SPEC_L" --value standard >/dev/null || fail "level of the local build"
  supervise "$R" root
  supervise "$T" mate
  wait_for 300 test -s "$R/state/.cpu-idle" || fail "the watchers took no room sample"
  # Release: the three specs get their build label at once; nobody copies a choice.
  t_rel=$(date +%s)
  issue 10 '["spec","build"]'
  issue 11 '["spec","build"]'
  issue 12 '["spec","build"]'
  wait_for 600 sh -c "[ \"\$(jq -r '[.reservations[] | select(.state == \"delivered\")] | length' '$T/state/moves.json')\" = 2 ]" \
    || fail "the release choices were not delivered and acknowledged: $(jq -c .reservations "$T/state/moves.json")"
  for s in "$SPEC_1" "$SPEC_2"; do
    n=$(( $(epoch_of "$(res "$T" "$s" .receipt_at)") - t_rel ))
    proof "# release to receipt, $s: ${n} s (forward reads each issue at most every 20 s)"
  done
  # Firstmate dispatches all three; the Mac is full, so each is refused once
  # and kept in the start queue. The review waits in the mate.
  for task in lb b1 b2; do
    out=$(spawn "$R" "$task")
    assert_contains "$out" "rc=75" "a full Mac refuses $task"
    assert_equals full "$(entry "$R" "$task" reason_kind)" "$task waits on room"
  done
  out=$(spawn "$T" rv)
  assert_contains "$out" "rc=75" "a full Mac refuses the review"
  assert_equals full "$(entry "$T" rv reason_kind)" "the review waits on room"
  compgen -G "$R/state/review-turns/waits/*--rv" >/dev/null || fail "the review's wait for a turn was not recorded"
  # A personal Hold on one reserved build reaches its tracking home.
  bridge_note "$T" 31 "hold $SPEC_2"
  # Restart: both watchers stop and come back; the queue and receipts survive.
  unsupervise "$R" root
  unsupervise "$T" mate
  # A try the queue had under way when its watcher stopped finishes on its own.
  wait_for 600 sh -c "! grep -qx 'state=starting' '$R/state/start-queue/'*.entry '$T/state/start-queue/'*.entry" \
    || fail "a try under way at the restart did not settle"
  for task in lb b1 b2; do assert_equals queued "$(entry "$R" "$task" state)" "$task survives the restart"; done
  assert_equals queued "$(entry "$T" rv state)" "the review survives the restart"
  assert_equals 2 "$(jq '.receipts | length' "$R/state/moves.json")" "the receipts survive the restart"
  supervise "$R" root
  supervise "$T" mate
  # No busy loop while the Mac is full: the queue tries an entry at most once
  # per sample (the retry script below adds its own tries, so this is
  # measured before it starts).
  sleep 20
  samples=$(wc -l < "$C/top.runs" | tr -d ' ')
  for task in lb b1; do
    tries=$(entry "$R" "$task" tries)
    [ "$tries" -le $((samples + 1)) ] || fail "$task was tried $tries times over $samples samples while the Mac was full: a busy loop"
  done
  proof "# while full: $samples samples taken, the queue tried lb $(entry "$R" lb tries) and b1 $(entry "$R" b1 tries) times (each counts its one dispatch), the held b2 $(entry "$R" b2 tries)"
  # A stand-in local retry script keeps dispatching all three beside the queue.
  start_retry
  sleep 10
  assert_equals 0 "$(wc -l < "$C/starts.log" 2>/dev/null | tr -d ' ' || echo 0)" "nothing starts on a full Mac"
  # The retry script is retired before the opening: its spawns hold the
  # project's worktree-pool lock, and a review refused inside its turn loses
  # the turn.
  stop_retry
  # One opening while the review waits: the review takes it.
  : > "$C/close-on-start"
  printf '80.0\n' > "$C/idle"
  wait_for 900 test -f "$T/state/rv.meta" || fail "the review did not take the opening: $(dump)"
  sleep 25
  for task in lb b1 b2; do
    assert_equals 0 "$(starts_of "$task")" "$task does not start in the review's opening"
  done
  # Recovery: room comes back for good. The retry script stays retired, so
  # only the queue can start the two builds.
  rm -f "$C/close-on-start"
  printf '80.0\n' > "$C/idle"
  wait_for 1200 test -f "$R/state/lb.meta" -a -f "$R/state/b1.meta" \
    || fail "the builds did not start on recovery: $(dump)"
  # A repeated receipt (b1's delivery again, as a crash or a second forward
  # would leave it) neither queues nor starts the build again.
  jq -cS --arg s "$SPEC_1" '.reservations[$s].record' "$T/state/moves.json" \
    > "$R/state/move-inbox/$(jq -r --arg s "$SPEC_1" '.reservations[$s].record.tracker_key' "$T/state/moves.json")--acme-widgets-11--$(jq -r --arg s "$SPEC_1" '.reservations[$s].seq' "$T/state/moves.json").json"
  wait_for 300 sh -c "! ls '$R/state/move-inbox/'*.json >/dev/null 2>&1" || fail "the repeated delivery was not taken"
  sleep 5
  assert_equals 1 "$(starts_of b1)" "a repeated receipt does not start b1 again"
  assert_absent "$R/state/start-queue/b1.entry" "nor queue it again"
  unsupervise "$R" root
  unsupervise "$T" mate
  wait_for 600 sh -c "! grep -qx 'state=starting' '$R/state/start-queue/'*.entry" \
    || fail "a try under way at the end did not settle"

  # One actual start per valid task, none after the Hold, no second copy.
  for task in lb b1 rv; do assert_equals 1 "$(starts_of "$task")" "$task starts exactly once"; done
  assert_equals 0 "$(starts_of b2)" "the held build never starts"
  assert_absent "$R/state/b2.meta" "and has no task record"
  assert_absent "$T/state/b1.meta" "the tracking home never starts a reserved build"
  assert_absent "$T/state/b2.meta" "of either spec"
  assert_equals queued "$(entry "$R" b2 state)" "the held build stays queued and visible"
  out=$(moves "$R" launch "$SPEC_2" claude claude-sonnet-5-5 '' --task b2 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=75" "its launch still waits"
  assert_contains "$out" "is held in its tracking home" "on the personal Hold"
  # The review went first, then the builds.
  first_start=$(head -n 1 "$C/starts.log")
  assert_equals fm-rv "${first_start%% *}" "the waiting review took the one opening"
  # The held build's queue entry waits on its long back-off, never a loop: its
  # tries are its dispatch, the retry script's spawns, and at most one queue
  # try per back-off.
  tries=$(entry "$R" b2 tries)
  n=$(grep -c '^b2 ' "$C/retry.log")
  [ "${tries:-0}" -le $((n + 4)) ] || fail "the held build was tried $tries times beside $n retry-script spawns: a busy loop"
  proof "# in all: $(wc -l < "$C/top.runs" | tr -d ' ') samples; tries lb $(done_entry "$R" lb tries), b1 $(done_entry "$R" b1 tries), held b2 $tries, of which the retry script ran $n spawns of each task"
  # Timings, each from its own record.
  for task in lb b1; do
    proof "# $task: blocked on a full Mac $(done_entry "$R" "$task" blocked_full_s) s, on an unknown reading $(done_entry "$R" "$task" blocked_unknown_s) s, on anything else $(done_entry "$R" "$task" blocked_other_s) s"
  done
  # Each build was started by the queue (its entry kept as started), within
  # 30 s of the fresh sample its own start judged under the lock, and its
  # time truly blocked runs from its first full verdict to that sample.
  for task in lb b1; do
    assert_equals started "$(done_entry "$R" "$task" state)" "$task was started by the queue"
    at_room=$(done_entry "$R" "$task" room_seen_at)
    first_full=$(done_entry "$R" "$task" first_full_at)
    n=$(sed -n "s/^fm-$task //p" "$C/starts.log")
    [ -n "$at_room" ] && [ -n "$n" ] || fail "$task has no sample or start time to measure: $(dump)"
    [ -n "$first_full" ] || fail "$task has no first full verdict recorded"
    proof "# $task: truly blocked for room $((at_room - first_full)) s (first full verdict to the fresh sample its start judged); fresh room to start $((n - at_room)) s"
    [ $((n - at_room)) -le 30 ] || fail "$task started $((n - at_room)) s after the fresh sample, more than 30 s"
  done
  [ "$(done_entry "$R" lb room_seen_at)" != "" ] && [ "$(done_entry "$R" b1 room_seen_at)" != "" ] \
    || fail "a build has no sample of its own"
  assert_not_contains "$(cat "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null)" "queued-start lb failed" "no false failure"
  assert_not_contains "$(cat "$C/wakes-root.log" "$C/wakes-mate.log" 2>/dev/null)" "queued-start b1 failed" "no false failure"
  pass "one local and two reserved builds start once each through release, refusal, restart, a review's opening and recovery"
}

# --- the version before, mixed versions and rollback -------------------------

test_the_version_before_reads_the_records_and_versions_mix() {
  local base old out before
  [ -f "$R/state/moves.json" ] || fail "the replay left no records to read"
  old="$TMP_ROOT/old"
  mkdir -p "$old"
  # FM_REPLAY_OLD_BIN names an unpacked bin/ of the version before, for a copy
  # of the tree that carries no Git history.
  if [ -n "${FM_REPLAY_OLD_BIN:-}" ]; then
    cp -R "$FM_REPLAY_OLD_BIN" "$old/bin" || fail "could not copy the version before"
  else
    base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null || git -C "$ROOT" merge-base HEAD main 2>/dev/null) \
      || { pass "the version before cannot be found in this clone, so the mixed-version check did not run"; return 0; }
    git -C "$ROOT" archive "$base" bin | tar -x -C "$old" || fail "could not unpack the version before"
  fi
  # Rollback: the version before reads every record this version wrote.
  for h in "$R" "$T"; do
    in_case "$h" "$old/bin/fm-moves.sh" list >/dev/null || fail "the version before cannot read $h's moves"
    in_case "$h" "$old/bin/fm-moves.sh" touch || fail "the version before cannot rewrite $h's moves"
  done
  jq -e '.reservations | length == 2' "$T/state/moves.json" >/dev/null || fail "the rewrite lost the reservations"
  jq -e '(.accepts | length == 2) and (.receipts | length == 2)' "$R/state/moves.json" >/dev/null \
    || fail "the rewrite lost the acceptances or receipts"
  # Review round 1, finding 5: the version before cannot start a reserved
  # build in either home, nor take a new model or account move for it, while
  # the reservation is live; this version ignores the interlock it reads.
  out=$(in_case "$T" "$old/bin/fm-moves.sh" launch "$SPEC_1" claude claude-sonnet-5-5 '' 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "the version before refuses to build a reserved spec in its tracking home, Resume or not"
  out=$(in_case "$R" "$old/bin/fm-moves.sh" launch "$SPEC_1" claude claude-sonnet-5-5 '' 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "the version before refuses to hand-start a reserved spec in its building home"
  out=$(in_case "$R" "$old/bin/fm-moves.sh" launch "$SPEC_1" codex gpt-5.5 '' 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "on any harness"
  assert_contains "$(in_case "$T" "$old/bin/fm-moves.sh" record mv-old-a account "$SPEC_1" --value claude-account-2 2>&1)" "refused" \
    "the version before refuses a new account move for a reserved spec"
  assert_contains "$(in_case "$T" "$old/bin/fm-moves.sh" record mv-old-m model "$SPEC_1" --value claude-opus-5-5 2>&1)" "refused" \
    "and a new model move"
  write_brief "$R" b9 "$SPEC_1"
  tasks-axi add b9 "item for b9" --kind ship --file "$R/data/backlog.md" >/dev/null
  out=$(in_case "$R" "$old/bin/fm-spawn.sh" b9 "$C/project" --mode no-mistakes --yolo off --harness claude \
    --dispatch-override replay 2>&1; echo "rc=$?")
  assert_contains "$out" "moves for $SPEC_1 cannot apply" "the version before's spawn is stopped by the interlock, not by anything else"
  assert_contains "$out" "rc=1" "the version before's own spawn of a reserved spec refuses"
  assert_absent "$R/state/b9.meta" "and starts nothing"
  printf 'idle=30.5 secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$(date +%s)" > "$R/state/.cpu-idle"
  in_case "$R" "$old/bin/fm-capacity.sh" --spawn-gate >/dev/null 2>&1 || fail "the version before refuses room on the new sample line"
  in_case "$R" "$ROOT/bin/fm-capacity.sh" --spawn-gate >/dev/null 2>&1 || fail "this version refuses the same sample"
  printf 'idle=20.5 secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$(date +%s)" > "$R/state/.cpu-idle"
  out=$(in_case "$R" "$old/bin/fm-capacity.sh" --spawn-gate 2>&1) && fail "the version before admits on a busy new sample line"
  assert_contains "$out" "20.5" "the version before judges the new line's processor reading"
  in_case "$R" "$old/bin/fm-capacity.sh" --json >/dev/null 2>&1 || fail "the version before cannot publish beside the new document"
  [ ! -e "$R/state/lane-capacity.json" ] || jq -e '.room' "$R/state/lane-capacity.json" >/dev/null \
    || jq -e '.schema' "$R/state/lane-capacity.json" >/dev/null || fail "the published document is unreadable"
  # The version before's watcher runs with queue entries present and starts nothing.
  before=$(wc -l < "$C/starts.log" | tr -d ' ')
  fm_test_track_watcher_state "$R/state"
  in_case "$R" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$old/bin/fm-watch.sh" >/dev/null 2>&1 &
  sleep 5
  in_case "$R" "$old/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  assert_equals "$before" "$(wc -l < "$C/starts.log" | tr -d ' ')" "the version before's watcher starts nothing from the queue"
  assert_equals queued "$(entry "$R" b2 state)" "and leaves the queue entry as it was"
  # Roll forward: this version still reads what the version before rewrote.
  assert_contains "$(moves "$R" launch "$SPEC_1" claude claude-sonnet-5-5 '' --task b1 2>&1; echo "rc=$?")" "rc=0" \
    "this version launches from the records the version before rewrote"
  # Mixed versions: a new tracking home with an old building home is never
  # assumed delivered, and a new building home with an old tracking home
  # never launches.
  moves "$T" reserve acme/widgets#13 --builder "$R" --task b3 --repo acme/tool >/dev/null || fail "reserve #13 failed"
  issue 13 '["spec","build"]'
  FM_MOVES_NO_AUTO_FORWARD=1 moves "$T" record mv-l-b3 level acme/widgets#13 --value standard >/dev/null
  FM_MOVES_FORWARD_READ_SECS=0 moves "$T" forward || fail "forward failed"
  in_case "$R" "$old/bin/fm-moves.sh" receive >/dev/null 2>&1 && fail "the version before has no receive command"
  sleep 2
  FM_MOVES_FORWARD_READ_SECS=0 FM_MOVES_FORWARD_ACK_SECS=1 moves "$T" forward || fail "forward failed"
  assert_equals not-received "$(res "$T" acme/widgets#13 .state)" "a building home of the version before is never assumed to have the choices"
  write_brief "$R" b4 acme/widgets#14
  moves "$R" accept acme/widgets#14 --tracker "$T" --task b4 --repo acme/tool >/dev/null || fail "accept #14 failed"
  out=$(moves "$R" launch acme/widgets#14 claude claude-sonnet-5-5 '' --task b4 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=75" "a tracking home of the version before sends nothing, so the build waits"
  assert_contains "$out" "no receipt" "and says what it waits for"
  # Retiring the reservation (on this version) releases the interlock, so a
  # rollback after it builds the spec in the ordinary way.
  moves "$R" unaccept "$SPEC_1" >/dev/null || fail "unaccept failed"
  moves "$T" unreserve "$SPEC_1" >/dev/null || fail "unreserve failed"
  out=$(in_case "$R" "$old/bin/fm-moves.sh" launch "$SPEC_1" claude claude-sonnet-5-5 '' 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=0" "once the reservation is retired the version before launches the spec as before: $out"
  pass "the version before reads, rewrites and runs beside every new record, refuses every reserved build while its reservation is live, and mixed versions never start a build unproven"
}

fm_test_run \
  test_the_whole_path_starts_each_valid_build_once \
  test_the_version_before_reads_the_records_and_versions_mix
