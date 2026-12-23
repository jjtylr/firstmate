# ripplez #1248 - keep newer holds on automatic Resume

Spec: https://github.com/jjtylr/ripplez/issues/1248 (read 2026-12-23T08:04:30Z), Done-when items 3 and 4 (the re-plan, ruling 38170).
Branch: `fm/ripplez-1248-per-item-hold`, cut from 392433bb, the head of https://github.com/jjtylr/firstmate/pull/124.
Delivery: one new direct pull request in jjtylr/firstmate whose description says `Closes jjtylr/ripplez#1248`, links PR 124 and says its fix checks failed there.
Nothing is pushed to PR 124 or its branch.

## Done when

- [x] 1. Automatic Hold with a persistent owner
- [x] 2. Conditional automatic Resume
- [x] 3. Decided per item
- [x] 4. One atomic owner write

Items 1 and 2 were built, reviewed and fix-checked on https://github.com/jjtylr/firstmate/pull/124; its build notes and review rounds are in that branch's `PROGRESS.md`.

## What exists at 392433bb

- `bin/fm-bridge-hold-note.sh` handles Bridge notes `hold <spec> [reason]`, `hold <spec> auto <check-id> [reason]`, `resume <spec>` and `resume <spec> if-auto <check-id>`, one at a time per home under `state/.bridge-moves.lock`.
- Applied record: `state/bridge-hold-applied/ids`, one line per applied note, `<mid> <spec> <verb>` plus one extra field.
  An automatic note adds `auto:<id> held=<n> kept=<n>` (Hold) or `auto:<id> lifted=<n> kept=<n>` (Resume).
  A plain note adds `decided=1` when it held or released any item and `decided=0` when it changed nothing.
  The version before (main) writes no extra field and reads only fields 1 and 2.
- The older-note rule is one `awk` pass before anything is applied (`bin/fm-bridge-hold-note.sh`, the block after `stream=`): a note is skipped whole when its id is already recorded; when a later applied note of its own stream for the spec exists, except a plain note recorded `decided=0`; or when it is an automatic Hold and a later applied plain Resume exists.
  A skipped note exits 0 and is not recorded.
- Plain Hold holds the spec's first open item (`--keep-other-holds`: under the item's lock it takes over only a hold an automatic check placed, finished or pending) and takes over every other item an automatic check placed (`owner --placed`).
  Plain Resume releases every captain-held item except one whose automatic owner was placed by a later message than the Resume.
- The owner record `data/<id>/hold-owner.json` is `{set, reason, auto, message[, pending: true]}` (or `{set, reason, park}` for a Park), written and read only by `bin/fm-captain-hold.sh` under the task's control lock.
  `write_hold_owner_record` writes it to `hold-owner.json.tmp.$$` in the same folder and renames it over the old one.
  But `command_hold` first stages the sidecars and then runs `rm -f -- "$DATA/$id/hold-pr-policy.json" "$DATA/$id/hold-owner.json"` for every hold, `--auto` included, and only later writes the pending record.
  On a same-message retry (`own_interrupted_placement` matched, the hold already landed) a kill between that `rm` and the pending write leaves a landed hold with no owner: the Hold's retry then treats it as someone else's hold, and the check's Resume treats it as a no-op.

## Failed check at 392433bb (the reason for this build)

- R1.1 not fixed: a newer plain Resume that releases one item but leaves a later automatic hold on another records `decided=1` for the whole spec, so the delayed plain Hold is skipped whole and the owning check's Resume then lifts the untouched item.
- R1.3 not fixed: a same-message retry deletes the pending owner before rewriting it; a second crash in that gap leaves the landed hold ownerless and unrecoverable by Hold or Resume.

## Plan

### 1. Automatic Hold with a persistent owner

