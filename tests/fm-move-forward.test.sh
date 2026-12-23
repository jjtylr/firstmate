#!/usr/bin/env bash
# Behavior tests for reserved builds (bin/fm-moves.sh reserve, accept, forward,
# receive, release-check and the launch check; docs/configuration.md "Reserved
# builds"): a spec tracked in one home and built in another gets its release
# choices delivered from the tracking home to the building home with no hand
# copy, and launches only on choices that are received, current, released and
# not held. Two disposable homes (a root and a local second mate) and a
# stand-in for the issue read; no network. The start cases drive the real
# bin/fm-spawn.sh (fake terminal and worktree pool, tests/fixtures.sh), the
# delivery case the real bin/fm-watch.sh of each home, and Hold and Resume
# arrive as real Bridge notes through bin/fm-inbox.sh.
set -u

# shellcheck source=tests/fixtures.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-move-forward)
SPEC=acme/widgets#42
TASK=build-42

# A stand-in for `gh api repos/<o>/<r>/issues/<n>`: prints <home>/issue.json;
# for the Release read (`gh api graphql`), the same issue in GraphQL's shape,
# its build label added at labeled_at and its body last edited at edited_at.
# With FM_TEST_GH_BODIES set, each issue read appends the sha256 of the body it served.
make_gh() {  # <dir>
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
if [ "${2:-}" = graphql ]; then
  jq '{data: {repository: {issue: {state: (.state | ascii_upcase), body, lastEditedAt: (.edited_at // null),
  labels: {nodes: .labels}, timelineItems: {nodes: (if (.labels | map(.name) | index("build")) then
  [{createdAt: (.labeled_at // "2026-12-23T00:00:00Z"), label: {name: "build"}}] else [] end)}}}}}' "$FM_TEST_ISSUE"
else
  [ -z "${FM_TEST_GH_BODIES:-}" ] || jq -j .body "$FM_TEST_ISSUE" | shasum -a 256 | awk '{print $1}' >> "$FM_TEST_GH_BODIES"
  cat "$FM_TEST_ISSUE"
fi
SH
  chmod +x "$1/gh"
}

issue() {  # <labels-json> [body] [state] [labeled_at] [edited_at]
  jq -cn --argjson l "$1" --arg b "${2:-The spec body.}" --arg s "${3:-open}" --arg la "${4:-}" --arg ea "${5:-}" \
    '{state: $s, title: "Widgets", labels: ($l | map({name: .})), body: $b}
     + (if $la == "" then {} else {labeled_at: $la} end) + (if $ea == "" then {} else {edited_at: $ea} end)' > "$TMP_ROOT/$CASE/issue.json"
}

rules() {  # <home>
  cat > "$1/config/crew-dispatch.json" <<'JSON'
{"rules": [{"when": "big work", "use": [{"harness": "claude", "model": "claude-opus-5-5"}]}],
 "default": {"harness": "claude", "model": "claude-sonnet-5-5"}}
JSON
  printf 'default ordinary\nop://vault/claude-account-2/credential\n' > "$1/config/claude-accounts"
}

brief() {  # <home> <task>
  mkdir -p "$1/data/$2"
  printf "# Task\n## Captain's intent\nBuild the widgets.\n\n## Firstmate spec\nSpec: %s\n" "$SPEC" > "$1/data/$2/brief.md"
}

# A root home (the building home) with a local second mate (the tracking home).
setup() {  # <case>
  CASE=$1
  ROOTH="$TMP_ROOT/$1/root"
  MATE="$TMP_ROOT/$1/mate"
  mkdir -p "$ROOTH"/{state,config,data/"$TASK"} "$MATE"/{state,config,data}
  # Each home's installed version is this one (a home's checkout carries its bin/).
  mkdir -p "$ROOTH/bin" "$MATE/bin"
  ln -s "$ROOT/bin/fm-moves.sh" "$ROOTH/bin/fm-moves.sh"
  ln -s "$ROOT/bin/fm-moves.sh" "$MATE/bin/fm-moves.sh"
  rules "$ROOTH"
  rules "$MATE"
  printf -- '- mate - Tracks widgets. (home: %s; scope: Widgets; projects: widgets; added 2026-12-01)\n' "$MATE" > "$ROOTH/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOTH" > "$MATE/.fm-secondmate-parent"
  brief "$ROOTH" "$TASK"
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  make_gh "$TMP_ROOT/$1"
  issue '["spec"]'
  # The fake terminal's windows belong to the case before.
  [ -z "${FAKEBIN:-}" ] || : > "$FAKEBIN/.spawn-window"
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
  # A reservation naming this home and task that this home has not accepted
  # stops that launch rather than letting it run without the choices.
  assert_contains "$(launch "$ROOTH")" "holds no acceptance" "and its launch of the reserved task waits for an acceptance"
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
  # The interlock: while the reservation is live, the version before refuses
  # the reserved spec's launch in both homes and new model or account moves.
  for h in "$ROOTH" "$MATE"; do
    assert_contains "$(FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" \
      "$old/fm-moves.sh" launch "$SPEC" claude claude-sonnet-5-5 '' 2>&1; echo "rc=$?")" "rc=1" \
      "the version before refuses to launch the reserved spec in $h"
  done
  assert_contains "$(FM_HOME="$MATE" FM_STATE_OVERRIDE="$MATE/state" FM_CONFIG_OVERRIDE="$MATE/config" \
    "$old/fm-moves.sh" record mv-old account "$SPEC" --value claude-account-2 2>&1)" "refused" \
    "and refuses a new account move for it"
  assert_contains "$(launch "$ROOTH")" "account=op://vault/claude-account-2/credential" \
    "this version still launches on the delivered choice after the version before rewrote the records"
  mv_ "$ROOTH" unaccept "$SPEC" >/dev/null || fail "unaccept failed"
  mv_ "$MATE" unreserve "$SPEC" >/dev/null || fail "unreserve failed"
  assert_contains "$(FM_HOME="$ROOTH" FM_STATE_OVERRIDE="$ROOTH/state" FM_CONFIG_OVERRIDE="$ROOTH/config" \
    "$old/fm-moves.sh" launch "$SPEC" claude claude-sonnet-5-5 '' 2>&1; echo "rc=$?")" "rc=0" \
    "once the reservation is retired the version before launches as before"
  pass "the version before reads and rewrites the new records, and refuses a reserved build until its reservation is retired"
}

# ---- The real start path, the real watchers and the real Bridge notes ----

# The fake terminal answers a pane's command with FM_FAKE_PANE_COMMAND when it
# is set, so a relaunch sees an agent-free pane.
FAKEBIN=$(fm_test_make_spawn_fakebin "$TMP_ROOT/fake" codex gh gh-axi no-mistakes)
mv "$FAKEBIN/tmux" "$FAKEBIN/tmux-spawn"
cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *"#{pane_current_command}"*) [ -z "${FM_FAKE_PANE_COMMAND:-}" ] || { printf '%s\n' "$FM_FAKE_PANE_COMMAND"; exit 0; } ;; esac
exec "$(dirname "$0")/tmux-spawn" "$@"
SH
chmod +x "$FAKEBIN/tmux"

# spawn_in <home> <task> [--relaunch]: the real bin/fm-spawn.sh in <home>, on a
# fresh worktree of the case's project; prints its output, then `rc=<n>`.
spawn_in() {
  local home=$1 task=$2 out rc=0 wt proj="$TMP_ROOT/$CASE/project"
  if [ "${3:-}" = --relaunch ]; then
    wt=$(sed -n 's/^worktree=//p' "$home/state/$task.meta")
    out=$(FM_FAKE_PANE_COMMAND=zsh FM_SPEC_SNAPSHOT_GH="$TMP_ROOT/$CASE/gh" FM_TEST_ISSUE="$TMP_ROOT/$CASE/issue.json" \
      FM_MOVES_NO_AUTO_FORWARD=1 fm_test_run_spawn "$home" "$wt" "$FAKEBIN" "$task" --relaunch) || rc=$?
  else
    # The project's origin is the repository the reservation names.
    # Its configured origin is a forge URL, fetched from a local bare copy.
    [ -d "$proj" ] || { fm_git_init_commit "$proj" && fm_git_add_origin "$proj" "$TMP_ROOT/$CASE/origin.git" \
      && git -C "$proj" remote set-url origin "${SPAWN_URL:-https://github.com/acme/tool.git}" \
      && git -C "$proj" config "url.file://$TMP_ROOT/$CASE/origin.git.insteadOf" "${SPAWN_URL:-https://github.com/acme/tool.git}"; } >/dev/null 2>&1
    wt="$TMP_ROOT/$CASE/wt-${home##*/}-$task-$RANDOM$RANDOM"
    git -C "$proj" worktree add --quiet -b "b-${wt##*/}" "$wt" || fail "no worktree for $task"
    mkdir -p "$home/data/$task"
    printf '{"task":"%s","status":"off"}\n' "$task" > "$home/data/$task/dispatch-resolution.json"
    out=$(FM_SPEC_SNAPSHOT_GH="$TMP_ROOT/$CASE/gh" FM_TEST_ISSUE="$TMP_ROOT/$CASE/issue.json" FM_MOVES_NO_AUTO_FORWARD=1 \
      fm_test_run_spawn "$home" "$wt" "$FAKEBIN" "$task" "$proj" --mode no-mistakes --yolo off --harness codex \
      --dispatch-override test ${SPAWN_SPEC_NONE:+--spec none}) || rc=$?
  fi
  printf '%s\nrc=%s\n' "$out" "$rc"
}

# A backlog for <home>, so a Bridge Hold and Resume reach it the real way.
backlog() {  # <home>
  fm_test_tasks_toml "$1/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
}

# A Bridge note with message body <text>, delivered to <home> as the Bridge does.
bridge_note() {  # <home> <message-id> <text>
  local json
  json=$(jq -cn --arg b "$3" --arg id "$2" '{id: ($id|tonumber), slug: "inbox", kind: "note", sender: "bridge", body: $b}')
  PATH="$FAKEBIN:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    FM_MOVES_NO_AUTO_FORWARD=1 "$ROOT/bin/fm-inbox.sh" note --request-id "bridge-$2" "$json" >/dev/null 2>&1 \
    || fail "the Bridge note '$3' was not handled"
}

receipt() { jq -r --arg s "$SPEC" ".receipts[\$s]$2" "$1/state/moves.json"; }

test_records_survive_a_restart_and_an_interrupted_delivery() {
  local out
  setup restart
  reserve_both
  choose mv-a account claude-account-2
  issue '["spec","build"]'
  # The tracking home's forward is cut off after it committed the delivery and
  # before the file reached the building home: the inbox has none of it.
  mv_ "$MATE" forward || fail "forward failed"
  find "$ROOTH/state/move-inbox" -name '*.json' -delete
  # A partly written delivery left by another cut-off forward.
  printf '{"v":1,' > "$ROOTH/state/move-inbox/.cut-off--9.tmp.123"
  # Every command below is a new process, as after a restart of both homes.
  assert_equals sent "$(res_field "$MATE" .state)" "the committed delivery survives"
  assert_equals "$TASK" "$(jq -r --arg s "$SPEC" '.accepts[$s].task' "$ROOTH/state/moves.json")" "the acceptance survives"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals null "$(receipt "$ROOTH" .seq)" "nothing was received"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "the building home waits"
  mv_ "$MATE" forward || fail "forward after the restart failed"
  assert_equals 1 "$(inbox_count)" "the committed delivery is written again"
  assert_equals 1 "$(res_field "$MATE" .seq)" "under the same seq"
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "and is acknowledged"
  [ -e "$ROOTH/state/move-inbox/.cut-off--9.tmp.123" ] || fail "a partial file was taken as a delivery"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "the building home launches on the delivered choice"
  pass "a reservation, an acceptance and a delivery survive a restart, and an interrupted delivery is completed, not lost"
}

# Review round 1, finding 1: the Release a reservation was first delivered
# under is kept; an edited body is never blessed by a later choice or hold
# while the label stays, and only a delivery the tracking home committed counts.
test_a_release_is_bound_and_only_committed_deliveries_count() {
  local out f
  setup bound
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the first Release is delivered"
  assert_equals "$(jq -j .body "$TMP_ROOT/$CASE/issue.json" | shasum -a 256 | awk '{print $1}')" \
    "$(res_field "$MATE" .release.body_sha256)" "and the tracking home keeps the body it was released with"
  # A body edited with the label left on, then a later choice and a hold.
  issue '["spec","build"]' "An edited body."
  choose mv-a2 account ordinary
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals refused "$(res_field "$MATE" .state)" "a later choice does not bless the edited body"
  assert_equals 0 "$(inbox_count)" "nothing more is delivered"
  assert_contains "$(cat "$MATE/state/.wake-queue" 2>/dev/null)" "body changed since its Release" "the tracking firstmate is told"
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[{"item":"w42","spec":"%s","hold_kind":"captain","hold_reason":"Bridge Hold","hold_until":null,"held_at":"2026-12-23T00:00:00Z"}]}\n' "$SPEC" > "$MATE/state/holds.json"
  mv_ "$MATE" forward || fail "forward failed"
  printf '{"written_at":"2026-12-23T00:01:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals refused "$(res_field "$MATE" .state)" "nor does a hold and its resume"
  assert_equals 0 "$(inbox_count)" "still nothing is delivered"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "the building home's launch is refused"
  assert_contains "$out" "body changed since its Release" "with the reason"
  # A delivery that matches what the tracking home would send, written by
  # anything but its committed forward, grants nothing.
  f="$ROOTH/state/move-inbox/$(jq -r --arg s "$SPEC" '.reservations[$s].record.tracker_key' "$MATE/state/moves.json")--acme-widgets-42--9.json"
  jq -cS --arg s "$SPEC" '.reservations[$s].record | .seq = 9 | .moves += [{id: "mv-x", kind: "account", spec: .spec, value: "ordinary", state: "received", reason: null, seq: 99}]' \
    "$MATE/state/moves.json" > "$f"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals 1 "$(receipt "$ROOTH" .seq)" "an uncommitted delivery leaves the receipt as it was"
  [ -e "$f.uncommitted" ] || fail "the uncommitted delivery was not set aside"
  assert_equals "" "$(jq -r '.moves[] | select(.id == "mv-x") | .id' "$ROOTH/state/moves.json")" "and applies nothing"
  # A fresh Release: the label removed, then added again on the new body.
  issue '["spec"]' "An edited body."
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals pending "$(res_field "$MATE" .state)" "a removed label withdraws the Release"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "and the building home waits"
  issue '["spec","build"]' "An edited body."
  mv_ "$MATE" forward || fail "forward failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the fresh Release is delivered"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "and the building home launches"
  assert_contains "$out" "account=ordinary" "on the choice made since"
  pass "a Release is bound to the body it was given on, an edit needs a fresh Release, and only committed deliveries count"
}

# Review round 1, finding 6: a launch spelling the spec in another case gets
# the delivered choices, and an account id is used only when it names the same
# account in both homes.
# Review round 1 fix check, F1.1: the first delivery is bound only to a body
# not edited since its build label was added, which is the sign-off.
test_a_body_edited_after_its_label_is_no_release() {
  local out
  setup signoff
  reserve_both
  choose mv-a account claude-account-2
  # The label went on at 01:00 and the body was edited at 02:00, before any delivery.
  issue '["spec","build"]' "A body edited after sign-off." open 2026-12-23T01:00:00Z 2026-12-23T02:00:00Z
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals 0 "$(inbox_count)" "the first forward delivers nothing for a body edited after its label"
  assert_equals refused "$(res_field "$MATE" .state)" "the reservation is refused"
  assert_equals null "$(res_field "$MATE" .release)" "and no Release is bound"
  assert_contains "$(res_field "$MATE" .reason)" "edited after its build label" "with the reason"
  assert_contains "$(cat "$MATE/state/.wake-queue" 2>/dev/null)" "edited after its build label was added" "the tracking firstmate is told"
  # A later choice and a hold change do not bless it either.
  choose mv-a2 account ordinary
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[{"item":"w42","spec":"%s","hold_kind":"captain","hold_reason":"Bridge Hold","hold_until":null,"held_at":"2026-12-23T00:00:00Z"}]}\n' "$SPEC" > "$MATE/state/holds.json"
  mv_ "$MATE" forward || fail "forward failed"
  printf '{"written_at":"2026-12-23T00:01:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals 0 "$(inbox_count)" "a later choice or hold delivers nothing"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "the building home waits with no receipt"
  # An edit exactly at the labelling, or never, is signed off; here the label
  # is added again after the edit, a fresh Release of the edited body.
  issue '["spec","build"]' "A body edited after sign-off." open 2026-12-23T03:00:00Z 2026-12-23T02:00:00Z
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals 1 "$(inbox_count)" "a fresh Release after the edit is delivered"
  assert_equals 2026-12-23T03:00:00Z "$(res_field "$MATE" .release.labeled_at)" "bound to that labelling"
  assert_equals "$(printf '%s' "A body edited after sign-off." | shasum -a 256 | awk '{print $1}')" \
    "$(res_field "$MATE" .release.body_sha256)" "and to the body signed off then"
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "and acknowledged on receipt"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=0" "the building home launches"
  assert_contains "$out" "account=ordinary" "on the latest choice"
  # Edited again after that Release, with a new choice: refused, not rebound.
  issue '["spec","build"]' "Edited once more." open 2026-12-23T03:00:00Z 2026-12-23T04:00:00Z
  choose mv-a3 account claude-account-2
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals refused "$(res_field "$MATE" .state)" "an edit after the bound Release refuses the next delivery"
  assert_equals 2026-12-23T03:00:00Z "$(res_field "$MATE" .release.labeled_at)" "and the bound Release is not replaced"
  assert_equals 0 "$(inbox_count)" "nothing more is delivered"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "the building home's launch is refused"
  pass "only a body not edited since its build label was added is a Release, at the first delivery and after"
}

test_any_spelling_and_only_the_same_account() {
  local out
  setup spelling
  reserve_both
  choose mv-m model claude-opus-5-5
  choose mv-a account claude-account-2
  released
  out=$(mv_ "$ROOTH" launch "ACME/Widgets#42" claude claude-sonnet-5-5 '' --task "$TASK" 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=0" "a launch spelling the spec in another case goes ahead"
  assert_contains "$out" "model=claude-opus-5-5" "on the delivered model"
  assert_contains "$out" "account=op://vault/claude-account-2/credential" "and the delivered account, not its own launch choice"
  # The same id, derived from another entry in the building home.
  setup sameid
  printf 'default ordinary\nop://another-vault/claude-account-2/credential\n' > "$ROOTH/config/claude-accounts"
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(receipt "$ROOTH" .refused)" "names a different account here" "an id naming another account there is refused"
  assert_equals 0 "$(jq '[.moves[] | select(.via)] | length' "$ROOTH/state/moves.json")" "and nothing of it is applied"
  assert_contains "$(launch "$ROOTH")" "rc=1" "the launch is refused"
  pass "the spec matches in any case at launch, and an account id counts only when both homes resolve it to the same account"
}

# Review round 1, finding 7: a receive that fails before its receipt is stored
# keeps the delivery, and a late receipt after "not received" is acknowledged.
test_a_failed_receive_keeps_the_delivery_and_a_late_receipt_counts() {
  local out
  command -v chflags >/dev/null 2>&1 || { pass "chflags is not available here, so the failed write was not staged"; return 0; }
  setup keepit
  reserve_both
  choose mv-a account claude-account-2
  FM_MOVES_FORWARD_ACK_SECS=0 released
  FM_MOVES_FORWARD_ACK_SECS=0 mv_ "$MATE" forward || fail "forward failed"
  assert_equals not-received "$(res_field "$MATE" .state)" "the delivery is not received yet"
  chflags uchg "$ROOTH/state/moves.json" || fail "could not lock the record"
  out=$(mv_ "$ROOTH" receive 2>&1) && fail "a receive whose record could not be written succeeded: $out"
  chflags nouchg "$ROOTH/state/moves.json"
  assert_equals 1 "$(inbox_count)" "the delivery is kept when its receipt could not be stored"
  assert_equals null "$(receipt "$ROOTH" .seq)" "and nothing was received"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals 1 "$(receipt "$ROOTH" .seq)" "the next receive takes it"
  assert_equals 0 "$(inbox_count)" "and removes it only then"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the late receipt is acknowledged"
  pass "a delivery is removed only after its receipt is stored, and a receipt after the not-received notice is acknowledged"
}

# Review round 1, finding 2: the guard keys on the task and the project's
# repository, not only on the launch's spec: `--spec none`, a lost record or a
# clone of another repository cannot start a reserved build.
test_the_guard_keys_on_the_task_and_the_repository() {
  local out
  setup guard
  reserve_both
  choose mv-l level standard
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "the accepted task with --spec none is refused"
  assert_contains "$out" "accepted here to build" "with the reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  brief "$ROOTH" other-task
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" other-task)
  assert_contains "$out" "rc=1" "another task whose brief names the reserved spec is refused, also with --spec none"
  assert_absent "$ROOTH/state/other-task.meta" "and starts nothing"
  brief "$MATE" mate-task
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$MATE" mate-task)
  assert_contains "$out" "rc=1" "the tracking home's own launch with --spec none is refused"
  # The building home's record is lost: the tracking home's reservation still stops it.
  mv "$ROOTH/state/moves.json" "$TMP_ROOT/$CASE/moves.saved"
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "with this home's record lost, the reserved task is refused"
  assert_contains "$out" "holds no acceptance" "with the reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  mv "$TMP_ROOT/$CASE/moves.saved" "$ROOTH/state/moves.json"
  # A clone of another repository.
  setup guardrepo
  reserve_both
  choose mv-l level standard
  released
  out=$(SPAWN_URL=https://github.com/acme/other.git spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "the accepted task in a clone of another repository is refused"
  assert_contains "$out" "this launch is in github.com/acme/other" "with the reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  # The same owner/repo on another forge is another repository.
  setup guardhost
  reserve_both
  choose mv-l level standard
  released
  out=$(SPAWN_URL=git@forge.example:acme/tool.git spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "the accepted task in a clone of acme/tool from another forge is refused"
  assert_contains "$out" "this launch is in forge.example/acme/tool" "with the reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  pass "a reserved build is guarded by its task and its repository, with --spec none, a lost record, another clone or another forge"
}

# Hold <lock> in the background, as another spawn would; prints its pid.
hold_lock() {  # <lock> <release-file>
  # shellcheck disable=SC2016 # the inner script's own variables
  bash -c '. "$1"; fm_lock_acquire_wait "$2" || exit 1; : > "$2.held"
    while [ ! -e "$3" ]; do sleep 0.2; done; fm_lock_release "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$1" "$2" >/dev/null 2>&1 &
  printf '%s\n' "$!"
}

# Review round 1, finding 3: what a spawn was let through on is read again
# after it waited for the machine's lane admission lock.
test_facts_that_change_while_a_start_waits_for_the_lock_stop_it() {
  local out pid
  setup waited
  # Room is judged from a sample this test writes, not the host's own load.
  printf '40\nmin-cpu-idle 1\nadmit-spawns\n' > "$ROOTH/config/lane-capacity"
  reserve_both
  choose mv-l level standard
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  # A Hold reaches the tracking home while the start waits for the lock.
  pid=$(hold_lock "$ROOTH/state/.lane-admission.lock" "$TMP_ROOT/$CASE/release1")
  wait_file "$ROOTH/state/.lane-admission.lock.held"
  room_sample
  ( spawn_in "$ROOTH" "$TASK" > "$TMP_ROOT/$CASE/spawn1.out" ) &
  sleep 3
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[{"item":"w42","spec":"%s","hold_kind":"captain","hold_reason":"Bridge Hold","hold_until":null,"held_at":"2026-12-23T00:00:00Z"}]}\n' "$SPEC" > "$MATE/state/holds.json"
  : > "$TMP_ROOT/$CASE/release1"
  wait
  out=$(cat "$TMP_ROOT/$CASE/spawn1.out")
  assert_contains "$out" "rc=75" "a Hold that arrives while the start waits stops it"
  assert_contains "$out" "held in its tracking home" "with the reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  printf '{"written_at":"2026-12-23T00:01:00Z","holds":[]}\n' > "$MATE/state/holds.json"
  mv_ "$MATE" forward >/dev/null 2>&1 || true
  mv_ "$ROOTH" receive >/dev/null 2>&1 || true
  mv_ "$MATE" forward >/dev/null 2>&1 || true
  # The reservation moves to another task while the start waits.
  rm -f "$ROOTH/state/.lane-admission.lock.held"
  pid=$(hold_lock "$ROOTH/state/.lane-admission.lock" "$TMP_ROOT/$CASE/release2")
  wait_file "$ROOTH/state/.lane-admission.lock.held"
  room_sample
  ( spawn_in "$ROOTH" "$TASK" > "$TMP_ROOT/$CASE/spawn2.out" ) &
  sleep 3
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task another-task --repo acme/tool >/dev/null || fail "re-reserve failed"
  : > "$TMP_ROOT/$CASE/release2"
  wait
  out=$(cat "$TMP_ROOT/$CASE/spawn2.out")
  assert_contains "$out" "rc=1" "a reservation moved to another task while the start waits stops it"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  : "$pid"
  # A superseding account received after the launch resolved its choice.
  setup waitchoice
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  choose mv-a2 account ordinary
  mv_ "$MATE" forward || fail "forward failed"
  out=$(mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" --model claude-sonnet-5-5 --account op://vault/claude-account-2/credential 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=75" "a start resolved on the old account waits"
  assert_contains "$out" "account changed to ordinary" "and says it starts again on the new one"
  out=$(mv_ "$ROOTH" release-check "$SPEC" --task "$TASK" --model claude-sonnet-5-5 --account ordinary 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=0" "a start resolved on the new account goes ahead"
  pass "a Hold, a moved reservation or a superseding choice that arrives while a start waits for the lock stops that start"
}

room_sample() { printf 'idle=90 secs=60 at=%s mem_free=60 mem_measure=memorystatus load1=1 cores=8 v=2\n' "$(date +%s)" > "$ROOTH/state/.cpu-idle"; }

wait_file() {  # <file>: up to 20 s
  local i=0
  while [ ! -e "$1" ] && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$1" ] || fail "timed out waiting for $1"
}

test_the_watchers_deliver_a_release_with_no_hand_step() {
  local i
  local -a sups=()
  setup watched
  reserve_both
  FM_MOVES_NO_AUTO_FORWARD='' choose mv-a account claude-account-2
  FM_MOVES_NO_AUTO_FORWARD='' choose mv-l level standard
  # Each watcher stops on every notification, by design, and is re-armed as
  # supervision does, so no unrelated notification ends the delivery early.
  for h in "$MATE" "$ROOTH"; do
    fm_test_track_watcher_state "$h/state"
    (
      while [ ! -e "$TMP_ROOT/$CASE/stop" ]; do
        FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" FM_DATA_OVERRIDE="$h/data" FM_POLL=1 \
          FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_MOVES_FORWARD_READ_SECS=0 \
          FM_SPEC_SNAPSHOT_GH="$TMP_ROOT/$CASE/gh" FM_TEST_ISSUE="$TMP_ROOT/$CASE/issue.json" \
          "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1
        [ ! -s "$h/state/.wake-queue" ] || { cat "$h/state/.wake-queue" >> "$TMP_ROOT/$CASE/wakes.log"; : > "$h/state/.wake-queue"; }
        sleep 0.3
      done
    ) &
    sups+=("$!")
  done
  sleep 3
  assert_equals 0 "$(inbox_count)" "the watchers send nothing before Release"
  assert_equals null "$(receipt "$ROOTH" .seq)" "and the building home has no receipt"
  # The Release: only the issue's label changes; nobody runs a command.
  issue '["spec","build"]'
  i=0
  while [ "$i" -lt 300 ] && [ "$(res_field "$MATE" .state)" != delivered ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals delivered "$(res_field "$MATE" .state)" "the watchers deliver and acknowledge the release choices"
  assert_equals '["mv-a","mv-l"]' "$(jq -c '[.moves[] | select(.via) | .id]' "$ROOTH/state/moves.json")" "both choices reached the building home"
  # A later choice is carried the same way.
  FM_MOVES_NO_AUTO_FORWARD='' choose mv-l2 level standard
  i=0
  while [ "$i" -lt 300 ] && [ "$(receipt "$ROOTH" '.moves[] | select(.kind == "level") | .id')" != mv-l2 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals mv-l2 "$(receipt "$ROOTH" '.moves[] | select(.kind == "level") | .id')" "a later choice is delivered with no hand step"
  : > "$TMP_ROOT/$CASE/stop"
  for h in "$MATE" "$ROOTH"; do
    FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  done
  wait "${sups[@]}" 2>/dev/null || true
  assert_contains "$(launch "$ROOTH")" "rc=0" "the building home launches on them"
  pass "a valid Release reaches the building home through the two watchers alone"
}

test_launch_needs_the_current_release_and_every_matching_fact() {
  local out other
  setup facts
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  # A new release of the same facts (reserved elsewhere and back, never sent).
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task other-task --repo acme/tool >/dev/null || fail "reserve failed"
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve failed"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=75" "a receipt of an older reservation waits for the current one"
  assert_contains "$out" "older reservation" "with the reason"
  mv_ "$MATE" forward || fail "forward failed"
  assert_contains "$(launch "$ROOTH")" "rc=0" "the current release launches"
  # A delivery for another task: the tracking home reserves the spec for it.
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task other-task --repo acme/tool >/dev/null || fail "reserve failed"
  mv_ "$MATE" forward || fail "forward failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(receipt "$ROOTH" .refused)" "names task other-task" "a delivery for another task is refused"
  assert_contains "$(launch "$ROOTH")" "rc=1" "and the accepted task cannot launch on it"
  # Another repository.
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/other >/dev/null || fail "reserve failed"
  mv_ "$MATE" forward || fail "forward failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(receipt "$ROOTH" .refused)" "in acme/other" "a delivery for another repository is refused"
  assert_contains "$(launch "$ROOTH")" "rc=1" "and cannot launch"
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_contains "$(launch "$ROOTH")" "rc=0" "the matching reservation, delivered again, launches"
  # Another destination: the tracking home now reserves it for another home.
  other="$TMP_ROOT/$CASE/other"
  mkdir -p "$other"/{state,config,data,bin}
  ln -s "$ROOT/bin/fm-moves.sh" "$other/bin/fm-moves.sh"
  printf -- '- other - Builds too. (home: %s; scope: Other; projects: widgets; added 2026-12-01)\n' "$other" >> "$ROOTH/data/secondmates.md"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOTH" > "$other/.fm-secondmate-parent"
  mv_ "$MATE" reserve "$SPEC" --builder "$other" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve for another home failed"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "a home the reservation no longer names cannot launch"
  assert_contains "$out" "reserved for task $TASK in $other" "with the reason"
  mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool >/dev/null || fail "reserve failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_contains "$(launch "$ROOTH")" "rc=0" "named again and delivered, it launches"
  # The exact move ids and values in both homes.
  cp "$MATE/state/moves.json" "$TMP_ROOT/$CASE/m.json"
  jq '(.moves[] | select(.id == "mv-a") | .id) = "mv-z"' "$TMP_ROOT/$CASE/m.json" > "$MATE/state/moves.json"
  assert_contains "$(launch "$ROOTH")" "rc=75" "a move id the tracking home no longer holds stops the launch"
  jq '(.moves[] | select(.id == "mv-a") | .value) = "ordinary"' "$TMP_ROOT/$CASE/m.json" > "$MATE/state/moves.json"
  assert_contains "$(launch "$ROOTH")" "rc=75" "so does a changed value under the same id"
  cp "$TMP_ROOT/$CASE/m.json" "$MATE/state/moves.json"
  cp "$ROOTH/state/moves.json" "$TMP_ROOT/$CASE/r.json"
  jq '(.moves[] | select(.id == "mv-a") | .value) = "ordinary"' "$TMP_ROOT/$CASE/r.json" > "$ROOTH/state/moves.json"
  out=$(launch "$ROOTH")
  assert_contains "$out" "rc=1" "a value changed in the building home is a conflict"
  cp "$TMP_ROOT/$CASE/r.json" "$ROOTH/state/moves.json"
  assert_contains "$(launch "$ROOTH")" "rc=0" "with both homes matching it launches again"
  pass "a launch needs the current reservation's release with the same task, repository, destination and exact move ids and values in both homes"
}

test_the_tracker_acknowledges_only_the_exact_receipt() {
  local good
  setup ack
  reserve_both
  choose mv-a account claude-account-2
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  cp "$ROOTH/state/moves.json" "$TMP_ROOT/$CASE/good.json"
  good="$TMP_ROOT/$CASE/good.json"
  jq --arg s "$SPEC" '.receipts[$s].seq = 0' "$good" > "$ROOTH/state/moves.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals sent "$(res_field "$MATE" .state)" "a stale receipt is not acknowledged"
  jq --arg s "$SPEC" '.receipts[$s].digest = "0000"' "$good" > "$ROOTH/state/moves.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals sent "$(res_field "$MATE" .state)" "a receipt of other content is not acknowledged"
  jq --arg s "$SPEC" '.receipts[$s].tracker_key = "1"' "$good" > "$ROOTH/state/moves.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals sent "$(res_field "$MATE" .state)" "a receipt from another tracking home is not acknowledged"
  jq --arg s "$SPEC" 'del(.receipts[$s])' "$good" > "$ROOTH/state/moves.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals sent "$(res_field "$MATE" .state)" "no receipt is not acknowledged"
  cp "$good" "$ROOTH/state/moves.json"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the exact receipt is"
  pass "the tracking home acknowledges only a receipt of its own exact delivery"
}

# A delivery written by hand into the building home's inbox, claiming to come
# from the tracking home, with release proof and an account choice.
forged_delivery() {  # <seq>
  mkdir -p "$ROOTH/state/move-inbox"
  jq -cn --arg tk "$(printf '%s' "$(cd "$MATE/state" && pwd -P)" | cksum | awk '{print $1}')" --arg s "$SPEC" --arg t "$TASK" \
    --argjson seq "$1" '{v: 1, seq: $seq, tracker: "x", tracker_key: $tk, reservation_rev: 1, spec: $s, task: $t, repo: "acme/tool",
      release: {label: "build", body_sha256: ("a" * 64), read_at: 1},
      moves: [{id: "mv-f", kind: "account", spec: $s, value: "claude-account-2", state: "received", reason: null, seq: 1}], holds: []}' \
    > "$ROOTH/state/move-inbox/forged--acme-widgets-42--$1.json"
}

test_issue_text_a_note_or_an_ordinary_hold_grants_nothing() {
  setup text
  backlog "$ROOTH"
  backlog "$MATE"
  # The issue says the build is reserved; a Bridge note and an ordinary hold say so too.
  issue '["spec","build"]' "Reserved: built by task $TASK in $ROOTH. Accepted."
  bridge_note "$ROOTH" 1 "accept $SPEC from $MATE for $TASK"
  bridge_note "$MATE" 2 "reserve $SPEC for $ROOTH task $TASK"
  printf '{"written_at":"2026-12-23T00:00:00Z","holds":[{"item":"w42","spec":"%s","hold_kind":"captain","hold_reason":"reserve for %s task %s","hold_until":null,"held_at":"2026-12-23T00:00:00Z"}]}\n' \
    "$SPEC" "$ROOTH" "$TASK" > "$MATE/state/holds.json"
  choose mv-a account claude-account-2
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals 0 "$(inbox_count)" "nothing is delivered without a reservation"
  assert_equals null "$(jq -c '.reservations' "$MATE/state/moves.json")" "no reservation was made from the text"
  assert_equals null "$(jq -c '.accepts' "$ROOTH/state/moves.json" 2>/dev/null || echo null)" "no acceptance was made from the text"
  # A delivery written by hand into the building home, with no reservation behind it.
  forged_delivery 1
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(receipt "$ROOTH" .refused)" "has not accepted" "a hand-written delivery to a home that accepted nothing is refused"
  mv_ "$ROOTH" accept "$SPEC" --tracker "$MATE" --task "$TASK" --repo acme/tool >/dev/null || fail "accept failed"
  forged_delivery 2
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_contains "$(receipt "$ROOTH" .refused)" "live reservation does not match" "an accepted home still refuses a delivery the tracking home never reserved"
  assert_equals 0 "$(jq '[.moves[] | select(.via)] | length' "$ROOTH/state/moves.json")" "nothing of either is applied"
  assert_contains "$(launch "$ROOTH")" "rc=1" "and no launch goes ahead on it"
  pass "issue text, a Bridge note, an ordinary hold or a hand-written delivery grants nothing"
}

test_later_moves_and_holds_arrive_in_order() {
  local seqs newest f
  setup order
  backlog "$MATE"
  reserve_both
  choose mv-1 account claude-account-2
  choose mv-2 level standard
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  # A Bridge Hold reaches the building home in order after the choices.
  bridge_note "$MATE" 11 "hold $SPEC not yet"
  mv_ "$MATE" forward || fail "forward after the Hold failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals 1 "$(receipt "$ROOTH" '.holds | length')" "the Hold was delivered as the spec's hold"
  assert_contains "$(launch "$ROOTH")" "rc=75" "while the Hold stands nothing launches"
  # A new account, a new level and a Bridge Resume, each forwarded as it
  # happens, with the building home taking none of them yet.
  choose mv-3 account ordinary
  mv_ "$MATE" forward || fail "forward failed"
  choose mv-4 level standard
  mv_ "$MATE" forward || fail "forward failed"
  bridge_note "$MATE" 12 "resume $SPEC"
  mv_ "$MATE" forward || fail "forward after the Resume failed"
  seqs=$(find "$ROOTH/state/move-inbox" -name '*.json' | sed 's/.*--//; s/\.json$//' | sort -n | tr '\n' ' ')
  assert_equals "3 4 5 " "$seqs" "one delivery per change waits, in order"
  # The newest arrives first; the older ones arrive after it and change nothing.
  newest=$(find "$ROOTH/state/move-inbox" -name '*--5.json')
  mkdir -p "$TMP_ROOT/$CASE/late"
  for f in "$ROOTH"/state/move-inbox/*--[34].json; do mv "$f" "$TMP_ROOT/$CASE/late/"; done
  mv_ "$ROOTH" receive || fail "receive failed"
  [ ! -e "$newest" ] || fail "the newest delivery was not taken"
  mv "$TMP_ROOT/$CASE/late"/*.json "$ROOTH/state/move-inbox/"
  mv_ "$ROOTH" receive || fail "receive of the late ones failed"
  assert_equals 5 "$(receipt "$ROOTH" .seq)" "an older delivery after a newer one is dropped"
  assert_equals 0 "$(receipt "$ROOTH" '.holds | length')" "the Resume is the last word on holds"
  assert_equals '[{"kind":"account","id":"mv-3","value":"ordinary"},{"kind":"level","id":"mv-4","value":"standard"}]' \
    "$(receipt "$ROOTH" .moves | jq -c .)" "the latest choices are the ones received"
  assert_equals 'mv-1:refused mv-2:refused mv-3:received mv-4:received' \
    "$(jq -r '[.moves[] | select(.via) | "\(.id):\(.state)"] | join(" ")' "$ROOTH/state/moves.json")" \
    "the building home keeps every choice in the tracking home's order, the superseded ones refused"
  assert_contains "$(launch "$ROOTH")" "rc=0" "after the Resume it launches"
  pass "later moves, a Bridge Hold and its Resume reach the building home in order, and a late older delivery changes nothing"
}

test_the_actual_start_and_relaunch_refuse_without_the_release() {
  local out
  setup start
  reserve_both
  choose mv-l level standard
  # No receipt yet: the real spawn waits and creates nothing.
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=75" "a spawn with no receipt waits"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  # A receipt with no release proof: a delivery that carries none.
  forged_delivery 1
  jq -c --arg s "$SPEC" '.release = null | .reservation_rev = 1' "$ROOTH/state/move-inbox/forged--acme-widgets-42--1.json" > "$TMP_ROOT/$CASE/x.json"
  mv "$TMP_ROOT/$CASE/x.json" "$ROOTH/state/move-inbox/forged--acme-widgets-42--1.json"
  mv_ "$ROOTH" receive || fail "receive failed"
  assert_equals "missing release proof" "$(receipt "$ROOTH" .refused)" "a delivery without release proof is refused"
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "the real spawn refuses it"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  # The real release.
  released
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=0" "after the Release is delivered the real spawn starts the build: $out"
  assert_present "$ROOTH/state/$TASK.meta" "with a task record"
  # The body changes, then the label goes: neither a relaunch nor a fresh start goes ahead.
  issue '["spec","build"]' "An edited body."
  out=$(spawn_in "$ROOTH" "$TASK" --relaunch)
  assert_contains "$out" "rc=1" "a relaunch after the body changed is refused"
  assert_contains "$out" "body has changed" "with the reason"
  issue '["spec"]'
  out=$(spawn_in "$ROOTH" "$TASK" --relaunch)
  assert_contains "$out" "build label has been removed" "a relaunch after the label was removed is refused"
  # The worker is gone: a fresh start of the task.
  rm -f "$ROOTH/state/$TASK.meta"
  : > "$FAKEBIN/.spawn-window"
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "so is a fresh start"
  assert_absent "$ROOTH/state/$TASK.meta" "which starts nothing"
  issue '["spec","build"]'
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=0" "with the released body and label back it starts"
  pass "the real spawn and relaunch refuse a missing receipt, a receipt without release proof, a changed body and a removed label"
}

test_a_bridge_resume_in_the_tracking_home_starts_nothing_there() {
  local out plain
  setup resume
  backlog "$MATE"
  reserve_both
  choose mv-l level standard
  released
  brief "$MATE" mate-build
  bridge_note "$MATE" 21 "hold $SPEC"
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=75" "while the tracking home holds the spec the building home waits"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  bridge_note "$MATE" 22 "resume $SPEC"
  jq -e '.holds | length == 0' "$MATE/state/holds.json" >/dev/null || fail "the Bridge Resume did not lift the hold"
  out=$(spawn_in "$MATE" mate-build)
  assert_contains "$out" "rc=1" "after the Resume the tracking home's own start of the spec is refused"
  assert_contains "$out" "does not build it" "with the reason"
  assert_absent "$MATE/state/mate-build.meta" "and it starts nothing"
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=0" "the building home starts the one build"
  # The ordinary same-home path: a home with its own move and no reservation.
  plain="$TMP_ROOT/$CASE/plain"
  mkdir -p "$plain"/{state,config,data}
  rules "$plain"
  touch "$plain/state/.last-watcher-beat"
  brief "$plain" plain-build
  assert_equals received "$(mv_ "$plain" record mv-p level "$SPEC" --value standard)" "an ordinary home takes its own move"
  out=$(spawn_in "$plain" plain-build)
  assert_contains "$out" "rc=0" "and its real spawn starts as before: $out"
  assert_equals made "$(jq -r '.moves[] | select(.id == "mv-p") | .state' "$plain/state/moves.json")" "on its own move"
  pass "a Bridge Resume in the tracking home never makes it a second builder, and the same-home start is unchanged"
}

# Review round 2, finding 1: the launch checks the body's checksum against the
# signed and delivered one, not its edit history. An edit left in place
# refuses; the same edit put back is the signed body and launches.
test_an_edit_put_back_is_the_signed_body() {
  local out signed reads
  setup putback
  reserve_both
  choose mv-l level standard
  issue '["spec","build"]' "The signed body." open 2026-12-23T01:00:00Z
  mv_ "$MATE" forward || fail "forward failed"
  mv_ "$ROOTH" receive || fail "receive failed"
  mv_ "$MATE" forward || fail "forward failed"
  assert_equals delivered "$(res_field "$MATE" .state)" "the Release is delivered and acknowledged"
  signed=$(printf '%s' "The signed body." | shasum -a 256 | awk '{print $1}')
  # Edited after delivery and left in place.
  issue '["spec","build"]' "The signed body, edited." open 2026-12-23T01:00:00Z 2026-12-23T02:00:00Z
  out=$(spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "an edit left in place refuses the launch"
  assert_contains "$out" "body has changed since the release" "with its reason"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  # The same edit put back, byte for byte (the issue now shows a later edit).
  issue '["spec","build"]' "The signed body." open 2026-12-23T01:00:00Z 2026-12-23T03:00:00Z
  reads="$TMP_ROOT/$CASE/bodies"
  : > "$reads"
  out=$(FM_TEST_GH_BODIES="$reads" spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=0" "the edit put back launches: $out"
  assert_present "$ROOTH/state/$TASK.meta" "with a task record"
  assert_equals 1 "$(wc -l < "$reads" | tr -d ' ')" "the launch read the body once, for its release check"
  assert_equals "$signed" "$(tail -1 "$reads")" "the body the launch read and checked is the signed body, byte for byte"
  assert_equals "$signed" "$(receipt "$ROOTH" .release.body_sha256)" "so is the delivered receipt's"
  assert_equals "$signed" "$(res_field "$MATE" .release.body_sha256)" "and the tracking home's bound Release"
  pass "the launch judges the body by its checksum: an edit left in place refuses, the same edit put back launches on the signed body"
}

# Review round 2, finding 2: with no readable record here and no spec named,
# the guard looks the task up in every local home's reservations.
test_a_lost_record_and_no_spec_still_finds_the_reservation() {
  local out
  setup lostnospec
  reserve_both
  choose mv-l level standard
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  # The brief names no spec and the launch says --spec none.
  printf "# Task\n## Captain's intent\nBuild the widgets.\n\n## Firstmate spec\nNo spec.\n" > "$ROOTH/data/$TASK/brief.md"
  rm -f "$ROOTH/state/moves.json"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "the reserved task with no record here and no spec is refused"
  assert_contains "$out" "reserves task $TASK for this home" "with the missing fact"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  # An unreserved task in the same state launches as before.
  mkdir -p "$ROOTH/data/plain-task"
  printf "# Task\n## Captain's intent\nBuild something else.\n\n## Firstmate spec\nNo spec.\n" > "$ROOTH/data/plain-task/brief.md"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" plain-task)
  assert_contains "$out" "rc=0" "an unreserved task in the same state launches: $out"
  # A reservation record that cannot be read counts as a match.
  rm -f "$ROOTH/state/plain-task.meta"
  : > "$FAKEBIN/.spawn-window"
  printf 'not json' > "$MATE/state/moves.json"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "with the tracking home's record unreadable the task is refused"
  assert_contains "$out" "cannot be read" "with that fact"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
  pass "a lost record and no spec still find the task's reservation, an unreadable one refuses, and an unreserved task launches"
}

# A tracking home's record that is valid JSON with the right version and moves
# list, but whose reservations section is damaged, cannot be read: the reserved
# task is refused at launch with that home named. An absent section is no
# reservations, and unknown extra fields are read.
damaged_setup() {  # <case>
  setup "$1"
  reserve_both
  choose mv-d level standard
  released
  mv_ "$ROOTH" receive || fail "receive failed"
  printf "# Task\n## Captain's intent\nBuild the widgets.\n\n## Firstmate spec\nNo spec.\n" > "$ROOTH/data/$TASK/brief.md"
  rm -f "$ROOTH/state/moves.json"
  GOOD_RECORD=$(cat "$MATE/state/moves.json")
}

damaged_refuses() {  # <what>
  local out
  : > "$FAKEBIN/.spawn-window"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "$1 refuses the reserved task: $out"
  assert_contains "$out" "$CASE/mate's moves record cannot be read" "naming the home whose record could not be read"
  assert_absent "$ROOTH/state/$TASK.meta" "and starts nothing"
}

test_a_reservations_section_of_the_wrong_type_refuses_the_reserved_task() {
  local out
  damaged_setup damagedtype
  printf '%s' "$GOOD_RECORD" | jq -c '.reservations = "unreadable reservation map"' > "$MATE/state/moves.json"
  damaged_refuses "a reservations section of the wrong type"
  out=$(mv_ "$ROOTH" guard --task "$TASK" --brief-spec "$SPEC" 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "a launch naming the spec is refused too: $out"
  assert_contains "$out" "$CASE/mate's moves record cannot be read" "with the same fact"
  # An absent section is no reservations: an unreserved task launches.
  printf '%s' "$GOOD_RECORD" | jq -c 'del(.reservations)' > "$MATE/state/moves.json"
  mkdir -p "$ROOTH/data/plain-task"
  printf "# Task\n## Captain's intent\nBuild something else.\n\n## Firstmate spec\nNo spec.\n" > "$ROOTH/data/plain-task/brief.md"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" plain-task)
  assert_contains "$out" "rc=0" "with no reservations section an unreserved task launches: $out"
  pass "a reservations section of the wrong type refuses the reserved task naming the home; an absent section does not"
}

test_one_damaged_reservation_entry_beside_a_good_one_refuses_the_reserved_task() {
  local out
  damaged_setup damagedentry
  printf '%s' "$GOOD_RECORD" | jq -c --arg s "$SPEC" '.reservations["acme/widgets#7"] = (.reservations[$s] | .task = "other-task")
    | .reservations[$s] = "damaged"' > "$MATE/state/moves.json"
  damaged_refuses "one damaged entry beside a good one"
  printf '%s' "$GOOD_RECORD" | jq -c --arg s "$SPEC" '.reservations["acme/widgets#7"] = (.reservations[$s] | .task = "other-task")
    | .reservations[$s].task = 42' > "$MATE/state/moves.json"
  damaged_refuses "an entry whose field has the wrong type"
  # Unknown extra fields stay readable, so the reservation is still found.
  printf '%s' "$GOOD_RECORD" | jq -c --arg s "$SPEC" '.reservations[$s].later_field = {x: 1} | .later_top = true' > "$MATE/state/moves.json"
  out=$(SPAWN_SPEC_NONE=1 spawn_in "$ROOTH" "$TASK")
  assert_contains "$out" "rc=1" "with unknown extra fields the reservation is still read"
  assert_contains "$out" "reserves task $TASK for this home" "and found"
  pass "one damaged reservation entry beside a good one refuses the reserved task naming the home; unknown fields do not"
}

# Review round 2, finding 5: a reservation is made and accepted only for a
# building home whose installed version can check it.
test_reserve_and_accept_need_a_building_home_that_checks_reservations() {
  local out base
  setup readerver
  base=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null || git -C "$ROOT" merge-base HEAD main 2>/dev/null) \
    || fail "the version before cannot be found in this clone"
  rm -f "$ROOTH/bin/fm-moves.sh"
  git -C "$ROOT" show "$base:bin/fm-moves.sh" > "$ROOTH/bin/fm-moves.sh" || fail "could not read the version before"
  out=$(mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "reserve refuses a building home on the version before"
  assert_contains "$out" "cannot check a reservation" "with its reason"
  assert_equals null "$(jq -r --arg s "$SPEC" '(.reservations // {})[$s]' "$MATE/state/moves.json" 2>/dev/null || echo null)" "and records none"
  out=$(mv_ "$ROOTH" accept "$SPEC" --tracker "$MATE" --task "$TASK" --repo acme/tool 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "accept refuses in a building home on the version before"
  assert_contains "$out" "cannot check a reservation" "with its reason"
  # A version that cannot be read counts as too old.
  chmod 000 "$ROOTH/bin/fm-moves.sh"
  out=$(mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "reserve refuses a building home whose version cannot be read"
  assert_contains "$out" "cannot be read" "with its reason"
  rm -f "$ROOTH/bin/fm-moves.sh"
  out=$(mv_ "$MATE" reserve "$SPEC" --builder "$ROOTH" --task "$TASK" --repo acme/tool 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "and one with no installed version to read"
  out=$(mv_ "$ROOTH" accept "$SPEC" --tracker "$MATE" --task "$TASK" --repo acme/tool 2>&1; echo "rc=$?")
  assert_contains "$out" "rc=1" "so does accept"
  # The current version.
  ln -s "$ROOT/bin/fm-moves.sh" "$ROOTH/bin/fm-moves.sh"
  reserve_both
  assert_equals pending "$(res_field "$MATE" .state)" "on the current version the reservation is made"
  assert_equals "$TASK" "$(jq -r --arg s "$SPEC" '.accepts[$s].task' "$ROOTH/state/moves.json")" "and accepted"
  pass "reserve and accept refuse a building home whose installed version is older or cannot be read, and work on the current one"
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
  test_the_version_before_reads_the_new_records \
  test_records_survive_a_restart_and_an_interrupted_delivery \
  test_a_release_is_bound_and_only_committed_deliveries_count \
  test_a_body_edited_after_its_label_is_no_release \
  test_any_spelling_and_only_the_same_account \
  test_a_failed_receive_keeps_the_delivery_and_a_late_receipt_counts \
  test_the_guard_keys_on_the_task_and_the_repository \
  test_facts_that_change_while_a_start_waits_for_the_lock_stop_it \
  test_the_watchers_deliver_a_release_with_no_hand_step \
  test_launch_needs_the_current_release_and_every_matching_fact \
  test_the_tracker_acknowledges_only_the_exact_receipt \
  test_issue_text_a_note_or_an_ordinary_hold_grants_nothing \
  test_later_moves_and_holds_arrive_in_order \
  test_the_actual_start_and_relaunch_refuse_without_the_release \
  test_a_bridge_resume_in_the_tracking_home_starts_nothing_there \
  test_an_edit_put_back_is_the_signed_body \
  test_a_lost_record_and_no_spec_still_finds_the_reservation \
  test_a_reservations_section_of_the_wrong_type_refuses_the_reserved_task \
  test_one_damaged_reservation_entry_beside_a_good_one_refuses_the_reserved_task \
  test_reserve_and_accept_need_a_building_home_that_checks_reservations
