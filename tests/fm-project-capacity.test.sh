#!/usr/bin/env bash
# Behavior tests for project capacity admission: a project that declares how
# many workers it admits at once on this machine never gets a fresh worker
# launched beyond that number (bin/fm-project-capacity-lib.sh owns the
# contract; bin/fm-spawn.sh runs the check). The opt-in lane capacity spawn
# gate (config/lane-capacity admit-spawns; bin/fm-capacity.sh owns the verdict)
# is covered here too, because it defers through the same spawn path.
#
# Every case drives the real bin/fm-spawn.sh against a real project clone with
# an origin, fake tmux and treehouse binaries that log every call, and a real
# markdown backlog when tasks-axi is installed. A deferred spawn is judged by
# what it left behind - no task record, no rendered launch brief, no endpoint,
# no worktree allocation, and a backlog item still queued - never by wording
# alone.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-capacity)
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise project capacity admission.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

# A Firstmate home with its own backlog (when tasks-axi is installed) and a
# brief for every named task.
make_home() {  # <home> [task-id...]
  local home=$1 id
  shift
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' codex > "$home/config/crew-harness"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$home/data/backlog.md"
    cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  for id in "$@"; do
    write_brief "$home" "$id"
    add_item "$home" "$id"
  done
}

# A case: one home, a project clone with an origin, and fake tmux/treehouse
# that record every call so a deferral can be proved to have created nothing.
make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*)
    # A spawn that is told to hold waits here, after its capacity check and
    # while it still holds the project lock, until the test releases it.
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      : > "$FM_FAKE_HOLD.reached"
      i=0
      while [ ! -f "$FM_FAKE_HOLD.release" ]; do
        i=$((i + 1))
        [ "$i" -lt 400 ] || exit 1
        sleep 0.05
      done
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
  kill-window)
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    target=${target##*:}
    target=${target#=}
    grep -Fvx -- "$target" "$window_file" 2>/dev/null > "$window_file.tmp" || true
    mv "$window_file.tmp" "$window_file"
    ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  fm_git_init_commit "$case_dir/other-project"
  fm_git_add_origin "$case_dir/other-project" "$case_dir/other-project.origin.git"
  make_home "$case_dir/home" "$@"
  printf '%s\n' "$case_dir"
}

add_item() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

declare_capacity() {  # <home> <line>...
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-capacity"
}

# A live worker already on a project: the record shape bin/fm-spawn.sh
# publishes, with its backlog item In flight so cleanup can close it.
write_live() {  # <home> <id> <project-dir> [extra-line...]
  local home=$1 id=$2 project=$3
  shift 3
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/absent-worktree-$id" \
    "project=$project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "spawn_gen=s-$id" \
    "$@"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

# One isolated worktree per spawn, so every admitted launch has its own copy.
new_worktree() {  # <case-dir> <name>
  git -C "$1/project" worktree add --quiet -b "wt-$2" "$1/wt-$2"
  printf '%s\n' "$1/wt-$2"
}

run_spawn() {  # <case-dir> <home> <pane-path> <args...>
  local case_dir=$1 home=$2 pane=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "${SPAWN_BIN:-$SPAWN}" "$@" 2>&1
}

spawn_ship() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  [ -n "$pane" ] || pane=$(new_worktree "$case_dir" "$id")
  run_spawn "$case_dir" "$case_dir/home" "$pane" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# Everything a deferred spawn must not have created for <id>; <worktrees-before>
# is worktree_list taken before the spawn.
assert_nothing_created() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 after
  assert_absent "$home/state/$id.meta" "a deferred spawn published a task record for $id"
  assert_absent "$home/data/$id/launch-brief.md" "a deferred spawn rendered a launch brief for $id"
  after=$(call_count "$case_dir")
  [ "$after" -eq "$before" ] ||
    fail "a deferred spawn touched the terminal or worktree pool for $id: $(tail -n +"$((before + 1))" "$case_dir/calls.log")"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a deferred spawn left a git worktree for $id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" "$id")" = queued ] ||
      fail "a deferred spawn moved $id's backlog item: $(row_state "$home" "$id")"
  fi
}

call_count() { wc -l < "$1/calls.log" | tr -d ' '; }

worktree_list() { git -C "$1/project" worktree list --porcelain; }

# --- cases ------------------------------------------------------------------

# The reported incident's shape before any declaration: the project is already
# busy, and nothing caps a further launch. Absent a declaration that stays true.
test_undeclared_capacity_keeps_dispatch_uncapped() {
  local case_dir home out rc=0
  case_dir=$(make_case undeclared task-c)
  home="$case_dir/home"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "an undeclared project refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "an undeclared project did not launch the worker"
  assert_present "$home/state/task-c.meta" "an undeclared project's spawn published no record"
  pass "a project with no declared capacity keeps today's uncapped dispatch"
}

test_available_capacity_admits_the_worker() {
  local case_dir home out rc=0
  case_dir=$(make_case available task-c)
  home="$case_dir/home"
  declare_capacity "$home" "# heavy suite serves two workers" "project 2" "other-project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a spawn with a free place was refused: $out"
  assert_contains "$out" "spawned task-c" "a spawn with a free place did not launch"
  assert_not_contains "$out" "deferred:" "a spawn with a free place reported a deferral"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" task-c)" = in_flight ] || fail "an admitted spawn did not move its item In flight"
  fi
  pass "a spawn is admitted while its project still has a free place"
}

test_exhausted_capacity_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case exhausted task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond capacity was not deferred: $out"
  assert_contains "$out" "deferred: project project admits 2 worker(s) at once on this machine ($home/config/project-capacity) and 2 already hold a place (live-a, live-b)" \
    "the deferral did not name the capacity and its holders"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" \
    "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "a spawn beyond capacity is deferred before any record, brief, endpoint, worktree, or backlog move exists"
}

# A deferral is a wait the opt-in fleet activity ledger knows (docs/fleet-ledger.md):
# recorded once however often the launch is retried, and cleared by the launch.
test_fleet_ledger_records_a_deferral_as_a_capacity_wait() {
  local case_dir home out rc=0 ledger
  command -v jq >/dev/null 2>&1 || { pass "skip: jq absent"; return 0; }
  case_dir=$(make_case ledger-wait task-c)
  home="$case_dir/home"
  ledger="$home/state/fleet-ledger.jsonl"
  : > "$home/config/fleet-ledger"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$case_dir/project" \
    --mode no-mistakes --yolo off --spec acme/web#3) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond capacity was not deferred: $out"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$case_dir/project" \
    --mode no-mistakes --yolo off --spec acme/web#3) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a retried spawn beyond capacity was not deferred: $out"
  assert_equals '["task.waiting","task-c","acme/web#3","fm:capacity","capacity"]' \
    "$(jq -c '[.event, .task, .spec, .key, .on]' "$ledger")" "the deferral's wait, recorded once across two attempts"
  assert_absent "$home/state/task-c.meta" "the deferred spawn published a task record"
  # The place frees and the same task is launched.
  rm -f "$home/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$(new_worktree "$case_dir" task-c)" task-c "$case_dir/project" \
    --mode no-mistakes --yolo off --spec acme/web#3) || rc=$?
  expect_code 0 "$rc" "the spawn was refused once a place was free: $out"
  assert_equals "$(printf '%s\n' '["task.waiting","acme/web#3","fm:capacity","capacity"]' '["task.dispatched","acme/web#3",null,null]' '["task.waiting","acme/web#3","fm:capacity",null]')" \
    "$(jq -c '[.event, .spec, .key, .on]' "$ledger")" "the launch clears the capacity wait"
  pass "ledger on: a capacity deferral is one wait on capacity, carrying the spec the launch named, and the launch clears it"
}

