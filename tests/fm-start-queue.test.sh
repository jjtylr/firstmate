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

# make_case <name> <task...>: sets CASE_DIR, H (the home) and FAKEBIN. CASE_GH
# names the stand-in tracker every command of the case reads a spec from.
make_case() {
  local name=$1 id
  shift
  CASE_GH=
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
    # A test can hold the endpoint's creation here, as a crash point.
    if [ -e "$FM_FAKE_CALL_LOG.hang" ]; then
      printf '%s\n' "$$" > "$FM_FAKE_CALL_LOG.hang-pid"
      while [ -e "$FM_FAKE_CALL_LOG.hang" ]; do sleep 0.2; done
    fi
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
  printf '#!/usr/bin/env bash\necho run >> "%s/top.runs"\nprintf "CPU usage: 1.0%%%% user, 1.0%%%% sys, 98.0%%%% idle\\nCPU usage: 10.0%%%% user, 5.0%%%% sys, 80.0%%%% idle\\n"\n' "$CASE_DIR" > "$FAKEBIN/top"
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
    FM_SPEC_SNAPSHOT_GH="${CASE_GH:-${FM_SPEC_SNAPSHOT_GH:-}}" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_CALL_LOG="$CASE_DIR/calls.log" FM_FAKE_PANE_DIR="$CASE_DIR/panes" \
    PATH="$FAKEBIN:$PATH" "$@"
}

