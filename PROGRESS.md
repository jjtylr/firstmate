# ripplez #1249 - link each review and prove each fix (second build)

Spec: https://github.com/jjtylr/ripplez/issues/1249 (read 2026-12-23T08:04:07Z).
Re-plan this build follows: https://github.com/jjtylr/ripplez/issues/1249#issuecomment-7984086318 (one item per cause of the last failed fix check).
Branch: `fm/ripplez-1249-review-proof-2`, cut from b3ab34b91438a6825cb0f95aa9017163c525f507, the head of https://github.com/jjtylr/firstmate/pull/125, with origin/main (ceedf8be) merged in during planning.
Delivery: one new direct pull request in jjtylr/firstmate that says `Closes jjtylr/ripplez#1249`; https://github.com/jjtylr/firstmate/pull/125 and its branch stay open and untouched.
Build shape: session by session; models: plan and build claude-opus-5-5 at medium effort.
Proof and scratch output go to `/Users/josh/code/jeeves/data/ripplez-1249-review-proof-2/`, never into the worktree.

## Done when

The spec's items 1 to 3 were built on https://github.com/jjtylr/firstmate/pull/125, whose notes (its review rounds, its fix checks and their answers) stay on that pull request's branch.
Items 4 to 7 are the re-plan's four items, numbered 4 to 7 so they never read as the spec's own numbers.
The spec's item 3 is complete when items 4 to 7 are.

