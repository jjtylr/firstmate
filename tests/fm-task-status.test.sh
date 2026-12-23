#!/usr/bin/env bash
# tests/fm-task-status.test.sh - a ship or scout worker's short status command
# (bin/fm-task-status.sh), driven in a temporary home with a synthetic task
# record: what it writes, what it refuses (nothing written), its decision
# rules, recovery when a notification fails after the append, that its line
# reads exactly like the line the older recipe writes, and that the command a
# generated ship or scout brief renders works as written.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-task-status)
CMD="$ROOT/bin/fm-task-status.sh"
GEN=s1790000000.111.222

# make_home <name> <task> [kind] -> echoes the home; a task record with one launch.
make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  fm_write_meta "$home/state/$2.meta" "kind=${3:-ship}" "spawn_gen=$GEN"
  printf '%s\n' "$home"
}

# as_worker <home> <task> <launch> <verb> [args...]: run the command as that
# task's launch would, with only the environment a spawn gives a worker.
as_worker() {
  local home=$1 task=$2 launch=$3
  shift 3
  env -u FM_CLASSIFY_PAUSED_VERB -u FM_CLASSIFY_RESOLVE_VERB \
    FM_TASK_ID="$task" FM_TASK_LAUNCH="$launch" FM_HOME="$home" \
    "$CMD" "$home/state/$task.status" "$home/config" "$@"
}

line_count() {  # <file>
  if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else printf 0; fi
}

open_keys() {  # <status-file> <kind>
  bash -c '. "$1"; status_open_decisions "$2" "$3" | cut -f1 | tr "\n" " "' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$1" "$2"
}

test_writes_one_stamped_line() {
  local home f out rc before after epoch
  home=$(make_home write t1)
  f="$home/state/t1.status"
  before=$(date +%s)
  out=$(as_worker "$home" t1 "$GEN" working -- "setup done" 2>&1); rc=$?
  after=$(date +%s)
  expect_code 0 "$rc" "a valid working status should be recorded (output: $out)"
  [ "$(line_count "$f")" = 1 ] || fail "a valid status must append exactly one line"
  epoch=$(bash -c '. "$1"; status_line_at_epoch "$(cat "$2")"' _ "$ROOT/bin/fm-classify-lib.sh" "$f")
  [ "$epoch" -ge "$before" ] && [ "$epoch" -le "$after" ] \
    || fail "the command must stamp the time itself (got '$epoch')"
  grep -qx "working \[at=$epoch\]: setup done" "$f" || fail "unexpected line: $(cat "$f")"

  as_worker "$home" t1 "$GEN" paused --on job --wait job --until 2030-01-02T03:04Z "tests running" >/dev/null \
    || fail "a paused line with its tags should be recorded"
  tail -n 1 "$f" | grep -Eq '^paused \[on=job\] \[wait=job\] \[at=[0-9]+\]: tests running until 2030-01-02T03:04Z$' \
    || fail "paused line not in the recipe's shape: $(tail -n 1 "$f")"
  bash -c '. "$1"; status_is_job_wait "$2" && [ "$(status_line_on "$2")" = job ] && status_paused_until "$2" >/dev/null' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$(tail -n 1 "$f")" \
    || fail "the classify lib must read the wait, on tag, and until time back"
  pass "fm-task-status.sh: writes one line, stamped by firstmate, in the recipe's shape"
}

