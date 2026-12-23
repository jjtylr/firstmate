#!/usr/bin/env bash
# tests/fm-wake-report-before-ack.test.sh - a supervision-branch acknowledgement
# clears only the granted alerts a saved report answers, matched by the
# report's own id (docs/watcher-continuity.md "Report before acknowledgement";
# bin/fm-wake-grant.sh owns the rules).
#
# Each case runs the real grant and report index (bin/fm-wake-grant.sh),
# report surface (bin/fm-branch-report.sh), outcome store
# (bin/fm-branch-outcome.sh) and drain (bin/fm-wake-drain.sh) in a throwaway
# home with fabricated alerts for tasks alpha and beta. The grant owner is this
# test's own shell, as the supervision host would be.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
OUTCOMES="$ROOT/bin/fm-branch-outcome.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-report-before-ack)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Write the host's turn record for <generation>'s live grant, token included.
write_turn() {  # <dir> <generation> <tasks> <unscoped> <rows>
  local token
  token=$(FM_STATE_OVERRIDE="$1/state" "$GRANT" token "$2") || token=
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=%s\nwake=fixture wake\nposture=attended\ngeneration=%s\ngrant=%s\n' \
    "$2.1" "$5" "$3" "$4" "$2" "$token" > "$1/state/.supervision-host-turn"
}

# Publish a grant owned by this shell and write the host's turn record for it.
grant_turn() {  # <dir> <generation> <tasks> <unscoped> <publish-row-args...>
  local dir=$1 generation=$2 tasks=$3 unscoped=$4 rows
  shift 4
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" "$generation" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish "$generation" "$@" || fail "fixture: grant publication failed"
  rows=$(printf '%s\n' "$@" | sed -n 's/=.*//; /^[0-9]/p' | tr '\n' ' ' | sed 's/ $//')
  write_turn "$dir" "$generation" "$tasks" "$unscoped" "$rows"
}

# The grant the host's turn record names, which the host also exports to the
# engine as FM_BRANCH_REPORT_GRANT.
turn_grant() {  # <dir>
  sed -n 's/^grant=//p' "$1/state/.supervision-host-turn" 2>/dev/null | head -n 1
}

report() {  # <dir> <generation> <report-args...>
  local dir=$1 generation=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN="$generation.1" \
    FM_BRANCH_REPORT_GRANT="$(turn_grant "$dir")" "$REPORT" "$@"
}

# The report id a report surface printed.
id_of() {  # <report-output>
  printf '%s\n' "$1" | sed -n 's/.*add --report \([0-9a-f]\{32\}\) to the WAKE_ACK_REQUIRED.*/\1/p' | head -1
}

# Report and print the report id; fails the case when the report fails.
report_id() {  # <dir> <generation> <report-args...>
  local out id
  out=$(report "$@" 2>&1) || fail "the report failed: $out"
  id=$(id_of "$out")
  [ -n "$id" ] || fail "the report printed no report id: $out"
  printf '%s\n' "$id"
}

# Run the branch drain; ACK_ARGS is its printed acknowledgement.
branch_drain() {  # <dir>
  FM_STATE_OVERRIDE="$1/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$1/branch.out" 2> "$1/branch.err" \
    || fail "branch drain failed: $(cat "$1/branch.err")"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1/branch.err")
  [ -n "$ACK_ARGS" ] || fail "branch drain printed no acknowledgement: $(cat "$1/branch.err")"
}

# Run ACK_ARGS plus --report for each id given; prints the ack's stderr and
# returns its exit status.
branch_ack() {  # <dir> [<report-id>...]
  local dir=$1 rc=0 id extra=
  shift
  for id in "$@"; do extra="$extra --report $id"; done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS $extra 2> "$dir/ack.err" || rc=$?
  cat "$dir/ack.err"
  return "$rc"
}

branch_drain_and_ack() {  # <dir> [<report-id>...]
  branch_drain "$1"
  branch_ack "$@"
}

queued_seqs() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

index_lines() {  # <dir> <kind>
  if [ -f "$1/state/.wake-report-index" ]; then
    awk -F '\t' -v k="$2" '$1 == "fm-wake-report-v1" && $2 == k' "$1/state/.wake-report-index"
  fi
}

row_sum() {  # <dir> <seq>
  printf '%s' "$(awk -F '\t' -v s="$2" '$2 == s' "$1/state/.wake-queue")" | cksum | awk '{ print $1 "-" $2 }'
}

test_acknowledgement_without_a_saved_report_keeps_the_alert() {
  local dir out rc=0 id sum
  dir=$(make_case no-report)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha

  out=$(branch_drain_and_ack "$dir") || rc=$?
  expect_code 1 "$rc" "a direct acknowledgement that names no saved report must refuse"
  assert_contains "$out" "names no saved report" "the refusal must say the acknowledgement names no report"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement with no saved report cleared the alert"
  [ "$(cat "$dir/state/.branch-eligible-rows")" = 1 ] || fail "the unreported alert left the branch's grant"

  sum=$(row_sum "$dir" 1)
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha is healthy")
  # Before the acknowledgement: the verdict is in the durable store carrying
  # its report id, and the index holds that id's reservation of the exact
  # whole row, its save and its cover.
  [ "$(jq -c '[.seq, .task, .verdict, .summary, .wake]' "$dir/state/branch-outcomes.jsonl")" \
    = "[1,\"alpha\",\"routine\",\"alpha is healthy\",\"fixture wake [report=$id]\"]" ] \
    || fail "the saved verdict is not in the store as reported: $(cat "$dir/state/branch-outcomes.jsonl")"
  [ "$(index_lines "$dir" reserve | cut -f3,5,6,9)" = "$id	alpha	branch	1:$sum:alpha" ] \
    || fail "the reservation does not name the report, task, actor and whole row: $(cat "$dir/state/.wake-report-index")"
  [ "$(index_lines "$dir" saved | cut -f3,4)" = "$id	1" ] || fail "the save was not recorded by id"
  [ "$(index_lines "$dir" cover | cut -f3-5)" = "$id	1	1:$sum" ] || fail "the cover was not recorded by id and whole row"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the report itself must not clear the alert"
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "the acknowledgement naming the saved report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued"
  pass "a branch acknowledgement naming no saved report keeps its alert queued and granted, and clears it once it names the report"
}

