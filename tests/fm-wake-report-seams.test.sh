#!/usr/bin/env bash
# tests/fm-wake-report-seams.test.sh - the supervision branch's report path,
# seam by seam (bin/fm-wake-grant.sh owns the rules; docs/watcher-continuity.md
# "Per-actor acknowledgement" points at them).
#
# Seam 1, entering a report: bin/fm-branch-report.sh takes its launch (actor,
# host turn and grant token) from the environment once and reads the host's
# turn record exactly once, so a report delayed past a turn change reserves
# nothing under the next turn's grant, and every missing, unreadable or stale
# input refuses with nothing reserved or saved.
#
# Seam 2, reserve: bin/fm-wake-grant.sh reserve mints no report id for a
# grant that is missing, ended, superseded or from another generation, for a
# row whose content or task differs from what the grant recorded, when the
# report index cannot be written, or when the id it minted is already in the
# index; and a reserve killed while it waits for the grant lock writes nothing.
#
# Seam 3, save: bin/fm-wake-grant.sh save holds the grant lock (the wake
# queue lock) across its live check, the store append and its saved line. It
# saves nothing for an unknown reservation, one whose grant ended or was
# superseded, or another actor, launch or task; nothing when the lock stays
# busy past its bounded wait or the store append fails or is killed. A grant
# that ends waits for a save in progress. A save whose saved line was lost is
# found by its id by the next reader under the live grant; one that lands
# after its grant ended is late and clears nothing; and a grant still ends
# when its finisher cannot read the store.
#
# Seam 4, the shared cover check: every reader that decides which rows a
# report answers (bound, cover, the drain's REPORTED lines and the report ids
# it prints, reserve's replay test and the branch acknowledgement) gives the
# same answer, from bin/fm-wake-lib.sh fm_wake_report_answered_locked. A row
# whose task now differs from the one its report reserved, with its bytes
# unchanged, is not answered and stays queued as an uncertain report; nor is
# a row whose bytes changed, or whose report's outcome is missing from the
# store. While the store cannot be read no reader binds anything, and a row
# already gone is a no-op.
#
# Seam 5, the acknowledgement: the branch acknowledgement consumes a row only
# when the outcome its named report saved is in the store itself, read at
# both lock phases through the shared check, never from the index's saved
# and cover lines alone; so an index ahead of the store (the store restored
# from before the save) consumes nothing and the row shows as an uncertain
# report. Each row it consumes is recorded in the index with the live grant's
# token and the reservation's token. An unreadable store, another
# publication's token, no report id, an unknown id, or an acknowledgement
# killed while it waits for the queue lock or between its two lock phases
# consumes nothing.
#
# Seam 6, every other remover: task cleanup, main's repair of unusable rows
# and mail's rollback go through one keep check (bin/fm-wake-lib.sh
# fm_wake_report_keep_rows_locked), so a released alert whose report is
# uncertain, or that the branch acted on with no saved report, stays queued;
# when the check cannot read its records nothing is removed; and ending or
# replacing a grant removes no queued row and no index line.
#
# Seam 7, the report index is append-only: no command rewrites, truncates or
# removes it. A retired reservation keeps its reserve line byte for byte,
# even after its alert left the queue, through every way a grant ends or is
# replaced; and every public command that touches the index leaves the
# earlier file as an exact prefix.
#
# Each case runs the real grant and report index, report surface, outcome
# store and drain in a throwaway home with fabricated alerts for task alpha.
# The grant owner is this test's own shell, as the supervision host would be.
# The cases drive only interfaces every version since the report id has, so
# the file also runs unchanged against an earlier tree.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-report-seams)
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

