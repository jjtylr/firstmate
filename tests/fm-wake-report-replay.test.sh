#!/usr/bin/env bash
# tests/fm-wake-report-replay.test.sh - a supervision-branch turn interrupted
# between reserving its report, saving it, covering its alert, acknowledging
# and releasing its lease is finished once on replay, by the report's own id:
# no second report, no alert lost, nothing done twice that the records already
# prove, and an unconfirmed report stays visible (bin/fm-wake-grant.sh
# "Replay", docs/watcher-continuity.md).
#
# Each step of a branch turn is atomic on disk (the reservation, the outcome
# append, the saved line, the cover line, the acknowledgement, the lease
# release), so a turn killed between two steps leaves exactly the records the
# earlier steps wrote. Each case runs the real scripts up to one such
# boundary, then replays the way a restarted host does: its leases released,
# a fresh grant generation over the same queued alerts, and the branch
# draining, reporting and acknowledging.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
OUTCOMES="$ROOT/bin/fm-branch-outcome.sh"
LEASE="$ROOT/bin/fm-lease.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-report-replay)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Activate a grant generation owned by this shell (as a restarted host does),
# publish the queued alerts, and write the host's turn record for it.
grant_turn() {  # <dir> <generation> <tasks> <publish-row-args...>
  local dir=$1 generation=$2 tasks=$3 rows token
  shift 3
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" "$generation" || fail "fixture: grant activation failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish "$generation" "$@" || fail "fixture: grant publication failed"
  rows=$(printf '%s\n' "$@" | sed -n 's/=.*//; /^[0-9]/p' | tr '\n' ' ' | sed 's/ $//')
  token=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token "$generation") || fail "fixture: no grant token"
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=0\nwake=fixture wake\nposture=attended\ngeneration=%s\ngrant=%s\n' \
    "$generation.1" "$rows" "$tasks" "$generation" "$token" > "$dir/state/.supervision-host-turn"
}

# The branch's launch, as the host exports it to its engine: the actor, the
# turn and the turn's grant token (FM_BRANCH_REPORT_GRANT).
as_branch() {  # <dir> <generation> <command> [args...]
  local dir=$1 generation=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch \
    FM_BRANCH_REPORT_TURN="$generation.1" FM_BRANCH_REPORT_GRANT="$(turn_token "$dir")" \
    FM_LEASE_HOLDER_PID=$$ "$@"
}

turn_token() {  # <dir>
  sed -n 's/^grant=//p' "$1/state/.supervision-host-turn" 2>/dev/null | head -n 1
}

# The branch drain; leaves its output in branch.out/branch.err and the printed
# acknowledgement arguments in ACK_ARGS.
branch_drain() {  # <dir> <generation>
  as_branch "$1" "$2" "$DRAIN" > "$1/branch.out" 2> "$1/branch.err" || fail "branch drain failed: $(cat "$1/branch.err")"
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1/branch.err")
  [ -n "$ACK_ARGS" ] || fail "branch drain printed no acknowledgement: $(cat "$1/branch.err")"
}

# The printed acknowledgement plus --report for each id given.
branch_ack() {  # <dir> <generation> [<report-id>...]
  local dir=$1 generation=$2 extra='' id
  shift 2
  for id in "$@"; do extra="$extra --report $id"; done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  as_branch "$dir" "$generation" "$DRAIN" $ACK_ARGS $extra 2> "$dir/ack.err"
}

# A whole report through the report surface; prints its report id.
report() {  # <dir> <generation> <summary> [<report args>...]
  local dir=$1 generation=$2 summary=$3 out
  shift 3
  out=$(as_branch "$dir" "$generation" "$REPORT" --task alpha --verdict captain --summary "$summary" "$@" 2>&1) \
    || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s\n' "$out" | sed -n 's/.*add --report \([0-9a-f]\{32\}\) to the WAKE_ACK_REQUIRED.*/\1/p' | head -1
}

# A report's first step alone: reserve the rows under the turn's token;
# prints the report id.
reserve() {  # <dir> <generation> [<seq>...]
  local dir=$1 generation=$2 out
  shift 2
  out=$(as_branch "$dir" "$generation" "$GRANT" reserve --grant "$(turn_token "$dir")" --task alpha \
    --actor branch --launch "$generation.1" "$@") || fail "the reservation step failed"
  printf '%s\n' "${out%% *}"
}

# A report's store append alone, tagged with its id, as save leaves it when
# its process stops before recording the saved line; prints the outcome seq.
append_tagged() {  # <dir> <report-id> <summary>
  as_branch "$1" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "$3" --report "$2" \
    || fail "the save step failed"
}

# A report's save step whole (store append and saved line), never covered.
save_only() {  # <dir> <generation> <report-id> <summary>
  as_branch "$1" "$2" "$GRANT" save "$3" --actor branch --launch "$2.1" -- \
    --task alpha --verdict captain --summary "$4" >/dev/null || fail "the save step failed"
}

store_rows() {  # <dir>
  if [ -f "$1/state/branch-outcomes.jsonl" ]; then awk 'END { print NR }' "$1/state/branch-outcomes.jsonl"; else echo 0; fi
}

queued() {  # <dir>
  awk -F '\t' '{ printf "%s%s", sep, $2; sep = " " } END { print "" }' "$1/state/.wake-queue"
}

index_kind() {  # <dir> <kind>
  [ -f "$1/state/.wake-report-index" ] || return 0
  awk -F '\t' -v k="$2" '$1 == "fm-wake-report-v1" && $2 == k' "$1/state/.wake-report-index"
}

