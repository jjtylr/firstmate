# ripplez #1248 - keep newer holds on automatic Resume

Spec: https://github.com/jjtylr/ripplez/issues/1248 (read 2026-12-24T01:58:02Z; body sha256 without its final newline df33e95359d2ecea78cb30a423c8eac059d83d76c6b3c57a3f3aaca2acd5b20a, checked), the second re-plan (ruling 40130): Done-when item 5 only.
Branch: `fm/ripplez-1248-retried-hold`, cut from 6b7e7eda, the head of https://github.com/jjtylr/firstmate/pull/130.
Delivery: one new direct pull request in jjtylr/firstmate whose description says `Closes jjtylr/ripplez#1248`, links PR 124 and PR 130 and says their fix checks failed there.
Nothing is pushed to PR 124, PR 130 or their branches.

Items 1 to 4 were built, reviewed and fix-checked on https://github.com/jjtylr/firstmate/pull/124 and https://github.com/jjtylr/firstmate/pull/130; their build notes and review rounds are in those branches' `PROGRESS.md`.

## Done when

- [x] 1. Automatic Hold with a persistent owner
- [x] 2. Conditional automatic Resume
- [x] 3. Decided per item
- [x] 4. One atomic owner write
- [x] 5. A retried plain Hold holds again

## The failed check at 6b7e7eda (the reason for this build)

PR 130's last fix check: R1.3 not fixed. A plain Hold over several items takes over an automatic check's hold on an item that is not the first, and stops after that hold lands but before it writes `decided=<item>` in `state/bridge-hold-applied/partial`.
The item is then released by a route that records no plain note. The retry finds the item free and skips it, because the plain Hold loop of `bin/fm-bridge-hold-note.sh` holds a free item only when it is the spec's first item; a free later item is left alone (`if [ "$id" != "$first_id" ]` ... `auto_owned` returns 1, `continue`).
So the retry's applied record leaves the item out, and a still older plain Hold delivered later is not hidden on it.

## Plan

### 1. Automatic Hold with a persistent owner

Built on PR 124 and PR 130; nothing to build here.
Check at the final head: its cases pass inside the three whole-file runs (see "Before the pull request"); item 5 does not edit their expectations.
Test: `tests/fm-bridge-hold-note.test.sh` `test_auto_hold_records_its_owner_across_a_restart`, `test_auto_hold_never_takes_over_another_hold`, `test_reason_text_never_grants_an_owner`, `test_malformed_auto_hold_is_refused`, `test_auto_hold_only_from_the_bridge`, `test_a_delayed_plain_hold_takes_over_a_pending_automatic_hold`, `test_an_interrupted_automatic_hold_keeps_its_owner`; `tests/fm-bridge-move-note.test.sh` `test_park_takes_over_an_automatic_hold`.
Risk: data

### 2. Conditional automatic Resume

Built on PR 124 and PR 130; nothing to build here. Proving the installed version in the six homes is firstmate's step after the merge.
Check at the final head: as item 1.
Test: `tests/fm-bridge-hold-note.test.sh` `test_auto_resume_lifts_only_its_own_hold`, `test_auto_resume_after_takeover_between_read_and_apply`, `test_malformed_conditional_resume_is_refused`, `test_duplicate_and_older_notes_change_nothing`, `test_partial_resume_retry_finishes_without_lifting_a_new_hold`, `test_plain_resume_still_lifts_every_hold`, `test_a_newer_resume_lifts_its_check_stranded_hold`, `test_an_older_resume_never_lifts_a_newer_hold_of_its_check`; `tests/fm-captain-hold-lifecycle.test.sh` `test_answer_if_auto_lifts_only_the_named_owner`; `tests/fm-bridge-move-note.test.sh` `test_park_and_unpark_hold_only_their_own_hold`, `test_unpark_lifts_only_its_own_park_occurrence`.
Risk: concurrency

### 3. Decided per item

Built on PR 130; nothing to build here. Item 5 reuses its rule unchanged: an item a later applied plain note decided is in `hidden`, and the loop skips it before anything else.
Check at the final head: as item 1.
Test: `tests/fm-bridge-hold-note.test.sh` `test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided`, `test_only_a_deciding_plain_note_hides_a_delayed_plain_hold`, `test_duplicate_hold_after_resume_changes_nothing`, `test_a_retried_plain_note_keeps_each_item_it_decided`, `test_a_stopped_resume_never_lifts_a_hold_placed_in_the_same_second`.
Risk: data

### 4. One atomic owner write

Built on PR 130; nothing to build here.
Check at the final head: as item 1.
Test: `tests/fm-bridge-hold-note.test.sh` `test_a_killed_owner_retry_never_leaves_a_hold_without_owner`, `test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner`.
Risk: data

