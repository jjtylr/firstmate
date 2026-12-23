# ripplez #1249 - link each review and prove each fix (third build)

Spec: https://github.com/jjtylr/ripplez/issues/1249 (read 2026-12-23T11:42:35Z).
Plan this build follows: the spec architect's ruling of 23 December after the last fix check of https://github.com/jjtylr/firstmate/pull/129 failed at cf4ae189 (kept in this task's data folder as `ruling-39909.md`); it decides wherever an older ruling or the re-plan https://github.com/jjtylr/ripplez/issues/1249#issuecomment-7984086318 differs.
Branch: `fm/ripplez-1249-write-hold-first`, cut from cf4ae18977f0f3182ce1ec7377235430e8dfe8ae, the head of https://github.com/jjtylr/firstmate/pull/129.
https://github.com/jjtylr/firstmate/pull/125 (at b3ab34b9) and https://github.com/jjtylr/firstmate/pull/129 (at cf4ae189) and their branches stay open and untouched; nothing is pushed there.
Delivery: one new direct pull request in jjtylr/firstmate that says `Closes jjtylr/ripplez#1249`.
Build shape: session by session; models: plan and build claude-opus-5-5 at medium effort.
Proof and scratch output go to the task's data folder (`ripplez-1249-write-hold-first/` under firstmate's data folder), never into the worktree.

## Done when

The spec's items 1 and 2 were built on https://github.com/jjtylr/firstmate/pull/125, and the re-plan's items 4 to 7 on https://github.com/jjtylr/firstmate/pull/129; their review rounds, fix checks and notes stay on those two pull requests' branches.
Items 8 to 10 are this plan's three items, one per cause of the last failed fix check, numbered 8 to 10 so they never read as older numbers.
The spec's item 3 is complete when items 8 to 10 are.

