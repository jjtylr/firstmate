#!/usr/bin/env bash
# tests/fm-session-start-page.test.sh - the Bridge's start page as the first
# section of the session-start digest (bin/fm-session-start.sh step 0, read by
# bin/fm-bridge-chat.py start-page).
#
# Coverage, each through the real scripts on scratch homes and a stand-in
# Bridge on 127.0.0.1 (tests/fixtures/fm-start-page-standin.py):
#   - a new session (bin/fm-sessionstart-run.sh with a Claude startup payload),
#     a /clear re-emit, and a secondmate home's own start each put the page
#     whole, byte for byte, as the report file's first section, with a
#     read-check word after it, and never in the hook's printed output; the
#     report's words confirm the read
#   - a Bridge that hangs, fails, serves no version, or is down gives the one
#     fallback line, the start stays within its 5-second bound, the lock is
#     acquired, and a wake queued before the start is still presented
#   - a home with no config/bridge-chat prints no start-page text at all
#   - state/start-page.json records whether the page was read, and a
#     compaction keeps the conversation's start time
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }

SESSION_START="$ROOT/bin/fm-session-start.sh"
RUN="$ROOT/bin/fm-sessionstart-run.sh"
STANDIN="$ROOT/tests/fixtures/fm-start-page-standin.py"
PYTHON_DIR=$(dirname "$(command -v python3)")
BASE_PATH="${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}:$PYTHON_DIR"
TMP_ROOT=$(fm_test_tmproot fm-session-start-page)
trap fm_test_cleanup EXIT
unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE \
  FM_TASK_ID FM_TASK_INBOX FM_SESSIONSTART_POINTER CLAUDE_PROJECT_DIR

# The stand-in Bridge, shared by every test; each test sets its mode.
BRIDGE="$TMP_ROOT/bridge"
mkdir -p "$BRIDGE"
printf 'ok\n' > "$BRIDGE/mode"
python3 "$STANDIN" "$BRIDGE" >/dev/null 2>&1 &
i=0
while [ ! -s "$BRIDGE/port" ]; do
  i=$((i + 1))
  [ "$i" -lt 200 ] || fail "the stand-in Bridge did not start"
  sleep 0.05
done
BRIDGE_URL="http://127.0.0.1:$(cat "$BRIDGE/port")"

# A page with characters a shell or printf would change if it touched them.
write_page() {  # <id>
  {
    printf '<!-- ripplez-start-page v1 -->\n'
    printf '# Start page: %s\n\n' "$1"
    # shellcheck disable=SC2016  # The page carries these characters literally.
    printf 'PAGE-BODY-%s: 100%% of `cards` cost $HOME and \\n stays literal.\n' "$1"
    printf '## Your cards\nSource: the Bridge, read now.\n- open: board/key: a question?\n'
  } > "$BRIDGE/page.$1"
}
write_page main
write_page ui

# new_home <name> [lead|none] [secondmate-id]: a firstmate root (a git repo with
# AGENTS.md and bin/) that is also its own home, with config/bridge-chat naming
# the stand-in unless lead is `none`. Prints the home.
new_home() {
  local name=$1 lead=${2:-main} mate=${3:-} home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  git init -q -b main "$home"
  git -C "$home" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q --allow-empty -m init
  : > "$home/AGENTS.md"
  ln -s "$ROOT/bin" "$home/bin"
  [ -z "$mate" ] || printf '%s\n' "$mate" > "$home/.fm-secondmate-home"
  [ "$lead" = none ] || printf 'url=%s\nlead=%s\n' "$BRIDGE_URL" "$lead" > "$home/config/bridge-chat"
  printf '%s\n' "$home"
}

# Run the native session-open entry point the way Claude's hook does.
run_hook() {  # <home> <source> <session-id>
  printf '{"session_id":"%s","source":"%s","hook_event_name":"SessionStart"}' "$3" "$2" |
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
      FM_HOME="$1" FM_ROOT_OVERRIDE="$1" PATH="$BASE_PATH" FM_SESSIONSTART_POINTER=1 \
      "$RUN"
}

run_start() {  # <home> [fm-session-start args...]
  local home=$1
  shift
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home" PATH="$BASE_PATH" \
    "$SESSION_START" "$@"
}