# The brief's checkable failure: an acknowledgement with no known report id
# consumes no row.
test_an_unknown_report_id_consumes_nothing() {
  local dir out rc=0 id
  dir=$(make_case unknown-id)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  branch_drain "$dir"
  out=$(branch_ack "$dir" 0123456789abcdef0123456789abcdef) || rc=$?
  expect_code 1 "$rc" "an acknowledgement naming an id the index does not hold must refuse"
  assert_contains "$out" "not a report this home holds" "the refusal must say the id is unknown"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an unknown report id consumed the alert"
  rc=0
  out=$(branch_ack "$dir" "$id" 0123456789abcdef0123456789abcdef) || rc=$?
  expect_code 1 "$rc" "one unknown id among known ones must still refuse the whole acknowledgement"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement with an unknown id beside a known one consumed the alert"
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "the acknowledgement naming only the real report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued"
  pass "an acknowledgement naming a report id the index does not hold consumes nothing"
}

test_one_report_clears_only_the_alerts_it_names() {
  local dir out rc=0 id
  dir=$(make_case two-alerts)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha 2=alpha

  out=$(report "$dir" g1 --task alpha --verdict routine --summary "which one" 2>&1) || rc=$?
  expect_code 3 "$rc" "a report over two alerts that names neither must be refused"
  assert_contains "$out" "name the alert(s) this report answers" "the refusal must ask for the rows"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"
  [ -z "$(index_lines "$dir" reserve)" ] || fail "a refused report was reserved"

  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "the signal is handled" --rows 1)
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 3 "$rc" "an acknowledgement must keep the alert the report did not name"
  assert_contains "$out" "row(s) 2 have no saved report" "the acknowledgement must name the unreported alert"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "one report cleared another alert: queue holds $(queued_seqs "$dir")"

  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  append_wake "$dir/state" stale fm-beta "stale: fm-beta (idle)" || fail "append failed"
  grant_turn "$dir" g2 beta 0 3=beta 4=beta
  id=$(report_id "$dir" g2 --task beta --verdict routine --summary "both beta alerts handled" --rows 3,4)
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "a report that names both alerts must let both clear: $out"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the two named alerts were not both cleared: $(queued_seqs "$dir")"
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  [ "$(queued_seqs "$dir")" = 2 ] || fail "a repeated acknowledgement consumed something more"
  pass "one saved report clears only the alerts it names, and clears both, once, when it names both"
}

# Alerts the drain groups together are one presented alert: a report naming
# that alert records each granted row of the group by its own whole content,
# so it covers both explicitly. An alert of the same kind the drain shows on
# its own line, and a later alert the drain groups with the reported one but
# the grant never held, are not named and stay pending.
test_grouped_alerts_clear_only_the_granted_rows_the_report_names() {
  local dir out rc=0 id sum1 sum2 recovery
  dir=$(make_case grouped-alerts)
  append_wake "$dir/state" signal alpha.status "signal: alpha first" || fail "append failed"
  append_wake "$dir/state" signal alpha.status "signal: alpha second" || fail "append failed"
  append_wake "$dir/state" signal alpha-qa.status "signal: alpha qa" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha 2=alpha 3=alpha
  branch_drain "$dir"
  [ "$(grep -c $'\tsignal\talpha.status\t' "$dir/branch.out")" = 1 ] \
    || fail "fixture: the drain must group rows 1 and 2 into one presented alert: $(cat "$dir/branch.out")"
  grep -q $'\tsignal\talpha-qa.status\t' "$dir/branch.out" || fail "fixture: the drain must present row 3 on its own line"
  sum1=$(row_sum "$dir" 1)
  sum2=$(row_sum "$dir" 2)
  # A later alert the drain groups with rows 1 and 2, arriving after the grant.
  append_wake "$dir/state" signal alpha.status "signal: alpha third" || fail "append failed"
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "the status signals are handled" --rows 2)
  [ "$(index_lines "$dir" reserve | cut -f9)" = "1:$sum1:alpha,2:$sum2:alpha" ] \
    || fail "the report must reserve exactly the two grouped granted rows by their whole content: $(cat "$dir/state/.wake-report-index")"
  [ "$(queued_seqs "$dir")" = "1 2 3 4" ] || fail "the report itself cleared an alert: $(queued_seqs "$dir")"
  recovery=$(recovery_marker_generation "$dir/state/.watcher-down")
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --grant "$(fm_test_ack_grant "$dir/branch.err")" \
    --report "$id" --ack-through 4 --recovery-generation "$recovery" 2>&1) || rc=$?
  expect_code 3 "$rc" "the acknowledgement must keep the same-kind alert the report did not name: $out"
  assert_contains "$out" "row(s) 3 have no saved report" "the acknowledgement must name the unreported alert"
  [ "$(queued_seqs "$dir")" = "3 4" ] \
    || fail "the report must clear exactly its two grouped rows and leave the unnamed alerts: $(queued_seqs "$dir")"
  [ "$(store_rows "$dir")" = 1 ] || fail "one report must save one outcome"
  pass "a report on alerts the drain groups covers each granted row of the group by name; a same-kind alert it did not name and a later grouped alert stay pending"
}

test_a_failed_report_leaves_its_alert_pending() {
  local dir out rc=0 id
  dir=$(make_case report-fails)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  mkdir "$dir/state/branch-outcomes.jsonl"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "cannot be stored" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report the store cannot save must fail"
  [ -z "$(index_lines "$dir" saved)$(index_lines "$dir" cover)" ] || fail "a failed report was recorded as saved or covering"
  id=$(index_lines "$dir" reserve | cut -f3)
  [ -n "$id" ] || fail "fixture: the failed report left no reservation"
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  # The store cannot be read at all, so the shared check binds nothing and
  # the acknowledgement refuses as a whole.
  expect_code 1 "$rc" "the acknowledgement naming a failed report must refuse"
  assert_contains "$out" "could not be read to confirm the named reports" "the refusal must say the store could not be read"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a failed report let its alert clear"
  # Changed fact: the store is readable again but holds no outcome for the
  # report, so the acknowledgement names the alert as unreported.
  rmdir "$dir/state/branch-outcomes.jsonl"
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 3 "$rc" "the acknowledgement naming an unsaved report must name the alert"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an unsaved report let its alert clear"
  pass "a report the store cannot save leaves its alert pending, even when the acknowledgement names it"
}