# A case with <count> distinct queued alerts for alpha, all granted under g1.
alerts_case() {  # <name> <count>
  local dir i rows=()
  dir=$(make_case "$1")
  for i in $(seq 1 "$2"); do
    append_wake "$dir/state" signal "alpha-$i.status" "signal: alpha $i" || fail "append failed"
    rows+=("$i=alpha")
  done
  printf '%s\n' "$$" > "$dir/state/.lock"
  grant_turn "$dir" g1 alpha "${rows[@]}"
  printf '%s\n' "$dir"
}

# The replay a restarted host makes: its activation releases the branch's
# leases, the old grant ends, and a fresh generation grants the same alerts.
replay_grant() {  # <dir> [<count>]
  local dir=$1 i rows=()
  for i in $(seq 1 "${2:-1}"); do rows+=("$i=alpha"); done
  as_branch "$dir" g2 "$LEASE" release-actor --actor branch || fail "replay: releasing the branch leases failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "replay: ending the old grant failed"
  grant_turn "$dir" g2 alpha "${rows[@]}"
}

# Interrupted after the reservation, before the outcome was saved: nothing was
# saved, so the alert is shown as an uncertain report and reported once.
test_interrupt_before_the_save_reports_once_on_replay() {
  local dir id rc=0
  dir=$(alerts_case before-save 1)
  reserve "$dir" g1 >/dev/null
  [ "$(store_rows "$dir")" = 0 ] || fail "fixture: the interrupted report must not have saved"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "an unconfirmed report must stay visible on replay"
  assert_not_contains "$ACK_ARGS" "--report" "no saved report answers the alert, so the acknowledgement names none"
  branch_ack "$dir" g2 || rc=$?
  [ "$rc" -ne 0 ] || fail "the replay must not acknowledge an alert whose report was never saved"
  [ "$(queued "$dir")" = 1 ] || fail "an alert with no saved report left the queue"

  id=$(report "$dir" g2 "PR is ready") || fail "the replayed report failed"
  rc=0
  branch_ack "$dir" g2 "$id" || rc=$?
  expect_code 0 "$rc" "the acknowledgement after the replayed report must succeed: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay must leave exactly one outcome, got $(store_rows "$dir")"
  [ -z "$(queued "$dir")" ] || fail "the alert was not consumed"
  pass "replay: a report interrupted before its save shows as uncertain, is reported once, and its alert is consumed once"
}

# Interrupted after the outcome was saved: between the store append and the
# saved line, and between the saved line and the cover. The replay finishes
# the binding by id, refuses a second report, and consumes the alert once.
test_interrupt_after_the_save_finishes_without_a_second_report() {
  local dir out rc id seq where
  for where in before-saved-line before-cover; do
    dir=$(alerts_case "after-save-$where" 1)
    id=$(reserve "$dir" g1)
    if [ "$where" = before-saved-line ]; then
      seq=$(append_tagged "$dir" "$id" "PR is ready")
      [ -z "$(index_kind "$dir" saved)" ] || fail "$where: fixture: the saved line must not be written yet"
    else
      save_only "$dir" g1 "$id" "PR is ready"
      seq=1
      [ -z "$(index_kind "$dir" cover)" ] || fail "$where: fixture: no cover line may be written yet"
    fi

    replay_grant "$dir"
    branch_drain "$dir" g2
    assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome $seq (report $id)" \
      "$where: the replay must show the alert as already reported, by its report id"
    assert_contains "$ACK_ARGS" "--report $id" "$where: the replay's acknowledgement must name the saved report"
    rc=0
    out=$(as_branch "$dir" g2 "$REPORT" --task alpha --verdict captain --summary "PR is ready" 2>&1) || rc=$?
    expect_code 3 "$rc" "$where: a second report on the replayed alert must be refused"
    assert_contains "$out" "already reported as outcome $seq" "$where: the refusal must name the saved outcome"
    rc=0
    branch_ack "$dir" g2 || rc=$?
    expect_code 0 "$rc" "$where: the replay's printed acknowledgement must consume the reported alert: $(cat "$dir/ack.err")"
    [ "$(store_rows "$dir")" = 1 ] || fail "$where: the replay saved a second outcome"
    [ -z "$(queued "$dir")" ] || fail "$where: the reported alert was not consumed"
    [ "$(index_kind "$dir" cover | wc -l | tr -d ' ')" -le 1 ] || fail "$where: the row was covered twice"
  done
  pass "replay: a report interrupted after its save (before its saved line, or before its cover) is finished once by id"
}

# The same interruption, but the first thing to read the index afterwards is
# the acknowledgement itself: it finishes the binding and consumes the alert.
test_acknowledgement_alone_finishes_an_interrupted_report() {
  local dir rc=0 id
  dir=$(alerts_case ack-finishes 1)
  branch_drain "$dir" g1
  id=$(reserve "$dir" g1)
  append_tagged "$dir" "$id" "PR is ready" >/dev/null
  branch_ack "$dir" g1 "$id" || rc=$?
  expect_code 0 "$rc" "an acknowledgement must finish an interrupted report and consume its alert: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the alert was not consumed"
  [ "$(store_rows "$dir")" = 1 ] || fail "finishing the report must not save another"
  pass "replay: the acknowledgement alone finishes an interrupted report, once"
}

