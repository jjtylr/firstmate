#!/usr/bin/env bash
# Behavior tests for session-by-session builds (bin/fm-session-runner-lib.sh,
# bin/fm-session-runner.sh, bin/fm-brief.sh --spec-build and
# --session-by-session, docs/configuration.md "Session-by-session builds").
# Each case drives a real git branch whose PROGRESS.md history is recorded
# commit by commit, real busy records, status files, and Claude and Pi session
# records read by bin/fm-context-size.sh; only the backend pane primitives, the
# relaunch (a stand-in that records its call and the spec copy it was handed
# and mints a new spawn generation, rewriting the model as bin/fm-control.sh
# relaunch does), the quick check's headless worker (a stand-in `pi` on PATH),
# the spec read (a stand-in for `gh api`), and the issue tracker (a stand-in
# gh-axi) are stubs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-session-runner)
HOME_DIR="$TMP_ROOT/home"
CONFIG="$HOME_DIR/config"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
ACCOUNT="$TMP_ROOT/claude"
WORKTREE="$TMP_ROOT/wt"
TRANSCRIPT_DIR="$ACCOUNT/projects/$(printf '%s' "$WORKTREE" | sed 's/[^A-Za-z0-9]/-/g')"
CALLS="$TMP_ROOT/relaunch-calls"
CONTROL="$TMP_ROOT/fm-control-standin.sh"
export FM_HOME=$HOME_DIR
mkdir -p "$CONFIG" "$STATE" "$DATA" "$TRANSCRIPT_DIR"

# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-session-runner-lib.sh
. "$ROOT/bin/fm-session-runner-lib.sh"

fm_backend_target_exists() { return 0; }
fm_backend_busy_state() { printf idle; }
fm_backend_composer_state() { printf empty; }

# The relaunch stand-in: records its arguments, mints a new spawn_gen, and
# records a new harness, model and effort as the real relaunch does.
cat > "$CONTROL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CALLS"
printf '%s\n' "${FM_SPAWN_SPEC_SNAPSHOT:-}" >> "$FM_TEST_CALLS.spec"
printf '%s\t%s\n' "${FM_SPAWN_SESSION_ROLE:-}" "${FM_SPAWN_MODEL_WHY:-}" >> "$FM_TEST_CALLS.why"
printf '%s\n' "${FM_SPAWN_SESSION_ITEM:-}" >> "$FM_TEST_CALLS.item"
if [ -n "${FM_TEST_LATE_CHECK:-}" ]; then
  cp "$FM_TEST_LATE_CHECK" "$FM_HOME/data/w1/quick-checks/late.json"
fi
if [ "${FM_TEST_RELAUNCH_FAIL:-0}" != 0 ]; then
  echo "notice: stopping $1"
  echo "error: task $1 is blocked on a prompt: Claude background-task exit picker. Refusing to type Enter into it." >&2
  echo "error: relaunch of $1 failed while stopping the old agent, which is still running" >&2
  exit 1
fi
meta=$FM_HOME/state/$1.meta
model= effort= harness=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --harness) harness=$2; shift ;;
    --model) model=$2; shift ;;
    --effort) effort=$2; shift ;;
  esac
  shift
done
# FM_TEST_EXIT is what the old worker and the launch do to the busy records.
[ -z "${FM_TEST_EXIT:-}" ] || . "$FM_TEST_EXIT"
model=${FM_TEST_LAUNCH_MODEL:-$model}
gen=s${FM_TEST_NEXT_START}.2.$RANDOM
sed -e "s/^spawn_gen=.*/spawn_gen=$gen/" -e "${harness:+s#^harness=.*#harness=$harness#}" \
  -e "${model:+s#^model=.*#model=$model#}" -e "${effort:+s#^effort=.*#effort=$effort#}" "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
# With FM_TEST_LAUNCHES the launch is kept as bin/fm-spawn.sh and
# bin/fm-control.sh keep it; FM_TEST_REPLACED_ON is a model someone relaunches
# the worker on by hand before this relaunch returns.
[ -n "${FM_TEST_LAUNCHES:-}" ] || exit 0
. "$FM_TEST_ROOT/bin/fm-session-runner-lib.sh"
fm_session_launch_log "$FM_HOME/data" w1 "$gen" claude "$model" "$effort" "${FM_SPAWN_MODEL_WHY:-}" control "tx-$gen" "${FM_SPAWN_SESSION_PASS:-}"
fm_session_launch_up "$FM_HOME/data" w1 "tx-$gen" "$gen"
if [ -n "${FM_TEST_REPLACED_ON:-}" ]; then
  fm_session_launch_log "$FM_HOME/data" w1 "$gen.9" claude "$FM_TEST_REPLACED_ON" "" "" control "tx-$gen.9" ""
  fm_session_launch_up "$FM_HOME/data" w1 "tx-$gen.9" "$gen.9"
  sed -e "s/^spawn_gen=.*/spawn_gen=$gen.9/" -e "s/^model=.*/model=$FM_TEST_REPLACED_ON/" "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
fi
EOF
chmod +x "$CONTROL"
export FM_TEST_ROOT=$ROOT
export FM_SESSION_RUNNER_CONTROL=$CONTROL FM_TEST_CALLS=$CALLS

HOUR=3600
T0=$(( $(date +%s) - 20 * HOUR ))  # the first session's launch, in the past

iso() {  # <epoch>
  python3 -I -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"
}

# progress <message> <item-line>...: commit PROGRESS.md with these checklist
# lines, and the plan in $PLAN when it is set.
progress() {
  local msg=$1 line
  shift
  {
    printf '# Progress\n\n## Plan\n\n- [ ] not an item: the plan is outside Done when\n%s\n\n## Done when\n\n' "${PLAN:-}"
    for line in "$@"; do printf '%s\n' "$line"; done
    printf '\n## Decisions\n\n- none yet\n'
    [ -z "${GAP_LINES:-}" ] || printf '\n## Quick-check gaps\n\n%s\n' "$GAP_LINES"
  } > "$WORKTREE/${NOTES_FILE:-PROGRESS.md}"
  git -C "$WORKTREE" add -- "${NOTES_FILE:-PROGRESS.md}"
  git -C "$WORKTREE" commit -q -m "$msg"
}

# transcript <name> <epoch> <input> <output> <cache-read> <cache-write>: one
# model call written twice, as Claude Code writes one line per content block.
transcript() {
  local line
  line=$(printf '{"type":"assistant","timestamp":"%s","message":{"id":"msg-%s","role":"assistant","model":"claude-opus-5-5","usage":{"input_tokens":%s,"output_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}' \
    "$(iso "$2")" "$1" "$3" "$4" "$5" "$6")
  printf '%s\n%s\n' "$line" "$line" >> "$TRANSCRIPT_DIR/$1.jsonl"
}

idle_at() {  # <turn-end-epoch>: the turn-end record the task's harness writes
  local source=claude-hook
  grep -qx 'harness=pi' "$STATE/w1.meta" 2>/dev/null && source=pi-ext
  printf 'v1 gen=g1 seq=4 state=idle source=%s event=stop ts=%s\n' "$source" "$1" > "$STATE/w1.busy-state"
}

# The repository every case starts from: an empty base commit on main, and the
# task branch checked out at it. It is made once per run; reset copies it, so
# each case owns its writable copy.
BASE_REPO=$TMP_ROOT/base-repo
fm_git_identity
mkdir -p "$BASE_REPO"
{ git -C "$BASE_REPO" init -q -b main \
  && git -C "$BASE_REPO" commit -q --allow-empty -m base \
  && git -C "$BASE_REPO" checkout -q -b fm/w1 \
  && BASE_COMMIT=$(git -C "$BASE_REPO" rev-parse --verify HEAD); } || fail 'the base repository could not be made'

base_refs() { git --git-dir="$1/.git" for-each-ref --format='%(HEAD) %(refname) %(objectname) %(objecttype)'; }  # <repo>

# restore_base_repo: copy the base repository into the empty $WORKTREE. It must
# hold main and the checked-out task branch, both at the base commit, and no
# other ref; reading the object type also proves the commit itself was copied.
restore_base_repo() {
  cp -R "$BASE_REPO/." "$WORKTREE" || fail 'the base repository was not copied whole'
  [ "$(base_refs "$WORKTREE")" = "* refs/heads/fm/w1 $BASE_COMMIT commit
  refs/heads/main $BASE_COMMIT commit" ] || fail 'the copied repository does not start at the base commit'
}

reset() {  # [harness]
  rm -rf "$STATE"/w1.* "$STATE/.wake-queue" "$STATE/.wake-queue.seq" "$DATA/w1" "$WORKTREE" "$CONFIG/session-runner" "$TMP_ROOT/issue" \
    "$CONFIG/crew-dispatch.json" "$TRANSCRIPT_DIR"/*.jsonl "$TMP_ROOT/pi-agent" \
    "$STATE/claude-limits.json" "$STATE/claude-limits-blocked" "$CONFIG/claude-accounts"
  PLAN=
  GAP_LINES=
  : > "$CALLS"
  : > "$CALLS.spec"
  : > "$CALLS.why"
  mkdir -p "$WORKTREE" "$DATA/w1" "$STATE/w1.inbox/handled"
  fm_git_identity
  restore_base_repo
  printf 'window=sess:w1\nbackend=herdr\nharness=%s\nkind=ship\nworktree=%s\naccount=%s\nbranch=fm/w1\nbusy_gen=g1\nspawn_gen=s%s.1.1\nmodel=%s\neffort=xhigh\nproject=%s\n' \
    "${1:-claude}" "$WORKTREE" "$ACCOUNT" "$T0" "${MODEL0:-claude-opus-5-5}" "${PROJECT:-$TMP_ROOT/projects/widgets}" > "$STATE/w1.meta"
  printf 'g1\n' > "$STATE/w1.busy-gen"
  # The first worker took a turn, as the busy writer notes it.
  printf 'g1 %s\n' "$T0" > "$STATE/w1.busy-started"
  printf '# Task\n\n# Session by session\n%s\n' "$FM_SESSION_RUNNER_LINE" > "$DATA/w1/launch-brief.md"
  printf 'working [at=%s]: building\n' "$((T0 + 60))" > "$STATE/w1.status"
}

run_task() { fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 "$1"; }
relaunches() { wc -l < "$CALLS" | tr -d ' '; }
rec() { fm_session_runner_get "$STATE" w1 "$1"; }
session_json() { sed -n "${1}p" "$DATA/w1/sessions.jsonl"; }
wakes() { cut -f5 "$STATE/.wake-queue" 2>/dev/null; }

# Session 1 runs an hour, passes item 1 of 3, and ends its turn.
session_one() {
  progress 'plan' '- [ ] 1. upload in pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  progress 'item 1 passes' '- [x] 1. upload in pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  transcript s1 $((T0 + 600)) 100 2000 50000 30000
  transcript s1b $((T0 + 1200)) 50 1000 80000 10000
  idle_at $((T0 + HOUR))
  FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  export FM_TEST_NEXT_START
}

test_each_case_starts_from_its_own_base() {
  local broken=$TMP_ROOT/broken-repo out part
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_equals 2 "$(rec session)" 'the first case leaves a run at session 2'
  git -C "$WORKTREE" branch left-over
  git -C "$WORKTREE" branch -f main HEAD
  git -C "$WORKTREE" config fixture.left over
  printf 'an unsaved edit\n' >> "$WORKTREE/PROGRESS.md"
  printf 'untracked\n' > "$WORKTREE/scratch.txt"

  MODEL0=claude-sonnet-5-5 reset pi
  assert_equals "* refs/heads/fm/w1 $BASE_COMMIT commit
  refs/heads/main $BASE_COMMIT commit" "$(base_refs "$WORKTREE")" 'the next case has only main and its task branch, at the base'
  assert_equals .git "$(ls -A "$WORKTREE")" 'no progress notes or files'
  assert_equals '' "$(git -C "$WORKTREE" status --porcelain)" 'nothing staged or edited'
  assert_equals '' "$(git -C "$WORKTREE" config --get fixture.left)" "and none of the last case's settings"
  assert_equals launch-brief.md "$(ls -A "$DATA/w1")" 'no session rows, checks or report'
  assert_equals 'w1.busy-gen w1.busy-started w1.inbox w1.meta w1.status' "$(cd "$STATE" && printf '%s\n' w1.* | LC_ALL=C sort | paste -sd ' ' -)" \
    'no run record, turn end or launch of the last worker'
  assert_equals "$(printf 'g1 %s' "$T0")" "$(cat "$STATE/w1.busy-started")" 'only its own first turn'
  assert_equals '' "$(find "$TRANSCRIPT_DIR" -name '*.jsonl')" 'no session usage'
  assert_equals 0 "$(relaunches)" 'and no relaunch calls'
  assert_equals 'pi claude-sonnet-5-5' "$(fm_meta_get "$STATE/w1.meta" harness) $(fm_meta_get "$STATE/w1.meta" model)" "it has this case's harness and model"

  # A copy with a missing part stops the case before it has a worker record.
  for part in refs/heads/fm/w1 refs/heads/main "objects/${BASE_COMMIT:0:2}/${BASE_COMMIT:2}" HEAD; do
    rm -rf "$broken"
    cp -R "$BASE_REPO" "$broken"
    rm "$broken/.git/$part" || fail "the base repository has no $part"
    if out=$( (BASE_REPO=$broken; reset) 2>&1 ); then fail "a copy without $part was used"; fi
    assert_contains "$out" 'not ok - the copied repository does not start at the base commit' "a copy without $part is refused"
    assert_absent "$STATE/w1.meta" "a copy without $part leaves nothing for the runner"
  done
  if out=$( (BASE_REPO=$TMP_ROOT/no-such-repo; reset) 2>&1 ); then fail 'a failed copy was used'; fi
  assert_contains "$out" 'not ok - the base repository was not copied whole' 'a failed copy is refused'
  assert_absent "$STATE/w1.meta" 'a failed copy leaves nothing for the runner'
  rm -rf "$broken"
  pass 'each case starts from its own copy of the base repository, and an incomplete copy stops it'
}

test_fresh_session_starts_while_items_fail() {
  reset
  session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a stopped session with items failing is relaunched'
  assert_equals 1 "$(relaunches)" 'exactly one relaunch'
  assert_contains "$(cat "$CALLS")" 'w1 relaunch --note' 'through the control plane relaunch with a note'
  assert_contains "$(cat "$CALLS")" 'items 2, 3 still failing (it passed 1)' 'the note names what still fails and what passed'
  assert_contains "$(cat "$CALLS")" 'This is session 2, a fresh session on the same branch' 'the note starts the next session'
  assert_equals 2 "$(rec session)" 'the run moves to session 2'
  assert_equals "$(git -C "$WORKTREE" rev-parse fm/w1)" "$(rec base)" 'session 2 starts from the branch tip'
  assert_equals "$(fm_meta_get "$STATE/w1.meta" spawn_gen)" "$(rec gen)" 'and binds to the new generation'
  local s1
  s1=$(session_json 1)
  assert_equals '["1"]' "$(printf '%s' "$s1" | jq -c .passed)" 'session 1 passed item 1'
  assert_equals '[]' "$(printf '%s' "$s1" | jq -c .reopened)" 'and reopened nothing'
  assert_equals '["2","3"]' "$(printf '%s' "$s1" | jq -c .failing)" 'items 2 and 3 still fail'
  assert_equals '{"input":150,"output":3000,"cache_read":130000,"cache_write":40000}' "$(printf '%s' "$s1" | jq -c .tokens)" \
    'its tokens are its calls, each counted once'
  assert_equals "$T0" "$(printf '%s' "$s1" | jq .started)" 'it started at the launch'
  assert_equals $((T0 + HOUR + 300)) "$(printf '%s' "$s1" | jq .ended)" 'and ended when it was closed'
  assert_equals 43150 "$(rec tokens)" 'the run counts input, output, and cache-write tokens'
  assert_equals '' "$(wakes)" 'a relaunch wakes nobody'
  pass 'a fresh session starts while items still fail'
}

test_held_item_starts_no_new_session() {
  command -v tasks-axi >/dev/null 2>&1 || { pass 'skip: tasks-axi absent'; return 0; }
  reset
  session_one
  fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$DATA/backlog.md"
  (cd "$HOME_DIR" && tasks-axi add w1 "Build the spec" --kind ship --repo sample >/dev/null) || fail 'could not add the item'
  FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-captain-hold.sh" hold w1 --reason "Bridge Hold: test" >/dev/null || fail 'could not hold the item'
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a held item starts no new session'
  assert_equals 0 "$(relaunches)" 'and no relaunch is made'
  (cd "$HOME_DIR" && tasks-axi unhold w1 >/dev/null) || fail 'could not lift the hold'
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'once the hold is lifted the next session starts'
  # A hold applied to a running worker stops it at its turn end, never mid-turn.
  FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-captain-hold.sh" hold w1 --reason "Bridge Hold: test" >/dev/null || fail 'could not hold the item again'
  : > "$CALLS"
  : > "$STATE/w1.hold-stop"
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' "$((T0 + HOUR + 400))" > "$STATE/w1.busy-state"
  fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" $((T0 + HOUR + 500))
  assert_equals 0 "$(relaunches)" 'a busy held worker is not stopped'
  [ -f "$STATE/w1.hold-stop" ] || fail 'the stop marker went while the worker was busy'
  idle_at $((T0 + HOUR + 450))
  fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" $((T0 + HOUR + 500))
  assert_equals 'w1 exit' "$(cat "$CALLS")" 'an idle held worker is exited through the control plane'
  [ ! -f "$STATE/w1.hold-stop" ] || fail 'the stop marker stayed after the exit'
  rm -f "$HOME_DIR/.tasks.toml" "$DATA/backlog.md"
  pass 'a held item starts no new session'
}

test_finish_when_all_pass() {
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'item 2' '- [x] 1. upload in pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  progress 'item 3' '- [x] 1. upload in pieces' '- [x] 2. resume' '- [x] 3. sweep'
  transcript s2 $((T0 + 2 * HOUR)) 10 500 9000 1000
  printf 'done [at=%s]: PR https://example.test/pr/1\n' $((T0 + 3 * HOUR)) >> "$STATE/w1.status"
  assert_equals finished "$(run_task $((T0 + 3 * HOUR + 60)))" 'a done line finishes the run'
  assert_equals 1 "$(relaunches)" 'no relaunch after the PR'
  assert_equals '["2","3"]' "$(session_json 2 | jq -c .passed)" 'session 2 passed items 2 and 3'
  assert_equals pr "$(session_json 2 | jq -r .ended_by)" 'it ended with the PR'
  local report
  report=$(cat "$DATA/w1/session-runner-report.md")
  assert_contains "$report" '- Sessions: 2' 'the report counts sessions'
  assert_contains "$report" '- Hours: 3h 1m' 'and hours'
  assert_contains "$report" 'input 160, output 3500, cache read 139000, cache write 41000' 'and tokens'
  assert_contains "$report" '- Items passed: 3 (1, 2, 3)' 'and items passed'
  assert_contains "$report" '- Items reopened: 0 (none)' 'and items reopened'
  assert_equals finished "$(run_task $((T0 + 4 * HOUR)))" 'a finished run stays finished'
  assert_equals 2 "$(wc -l < "$DATA/w1/sessions.jsonl" | tr -d ' ')" 'and records nothing more'
  assert_equals "$report" "$(FM_HOME=$HOME_DIR "$ROOT/bin/fm-session-runner.sh" report w1)" 'report prints the same summary'
  pass 'the run finishes when every item passes'
}

test_all_passing_without_pr_stops_and_tells_firstmate() {
  reset
  progress 'all' '- [x] 1. a' '- [x] 2. b'
  idle_at $((T0 + HOUR))
  assert_equals all-passing "$(run_task $((T0 + HOUR + 300)))" 'all passing without a PR is not relaunched'
  assert_equals 0 "$(relaunches)" 'nothing relaunched'
  assert_contains "$(wakes)" 'check: session-runner w1 stopped after session 1: every Done-when item passes but session 1 stopped without opening its PR' \
    'firstmate is told'
  pass 'all passing without a PR stops'
}

test_tokens_cap() {
  reset
  printf 'max-tokens=43150\n' > "$CONFIG/session-runner"
  session_one
  assert_equals max-tokens "$(run_task $((T0 + HOUR + 300)))" 'reaching the token cap stops the run'
  assert_contains "$(wakes)" 'the 43150-token cap' 'firstmate is told'
  reset
  printf 'max-tokens=43151\n' > "$CONFIG/session-runner"
  session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'below the cap it goes on; cache reads are not counted'
  pass 'token cap'
}

test_three_empty_sessions_stop_an_unplanned_build() {
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  # Sessions 2, 3 and 4 commit notes but pass nothing.
  progress 'tried 2' '- [x] 1. upload in pieces' '- [ ] 2. resume (tried once)' '- [ ] 3. sweep'
  idle_at $((T0 + 2 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 2 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'one empty session still relaunches'
  assert_equals 2 "$(rec empty_sessions)" 'its number is kept'
  assert_equals 1 "$(rec idle_streak)" 'and the streak still counts it'
  idle_at $((T0 + 3 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'two empty sessions still relaunch, with no model above to step up to'
  assert_equals 2,3 "$(rec empty_sessions)" 'both are kept'
  idle_at $((T0 + 4 * HOUR))
  assert_equals no-progress "$(run_task $((T0 + 4 * HOUR + 300)))" 'the third empty session stops the run'
  assert_equals 3 "$(relaunches)" 'without a fourth relaunch'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4; items 2,3 still failing' 'firstmate is told'
  assert_equals '[0,1,2,3]' "$(jq -sc '[.[] | .empty]' "$DATA/w1/sessions.jsonl")" 'each row carries the count after it'
  assert_contains "$(cat "$DATA/w1/session-runner-report.md")" '- Empty sessions since release or the last go-on: 3 (sessions 2, 3, 4)' 'and the report lists them'
  pass 'three empty sessions stop an unplanned build'
}

# --- the stop rule: empty sessions counted in total ----------------------------
# A planned build whose builder has a model above it, with items left failing
# and the old session and hours limits set far above where any case ends.
d1_build() {
  reset
  MODEL0=claude-opus-5-5
  printf 'max-sessions=60\nmax-hours=500\n' > "$CONFIG/session-runner"
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium' 'Planned: 3 items, 60 sessions, about 250 hours'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
}
# d1_end <n> [<message> <item-line>...]: session n ends, and its pass runs.
d1_end() {
  local n=$1
  shift
  next_session "$n" "$@"
  run_task $((T0 + n * HOUR + 300))
}
d1_pass() {  # <n> <items passing>: session n passes items 1..<items passing>
  local n=$1 k=$2 i lines=()
  for i in 1 2 3; do
    if [ "$i" -le "$k" ]; then lines+=("- [x] $i. item$i"); else lines+=("- [ ] $i. item$i"); fi
  done
  d1_end "$n" "items to $k" "${lines[@]}"
}

test_empty_passed_empty_passed_empty_stops_at_the_fifth_building_session() {
  d1_build
  assert_equals relaunched "$(d1_end 2 '')" 'session 2 is empty'
  assert_equals 1 "$(session_json 2 | jq .empty)" 'the count after it is one'
  assert_equals relaunched "$(d1_pass 3 1)" 'session 3 passes an item'
  assert_equals 1 "$(session_json 3 | jq .empty)" 'and the count stays at one'
  assert_equals relaunched "$(d1_end 4 '')" 'session 4 is empty'
  assert_equals relaunched "$(d1_pass 5 2)" 'session 5 passes an item'
  assert_equals 2 "$(session_json 5 | jq .empty)" 'the count stays at two: a pass does not reset it'
  assert_equals no-progress "$(d1_end 6 '')" 'the fifth building session is the third empty one, and stops the build'
  assert_equals 5 "$(relaunches)" 'no relaunch after it'
  assert_equals 6 "$(rec stop_session)" 'the stop is after session 6'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 4 and 6; items 3 still failing' 'naming the three'
  assert_equals 3 "$(session_json 6 | jq .empty)" 'its row says three'
  pass 'empty, passed, empty, passed, empty stops at the close of the fifth building session'
}

test_two_empty_sessions_step_up_once_and_the_third_stops() {
  d1_build
  assert_equals relaunched "$(d1_end 2 '')" 'session 2 is empty'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'session 3 runs on the builder'
  assert_equals relaunched "$(d1_end 3 '')" 'session 3 is empty'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'session 4 runs one model up'
  assert_contains "$(last_call)" 'Build item 1 (1. pieces) and nothing else, on claude-opus-5-5 (one model up, for item 1 alone' 'for the item the second empty session was on'
  assert_equals 1 "$(rec stepped)" 'the step-up is spent'
  assert_equals no-progress "$(d1_end 4 '')" 'the stepped session is empty too, and the build stops'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4; items 1,2,3 still failing' 'firstmate is told'
  pass 'two empty sessions step the next one up, and a third empty session stops the build'
}

# The launch writes the fleet ledger's task.relaunched record before this run's
# record holds the session, so the relaunch hands it the session's role and the
# run's model_why (bin/fm-spawn.sh spec_model and model_why).
test_a_step_up_relaunch_hands_its_reason_to_the_launch_and_a_failed_one_nothing() {
  d1_build
  assert_equals "$(printf "build\tthe spec's builder")" "$(tail -n 1 "$CALLS.why")" 'a building session hands its role and its reason'
  assert_equals 1 "$(tail -n 1 "$CALLS.item")" 'a building session hands its item'
  d1_end 2 '' >/dev/null
  d1_end 3 '' >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'session 4 runs one model up'
  assert_equals "$(printf 'build\tone model up, for item 1 alone; if it passes nothing, the build stops')" "$(tail -n 1 "$CALLS.why")" \
    "the step-up's relaunch hands its reason to the launch"
  ledger_on
  : > "$CALLS.why"
  next_session 4 'item 1' '- [x] 1. item1' '- [ ] 2. item2' '- [ ] 3. item3'
  FM_TEST_RELAUNCH_FAIL=1 run_task $((T0 + 4 * HOUR + 300)) >/dev/null
  assert_equals 0 "$(ledger_rows 'select(.event == "task.relaunched" or has("spec_model") or has("model_why"))' | grep -c .)" \
    'a failed relaunch writes no launch record and no model fields'
  ledger_off
  pass "a step-up's relaunch hands its reason and role to the launch, and a failed relaunch records no launch"
}

test_a_step_up_session_that_passes_leaves_the_count_at_two() {
  d1_build
  d1_end 2 '' >/dev/null
  d1_end 3 '' >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'session 4 is the step-up'
  assert_equals relaunched "$(d1_pass 4 1)" 'the step-up session passes its item'
  assert_equals 2 "$(session_json 4 | jq .empty)" 'the count stays at two'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'session 5 is back on the builder'
  assert_not_contains "$(last_call)" 'one model up' 'with no second step-up'
  assert_equals no-progress "$(d1_end 5 '')" 'the next empty session stops the build'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 5' 'naming the three'
  pass 'a step-up session that passes leaves the count at two, and the next empty session stops'
}

test_a_step_up_is_not_spent_on_an_item_that_has_passed() {
  d1_build
  d1_end 2 '' >/dev/null
  # Session 3 was launched for item 1. Item 1 then passes in an outside
  # session that ended before session 3 began, so session 3's own range holds no
  # pass and it is empty.
  progress 'item 1 passes outside' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  fm_session_runner_set "$STATE" w1 "base=$(git -C "$WORKTREE" rev-parse fm/w1)"
  assert_equals relaunched "$(d1_end 3 '')" 'session 3 is empty, the second'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'session 4 runs on the normal model'
  assert_not_contains "$(last_call)" 'one model up' 'with no step-up'
  assert_equals '' "$(rec stepped)" 'and none is recorded'
  pass 'the second empty session item passing outside leaves the next session on the normal model'
}

test_a_build_passing_every_session_is_never_stopped_by_sessions_or_hours() {
  d1_build
  assert_equals relaunched "$(d1_pass 2 1)" 'session 2 passes item 1'
  printf 'max-sessions=2\nmax-hours=1\n' > "$CONFIG/session-runner"
  assert_equals relaunched "$(d1_pass 3 2)" "session 3 crosses the plan's sessions and max-sessions=2, and the 1-hour setting"
  fm_session_runner_set "$STATE" w1 max_sessions=2 max_hours=1
  next_session 4 ''
  progress 'all but one' '- [x] 1. item1' '- [x] 2. item2' '- [ ] 3. item3'
  assert_equals relaunched "$(run_task $((T0 + 40 * HOUR)))" 'forty hours in, an empty session is still just the first one'
  assert_equals 1 "$(rec empty_sessions | tr ',' '\n' | grep -c .)" 'counted once'
  pass 'a build that keeps passing items is not stopped by its Planned sessions, max-sessions, or max-hours'
}

test_the_token_limit_with_a_step_up_due_stops_and_go_on_gives_it() {
  d1_build
  d1_end 2 '' >/dev/null
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(d1_end 3 '')" 'the token limit stops the run when the second empty session closes'
  assert_equals 1 "$(rec due_step)" 'with the step-up kept'
  go_on 3 >/dev/null || fail 'go-on was refused'
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 900))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 900)))" 'the session after go-on starts'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'on the stepped model'
  assert_equals 1 "$(rec stepped)" 'the step-up is spent'
  assert_equals '' "$(rec due_step)" 'and no longer kept'
  pass 'the token limit reached with a step-up due stops on tokens, and after go-on the next session takes the step-up'
}

test_an_outside_relaunch_running_at_the_third_empty_close_finishes_first() {
  d1_build
  d1_end 2 '' >/dev/null
  d1_end 3 '' >/dev/null
  # Session 4 ends empty, but firstmate has already started session 5.
  idle_at $((T0 + 4 * HOUR))
  sed "s/^spawn_gen=.*/spawn_gen=s$((T0 + 4 * HOUR + 100)).9.9/" "$STATE/w1.meta" > "$STATE/w1.meta.tmp" && mv "$STATE/w1.meta.tmp" "$STATE/w1.meta"
  assert_equals busy "$(run_task $((T0 + 4 * HOUR + 200)))" 'the runner adopts session 5 and starts nothing'
  assert_equals 2,3,4 "$(rec empty_sessions)" 'session 4 closed as the third empty one'
  assert_equals relaunched-by-firstmate "$(session_json 4 | jq -r .ended_by)" 'closed by the outside relaunch'
  assert_equals running "$(rec outcome)" 'the run is still running'
  assert_equals 3 "$(relaunches)" 'and launched nothing for session 5'
  # Session 5 passes an item, and the build still stops after it.
  progress 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + 5 * HOUR))
  assert_equals no-progress "$(run_task $((T0 + 5 * HOUR + 300)))" 'the build stops after session 5, whatever it passed'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4; items 2,3 still failing; session 5 was already running when the third closed, so it ran to its end first' 'the stop names it'
  pass 'an outside relaunch already running at the third empty close finishes, and the build stops after it'
}

test_a_usage_limited_session_that_passes_nothing_is_one_empty_session() {
  d1_build
  printf 'v1 gen=g1 seq=6 state=idle source=claude-hook event=stop-failure ts=%s\n' $((T0 + 2 * HOUR)) > "$STATE/w1.busy-state"
  FM_TEST_NEXT_START=$((T0 + 2 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'a session that ended on a usage limit is closed'
  assert_equals 2 "$(rec empty_sessions)" 'as one empty session'
  assert_equals 1 "$(session_json 2 | jq .empty)" 'no more'
  pass 'a session that ends on a usage limit having passed nothing counts as one empty session'
}

test_an_empty_review_session_before_its_checklist_stops_for_the_missing_file() {
  reset
  fm_session_runner_set "$STATE" w1 session=4 "gen=$(fm_meta_get "$STATE/w1.meta" spawn_gen)" started="$T0" base=- phase=review round=1 empty_sessions=2,3 open=1 outcome=running planned=0 review_pending=0
  idle_at $((T0 + HOUR))
  assert_equals no-progress-file "$(run_task $((T0 + HOUR + 300)))" 'a review session with no committed checklist stops as it did'
  assert_contains "$(wakes)" 'session 4 stopped with no Done-when checklist in a committed PROGRESS.md' 'naming the missing file, not three empty sessions'
  assert_not_contains "$(wakes)" 'three sessions finished nothing' 'which it never reached'
  pass 'an empty review session before its checklist exists stops for the missing file, as before'
}

test_empty_review_sessions_count_with_the_building_ones() {
  d1_build
  d1_end 2 '' >/dev/null
  fm_session_runner_set "$STATE" w1 phase=review round=1 review_pending=0
  assert_equals relaunched "$(d1_end 3 '')" 'a review session that fixes nothing is the second empty one'
  assert_equals 2,3 "$(rec empty_sessions)" 'carried over from building'
  assert_equals no-progress "$(d1_end 4 '')" 'and the next stops the build'
  pass 'empty review sessions are counted with the building ones'
}

test_progress_resets_the_streak() {
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  idle_at $((T0 + 2 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 2 * HOUR + 300))
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  progress 'item 2' '- [x] 1. upload in pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + 3 * HOUR))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'a session that passes an item goes on'
  assert_equals 0 "$(rec idle_streak)" 'and resets the streak'
  pass 'progress resets the no-progress streak'
}

test_reopened_item_is_counted() {
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  # Session 2 breaks item 1 while making item 2 pass, then leaves 1 failing.
  progress 'item 2, item 1 broke' '- [ ] 1. upload in pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + 2 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 2 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'session 2 is closed'
  assert_equals '["2"]' "$(session_json 2 | jq -c .passed)" 'it passed item 2'
  assert_equals '["1"]' "$(session_json 2 | jq -c .reopened)" 'and reopened item 1'
  assert_contains "$(cat "$CALLS" | tail -n 1)" 'items 1, 3 still failing (it passed 2)' 'the next session is told item 1 fails again'
  # Session 3 reopens item 2 and fixes it again within the session.
  progress 'item 2 broke' '- [ ] 1. upload in pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  progress 'items 1 and 2' '- [x] 1. upload in pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + 3 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 300))
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_equals '["1"]' "$(session_json 3 | jq -c .passed)" 'session 3 passed item 1 again'
  assert_equals '["2"]' "$(session_json 3 | jq -c .reopened)" 'a reopening inside the session counts from git history'
  printf 'done [at=%s]: PR https://example.test/pr/2\n' $((T0 + 4 * HOUR)) >> "$STATE/w1.status"
  run_task $((T0 + 4 * HOUR)) >/dev/null
  assert_contains "$(cat "$DATA/w1/session-runner-report.md")" '- Items reopened: 2 (1, 2)' 'the report counts reopened items'
  pass 'a reopened item is counted'
}

test_open_work_is_left_alone() {
  reset
  session_one
  printf 'needs-decision [key=pick] [at=%s]: which store?\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'an open decision holds the session'
  printf 'resolved [key=pick] [at=%s]: postgres\n' $((T0 + HOUR + 100)) >> "$STATE/w1.status"
  printf 'steer\n' > "$STATE/w1.inbox/1.msg"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'an unread steer holds it'
  rm -f "$STATE/w1.inbox/1.msg"
  printf 'paused [at=%s]: waiting on CI until 2099-01-01T00:00Z\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a declared pause holds it'
  printf 'working [at=%s]: back on it\n' $((T0 + HOUR + 200)) >> "$STATE/w1.status"
  assert_equals settling "$(run_task $((T0 + HOUR + 60)))" 'a turn that ended under two minutes ago settles first'
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + HOUR)) > "$STATE/w1.busy-state"
  assert_equals busy "$(run_task $((T0 + HOUR + 300)))" 'a busy worker is left alone'
  assert_equals 0 "$(relaunches)" 'nothing relaunched'
  idle_at $((T0 + HOUR))
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'once all is clear the session is relaunched'
  pass 'open work is left alone'
}

test_only_opted_in_local_ship_builds() {
  reset
  session_one
  printf '# Task\n' > "$DATA/w1/launch-brief.md"
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'a build without the line runs as today'
  assert_absent "$STATE/w1.session-runner" 'and gets no record'
  printf '# Task\nThis build runs session by session. Maybe.\n' > "$DATA/w1/launch-brief.md"
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'only the exact line opts in'
  reset pi
  session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a Pi build is run too'
  assert_contains "$(cat "$CALLS")" '--fresh-conversation' 'each Pi session starts as a new conversation'
  reset
  session_one
  printf 'remote_host=box\n' >> "$STATE/w1.meta"
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'a task on another host is skipped'
  reset
  session_one
  printf 'enabled=0\n' > "$CONFIG/session-runner"
  assert_equals off "$(run_task $((T0 + HOUR + 300)))" 'the home switch turns it off'
  assert_equals 0 "$(relaunches)" 'nothing relaunched'
  pass 'only opted-in local ship builds'
}

test_missing_progress_file_stops() {
  reset
  idle_at $((T0 + HOUR))
  assert_equals no-progress-file "$(run_task $((T0 + HOUR + 300)))" 'no PROGRESS.md stops the run'
  assert_contains "$(wakes)" 'no Done-when checklist in a committed PROGRESS.md on fm/w1' 'firstmate is told'
  reset
  printf '# notes\n' > "$WORKTREE/PROGRESS.md"
  idle_at $((T0 + HOUR))
  assert_equals no-progress-file "$(run_task $((T0 + HOUR + 300)))" 'an uncommitted PROGRESS.md does not count'
  assert_equals 0 "$(relaunches)" 'nothing relaunched'
  pass 'a missing progress file stops the run'
}

test_relaunch_by_firstmate_starts_next_session() {
  reset
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + 60)) > "$STATE/w1.busy-state"
  assert_equals busy "$(run_task $((T0 + 120)))" 'the first pass records session 1 while it works'
  session_one
  sed "s/^spawn_gen=.*/spawn_gen=s$((T0 + 1800)).9.9/" "$STATE/w1.meta" > "$STATE/w1.meta.tmp" && mv "$STATE/w1.meta.tmp" "$STATE/w1.meta"
  run_task $((T0 + 1800)) >/dev/null
  assert_equals 2 "$(rec session)" 'a relaunch made outside the runner opens the next session'
  assert_equals relaunched-by-firstmate "$(session_json 1 | jq -r .ended_by)" 'and closes the first'
  assert_equals $((T0 + 1800)) "$(rec started)" 'the new session starts at that relaunch'
  pass 'an outside relaunch starts the next session'
}

test_failed_relaunch_stops() {
  reset
  session_one
  FM_TEST_RELAUNCH_FAIL=1 run_task $((T0 + HOUR + 300)) > "$TMP_ROOT/out"
  assert_equals relaunch-failed "$(cat "$TMP_ROOT/out")" 'a failed relaunch stops the run'
  assert_contains "$(wakes)" 'the relaunch for session 2 failed' 'firstmate is told'
  assert_contains "$(rec reason)" 'relaunch: error: task w1 is blocked on a prompt: Claude background-task exit picker' \
    'the run record says why'
  assert_contains "$(wakes)" 'blocked on a prompt' 'and so does the wake'
  assert_contains "$(rec reason)" 'full output in data/w1/session-runner-relaunch.log' 'and points at the log'
  assert_contains "$(cat "$DATA/w1/session-runner-relaunch.log")" 'failed while stopping the old agent' \
    'the log keeps all of the control output'
  assert_contains "$(cat "$DATA/w1/session-runner-relaunch.log")" 'notice: stopping w1' 'both streams of it'
  pass 'a failed relaunch stops and says why'
}

