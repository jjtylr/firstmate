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

# --- item 2: one list, one check of the corrections, proven escalation ---------

handover_named() {  # <case_dir> <findings text> [--review <attempt>]...
  local case_dir=$1
  printf '%s\n' "$2" > "$case_dir/findings-named.md"
  shift 2
  fix_runner "$case_dir" review task-x1 "$case_dir/findings-named.md" "$@"
}
inbox_count() { find "$1/state/task-x1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -c .; }

# publish_review_link <case_dir> <attempt> <round> <head>: a proven review of
# task-x1's pull request, published by the library's own publish, as a spawn
# publishes one.
publish_review_link() {
  ( . "$ROOT/bin/fm-wake-lib.sh" && . "$ROOT/bin/fm-review-proof-lib.sh" \
    && fm_review_link_publish "$1/home/data" "$2" "$(jq -cn --arg pr "$PR" --arg h "$4" --arg r "$3" '{type: "review", builder: "task-x1",
      spec: "acme/widgets#77", pr: $pr, branch: "main", head: $h, round: ($r | tonumber),
      reviewer: {task: "rev-late", harness: "pi", model: "openai-codex/gpt-6.2-sol"}, status: "proven", why: null}')" >/dev/null ) \
    || fail "the review link $2 was not published"
}
hand_over_link() {  # <case_dir> <attempt>: its findings record, as the handover writes it
  ( . "$ROOT/bin/fm-wake-lib.sh" && . "$ROOT/bin/fm-review-proof-lib.sh" \
    && fm_review_findings_publish "$1/home/data" "$1/home/data/task-x1/link-$2" '{"to_fix":0,"filed":0,"partial":0}' >/dev/null ) \
    || fail "the findings of $2 were not published"
}
escalation_board() {  # <case_dir>: a Bridge that takes an ask once per id and fails one when asked
  printf 'climb-board-as=mate-test\n' >> "$1/home/config/session-runner"
  cat > "$1/fakebin/board" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CASE/board.log"
if [ "$1" = ask ]; then
  if [ -e "$FM_TEST_CASE/fail-ask" ]; then rm -f "$FM_TEST_CASE/fail-ask"; exit 1; fi
  printf 'asked: question 4217\n'
fi
SH
  chmod +x "$1/fakebin/board"
}

test_one_list_per_round() {
  local case_dir out a1 a2 a3 t rc
  local list=$'- the retry log names no attempt\n- critical: a resumed upload is counted twice\n- the summary misses the third piece'
  case_dir=$(proof_case one-list)
  for t in rev-1 rev-2 rev-3; do
    : > "$case_dir/.spawn-window"
    out=$(spawn_review "$case_dir" "$t" task-x1 '' --model claude-sonnet-5-6 2>&1) || fail "$t did not launch: $out"
  done
  a1=$(attempt_of "$case_dir" rev-1) a2=$(attempt_of "$case_dir" rev-2) a3=$(attempt_of "$case_dir" rev-3)
  # Naming only the latest review, or leaving one out, is refused, and nothing reaches the builder.
  out=$(handover_named "$case_dir" "$list" --review "$a3" 2>&1) && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a handover naming only the latest review was not refused ($rc): $out"
  assert_contains "$out" "review round 1 of task-x1 also has $a1, $a2, not named here" "the refusal names the reviews left out"
  out=$(handover_named "$case_dir" "$list" --review "$a1" --review "$a3" 2>&1) && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a handover leaving one review out was not refused ($rc): $out"
  assert_contains "$out" "also has $a2, not named here" "the refusal names the one left out"
  assert_absent "$case_dir/home/data/task-x1/review-1.md" "a refused handover wrote a list"
  assert_equals 0 "$(inbox_count "$case_dir")" "a refused handover sent the builder something"
  assert_absent "$case_dir/home/data/task-x1/findings-$a3" "a refused handover recorded findings"
  # Every review named: one list holding every finding, sent to the builder once.
  out=$(handover_named "$case_dir" "$list" --review "$a1" --review "$a2" --review "$a3" 2>&1) || fail "the full handover was refused: $out"
  assert_contains "$out" "so its one list was sent to its worker's instruction inbox" "the builder is sent the list"
  assert_equals 1 "$(inbox_count "$case_dir")" "the builder gets one message"
  for t in '- [ ] R1.1. the retry log names no attempt' '- [ ] R1.2. critical: a resumed upload is counted twice' '- [ ] R1.3. the summary misses the third piece'; do
    grep -qxF -- "$t" "$case_dir/state/task-x1.inbox/"*.msg || fail "the builder's one list lacks: $t"
  done
  for t in "$a1" "$a2" "$a3"; do
    [ -f "$case_dir/home/data/task-x1/findings-$t" ] || fail "review $t got no findings record"
  done
  # Naming a review already handed over again is refused, and sends nothing more.
  out=$(handover_named "$case_dir" '- one more' --review "$a1" 2>&1) && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a review handed over twice was not refused ($rc): $out"
  assert_contains "$out" "review $a1 was already handed over, in review round 1" "the refusal names its round"
  assert_equals 1 "$(inbox_count "$case_dir")" "the builder still has one message"
  pass "three reviews of one round become one list, sent to the builder once; naming only some is refused"
}

test_partial_critical_is_checked() {
  local case_dir label r1 i=0 round1 out
  local -a labels=('partial: critical:' 'critical: partial:' '[partial] [critical]' 'Partial: CRITICAL:' '[Critical] [Partial]')
  for label in "${labels[@]}"; do
    i=$((i + 1))
    for r1 in with without; do
      round1='# Review round 1 of task-x1'
      [ "$r1" = without ] || round1=$'# Review round 1 of task-x1\n\nFix these:\n\n- [ ] R1.1. critical: a piece is lost'
      case_dir=$(FIX_CASE_ROUND1=$round1 FIX_CASE_FINDINGS="- $label R1.1 the retry still drops a piece" \
        fix_case "partial-$i-$r1" conversation "$FIX_PASS")
      grep -qxF -- '- [ ] R2.1. critical: partial: R1.1 the retry still drops a piece' "$case_dir/home/data/task-x1/review-2.md" \
        || fail "'$label' ($r1 round one's critical finding) is not written critical: $(cat "$case_dir/home/data/task-x1/review-2.md")"
      grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" 2>/dev/null \
        || fail "'$label' ($r1 round one's critical finding) asks for no fix check"
      fix_push "$case_dir" 'keep every piece'
      out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "'$label' ($r1): the fix check did not run: $out"
      assert_contains "$(cat "$case_dir/prompt.1")" 'R2.1: partial: R1.1 the retry still drops a piece' "'$label' ($r1): the reviewer is given the partly done critical fix"
    done
  done
  pass "a partly done critical finding stays critical in every label order and case, and is checked"
}

test_corrections_checked_once_per_head() {
  local case_dir out rc
  # A cut right after the reviewer answered: the restart takes that answer up
  # and spends no second attempt; the same head is never judged again.
  case_dir=$(fix_case head-answer conversation "$FIX_FAIL" "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  # shellcheck disable=SC2016 # $$ is the fix check's own shell, at the seam
  out=$(FM_TEST_SEAM=1 FM_FC_SEAM_AFTER_ANSWER='kill -9 $$' fix_runner "$case_dir" fix-check task-x1 2>&1) && rc=0 || rc=$?
  [ "$rc" != 0 ] || fail "the cut check did not stop at its seam: $out"
  assert_absent "$case_dir/home/data/task-x1/findings-task-x1-fc1" "the cut left a findings record"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the restarted check failed: $out"
  assert_contains "$out" 'took up check 1, already answered at' "the restart takes up its own answer"
  assert_equals 1 "$(cat "$case_dir/answers.n")" "the reviewer was asked once"
  grep -qxF fails=1 "$case_dir/state/task-x1.fix-check" || fail "the taken-up failure was not counted once"
  assert_equals fail "$(head -n 1 "$case_dir/home/data/task-x1/findings-task-x1-fc1" | jq -r .verdict)" "its findings record is its own verdict"
  assert_absent "$case_dir/home/data/task-x1/link-task-x1-fc2" "a second attempt was linked"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "the same head was checked again: $out"
  assert_contains "$out" 'already failed at' "the same head is refused"
  assert_equals 1 "$(cat "$case_dir/answers.n")" "and no reviewer was asked"
  # A cut right after its findings record: the restart acts on it, once.
  case_dir=$(fix_case head-findings conversation "$FIX_FAIL" "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  # shellcheck disable=SC2016
  out=$(FM_TEST_SEAM=1 FM_FC_SEAM_AFTER_FINDINGS='kill -9 $$' fix_runner "$case_dir" fix-check task-x1 2>&1) && rc=0 || rc=$?
  [ "$rc" != 0 ] || fail "the second cut did not stop at its seam: $out"
  grep -qxF fails=0 "$case_dir/state/task-x1.fix-check" || fail "the cut counted its failure before the findings record"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the check restarted after its findings failed: $out"
  assert_contains "$out" 'took up check 1' "the restart takes up the recorded verdict"
  grep -qxF fails=1 "$case_dir/state/task-x1.fix-check" || fail "the recorded failure was not counted once"
  assert_equals 1 "$(cat "$case_dir/answers.n")" "the reviewer was asked once"

  # New scope widens the check: files the corrections change beyond the files
  # the findings name are judged in the same check.
  case_dir=$(FIX_CASE_FINDINGS='- critical: resume.txt can double-count a piece' fix_case scope conversation "$FIX_PASS" \
    $'R2.1: FIXED\nSCOPE: problem - other.txt drops every retry\nVERDICT: fail' $'R2.1: FIXED\nSCOPE: clear\nVERDICT: pass')
  printf 'retry\n' > "$case_dir/wt/other.txt"
  git -C "$case_dir/wt" add other.txt
  fix_push "$case_dir" 'count each piece once'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "an answer that skipped the new scope passed: $out"
  assert_contains "$(cat "$case_dir/prompt.1")" 'The findings name resume.txt. These files changed beyond them, so they are new scope' "the reviewer is told the new scope"
  assert_contains "$(cat "$case_dir/prompt.1")" 'judge them in this same check: other.txt.' "naming its files"
  grep -qxF state=error "$case_dir/state/task-x1.fix-check" || fail "an answer without its SCOPE line is not an error"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the scope problem was not a failed check: $out"
  assert_contains "$(cat "$case_dir/home/data/task-x1/fix-check-1.md")" '- [ ] F2.0. new scope beyond the findings: other.txt (problem: other.txt drops every retry)' \
    "the scope problem goes back to the builder"
  printf 'no retry dropped\n' >> "$case_dir/wt/other.txt"
  git -C "$case_dir/wt" add other.txt
  fix_push "$case_dir" 'and the retry kept'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "a clear scope did not pass: $out"
  assert_contains "$out" 'fix check: passed at' "a clear scope passes"

  # A review of the pull request that ran and is not handed over widens it:
  # the check waits for its handover.
  case_dir=$(fix_case widen conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  publish_review_link "$case_dir" rev-late.r1.1 2 "$(git -C "$case_dir/wt" rev-parse HEAD)"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "the check ran past a review not handed over: $out"
  assert_contains "$out" 'review rev-late.r1.1 of this pull request ran and is not handed over' "the check says which review it waits for"
  assert_absent "$case_dir/answers.n" "a reviewer was asked before the review was handed over"
  hand_over_link "$case_dir" rev-late.r1.1
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the check did not run once the review was handed over: $out"
  assert_contains "$out" 'fix check: passed at' "and passes"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the passed head was refused: $out"
  assert_contains "$out" 'already passed at' "the passed head is not judged again"
  assert_equals 1 "$(cat "$case_dir/answers.n")" "one reviewer for one head"
  pass "the corrections are checked once per head: a restart takes up its own answer, new scope and a later review widen the check"
}

test_two_failures_escalate_once() {
  local case_dir out rc head2 esc sum
  case_dir=$(fix_case escalate conversation "$FIX_FAIL" "$FIX_FAIL")
  escalation_board "$case_dir"
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the first failed check is not an error"
  fix_push "$case_dir" 'count a resumed piece once too'
  head2=$(git -C "$case_dir/wt" rev-parse HEAD)
  touch "$case_dir/fail-ask"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the second failed check is not an error: $out"
  assert_contains "$out" 'the build is stopped and no further check runs' "the second failure stops the build"
  assert_contains "$out" 'escalation-2-2 is not proven delivered' "and says its escalation is not delivered yet"
  esc=$(head -n 1 "$case_dir/home/data/task-x1/escalation-2-2") || fail "no escalation was published"
  sum=$(printf '%s' 'resume can double-count a piece' | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)
  assert_equals "escalation|$head2|2|2|fixcheck-task-x1-r2-2|architect-widgets|R2.1|resume can double-count a piece|$sum" \
    "$(jq -r '[.kind, .head, (.round | tostring), (.fails | tostring), .qid, .to, .findings[0].id, .findings[0].text, .findings[0].sha256] | join("|")' <<< "$esc")" \
    "the escalation names the full head and every outstanding finding with its text's sum"
  assert_contains "$(jq -r .text <<< "$esc")" 'Still not fixed: F2.1. resume can double-count a piece' "its text carries the outstanding list"
  assert_contains "$(jq -r .text <<< "$esc")" "at head $head2" "and the full head"
  assert_absent "$case_dir/home/data/task-x1/asked-2-2" "a failed send was recorded as delivered"
  assert_grep 'is not proven delivered' "$case_dir/state/.wake-queue" "firstmate is woken with the undelivered escalation"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "a stopped build merged"
  assert_grep 'escalation-2-2 is not proven delivered' "$case_dir/merge.err" "the merge refusal names the undelivered escalation"
  # A restart sends it again, with the same id, and proves delivery once.
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a stopped build took a third check: $out"
  assert_contains "$out" 'stopped after its second failed fix check' "the stop holds"
  assert_contains "$out" 'escalation-2-2 was delivered to architect-widgets (question 4217, id fixcheck-task-x1-r2-2)' "the restart delivers the escalation"
  assert_equals '4217|escalation-2-2' "$(head -n 1 "$case_dir/home/data/task-x1/asked-2-2" | jq -r '[(.question | tostring), .escalation] | join("|")')" \
    "its delivery is recorded with the Bridge's question"
  assert_equals 2 "$(grep -c -- 'ask --from mate-test --to architect-widgets --id fixcheck-task-x1-r2-2 ' "$case_dir/board.log")" "both sends carry one id"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "a stopped build merged after its escalation"
  assert_grep 'escalation-2-2 was delivered to architect-widgets' "$case_dir/merge.err" "the merge refusal says it was delivered"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a stopped build took a check: $out"
  assert_equals 2 "$(grep -c . "$case_dir/board.log")" "a delivered escalation is never sent again"
  assert_equals 2 "$(cat "$case_dir/answers.n")" "no third reviewer was asked"
  pass "two failed checks stop the build and publish one escalation, delivered once through a failed send and a restart"
}

test_stops_levels_and_gates_kept() {
  local case_dir out before
  # A stop outlasts a later review and go-on.
  case_dir=$(fix_case keep-stop run "$FIX_FAIL" "$FIX_FAIL")
  escalation_board "$case_dir"
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the first failed check is not an error"
  fix_push "$case_dir" 'count a resumed piece once too'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the second failed check is not an error"
  publish_review_link "$case_dir" rev-late.r1.1 2 "$(git -C "$case_dir/wt" rev-parse HEAD)"
  before=$(cat "$case_dir/state/task-x1.fix-check")
  out=$(handover_named "$case_dir" '- critical: one more' --review rev-late.r1.1 2>&1) && fail "a stopped build took a widening review: $out"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a later review reopened a stopped check: $out"
  assert_contains "$out" 'stopped after its second failed fix check' "the stop is what refuses"
  fix_runner "$case_dir" go-on task-x1 --stop 4 >/dev/null 2>&1 || true
  assert_equals "$before" "$(cat "$case_dir/state/task-x1.fix-check")" "a widening review and go-on left the stopped check as it was"
  assert_equals 2 "$(cat "$case_dir/answers.n")" "no third reviewer was asked"
  # A reviewer not independent of the builder is refused, not a check.
  case_dir=$(fix_case keep-independent conversation "$FIX_PASS")
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"claude","model":"claude-opus-5-5","effort":"high","provider":"anthropic"},"facts":["review:anthropic"]}]}' \
    > "$case_dir/home/config/crew-dispatch.json"
  fm_fake_exit0 "$case_dir/fakebin" claude
  fix_push "$case_dir" 'count each piece once'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a reviewer on the builder's own profile passed the check: $out"
  assert_contains "$out" 'not independent' "the refusal says why"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "a check by the builder's own profile opened the merge"
  # Review levels are kept: light has one round and checks its critical fix
  # (tests/fm-review-level.test.sh, test_light_has_one_round_and_a_check_of_its_critical_fix).
  pass "a stop outlasts a widening review and go-on, and a reviewer on the builder's profile is refused"
}

# FM_REVIEW_PROOF_ONLY=<test name> runs that one case.
for proof_test in test_review_is_linked_before_it_starts test_one_started_and_findings_per_attempt \
  test_unproven_links_block_only_their_build test_one_list_per_round test_partial_critical_is_checked \
  test_corrections_checked_once_per_head test_two_failures_escalate_once test_stops_levels_and_gates_kept; do
  [ -z "${FM_REVIEW_PROOF_ONLY:-}" ] || [ "$proof_test" = "$FM_REVIEW_PROOF_ONLY" ] || continue
  "$proof_test"
done
