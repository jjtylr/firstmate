#!/usr/bin/env bash
# Review turns (bin/fm-review-turn-lib.sh, wired into bin/fm-spawn.sh): a
# review that machine pressure turned away gets one turn before another home's
# fresh build. Every case runs real spawns in isolated temporary homes - one
# root home holding the switch and the lane admission lock, and two local
# secondmate homes, alpha and beta, under it - with a fake terminal and
# worktree tool and a synthetic capacity reading: each home's lane cap is
# ample, and one shared reserve flag stands for machine pressure (present: no
# opening; removed: one opening). The clock is FM_REVIEW_TURNS_NOW.
#
# The replay follows the observed overlap: a review waited for capacity from
# 01:50:31 UTC and another team's fresh build started at 01:56:48 before it.
# shellcheck disable=SC2016 # fake commands are written as single-quoted scripts.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-turns)
DEFER_EXIT=75
T0=1797904231   # 2026-12-22T01:50:31Z, the review's first refusal
T1=$((T0 + 377)) # 2026-12-22T01:56:48Z, the fresh build's start
SLEEPERS="$TMP_ROOT/.sleepers"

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

write_brief() {  # <home> <id> [review-of]
  mkdir -p "$1/data/$2"
  {
    printf '# Task\n\n## Captain%ss intent\n\nRun a short task for %s.\n\n## Firstmate spec\n\n' "'" "$2"
    [ -z "${3:-}" ] || printf 'Review of: %s\n\n' "$3"
    printf 'Exercise review turns.\n\nDelivery contract: mode=no-mistakes\n'
  } > "$1/data/$2/brief.md"
}

add_item() {  # <home> <id>
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1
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

make_home() {  # <case-dir> <name>: a local secondmate home under the case's root
  local c=$1 home="$1/$2"
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$c/root" > "$home/.fm-secondmate-parent"
  printf '%s\n' codex > "$home/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$home/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '9\nadmit-spawns\nreserve-flag %s machine pressure\n' "$c/pressure.flag" > "$home/config/lane-capacity"
  fm_git_init_commit "$c/project-$2"
  fm_git_add_origin "$c/project-$2" "$c/project-$2.origin.git"
  record_live_watcher "$home"
}

# make_case <name> [switch-text]: root, alpha (owns review-a of build-a) and
# beta (owns build-b), with machine pressure on.
make_case() {
  local name=$1 c fakebin
  c="$TMP_ROOT/$name"
  mkdir -p "$c/root/state" "$c/root/config" "$c/root/data" "$c/v"
  fakebin=$(fm_fakebin "$c")
  : > "$c/calls.log"
  cat > "$fakebin/tmux" <<'SH'
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name= previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
esac
exit 0
SH
  printf 'printf "treehouse %%s\\n" "$*" >> "$FM_FAKE_CALL_LOG"\nexit 0\n' > "$fakebin/treehouse"
  printf '#!/usr/bin/env bash\n[ "${1:-}" = _NPROCESSORS_ONLN ] && { echo 64; exit 0; }\nexit 1\n' > "$fakebin/getconf"
  cat > "$fakebin/df" <<'SH'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/fake 999999999 1 104857600 1% /fake"
SH
  cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in
  hw.memsize) echo 107374182400 ;;
  kern.memorystatus_level) echo 60 ;;
  *) exec /usr/sbin/sysctl "$@" ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/powershell.exe"
  chmod +x "$fakebin"/*
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  mkdir -p "$c/proc"
  printf 'MemTotal:       104857600 kB\nMemAvailable:   62914560 kB\n' > "$c/proc/meminfo"
  if [ -d /proc ] && [ -r /proc/loadavg ]; then
    for e in /proc/*; do
      n=${e##*/}
      case "$n" in meminfo|*[!0-9]*) [ "$n" = meminfo ] || ln -s "$e" "$c/proc/$n" 2>/dev/null ;; esac
    done
  fi
  printf '%s\n' "${2-on}" > "$c/root/config/review-turns"
  make_home "$c" alpha
  make_home "$c" beta
  # The reviewed build, with its ready PR, holds alpha's state record.
  printf 'kind=ship\npr=https://example.invalid/pr/1\n' > "$c/alpha/state/build-a.meta"
  write_brief "$c/alpha" review-a build-a
  add_item "$c/alpha" review-a
  write_brief "$c/beta" build-b
  add_item "$c/beta" build-b
  touch "$c/pressure.flag"
  printf '%s\n' "$c"
}