# stop_payload <background-tasks-json> <session-crons-json>: a Claude Stop
# hook payload, recorded through the writer the hook calls.
stop_payload() {
  printf '{"hook_event_name":"Stop","background_tasks":%s,"session_crons":%s}\n' "$1" "$2" \
    | "$ROOT/bin/fm-busy-event.sh" background "$STATE" w1 --gen g1
}

test_background_work_is_waited_for() {
  local shell='[{"id":"b1","type":"shell","status":"running","command":"pytest"}]'
  local wakeup='[{"id":"c1","schedule":"36 2 * * *","recurring":false,"prompt":"check the tests"}]'
  reset
  session_one
  stop_payload "$shell" '[]'
  assert_equals background "$(run_task $((T0 + HOUR + 300)))" 'a turn that left a background task is not relaunched'
  assert_equals 0 "$(relaunches)" 'nothing relaunched'
  assert_equals running "$(rec outcome)" 'the run is still running'
  assert_equals 1 "$(rec session)" 'and session 1 is still open'
  assert_absent "$DATA/w1/sessions.jsonl" 'with nothing recorded as closed'
  assert_equals '' "$(wakes)" 'firstmate is not woken for an ordinary wait'
  stop_payload '[]' "$wakeup"
  assert_equals background "$(run_task $((T0 + HOUR + 400)))" 'a scheduled wake-up holds the session too'
  assert_equals background "$(run_task $((T0 + 2 * HOUR)))" 'it keeps waiting past the limit'
  assert_equals background "$(run_task $((T0 + 2 * HOUR + 60)))" 'on every pass'
  assert_contains "$(wakes)" 'session 1 ended its turn 60 minutes ago and still has 1 background task(s) or scheduled wake-up(s)' \
    'a long wait is reported'
  assert_equals 1 "$(wakes | wc -l | tr -d ' ')" 'once'
  stop_payload '[]' '[]'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 120)))" 'a turn that leaves nothing behind is relaunched'
  reset
  printf 'background-seconds=200\n' > "$CONFIG/session-runner"
  session_one
  stop_payload "$shell" "$wakeup"
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(wakes)" 'still has 2 background task(s)' 'the home sets the limit'
  reset
  session_one
  stop_payload "$shell" '[]'
  printf 'g2\n' > "$STATE/w1.busy-gen"
  sed 's/gen=g1/gen=g2/' "$STATE/w1.busy-state" > "$STATE/w1.busy-state.tmp" && mv "$STATE/w1.busy-state.tmp" "$STATE/w1.busy-state"
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" "an earlier launch's record holds nothing"
  pass 'background work is waited for'
}

test_items_parser() {
  local out
  out=$(printf '%s\n' '# P' '- [x] top item outside' '## Done when' '- [x] 1. a' '* [X] 2) b' '- [ ] Item 3: c' '- [ ] free text item' '## Next' '- [ ] 9. later' \
    | fm_session_runner_items)
  assert_equals "$(printf '1\t1\n2\t1\n3\t0\nfree text item\t0')" "$out" 'items come from the Done when section, keyed by number'
  out=$(printf '%s\n' '- [x] 1. a' '- [ ] 2. b' | fm_session_runner_items)
  assert_equals "$(printf '1\t1\n2\t0')" "$out" 'with no Done when heading the whole file is read'
  printf '# nothing\n' | fm_session_runner_items >/dev/null
  assert_equals 1 "$?" 'a file with no items fails'
  pass 'PROGRESS.md item parser'
}

test_entry_script_and_tick() {
  reset
  session_one
  FM_HOME=$HOME_DIR FM_TEST_NEXT_START=$(date +%s) "$ROOT/bin/fm-session-runner.sh" tick
  assert_equals 0 "$?" 'a pass exits 0'
  assert_equals 1 "$(rec session)" 'the entry pass reaches the opted-in task'
  assert_equals 0 "$(relaunches)" 'and never relaunches one whose endpoint the real backend cannot see'
  assert_absent "$STATE/.session-runner.lock" 'and releases its lock'
  FM_HOME=$HOME_DIR "$ROOT/bin/fm-session-runner.sh" bogus 2>/dev/null
  assert_equals 2 "$?" 'a usage error exits 2'
  FM_HOME=$HOME_DIR "$ROOT/bin/fm-session-runner.sh" report ../x 2>/dev/null
  assert_equals 2 "$?" 'a report id with a path is refused'
  pass 'entry script'
}

test_brief_flag() {
  local home=$TMP_ROOT/brief-home
  mkdir -p "$home/data" "$home/state" "$home/config"
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" b1 demo --mode direct-PR --session-by-session >/dev/null
  assert_equals 0 "$?" 'a ship brief takes the flag'
  assert_equals 1 "$(grep -cxF "$FM_SESSION_RUNNER_LINE" "$home/data/b1/brief.md")" 'it carries the opt-in line once'
  # shellcheck disable=SC2016 # the backticks are literal brief text
  assert_contains "$(cat "$home/data/b1/brief.md")" '`- [x] <n>. <short name>`' 'and the checklist shape'
  fm_session_runner_opted_in "$home/data" b1
  assert_equals 0 "$?" 'the runner reads the scaffolded brief as opted in'
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" b2 demo --mode direct-PR >/dev/null
  assert_equals 0 "$(grep -cxF "$FM_SESSION_RUNNER_LINE" "$home/data/b2/brief.md")" 'a brief without the flag is unchanged'
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" b3 demo --scout --session-by-session >/dev/null 2>&1
  assert_equals 1 "$?" 'a scout refuses the flag'
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" b4 demo --mode direct-PR --spec-build >/dev/null
  assert_equals 0 "$(grep -cxF "$FM_SESSION_RUNNER_LINE" "$home/data/b4/brief.md")" '--spec-build does not force session by session'
  assert_equals 1 "$(grep -cxF "$FM_SESSION_RUNNER_SPEC_LINE" "$home/data/b4/brief.md")" 'it marks a spec build'
  # shellcheck disable=SC2016 # the backticks are literal brief text
  assert_contains "$(cat "$home/data/b4/brief.md")" 'Keep your notes in `PROGRESS.md` at the root of `fm/b4`' 'and carries the notes rules every spec build follows'
  assert_equals skip "$(fm_session_runner_mode "$home/data/b4/brief.md" '')" 'a spec build without a session-by-session Build shape is not run'
  assert_equals planned "$(fm_session_runner_mode "$home/data/b4/brief.md" 'shape=session-by-session')" 'with one, it is a planned run'
  assert_equals planned "$(fm_session_runner_mode "$home/data/b1/brief.md" '')" '--session-by-session forces it'
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" b5 demo --scout --spec-build >/dev/null 2>&1
  assert_equals 1 "$?" 'a scout refuses --spec-build'
  pass 'brief flag'
}

# --- planned builds (a spec build whose spec asks for session by session) ---

SPEC_URL=https://github.com/acme/widgets/issues/77

# planned_brief [models-line] [planned-line]: a spec build brief carrying the
# spec's text, as bin/fm-brief.sh --spec-build and firstmate's intent write it.
planned_brief() {
  {
    printf "# Task\n## Captain's intent\nThe spec, quoted:\n\n"
    printf '> Area: uploads\n> Build shape: %s\n' "${SHAPE:-session by session — long, vital: three items that each fit one session}"
    printf '> %s\n' "${1:-Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium}"
    printf '> %s\n' "${2:-Planned: 3 items, 6 sessions, about 5 hours}"
    printf '> Spec: %s\n>\n> ## Done when\n>\n' "$SPEC_URL"
    printf '> 1. Uploads go in pieces: a test uploads three pieces\n>    and reads them back whole.\n'
    printf '> 2. Resume works: a test kills an upload and resumes it.\n'
    printf '> 3. Sweep: a test sweeps stale pieces.\n>\n> ## Problem Statement\n>\n> 4. not an item\n\n'
    fm_session_runner_brief_section fm/w1
  } > "$DATA/w1/launch-brief.md"
  # The tracker holds the same words the brief quotes, for a case whose task
  # record names a tracker spec and so reads the issue at each session start.
  mkdir -p "$ISSUE_DIR"
  sed -n 's/^> \{0,1\}//p' "$DATA/w1/launch-brief.md" > "$ISSUE_DIR/body"
  printf '["build"]\n' > "$ISSUE_DIR/labels"
}

# plan_entry <n> <test> [model] [risk]: one ## Plan entry.
plan_entry() {
  printf '\n### %s. item %s\n\n- Approach: as the spec says\n- Test: %s\n' "$1" "$1" "$2"
  [ -z "${3:-}" ] || printf -- '- Size: routine\n- Model: %s - it is plain wiring\n' "$3"
  [ -z "${4:-}" ] || printf -- '- Risk: %s\n' "$4"
}

# planned_session_one: session 1 plans all three items and ends its turn.
planned_session_one() {
  PLAN="$(plan_entry 1 'tests/test_pieces.py::test_three_pieces' "${1:-}" "${4:-}")$(plan_entry 2 'tests/test_resume.py' "${2:-}" "${5:-}")$(plan_entry 3 'tests/test_sweep.py' "${3:-}" "${6:-}")"
  progress 'plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  transcript p1 $((T0 + 600)) 10 900 4000 2000
  idle_at $((T0 + HOUR))
  FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  export FM_TEST_NEXT_START
}

# next_session <hour> <message> <item-line>...: the open session commits and stops.
next_session() {
  local h=$1 msg=$2
  shift 2
  [ -z "$msg" ] || progress "$msg" "$@"
  idle_at $((T0 + h * HOUR))
  FM_TEST_NEXT_START=$((T0 + h * HOUR + 300))
  export FM_TEST_NEXT_START
}

last_call() { tail -n 1 "$CALLS"; }

scoped_notes_fixture() {
  printf '\n# Spec build\n%s\nProgress notes: %s\n\n## Notes\n' \
    "$FM_SESSION_RUNNER_SPEC_LINE" "$1" > "$DATA/w1/brief.md"
}

test_scoped_progress_readers() (
  local a=.firstmate-progress/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.md
  local b=.firstmate-progress/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.md
  local own other completed next line1 line2 tip prompt passed_at gap
  export FM_TEST_GAPS='GAPS: none'
  for own in "$a" "$b"; do
    reset
    planned_brief
    other=$b completed=1 next=2 line1=x line2=' '
    [ "$own" = "$a" ] || { other=$a; completed=2 next=1 line1=' '; line2=x; }
    mkdir -p "$WORKTREE/.firstmate-progress"
    PLAN=$(plan_entry 1 root-test)
    progress 'shared notes' '- [x] 1. shared item' '- [ ] 2. shared item'
    NOTES_FILE=$other progress 'unrelated notes' '- [x] 1. foreign item' '- [ ] 2. foreign item'
    git -C "$WORKTREE" branch -f main HEAD
    scoped_notes_fixture "$own"
    assert_equals busy "$(run_task $((T0 + 120)))" 'the real reader opens a scoped planning session'
    if [ "$own" = "$a" ]; then
      (
        idle_at $((T0 + HOUR))
        assert_equals no-progress-file "$(run_task $((T0 + HOUR + 300)))" 'scoped build with no notes ignores committed root and foreign notes'
      )
      reset
      planned_brief
      mkdir -p "$WORKTREE/.firstmate-progress"
      progress 'shared notes' '- [x] 1. shared item' '- [ ] 2. shared item'
      NOTES_FILE=$other progress 'unrelated notes' '- [x] 1. foreign item' '- [ ] 2. foreign item'
      git -C "$WORKTREE" branch -f main HEAD
      scoped_notes_fixture "$own"
      assert_equals busy "$(run_task $((T0 + 120)))" 'open a fresh planning session with its own notes'
    fi
    : > "$CONFIG/spec-progress-projects"
    printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
    PLAN="$(plan_entry 1 "own-$completed-item-1")$(plan_entry 2 "own-$completed-item-2")"
    NOTES_FILE=$own progress plan '- [ ] 1. scoped one' '- [ ] 2. scoped two'
    NOTES_FILE=$own next_session 1 ''
    assert_equals relaunched "$(run_task "$FM_TEST_NEXT_START")" 'only the scoped committed plan advances planning'
    NOTES_FILE=$own progress pass "- [$line1] 1. scoped one" "- [$line2] 2. scoped two"
    NOTES_FILE=$own progress reopen '- [ ] 1. scoped one' '- [ ] 2. scoped two'
    gap=$(fm_standing_add "$DATA" w1 gap "$completed" 'check the scoped assertion' fixture)
    GAP_LINES="- [x] $gap. scoped fix" GIT_COMMITTER_DATE='2025-01-02T03:04:05Z' \
      NOTES_FILE=$own progress pass-again "- [$line1] 1. scoped one" "- [$line2] 2. scoped two"
    passed_at=$(git -C "$WORKTREE" show -s --format=%ct HEAD)
    : > "$CONFIG/fleet-ledger"
    git -C "$WORKTREE" checkout -q main
    PLAN=$(plan_entry 1 foreign-test)
    progress 'reopen foreign root' '- [ ] 1. shared item' '- [x] 2. shared item'
    NOTES_FILE=$other progress 'reopen other scoped notes' '- [ ] 1. foreign item' '- [x] 2. foreign item'
    git -C "$WORKTREE" checkout -q fm/w1
    git -C "$WORKTREE" merge -q --no-edit main || fail 'independent fixture notes should merge'
    tip=$(git -C "$WORKTREE" rev-parse HEAD)
    rm -f "$CONFIG/spec-progress-projects"
    printf '\n## Done when\n- [x] 2. dirty copy\n' > "$WORKTREE/$own"
    next_session 2 ''
    assert_equals relaunched "$(PATH="$STANDIN_BIN:$PATH" run_task "$FM_TEST_NEXT_START")" 'config rollback and main update leave the active binding intact'
    assert_contains "$(last_call)" "Build item $next (" 'only this build decides which item resumes'
    assert_equals "{\"passed\":[\"$completed\"],\"reopened\":[\"$completed\"]}" \
      "$(session_json 2 | jq -c '{passed,reopened}')" 'history ignores dirty edits, root and foreign reopens'
    assert_equals '' "$(fm_standing_open "$DATA" w1 gap)" 'the tick from this build resolves its quick-check gap'
    assert_equals "[$passed_at,1,2]" "$(ledger_rows 'select(.event == "build.progress") | [.at, .passing, .total]' | tail -1)" \
      'ledger progress uses the timestamp and count from the scoped commit, not main'
    ledger_off
    wait_for "$DATA/w1/quick-checks/s2-$completed.json"
    assert_equals clear "$(jq -r .status "$DATA/w1/quick-checks/s2-$completed.json")" 'the item just passed gets its own check'
    PATH="$STANDIN_BIN:$PATH" FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA \
      bash "$ROOT/bin/fm-session-runner.sh" check w1 90 "$completed" main "$tip"
    prompt="$DATA/w1/quick-checks/s90-$completed.prompt.md"
    assert_contains "$(<"$prompt")" "The builder's plan names this test: own-$completed-item-$completed" \
      'the executable reads the test plan from its scoped committed notes'
  done
  reset
  planned_brief
  printf 'widgets\n' > "$CONFIG/spec-progress-projects"
  PLAN="$(plan_entry 1 legacy-test)$(plan_entry 2 legacy-next)"
  progress 'legacy plan' '- [x] 1. legacy passed' '- [ ] 2. legacy next'
  mkdir -p "$WORKTREE/.firstmate-progress"
  NOTES_FILE=$a progress 'foreign plan' '- [ ] 1. foreign pending' '- [x] 2. foreign passed'
  printf 'uncommitted legacy edits\n' > "$WORKTREE/PROGRESS.md"
  next_session 1 ''
  assert_equals relaunched "$(run_task "$FM_TEST_NEXT_START")" 'a legacy task still resumes from committed root notes after activation'
  assert_contains "$(last_call)" 'Build item 2 (2. legacy next)' 'the unrelated scoped file and dirty root do not substitute for committed legacy notes'
  scoped_notes_fixture '../PROGRESS.md'
  assert_equals invalid-notes-binding "$(run_task "$FM_TEST_NEXT_START")" 'an unsafe binding does not fall back to the root notes'
  rm -f "$CONFIG/spec-progress-projects"
  pass 'scoped reader isolates plans, checks, current items and reopen history across rollback and main updates'
)

test_invalid_progress_binding_notifies_once() (
  reset
  planned_brief
  scoped_notes_fixture '../PROGRESS.md'
  printf 'enabled=0\n' > "$CONFIG/session-runner"
  assert_equals invalid-notes-binding "$(run_task "$T0")" 'a damaged binding refuses even with the runner off'
  assert_contains "$(wakes)" 'invalid progress notes binding' 'first pass alerts firstmate'
  : > "$STATE/.wake-queue" # Model the notice having been consumed.
  assert_equals invalid-notes-binding "$(run_task $((T0 + 60)))" 'second pass still refuses'
  assert_not_contains "$(wakes)" 'invalid progress notes binding' 'a consumed notice does not repeat'
  planned_brief
  rm "$DATA/w1/brief.md"
  assert_equals off "$(run_task $((T0 + 120)))" 'a repaired brief proceeds normally'
  scoped_notes_fixture '../PROGRESS.md'
  assert_equals invalid-notes-binding "$(run_task $((T0 + 180)))" 'a new episode still refuses'
  assert_contains "$(wakes)" 'invalid progress notes binding' 'a new episode alerts firstmate again'
  pass 'damaged progress binding wakes once until repaired'
)

test_spec_lines_are_read() {
  local spec f=$TMP_ROOT/spec.md
  printf '%s\n' '**Build shape:** session by session — long, seam: nine items' \
    '- Models: plan Fable 5.2 xhigh; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-fable-5-2' \
    'Planned: 9 items, 15 sessions, about 11.5 hours' > "$f"
  spec=$(fm_session_runner_spec "$f")
  assert_equals "$(printf 'shape=session-by-session\nplan=claude-fable-5-2:xhigh\nbuild=claude-opus-5-5:medium\nlow=claude-sonnet-5-5\nhigh=claude-fable-5-2\nitems=9\nsessions=15\nhours=12')" "$spec" \
    'the agreed lines are read, spoken Claude names become ids, and hours round up'
  printf '%s\n' 'Build shape: one session — small' "Models: firstmate's rules" > "$f"
  assert_equals "$(printf 'shape=one-session\nmodels=rules')" "$(fm_session_runner_spec "$f")" "one session, and models left to firstmate's rules"
  printf '%s\n' 'Build shape: tickets — GPT builders only' 'Models: plan opus; build' > "$f"
  spec=$(fm_session_runner_spec "$f")
  assert_contains "$spec" 'shape=tickets' 'tickets'
  assert_contains "$spec" "error=the Models line cannot be read: the build model '' is not one model id and an effort" 'a Models line it cannot read is an error'
  printf '%s\n' 'Build shape: one session — small' 'Models: build Opus 5.5 high' > "$f"
  assert_equals "$(printf 'shape=one-session\nbuild=claude-opus-5-5:high')" "$(fm_session_runner_spec "$f")" 'a one-session build may name only its builder'
  printf '%s\n' 'Build shape: tickets — GPT builders only' 'Models: build claude-opus-5-5 medium' > "$f"
  assert_equals "$(printf 'shape=tickets\nbuild=claude-opus-5-5:medium')" "$(fm_session_runner_spec "$f")" 'so may a tickets build'
  printf '%s\n' 'Build shape: session by session — long: x' 'Models: build Opus 5.5 high' > "$f"
  assert_contains "$(fm_session_runner_spec "$f")" 'error=the Models line cannot be read: it names no plan model' \
    'a session-by-session build must name its planning model'
  printf '%s\n' 'Build shape: one model — the old shape' > "$f"
  assert_equals 'shape=one model — the old shape' "$(fm_session_runner_spec "$f")" 'an older shape is kept as text'
  reset
  planned_brief
  assert_equals "$(printf '1\tUploads go in pieces: a test uploads three pieces and reads them back whole.\n2\tResume works: a test kills an upload and resumes it.\n3\tSweep: a test sweeps stale pieces.')" \
    "$(fm_session_runner_spec_items "$DATA/w1/launch-brief.md")" "the spec's Done-when items, continuation lines joined, from its section only"
  pass 'spec lines are read'
}

test_planning_session_then_build_sessions() {
  reset
  planned_brief
  assert_equals busy "$(run_task $((T0 + 120)))" 'the first pass opens the planning session'
  assert_equals plan "$(rec phase)" 'session 1 is the planning session'
  assert_equals '' "$(rec max_sessions)" "the spec's planned sessions set no session limit"
  assert_equals '' "$(rec max_hours)" 'and its planned hours set no hours limit'
  planned_session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a complete plan moves the build on'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "session 2 runs on the spec's builder and its effort"
  assert_contains "$(last_call)" '--fresh-conversation' 'as a new conversation'
  assert_contains "$(last_call)" "Build item 1 (1. pieces) and nothing else, on claude-opus-5-5 (the spec's builder)" 'naming its one item'
  assert_equals build "$(rec phase)" 'the build phase begins'
  assert_equals 1 "$(rec item)" 'on item 1'
  assert_equals 0 "$(rec idle_streak)" 'the planning session does not count as a session without progress'
  assert_equals '{"phase":"plan","model":"claude-opus-5-5","item":null}' "$(session_json 1 | jq -c '{phase, model, item}')" \
    'session 1 is recorded as the planning session on the model it ran on'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'session 2 passed its item'
  assert_contains "$(last_call)" 'Build item 2 (2. resume)' 'session 3 builds the next item'
  assert_equals '{"phase":"build","model":"claude-opus-5-5","item":"1","passed":["1"]}' \
    "$(session_json 2 | jq -c '{phase, model, item, passed}')" 'session 2 is recorded against item 1'
  printf 'done [at=%s]: PR https://example.test/pr/9\n' $((T0 + 3 * HOUR)) >> "$STATE/w1.status"
  progress 'items 2 and 3' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  assert_equals finished "$(run_task $((T0 + 3 * HOUR + 60)))" 'the PR finishes the run'
  local report
  report=$(cat "$DATA/w1/session-runner-report.md")
  assert_contains "$report" '- Sessions: 3' 'the report gives the sessions'
  assert_contains "$report" '- Empty sessions since release or the last go-on: 0' 'and the empty ones'
  assert_contains "$report" '| plan | 1 | claude-opus-5-5 |' 'and a row for the plan'
  assert_contains "$report" '| 1 | 1 | claude-opus-5-5 |' 'and one per item'
  pass 'a planning session, then one item per session on the builder'
}

test_incomplete_plan_is_planned_again() {
  reset
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  PLAN="$(plan_entry 1 'tests/test_pieces.py')"
  progress 'part of the plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 1 ''
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a plan missing entries is relaunched'
  assert_contains "$(last_call)" 'items 2, 3 have no plan entry with a Test line. Finish the plan only' 'to finish the plan'
  assert_contains "$(last_call)" '--model claude-fable-5-2 --effort xhigh' 'on the planning model'
  assert_equals plan "$(rec phase)" 'still planning'
  next_session 2 ''
  assert_equals no-progress "$(run_task $((T0 + 2 * HOUR + 300)))" 'two sessions without a complete plan stop the build'
  assert_contains "$(wakes)" 'ended without a complete plan; items 2,3 have no plan entry' 'firstmate is told'
  pass 'an incomplete plan is planned again, then stops'
}

# The base branch carries an earlier build's finished notes, and the planner is
# interrupted after it created its branch and before its first notes commit.
test_inherited_notes_keep_the_build_planning() {
  local notes before
  reset
  planned_brief
  : > "$CONFIG/fleet-ledger"
  git -C "$WORKTREE" checkout -q main
  PLAN="$(plan_entry 1 'tests/other_one.py')$(plan_entry 2 'tests/other_two.py')"
  progress 'an earlier build' '- [x] 1. earlier one' '- [x] 2. earlier two'
  git -C "$WORKTREE" checkout -q -B fm/w1
  notes=$(cat "$WORKTREE/PROGRESS.md")
  before=$(git -C "$WORKTREE" rev-parse HEAD)
  run_task $((T0 + 120)) >/dev/null
  next_session 1 ''
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'inherited ticked notes do not stop the build as finished'
  assert_equals plan "$(rec phase)" 'it is still planning'
  assert_equals plan "$(tail -n 1 "$CALLS.why" | cut -f1)" 'and the next session is a planning one'
  assert_contains "$(last_call)" "another build's, carried over from the base branch" 'told whose notes they are'
  assert_contains "$(last_call)" 'Plan only' 'to plan only'
  assert_equals '{"passed":[],"passing":[],"ended_by":"plan-not-started"}' \
    "$(session_json 1 | jq -c '{passed, passing, ended_by}')" "no item of the earlier build is recorded as this one's"
  assert_equals '' "$(ledger_rows 'select(.event == "build.progress")')" 'in the fleet ledger either'
  ledger_off
  assert_equals "$notes" "$(cat "$WORKTREE/PROGRESS.md")" "the earlier build's notes are unchanged"
  assert_equals "$before" "$(git -C "$WORKTREE" rev-parse fm/w1)" 'and so is the branch'
  # Merging newer base notes in does not make them this build's.
  git -C "$WORKTREE" checkout -q main
  progress 'another earlier build' '- [x] 1. newer one' '- [ ] 2. newer two'
  git -C "$WORKTREE" checkout -q fm/w1
  git -C "$WORKTREE" commit -q --allow-empty -m 'own work without notes'
  git -C "$WORKTREE" merge -q --no-edit main || fail 'the base branch should merge'
  (
    next_session 2 ''
    assert_equals no-progress "$(run_task $((T0 + 2 * HOUR + 300)))" 'a second session without own notes stops the build'
    assert_contains "$(rec reason)" "PROGRESS.md is still another build's" 'saying why'
  ) || exit 1
  reset
  planned_brief
  git -C "$WORKTREE" checkout -q main
  progress 'an earlier build' '- [x] 1. earlier one'
  git -C "$WORKTREE" checkout -q -B fm/w1
  run_task $((T0 + 120)) >/dev/null
  next_session 1 ''
  run_task $((T0 + HOUR + 300)) >/dev/null
  PLAN="$(plan_entry 1 'tests/test_pieces.py')$(plan_entry 2 'tests/test_resume.py')"
  next_session 2 'own plan' '- [ ] 1. pieces' '- [ ] 2. resume'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" "the build's own committed plan is read"
  assert_equals build "$(rec phase)" 'and moves it to building'
  assert_contains "$(last_call)" 'Build item 1 (1. pieces) and nothing else' 'its first item'
  pass "inherited notes of another build never end or advance a build's planning"
}

# A plan as the planning rule asks for it, naming examples instead of copying them.
test_a_concise_plan_is_accepted_and_a_missing_test_is_caught() {
  local plan
  plan='
### 1. pieces

Approach: store by offset; covers Done when 1 and Examples 1.
Decision: one table, because a second would need its own sweep.
Test: tests/test_pieces.py::test_three_pieces
Risk: data

### 2. resume

Approach: start from the last whole piece; Failure row 1 stops instead.
Test: tests/test_resume.py
Risk: none

### 3. sweep

Approach: by age; Examples 1 is the boundary.
Test: tests/test_sweep.py
Risk: none'
  reset
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  PLAN=$(printf '%s\n' "$plan" | grep -vF tests/test_resume.py)
  progress 'plan without a test' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 1 ''
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a plan missing a Test line is relaunched'
  assert_contains "$(last_call)" 'items 2 have no plan entry with a Test line. Finish the plan only' 'to finish the entry without one'
  assert_equals plan "$(rec phase)" 'still planning'
  PLAN=$plan
  next_session 2 'the whole plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'the concise plan moves the build on'
  assert_equals build "$(rec phase)" 'to building'
  assert_contains "$(last_call)" 'Build item 1 (1. pieces) and nothing else' 'its first item'
  pass 'a concise plan is accepted, and one without a Test line is planned again'
}

test_planned_line_with_two_numbers_for_one_unit_takes_the_first() {
  reset
  planned_brief '' 'Planned: 9 items, about 12 sessions, about 18 hours (run A 6 items, about 7 sessions; run B 2 items, about 3 hours)'
  run_task $((T0 + 120)) >/dev/null
  assert_equals '' "$(rec max_sessions)" 'a Planned line with two numbers for one unit sets no session limit'
  assert_equals '' "$(rec max_hours)" 'and no hours limit'
  pass 'a Planned line with two numbers for one unit is read and sets no limit'
}

test_planned_sessions_and_hours_set_no_limit() {
  reset
  planned_brief '' 'Planned: 3 items, 2 sessions, about 1 hours'
  printf 'max-sessions=2\nmax-hours=1\n' > "$CONFIG/session-runner"
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the plan session ends'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" "the plan's 2 sessions, max-sessions=2, and 1 hour are no limit"
  next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 14 * HOUR)))" 'nor is any number of hours'
  assert_equals stopped_not "$([ "$(rec outcome)" = stopped ] && printf stopped || printf stopped_not)" 'the run is still running'
  pass 'the spec Planned line, max-sessions, and max-hours set no limit on a build'
}

test_stuck_item_moves_up_one_model_then_stops() {
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium'
  MODEL0=claude-opus-5-5
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'items build on the builder'
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'one session without progress tries again'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'on the same model'
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'the second in a row moves the item up'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'to the next model the spec names'
  assert_contains "$(last_call)" 'Two sessions of this build have passed nothing.' 'the note says why'
  assert_contains "$(last_call)" 'Build item 1 (1. pieces (tried once)) and nothing else, on claude-opus-5-5 (one model up, for item 1 alone' 'for the stuck item alone'
  assert_equals 1 "$(rec stepped)" 'the step is recorded'
  next_session 4 ''
  assert_equals no-progress "$(run_task $((T0 + 4 * HOUR + 300)))" 'failing there too stops the build'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4; items 1,2,3 still failing' 'firstmate is told'
  # With nothing named above the builder, the third session runs on the builder and the build stops after it.
  reset
  planned_brief 'Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  MODEL0=claude-opus-5-5
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'tried 1' '- [ ] 1. pieces (tried)' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'no model above the builder in the range: the next session runs on the builder'
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'Fable outside the range is never a step up'
  assert_equals '' "$(rec stepped)" 'and no step-up is spent'
  next_session 4 ''
  assert_equals no-progress "$(run_task $((T0 + 4 * HOUR + 300)))" 'the third empty session stops the build'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4' 'firstmate is told'
  MODEL0=
  pass 'a stuck item moves up one model, then the build stops'
}

# A session's model may belong to another harness than the one the task is on:
# the spec's builder can be a model Pi runs while the planning session ran on
# Claude. The relaunch then names the harness the home's dispatch profiles give
# that model, or the model would be started on a harness that cannot run it and
# the session would end at once with nothing built.
test_relaunch_moves_to_the_harness_that_runs_the_model() {
  local profiles='{"rules":[{"when":"planning","use":[{"harness":"claude","model":"claude-fable-5-2","effort":"xhigh"}]},{"when":"hard builds","use":[{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},{"harness":"claude","model":"claude-opus-5-5","effort":"high"}]}],"default":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"high","provider":"codex"}}'
  MODEL0=claude-fable-5-2
  reset
  printf '%s\n' "$profiles" > "$CONFIG/crew-dispatch.json"
  planned_brief 'Models: plan claude-fable-5-2 high; build openai-codex/gpt-6.2-sol high'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the plan moves the build on to the builder'
  assert_contains "$(last_call)" '--harness pi --model openai-codex/gpt-6.2-sol --effort high' \
    "the builder's session starts on the harness the dispatch profiles name for its model"
  assert_equals pi "$(fm_meta_get "$STATE/w1.meta" harness)" 'and the task is now recorded on that harness'
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'a session without progress tries again'
  assert_contains "$(last_call)" '--model openai-codex/gpt-6.2-sol' 'on the same model'
  assert_not_contains "$(last_call)" '--harness' 'and names no harness, because the task is already on the one that runs it'
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'the second in a row moves the item up'
  assert_contains "$(last_call)" '--harness claude --model claude-fable-5-2 --effort high' \
    'the step up to a Claude model moves the task back to Claude'
  assert_equals claude "$(fm_meta_get "$STATE/w1.meta" harness)" 'and the record follows'

  # A model the task's own harness is named for stays there, even when another
  # harness is named for it first; a model no profile names stays there too.
  reset
  printf '%s\n' '{"rules":[{"when":"a","use":[{"harness":"pi","model":"shared-model"},{"harness":"claude","model":"shared-model"}]}]}' > "$CONFIG/crew-dispatch.json"
  planned_brief 'Models: plan claude-fable-5-2 high; build shared-model high'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the build moves on'
  assert_contains "$(last_call)" '--model shared-model --effort high' 'on the builder'
  assert_not_contains "$(last_call)" '--harness' "a model the task's own harness is named for does not move it"
  reset
  printf '%s\n' "$profiles" > "$CONFIG/crew-dispatch.json"
  planned_brief 'Models: plan claude-fable-5-2 high; build unlisted-model high'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the build moves on'
  assert_not_contains "$(last_call)" '--harness' 'a model no profile names stays on the harness the task is on'
  rm -f "$CONFIG/crew-dispatch.json"
  MODEL0=
  pass 'a relaunch moves to the harness the dispatch profiles name for its model'
}

test_plan_picks_models_within_range() {
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one claude-sonnet-5-5 claude-fable-5-2 '' none
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the build starts'
  assert_contains "$(last_call)" "--model claude-sonnet-5-5 --effort medium" "the plan's pick inside the range is honoured"
  assert_contains "$(last_call)" "(the plan's pick)" 'and the note says so'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'a pick outside the range is refused for the builder'
  assert_contains "$(last_call)" "the plan's pick claude-fable-5-2 is outside the spec's range" 'and the note says why'
  pass 'plan-suggested models are honoured within the range and refused outside it'
}

test_plan_pick_keeps_its_id_without_trailing_punctuation() {
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one 'claude-sonnet-5-5.'
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the build starts'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'a pick followed by a full stop runs on the bare id'
  assert_contains "$(last_call)" "(the plan's pick)" 'and the note says the plan pick was taken'
  # An inner full stop is part of the id, so a name that ends a range is kept whole.
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range gpt-6.2-sol–claude-opus-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one 'gpt-6.2-sol.'
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model gpt-6.2-sol ' 'a pick with an inner full stop, ended by one, keeps the whole id'
  pass 'a plan pick loses trailing punctuation and keeps an inner full stop'
}

test_floor_keeps_risky_items_on_opus() {
  reset
  PROJECT=$TMP_ROOT/projects/darkpoolz
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one claude-sonnet-5-5 claude-sonnet-5-5 claude-sonnet-5-5 data none
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'an item that could corrupt data stays on Opus whatever the plan says'
  assert_contains "$(last_call)" 'raised to the Opus floor, because the plan marks its risk data' 'and the note says why'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'an item the plan marks risk none takes its pick'
  next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'an item whose risk the plan leaves out is held at the floor too'
  # A range with nothing at Opus or above cannot meet the floor.
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium; range claude-haiku-5-5–claude-sonnet-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one '' '' '' concurrency
  assert_equals floor-unmet "$(run_task $((T0 + HOUR + 300)))" 'the build stops rather than run a risky item below Opus'
  assert_contains "$(wakes)" 'item 1 must run on Opus or above in darkpoolz' 'firstmate is told'
  PROJECT=$TMP_ROOT/projects/widgets
  reset
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one claude-sonnet-5-5 '' '' data
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'another project takes the pick'
  pass 'the darkpoolz floor keeps risky items on Opus or above'
}

# A stand-in for the quick check's headless worker: records its arguments and
# answers with the gaps in $FM_TEST_GAPS.
STANDIN_BIN=$TMP_ROOT/bin
mkdir -p "$STANDIN_BIN"
cat > "$STANDIN_BIN/pi" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_PI_CALLS"
printf 'cwd=%s\n' "$PWD" >> "$FM_TEST_PI_CALLS"
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$FM_TEST_PI_CALLS.prompt" ;; esac; done
case "$FM_TEST_GAPS" in
  R[12].*) printf '%s\n' "$FM_TEST_GAPS" ;;
  *) printf 'Looking at the test.\n\n%s\n' "$FM_TEST_GAPS" ;;
esac
EOF
chmod +x "$STANDIN_BIN/pi"
export FM_TEST_PI_CALLS=$TMP_ROOT/pi-calls

