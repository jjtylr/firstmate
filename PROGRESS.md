# ripplez #1249 - link each review and prove each fix (write-once restart)

Spec: https://github.com/jjtylr/ripplez/issues/1249, read 2026-12-24T01:57:38Z; the body's sha256 without the final newline `gh` adds is 33a8e6afb7231ff8238a664b6150715b088782863c20ae0cafc2500d7d0a5d5d, the signed one.
Branch: `fm/ripplez-1249-write-once`, cut fresh from origin/main at 4a798185.
Delivery: direct-PR to jjtylr/firstmate, one PR whose body says `Closes jjtylr/ripplez#1249`.
Proof and scratch output go to `/Users/josh/code/jeeves/data/ripplez-1249-write-once/`, never into the worktree.
Build shape: session by session.
Sessions 1 and 2 planned; session 3 built item 1; session 4 built item 2; session 5 closed item 1's quick-check gaps and built item 3.
Each later session builds the one item firstmate's note names (see "Session order").
Source material only, none of it counted as checked: https://github.com/jjtylr/firstmate/pull/125, https://github.com/jjtylr/firstmate/pull/129 and https://github.com/jjtylr/firstmate/pull/135 (fetched locally as `origin/pr125`, `origin/pr129`, `origin/pr135`).
Nothing is pushed to those branches.

## Done when

- [x] 1. Link each review and fix check
- [x] 2. One list, one check of the corrections, proven escalation
- [x] 3. Fixed, Accepted or Blocked at the merge check
- [x] 4. One round record per handover
- [ ] 5. Every link is checked, not one
- [ ] 6. Approval terms are never copied

Items 1 to 3 are the spec's Done-when items; items 4 to 6 are the design's three parts, numbered on from them.
The plan pairs 1 with 5, 2 with 4 and 3 with 6 because they share code; firstmate's notes name one item per session, so each item is ticked when its own check passes, and its pair's row tests stay with the pair's own item.
Last good commit: e227bb5e (item 4 passing, gaps G13-G19 at 90bdd486); item 3 at 78241e00; item 2 at 6e28d08d; item 1 at 3c178d22.

## Quick-check gaps

