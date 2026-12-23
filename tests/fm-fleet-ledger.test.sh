#!/usr/bin/env bash
# tests/fm-fleet-ledger.test.sh - the opt-in fleet activity ledger, driven
# through the real producers: bin/fm-spawn.sh (fake tmux, real git worktree),
# the real watcher through bin/fm-watch-checkpoint.sh, bin/fm-pr-check.sh,
# bin/fm-merge-local.sh, the shared PR merge outcome in bin/fm-merge-outcome-lib.sh, and
# bin/fm-teardown.sh. docs/fleet-ledger.md owns the record contract. The other
# producers are covered where their own harness lives: the session runner in
# tests/fm-session-runner.test.sh, a relaunch in tests/fm-control-relaunch.test.sh,
# a tier step-up in tests/fm-tier.test.sh, a captain hold in
# tests/fm-captain-hold-lifecycle.test.sh, a capacity deferral in
# tests/fm-project-capacity.test.sh, and a parked PR in tests/fm-park.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fleet-ledger)

make_fakebin() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
# The worker's launch: keep the review links as they stand at that moment, and
# fail it once when asked.
case "$*" in
  "send-keys "*" -l . "*launch*)
    [ ! -f "${FM_HOME:-}/data/review-links.jsonl" ] || cp "$FM_HOME/data/review-links.jsonl" "$(dirname "$0")/.links-at-launch"
    cat "${FM_STATE_OVERRIDE:-${FM_HOME:-}/state}"/*.fix-check > "$(dirname "$0")/.holds-at-launch" 2>/dev/null || true
    if [ -e "$(dirname "$0")/.fail-launch" ]; then rm -f "$(dirname "$0")/.fail-launch"; exit 1; fi ;;
esac
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*) [ -z "${FM_FAKE_PANE_COMMAND:-}" ] || { printf '%s\n' "$FM_FAKE_PANE_COMMAND"; exit 0; } ;;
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
    printf '%s\n' "$name" > "$window_file"
    ;;
  kill-window) : > "$window_file" ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse no-mistakes
  printf '%s\n' "$fakebin"
}

# Sets HOME_DIR PROJ_DIR WT_DIR FAKEBIN TASK for one isolated case.
make_case() {  # <name> <on|off>
  local dir="$TMP_ROOT/$1"
  HOME_DIR="$dir/home"
  PROJ_DIR="$dir/sample"
  TASK="$1-t1"
  WT_DIR="$dir/wt"
  mkdir -p "$HOME_DIR/data/$TASK" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/user-home"
  printf 'claude\n' > "$HOME_DIR/config/crew-harness"
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  touch "$HOME_DIR/state/.last-watcher-beat"
  [ "$2" = off ] || : > "$HOME_DIR/config/fleet-ledger"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "fm/$TASK"
  cat > "$HOME_DIR/data/$TASK/brief.md" <<EOF
# Task
## Captain's intent
Exercise the fleet ledger for $TASK.

## Firstmate spec
Nothing to build.
EOF
  FAKEBIN=$(make_fakebin "$dir")
}

in_home() {  # <command...>: run one real script against the case home
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    PATH="$FAKEBIN:$PATH" "$@"
}

# Spawn on a spec, write status lines, poll once, land locally, clean up.
run_lifecycle() {
  local out
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off \
    --spec https://github.com/acme/sample/issues/7 2>&1) || fail "spawn failed: $out"
  {
    printf 'working [at=1790000000]: setup done\n'
    printf 'needs-decision [key=pick-one]: choose "a"\\b or c\n'
    printf 'resolved: [key=pick-one]  chose a\n'
    printf 'partial line without its newline'
  } >> "$HOME_DIR/state/$TASK.status"
  out=$(in_home env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 2 2>&1)
  case "$out" in *"checkpoint:"*|*"signal:"*) ;; *) fail "watcher checkpoint did not run: $out" ;; esac
  LEDGER_AFTER_POLL=$(cat "$HOME_DIR/state/fleet-ledger.jsonl" 2>/dev/null || true)
  printf ' finished\ndone: ready in branch\n' >> "$HOME_DIR/state/$TASK.status"
  printf 'landed\n' > "$WT_DIR/landed.txt"
  git -C "$WT_DIR" add landed.txt
  git -C "$WT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'landed'
  printf 'local_done_head=%s\n' "$(git -C "$WT_DIR" rev-parse HEAD)" >> "$HOME_DIR/state/$TASK.meta"
  cp "$HOME_DIR/state/$TASK.meta" "$HOME_DIR/state/$TASK.meta.kept"
  out=$(in_home "$ROOT/bin/fm-merge-local.sh" "$TASK" 2>&1) || fail "local merge failed: $out"
  out=$(in_home "$ROOT/bin/fm-teardown.sh" "$TASK" 2>&1) || fail "teardown failed: $out"
}

ledger_rows() {  # <jq filter>: print one compact row per ledger record
  jq -c "$1" "$HOME_DIR/state/fleet-ledger.jsonl"
}

test_flag_on_records_the_task_lifecycle() {
  local rows
  make_case on-lifecycle on
  run_lifecycle

  jq -e -s 'all(.[]; .v == 2 and (.ts | type) == "number" and (.task | type) == "string"
      and .spec == "acme/sample#7" and has("at") and (.at == null or (.at | type) == "number"))' \
    "$HOME_DIR/state/fleet-ledger.jsonl" >/dev/null \
    || fail "every record must carry v 2, ts, at, event, task, and the task's spec: $(cat "$HOME_DIR/state/fleet-ledger.jsonl")"
  assert_equals 'spec=acme/sample#7' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta.kept" 2>/dev/null || true)" \
    "the spawn did not record the spec in the task record"
  rows=$(ledger_rows '[.event, .task] + (del(.v, .ts, .at, .spec, .event, .task) | to_entries | map(.value))')
  assert_equals "$(cat <<EOF
["task.dispatched","$TASK","ship","sample","claude",null]
["task.status","$TASK","working",null," setup done"]
["task.status","$TASK","needs-decision","pick-one"," choose \"a\"\\\\b or c"]
["task.waiting","$TASK","pick-one","firstmate"]
["task.status","$TASK","resolved","pick-one"," [key=pick-one]  chose a"]
["task.waiting","$TASK","pick-one",null]
["task.status","$TASK",null,null,"partial line without its newline finished"]
["task.status","$TASK","done",null," ready in branch"]
["task.merged","$TASK","local"]
["task.cleaned_up","$TASK"]
EOF
)" "$rows" "ledger rows"
  assert_equals '[1790000000,null,null,null,null]' \
    "$(ledger_rows 'select(.event == "task.status") | .at' | jq -sc .)" \
    "a status record's at is its line's own stamp, and null for a line without one"
  assert_equals true "$(ledger_rows 'select(.event | IN("task.merged", "task.cleaned_up")) | .at == .ts' | jq -s all)" \
    "a record written as the thing happens has at equal to ts"
  assert_equals "$(sed -n 's/^spawn_gen=s\([0-9]*\)\..*/\1/p' "$HOME_DIR/state/$TASK.meta.kept")" \
    "$(ledger_rows 'select(.event == "task.dispatched") | .at')" \
    "the dispatch is timed by the launch its task record names, which a build's first phase starts from"
  assert_not_contains "$LEDGER_AFTER_POLL" "partial line" "the poll recorded a line before its newline arrived"
  assert_contains "$LEDGER_AFTER_POLL" '"state":"needs-decision"' "the watcher poll did not record the status lines"
  assert_equals "" "$(cd "$HOME_DIR/state" && find . -name ".$TASK.fleet-ledger-*")" "cleanup left the task's ledger files behind"
  pass "flag on: dispatch, polled status lines with the waits they open and close, the local merge after its task's pending lines, and cleanup are recorded in order, each with the spec and its own time"
}

