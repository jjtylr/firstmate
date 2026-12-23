#!/usr/bin/env bash
# Behavior tests for the start queue (bin/fm-start-queue.sh; docs/configuration.md
# "Start queue"): a fresh ship that bin/fm-spawn.sh defers for capacity keeps
# one restart-safe entry, and the home's watcher starts it once when there is
# fresh room, with no model turn, no busy loop and no second start.
#
# Every case drives the real bin/fm-spawn.sh and the real tick in a disposable
# home with a real project clone, a real markdown backlog, stand-in host
# probes, a stand-in terminal and worktree pool that log every call, and a
# room sample the test writes. A start is counted by the terminal's new-window
# calls, so a second start cannot hide.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
unset TASKS_AXI_BACKEND || :

TMP_ROOT=$(fm_test_tmproot fm-start-queue)
QUEUE="$ROOT/bin/fm-start-queue.sh"

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id> [spec]
  mkdir -p "$1/data/$2"
  {
    printf "# Task\n## Captain's intent\nBuild %s.\n\n## Firstmate spec\nStart it when there is room.\n" "$2"
    [ -z "${3:-}" ] || printf 'Spec: %s\n' "$3"
    printf '\n# Definition of done\nDelivery contract: mode=no-mistakes\n'
  } > "$1/data/$2/brief.md"
}

make_home() {  # <home>
  mkdir -p "$1/state" "$1/config" "$1/data" "$1/projects"
  touch "$1/state/.last-watcher-beat"
  printf 'codex\n' > "$1/config/crew-harness"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
  fm_test_tasks_toml "$1/.tasks.toml"
  # The agreed limits, with 40 lanes so only room decides.
  printf '40\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$1/config/lane-capacity"
}

