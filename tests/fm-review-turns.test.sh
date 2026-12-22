#!/usr/bin/env bash
# Review turns (bin/fm-review-turn-lib.sh, wired into bin/fm-spawn.sh): a
# review that machine pressure turned away gets one turn before another home's
# fresh build. Every case runs real spawns in isolated temporary homes - one
# root home holding the switch and the lane admission lock, and local
# secondmate homes (alpha, beta, gamma) under it - with a fake terminal and
# worktree tool and a synthetic memory reading that the real
# `fm-capacity.sh --spawn-gate` judges against `min-mem-free 20`: 5% free is a
# full machine, 60% free is one opening, and every launch sets the reading back
# to 5%, so an opening admits exactly one worker. The clock is
# FM_REVIEW_TURNS_NOW (or a clock file); the yield timer is off except where a
# case measures it.
#
# The replay follows the observed overlap: a review of a pull request waited
# for capacity from 01:50:31 UTC and another team's fresh build started at
# 01:56:48 before it. Tasks carry neutral numbered ids; a review is known only
# by its brief's `Review of:` pull request URL, which the owning home's
# dispatch record resolves to the reviewed task.
# shellcheck disable=SC2016 # fake commands are written as single-quoted scripts.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
LIB="$ROOT/bin/fm-review-turn-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-turns)
DEFER_EXIT=75
T0=1797904231   # 2026-12-22T01:50:31Z, the review's first refusal
T1=$((T0 + 377)) # 2026-12-22T01:56:48Z, the fresh build's start
TURN=20          # the default turn-seconds
SLEEPERS="$TMP_ROOT/.sleepers"
REV=job-31       # alpha's review
REVD=job-30      # the work it reviews, with a ready pull request
BUILD=job-40     # beta's fresh build
PR_A=https://example.invalid/app/pull/1190

cleanup_sleepers() {
  local p
  [ -f "$SLEEPERS" ] || return 0
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$SLEEPERS"
  rm -f "$SLEEPERS"
}
trap 'cleanup_sleepers; fm_test_cleanup' EXIT

command -v tasks-axi >/dev/null 2>&1 || { printf '1..0 # skip tasks-axi is not installed\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf '1..0 # skip jq is not installed\n'; exit 0; }

# --- fixtures ---------------------------------------------------------------

write_brief() {  # <home> <id> [review-of] [extra text]
  mkdir -p "$1/data/$2"
  {
    printf '# Task\n\n## Captain%ss intent\n\nRun a short task.\n\n## Firstmate spec\n\n' "'"
    [ -z "${3:-}" ] || printf 'Review of: %s\n\n' "$3"
    printf 'Exercise review turns.%s\n\nDelivery contract: mode=no-mistakes\n' "${4:-}"
  } > "$1/data/$2/brief.md"
}

add_item() {  # <home> <id> [kind]
  tasks-axi add "$2" "item $2" --kind "${3:-ship}" --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1
}

# reviewed_work <home> <task> <pr>: a task with a ready pull request, known to
# its home's dispatch record.
reviewed_work() {
  printf 'kind=ship\npr=%s\n' "$3" > "$1/state/$2.meta"
  printf '{"event":"dispatch.outcome","task":"%s","pr":"%s"}\n' "$2" "$3" >> "$1/data/dispatch-record.jsonl"
}

record_live_watcher() {  # <home>
  local home=$1 pid identity
  sleep 600 >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >> "$SLEEPERS"
  identity=$(FM_STATE_OVERRIDE="$home/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid")
  mkdir -p "$home/state/.watch.lock"
  printf '%s\n' "$pid" > "$home/state/.watch.lock/pid"
  printf '%s\n' "$home" > "$home/state/.watch.lock/fm-home"
  printf '%s\n' "$ROOT/bin/fm-watch.sh" > "$home/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$home/state/.watch.lock/pid-identity"
  touch "$home/state/.last-watcher-beat"
}

# hold_lock <lockdir>: a live process holds the lock until release_lock.
hold_lock() {
  local ready="$1.ready"
  rm -f "$ready"
  FM_STATE_OVERRIDE="$(dirname "$1")" bash -c '. "$1"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 600' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$1" "$ready" >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$SLEEPERS"
  HELD_LOCK_PID=$!
  for _ in $(seq 1 50); do [ -e "$ready" ] && return 0; sleep 0.1; done
  fail "could not hold $1"
}
release_lock() { kill "$HELD_LOCK_PID" 2>/dev/null || true; wait "$HELD_LOCK_PID" 2>/dev/null || true; }

# wait_on_lock <task>: until that task's spawn is retrying a held lock.
wait_on_lock() {
  local pid
  for _ in $(seq 1 300); do
    for pid in $(pgrep -f "fm-spawn.sh $1 " 2>/dev/null); do
      pgrep -P "$pid" -x sleep >/dev/null 2>&1 && return 0
    done
    sleep 0.1
  done
  fail "the spawn of $1 never waited for the lane lock"
}

make_home() {  # <case-dir> <name>: a local secondmate home under the case's root
  local c=$1 home="$1/$2"
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/root" > "$home/.fm-secondmate-parent"
  printf '%s\n' codex > "$home/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$home/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '9\nadmit-spawns\nmin-mem-free 20\nreserve-flag %s held back\n' "$c/reserve.flag" > "$home/config/lane-capacity"
  fm_git_init_commit "$c/project-$2"
  fm_git_add_origin "$c/project-$2" "$c/project-$2.origin.git"
  record_live_watcher "$home"
}

set_mem() {  # <case-dir> <percent free>
  printf '%s\n' "$2" > "$1/mem"
  printf 'MemTotal:       104857600 kB\nMemAvailable:   %s kB\n' "$((104857600 * $2 / 100))" > "$1/proc/meminfo"
}
full() { set_mem "$1" 5; }
open_one() { set_mem "$1" 60; }

# make_case <name> [switch-text]: root, alpha (owns review job-31 of job-30's
# pull request) and beta (owns build job-40), with the machine full.
make_case() {
  local name=$1 c fakebin
  c="$TMP_ROOT/$name"
  mkdir -p "$c/root/state" "$c/root/config" "$c/root/data" "$c/v" "$c/proc"
  fakebin=$(fm_fakebin "$c")
  : > "$c/calls.log"
  cat > "$fakebin/tmux" <<'SH'
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*) [ -z "${FM_FAKE_PANE_COMMAND:-}" ] || { printf '%s\n' "$FM_FAKE_PANE_COMMAND"; exit 0; } ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    # The new worker uses the opening: the machine reads full again.
    if [ -n "${FM_FAKE_CASE:-}" ]; then
      printf '5\n' > "$FM_FAKE_CASE/mem"
      printf 'MemTotal:       104857600 kB\nMemAvailable:   5242880 kB\n' > "$FM_FAKE_CASE/proc/meminfo"
    fi
    name= previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
esac
exit 0
SH
  printf 'printf "treehouse %%s\\n" "$*" >> "$FM_FAKE_CALL_LOG"\nexit 0\n' > "$fakebin/treehouse"
  printf '#!/usr/bin/env bash\n[ "${1:-}" = _NPROCESSORS_ONLN ] && { echo 64; exit 0; }\nexit 1\n' > "$fakebin/getconf"
  # The lane gate's disk reading is the hook for evidence that changes while
  # the gate runs under the lane lock: gate.clock moves the clock file, and
  # gate.arm arms the backlog read after it to move it to axi.clock.
  cat > "$fakebin/df" <<'SH'
#!/usr/bin/env bash
[ ! -f "$FM_FAKE_CASE/gate.clock" ] || cp "$FM_FAKE_CASE/gate.clock" "$FM_FAKE_CASE/clock"
[ ! -f "$FM_FAKE_CASE/gate.arm" ] || : > "$FM_FAKE_CASE/axi.armed"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/fake 999999999 1 104857600 1% /fake"
SH
  cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in
  hw.memsize) echo 107374182400 ;;
  kern.memorystatus_level) cat "$FM_FAKE_CASE/mem" ;;
  *) exec /usr/sbin/sysctl "$@" ;;
esac
SH
  {
    printf '#!/usr/bin/env bash\n'
    printf '[ "${1:-}" != show ] || [ ! -f "$FM_FAKE_CASE/axi.armed" ] || cp "$FM_FAKE_CASE/axi.clock" "$FM_FAKE_CASE/clock"\n'
    printf 'exec %q "$@"\n' "$(command -v tasks-axi)"
  } > "$fakebin/tasks-axi"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/powershell.exe"
  chmod +x "$fakebin"/*
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  if [ -d /proc ] && [ -r /proc/loadavg ]; then
    for e in /proc/*; do
      n=${e##*/}
      case "$n" in meminfo|*[!0-9]*) [ "$n" = meminfo ] || ln -s "$e" "$c/proc/$n" 2>/dev/null ;; esac
    done
  fi
  full "$c"
  printf '%s\n' "${2-on}" > "$c/root/config/review-turns"
  make_home "$c" alpha
  make_home "$c" beta
  reviewed_work "$c/alpha" "$REVD" "$PR_A"
  write_brief "$c/alpha" "$REV" "$PR_A"
  add_item "$c/alpha" "$REV"
  write_brief "$c/beta" "$BUILD"
  add_item "$c/beta" "$BUILD"
  printf '%s\n' "$c"
}

