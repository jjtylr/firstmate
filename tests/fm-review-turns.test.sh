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
    [ -z "${FM_FAKE_OPENING_FLAG:-}" ] || touch "$FM_FAKE_OPENING_FLAG"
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

worktree_for() {  # <case-dir> <home-name> <id> <now>: make spawn_in's worktree ahead of a race
  local wt="$1/wt-$2-$3"
  [ -d "$wt" ] || git -C "$1/project-$2" worktree add --quiet -b "wt-$3-$4" "$wt"
}

# retry_scan <case-dir> <home-name> <now>: the yielding home's per-poll check.
retry_scan() {
  FM_REVIEW_TURNS_NOW="$3" "$ROOT/bin/fm-review-turn-lib.sh" retry-scan "$1/$2" 2>&1
}

retry_wakes() {  # <home> <task>: how many retry wakes that home holds for the task
  awk -F '\t' -v k="review-turn-retry:$2" '$3 == "check" && $4 == k { n++ } END { print n + 0 }' "$1/state/.wake-queue" 2>/dev/null || echo 0
}

# grant_turn <case-dir>: the replay up to the grant - review-a refused at T0,
# one opening, build-b yields at T1 and review-a holds the turn until T1 + 90.
grant_turn() {
  local rc=0 out
  refuse_review_at_t0 "$1"
  rm -f "$1/pressure.flag"
  out=$(spawn_in "$1" beta build-b "$T1") || rc=$?
  assert_queued "$1/beta" build-b "$rc" "$out" "the fresh build with a waiting review"
  assert_present "$1/root/state/review-turns/turn" "no turn was granted"
  assert_present "$1/beta/state/review-turn-retry/build-b" "the yielding build has no retry record"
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


test_reviewer_refused_build_retried_within_30s() {
  local c rc out started
  # The review's retry meets machine pressure again (the lane gate).
  c=$(make_case refused-lane)
  grant_turn "$c"
  touch "$c/pressure.flag"
  started=$(date +%s)
  rc=0; out=$(spawn_in "$c" alpha review-a $((T1 + 5))) || rc=$?
  assert_queued "$c/alpha" review-a "$rc" "$out" "the review whose retry is refused"
  assert_absent "$c/root/state/review-turns/turn" "a review that could not start kept its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" build-b)" "the yielded build was not retried when the review could not start"
  [ "$(($(date +%s) - started))" -lt 30 ] || fail "the retry took 30 s or more"
  assert_contains "$(cat "$c/beta/state/.wake-queue")" "review review-a could not start" "the retry must say why the turn ended"
  assert_absent "$c/beta/state/review-turn-retry/build-b" "a sent retry kept its record"
  [ -n "$(kv "$(wait_file "$c" review-a)" turn)" ] || fail "the review's spent turn was cleared, so it could be granted again"
  # The retry runs under the normal limits, and the review gets no second turn.
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b $((T1 + 6))) || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the yielded build's retry"
  assert_absent "$c/root/state/review-turns/turn" "a spent review was granted a second turn"
  # The review's retry is refused before the lane gate (its project limit).
  c=$(make_case refused-project)
  grant_turn "$c"
  printf 'project-alpha 1\n' > "$c/root/config/project-capacity"
  printf 'kind=ship\nproject=%s\n' "$c/project-alpha" > "$c/alpha/state/busy.meta"
  rc=0; out=$(spawn_in "$c" alpha review-a $((T1 + 5))) || rc=$?
  assert_queued "$c/alpha" review-a "$rc" "$out" "the review held back by its project limit"
  assert_absent "$c/root/state/review-turns/turn" "a review refused by its project limit kept its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" build-b)" "the yielded build was not retried after a project-limit refusal"
  # The review takes the turn: the build that granted it is retried at once.
  c=$(make_case taken)
  grant_turn "$c"
  rc=0; out=$(spawn_in "$c" alpha review-a $((T1 + 5))) || rc=$?
  assert_launched "$c/alpha" review-a "$rc" "$out" "the review taking its turn"
  assert_equals 1 "$(retry_wakes "$c/beta" build-b)" "the yielded build was not retried when the review started"
  assert_contains "$(cat "$c/beta/state/.wake-queue")" "review review-a took its turn and started" "the retry must say the review started"
  [ -z "$(retry_scan "$c" beta $((T1 + 20)))" ] || fail "a retry already sent was sent again"
  pass "a review that cannot start gives its turn up at once and the build that yielded is retried within 30 s, under the normal limits; a review that starts frees the build the same way"
}