### 5. A retried plain Hold holds again

Where: only the plain Hold loop of `bin/fm-bridge-hold-note.sh` (the `else` branch of `hold)` under `if [ -n "$auto" ]`). No change to `bin/fm-captain-hold.sh`, the wire format, the applied record, the `partial` steps, the Resume loop, the release mark, the multiline refusal or the older-Resume refusal.

Approach:
- The rule (ruling 40130): on a retry, an item this note tried (`step_tried <item>` finds its `try=<item> -` step) and now finds free is held again with this note's reason, the person's, unless a later applied plain note decided that item.
  It does not tell a takeover that landed from one that never landed: either way this Hold is the person's newest word on the item.
- Order in the loop, per item, unchanged except the new step:
  1. `step_done decided=<item>`: already decided, counted (as now).
  2. `is_hidden <item>`: a later applied plain note decided it, so the item is left alone, held or free (as now). This is the "unless", and it is why Case B leaves the item free.
  3. Tried and held: a hold no automatic check owns counts as decided; one a check owns is taken over again (as now).
  4. New: tried and free. Remember `tried=1` from step 3's `step_tried` and skip the not-first-item test (`if [ "$id" != "$first_id" ]` with `auto_owned` returning 1, `continue`), so the item goes on to `step_add "try=<item> -"` and `hold_item <item> --keep-other-holds`.
     On a free item that holds it with the person's reason and no owner record; exit 0 writes `decided=<item>` and marks the stop, as for any item it holds.
  5. Not tried and not first: only an automatic hold is taken over, a free item is skipped (as now; a first delivery still holds only the first item when free).
- Decision: keep `hold_item --keep-other-holds` for the re-hold rather than a plain hold. If a decision or Park lands on the item between the read and the hold, the lock-checked hold exits 3 and the decision stays; the item is then not counted as decided, as for any item it found held by someone else in the same race today. Reason: a plain hold there would replace a decision placed meanwhile, which item 1 forbids.
- Decision: `held_or_fail` is read once per item in the main shell before the free branch, as step 3 does now, so a backlog read error fails the note and is never taken as free (the R1.8 fault).
- Decision: no new record or field. The retry only adds the item to its own `decided=` list, a format items 3 and 4 already write, so the version before reads it as before (it reads only fields 1 and 2 of `ids` and never reads `partial`). The PR states this; no old-version run is needed beyond saying the record shapes are unchanged, and the item 3 old-reader proof still covers `decided=<list>`.
- Header of `bin/fm-bridge-hold-note.sh` (the paragraph ending "the retry counts every item it already decided and never releases a hold placed on it since"): add that a plain Hold's retry holds again each item it tried and now finds free, with the person's reason, unless a later applied plain note decided that item.
  `docs/configuration.md` "Bridge hold notes", the paragraph starting "Its redelivery counts each item it already decided": add the same sentence and why (an extra hold is a visible wait a Resume clears; a skipped Hold is the fault).
  The loop's own comment above `step_tried` gets the same rule in one line.

Reading of "the check's own route releases item two" in Case A (decision, recorded so the check can judge it):
- In Case A the stop comes after the person's hold has landed on item two. From then the check no longer owns item two (its owner record names the check's reason, not the new one; `hold_owner_of` matches stamp and reason), so the check's automatic Resume keeps item two held by design (items 1 and 2, R1.4; `test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner` pins it).
  So in Case A item two can only be released by a route that records no plain note: `fm-captain-hold.sh answer <item> --release`, the release command firstmate and the check side use outside the Bridge's plain notes (the failed check's own words: "the captain releases that item before retry").
- Cases A and C both use that same release, so C is "the same sequence as A".
  C also gets a second run, C2, where the release is the check's own automatic Resume note (`resume <spec> if-auto <check>`), which does lift item two in C because the takeover never landed. So the literal "check's own route" is proved wherever it can release item two, and ends the same as A.
- In Case A the test first asserts that the check's automatic Resume, had it come instead, could not lift the person's landed hold: not as a step of the sequence, but with `owner <item>` exiting 1 right after the stop.
- This is a test reading, not a departure from the rule; the PR says it in one paragraph.