spawn_in() {  # <case-dir> <home-name> <id> <now> [spawn flag...]
  local c=$1 name=$2 home="$1/$2" id=$3 now=$4 wt
  local -a proc=() mode=(--mode no-mistakes --yolo off)
  shift 4
  [ "${1:-}" != --scout ] || mode=()
  wt="$c/wt-$name-$id"
  [ -d "$wt" ] || git -C "$c/project-$name" worktree add --quiet -b "wt-$id-$now" "$wt"
  [ ! -r /proc/loadavg ] || proc=(FM_PROC_ROOT_OVERRIDE="$c/proc")
  PATH="$c/fakebin:$PATH" env ${proc[@]+"${proc[@]}"} FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_REVIEW_TURNS_NOW="$now" \
    FM_REVIEW_TURN_TIMER="${FM_REVIEW_TURN_TIMER:-0}" FM_FAKE_CASE="$c" \
    FM_FAKE_PANE_PATH="$wt" FM_FAKE_CALL_LOG="$c/calls.log" \
    "$SPAWN" "$id" "$c/project-$name" ${mode[@]+"${mode[@]}"} "$@" 2>&1
}

worktree_for() {  # <case-dir> <home-name> <id> <now>: make spawn_in's worktree ahead of a race
  local wt="$1/wt-$2-$3"
  [ -d "$wt" ] || git -C "$1/project-$2" worktree add --quiet -b "wt-$3-$4" "$wt"
}

# retry_scan <case-dir> <home-name> <now>: the yielding home's check.
retry_scan() {
  FM_REVIEW_TURNS_NOW="$3" "$LIB" retry-scan "$1/$2" 2>&1
}

wakes() {  # <home> <key>: how many check wakes that home holds for the key
  awk -F '\t' -v k="$2" '$3 == "check" && $4 == k { n++ } END { print n + 0 }' "$1/state/.wake-queue" 2>/dev/null || echo 0
}
retry_wakes() { wakes "$1" "review-turn-retry:$2"; }
prompt_wakes() { wakes "$1" "review-turn:$2"; }