add_task() {  # <home> <id> [spec]
  write_brief "$1" "$2" "${3:-}"
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

# make_case <name> <task...>: sets CASE_DIR, H (the home) and FAKEBIN.
make_case() {
  local name=$1 id
  shift
  CASE_DIR="$TMP_ROOT/$name"
  H="$CASE_DIR/home"
  mkdir -p "$CASE_DIR"
  FAKEBIN=$(fm_fakebin "$CASE_DIR")
  : > "$CASE_DIR/calls.log"
  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*) cat "$FM_FAKE_PANE_DIR/$(cat "$FM_FAKE_PANE_DIR/next" 2>/dev/null)" 2>/dev/null; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=; previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    printf '%s\n' "$name" >> "$window_file"
    ;;
esac
exit 0
SH
  cat > "$FAKEBIN/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  # Stand-in host probes: load 1, 60% memory free, 8 cores, plenty of disk.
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
  # A sampler started by the queue reads this processor idle share.
  printf '#!/usr/bin/env bash\necho run >> "%s/top.runs"\nprintf "CPU usage: 10.0%%%% user, 5.0%%%% sys, 80.0%%%% idle\\n"\n' "$CASE_DIR" > "$FAKEBIN/top"
  chmod +x "$FAKEBIN"/*
  fm_fake_exit0 "$FAKEBIN" gh gh-axi no-mistakes codex
  fm_git_init_commit "$CASE_DIR/project" >/dev/null
  fm_git_add_origin "$CASE_DIR/project" "$CASE_DIR/project.origin.git" >/dev/null
  mkdir -p "$CASE_DIR/panes"
  make_home "$H"
  for id in "$@"; do add_task "$H" "$id"; done
}

# The pane path the next launch of <id> lands in: a fresh worktree of its own.
pane_for() {  # <id>
  if [ ! -e "$CASE_DIR/panes/$1" ]; then
    git -C "$CASE_DIR/project" worktree add --quiet -b "wt-$1" "$CASE_DIR/wt-$1"
    printf '%s\n' "$CASE_DIR/wt-$1" > "$CASE_DIR/panes/$1"
  fi
  printf '%s\n' "$1" > "$CASE_DIR/panes/next"
}

# The environment every command of the case runs in.
in_case() {  # <home> <command...>
  local home=$1
  shift
  FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_CALL_LOG="$CASE_DIR/calls.log" FM_FAKE_PANE_DIR="$CASE_DIR/panes" \
    PATH="$FAKEBIN:$PATH" "$@"
}

spawn_task() {  # <home> <id>: prints the output, then rc=<n>
  local out rc=0
  pane_for "$2"
  out=$(in_case "$1" "$ROOT/bin/fm-spawn.sh" "$2" "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1) || rc=$?
  printf '%s\nrc=%s\n' "$out" "$rc"
}

tick() {  # <home> [<id> the next start lands in]
  [ -z "${2:-}" ] || pane_for "$2"
  in_case "$1" "$QUEUE" tick
}

# A room sample taken <age> seconds ago with processor idle <idle>.
sample() {  # <home> <idle> [age]
  printf 'idle=%s secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' \
    "$2" "$(( $(date +%s) - ${3:-0} ))" > "$1/state/.cpu-idle"
}

field() { sed -n "s/^$3=//p" "$1/state/start-queue/$2.entry" 2>/dev/null | head -n 1; }
done_field() { sed -n "s/^$3=//p" "$1/state/start-queue/done/$2.entry" 2>/dev/null | head -n 1; }
starts() { grep -c '^new-window' "$CASE_DIR/calls.log" 2>/dev/null || true; }
row_state() { tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -n 1; }
entries() { find "$1/state/start-queue" -maxdepth 1 -name '*.entry' 2>/dev/null | wc -l | tr -d ' '; }

# --- cases ------------------------------------------------------------------

test_a_full_mac_leaves_one_entry_and_tries_once_per_sample() {
  local out first
  make_case full w1
  sample "$H" 10
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "rc=75" "a full Mac defers the start"
  assert_absent "$H/state/w1.meta" "and starts nothing"
  assert_equals queued "$(field "$H" w1 state)" "one queue entry holds the approved work"
  assert_equals full "$(field "$H" w1 reason_kind)" "it waits on room"
  assert_contains "$(field "$H" w1 reason)" "cpu-idle: 10" "with the exact reason"
  first=$(field "$H" w1 first_refused_at)
  sleep 1
  spawn_task "$H" w1 >/dev/null
  assert_equals 1 "$(entries "$H")" "a second refusal keeps the one entry"
  assert_equals "$first" "$(field "$H" w1 first_refused_at)" "and its place in line"
  assert_equals 2 "$(field "$H" w1 tries)" "counting the try"
  tick "$H" w1
  tick "$H" w1
  assert_equals 2 "$(field "$H" w1 tries)" "with no new sample the queue tries nothing"
  sample "$H" 12
  sleep 1
  sample "$H" 12
  tick "$H" w1
  assert_equals 3 "$(field "$H" w1 tries)" "a new sample that is still full gets one try"
  assert_equals queued "$(field "$H" w1 state)" "and the entry waits on"
  tick "$H" w1
  tick "$H" w1
  assert_equals 3 "$(field "$H" w1 tries)" "and nothing more until the next sample: no busy loop"
  assert_equals 0 "$(starts)" "nothing was started"
  assert_equals queued "$(row_state "$H" w1)" "the backlog item stays queued"
  pass "a capacity refusal leaves one entry, and a full Mac costs one try per sample"
}

test_fresh_room_starts_it_once_within_30_seconds() {
  local i t0 t1
  make_case room w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  pane_for w1
  # A fresh home's first watcher would otherwise report its downtime and stop.
  touch "$H/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$H/state"
  in_case "$H" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
  sleep 3
  assert_absent "$H/state/w1.meta" "the watcher starts nothing on a full sample"
  sample "$H" 40
  t0=$(date +%s)
  i=0
  while [ "$i" -lt 400 ] && [ ! -f "$H/state/w1.meta" ]; do sleep 0.1; i=$((i + 1)); done
  t1=$(date +%s)
  # The spawn goes on past its task record; let the queue record its outcome.
  i=0
  while [ "$i" -lt 600 ] && [ ! -f "$H/state/start-queue/done/w1.entry" ]; do sleep 0.1; i=$((i + 1)); done
  in_case "$H" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  assert_present "$H/state/w1.meta" "fresh room starts the queued work with no model turn"
  [ $((t1 - t0)) -le 30 ] || fail "the start came $((t1 - t0)) s after the fresh sample, more than 30 s"
  printf '# fresh room to task record: %s s\n' "$((t1 - t0))"
  assert_equals 1 "$(starts)" "it starts once"
  assert_equals 0 "$(entries "$H")" "its entry leaves the queue"
  assert_equals started "$(done_field "$H" w1 state)" "and is kept as started"
  assert_present "$H/state/start-queue/done/w1.entry" "with its timings"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 started" "firstmate is told once to confirm the worker"
  assert_equals in_flight "$(row_state "$H" w1)" "the backlog item moved In flight"
  pass "a fresh sample with room starts the queued work once, within 30 s, through the watcher"
}

test_racing_starters_start_it_once() {
  local out
  make_case race w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  pane_for w1
  # Two ticks (two watchers, or a watcher and a hand-run tick) and a hand-run
  # spawn, all at once.
  in_case "$H" "$QUEUE" tick &
  in_case "$H" "$QUEUE" tick &
  out=$(in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1) || true
  wait
  # A tick that lost the race may still be settling its outcome.
  tick "$H"
  assert_equals 1 "$(starts)" "one start, whoever won: $out"
  assert_present "$H/state/w1.meta" "the work started"
  assert_equals 0 "$(entries "$H")" "and left the queue"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "no false failure is reported"
  pass "two ticks and a hand-run spawn racing start the work once"
}

# An entry a dead claim left starting, as after a crash or restart.
crashed_entry() {  # <home> <id> <claim-at>
  sed -i.bak -e 's/^state=.*/state=starting/' -e '/^claim_pid=/d' -e '/^claim_at=/d' "$1/state/start-queue/$2.entry"
  rm -f "$1/state/start-queue/$2.entry.bak"
  printf 'claim_pid=999999\nclaim_at=%s\n' "$3" >> "$1/state/start-queue/$2.entry"
  mkdir -p "$1/state/start-queue/$2.claim"
}