# A stand-in for rm, first on PATH, that logs each removal of an existing
# lease file for <task> before doing it, so a test counts how many times that
# lease was actually released (not merely that it is gone afterwards).
lease_removal_counter() {  # <dir> <task>
  local real
  real=$(command -v rm) || fail "fixture: no rm on PATH"
  mkdir -p "$1/rmbin"
  cat > "$1/rmbin/rm" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in */.lease-$2) [ -e "\$a" ] && printf 'removed\n' >> '$1/lease-removals' ;; esac
done
exec '$real' "\$@"
STUB
  chmod +x "$1/rmbin/rm"
}

lease_removals() {  # <dir>
  if [ -f "$1/lease-removals" ]; then awk 'END { print NR }' "$1/lease-removals"; else echo 0; fi
}

# After the acknowledgement nothing is queued, so a restart only releases the
# leases; its grant has no alert to publish. The restart's release runs twice
# (as the host releases at activation and again after a turn), and the left
# lease must be removed exactly once: the second release finds nothing of the
# branch's to remove and leaves main's lease, taken in between, untouched.
replay_grant_after_ack() {  # <dir>
  local main_lease
  lease_removal_counter "$1" alpha
  PATH="$1/rmbin:$PATH" as_branch "$1" g3 "$LEASE" release-actor --actor branch \
    || fail "replay: releasing the branch leases failed"
  [ "$(lease_removals "$1")" = 1 ] || fail "replay: the first release must remove the left lease once, removed $(lease_removals "$1")"
  FM_HOME="$1" "$LEASE" check alpha >/dev/null 2>&1 && fail "replay: the left lease survived its release"
  FM_STATE_OVERRIDE="$1/state" FM_HOME="$1" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ \
    "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: main could not claim the released task"
  main_lease=$(cat "$1/state/.lease-alpha")
  PATH="$1/rmbin:$PATH" as_branch "$1" g3 "$LEASE" release-actor --actor branch \
    || fail "replay: a second release must be a no-op"
  [ "$(lease_removals "$1")" = 1 ] || fail "replay: the lease was released $(lease_removals "$1") times, not once"
  [ "$(cat "$1/state/.lease-alpha" 2>/dev/null)" = "$main_lease" ] \
    || fail "replay: the second release took main's lease"
  FM_STATE_OVERRIDE="$1/state" FM_HOME="$1" FM_SUPERVISION_ACTOR=main "$LEASE" release alpha \
    || fail "fixture: main could not release its lease"
  FM_STATE_OVERRIDE="$1/state" "$GRANT" activate "$$" g3 || fail "replay: activation failed"
  FM_STATE_OVERRIDE="$1/state" "$GRANT" publish g3 1=alpha >/dev/null 2>&1 \
    && fail "replay: an acknowledged alert must not be grantable again"
  return 0
}

# The line number of the first index line of <kind> for <report-id>.
index_line_of() {  # <dir> <kind> <report-id>
  awk -F '\t' -v k="$2" -v id="$3" '$1 == "fm-wake-report-v1" && $2 == k && $3 == id { print NR; exit }' \
    "$1/state/.wake-report-index"
}

# Rule (b) as the index shows it: <report-id> has a saved mark, and no
# retired, superseded or late line for it stands before that mark. A grant
# that ends after the save writes no closing line for a saved report
# (bin/fm-wake-lib.sh fm_wake_report_retire_locked closes only the open ones).
saved_before_any_closing() {  # <dir> <report-id>
  awk -F '\t' -v id="$2" '
    $1 == "fm-wake-report-v1" && $3 == id && $2 == "saved" && !saved { saved = NR }
    $1 == "fm-wake-report-v1" && $3 == id && ($2 == "retired" || $2 == "superseded" || $2 == "late") && !closed { closed = NR }
    END { exit !(saved && (!closed || saved < closed)) }' "$1/state/.wake-report-index"
}

row_sum() {  # <dir> <seq>
  printf '%s' "$(awk -F '\t' -v s="$2" '$2 == s' "$1/state/.wake-queue")" | cksum | awk '{ print $1 "-" $2 }'
}

