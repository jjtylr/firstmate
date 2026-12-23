#!/usr/bin/env bash
# tests/fm-wake-report-id.test.sh - the report id settles which saved report
# answers which granted alert, in the two critical race sequences (see "The
# two critical sequences" below); records the report id adds stay readable
# by the version before it, and this version runs on a home that version left
# (AGENTS.md "How we work": a version leaves the home's records readable by
# the version before it; bin/fm-version.sh back).
#
# The records this version adds or changes: the outcome store row (the report
# tag at the end of its wake text, bin/fm-branch-outcome.sh), the report index
# and the row-task record (new files, bin/fm-wake-grant.sh), the host's turn
# record (generation= and grant= lines, bin/fm-supervision-host.sh), and a
# worker's status line ([closes=own], bin/fm-task-status.sh). One home is
# built by this version's own scripts holding every one of them; then the
# previous version's scripts run on it as main and as the branch would after
# a rollback; then this version runs again on the home they left, and on a
# home only the previous version ever ran.
#
# FM_TEST_PREVIOUS_BIN names the previous version's bin/ (for example
# `git archive origin/main bin` unpacked); unset, each rollback case says it
# was skipped (the sequence cases need no previous tree). Every case runs in
# a throwaway home with fabricated alerts for tasks alpha and beta; the grant
# owner is this test's own shell, as the supervision host would be.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-report-id)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

BIN="$ROOT/bin"
GRANT="$BIN/fm-wake-grant.sh"
DRAIN="$BIN/fm-wake-drain.sh"
REPORT="$BIN/fm-branch-report.sh"
PREV=${FM_TEST_PREVIOUS_BIN:-}

# Write the host's turn record for <generation>'s live grant, as this
# version's host writes it (generation= and grant= included).
write_turn() {  # <dir> <generation> <rows> <tasks>
  local token
  token=$(FM_STATE_OVERRIDE="$1/state" "$GRANT" token "$2" 2>/dev/null) || token=
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=0\nwake=fixture wake\nposture=attended\ngeneration=%s\ngrant=%s\n' \
    "$2.1" "$3" "$4" "$2" "$token" > "$1/state/.supervision-host-turn"
}

# The grant the host's turn record names, which the host also exports to the
# report command as FM_BRANCH_REPORT_GRANT.
turn_grant() {  # <dir>
  sed -n 's/^grant=//p' "$1/state/.supervision-host-turn" 2>/dev/null | head -n 1
}

as_branch() {  # <dir> <generation> <command> [args...]
  local dir=$1 generation=$2 grant
  shift 2
  grant=$(turn_grant "$dir")
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch \
    FM_BRANCH_REPORT_TURN="$generation.1" FM_BRANCH_REPORT_GRANT="$grant" "$@"
}

as_prev() {  # <dir> <script> [args...]: a previous-version script, as main
  local dir=$1 script=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" "$PREV/$script" "$@"
}

# The report id a report printed.
id_of() {  # <report-output-file>
  sed -n 's/.*add --report \([0-9a-f]\{32\}\) to the WAKE_ACK_REQUIRED.*/\1/p' "$1" | head -1
}

ack_args() {  # <drain-stderr-file>
  sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1"
}

queued() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

index_kind() {  # <dir> <kind>
  [ -f "$1/state/.wake-report-index" ] || return 0
  awk -F '\t' -v k="$2" '$1 == "fm-wake-report-v1" && $2 == k' "$1/state/.wake-report-index"
}

file_sum() { if [ -f "$1" ]; then cksum < "$1"; else echo absent; fi; }

# This version's status command for task alpha, bound to its launch.
task_status() {  # <dir> <verb> <note>
  FM_TASK_ID=alpha FM_TASK_LAUNCH=s1790000000.111.222 FM_HOME="$1" \
    "$BIN/fm-task-status.sh" "$1/state/alpha.status" "$1/config" "$2" -- "$3"
}

prev_status_view() {  # <bin> <status-file>: open decision keys, then the latest verb and terminal
  bash -c '. "$1/fm-classify-lib.sh"
    printf "open=%s\n" "$(status_open_decisions "$2" ship | cut -f1 | tr "\n" " ")"
    l=$(last_status_line "$2"); printf "latest=%s" "$(status_line_verb "$l")"; status_is_terminal_verb "$l" && printf " terminal"; echo' \
    _ "$1" "$2"
}