# A copy of bin/ whose outcome store runs FM_TEST_BEFORE_APPEND before, and
# FM_TEST_AFTER_APPEND after, the real append (each a shell snippet, its
# output kept off stdout), so a case can end the grant or break the index
# exactly while a report is between its checks.
hook_bin() {
  local bin="$TMP_ROOT/hook-bin"
  if [ ! -d "$bin" ]; then
    cp -R "$ROOT/bin" "$bin" || fail "fixture: could not copy bin/"
    mv "$bin/fm-branch-outcome.sh" "$bin/fm-branch-outcome.real.sh"
    cat > "$bin/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
hook=
[ "${1:-}" != append ] || hook=1
[ -z "$hook" ] || [ -z "${FM_TEST_BEFORE_APPEND:-}" ] || eval "$FM_TEST_BEFORE_APPEND" >&2
"${BASH_SOURCE[0]%/*}/fm-branch-outcome.real.sh" "$@"
rc=$?
[ -z "$hook" ] || [ -z "${FM_TEST_AFTER_APPEND:-}" ] || eval "$FM_TEST_AFTER_APPEND" >&2
exit "$rc"
SH
    chmod +x "$bin/fm-branch-outcome.sh"
    mv "$bin/fm-wake-grant.sh" "$bin/fm-wake-grant.real.sh"
    cat > "$bin/fm-wake-grant.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != save ] || [ -z "${FM_TEST_BEFORE_SAVE:-}" ] || eval "$FM_TEST_BEFORE_SAVE" >&2
exec "${BASH_SOURCE[0]%/*}/fm-wake-grant.real.sh" "$@"
SH
    chmod +x "$bin/fm-wake-grant.sh"
  fi
  printf '%s\n' "$bin"
}

# The grant ends after the report reserved its alert and before its save:
# save takes the grant lock for its live check, its store append and its saved
# line together, so a grant cannot end inside the save, and this is the one
# window left. The save is refused, nothing is stored, and the alert stays
# queued through every acknowledgement, including one under the next grant
# that names the report.
test_a_grant_ending_during_the_save_leaves_the_alert_pending() {
  local dir out rc=0 bin id
  dir=$(make_case grant-ends-mid-save)
  bin=$(hook_bin)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  branch_drain "$dir"
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$(turn_grant "$dir")" \
    FM_TEST_BEFORE_SAVE="FM_STATE_OVERRIDE='$dir/state' '$ROOT/bin/fm-wake-grant.sh' release g1" \
    "$bin/fm-branch-report.sh" --task alpha --verdict routine --summary "saved as the grant ended" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report whose grant ended before its save must fail: $out"
  assert_contains "$out" "nothing recorded" "the failure must say nothing was recorded"
  [ ! -e "$dir/state/.branch-eligible-rows" ] || fail "fixture: the grant did not end before the save"
  [ "$(store_rows "$dir")" = 0 ] || fail "a save under an ended grant reached the store"
  [ -z "$(index_lines "$dir" saved)$(index_lines "$dir" cover)" ] || fail "a save under an ended grant was bound: $(cat "$dir/state/.wake-report-index")"
  [ -n "$(index_lines "$dir" retired)" ] || fail "the ended grant did not retire the open reservation: $(cat "$dir/state/.wake-report-index")"
  id=$(index_lines "$dir" reserve | cut -f3)
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "the acknowledgement under the ended grant succeeded: $out"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert cleared after its grant ended before the save"
  grant_turn "$dir" g2 alpha 0 1=alpha
  branch_drain "$dir"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "a report with nothing saved must not read as answering the alert"
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "the reserved, unsaved report must show as uncertain"
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "the next grant's acknowledgement naming the unsaved report succeeded: $out"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the next grant's acknowledgement cleared the alert by the unsaved report"
  pass "a grant ending before the save keeps nothing, binds nothing, and leaves the alert pending"
}

# The report fails after its verdict is written: the outcome is in the store,
# but its saved line cannot be recorded. The report says so and not to report
# again; the alert stays queued, the acknowledgement naming the report
# consumes nothing, and the drain shows it as an uncertain report. Once the
# index can be written again, the next reader finishes the save by its id and
# the same acknowledgement clears the alert once.
test_a_report_failing_after_its_verdict_is_written_leaves_the_alert_pending() {
  local dir out rc=0 bin id
  dir=$(make_case fails-after-verdict)
  bin=$(hook_bin)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  branch_drain "$dir"
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$(turn_grant "$dir")" \
    FM_TEST_AFTER_APPEND="chmod 0400 '$dir/state/.wake-report-index'" \
    "$bin/fm-branch-report.sh" --task alpha --verdict routine --summary "verdict written, save unrecorded" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report whose save cannot be recorded must fail: $out"
  assert_contains "$out" "do not report it again" "the failure must say not to report again"
  assert_not_contains "$out" "nothing recorded" "the failure must not claim nothing was recorded"
  [ "$(store_rows "$dir")" = 1 ] || fail "the verdict must be in the store"
  [ -z "$(index_lines "$dir" saved)$(index_lines "$dir" cover)" ] || fail "fixture: the save was recorded"
  id=$(index_lines "$dir" reserve | cut -f3)
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "the acknowledgement naming an unrecorded save succeeded: $out"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert cleared although its save was never recorded"
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "the drain must show the unrecorded report as uncertain"
  chmod 0600 "$dir/state/.wake-report-index"
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "once the index is writable, the acknowledgement naming the report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the finished report's alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "finishing the report saved a second outcome"
  pass "a report failing after its verdict is written leaves the alert pending until its save is recorded by id"
}

# The verdict is saved, but the report still returns an error because the
# host receipt cannot be written. The next reader binds the saved report to
# its alert by id; the alert stays queued until an acknowledgement names the
# report. The drain shows it as answered and its printed acknowledgement names
# the report, which clears the alert once with no second outcome; the same
# acknowledgement without the report id consumes nothing.
test_a_report_failing_after_its_verdict_and_binding_are_saved_leaves_the_alert_pending() {
  local dir out rc=0 id sum bare
  dir=$(make_case fails-after-binding)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  sum=$(row_sum "$dir" 1)
  mkdir "$dir/state/.supervision-host-receipts"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "saved, receipt lost" 2>&1) || rc=$?
  expect_code 1 "$rc" "a report whose host receipt cannot be written must fail: $out"
  assert_contains "$out" "host receipt could not be written" "the failure must name the receipt"
  id=$(index_lines "$dir" reserve | cut -f3)
  [ -n "$id" ] || fail "fixture: the report left no reservation"
  [ "$(jq -c '[.task, .verdict, .summary, .wake]' "$dir/state/branch-outcomes.jsonl")" \
    = "[\"alpha\",\"routine\",\"saved, receipt lost\",\"fixture wake [report=$id]\"]" ] \
    || fail "the verdict must be in the store as reported: $(cat "$dir/state/branch-outcomes.jsonl")"
  [ "$(index_lines "$dir" saved | cut -f3)" = "$id" ] || fail "fixture: the save was not recorded"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a failed report cleared its alert"
  branch_drain "$dir"
  [ "$(index_lines "$dir" cover | cut -f3,5)" = "$id	1:$sum" ] \
    || fail "the next reader must bind the saved report to its alert: $(cat "$dir/state/.wake-report-index")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the drain cleared the alert of a failed report"
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "the drain must show the saved, bound report"
  assert_contains "$ACK_ARGS" "--report $id" "the drain's printed acknowledgement must name the saved report"
  bare=$(printf '%s\n' "$ACK_ARGS" | sed 's/ --report [0-9a-f]\{32\}//g')
  rc=0
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $bare 2>/dev/null || rc=$?
  expect_code 1 "$rc" "the acknowledgement without the report id must refuse"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement naming no report cleared the alert"
  rc=0
  out=$(branch_ack "$dir") || rc=$?
  expect_code 0 "$rc" "the printed acknowledgement naming the saved report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the saved report's alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "finishing the report saved a second outcome"
  pass "a report failing after its verdict and binding are saved leaves the alert pending until the acknowledgement names it"
}

