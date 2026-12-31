# ripplez #1635: cut repeated setup in scoring round tests

Spec: https://github.com/jjtylr/ripplez/issues/1635
Branch `fm/ripplez-1635-climb-setup`, cut from main at 04a03282.
These notes replace an earlier build's notes that main still carried in this file.

## Plan

### 1. Less repeated setup in `tests/fm-session-runner-climb.test.sh`

- Today `round_task` runs a scorer worker and seven dry-run scorings before each case that needs a climb ready for round 1.
  Measured on a few cases: about 9 seconds each time, about 40 times in the file.
- Approach: the first setup that passes its dry run is kept under the run's own temporary root, and later calls with the same inputs restore a copy of it.
  The judged-round tests already do this; here the inputs and the copy are also checked.
- Decisions:
  - The inputs are compared whole (task record, brief, project copy, worker, config, environment), so a `Limits:` line, a config file, or another worker runs the original setup.
    Reason: no list of exceptions to keep in step.
  - A kept setup is renamed into place only when whole, and its fingerprint is checked before each restore; a changed one fails the test.
    Reason: a silent fallback would hide a case that writes into it.
  - A restored setup must be at the round phase, with its scorer lock holding and its project copy clean at the start.
  - The sandbox case asks for a fresh setup; dry-run and end-to-end cases never used `round_task` and are unchanged.
- Test: `test_climb_round_setup_reuse`.

## Done when

- [x] 1. Less repeated setup, proven, and a faster complete file

## Tried and measured

- Same Mac, runner, and environment, one run at a time; both runs ended normally with no failed or skipped case.

| | Unchanged | Candidate |
| --- | --- | --- |
| Cases passed | 49 of 49 | 50 of 50 (the same 49 and the new one) |
| Whole file | 935 s | 703 s |
| Setups | 42, taking 369 s | 46, 37 of them restored, taking 105 s |
| Scorings | 572 | 357 |
| Load before and after | 14, 14 | 17, 17 |

- Scorings are those run in the test's own shell; the one dry run that a case starts through the command is in neither count.
- A first unchanged run was stopped by a 900-second limit with two cases left, so it was thrown away and run again.
- Two broken variants were each caught by the new case: one that never compared inputs, and one that laid the kept project copy over the last case's.
- Last good commit for the test file: 5ddcb699.
- One session, claude-opus-5-6; its hours and tokens are in firstmate's own record, not measured here.