test_flag_on_records_a_pr_merge_once() {
  local pr_url=https://github.com/acme/sample/pull/7 rows
  make_case on-pr on
  mkdir -p "$HOME_DIR/state"
  printf 'done: PR %s checks green\n' "$pr_url" > "$HOME_DIR/state/$TASK.status"
  (
    # shellcheck source=bin/fm-merge-outcome-lib.sh
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" self \
      || fail "the merge outcome was not recorded"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" poll \
      || fail "the repeated merge outcome failed"
  ) || exit 1
  rows=$(ledger_rows '[.event, .state, .via, .pr]')
  assert_equals "$(cat <<EOF
["task.status","done",null,null]
["task.merged",null,"pr","$pr_url"]
EOF
)" "$rows" "PR merge rows"
  assert_equals true "$(ledger_rows 'select(.event == "task.merged") | .at == .ts')" \
    "a merge this home made is timed when it was made"
  # A merge the poll only noticed has no time of its own.
  make_case on-pr-detected on
  (
    # shellcheck source=bin/fm-merge-outcome-lib.sh
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" poll \
      || fail "the detected merge outcome was not recorded"
  ) || exit 1
  assert_equals '["task.merged",null,"pr"]' "$(ledger_rows '[.event, .at, .via]')" "detected PR merge row"
  pass "flag on: a PR merge is recorded once, after the task's pending status lines, with no time when it was only noticed"
}

test_flag_on_records_a_pr_registration() {
  local pr_url=https://github.com/acme/sample/pull/9 rows out
  make_case on-pr-ready on
  # An unreadable forge answer: no draft refusal and no recorded head.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/gh"
  chmod +x "$FAKEBIN/gh"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode direct-PR --yolo off 2>&1) \
    || fail "spawn failed: $out"
  printf 'done: PR %s\n' "$pr_url" >> "$HOME_DIR/state/$TASK.status"
  out=$(in_home "$ROOT/bin/fm-pr-check.sh" "$TASK" "$pr_url" 2>&1) || fail "PR registration failed: $out"
  out=$(in_home env FM_PR_CHECK_MERGE=1 "$ROOT/bin/fm-pr-check.sh" "$TASK" "$pr_url" 2>&1) \
    || fail "merge-time PR re-record failed: $out"
  rows=$(ledger_rows '[.event, .state, .pr, .key, .on]')
  assert_equals "$(cat <<EOF
["task.dispatched",null,null,null,null]
["task.status","done",null,null,null]
["task.pr_ready",null,"$pr_url",null,null]
["task.waiting",null,null,"fm:merge","josh"]
EOF
)" "$rows" "PR registration rows"
  (
    # shellcheck source=bin/fm-merge-outcome-lib.sh
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" self \
      || fail "the merge outcome was not recorded"
  ) || exit 1
  assert_equals '["task.waiting","fm:merge",null]' "$(ledger_rows '[.event, .key, .on]' | tail -n 1)" \
    "the recorded merge did not close the wait on the captain"
  # A task whose merges need no captain opens no wait.
  make_case on-pr-ready-yolo on
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/gh"
  chmod +x "$FAKEBIN/gh"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode direct-PR --yolo on 2>&1) \
    || fail "spawn failed: $out"
  out=$(in_home "$ROOT/bin/fm-pr-check.sh" "$TASK" "$pr_url" 2>&1) || fail "PR registration failed: $out"
  assert_equals '["task.dispatched","task.pr_ready"]' "$(ledger_rows .event | jq -sc .)" "PR registration rows with yolo on"
  pass "flag on: registering a PR records task.pr_ready with its full URL after the task's pending status lines, opens a wait on the captain only when the task's merges need the captain, closes it at the merge, and the merge-time re-record adds nothing"
}

