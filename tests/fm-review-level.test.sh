#!/usr/bin/env bash
# Behavior tests for a spec's review level (docs/configuration.md "Review
# levels"): one spec taken through each level, from the Bridge's level note to
# the merge. Light has one review round and a check of its critical fixes,
# standard and heavy two rounds, and the merge that closes a heavy spec is
# refused until its rehearsal and the captain's yes are both recorded. Real
# tasks-axi, inbox, review, fix-check, hold and merge commands in throwaway
# homes; the forge, the reviewer and the Bridge's board reader are stand-ins.
# The cases are started by name from CASES, which shellcheck cannot follow.
# shellcheck disable=SC2329
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-review-level)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

SPEC=acme/widgets#77
PR=https://github.com/acme/widgets/pull/301

in_home() {  # <home> <script> <args...>
  local home=$1 script=$2
  shift 2
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FM_TEST_GH_LOG="$home/gh.log" \
    FM_TEST_GH_AXI_LOG="$home/gh-axi.log" "$ROOT/bin/$script" "$@"
}

level_note() {  # <home> <message-id> <level>
  in_home "$1" fm-inbox.sh note --request-id "bridge-$2" "$(jq -cn --arg id "$2" --arg b "level $SPEC $3 move mv-$2" \
    '{id: ($id | tonumber), slug: "inbox", kind: "note", sender: "bridge", body: $b}')" >/dev/null || fail "the level note was not taken"
}
state_of() { jq -r --arg id "mv-$2" '.moves[] | select(.id == $id) | .state' "$1/state/moves.json"; }
reason_of() { jq -r --arg id "mv-$2" '.moves[] | select(.id == $id) | .reason' "$1/state/moves.json"; }

# A built spec whose pull request is open: a one-conversation build, so each
# round's checklist is written with no session to start.
level_home() {  # <name>
  local home head
  home=$(make_home "$1")
  : > "$home/config/bridge-signals"
  configure_merged_github "$home"
  mv "$home/fakebin/gh" "$home/fakebin/gh-base"
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
dir=$(dirname "$0")/..
jqf= prev=
for a in "$@"; do [ "$prev" != --jq ] || jqf=$a; prev=$a; done
case "$*" in
  "pr view "*title,body,commits*) [ ! -e "$dir/no-text" ] || exit 1; jq -r "$jqf" "$dir/pr.json"; exit ;;
  "pr view "*headRefOid*statusCheckRollup*)
    "$dir/fakebin/gh-base" "$@" | sed "s/1\{40\}/$(cat "$dir/head")/"; exit ;;
  "pr view "*headRefOid*) cat "$dir/head"; exit ;;
  "api repos/acme/widgets/issues/77 "*) [ -s "$dir/issue.json" ] || exit 1; jq -r "$jqf" "$dir/issue.json"; exit ;;
esac
exec "$dir/fakebin/gh-base" "$@"
SH
  cat > "$home/fakebin/pi" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$(dirname "$0")/../prompt" ;; esac; done
cat "$(dirname "$0")/../answer"
SH
  chmod +x "$home/fakebin/gh" "$home/fakebin/pi"
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}' \
    > "$home/config/crew-dispatch.json"
  fm_git_init_commit "$home/wt"
  head=$(git -C "$home/wt" rev-parse HEAD)
  git -C "$home/wt" update-ref refs/remotes/origin/main "$head"
  printf '%s\n' "$head" > "$home/head"
  mkdir -p "$home/data/w1"
  fm_write_meta "$home/state/w1.meta" window=fm-w1 "worktree=$home/wt" "project=$home/projects/widgets" kind=ship \
    mode=direct-PR branch=main harness=claude model=claude-opus-5-5 "spec=$SPEC" "pr=$PR"
  printf '# Task\nSpec: https://github.com/%s/issues/77\n\nThis is a spec build: keep its notes and sessions as this section says.\n' acme/widgets \
    > "$home/data/w1/launch-brief.md"
  printf 'done [at=1]: PR %s\n' "$PR" > "$home/state/w1.status"
  pr_text "$home" "Closes #77"
  spec_text "$home" 'A small change.'
  printf '%s\n' "$home"
}
pr_text() { jq -n --arg b "$2" '{title: "Build it", body: $b, commits: [], closingIssuesReferences: []}' > "$1/pr.json"; }
spec_text() { jq -n --arg b "$2" --arg s "${3:-open}" '{state: $s, body: $b}' > "$1/issue.json"; }
fix() {  # <home>: the builder pushes its fixes
  git -C "$1/wt" commit -q --allow-empty -m fix
  git -C "$1/wt" rev-parse HEAD > "$1/head"
  git -C "$1/wt" update-ref refs/remotes/origin/main HEAD
}
review() {  # <home> <finding>...
  local home=$1
  shift
  printf -- '- %s\n' "$@" > "$home/findings.md"
  in_home "$home" fm-session-runner.sh review w1 "$home/findings.md" 2>&1
}
merge() { run_pr_merge "$1" w1 "${2:-$PR}" 2>&1; }
merged() { grep -c '^pr merge ' "$1/gh.log" || true; }