# The architect's first replay test. A turn saves its report and stops before
# acknowledging; its grant ends at the turn's end with the report's saved mark
# standing before any closing line (a saved report gets none); a new grant
# comes up with a new token; the next turn's drain shows the alert REPORTED,
# its acknowledgement names the new token and the report, and the alert clears
# once with no second report, the consumed line naming both tokens. Changed
# fact: the report's outcome lands in the store only after the retired line,
# so it is late and the alert stays queued as an uncertain report. The save
# command itself holds the grant lock across its store append, so a grant
# cannot end inside it (item 6 tests that wait); an append that lands after the
# retire can only come from outside the save, so the case appends it directly.
test_crash_between_save_and_acknowledgement_clears_once_under_the_next_grant() {
  local dir id rc=0 first second sum consumed
  dir=$(alerts_case crash-save-ack 1)
  first=$(turn_token "$dir")
  sum=$(row_sum "$dir" 1)
  id=$(report "$dir" g1 "PR is ready") || fail "the report failed"
  [ -n "$id" ] || fail "the report printed no id"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "the grant did not end at the turn's end"
  [ ! -e "$dir/state/.branch-eligible-rows" ] || fail "the grant did not end"
  saved_before_any_closing "$dir" "$id" \
    || fail "the saved mark must stand before any closing line: $(cat "$dir/state/.wake-report-index")"
  grant_turn "$dir" g2 alpha 1=alpha
  second=$(turn_token "$dir")
  [ -n "$second" ] && [ "$second" != "$first" ] || fail "fixture: the next grant must have a new token"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome 1 (report $id)" \
    "the next turn's drain must show the alert already reported"
  assert_contains "$ACK_ARGS" "--grant $second" "the acknowledgement must name the new grant's token"
  assert_contains "$ACK_ARGS" "--report $id" "the acknowledgement must name the saved report"
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the replayed alert must clear: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the reported alert stayed queued"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay saved a second outcome"
  consumed=$(index_kind "$dir" consumed)
  [ "$(printf '%s\n' "$consumed" | grep -c .)" = 1 ] || fail "the alert must be consumed exactly once: $consumed"
  [ "$(printf '%s\n' "$consumed" | cut -f3-6)" = "$id	$second	$first	1:$sum" ] \
    || fail "the consumed line must name the report, the live token and the reservation's token: $consumed"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  [ "$(index_kind "$dir" consumed | grep -c .)" = 1 ] || fail "a second acknowledgement consumed again"

  # Changed fact: the outcome lands after the grant ended.
  dir=$(alerts_case crash-save-late 1)
  id=$(reserve "$dir" g1)
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "the grant did not end"
  append_tagged "$dir" "$id" "PR is ready" >/dev/null
  grant_turn "$dir" g2 alpha 1=alpha
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had a report saved as outcome 1 after its grant ended" \
    "an outcome that landed after its grant ended must show as uncertain"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is" "a late outcome must not answer the alert"
  [ -n "$(index_line_of "$dir" late "$id")" ] || fail "the late outcome was not recorded late"
  [ -z "$(index_line_of "$dir" saved "$id")" ] || fail "a late outcome was marked saved"
  assert_not_contains "$ACK_ARGS" "--report" "no report answers the alert, so the acknowledgement names none"
  rc=0
  branch_ack "$dir" g2 "$id" || rc=$?
  [ "$rc" -ne 0 ] || fail "an acknowledgement naming a late report must consume nothing"
  [ "$(queued "$dir")" = 1 ] || fail "the alert of a late report left the queue"
  [ -z "$(index_kind "$dir" consumed)" ] || fail "a late report consumed a row"
  [ "$(store_rows "$dir")" = 1 ] || fail "the late outcome must stay in the store, once"
  pass "replay: a turn stopped between its save and its acknowledgement clears once under the next grant; an outcome landing after the grant ended is late and keeps the alert"
}

# The architect's second replay test. Saved, then superseded by a republish
# with another task mapping for that row: the row stays queued, shown as an
# uncertain report. Changed fact: a byte-identical republish (the same
# token), so it clears once.
test_saved_then_superseded_by_another_mapping_stays_queued() {
  local dir id rc=0 first
  dir=$(alerts_case superseded-mapping 1)
  first=$(turn_token "$dir")
  id=$(report "$dir" g1 "PR is ready") || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "the republish with another mapping failed"
  [ "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1)" != "$first" ] || fail "another mapping must get a new token"
  saved_before_any_closing "$dir" "$id" \
    || fail "the saved mark must stand before any closing line: $(cat "$dir/state/.wake-report-index")"
  branch_drain "$dir" g1
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had a report saved as outcome 1 (report $id) for task alpha, not confirmed" \
    "a row remapped to another task must show its old report as unconfirmed"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is" "the old task's report must not answer the remapped row"
  assert_not_contains "$ACK_ARGS" "--report" "no report answers the remapped row"
  branch_ack "$dir" g1 "$id" || rc=$?
  [ "$rc" -ne 0 ] || fail "an acknowledgement naming the old task's report must consume nothing"
  [ "$(queued "$dir")" = 1 ] || fail "the remapped row left the queue"
  [ -z "$(index_kind "$dir" consumed)" ] || fail "the remapped row was consumed"

  # Changed fact: the republish is byte-identical, so the token is kept.
  dir=$(alerts_case superseded-same 1)
  first=$(turn_token "$dir")
  id=$(report "$dir" g1 "PR is ready") || fail "the report failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "the identical republish failed"
  [ "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1)" = "$first" ] || fail "an identical republish must keep the token"
  [ -z "$(index_line_of "$dir" superseded "$id")" ] || fail "an identical republish must supersede nothing"
  branch_drain "$dir" g1
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome 1 (report $id)" \
    "under the same token the row stays answered"
  rc=0
  branch_ack "$dir" g1 || rc=$?
  expect_code 0 "$rc" "the row must clear once: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the answered row stayed queued"
  [ "$(index_kind "$dir" consumed | grep -c .)" = 1 ] || fail "the row must be consumed exactly once"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"
  pass "replay: a saved report superseded by another task mapping keeps its row queued and uncertain; an identical republish clears it once"
}