# Scaffold a real brief for TASK and print its status command, filled the way a
# worker fills it.
# Optional arguments are the scaffold's state and config overrides; the
# scaffold runs from the home, so a relative config override names its config/.
worker_status_command() {  # <state> <note> [<state-dir> [<config-dir>]]
  local cmd
  rm -rf "${HOME_DIR:?}/data/$TASK"
  (cd "$HOME_DIR" && in_home env FM_STATE_OVERRIDE="${3:-$HOME_DIR/state}" \
    FM_CONFIG_OVERRIDE="${4:-$HOME_DIR/config}" \
    "$ROOT/bin/fm-brief.sh" "$TASK" sample --mode no-mistakes >/dev/null) \
    || fail "brief scaffold failed"
  # shellcheck disable=SC2016 # Match literal backticks in the generated brief.
  cmd=$(sed -n '/`echo "{state}/s/.*`\(echo .*\)`.*/\1/p' "$HOME_DIR/data/$TASK/brief.md" | head -1)
  [ -n "$cmd" ] || fail "the brief carries no status command"
  cmd=${cmd//\{state\}/$1}
  cmd=${cmd//<epoch>/1790000000}
  printf '%s\n' "${cmd//\{one short line\}/$2}"
}

# Run a filled status command as a worker would: a plain shell with no
# firstmate environment.
run_worker_command() {  # <command>
  env -i PATH="$PATH" HOME="$HOME_DIR/user-home" bash -c "$1"
}

test_worker_status_line_is_recorded_when_written() {
  local out
  make_case on-immediate on
  mkdir -p "$HOME_DIR/data"
  out=$(run_worker_command "$(worker_status_command needs-decision 'pick a lamp colour')" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "needs-decision [at=1790000000]: pick a lamp colour" \
    "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  assert_equals '["task.status","needs-decision"," pick a lamp colour"]' \
    "$(ledger_rows 'select(.event == "task.status") | [.event, .state, .text]')" "ledger rows right after the append"
  assert_equals '["task.waiting","default","firstmate",1790000000]' \
    "$(ledger_rows 'select(.event == "task.waiting") | [.event, .key, .on, .at]')" "the wait the line opens"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "backstop capture failed: $out"
  assert_equals 2 "$(wc -l < "$HOME_DIR/state/fleet-ledger.jsonl" | tr -d ' ')" \
    "ledger records after the backstop capture"
  pass "flag on: a worker's status command records its line at once, and the watcher backstop does not record it again"
}

test_worker_status_line_is_recorded_under_a_state_override() {
  local out state_dir
  make_case on-state-override on
  state_dir="$TMP_ROOT/on-state-override/elsewhere/state"
  mkdir -p "$HOME_DIR/data" "$state_dir"
  out=$(run_worker_command "$(worker_status_command blocked 'need a token' "$state_dir")" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "blocked [at=1790000000]: need a token" "$(cat "$state_dir/$TASK.status")" "status log"
  assert_equals '["task.status","blocked"]' \
    "$(jq -c 'select(.event == "task.status") | [.event, .state]' "$state_dir/fleet-ledger.jsonl" 2>/dev/null)" \
    "ledger rows right after the append"
  pass "flag on, state override outside the home: the worker's status command records its line at once"
}

test_worker_status_line_is_recorded_under_a_relative_config_override() {
  local out
  make_case on-relative-config on
  mkdir -p "$HOME_DIR/data"
  out=$(cd "$PROJ_DIR" && run_worker_command \
    "$(worker_status_command needs-decision 'which lamp' "$HOME_DIR/state" config)" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals '["task.status","needs-decision"]' "$(ledger_rows 'select(.event == "task.status") | [.event, .state]')" \
    "ledger rows right after the append"
  pass "flag on, relative config override: a worker running elsewhere still records its line at once"
}

test_worker_status_command_fails_when_the_append_fails() {
  local out rc=0
  make_case on-append-fails on
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state/$TASK.status"
  out=$(run_worker_command "$(worker_status_command failed 'tests broke')" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the worker status command succeeded although its append failed: $out"
  [ ! -e "$HOME_DIR/state/fleet-ledger.jsonl" ] || fail "a failed append still wrote a ledger record"
  pass "append failing: the worker's status command exits nonzero and records nothing"
}

test_worker_status_line_lands_when_the_ledger_fails() {
  local out
  make_case on-failing on
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state/fleet-ledger.jsonl"
  out=$(run_worker_command "$(worker_status_command failed 'tests broke')" 2>&1) \
    || fail "a ledger failure changed the worker status command's result: $out"
  assert_equals "" "$out" "worker status command output"
  assert_equals "failed [at=1790000000]: tests broke" \
    "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  rmdir "$HOME_DIR/state/fleet-ledger.jsonl"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "backstop capture failed: $out"
  assert_equals '["task.status","failed"]' "$(ledger_rows '[.event, .state]')" \
    "ledger rows after the backstop capture"
  pass "ledger failing: the worker's status line still lands exactly, quietly, and the backstop records it later"
}

test_worker_status_line_with_the_flag_absent() {
  local out leftovers
  make_case off-immediate off
  mkdir -p "$HOME_DIR/data"
  out=$(run_worker_command "$(worker_status_command 'done' 'ready')" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "" "$out" "worker status command output"
  assert_equals "done [at=1790000000]: ready" "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  leftovers=$(cd "$HOME_DIR/state" && find . -name '*fleet-ledger*')
  assert_equals "" "$leftovers" "ledger files with the flag absent"
  pass "flag off: the worker's status command is a plain append and leaves no ledger file, offset, or lock"
}

test_flag_off_writes_nothing() {
  local leftovers
  make_case off-lifecycle off
  run_lifecycle
  leftovers=$(cd "$HOME_DIR/state" && find . -name '*fleet-ledger*')
  assert_equals "" "$leftovers" "ledger files with the flag absent"
  pass "flag off: the whole lifecycle leaves no ledger file, offset, or lock"
}

# Append one status line the way firstmate's own scripts do, then capture.
status_line() {  # <line>
  printf '%s\n' "$1" >> "$HOME_DIR/state/$TASK.status"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" capture || fail "capture failed after: $1"
}

waits() {  # the task.waiting rows so far, as [key, on, at]
  ledger_rows 'select(.event == "task.waiting") | [.key, .on, .at]'
}

test_tagged_worker_status_lines_open_and_close_waits() {
  local out
  make_case on-tags on
  mkdir -p "$HOME_DIR/data"
  printf 'kind=ship\nspec=acme/sample#9\n' > "$HOME_DIR/state/$TASK.meta"
  out=$(run_worker_command "$(worker_status_command 'paused [on=job]' 'the full test run')" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "paused [on=job] [at=1790000000]: the full test run" "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  assert_equals '["task.status","paused",null," the full test run","acme/sample#9"]' \
    "$(ledger_rows 'select(.event == "task.status") | [.event, .state, .key, .text, .spec]')" \
    "the tagged line's status record reads as an untagged one's would"
  assert_equals '["fm:pause","job",1790000000]' "$(waits)" "a tagged pause"
  status_line 'working [at=1790000100]: tests green'
  status_line 'paused: waiting'
  status_line 'paused [on=external] [key=vendor] [at=1790000200]: the vendor sandbox'
  status_line 'resolved [key=other] [at=1790000250]: an unrelated answer'
  # What was open is kept between captures; losing that file changes nothing.
  rm -f "$HOME_DIR/state/.$TASK.fleet-ledger-fold"
  status_line 'resolved [key=vendor] [at=1790000300]: sandbox is back'
  status_line 'needs-decision [key=plan] [on=architect] [at=1790000400]: which store'
  status_line 'blocked [on=nobody] [at=1790000500]: a tag that is not one of the values'
  status_line 'needs-decision [key=captain-hold-x-1] [at=1790000550]: captain hold x: relayed from another home'
  status_line 'paused [on=other-work] [at=1790000600]: waiting for the other spec'
  # Nor does a kept file that is for some other point in the log.
  printf 'offset\t1\non\tghost\tjosh\nopen\tghost\tblocked\n' > "$HOME_DIR/state/.$TASK.fleet-ledger-fold"
  status_line 'done [at=1790000700]: PR https://github.com/acme/sample/pull/3'
  assert_equals "$(cat <<EOF
["fm:pause","job",1790000000]
["fm:pause",null,1790000100]
["fm:pause","unstated",null]
["fm:pause","external",1790000200]
["fm:pause",null,1790000300]
["plan","architect",1790000400]
["default","firstmate",1790000500]
["fm:pause","other-work",1790000600]
["plan",null,1790000700]
["default",null,1790000700]
["fm:pause",null,1790000700]
EOF
)" "$(waits)" "waits opened and closed by status lines"
  assert_equals true "$(ledger_rows 'select(.event == "task.waiting") | .spec == "acme/sample#9"' | jq -s all)" \
    "a wait carries its task's spec"
  pass "flag on: a pause is on its tag or unstated, a decision on its tag or firstmate, each closes by the status reader's own rules, a relayed captain hold opens nothing, and a lost or stale record of what was open changes no wait"
}

test_cleanup_closes_waits_left_open() {
  local out
  make_case on-cleanup-waits on
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) \
    || fail "spawn failed: $out"
  status_line 'blocked [key=stuck] [at=1790000000]: cannot reach the registry'
  status_line 'paused [on=job] [at=1790000100]: a long run'
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run firstmate || fail "could not open a script wait"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run firstmate || fail "could not repeat a script wait"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:merge clear || fail "clearing a wait that is not open failed"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" cleaned_up "$TASK" || fail "cleanup record failed"
  assert_equals "$(cat <<EOF
["task.waiting","stuck","firstmate"]
["task.waiting","fm:pause","job"]
["task.waiting","fm:run","firstmate"]
["task.waiting","stuck",null]
["task.waiting","fm:pause",null]
["task.waiting","fm:run",null]
["task.cleaned_up",null,null]
EOF
)" "$(ledger_rows 'select(.event != "task.status" and .event != "task.dispatched") | [.event, .key, .on]')" "rows through cleanup"
  pass "flag on: a script's wait is recorded once, clearing one that is not open writes nothing, and cleanup closes every wait still open before its own record"
}

test_script_wait_takes_its_time() {
  local rc=0
  make_case on-wait-at on
  in_home "$ROOT/bin/fm-fleet-ledger.sh" stopped "$TASK" 'the cap is reached' 1790000500 || fail "could not record a stop"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run architect --at 1790000500 || fail "could not open a timed wait"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run firstmate --at 1790000500 || fail "could not move a timed wait"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run clear --at 1790000900 || fail "could not close a timed wait"
  assert_equals "$(cat <<EOF
["build.stopped",null,null,1790000500]
["task.waiting","fm:run","architect",1790000500]
["task.waiting","fm:run","firstmate",1790000500]
["task.waiting","fm:run",null,1790000900]
EOF
)" "$(ledger_rows '[.event, .key, .on, .at]')" "a script's wait opens, moves, and closes at the times it names"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" fm:run firstmate --at soon 2>/dev/null || rc=$?
  assert_equals 2 "$rc" 'a time that is not a number is a usage error'
  pass "flag on: waiting --at records the wait at the time it names, as a stop's own time"
}

test_bridge_ask_wait_key() {
  local out rc key
  make_case on-bridge-ask on
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off --spec acme/sample#7 2>&1) \
    || fail "spawn failed: $out"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" bridge:ask:toolu_01Ab-c_9 josh \
    || fail "a Bridge build's ask wait was refused"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" bridge:ask:toolu_01Ab-c_9 josh || fail "repeating it failed"
  in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" bridge:ask:toolu_01Ab-c_9 clear || fail "closing it failed"
  assert_equals "{\"event\":\"task.waiting\",\"task\":\"$TASK\",\"spec\":\"acme/sample#7\",\"key\":\"bridge:ask:toolu_01Ab-c_9\",\"on\":\"josh\"}
{\"event\":\"task.waiting\",\"task\":\"$TASK\",\"spec\":\"acme/sample#7\",\"key\":\"bridge:ask:toolu_01Ab-c_9\",\"on\":null}" \
    "$(ledger_rows 'select(.event == "task.waiting") | del(.v, .ts, .at)')" "the ask's two records"
  assert_equals '["at","event","key","on","spec","task","ts","v"]' \
    "$(ledger_rows 'select(.event == "task.waiting") | keys' | jq -sc 'unique | .[]')" \
    "the ask records carry exactly these members"
  for key in bridge:ask: bridge:ask:a:b 'bridge:ask:a b' bridge:ask:a.b bridge:other:x bridge:askx; do
    out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" waiting "$TASK" "$key" josh 2>&1) && rc=0 || rc=$?
    expect_code 2 "$rc" "the key '$key' must be refused: $out"
  done
  pass "flag on: a Bridge build's ask wait (bridge:ask:<tool-use id>) opens and closes once, and other bridge: shapes are refused"
}

# --- the spec's model and what decided the launched one ----------------------

# A case whose brief carries a Models line (none with an empty argument), and a
# dispatch rules file whose rule_2 runs claude-sonnet-5-5, resolved clear.
model_case() {  # <name> <models-line|''> [resolution-source]
  make_case "$1" on
  [ -z "$2" ] || printf '%s\n' "$2" >> "$HOME_DIR/data/$TASK/brief.md"
  cat > "$HOME_DIR/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Docs only.","use":{"harness":"claude","model":"claude-haiku-5-5","effort":"low"}},
          {"when":"Small code change.","use":{"harness":"claude","model":"claude-sonnet-5-5","effort":"medium"}}],
 "default":{"harness":"claude","model":"claude-opus-5-5","effort":"medium"}}
JSON
  printf '{"task":"%s","status":"clear","profile":{"harness":"claude","model":"claude-sonnet-5-5","effort":"medium"},"tier":null,"source":"%s"}\n' \
    "$TASK" "${3:-rule_2}" > "$HOME_DIR/data/$TASK/dispatch-resolution.json"
  printf '{"v":1,"ts":1,"event":"dispatch.resolved","task":"%s","status":"clear","rule":"rule_2"}\n' "$TASK" \
    > "$HOME_DIR/data/dispatch-record.jsonl"
}

model_spawn() {  # <extra spawn arguments...>
  local out
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off "$@" 2>&1) \
    || fail "spawn failed: $out"
}

model_fields() {  # <event>: [spec_model, model_why] of the task's last such record, null when absent
  ledger_rows "select(.event == \"$1\") | [.spec_model, .model_why]" | tail -n 1
}

model_keys() {  # <event>: whether the last such record has each member
  ledger_rows "select(.event == \"$1\") | [has(\"spec_model\"), has(\"model_why\")]" | tail -n 1
}

test_launch_records_the_spec_model_and_why() {
  model_case model-rule 'Models: build Opus 5.5 medium'
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '["claude-opus-5-5","dispatch rule rule_2"]' "$(model_fields task.dispatched)" \
    "a dispatch rule running another model than the line names both, the rule as the reason"

  # A rule whose floor fell through: the history still names the rule, but the
  # default profiles chose the model, and the record says so.
  model_case model-default 'Models: build Opus 5.5 medium' default
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '["claude-opus-5-5","dispatch default profile"]' "$(model_fields task.dispatched)" \
    "a default fallback names the default profile, not the bypassed rule"

  model_case model-override 'Models: build Opus 5.5 medium'
  model_spawn --spec none --harness claude --model claude-haiku-5-5 --effort low --dispatch-override 'docs only, cheap model'
  assert_equals '["claude-opus-5-5","dispatch override: docs only, cheap model"]' "$(model_fields task.dispatched)" \
    "an override writes its text"

  model_case model-move 'Models: build Opus 5.5 medium'
  in_home "$ROOT/bin/fm-moves.sh" record mv-1 model acme/sample#7 --value claude-haiku-5-5 >/dev/null || fail "could not record the move"
  model_spawn --spec acme/sample#7 --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '["claude-opus-5-5","a Bridge Move set claude-haiku-5-5 for acme/sample#7"]' "$(model_fields task.dispatched)" \
    "a Bridge Move wins over the dispatch rule"

  model_case model-match 'Models: build Sonnet 5.5 medium'
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '[true,false]' "$(model_keys task.dispatched)" "a matching model writes spec_model only"

  model_case model-none ''
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '[false,false]' "$(model_keys task.dispatched)" "no Models line writes neither"

  model_case model-provider 'Models: build GPT 6.2 Sol medium'
  rm -f "$HOME_DIR/config/crew-dispatch.json"
  model_spawn --spec none --harness claude --model openai-codex/gpt-6.2-sol
  assert_equals '["GPT 6.2 Sol",null]' "$(model_fields task.dispatched)" \
    "openai-codex/gpt-6.2-sol matches a line naming GPT 6.2 Sol"
  pass "flag on: a launch records the model the spec's Models line names, and what decided a different one, in the spec's order"
}

test_relaunch_records_a_step_up_reason_and_a_failed_one_nothing() {
  local out before
  model_case model-relaunch 'Models: build Sonnet 5.5 medium'
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh FM_SPAWN_STEP_UP_WHY='from the mid tier to the high tier, because the worker reported failed' \
    "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-opus-5-5 --effort high 2>&1) \
    || fail "relaunch failed: $out"
  assert_equals '["claude-sonnet-5-5","step-up: from the mid tier to the high tier, because the worker reported failed"]' \
    "$(model_fields task.relaunched)" "a successful relaunch after a step-up carries its reason"
  before=$(ledger_rows . | grep -c .)
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh FM_SPAWN_STEP_UP_WHY='from the high tier to the top tier, because the worker reported failed' \
    "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-opus-5-5 --effort bogus 2>&1) \
    && fail "a relaunch with a bad effort launched: $out"
  assert_equals "$before" "$(ledger_rows . | grep -c .)" "a failed step-up writes nothing new"
  # An explicit relaunch that happens to use the old dispatch model: the old
  # resolution did not govern it, so no rule is named.
  model_case model-relaunch-old 'Models: build Opus 5.5 medium'
  model_spawn --spec none --harness claude --model claude-sonnet-5-5 --effort medium
  assert_equals '["claude-opus-5-5","dispatch rule rule_2"]' "$(model_fields task.dispatched)" "the fresh launch names its rule"
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude \
    --model claude-sonnet-5-5 --effort medium 2>&1) || fail "explicit relaunch failed: $out"
  assert_equals '["claude-opus-5-5",null]' "$(model_fields task.relaunched)" \
    "an explicit relaunch on the old dispatch model names no dispatch rule"
  pass "flag on: a relaunch after a step-up records its reason, a failed one writes nothing, and an explicit relaunch credits no old rule"
}