test_a_crash_after_the_spawn_is_reconciled_as_started() {
  make_case crash-after w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  out=$(spawn_task "$H" w1) # the start that landed before the crash
  printf 'v=1\ntask=w1\nstate=queued\nreason_kind=full\nfirst_refused_at=1\nlast_sample_at=0\nlast_try_at=1\nsince_at=1\ntries=1\nargv=["w1"]\n' \
    > "$H/state/start-queue/w1.entry"
  crashed_entry "$H" w1 $(( $(date +%s) - 60 ))
  tick "$H" w1
  assert_equals 1 "$(starts)" "the crashed start is not repeated"
  assert_equals 0 "$(entries "$H")" "it is reconciled as started"
  assert_equals started "$(done_field "$H" w1 state)" "and kept as started"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 started" "firstmate confirms the worker"
  pass "a crash after the spawn and before the queue recorded it is reconciled as one start"
}

test_a_crash_before_launch_is_tried_again() {
  make_case crash-before w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  crashed_entry "$H" w1 $(( $(date +%s) - 60 ))
  # The same sample the crashed try was on: the pass only reconciles.
  tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "a start that launched nothing is queued again"
  assert_equals 0 "$(starts)" "and nothing starts on the sample it was already tried on"
  sleep 1
  sample "$H" 40
  tick "$H" w1
  tick "$H" w1
  assert_equals 1 "$(starts)" "it starts once on the next fresh sample"
  pass "a crash before anything launched is queued again and started once"
}

test_an_in_flight_item_without_a_record_is_start_uncertain() {
  make_case uncertain w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  crashed_entry "$H" w1 $(( $(date +%s) - 60 ))
  tasks-axi start w1 --file "$H/data/backlog.md" >/dev/null
  sample "$H" 40
  tick "$H" w1
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "an In flight item with no task record is not retried blind"
  assert_contains "$(field "$H" w1 error)" "start uncertain" "it says the start is uncertain"
  assert_equals 0 "$(starts)" "nothing starts"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: start uncertain" "firstmate is told with the fact"
  pass "an uncertain start is reconciled before any retry and left for firstmate"
}