# The architect's third replay test. The turn's store append landed but its
# saved mark did not; at the grant's end the store is unreadable to the
# finisher; the grant still ends, and once the store is readable again the
# outcome is late and the row stays queued as an uncertain report. Changed
# fact: the store is readable at the grant's end, so the finisher writes the
# saved mark in place of a closing line and the row clears once on replay.
test_finisher_unable_to_read_the_store_at_grant_end_leaves_the_row_uncertain() {
  local dir id rc=0 err
  dir=$(alerts_case finisher-blind 1)
  id=$(reserve "$dir" g1)
  append_tagged "$dir" "$id" "PR is ready" >/dev/null
  [ -z "$(index_kind "$dir" saved)" ] || fail "fixture: the saved mark must not be written"
  # The store is unreadable while the grant ends: a directory stands in its
  # place (a mode-000 file would still be readable to a superuser).
  mv "$dir/state/branch-outcomes.jsonl" "$dir/state/branch-outcomes.real"
  mkdir "$dir/state/branch-outcomes.jsonl"
  err=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 2>&1) || fail "the grant must still end when its finisher cannot read the store: $err"
  [ ! -e "$dir/state/.branch-eligible-rows" ] || fail "the grant did not end"
  [ -n "$(index_line_of "$dir" retired "$id")" ] || fail "the reservation must get its closing line"
  [ -z "$(index_line_of "$dir" saved "$id")" ] || fail "a finisher that cannot read the store must not mark saved"
  rmdir "$dir/state/branch-outcomes.jsonl"
  mv "$dir/state/branch-outcomes.real" "$dir/state/branch-outcomes.jsonl"
  grant_turn "$dir" g2 alpha 1=alpha
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had a report saved as outcome 1 after its grant ended" \
    "an outcome found only after its grant ended must show as uncertain"
  [ -n "$(index_line_of "$dir" late "$id")" ] || fail "the outcome must be recorded late"
  assert_not_contains "$ACK_ARGS" "--report" "a late outcome answers no alert"
  branch_ack "$dir" g2 "$id" || rc=$?
  [ "$rc" -ne 0 ] || fail "a late outcome must consume nothing"
  [ "$(queued "$dir")" = 1 ] || fail "the row left the queue"
  [ "$(store_rows "$dir")" = 1 ] || fail "the store must keep one outcome"

  # Changed fact: the store is readable at the grant's end.
  dir=$(alerts_case finisher-sees 1)
  id=$(reserve "$dir" g1)
  append_tagged "$dir" "$id" "PR is ready" >/dev/null
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "the grant did not end"
  saved_before_any_closing "$dir" "$id" \
    || fail "the finisher must write the saved mark before any closing line: $(cat "$dir/state/.wake-report-index")"
  grant_turn "$dir" g2 alpha 1=alpha
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome 1 (report $id)" \
    "a save the finisher found must answer the alert on replay"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the row must clear once: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "the answered row stayed queued"
  [ "$(index_kind "$dir" consumed | grep -c .)" = 1 ] || fail "the row must be consumed exactly once"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"
  pass "replay: a finisher that cannot read the store at the grant's end leaves the row late and queued; one that can clears it once"
}