spawn_task() {  # <home> <id>: prints the output, then rc=<n>
  local out rc=0
  pane_for "$2"
  out=$(in_case "$1" "$ROOT/bin/fm-spawn.sh" "$2" "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1) || rc=$?
  printf '%s\nrc=%s\n' "$out" "$rc"
}

tick() {  # <home> [<id> the next start lands in]: one pass, and the run it starts
  [ -z "${2:-}" ] || pane_for "$2"
  in_case "$1" "$QUEUE" tick --wait
}

# Wait until no start of <home> is under way (no claim left).
settled() {  # <home>
  local i=0
  while [ "$i" -lt 600 ] && compgen -G "$1/state/start-queue/*.claim" >/dev/null; do sleep 0.1; i=$((i + 1)); done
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

# Stand-ins that sleep save their pid in <case>/sleep.pids; a case stops only
# those, by pid.
saved_sleeps_alive() {
  local p
  while IFS= read -r p; do [ -n "$p" ] && kill -0 "$p" 2>/dev/null && return 0; done 2>/dev/null < "$CASE_DIR/sleep.pids"
  return 1
}
stop_saved_sleeps() {
  local p
  while IFS= read -r p; do [ -z "$p" ] || kill "$p" 2>/dev/null || true; done 2>/dev/null < "$CASE_DIR/sleep.pids"
  rm -f "$CASE_DIR/sleep.pids"
}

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
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "already in the start queue (entry w1, state queued)" "a second dispatch is answered with the entry and its state"
  assert_equals 1 "$(entries "$H")" "a second refusal keeps the one entry"
  assert_equals "$first" "$(field "$H" w1 first_refused_at)" "and its place in line"
  assert_equals 1 "$(field "$H" w1 tries)" "and changes nothing"
  tick "$H" w1
  tick "$H" w1
  assert_equals 1 "$(field "$H" w1 tries)" "with no new sample the queue tries nothing"
  sample "$H" 12
  sleep 1
  sample "$H" 12
  tick "$H" w1
  assert_equals 2 "$(field "$H" w1 tries)" "a new sample that is still full gets one try"
  assert_equals queued "$(field "$H" w1 state)" "and the entry waits on"
  tick "$H" w1
  tick "$H" w1
  assert_equals 2 "$(field "$H" w1 tries)" "and nothing more until the next sample: no busy loop"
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
  # A run a tick started may still be settling its outcome.
  settled "$H"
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
  printf '999999\n' > "$1/state/start-queue/$2.claim/pid"
}

test_a_crash_after_the_spawn_is_reconciled_as_started() {
  make_case crash-after w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  # The start that landed before the crash (the queue's, here made by hand).
  mv "$H/state/start-queue/w1.entry" "$CASE_DIR/w1.entry.kept"
  out=$(spawn_task "$H" w1)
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
  CASE_GH=$gh
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --model gpt-5.5 --effort low >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the deferred spec build is queued"
  assert_not_contains "$(field "$H" w1 argv)" "gpt-5.5" "the entry keeps no model from the dispatch"
  sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a plan this home cannot run there fails instead of starting on another model"
  assert_contains "$(field "$H" w1 error)" "the spec's plan is claude-opus-5-5" "naming the plan it must follow"
  assert_contains "$(field "$H" w1 error)" "do not run claude-opus-5-5 on codex" "and the missing fact"
  assert_equals 0 "$(starts)" "nothing starts"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: error: task w1 was not launched: the spec's plan is claude-opus-5-5" \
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
printf 'CPU usage: 1.0%% user, 1.0%% sys, 98.0%% idle\n'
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
  printf '#!/usr/bin/env bash\necho run >> "%s/top.runs"\necho "$$" >> "%s/sleep.pids"\nexec sleep 3017\n' "$CASE_DIR" "$CASE_DIR" > "$FAKEBIN/top"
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
  if saved_sleeps_alive; then stop_saved_sleeps; fail "the cut-off window left its process running"; fi
  assert_absent "$H/state/.cpu-idle" "and gave no reading"
  FM_CPU_IDLE_SAMPLE_SECS=1 FM_CPU_IDLE_SAMPLE_GRACE=2 tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "the work stays queued"
  assert_equals unknown "$(field "$H" w1 reason_kind)" "as unknown"
  assert_contains "$(field "$H" w1 reason)" "unknown: room sample missing" "with that reason"
  # Quick-check gap G3: after the refresh timed out, nothing was launched.
  assert_equals 0 "$(starts)" "a refresh that timed out launches nothing"
  assert_absent "$H/state/w1.meta" "and leaves no task record"
  assert_equals queued "$(row_state "$H" w1)" "and the backlog item stays queued"
  # That tick started the next refresh; let it end at its bound too.
  i=0
  while [ "$i" -lt 50 ] && [ "$(grep -c run "$CASE_DIR/top.runs")" -lt 2 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals 2 "$(grep -c run "$CASE_DIR/top.runs")" "the queue's pass started the next refresh"
  i=0
  while [ "$i" -lt 150 ] && { [ -d "$H/state/.cpu-idle-sampler.lock" ] || saved_sleeps_alive; }; do sleep 0.1; i=$((i + 1)); done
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
  printf '#!/usr/bin/env bash\necho "$$" >> "%s/sleep.pids"\nexec sleep 3018\n' "$CASE_DIR" > "$FAKEBIN/top"
  tick "$H" w1
  tick "$H" w1
  stop_saved_sleeps
  assert_equals 0 "$(starts)" "a sample without a memory reading starts nothing"
  assert_equals queued "$(field "$H" w1 state)" "the work stays queued"
  assert_equals unknown "$(field "$H" w1 reason_kind)" "as unknown"
  assert_contains "$(field "$H" w1 reason)" "unknown: memory free missing" "with the reading it lacks"
  assert_equals 2 "$(field "$H" w1 tries)" "tried once on that sample, with no busy loop"
  assert_absent "$H/state/w1.meta" "a refresh that finished without memory leaves no task record"
  assert_equals queued "$(row_state "$H" w1)" "and the backlog item stays queued"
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
  # Quick-check gap G4: at that moment the Mac has room and the mate's home
  # has lanes free, so the project's limit alone held the start.
  assert_equals '["room",true,true]' \
    "$(in_case "$mate" "$ROOT/bin/fm-capacity.sh" --json 2>/dev/null | jq -c '[.room.decision, .verdict.admit, (.verdict.free_lanes > 0)]')" \
    "the Mac has room and the mate's home admits while the project holds the start"
  assert_absent "$mate/state/m2.meta" "and the project's limit started nothing"
  rm -f "$H/config/project-capacity" "$H/state/live.meta"
  sample "$H" 10
  out=$(spawn_task "$H" w2)
  assert_contains "$out" "rc=75" "a full Mac holds a start with lanes and places free"
  assert_equals full "$(field "$H" w2 reason_kind)" "as room"
  assert_equals 1 "$(starts)" "only the mate's start happened"
  pass "a home's lane cap and a project's capacity hold starts apart from the Mac's room"
}

# Table row "Admission lock or worktree-pool lock held": another spawn holding
# the project's worktree-pool lock (a hand dispatch or a local retry script),
# or the machine's lane admission lock past the queued start's wait, is not
# this entry's failure: it waits again and starts later.
test_a_held_admission_or_pool_lock_waits_again() {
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
  assert_equals lock "$(field "$H" w1 reason_kind)" "as a lock wait"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "and reports no failure"
  sleep 1
  sample "$H" 40
  FM_START_QUEUE_BACKOFF=0 tick "$H" w1
  assert_equals 1 "$(starts)" "it starts once the lock is free"
  # The lane admission lock held past the queued start's wait.
  make_case admission-lock w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  hold_lane_lock "$H" "$CASE_DIR/release"
  wait_for_file "$H/state/.lane-admission.lock.held"
  FM_START_QUEUE_LANE_WAIT_SECS=2 tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "a held admission lock leaves the entry queued"
  assert_equals lock "$(field "$H" w1 reason_kind)" "as a lock wait"
  assert_contains "$(field "$H" w1 reason)" "held the lane admission lock for 2 s" "naming the lock and the wait"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "and reports no failure"
  assert_equals 0 "$(starts)" "nothing started while it was held"
  : > "$CASE_DIR/release"
  local j=0
  while [ "$j" -lt 50 ] && [ -e "$H/state/.lane-admission.lock" ]; do sleep 0.1; j=$((j + 1)); done
  FM_START_QUEUE_BACKOFF=0 tick "$H" w1
  assert_equals 1 "$(starts)" "it starts once the admission lock is free"
  pass "a project lock held by another spawn, or the admission lock held past the wait, is waited out, never reported as a failure"
}

# The replay flake (build `lb` failed instead of queued after the watchers
# stopped): bin/fm-spawn.sh takes the home's task-set lock and writes its role
# a moment later, so a queued start meeting another spawn in that gap is
# refused as "locked by another operation", and a forced teardown's hold is
# refused with its own words. Either is a held lock, so the entry waits again
# as a lock wait, is never reported as a failure, and starts once it is free.
test_a_queued_start_meeting_a_busy_task_set_lock_stays_queued() {
  local role holder i
  for role in none forced-teardown task-spawn; do
    make_case "task-set-$role" w1
    sample "$H" 10
    spawn_task "$H" w1 >/dev/null
    assert_equals queued "$(field "$H" w1 state)" "w1 is queued ($role)"
    rm -f "$CASE_DIR/lock.ready"
    # shellcheck disable=SC2016 # the library runs inside the quoted script
    in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2/.task-set.lock" || exit 1
      [ "$4" = none ] || fm_lock_set_role "$2/.task-set.lock" "$4" || exit 1
      : > "$3"; exec sleep 600' _ "$ROOT" "$H/state" "$CASE_DIR/lock.ready" "$role" >/dev/null 2>&1 &
    holder=$!
    i=0
    while [ "$i" -lt 50 ] && [ ! -e "$CASE_DIR/lock.ready" ]; do sleep 0.1; i=$((i + 1)); done
    [ -e "$CASE_DIR/lock.ready" ] || fail "could not hold the task-set lock ($role)"
    sleep 1; sample "$H" 40
    tick "$H" w1
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    # shellcheck disable=SC2016 # the library runs inside the quoted script
    in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_remove_path "$2/.task-set.lock"' _ "$ROOT" "$H/state" >/dev/null 2>&1
    assert_equals queued "$(field "$H" w1 state)" "a held task-set lock ($role) leaves the entry queued: $(field "$H" w1 error)"
    assert_equals lock "$(field "$H" w1 reason_kind)" "as a lock wait ($role)"
    assert_contains "$(field "$H" w1 reason)" "task set is locked by" "naming the lock it met ($role)"
    assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "and reports no failure ($role)"
    assert_equals 0 "$(starts)" "nothing started while it was held ($role)"
    FM_START_QUEUE_BACKOFF=0 tick "$H" w1
    assert_equals 1 "$(starts)" "it starts once the lock is free ($role)"
    assert_present "$H/state/start-queue/done/w1.entry" "from the queue ($role)"
  done
  pass "a queued start meeting the home's task-set lock, with or without its role written, waits again and starts once it is free"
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

# The replay's second intermittent failure: a review granted the turn had its
# queued start refused because a queued start in another home held the
# project's lock for a moment, and the refusal gave the turn up, so a build took
# the review's opening. A queued start refused only for a held lock keeps the
# turn and is tried again on the next pass; a hand start refused the same way
# still gives it up, as before.
test_a_queued_review_meeting_a_held_lock_keeps_its_turn() {
  local lock ready holder at
  make_case turn-lock w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  at=$(sed -n 's/.* at=\([0-9]*\) .*/\1/p' "$H/state/.cpu-idle")
  mkdir -p "$H/state/review-turns"
  turn() {
    printf 'turn_id=t1\nhome=%s\ntask=w1\nwait=x\ngranted_at=%s\nends_at=%s\n' \
      "$(cd "$H" && pwd -P)" "$at" "$(( $(date +%s) + 60 ))" > "$H/state/review-turns/turn"
  }
  # shellcheck disable=SC2016 # the library runs inside the quoted script
  lock=$(in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$CASE_DIR/project") \
    || fail "no project lock path"
  ready="$CASE_DIR/lock.ready"
  hold() {
    rm -f "$ready"
    # shellcheck disable=SC2016 # the library runs inside the quoted script
    in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 600' \
      _ "$ROOT" "$lock" "$ready" >/dev/null 2>&1 &
    holder=$!
    wait_for_file "$ready"
  }
  unhold() {
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    # shellcheck disable=SC2016 # the library runs inside the quoted script
    in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_remove_path "$2"' _ "$ROOT" "$lock" >/dev/null 2>&1
  }
  # A hand start refused for the held lock gives the turn up, as before.
  in_case "$H" "$ROOT/bin/fm-start-queue.sh" drop w1 >/dev/null 2>&1
  hold
  turn
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off >/dev/null 2>&1
  unhold
  assert_absent "$H/state/review-turns/turn" "a hand start refused for a held lock ends the turn"
  # Queued again; the queued start refused for the same lock keeps it.
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  assert_equals queued "$(field "$H" w1 state)" "w1 is queued again"
  sleep 1; sample "$H" 40
  hold
  turn
  tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "the queued start refused for a held lock waits again"
  assert_equals lock "$(field "$H" w1 reason_kind)" "as a lock wait"
  assert_present "$H/state/review-turns/turn" "and keeps the review's turn"
  assert_equals 0 "$(starts)" "nothing started while the lock was held"
  unhold
  # The next pass tries the turn's holder at once, on the same sample.
  tick "$H" w1
  assert_equals 1 "$(starts)" "the turn's holder starts on the next pass, inside its turn"
  pass "a queued review refused only for a held lock keeps its turn and starts on the next pass"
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
  # The same dispatch again with room: still one start, and no entry.
  sample "$H" 40
  out=$(spawn_task "$H" w1)
  assert_equals 1 "$(starts)" "a repeated dispatch of the started task starts nothing: $out"
  assert_equals 0 "$(entries "$H")" "and queues nothing"
  pass "a started task is not queued again, and a stale entry for it is settled as started"
}

# Kill a queued start where it stands (its run, its spawn and a held stand-in),
# as a crash or a power cut would.
crash_start() {  # <home> <task>
  local c="$1/state/start-queue/$2.claim" p
  for p in "$(cat "$c/pid" 2>/dev/null)" "$(cat "$c/spawn-pid" 2>/dev/null)" "$(field "$1" "$2" claim_pid)" \
    "$(cat "$CASE_DIR/calls.log.hang-pid" 2>/dev/null)"; do
    [ -z "$p" ] || kill -9 "$p" 2>/dev/null || true
  done
  sleep 0.5
}

wait_for_file() {  # <file>: up to 60 s
  local i=0
  while [ ! -e "$1" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$1" ] || fail "timed out waiting for $1"
}

# Review round 1, findings 8 and 22: a real queued launch interrupted after
# its endpoint was being made, or after its provisional record, is never
# retried blind, and an interrupted run whose spawn goes on is not doubled.
test_a_start_cut_off_at_each_boundary_is_never_doubled() {
  local real
  # 1. Cut off while its endpoint is being created, before any record.
  make_case cut-endpoint w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  pane_for w1
  : > "$CASE_DIR/calls.log.hang"
  in_case "$H" "$QUEUE" tick
  wait_for_file "$CASE_DIR/calls.log.hang-pid"
  crash_start "$H" w1
  rm -f "$CASE_DIR/calls.log.hang"
  assert_absent "$H/state/w1.meta" "the cut-off start left no task record"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a start cut off after it began creating its endpoint is not retried"
  assert_contains "$(field "$H" w1 error)" "began creating its endpoint" "and says what may be left"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: start uncertain" "firstmate is told"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "nothing is started again"
  # 2. Cut off after its provisional record, before it committed the backlog move.
  make_case cut-record w1
  real=$(command -v tasks-axi)
  # shellcheck disable=SC2016 # the stand-in's own variables
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = start ] && [ -e "%s/hang-start" ]; then printf "%%s\\n" "$$" > "%s/calls.log.hang-pid"; while [ -e "%s/hang-start" ]; do sleep 0.2; done; fi\nexec "%s" "$@"\n' \
    "$CASE_DIR" "$CASE_DIR" "$CASE_DIR" "$real" > "$FAKEBIN/tasks-axi"
  chmod +x "$FAKEBIN/tasks-axi"
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  pane_for w1
  : > "$CASE_DIR/hang-start"
  in_case "$H" "$QUEUE" tick
  wait_for_file "$CASE_DIR/calls.log.hang-pid"
  crash_start "$H" w1
  rm -f "$CASE_DIR/hang-start"
  assert_present "$H/state/w1.meta" "the cut-off start left its provisional record"
  assert_equals queued "$(row_state "$H" w1)" "with its backlog item still Queued"
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a provisional record is not taken as a start"
  assert_contains "$(field "$H" w1 error)" "cut off before it committed" "and says so"
  assert_equals 1 "$(starts)" "nothing is started again"
  # 3. The run dies while its spawn goes on: no second start, and the spawn's
  # own finish is found.
  make_case cut-run w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  pane_for w1
  : > "$CASE_DIR/calls.log.hang"
  in_case "$H" "$QUEUE" tick
  wait_for_file "$CASE_DIR/calls.log.hang-pid"
  kill -9 "$(cat "$H/state/start-queue/w1.claim/pid")" 2>/dev/null || true
  sleep 1; sample "$H" 40
  tick "$H" w1
  tick "$H" w1
  assert_equals 1 "$(starts)" "a run that died while its spawn goes on is not started again"
  assert_present "$H/state/start-queue/w1.claim" "its claim stays while the spawn runs"
  rm -f "$CASE_DIR/calls.log.hang"
  wait_for_file "$H/state/w1.meta"
  local i=0
  while [ "$i" -lt 300 ] && [ "$(row_state "$H" w1)" != in_flight ]; do sleep 0.1; i=$((i + 1)); done
  sleep 1
  tick "$H" w1
  assert_equals started "$(done_field "$H" w1 state)" "the spawn's own finish is settled as the one start"
  assert_equals 1 "$(starts)" "once"
  pass "a queued start cut off at its endpoint, at its provisional record, or with its run gone is never started twice"
}

# Review round 1, finding 9: a claim left by a tick that died before it
# recorded it does not strand the entry, and a just-made tick lock is live.
test_a_stranded_claim_is_settled_and_a_new_tick_lock_is_kept() {
  make_case stranded w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  mkdir "$H/state/start-queue/w1.claim"
  touch -t "$(date -v-1M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-1 min' +%Y%m%d%H%M.%S)" "$H/state/start-queue/w1.claim"
  assert_equals queued "$(field "$H" w1 state)" "the entry is queued with a claim nobody holds"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "the stranded claim is settled and the entry starts once"
  assert_equals started "$(done_field "$H" w1 state)" "and is kept as started"
  make_case ticklock w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  mkdir "$H/state/start-queue/.tick.lock"
  sample "$H" 40
  tick "$H" w1
  assert_equals 0 "$(starts)" "a tick lock made a moment ago, before its pid, is not taken as stale"
  assert_present "$H/state/start-queue/.tick.lock" "and is left in place"
  pass "a stranded claim is settled before any retry, and a just-made tick lock is respected"
}

# Review round 1, finding 10: a held entry in an older home does not hold a
# younger home's start; the review turn's holder goes first; a stuck start does
# not hold the tick; and a queued spawn rechecks its priority.
test_order_skips_held_waits_puts_the_turn_first_and_is_rechecked() {
  local mate t0 out
  make_case fair w1
  mate="$CASE_DIR/mate"
  make_mate "$H" "$mate" m1
  sample "$H" 10
  spawn_task "$mate" m1 >/dev/null
  sleep 1
  spawn_task "$H" w1 >/dev/null
  in_case "$mate" "$ROOT/bin/fm-captain-hold.sh" hold m1 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  sample "$H" 40
  touch "$mate/state/.last-watcher-beat"
  tick "$mate" m1
  assert_equals held "$(field "$mate" m1 skip)" "the older home marks its held entry skipped"
  tick "$H" w1
  assert_present "$H/state/w1.meta" "the younger home does not wait behind an older held entry"
  # The turn's holder goes first in its home.
  make_case turnfirst w1 w2
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null
  mkdir -p "$H/state/review-turns"
  printf 'home=%s\ntask=w2\nends_at=%s\n' "$(cd "$H" && pwd -P)" "$(( $(date +%s) + 120 ))" > "$H/state/review-turns/turn"
  sample "$H" 40
  tick "$H" w2
  assert_present "$H/state/w2.meta" "the review turn's holder starts first"
  assert_absent "$H/state/w1.meta" "ahead of an older entry"
  rm -f "$H/state/review-turns/turn"
  # A queued spawn rechecks its priority: an older due entry goes first.
  make_case recheck w1 w2
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null
  sample "$H" 40
  assert_equals w1 "$(in_case "$H" "$QUEUE" ahead w2)" "the queue names the entry ahead of w2"
  in_case "$H" "$QUEUE" ahead w1 >/dev/null && fail "nothing is ahead of the oldest entry"
  pane_for w2
  out=$(in_case "$H" env FM_START_QUEUE_CLAIM="w2:1" FM_START_QUEUE_REASON_FILE="$CASE_DIR/why" \
    "$ROOT/bin/fm-spawn.sh" w2 "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=75" "a queued spawn whose turn was taken defers"
  assert_contains "$out" "w1 goes before task w2" "and names what goes first"
  assert_contains "$(cat "$CASE_DIR/why")" "priority" "as a priority wait"
  assert_absent "$H/state/w2.meta" "starting nothing"
  # A stuck start does not hold the tick.
  make_case stuck w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sample "$H" 40
  pane_for w1
  : > "$CASE_DIR/calls.log.hang"
  t0=$(date +%s)
  in_case "$H" "$QUEUE" tick
  [ $(( $(date +%s) - t0 )) -lt 10 ] || fail "the tick waited for its start"
  rm -f "$CASE_DIR/calls.log.hang"
  settled "$H"
  pass "held waits are skipped across homes, the review turn's holder goes first, priority is rechecked in the spawn, and a stuck start leaves the tick free"
}

# Review round 1, finding 11: a sample time from the future is never the
# queue's watermark, so a corrected sample is judged and starts the work.
test_a_future_sample_time_never_holds_the_queue() {
  make_case future w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  printf 'idle=40 secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$(( $(date +%s) + 86400 ))" > "$H/state/.cpu-idle"
  tick "$H" w1
  assert_equals 0 "$(starts)" "a far-future sample starts nothing"
  [ "$(field "$H" w1 last_sample_at)" -le "$(date +%s)" ] || fail "the future time became the watermark"
  sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "a corrected sample with room starts the work"
  pass "a future sample time is never recorded as the watermark, so a corrected sample starts the work"
}

# Review round 1, findings 12 and 16: only approved, prepared work is queued, a
# failed queue write is said plainly, and an interrupted write leaves a usable entry.
test_only_approved_work_is_queued_and_a_failed_write_is_said() {
  local out
  make_case approve w1 w2
  sample "$H" 10
  write_brief "$H" w9
  pane_for w9
  out=$(in_case "$H" "$ROOT/bin/fm-spawn.sh" w9 "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=75" "work with no backlog item is deferred"
  assert_contains "$out" "not in the start queue" "and is not queued"
  assert_absent "$H/state/start-queue/w9.entry" "no entry for it"
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" hold w2 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  out=$(spawn_task "$H" w2)
  assert_contains "$out" "not in the start queue" "a held item is not queued"
  assert_absent "$H/state/start-queue/w2.entry" "no entry for it"
  # An interrupted write: a partial file and no entry, then the next refusal.
  mkdir -p "$H/state/start-queue"
  printf 'v=1\ntask=w1\nsta' > "$H/state/start-queue/w1.entry.tmp.4242"
  spawn_task "$H" w1 >/dev/null
  assert_equals queued "$(field "$H" w1 state)" "a refusal after an interrupted write leaves a usable entry"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "which starts once"
  # A queue that cannot be written.
  make_case unwritable w1
  sample "$H" 10
  mkdir -p "$H/state/start-queue"
  chmod 555 "$H/state/start-queue"
  out=$(spawn_task "$H" w1)
  chmod 755 "$H/state/start-queue"
  assert_contains "$out" "could not record task w1" "a failed queue write is said"
  assert_contains "$out" "dispatch it again" "with what to do"
  pass "only approved work is queued, a failed write is reported, and an interrupted write leaves a usable entry"
}

# A spec build for w1 whose plan is claude-opus-5-5 high, with a home whose
# dispatch rules run that model on claude.
plan_case() {  # <name>
  make_case "$1" w1
  {
    printf "# Task\n## Captain's intent\nBuild it.\n\n## Firstmate spec\nSpec: acme/widgets#9\n\n"
    printf '# Spec build\nThis is a spec build: keep its notes and sessions as this section says.\n\n'
    printf '# Definition of done\nDelivery contract: mode=no-mistakes\n'
  } > "$H/data/w1/brief.md"
  jq -cn '{state: "open", title: "Widgets", labels: [{name: "spec"}, {name: "build"}],
    body: "Build shape: session by session - routine: plain\nModels: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium\n\n### Done when\n\n1. It works.\n"}' \
    > "$CASE_DIR/issue.json"
  printf '#!/usr/bin/env bash\ncat "%s/issue.json"\n' "$CASE_DIR" > "$CASE_DIR/gh"
  chmod +x "$CASE_DIR/gh"
  CASE_GH="$CASE_DIR/gh"
  printf '{"rules":[],"default":{"harness":"codex","model":"claude-opus-5-5"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"off"}\n' > "$H/data/w1/dispatch-resolution.json"
}

# Review round 1, findings 13, 19 and 20: a queued spec build resolves its
# worker choice from the fresh spec at launch and records it; an unreadable
# Models line or a model this home cannot run there fails visibly.
test_a_queued_spec_build_launches_on_its_plan() {
  local meta
  plan_case plan-ok
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model claude-sonnet-5-5 --effort medium >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the deferred spec build is queued"
  sleep 1; sample "$H" 40
  FM_SPEC_SNAPSHOT_GH="$CASE_DIR/gh" tick "$H" w1
  assert_present "$H/state/w1.meta" "it starts"
  meta="$H/state/w1.meta"
  assert_equals claude-opus-5-5 "$(sed -n 's/^model=//p' "$meta" | head -n 1)" "on the spec's planning model, recorded"
  assert_equals high "$(sed -n 's/^effort=//p' "$meta" | head -n 1)" "and the planning effort, recorded"
  # The backend gets the launch script the stand-in terminal was told to run.
  local script
  script=$(sed -n "s/.*send-keys .* -l \. '\([^']*launch[^']*\.sh\)'.*/\1/p" "$CASE_DIR/calls.log" | tail -n 1)
  [ -f "$script" ] || fail "no launch script was handed to the backend: $(tail -5 "$CASE_DIR/calls.log")"
  grep -q 'claude-opus-5-5' "$script" || fail "the worker was not launched on the planning model: $(grep -n 'model\|opus\|sonnet' "$script" | head -5)"
  grep -q 'high' "$script" || fail "the worker was not launched at the planning effort"
  # Only the effort differs: resolved to the plan's, never another.
  plan_case plan-effort
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model claude-opus-5-5 --effort low >/dev/null 2>&1
  sleep 1; sample "$H" 40
  FM_SPEC_SNAPSHOT_GH="$CASE_DIR/gh" tick "$H" w1
  assert_equals high "$(sed -n 's/^effort=//p' "$H/state/w1.meta" | head -n 1)" "an effort off the plan alone is resolved to the plan's"
  # Only the model differs, and this home cannot run the plan's model there.
  plan_case plan-model
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-5.5"}}\n' > "$H/config/crew-dispatch.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-5.5 --effort high >/dev/null 2>&1
  sleep 1; sample "$H" 40
  FM_SPEC_SNAPSHOT_GH="$CASE_DIR/gh" tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a model off the plan alone that cannot be resolved fails"
  assert_contains "$(field "$H" w1 error)" "do not run claude-opus-5-5 on codex" "naming the missing fact"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: error: task w1 was not launched: the spec's plan is claude-opus-5-5" \
    "and the owning firstmate is told it"
  assert_contains "$(cat "$H/state/.wake-queue")" "do not run claude-opus-5-5 on codex" "with the specific missing fact"
  assert_equals 0 "$(starts)" "nothing starts"
  # A Models line that cannot be read.
  plan_case plan-unreadable
  jq -cn '{state: "open", title: "Widgets", labels: [{name: "spec"}, {name: "build"}], body: "Build shape: session by session\n\n### Done when\n\n1. It works.\n"}' > "$CASE_DIR/issue.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model claude-opus-5-5 --effort high >/dev/null 2>&1
  sleep 1; sample "$H" 40
  FM_SPEC_SNAPSHOT_GH="$CASE_DIR/gh" tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a missing Models line fails rather than starting on a guess"
  assert_contains "$(field "$H" w1 error)" "Models line is missing" "naming the missing fact"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: error: task w1 was not launched: the spec's Models line is missing" \
    "and the owning firstmate is told it"
  assert_equals 0 "$(starts)" "nothing starts"
  pass "a queued spec build resolves its worker choice from the fresh spec and records it; what cannot be resolved fails visibly"
}

# Quick-check gaps, item 3 (review round 1, findings 17, 18 and 21): the
# watcher passes over an ineligible entry to the next eligible one within 30 s
# and wakes no model while it waits; room and holds that change while a start
# waits for the lane admission lock are judged again under it.
hold_lane_lock() {  # <root-home> <release-file>
  # shellcheck disable=SC2016 # the inner script's own variables
  bash -c '. "$1"; fm_lock_acquire_wait "$2/state/.lane-admission.lock" || exit 1
    : > "$2/state/.lane-admission.lock.held"
    while [ ! -e "$3" ]; do sleep 0.2; done; fm_lock_release "$2/state/.lane-admission.lock"' _ "$ROOT/bin/fm-wake-lib.sh" "$1" "$2" >/dev/null 2>&1 &
}

test_the_watcher_skips_to_the_next_eligible_entry_and_rechecks_under_the_lock() {
  local i t0 t1
  make_case skipnext w1 w2
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" hold w1 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  : > "$H/state/.wake-queue"
  pane_for w2
  touch "$H/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$H/state"
  in_case "$H" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
  sleep 3
  for i in 1 2 3; do sample "$H" 10; sleep 2; done
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start" "waiting on a full Mac wakes no model"
  sample "$H" 40
  t0=$(date +%s)
  i=0
  while [ "$i" -lt 400 ] && [ ! -f "$H/state/w2.meta" ]; do sleep 0.1; i=$((i + 1)); done
  t1=$(date +%s)
  settled "$H"
  in_case "$H" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  assert_present "$H/state/w2.meta" "the watcher passes over the held entry to the next eligible one"
  [ $((t1 - t0)) -le 30 ] || fail "the next eligible entry started $((t1 - t0)) s after the fresh sample"
  assert_absent "$H/state/w1.meta" "the held entry does not start"
  assert_equals held "$(field "$H" w1 skip)" "and is marked skipped"
  # The Mac fills while a start waits for the lock: it is judged again under it.
  make_case lockroom w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  hold_lane_lock "$H" "$CASE_DIR/release"
  wait_for_file "$H/state/.lane-admission.lock.held"
  in_case "$H" "$QUEUE" tick
  sleep 2
  sample "$H" 10
  : > "$CASE_DIR/release"
  settled "$H"
  assert_equals 0 "$(starts)" "a Mac that filled while the start waited starts nothing"
  assert_equals full "$(field "$H" w1 reason_kind)" "and the entry waits on room again"
  # A hold placed while a start waits for the lock is judged under it too.
  make_case lockhold w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  hold_lane_lock "$H" "$CASE_DIR/release"
  wait_for_file "$H/state/.lane-admission.lock.held"
  in_case "$H" "$QUEUE" tick
  sleep 2
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" hold w1 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  : > "$CASE_DIR/release"
  settled "$H"
  assert_equals 0 "$(starts)" "a hold placed while the start waited starts nothing"
  assert_equals queued "$(field "$H" w1 state)" "the entry waits again"
  assert_equals held "$(field "$H" w1 skip)" "skipped as held, not failed"
  pass "the watcher passes over an ineligible entry within 30 s and wakes no model while waiting; room and holds are judged again under the lock"
}


# A usable entry for <id>, refused at <first> for a full Mac, which a test
# then damages.
good_entry() {  # <home> <id> [first]
  mkdir -p "$1/state/start-queue"
  printf 'v=1\ntask=%s\nhome=%s\nspec=\nargv=["%s","%s","--mode","no-mistakes","--yolo","off"]\nstate=queued\nreason_kind=full\nreason=cpu-idle: 10%%\nfirst_refused_at=%s\nlast_try_at=1\nlast_sample_at=0\nsince_at=1\ntries=1\n' \
    "$2" "$1" "$2" "$CASE_DIR/project" "${3:-1}" > "$1/state/start-queue/$2.entry"
}

sum_of() { cksum < "$1" 2>/dev/null | awk '{print $1}'; }
told() { grep -c "queued-start $1 $2" "$H/state/.wake-queue" 2>/dev/null || true; }

# Table row "Queue entry file damaged, null or truncated": never started,
# claimed, settled or counted ahead of another, and reported once.
test_a_damaged_entry_is_never_started_and_reported_once() {
  local id out before idle
  make_case damaged d1 d2 d3 d4 d5 d6 d7 d8 d9 w1
  sample "$H" 10
  for id in d1 d2 d3 d4 d5 d6 d7 d8 d9; do good_entry "$H" "$id"; done
  : > "$H/state/start-queue/d1.entry"                                     # empty
  printf 'null' > "$H/state/start-queue/d2.entry"                         # null
  printf 'v=1\ntask=d3\nsta' > "$H/state/start-queue/d3.entry"            # truncated
  sed -i.bak '/^v=/d' "$H/state/start-queue/d4.entry"                      # no version
  sed -i.bak 's/^task=.*/task=other/' "$H/state/start-queue/d5.entry"      # task not its name
  sed -i.bak 's/^state=.*/state=dancing/' "$H/state/start-queue/d6.entry"  # unknown state
  sed -i.bak 's/^argv=.*/argv=[1,2]/' "$H/state/start-queue/d7.entry"      # argv not strings
  sed -i.bak 's/^first_refused_at=.*/first_refused_at=soon/' "$H/state/start-queue/d8.entry"
  sed -i.bak 's/^tries=.*/tries=many/' "$H/state/start-queue/d9.entry"     # a timing field not a number
  rm -f "$H/state/start-queue/"*.bak
  for id in d1 d2 d3 d4 d5 d6 d7 d8 d9; do printf '%s %s\n' "$id" "$(sum_of "$H/state/start-queue/$id.entry")"; done > "$CASE_DIR/before"
  spawn_task "$H" w1 >/dev/null
  assert_equals queued "$(field "$H" w1 state)" "a usable entry is queued behind the damaged ones"
  in_case "$H" "$QUEUE" ahead w1 >/dev/null && fail "a damaged entry was counted ahead of a usable one"
  sleep 1; sample "$H" 40
  tick "$H" w1
  tick "$H" w1
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(starts)" "only the usable entry starts"
  assert_present "$H/state/w1.meta" "the usable entry started"
  for id in d1 d2 d3 d4 d5 d6 d7 d8 d9; do
    assert_absent "$H/state/$id.meta" "damaged entry $id is never started"
    assert_absent "$H/state/start-queue/$id.claim" "or claimed"
    assert_equals 1 "$(told "$id" unreadable)" "damaged entry $id is reported once over three passes"
  done
  assert_contains "$(grep 'queued-start d3 unreadable' "$H/state/.wake-queue")" "its state '' is not queued" "with why it cannot be used"
  assert_contains "$(grep 'queued-start d2 unreadable' "$H/state/.wake-queue")" "no v=1 line" "a null entry says so"
  assert_contains "$(grep 'queued-start d7 unreadable' "$H/state/.wake-queue")" "argv" "naming the field"
  for id in d1 d2 d3 d4 d5 d6 d7 d8 d9; do printf '%s %s\n' "$id" "$(sum_of "$H/state/start-queue/$id.entry")"; done > "$CASE_DIR/after"
  assert_equals "$(cat "$CASE_DIR/before")" "$(cat "$CASE_DIR/after")" "no damaged entry was changed"
  # A later dispatch of the same task, on a full Mac or with room, starts
  # nothing and never writes a fresh entry over it.
  for idle in 10 40; do
    sample "$H" "$idle"
    before=$(sum_of "$H/state/start-queue/d3.entry")
    out=$(spawn_task "$H" d3)
    assert_contains "$out" "rc=1" "a dispatch over a damaged entry refuses (idle $idle)"
    assert_contains "$out" "start-queue entry cannot be used" "and says why (idle $idle)"
    assert_absent "$H/state/d3.meta" "and starts nothing (idle $idle)"
    assert_equals "$before" "$(sum_of "$H/state/start-queue/d3.entry")" "the damaged entry is left as it was (idle $idle)"
    assert_equals 1 "$(told d3 unreadable)" "and is still reported only once (idle $idle)"
  done
  # A new damage is a new fact: reported once more.
  printf 'v=1\ntask=d3\nst' > "$H/state/start-queue/d3.entry"
  tick "$H"
  assert_equals 2 "$(told d3 unreadable)" "a different damage is reported once"
  pass "a damaged, null or truncated entry is never started, written over or counted ahead, and is reported once"
}

# Table row "GitHub label or body read blocks, fails or is missing", and
# review round 1's findings 1 and 4. A queued start reads the spec's label and
# body (and the Bridge's sign-offs) before it takes any lock, each read bounded
# at 20 s; a read that times out, fails, comes back empty, lacks the build label
# or whose sign-offs cannot be read starts nothing and waits with its own
# reason, reported once; there is one read per entry per 300 s, the review
# turn's holder included.
spec_read_case() {  # <name>: plan_case with a stand-in tracker whose answer is <case>/gh.mode
  local projlock
  plan_case "$1"
  jq -c '.labels = [{name: "spec"}]' "$CASE_DIR/issue.json" > "$CASE_DIR/issue-nolabel.json"
  jq -c '.body += "\nOne more line.\n"' "$CASE_DIR/issue.json" > "$CASE_DIR/issue-changed.json"
  # shellcheck disable=SC2016 # the library runs inside the quoted script
  projlock=$(in_case "$H" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$CASE_DIR/project") \
    || fail "no project lock path"
  # Each call notes any of the three locks a queued start takes that is held
  # while it reads: the lane admission lock, this home's task set, the project's.
  cat > "$CASE_DIR/gh" <<SH
#!/usr/bin/env bash
held=
for l in "$H/state/.lane-admission.lock" "$H/state/.task-set.lock" "$projlock"; do [ ! -e "\$l" ] || held="\$held \${l##*/}"; done
echo "call\${held:+ held:\$held}" >> "$CASE_DIR/gh.calls"
case "\$(cat "$CASE_DIR/gh.mode" 2>/dev/null)" in
  hang) echo "\$\$" >> "$CASE_DIR/sleep.pids"; exec sleep 3019 ;;
  error) echo "HTTP 502: bad gateway" >&2; exit 1 ;;
  empty) exit 0 ;;
  nolabel) cat "$CASE_DIR/issue-nolabel.json" ;;
  changed) cat "$CASE_DIR/issue-changed.json" ;;
  *) cat "$CASE_DIR/issue.json" ;;
esac
SH
  chmod +x "$CASE_DIR/gh"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model claude-opus-5-5 --effort high >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the deferred spec build is queued"
  : > "$CASE_DIR/gh.calls"
  sleep 1; sample "$H" 40
}