Test: new `test_a_retried_plain_hold_holds_again_an_item_it_tried` in `tests/fm-bridge-hold-note.test.sh`, using `write_once_stand_in` (`mode-<item>` = `kill`: the hold lands, then the `fm-captain-hold.sh` process is killed; `killbefore`: killed before the hold lands). One spec per case, two items each, neutral names, and message ids per case:
- Case A (items `p1`, `p2` on `acme/widgets#11`):
  1. The check's automatic Hold (message 30, check `chk`) holds `p1` and `p2`.
  2. `echo kill > mode-p2`; the person's plain Hold (message 50) takes over `p1` (decided) and stops right after its hold lands on `p2`, before `decided=p2`. Assert: the note is not in `ids`; `partial` has `try=p2 -` and no `decided=p2`; `p2` is held with the person's reason; `owner p2` exits 1 (the check cannot lift it).
  3. `p2` is released with `run_captain answer p2 --decision-file <f> --release`. Assert `p2` free.
  4. The retry (message 50 again). Assert: `p2` held, reason contains `the captain held`, `owner p2` exits 1, `state/holds.json` shows no `auto` for `p2`, and `applied_line 50` is `50 acme/widgets#11 hold decided=p1,p2`.
  5. A still older plain Hold (message 10). Assert it is skipped (no applied line 10).
  6. The check's Resume (message 70, `resume acme/widgets#11 if-auto chk`). Assert: `p2` still held, owner the person (reason `the captain held`, `owner p2` exits 1).