# The report id a report surface printed.
id_of() {  # <report-output>
  printf '%s\n' "$1" | sed -n 's/.*add --report \([0-9a-f]\{32\}\) to the WAKE_ACK_REQUIRED.*/\1/p' | head -1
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

# Nothing was reserved or saved, and the queue holds exactly <seqs>.
expect_nothing_recorded() {  # <dir> <seqs> <what>
  [ "$(store_rows "$1")" = 0 ] || fail "$3: an outcome was saved: $(cat "$1/state/branch-outcomes.jsonl")"
  [ -z "$(index_lines "$1" reserve)" ] || fail "$3: a reservation was recorded: $(cat "$1/state/.wake-report-index")"
  [ "$(queued_seqs "$1")" = "$2" ] || fail "$3: the queue changed: $(queued_seqs "$1")"
}

# A copy of bin/ and a PATH folder that hold a report, once, at the first of
# two points it reaches: the grant script's reserve, or a read of grant= from
# the turn record file by name (which only a report that reads the record a
# second time does). A held process writes its pid to $FM_TEST_HOLD_DIR/held
# and waits for $FM_TEST_HOLD_DIR/go; later points pass straight through.
hold_fixture() {
  local bin="$TMP_ROOT/hold-bin" path="$TMP_ROOT/hold-path" real_sed hold
  if [ ! -d "$bin" ]; then
    real_sed=$(command -v sed)
    # shellcheck disable=SC2016 # Shim source, expanded when the shim runs.
    hold='
hold_once() {  # <point>
  [ -n "${FM_TEST_HOLD_DIR:-}" ] || return 0
  mkdir "$FM_TEST_HOLD_DIR/once" 2>/dev/null || return 0
  echo "$1" > "$FM_TEST_HOLD_DIR/point"
  echo "$$" > "$FM_TEST_HOLD_DIR/held.tmp" && mv "$FM_TEST_HOLD_DIR/held.tmp" "$FM_TEST_HOLD_DIR/held"
  n=0
  while [ ! -e "$FM_TEST_HOLD_DIR/go" ]; do
    sleep 0.1
    n=$((n + 1))
    [ "$n" -lt 1200 ] || exit 1
  done
}'
    cp -R "$ROOT/bin" "$bin" || fail "fixture: could not copy bin/"
    mv "$bin/fm-wake-grant.sh" "$bin/fm-wake-grant.real.sh"
    {
      printf '#!/usr/bin/env bash\n%s\n' "$hold"
      # shellcheck disable=SC2016 # Written for the shim to expand.
      printf '%s\n' '[ "${1:-}" != reserve ] || hold_once reserve' 'exec "${BASH_SOURCE[0]%/*}/fm-wake-grant.real.sh" "$@"'
    } > "$bin/fm-wake-grant.sh"
    chmod +x "$bin/fm-wake-grant.sh"
    mkdir -p "$path"
    {
      printf '#!/usr/bin/env bash\n%s\n' "$hold"
      # shellcheck disable=SC2016 # Written for the shim to expand.
      printf '%s\n' 'grant_read= by_name=' 'for a in "$@"; do' \
        '  case "$a" in *"s/^grant=//p"*) grant_read=1 ;; */.supervision-host-turn) by_name=1 ;; esac' 'done' \
        '[ -z "$grant_read" ] || [ -z "$by_name" ] || hold_once turn-record'
      # shellcheck disable=SC2016 # Written for the shim to expand.
      printf 'exec %q "$@"\n' "$real_sed"
    } > "$path/sed"
    chmod +x "$path/sed"
  fi
  HOLD_BIN=$bin
  HOLD_PATH=$path
}

# Start a report for alpha in the background under <generation>'s launch as
# the turn record names it now, held as hold_fixture says. REPORT_PID is the
# report; its output goes to <dir>/report.out.
start_held_report() {  # <dir> <generation> <summary>
  local dir=$1 grant
  hold_fixture
  mkdir -p "$dir/hold"
  # Read before the held PATH applies, so only the report itself can be held.
  grant=$(turn_grant "$dir")
  FM_TEST_HOLD_DIR="$dir/hold" PATH="$HOLD_PATH:$PATH" FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch \
    FM_BRANCH_REPORT_TURN="$2.1" FM_BRANCH_REPORT_GRANT="$grant" \
    "$HOLD_BIN/fm-branch-report.sh" --task alpha --verdict routine --summary "$3" > "$dir/report.out" 2>&1 &
  REPORT_PID=$!
  local n=0
  while [ ! -s "$dir/hold/held" ]; do
    kill -0 "$REPORT_PID" 2>/dev/null || fail "fixture: the report ended before it was held: $(cat "$dir/report.out")"
    sleep 0.1
    n=$((n + 1))
    [ "$n" -lt 600 ] || fail "fixture: the report was never held"
  done
}

# Let the held report go and wait for it; REPORT_RC is its exit status.
finish_held_report() {  # <dir>
  : > "$1/hold/go"
  REPORT_RC=0
  wait "$REPORT_PID" || REPORT_RC=$?
}

# Finding 4: a report that read its launch under turn g1 is delayed; meanwhile
# g1's grant is released, a replacement alert for the same task is queued, and
# g2 is activated and published for it with the turn record rewritten. When
# the report goes on, it reserves nothing: its own grant is no longer live,
# and it never reads g2's grant from the record. Both alerts stay queued and
# g2's acknowledgement consumes nothing.
test_a_report_delayed_past_a_turn_change_reserves_nothing() {
  local dir out rc=0 id
  dir=$(make_case delayed-past-turn)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  start_held_report "$dir" g1 "handled the first alert"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  append_wake "$dir/state" signal alpha.status "signal: alpha replacement" || fail "append failed"
  grant_turn "$dir" g2 alpha 0 2=alpha
  finish_held_report "$dir"
  out=$(cat "$dir/report.out")
  [ "$REPORT_RC" -ne 0 ] || fail "a report delayed past a turn change succeeded: $out"
  expect_nothing_recorded "$dir" "1 2" "a report delayed past a turn change"
  id=$(id_of "$out")
  branch_drain "$dir"
  rc=0
  # shellcheck disable=SC2086 # An id only if the report printed one.
  out=$(branch_ack "$dir" $id) || rc=$?
  [ "$rc" -ne 0 ] || fail "g2's acknowledgement succeeded after a delayed report: $out"
  [ "$(queued_seqs "$dir")" = "1 2" ] || fail "g2's acknowledgement consumed an alert: $(queued_seqs "$dir")"
  [ "$(cat "$dir/hold/point")" = reserve ] || fail "the report read the turn record a second time"
  pass "a report delayed past a turn change reserves nothing, and both alerts stay queued"
}

# The same report with one fact changed: no turn change while it is held. It
# reserves its own alert under g1, saves once and covers it, and g1's
# acknowledgement clears it once.
test_a_report_without_a_turn_change_reserves_its_own_alert() {
  local dir out rc=0 id sum
  dir=$(make_case no-turn-change)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  sum=$(row_sum "$dir" 1)
  start_held_report "$dir" g1 "handled the alert"
  finish_held_report "$dir"
  out=$(cat "$dir/report.out")
  expect_code 0 "$REPORT_RC" "a report with no turn change must succeed: $out"
  id=$(id_of "$out")
  [ -n "$id" ] || fail "the report printed no report id: $out"
  [ "$(index_lines "$dir" reserve | cut -f3,5)" = "$id	alpha" ] || fail "the report was not reserved for alpha: $(cat "$dir/state/.wake-report-index")"
  [ "$(index_lines "$dir" reserve | cut -f9 | cut -d: -f1,2)" = "1:$sum" ] \
    || fail "the report must reserve its own alert by its whole content: $(cat "$dir/state/.wake-report-index")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the report must save exactly one outcome"
  [ "$(index_lines "$dir" cover | cut -f3,5)" = "$id	1:$sum" ] || fail "the report must cover its own alert"
  branch_drain "$dir"
  out=$(branch_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "g1's acknowledgement naming the report must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the reported alert stayed queued: $(queued_seqs "$dir")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the acknowledgement saved a second outcome"
  pass "a report with no turn change reserves, saves and covers its own alert once, and the acknowledgement clears it"
}

# Every missing, unreadable or stale input at entry refuses before anything is
# reserved or saved, and the alert stays queued: no grant in the launch, a
# turn record that is missing, a symlink, a directory or unreadable, a launch
# turn that is not the record's, and a launch grant that is not the record's.
test_report_entry_refuses_a_missing_or_unreadable_turn() {
  local dir out rc grant turn
  dir=$(make_case entry-refusals)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  grant=$(turn_grant "$dir")
  turn="$dir/state/.supervision-host-turn"
  cp "$turn" "$dir/turn.saved"

  entry() {  # <expect-what> <env-assignments...>
    local what=$1
    shift
    rc=0
    out=$(env FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$@" \
      "$REPORT" --task alpha --verdict routine --summary "entry refused" 2>&1) || rc=$?
    expect_code 3 "$rc" "$what must refuse: $out"
    expect_nothing_recorded "$dir" 1 "$what"
  }

  entry "a launch with no grant" FM_BRANCH_REPORT_TURN=g1.1
  entry "a launch with an empty grant" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT=
  entry "a launch turn that is not the record's" FM_BRANCH_REPORT_TURN=g1.2 FM_BRANCH_REPORT_GRANT="$grant"
  entry "a launch grant that is not the record's" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="g1.0123456789abcdef0123456789abcdef.1-1"
  rm -f "$turn"
  entry "a missing turn record" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$grant"
  ln -s "$dir/turn.saved" "$turn"
  entry "a turn record that is a symlink" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$grant"
  rm -f "$turn"
  mkdir "$turn"
  entry "a turn record that is a directory" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$grant"
  rmdir "$turn"
  cp "$dir/turn.saved" "$turn"
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$turn"
    entry "an unreadable turn record" FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$grant"
    chmod 600 "$turn"
  fi
  # Changed fact: the launch matches the readable record, and the report saves.
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$grant" \
    "$REPORT" --task alpha --verdict routine --summary "entry accepted" 2>&1) || rc=$?
  expect_code 0 "$rc" "a report whose launch matches its turn record must save: $out"
  [ "$(store_rows "$dir")" = 1 ] || fail "the accepted report did not save exactly one outcome"
  pass "a report refuses at entry, reserving and saving nothing, when its grant or turn record is missing, unreadable or stale"
}

# A report held at its reserve and killed there reserves nothing, saves
# nothing and leaves the alert queued; a later report under the same live
# grant still reserves and saves once.
test_report_entry_killed_while_blocked_saves_nothing() {
  local dir out rc=0 held
  dir=$(make_case entry-killed)
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  start_held_report "$dir" g1 "killed while held"
  held=$(cat "$dir/hold/held")
  kill -KILL "$REPORT_PID" 2>/dev/null
  kill -KILL "$held" 2>/dev/null
  wait "$REPORT_PID" 2>/dev/null || true
  expect_nothing_recorded "$dir" 1 "a report killed while held at its reserve"
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=g1.1 FM_BRANCH_REPORT_GRANT="$(turn_grant "$dir")" \
    "$REPORT" --task alpha --verdict routine --summary "reported after the kill" 2>&1) || rc=$?
  expect_code 0 "$rc" "a report after the killed one must save: $out"
  [ "$(store_rows "$dir")" = 1 ] || fail "the later report did not save exactly one outcome"
  [ "$(index_lines "$dir" reserve | wc -l | tr -d ' ')" = 1 ] || fail "the killed report left a reservation behind"
  pass "a report killed while held at its reserve reserves and saves nothing, and the alert stays queued"
}


# Seam 2: reserve. Each refusal prints no id, writes nothing to the index, and
# leaves the alert queued; each changed-fact case reserves.

# Run the grant script's reserve for alpha's branch launch; stdout is what it
# printed, stderr goes to reserve.err. Returns its exit status.
reserve_as() {  # <dir> <token> [<seq>...]
  local dir=$1 token=$2
  shift 2
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1 "$@" \
    2> "$dir/reserve.err"
}

index_bytes() {  # <dir>
  if [ -d "$1/state/.wake-report-index" ]; then echo directory
  elif [ -e "$1/state/.wake-report-index" ]; then cksum < "$1/state/.wake-report-index"
  else echo absent; fi
}

# A reserve that must refuse: exit <code>, no id printed, the index unchanged,
# nothing saved and alpha's alert still queued.
expect_reserve_refused() {  # <dir> <code> <what> <token> [<seq>...]
  local dir=$1 code=$2 what=$3 token=$4 before out rc=0
  shift 4
  before=$(index_bytes "$dir")
  out=$(reserve_as "$dir" "$token" "$@") || rc=$?
  expect_code "$code" "$rc" "$what: $out $(cat "$dir/reserve.err")"
  [ -z "$out" ] || fail "$what: an id was printed: $out"
  [ "$(index_bytes "$dir")" = "$before" ] || fail "$what: the index changed: $(cat "$dir/state/.wake-report-index")"
  [ "$(store_rows "$dir")" = 0 ] || fail "$what: an outcome was saved"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "$what: the queue changed: $(queued_seqs "$dir")"
}

# One alert for alpha, queued at sequence 1.
alpha_case() {  # <name>
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal alpha.status "signal: alpha" || fail "append failed"
  printf '%s\n' "$dir"
}

test_reserve_refuses_without_a_live_grant() {
  local dir token out rc=0
  # No grant at all: a token in the right shape names nothing live.
  dir=$(alpha_case reserve-no-grant)
  expect_reserve_refused "$dir" 1 "a reserve with no grant" g1.0123456789abcdef0123456789abcdef.1-1

  # The grant was released.
  dir=$(alpha_case reserve-released)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  expect_reserve_refused "$dir" 1 "a reserve under a released grant" "$token"

  # The grant was superseded by a republish mapping the row to another task.
  dir=$(alpha_case reserve-superseded)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "fixture: the republish failed"
  [ "$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" token g1)" != "$token" ] || fail "fixture: the republish kept the token"
  expect_reserve_refused "$dir" 1 "a reserve under a superseded grant" "$token"

  # A token from another generation: g1's, after g2 granted the same alert.
  dir=$(alpha_case reserve-other-generation)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  grant_turn "$dir" g2 alpha 0 1=alpha
  [ "$(turn_grant "$dir")" != "$token" ] || fail "fixture: the next generation reused the token"
  expect_reserve_refused "$dir" 1 "a reserve under another generation's token" "$token"

  # Changed fact: the same reserve under g2's live token reserves the alert.
  out=$(reserve_as "$dir" "$(turn_grant "$dir")") || rc=$?
  expect_code 0 "$rc" "a reserve under the live token must succeed: $(cat "$dir/reserve.err")"
  [ "${out#* }" = 1 ] || fail "the live reserve must name row 1: $out"
  [ "$(index_lines "$dir" reserve | wc -l | tr -d ' ')" = 1 ] || fail "the live reserve must write one reservation"
  pass "reserve mints no id under a missing, released, superseded or other generation's grant, and reserves under the live one"
}

test_reserve_refuses_a_row_whose_content_or_task_differs() {
  local dir token out rc=0 sum
  # The queued row was rewritten under the same sequence after the grant.
  dir=$(alpha_case reserve-content-changed)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  if ! { awk -F '\t' 'BEGIN { OFS = "\t" } $2 == 1 { $5 = "signal: alpha, rewritten" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" && mv "$dir/queue.new" "$dir/state/.wake-queue"; }; then fail "fixture: rewriting the row failed"; fi
  expect_reserve_refused "$dir" 4 "a reserve naming a rewritten row" "$token" 1
  assert_contains "$(cat "$dir/reserve.err")" "content changed" "the refusal must say the row changed"
  expect_reserve_refused "$dir" 4 "a reserve choosing a rewritten row" "$token"

  # The grant maps the row to beta: alpha's report may not take it.
  dir=$(alpha_case reserve-other-task)
  grant_turn "$dir" g1 alpha 0 1=beta
  token=$(turn_grant "$dir")
  expect_reserve_refused "$dir" 4 "a reserve naming a row mapped to beta" "$token" 1
  assert_contains "$(cat "$dir/reserve.err")" "belongs to beta" "the refusal must name the row's task"
  expect_reserve_refused "$dir" 4 "a reserve choosing with no alpha row" "$token"

  # An unscoped grant lets a report take only rows that name no task.
  dir=$(alpha_case reserve-unscoped-other-task)
  grant_turn "$dir" g1 alpha 1 --unscoped 1=beta
  expect_reserve_refused "$dir" 4 "an unscoped reserve naming beta's row" "$(turn_grant "$dir")" 1

  # Changed fact: the row untouched and mapped to alpha is reserved with its
  # whole checksum and its task now.
  dir=$(alpha_case reserve-row-matches)
  grant_turn "$dir" g1 alpha 0 1=alpha
  sum=$(row_sum "$dir" 1)
  out=$(reserve_as "$dir" "$(turn_grant "$dir")" 1) || rc=$?
  expect_code 0 "$rc" "a reserve naming the granted row must succeed: $(cat "$dir/reserve.err")"
  [ "$(index_lines "$dir" reserve | awk -F '\t' '{ print $9 }')" = "1:$sum:alpha" ] \
    || fail "the reservation must record the row's checksum and task: $(index_lines "$dir" reserve)"
  # And in an unscoped grant, a row that names no task.
  dir=$(alpha_case reserve-unscoped-free)
  grant_turn "$dir" g1 alpha 1 --unscoped 1
  rc=0
  out=$(reserve_as "$dir" "$(turn_grant "$dir")" 1) || rc=$?
  expect_code 0 "$rc" "an unscoped reserve of a row naming no task must succeed: $(cat "$dir/reserve.err")"
  [ "$(index_lines "$dir" reserve | awk -F '\t' '{ print $9 }')" = "1:$(row_sum "$dir" 1):-" ] \
    || fail "the unscoped reservation must record the row with no task: $(index_lines "$dir" reserve)"
  pass "reserve refuses a row whose content changed or that the grant maps to another task, and reserves the granted row whole"
}

# A 16-byte id source: od turns 16 copies of <char> into its hex id.
id_source() {  # <file> <char>
  printf '%16s' '' | tr ' ' "$2" > "$1"
}

# The id od prints for an id_source file of <hex pair> bytes.
id_of_source() {  # <hex pair>
  printf '%16s' '' | sed "s/ /$1/g"
}

test_reserve_index_write_failure_gives_no_id() {
  local dir token out rc=0 id
  id=$(id_of_source 41)
  # The index exists but cannot be written.
  dir=$(alpha_case reserve-index-readonly)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  id_source "$dir/id" A
  : > "$dir/state/.wake-report-index"
  chmod 0444 "$dir/state/.wake-report-index"
  if [ -w "$dir/state/.wake-report-index" ]; then
    echo "# skip: a read-only file is still writable here (running as root); the directory case still runs" >&2
  else
    FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id" expect_reserve_refused "$dir" 1 "a reserve whose index cannot be written" "$token" 1
    assert_contains "$(cat "$dir/reserve.err")" "could not be written" "the refusal must say the index could not be written"
  fi
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "saved without a reservation" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a save of an id the index never recorded must refuse: $out"
  [ "$(store_rows "$dir")" = 0 ] || fail "a save with no reservation stored an outcome"
  chmod 0600 "$dir/state/.wake-report-index"

  # The index is a directory.
  dir=$(alpha_case reserve-index-directory)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  id_source "$dir/id" A
  rm -f "$dir/state/.wake-report-index"
  mkdir "$dir/state/.wake-report-index"
  FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id" expect_reserve_refused "$dir" 1 "a reserve whose index is a directory" "$token" 1
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "saved without a reservation" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a save beside an index that is a directory must refuse: $out"
  [ "$(store_rows "$dir")" = 0 ] || fail "a save beside an index that is a directory stored an outcome"

  # Changed fact: a writable index records the reservation, and its id saves.
  dir=$(alpha_case reserve-index-writable)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id_source "$dir/id" A
  rc=0
  out=$(FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id" reserve_as "$dir" "$(turn_grant "$dir")" 1) || rc=$?
  expect_code 0 "$rc" "a reserve with a writable index must succeed: $(cat "$dir/reserve.err")"
  [ "$out" = "$id 1" ] || fail "the reserve must print its id and row: $out"
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" save "$id" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "saved under its reservation" 2>&1) || rc=$?
  expect_code 0 "$rc" "the reserved id must save: $out"
  [ "$(store_rows "$dir")" = 1 ] || fail "the reserved id did not save exactly one outcome"
  pass "reserve gives no id when the index cannot be written, and a save of that id refuses"
}

test_reserve_refuses_an_id_already_in_the_index() {
  local dir token out rc=0 first second before
  first=$(id_of_source 41)
  second=$(id_of_source 42)
  dir=$(make_case reserve-duplicate-id)
  append_wake "$dir/state" signal alpha-1.status "signal: alpha 1" || fail "append failed"
  append_wake "$dir/state" signal alpha-2.status "signal: alpha 2" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha 2=alpha
  token=$(turn_grant "$dir")
  id_source "$dir/id-a" A
  id_source "$dir/id-b" B
  out=$(FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id-a" reserve_as "$dir" "$token" 1) \
    || fail "fixture: the first reserve failed: $(cat "$dir/reserve.err")"
  [ "$out" = "$first 1" ] || fail "fixture: the first reserve printed $out"

  # The source yields the same id again: refused, nothing appended.
  before=$(index_bytes "$dir")
  out=$(FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id-a" reserve_as "$dir" "$token" 2) || rc=$?
  expect_code 1 "$rc" "a reserve minting an id already in the index must refuse: $out"
  [ -z "$out" ] || fail "a duplicate id was printed: $out"
  [ "$(index_bytes "$dir")" = "$before" ] || fail "a duplicate id appended to the index: $(cat "$dir/state/.wake-report-index")"
  assert_contains "$(cat "$dir/reserve.err")" "already in the report index" "the refusal must say the id is taken"
  [ "$(queued_seqs "$dir")" = "1 2" ] || fail "the queue changed: $(queued_seqs "$dir")"

  # Changed fact: a fresh id reserves the second alert.
  rc=0
  out=$(FM_TEST_MODE=1 FM_WAKE_REPORT_ID_SOURCE="$dir/id-b" reserve_as "$dir" "$token" 2) || rc=$?
  expect_code 0 "$rc" "a reserve with a fresh id must succeed: $(cat "$dir/reserve.err")"
  [ "$out" = "$second 2" ] || fail "the fresh reserve printed $out"
  [ "$(index_lines "$dir" reserve | wc -l | tr -d ' ')" = 2 ] || fail "expected two reservations"
  pass "reserve refuses an id already in the index and appends nothing; a fresh id reserves"
}

test_reserve_killed_while_waiting_for_the_lock_writes_nothing() {
  local dir token holder reserve_pid out rc=0
  dir=$(alpha_case reserve-killed-at-lock)
  grant_turn "$dir" g1 alpha 0 1=alpha
  token=$(turn_grant "$dir")
  (
    # shellcheck disable=SC2030,SC2031 # This holder's own STATE only.
    export STATE="$dir/state"
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$dir/state/.wake-queue.lock" || exit 1
    : > "$dir/queue-held"
    # Bounded, so a failed assertion cannot strand this holder.
    for _ in $(seq 600); do [ ! -e "$dir/queue-release" ] || break; sleep 0.1; done
    fm_lock_release "$dir/state/.wake-queue.lock"
  ) &
  holder=$!
  until [ -e "$dir/queue-held" ]; do
    kill -0 "$holder" 2>/dev/null || fail "could not hold the wake-queue lock"
    sleep 0.1
  done
  # The grant script itself in the background, so the kill reaches it.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1 1 \
    > "$dir/reserve.out" 2> "$dir/reserve.err" &
  reserve_pid=$!
  sleep 1
  kill -0 "$reserve_pid" 2>/dev/null || fail "the reserve did not wait for the grant lock: $(cat "$dir/reserve.out" "$dir/reserve.err")"
  kill -KILL "$reserve_pid" 2>/dev/null
  wait "$reserve_pid" 2>/dev/null || true
  : > "$dir/queue-release"
  wait "$holder" || fail "could not release the wake-queue lock"
  [ ! -s "$dir/reserve.out" ] || fail "the killed reserve printed an id: $(cat "$dir/reserve.out")"
  expect_nothing_recorded "$dir" 1 "a reserve killed while waiting for the grant lock"

  # Changed fact: once the lock is free the same reserve records its alert.
  out=$(reserve_as "$dir" "$token" 1) || rc=$?
  expect_code 0 "$rc" "a reserve after the lock is free must succeed: $(cat "$dir/reserve.err")"
  [ "$(index_lines "$dir" reserve | wc -l | tr -d ' ')" = 1 ] || fail "expected exactly one reservation"
  pass "a reserve killed while it waits for the grant lock writes nothing; the next reserve records its alert"
}

# --- Seam 3: save ---

# A copy of bin/ whose outcome store runs FM_TEST_BEFORE_APPEND before, and
# FM_TEST_AFTER_APPEND after, the real append (each evaluated in the store
# command's own shell, so $$ there is the store command). FM_TEST_APPEND_FAIL=1
# makes the append fail without writing. The grant script in the copy calls
# this store, since it runs the store beside itself.
store_bin() {
  local bin="$TMP_ROOT/store-bin"
  if [ ! -d "$bin" ]; then
    cp -R "$ROOT/bin" "$bin" || fail "fixture: could not copy bin/"
    mv "$bin/fm-branch-outcome.sh" "$bin/fm-branch-outcome.real.sh"
    cat > "$bin/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
hook=
[ "${1:-}" != append ] || hook=1
[ -z "$hook" ] || [ -z "${FM_TEST_BEFORE_APPEND:-}" ] || eval "$FM_TEST_BEFORE_APPEND" >&2
[ -z "$hook" ] || [ "${FM_TEST_APPEND_FAIL:-}" != 1 ] || { echo "store stand-in: append failed" >&2; exit 1; }
"${BASH_SOURCE[0]%/*}/fm-branch-outcome.real.sh" "$@"
rc=$?
[ -z "$hook" ] || [ -z "${FM_TEST_AFTER_APPEND:-}" ] || eval "$FM_TEST_AFTER_APPEND" >&2
exit "$rc"
SH
    chmod +x "$bin/fm-branch-outcome.sh"
  fi
  printf '%s\n' "$bin"
}

# A hook body that records the store command's pid in <dir>/held and waits
# for <dir>/go (bounded, so a failed assertion cannot strand it).
hold_hook() {  # <dir>
  # shellcheck disable=SC2016 # Hook source, expanded when the store runs it.
  printf 'echo $$ > %q/held.tmp && mv %q/held.tmp %q/held; n=0; while [ ! -e %q/go ]; do sleep 0.1; n=$((n + 1)); [ "$n" -lt 1200 ] || exit 1; done' \
    "$1" "$1" "$1" "$1"
}

wait_held() {  # <dir> <pid-to-watch> <what>
  local n=0
  while [ ! -s "$1/held" ]; do
    kill -0 "$2" 2>/dev/null || fail "fixture: $3 ended before it was held"
    sleep 0.1
    n=$((n + 1))
    [ "$n" -lt 600 ] || fail "fixture: $3 was never held"
  done
}

# Start the copy's grant script save for alpha's <id> in the background with
# the store hook <var>=<body>; SAVE_PID is the grant script process itself.
save_bg() {  # <dir> <bin> <hook-var> <hook-body> <id>
  env FM_STATE_OVERRIDE="$1/state" "$3=$4" "$2/fm-wake-grant.sh" save "$5" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "saved under its reservation" > "$1/save.out" 2> "$1/save.err" &
  SAVE_PID=$!
}

# Reserve alpha's alert 1 under the turn record's grant; prints the id.
reserve_alpha() {  # <dir>
  local out
  out=$(reserve_as "$1" "$(turn_grant "$1")" 1) || fail "fixture: reserve failed: $(cat "$1/reserve.err")"
  printf '%s\n' "${out%% *}"
}

# Run the grant script's save for <id>; stdout is what it printed, stderr goes
# to save.err. GRANT_SCRIPT may name another copy of the grant script.
save_as() {  # <dir> <id> <actor> <launch> <task> [<summary>]
  FM_STATE_OVERRIDE="$1/state" "${GRANT_SCRIPT:-$GRANT}" save "$2" --actor "$3" --launch "$4" -- \
    --task "$5" --verdict routine --summary "${6:-saved under its reservation}" 2> "$1/save.err"
}

# A save that must refuse: exit 1, nothing new in the store, no saved line
# added, alpha's alert still queued.
expect_save_refused() {  # <dir> <what> <id> <actor> <launch> <task>
  local dir=$1 what=$2 before_store before_saved out rc=0
  shift 2
  before_store=$(store_rows "$dir")
  before_saved=$(index_lines "$dir" saved | wc -l | tr -d ' ')
  out=$(save_as "$dir" "$@") || rc=$?
  expect_code 1 "$rc" "$what: $out $(cat "$dir/save.err")"
  [ "$(store_rows "$dir")" = "$before_store" ] || fail "$what: an outcome was saved: $(cat "$dir/state/branch-outcomes.jsonl")"
  [ "$(index_lines "$dir" saved | wc -l | tr -d ' ')" = "$before_saved" ] || fail "$what: a saved line was added: $(cat "$dir/state/.wake-report-index")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "$what: the queue changed: $(queued_seqs "$dir")"
}

index_kind_of() {  # <dir> <kind> <id>
  index_lines "$1" "$2" | awk -F '\t' -v id="$3" '$3 == id'
}

# The line number in the index of the first <kind> line for <id> (0: none).
index_pos() {  # <dir> <kind> <id>
  awk -F '\t' -v k="$2" -v id="$3" '$1 == "fm-wake-report-v1" && $2 == k && $3 == id { print NR; f = 1; exit } END { if (!f) print 0 }' \
    "$1/state/.wake-report-index"
}

test_save_refuses_an_unknown_or_not_live_reservation() {
  local dir id out rc=0
  dir=$(alpha_case save-not-live)
  grant_turn "$dir" g1 alpha 0 1=alpha
  # An id the index never recorded.
  expect_save_refused "$dir" "a save of an unknown id" "$(id_of_source 4c)" branch g1.1 alpha
  assert_contains "$(cat "$dir/save.err")" "has no reservation" "the refusal must say the id has no reservation"
  id=$(reserve_alpha "$dir")
  # Another actor, launch or task than the reservation names.
  expect_save_refused "$dir" "a save under another actor" "$id" main g1.1 alpha
  expect_save_refused "$dir" "a save under another launch" "$id" branch g1.2 alpha
  expect_save_refused "$dir" "a save for another task" "$id" branch g1.1 beta
  assert_contains "$(cat "$dir/save.err")" "reserved for alpha" "the refusal must name the reserved task"
  # Changed fact: the reservation's own actor, launch and task save once.
  rc=0
  out=$(save_as "$dir" "$id" branch g1.1 alpha) || rc=$?
  expect_code 0 "$rc" "the reservation's own save must succeed: $(cat "$dir/save.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the save did not store exactly one outcome"
  [ "$(index_kind_of "$dir" saved "$id" | cut -f4)" = "$out" ] || fail "the saved line must name outcome $out: $(cat "$dir/state/.wake-report-index")"
  # A second save of the same id is refused: it is already saved.
  rc=0
  out=$(save_as "$dir" "$id" branch g1.1 alpha "again") || rc=$?
  expect_code 1 "$rc" "a second save of one report must refuse: $out"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second save stored another outcome"

  # The grant was released after the reservation.
  dir=$(alpha_case save-after-release)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  expect_save_refused "$dir" "a save after its grant was released" "$id" branch g1.1 alpha
  assert_contains "$(cat "$dir/save.err")" "no longer current" "the refusal must say the grant is no longer current"
  [ -n "$(index_kind_of "$dir" retired "$id")" ] || fail "the release did not retire the reservation"

  # The grant was superseded by a republish mapping the row to beta.
  dir=$(alpha_case save-after-supersede)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "fixture: republish failed"
  [ -n "$(index_kind_of "$dir" superseded "$id")" ] || fail "the republish did not supersede the reservation: $(cat "$dir/state/.wake-report-index")"
  expect_save_refused "$dir" "a save after its grant was superseded" "$id" branch g1.1 alpha
  assert_contains "$(cat "$dir/save.err")" "no longer current" "the refusal must say the grant is no longer current"

  # The grant was replaced by a later generation's (activated and published).
  dir=$(alpha_case save-after-activate)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  grant_turn "$dir" g2 alpha 0 1=alpha
  expect_save_refused "$dir" "a save after a later generation's grant was activated" "$id" branch g1.1 alpha
  pass "save refuses an unknown id, another actor, launch or task, an ended or superseded grant, and a second save; the reservation's own save stores once"
}

test_save_refuses_when_the_grant_lock_is_held_past_its_wait() {
  local dir id holder out rc=0 started took
  dir=$(alpha_case save-lock-busy)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  (
    # shellcheck disable=SC2030,SC2031 # This holder's own STATE only.
    export STATE="$dir/state"
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$dir/state/.wake-queue.lock" || exit 1
    : > "$dir/queue-held"
    for _ in $(seq 600); do [ ! -e "$dir/queue-release" ] || break; sleep 0.1; done
    fm_lock_release "$dir/state/.wake-queue.lock"
  ) &
  holder=$!
  until [ -e "$dir/queue-held" ]; do
    kill -0 "$holder" 2>/dev/null || fail "could not hold the wake-queue lock"
    sleep 0.1
  done
  started=$(date +%s)
  FM_WAKE_REPORT_SAVE_LOCK_TIMEOUT=2 expect_save_refused "$dir" "a save while the grant lock stays busy" "$id" branch g1.1 alpha
  took=$(( $(date +%s) - started ))
  assert_contains "$(cat "$dir/save.err")" "stayed busy for 2s" "the refusal must say the grant stayed busy"
  [ "$took" -lt 20 ] || fail "the save waited ${took}s, well past its 2s wait"
  : > "$dir/queue-release"
  wait "$holder" || fail "could not release the wake-queue lock"
  [ -z "$(index_kind_of "$dir" retired "$id")$(index_kind_of "$dir" late "$id")" ] || fail "a refused save closed its reservation"

  # Changed fact: the lock is free, and the same save stores once.
  out=$(FM_WAKE_REPORT_SAVE_LOCK_TIMEOUT=2 save_as "$dir" "$id" branch g1.1 alpha) || rc=$?
  expect_code 0 "$rc" "a save with the grant lock free must succeed: $(cat "$dir/save.err")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the save did not store exactly one outcome"
  pass "a save whose grant lock stays busy past its wait saves nothing; with the lock free it saves once"
}

test_a_grant_ending_waits_for_a_save_in_progress() {
  local dir id bin save_pid release_pid seq rc=0 out
  bin=$(store_bin)
  dir=$(alpha_case grant-end-waits-for-save)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  mkdir -p "$dir/hold"
  # The save holds inside its store append, under the grant lock.
  save_bg "$dir" "$bin" FM_TEST_BEFORE_APPEND "$(hold_hook "$dir/hold")" "$id"
  save_pid=$SAVE_PID
  wait_held "$dir/hold" "$save_pid" "the save"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 2> "$dir/release.err" &
  release_pid=$!
  sleep 1
  kill -0 "$release_pid" 2>/dev/null || fail "the release did not wait for the save in progress: $(cat "$dir/release.err")"
  [ -e "$dir/state/.branch-eligible-rows" ] || fail "the grant ended while a save was in progress"
  [ -z "$(index_kind_of "$dir" retired "$id")" ] || fail "the reservation was retired while its save was in progress"
  : > "$dir/hold/go"
  wait "$save_pid" || fail "the save failed: $(cat "$dir/save.err")"
  wait "$release_pid" || fail "the release failed: $(cat "$dir/release.err")"
  seq=$(cat "$dir/save.out")
  [ ! -e "$dir/state/.branch-eligible-rows" ] || fail "the release did not end the grant after the save"
  [ "$(index_kind_of "$dir" saved "$id" | cut -f4)" = "$seq" ] || fail "the save was not recorded as saved: $(cat "$dir/state/.wake-report-index")"
  [ -z "$(index_kind_of "$dir" late "$id")" ] || fail "a save made while its grant was live was recorded late"
  for kind in retired superseded; do
    [ "$(index_pos "$dir" "$kind" "$id")" = 0 ] || [ "$(index_pos "$dir" "$kind" "$id")" -gt "$(index_pos "$dir" saved "$id")" ] \
      || fail "the $kind line stands before the saved line: $(cat "$dir/state/.wake-report-index")"
  done
  # Replay under the next grant: the alert clears once, by its saved report.
  grant_turn "$dir" g2 alpha 0 1=alpha
  branch_drain "$dir"
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "the saved report must answer the alert under the next grant"
  assert_contains "$ACK_ARGS" "--report $id" "the printed acknowledgement must name the saved report"
  out=$(branch_ack "$dir") || fail "the replayed acknowledgement failed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the replayed acknowledgement left the alert: $(queued_seqs "$dir")"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the alert was not consumed exactly once"
  [ "$(store_rows "$dir")" = 1 ] || fail "the replay stored a second outcome"

  # Changed fact: the release takes the lock first, so the save is refused.
  dir=$(alpha_case grant-end-before-save)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  out=$(GRANT_SCRIPT="$bin/fm-wake-grant.sh" save_as "$dir" "$id" branch g1.1 alpha) || rc=$?
  expect_code 1 "$rc" "a save after the release took the lock must refuse: $out"
  [ "$(store_rows "$dir")" = 0 ] || fail "a save after its grant ended stored an outcome"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert left the queue"
  pass "a grant ending waits for a save in progress, whose saved line stands first and clears its alert once on replay; ended first, the save stores nothing"
}

test_save_store_failure_saves_nothing() {
  local dir id bin save_pid rc out store_pid
  bin=$(store_bin)
  # The store append fails.
  dir=$(alpha_case save-store-fails)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_TEST_APPEND_FAIL=1 GRANT_SCRIPT="$bin/fm-wake-grant.sh" expect_save_refused "$dir" "a save whose store append fails" "$id" branch g1.1 alpha
  branch_drain "$dir"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "a failed save must not read as answering the alert"
  branch_ack "$dir" "$id" > /dev/null || true
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement after a failed save cleared the alert"

  # The store append is held and killed.
  dir=$(alpha_case save-store-killed)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  mkdir -p "$dir/hold"
  save_bg "$dir" "$bin" FM_TEST_BEFORE_APPEND "$(hold_hook "$dir/hold")" "$id"
  save_pid=$SAVE_PID
  wait_held "$dir/hold" "$save_pid" "the save"
  store_pid=$(cat "$dir/hold/held")
  kill -KILL "$store_pid" 2>/dev/null || fail "fixture: could not kill the store append"
  rc=0
  wait "$save_pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "a save whose store append was killed succeeded: $(cat "$dir/save.out")"
  [ "$(store_rows "$dir")" = 0 ] || fail "a killed store append stored an outcome"
  [ -z "$(index_kind_of "$dir" saved "$id")" ] || fail "a killed store append was recorded as saved"
  branch_drain "$dir"
  branch_ack "$dir" "$id" > /dev/null || true
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement after a killed save cleared the alert"

  # Changed fact: the store append works, the save stores once and clears it.
  dir=$(alpha_case save-store-works)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  rc=0
  out=$(GRANT_SCRIPT="$bin/fm-wake-grant.sh" save_as "$dir" "$id" branch g1.1 alpha) || rc=$?
  expect_code 0 "$rc" "a save whose store works must succeed: $(cat "$dir/save.err")"
  branch_drain "$dir"
  branch_ack "$dir" "$id" > /dev/null || fail "the acknowledgement of a saved report failed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "the acknowledgement of a saved report left the alert"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected exactly one outcome"
  pass "a store append that fails or is killed saves nothing and its alert stays queued; a working store saves once"
}

test_a_lost_saved_mark_is_found_by_id() {
  local dir id bin save_pid store_pid seq bound out
  bin=$(store_bin)
  dir=$(alpha_case lost-saved-mark)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  mkdir -p "$dir/hold"
  # The save is killed after its store append and before its saved line.
  save_bg "$dir" "$bin" FM_TEST_AFTER_APPEND "$(hold_hook "$dir/hold")" "$id"
  save_pid=$SAVE_PID
  wait_held "$dir/hold" "$save_pid" "the save"
  store_pid=$(cat "$dir/hold/held")
  kill -KILL "$save_pid" "$store_pid" 2>/dev/null
  wait "$save_pid" 2>/dev/null || true
  [ "$(store_rows "$dir")" = 1 ] || fail "fixture: the store append did not land before the kill"
  [ -z "$(index_kind_of "$dir" saved "$id")" ] || fail "fixture: the saved line was written before the kill"
  seq=$(awk 'NR == 1' "$dir/state/branch-outcomes.jsonl" | jq -r .seq)
  # The next reader under the live grant records it by its id.
  bound=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1) || fail "bound failed after the kill"
  [ "$bound" = "1	$seq	$id" ] || fail "bound must answer row 1 by report $id as outcome $seq: '$bound'"
  [ "$(index_kind_of "$dir" saved "$id" | cut -f4)" = "$seq" ] || fail "the next reader did not record the saved line by id: $(cat "$dir/state/.wake-report-index")"
  branch_drain "$dir"
  assert_contains "$ACK_ARGS" "--report $id" "the printed acknowledgement must name the report found by its id"
  out=$(branch_ack "$dir") || fail "the acknowledgement failed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the alert of a report found by its id was not cleared"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the alert was not consumed exactly once"
  [ "$(index_lines "$dir" saved | wc -l | tr -d ' ')" = 1 ] || fail "expected exactly one saved line"
  [ "$(store_rows "$dir")" = 1 ] || fail "expected exactly one outcome"

  # Changed fact: the grant ended before the save was found (its finisher
  # could not read the store as it ended), so the outcome is late and the
  # alert stays queued as an uncertain report.
  dir=$(alpha_case lost-saved-mark-grant-ended)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  mkdir -p "$dir/hold"
  save_bg "$dir" "$bin" FM_TEST_AFTER_APPEND "$(hold_hook "$dir/hold")" "$id"
  save_pid=$SAVE_PID
  wait_held "$dir/hold" "$save_pid" "the save"
  store_pid=$(cat "$dir/hold/held")
  kill -KILL "$save_pid" "$store_pid" 2>/dev/null
  wait "$save_pid" 2>/dev/null || true
  chmod 0000 "$dir/state/branch-outcomes.jsonl"
  if [ -r "$dir/state/branch-outcomes.jsonl" ]; then
    chmod 0600 "$dir/state/branch-outcomes.jsonl"
    echo "# skip: an unreadable file is still readable here (running as root); the late case is not run" >&2
  else
    FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 2> /dev/null || fail "the grant did not end while its store was unreadable"
    chmod 0600 "$dir/state/branch-outcomes.jsonl"
    [ -n "$(index_kind_of "$dir" retired "$id")" ] || fail "the ended grant did not retire the reservation"
    grant_turn "$dir" g2 alpha 0 1=alpha
    branch_drain "$dir"
    seq=$(awk 'NR == 1' "$dir/state/branch-outcomes.jsonl" | jq -r .seq)
    [ "$(index_kind_of "$dir" late "$id" | cut -f4)" = "$seq" ] || fail "an outcome found after its grant ended was not recorded late: $(cat "$dir/state/.wake-report-index")"
    [ -z "$(index_kind_of "$dir" saved "$id")" ] || fail "an outcome found after its grant ended was recorded saved"
    assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "the alert of a late outcome must show as uncertain"
    assert_not_contains "$ACK_ARGS" "--report $id" "the printed acknowledgement must not name a late report"
    branch_ack "$dir" "$id" > /dev/null || true
    [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement naming a late report cleared the alert"
    [ "$(store_rows "$dir")" = 1 ] || fail "the late outcome must stay in the store"
  fi
  pass "a save killed before its saved line is found by its id under the live grant and clears its alert once; found only after its grant ended, it is late and clears nothing"
}

# Carried from PR 138's test_save_after_retirement_is_kept_and_covers_nothing,
# plus the superseded case: an outcome tagged with a report id that lands
# after the report's grant ended (only possible outside the grant script's
# save) is kept, recorded late, and answers nothing.
test_save_after_retire_is_late_and_clears_nothing() {
  local dir id seq end
  for end in retired superseded; do
    dir=$(alpha_case "late-after-$end")
    grant_turn "$dir" g1 alpha 0 1=alpha
    id=$(reserve_alpha "$dir")
    if [ "$end" = retired ]; then
      FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
    else
      FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "fixture: republish failed"
    fi
    [ -n "$(index_kind_of "$dir" "$end" "$id")" ] || fail "$end: the reservation was not closed: $(cat "$dir/state/.wake-report-index")"
    seq=$(FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-branch-outcome.sh" append --task alpha --verdict routine \
      --summary "late" --report "$id") || fail "fixture: the racing append failed"
    if [ "$end" = retired ]; then grant_turn "$dir" g2 alpha 0 1=alpha; else FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "fixture: republish failed"; write_turn "$dir" g1 alpha 0 1; fi
    branch_drain "$dir"
    [ "$(index_kind_of "$dir" late "$id" | cut -f4)" = "$seq" ] || fail "$end: the late save was not recorded late: $(cat "$dir/state/.wake-report-index")"
    [ -z "$(index_kind_of "$dir" saved "$id")$(index_kind_of "$dir" cover "$id")" ] || fail "$end: a late save was recorded as saved or covering"
    assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "$end: the alert of a late save must stay an uncertain report"
    assert_contains "$(cat "$dir/branch.out")" "saved as outcome $seq after its grant ended" "$end: the uncertain report must name the late outcome"
    assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "$end: a late save must not read as answering the alert"
    branch_ack "$dir" "$id" > /dev/null || true
    [ "$(queued_seqs "$dir")" = 1 ] || fail "$end: an acknowledgement naming a late save cleared the alert"
    [ "$(store_rows "$dir")" = 1 ] || fail "$end: the late outcome must stay in the store"
  done
  pass "a save landing after its reservation was retired or superseded is kept, recorded late, and clears nothing"
}

test_a_grant_still_ends_when_its_finisher_cannot_read_the_store() {
  local dir id rc=0 err
  dir=$(alpha_case finisher-store-unreadable)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-branch-outcome.sh" append --task beta --verdict routine \
    --summary "an unrelated outcome" > /dev/null || fail "fixture: could not create the store"
  chmod 0000 "$dir/state/branch-outcomes.jsonl"
  if [ -r "$dir/state/branch-outcomes.jsonl" ]; then
    chmod 0600 "$dir/state/branch-outcomes.jsonl"
    echo "# skip: an unreadable file is still readable here (running as root); the finisher case is not run" >&2
    pass "a grant still ends when its finisher cannot read the store (skipped as root)"
    return 0
  fi
  err=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 2>&1) || rc=$?
  chmod 0600 "$dir/state/branch-outcomes.jsonl"
  expect_code 0 "$rc" "the grant must end even when its finisher cannot read the store: $err"
  assert_contains "$err" "could not be finished before its grant ended" "the release must say an interrupted report could not be finished"
  [ ! -e "$dir/state/.branch-eligible-rows" ] && [ ! -e "$dir/state/.branch-eligible-row-tasks" ] \
    || fail "the grant files remain after the release"
  [ -n "$(index_kind_of "$dir" retired "$id")" ] || fail "the reservation got no closing line: $(cat "$dir/state/.wake-report-index")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the alert left the queue as its grant ended"
  rc=0
  save_as "$dir" "$id" branch g1.1 alpha > /dev/null || rc=$?
  expect_code 1 "$rc" "a save after the grant ended must refuse"

  # Changed fact: the store is readable and holds the report's outcome (its
  # saved line was lost): the grant ends with the report saved, not retired.
  dir=$(alpha_case finisher-store-readable)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-branch-outcome.sh" append --task alpha --verdict routine \
    --summary "saved, mark lost" --report "$id" > /dev/null || fail "fixture: the tagged append failed"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "the release failed with a readable store"
  [ -n "$(index_kind_of "$dir" saved "$id")" ] || fail "the finisher did not record the saved report before the grant ended"
  [ -z "$(index_kind_of "$dir" retired "$id")" ] || fail "a saved report was retired"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the release removed the alert"
  pass "a grant still ends, retiring its open reservation, when its finisher cannot read the store; with a readable store its saved report is recorded first"
}

# --- Seam 4: one shared cover check for every reader ---

# Reserve, save and cover a report for <task> on <seqs> under the turn
# record's grant (launch <generation>.1); prints the report id.
report_rows() {  # <dir> <generation> <task> <seq>...
  local dir=$1 generation=$2 task=$3 out id
  shift 3
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$(turn_grant "$dir")" --task "$task" --actor branch \
    --launch "$generation.1" "$@" 2> "$dir/reserve.err") || fail "fixture: reserve failed: $(cat "$dir/reserve.err")"
  id=${out%% *}
  save_as "$dir" "$id" branch "$generation.1" "$task" "handled rows $*" > /dev/null \
    || fail "fixture: save failed: $(cat "$dir/save.err")"
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch "$generation.1" 2>&1) \
    || fail "fixture: cover failed: $out"
  [ "$out" = "$*" ] || fail "fixture: report $id must cover rows $*, covered '$out'"
  printf '%s\n' "$id"
}

# One alert whose bytes name no task (key shared.status), granted under g1
# to alpha, whose report on it is reserved, saved and covered under g1; no
# acknowledgement; g1 is released and g2 granted with the row mapped to
# <task2>. REMAP_ID is alpha's report id.
remap_case() {  # <name> <task2>
  local dir
  dir=$(make_case "$1")
  append_wake "$dir/state" signal shared.status "signal: shared" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  REMAP_ID=$(report_rows "$dir" g1 alpha 1)
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  grant_turn "$dir" g2 "$2" 0 "1=$2"
  REMAP_DIR=$dir
}

# Finding 5: the row's bytes are unchanged but its task now is beta, so
# alpha's saved report no longer answers it. The row stays queued and shows
# as an uncertain report naming alpha's saved report; no reader binds it.
test_a_row_that_changed_task_with_unchanged_bytes_stays_queued() {
  local dir id out bound seq
  remap_case changed-task beta
  dir=$REMAP_DIR id=$REMAP_ID
  seq=$(index_kind_of "$dir" saved "$id" | cut -f4)
  branch_drain "$dir"
  out=$(cat "$dir/branch.out")
  assert_not_contains "$out" "REPORTED: row 1" "a row that changed task must not read as answered by the old task's report"
  assert_contains "$out" "UNCERTAIN REPORT: row 1 had a report saved as outcome $seq (report $id) for task alpha" \
    "the row must show as an uncertain report naming alpha's saved report"
  assert_not_contains "$ACK_ARGS" "--report" "the printed acknowledgement must name no report for a row that changed task"
  bound=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g2) || fail "bound failed"
  [ -z "$bound" ] || fail "bound must answer nothing for a row that changed task: '$bound'"
  branch_ack "$dir" > /dev/null || true
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the printed acknowledgement cleared a row that changed task"
  branch_ack "$dir" "$id" > /dev/null || true
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement naming the old task's report cleared a row that changed task"
  [ -z "$(index_lines "$dir" consumed)" ] || fail "a consumed line was written: $(cat "$dir/state/.wake-report-index")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the store changed"
  pass "a row whose task changed with its bytes unchanged stays queued as an uncertain report; no reader binds it to the old task's report"
}

# The same case with one fact changed: g2 maps the row to alpha again, so
# alpha's saved report answers it under the later grant, once.
test_a_row_with_the_same_task_is_covered_once() {
  local dir id out rc=0 bound seq
  remap_case same-task alpha
  dir=$REMAP_DIR id=$REMAP_ID
  seq=$(index_kind_of "$dir" saved "$id" | cut -f4)
  bound=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g2) || fail "bound failed"
  [ "$bound" = "1	$seq	$id" ] || fail "bound must answer row 1 by alpha's report: '$bound'"
  branch_drain "$dir"
  assert_contains "$(cat "$dir/branch.out")" "REPORTED: row 1 is already answered by saved outcome $seq (report $id)" \
    "a row with the same task must read as answered by its saved report"
  assert_contains "$ACK_ARGS" "--report $id" "the printed acknowledgement must name alpha's report"
  out=$(branch_ack "$dir") || rc=$?
  expect_code 0 "$rc" "the printed acknowledgement must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the answered row stayed queued: $(queued_seqs "$dir")"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the row was not consumed exactly once"
  branch_ack "$dir" > /dev/null || true
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "a second acknowledgement consumed again"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"
  pass "a row whose task is unchanged is answered by its saved report under the later grant and cleared once"
}

# Every reader binds nothing while the outcome store cannot be read (mode
# 000, then a FIFO in its place), even with a cover line already in the
# index; the alert stays queued and shows as uncertain. Changed fact: the
# store readable again, the same acknowledgement clears it once.
test_cover_readers_bind_nothing_when_the_store_cannot_be_read() {
  local dir id store out rc bound covers how
  dir=$(alpha_case store-unreadable-readers)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_rows "$dir" g1 alpha 1)
  store="$dir/state/branch-outcomes.jsonl"
  cp "$store" "$dir/store.saved"
  covers=$(index_lines "$dir" cover | wc -l | tr -d ' ')
  for how in mode-000 fifo; do
    if [ "$how" = mode-000 ]; then
      chmod 0000 "$store"
      if [ -r "$store" ]; then
        chmod 0600 "$store"
        echo "# skip: an unreadable file is still readable here (running as root); the mode-000 case is not run" >&2
        continue
      fi
    else
      rm -f "$store"
      mkfifo "$store" || fail "fixture: mkfifo failed"
    fi
    rc=0
    bound=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1 2> /dev/null) || rc=$?
    [ -z "$bound" ] || fail "$how: bound answered a row: '$bound'"
    rc=0
    out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch g1.1 2> /dev/null) || rc=$?
    [ "$rc" -ne 0 ] && [ -z "$out" ] || fail "$how: cover answered '$out' (exit $rc)"
    branch_drain "$dir"
    assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "$how: the presentation read the row as answered"
    assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "$how: the row must show as an uncertain report"
    assert_not_contains "$ACK_ARGS" "--report" "$how: the printed acknowledgement named a report"
    branch_ack "$dir" "$id" > /dev/null || true
    [ "$(queued_seqs "$dir")" = 1 ] || fail "$how: an acknowledgement consumed the row"
    [ -z "$(index_lines "$dir" consumed)" ] || fail "$how: a consumed line was written"
    [ "$(index_lines "$dir" cover | wc -l | tr -d ' ')" = "$covers" ] || fail "$how: a cover line was added"
    rm -f "$store"
    cp "$dir/store.saved" "$store"
  done
  branch_drain "$dir"
  assert_contains "$ACK_ARGS" "--report $id" "with the store readable the acknowledgement must name the report"
  out=$(branch_ack "$dir") || fail "with the store readable the acknowledgement failed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "with the store readable the row stayed queued"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the row was not consumed exactly once"
  pass "while the outcome store cannot be read (unreadable, or a FIFO) no reader binds a row, even with a cover line; readable again, the row clears once"
}