wait_for() {  # <file>
  local i=0
  while [ ! -f "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
}

test_quick_check_gap_goes_to_the_next_session() {
  reset
  : > "$FM_TEST_PI_CALLS"
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}' \
    > "$CONFIG/crew-dispatch.json"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  printf 'def test_three_pieces(): upload(3)\n' > "$WORKTREE/test_pieces.py"
  git -C "$WORKTREE" add test_pieces.py
  progress 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 2 ''
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS=$'GAPS:\n- the test never reads the pieces back whole' \
    FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) > "$TMP_ROOT/out"
  assert_equals relaunched "$(cat "$TMP_ROOT/out")" 'the builder moves on without waiting for the check'
  wait_for "$DATA/w1/quick-checks/s2-1.json"
  local check
  check=$(cat "$DATA/w1/quick-checks/s2-1.json")
  assert_equals gaps "$(printf '%s' "$check" | jq -r .status)" "the check found a gap: $check"
  assert_equals 'the test never reads the pieces back whole' "$(printf '%s' "$check" | jq -r .gaps)" 'in its own words'
  assert_equals openai-codex/gpt-6.2-sol "$(printf '%s' "$check" | jq -r .model)" 'on the configured cross-family review profile'
  assert_contains "$(head -n 1 "$FM_TEST_PI_CALLS")" '-p --no-session --no-extensions --no-skills --no-prompt-templates --no-context-files --tools read,grep,find,ls --model openai-codex/gpt-6.2-sol --thinking xhigh @' \
    'run headless and read-only'
  assert_contains "$(sed -n 2p "$FM_TEST_PI_CALLS")" "cwd=$WORKTREE" 'in the build worktree'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'Done-when item 1: Uploads go in pieces: a test uploads three pieces and reads them back whole.' 'reading the Done-when line'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" "The builder's plan names this test: tests/test_pieces.py::test_three_pieces" 'the test'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" '+def test_three_pieces(): upload(3)' 'and the diff'
  printf '%s\n' '{"item":"2","gaps":"a later check gap","status":"gaps","recorded":false}' > "$TMP_ROOT/late-check.json"
  next_session 3 ''
  FM_TEST_LATE_CHECK="$TMP_ROOT/late-check.json" run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  unset FM_TEST_LATE_CHECK
  # shellcheck disable=SC2016  # Literal Markdown in the rendered note.
  assert_contains "$(last_call)" 'First fix the open quick-check gaps these instructions list (G1, in items 1, which had passed), and tick each in PROGRESS.md under a `## Quick-check gaps` heading.' \
    'the captured gap goes to the next session, fixed first'
  assert_contains "$(fm_standing_render "$DATA" w1)" '- G1 (item 1): the test never reads the pieces back whole' \
    'and the standing record the launch renders says what it is'
  assert_equals true "$(jq -r .recorded "$DATA/w1/quick-checks/s2-1.json")" 'the captured check is recorded once'
  assert_equals false "$(jq -r .recorded "$DATA/w1/quick-checks/late.json")" 'a check finishing during the relaunch is not yet recorded'
  assert_not_contains "$(fm_standing_render "$DATA" w1)" 'a later check gap' 'so the session being started is not told of it'
  next_session 4 ''
  run_task $((T0 + 4 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '(G1, G2, in items 1, 2, which had passed)' 'the later gap is carried to the following session, with the one still open'
  assert_contains "$(fm_standing_render "$DATA" w1)" '- G2 (item 2): a later check gap' 'and is in the standing record'
  assert_equals true "$(jq -r .recorded "$DATA/w1/quick-checks/late.json")" 'the later check is recorded after its gap is taken'
  assert_equals '["1"]' "$(session_json 4 | jq -c .gap_fixes)" 'the session given the first gap is recorded'
  # A clear check hands nothing on; a missing review rule skips with a reason.
  rm -f "$CONFIG/crew-dispatch.json"
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG \
    "$ROOT/bin/fm-session-runner.sh" check w1 9 2 "$(git -C "$WORKTREE" rev-parse HEAD~1)" "$(git -C "$WORKTREE" rev-parse HEAD)"
  assert_equals 'skipped: no config/crew-dispatch.json' "$(jq -r '"\(.status): \(.reason)"' "$DATA/w1/quick-checks/s9-2.json")" 'no review rule, no check'
  pass 'a quick-check gap goes to the next session'
}

test_one_review() {
  local out rc findings=$TMP_ROOT/findings.md gh=$TMP_ROOT/gh-axi
  reset
  cat > "$gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_CALLS"
printf 'x\n' >> "$FM_TEST_GH_CALLS.n"
printf 'created: https://github.com/acme/widgets/issues/10%s\n' "$(wc -l < "$FM_TEST_GH_CALLS.n" | tr -d ' ')"
EOF
  chmod +x "$gh"
  export FM_SESSION_RUNNER_GH=$gh FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls
  : > "$FM_TEST_GH_CALLS"
  : > "$FM_TEST_GH_CALLS.n"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 2 * HOUR))
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  printf '%s\n' '- critical: an interrupted upload can leave a half piece marked whole' '  when the kill lands mid-write' \
    '- the sweep log line names the wrong bucket' '- critical: resume can double-count a piece' '- the progress bar flickers' > "$findings"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 0 "$rc" "the review is taken once the build's PR is done"$'\n'"$out"
  assert_contains "$out" 'round 1: 2 finding(s) to fix in a fresh session; 2 filed as follow-ups' 'only the critical findings go back to the builder'
  assert_contains "$(cat "$DATA/w1/review-1.md")" '- [ ] R1.1. critical: an interrupted upload can leave a half piece marked whole when the kill lands mid-write' \
    'as a checklist, continuation lines joined'
  assert_contains "$(cat "$DATA/w1/review-1.md")" '- [ ] R1.2. critical: resume can double-count a piece' 'every critical one'
  assert_not_contains "$(grep '^- \[ \]' "$DATA/w1/review-1.md")" 'flickers' 'and no other'
  assert_equals 1 "$(wc -l < "$FM_TEST_GH_CALLS.n" | tr -d ' ')" 'the rest is one issue'
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" 'issue create -R acme/widgets --title Follow-ups: the review of w1' "on the spec's tracker"
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" $'- the sweep log line names the wrong bucket\n- the progress bar flickers\n' 'holding every one of them'
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" 'Area: uploads' "with the spec's Area"
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" "Spec: $SPEC_URL" 'and its link'
  assert_contains "$(cat "$DATA/w1/review-1.md")" '- Filed: https://github.com/acme/widgets/issues/101 the progress bar flickers' 'the review records what it filed'
  ! fm_fix_check_due "$STATE" w1 || fail 'a review not handed over as one for what cannot be undone asked for a fix check'
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR)))" 'a fresh session starts for the fixes'
  assert_contains "$(last_call)" "Review round 1 of your PR found the problems listed in $DATA/w1/review-1.md" 'its note points at the findings'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "on the spec's builder"
  assert_equals review "$(rec phase)" 'the run is in its review phase'
  progress 'R1.1' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 1' '- [x] R1.1. critical: half piece' '- [ ] R1.2. critical: double count'
  next_session 4 ''
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 300)))" 'a fix session that stops early is split like the build'
  assert_contains "$(last_call)" "Go on fixing review round 1's findings from R1.2" 'from the next open finding'
  assert_equals '["R1.1"]' "$(session_json 3 | jq -c .passed)" 'findings are counted as items'
  progress 'R1.2' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 1' '- [x] R1.1. critical: half piece' '- [x] R1.2. critical: double count'
  printf 'done [at=%s]: PR https://example.test/pr/3 (review fixed)\n' $((T0 + 5 * HOUR)) >> "$STATE/w1.status"
  assert_equals finished "$(run_task $((T0 + 5 * HOUR + 60)))" "a fresh done line after the review's start finishes it"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 1 "$rc" 'a second review is refused'
  assert_contains "$out" 'has had its one review' 'and says why'
  assert_equals 1 "$(wc -l < "$FM_TEST_GH_CALLS.n" | tr -d ' ')" 'filing nothing more'
  unset FM_SESSION_RUNNER_GH
  pass 'one review: its critical findings go to a fresh session, the rest into one follow-up issue'
}

# hand_relaunch <epoch>: someone relaunches the worker by hand at <epoch>.
hand_relaunch() {
  sed "s/^spawn_gen=.*/spawn_gen=s$1.7.7/" "$STATE/w1.meta" > "$STATE/w1.meta.tmp" && mv "$STATE/w1.meta.tmp" "$STATE/w1.meta"
}

# finished_build: a build whose run has finished on its done PR at 2h.
finished_build() {
  reset
  limits_gh
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 2 * HOUR))
  assert_equals finished "$(run_task $((T0 + 2 * HOUR + 60)))" 'the build finishes'
}

# hand_review: firstmate hands review round 1 over, now.
hand_review() {
  printf '%s\n' '- critical: the sweep names the wrong bucket' > "$TMP_ROOT/findings.md"
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG \
    "$ROOT/bin/fm-session-runner.sh" review w1 "$TMP_ROOT/findings.md" >/dev/null 2>&1 || fail 'round 1 was refused'
  : > "$CALLS"
}

test_a_review_after_a_hand_relaunch_starts_its_fix_session() {
  local now
  finished_build
  # Relaunched by hand at 3h; that session ends its turn at 3h30, before the review.
  hand_relaunch $((T0 + 3 * HOUR))
  idle_at $((T0 + 3 * HOUR + 1800))
  hand_review
  now=$(( $(date +%s) + 600 ))
  FM_TEST_NEXT_START=$now
  assert_equals relaunched "$(run_task "$now")" 'the handed-over review starts its fix session'
  assert_equals 1 "$(relaunches)" 'exactly once'
  assert_contains "$(last_call)" "Review round 1 of your PR found the problems listed in $DATA/w1/review-1.md" 'with the review note'
  assert_equals review-handed-over "$(session_json 3 | jq -r .ended_by)" 'the hand session is recorded as a session of its own'
  assert_equals 4 "$(rec session)" 'and the fix session follows it'
  assert_equals 0 "$(rec review_pending)" 'the handoff is taken'
  pass 'a review handed over after a hand relaunch starts its fix session'
}

test_a_hand_relaunch_for_the_fixes_is_the_fix_session() {
  local now
  finished_build
  hand_review
  # Relaunched by hand a minute later to do the fixes; it is still working.
  now=$(date +%s)
  hand_relaunch $((now + 60))
  idle_at $((now + 30))
  FM_TEST_NEXT_START=$((now + 900))
  run_task $((now + 900)) >/dev/null
  assert_equals 0 "$(relaunches)" 'no second fix session starts'
  assert_equals 0 "$(rec review_pending)" 'the hand relaunch took the handoff'
  assert_equals $((now + 60)) "$(rec started)" 'and is the open session'
  pass 'a hand relaunch made after the review handover counts as its fix session'
}

# build_done: a planned build whose PR is done and not yet reviewed.
build_done() {
  reset
  : > "$FM_TEST_GH_CALLS"
  : > "$FM_TEST_GH_CALLS.n"
  planned_brief
  if [ -n "${NOTES_FILE:-}" ]; then
    mkdir -p "$WORKTREE/.firstmate-progress"
    scoped_notes_fixture "$NOTES_FILE"
  fi
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 2 * HOUR))
}

# A stand-in forge for the fix check's read of the pull request's head.
FIX_GH_BIN=$TMP_ROOT/fix-gh
mkdir -p "$FIX_GH_BIN"
cat > "$FIX_GH_BIN/gh" <<'EOF'
#!/usr/bin/env bash
case " $* " in *" pr view "*headRefOid*) git -C "$FM_TEST_WORKTREE" rev-parse fm/w1 ;; *) exit 1 ;; esac
EOF
chmod +x "$FIX_GH_BIN/gh"

fix_state() { fm_fix_check_get "$STATE" w1 state; }
wait_fix_state() {  # <state>
  local i current
  for ((i=0; i<100; i++)); do
    current=$(fix_state)
    case "$current" in queued | running) sleep 0.1 ;; *) break ;; esac
  done
  assert_equals "$1" "$(fix_state)" "the fix check ended $1"
}

test_fix_check_of_what_cannot_be_undone() {
  local out rc findings=$TMP_ROOT/findings.md
  local pass=$'R1.1: FIXED\nVERDICT: pass' fail=$'R1.1: NOT FIXED - case 1 - steps: resume a run; a resumed piece still counts twice\nVERDICT: fail'
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls FM_TEST_WORKTREE=$WORKTREE
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  # reviewed: a review of what cannot be undone, its fix pushed and reported done.
  reviewed() {
    build_done
    printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
    printf '%s\n' '- critical: resume can double-count a piece' > "$findings"
    out=$(review "$findings" --cannot-undo 2>&1); rc=$?
    assert_equals 0 "$rc" "the review is taken: $out"
    assert_contains "$out" 'its 1 critical fix(es) get a fix check when the session reports done, before the run finishes' 'it says a fix check follows'
    assert_contains "$(cat "$DATA/w1/review-1.md")" "as ${NOTES_FILE:-PROGRESS.md} lines" 'the checklist targets the assigned file'
    assert_equals "$(git -C "$WORKTREE" rev-parse fm/w1)" "$(fm_fix_check_get "$STATE" w1 base)" 'from the branch tip the review was handed at'
    FM_TEST_NEXT_START=$((T0 + 5 * HOUR))
    assert_equals relaunched "$(run_task $((T0 + 5 * HOUR)))" 'a fresh session fixes it'
    progress 'fixes' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 1' '- [x] R1.1. critical: double count'
    printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 6 * HOUR)) >> "$STATE/w1.status"
    idle_at $((T0 + 6 * HOUR))
  }
  reviewed
  out=$(PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$pass run_task $((T0 + 6 * HOUR + 60)))
  assert_equals fix-check "$out" 'the done line starts the fix check instead of finishing the run'
  assert_equals running "$(rec outcome)" 'the run is not finished'
  wait_fix_state pass
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R1.1: resume can double-count a piece' 'the reviewer reads the critical finding'
  assert_equals "$(git -C "$WORKTREE" rev-parse fm/w1)" "$(fm_fix_check_get "$STATE" w1 pass_head)" 'the pass holds for the head it read'
  assert_equals finished "$(run_task $((T0 + 6 * HOUR + 120)))" 'the pass after the fix check passes finishes the run'
  # One failure stops the run.
  reviewed
  PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$fail run_task $((T0 + 6 * HOUR + 60)) >/dev/null
  wait_fix_state stopped
  assert_equals stopped "$(rec outcome)" 'a failed fix check stops the run'
  assert_contains "$(wakes)" 'F1.1. resume can double-count a piece (not fixed: case 1 - steps: resume a run; a resumed piece still counts twice)' 'and says what is not fixed'
  assert_equals stopped "$(run_task $((T0 + 6 * HOUR + 120)))" 'no pass finishes it or starts another session'
  # A record from when a failure went back once, with nothing pushed since,
  # stops too, without another reviewer.
  reviewed
  printf -- '- [ ] F1.1. an old open finding (not fixed: still open)\n' > "$DATA/w1/fix-check-1.md"
  fm_fix_check_set "$STATE" w1 state=fail fails=1 "fail_head=$(git -C "$WORKTREE" rev-parse fm/w1)"
  : > "$FM_TEST_PI_CALLS"
  PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$pass run_task $((T0 + 6 * HOUR + 60)) >/dev/null
  wait_fix_state stopped
  assert_equals '' "$(cat "$FM_TEST_PI_CALLS")" 'an unchanged failed head starts no reviewer'
  assert_contains "$(wakes)" 'F1.1. an old open finding' 'and its open finding is told'
  unset FM_SESSION_RUNNER_GH FM_TEST_WORKTREE
  pass 'the critical fixes of what cannot be undone get one fix check before the run finishes, and a failure stops it'
}

# A ruling of the spec's architect on some of a review's critical findings
# (bin/fm-fix-check-lib.sh "A RULING").
test_fix_check_ruling() {
  local out rc findings=$TMP_ROOT/findings.md ruling=$TMP_ROOT/ruling.md kept
  local link='https://example.test/pr/3#issuecomment-1' issue='https://example.test/issues/44'
  local fail_all=$'R1.1: NOT FIXED - case 1 - steps: resume a run; still counts twice\nR1.2: NOT FIXED - case 5 - steps: a write times out; no timeout\nR1.3: NOT FIXED - case 2 - steps: log in; still leaks\nVERDICT: fail'
  local fail_one=$'R1.2: FIXED\nR1.3: NOT FIXED - case 2 - steps: log in; still leaks\nVERDICT: fail'
  local pass_rest=$'R1.2: FIXED\nR1.3: FIXED\nVERDICT: pass'
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls FM_TEST_WORKTREE=$WORKTREE
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  rule() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" fix-ruling w1 "$ruling" 2>&1; }
  ruling_is() { printf '%s\n' "$@" > "$ruling"; }
  fixed_at() {
    local h=$1
    progress "fixes at $h" '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' \
      '## Review round 1' '- [x] R1.1. critical: double count' '- [x] R1.2. critical: reservations' "- [x] R1.3. critical: leak, fixed at $h"
    printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + h * HOUR)) >> "$STATE/w1.status"
    idle_at $((T0 + h * HOUR))
  }
  build_done
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  ruling_is "Ruling: $link" "F1.1 | deferred $issue | whole | moved to its own spec"
  out=$(rule); rc=$?
  assert_equals 1 "$rc" "a task with no fix check takes no ruling: $out"
  assert_contains "$out" 'has no fix check required' 'and says why'
  assert_equals '' "$(ls "$DATA/w1/fix-ruling" 2>/dev/null)" 'and nothing is stored'
  printf '%s\n' '- critical: resume can double-count a piece' '- critical: a timed-out write keeps per-process reservations' '- critical: the sweep leaks a handle' > "$findings"
  review "$findings" --cannot-undo >/dev/null 2>&1
  FM_TEST_NEXT_START=$((T0 + 5 * HOUR))
  run_task $((T0 + 5 * HOUR)) >/dev/null
  fixed_at 6
  PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$fail_all run_task $((T0 + 6 * HOUR + 60)) >/dev/null
  wait_fix_state stopped
  # A ruling on the stopped check grants one more.
  out=$(rule); rc=$?
  assert_equals 0 "$rc" "the ruling is recorded: $out"
  assert_contains "$out" "the ruling at $link is recorded for review round 1's fix check (R1.1 whole, deferred to $issue)" 'it says what it excuses'
  assert_equals due "$(fix_state)" 'and grants one more check'
  assert_equals '' "$(fm_fix_check_get "$STATE" w1 fail_head)" 'so that head is no longer refused'
  assert_equals 1 "$(fm_fix_check_get "$STATE" w1 fails)" 'the count of failures goes on'
  out=$(rule)
  assert_contains "$out" 'nothing changed, and no further check is granted' 'the same ruling again grants nothing'
  # That check leaves out the finding excused whole; one the
  # ruling does not name and still not fixed stops the build.
  PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$fail_one run_task $((T0 + 8 * HOUR + 60)) >/dev/null
  wait_fix_state stopped
  assert_not_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R1.1:' 'a finding excused whole is not judged'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R1.3: the sweep leaks a handle' 'one the ruling does not name is'
  assert_equals stopped "$(rec outcome)" 'its failure stops the build'
  assert_contains "$(wakes)" "Excused, not fixed, by the ruling at $link: R1.1 whole, deferred to $issue." 'the stop says what was excused'
  assert_contains "$(cat "$DATA"/w1/fix-check/*.excused.md)" "- R1.1 whole, deferred to $issue: moved to its own spec" 'and so does a line beside the answer'
  # Refusals store nothing and leave the stopped check stopped.
  kept=$(cat "$DATA/w1/fix-ruling")
  local -a bad=(
    "F1.1 | deferred $issue | whole | moved"
    "Ruling: $link"$'\n'"F1.9 | deferred $issue | whole | moved"
    "Ruling: $link"$'\n'"F1.1 | deferred $issue | whole | moved"$'\n'"R1.1 | settled abc123 | whole | done"
    "Ruling: $link"$'\n'"F1.1 | deferred $issue | whole | "
    "Ruling: $link"$'\n'"F1.1 | deferred | whole | moved"
    "Ruling: $link"$'\n'"F1.1 | settled | whole | moved"
    "Ruling: $link"$'\n'"F1.1 | deferred $issue | part: | moved"
    "Ruling: $link"$'\n'"F1.1 | deferred $issue | whole | a"$'\n'"F1.2 | settled abc | whole | b"$'\n'"F1.3 | settled abc | whole | c"
  )
  local -a why=('has no Ruling: line' 'F1.9 is not one of this round' 'R1.1 is named twice' 'F1.1 has no reason'
    'F1.1 is deferred without one https:// link' 'F1.1 is settled without a reference' 'without naming the part' 'that needs a decision')
  local i
  for i in "${!bad[@]}"; do
    printf '%s\n' "${bad[$i]}" > "$ruling"
    out=$(rule); rc=$?
    assert_equals 1 "$rc" "refused: ${why[$i]}"
    assert_contains "$out" "${why[$i]}" "and says why: $out"
    assert_contains "$out" 'nothing was stored' 'and that nothing was stored'
  done
  assert_equals "$kept" "$(cat "$DATA/w1/fix-ruling")" 'no refused ruling changed the stored one'
  assert_equals stopped "$(fix_state)" 'nor the stopped check'
  # A new ruling on the stopped check grants one more, which the run starts.
  ruling_is "Ruling: $link" "F1.1 | deferred $issue | whole | moved to its own spec" \
    "F1.2 | deferred $issue | part: per-process reservations | they move with the lock"
  out=$(rule); rc=$?
  assert_equals 0 "$rc" "the new ruling is recorded: $out"
  assert_contains "$out" "R1.2 in part: per-process reservations, deferred to $issue" 'with the part it excuses'
  assert_contains "$out" "and the run's next pass starts it" 'and one more check'
  assert_equals due "$(fix_state)" 'the stopped check is due again'
  out=$(rule)
  assert_contains "$out" 'no further check is granted' 'the same ruling again grants no other'
  out=$(PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$pass_rest run_task $((T0 + 9 * HOUR)))
  assert_equals fix-check "$out" 'the next pass starts the granted check'
  wait_fix_state pass
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" "Out of scope here: per-process reservations, which is deferred to $issue, by the architect. Judge only the rest of this finding." \
    'a finding excused in part is judged on the rest'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R1.2: a timed-out write keeps per-process reservations' 'and still read'
  # Of the round's three findings only R1.2 and R1.3 are asked, so the
  # prompt names exactly those and tells the reviewer to answer no other.
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" $'\nAnswer exactly these ids, each once: R1.2, R1.3.\n' 'the prompt names every asked id and only those'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'Give no line for any other id, even one the diff or a notes file in it names.' 'and says to answer no other id'
  assert_equals 2 "$(fm_fix_check_get "$STATE" w1 fails)" 'the count of failures keeps its meaning'
  assert_equals finished "$(run_task $((T0 + 9 * HOUR + 120)))" 'the pass lets the run finish'
  assert_equals 3 "$(grep -c . "$(find "$DATA/w1/fix-check" -name '*.excused.md' | sort -V | tail -n 1)")" 'the last check records both excused findings'
  # The version before reads the same record and ignores the ruling.
  assert_equals 1 "$(sed -n 's/^round=//p' "$DATA/w1/fix-ruling")" 'the ruling holds for its round'
  unset FM_SESSION_RUNNER_GH FM_TEST_WORKTREE
  pass "an architect's ruling excuses findings whole or in part for one more check, and refuses what it cannot take"
}

# The fix check reads the build's own diff since the round's base, without what
# merging main brought in (bin/fm-fix-check-lib.sh "THE CHECK").
test_fix_check_reads_the_builds_own_diff() {
  local findings=$TMP_ROOT/findings.md out rc prompt objects
  local pass=$'R1.1: FIXED\nVERDICT: pass'
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls FM_TEST_WORKTREE=$WORKTREE
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  check() { PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$pass FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" fix-check w1; }
  commit() { git -C "$WORKTREE" add -A && git -C "$WORKTREE" commit -q -m "$1"; }
  # big <who> <file> [lines]: a large change of about 57 bytes a line, 5000 lines unless given.
  big() { awk -v n="${3:-5000}" 'BEGIN { for (i = 0; i < n; i++) printf "%s line %06d of a large change, padded out to fill.\n", "'"$1"'", i }' > "$WORKTREE/$2"; }
  # setup: a review with one critical finding, handed over where main is.
  setup() {
    build_done
    printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
    printf '%s\n' one two three four five six seven eight nine ten > "$WORKTREE/shared.txt"
    printf 'first\nsecond\n' > "$WORKTREE/conflict.txt"
    commit 'shared files'
    git -C "$WORKTREE" branch -f main fm/w1
    printf '%s\n' '- critical: resume can double-count a piece' > "$findings"
    review "$findings" --cannot-undo >/dev/null 2>&1
    assert_equals 1 "$(fm_fix_check_round "$STATE" w1)" 'the check is for the review'
    assert_equals "$(git -C "$WORKTREE" rev-parse main)" "$(fm_fix_check_get "$STATE" w1 base)" 'handed over where main is'
  }
  # main_moves: main gets a large change, an edit to a file the build also
  # edits, and an edit that conflicts with the build's.
  main_moves() {
    git -C "$WORKTREE" checkout -q main
    big main big-main.txt
    sed -i.bak 's/^nine$/nine from main/' "$WORKTREE/shared.txt" && rm -f "$WORKTREE/shared.txt.bak"
    printf 'first from main\nsecond\n' > "$WORKTREE/conflict.txt"
    commit 'main moves on'
    git -C "$WORKTREE" checkout -q fm/w1
  }

  setup
  printf 'build-own-change\n' > "$WORKTREE/own.txt"
  sed -i.bak 's/^two$/two from the build/' "$WORKTREE/shared.txt" && rm -f "$WORKTREE/shared.txt.bak"
  printf 'first from the build\nsecond\n' > "$WORKTREE/conflict.txt"
  commit 'the fix'
  main_moves
  if git -C "$WORKTREE" merge -q --no-edit main >/dev/null 2>&1; then fail 'the merge of main did not conflict'; fi
  printf 'first from the build and main\nsecond\n' > "$WORKTREE/conflict.txt"
  commit 'merge main'
  objects=$(git -C "$WORKTREE" count-objects -v | grep -v '^size')
  out=$(check 2>&1); rc=$?
  assert_equals 0 "$rc" "the check runs: $out"
  assert_equals pass "$(fix_state)" 'and passes'
  prompt=$(cat "$FM_TEST_PI_CALLS.prompt")
  assert_contains "$prompt" '+build-own-change' "the build's own new file is in the diff"
  assert_contains "$prompt" '+two from the build' "so is its edit to a file main also changed"
  assert_contains "$prompt" '+first from the build and main' 'and how it resolved the conflict'
  assert_not_contains "$prompt" 'of a large change' "main's large change is left out"
  assert_not_contains "$prompt" '+nine from main' "and so is main's edit to the shared file"
  assert_contains "$prompt" 'without what merging main' 'the heading says what the diff is'
  assert_equals "$objects" "$(git -C "$WORKTREE" count-objects -v | grep -v '^size')" "the task's copy gets no new objects"
  assert_equals '' "$(git -C "$WORKTREE" status --porcelain)" 'and its files are left as they were'

  # The build's own change of about 290 KB, over the old limit and under the new: judged whole.
  setup
  big build big-build.txt
  commit 'a large fix'
  main_moves
  git -C "$WORKTREE" merge -q --no-edit -X ours main >/dev/null 2>&1 || fail 'the merge of main failed'
  out=$(check 2>&1); rc=$?
  assert_equals 0 "$rc" "the check judges a large diff under the limit: $out"
  assert_equals pass "$(fix_state)" 'and passes'
  prompt=$(cat "$FM_TEST_PI_CALLS.prompt")
  assert_contains "$prompt" '+build line 004999 of a large change' 'with its last line in the prompt'

  # The build's own change alone is too large (about 570 KB): an error, not a cut diff.
  setup
  big build big-build.txt 10000
  commit 'a large fix'
  main_moves
  git -C "$WORKTREE" merge -q --no-edit -X ours main >/dev/null 2>&1 || fail 'the merge of main failed'
  out=$(check 2>&1); rc=$?
  assert_equals 1 "$rc" "the check does not judge it: $out"
  assert_equals error "$(fix_state)" 'it ends as an error'
  assert_equals 0 "$(fm_fix_check_get "$STATE" w1 fails)" 'which is no failed fix'
  assert_contains "$(fm_fix_check_get "$STATE" w1 reason)" 'too large to judge whole' 'and says the diff was too large'

  # A branch to tell main's commits by that cannot be read: an error, never the unfiltered diff.
  setup
  printf 'build-own-change\n' > "$WORKTREE/own.txt"
  commit 'the fix'
  main_moves
  git -C "$WORKTREE" merge -q --no-edit -X ours main >/dev/null 2>&1 || fail 'the merge of main failed'
  printf 'base_branch=release\n' >> "$STATE/w1.meta"
  out=$(check 2>&1); rc=$?
  assert_equals 1 "$rc" "the check does not run: $out"
  assert_equals error "$(fix_state)" 'it ends as an error'
  assert_contains "$(fm_fix_check_get "$STATE" w1 reason)" 'could not be told apart' 'and says why'
  unset FM_SESSION_RUNNER_GH FM_TEST_WORKTREE
  pass "the fix check reads the build's own diff, without what merging main brought in, and refuses one it cannot read whole"
}

# The fix check holds the merge bar: FOLLOW-UP never fails it, NOT FIXED fails
# it only with one of the seven cases, and every FOLLOW-UP is
# listed beside the answer (bin/fm-fix-check-lib.sh "THE ANSWER").
test_fix_check_follow_up() {
  local findings=$TMP_ROOT/findings.md out rc list
  local real='R1.1: NOT FIXED - case 1 - steps: resume a run, and a resumed piece is counted twice'
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls FM_TEST_WORKTREE=$WORKTREE
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  check() { PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$1 FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" fix-check w1; }
  # setup: a review with two critical findings, and a pushed fix.
  setup() {
    build_done
    printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
    printf '%s\n' '- critical: resume can double-count a piece' '- critical: a timed-out write keeps its reservation' > "$findings"
    review "$findings" --cannot-undo >/dev/null 2>&1
    printf 'the fix\n' > "$WORKTREE/fix.txt"
    git -C "$WORKTREE" add -A && git -C "$WORKTREE" commit -q -m 'the fix'
  }
  # follow_list: the follow-up list of the latest check.
  follow_list() { cat "$(find "$DATA/w1/fix-check" -name '*.follow-up.md' | sort -V | tail -n 1)" 2>/dev/null; }

  # A FOLLOW-UP passes, and is listed for the follow-up issue.
  setup
  out=$(check $'R1.1: FIXED\nR1.2: FOLLOW-UP - only when the disk is full\nVERDICT: pass' 2>&1); rc=$?
  assert_equals 0 "$rc" "a FOLLOW-UP passes: $out"
  assert_equals pass "$(fix_state)" 'the check passes'
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" '6. show a check as passed when it failed or never ran' 'the reviewer is given the seven cases'
  list=$(follow_list)
  assert_contains "$list" '- R1.2: a timed-out write keeps its reservation (follow-up: only when the disk is full)' 'the FOLLOW-UP is listed with its id and reason'
  assert_not_contains "$list" 'R1.1' 'a FIXED finding is not'
  assert_contains "$out" "follow-up(s) for the follow-up issue are listed in $DATA/w1/fix-check/1.follow-up.md" 'the pass names the list'

  # A NOT FIXED with its case and steps fails, as before.
  setup
  out=$(check "$real"$'\nR1.2: FIXED\nVERDICT: fail' 2>&1); rc=$?
  assert_equals 0 "$rc" "a failed fix is not an error: $out"
  assert_equals stopped "$(fix_state)" 'a proper NOT FIXED fails the check'
  assert_equals 1 "$(fm_fix_check_get "$STATE" w1 fails)" 'and counts as a failed fix'
  assert_contains "$(wakes)" 'F1.1. resume can double-count a piece (not fixed: case 1 - steps: resume a run, and a resumed piece is counted twice)' 'the stop names the open finding'
  assert_not_contains "$out" 'follow-up' 'with no follow-up, none is named'

  # A NOT FIXED without a case is a FOLLOW-UP.
  setup
  out=$(check $'R1.1: NOT FIXED - a rare restart may count twice\nR1.2: FIXED\nVERDICT: fail' 2>&1); rc=$?
  assert_equals 0 "$rc" "it passes: $out"
  assert_equals pass "$(fix_state)" 'it does not fail the check, though the last line said fail'
  assert_equals 0 "$(fm_fix_check_get "$STATE" w1 fails)" 'nor count as a failed fix'
  assert_contains "$(follow_list)" '- R1.1: resume can double-count a piece (follow-up: given as NOT FIXED without one of the seven cases: a rare restart may count twice)' 'it is listed, its words kept'

  # One that names its case in other words than the asked shape still fails;
  # a case with no words after it cannot be read.
  setup
  out=$(check $'R1.1: NOT FIXED - case 5 - steps:\nR1.2: FIXED\nVERDICT: fail' 2>&1); rc=$?
  assert_equals error "$(fix_state)" "a case with no words after it is an error: $out"
  out=$(check $'R1.1: NOT FIXED - Case 1: resume a run, counted twice\nR1.2: NOT FIXED - case 5 - a write may hang\nVERDICT: fail' 2>&1); rc=$?
  assert_equals 0 "$rc" "a failed fix is not an error: $out"
  assert_equals stopped "$(fix_state)" 'a named case fails the check'
  assert_contains "$(wakes)" '(not fixed: Case 1: resume a run, counted twice); F1.2.' 'the stop names the first'
  assert_contains "$(wakes)" '(not fixed: case 5 - a write may hang)' 'and the second'

  # One real NOT FIXED beside a FOLLOW-UP fails; the FOLLOW-UP is still listed.
  setup
  out=$(check "$real"$'\nR1.2: FOLLOW-UP - only when the disk is full\nVERDICT: fail' 2>&1); rc=$?
  assert_equals 0 "$rc" "a failed fix is not an error: $out"
  assert_equals stopped "$(fix_state)" 'the real NOT FIXED fails the check'
  assert_contains "$(wakes)" 'F1.1. resume can double-count a piece' 'the stop names it'
  assert_not_contains "$(wakes)" 'F1.2' 'the FOLLOW-UP does not'
  assert_contains "$(follow_list)" '- R1.2: a timed-out write keeps its reservation (follow-up: only when the disk is full)' 'the FOLLOW-UP is listed'
  assert_contains "$out" "follow-up(s) for the follow-up issue are listed in $DATA/w1/fix-check/1.follow-up.md" 'the failure names the list'

  # A missing finding line, or a last line that disagrees for no demoted NOT FIXED, is an error.
  setup
  out=$(check $'R1.2: FOLLOW-UP - only when the disk is full\nVERDICT: pass' 2>&1); rc=$?
  assert_equals 1 "$rc" "a missing line is no pass: $out"
  assert_equals error "$(fix_state)" 'it is an error'
  assert_equals 0 "$(fm_fix_check_get "$STATE" w1 fails)" 'and no failed fix'
  out=$(check $'R1.1: FIXED\nR1.2: FOLLOW-UP - only when the disk is full\nVERDICT: fail' 2>&1); rc=$?
  assert_equals 1 "$rc" "a last line that disagrees is no pass: $out"
  assert_equals error "$(fix_state)" 'it is an error too'
  unset FM_SESSION_RUNNER_GH FM_TEST_WORKTREE
  pass 'the fix check fails only on a NOT FIXED that names its case, and lists every FOLLOW-UP'
}

# A ruling holds only for the round and base it was given for.
test_fix_check_ruling_stays_with_its_round() {
  local findings=$TMP_ROOT/findings.md ruling=$TMP_ROOT/ruling.md out
  local both=$'R1.1: FIXED\nR1.2: NOT FIXED - case 5 - steps: a write times out; no timeout\nVERDICT: fail'
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls FM_TEST_WORKTREE=$WORKTREE
  build_done
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  printf '%s\n' '- critical: resume can double-count a piece' '- critical: a timed-out write' > "$findings"
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$findings" --cannot-undo >/dev/null 2>&1
  printf '%s\n' 'Ruling: https://example.test/c/1' 'R1.2 | settled abc123 | whole | fixed elsewhere' > "$ruling"
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" fix-ruling w1 "$ruling" >/dev/null 2>&1
  # A later round's record (another base) ignores it and checks everything.
  fm_fix_check_set "$STATE" w1 base="$(git -C "$WORKTREE" rev-parse fm/w1~1)"
  FM_TEST_NEXT_START=$((T0 + 5 * HOUR))
  run_task $((T0 + 5 * HOUR)) >/dev/null
  progress 'fixes' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 1' '- [x] R1.1. critical: a' '- [x] R1.2. critical: b'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 6 * HOUR)) >> "$STATE/w1.status"
  idle_at $((T0 + 6 * HOUR))
  out=$(PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$both run_task $((T0 + 6 * HOUR + 60)))
  assert_equals fix-check "$out" 'the check starts'
  wait_fix_state stopped
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R1.2: a timed-out write' 'the finding the old ruling named is judged'
  assert_contains "$(wakes)" 'F1.2. a timed-out write (not fixed: case 5 - steps: a write times out; no timeout)' 'and reported open'
  assert_not_contains "$(wakes)" 'Excused' 'nothing is reported excused'
  unset FM_SESSION_RUNNER_GH FM_TEST_WORKTREE
  pass 'a ruling does not carry over to another round or base'
}

# One task can open several pull requests, and each has its own review.
test_each_pull_request_has_its_own_review() {
  local out rc findings=$TMP_ROOT/findings.md first=https://github.com/acme/widgets/pull/1 second=https://github.com/acme/widgets/pull/2
  export FM_TEST_WORKTREE=$WORKTREE FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  # opens <hour> <pull request>: the build reports it done and firstmate records it.
  opens() {
    sed -i.bak '/^pr=/d' "$STATE/w1.meta"
    printf 'pr=%s\n' "$2" >> "$STATE/w1.meta"
    printf 'done [at=%s]: PR %s\n' $((T0 + $1 * HOUR)) "$2" >> "$STATE/w1.status"
    idle_at $((T0 + $1 * HOUR))
  }
  build_done
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  printf '%s\n' '- critical: resume can double-count a piece' > "$findings"
  opens 3 "$first"
  out=$(review "$findings" --cannot-undo 2>&1) || fail "the first pull request's review was refused: $out"
  fm_fix_check_set "$STATE" w1 state=stopped fails=1
  opens 4 "$second"
  printf '%s\n' '- critical: the sweep loses a file' > "$findings"
  out=$(review "$findings" --cannot-undo 2>&1); rc=$?
  assert_equals 0 "$rc" "the second pull request's only review is taken: $out"
  FM_TEST_NEXT_START=$((T0 + 5 * HOUR))
  assert_equals relaunched "$(run_task $((T0 + 5 * HOUR)))" 'its serious finding goes to a fresh session'
  assert_contains "$(last_call)" "found the problems listed in $DATA/w1/review-2.md" 'which is pointed at it'
  assert_contains "$(cat "$DATA/w1/review-2.md")" '- [ ] R2.1. critical: the sweep loses a file' 'on its own checklist'
  progress 'fixes' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 2' '- [x] R2.1. critical: lost file'
  opens 6 "$second"
  assert_equals fix-check "$(PATH="$FIX_GH_BIN:$STANDIN_BIN:$PATH" FM_TEST_GAPS=$'R2.1: FIXED\nVERDICT: pass' run_task $((T0 + 6 * HOUR + 60)))" 'it gets a fix check'
  wait_fix_state pass
  assert_contains "$(cat "$FM_TEST_PI_CALLS.prompt")" 'R2.1: the sweep loses a file' 'of its own finding'
  assert_equals stopped "$(sed -n 's/^state=//p' "$(fm_fix_check_record "$STATE" w1 "$first")")" "and the first one's fix check is left as it was"
  assert_equals finished "$(run_task $((T0 + 6 * HOUR + 120)))" 'the run finishes on its own check'
  out=$(review "$findings" 2>&1) && fail 'a second review of the same pull request was taken'
  assert_contains "$out" "$second has had its one review" 'and the refusal names it'
  # A review recorded before it named its pull request.
  build_done
  sed -i.bak '/^pr=/d' "$STATE/w1.meta"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  printf '# Review round 1 of w1\n' > "$DATA/w1/review-1.md"
  fm_session_runner_set "$STATE" w1 round=1
  review "$findings" >/dev/null 2>&1 && fail "an old review was not taken as of the task's only pull request"
  opens 3 "$second"
  out=$(review "$findings" 2>&1) || fail "an old review that names none refused another pull request's: $out"
  unset FM_TEST_WORKTREE
  pass 'each pull request of a task has its own review, whose serious finding reaches the builder, and its own fix check'
}

test_follow_ups_without_a_spec_link() {
  local out rc findings=$TMP_ROOT/findings.md
  reset
  : > "$FM_TEST_GH_CALLS"
  : > "$FM_TEST_GH_CALLS.n"
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi
  session_one
  printf 'done [at=%s]: PR https://example.test/pr/4\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  run_task $((T0 + HOUR + 300)) >/dev/null
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  printf '%s\n' '- a nit' '- a stricter test' > "$findings"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 1 "$rc" 'follow-ups with nowhere to go are refused'
  assert_contains "$out" 'neither a spec link nor a GitHub pull request says where' 'and says why'
  [ ! -e "$DATA/w1/review-1.md" ] || fail 'a refused review was recorded'
  printf 'pr=https://github.com/acme/tools/pull/4\n' >> "$STATE/w1.meta"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 0 "$rc" "the pull request's own repository takes them"$'\n'"$out"
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" 'issue create -R acme/tools --title Follow-ups: the review of tools pull request 4' 'as its follow-up issue'
  assert_equals 1 "$(wc -l < "$FM_TEST_GH_CALLS.n" | tr -d ' ')" 'one issue for both'
  assert_contains "$out" 'round 1: nothing to fix; 2 finding(s) filed as follow-ups' 'and a review with nothing critical starts no session'
  assert_equals finished "$(rec outcome)" 'the run stays finished'
  unset FM_SESSION_RUNNER_GH
  pass "without a spec link, a review's follow-ups go to the pull request's own repository"
}

test_spec_build_opt_in() {
  reset
  session_one
  { printf "# Task\nBuild shape: session by session — long: x\n"; } > "$DATA/w1/launch-brief.md"
  assert_equals unscaffolded "$(run_task $((T0 + HOUR + 300)))" 'a spec asking for it in a brief without the section is not run'
  assert_contains "$(wakes)" 'was made without bin/fm-brief.sh --spec-build' 'firstmate is told'
  assert_equals unscaffolded "$(run_task $((T0 + HOUR + 400)))" 'once'
  assert_equals 1 "$(wakes | wc -l | tr -d ' ')" 'with one wake'
  planned_brief
  assert_equals relaunched "$(run_task $((T0 + HOUR + 500)))" 'rescaffolded, it runs'
  reset
  session_one
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1; } > "$DATA/w1/launch-brief.md"
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'a one-session spec build is not run session by session'
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1 forced; } > "$DATA/w1/launch-brief.md"
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'a spec build forced session by session against a one-session spec runs as one conversation'
  assert_absent "$(_fm_sr_rec "$STATE" w1)" 'with no run record'
  assert_equals 0 "$(wakes | grep -c . | tr -d ' ')" 'no wake'
  assert_equals 0 "$(relaunches)" 'and no session started'
  { printf '# Task\n> Build shape: one session — small\n%s\n' "$FM_SESSION_RUNNER_LINE"; } > "$DATA/w1/launch-brief.md"
  assert_equals one-session "$(run_task $((T0 + HOUR + 400)))" 'a legacy brief forced against a one-session spec still stops at once'
  reset
  session_one
  { printf '# Task\n> Build shape: session by session — x\n> Models: plan opus\n'; fm_session_runner_brief_section fm/w1; } > "$DATA/w1/launch-brief.md"
  assert_equals spec-unreadable "$(run_task $((T0 + HOUR + 300)))" 'an unreadable Models line stops the run'
  assert_contains "$(wakes)" 'the Models line cannot be read' 'naming the line'
  pass 'spec builds opt in by their Build shape'
}