# --- The two critical sequences (carried from the earlier report-id build) ---
#
# Which saved report answers which granted alert is settled by the report's
# own id, never worked out afterwards from its summary, the store's position
# or the time (bin/fm-wake-grant.sh "Replay"). Each case below is one exact
# sequence of reports racing on one grant, in a throwaway home with
# fabricated alerts for task alpha. A report is stopped after it has taken
# its alerts and before it saves, by running a copy of bin/ with two shims:
# with FM_TEST_APPEND_HOLD set, `fm-wake-grant.sh save` (this version: the
# save that takes the grant lock) records its process id and waits on that
# per-report FIFO before it starts, then runs the real save with the hold
# cleared; and `fm-branch-outcome.sh append` does the same, which is where an
# earlier tree with no save command is held. "stop" kills a report while it
# waits. These cases drive only the grant's activate, publish and release,
# the report command, the branch drain and its printed acknowledgement, so
# they run unchanged against an earlier tree: the launch's grant
# (FM_BRANCH_REPORT_GRANT) is ignored there, and the acknowledgement adds
# --report <id> for each id a report printed, and nothing on a tree whose
# reports print none.
SEQ_BIN="$TMP_ROOT/seq-bin"
cp -R "$ROOT/bin" "$SEQ_BIN"
mv "$SEQ_BIN/fm-branch-outcome.sh" "$SEQ_BIN/fm-branch-outcome.real.sh"
mv "$SEQ_BIN/fm-wake-grant.sh" "$SEQ_BIN/fm-wake-grant.real.sh"
cat > "$SEQ_BIN/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = append ] && [ -n "${FM_TEST_APPEND_HOLD:-}" ]; then
  printf '%s\n' "$$" > "$FM_TEST_APPEND_HOLD.pid"
  read -r _ < "$FM_TEST_APPEND_HOLD"
fi
exec "${BASH_SOURCE[0]%/*}/fm-branch-outcome.real.sh" "$@"
SH
cat > "$SEQ_BIN/fm-wake-grant.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = save ] && [ -n "${FM_TEST_APPEND_HOLD:-}" ]; then
  printf '%s\n' "$$" > "$FM_TEST_APPEND_HOLD.pid"
  read -r _ < "$FM_TEST_APPEND_HOLD"
  unset FM_TEST_APPEND_HOLD
fi
exec "${BASH_SOURCE[0]%/*}/fm-wake-grant.real.sh" "$@"
SH
chmod +x "$SEQ_BIN/fm-branch-outcome.sh" "$SEQ_BIN/fm-wake-grant.sh"
SEQ_GRANT="$SEQ_BIN/fm-wake-grant.sh"
SEQ_DRAIN="$SEQ_BIN/fm-wake-drain.sh"
SEQ_REPORT="$SEQ_BIN/fm-branch-report.sh"

# Activate a grant generation owned by this shell, publish rows 1 and 2 for
# alpha, and write the host's turn record for it (the token is empty on a tree
# with no token command, which reads only the generation).
grant_turn() {  # <dir> <generation>
  FM_STATE_OVERRIDE="$1/state" "$SEQ_GRANT" activate "$$" "$2" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$1/state" "$SEQ_GRANT" publish "$2" 1=alpha 2=alpha || fail "fixture: grant publication failed"
  write_turn "$1" "$2" "1 2" alpha
}

new_case() {  # <name>: two distinct alerts for alpha that the drain does not fold together
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1
  printf '%s\n' "$dir"
}

# report <dir> <name> <rows> <summary>: one report on alpha under g1, run to the end.
report() {
  as_branch "$1" g1 "$SEQ_REPORT" --task alpha --verdict routine --summary "$4" --rows "$3" > "$1/report-$2.out" 2>&1
}

# report_held <dir> <name> <rows> <summary>: start a report under g1 that
# stops just before its save; it carries the grant the turn record names now.
report_held() {
  local dir=$1 name=$2 hold="$1/hold-$2" i pid
  mkfifo "$hold" || fail "fixture: mkfifo failed"
  as_branch "$dir" g1 env FM_TEST_APPEND_HOLD="$hold" "$SEQ_REPORT" --task alpha --verdict routine --summary "$4" --rows "$3" \
    > "$dir/report-$name.out" 2>&1 &
  pid=$!
  printf '%s\n' "$pid" > "$hold.report"
  for i in $(seq 1 200); do
    [ -s "$hold.pid" ] && return 0
    kill -0 "$pid" 2>/dev/null || fail "report $name ended before its save: $(cat "$dir/report-$name.out")"
    sleep 0.05
  done
  fail "report $name never reached its save"
}