# Interrupted after the cover, before the acknowledgement; then after the
# acknowledgement, before the lease release.
test_interrupt_after_binding_and_after_ack() {
  local dir out rc=0 id
  dir=$(alerts_case after-bind 1)
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  id=$(report "$dir" g1 "PR is ready") || fail "the report failed"

  replay_grant "$dir"
  FM_HOME="$dir" "$LEASE" check alpha >/dev/null 2>&1 && fail "the restart must release the interrupted turn's lease"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome 1 (report $id)" \
    "a covered alert must show as already reported"
  out=$(report "$dir" g2 "PR is ready" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second report on a covered alert must be refused: $out"
  as_branch "$dir" g2 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the covered alert must be acknowledged by the printed command: $(cat "$dir/ack.err")"

  # Interrupted after the acknowledgement, before the lease release.
  replay_grant_after_ack "$dir"
  FM_HOME="$dir" "$LEASE" check alpha >/dev/null 2>&1 && fail "the restart must release the lease left after the acknowledgement"
  [ "$(lease_removals "$dir")" = 1 ] || fail "the lease left after the acknowledgement was released $(lease_removals "$dir") times"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replays saved another outcome"
  [ -z "$(queued "$dir")" ] || fail "an acknowledged alert came back"
  pass "replay: after the cover the alert is acknowledged without a second report, and a lease left after the acknowledgement is released once"
}

# Two alerts in one grant, one report saved for the first then interrupted:
# the replay finishes only that alert, and the other still needs its own report.
test_interrupted_report_finishes_only_its_own_alert() {
  local dir rc=0 id id2
  dir=$(alerts_case two-alerts 2)
  id=$(reserve "$dir" g1 1)
  append_tagged "$dir" "$id" "signal handled" >/dev/null

  replay_grant "$dir" 2
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "the finished alert must show as reported"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 2" "the other alert must not read as reported"
  branch_ack "$dir" g2 || rc=$?
  expect_code 3 "$rc" "the alert with no saved report must stay"
  [ "$(queued "$dir")" = 2 ] || fail "the finished report cleared the other alert: $(queued "$dir")"
  id2=$(report "$dir" g2 "second alert handled") || fail "the second alert's own report failed"
  rc=0
  branch_ack "$dir" g2 "$id2" || rc=$?
  expect_code 0 "$rc" "both alerts must clear once each has its report: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 2 ] || fail "expected exactly one outcome per alert, got $(store_rows "$dir")"
  pass "replay: an interrupted report finishes only the alert it named; the other still needs its own report"
}

# A store the finisher cannot read never lets an unconfirmed report's alert be
# consumed: the alert is shown to both drains as an uncertain report, and the
# report path refuses rather than risk a second outcome.
test_unreadable_store_keeps_the_alert_visible() {
  local dir rc=0 id
  dir=$(alerts_case unreadable 1)
  id=$(reserve "$dir" g1)
  append_tagged "$dir" "$id" "PR is ready" >/dev/null
  chmod 000 "$dir/state/branch-outcomes.jsonl"

  replay_grant "$dir"
  as_branch "$dir" g2 "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" || true
  ACK_ARGS=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$dir/branch.err")
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "an unconfirmable report must stay visible to the branch"
  rc=0
  report "$dir" g2 "PR is ready" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a report must be refused while an earlier one cannot be confirmed"
  rc=0
  branch_ack "$dir" g2 "$id" || rc=$?
  # A store the shared check cannot read refuses the acknowledgement whole.
  expect_code 1 "$rc" "an unconfirmed alert must not be acknowledged"
  [ "$(queued "$dir")" = 1 ] || fail "the unconfirmed alert left the queue"

  # Main reclaims the grant once its owner is gone and sees the same.
  rm -f "$dir/state/.branch-eligible-owner"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || true
  assert_contains "$(cat "$dir/main.out")" "UNCERTAIN REPORT: row 1" "main's drain must show the uncertain report too"
  chmod 600 "$dir/state/branch-outcomes.jsonl"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"
  pass "replay: an unconfirmable report keeps its alert queued and visible to both drains, and no second report is saved"
}

# Two unfinished reports with the same summary and overlapping rows are simply
# two ids, reserved in either order: each binds only the rows its own saved
# outcome's reservation named, and an unsaved one leaves its rows uncertain.
test_same_summary_reports_are_simply_two_ids() {
  local dir order x y rc out
  for order in x-first y-first; do
    dir=$(alerts_case "two-ids-$order" 3)
    if [ "$order" = x-first ]; then x=$(reserve "$dir" g1 1 2); y=$(reserve "$dir" g1 2 3)
    else y=$(reserve "$dir" g1 2 3); x=$(reserve "$dir" g1 1 2); fi
    append_tagged "$dir" "$y" "nothing to do" >/dev/null
    replay_grant "$dir" 3
    branch_drain "$dir" g2
    out=$(cat "$dir/branch.out")
    assert_contains "$out" "UNCERTAIN REPORT: row 1" "$order: row 1, named only by the unsaved report, must stay uncertain"
    assert_contains "$out" "REPORTED: row 2 is already answered by saved outcome 1 (report $y)" "$order: row 2 is the saved report's"
    assert_contains "$out" "REPORTED: row 3 is already answered by saved outcome 1 (report $y)" "$order: row 3 is the saved report's"
    rc=0
    branch_ack "$dir" g2 || rc=$?
    expect_code 3 "$rc" "$order: the uncertain alert must stay queued"
    [ "$(queued "$dir")" = 1 ] || fail "$order: only the unsaved report's alert may stay: $(queued "$dir")"
  done

  # Both saved, same summary: the first saved covers its rows, the second
  # covers only its rows the first did not, and nothing is lost or doubled.
  dir=$(alerts_case two-ids-both 3)
  x=$(reserve "$dir" g1 1 2)
  y=$(reserve "$dir" g1 2 3)
  append_tagged "$dir" "$x" "nothing to do" >/dev/null
  append_tagged "$dir" "$y" "nothing to do" >/dev/null
  replay_grant "$dir" 3
  branch_drain "$dir" g2
  out=$(cat "$dir/branch.out")
  assert_contains "$out" "REPORTED: row 1 is already answered by saved outcome 1 (report $x)" "row 1 is the first report's"
  assert_contains "$out" "REPORTED: row 2 is already answered by saved outcome 1 (report $x)" "row 2 is the first saved report's"
  assert_contains "$out" "REPORTED: row 3 is already answered by saved outcome 2 (report $y)" "row 3 is the second report's"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "every alert has its own saved report: $(cat "$dir/ack.err")"
  [ -z "$(queued "$dir")" ] || fail "an answered alert stayed queued: $(queued "$dir")"
  [ "$(store_rows "$dir")" = 2 ] || fail "expected exactly two outcomes, got $(store_rows "$dir")"
  pass "replay: two reports with the same summary are two ids, and each binds only its own saved outcome's rows"
}

# A further report on an alert already answered in this wake reserves no row
# and still saves an outcome. An interrupted report on another alert is never
# finished by it on replay, whichever reserved first.
test_follow_up_report_never_finishes_another_alert() {
  local dir out rc order first follow
  for order in interrupted-first follow-up-first; do
    dir=$(alerts_case "follow-up-$order" 2)
    first=$(report "$dir" g1 "nothing to do" --rows 2) || fail "$order: the report on the second alert failed"
    if [ "$order" = interrupted-first ]; then
      reserve "$dir" g1 1 >/dev/null
      follow=$(report "$dir" g1 "nothing to do" --rows 2) || fail "$order: the further report on the answered alert failed"
    else
      follow=$(reserve "$dir" g1 2)
      reserve "$dir" g1 1 >/dev/null
      save_only "$dir" g1 "$follow" "nothing to do"
    fi
    [ "$(index_kind "$dir" reserve | awk -F '\t' -v id="$follow" '$3 == id { print $9 }')" = - ] \
      || fail "$order: a further report on an answered alert must reserve no row"
    [ "$(store_rows "$dir")" = 2 ] || fail "$order: expected two saved outcomes, got $(store_rows "$dir")"
    branch_drain "$dir" g1
    out=$(cat "$dir/branch.out")
    assert_contains "$out" "UNCERTAIN REPORT: row 1" "$order: the interrupted alert must stay an uncertain report"
    assert_not_contains "$out" "REPORTED: row 1" "$order: the further report must not answer the interrupted alert"
    rc=0
    branch_ack "$dir" g1 "$first" "$follow" || rc=$?
    expect_code 3 "$rc" "$order: the alert whose report was never saved must stay queued"
    [ "$(queued "$dir")" = 1 ] || fail "$order: the further report cleared the interrupted alert: queue holds $(queued "$dir")"
  done
  pass "replay: a further report that binds nothing never finishes another alert's interrupted report"
}

# Interrupted after an action (a steer) and before its report started: the
# replay shows the alert as an uncertain report naming that action, never as
# an untouched wake, so the branch checks before steering again.
test_interrupt_after_an_action_before_the_report() {
  local dir out rc=0 id
  dir=$(alerts_case after-action 1)
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  # Every steer, control, cleanup and approval failover passes this guard
  # before acting (bin/fm-send.sh, bin/fm-control.sh, bin/fm-teardown.sh).
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  as_branch "$dir" g1 bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)" && fm_lease_guard_release' \
    guard "$ROOT" || fail "the branch's guarded action was refused"
  [ "$(store_rows "$dir")" = 0 ] || fail "fixture: no report was made"
  [ -n "$(index_kind "$dir" acted)" ] || fail "the action was not recorded against the alert"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had an action (steer (fm-send))" \
    "an action taken before the report must stay visible on replay"
  branch_ack "$dir" g2 || rc=$?
  [ "$rc" -ne 0 ] || fail "an alert acted on but never reported must not be acknowledged"
  [ "$(queued "$dir")" = 1 ] || fail "an alert acted on but never reported left the queue"
  id=$(report "$dir" g2 "steered alpha once") || fail "the replayed report failed"
  rc=0
  branch_ack "$dir" g2 "$id" || rc=$?
  expect_code 0 "$rc" "the acknowledgement after the report must succeed: $(cat "$dir/ack.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected one outcome, got $(store_rows "$dir")"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g2 || fail "ending the replay's grant failed"
  [ -n "$(index_kind "$dir" acted)" ] || fail "the index is append-only: ending the grant must keep the action record"

  # An action that cannot be recorded is refused, and not taken.
  dir=$(alerts_case action-unrecorded 1)
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  mkdir "$dir/state/.wake-report-index"
  rc=0
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(as_branch "$dir" g1 bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)" && fm_lease_guard_release && echo acted' \
    guard "$ROOT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an action that cannot be recorded must be refused: $out"
  assert_not_contains "$out" "acted" "the refused action must not be taken"
  assert_contains "$out" "could not be recorded" "the refusal must say why"

  # Main's own actions record nothing against a branch grant.
  dir=$(alerts_case main-action 1)
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir" FM_SUPERVISION_ACTOR=main \
    bash -c '. "$1/bin/fm-lease-lib.sh" && fm_lease_guard alpha "steer (fm-send)" && fm_lease_guard_release' guard "$ROOT" \
    || fail "main's guarded action was refused"
  [ -z "$(index_kind "$dir" acted)" ] || fail "main's action was recorded against the branch's alert"
  pass "replay: an action taken before the report is shown as an uncertain report, and one that cannot be recorded is refused"
}

