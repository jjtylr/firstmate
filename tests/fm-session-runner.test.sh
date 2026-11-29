#!/usr/bin/env bash
# Behavior tests for session-by-session builds (bin/fm-session-runner-lib.sh,
# bin/fm-session-runner.sh, bin/fm-brief.sh --session-by-session,
# docs/configuration.md "Session-by-session builds"). Each case drives a real
# git branch whose PROGRESS.md history is recorded commit by commit, real busy
# records, status files, and Claude transcripts read by bin/fm-context-size.sh;
# only the backend pane primitives and the relaunch (a stand-in that records
# its call and mints a new spawn generation, as bin/fm-control.sh relaunch
# does) are stubs.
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

# The relaunch stand-in: records its arguments and mints a new spawn_gen.
cat > "$CONTROL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CALLS"
[ "${FM_TEST_RELAUNCH_FAIL:-0}" = 0 ] || exit 1
meta=$FM_HOME/state/$1.meta
sed "s/^spawn_gen=.*/spawn_gen=s${FM_TEST_NEXT_START}.2.$RANDOM/" "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
EOF
chmod +x "$CONTROL"
export FM_SESSION_RUNNER_CONTROL=$CONTROL FM_TEST_CALLS=$CALLS

HOUR=3600
T0=$(( $(date +%s) - 20 * HOUR ))  # the first session's launch, in the past

iso() {  # <epoch>
  python3 -I -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"
}

# progress <message> <item-line>...: commit PROGRESS.md with these checklist lines.
progress() {
  local msg=$1 line
  shift
  {
    printf '# Progress\n\n## Plan\n\n- [ ] not an item: the plan is outside Done when\n\n## Done when\n\n'
    for line in "$@"; do printf '%s\n' "$line"; done
    printf '\n## Decisions\n\n- none yet\n'
  } > "$WORKTREE/PROGRESS.md"
  git -C "$WORKTREE" add PROGRESS.md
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

idle_at() {  # <turn-end-epoch>
  printf 'v1 gen=g1 seq=4 state=idle source=claude-hook event=stop ts=%s\n' "$1" > "$STATE/w1.busy-state"
}

reset() {  # [harness]
  rm -rf "$STATE"/w1.* "$STATE/.wake-queue" "$STATE/.wake-queue.seq" "$DATA/w1" "$WORKTREE" "$CONFIG/session-runner" \
    "$TRANSCRIPT_DIR"/*.jsonl
  : > "$CALLS"
  mkdir -p "$WORKTREE" "$DATA/w1" "$STATE/w1.inbox/handled"
  git -C "$WORKTREE" init -q -b main
  fm_git_identity
  git -C "$WORKTREE" commit -q --allow-empty -m base
  git -C "$WORKTREE" checkout -q -b fm/w1
  printf 'window=sess:w1\nbackend=herdr\nharness=%s\nkind=ship\nworktree=%s\naccount=%s\nbranch=fm/w1\nbusy_gen=g1\nspawn_gen=s%s.1.1\n' \
    "${1:-claude}" "$WORKTREE" "$ACCOUNT" "$T0" > "$STATE/w1.meta"
  printf 'g1\n' > "$STATE/w1.busy-gen"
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

test_session_cap() {
  reset
  printf 'max-sessions=1\n' > "$CONFIG/session-runner"
  session_one
  assert_equals max-sessions "$(run_task $((T0 + HOUR + 300)))" 'the session cap stops the run'
  assert_equals 0 "$(relaunches)" 'no relaunch past the cap'
  assert_equals stopped "$(rec outcome)" 'the run is stopped'
  assert_contains "$(wakes)" 'the 1-session cap is reached with items 2,3 still failing' 'firstmate is told why'
  assert_contains "$(wakes)" 'summary: bin/fm-session-runner.sh report w1' 'and where the summary is'
  assert_equals 1 "$(wakes | wc -l | tr -d ' ')" 'once'
  assert_equals stopped "$(run_task $((T0 + 2 * HOUR)))" 'a stopped run stays stopped'
  assert_equals 1 "$(wakes | wc -l | tr -d ' ')" 'and wakes nobody again'
  assert_contains "$(cat "$DATA/w1/session-runner-report.md")" '- Outcome: stopped (the 1-session cap' 'the report names the stop'
  reset
  session_one
  assert_equals relaunched "$(run_task $((T0 + HOUR + 300)))" 'the default cap allows more sessions'
  pass 'session cap'
}

test_hours_cap() {
  reset
  session_one
  assert_equals max-hours "$(run_task $((T0 + 12 * HOUR)))" 'twelve hours since the first start stops the run'
  assert_contains "$(wakes)" 'the 12-hour cap' 'firstmate is told'
  reset
  printf 'max-hours=24\n' > "$CONFIG/session-runner"
  session_one
  assert_equals relaunched "$(run_task $((T0 + 12 * HOUR)))" 'a configured cap applies'
  pass 'hours cap'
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

test_two_sessions_without_progress_stop() {
  reset
  session_one
  run_task $((T0 + HOUR + 300)) >/dev/null
  # Session 2 commits notes but passes nothing.
  progress 'tried 2' '- [x] 1. upload in pieces' '- [ ] 2. resume (tried once)' '- [ ] 3. sweep'
  idle_at $((T0 + 2 * HOUR))
  FM_TEST_NEXT_START=$((T0 + 2 * HOUR + 300))
  assert_equals relaunched "$(run_task $((T0 + 2 * HOUR + 300)))" 'one session with no new item still relaunches'
  assert_equals 1 "$(rec idle_streak)" 'it is counted'
  idle_at $((T0 + 3 * HOUR))
  assert_equals no-progress "$(run_task $((T0 + 3 * HOUR + 300)))" 'the second in a row stops the run'
  assert_equals 2 "$(relaunches)" 'without a third relaunch'
  assert_contains "$(wakes)" '2 sessions in a row passed no new item; items 2,3 still failing' 'firstmate is told'
  pass 'two no-progress sessions stop the run'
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
  assert_equals skip "$(run_task $((T0 + HOUR + 300)))" 'pi relaunches keep the conversation, so pi is skipped'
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
  pass 'a failed relaunch stops'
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
  pass 'brief flag'
}

test_fresh_session_starts_while_items_fail
test_finish_when_all_pass
test_all_passing_without_pr_stops_and_tells_firstmate
test_session_cap
test_hours_cap
test_tokens_cap
test_two_sessions_without_progress_stop
test_progress_resets_the_streak
test_reopened_item_is_counted
test_open_work_is_left_alone
test_only_opted_in_local_ship_builds
test_missing_progress_file_stops
test_relaunch_by_firstmate_starts_next_session
test_failed_relaunch_stops
test_items_parser
test_entry_script_and_tick
test_brief_flag