test_one_session_spec_gives_one_set_of_instructions() {
  local brief cut
  brief=$(printf '# Task\nx\n\n'; fm_session_runner_brief_section fm/w1 forced; printf '# Definition of done\nopen the PR\n')
  cut=$(printf '%s\n' "$brief" | fm_session_runner_brief_cut one-session)
  assert_contains "$cut" "$FM_SESSION_RUNNER_SPEC_LINE" 'a one-session cut keeps the spec build marker'
  assert_contains "$cut" '## Notes' 'its notes'
  assert_contains "$cut" '# Definition of done' 'and the rest of the brief'
  assert_not_contains "$cut" "$FM_SESSION_RUNNER_LINE" 'without the forced line'
  assert_not_contains "$cut" '## Session by session' 'the session part'
  assert_not_contains "$cut" 'Your first session only plans' 'or its planning stop'
  assert_not_contains "$cut" '## Climb build' 'or the climb part'
  cut=$(printf '%s\n' "$brief" | fm_session_runner_brief_cut session-by-session)
  assert_contains "$cut" "$FM_SESSION_RUNNER_LINE" 'a session-by-session cut keeps the forced line'
  assert_contains "$cut" 'Your first session only plans' 'and the session part'
  assert_not_contains "$cut" '## Climb build' 'without the climb part'
  cut=$(printf '%s\n' "$brief" | fm_session_runner_brief_cut climb)
  assert_contains "$cut" '## Session by session' 'a climb keeps every part'
  assert_contains "$cut" '## Climb build' 'with its own'
  cut=$(printf '%s\n' "$FM_SESSION_RUNNER_LINE" '# Task' | fm_session_runner_brief_cut one-session)
  assert_contains "$cut" "$FM_SESSION_RUNNER_LINE" 'a forced line outside the spec build section is left alone'
  pass 'a one-session spec build launches with one set of instructions'
}

test_run_under_way_keeps_its_checks_when_the_spec_says_one_session() {
  local copy
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  issue 'one session — small now'
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a planned run whose spec now says one session is held, not made one conversation'
  assert_contains "$(status_lines)" 'needs-decision [key=spec-shape] [on=architect]' 'on the changed Build shape'
  assert_equals 1 "$(grep -c 'needs-decision \[key=spec-shape\]' "$STATE/w1.status")" 'asked once'
  assert_equals held "$(run_task $((T0 + HOUR + 400)))" 'and stays held'
  assert_equals 1 "$(grep -c 'needs-decision \[key=spec-shape\]' "$STATE/w1.status")" 'still asked once'
  assert_equals 0 "$(relaunches)" 'starting no session'
  # Even once a one-session copy is current, the run keeps its route.
  copy="$DATA/w1/spec/099.md"
  printf 'Build shape: one session — small now\n' > "$copy"
  fm_spec_snapshot_set_current "$DATA" w1 "$copy"
  assert_not_equals skip "$(run_task $((T0 + HOUR + 500)))" 'a run under way is never quietly skipped'
  pass 'a session-by-session run under way keeps its spec checks when the spec turns to one session'
}

# --- the opt-in fleet activity ledger (docs/fleet-ledger.md) ------------------

# ledger_on: turn this home's ledger on for one case, empty, with w1 on a spec.
ledger_on() {
  rm -f "$STATE/fleet-ledger.jsonl" "$STATE"/.w1.fleet-ledger-*
  : > "$CONFIG/fleet-ledger"
  printf 'spec=acme/widgets#77\n' >> "$STATE/w1.meta"
}
ledger_off() { rm -f "$CONFIG/fleet-ledger" "$STATE/fleet-ledger.jsonl" "$STATE"/.w1.fleet-ledger-*; }
ledger_rows() { jq -c "$1" "$STATE/fleet-ledger.jsonl" 2>/dev/null; }  # <jq filter>
ledger_capture() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-fleet-ledger.sh" capture; }
checklist_time() { git -C "$WORKTREE" log -1 --format=%ct fm/w1 -- PROGRESS.md; }
# The issue tracker stand-in these cases file bugs with, and its empty call log.
ledger_tracker() {
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls
  cat > "$FM_SESSION_RUNNER_GH" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_CALLS"
printf 'created: https://github.com/acme/widgets/issues/9\n'
SH
  chmod +x "$FM_SESSION_RUNNER_GH"
  : > "$FM_TEST_GH_CALLS"
  : > "$FM_TEST_GH_CALLS.n"
}

test_ledger_records_phases_progress_step_up_and_stop() {
  local planned_at passed_at rows
  MODEL0=claude-opus-5-5
  reset
  ledger_on
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  planned_at=$(checklist_time)
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  passed_at=$(checklist_time)
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  next_session 4 ''
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 300)))" 'the stuck item moves up a model'
  next_session 5 ''
  assert_equals no-progress "$(run_task $((T0 + 5 * HOUR + 300)))" 'and the build stops when it fails there too'
  assert_equals stopped "$(run_task $((T0 + 5 * HOUR + 400)))" 'a stopped run stays stopped'
  rows=$(ledger_rows 'select(.event != "build.stopped" and .event != "task.waiting") | [.event, .at, .spec] + (del(.v, .ts, .at, .event, .task, .spec) | to_entries | map(.value))')
  assert_equals "$(cat <<EOF
["build.phase",$T0,"acme/widgets#77","plan"]
["build.progress",$planned_at,"acme/widgets#77",0,3]
["build.phase",$((T0 + HOUR + 300)),"acme/widgets#77","build"]
["build.progress",$passed_at,"acme/widgets#77",1,3]
["build.step_up",$((T0 + 4 * HOUR + 300)),"acme/widgets#77","2","claude-sonnet-5-5","claude-opus-5-5"]
EOF
)" "$rows" 'the phases, the items passing, and the step-up, each with its own time'
  assert_contains "$(ledger_rows 'select(.event == "build.stopped") | [.spec, .reason]')" \
    '["acme/widgets#77","three sessions finished nothing: sessions 3, 4 and 5; items 2,3 still failing' 'the stop gives its reason'
  assert_equals "$(printf '%s\n' '["fm:run","architect"]' '["fm:run","firstmate"]')" "$(ledger_rows 'select(.event == "task.waiting") | [.key, .on]')" \
    'and opens one wait on the architect, moved to firstmate when no question can be sent, not one per pass'
  jq -e -s 'all(.[]; .v == 2 and (.ts | type) == "number" and .task == "w1")' "$STATE/fleet-ledger.jsonl" >/dev/null \
    || fail "every record carries v 2, ts, and its task: $(cat "$STATE/fleet-ledger.jsonl")"
  # Firstmate lets the run go on, as by emptying its count of empty sessions.
  fm_session_runner_set "$STATE" w1 outcome=running reason= idle_streak=0 empty_sessions=
  run_task $((T0 + 5 * HOUR + 500)) >/dev/null
  assert_equals '["fm:run",null]' "$(ledger_rows 'select(.event == "task.waiting") | [.key, .on]' | tail -n 1)" \
    'a run that goes on closes the wait'
  ledger_off
  MODEL0=
  pass 'ledger on: the plan and build phases, items passing, a step-up, and a stop with its wait are recorded'
}

test_ledger_records_quick_checks_and_the_review() {
  local out rc i findings=$TMP_ROOT/findings.md
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  reset
  ledger_on
  ledger_tracker
  : > "$FM_TEST_PI_CALLS"
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}' \
    > "$CONFIG/crew-dispatch.json"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  i=0
  while [ -z "$(ledger_rows 'select(.event == "check.done")')" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals "$(printf '%s\n' '["check.started","acme/widgets#77",2,"1"]' '["check.done","acme/widgets#77",2,"1","clear"]')" \
    "$(ledger_rows 'select(.event | startswith("check.")) | [.event, .spec, .session, .item] + (if .status then [.status] else [] end)')" \
    'a quick check is recorded when it starts and when it ends, with its result'
  assert_equals true "$(ledger_rows 'select(.event | startswith("check.")) | .at' | jq -s '.[0] <= .[1]')" 'each at its own time'
  # The critical finding is fixed, the other filed; a fresh done line ends the review.
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 3 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 3 * HOUR))
  printf '%s\n' '- critical: a half piece is marked whole' '- the sweep log names the wrong bucket' > "$findings"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 0 "$rc" "round 1 is taken: $out"
  FM_TEST_NEXT_START=$((T0 + 4 * HOUR))
  run_task $((T0 + 4 * HOUR)) >/dev/null
  progress 'R1' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '## Review round 1' '- [x] R1.1. half piece'
  printf 'done [at=%s]: PR https://example.test/pr/3 (round 1 fixed)\n' $((T0 + 5 * HOUR)) >> "$STATE/w1.status"
  ledger_capture
  idle_at $((T0 + 5 * HOUR))
  run_task $((T0 + 5 * HOUR + 60)) >/dev/null
  assert_equals "$(cat <<EOF
["review.findings","acme/widgets#77",1,1,1,0]
["review.done","acme/widgets#77",1,$((T0 + 5 * HOUR))]
EOF
)" "$(ledger_rows 'select(.event | startswith("review.")) | [.event, .spec, .round] + (if .event == "review.done" then [.at] else [.to_fix, .filed, .partial] end)')" \
    "its findings are recorded, and it is done at its done line's own time"
  assert_equals 1 "$(ledger_rows 'select(.event == "task.status" and .state == "done" and .at == '$((T0 + 3 * HOUR))')' | wc -l | tr -d ' ')" \
    "the build's own done line is recorded once and ends no round"
  # A review with nothing to fix is done at once.
  build_done
  ledger_on
  printf '%s\n' '- a typo in a log line' > "$findings"
  review "$findings" >/dev/null 2>&1
  assert_equals '[["review.findings",1,0,1],["review.done",1,null,null]]' \
    "$(ledger_rows 'select(.event | startswith("review.")) | [.event, .round, .to_fix, .filed]' | jq -sc .)" \
    'a review that only files follow-ups is recorded with its findings and done at once'
  ledger_off
  unset FM_SESSION_RUNNER_GH
  pass 'ledger on: quick checks, review findings, and a review done are recorded'
}

test_ledger_follows_a_one_conversation_spec_build() {
  local out rc first second findings=$TMP_ROOT/findings.md
  review() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" review w1 "$@"; }
  reset
  ledger_on
  ledger_tracker
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1; } > "$DATA/w1/launch-brief.md"
  progress 'plan' '- [ ] 1. pieces' '- [ ] 2. resume'
  first=$(checklist_time)
  assert_equals skip "$(run_task $((T0 + 600)))" 'the runner does not drive a one-conversation spec build'
  assert_equals skip "$(run_task $((T0 + 660)))" 'at any pass'
  progress 'item 1' '- [x] 1. pieces' '- [ ] 2. resume'
  git -C "$WORKTREE" commit -q --allow-empty -m 'unrelated work'
  second=$(checklist_time)
  run_task $((T0 + 720)) >/dev/null
  assert_equals "$(printf '["build.progress",%s,"acme/widgets#77",0,2]\n["build.progress",%s,"acme/widgets#77",1,2]\n' "$first" "$second")" \
    "$(ledger_rows '[.event, .at, .spec, .passing, .total]')" \
    "its items passing are recorded as its committed checklist changes, timed by the checklist's commit, once each"
  [ ! -e "$STATE/w1.session-runner" ] || fail 'following its checklist started a session-by-session run'
  # Its review is recorded by the same command; firstmate sends the checklist.
  printf '%s\n' '- critical: the retry never stops' '- a log line is noisy' > "$findings"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 1 "$rc" 'a round cannot start before the build is done'
  assert_contains "$out" 'has not finished its build' 'and says why'
  printf 'done [at=%s]: PR https://example.test/pr/5\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 0 "$rc" "round 1 is recorded: $out"
  assert_contains "$out" 'round 1: 1 finding(s) to fix, recorded for w1, which is not run session by session, so send them to its worker' \
    'firstmate is told to send the findings'
  assert_contains "$(cat "$DATA/w1/review-1.md")" '- [ ] R1.1. critical: the retry never stops' 'the checklist is written'
  [ ! -e "$STATE/w1.session-runner" ] || fail 'recording a round started a session-by-session run'
  printf 'done [at=%s]: PR https://example.test/pr/5 (review fixed)\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  ledger_capture
  assert_contains "$(cat "$FM_TEST_GH_CALLS")" 'issue create -R acme/widgets --title Follow-ups: the review of w1' \
    "its other finding is filed on the tracker of the spec the task record names"
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 1 "$rc" 'a second review is refused'
  assert_equals '["review.findings",1,1,1]' "$(ledger_rows 'select(.event == "review.findings") | [.event, .round, .to_fix, .filed]')" 'its review is in the ledger'
  # A build that is not a spec build keeps the refusal.
  printf '# Task\nNo spec build here.\n' > "$DATA/w1/launch-brief.md"
  rm -f "$DATA/w1"/review-*.md
  out=$(review "$findings" 2>&1); rc=$?
  assert_equals 1 "$rc" 'an ordinary task takes no review round'
  assert_contains "$out" 'is not a session-by-session build' 'and says why'
  ledger_off
  unset FM_SESSION_RUNNER_GH
  pass 'ledger on: a one-conversation spec build has its items passing and its review recorded'
}

# commit_at <epoch> <message>: an empty commit on the task's branch, timed at <epoch>.
commit_at() {
  GIT_COMMITTER_DATE="@$1" GIT_AUTHOR_DATE="@$1" git -C "$WORKTREE" commit -q --allow-empty -m "$2"
}
ledger_cli() { FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-fleet-ledger.sh" "$@"; }
run_clears() { ledger_rows 'select(.event == "task.waiting" and .task == "w1" and .key == "fm:run" and .on == null) | .at'; }
# open_waits: each wait of w1 the ledger last recorded open, as "<key> <on>".
open_waits() {
  ledger_rows 'select(.event == "task.waiting" and .task == "w1") | [.key, .on]' \
    | jq -rs 'reduce .[] as $r ({}; .[$r[0]] = $r[1]) | to_entries[] | select(.value != null) | "\(.key) \(.value)"'
}

# worker_gen <gen>: the busy generation a relaunch arms for its replacement.
worker_gen() {
  printf '%s\n' "$1" > "$STATE/w1.busy-gen"
  sed -i.bak "s/^busy_gen=.*/busy_gen=$1/" "$STATE/w1.meta" && rm -f "$STATE/w1.meta.bak"
}
# turn_record <gen> <epoch> <state> <source> <event>: the busy record that generation wrote.
turn_record() { printf 'v1 gen=%s seq=4 state=%s source=%s event=%s ts=%s\n' "$1" "$3" "$4" "$5" "$2" > "$STATE/w1.busy-state"; }

# launch_worker <env-file>: install the task's git hooks and write the git
# environment of the launch its record names, as bin/fm-spawn.sh does. A
# process started under an earlier launch keeps that launch's file.
launch_worker() {
  (
    unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
    "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$STATE/w1.git-hooks" "$WORKTREE" \
      && "$ROOT/bin/fm-git-strip-ai-trailers.sh" env-file "$STATE/w1.git-hooks" "$1" "$(fm_meta_get "$STATE/w1.meta" spawn_gen)" \
      && chmod u+w "$STATE/w1.git-hooks"  # so the fixture can be removed
  ) || fail 'could not install the launch git hooks'
}
# commit_as <env-file> <epoch> <message>: a commit made by a process of that launch.
commit_as() {
  (
    unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
    # shellcheck source=/dev/null
    . "$1"
    commit_at "$2" "$3"
  ) || fail "could not commit: $3"
}

test_replacement_turn_never_vouches_for_old_worker_writes() {
  local old=$TMP_ROOT/old-launch.sh new=$TMP_ROOT/new-launch.sh old_gen
  reset
  ledger_on
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1 forced; } > "$DATA/w1/launch-brief.md"
  old_gen=$(fm_meta_get "$STATE/w1.meta" spawn_gen)
  launch_worker "$old"
  commit_as "$old" $((T0 + 30)) 'start'
  fm_session_runner_set "$STATE" w1 session=1 "started=$T0" base=- "gen=$old_gen" "first=$T0" open=1 outcome=running planned=1 phase=plan
  FM_TEST_NEXT_START=$((T0 + 1000)) "$CONTROL" w1 relaunch >/dev/null
  worker_gen g2
  launch_worker "$new"
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 1100))
  fm_session_runner_set "$STATE" w1 stop_kind=shape
  # A leftover child of the old worker writes, then the replacement ends a normal turn that did no work.
  printf 'working [at=%s]: late report from the old worker\n' $((T0 + 1200)) >> "$STATE/w1.status"
  turn_record g2 $((T0 + 1210)) idle claude-hook stop
  run_task $((T0 + 1220)) >/dev/null
  assert_equals '' "$(run_clears)" "a stale status line is not the replacement's work"
  commit_as "$old" $((T0 + 1250)) 'late commit from the old worker'
  assert_equals "$old_gen" "$(tail -n 1 "$STATE/w1.git-hooks/fm-worker-commits" 2>/dev/null | cut -d' ' -f1)" 'the late commit is recorded under the old launch'
  turn_record g2 $((T0 + 1300)) idle claude-hook stop
  run_task $((T0 + 1310)) >/dev/null
  assert_equals '' "$(run_clears)" "nor is a stale commit the replacement's work"
  commit_at $((T0 + 1350)) 'a commit no launch claims'
  turn_record g2 $((T0 + 1360)) idle claude-hook stop
  run_task $((T0 + 1370)) >/dev/null
  assert_equals '' "$(run_clears)" 'a commit with no recorded writer clears nothing'
  # A commit the replacement made that is not on the task's branch is not its progress either.
  git -C "$WORKTREE" checkout -q -b side
  commit_as "$new" $((T0 + 1380)) 'side work'
  git -C "$WORKTREE" checkout -q fm/w1
  turn_record g2 $((T0 + 1390)) idle claude-hook stop
  run_task $((T0 + 1395)) >/dev/null
  assert_equals '' "$(run_clears)" "nor does work off the task's branch"
  commit_as "$new" $((T0 + 1400)) 'the replacement works'
  turn_record g2 $((T0 + 1450)) idle claude-hook stop
  run_task $((T0 + 1460)) >/dev/null
  run_task $((T0 + 1470)) >/dev/null
  assert_equals $((T0 + 1450)) "$(run_clears)" "the replacement's own commit clears the wait once"
  ledger_off
  pass "ledger on: a replacement's turn never vouches for an old worker's writes"
}

test_interrupted_command_code_run_leaves_the_wait_open() {
  local env_file=$TMP_ROOT/commandcode-launch.sh
  reset commandcode
  ledger_on
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1 forced; } > "$DATA/w1/launch-brief.md"
  launch_worker "$env_file"
  fm_session_runner_set "$STATE" w1 session=1 "started=$T0" base=- "gen=s$T0.1.1" "first=$T0" open=1 outcome=running planned=1 phase=plan
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 100))
  fm_session_runner_set "$STATE" w1 stop_kind=shape
  commit_as "$env_file" $((T0 + 200)) 'work before the interrupt'
  # The Command Code mod posts this same record for an interrupted run and a finished one.
  turn_record g1 $((T0 + 300)) idle commandcode-mod run-end
  run_task $((T0 + 310)) >/dev/null
  assert_equals '' "$(run_clears)" 'a run that may have been interrupted clears nothing'
  ledger_off
  pass 'ledger on: an interrupted Command Code run leaves the wait open'
}

test_late_old_worker_writes_never_clear_a_newer_wait() {
  local bad new=$TMP_ROOT/new-launch.sh
  reset
  ledger_on
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1 forced; } > "$DATA/w1/launch-brief.md"
  commit_at $((T0 + 30)) 'start'
  fm_session_runner_set "$STATE" w1 session=1 "started=$T0" base=- "gen=s$T0.1.1" "first=$T0" open=1 outcome=running planned=1 phase=plan
  FM_TEST_NEXT_START=$((T0 + 1000)) "$CONTROL" w1 relaunch >/dev/null
  worker_gen g2
  launch_worker "$new"
  turn_record g2 $((T0 + 1001)) busy claude-hook user-prompt-submit
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 1100))
  fm_session_runner_set "$STATE" w1 stop_kind=shape
  # The old worker writes after the replacement's launch and after the newer stop.
  printf 'working [at=%s]: late report from the old worker\n' $((T0 + 1200)) >> "$STATE/w1.status"
  run_task $((T0 + 1210)) >/dev/null
  assert_equals '' "$(run_clears)" 'a late old-worker status line clears nothing'
  commit_at $((T0 + 1250)) 'late commit from the old worker'
  run_task $((T0 + 1260)) >/dev/null
  assert_equals '' "$(run_clears)" 'nor does its late commit'
  # Records that do not show a turn the replacement finished after its own work.
  commit_as "$new" $((T0 + 1260)) 'the replacement works'
  for bad in \
    "g1 $((T0 + 1300)) idle claude-hook stop" \
    "g2 $((T0 + 1050)) idle claude-hook stop" \
    "g2 $((T0 + 1150)) idle claude-hook stop" \
    "g2 $((T0 + 1300)) busy claude-hook user-prompt-submit" \
    "g2 $((T0 + 1300)) idle claude-hook stop-failure" \
    "g2 $((T0 + 1300)) idle claude-hook session-end" \
    "g2 $((T0 + 1300)) idle fm-interrupt interrupt" \
    "g2 $((T0 + 1300)) idle pi-ext agent-settled"; do
    # shellcheck disable=SC2086 # each row is turn_record's arguments
    turn_record $bad
    run_task $((T0 + 1400)) >/dev/null
    assert_equals '' "$(run_clears)" "no clear on the record: $bad"
  done
  turn_record g2 $((T0 + 1300)) idle claude-hook stop
  sed -i.bak '/^busy_gen=/d' "$STATE/w1.meta" && rm -f "$STATE/w1.meta.bak"
  run_task $((T0 + 1400)) >/dev/null
  assert_equals '' "$(run_clears)" 'a task record naming no generation leaves the wait open'
  printf 'busy_gen=g2\n' >> "$STATE/w1.meta"
  # The replacement reports, commits and finishes its turn.
  printf 'working [at=%s]: item done\n' $((T0 + 1500)) >> "$STATE/w1.status"
  commit_as "$new" $((T0 + 1550)) 'the replacement works on'
  turn_record g2 $((T0 + 1600)) idle claude-hook stop
  run_task $((T0 + 1610)) >/dev/null
  run_task $((T0 + 1620)) >/dev/null
  assert_equals $((T0 + 1600)) "$(run_clears)" "the replacement's own finished turn clears the wait once"
  # A turn without work, then work without a turn after it, leave the next stop's wait open.
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 1700))
  fm_session_runner_set "$STATE" w1 stop_kind=shape
  turn_record g2 $((T0 + 1800)) idle claude-hook stop
  run_task $((T0 + 1810)) >/dev/null
  commit_as "$new" $((T0 + 1900)) 'a commit after that turn ended'
  run_task $((T0 + 1910)) >/dev/null
  assert_equals $((T0 + 1600)) "$(run_clears)" 'a turn with no work in it clears nothing, and later work cannot join it'
  ledger_off
  pass "ledger on: a late old-worker write never clears a newer stop's wait"
}

test_shape_stop_wait_clears_once_the_same_job_recovers() {
  local calls old=$TMP_ROOT/old-launch.sh new=$TMP_ROOT/new-launch.sh
  # A shape stop recorded before the stop carried its time: the run record
  # holds only the reason, and the ledger its build.stopped row and fm:run wait.
  reset
  ledger_on
  { printf '# Task\n> Build shape: one session — small\n'; fm_session_runner_brief_section fm/w1 forced; } > "$DATA/w1/launch-brief.md"
  launch_worker "$old"
  commit_as "$old" $((T0 + 30)) 'start'
  fm_session_runner_set "$STATE" w1 session=1 "started=$T0" base=- "gen=s$T0.1.1" "first=$T0" open=1 outcome=running planned=1 phase=plan
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 120))
  fm_session_runner_set "$STATE" w1 stop_at=
  # Waits of their own, which the recovery must leave open.
  ledger_cli waiting w1 fm:hold josh --at $((T0 + 125))
  printf 'needs-decision [key=pick] [at=%s]: which way\n' $((T0 + 130)) >> "$STATE/w1.status"
  ledger_capture
  assert_equals "$(printf 'fm:run firstmate\nfm:hold josh\npick firstmate')" "$(open_waits)" 'the replayed stop, a hold and a decision are open'
  assert_equals skip "$(run_task $((T0 + 200)))" 'its brief now reads as one conversation'
  assert_equals '' "$(run_clears)" 'the event before the stop clears nothing'
  # A failed relaunch: the launch is unchanged and the job has done nothing new.
  : > "$CALLS"
  FM_TEST_RELAUNCH_FAIL=1 "$CONTROL" w1 relaunch >/dev/null 2>&1 && fail 'the failed relaunch stand-in succeeded'
  run_task $((T0 + 300)) >/dev/null
  assert_equals '' "$(run_clears)" 'a failed relaunch clears nothing'
  # A worker of the earlier launch keeps going after the stop, then firstmate relaunches.
  commit_as "$old" $((T0 + 900)) 'stale worker'
  printf 'working [at=%s]: still going\n' $((T0 + 950)) >> "$STATE/w1.status"
  turn_record g1 $((T0 + 960)) idle claude-hook stop
  FM_TEST_NEXT_START=$((T0 + 1000)) "$CONTROL" w1 relaunch >/dev/null
  worker_gen g2
  launch_worker "$new"
  calls=$(relaunches)
  run_task $((T0 + 1010)) >/dev/null
  assert_equals '' "$(run_clears)" "the earlier launch's progress clears nothing"
  # Another job's progress is not this one's.
  printf 'working [at=%s]: other job\n' $((T0 + 1020)) > "$STATE/w2.status"
  ledger_cli waiting w2 fm:run firstmate --at $((T0 + 1015))
  run_task $((T0 + 1030)) >/dev/null
  assert_equals '' "$(run_clears)" "another job's progress clears nothing"
  # The same job, recovered, makes progress.
  commit_as "$new" $((T0 + 1100)) 'recovered work'
  turn_record g2 $((T0 + 1150)) idle claude-hook stop
  run_task $((T0 + 1200)) >/dev/null
  assert_equals $((T0 + 1150)) "$(run_clears)" 'confirmed progress clears the wait once, timed by the turn that made it'
  assert_equals "$(printf 'fm:hold josh\npick firstmate')" "$(open_waits)" 'the hold and the decision stay open'
  assert_equals "fm:run$(printf '\t')firstmate" "$(cut -f1,2 "$STATE/.w2.fleet-ledger-waits")" "the other job's wait stays open"
  assert_equals $((T0 + 120)) "$(rec stop_cleared)" 'the run record names the stop it cleared'
  assert_equals stopped "$(rec outcome)" 'and the run is not restarted'
  # Repeated passes and events, then progress through review, clear nothing more.
  run_task $((T0 + 1300)) >/dev/null
  printf 'working [at=%s]: more\n' $((T0 + 1350)) >> "$STATE/w1.status"
  ledger_capture
  progress 'item 1' '- [x] 1. pieces'
  run_task $((T0 + 1400)) >/dev/null
  printf 'done [at=%s]: PR https://example.test/pr/5\n' $((T0 + 1500)) >> "$STATE/w1.status"
  ledger_capture
  run_task $((T0 + 1600)) >/dev/null
  assert_equals $((T0 + 1150)) "$(run_clears)" 'still one clearing record'
  assert_equals 1 "$(ledger_rows 'select(.task == "w1" and .key == "fm:run" and .on == "firstmate")' | grep -c .)" 'and the stop is never reopened'
  assert_contains "$(ledger_rows 'select(.task == "w1") | .event')" 'build.progress' 'its items passing are recorded after the stop'
  assert_equals "$calls" "$(relaunches)" 'the runner never relaunched the job'
  rm -f "$STATE"/w2.* "$STATE"/.w2.fleet-ledger-*
  # A shape stop made by this runner (a legacy brief forced session by session).
  reset
  ledger_on
  printf '# Task\n> Build shape: one session — small\n%s\n' "$FM_SESSION_RUNNER_LINE" > "$DATA/w1/launch-brief.md"
  launch_worker "$old"
  commit_as "$old" $((T0 + 30)) 'start'
  assert_equals one-session "$(run_task $((T0 + 120)))" 'a legacy brief still stops on the shape'
  assert_equals shape "$(rec stop_kind)" 'the stop records its kind'
  assert_equals $((T0 + 120)) "$(rec stop_at)" 'and its time'
  assert_equals stopped "$(run_task $((T0 + 200)))" 'it stays stopped'
  assert_equals '' "$(run_clears)" 'with its wait open'
  commit_as "$old" $((T0 + 300)) 'recovered work'
  turn_record g1 $((T0 + 350)) idle claude-hook stop
  assert_equals stopped "$(run_task $((T0 + 400)))" 'progress does not restart the run'
  assert_equals $((T0 + 350)) "$(run_clears)" 'but clears its wait once'
  # A newer stop's wait is not cleared by the progress before it.
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 "$FM_SR_SHAPE_STOP_REASON" $((T0 + 500))
  fm_session_runner_set "$STATE" w1 stop_kind=shape
  run_task $((T0 + 600)) >/dev/null
  assert_equals $((T0 + 350)) "$(run_clears)" 'old progress leaves the newer wait open'
  commit_as "$old" $((T0 + 700)) 'more work'
  turn_record g1 $((T0 + 750)) idle claude-hook stop
  run_task $((T0 + 800)) >/dev/null
  assert_equals "$(printf '%s\n%s' $((T0 + 350)) $((T0 + 750)))" "$(run_clears)" 'its own later progress clears it once'
  # Firstmate's other stops keep their wait, whatever the job does.
  FM_SR_CONFIG=$CONFIG _fm_sr_stop "$STATE" "$DATA" w1 'session 1 stopped with no Done-when checklist in a committed PROGRESS.md on fm/w1' $((T0 + 900))
  commit_as "$old" $((T0 + 1000)) 'work after a real stop'
  turn_record g1 $((T0 + 1050)) idle claude-hook stop
  run_task $((T0 + 1100)) >/dev/null
  assert_equals "$(printf '%s\n%s' $((T0 + 350)) $((T0 + 750)))" "$(run_clears)" 'a real stop is not cleared by progress'
  ledger_off
  pass 'ledger on: a shape stop clears its wait once, after the same job recovers'
}

test_ledger_off_writes_nothing() {
  reset
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_equals '' "$(cd "$STATE" && find . -name '*fleet-ledger*')" 'ledger files with the flag absent'
  pass 'ledger off: a run leaves no ledger file'
}