test_a_stale_grant_binds_nothing() {
  local dir out rc=0 token_a reserved id
  dir=$(make_case stale-grant)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  token_a=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1) || fail "fixture: no token"
  branch_drain "$dir"
  # A report reserved under the live grant, then a new owner takes supervision.
  reserved=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token_a" --task alpha --actor branch --launch g1.1) \
    || fail "fixture: reserve failed"
  id=${reserved%% *}
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  # The old turn's report surface still names grant A.
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "from the old turn" 2>&1) || rc=$?
  expect_code 3 "$rc" "a report under a stale grant must be refused"
  assert_contains "$out" "no longer current" "the stale-grant refusal must say why"
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "late" 2>&1) || rc=$?
  expect_code 1 "$rc" "a save under a reservation whose grant ended must be refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "a report under a stale grant was saved"
  [ -z "$(index_lines "$dir" cover)" ] || fail "a stale grant covered an alert"
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  expect_code 1 "$rc" "the old turn's acknowledgement under a stale grant must be refused"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a stale grant let its alert clear"
  pass "a stale grant refuses the report, the save and the acknowledgement, and its alert stays pending"
}

test_an_alert_arriving_after_the_grant_survives() {
  local dir rc=0 id
  dir=$(make_case late-alert)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  branch_drain "$dir"
  append_wake "$dir/state" signal alpha.status "signal: alpha again" || fail "append failed"
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "handled the first")
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --grant "$(fm_test_ack_grant "$dir/branch.err")" \
    --report "$id" --ack-through 2 --recovery-generation "$(recovery_marker_generation "$dir/state/.watcher-down")" 2>/dev/null || rc=$?
  expect_code 0 "$rc" "the acknowledgement of the reported alert must succeed"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "an alert that arrived after the grant was cleared: $(queued_seqs "$dir")"
  pass "an alert arriving after the grant survives the branch acknowledgement"
}

test_a_report_binds_only_its_own_task_and_grant() {
  local dir out rc=0 id
  dir=$(make_case own-task)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  # An outcome saved before the wake, for the right task, carries no report id.
  FM_STATE_OVERRIDE="$dir/state" "$OUTCOMES" append --task alpha --verdict routine --summary "alpha handled" >/dev/null \
    || fail "fixture: outcome append failed"
  grant_turn "$dir" g1 "alpha beta" 0 1=alpha 2=beta
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "beta's alert" --rows 2 2>&1) || rc=$?
  expect_code 3 "$rc" "a report naming another task's alert must be refused"
  assert_contains "$out" "row 2 belongs to beta, not alpha" "the refusal must name the alert's task"
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  [ "$(index_lines "$dir" cover | cut -f4,5 | cut -d: -f1)" = "2	1" ] \
    || fail "alpha's report must cover exactly row 1 with its own outcome 2: $(cat "$dir/state/.wake-report-index")"
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 3 "$rc" "beta's unreported alert must keep the acknowledgement from finishing"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the acknowledgement cleared another task's alert"
  pass "a report covers only alerts of its own task, and an untagged earlier outcome answers nothing"
}

test_main_drain_and_acknowledgement_keep_their_meaning() {
  local dir rc=0 id seq gen
  dir=$(make_case main-unchanged)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  # The branch stops before acknowledging; its grant is released, and main
  # takes every row with no report of its own, exactly as before.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  grep -q $'\tsignal\talpha.status\t' "$dir/main.out" || fail "main did not present the released alert"
  grep -q $'\tcheck\tmerge.check.sh\t' "$dir/main.out" || fail "main did not present its own alert"
  ! grep -q -- '--grant\|--report' "$dir/main.err" || fail "main's acknowledgement line changed: $(cat "$dir/main.err")"
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$dir/main.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --report "$id" --ack-through "$seq" --recovery-generation "$gen" 2>/dev/null || rc=$?
  expect_code 2 "$rc" "main's acknowledgement must refuse --report as a usage error"
  [ "$(queued_seqs "$dir")" = "1 2" ] || fail "main's refused acknowledgement consumed rows"
  rc=0
  ack_drain_err "$dir/state" "$dir/main.err" 2>/dev/null || rc=$?
  expect_code 0 "$rc" "main's acknowledgement must not need a saved report"
  [ -z "$(queued_seqs "$dir")" ] || fail "main's acknowledgement left alerts queued"
  pass "main's drain and acknowledgement keep their meaning, and main refuses --report"
}