Built on PR 124 (see Done when); nothing new to build in this build.
Approach (as built): `hold <owner>/<repo>#N auto <id> <reason>` from the Bridge note handler runs `fm-captain-hold.sh hold --auto <id> --message <mid>`, which writes `data/<task>/hold-owner.json` (`{set, reason, auto, message[, pending]}`) under the task's control lock, pending before the hold lands and finished after.
A plain Hold takes over even while held (`--keep-other-holds` and `owner --placed`); an automatic Hold refuses to take over a decision, Park, plain, other-check or unrelated hold.
Authority comes only from the Bridge note's validated fields (check id and message id are checked against strict patterns); reason text that looks like a tag grants nothing.
Decision: keep it as built; items 3 and 4 change only which items a delayed plain Hold decides and how the owner record is rewritten on a retry, not who may own a hold.
Check at the final head: these must still pass inside the full suite runs (see "Before the pull request"), and the item 3 and 4 changes must not edit their expectations.
Test: `tests/fm-bridge-hold-note.test.sh` cases `test_auto_hold_records_its_owner_across_a_restart` (holds.json across a restart), `test_auto_hold_never_takes_over_another_hold`, `test_reason_text_never_grants_an_owner`, `test_malformed_auto_hold_is_refused`, `test_auto_hold_only_from_the_bridge`, `test_a_delayed_plain_hold_takes_over_a_pending_automatic_hold`, `test_an_interrupted_automatic_hold_keeps_its_owner`; `tests/fm-bridge-move-note.test.sh` `test_park_takes_over_an_automatic_hold`.
Risk: data

### 2. Conditional automatic Resume

Built on PR 124 (see Done when); nothing new to build in this build.
Approach (as built): `resume <owner>/<repo>#N if-auto <id>` runs `fm-captain-hold.sh answer --release --if-auto <id>` per item, which reads the owner record and releases in one step under that task's control lock: the same automatic owner lifts; a different or missing owner leaves the item held and the note is acknowledged as a no-op.
There is no fallback to an unconditional release; plain Resume, Park and Unpark keep their old behaviour. The applied record line notes `auto:<id> lifted=<n> kept=<n>`.
Decision: keep it as built; item 3 changes only the plain-stream part of the older-note rule and leaves the automatic Resume's rules alone, and item 4 makes the record it reads always present after a killed retry.
Check at the final head: as item 1. Proving the installed version in the six homes is firstmate's step after the merge, out of this build's scope.
Test: `tests/fm-bridge-hold-note.test.sh` cases `test_auto_resume_lifts_only_its_own_hold`, `test_auto_resume_after_takeover_between_read_and_apply`, `test_malformed_conditional_resume_is_refused`, `test_duplicate_and_older_notes_change_nothing`, `test_partial_resume_retry_finishes_without_lifting_a_new_hold`, `test_plain_resume_still_lifts_every_hold`, `test_a_newer_resume_lifts_its_check_stranded_hold`; `tests/fm-captain-hold-lifecycle.test.sh` `test_answer_if_auto_lifts_only_the_named_owner`; `tests/fm-bridge-move-note.test.sh` `test_park_and_unpark_hold_only_their_own_hold` and `test_unpark_lifts_only_its_own_park_occurrence`.
Risk: concurrency

### 3. Decided per item

Approach:
- Record: a plain note's applied line ends `decided=<id>[,<id>...]`, the items it held (its hold returned 0) or released, and `decided=` with an empty list when it changed nothing.
  Decision: comma-separated ids are unambiguous because tasks-axi ids are slugs (letters, digits, `.`, `_`, `-`; it refuses a comma or space), and an empty value cannot be an id.
  Decision: keep the field name `decided=`; the `decided=0|1` form was only ever on PR 124's unmerged branch, never in a home, so it needs no reading rule (a stray `decided=0` would read as the item named `0`).