# A row already gone is a no-op for every reader: consumed by its own
# acknowledgement, or removed from the queue by something else before the
# report covers it.
test_cover_of_a_row_already_gone_is_a_no_op() {
  local dir id out rc ack covers before
  dir=$(alpha_case row-gone-consumed)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(report_rows "$dir" g1 alpha 1)
  branch_drain "$dir"
  ack=$ACK_ARGS
  branch_ack "$dir" > /dev/null || fail "the acknowledgement failed"
  [ -z "$(queued_seqs "$dir")" ] || fail "fixture: the row was not consumed"
  before=$(index_bytes "$dir")
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch g1.1 2>&1) || rc=$?
  expect_code 0 "$rc" "cover of a consumed row must succeed: $out"
  [ -z "$out" ] || fail "cover answered a consumed row: '$out'"
  # The acknowledgement left the grant no rows, so bound may refuse; either
  # way it answers nothing.
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1 2> /dev/null) || true
  [ -z "$out" ] || fail "bound answered a consumed row: '$out'"
  [ "$(index_bytes "$dir")" = "$before" ] || fail "a reader wrote to the index for a consumed row: $(cat "$dir/state/.wake-report-index")"
  ACK_ARGS=$ack
  branch_ack "$dir" > /dev/null || true
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "a repeated acknowledgement consumed again"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"

  # Removed by something else after the save, before the cover.
  dir=$(alpha_case row-gone-removed)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  save_as "$dir" "$id" branch g1.1 alpha > /dev/null || fail "fixture: save failed: $(cat "$dir/save.err")"
  : > "$dir/state/.wake-queue"
  covers=$(index_lines "$dir" cover | wc -l | tr -d ' ')
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch g1.1 2>&1) || rc=$?
  expect_code 0 "$rc" "cover of a removed row must succeed: $out"
  [ -z "$out" ] || fail "cover answered a removed row: '$out'"
  [ "$(index_lines "$dir" cover | wc -l | tr -d ' ')" = "$covers" ] || fail "a cover line was added for a removed row"
  [ -z "$(queued_seqs "$dir")" ] || fail "the removed row came back"
  pass "a row already consumed or removed is a no-op: cover and bound answer nothing, the index is unchanged, and nothing is consumed again"
}

