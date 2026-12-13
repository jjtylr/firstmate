#!/usr/bin/env bash
# Behavior tests for the shipped-spec refusal in `bin/fm-captain-hold.sh hold`:
# a task whose note carries a `Spec <issue URL>` line cannot be held once the
# spec has shipped (its issue is closed, or a pull request that closes it has
# merged). A PR that only says Part of / Refs does not count, a task with no
# spec line is unaffected, and a GitHub that cannot be reached holds anyway with
# a warning. Real tasks-axi; `gh` is a stub; nothing touches GitHub.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# TMP_ROOT and TASKS_AXI_BIN are read by tests/captain-hold-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-captain-hold-spec)
# shellcheck disable=SC2034
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

SPEC_URL=https://github.com/sample/repo/issues/7

# A gh stub that prints <answer> as the `state merged-count` line the script asks
# for, or fails when <answer> is "fail".
spec_home() {  # <name> <answer>
  local home
  home=$(make_home "$1")
  cat > "$home/fakebin/gh" <<SH
#!/usr/bin/env bash
[ "$2" != fail ] || exit 1
printf '%s\n' "$2"
SH
  chmod +x "$home/fakebin/gh"
  tasks_in "$home" add spec-build "Build the sample spec" --repo sample --body "Spec $SPEC_URL" >/dev/null \
    || fail "could not create the spec task"
  printf '%s\n' "$home"
}

try_hold() {  # <home> <task-id>; stderr to <home>/hold.err
  run_captain "$1" hold "$2" --reason "wait for a check after launch" 2> "$1/hold.err" >/dev/null
}

assert_refused() {  # <home> <label>
  local home=$1
  if try_hold "$home" spec-build; then fail "$2: the hold went ahead"; fi
  grep -q "has shipped; close its issue" "$home/hold.err" || fail "$2: the refusal did not say what to do: $(cat "$home/hold.err")"
  tasks_in "$home" show spec-build 2>/dev/null | grep -q "hold_kind: captain" && fail "$2: the refused hold wrote a hold"
  pass "$2"
}

test_closed_issue_is_refused() { assert_refused "$(spec_home spec-closed 'CLOSED 0')" "a hold on a spec whose issue is closed is refused"; }
test_merged_closing_pr_is_refused() { assert_refused "$(spec_home spec-merged 'OPEN 1')" "a hold on a spec a merged closing PR shipped is refused"; }

test_part_of_pr_is_allowed() {
  local home
  home=$(spec_home spec-part 'OPEN 0')
  try_hold "$home" spec-build || fail "a merged Part-of PR blocked the hold: $(cat "$home/hold.err")"
  [ ! -s "$home/hold.err" ] || fail "an allowed hold warned: $(cat "$home/hold.err")"
  pass "a spec with only a merged Part-of PR can still be held"
}

test_no_spec_line_is_unaffected() {
  local home
  home=$(spec_home spec-none 'CLOSED 1')
  tasks_in "$home" add plain-task "A task with no spec" --repo sample >/dev/null || fail "could not create the plain task"
  try_hold "$home" plain-task || fail "a task with no spec line was refused: $(cat "$home/hold.err")"
  pass "a task with no spec line is unaffected"
}

test_unreachable_github_holds_with_a_warning() {
  local home
  home=$(spec_home spec-down fail)
  try_hold "$home" spec-build || fail "an unreachable GitHub blocked the hold: $(cat "$home/hold.err")"
  grep -q "could not check whether spec sample/repo#7 has shipped" "$home/hold.err" \
    || fail "no warning that the check could not run: $(cat "$home/hold.err")"
  pass "a hold goes ahead with a warning when GitHub cannot be reached"
}

test_closed_issue_is_refused
test_merged_closing_pr_is_refused
test_part_of_pr_is_allowed
test_no_spec_line_is_unaffected
test_unreachable_github_holds_with_a_warning