test_cleanup_keeps_a_granted_alert_until_it_is_reported() {
  local dir out rc=0 id
  dir=$(make_case cleanup-before-report)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  # The branch cleans the task up while handling its alert, as the prompt
  # orders (cleanup, then report): bin/fm-teardown.sh prunes the task's rows.
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_queue_prune_task "$2" alpha fm-alpha' \
    prune "$ROOT" "$dir/state" || fail "the cleanup's queue prune failed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "cleanup removed the granted alert or kept the ungranted one: $(queued_seqs "$dir")"
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha cleaned up")
  out=$(branch_drain_and_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "the acknowledgement after cleanup and report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "cleanup then report must save exactly one outcome"
  pass "cleanup during a branch turn keeps the granted alert until its report is saved and acknowledged"
}

test_an_unscoped_grant_still_binds_only_the_reported_task() {
  local dir out rc=0 id_a id_b
  dir=$(make_case unscoped-own-task)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  append_wake "$dir/state" heartbeat heartbeat "heartbeat: fleet review" || fail "append failed"
  grant_turn "$dir" g1 "alpha beta" 1 --unscoped 1=alpha 2=beta 3
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "beta's alert" --rows 2 2>&1) || rc=$?
  expect_code 3 "$rc" "a whole-fleet report naming another task's alert must be refused"
  assert_contains "$out" "row 2 belongs to beta, not alpha" "the refusal must name the alert's task"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"
  id_a=$(report_id "$dir" g1 --task alpha --verdict routine --summary "fleet reviewed" --rows 1,3)
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id_a") || rc=$?
  expect_code 3 "$rc" "beta's alert must stay until beta's own report"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "alpha's report cleared beta's alert: $(queued_seqs "$dir")"
  id_b=$(report_id "$dir" g1 --task beta --verdict routine --summary "beta handled" --rows 2)
  rc=0
  out=$(branch_drain_and_ack "$dir" "$id_a" "$id_b") || rc=$?
  expect_code 0 "$rc" "each alert answered by its own task's report must clear: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "alerts stayed queued: $(queued_seqs "$dir")"
  pass "an unscoped grant lets a report answer its own task's alerts and those naming no task, never another task's"
}

test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row() {
  local dir rc=0 pid id
  dir=$(make_case ack-grant)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  branch_drain "$dir"
  assert_contains "$ACK_ARGS" "--grant g1." "the branch acknowledgement must name its grant"
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")

  # A later grant replaces this one: the old turn's acknowledgement is refused.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  branch_ack "$dir" "$id" >/dev/null || rc=$?
  expect_code 1 "$rc" "an acknowledgement printed under a replaced grant must be refused"
  assert_contains "$(cat "$dir/ack.err")" "no longer current" "the refusal must say the grant changed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "a replaced grant's acknowledgement consumed the alert"
  # The same acknowledgement without its grant cannot adopt the replacement.
  rc=0
  # shellcheck disable=SC2086 # The printed acknowledgement arguments, less the grant.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" ${ACK_ARGS#--grant * } --report "$id" 2> "$dir/ack.err" || rc=$?
  expect_code 1 "$rc" "an acknowledgement naming no grant must be refused"
  assert_contains "$(cat "$dir/ack.err")" "names no wake grant" "the refusal must say the acknowledgement names no grant"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement naming no grant consumed the alert under the replacement grant"

  # The grant is replaced while the acknowledgement has dropped the lock.
  dir=$(make_case ack-grant-gap)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  branch_drain "$dir"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_WAKE_DRAIN_TEST_DELAY_IN_ACK=2 FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS --report "$id" \
    2> "$dir/ack.err" &
  pid=$!
  sleep 1
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "fixture: re-activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g2 1=alpha || fail "fixture: re-publication failed"
  rc=0
  wait "$pid" || rc=$?
  expect_code 1 "$rc" "a grant replaced during the acknowledgement must stop it"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the acknowledgement consumed a row under a replaced grant"

  # The covered alert leaves and a different alert takes its sequence while
  # the acknowledgement has dropped the lock: the new alert stays.
  dir=$(make_case ack-row-reused)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  branch_drain "$dir"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_WAKE_DRAIN_TEST_DELAY_IN_ACK=2 FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS --report "$id" \
    2> "$dir/ack.err" &
  pid=$!
  sleep 1
  awk -F '\t' -v OFS='\t' '$2 == 1 { $5 = "signal: alpha (a different alert)" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" || fail "fixture: replacing the row failed"
  mv "$dir/queue.new" "$dir/state/.wake-queue" || fail "fixture: replacing the row failed"
  rc=0
  wait "$pid" || rc=$?
  grep -q 'a different alert' "$dir/state/.wake-queue" \
    || fail "the acknowledgement consumed a different alert that took the covered alert's sequence (exit $rc)"
  pass "a branch acknowledgement consumes nothing under another grant, and only the whole rows its reports cover"
}

# A grant republished under the same generation with the same sequence and
# task is still another publication: an acknowledgement printed under the
# first consumes nothing under the second; the second's own acknowledgement,
# naming the report made under it, consumes it once.
test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant() {
  local dir rc=0 ack_a ack_b token_a token_b token_again id_a id_b
  dir=$(make_case ack-republished)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  branch_drain "$dir"
  ack_a=$ACK_ARGS
  token_a=$(printf '%s\n' "$ack_a" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ -n "$token_a" ] || fail "grant A's acknowledgement names no grant: $ack_a"

  # An identical live republish (no release between) is the same publication.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "fixture: identical republish failed"
  branch_drain "$dir"
  token_again=$(printf '%s\n' "$ACK_ARGS" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ "$token_again" = "$token_a" ] || fail "an identical live republish changed the grant token ($token_a -> $token_again)"
  id_a=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled under A")

  # Grant B: released, a different alpha alert reuses sequence 1, published again.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  awk -F '\t' -v OFS='\t' '$2 == 1 { $5 = "signal: alpha (a different alert)" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" || fail "fixture: replacing the row failed"
  mv "$dir/queue.new" "$dir/state/.wake-queue" || fail "fixture: replacing the row failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "fixture: grant B publication failed"
  write_turn "$dir" g1 alpha 0 1
  [ -z "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1)" ] || fail "report A covers grant B's different alert"

  ACK_ARGS=$ack_a
  branch_ack "$dir" "$id_a" >/dev/null || rc=$?
  expect_code 1 "$rc" "grant A's acknowledgement must be refused under grant B"
  assert_contains "$(cat "$dir/ack.err")" "no longer current" "the refusal must say the grant changed"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "grant A's acknowledgement consumed grant B's row"

  branch_drain "$dir"
  ack_b=$ACK_ARGS
  token_b=$(printf '%s\n' "$ack_b" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ -n "$token_b" ] && [ "$token_b" != "$token_a" ] || fail "grants A and B carry the same token ($token_a)"
  # Report A's alert left the queue when the different alert took its
  # sequence, and its grant ended, so report A is no longer held at all.
  rc=0
  branch_ack "$dir" "$id_a" >/dev/null || rc=$?
  [ "$rc" -ne 0 ] || fail "grant B's acknowledgement naming only report A must keep B's different alert"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "report A cleared grant B's different alert"
  id_b=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled under B")
  [ -n "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1)" ] || fail "grant B's row is not covered by its own report"
  rc=0
  branch_ack "$dir" "$id_b" >/dev/null || rc=$?
  expect_code 0 "$rc" "grant B's own acknowledgement must succeed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "grant B's acknowledgement left its covered row queued"
  rc=0
  branch_ack "$dir" "$id_b" >/dev/null || rc=$?
  [ -z "$(queued_seqs "$dir")" ] || fail "a repeated acknowledgement changed the queue"
  [ "$(store_rows "$dir")" = 2 ] || fail "expected exactly two saved outcomes, found $(store_rows "$dir")"
  pass "an acknowledgement printed under one publication consumes nothing under a republished grant"
}