test_pi_session_reads_pi_usage() {
  local pidir
  reset pi
  sed -i.bak "s#^account=.*#account=$TMP_ROOT/pi-agent#" "$STATE/w1.meta" && rm -f "$STATE/w1.meta.bak"
  pidir="$TMP_ROOT/pi-agent/sessions/--$(printf '%s' "${WORKTREE#/}" | tr '/' '-')--"
  mkdir -p "$pidir" "$DATA/w1/pi-conversations"
  # One call in the live conversation, one in a conversation an earlier
  # fresh-conversation relaunch moved aside, one outside the window.
  printf '{"type":"message","id":"a1","timestamp":"%s","message":{"role":"assistant","responseId":"r1","usage":{"input":100,"output":20,"cacheRead":5000,"cacheWrite":300}}}\n' "$(iso $((T0 + 600)))" > "$pidir/s1.jsonl"
  printf '{"type":"message","id":"b1","timestamp":"%s","message":{"role":"assistant","responseId":"r2","usage":{"input":7,"output":3,"cacheRead":10,"cacheWrite":1}}}\n' "$(iso $((T0 + 900)))" > "$DATA/w1/pi-conversations/1-s0.jsonl"
  printf '{"type":"message","id":"c1","timestamp":"%s","message":{"role":"assistant","responseId":"r3","usage":{"input":999,"output":999,"cacheRead":999,"cacheWrite":999}}}\n' "$(iso $((T0 - HOUR)))" >> "$pidir/s1.jsonl"
  progress 'item 1' '- [x] 1. a' '- [ ] 2. b'
  idle_at $((T0 + HOUR))
  FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a Pi session is closed and the next one started'
  assert_contains "$(last_call)" '--fresh-conversation' 'as a new conversation'
  assert_equals '{"input":107,"output":23,"cache_read":5010,"cache_write":301}' "$(session_json 1 | jq -c .tokens)" \
    "its usage is read from Pi's own records, the conversation moved aside included"
  pass "a Pi session is a new conversation whose usage comes from Pi's records"
}

# --- one spec copy per session, and the standing record ------------------------

# The stand-in for `gh api repos/<owner>/<repo>/issues/<n>`: it answers with the
# issue as $ISSUE_DIR holds it, and fails while $ISSUE_DIR/fail exists.
ISSUE_DIR=$TMP_ROOT/issue
GH_STANDIN=$TMP_ROOT/gh-standin.sh
cat > "$GH_STANDIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_ISSUE_DIR/reads"
[ ! -e "$FM_TEST_ISSUE_DIR/fail" ] || { echo 'HTTP 502' >&2; exit 1; }
jq -n --rawfile body "$FM_TEST_ISSUE_DIR/body" --slurpfile labels "$FM_TEST_ISSUE_DIR/labels" \
  '{number: 7, state: "open", title: "Uploads", labels: ($labels[0] | map({name: .})), body: $body}'
EOF
chmod +x "$GH_STANDIN"
export FM_SPEC_SNAPSHOT_GH=$GH_STANDIN FM_TEST_ISSUE_DIR=$ISSUE_DIR

# issue <build-shape> <models> <item-1-words> [extra-item]: the spec as its
# tracker holds it now, written with the carriage returns GitHub keeps.
issue() {
  mkdir -p "$ISSUE_DIR"
  {
    printf 'Area: uploads\n'
    printf 'Build shape: %s\n' "${1:-session by session — long, vital: three items}"
    printf '%s\n' "${2:-Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium}"
    printf 'Planned: 3 items, 9 sessions, about 5 hours\n\n## Done when\n\n'
    printf '1. %s\n' "${3:-Uploads go in pieces: a test uploads three pieces and reads them back whole.}"
    printf '2. Resume works: a test kills an upload and resumes it.\n'
    printf '3. Sweep: a test sweeps stale pieces.\n'
    [ -z "${4:-}" ] || printf '4. %s\n' "$4"
    printf '\n## Problem Statement\n\nUploads fail on a slow line.\n'
  } | sed 's/$/\r/' > "$ISSUE_DIR/body"
  [ -f "$ISSUE_DIR/labels" ] || printf '["spec", "build"]\n' > "$ISSUE_DIR/labels"
}

spec_reads() { grep -c . "$ISSUE_DIR/reads" 2>/dev/null || true; }
handed_spec() { tail -n 1 "$CALLS.spec"; }
status_lines() { cat "$STATE/w1.status"; }

# spec_task: a spec build of acme/uploads#7 whose brief names the spec without
# pasting it, launched as bin/fm-spawn.sh launches one: with the first copy of
# the spec taken and recorded as the one its session carries.
spec_task() {
  local copy
  reset
  issue
  printf 'spec=acme/uploads#7\n' >> "$STATE/w1.meta"
  {
    printf "# Task\n## Captain's intent\nBuild the uploads spec.\n\n## Firstmate spec\nSpec: acme/uploads#7\n\n"
    fm_session_runner_brief_section fm/w1
  } > "$DATA/w1/launch-brief.md"
  copy=$(fm_spec_snapshot_start "$DATA" w1 'acme/uploads#7') || fail "the first spec copy was refused: $copy"
  fm_spec_snapshot_set_current "$DATA" w1 "$copy"
  : > "$ISSUE_DIR/reads"
}

REVIEW_RULES='{"rules":[{"when":"review","use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}'

test_gap_stays_until_recorded_fixed() {
  local render
  reset
  : > "$FM_TEST_PI_CALLS"
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  printf 'max-idle-sessions=5\n' > "$CONFIG/session-runner"
  planned_brief 'Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium' 'Planned: 3 items, 9 sessions, about 5 hours'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  printf 'def test_three_pieces(): upload(3)\n' > "$WORKTREE/test_pieces.py"
  git -C "$WORKTREE" add test_pieces.py
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS=$'GAPS:\n- the test never reads the pieces back whole\n- nothing checks the order of the pieces' \
    FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1.json"
  # Session 3 ends: its pass takes the finished check's gaps, and session 4 is
  # the first to receive them.
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" 'First fix the open quick-check gaps these instructions list (G1, G2, in items 1, which had passed)' \
    'the session after the check receives both gaps'
  render=$(fm_standing_render "$DATA" w1)
  assert_contains "$render" '- G1 (item 1): the test never reads the pieces back whole' 'the first gap is in what the launch renders'
  assert_contains "$render" '- G2 (item 1): nothing checks the order of the pieces' 'and the second'
  # shellcheck disable=SC2016  # Literal Markdown in the rendered note.
  assert_contains "$render" 'record each fix in `PROGRESS.md` under a `## Quick-check gaps` heading as `- [x] G<n>. <what you did>`' \
    'with how to record a fix'
  # Session 4 fixes one gap and leaves the other: session 5 still gets that one.
  GAP_LINES=$'- [x] G1. the test now reads the pieces back and compares them\n- [ ] G2. not done'
  # This case is about handing gaps over, so the count of empty sessions is
  # kept from stopping the build.
  fm_session_runner_set "$STATE" w1 empty_sessions=
  next_session 4 'one gap fixed' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 4 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" 'First fix the open quick-check gaps these instructions list (G2, in items 1, which had passed)' \
    'the session after it still receives the gap left unfixed'
  render=$(fm_standing_render "$DATA" w1)
  assert_contains "$render" '- G2 (item 1): nothing checks the order of the pieces' 'the unfixed gap is rendered again'
  assert_not_contains "$render" 'G1' 'and the gap recorded as fixed is not'
  assert_equals '["1"]' "$(session_json 4 | jq -c .gap_fixes)" 'the session that received the gaps is recorded'
  # Session 5 leaves it too: session 6 gets it a third time.
  fm_session_runner_set "$STATE" w1 empty_sessions=
  next_session 5 ''
  run_task $((T0 + 5 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '(G2, in items 1, which had passed)' 'a gap is handed over until it is recorded as fixed, not once'
  # Session 6 records it: nothing is left to hand over.
  GAP_LINES=$'- [x] G1. the test now reads the pieces back and compares them\n- [x] G2. the test asserts the order'
  fm_session_runner_set "$STATE" w1 empty_sessions=
  next_session 6 'the other gap fixed' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 6 * HOUR + 300)) >/dev/null
  assert_not_contains "$(last_call)" 'quick-check gaps' 'once every gap is recorded as fixed the note names none'
  assert_equals '' "$(fm_standing_render "$DATA" w1)" 'and the launch renders no standing section'
  assert_equals 'G1 G2' "$(jq -r 'select(.resolved != null) | .id' "$DATA/w1/standing.jsonl" | tr '\n' ' ' | sed 's/ $//')" \
    'both entries stay in the record, resolved'
  pass 'a quick-check gap is handed to every later session until PROGRESS.md records it fixed'
}

test_standing_instruction_reaches_every_session_until_resolved() {
  local out
  reset
  out=$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-standing.sh" w1 add 'Hold item 3 until the upload service is back.') \
    || fail "adding a standing instruction failed: $out"
  assert_contains "$out" 'recorded I1 for w1' 'the instruction gets an id'
  assert_contains "$(fm_standing_render "$DATA" w1)" '- I1 (added ' 'the launch renders it'
  assert_contains "$(fm_standing_render "$DATA" w1)" 'Hold item 3 until the upload service is back.' 'in its own words'
  assert_contains "$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-standing.sh" w1 list)" \
    "$(printf 'I1\topen\t-\tHold item 3')" 'list shows it open'
  out=$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-standing.sh" w1 resolve I9 2>&1) && fail 'resolving an unknown entry succeeded'
  assert_contains "$out" 'w1 has no open standing entry I9' 'an unknown id is refused'
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-standing.sh" w1 resolve I1 >/dev/null \
    || fail 'resolving the instruction failed'
  assert_equals '' "$(fm_standing_render "$DATA" w1)" 'a resolved instruction is rendered no more'
  assert_contains "$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-standing.sh" w1 list --all)" \
    "$(printf 'I1\tresolved')" 'and stays in the record'
  pass 'a standing instruction is rendered into every launch until it is resolved'
}

test_issue_edit_reaches_brief_model_and_check() {
  local copy
  : > "$FM_TEST_PI_CALLS"
  spec_task
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  run_task $((T0 + 120)) >/dev/null
  assert_equals plan "$(rec phase)" 'the spec lines come from the copy the launch took, not from the brief'
  assert_equals '' "$(rec max_sessions)" 'and no session limit from its Planned line'
  planned_session_one
  # The spec is edited while session 1 plans: another builder, and other words
  # for item 1.
  issue '' 'Models: plan claude-fable-5-2 xhigh; build claude-sonnet-5-5 high' \
    'Uploads go in pieces of 5 MB: a test uploads three pieces and reads them back whole.'
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_equals 1 "$(spec_reads)" 'the session start reads the issue once'
  copy=$(handed_spec)
  assert_equals "$DATA/w1/spec/002.md" "$copy" 'the launch is handed the copy that read took'
  assert_contains "$(cat "$copy")" '1. Uploads go in pieces of 5 MB: a test uploads' "the edit is in the copy the second session's brief is made from"
  assert_not_contains "$(cat "$copy")" "$(printf '\r')" 'without the carriage returns the tracker keeps'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort high' "the edit chose the second session's model"
  assert_equals "$copy" "$(fm_spec_snapshot_current "$DATA" w1)" 'and that copy is the one the open session carries'
  # Session 2 passes item 1; its quick check reads the same copy.
  printf 'def test_three_pieces(): upload(3)\n' > "$WORKTREE/test_pieces.py"
  git -C "$WORKTREE" add test_pieces.py
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1.json"
  assert_equals clear "$(jq -r .status "$DATA/w1/quick-checks/s2-1.json")" 'the quick check ran'
  assert_contains "$(cat "$DATA/w1/quick-checks/s2-1.prompt.md")" \
    'Done-when item 1: Uploads go in pieces of 5 MB: a test uploads three pieces and reads them back whole.' \
    "the quick check reads the edited words of that session's copy"
  assert_equals 2 "$(spec_reads)" 'and the next session start read the issue once more'
  pass "an issue edit between sessions reaches the next session's brief, model, and quick check from one read"
}

test_spec_read_retries() {
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  : > "$ISSUE_DIR/fail"
  assert_equals spec-read "$(run_task $((T0 + HOUR + 300)))" 'a failed read is not yet a stop'
  assert_equals spec-read "$(run_task $((T0 + HOUR + 360)))" 'nor is a second, a minute later'
  assert_equals 0 "$(relaunches)" 'no session starts without the spec'
  rm -f "$ISSUE_DIR/fail"
  assert_equals relaunched "$(run_task $((T0 + HOUR + 420)))" 'a read that succeeds within three minutes starts the session'
  assert_not_contains "$(status_lines)" 'needs-decision' 'and nobody was asked anything'
  assert_equals 3 "$(spec_reads)" 'three reads, one per pass'
  assert_equals 2 "$(rec session)" 'session 2 is open'
  pass 'a spec read that fails twice and then succeeds within three minutes does not stop the build'
}

test_spec_stop_cases() {
  local out
  # The read still fails after three minutes.
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  : > "$ISSUE_DIR/fail"
  run_task $((T0 + HOUR + 300)) >/dev/null
  run_task $((T0 + HOUR + 400)) >/dev/null
  assert_equals held "$(run_task $((T0 + HOUR + 480)))" 'a read still failing after three minutes stops the build'
  assert_contains "$(status_lines)" 'needs-decision [key=spec-read] [on=external]' 'with a decision line that waits on the tracker'
  assert_contains "$(status_lines)" 'acme/uploads#7 could not be read from its tracker for 3 minutes, so session 2 was not started' 'that says what happened'
  assert_equals 0 "$(relaunches)" 'and starts no session'
  assert_equals 1 "$(rec open)" 'the open session is not closed'
  assert_absent "$DATA/w1/sessions.jsonl" 'and nothing is recorded for it'
  assert_equals held "$(run_task $((T0 + HOUR + 540)))" 'the build stays held while the read fails'
  assert_equals 1 "$(grep -c 'needs-decision \[key=spec-read\]' "$STATE/w1.status")" 'and asks once'
  rm -f "$ISSUE_DIR/fail"
  assert_equals relaunched "$(run_task $((T0 + HOUR + 600)))" 'once the read works the build goes on'
  assert_contains "$(status_lines)" 'resolved [key=spec-read]' 'and closes its own decision'

  # The build label is gone.
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  printf '["spec"]\n' > "$ISSUE_DIR/labels"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a spec without its build label stops the build'
  assert_contains "$(status_lines)" 'needs-decision [key=spec-label] [on=architect]' 'with a decision line'
  assert_contains "$(status_lines)" 'acme/uploads#7 does not carry its build label, so session 2 was not started; options: put the build label back, or stop the build' 'that gives the options'
  assert_equals 0 "$(relaunches)" 'and starts no session'
  assert_absent "$DATA/w1/spec/002.md" 'the copy it refused is not kept as a session copy'
  printf '["build"]\n' > "$ISSUE_DIR/labels"
  assert_equals relaunched "$(run_task $((T0 + HOUR + 360)))" 'with the label back the build goes on'
  assert_contains "$(status_lines)" 'resolved [key=spec-label]' 'and closes its own decision'

  # The Build shape line changed.
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  issue 'session by session — long: now with a different reason'
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a changed Build shape line stops the build'
  assert_contains "$(status_lines)" 'needs-decision [key=spec-shape] [on=architect]' 'with a decision line'
  assert_contains "$(status_lines)" "Build shape line changed from 'session by session — long, vital: three items' to 'session by session — long: now with a different reason'" 'that shows both lines'
  assert_contains "$(status_lines)" 'accept the change with bin/fm-session-runner.sh spec-accept w1' 'and how to accept the new one'
  assert_equals 0 "$(relaunches)" 'and starts no session'
  out=$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$ROOT/bin/fm-session-runner.sh" spec-accept w1 2>&1) \
    || fail "accepting the changed spec failed: $out"
  assert_contains "$out" "Build shape 'session by session — long: now with a different reason'" 'accepting it says what the build now expects'
  assert_equals relaunched "$(run_task $((T0 + HOUR + 360)))" 'and the next pass starts the session'
  assert_contains "$(status_lines)" 'resolved [key=spec-shape]' 'closing the decision'

  # The Done-when numbering changed.
  spec_task
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  issue '' '' '' 'A fourth thing: a test proves it.'
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'changed Done-when numbering stops the build'
  assert_contains "$(status_lines)" 'needs-decision [key=spec-items] [on=architect]' 'with a decision line'
  assert_contains "$(status_lines)" "Done-when numbering changed from '1,2,3' to '1,2,3,4'" 'that shows both numberings'
  assert_equals 0 "$(relaunches)" 'and starts no session'
  issue
  assert_equals relaunched "$(run_task $((T0 + HOUR + 360)))" 'with the spec restored the build goes on'
  pass 'a spec that cannot be read, lost its build label, or changed its Build shape or numbering stops the build with a decision'
}

# fresh_count: a case about something other than stopping keeps its count of
# empty sessions from stopping the build.
fresh_count() { fm_session_runner_set "$STATE" w1 empty_sessions=; }

test_changed_words_recheck() {
  : > "$FM_TEST_PI_CALLS"
  spec_task
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  printf 'def test_three_pieces(): upload(3)\n' > "$WORKTREE/test_pieces.py"
  git -C "$WORKTREE" add test_pieces.py
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1.json"
  # Unchanged words: the next session start checks nothing again.
  next_session 3 ''
  fresh_count
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_equals 1 "$(find "$DATA/w1/quick-checks" -name '*.json' | wc -l | tr -d ' ')" 'an item whose words did not change is not checked again'
  # Item 1's words change; the check of the new words is clear.
  issue '' '' 'Uploads go in pieces of 5 MB: a test uploads three pieces and reads them back whole.'
  next_session 4 ''
  fresh_count
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 4 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1-recheck-005.json"
  assert_equals clear "$(jq -r .status "$DATA/w1/quick-checks/s2-1-recheck-005.json")" 'a passed item whose words changed is checked again'
  assert_contains "$(cat "$DATA/w1/quick-checks/s2-1-recheck-005.prompt.md")" 'Done-when item 1: Uploads go in pieces of 5 MB:' 'on the new words'
  assert_contains "$(cat "$DATA/w1/quick-checks/s2-1-recheck-005.prompt.md")" '+def test_three_pieces(): upload(3)' 'and the change it passed with'
  next_session 5 ''
  fresh_count
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 5 * HOUR + 300)) >/dev/null
  assert_not_contains "$(last_call)" 'quick-check gaps' 'a clear check of the new words reopens nothing'
  assert_equals '' "$(fm_standing_render "$DATA" w1)" 'and nothing is handed on'
  assert_equals 2 "$(find "$DATA/w1/quick-checks" -name '*.json' | wc -l | tr -d ' ')" 'the new words are checked once, not at every session'
  # The words change again, and this time the check finds a gap.
  issue '' '' 'Uploads go in pieces of 5 MB, in order: a test uploads three pieces and reads them back whole.'
  next_session 6 ''
  fresh_count
  PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS=$'GAPS:\n- nothing proves the pieces arrive in order' FM_HOME=$HOME_DIR run_task $((T0 + 6 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1-recheck-007.json"
  assert_equals gaps "$(jq -r .status "$DATA/w1/quick-checks/s2-1-recheck-007.json")" 'the second change is checked too'
  next_session 7 ''
  fresh_count
  run_task $((T0 + 7 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" 'First fix the open quick-check gaps these instructions list (G1, in items 1, which had passed)' \
    'a gap in the new words reopens the item for the next session'
  assert_contains "$(fm_standing_render "$DATA" w1)" '- G1 (item 1): nothing proves the pieces arrive in order' 'with the gap it found'
  # A check that cannot run tells firstmate once.
  rm -f "$CONFIG/crew-dispatch.json"
  issue '' '' 'Uploads go in pieces of 6 MB: a test uploads three pieces and reads them back whole.'
  next_session 8 ''
  fresh_count
  run_task $((T0 + 8 * HOUR + 300)) >/dev/null
  wait_for "$DATA/w1/quick-checks/s2-1-recheck-009.json"
  local i=0
  while ! wakes | grep -q 'could not run' && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(wakes)" "item 1's Done-when words changed in the spec, and the quick check of the new words could not run (no config/crew-dispatch.json)" \
    'a re-check that cannot run is reported'
  # The next attempt never starts, then the same words are read again.
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  next_session 9 ''
  fresh_count
  assert_equals relaunched "$(FM_SESSION_RUNNER_ENTRY="$TMP_ROOT/nonexistent-runner" run_task $((T0 + 9 * HOUR + 300)))" 'the session advances even when its detached check cannot start'
  assert_equals skipped "$(jq -r .status "$DATA/w1/quick-checks/s2-1-recheck-009.json")" 'the skipped result did not consume the new words'
  [ ! -f "$DATA/w1/quick-checks/s2-1-recheck-010.json" ] || fail 'the missing entry point did not run the check'
  next_session 10 ''
  fresh_count
  assert_equals relaunched "$(PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 10 * HOUR + 300)))" 'the next session advances with the same fresh spec words'
  wait_for "$DATA/w1/quick-checks/s2-1-recheck-011.json"
  assert_equals clear "$(jq -r .status "$DATA/w1/quick-checks/s2-1-recheck-011.json")" 'an unchanged revision is retried after skipped and never-started checks'
  pass 'a passed item whose Done-when words changed is checked again, and reopened only when that check finds a gap'
}

test_changed_words_at_early_boundaries() {
  local boundary out
  for boundary in all-passing review; do
    spec_task
    printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
    run_task $((T0 + 120)) >/dev/null
    planned_session_one
    run_task $((T0 + HOUR + 300)) >/dev/null
    printf 'def test_three_pieces(): upload(3)\n' > "$WORKTREE/test_pieces.py"
    git -C "$WORKTREE" add test_pieces.py
    next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
    PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 2 * HOUR + 300)) >/dev/null
    wait_for "$DATA/w1/quick-checks/s2-1.json"
    next_session 3 'complete' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
    if [ "$boundary" = review ]; then
      fm_session_runner_set "$STATE" w1 phase=review round=1 open=0 review_pending=1
    fi
    issue '' '' 'Uploads go in pieces of 5 MB: a test uploads three pieces and reads them back whole.'
    out=$(PATH="$STANDIN_BIN:$PATH" FM_TEST_GAPS='GAPS: none' FM_HOME=$HOME_DIR run_task $((T0 + 3 * HOUR + 300)))
    if [ "$boundary" = review ]; then
      assert_equals relaunched "$out" 'the pending review starts a fresh session'
    else
      assert_equals all-passing "$out" 'an all-passing checklist still closes the build session'
    fi
    wait_for "$DATA/w1/quick-checks/s2-1-recheck-004.json"
    assert_equals clear "$(jq -r .status "$DATA/w1/quick-checks/s2-1-recheck-004.json")" "$boundary rechecks the passed item on the fresh words"
  done
  pass 'all-passing and review handoff both recheck changed acceptance criteria'
}

# --- the Claude limits gate (bin/fm-claude-limits.sh) --------------------------

# limits_gate <low|ok|unknown> <now>: a home that declares one Claude account
# and a gate file the tick wrote at <now>; a low gate resets three days later.
limits_gate() {
  printf '%s\n' "$ACCOUNT" > "$CONFIG/claude-accounts"
  jq -n --arg s "$1" --argjson now "$2" '{state: $s, why: (if $s == "unknown" then "an account could not be read" else null end),
    reset: (($now + 3 * 86400) | todate), best: 9, low_since: $now,
    accounts: [{account: "a", remaining: 9, resetsAt: (($now + 3 * 86400) | todate), read_at: $now, error: null, eligible: true}],
    next_check_at: ($now + 900), checked_at: $now, episode: 1, notice: null, unknown_told: false}' > "$STATE/claude-limits.json"
}

# tree_bytes <root> [<relative path to skip>...]: every file under <root>
# with its inode, modification time in nanoseconds, size, and whole bytes, so
# a write that was later undone still shows (git's immutable objects carry no
# bytes). Reading changes none of these.
tree_bytes() {
  python3 -I -c '
import base64, os, sys
root, skip = sys.argv[1], set(sys.argv[2:])
for d, dirs, files in os.walk(root):
    rd = os.path.relpath(d, root)
    dirs[:] = sorted(x for x in dirs if os.path.normpath(os.path.join(rd, x)) not in skip)
    for f in sorted(files):
        rel = os.path.normpath(os.path.join(rd, f))
        if rel in skip:
            continue
        p = os.path.join(d, f)
        st = os.lstat(p)
        body = b"" if rel.startswith(".git/objects/") else open(p, "rb").read()
        print(rel, st.st_ino, st.st_mtime_ns, st.st_size, base64.b64encode(body).decode())
' "$@"
}

# runner_snapshot: what a blocked pass must leave as it was - every file in
# the state folder (the run record, the fleet ledger and its memos, the task
# record and generation, the wake queue) but the two the wait itself keeps,
# every run file in data/w1, and the worktree with its git folder and its
# uncommitted changes, all byte for byte.
runner_snapshot() {
  printf '== state\n'
  tree_bytes "$STATE" claude-limits-blocked w1.session-runner-blocked
  printf '== data\n'
  tree_bytes "$DATA/w1"
  printf '== worktree %s\n' "$(git -C "$WORKTREE" rev-parse HEAD)"
  tree_bytes "$WORKTREE"
}

# The gate spy: each read of the Claude limits gate in a pass is counted in
# $GATE_READS, and the snapshot at that moment is kept in $GATE_READS.<n>, so a
# case proves the pass reads the gate once and writes nothing before it.
GATE_READS=$TMP_ROOT/gate-reads
eval "_fm_test_real_limits_gate() $(declare -f fm_claude_limits_gate | tail -n +2)"
fm_claude_limits_gate() {
  local n
  printf 'read\n' >> "$GATE_READS"
  n=$(wc -l < "$GATE_READS" | tr -d ' ')
  runner_snapshot > "$GATE_READS.$n"
  _fm_test_real_limits_gate "$@"
}
gate_reads() { if [ -f "$GATE_READS" ]; then wc -l < "$GATE_READS" | tr -d ' '; else echo 0; fi; }
gate_reads_reset() { rm -f "$GATE_READS" "$GATE_READS".*; }

# uncommitted: the worker leaves an untracked file and an unsaved edit.
uncommitted() {
  printf 'half a thought\n' > "$WORKTREE/scratch.txt"
  printf 'an edit not yet committed\n' >> "$WORKTREE/PROGRESS.md"
}

mtime_ns() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$1"; }

# blocked_pass <now> <label>: one whole pass (fm_session_runner_tick, which
# also runs the hold-stop exit) under a low gate reads the gate once, before
# any write, and changes nothing but the wait's own two files.
blocked_pass() {
  local before marker=$STATE/claude-limits-blocked/w1 old=
  if [ -e "$marker" ]; then
    touch -t 200001010000 "$marker"
    old=$(mtime_ns "$marker")
  fi
  gate_reads_reset
  : > "$CALLS"
  before=$(runner_snapshot)
  fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" "$1"
  assert_equals 1 "$(gate_reads)" "$2: the pass reads the gate exactly once"
  assert_equals "$before" "$(cat "$GATE_READS.1")" "$2: nothing is written before the gate is read"
  assert_equals "$before" "$(runner_snapshot)" "$2: the run record, ledgers, worker and worktree are byte for byte as they were"
  assert_equals '' "$(cat "$CALLS")" "$2: no relaunch, no exit, no control call at all while low"
  [ -f "$marker" ] || fail "$2: the blocked pass marks the task for the gate's notice"
  [ ! -s "$marker" ] || fail "$2: the mark is an empty file"
  [ -z "$old" ] || [ "$(mtime_ns "$marker")" -gt "$old" ] || fail "$2: each blocked pass touches the mark again"
  [ ! -e "$STATE/w1.hold-stop" ] || fail "$2: a limits wait writes no hold-stop marker"
}

# ok_pass <now> <label>: the pass once the gate reads ok reads it once,
# before writing anything, and makes the relaunch it held back.
ok_pass() {
  local before
  gate_reads_reset
  before=$(runner_snapshot)
  assert_equals relaunched "$(run_task "$1")" "$2"
  assert_equals 1 "$(gate_reads)" "$2: the gate is read once"
  assert_equals "$before" "$(cat "$GATE_READS.1")" "$2: and before anything for the next session is written"
}

# limits_tick <now> <percent>: the real gate tick (bin/fm-claude-limits.sh)
# reads the home's one account at <percent> with a stand-in quota-axi.
limits_tick() {
  local bin=$TMP_ROOT/limits-bin reset
  mkdir -p "$bin"
  # shellcheck disable=SC2016 # the stand-ins expand their own variables
  printf '#!/bin/sh\ncat "$CLAUDE_CONFIG_DIR/quota.json"\n' > "$bin/quota-axi"
  # shellcheck disable=SC2016
  printf '#!/bin/sh\n[ "$*" = "auth status" ]\n' > "$bin/claude"
  chmod +x "$bin/quota-axi" "$bin/claude"
  reset=$(jq -rn --argjson t "$(($1 + 3 * 86400))" '$t | todate')
  jq -n --argjson pct "$2" --arg r "$reset" '{schemaVersion: 5,
    providers: [{provider: "claude", windows: [{id: "seven_day", resetsAt: $r}],
    quotaSemantics: {status: "known", effectiveAvailability: [{scope: "all_models", status: "known",
    effectivePercentRemaining: $pct, limitingWindowIds: ["seven_day"], runway: {status: "through_reset"},
    selection: {spendPriority: 0.5}}]}}]}' > "$ACCOUNT/quota.json"
  PATH="$bin:$PATH" FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA \
    FM_CLAUDE_LIMITS_NOW=$1 FM_BRIDGE_CHAT_NO_SPAWN=1 "$ROOT/bin/fm-claude-limits.sh" tick
}

# A fresh runner process for one pass, as the watcher starts one per tick: it
# knows only what the home's files hold.
RUNNER_PASS=$TMP_ROOT/runner-pass.sh
cat > "$RUNNER_PASS" <<'EOF'
#!/usr/bin/env bash
set -u
root=$1
shift
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-backend.sh"
. "$root/bin/fm-busy-lib.sh"
. "$root/bin/fm-classify-lib.sh"
. "$root/bin/fm-session-runner-lib.sh"
fm_backend_target_exists() { return 0; }
fm_backend_busy_state() { printf idle; }
fm_backend_composer_state() { printf empty; }
fm_session_runner_task "$@"
EOF
fresh_pass() { bash "$RUNNER_PASS" "$ROOT" "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 "$1"; }

# limits_gh: the stand-in tracker the review cases file bugs on, so each
# limits case runs on its own.
limits_gh() {
  cat > "$TMP_ROOT/gh-axi" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_CALLS"
printf 'x\n' >> "$FM_TEST_GH_CALLS.n"
printf 'created: https://github.com/acme/widgets/issues/10%s\n' "$(wc -l < "$FM_TEST_GH_CALLS.n" | tr -d ' ')"
EOF
  chmod +x "$TMP_ROOT/gh-axi"
  export FM_SESSION_RUNNER_GH=$TMP_ROOT/gh-axi FM_TEST_GH_CALLS=$TMP_ROOT/gh-calls
  : > "$FM_TEST_GH_CALLS"
  : > "$FM_TEST_GH_CALLS.n"
}

blocked_mark() { sed -n 's/^blocked_mark=//p' "$STATE/w1.session-runner-blocked" 2>/dev/null; }
blocked_secs() { sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked" 2>/dev/null; }

test_limits_wait_at_an_item_boundary() {
  reset
  ledger_on
  session_one
  # A first pass while the session settles opens the run record.
  assert_equals settling "$(run_task $((T0 + HOUR + 10)))" 'the session is still settling'
  [ -s "$STATE/fleet-ledger.jsonl" ] || fail 'the fleet ledger holds the run so far, which the blocked passes must leave alone'
  uncommitted
  limits_gate low $((T0 + HOUR + 300))
  blocked_pass $((T0 + HOUR + 300)) 'item boundary'
  assert_equals 1 "$(rec session)" 'the run is still on session 1'
  assert_equals 1 "$(rec open)" 'session 1 is not closed while the next one waits'
  limits_gate low $((T0 + HOUR + 1200))
  blocked_pass $((T0 + HOUR + 1200)) 'item boundary, again'
  # The real tick reads the roomier back: it closes the episode, counts this
  # build among those that waited, and clears the marks.
  limits_tick $((T0 + HOUR + 2100)) 40 || fail 'the gate tick should run'
  assert_equals ok "$(jq -r .state "$STATE/claude-limits.json")" 'the tick opens the gate'
  assert_equals close "$(jq -r .notice.kind "$STATE/claude-limits.json")" 'and closes the episode'
  assert_contains "$(jq -r .notice.text "$STATE/claude-limits.json")" '(40% left). 1 builds that were waiting may start again.' \
    'its close notice counts the build the runner marked'
  assert_equals '' "$(find "$STATE/claude-limits-blocked" -type f 2>/dev/null)" 'the tick clears the marks when the episode closes'
  FM_TEST_NEXT_START=$((T0 + HOUR + 2100))
  : > "$CALLS"
  ok_pass $((T0 + HOUR + 2100)) 'an ok gate lets the intended relaunch go'
  assert_equals 1 "$(relaunches)" 'exactly one relaunch'
  assert_contains "$(last_call)" 'items 2, 3 still failing (it passed 1)' 'with the same intent the blocked pass held'
  assert_contains "$(last_call)" '--despite-limits' 'the runner, having read the gate itself, relaunches past it'
  assert_equals 2 "$(rec session)" 'the run moves to session 2 once'
  assert_equals busy "$(run_task $((T0 + HOUR + 2160)))" 'the next pass sees the new session, not another relaunch'
  assert_equals 1 "$(relaunches)" 'still one relaunch'
  assert_equals 'half a thought' "$(cat "$WORKTREE/scratch.txt")" 'the uncommitted file survives'
  assert_not_contains "$(cat "$CALLS")" ' exit' 'no exit is ever sent to the worker'
  ledger_off
  pass 'a limits wait at an item boundary changes nothing until the gate reads ok, then relaunches once'
}

test_a_picked_account_under_the_floor_holds_the_next_session() {
  local now=$((T0 + HOUR + 300))
  reset
  session_one
  printf 'ordinary\nop://vault/second/credential\n' > "$CONFIG/claude-accounts"
  printf 'spec=acme/widgets#42\n' >> "$STATE/w1.meta"
  jq -n '{v: 1, order: {}, moves: [{id: "a", kind: "account", spec: "acme/widgets#42", project: "acme/widgets", state: "made", seq: 1, value: "second"}]}' > "$STATE/moves.json"
  account_left() {
    jq -n --argjson left "$1" --argjson now "$now" '{state: "ok", best: 80, checked_at: $now, accounts: [
      {account: "ordinary", remaining: 80, resetsAt: ($now + 90000 | todate), read_at: $now, error: null, eligible: true},
      {account: "op://vault/second/credential", remaining: $left, resetsAt: ($now + 90000 | todate), read_at: $now, error: null, eligible: true}]}' > "$STATE/claude-limits.json"
  }
  account_left 6
  assert_equals account-wait "$(FM_CLAUDE_LIMITS_NOW=$now run_task "$now")" 'the next session waits while the picked account is too low'
  assert_equals account-wait "$(FM_CLAUDE_LIMITS_NOW=$now run_task $((now + 60)))" 'and goes on waiting'
  assert_equals 0 "$(relaunches)" 'no session starts, on that account or another'
  assert_equals 1 "$(rec open)" 'the run is left as it was'
  assert_equals 1 "$(wakes | grep -c 'acme/widgets#42 waits: account second has 6% of its week left')" 'firstmate is told once, to ask the captain'
  assert_not_contains "$(wakes)" 'op://' 'without the secret reference'
  # Every account low is the older wait, and the picked account is still told of.
  rm -f "$STATE/.account-low-told" "$STATE/.wake-queue"
  jq --argjson now "$now" '.state = "low" | .reset = ($now + 90000 | todate) | .accounts[].remaining = 6' "$STATE/claude-limits.json" > "$STATE/g" && mv "$STATE/g" "$STATE/claude-limits.json"
  assert_equals limits-wait "$(FM_CLAUDE_LIMITS_NOW=$now run_task $((now + 90)))" 'with every account low the run waits as before'
  assert_equals 1 "$(wakes | grep -c 'account second has 6%')" 'and the notice for the picked one goes out'
  account_left 60
  assert_equals relaunched "$(FM_CLAUDE_LIMITS_NOW=$now run_task $((now + 120)))" 'once it has room the session starts'
  rm -f "$STATE/moves.json" "$STATE/.account-low-told"
  pass 'a picked account under the start floor holds the next session and asks once'
}

# The dated rule (config/claude-limits-exception, docs/configuration.md "Dated
# rule"), crossed by the real tick and a real pass: below 1% the next session
# starts while the rule is in force, with no wait, mark or notice, and at its
# until the standing 15% rule makes the same reading wait again.
test_a_dated_rule_lets_the_next_session_start_until_it_ends() {
  local until=$((T0 + HOUR + 1200)) t
  for t in $((until - 60)) "$until"; do
    reset
    session_one
    printf '%s\n' "$ACCOUNT" > "$CONFIG/claude-accounts"
    printf 'from=%s\nuntil=%s\nline=1\nholds=no\n' "$(jq -rn --argjson t "$((T0 - 86400))" '$t | todate')" \
      "$(jq -rn --argjson t "$until" '$t | todate')" > "$CONFIG/claude-limits-exception"
    printf 'spec=acme/widgets#42\n' >> "$STATE/w1.meta"
    jq -n '{v: 1, order: {}, moves: [{id: "a", kind: "account", spec: "acme/widgets#42", project: "acme/widgets", state: "made", seq: 1, value: "claude"}]}' > "$STATE/moves.json"
    rm -f "$STATE/.account-low-told"
    : > "$CALLS"
    limits_tick $((until - 300)) 0.5 || fail 'the gate tick should run'
    FM_TEST_NEXT_START=$t
    if [ "$t" -lt "$until" ]; then
      assert_equals ok "$(jq -r .state "$STATE/claude-limits.json")" 'a fresh 0.5% under the dated rule is recorded ok'
      assert_equals relaunched "$(FM_CLAUDE_LIMITS_NOW=$t run_task "$t")" 'below 1% the next session starts while the dated rule is in force'
      assert_equals 1 "$(relaunches)" 'exactly one relaunch'
      assert_equals '' "$(find "$STATE/claude-limits-blocked" -type f 2>/dev/null)" 'no build is marked as waiting'
      assert_not_contains "$(wakes)" 'account-low' 'no card is asked for the picked account'
      assert_not_contains "$(wakes)" 'claude-limits' 'no limits alert goes out'
      assert_equals null "$(jq -r .notice "$STATE/claude-limits.json")" 'and no notice is recorded'
    else
      assert_equals limits-wait "$(FM_CLAUDE_LIMITS_NOW=$t run_task "$t")" 'at until the standing rule makes the same reading wait, before any new tick'
      assert_equals 0 "$(relaunches)" 'no session starts'
      [ -f "$STATE/claude-limits-blocked/w1" ] || fail 'the waiting build is marked for the notice'
      assert_equals 1 "$(wakes | grep -c 'account claude has 0.5% of its week left, under the 15%')" 'the picked account is told of once, under the standing line'
    fi
  done
  rm -f "$CONFIG/claude-limits-exception" "$STATE/moves.json" "$STATE/.account-low-told"
  pass 'a dated rule lets the next session start below 1% until it ends, and at its until the standing 15% rule waits again'
}

test_one_pass_judges_the_fleet_and_the_picked_account_on_its_own_clock() {
  # The wall clock is just past the rule's until while the pass judges a
  # moment before it, and nothing injects FM_CLAUDE_LIMITS_NOW: the fleet gate
  # and the picked account must still agree on the pass clock.
  local until t
  until=$(( $(date +%s) - 100 ))
  t=$((until - 60))
  reset
  session_one
  printf '%s\n' "$ACCOUNT" > "$CONFIG/claude-accounts"
  printf 'from=%s\nuntil=%s\nline=1\nholds=no\n' "$(jq -rn --argjson t "$((until - 86400))" '$t | todate')" \
    "$(jq -rn --argjson t "$until" '$t | todate')" > "$CONFIG/claude-limits-exception"
  printf 'spec=acme/widgets#42\n' >> "$STATE/w1.meta"
  jq -n '{v: 1, order: {}, moves: [{id: "a", kind: "account", spec: "acme/widgets#42", project: "acme/widgets", state: "made", seq: 1, value: "claude"}]}' > "$STATE/moves.json"
  rm -f "$STATE/.account-low-told"
  : > "$CALLS"
  limits_tick $((until - 300)) 0.5 || fail 'the gate tick should run'
  FM_TEST_NEXT_START=$t
  assert_equals relaunched "$(unset FM_CLAUDE_LIMITS_NOW; run_task "$t")" \
    'a pass before until starts the next session though the wall clock is past it'
  assert_not_contains "$(wakes)" 'account-low' 'and the picked account is judged on the same clock: no card is asked'
  rm -f "$CONFIG/claude-limits-exception" "$STATE/moves.json" "$STATE/.account-low-told"
  pass 'one session-runner pass judges the fleet gate and the picked account on one clock'
}

test_limits_wait_at_a_review_handoff() {
  local findings=$TMP_ROOT/findings.md out
  reset
  ledger_on
  limits_gh
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 2 * HOUR))
  printf '%s\n' '- critical: the sweep names the wrong bucket' > "$findings"
  out=$(FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG \
    "$ROOT/bin/fm-session-runner.sh" review w1 "$findings" 2>&1) || fail "round 1 should be taken: $out"
  assert_equals 1 "$(rec review_pending)" 'the round is handed over'
  [ -s "$STATE/fleet-ledger.jsonl" ] || fail 'the fleet ledger holds the run so far, which the blocked pass must leave alone'
  uncommitted
  limits_gate low $((T0 + 3 * HOUR))
  blocked_pass $((T0 + 3 * HOUR)) 'review handoff'
  assert_equals 1 "$(rec review_pending)" 'the review round is still pending'
  limits_gate ok $((T0 + 3 * HOUR + 900))
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 900))
  : > "$CALLS"
  ok_pass $((T0 + 3 * HOUR + 900)) 'an ok gate starts the review session'
  assert_equals 1 "$(relaunches)" 'exactly once'
  assert_contains "$(last_call)" "Review round 1 of your PR found the problems listed in $DATA/w1/review-1.md" 'with the pending review intact'
  assert_equals 0 "$(rec review_pending)" 'the handoff is taken'
  ledger_off
  unset FM_SESSION_RUNNER_GH
  pass 'a limits wait at a review handoff keeps the round pending until the gate reads ok'
}

# Every pass here is a fresh runner process (fresh_pass), as the watcher starts
# one per tick, so each knows only what the home's files hold; the runner is
# down from 3h to 15h. Working time is wall time less the wait.
test_a_limits_wait_is_not_counted_as_working_time() {
  local t
  reset
  session_one
  assert_equals settling "$(fresh_pass $((T0 + HOUR + 10)))" 'the session is still settling'
  # Blocked overnight from 1h05 to 20h.
  for t in $((T0 + HOUR + 300)) $((T0 + 3 * HOUR)) $((T0 + 15 * HOUR)) $((T0 + 20 * HOUR)); do
    limits_gate low "$t"
    assert_equals limits-wait "$(fresh_pass "$t")" 'the build waits'
    assert_equals "$t" "$(blocked_mark)" 'each blocked pass moves the mark to its own time'
    assert_equals $((t - T0 - HOUR - 300)) "$(blocked_secs)" 'and the record holds the whole wait so far'
  done
  assert_equals $((19 * HOUR - 300)) "$(blocked_secs)" 'the gap while the runner was down still counts as waiting'
  limits_gate ok $((T0 + 20 * HOUR + 60))
  FM_TEST_NEXT_START=$((T0 + 20 * HOUR + 60))
  assert_equals relaunched "$(fresh_pass $((T0 + 20 * HOUR + 60)))" 'after waiting overnight the build starts its next session: no hours limit stops it'
  assert_equals '' "$(blocked_mark)" 'the unblocked pass clears the mark'
  assert_equals $((19 * HOUR - 240)) "$(blocked_secs)" 'and adds the last gap'
  pass 'a limits wait, even overnight across a runner restart, is recorded as waiting and stops no build'
}

