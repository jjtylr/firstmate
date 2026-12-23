#!/usr/bin/env bash
# Behavior tests for reserved builds (bin/fm-moves.sh reserve, accept, forward,
# receive, release-check and the launch check; docs/configuration.md "Reserved
# builds"): a spec tracked in one home and built in another gets its release
# choices delivered from the tracking home to the building home with no hand
# copy, and launches only on choices that are received, current, released and
# not held. Two disposable homes (a root and a local second mate) and a
# stand-in for the issue read; no network.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-move-forward)
SPEC=acme/widgets#42
TASK=build-42

# A stand-in for `gh api repos/<o>/<r>/issues/<n>`: prints <home>/issue.json.
make_gh() {  # <dir>
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
cat "$FM_TEST_ISSUE"
SH
  chmod +x "$1/gh"
}

issue() {  # <labels-json> [body] [state]
  jq -cn --argjson l "$1" --arg b "${2:-The spec body.}" --arg s "${3:-open}" \
    '{state: $s, title: "Widgets", labels: ($l | map({name: .})), body: $b}' > "$TMP_ROOT/$CASE/issue.json"
}

rules() {  # <home>
  cat > "$1/config/crew-dispatch.json" <<'JSON'
{"rules": [{"when": "big work", "use": [{"harness": "claude", "model": "claude-opus-5-5"}]}],
 "default": {"harness": "claude", "model": "claude-sonnet-5-5"}}
JSON
  printf 'default ordinary\nop://vault/claude-account-2/credential\n' > "$1/config/claude-accounts"
}

# A root home (the building home) with a local second mate (the tracking home).
setup() {  # <case>
  CASE=$1
  ROOTH="$TMP_ROOT/$1/root"
  MATE="$TMP_ROOT/$1/mate"
  mkdir -p "$ROOTH"/{state,config,data/$TASK} "$MATE"/{state,config,data}
  rules "$ROOTH"
  rules "$MATE"
  printf -- '- mate - Tracks widgets. (home: %s; scope: Widgets; projects: widgets; added 2026-12-01)\n' "$MATE" > "$ROOTH/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOTH" > "$MATE/.fm-secondmate-parent"
  printf '# Task\nSpec: %s\nBuild the widgets.\n' "$SPEC" > "$ROOTH/data/$TASK/brief.md"
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  make_gh "$TMP_ROOT/$1"
  issue '["spec"]'
}

mv_() {  # <home> <fm-moves args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_SPEC_SNAPSHOT_GH="$TMP_ROOT/$CASE/gh" FM_TEST_ISSUE="$TMP_ROOT/$CASE/issue.json" \
    FM_MOVES_NO_AUTO_FORWARD=1 FM_MOVES_FORWARD_READ_SECS=0 "$ROOT/bin/fm-moves.sh" "$@"
}

reserve_both() {
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve failed"
  mv_ "$ROOTH" accept "$SPEC" --tracker "$MATE" --task "$TASK" --repo acme/tool >/dev/null || fail "accept failed"
}

choose() {  # <move-id> <kind> <value>
  local out
  out=$(mv_ "$MATE" record "$1" "$2" "$SPEC" --value "$3") || fail "record $1 failed"
  assert_equals received "$out" "the tracking home takes move $1"
}

launch() {  # <home> [task]: prints the launch's output, then `rc=<n>`
  local out rc=0
  out=$(mv_ "$1" launch "$SPEC" claude claude-sonnet-5-5 '' --task "${2:-$TASK}" 2>&1) || rc=$?
  printf '%s\nrc=%s\n' "$out" "$rc"
}