# One fixture, four alerts for alpha, each with its own saved report: row 1
# answered; row 2's bytes changed; row 3 now maps to beta; row 4's outcome is
# missing from the store (restored from before its save). The bound and
# cover commands, the drain's presentation and printed ids, reserve's replay
# test and the acknowledgement all give the same answer: row 1 only.
test_every_reader_uses_the_shared_check() {
  local dir id1 id2 id3 id4 out rc bound ids
  dir=$(make_case every-reader)
  append_wake "$dir/state" signal one.status "signal: one" || fail "append failed"
  append_wake "$dir/state" signal two.status "signal: two" || fail "append failed"
  append_wake "$dir/state" signal three.status "signal: three" || fail "append failed"
  append_wake "$dir/state" signal four.status "signal: four" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha 2=alpha 3=alpha 4=alpha
  id1=$(report_rows "$dir" g1 alpha 1)
  id2=$(report_rows "$dir" g1 alpha 2)
  id3=$(report_rows "$dir" g1 alpha 3)
  cp "$dir/state/branch-outcomes.jsonl" "$dir/store.before4"
  id4=$(report_rows "$dir" g1 alpha 4)
  # Row 4: the store as a restore leaves it, without report 4's outcome.
  cp "$dir/store.before4" "$dir/state/branch-outcomes.jsonl"
  # Row 3: republished to beta (a new record and token; the saved reports
  # stay saved).
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha 2=alpha 3=beta 4=alpha || fail "fixture: republish failed"
  write_turn "$dir" g1 alpha 0 "1 2 3 4"
  # Row 2: its bytes rewritten under the same sequence.
  if ! { awk -F '\t' 'BEGIN { OFS = "\t" } $2 == 2 { $5 = "signal: two, rewritten" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" && mv "$dir/queue.new" "$dir/state/.wake-queue"; }; then fail "fixture: rewriting row 2 failed"; fi
  for id in "$id2" "$id3" "$id4"; do
    index_lines "$dir" cover | awk -F '\t' -v id="$id" '$3 == id { f = 1 } END { exit !f }' \
      || fail "fixture: report $id has no cover line from before its row changed"
  done

  # R6: bound.
  bound=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" bound g1) || fail "bound failed"
  [ "$(printf '%s\n' "$bound" | cut -f1,3)" = "1	$id1" ] || fail "bound must answer row 1 by report 1 only: '$bound'"
  # R5: cover.
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id1" --actor branch --launch g1.1) || fail "cover of report 1 failed"
  [ "$out" = 1 ] || fail "cover of report 1 must answer row 1: '$out'"
  for id in "$id2" "$id3" "$id4"; do
    rc=0
    out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" cover "$id" --actor branch --launch g1.1 2> /dev/null) || rc=$?
    [ -z "$out" ] || fail "cover of report $id answered '$out' (exit $rc)"
  done
  # R3 and R2: the drain's presentation and the ids it prints.
  branch_drain "$dir"
  out=$(cat "$dir/branch.out")
  assert_contains "$out" "REPORTED: row 1 is already answered by saved outcome $(index_kind_of "$dir" saved "$id1" | cut -f4) (report $id1)" "the presentation must read row 1 as answered"
  for id in 2 3 4; do
    assert_not_contains "$out" "REPORTED: row $id " "the presentation read row $id as answered"
  done
  assert_contains "$out" "UNCERTAIN REPORT: row 3 had a report saved as outcome $(index_kind_of "$dir" saved "$id3" | cut -f4) (report $id3) for task alpha" "row 3 must show its saved report as uncertain"
  assert_contains "$out" "UNCERTAIN REPORT: row 4 had a report saved as outcome $(index_kind_of "$dir" saved "$id4" | cut -f4) (report $id4) for task alpha" "row 4 must show its saved report as uncertain"
  ids=$(printf '%s\n' "$ACK_ARGS" | grep -o -- '--report [0-9a-f]*' | tr '\n' ' ')
  [ "$ids" = "--report $id1 " ] || fail "the printed acknowledgement must name report 1 only: '$ACK_ARGS'"
  # R7: reserve's replay test (row 1 was answered under the token before the
  # republish) and row 4, which no report answers, still reservable.
  rc=0
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$(turn_grant "$dir")" --task alpha --actor branch --launch g1.1 1 \
    2> "$dir/reserve.err") || rc=$?
  expect_code 4 "$rc" "reserve must refuse row 1 as already reported: $out $(cat "$dir/reserve.err")"
  assert_contains "$(cat "$dir/reserve.err")" "row 1 is already reported as outcome $(index_kind_of "$dir" saved "$id1" | cut -f4)" "reserve must name row 1's report"
  out=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$(turn_grant "$dir")" --task alpha --actor branch --launch g1.1 4 \
    2> "$dir/reserve.err") || fail "reserve must take row 4, which no report answers: $(cat "$dir/reserve.err")"
  [ "${out#* }" = 4 ] || fail "reserve must name row 4: '$out'"
  # R1: the acknowledgement naming all four reports.
  # It says rows 2-4 stay queued (and exits non-zero for them) whatever it
  # consumed.
  branch_ack "$dir" "$id2" "$id3" "$id4" > /dev/null || true
  assert_contains "$(cat "$dir/ack.err")" "row(s) 2 3 4 have no saved report" "the acknowledgement must say rows 2-4 stay queued"
  [ "$(queued_seqs "$dir")" = "2 3 4" ] || fail "the acknowledgement must consume row 1 only: $(queued_seqs "$dir")"
  [ "$(index_lines "$dir" consumed | cut -f3)" = "$id1" ] || fail "exactly one consumed line, for report 1: $(index_lines "$dir" consumed)"
  pass "bound, cover, the drain's presentation and printed ids, reserve's replay test and the acknowledgement all answer row 1 only"
}


# --- Seam 5: the acknowledgement confirms the outcome is in the store ---

# One alert for alpha under g1, whose report on it is reserved, saved and
# covered; then the branch drain. ACK_ID is the report id.
acked_case() {  # <name>
  ACK_DIR=$(alpha_case "$1")
  grant_turn "$ACK_DIR" g1 alpha 0 1=alpha
  ACK_ID=$(report_rows "$ACK_DIR" g1 alpha 1)
}

# Finding 7: alpha's report is saved and covered, then the outcome store is
# put back as a restore from before the save leaves it (there was none), so
# the index's saved and cover lines are ahead of the store. The drain's own
# acknowledgement, and one naming alpha's report, consume nothing; the row
# shows as an uncertain report.
test_an_index_ahead_of_the_store_consumes_nothing() {
  local dir id out rc=0
  acked_case index-ahead
  dir=$ACK_DIR id=$ACK_ID
  [ -n "$(index_kind_of "$dir" saved "$id")" ] && [ -n "$(index_kind_of "$dir" cover "$id")" ] \
    || fail "fixture: the report must have saved and cover lines"
  mv "$dir/state/branch-outcomes.jsonl" "$dir/store.after-save"
  branch_drain "$dir"
  out=$(branch_ack "$dir" "$id") || rc=$?
  [ "$(queued_seqs "$dir")" = 1 ] || fail "an acknowledgement consumed a row whose outcome is not in the store (the index alone said it was saved)"
  [ "$rc" -ne 0 ] || fail "the acknowledgement must fail when it consumes nothing: $out"
  assert_contains "$out" "row(s) 1 have no saved report" "the acknowledgement must say the row stays queued"
  assert_not_contains "$(cat "$dir/branch.out")" "REPORTED: row 1" "a row whose outcome is not in the store must not read as answered"
  assert_contains "$(cat "$dir/branch.out")" "UNCERTAIN REPORT: row 1" "the row must show as an uncertain report"
  assert_not_contains "$ACK_ARGS" "--report" "the printed acknowledgement must name no report whose outcome is not in the store"
  branch_ack "$dir" > /dev/null || true
  [ "$(queued_seqs "$dir")" = 1 ] || fail "the printed acknowledgement consumed the row"
  [ -z "$(index_lines "$dir" consumed)" ] || fail "a consumed line was written: $(index_lines "$dir" consumed)"
  [ ! -e "$dir/state/branch-outcomes.jsonl" ] || fail "the acknowledgement wrote to the store: $(cat "$dir/state/branch-outcomes.jsonl")"
  pass "an index ahead of the store consumes nothing: the row stays queued as an uncertain report and the store is unchanged"
}

# The same case with one fact changed: the store is left intact, so the
# acknowledgement naming alpha's report consumes the row once.
test_an_outcome_in_the_store_is_consumed_once() {
  local dir id out rc=0
  acked_case store-intact
  dir=$ACK_DIR id=$ACK_ID
  branch_drain "$dir"
  assert_contains "$ACK_ARGS" "--report $id" "the printed acknowledgement must name alpha's report"
  out=$(branch_ack "$dir" "$id") || rc=$?
  expect_code 0 "$rc" "the acknowledgement must succeed: $out"
  [ -z "$(queued_seqs "$dir")" ] || fail "the row stayed queued: $(queued_seqs "$dir")"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the row was not consumed exactly once"
  branch_ack "$dir" "$id" > /dev/null || true
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "a repeated acknowledgement consumed again"
  [ "$(store_rows "$dir")" = 1 ] || fail "a second outcome was saved"
  pass "with its outcome in the store the row is consumed once, and a repeat consumes nothing more"
}

# The consumed line names the live grant's token and the reservation's: in a
# replay under a later grant they differ; changed fact, acknowledged in the
# grant it was reserved under, they are equal.
test_an_acknowledgement_records_both_tokens() {
  local dir id how tok1 tok2 sum line
  for how in replay same-grant; do
    acked_case "both-tokens-$how"
    dir=$ACK_DIR id=$ACK_ID
    tok1=$(turn_grant "$dir")
    tok2=$tok1
    if [ "$how" = replay ]; then
      FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
      grant_turn "$dir" g2 alpha 0 1=alpha
      tok2=$(turn_grant "$dir")
      [ -n "$tok2" ] && [ "$tok2" != "$tok1" ] || fail "fixture: the later grant must have its own token"
    fi
    sum=$(row_sum "$dir" 1)
    branch_drain "$dir"
    branch_ack "$dir" > /dev/null || fail "$how: the acknowledgement failed: $(cat "$dir/ack.err")"
    [ -z "$(queued_seqs "$dir")" ] || fail "$how: the row stayed queued"
    line=$(index_lines "$dir" consumed)
    [ "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" = 1 ] || fail "$how: expected one consumed line: $line"
    [ "$(printf '%s\n' "$line" | cut -f3-6)" = "$id	$tok2	$tok1	1:$sum" ] \
      || fail "$how: the consumed line must name the report, the live token, the reservation's token and the row: $line"
    printf '%s\n' "$line" | cut -f7 | grep -qE '^[0-9]+$' || fail "$how: the consumed line has no time: $line"
  done
  pass "each consumed row is recorded with the live grant's token and the reservation's: different in a replay, equal in its own grant"
}

# An acknowledgement that must refuse: non-zero exit, the queue and the
# index byte for byte, no consumed line.
expect_ack_refused() {  # <dir> <what> <ack-args> [<report-id>...]
  local dir=$1 what=$2 queue index out rc=0
  ACK_ARGS=$3
  shift 3
  queue=$(cksum < "$dir/state/.wake-queue")
  index=$(index_bytes "$dir")
  out=$(branch_ack "$dir" "$@") || rc=$?
  [ "$rc" -ne 0 ] || fail "$what: the acknowledgement succeeded: $out"
  [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "$what: the queue changed: $(queued_seqs "$dir")"
  [ "$(index_bytes "$dir")" = "$index" ] || fail "$what: the index changed: $(cat "$dir/state/.wake-report-index")"
  [ -z "$(index_lines "$dir" consumed)" ] || fail "$what: a consumed line was written"
}

test_acknowledgement_refuses_without_a_store_token_or_id() {
  local dir id store ack bare old
  acked_case ack-refusals
  dir=$ACK_DIR id=$ACK_ID
  store="$dir/state/branch-outcomes.jsonl"
  branch_drain "$dir"
  ack=$ACK_ARGS
  bare=$(printf '%s\n' "$ack" | sed 's/--report [0-9a-f]* *//g')
  assert_contains "$ack" "--report $id" "fixture: the printed acknowledgement must name alpha's report"
  cp "$store" "$dir/store.saved"
  chmod 0000 "$store"
  if [ -r "$store" ]; then
    echo "# skip: an unreadable file is still readable here (running as root); the mode-000 case is not run" >&2
  else
    expect_ack_refused "$dir" "store unreadable" "$ack"
  fi
  chmod 0600 "$store"
  rm -f "$store"
  mkfifo "$store" || fail "fixture: mkfifo failed"
  expect_ack_refused "$dir" "store is a FIFO" "$ack"
  rm -f "$store"
  cp "$dir/store.saved" "$store"
  expect_ack_refused "$dir" "no report id" "$bare"
  assert_contains "$(cat "$dir/ack.err")" "names no saved report" "no report id: the refusal must say so"
  expect_ack_refused "$dir" "an unknown report id" "$bare" "$(printf '%032d' 7)"
  assert_contains "$(cat "$dir/ack.err")" "not a report this home holds" "unknown id: the refusal must say so"
  # Another publication's token: g1's printed acknowledgement after g1 ended
  # and g2 was granted the same row for the same task.
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  grant_turn "$dir" g2 alpha 0 1=alpha
  old=$ack
  expect_ack_refused "$dir" "another publication's token" "$old"
  assert_contains "$(cat "$dir/ack.err")" "no longer current" "another token: the refusal must say so"
  # Changed fact: g2's own acknowledgement consumes the row once.
  branch_drain "$dir"
  branch_ack "$dir" > /dev/null || fail "g2's acknowledgement failed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "g2's acknowledgement left the row queued"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the row was not consumed exactly once"
  pass "an unreadable store, a FIFO store, no report id, an unknown id and another publication's token each consume nothing; the live grant's own acknowledgement then consumes once"
}

# Killed while blocked: once while the test holds the wake-queue lock, and
# once between the acknowledgement's two lock phases. Each consumes nothing;
# changed fact, the same acknowledgement run to its end consumes once.
test_acknowledgement_killed_while_blocked_consumes_nothing() {
  local dir id holder ack_pid queue
  acked_case ack-killed
  dir=$ACK_DIR id=$ACK_ID
  branch_drain "$dir"
  queue=$(cksum < "$dir/state/.wake-queue")
  (
    # shellcheck disable=SC2030,SC2031 # This holder's own STATE only.
    export STATE="$dir/state"
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$dir/state/.wake-queue.lock" || exit 1
    : > "$dir/queue-held"
    for _ in $(seq 600); do [ ! -e "$dir/queue-release" ] || break; sleep 0.1; done
    fm_lock_release "$dir/state/.wake-queue.lock"
  ) &
  holder=$!
  until [ -e "$dir/queue-held" ]; do
    kill -0 "$holder" 2>/dev/null || fail "could not hold the wake-queue lock"
    sleep 0.1
  done
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS > /dev/null 2> "$dir/ack.err" &
  ack_pid=$!
  sleep 1
  kill -0 "$ack_pid" 2>/dev/null || fail "the acknowledgement did not wait for the queue lock: $(cat "$dir/ack.err")"
  kill -KILL "$ack_pid" 2>/dev/null
  wait "$ack_pid" 2>/dev/null || true
  : > "$dir/queue-release"
  wait "$holder" || fail "could not release the wake-queue lock"
  [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "an acknowledgement killed at the lock changed the queue"
  [ -z "$(index_lines "$dir" consumed)" ] || fail "an acknowledgement killed at the lock wrote a consumed line"

  # Killed between its two lock phases (the lock dropped while receipts are
  # retired).
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_WAKE_DRAIN_TEST_DELAY_IN_ACK=30 FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" $ACK_ARGS \
    > /dev/null 2> "$dir/ack.err" &
  ack_pid=$!
  sleep 2
  kill -0 "$ack_pid" 2>/dev/null || fail "the acknowledgement did not pause between its lock phases: $(cat "$dir/ack.err")"
  kill -KILL "$ack_pid" 2>/dev/null
  wait "$ack_pid" 2>/dev/null || true
  [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "an acknowledgement killed between its lock phases changed the queue"
  [ -z "$(index_lines "$dir" consumed)" ] || fail "an acknowledgement killed between its lock phases wrote a consumed line"

  branch_ack "$dir" > /dev/null || fail "the acknowledgement run to its end failed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "the acknowledgement run to its end left the row queued"
  [ "$(index_lines "$dir" consumed | wc -l | tr -d ' ')" = 1 ] || fail "the row was not consumed exactly once"
  [ "$(index_lines "$dir" consumed | cut -f3)" = "$id" ] || fail "the consumed line must name alpha's report"
  pass "an acknowledgement killed at the queue lock or between its lock phases consumes nothing; run to its end it consumes once"
}


# --- Seam 6: one keep check for every other path that removes a queued row ---

# Task cleanup's queue prune for alpha (bin/fm-teardown.sh runs it); its
# stderr goes to prune.err and its exit status is returned.
prune_alpha() {  # <dir>
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  FM_STATE_OVERRIDE="$1/state" bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_queue_prune_task "$2" alpha fm-alpha' \
    prune "$ROOT" "$1/state" 2> "$1/prune.err"
}

# Main's drain (presentation only); stdout and stderr go to main.out and
# main.err.
main_drain() {  # <dir>
  FM_STATE_OVERRIDE="$1/state" FM_SUPERVISION_ACTOR=main "$DRAIN" > "$1/main.out" 2> "$1/main.err" \
    || fail "main drain failed: $(cat "$1/main.err")"
}

# A fabricated reserve line naming the queued row <seq> by its whole-row
# checksum, for a row no real reserve could name (unusable, or one an older
# poll queued); its report is never saved.
fabricate_reservation() {  # <dir> <seq>
  printf 'fm-wake-report-v1\treserve\t%s\t%s\talpha\tbranch\tg1.1\t%s\t%s\n' \
    0123456789abcdef0123456789abcdef g1.0123456789abcdef0123456789abcdef.1-1 "$(date +%s)" \
    "$2:$(row_sum "$1" "$2"):alpha" >> "$1/state/.wake-report-index"
}

# Finding 8: alpha's report reserved its alert and stopped before its save;
# the grant was released, so the reservation is retired and no grant holds
# the row. Task cleanup must keep it, and main's drain shows it as an
# uncertain report.
test_cleanup_keeps_a_released_alert_whose_report_is_uncertain() {
  local dir id rc=0
  dir=$(alpha_case cleanup-uncertain)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  [ -n "$(index_kind_of "$dir" retired "$id")" ] || fail "fixture: the reservation was not retired: $(cat "$dir/state/.wake-report-index")"
  [ ! -e "$dir/state/.branch-eligible-rows" ] || fail "fixture: the grant still holds the row"
  prune_alpha "$dir" || rc=$?
  [ "$(queued_seqs "$dir")" = 1 ] || fail "task cleanup removed a released alert whose report is uncertain"
  expect_code 0 "$rc" "the cleanup's prune must succeed when it keeps a row: $(cat "$dir/prune.err")"
  main_drain "$dir"
  assert_contains "$(cat "$dir/main.out")" "UNCERTAIN REPORT: row 1" "main must be shown the kept alert as an uncertain report"
  [ "$(store_rows "$dir")" = 0 ] || fail "cleanup saved an outcome"
  pass "task cleanup keeps a released alert whose report is uncertain, and main's drain shows it as an uncertain report"
}

# The same case with one fact changed: the report saved its outcome before
# the release, so cleanup removes the alert.
test_cleanup_removes_a_released_alert_whose_report_is_saved() {
  local dir id
  dir=$(alpha_case cleanup-saved)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  save_as "$dir" "$id" branch g1.1 alpha > /dev/null || fail "fixture: save failed: $(cat "$dir/save.err")"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  prune_alpha "$dir" || fail "the cleanup's prune failed: $(cat "$dir/prune.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "task cleanup kept an alert whose report is saved and in the store: $(queued_seqs "$dir")"
  [ "$(store_rows "$dir")" = 1 ] || fail "the saved outcome must stay in the store"
  pass "task cleanup removes a released alert whose report is saved and in the store"
}

test_cleanup_removes_nothing_when_the_keep_check_fails() {
  local dir id queue rc
  dir=$(alpha_case cleanup-keep-fails)
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  save_as "$dir" "$id" branch g1.1 alpha > /dev/null || fail "fixture: save failed: $(cat "$dir/save.err")"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  queue=$(cksum < "$dir/state/.wake-queue")

  # The index cannot be read (a FIFO in its place, readable even as root).
  mv "$dir/state/.wake-report-index" "$dir/index.real"
  mkfifo "$dir/state/.wake-report-index"
  rc=0; prune_alpha "$dir" || rc=$?
  rm -f "$dir/state/.wake-report-index"; mv "$dir/index.real" "$dir/state/.wake-report-index"
  [ "$rc" -ne 0 ] || fail "the prune must fail when the index cannot be read"
  [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "the prune removed rows while the index could not be read"
  assert_contains "$(cat "$dir/prune.err")" "were not cleaned up" "the prune must say the alerts were not cleaned up"

  # The store cannot be read (a directory in its place).
  mv "$dir/state/branch-outcomes.jsonl" "$dir/store.real"
  mkdir "$dir/state/branch-outcomes.jsonl"
  rc=0; prune_alpha "$dir" || rc=$?
  rmdir "$dir/state/branch-outcomes.jsonl"; mv "$dir/store.real" "$dir/state/branch-outcomes.jsonl"
  [ "$rc" -ne 0 ] || fail "the prune must fail when the store cannot be read"
  [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "the prune removed rows while the store could not be read"

  # The store unreadable by mode, where that holds (not as root).
  chmod 0000 "$dir/state/branch-outcomes.jsonl"
  if [ ! -r "$dir/state/branch-outcomes.jsonl" ]; then
    rc=0; prune_alpha "$dir" || rc=$?
    chmod 0600 "$dir/state/branch-outcomes.jsonl"
    [ "$rc" -ne 0 ] || fail "the prune must fail when the store is unreadable"
    [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "the prune removed rows while the store was unreadable"
  else
    chmod 0600 "$dir/state/branch-outcomes.jsonl"
  fi

  # Control: with both readable the same prune removes both of alpha's rows.
  prune_alpha "$dir" || fail "the prune failed with readable records: $(cat "$dir/prune.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "with readable records the prune must remove alpha's rows: $(queued_seqs "$dir")"
  pass "task cleanup removes nothing, and fails, while the report index or the outcome store cannot be read"
}

test_cleanup_keeps_an_alert_with_an_action_and_no_report() {
  local dir id
  dir=$(alpha_case cleanup-acted)
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" acted alpha "steer alpha" || fail "fixture: acted failed"
  [ -n "$(index_lines "$dir" acted)" ] || fail "fixture: no acted line was recorded"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  prune_alpha "$dir" || fail "the cleanup's prune failed: $(cat "$dir/prune.err")"
  [ "$(queued_seqs "$dir")" = 1 ] || fail "task cleanup removed an alert the branch acted on with no report"
  main_drain "$dir"
  assert_contains "$(cat "$dir/main.out")" "UNCERTAIN REPORT: row 1" "main must be shown the acted-on alert as uncertain"

  # Changed fact: a report on the alert is saved too, so cleanup removes it.
  dir=$(alpha_case cleanup-acted-reported)
  grant_turn "$dir" g1 alpha 0 1=alpha
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" acted alpha "steer alpha" || fail "fixture: acted failed"
  id=$(reserve_alpha "$dir")
  save_as "$dir" "$id" branch g1.1 alpha > /dev/null || fail "fixture: save failed: $(cat "$dir/save.err")"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  prune_alpha "$dir" || fail "the cleanup's prune failed: $(cat "$dir/prune.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "an acted-on alert with a saved report must be removed by cleanup"
  pass "task cleanup keeps an alert the branch acted on with no saved report, and removes it once a report is saved"
}

test_mail_rollback_and_unusable_row_repair_go_through_the_keep_check() {
  local dir fakebin out rc reserved row
  # Main's repair of unusable rows: a row with no usable fields that a
  # reservation names is kept; another unusable row is still retired.
  for reserved in yes no; do
    dir=$(alpha_case "unusable-$reserved")
    printf '1700000000\t7\tcheck\n' >> "$dir/state/.wake-queue"
    printf 'garbage-row\n' >> "$dir/state/.wake-queue"
    [ "$reserved" = no ] || fabricate_reservation "$dir" 7
    main_drain "$dir"
    grep -q '^garbage-row$' "$dir/state/.wake-queue" && fail "$reserved: the repair kept an unusable row no report names"
    if [ "$reserved" = yes ]; then
      grep -q $'^1700000000\t7\tcheck$' "$dir/state/.wake-queue" || fail "the repair retired an unusable row a reservation names"
    else
      grep -q $'^1700000000\t7\tcheck$' "$dir/state/.wake-queue" && fail "the repair kept an unusable row no report names"
    fi
    grep -q $'\tsignal\talpha.status\t' "$dir/state/.wake-queue" || fail "$reserved: the repair removed a usable row"
  done

  # Mail's rollback of the row its poll just queued: no real report can
  # reserve that row inside the poll's one hold of the queue lock, so the
  # fixture predicts it (a stand-in date fixes its epoch) and a fabricated
  # reservation names it. The keep check keeps it, so the rollback fails and
  # the row stays queued to be delivered; with no reservation the rollback
  # removes it, as it always has.
  for reserved in yes no; do
    dir=$(make_case "mail-rollback-$reserved")
    fakebin="$dir/mailbin"
    mkdir -p "$fakebin"
    printf '#!/usr/bin/env bash\nprintf '"'"'uidvalidity\\t90009\\n'"'"'\nprintf '"'"'66\\t2026-09-05T00:00:00Z\\tsender@example.com\\tHello\\tok\\n'"'"'\n' > "$fakebin/python3"
    printf '#!/usr/bin/env bash\nif [ "$*" = +%%s ]; then echo 1700000000; else exec %s "$@"; fi\n' "$(command -v date)" > "$fakebin/date"
    chmod +x "$fakebin/python3" "$fakebin/date"
    row=$(printf '1700000000\t1\tcheck\tmail:90009/66\tcheck: mail 66 - mail from sender@example.com - Hello')
    if [ "$reserved" = yes ]; then
      printf 'fm-wake-report-v1\treserve\t%s\t%s\talpha\tbranch\tg1.1\t%s\t%s\n' \
        0123456789abcdef0123456789abcdef g1.0123456789abcdef0123456789abcdef.1-1 1700000000 \
        "1:$(printf '%s' "$row" | cksum | awk '{ print $1 "-" $2 }'):alpha" > "$dir/state/.wake-report-index"
    fi
    printf 'uidvalidity=90009\n' > "$dir/state/.mail-seen"
    : > "$dir/state/.mail-woken"
    chmod 0400 "$dir/state/.mail-seen" "$dir/state/.mail-woken"
    if [ -w "$dir/state/.mail-seen" ]; then
      echo "# skip: a read-only file is still writable here (running as root); the mail rollback case is not run" >&2
      chmod 0600 "$dir/state/.mail-seen" "$dir/state/.mail-woken"
      continue
    fi
    rc=0
    out=$(env -u FM_STATE_OVERRIDE FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
      FM_HOME="$dir" PATH="$fakebin:$PATH" "$ROOT/bin/fm-mail.sh" poll 2>&1) || rc=$?
    chmod 0600 "$dir/state/.mail-seen" "$dir/state/.mail-woken"
    if [ "$reserved" = yes ]; then
      assert_contains "$out" "could not be rolled back" "the rollback must fail when the keep check keeps its row: $out"
      [ "$(cat "$dir/state/.wake-queue")" = "$row" ] || fail "the rollback removed a row a report reserved (queue: $(cat "$dir/state/.wake-queue" 2>/dev/null))"
    else
      assert_contains "$out" "rolled back (journal and cursor writes failed)" "with no reservation the rollback must still work: $out"
      ! grep -q 'check: mail 66' "$dir/state/.wake-queue" || fail "with no reservation the rollback must remove the mail's row"
    fi
  done
  pass "main's repair of unusable rows and mail's rollback keep a row a report reserved and otherwise work as before"
}

test_grant_ending_paths_remove_no_row_and_no_index_line() {
  local dir id how queue size owner want
  for how in release activate deactivate republish reclaim; do
    dir=$(alpha_case "ending-$how")
    owner=$$
    if [ "$how" = reclaim ]; then
      sleep 300 &
      owner=$!
    fi
    FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$owner" g1 || fail "$how: fixture activation failed"
    FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=alpha || fail "$how: fixture publication failed"
    write_turn "$dir" g1 alpha 0 1
    id=$(reserve_alpha "$dir")
    queue=$(cksum < "$dir/state/.wake-queue")
    cp "$dir/state/.wake-report-index" "$dir/index.before"
    size=$(wc -c < "$dir/index.before" | tr -d ' ')
    want=retired
    case "$how" in
      release) FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "release failed" ;;
      activate) FM_STATE_OVERRIDE="$dir/state" "$GRANT" activate "$$" g2 || fail "activate failed" ;;
      deactivate) FM_STATE_OVERRIDE="$dir/state" "$GRANT" deactivate "$$" g1 || fail "deactivate failed" ;;
      republish) FM_STATE_OVERRIDE="$dir/state" "$GRANT" publish g1 1=beta || fail "republish failed"; want=superseded ;;
      reclaim)
        kill "$owner" 2>/dev/null; wait "$owner" 2>/dev/null || true
        main_drain "$dir"
        ;;
    esac
    [ "$(cksum < "$dir/state/.wake-queue")" = "$queue" ] || fail "$how: a grant-ending path changed the queue"
    head -c "$size" "$dir/state/.wake-report-index" | cmp -s - "$dir/index.before" \
      || fail "$how: a grant-ending path rewrote the index instead of appending to it"
    [ -n "$(index_kind_of "$dir" "$want" "$id")" ] || fail "$how: the open reservation got no $want line: $(cat "$dir/state/.wake-report-index")"
  done
  pass "release, activate, deactivate, a republish and main's reclaim remove no queued row and no index line; each closes the open reservation by appending"
}

# --- Seam 7: the report index is append-only ---

# The index as it stands, to compare a later index with (empty when absent).
index_snapshot() {  # <dir> <file>
  if [ -f "$1/state/.wake-report-index" ]; then cp "$1/state/.wake-report-index" "$2"; else : > "$2"; fi
}

# The index now begins with <file> byte for byte (it only grew, or is unchanged).
index_extends() {  # <dir> <file>
  local size
  size=$(wc -c < "$2" | tr -d ' ')
  [ -f "$1/state/.wake-report-index" ] || [ "$size" = 0 ] || return 1
  [ "$size" = 0 ] || head -c "$size" "$1/state/.wake-report-index" | cmp -s - "$2"
}

# Run one step (its stdout to step.out, stderr to step.err) and check it left
# the earlier index as an exact prefix; STEP_RC is the step's exit status.
appends_only() {  # <dir> <what> <command> [args...]
  local dir=$1 what=$2
  shift 2
  index_snapshot "$dir" "$dir/index.step"
  STEP_RC=0
  "$@" > "$dir/step.out" 2> "$dir/step.err" || STEP_RC=$?
  index_extends "$dir" "$dir/index.step" \
    || fail "$what rewrote the report index instead of appending to it: before $(cksum < "$dir/index.step"), after $(cat "$dir/state/.wake-report-index" 2>/dev/null)"
}

as_state() {  # <dir> <command> [args...]: run with the home's state
  local dir=$1
  shift
  FM_STATE_OVERRIDE="$dir/state" "$@"
}

as_branch_state() {  # <dir> <command> [args...]: run as the branch actor
  local dir=$1
  shift
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$@"
}

# The acknowledgement a drain printed on its stderr, without the command name.
printed_ack() {  # <stderr-file>
  sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$1" | tail -n 1
}

# Carried from PR 138: ending the grant leaves the reserve line byte for byte
# and appends a retired line after it; the report's own save is then refused,
# and the next grant leaves the reservation as it was.
test_retired_record_is_still_in_the_index() {
  local dir id before rc=0 out
  dir=$(alpha_case retired-record)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  before=$(index_kind_of "$dir" reserve "$id")
  [ -n "$before" ] || fail "fixture: no reserve line"
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  [ "$(index_kind_of "$dir" reserve "$id")" = "$before" ] || fail "the reserve line changed when its grant ended"
  [ "$(awk -F '\t' 'END { print $2 "\t" $3 "\t" $4 }' "$dir/state/.wake-report-index")" = "retired	$id	released" ] \
    || fail "the retired line must follow the reservation: $(cat "$dir/state/.wake-report-index")"
  [ "$(index_pos "$dir" reserve "$id")" -lt "$(index_pos "$dir" retired "$id")" ] || fail "the retired line must come after the reserve line"
  out=$(save_as "$dir" "$id" branch g1.1 alpha "after retirement") || rc=$?
  expect_code 1 "$rc" "a save under a retired reservation must be refused: $out $(cat "$dir/save.err")"
  [ "$(store_rows "$dir")" = 0 ] || fail "a save under a retired reservation stored an outcome"
  grant_turn "$dir" g2 alpha 0 1=alpha
  [ "$(index_kind_of "$dir" reserve "$id")" = "$before" ] || fail "the next grant changed the retired reservation"
  [ "$(index_kind_of "$dir" retired "$id" | wc -l | tr -d ' ')" = 1 ] || fail "the reservation must be retired exactly once"
  pass "a retired reservation keeps its reserve line byte for byte, gains one retired line after it, and saves nothing"
}

# Finding 6: a report reserved and retired whose alert then left the queue
# through main's acknowledgement is still in the index after every way a
# grant ends or is replaced: its reserve line and every earlier line stay as
# a prefix of the file, byte for byte.
test_a_reservation_with_no_queued_row_is_still_in_the_index() {
  local dir id line ack owner how seq
  dir=$(alpha_case reservation-no-row)
  grant_turn "$dir" g1 alpha 0 1=alpha
  id=$(reserve_alpha "$dir")
  line=$(index_kind_of "$dir" reserve "$id")
  FM_STATE_OVERRIDE="$dir/state" "$GRANT" release g1 || fail "fixture: release failed"
  [ -n "$(index_kind_of "$dir" retired "$id")" ] || fail "fixture: the reservation was not retired"
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=main "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" \
    || fail "main drain failed: $(cat "$dir/main.err")"
  ack=$(printed_ack "$dir/main.err")
  [ -n "$ack" ] || fail "main printed no acknowledgement: $(cat "$dir/main.err")"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=main "$DRAIN" $ack 2> "$dir/ack.err" \
    || fail "main's acknowledgement failed: $(cat "$dir/ack.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "fixture: main's acknowledgement left the alert queued"

  # Each way a grant ends or is replaced, on a fresh alert, with no prune.
  for how in activate republish deactivate reclaim release; do
    append_wake "$dir/state" stale fm-alpha "stale: fm-alpha ($how)" || fail "append failed"
    seq=$(awk -F '\t' 'END { print $2 }' "$dir/state/.wake-queue")
    owner=$$
    if [ "$how" = reclaim ]; then
      sleep 300 &
      owner=$!
    fi
    appends_only "$dir" "$how: activate" as_state "$dir" "$GRANT" activate "$owner" "g-$how"
    [ "$STEP_RC" = 0 ] || fail "$how: activate failed: $(cat "$dir/step.err")"
    appends_only "$dir" "$how: publish" as_state "$dir" "$GRANT" publish "g-$how" "$seq=alpha"
    [ "$STEP_RC" = 0 ] || fail "$how: publish failed: $(cat "$dir/step.err")"
    case "$how" in
      activate) appends_only "$dir" "an activation over a live grant" as_state "$dir" "$GRANT" activate "$$" "g-$how-next" ;;
      republish) appends_only "$dir" "a republish with another mapping" as_state "$dir" "$GRANT" publish "g-$how" "$seq=beta" ;;
      deactivate) appends_only "$dir" "a deactivation" as_state "$dir" "$GRANT" deactivate "$$" "g-$how" ;;
      reclaim)
        kill "$owner" 2>/dev/null; wait "$owner" 2>/dev/null || true
        appends_only "$dir" "main's reclaim of a dead owner's grant" as_state "$dir" env FM_SUPERVISION_ACTOR=main "$DRAIN"
        ;;
      release) appends_only "$dir" "a release" as_state "$dir" "$GRANT" release "g-$how" ;;
    esac
    [ "$STEP_RC" = 0 ] || fail "$how: the grant-ending step failed: $(cat "$dir/step.err")"
    [ "$(index_kind_of "$dir" reserve "$id")" = "$line" ] || fail "$how: the retired reservation's reserve line is gone or changed"
    if [ "$how" != reclaim ]; then
      FM_STATE_OVERRIDE="$dir/state" "$GRANT" release "g-$how-next" > /dev/null 2>&1 || true
      FM_STATE_OVERRIDE="$dir/state" "$GRANT" release "g-$how" > /dev/null 2>&1 || true
    fi
  done
  [ "$(index_kind_of "$dir" reserve "$id")" = "$line" ] || fail "the retired reservation's reserve line is gone or changed"
  [ "$(index_kind_of "$dir" retired "$id" | wc -l | tr -d ' ')" = 1 ] || fail "the reservation must keep exactly one retired line"
  pass "a retired reservation whose alert left the queue stays in the index, byte for byte, after every way a grant ends or is replaced"
}