test_limits_wait_leaves_running_and_codex_tasks_alone() {
  reset
  session_one
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + HOUR + 200)) > "$STATE/w1.busy-state"
  limits_gate low $((T0 + HOUR + 300))
  assert_equals busy "$(run_task $((T0 + HOUR + 300)))" 'a task with a running turn goes on as today'
  fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" $((T0 + HOUR + 360))
  assert_equals busy "$(run_task $((T0 + HOUR + 420)))" 'and whole passes leave it running'
  assert_equals '' "$(cat "$CALLS")" 'no relaunch and no exit is sent to the running worker'
  [ ! -e "$STATE/w1.hold-stop" ] || fail 'a running task gets no hold-stop marker'
  [ ! -e "$STATE/claude-limits-blocked/w1" ] || fail 'a running task is not counted as waiting'
  [ ! -e "$STATE/w1.session-runner-blocked" ] || fail 'a running task starts no wait'
  # A Codex worker's turn end is not yet read by this home (bin/fm-busy-lib.sh
  # fm_busy_codex_semantic_source), so the Codex case takes its stopped turn
  # as given; a Pi worker's turn end is read for real.
  reset codex
  session_one
  limits_gate low $((T0 + HOUR + 300))
  # shellcheck disable=SC2329 # run_task's pass calls the stand-in _fm_sr_idle.
  assert_equals relaunched "$(_fm_sr_idle() { return 0; }; run_task $((T0 + HOUR + 300)))" 'a Codex task is not held by the Claude gate'
  [ ! -e "$STATE/claude-limits-blocked/w1" ] || fail 'a Codex task is not counted as waiting'
  reset pi
  session_one
  limits_gate low $((T0 + HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a Pi task is not held by the Claude gate'
  [ ! -e "$STATE/claude-limits-blocked/w1" ] || fail 'a Pi task is not counted as waiting'
  for g in ok unknown; do
    reset
    session_one
    limits_gate "$g" $((T0 + HOUR + 300))
    assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" "a gate that reads $g starts the session as today"
  done
  reset
  session_one
  limits_gate low $((T0 + HOUR + 300 - 7201))
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a stale low gate starts the session as today'
  reset
  session_one
  limits_gate low $((T0 + HOUR + 300))
  rm -f "$CONFIG/claude-accounts"
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'a home with no account list starts the session as today'
  [ ! -e "$STATE/w1.session-runner-blocked" ] || fail 'and keeps no wait record'
  pass 'a running task, a Codex or Pi task, and an ok, unknown, stale, or undeclared gate are not held'
}

# --- a finished session's pause (FINISHED SESSIONS) -----------------------------

PAUSE_AT=
# pause_build: a planned build whose session 3 builds item 2 (started at
# T0 + 2h + 300), with the ledger on.
pause_build() {
  reset
  ledger_on
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  [ "$(rec session)/$(rec item)" = 3/2 ] || fail "the build did not reach session 3 on item 2: $(rec session)/$(rec item)"
}

# session_three_pauses <ticked:1|0> <status-line-head> <words>: session 3 commits
# item 2 ticked or not, appends one status line stamped a minute before its
# turn ends, and ends its turn.
session_three_pauses() {
  if [ "$1" = 1 ]; then
    next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  else
    next_session 3 'tried 2' '- [x] 1. pieces' '- [ ] 2. resume (tried)' '- [ ] 3. sweep'
  fi
  PAUSE_AT=$((T0 + 3 * HOUR - 60))
  printf '%s [at=%s]: %s\n' "$2" "$PAUSE_AT" "$3" >> "$STATE/w1.status"
}

runner_closes() { grep -c 'the session runner closed this pause' "$STATE/w1.status" | tr -d ' '; }

test_finished_session_pause_gets_next_session() {
  local head words
  # Real pause lines from builds that waited hours on themselves, and the
  # other words that ask for a session to come.
  local before
  while IFS='|' read -r head words; do
    pause_build
    session_three_pauses 1 "$head" "$words"
    before=$(wc -l < "$STATE/w1.status" | tr -d ' ')
    assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" "a finished session's pause gets its next session: $words"
    assert_equals 3 "$(relaunches)" 'one relaunch, in the same pass'
    assert_equals 4 "$(rec session)" 'the run moves to session 4'
    assert_contains "$(tail -n 1 "$STATE/w1.status")" "resolved [at=$((T0 + 3 * HOUR + 300))]: the session runner closed this pause: session 3 finished its job (item 2 is ticked), so session 4 starts" \
      'the runner closes the pause with one line of its own'
    assert_equals $((before + 1)) "$(wc -l < "$STATE/w1.status" | tr -d ' ')" 'the runner appends exactly one status event'
    assert_equals '' "$(status_declared_wait_line "$STATE/w1.status")" 'and the pause reads as closed'
    assert_contains "$(last_call)" "Session 3 ended with this pause, which the runner closed: \"$words\". If those words name something not done yet, end your turn with a paused line that says what it is on, with its [on=…] tag." \
      "the next session's note carries the pause's words"
    assert_contains "$(last_call)" 'Build item 3 (3. sweep)' 'and builds the next item'
    assert_equals 2 "$(ledger_rows 'select(.event == "task.waiting" and .key == "fm:pause")' | grep -c .)" \
      "the ledger's pause wait opens and closes"
    assert_equals $((T0 + 3 * HOUR + 300)) "$(ledger_rows 'select(.event == "task.waiting" and .key == "fm:pause" and .on == null) | .at')" \
      'closing when the runner closed it'
    assert_equals '' "$(wakes)" 'firstmate is not woken for it'
    ledger_off
  done <<'EOF'
paused|waiting for the next session, which builds item 2
paused [on=other-work]|item 11 is the next session
paused [on=other-work]|ready for session 4 to build item 3
paused|Item 2 is done; Fresh Sessions build the rest
paused|item 2 is done; a fresh session builds item 3
paused|Item 2 is done, the NEXT Session builds item 3
paused [on=other-work]|Ready for SESSION 4 to build item 3
EOF
  # After a planning session, a complete plan is its job done.
  reset
  ledger_on
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  printf 'paused [at=%s]: plan committed, waiting for session 2 to build item 1\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  before=$(wc -l < "$STATE/w1.status" | tr -d ' ')
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" "a planning session's pause gets the first build session"
  assert_contains "$(tail -n 1 "$STATE/w1.status")" 'session 1 finished its job (the plan is complete), so session 2 starts' 'once the plan is complete'
  assert_equals $((before + 1)) "$(wc -l < "$STATE/w1.status" | tr -d ' ')" 'with exactly one status event'
  assert_equals $((T0 + HOUR + 300)) "$(ledger_rows 'select(.event == "task.waiting" and .key == "fm:pause" and .on == null) | .at')" \
    "the ledger's pause wait closes after the planning session too"
  assert_equals '' "$(wakes)" 'firstmate is not woken for it'
  assert_contains "$(last_call)" 'Session 1 ended with this pause, which the runner closed: "plan committed, waiting for session 2 to build item 1". If those words name something not done yet, end your turn with a paused line that says what it is on, with its [on=…] tag.' \
    "the first build session's note carries the pause's words and says to pause again"
  ledger_off
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  PLAN="$(plan_entry 1 'tests/test_pieces.py')"
  progress 'part of the plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 1 ''
  printf 'paused [at=%s]: waiting for the next session\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'an incomplete plan keeps its pause'
  assert_equals 0 "$(runner_closes)" 'and the runner closes nothing'
  pass "a finished session's pause, written in that session and asking for the next, gets its next session"
}

test_genuine_pause_holds() {
  local head words ticked why
  # One case for each hold; every one ends a session whose item is ticked
  # unless the case says otherwise.
  while IFS='|' read -r ticked head words why; do
    pause_build
    session_three_pauses "$ticked" "$head" "$words"
    case "$why" in
      older) sed -i.bak "s/\[at=$PAUSE_AT\]/[at=$((T0 + 2 * HOUR))]/" "$STATE/w1.status" ;;
      decision) printf 'needs-decision [key=pick] [at=%s]: which store?\n' "$PAUSE_AT" >> "$STATE/w1.status" ;;
      blocker) printf 'blocked [key=stuck] [at=%s]: the test database is down\n' "$PAUSE_AT" >> "$STATE/w1.status" ;;
      failure) printf 'failed [at=%s]: the build broke\n' "$PAUSE_AT" >> "$STATE/w1.status" ;;
      steer) printf 'steer\n' > "$STATE/w1.inbox/1.msg" ;;
      session-11) fm_session_runner_set "$STATE" w1 session=11 ;;
      review) fm_session_runner_set "$STATE" w1 phase=review ;;
    esac
    if [ "$why" = captain ]; then
      # shellcheck disable=SC2329 # run_task's pass calls the stand-in.
      assert_equals held "$(_fm_sr_captain_held() { return 0; }; run_task $((T0 + 3 * HOUR + 300)))" 'a captain hold holds the run'
    else
      assert_equals held "$(run_task $((T0 + 3 * HOUR + 300)))" "this holds the run: $why"
    fi
    assert_equals 2 "$(relaunches)" "no session starts: $why"
    assert_equals 0 "$(runner_closes)" "and the runner closes nothing: $why"
    rm -f "$STATE/w1.inbox/1.msg"
    ledger_off
  done <<'EOF'
1|paused|waiting for develop to be rebuilt|a genuine wait with the item ticked
1|paused [on=external]|waiting for the next session|another tag
1|paused [on=reviewer]|ready for session 4|another tag
1|paused [wait=job]|waiting for the next session|a job wait
1|paused|waiting for the next session|older
0|paused|waiting for the next session, which builds item 2|the item not ticked
1|paused|waiting for the next session|decision
1|paused|waiting for the next session|blocker
1|paused|waiting for the next session|failure
1|paused|waiting for the next session|steer
1|paused|waiting for the next session|captain
1|paused|session 11 was given item 7, which cannot pass yet|session-11
1|paused|waiting for session 41|a later session that is not the next
1|paused|waiting for the next session|review
EOF
  pass 'a genuine pause, another tag, an older pause, an item not ticked, a decision, a blocker, a failure, a steer, a captain hold, and a review session all hold the run'
}

test_eligible_pause_waits_for_the_turn_to_end() {
  local shell='[{"id":"b1","type":"shell","status":"running","command":"pytest"}]'
  # A pause the runner would close still waits while the worker is busy, its
  # idle turn has not settled, or it left background work behind.
  pause_build
  session_three_pauses 1 paused 'waiting for the next session, which builds item 2'
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + 3 * HOUR)) > "$STATE/w1.busy-state"
  assert_equals busy "$(run_task $((T0 + 3 * HOUR + 300)))" 'a busy worker keeps its pause'
  idle_at $((T0 + 3 * HOUR + 250))
  assert_equals settling "$(run_task $((T0 + 3 * HOUR + 300)))" 'an idle turn not yet settled keeps its pause'
  idle_at $((T0 + 3 * HOUR))
  stop_payload "$shell" '[]'
  assert_equals background "$(run_task $((T0 + 3 * HOUR + 300)))" 'a turn that left background work keeps its pause'
  assert_equals 2 "$(relaunches)" 'no session starts while the turn has not ended'
  assert_equals 0 "$(runner_closes)" 'and the runner closes nothing'
  assert_equals 3 "$(rec session)" 'session 3 stays open'
  stop_payload '[]' '[]'
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 400)))" 'once the turn has ended clean, the pause is closed'
  assert_equals 1 "$(runner_closes)" 'once'
  ledger_off
  pass "an eligible pause waits until the session's turn has ended, settled, with no background work"
}

test_pause_reads_only_the_committed_progress() {
  # The item ticked only in the working copy is not done.
  pause_build
  session_three_pauses 0 paused 'waiting for the next session, which builds item 2'
  sed -i.bak 's/- \[ \] 2. resume (tried)/- [x] 2. resume/' "$WORKTREE/PROGRESS.md" && rm -f "$WORKTREE/PROGRESS.md.bak"
  grep -q '^- \[x\] 2. resume$' "$WORKTREE/PROGRESS.md" || fail 'the working copy was not ticked'
  assert_equals held "$(run_task $((T0 + 3 * HOUR + 300)))" 'an item ticked only in the working copy keeps the pause'
  assert_equals 0 "$(runner_closes)" 'and the runner closes nothing'
  git -C "$WORKTREE" commit -q -am 'item 2'
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 400)))" 'once the tick is committed the pause is closed'
  ledger_off
  # A plan complete only in the working copy is not complete.
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  PLAN="$(plan_entry 1 'tests/test_pieces.py')"
  progress 'one entry' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  PLAN="$(plan_entry 1 'tests/test_pieces.py')$(plan_entry 2 'tests/test_resume.py')$(plan_entry 3 'tests/test_sweep.py')"
  progress 'whole plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + HOUR))
  export FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  git -C "$WORKTREE" reset -q --soft HEAD~1
  printf 'paused [at=%s]: waiting for the next session\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'a plan complete only in the working copy keeps the pause'
  assert_equals 0 "$(runner_closes)" 'and the runner closes nothing'
  git -C "$WORKTREE" commit -q -m 'whole plan'
  assert_equals relaunched "$(run_task $((T0 + HOUR + 400)))" 'once the plan is committed the pause is closed'
  pass 'only the committed PROGRESS.md shows a session its job done'
}

test_closed_pause_can_be_reasserted() {
  # Session 3's pause is closed; session 4 finds the wait real, pauses again
  # with its tag, and that pause holds the run.
  pause_build
  session_three_pauses 1 'paused [on=other-work]' 'item 11 is the next session'
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'session 4 starts'
  next_session 4 ''
  printf 'paused [on=other-work] [at=%s]: item 3 needs the storage PR, not merged yet\n' $((T0 + 4 * HOUR - 60)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + 4 * HOUR + 300)))" 'the pause session 4 asserts again holds the run'
  assert_equals 3 "$(relaunches)" 'no fifth session starts'
  assert_equals 1 "$(runner_closes)" 'the runner closes only the first pause'
  assert_contains "$(status_declared_wait_line "$STATE/w1.status")" 'item 3 needs the storage PR' 'and the new pause reads as open'
  assert_equals held "$(run_task $((T0 + 6 * HOUR)))" 'it keeps holding on later passes'
  ledger_off
  pass "a wait the closed pause's words named can be asserted again and holds"
}

test_brief_says_finished_sessions_end_without_a_pause() {
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  assert_contains "$(fm_session_runner_brief_section fm/w1)" \
    'End a finished session by ending your turn, with no `paused` line: a pause is only for something the next session cannot start without, and carries its `[on=…]` tag.' \
    "the brief's Session by session part says how a finished session ends"
  pass 'the brief says a finished session ends without a pause'
}

# --- stops only a plan can fix go to the architect (STOPS) ----------------------

BOARD=$TMP_ROOT/board-standin
BOARD_CALLS=$TMP_ROOT/board-calls
cat > "$BOARD" <<'EOF'
#!/usr/bin/env bash
sleep "${FM_TEST_BOARD_SLEEP:-0}"
{ printf 'CALL\n'; printf '%s\n' "$@"; } >> "$FM_TEST_BOARD_CALLS"
exit "${FM_TEST_BOARD_RC:-0}"
EOF
chmod +x "$BOARD"
export FM_TEST_BOARD_CALLS=$BOARD_CALLS
# The detached step that sends a stop's question runs inside the pass here, so
# a case reads what it sent at once; test_stop_question_is_sent_detached runs
# the real one.
REAL_ASK_LAUNCH=$(declare -f _fm_sr_ask_launch)
# shellcheck disable=SC2329 # the pass calls the stand-in.
_fm_sr_ask_launch() { fm_session_runner_ask "$@" >/dev/null 2>&1 || true; }

# board_on [extra config lines...]: this home names the board stand-in and its
# roster id, beside the given session-runner lines.
board_on() {
  : > "$BOARD_CALLS"
  { printf 'climb-board=%s\nclimb-board-as=mate-main\n' "$BOARD"; printf '%s\n' "$@"; } > "$CONFIG/session-runner"
}
board_asks() { grep -c '^CALL$' "$BOARD_CALLS" 2>/dev/null | tr -d ' '; }
board_args() { awk '/^CALL$/ { n++; next } n == 1' "$BOARD_CALLS" | head -n 7 | paste -sd ' ' -; }
board_text() { awk '/^CALL$/ { n++; next } n == 1' "$BOARD_CALLS" | sed -n 8p; }
go_on() {  # <stop> [sessions: accepted and ignored]
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG \
    "$ROOT/bin/fm-session-runner.sh" go-on w1 --stop "$1" ${2:+--sessions "$2"}
}
stop_at() { ledger_rows 'select(.event == "build.stopped") | .at' | tail -n 1; }
run_waits() { ledger_rows 'select(.event == "task.waiting" and .key == "fm:run") | [.on, .at]' | paste -sd ' ' -; }

# stop_case <kind>: a build of w1 that the next pass stops at that kind of
# stop, the ledger on and the board named. Prints the session the stop is after.
stop_case() {
  reset
  ledger_on
  case "$1" in
    token-cap) board_on max-tokens=100; session_one; printf '1\n' ;;
    no-progress)
      board_on
      session_one
      run_task $((T0 + HOUR + 300)) >/dev/null
      next_session 2 'tried 2' '- [x] 1. upload in pieces' '- [ ] 2. resume (tried once)' '- [ ] 3. sweep'
      run_task $((T0 + 2 * HOUR + 300)) >/dev/null
      next_session 3 ''
      run_task $((T0 + 3 * HOUR + 300)) >/dev/null
      next_session 4 ''
      printf '4\n'
      ;;
    step-up-failed)
      board_on quick-check=0
      planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium'
      run_task $((T0 + 120)) >/dev/null
      planned_session_one
      run_task $((T0 + HOUR + 300)) >/dev/null
      next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
      run_task $((T0 + 2 * HOUR + 300)) >/dev/null
      next_session 3 ''
      run_task $((T0 + 3 * HOUR + 300)) >/dev/null
      next_session 4 ''
      run_task $((T0 + 4 * HOUR + 300)) >/dev/null
      next_session 5 ''
      printf '5\n'
      ;;
    plan-incomplete)
      board_on
      planned_brief
      run_task $((T0 + 120)) >/dev/null
      PLAN="$(plan_entry 1 'tests/test_pieces.py')"
      progress 'part of the plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
      next_session 1 ''
      run_task $((T0 + HOUR + 300)) >/dev/null
      next_session 2 ''
      printf '2\n'
      ;;
    floor-unmet)
      board_on
      planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium; range claude-haiku-5-5–claude-sonnet-5-5'
      run_task $((T0 + 120)) >/dev/null
      planned_session_one '' '' '' concurrency
      printf '1\n'
      ;;
  esac
}

# stop_now <kind>: the time the next pass of stop_case runs at.
stop_now() {
  case "$1" in
    token-cap | floor-unmet) printf '%s\n' $((T0 + HOUR + 300)) ;;
    no-progress) printf '%s\n' $((T0 + 4 * HOUR + 300)) ;;
    step-up-failed) printf '%s\n' $((T0 + 5 * HOUR + 300)) ;;
    plan-incomplete) printf '%s\n' $((T0 + 2 * HOUR + 300)) ;;
  esac
}

test_stop_only_a_plan_can_fix_asks_the_architect() {
  local kind answer n now
  while IFS='|' read -r kind answer; do
    [ "$kind" != floor-unmet ] || PROJECT=$TMP_ROOT/projects/darkpoolz
    n=$(stop_case "$kind")
    now=$(stop_now "$kind")
    assert_equals "$answer" "$(run_task "$now")" "the pass stops: $kind"
    PROJECT=$TMP_ROOT/projects/widgets
    assert_equals "[\"architect\",$now]" "$(run_waits)" "the run's wait is on the architect: $kind"
    assert_equals "$now" "$(stop_at)" "and carries the stop's own time: $kind"
    assert_equals 1 "$(board_asks)" "the architect is asked once: $kind"
    assert_equals "ask --from mate-main --to architect-widgets --id fm-stop-w1-s$n" "$(board_args)" \
      "by the Bridge's ask, from this home's roster id, with an id from the task and the stop's session: $kind"
    assert_contains "$(board_text)" "stopped after session $n: $(rec reason)." "the question says why it stopped: $kind"
    assert_contains "$(board_text)" "bin/fm-session-runner.sh go-on w1 --stop $n" "and gives the line to paste: $kind"
    assert_contains "$(wakes)" "architect-widgets was asked (question fm-stop-w1-s$n)" "firstmate is told whom it waits on: $kind"
    assert_contains "$(wakes)" "run bin/fm-session-runner.sh go-on w1 --stop $n" "and what to do with each answer: $kind"
    assert_equals stopped "$(run_task $((now + 600)))" "a second pass reads the stop: $kind"
    assert_equals 1 "$(board_asks)" "and asks nothing more: $kind"
    assert_equals 1 "$(wakes | wc -l | tr -d ' ')" "nor wakes firstmate again: $kind"
    ledger_off
  done <<'EOF'
token-cap|max-tokens
no-progress|no-progress
step-up-failed|no-progress
plan-incomplete|no-progress
floor-unmet|floor-unmet
EOF
  pass 'a cap, no item moving, a failed step-up, a plan never complete, and a spec naming no model an item needs each ask the architect once'
}

test_firstmates_stops_stay_with_firstmate() {
  local now=$((T0 + HOUR + 300))
  # A failed relaunch.
  reset
  ledger_on
  board_on
  session_one
  FM_TEST_RELAUNCH_FAIL=1 run_task "$now" >/dev/null
  assert_equals "[\"firstmate\",$now]" "$(run_waits)" "a failed relaunch waits on firstmate"
  assert_equals 0 "$(board_asks)" 'and asks no architect'
  ledger_off
  # Every item passing without a PR.
  reset
  ledger_on
  board_on
  progress 'all' '- [x] 1. a' '- [x] 2. b'
  idle_at $((T0 + HOUR))
  assert_equals all-passing "$(run_task "$now")" 'all passing without a PR stops'
  assert_equals "[\"firstmate\",$now]" "$(run_waits)" "it waits on firstmate"
  assert_equals 0 "$(board_asks)" 'and asks no architect'
  assert_contains "$(go_on 1 1 2>&1)" 'stopped where firstmate must act' 'and go-on refuses it'
  ledger_off
  # No checklist.
  reset
  ledger_on
  board_on
  idle_at $((T0 + HOUR))
  assert_equals no-progress-file "$(run_task "$now")" 'no checklist stops'
  assert_equals "[\"firstmate\",$now]" "$(run_waits)" "it waits on firstmate"
  assert_equals 0 "$(board_asks)" 'and asks no architect'
  ledger_off
  pass "a failed relaunch, no pull request, and no checklist stay on firstmate"
}

test_question_that_cannot_be_sent_goes_to_firstmate() {
  local why now=$((T0 + HOUR + 300))
  while IFS='|' read -r why; do
    stop_case token-cap >/dev/null
    case "$why" in
      'no board command') printf 'max-tokens=100\nclimb-board-as=mate-main\n' > "$CONFIG/session-runner" ;;
      'no roster id') printf 'max-tokens=100\nclimb-board=%s\n' "$BOARD" > "$CONFIG/session-runner" ;;
    esac
    if [ "$why" = 'the Bridge refused it' ]; then
      assert_equals max-tokens "$(FM_TEST_BOARD_RC=1 run_task "$now")" "the cap stops the run: $why"
      assert_equals 1 "$(board_asks)" 'the Bridge was asked once'
    else
      assert_equals max-tokens "$(run_task "$now")" "the cap stops the run: $why"
      assert_equals 0 "$(board_asks)" "nothing is sent: $why"
    fi
    assert_equals "[\"architect\",$now] [\"firstmate\",$now]" "$(run_waits)" \
      "the wait moves to firstmate with the stop's time: $why"
    assert_contains "$(wakes)" 'the question to architect-widgets could not be sent' "firstmate is told: $why"
    assert_contains "$(wakes)" "--id fm-stop-w1-s1, and act on its answer" 'with how to send it'
    assert_contains "$(wakes)" 'Answer with one of: go on (firstmate' 'and its text'
    assert_equals stopped "$(FM_TEST_BOARD_RC=0 run_task $((now + 600)))" 'a later pass reads the stop'
    [ "$why" != 'the Bridge refused it' ] || assert_equals 1 "$(board_asks)" 'and does not try again'
    assert_equals 1 "$(wakes | wc -l | tr -d ' ')" 'nor wakes firstmate again'
    ledger_off
  done <<'EOF'
no board command
no roster id
the Bridge refused it
EOF
  pass "a question that cannot be sent puts the wait on firstmate, with its text, once"
}

ask_state() { fm_session_runner_ask_get "$STATE" w1 state; }

test_stop_question_is_sent_detached() {
  local now=$((T0 + HOUR + 300)) began i
  stop_case token-cap >/dev/null
  eval "$REAL_ASK_LAUNCH"
  began=$SECONDS
  # The Bridge takes 20 seconds to answer; the pass does not wait for it.
  assert_equals max-tokens "$(FM_TEST_BOARD_SLEEP=20 run_task "$now")" 'the cap stops the run'
  [ $((SECONDS - began)) -lt 20 ] || fail 'the pass waited for the Bridge'
  assert_equals "[\"architect\",$now]" "$(run_waits)" 'the wait is on the architect while the question goes'
  for i in $(seq 1 120); do
    [ "$(ask_state)" != sent ] || break
    sleep 0.5
  done
  assert_equals sent "$(ask_state)" 'the detached step sent the question'
  assert_equals 1 "$(board_asks)" 'once'
  assert_equals 0 "$(wakes | grep -c .)" 'firstmate is not told before a pass reads it'
  assert_equals stopped "$(run_task $((now + 60)))" 'the next pass reads the stop'
  assert_contains "$(wakes)" 'architect-widgets was asked (question fm-stop-w1-s1)' 'and tells firstmate whom it waits on'
  assert_equals stopped "$(run_task $((now + 120)))" 'a later pass'
  assert_equals 1 "$(wakes | grep -c .)" 'tells firstmate nothing more'
  assert_equals 1 "$(board_asks)" 'and asks nothing more'
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { fm_session_runner_ask "$@" >/dev/null 2>&1 || true; }
  ledger_off
  pass "a stop's question is sent by a detached step, so a slow Bridge does not hold up the pass"
}

test_stop_question_lost_on_the_way_goes_to_firstmate() {
  local now=$((T0 + HOUR + 300)) dead
  # The step that sends the question never starts.
  stop_case token-cap >/dev/null
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { :; }
  assert_equals max-tokens "$(run_task "$now")" 'the cap stops the run'
  assert_equals pending "$(ask_state)" 'the question waits to be sent'
  assert_equals stopped "$(run_task $((now + 60)))" 'a pass inside the grace'
  assert_equals "[\"architect\",$now]" "$(run_waits)" 'leaves the wait on the architect'
  assert_equals 0 "$(wakes | grep -c .)" 'and tells firstmate nothing yet'
  assert_equals stopped "$(run_task $((now + 180)))" 'a pass after the grace'
  assert_equals "[\"architect\",$now] [\"firstmate\",$now]" "$(run_waits)" "moves the wait to firstmate with the stop's time"
  assert_contains "$(wakes)" 'could not be sent (the step that sends it never started)' 'and tells firstmate why'
  assert_contains "$(wakes)" 'Answer with one of: go on (firstmate' 'with the question'
  assert_equals 0 "$(board_asks)" 'nothing was sent'
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 1 && fail 'a sending step that starts late sends anyway'
  assert_equals 0 "$(board_asks)" 'a late sending step sends nothing'
  assert_equals stopped "$(run_task $((now + 600)))" 'a later pass'
  assert_equals 1 "$(wakes | grep -c .)" 'tells firstmate nothing more'
  ledger_off
  # The step dies while sending.
  stop_case token-cap >/dev/null
  ( exit 0 ) &
  dead=$!
  wait "$dead"
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { fm_session_runner_ask_set "$2" "$4" state=sending "pid=$dead"; }
  assert_equals max-tokens "$(run_task "$now")" 'the cap stops the run'
  assert_equals "[\"architect\",$now] [\"firstmate\",$now]" "$(run_waits)" 'a sending step found gone moves the wait to firstmate'
  assert_contains "$(wakes)" 'it may or may not have reached the Bridge' 'saying it may have been sent'
  ledger_off
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { fm_session_runner_ask "$@" >/dev/null 2>&1 || true; }
  pass "a question whose sending step never started or died goes to firstmate with its text, once"
}

test_ask_cannot_claim_a_later_stop() (
  local now=$((T0 + HOUR + 300))
  stop_case token-cap >/dev/null
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { :; }
  assert_equals max-tokens "$(run_task "$now")" 'session 1 stops'
  go_on 1 1 >/dev/null || fail 'go-on was refused'
  FM_TEST_NEXT_START=$((now + 900))
  assert_equals relaunched "$(run_task "$FM_TEST_NEXT_START")" 'the runner starts session 2'
  idle_at $((T0 + 2 * HOUR))
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 2 * HOUR + 300)))" 'session 2 stops'
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 1 || true
  assert_equals 0 "$(board_asks)" 'the delayed session 1 step sends nothing for session 2'
  assert_equals pending "$(ask_state)" 'session 2 still has its own question waiting'
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 2 || fail 'the session 2 step could not send'
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 2 || true
  assert_equals 1 "$(board_asks)" 'session 2 sends once despite a second try'
  assert_contains "$(board_args)" '--id fm-stop-w1-s2' 'the question belongs to session 2'
  ledger_off
  pass 'an ask step can send once, and only for the stop it was launched for'
)

test_ask_claim_excludes_settlement() (
  local now=$((T0 + HOUR + 300))
  stop_case token-cap >/dev/null
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { :; }
  assert_equals max-tokens "$(run_task "$now")" 'the run stops with an ask pending'
  # Interleave a real tick (wall clock is past the grace period) as the
  # sender reads the question, before it would send to the Bridge.
  # shellcheck disable=SC2329 # the ask step calls the stand-in.
  cat() {
    if [ "$1" = "$DATA/w1/stop-question.txt" ]; then
      touch "$TMP_ROOT/ask-read"
      "$ROOT/bin/fm-session-runner.sh" tick
    fi
    command cat "$@"
  }
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 1 || fail 'the ask step could not send'
  [ -f "$TMP_ROOT/ask-read" ] || fail 'the competing tick did not run'
  assert_equals 1 "$(board_asks)" 'the Bridge was asked once'
  assert_equals "[\"architect\",$now]" "$(run_waits)" 'the competing tick did not tell firstmate to send it too'
  assert_equals sent "$(ask_state)" 'the ask is sent, not prematurely settled'
  ledger_off
  pass 'a tick cannot hand off a question while the ask step claims it'
)

test_ask_cannot_send_after_interrupted_handoff() (
  local now=$((T0 + HOUR + 300)) real_set
  stop_case token-cap >/dev/null
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_ask_launch() { :; }
  assert_equals max-tokens "$(run_task "$now")" 'the run stops with an ask pending'
  real_set=$(declare -f fm_session_runner_ask_set)
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  fm_session_runner_ask_set() {
    case " $* " in *' state=told '*) exit 1 ;; esac
    _fm_sr_kv_write "$(_fm_sr_ask_rec "$1" "$2")" "${@:3}"
  }
  ( run_task $((now + 180)) >/dev/null )
  eval "$real_set"
  assert_contains "$(wakes)" 'the step that sends it never started' 'firstmate has already been asked to send it'
  fm_session_runner_ask "$CONFIG" "$STATE" "$DATA" w1 1 || true
  assert_equals 0 "$(board_asks)" 'the late step sends nothing even before the told write'
  assert_equals stopped "$(run_task $((now + 240)))" 'the next pass finishes settling the stop'
  assert_equals told "$(ask_state)" 'the handoff is marked told'
  ledger_off
  pass 'a late ask cannot send after a pass handed it off but did not mark it told'
)

# A pass that ends part way through a stop, at each step from the ask record
# to telling firstmate: the next pass settles it, with one stop record and
# the wait on firstmate at the stop's time (or the architect's when sent).
test_stop_left_part_way_is_settled_by_the_next_pass() {
  local now=$((T0 + HOUR + 300)) where real_set real_report real_wake
  real_set=$(declare -f fm_session_runner_ask_set)
  real_report=$(declare -f _fm_sr_write_report)
  real_wake=$(declare -f fm_wake_append)
  for where in report pending; do
    stop_case token-cap >/dev/null
    # shellcheck disable=SC2329 # the pass calls the stand-ins.
    case "$where" in
      report) _fm_sr_write_report() { exit 1; } ;;
      pending) fm_session_runner_ask_set() { case " $* " in *' state=pending '*) exit 1 ;; esac; _fm_sr_kv_write "$(_fm_sr_ask_rec "$1" "$2")" "${@:3}"; } ;;
    esac
    # The pass runs in a subshell, as a pass that ends ends only itself.
    ( run_task "$now" >/dev/null )
    eval "$real_set"
    eval "$real_report"
    assert_equals staged "$(ask_state)" "the pass ended with the ask staged: $where"
    assert_equals stopped "$(rec outcome)" "the run is stopped: $where"
    assert_equals stopped "$(run_task $((now + 60)))" "the next pass reads the stop: $where"
    assert_equals 1 "$(ledger_rows 'select(.event == "build.stopped") | .at' | grep -c "^$now\$")" \
      "the ledger holds the stop once, at its time: $where"
    assert_equals "[\"firstmate\",$now]" "$(run_waits | awk '{ print $NF }')" "the wait is on firstmate at the stop's time: $where"
    assert_contains "$(wakes)" 'the pass that stopped the run ended before handing the question on' "firstmate is told why: $where"
    assert_contains "$(wakes)" 'Answer with one of: go on (firstmate' "with the question: $where"
    [ -f "$DATA/w1/session-runner-report.md" ] || fail "the report was written: $where"
    assert_equals 0 "$(board_asks)" "nothing was sent: $where"
    assert_equals stopped "$(run_task $((now + 600)))" "a later pass: $where"
    assert_equals 1 "$(wakes | grep -c .)" "tells firstmate nothing more: $where"
    ledger_off
  done
  # The pass ends after reading a sent or failed ask but before queuing the
  # wake: the next pass tells firstmate, once.
  for where in sent failed; do
    stop_case token-cap >/dev/null
    [ "$where" = sent ] || printf 'max-tokens=100\nclimb-board-as=mate-main\n' > "$CONFIG/session-runner"
    # shellcheck disable=SC2329 # the pass calls the stand-in.
    fm_wake_append() { exit 1; }
    # The pass runs in a subshell, as a pass that ends ends only itself.
    ( run_task "$now" >/dev/null )
    eval "$real_wake"
    assert_equals "$where" "$(ask_state)" "the ask is not marked told: $where"
    assert_equals 0 "$(wakes | grep -c .)" "no wake was queued: $where"
    assert_equals stopped "$(run_task $((now + 60)))" "the next pass reads the stop: $where"
    assert_equals told "$(ask_state)" "and marks it told: $where"
    assert_equals 1 "$(wakes | grep -c .)" "after telling firstmate, once: $where"
    if [ "$where" = sent ]; then
      assert_equals "[\"architect\",$now]" "$(run_waits)" 'the wait stays on the architect'
    else
      assert_contains "$(run_waits)" "[\"firstmate\",$now]" "the wait is on firstmate at the stop's time"
    fi
    ledger_off
  done
  pass 'a pass that ends part way through a stop leaves it for the next pass, which settles it once'
}

test_go_on_after_a_missing_model_waits_for_the_spec() {
  local snap now
  PROJECT=$TMP_ROOT/projects/darkpoolz
  stop_case floor-unmet >/dev/null
  now=$(stop_now floor-unmet)
  assert_equals floor-unmet "$(run_task "$now")" 'the spec names no model the item needs'
  PROJECT=$TMP_ROOT/projects/widgets
  snap=$(cat "$STATE/w1.session-runner")
  assert_contains "$(go_on 1 1 2>&1)" 'w1 cannot go on yet:' 'go-on on an unchanged spec is refused'
  assert_equals "$snap" "$(cat "$STATE/w1.session-runner")" 'and changes nothing'
  assert_equals "[\"architect\",$now]" "$(run_waits)" 'the wait stays on the architect'
  sed 's/^Models: .*/Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium/' "$ISSUE_DIR/body" > "$ISSUE_DIR/body.new"
  mv "$ISSUE_DIR/body.new" "$ISSUE_DIR/body"
  go_on 1 1 >/dev/null || fail 'go-on was refused after the spec changed'
  FM_TEST_NEXT_START=$((now + 900))
  assert_equals relaunched "$(run_task $((now + 900)))" 'once the spec names the model, the next pass starts the session'
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'on that model'
  ledger_off
  # A run that stops again before the session go-on granted starts is
  # firstmate's, and the old answer cannot set it going again.
  PROJECT=$TMP_ROOT/projects/darkpoolz
  stop_case floor-unmet >/dev/null
  run_task "$now" >/dev/null
  fm_session_runner_set "$STATE" w1 go_on=1
  assert_equals floor-unmet "$(run_task $((now + 900)))" 'the pass meets the same stop'
  PROJECT=$TMP_ROOT/projects/widgets
  assert_equals '' "$(rec stop_kind)" "the stop is firstmate's"
  assert_contains "$(rec reason)" "the architect's go-on after session 1 could not start a session" 'saying why'
  assert_contains "$(run_waits)" "[\"firstmate\",$((now + 900))]" 'its wait is on firstmate'
  assert_equals 1 "$(board_asks)" 'and the architect is not asked again'
  assert_contains "$(go_on 1 1 2>&1)" 'stopped where firstmate must act' 'the same answer is refused'
  ledger_off
  pass "go-on after a spec naming no model waits for the spec to name one, and a stop before the granted session is firstmate's"
}