calls() { grep -c '^call' "$CASE_DIR/gh.calls" 2>/dev/null || true; }
held_calls() { grep -c 'held:' "$CASE_DIR/gh.calls" "$CASE_DIR/curl.calls" 2>/dev/null | awk -F: '{ n += $NF } END { print n + 0 }'; }

test_a_failed_or_missing_spec_read_launches_nothing_and_waits() {
  local mode t0 t1 mate out want i
  # A read that hangs is cut off at its 20 s bound, and holds no lock while it
  # hangs, so a start by hand in another home goes ahead at once.
  spec_read_case spec-hang
  mate="$CASE_DIR/mate"
  make_mate "$H" "$mate" m1
  printf 'hang\n' > "$CASE_DIR/gh.mode"
  t0=$(date +%s)
  in_case "$H" "$QUEUE" tick &
  wait_for_file "$CASE_DIR/gh.calls"
  i=0; while [ "$i" -lt 100 ] && [ "$(calls)" -lt 1 ]; do sleep 0.1; i=$((i + 1)); done
  fm_git_init_commit "$CASE_DIR/project2" >/dev/null
  fm_git_add_origin "$CASE_DIR/project2" "$CASE_DIR/project2.origin.git" >/dev/null
  git -C "$CASE_DIR/project2" worktree add --quiet -b wt-m1 "$CASE_DIR/wt-m1"
  printf '%s\n' "$CASE_DIR/wt-m1" > "$CASE_DIR/panes/m1"
  printf 'm1\n' > "$CASE_DIR/panes/next"
  out=$(in_case "$mate" "$ROOT/bin/fm-spawn.sh" m1 "$CASE_DIR/project2" --mode no-mistakes --yolo off 2>&1; echo "rc=$?")
  t1=$(date +%s)
  assert_contains "$out" "rc=0" "a start by hand goes ahead while the queued start's read hangs: $out"
  [ $((t1 - t0)) -lt 15 ] || fail "the start by hand waited $((t1 - t0)) s behind the hung read"
  settled "$H"
  t1=$(date +%s)
  stop_saved_sleeps
  [ $((t1 - t0)) -ge 18 ] && [ $((t1 - t0)) -le 60 ] || fail "the hung read was cut off after $((t1 - t0)) s, not about 20 s"
  printf '# hung read cut off after %s s; the hand start was not held\n' "$((t1 - t0))"
  assert_equals 0 "$(held_calls)" "no lock was held across the read"
  assert_equals queued "$(field "$H" w1 state)" "a hung read leaves the entry queued"
  assert_equals spec "$(field "$H" w1 reason_kind)" "as a spec wait"
  assert_equals "spec read timed out after 20 s" "$(field "$H" w1 reason)" "with its own reason"
  assert_absent "$H/state/w1.meta" "and launches nothing"
  assert_equals 1 "$(starts)" "only the hand start started"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "no failure is reported"
  assert_equals 1 "$(told w1 waits)" "the reason is reported once"
  for mode in error empty nolabel; do
    spec_read_case "spec-$mode"
    printf '%s\n' "$mode" > "$CASE_DIR/gh.mode"
    tick "$H" w1
    assert_equals 1 "$(calls)" "$mode: the spec is read once for this start"
    assert_equals 0 "$(held_calls)" "$mode: with no lock held"
    assert_absent "$H/state/w1.meta" "$mode: nothing is launched"
    assert_equals 0 "$(starts)" "$mode: nothing starts"
    assert_equals queued "$(field "$H" w1 state)" "$mode: the entry stays queued"
    assert_equals spec "$(field "$H" w1 reason_kind)" "$mode: as a spec wait"
    case "$mode" in
      error) want="spec read failed (exit 1: HTTP 502: bad gateway)" ;;
      empty) want="spec read came back empty" ;;
      nolabel) want="label missing: acme/widgets#9 does not carry its build label" ;;
    esac
    assert_equals "$want" "$(field "$H" w1 reason)" "$mode: with its own reason"
    assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start w1 failed" "$mode: no failure is reported"
    assert_equals 1 "$(told w1 waits)" "$mode: the reason is reported once"
    # No read again inside 300 s, whatever the room sample says, and not for
    # the review turn's holder either.
    sleep 1; sample "$H" 40
    tick "$H" w1
    mkdir -p "$H/state/review-turns"
    printf 'turn_id=t1\nhome=%s\ntask=w1\nwait=x\ngranted_at=1\nends_at=%s\n' "$(cd "$H" && pwd -P)" "$(( $(date +%s) + 60 ))" \
      > "$H/state/review-turns/turn"
    tick "$H" w1
    rm -f "$H/state/review-turns/turn"
    assert_equals 1 "$(calls)" "$mode: one read per 300 s, the turn's holder included"
    # The next due pass reads again, fresh; the same reason is not reported twice.
    FM_START_QUEUE_SPEC_EVERY=0 tick "$H" w1
    assert_equals 2 "$(calls)" "$mode: the next due pass reads again"
    assert_equals 1 "$(told w1 waits)" "$mode: the same reason is still reported once"
    assert_equals 0 "$(starts)" "$mode: and still starts nothing"
  done
  # The read answers with the label back: it starts once, reading under no lock.
  printf 'ok\n' > "$CASE_DIR/gh.mode"
  FM_START_QUEUE_SPEC_EVERY=0 tick "$H" w1
  assert_present "$H/state/w1.meta" "a fresh read that holds starts it"
  assert_equals 1 "$(starts)" "once"
  assert_equals 0 "$(held_calls)" "and no read was made under a lock"
  pass "a spec read that hangs, fails, comes back empty or lacks the build label holds no lock, starts nothing, waits with its own reason, is reported once, and is read once per 300 s"
}