# The capacity is the last field, so a project whose clone directory name holds
# spaces can be declared. An indented '#' line is still a comment.
test_spaced_project_name_is_declared() {
  local case_dir home spaced out rc=0
  case_dir=$(make_case spaced task-c)
  home="$case_dir/home"
  spaced="$case_dir/my  heavy project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "   # my  heavy project 9" "my  heavy project 1" "project 5"
  write_live "$home" live-a "$spaced"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name holds spaces was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project my  heavy project admits 1 worker(s) at once" \
    "the deferral did not use the spaced project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred spaced-name spawn published a record"
  pass "a project name with spaces is declared by taking the capacity from the last field"
}

# A clone directory may be named with a leading '#'. That name is declared when
# the '#' is written against the rest of the name and the line ends with the
# capacity. A '#' followed by whitespace stays a comment even when the line
# ends with a number, and a '#' note that is not a capacity stays a comment.
test_hash_prefixed_project_name_is_declared() {
  local case_dir home hashed spaced out rc=0 wt
  case_dir=$(make_case hash-name task-c task-d)
  home="$case_dir/home"
  hashed="$case_dir/#hash-project"
  spaced="$case_dir/# serves"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$hashed"
  git clone -q "$(git -C "$case_dir/other-project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "# serves 2" "#not-a-capacity" "#hash-project 1"
  write_live "$home" live-a "$hashed"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$hashed" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name begins with # was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project #hash-project admits 1 worker(s) at once" \
    "the deferral did not use the hash-prefixed project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred hash-prefixed spawn published a record"

  write_live "$home" live-b "$spaced"
  write_live "$home" live-c "$spaced"
  git -C "$spaced" worktree add --quiet -b wt-d "$case_dir/wt-d"
  wt="$case_dir/wt-d"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt" task-d "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a '#' comment that ends with a number was read as a capacity: $out"
  assert_contains "$out" "spawned task-d" "a project whose declaration line is a comment did not stay uncapped"
  pass "a project name beginning with # is declared, and a # comment stays a comment"
}

# A home reached through a symlink is still one home: its workers hold one
# place each, not one per spelling of its state directory.
test_symlinked_home_counts_each_worker_once() {
  local case_dir home out rc=0
  case_dir=$(make_case symlinked-home task-c)
  home="$case_dir/home"
  ln -s "$home" "$case_dir/home-link"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$case_dir/home-link" "$(new_worktree "$case_dir" task-c)" \
    task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a spawn through a symlinked home counted its own worker twice: $out"
  assert_contains "$out" "spawned task-c" "a spawn through a symlinked home did not launch"
  pass "a home reached through a symlink counts each of its workers once"
}

# A fresh spawn that restarts an existing task id replaces that task's own
# record, so the record does not hold a place against it. Any other task on the
# project still sees that record as a holder.
test_restart_does_not_count_its_own_record() {
  local case_dir home out rc=0
  case_dir=$(make_case restart task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/task-c.meta" \
    "window=firstmate:fm-task-c" \
    "project=$case_dir/project" \
    "kind=ship"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  assert_not_contains "$out" "deferred:" "a restart was deferred by its own record"
  [ "$rc" -ne "$DEFER_EXIT" ] || fail "a restart exited with the deferral code: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "another task ignored the restarted task's place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "another task did not count the restarted task"
  pass "a restart of a task id does not count that task's own record"
}

# A place frees when a worker records its ready PR and when a task is cleaned
# up; each release admits exactly one more worker.
test_release_frees_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case release task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the full project admitted a worker: $out"

  # PR handoff: the line bin/fm-pr-check.sh records for a ready PR.
  printf 'pr=%s\n' "https://github.com/o/r/pull/7" >> "$home/state/live-a.meta"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a recorded PR handoff did not free a place: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "one freed place admitted two workers: $out"
  assert_contains "$out" "2 already hold a place (live-b, task-c)" "the new worker did not take the freed place"

  # Cleanup: the real teardown removes the record, which frees its place.
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" live-b 2>&1) || rc=$?
  expect_code 0 "$rc" "cleanup of a live worker failed: $out"
  assert_absent "$home/state/live-b.meta" "cleanup left the worker's record"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "cleanup did not free a place: $out"
  pass "a recorded PR handoff or a cleanup each frees exactly one place"
}