test_cap_without_a_model_above_promises_no_step_up() {
  reset
  ledger_on
  board_on quick-check=0
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium' 'Planned: 3 items, 4 sessions, about 5 hours'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  next_session 4 ''
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 4 * HOUR + 300)))" 'the token limit is reached with item 2 stuck'
  assert_equals '' "$(rec due_step)" 'no step-up is due when no model is above'
  assert_not_contains "$(board_text)" 'due its step-up' 'and the question promises none'
  go_on 4 1 >/dev/null || fail 'go-on was refused'
  FM_TEST_NEXT_START=$((T0 + 4 * HOUR + 900))
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 900)))" 'the session after go-on starts'
  assert_equals 5 "$(rec session)" 'session 5'
  ledger_off
  pass 'a token stop with no model above promises no step-up, and go-on starts the session'
}

test_question_keeps_reason_and_answers_within_its_length() {
  local text i checklist='' tried=''
  # A stop before any item has started: the planning session meets the cap.
  reset
  board_on
  planned_brief
  run_task $((T0 + 120)) >/dev/null
  fm_session_runner_set "$STATE" w1 max_tokens=1
  transcript p1 $((T0 + 600)) 10 900 4000 2000
  PLAN="$(plan_entry 1 'tests/test_pieces.py')"
  progress 'part of the plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 1 ''
  assert_equals max-tokens "$(run_task $((T0 + HOUR + 300)))" 'the planning session meets the token limit'
  text=$(board_text)
  [ "${#text}" -le 2000 ] || fail "the question is ${#text} characters"
  assert_contains "$text" "The build w1 of $SPEC_URL stopped after session 1: the 1-token cap is reached with items 1,2,3 still failing." 'it names the build, its spec, and why it stopped'
  assert_contains "$text" 'Items passing: 0 of 3. It was still planning, so no item had started.' 'how many items pass, and that none had started'
  assert_contains "$text" 'Sessions so far: 1 plan on claude-opus-5-5.' 'and the sessions with their models'
  assert_contains "$text" "Full report: $DATA/w1/session-runner-report.md." 'and where the full report is'
  assert_contains "$text" 'the spec must change: what; leave it stopped' 'and the answers'
  # A stop with 30 failing items and a long record of what was tried.
  reset
  board_on max-tokens=100
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + 60)) > "$STATE/w1.busy-state"
  assert_equals busy "$(run_task $((T0 + 120)))" 'the first pass records session 1 while it works'
  fm_session_runner_set "$STATE" w1 item=2
  for i in $(seq 1 31); do
    if [ "$i" = 1 ]; then checklist="$checklist- [x] $i. item $i"$'\n'; else checklist="$checklist- [ ] $i. item $i"$'\n'; fi
  done
  for i in $(seq 1 60); do
    tried="$tried- item 2: try $i put the resume offset in a header and the test still read zero bytes back,$(printf ' because the store rounds the offset down to its block size%.0s' 1 2 3 4 5 6)"$'\n'
  done
  printf '# Progress\n\n## Done when\n\n%s\n## Tried and failed\n\n%s' "$checklist" "$tried" > "$WORKTREE/PROGRESS.md"
  git -C "$WORKTREE" add PROGRESS.md
  git -C "$WORKTREE" commit -q -m 'item 1, and tries at item 2'
  transcript s1 $((T0 + 600)) 100 2000 50000 30000
  idle_at $((T0 + HOUR))
  FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  assert_equals max-tokens "$(run_task $((T0 + HOUR + 300)))" 'the cap stops a build with 30 items failing'
  text=$(board_text)
  [ "${#text}" -le 2000 ] || fail "the question is ${#text} characters"
  assert_contains "$text" "stopped after session 1: the 100-token cap is reached with items $(seq 2 31 | LC_ALL=C sort | paste -sd, -) still failing." 'the whole reason is kept'
  assert_contains "$text" 'Items passing: 1 of 31. It was on item 2 (2. item 2).' 'with the items passing and the item it was on'
  assert_contains "$text" 'What its last sessions tried, from PROGRESS.md: item 2: try 55 put the resume offset' 'what was tried, from PROGRESS.md'
  assert_contains "$text" '...' 'cut to fit'
  assert_contains "$text" 'Answer with one of: go on (firstmate then runs: bin/fm-session-runner.sh go-on w1 --stop 1); the spec must change: what; leave it stopped (the branch is kept and nothing is merged).' \
    'and every answer kept whole'
  # An item whose title alone is longer than the question may be.
  reset
  board_on max-tokens=100
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + 60)) > "$STATE/w1.busy-state"
  run_task $((T0 + 120)) >/dev/null
  fm_session_runner_set "$STATE" w1 item=1
  printf '# Progress\n\n## Done when\n\n- [ ] 1. %s\n- [ ] 2. resume\n\n## Tried and failed\n\n- item 1: tried the short path\n' \
    "$(printf 'a very long title %.0s' $(seq 1 150))" > "$WORKTREE/PROGRESS.md"
  git -C "$WORKTREE" add PROGRESS.md
  git -C "$WORKTREE" commit -q -m 'a long title'
  transcript s1 $((T0 + 600)) 100 2000 50000 30000
  idle_at $((T0 + HOUR))
  assert_equals max-tokens "$(run_task $((T0 + HOUR + 300)))" 'the cap stops a build whose item has a 2,500-character title'
  text=$(board_text)
  [ "${#text}" -le 2000 ] || fail "the question is ${#text} characters"
  assert_contains "$text" 'stopped after session 1: the 100-token cap is reached with items 1,2 still failing.' 'the reason is kept'
  assert_contains "$text" "Full report: $DATA/w1/session-runner-report.md." 'and the report path'
  assert_contains "$text" 'Answer with one of: go on (firstmate then runs: bin/fm-session-runner.sh go-on w1 --stop 1); the spec must change: what; leave it stopped (the branch is kept and nothing is merged).' \
    'and every answer, after a title longer than the question'
  pass 'the question keeps the reason and the answers within 2,000 characters'
}

test_go_on_starts_the_next_session() {
  local kind n now before out
  while IFS='|' read -r kind; do
    n=$(stop_case "$kind")
    now=$(stop_now "$kind")
    run_task "$now" >/dev/null
    assert_equals stopped "$(rec outcome)" "the run is stopped: $kind"
    before=$(relaunches)
    out=$(go_on "$n" 1) || fail "go-on was refused after $kind: $out"
    assert_contains "$out" "w1 goes on from session $n: its count of empty sessions starts again, it may use" "go-on says what it set: $kind"
    assert_equals "$before" "$(relaunches)" "go-on itself starts nothing: $kind"
    assert_equals '' "$(ledger_rows 'select(.event == "task.waiting" and .key == "fm:run" and .on == null) | .key' | sed -n 2p)" 'one closing record'
    assert_contains "$(run_waits)" 'null' "the wait closes at go-on: $kind"
    FM_TEST_NEXT_START=$((now + 900))
    assert_equals relaunched "$(run_task $((now + 900)))" "the next pass starts one session: $kind"
    assert_equals $((before + 1)) "$(relaunches)" "exactly one: $kind"
    assert_equals $((n + 1)) "$(rec session)" "the run moves on from the stop: $kind"
    assert_equals "$n" "$(wc -l < "$DATA/w1/sessions.jsonl" | tr -d ' ')" "the stopped session is not closed again: $kind"
    assert_contains "$(last_call)" "The run stopped after session $n (" "the note says the run had stopped: $kind"
    assert_contains "$(last_call)" 'its architect said to go on.' "and that its architect said go on: $kind"
    assert_equals busy "$(run_task $((now + 900)))" "a pass at the same moment starts no second session: $kind"
    assert_equals $((before + 1)) "$(relaunches)" "still one: $kind"
    ledger_off
  done <<'EOF'
token-cap
no-progress
step-up-failed
plan-incomplete
EOF
  pass 'go-on after each kind of stop starts one session at the next pass'
}

test_go_on_is_used_by_an_outside_relaunch() {
  local now=$((T0 + HOUR + 300)) started
  stop_case token-cap >/dev/null
  assert_equals max-tokens "$(run_task "$now")" 'session 1 reaches its cap'
  go_on 1 1 >/dev/null || fail 'go-on was refused'
  started=$((now + 900))
  sed "s/^spawn_gen=.*/spawn_gen=s$started.9.9/" "$STATE/w1.meta" > "$STATE/w1.meta.tmp" && mv "$STATE/w1.meta.tmp" "$STATE/w1.meta"
  assert_equals busy "$(run_task "$started")" 'the runner adopts the already-started session'
  assert_equals 2 "$(rec session)" 'the outside relaunch starts session 2'
  assert_equals running "$(rec outcome)" 'the run is running again'
  assert_equals '' "$(rec go_on)" 'the grant was used'
  assert_equals 0 "$(relaunches)" 'the runner did not launch another session'
  idle_at $((T0 + 2 * HOUR))
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 2 * HOUR + 300)))" 'session 2 reaches the new limit'
  assert_equals architect "$(rec stop_kind)" 'this is a new architect stop, not a failed grant'
  assert_equals 2 "$(board_asks)" 'the architect is asked again'
  ledger_off
  pass 'an outside relaunch uses the go-on grant and the next cap asks the architect'
}

test_go_on_empties_the_count_and_refuses_stale_answers() {
  local recfile snap now=$((T0 + HOUR + 300))
  stop_case token-cap >/dev/null
  run_task "$now" >/dev/null
  recfile=$STATE/w1.session-runner
  snap=$(cat "$recfile")
  assert_contains "$(go_on 2 2>&1)" 'w1 last stopped after session 1, not session 2; nothing changed' 'a wrong --stop is refused'
  assert_equals "$snap" "$(cat "$recfile")" 'and changes nothing'
  go_on 1 >/dev/null || fail 'go-on with no --sessions was refused'
  assert_contains "$(go_on 1 3 2>&1)" 'w1 is already going on after its stop after session 1; nothing changed' 'a repeated answer is refused before the session starts, with or without --sessions'
  assert_equals stopped "$(rec outcome)" 'the record says stopped until the next session starts'
  FM_TEST_NEXT_START=$((now + 900))
  assert_equals relaunched "$(run_task $((now + 900)))" 'session 2 starts'
  assert_equals running "$(rec outcome)" 'and the run is running again'
  assert_contains "$(go_on 1 2>&1)" 'w1 is not stopped (it is running); nothing changed' 'a repeated answer is refused while the run goes on'
  # Three more empty sessions after go-on stop the run again.
  next_session 2 ''
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'session 2 is empty, and session 3 starts'
  assert_equals 1 "$(session_json 2 | jq .empty)" 'the count after go-on starts from none'
  assert_equals true "$(session_json 2 | jq .go_on)" 'and its row says it is the first after go-on'
  assert_equals null "$(session_json 1 | jq .go_on)" 'only that one'
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'session 3 is empty, and session 4 starts'
  next_session 4 ''
  assert_equals no-progress "$(run_task $((T0 + 4 * HOUR + 300)))" 'the third empty session after go-on stops the run'
  assert_contains "$(rec reason)" 'three sessions finished nothing: sessions 2, 3 and 4' 'naming the three since go-on'
  assert_equals 4 "$(rec stop_session)" 'the run stopped again after session 4'
  assert_equals 2 "$(board_asks)" 'and the architect is asked about the new stop'
  assert_contains "$(awk '/^CALL$/ { n++; next } n == 2' "$BOARD_CALLS" | paste -sd ' ' -)" '--id fm-stop-w1-s4' 'under its own id'
  snap=$(cat "$recfile")
  assert_contains "$(go_on 1 1 2>&1)" 'w1 last stopped after session 4, not session 1; nothing changed' 'a late answer to the first stop is refused'
  assert_equals "$snap" "$(cat "$recfile")" 'and changes nothing'
  ledger_off
  # A finished run.
  reset
  session_one
  printf 'done [at=%s]: PR https://example.test/pr/1\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  assert_equals finished "$(run_task "$now")" 'the run finishes'
  snap=$(cat "$recfile")
  assert_contains "$(go_on 1 1 2>&1)" 'w1 is not stopped (it is finished); nothing changed' 'go-on refuses a finished run'
  assert_equals "$snap" "$(cat "$recfile")" 'and changes nothing'
  # A running run.
  reset
  session_one
  run_task "$now" >/dev/null
  snap=$(cat "$recfile")
  assert_contains "$(go_on 1 1 2>&1)" 'w1 is not stopped (it is running); nothing changed' 'go-on refuses a running run'
  assert_equals "$snap" "$(cat "$recfile")" 'and changes nothing'
  pass 'go-on takes no session count, empties the count, and a late, repeated, or wrong answer, a running run, and a finished run change nothing'
}

test_go_on_sets_the_token_limit_and_renews_the_count() {
  local now n
  n=$(stop_case no-progress)
  now=$(stop_now no-progress)
  run_task "$now" >/dev/null
  fm_session_runner_set "$STATE" w1 stepped=2
  fm_session_runner_go_on "$CONFIG" "$STATE" "$DATA" w1 "$n" '' $((T0 + 2 * HOUR)) >/dev/null || fail 'go-on was refused'
  assert_equals $((43150 + 20000000)) "$(rec max_tokens)" 'tokens: the tokens used so far plus max-tokens (its default)'
  assert_equals '' "$(rec empty_sessions)" 'the count of empty sessions starts from none'
  assert_equals '' "$(rec stepped)" 'and the step-up is renewed'
  assert_equals build "$(rec phase)" 'the phase is kept'
  assert_equals '' "$(rec max_sessions)" 'no session limit is set'
  assert_equals '' "$(rec max_hours)" 'and no hours limit'
  ledger_off
  # The configured max-tokens is what each go-on adds.
  stop_case token-cap >/dev/null
  now=$((T0 + HOUR + 300))
  run_task "$now" >/dev/null
  go_on 1 >/dev/null || fail 'go-on was refused'
  assert_equals $((43150 + 100)) "$(rec max_tokens)" 'the home setting is what go-on adds'
  ledger_off
  pass 'go-on sets the token limit from the tokens used and renews the count and the step-up'
}

test_cap_on_a_due_step_up_gives_it_after_go_on() {
  local text
  reset
  ledger_on
  board_on quick-check=0
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium' 'Planned: 3 items, 4 sessions, about 5 hours'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  next_session 4 ''
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 4 * HOUR + 300)))" 'the token limit is reached on the pass item 2 is due its step-up'
  assert_equals 0 "$(ledger_rows 'select(.event == "build.step_up")' | grep -c .)" 'the cap wins: no step-up'
  text=$(board_text)
  assert_contains "$text" 'Item 2 was due its step-up to the next model up when the token limit was reached; going on gives it that step-up if it still fails.' 'the question says so'
  go_on 4 1 >/dev/null || fail 'go-on was refused'
  FM_TEST_NEXT_START=$((T0 + 4 * HOUR + 900))
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 900)))" 'the session after go-on starts'
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'on the model one up'
  assert_contains "$(last_call)" 'Item 2 was due its step-up when the run stopped.' 'and its note says why'
  assert_contains "$(last_call)" 'Build item 2 (2. resume)' 'for the stuck item'
  assert_equals 1 "$(ledger_rows 'select(.event == "build.step_up" and .item == "2")' | grep -c .)" 'recorded as a step-up'
  assert_equals '' "$(rec due_step)" 'the kept step-up is used'
  ledger_off
  # Dropped when the item has passed by the time the session after go-on launches.
  reset
  board_on quick-check=0
  planned_brief 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium'
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  next_session 4 ''
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 4 * HOUR + 300)))" 'the token limit stops the run with a step-up due'
  assert_equals 2 "$(rec due_step)" 'the step-up is kept'
  go_on 4 >/dev/null || fail 'go-on was refused'
  progress 'item 2 passes outside' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  FM_TEST_NEXT_START=$((T0 + 4 * HOUR + 900))
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 900)))" 'the session after go-on starts'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'on the normal model'
  assert_equals '' "$(rec due_step)" 'the step-up is dropped'
  assert_contains "$(cat "$DATA/w1/session-runner-report.md")" 'the step-up for item 2 was dropped: it passed before the next session started' 'and the report says so'
  pass 'a token stop on the pass of a step-up wins, says so, and go-on gives the step-up or drops it'
}

test_held_time_is_recorded_and_stops_no_build() {
  local t
  reset
  session_one
  printf 'paused [at=%s]: waiting for develop to be rebuilt\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  for t in $((T0 + HOUR + 300)) $((T0 + 5 * HOUR)) $((T0 + 9 * HOUR)); do
    assert_equals held "$(run_task "$t")" 'the run is held'
  done
  printf 'resolved [at=%s]: develop is rebuilt\n' $((T0 + 9 * HOUR + 30)) >> "$STATE/w1.status"
  FM_TEST_NEXT_START=$((T0 + 9 * HOUR + 60))
  assert_equals relaunched "$(run_task $((T0 + 9 * HOUR + 60)))" 'held 8 hours, it starts its next session: no hours limit stops it'
  assert_equals $((8 * HOUR + 30)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
    "from the session's turn end to the line that lifted the pause is left out"
  # The same for a decision, a blocker and a captain hold raised before the
  # turn ended.
  local kind orig
  orig=$(declare -f _fm_sr_captain_held)
  for kind in decision blocker captain; do
    reset
      session_one
    # shellcheck disable=SC2329 # run_task's pass calls the stand-in.
    case "$kind" in
      decision) printf 'needs-decision [key=pick] [at=%s]: which store?\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status" ;;
      blocker) printf 'blocked [key=db] [at=%s]: the test database is down\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status" ;;
      captain) _fm_sr_captain_held() { return 0; } ;;
    esac
    for t in $((T0 + HOUR + 300)) $((T0 + 5 * HOUR)) $((T0 + 9 * HOUR)); do
      assert_equals held "$(run_task "$t")" "the run is held: $kind"
    done
    case "$kind" in
      decision) printf 'resolved [key=pick] [at=%s]: postgres\n' $((T0 + 9 * HOUR + 30)) >> "$STATE/w1.status" ;;
      blocker) printf 'resolved [key=db] [at=%s]: it is back\n' $((T0 + 9 * HOUR + 30)) >> "$STATE/w1.status" ;;
      captain) eval "$orig" ;;
    esac
    FM_TEST_NEXT_START=$((T0 + 9 * HOUR + 60))
    assert_equals relaunched "$(run_task $((T0 + 9 * HOUR + 60)))" "held 8 hours by a $kind, it starts its next session"
    if [ "$kind" = captain ]; then
      assert_equals $((8 * HOUR + 60)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
        "the time held by a $kind after the turn ended is left out"
    else
      assert_equals $((8 * HOUR + 30)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
        "the time held by a $kind after the turn ended is left out, up to the line that lifted it"
    fi
  done
  # Held while the turn still runs is counted.
  reset
  session_one
  printf 'v1 gen=g1 seq=5 state=busy source=claude-hook event=prompt ts=%s\n' $((T0 + HOUR)) > "$STATE/w1.busy-state"
  printf 'needs-decision [key=pick] [at=%s]: which store?\n' $((T0 + HOUR)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + 5 * HOUR)))" 'a decision raised mid-turn holds'
  printf 'resolved [key=pick] [at=%s]: postgres\n' $((T0 + 9 * HOUR)) >> "$STATE/w1.status"
  idle_at $((T0 + 9 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 9 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 9 * HOUR + 300)))" 'a decision held while the turn still ran does not stop the build either'
  assert_equals '' "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" 'and none of its time is recorded as held after the turn'
  pass 'time held after a session ends is recorded apart from working time, and no hours limit stops a build'
}

# --- the start model (config/crew-dispatch.json's whole-spec rule) ---

START_RULES='{"rules":[{"when":"whole specs","facts":["whole-spec"],"use":[{"harness":"claude","model":"claude-sonnet-5-5","effort":"medium"},{"harness":"claude","model":"claude-opus-5-5","effort":"high"}]}]}'
ORDINARY_SHAPE='session by session — long, seam: three items that each fit one session'
ORDINARY_WHY="an ordinary item starts on the dispatch file's whole-spec model"

# start_build <rules-json|-> <models-line> [plan-session-one args...]: a fresh
# planned build whose home has these dispatch rules when its run begins (none
# for -), planned and moved on to its first build session.
start_build() {
  local rules=$1 models=$2
  shift 2
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  [ "$rules" = - ] || printf '%s\n' "$rules" > "$CONFIG/crew-dispatch.json"
  planned_brief "$models"
  run_task $((T0 + 120)) >/dev/null
  planned_session_one "$@"
  run_task $((T0 + HOUR + 300)) >/dev/null
}

test_closable_pause_keeps_its_held_time_and_words() {
  local orig words='waiting for develop to be rebuilt before the next session'
  # Three hours worked, then eight paused: the pause's time is not worked time.
  pause_build
  session_three_pauses 1 paused "$words"
  FM_TEST_NEXT_START=$((T0 + 11 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 11 * HOUR + 300)))" 'the first pass after an 8-hour pause starts the next session'
  assert_equals $((8 * HOUR + 300)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
    'the time the pause held the run is left out, though this pass released it'
  assert_contains "$(last_call)" "\"$words\"" "the next session's note carries the pause's words"
  ledger_off
  # A token stop on the pass that closes the pause keeps its words for the
  # session the architect's go-on starts.
  pause_build
  board_on quick-check=0
  session_three_pauses 1 paused "$words"
  fm_session_runner_set "$STATE" w1 max_tokens=0
  assert_equals max-tokens "$(run_task $((T0 + 3 * HOUR + 300)))" 'the token limit stops the run'
  assert_equals "$words" "$(rec pause_words)" "the pause's words are kept"
  go_on 3 1 >/dev/null || fail 'go-on was refused'
  FM_TEST_NEXT_START=$((T0 + 4 * HOUR))
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR)))" 'the session after go-on starts'
  assert_contains "$(last_call)" "Session 3 ended with this pause, which the runner closed: \"$words\"." "and its note carries the pause's words"
  assert_equals '' "$(rec pause_words)" 'which are dropped once a session has them'
  ledger_off
  # Words that cannot be kept keep the pause open.
  pause_build
  session_three_pauses 1 paused "$words"
  orig=$(declare -f fm_session_runner_set)
  eval "$(printf '%s\n' "$orig" | sed '1s/fm_session_runner_set/_real_runner_set/')"
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  fm_session_runner_set() { case " $* " in *' pause_words='[!\ ]*) return 1 ;; esac; _real_runner_set "$@"; }
  assert_equals held "$(run_task $((T0 + 3 * HOUR + 300)))" "a pause whose words cannot be kept holds the run"
  eval "$orig"
  assert_equals 3 "$(rec session)" 'no session starts'
  assert_equals 0 "$(runner_closes)" 'and the pause is not closed'
  assert_contains "$(status_declared_wait_line "$STATE/w1.status")" "$words" 'it stays open'
  ledger_off
  # A pass that ends just after closing the pause: the words are kept, and
  # the next pass starts the session with them.
  pause_build
  session_three_pauses 1 paused "$words"
  orig=$(declare -f fm_wake_status_append_self_announced)
  eval "$(printf '%s\n' "$orig" | sed '1s/fm_wake_status_append_self_announced/_real_self_announced/')"
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  fm_wake_status_append_self_announced() { _real_self_announced "$@"; exit 1; }
  ( run_task $((T0 + 3 * HOUR + 300)) >/dev/null )
  eval "$orig"
  assert_equals 1 "$(runner_closes)" 'the pass closed the pause before it ended'
  assert_equals "$words" "$(rec pause_words)" 'with its words already kept'
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 600))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 600)))" 'the next pass starts the next session'
  assert_contains "$(last_call)" "Session 3 ended with this pause, which the runner closed: \"$words\"." "and its note carries the pause's words"
  ledger_off
  pass "a closable pause's time is recorded as held, and its words reach the next session across a stop or an ended pass"
}

test_pause_closes_only_while_it_is_still_the_open_pause() {
  local orig
  pause_build
  session_three_pauses 1 paused 'waiting for the next session, which builds item 3'
  orig=$(declare -f _fm_sr_limits_low)
  # A genuine pause arrives while the pass reads the limits gate.
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  _fm_sr_limits_low() {
    printf 'paused [on=external] [at=%s]: the store is down\n' $((T0 + 3 * HOUR + 200)) >> "$STATE/w1.status"
    return 1
  }
  assert_equals held "$(run_task $((T0 + 3 * HOUR + 300)))" 'a pause that arrived during the pass holds it'
  eval "$orig"
  assert_equals 3 "$(rec session)" 'no session starts'
  assert_equals 0 "$(runner_closes)" 'and nothing is closed'
  assert_contains "$(status_declared_wait_line "$STATE/w1.status")" 'the store is down' 'the new pause stays open'
  ledger_off
  # A pause under the same key lands after the last read, just before the
  # runner's own line: it is appended again after that line, so it stays open.
  pause_build
  session_three_pauses 1 paused 'waiting for the next session, which builds item 3'
  orig=$(declare -f fm_wake_status_append_self_announced)
  eval "$(printf '%s\n' "$orig" | sed '1s/fm_wake_status_append_self_announced/_real_self_announced/')"
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  fm_wake_status_append_self_announced() {
    printf 'paused [at=%s]: database down\n' $((T0 + 3 * HOUR + 250)) >> "$2"
    _real_self_announced "$@"
  }
  assert_equals held "$(run_task $((T0 + 3 * HOUR + 300)))" 'a same-key pause that arrived at the close holds the pass'
  eval "$orig"
  assert_equals 3 "$(rec session)" 'no session starts'
  assert_contains "$(status_declared_wait_line "$STATE/w1.status")" 'database down' 'the new pause is open'
  assert_contains "$(tail -n 1 "$STATE/w1.status")" 'database down' "appended again after the runner's line"
  assert_equals '[["fm:pause","unstated"]]' "$(ledger_capture >/dev/null 2>&1; ledger_rows 'select(.event == "task.waiting" and .key == "fm:pause") | [.key, .on]' | tail -n 1 | jq -c '[.]')" \
    "the ledger's pause wait is open again"
  assert_equals held "$(run_task $((T0 + 3 * HOUR + 900)))" 'and later passes hold'
  ledger_off
  pass 'the runner closes a pause only while it is still the open one'
}

test_held_time_ends_where_the_hold_did() {
  reset
  session_one
  printf 'paused [at=%s]: waiting for develop to be rebuilt\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'the pause holds the run'
  printf 'resolved [at=%s]: develop is rebuilt\n' $((T0 + 3 * HOUR)) >> "$STATE/w1.status"
  # The worker went on working until hour 5, and no pass saw it busy.
  idle_at $((T0 + 5 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 5 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 5 * HOUR + 300)))" 'the next session starts after the pause lifted'
  assert_equals $((2 * HOUR)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
    'held time ends at the line that lifted the pause'
  # A line that releases nothing does not end the hold: here one resolving
  # another key, an hour into the pause.
  reset
  session_one
  printf 'paused [at=%s]: waiting for develop to be rebuilt\n' $((T0 + HOUR - 60)) >> "$STATE/w1.status"
  assert_equals held "$(run_task $((T0 + HOUR + 300)))" 'the pause holds the run'
  printf 'resolved [key=store] [at=%s]: the store is back\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'resolved [at=%s]: develop is rebuilt\n' $((T0 + 3 * HOUR)) >> "$STATE/w1.status"
  idle_at $((T0 + 5 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 5 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 5 * HOUR + 300)))" 'the next session starts after the pause lifted'
  assert_equals $((2 * HOUR)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
    'held time ends at the line that lifted the pause, not at a line that released nothing'
  # A captain hold is not lifted by a status line: its time ends at the pass
  # that finds it gone.
  reset
  session_one
  # shellcheck disable=SC2329 # the pass calls the stand-in.
  assert_equals held "$(_fm_sr_captain_held() { return 0; }; run_task $((T0 + HOUR + 300)))" 'a captain hold holds the run'
  printf 'working [at=%s]: still here\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'the hold lifted, the next session starts'
  assert_equals $((2 * HOUR + 300)) "$(sed -n 's/^blocked_secs=//p' "$STATE/w1.session-runner-blocked")" \
    "a captain hold's time runs to the pass that found it lifted, past a status line"
  pass 'held time ends where the hold ended, not at the next pass or at a line that released nothing'
}

test_build_sessions_start_on_the_dispatch_files_model() {
  local models='Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium'
  SHAPE=$ORDINARY_SHAPE
  start_build "$START_RULES" "$models" '' '' '' none
  assert_equals claude-sonnet-5-5:medium "$(rec start_model)" "the run keeps the whole-spec rule's first profile as its start model"
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'an ordinary item starts on the start model with its effort'
  assert_contains "$(last_call)" "on claude-sonnet-5-5 ($ORDINARY_WHY)" 'and the note says why'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_equals "$ORDINARY_WHY" "$(session_json 2 | jq -r .model_why)" "the session's record says why it had its model"
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'an item whose Risk line is missing counts as none outside the floor'

  # Each reason an item starts on the spec's builder.
  SHAPE='session by session — Vital, long: three items'
  start_build "$START_RULES" "$models" '' '' '' none
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "a vital Build shape starts every item on the spec's builder"
  assert_contains "$(last_call)" "the spec's Build shape is vital" 'and says so'
  SHAPE='session by session — long: three items, each vital to the release'
  start_build "$START_RULES" "$models" '' '' '' none
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'vital after the first colon is not a tag'
  SHAPE=$ORDINARY_SHAPE
  start_build "$START_RULES" "$models" '' '' '' data concurrency
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'Risk: data starts on the builder'
  assert_contains "$(last_call)" 'the plan marks its risk data' 'and says so'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'Risk: concurrency starts on the builder'
  assert_contains "$(last_call)" 'the plan marks its risk concurrency' 'and says so'
  PROJECT=$TMP_ROOT/projects/darkpoolz
  start_build "$START_RULES" "$models" '' '' '' none '' standard
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'on the Opus floor, Risk: none starts on the start model'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'on the Opus floor, an item with no Risk line starts on the builder'
  assert_contains "$(last_call)" 'darkpoolz is on the Opus floor and the plan marks its risk unstated' 'and says so'
  next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'on the Opus floor, any risk but none starts on the builder'
  PROJECT=$TMP_ROOT/projects/widgets
  SHAPE=
  pass "build sessions start on the dispatch file's model, and on the builder where it matters"
}

test_start_model_item_steps_up_to_the_builder() {
  local models='Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium'
  SHAPE=$ORDINARY_SHAPE
  MODEL0=claude-fable-5-2
  start_build "$START_RULES" "$models"
  ledger_on
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'item 1 starts on the start model'
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'one session without progress tries again'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'on the start model'
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'the second in a row moves the item up'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "to the spec's builder with its effort, not the planning model"
  assert_contains "$(last_call)" 'one model up, for item 1 alone' 'recorded as a step-up'
  assert_equals 1 "$(rec stepped)" 'the step is recorded'
  assert_equals '["1","claude-sonnet-5-5","claude-opus-5-5"]' "$(ledger_rows 'select(.event == "build.step_up") | [.item, .from, .to]')" \
    'the ledger records the step-up from the start model to the builder'
  # The stepped item passes; the next item starts on the start model again.
  next_session 4 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 300)))" 'the stepped item passed'
  assert_contains "$(last_call)" "Build item 2 (2. resume) and nothing else, on claude-sonnet-5-5 ($ORDINARY_WHY)" \
    'the next item starts on the start model again'
  ledger_off
  # A stepped item that passes nothing on the builder either stops the run.
  start_build "$START_RULES" "$models"
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'stepped up to the builder'
  next_session 4 ''
  assert_equals no-progress "$(run_task $((T0 + 4 * HOUR + 300)))" 'failing there too stops the build'
  assert_contains "$(wakes)" 'three sessions finished nothing: sessions 2, 3 and 4' 'firstmate is told'
  # An item already on the builder steps up as it does today.
  SHAPE='session by session — long, vital: three items'
  start_build "$START_RULES" "$models"
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'a vital item starts on the builder'
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-fable-5-2 --effort medium' 'and steps up to the next model the line names, as today'
  SHAPE=
  MODEL0=
  pass 'an item on the start model steps up to the builder once, and the next item starts on the start model'
}

# The dispatch file names a newer Opus than the spec, which was written before
# the update.
test_sessions_run_on_the_dispatch_files_id_of_the_specs_model() {
  local why="the dispatch file's current id for the model chosen, claude-opus-5-5"
  local rules='{"rules":[{"when":"whole specs","facts":["whole-spec"],"use":[{"harness":"claude","model":"claude-opus-5-6","effort":"high"}]}]}'
  SHAPE=$ORDINARY_SHAPE
  MODEL0=claude-opus-5-5
  start_build "$rules" 'Models: plan claude-opus-5-5 xhigh; build claude-opus-5-5 medium'
  ledger_on
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort medium' "a build session runs on the dispatch file's id with the spec's effort"
  assert_contains "$(last_call)" "on claude-opus-5-6 (the spec's builder; $why)" 'its note names that id and why'
  # A stuck item has no model above it: the older id is not a step up.
  next_session 2 ''
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'one empty session tries again'
  assert_equals "the spec's builder; $why" "$(session_json 2 | jq -r .model_why)" "and the session's record says why"
  next_session 3 ''
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR + 300)))" 'and so does the second'
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort medium' 'on the same id'
  assert_equals '' "$(rec stepped)" 'with no step-up spent'
  assert_equals '' "$(ledger_rows 'select(.event == "build.step_up")')" 'or recorded'
  # A review round's first session, then a later one of the same round.
  next_session 4 ''
  fm_session_runner_set "$STATE" w1 phase=review round=1 open=0 review_pending=1 empty_sessions=
  assert_equals relaunched "$(run_task $((T0 + 4 * HOUR + 300)))" 'the review round starts its session'
  assert_contains "$(last_call)" 'Review round 1 of your PR' 'to fix the findings'
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort medium' "on the dispatch file's id"
  assert_equals "$why" "$(rec model_why)" 'and says why'
  next_session 5 'round 1' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep' '- [ ] R1.1. critical: a half piece'
  assert_equals relaunched "$(run_task $((T0 + 5 * HOUR + 300)))" 'the round goes on'
  assert_contains "$(last_call)" "Go on fixing review round 1's findings" 'in a later session'
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort medium' 'on the same id'
  ledger_off

  # A second plan session.
  reset
  printf '%s\n' "$rules" > "$CONFIG/crew-dispatch.json"
  planned_brief 'Models: plan claude-opus-5-5 xhigh; build claude-sonnet-5-5 medium'
  run_task $((T0 + 120)) >/dev/null
  progress 'no plan yet' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  idle_at $((T0 + HOUR))
  FM_TEST_NEXT_START=$((T0 + HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'an incomplete plan gets a second plan session'
  assert_contains "$(last_call)" 'Finish the plan only' 'to finish it'
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort xhigh' "on the dispatch file's id with the plan's effort"
  assert_equals "$why" "$(rec model_why)" 'and says why'

  # A step-up to the planning model, and a builder of another family.
  start_build "$rules" 'Models: plan claude-opus-5-5 xhigh; build claude-sonnet-5-5 medium'
  ledger_on
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'another family keeps the id the spec names'
  next_session 2 ''
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-6 --effort medium' "a stuck item steps up to the dispatch file's id"
  assert_equals '["claude-sonnet-5-5","claude-opus-5-6"]' "$(ledger_rows 'select(.event == "build.step_up") | [.from, .to]')" 'and the ledger names it'
  ledger_off

  # With a range, the plan's own pick of an older id.
  start_build "$rules" 'Models: plan claude-opus-5-5 high; build claude-sonnet-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5' 'claude-opus-5-5'
  assert_contains "$(last_call)" "on claude-opus-5-6 (the plan's pick; $why)" "the plan's pick runs on the dispatch file's id"
  SHAPE=
  MODEL0=
  pass "every session runs on the dispatch file's id of the model chosen for it"
}

test_start_model_unchanged_cases() {
  local opus='Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium'
  SHAPE=$ORDINARY_SHAPE
  start_build "$START_RULES" 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5'
  assert_contains "$(last_call)" "--model claude-opus-5-5 --effort medium" 'a spec with a range chooses as today'
  assert_contains "$(last_call)" "no pick in the plan, so the spec's builder" 'with its own reason'
  start_build "$START_RULES" "Models: firstmate's rules"
  assert_not_contains "$(last_call)" '--model' "Models: firstmate's rules names no model, as today"
  start_build "$START_RULES" 'Models: plan claude-fable-5-2 xhigh; build openai-codex/gpt-6.2-sol high'
  assert_contains "$(last_call)" '--model openai-codex/gpt-6.2-sol --effort high' "a builder that isn't Claude's runs as today"
  start_build "$START_RULES" 'Models: plan claude-fable-5-2 xhigh; build claude-sonnet-5-5 high'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort high' 'a builder ranked no higher than the start model runs as today, with its effort'
  assert_contains "$(last_call)" "(the spec's builder)" 'and its reason'
  start_build - "$opus"
  assert_equals - "$(rec start_model)" 'no dispatch file: no start model'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'and the builder, as today'
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_equals "the spec's builder" "$(session_json 2 | jq -r .model_why)" 'and the session record says why, as every planned build session does'
  start_build '{"rules": [' "$opus"
  assert_equals - "$(rec start_model)" 'an unreadable dispatch file: no start model'
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'and the builder'
  start_build '{"rules":[{"when":"x","facts":["review:claude"],"use":{"harness":"claude","model":"claude-sonnet-5-5"}}]}' "$opus"
  assert_equals - "$(rec start_model)" 'no whole-spec rule: no start model'
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'and the builder'
  start_build '{"rules":[{"when":"x","facts":["whole-spec"],"use":[{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"high"}]}]}' "$opus"
  assert_equals - "$(rec start_model)" "a whole-spec rule naming another harness's model: no start model"
  assert_contains "$(last_call)" '--model claude-opus-5-5' 'and the builder'
  start_build '{"rules":[{"when":"x","facts":["whole-spec"],"use":[{"harness":"pi","model":"claude-sonnet-5-5"}]}]}' "$opus"
  assert_equals - "$(rec start_model)" 'a Claude model on another harness: no start model'
  # A run begun before this has no start_model in its record and keeps today's
  # rule to its end, even once the home has the rule.
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief "$opus"
  run_task $((T0 + 120)) >/dev/null
  sed -i.bak '/^start_model=/d' "$STATE/w1.session-runner" && rm -f "$STATE/w1.session-runner.bak"
  printf '%s\n' "$START_RULES" > "$CONFIG/crew-dispatch.json"
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_equals '' "$(rec start_model)" 'the older run gains no start model'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "and its items run on the spec's builder"
  SHAPE=
  pass 'a range, firstmate rules, a non-Claude or lower builder, and a home without the rule choose as today'
}

test_start_model_quick_check_cases() {
  local models='Models: plan claude-fable-5-2 xhigh; build claude-opus-5-5 medium'
  local low='{"rules":[{"when":"reviews","facts":["review:claude"],"use":{"harness":"claude","model":"claude-haiku-5-5","effort":"low"}},{"when":"whole specs","facts":["whole-spec"],"use":[{"harness":"claude","model":"claude-sonnet-5-5","effort":"low"}]}]}'
  local rules review_profile f
  SHAPE=$ORDINARY_SHAPE
  # An earlier rule without the whole-spec fact is skipped, and an ordinary
  # item takes the start profile's effort, not the builder's.
  start_build "$low" "$models" '' '' '' none
  assert_equals claude-sonnet-5-5:low "$(rec start_model)" 'the first whole-spec rule, past an earlier rule without the fact'
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort low' "with the dispatch profile's effort, not the builder's medium"
  # The stored start model is kept when the dispatch file changes mid-run.
  printf '%s\n' '{"rules":[{"when":"x","facts":["whole-spec"],"use":[{"harness":"claude","model":"claude-haiku-5-5","effort":"high"}]}]}' > "$CONFIG/crew-dispatch.json"
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort low' 'the run keeps the start model it began with'
  # The reasons: every build session record and the report.
  next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_equals "$(printf '%s\n' "$ORDINARY_WHY" "$ORDINARY_WHY")" "$(jq -r 'select(.phase == "build") | .model_why' "$DATA/w1/sessions.jsonl")" \
    'every build session record says why it had its model'
  assert_contains "$(fm_session_runner_report "$DATA" "$STATE" w1)" "$ORDINARY_WHY" 'and so does the report'
  # A tag holding vital inside a word is not vital; an unreadable Risk is none.
  SHAPE='session by session — nonvital, long: three items'
  start_build "$START_RULES" "$models" '' '' '' none
  assert_contains "$(last_call)" '--model claude-sonnet-5-5' 'nonvital is not the word vital'
  SHAPE=$ORDINARY_SHAPE
  start_build "$START_RULES" "$models" '' '' '' 'maybe, who knows'
  assert_contains "$(last_call)" "--model claude-sonnet-5-5 --effort medium" 'an unreadable Risk counts as none outside the floor'
  # The step-up's own launch, and the next item's.
  start_build "$START_RULES" "$models"
  next_session 2 'tried 1' '- [ ] 1. pieces (tried once)' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 ''
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "the step-up launches on the builder with the builder's effort"
  next_session 4 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 4 * HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-sonnet-5-5 --effort medium' 'and the next item launches on the start model with its effort'
  # Unchanged: a range with a valid pick, a lower builder, a file that cannot
  # be read, and a Claude model on another harness choose as today.
  start_build "$START_RULES" 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; range claude-sonnet-5-5–claude-opus-5-5' claude-sonnet-5-5
  assert_contains "$(last_call)" "--model claude-sonnet-5-5 --effort medium" "a range with the plan's pick runs the pick"
  assert_contains "$(last_call)" "(the plan's pick)" 'for its own reason'
  start_build "$START_RULES" 'Models: plan claude-fable-5-2 xhigh; build claude-haiku-5-5 high'
  assert_contains "$(last_call)" '--model claude-haiku-5-5 --effort high' 'a builder ranked below the start model runs as today'
  f=$CONFIG/crew-dispatch.json
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  printf '%s\n' "$START_RULES" > "$f"
  chmod 000 "$f"
  planned_brief "$models"
  run_task $((T0 + 120)) >/dev/null
  chmod 644 "$f"
  if [ -r "$f" ] && [ "$(id -u)" != 0 ]; then
    assert_equals - "$(rec start_model)" 'a dispatch file that cannot be read: no start model'
  fi
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'and the builder'
  start_build '{"rules":[{"when":"x","facts":["whole-spec"],"use":[{"harness":"pi","model":"claude-sonnet-5-5"}]}]}' "$models"
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' 'a Claude model on another harness: the builder, as today'
  # A run begun before this keeps today's rule to its end.
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  planned_brief "$models"
  run_task $((T0 + 120)) >/dev/null
  sed -i.bak '/^start_model=/d' "$STATE/w1.session-runner" && rm -f "$STATE/w1.session-runner.bak"
  printf '%s\n' "$START_RULES" > "$CONFIG/crew-dispatch.json"
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  next_session 2 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 2 * HOUR + 300)) >/dev/null
  next_session 3 'item 2' '- [x] 1. pieces' '- [x] 2. resume' '- [ ] 3. sweep'
  run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  assert_equals 3 "$(grep -c -- '--model claude-opus-5-5 --effort medium' "$CALLS")" "every build item of the older run runs on the spec's builder"
  assert_equals 0 "$(grep -c -- 'claude-sonnet-5-5' "$CALLS")" 'and none on the start model'
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 4 * HOUR)) >> "$STATE/w1.status"
  idle_at $((T0 + 4 * HOUR))
  assert_equals finished "$(run_task $((T0 + 4 * HOUR + 300)))" 'to its end'
  # Planning, review, and fix-check sessions keep their models with the rule.
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  printf '%s\n' "$START_RULES" > "$CONFIG/crew-dispatch.json"
  planned_brief "$models"
  run_task $((T0 + 120)) >/dev/null
  PLAN="$(plan_entry 1 'tests/test_pieces.py')"
  progress 'part of the plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  next_session 1 ''
  run_task $((T0 + HOUR + 300)) >/dev/null
  assert_contains "$(last_call)" '--model claude-fable-5-2 --effort xhigh' "a planning session runs on the spec's planner with the rule present"
  reset
  printf 'quick-check=0\n' > "$CONFIG/session-runner"
  printf '%s\n' "$START_RULES" > "$CONFIG/crew-dispatch.json"
  planned_brief "$models"
  run_task $((T0 + 120)) >/dev/null
  planned_session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  printf 'done [at=%s]: PR https://example.test/pr/3\n' $((T0 + 2 * HOUR)) >> "$STATE/w1.status"
  printf 'pr=https://example.test/pr/3\n' >> "$STATE/w1.meta"
  idle_at $((T0 + 2 * HOUR))
  printf '%s\n' '- critical: the sweep names the wrong bucket' > "$TMP_ROOT/findings.md"
  FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG \
    "$ROOT/bin/fm-session-runner.sh" review w1 "$TMP_ROOT/findings.md" >/dev/null 2>&1 || fail 'round 1 was refused'
  FM_TEST_NEXT_START=$((T0 + 3 * HOUR))
  assert_equals relaunched "$(run_task $((T0 + 3 * HOUR)))" 'the review round starts'
  assert_contains "$(last_call)" '--model claude-opus-5-5 --effort medium' "a review round runs on the spec's builder with the rule present"
  rules=$(jq -c --argjson s "$START_RULES" '.rules += $s.rules' <<< "$REVIEW_RULES")
  printf '%s\n' "$REVIEW_RULES" > "$CONFIG/crew-dispatch.json"
  review_profile=$(_fm_sr_review_profile "$CONFIG" claude claude-sonnet-5-5)
  printf '%s\n' "$rules" > "$CONFIG/crew-dispatch.json"
  assert_equals "$review_profile" "$(_fm_sr_review_profile "$CONFIG" claude claude-sonnet-5-5)" \
    'the fix check takes the same reviewer with the whole-spec rule present'
  SHAPE=
  pass "the start model's quick-check cases: rule order, effort, tags, Risk, step-up launches, the unchanged cases, the stored model, and the reasons"
}

