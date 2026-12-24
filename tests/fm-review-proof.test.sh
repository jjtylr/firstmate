#!/usr/bin/env bash
# tests/fm-review-proof.test.sh - write-once proof that each review and fix
# check judged the build it names (bin/fm-review-proof-lib.sh), driven through
# the real commands: bin/fm-spawn.sh (fake tmux), bin/fm-session-runner.sh
# (the handover and the fix check) and bin/fm-pr-merge.sh (the merge check),
# with stand-in forge, board and reviewer programs. The merge fixtures are
# tests/fm-pr-merge.test.sh's, loaded without running its cases.
set -u

FM_PR_MERGE_FIXTURES_ONLY=1
# shellcheck source=tests/fm-pr-merge.test.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge.test.sh"
unset FM_PR_MERGE_FIXTURES_ONLY

PR=https://github.com/example/repo/pull/301
HEAD1=1111111111111111111111111111111111111111

# proof_gh <case_dir> <head>: the forge's head is <head>; a pull request view
# asking for its head branch (the link's read) answers from github-link.json
# beside the fake bin, everything else as tests/fm-pr-merge.test.sh's gh.
proof_gh() {
  local case_dir=$1 head=$2
  add_gh_mocks "$case_dir" "$head"
  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh.real"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
dir=$(cd "$(dirname "$0")/.." && pwd)
case "$*" in
  *"--json headRefName,headRefOid,url"*)
    printf '%s\n' "$*" >> "$dir/gh-link.log"
    [ -f "$dir/github-link.json" ] || exit 1
    cat "$dir/github-link.json"
    ;;
  *) exec "$(dirname "$0")/gh.real" "$@" ;;
esac
SH
  chmod +x "$case_dir/fakebin/gh"
  printf '{"headRefName":"%s","headRefOid":"%s","url":"%s"}\n' "${PROOF_BRANCH:-fm/build-1}" "$head" "$PR" > "$case_dir/github-link.json"
}

# builder_meta <case_dir> <task> <branch> [pr]: a ship build of example/repo.
builder_meta() {
  local case_dir=$1 t=$2 branch=$3 pr=${4:-}
  fm_write_meta "$case_dir/state/$t.meta" \
    "window=fm-$t" "worktree=$case_dir/wt" "project=$case_dir/project" "kind=ship" "mode=direct-PR" \
    "branch=$branch" "harness=claude" "model=claude-opus-5-5" "spec=acme/widgets#77" ${pr:+"pr=$pr"}
  mkdir -p "$case_dir/home/data/$t"
  printf 'done [at=1]: PR %s\n' "${pr:-$PR}" > "$case_dir/state/$t.status"
}

# proof_case <name>: a home holding the build task-x1 (branch fm/build-1 of
# example/repo, pull request 301 at HEAD1), a board, and what a spawn needs.
proof_case() {
  local case_dir
  case_dir=$(make_case "$1") || fail "make case $1"
  mkdir -p "$case_dir/home/projects" "$case_dir/home/user-home" "$case_dir/home/state"
  printf 'claude\n' > "$case_dir/home/config/crew-harness"
  printf '%s\n' "$$" > "$case_dir/state/.lock"
  touch "$case_dir/state/.last-watcher-beat"
  # A manual backlog: a review's spawn needs no work item of its own here.
  printf 'manual\n' > "$case_dir/home/config/backlog-backend"
  fm_git_init_commit "$case_dir/project"
  git -C "$case_dir/project" remote add origin https://github.com/example/repo.git
  builder_meta "$case_dir" task-x1 fm/build-1 "$PR"
  printf 'board=%s\nalert-project=Firstmate\n' "$case_dir/fakebin/board" > "$case_dir/home/config/builder-skills"
  cat > "$case_dir/fakebin/board" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(cd "$(dirname "$0")/.." && pwd)/board.log"
SH
  # tmux records, when the worker's launch script is sent into its window,
  # the build's link proofs and its fix-check record; it fails one launch when
  # asked.
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
dir=$(cd "$(dirname "$0")/.." && pwd)
printf '%s\n' "$*" | cut -c1-200 >> "$dir/tmux.log"
window_file="$dir/.spawn-window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*) [ -z "${FM_FAKE_PANE_COMMAND:-}" ] || printf '%s\n' "$FM_FAKE_PANE_COMMAND"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name= previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    printf '%s\n' "$name" > "$window_file"
    ;;
  send-keys)
    case "$*" in
      *" -l "*)
        if [ -e "$dir/fail-launch" ]; then rm -f "$dir/fail-launch"; exit 1; fi
        n=$(( $(cat "$dir/launches" 2>/dev/null || echo 0) + 1 ))
        printf '%s\n' "$n" > "$dir/launches"
        ls "$dir/home/data/task-x1" > "$dir/at-launch.$n" 2>/dev/null
        cat "$dir/state/task-x1.fix-check" > "$dir/at-launch-hold.$n" 2>/dev/null
        ;;
    esac
    ;;
  kill-window) : > "$window_file" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/board" "$case_dir/fakebin/tmux"
  fm_fake_exit0 "$case_dir/fakebin" treehouse no-mistakes
  proof_gh "$case_dir" "$HEAD1"
  printf '%s\n' "$case_dir"
}