# The captain's card, as the Bridge's reader shows it.
card() {  # <home> <status> [option-id]
  cat > "$1/board-tool" <<SH
#!/usr/bin/env bash
[ "\$1 \${3:-}" = "show --json" ] || exit 2
jq -n --arg s "$2" --arg o "${3:-}" '{cards: [{key: "merge-77", status: \$s,
  answer: (if \$o == "" then null else {choice: {id: \$o, label: "x"}} end)}]}'
SH
  chmod +x "$1/board-tool"
  printf '%s\n' "$1/board-tool" > "$1/config/board-read"
}

test_light_has_one_round_and_a_check_of_its_critical_fix() {
  local home out
  home=$(level_home light)
  level_note "$home" 1 light
  assert_equals received "$(state_of "$home" 1)" "the level is received before anything uses it"
  out=$(review "$home" 'critical: a piece is counted twice' 'the log names the wrong bucket') || fail "round one was refused: $out"
  assert_contains "$out" 'round 1: 2 finding(s) to fix' "light fixes every finding of its one round"
  assert_equals made "$(state_of "$home" 1)" "the round that used the level marks it made"
  out=$(merge "$home") && fail "a light merge went through with its critical fix unchecked"
  assert_contains "$out" 'review round one had critical findings whose fixes have not passed their fix check' "the merge waits for the fresh check"
  fix "$home"
  printf 'R1.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  out=$(in_home "$home" fm-session-runner.sh fix-check w1 2>&1) || fail "the fix check did not pass: $out"
  assert_contains "$(cat "$home/prompt")" 'R1.1: a piece is counted twice' "a fresh reviewer reads the critical finding"
  assert_not_contains "$(cat "$home/prompt")" 'wrong bucket' "and only that one"
  out=$(review "$home" 'one more') && fail "light ran a second full round"
  assert_contains "$out" 'light review level, which has one review round' "the refusal says why"
  assert_absent "$home/data/w1/review-2.md" "and nothing of a second round is written"
  out=$(merge "$home") || fail "the light merge was refused: $out"
  assert_equals 1 "$(merged "$home")" "the light spec merges"
  pass "light: one round, all fixed, a fresh check of the critical fix, then the merge"
}

test_a_light_fix_that_fails_its_check_goes_back_once() {
  local home out
  home=$(level_home light-fail)
  level_note "$home" 1 light
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  printf 'R1.1: NOT FIXED - still twice\nVERDICT: fail\n' > "$home/answer"
  out=$(in_home "$home" fm-session-runner.sh fix-check w1 2>&1) || fail "a failed fix is not an error: $out"
  assert_contains "$(cat "$home/data/w1/fix-check-1.md")" '- [ ] F1.1. a piece is counted twice (not fixed: still twice)' "the open finding goes back"
  assert_contains "$(cat "$home/data/w1/fix-check-1.md")" '## Review round 1 fix check' "under the round it came from"
  fix "$home"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "the second check did not run"
  out=$(merge "$home") && fail "a twice-failed fix merged"
  assert_contains "$out" "review round one's critical fixes failed their fix check twice" "the stopped build does not merge"
  level_note "$home" 2 standard
  out=$(review "$home" 'x') && fail "a stopped build took another round"
  pass "light: a critical fix that fails its check goes back once, then stops the build"
}

test_standard_is_the_default_and_has_two_rounds() {
  local home out
  home=$(level_home standard)
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  assert_absent "$home/state/w1.fix-check" "round two is what looks at round one's fixes"
  fix "$home"
  out=$(review "$home" 'critical: a resumed piece is lost') || fail "round two was refused: $out"
  assert_contains "$out" 'round 2: 1 finding(s) to fix' "standard has a second round"
  fix "$home"
  printf 'R2.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "the fix check did not pass"
  out=$(review "$home" 'x') && fail "a third round was taken"
  assert_contains "$out" 'has had its two review rounds' "a third is refused"
  out=$(merge "$home") || fail "a spec with no level did not merge as before: $out"
  pass "a spec with no level note builds at standard: two rounds and a fresh check"
}