# release <dir> <name>: let a held report save its outcome and finish.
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

# The report id a named report printed, or nothing on a tree that prints none.
seq_id_of() {  # <dir> <name>
  sed -n 's/.*--report \([0-9a-f]\{32\}\).*/\1/p' "$1/report-$2.out" | head -1
}

seq_of() {  # <dir> <name>: the outcome a report recorded
  sed -n 's/.*recorded seq \([0-9][0-9]*\).*/\1/p' "$1/report-$2.out" | head -1
}

# The replay a restarted host makes: its grant generation ends, a fresh one
# grants the same queued alerts, and the branch drains. ACK_ARGS is the
# printed acknowledgement.
replay() {  # <dir>
  FM_STATE_OVERRIDE="$1/state" "$SEQ_GRANT" release g1 || fail "replay: release failed"
  grant_turn "$1" g2
  as_branch "$1" g2 "$SEQ_DRAIN" > "$1/replay.out" 2> "$1/replay.err" || fail "replay drain failed: $(cat "$1/replay.err")"
  ACK_ARGS=$(ack_args "$1/replay.err")
  [ -n "$ACK_ARGS" ] || fail "replay drain printed no acknowledgement: $(cat "$1/replay.err")"
}

# The printed acknowledgement plus --report for every id the named reports
# printed; its exit status is not the verdict (the queue is).
acknowledge() {  # <dir> <name>...
  local dir=$1 extra='' id name
  shift
  for name in "$@"; do
    id=$(seq_id_of "$dir" "$name")
    [ -z "$id" ] || extra="$extra --report $id"
  done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments and --report pairs.
  as_branch "$dir" g2 "$SEQ_DRAIN" $ACK_ARGS $extra 2>> "$dir/ack.err" || true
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

# One alert granted: row 1 for alpha, beside row 2, which no grant names.
# grant_one <dir> <generation>: (re)publish row 1 under <generation> and write
# the host's turn record for it.
grant_one() {
  FM_STATE_OVERRIDE="$1/state" "$SEQ_GRANT" publish "$2" 1=alpha || fail "fixture: grant publication failed"
  write_turn "$1" "$2" 1 alpha
}

new_one_case() {  # <name>
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-other "stale: fm-other (idle)" || fail "append failed"
  FM_STATE_OVERRIDE="$dir/state" "$SEQ_GRANT" activate "$$" g1 || fail "fixture: grant activation failed"
  grant_one "$dir" g1
  printf '%s\n' "$dir"
}

# The branch drain under the live grant; ACK_ARGS is its printed acknowledgement.
drain_now() {  # <dir>
  as_branch "$1" g1 "$SEQ_DRAIN" > "$1/drain.out" 2> "$1/drain.err" || fail "branch drain failed: $(cat "$1/drain.err")"
  ACK_ARGS=$(ack_args "$1/drain.err")
  [ -n "$ACK_ARGS" ] || fail "branch drain printed no acknowledgement: $(cat "$1/drain.err")"
}

# ack_now <dir> [<report-id>...]: ACK_ARGS as printed, plus --report for each id.
ack_now() {
  local dir=$1 extra='' id
  shift
  for id in "$@"; do [ -z "$id" ] || extra="$extra --report $id"; done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments and --report pairs.
  as_branch "$dir" g1 "$SEQ_DRAIN" $ACK_ARGS $extra 2>> "$dir/ack.err" || true
}

# Critical sequence 2. Grant A publishes row 1 for alpha; report A on row 1 is
# held before its save; grant A is released; row 1 is replaced by a different
# alpha alert that reuses sequence 1 (as a lost sequence counter would leave
# it); grant B publishes it under the same generation; report A's save then
# lands. Report A reserved the old alert under grant A, which ended before it
# saved, so it binds nothing: the replacement stays queued however the
# acknowledgement is run. This version refuses that save, so nothing is
# stored (bin/fm-wake-grant.sh save: a reservation that is no longer live is
# refused; one that lands anyway by another route is late, which
# tests/fm-wake-report-seams.test.sh proves); a tree that stores it must
# still bind nothing with it, so the case holds on either.
test_delayed_report_binds_nothing_to_the_replacement_alert() {
  local dir out id epoch stored
  dir=$(new_one_case seq2)
  report_held "$dir" a 1 "alpha is healthy"
  FM_STATE_OVERRIDE="$dir/state" "$SEQ_GRANT" release g1 || fail "fixture: release of grant A failed"
  epoch=$(awk -F '\t' '$2 == 1 { print $1 + 1 }' "$dir/state/.wake-queue")
  if ! awk -F '\t' -v OFS='\t' -v e="$epoch" '$2 == 1 { $1 = e; $5 = "signal: alpha again" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" || ! mv "$dir/queue.new" "$dir/state/.wake-queue"; then
    fail "fixture: could not replace row 1"
  fi
  grant_one "$dir" g1
  release "$dir" a
  stored=$(store_rows "$dir")
  case "$stored" in
    0) assert_contains "$(cat "$dir/report-a.out")" "is no longer current, so nothing was saved" \
         "a save after its grant ended must be refused for that reason" ;;
    1) ;;
    *) fail "report A saved more than one outcome: $stored" ;;
  esac

  drain_now "$dir"
  out=$(cat "$dir/drain.out")
  assert_contains "$out" "signal: alpha again" "fixture: grant B must present the replacement alert"
  assert_not_contains "$out" "REPORTED: row 1" "report A must not read as answering the replacement alert"
  ack_now "$dir"
  [ "$(queued "$dir")" = "1 2" ] || fail "grant B's printed acknowledgement cleared the replacement alert: queue holds '$(queued "$dir")'"
  # A refused save prints no id; its reservation in the index still names it.
  id=$(seq_id_of "$dir" a)
  [ -n "$id" ] || id=$(index_kind "$dir" reserve | awk -F '\t' 'NR == 1 { print $3 }')
  ack_now "$dir" "$id"
  [ "$(queued "$dir")" = "1 2" ] || fail "grant B's acknowledgement naming report A cleared the replacement alert: queue holds '$(queued "$dir")'"
  [ "$(store_rows "$dir")" = "$stored" ] || fail "the acknowledgements saved another outcome: $(store_rows "$dir")"
  pass "a delayed report binds nothing to the alert that replaced its own under a new grant"
}