turn_file() { printf '%s/root/state/review-turns/turn\n' "$1"; }
waits_dir() { printf '%s/root/state/review-turns/waits\n' "$1"; }
wait_file() {  # <case-dir> <task>
  local f
  for f in "$(waits_dir "$1")"/*--"$2"; do [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }; done
  return 0
}
kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

assert_launched() {  # <home> <id> <rc> <out> <label>
  expect_code 0 "$3" "$5: $4"
  assert_contains "$4" "spawned $2" "$5 did not launch the worker"
  assert_present "$1/state/$2.meta" "$5 published no task record"
  [ "$(row_state "$1" "$2")" = in_flight ] || fail "$5 did not move $2 In flight"
}

assert_queued() {  # <home> <id> <rc> <out> <label>
  expect_code "$DEFER_EXIT" "$3" "$5: $4"
  assert_contains "$4" "task $2 was not launched and its backlog item stays queued" "$5 did not keep the task queued"
  assert_absent "$1/state/$2.meta" "$5 published a task record"
  [ "$(row_state "$1" "$2")" = queued ] || fail "$5 moved $2 out of Queued"
}

# refuse_at <case-dir> <home-name> <task> <now>: a review refused for machine
# pressure; its waiting record proves it.
refuse_at() {
  local rc=0 out
  out=$(spawn_in "$1" "$2" "$3" "$4") || rc=$?
  assert_queued "$1/$2" "$3" "$rc" "$out" "review $3 under machine pressure"
  assert_contains "$out" "memory: 5% free" "review $3's refusal must be a measured full machine"
  [ -n "$(wait_file "$1" "$3")" ] || fail "a machine-pressure refusal of review $3 wrote no waiting record"
}
refuse_review_at_t0() { refuse_at "$1" alpha "$REV" "$T0"; }

# grant_turn <case-dir>: the replay up to the grant - the review refused at T0,
# one opening, the build yields at T1 and the review holds the turn.
grant_turn() {
  local rc=0 out
  refuse_review_at_t0 "$1"
  open_one "$1"
  out=$(spawn_in "$1" beta "$BUILD" "$T1") || rc=$?
  assert_queued "$1/beta" "$BUILD" "$rc" "$out" "the fresh build with a waiting review"
  assert_present "$(turn_file "$1")" "no turn was granted"
  assert_present "$1/beta/state/review-turn-retry/$BUILD" "the yielding build has no retry record"
}

# --- cases ------------------------------------------------------------------

test_replay_one_opening_review_goes_first() {
  local c rc out wake
  c=$(make_case replay)
  touch "$c/alpha/config/fleet-ledger" "$c/beta/config/fleet-ledger"
  refuse_review_at_t0 "$c"
  assert_equals "$T0" "$(kv "$(wait_file "$c" "$REV")" deferred_at)" "the waiting record must keep the first refusal's time"
  assert_equals "$REVD|$PR_A|" "$(kv "$(wait_file "$c" "$REV")" reviewed)" "the review must be identified through its dispatch record"
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T0 + 60))) || rc=$?
  assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review refused again"
  assert_equals "$T0" "$(kv "$(wait_file "$c" "$REV")" deferred_at)" "a repeated refusal must not move the original deferral"
  # Exactly one opening at 01:56:48.
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_queued "$c/beta" "$BUILD" "$rc" "$out" "the fresh build with a waiting review"
  assert_contains "$out" "review $REV waited for machine capacity" "the build's deferral must name the review it yielded to"
  assert_absent "$c/root/state/.lane-admission.lock" "the yielding build left the lane lock held"
  assert_equals "$REV $c/alpha $BUILD $c/beta" \
    "$(kv "$(turn_file "$c")" task) $(kv "$(turn_file "$c")" home) $(kv "$(turn_file "$c")" yielded_task) $(kv "$(turn_file "$c")" yielded_home)" \
    "the turn must record who yielded to whom"
  assert_equals "$((T1 + TURN))" "$(kv "$(turn_file "$c")" ends_at)" "the turn must last the default $TURN s"
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the owning home must get exactly one prompt"
  wake=$(cat "$c/alpha/state/.wake-queue")
  assert_contains "$wake" "since 2026-12-22T01:50:31Z" "the prompt must say since when the review waited"
  assert_contains "$wake" "dispatch it again now exactly as it was dispatched" "the prompt must ask for an immediate retry"
  assert_equals 1 "$(kv "$(wait_file "$c" "$REV").spent" prompted)" "a delivered prompt must spend the review's turn"
  [ ! -s "$c/beta/state/.wake-queue" ] || fail "the yielding home must not be prompted to retry before the turn ends"
  assert_equals '{"key":"fm:capacity","on":"reviewer","origin":"job-31"}' \
    "$(jq -c 'select(.event == "task.waiting" and .task == "job-40") | {key, on, origin}' "$c/beta/state/fleet-ledger.jsonl" | tail -1)" \
    "the yielding build's ledger wait must name the review it yielded to"
  assert_equals '{"key":"fm:capacity","on":"firstmate","origin":"job-40"}' \
    "$(jq -c 'select(.event == "task.waiting" and .task == "job-31") | {key, on, origin}' "$c/alpha/state/fleet-ledger.jsonl" | tail -1)" \
    "the granted review's ledger wait must name the build that yielded"
  # The owning home's prompt retry takes the one opening.
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T1 + 5))) || rc=$?
  assert_launched "$c/alpha" "$REV" "$rc" "$out" "the review's prompt retry"
  assert_absent "$(turn_file "$c")" "a taken turn was left behind"
  [ -z "$(wait_file "$c" "$REV")" ] || fail "a started review kept its waiting record"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the build that yielded was not retried when the review started"
  # The opening is used: the build's retry meets ordinary pressure, no second yield.
  rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + 10))) || rc=$?
  assert_queued "$c/beta" "$BUILD" "$rc" "$out" "the build's retry after the review used the opening"
  assert_contains "$out" "once this machine's lane capacity admits another lane" "the build's retry must be an ordinary capacity deferral"
  assert_not_contains "$out" "holds the next opening" "the build yielded twice"
  assert_absent "$(turn_file "$c")" "a turn was granted with nobody waiting"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + 60))) || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build at the next opening"
  assert_absent "$c/beta/state/review-turn-yields/$BUILD" "a started build kept its yield record"
  pass "replay: with exactly one opening the fresh build yields to the review machine pressure turned away at 01:50:31, the owning home gets one prompt to retry now, the review takes the opening, the build's retry meets ordinary pressure, and the build starts at the next opening"
}

test_replay_held_review_build_goes() {
  local c rc out
  c=$(make_case held)
  refuse_review_at_t0 "$c"
  tasks-axi hold "$REV" --reason "waiting on a decision" --kind captain --file "$c/alpha/data/backlog.md" >/dev/null ||
    fail "could not hold the review's item"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the fresh build with only a held review waiting"
  assert_absent "$(turn_file "$c")" "a held review was granted a turn"
  [ ! -s "$c/alpha/state/.wake-queue" ] || fail "a held review's home was prompted"
  assert_absent "$c/beta/state/review-turn-yields/$BUILD" "the build recorded a yield"
  pass "replay: with the same review held, the fresh build starts at once and nothing is granted"
}

test_earliest_deferral_and_stable_ties() {
  local c rc out run
  # Two reviews in different homes; beta's waited first, though alpha is the lower home.
  c=$(make_case order)
  reviewed_work "$c/beta" job-33 https://example.invalid/lib/pull/7
  write_brief "$c/beta" job-32 https://example.invalid/lib/pull/7
  add_item "$c/beta" job-32
  write_brief "$c/alpha" job-41
  add_item "$c/alpha" job-41
  refuse_at "$c" beta job-32 $((T0 - 30))
  refuse_review_at_t0 "$c"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" alpha job-41 "$T1") || rc=$?
  assert_queued "$c/alpha" job-41 "$rc" "$out" "the build with two waiting reviews"
  assert_equals job-32 "$(kv "$(turn_file "$c")" task)" "the earliest deferral must get the turn"
  # The oldest review asking for itself launches, though a younger one waits.
  c=$(make_case order-self)
  reviewed_work "$c/beta" job-33 https://example.invalid/lib/pull/7
  write_brief "$c/beta" job-32 https://example.invalid/lib/pull/7
  add_item "$c/beta" job-32
  refuse_at "$c" beta job-32 $((T0 - 30))
  refuse_review_at_t0 "$c"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta job-32 "$T1") || rc=$?
  assert_launched "$c/beta" job-32 "$rc" "$out" "the oldest review asking for the opening itself"
  assert_absent "$(turn_file "$c")" "the oldest review granted a younger one the opening"
  assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "the younger review was prompted"
  # Equal deferrals, different homes: the lower home path, every run.
  for run in 1 2; do
    c=$(make_case "tie-$run")
    reviewed_work "$c/beta" job-33 https://example.invalid/lib/pull/7
    write_brief "$c/beta" job-32 https://example.invalid/lib/pull/7
    add_item "$c/beta" job-32
    write_brief "$c/beta" job-42
    add_item "$c/beta" job-42
    refuse_at "$c" beta job-32 "$T0"
    refuse_review_at_t0 "$c"
    open_one "$c"
    rc=0; out=$(spawn_in "$c" beta job-42 "$T1") || rc=$?
    assert_queued "$c/beta" job-42 "$rc" "$out" "the build with two equally old reviews in two homes (run $run)"
    assert_equals "$c/alpha $REV" "$(kv "$(turn_file "$c")" home) $(kv "$(turn_file "$c")" task)" \
      "equal deferrals in two homes must go to the lower home path (run $run)"
  done
  # Equal deferrals in one home: the lower task id, every run.
  for run in 1 2; do
    c=$(make_case "tie-home-$run")
    write_brief "$c/alpha" job-29 "$PR_A" " A second look."
    add_item "$c/alpha" job-29
    refuse_review_at_t0 "$c"
    refuse_at "$c" alpha job-29 "$T0"
    open_one "$c"
    rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
    assert_queued "$c/beta" "$BUILD" "$rc" "$out" "the build with two equally old reviews in one home (run $run)"
    assert_equals job-29 "$(kv "$(turn_file "$c")" task)" "equal deferrals in one home must go to the lower task id (run $run)"
  done
  pass "the earliest original deferral gets the turn, the oldest review asking for itself simply launches, and equal deferrals go to the lower home path, then the lower task id, every run"
}

test_no_priority_without_machine_pressure_evidence() {
  local c rc out line
  # The pressure test reads only measured readings of a full machine.
  for line in "full: 9 of 9 lanes" "memory: 5% free, under min-mem-free 20" "cpu-idle: 3% of processors idle over 60s, under min-cpu-idle 10" \
    "memory: 4 GB available, 8 GB kept, 0 starting, a lane needs 3 GB; swap: swap-in 500 pages/s"; do
    FM_REVIEW_TURNS_NOW=$T0 bash -c '. "$1"; fm_review_turn_pressure "deferred: lane capacity of this home (x) does not admit another lane: $2"' _ "$LIB" "$line" ||
      fail "a measured full machine was not read as pressure: $line"
  done
  for line in "captain reserve: held back" "auto: needs jq to read the lane footprint ledger" "memory-pressure: memory pressure unreadable" \
    "cpu-idle: no processor-idle reading from the last 120s yet, so this start waits while one is taken" "on battery" \
    "full: 9 of 9 lanes; captain reserve: held back" "damped: 2 lanes started since the last publish against a published budget of 1" \
    "memory unmeasurable: admitting up to the static max-lanes ceiling only"; do
    ! FM_REVIEW_TURNS_NOW=$T0 bash -c '. "$1"; fm_review_turn_pressure "deferred: lane capacity of this home (x) does not admit another lane: $2"' _ "$LIB" "$line" ||
      fail "a refusal without measured pressure was read as pressure: $line"
  done
  # A captain reserve refusal of a review writes no waiting record.
  c=$(make_case reserve)
  open_one "$c"
  touch "$c/reserve.flag"
  rc=0; out=$(spawn_in "$c" alpha "$REV" "$T0") || rc=$?
  assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review under a captain reserve"
  assert_contains "$out" "captain reserve" "the review's refusal must be the reserve"
  [ -z "$(wait_file "$c" "$REV")" ] || fail "a reserve refusal wrote a waiting record"
  # A review refused only by project capacity writes no waiting record.
  c=$(make_case project-limit)
  printf 'project-alpha 1\n' > "$c/root/config/project-capacity"
  open_one "$c"
  printf 'kind=ship\nproject=%s\n' "$c/project-alpha" > "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" alpha "$REV" "$T0") || rc=$?
  assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review under its project limit"
  assert_contains "$out" "project project-alpha admits 1 worker" "the review's refusal must be the project limit"
  [ -z "$(wait_file "$c" "$REV")" ] || fail "a project-limit refusal wrote a waiting record"
  rm -f "$c/root/config/project-capacity" "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build after a project-limit refusal"
  # Waits that stop holding, each followed by the build launching at the opening.
  local how
  for how in replaced rescoped new-head stale aged-out started not-queued finished owner-down; do
    c=$(make_case "nopri-$how")
    if [ "$how" = new-head ]; then
      fm_git_init_commit "$c/reviewed-wt"
      printf 'worktree=%s\n' "$c/reviewed-wt" >> "$c/alpha/state/$REVD.meta"
    fi
    refuse_review_at_t0 "$c"
    local now=$T1
    case "$how" in
      replaced)  # now reviews other valid work in the same home
        reviewed_work "$c/alpha" job-34 https://example.invalid/app/pull/1201
        write_brief "$c/alpha" "$REV" https://example.invalid/app/pull/1201 ;;
      rescoped) write_brief "$c/alpha" "$REV" "$PR_A" " Only the migration." ;;
      new-head) git -C "$c/reviewed-wt" commit -q --allow-empty -m "a new head" ;;
      stale) rm -f "$c/alpha/state/$REVD.meta" ;;
      aged-out) now=$((T0 + 86400)) ;;
      started) printf 'kind=ship\n' > "$c/alpha/state/$REV.meta" ;;
      not-queued)  # the backlog no longer holds the review at all
        tasks-axi rm "$REV" --file "$c/alpha/data/backlog.md" >/dev/null 2>&1 || fail "could not remove $REV" ;;
      finished) tasks-axi "done" "$REV" --file "$c/alpha/data/backlog.md" >/dev/null 2>&1 || fail "could not finish $REV" ;;
      owner-down) rm -rf "$c/alpha/state/.watch.lock" ;;
    esac
    open_one "$c"
    rc=0; out=$(spawn_in "$c" beta "$BUILD" "$now") || rc=$?
    assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build when the review is $how"
    assert_absent "$(turn_file "$c")" "a $how review was granted a turn"
    assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "a $how review's home was prompted"
  done
  # A real scout with no Review of: waits without priority, and so does a ship.
  c=$(make_case scout)
  write_brief "$c/alpha" job-50
  add_item "$c/alpha" job-50 scout
  rc=0; out=$(spawn_in "$c" alpha job-50 "$T0" --scout) || rc=$?
  assert_queued "$c/alpha" job-50 "$rc" "$out" "the unrelated scout under machine pressure"
  [ -z "$(ls "$(waits_dir "$c")" 2>/dev/null)" ] || fail "a scout with no Review of: fact wrote a waiting record"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build when only an unrelated scout waited"
  pass "a reserve, missing-reading, or project-limit refusal records nothing; replaced, re-scoped, new-head, stale, aged-out, started, unqueued, finished, or unreachable reviews and unrelated scouts give no turn"
}

test_off_expired_and_malformed_change_nothing() {
  local c rc out label
  for label in off expired malformed over-ceiling padded-too-long; do
    case "$label" in
      off) c=$(make_case "$label" off) ;;
      malformed) c=$(make_case "$label" "$(printf 'on\nturn-seconds 5')") ;;
      over-ceiling) c=$(make_case "$label" "$(printf 'on\nturn-seconds 21')") ;;
      padded-too-long) c=$(make_case "$label" "$(printf 'on\nturn-seconds 090')") ;;
      expired) c=$(make_case "$label") ;;
    esac
    local now0=$T0 now1=$T1
    [ "$label" != expired ] || { now0=1799020740; now1=$((now0 + 377)); }
    rc=0; out=$(spawn_in "$c" alpha "$REV" "$now0") || rc=$?
    assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review ($label)"
    assert_absent "$c/root/state/review-turns" "review turns wrote records while $label"
    open_one "$c"
    rc=0; out=$(spawn_in "$c" beta "$BUILD" "$now1") || rc=$?
    assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build ($label)"
    assert_absent "$c/beta/state/review-turn-yields" "a build yielded while $label"
  done
  # A zero-padded value in range is read as decimal.
  c=$(make_case padded "$(printf 'on\nturn-seconds 012')")
  grant_turn "$c"
  assert_equals "$((T1 + 12))" "$(kv "$(turn_file "$c")" ends_at)" "turn-seconds 012 must grant a 12-second turn"
  pass "with the switch off, malformed, out of range (21, the first past the 20 s ceiling, and 090 included), or past 2027-01-03T23:59Z a refused review writes nothing and the build starts as before; 012 reads as 12 seconds"
}

test_reviewer_refused_build_retried_within_30s() {
  local c rc out started
  # The review's retry meets machine pressure again (the lane gate).
  c=$(make_case refused-lane)
  grant_turn "$c"
  full "$c"
  started=$(date +%s)
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T1 + 5))) || rc=$?
  assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review whose retry is refused"
  assert_absent "$(turn_file "$c")" "a review that could not start kept its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the yielded build was not retried when the review could not start"
  [ "$(($(date +%s) - started))" -lt 30 ] || fail "the retry took 30 s or more"
  assert_contains "$(cat "$c/beta/state/.wake-queue")" "review $REV could not start" "the retry must say why the turn ended"
  assert_absent "$c/beta/state/review-turn-retry/$BUILD" "a sent retry kept its record"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + 6))) || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the yielded build's retry"
  assert_absent "$(turn_file "$c")" "a spent review was granted a second turn"
  # The review's retry is refused before the lane gate (its project limit).
  c=$(make_case refused-project)
  grant_turn "$c"
  printf 'project-alpha 1\n' > "$c/root/config/project-capacity"
  printf 'kind=ship\nproject=%s\n' "$c/project-alpha" > "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T1 + 5))) || rc=$?
  assert_queued "$c/alpha" "$REV" "$rc" "$out" "the review held back by its project limit"
  assert_absent "$(turn_file "$c")" "a review refused by its project limit kept its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the yielded build was not retried after a project-limit refusal"
  # The review's home never dispatches it, and when it does its spawn sits on
  # the lane lock, while another process holds the yielding home's wake-queue
  # lock past the turn's end: with the default turn the yield timer still asks
  # for the build within 30 s of its yield.
  c=$(make_case timer)
  refuse_review_at_t0 "$c"
  open_one "$c"
  started=$(date +%s)
  rc=0; out=$(FM_REVIEW_TURN_TIMER=1 spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_queued "$c/beta" "$BUILD" "$rc" "$out" "the build that yields with the timer on"
  assert_equals "$((T1 + TURN))" "$(kv "$(turn_file "$c")" ends_at)" "the timer case must use the default $TURN s turn"
  FM_STATE_OVERRIDE="$c/beta/state" bash -c '. "$1"; fm_lock_try_acquire "$2" || exit 1; sleep "$3"; fm_lock_release "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$c/beta/state/.wake-queue.lock" "$((started + TURN + 4 - $(date +%s)))" >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$SLEEPERS"
  hold_lock "$c/root/state/.lane-admission.lock"
  ( FM_REVIEW_TURNS_NOW_FILE="$c/clock" spawn_in "$c" alpha "$REV" "$T1" > "$c/review.out" 2>&1; echo $? > "$c/review.rc" ) &
  local review_pid=$!
  printf '%s\n' "$((T1 + 2))" > "$c/clock"
  for _ in $(seq 1 300); do
    [ "$(retry_wakes "$c/beta" "$BUILD")" = 0 ] || break
    sleep 0.1
  done
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the timer did not ask for the yielded build"
  # The turn, then at most 5 s for the wake-queue lock, and a second of slack.
  [ "$(($(date +%s) - started))" -le "$((TURN + 6))" ] || fail "the timer's retry came after $((TURN + 6)) s: $(($(date +%s) - started)) s"
  assert_contains "$(cat "$c/beta/state/.wake-queue")" "the turn expired" "the timer's retry must say the turn expired"
  printf '%s\n' "$((T1 + TURN + 1))" > "$c/clock"
  release_lock
  wait "$review_pid" 2>/dev/null || true
  [ "$(cat "$c/review.rc")" = 0 ] || [ "$(cat "$c/review.rc")" = "$DEFER_EXIT" ] || fail "the late review's spawn failed: $(cat "$c/review.out")"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the late review sent the build a second retry"
  # The review takes the turn: the build that granted it is retried at once.
  c=$(make_case taken)
  grant_turn "$c"
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T1 + 5))) || rc=$?
  assert_launched "$c/alpha" "$REV" "$rc" "$out" "the review taking its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the yielded build was not retried when the review started"
  assert_contains "$(cat "$c/beta/state/.wake-queue")" "review $REV took its turn and started" "the retry must say the review started"
  [ -z "$(retry_scan "$c" beta $((T1 + 40)))" ] || fail "a retry already sent was sent again"
  pass "a review that cannot start gives its turn up at once; one its home never dispatches, or whose spawn waits on the lane lock, ends by expiry and the yield timer asks for the build within 30 s; a review that starts frees the build the same way, once"
}

# One case per way a turn can end; each asserts the turn is live first, then
# that the yielding home's check sends exactly one retry within the bound.
test_turn_ends_cancelled_held_owner_dead_restart_expired_off() {
  local c how out now
  for how in cancelled replaced held owner-dead restart expired off; do
    c=$(make_case "end-$how")
    grant_turn "$c"
    out=$(retry_scan "$c" beta $((T1 + 5)))
    [ -z "$out" ] || fail "$how: a live turn sent a retry: $out"
    now=$((T1 + 10))
    case "$how" in
      cancelled) rm -f "$c/alpha/data/$REV/brief.md" ;;
      replaced) write_brief "$c/alpha" "$REV" "$PR_A" " Another scope." ;;
      held)  # a hold after the grant lets the turn run out
        tasks-axi hold "$REV" --reason "waiting on a decision" --kind captain --file "$c/alpha/data/backlog.md" >/dev/null || fail "could not hold the review"
        [ -z "$(retry_scan "$c" beta "$now")" ] || fail "held: the turn ended before its end time"
        now=$((T1 + TURN)) ;;
      owner-dead)  # so does a watcher that stops, as delivering the prompt can make it
        rm -rf "$c/alpha/state/.watch.lock"
        [ -z "$(retry_scan "$c" beta "$now")" ] || fail "owner-dead: the turn ended before its end time"
        now=$((T1 + TURN)) ;;
      restart)  # the machine went down: the timer is gone, the records survive
        rm -rf "$c/alpha/state/.watch.lock"
        now=$((T1 + 600)) ;;
      expired)
        [ -z "$(retry_scan "$c" beta $((T1 + TURN - 1)))" ] || fail "expired: the turn ended before its end time"
        now=$((T1 + TURN)) ;;
      off) printf 'off\n' > "$c/root/config/review-turns" ;;
    esac
    out=$(retry_scan "$c" beta "$now")
    assert_contains "$out" "check: review-turn-retry $BUILD" "$how: the yielding home's check sent no retry"
    assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "$how: the build must get exactly one retry"
    [ -z "$(ls "$c/beta/state/review-turn-retry" 2>/dev/null)" ] || fail "$how: retry records were left: $(ls "$c/beta/state/review-turn-retry")"
    [ -z "$(retry_scan "$c" beta $((now + 15)))" ] || fail "$how: the retry was sent twice"
  done
  pass "a cancelled, replaced, or switched-off turn ends at once; a held or ownerless turn runs out at its end; after a restart the first check sends the retry; every way gives the build exactly one retry"
}

# The owning home's watcher stops while it delivers the prompt: the turn holds.
test_prompt_delivery_keeps_turn() {
  local c rc out
  c=$(make_case delivery)
  make_home "$c" gamma >/dev/null
  write_brief "$c/gamma" job-60
  add_item "$c/gamma" job-60
  grant_turn "$c"
  rm -rf "$c/alpha/state/.watch.lock"
  [ -z "$(retry_scan "$c" beta $((T1 + 3)))" ] || fail "the yielding home ended the turn while its owner handled the prompt"
  rc=0; out=$(spawn_in "$c" gamma job-60 $((T1 + 4))) || rc=$?
  assert_queued "$c/gamma" job-60 "$rc" "$out" "a contender while the owner handles the prompt"
  assert_present "$(turn_file "$c")" "a contender cleared the turn while its owner handled the prompt"
  rc=0; out=$(spawn_in "$c" alpha "$REV" $((T1 + 8))) || rc=$?
  assert_launched "$c/alpha" "$REV" "$rc" "$out" "the review dispatched by the prompt"
  pass "a turn whose owner stops its watcher to handle the prompt is neither ended by the yielding home nor taken by a contender, and the review takes it"
}

# A yielding spawn killed mid-grant leaves the build's retry, and the review
# never loses its turn without hearing about it.
test_killed_yielder_leaves_retry_and_prompt() {
  local c rc out
  # Killed before the turn is written.
  c=$(make_case kill-before)
  refuse_review_at_t0 "$c"
  open_one "$c"
  rc=0; out=$(FM_REVIEW_TURN_TEST_KILL=before-turn spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  [ "$rc" -ne 0 ] || fail "the killed spawn exited 0"
  assert_absent "$(turn_file "$c")" "a spawn killed before the turn granted one"
  assert_present "$c/beta/state/review-turn-retry/$BUILD" "a spawn killed mid-grant left no retry"
  assert_contains "$(retry_scan "$c" beta $((T1 + 1)))" "check: review-turn-retry $BUILD" "the unfinished grant's retry was not sent"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the unfinished grant's retry was sent more than once"
  # Killed after the turn, before the owning home was prompted.
  c=$(make_case kill-after)
  write_brief "$c/beta" job-43
  add_item "$c/beta" job-43
  refuse_review_at_t0 "$c"
  open_one "$c"
  rc=0; out=$(FM_REVIEW_TURN_TEST_KILL=after-turn spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  [ "$rc" -ne 0 ] || fail "the killed spawn exited 0"
  assert_present "$(turn_file "$c")" "the fixture did not reach the turn"
  assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "the killed spawn prompted the owner"
  [ -z "$(retry_scan "$c" beta $((T1 + 1)))" ] || fail "a live turn sent the build's retry"
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the yielding home's check did not deliver the unsent prompt"
  retry_scan "$c" beta $((T1 + 2)) >/dev/null
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the prompt was delivered twice"
  assert_contains "$(retry_scan "$c" beta $((T1 + TURN)))" "check: review-turn-retry $BUILD" "the build was not retried at the turn's end"
  # Turns that end with their prompt never sent give their grant back: two
  # such kills in a row still leave the review its prompted turn.
  c=$(make_case kill-unsent)
  write_brief "$c/beta" job-43
  add_item "$c/beta" job-43
  write_brief "$c/beta" job-46
  add_item "$c/beta" job-46
  refuse_review_at_t0 "$c"
  open_one "$c"
  FM_REVIEW_TURN_TEST_KILL=after-turn spawn_in "$c" beta "$BUILD" "$T1" >/dev/null 2>&1 || true
  FM_REVIEW_TURN_TEST_KILL=after-turn spawn_in "$c" beta job-43 $((T1 + TURN + 1)) >/dev/null 2>&1 || true
  assert_present "$(turn_file "$c")" "the second killed spawn granted no turn: the first unsent grant was not given back"
  assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "a killed spawn prompted the owner"
  rc=0; out=$(spawn_in "$c" beta job-46 $((T1 + 2 * TURN + 2))) || rc=$?
  assert_queued "$c/beta" job-46 "$rc" "$out" "a fresh build after two unprompted turns"
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the review's third turn sent no prompt"
  assert_equals 1 "$(kv "$(wait_file "$c" "$REV").spent" grants)" "the unsent grants were not given back"
  write_brief "$c/alpha" job-44
  add_item "$c/alpha" job-44
  rc=0; out=$(spawn_in "$c" alpha job-44 $((T1 + 3 * TURN + 3))) || rc=$?
  assert_launched "$c/alpha" job-44 "$rc" "$out" "a build after the review's prompted turn ran out"
  pass "a spawn killed before the turn leaves the build's retry; one killed after it leaves the prompt to the yielding home's check, sent once; turns whose prompt never went out give their grant back, and the prompted turn is the last"
}

# A sender that died holding the wake lock, or after queuing the wake.
test_sender_death_is_bounded_and_once() {
  local c out
  c=$(make_case sender-lock)
  grant_turn "$c"
  mkdir -p "$c/beta/state/.wake-queue.lock"
  printf '999999\n' > "$c/beta/state/.wake-queue.lock/pid"
  out=$(retry_scan "$c" beta $((T1 + TURN)))
  assert_contains "$out" "check: review-turn-retry $BUILD" "a dead sender's wake lock stopped the retry"
  assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the retry was not sent exactly once"
  # The sender queued the wake and was killed before removing its record:
  # while the row is still queued nothing is added; once it was acknowledged
  # the retry is sent again (at least once), and the second dispatch of a
  # build that already started is refused.
  local ack rc out
  for ack in queued acknowledged; do
    c=$(make_case "sender-killed-$ack")
    grant_turn "$c"
    rc=0; FM_REVIEW_TURN_TEST_KILL=after-wake retry_scan "$c" beta $((T1 + TURN)) >/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "the fixture's sender was not killed ($ack)"
    assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "the killed sender did not queue its retry ($ack)"
    assert_present "$c/beta/state/review-turn-retry/$BUILD" "the killed sender removed its record ($ack)"
    if [ "$ack" = acknowledged ]; then
      awk -F '\t' '$4 != k' k="review-turn-retry:$BUILD" "$c/beta/state/.wake-queue" > "$c/q" && mv "$c/q" "$c/beta/state/.wake-queue"
      assert_equals 0 "$(retry_wakes "$c/beta" "$BUILD")" "the fixture did not acknowledge the retry"
    fi
    retry_scan "$c" beta $((T1 + TURN + 1)) >/dev/null
    assert_equals 1 "$(retry_wakes "$c/beta" "$BUILD")" "a retry whose sender was killed after queuing it was lost or doubled in the queue ($ack)"
    assert_absent "$c/beta/state/review-turn-retry/$BUILD" "the record of a sent retry was kept ($ack)"
  done
  # The duplicate is harmless: the build starts once and a second dispatch is refused.
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + TURN + 2))) || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the build asked for by its retry"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + TURN + 3))) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second dispatch of a started build was not refused: $out"
  assert_equals 1 "$(grep -c '^new-window' "$c/calls.log")" "the second dispatch opened another window"
  pass "a sender that died holding the wake lock is reclaimed by the next check; one killed after queuing the retry is not queued twice while its wake waits, is sent again once it was acknowledged, and that second dispatch of a started build is refused"
}

# A watcher that scans while a grant is being written leaves its prompt for
# the granting spawn: the review is prompted once and its turn counts.
test_uncommitted_prompt_survives_watcher() {
  local c rc
  c=$(make_case pending-prompt)
  refuse_review_at_t0 "$c"
  open_one "$c"
  : > "$c/pause"
  ( FM_REVIEW_TURN_TEST_PAUSE="$c/pause" spawn_in "$c" beta "$BUILD" "$T1" > "$c/b.out" 2>&1; echo $? > "$c/b.rc" ) &
  local pid=$!
  for _ in $(seq 1 100); do [ -e "$c/pause.reached" ] && break; sleep 0.1; done
  assert_present "$c/pause.reached" "the grant never reached its commit"
  assert_absent "$(turn_file "$c")" "the fixture paused after the turn was committed"
  [ -n "$(ls "$c/root/state/review-turns/prompts" 2>/dev/null)" ] || fail "the grant wrote no prompt before its commit"
  retry_scan "$c" alpha $((T1 + 1)) >/dev/null
  retry_scan "$c" beta $((T1 + 1)) >/dev/null
  [ -n "$(ls "$c/root/state/review-turns/prompts" 2>/dev/null)" ] || fail "a watcher's scan removed the prompt of a turn not committed yet"
  assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "a watcher sent the prompt of a turn not committed yet"
  rm -f "$c/pause"
  wait "$pid" 2>/dev/null || true
  rc=$(cat "$c/b.rc")
  assert_queued "$c/beta" "$BUILD" "$rc" "$(cat "$c/b.out")" "the build whose grant a watcher scanned mid-write"
  assert_present "$(turn_file "$c")" "the paused grant committed no turn"
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the committed turn's owner was not prompted exactly once"
  assert_equals 1 "$(kv "$(wait_file "$c" "$REV").spent" prompted)" "the committed turn's prompt did not count"
  assert_equals 1 "$(kv "$(wait_file "$c" "$REV").spent" grants)" "the scan gave the committed turn's grant back"
  pass "a watcher scanning between a grant's prompt and its turn leaves the prompt, and the review is prompted once for its committed turn"
}

# The clock is read at the decision, after the live turn's file checks, and
# again right before a grant is committed.
test_clock_at_decision_and_commit() {
  local c out hard_end=1799020740
  c=$(make_case check-expiry)
  grant_turn "$c"
  printf '#!/usr/bin/env bash\n[ ! -f "$FM_FAKE_CASE/cksum.clock" ] || cp "$FM_FAKE_CASE/cksum.clock" "$FM_FAKE_CASE/clock"\nexec %q "$@"\n' \
    "$(command -v cksum)" > "$c/fakebin/cksum"
  chmod +x "$c/fakebin/cksum"
  printf '%s\n' "$((T1 + 1))" > "$c/clock"
  printf '%s\n' "$((T1 + TURN))" > "$c/cksum.clock"
  out=$(PATH="$c/fakebin:$PATH" FM_FAKE_CASE="$c" FM_REVIEW_TURNS_NOW_FILE="$c/clock" bash -c '
    . "$1/fm-wake-lib.sh"; . "$1/fm-dispatch-facts-lib.sh"; . "$1/fm-review-turn-lib.sh"
    fm_review_turn_live "$2" "$3" && echo LIVE || echo ENDED' _ "$ROOT/bin" "$c/root" "$((T1 + 1))" 2>/dev/null)
  assert_equals ENDED "$out" "a turn that expired during its file checks was honoured"
  # The hard end passes while the grant's records are written.
  c=$(make_case commit-cutoff)
  refuse_at "$c" alpha "$REV" $((hard_end - 100))
  printf '%s\n' "$((hard_end - 5))" > "$c/clock"
  out=$(FM_REVIEW_TURNS_NOW_FILE="$c/clock" bash -c '
    . "$1/fm-wake-lib.sh"; . "$1/fm-dispatch-facts-lib.sh"; . "$1/fm-review-turn-lib.sh"
    clock=$4 cutoff=$5
    eval "orig_$(declare -f fm_review_turn_write)"
    fm_review_turn_write() { case "$1" in *.spent) printf "%s\n" "$cutoff" > "$clock" ;; esac; orig_fm_review_turn_write "$1"; }
    fm_review_turns_on "$2" || { echo OFF; exit 0; }
    FM_REVIEW_TURN_HOME=$(fm_review_turn_kv "$3" home) FM_REVIEW_TURN_TASK=$(fm_review_turn_kv "$3" task)
    FM_REVIEW_TURN_ID=t-cut FM_REVIEW_TURN_ENDS=$(( $(fm_review_turns_now) + FM_REVIEW_TURN_SECONDS )) FM_REVIEW_TURN_DEFERRED_AT=1
    fm_review_turn_commit_grant "$2" "$3" "$6" job-40 "$(fm_review_turns_now)" && echo COMMITTED || echo REFUSED' \
    _ "$ROOT/bin" "$c/root" "$(wait_file "$c" "$REV")" "$c/clock" "$hard_end" "$c/beta" 2>/dev/null)
  assert_equals REFUSED "$out" "a grant was committed after the hard end passed while it was written"
  assert_absent "$(turn_file "$c")" "a turn was written after the hard end"
  assert_absent "$(wait_file "$c" "$REV").spent" "a refused commit kept its spent count"
  pass "a turn that expires during its file checks is not honoured, and a grant whose writes cross the hard end commits nothing and keeps no spent count"
}

# A grant committed between the watcher's liveness read and its read of the
# turn's id is live: its prompt is kept and sent.
test_prompt_kept_when_grant_commits_mid_read() {
  local c turn prompt out
  c=$(make_case prompt-mid-read)
  grant_turn "$c"
  turn=$(turn_file "$c")
  prompt="$c/root/state/review-turns/prompts/$(kv "$turn" turn_id)"
  # The turn as its spawn left it a moment earlier: the prompt written, the
  # turn not yet, and the owner not prompted.
  printf 'turn_id=%s\nhome=%s\ntask=%s\ndeferred_at=%s\nends_at=%s\n' "$(kv "$turn" turn_id)" "$(kv "$turn" home)" \
    "$(kv "$turn" task)" "$T0" "$(kv "$turn" ends_at)" > "$prompt"
  : > "$c/alpha/state/.wake-queue"
  mv "$turn" "$c/turn.pending"
  out=$(FM_REVIEW_TURNS_NOW=$((T1 + 1)) bash -c '
    . "$1/fm-wake-lib.sh"; . "$1/fm-dispatch-facts-lib.sh"; . "$1/fm-review-turn-lib.sh"
    pending=$4 committed=$5
    eval "orig_$(declare -f fm_review_turn_live)"
    # The granting spawn commits its turn right after the liveness read.
    fm_review_turn_live() { local rc=0; orig_fm_review_turn_live "$@" || rc=$?; [ ! -f "$pending" ] || mv "$pending" "$committed"; return "$rc"; }
    fm_review_turn_send_prompt "$2" "$3" "$(fm_review_turns_now)" && echo SENT || echo NOT-SENT' \
    _ "$ROOT/bin" "$c/root" "${prompt##*/}" "$c/turn.pending" "$turn" 2>/dev/null)
  assert_equals NOT-SENT "$out" "the fixture's grant committed before the liveness read"
  assert_present "$turn" "the fixture's grant was never committed"
  assert_present "$prompt" "the watcher dropped the prompt of a turn committed during its read"
  retry_scan "$c" beta $((T1 + 2)) >/dev/null
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the live turn's owner was not prompted exactly once"
  pass "a grant committed between the liveness read and the turn's id read keeps its prompt, which the next scan sends"
}