test_a_personal_hold_keeps_it_queued_and_visible() {
  make_case hold w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" hold w1 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  sample "$H" 40
  tick "$H" w1
  assert_equals 0 "$(starts)" "a held item does not start on fresh room"
  assert_equals queued "$(field "$H" w1 state)" "it stays queued"
  assert_contains "$(field "$H" w1 reason)" "held" "and says it is held"
  printf 'released\n' > "$CASE_DIR/decision"
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" answer w1 --decision-file "$CASE_DIR/decision" --release >/dev/null 2>&1 \
    || fail "the release failed"
  tick "$H" w1
  assert_equals 1 "$(starts)" "once the hold is lifted it starts on the same fresh sample"
  pass "a personal Hold keeps the entry queued with its reason, and nothing starts until it is lifted"
}

test_an_unknown_reading_keeps_it_queued() {
  make_case unknown w1
  sample "$H" 40 600
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "rc=75" "a stale reading defers the start"
  assert_equals unknown "$(field "$H" w1 reason_kind)" "as unknown, not full"
  assert_contains "$(field "$H" w1 reason)" "unknown: room sample stale" "with the exact reason"
  rm -f "$H/state/.cpu-idle"
  tick "$H" w1
  assert_equals 0 "$(starts)" "a missing reading starts nothing"
  assert_equals queued "$(field "$H" w1 state)" "and leaves it queued"
  pass "a stale or missing reading keeps the entry queued as unknown and starts nothing"
}

test_project_capacity_waits_and_retries_after_backoff() {
  make_case project w1
  printf 'project 1\n' > "$H/config/project-capacity"
  sample "$H" 40
  fm_write_meta "$H/state/live.meta" "window=firstmate:fm-live" "endpoint_task_id=live" "worktree=$CASE_DIR/absent" \
    "project=$CASE_DIR/project" "harness=codex" "kind=ship" "mode=no-mistakes" "yolo=off" "spawn_gen=s-live"
  spawn_task "$H" w1 >/dev/null
  assert_equals project "$(field "$H" w1 reason_kind)" "a full project is its own wait, apart from room"
  FM_START_QUEUE_BACKOFF=999 tick "$H" w1
  assert_equals 1 "$(field "$H" w1 tries)" "it is not retried inside its back-off"
  rm -f "$H/state/live.meta"
  FM_START_QUEUE_BACKOFF=0 tick "$H" w1
  assert_equals 1 "$(starts)" "once the place frees it starts"
  pass "a project-capacity wait is retried after its back-off and starts once a place frees"
}

test_sooner_then_oldest_goes_first() {
  make_case order w1 w2 w3
  sample "$H" 10
  write_brief "$H" w1 acme/widgets#1
  write_brief "$H" w2 acme/widgets#2
  write_brief "$H" w3 acme/widgets#3
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null; sleep 1
  spawn_task "$H" w3 >/dev/null
  in_case "$H" "$ROOT/bin/fm-moves.sh" record mv-s sooner acme/widgets#3 >/dev/null || fail "sooner not recorded"
  sample "$H" 40
  tick "$H" w3
  assert_present "$H/state/w3.meta" "the spec with an open Sooner starts first"
  assert_absent "$H/state/w1.meta" "ahead of older entries"
  sleep 1
  sample "$H" 40
  tick "$H" w1
  assert_present "$H/state/w1.meta" "then the oldest refusal"
  assert_absent "$H/state/w2.meta" "one start per pass"
  pass "the queue starts an open Sooner first, then the oldest refusal, one per pass"
}

# A spec build whose recorded worker choice differs from the spec's plan.
test_a_worker_choice_off_the_plan_fails_visibly() {
  local gh
  make_case choice w1
  gh="$CASE_DIR/gh"
  {
    printf "# Task\n## Captain's intent\nBuild it.\n\n## Firstmate spec\nSpec: acme/widgets#9\n\n"
    printf '# Spec build\nThis is a spec build: keep its notes and sessions as this section says.\n\n'
    printf '# Definition of done\nDelivery contract: mode=no-mistakes\n'
  } > "$H/data/w1/brief.md"
  jq -cn '{state: "open", title: "Widgets", labels: [{name: "spec"}, {name: "build"}],
    body: "Build shape: session by session - routine: plain\nModels: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium\n\n### Done when\n\n1. It works.\n"}' \
    > "$CASE_DIR/issue.json"
  printf '#!/usr/bin/env bash\ncat "%s/issue.json"\n' "$CASE_DIR" > "$gh"
  chmod +x "$gh"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --model gpt-5.5 --effort low >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the deferred spec build is queued"
  sample "$H" 40
  FM_SPEC_SNAPSHOT_GH="$gh" tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a replay on another model fails instead of starting"
  assert_contains "$(field "$H" w1 error)" "does not match the spec's plan claude-opus-5-5 high" "naming the plan it must follow"
  assert_equals 0 "$(starts)" "nothing starts"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: error: task w1 was not launched: worker choice" \
    "the owning firstmate is told the missing fact"
  pass "a queued start never falls back to another model or effort: it fails and says which"
}