- Reading rule, replacing the plain-stream part of the `awk` pass (automatic notes keep their rules unchanged):
  - The note's own id already recorded: skip whole, as now.
  - A later applied plain line for the spec with no `decided=` field (the version before): hides every item, so the note is skipped whole, as now.
  - A later applied plain line `decided=<list>`: for a plain Hold, hides exactly the items in the list.
    For a plain Resume, the whole note is skipped when the list is non-empty and nothing is hidden when it is empty (today's spec-level rule, unchanged).
    Decision: the spec changes only the delayed plain Hold; keeping a delayed Resume skipped whole by any later deciding plain note only ever keeps a hold, never lifts one.
  - The `awk` pass prints the hidden ids (or a marker meaning every item); when every open item for the spec is hidden the Hold is skipped whole and not recorded, as now.
- Plain Hold loop: an item in the hidden set is skipped (not held, not taken over, not counted as decided); every other item gets today's treatment (the first item held with `--keep-other-holds`, any other item taken over when an automatic check placed it, finished or pending).
  This is the ruling's "on every other item, it takes over a pending or finished automatic hold".
- Plain Resume loop: `decided=` lists each item it released.
- Docs and headers: `docs/configuration.md` "Bridge hold notes" (the paragraph that now describes `decided=1`/`decided=0`), and the applied-record and order paragraph in the header of `bin/fm-bridge-hold-note.sh`.
- Older-version readability: the version before reads only fields 1 and 2 of an applied line; prove it by extracting `origin/main`'s `bin/` with `git archive` into a temporary directory and running its handler against an applied file this version wrote (duplicate skipped, older skipped, newer applied).
  Record the commands and output in the task's private proof log (`/Users/josh/code/jeeves/data/ripplez-1248-per-item-hold/`) for the PR.
- As built (session 3): the `awk` pass prints `-` (skip whole) or the hidden ids; the plain Hold loop skips a hidden item without holding, taking over or counting it.
  Decision: a plain Hold whose spec has no open item while a later plain note decided some item is skipped rather than creating a fresh item, keeping the old whole-skip in that case.
  Decision: the stop marker (`state/<id>.hold-stop`) is still set on the spec's first item as before, unless that item is hidden.
  Docs: `docs/configuration.md` "Bridge hold notes" and the header of `bin/fm-bridge-hold-note.sh` describe the per-item record and rule.
  Older version: `origin/main` (ceedf8be at the time of the check) extracted with `git archive` read records this version wrote: a duplicate and an older Hold were skipped and a newer Hold applied (`data/ripplez-1248-per-item-hold/old-main/item3-old-reader.out` in the task's private proof folder).
  Check: the new test fails at 392433bb (its first assertion: the Resume records `decided=1`, not `decided=x1`) and passes at the new head, with the seven neighbouring cases that read the record or the older-note rule (about 4.5 minutes for the eight).
- Existing tests to update for the new record: `test_duplicate_hold_after_resume_changes_nothing` (line 107 expects `decided=1`), `test_only_a_deciding_plain_note_hides_a_delayed_plain_hold` (expects `decided=0`/`decided=1`).

Test: new `test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided` in `tests/fm-bridge-hold-note.test.sh`, two items `x1`, `x2` on one spec:
- The finding's exact sequence: the person's plain Hold (message 5) holds `x1`; the person's newer plain Resume (20) frees `x1` and records `decided=x1`; the check's automatic Hold (30) lands on `x1` and `x2`; the delayed plain Hold (10) arrives: skipped on `x1`, takes over `x2`, records `decided=x2`; the check's Resume (40) lifts `x1` and keeps `x2`.
  Expected: `x2` held, its reason shows the person (`the captain held`), `owner x2` exits 1, and `state/holds.json` shows no `auto` for `x2`.
- One fact changed (items `y1`, `y2` on a second spec): before the Resume, `y2` is also held (an automatic Hold by the same check at message 106, after the person's Hold at 105), so the Resume (120) frees both and records `decided=y1,y2`; the check's Hold (130) lands on both; the delayed plain Hold (110) is skipped on both (not recorded); the check's Resume (140) lifts both, so `y2` stays free.
- A record from the version before: an applied line with no extra field (`220 <spec> resume`, written into the file directly) still hides every item, so a delayed plain Hold (210) is skipped whole even on an item a later automatic Hold placed.
This test fails at 392433bb on the first part (the Resume's `decided=1` hides the delayed Hold whole and the check's Resume lifts `x2`) and passes at the new head; the other two parts pin the boundary and pass at both.
Risk: data

### 4. One atomic owner write

Approach:
- In `command_hold`, the `rm -f` after staging the sidecars keeps `hold-owner.json` when the hold is `--auto`: the pending record written just before the hold (`write_hold_owner_record ... pending`) replaces it with one write to `hold-owner.json.tmp.$$` in the same folder renamed over the old one.
  Every other hold still removes the record there, because taking a hold over is meant to end the automatic owner's claim, and removing it writes nothing after.
  Decision: no change for `--park`; the spec's item is the automatic retry, and a Park's retry is detected by its tag before it reaches `command_hold`.
- Check the other writes on the retry path use the same temporary-file-and-rename shape and never delete first: `write_hold_owner` at the end of `command_hold`, `finish_stranded_placement`, and `restore_hold_sidecars` (which copies to `.restore.$$` and renames; with `HOLD_KEEP_OWNER=1` it leaves the record alone).
  A failure before the pending write restores the staged copy by rename, which for an automatic retry is the same record.
- A kill after the temporary file is written and before the rename leaves a stray `hold-owner.json.tmp.<pid>`; nothing reads it, and it is harmless (say so in the header rather than adding cleanup).
- Header of `bin/fm-captain-hold.sh` (the `--auto` paragraph around "records the owner in data/<task-id>/hold-owner.json as `pending`"): the record is replaced by one rename and an automatic placement never removes it first.
  `docs/configuration.md`: update only if it describes how the record is written (check the "Bridge hold notes" and `data/<id>/` layout lines).
- Older-version readability: the record's format does not change, and the version before never reads `hold-owner.json`.

Test: new `test_a_killed_owner_retry_never_leaves_a_hold_without_owner` in `tests/fm-bridge-hold-note.test.sh`.
- Setup for each kill point, in a fresh home: the check's automatic Hold (message 1) is killed right after its hold lands (the stand-in `tasks-axi` used by `test_an_interrupted_automatic_hold_keeps_its_owner`), leaving the hold in place and the record pending.
- Stand-ins in `$home/fakebin` for `tasks-axi`, `mv` and `rm` count steps only inside an `fm-captain-hold.sh` process (found by walking up the parents, as the existing kill stand-in does): every `tasks-axi` call, and every `mv` or `rm` whose arguments name `hold-owner.json`.
  At step K the stand-in kills that `fm-captain-hold.sh` with `kill -9`, either before doing the step or right after it (two variants per step); other calls pass straight through to the real command.
- For K = 1, 2, ... (both variants) until the retry runs to the end without reaching K: redeliver message 1 (the retry), which is killed at step K.
  Then assert: the item is still held; `hold-owner.json` exists, is valid JSON, names `chk` and message `1`, and matches the hold's stamp and reason (`owner <id> --placed` prints `chk 1`), pending or finished.
- Then finish: on odd K redeliver message 1 again and assert `owner <id>` prints `chk 1`, then the check's Resume (message 2) lifts it; on even K the check's newer Resume (message 2) lifts it directly (the stranded-placement path).
  Assert the item is free after the Resume.
- At 392433bb the kill right after the `rm` step leaves the item held with no record and the check's Resume keeps it, so the test fails there and passes at the new head.
- Expected run time: about 15-25 kill points, each a few seconds, so about one to three minutes; stop it if it runs past ten minutes.
- As built (session 4):
  - `command_hold` removes `hold-pr-policy.json` for every hold and `hold-owner.json` only for a hold without `--auto`; the pending write (temporary file and rename) replaces an automatic placement's record. Header of `bin/fm-captain-hold.sh` says each write is one rename and a stray `hold-owner.json.tmp.<pid>` is never read. `docs/configuration.md` does not describe how the record is written, so it is unchanged.
  - Decision: the test kills once before the first step and once right after every step, not both variants at every step, because a kill right after step K leaves what a kill right before step K+1 does; both variants doubled the run to about 8 minutes for no extra state.
  - Tried: the first run at the old code died with the shell that started it, because the stand-in kills the nearest ancestor whose command line names `fm-captain-hold.sh` and the starting command named it; run the case from a script file whose command line does not.
  - Check: fails at 392433bb (`a kill at step 7 (after) of the retry left the hold with no owner`, proof in the task's private `item4/at-392433bb.out`) and passes at the new head with the eight neighbouring owner-record cases (about 8.5 minutes for the nine; the new case alone about 4).
  - Older version: the record's format is unchanged and the version before never reads `hold-owner.json`.
Risk: data

## Before the pull request

- `test_hold_reason_round_trips_awkward_characters` in `tests/fm-captain-hold-lifecycle.test.sh` fails at 392433bb and on current main (ceedf8be) the same way, run alone: `startup tool changed the encoded reason`.
  Cause: in `tool` mode the start-up report's backlog listing comes from tasks-axi's compact list, which (tasks-axi 0.2.6) cuts the long multi-line reason after `Second` with its own truncation notice, and `bin/fm-session-start.sh` (`shorten_held_rows`, from #38) deliberately shows that notice as `...`.
  So the full reason never appears there by design, and the assertion expecting it whole is stale; it touches no code this build changes.
  Fix: in `tool` mode, assert the reason in the start-up row for `sample-reason-call` either equals the quoted reason or is a prefix of it ending in `..."`, and that the prefix keeps the awkward characters intact (through `café\t\\slash\r\n`) and is never decoded twice; keep the full-reason assertion for any mode where the report shows it whole (check `manual` and `fallback` once the first mode passes).
  If the fix cannot be made to pass, isolate the case with its cause stated in the pull request.
- As built (session 5, delivery): the awkward-characters fix is in (commit 3f00cda6): in `tool` mode the row must hold the whole quoted reason or a prefix of it ending `..."` that keeps every character through `café\t\\slash\r\n`; `manual` and `fallback` still need it whole. The case alone passes (about 40 seconds).
- Run `tests/fm-bridge-hold-note.test.sh`, `tests/fm-bridge-move-note.test.sh` and `tests/fm-captain-hold-lifecycle.test.sh` whole, once each, at the final head, one at a time; each must pass in full (the lifecycle file has about 45 cases and takes several minutes).
- `bin/fm-lint.sh` (or shellcheck on the changed files), and `bin/fm-doc-audience-check.sh` when docs change.
- Pull request body:
  - What the thing is and what changed, for someone who did not watch; links https://github.com/jjtylr/firstmate/pull/124 and says its fix checks failed there on the two causes this build settles.
  - `Closes jjtylr/ripplez#1248`.
  - PR 124's "Accepted" record for the direct-backlog crash window (follow-up https://github.com/jjtylr/ripplez/issues/1262), copied unchanged and no wider.
  - Going back a version safely: turn the Bridge sender off first, then drain or set aside every waiting `resume ... if-auto` note, because the version before reads it as a plain Resume.
  - Remaining risk and how long it matters: an old-format plain Resume counts as deciding every item, so a delayed plain Hold arriving after the upgrade is skipped on items that Resume never touched, until every home has written one new-format record.
  - The awkward-characters test's cause and fix.
  - Older-version proofs for the applied record (item 3) and the unchanged owner record (item 4).
- No private project details, account names or people in code, tests, docs, commits or the pull request; neutral fixture names.

## Review round 1

Findings from https://github.com/jjtylr/firstmate/pull/130 review round 1, fixed in order.

- [x] R1.1. critical: bin/fm-captain-hold.sh:2293-2304 - the locked comparison checks the message order only for a pending owner, not a finished one. A newer automatic Hold can finish on item A, fail on B, and leave no whole-note entry (bin/fm-bridge-hold-note.sh:481-490); a delayed older Resume from the same check then passes the whole-note filter and releases A's newer hold. Compare the owner's message with the Resume's message under the lock on the finished path too, with a test for a newer Hold that is not yet in the ledger.
- [x] R1.2. critical: bin/fm-bridge-hold-note.sh:114-147 - parsing drops every line after the first before a Resume is validated. When the condition follows a line break after the spec, the parser sees an empty tail and takes the plain-release path (line 575) instead of refusing a malformed conditional note. Require the entire Resume body to match the command grammar, and test a multiline malformed condition.
- [x] R1.3. critical: bin/fm-bridge-hold-note.sh:498-526,559-587 - per-item decisions live only in shell variables until the whole note is recorded. If a newer plain Resume releases A and then B fails, the retry skips the already-free A and records only B, so an older delayed plain Hold can re-hold A against the person's later decision. Plain Hold loses A the same way after a partial takeover. Persist each item's actual result for the note across retries. A retry must not apply the same plain release to a replacement decision or Park on an item it already released.
- [x] R1.4. bin/fm-captain-hold.sh:1998-2046 - a plain Hold, decision or Park takeover deletes the previous owner before its own hold lands. If the writer is killed in between, the original automatic hold stays in the backlog with no matching owner, and its check can no longer finish or lift it. This is not covered by the Accepted case (direct backlog edits).
- [x] R1.5. bin/fm-captain-hold.sh:1545-1555 - the legacy Unpark path accepts an exact old Park sentence as authority when no sidecar exists, so a pre-upgrade human hold with that exact text can be released. Keep old Parks working without inferring authority from prose alone. If that is not possible, say so in the report: it then needs the architect's ruling, not a claim that it is accepted.
- [x] R1.6. bin/fm-bridge-hold-note.sh:513-525 - plain Hold marks only the first item to stop, even after taking over a later one. If the later item's automatic Hold was killed after its backlog hold and before .hold-stop, its worker is never asked to stop; the same happens when the first item is hidden. Set the marker for each successful takeover.
- [x] R1.7. tests/fm-bridge-hold-note.test.sh:928-941 - three facts of Done when 3 are not asserted: that the second item really is held again after message 130; that a record without the item field covers more than one item (the legacy case has one item); and that a plain Hold's applied record names both items in the two-item takeover. Assert each directly.
- [x] R1.8. The three required files have not passed whole at one head: tests/fm-bridge-hold-note.test.sh timed out at 8 minutes (26 of 31 cases passed, none failed), tests/fm-bridge-move-note.test.sh passed 23 of 23, and tests/fm-captain-hold-lifecycle.test.sh stopped after 19 passes because the reviewer's TMPDIR was inside the checkout (a set-up error, not a product fault). On the final head run the three whole, one at a time, on Stojack only, once its load is under 24, with TMPDIR outside the checkout and enough time for each file. Report the counts.
- [x] R1.9. The pull request says one new-format record in each home ends the old-format suppression. That is too broad: a later old-format row for the same spec still counts for any delayed Hold older than that row. Correct the pull request's text.
- [x] R1.10. Quick check, item 3: The named test proves takeover of a finished automatic hold, not a pending one.
- [x] R1.11. Quick check, item 3: It checks a Resume record that lists two released items, but no plain Hold record that lists two items it held.
- [x] R1.12. Quick check, item 3: The legacy record is tested against only one item, so it does not prove that a fieldless record counts as deciding every item on a multi-item spec.
- [x] R1.13. Quick check, item 3: In the comparison case, the test does not verify that the later automatic Hold actually re-held item two before the delayed plain Hold arrived. The final free-state assertion could pass even if that automatic Hold did nothing.

Round 1 notes (session 6, claude-opus-5-5):

- R1.1 to R1.7 touch the same two scripts and were fixed together, in one commit; R1.10 to R1.13 are the item 3 test's gaps and close with R1.7.
- R1.1: under the item's lock, `answer --if-auto <id> --auto-message <m>` exits 3 when the owner record (finished or pending) names the same check with a later message than m (`message_after` compares the ids as decimal strings, so 20 digits never overflow). Also, an automatic note writes a started step before it does anything, so an older note of the same check arriving meanwhile is skipped whole.
- R1.2: a Resume whose body has anything after its first line is refused and left for firstmate.
- R1.3: a note's steps are kept in `state/bridge-hold-applied/partial` (`<mid> <spec> <verb> <step>`) until its id is recorded, then its lines are removed with one rename. Plain notes write `try=<item> <identity>` before changing an item and `decided=<item>` after. A retry counts every `decided` item. For a Resume's `try` with no `decided`: free means released; the same identity (stamp and record count), or the same stamp with one more record (a release that stopped after writing its record), means apply again; anything else is a hold placed since, left alone and counted as decided. For a Hold's `try`: a hold that no automatic check owns counts as decided. A delayed older note reads other notes' `decided` and started steps like applied records.
  Decision: the identity is `fm-captain-hold.sh open --identity` (stamp and record count), not a new command. Its one blind spot: a release and a fresh hold in the same second, after a stop in that exact gap, reads as a stopped release and is applied again.
  Decision: a Hold that stopped after trying its first item, which was already held by the person, counts that item as decided on the retry. That only hides older plain Holds, which would hold nothing on a person's hold anyway.
- R1.4: no hold removes the owner record before its own hold lands. A decision or plain hold removes it right after. A Park writes its record before the hold only when no automatic check owns the hold, and otherwise after. A Park retry that finds its own tagged hold open with no matching record writes the record and exits 0, and `move_park` now calls it even when the tag is present. A failed takeover drops the old record only when its own hold landed, or when the result is unknown and the record's reason equals the new reason.
  Remaining edge: a hold whose reason is word for word the automatic record's reason, stopped between landing and the removal, is still owned by the check. Both states are whole (old owner or new hold), and no ownerless hold results.
- R1.5: the legacy Unpark path also needs `state/moves.json` to record that Park made on the item, not yet unparked, with the hold's stamp between the Park's `received_at` and `applied_at`. The sentence alone grants nothing. Old Parks keep working, because the version before also stamped the hold inside that window. A later hold copying the sentence has a later stamp. The one case still matched is a person re-holding an item that Park still holds with the identical sentence, which leaves the hold state unchanged.
- R1.6: a plain Hold marks the stop on every item it holds or takes over, and on a retry on each decided item still held. The first item is still marked as before unless hidden.
- Tests (fail at f5ea79a8, pass at the fix; output in the task's private `r1/`): `test_an_older_resume_never_lifts_a_newer_hold_of_its_check`, `test_a_retried_plain_note_keeps_each_item_it_decided`, `test_a_takeover_stopped_before_its_hold_lands_keeps_the_owner`, `test_a_plain_hold_asks_each_taken_over_worker_to_stop`, the multiline lines in `test_malformed_conditional_resume_is_refused`, and the later-copy case in `test_unpark_lifts_only_its_own_park_occurrence` (move-note).
  `test_a_delayed_plain_hold_is_hidden_only_on_items_a_later_plain_note_decided` now asserts the check re-held both items after message 130, a fieldless record on a two-item spec, a plain Hold record naming two items, and the finding's sequence with a pending automatic hold. These are coverage gaps, so the case also passes at f5ea79a8.
- R1.8: on Stojack (`bin/fm-offload.sh`, TMPDIR in the job's scratch outside the copy), one file at a time, each started once the one-minute load was under 24. A first run at 339da5ee caught a real fault: the plain Resume read the hold identity inside a command substitution, so a backlog read error exited only that subshell and the item read as free (`test_a_read_error_is_never_taken_as_free`). Fixed at 6e9b0b45 by checking `held_or_fail` in the main shell first. At 6e9b0b45: fm-bridge-hold-note 35 of 35, fm-bridge-move-note 23 of 23, fm-captain-hold-lifecycle 44 of 44 (7 of them skipped because Stojack's tasks-axi has no beads backend), all exit 0. Output is in the task's private `r1/suites/`.
- R1.9: the pull request's remaining-risk text now says that each record from the version before keeps counting, for its spec, against every delayed plain Hold older than it, and that this ends once no note from before the upgrade is still waiting.

## Review round 1 fix check

- [x] F1.3. bin/fm-bridge-hold-note.sh:498-526,559-587 - per-item decisions live only in shell variables until the whole note is recorded. If a newer plain Resume releases A and then B fails, the retry skips the already-free A and records only B, so an older delayed plain Hold can re-hold A against the person's later decision. Plain Hold loses A the same way after a partial takeover. Persist each item's actual result for the note across retries. A retry must not apply the same plain release to a replacement decision or Park on an item it already released. (not fixed: If Resume stops after releasing an item but before recording it as decided, a replacement hold placed in the same second can look like an unfinished release and be lifted on retry.)

Fix check notes (session 7, claude-opus-5-5):

- F1.3: just before a plain Resume releases an item it writes a release mark, `data/<item>/bridge-release` (`<mid> <hold identity>`, one temporary file renamed into place), and `fm-captain-hold.sh hold` removes that mark before any hold lands on an item with no open captain hold.
  On a retry, a hold with the stamp the Resume found and one answer record more is taken as its own stopped release only while its mark is still there; otherwise it is a hold placed after the release, even in the same second, and is left held and the item counted as decided.
  The Resume removes its own mark (never another note's) once the item is decided.
  Decision: a mark rather than waiting for the clock to pass the found stamp's second, because a clock-based guard cannot be tested without faking the clock and still trusts the clock; the mark is plain state the next hold always clears.
  Decision: a hold placed on top of a hold that is still open keeps the mark, as before the fix that case is a hold the stopped Resume never freed.
  Older version: the version before neither writes nor reads the mark, and its hold leaves a stray mark in place; a stray mark matters only to a retry of that same unrecorded Resume, and makes it treat a same-second hold as its own release, which is the old behaviour.
  Test: `test_a_stopped_resume_never_lifts_a_hold_placed_in_the_same_second` (all holds pinned to one second): a Resume stopped after its release, then a decision in that same second, and the retry leaves the decision held; a Resume stopped after writing its record but before the hold lifts, and the retry finishes it. Fails at 718948ec (`the retry released the hold placed in the same second`) and passes at the fix, with six neighbouring Resume-retry cases.
- Full runs at cebde827 (the fix commit; later commits change only `PROGRESS.md`), on Stojack, one file after another, temporary files in the job's scratch: fm-bridge-hold-note 36 of 36 (16 minutes), fm-bridge-move-note 23 of 23, fm-captain-hold-lifecycle 44 of 44 (7 skip themselves: no beads backend there), all exit 0. Output in the task's private `fixcheck-suites/`.

## Sessions

- Session 1 (plan): read the spec, the failed check, PR 124's notes and the code; wrote this plan. Confirmed the awkward-characters failure on current main and its cause.
- Session 2 (plan): completed the plan entries for items 1 and 2 with their approach and Test lines.
- Session 3 (build, claude-opus-5-5): item 3 built and passing.
- Session 4 (build, claude-opus-5-5): item 4 built and passing.
- Session 6 (review round 1, claude-opus-5-5): fixed R1.1 to R1.7 and R1.10 to R1.13; ran the three files whole on Stojack (R1.8) and corrected the pull request text (R1.9).
- Session 7 (review round 1 fix check, claude-opus-5-5): fixed F1.3 (a release mark tells a stopped Resume's own release from a hold placed in the same second).
- Session 5 (delivery, claude-opus-5-5): merged origin/main (ceedf8be; only `PROGRESS.md` conflicted, kept this build's notes); fixed the awkward-characters test; wrote the pull request text to the task's private `pr-body.md`. Then, as firstmate steered (no full suites on the shared machine), ran once at this head: the item 3 and item 4 tests with the two record cases (hold-note), the seven Park/Unpark cases (move-note), and lint on the changed shell files, all passing; outputs in the task's private `final/`. The three files are not run whole here; the fresh check runs them.

## Last good commit

cebde827 (review round 1 fix check fixed; the three files pass whole there).