proof_env() {  # <case_dir> <command...>
  local case_dir=$1
  shift
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" HOME="$case_dir/home/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" FM_PROJECTS_OVERRIDE="$case_dir/home/projects" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_TEST_CASE="$case_dir" \
    FM_TEST_GH_LOG="$case_dir/gh.log" FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
    PATH="$case_dir/fakebin:$PATH" "$@"
}

# spawn_review <case_dir> <task> <review-of> <extra brief line> [spawn args...]:
# a fresh scout whose instructions carry "Review of: <review-of>".
spawn_review() {
  local case_dir=$1 t=$2 of=$3 extra=$4
  shift 4
  [ -d "$case_dir/rwt-$t" ] || fm_git_worktree "$case_dir/rp-$t" "$case_dir/rwt-$t" "fm/$t"
  mkdir -p "$case_dir/home/data/$t"
  {
    printf "# Task\n## Captain's intent\nReview the build.\n\n## Firstmate spec\nReview of: %s\n" "$of"
    [ -z "$extra" ] || printf '%s\n' "$extra"
  } > "$case_dir/home/data/$t/brief.md"
  FM_FAKE_PANE_PATH="$case_dir/rwt-$t" proof_env "$case_dir" "$ROOT/bin/fm-spawn.sh" "$t" "$case_dir/rp-$t" --scout "$@"
}

relaunch_review() {  # <case_dir> <task> [spawn args...]
  local case_dir=$1 t=$2
  shift 2
  # The worker has exited: its pane is back at a shell.
  FM_FAKE_PANE_COMMAND=zsh FM_FAKE_PANE_PATH="$case_dir/rwt-$t" proof_env "$case_dir" "$ROOT/bin/fm-spawn.sh" "$t" --relaunch "$@"
}

attempt_of() { sed -n 's/^review_attempt=//p' "$1/state/$2.meta"; }
link_of() { head -n 1 "$1/home/data/$2/link-$3"; }
ledger_rows() { jq -c "$2" "$1/state/fleet-ledger.jsonl" 2>/dev/null; }

handover() {  # <case_dir> <task> <findings text>
  printf '%s\n' "$3" > "$1/findings-$2.md"
  fix_runner "$1" review "$2" "$1/findings-$2.md"
}