# One fact changed: no release and no replacement. Report A is held, then
# released; it saves while grant A is live and covers row 1; grant A's printed
# acknowledgement naming it consumes row 1 once, and running it again
# consumes nothing more.
test_delayed_report_without_a_replacement_covers_its_own_alert() {
  local dir id
  dir=$(new_one_case seq2-changed)
  report_held "$dir" a 1 "alpha is healthy"
  release "$dir" a
  [ "$(store_rows "$dir")" = 1 ] || fail "report A must have saved one outcome, got $(store_rows "$dir")"
  id=$(seq_id_of "$dir" a)
  drain_now "$dir"
  assert_contains "$(cat "$dir/drain.out")" "REPORTED: row 1" "report A must read as answering its own alert"
  ack_now "$dir" "$id"
  [ "$(queued "$dir")" = 2 ] || fail "report A's acknowledgement must clear row 1 once: queue holds '$(queued "$dir")'"
  ack_now "$dir" "$id"
  [ "$(queued "$dir")" = 2 ] || fail "a second acknowledgement changed the queue: '$(queued "$dir")'"
  pass "a delayed report with no replacement covers its own alert, and its acknowledgement clears it once"
}

# Every record this version adds or changes, written by this version's own
# scripts in one home: an id-tagged outcome row with its saved and cover
# lines, an unsaved reservation retired by a release, one superseded by a
# republish with another scope, an acted line, the row-task record with its
# checksums, this version's turn record, and a [closes=own] completion beside
# a supervisor's open decision. Then the previous version runs on that home:
# every outcome-store read and an append, a report under this version's turn
# record, the branch drain and the grant's life cycle, main's drain and
# acknowledgement, and the status fold. It refuses this version's
# acknowledgement as a usage error that consumes nothing, and it never
# changes the report index.
test_previous_version_reads_this_versions_records() {
  [ -n "$PREV" ] || { pass "previous version reads this version's records # SKIP FM_TEST_PREVIOUS_BIN unset"; return 0; }
  local dir id_a token1 token2 id_r id_s out rc index_sum view ack seq_prev sub
  dir=$(make_case rollback)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  mkdir -p "$dir/config"
  printf 'kind=ship\nspawn_gen=s1790000000.111.222\n' > "$dir/state/alpha.meta"

  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g1 || fail "fixture: activate g1 failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha 2=alpha || fail "fixture: publish g1 failed"
  write_turn "$dir" g1 "1 2" alpha
  as_branch "$dir" g1 "$REPORT" --task alpha --verdict routine --summary "alpha is healthy" --rows 1 > "$dir/report-a.out" 2>&1 \
    || fail "report A failed: $(cat "$dir/report-a.out")"
  id_a=$(id_of "$dir/report-a.out")
  [ -n "$id_a" ] || fail "report A printed no report id: $(cat "$dir/report-a.out")"
  token1=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1) || fail "fixture: no token"
  id_r=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token1" --task alpha --actor branch --launch g1.1 2) \
    || fail "fixture: reserve on row 2 failed"
  id_r=${id_r%% *}
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" acted alpha steer || fail "fixture: acted failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: activate g2 failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 2=alpha 3=beta || fail "fixture: publish g2 failed"
  token2=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g2) || fail "fixture: no token g2"
  id_s=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token2" --task alpha --actor branch --launch g2.1 2) \
    || fail "fixture: reserve under g2 failed"
  id_s=${id_s%% *}
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 --unscoped 2 3 || fail "fixture: republish g2 failed"
  token2=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g2) || fail "fixture: no token after the republish"
  write_turn "$dir" g2 "2 3" "alpha beta"
  task_status "$dir" working "setup done" >/dev/null || fail "fixture: working status refused"
  printf 'needs-decision [key=pending-reply-r1] [at=1790000001]: pending-reply-missed: reply overdue\n' >> "$dir/state/alpha.status"
  task_status "$dir" 'done' "PR https://example.invalid/pr/1" >/dev/null || fail "fixture: done status refused"

  # The home holds every new record.
  [ "$(index_kind "$dir" reserve | wc -l | tr -d ' ')" = 3 ] || fail "expected three reservations: $(cat "$dir/state/.wake-report-index")"
  [ "$(index_kind "$dir" saved | cut -f3)" = "$id_a" ] || fail "report A has no saved line"
  [ "$(index_kind "$dir" cover | cut -f3)" = "$id_a" ] || fail "report A has no cover line"
  [ "$(index_kind "$dir" retired | cut -f3,4)" = "$id_r	released" ] || fail "the release retired nothing: $(cat "$dir/state/.wake-report-index")"
  [ "$(index_kind "$dir" superseded | cut -f3)" = "$id_s" ] || fail "the republish superseded nothing: $(cat "$dir/state/.wake-report-index")"
  [ -n "$(index_kind "$dir" acted)" ] || fail "no acted line"
  head -n 1 "$dir/state/.branch-eligible-row-tasks" | grep -q '^fm-branch-grant-tasks-v1	0	' \
    || fail "no unscoped row-task record: $(cat "$dir/state/.branch-eligible-row-tasks")"
  grep -q '[0-9]-[0-9]' "$dir/state/.branch-eligible-row-tasks" || fail "the row-task record holds no row checksums"
  grep -q "\[report=$id_a\]\"" "$dir/state/branch-outcomes.jsonl" || fail "the outcome row carries no report tag"
  grep -q "^grant=$token2\$" "$dir/state/.supervision-host-turn" || fail "the turn record names no grant"
  tail -n 1 "$dir/state/alpha.status" | grep -q '^done \[closes=own\] \[at=' || fail "no [closes=own] completion"
  view=$(prev_status_view "$BIN" "$dir/state/alpha.status")
  assert_contains "$view" "open=pending-reply-r1 " "this version keeps the supervisor's decision open after the completion"
  index_sum=$(file_sum "$dir/state/.wake-report-index")

  # The previous version reads the outcome store, tag and all, and appends after it.
  for sub in list unread present "lookup --seqs 1"; do
    # shellcheck disable=SC2086 # The subcommand and its arguments.
    out=$(as_prev "$dir" fm-branch-outcome.sh $sub 2>&1) || fail "the previous version's outcome $sub failed: $out"
    assert_contains "$out" "[report=$id_a]" "the previous version's outcome $sub must show the tagged row"
  done
  out=$(as_prev "$dir" fm-branch-outcome.sh processed-init 2>&1) || fail "the previous version's processed-init failed: $out"
  seq_prev=$(as_prev "$dir" fm-branch-outcome.sh append --task alpha --verdict routine --summary "after the rollback" 2>&1) \
    || fail "the previous version could not append to a store holding a tagged row: $seq_prev"
  [ "$seq_prev" = 2 ] || fail "the previous version's append got seq '$seq_prev', expected 2"

  # Its report command reads this version's turn record.
  as_branch "$dir" g2 "$PREV/fm-branch-report.sh" --task beta --verdict routine --summary "beta is healthy" > "$dir/prev-report.out" 2>&1 \
    || fail "the previous version's report under this version's turn record failed: $(cat "$dir/prev-report.out")"
  assert_contains "$(cat "$dir/prev-report.out")" "recorded seq 3" "the previous version's report must record its outcome"

  # Its branch drain runs under this version's grant; this version's
  # acknowledgement is a usage error to it and consumes nothing.
  as_branch "$dir" g2 "$PREV/fm-wake-drain.sh" > "$dir/prev-branch.out" 2> "$dir/prev-branch.err" \
    || fail "the previous version's branch drain failed: $(cat "$dir/prev-branch.err")"
  assert_contains "$(cat "$dir/prev-branch.out")" "signal: beta" "the previous version's branch drain must present the granted rows"
  ack=$(ack_args "$dir/prev-branch.err")
  [ -n "$ack" ] || fail "the previous version's branch drain printed no acknowledgement: $(cat "$dir/prev-branch.err")"
  rc=0
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_branch "$dir" g2 "$PREV/fm-wake-drain.sh" --grant "$token2" --report "$id_a" $ack > /dev/null 2> "$dir/prev-ack.err" || rc=$?
  expect_code 2 "$rc" "the previous version must refuse this version's acknowledgement as a usage error: $(cat "$dir/prev-ack.err")"
  [ "$(queued "$dir")" = "1 2 3" ] || fail "the refused acknowledgement consumed rows: '$(queued "$dir")'"

  # Its grant life cycle runs over the row-task record and the index.
  as_prev "$dir" fm-wake-grant.sh publish g2 2 3 || fail "the previous version's publish of the live rows failed"
  as_prev "$dir" fm-wake-grant.sh release g2 || fail "the previous version's release failed"
  as_prev "$dir" fm-wake-grant.sh activate "$$" g3 || fail "the previous version's activate failed"
  as_prev "$dir" fm-wake-grant.sh publish g3 1 || fail "the previous version's publish failed"
  as_prev "$dir" fm-wake-grant.sh deactivate "$$" g3 || fail "the previous version's deactivate failed"

  # Its main drain presents every row and its acknowledgement consumes them.
  as_prev "$dir" fm-wake-drain.sh > "$dir/prev-main.out" 2> "$dir/prev-main.err" \
    || fail "the previous version's main drain failed: $(cat "$dir/prev-main.err")"
  out=$(cat "$dir/prev-main.out")
  assert_contains "$out" "signal: alpha" "the previous version's main drain must present row 1"
  assert_contains "$out" "stale: fm-alpha" "the previous version's main drain must present row 2"
  assert_contains "$out" "signal: beta" "the previous version's main drain must present row 3"
  ack=$(ack_args "$dir/prev-main.err")
  [ -n "$ack" ] || fail "the previous version's main drain printed no acknowledgement: $(cat "$dir/prev-main.err")"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_prev "$dir" fm-wake-drain.sh $ack 2> "$dir/prev-main-ack.err" || fail "the previous version's main acknowledgement failed: $(cat "$dir/prev-main-ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the previous version's main acknowledgement left rows: '$(queued "$dir")'"

  # Its status fold reads the [closes=own] completion as done, terminal.
  view=$(prev_status_view "$PREV" "$dir/state/alpha.status")
  assert_contains "$view" "latest=done terminal" "the previous version must read the [closes=own] line as the latest, terminal event"
  [ "$(printf '%s\n' "$view" | sed -n 1p)" = "open=" ] \
    || fail "the previous version keeps its own meaning, a completion closes every decision: $view"

  [ "$(file_sum "$dir/state/.wake-report-index")" = "$index_sum" ] || fail "the previous version changed the report index"
  [ "$(store_rows "$dir")" = 3 ] || fail "expected the tagged outcome and the previous version's two, got $(store_rows "$dir")"
  cp -R "$dir" "$TMP_ROOT/rollback-left" || fail "fixture: could not keep the home the previous version left"
  pass "the previous version reads and runs on a home holding id-tagged outcomes, the report index, the row-task record, this version's turn record and a [closes=own] completion"
}