spawn_in() {  # <case-dir> <home-name> <id> <now>
  local c=$1 name=$2 home="$1/$2" id=$3 now=$4 wt
  local -a proc=()
  wt="$c/wt-$name-$id"
  [ -d "$wt" ] || git -C "$c/project-$name" worktree add --quiet -b "wt-$id-$now" "$wt"
  [ ! -r /proc/loadavg ] || proc=(FM_PROC_ROOT_OVERRIDE="$c/proc")
  PATH="$c/fakebin:$PATH" env ${proc[@]+"${proc[@]}"} FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_REVIEW_TURNS_NOW="$now" \
    FM_FAKE_PANE_PATH="$wt" FM_FAKE_CALL_LOG="$c/calls.log" \
    "$SPAWN" "$id" "$c/project-$name" --mode no-mistakes --yolo off 2>&1
}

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

waits_dir() { printf '%s/root/state/review-turns/waits\n' "$1"; }
wait_file() {  # <case-dir> <task>
  local f
  for f in "$(waits_dir "$1")"/*--"$2"; do [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }; done
  return 0
}
kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

# The review is refused for machine pressure at T0; the wait record proves it.
refuse_review_at_t0() {  # <case-dir>
  local rc=0 out
  out=$(spawn_in "$1" alpha review-a "$T0") || rc=$?
  assert_queued "$1/alpha" review-a "$rc" "$out" "the review under machine pressure"
  assert_contains "$out" "machine pressure" "the review's refusal must be the lane gate's"
  [ -n "$(wait_file "$1" review-a)" ] || fail "a machine-pressure refusal of a review wrote no waiting record"
  assert_equals "$T0" "$(kv "$(wait_file "$1" review-a)" deferred_at)" "the waiting record must keep the first refusal's time"
}

# --- cases ------------------------------------------------------------------

test_replay_one_opening_review_goes_first() {
  local c rc out wake
  c=$(make_case replay)
  touch "$c/alpha/config/fleet-ledger" "$c/beta/config/fleet-ledger"
  refuse_review_at_t0 "$c"
  # A second refusal keeps the original deferral.
  rc=0; out=$(spawn_in "$c" alpha review-a $((T0 + 60))) || rc=$?
  assert_queued "$c/alpha" review-a "$rc" "$out" "the review refused again"
  assert_equals "$T0" "$(kv "$(wait_file "$c" review-a)" deferred_at)" "a repeated refusal must not move the original deferral"
  # One opening.
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_queued "$c/beta" build-b "$rc" "$out" "the fresh build with a waiting review"
  assert_contains "$out" "review review-a waited for machine capacity" "the build's deferral must name the review it yielded to"
  assert_absent "$c/root/state/.lane-admission.lock" "the yielding build left the lane lock held"
  assert_present "$c/root/state/review-turns/turn" "no turn was granted"
  assert_equals "review-a $c/alpha build-b $c/beta" \
    "$(kv "$c/root/state/review-turns/turn" task) $(kv "$c/root/state/review-turns/turn" home) $(kv "$c/root/state/review-turns/turn" yielded_task) $(kv "$c/root/state/review-turns/turn" yielded_home)" \
    "the turn must record who yielded to whom"
  assert_equals "$((T1 + 90))" "$(kv "$c/root/state/review-turns/turn" ends_at)" "the turn must last the default 90 s"
  wake=$(cat "$c/alpha/state/.wake-queue" 2>/dev/null)
  assert_contains "$wake" "review-turn:review-a" "the owning home got no prompt"
  assert_contains "$wake" "since 2026-12-22T01:50:31Z" "the prompt must say since when the review waited"
  assert_present "$c/beta/state/review-turn-retry/build-b" "the yielding build has no retry record"
  [ ! -s "$c/beta/state/.wake-queue" ] || fail "the yielding home must not be prompted to retry before the turn ends"
  assert_equals '{"key":"fm:capacity","on":"reviewer","origin":"review-a"}' \
    "$(jq -c 'select(.event == "task.waiting" and .task == "build-b") | {key, on, origin}' "$c/beta/state/fleet-ledger.jsonl" | tail -1)" \
    "the yielding build's ledger wait must name the review it yielded to"
  assert_equals '{"key":"fm:capacity","on":"firstmate","origin":"build-b"}' \
    "$(jq -c 'select(.event == "task.waiting" and .task == "review-a") | {key, on, origin}' "$c/alpha/state/fleet-ledger.jsonl" | tail -1)" \
    "the granted review's ledger wait must name the build that yielded"
  # The owning home's prompt retry: the review takes the opening.
  rc=0; out=$(spawn_in "$c" alpha review-a $((T1 + 5))) || rc=$?
  assert_launched "$c/alpha" review-a "$rc" "$out" "the review's prompt retry"
  assert_absent "$c/root/state/review-turns/turn" "a taken turn was left behind"
  [ -z "$(wait_file "$c" review-a)" ] || fail "a started review kept its waiting record"
  # The build yielded once and does not yield again.
  rc=0; out=$(spawn_in "$c" beta build-b $((T1 + 10))) || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build after the review started"
  assert_absent "$c/beta/state/review-turn-yields/build-b" "a started build kept its yield record"
  pass "replay: with one opening the fresh build yields to the review machine pressure turned away at 01:50:31, the owning home is prompted once, the review's retry takes the opening, then the build starts"
}

test_replay_held_review_build_goes() {
  local c rc out
  c=$(make_case held)
  refuse_review_at_t0 "$c"
  tasks-axi hold review-a --reason "waiting on a decision" --kind captain --file "$c/alpha/data/backlog.md" >/dev/null ||
    fail "could not hold the review's item"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the fresh build with only a held review waiting"
  assert_absent "$c/root/state/review-turns/turn" "a held review was granted a turn"
  [ ! -s "$c/alpha/state/.wake-queue" ] || fail "a held review's home was prompted"
  assert_absent "$c/beta/state/review-turn-yields/build-b" "the build recorded a yield"
  pass "replay: with the same review held, the fresh build starts at once and nothing is granted"
}

test_earliest_deferral_and_stable_ties() {
  local c rc out run winner
  c=$(make_case order)
  write_brief "$c/beta" review-b build-c
  add_item "$c/beta" review-b
  printf 'kind=ship\npr=https://example.invalid/pr/3\n' > "$c/beta/state/build-c.meta"
  write_brief "$c/alpha" build-d
  add_item "$c/alpha" build-d
  # beta's review waited first: it gets the turn though alpha's is in the lower home.
  spawn_in "$c" beta review-b $((T0 - 30)) >/dev/null 2>&1
  refuse_review_at_t0 "$c"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" alpha build-d "$T1") || rc=$?
  assert_queued "$c/alpha" build-d "$rc" "$out" "the build with two waiting reviews"
  assert_equals review-b "$(kv "$c/root/state/review-turns/turn" task)" "the earliest deferral must get the turn"
  # Equal deferrals: the lower home path, then the task id, every time.
  for run in 1 2; do
    c=$(make_case "tie-$run")
    write_brief "$c/beta" review-b build-c
    add_item "$c/beta" review-b
    printf 'kind=ship\npr=https://example.invalid/pr/3\n' > "$c/beta/state/build-c.meta"
    write_brief "$c/alpha" build-d
    add_item "$c/alpha" build-d
    spawn_in "$c" beta review-b "$T0" >/dev/null 2>&1
    refuse_review_at_t0 "$c"
    rm -f "$c/pressure.flag"
    rc=0; out=$(spawn_in "$c" alpha build-d "$T1") || rc=$?
    assert_queued "$c/alpha" build-d "$rc" "$out" "the build with two equally old reviews (run $run)"
    winner=$(kv "$c/root/state/review-turns/turn" home)
    assert_equals "$c/alpha" "$winner" "equal deferrals must break the tie on the home path (run $run)"
  done
  pass "among eligible reviews the earliest original deferral gets the turn, and an equal deferral breaks the tie on the home path then task id, the same way every run"
}

test_no_priority_without_machine_pressure_evidence() {
  local c rc out
  # A review refused only by project capacity writes no waiting record.
  c=$(make_case project-limit)
  printf 'project-alpha 1\n' > "$c/root/config/project-capacity"
  rm -f "$c/pressure.flag"
  printf 'kind=ship\nproject=%s\n' "$c/project-alpha" > "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" alpha review-a "$T0") || rc=$?
  assert_queued "$c/alpha" review-a "$rc" "$out" "the review under its project limit"
  assert_contains "$out" "project project-alpha admits 1 worker" "the review's refusal must be the project limit"
  [ -z "$(wait_file "$c" review-a)" ] || fail "a refusal that was not machine pressure wrote a waiting record: $out"
  rm -f "$c/root/config/project-capacity" "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build after a project-limit refusal"
  # Replaced work: the brief now reviews something else.
  c=$(make_case replaced)
  refuse_review_at_t0 "$c"
  write_brief "$c/alpha" review-a build-z
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build when the review was replaced"
  [ -z "$(wait_file "$c" review-a)" ] || fail "a replaced review's waiting record was kept"
  # Stale: the reviewed build was cleaned up.
  c=$(make_case stale)
  refuse_review_at_t0 "$c"
  rm -f "$c/alpha/state/build-a.meta"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build when the reviewed work is gone"
  # An unrelated scout with no Review of: waits without priority.
  c=$(make_case scout)
  write_brief "$c/alpha" scout-x
  add_item "$c/alpha" scout-x
  rc=0; out=$(spawn_in "$c" alpha scout-x "$T0") || rc=$?
  assert_queued "$c/alpha" scout-x "$rc" "$out" "the plain task under machine pressure"
  [ -z "$(ls "$(waits_dir "$c")" 2>/dev/null)" ] || fail "a task with no Review of: fact wrote a waiting record"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build when only a plain task waited"
  # Unverified demand: a hand-written record for a task that already started.
  c=$(make_case unverified)
  refuse_review_at_t0 "$c"
  printf 'kind=ship\n' > "$c/alpha/state/review-a.meta"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build when the waiting record's task already started"
  # The owning home's watcher is down: no prompt could reach it.
  c=$(make_case owner-down)
  refuse_review_at_t0 "$c"
  rm -rf "$c/alpha/state/.watch.lock"
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the build when the review's home has no live watcher"
  pass "a project-limit refusal, replaced or stale work, a plain task, an already started task, and an unreachable owner give no review a turn"
}

test_off_and_expired_change_nothing() {
  local c rc out label
  for label in off expired malformed; do
    case "$label" in
      off) c=$(make_case "$label" off) ;;
      malformed) c=$(make_case "$label" "$(printf 'on\nturn-seconds 5')") ;;
      expired) c=$(make_case "$label") ;;
    esac
    local now0=$T0 now1=$T1
    [ "$label" != expired ] || { now0=1799020740; now1=$((now0 + 377)); }
    rc=0; out=$(spawn_in "$c" alpha review-a "$now0") || rc=$?
    assert_queued "$c/alpha" review-a "$rc" "$out" "the review ($label)"
    assert_absent "$c/root/state/review-turns" "review turns wrote records while $label"
    rm -f "$c/pressure.flag"
    rc=0; out=$(spawn_in "$c" beta build-b "$now1") || rc=$?
    assert_launched "$c/beta" build-b "$rc" "$out" "the build ($label)"
    assert_absent "$c/beta/state/review-turn-yields" "a build yielded while $label"
  done
  pass "with the switch off, malformed, or past 2027-01-03T23:59Z, a refused review writes nothing and the build starts as before"
}

fm_test_run test_replay_one_opening_review_goes_first \
  test_replay_held_review_build_goes \
  test_earliest_deferral_and_stable_ties \
  test_no_priority_without_machine_pressure_evidence \
  test_off_and_expired_change_nothing