test_a_room_wait_yields_to_an_older_one_in_another_home() {
  local mate
  make_case homes w1
  mate="$CASE_DIR/mate"
  make_home "$mate"
  add_task "$mate" m1
  printf -- '- mate - a local mate (home: %s; scope: work; projects: project; added 2026-12-01)\n' "$mate" > "$H/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$H" > "$mate/.fm-secondmate-parent"
  sample "$H" 10
  spawn_task "$mate" m1 >/dev/null
  sleep 1
  spawn_task "$H" w1 >/dev/null
  assert_equals queued "$(field "$mate" m1 state)" "the mate's refusal is queued first"
  sample "$H" 40
  touch "$mate/state/.last-watcher-beat"
  tick "$H" w1
  assert_equals 0 "$(starts)" "the root home yields the room to the older wait in a live home"
  tick "$mate" m1
  assert_present "$mate/state/m1.meta" "the older wait starts in its own home"
  sleep 1
  sample "$H" 40
  tick "$H" w1
  assert_present "$H/state/w1.meta" "and the younger one on the next fresh sample"
  pass "homes on one Mac take room in the order they were refused"
}

# A local second mate of <root>, with its own home and backlog.
make_mate() {  # <root> <mate-dir> <task...>
  local root=$1 mate=$2 id
  shift 2
  make_home "$mate"
  for id in "$@"; do add_task "$mate" "$id"; done
  printf -- '- mate - a local mate (home: %s; scope: work; projects: project; added 2026-12-01)\n' "$mate" >> "$root/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$root" > "$mate/.fm-secondmate-parent"
}

# A stand-in top printing the idle share in <case>/idle, counting its runs.
idle_top() {  # <idle>
  printf '%s\n' "$1" > "$CASE_DIR/idle"
  cat > "$FAKEBIN/top" <<SH
#!/usr/bin/env bash
echo run >> "$CASE_DIR/top.runs"
printf 'CPU usage: 10.0%% user, 5.0%% sys, %s%% idle\n' "\$(cat "$CASE_DIR/idle")"
SH
  chmod +x "$FAKEBIN/top"
}

watch_home() {  # <home>
  touch "$1/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$1/state"
  in_case "$1" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_CPU_IDLE_SAMPLE_SECS=1 FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
}

sample_field() { tr ' ' '\n' < "$1/state/.cpu-idle" 2>/dev/null | sed -n "s/^$2=//p"; }