# The report's first section after the title is the start page, which holds the
# page whole, followed by a read-check word; the hook output holds none of it.
assert_page_first_and_whole() {  # <hook-output> <report> <id> <what>
  local out=$1 report=$2 id=$3 what=$4 body page first_section
  [ -f "$report" ] || fail "$what: no report file was written"
  assert_not_contains "$out" "PAGE-BODY-$id" "$what: the hook's printed output carried the page"
  assert_contains "$out" "Read the WHOLE file now" "$what: the hook did not point at the report"
  body=$(cat "$report")
  page=$(cat "$BRIDGE/page.$id")
  [[ "$body" == *"$page"* ]] || fail "$what: the report does not hold the page byte for byte"
  first_section=$(awk '/^={80}$/ { n++; next } n == 3 && NF { print; exit }' "$report")
  assert_equals "START PAGE (from the Bridge)" "$first_section" "$what: the start page is not the report's first section"
  awk -v id="PAGE-BODY-$id" 'index($0, id) { seen = 1 } seen && /^read-check word: / { found = 1; exit } /^LOCK$/ { exit } END { exit !found }' "$report" \
    || fail "$what: no read-check word follows the page before the lock section"
}

confirm_read() {  # <home> <report>
  local codes
  codes=$(sed -n 's/^read-check word: //p' "$2" | tr '\n' ' ')
  # shellcheck disable=SC2086  # One argument per word, as the pointer asks.
  FM_HOME="$1" "$SESSION_START" --confirm-read $codes >/dev/null \
    || fail "the report's own read-check words were refused"
}

json_field() {  # <file> <key>
  python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2]); print("null" if v is None else str(v).lower() if isinstance(v,bool) else v)' "$1" "$2"
}

test_new_session_reads_the_page_first_in_the_report() {
  local home out report
  printf 'ok\n' > "$BRIDGE/mode"
  home=$(new_home fresh main)
  out=$(run_hook "$home" startup sess-new)
  report="$home/state/.session-start-report.sess-new"
  assert_page_first_and_whole "$out" "$report" main "a new session"
  assert_grep "GET /api/mates/main/start-page" <(sed 's/^/GET /' "$BRIDGE/requests") "the start did not ask for main's page"
  confirm_read "$home" "$report"
  assert_equals true "$(json_field "$home/state/start-page.json" read_page)" "start-page.json did not record the page as read"
  assert_equals startup "$(json_field "$home/state/start-page.json" source)" "start-page.json did not record the source"
  assert_equals sess-new "$(json_field "$home/state/start-page.json" session_id)" "start-page.json did not record the session"
  pass "a new session puts the page whole as the report's first section, outside the hook output"
}

test_clear_reemit_reads_the_page_first_and_compact_keeps_the_start() {
  local home out report began
  printf 'ok\n' > "$BRIDGE/mode"
  home=$(new_home cleared main)
  run_start "$home" --source startup >/dev/null
  printf '{\n  "v": 1,\n  "written_at": "2026-01-01T00:00:00Z",\n  "began_at": "2026-01-01T00:00:00Z",\n  "read_page": true,\n  "source": "startup",\n  "lock_pid": %s,\n  "session_id": null\n}\n' \
    "$(cat "$home/state/.lock")" > "$home/state/start-page.json"
  out=$(run_start "$home" --reemit --source compact --pointer --session-id sess-compact)
  assert_page_first_and_whole "$out" "$home/state/.session-start-report.sess-compact" main "a compaction re-emit"
  assert_equals 2026-01-01T00:00:00Z "$(json_field "$home/state/start-page.json" began_at)" "a compaction moved the conversation's start"
  out=$(run_start "$home" --reemit --source clear --pointer --session-id sess-clear)
  report="$home/state/.session-start-report.sess-clear"
  assert_page_first_and_whole "$out" "$report" main "a /clear re-emit"
  assert_contains "$(cat "$report")" "SESSION START (CONTEXT RE-EMIT)" "the /clear run was not a re-emit"
  confirm_read "$home" "$report"
  began=$(json_field "$home/state/start-page.json" began_at)
  assert_not_equals 2026-01-01T00:00:00Z "$began" "a /clear kept the old conversation's start"
  pass "a /clear re-emit reads the page first, and a compaction keeps the conversation's start"
}

test_secondmate_start_reads_its_own_page() {
  local home out
  printf 'ok\n' > "$BRIDGE/mode"
  home=$(new_home mate ui fmtest-ui)
  out=$(run_hook "$home" startup sess-mate)
  assert_page_first_and_whole "$out" "$home/state/.session-start-report.sess-mate" ui "a secondmate's start"
  assert_not_contains "$(cat "$home/state/.session-start-report.sess-mate")" "PAGE-BODY-main" "a secondmate read main's page"
  pass "a secondmate home's start reads its own mate's page"
}