# A brief for another task of the case's home, with extra lines in its spec.
write_brief() {  # <task> <firstmate-spec-line>...
  local task=$1
  shift
  mkdir -p "$HOME_DIR/data/$task"
  {
    printf "# Task\n## Captain's intent\nReview the work.\n\n## Firstmate spec\n"
    printf '%s\n' "$@"
  } > "$HOME_DIR/data/$task/brief.md"
}

test_review_worker_takes_the_spec_of_what_it_reviews() {
  local out pr_url=https://github.com/acme/sample/pull/9
  make_case on-review on
  # The reviewed task is in this home, on a spec, with one round already handed over.
  printf 'kind=ship\nspec=acme/sample#7\npr=%s\n' "$pr_url" > "$HOME_DIR/state/built.meta"
  mkdir -p "$HOME_DIR/data/built"
  : > "$HOME_DIR/data/built/review-1.md"
  write_brief "$TASK" 'Review of: built'
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout 2>&1) || fail "review spawn failed: $out"
  assert_equals 'spec=acme/sample#7' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta")" "the review task's recorded spec"
  assert_equals "[\"review.started\",\"$TASK\",\"acme/sample#7\",\"built\",\"$pr_url\",2]" \
    "$(ledger_rows 'select(.event == "review.started") | [.event, .task, .spec, .of, .pr, .round]')" "review of a task in this home"
  assert_equals true "$(ledger_rows 'select(.event == "task.dispatched") | .spec == "acme/sample#7"')" \
    "the review worker's own records carry the spec"
  pass "flag on: a review of a task this home holds takes that task's spec and opens the next round"
}

