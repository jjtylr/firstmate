# ripplez #1248 under option A: a release check may hold, nothing automatic lifts

Spec: https://github.com/jjtylr/ripplez/issues/1248 (body sha256 c4fd5df9... checked at start).
Branch `fm/ripplez-1248-check-holds-only`, cut fresh from origin/main at 4a798185.

## Paths that write an item's hold in this change

Found by reading `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh` and `bin/fm-holds-refresh.sh` on main.
Each binds "the rule at every step".

| Step | Path on main | Writes on main | Under option A |
| --- | --- | --- | --- |
| automatic Hold | none (new) | - | `fm-captain-hold.sh check-hold`: one locked read, one `tasks-axi hold` write |
| plain Hold | handler `hold`: `captain_open` read outside the lock, then `fm-captain-hold.sh hold` | stamp body, `hold-on.json`, `tasks-axi hold` | `fm-captain-hold.sh hold --beside-check`: the free/held decision moves inside the lock; free keeps main's writes; a check-only hold gets the captain's mark in one `tasks-axi hold` write; a captain hold is left; a hold of another kind is replaced by the captain's, naming it (ruling, Bridge note 43575) |
| plain Resume | handler `resume`: `captain_open` read, then `answer --release` | resolution body, `tasks-axi unhold` | unchanged (main); `answer` already re-reads under the lock and writes nothing when the item is no longer a captain hold |
| Park | `move_park`: `tagged`, `captain_open` reads outside the lock, then `hold` | as plain Hold | `hold --if-free`: the decision moves inside the lock; a captain hold found is left and the park is made without a hold, as main does; a hold of another kind is replaced by the park's, naming it |
| Unpark | `move_unpark`: `answer --release --if-tagged` | as plain Resume | unchanged, except a release check's record never carries a Park tag (`hold_reason_has` ignores it) |
| the lead's Resume | none (new) | - | `fm-captain-hold.sh check-release`: one locked read, one `tasks-axi unhold` write, only when the item's sole hold is the named occurrence |
| a retry | the inbox redelivers the saved note | same paths | same paths: each is idempotent from the record it reads under the lock |
| new item for a spec | handler `hold` with no item: `tasks-axi add` | adds a free queued item | unchanged; the item is free until the hold step writes it |

The item's hold record is its work-list row's hold (kind, reason, until), which tasks-axi writes whole through a temporary file renamed over the backlog (`atomicWrite` in tasks-axi's `backends/lock.js`).
The body stamp and `hold-on.json` that main's plain Hold writes are display sidecars, written before the hold and harmless alone (main's own comment in `command_hold`); they are not the hold or its owner.

## Plan

### 1. An automatic Hold holds and never takes over

- The check's occurrence lives inside the hold record itself: the stored reason is `fm-hold-v2:<base64 of JSON>`, `{"v":2,"text":...,"holds":[{"by":"check","occurrence":...,"reason":...,"set":...}]}`, written by one `tasks-axi hold --kind captain`.
  Reason: one write of one record, so a kill leaves the old record or the new one, and the owner can never be apart from the hold (R1.3).
  `fm_hold_reason_encode` (every `hold` command) only ever writes `fm-hold-v1:`, so no hold placed through the hold command can carry an occurrence, whatever its reason or stamp (R3.4).
  Kind `captain` so the version before reads it as a captain hold and its plain Resume still lifts it.
- `fm-captain-hold.sh check-hold <task-id> <occurrence> --reason <text>`: under the task lock, read the row; a closed item, or one carrying any hold record (any kind, dated or not), is left exactly as it is and the holder is printed (exit 3); one already holding this occurrence is a duplicate (exit 0); a free item is held (exit 0).
- The handler takes `hold <owner>/<repo>#N auto <id> <reason>` only from a note signed `bridge` with a numeric message id, and only when the whole body is that one line: `<id>` is `[A-Za-z0-9._:-]{1,64}`, `<reason>` is 1-200 printable characters.
  A hold whose first word after the spec is `auto` but does not fit, or that has any line break, is refused (left for firstmate), never read as plain (R2.2).
  Reason: authority comes from the signed message and validated fields only.
- Occurrences are recorded in `state/bridge-hold-applied/occurrences` (`<occurrence> <spec> held|lifted`).
  An automatic Hold whose occurrence is already there changes nothing.
  The lead's Resume writes `lifted` before it lifts, so a delayed copy that arrives later, or a retry, never re-holds (and a Resume that overtook its Hold still wins).
- Hold and resume notes are handled one at a time per home (`state/.bridge-holds.lock`), so a Hold and a Resume never interleave on the occurrence record.
- Each applied note is still recorded in `state/bridge-hold-applied/ids` with main's first two fields (`<message id> <spec>`) for the older reader; the third field is `auto-hold` or `if-only`, then the occurrence and the outcome.
  The plain-note order fence ignores rows of those two verbs, so an automatic note never suppresses a plain one (R1.1 removed).