# The live grant token, as the branch drain's printed acknowledgement names it.
live_token() {  # <dir> <generation>
  local token
  branch_drain "$1"
  token=$(printf '%s\n' "$ACK_ARGS" | sed -n 's/.*--grant \([^ ]*\).*/\1/p')
  [ -n "$token" ] || return 1
  printf '%s\n' "$token"
}

# A republish keeps the grant token only when it is byte-identical: the same
# rows, scope and task for every row. Over the same live rows, another task
# mapping or scope writes a new record with a new token and exits 0, so the
# command never reports success while keeping the old mapping, scope or token
# (the fix check's third finding); an open reservation under the replaced
# token is superseded, and its later save covers nothing.
test_a_republish_with_another_mapping_or_scope_gets_a_new_token() {
  local dir rc=0 out token_alpha token_beta token_unscoped token_again id_beta id_alpha sum
  dir=$(make_case republish-mapping)
  append_wake "$dir/state" signal shared.status "signal: shared" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  token_alpha=$(live_token "$dir" g1) || fail "fixture: no token for the alpha grant"

  # The same rows mapped to another task.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || rc=$?
  expect_code 0 "$rc" "a republish with another task mapping must succeed"
  token_beta=$(live_token "$dir" g1) || fail "no token after the remapped republish"
  [ "$token_beta" != "$token_alpha" ] || fail "a republish with another task mapping kept the old token ($token_alpha)"
  [ "$(sed 1d "$dir/state/.branch-eligible-row-tasks" | cut -f1,2)" = "1	beta" ] \
    || fail "the republished record must map row 1 to beta, not keep alpha: $(cat "$dir/state/.branch-eligible-row-tasks")"
  write_turn "$dir" g1 beta 0 1
  rc=0
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a report for alpha bound row 1 after it was remapped to beta: $out"
  [ "$(store_rows "$dir")" = 0 ] || fail "the refused alpha report saved an outcome"
  id_beta=$(report_id "$dir" g1 --task beta --verdict routine --summary "beta handled" --rows 1)
  sum=$(row_sum "$dir" 1)
  [ "$(index_lines "$dir" cover | cut -f3,5)" = "$id_beta	1:$sum" ] \
    || fail "the beta report did not cover row 1: $(cat "$dir/state/.wake-report-index")"

  # The same rows and tasks, now unscoped.
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 --unscoped 1=beta || rc=$?
  expect_code 0 "$rc" "a republish with another scope must succeed"
  token_unscoped=$(live_token "$dir" g1) || fail "no token after the unscoped republish"
  [ "$token_unscoped" != "$token_beta" ] || fail "a republish with another scope kept the old token ($token_beta)"
  [ "$(head -1 "$dir/state/.branch-eligible-row-tasks" | cut -f2)" = 0 ] || fail "the republished record is not unscoped"

  # An identical republish is the same publication.
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 --unscoped 1=beta || rc=$?
  expect_code 0 "$rc" "an identical republish must succeed"
  token_again=$(live_token "$dir" g1) || fail "no token after the identical republish"
  [ "$token_again" = "$token_unscoped" ] || fail "an identical republish changed the token ($token_unscoped -> $token_again)"

  # A grant over other rows is refused and changes nothing.
  append_wake "$dir/state" signal other.status "signal: other" || fail "append failed"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 2=beta 2>/dev/null || rc=$?
  expect_code 1 "$rc" "a publish over a live grant of other rows must be refused"
  [ "$(live_token "$dir" g1)" = "$token_unscoped" ] || fail "a refused publish changed the token"
  [ "$(cat "$dir/state/.branch-eligible-rows")" = 1 ] || fail "a refused publish changed the granted rows"

  # An open reservation under a replaced token is superseded; its save covers nothing.
  dir=$(make_case republish-superseded)
  append_wake "$dir/state" signal shared.status "signal: shared" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  token_alpha=$(live_token "$dir" g1) || fail "fixture: no token for the alpha grant"
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$GRANT" reserve --grant "$token_alpha" \
    --task alpha --actor branch --launch g1.1 1) || fail "the reservation under the alpha grant failed"
  id_alpha=${out%% *}
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "the remapped republish failed"
  token_beta=$(live_token "$dir" g1) || fail "no token after the remapped republish"
  [ "$(index_lines "$dir" superseded | cut -f3,4)" = "$id_alpha	$token_beta" ] \
    || fail "the open reservation was not superseded by the new token: $(cat "$dir/state/.wake-report-index")"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$GRANT" save "$id_alpha" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "alpha handled late" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a save under a superseded reservation must not succeed"
  [ -z "$(index_lines "$dir" saved)" ] && [ -z "$(index_lines "$dir" cover)" ] \
    || fail "a save under a superseded reservation was bound: $(cat "$dir/state/.wake-report-index")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert left the queue"
  pass "a republish keeps its token only when byte-identical; another mapping or scope gets a new token, and supersedes open reservations"
}

# Save and cover are bound to the actor and launch that reserved the report.
test_a_report_cannot_save_or_cover_under_another_actor_or_launch() {
  local dir rc=0 token reserved id
  dir=$(make_case actor-launch)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1) || fail "fixture: no token"
  reserved=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1) \
    || fail "fixture: reserve failed"
  id=${reserved%% *}
  [ "$reserved" = "$id 1" ] || fail "reserve must print the id and the row it reserved: $reserved"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor main --launch g1.1 -- \
    --task alpha --verdict routine --summary "x" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a save by another actor must be refused"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.2 -- \
    --task alpha --verdict routine --summary "x" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a save by another launch must be refused"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task beta --verdict routine --summary "x" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a save for another task must be refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused save stored an outcome"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "alpha handled" >/dev/null || fail "the reserving actor's save failed"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "again" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a second save under one report id must be refused"
  local index_before
  index_before=$(cat "$dir/state/.wake-report-index")
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor main --launch g1.1 >/dev/null 2>&1 || rc=$?
  expect_code 4 "$rc" "a cover by another actor must be refused"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch other >/dev/null 2>&1 || rc=$?
  expect_code 4 "$rc" "a cover by another launch must be refused"
  [ "$(cat "$dir/state/.wake-report-index")" = "$index_before" ] || fail "a refused cover was recorded"
  [ "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch g1.1)" = 1 ] \
    || fail "the reserving actor's cover did not cover row 1"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected one saved outcome"
  pass "a report saves and covers only as the actor and launch that reserved it, for its own task, once"
}

