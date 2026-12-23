#!/usr/bin/env bash
# tests/fm-wake-report-id.test.sh - records the report id adds stay readable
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
# `git archive origin/main bin` unpacked); unset, each case says it was
# skipped. Every case runs in a throwaway home with fabricated alerts for
# tasks alpha and beta; the grant owner is this test's own shell, as the
# supervision host would be.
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
  test_previous_version_reads_this_versions_records \
  test_this_version_runs_on_a_home_the_previous_version_left