- [x] 1. Link each review and fix check (built before, on https://github.com/jjtylr/firstmate/pull/125)
- [x] 2. One list, one check per head, proven escalation (built before, on https://github.com/jjtylr/firstmate/pull/125)
- [x] 4. Read once (built before, on https://github.com/jjtylr/firstmate/pull/129)
- [x] 5. An approval tied to its finding (built before, on https://github.com/jjtylr/firstmate/pull/129)
- [x] 6. No PR address, no handover (built before, on https://github.com/jjtylr/firstmate/pull/129)
- [x] 7. A clean merge judged by its tree (built before, on https://github.com/jjtylr/firstmate/pull/129)
- [x] 8. Going back a version: the hold written first and lifted last (cause F1.3). Check: interrupt the handover after every write it makes; at each point the merge command from firstmate main and the new one both refuse, and a resumed handover finishes as the same round.
- [x] 9. The link's head is the only head (cause F1.4). Check: a findings record whose head differs from the link's is Blocked, and one with no head is Blocked.
- [x] 10. Approval details field by field (cause F1.5). Check: a tab, a line break, a carriage return and other control characters in each term in turn are refused; a hand-written entry with an extra or missing field is Blocked; nothing in the reason can ever show as the risk, owner or follow-up.

## Why this build exists

The second and last fix check of https://github.com/jjtylr/firstmate/pull/129 failed at cf4ae189 on three findings of its full review (the review is kept in firstmate's data folder as `fm-1249-review-2/report.md`; the answer as `ripplez-1249-review-proof-2/fix-check/2.answer.md`):

- F1.3, not fixed: with no hold already in place, a clean handover records the findings before it writes the pin or the fallback hold, so an interruption in that window leaves the version before with neither safeguard.
- F1.4, not fixed: the choice of pull request and the history are fixed, but the pass check prefers the findings record's head over the head fixed in the link, without requiring the two to agree.
- F1.5, not fixed: a tab inside a term of the architect's Bridge answer shifts the parsed fields, so fragments of the reason can stand in for the architect's risk, owner and follow-up.

Only F1.1 and F1.2 of that review count as fixed, and only at cf4ae189; this build re-runs their tests at its own head.
The five failed fix checks stay on record: https://github.com/jjtylr/firstmate/pull/125 at 407594710676685de665d7fdd17be4f43e046f9e, 1076be2577b442d476c17dbdb44b28cacaba70d9 and b3ab34b91438a6825cb0f95aa9017163c525f507; https://github.com/jjtylr/firstmate/pull/129 at ede40de4d89b3b4c2a1bfd8e9781776234dcad4a and cf4ae18977f0f3182ce1ec7377235430e8dfe8ae.
The stopping point: after the pull request, one independent check of the whole diff from cf4ae189 at its head, with no patch round after it; if it fails on anything, nothing from the new pull request merges, all three pull requests stay open and untouched, and the spec's architect plans afresh from main.

## Plan

### Shared decisions

- Change no code outside these three causes. Items 8 to 10 touch `bin/fm-session-runner-lib.sh` (the handover), `bin/fm-review-proof-lib.sh` (hold, lift, pass check, ruling authority), `bin/fm-pr-merge.sh` (one refusal), `bin/fm-fix-check-lib.sh` (recording a ruling) and `tests/fm-pr-merge.test.sh`; nothing else unless a test proves it is needed, and then the notes say why.
- Leave `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh` (ripplez #1248), `bin/fm-capacity.sh`, `bin/fm-spawn.sh` (ripplez #1289), the alert drain and the outcome store (ripplez #1269) alone beyond what https://github.com/jjtylr/firstmate/pull/129 already changed.
- Do not merge main unless the pull request cannot be opened without it. origin/main is at a8dae9ef, which since this branch's merge base (ceedf8be) changed only `bin/fm-dod-lib.sh`, `bin/fm-offload.sh` and `tests/fm-offload.test.sh`, none of which this build touches. If a merge is needed, it must be clean with nothing edited in it (item 7's tree rule: `git merge-tree --write-tree` gives exactly the merge commit's tree); if it conflicts, stop with `needs-decision [on=architect]`.
- Each item's test fails first at cf4ae189 and passes at this branch's head, and the pull request shows both results. A test that passes at cf4ae189 does not count: say so in the notes and fix the test. Every refusal a test expects at the head is asserted by its reason text (naming the character, both heads, or the interrupted handover), so a refusal at cf4ae189 for some other reason still fails the test there.
- To run a test at cf4ae189: in the offloaded job, put cf4ae189's `bin/` back with a reverse patch (`git diff cf4ae189 HEAD -- bin/ > base.patch`, applied with `git apply -R` inside the job, which needs no repository) and keep this head's tests; the patch file is a temporary untracked file in the worktree for the one offload (ignored files are not sent), removed straight after.
- Tests and lint run only on the offload host (the default target of `bin/fm-offload.sh`) through `bin/fm-offload.sh --kind tests`, one job at a time, and only when `uptime` on the offload host shows a one-minute load under 24. Each job prints `BASH_VERSION` first and runs under `/opt/homebrew/bin/bash` (5.3). Run tests by name with the earlier build's `item4/run-one.sh <tree> <test-file> <test-name>...` (in firstmate's data folder under `ripplez-1249-review-proof-2/`) (copy it into the job; it strips the file's trailing calls and sources `tests/lib.sh` by absolute path). A timeout under load is not a fault: run just that test once more when the offload host is quiet. Keep each job's output under the task's data folder (`item8/`, `item9/`, `item10/`, `delivery/`).
- During the build run only the cases each item changes. Before the pull request, run once at the final head every test listed under "Final run" below, and lint only the files changed (`bin/fm-lint.sh <files>`); run `bin/fm-doc-audience-check.sh` after a doc change.
- Records stay readable by the version before (origin/main, a8dae9ef, which has none of the review-proof code): each item names the record it changes and how that is proved.
- `docs/configuration.md` "Review rounds" and the headers of `bin/fm-review-proof-lib.sh` ("THE HOLD", "THE VERDICT", "RULING AUTHORITY"), `fm_session_runner_review`, `fm_review_proof_lift` and `fm_fix_check_rule` ("A RULING") are the owners to update when behaviour changes; patch their wording, do not add a second copy.
- Fixtures use neutral names (`example/repo`, `task-x1`, `architect-widgets`) as the existing tests do; nothing private (people, accounts, machine names, card text) goes into code, tests, docs, commits or the pull request.
- Proof runs only in temporary homes with synthetic tasks; never a live home, a running worker, the live Bridge or a live checkout.
- If an item cannot be built as the plan words it, stop with `needs-decision [on=architect]` and options; do not widen or narrow it.

### 1. Link each review and fix check

Built on https://github.com/jjtylr/firstmate/pull/125; nothing new here.
Test: its tests run once at this build's final head (see "Final run").
Risk: concurrency.

### 2. One list, one check per head, proven escalation

Built on https://github.com/jjtylr/firstmate/pull/125; nothing new here.
Test: its tests run once at this build's final head (see "Final run").
Risk: concurrency.

### 4. Read once

Built on https://github.com/jjtylr/firstmate/pull/129: the restarted fix check and the merge check each read the architect's answer and the ruling once and judge only the bytes they read and verified, so an answer replaced or a ruling withdrawn right after that read cannot change the result, and a partial pass never becomes a whole Fixed. Nothing new here; item 10 changes how a ruling entry's terms are stored, and this test must still pass after it.
Test: `test_answer_and_ruling_are_read_once` in `tests/fm-pr-merge.test.sh`, run once at this build's final head.
Risk: data.

### 5. An approval tied to its finding

Built on https://github.com/jjtylr/firstmate/pull/129: `fix-ruling` records the sha256 of the finding text the architect approved and the head on the ruling entry, and the merge check works the sum out again over the text as it is now, so an approval never carries over to a changed finding. Nothing new here; item 10 adds fields to the same entry, and the sum and head must keep their places so this test still passes.
Test: `test_approval_is_tied_to_its_finding` in `tests/fm-pr-merge.test.sh`, run once at this build's final head.
Risk: data.

### 6. No PR address, no handover

Built on https://github.com/jjtylr/firstmate/pull/129: a handover for a build whose task record names no pull request keeps the build's hold, says why, tells the spec's architect once and still records the findings, because nothing then shows which head the reviews read. Nothing new here; item 8 reorders the same handover, and this refusal must still come before any hold is lifted.
Test: `test_handover_without_an_address_keeps_the_hold` in `tests/fm-pr-merge.test.sh`, run once at this build's final head.
Risk: data.

### 7. A clean merge judged by its tree

Built on https://github.com/jjtylr/firstmate/pull/129: a review counts only for the pull request it judged, by a reviewer distinct on every profile it ran on, and a clean last round counts only for the head it read, or for a merge of main whose tree is exactly what `git merge-tree --write-tree` gives (nothing edited in the merge). Nothing new here; item 9 narrows which head a findings record may carry, and every variant of this test must keep its result.
Test: `test_review_counts_only_for_its_build_head_and_reviewer` in `tests/fm-pr-merge.test.sh`, run once at this build's final head.
Risk: data.

### 8. Going back a version: the hold written first and lifted last (F1.3)

What the plan asks: the first write of a handover is the hold the version before refuses (`required=1`, `state=error` in `state/<id>.fix-check`); the findings, the pin and the rest come after it; the hold is lifted only as the last write, after the pin is on disk.
Check: interrupt the handover after every write it makes; at each point the merge command from firstmate main and the new one both refuse, and a resumed handover finishes as the same round.

Where today (`bin/fm-session-runner-lib.sh` `fm_session_runner_review` and `_fm_sr_review_replace`; `bin/fm-review-proof-lib.sh` `fm_review_proof_lift`, `fm_review_proof_hold`, `fm_review_proof_release`, `fm_review_proof_pin`):
- The handover writes, in order: for a session-by-session build, the session close and `outcome=finished` (before its round is even worked out); a relink line; the quick-check gap records; filed bug issues and `review-<round>-filed.tsv`; the checklist `review-<round>.md`; `fm_fix_check_drop_one`; `fm_fix_check_require`; gap resolutions; the steering-inbox list; one findings line per review in `data/review-links.jsonl`; the ledger's `review.findings`; then `fm_review_proof_lift` (which may append `landed` or `relinked` lines, then writes the pin, a release, or a fallback hold); and, for a session-by-session build, the round, phase and report after the lift.
- With no hold before the handover, nothing protects the build from the version before until the lift's pin or fallback hold, which comes after the findings: that is F1.3.
- A run cut off after its findings lines but before the lift cannot be resumed as the same round: a build not run session by session counts its round from the checklist files and takes round n up again only when none of round n's reviews was handed over, and a session-by-session build's round is set after the lift today.
- The new merge check also lifts any hold once the review evidence reads as proven, so it would merge in the middle of an interrupted handover.

Approach:
- A durable handover marker, kept in `state/<id>.fix-check` beside the hold, written in the same atomic write as the hold (`_fm_rp_kv_write` replaces the file with one `mv`): `handover_round=<n>`, `handover_list=<the review attempts of the one list, space separated, or replace:<attempt> for a replacement review>`, `handover_sum=<sha256 of the findings file>`, and `handover_own=1` when no hold stood before (the handover made it). New function `fm_review_proof_handover_begin <state> <id> <round> <list> <sum>`:
  - no hold: `held_required` and `held_state` keep the record's own values, then `required=1`, `state=error`, `proof_hold=handover: round <n> of <id> is being handed over; it is not finished`, and the marker with `handover_own=1`;
  - a pinned record (`proof_hold=reviewed: ...`): as `fm_review_proof_hold` already does for a pin (`required=1`, `state=error`, `pass_head=`, the pin's own values kept as `held_*`), with the handover text and the marker (`handover_own=` empty: a hold stood);
  - any other hold (a review's launch hold, a verdict hold, an earlier fallback hold): the marker only, keeping that hold's text.
  It is the handover's first write: it goes right after the read-only checks that can refuse with nothing written (`_fm_sr_done`, the climb check, the ship-task check) and after the round is worked out, and before the session close and `outcome=finished` writes, which move below it unchanged. The round for both kinds of build comes first from the marker when one stands (see resume below).
- Refusals after the marker and before the first findings line is recorded (the level read failing, the round cap, a stopped check, the reviewer and independence checks, an empty findings file, a missing spec link or a failed bug filing) end the handover with one restoring write and then refuse as today: `fm_review_proof_handover_undo` clears the marker and, when `handover_own=1`, puts `required` and `state` back from `held_*` and clears the hold (`fm_review_proof_release`'s write); when a hold stood, it keeps the hold and its text but a pin's (the pin is judged again at the next merge check or handover; a refused handover recorded nothing, and keeping a hold is the safe side). Each `return 1` in that window goes through it.
- Once the first findings line is recorded, the handover only goes forward; nothing after it refuses today, and nothing new may.
- The end: `fm_review_proof_lift` is split into a decision with no record write and one apply:
  - `fm_review_proof_lift_decide` works out exactly what the lift does today (it may append `landed` or `relinked` lines through `fm_review_proof_problems`, and runs the full verdict when a fix check is required) and leaves the action in variables: pin `<head>`, release, keep the hold, or write a hold with reason `<why>` (`FM_RP_LIFT_WHY` and `FM_RP_LIFT_NOADDR` as today). A build whose hold the handover made (`handover_own=1`) is decided as a build with no hold is today: pin the clean round's judged head, write a hold with the reason when it cannot (no pull request address with handed-over review evidence, review evidence that keeps it back, a head that cannot be read), or release when it has no review evidence at all.
  - The handover then makes every other write it makes: the architect's note (`fm_review_link_report ... handover`) or firstmate's wake for a refused lift, and, for a session-by-session build, the round, phase, report and `_fm_sr_ledger_resumed` writes now done after the lift.
  - `fm_review_proof_lift_apply` makes the last write: one `_fm_rp_kv_write` that both applies the decision (the pin's values, the release's, or the hold with its reason) and clears every `handover_*` key. The pin is therefore on disk in the same atomic replacement that lifts the hold; no moment exists where the hold is gone and the pin is not.
  - Decision: one atomic write for pin and lift, not two, because a separate staged pin would add an interruption point that protects nothing more: either way the version before sees `state=error` until the single rename and the pin after it.
  - `_fm_sr_review_replace` (a replacement review of a clean last round) takes the same marker (`handover_list=replace:<attempt>`), the same order and the same end.
  - `fm_review_proof_lift` stays as decide then apply for its other callers.
- Resume: a handover that finds a marker for the build takes up that round, whatever the checklist files or the session record say, and finishes it:
  - it must be given the same findings (`handover_sum`) and, with `--review`, the same reviews; otherwise it refuses, naming the round being handed over and how to finish it, and writes nothing;
  - reviews of the marker's list whose findings line for that round is already recorded are not "already handed over" errors, and get no second findings line; the rest get theirs;
  - the writes that are already idempotent stay so (the ledger's `review.findings` once per attempt, the steering inbox by content, the bug-issue ledger, the checklist rewritten with the same text, `fm_fix_check_require` with the same values); where the test shows a write is not idempotent (a second wake, a second ledger record), make it so for a resume and say which in the notes;
  - a replacement resumes through `_fm_sr_review_replace`, skipping its findings line when the attempt already has its `replaces: true` line.
- The merge check: `bin/fm-pr-merge.sh` refuses, before any lift, while `handover_round=` stands: `error: task <id>'s handover of review round <n> was cut off before it finished; run bin/fm-session-runner.sh review <id> <the same findings file> again to finish it; refusing`. `fm_review_proof_release` and `fm_review_proof_pin` leave a record with a marker alone (return non-zero) for every caller but the handover's apply and undo, so nothing else can lift a handover's hold. `bin/fm-session-runner.sh proof <id>` shows the marker if it already prints the hold.
- Decision: the marker lives in the fix-check record, not in its own file, because the hold and the marker must appear and go in one atomic write, and the version before reads only the exact lines `required=1`, `state=`, `pass_head=` and `round=1` of that record.

Test: new `test_handover_interrupted_after_every_write` in `tests/fm-pr-merge.test.sh`. It interrupts the actual `bin/fm-session-runner.sh review` after every write it makes, found without naming any write in the code:
- The handover runs in its own process group (`perl -e 'setpgrp(0, 0); exec @ARGV'`) with `BASH_ENV` pointing at a small test file that sets `set -T` (so functions, command substitutions and subshells inherit it) and a `DEBUG` trap. Before each simple command the trap asks whether anything in the fixture home has changed since the last change it saw: `find <home> \( -name '*.lock' -o -name '*.tmp.*' -o -name '*.tmp' \) -prune -o -newer <stamp> -print -quit` (lock folders and temporary files are not records), and when something has, it touches the stamp, adds one to a counter file, and, when the counter reaches the stop number, kills the whole group (`kill -KILL 0`). So the handover dies right after the write the counter names, and before its next command. Child bash scripts read `BASH_ENV` too, so their writes are interrupted one by one as well.
- A first run with no stop number counts the writes, N; the test then runs N interrupted handovers, stopping after write 1, 2, ..., N, each on a fresh copy of the same fixture. Stand-ins (the forge, the Bridge, the ledger target) write their own logs outside the fingerprinted home, so only the handover's own writes count.
- At each point: the new `bin/fm-pr-merge.sh` refuses (for write N, the lift itself, the merge instead goes ahead, which is the pair); the version before's `bin/fm-pr-merge.sh` refuses too, by its fix-check refusal text; then the same handover run again with no trap finishes as the same round: it prints `round <n>:`, there is no `review-<n+1>.md`, exactly one findings line per review of the list for round n, one ledger `review.findings` per review, one steering-inbox message, and no `handover_*` key left; and afterwards both merge commands behave as after an uninterrupted handover (for the clean scenario, the new one merges and the version before merges only the pinned head; for the critical scenario, both refuse because a fix check is due).
- The version before's merge command is origin/main's real `bin/fm-pr-merge.sh` at a8dae9efc3933ae9b9b9931a2b671a445667d463, from a tree given in `FM_VERSION_BEFORE_TREE` (the offloaded job extracts a tarball of that commit's `bin/`, sent as a temporary untracked file) or else extracted with `git archive` of that commit; when neither is there, the test says so on its output and uses the copied gate `version_before_admits` instead, so it never silently checks less.
- Scenarios, each its own loop: (a) a build not run session by session with no hold before its handover and a clean round (the finding's own case: the pin at the end); (b) a build not run session by session held by its reviews' launch, two reviews handed over as one list with a critical finding (the fix-check requirement and the inbox list); (c) a session-by-session build with a clean round (the session close before the hold and the round written before the lift).
- At cf4ae189 the test fails on the finding: in scenario (a), after the findings lines are written and before the lift, the version before's merge command merges (no hold) and so does the new one; and a resumed handover there takes the next round.
- Expected time: about 5 to 10 minutes on the offload host for all three scenarios; if it runs well past 15, split the scenarios into three test functions and run each alone.
Existing tests to run once after: `test_version_before_reads_no_unjudged_pass`, `test_handover_without_an_address_keeps_the_hold`, `test_handover_resumes_and_replaces_without_an_extra_round`, `test_handover_lifts_a_hold_only_on_a_clear_verdict`, `test_one_list_per_round`, `test_unproven_links_block_only_their_build`, `test_clean_review_binds_its_head` in `tests/fm-pr-merge.test.sh`, and `test_review_rounds`, `test_round_two_fix_check` in `tests/fm-session-runner.test.sh`.
Version before: `state/<id>.fix-check` gains `handover_round`, `handover_list`, `handover_sum` and `handover_own` while a handover runs; the version before reads only `required=1`, `state=`, `pass_head=` and `round=1` from it, so it reads every interrupted handover as `required=1`, `state=error` and refuses, as the test proves with its real merge command at each point; check also that origin/main's `fm_fix_check_set` (its record writer) keeps unknown keys, and say so.
Risk: data (a handover stopped halfway could let either version merge, or strand a sound build behind a hold no command lifts).

Built (session 3):
- `bin/fm-review-proof-lib.sh` "THE HANDOVER": `fm_review_proof_handover_begin` (the first write: the hold with `handover_round`, `handover_sum`, `handover_own`), `fm_review_proof_handover_list` (adds `handover_list` and `handover_lead` once the one list is chosen), `fm_review_proof_handover_undo`, `fm_review_proof_lift_decide` (no record write; leaves the keys to write in `FM_RP_LIFT_KVS`) and `fm_review_proof_lift_apply` (the last write: the decision and every `handover_*` key cleared in one replacement). Hold, release and pin build their keys in `_fm_rp_hold_kvs`, `_fm_rp_release_kvs` and `_fm_rp_pin_kvs`, so apply can write one of them with the marker's removal; `fm_review_proof_release` and `fm_review_proof_pin` refuse a record with a marker, and a hold written by anyone else clears `handover_own`. `fm_review_proof_lift` stays as decide then apply (no caller left in this tree).
- `bin/fm-session-runner-lib.sh`: `fm_session_runner_review` now does the read-only checks, reads the marker (same findings file by sha256, else refuses writing nothing), works out the round (the marker's when one stands), writes the hold first, and hands the rest to `_fm_sr_review_take`. A refusal before any findings line is recorded goes through `_fm_sr_handover_refused`, which undoes the marker only when no review of the marker's list has findings recorded. The session close and `outcome=finished` moved after the hold; the gap resolutions moved after the findings lines (so a resume cannot lose a gap that had already become a finding); a resume takes the marker's list and skips the findings lines already recorded; the run's round, phase and report writes come after the lift decision and before the apply. `_fm_sr_review_replace` takes the same marker (`handover_list=replace:<attempt>`) and a resume attempt.
- `bin/fm-pr-merge.sh`: refuses while `handover_round` stands, before any review check or lift, naming the cut-off handover.
- Docs: `docs/configuration.md` "Review rounds" and the `bin/fm-session-runner.sh` header. `bin/fm-session-runner.sh proof` does not print the hold, so it shows no marker (as planned).
- Decision: the list is written in its own record write after the hold, not in the hold's write as the plan worded it, because the review level read (`bin/fm-moves.sh level --review`) writes and must come after the hold, and the list depends on the level (a replacement review or not). Until the list is written no findings line exists, so a resume chooses the same list again; this changes no outcome the plan asks for.
- Decision: the merge-check refusal comes before the review evidence is read, so an interrupted handover changes nothing in the records when a merge check runs on it.
- Test: `test_handover_interrupted_after_every_write` in `tests/fm-pr-merge.test.sh` (with helpers `version_before_tree`, `before_merge`, `iw_trap_file`, `iw_runner`, `iw_fixture`, `iw_finished`). Lock folders and their holders' `pid`, `pid-start` and `pid-identity` files are not counted as writes (they are not records); the first try counted them and stopped inside the lock before the hold. The scenario (c) run has its last session's record with `open=0`, so the session close itself is not exercised; `outcome=finished` is (write 2).
- Results (offload host, bash 5.3, output in this task's data folder under `item8/`): at the head, all three scenarios pass in about 10 minutes (clean 12 writes, critical 26, session 16; `head-all-1.out`). At cf4ae189 (its `bin/` put back) it fails at the first write on the finding itself: `not ok - clean: after write 1 of 10 (review-1.md) the version before refuses: expected exit 1, got 0` (`base-2.out`). The existing tests this entry names pass at the head (`head-existing-1.out`). Lint of the changed files is clean but for the `MERGE_TRUST_SETTING` warning from main; `bin/fm-doc-audience-check.sh` (run in a throwaway repository of the job's copy) reports only `PROGRESS.md` as unclassified, which is this build's notes file.
- Version before: proved at every interrupt point with origin/main's real `bin/fm-pr-merge.sh` (a8dae9ef), which refuses on `required=1` and `state=error`; origin/main's `fm_fix_check_set` (through `_fm_sr_kv_write`) keeps keys it does not know, so the marker keys survive its writes and are ignored by its reads.

### 9. The link's head is the only head (F1.4)

What the plan asks: the head fixed in the link is the only head used. A findings record with a different head, or with no head, is Blocked, and the reason names both heads. Never fall back to the findings record's head.
Check: a findings record whose head differs from the link's is Blocked, and one with no head is Blocked.

Where today (`bin/fm-review-proof-lib.sh`):
- `_fm_rp_pass_why` (the fix-check pass check, at the merge check and in `fm_review_proof_pass_at`): `ahead=$(jq -r '.findings.head // .head // ""')`, so the findings record's head wins and the link's head is used only when it has none.
- `fm_review_proof_problems` (a clean last round's head): `lhead=$(jq -r '.findings.head // .head // ""')`, the same fallback.
- `_fm_sr_review_replace` in `bin/fm-session-runner-lib.sh` compares a replacement's head with the round's by the same fallback.

Approach:
- In `_fm_rp_pass_why`, right after the link checks: the head is the link's `.head`. No link head: `its latest check <attempt> has no head fixed in its link`. No findings head: `its latest check <attempt> recorded no head with its findings; its link fixed <link head>`. Different: `its latest check <attempt> recorded head <findings head> with its findings, but its link fixed <link head>`. Each is an ordinary reason (not `scope:`), so the verdict shows the findings Blocked and the pass counts as unproven, as any other unproven pass does. After that check the link's head is used for every later comparison and message.
- In `fm_review_proof_problems`, a clean last round's head is the link's `.head`; a findings record with no head or another head blocks with a line naming both (`its round <r> was clean, but its findings record names head <x> (or none) while its link fixed <y>; hand over a review of the pull request's head`), and the link head is what is compared with the pull request's head and given as `reviewed-head`.
- In `_fm_sr_review_replace`, the round's head is the prior attempt's link head.
- The ledger recovery in `bin/fm-fix-check-lib.sh` (`_fm_fc_ledger_recover`) reports the head the findings line recorded; it is a report of that line, not a proof, and stays as it is.
- Decision: all three fallbacks change, because the plan's rule is general ("never fall back to the findings record's head") and each is the same one-line fallback; nothing else changes.

Test: new `test_link_head_is_the_only_head` in `tests/fm-pr-merge.test.sh`, through the actual `bin/fm-pr-merge.sh`, on a proven fix-check pass built as `test_fix_check_gates_the_merge` builds it:
- `other-head`: the check's link fixed head A; its findings line (written into `data/review-links.jsonl` as firstmate writes it) records head B, the pull request's head, and the fix-check record holds the pass at B. The merge is refused, the finding shows Blocked, and the reason names both A and B. At cf4ae189 it merges (the findings head is used).
- `no-head`: the findings line records no head; the link fixed the pull request's head. The merge is refused, Blocked, the reason naming the link head and that the findings record names none. At cf4ae189 it merges (the link head is used as a fallback).
- `review-other-head`: a clean last review round whose link fixed an older head with changes after it and whose findings record names the pull request's head: refused, naming both heads. At cf4ae189 it merges.
- The pair: the same pass with both heads equal merges.
Existing tests to run once after: `test_fix_check_gates_the_merge`, `test_fix_check_once_per_head`, `test_evidence_counts_only_for_its_pull_request`, `test_review_counts_only_for_its_build_head_and_reviewer`, `test_clean_review_binds_its_head`, `test_handover_resumes_and_replaces_without_an_extra_round`, `test_merge_shows_fixed_accepted_or_blocked`.
Version before: no record changes; the version before never opens `data/review-links.jsonl`.
Risk: data (a wrong head could block a sound merge or pass an unjudged one; it only ever blocks more).

Built (session 4):
- `bin/fm-review-proof-lib.sh` `_fm_rp_pass_why`: right after the link checks, the head is the link's `.head`; no link head, no findings head, or a findings head that differs each give an ordinary (not `scope:`) reason naming the attempt and both heads, so the finding shows Blocked and the pass counts as unproven. The link head is used for every later comparison and message.
- `fm_review_proof_problems`: a clean last round's head is the link's `.head`; a findings line naming another head or none blocks with `its round <r> was clean, but its findings record names head <x|(none)> while its link fixed <y>`. The message for no link head keeps its old start (`was clean, but no head it read is recorded`, now `... recorded in its link`), so the existing tests that assert it still hold.
- `bin/fm-session-runner-lib.sh` `_fm_sr_review_replace`: the round's head is the prior attempt's link head.
- `_fm_fc_ledger_recover` left as it is (it reports the findings line, it proves nothing), as planned.
- Docs: `docs/configuration.md` "Review rounds" (the merge-check refusals and the fix-check pass) and the `bin/fm-review-proof-lib.sh` header (the `findings` line and the clean-round entry of `fm_review_proof_problems`).
- Test: `test_link_head_is_the_only_head` in `tests/fm-pr-merge.test.sh` (helper `link_head_edit`), through the actual `bin/fm-session-runner.sh fix-check`/`review` and `bin/fm-pr-merge.sh`: for a passed fix check and for a clean last review round, the cases `same` (merges at the link's head), `other-head` (the findings line names another head than the link's: refused, Blocked, both heads named) and `no-head` (the findings line has no head: refused, the link head named). `FM_LH_ONLY="fix-no-head review-same ..."` runs only the cases it names. Asserts the exact `R2.1<TAB>Blocked<TAB>...` verdict line (`assert_grep` is a fixed-string grep).
- Results (offload host, bash 5.3, output in this task's data folder under `item9/`): at the head the whole test passes (`head-4.out`). At cf4ae189 (its `bin/` put back) each of the four blocked cases fails on the finding itself, run one at a time: `fix other-head ... expected exit 1, got 0` (`base-1.out`), `fix no-head` (`base-fix-no-head.out`), `review other-head` (`base-review-other-head.out`), `review no-head` (`base-review-no-head.out`); the two `same` cases pass there too (`base-fix-same.out`, `base-review-same.out`), as a pair should. The existing tests this entry names pass at the head (`head-existing-1.out`, about 4 minutes). Lint of the changed scripts is clean (`lint-1.out`); `bin/fm-doc-audience-check.sh` reports only `PROGRESS.md` (`doc-audience-1.out`), as for item 8.
- Version before: no record changes; the version before never opens `data/review-links.jsonl`.
- Tried and failed: the first assertions used `.*` patterns, but `assert_grep` matches fixed strings; the assertions now name the exact verdict line, and print `merge.err` when they fail.

### 10. Approval details field by field (F1.5)

What the plan asks: each term (reason, risk, owner, follow-up) is taken from the architect's Bridge answer as its own field, never by splitting a line on tabs. `fix-ruling` refuses any term that holds a tab, a line break or any other control character, and says which one. Keep the `entry=` record format for rollback. On read, a ruling entry whose field count is not exactly what this version writes is Blocked. Each term shown must match the Bridge answer byte for byte.
Check: a tab, a line break, a carriage return and other control characters in each term in turn are refused; a hand-written entry with an extra or missing field is Blocked; nothing in the reason can ever show as the risk, owner or follow-up.

Where today (`bin/fm-review-proof-lib.sh`):
- `_fm_rp_reply_terms` prints the four terms joined by tabs, and `fm_review_proof_ruling_authority` splits that with `cut -f`, so a tab inside the answer's reason moves its pieces into the risk, owner and follow-up.
- The comparison with the ruling's own terms is normalised (`_fm_rp_norm`: case, runs of blanks, a final full stop), so a vertical tab, form feed or carriage return inside a term compares equal to a space.
- The answer body is taken through `jq -r` into a shell variable, which drops a NUL byte.
- The ruling's entries are read with `cut`/awk by field position, and an entry with an extra or a missing field is still read for the fields it has.

Approach:
- New `_fm_rp_reply_term_fields <question-json> <R<round>.<k>>`: works on the Bridge record as JSON (`.reply.body`, never through a shell variable), entirely in jq. It splits the body on line feeds only, finds the line accepting the finding as today (an optional leading `- `, `>` or `*`, then `ACCEPT R<round>.<k>` or `F<round>.<k>`, any case), and reads the term lines right under it (`Reason:`, `Risk:`, `Owner:`, `Follow-up:` or `Followup:`, any case) up to a blank line. Each term is the text after its label's colon with leading and trailing ASCII spaces removed, and nothing else removed (a trailing tab or carriage return stays in the term). A non-blank line right after a term line that is not itself a term line is that term running on to a second line: a line break in it. It prints one JSON object: `{reason, risk, owner, follow_up}` as strings, or `{bad: <term>, char: <code point>}` for the first term holding a control character (code points 0 to 31 and 127 to 159, which takes in tab, line feed, carriage return, vertical tab, form feed, NUL, escape, the separators 28 to 31 and next-line 133) or a line or paragraph separator (8232, 8233), or `{bad: <term>, char: 10, next: <the line>}` for a term running on, or `{conflict: <term>}` for a term stated twice with different bytes.
- `fm_review_proof_ruling_authority` uses it for each entry: a bad term refuses with `the architect's answer to question #<n> (reply #<m>) states the <term> for <id> with <a tab (U+0009) | a line break (U+000A) | a carriage return (U+000D) | the control character U+00XX | a line separator (U+2028) | ...> in it; each term must be one line of plain text`; each term is then taken from the object with its own `jq -r` (safe once no control character can be in it); a missing term refuses as today.
- At recording (`fm_fix_check_rule`), the ruling file's own reason, risk, owner and follow-up must still state the answer's terms (compared as today, so a ruling that misstates the owner is still refused), and the stored entry's fields 5 to 8 are the answer's terms byte for byte, not the ruling file's wording. Fields 1 to 4 (id, kind, reference, part) and 9 and 10 (finding sum and head, item 5) are as today: still ten tab-separated fields on one `entry=` line.
- On read (every merge check, through the same authority call and `fm_review_proof_verdict`): an entry whose field count is not exactly 10 voids the ruling (`its entry for <id> has <k> fields, not the 10 this version writes; record the ruling again`), so every finding it names is Blocked; each of fields 5 to 8 must equal the answer's term byte for byte (no `_fm_rp_norm`), or the approval is void with the term named; the Accepted line shows the answer's terms as read from the answer.
- The ruling file's input format (`<id> | ... | <reason> | risk: ... | owner: ... | follow-up: ...`) is unchanged.
- Decision: the terms are parsed in jq from the Bridge record, not in awk from a shell variable, because a shell variable cannot hold a NUL byte and awk works on bytes, so a separator could pass unseen.
- Decision: a carriage return at the end of a term line is refused too (an answer written with CRLF line ends is refused and must be sent again), because the plan names the carriage return and stripping it at the end would let one through.
- Decision: a line right after a term that is not a term line is refused as a line break, because otherwise the rest of a term written over two lines would be silently dropped.

Test: new `test_approval_terms_are_fields` in `tests/fm-pr-merge.test.sh`, through the actual `bin/fm-session-runner.sh fix-ruling` and `bin/fm-pr-merge.sh`, with the stand-in Bridge as `test_merge_shows_fixed_accepted_or_blocked` uses it (two failed checks, the architect's answer accepting R2.1 whole, a third check passing the rest):
- `separators`: for each term in turn (reason, risk, owner, follow-up) and each of tab, line break (the term running on to a next line), carriage return (inside the term and at its end), vertical tab, form feed, NUL, escape, unit separator (U+001F), delete (U+007F), next-line (U+0085), line separator (U+2028) and paragraph separator (U+2029), the answer states that term with the character in it and the ruling file states the same words; `fix-ruling` refuses, stores nothing, and its message names the term and the character. At cf4ae189 each is either recorded or refused for another reason (no message naming the character).
- `reason-as-risk`: the answer's reason holds tabs between four pieces and its real risk, owner and follow-up differ; a ruling file stating the four pieces as reason, risk, owner and follow-up is refused, and no Accepted line ever shows a piece of the reason as the risk, owner or follow-up. At cf4ae189 it is recorded and the merge shows the pieces as the risk, owner and follow-up.
- `extra-field` and `missing-field`: a ruling recorded properly, then its entry hand-written with an eleventh field, and separately with its tenth field taken off, and the fix-check record's `ruling_sum` updated to match (so only the field count differs); the merge is refused and R2.1 is Blocked, naming the field count. At cf4ae189 both show R2.1 Accepted.
- `byte-for-byte`: a ruling recorded properly, then its entry's owner changed in case only (and `ruling_sum` updated): Blocked at the head, Accepted at cf4ae189 (normalised there).
- The pair: a clean answer and ruling are recorded and R2.1 shows Accepted with exactly the answer's terms.
Existing tests to run once after: `test_merge_shows_fixed_accepted_or_blocked`, `test_approval_is_tied_to_its_finding`, `test_answer_and_ruling_are_read_once`, `test_two_failures_escalate_once` in `tests/fm-pr-merge.test.sh`, and `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round` in `tests/fm-session-runner.test.sh`.
Version before: the `entry=` line keeps its ten tab fields; fields 5 to 8 now hold the answer's own bytes, which can hold no tab or line break. origin/main's fix check reads fields 1 to 5 only; prove it by running origin/main's `test_fix_check_ruling` from an extracted origin/main tree against a ruling written by this version, as item 5 did.
Risk: data (a term misread could show an approval the architect did not give; every change here only refuses or blocks more).

Built (session 5):
- `_fm_rp_reply_term_fields` replaces `_fm_rp_reply_terms` in `bin/fm-review-proof-lib.sh`, as planned, plus `_fm_rp_char_name` for the refusal's wording. Besides the plan: a line accepting another finding right after the terms also ends the block (it is not read as a term running on), so one answer can carry several findings without blank lines between them.
- `fm_review_proof_ruling_authority` takes an optional eighth argument `stored`, which the merge check (`fm_review_proof_verdict`) passes: it checks each entry has exactly 10 fields and compares fields 5 to 8 with the answer byte for byte. Without it (`fix-ruling` recording a ruling file) the comparison stays normalised. Decision: an explicit argument, not a guess from the text's `reply=` line, so the strict path is never chosen by what a file holds.
- The answer's follow-up must itself be one https link (a check added beside the term comparison), because the stored field 8 is now the answer's bytes and the merge check needs an https link there.
- `fm_fix_check_rule` rebuilds each entry with the answer's four terms from `FM_RP_TERMS` as fields 5 to 8.
- The body read into a shell variable for the ACCEPT check drops a NUL in jq (`gsub("\u0000"; "")`), the same bytes bash kept before, without bash's warning; a NUL in a term is refused from the JSON itself.
- Docs: `docs/configuration.md` (the fix-ruling paragraph) and the headers of `bin/fm-fix-check-lib.sh` ("A RULING") and `bin/fm-review-proof-lib.sh` ("RULING AUTHORITY").

Results (outputs in this task's data folder, `item10/`):
- At the head: `test_approval_terms_are_fields` passes, all six cases (`head-3.out`, 255 s on the offload host).
- At cf4ae189 (bin/ put back, `base-1.out`, `base-2.out`): every case fails on its own check. reason-as-risk: the ruling taking the reason's pieces as risk, owner and follow-up is recorded. pair: the stored reason is the ruling file's `Moved to its own spec.`, not the answer's. extra-field, missing-field and byte-for-byte: R2.1 is not Blocked (it shows Accepted). separators, run one character at a time with the reason holding it: a tab, a line break, ESC, U+001F, DEL and U+0085 are refused for another reason (the reason as cut differs) with no word of the character; a carriage return (inside and at the end), a vertical tab, a form feed, U+2028 and U+2029 are recorded; NUL is refused for another reason.
- Existing tests at the head pass: `test_merge_shows_fixed_accepted_or_blocked`, `test_approval_is_tied_to_its_finding`, `test_answer_and_ruling_are_read_once`, `test_two_failures_escalate_once` (`head-existing-1.out`); `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round` (`head-existing-2.out`).
- Version before: origin/main's `test_fix_check_ruling`, run from an extracted origin/main tree with its stored ruling's entry rewritten as this version writes it (ten fields, the risk holding a bar and non-ASCII letters; `version-before.patch`, `sr-vb.sh`), passes (`version-before.out`), as does the unedited test there (`version-before-plain.out`): origin/main uses fields 1 to 5 only and reads the entry as before.
- Lint of the changed files is clean (`lint-2.out`).
- Tried and failed: the first version-before runs built the test from this branch's test file, because the job passed `run-one.sh` a relative path, which resolves from the job's directory (this branch's copy); with origin/main's file given by absolute path it ran as intended. The extra-field, missing-field and byte-for-byte cases first failed at cf4ae189 only on the pair's stored-bytes assertion; their ruling files now word the terms exactly as the answer does, so each fails there on its own check.

## Final run

Before the pull request, once each at the final head, on the offload host, one job at a time:
- Items 8 to 10: `test_handover_interrupted_after_every_write`, `test_link_head_is_the_only_head`, `test_approval_terms_are_fields`, and the existing tests each item names.
- Items 4 to 7: `test_answer_and_ruling_are_read_once`, `test_approval_is_tied_to_its_finding`, `test_handover_without_an_address_keeps_the_hold`, `test_review_counts_only_for_its_build_head_and_reviewer`.
- Findings F1.1 and F1.2 of https://github.com/jjtylr/firstmate/pull/129's full review: `test_clean_review_binds_its_head` in `tests/fm-pr-merge.test.sh`; `test_round_one_critical_waits_for_a_check_or_a_second_round`, `test_a_reviewer_whose_program_is_missing_is_no_reviewer` and `test_the_program_is_looked_up_where_the_check_runs` in `tests/fm-review-level.test.sh` (that file sources its helpers beside itself, so run it from the tree, not through `run-one.sh`).
- Items 1 and 2: `test_review_is_linked_to_its_build_before_it_starts` and `test_review_that_cannot_be_linked_holds_only_its_builds` in `tests/fm-fleet-ledger.test.sh`; `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_fix_check_is_linked_and_recorded`, `test_fix_check_once_per_head`, `test_partial_critical_is_checked`, `test_new_scope_widens_the_check`, `test_a_required_review_widens_the_check`, `test_new_paths_keep_stops_levels_and_gates`, `test_two_failures_escalate_once` and `test_one_list_per_round` in `tests/fm-pr-merge.test.sh`; `test_review_rounds` and `test_round_two_fix_check` in `tests/fm-session-runner.test.sh`.
- Lint only the changed files with `bin/fm-lint.sh`; `bin/fm-pr-merge.sh` keeps one SC2034 warning (`MERGE_TRUST_SETTING`) that comes from main.
- Before reporting done, attack item 10 with every kind of separator and interrupt item 8 at every write once more, as the independent check will.

Done (session 5, at ebd699fd, outputs in this task's data folder under `final/`): every test listed above passes, one file at a time on the offload host: item 8's test at every write (804 s, `interrupt.out`), 23 tests of `tests/fm-pr-merge.test.sh` including items 9 and 10 (865 s, `merge.out`), and the session-runner, fleet-ledger and review-level tests (`other.out`). That run is also the last attack: item 8 cut off after every write, and item 10 with 13 characters in each of its four terms. Lint of every shell file changed since cf4ae189 reports only `MERGE_TRUST_SETTING` from main (`lint.out`). main is still a8dae9ef and the branch merges with it cleanly, so main was not merged in.

## Delivery

- The pull request is direct, to main, ready for review (not a draft), from `fm/ripplez-1249-write-hold-first`, and says `Closes jjtylr/ripplez#1249`.
- It links https://github.com/jjtylr/firstmate/pull/125 and https://github.com/jjtylr/firstmate/pull/129 and their five failed fix checks by full head (listed under "Why this build exists"), each with what it found in plain words.
- It gives this plan in neutral words: the three items, each item's check, and the stopping point (one independent check of the whole diff from cf4ae189 at the new head, with no patch round; if it fails, nothing merges and all three pull requests stay open). No names of people, mailboxes or machines.
- For each of items 8 to 10 it shows the test failing at cf4ae189 and passing at the head.
- An `Accepted` heading carries https://github.com/jjtylr/firstmate/pull/129's F1.2 acceptance word for word, no wider: read that section from the pull request's body with `gh-axi pr view` and copy it, with its authority (comment 7978204257 on ripplez #1249), owner firstmate and follow-up https://github.com/jjtylr/ripplez/issues/1276.
- It keeps https://github.com/jjtylr/firstmate/pull/129's replay results and its "where later builds' evidence is kept" section, updated for what items 8 to 10 add (the handover marker keys in `state/<id>.fix-check`, the link head in the pass reasons, the answer's own bytes in fields 5 to 8 of each ruling entry), and says that this pull request's merge commit is the cutoff for the next ten qualifying builds.
- The ruling as a comment on ripplez #1249 is firstmate's to post (no Ripplez pull request or builder here).
- This repository's CI does not report on pull requests: do not wait for it.

## Sessions

- Session 1 (planning, claude-opus-5-5): read the brief, the plan (`ruling-39909.md`), the failed fix check's answer, the full review and the earlier notes; traced the three causes in `bin/fm-session-runner-lib.sh`, `bin/fm-review-proof-lib.sh`, `bin/fm-fix-check-lib.sh` and `bin/fm-pr-merge.sh`, and origin/main's merge gate; rewrote this file for this build. Built nothing.
- Session 2 (planning, claude-opus-5-5): split the shared entry for items 4 to 7 into one plan entry each, with its own Test and Risk line and what items 8 to 10 must keep it passing. Built nothing.
- Session 3 (build, claude-opus-5-5): built item 8; its test fails at cf4ae189 and passes at the head.
- Session 4 (build, claude-opus-5-5): built item 9; its test fails at cf4ae189 and passes at the head.
- Session 5 (build, claude-opus-5-5): built item 10; its test fails at cf4ae189 case by case and passes at the head; ran the final run and opened the pull request.

## Last good commit

- aaae75a2: item 10 built and passing.
- 75167e94: item 9 built and passing.
- cfacd1b0: item 8 built and passing (cf4ae189 is the start point).

## Notes for later sessions

- Sessions 3 to 5 built items 8 to 10; what is left is the final run and delivery ("Final run", "Delivery").
- Item 10's job scripts are kept in `item10/` of the task's data folder: `base-loop.sh` (each case at cf4ae189; `BASE_VARIANTS` and `BASE_SEPS` pick cases) and `vb-job.sh` (the version-before proof; it needs `main.tar`, `git archive` of a8dae9ef, beside it). `run-one.sh` builds the test from the file path it is given, resolved from the job's directory: give another tree's test file by absolute path.
- The whole `tests/fm-pr-merge.test.sh` takes more than 20 minutes; always run tests by name.
- The offload host has bash 3.2 as `bash`; run jobs under `/opt/homebrew/bin/bash` and print `BASH_VERSION` first. Offloaded jobs get no git metadata, so anything that needs another commit (cf4ae189's `bin/`, origin/main's `bin/`) goes with the job as a temporary untracked patch or tarball, removed after.
- `FM_LOCK_STALE_AFTER` (default 2 seconds) is how long a lock whose holder was killed before it published its pid is waited on; item 8's interrupted runs may leave such a lock, which the next run reclaims.
- How item 8 ran its tests (reuse for items 9 and 10): copy `item8/job.sh` and the earlier build's `item4/run-one.sh` into an untracked `offload-tmp-rz1249/` folder in the worktree, with `vb.tar` (`git archive -o offload-tmp-rz1249/vb.tar a8dae9efc3933ae9b9b9931a2b671a445667d463 bin`) and `base.patch` (`git diff cf4ae18977f0f3182ce1ec7377235430e8dfe8ae -- bin/ > offload-tmp-rz1249/base.patch`), then `bin/fm-offload.sh --kind tests -- ./offload-tmp-rz1249/job.sh <head|base> <test-file> <test>...`; `env FM_IW_SCENARIOS=clean` (or `critical`, `session`) in front of the job runs one scenario of item 8's test. Remove the folder before committing.
- `tests/fm-session-runner.test.sh` `test_a_picked_account_under_the_floor_holds_the_next_session` failed on https://github.com/jjtylr/firstmate/pull/125's base too; it is not this build's.