test_review_is_linked_before_it_starts() {
  local case_dir out a link kind extra
  for kind in with-spec without-spec; do
    case_dir=$(proof_case "linked-$kind")
    extra=
    [ "$kind" = without-spec ] || extra='Spec: https://github.com/acme/widgets/issues/77'
    out=$(spawn_review "$case_dir" rev-1 task-x1 "$extra" --model claude-sonnet-5-6 2>&1) || fail "$kind: the review did not launch: $out"
    a=$(attempt_of "$case_dir" rev-1)
    [ -n "$a" ] || fail "$kind: the review's task record names no attempt"
    cp "$case_dir/at-launch.1" "$case_dir/at-launch" 2>/dev/null || : > "$case_dir/at-launch"
    cp "$case_dir/at-launch-hold.1" "$case_dir/at-launch-hold" 2>/dev/null || : > "$case_dir/at-launch-hold"
    assert_grep "link-$a" "$case_dir/at-launch" "$kind: the link was not published before the reviewer was launched (at launch: $(tr '\n' ' ' < "$case_dir/at-launch"))"
    link=$(link_of "$case_dir" task-x1 "$a")
    assert_equals "link|review|task-x1|acme/widgets#77|$PR|$HEAD1|1|rev-1|claude|claude-sonnet-5-6|proven" \
      "$(jq -r '[.kind, .type, .builder, .spec, .pr, .head, (.round | tostring), .reviewer.task, .reviewer.harness, .reviewer.model, .status] | join("|")' <<< "$link")" \
      "$kind: the link names the builder, spec, pull request, full head, round and reviewer"
    assert_grep "hold=link:$a" "$case_dir/at-launch-hold" "$kind: the build was not held before the reviewer was launched"
    assert_grep 'required=1' "$case_dir/at-launch-hold" "$kind: the hold does not refuse the version before's merge"
    grep -rqF "Review link: this review is of build task task-x1, pull request $PR, at head $HEAD1, review round 1." "$case_dir/home/data/rev-1" \
      || fail "$kind: the reviewer's launch brief does not name what it was linked to"
    assert_equals 'review_of=task-x1' "$(grep '^review_of=' "$case_dir/state/rev-1.meta")" "$kind: review_of is recorded as before"
  done
  # A builder without a recorded pull request is linked by its branch.
  case_dir=$(proof_case linked-branch)
  builder_meta "$case_dir" task-x1 fm/build-1
  out=$(spawn_review "$case_dir" rev-1 task-x1 '' --model claude-sonnet-5-6 2>&1) || fail "branch: the review did not launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  assert_grep 'pr view fm/build-1 --repo example/repo --json headRefName,headRefOid,url' "$case_dir/gh-link.log" \
    "branch: the forge was not asked for the build branch's pull request"
  assert_equals "$PR|$HEAD1|proven" "$(link_of "$case_dir" task-x1 "$a" | jq -r '[.pr, .head, .status] | join("|")')" \
    "branch: the link names the pull request found by branch"
  # A review of the pull request by URL links the same build.
  case_dir=$(proof_case linked-url)
  out=$(spawn_review "$case_dir" rev-1 "$PR" '' --model claude-sonnet-5-6 2>&1) || fail "url: the review did not launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  assert_equals "task-x1|proven" "$(link_of "$case_dir" task-x1 "$a" | jq -r '[.builder, .status] | join("|")')" "url: the link names the build"
  pass "a review is linked to its build, spec, pull request, full head, round and reviewer before it starts, with or without a Spec line"
}