# The existing watchers keep the one sample current with no hand step, and a
# spawn in a second mate judges that shared sample, not the mate's own old
# reading, while it holds the machine's lane admission lock.
test_the_watchers_keep_the_sample_and_admission_reads_it_under_the_lock() {
  local mate at1 i out
  make_case watched
  mate="$CASE_DIR/mate"
  make_mate "$H" "$mate" m1
  idle_top 10.0
  # The mate's own reading from before one sample per machine would admit.
  printf 'idle=44.70 secs=60 at=%s\n' "$(date +%s)" > "$mate/state/.cpu-idle"
  # Each memory probe notes whether the lane admission lock was held then.
  cat > "$FAKEBIN/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) echo "{ 1.00 1.00 1.00 }" ;;
  kern.memorystatus_level)
    if [ -d "$H/state/.lane-admission.lock" ]; then echo held >> "$CASE_DIR/lock.log"; else echo free >> "$CASE_DIR/lock.log"; fi
    echo 60 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  chmod +x "$FAKEBIN/sysctl"
  watch_home "$H"
  watch_home "$mate"
  i=0
  while [ "$i" -lt 300 ] && [ ! -s "$H/state/.cpu-idle" ]; do sleep 0.1; i=$((i + 1)); done
  at1=$(sample_field "$H" at)
  [ -n "$at1" ] || fail "the watchers took no room sample"
  # The watcher publishes every 30 s and rolls the sample once it is a window old.
  i=0
  while [ "$i" -lt 500 ] && [ "$(sample_field "$H" at)" = "$at1" ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(sample_field "$H" at)" != "$at1" ] || fail "the watchers did not keep the sample current"
  assert_equals 10.0 "$(sample_field "$H" idle)" "the root home holds the one sample"
  assert_contains "$(cat "$mate/state/.cpu-idle")" 'idle=44.70 secs=60' "the mate's own old reading is left alone"
  : > "$CASE_DIR/lock.log"
  out=$(spawn_task "$mate" m1)
  assert_contains "$out" "rc=75" "the mate's spawn defers on the shared sample"
  assert_contains "$out" "cpu-idle: 10.0% of processors idle" "naming the root's reading, not the mate's 44.70"
  assert_contains "$(cat "$CASE_DIR/lock.log")" held "the verdict was taken while the lane admission lock was held"
  assert_equals full "$(field "$mate" m1 reason_kind)" "the entry waits on room"
  # Room opens: the watchers' next sample starts the queued work once.
  pane_for m1
  printf '80.0\n' > "$CASE_DIR/idle"
  i=0
  while [ "$i" -lt 600 ] && [ ! -f "$mate/state/start-queue/done/m1.entry" ]; do sleep 0.1; i=$((i + 1)); done
  in_case "$H" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  in_case "$mate" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  assert_present "$mate/state/m1.meta" "the next sample with room starts the work"
  assert_equals 1 "$(starts)" "once"
  assert_equals 80.0 "$(sample_field "$H" idle)" "on the root's fresh sample"
  pass "the existing watchers keep one sample current, and admission judges it under the lane lock"
}

# After the bounded refresh a reading that is still unusable keeps the work
# queued with that reason: a processor window that never finishes is cut off
# at its bound, and a sample without a memory reading is unknown, not room.
test_an_unusable_reading_after_the_bounded_refresh_stays_queued() {
  local out i
  make_case refresh w1
  printf '#!/usr/bin/env bash\necho run >> "%s/top.runs"\nexec sleep 3017\n' "$CASE_DIR" > "$FAKEBIN/top"
  chmod +x "$FAKEBIN/top"
  out=$(FM_CPU_IDLE_SAMPLE_SECS=1 FM_CPU_IDLE_SAMPLE_GRACE=2 spawn_task "$H" w1)
  assert_contains "$out" "rc=75" "no sample defers the start"
  assert_contains "$(field "$H" w1 reason)" "unknown: room sample missing" "as unknown"
  # The refresh the verdict started is cut off at its window plus grace.
  i=0
  while [ "$i" -lt 30 ] && ! grep -q run "$CASE_DIR/top.runs" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  i=0
  while [ "$i" -lt 150 ] && [ -d "$H/state/.cpu-idle-sampler.lock" ]; do sleep 0.1; i=$((i + 1)); done
  assert_absent "$H/state/.cpu-idle-sampler.lock" "the refresh ended within its bound"
  if pgrep -f 'sleep 3017' >/dev/null; then pkill -f 'sleep 3017'; fail "the cut-off window left its process running"; fi
  assert_absent "$H/state/.cpu-idle" "and gave no reading"
  FM_CPU_IDLE_SAMPLE_SECS=1 FM_CPU_IDLE_SAMPLE_GRACE=2 tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "the work stays queued"
  assert_equals unknown "$(field "$H" w1 reason_kind)" "as unknown"
  assert_contains "$(field "$H" w1 reason)" "unknown: room sample missing" "with that reason"
  # That tick started the next refresh; let it end at its bound too.
  i=0
  while [ "$i" -lt 50 ] && [ "$(grep -c run "$CASE_DIR/top.runs")" -lt 2 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals 2 "$(grep -c run "$CASE_DIR/top.runs")" "the queue's pass started the next refresh"
  i=0
  while [ "$i" -lt 150 ] && { [ -d "$H/state/.cpu-idle-sampler.lock" ] || pgrep -f 'sleep 3017' >/dev/null; }; do sleep 0.1; i=$((i + 1)); done
  assert_absent "$H/state/.cpu-idle" "the next refresh gave no reading either"
  # A refresh that finishes but cannot read memory: unknown, never room.
  idle_top 80.0
  cat > "$FAKEBIN/sysctl" <<'SH'
#!/usr/bin/env bash
case "$2" in
  vm.loadavg) echo "{ 1.00 1.00 1.00 }" ;;
  kern.memorystatus_level) exit 1 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  sleep 1
  in_case "$H" env FM_CPU_IDLE_SAMPLE_SECS=1 "$ROOT/bin/fm-capacity.sh" --sample-cpu
  assert_contains "$(cat "$H/state/.cpu-idle")" "idle=80.0" "the refresh gave a sample"
  # The refresh this try starts takes its full window, as a real one does.
  printf '#!/usr/bin/env bash\nexec sleep 3018\n' > "$FAKEBIN/top"
  tick "$H" w1
  tick "$H" w1
  pkill -f 'sleep 3018' 2>/dev/null || true
  assert_equals 0 "$(starts)" "a sample without a memory reading starts nothing"
  assert_equals queued "$(field "$H" w1 state)" "the work stays queued"
  assert_equals unknown "$(field "$H" w1 reason_kind)" "as unknown"
  assert_contains "$(field "$H" w1 reason)" "unknown: memory free missing" "with the reading it lacks"
  assert_equals 2 "$(field "$H" w1 tries)" "tried once on that sample, with no busy loop"
  pass "after a bounded refresh an unusable reading keeps the work queued with that reason"
}