# One failing Bridge: the one line, the bound, the lock, and the wake queue.
check_failing_bridge() {  # <mode> <expected reason fragment> [url]
  local mode=$1 reason=$2 url=${3:-$BRIDGE_URL} home out report start elapsed lines
  printf '%s\n' "$mode" > "$BRIDGE/mode"
  home=$(new_home "fail-$mode" main)
  [ -z "${3:-}" ] || printf 'url=%s\nlead=main\n' "$url" > "$home/config/bridge-chat"
  append_wake "$home/state" check "page-test-$mode" "queued-before-start-$mode"
  start=$(date +%s)
  out=$(run_hook "$home" startup "sess-$mode")
  elapsed=$(( $(date +%s) - start ))
  report="$home/state/.session-start-report.sess-$mode"
  [ -f "$report" ] || report=/dev/null
  body=$(printf '%s\n%s\n' "$out" "$(cat "$report")")
  lines=$(printf '%s\n' "$body" | grep -c "^START PAGE: the Bridge's start page could not be read")
  assert_equals 1 "$lines" "$mode: the fallback line did not appear exactly once"
  assert_contains "$body" "($reason" "$mode: the fallback line did not give its reason"
  assert_contains "$body" "so check the Bridge before asking the captain for anything." "$mode: the fallback line lost its instruction"
  assert_not_contains "$body" "START PAGE (from the Bridge)" "$mode: a page section was printed for a failed read"
  assert_contains "$body" "lock acquired" "$mode: the lock was not acquired as before"
  assert_contains "$body" "queued-before-start-$mode" "$mode: the wake queued before the start was not presented"
  assert_equals false "$(json_field "$home/state/start-page.json" read_page)" "$mode: start-page.json did not record the failed read"
  [ "$elapsed" -le 60 ] || fail "$mode: the start took ${elapsed}s"
  printf '%s\n' "$elapsed"
}

test_failing_bridge_leaves_one_line_and_starts_as_before() {
  local ok_home ok_start ok_elapsed hang_elapsed
  printf 'ok\n' > "$BRIDGE/mode"
  ok_home=$(new_home timing main)
  ok_start=$(date +%s)
  run_hook "$ok_home" startup sess-timing >/dev/null
  ok_elapsed=$(( $(date +%s) - ok_start ))
  hang_elapsed=$(check_failing_bridge hang "the Bridge did not answer within 5 seconds") || exit 1
  [ "$hang_elapsed" -le $((ok_elapsed + 5 + 10)) ] \
    || fail "a hanging Bridge took ${hang_elapsed}s against ${ok_elapsed}s with a working one: more than its 5-second bound"
  check_failing_bridge fail "the Bridge answered 500" >/dev/null || exit 1
  check_failing_bridge noversion "the page carried no version this home knows" >/dev/null || exit 1
  check_failing_bridge down "the Bridge could not be reached" "http://127.0.0.1:1" >/dev/null || exit 1
  pass "a Bridge that hangs, fails, has no version, or is down leaves one line and the start works as before"
}

test_home_without_a_bridge_starts_as_today() {
  local home out body before
  printf 'ok\n' > "$BRIDGE/mode"
  before=$(wc -l < "$BRIDGE/requests" | tr -d ' ')
  home=$(new_home no-bridge none)
  out=$(run_hook "$home" startup sess-none)
  body=$(printf '%s\n%s\n' "$out" "$(cat "$home/state/.session-start-report.sess-none" 2>/dev/null)")
  assert_not_contains "$body" "START PAGE" "a home with no Bridge printed start-page text"
  assert_contains "$body" "lock acquired" "a home with no Bridge did not start as before"
  assert_equals "$before" "$(wc -l < "$BRIDGE/requests" | tr -d ' ')" "a home with no Bridge asked the Bridge for a page"
  assert_equals null "$(json_field "$home/state/start-page.json" read_page)" "a home with no Bridge recorded a page read"
  pass "a home with no Bridge chat starts exactly as before, with no start-page line"
}

fm_test_run \
  test_new_session_reads_the_page_first_in_the_report \
  test_clear_reemit_reads_the_page_first_and_compact_keeps_the_start \
  test_secondmate_start_reads_its_own_page \
  test_failing_bridge_leaves_one_line_and_starts_as_before \
  test_home_without_a_bridge_starts_as_today