# The sha256 a sign-off names for <issue.json>'s body: CRLF made LF, then UTF-8.
signed_sha() { jq -j .body "$1" | perl -0777 -pe 's/\r\n/\n/g' | shasum -a 256 | awk '{print $1}'; }

# A stand-in Bridge for the sign-off read, answering as <case>/curl.mode says.
bridge_case() {  # <name>
  spec_read_case "$1"
  printf 'url=http://bridge.test\n' > "$H/config/bridge-chat"
  cat > "$FAKEBIN/curl" <<SH
#!/usr/bin/env bash
held=
for l in "$H/state/.lane-admission.lock" "$H/state/.task-set.lock"; do [ ! -e "\$l" ] || held="\$held \${l##*/}"; done
echo "call \$*\${held:+ held:\$held}" >> "$CASE_DIR/curl.calls"
case "\$(cat "$CASE_DIR/curl.mode" 2>/dev/null)" in
  hang) echo "\$\$" >> "$CASE_DIR/sleep.pids"; exec sleep 3020 ;;
  fail) echo "curl: (22) The requested URL returned error: 503" >&2; exit 22 ;;
  emptyreply) exit 0 ;;
  notlist) echo '{"data":{"bodySha256":"x"}}' ;;
  none) echo '{"data":[]}' ;;
  *) cat "$CASE_DIR/signoffs.json" ;;
