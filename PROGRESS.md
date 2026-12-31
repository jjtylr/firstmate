# ripplez #1637: cut repeated setup in session runner tests

Spec: https://github.com/jjtylr/ripplez/issues/1637
Branch `fm/ripplez-1637-runner-setup`, cut from main at 14f7550b.
These notes replace an earlier build's notes that main still carried in this file.

## Plan

### 1. Less repeated setup in `tests/fm-session-runner.test.sh`

- Today every `reset` builds the same Git repository again: an empty base commit on main, with the task branch checked out at it.
- Approach: build that repository once per run under the run's own temporary root, and have `reset` copy it into the emptied worktree.
- Decisions:
  - Only the repository is copied.
    The worker record, status, busy records, brief, and call logs are still written fresh from the case's own inputs, because they differ by case and are cheap.
  - One `git for-each-ref` checks each copy: exactly main and the checked-out `fm/w1`, both at the base commit, and that commit readable.
    Reason: one process covers a missing ref, a missing object, a wrong checkout, and an extra ref.
  - The copy is checked before the worker record is written, so a bad copy stops the case with nothing for the runner to act on.
  - It is a plain copy with no links, so a case can never write into the original.
- Test: `test_each_case_starts_from_its_own_base`.

## Done when

- [x] 1. Less repeated setup, with every case kept

## Counted, not timed

- Counted by reading the file: 118 case runs before this change call `reset` about 265 times, through 110 direct calls, helpers, and loops.
- A trace of the old setup in a scratch repository, leaving out the host's own hooks, shows four Git processes each time: init, commit, the maintenance check commit starts, and checkout.

| Git processes for the starting repository | Before | After |
| --- | --- | --- |
| Once per run | 0 | 5 |
| Each reset | 4 | 1, plus one `cp` |
| Whole file, about 265 resets | about 1,060 | about 270, plus about 265 `cp` |

- The new case adds its own two full resets and five refused ones.
- Lint passed on the one changed script; the workflow lint passed.
- The eight affected cases ran once, by name, in one serial run: 8 passed, none failed or skipped, and the run ended normally in 113 seconds.
  They are the new case, the fresh session, the scoped notes readers, inherited notes, the fix check's own diff, the limits wait that keeps unsaved edits, and both handoff cases.
- The other cases were not run, as the spec leaves out the full suite.
- Last good commit for the test file: 3f0fc094.
- One session, claude-opus-5-6; its hours and tokens are in firstmate's own record, not measured here.