# Every public command that touches the index, run in turn on one home: each
# leaves the earlier index as an exact prefix. The run also records every kind
# of line, so each command was really exercised.
test_every_grant_path_only_appends_to_the_index() {
  local dir token id id1 id2 id3 id4 owner kind ack
  dir=$(alpha_case every-path-appends)
  append_wake "$dir/state" stale fm-alpha "stale: fm-alpha (idle)" || fail "append failed"

  appends_only "$dir" "activate" as_state "$dir" "$GRANT" activate "$$" g1
  appends_only "$dir" "publish" as_state "$dir" "$GRANT" publish g1 1=alpha 2=alpha
  [ "$STEP_RC" = 0 ] || fail "publish failed: $(cat "$dir/step.err")"
  write_turn "$dir" g1 alpha 0 "1 2"
  token=$(turn_grant "$dir")
  appends_only "$dir" "reserve" as_state "$dir" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1 1
  [ "$STEP_RC" = 0 ] || fail "reserve failed: $(cat "$dir/step.err")"
  id1=$(awk '{ print $1; exit }' "$dir/step.out")
  appends_only "$dir" "save" as_state "$dir" "$GRANT" save "$id1" --actor branch --launch g1.1 -- \
    --task alpha --verdict routine --summary "saved under its reservation"
  [ "$STEP_RC" = 0 ] || fail "save failed: $(cat "$dir/step.err")"
  appends_only "$dir" "cover" as_state "$dir" "$GRANT" cover "$id1" --actor branch --launch g1.1
  [ "$STEP_RC" = 0 ] || fail "cover failed: $(cat "$dir/step.err")"
  appends_only "$dir" "bound" as_state "$dir" "$GRANT" bound g1
  appends_only "$dir" "acted" as_state "$dir" "$GRANT" acted alpha "steer alpha"
  [ "$STEP_RC" = 0 ] || fail "acted failed: $(cat "$dir/step.err")"
  appends_only "$dir" "reserve" as_state "$dir" "$GRANT" reserve --grant "$token" --task alpha --actor branch --launch g1.1 2
  [ "$STEP_RC" = 0 ] || fail "the second reserve failed: $(cat "$dir/step.err")"
  id2=$(awk '{ print $1; exit }' "$dir/step.out")
  appends_only "$dir" "a republish with another mapping" as_state "$dir" "$GRANT" publish g1 1=alpha 2=beta
  [ "$STEP_RC" = 0 ] || fail "the republish failed: $(cat "$dir/step.err")"
  [ -n "$(index_kind_of "$dir" superseded "$id2")" ] || fail "the republish did not supersede the open reservation"
  write_turn "$dir" g1 alpha 0 "1 2"
  appends_only "$dir" "the branch drain" as_branch_state "$dir" "$DRAIN"
  [ "$STEP_RC" = 0 ] || fail "the branch drain failed: $(cat "$dir/step.err")"
  ack=$(printed_ack "$dir/step.err")
  [ -n "$ack" ] || fail "the branch drain printed no acknowledgement: $(cat "$dir/step.err")"
  case " $ack " in *" --report $id1 "*) ;; *) ack="$ack --report $id1" ;; esac
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  appends_only "$dir" "the branch acknowledgement" as_branch_state "$dir" "$DRAIN" $ack
  [ "$(queued_seqs "$dir")" = 2 ] || fail "the branch acknowledgement must consume alpha's reported alert only: $(queued_seqs "$dir")"

  appends_only "$dir" "activate a new generation" as_state "$dir" "$GRANT" activate "$$" g2
  appends_only "$dir" "publish" as_state "$dir" "$GRANT" publish g2 2=alpha
  [ "$STEP_RC" = 0 ] || fail "g2 publish failed: $(cat "$dir/step.err")"
  write_turn "$dir" g2 alpha 0 2
  id3=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$(turn_grant "$dir")" --task alpha --actor branch --launch g2.1 2) \
    || fail "g2 reserve failed"
  id3=${id3%% *}
  appends_only "$dir" "release" as_state "$dir" "$GRANT" release g2
  [ -n "$(index_kind_of "$dir" retired "$id3")" ] || fail "the release did not retire the open reservation"

  appends_only "$dir" "activate" as_state "$dir" "$GRANT" activate "$$" g3
  appends_only "$dir" "publish" as_state "$dir" "$GRANT" publish g3 2=alpha
  write_turn "$dir" g3 alpha 0 2
  appends_only "$dir" "deactivate" as_state "$dir" "$GRANT" deactivate "$$" g3

  sleep 300 &
  owner=$!
  appends_only "$dir" "activate for an owner about to die" as_state "$dir" "$GRANT" activate "$owner" g4
  appends_only "$dir" "publish" as_state "$dir" "$GRANT" publish g4 2=alpha
  write_turn "$dir" g4 alpha 0 2
  id4=$(FM_STATE_OVERRIDE="$dir/state" "$GRANT" reserve --grant "$(turn_grant "$dir")" --task alpha --actor branch --launch g4.1 2) \
    || fail "g4 reserve failed"
  id4=${id4%% *}
  kill "$owner" 2>/dev/null; wait "$owner" 2>/dev/null || true
  appends_only "$dir" "main's drain, reclaiming the dead owner's grant" as_state "$dir" env FM_SUPERVISION_ACTOR=main "$DRAIN"
  [ "$STEP_RC" = 0 ] || fail "main's drain failed: $(cat "$dir/step.err")"
  [ -n "$(index_kind_of "$dir" retired "$id4")" ] || fail "main's reclaim did not retire the open reservation"
  ack=$(printed_ack "$dir/step.err")
  [ -n "$ack" ] || fail "main's drain printed no acknowledgement: $(cat "$dir/step.err")"
  # shellcheck disable=SC2086 # The printed acknowledgement arguments.
  appends_only "$dir" "main's acknowledgement" as_state "$dir" env FM_SUPERVISION_ACTOR=main "$DRAIN" $ack
  [ "$STEP_RC" = 0 ] || fail "main's acknowledgement failed: $(cat "$dir/step.err")"
  [ -z "$(queued_seqs "$dir")" ] || fail "main's acknowledgement left the alert queued: $(queued_seqs "$dir")"

  for kind in reserve saved cover acted superseded consumed retired; do
    [ -n "$(index_lines "$dir" "$kind")" ] || fail "the run recorded no $kind line, so that path was not exercised: $(cat "$dir/state/.wake-report-index")"
  done
  for id in "$id1" "$id2" "$id3" "$id4"; do
    [ "$(index_kind_of "$dir" reserve "$id" | wc -l | tr -d ' ')" = 1 ] || fail "reservation $id is not in the index exactly once"
  done
  pass "publish, activate, release, deactivate, reserve, save, cover, bound, acted, both actors' drains and the branch acknowledgement each only append to the report index"
}