- [x] G1. The fake launcher now copies each link's contents at the moment the reviewer starts (`at-launch.<n>.link-<attempt>`), and `test_review_is_linked_before_it_starts` asserts the builder, spec, PR, full head, round and reviewer from that copy and that the link never changed after; the fake fix-check reviewer copies its check's link when it runs (`at-review.<n>.link-<id>-fc<n>`), and `test_one_started_and_findings_per_attempt` asserts each check's link names the build, spec, PR, full head, round 2 and an independent reviewer (`task-x1-fix-check` on pi, status proven).
- [x] G2. `test_review_is_linked_before_it_starts` now turns the ledger on and hands the review over in both the with-Spec and without-Spec runs, asserting exactly one `review.started` and one `review.findings` for the attempt, at the linked head.
- [x] G3. A handover cut right after its findings record (new seam `FM_SR_SEAM_AFTER_FINDINGS_PROOF`) left the attempt with no `review.findings` and its hold in place; the handover now settles every handed-over review at its start and after its own findings (`_fm_sr_review_settle` in `bin/fm-session-runner-lib.sh`: the ledger record once per attempt, the hold lifted), and the test shows one record after the cut and the next handover, which settles twice. Two reviews started for one round get one pair each. The fix-check case is now cut right after its reviewer answered and restarted, with one `review.started` and one `review.findings` per check.
- [x] G4. Recovery kept the forge's head at handover time, not the head the review was given; `fm_review_recover` now keeps the unlinked record's head (and never recovers one with no head). The test moves the forge's head before recovery and asserts the recovered link, findings and both ledger records name the reviewed head; in the ambiguous case the other candidate's own handover leaves the review unlinked too and its merge is refused naming the attempt.
- [x] G5. The architect is now asserted told once for ambiguity (each candidate, through two refused merges) and once for findings never handed over (two refused merges, note names the missing findings).
- [x] G6. An unrelated build in the same home merges while an ambiguous review blocks the two candidates.
- [x] G7. Two real changes: `--review <attempt>=<file>` lets each review bring its own findings file, the one list is the handover file's findings then each review's (a finding two share listed once), and each review's findings record keeps `listed`, the sums of its own findings (`_fm_sr_findings_merge`, `_fm_sr_listed_counts` in `bin/fm-session-runner-lib.sh`). `test_one_list_per_round` hands over three reviews with their own files and asserts the builder's one message holds every review's findings once and each record lists exactly its own; a session-by-session build with two reviews gets one checklist with every finding, one round (round=1, phase=review, review_pending=1), no separate message, and a refused rerun opens no second round.
- [x] G8. `test_corrections_checked_once_per_head` asserts the reviewer's prompt carries `git diff <round base>..<new head>`, `diff --git a/resume.txt b/resume.txt` and the correction's own `+` lines; the new-scope case asserts other.txt's diff and lines, and the next check's prompt reads the diff to the newer head with the newer correction.
- [x] G9. A real gap: a review linked after round two (round 3 at its spawn) could never be handed over, so the check waited for ever. Now a named late review WIDENS the last round (`_fm_sr_review_widen`): its findings continue the round's numbering in the write-once `data/<id>/widen-<round>-<n>.md`, round two's non-critical ones are filed as bugs, a critical one makes the check due again, and the fix check and merge verdict read the round's critical findings with its widenings (`fm_review_round_critical` in `bin/fm-review-proof-lib.sh`, used by `fm_fix_check_findings`, the verdict and `fix-ruling`). The test hands the late review over with real findings and asserts the resumed check's prompt judges R2.1 and the late R2.3, passes, and the merge check shows both Fixed.
- [x] G10. `tests/fm-session-runner.test.sh` `test_round_two_fix_check`: after the second failure, a later done line and four more automatic runner passes (with a reviewer that would pass) each return `stopped`, no reviewer is asked, and the check stays stopped.
- [x] G11. The test Bridge records the message it took (the ask's text); `test_two_failures_escalate_once` asserts it is the escalation's own text, and in a second case with two outstanding findings that the message the Bridge took names the full head, both outstanding findings with their reasons and the escalation id, and that the delivery record's sum binds that escalation.
- [x] G12. `test_stops_levels_and_gates_kept` adds: a run already stopped by firstmate keeps its own stop and reason byte for byte when its fix check passes; after a pass a red required check and a later head each still refuse the merge; at the light level round one's critical finding asks a round-one check with no second round to wait for, and a second round is refused with nothing written.
  Gap logs: `/Users/josh/code/jeeves/data/ripplez-1249-write-once/s6-gaps-final.log` (whole `tests/fm-review-proof.test.sh` and the runner's fix-check cases pass; shellcheck's one note fixed after).
- [x] G13. The final check now prints its clear verdict too (`bin/fm-pr-merge.sh`: "task <id>'s reviews and fixes are proven:" and the table), and `test_merge_shows_fixed_accepted_or_blocked` asserts at the successful merge, from that command's own output, R2.1 Accepted whole, R2.2 Accepted in part with the rest Fixed by check 4 at the merged head, R2.3 Fixed by check 4 at that head, and `FINDINGS: clear`.
- [x] G14. A real gap: the final check took a fix-check link's `status` on trust. `fm_review_findings_verdict` now judges the reviewer's independence again from the builder's own records (`_fm_rp_independent`). The test plants, at the current head, check 3's pass with a link whose status says not-independent, one on the builder's own harness and model, one whose reviewer is the build task, and one that judged another text of R2.3; the real command refuses each, naming check 9, and the last leaves only R2.3 Blocked ("its text changed since the fix check judged it").
- [x] G15. A real gap: a ruling whose saved answer no longer accepted one of its findings still counted for the rest silently. `_fm_rp_ruling_verify` now refuses the whole ruling, naming each finding and why. Through the real command: the ruling record removed, a ruling of another scope (R2.1 "only the summary"), and answers with no risk, no follow-up, and an http follow-up (each with a ruling whose sums match, as a deliberate rewrite of both would) each leave R2.1 Blocked and name the cause.
- [x] G16. Through the real command: a reply from architect-widgets to a question the builder asked, with a ruling whose sums all match, is refused naming the asker; an architect's answer saved with no ruling counts for nothing; approval text in the pull request body, a comment from architect-widgets, an empty commit's message, a file in the local copy and a state file all leave every finding Blocked and the forge call unrun.
- [x] G17. After the second failure every finding (R2.1, R2.2, R2.3) is Blocked with the stop as its reason and the refusal names the escalation; once the architect's ruling applies, each finding still Blocked says "2 fix check(s) of review round 2 failed before" (a new clause on Blocked lines while failures stand and the build is not stopped).
- [x] G18. The granted check's prompt lists R2.2 with "Out of scope here: the log line format, which is deferred to ..., by the architect. Judge only the rest", and its proof records R2.2 FIXED with that part. New `test_unverified_exception_is_not_proof`: a #112 ruling file excusing R2.1 whole, or in part, and a check that then passes leave R2.1 Blocked at the real command ("excused by a ruling that is not the architect's verified answer" / "passed it with the part ... taken out by a ruling that is not the architect's verified answer") and R2.2 Fixed.
- [x] G19. The stale answer and the rewritten finding now go through the real command too (refused: "answer-4217 no longer matches its sha256", and the round record naming the rewritten checklist's sum), and three more hand resets go through it: `required=0`, the record removed, and a hold whose kept values say pass; each leaves every finding Blocked.
  G13-G19 log: `/Users/josh/code/jeeves/data/ripplez-1249-write-once/s7-gaps3.log` (both cases pass with every code change in place; `s7-gaps1.log` and `s7-gaps2.log` failed on two wrong test strings, fixed). Commit 90bdd486.

## Merge bar for work in flight (firstmate, 24 Dec, 07:09 UTC)

It replaces the review and restart steps in these instructions and rulings.
A finding blocks the merge only if, in ordinary use, the change would lose or wrongly rewrite stored data, leak a secret, act as Josh or spend unasked, do the wrong thing as root, take a live app down or hang it, show a check green that did not run or failed, or plainly not do its main job.
Everything else (rare races, malformed input nothing sends, wording, missing proof runs, stricter tests) goes on a "Follow-up" list in the pull request description, not into code.
So: finish the main job, run the tests for what was touched once, open the pull request with its follow-up list, and append the done line; one review by this bar follows, then the merge.
Josh's order of the same night also stands: no whole test files, timing, baseline or old-version comparison runs, or repeat runs; only the tests for what a change touches, once; the pull request lists plainly what was not run.

## What exists today (main at 4a798185, traced in session 1)

- A review worker is a fresh ship or scout whose brief carries `Review of: <task id or PR URL>`.
  `bin/fm-spawn.sh` (around 5063-5080) resolves it into `review_of=` and `review_of_task=` in the reviewer's meta, and on a fresh launch only (around 9848-9860) writes one `review.started` ledger record with `of`, `pr` and `round`, but no head, no reviewer profile and no attempt id.
  The review-turns trial reads `review_of` until 3 January, so its meaning must not change ("Preserve review-of").
- The handover is `bin/fm-session-runner.sh review <task-id> <findings-file> [--spec] [--area]` (`fm_session_runner_review`, `bin/fm-session-runner-lib.sh` 3351-3570).
  It refuses a task that is neither a run nor a spec build, so a small build without a session plan gets no recorded round.
  It has no hold, no link, no inbox delivery and no head on any findings record; the only head it writes is `base=` in the fix-check record.
- Main's handover writes, in order (each unchecked unless said):
  W0 the session-runner lock (checked);
  W1 `fm_session_runner_close` when a session is open: W1a `empty_sessions=` in `state/<id>.session-runner`, W1b one appended row in `data/<id>/sessions.jsonl`, W1c `open=0 tokens= idle_streak= tip= gaps=`, W1d ledger `build.progress`;
  W2 `outcome=finished reason= review_pending=0`;
  W3 `fm-moves.sh level --review` rewriting `state/moves.json` (checked, but after W1-W2);
  W4 quick-check gaps recorded into `data/<id>/standing.jsonl` and each quick-check JSON rewritten `recorded=true`;
  W5 ticked gaps resolved in `standing.jsonl` in place;
  W6-W8 round two's other findings filed as `bug` issues (`gh-axi issue create`, checked) with receipts appended to `review-<n>-filed.tsv`;
  W9 `data/<id>/review-<n>.md` truncated and written (the checklist);
  W10 `rm state/<id>.fix-check-one` (round two);
  W11 `fm_fix_check_require`: `state/<id>.fix-check-one` created for round one, then `required=1 round= by_hand= base=<local branch tip> state=due ...` in the selected record;
  W12 each open gap resolved in place as "became a finding of review round <n>";
  W13 ledger `review.findings {round,to_fix,filed,partial}` and its fold files;
  W14 the run record's round, phase and outcome lines, the report, and the `fm:run` wait clear.
  Every kv write goes through `_fm_sr_kv_write` (temp file, then `mv`), which keeps keys it is not given.
- The merge check (`bin/fm-pr-merge.sh` 744-768) reads only `state/<id>.fix-check` (else `fix-check-one`): a missing file or no `required=1` skips the gate; `state=stopped` refuses; any `state` other than `pass`, or an invalid `pass_head`, refuses; otherwise `pass_head` pins the forge's head.
  It never reads the ledger, the review files, `fix-ruling`, or any link, so a hand-set `state=pass` merges.
  The forge judges mergeability; there is no stale-head exception, and `git merge-tree` appears only in the fix check's own diff (`_fm_fc_own_diff`).
- `fix-ruling` (#112, `bin/fm-session-runner.sh` 238-242, `fm_fix_check_rule`) takes a local ruling file, splits each line on `|` after turning tabs and carriage returns into spaces and trimming every field, and writes `data/<id>/fix-ruling` as `round=`, `base=`, `ruling=`, then `entry=<id>\t<deferred|settled>\t<ref>\t<part>\t<reason>` lines.
  Only the fix check reads it, to excuse findings; the merge never reads it, and nothing checks who wrote it.
- A second failed fix check sets `state=stopped` and runs `<board> tell --to architect-<repo> <note> --id fixcheck-<id>` with its output thrown away; only a failed send wakes firstmate.
- The fleet ledger is opt-in (`config/fleet-ledger`); `_fm_sr_ledger` and the spawn's ledger call both ignore failures.
- Existing tests that cover these paths: `tests/fm-session-runner.test.sh` (`test_review_rounds`, `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_reads_the_builds_own_diff`, `test_fix_check_ruling_stays_with_its_round`, `test_ledger_records_quick_checks_and_review_rounds`, `test_light_critical_fix_is_checked_after_round_one`), `tests/fm-pr-merge.test.sh` (`test_fix_check_gates_the_merge`, `test_fix_check_claims_one_attempt`, `test_invalid_fix_check_answers_keep_merge_closed`, `test_github_behind_update_keeps_expected_head_pin`), `tests/fm-review-level.test.sh`, `tests/fm-fleet-ledger.test.sh` (`test_review_worker_takes_the_spec_of_what_it_reviews`).
- `test_round_two_fix_check` waits at most 100 x 0.1 seconds for a detached check (`wait_fix_state`), which is how it read "running" for "pass" once under load at 90914767.
- PR 135's interruption sweep killed the handover's process group from a DEBUG trap; its log stops partway with no RESULT line, because a kill that reaches the test's own group, or a job cut short, leaves nothing saying the sweep finished.

## Plan

### Shared decisions (all items)

- One owner: a new sourced library `bin/fm-review-proof-lib.sh` owns the proof files, their publish and read, the link, and the verdict (Fixed, Accepted, Blocked).
  Its header states the record formats once; `docs/configuration.md` "Review rounds" gives the operator view and points at the header; `docs/fleet-ledger.md` names the new ledger members.
  `bin/fm-fix-check-lib.sh` keeps the check and its kv record; `bin/fm-pr-merge.sh`, the handover, `fm-spawn.sh` and a new read-only `bin/fm-session-runner.sh proof <task-id>` all call the same verdict.
  Reason: four callers must reach one verdict, so it is stated once.
- One rule for every proof (the spec's).
  A proof is a file named by what it proves, under `data/<task>/`: `link-<attempt>`, `relink-<attempt>`, `launchfail-<attempt>`, `profile-<attempt>-<gen>`, `findings-<attempt>`, `round-<n>`, `check-<n>`, `escalation-<round>-<k>`, `asked-<round>-<k>`, `answer-<question>`, `ruling-<question>`.
  A link whose builder is not known (missing or ambiguous) lives in the home-wide `data/review-proof/unlinked-<attempt>`, because no builder folder can hold it; the merge check of a pull request reads every one naming its URL or its task.
  The body is one line of JSON written by `jq -c`, with `v`, `kind` and the fields below; the second and last line is `sha256=<hex>` over the first line and its newline.
  The Bridge's answer `answer-<question>` is the one exception: it is the Bridge's bytes exactly as fetched, and its sha256 is held in the `ruling-<question>` proof.
- Publish: the body is built in a temp file in the same folder (`.<name>.tmp.<pid>`), then published with `ln <temp> <final>`, which is one atomic step that refuses when `<final>` exists, and the temp name is removed.
  Reason: rename with a no-replace flag (`renameat2`, `renamex_np`) cannot be reached from bash on both macOS and Linux; `link(2)` gives the same guarantee the spec asks of the rename (the name appears whole, at once, and never replaces a file), and a temp name left by a cut is ignored by every reader and removed by the next publish in that folder.
  This is how the build reads "one atomic rename that refuses if the file already exists"; it is named in the PR for the reviewer.
  A publish that finds the name taken compares bytes: identical is "already published", different refuses naming both sums.
- Read once: `fm_proof_read <file>` reads the whole file into one shell variable once (`$(cat; printf x)`, so trailing bytes are kept), checks the `sha256=` line against the bytes before it, and every later use parses that variable, never the file again.
  Missing, unreadable, a bad or absent sum, a second `sha256=` line, a body that is not one JSON object, or a `kind`, task, round, head or link other than the reader expects is Blocked with the reason, naming both values when two disagree.
  Test seam: with `FM_TEST_SEAM=1`, `FM_PROOF_SEAM_AFTER_READ=<command>` runs right after each read, so a test can change the file between the read and its use (rows 3-F1.2, 3-F1.3, 2-F1.3).
- Holds for the version before.
  Main refuses the merge while `state/<id>.fix-check` says `required=1` and a `state` other than `pass`.
  A hold sets `required=1`, `state=error`, `reason=<why>` there and adds `hold=<token> [<token>...]`, keeping the record's own values as `held_required=`, `held_state=` and `held_reason=`; tokens are `link:<attempt>` (a review launched, findings not handed over), `round:<n>` (a handover under way) and `verdict` (the merge check found a pass main would take).
  Lifting removes one token in one `_fm_sr_kv_write` replacement, and when none is left restores the held values (or writes the fix check's requirement, for a handover's last write).
  `fm_fix_check_get` and `fm_fix_check_set` read and write through `held_*` while `hold=` stands, so a real check under a hold keeps working.
  Reason: "leave unproven merges blocked across rollback" without making the kv record a proof: this version never trusts `state=pass` alone.
- Proven means firstmate's own records and the forge agree on exactly one builder; text a builder writes (status lines, PR body, comments, commits, worktree or state files) is never read as evidence.
  The builder is the one ship task in this home whose meta `branch=` equals the PR's `headRefName` and whose project remote is the PR's repository (`gh pr view <url> --json headRefName,headRefOid,url`); a `Review of: <task id>` must name that same task.
  The spec is the builder's meta `spec=`, else the PR's closing reference; the reviewer's brief is never read for it, so a review with or without a `Spec:` line links the same.
- Distinct reviewer: a different task from the builder, and a different harness or, both models known, a different model from every model the builder was dispatched on (`data/dispatch-record.jsonl`); anything else is `not-independent`.
- The fleet ledger stays a view.
  `review.started` and `review.findings` are written once per attempt, with new members `attempt`, `kind` (`review` or `fix-check`), `head` and `link`, and an append is skipped when the ledger already holds that event for that attempt (checked under the ledger's lock), so retries and restarts add nothing.
  The merge check reads the proof files, not the ledger: the ledger is opt-in and its writes ignore failures, so it cannot be the proof.
  Where the spec says "the merge check takes every `review.started` for a round" and "the ledger read", this build reads every `link-<attempt>` file of the round, the one-file-per-attempt record of the same start; this reading is named in the PR.
- Every block is keyed to one task or one pull request URL, so unrelated builds keep merging.
- Missing or ambiguous evidence reaches the architect once: `<board command> tell --to architect-<repo> <note> --id reviewproof-<task>-<what>`, the Bridge taking an id once, with a wake carrying the note when no board command exists or the send fails.
- Proof runs only in disposable temporary homes with synthetic tasks and fake `gh`, board and reviewer programs; fixture names are neutral (`acme/webapp`, `build-1`, `review-1`).
- Tests: a new `tests/fm-review-proof.test.sh` (its subject is the new library) holds every named test below, reusing the fake forge and home fixtures of `tests/fm-pr-merge.test.sh` and `tests/fm-session-runner.test.sh`; shared helpers move to `tests/fixtures.sh` rather than being copied.
  The file runs its code under test from `FM_PROOF_BIN` (default `$ROOT/bin`), so the same tests run against main's `bin/` archived into a temp folder (`git archive 4a798185 bin`) to show each fails there; every cut check also runs main's own `bin/fm-pr-merge.sh` from that archive.
  Each test's decisive assertion is the real merge command's exit and output or the record a version-before reader sees, so a failure at main is on the finding, not on a missing command; the PR table gives the first failing assertion at main and the pass at the head.
  Tests assert behaviour through the commands, never source bytes.
- Records written by this version stay readable by main (AGENTS.md "How we work"), proved in `test_records_readable_by_version_before`, which runs main's archived merge command, `review` reader, fix check and ledger fold against records this version wrote:
  the new proof files are files main never opens;
  the fix-check record's new keys (`hold=`, `held_*`) are ignored by main's `sed -n s/^key=//p` readers and kept by its `_fm_sr_kv_write`;
  new ledger members are optional additions to version 2 records;
  `data/<id>/review-<n>.md` and `data/<id>/fix-ruling` (with its five-field `entry=` lines) are still written in main's format;
  `sessions.jsonl` and `empty_sessions` keep their formats, now written once per session id.
- Out of scope (spec "Left out"): no new review requirement, trial extension, model change, historical repair, new dashboard or `fm-review-turn-spent-count`; the rollout and live proof after merge are firstmate's.
  Other builds' files are left alone: `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh` (#1248), `bin/fm-capacity.sh` and the start queue and admission path (#1289), the alert drain and outcome store (#1269), review-request tracking (#1329).
  `bin/fm-spawn.sh` gets only the smallest change items 1 and 5 need, named in the PR.

### Every write the handover makes (new design, items 4, 2 and 5)

The handover keeps main's command and lock, refuses before any write when the build has no recorded pull request address ("no pull request address, no handover"), and then writes in this order:

1. H1, first write: the hold `round:<n>` in `state/<id>.fix-check` (`required=1`, `state=error`, `reason=handover of review round <n> under way`, `hold=`, `held_*`).
   A rerun that finds the hold for this round keeps it.
   If this write fails, nothing else is written and the command fails naming it.
2. H2, the session close, keyed by session id: one `sessions.jsonl` row and the session id added to `empty_sessions` as a set, each skipped when already present for that id; two different closes for one id stop the handover, Blocked.
3. H3, quick-check gaps recorded into `standing.jsonl` (main's `fm_standing_add` is already keyed by source and text, so a rerun adds none); no gap is resolved in place any more (main's W5 and W12 are gone): each gap's open or resolved state goes into the round record only, and readers of open gaps treat a gap a published round names as resolved.
4. H4, round two's other findings filed as `bug` issues: before each create, the forge is searched for the marker `fm-round <task> r<n> <k>` that each filed issue's body carries, and a found issue is recorded instead of filed again; receipts stay in `review-<n>-filed.tsv`.
5. H5, the checklist `data/<id>/review-<n>.md`, main's format, published write-once; a rerun that finds it identical goes on, different stops the handover naming both sums.
6. H6, one `findings-<attempt>` per review link of the round (item 5), each head copied from that link's own file read once, never from a shared or last value.
7. H7, the ledger's `review.findings` per attempt, skipped when present.
8. H8, for a build not run session by session, the one consolidated list as one message in the builder's steering inbox (`fm_task_inbox_write_idempotent`, keyed by round), so a rerun never sends it twice.
9. H9, the run record's round, phase and outcome lines and the report (main's W2 and W14), as idempotent sets.
   While a `round:<n>` hold stands with no published `round-<n>`, the runner's pass starts nothing for that build and wakes firstmate once to rerun the handover.
10. H10, the round record `data/<task>/round-<n>`: link ids of every review handed over in this round, full head (the branch tip the corrections start from), round, every finding with its text, its text's sha256 and open or resolved, the quick-check gaps with their state, each session close by session id, the filed issues and the checklist's sha256; built in a temp file in the same folder and published by one `ln`.
11. H11, last write: only when `round-<n>` exists and reads clean (sum, task, round, head, links), one kv replacement lifts `round:<n>`; with critical findings it writes the fix check's requirement (`required=1 round= base=<round head> state=due fails=0 ...`), otherwise it restores the held values.
    A rerun that finds `round-<n>` published never rebuilds it: it reads it and does only H11.
    `rm state/<id>.fix-check-one` (main's W10) moves into this same last step, after the replacement.

At each write's seam: a write that blocks (lock or timeout) or raises leaves the hold, publishes no round and fails the command naming it, and the merge is Blocked with the reason; a missing `round-<n>` is Blocked; a stale one (another head, round or link, or a bad sum) is Blocked naming both.

### Every place that reads a proof

- P1, the merge check, `bin/fm-pr-merge.sh` beside the fix-check block: `fm_review_proof_verdict` reads every `link-*`, `relink-*`, `launchfail-*`, `profile-*`, `findings-*`, `round-*`, `check-*`, `escalation-*`, `asked-*`, `ruling-*` and `answer-*` of the task, and every `data/review-proof/unlinked-*` naming its PR or task, each once.
- P2, `bin/fm-session-runner.sh proof <task-id>`: the same verdict, shown with each proof's path.
- P3, the handover's rerun: reads `round-<n>` before doing only H11.
- P4, the handover's last write: reads `round-<n>` before lifting.
- P5, the handover's findings step: reads each `link-<attempt>` of the round for its head.
- P6, the fix check's start: reads the round's critical findings and their text sums from `round-<n>`, its own `link-<attempt>`, and the rulings in force.
- P7, the fix check's "already passed at this head": reads `check-<n>`, never the kv record alone.
- P8, `fix-ruling`: reads `escalation-*` and `asked-*`, then the Bridge, and the finding text sums from `round-<n>`.
- P9, `fm-spawn.sh` relaunch of a reviewer: reads `link-<attempt>` (and `profile-*`) to continue the attempt.
- P10, the runner's pass: reads whether `round-<n>` is published while a `round:<n>` hold stands.

### 1. Link each review and fix check

Approach:
- `fm_review_link_resolve <state> <data> <review-of> <reviewer task> <harness> <model>` prints the link (builder, spec, PR, full head read from the forge at dispatch, round, reviewer profile, status `proven`, `missing`, `ambiguous` or `not-independent`, why).
  The round is one more than the builder's published `round-<n>` files.
- `bin/fm-spawn.sh`, fresh launch with a `review-of` fact: resolve and publish `link-<attempt>` (attempt = the reviewer task id) before the launch, and for a proven builder add the hold `link:<attempt>` before the launch; a link or hold that cannot be written refuses the spawn and launches nothing (row 1-F1.6, row 1-F1.4's spawn half).
  A launch that then fails publishes `launchfail-<attempt>`, and such an attempt is asked for no handover and lifts its hold.
  One plain `Review link:` line goes into the launch brief overlay naming the build, PR, full head and round, or why it could not be linked.
  `review_of=` and `review_of_task=` are written exactly as today.
  `review.started` gets `attempt`, `kind`, `head`, `link` and the reviewer's harness and model, filled from the link so it is no longer null when the builder lacked `pr=`, written once per attempt.
- Relaunch of a reviewer: continues only with a readable `link-<attempt>`; with none, unreadable, or jq missing it does not start, holds the build it names (by `review_of_task`, else the task whose `pr=` is `review_of`), wakes firstmate and tells the architect (row 2-F1.6).
  A relaunch on another harness or model publishes `profile-<attempt>-<gen>` before it starts, and stops when it cannot (row 1-F1.5's relaunch half).
- An unproven link does not refuse the launch (other work keeps moving): it publishes `data/review-proof/unlinked-<attempt>` with every candidate builder and the PR URL, holds every candidate it names, and tells the architect once.
- Recovery: `review --review <attempt>` re-proves an unlinked attempt at the handover; only a unique proven builder whose head the PR holds publishes `relink-<attempt>` in that builder's folder; anything else stays Blocked.
- Fix checks: `fm_fix_check_run` publishes `link-<builder>-fc<n>` (kind `fix-check`, builder, PR, full head from the forge, round, reviewer profile) before the reviewer runs, writes `review.started` once, and with its verdict publishes `findings-<builder>-fc<n>` and writes `review.findings` once; a not-independent profile is an error, not a check.
- The handover accepts any ship task with a recorded PR (not only runs and spec builds), so small builds without a session plan get a round, its checklist, its findings records and its ledger events.
- Merge check: every link naming this task or its PR is proven (or relinked), and every proven review link of this PR has its findings handed over; anything else is Blocked naming the attempt, the build's PR is held for main, the architect is told once, and an unrelated build in the same home still merges.

Decisions:
- Link at dispatch, never refuse the dispatch for an unproven link: the spec asks that missing evidence block the merge and reach the architect while unrelated work keeps moving.
- No new review requirement: a task with no review link and no fix-check record merges as today.

Test: `test_review_is_linked_before_it_starts`, `test_one_started_and_findings_per_attempt` and `test_unproven_links_block_only_their_build`, all in `tests/fm-review-proof.test.sh`, each described here:
- `test_review_is_linked_before_it_starts`: with and without a `Spec:` line, the link is published before the fake launcher runs and names the builder, spec, PR, full head, round and reviewer; a builder without `pr=` still links by branch.
- `test_one_started_and_findings_per_attempt`: through a failed launch and retried spawn, a relaunch and a restart, the ledger holds exactly one `review.started` and, after the handover, one `review.findings` per attempt, for a review and for a fix check.
- `test_unproven_links_block_only_their_build`: missing, ambiguous and not-independent links are Blocked visibly by the real merge command, the architect is told once (a second refusal tells nothing more), a unique proven match recovers and an ambiguous one does not, and an unrelated build in the same home merges.

Risk: concurrency (several spawns, handovers and checks publish into one folder at once; the atomic publish and the per-attempt names keep one file each).

### 2. One list, one check of the corrections, proven escalation

Approach:
- One consolidated list: the round record is the one list; a handover must name every review link of the round not yet handed over (`--review` may be given more than once), so two reviewers' reports become one list, and a review of a round already published is refused naming that round.
  A run's next session reads `review-<n>.md` as today; a build not run session by session gets the list once in its steering inbox (H8).
- Partial critical stays critical: a finding whose leading labels carry `critical:` anywhere (`partial: critical:`, `critical: partial:`, `[partial] [critical]`, any case) is critical and is written `- [ ] R<n>.<k>. critical: partial: <text>`, so both versions' `fm_fix_check_findings` see it (runner-gaps point 2).
- One check of the corrections on the new head: the check reads the round's critical findings from `round-<n>` and the diff of the corrections and affected paths (the files the findings name plus the files the corrections change) once; files changed outside those paths are listed as new scope and judged in the same check (`SCOPE: clear` or a problem that fails it); a review of the build linked after the round and not yet handed over makes the check refuse to run (widening for a required review).
  A restart reuses the attempt only with the same link and profile (row 1-F1.2) and never judges the same head twice.
- Two failed checks: the second sets `state=stopped` (no automatic retry) and publishes `escalation-<round>-<fails>` (full head and every outstanding finding with its text sha), then sends it as `<board> ask --from <roster id> --to architect-<repo> --id fixcheck-<task>-r<round>-<fails>`, retried with the same id until the Bridge takes it; the Bridge's question number and the command's output are published as `asked-<round>-<fails>`, which is the proof of delivery; a send that cannot be proven wakes firstmate with the whole text.
  The stop and the merge refusal name the escalation and whether it was delivered.
- Preserved: stricter stops (a stopped check refuses another round, `go-on` does not touch it), independent reviewers, review levels (light keeps one round) and gates.

Test: `test_one_list_per_round`, `test_partial_critical_is_checked`, `test_corrections_checked_once_per_head`, `test_two_failures_escalate_once` and `test_stops_levels_and_gates_kept`, each described here:
- `test_one_list_per_round`: three reviews of one round; naming only the latest or leaving one out is refused; the builder gets one list holding every finding, once, through a rerun.
- `test_partial_critical_is_checked`: every label order is written `critical: partial:` and is checked, with and without round one's critical findings.
- `test_corrections_checked_once_per_head`: a restart adopts its own answer and spends one attempt; new scope widens the check; a review linked later widens it; the same head is never judged twice.
- `test_two_failures_escalate_once`: the second failure stops, publishes one escalation with the outstanding list and full head, proves delivery once through a failed send and a restart, and sends nothing more.
- `test_stops_levels_and_gates_kept`: a stop outlasts a widening review, light refuses a second round given as one list, a not-independent reviewer is refused.

Risk: concurrency (a detached check, a runner pass and firstmate's command meet one record; all under the session-runner lock and the attempt's own names).

### 3. Fixed, Accepted or Blocked at the merge check

Approach:
- `fm_review_proof_verdict <state> <data> <task> <head>` prints one line per finding of the round, `<id>\tFixed|Accepted|Blocked\t<why and evidence path>`, then `VERDICT: clear|blocked`.
  - Fixed: a `check-<n>` proof whose link is proven and distinct, whose head is the PR's current head, whose findings sum and ruling sum match the round and rulings now in force, and whose answer marks that finding FIXED.
  - Accepted: Firstmate's own `ruling-<question>` proof (item 6) for that finding and scope, answering Firstmate's own delivered escalation, from the spec's architect, with reason, residual risk, owner and follow-up shown from the saved answer.
    One accepted in part is Fixed for the rest only with a passing check, and shown as both.
  - Blocked: everything else, each with its reason (no check, failed, errored, a pass at another head, a pass with no proof, a hand reset, a ruling missing a term or for another round, head or finding text, a planted ruling).
  - A clean last round (no criticals) holds for the round's linked heads; a PR head past them counts only when every commit since is a base-branch merge that `git merge-tree --write-tree` shows adds nothing of its own; an empty `diff-tree --cc` is never used.
- The merge check replaces the bare `state=pass` test with the verdict at the live head (the head still pinned with `--expected-head`), refuses on `VERDICT: blocked` printing the table, and when main would take the record as a pass adds the hold `verdict` before refusing; it lifts `verdict` only after the full verdict clears, as its last step before the forge call (row 1-F1.4's merge half).
- Exceptions never count as passes: an Accepted finding is never counted FIXED and never written into a check's answer; the excused list stays beside each answer.
- `bin/fm-session-runner.sh proof <task-id>` shows the same table (exit 0 clear, 1 blocked, 2 usage).

Decisions:
- Authority for Accepted is the chain Firstmate alone creates: its own escalation, delivered (`asked-*`), answered on the Bridge by the spec's architect (from Firstmate's own task record), saved by `fix-ruling` as `answer-*` with its sum in `ruling-*`.
  A mailbox name alone, or text in a PR, comment, commit, worktree or state file, proves nothing.
- Residual risk, carried as the Accepted record: every agent runs as one login, so a deliberate rewrite of both an answer and its recorded sums is not stopped (PR 125's F1.2 acceptance, authority comment 7978204257, follow-up #1276).

Test: `test_merge_shows_fixed_accepted_or_blocked`, described here:
- `test_merge_shows_fixed_accepted_or_blocked`, through the real `bin/fm-pr-merge.sh`: a changed head after a pass is Blocked; mixed rulings (one whole, one in part with the rest fixed, one unnamed and fixed) merge only with every line Fixed or Accepted; a repeated failure stays Blocked through a later pass; a planted ruling (a file not made by `fix-ruling`, a ruling answering another question, a ruling text in the PR body or a state file) stays Blocked; a manual reset of the record to `state=pass`, a stale ruling and an exception never stand in for a pass; `proof` shows the same lines.

Risk: data (the merge check adds a hold to Firstmate's record; a wrong hold can block a good merge, never pass a bad one).

### 4. One round record per handover

Approach: the handover writes exactly H1 to H11 above, the round record being the one place a round's findings, gaps and session closes are kept; the checklist is written once and never edited; the merge check and the version before both refuse at every cut.

The spec's check: cut after every write, including right after the gaps are resolved and while a session is still open; at each cut both main's merge command and the new one refuse; the resumed handover publishes one round, with every outstanding finding still open and each session counted once.

How the cuts are made: a DEBUG trap in every bash process of the handover (as PR 135's harness did) counts a write whenever any file in the case's state or home changed since the last count (temp names and lock folders aside), and at the stop number kills the handover's own process group, started with `perl -e 'setpgrp'`, never the test's.
The sweep runs the handover once uncut to count its writes (N), then cuts after write 1, 2, ..., N in turn; it prints `cuts: <k> of <N>` after each and `sweep complete: <N> cuts` at the end, and the test fails unless that last line is there (row "log stops partway").

Test: `test_handover_cut_after_every_write` proves the spec's check; with it, the nine row tests listed here, one per failure-table row of this part:
- Row 1-F1.4 (PR 125, 40759471): `test_hold_before_launch_and_no_pass_before_judging`: a spawn whose hold cannot be written launches nothing, the hold is in place when the fake launcher runs, and the merge check never shows `state=pass` to main's merge before the full verdict clears.
- Row 2-F1.4 (PR 125, 1076be25): `test_last_write_needs_the_checked_round`: with every link handed over but `round-<n>` missing or with a bad sum, the hold stays and both merge commands refuse.
- Row 3-F1.4 (PR 125, b3ab34b9): `test_no_pr_address_no_handover`: a build with no recorded PR address is refused before any write, and any hold stands.
- Row 4-F1.3 (PR 129, ede40de4): `test_failed_write_keeps_the_hold`: each write made to fail in turn (read-only folder, a failing `jq`, a taken lock) fails the command, leaves the hold and publishes no round.
- Row 5-F1.3 (PR 129, cf4ae189): `test_hold_is_the_first_write`: cut after the first write, main's merge command refuses, and no findings record exists before the hold.
- Row 6-1a (PR 135, 90914767): `test_rerun_keeps_every_open_finding`: cut after the gaps step, a rerun with the same findings publishes the round with the gap's finding still open and the builder told once.
- Row 6-1b (PR 135, 90914767): `test_session_close_counts_once`: cut after each close write, the session is counted once in `empty_sessions` and has one row in `sessions.jsonl`; two different closes for one id are Blocked.
- Row unknown-1 (`test_round_two_fix_check` read "running"): `test_fix_check_wait_outlasts_a_slow_check`: a fake reviewer that takes 15 seconds; the test waits for the check's own process to end (with the check's own time limit as the deadline) and reads a final state, and `wait_fix_state` in `tests/fm-session-runner.test.sh` is changed the same way.
- Row unknown-2 (log stops partway): `test_cut_sweep_reports_every_cut`: the sweep's last line is required, and a cut never kills the test.
- The spec's check: `test_handover_cut_after_every_write`, for three builds (a clean round, a round with a critical finding and an open quick-check gap, and a session-by-session build with a session still open).

Risk: data (a lost or doubled finding or session close is silent; the round record and its sum make either visible).

### 5. Every link is checked, not one

Approach: for a round, the merge check reads every `link-*` of that round and needs exactly one `findings-<attempt>` per link, carrying that link's id and full head; each record's head is written from its own link (H6).
At the seam: a link or findings read that blocks or raises is Blocked; more findings records than links, or fewer, is Blocked; a missing, wrong or earlier-commit head on any one record is Blocked, naming the link and both heads (an earlier commit is a head the link's head descends from).
Only links naming this PR count, so a queued or externally merged earlier PR's reviews never block its successor.

The spec's check: two and three clean reviews handed over together, with the first, middle and last record's head in turn missing, wrong and from an earlier commit, made both by the ordinary commands and by hand; also the single-review and fix-check cases that pass today.

Test: `test_every_link_has_one_findings_record` proves the spec's check; with it, the nine row tests listed here, one per failure-table row of this part:
- Row 1-F1.5 (PR 125, 40759471): `test_merge_only_history_is_judged_by_its_tree`: a merge of another branch, or a base merge that edits, after a clean round is Blocked; a pure base merge counts; a relaunch on a new profile that cannot record it does not start.
- Row 1-F1.6: `test_unwritable_link_launches_nothing`: a review whose link cannot be published launches nothing, and a reviewer with no link of its own never counts as linked.
- Row 2-F1.5 (PR 125, 1076be25): `test_clean_round_without_a_head_is_blocked`.
- Row 2-F1.6: `test_relaunch_without_its_link_does_not_start`: no link, an unreadable link, and jq unavailable to the relaunch (a `PATH` with a `jq` that fails) each refuse, hold the build and tell the architect.
- Row 3-F1.5 (PR 125, b3ab34b9): `test_empty_diff_tree_is_not_a_clean_merge`: a base merge whose result matches one parent but drops reviewed changes is Blocked by `git merge-tree`.
- Row 4-F1.4 (PR 129, ede40de4): `test_earlier_pull_request_reviews_do_not_block_its_successor`.
- Row 5-F1.4 (PR 129, cf4ae189): `test_findings_head_must_equal_link_head`: a fix check and a clean round whose findings head differs from the link head are Blocked naming both.
- Row 6-2a (PR 135, 90914767): `test_grouped_review_checks_every_head`.
- Row 6-2b (PR 135, 90914767): `test_each_findings_head_comes_from_its_own_link`: one review linked before a harmless commit and one after, handed over together by the ordinary command, get their own heads.
- The spec's check: `test_every_link_has_one_findings_record`.

Risk: concurrency (several reviews of one round are handed over together; each record's head comes only from its own link).

### 6. Approval terms are never copied

Approach:
- `bin/fm-bridge-chat.py question <number>` prints the Bridge's record of one question exactly as the Bridge sent it (raw response bytes, not re-serialized), or fails; it reads only.
- `fix-ruling <task-id>` (no file): reads the answer to the latest delivered escalation (`asked-*`) from the Bridge once, with a time limit; publishes `answer-<question>` as those bytes; checks once, from those bytes in memory, that the question is Firstmate's own escalation (asked by this home's roster id, naming the escalation id, the full head and every outstanding finding), put to and answered by the spec's architect, and that each accepted finding has an `ACCEPT <id>` or `ACCEPT <id> PART: <the part>` line and no other line naming it; then publishes `ruling-<question>` with the answer's sha256, each accepted finding's id, part, its text sha256 from `round-<n>`, and the escalation's head.
  The four terms are not stored in `ruling-*`: each time they are shown they are read by `jq` from the saved answer's reply body, the term being every byte after its label (`Reason: `, `Risk: `, `Owner: `, `Follow-up: `) up to the line feed, with nothing trimmed.
  A term that is empty or holds a tab, line feed, carriage return, U+0000-U+001F, U+007F-U+009F, U+2028 or U+2029 is refused, naming the term and the character, and nothing is stored.
  For rollback, `data/<id>/fix-ruling` is still written in main's format with its `entry=` lines; this version never reads terms from it.
  `fix-ruling <task-id> <ruling-file>` keeps #112's behaviour (it narrows the check) and never makes a finding Accepted.
- At the seam: a Bridge read that blocks, times out or raises, or a missing answer, records no ruling and the finding stays Blocked; at the merge check, a saved answer whose sum no longer matches, a finding text whose sum no longer matches the round, or an escalation head that no longer matches the ruling's is Blocked.

Decisions:
- The head an approval is tied to is the head its escalation named, because the corrections after a ruling move the PR's head and the rest is judged Fixed at the new head by the one further check.
- A term's label includes the one space after its colon; every byte after it is the term, so "leading and trailing spaces stay" is exact.

The spec's check: the 268 cases (67 characters in each of four terms) and CRLF in all four terms, plus leading and trailing spaces, each shown at exactly the answer's byte count.

Test: `test_approval_terms_every_control_character` proves the spec's check; with it, the eleven row tests listed here, one per failure-table row of this part:
- Row 1-F1.1 (PR 125, 40759471): `test_only_accept_lines_approve`: a mention, a rejection, a part where the ruling needs the whole, and an accept taken back each accept nothing.
- Row 1-F1.2: `test_restarted_check_binds_its_profile`: a check cut after its answer is taken up only on the same link and profile; on another profile it is a new attempt.
- Row 1-F1.3: `test_pass_without_scope_is_blocked`: a pass whose proof lacks the findings or ruling sum, or whose findings or ruling changed since, is Blocked.
- Row 2-F1.1 (PR 125, 1076be25): `test_ruling_question_is_the_escalation`: an answer to another question, a question asked by the builder, and one holding another head or list are refused.
- Row 2-F1.2: `test_answer_or_its_sum_alone_changed_is_blocked`: replacing the saved answer, or the ruling's sum, alone is Blocked; the both-together rewrite is the Accepted residual risk and is not claimed fixed.
- Row 2-F1.3: `test_check_hashes_what_it_judged`: the findings changed after the check read them leave the check bound to what it read, and the merge refuses.
- Row 3-F1.1 (PR 125, b3ab34b9): `test_approval_is_tied_to_its_finding_text`: a rewritten finding does not inherit the approval.
- Row 3-F1.2: `test_saved_answer_is_read_once`: replacing the answer after its read (seam) changes nothing the verdict uses.
- Row 3-F1.3: `test_ruling_is_read_once`: a withdrawal written after the ruling's read never turns a partial pass into Fixed.
- Row 5-F1.5 (PR 129, cf4ae189): `test_tab_in_a_term_is_refused`.
- Row 6-3 (PR 135, 90914767): `test_term_bytes_are_kept_exactly`: `Reason: moved to its own spec` with two trailing spaces (23 bytes after the label) is shown at 23 bytes.
- The spec's check: `test_approval_terms_every_control_character`.

Risk: data (a term changed or trimmed would misstate the architect's decision).

### Session order

- Session 3 built item 1, with the proof library (publish, read, hold) every later item uses.
- The remaining items follow in the order firstmate's notes name; the natural order is 5 (it reuses item 1's links and findings records), 4, 2, 6, 3, then the Definition of done.
Each session runs only the tests it changes, on Stojack through `bin/fm-offload.sh`, one at a time, when its one-minute load is under 24, with `BASH_VERSION` printed first, and nothing still running between 07:15 and 08:30 UTC on 24 December.

### Before the pull request

- Merge main into the branch, then run once at the final head every test file added or changed, and `bin/fm-lint.sh` in four parts; list lint findings in files identical to main without fixing them.
- Run `test_round_two_fix_check` five times at the final head; a log without its RESULT line is not a pass.
- Run every row's test against main's archived `bin/` and record the first failing assertion for the PR table.
- The PR links https://github.com/jjtylr/firstmate/pull/125, https://github.com/jjtylr/firstmate/pull/129 and https://github.com/jjtylr/firstmate/pull/135 and their six failed checks, names the `bin/fm-spawn.sh` change, carries an `## Accepted` heading with PR 125's F1.2 acceptance word for word (authority issue comment 7978204257, scope, reason, remaining risk, owner firstmate, follow-up #1276), says where the evidence for the next ten qualifying builds is kept and that its merge commit is their cutoff, and says `Closes jjtylr/ripplez#1249`.
- After the PR there is one full independent review, one consolidated list and one fix check of every row, and nothing after that.

## Sessions

- Session 1 (plan): read the spec, the ruling, the six failed checks and main's code; wrote this plan.
  No code changed.
- Session 2 (plan): the runner reads an item's test only from a `Test:` line with text on that line, and items 1 to 6 had none, so each item now opens its tests with one naming them.
  The 29 failure-table rows are covered as 9 under item 4, 9 under item 5 and 11 under item 6.
  No code changed.
- Session 3 (item 1, claude-opus-5-5): built item 1; its three tests pass at 3c178d22 and each fails at main 4a798185 on its first link assertion (logs `/Users/josh/code/jeeves/data/ripplez-1249-write-once/s3-main-vs-head.log` and `s3-final.log`).
  `tests/fm-fleet-ledger.test.sh` passes whole with the change (`s3-ledger.log`); shellcheck is clean on every changed file.

- Session 4 (item 2, claude-opus-5-5): built item 2; its five tests pass at 6e28d08d and each fails at main 4a798185 (logs `/Users/josh/code/jeeves/data/ripplez-1249-write-once/s4-run1.log`, `s4-run2.log`, `s4-regress.log`, `s4-sr.log`).
  Item 1's three tests, `tests/fm-pr-merge.test.sh`'s three fix-check cases, `tests/fm-review-level.test.sh` whole, and `tests/fm-session-runner.test.sh`'s review and fix-check cases pass with the change.
  Shellcheck is clean on every changed bin file but for two SC2034 warnings in `bin/fm-pr-merge.sh` (`MERGE_TRUST_SETTING`), which main has too.

- Session 6 (gaps G7-G12 and item 4, claude-opus-5-5): closed item 2's six gaps (b8897d3c; two were real code gaps: each review's own findings in the one list, and a late review that could never be handed over now widens its round) and built item 4 (see "Item 4 as built so far").
  Lint is to leave `tests/fm-progress-sweep.test.sh` out on every Mac, take its file list from `data/tools/lint-list.py`, run with `FM_LINT_JOBS=1`, and every Stojack job goes through `data/tools/stojack-turn.sh` (firstmate's steers, session 6).

- Session 7 (gaps G13-G19 and item 4, claude-opus-5-5): closed item 3's seven gaps (90bdd486; two were real code gaps: the final check trusted a fix-check link's own word on independence, and a ruling whose saved answer no longer backed one of its findings still counted for the rest) and made item 4 pass its check (no code change was needed for item 4; the fixes of 2f6c7aaa held).
  Recorded the architect's ruling on the two unknown rows (question 43255), the night's test-run order and the merge bar.
  Under the merge bar it then opened the pull request (direct-PR) with items 5 and 6 unticked: their code is in place from items 1 and 3 (one findings record per link with its own head; the answer saved byte for byte, terms read untrimmed, control characters refused), but the spec's checks and their 20 row tests are on the PR's Follow-up list, with the two unknown rows' rework under ruling 43255, `test_records_readable_by_version_before`, and the double-filed issue on a cut. The PR body lists what was not run (no whole file, no lint, no fails-at-main run for item 4's rows, not the five runs of `test_round_two_fix_check`).
  Last checks before it: `test_merge_shows_fixed_accepted_or_blocked`, `test_hold_is_the_first_write` and `test_cut_sweep_reports_every_cut` after the shellcheck fixes, and shellcheck on every changed file (`/Users/josh/code/jeeves/data/ripplez-1249-write-once/s7-sc.log`, `s7-fix2.log`); the only finding left in changed files is main's own SC2034 in `bin/fm-pr-merge.sh`.

- Session 5 (gaps G1-G6 and item 3, claude-opus-5-5): closed item 1's six quick-check gaps (two were real code gaps: a cut handover's findings left unsettled, and recovery taking the wrong head) and built item 3.
  `tests/fm-review-proof.test.sh` passes whole (9 cases) at the session's head (`/Users/josh/code/jeeves/data/ripplez-1249-write-once/s5-final.log`); `test_merge_shows_fixed_accepted_or_blocked` and item 1's three tests fail at main 4a798185 (`s5-main.log`: item 3's first failure there is "a hand reset to state=pass merged").
  Also passing with the change: `tests/fm-pr-merge.test.sh` fix-check cases and the behind-update head pin, `tests/fm-review-level.test.sh` whole, `tests/fm-bridge-chat.test.sh` whole, and `tests/fm-session-runner.test.sh` review, fix-check, limits-wait and ledger cases in file order (`s5-regress3.log`, `s5-regress4.log`, `s5-sr.log`).
  Shellcheck is clean on every changed file but for main's own SC2034 in `bin/fm-pr-merge.sh`.

## Item 4 as built (session 6, passing in session 7)

What it does (`bin/fm-session-runner-lib.sh` "ONE ROUND RECORD PER HANDOVER", `bin/fm-review-proof-lib.sh` same heading):
- Every check and refusal comes before the first write; a build with no pull request address (record `pr=`, else the latest done line's address) is refused there.
- H1 is the hold `round:<n>`; H2 the open session's close, once per session id (a row already recorded for the id is not added again; a different close for the id is refused, naming both), and `empty_sessions` as a set; the level noted for review (`fm-moves.sh level --review`, moved after the hold); H3 recovery, settling, gaps recorded (a failure now fails the handover); H4 bugs filed; H5 the checklist written once (`fm_proof_publish_raw`); H6-H7 findings records and ledger, once each (the no-link ledger record now carries `--attempt <id>-round-<n>`); H8 the inbox list once; H9 the run record's sets; H10 the round record `round-<n>`; H11 `_fm_sr_review_last`: reads the round once and checks it (sum, kind, task, round, pull request, checklist bytes, each listed review's findings round), mirrors its gaps into the standing record, drops round one's check in round two, writes the fix check it asks for under the hold, and lifts the hold as the very last write.
- A rerun resumes a held round (`_fm_sr_round_held`), skipping the done-line checks and the naming check, closing a session a cut left open; when `round-<n>` is published it only does H11.
- The merge check (`fm_review_rounds_verdict`, run first in `fm_review_merge_gate` and by `proof`) blocks while `round:<n>` stands, naming whether the round is published, and blocks any round record that does not read clean; the architect is told once.
- A fix-check record that only a hold created is removed when the last hold lifts, so the version before never reads a round-one check as round two's (`tests/fm-review-level.test.sh` test_a_round_one_check_is_not_seen_by_the_version_before).

Tests (all in `tests/fm-review-proof.test.sh`): `test_handover_cut_after_every_write` (three builds: clean with a linked review, a critical finding with an open gap, a run with its session open), and the nine row tests `test_hold_before_launch_and_no_pass_before_judging`, `test_last_write_needs_the_checked_round`, `test_no_pr_address_no_handover`, `test_failed_write_keeps_the_hold`, `test_hold_is_the_first_write`, `test_rerun_keeps_every_open_finding`, `test_session_close_counts_once`, `test_fix_check_wait_outlasts_a_slow_check`, `test_cut_sweep_reports_every_cut`.
The cut sweep (`tests/fixtures/fm-cut-trap.sh`, loaded through `BASH_ENV` into every bash process of the handover) counts a write whenever any file under the case's state or home changes (temp files and lock folders aside) and at the stop number kills the handover's own process group (started by `perl setpgrp`), never the test's; at each cut main's `bin/fm-pr-merge.sh` (a checkout named by `FM_PROOF_MAIN_ROOT`) and this version's both refuse, and the resumed handover publishes the uncut run's round record byte for byte (but its message).

Passing so far on Stojack (`/Users/josh/code/jeeves/data/ripplez-1249-write-once/s6-i4a.log`, `s6-i4b.log`, `s6-i4c.log`): `test_no_pr_address_no_handover`, `test_hold_is_the_first_write`, `test_failed_write_keeps_the_hold`, `test_last_write_needs_the_checked_round`, `test_hold_before_launch_and_no_pass_before_judging`, `test_fix_check_wait_outlasts_a_slow_check`, `test_cut_sweep_reports_every_cut`.
Also passing with the change (`s6-i4e.log`, at 7f708dbe): `tests/fm-pr-merge.test.sh`'s fix-check cases and `tests/fm-review-level.test.sh` whole; `tests/fm-review-proof.test.sh` passed up to `test_rerun_keeps_every_open_finding`.
What the last runs found, each fixed after (2f6c7aaa), none yet run again:
- `s6-i4d.log`: item 1's cut-handover case gave other findings on its rerun (now the same findings, as a resumed round must); the spec-link case's last done line carried no address (now the latest done line with one is read); the review-level rollback case found a fix-check file the hold had created (now removed when the last hold lifts).
- `s6-i4e.log`: the gap sweep found the hold's lift took two writes when the record ended empty (rewrite, then remove), so the cut between them was after the lift; the lift is now one write (the remove alone). `test_light_critical_fix_is_checked_after_round_one` rewinds a build by hand and left its round record, so the next handover resumed it; the test now removes it with the checklist.
Next session: run `/Users/josh/code/jeeves/data/ripplez-1249-write-once/s6-i4d.sh` once through `data/tools/stojack-turn.sh` (about 35 minutes: the whole `tests/fm-review-proof.test.sh` with its five sweeps, the runner's review cases, the merge fix-check cases, `tests/fm-review-level.test.sh`); item 4 passes when every line is ok. Stojack refused three starts for memory pressure, and the next could not finish before the 07:15 UTC quiet time.

Ruling on the two unknown rows (architect, question 43255, 24 Dec): `/Users/josh/code/jeeves/data/ripplez-1249-write-once/ruling-43299.md`, followed word for word.
Neither row is an exception: each row's test must run main's own test harness and fail there, then the new head's harness and pass; a copy of main's code inside the new test does not count, and bin/ is not changed to make the fault appear.
Open work, before the pull request opens (in the session owning these tests, or as the last work before the PR):
- [ ] Row unknown-1: rework `test_fix_check_wait_outlasts_a_slow_check` to slow the detached check past main's 10 s wait (a slow shim on its path or a test delay hook, never bin/) and run main's own `test_round_two_fix_check` and its wait (it must read running and fail), then the new head's (it must wait and pass) on the same slowed check. Wait variants: ends only on pass/fail or its own deadline; deadline while running fails naming "still running" and the time waited; a status read that blocks or raises fails with the reason; a missing record fails; a stale record (another head, round or link) fails naming both; each run logs its wait time.
- [ ] Row unknown-2: rework `test_cut_sweep_reports_every_cut` to run main's own interruption test with a cut whose kill reaches the test process, showing the log stop with no RESULT line; at the new head every cut reports, each with its own RESULT line, plus one final RESULT. Kill variants: only the process group recorded at the handover's start, never a name match; the test's own process is never in it and is checked alive after each kill; a failed kill, a target already gone, or a recorded id now another process's reports that cut failed with the reason, never skipped; a cut without its RESULT line or a log without the final RESULT is a failure.
- [ ] Keep or add the bin/ guard test: the merge check and the handover treat a fix check that is running, missing or stale as Blocked (a guard, not a row).
- [ ] PR body: the failure table with both rows' records and each row's cause line ("cause in the test harness, builder finding, not yet reviewed", with links to its test and to question 43255), the whole ruling under the table, and the F1.2 Accepted record word for word.
- If either test cannot be made to fail against main's own harness: stop with needs-decision on that point; no workaround.
Proof still required: five complete runs of `test_round_two_fix_check` at the new head, each with the rest of the suite running at the same time and each logging its wait, and one complete run of the interruption test with every cut reported.

Session 7 result: item 4 passes its check, each test once on Stojack with main 4a798185 checked out for its merge command (`/Users/josh/code/jeeves/data/ripplez-1249-write-once/s7-i4.log`, `s7-sr.log`): its ten tests, among them `test_handover_cut_after_every_write` (clean: 7 cuts, gap: 16 cuts, run: 10 cuts, each sweep complete; at every cut both main's and this version's merge command refused and the resumed handover published the uncut round), the two item-1 cases the last fixes touched, `tests/fm-pr-merge.test.sh`'s three fix-check cases, `tests/fm-review-level.test.sh` test_a_round_one_check_is_not_seen_by_the_version_before, and `tests/fm-session-runner.test.sh` test_review_rounds and test_light_critical_fix_is_checked_after_round_one.
No whole test file was run (Josh's order of 24 Dec); the run that would have run some was stopped.

Known limit: a cut between a bug issue's creation and its receipt line files that issue twice on the rerun (the plan's forge search by marker is not built).
Rows unknown-1 and unknown-2 were faults in the tests' own waiting and cutting, not in `bin/`; their tests show the old wait reading "running" and the sweep's every cut reported, but they cannot fail at main on a `bin/` fault, which the Definition of done must put to the architect.

Records and the version before: `round-<n>` is a file main never opens; `review-<n>.md`, `sessions.jsonl`, `standing.jsonl` and `empty_sessions` keep main's formats; the hold is main's `required=1 state=error` with the `hold=` and `held_*` keys main ignores.

## Item 3 as built (session 5)

What it does:
- The merge check (`bin/fm-pr-merge.sh`, through `fm_review_merge_gate`) now also prints THE FINDINGS VERDICT (`fm_review_findings_verdict` in `bin/fm-review-proof-lib.sh`): one line per critical finding of the round in force, `<id>\tFixed|Accepted|Blocked\t<why and the proof>`, then `FINDINGS: clear|blocked`; one Blocked refuses, holds the build with `verdict` for the version before, and the fix-check record's own explanation (due, stopped with its escalation, passed at another head) still follows.
  The gate runs for any build with a review round, review proof, fix-check record or hold.
- Fixed: a fix check's `findings-<id>-fc<n>` proof, read once, with verdict pass, at the forge's current head, for the round, whose own link is a proven independent fix check of this build and PR at that head, whose `results` judged this finding's text (its sha256 now) FIXED, and whose `ruling_sha256` is the sum of the `fix-ruling` in force now.
  The fix check records those: `results` ({id, text sha256, FIXED / not fixed / excused, part taken out}) and `ruling_sha256` (`_fm_fc_proof_findings`), and reads the ruling file once (`_fm_fc_ruling` prints its sum first).
- Accepted: a `ruling-<n>` proof that `bin/fm-session-runner.sh fix-ruling <task-id>` (no file) made from the architect's own answer, still verifying at the merge (`_fm_rp_ruling_verify`): the escalation and its delivery read clean and match the ruling's sums, the question number is the delivered one, the head is the escalation's, the saved `answer-<n>` (the Bridge's bytes, read once) matches its sum, and the answer, judged again (`_fm_rp_answer_judge`), still accepts that finding with the same scope; the finding's text sum is still the one escalated.
  The four terms are shown from the saved answer each time, never copied into the ruling; one accepted in part is Accepted only once a passing check judged the rest FIXED with that part taken out.
- `fix-ruling <task-id>` reads question `<n>` of the latest delivered escalation from the Bridge with the new read-only `bin/fm-bridge-chat.py question <n>` (raw response bytes on stdout, refused unless it is that question), saves it write-once as `answer-<n>` (`fm_proof_publish_raw`, `ln`), and publishes `ruling-<n>`; it also writes `data/<id>/fix-ruling` in main's format (five-field `entry=` lines, the reason as written) and grants one more check as any new ruling does (`_fm_fc_rule_store`, split out of `fm_fix_check_rule`).
- Blocked: everything else, with its reason (no check, a failed check, a pass at another head naming that head, a pass under other rulings or of other text, the record saying pass with no proof, a part excused by a ruling that is not the architect's verified answer, a stop after two failures), and each ruling that does not count is named on the Blocked lines.
- `bin/fm-session-runner.sh proof <task-id>` prints the links verdict and the findings verdict without changing anything (exit 0 clear, 1 blocked).

Decisions and reasons:
- The fix check's own findings record is the check proof (`results`, `ruling_sha256` added), not a separate `check-<n>` file as the plan said: it is already written once per attempt, linked and read once at the merge, so a second file would only be a copy.
- The round in force is the fix-check record's when it says `required=1`, else the latest round a fix check was already linked for: a home with no reviewer deliberately asks for no check (`tests/fm-review-level.test.sh`), so the checklist alone cannot require one, but a record reset by hand after a check started does not take the check away.
- Only the architect's answer read from the Bridge makes Accepted; the ruling file of #112 still only narrows the check. The architect must be `architect-<repo>` of the spec in firstmate's own task record, the question must have been asked by this home's roster id, name the escalation id, its full head and every outstanding finding, and the reply must be that architect's and answer that question.
- An answer accepting every finding whole is refused (as #112's file was): it would leave no check to run, and the version before's record could then never clear.
- Item 6 shares this code: the Bridge read, the byte-for-byte answer, the terms read without trimming and the control-character refusal are built here because Accepted needs them; item 6's own check (the 268 cases, CRLF in every term, byte counts shown) and its eleven row tests stay with item 6.
- The fix check now sends a second failure's escalation before it writes `state=stopped`, so a reader that waits for the stop finds the delivery, or the wake saying it is not delivered, already done ("the state is written last"); `test_fix_check_ruling` read the wake queue in that gap every time once the check did a little more work.
- `tests/fixtures/fm-bridge-standin.py` serves `GET /api/mail/questions/<n>` from `question-<n>.json` byte for byte, and no longer looks up the host's full name when it binds (that lookup hung on the test host).

Records and the version before:
- `answer-*` and `ruling-*` are files main never opens; `results` and `ruling_sha256` are new members of a findings proof main never reads; `data/<id>/fix-ruling` keeps main's format, so main's check reads the excused findings and their reasons from it; no kv record gained a key.

Tried and failed:
- Requiring a check whenever the last checklist has critical findings: it blocked homes with no reviewer, where main merges by design.
- Reading a ruling's failure reason from `FM_PROOF_WHY` after `$( )`: the subshell drops it; the reason now comes back as the subshell's output.

## Item 2 as built (session 4)

What it does:
- One consolidated list (`bin/fm-session-runner.sh review ... --review <attempt>`, repeatable): when any review is named, every review of the round linked and not yet handed over must be (`fm_review_round_named` in `bin/fm-review-proof-lib.sh`), so their findings, in one file, become one checklist; naming only some, a review already handed over, a review of a round already handed over, or one that is not a proven review that ran is refused before any finding is handed over.
  Without `--review`, every open review of the round is handed over together, as item 1 did.
- The builder of a build not run session by session gets the round's checklist once, as one message in its own instruction inbox (`fm_task_inbox_write_idempotent`, so the same list again lands on the record already there); a failed write wakes firstmate to send it.
- A partial critical stays critical: the handover reads leading labels in any order and case (`partial: critical:`, `[partial] [critical]`, `Partial: CRITICAL:`), and writes both as `critical: partial:`, which both versions' `fm_fix_check_findings` see; in round one a `partial:` label stays text.
- One check of the corrections per head (`bin/fm-fix-check-lib.sh` "NEW SCOPE", "WIDENING FOR A REVIEW", "ONE CHECK PER HEAD"):
  - a review of the pull request that ran and is not handed over (`fm_review_links_unhanded`) makes the check an error asking for its handover;
  - when the findings name files the corrections change, the other changed files are new scope, listed in the prompt, and the answer must carry `SCOPE: clear` or `SCOPE: problem - <why>` (a problem fails, as `F<round>.0`);
  - each answer's exit is written beside it (`<n>.rc`); a check of the same round, head and reviewer that a cut stopped after its answer is taken up, never asked again, with or without its findings record, unless a ruling granted another check after it (`ruled_after=`).
- Two failed checks (`"TWO FAILURES"`): the second publishes `escalation-<round>-<fails>` (full head, every outstanding finding with its text's sha256, the question's id and text) before the stop, stops with no automatic retry, and asks `architect-<repo>` with `<board> ask --from <climb-board-as> --id fixcheck-<task>-r<round>-<fails>`; only a send the Bridge took publishes `asked-<round>-<fails>` (the Bridge's reply and the first number in it as the question); a failed or impossible send wakes firstmate with the whole text, and each later `fix-check` of the stopped build sends it again with the same id until `asked-*` exists, then never again.
  The `fix-check` refusal and `bin/fm-pr-merge.sh`'s refusal (also under a hold, via `held_state=stopped`) name the escalation and whether it was delivered.
- Preserved: a stopped check refuses another round, a later review and go-on; a reviewer on the builder's own profile is an error; light keeps one round (`tests/fm-review-level.test.sh`).

Decisions and reasons:
- The escalation uses `ask`, not the old `tell`, because only `ask` returns a question the Bridge holds, which is what proves delivery; a home with no roster id cannot prove it, so firstmate is woken with the text.
- The escalation is published before the stop, so a cut after it leaves a stopped build whose escalation the next `fix-check` sends; a cut before it leaves the claim, which the next check takes up from the recorded answer.
- New scope is asked only when the findings name a changed file: otherwise every changed file is the correction itself and there is nothing to tell apart (and the existing checks' answers stay valid).
- The widened check refuses instead of judging the later review's findings itself, because only the handover turns a review into findings the builder fixes.
- `test_one_list_per_round`'s "through a rerun" is shown as a refused handover sending nothing and a second naming of a handed-over review sending nothing more; a rerun after a cut mid-handover belongs to item 4 (the round record), since main counts the round from its checklist files.
- `test_stops_levels_and_gates_kept` checks preserved behaviour, so parts of it hold at main too; at main it fails on the missing link library.
- `tests/fm-session-runner.test.sh` test_ledger_follows_a_one_conversation_spec_build's refusal words are updated to item 1's wording, which item 1 changed without updating that assertion.

Records and the version before:
- `escalation-*`, `asked-*` and `fix-check/<n>.rc` are files main never opens; `ruled_after=` is a new key main's `sed -n s/^key=//p` readers ignore and its `_fm_sr_kv_write` keeps; the inbox message is an ordinary steering record; `review-<n>.md` keeps main's format (`critical: partial:` is a critical line to main).

## Item 1 as built (session 3)

What it does:
- `bin/fm-review-proof-lib.sh` (new) owns the write-once proofs (`fm_proof_publish`, `fm_proof_read`), the holds (`fm_review_hold`, `fm_review_hold_lift`), the link (`fm_review_link_resolve`, `_publish`, `_find`, `_line`, `_hold_all`), recovery (`fm_review_recover`), the relaunch (`fm_review_relaunch_link`, `fm_review_relaunch_refuse`), a failed launch (`fm_review_launch_failed`), the architect told once (`fm_review_tell_once`, `told-<id>` proof), the ledger once (`fm_review_started_once`), the findings record (`fm_review_findings_publish`, head copied from its own link), and the merge check of the links (`fm_review_links_verdict`, `fm_review_merge_gate`).
- `bin/fm-spawn.sh` (the smallest change, named for the PR): sources the library; a fresh `Review of:` worker resolves its link after the profile is known and gets one `Review link:` line in its launch brief; `review_attempt=` joins the reviewer's task record (a new key the version before ignores); the link is published and the builds it names held before the launch, and either failing launches nothing; a failed launch publishes `launchfail-<attempt>` and lifts its holds (in `spawn_abort_cleanup`); a relaunch continues only its own linked attempt, publishing `profile-<attempt>-<gen>` for a new harness or model, and otherwise holds the build (`relaunch:<reviewer>`), wakes firstmate, tells the architect and does not start; the old inline `review_started` ledger call is replaced by one per attempt.
- `bin/fm-fleet-ledger.sh`: `review_started` and `review_findings` take `--attempt --kind --head --link --harness --model`; with `--attempt` the record is skipped when the ledger already holds it (checked under the ledger's lock), and a second `review.done` for the same round is not written.
- `bin/fm-session-runner-lib.sh` (the handover): takes any ship task with a recorded pull request; recovers unlinked reviews naming the build before reading the findings; after the checklist, publishes one `findings-<attempt>` per open proven link of the round, writes its `review.findings` once and lifts its hold; a round with no linked review keeps main's one ledger record.
- `bin/fm-fix-check-lib.sh`: reads and writes `required`, `state` and `reason` through `held_*` while a hold stands (under `state/.<id>.fix-check.lock`); each check publishes `link-<id>-fc<n>` before its reviewer runs and `findings-<id>-fc<n>` with its verdict; a link a cut left without findings is closed as an error by the next check; a reviewer not independent of the builder is an error.
- `bin/fm-pr-merge.sh`: before the fix-check gate, when the task has any link, findings or hold, or any unlinked record exists in the home, runs `fm_review_merge_gate`; Blocked prints one line per attempt and refuses, holds `verdict`, and tells the architect once per attempt; clear lifts every `link:` and `verdict` hold.

Decisions and reasons:
- A recovered link is published as `link-<attempt>` (with `recovered: true`) in the builder's folder rather than as a separate `relink-<attempt>`: one name per attempt per folder keeps "exactly one link per attempt" a file-existence fact, and the merge check reads one kind.
- The attempt id is `<reviewer>.r<epoch>.<pid>`, chosen before the launch, so a retried spawn of the same task id is a new attempt and its failed predecessor's proofs stay as they were.
- The forge is read once at dispatch (`gh pr view <url> --json headRefName,headRefOid,url`, or by branch when the builder has no `pr=`); a forge that cannot be read gives `missing`, never a guess.
- Candidates for an unproven link are the branch matches, else the task named as written, else the tasks whose `pr=` is the URL; each is held and told.
- The merge check lifts every `link:` hold once the verdict is clear (every link of this pull request handed over or never launched, every unlinked attempt recovered elsewhere), so a review of an earlier pull request of the same build never keeps holding its successor.
- `review.started` keeps its old meaning of `of`, `pr` and `round` when a link is unproven, so `tests/fm-fleet-ledger.test.sh`'s review cases pass unchanged.
- Tests load `tests/fm-pr-merge.test.sh`'s fixtures through a three-line `FM_PR_MERGE_FIXTURES_ONLY` guard instead of moving about 600 lines of forge fixtures into `tests/fixtures.sh`: the move would churn a file other builds use for no change in behaviour.
- "Fails at main" is shown by cloning firstmate on Stojack, checking out 4a798185 and running the same test file there (`FM_REVIEW_PROOF_ONLY=<test>` runs one case).

Tried and failed:
- `sed` with `\|` alternation to read a GitHub remote: BSD sed has no such operator, so every review came out `missing`; now `sed -E`.
- Recording "at launch" on tmux `new-window`: the window is made early, and the worker starts at the `send-keys -l` of its launch script, which the fake tmux now records.
- The merge fixture's home needed a `state` folder (the Treehouse project lock) and a manual backlog (a review needs no work item there).

Still to do for later items (not item 1's check): the version-before reading of these records is proved in `test_records_readable_by_version_before` (Definition of done); item 5's row tests reuse these links and findings records.
