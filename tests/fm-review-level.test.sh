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
    # What changes on the forge or here while the merge is being verified.
    [ ! -e "$dir/on-verify" ] || bash "$dir/on-verify" >/dev/null 2>&1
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
clean_review() {  # <home>: a round with nothing to fix
  printf 'No findings.\n' > "$1/findings.md"
  in_home "$1" fm-session-runner.sh review w1 "$1/findings.md" 2>&1
}
merge() {  # <home> [pr-url] [forge merge flags...]
  local home=$1 url=${2:-$PR}
  shift $(( $# > 2 ? 2 : $# ))
  run_pr_merge "$home" w1 "$url" ${1:+-- "$@"} 2>&1
}
# A spec here whose Heavy proofs are both recorded.
proofs() {  # <home>
  printf 'it ran\n' > "$1/run.txt"
  in_home "$1" fm-review-level.sh rehearsal "$SPEC" passed --commit "$(cat "$1/head")" --evidence "$1/run.txt" >/dev/null || fail "rehearsal"
  card "$1" open
  tasks_in "$1" add ask "May it merge?" --kind captain --repo widgets --body "x" >/dev/null || fail "add"
  run_captain "$1" hold ask --reason "merge?" --origin w1 --on josh --card b/merge-77 >/dev/null || fail "hold"
  printf 'Yes\n' > "$1/words"
  run_captain "$1" card-answer b/merge-77 --decision-file "$1/words" >/dev/null || fail "card-answer"
  card "$1" answered yes
}
moves() { local home=$1; shift; in_home "$home" fm-moves.sh "$@"; }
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
  fix "$home"
  out=$(merge "$home") && fail "standard merged after one round with its critical fix unchecked"
  assert_contains "$out" 'review round one had critical findings' "round one's critical fix needs a check or a second round"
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
  assert_equals 'port taken' "$(cat "$home/data/rehearsals/acme/widgets/77.txt")" "its evidence is kept"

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
test_an_emptied_record_is_unreadable_not_empty() {
  local home out
  home=$(level_home emptied)
  level_note "$home" 1 heavy
  : > "$home/state/moves.json"
  out=$(merge "$home") && fail "an emptied record let a closing merge through"
  assert_contains "$out" 'review level could not be read' "the emptied record is unreadable"
  moves "$home" touch >/dev/null 2>&1 && fail "a refresh started a new record over the emptied one"
  [ ! -s "$home/state/moves.json" ] || fail "the emptied record was replaced"
  rm -f "$home/state/moves.json"
  out=$(merge "$home") || fail "a home with no record did not merge as before: $out"
  pass "an existing but empty moves record refuses, and is left alone; a missing one is no record"
}

test_the_gate_reads_again_right_before_the_merge() {
  local home out
  home=$(level_home late)
  level_note "$home" 1 heavy
  pr_text "$home" 'Part of #77'
  printf 'sed -i.bak "s/Part of/Closes/" %q/pr.json\n' "$home" > "$home/on-verify"
  out=$(merge "$home") && fail "a closing word added while the merge was verified was missed"
  assert_contains "$out" 'heavy review level' "the last read sees it"
  assert_equals 0 "$(merged "$home")" "and nothing reached the forge"
  home=$(level_home late-raise)
  {
    printf 'export FM_HOME=%q FM_STATE_OVERRIDE=%q FM_DATA_OVERRIDE=%q FM_CONFIG_OVERRIDE=%q\n' "$home" "$home/state" "$home/data" "$home/config"
    printf '%q record late level %q --value heavy\n' "$ROOT/bin/fm-moves.sh" "$SPEC"
  } > "$home/on-verify"
  out=$(merge "$home") && fail "a level raised while the merge was verified was missed"
  assert_contains "$out" 'heavy review level' "the last read sees the raise"
  pass "the gate runs again on fresh text and level right before the merge"
}

test_the_text_the_merge_supplies_is_read() {
  local home out
  home=$(level_home supplied)
  level_note "$home" 1 heavy
  pr_text "$home" 'Part of #77'
  printf 'Closes #77\n' > "$home/body"
  out=$(merge "$home" "$PR" --body 'Closes #77') && fail "a body flag was missed"
  assert_contains "$out" 'heavy review level' "it closes the heavy spec"
  merge "$home" "$PR" --subject='Fixes #77' >/dev/null && fail "a subject flag was missed"
  merge "$home" "$PR" -sb 'Closes #77' >/dev/null && fail "a short cluster was missed"
  merge "$home" "$PR" -t'Closes #77' >/dev/null && fail "an attached short flag was missed"
  merge "$home" "$PR" --body-file "$home/body" >/dev/null && fail "a body file was missed"
  merge "$home" "$PR" -F"$home/body" >/dev/null && fail "an attached body file was missed"
  out=$(merge "$home" "$PR" -F -) && fail "a body nobody here can read merged"
  assert_contains "$out" 'text could not be read' "and says so"
  assert_equals 0 "$(merged "$home")" "nothing reached the forge"
  out=$(merge "$home" "$PR" --subject 'Prefixes #77' --body 'more') || fail "text that closes nothing was refused: $out"
  pass "the gate reads the subject and body the merge supplies"
}

test_a_rehearsal_counts_only_for_its_own_spec_with_its_evidence() {
  local home out file
  home=$(level_home proof)
  level_note "$home" 1 heavy
  spec_text "$home" 'Rehearsed on X.'
  proofs "$home"
  file=$home/data/rehearsals/acme/widgets/77.json
  cp "$file" "$home/good.json"
  jq '.spec = "acme/other#77"' "$home/good.json" > "$file"
  out=$(merge "$home") && fail "another spec's rehearsal counted"
  assert_contains "$out" 'record of its rehearsal' "the wrong spec is named as the fault"
  cp "$home/good.json" "$file"
  : > "${file%.json}.txt"
  out=$(merge "$home") && fail "a rehearsal with empty evidence counted"
  rm -f "${file%.json}.txt"
  out=$(merge "$home") && fail "a rehearsal with no evidence counted"
  assert_contains "$out" 'evidence' "the missing evidence is named"
  for spec in a--b/c#1 a/b--c#1; do
    in_home "$home" fm-review-level.sh rehearsal "$spec" passed --commit "$(cat "$home/head")" --evidence "$home/run.txt" >/dev/null || fail "record $spec"
  done
  assert_equals 'a--b/c#1 a/b--c#1' "$(find "$home/data/rehearsals" -name 1.json -exec jq -r .spec {} + | sort | paste -sd' ' -)" "two specs never share a record"
  in_home "$home" fm-review-level.sh rehearsal '../..#1' passed --commit "$(cat "$home/head")" --evidence "$home/run.txt" >/dev/null 2>&1 && fail "a path was taken as a spec"
  pass "a rehearsal counts only for its own spec, passed, with its evidence"
}

test_a_heavy_level_that_no_longer_applies_costs_nothing() {
  local home out
  home=$(level_home lowered)
  level_note "$home" 1 heavy
  level_note "$home" 2 standard
  : > "$home/no-text"
  out=$(merge "$home") || fail "a lowered level still cost another merge its text: $out"
  home=$(level_home closed)
  level_note "$home" 1 heavy
  spec_text "$home" x closed
  : > "$home/no-text"
  out=$(merge "$home") || fail "a closed spec still cost another merge its text: $out"
  pass "a heavy level lowered, or whose spec is closed, costs other pull requests nothing"
}

test_heavy_applies_until_the_issue_is_closed_and_again_once_reopened() {
  local home out
  home=$(level_home stays-open)
  level_note "$home" 1 heavy
  proofs "$home"
  out=$(merge "$home") || fail "the heavy merge was refused: $out"
  # Its closing words landed on another branch, so the issue is still open.
  card "$home" answered no
  out=$(merge "$home") && fail "a merge that only named the spec retired its level"
  assert_contains "$out" 'heavy review level' "an open issue keeps the proofs"
  home=$(level_home reopened)
  level_note "$home" 1 heavy
  spec_text "$home" x closed
  out=$(merge "$home") || fail "a closed spec was still held back: $out"
  spec_text "$home" x
  out=$(merge "$home") && fail "a spec closed by hand and reopened merged without its proofs"
  : > "$home/issue.json"
  out=$(merge "$home") && fail "an issue that cannot be read counted as closed"
  pass "a heavy spec needs its proofs for as long as its issue is not closed"
}

test_round_one_critical_waits_for_a_check_or_a_second_round() {
  local home out
  home=$(level_home no-reviewer)
  rm -f "$home/config/crew-dispatch.json"
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  assert_contains "$out" 'no reviewer for a fix check' "the handover says what is not checked"
  assert_contains "$out" 'need a second round before the pull request merges' "and that a second round is what clears it"
  fix "$home"
  out=$(merge "$home") && fail "a round-one critical fix with no reviewer merged with neither a check nor a second round: $out"
  out=$(clean_review "$home") || fail "round two was refused: $out"
  out=$(merge "$home") || fail "a second round did not clear the merge: $out"
  # The builder's family comes from its harness when no rule lists its model.
  home=$(level_home reviewer)
  sed -i.bak 's/^model=.*/model=claude-unlisted/' "$home/state/w1.meta"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  merge "$home" >/dev/null && fail "a home with a reviewer skipped the check"
  pass "round one's critical fix waits for a fix check where a reviewer resolves, else for a second round"
}

test_a_failed_round_one_check_can_be_picked_up_by_the_version_before() {
  local home
  home=$(level_home rollback-failed)
  printf 'session=2\nopen=0\noutcome=finished\nphase=build\nround=0\nround_mark=0\nplanned=0\n' > "$home/state/w1.session-runner"
  level_note "$home" 1 light
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  printf 'R1.1: NOT FIXED - still twice\nVERDICT: fail\n' > "$home/answer"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "the check did not run"
  grep -qx 'fix_check=1' "$home/state/w1.session-runner" || fail "no fix session is pending"
  # The version before names the worker's file from this file's fails= line, and
  # its merge refuses on this file's required=1 line.
  assert_equals 1 "$(sed -n 's/^fails=//p' "$home/state/w1.fix-check" 2>/dev/null)" "the version before finds data/w1/fix-check-1.md"
  assert_present "$home/data/w1/fix-check-1.md" "which is there"
  ! grep -qx 'required=1' "$home/state/w1.fix-check" || fail "the version before would ask for a check it cannot run"
  merge "$home" >/dev/null && fail "this version stopped asking for the check"
  fix "$home"
  printf 'R1.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "the second check did not pass"
  merge "$home" >/dev/null || fail "the passed check did not clear the merge"
  pass "a failed round-one check leaves the version before the file its worker needs, and no block"
}

test_a_critical_fix_only_partly_done_is_checked_again() {
  local home out
  home=$(level_home partial)
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  out=$(review "$home" 'partial: R1.1 a resumed piece still counts twice') || fail "round two was refused: $out"
  fix "$home"
  out=$(merge "$home") && fail "the last correction of a critical finding was not checked"
  assert_contains "$out" 'review round two had critical findings' "the merge waits for the check"
  printf 'R2.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  out=$(in_home "$home" fm-session-runner.sh fix-check w1 2>&1) || fail "the check did not run on it: $out"
  assert_contains "$(cat "$home/prompt")" 'a resumed piece still counts twice' "the reviewer reads it"
  merge "$home" >/dev/null || fail "the passed check did not clear the merge"
  home=$(level_home partial-minor)
  review "$home" 'the log names the wrong bucket' >/dev/null || fail "round one was refused"
  review "$home" 'partial: R1.1 one line is left' >/dev/null || fail "round two was refused"
  out=$(merge "$home") || fail "a partly done minor fix was held for a check: $out"
  pass "a critical finding that comes back partly done gets a fresh check after its last correction"
}

test_a_reviewer_whose_program_is_missing_is_no_reviewer() {
  local home out
  ! command -v pi-signed >/dev/null 2>&1 || { echo "skip: pi-signed is installed here, so it cannot stand for a missing program"; return 0; }
  home=$(level_home no-program)
  sed -i.bak 's/"harness":"pi"/"harness":"pi-signed"/' "$home/config/crew-dispatch.json"
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  assert_contains "$out" 'no reviewer for a fix check (its program pi-signed is not installed' "the handover names the missing program"
  fix "$home"
  merge "$home" >/dev/null && fail "a home without the reviewer's program merged with neither a check nor a second round"
  clean_review "$home" >/dev/null || fail "round two was refused"
  out=$(merge "$home") || fail "a second round did not clear the merge: $out"
  # A build's copy that cannot be entered does not show the program is missing.
  home=$(level_home no-copy)
  sed -i.bak 's/"harness":"pi"/"harness":"pi-signed"/' "$home/config/crew-dispatch.json"
  mv "$home/wt" "$home/wt-away"
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  mv "$home/wt-away" "$home/wt"
  assert_not_contains "$out" 'no reviewer for a fix check' "the check stays asked for"
  merge "$home" >/dev/null && fail "a copy that could not be entered dropped the check"
  # One that is installed and fails when run still holds the merge.
  home=$(level_home failing-program)
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/pi"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 && fail "a failing reviewer passed the check"
  merge "$home" >/dev/null && fail "a reviewer that fails when run let the merge through"
  pass "a review rule whose program is missing leaves a second round to clear the merge; one that fails when run still holds it"
}

test_the_program_is_looked_up_where_the_check_runs() {
  local home out
  ! command -v pi-signed >/dev/null 2>&1 || { echo "skip: pi-signed is installed here, so it cannot stand for a missing program"; return 0; }
  local PATH="tools:$PATH"
  # Only in the build's copy, where the check runs: both rounds ask for it.
  home=$(level_home program-in-copy)
  sed -i.bak 's/"harness":"pi"/"harness":"pi-signed"/' "$home/config/crew-dispatch.json"
  mkdir "$home/wt/tools"
  cp "$home/fakebin/pi" "$home/wt/tools/pi-signed"
  sed -i.bak "s|\$(dirname \"\$0\")/..|$home|g" "$home/wt/tools/pi-signed"
  cd "$home" || fail "cd"
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  assert_not_contains "$out" 'no reviewer for a fix check' "round one finds the program in the build's copy"
  fix "$home"
  merge "$home" >/dev/null && fail "round one's check was skipped"
  out=$(review "$home" 'partial: R1.1 a resumed piece still counts twice') || fail "round two was refused: $out"
  assert_not_contains "$out" 'no reviewer for a fix check' "and so does round two"
  fix "$home"
  merge "$home" >/dev/null && fail "round two's check was skipped"
  printf 'R2.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  out=$(in_home "$home" fm-session-runner.sh fix-check w1 2>&1) || fail "the check could not run the program: $out"
  merge "$home" >/dev/null || fail "the passed check did not clear the merge"
  # Only where the handover is run: the check could not find it.
  home=$(level_home program-elsewhere)
  sed -i.bak 's/"harness":"pi"/"harness":"pi-signed"/' "$home/config/crew-dispatch.json"
  mkdir "$home/tools"
  cp "$home/fakebin/pi" "$home/tools/pi-signed"
  cd "$home" || fail "cd"
  out=$(review "$home" 'critical: a piece is counted twice') || fail "round one was refused: $out"
  assert_contains "$out" 'its program pi-signed is not installed' "round one counts it as missing"
  fix "$home"
  merge "$home" >/dev/null && fail "round one's critical fix merged with neither a check nor a second round"
  clean_review "$home" >/dev/null || fail "round two was refused"
  merge "$home" >/dev/null || fail "a second round did not clear the merge"
  home=$(level_home program-elsewhere-two)
  sed -i.bak 's/"harness":"pi"/"harness":"pi-signed"/' "$home/config/crew-dispatch.json"
  mkdir "$home/tools"
  cp "$home/fakebin/pi" "$home/tools/pi-signed"
  cd "$home" || fail "cd"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  out=$(review "$home" 'partial: R1.1 a resumed piece still counts twice') || fail "round two was refused: $out"
  assert_contains "$out" 'its program pi-signed is not installed' "and so does round two"
  fix "$home"
  merge "$home" >/dev/null || fail "round two asked for a check that cannot run"
  pass "the reviewer's program is looked up from the build's copy, where the check runs"
}

test_a_partly_done_fix_is_held_only_where_a_reviewer_resolves() {
  local home out
  home=$(level_home partial-no-reviewer)
  rm -f "$home/config/crew-dispatch.json"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  out=$(review "$home" 'partial: R1.1 a resumed piece still counts twice') || fail "round two was refused: $out"
  assert_contains "$out" 'no reviewer for a fix check (no config/crew-dispatch.json)' "the handover says what is not checked"
  assert_contains "$(cat "$home/data/w1/review-2.md")" '- [ ] R2.1. partial: R1.1 a resumed piece' "the finding is still one to fix"
  fix "$home"
  out=$(merge "$home") || fail "a partly done fix left a merge nothing can clear: $out"
  # A finding the reviewer itself marks critical holds the merge there too.
  home=$(level_home critical-no-reviewer)
  rm -f "$home/config/crew-dispatch.json"
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  review "$home" 'critical: a piece is lost' >/dev/null || fail "round two was refused"
  fix "$home"
  merge "$home" >/dev/null && fail "round two's own critical finding stopped holding the merge"
  pass "a critical fix only partly done waits for a check only in a home that can run one"
}

test_a_round_one_check_is_not_seen_by_the_version_before() {
  local home
  home=$(level_home rollback)
  level_note "$home" 1 light
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  assert_absent "$home/state/w1.fix-check" "the version before reads this file as round two's, so a round-one check is not in it"
  merge "$home" >/dev/null && fail "this version still asks for it"
  pass "a due round-one check is kept where the version before does not look"
}

test_a_clean_round_two_settles_round_one() {
  local home out
  home=$(level_home clean)
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  printf 'No findings.\n' > "$home/findings.md"
  out=$(in_home "$home" fm-session-runner.sh review w1 "$home/findings.md" 2>&1) || fail "a clean round two was refused: $out"
  assert_contains "$out" 'round 2: nothing to fix' "a clean round is recorded"
  out=$(merge "$home") || fail "a clean round two did not settle round one: $out"
  home=$(level_home check-one)
  review "$home" 'critical: a piece is counted twice' >/dev/null || fail "round one was refused"
  fix "$home"
  printf 'R1.1: FIXED\nVERDICT: pass\n' > "$home/answer"
  in_home "$home" fm-session-runner.sh fix-check w1 >/dev/null 2>&1 || fail "round one's check did not pass"
  out=$(merge "$home") || fail "a passed check did not settle round one: $out"
  pass "standard: round two, or a passed check, settles round one's critical fix"
}

test_levels_need_a_usable_gpt_review_rule() {
  local home rules
  home=$(level_home capability)
  for rules in none '{"rules":[]}' 'not json' \
    '{"rules":[{"use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol"},"facts":["review:claude"],"approval":"captain"}]}' \
    '{"rules":[{"use":{"harness":"claude","model":"claude-opus-5-5"},"facts":["review:claude"]}]}'; do
    printf '%s\n' "$rules" > "$home/config/crew-dispatch.json"
    [ "$rules" != none ] || rm -f "$home/config/crew-dispatch.json"
    moves "$home" touch || fail "touch"
    assert_equals '["standard"]' "$(jq -c .choices.levels "$home/state/moves.json")" "offered with rules: $rules"
  done
  level_note "$home" 1 light
  level_note "$home" 2 heavy
  assert_equals 'refused refused' "$(state_of "$home" 1) $(state_of "$home" 2)" "both are refused"
  assert_contains "$(reason_of "$home" 1)" 'no usable GPT rule for reviewing Claude builds' "with the reason"
  merge "$home" >/dev/null || fail "an ordinary merge asked for a review record"
  pass "a home with no usable GPT review rule offers neither light nor heavy"
}

test_a_low_account_is_told_once_per_account_and_reset() {
  local home now
  home=$(level_home low)
  now=$(date +%s)
  printf 'one\ntwo\n' > "$home/config/claude-accounts"
  low() { jq -n --argjson now "$now" --argjson r "$1" '{state: "low", reset: ($now + $r | todate), checked_at: $now, accounts: [
    {account: "one", remaining: 5, resetsAt: ($now + $r | todate), read_at: $now, error: null, eligible: true}, {account: "two", remaining: 6, resetsAt: ($now + $r | todate), read_at: $now, error: null, eligible: true}]}' > "$home/state/claude-limits.json"; }
  told() { grep -c 'check: account-low' "$home/state/.wake-queue" 2>/dev/null || true; }
  low 90000
  moves "$home" record a1 account "$SPEC" --value one >/dev/null
  moves "$home" record a2 account acme/widgets#78 --value one >/dev/null
  moves "$home" launch "$SPEC" claude m '' >/dev/null 2>&1 && fail "a low account launched"
  moves "$home" launch acme/widgets#78 claude m '' >/dev/null 2>&1
  moves "$home" floor "$SPEC" >/dev/null || fail "floor"
  assert_equals 1 "$(told)" "two builds on one account and reset are told of once"
  moves "$home" record a3 account "$SPEC" --value two >/dev/null
  moves "$home" floor "$SPEC" >/dev/null || fail "floor"
  assert_equals 2 "$(told)" "another low account with the same reset is told of"
  low 700000
  moves "$home" floor "$SPEC" >/dev/null || fail "floor"
  assert_equals 3 "$(told)" "and so is a later reset"
  pass "a low picked account is told of once per account and reset, with every account low too"
}

test_level_changes_are_settled_whole() {
  local home
  home=$(level_home whole)
  spec_text "$home" x closed
  level_note "$home" 1 heavy
  assert_contains "$(reason_of "$home" 1)" 'has shipped' "a raise after the issue closed is refused with no review noted"
  spec_text "$home" x
  moves "$home" record c1 level Acme/Widgets#77 --value light >/dev/null
  moves "$home" launch "$SPEC" claude m '' >/dev/null || fail "launch"
  assert_equals made "$(jq -r '.moves[] | select(.id == "c1") | .state' "$home/state/moves.json")" "a level in another letter case is made at launch"
  # The read a round makes and the mark that its review started are one step.
  assert_equals light "$(moves "$home" level "$SPEC" --review)" "the round reads the level"
  level_note "$home" 2 standard
  level_note "$home" 3 light
  assert_equals refused "$(state_of "$home" 3)" "and from that read on it cannot be lowered"
  pass "a level is refused once shipped, made at launch in any letter case, and fixed from the round's own read"
}

# Each case has a home of its own, so they run side by side.
CASES="test_light_has_one_round_and_a_check_of_its_critical_fix
test_a_light_fix_that_fails_its_check_goes_back_once
test_standard_is_the_default_and_has_two_rounds
test_a_level_changes_up_until_the_merge_and_down_until_the_first_review
test_a_review_seen_only_in_the_task_records_counts_as_started
test_heavy_merges_only_with_both_records
test_only_the_closing_pull_request_of_a_heavy_spec_waits
test_what_heavy_cannot_read_refuses
test_an_emptied_record_is_unreadable_not_empty
test_the_gate_reads_again_right_before_the_merge
test_the_text_the_merge_supplies_is_read
test_a_rehearsal_counts_only_for_its_own_spec_with_its_evidence
test_a_heavy_level_that_no_longer_applies_costs_nothing
test_heavy_applies_until_the_issue_is_closed_and_again_once_reopened
test_round_one_critical_waits_for_a_check_or_a_second_round
test_a_failed_round_one_check_can_be_picked_up_by_the_version_before
test_a_critical_fix_only_partly_done_is_checked_again
test_a_reviewer_whose_program_is_missing_is_no_reviewer
test_the_program_is_looked_up_where_the_check_runs
test_a_partly_done_fix_is_held_only_where_a_reviewer_resolves
test_a_round_one_check_is_not_seen_by_the_version_before
test_a_clean_round_two_settles_round_one
test_levels_need_a_usable_gpt_review_rule
test_a_low_account_is_told_once_per_account_and_reset
test_level_changes_are_settled_whole"
pids=()
for t in $CASES; do
  "$t" > "$TMP_ROOT/$t.out" 2>&1 &
  pids+=("$!")
done
rc=0
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
for t in $CASES; do cat "$TMP_ROOT/$t.out"; done
exit "$rc"