res_field() { jq -r --arg s "$SPEC" ".reservations[\$s]$2" "$1/state/moves.json"; }
inbox_count() { find "$ROOTH/state/move-inbox" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

released() {
  issue '["spec","build"]'
  mv_ "$MATE" forward || fail "forward failed"
}

test_release_delivers_both_choices_once_and_is_acknowledged() {
  local out
  setup deliver
  reserve_both
  choose mv-a account claude-account-2
  choose mv-l level standard
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals 0 "$(inbox_count)" "nothing is sent before Release"
  assert_contains "$(res_field "$MATE" .reason)" "not released" "the reservation says it waits for Release"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "the building home waits before any delivery"
  assert_contains "$out" "no receipt" "and says what it waits for"
  released
  assert_equals 1 "$(inbox_count)" "Release sends one delivery"
  assert_equals sent "$(res_field "$MATE" .state)" "the reservation is sent, not yet acknowledged"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals 0 "$(inbox_count)" "the building home takes the delivery"
  assert_equals null "$(jq -r --arg s "$SPEC" '.receipts[$s].refused' "$ROOTH/state/moves.json")" "the receipt is not refused"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the tracking home acknowledges only after the builder's receipt"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "the building home launches"
  assert_contains "$out" "account=op://vault/claude-account-2/credential" "on the delivered account, as its own list entry"
  assert_equals standard "$(mv_ "$ROOTH" level "$SPEC")" "the delivered level is the spec's level there"
  assert_equals '["mv-a","mv-l"]' "$(jq -c '[.moves[] | select(.via) | .id]' "$ROOTH/state/moves.json")" "under the same move ids"
  pass "Release delivers the choices once, the builder receives them and launches on them, and only then is it acknowledged"
}

test_the_watcher_command_receives_at_launch_without_a_separate_pass() {
  local out
  setup atlaunch
  reserve_both
  choose mv-m model claude-opus-5-5
  choose mv-a account claude-account-2
  released
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "a launch takes a waiting delivery itself"
  assert_contains "$out" "model=claude-opus-5-5" "and applies the delivered model"
  pass "a launch receives a waiting delivery before it judges the choices"
}

test_a_new_choice_supersedes_until_its_own_receipt_lands() {
  local out
  setup supersede
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  choose mv-a2 account ordinary
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "a newer choice not yet received stops the launch"
  assert_contains "$out" "newer choice" "with the reason"
  mv_ "$MATE" forward || fail "forward failed"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "once it is received the launch goes ahead"
  assert_contains "$out" "account=ordinary" "on the newer account"
  assert_equals refused "$(jq -r '.moves[] | select(.id == "mv-a") | .state' "$ROOTH/state/moves.json")" "the older choice is superseded there too, in order"
  pass "a new choice supersedes the old one, and launch waits for its receipt"
}

test_a_repeated_delivery_changes_nothing() {
  local copy before
  setup repeat
  reserve_both
  choose mv-a account claude-account-2
  issue '["spec","build"]'
  mv_ "$MATE" forward || fail "forward failed"
  copy=$(find "$ROOTH/state/move-inbox" -name '*.json' | head -n 1)
  cp "$copy" "$TMP_ROOT/$CASE/again.json"
  mv_ "$ROOTH" receive || fail "receive failed"
  before=$(jq -cS 'del(.written_at)' "$ROOTH/state/moves.json")
  cp "$TMP_ROOT/$CASE/again.json" "$copy"
  mv_ "$ROOTH" receive || fail "second receive failed"
  assert_equals "$before" "$(jq -cS 'del(.written_at)' "$ROOTH/state/moves.json")" "the same delivery again changes no record"
  assert_equals 0 "$(inbox_count)" "and is dropped"
  pass "a repeated delivery changes nothing"
}

test_release_proof_refuses_a_changed_body_or_removed_label() {
  local copy="$TMP_ROOT/release-copy.json"
  setup release
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  jq -c '{ref: "x", read_at: 1, state, title, labels: [.labels[].name], body}' "$TMP_ROOT/$CASE/issue.json" > "$copy"
  mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" --copy "$copy" || fail "the released copy is refused"
  mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" || fail "one bounded read of the released spec is refused"
  issue '["spec","build"]' "An edited body."
  assert_contains "$(mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" 2>&1; echo "rc=$?")" "body has changed" "a changed body refuses"
  issue '["spec"]'
  assert_contains "$(mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" 2>&1; echo "rc=$?")" "build label has been removed" "a removed label refuses"
  assert_contains "$(mv_ "$ROOTH" release-check "$SPEC" --task other-task 2>&1; echo "rc=$?")" "rc=1" "another task refuses"
  pass "the release proof is checked at start: a changed body, a removed label or another task refuses"
}