# A real steer through bin/fm-send.sh to a task whose endpoint is a stubbed
# tmux pane; each steer that runs leaves one durable record in the task's
# inbox, so the record count is the action's execution count.
steer_stubs() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done; printf 'fakepane\n' ;;
  capture-pane) printf '\342\225\255\342\224\200\342\225\256\n\342\224\202 \342\224\202\n\342\225\260\342\224\200\342\225\257\n' ;;
  list-windows) printf 'fm-alpha\n' ;;
esac
exit 0
STUB
  chmod +x "$1/fakebin/tmux"
  fm_write_meta "$1/state/alpha.meta" "window=sess:fm-alpha" "kind=ship" "harness=claude"
}

steer() {  # <dir> <generation> <text>
  PATH="$1/fakebin:$PATH" FM_ROOT_OVERRIDE="$1" FM_SEND_SETTLE=0 \
    as_branch "$1" "$2" "$ROOT/bin/fm-send.sh" alpha "$3" >/dev/null 2> "$1/steer.err"
}

steers_run() {  # <dir>
  find "$1/state/alpha.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | awk 'END { print NR }'
}

# The replay turn, deciding only from what production hands it: the row is
# acted on unless the grant's own `bound` reader (the reader the host's
# record_replayed_receipts and Pi's replay-only acceptance use to decide that a
# replayed turn needs only its acknowledgement) answers it, or the drain's
# presentation marks it UNCERTAIN REPORT (bin/fm-branch-prompt.sh: check before
# acting again). Nothing here names the report id or the expected outcome, so
# a production path that stopped answering the row would make this turn steer
# again. Leaves the bound rows in BOUND_ROWS.
replay_turn_acts() {  # <dir> <generation>
  BOUND_ROWS=$(FM_STATE_OVERRIDE="$1/state" "$GRANT" bound "$2") || fail "the grant's bound reader failed"
  if printf '%s\n' "$BOUND_ROWS" | awk -F '\t' '$1 == 1 { found = 1 } END { exit !found }'; then
    return 0
  fi
  case "$(cat "$1/branch.out")" in *"UNCERTAIN REPORT: row 1 "*) return 0 ;; esac
  steer "$1" "$2" "please rebase onto main" || fail "the replay's steer failed: $(cat "$1/steer.err")"
}