- `state/holds.json` shows the check's hold with `check: <occurrence>` and `held_by`, rebuilt from the work list, so it survives a restart.

Test: `test_auto_hold_holds_a_free_spec_and_shows_across_a_restart`, `test_auto_hold_leaves_every_other_hold_exactly_as_it_was`, `test_delayed_duplicate_auto_hold_after_the_leads_resume_changes_nothing`, `test_malformed_or_multiline_auto_notes_are_refused` (tests/fm-bridge-hold-note.test.sh).

### 2. The captain's own presses stay as today, and the captain's Hold is the captain's own mark

- Plain Hold goes through `fm-captain-hold.sh hold --beside-check`: inside the task lock, a free item is held exactly as main holds it; an item whose only holds are a release check's gets the captain's mark added to the same record, beside the check's, in one `tasks-axi hold`; a captain hold (decision, Park, the captain's own) is left as it is; a hold of another kind (external, vendor, load, parked, future) is replaced by the captain's in one write, its reason naming the kind and reason it replaced (review of PR 145, ruling in Bridge note 43575).
  Reason: main read `captain_open` outside the lock and then held unconditionally, which could replace a hold placed in between; and main replaced a non-captain hold, which the rule forbids.
- Plain Resume, Park and Unpark keep main's paths; Park's hold uses `hold --if-free` so it too decides inside the lock.
- No `resume ... if-auto` path; a Resume with any word after the spec other than a valid `if-only <id>`, or with more than one line, is refused.

Test: `test_auto_hold_holds_a_free_spec_and_shows_across_a_restart` (second half), `test_plain_presses_behave_as_on_main`, `test_captain_hold_leaves_a_hold_it_did_not_place` (tests/fm-bridge-hold-note.test.sh), the existing Park and Unpark cases (tests/fm-bridge-move-note.test.sh).

### 3. The lead's Resume lifts only the check's own hold

- `resume <owner>/<repo>#N if-only <id>` from a signed note, whole body one line.
- `fm-captain-hold.sh check-release <task-id> <occurrence>`: under the task lock, lift (`tasks-axi unhold`, one write) only when the row's hold record is a release check's whose sole hold is that occurrence; anything else is left held, and the holder is printed (exit 3).
- The handler acknowledges a Resume that lifted nothing as a no-op and records who still holds each item.

Test: `test_leads_resume_lifts_only_the_checks_own_hold`, `test_a_same_reason_hold_through_the_hold_command_is_never_lifted_by_the_leads_resume`, `test_a_kill_at_each_write_leaves_the_old_record_or_the_new`, `test_a_release_during_a_step_is_never_overwritten` (tests/fm-bridge-hold-note.test.sh).

## Done when

- [x] 1. An automatic Hold holds and never takes over
- [x] 2. The captain's own presses stay as today
- [x] 3. The lead's Resume lifts only the check's own hold

## Notes

- Items 1-3 pass together (they share the hold record and the handler): all ten new cases pass at 53d25203 on the test host, bash 5.3.20, and ShellCheck 0.11.0 is clean on the five changed scripts. Last good commit: 53d25203.

- Tests run only on a separate test host (bash 5.3), never on the building machine.
- Commits: plan b66c5728; proof tests 88b3cbff (fail first on main); implementation 6897e031; kill-proof tidy af6c5662.
- Tried and dropped: the first baseline run copied the working tree after `bin/` edits had begun, so it mixed old and new code; it is discarded. A second attempt from a separate untracked copy of main's tree was stopped by the order below after its first case.
- Decision: the release check's hold uses kind `captain`, so the version before reads it as a captain hold its plain Resume lifts.
- Decision: the lead's Resume writes no captain answer and is not held back by the away posture: it can only lift a hold no person placed.
- Decision: automatic notes are recorded in `ids` with main's first two fields, and the plain order fence skips them, so they never suppress a plain note.
- Decision: a plain multi-line Hold is read as on main unless a later line opens with `auto`; any multi-line Resume is refused.
- 24 Dec, 06:53Z: an order for every builder stopped baseline, old-version comparison and whole-file runs. Only the new cases at the branch run, once. Not run, and listed in the pull request: the failing-first baseline on main (only the first case ran cleanly there and failed as expected), the old-version readback run, and the three hold test files whole.
- Review of https://github.com/jjtylr/firstmate/pull/145 at 1f8baa74 found one blocking fault: the captain's Hold or Park on an item with a hold of another kind saved nothing. Fixed per the architect's ruling (Bridge note 43575): it replaces that hold with a captain hold in one write, naming what it replaced (60fc7794). main merged in (e9f1c431, notes kept). The touched cases and lint pass after it.
- Remaining limit: a write made straight through `tasks-axi`, outside every firstmate step, does not take the task's lock.