# One case per way a turn can end; each asserts the turn is live first, then
# that the yielding home's next poll sends exactly one retry.
test_turn_ends_cancelled_held_owner_dead_restart_expired_off() {
  local c how out
  for how in cancelled held owner-dead restart expired off; do
    c=$(make_case "end-$how")
    grant_turn "$c"
    out=$(retry_scan "$c" beta $((T1 + 5)))
    [ -z "$out" ] || fail "$how: a live turn sent a retry: $out"
    local now=$((T1 + 20))
    case "$how" in
      cancelled) rm -f "$c/alpha/data/review-a/brief.md" ;;
      held) tasks-axi hold review-a --reason "waiting on a decision" --kind captain --file "$c/alpha/data/backlog.md" >/dev/null || fail "could not hold review-a" ;;
      owner-dead) rm -rf "$c/alpha/state/.watch.lock" ;;
      restart)
        # The machine went down mid-send: the owner's watcher is gone and the
        # yielding home's claimed retry was never sent.
        rm -rf "$c/alpha/state/.watch.lock"
        mv "$c/beta/state/review-turn-retry/build-b" "$c/beta/state/review-turn-retry/build-b.claimed.99999"
        touch -t 202001010000 "$c/beta/state/review-turn-retry/build-b.claimed.99999"
        ;;
      expired)
        out=$(retry_scan "$c" beta $((T1 + 89)))
        [ -z "$out" ] || fail "expired: the turn ended before its end time"
        now=$((T1 + 90))
        ;;
      off) printf 'off\n' > "$c/root/config/review-turns" ;;
    esac
    out=$(retry_scan "$c" beta "$now")
    assert_contains "$out" "check: review-turn-retry build-b" "$how: the yielding home's poll sent no retry"
    assert_equals 1 "$(retry_wakes "$c/beta" build-b)" "$how: the build must get exactly one retry"
    [ -z "$(ls "$c/beta/state/review-turn-retry" 2>/dev/null)" ] || fail "$how: retry records were left: $(ls "$c/beta/state/review-turn-retry")"
    [ -z "$(retry_scan "$c" beta $((now + 15)))" ] || fail "$how: the retry was sent twice"
  done
  # The watcher's own poll runs the scan and delivers its line.
  c=$(make_case end-watcher)
  grant_turn "$c"
  out=$(FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" \
    FM_REVIEW_TURNS_NOW=$((T1 + 90)) bash -c '
      . "$1"
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_contains "$out" "WOKE check: review-turn-retry build-b" "the watcher's poll did not deliver the retry"
  out=$(FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" bash -c '
      . "$1"
      wake() { printf "WOKE %s\n" "$1"; exit 0; }
      review_turn_retry_tick
      echo QUIET' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null)
  assert_equals QUIET "$out" "a watcher with no retry record must do nothing"
  pass "a cancelled, held, ownerless, restarted, expired, or switched-off turn reads ended and the yielding home's next poll sends one retry, so a build waits at most the turn plus one poll"
}

test_race_two_homes_and_third_contender() {
  local c run pids p rc launched yielded f out yield_runs=0
  for run in 1 2 3 4 5 6 7 8 9 10; do
    c=$(make_case "race-$run")
    make_home "$c" gamma >/dev/null
    write_brief "$c/gamma" build-g
    add_item "$c/gamma" build-g
    refuse_review_at_t0 "$c"
    worktree_for "$c" alpha review-a "$T1"
    worktree_for "$c" beta build-b "$T1"
    worktree_for "$c" gamma build-g "$T1"
    rm -f "$c/pressure.flag"
    pids=''
    for p in alpha:review-a beta:build-b gamma:build-g; do
      ( FM_FAKE_OPENING_FLAG="$c/pressure.flag" spawn_in "$c" "${p%%:*}" "${p#*:}" "$T1" > "$c/race-${p#*:}.out" 2>&1
        echo $? > "$c/race-${p#*:}.rc" ) &
      pids="$pids $!"
    done
    # shellcheck disable=SC2086
    wait $pids
    launched=0
    for p in alpha:review-a beta:build-b gamma:build-g; do
      rc=$(cat "$c/race-${p#*:}.rc")
      case "$rc" in
        0) launched=$((launched + 1)); assert_launched "$c/${p%%:*}" "${p#*:}" 0 "$(cat "$c/race-${p#*:}.out")" "run $run: ${p#*:}" ;;
        "$DEFER_EXIT") assert_queued "$c/${p%%:*}" "${p#*:}" "$rc" "$(cat "$c/race-${p#*:}.out")" "run $run: ${p#*:}" ;;
        *) fail "run $run: ${p#*:} exited $rc: $(cat "$c/race-${p#*:}.out")" ;;
      esac
    done
    assert_equals 1 "$launched" "run $run: one opening must launch exactly one task"
    assert_present "$c/alpha/state/review-a.meta" "run $run: the waiting review did not get the one opening"
    assert_absent "$c/root/state/review-turns/turn" "run $run: a turn was left after the review started"
    assert_absent "$c/root/state/.lane-admission.lock" "run $run: the lane lock was left held"
    [ "$(grep -c 'new-window' "$c/calls.log")" = 1 ] || fail "run $run: duplicate launches: $(grep -c new-window "$c/calls.log")"
    # Every build that yielded is retried exactly once.
    retry_scan "$c" beta $((T1 + 15)) >/dev/null
    retry_scan "$c" gamma $((T1 + 15)) >/dev/null
    for p in beta:build-b gamma:build-g; do
      yielded=0
      [ ! -f "$c/${p%%:*}/state/review-turn-yields/${p#*:}" ] || { yielded=1; yield_runs=$((yield_runs + 1)); }
      assert_equals "$yielded" "$(retry_wakes "$c/${p%%:*}" "${p#*:}")" "run $run: ${p#*:} must get one retry exactly when it yielded"
      [ -z "$(ls "$c/${p%%:*}/state/review-turn-retry" 2>/dev/null)" ] || fail "run $run: ${p#*:} kept a retry record"
    done
    for f in "$c/alpha/data/review-a/brief.md" "$c/beta/data/build-b/brief.md" "$c/gamma/data/build-g/brief.md"; do
      assert_present "$f" "run $run: a task lost its brief"
    done
  done
  pass "ten races of two homes and a third contender for one opening: the waiting review launches once, nothing else launches, nobody waits inside a lock, and each build that yielded is retried exactly once ($yield_runs yields across the ten)"
}

test_no_renewal_no_starvation() {
  local c rc out id ends k
  c=$(make_case renew)
  make_home "$c" gamma >/dev/null
  write_brief "$c/gamma" build-g
  add_item "$c/gamma" build-g
  write_brief "$c/gamma" build-h
  add_item "$c/gamma" build-h
  grant_turn "$c"
  id=$(kv "$c/root/state/review-turns/turn" turn_id)
  ends=$(kv "$c/root/state/review-turns/turn" ends_at)
  for k in 1 2 3; do
    rc=0; out=$(spawn_in "$c" beta build-b $((T1 + k))) || rc=$?
    assert_queued "$c/beta" build-b "$rc" "$out" "repeated attempt $k"
    assert_equals "$id $ends" "$(kv "$c/root/state/review-turns/turn" turn_id) $(kv "$c/root/state/review-turns/turn" ends_at)" "repeated attempt $k renewed the turn"
  done
  rc=0; out=$(spawn_in "$c" gamma build-g $((T1 + 4))) || rc=$?
  assert_queued "$c/gamma" build-g "$rc" "$out" "a new build during the live turn"
  assert_equals "$ends" "$(kv "$c/root/state/review-turns/turn" ends_at)" "a new build renewed the turn"
  # The review never came: after its end time nobody yields again.
  rc=0; out=$(spawn_in "$c" beta build-b "$ends") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "the yielded build after the turn ended"
  rc=0; out=$(spawn_in "$c" gamma build-g $((ends + 1))) || rc=$?
  assert_launched "$c/gamma" build-g "$rc" "$out" "the second yielded build after the turn ended"
  rc=0; out=$(spawn_in "$c" gamma build-h $((ends + 2))) || rc=$?
  assert_launched "$c/gamma" build-h "$rc" "$out" "a fresh build after the review's one turn was spent"
  assert_absent "$c/root/state/review-turns/turn" "the spent review was granted a second turn"
  pass "repeated attempts and new builds during a turn never move its end time, and once it ends no build yields again and the spent review gets no second turn"
}

test_relaunch_running_and_uncongested_untouched() {
  local c rc out
  # Uncongested: the switch is on and nothing waits.
  c=$(make_case uncongested)
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-b "$T1") || rc=$?
  assert_launched "$c/beta" build-b "$rc" "$out" "an uncongested start"
  assert_absent "$c/root/state/review-turns" "an uncongested start wrote review-turn records"
  assert_absent "$c/beta/state/review-turn-yields" "an uncongested start recorded a yield"
  # Running work and a relaunch, with a live turn standing.
  c=$(make_case relaunch)
  write_brief "$c/beta" build-r
  add_item "$c/beta" build-r
  rm -f "$c/pressure.flag"
  rc=0; out=$(spawn_in "$c" beta build-r $((T0 - 60))) || rc=$?
  assert_launched "$c/beta" build-r "$rc" "$out" "the running build"
  touch "$c/pressure.flag"
  grant_turn "$c"
  rc=0
  out=$(PATH="$c/fakebin:$PATH" FM_ROOT_OVERRIDE='' FM_HOME="$c/beta" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_REVIEW_TURNS_NOW=$((T1 + 5)) FM_FAKE_PANE_PATH="$c/wt-beta-build-r" FM_FAKE_CALL_LOG="$c/calls.log" \
    "$SPAWN" build-r --relaunch 2>&1) || rc=$?
  assert_not_contains "$out" "holds the next opening" "a relaunch yielded to a review turn"
  assert_not_contains "$out" "deferred:" "a relaunch was deferred"
  assert_absent "$c/beta/state/review-turn-yields/build-r" "a relaunch recorded a yield"
  assert_present "$c/root/state/review-turns/turn" "a relaunch took or cleared the review's turn"
  assert_equals 0 "$(retry_wakes "$c/beta" build-r)" "a running build was sent a retry"
  [ "$(cat "$c/alpha/state/build-a.meta")" = "$(printf 'kind=ship\npr=https://example.invalid/pr/1')" ] || fail "the reviewed build's record changed"
  pass "an uncongested start writes nothing, and a relaunch or running work is never deferred, yielded, or retried by a review turn"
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
      assert_present "$c/beta/state/review-turn-yields/build-b" "the fixture holds no yield record"
      assert_present "$(wait_file "$c" review-a)" "the fixture holds no waiting record"
      # A home rolled back mid-turn: the previous version's watcher and spawn
      # must not care.
    else
      rm -f "$c/pressure.flag"
    fi
    rc=0
    out=$(SPAWN="$prev/bin/fm-spawn.sh" spawn_in "$c" beta build-b $((T1 + 5))) || rc=$?
    assert_launched "$c/beta" build-b "$rc" "$out" "the previous version's spawn ($label)"
    assert_not_contains "$out" "holds the next opening" "the previous version's spawn read a review-turn record ($label)"
    FM_HOME="$c/beta" FM_STATE_OVERRIDE="$c/beta/state" FM_CONFIG_OVERRIDE="$c/beta/config" \
      "$prev/bin/fm-fleet-ledger.sh" waiting build-x fm:capacity reviewer --origin review-a >/dev/null 2>&1 ||
      fail "the previous version's ledger writer refused a reviewer wait ($label)"
    jq -e . "$c/beta/state/fleet-ledger.jsonl" >/dev/null 2>&1 || fail "the ledger is not readable JSON lines ($label)"
  done
  if grep -rlq 'review-turn' "$prev/bin"; then
    fail "the previous version already reads review-turn records"
  fi
  pass "the previous version spawns over every review-turn record as if none existed, and its ledger accepts the waits this version records"
}

fm_test_run test_replay_one_opening_review_goes_first \
  test_replay_held_review_build_goes \
  test_earliest_deferral_and_stable_ties \
  test_no_priority_without_machine_pressure_evidence \
  test_off_and_expired_change_nothing \
  test_reviewer_refused_build_retried_within_30s \
  test_turn_ends_cancelled_held_owner_dead_restart_expired_off \
  test_race_two_homes_and_third_contender \
  test_no_renewal_no_starvation \
  test_relaunch_running_and_uncongested_untouched \
  test_previous_version_reads_new_records