# Only workers on the same project identity hold places: a secondmate record, a
# record for another project, and a scout on another project are ignored, while
# a scout and a legacy record without kind= on this project count.
test_occupancy_counts_only_this_projects_workers() {
  local case_dir home out rc=0
  case_dir=$(make_case occupancy task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 3"
  write_live "$home" scout-a "$case_dir/project"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$home/state/scout-a.meta" && rm -f "$home/state/scout-a.meta.bak"
  fm_write_meta "$home/state/legacy-b.meta" "window=firstmate:fm-legacy-b" "project=$case_dir/project"
  write_live "$home" other-c "$case_dir/other-project"
  fm_write_meta "$home/state/mate-d.meta" "window=remote:mate-d" "project=$case_dir/project" "kind=secondmate"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "records outside this project's workers took a place: $out"
  rc=0
  write_brief "$home" task-e
  add_item "$home" task-e
  out=$(spawn_ship "$case_dir" task-e "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the third worker on the project was not counted: $out"
  assert_contains "$out" "3 already hold a place (legacy-b, scout-a, task-c)" \
    "occupancy counted the wrong records"
  pass "only this project's ship and scout records hold places"
}

# Capacity belongs to the machine: a local secondmate home's workers on a
# separate clone of the same origin count, the declaration comes from the root
# home even when the secondmate spawns, and a remote home's workers never count.
test_capacity_is_shared_by_every_local_home() {
  local case_dir root mate out rc=0 mate_project
  case_dir=$(make_case machine)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate" task-m
  mate_project="$mate/projects/project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$mate_project"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  printf -- '- far - a remote mate (host: far.example; root: /srv/fm; home: %s/remote-home; scope: other; projects: project; added 2026-09-01)\n' "$case_dir" \
    >> "$root/data/secondmates.md"
  mkdir -p "$case_dir/remote-home/state"
  fm_write_meta "$case_dir/remote-home/state/far-x.meta" "window=w" "project=$case_dir/project" "kind=ship"
  declare_capacity "$root" "project 1"
  write_live "$root" live-a "$case_dir/project"
  git -C "$mate_project" worktree add --quiet -b wt-m "$case_dir/wt-m"
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a local secondmate launched past the machine's capacity: $out"
  assert_contains "$out" "admits 1 worker(s) at once on this machine ($root/config/project-capacity) and 1 already hold a place (live-a in $root)" \
    "the secondmate did not count the root home's worker against the root's declaration"
  assert_absent "$mate/state/task-m.meta" "the deferred secondmate spawn published a record"
  printf 'pr=%s\n' "https://github.com/o/r/pull/8" >> "$root/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "the remote home's worker, or a handed-off one, took the machine's place: $out"
  pass "every local home shares one declared capacity per project origin, and remote homes do not count"
}

# A local home's state directory or task record that cannot be read could hide a
# holder, so admission refuses instead of counting without it.
test_unreadable_holders_refuse_admission() {
  local case_dir root mate out rc=0
  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unreadable-holder case (root reads files regardless of mode)\n'
    return 0
  fi
  case_dir=$(make_case unreadable-holders task-c)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  declare_capacity "$root" "project 2"

  write_live "$root" live-a "$case_dir/project"
  chmod 000 "$root/state/live-a.meta"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 600 "$root/state/live-a.meta"
  expect_code 1 "$rc" "an unreadable task record did not refuse admission: $out"
  assert_contains "$out" "task record $root/state/live-a.meta cannot be read" \
    "the refusal did not name the unreadable task record"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable task record"

  chmod 000 "$mate/state"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 755 "$mate/state"
  expect_code 1 "$rc" "an unreadable local state directory did not refuse admission: $out"
  assert_contains "$out" "local Firstmate state directory $mate/state cannot be read" \
    "the refusal did not name the unreadable state directory"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable state directory"

  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a readable machine did not admit the worker: $out"
  pass "an unreadable state directory or task record refuses admission rather than undercounting"
}

# Two spawns racing for the last place: the one holding the project lock
# publishes, the other cannot publish while it waits and is deferred afterwards.
test_concurrent_spawns_cannot_both_take_the_last_place() {
  local case_dir home out rc=0 hold i wt
  case_dir=$(make_case concurrent task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  hold="$case_dir/hold"
  wt=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] || fail "a concurrent spawn launched while the last place was being taken: $out"
  assert_absent "$home/state/task-b.meta" "a concurrent spawn published past the last place"
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned task-a" "the lock-holding spawn did not finish"
  rc=0
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the retried spawn was not deferred once the place was taken: $out"
  assert_absent "$home/state/task-b.meta" "the retried spawn published past capacity"
  pass "concurrent spawns can never both take the last place"
}

# A spawn that fails after admission removes nothing it did not create and
# leaves no record, so it holds no place afterwards.
test_failed_spawn_after_admission_holds_no_place() {
  local case_dir home out rc=0
  case_dir=$(make_case failed task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  printf '%s\n' '# Task' "## Captain's intent" '{TASK}' '' '## Firstmate spec' 'x' > "$home/data/task-a/brief.md"
  out=$(spawn_ship "$case_dir" task-a "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne "$DEFER_EXIT" ] || fail "an invalid brief did not fail after admission (exit $rc): $out"
  assert_contains "$out" "still contains {TASK}" "the spawn did not fail where expected"
  assert_absent "$home/state/task-a.meta" "the failed spawn left a record"
  rc=0
  out=$(spawn_ship "$case_dir" task-b) || rc=$?
  expect_code 0 "$rc" "a failed spawn kept holding the only place: $out"
  pass "a spawn that fails after admission leaves no record and holds no place"
}

test_unreadable_declaration_refuses_every_spawn() {
  local case_dir home out rc label body before worktrees
  case_dir=$(make_case unreadable task-c)
  home="$case_dir/home"
  while IFS='|' read -r label body; do
    [ -n "$label" ] || continue
    printf '%b' "$body" > "$home/config/project-capacity"
    before=$(call_count "$case_dir")
    worktrees=$(worktree_list "$case_dir")
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "$label: an unreadable declaration did not refuse: $out"
    assert_contains "$out" "the project capacity declaration is unreadable" "$label: the refusal did not name the declaration"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  done <<'ROWS'
missing capacity|project\n
zero capacity|project 0\n
non-numeric capacity|other-project two\n
trailing text|project 2 # suite\n
named twice|project 2\nproject 3\n
ROWS
  rm -f "$home/config/project-capacity"
  mkdir "$home/config/project-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "a declaration that is not a file did not refuse: $out"
  pass "an unreadable declaration refuses every fresh spawn rather than guessing the limit"
}

test_batch_reports_a_deferred_pair() {
  local case_dir home out rc=0
  case_dir=$(make_case batch task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "task-c=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a batch whose only pair was deferred did not exit with the deferral status: $out"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - its project or this machine's lanes are at capacity, so it stays queued" \
    "the batch did not report the deferral"
  assert_not_contains "$out" "batch: FAILED" "the batch reported a deferral as a failure"
  pass "a batch reports a capacity deferral as deferred, not failed"
}

# Orca owns its own worktrees and never takes the Treehouse allocation lock, so
# a declared capacity is what makes an Orca spawn take the shared project lock,
# even from an uncapped clone of a capped origin whose worker would still hold a
# place: it refuses while another holder has it, and defers at capacity before
# asking Orca for anything but its runtime status.
test_orca_spawn_is_admitted_under_the_shared_project_lock() {
  local case_dir home out out2 rc=0 rc2 holder i
  command -v node >/dev/null 2>&1 || {
    printf 'ok - skipped the Orca capacity case (node, which the Orca status check needs, is not installed)\n'
    return 0
  }
  case_dir=$(make_case orca task-o)
  home="$case_dir/home"
  cat > "$case_dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
printf 'orca %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 1
SH
  chmod +x "$case_dir/fakebin/orca"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$case_dir/project-2"
  declare_capacity "$home" "project 1"

  # shellcheck disable=SC2016 # expanded by the holder's own shell
  FM_HOME="$home" FM_STATE_OVERRIDE='' bash -c '
    . "$1/bin/fm-wake-lib.sh"
    lock=$(fm_treehouse_project_lock_path "$2") || exit 1
    fm_lock_try_acquire "$lock" || exit 1
    : > "$3.held"
    while [ ! -f "$3.release" ]; do sleep 0.05; done
    fm_lock_release "$lock"
  ' _ "$ROOT" "$case_dir/project" "$case_dir/holder" &
  holder=$!
  i=0
  while [ ! -f "$case_dir/holder.held" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "the lock holder never took the project lock"
    sleep 0.05
  done
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  rc2=0
  out2=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project-2" \
    --backend orca --mode no-mistakes --yolo off) || rc2=$?
  : > "$case_dir/holder.release"
  wait "$holder" || true
  expect_code 1 "$rc" "an Orca spawn ignored a held project lock: $out"
  assert_contains "$out" "another spawn or cleanup holds the shared project lock for $case_dir/project; refusing to race its capacity admission" \
    "the Orca spawn did not refuse on the shared project lock"
  expect_code 1 "$rc2" "an Orca spawn from an uncapped same-origin clone ignored the held project lock: $out2"
  assert_contains "$out2" "another spawn or cleanup holds the shared project lock for $case_dir/project-2" \
    "the uncapped same-origin clone's Orca spawn did not refuse on the shared project lock"
  assert_absent "$home/state/task-o.meta" "the uncapped clone's Orca spawn published a record while the lock was held"
  assert_no_grep "orca " "$case_dir/calls.log" "the Orca spawn asked Orca for more than its runtime status"

  write_live "$home" live-a "$case_dir/project"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an Orca spawn beyond capacity was not deferred: $out"
  assert_absent "$home/state/task-o.meta" "the deferred Orca spawn published a record"
  assert_no_grep "orca " "$case_dir/calls.log" "the deferred Orca spawn created an Orca worktree"
  pass "an Orca spawn takes the shared project lock whenever a same-origin clone is capped and defers before creating anything"
}

# A full lane cap gates nothing until config/lane-capacity asks for the gate.
test_lane_capacity_gate_is_opt_in() {
  local case_dir home out rc=0
  case_dir=$(make_case lane-opt-in task-c)
  home="$case_dir/home"
  printf '0\n' > "$home/config/lane-capacity"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a lane cap without admit-spawns refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "a lane cap without admit-spawns did not launch the worker"
  assert_absent "$home/state/.lane-admission.lock" "a spawn without admit-spawns touched the lane admission lock"
  pass "a full lane cap without admit-spawns never gates a spawn"
}

test_lane_capacity_gate_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-defer task-c)
  home="$case_dir/home"
  printf '1\nadmit-spawns\n' > "$home/config/lane-capacity"
  write_live "$home" live-a "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond the lane cap was not deferred: $out"
  # The reasons depend on this host's own probes, so only the verdict's owner is asserted.
  assert_contains "$out" "deferred: lane capacity of this home ($home/config/lane-capacity) does not admit another lane: " \
    "the deferral did not name the lane capacity verdict"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  assert_absent "$home/state/.lane-admission.lock" "a deferred spawn left the lane admission lock held"
  rc=0
  out=$(FM_SPAWN_IGNORE_LANE_CAPACITY=1 spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an environment variable bypassed the lane capacity verdict: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "admit-spawns defers a spawn the lane verdict refuses, leaves nothing behind, and nothing in the environment bypasses it"
}

test_lane_capacity_gate_refuses_an_unreadable_opt_in() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-invalid task-c)
  home="$case_dir/home"
  printf 'twelve\nadmit-spawns\n' > "$home/config/lane-capacity"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "an unreadable opted-in lane capacity did not refuse: $out"
  assert_contains "$out" "this home's lane capacity cannot be read" "the refusal did not name the lane capacity"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  printf 'auto\n' > "$home/config/lane-capacity"
  chmod 000 "$home/config/lane-capacity"
  if [ ! -r "$home/config/lane-capacity" ]; then
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "a lane capacity file that cannot be read did not refuse: $out"
    assert_contains "$out" "this home's lane capacity cannot be read" "the refusal did not name the unreadable lane capacity"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  fi
  chmod 600 "$home/config/lane-capacity"
  printf 'twelve\n' > "$home/config/lane-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a malformed lane capacity without admit-spawns refused a spawn: $out"
  pass "a malformed lane capacity refuses spawns only when it asks for the gate, and one that cannot be read always refuses"
}

# --- Start queue ------------------------------------------------------------
# A build the lane gate refuses starts by itself, once, when there is room
# (bin/fm-start-queue.sh). Without these, a start nobody typed could happen
# twice, happen for a build a person took out, or fail with nobody told.

# room_home <case-dir>: a home whose only limit is a processor reading the test sets.
room_home() { printf '9\nadmit-spawns\nmin-cpu-idle 25\n' > "$1/home/config/lane-capacity"; }

# room <case-dir> <idle percent> [publish]: this Mac's reading, and with
# publish the facts a watcher publishes from it.
room() {
  printf 'idle=%s secs=60 at=%s\n' "$2" "$(date +%s)" > "$1/home/state/.cpu-idle"
  [ -z "${3:-}" ] || { rm -f "$1/home/state/lane-capacity.json"; FM_HOME="$1/home" "$ROOT/bin/fm-capacity.sh" --publish >/dev/null 2>&1; }
}

# queue <case-dir> <pane-path> <command> [task]: the queue's own command, in the watcher's environment.
queue() {
  local case_dir=$1 pane=$2
  shift 2
  SPAWN_BIN="$ROOT/bin/fm-start-queue.sh" run_spawn "$case_dir" "$case_dir/home" "$pane" "$@"
}
waiting() { local f; for f in "$1/home/state/start-queue"/*@*; do [ ! -e "$f" ] || printf '%s\n' "${f##*/}"; done; }
queue_wakes() { grep -o 'check: start-queue .*' "$1/home/state/.wake-queue" 2>/dev/null || true; }

test_a_build_refused_for_room_starts_itself_once() {
  local case_dir home out rc=0 pane pid i
  case_dir=$(make_case queue-once task-c)
  home=$case_dir/home
  room_home "$case_dir"
  room "$case_dir" 1
  pane=$(new_worktree "$case_dir" task-c)
  out=$(spawn_ship "$case_dir" task-c "$pane") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a full Mac did not refuse the build: $out"
  assert_contains "$out" 'starts by itself, so do not dispatch it again' 'the refusal does not say it is queued'
  assert_contains "$(waiting "$case_dir")" '@task-c.waiting' 'the refused build does not wait'
  room "$case_dir" 1 publish
  queue "$case_dir" "$pane" tick >/dev/null
  assert_absent "$home/state/task-c.meta" 'it started on a full Mac'
  # The real watcher sees room and starts it.
  room "$case_dir" 90 publish
  SPAWN_BIN="$ROOT/bin/fm-watch.sh" FM_POLL=1 run_spawn "$case_dir" "$home" "$pane" > "$case_dir/watch.out" 2>&1 &
  pid=$!
  # The start runs in its own process: wait until it has told the mate and dropped the entry.
  for ((i = 0; i < 300; i++)); do [ -z "$(queue_wakes "$case_dir")" ] || [ -n "$(waiting "$case_dir")" ] || break; sleep 0.1; done
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  assert_present "$home/state/task-c.meta" "the watcher did not start it: $(queue_wakes "$case_dir")"
  assert_contains "$(queue_wakes "$case_dir")" 'start-queue task-c: started, now that there is room' 'the mate is not told it started'
  assert_equals '' "$(waiting "$case_dir")" 'the started build still waits'
  i=$(call_count "$case_dir")
  room "$case_dir" 90 publish
  queue "$case_dir" "$pane" tick >/dev/null
  assert_equals "$i" "$(call_count "$case_dir")" 'a later pass started it again'
  pass 'a build refused for room is started once by the watcher when there is room, and the mate is told'
}

test_a_waiting_build_keeps_its_place_and_passes_start_one() {
  local case_dir home first
  case_dir=$(make_case queue-order task-a task-b)
  home=$case_dir/home
  room_home "$case_dir"
  room "$case_dir" 1
  spawn_ship "$case_dir" task-b "$(new_worktree "$case_dir" task-b)" >/dev/null
  first=$(waiting "$case_dir")
  mv "$home/state/start-queue/$first" "$home/state/start-queue/100@task-b.waiting"
  spawn_ship "$case_dir" task-a "$(new_worktree "$case_dir" task-a)" >/dev/null
  # The facts say there is room, but the spawn's own reading does not.
  room "$case_dir" 90 publish
  room "$case_dir" 1
  queue "$case_dir" "$case_dir/wt-task-b" tick >/dev/null
  assert_equals 100@task-b.waiting "$(waiting "$case_dir" | head -n 1)" 'refused again, it lost its place'
  assert_equals '' "$(queue_wakes "$case_dir")" 'the mate is told of a wait it knows of'
  # A dispatch by hand that is refused keeps the place too, and says it waited.
  assert_contains "$(spawn_ship "$case_dir" task-b "$case_dir/wt-task-b")" 'was already waiting for room' 'a dispatch by hand is not told the build was queued'
  assert_equals 100@task-b.waiting "$(waiting "$case_dir" | head -n 1)" 'a dispatch by hand lost the place'
  room "$case_dir" 90 publish
  queue "$case_dir" "$case_dir/wt-task-b" tick >/dev/null
  assert_present "$home/state/task-b.meta" 'the oldest was not started'
  assert_absent "$home/state/task-a.meta" 'one pass started two builds'
  pass 'a waiting build keeps its place through refusals, and one pass starts only the oldest'
}

test_a_waiting_build_that_cannot_start_is_told_once() {
  local case_dir home pane dead
  case_dir=$(make_case queue-fails task-c task-d)
  home=$case_dir/home
  room_home "$case_dir"
  room "$case_dir" 1
  pane=$(new_worktree "$case_dir" task-c)
  spawn_ship "$case_dir" task-c "$pane" >/dev/null
  rm -f "$home/data/task-c/brief.md"
  room "$case_dir" 90 publish
  queue "$case_dir" "$pane" tick >/dev/null
  assert_contains "$(queue_wakes "$case_dir")" 'start-queue task-c: was not started and no longer waits: error:' 'the failure is not told with its reason'
  assert_equals '' "$(waiting "$case_dir")" 'a failed start still waits'
  # A pass that died part-way: reported once, never tried again.
  sleep 0 & dead=$!; wait "$dead"
  printf '%s\0' "$case_dir" task-d "$case_dir/project" --mode no-mistakes --yolo off > "$home/state/start-queue/100@task-d.starting.$dead"
  room "$case_dir" 90 publish
  queue "$case_dir" "$pane" tick >/dev/null
  queue "$case_dir" "$pane" tick >/dev/null
  assert_equals 1 "$(queue_wakes "$case_dir" | grep -c 'task-d: its start was cut off part-way')" 'a cut-off start is not told exactly once'
  assert_absent "$home/state/task-d.meta" 'a cut-off start was tried again'
  assert_equals '' "$(waiting "$case_dir")" 'a cut-off start still waits'
  pass 'a waiting build that fails, or whose start was cut off, is told once and dropped'
}

test_a_person_can_take_a_waiting_build_over() {
  local case_dir home out rc=0 pane pid
  case_dir=$(make_case queue-hand task-c task-d)
  home=$case_dir/home
  room_home "$case_dir"
  room "$case_dir" 1
  pane=$(new_worktree "$case_dir" task-c)
  spawn_ship "$case_dir" task-c "$pane" >/dev/null
  spawn_ship "$case_dir" task-d "$pane" >/dev/null
  queue "$case_dir" "$pane" cancel task-d >/dev/null
  assert_not_contains "$(waiting "$case_dir")" task-d 'a cancelled build still waits'
  # While a pass is starting it, a dispatch by hand starts nothing.
  bash -c 'exec -a fm-start-queue sleep 60' & pid=$!
  mv "$home/state/start-queue/$(waiting "$case_dir")" "$home/state/start-queue/100@task-c.starting.$pid"
  room "$case_dir" 90 publish
  out=$(spawn_ship "$case_dir" task-c "$pane") || rc=$?
  expect_code 75 "$rc" "a second start ran beside the queue's: $out"
  assert_contains "$out" 'is starting task task-c right now' 'the refusal does not say why'
  kill "$pid"; wait "$pid" 2>/dev/null
  mv "$home/state/start-queue/100@task-c.starting.$pid" "$home/state/start-queue/100@task-c.waiting"
  out=$(spawn_ship "$case_dir" task-c "$pane") || fail "a dispatch by hand was refused with room: $out"
  assert_present "$home/state/task-c.meta" 'the dispatch by hand did not start it'
  assert_equals '' "$(waiting "$case_dir")" 'a build started by hand still waits'
  # One line turns it off.
  printf 'off\n' > "$home/config/start-queue"
  room "$case_dir" 1
  out=$(spawn_ship "$case_dir" task-d "$pane")
  assert_contains "$out" 'dispatch it again once' 'switched off, the refusal still promises a start'
  assert_equals '' "$(waiting "$case_dir")" 'switched off, a build was queued'
  pass 'cancelling, dispatching by hand and switching off each leave no waiting build behind'
}

# A review is a scout whose brief names what it reviews: busy processors hold
# back a build and not a review, and a waiting review goes before a waiting build.
review_brief() { write_brief "$1/home" "$2"; printf 'Review of: https://github.com/acme/widgets/pull/9\n' >> "$1/home/data/$2/brief.md"; }
spawn_review() {  # <case-dir> <id>
  run_spawn "$1" "$1/home" "$(new_worktree "$1" "$2")" "$2" "$1/project" --scout
}

test_a_review_starts_while_the_processors_are_busy_and_a_build_does_not() {
  local case_dir home out rc=0
  case_dir=$(make_case review-busy task-a task-r)
  home=$case_dir/home
  review_brief "$case_dir" task-r
  room_home "$case_dir"
  room "$case_dir" 1
  out=$(spawn_ship "$case_dir" task-a) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "busy processors did not hold the build back: $out"
  assert_contains "$out" 'cpu-idle: 1% of processors idle' 'the build was not held back by the processors'
  out=$(spawn_review "$case_dir" task-r) || fail "busy processors held the review back: $out"
  assert_present "$home/state/task-r.meta" 'the review did not start'
  rm -f "$home/state/.cpu-idle"
  rc=0
  out=$(spawn_ship "$case_dir" task-a "$case_dir/wt-task-a") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "with no reading yet the build was not held back: $out"
  printf '1\nadmit-spawns\nmin-cpu-idle 25\n' > "$home/config/lane-capacity"
  review_brief "$case_dir" task-s
  rc=0
  out=$(spawn_review "$case_dir" task-s) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a full lane count did not hold the review back: $out"
  assert_contains "$out" 'starts by itself' 'the review held back for lanes does not wait for room'
  pass 'busy processors hold a build back and not a review; the lane count still holds a review'
}

test_a_waiting_review_goes_before_a_waiting_build() {
  local case_dir home
  case_dir=$(make_case review-first task-a task-r task-s task-t)
  home=$case_dir/home
  review_brief "$case_dir" task-r
  review_brief "$case_dir" task-s
  review_brief "$case_dir" task-t
  printf '1\nadmit-spawns\nmin-cpu-idle 25\n' > "$home/config/lane-capacity"
  room "$case_dir" 90
  spawn_review "$case_dir" task-r >/dev/null
  assert_present "$home/state/task-r.meta" 'the first review did not take the one lane'
  spawn_ship "$case_dir" task-a >/dev/null
  mv "$home/state/start-queue/"*@task-a.waiting "$home/state/start-queue/100@task-a.waiting"
  spawn_review "$case_dir" task-s >/dev/null
  assert_equals $'100@task-a.waiting\n'"$(waiting "$case_dir" | grep task-s)" "$(waiting "$case_dir")" 'the build and the review do not both wait'
  # The lane opens: the review goes first, though the build has waited longer.
  rm -f "$home/state/task-r.meta"
  room "$case_dir" 90 publish
  queue "$case_dir" "$case_dir/wt-task-s" tick >/dev/null
  assert_present "$home/state/task-s.meta" 'the waiting review did not go first'
  assert_absent "$home/state/task-a.meta" 'the build went before the review'
  # A reading that admits no build still lets a waiting review start, also
  # one saved by the version before review= (judged from --scout and its brief).
  spawn_review "$case_dir" task-t >/dev/null
  sed -i.bak '/^review=/d' "$home/state/start-queue/.line.task-t"
  rm -f "$home/state/task-s.meta"
  room "$case_dir" 1 publish
  queue "$case_dir" "$case_dir/wt-task-t" tick >/dev/null
  assert_present "$home/state/task-t.meta" 'busy processors kept a waiting review from starting'
  assert_absent "$home/state/task-a.meta" 'busy processors let the build start'
  assert_equals 100@task-a.waiting "$(waiting "$case_dir")" 'the build lost its place'
  pass 'a waiting review goes before a waiting build, even while the processors are busy and when saved without review='
}

# Two homes on one Mac wait for one place: one reading of room starts one build,
# chosen by one order (a Sooner first), whichever home's pass comes first.
test_two_homes_after_one_place_start_one_in_order() {
  local case_dir root mate mate_project rc=0 out pane h
  case_dir=$(make_case line task-a)
  root=$case_dir/home mate=$case_dir/mate
  make_home "$mate" task-b task-c
  printf 'Spec: acme/widgets#4\n' >> "$root/data/task-a/brief.md"
  printf 'Spec: acme/widgets#5\n' >> "$mate/data/task-b/brief.md"
  mate_project=$mate/projects/project
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$mate_project"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" > "$root/data/secondmates.md"
  room_home "$case_dir"
  cp "$root/config/lane-capacity" "$mate/config/lane-capacity"
  room "$case_dir" 1
  cp "$root/state/.cpu-idle" "$mate/state/.cpu-idle"
  # task-a has waited longest; task-b, in the other home, carries Josh's Sooner.
  spawn_ship "$case_dir" task-a "$(new_worktree "$case_dir" task-a)" >/dev/null
  mv "$root/state/start-queue/$(waiting "$case_dir")" "$root/state/start-queue/100@task-a.waiting"
  FM_HOME=$mate FM_STATE_OVERRIDE=$mate/state FM_CONFIG_OVERRIDE=$mate/config "$ROOT/bin/fm-moves.sh" record mv-s sooner acme/widgets#5 >/dev/null
  git -C "$mate_project" worktree add --quiet -b wt-b "$case_dir/wt-b"
  pane=$case_dir/wt-b
  out=$(run_spawn "$case_dir" "$mate" "$pane" task-b "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a full Mac did not refuse the second home's build: $out"
  # One reading of room, published in both homes, and both passes at once.
  room "$case_dir" 90 publish
  cp "$root/state/.cpu-idle" "$mate/state/.cpu-idle"
  FM_HOME=$mate "$ROOT/bin/fm-capacity.sh" --publish >/dev/null 2>&1
  for h in "$root" "$mate"; do
    SPAWN_BIN="$ROOT/bin/fm-start-queue.sh" run_spawn "$case_dir" "$h" "$pane" tick >/dev/null &
  done
  wait
  assert_present "$mate/state/task-b.meta" "the build with Josh's Sooner did not take the place: $(cat "$mate/state/.wake-queue" "$root/state/.wake-queue" 2>/dev/null)"
  assert_absent "$root/state/task-a.meta" 'two homes both started a build on one reading of room'
  assert_equals 100@task-a.waiting "$(waiting "$case_dir")" 'the build passed over lost its place'
  assert_equals made "$(jq -r '.moves[] | select(.id == "mv-s") | .state' "$mate/state/moves.json")" 'the Sooner is not made once its build started'
  # Now task-a carries a Sooner but its own home stays full, while the second
  # home has room: task-a keeps its place and the opening goes to task-c.
  FM_HOME=$root FM_STATE_OVERRIDE=$root/state FM_CONFIG_OVERRIDE=$root/config "$ROOT/bin/fm-moves.sh" record mv-s4 sooner acme/widgets#4 >/dev/null
  room "$case_dir" 1
  cp "$root/state/.cpu-idle" "$mate/state/.cpu-idle"
  git -C "$mate_project" worktree add --quiet -b wt-c "$case_dir/wt-c"
  rc=0
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-c" task-c "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a full Mac did not refuse task-c: $out"
  assert_not_contains "$out" 'task-a waits for room on this Mac and comes first' 'a fresh build was put behind one whose home is full'
  printf 'idle=90 secs=60 at=%s\n' "$(date +%s)" > "$mate/state/.cpu-idle"
  rm -f "$mate/state/lane-capacity.json"
  FM_HOME=$mate "$ROOT/bin/fm-capacity.sh" --publish >/dev/null 2>&1
  SPAWN_BIN="$ROOT/bin/fm-start-queue.sh" run_spawn "$case_dir" "$mate" "$case_dir/wt-c" tick >/dev/null
  assert_present "$mate/state/task-c.meta" "the opening was not passed on from a build whose own home is full: $(cat "$mate/state/.wake-queue" 2>/dev/null)"
  assert_absent "$root/state/task-a.meta" 'a build started in a home that is full'
  assert_equals 100@task-a.waiting "$(waiting "$case_dir")" 'the build refused in its own home lost its place'
  pass 'two homes after one place start one build on one reading of room, by one order, and a full home passes its turn on'
}

# --- Claude limits gate -----------------------------------------------------
# A fresh Claude ship or scout from a home that declares config/claude-accounts
# waits while the limits gate reads low (bin/fm-claude-limits-lib.sh), deferred
# through the same exit and with the same nothing-left-behind promise as a
# capacity wait. The gate file is planted as bin/fm-claude-limits.sh tick
# writes it; nothing here reads a real account.

# limits_home <case-dir>: declare two signed-in Claude accounts, with a fake
# claude whose sign-in check reads the selected root's stored login.
limits_home() {
  local case_dir=$1 home=$1/home
  mkdir -p "$case_dir/acct-a" "$case_dir/acct-b" "$case_dir/user-home"
  : > "$case_dir/acct-a/.credentials.json"
  : > "$case_dir/acct-b/.credentials.json"
  printf '%s\n' "default $case_dir/acct-a" "$case_dir/acct-b" > "$home/config/claude-accounts"
  cat > "$case_dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  chmod +x "$case_dir/fakebin/claude"
}

# LIMITS_RESET is the reset every planted low gate names: two days ahead, on a
# whole minute, so the Central clock time the deferral shows can be checked
# against the same instant read by date(1) instead of the code under test.
LIMITS_RESET=$(( ($(date +%s) + 2 * 86400) / 60 * 60 ))

# plant_gate <home> <low|ok|unknown> [age-seconds]: the gate file a tick wrote
# <age-seconds> ago, low until LIMITS_RESET with 9% on the roomier.
plant_gate() {
  local now
  now=$(date +%s)
  jq -n --arg s "$2" --argjson c "$((now - ${3:-0}))" --argjson r "$LIMITS_RESET" '{
    state: $s, why: (if $s == "unknown" then "b: quota-axi could not read this account" else "" end),
    reset: (if $s == "low" then ($r | todate) else null end), best: 9,
    accounts: [{account: "a", remaining: 9, resetsAt: ($r | todate), read_at: $c, error: null, eligible: true}], low_since: (if $s == "low" then $c else null end),
    next_check_at: ($c + 900), checked_at: $c, episode: 1, notice: null, unknown_told: false}' \
    > "$1/state/claude-limits.json"
}

# central_of <epoch>: that instant as Central clock time, read by date(1).
central_of() {
  local fmt='%a %-d %b, %-I:%M %p'
  TZ=America/Chicago date -r "$1" "+$fmt" 2>/dev/null || TZ=America/Chicago date -d "@$1" "+$fmt"
}

# limits_deferral <id>: the whole deferral line the spec words for <id>.
limits_deferral() {
  printf 'deferred: Claude limits are low (9%% left on the roomier); no Claude build starts before about %s Central; task %s was not launched and its backlog item stays queued\n' \
    "$(central_of "$LIMITS_RESET")" "$1"
}

# A copy of the code root whose fm_claude_limits_gate logs each call
# (tests/lib.sh fm_test_limits_gate_spy_root), so a case can show that a spawn
# took its verdict from that function, or never asked it.
SPY_ROOT=$(fm_test_limits_gate_spy_root "$TMP_ROOT/spy-root")

# limits_spawn <case-dir> <harness> <args...>: run_spawn from the spy root with
# a throwaway HOME and an empty CLAUDE_CONFIG_DIR, so a Claude spawn's trust
# registration never reaches the developer's own ~/.claude.json, and an
# explicit harness. Gate reads land in <case-dir>/gate.log.
limits_spawn() {
  local case_dir=$1 harness=$2
  shift 2
  SPAWN_BIN="$SPY_ROOT/bin/fm-spawn.sh" FM_TEST_GATE_LOG="$case_dir/gate.log" \
    HOME="$case_dir/user-home" CLAUDE_CONFIG_DIR='' \
    run_spawn "$case_dir" "$case_dir/home" "${LIMITS_PANE:-$case_dir/unused}" "$@" --harness "$harness"
}

# gate_reads <case-dir>: how many times fm_claude_limits_gate was asked.
gate_reads() { [ -s "$1/gate.log" ] && wc -l < "$1/gate.log" | tr -d ' ' || printf '0\n'; }

# home_listing <home>: every path under the home with each file's checksum.
home_listing() {
  ( cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r p; do
      if [ -f "$p" ]; then printf '%s %s\n' "$p" "$(cksum < "$p")"; else printf '%s\n' "$p"; fi
    done )
}

# assert_limits_deferred <case-dir> <id> <out> <rc> <calls-before> <worktrees-before> <listing-before> <what>
assert_limits_deferred() {
  local case_dir=$1 id=$2 out=$3 rc=$4 before=$5 worktrees=$6 listing=$7 what=$8
  expect_code "$DEFER_EXIT" "$rc" "a fresh Claude $what under a low gate was not deferred: $out"
  assert_contains "$out" "$(limits_deferral "$id")" \
    "the $what deferral is not the spec's line with the planted reset in Central time"
  assert_nothing_created "$case_dir" "$case_dir/home" "$id" "$before" "$worktrees"
  assert_equals "$listing" "$(home_listing "$case_dir/home")" \
    "a $what limits deferral changed a file in the home (state, data, or backlog)"
  [ "$(tail -n 1 "$case_dir/gate.log")" = "$case_dir/home/state	low $(jq -r .reset "$case_dir/home/state/claude-limits.json")" ] ||
    fail "the $what deferral did not take its verdict from fm_claude_limits_gate: $(cat "$case_dir/gate.log" 2>/dev/null)"
}

test_a_low_limits_gate_defers_a_fresh_claude_spawn_leaving_nothing_behind() {
  local case_dir home out rc=0 before worktrees listing
  case_dir=$(make_case limits-low task-c)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  listing=$(home_listing "$home")
  out=$(limits_spawn "$case_dir" claude task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  assert_limits_deferred "$case_dir" task-c "$out" "$rc" "$before" "$worktrees" "$listing" ship
  rc=0
  before=$(call_count "$case_dir")
  out=$(limits_spawn "$case_dir" claude task-c "$case_dir/project" --scout) || rc=$?
  assert_limits_deferred "$case_dir" task-c "$out" "$rc" "$before" "$worktrees" "$listing" scout
  [ "$(gate_reads "$case_dir")" = 2 ] || fail "each deferred spawn should ask the gate once: $(cat "$case_dir/gate.log")"
  pass "a low Claude limits gate defers a fresh Claude ship or scout with the spec's line and the planted Central reset, before any record, brief, endpoint, worktree, or backlog move exists"
}

# spawn_shape <case-dir> <out>: a spawn's output and record with the case's own
# paths and generated identities masked, so spawns in different cases compare.
spawn_shape() {
  local case_dir=$1 out=$2
  { printf '%s\n' "$out"; printf -- '--- record\n'; cat "$case_dir/home/state/task-c.meta"; } |
    sed -e "s#$case_dir#CASE#g" -e 's/[0-9]\{9,\}/N/g' -e 's/\(spawn_gen=\).*/\1G/' -e 's/\(gen=\).*/\1G/' |
    LC_ALL=C sort
}

test_an_ok_unknown_stale_or_missing_limits_gate_spawns_as_today() {
  local case_dir home out rc gate kind shape first_shape args
  for kind in ship scout; do
    first_shape=
    for gate in missing ok unknown stale; do
      case_dir=$(make_case "limits-$kind-$gate" task-c)
      home="$case_dir/home"
      limits_home "$case_dir"
      case "$gate" in
        stale) plant_gate "$home" low 7300 ;;
        missing) ;;
        *) plant_gate "$home" "$gate" ;;
      esac
      if [ "$kind" = ship ]; then args=(--mode no-mistakes --yolo off); else args=(--scout); fi
      rc=0
      LIMITS_PANE=$(new_worktree "$case_dir" task-c)
      out=$(LIMITS_PANE=$LIMITS_PANE limits_spawn "$case_dir" claude task-c "$case_dir/project" "${args[@]}") || rc=$?
      expect_code 0 "$rc" "a Claude $kind under a $gate gate was refused: $out"
      assert_contains "$out" "spawned task-c" "a Claude $kind under a $gate gate did not launch"
      assert_present "$home/state/task-c.meta" "a Claude $kind under a $gate gate published no record"
      [ "$(gate_reads "$case_dir")" = 1 ] || fail "a Claude $kind under a $gate gate did not ask the gate once"
      case "$(cut -f2 "$case_dir/gate.log")" in
        "unknown "*|go) ;;
        *) fail "a Claude $kind under a $gate gate got a verdict that is not go or unknown: $(cat "$case_dir/gate.log")" ;;
      esac
      shape=$(spawn_shape "$case_dir" "$out")
      if [ -z "$first_shape" ]; then
        first_shape=$shape
      else
        assert_equals "$first_shape" "$shape" "a Claude $kind under a $gate gate did not print and record exactly what it does with no gate file"
      fi
    done
  done
  pass "an ok, unknown, or stale Claude limits gate spawns a ship or scout with the same output and record as with no gate file"
}