test_review_worker_reads_the_spec_a_pull_request_closes() {
  local out pr_url=https://github.com/acme/sample/pull/12
  make_case on-review-pr on
  cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "pr view https://github.com/acme/sample/pull/12 --json body --jq .body")
    printf 'Adds the stage log.\n\nCloses #41\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$FAKEBIN/gh"
  write_brief "$TASK" "- Review of: $pr_url"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout 2>&1) || fail "review spawn failed: $out"
  assert_equals 'spec=acme/sample#41' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta")" "the review task's recorded spec"
  assert_equals "[\"review.started\",\"acme/sample#41\",null,\"$pr_url\",null]" \
    "$(ledger_rows 'select(.event == "review.started") | [.event, .spec, .of, .pr, .round]')" "review of a pull request"
  # A pull request that closes nothing names no spec, and the review still starts.
  make_case on-review-nospec on
  printf '#!/usr/bin/env bash\nprintf "Part of acme/sample#41\\n"\n' > "$FAKEBIN/gh"
  chmod +x "$FAKEBIN/gh"
  write_brief "$TASK" "Review of: $pr_url"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout 2>&1) || fail "review spawn failed: $out"
  assert_equals '' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta" || true)" "a review with no closing reference records no spec"
  assert_equals '["review.started",null]' "$(ledger_rows 'select(.event == "review.started") | [.event, .spec]')" \
    "review of a pull request that closes nothing"
  pass "flag on: a review of a pull request takes the spec its body closes, and none when it closes nothing"
}