# A home's lane cap and a project's capacity hold starts on their own, apart
# from the Mac's room: on one shared sample with room, the root home's full
# lane cap holds its start while the mate starts; a full project holds the
# mate's next start; and a full Mac holds a start with lanes and places free.
test_home_and_project_limits_are_apart_from_room() {
  local mate out
  make_case limits w1 w2
  mate="$CASE_DIR/mate"
  make_mate "$H" "$mate" m1 m2
  printf '1\nmin-cpu-idle 25\nmin-mem-free 20\nmax-load1 48\nadmit-spawns\n' > "$H/config/lane-capacity"
  fm_write_meta "$H/state/live.meta" "window=firstmate:fm-live" "endpoint_task_id=live" "worktree=$CASE_DIR/absent" \
    "project=$CASE_DIR/other" "harness=codex" "kind=ship" "mode=no-mistakes" "yolo=off" "spawn_gen=s-live"
  sample "$H" 80
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "rc=75" "the root home's lane cap holds its start"
  assert_equals lanes "$(field "$H" w1 reason_kind)" "as the home's lanes, not room"
  assert_contains "$(field "$H" w1 reason)" "full: 1 of 1 lanes" "with the home's own words"
  assert_equals room "$(in_case "$H" "$ROOT/bin/fm-capacity.sh" --json 2>/dev/null | jq -r '.room.decision')" "while the Mac has room"
  out=$(spawn_task "$mate" m1)
  assert_contains "$out" "rc=0" "the mate, with lanes free, starts on the same sample: $out"
  printf 'project 1\n' > "$H/config/project-capacity"
  out=$(spawn_task "$mate" m2)
  assert_contains "$out" "rc=75" "the project's capacity holds the mate's next start"
  assert_equals project "$(field "$mate" m2 reason_kind)" "as the project's capacity, not room"
  rm -f "$H/config/project-capacity" "$H/state/live.meta"
  sample "$H" 10
  out=$(spawn_task "$H" w2)
  assert_contains "$out" "rc=75" "a full Mac holds a start with lanes and places free"
  assert_equals full "$(field "$H" w2 reason_kind)" "as room"
  assert_equals 1 "$(starts)" "only the mate's start happened"
  pass "a home's lane cap and a project's capacity hold starts apart from the Mac's room"
}