test_brief_asks_risk_on_every_plan_entry() {
  local brief
  brief=$(fm_session_runner_brief_section fm/w1)
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  assert_contains "$brief" 'Give every plan entry a `Risk:` line: `data` when the item could quietly corrupt data, `concurrency` when it runs several things at once, otherwise `none`.' \
    'every plan entry is asked for a Risk line'
  assert_not_contains "$(printf '%s\n' "$brief" | grep "has a range")" 'Risk:' 'and not only when the Models line has a range'
  pass 'the brief asks for a Risk line on every plan entry, range or not'
}

# --- each session bound to its own launch ---------------------------------------

# launch_kept <gen> <model> <via> [why] [up] [busy-gen]: keep one launch as the real spawn
# and control do, without touching the task record.
launch_kept() {
  local tx='' busy=${6:-g1}
  [ "$3" != control ] || { tx="tx-$1"; busy="b-$1"; }
  fm_session_launch_log "$DATA" w1 "$1" claude "$2" medium "${4:-}" "$3" "$tx" "" "$busy" || fail "launch $1 was not kept"
  [ "$3" != control ] || [ "${5:-up}" != up ] || fm_session_launch_up "$DATA" w1 "$tx" "$1"
}

# hand_launch <gen> <model> [up|no-up]: firstmate relaunches the worker by hand.
hand_launch() {
  { grep -v -e '^spawn_gen=' -e '^model=' -e '^control_relaunch_tx=' "$STATE/w1.meta"
    printf 'spawn_gen=%s\nmodel=%s\ncontrol_relaunch_tx=tx-%s\n' "$1" "$2" "$1"; } > "$STATE/w1.meta.tmp" \
    && mv "$STATE/w1.meta.tmp" "$STATE/w1.meta"
  launch_kept "$1" "$2" control '' "${3:-up}"
}

rows() { jq -sc "[.[] | $1]" "$DATA/w1/sessions.jsonl"; }  # <jq filter>
report() { FM_HOME=$HOME_DIR "$ROOT/bin/fm-session-runner.sh" report w1; }

# launch_build <model>: a planned build whose first session is open.
launch_build() {
  MODEL0=$1 reset
  planned_brief 'Models: plan claude-opus-5-6 medium; build claude-opus-5-6 medium'
  launch_kept "s$T0.1.1" "$1" fresh 'dispatch rule builds'
  run_task $((T0 + 120)) >/dev/null
}

# five_sessions <model>...: a build started, then relaunched by the runner, by
# hand, by the runner, and by hand, each session on its model; a hand fix on
# another model then posts done before any pass sees it.
five_sessions() {
  launch_build "$1"
  planned_session_one
  FM_TEST_LAUNCH_MODEL=$2 run_task $((T0 + HOUR + 300)) >/dev/null
  hand_launch "s$((T0 + 2 * HOUR)).7.1" "$3"
  run_task $((T0 + 2 * HOUR + 60)) >/dev/null
  next_session 3 'item 1' '- [x] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  FM_TEST_LAUNCH_MODEL=$4 run_task $((T0 + 3 * HOUR + 300)) >/dev/null
  hand_launch "s$((T0 + 4 * HOUR)).7.2" "$5"
  run_task $((T0 + 4 * HOUR + 60)) >/dev/null
  progress 'all' '- [x] 1. pieces' '- [x] 2. resume' '- [x] 3. sweep'
  hand_launch "s$((T0 + 5 * HOUR)).7.3" claude-sonnet-5-5
  printf 'done [at=%s]: PR https://example.test/pr/9\n' $((T0 + 5 * HOUR + 30)) >> "$STATE/w1.status"
  assert_equals finished "$(run_task $((T0 + 5 * HOUR + 60)))" 'the build finishes'
}

test_each_session_keeps_its_own_launch() {
  local o6=claude-opus-5-6 o5=claude-opus-5-5 out e
  export FM_TEST_LAUNCHES=1
  five_sessions $o6 $o5 $o6 $o6 $o6
  assert_equals "[\"$o6\",\"$o5\",\"$o6\",\"$o6\",\"$o6\"]" "$(rows .model)" 'the first build names the model each session started on'
  assert_equals '["first","runner","hand","runner","hand"]' "$(rows .launch.by)" 'and who started it'
  assert_equals "[$T0,$((T0 + HOUR + 300)),$((T0 + 2 * HOUR)),$((T0 + 3 * HOUR + 300)),$((T0 + 4 * HOUR))]" "$(rows .launch.at)" 'and when'
  assert_equals '[true,true,true,true,true]' "$(rows .launch.confirmed)" 'each launch confirmed'
  assert_equals 'dispatch rule builds' "$(session_json 1 | jq -r .model_why)" 'the first keeps its reason'
  assert_equals '[null,null]' "$(rows .model_why | jq -c '[.[2], .[4]]')" 'a session started by hand never carries the reason of the one before'
  out=$(report)
  assert_contains "$out" "Launches with no session row: claude-sonnet-5-5, by hand at $(jq -rn --argjson t $((T0 + 5 * HOUR)) '$t | todate')" \
    'the fix that posted done before a pass saw it is named'
  assert_contains "$out" "| 2 | build | 1 | $o5 |" 'the report shows the session on its own model'
  assert_not_contains "$out" 'Recorded before launches' 'and calls no row old'

  five_sessions $o6 $o5 $o6 $o5 $o6
  assert_equals "[\"$o6\",\"$o5\",\"$o6\",\"$o5\",\"$o6\"]" "$(rows .model)" 'the second build names the model each session started on'

  # Three launches in one second, the first gone before any pass saw it.
  launch_build $o6
  e=$((T0 + 1800))
  hand_launch "s$e.7.1" claude-haiku-5-5
  hand_launch "s$e.7.2" $o5
  run_task $((e + 10)) >/dev/null
  assert_equals "s$e.7.2" "$(rec launch_gen)" 'the session opens on the launch that is running'
  hand_launch "s$e.7.3" claude-sonnet-5-5
  run_task $((e + 20)) >/dev/null
  assert_equals "[\"$o6\",\"$o5\"]" "$(rows .model)" 'two launches in one second keep their own models'
  out=$(report)
  assert_contains "$out" 'Launches with no session row: claude-haiku-5-5, by hand' 'the one no session was opened for is named'
  assert_not_contains "$out" 'claude-sonnet-5-5' 'and the open session is not'

  # Someone replaces the runner's own launch before its relaunch returns.
  launch_build $o6
  planned_session_one
  FM_TEST_LAUNCH_MODEL=$o5 FM_TEST_REPLACED_ON=claude-haiku-5-5 run_task $((T0 + HOUR + 300)) >/dev/null
  assert_equals $o5 "$(rec launch_model)" 'the session opens on the launch the runner made'
  run_task $((T0 + HOUR + 360)) >/dev/null
  assert_equals "[\"$o6\",\"$o5\"]" "$(rows .model)" 'and its row keeps that model'
  assert_equals claude-haiku-5-5 "$(rec launch_model)" 'the replacement is the next session'
  assert_equals hand "$(rec launch_by)" 'started by hand'
  unset FM_TEST_LAUNCHES
  pass 'each session keeps the model, reason and time of its own launch'
}

test_no_model_is_claimed_without_its_launch() {
  local o6=claude-opus-5-6 o5=claude-opus-5-5 e=$((T0 + 1800)) out before
  # A launch that named no model.
  launch_build default
  hand_launch "s$e.7.1" $o5
  run_task $((e + 10)) >/dev/null
  assert_equals null "$(session_json 1 | jq -c .model)" 'a launch that named no model shows none, not the next one'
  assert_contains "$(report)" '| 1 | plan | - | unknown |' 'and the report says unknown'

  # A launch never seen up claims nothing; one seen up after its session opened does.
  launch_build $o6
  hand_launch "s$e.7.1" $o5 no-up
  run_task $((e + 10)) >/dev/null
  hand_launch "s$((e + 60)).7.2" $o6 no-up
  run_task $((e + 70)) >/dev/null
  assert_equals '{"model":null,"model_why":null,"at":null,"confirmed":false}' \
    "$(session_json 2 | jq -c '{model, model_why, at: .launch.at, confirmed: .launch.confirmed}')" 'a launch never confirmed claims no model, reason or time'
  fm_session_launch_up "$DATA" w1 "tx-s$((e + 60)).7.2" "s$((e + 60)).7.2"
  hand_launch "s$((e + 120)).7.3" $o5
  run_task $((e + 130)) >/dev/null
  assert_equals "[\"$o6\",null,\"$o6\"]" "$(rows .model)" 'one confirmed after its session opened is known at the close'

  # A relaunch of the runner's own that fails opens no session.
  launch_build $o6
  planned_session_one
  FM_TEST_RELAUNCH_FAIL=1 run_task $((T0 + HOUR + 300)) >/dev/null
  launch_kept "s$((T0 + HOUR + 310)).7.1" $o5 control '' no-up
  assert_equals "[\"$o6\"]" "$(rows .model)" 'a failed relaunch adds no row'
  out=$(report)
  assert_contains "$out" 'Launches with no session row: 1 never confirmed as started' 'and is never shown as a session on a model'
  assert_not_contains "$out" $o5 'nor is its model'

  # A run record left by an older version: gen moved on, the facts did not.
  launch_build $o6
  fm_session_runner_set "$STATE" w1 "gen=s$e.7.1" 'model_why=an earlier reason'
  hand_launch "s$((e + 60)).7.2" $o5
  run_task $((e + 70)) >/dev/null
  assert_equals '[null,null]' "$(session_json 1 | jq -c '[.model, .model_why]')" 'facts of another launch are never used'

  # Rows from before launches were kept are read as they are.
  launch_build $o6
  jq -nc --arg a $o6 '{session: 1, phase: "plan", item: null, model: $a, started: 100, ended: 200, tokens: null, passed: [], reopened: [],
      passing: [], failing: ["1"], gap_fixes: [], tip: "", ended_by: "items-failing"},
    {session: 2, item: "1", model: $a, model_why: "its own reason", started: 200, ended: 300, tokens: null, passed: [], reopened: [],
      passing: [], failing: ["1"], gap_fixes: [], tip: "", ended_by: "relaunched-by-firstmate"},
    {session: 3, item: "1", model: $a, model_why: "the reason of session 2", started: 300, ended: 400, tokens: null, passed: ["1"], reopened: [],
      passing: ["1"], failing: [], gap_fixes: [], tip: "", ended_by: "pr"}' > "$DATA/w1/sessions.jsonl"
  before=$(cksum < "$DATA/w1/sessions.jsonl")
  out=$(report)
  assert_contains "$out" "| 1 | plan | - | $o6 |" 'an older row shows its recorded model'
  assert_contains "$out" '| 2 | build | 1 | unknown |' 'one replaced by hand is known to hold the next model, so it shows none'
  assert_contains "$out" 'held at the close: sessions 1, 2, 3' 'the older rows are listed as such'
  assert_not_contains "$out" 'the reason of session 2' 'and a reason carried over is not repeated'
  assert_equals "$before" "$(cksum < "$DATA/w1/sessions.jsonl")" 'the rows are never rewritten'
  pass 'no model, reason or time is claimed without its launch'
}

test_a_delivered_launch_is_not_a_started_one() {
  local o6=claude-opus-5-6 o5=claude-opus-5-5 e=$((T0 + 1800)) out how
  # The terminal took the first launch, but its worker never took a turn; a
  # pass opens the session, then firstmate relaunches on another model. The
  # same without a kept launch, as when a dispatch keeps its task record and
  # stops before it could keep the launch.
  for how in kept unkept; do
    MODEL0=$o6 reset
    rm -f "$STATE/w1.busy-started"
    planned_brief 'Models: plan claude-opus-5-6 medium; build claude-opus-5-6 medium'
    [ "$how" = unkept ] || launch_kept "s$T0.1.1" $o6 fresh 'dispatch rule builds'
    run_task $((T0 + 120)) >/dev/null
    assert_equals '0,,,' "$(rec launch_confirmed),$(rec launch_model),$(rec launch_why),$(rec launch_at)" "$how: the open session claims nothing"
    hand_launch "s$e.7.1" $o5
    run_task $((e + 10)) >/dev/null
    assert_equals '{"model":null,"model_why":null,"launch":{"gen":"s'"$T0"'.1.1","at":null,"by":"first","confirmed":false}}' \
      "$(session_json 1 | jq -c '{model, model_why, launch}')" "$how: nor does its row"
    out=$(report)
    assert_contains "$out" '| 1 | plan | - | unknown |' "$how: the report says unknown"
    assert_not_contains "$out" $o6 "$how: and never names the requested model"
  done

  # Its first turn, or a commit, comes after the session opened.
  for how in turn commit; do
    MODEL0=$o6 reset
    rm -f "$STATE/w1.busy-started"
    planned_brief 'Models: plan claude-opus-5-6 medium; build claude-opus-5-6 medium'
    launch_kept "s$T0.1.1" $o6 fresh 'dispatch rule builds'
    run_task $((T0 + 5)) >/dev/null
    if [ "$how" = turn ]; then
      "$ROOT/bin/fm-busy-event.sh" apply "$STATE" w1 busy --gen g1 --source claude-hook --event user-prompt-submit
    else
      mkdir -p "$STATE/w1.git-hooks"
      printf 's%s.1.1 %s abc\n' "$T0" $((T0 + 60)) > "$STATE/w1.git-hooks/fm-worker-commits"
    fi
    hand_launch "s$e.7.1" $o5
    run_task $((e + 10)) >/dev/null
    assert_equals "[\"$o6\",\"dispatch rule builds\",$T0,true]" \
      "$(session_json 1 | jq -c '[.model, .model_why, .launch.at, .launch.confirmed]')" "a $how shows the launch started"
  done

  # A direct relaunch that no session was opened for.
  launch_build $o6
  launch_kept "s$e.8.1" $o5 spawn '' '' g8
  launch_kept "s$e.8.2" claude-sonnet-5-5 spawn '' '' g9
  printf 'g9 %s\n' "$e" >> "$STATE/w1.busy-started"
  hand_launch "s$((e + 60)).7.1" $o6
  run_task $((e + 70)) >/dev/null
  out=$(report)
  assert_contains "$out" 'Launches with no session row: claude-sonnet-5-5, by hand' 'one whose worker took a turn is named'
  assert_contains "$out" '1 never confirmed as started' 'one whose worker did nothing is only counted'
  assert_not_contains "$out" $o5 'and its model is not named'
  pass 'a launch that was only delivered claims no model, reason or time'
}

# --- the wait at a handoff -------------------------------------------------------

# A clock the real busy writer reads: `date +%s` prints what clock_at set.
mkdir -p "$TMP_ROOT/clockbin"
cat > "$TMP_ROOT/clockbin/date" <<'EOF2'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then cat "$FM_TEST_CLOCK"; else exec /bin/date "$@"; fi
EOF2
chmod +x "$TMP_ROOT/clockbin/date"
export FM_TEST_CLOCK=$TMP_ROOT/clock

# busy_at <epoch> <fm-busy-event.sh arguments...>: the real writer at that time.
busy_at() {
  local at=$1 cmd=$2
  shift 2
  printf '%s\n' "$at" > "$FM_TEST_CLOCK"
  PATH="$TMP_ROOT/clockbin:$PATH" "$ROOT/bin/fm-busy-event.sh" "$cmd" "$STATE" w1 "$@"
}
worker_turn() { busy_at "$1" apply "$2" --current-gen --source claude-hook --event "$3" || fail "the $3 event was refused"; }  # <epoch> <state> <event>
marker_at() { python3 -I -c 'import os, sys; open(sys.argv[1], "a").close(); os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' "$STATE/w1.turn-ended" "$1"; }

# exit_script <line>...: what happens between the check and the launch.
exit_script() {
  # shellcheck disable=SC2016 # the lines are written to a script, which expands them
  {
    printf 'ev() { local at=$1 cmd=$2; shift 2; printf "%%s\\n" "$at" > "$FM_TEST_CLOCK"; PATH="%s:$PATH" "$FM_TEST_ROOT/bin/fm-busy-event.sh" "$cmd" "$FM_HOME/state" w1 "$@"; }\n' "$TMP_ROOT/clockbin"
    printf 'leaves() { ev "$1" apply idle --current-gen --source claude-hook --event session-end; ev "$1" retire --current-gen; }\n'
    printf 'arms() { g=$(ev "$1" arm); sed "s/^busy_gen=.*/busy_gen=$g/" "$meta" > "$meta.b" && mv "$meta.b" "$meta"; }\n'
    printf '%s\n' "$@"
  } > "$TMP_ROOT/exit.sh"
}

# waiting_build: a planned build whose first session ended its turn at T0+100.
waiting_build() {
  launch_build claude-opus-5-6
  printf 'settle-seconds=10\n' > "$CONFIG/session-runner"
  PLAN="$(plan_entry 1 'tests/test_pieces.py')$(plan_entry 2 'tests/test_resume.py')$(plan_entry 3 'tests/test_sweep.py')"
  progress 'plan' '- [ ] 1. pieces' '- [ ] 2. resume' '- [ ] 3. sweep'
  sed "s/^busy_gen=.*/busy_gen=$(busy_at "$T0" arm)/" "$STATE/w1.meta" > "$STATE/w1.meta.b" && mv "$STATE/w1.meta.b" "$STATE/w1.meta"
  worker_turn $((T0 + 100)) idle stop
  marker_at $((T0 + 100))
  exit_script "leaves $((T0 + 135))" "arms $((T0 + 140))"
}

# hand_over [check] [launch] [model]: the pass at T0+<check> starts session 2 at
# T0+<launch>; a hand relaunch then closes it, which writes its row.
hand_over() {
  local check=${1:-130} launch=${2:-146}
  FM_TEST_EXIT=$TMP_ROOT/exit.sh FM_TEST_NEXT_START=$((T0 + launch)) FM_TEST_LAUNCH_MODEL=${3:-} run_task $((T0 + check)) >/dev/null
  assert_equals 2 "$(rec session)" 'session 2 starts'
  hand_launch "s$((T0 + 5000)).7.1" claude-opus-5-6
  run_task $((T0 + 5010)) >/dev/null
}
waits() { session_json 2 | jq -c '[.handoff.total_seconds, .handoff.after_check_seconds]'; }
unknown_wait() {  # <reason> <what>
  assert_equals '[null,16]' "$(waits)" "$2: only the part after the check"
  assert_equals "$1" "$(session_json 2 | jq -r .handoff.unknown)" "$2: why"
}

test_a_handoff_shows_its_wait() {
  local out row
  export FM_TEST_LAUNCHES=1
  waiting_build
  hand_over
  assert_equals '[46,16]' "$(waits)" 'idle at 100, checked at 130, launched at 146'
  assert_equals "[$((T0 + 100)),$((T0 + 130)),$((T0 + 146)),null]" "$(session_json 2 | jq -c '.handoff | [.idle_at, .checked_at, .launched_at, .unknown]')" 'with its times'
  assert_equals "s$T0.1.1" "$(session_json 2 | jq -r .handoff.from_gen)" 'and the launch it waited for'
  assert_equals null "$(session_json 1 | jq -c .handoff)" 'a first session has no handoff'
  row=$(session_json 1)
  out=$(report)
  assert_contains "$out" '| 46s (16s after the check) |' 'the report shows it'
  assert_contains "$out" 'Handoff waits: 1 of 1 automatic handoffs timed in full, 46s in all' 'and sums it'
  hand_launch "s$((T0 + 6000)).7.2" claude-opus-5-6
  run_task $((T0 + 6010)) >/dev/null
  assert_equals '[null,null,"it was replaced by hand"]' "$(session_json 3 | jq -c '.handoff | [.total_seconds, .after_check_seconds, .unknown]')" 'a manual replacement has no wait'
  assert_contains "$(report)" '1 of 1 automatic' 'and is not counted as an automatic one'

  waiting_build
  hand_over 130 146 claude-sonnet-5-5
  assert_equals claude-sonnet-5-5 "$(session_json 2 | jq -r .model)" 'the next session ran on another model'
  # The branch tip is a new commit in each fixture; nothing else may differ.
  assert_equals "$(printf '%s' "$row" | jq -c 'del(.tip)')" "$(session_json 1 | jq -c 'del(.tip)')" 'and the row before it is unchanged'

  # The real build: the pass and the launch are known, the idle time is not.
  assert_equals '[null,16,"no turn end is recorded for that worker"]' \
    "$(_fm_sr_handoff "$STATE" w1 g '- no turn end is recorded for that worker' 1798574095 1798574111 | jq -c '[.total_seconds, .after_check_seconds, .unknown]')" \
    'the pass at 1798574095 and the launch at 1798574111 give 16 seconds only'

  # A resume that was seen in full.
  waiting_build
  worker_turn $((T0 + 110)) busy user-prompt-submit
  worker_turn $((T0 + 118)) idle stop
  marker_at $((T0 + 118))
  hand_over
  assert_equals '[28,16]' "$(waits)" 'a resume seen in full moves the wait to its own end'
  unset FM_TEST_LAUNCHES
  rm -f "$CONFIG/session-runner"
  pass 'a handoff shows its wait on the next session, in the row and the report'
}

test_a_handoff_not_seen_throughout_shows_no_full_wait() {
  export FM_TEST_LAUNCHES=1
  # Observation stops after 100; a resume and an idle at 120 leave these traces.
  waiting_build
  marker_at $((T0 + 120))
  hand_over
  unknown_wait 'that worker did more after its recorded turn end' 'a later turn-end marker'
  assert_contains "$(report)" '| unknown (16s after the check) |' 'the report keeps the 16 seconds apart'
  assert_contains "$(report)" '0 of 1 automatic handoffs timed in full, from' 'and claims no total'
  waiting_build
  printf '%s %s\n' "$(cat "$STATE/w1.busy-gen")" $((T0 + 110)) > "$STATE/w1.busy-missed"
  hand_over
  unknown_wait 'an event of that worker was not recorded' 'an event that could not be written'
  waiting_build
  exit_script "ev $((T0 + 135)) retire --current-gen" "arms $((T0 + 140))"
  hand_over
  unknown_wait "that worker's exit was not recorded" 'a missing end'
  waiting_build
  mkdir -p "$STATE/w1.git-hooks"
  printf 's%s.1.1 %s abc\n' "$T0" $((T0 + 120)) > "$STATE/w1.git-hooks/fm-worker-commits"
  hand_over
  unknown_wait 'that worker did more after its recorded turn end' 'a later commit'

  # A resume between the check and the exit.
  waiting_build
  exit_script "ev $((T0 + 132)) apply busy --current-gen --source claude-hook --event user-prompt-submit" "leaves $((T0 + 135))" "arms $((T0 + 140))"
  hand_over
  unknown_wait 'that worker did more after its recorded turn end' 'a resume after the check'

  # A record of another generation, an abnormal end, and no old record at all.
  waiting_build
  sed -i.bak 's/^busy_gen=.*/busy_gen=other/' "$STATE/w1.meta"
  hand_over
  unknown_wait 'no turn end is recorded for that worker' 'a stale generation'
  waiting_build
  worker_turn $((T0 + 101)) idle stop-failure
  hand_over
  unknown_wait 'no turn end is recorded for that worker' 'a failed turn'
  waiting_build
  exit_script "leaves $((T0 + 135))" "arms $((T0 + 140))" "rm -f $STATE/w1.busy-last"
  hand_over
  unknown_wait "that worker's exit was not recorded" 'a busy writer that keeps no last record'

  # Clocks that run backwards.
  waiting_build
  hand_over 130 125
  assert_equals '[null,null,"the recorded times are out of order"]' "$(session_json 2 | jq -c '.handoff | [.total_seconds, .after_check_seconds, .unknown]')" 'a launch before its check'
  waiting_build
  exit_script "leaves $((T0 + 120))" "arms $((T0 + 140))"
  hand_over
  unknown_wait 'the recorded times are out of order' 'an exit before the check'

  # No launch of the runner's own was kept, so no successor is confirmed.
  waiting_build
  unset FM_TEST_LAUNCHES
  hand_over
  export FM_TEST_LAUNCHES=1
  assert_equals '[null,null,"the launch was not recorded"]' "$(session_json 2 | jq -c '.handoff | [.total_seconds, .after_check_seconds, .unknown]')" 'no confirmed successor'
  waiting_build
  FM_TEST_RELAUNCH_FAIL=1 run_task $((T0 + 130)) >/dev/null
  assert_equals '[null]' "$(rows .handoff)" 'a failed relaunch adds no handoff'

  # An older version opened the open session: its record still holds the last handoff.
  waiting_build
  FM_TEST_EXIT=$TMP_ROOT/exit.sh FM_TEST_NEXT_START=$((T0 + 146)) run_task $((T0 + 130)) >/dev/null
  fm_session_runner_set "$STATE" w1 "gen=s$((T0 + 4000)).1.1"
  hand_launch "s$((T0 + 5000)).7.1" claude-opus-5-6
  run_task $((T0 + 5010)) >/dev/null
  assert_equals null "$(session_json 2 | jq -c .handoff)" 'a handoff of another launch is never used'
  unset FM_TEST_LAUNCHES
  rm -f "$CONFIG/session-runner"
  pass 'a handoff shows its full wait only when it was seen throughout'
}

# Run only the named cases with FM_SR_ONLY='test_a test_b'.
if [ -n "${FM_SR_ONLY:-}" ]; then
  for only in $FM_SR_ONLY; do "$only"; done
  exit $?
fi

# Run only the fix-check cases with FM_SR_FIX_CHECK_ONLY=1.
if [ "${FM_SR_FIX_CHECK_ONLY:-0}" = 1 ]; then
  test_fix_check_of_what_cannot_be_undone
  test_fix_check_ruling
  test_fix_check_ruling_stays_with_its_round
  test_fix_check_reads_the_builds_own_diff
  test_fix_check_follow_up
  test_limits_wait_at_a_fix_check_handoff
  exit $?
fi

if [ "${FM_SR_PROGRESS_ONLY:-0}" = 1 ]; then
  test_invalid_progress_binding_notifies_once
  test_scoped_progress_readers
  exit $?
fi

test_each_case_starts_from_its_own_base
test_fresh_session_starts_while_items_fail
test_held_item_starts_no_new_session
test_finish_when_all_pass
test_all_passing_without_pr_stops_and_tells_firstmate
test_tokens_cap
test_three_empty_sessions_stop_an_unplanned_build
test_empty_passed_empty_passed_empty_stops_at_the_fifth_building_session
test_two_empty_sessions_step_up_once_and_the_third_stops
test_a_step_up_relaunch_hands_its_reason_to_the_launch_and_a_failed_one_nothing
test_a_step_up_session_that_passes_leaves_the_count_at_two
test_a_step_up_is_not_spent_on_an_item_that_has_passed
test_a_build_passing_every_session_is_never_stopped_by_sessions_or_hours
test_the_token_limit_with_a_step_up_due_stops_and_go_on_gives_it
test_an_outside_relaunch_running_at_the_third_empty_close_finishes_first
test_a_usage_limited_session_that_passes_nothing_is_one_empty_session
test_an_empty_review_session_before_its_checklist_stops_for_the_missing_file
test_empty_review_sessions_count_with_the_building_ones
test_progress_resets_the_streak
test_reopened_item_is_counted
test_invalid_progress_binding_notifies_once
test_open_work_is_left_alone
test_only_opted_in_local_ship_builds
test_missing_progress_file_stops
test_relaunch_by_firstmate_starts_next_session
test_failed_relaunch_stops
test_background_work_is_waited_for
test_items_parser
test_entry_script_and_tick
test_brief_flag
test_spec_lines_are_read
test_planning_session_then_build_sessions
test_scoped_progress_readers
test_incomplete_plan_is_planned_again
test_inherited_notes_keep_the_build_planning
test_a_concise_plan_is_accepted_and_a_missing_test_is_caught
test_planned_line_with_two_numbers_for_one_unit_takes_the_first
test_planned_sessions_and_hours_set_no_limit
test_stuck_item_moves_up_one_model_then_stops
test_relaunch_moves_to_the_harness_that_runs_the_model
test_plan_picks_models_within_range
test_plan_pick_keeps_its_id_without_trailing_punctuation
test_floor_keeps_risky_items_on_opus
test_quick_check_gap_goes_to_the_next_session
test_gap_stays_until_recorded_fixed
test_standing_instruction_reaches_every_session_until_resolved
test_issue_edit_reaches_brief_model_and_check
test_spec_read_retries
test_spec_stop_cases
test_changed_words_recheck
test_changed_words_at_early_boundaries
test_one_review
test_a_review_after_a_hand_relaunch_starts_its_fix_session
test_a_hand_relaunch_for_the_fixes_is_the_fix_session
test_each_pull_request_has_its_own_review
test_follow_ups_without_a_spec_link
test_fix_check_of_what_cannot_be_undone
NOTES_FILE=.firstmate-progress/cccccccccccccccccccccccccccccccc.md test_fix_check_of_what_cannot_be_undone
test_fix_check_ruling
test_fix_check_ruling_stays_with_its_round
test_fix_check_follow_up
test_fix_check_reads_the_builds_own_diff
test_spec_build_opt_in
test_one_session_spec_gives_one_set_of_instructions
test_run_under_way_keeps_its_checks_when_the_spec_says_one_session
test_limits_wait_at_an_item_boundary
test_a_picked_account_under_the_floor_holds_the_next_session
test_a_dated_rule_lets_the_next_session_start_until_it_ends
test_one_pass_judges_the_fleet_and_the_picked_account_on_its_own_clock
test_limits_wait_at_a_review_handoff
test_a_limits_wait_is_not_counted_as_working_time
test_limits_wait_leaves_running_and_codex_tasks_alone
test_ledger_records_phases_progress_step_up_and_stop
test_ledger_records_quick_checks_and_the_review
test_ledger_follows_a_one_conversation_spec_build
test_shape_stop_wait_clears_once_the_same_job_recovers
test_late_old_worker_writes_never_clear_a_newer_wait
test_replacement_turn_never_vouches_for_old_worker_writes
test_interrupted_command_code_run_leaves_the_wait_open
test_ledger_off_writes_nothing
test_pi_session_reads_pi_usage
test_finished_session_pause_gets_next_session
test_genuine_pause_holds
test_eligible_pause_waits_for_the_turn_to_end
test_pause_reads_only_the_committed_progress
test_closed_pause_can_be_reasserted
test_brief_says_finished_sessions_end_without_a_pause
test_held_time_is_recorded_and_stops_no_build
test_closable_pause_keeps_its_held_time_and_words
test_pause_closes_only_while_it_is_still_the_open_pause
test_held_time_ends_where_the_hold_did
test_build_sessions_start_on_the_dispatch_files_model
test_start_model_item_steps_up_to_the_builder
test_sessions_run_on_the_dispatch_files_id_of_the_specs_model
test_start_model_unchanged_cases
test_start_model_quick_check_cases
test_brief_asks_risk_on_every_plan_entry
test_each_session_keeps_its_own_launch
test_no_model_is_claimed_without_its_launch
test_a_delivered_launch_is_not_a_started_one
test_a_handoff_shows_its_wait
test_a_handoff_not_seen_throughout_shows_no_full_wait
test_stop_only_a_plan_can_fix_asks_the_architect
test_firstmates_stops_stay_with_firstmate
test_question_that_cannot_be_sent_goes_to_firstmate
test_stop_question_is_sent_detached
test_stop_question_lost_on_the_way_goes_to_firstmate
test_ask_cannot_claim_a_later_stop
test_ask_claim_excludes_settlement
test_ask_cannot_send_after_interrupted_handoff
test_stop_left_part_way_is_settled_by_the_next_pass
test_go_on_after_a_missing_model_waits_for_the_spec
test_cap_without_a_model_above_promises_no_step_up
test_question_keeps_reason_and_answers_within_its_length
test_go_on_starts_the_next_session
test_go_on_is_used_by_an_outside_relaunch
test_go_on_empties_the_count_and_refuses_stale_answers
test_go_on_sets_the_token_limit_and_renews_the_count
test_cap_on_a_due_step_up_gives_it_after_go_on
