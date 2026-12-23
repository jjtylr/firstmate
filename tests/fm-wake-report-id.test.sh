#!/usr/bin/env bash
# tests/fm-wake-report-id.test.sh - which saved report answers which granted
# alert is settled by the report's own id, never worked out afterwards from
# its summary, the store's position or the time (bin/fm-wake-grant.sh
# "Replay"; docs/watcher-continuity.md "Per-actor acknowledgement").
#
# Each case is one exact sequence of reports racing on one grant, built in a
# throwaway home with fabricated alerts for task alpha. A report is stopped
# between its reservation and its save by running a copy of bin/ in which
# bin/fm-branch-outcome.sh is a shim: with FM_TEST_APPEND_HOLD set, an append
# records its process id and waits on that per-report FIFO before running the
# real append; "stops" kills that report while it waits. The file drives only
# the grant's activate, publish and release, the report command, the branch
# drain and its printed acknowledgement, so it runs unchanged against an
# earlier tree: the acknowledgement adds --report <id> for each id a report
# printed, and nothing on a tree whose reports print none.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-report-id)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# The copy of bin/ with the holding shim in front of the real outcome store.
BIN="$TMP_ROOT/bin"
cp -R "$ROOT/bin" "$BIN"
mv "$BIN/fm-branch-outcome.sh" "$BIN/fm-branch-outcome.real.sh"
cat > "$BIN/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = append ] && [ -n "${FM_TEST_APPEND_HOLD:-}" ]; then
  printf '%s\n' "$$" > "$FM_TEST_APPEND_HOLD.pid"
  read -r _ < "$FM_TEST_APPEND_HOLD"
fi
exec "${BASH_SOURCE[0]%/*}/fm-branch-outcome.real.sh" "$@"
SH
chmod +x "$BIN/fm-branch-outcome.sh"
GRANT="$BIN/fm-wake-grant.sh"
DRAIN="$BIN/fm-wake-drain.sh"
REPORT="$BIN/fm-branch-report.sh"

# Activate a grant generation owned by this shell, publish rows 1 and 2 for
# alpha, and write the host's turn record for it (the token is empty on a tree
# with no token command, which reads only the generation).
grant_turn() {  # <dir> <generation>
  local dir=$1 generation=$2 token
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" "$generation" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish "$generation" 1=alpha 2=alpha || fail "fixture: grant publication failed"
  token=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token "$generation" 2>/dev/null) || token=
  printf 'turn=%s\nrows=1 2\ntasks=alpha\nunscoped=0\nwake=fixture wake\nposture=attended\ngeneration=%s\ngrant=%s\n' \
    "$generation.1" "$generation" "$token" > "$dir/state/.supervision-host-turn"
}

new_case() {  # <name>: two distinct alerts for alpha that the drain does not fold together
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1
  printf '%s\n' "$dir"
}

as_branch() {  # <dir> <generation> <command> [args...]
  local dir=$1 generation=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch \
    FM_BRANCH_REPORT_TURN="$generation.1" "$@"
}

# report <dir> <name> <rows> <summary>: one report on alpha, run to the end.
report() {
  as_branch "$1" g1 "$REPORT" --task alpha --verdict routine --summary "$4" --rows "$3" > "$1/report-$2.out" 2>&1
}

# report_held <dir> <name> <rows> <summary>: start a report that stops just
# before its outcome is appended; REPORT_PID names it.
report_held() {
  local dir=$1 name=$2 hold="$1/hold-$2" i
  mkfifo "$hold" || fail "fixture: mkfifo failed"
  as_branch "$dir" g1 env FM_TEST_APPEND_HOLD="$hold" "$REPORT" --task alpha --verdict routine --summary "$4" --rows "$3" \
    > "$dir/report-$name.out" 2>&1 &
  REPORT_PID=$!
  printf '%s\n' "$REPORT_PID" > "$hold.report"
  for i in $(seq 1 200); do
    [ -s "$hold.pid" ] && return 0
    kill -0 "$REPORT_PID" 2>/dev/null || fail "report $name ended before its save: $(cat "$dir/report-$name.out")"
    sleep 0.05
  done
  fail "report $name never reached its save"
}

# release <dir> <name>: let a held report append its outcome and finish.
release() {
  local hold="$1/hold-$2" pid
  pid=$(cat "$hold.report")
  printf 'go\n' > "$hold"
  wait "$pid" 2>/dev/null || true
}

kill_tree() {  # <pid>
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill -KILL "$1" 2>/dev/null || true
}

# stop <dir> <name>: kill a held report before its save.
stop() {
  local hold="$1/hold-$2" pid
  pid=$(cat "$hold.report")
  kill_tree "$pid"
  wait "$pid" 2>/dev/null || true
}

# The report id a report printed, or nothing on a tree that prints none.
id_of() {  # <dir> <name>
  sed -n 's/.*--report \([0-9a-f]\{32\}\).*/\1/p' "$1/report-$2.out" | head -1
}