# No wake text may carry a report tag, so no caller can forge another report's.
test_a_forged_report_tag_is_refused() {
  local dir rc=0 id out
  dir=$(make_case forged-tag)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" "$OUTCOMES" append --task alpha --verdict routine --summary "forged" \
    --wake "x [report=0123456789abcdef0123456789abcdef]" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an outcome whose wake text holds a report tag must be refused"
  rc=0
  report "$dir" g1 --task alpha --verdict routine --summary "forged" --wake "[report=0123456789abcdef0123456789abcdef]" \
    >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a report whose wake text holds a report tag must not be saved"
  [ "$(store_rows "$dir")" = 0 ] || fail "a forged tag reached the store"
  # A defaulted wake reason quoting such text is defused, not refused.
  sed -i.bak 's/^wake=.*/wake=signal: alpha said [report=0123456789abcdef0123456789abcdef]/' "$dir/state/.supervision-host-turn"
  out=$(report "$dir" g1 --task alpha --verdict routine --summary "alpha handled" 2>&1) || fail "a report with a quoted tag in its wake reason failed: $out"
  id=$(id_of "$out")
  if [ "$(grep -c '\[report=' "$dir/state/branch-outcomes.jsonl")" != 1 ] || ! grep -q "\[report=$id\]\"" "$dir/state/branch-outcomes.jsonl"; then
    fail "the stored row must carry only its own report tag: $(cat "$dir/state/branch-outcomes.jsonl")"
  fi
  pass "no outcome can carry a forged report tag"
}

# The existing guards still refuse: a report from a shell that is not the
# branch, or from a turn that is over; an acknowledgement with the wrong
# recovery generation; a grant over rows main already claimed; and a branch
# action on a task main holds the lease for (nothing is recorded or cleared).
test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse() {
  local dir out rc=0 sequence id
  dir=$(make_case existing-checks)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=main FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$(turn_grant "$dir")" \
    "$REPORT" --task alpha --verdict routine --summary "from main" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a report from an actor that is not the branch must be refused"
  rc=0
  report "$dir" g0 --task alpha --verdict routine --summary "from an old turn" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a report from a turn that is over must be refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "a refused report was saved"

  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  branch_drain "$dir"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$dir/branch.err")
  # Recovery: consuming a reported row is bound to its sequence, and retiring
  # the recovery episode to its generation, so a wrong generation consumes
  # the reported alert but leaves the episode pending.
  cp "$dir/state/.watcher-down" "$dir/marker.before" || fail "fixture: no recovery episode"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --grant "$(fm_test_ack_grant "$dir/branch.err")" \
    --report "$id" --ack-through "$sequence" --recovery-generation not-the-generation > /dev/null 2> "$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "the reported alert's acknowledgement must succeed"
  assert_contains "$(cat "$dir/ack.err")" "a newer recovery episode is pending" "a wrong generation must not retire the episode"
  cmp -s "$dir/marker.before" "$dir/state/.watcher-down" || fail "a wrong recovery generation retired the recovery episode"
  append_wake "$dir/state" signal alpha.status "signal: alpha again" || fail "append failed"
  grant_turn "$dir" g2 alpha 0 2=alpha

  # Lease: main holds alpha's lease, so the branch's action on alpha is refused.
  printf '%s\n' "$$" > "$dir/state/.lock"
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ \
    "$ROOT/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || fail "fixture: main's lease claim failed"
  rc=0
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ \
    bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)"' guard "$ROOT" 2>&1) || rc=$?
  expect_code 6 "$rc" "a branch action on a task main holds must be refused: $out"
  [ -z "$(index_lines "$dir" acted)" ] || fail "a refused action was recorded against the alert"
  # The report-and-acknowledgement flow keeps that lease check: the branch may
  # still report and acknowledge alpha's alert, which touches neither main's
  # lease nor its refusal, and the alert clears only after its report is saved.
  cp "$dir/state/.lease-alpha" "$dir/lease.before" || fail "fixture: main holds no lease file"
  rc=0
  branch_drain_and_ack "$dir" >/dev/null || rc=$?
  expect_code 1 "$rc" "with main holding the task, an acknowledgement naming no report must still refuse"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the refused acknowledgement cleared the alert main's task holds"
  id=$(report_id "$dir" g2 --task alpha --verdict routine --summary "alpha is main's; left alone")
  rc=0
  out=$(branch_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "the acknowledgement naming the saved report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued: $(queued_seqs "$dir")"
  cmp -s "$dir/lease.before" "$dir/state/.lease-alpha" || fail "the report or acknowledgement changed main's lease"
  rc=0
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ \
    bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)"' guard "$ROOT" 2>&1) || rc=$?
  expect_code 6 "$rc" "after the report and acknowledgement, a branch action on main's task must still be refused: $out"
  # Claim: main already holds a row, so a branch grant over it is refused.
  append_wake "$dir/state" signal beta.status "signal: beta" || fail "append failed"
  printf '3\n' > "$dir/state/.main-eligible-rows"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g3 || fail "fixture: activation failed"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g3 3=beta 2>/dev/null || rc=$?
  expect_code 3 "$rc" "a grant over a row main claimed must be refused"
  rm -f "$dir/state/.main-eligible-rows"

  [ "$(queued_seqs "$dir")" = 3 ] || fail "refused attempts changed the queue: $(queued_seqs "$dir")"
  pass "the existing claim, lease, actor, turn and recovery checks still refuse through the report and acknowledgement, and refused attempts save or clear nothing"
}

# Main's acknowledgement line parts from its captured stderr.
main_ack_parts() {  # <stderr-file>
  MAIN_SEQ=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$1")
  MAIN_GEN=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-]*\)$/\1/p' "$1")
  [ -n "$MAIN_SEQ" ] && [ -n "$MAIN_GEN" ] || fail "main printed no acknowledgement: $(cat "$1")"
}