test_missing_receipt_unsupported_receiver_and_conflict_refuse() {
  local out
  setup refuse
  reserve_both
  choose mv-a account claude-account-2
  printf 'default ordinary\n' > "$ROOTH/config/claude-accounts"
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(jq -r --arg s "$SPEC" '.receipts[$s].refused' "$ROOTH/state/moves.json")" "unsupported receiver" "an account the builder cannot resolve is refused"
  assert_equals 0 "$(jq '[.moves[] | select(.via)] | length' "$ROOTH/state/moves.json")" "and nothing of it is applied"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "the launch is refused"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals refused "$(res_field "$MATE" .state)" "the tracking home sees the refusal"
  assert_contains "$(cat "$MATE/state/.wake-queue" 2>/dev/null)" "check: move-forward" "and its firstmate is woken"
  # A choice of the building home's own that differs from the delivered one.
  setup conflict
  reserve_both
  choose mv-a account ordinary
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals received "$(mv_ "$ROOTH" record mv-local account "$SPEC" --value claude-account-2)" "a local move is recorded"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "a conflicting local choice refuses"
  assert_contains "$out" "conflict" "with the reason"
  pass "a refused delivery, an unsupported receiver and a conflicting choice each prevent launch"
}

test_tracker_hold_and_tracker_resume_never_build_twice() {
  local out
  setup hold
  reserve_both
  choose mv-a account claude-account-2
  released
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[{"item":"w42","spec":"%s","hold_kind":"captain","hold_reason":"Bridge Hold","hold_until":null,"held_at":"2026-12-23T00:00:00Z"}]}\n' "$SPEC" > "$MATE/state/holds.json"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "a Hold in the tracking home stops the launch"
  assert_contains "$out" "held in its tracking home" "with the reason"
  mv_ "$MATE" forward || fail "forward failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals 1 "$(jq --arg s "$SPEC" '.receipts[$s].holds | length' "$ROOTH/state/moves.json")" "the hold is delivered in order after the choices"
  printf '{"written_at":"2026-12-23T00:01:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  out=$(launch "$MATE")
  assert_contains "$out" "rc=1" "after a Resume the tracking home still never builds a reserved spec"
  assert_contains "$out" "does not build it" "with the reason"
  out=$(launch "$ROOTH" another-task)
  assert_contains "$out" "rc=1" "another task in the building home cannot use the choices"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "after the Resume the building home launches"
  pass "a Hold reaching the tracking home stops the build, and the tracking home never becomes a second builder"
}

test_an_undelivered_record_is_not_assumed() {
  setup unreceived
  reserve_both
  choose mv-a account claude-account-2
  released
  FM_MOVES_FORWARD_ACK_SECS=0 mv_ "$MATE" forward || fail "forward failed"
  assert_equals not-received "$(res_field "$MATE" .state)" "a delivery nobody took is marked not received"
  assert_contains "$(cat "$MATE/state/.wake-queue" 2>/dev/null)" "has not been received" "and the tracking firstmate is told once"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(launch "$ROOTH")" "rc=0" "a late receipt is still honoured"
  pass "an unreceived delivery is reported, never assumed"
}