# A slow ledger write on one build does not hold up another build's retry.
test_retries_queued_before_ledger_writes() {
  local c pid n
  c=$(make_case ledger-slow)
  grant_turn "$c"
  cp "$c/beta/state/review-turn-retry/$BUILD" "$c/beta/state/review-turn-retry/job-41"
  touch "$c/beta/config/fleet-ledger"
  hold_lock "$c/beta/state/.fleet-ledger.lock"
  ( retry_scan "$c" beta $((T1 + TURN)) > "$c/scan.out" ) &
  pid=$!
  for _ in $(seq 1 50); do
    n=$(( $(retry_wakes "$c/beta" "$BUILD") + $(retry_wakes "$c/beta" job-41) ))
    [ "$n" -lt 2 ] || break
    sleep 0.1
  done
  release_lock
  wait "$pid" 2>/dev/null || true
  assert_equals 2 "$n" "a retry waited behind another build's ledger write"
  assert_equals 1 "$(jq -c 'select(.event == "task.waiting" and .task == "job-40")' "$c/beta/state/fleet-ledger.jsonl" | wc -l | tr -d ' ')" \
    "the first build's ledger line was not written after the retries"
  assert_equals 1 "$(jq -c 'select(.event == "task.waiting" and .task == "job-41")' "$c/beta/state/fleet-ledger.jsonl" | wc -l | tr -d ' ')" \
    "the second build's ledger line was not written after the retries"
  pass "with the ledger's lock held, both due retries are queued within 5 s, and both ledger lines follow once it frees"
}