test_refuses_another_task_or_stale_launch() {
  local home f out rc
  home=$(make_home bind t1)
  make_home bind t2 >/dev/null
  f="$home/state/t1.status"

  out=$(env FM_TASK_ID=t2 FM_TASK_LAUNCH="$GEN" "$CMD" "$f" "$home/config" working -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "another task's launch must be refused"
  assert_contains "$out" "not 't1'" "refusal should name the task mismatch"

  out=$(env -u FM_TASK_ID FM_TASK_LAUNCH="$GEN" "$CMD" "$f" "$home/config" working -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "a shell outside any launch must be refused"

  out=$(as_worker "$home" t1 s1780000000.1.1 working -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "an earlier launch of the same task must be refused"
  assert_contains "$out" "earlier launch" "refusal should say the launch is stale"

  out=$(env -u FM_TASK_LAUNCH FM_TASK_ID=t1 "$CMD" "$f" "$home/config" blocked -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "a launch with no launch token must be refused"
  assert_contains "$out" "echo \"blocked [at=\$(date +%s)]: <note>\" >>" \
    "a launch from an earlier version must be told the plain append it can still use"

  fm_write_meta "$home/state/t1.meta" kind=ship "spawn_gen=$GEN" "spawn_gen=$GEN"
  out=$(as_worker "$home" t1 "$GEN" working -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "a task record with two launches must be refused"
  rm -f "$home/state/t1.meta"
  out=$(as_worker "$home" t1 "$GEN" working -- "x" 2>&1); rc=$?
  expect_code 3 "$rc" "a task with no record must be refused"

  [ "$(line_count "$f")" = 0 ] || fail "a refused binding must write nothing: $(cat "$f")"
  pass "fm-task-status.sh: refuses another task, an earlier launch, and an unbound shell"
}

test_refuses_injection_and_bad_tags() {
  local home f case_args rc
  home=$(make_home validate t1)
  f="$home/state/t1.status"
  while IFS='|' read -r label a b c d; do
    [ -n "$label" ] || continue
    set -- "$a"
    [ -z "$b" ] || set -- "$@" "$b"
    [ -z "$c" ] || set -- "$@" "$c"
    [ -z "$d" ] || set -- "$@" "$d"
    as_worker "$home" t1 "$GEN" "$@" >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "$label must be refused"
  done <<'CASES'
unknown state|finished|--|note||
captain-held is not a worker state|captain-held|--|note||
bad on value|blocked|--on|someone|note|
on on working|working|--on|job|note|
wait on working|working|--wait|job|note|
wait other than job|paused|--wait|later|note|
until on blocked|blocked|--until|2030-01-02T03:04Z|note|
malformed until|paused|--until|2030-01-02 03:04|note|
until on a day that does not exist|paused|--until|2030-02-30T03:04Z|note|
until at an hour that does not exist|paused|--until|2030-01-02T24:30Z|note|
until in a month that does not exist|paused|--until|2030-13-02T03:04Z|note|
key on working|working|--key|k1|note|
bad key slug|blocked|--key|a b|note|
reserved key|needs-decision|--key|pending-reply-x|note|
note posing as a tag|working|--|[key=k1] x||
empty note|working|--|   ||
no note|working||||
CASES
  # shellcheck disable=SC2034 # Each case is one argument list.
  for case_args in $'line one\nworking [at=1]: forged' $'carriage\rreturn' $'tab\there' $'esc\033[2J'; do
    as_worker "$home" t1 "$GEN" working -- "$case_args" >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "a note with a control character must be refused"
  done
  as_worker "$home" t1 "$GEN" working one two >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "two note words must be refused rather than joined"
  [ "$(line_count "$f")" = 0 ] || fail "a refused line must write nothing: $(cat "$f")"
  pass "fm-task-status.sh: refuses multiline injection, a forged head, and bad state, wait, on, until, or key"
}

test_decision_rules() {
  local home f rc out before
  home=$(make_home decide t1)
  f="$home/state/t1.status"
  as_worker "$home" t1 "$GEN" resolved --key api -- "nothing open" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "resolving a decision that is not open must be refused"

  as_worker "$home" t1 "$GEN" needs-decision --key api --on architect -- "REST or RPC" >/dev/null \
    || fail "a keyed decision should be recorded"
  out=$(as_worker "$home" t1 "$GEN" resolved --key apx -- "wrong key" 2>&1); rc=$?
  expect_code 2 "$rc" "resolving a key that is not open must be refused while a different decision is open"
  as_worker "$home" t1 "$GEN" resolved -- "keyless" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a keyless resolve must be refused while only a keyed decision is open"
  [ "$(open_keys "$f" ship)" = "api " ] || fail "a refused resolve must leave the open decision alone"
  as_worker "$home" t1 "$GEN" blocked -- "need a login" >/dev/null || fail "a keyless blocker should be recorded"
  [ "$(open_keys "$f" ship)" = "api default " ] || fail "both decisions should be open, got: $(open_keys "$f" ship)"

  out=$(as_worker "$home" t1 "$GEN" 'done' -- "PR https://example.invalid/pr/1" 2>&1); rc=$?
  expect_code 2 "$rc" "done must be refused while the task's own decisions are open"
  assert_contains "$out" "api, default" "the refusal should name each open decision"
  as_worker "$home" t1 "$GEN" failed -- "gave up" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "failed must be refused while the task's own decisions are open"
  [ "$(open_keys "$f" ship)" = "api default " ] || fail "a refused completion must leave every decision open"

  as_worker "$home" t1 "$GEN" resolved --key api -- "use REST" >/dev/null || fail "resolving an open key should pass"
  [ "$(open_keys "$f" ship)" = "default " ] || fail "resolving one key must close only that key"
  as_worker "$home" t1 "$GEN" resolved -- "login arrived" >/dev/null || fail "resolving the open keyless blocker should pass"

  # A decision a supervisor raised about the task is not the worker's to close.
  printf 'needs-decision [key=pending-reply-r1] [at=1790000001]: pending-reply-missed: reply overdue\n' >> "$f"
  [ "$(open_keys "$f" ship)" = "pending-reply-r1 " ] || fail "the reserved supervisor decision should be open"
  before=$(line_count "$f")
  as_worker "$home" t1 "$GEN" 'done' -- "PR https://example.invalid/pr/1" >/dev/null \
    || fail "a supervisor-raised decision must not block the worker's completion"
  assert_completion_appended "$f" "$before" 'done' "PR https://example.invalid/pr/1"
  [ "$(open_keys "$f" ship)" = "pending-reply-r1 " ] \
    || fail "a completion must leave the supervisor-raised decision open, got: $(open_keys "$f" ship)"

  # The same for failed, in a task whose only open decision is a supervisor's.
  home=$(make_home decide-failed t1)
  f="$home/state/t1.status"
  printf 'needs-decision [key=pending-reply-r2] [at=1790000001]: pending-reply-missed: reply overdue\n' >> "$f"
  before=$(line_count "$f")
  as_worker "$home" t1 "$GEN" failed -- "gave up after two tries" >/dev/null \
    || fail "a supervisor-raised decision must not block the worker's failed line"
  assert_completion_appended "$f" "$before" failed "gave up after two tries"
  [ "$(open_keys "$f" ship)" = "pending-reply-r2 " ] \
    || fail "a failed line must leave the supervisor-raised decision open, got: $(open_keys "$f" ship)"
  pass "fm-task-status.sh: resolves only an open key, and a completion never closes the task's own open decision"
}

# assert_completion_appended <status-file> <lines-before> <verb> <note>: the
# command appended exactly one completion line, and the classifier reads it as
# the task's latest event with that terminal verb.
assert_completion_appended() {
  local f=$1 before=$2 verb=$3 note=$4 last latest
  [ "$(line_count "$f")" = $((before + 1)) ] || fail "a successful $verb must append exactly one line: $(cat "$f")"
  last=$(tail -n 1 "$f")
  printf '%s\n' "$last" | grep -Eq "^$verb \\[closes=own\\] \\[at=[0-9]+\\]: $note\$" \
    || fail "the $verb line is not the completion the command writes: $last"
  latest=$(bash -c '. "$1"; l=$(last_status_line "$2"); printf "%s " "$(status_line_verb "$l")"; status_is_terminal_verb "$l" && printf terminal' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$f")
  [ "$latest" = "$verb terminal" ] || fail "the classifier must read the $verb line as the latest, terminal event (got '$latest')"
}

test_notification_failure_recovers_once() {
  local home f out rc stub records
  command -v jq >/dev/null 2>&1 || fail "test needs jq"
  home=$(make_home notify t1)
  f="$home/state/t1.status"
  touch "$home/config/fleet-ledger" "$home/config/watch-fast-wake"
  stub="$TMP_ROOT/failing-notifier"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$stub"
  chmod +x "$stub"
  out=$(FM_TASK_STATUS_LEDGER="$stub" FM_TASK_STATUS_DOORBELL="$stub" \
    as_worker "$home" t1 "$GEN" working -- "fix implemented" 2>&1); rc=$?
  expect_code 0 "$rc" "a failed notification after the append must still report success"
  assert_contains "$out" "do not report it again" "the worker must be told not to repeat the line"
  [ "$(line_count "$f")" = 1 ] || fail "a failed notification must not append twice"
  [ ! -e "$home/state/fleet-ledger.jsonl" ] || fail "the failing ledger stub should have written nothing"

  # The watcher's ordinary capture picks the line up, exactly once.
  FM_HOME="$home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' "$ROOT/bin/fm-fleet-ledger.sh" capture >/dev/null 2>&1 \
    || fail "the backstop capture failed"
  FM_HOME="$home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' "$ROOT/bin/fm-fleet-ledger.sh" capture >/dev/null 2>&1 \
    || fail "the second backstop capture failed"
  records=$(jq -c 'select(.event == "task.status" and .task == "t1")' "$home/state/fleet-ledger.jsonl" | wc -l | tr -d ' ')
  [ "$records" = 1 ] || fail "the capture must record the line exactly once, got $records"

  # With working notifications, the command records it at once and capture adds nothing.
  as_worker "$home" t1 "$GEN" blocked -- "need a login" >/dev/null || fail "second status failed"
  records=$(jq -c 'select(.event == "task.status" and .task == "t1")' "$home/state/fleet-ledger.jsonl" | wc -l | tr -d ' ')
  [ "$records" = 2 ] || fail "the command's own ledger call should record its line, got $records"
  FM_HOME="$home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' "$ROOT/bin/fm-fleet-ledger.sh" capture >/dev/null 2>&1 || true
  records=$(jq -c 'select(.event == "task.status" and .task == "t1")' "$home/state/fleet-ledger.jsonl" | wc -l | tr -d ' ')
  [ "$records" = 2 ] || fail "a later capture must not record a line twice, got $records"
  pass "fm-task-status.sh: a notification failure after the append is recovered once by the watcher's capture"
}

# The existing watcher, not the ledger helper alone, recovers a line whose
# notifications - the ledger and the fast-wake doorbell both - failed after the
# append: one wake and one ledger record, and a later watcher round neither
# wakes again nor records it twice.
test_watcher_recovers_failed_notification_once() {
  local dir state cfg out stub pid records calls
  command -v jq >/dev/null 2>&1 || fail "test needs jq"
  dir=$(make_case watch-recover)
  state="$dir/state" cfg="$dir/config" out="$dir/watch.out"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/fleet-ledger"
  : > "$cfg/watch-fast-wake"
  printf 'idle prompt\n' > "$dir/pane.txt"
  fm_write_meta "$state/t1.meta" window=test:fm-t1 kind=ship harness=pi backend=tmux "spawn_gen=$GEN"
  printf 'working [at=1700000000]: started\n' > "$state/t1.status"
  prime_status_seen "$state" "$state/t1.status"
  stub="$dir/failing-notifier"
  # shellcheck disable=SC2016 # The stub's $1 is expanded when the stub runs, not here.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> "%s"\nexit 1\n' "$dir/notify-calls" > "$stub"
  chmod +x "$stub"
  FM_TASK_STATUS_LEDGER="$stub" FM_TASK_STATUS_DOORBELL="$stub" \
    as_worker "$dir" t1 "$GEN" blocked -- "need a login" >/dev/null 2>&1 || fail "the append should succeed"
  [ "$(line_count "$state/t1.status")" = 2 ] || fail "the command must append exactly once"
  # Both notifications ran and failed: the ledger (first argument "appended")
  # and the doorbell (first argument the state directory).
  calls=$(tr '\n' ' ' < "$dir/notify-calls")
  [ "$calls" = "appended $state " ] || fail "both the ledger and the doorbell should have been tried and failed, got: $calls"

  watch_bg "$state" "$dir/fakebin" "$out" env FM_HOME="$dir" FM_CONFIG_OVERRIDE="$cfg" \
    FM_FAKE_TMUX_WINDOW=test:fm-t1 FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the watcher did not surface the line whose notification failed"; }
  assert_contains "$(cat "$out")" "t1.status" "the watcher's wake must name the task's status"
  records=$(jq -c 'select(.event == "task.status" and .task == "t1")' "$state/fleet-ledger.jsonl" 2>/dev/null | wc -l | tr -d ' ')
  [ "$records" = 2 ] || fail "the watcher's capture must record each line once, got $records"
  ack_stopped_cycle "$state" >/dev/null 2>&1 || fail "acknowledging the recovered wake failed"

  : > "$out"
  watch_bg "$state" "$dir/fakebin" "$out" env FM_HOME="$dir" FM_CONFIG_OVERRIDE="$cfg" \
    FM_FAKE_TMUX_WINDOW=test:fm-t1 FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "a later watcher round woke again on the recovered line: $(cat "$out")"
  reap "$pid"
  records=$(jq -c 'select(.event == "task.status" and .task == "t1")' "$state/fleet-ledger.jsonl" | wc -l | tr -d ' ')
  [ "$records" = 2 ] || fail "a later watcher round must not record the line twice, got $records"
  pass "fm-task-status.sh: after a failed ledger and doorbell the existing watcher wakes once and records the line once"
}

# A brief generated by the version before this command still works unchanged:
# its rendered append recipe, run as written, writes a line that the current
# classifier and the status command's own decision rules read.
test_old_brief_recipe_still_works() {
  local home old_root id brief recipe recipe_run line f base
  old_root="$TMP_ROOT/old-root"
  mkdir -p "$old_root"
  base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null) || fail "no previous version (origin/main) to compare with"
  git -C "$ROOT" archive "$base" bin | tar -x -C "$old_root" || fail "could not unpack the previous version"
  [ ! -e "$old_root/bin/fm-task-status.sh" ] || fail "the previous version unexpectedly has the status command"
  home=$(make_home old-brief placeholder)
  id='old-ship'
  env -u FM_ROOT_OVERRIDE FM_HOME="$home" "$old_root/bin/fm-brief.sh" "$id" demo --mode direct-PR >/dev/null 2>&1 \
    || fail "the previous version's ship scaffold failed"
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
  recipe=$(sed -n 's/^   `\(echo .*\)`$/\1/p' "$brief")
  [ -n "$recipe" ] || fail "the previous version's brief carries no append recipe"
  fm_write_meta "$home/state/$id.meta" kind=ship "spawn_gen=$GEN"
  f="$home/state/$id.status"
  for line in "needs-decision [key=api] [at=$(date +%s)]: REST or RPC" "working [at=$(date +%s)]: carried on"; do
    recipe_run=${recipe//\{state\} \[at=<epoch>\]: \{one short line\}/$line}
    bash -c "$recipe_run" || fail "the previous version's recipe failed to run"
  done
  [ "$(line_count "$f")" = 2 ] || fail "the old recipe must append one line per run: $(cat "$f")"
  [ "$(open_keys "$f" ship)" = "api " ] || fail "the old recipe's decision must read as open"
  as_worker "$home" "$id" "$GEN" 'done' -- "finished" >/dev/null 2>&1 && fail "the command must see the old recipe's open decision"
  as_worker "$home" "$id" "$GEN" resolved --key api -- "use REST" >/dev/null || fail "the old recipe's key must be resolvable"
  pass "fm-task-status.sh: a brief from the previous version still writes lines with its own recipe, read the same"
}

# The new line and the line the older recipe writes for the same status read
# identically: verb, key, note, wait tag, and the resulting open decisions.
test_reads_like_the_recipe_line() {
  local home f old new verb_old verb_new
  home=$(make_home compat t1)
  f="$home/state/t1.status"
  as_worker "$home" t1 "$GEN" needs-decision --key api --on architect -- "REST or RPC" >/dev/null || fail "write failed"
  new=$(tail -n 1 "$f")
  old="needs-decision [key=api] [on=architect] [at=$(date +%s)]: REST or RPC"
  for verb_old in "$old" "$new"; do
    verb_new=$(bash -c '. "$1"; status_line_verb "$2"; printf "|"; _fm_decision_key "$2"; printf "|"; status_line_note "$2"; printf "|"; status_line_on "$2"' _ \
      "$ROOT/bin/fm-classify-lib.sh" "$verb_old")
    [ "$verb_new" = "needs-decision|api|REST or RPC|architect" ] \
      || fail "line did not read as the recipe line does: $verb_old -> $verb_new"
  done
  printf '%s\n' "$old" > "$TMP_ROOT/old.status"
  [ "$(open_keys "$TMP_ROOT/old.status" ship)" = "$(open_keys "$f" ship)" ] \
    || fail "the new and recipe lines must leave the same open decisions"
  pass "fm-task-status.sh: its line reads exactly as the older recipe's line does"
}

# The command a generated ship or scout brief renders, run exactly as written
# with the environment a spawn gives the worker.
test_rendered_brief_command_works() {
  local home kind id brief cmd rc
  home=$(make_home briefs placeholder)
  for kind in ship scout; do
    id="brief-$kind"
    if [ "$kind" = ship ]; then
      env -u FM_ROOT_OVERRIDE FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" demo --mode direct-PR >/dev/null 2>&1 || fail "ship scaffold failed"
    else
      env -u FM_ROOT_OVERRIDE FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting "$ROOT/bin/fm-brief.sh" "$id" --scout >/dev/null 2>&1 \
        || fail "scout scaffold failed"
    fi
    brief="$home/data/$id/brief.md"
    # shellcheck disable=SC2016 # The backticks are literal brief text.
    assert_no_grep 'Substitute `<epoch>`' "$brief" "the $kind brief still asks the worker to type the time"
    assert_no_grep "status' &&" "$brief" "the $kind brief still carries the old append recipe"
    assert_no_grep "$id.status'\$" "$brief" "the $kind brief still appends to the status file itself"
    assert_no_grep 'fm-fleet-ledger.sh' "$brief" "the $kind brief still runs the ledger capture itself"
    assert_no_grep 'fm-watch-doorbell.sh' "$brief" "the $kind brief still rings the doorbell itself"
    assert_no_grep '^ *`echo ' "$brief" "the $kind brief still gives an echo recipe"
    # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
    cmd=$(sed -n 's/^   `\(.*fm-task-status\.sh.*\)`$/\1/p' "$brief")
    [ -n "$cmd" ] || fail "the $kind brief carries no status command"
    fm_write_meta "$home/state/$id.meta" "kind=$kind" "spawn_gen=$GEN"
    cmd=${cmd//\{state\}/working}
    cmd=${cmd//\{one short line\}/rendered command ran}
    env -u FM_CLASSIFY_PAUSED_VERB FM_TASK_ID="$id" FM_TASK_LAUNCH="$GEN" bash -c "$cmd" >/dev/null \
      || fail "the $kind brief's rendered command failed"
    grep -Eq '^working \[at=[0-9]+\]: rendered command ran$' "$home/state/$id.status" \
      || fail "the $kind brief's command wrote the wrong line"
    if [ "$kind" = scout ]; then
      cmd=${cmd/ working / awaiting }
      env -u FM_CLASSIFY_PAUSED_VERB FM_TASK_ID="$id" FM_TASK_LAUNCH="$GEN" bash -c "$cmd" >/dev/null \
        || fail "the configured pause verb must reach the worker through the rendered command"
    fi
    env FM_TASK_ID="$id" FM_TASK_LAUNCH=s1.1.1 bash -c "$cmd" >/dev/null 2>&1; rc=$?
    expect_code 3 "$rc" "the $kind brief's command must refuse a stale launch"
  done
  pass "fm-task-status.sh: the command ship and scout briefs render works as written and refuses a stale launch"
}

# A worker launched with this version's brief keeps reporting after its home
# goes back to the version before (bin/fm-version.sh back): the rendered
# command is gone, and the brief's one-line fallback writes a line that
# version reads.
test_new_brief_after_going_back() {
  local root home id brief cmd fallback rc base f
  root="$TMP_ROOT/rollback-root"
  mkdir -p "$root"
  cp -R "$ROOT/bin" "$root/bin" || fail "could not copy this version"
  home=$(make_home rollback placeholder)
  id='new-ship'
  env -u FM_ROOT_OVERRIDE FM_HOME="$home" "$root/bin/fm-brief.sh" "$id" demo --mode direct-PR >/dev/null 2>&1 \
    || fail "this version's ship scaffold failed"
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
  cmd=$(sed -n 's/^   `\(.*fm-task-status\.sh.*\)`$/\1/p' "$brief")
  # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
  fallback=$(sed -n 's/^   Only if the command itself is missing.*: `\(echo .*\)`, tags before.*$/\1/p' "$brief")
  [ -n "$cmd" ] && [ -n "$fallback" ] || fail "the brief must carry the command and its fallback"
  # Go back: the code root now holds the version before.
  base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null) || fail "no previous version (origin/main) to compare with"
  rm -rf "${root:?}/bin" || fail "could not remove this version"
  git -C "$ROOT" archive "$base" bin | tar -x -C "$root" || fail "could not unpack the previous version"
  fm_write_meta "$home/state/$id.meta" kind=ship "spawn_gen=$GEN"
  f="$home/state/$id.status"
  cmd=${cmd//\{state\}/needs-decision --key api}
  cmd=${cmd//\{one short line\}/REST or RPC}
  rc=0
  env FM_TASK_ID="$id" FM_TASK_LAUNCH="$GEN" bash -c "$cmd" >/dev/null 2>&1 || rc=$?
  expect_code 127 "$rc" "after going back the brief's command must be missing"
  fallback=${fallback//\{state\}/needs-decision [key=api]}
  fallback=${fallback//\{one short line\}/REST or RPC}
  bash -c "$fallback" || fail "the brief's fallback failed to run"
  grep -Eq '^needs-decision \[key=api\] \[at=[0-9]+\]: REST or RPC$' "$f" || fail "the fallback wrote the wrong line: $(cat "$f")"
  [ "$(bash -c '. "$1"; status_open_decisions "$2" ship | cut -f1' _ "$root/bin/fm-classify-lib.sh" "$f")" = api ] \
    || fail "the version before must read the fallback's decision as open"
  pass "fm-task-status.sh: a worker on this version's brief still reports after its home goes back, read by the version before"
}

# An ordinary wait clears the way the brief says: a working line, accepted with
# nothing to resolve, and an open keyless blocker is left to its own answer.
test_a_cleared_wait_records_working() {
  local home f
  home=$(make_home wait-clears t1)
  f="$home/state/t1.status"
  as_worker "$home" t1 "$GEN" blocked -- "need a login" >/dev/null || fail "blocked failed"
  as_worker "$home" t1 "$GEN" paused --on job --wait job -- "tests running" >/dev/null || fail "paused failed"
  as_worker "$home" t1 "$GEN" working -- "tests finished; carrying on" >/dev/null \
    || fail "the brief's line for a cleared wait was refused"
  [ "$(open_keys "$f" ship)" = "default " ] || fail "clearing a wait must leave the open blocker alone: $(open_keys "$f" ship)"
  pass "fm-task-status.sh: a cleared wait is recorded as working and leaves an open blocker to its own answer"
}

# The launch and decision checks hold through the append: a relaunch that
# replaces the launch while a write is in flight waits for it under the task
# record's lock, and a decision another writer opens while the checks run is
# seen before the completion is written.
test_checks_hold_through_the_append() {
  local home f pid rc
  home=$(make_home atomic t1)
  f="$home/state/t1.status"
  FM_TASK_STATUS_TEST_DELAY_BEFORE_APPEND=2 as_worker "$home" t1 "$GEN" working -- "in flight" >/dev/null &
  pid=$!
  sleep 1
  # A relaunch publishes its new launch token under the task record's lock.
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    lock=$(fm_meta_lock_path "$2/t1.meta") && fm_lock_acquire_wait "$lock" || exit 1
    grep -q "in flight" "$2/t1.status" && printf seen > "$2/relaunch-saw-line"
    printf "kind=ship\nspawn_gen=s1790000001.1.2\n" > "$2/t1.meta"
    fm_lock_release "$lock"
  ' relaunch "$ROOT" "$home/state" || fail "the relaunch fixture failed"
  wait "$pid" || fail "the write in flight failed"
  [ -e "$home/state/relaunch-saw-line" ] || fail "the relaunch replaced the launch before the write in flight landed"
  rc=0
  as_worker "$home" t1 "$GEN" working -- "after the relaunch" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "the replaced launch must be refused once the relaunch published"
  [ "$(line_count "$f")" = 1 ] || fail "expected exactly the in-flight line: $(cat "$f")"

  home=$(make_home atomic-decision t2)
  f="$home/state/t2.status"
  rc=0
  FM_TASK_STATUS_TEST_DELAY_BEFORE_APPEND=2 as_worker "$home" t2 "$GEN" 'done' -- "finished" >/dev/null 2>&1 &
  pid=$!
  sleep 1
  printf 'needs-decision [key=late] [at=%s]: a question raised meanwhile\n' "$(date +%s)" >> "$f"
  wait "$pid" || rc=$?
  expect_code 2 "$rc" "a completion must be refused when a decision opened while it was checked"
  ! grep -q '^done' "$f" || fail "the completion was written over a decision opened meanwhile"
  [ "$(open_keys "$f" ship)" = "late " ] || fail "the decision opened meanwhile must stay open"
  pass "fm-task-status.sh: a relaunch waits for a write in flight, and a decision opened during the checks is seen"
}

fm_test_run \
  test_checks_hold_through_the_append \
  test_a_cleared_wait_records_working \
  test_new_brief_after_going_back \
  test_writes_one_stamped_line \
  test_refuses_another_task_or_stale_launch \
  test_refuses_injection_and_bad_tags \
  test_decision_rules \
  test_notification_failure_recovers_once \
  test_watcher_recovers_failed_notification_once \
  test_old_brief_recipe_still_works \
  test_reads_like_the_recipe_line \
  test_rendered_brief_command_works