# Main's acknowledgement is the one exemption from the report rule: main is
# shown every row it owns, including one whose report is uncertain, and its
# acknowledgement consumes what it was shown. The same acknowledgement from
# the branch actor, which names no grant, consumes nothing.
test_main_acknowledgement_consumes_what_it_was_shown() {
  local dir rc=0 token reserved
  dir=$(make_case main-consumes-shown)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  # A report reserves alpha's alert and stops before saving; the grant ends.
  token=$(turn_grant "$dir")
  reserved=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1) \
    || fail "fixture: reserve failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed: $(cat "$dir/main.err")"
  grep -q $'\tsignal\talpha.status\t' "$dir/main.out" || fail "main was not shown the released alert"
  assert_contains "$(cat "$dir/main.out")" "UNCERTAIN REPORT: row 1" "main must be shown the alert's report as uncertain"
  assert_not_contains "$(cat "$dir/main.out")" "REPORTED: row" "main must never read an alert as reported"
  main_ack_parts "$dir/main.err"
  # Changed fact: the same acknowledgement from the branch actor.
  rc=0
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" \
    >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a branch acknowledgement with no grant succeeded"
  [ "$(queued_seqs "$dir")" = "1 2" ] || fail "a branch acknowledgement with no grant consumed rows: $(queued_seqs "$dir")"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" 2>"$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "main's acknowledgement must consume what it was shown: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "main's acknowledgement left shown rows queued: $(queued_seqs "$dir")"
  [ -n "$reserved" ] || fail "fixture: no reservation"
  pass "main's acknowledgement consumes the rows it was shown, an uncertain one included; the branch's with no grant consumes nothing"
}

# Main's acknowledgement never takes a row a live branch grant holds, however
# far its cutoff reaches.
test_main_acknowledgement_never_takes_a_row_a_live_grant_holds() {
  local dir rc=0
  dir=$(make_case main-skips-granted)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed: $(cat "$dir/main.err")"
  ! grep -q $'\tsignal\talpha.status\t' "$dir/main.out" || fail "main was shown a row the live grant holds"
  main_ack_parts "$dir/main.err"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" 2>"$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "main's acknowledgement of its own row must succeed: $(cat "$dir/ack.err")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "main's acknowledgement took the granted row: $(queued_seqs "$dir")"
  [ "$(cat "$dir/state/.branch-eligible-rows")" = 1 ] || fail "the granted row left the live grant"
  # A direct acknowledgement reaching past every row takes no granted row either.
  append_wake "$dir/state" check merge2.check.sh "check: merged again" || fail "append failed"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  main_ack_parts "$dir/main.err"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through 999 --recovery-generation "$MAIN_GEN" 2>"$dir/ack.err" || rc=$?
  expect_code 0 "$rc" "main's wide acknowledgement must succeed: $(cat "$dir/ack.err")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "main's wide acknowledgement took the granted row: $(queued_seqs "$dir")"
  pass "main's acknowledgement never takes a row a live branch grant holds"
}

# An actor that cannot be parsed consumes nothing, as main or as the branch.
# (An unset actor is main, the lease actor's standing default for main's own
# shell.)
test_main_acknowledgement_with_a_missing_or_bad_actor_consumes_nothing() {
  local dir rc actor
  dir=$(make_case main-bad-actor)
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  main_ack_parts "$dir/main.err"
  for actor in bogus ' main' MAIN 'main branch'; do
    rc=0
    FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR="$actor" "$DRAIN" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" \
      >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "an acknowledgement from actor '$actor' must be refused"
    [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement from actor '$actor' consumed the row"
  done
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" 2>/dev/null || rc=$?
  expect_code 0 "$rc" "main's own acknowledgement must still succeed"
  [ -z "$(queued_seqs "$dir")" ] || fail "main's own acknowledgement left its row queued"
  pass "an acknowledgement whose actor cannot be parsed consumes nothing"
}

# An acknowledgement that names a grant follows the report rule, even from
# main: main cannot name the report ids the rule needs, so it consumes
# nothing, live grant or not.
test_an_acknowledgement_naming_a_grant_follows_the_report_rule_even_from_main() {
  local dir rc=0 id token
  dir=$(make_case main-names-grant)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  append_wake "$dir/state" check merge.check.sh "check: merged" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_id "$dir" g1 --task alpha --verdict routine --summary "alpha handled")
  token=$(turn_grant "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  main_ack_parts "$dir/main.err"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --grant "$token" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" \
    2>"$dir/ack.err" || rc=$?
  expect_code 2 "$rc" "main's acknowledgement naming a grant must consume nothing"
  assert_contains "$(cat "$dir/ack.err")" "follows the supervision branch's report rule" "the refusal must say why"
  rc=0
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --grant "$token" --report "$id" --ack-through "$MAIN_SEQ" --recovery-generation "$MAIN_GEN" \
    >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "main's acknowledgement naming a grant and a report must consume nothing"
  [ "$(queued_seqs "$dir")" = "1 2" ] || fail "main's acknowledgement naming a grant consumed rows: $(queued_seqs "$dir")"
  # Changed fact: the branch names the same grant and report, and its alert clears once.
  rc=0
  branch_drain_and_ack "$dir" "$id" >/dev/null || rc=$?
  expect_code 0 "$rc" "the branch's acknowledgement naming its grant and report must succeed"
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the branch's acknowledgement did not clear only its alert: $(queued_seqs "$dir")"
  pass "an acknowledgement naming a grant follows the report rule, even from main"
}

test_acknowledgement_without_a_saved_report_keeps_the_alert
test_an_unknown_report_id_consumes_nothing
test_one_report_clears_only_the_alerts_it_names
test_grouped_alerts_clear_only_the_granted_rows_the_report_names
test_a_failed_report_leaves_its_alert_pending
test_a_stale_grant_binds_nothing
test_a_grant_ending_during_the_save_leaves_the_alert_pending
test_a_report_failing_after_its_verdict_is_written_leaves_the_alert_pending
test_a_report_failing_after_its_verdict_and_binding_are_saved_leaves_the_alert_pending
test_an_alert_arriving_after_the_grant_survives
test_a_report_binds_only_its_own_task_and_grant
test_an_unscoped_grant_still_binds_only_the_reported_task
test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row
test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant
test_a_republish_with_another_mapping_or_scope_gets_a_new_token
test_a_report_cannot_save_or_cover_under_another_actor_or_launch
test_a_forged_report_tag_is_refused
test_cleanup_keeps_a_granted_alert_until_it_is_reported
test_main_drain_and_acknowledgement_keep_their_meaning
test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse
test_main_acknowledgement_consumes_what_it_was_shown
test_main_acknowledgement_never_takes_a_row_a_live_grant_holds
test_main_acknowledgement_with_a_missing_or_bad_actor_consumes_nothing
test_an_acknowledgement_naming_a_grant_follows_the_report_rule_even_from_main