# One clock reading is compared with both the turn's end and the hard end.
test_one_reading_against_both_ends() {
  local d hard_end=1799020740 out
  d="$TMP_ROOT/still-before"
  mkdir -p "$d/root/config"
  printf 'on\n' > "$d/root/config/review-turns"
  printf '%s\n' "$((hard_end - 10))" > "$d/clock"
  out=$(FM_REVIEW_TURNS_NOW_FILE="$d/clock" bash -c '
    . "$1/fm-wake-lib.sh"; . "$1/fm-review-turn-lib.sh"
    cutoff=$3 clock=$4
    eval "orig_$(declare -f fm_review_turns_on)"
    # The hard end passes right after the switch read its clock.
    fm_review_turns_on() { local rc=0; orig_fm_review_turns_on "$@" || rc=$?; printf "%s\n" "$cutoff" > "$clock"; return "$rc"; }
    fm_review_turn_still_before "$2" "$(( $3 - 10 ))" "$(( $3 + 100 ))" && echo BEFORE || echo PAST' \
    _ "$ROOT/bin" "$d/root" "$hard_end" "$d/clock" 2>/dev/null)
  assert_equals PAST "$out" "a clock reading past the hard end passed because it was compared only with the turn's end"
  pass "the last clock reading is compared with both the turn's end and the hard end"
}

# Another review's abort, or a spawn that queued for the lane lock, cannot act
# on evidence that changed while it waited.
test_fresh_evidence_under_the_lock() {
  local c rc out spawn_pid
  # A refused review never removes another review's turn.
  c=$(make_case abort-other)
  write_brief "$c/alpha" job-35 "$PR_A" " Another reviewer."
  add_item "$c/alpha" job-35
  grant_turn "$c"
  local id
  id=$(kv "$(turn_file "$c")" turn_id)
  full "$c"
  rc=0; out=$(spawn_in "$c" alpha job-35 $((T1 + 3))) || rc=$?
  assert_queued "$c/alpha" job-35 "$rc" "$out" "another review refused during the turn"
  assert_equals "$id" "$(kv "$(turn_file "$c")" turn_id)" "another review's refusal removed the live turn"
  # A hold placed while the build waits for the lane lock.
  local change
  for change in hold switch-off expiry; do
    c=$(make_case "queued-$change")
    if [ "$change" = expiry ]; then
      write_brief "$c/beta" job-45
      add_item "$c/beta" job-45
      grant_turn "$c"
      worktree_for "$c" beta job-45 "$T1"
      printf '%s\n' "$((T1 + 1))" > "$c/clock"
      task=job-45
    else
      refuse_review_at_t0 "$c"
      open_one "$c"
      printf '%s\n' "$T1" > "$c/clock"
      task=$BUILD
    fi
    hold_lock "$c/root/state/.lane-admission.lock"
    ( FM_REVIEW_TURNS_NOW_FILE="$c/clock" spawn_in "$c" beta "$task" "$T1" > "$c/q.out" 2>&1; echo $? > "$c/q.rc" ) &
    spawn_pid=$!
    wait_on_lock "$task"
    case "$change" in
      hold) tasks-axi hold "$REV" --reason "waiting on a decision" --kind captain --file "$c/alpha/data/backlog.md" >/dev/null ;;
      switch-off) printf 'off\n' > "$c/root/config/review-turns" ;;
      expiry) printf '%s\n' "$((T1 + TURN))" > "$c/clock" ;;
    esac
    release_lock
    wait "$spawn_pid" 2>/dev/null || true
    rc=$(cat "$c/q.rc")
    assert_launched "$c/beta" "$task" "$rc" "$(cat "$c/q.out")" "a build that queued for the lane lock before a $change"
    assert_not_contains "$(cat "$c/q.out")" "holds the next opening" "a build yielded on evidence from before a $change"
  done
  # The clock moves while the lane gate runs under the lock, or while the
  # backlog of the review about to be granted is read: the decision uses the
  # clock at that point, so it neither honours an expired turn nor writes a
  # grant across the hard end.
  local hard_end=1799020740
  for change in gate-expiry gate-cutoff read-cutoff; do
    c=$(make_case "$change")
    if [ "$change" = gate-expiry ]; then
      write_brief "$c/beta" job-45
      add_item "$c/beta" job-45
      grant_turn "$c"
      open_one "$c"
      printf '%s\n' "$((T1 + 1))" > "$c/clock"
      printf '%s\n' "$((T1 + TURN))" > "$c/gate.clock"
      task=job-45
    else
      refuse_at "$c" alpha "$REV" $((hard_end - 100))
      open_one "$c"
      printf '%s\n' "$((hard_end - 5))" > "$c/clock"
      if [ "$change" = gate-cutoff ]; then
        printf '%s\n' "$hard_end" > "$c/gate.clock"
      else
        printf '%s\n' "$hard_end" > "$c/axi.clock"
        : > "$c/gate.arm"
      fi
      task=$BUILD
    fi
    rc=0; out=$(FM_REVIEW_TURNS_NOW_FILE="$c/clock" spawn_in "$c" beta "$task" "$T1") || rc=$?
    [ "$change" != read-cutoff ] || assert_present "$c/axi.armed" "the fixture never armed the backlog read"
    assert_launched "$c/beta" "$task" "$rc" "$out" "a build whose clock moved ($change)"
    assert_not_contains "$out" "holds the next opening" "a build yielded on a clock from before the decision ($change)"
    if [ "$change" = gate-expiry ]; then
      assert_contains "$(retry_scan "$c" beta $((T1 + TURN)))" "check: review-turn-retry $BUILD" "the expired turn's build was not asked for again"
    else
      assert_absent "$(turn_file "$c")" "a grant crossed the hard end ($change)"
    fi
  done
  # The switch goes off between a grant and its prompt: the prompt is dropped,
  # and the granting build's deferral still names the review and its turn.
  c=$(make_case prompt-after-off)
  grant_turn "$c"
  printf 'off\n' > "$c/root/config/review-turns"
  mkdir -p "$c/root/state/review-turns/prompts"
  printf 'turn_id=t1\nhome=%s\ntask=%s\nends_at=%s\n' "$c/alpha" "$REV" "$((T1 + TURN))" > "$c/root/state/review-turns/prompts/t1"
  out=$(bash -c '. "$1/fm-wake-lib.sh"; . "$1/fm-dispatch-facts-lib.sh"; . "$1/fm-review-turn-lib.sh"
    FM_REVIEW_TURN_ID=t1 FM_REVIEW_TURN_TASK=$3 FM_REVIEW_TURN_ENDS=$4
    fm_review_turn_send_prompt "$2" t1 "$4" && echo SENT
    printf "%s|%s|%s\n" "$FM_REVIEW_TURN_ID" "$FM_REVIEW_TURN_TASK" "$FM_REVIEW_TURN_ENDS"' _ "$ROOT/bin" "$c/root" "$REV" "$((T1 + 1))" 2>/dev/null)
  assert_equals "t1|$REV|$((T1 + 1))" "$out" "a prompt dropped after a switch-off changed the granting build's turn details"
  assert_absent "$c/root/state/review-turns/prompts/t1" "a prompt for a switched-off turn was kept"
  pass "another review's refusal leaves a live turn alone; a build that waited for the lane lock reads the hold, the switch, and the clock again under it; the clock is read again after the lane gate and after the granted review's backlog read; and a prompt dropped after a switch-off leaves the grant's details intact"
}