test_a_report_delayed_past_a_turn_change_reserves_nothing
test_a_report_without_a_turn_change_reserves_its_own_alert
test_report_entry_refuses_a_missing_or_unreadable_turn
test_report_entry_killed_while_blocked_saves_nothing
test_reserve_refuses_without_a_live_grant
test_reserve_refuses_a_row_whose_content_or_task_differs
test_reserve_index_write_failure_gives_no_id
test_reserve_refuses_an_id_already_in_the_index
test_reserve_killed_while_waiting_for_the_lock_writes_nothing
test_save_refuses_an_unknown_or_not_live_reservation
test_save_refuses_when_the_grant_lock_is_held_past_its_wait
test_a_grant_ending_waits_for_a_save_in_progress
test_save_store_failure_saves_nothing
test_a_lost_saved_mark_is_found_by_id
test_save_after_retire_is_late_and_clears_nothing
test_a_grant_still_ends_when_its_finisher_cannot_read_the_store
test_a_row_that_changed_task_with_unchanged_bytes_stays_queued
test_a_row_with_the_same_task_is_covered_once
test_cover_readers_bind_nothing_when_the_store_cannot_be_read
test_cover_of_a_row_already_gone_is_a_no_op
test_every_reader_uses_the_shared_check
test_an_index_ahead_of_the_store_consumes_nothing
test_an_outcome_in_the_store_is_consumed_once
test_an_acknowledgement_records_both_tokens
test_acknowledgement_refuses_without_a_store_token_or_id
test_acknowledgement_killed_while_blocked_consumes_nothing
test_cleanup_keeps_a_released_alert_whose_report_is_uncertain
test_cleanup_removes_a_released_alert_whose_report_is_saved
test_cleanup_removes_nothing_when_the_keep_check_fails
test_cleanup_keeps_an_alert_with_an_action_and_no_report
test_mail_rollback_and_unusable_row_repair_go_through_the_keep_check
test_grant_ending_paths_remove_no_row_and_no_index_line
test_retired_record_is_still_in_the_index
test_a_reservation_with_no_queued_row_is_still_in_the_index
test_every_grant_path_only_appends_to_the_index