# A turn that steers for real, then saves its report (the proof that the
# steer completed: the report is saved only after the action returned, and its
# cover supersedes the action record), and stops before its acknowledgement.
# The replay shows the alert REPORTED, not as an unconfirmed action, so the
# turn following the replay rule acknowledges without steering again: the
# steer ran exactly once. With one fact changed (the turn stopped after the
# steer, before its report) the replay shows the action as uncertain instead.
test_replay_skips_an_action_proved_complete() {
  local dir id rc=0
  dir=$(alerts_case action-proved 1)
  steer_stubs "$dir"
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  branch_drain "$dir" g1
  steer "$dir" g1 "please rebase onto main" || fail "the branch's steer failed: $(cat "$dir/steer.err")"
  [ "$(steers_run "$dir")" = 1 ] || fail "fixture: the steer did not run once"
  [ -n "$(index_kind "$dir" acted)" ] || fail "the steer was not recorded against the alert before it ran"
  id=$(report "$dir" g1 "steered alpha to rebase") || fail "the report after the steer failed"
  [ -n "$(index_kind "$dir" cover)" ] || fail "fixture: the report did not cover the alert"

  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome 1 (report $id)" \
    "an action proved by its saved report must replay as already reported"
  assert_not_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT" "a proved action must not replay as uncertain"
  replay_turn_acts "$dir" g2
  [ "$BOUND_ROWS" = "$(printf '1\t1\t%s' "$id")" ] \
    || fail "the bound reader must answer the proved row by its report: '$BOUND_ROWS'"
  assert_contains "$ACK_ARGS" "--report $id" "the drain's printed acknowledgement must name the saved report itself"
  branch_ack "$dir" g2 || rc=$?
  expect_code 0 "$rc" "the replay's printed acknowledgement must consume the proved alert: $(cat "$dir/ack.err")"
  [ "$(steers_run "$dir")" = 1 ] || fail "the replay repeated a proved steer: it ran $(steers_run "$dir") times"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay saved a second outcome"
  [ -z "$(queued "$dir")" ] || fail "the alert was not consumed"

  # One fact changed: the turn stops after the steer and before its report.
  dir=$(alerts_case action-unproved 1)
  steer_stubs "$dir"
  as_branch "$dir" g1 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  branch_drain "$dir" g1
  steer "$dir" g1 "please rebase onto main" || fail "the branch's steer failed: $(cat "$dir/steer.err")"
  replay_grant "$dir"
  branch_drain "$dir" g2
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1 had an action (steer (fm-send))" \
    "an action with no saved report must replay as uncertain"
  replay_turn_acts "$dir" g2
  [ -z "$BOUND_ROWS" ] || fail "the bound reader answered an action with no saved report: '$BOUND_ROWS'"
  [ "$(steers_run "$dir")" = 1 ] || fail "the replay steered again without checking"
  rc=0
  branch_ack "$dir" g2 || rc=$?
  [ "$rc" -ne 0 ] || fail "an alert acted on but never reported must not be acknowledged"
  [ "$(queued "$dir")" = 1 ] || fail "an alert acted on but never reported left the queue"

  # Control: the same replay turn on an alert nothing answered and nothing
  # touched steers, so the skips above come from the production readers.
  dir=$(alerts_case action-untouched 1)
  steer_stubs "$dir"
  replay_grant "$dir"
  as_branch "$dir" g2 "$LEASE" claim alpha >/dev/null 2>&1 || fail "fixture: lease claim failed"
  branch_drain "$dir" g2
  replay_turn_acts "$dir" g2
  [ "$(steers_run "$dir")" = 1 ] || fail "the replay turn must steer an alert nothing answered: it ran $(steers_run "$dir") times"
  pass "replay: a real steer proved by its saved report runs once across the replay; without the report it replays as uncertain"
}

# Nothing but the report's own id finishes it: an outcome with the right task
# and summary but no tag, or carrying another id's tag, covers nothing.
test_no_match_by_summary_floor_or_time() {
  local dir out rc=0 id
  dir=$(alerts_case no-match 1)
  id=$(reserve "$dir" g1)
  as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "PR is ready" >/dev/null \
    || fail "fixture: the untagged outcome could not be appended"
  as_branch "$dir" g1 "$OUTCOMES" append --task alpha --verdict captain --summary "PR is ready" \
    --report 0123456789abcdef0123456789abcdef >/dev/null || fail "fixture: the other id's outcome could not be appended"
  replay_grant "$dir"
  branch_drain "$dir" g2
  out=$(cat "$dir/branch.out")
  assert_contains "$out" "UNCERTAIN REPORT: row 1" "an outcome that is not this report's must leave its alert uncertain"
  assert_not_contains "$out" "REPORTED: row 1" "no outcome may answer the alert by task, summary, position or time"
  [ -z "$(index_kind "$dir" saved)" ] && [ -z "$(index_kind "$dir" cover)" ] \
    || fail "an outcome without this report's id was bound: $(cat "$dir/state/.wake-report-index")"
  branch_ack "$dir" g2 "$id" || rc=$?
  expect_code 3 "$rc" "the alert must stay queued"
  [ "$(queued "$dir")" = 1 ] || fail "the alert left the queue"
  pass "replay: an outcome with the right task and summary but no tag, or another id's tag, covers nothing"
}

fm_test_run \
  test_interrupt_before_the_save_reports_once_on_replay \
  test_interrupt_after_the_save_finishes_without_a_second_report \
  test_acknowledgement_alone_finishes_an_interrupted_report \
  test_interrupt_after_binding_and_after_ack \
  test_interrupted_report_finishes_only_its_own_alert \
  test_unreadable_store_keeps_the_alert_visible \
  test_same_summary_reports_are_simply_two_ids \
  test_follow_up_report_never_finishes_another_alert \
  test_interrupt_after_an_action_before_the_report \
  test_replay_skips_an_action_proved_complete \
  test_no_match_by_summary_floor_or_time \
  test_crash_between_save_and_acknowledgement_clears_once_under_the_next_grant \
  test_saved_then_superseded_by_another_mapping_stays_queued \
  test_finisher_unable_to_read_the_store_at_grant_end_leaves_the_row_uncertain
