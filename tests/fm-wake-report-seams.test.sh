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
  awk -F '\t' 'BEGIN { OFS = "\t" } $2 == 1 { $5 = "signal: alpha, rewritten" } { print }' "$dir/state/.wake-queue" \
    > "$dir/queue.new" && mv "$dir/queue.new" "$dir/state/.wake-queue" || fail "fixture: rewriting the row failed"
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