test_race_two_homes_and_third_contender() {
  local c run pids p rc launched yielded f yield_runs=0
  for run in 1 2 3 4 5 6 7 8 9 10; do
    c=$(make_case "race-$run")
    make_home "$c" gamma >/dev/null
    write_brief "$c/gamma" job-60
    add_item "$c/gamma" job-60
    refuse_review_at_t0 "$c"
    worktree_for "$c" alpha "$REV" "$T1"
    worktree_for "$c" beta "$BUILD" "$T1"
    worktree_for "$c" gamma job-60 "$T1"
    open_one "$c"
    pids=''
    for p in "alpha:$REV" "beta:$BUILD" gamma:job-60; do
      ( spawn_in "$c" "${p%%:*}" "${p#*:}" "$T1" > "$c/race-${p#*:}.out" 2>&1
        echo $? > "$c/race-${p#*:}.rc" ) &
      pids="$pids $!"
    done
    # shellcheck disable=SC2086
    wait $pids
    launched=0
    for p in "alpha:$REV" "beta:$BUILD" gamma:job-60; do
      rc=$(cat "$c/race-${p#*:}.rc")
      case "$rc" in
        0) launched=$((launched + 1)); assert_launched "$c/${p%%:*}" "${p#*:}" 0 "$(cat "$c/race-${p#*:}.out")" "run $run: ${p#*:}" ;;
        "$DEFER_EXIT") assert_queued "$c/${p%%:*}" "${p#*:}" "$rc" "$(cat "$c/race-${p#*:}.out")" "run $run: ${p#*:}" ;;
        *) fail "run $run: ${p#*:} exited $rc: $(cat "$c/race-${p#*:}.out")" ;;
      esac
    done
    assert_equals 1 "$launched" "run $run: one opening must launch exactly one task"
    assert_present "$c/alpha/state/$REV.meta" "run $run: the waiting review did not get the one opening"
    assert_absent "$(turn_file "$c")" "run $run: a turn was left after the review started"
    assert_absent "$c/root/state/.lane-admission.lock" "run $run: the lane lock was left held"
    [ "$(grep -c 'new-window' "$c/calls.log")" = 1 ] || fail "run $run: duplicate launches: $(grep -c new-window "$c/calls.log")"
    retry_scan "$c" beta $((T1 + TURN)) >/dev/null
    retry_scan "$c" gamma $((T1 + TURN)) >/dev/null
    for p in "beta:$BUILD" gamma:job-60; do
      yielded=0
      [ ! -f "$c/${p%%:*}/state/review-turn-yields/${p#*:}" ] || { yielded=1; yield_runs=$((yield_runs + 1)); }
      assert_equals "$yielded" "$(retry_wakes "$c/${p%%:*}" "${p#*:}")" "run $run: ${p#*:} must get one retry exactly when it yielded"
      [ -z "$(ls "$c/${p%%:*}/state/review-turn-retry" 2>/dev/null)" ] || fail "run $run: ${p#*:} kept a retry record"
    done
    for f in "$c/alpha/data/$REV/brief.md" "$c/beta/data/$BUILD/brief.md" "$c/gamma/data/job-60/brief.md"; do
      assert_present "$f" "run $run: a task lost its brief"
    done
  done
  pass "ten races of two homes and a third contender for exactly one opening: the waiting review launches once, nothing else launches, nobody waits inside a lock, and each build that yielded is retried exactly once ($yield_runs yields across the ten)"
}

test_no_renewal_no_starvation() {
  local c rc out id ends k
  c=$(make_case renew)
  make_home "$c" gamma >/dev/null
  write_brief "$c/gamma" job-60
  add_item "$c/gamma" job-60
  write_brief "$c/gamma" job-61
  add_item "$c/gamma" job-61
  grant_turn "$c"
  id=$(kv "$(turn_file "$c")" turn_id)
  ends=$(kv "$(turn_file "$c")" ends_at)
  for k in 1 2 3; do
    rc=0; out=$(spawn_in "$c" beta "$BUILD" $((T1 + k))) || rc=$?
    assert_queued "$c/beta" "$BUILD" "$rc" "$out" "repeated attempt $k"
    assert_equals "$id $ends" "$(kv "$(turn_file "$c")" turn_id) $(kv "$(turn_file "$c")" ends_at)" "repeated attempt $k renewed the turn"
  done
  rc=0; out=$(spawn_in "$c" gamma job-60 $((T1 + 4))) || rc=$?
  assert_queued "$c/gamma" job-60 "$rc" "$out" "a new build during the live turn"
  assert_equals "$ends" "$(kv "$(turn_file "$c")" ends_at)" "a new build renewed the turn"
  # The review never came: after its end time nobody yields again.
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$ends") || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the yielded build after the turn ended"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" gamma job-60 $((ends + 1))) || rc=$?
  assert_launched "$c/gamma" job-60 "$rc" "$out" "the second yielded build after the turn ended"
  open_one "$c"
  rc=0; out=$(spawn_in "$c" gamma job-61 $((ends + 2))) || rc=$?
  assert_launched "$c/gamma" job-61 "$rc" "$out" "a fresh build after the review's one turn was spent"
  assert_absent "$(turn_file "$c")" "the spent review was granted a second turn"
  pass "repeated attempts and new builds during a turn never move its end time, and once it ends no build yields again and the spent review gets no second turn"
}

test_relaunch_running_and_uncongested_untouched() {
  local c rc out
  c=$(make_case uncongested)
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta "$BUILD" "$T1") || rc=$?
  assert_launched "$c/beta" "$BUILD" "$rc" "$out" "an uncongested start"
  assert_absent "$c/root/state/review-turns" "an uncongested start wrote review-turn records"
  assert_absent "$c/beta/state/review-turn-yields" "an uncongested start recorded a yield"
  # Running work and a relaunch, with a live turn standing.
  c=$(make_case relaunch)
  write_brief "$c/beta" job-46
  add_item "$c/beta" job-46
  open_one "$c"
  rc=0; out=$(spawn_in "$c" beta job-46 $((T0 - 60))) || rc=$?
  assert_launched "$c/beta" job-46 "$rc" "$out" "the running build"
  grant_turn "$c"
  rc=0
  out=$(PATH="$c/fakebin:$PATH" FM_ROOT_OVERRIDE='' FM_HOME="$c/beta" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_REVIEW_TURNS_NOW=$((T1 + 5)) FM_REVIEW_TURN_TIMER=0 FM_FAKE_CASE="$c" FM_FAKE_PANE_COMMAND=zsh \
    FM_FAKE_PANE_PATH="$c/wt-beta-job-46" FM_FAKE_CALL_LOG="$c/calls.log" \
    "$SPAWN" job-46 --relaunch 2>&1) || rc=$?
  expect_code 0 "$rc" "the relaunch during a live turn: $out"
  assert_contains "$out" "job-46" "the relaunch did not name its task"
  assert_not_contains "$out" "holds the next opening" "a relaunch yielded to a review turn"
  assert_not_contains "$out" "deferred:" "a relaunch was deferred"
  assert_absent "$c/beta/state/review-turn-yields/job-46" "a relaunch recorded a yield"
  assert_present "$(turn_file "$c")" "a relaunch took or cleared the review's turn"
  assert_equals 0 "$(retry_wakes "$c/beta" job-46)" "a running build was sent a retry"
  pass "an uncongested start writes nothing, and a relaunch (which succeeds) or running work is never deferred, yielded, or retried by a review turn"
}