test_a_low_limits_gate_does_not_hold_codex_or_an_undeclared_home() {
  local case_dir home out rc=0
  case_dir=$(make_case limits-codex task-c task-d)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  out=$(LIMITS_PANE=$(new_worktree "$case_dir" task-c) limits_spawn "$case_dir" codex task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a Codex spawn under a low Claude gate was refused: $out"
  assert_contains "$out" "spawned task-c" "a Codex spawn under a low Claude gate did not launch"
  [ "$(gate_reads "$case_dir")" = 0 ] || fail "a Codex spawn asked the Claude limits gate: $(cat "$case_dir/gate.log")"
  rm "$home/config/claude-accounts"
  rc=0
  out=$(LIMITS_PANE=$(new_worktree "$case_dir" task-d) limits_spawn "$case_dir" claude task-d "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a Claude spawn in a home with no account list was refused by a leftover gate file: $out"
  assert_not_contains "$out" "Claude limits" "a home with no account list printed a limits line"
  [ "$(gate_reads "$case_dir")" = 0 ] || fail "a spawn in a home with no account list asked the gate: $(cat "$case_dir/gate.log")"
  pass "a low Claude limits gate is never read for a Codex spawn, nor for any spawn in a home with no config/claude-accounts"
}

test_an_invalid_account_list_keeps_its_refusal_under_a_low_gate() {
  local case_dir home out rc=0
  case_dir=$(make_case limits-invalid task-c)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  printf 'relative/path\n' > "$home/config/claude-accounts"
  out=$(limits_spawn "$case_dir" claude task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 1 "$rc" "an invalid account list under a low gate did not keep its own refusal: $out"
  assert_contains "$out" "config/claude-accounts must hold one account per line" "the existing refusal did not speak"
  assert_not_contains "$out" "deferred:" "the gate deferred instead of the list refusing"
  assert_absent "$home/state/task-c.meta" "a refused spawn published a record"
  [ "$(gate_reads "$case_dir")" = 0 ] || fail "the gate was asked before the account list refused: $(cat "$case_dir/gate.log")"
  pass "an invalid config/claude-accounts still refuses with exit 1 under a low gate, before the gate is asked"
}

test_a_repeated_dispatch_while_away_defers_again_without_a_hold() {
  local case_dir home out rc i real listing
  case_dir=$(make_case limits-away task-c)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  printf 'version: 2\nwords: |\n  gone\n' > "$home/state/.afk-contract"
  # Every work-list call is logged, so a hold is caught even where tasks-axi is
  # not installed; installed, the real one still answers.
  real=$(command -v tasks-axi || true)
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/tasks-axi.log"
[ -z "$real" ] || exec "$real" "\$@"
exit 0
SH
  chmod +x "$case_dir/fakebin/tasks-axi"
  listing=$(home_listing "$home")
  for i in 1 2; do
    rc=0
    out=$(limits_spawn "$case_dir" claude task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "dispatch $i of a queued Claude item while away was not deferred: $out"
    assert_contains "$out" "$(limits_deferral task-c)" "dispatch $i while away did not print the limits deferral"
    assert_not_contains "$out" "held" "dispatch $i while away met the held-item refusal"
  done
  assert_equals "$listing" "$(home_listing "$home")" "a limits deferral while away changed the home or its work list"
  if grep -Eq '^(hold|unhold|start|block|defer)( |$)' "$case_dir/tasks-axi.log" 2>/dev/null; then
    fail "a limits deferral while away changed the work list: $(cat "$case_dir/tasks-axi.log")"
  fi
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" task-c)" = queued ] || fail "a limits deferral while away moved the item: $(row_state "$home" task-c)"
    tasks-axi show task-c --file "$home/data/backlog.md" 2>/dev/null | grep -qx '  held: no' ||
      fail "a limits deferral while away turned the item into a hold"
  fi
  pass "while away, a repeated dispatch of the queued item defers again, never meets the held-item refusal, and never writes a hold"
}

test_a_low_limits_gate_does_not_hold_a_secondmate() {
  local case_dir home sm out rc=0
  case_dir=$(make_case limits-mate)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  sm="$case_dir/sm"
  mkdir -p "$sm/bin" "$sm/data" "$sm/state" "$sm/config" "$sm/projects"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$sm/bin/fm-turnend-guard.sh"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' mate-x > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  fm_git_init_commit "$sm"
  # A home with an account list pins each secondmate on its own.
  mkdir -p "$home/config/secondmate-accounts/mate-x"
  printf '%s\n' "$case_dir/acct-b" > "$home/config/secondmate-accounts/mate-x/claude-account"
  out=$(SPAWN_BIN="$SPY_ROOT/bin/fm-spawn.sh" FM_TEST_GATE_LOG="$case_dir/gate.log" \
    HOME="$case_dir/user-home" CLAUDE_CONFIG_DIR='' run_spawn "$case_dir" "$home" "$sm" mate-x "$sm" claude --secondmate) || rc=$?
  expect_code 0 "$rc" "a Claude secondmate spawn under a low gate was refused: $out"
  assert_not_contains "$out" "Claude limits" "a secondmate spawn printed a limits line"
  assert_present "$home/state/mate-x.meta" "the secondmate spawn published no record"
  [ "$(gate_reads "$case_dir")" = 0 ] || fail "a secondmate spawn asked the limits gate: $(cat "$case_dir/gate.log")"
  pass "a low Claude limits gate is never read for a secondmate spawn"
}

test_batch_names_a_limits_deferral() {
  local case_dir home out rc=0
  case_dir=$(make_case limits-batch task-c task-d task-e)
  home="$case_dir/home"
  limits_home "$case_dir"
  plant_gate "$home" low
  # One batch of two Claude pairs. A batch shares one harness (--harness), so a
  # Codex pair cannot sit in a Claude batch; the Codex batch below runs under
  # the same low gate.
  out=$(limits_spawn "$case_dir" claude "task-c=$case_dir/project" "task-e=$case_dir/other-project" \
    --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a Claude batch under a low gate did not exit with the deferral status: $out"
  assert_contains "$out" "$(limits_deferral task-c)" "the batch did not pass on task-c's whole deferral line"
  assert_contains "$out" "$(limits_deferral task-e)" "the batch did not pass on task-e's whole deferral line"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - Claude limits are low, so it stays queued" \
    "the batch did not name task-c's limits deferral"
  assert_contains "$out" "batch: DEFERRED task-e ($case_dir/other-project) - Claude limits are low, so it stays queued" \
    "the batch did not name task-e's limits deferral"
  assert_not_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - its project" "the batch called a limits deferral a capacity wait"
  assert_not_contains "$out" "batch: FAILED" "the batch reported a deferral as a failure"
  [ "$(gate_reads "$case_dir")" = 2 ] || fail "each Claude pair should ask the gate once: $(cat "$case_dir/gate.log")"
  rc=0
  out=$(LIMITS_PANE=$(new_worktree "$case_dir" task-d) limits_spawn "$case_dir" codex "task-d=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a Codex batch under the same low gate did not spawn: $out"
  assert_contains "$out" "spawned task-d" "the Codex batch pair did not launch"
  [ "$(gate_reads "$case_dir")" = 2 ] || fail "a Codex pair asked the Claude limits gate: $(cat "$case_dir/gate.log")"
  pass "a batch passes on each pair's whole limits deferral and names it as such, while a Codex batch under the same gate spawns"
}

test_undeclared_capacity_keeps_dispatch_uncapped
test_available_capacity_admits_the_worker
test_exhausted_capacity_defers_without_leaving_anything_behind
test_fleet_ledger_records_a_deferral_as_a_capacity_wait
test_spaced_project_name_is_declared
test_hash_prefixed_project_name_is_declared
test_symlinked_home_counts_each_worker_once
test_release_frees_a_place
test_restart_does_not_count_its_own_record
test_occupancy_counts_only_this_projects_workers
test_capacity_is_shared_by_every_local_home
test_unreadable_holders_refuse_admission
test_concurrent_spawns_cannot_both_take_the_last_place
test_failed_spawn_after_admission_holds_no_place
test_unreadable_declaration_refuses_every_spawn
test_batch_reports_a_deferred_pair
test_orca_spawn_is_admitted_under_the_shared_project_lock
test_lane_capacity_gate_is_opt_in
test_lane_capacity_gate_defers_without_leaving_anything_behind
test_lane_capacity_gate_refuses_an_unreadable_opt_in
test_a_build_refused_for_room_starts_itself_once
test_a_waiting_build_keeps_its_place_and_passes_start_one
test_a_waiting_build_that_cannot_start_is_told_once
test_a_person_can_take_a_waiting_build_over
test_two_homes_after_one_place_start_one_in_order
test_a_review_starts_while_the_processors_are_busy_and_a_build_does_not
test_a_waiting_review_goes_before_a_waiting_build
test_a_low_limits_gate_defers_a_fresh_claude_spawn_leaving_nothing_behind
test_an_ok_unknown_stale_or_missing_limits_gate_spawns_as_today
test_a_low_limits_gate_does_not_hold_codex_or_an_undeclared_home
test_an_invalid_account_list_keeps_its_refusal_under_a_low_gate
test_a_repeated_dispatch_while_away_defers_again_without_a_hold
test_batch_names_a_limits_deferral
test_a_low_limits_gate_does_not_hold_a_secondmate