esac
SH
  chmod +x "$FAKEBIN/curl"
  : > "$CASE_DIR/curl.calls"
}

# Review round 1, finding 1: a queued spec build starts only on the body it
# was queued with, and only on a body its sign-offs name when it has any.
test_a_queued_spec_build_starts_only_on_its_signed_body() {
  local sha mode want
  # Body changed since it was queued: never starts, fails, told once with both hashes.
  spec_read_case body-changed
  sha=$(field "$H" w1 body_sha)
  assert_equals "$(signed_sha "$CASE_DIR/issue.json")" "$sha" "the refused spawn kept the hash of the body it read"
  printf 'changed\n' > "$CASE_DIR/gh.mode"
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a body changed since it was queued ends the entry"
  assert_contains "$(field "$H" w1 error)" "queued with body sha256 $sha, read $(signed_sha "$CASE_DIR/issue-changed.json")" "naming both hashes"
  assert_absent "$H/state/w1.meta" "and starts nothing"
  assert_equals 0 "$(starts)" "nothing starts"
  assert_equals 1 "$(grep -c 'queued-start w1 failed: the spec acme/widgets#9.s body changed' "$H/state/.wake-queue")" "the owning mate is told once"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 1 "$(calls)" "it is never read or tried again"
  assert_equals 0 "$(starts)" "and never starts"
  # A body with CRLF line ends, signed as the Bridge hashes it, starts once.
  bridge_case signed-crlf
  jq -c '.body = (.body | gsub("\n"; "\r\n"))' "$CASE_DIR/issue.json" > "$CASE_DIR/issue.crlf" && mv "$CASE_DIR/issue.crlf" "$CASE_DIR/issue.json"
  in_case "$H" "$QUEUE" drop w1 >/dev/null
  sample "$H" 10
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex >/dev/null 2>&1
  : > "$CASE_DIR/gh.calls"
  sha=$(signed_sha "$CASE_DIR/issue.json")
  assert_equals "$sha" "$(field "$H" w1 body_sha)" "the hash is of the body with CRLF made LF"
  jq -cn --arg s "$sha" '{data: [{bodySha256: "0000000000000000000000000000000000000000000000000000000000000000"}, {bodySha256: $s}]}' > "$CASE_DIR/signoffs.json"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_present "$H/state/w1.meta" "a body in its sign-off set starts"
  assert_equals 1 "$(starts)" "once"
  assert_equals "spec_body_sha256=$sha" "$(grep '^spec_body_sha256=' "$H/state/w1.meta")" "with the checked body's hash in the task record"
  assert_contains "$(cat "$CASE_DIR/curl.calls")" "/api/signoffs?repo=acme%2Fwidgets&number=9" "read from the Bridge's sign-off record for the spec"
  assert_equals 0 "$(held_calls)" "with no lock held"
  # Sign-offs that do not name this body: fails, told once with both sides.
  bridge_case unsigned
  jq -cn '{data: [{bodySha256: "1111111111111111111111111111111111111111111111111111111111111111"}]}' > "$CASE_DIR/signoffs.json"
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a body its sign-offs do not name ends the entry"
  assert_contains "$(field "$H" w1 error)" "read body sha256 $(signed_sha "$CASE_DIR/issue.json"); signed 1111" "naming both"
  assert_equals 0 "$(starts)" "and starts nothing"
  assert_equals 1 "$(grep -c 'queued-start w1 failed: the spec acme/widgets#9.s body is not one its sign-offs name' "$H/state/.wake-queue")" "told once"
  # An empty sign-off record leaves only the saved-hash check: it starts.
  bridge_case nosignoffs
  printf 'none\n' > "$CASE_DIR/curl.mode"
  tick "$H" w1
  assert_present "$H/state/w1.meta" "with no sign-off at all the saved hash alone decides"
  # A sign-off read that cannot be read starts nothing and waits with its reason.
  for mode in fail emptyreply notlist hang; do
    bridge_case "signoffs-$mode"
    printf '%s\n' "$mode" > "$CASE_DIR/curl.mode"
    tick "$H" w1
    stop_saved_sleeps
    case "$mode" in
      fail) want="sign-offs unreadable: failed (exit 22: curl: (22) The requested URL returned error: 503)" ;;
      emptyreply) want="sign-offs unreadable: empty reply" ;;
      notlist) want="sign-offs unreadable: not a list of sign-offs" ;;
      hang) want="sign-offs unreadable: timed out after 20 s" ;;
    esac
    assert_equals queued "$(field "$H" w1 state)" "$mode: the entry stays queued"
    assert_equals spec "$(field "$H" w1 reason_kind)" "$mode: as a spec wait"
    assert_equals "$want" "$(field "$H" w1 reason)" "$mode: with its own reason"
    assert_equals 0 "$(starts)" "$mode: nothing starts"
    assert_equals 1 "$(told w1 waits)" "$mode: reported once"
    assert_equals 0 "$(held_calls)" "$mode: with no lock held"
  done
  pass "a queued spec build starts only on the body it was queued with and, when its spec has sign-offs, on a signed body"
}