test_a_level_changes_up_until_the_merge_and_down_until_the_first_review() {
  local home out
  home=$(level_home changes)
  level_note "$home" 1 heavy
  level_note "$home" 2 light
  assert_equals received "$(state_of "$home" 2)" "before the first review a level can be lowered"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  level_note "$home" 3 standard
  assert_equals received "$(state_of "$home" 3)" "after it, a level can be raised"
  fix "$home"
  out=$(review "$home" 'partial: R1.1 the test is missing') || fail "the raised level did not open round two: $out"
  out=$(merge "$home") || fail "round one's check was still asked for after a clean round two: $out"
  level_note "$home" 4 light
  assert_equals refused "$(state_of "$home" 4)" "and not lowered"
  assert_contains "$(reason_of "$home" 4)" 'the first review of acme/widgets#77 has started' "with the reason"
  assert_equals standard "$(in_home "$home" fm-moves.sh level "$SPEC")" "the level in force stands"
  rm -rf "$home/state/w1.meta" "$home/data/w1"
  level_note "$home" 5 light
  assert_equals refused "$(state_of "$home" 5)" "a task's cleanup does not forget that the review started"
  spec_text "$home" 'x' closed
  level_note "$home" 6 heavy
  assert_contains "$(reason_of "$home" 6)" 'has shipped' "a shipped spec's level is settled"
  pass "a level goes up until the last merge and down only before the first review"
}

test_a_review_seen_only_in_the_task_records_counts_as_started() {
  local home
  home=$(level_home running-review)
  fm_write_meta "$home/state/r1.meta" kind=scout "spec=$SPEC" review_of_task=w1
  level_note "$home" 1 light
  assert_equals refused "$(state_of "$home" 1)" "a reviewer already at work has started the first review"
  pass "a review under way from before the note counts as started"
}

test_heavy_merges_only_with_both_records() {
  local home out
  home=$(level_home heavy)
  level_note "$home" 1 heavy
  spec_text "$home" $'## Lane\nRehearsed first on X with a stand-in.'
  review "$home" 'a' >/dev/null || fail "heavy refused round one"
  review "$home" 'critical: b' >/dev/null || fail "heavy refused round two"
  fix "$home"
  printf 'R2.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "the fix check did not pass"

  out=$(merge "$home") && fail "a heavy closing merge went through with neither record"
  assert_contains "$out" 'the rehearsal on X the spec names has no recorded result' "the missing rehearsal is named"
  assert_contains "$out" "no card merge-77 has been put to the captain" "and the missing yes"

  printf 'port taken\n' > "$home/run.txt"
  in_home "$home" fm-review-level.sh rehearsal "$SPEC" failed --commit "$(cat "$home/head")" --evidence "$home/run.txt" >/dev/null || fail "record"
  out=$(merge "$home") && fail "a failed rehearsal merged"
  assert_contains "$out" 'its rehearsal on X failed' "a failed rehearsal is no proof"
  in_home "$home" fm-review-level.sh rehearsal "$SPEC" passed --commit "$(cat "$home/head")" --evidence "$home/run.txt" >/dev/null || fail "record"
  assert_equals 'port taken' "$(cat "$home/data/rehearsals/acme--widgets--77.txt")" "its evidence is kept"

  card "$home" open
  tasks_in "$home" add ask "May the last pull request merge?" --kind captain --repo widgets --body "x" >/dev/null || fail "add"
  run_captain "$home" hold ask --reason "merge?" --origin w1 --on josh --card b/merge-77 >/dev/null || fail "hold"
  out=$(merge "$home") && fail "an unanswered card merged"
  assert_not_contains "$out" 'rehearsal' "the recorded rehearsal is no longer missing"
  assert_contains "$out" "card b/merge-77 is still waiting for the captain's answer" "the open card is"

  # An answer written here by an agent, with the card itself unanswered.
  printf 'Yes, merge it\n' > "$home/words"
  run_captain "$home" card-answer b/merge-77 --decision-file "$home/words" >/dev/null || fail "card-answer"
  out=$(merge "$home") && fail "an answer the Bridge does not show merged"
  assert_contains "$out" "card b/merge-77 reads 'open' on the Bridge" "words recorded here are not the captain's yes"
  card "$home" answered no
  out=$(merge "$home") && fail "a no merged"
  card "$home" answered
  out=$(merge "$home") && fail "an answer that picked no option merged"
  rm -f "$home/board-tool"
  out=$(merge "$home") && fail "an unreadable Bridge merged"
  assert_contains "$out" 'could not be read from the Bridge' "an unreadable card refuses with the reason"
  assert_equals 0 "$(merged "$home")" "no refusal reached the forge"

  card "$home" answered yes
  out=$(merge "$home") || fail "the heavy merge was refused with both records: $out"
  assert_equals 1 "$(merged "$home")" "with both recorded the merge goes through"
  pass "heavy: the closing merge is refused, naming what is missing, until both records exist"
}