# A builder task of the case's home on branch fm/<task> of acme/sample, with
# no pull request recorded, built on codex; the fake forge says the pull
# request's head branch is fm/<branch-task> at <sha>.
review_link_case() {  # <name> <builder>... (each gets a task record)
  local name=$1 b proj
  shift
  make_case "$name" on
  proj="$TMP_ROOT/$name/builder-project"
  git init -q "$proj"
  git -C "$proj" remote add origin https://github.com/acme/sample.git
  for b in "$@"; do
    fm_write_meta "$HOME_DIR/state/$b.meta" kind=ship "project=$proj" branch=fm/build-1 harness=codex model=gpt-6.2 spec=acme/sample#7
  done
  REVIEW_HEAD=1111111111111111111111111111111111111111
  cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in
  "pr view https://github.com/acme/sample/pull/31 --json headRefName,headRefOid,isCrossRepository "*) printf 'fm/build-1\t%s\tfalse\n' "$REVIEW_HEAD" ;;
  *"--json body"*) printf 'Closes #7\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$FAKEBIN/gh"
}

review_links() {  # <jq filter>: one compact row per link line
  jq -c "$1" "$HOME_DIR/data/review-links.jsonl"
}

test_review_is_linked_to_its_build_before_it_starts() {
  local out pr_url=https://github.com/acme/sample/pull/31 with attempt
  for with in no-spec-line spec-line; do
    review_link_case "link-$with" build-1
    if [ "$with" = spec-line ]; then
      write_brief "$TASK" "Review of: $pr_url" 'Spec: https://github.com/acme/sample/issues/7'
    else
      write_brief "$TASK" "Review of: $pr_url"
    fi
    # The first launch fails, and firstmate retries the spawn: the failed
    # attempt is marked, and only the retry is a review that started.
    touch "$FAKEBIN/.fail-launch"
    out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) && fail "$with: the failing launch succeeded: $out"
    assert_equals '[["launch-failed"]]' "$(jq -sc '[.[] | select(.event != null) | [.event]]' "$HOME_DIR/data/review-links.jsonl")" "$with: the failed launch is marked"
    assert_equals 0 "$(ledger_rows 'select(.event == "review.started")' 2>/dev/null | grep -c .)" "$with: a launch that failed started no review"
    # The build has not recorded its pull request: the replay of a review whose
    # records named nothing.
    rm -f "$FAKEBIN/.links-at-launch"
    : > "$FAKEBIN/.spawn-window"  # the failed launch's window is closed before the retry
    out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) || fail "$with: review spawn failed: $out"
    attempt=$(ledger_rows 'select(.event == "review.started") | .attempt' | tr -d '"')
    [ -n "$attempt" ] || fail "$with: no review.started"
    # At the moment the worker was launched, its link was already recorded.
    assert_equals "[\"review\",\"build-1\",[\"build-1\"],\"acme/sample#7\",\"$pr_url\",\"$REVIEW_HEAD\",1,\"proven\",\"$TASK\",\"claude\"]" \
      "$(jq -c --arg a "$attempt" 'select(.attempt == $a and .event == null) | [.kind, .builder, .candidates, .spec, .pr, .head, .round, .link, .reviewer.task, .reviewer.harness]' "$FAKEBIN/.links-at-launch")" \
      "$with: the link line as it stood at the launch"
    assert_equals "[\"build-1\",\"$pr_url\",1,\"$REVIEW_HEAD\",\"proven\",\"review\"]" \
      "$(ledger_rows 'select(.event == "review.started") | [.of, .pr, .round, .head, .link, .kind]')" "$with: review.started names the build"
    assert_contains "$(cat "$HOME_DIR/data/$TASK/launch-brief.md")" "this review is of build task build-1, pull request $pr_url, at head $REVIEW_HEAD, review round 1" \
      "$with: the reviewer is told what it reviews"
    assert_grep "proof_hold=review $TASK's findings are not yet handed over" "$FAKEBIN/.holds-at-launch" \
      "$with: the build was held before the worker was launched"
    # A relaunch is the same attempt: no second link line or review.started.
    out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-opus-5-5 2>&1) \
      || fail "$with: relaunch failed: $out"
    assert_equals 2 "$(review_links 'select(.event == null)' | grep -c .)" "$with: one link line for the failed launch and one for the review, through a relaunch"
    assert_equals 1 "$(ledger_rows 'select(.event == "review.started")' | grep -c .)" "$with: one review.started through a relaunch"
    { grep -q "^proof_hold=review $TASK's findings are not yet handed over" "$HOME_DIR/state/build-1.fix-check" \
      && grep -qx 'state=error' "$HOME_DIR/state/build-1.fix-check"; } \
      || fail "$with: a proven review does not hold its build, the way the version before reads, until its findings are handed over"
    # The review's findings are handed over: one review.findings, for the
    # attempt that started, never for the launch that failed.
    printf 'pr=%s\n' "$pr_url" >> "$HOME_DIR/state/build-1.meta"
    printf 'done [at=1]: PR %s\n' "$pr_url" > "$HOME_DIR/state/build-1.status"
    printf '%s\n' '- a log line is noisy' > "$TMP_ROOT/link-$with/findings.md"
    out=$(in_home "$ROOT/bin/fm-session-runner.sh" review build-1 "$TMP_ROOT/link-$with/findings.md" 2>&1) || fail "$with: the findings were not handed over: $out"
    assert_equals "[[\"$attempt\",1,1]]" "$(ledger_rows 'select(.event == "review.findings") | [.attempt, .round, .to_fix]' | jq -sc .)" \
      "$with: one review.findings for the attempt that started"
    assert_no_grep '^proof_hold=.' "$HOME_DIR/state/build-1.fix-check" "$with: the handover lifts the hold"
    assert_no_grep '^required=1' "$HOME_DIR/state/build-1.fix-check" "$with: and asks for no fix check"
  done
  # A restart after the launch but before review.started: the next relaunch
  # writes it, once; a relaunch on another model adds that profile to the link.
  review_link_case link-restart build-1
  write_brief "$TASK" "Review of: $pr_url"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) || fail "restart: review spawn failed: $out"
  attempt=$(review_links 'select(.event == null) | .attempt' | tr -d '"')
  jq -c --arg a "$attempt" 'select(.event != "started")' "$HOME_DIR/data/review-links.jsonl" > "$TMP_ROOT/links.tmp" && mv "$TMP_ROOT/links.tmp" "$HOME_DIR/data/review-links.jsonl"
  jq -c 'select(.event != "review.started")' "$HOME_DIR/state/fleet-ledger.jsonl" > "$TMP_ROOT/ledger.tmp" && mv "$TMP_ROOT/ledger.tmp" "$HOME_DIR/state/fleet-ledger.jsonl"
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-sonnet-5-5 2>&1) || fail "restart: relaunch failed: $out"
  assert_equals "[\"$attempt\",\"build-1\",\"proven\"]" "$(ledger_rows 'select(.event == "review.started") | [.attempt, .of, .link]')" "restart: the relaunch writes the missing review.started"
  assert_equals '[["claude","claude-sonnet-5-5"]]' "$(jq -sc '[.[] | select(.event == "profile") | [.harness, .model]]' "$HOME_DIR/data/review-links.jsonl")" "restart: the new model is added to the link"
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-sonnet-5-5 2>&1) || fail "restart: second relaunch failed: $out"
  assert_equals 1 "$(ledger_rows 'select(.event == "review.started")' | grep -c .)" "restart: still one review.started"
  assert_equals 1 "$(jq -sc '[.[] | select(.event == "profile")] | length' "$HOME_DIR/data/review-links.jsonl")" "restart: the same profile is not added twice"
  # A relaunch on another model whose profile cannot be recorded stops before
  # the worker starts, so no reviewer runs on a profile its link does not show.
  chmod 444 "$HOME_DIR/data/review-links.jsonl"
  rm -f "$FAKEBIN/.links-at-launch"
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-haiku-5-5 2>&1) \
    && fail "restart: a relaunch whose new profile was not recorded went ahead: $out"
  chmod 644 "$HOME_DIR/data/review-links.jsonl"
  assert_contains "$out" 'refusing to relaunch it unrecorded' 'restart: the refusal says why'
  assert_absent "$FAKEBIN/.links-at-launch" 'restart: nothing was relaunched'
  # A relaunch with no linked attempt to continue, or whose link record cannot
  # be read, starts no unlinked review: it holds the build it names, wakes
  # firstmate and tells the architect, and stops. Its pair is the relaunches
  # above, the same reviewer with its link line in place, which go ahead.
  for variant in no-attempt unreadable; do
    review_link_case "relaunch-$variant" build-1
    write_brief "$TASK" "Review of: build-1"
    out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) || fail "relaunch-$variant: review spawn failed: $out"
    rm -f "$HOME_DIR/state/build-1.fix-check"
    if [ "$variant" = no-attempt ]; then
      : > "$HOME_DIR/data/review-links.jsonl"
      why='it has no linked attempt to continue'
    else
      chmod 000 "$HOME_DIR/data/review-links.jsonl"
      why='could not be read'
    fi
    rm -f "$FAKEBIN/.links-at-launch" "$FAKEBIN/.holds-at-launch"
    out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-opus-5-5 2>&1) \
      && fail "relaunch-$variant: an unlinked review was relaunched: $out"
    chmod 644 "$HOME_DIR/data/review-links.jsonl"
    assert_contains "$out" "cannot be relaunched linked: " "relaunch-$variant: the refusal"
    assert_contains "$out" "$why" "relaunch-$variant: says why"
    assert_absent "$FAKEBIN/.holds-at-launch" "relaunch-$variant: nothing was started"
    { grep -qx 'required=1' "$HOME_DIR/state/build-1.fix-check" && grep -qx 'state=error' "$HOME_DIR/state/build-1.fix-check" \
      && grep -q "^proof_hold=review $TASK relaunch not linked: " "$HOME_DIR/state/build-1.fix-check"; } \
      || fail "relaunch-$variant: the build is not held the way both versions' merge checks read: $(cat "$HOME_DIR/state/build-1.fix-check" 2>/dev/null)"
    assert_grep "check: review-relaunch $TASK" "$HOME_DIR/state/.wake-queue" "relaunch-$variant: firstmate is woken"
    assert_grep "board-tell reviewrelaunch-$TASK-build-1: tell architect-sample" "$HOME_DIR/state/.wake-queue" "relaunch-$variant: a home with no board gets the architect's note as a wake"
    # The real merge check of that build refuses it.
    printf 'pr=%s\n' "$pr_url" >> "$HOME_DIR/state/build-1.meta"
    out=$(in_home "$ROOT/bin/fm-pr-merge.sh" build-1 "$pr_url" 2>&1) && fail "relaunch-$variant: the held build merged: $out"
    assert_contains "$out" "cannot merge" "relaunch-$variant: the merge check refuses it"
    assert_contains "$out" "by $TASK" "relaunch-$variant: naming the review that is not linked"
  done
  # A review whose build cannot be held is not launched.
  review_link_case link-unheld build-1
  write_brief "$TASK" "Review of: $pr_url"
  mkdir -p "$HOME_DIR/state/build-1.fix-check"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) && fail "unheld: a review whose build was not held was launched: $out"
  assert_contains "$out" 'could not hold the build review' 'unheld: the refusal says why'
  assert_absent "$FAKEBIN/.links-at-launch" 'unheld: nothing was launched'
  assert_equals '[["launch-failed"]]' "$(jq -sc '[.[] | select(.event != null) | [.event]]' "$HOME_DIR/data/review-links.jsonl")" 'unheld: its link is marked launch-failed'
  # A review whose link cannot be recorded is not launched.
  review_link_case link-unrecorded build-1
  write_brief "$TASK" "Review of: $pr_url"
  mkdir -p "$HOME_DIR/data/review-links.jsonl"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) && fail "unrecorded: a review with no link line was launched: $out"
  assert_contains "$out" "refusing to launch it unlinked" "unrecorded: the refusal says why"
  assert_absent "$FAKEBIN/.links-at-launch" "unrecorded: nothing was launched"
  pass "a review is linked to its one build, pull request, full head and round before its worker is launched, with or without a Spec line; a failed launch is marked, and one review.started and one review.findings follow through a retry and a relaunch"
}