# A Bridge note delivered to <home> through the note path, as the Bridge does.
bridge_note() {  # <home> <message-id> <text>
  local json
  json=$(jq -cn --arg b "$3" --arg id "$2" '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: "bridge", body: $b}')
  in_case "$1" "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$2" "$json" >/dev/null 2>&1 \
    || fail "the Bridge note '$3' was not handled"
}

# Review round 1, finding 3: a repeated receipt of the same release in the same
# home - the same dispatch twice in a row, six notes at once, one replayed
# after a restart, the same Bridge move note twice through the note path -
# changes nothing at all; one after the start, over a damaged entry, after a
# Hold or after an uncertain start makes no entry and starts nothing; only an
# entry that ended failed and was reported lets a later dispatch make a new one.
test_a_repeated_receipt_makes_one_entry_and_at_most_one_start() {
  local out before i
  make_case receipts w1 w2 w3 w4 w5 w6
  write_brief "$H" w1 acme/widgets#9
  sample "$H" 10
  # Twice in a row.
  spawn_task "$H" w1 >/dev/null
  before=$(cat "$H/state/start-queue/w1.entry")
  sleep 1
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "already in the start queue (entry w1, state queued)" "a second dispatch is answered with the entry's id and state"
  assert_equals "$before" "$(cat "$H/state/start-queue/w1.entry")" "twice in a row: the entry is byte for byte the same"
  # The same Bridge move note twice, through the note path.
  bridge_note "$H" 101 "sooner acme/widgets#9 move mv-r1"
  bridge_note "$H" 101 "sooner acme/widgets#9 move mv-r1"
  bridge_note "$H" 102 "sooner acme/widgets#9 move mv-r1"
  in_case "$H" "$ROOT/bin/fm-moves.sh" list 2>/dev/null | grep -q mv-r1 || fail "the Bridge note was not taken in"
  assert_equals "$before" "$(cat "$H/state/start-queue/w1.entry")" "a Bridge move note, repeated, changes nothing in the entry"
  # Six receipts at once.
  for i in 1 2 3 4 5 6; do
    in_case "$H" "$QUEUE" note w2 full "cpu-idle: 10%" -- w2 "$CASE_DIR/project" --mode no-mistakes --yolo off >/dev/null &
  done
  wait
  assert_equals 2 "$(entries "$H")" "six at once: one entry for w2"
  assert_equals 1 "$(field "$H" w2 tries)" "the five that found it changed nothing"
  [ -z "$(find "$H/state/start-queue" -name '*.tmp.*')" ] || fail "a receipt left a partial write"
  # Replayed after a restart: the entry is on disk, so the replay finds it.
  out=$(spawn_task "$H" w1)
  assert_equals "$before" "$(cat "$H/state/start-queue/w1.entry")" "a replay after a restart changes nothing"
  # After the start.
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_present "$H/state/w1.meta" "w1 starts"
  sample "$H" 10
  out=$(spawn_task "$H" w1)
  assert_absent "$H/state/start-queue/w1.entry" "a receipt after the start makes no entry: $out"
  # Over a damaged entry.
  good_entry "$H" w3
  printf 'v=1\ntask=w3\nsta' > "$H/state/start-queue/w3.entry"
  before=$(sum_of "$H/state/start-queue/w3.entry")
  out=$(spawn_task "$H" w3)
  assert_contains "$out" "start-queue entry cannot be used" "a receipt over a damaged entry starts nothing"
  assert_equals "$before" "$(sum_of "$H/state/start-queue/w3.entry")" "and writes nothing over it"
  assert_equals 1 "$(told w3 unreadable)" "it is reported once"
  # After a Hold.
  in_case "$H" "$ROOT/bin/fm-captain-hold.sh" hold w4 --reason "not today" >/dev/null 2>&1 || fail "the hold failed"
  out=$(spawn_task "$H" w4)
  assert_absent "$H/state/start-queue/w4.entry" "a receipt after a Hold makes no entry"
  # After an uncertain start: nothing is queued or started, even with room.
  good_entry "$H" w5
  sed -i.bak -e 's/^state=.*/state=failed/' "$H/state/start-queue/w5.entry" && rm -f "$H/state/start-queue/w5.entry.bak"
  printf 'error=start uncertain: the start was cut off after it began creating its endpoint\n' >> "$H/state/start-queue/w5.entry"
  before=$(sum_of "$H/state/start-queue/w5.entry")
  out=$(spawn_task "$H" w5)
  assert_contains "$out" "rc=1" "a dispatch on a full Mac after an uncertain start refuses"
  assert_contains "$out" "is uncertain" "naming the uncertain start"
  sample "$H" 40
  out=$(spawn_task "$H" w5)
  assert_contains "$out" "rc=1" "a dispatch with room refuses"
  assert_contains "$out" "is uncertain" "naming the uncertain start"
  assert_absent "$H/state/w5.meta" "and starts nothing"
  assert_equals "$before" "$(sum_of "$H/state/start-queue/w5.entry")" "the uncertain entry is left for firstmate"
  # An entry that ended failed and was reported: a later dispatch makes a new one.
  good_entry "$H" w6
  sed -i.bak -e 's/^state=.*/state=failed/' -e 's/^first_refused_at=.*/first_refused_at=5/' "$H/state/start-queue/w6.entry" \
    && rm -f "$H/state/start-queue/w6.entry.bak"
  printf 'error=error: the project directory is gone\n' >> "$H/state/start-queue/w6.entry"
  sample "$H" 10
  spawn_task "$H" w6 >/dev/null
  assert_equals queued "$(field "$H" w6 state)" "only a failed, reported entry is replaced by a new dispatch"
  [ "$(field "$H" w6 first_refused_at)" -gt 5 ] || fail "the new entry kept the failed one's place"
  assert_equals 1 "$(starts)" "one start in all: w1"
  pass "a repeated receipt, dispatch or Bridge note, changes nothing, and makes one entry and at most one start"
}

# Review round 1, finding 3: the entry keeps no account, model or effort; the
# start resolves them afresh under the spawn's locks, so an explicit account
# from the first dispatch is never replayed when the choice changed since.
test_an_explicit_account_from_the_first_dispatch_is_never_replayed() {
  local a b out
  make_case account w1
  # Claude workers here, whose account list may name a default.
  printf 'claude\n' > "$H/config/crew-harness"
  fm_fake_exit0 "$FAKEBIN" claude
  a="$CASE_DIR/claude-a"; b="$CASE_DIR/claude-b"
  mkdir -p "$a" "$b"
  printf '{}\n' > "$a/.credentials.json"; printf '{}\n' > "$b/.credentials.json"
  printf 'default %s\n%s\n' "$a" "$b" > "$H/config/claude-accounts"
  sample "$H" 10
  pane_for w1
  out=$(in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --account "$a" --effort low 2>&1)
  assert_equals queued "$(field "$H" w1 state)" "the dispatch naming account A is queued: $out"
  assert_not_contains "$(field "$H" w1 argv)" "--account" "its entry keeps no account"
  assert_not_contains "$(field "$H" w1 argv)" "$a" "nor the account's entry"
  assert_not_contains "$(field "$H" w1 argv)" "--effort" "nor an effort"
  # The choice changes before the start: this home's default is now B.
  printf '%s\ndefault %s\n' "$a" "$b" > "$H/config/claude-accounts"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_present "$H/state/w1.meta" "it starts: $(field "$H" w1 error)"
  assert_equals "$b" "$(sed -n 's/^account=//p' "$H/state/w1.meta")" "on the account chosen at the start, recorded, not the first dispatch's"
  assert_equals low "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "and the effort the dispatch named, kept apart from the account"
  pass "an explicit account from the first dispatch is never replayed: the start resolves and records the current choice"
}

# Review round 1, finding 2: a task record that exists but is empty,
# truncated or unreadable is never proof of a start, at the queue's pass and
# when it settles a cut-off start: the entry ends as an uncertain start, is not
# marked started or retried, and is reported once.
test_a_damaged_task_record_is_uncertain_never_a_start() {
  local id out
  make_case damaged-record w1 w2 w3
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  spawn_task "$H" w2 >/dev/null
  : > "$H/state/w1.meta"                                  # empty
  printf 'endpoint_task_id=w2\n' > "$H/state/w2.meta"     # truncated
  sleep 1; sample "$H" 40
  tick "$H"
  sleep 1; sample "$H" 40
  tick "$H"
  for id in w1 w2; do
    assert_equals failed "$(field "$H" "$id" state)" "a damaged record of $id is not taken as a start"
    assert_contains "$(field "$H" "$id" error)" "start uncertain: its task record cannot be read" "$id says why"
    assert_absent "$H/state/start-queue/done/$id.entry" "$id is not marked started"
    assert_equals 1 "$(grep -c "queued-start $id failed: start uncertain" "$H/state/.wake-queue")" "$id is reported once over two passes"
    out=$(spawn_task "$H" "$id")
    assert_contains "$out" "rc=1" "a dispatch of $id after it refuses"
  done
  assert_contains "$(field "$H" w1 error)" "it is empty" "the empty record is named"
  assert_contains "$(field "$H" w2 error)" "no window= or harness= line" "the truncated record is named"
  # A cut-off start settled with a damaged record newer than its claim.
  sample "$H" 10
  spawn_task "$H" w3 >/dev/null
  crashed_entry "$H" w3 $(( $(date +%s) - 60 ))
  printf 'window=\n' > "$H/state/w3.meta"
  sleep 1; sample "$H" 40
  tick "$H"
  tick "$H"
  assert_equals failed "$(field "$H" w3 state)" "a cut-off start with a damaged record is not settled as started"
  assert_contains "$(field "$H" w3 error)" "start uncertain: its task record cannot be read" "and says why"
  assert_equals 1 "$(grep -c 'queued-start w3 failed: start uncertain' "$H/state/.wake-queue")" "reported once"
  assert_equals 0 "$(starts)" "nothing is started on a damaged record"
  pass "a damaged or unreadable task record is an uncertain start, never proof of one, and is reported once"
}