test_one_started_and_findings_per_attempt() {
  local case_dir out a1 a2 rc n
  case_dir=$(proof_case once)
  : > "$case_dir/home/config/fleet-ledger"
  # A launch that fails records that, lifts its hold, and starts no review.
  touch "$case_dir/fail-launch"
  out=$(spawn_review "$case_dir" rev-1 task-x1 '' --model claude-sonnet-5-6 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "the failed launch reported success: $out"
  a1=$(find "$case_dir/home/data/task-x1" -name 'link-*' | sed 's#.*/link-##')
  [ -n "$a1" ] || fail "the failed launch published no link: $out"
  [ -f "$case_dir/home/data/task-x1/launchfail-$a1" ] || fail "the failed launch was not recorded beside its link"
  assert_no_grep "link:$a1" "$case_dir/state/task-x1.fix-check" "the failed launch's hold was not lifted"
  # The retried spawn is a new attempt with one review.started.
  : > "$case_dir/.spawn-window"
  out=$(spawn_review "$case_dir" rev-1 task-x1 '' --model claude-sonnet-5-6 2>&1) || fail "the retried review did not launch: $out"
  a2=$(attempt_of "$case_dir" rev-1)
  [ -n "$a2" ] && [ "$a2" != "$a1" ] || fail "the retried review is not a new attempt ($a1, $a2)"
  # Relaunches (a restart, then another model) continue the same attempt.
  out=$(relaunch_review "$case_dir" rev-1 2>&1) || fail "the relaunch failed: $out"
  out=$(relaunch_review "$case_dir" rev-1 --model claude-haiku-5-5 2>&1) || fail "the relaunch on another model failed: $out"
  find "$case_dir/home/data/task-x1" -name "profile-$a2-*" | grep -q . || fail "the relaunch on another model published no profile record"
  assert_equals "[\"$a2\",\"review\",\"$HEAD1\",\"proven\",\"task-x1\",\"$PR\",1]" \
    "$(ledger_rows "$case_dir" 'select(.event == "review.started") | [.attempt, .kind, .head, .link, .of, .pr, .round]')" \
    "one review.started, for the attempt that launched, through a failed launch, a retry and two relaunches"
  out=$(handover "$case_dir" task-x1 '- name the retry in the log' 2>&1) || fail "the handover failed: $out"
  assert_equals "[\"$a2\",\"$HEAD1\",1]" \
    "$(ledger_rows "$case_dir" 'select(.event == "review.findings") | [.attempt, .head, .to_fix]')" \
    "one review.findings, for the attempt handed over"
  assert_equals "$a2|$HEAD1" "$(head -n 1 "$case_dir/home/data/task-x1/findings-$a2" | jq -r '[.attempt, .head] | join("|")')" \
    "the findings record carries its own link's attempt and head"
  assert_absent "$case_dir/home/data/task-x1/findings-$a1" "the attempt that never launched got findings"

  # Each fix check is one attempt: one start, one findings record.
  case_dir=$(fix_case once-fix conversation "$FIX_FAIL" "$FIX_PASS")
  : > "$case_dir/home/config/fleet-ledger"
  fix_push "$case_dir" 'count each piece once'
  printf 'done [at=2]: PR %s\n' "$PR" >> "$case_dir/state/task-x1.status"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the first fix check failed to run: $out"
  fix_push "$case_dir" 'count a resumed piece once too'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the second fix check did not pass: $out"
  assert_equals '["task-x1-fc1","fix-check"]["task-x1-fc2","fix-check"]' \
    "$(ledger_rows "$case_dir" 'select(.event == "review.started") | [.attempt, .kind]' | tr -d '\n')" "one review.started per fix check"
  assert_equals '["task-x1-fc1",1]["task-x1-fc2",0]' \
    "$(ledger_rows "$case_dir" 'select(.event == "review.findings") | [.attempt, .to_fix]' | tr -d '\n')" "one review.findings per fix check"
  for n in 1 2; do
    assert_equals "$(git -C "$case_dir/wt" rev-parse HEAD~$((2 - n)))" \
      "$(head -n 1 "$case_dir/home/data/task-x1/findings-task-x1-fc$n" | jq -r .head)" "fix check $n's findings name the head it judged"
  done
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "the merge after the passing fix check: $(cat "$case_dir/merge.err")"
  pass "a review and a fix check have one review.started and one review.findings per attempt, through a failed launch, a retry, relaunches and a second check"
}

test_unproven_links_block_only_their_build() {
  local case_dir out a n
  # Missing: the pull request's head branch is no task's, so the review is
  # unlinked; the build it may be of is held and its merge Blocked.
  case_dir=$(proof_case missing)
  builder_meta "$case_dir" task-x1 fm/elsewhere "$PR"
  out=$(spawn_review "$case_dir" rev-1 "$PR" '' --model claude-sonnet-5-6 2>&1) || fail "missing: an unproven review must still launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  [ -f "$case_dir/home/data/review-proof/unlinked-$a" ] || fail "missing: no unlinked record"
  assert_equals "missing|task-x1" "$(head -n 1 "$case_dir/home/data/review-proof/unlinked-$a" | jq -r '[.status, (.candidates | join(","))] | join("|")')" \
    "missing: the unlinked record names its candidate"
  out=$(handover "$case_dir" task-x1 'No findings.' 2>&1) || fail "missing: the handover failed: $out"
  for n in 1 2; do
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "missing: merge $n must refuse"
    assert_grep "$a	Blocked	review rev-1 could not be linked to one build (missing" "$case_dir/merge.err" "missing: the refusal names the attempt and why"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "missing: gh pr merge ran"
  done
  assert_equals 1 "$(grep -c -- "--id reviewproof-task-x1-$a" "$case_dir/board.log")" "missing: the architect is told once"
  assert_grep 'tell --to architect-widgets' "$case_dir/board.log" "missing: the spec's architect is told"
  # The version before refuses the held build too.
  assert_grep 'required=1' "$case_dir/state/task-x1.fix-check" "missing: the build is not held for the version before"
  # An unrelated build in the same home still merges.
  builder_meta "$case_dir" task-y1 fm/build-2 https://github.com/example/repo/pull/302
  set +e
  run_pr_merge "$case_dir" task-y1 https://github.com/example/repo/pull/302 > "$case_dir/merge-y.out" 2> "$case_dir/merge-y.err"
  rc=$?
  set -e
  expect_code 0 "$rc" "missing: an unrelated build must merge: $(cat "$case_dir/merge-y.err")"
  # Once the forge's branch is the build's, the unique proven match recovers.
  builder_meta "$case_dir" task-x1 fm/build-1 "$PR"
  out=$(handover "$case_dir" task-x1 'No findings.' 2>&1) || fail "missing: the second handover failed: $out"
  assert_equals "true|proven" "$(link_of "$case_dir" task-x1 "$a" | jq -r '[(.recovered | tostring), .status] | join("|")')" \
    "missing: the recovered link is in the build's folder"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "missing: the recovered build must merge: $(cat "$case_dir/merge.err")"

  # Ambiguous: two tasks have the branch; both are held, neither recovers.
  case_dir=$(proof_case ambiguous)
  builder_meta "$case_dir" task-z1 fm/build-1
  out=$(spawn_review "$case_dir" rev-1 "$PR" '' --model claude-sonnet-5-6 2>&1) || fail "ambiguous: the review must still launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  assert_equals "ambiguous" "$(head -n 1 "$case_dir/home/data/review-proof/unlinked-$a" | jq -r .status)" "ambiguous: the record says so"
  assert_grep "link:$a" "$case_dir/state/task-z1.fix-check" "ambiguous: the other candidate is not held"
  out=$(handover "$case_dir" task-x1 'No findings.' 2>&1) || fail "ambiguous: the handover failed: $out"
  assert_absent "$case_dir/home/data/task-x1/link-$a" "ambiguous: an ambiguous match was recovered"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "ambiguous: the merge must refuse"
  assert_grep "(ambiguous: more than one task has branch fm/build-1" "$case_dir/merge.err" "ambiguous: the refusal says why"

  # Not independent: the reviewer runs on the builder's harness with no model known.
  case_dir=$(proof_case not-independent)
  out=$(spawn_review "$case_dir" rev-1 task-x1 '' 2>&1) || fail "not-independent: the review must still launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  assert_equals "not-independent" "$(link_of "$case_dir" task-x1 "$a" | jq -r .status)" "not-independent: the link says so"
  out=$(handover "$case_dir" task-x1 'No findings.' 2>&1) || fail "not-independent: the handover failed: $out"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "not-independent: the merge must refuse"
  assert_grep "$a	Blocked	its review is not independent" "$case_dir/merge.err" "not-independent: the refusal says why"

  # Proven but never handed over: Blocked, and the version before refuses too.
  case_dir=$(proof_case not-handed)
  out=$(spawn_review "$case_dir" rev-1 task-x1 '' --model claude-sonnet-5-6 2>&1) || fail "not-handed: the review did not launch: $out"
  a=$(attempt_of "$case_dir" rev-1)
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "not-handed: the merge must refuse"
  assert_grep "$a	Blocked	its review of head $HEAD1 has no findings handed over" "$case_dir/merge.err" "not-handed: the refusal says why"
  out=$(handover "$case_dir" task-x1 'No findings.' 2>&1) || fail "not-handed: the handover failed: $out"
  assert_no_grep "link:$a" "$case_dir/state/task-x1.fix-check" "not-handed: the handover left its review's hold"
  # The refused merge's own hold is lifted by the next merge check that clears.
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "not-handed: the merge after the handover: $(cat "$case_dir/merge.err")"
  assert_no_grep 'hold=' "$case_dir/state/task-x1.fix-check" "not-handed: a hold outlived the clear merge check"
  pass "missing, ambiguous, not-independent and unhanded reviews block only their build visibly, tell the architect once, and only a unique proven match recovers"
}

# FM_REVIEW_PROOF_ONLY=<test name> runs that one case.
for proof_test in test_review_is_linked_before_it_starts test_one_started_and_findings_per_attempt \
  test_unproven_links_block_only_their_build; do
  [ -z "${FM_REVIEW_PROOF_ONLY:-}" ] || [ "$proof_test" = "$FM_REVIEW_PROOF_ONLY" ] || continue
  "$proof_test"
done