# Forward again: this version on the home the previous version left (a stale
# row-task record and index lines from before, untagged outcome rows), and on
# a home only the previous version ever ran (no index, no row-task record).
# Each activates, publishes, reports and acknowledges as on a fresh home.
forward_round() {  # <dir> <seq> <summary>
  local dir=$1 row=$2 id
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g9 || fail "this version's activate failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g9 "$row=alpha" || fail "this version's publish failed"
  write_turn "$dir" g9 "$row" alpha
  [ -n "$(turn_grant "$dir")" ] || fail "this version's grant has no token"
  as_branch "$dir" g9 "$REPORT" --task alpha --verdict routine --summary "$3" --rows "$row" > "$dir/report-f.out" 2>&1 \
    || fail "this version's report failed: $(cat "$dir/report-f.out")"
  id=$(id_of "$dir/report-f.out")
  [ -n "$id" ] || fail "this version's report printed no id: $(cat "$dir/report-f.out")"
  as_branch "$dir" g9 "$DRAIN" > "$dir/fwd.out" 2> "$dir/fwd.err" || fail "this version's drain failed: $(cat "$dir/fwd.err")"
  assert_contains "$(cat "$dir/fwd.out")" "REPORTED: row $row" "this version's drain must show the alert answered by its report"
  ACK_ARGS=$(ack_args "$dir/fwd.err")
  [ -n "$ACK_ARGS" ] || fail "this version's drain printed no acknowledgement: $(cat "$dir/fwd.err")"
  assert_contains "$ACK_ARGS" "--report $id" "this version's printed acknowledgement must name the report"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_branch "$dir" g9 "$DRAIN" $ACK_ARGS > /dev/null 2> "$dir/fwd-ack.err" || fail "this version's acknowledgement failed: $(cat "$dir/fwd-ack.err")"
  [ -z "$(queued "$dir")" ] || fail "this version's acknowledgement left rows: '$(queued "$dir")'"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" deactivate "$$" g9 || fail "this version's deactivate failed"
}

