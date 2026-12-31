# ripplez #1638: cut repeated setup in worker relaunch tests

Spec: https://github.com/jjtylr/ripplez/issues/1638
Branch `fm/ripplez-1638-relaunch-setup`, cut from main at 14f7550b.
These notes replace an earlier build's notes that main still carried in this file.

## Plan

### 1. Less repeated setup in `tests/fm-control-relaunch.test.sh`

- Today every `add_ship_task` call makes a project, its first commit, a bare origin and a linked worktree from nothing.
  The commit and the origin's content are the same each time.
- Approach: build the project and its origin once per run of the file, and copy both into each case with one `cp -R`.
  Each case still adds its own origin address and makes its own worktree and branch with Git.
- Decisions:
  - Only `add_ship_task` changes.
    Reason: the second mate, promoted scout, herdr and rex cases have their own distinct setups, and the spec keeps those fresh.
  - The prepared pair is built under another name and renamed into place only when whole, with both sides at the same commit.
    Reason: an interrupted build is never used.
  - Any failed setup step now fails the test.
    Reason: a case must not run on half a setup.
  - The prepared origin has its own `origin` entry removed, so a copy names no other path.
  - Setup runs without the caller's Git variables, configuration, templates and hooks.
  - Copying a kept worktree too was rejected: its links hold absolute paths and the task's branch, so rewriting them by hand would make the proof weaker.
- Test: `test_ship_setups_share_no_state_between_cases`, then every case that reaches `add_ship_task`.

## Done when

- [ ] 1. Less repeated setup, with no leak between cases

## Counted, not timed

One setup, counted by logging Git's own process starts, children included:

| | Before | After, each case | After, once per file |
| --- | --- | --- | --- |
| Git commands typed | 6 | 2 | 7 |
| Git processes | 10 | 4 | 9 |
| Copy commands | 0 | 1 | 0 |
| Files at the end | 59 | 59 | 49 |

- The copy writes 49 files, about 56 KB. The old setup ended with the same 59 files, written by Git itself; 6 of them were hard links, and those are now separate files.
- Removed from each case: `init`, `add`, `commit` and `clone --bare`.