# Another spawn holding the project's worktree-pool lock (a hand dispatch or a
# local retry script) is not this entry's failure: it waits and starts later.
test_a_busy_project_lock_is_waited_out_not_failed() {
  local lock ready holder i
  make_case project-lock w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  # shellcheck disable=SC2016 # the library runs inside the quoted script
  lock=$(in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$CASE_DIR/project") \
    || fail "no project lock path"
  ready="$CASE_DIR/lock.ready"
  # shellcheck disable=SC2016 # the library runs inside the quoted script
  in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 600' \
    _ "$ROOT" "$lock" "$ready" >/dev/null 2>&1 &
  holder=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -e "$ready" ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$ready" ] || fail "could not hold the project lock"
  sample "$H" 40
  tick "$H" w1
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  assert_equals queued "$(field "$H" w1 state)" "a held project lock leaves the entry queued"
  assert_contains "$(field "$H" w1 reason)" "refusing to race it" "naming the lock it met"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "and reports no failure"
  sleep 1
  sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "it starts once the lock is free"
  pass "a project lock held by another spawn is waited out, never reported as a failure"
}

# A queued review holding the live review turn is tried at once, even on the
# sample it was already tried on, so it starts inside its turn.
test_the_review_turn_holder_is_tried_at_once() {
  local at
  make_case turn-holder w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  at=$(sed -n 's/.* at=\([0-9]*\) .*/\1/p' "$H/state/.cpu-idle")
  sed -i.bak "s/^last_sample_at=.*/last_sample_at=$at/" "$H/state/start-queue/w1.entry" && rm -f "$H/state/start-queue/w1.entry.bak"
  tick "$H" w1
  assert_equals 0 "$(starts)" "an entry already tried on this sample waits for the next"
  mkdir -p "$H/state/review-turns"
  printf 'turn_id=t1\nhome=%s\ntask=w1\nwait=x\ngranted_at=%s\nends_at=%s\n' \
    "$(cd "$H" && pwd -P)" "$at" "$(( $(date +%s) + 20 ))" > "$H/state/review-turns/turn"
  tick "$H" w1
  assert_equals 1 "$(starts)" "the turn's holder is tried at once and starts"
  pass "a queued review that holds the live review turn starts inside it"
}

# A task already started outside the queue is never queued again, and an
# entry left for it is settled as started, with no false failure.
test_a_started_task_is_not_queued_again() {
  local out
  make_case started-elsewhere w1
  sample "$H" 40
  spawn_task "$H" w1 >/dev/null
  assert_present "$H/state/w1.meta" "the task started"
  sample "$H" 10
  out=$(spawn_task "$H" w1)
  assert_equals 0 "$(entries "$H")" "a later dispatch of the started task queues nothing: $out"
  mkdir -p "$H/state/start-queue"
  printf 'v=1\ntask=w1\nstate=queued\nreason_kind=full\nfirst_refused_at=1\nlast_sample_at=0\nlast_try_at=1\nsince_at=1\ntries=1\nargv=["w1"]\n' \
    > "$H/state/start-queue/w1.entry"
  assert_equals 1 "$(entries "$H")" "an entry was left for it"
  tick "$H"
  assert_equals 0 "$(entries "$H")" "an entry left for it is settled"
  assert_equals started "$(done_field "$H" w1 state)" "as started"
  assert_equals 1 "$(starts)" "with no second start"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "and no false failure"
  pass "a started task is not queued again, and a stale entry for it is settled as started"
}

fm_test_run \
  test_a_full_mac_leaves_one_entry_and_tries_once_per_sample \
  test_fresh_room_starts_it_once_within_30_seconds \
  test_racing_starters_start_it_once \
  test_a_crash_after_the_spawn_is_reconciled_as_started \
  test_a_crash_before_launch_is_tried_again \
  test_an_in_flight_item_without_a_record_is_start_uncertain \
  test_a_personal_hold_keeps_it_queued_and_visible \
  test_an_unknown_reading_keeps_it_queued \
  test_project_capacity_waits_and_retries_after_backoff \
  test_sooner_then_oldest_goes_first \
  test_a_worker_choice_off_the_plan_fails_visibly \
  test_a_room_wait_yields_to_an_older_one_in_another_home \
  test_the_watchers_keep_the_sample_and_admission_reads_it_under_the_lock \
  test_an_unusable_reading_after_the_bounded_refresh_stays_queued \
  test_home_and_project_limits_are_apart_from_room \
  test_a_busy_project_lock_is_waited_out_not_failed \
  test_the_review_turn_holder_is_tried_at_once \
  test_a_started_task_is_not_queued_again