test_review_that_cannot_be_linked_holds_only_its_builds() {
  local out pr_url=https://github.com/acme/sample/pull/31
  # Two ship tasks on the pull request's branch: ambiguous.
  review_link_case link-ambiguous build-1 build-2
  fm_write_meta "$HOME_DIR/state/other.meta" kind=ship "project=$TMP_ROOT/link-ambiguous/builder-project" branch=fm/other harness=codex
  write_brief "$TASK" "Review of: $pr_url"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) || fail "the review still starts: $out"
  assert_contains "$out" 'is not linked to one build (ambiguous' "the spawn says so"
  assert_equals '["ambiguous",["build-1","build-2"],null]' "$(review_links 'select(.event == null) | [.link, .candidates, .builder]')" "the link line"
  assert_equals '["ambiguous",null,null]' "$(ledger_rows 'select(.event == "review.started") | [.link, .of, .round]')" "review.started"
  assert_grep "review-link $TASK@" "$HOME_DIR/state/.wake-queue" "firstmate is woken"
  assert_grep 'board-tell reviewlink-' "$HOME_DIR/state/.wake-queue" "a home with no board gets the architect's note as a wake"
  assert_equals '["told","architect-sample",0]' "$(review_links 'select(.event == "told") | [.event, .to, .sent]')" "the note is recorded"
  { grep -qx 'required=1' "$HOME_DIR/state/build-1.fix-check" && grep -qx 'state=error' "$HOME_DIR/state/build-1.fix-check"; } \
    || fail "build-1 is not held the way the version before reads"
  grep -q '^proof_hold=review .* not linked: ambiguous' "$HOME_DIR/state/build-2.fix-check" || fail "build-2 is not held"
  assert_absent "$HOME_DIR/state/other.fix-check" "an unrelated build is not held"
  # A review of a build that has recorded no pull request yet is missing, and
  # its architect is told through the home's board command, once.
  review_link_case link-missing build-1
  printf 'board=%s\n' "$FAKEBIN/board" > "$HOME_DIR/config/builder-skills"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/board.log"\n' "$TMP_ROOT/link-missing" > "$FAKEBIN/board"
  chmod +x "$FAKEBIN/board"
  write_brief "$TASK" "Review of: build-1"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --model claude-opus-5-5 2>&1) || fail "the review still starts: $out"
  assert_equals '["missing","build-1 has recorded no pull request yet"]' "$(review_links 'select(.event == null) | [.link, .why]')" "a build with no pull request"
  assert_equals 1 "$(grep -c . "$TMP_ROOT/link-missing/board.log")" "one note to the architect"
  assert_contains "$(cat "$TMP_ROOT/link-missing/board.log")" "tell --to architect-sample The review $TASK@s" "the note goes to the spec's architect"
  assert_contains "$(cat "$TMP_ROOT/link-missing/board.log")" "could not be linked to the build it judges (missing: build-1 has recorded no pull request yet)" "naming why"
  assert_contains "$(cat "$TMP_ROOT/link-missing/board.log")" " --id reviewlink-$TASK-s" "under the review's own note id"
  assert_equals '["told","link","architect-sample",1]' "$(review_links 'select(.event == "told") | [.event, .about, .to, .sent]')" "the delivery is recorded"
  assert_no_grep 'board-tell reviewlink-' "$HOME_DIR/state/.wake-queue" "a delivered note needs no wake to send it"
  assert_grep "review-link $TASK@" "$HOME_DIR/state/.wake-queue" "firstmate is woken too"
  out=$(in_home env FM_FAKE_PANE_COMMAND=zsh "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude --model claude-opus-5-5 2>&1) \
    || fail "relaunch failed: $out"
  assert_equals 1 "$(grep -c . "$TMP_ROOT/link-missing/board.log")" "a relaunch tells the architect nothing again"
  # A reviewer on the build's own model is not independent.
  review_link_case link-same-model build-1
  write_brief "$TASK" "Review of: build-1"
  printf 'pr=%s\n' "$pr_url" >> "$HOME_DIR/state/build-1.meta"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --scout --harness codex --model gpt-6.2 2>&1) || fail "the review still starts: $out"
  assert_equals '["not-independent","build-1"]' "$(review_links 'select(.event == null) | [.link, .builder]')" "a same-model reviewer"
  grep -q '^proof_hold=' "$HOME_DIR/state/build-1.fix-check" || fail "the reviewed build is not held"
  pass "a review that cannot be proven still starts, wakes firstmate, tells the architect once, and holds only the builds it names"
}