test_only_the_closing_pull_request_of_a_heavy_spec_waits() {
  local home out
  home=$(level_home which)
  level_note "$home" 1 heavy
  pr_text "$home" 'Part of #77'
  out=$(merge "$home") || fail "a part of a heavy spec was refused: $out"
  pr_text "$home" 'Adds a page.'
  out=$(merge "$home") || fail "a pull request that closes no spec was refused: $out"
  jq '.commits = [{messageHeadline: "x", messageBody: "fixes: Acme/Widgets#77"}]' "$home/pr.json" > "$home/p" && mv "$home/p" "$home/pr.json"
  out=$(merge "$home") && fail "a closing word in a commit was missed"
  pr_text "$home" 'x'
  jq '.closingIssuesReferences = [{number: 77, repository: {name: "widgets", owner: {login: "acme"}}}]' "$home/pr.json" > "$home/p" && mv "$home/p" "$home/pr.json"
  out=$(merge "$home") && fail "a spec linked by hand was missed"
  : > "$home/no-text"
  out=$(merge "$home") && fail "a pull request that could not be read merged"
  assert_contains "$out" 'text could not be read' "and says so"
  rm -f "$home/no-text"

  # The spec lives in another repository than the pull request.
  sed -i.bak "s|^pr=.*|pr=https://github.com/acme/tools/pull/9|" "$home/state/w1.meta"
  pr_text "$home" 'Adds the tool. Closes #77'
  out=$(merge "$home" https://github.com/acme/tools/pull/9) && fail "a heavy spec in another repository was missed"
  assert_contains "$out" 'matched by the spec recorded on task w1' "it is matched by the task's recorded spec"
  pr_text "$home" 'Part of acme/widgets#77'
  out=$(merge "$home" https://github.com/acme/tools/pull/9) || fail "a part of it was refused: $out"
  pass "only a pull request that closes the heavy spec waits, whichever repository it is in"
}

test_what_heavy_cannot_read_refuses() {
  local home out
  home=$(level_home unread)
  level_note "$home" 1 heavy
  : > "$home/issue.json"
  out=$(merge "$home") && fail "an unread spec merged"
  assert_contains "$out" 'whether it names a rehearsal is not known' "an unread spec refuses with the reason"
  spec_text "$home" $'**Rehearsal:** none, it only moves a label\n'
  out=$(merge "$home") && fail "merged with no yes"
  assert_not_contains "$out" 'rehearsal' "a spec that says it names none asks for none"
  printf 'not json' > "$home/state/moves.json"
  out=$(merge "$home") && fail "an unreadable level merged a closing pull request"
  assert_contains "$out" 'review level could not be read' "an unreadable level refuses"
  out=$(review "$home" 'a') && fail "a round ran at a level nobody could read"
  pr_text "$home" 'Part of #77'
  out=$(merge "$home") || fail "a pull request that closes nothing was refused: $out"
  pass "a level, a spec or a proof that cannot be read refuses the closing merge"
}

# Each case has a home of its own, so they run side by side.
CASES="test_light_has_one_round_and_a_check_of_its_critical_fix
test_a_light_fix_that_fails_its_check_goes_back_once
test_standard_is_the_default_and_has_two_rounds
test_a_level_changes_up_until_the_merge_and_down_until_the_first_review
test_a_review_seen_only_in_the_task_records_counts_as_started
test_heavy_merges_only_with_both_records
test_only_the_closing_pull_request_of_a_heavy_spec_waits
test_what_heavy_cannot_read_refuses"
pids=()
for t in $CASES; do
  "$t" > "$TMP_ROOT/$t.out" 2>&1 &
  pids+=("$!")
done
rc=0
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
for t in $CASES; do cat "$TMP_ROOT/$t.out"; done
exit "$rc"