- [x] 1. Link each review and fix check (built before, on https://github.com/jjtylr/firstmate/pull/125)
- [x] 2. One list, one check per head, proven escalation (built before, on https://github.com/jjtylr/firstmate/pull/125)
- [x] 4. Read once (the re-plan's 1: causes F1.2 and F1.3)
- [x] 5. An approval tied to its finding (the re-plan's 2: cause F1.1)
- [x] 6. No PR address, no handover (the re-plan's 3: cause F1.4)
- [x] 7. A clean merge judged by its tree (the re-plan's 4: cause F1.5)

## Why this build exists

The last fix check of https://github.com/jjtylr/firstmate/pull/125 failed at b3ab34b9 on five findings, which the spec's architect grouped into four causes:

- R1.1: an approval is matched to the old escalation and finding id, not to the finding's current text, so a rewritten finding keeps the old approval.
- R1.2: a restarted fix check verifies the saved answer's checksum, then opens the file again to parse it and hashes it again for the verdict, so replacing only the answer between those reads can record a pass.
- R1.3: the merge check verifies the ruling's checksum, then reads the live ruling again for the verdict, so a ruling withdrawn between those reads can turn a partial pass into a whole Fixed.
- R1.4: a handover lifts the rollback hold when the build has no recorded pull request address, because without it the reviewed-head check is skipped and a clean round leaves no fix check required.
- R1.5: an empty `git diff-tree --cc` is taken to prove a merge made no edits of its own, but it leaves out files whose result matches either parent, so a base merge that throws away a reviewed change still counts as clean.

The failed checks were at 407594710676685de665d7fdd17be4f43e046f9e, 1076be2577b442d476c17dbdb44b28cacaba70d9 and b3ab34b91438a6825cb0f95aa9017163c525f507; they stay on record as failed.
The architect's acceptance of F1.2 carries over to the new pull request with exactly the same scope (see "Delivery").

## Plan

### Shared decisions

- Each item's test fails first at b3ab34b9 and passes at this branch's head, and the pull request shows both results.
  To run a test at b3ab34b9 without a second worktree (worktree administration is forbidden), extract that commit with `git -C <worktree> archive b3ab34b9 | tar -x -C <temporary folder>` and run the new test function from there; keep the output under the task's data folder.
  The test is written so its failure at b3ab34b9 shows the finding itself (the wrong outcome), not merely that a new hook or field is missing.
- Each item gets its own test plus the existing tests covering what it changed, each run once, by name; no whole test files and no whole-repo lint.
  `tests/fm-pr-merge.test.sh` calls every test at its end, so run one by name with the trailing call lines stripped, for example `bash -c "$(sed '/^test_[a-z0-9_]*$/d' tests/fm-pr-merge.test.sh)"$'\n'"test_name"` from the worktree root (in a `( cd <abs> && ... )` subshell).
- Records stay readable by the version before.
  The version before is origin/main, which never had https://github.com/jjtylr/firstmate/pull/125's review-proof code, so a record it reads must keep its old keys and meanings; each item says which record it changes and how that is proved.
- Lint only the changed files (ShellCheck on changed `bin/` files, at the versions `bin/fm-lint.sh` pins); run `bin/fm-doc-audience-check.sh` after a doc change.
- `docs/configuration.md` "Review rounds" and the headers of `bin/fm-review-proof-lib.sh` ("THE VERDICT", "RULING AUTHORITY", the restart notes) and `bin/fm-fix-check-lib.sh` are the owners to update when behavior changes; patch their wording, do not add a second copy.
- Leave `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh` alone (ripplez #1248), and keep any edit to `bin/fm-capacity.sh` and `bin/fm-spawn.sh` small (ripplez #1289); none of the four items is expected to touch them.
- Out of scope: everything under the spec's "Left out"; locks and writer identity (https://github.com/jjtylr/ripplez/issues/1276); the live proof after the merge, which firstmate does.
- Fixtures use neutral names (`example/repo`, `task-x1`, `architect-widgets`) as the existing tests do; nothing private goes into code, tests, docs, commits or the pull request.
- If an item cannot be built as the re-plan words it, stop with `needs-decision [on=architect]` and options; do not widen or narrow it.

### 1. Link each review and fix check

Built on https://github.com/jjtylr/firstmate/pull/125 (its sessions 2 and 4), and already in this branch from b3ab34b9; this build builds nothing new for it.
What it does: before a review or fix check is dispatched, `bin/fm-spawn.sh` (from its `review-of` fact) and `fm_fix_check_run` resolve and append one link line in `data/review-links.jsonl` naming the builder task, spec, pull request, full head, round and reviewer; each attempt writes one `review.started` and, at its handover or verdict, one `review.findings`, through relaunches, retried spawns and restarts, with or without a `Spec:` line in the launch brief.
A missing, ambiguous or not-independent link holds only the builds it names (`proof_hold` in the fix-check record, which the version before reads as `required=1`, `state=error`), wakes firstmate and tells the spec's architect once; recovery takes only a unique proven match whose reviewed head is the build's; the merge check (`fm_review_proof_links` in `bin/fm-pr-merge.sh`) refuses while any line for that build or pull request is unproven or a proven review has no findings handed over.
Decision: keep it as built; items 4 to 7 touch it only where item 6 adds a `handover` subject to `fm_review_link_report` and keeps a hold, so its tests are run once again at this build's head to show nothing it covers broke.
Test: `tests/fm-fleet-ledger.test.sh` `test_review_is_linked_to_its_build_before_it_starts` and `test_review_that_cannot_be_linked_holds_only_its_builds`; `tests/fm-pr-merge.test.sh` `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_fix_check_is_linked_and_recorded` and `test_fix_check_once_per_head`; each run once by name at this build's head, before the pull request, and all passing (they passed at b3ab34b9 on https://github.com/jjtylr/firstmate/pull/125).
Version before: proved on https://github.com/jjtylr/firstmate/pull/125 (the base's `bin/` run against these records in a temporary root); unchanged here.
Risk: concurrency (several spawns and handovers append to one file at once; the lock and the attempt key keep one line each).

### 2. One list, one check per head, proven escalation

Built on https://github.com/jjtylr/firstmate/pull/125 (its session 3), and already in this branch from b3ab34b9; this build builds nothing new for it.
What it does: a handover gives the same builder one consolidated list per round (`review-<n>.md`; several reviews of a round are joined into one handover, a second handover of a round is refused); a round-two finding labelled critical in any order, including a partial one, is written `critical: partial:` and stays critical; the fix check judges the corrections and the paths the findings name once per head (a restart takes up the same attempt and reuses a whole answer), adding a `new scope:` finding when files outside those paths changed and keeping a level's round two; the second failed check stops automatic retries and sends exactly one escalation to the spec's architect with the outstanding list and full head, recording `escalation=`, `escalation_sent=` or `escalation_failed=` and keeping the text in `data/<id>/fix-check/escalation-<round>-<n>.md`; stricter stops, independent reviewers, levels and gates are kept.
Decision: keep it as built; item 4 changes how the fix check reads its answer and ruling and item 5 what `fix-ruling` records, so its tests are run once again at this build's head to show nothing it covers broke.
Test: `tests/fm-pr-merge.test.sh` `test_partial_critical_is_checked`, `test_fix_check_once_per_head`, `test_new_scope_widens_the_check`, `test_a_required_review_widens_the_check`, `test_new_paths_keep_stops_levels_and_gates`, `test_two_failures_escalate_once` and `test_one_list_per_round`; `tests/fm-session-runner.test.sh` `test_review_rounds` and `test_round_two_fix_check`; each run once by name at this build's head, before the pull request, and all passing (they passed at b3ab34b9 on https://github.com/jjtylr/firstmate/pull/125).
Version before: proved on https://github.com/jjtylr/firstmate/pull/125; unchanged here.
Risk: concurrency (a detached check, a runner pass and firstmate's own command can meet one record; everything stays under the session-runner lock and the attempt claim).

### 4. Read once

What the re-plan asks: the restart path and the merge check each read the answer and the ruling into memory once; the checksum is computed over those bytes, and those same bytes are parsed and used; after the first open no path opens either file again.
A test hook right after the single read replaces the answer, and separately withdraws the ruling; the result follows the verified bytes, and a partial pass never becomes a whole Fixed.
No locks and no writer identity.

Where the files are opened more than once today:
- Merge check, `fm_review_proof_verdict` in `bin/fm-review-proof-lib.sh`: the answer `data/<id>/fix-check/<n>.answer.md` is hashed in `_fm_rp_pass_why` (`_fm_rp_sha256 "$file"`) and then read again by the awk `getline` through `FM_RP_ANSWER`; `_fm_rp_pass_why` runs a second time at `pass_head` for the `UNPROVEN-PASS` line and hashes it again.
  The ruling `data/<id>/fix-ruling` is read by `_fm_rp_ruling_sum` (twice by `sed`, once hashed) inside `_fm_rp_pass_why`, then `rtext=$(cat "$rfile")`, then hashed again against `ruling_sum`, then read again by `sed` for `FM_RP_ALL`.
  The R1.3 path: a finding named in part by a ruling that does not verify (so nothing in it is accepted) stays Blocked only through `FM_RP_ALL`; with the ruling gone by that last `sed` (or by the `[ -f "$rfile" ]` test), the finding is no longer named and its partial pass shows as a whole Fixed.
- Restart path, `_fm_fix_check_run` in `bin/fm-fix-check-lib.sh`: an adopted answer is hashed (`_fm_rp_sha256 "$dir/$n.answer.md"`), then parsed from the file by `_fm_fc_answer`, then hashed again by `_fm_fc_findings` for the recorded `sum`; a fresh answer is likewise parsed and hashed from the file after it is saved.
  The "already passed" short-circuit at the top (`fm_review_proof_pass_at`) reads the live answer and ruling through `_fm_rp_pass_why`, before the run's snapshot; the snapshot (`_fm_fc_snapshot`) copies `review-<round>.md` and `fix-ruling` into a private folder, and `_fm_rp_ruling_sum` and `_fm_fc_ruling` read the copy.

Approach:
- One reader in `bin/fm-review-proof-lib.sh`, for example `fm_review_proof_read_once <file>`, reads a file into a shell variable once (`$(cat file; printf x)` with the `x` stripped, so trailing newlines survive) and reports whether it existed; a file with a NUL byte or that cannot be read counts as unreadable, which blocks (the bytes kept would not be the bytes on disk).
  A second helper hashes bytes from memory (`printf '%s' "$bytes" | shasum -a 256`, else `sha256sum`), so a sum is never taken by opening the file again.
- Merge check: `fm_review_proof_verdict` finds the round's latest verdict attempt once, reads its answer and the ruling once at its start, then runs the test hook, then hands those bytes to everything after: `_fm_rp_pass_why` (both calls), `_fm_rp_ruling_sum`, the `ruling_sum` comparison, `fm_review_proof_ruling_authority`, the accepted entries, `FM_RP_ALL`, and the `FIXED` lines (passed to awk through the environment instead of `getline` from the file).
  `_fm_rp_pass_why`, `_fm_rp_ruling_sum` and `fm_review_proof_pass_at` take the bytes as arguments instead of paths; a caller with no bytes in hand reads once itself and passes them on.
- Restart path: `_fm_fix_check_run` reads the ruling once into memory before the "already passed" short-circuit, and that short-circuit, the scope sum, `_fm_fc_ruling` and the excused list all use those bytes; the snapshot then copies only `review-<round>.md` (the findings are not part of this item and keep their single private copy).
  The answer is held in memory: an adopted answer is read once, its sum compared from those bytes, parsed from them (`_fm_fc_answer` reads the answer from a process substitution of the bytes, not from the file) and the same sum recorded; a fresh answer is the checker's output already in memory, hashed, recorded, saved, and parsed from memory.
  `_fm_fc_findings` takes the answer's sum as an argument instead of hashing the saved file.
- Test hook, read only under `FM_TEST_SEAM=1` as the existing seams are: one variable (for example `FM_RP_SEAM_AFTER_READ`, a command run once) right after the single read in each path; the existing `FM_FC_SEAM_AFTER_READ` stays where it is.

Decision: the bytes are kept in shell variables, not in a private temporary copy, because the re-plan says "into memory" and a copy is one more file a same-login process could rewrite.
Decision: swapping both the answer and its recorded checksums stays the accepted risk (F1.2's acceptance); the item does not try to stop it.

Test: new `test_answer_and_ruling_are_read_once` in `tests/fm-pr-merge.test.sh`, through the actual `bin/fm-pr-merge.sh` and `bin/fm-session-runner.sh fix-check`, in four cases:
- `restart-answer`: a fix check cut off after its answer was recorded (as `test_fix_check_once_per_head`'s `answered` case builds it), whose answer fails a finding; it is restarted, and right after the single read the answer is replaced by a well-formed pass; the restarted check records the fail it verified (the finding stays open and the merge is refused), not a pass.
- `merge-answer`: a proven pass whose answer is replaced, right after the merge check's single read, by one that differs (for example it drops a FIXED line); the verdict follows the verified bytes and the merge goes ahead with every finding Fixed, the record not demoted.
- `merge-ruling`: a ruling that names a finding in part but does not verify (for example the stand-in Bridge cannot be read), with a pass covering the rest; right after the single read the ruling file is deleted; the finding stays Blocked ("fixed but for the part ..."), never a whole Fixed, and the merge is refused.
- `merge-ruling-ok`, the pair: the same with a verifying ruling withdrawn after the read; the finding shows "Fixed, Accepted in part" from the bytes read, never a whole Fixed.
To make the base fail on the finding and not only on the missing hook, the test performs the same swap at the moment b3ab34b9 re-opens the file: a `shasum` stand-in first on the test's `PATH` that, after hashing the named answer or ruling file, swaps or deletes it once (at b3ab34b9 the hash is taken from the file, so the swap lands between its hash and its later reads; at the new head the hash is taken from memory and the stand-in sees no file, so the hook does the swap).
The test asserts that the swap happened in each case, so it cannot pass by doing nothing.
Existing tests to run once after: `test_fix_check_once_per_head`, `test_fix_check_hashes_what_it_judged`, `test_merge_shows_fixed_accepted_or_blocked`, `test_handover_lifts_a_hold_only_on_a_clear_verdict`, `test_fix_check_gates_the_merge` in `tests/fm-pr-merge.test.sh`, and `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round` in `tests/fm-session-runner.test.sh`.
Version before: no record format changes (the same `answered` and findings lines, the same fix-check record keys); say so in the notes, naming the records checked.
Risk: data (a wrong sum or a missed read path could block a good merge, or let a swapped answer count).

Built (session 3):
- `bin/fm-review-proof-lib.sh`: `fm_review_proof_read` reads a file once into `FM_RP_BYTES` (`$(cat; printf x)`, so trailing newlines survive) and `_fm_rp_sha256_bytes` hashes from memory; `_fm_rp_pass_why` takes the answer and ruling bytes, `_fm_rp_ruling_sum` takes the ruling bytes, `fm_review_proof_pass_at` takes the ruling bytes and reads the answer once itself (`_fm_rp_answer_read`); `fm_review_proof_verdict` reads the round's latest verdict attempt's answer and the ruling once at its start, runs the seam, and hands those bytes to both `_fm_rp_pass_why` calls, the `ruling_sum` comparison, the authority check, the accepted and named entries and the FIXED lines (awk now splits the bytes from the environment instead of `getline` from the file).
- `bin/fm-fix-check-lib.sh`: the ruling is read once into memory before the "already passed" short-circuit, which, the scope sum and `_fm_fc_ruling` (now taking bytes) all use; the snapshot copies only `review-<round>.md`; a saved answer is read once, its sum compared from those bytes, parsed from them (`_fm_fc_answer` reads a process substitution) and the same sum recorded (`_fm_fc_findings` takes it as its 14th argument); a fresh answer is hashed, recorded, saved and parsed from the same in-memory bytes.
- Test seam `FM_RP_SEAM_AFTER_READ` (only under `FM_TEST_SEAM=1`, as the others): right after the merge check's read and right after the restart path reads a saved answer.
- Decision: an empty file reads as no file, because no recorded answer or ruling is empty (an empty ruling never matched the round anyway), so no presence flag is carried; a NUL byte cannot be held in a shell variable, so a file with one never matches its recorded sum and blocks.
- Docs: the "THE VERDICT" header in `bin/fm-review-proof-lib.sh`, `fm_fix_check_run`'s header and `docs/configuration.md` "Review rounds" say the answer and ruling are read once.
- Version before: no record changes; the answer file's bytes (`<answer>` plus one newline), the `answered` and `findings` link lines (`sum`, `prompt_sum`, `findings_sum`, `ruling_sum`, `checked`, `reviews`), the fix-check record keys and `data/<id>/fix-ruling` are written exactly as before, so origin/main reads them unchanged.
- Results (output kept under the task's data folder, `item4/`): the new test passes at the head; at b3ab34b9, run one variant at a time (`FM_READ_ONCE_CASE`), each fails on the finding: `restart-answer` records the swapped pass (to_fix 0), `merge-answer` blocks R2.2 ("the passing answer does not hold it FIXED"), `merge-ruling` merges with R2.1 whole Fixed (exit 0, expected 1), `merge-ruling-ok` shows R2.1 "Fixed" instead of "Fixed, Accepted in part".
  The existing tests named above passed once each at the head; ShellCheck is clean on the two changed `bin/` files and adds nothing new in the test file.
- Tried and fixed: `assert_grep` and `assert_no_grep` in `tests/lib.sh` are fixed-string, so anchored patterns were vacuous or wrong; the test uses `assert_no_regex` for anchored absences (`'^demoted=.'`, because a cleared record keeps an empty `demoted=` line).

### 5. An approval tied to its finding

What the re-plan asks: an approval records the sha256 of the finding text it approved, and the head; the merge check works that sha out again over the finding text as it is now; if they differ, the approval is void and the finding is Blocked.

Where today: `fix-ruling` (`fm_fix_check_rule` in `bin/fm-fix-check-lib.sh`) stores `entry=` lines, tab-separated id, `deferred|settled`, reference, part, reason, risk, owner, follow-up, and `reply=`/`reply_sum=`; the authority check (`fm_review_proof_ruling_authority`) matches the entry's finding id to the escalation's outstanding list and the architect's `ACCEPT` line, but never the finding's text.

Approach:
- The finding text is the text after `critical: ` on the round's `- [ ] R<round>.<k>. critical: <text>` line in `data/<id>/review-<round>.md`, the same row `fm_fix_check_findings`, `_fm_rp_findings_sum` and the verdict read; its sum is the sha256 of exactly that text (no trailing newline), one helper used by both the recording and the merge check.
- At recording, `fix-ruling` computes that sum for each entry from the round's findings as they stand, and checks that the escalation's outstanding line for that finding (`- [ ] F<round>.<k>. <text> (not fixed: ...)` in `data/<id>/fix-check/escalation-<round>-<n>.md`) carries that same text, so the text approved is the text the architect was shown; a finding whose text differs is refused, storing nothing.
  The head recorded is the escalation's full head (its `Outstanding at head <sha> of ...` line), the head the architect ruled at.
  Both go on the entry as two more tab fields after the eighth: `<finding sha256>` and `<head>`.
- At the merge check, `fm_review_proof_verdict` works the sum out again over the finding text as it is now (from the findings it already read) for each accepted entry; a missing sum or one that differs voids that entry's approval, and the finding is Blocked with why (its text changed after the architect approved it at that head; ask again).
  A void approval of a finding accepted in part leaves it Blocked for the part, as a ruling that does not verify does today.
  The verdict line for an Accepted finding shows the head the approval was given at.
- `fix-check` excusing (`_fm_fc_ruling`, `_fm_fc_excused`) is unchanged: a void approval still narrows the check as #112's ruling did, but never shows Accepted.

Decision: the sum and head go in new tab fields on the existing `entry=` line, not in new lines, so each approval stays one record and the ruling's own `ruling_sum` covers them.
Decision: the head is recorded and shown; the merge check voids an approval only on its finding's text, as the re-plan says, and does not also require the pull request to be at that head.

Test: new `test_approval_is_tied_to_its_finding` in `tests/fm-pr-merge.test.sh`, through the actual `bin/fm-session-runner.sh fix-ruling` and `bin/fm-pr-merge.sh`, with the stand-in Bridge as `test_merge_shows_fixed_accepted_or_blocked` uses it: two failed checks, the architect's answer accepts R2.1 whole and the ruling is recorded; a third check passes the rest.
Case `rewritten`: the text of R2.1 in `review-2.md` is then rewritten under the same id; R2.1 is Blocked (its text changed since it was approved) and the merge is refused.
Case `unchanged`, the pair: the same with the text untouched; R2.1 stays Accepted and the merge goes ahead.
The rewrite also changes the round's findings sum, so the pass's scope check would block the merge anyway; the test therefore asserts R2.1's own verdict line, not only the refusal.
Also, at recording: a finding whose text in `review-2.md` differs from the escalation's line is refused, storing nothing.
Existing tests to run once after: `test_merge_shows_fixed_accepted_or_blocked`, `test_two_failures_escalate_once` in `tests/fm-pr-merge.test.sh`, and `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round` in `tests/fm-session-runner.test.sh`.
Version before: the `entry=` line gets fields 9 and 10; prove that origin/main's ruling readers read a ten-field entry for its link and what it excuses exactly as an eight-field one, by running origin/main's `fix-check` against such a ruling in a temporary root.
Risk: data (a wrong text normalization would void every approval: it blocks, never passes).

Built (session 4):
- `bin/fm-review-proof-lib.sh`: `fm_review_proof_finding_sum <findings-tsv> <id>` is the one helper both sides use: the sha256 of the finding's text as the round's findings list holds it (the text after `critical: `, no trailing newline), hashed from memory.
- `bin/fm-fix-check-lib.sh` `fm_fix_check_rule`: with authority (By: and Answer-to:), after the authority check, the escalation's full head is read from its `Outstanding at head ...` line and each entry's finding text must be the text of its `- [ ] F<round>.<k>. <text> (not fixed: ` line in that outstanding list, else the ruling is refused, storing nothing; then every entry gets field 9 (the finding sum) and field 10 (the head; empty for a ruling with no authority, which never shows Accepted anyway).
- `fm_review_proof_verdict`: each accepted entry's field 9 is compared with the sum worked out again over the finding text as it is now (from the findings it already read); a missing or different sum voids that one approval: the finding is `Blocked` with `the approval is void: its text in data/<id>/review-<round>.md changed after the architect approved it at <head>; ask the architect again` (or `fixed but for the part ..., whose approval is void: ...` for a finding accepted in part whose rest passed); an Accepted line ends `; approved at <head>`.
- Fix-check excusing (`_fm_fc_ruling`, `_fm_fc_excused`) is unchanged, as planned.
- Docs: `fm_fix_check_rule`'s "A RULING" header, "THE VERDICT" and "RULING AUTHORITY" in `bin/fm-review-proof-lib.sh`, and `docs/configuration.md` "Review rounds".
- Results (under the task's data folder, `item5/`): `test_approval_is_tied_to_its_finding` passes at the head (`head.out`); at b3ab34b9, one variant at a time (`FM_APPROVAL_CASE`), it fails on the finding: `rewritten` shows R2.1 `Accepted` after its text was rewritten (`base-rewritten.out`), and `unchanged` records a ruling for a finding whose text differs from the escalation's line (`base-unchanged.out`).
  The existing tests named above passed once each at the head (`existing-*.out`); ShellCheck is clean on the two changed `bin/` files and adds nothing in the new test.
- Version before: origin/main's `test_fix_check_ruling` was run from an extracted origin/main tree with its stored ruling's entries given fields 6 to 10 as this build writes them (`version-before.patch`, `version-before.out`); origin/main's fix check still left out the finding excused whole, judged the rest and wrote the same excused text, so it reads a ten-field entry as its own five-field one (it uses fields 1 to 5 only).

### 6. No PR address, no handover

What the re-plan asks: with no pull request address recorded, a handover refuses, the rollback hold stays, and the reason is shown and reaches the architect, as item 1 says for missing evidence.

Where today: `fm_session_runner_review` in `bin/fm-session-runner-lib.sh` ends by calling `fm_review_proof_lift "$config" "$state" "$data" "$id" "$meta" "$(fm_meta_get "$meta" pr)" || true`.
In `fm_review_proof_lift` (`bin/fm-review-proof-lib.sh`), an empty address makes `fm_review_proof_problems` skip the clean-round head check and the other-pull-request check, and when no fix check is required the hold is released.

Approach:
- `fm_review_proof_lift` refuses to lift when the address is empty: it returns non-zero with its reason in a variable the caller reads (for example `FM_RP_LIFT_WHY`), before any other check, whether or not a fix check is required.
  The hold stays, and its `proof_hold=` text is set to the reason (through `fm_review_proof_hold`), so the merge check's refusal and `bin/fm-session-runner.sh proof <task>` show it.
- The handover prints the reason in its output (the hold on the build stays: no pull request address is recorded for it, so the head its reviews read cannot be checked), wakes firstmate, and tells the spec's architect once, through the same path item 1 uses for missing evidence: `fm_review_link_report` with a new subject `handover` (sender id `reviewhandover-<attempt>`, its own note text), which already records the send, tells once, and sends again under the same id until delivered.
- The rest of the handover is unchanged: the findings are recorded and the one list is delivered to the builder, so the builder can go on fixing; only the lift is refused, and the command's exit status stays as today.
  A later handover or merge check with the address recorded judges the hold as today.
- A build with no hold is unaffected (nothing to lift).

Decision: the refusal is of the hold's release, not of recording the findings, because the release is the only part of a handover that needs the address, and refusing the whole handover would keep the one list from the builder (item 2).

Test: new `test_handover_without_an_address_keeps_the_hold` in `tests/fm-pr-merge.test.sh` (beside `test_handover_lifts_a_hold_only_on_a_clear_verdict`): a build held by its review's launch, whose review link is proven (written as the neighbouring tests write it, with the pull request on the link) but whose task record has no `pr=`, and whose review is handed over with a clean round (nothing critical, no fix check required).
The hold is still in the fix-check record afterwards (origin/main's reader sees `required=1`, `state=error`; this version sees `proof_hold=` naming the missing address), the handover's output names why, one architect note with id `reviewhandover-...` was delivered and recorded, and a second handover sends no second note.
At b3ab34b9 the same handover lifts the hold, which is the finding.
The pair: the same build with its address recorded and its pull request at the reviewed head; the handover lifts the hold.
Existing tests to run once after: `test_handover_lifts_a_hold_only_on_a_clear_verdict`, `test_one_list_per_round`, `test_unproven_links_block_only_their_build` in `tests/fm-pr-merge.test.sh`, and `test_review_rounds` in `tests/fm-session-runner.test.sh`.
Version before: the `told` line gets a new `about` value; origin/main never opens `data/review-links.jsonl`, and the hold keys are the ones it already reads as not passed; say so, naming them.
Risk: none (it only keeps a hold that was there).

### 7. A clean merge judged by its tree

What the re-plan asks: drop the empty `git diff-tree --cc` test; a merge is clean only if `git merge-tree --write-tree` on its two parents reports no conflict and gives exactly the merge commit's tree; anything else counts as new changes that need review.

Where today: `_fm_rp_only_base_merges` in `bin/fm-review-proof-lib.sh`, called from `fm_review_proof_problems` when a clean last round read an older head than the pull request's.

Approach:
- For each first-parent commit from the reviewed head to the pull request's head, keep the existing checks (it is a merge, and its other parent is on the base branch), require exactly two parents, and replace the `diff-tree --cc` line with: `git merge-tree --write-tree <first parent> <second parent>` exits 0, and the tree it prints first equals `git rev-parse <merge>^{tree}`.
  A conflict (exit 1), any other exit, a git too old to know `--write-tree` (it needs git 2.38), a third parent, or a different tree is not clean, so the round blocks with the existing "changes no review read" reason.
- Update the function's header comment and `fm_review_proof_problems`'s list ("a last handed-over round that was clean ...") to say the merge is judged by its tree.

Decision: an octopus merge is never clean, because the re-plan defines clean on two parents.

Test: in `test_review_counts_only_for_its_build_head_and_reviewer` (`tests/fm-pr-merge.test.sh`), beside `clean-merged` and `clean-edited-merge`, a new case `clean-merge-drops-reviewed`: after the clean round, the base branch gains a commit and is merged in, and the merge keeps the merge base's version of a file the build changed, so the reviewed change is gone while every file of the result matches one parent; the merge is refused, naming the changes no review read.
At b3ab34b9 the empty `diff-tree --cc` lets it merge, which is the finding.
The pair: `clean-merged` (a true clean base merge) still merges; `clean-edited-merge` and `clean-other-merge` are still refused.
Version before: no record changes.
Risk: none (a merge judged not clean blocks and asks for a review).

## Delivery

- Before the pull request: run every new test and the existing tests named above once at the head; read the whole branch diff against the doc review criteria in `firstmate-coding-guidelines`; leave the worktree clean.
- The pull request (direct, to main, ready for review, not a draft) says `Closes jjtylr/ripplez#1249` and links https://github.com/jjtylr/firstmate/pull/125 and its three failed fix checks, by head: 407594710676685de665d7fdd17be4f43e046f9e, 1076be2577b442d476c17dbdb44b28cacaba70d9 and b3ab34b91438a6825cb0f95aa9017163c525f507, each with what it found in plain words.
- It shows, for each of items 4 to 7, the test failing at b3ab34b9 and passing at the head.
- It carries an `Accepted` heading for F1.2 in exactly this scope and never wider: a deliberate rewrite of both a fix-check answer and its recorded checksums inside firstmate's own data and state folders by a shared-login process; owner firstmate; follow-up https://github.com/jjtylr/ripplez/issues/1276; with the authority (the architect's ruling https://github.com/jjtylr/ripplez/issues/1249#issuecomment-7978204257, carried over by the re-plan https://github.com/jjtylr/ripplez/issues/1249#issuecomment-7984086318), the reason, and the residual risk.
- It keeps https://github.com/jjtylr/firstmate/pull/125's replay results (its "Replays" section) and says where the evidence for later builds is kept (its "Where later builds' evidence is kept" section, updated for what items 4 to 7 add, such as the approval's finding sum and head on each ruling entry) and that the merge commit is the cutoff for the next qualifying builds.
- `bin/fm-doc-audience-check.sh` reported `PROGRESS.md` as unclassified on https://github.com/jjtylr/firstmate/pull/125; main also carries a build's `PROGRESS.md`, so it is the usual build-notes file; recheck at delivery.
- This repository's CI does not report on pull requests: do not wait for it.

## Review round 1

Findings of review round 1 of https://github.com/jjtylr/firstmate/pull/129, numbered as the review numbers them; each is ticked when fixed and committed.

- [x] R1.1. critical: `bin/fm-pr-merge.sh:767,787,861,2204–2210`; `bin/fm-review-proof-lib.sh:485–505` — A clean review is checked against one forge read, but the result returns no head and sets only `REVIEW_PROVEN=1`. The proof branch does not set `EXPECTED_HEAD` as the fix-check branch does. In an ordinary merge with a clean review, no other head pin and no fix check, a push before `github_verify_mergeable` leaves the final `--match-head-commit` bound to the newer, unreviewed commit; the in-command branch-update path likewise never re-runs the review tree check. Bind the successful review judgment to its exact verified head and rejudge any branch update before the forge call.
- [x] R1.2. critical: `bin/fm-session-runner-lib.sh:3616–3627`; `bin/fm-pr-merge.sh:804` — A standard/heavy round-one critical handover with no configured/installed correction reviewer merely prints that a second round is needed; it writes no required check. The merge path sees handed-over findings (`to_fix > 0` skips the clean-head check), no required fix-check record, and can release the review hold and go ahead without either independent correction check or second round. This gap exists in the older flow too; preserving it is not consistent with the new proof requirement. Persist a prerequisite for one of those two routes even when the checker is unavailable.
- [x] R1.3. critical: `bin/fm-fix-check-lib.sh:953–955,1029–1031`; `bin/fm-pr-merge.sh:824–834,864–867` — Rollback protection is reactive. A fix check can publish legacy-visible `state=pass` before the full verdict (for example, a valid checker pass on the remaining scope of a ruling that has no authority); only a later new-version merge refusal demotes or holds it. The current main's merger at `bin/fm-pr-merge.sh:747–763` accepts the pass at its recorded head without judging the ruling. Separately, a clean handover restores the old record with no durable reviewed-head constraint (`bin/fm-review-proof-lib.sh:602–606,621–644`), so a push after handover followed by rollback loses the clean-review gate too. Stage the proof in a record the older merger refuses, until the stronger judgment can be made at merge time; cover rollback without first trying the new merger.
- [x] R1.4. critical: `bin/fm-review-proof-lib.sh:1041–1067,1146–1168` — The fix-check verdict is selected by builder and round, not by PR; `_fm_rp_pass_why` never compares the link's PR or spec with the requested merge, and the review-problems loop that compares PR URLs handles only `.kind == "review"` (line 481). The merge command explicitly supports a later PR for the same task after the first lands. Without an earlier linked review (for example, a migrated handover with a fresh fix check), a same-head fix check can count for that later PR despite no check linked to it. Conversely, where an earlier review is linked, the loop treats its historical PR as a permanent mismatch even after it lands. Verify the immutable builder/spec/PR/head/round tuple and separate the active PR's required evidence from history.
- [x] R1.5. critical: `bin/fm-review-proof-lib.sh:917,946–960,1208–1226` — `Accepted` can cite an unrelated decision link and show reason, risk, owner and follow-up the architect did not approve. The code checks that `Ruling:` starts with `https://` and that the entry fields are nonempty; it verifies the Bridge reply for finding ID and whole/partial scope only, and prints the locally supplied fields as the acceptance. It even omits the verified Bridge receipt/decision link from the verdict. Derive the decision reference and approval details from the verified decision, or verify them against that decision; arbitrary local text is not approval evidence. The accepted shared-login exception concerns the fix-check answer and its checksums, not ruling provenance.
- [x] R1.6. `bin/fm-fix-check-lib.sh:730,801–815,899–904`; `bin/fm-review-proof-lib.sh:1133–1140` — A retry on the recorded pass head reads the saved answer in `fm_review_proof_pass_at`. If that proof fails (for example after a scope change), reconciliation of the same attempt opens the same answer again. Both reads separately hash the bytes they use, but the re-plan explicitly prohibits the second open. Reuse one snapshot for the attempt or start a distinct check without reopening the old answer.
- [x] R1.7. `bin/fm-fix-check-lib.sh:746–753,951,820–824` — The new review-set scope is recorded after the checker returns, not captured when the prompt is built. A review added during the check is credited to that pass even though it was absent from the input; once it is handed over, the set comparison cannot prove it was included in the check. Also, findings with no parseable path never request a scope verdict, even when the diff changes other files. Snapshot the review set before launch and require explicit scope judgment where paths cannot be attributed.
- [x] R1.8. `bin/fm-session-runner-lib.sh:3394–3422,3609–3616,3669–3677` — An interrupted handover can permanently strand a sound build: once the checklist is written but before the attempt's findings event, a non-session task's next call advances to the next round from the file, then refuses to hand over the original attempt as an old round. At the last permitted round even a successful handover followed by an ordinary head change can strand the build: the merge check asks for review of that head while handover rejects the replacement as an extra round. Resume the same durable handover and support replacement proof for the same required round without loosening the review-level cap.
- [x] R1.9. `bin/fm-review-proof-lib.sh:743–759`; `bin/fm-fix-check-lib.sh:839–844,1019–1023`; `bin/fm-fleet-ledger.sh:397–407` — The ledger does not enforce one pair per attempt on interruption: it appends `review.started` before the side marker that suppresses retries, so restarting in between can append a duplicate. `_fm_sr_ledger` also suppresses write failures (`bin/fm-session-runner-lib.sh:1045–1050`); fix-check code can mark a missing ledger event as recorded, and the error helper at `bin/fm-fix-check-lib.sh:668–672` writes no corresponding `review.findings` ledger event. Make the ledger append idempotent by event and attempt under its own lock and recover missing counterparts from durable evidence.
- [x] R1.10. `bin/fm-review-proof-lib.sh:273–298`; `bin/fm-spawn.sh:5081–5090,9472–9499` — A unique branch name in the target repository is treated as proof of the builder, even if the forge head is from a fork or the task's recorded PR differs; the supplied review spec also wins over the builder's own spec. This can hold an unrelated task and send a missing-evidence notice to the wrong architect. Compare forge source identity and the authoritative task PR/spec, and leave mismatches unproven without attributing them to an unrelated build.
- [x] R1.11. `bin/fm-fix-check-lib.sh:392–394,420–440` — A ruling with neither verified author nor question is correctly described as unable to accept anything, but still clears `stopped`/`fail_head` and can permit another automatic check after the two-failure stop. Keep unauthorised notes from changing retry authority, and preserve any build-specific stricter stop.

### Round 1 notes

- R1.1 (session 8): `fm_review_proof_problems` now prints one `reviewed-head <sha>` line when nothing keeps the build back and its last round was clean: the forge head that clean round was judged against (the head it read, or that head with only clean base merges on top). `bin/fm-pr-merge.sh` binds `EXPECTED_HEAD` to it (refusing a different `--expect-head`), so a push after the judgment, or a branch update by the merge itself, is refused by the existing expected-head check until a new merge check judges the new head.
  Decision: a branch update is not judged again inside the same command; the update stays and the next merge check judges the new head by its tree, as a fix-check pass already does.
  Test: `test_clean_review_binds_its_head` passes at the head and fails at b3ab34b9 (`pushed: a push after the clean review was judged is not merged: expected exit 1, got 0`); `test_review_counts_only_for_its_build_head_and_reviewer` and `test_review_links_gate_the_merge` pass at the head (output under the task's data folder, `round1/`).
- R1.2 (session 8): a round-one critical handover in a home with no reviewer for a fix check now records round one's requirement anyway (`fm_fix_check_require`, in `state/<id>.fix-check-one` as before), so the merge refuses until round two is handed over (which drops it) or a reviewer is configured and the fix check passes; the handover says a second round is needed and why.
  The version before does not read `fix-check-one`, as for every round-one check; that is unchanged.
  `tests/fm-review-level.test.sh` encoded the old gap ("a home with no reviewer was left with a merge nothing can clear"); its three cases now expect the refusal and then a clean round two to clear it (`test_round_one_critical_waits_for_a_check_or_a_second_round`, `test_a_reviewer_whose_program_is_missing_is_no_reviewer`, `test_the_program_is_looked_up_where_the_check_runs`).
  Not run: firstmate asked for no tests or lint on this machine and none on stojack until its load drops; the three tests (at the head and at b3ab34b9) are still to run.
- R1.3 (session 8): rollback protection is now written ahead of the merge check, not only by it.
  A fix check's pass (`_fm_fc_pass`) is written behind a verdict hold (`proof_hold=verdict: a pass at <head> waits ...`, `required=1`, `state=error` for the version before; the pass kept in `held_state`, or in `fix-check-one` for round one), unless a hold already stands for another reason; the merge check lifts it only after the full verdict is clear, and a handover only when its full verdict is.
  When a hold is lifted with no fix check required after a clean last round, or a handover of a build with no hold finds its clean round judged at a head, the record is pinned (`fm_review_proof_pin`): `required=1`, `state=pass`, `pass_head=<judged head>`, `proof_hold=reviewed: ...`, the record's own values kept as `held_*` (with `held_pass_head`); the version before merges only that head, this version reads no fix check required, and a new hold on a pinned record sets `state=error` again.
  Decision: reuse the existing hold keys, not a new record, because the version before already refuses them and this version already reads through them everywhere.
  Test: new `test_version_before_reads_no_unjudged_pass` judges the records with the version before's own gate (copied into the test as `version_before_admits`), with no merge check of this version run first: after a pass, and after a clean handover followed by a push.
  Version before: the keys are ones it already reads (`required`, `state`, `pass_head`); the new `held_pass_head` and `reviewed:` text are unseen by it.
  Not run yet (no runs allowed on this machine; stojack loaded); existing tests that may expect an empty record after a clean handover or `state=pass` in the record after a check are still to be found and run.
- R1.4 (session 8): the fix-check verdict is chosen by build, round and pull request (`fm_review_proof_pass_attempt` takes the pull request), and `_fm_rp_pass_why` checks the whole link: its pull request is the one being merged, its builder is the build, its spec is the one the build's task record names, as well as the round and head it already checked.
  History: after the forge confirms a merge, `bin/fm-pr-merge.sh` appends a `landed` line (`fm_review_link_landed`) for every attempt naming that pull request; a landed attempt is left out of every check in `fm_review_proof_problems` and of the verdict, so a later pull request of the same task is judged only on its own evidence and an earlier one's review no longer reads as "judged another pull request".
  Decision: a review of another pull request that never landed still blocks, as before, since nothing shows it is history.
  Test: new `test_evidence_counts_only_for_its_pull_request` (a fix check of 301 does not open 302; a landed review of 301 does not block 302).
  Version before: `landed` is a new event line in `data/review-links.jsonl`, which the version before never opens.
- R1.5 (session 8): an approval's terms come from the architect's verified answer.
  The answer must state, right under the finding's `ACCEPT` line, `Reason:`, `Risk:`, `Owner:` and `Follow-up:` lines (`_fm_rp_reply_terms`), and `fm_review_proof_ruling_authority` refuses a ruling whose entry's reason, residual risk, owner or follow-up is missing from the answer or differs from it (compared with case, runs of blanks and a final full stop set aside), at recording and at every merge check.
  The Accepted line now shows the terms as the answer states them and the decision as the answer's place on the Bridge (`question #<n>, reply #<m> from <architect> on the Bridge`), never the ruling file's `Ruling:` link, kind or reference.
  Decision: the answer's own lines, not a new Bridge field, because the Bridge record holds only the reply's text, and the existing `ACCEPT` line already ties scope to the answer the same way.
  Test: `test_merge_shows_fixed_accepted_or_blocked` gets two refused rulings (an owner the answer does not state; an answer stating no terms) and its Accepted assertions are updated to the new line; the read-once and approval tests' answers now state their terms.
  Version before: no record change (the ruling's `entry=` and `reply=`/`reply_sum=` are unchanged).
- R1.6 (session 8): `fm_review_proof_pass_at` leaves the answer bytes it read and their attempt id (`FM_RP_PASS_AT_BYTES`, `FM_RP_PASS_AT_ATTEMPT`); when its pass no longer holds and the fix check takes up that same attempt (to reconcile or adopt it), it uses those bytes and never opens the answer again.
  Test: new `test_a_retry_opens_its_answer_once` (a pass, then its findings change, then a retry at the same head: the answer file is opened once, counted through a `cat` stand-in, since `fm_review_proof_read` reads with `cat`). Its failing side is shown at the reviewed head c2d2318c, where the same retry opens it twice; b3ab34b9 read the answer by other means before item 4.
- R1.7 (session 8): the build's review set a pass counts for is taken right after the open-reviews check, before the prompt is built and the checker starts, and that snapshot is what the verdict records; a review asked for during the check is then absent from the pass's set and the pass stops counting at the merge check.
  Findings that name no path now ask for a scope verdict on every file the fixes change (`_fm_fc_new_scope` with no named paths lists every changed file; the prompt says the findings name no path), so an answer without a `SCOPE:` line is not used.
  Consequence for the tests: most fix-check fixtures name no path, so their answers in `tests/fm-pr-merge.test.sh` and `tests/fm-session-runner.test.sh` now carry `SCOPE: clear` before the verdict (a mechanical change: every `\nVERDICT:` in an answer not already carrying a `SCOPE:` line); `tests/fm-review-level.test.sh` pushes empty commits, so no scope is asked there and its answers are unchanged.
  Test: new `test_check_scope_is_taken_before_it_starts` (a review added through `FM_FC_SEAM_AFTER_READ` right after the prompt is built is not in the pass's recorded set and the pass stops counting; a pathless finding's prompt lists the changed file as possible new scope, and an answer with no scope verdict is refused).
- R1.8 (session 8): a build not run session by session counts its round from its checklist files, so a handover cut off after `review-<n>.md` was written and before the round's findings line now takes up round n again when a review of round n is still not handed over and none of round n's reviews was (`fm_session_runner_review`); a session-by-session build already advanced its round only at the end.
  A clean last round whose pull request moved takes a replacement: `_fm_sr_review_replace` accepts, past the level's last round, exactly one proven review of the build not yet handed over, at another head than the round's, with no findings, and records its findings as the same round's (`replaces: true`), with its `review.findings` record, then lifts or pins the hold; no file or round is added, and a replacement with findings, or one not proven, stays refused, so the cap does not loosen.
  Decision: replacement only for a clean round, because a round with critical findings already re-proves each head through its fix check.
  Test: new `test_handover_resumes_and_replaces_without_an_extra_round`.
  Version before: `replaces` is a new key on a findings line in `data/review-links.jsonl`, which the version before never opens.
- R1.9 (session 8): `bin/fm-fleet-ledger.sh` writes a `review_started` or `review_findings` given `--attempt` once per event and attempt, checked under its own lock (`review_recorded`), so a restart between the write and the caller's `started` or `recorded` line writes no second record.
  `_fm_sr_ledger_checked` reports a failed write (`_fm_sr_ledger` keeps ignoring it for every other caller); the fix check writes `started` and `recorded` only after the ledger record was written; `_fm_fc_attempt_error` now also writes the attempt's `review.findings` with `--error <why>` (new option; to-fix counts every finding it was given); and `_fm_fc_ledger_recover`, at the start of each fix check, writes any earlier attempt's missing record from its link lines.
  Test: new `test_ledger_holds_one_pair_per_attempt` (a repeated `review.started`; an unusable answer's attempt; a failed `review.findings` write recovered once at the next check).
  Version before: the ledger gains an `error` member on some `review.findings` lines; the version before writes this ledger and never reads that member.
- R1.10 (session 8): `fm_review_link_resolve` now attributes a review found only by its pull request's branch name to that one ship task only when the forge shows the head in the pull request's own repository (`isCrossRepository` false, read with the head in `_fm_rp_forge_head`; a fork, or a forge that does not say, attributes it to no build) and that task records no other pull request; and the build's own spec wins over the review's: a review naming another spec is attributed to no build (link missing, no candidates, so no build is held and no build's architect is told).
  Test stand-ins for the forge now print the third field (`tests/fm-pr-merge.test.sh`, false unless `github-cross-repo` says true; `tests/fm-fleet-ledger.test.sh`).
  Test: new `test_a_fork_branch_proves_no_build` (through the merge check's re-proof: a fork's branch is not relinked to the build; the same review on the repository's own branch is).
  `bin/fm-spawn.sh` is unchanged (ripplez #1289 edits it).
- R1.11 (session 8): `fm_fix_check_rule` grants one more check (a stopped check due again, or a failed head cleared) only for a ruling whose authority was proven; one with neither `By:` nor `Answer-to:` is still recorded and still narrows later checks, but leaves `stopped` and `fail_head` as they are, and says so (`it grants no further check`, `(the check stays stopped)`).
  `tests/fm-session-runner.test.sh` `test_fix_check_ruling` relied on a ruling with no authority granting checks; its flow now records the narrowing ruling after the first failure (no grant, the failed head still refused), checks the excused-whole and excused-in-part prompt at the next head, stops on the second failure, and shows a further ruling with no authority leaves the check and the build stopped.
  "Preserve any build-specific stricter stop": nothing but a ruling with proven authority lifts a stop now; such a ruling's grant is as before (one more check, the failure count going on).
- Test run on stojack (session 8, output under the task's data folder, `round1/head-run1/`): stojack has only bash 3.2, where an empty array under `set -u` is an unbound variable; `fm_session_runner_review`'s existing `for r in "${rattempts[@]}"` loops (already at c2d2318c) fail there for every handover with no linked review, so most fix-check fixtures cannot run on stojack at all. What passed there: `test_clean_review_binds_its_head`, `test_handover_resumes_and_replaces_without_an_extra_round`, `test_a_fork_branch_proves_no_build`, `test_review_counts_only_for_its_build_head_and_reviewer`, `test_review_links_gate_the_merge`, `test_one_list_per_round`, `test_unproven_links_block_only_their_build`, and the two `tests/fm-fleet-ledger.test.sh` review-link tests. The `tests/fm-review-level.test.sh` runs failed in the runner itself (that file sources its helpers beside itself). The rest must run on this machine (bash 5), when firstmate says it has room.
- Results (session 8, on stojack under bash 5.3 as firstmate arranged; output under the task's data folder, `round1/`):
  - At the head, every new test and every existing test the changes touch passed, each run once: the 8 new tests in `tests/fm-pr-merge.test.sh`, the 27 existing ones there and in `tests/fm-fleet-ledger.test.sh` and `tests/fm-session-runner.test.sh` named in the plan and above (`head-run2` to `head-run5`), and the 5 in `tests/fm-review-level.test.sh` (`head-run6`).
  - At the reviewed head c2d2318c (`bin/` put back by reverse patch, the head's tests, and the `SCOPE: clear` lines R1.7 added taken out, since that code asks no scope verdict for pathless findings), each of the 11 tests fails on its finding (`base-run2`): R1.1 merges a push after the clean judgment; R1.2 records no requirement and says nothing of a second round; R1.3 records the pass where the version before reads it; R1.4 merges 302 on 301's check; R1.5 takes a ruling whose owner the answer does not state; R1.6 opens the answer twice; R1.7 credits the late review; R1.8 takes the cut-off handover as round 2; R1.9 writes review.started twice; R1.10 relinks to a fork's branch; R1.11 grants a check on a ruling with no authority.
  - Lint (`bin/fm-lint.sh` on the changed files) passes; `bin/fm-pr-merge.sh` keeps one SC2034 warning at line 1776 (`MERGE_TRUST_SETTING`) that comes from main (a0cd19fd), not this build.
  - Test fixes on the way: an answer meant to lack a scope line, the pinned clean hold in `test_handover_without_an_address_keeps_the_hold`, the landed lines put back in `test_merge_shows_fixed_accepted_or_blocked` (it goes on judging a pull request it merged), a stand-in Bridge given 30 seconds to start on a loaded host, and a stand-in forge that gives `isCrossRepository` only when asked.
  - Also fixed: `fm_session_runner_review`'s loops over a handover's reviews failed on bash 3.2 when the handover named none (already so at c2d2318c); they now guard the empty list.

## Review round 1 fix check

The fix check of review round 1's fixes found these not fixed at ede40de4d89b.

- [x] F1.3. `bin/fm-fix-check-lib.sh:953–955,1029–1031`; `bin/fm-pr-merge.sh:824–834,864–867` — Rollback protection is reactive. A fix check can publish legacy-visible `state=pass` before the full verdict (for example, a valid checker pass on the remaining scope of a ruling that has no authority); only a later new-version merge refusal demotes or holds it. The current main's merger at `bin/fm-pr-merge.sh:747–763` accepts the pass at its recorded head without judging the ruling. Separately, a clean handover restores the old record with no durable reviewed-head constraint (`bin/fm-review-proof-lib.sh:602–606,621–644`), so a push after handover followed by rollback loses the clean-review gate too. Stage the proof in a record the older merger refuses, until the stronger judgment can be made at merge time; cover rollback without first trying the new merger. (not fixed: When no hold already exists, handover reports success if the review-head check or pin write fails, leaving rollback with neither a hold nor a reviewed-head pin.)
- [x] F1.4. `bin/fm-review-proof-lib.sh:1041–1067,1146–1168` — The fix-check verdict is selected by builder and round, not by PR; `_fm_rp_pass_why` never compares the link's PR or spec with the requested merge, and the review-problems loop that compares PR URLs handles only `.kind == "review"` (line 481). The merge command explicitly supports a later PR for the same task after the first lands. Without an earlier linked review (for example, a migrated handover with a fresh fix check), a same-head fix check can count for that later PR despite no check linked to it. Conversely, where an earlier review is linked, the loop treats its historical PR as a permanent mismatch even after it lands. Verify the immutable builder/spec/PR/head/round tuple and separate the active PR's required evidence from history. (not fixed: Fix checks are scoped to the requested PR, but historical reviews are ignored only after the synchronous merge path writes a landed marker; a queued or externally merged PR can still block its successor.)

### Fix check notes

- F1.3 (session 9): a handover of a build with no hold (`fm_review_proof_lift`) no longer reports success when it cannot pin the clean round: when the pull request's head cannot be read or review evidence still holds the build back, when the pin cannot be written, or when a build with handed-over reviews has no pull request address, it writes a hold (`required=1`, `state=error`, which the version before refuses), leaves the reason in `FM_RP_LIFT_WHY` and fails; the handover prints `the hold on <id> stays: ...` and wakes firstmate (`FM_RP_LIFT_NOADDR` keeps the architect's note to the missing-address case it was written for). The replacement-review path prints and wakes the same way. A build with no review evidence at all is left as before.
  Decision: a hold, not a retry, because a hold is the record the version before already refuses and this version's next merge check lifts it once the head is judged.
  Test: `test_version_before_reads_no_unjudged_pass`'s new `rollback-unread` case (the head cannot be read during a clean handover with no hold before it: the handover says the build is held, the version before's own gate refuses the head, and once the head can be read this version's merge check merges it). It passes at the head and fails at ede40de4 (`unread: the handover says the build is held`). The related handover and merge tests and `tests/fm-review-level.test.sh` pass at the head. Output: `fixcheck1/` in the task's data folder.
  Version before: no new keys; the hold is the existing `proof_hold`/`held_*` form.
- F1.4 (session 9): `fm_review_proof_problems` now asks the forge for the state of each other pull request the task's unlanded attempts name, and when it shows MERGED writes their `landed` lines (`fm_review_link_landed`) before judging, so a pull request merged by a merge queue or outside `bin/fm-pr-merge.sh` is history for the task's next one. One that is open, closed unmerged, or whose state cannot be read keeps blocking, as nothing shows it is history.
  Test: `test_evidence_counts_only_for_its_pull_request`'s new `merged-elsewhere` case (302 is refused while 301's state is unknown and while it is open, and merges once the forge shows 301 merged, with 301's review marked landed). It passes at the head and fails at ede40de4 (`it judged .../301, not this pull request .../302`). The stand-in forge answers `--json state` from a case's `github-pr-state` file.
  Version before: `landed` lines are in `data/review-links.jsonl`, which the version before never opens.

## Sessions

- Session 1 (planning, claude-opus-5-5): read the spec, the re-plan and its ruling, the last fix check's answer and https://github.com/jjtylr/firstmate/pull/125's notes; traced the four causes in `bin/fm-review-proof-lib.sh`, `bin/fm-fix-check-lib.sh` and `bin/fm-session-runner-lib.sh`; merged origin/main (ceedf8be; only `PROGRESS.md` conflicted, resolved as this file); wrote this plan.
- Session 2 (planning, claude-opus-5-5): added the plan entries for items 1 and 2 (built on https://github.com/jjtylr/firstmate/pull/125), each with the tests to run once again at this build's head.
- Session 3 (build, claude-opus-5-5): built item 4, read once; it passes its check at the head and fails it at b3ab34b9.
- Session 4 (build, claude-opus-5-5): built item 5, an approval tied to its finding; it passes its check at the head and fails it at b3ab34b9.
- Session 5 (build, claude-opus-5-5): built item 6, no PR address, no handover.
  `fm_review_proof_lift` keeps the hold first when the address is empty, rewrites its `proof_hold=` to name the missing address, and leaves the reason in `FM_RP_LIFT_WHY`; the handover prints it and tells the architect once through `fm_review_link_report` with the new subject `handover` (id `reviewhandover-<attempt>`, the list's attempt, else the build's latest review; with no review link at all it only wakes firstmate, since a told line needs a link line to fold into).
  `test_handover_without_an_address_keeps_the_hold` passes at the head and fails at b3ab34b9 ("the hold names the missing address": there the hold is released); the four existing tests the plan names pass once each.
  Output is under the task's data folder, `item6/`.
  Version before: origin/main never opens `data/review-links.jsonl`, so the new `told` subject is unseen by it, and the hold keeps `required=1` and `state=error`, which its merge check refuses (`fix_state != pass`).
  `docs/configuration.md` "Review rounds" and the headers of `fm_review_proof_lift` and `fm_review_link_report` say what ships.

- Session 6 (build, claude-opus-5-5): wrote item 7, a clean merge judged by its tree, not yet checked.
  `_fm_rp_only_base_merges` now takes a base merge as clean only when it has exactly two parents, its second parent is on the base branch, and `git merge-tree --write-tree` on the two parents exits 0 and writes exactly the merge commit's tree; the empty `git diff-tree --cc` test is gone.
  The new case `clean-merge-drops-reviewed` in `test_review_counts_only_for_its_build_head_and_reviewer` commits a reviewed change, hands over a clean round at that head, then merges a base branch cut from before it while keeping the merge base's version (the file removed), and checks the fixture's `diff-tree --cc` is empty before expecting the refusal.
  `docs/configuration.md` "Review rounds" and the function's header say what ships.
  Not run: firstmate asked for no test or lint runs on this machine for about 30 minutes while it was full, so the test (at the head and at b3ab34b9), the pair cases and ShellCheck on `bin/fm-review-proof-lib.sh` are left for the next session; item 7 stays unchecked until they pass.
- Session 7 (build, claude-opus-5-5): ran item 7's checks; it passes.
  `test_review_counts_only_for_its_build_head_and_reviewer` passes at the head (all its cases, so the pair `clean-merged` still merges and `clean-other-merge` and `clean-edited-merge` are still refused) and fails at b3ab34b9 with the head's test file overlaid, on exactly the finding: `clean-merge-drops-reviewed: a change after a clean last round is not reviewed: expected exit 1, got 0`, after the other clean-merge cases had passed there.
  `bin/fm-lint.sh bin/fm-review-proof-lib.sh tests/fm-pr-merge.test.sh` failed first on six info-level notes in older lines of the test file (five `A && B || fail` checks from https://github.com/jjtylr/firstmate/pull/125 and item 6, one literal-backtick string); they are now grouped as `{ A && B; } || fail` and the string carries a ShellCheck disable with its reason, with no change to what the tests check (`bash -n` clean), and lint passes on both files.
  Output is under the task's data folder, `item7/`.
  Version before: no record changes.
- Session 8 (review round 1, claude-opus-5-5): fixed the 11 findings of review round 1 (see `## Review round 1`), ran their tests on stojack and pushed the fixes to https://github.com/jjtylr/firstmate/pull/129.
- Session 9 (review round 1 fix check, claude-opus-5-5): fixed F1.3 and F1.4 (see `## Review round 1 fix check`), ran their tests once at the head and at ede40de4 on this machine, and pushed the fixes to https://github.com/jjtylr/firstmate/pull/129.

## Delivery state (session 7)

- All of items 4 to 7 pass; delivery started in session 7 and was stopped by firstmate's steer (the machine is short of room: no new test or lint run, no push or pull request until firstmate says it has room).
- Run once at this head so far (output in the task's data folder, `delivery/`): `tests/fm-fleet-ledger.test.sh` `test_review_is_linked_to_its_build_before_it_starts`, passing.
- Firstmate then said the machine had room. Main had not moved, so nothing was merged. The 13 tests not yet passed on this code ran once each, one at a time, and all pass (`delivery/summary2.txt` in the task's data folder); the others had passed at item 6's head, whose code differs only in the function item 7 changed, which they do not reach.
- The pull request was opened from `pr-body.md` in the task's data folder.

## Last good commit

- Item 4: the commit that ticks it in this file (session 3).
- Item 5: the commit that ticks it in this file (session 4).
- Item 6: the commit that ticks it in this file (session 5).
- Item 7: the commit that ticks it in this file (session 7).
- Fix check F1.3: da45c051; F1.4: 6d399627 (session 9).

## Notes for later sessions

- origin/main had moved past https://github.com/jjtylr/firstmate/pull/125's base (d6adc5e4) by #126 and #127; it was merged in during planning so the items build on current code (#126 touches `bin/fm-fix-check-lib.sh`).
- The whole `tests/fm-pr-merge.test.sh` file takes more than 20 minutes; run its tests by name.
  Running by name through `bash -c` breaks the file's `BASH_SOURCE`-relative `lib.sh` source; write the stripped file to a temporary script with `lib.sh` sourced by absolute path instead (the session-3 helper is `item4/run-one.sh` under the task's data folder: `run-one.sh <tree> <test-file> <test-name>...`, which also runs a new test against an extracted b3ab34b9 tree).
- `tests/fm-session-runner.test.sh` `test_a_picked_account_under_the_floor_holds_the_next_session` failed on https://github.com/jjtylr/firstmate/pull/125's base too; it is not this build's.