test_text_or_a_record_alone_grants_nothing() {
  local out
  setup grants
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve failed"
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(jq -r --arg s "$SPEC" '.receipts[$s].refused' "$ROOTH/state/moves.json")" "has not accepted" "a home that has not accepted refuses the delivery"
  assert_contains "$(launch "$ROOTH")" "rc=0" "and its ordinary launch is untouched"
  assert_equals "" "$(mv_ "$ROOTH" setting "$SPEC" account)" "with no delivered choice applied"
  out=$(mv_ "$ROOTH" accept "$SPEC" --tracker "$MATE" --task unprepared --repo acme/tool 2>&1) && fail "an unprepared task was accepted"
  assert_contains "$out" "not prepared" "a task with no brief here cannot be accepted"
  out=$(mv_ "$MATE" reserve "$SPEC" --builder "$TMP_ROOT/$CASE" --task "$TASK" --repo acme/tool 2>&1) && fail "a non-home was reserved"
  assert_contains "$out" "cannot reserve" "a directory that is not a local home cannot be a builder"
  pass "only the two homes' own records grant a delivery; an unaccepted, unprepared or unknown home gets nothing"
}

test_homes_without_reservations_behave_as_before() {
  local out
  setup ordinary
  assert_equals received "$(mv_ "$ROOTH" record mv-o account "$SPEC" --value claude-account-2)" "an ordinary move"
  out=$(launch "$ROOTH" any-task)
  assert_contains "$out" "rc=0" "launches as before"
  assert_contains "$out" "account=op://vault/claude-account-2/credential" "on its own move"
  out=$(mv_ "$ROOTH" launch "$SPEC" claude claude-sonnet-5-5 '' 2>&1) || fail "a launch with no task named failed: $out"
  mv_ "$ROOTH" release-check "$SPEC" --task any-task || fail "release-check refused an ordinary spec"
  [ ! -e "$ROOTH/state/.move-forward" ] || fail "an ordinary home is marked for forwarding"
  pass "with no reservation or acceptance every command behaves as before"
}

test_the_version_before_reads_the_new_records() {
  local old base
  setup oldver
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null || git -C "$ROOT" merge-base HEAD main 2>/dev/null) \
    || { pass "the version before cannot be found in this clone, so the readability check did not run"; return 0; }
  old="$TMP_ROOT/$CASE/oldbin"
  mkdir -p "$old"
  cp "$ROOT"/bin/*.sh "$old/"
  git -C "$ROOT" show "$base:bin/fm-moves.sh" > "$old/fm-moves.sh" || fail "could not read the version before"
  chmod +x "$old/fm-moves.sh"
  for h in "$ROOTH" "$MATE"; do
    FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" "$old/fm-moves.sh" list >/dev/null \
      || fail "the version before cannot read $h's record"
    FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" "$old/fm-moves.sh" touch \
      || fail "the version before cannot rewrite $h's record"
  done
  jq -e --arg s "$SPEC" '.reservations[$s] and .accepts == null' "$MATE/state/moves.json" >/dev/null || fail "the reservation was lost"
  jq -e --arg s "$SPEC" '.accepts[$s] and .receipts[$s]' "$ROOTH/state/moves.json" >/dev/null || fail "the acceptance or receipt was lost"
  assert_contains "$(FM_HOME="$ROOTH" FM_STATE_OVERRIDE="$ROOTH/state" FM_CONFIG_OVERRIDE="$ROOTH/config" \
    "$old/fm-moves.sh" launch "$SPEC" claude claude-sonnet-5-5 '')" "account=op://vault/claude-account-2/credential" \
    "the version before launches on the delivered choice"
  pass "the version before reads, rewrites and launches from the new records without losing them"
}

fm_test_run \
  test_release_delivers_both_choices_once_and_is_acknowledged \
  test_the_watcher_command_receives_at_launch_without_a_separate_pass \
  test_a_new_choice_supersedes_until_its_own_receipt_lands \
  test_a_repeated_delivery_changes_nothing \
  test_release_proof_refuses_a_changed_body_or_removed_label \
  test_missing_receipt_unsupported_receiver_and_conflict_refuse \
  test_tracker_hold_and_tracker_resume_never_build_twice \
  test_an_undelivered_record_is_not_assumed \
  test_text_or_a_record_alone_grants_nothing \
  test_homes_without_reservations_behave_as_before \
  test_the_version_before_reads_the_new_records