# Quick check, item 2: an actual restart of the watcher (killed outright, then
# started again) keeps the entry and the new watcher starts it once within 30 s
# of fresh room; only approved, prepared work is queued.
test_an_actual_restart_keeps_the_entry_and_only_prepared_work_is_queued() {
  local wpid i t0 t1 out
  make_case restart w1 w2 w3
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  pane_for w1
  touch "$H/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$H/state"
  in_case "$H" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
  wpid=$!
  sleep 3
  kill -9 "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  assert_equals queued "$(field "$H" w1 state)" "the entry survives its watcher being killed"
  in_case "$H" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
  wpid=$!
  sleep 2
  sample "$H" 40
  t0=$(date +%s)
  i=0
  while [ "$i" -lt 400 ] && [ ! -f "$H/state/w1.meta" ]; do sleep 0.1; i=$((i + 1)); done
  t1=$(date +%s)
  settled "$H"
  in_case "$H" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  assert_present "$H/state/w1.meta" "the restarted watcher starts the queued work"
  [ $((t1 - t0)) -le 30 ] || fail "the restarted watcher started it $((t1 - t0)) s after fresh room"
  assert_equals 1 "$(starts)" "once"
  # Work whose dispatch record is missing is not prepared: refused, not queued.
  sample "$H" 10
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x"}}\n' > "$H/config/crew-dispatch.json"
  pane_for w2
  out=$(in_case "$H" "$ROOT/bin/fm-spawn.sh" w2 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x 2>&1; echo "rc=$?")
  assert_contains "$out" "no recorded dispatch resolution" "work with no dispatch record is refused"
  assert_absent "$H/state/start-queue/w2.entry" "and never queued"
  rm -f "$H/config/crew-dispatch.json"
  pass "an actual restart keeps the entry, the new watcher starts it once within 30 s, and only approved, prepared work is queued"
}

# Hold the lane admission lock, start a tick, and wait until its spawn waits
# for that lock.
start_under_held_lock() {  # <task>
  hold_lane_lock "$H" "$CASE_DIR/release"
  wait_for_file "$H/state/.lane-admission.lock.held"
  in_case "$H" "$QUEUE" tick
  wait_for_file "$H/state/start-queue/$1.claim/spawn-pid"
  sleep 2
}
release_held_lock() {
  : > "$CASE_DIR/release"
  local j=0
  while [ "$j" -lt 50 ] && [ -e "$H/state/.lane-admission.lock" ]; do sleep 0.1; j=$((j + 1)); done
  rm -f "$CASE_DIR/release" "$H/state/.lane-admission.lock.held"
  settled "$H"
}

# Quick check, item 2, and finding 4: under its locks the start rechecks that
# the entry is still claimed by this attempt, its priority and the review turn,
# each changed while it waited for the lane admission lock; the task's
# authorization (its dispatch record) is read again at the start.
test_the_start_rechecks_claim_priority_turn_and_authorization() {
  make_case recheck-claim w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  start_under_held_lock w1
  printf 'w1:1\n' > "$H/state/start-queue/w1.claim/token"
  release_held_lock
  assert_equals 0 "$(starts)" "a start whose claim changed while it waited starts nothing"
  assert_contains "$(field "$H" w1 error)" "no longer claimed by this start" "and says so"
  # Priority: an entry given a Sooner while it waited goes first.
  make_case recheck-priority w1 w2
  write_brief "$H" w1 acme/widgets#1
  write_brief "$H" w2 acme/widgets#2
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  start_under_held_lock w1
  in_case "$H" "$ROOT/bin/fm-moves.sh" record mv-p sooner acme/widgets#2 >/dev/null || fail "sooner not recorded"
  release_held_lock
  assert_equals 0 "$(starts)" "w1 does not start once w2 must go first"
  assert_equals priority "$(field "$H" w1 reason_kind)" "w1 waits as a priority wait"
  assert_contains "$(field "$H" w1 reason)" "w2 goes first" "naming what goes first"
  # The review turn: a turn granted to another entry while it waited.
  make_case recheck-turn w1 w2
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null; sleep 1
  spawn_task "$H" w2 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  start_under_held_lock w1
  mkdir -p "$H/state/review-turns"
  printf 'turn_id=t1\nhome=%s\ntask=w2\nwait=x\ngranted_at=1\nends_at=%s\n' "$(cd "$H" && pwd -P)" "$(( $(date +%s) + 60 ))" \
    > "$H/state/review-turns/turn"
  release_held_lock
  assert_absent "$H/state/w1.meta" "w1 does not take the opening the turn gives w2"
  assert_equals priority "$(field "$H" w1 reason_kind)" "w1 waits"
  assert_contains "$(field "$H" w1 reason)" "w2 goes first" "behind the turn's holder"
  # Authorization: the dispatch record withdrawn after it was queued.
  make_case recheck-authorization w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"clear","profile":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x --effort high >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "w1 is queued"
  rm -f "$H/data/w1/dispatch-resolution.json"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals 0 "$(starts)" "a start whose dispatch record was withdrawn starts nothing"
  assert_contains "$(field "$H" w1 error)" "no recorded dispatch resolution" "naming the missing record"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed:" "and the owning mate is told"
  pass "the start rechecks its claim, its priority and the review turn under the lock, and its authorization at the start"
}

# Quick check, item 2: the start resolves and records the worker choice: the
# builder's model and effort for a build that is not session by session, the
# dispatch record's clear selection for a task that is not a spec build, and
# a refusal, naming the fact, where nothing names the choice.
test_the_start_resolves_and_records_the_worker_choice_without_fallback() {
  local a b
  plan_case choice-build
  jq -c '.body = "Build shape: one session - routine: plain\nModels: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium\n\n### Done when\n\n1. It works.\n"' \
    "$CASE_DIR/issue.json" > "$CASE_DIR/issue.tmp" && mv "$CASE_DIR/issue.tmp" "$CASE_DIR/issue.json"
  printf '{"rules":[{"use":{"harness":"codex","model":"claude-sonnet-5-5"}}],"default":{"harness":"codex","model":"claude-opus-5-5"}}\n' > "$H/config/crew-dispatch.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model claude-opus-5-5 --effort high >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the build is queued"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals claude-sonnet-5-5 "$(sed -n 's/^model=//p' "$H/state/w1.meta")" "a one-session build starts on the builder's model, recorded"
  assert_equals medium "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "at the spec's build effort, recorded"
  # Not a spec build: the dispatch record's clear selection.
  make_case choice-record w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"clear","profile":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x --effort high >/dev/null 2>&1
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals gpt-x "$(sed -n 's/^model=//p' "$H/state/w1.meta")" "a task that is not a spec build starts on its recorded selection"
  assert_equals high "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "with its effort, recorded"
  # A dispatch record that is not a clear selection, and no Models line: fails.
  make_case choice-unclear w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"ambiguous"}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the task is queued"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "with nothing naming its model it fails rather than falling back"
  assert_contains "$(field "$H" w1 error)" "is not a clear selection (ambiguous), and the refused dispatch named no model" "naming the fact"
  assert_equals 0 "$(starts)" "and starts nothing"
  # An account list that needs a named account: fails, never replaying the first one.
  make_case choice-account w1
  a="$CASE_DIR/codex-a"; b="$CASE_DIR/codex-b"
  mkdir -p "$a" "$b"; printf '{}\n' > "$a/auth.json"; printf '{}\n' > "$b/auth.json"
  printf '%s\n%s\n' "$a" "$b" > "$H/config/codex-accounts"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --account "$a" >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the task named with account A is queued"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "with no account named at the start it fails"
  assert_contains "$(field "$H" w1 error)" "must name one with --account" "naming the fact"
  assert_contains "$(cat "$H/state/.wake-queue")" "queued-start w1 failed: error: config/codex-accounts declares 2" "and the owning mate hears it"
  assert_equals 0 "$(starts)" "nothing starts on a replayed or guessed account"
  pass "the start resolves and records the worker choice, and refuses, naming the fact, where nothing names it"
}

# Quick check, item 2: waiting on a full Mac costs no model turn and no
# wake: the harness is never run and nothing reaches firstmate, while the
# watcher's queue tries at most once per sample.
test_waiting_runs_no_model_and_wakes_nobody() {
  local wpid i samples
  make_case nopoll w1
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/codex.calls"\nexit 0\n' "$CASE_DIR" > "$FAKEBIN/codex"
  chmod +x "$FAKEBIN/codex"
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  : > "$H/state/.wake-queue"
  touch "$H/config/quiet-empty-recovery"
  fm_test_track_watcher_state "$H/state"
  in_case "$H" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
  wpid=$!
  samples=0
  for i in 1 2 3 4 5 6; do sleep 2; sample "$H" 10; samples=$((samples + 1)); done
  sleep 2
  in_case "$H" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  assert_absent "$CASE_DIR/codex.calls" "no model was run while waiting"
  assert_not_contains "$(cat "$H/state/.wake-queue" 2>/dev/null)" "queued-start" "and nothing woke firstmate"
  [ "$(field "$H" w1 tries)" -le $((samples + 1)) ] || fail "tried $(field "$H" w1 tries) times over $samples samples: a busy loop"
  [ "$(field "$H" w1 tries)" -ge 2 ] || fail "the watcher never tried the entry on its fresh samples"
  assert_equals 0 "$(starts)" "and nothing started"
  pass "waiting on a full Mac runs no model and wakes nobody, one try per sample"
}