test_spawn_reads_and_requires_a_spec() {
  local out rc
  make_case on-spec-line on
  write_brief "$TASK" 'Build it.' '- **Spec:** https://github.com/acme/sample/issues/15'
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off --spec acme/other#2 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "a --spec that disagrees with the brief's Spec: line was accepted: $out"
  assert_contains "$out" "disagrees with the brief's Spec: line, which names acme/sample#15" "the disagreement refusal"
  assert_absent "$HOME_DIR/state/$TASK.meta" "a refused spawn published a task record"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) \
    || fail "spawn with a Spec: line failed: $out"
  assert_equals 'spec=acme/sample#15' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta")" "the spec read from the brief"

  make_case on-spec-bad on
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off --spec sample-15 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "a malformed --spec was accepted: $out"
  assert_contains "$out" "--spec must be <owner>/<repo>#<n>, a GitHub issue URL, or none" "the malformed --spec refusal"

  # A spec build must name its spec, or say it has none.
  make_case on-spec-build on
  {
    cat "$HOME_DIR/data/$TASK/brief.md"
    printf '\n# Spec build\nThis is a spec build: keep its notes and sessions as this section says.\n'
  } > "$HOME_DIR/data/$TASK/brief.tmp"
  mv "$HOME_DIR/data/$TASK/brief.tmp" "$HOME_DIR/data/$TASK/brief.md"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "a spec build with no spec was launched: $out"
  assert_contains "$out" "is a spec build and names no spec; pass --spec" "the spec build refusal"
  assert_absent "$HOME_DIR/state/$TASK.meta" "a refused spec build published a task record"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off --spec none 2>&1) \
    || fail "a spec build with --spec none failed: $out"
  assert_equals '' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta" || true)" "--spec none records no spec"
  assert_equals '["task.dispatched",null]' "$(ledger_rows '[.event, .spec]')" "a task with no spec has a null spec"
  pass "a spawn takes its spec from --spec or the brief's Spec: line, refuses the two disagreeing, and refuses a spec build that names none"
}

test_flag_off_spawn_still_records_the_spec() {
  local out leftovers
  make_case off-spec off
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off --spec acme/sample#7 2>&1) \
    || fail "spawn failed: $out"
  assert_equals 'spec=acme/sample#7' "$(grep '^spec=' "$HOME_DIR/state/$TASK.meta")" "the task record's spec with the ledger off"
  leftovers=$(cd "$HOME_DIR/state" && find . -name '*fleet-ledger*')
  assert_equals "" "$leftovers" "ledger files with the flag absent"
  pass "flag off: the task record still names its spec, and no ledger file is written"
}

test_flag_on_records_the_task_lifecycle
test_flag_on_records_a_pr_merge_once
test_flag_on_records_a_pr_registration
test_worker_status_line_is_recorded_when_written
test_worker_status_line_is_recorded_under_a_state_override
test_worker_status_line_is_recorded_under_a_relative_config_override
test_worker_status_command_fails_when_the_append_fails
test_worker_status_line_lands_when_the_ledger_fails
test_worker_status_line_with_the_flag_absent
test_flag_off_writes_nothing
test_tagged_worker_status_lines_open_and_close_waits
test_cleanup_closes_waits_left_open
test_script_wait_takes_its_time
test_bridge_ask_wait_key
test_review_worker_takes_the_spec_of_what_it_reviews
test_review_worker_reads_the_spec_a_pull_request_closes
test_review_is_linked_to_its_build_before_it_starts
test_review_that_cannot_be_linked_holds_only_its_builds
test_spawn_reads_and_requires_a_spec
test_flag_off_spawn_still_records_the_spec
test_launch_records_the_spec_model_and_why
test_relaunch_records_a_step_up_reason_and_a_failed_one_nothing