seq_of() {  # <dir> <name>: the outcome a report recorded
  sed -n 's/.*recorded seq \([0-9][0-9]*\).*/\1/p' "$1/report-$2.out" | head -1
}

# The replay a restarted host makes: its grant generation ends, a fresh one
# grants the same queued alerts, and the branch drains. ACK_ARGS is the
# printed acknowledgement.
replay() {  # <dir>
  FM_STATE_OVERRIDE="$1/state" "$GRANT" release g1 || fail "replay: release failed"
  grant_turn "$1" g2
  as_branch "$1" g2 "$DRAIN" > "$1/replay.out" 2> "$1/replay.err" || fail "replay drain failed: $(cat "$1/replay.err")"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1/replay.err")
  [ -n "$ACK_ARGS" ] || fail "replay drain printed no acknowledgement: $(cat "$1/replay.err")"
}

# The printed acknowledgement plus --report for every id the named reports
# printed; its exit status is not the verdict (the queue is).
acknowledge() {  # <dir> <name>...
  local dir=$1 extra='' id name
  shift
  for name in "$@"; do
    id=$(id_of "$dir" "$name")
    [ -z "$id" ] || extra="$extra --report $id"
  done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_branch "$dir" g2 "$DRAIN" $ACK_ARGS $extra 2> "$dir/ack.err" || true
}

queued() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

# Critical sequence 1. On one grant, A reports r1 with summary S and stops
# before saving; B reports r1 with S, saves and covers; C reports r2 with S
# and is killed before saving; A's delayed save then lands. Only C's own
# saved outcome could answer r2, and C saved none, so the replay must leave
# r2 queued and uncertain, and clear r1 once, by B's report.
test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued() {
  local dir out seq_b
  dir=$(new_case seq1)
  report_held "$dir" a 1 "nothing to do"
  report "$dir" b 1 "nothing to do" || fail "report B failed: $(cat "$dir/report-b.out")"
  seq_b=$(seq_of "$dir" b)
  report_held "$dir" c 2 "nothing to do"
  stop "$dir" c
  release "$dir" a
  [ "$(store_rows "$dir")" = 2 ] || fail "expected A's and B's outcomes saved, got $(store_rows "$dir")"

  replay "$dir"
  out=$(cat "$dir/replay.out")
  assert_contains "$out" "UNCERTAIN REPORT: row 2" "r2, whose report was never saved, must stay an uncertain report"
  assert_not_contains "$out" "REPORTED: row 2" "no saved outcome may answer r2"
  assert_contains "$out" "REPORTED: row 1 is already answered by saved outcome $seq_b" "r1 must read as answered by B's report"
  acknowledge "$dir" a b
  [ "$(queued "$dir")" = 2 ] || fail "the late save cleared an alert it never reserved, or r1 stayed: queue holds '$(queued "$dir")'"
  acknowledge "$dir" a b
  [ "$(queued "$dir")" = 2 ] || fail "a second acknowledgement changed the queue: '$(queued "$dir")'"
  [ "$(store_rows "$dir")" = 2 ] || fail "the replay saved another outcome: $(store_rows "$dir")"
  pass "a late save of the first report binds nothing, and the third report's alert stays queued and uncertain"
}

# One fact changed: A's save lands right after B reserves, before B saves and
# before C reserves. A answers r1 first, so B's outcome is saved and answers
# nothing; r2 still has no saved report of its own.
test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once() {
  local dir out seq_a
  dir=$(new_case seq1-changed)
  report_held "$dir" a 1 "nothing to do"
  report_held "$dir" b 1 "nothing to do"
  release "$dir" a
  seq_a=$(seq_of "$dir" a)
  [ -n "$seq_a" ] || fail "report A recorded no outcome: $(cat "$dir/report-a.out")"
  release "$dir" b
  report_held "$dir" c 2 "nothing to do"
  stop "$dir" c
  [ "$(store_rows "$dir")" = 2 ] || fail "expected A's and B's outcomes saved, got $(store_rows "$dir")"

  replay "$dir"
  out=$(cat "$dir/replay.out")
  assert_contains "$out" "REPORTED: row 1 is already answered by saved outcome $seq_a" "r1 must read as answered by A's own report"
  assert_contains "$out" "UNCERTAIN REPORT: row 2" "r2, whose report was never saved, must stay an uncertain report"
  assert_not_contains "$out" "REPORTED: row 2" "no saved outcome may answer r2"
  acknowledge "$dir" a b
  [ "$(queued "$dir")" = 2 ] || fail "r1 must clear once and r2 stay: queue holds '$(queued "$dir")'"
  acknowledge "$dir" a b
  [ "$(queued "$dir")" = 2 ] || fail "a second acknowledgement changed the queue: '$(queued "$dir")'"
  [ "$(store_rows "$dir")" = 2 ] || fail "the replay saved another outcome: $(store_rows "$dir")"
  pass "a first report saved before the third reserves covers its own alert once, and the third's alert stays queued"
}

fm_test_run \
  test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued \
  test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once