# The watcher's poll only runs the scan when a retry is due, and then
# delivers its line.
test_watcher_backstop() {
  local c out
  c=$(make_case watcher)
  grant_turn "$c"
  out=$(FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" \
    FM_REVIEW_TURNS_NOW=$((T1 + 1)) bash -c '
      . "$1"
      fm_run_timed() { echo "SCANNED"; }
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_equals QUIET "$out" "the watcher ran the scan before any retry was due"
  out=$(FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" \
    FM_REVIEW_TURNS_NOW=$((T1 + TURN)) bash -c '
      . "$1"
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_contains "$out" "WOKE check: review-turn-retry $BUILD" "the watcher's poll did not deliver a due retry"
  out=$(FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" bash -c '
      . "$1"
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_equals QUIET "$out" "a watcher with no retry record must do nothing"
  # A granting spawn killed before prompting: any home's next poll sends the
  # prompt while the turn is live, long before the build's retry is due.
  c=$(make_case watcher-prompt)
  refuse_review_at_t0 "$c"
  open_one "$c"
  FM_REVIEW_TURN_TEST_KILL=after-turn spawn_in "$c" beta "$BUILD" "$T1" >/dev/null 2>&1 || true
  assert_equals 0 "$(prompt_wakes "$c/alpha" "$REV")" "the killed spawn prompted the owner"
  out=$(FM_HOME="$c/alpha" FM_STATE_OVERRIDE="$c/alpha/state" FM_CONFIG_OVERRIDE="$c/alpha/config" \
    FM_REVIEW_TURNS_NOW=$((T1 + 1)) bash -c '
      . "$1"
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_equals QUIET "$out" "sending a prompt must not deliver a retry"
  assert_equals 1 "$(prompt_wakes "$c/alpha" "$REV")" "the watcher's poll did not send the prompt a killed spawn left"
  assert_equals 1 "$(kv "$(wait_file "$c" "$REV").spent" prompted)" "the prompt the watcher sent did not mark the wait prompted"
  pass "the watcher's poll leaves a retry that is not yet due alone, delivers a due one, sends a prompt a killed spawn left, and does nothing without a record"
}

# Records this version writes stay readable by the version before it: that
# version's bin/ (the merge base with main) spawns over a home holding every
# new record exactly as over a home without them, and its ledger writer accepts
# the waits this version records.
test_previous_version_reads_new_records() {
  local base prev c rc out label
  base=$(git -C "$ROOT" merge-base HEAD main 2>/dev/null || git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null) || base=
  if [ -z "$base" ] || git -C "$ROOT" cat-file -e "$base:bin/fm-review-turn-lib.sh" 2>/dev/null; then
    pass "# skip no earlier version without review turns is reachable from this checkout"
    return 0
  fi
  prev="$TMP_ROOT/prev"
  mkdir -p "$prev"
  fm_git_init_commit "$prev"
  git -C "$ROOT" archive "$base" bin | tar -x -C "$prev" || fail "could not unpack the previous version's bin/"
  for label in with-records without-records; do
    c=$(make_case "prev-$label")
    touch "$c/beta/config/fleet-ledger"
    if [ "$label" = with-records ]; then
      touch "$c/alpha/config/fleet-ledger"
      grant_turn "$c"
      assert_present "$c/beta/state/review-turn-yields/$BUILD" "the fixture holds no yield record"
      assert_present "$(wait_file "$c" "$REV").spent" "the fixture holds no spent record"
    fi
    open_one "$c"
    rc=0
    out=$(SPAWN="$prev/bin/fm-spawn.sh" spawn_in "$c" beta "$BUILD" $((T1 + 5))) || rc=$?
    assert_launched "$c/beta" "$BUILD" "$rc" "$out" "the previous version's spawn ($label)"
    assert_not_contains "$out" "holds the next opening" "the previous version's spawn read a review-turn record ($label)"
    FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" \
      "$prev/bin/fm-fleet-ledger.sh" waiting job-49 fm:capacity reviewer --origin "$REV" >/dev/null 2>&1 ||
      fail "the previous version's ledger writer refused a reviewer wait ($label)"
    jq -e . "$c/beta/state/fleet-ledger.jsonl" >/dev/null 2>&1 || fail "the ledger is not readable JSON lines ($label)"
  done
  if grep -rlq 'review-turn' "$prev/bin"; then
    fail "the previous version already reads review-turn records"
  fi
  pass "the previous version spawns over every review-turn record as if none existed, and its ledger accepts the waits this version records"
}

# shellcheck disable=SC2086 # FM_REVIEW_TURNS_ONLY names test functions, space separated.
fm_test_run ${FM_REVIEW_TURNS_ONLY:-test_replay_one_opening_review_goes_first \
  test_replay_held_review_build_goes \
  test_earliest_deferral_and_stable_ties \
  test_no_priority_without_machine_pressure_evidence \
  test_off_expired_and_malformed_change_nothing \
  test_reviewer_refused_build_retried_within_30s \
  test_turn_ends_cancelled_held_owner_dead_restart_expired_off \
  test_prompt_delivery_keeps_turn \
  test_killed_yielder_leaves_retry_and_prompt \
  test_sender_death_is_bounded_and_once \
  test_uncommitted_prompt_survives_watcher \
  test_clock_at_decision_and_commit \
  test_prompt_kept_when_grant_commits_mid_read \
  test_retries_queued_before_ledger_writes \
  test_one_reading_against_both_ends \
  test_fresh_evidence_under_the_lock \
  test_race_two_homes_and_third_contender \
  test_no_renewal_no_starvation \
  test_relaunch_running_and_uncongested_untouched \
  test_watcher_backstop \
  test_previous_version_reads_new_records}