test_this_version_runs_on_a_home_the_previous_version_left() {
  [ -n "$PREV" ] || { pass "this version runs on a home the previous version left # SKIP FM_TEST_PREVIOUS_BIN unset"; return 0; }
  local dir seq before
  dir="$TMP_ROOT/rollback-left"
  [ -d "$dir" ] || fail "fixture: the rollback case left no home"
  append_wake "$dir/state" signal alpha.status "signal: alpha again" || fail "append failed"
  seq=$(awk -F '\t' 'END { print $2 }' "$dir/state/.wake-queue")
  before=$(cat "$dir/state/.wake-report-index")
  forward_round "$dir" "$seq" "alpha is healthy again"
  [ "$(store_rows "$dir")" = 4 ] || fail "expected one more outcome, got $(store_rows "$dir")"
  case "$(cat "$dir/state/.wake-report-index")" in
    "$before"*) ;;
    *) fail "this version rewrote the index the previous version left instead of appending to it" ;;
  esac

  dir=$(make_case prev-only)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  as_prev "$dir" fm-wake-grant.sh activate "$$" g1 || fail "the previous version's activate failed"
  as_prev "$dir" fm-wake-grant.sh publish g1 1 || fail "the previous version's publish failed"
  as_prev "$dir" fm-wake-grant.sh deactivate "$$" g1 || fail "the previous version's deactivate failed"
  as_prev "$dir" fm-branch-outcome.sh append --task alpha --verdict routine --summary "before the upgrade" > /dev/null \
    || fail "the previous version's append failed"
  [ ! -e "$dir/state/.wake-report-index" ] && [ ! -e "$dir/state/.branch-eligible-row-tasks" ] \
    || fail "fixture: the previous version wrote a record of this version"
  forward_round "$dir" 1 "alpha is healthy"
  [ "$(store_rows "$dir")" = 2 ] || fail "expected one more outcome, got $(store_rows "$dir")"
  pass "this version activates, publishes, reports and acknowledges on a home the previous version left"
}

fm_test_run \
  test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued \
  test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once \
  test_delayed_report_binds_nothing_to_the_replacement_alert \
  test_delayed_report_without_a_replacement_covers_its_own_alert \
  test_previous_version_reads_this_versions_records \
  test_this_version_runs_on_a_home_the_previous_version_left