# Quick check, item 2: competing launch attempts - three ticks at once, a
# manual run of the same claim, a hand dispatch and a second spawn under the
# claim while the start is mid-launch - make one launch, and a crash after the
# spawn began its endpoint is settled as uncertain before any retry.
test_competing_launch_attempts_and_a_crash_after_spawn_start_it_once() {
  local out tok
  make_case compete w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  : > "$CASE_DIR/calls.log.hang"
  in_case "$H" "$QUEUE" tick & in_case "$H" "$QUEUE" tick & in_case "$H" "$QUEUE" tick &
  wait
  wait_for_file "$CASE_DIR/calls.log.hang-pid"
  in_case "$H" "$QUEUE" run w1 "$(field "$H" w1 last_sample_at)" >/dev/null 2>&1
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "rc=75" "a hand dispatch while the queue is mid-launch defers"
  assert_contains "$out" "start queue is starting task w1" "and says why"
  tok=$(cat "$H/state/start-queue/w1.claim/token")
  out=$(in_case "$H" env FM_START_QUEUE_CLAIM="$tok" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off 2>&1; echo "rc=$?")
  assert_contains "$out" "another spawn already holds the start queue's claim" "a second spawn under the same claim starts nothing"
  assert_equals 1 "$(starts)" "one launch so far"
  crash_start "$H" w1
  rm -f "$CASE_DIR/calls.log.hang"
  sleep 1; sample "$H" 40
  tick "$H" w1
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "the crash after the spawn is settled as uncertain"
  assert_contains "$(field "$H" w1 error)" "start uncertain" "and says so"
  out=$(spawn_task "$H" w1)
  assert_contains "$out" "rc=1" "a dispatch after it refuses until firstmate checks it"
  assert_equals 1 "$(starts)" "one launch in all"
  pass "competing launch attempts make one launch, and a crash after spawn is settled before any retry"
}

# Quick check, item 2: a start interrupted before it created anything (its
# run and spawn killed while the spawn waited for the lane admission lock) is
# settled first as nothing made, then started once.
test_an_interrupted_start_is_reconciled_before_any_retry() {
  local i
  make_case interrupted w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  sleep 1; sample "$H" 40
  pane_for w1
  hold_lane_lock "$H" "$CASE_DIR/release"
  wait_for_file "$H/state/.lane-admission.lock.held"
  in_case "$H" "$QUEUE" tick
  wait_for_file "$H/state/start-queue/w1.claim/spawn-pid"
  sleep 1
  crash_start "$H" w1
  : > "$CASE_DIR/release"
  i=0; while [ "$i" -lt 50 ] && [ -e "$H/state/.lane-admission.lock" ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals starting "$(field "$H" w1 state)" "the interrupted start is left mid-start"
  tick "$H" w1
  assert_equals queued "$(field "$H" w1 state)" "the next pass settles it first: nothing was made, so it waits again"
  assert_contains "$(field "$H" w1 reason)" "interrupted before it created anything" "and says so"
  assert_equals 0 "$(starts)" "nothing was started by the settling pass"
  i=0
  while [ "$i" -lt 6 ] && [ ! -f "$H/state/w1.meta" ]; do
    sleep 1; sample "$H" 40
    FM_START_QUEUE_BACKOFF=0 tick "$H" w1
    i=$((i + 1))
  done
  assert_present "$H/state/w1.meta" "then it starts: $(field "$H" w1 reason)"
  assert_equals 1 "$(starts)" "once"
  pass "an interrupted start is reconciled before any retry, then started once"
}

# Quick check, item 2: a real launch failure reaches the owning mate with the
# specific missing fact.
test_a_real_launch_failure_reaches_the_owning_mate_with_its_fact() {
  make_case real-failure w1
  sample "$H" 10
  spawn_task "$H" w1 >/dev/null
  mv "$CASE_DIR/project" "$CASE_DIR/project.gone"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a start whose project is gone fails"
  assert_contains "$(field "$H" w1 error)" "$CASE_DIR/project" "naming the project it could not find"
  assert_equals 1 "$(grep -c 'queued-start w1 failed:' "$H/state/.wake-queue")" "the owning mate hears it once"
  assert_contains "$(grep 'queued-start w1 failed:' "$H/state/.wake-queue")" "$CASE_DIR/project" "with the fact"
  mv "$CASE_DIR/project.gone" "$CASE_DIR/project"
  pass "a real launch failure reaches the owning mate once, with its specific fact"
}

# Ruling 43640: the entry keeps the refused dispatch's model and effort apart
# from its arguments, and a start takes, in order, the spec's Models line, a
# clear dispatch record, then that kept choice; the launch note says which.
test_the_start_takes_models_line_then_clear_record_then_the_kept_choice() {
  local out
  # An "off" record with a hand-picked model: starts once, on that model.
  make_case kept-off w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"off"}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-hand --effort low >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the dispatch is queued"
  assert_equals gpt-hand "$(field "$H" w1 kept_model)" "its model is kept apart"
  assert_equals low "$(field "$H" w1 kept_effort)" "with its effort"
  assert_not_contains "$(field "$H" w1 argv)" "gpt-hand" "and not in the replayed arguments"
  sleep 1; sample "$H" 40
  out=$(in_case "$H" env FM_START_QUEUE_SPAWN_SECS=900 "$QUEUE" tick --wait 2>&1)
  assert_equals gpt-hand "$(sed -n 's/^model=//p' "$H/state/w1.meta")" "an off record starts on the hand-picked model, recorded"
  assert_equals low "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "at its effort"
  assert_equals 1 "$(starts)" "once"
  # A clear record wins over the kept choice.
  make_case kept-clear w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"clear","profile":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x --effort high >/dev/null 2>&1
  sed -i.bak -e 's/^kept_model=.*/kept_model=gpt-other/' -e 's/^kept_effort=.*/kept_effort=low/' "$H/state/start-queue/w1.entry" && rm -f "$H/state/start-queue/w1.entry.bak"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals gpt-x "$(sed -n 's/^model=//p' "$H/state/w1.meta")" "a clear record wins over the kept model"
  assert_equals high "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "and the kept effort"
  # A Models line wins over both.
  plan_case kept-models
  printf '{"task":"w1","status":"clear","profile":{"harness":"codex","model":"gpt-x","effort":"low"}}\n' > "$H/data/w1/dispatch-resolution.json"
  printf '{"rules":[],"default":{"harness":"codex","model":"claude-opus-5-5"},"tiers":{"x":{"use":{"harness":"codex","model":"gpt-x"}}}}\n' > "$H/config/crew-dispatch.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x --effort low >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the spec build is queued"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals claude-opus-5-5 "$(sed -n 's/^model=//p' "$H/state/w1.meta")" "the Models line wins over the record and the kept choice"
  assert_equals high "$(sed -n 's/^effort=//p' "$H/state/w1.meta")" "with its effort"
  pass "a start takes the Models line, then a clear record, then the kept model and effort, and never an account"
}

# Ruling 43825: a clear dispatch record gives its harness as well as its model
# and effort; a queued start on another harness refuses, as a hand start does.
test_a_clear_record_on_another_harness_refuses_the_start() {
  make_case record-harness w1
  printf '{"rules":[],"default":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/config/crew-dispatch.json"
  printf '{"task":"w1","status":"clear","profile":{"harness":"codex","model":"gpt-x","effort":"high"}}\n' > "$H/data/w1/dispatch-resolution.json"
  sample "$H" 10
  pane_for w1
  in_case "$H" "$ROOT/bin/fm-spawn.sh" w1 "$CASE_DIR/project" --mode no-mistakes --yolo off --harness codex --model gpt-x --effort high >/dev/null 2>&1
  assert_equals queued "$(field "$H" w1 state)" "the dispatch is queued"
  printf '{"task":"w1","status":"clear","profile":{"harness":"claude","model":"gpt-x","effort":"high"}}\n' > "$H/data/w1/dispatch-resolution.json"
  sleep 1; sample "$H" 40
  tick "$H" w1
  assert_equals failed "$(field "$H" w1 state)" "a clear record on another harness refuses the start"
  assert_contains "$(field "$H" w1 error)" "selects harness claude, and this start would use codex" "and says so"
  assert_absent "$H/state/w1.meta" "nothing starts"
  assert_equals 0 "$(starts)" "nothing is launched"
  pass "a clear dispatch record gives its harness, and a queued start on another refuses"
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
  test_a_held_admission_or_pool_lock_waits_again \
  test_a_queued_start_meeting_a_busy_task_set_lock_stays_queued \
  test_the_review_turn_holder_is_tried_at_once \
  test_a_queued_review_meeting_a_held_lock_keeps_its_turn \
  test_a_started_task_is_not_queued_again \
  test_a_start_cut_off_at_each_boundary_is_never_doubled \
  test_a_stranded_claim_is_settled_and_a_new_tick_lock_is_kept \
  test_order_skips_held_waits_puts_the_turn_first_and_is_rechecked \
  test_a_future_sample_time_never_holds_the_queue \
  test_only_approved_work_is_queued_and_a_failed_write_is_said \
  test_a_queued_spec_build_launches_on_its_plan \
  test_the_watcher_skips_to_the_next_eligible_entry_and_rechecks_under_the_lock \
  test_a_damaged_entry_is_never_started_and_reported_once \
  test_a_failed_or_missing_spec_read_launches_nothing_and_waits \
  test_a_queued_spec_build_starts_only_on_its_signed_body \
  test_a_repeated_receipt_makes_one_entry_and_at_most_one_start \
  test_an_explicit_account_from_the_first_dispatch_is_never_replayed \
  test_a_damaged_task_record_is_uncertain_never_a_start \
  test_an_actual_restart_keeps_the_entry_and_only_prepared_work_is_queued \
  test_the_start_rechecks_claim_priority_turn_and_authorization \
  test_the_start_resolves_and_records_the_worker_choice_without_fallback \
  test_waiting_runs_no_model_and_wakes_nobody \
  test_competing_launch_attempts_and_a_crash_after_spawn_start_it_once \
  test_an_interrupted_start_is_reconciled_before_any_retry \
  test_a_real_launch_failure_reaches_the_owning_mate_with_its_fact \
  test_the_start_takes_models_line_then_clear_record_then_the_kept_choice \
  test_a_clear_record_on_another_harness_refuses_the_start