- Case B, one fact changed (items `q1`, `q2` on `acme/widgets#12`): steps 1 and 2 the same (messages 130, 150; stop after the hold lands on `q2`); step 3 is the person's plain Resume from the Bridge (message 160), which takes effect: assert `q1` and `q2` free and `applied_line 160` is `160 acme/widgets#12 resume decided=q1,q2`. Step 4, the retry of 150: assert `q2` stays free and `applied_line 150` does not name `q2`. Step 5, the older plain Hold (message 110): assert `q2` free (skipped there). Step 6, the check's Resume (message 170): assert `q2` free.
- Case C (items `s1`, `s2` on `acme/widgets#13`): as A with `killbefore` on `s2` (messages 230, 250, release by `answer --release`, retry 250, older 210, check's Resume 270). After the stop assert `owner s2` prints `chk 230` (the takeover never landed). Same end as A: `s2` held, owner the person, `applied_line 250` is `250 acme/widgets#13 hold decided=s1,s2`.
- Case C2 (items `t1`, `t2` on `acme/widgets#14`): as C, but step 3 is the check's automatic Resume note (message 360, `resume acme/widgets#14 if-auto chk`): assert it lifts `t2` and keeps `t1` (the person took `t1` over); then the retry (350), the older Hold (310) and the check's later Resume (370). Same end as A.
- Expected at 6b7e7eda: A, C and C2 fail at step 4 (`p2` free after the retry: the fault); B passes (it is a guard, and the PR says so). At the new head all four pass.
- Order of work, so both results come from one tree: first add only the new test and commit it (the script is still as at 6b7e7eda) and run the case on Stojack: A, C and C2 must fail at step 4 and B pass; then change the script, commit, and run it again: all four pass. Keep both outputs under `/Users/josh/code/jeeves/data/ripplez-1248-retried-hold/item5/` (`at-6b7e7eda.out`, `at-<head>.out`). Expected about one to two minutes for the case; stop past ten.
  Then run the neighbouring cases that touch the plain Hold retry, at the new head: `test_a_retried_plain_note_keeps_each_item_it_decided`, `test_a_plain_hold_asks_each_taken_over_worker_to_stop`, `test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided`, `test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner` (about five minutes together).
- How to run single cases: PR 130's runner `/Users/josh/code/jeeves/data/ripplez-1248-per-item-hold/r1/run-cases.sh` strips the file's own case list and calls only the named cases. The offload job only sees files in the worktree, so pass the runner's body inline in the one command: `bin/fm-offload.sh --kind tests -- /opt/homebrew/bin/bash -c 'echo "$BASH_VERSION"; <runner body>' _ tests/fm-bridge-hold-note.test.sh <case>...`. Never edit the test file's case list for this, never commit a runner. One job at a time, only when the one-minute load is under 24.
Risk: data (a wrong re-hold or a skipped Hold changes who holds work)

### Item 5 as built (session 2)

- Script (b79fb541): in the plain Hold loop, `step_tried <item>` now sets `tried=1` before the held check; a tried item found held keeps the old handling, and a tried item found free skips the not-first-item test and goes on to `try=` and `hold_item --keep-other-holds`, so it is held again with the person's reason. `held_or_fail` is still read in the main shell, so a read error fails the note. Header and `docs/configuration.md` "Bridge hold notes" say the rule and why.
- Tests: three cases in `tests/fm-bridge-hold-note.test.sh`, one home each, sharing the helper `retried_hold_case` (sequence) and `retried_hold_held` (end state):
  `test_a_retried_plain_hold_holds_again_an_item_released_after_its_takeover` (case A),
  `test_a_retried_plain_hold_leaves_an_item_a_later_plain_resume_freed` (case B),
  `test_a_retried_plain_hold_holds_again_an_item_whose_takeover_never_landed` (case C, then C2 in a second home: the release is the check's own automatic Resume).
- Results (Stojack, bash 5.3.20), outputs in the task folder `item5/`:
  - Script at 6b7e7eda, tests at e6c11404: A fails `the retried Hold left p2 free`; B passes (stays as a guard); C fails `the retried Hold left s2 free` (C2 is after C in the same test, so not reached there).
  - At b79fb541: A, B, C (and C2) pass.
  - Neighbours at b79fb541 pass: `test_a_retried_plain_note_keeps_each_item_it_decided`, `test_a_plain_hold_asks_each_taken_over_worker_to_stop`, `test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided`, `test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner`, `test_only_a_deciding_plain_note_hides_a_delayed_plain_hold`, `test_duplicate_hold_after_resume_changes_nothing`.
  - `shellcheck --external-sources` on the script and test file: clean. `bin/fm-doc-audience-check.sh`: clean apart from `PROGRESS.md` being unclassified (the build notes, not a maintained surface).
- Tried and changed: the first test read `state/holds.json` right after the stopped takeover without a refresh (the stopped note never refreshes it), so it saw the check's old reason; the test now refreshes first. One combined test hid B's result behind A's failure, so each case became its own test.
- Records: none added or changed; the retry only adds the item to its own `decided=` list.
- Full runs at 60a424ca (Stojack, bash 5.3.20, outputs in the task folder `full/`): `tests/fm-bridge-hold-note.test.sh` 39 of 39, `tests/fm-bridge-move-note.test.sh` 23 of 23, `tests/fm-captain-hold-lifecycle.test.sh` 44 of 44 (seven skip themselves: no beads backend there). main merges cleanly, so it was not merged in.

## Before the pull request

- Merge main only if the pull request would conflict with it, and then before the full runs.
- On Stojack through `bin/fm-offload.sh --kind tests`, one file at a time, each started only when `ssh stojack-agentz uptime` shows a one-minute load under 24, each job printing `BASH_VERSION` first and running with `/opt/homebrew/bin/bash`, TMPDIR in the job's scratch: `tests/fm-bridge-hold-note.test.sh` (about 16 minutes at 6b7e7eda, so stop past 30), `tests/fm-bridge-move-note.test.sh`, `tests/fm-captain-hold-lifecycle.test.sh` (several minutes; cases needing a beads backend skip themselves there). Each whole, once, at the final head, passing in full. No job may still run between 07:15 and 08:30 UTC on 24 December. A timeout under load or a memory refusal is neither a fault nor a pass: run that file again when quiet.
- Lint only the changed files (shellcheck on `bin/fm-bridge-hold-note.sh` and the test file; `bin/fm-doc-audience-check.sh` for `docs/configuration.md`), also on Stojack.
- Pull request body (written to `/Users/josh/code/jeeves/data/ripplez-1248-retried-hold/pr-body.md` first; start from PR 130's body, `/Users/josh/code/jeeves/data/ripplez-1248-per-item-hold/pr-body.md`):
  - What the thing is, what changed and why, for someone who did not watch; links https://github.com/jjtylr/firstmate/pull/124 and https://github.com/jjtylr/firstmate/pull/130 and says their fix checks failed there (PR 130 on this one case).
  - `Closes jjtylr/ripplez#1248`.
  - PR 130's Accepted record for the direct-backlog crash window (follow-up https://github.com/jjtylr/ripplez/issues/1262), unchanged and no wider; its "Remaining risk after the upgrade" section.
  - Going back a version safely: the sender goes off first, then every waiting `resume ... if-auto` note is drained or set aside.
  - Cases A, B, C (and C2) with both results, at 6b7e7eda and at the head; B passes at both and stays as a guard. The reading of "the check's own route" in one paragraph.
  - Records: none added or changed; the version before reads them as before.
  - The three whole-file results with counts.
- No private project details, names, accounts, machines or people in code, tests, docs, commits or the pull request.

## Sessions

- Session 1 (plan, claude-opus-5-5): checked the spec copy against its signed hash; read the ruling, the failed check and the plain Hold loop; rewrote these notes for this build and planned item 5.
- Session 2 (build item 5, claude-opus-5-5): built and proved item 5 (see "Item 5 as built").

## Last good commit

b79fb541 (item 5; items 1 to 4 from 6b7e7eda). Full runs passed at 60a424ca; the pull request is opened from this branch.
