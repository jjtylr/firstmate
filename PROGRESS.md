# ripplez #1249 - link each review and prove each fix

Spec: https://github.com/jjtylr/ripplez/issues/1249 (read 2026-12-22T23:25:00Z, signed body sha256 c38f9780...4385).
Branch: `fm/ripplez-1249-review-proof`.
Delivery: one direct pull request in jjtylr/firstmate whose description says `Closes jjtylr/ripplez#1249`.

## Done when

- [x] 1. Link each review and fix check
- [x] 2. One list, one check per head, proven escalation
- [x] 3. Fixed, Accepted or Blocked at the merge check

## Quick-check gaps

- [x] G1. The review's link line is now written before its worker is launched (a spawn that then fails marks it `launch-failed`), and `test_review_is_linked_to_its_build_before_it_starts` reads the links the fake launcher saw at the launch; `test_fix_check_is_linked_and_recorded` reads the links the checker saw when it started, asserts spec, pull request, full head, round and reviewer, and proves a checker on the build's own model is refused, never asked, and links nothing.
- [x] G2. `test_review_is_linked_to_its_build_before_it_starts` now fails the first launch and retries the spawn (one `review.started`, the failed launch marked), relaunches, and hands the findings over: one `review.findings` for the attempt that started. A fix check through a restart is `test_fix_check_once_per_head` (one `review.started` and one `review.findings` across a killed check, re-run and adopted), now named in item 1's Test line.
- [x] G3. Recovery now also needs the reviewed head to be the build's (in its copy and held by the pull request's head); `test_unproven_links_block_only_their_build` shows a known-head ambiguous link, a unique build whose reviewed head the pull request does not hold, and an unknown head all stay blocked with no `relinked` line.
- [x] G4. The same test refuses the affected pull request for an ambiguous review link and for a missing and an ambiguous fix-check link, naming each.
- [x] G5. The merge check now tells the architect of each refusing attempt once (`fm_review_proof_report_problems`, ids `reviewlink-` and `reviewfindings-`); the test asserts one delivered note per case, recorded `sent=1`, and none on a second refusal. The spawn test asserts a delivered note for a missing link with a board command, once through a relaunch.
- [x] G6. In each of those cases an unrelated build's pull request in the same home merges while the affected one stays refused, and is not held.

## Review round 1

Findings: the task's private `review-1.md` (19, numbered as there).

- [x] R1.1. Accepted authenticates the architect's decision
- [x] R1.2. A restarted check adopts only its own answer
- [x] R1.3. Fixed is bound to the scope the checker saw
- [x] R1.4. Every refusal reaches the version before
- [x] R1.5. A review counts only for its PR, head and reviewer
- [x] R1.6. No review without its link; old links reconciled
- [x] R1.7. A failed launch cannot block a sound build
- [x] R1.8. Unique, verified reviewer, build and head
- [x] R1.9. Every review joins one delivered list
- [x] R1.10. Restart-safe starts, rows and outcomes
- [x] R1.11. Widening covers newly required reviews
- [x] R1.12. Escalation delivery is retried and reconciled
- [x] R1.13. Authenticated architect route
- [x] R1.14. Missing test cases
- [x] R1.15. Test: the builder receives one list
- [x] R1.16. Test: widening for a required review
- [x] R1.17. Test: the checker sees the partial critical
- [x] R1.18. Test: full escalation delivered once
- [x] R1.19. Test: stops, levels and gates kept together

How each was fixed (session 5):

- R1.1, R1.13 and R1.12 together (one route): the escalation goes as a Bridge question with firstmate's own id, and its receipt is the Bridge's number for it (`asked=<id>@<to>#<n>`). `fix-ruling` reads the architect's answer from the Bridge itself (new read-only `bin/fm-bridge-chat.py question <n>`, GET `/api/mail/questions/<n>`, the same Bridge `fm-bridge-chat.py` already reads), needs the question put to `By:`, the reply from `By:`, and the reply naming each accepted finding (and the part's words), and stores the reply's id and sha256; the merge check reads the Bridge again and needs the same reply, so an unreadable Bridge or a changed answer is Blocked. The forge-host denylist is gone: the link's host proves nothing either way, so a write-up on the spec's issue is fine. A failed or cut-off send is retried with the same question id (the Bridge takes an id once) up to five tries; `fm-session-runner.sh escalate <task>` sends it at once; an undelivered link note is sent again at each refusal, and the refusal says which notes arrived. Reason for reading the Bridge rather than the inbox note the reply also arrives as: every file in the home is writable by the same user, the Bridge is not. Tests: `test_merge_shows_fixed_accepted_or_blocked` (waiting answer, builder's answer, answer not naming the finding, changed answer, unreadable Bridge, forge write-up accepted), `test_two_failures_escalate_once` (failed then delivered, restart after the Bridge took it, lost answer; one question asked), `test_unproven_links_block_only_their_build` (an undelivered note sent at the next refusal).
- R1.2 and R1.10 together (both are restart boundaries of one check): an answer is first written to a private file, its sha256 and the prompt's sha256 go into an `answered` line, and only then is it saved; a restarted attempt uses a saved answer only when both sums still match, so a planted, well-formed answer is ignored and the reviewer asked again. A verdict recorded but whose outcome was cut off is finished from that verdict (its answer and prompt matching the findings line), never judged again. `started` and `recorded` lines mark that the attempt's `review.started` and `review.findings` ledger records were written, and a resumed check or a relaunched review (`fm_review_link_started`) writes a missing one once. The verdict now also checks the prompt's sum. Tests: `test_fix_check_once_per_head` (rerun, planted, answered, unstarted, unsaved) and `test_review_is_linked_to_its_build_before_it_starts` (a relaunch writes the missing `review.started` once).
- R1.3: a fix check's findings line now holds `findings_sum` (the round's critical findings as they stood), `ruling_sum` (the ruling in force, or empty) and `checked`; a pass whose findings or ruling changed since is Blocked ("check again"), without being demoted as a pass with no proof. Test: `test_merge_shows_fixed_accepted_or_blocked` (a narrower ruling, an edited finding).
- R1.4: a merge check that refuses a record the version before reads as a pass holds it (`proof_hold=verdict: ...`, `state=error` for the version before, `held_state=pass` for this one), and lifts that hold itself at the next merge check that finds every finding Fixed or Accepted; a review now holds every build it names from its launch, proven or not, until its findings are handed over, and the handover lifts the hold once nothing else holds the build. Tests: `test_merge_shows_fixed_accepted_or_blocked` (verdict-narrow is held for the version before), `test_review_is_linked_to_its_build_before_it_starts` (a proven review holds its build until the handover).
- R1.5 and R1.8 together (both are about which review counts): the merge check now asks of every proven review of the build that it judged this pull request and that every profile it ran on (relaunches add a `profile` line) is still distinct; a clean last round holds only for the head it read, unless the only later commits are merges (the base branch merged in). Distinct now means another maker where both makers are known (from the model name, else a one-maker harness), else both models known and different once prefix, date and spelling are set aside, on another harness. A task named in the brief no longer settles two builds on one branch, and recovery needs a head the reviewer's brief named (`instructed: true`; the brief now names the head even for an unproven link).
- R1.6 and R1.7 together (both are about which attempts block): no review launches without its link (a resolve or write failure refuses the spawn); a review worker whose task record names the build but has no link line (one from before links) gets a `<task>@legacy` missing line and blocks until firstmate hands it over with `--review`, which proves it from its own task record; launch-failed attempts no longer block.
- Tests for these four: new `test_review_counts_only_for_its_build_head_and_reviewer` (another pull request, a relaunch on the build's maker, a clean round then a change, a clean round then only a base-branch merge, a failed launch, a legacy reviewer), `test_unproven_links_block_only_their_build` (a named task with two builds on the branch, a head the reviewer was never told to read), `test_fix_check_is_linked_and_recorded` (another spelling, another model of the same maker), `test_review_is_linked_to_its_build_before_it_starts` (a link that cannot be written launches nothing).
- R1.9 and R1.15 together (one list, delivered): a handover with `--review` must name every review of the round not yet handed over, not just the latest; every proven review of the build must have its findings handed over before the merge (no longer only each round's latest); each review gets its own `review.findings` record with `list` (the list's own record alone opens or closes the round, new `--list` in `fm-fleet-ledger.sh`); a build not run session by session gets the one list as one message in its steering inbox (`fm_task_inbox_write_idempotent`, so a re-run never sends it twice), recorded as `delivered` on the handover, and a failed write wakes firstmate; the argument cap on `review` is gone. Test: `test_one_list_per_round` (three reviews, naming only the latest or leaving one out is refused, one delivered message holds every finding, a late review keeps the merge closed).
- R1.11 and R1.16 together (widening for a required review): the fix check refuses to run (an error, no failed fix, checker not asked) while a review of the build is not yet handed over, and a pass records the build's reviews as they stood (`reviews`), so a review asked for later makes the pass stop counting (a scope change: Blocked and held for the version before, not demoted); the merge also stays closed on the review itself. Test: new `test_a_required_review_widens_the_check`.
- R1.14, R1.17, R1.18 and R1.19 (the test gaps, by name): the list delivered to the builder is `test_one_list_per_round`; the checker's prompt for a partial critical is `test_partial_critical_is_checked` (it captures the installed checker's prompt and asserts the finding and its answer line); the whole delivered escalation (full head, both outstanding findings, how to accept) and a restart after the Bridge took it but before the receipt (`restart`, `lost`) are `test_two_failures_escalate_once`; the new paths together are new `test_new_paths_keep_stops_levels_and_gates` (one list refuses a reviewer that is not independent, which the handover now refuses; a stop outlasts a widening review and is asked once; the light level refuses a second round given as one list). Unchanged happy paths were not rerun for these.

## Review round 1 fix check

Findings: the task's private `fix-check-1.md` (6, numbered as there; each is the part of a round-one fix the check found not done).

- [x] F1.1. An approval must explicitly accept the finding and its scope
- [x] F1.2. A restarted check binds its reviewer profile
- [x] F1.3. A pass with no recorded scope does not count
- [x] F1.4. The merge keeps the hold until the verdict clears; spawn holds before launch
- [x] F1.5. Only base-branch merges keep a clean round; relaunch records its profile or stops
- [x] F1.6. A legacy reviewer whose link cannot be written still blocks

How each was fixed (session 6):

- F1.1: the architect's reply on the Bridge must hold `ACCEPT <id>` (whole) or `ACCEPT <id> PART: <the part>` for each accepted finding, with the ruling entry's own scope, and every other line naming the finding must be such a line (`_fm_rp_reply_accepts`); a mention, a rejection, a take-back or another scope accepts nothing. The escalation tells the architect the form. Reason: a free-text mention could not tell approval from rejection. Test: `test_merge_shows_fixed_accepted_or_blocked` (a rejection, a part where the ruling says whole, an accept taken back, all refused storing nothing).
- F1.2: the `answered` receipt now also binds `profile` (`<harness>/<model>`), and a cut-short check is taken up only by the same reviewer profile its link names (with no relaunch `profile` lines); on another profile the check is a new attempt linked to the profile that runs it, and a receipt naming another profile is not adopted. Test: `test_fix_check_once_per_head` (new `other-answer`: asked again; new `other-profile`: a new attempt linked to its own profile).
- F1.3: the scope checks are no longer conditional: a pass counts only when its findings line holds `findings_sum`, `ruling_sum`, `reviews`, `checked` and `prompt_sum`, and all still match; a pass recorded without them is Blocked "records no scope; check again" (held for the version before, not demoted). Test: `test_merge_shows_fixed_accepted_or_blocked` (a findings line with only the answer's checksum).
- F1.4: the merge check no longer lifts a hold before judging: the hold stays (this version reads through `held_*`), a hold over review evidence is judged by the link check, a verdict hold by the verdict, and the hold is lifted only once every check has passed, just before the merge; a hold with no review evidence to judge it by still refuses. A fresh review now holds the builds it names right after its link line and before the worker starts, and a hold that cannot be written (or a record that is not a plain file) refuses the spawn, which marks the link launch-failed. Tests: `test_merge_shows_fixed_accepted_or_blocked` (verdict-narrow: the record never shows `state=pass` at any forge read during the second merge check), `test_review_is_linked_to_its_build_before_it_starts` (held at the launch; a build that cannot be held launches nothing).
- F1.5: a clean last round holds past its head only when every first-parent commit since is a merge whose other parents are all on the base branch (the task's `base_branch`, else origin's default, else main or master, as the build's local copy knows it) and the merge changes nothing of its own (`git diff-tree --cc` empty); a merge of any other branch, an edited merge, or an unreadable base blocks (`_fm_rp_only_base_merges`). A relaunched review now records a new harness or model before its worker starts, and a relaunch that cannot record it stops (committed with F1.4, in `bin/fm-spawn.sh`). Tests: `test_review_counts_only_for_its_build_head_and_reviewer` (new `clean-other-merge` and `clean-edited-merge` refused; `clean-merged` merges only with the base branch holding the merged commit), `test_review_is_linked_to_its_build_before_it_starts` (a relaunch whose profile cannot be recorded relaunches nothing).
- F1.6: a legacy reviewer (its task record names the build) whose `<task>@legacy` link line cannot be written now adds its own refusal line instead of being dropped, so the merge is refused and held; and a reviewer counts as linked only by a line of its own that names this build and whose launch did not fail. Test: `test_review_counts_only_for_its_build_head_and_reviewer` (new `legacy-unwritable` and `legacy-failed-launch`, both refused).

## What exists today

- A review worker is a fresh ship or scout whose brief carries `Review of: <task id or PR URL>` (`bin/fm-dispatch-facts-lib.sh` `fm_facts_read`).
  `bin/fm-spawn.sh` resolves it with `fm_facts_review_task` (a task id as written, else the task whose `dispatch.outcome` or `pr=` names the URL) into `review_of=` and `review_of_task=` in the reviewer's meta, and writes one `review.started` ledger record (`of`, `pr`, `round`) only on a fresh launch.
  When the builder has not yet recorded `pr=` (it paused with "ready for the gate" instead of `done`), `of` and `round` are `null` and nothing links the review to its build.
  `review_of` is read by the review-turns trial (`bin/fm-review-turn-lib.sh`, `bin/fm-moves.sh`, `bin/fm-control.sh`) until 3 January, so its meaning must not change.
- `bin/fm-session-runner.sh review <task> <findings>` writes `data/<id>/review-<n>.md`, files round two's other findings as bugs, writes `review.findings`, and calls `fm_fix_check_require` when the last round has a critical finding.
  It refuses a task that is neither a run nor a spec build ("is not a session-by-session build"), so a small build without a spec build section gets no recorded round, no `review.findings`, and no fix-check record.
- Round two writes a partial finding as `critical: partial:` only when round one had a critical finding and the home has a reviewer (`unmet=1`); otherwise it is written `partial:` alone.
  A line written `- partial: critical: ...` is read as partial with the text `critical: ...`, labelled `partial: critical: ...`, and `fm_fix_check_findings`, which matches `R2.<k>. critical:` right after the id, never sees it; `critical` stays 0, so no check is even required.
- `state/<id>.fix-check` (round two or light round one) and `state/<id>.fix-check-one` hold `required`, `round`, `by_hand`, `base`, `state`, `fails`, `fail_head`, `head`, `pass_head`, `reason`.
  `bin/fm-pr-merge.sh` refuses while `required=1` and `state!=pass` or `pass_head` is invalid, refuses `state=stopped`, and pins the forge's head match to `pass_head`.
  Nothing proves that a `state=pass` came from a fix check: a hand edit to `state=pass` with a `reason=` merges.
- `fm_fix_check_run` keeps each prompt and answer as `data/<id>/fix-check/<n>.prompt.md` and `<n>.answer.md`, short-circuits "already passed" when `pass_head` equals the live head, and refuses a head it already failed at.
  The second failure sets `state=stopped`, runs `<board command> tell --to architect-<repo> <note> --id fixcheck-<id>` with its output thrown away, and only on a failed send wakes firstmate.
- `fix-ruling` (#112) stores `data/<id>/fix-ruling` as `round=`, `base=`, `ruling=<https link>`, then tab-separated `entry=<id> <deferred|settled> <ref> <part> <reason>` lines, bound to the record's round and base.
  It narrows what the reviewer judges and grants one more check after a stop; it never passes a check, but nothing at the merge check reads it, and nothing checks who wrote it or whether the link is the architect's.

Replay evidence, read only from the ripplez second mate's home (never written):

- The "missing linkage" build: a small build with a `Spec:` line but no spec build section.
  Its review and a hand-launched "fix check" scout were both recorded `review.started` with `of: null` and `round: null`; no `review.findings` was ever written; its `fix-check-one` record was set to `state=pass` by hand with a `reason=` naming the scout's report; the pull request merged.
- The "two failed checks" build: round one had three critical findings.
  Two hand-launched check scouts failed (the first on all three, the second on the one that was reworked); the architect accepted the rest by Bridge notes; the builder's own status line called two findings "accepted"; the `fix-check-one` record was set to `state=pass` by hand with a `reason=` naming the notes (a copy taken before the edit was kept); the pull request merged.
  Nothing counted the two failures, nothing proved the escalation reached anyone, and the merge check could not tell the accepted findings from fixed ones.

## Plan

### Shared decisions

- One owner for the new contract: a new sourced library `bin/fm-review-proof-lib.sh` owns the link record, the link proof, and the per-finding verdict (Fixed, Accepted, Blocked).
  `bin/fm-fix-check-lib.sh` keeps the check, its record and the ruling file; `bin/fm-pr-merge.sh` calls the verdict and prints it; `docs/configuration.md` "Review rounds" gets the operator view and points at the library header for the record format.
  Reason: the merge check, the `review` handover, `fm-spawn.sh` and a new read-only `fm-session-runner.sh proof <task-id>` command must all reach the same verdict, so it is stated once.
- The link record is the append-only `data/review-links.jsonl`, one JSON line per attempt, written under `state/.review-links.lock`:
  `{"v":1,"at":<epoch>,"kind":"review"|"fix-check","attempt":"<reviewer task>@<spawn_gen>" or "<builder>:fix-check:<n>","reviewer":{"task","harness","model"},"builder":<task or null>,"candidates":[...],"spec":<owner/repo#N or null>,"pr":<url or null>,"head":<full sha or null>,"round":<n or null>,"link":"proven"|"missing"|"ambiguous"|"not-independent","why":<text>}`.
  A later line with the same `attempt` and `"event":"relinked"` or `"event":"findings"` adds to it; nothing is ever rewritten, so historical evidence is kept.
  Reason: an unlinked review has no builder whose directory could hold it, and the merge check must find it by the pull request's URL.
- "Proven" means firstmate's own records and the forge agree on exactly one builder; text a builder writes (status lines, PR body, comments, commits, worktree files) is never read as evidence.
  The builder is the one ship task in this home whose meta `branch=` equals the PR's `headRefName` and whose project remote is the PR's repository, read from the forge with `gh pr view <url> --json headRefName,headRefOid,url`; a `Review of: <task id>` must name that same task.
  Zero matches is `missing`, two or more is `ambiguous`, and a forge read that fails is `missing` with the reason.
  The spec is the builder's meta `spec=` (firstmate's own record), else `fm_facts_pr_spec` of the URL; the reviewer's brief is never asked, so a review with or without a `Spec:` line links the same.
  The head is the full `headRefOid` read at dispatch.
  The round is one more than the builder's handed-over rounds (`data/<builder>/review-<n>.md`), as `fm-spawn.sh` counts today.
- A distinct reviewer is a different task from the builder, and either a different harness or, both models being known, a different model from every model the builder was dispatched on (`data/dispatch-record.jsonl`); anything else is `not-independent`.
  Reason: "independent" must be checkable from firstmate's own dispatch records, and the review rule already routes Claude builds to GPT, so honest reviews are never refused by it.
- `review_of=` and `review_of_task=` keep their exact meaning and are written as today; the link is extra.
  Reason: the review-turns trial reads them until 3 January.
- Every block is written so the version before also refuses the merge: when the new code finds a task's evidence unproven it writes `required=1`, a `state` other than `pass`, and a `reason=` into that task's `state/<id>.fix-check` (round two's file, which both versions read first), plus a new `proof_hold=<why>` key only this version reads.
  `state=error` is used, because the version before neither starts a check on it nor lets it merge, and its runner only waits for firstmate.
  A pass recorded by hand (`state=pass` without proof) is demoted the same way when the merge check or `proof` meets it.
  Reason: "leave unproven merges blocked across rollback".
- Records stay readable by the version before (AGENTS.md "How we work"), proved per record in each item's test: new keys in `state/<id>.fix-check` are ignored by `sed -n s/^key=//p` readers; new tab fields after the fifth in `entry=` lines are ignored by `awk -F '\t'` readers that use `$1`..`$5`; new `by=`, `answer_to=`, `sum=` lines in `data/<id>/fix-ruling` are ignored by readers of `ruling=`, `entry=`, `round=`, `base=`; new members in `review.started` and `review.findings` are optional additions to version 2 records; `data/review-links.jsonl` is a new file the version before never opens.
- Builds already under way when this lands: a review dispatched before it has no link line, so it adds no block (nothing is invented); a fix-check pass recorded by the version before is accepted only when a unique proven match recovers it (one `<n>.answer.md` that parses as `VERDICT: pass` for that round's findings, whose prompt names `pass_head`'s first 12 characters and the record's base), else it is Blocked with the command that re-runs the check; a ruling stored before this version, lacking the new fields, excuses findings from the check as before but shows them Blocked until re-recorded.
  Unrelated builds are untouched, because every block is keyed to one task or one pull request URL.
- Proof runs only in temporary homes with synthetic tasks and fake `gh`, board and reviewer programs, as the existing tests do; fixture names are neutral (`acme/webapp`, `build-1`, `review-1`).

### 1. Link each review and fix check

Approach:
- `bin/fm-review-proof-lib.sh`: `fm_review_link_resolve <state> <data> <review-of value> <reviewer task> <harness> <model>` prints the link object; `fm_review_link_append` appends it under the lock, skipping an `attempt` already present (a relaunch, a retried spawn of the same generation, or a restart never adds a second line).
- `bin/fm-spawn.sh`, fresh launch with a `review-of` fact: resolve the link before the launch, add one plain line to the launch brief overlay naming the builder task, pull request, full head and round under review (or that it could not be linked and why), and after a successful launch append the link line and write `review.started` with new members `head`, `attempt`, `link`, `reviewer` (`{harness, model}`); `of` and `round` are filled from a proven link, so the record is no longer `null` when the builder lacked `pr=`.
  The existing `review_of`/`review_of_task` writes and the ledger call stay where they are.
- A link that is `missing`, `ambiguous` or `not-independent` does not refuse the launch (the review is still wanted and other work keeps moving): it appends one `check: review-link <attempt>` wake naming what is missing, and tells the spec's architect (the spec from the reviewer's own meta, else the PR's repository name) once with `<board command> tell --to architect-<repo> <note> --id reviewlink-<attempt>`, recording the send's exit and output in the link line (`told`), falling back to the wake when no board command exists or the send fails.
  For `ambiguous`, every candidate builder gets the `proof_hold`; for `missing`, the hold is written by the merge check of the task whose PR the line names (below).
- `bin/fm-session-runner.sh review`: accepts any ship task with a recorded PR or a `done` line, not only spec builds (the not-run path that exists for one-conversation spec builds), so a small build's round is recorded, its checklist written and `review.findings` emitted.
  New option `--review <reviewer task>` names the attempt; without it, the unique proven review attempt for this builder and round with no findings yet is used, and zero or several refuse with the candidates listed.
  The handover appends `"event":"findings"` to that attempt (refusing a second handover of the same attempt), and `review.findings` gets `review` (the attempt), `head` (the reviewed head) and `critical`.
  The fix check's `base` becomes the attempt's reviewed head when the link is proven (the commit the reviewer actually read), else the branch tip as today.
  An unlinked attempt named with `--review` is re-proved now; a unique proven match appends `"event":"relinked"` and clears that `proof_hold`.
- Fix checks: `fm_fix_check_run` resolves and appends a `kind: fix-check` link for attempt `<builder>:fix-check:<n>` (builder from the task itself, PR from meta, head from the forge, round from the record, reviewer from `_fm_sr_review_profile`) before the reviewer runs; a `not-independent` profile is an error, not a check.
  It writes `review.started` (`kind: "fix-check"`, `task` and `of` the builder) and, with its verdict, `review.findings` (`kind: "fix-check"`, `to_fix` the findings still open, `filed` 0) for that attempt.
- Merge check (`bin/fm-pr-merge.sh`, beside the fix-check block, which now gets `DATA`): `fm_review_proof_links <state> <data> <task> <pr-url>` refuses, naming each, when any line names this PR or this task as a candidate with a link other than `proven`, or when a proven `review` attempt of this task has no findings handed over; it writes the `proof_hold` before refusing.
  Fix-check attempts are judged by item 3, not here.

Decisions:
- Link at dispatch, never refuse the dispatch: the spec asks that missing evidence block the merge and reach the architect while unrelated work keeps moving; refusing the review would also stall the very build it reviews.
- No new review requirement: a task with no review attempt and no fix-check record merges as today; only reviews that happened must be linked and handed over.

Built (session 2), and where it differs from the approach above:
- The link line is written after the launch, as planned; the launch brief gets one `Review link:` line naming the build, pull request, head and round (or why it could not be linked).
- An unproven link at spawn holds every build it names at once (`fm_review_link_hold_named`), not only at the merge check, so a rollback before that merge check still refuses them.
- The hold keeps the record's own `required` and `state` as `held_required` and `held_state`; `fm_fix_check_get`/`fm_fix_check_set` and `_fm_fc_rec` read and write through them while `proof_hold` is set, so a real check under a hold keeps working and the file still says `required=1`, `state=error` to the version before.
- `review` without `--review` uses the latest review of that build and round with no findings yet, rather than refusing when there are several: a retried review replaces the earlier attempt of its round, and the merge check asks only that each round's latest proven review has its findings handed over. With no recorded review at all the handover goes ahead unlinked (a review not launched through `fm-spawn.sh` cannot be linked).
- The merge check re-proves a missing or ambiguous attempt only when the head the reviewer was given is known; a review whose head was never read stays blocked (the missing-linkage replay).
- The fix check's base is the head the linked review read when it is proven and in the build's copy, else the branch tip as before.
- Quick-check gaps (session 4): the link line moved before the launch, with a `launch-failed` line when the spawn then fails (such an attempt is asked for no handover); recovery needs the reviewed head to be the build's; the merge check tells the architect of each refusing attempt once, and a `told` line carries `about` (`link` or `findings`).
- Tests went into the existing files instead of a new one, because their fixtures already build homes, fake forges and launches: `tests/fm-fleet-ledger.test.sh` (spawn), `tests/fm-pr-merge.test.sh` (merge, handover, fix check), and the one changed case in `tests/fm-session-runner.test.sh`.

Test: `tests/fm-fleet-ledger.test.sh` `test_review_is_linked_to_its_build_before_it_starts` and `test_review_that_cannot_be_linked_holds_only_its_builds`; `tests/fm-pr-merge.test.sh` `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_fix_check_is_linked_and_recorded` and `test_fix_check_once_per_head`.
Planned test (kept for reference): new `tests/fm-review-proof.test.sh` - `test_review_link_*` cases in a temporary home with fake `gh`: a review spawned with and without a `Spec:` line links to the one builder by branch, records the full head and round, and writes exactly one `review.started` through a relaunch and a retried spawn; a builder without `pr=` still links (the missing-linkage replay); two builders on one branch name is `ambiguous`; a same-model reviewer is `not-independent`; each unproven case wakes firstmate, tells the architect once, and the actual `bin/fm-pr-merge.sh` refuses only that task's PR while a second, unrelated task still merges; a proven review with no findings handed over refuses until `review --review` hands them over, which writes one `review.findings` with the attempt.
Readable by the version before: once, outside the committed tests, the base commit's `bin/` (d6adc5e4) is run in a temporary root against the records this item writes (the merge still refuses on the `proof_hold` record, `review` and the ledger reader still work), and the result goes in the PR evidence.
Risk: concurrency (several spawns and handovers append to one file at once; the lock and the attempt key keep one line each).

### 2. One list, one check per head, proven escalation

Approach:
- Partial critical (backlog point 2 of the runner gaps): in `fm_session_runner_review` a round-two line that carries `critical:` anywhere in its leading labels (`partial: critical:`, `critical: partial:`, `[partial] [critical]`, any case) is critical whatever `unmet` says, and is written `- [ ] R2.<k>. critical: partial: <text>` so both versions' `fm_fix_check_findings` see it; the implicit rule (partial counts as critical when round one had one and the home has a reviewer) stays.
  A home with no reviewer still requires the check for an explicit critical, as for any round-two critical today, so the merge stays blocked rather than unchecked.
- One consolidated list: each round's checklist (review findings plus open quick-check gaps) stays the one `review-<n>.md`, and each failed check's open findings stay the one `fix-check-<n>.md`; both go to the same builder task (a run's next session, or `fm-send` for a not-run build, which the command's output names).
  A second handover for the same round of the same builder is refused, naming the first, so two reviewer reports become one list rather than two.
- One check of the corrections on the new head: the claim keeps its unique `attempt`; a restart that finds `state=running` with a dead owner and the same head, or `queued` within the window, re-runs nothing that already wrote an answer for that head (it adopts the answer if `<n>.answer.md` for that head exists and parses, else runs once).
  The prompt names the affected paths: the files each finding names and the files the corrections change; files changed outside the findings' paths are listed as new scope, and the reviewer adds one `SCOPE: clear` or `SCOPE: <problem>` line; a scope problem fails the check as one more open `F<round>.<k>` line marked `new scope:`.
  "Widening for required reviews": a level that still has a round two keeps asking for it before the merge, as today.
- Two failures: the second failed check sets `state=stopped` (no automatic retry, as today) and sends exactly one escalation per stop: `<board command> ask --from <roster id> --to architect-<repo> --id fixcheck-<id>-r<round>-<fails> <text>`, where the text lists every outstanding finding (its id, words and why it is not fixed) and the full head.
  The record gains `escalation=<id>`, `escalation_sent=<epoch>` or `escalation_failed=<why>`, and the text and the board command's output are kept as `data/<id>/fix-check/escalation-<round>-<fails>.md`; a pass that meets a stop with no `escalation_sent` sends it once more (a restart between the stop and the send), and a failed send wakes firstmate with the whole text, as today.
  The run's stop and the merge refusal both name the escalation and whether it was delivered.
- Stricter stops stay: a stopped check still refuses another review round, `go-on` does not touch it, and a ruling still grants exactly one more check.

Decisions:
- `ask` replaces `tell` for the stop note so the architect's answer has an id firstmate itself issued, which item 3 requires a ruling to answer; the id names round and failure count, so one stop sends one escalation and a later stop sends its own.
- New scope is judged inside the one check rather than by a further review round, because the spec asks for one check on the new head and no new review requirement.

Built (session 3), and where it differs from the approach above:
- Labels are read in a loop, so `partial: critical:`, `critical: partial:`, `[Partial] [CRITICAL]` and mixes all come out `critical: partial:`; in round one the partial label is dropped and the finding stays critical. The "no reviewer" note now counts only plain partial findings, since an explicit critical one is always checked.
- One list per round: a round with several reviews not yet handed over refuses a handover that does not name each (`--review` may be given more than once and must take in the round's latest); every named review gets its `findings` line with `list` (the review that stands for the list), and the one `review.findings` record carries `joined`. A review of a round already handed over is refused, naming that handover. Reason: refusing two separate lists without a way to make one would leave the later review's findings unhanded and the merge blocked for good.
- The handover now makes `data/<id>/` itself; a small build with no data folder silently lost its checklist before.
- One check per head: the latest fix-check attempt at this head with no verdict is taken up again with the same number (no second `review.started`); a whole answer it left is used without asking the reviewer again. A check that ends without a verdict records `error` on its attempt, so the next is a new attempt.
- New scope is judged only when the findings name file paths; findings naming none leave the whole diff in scope, so existing checks are unchanged. The `SCOPE:` line is required only when new-scope files are listed. A problem becomes `F<round>.<last+1>. new scope: ...`.
- Escalation uses `ask --from <climb-board-as>` when the home names a roster id, else `tell` with the same question id, because homes without a roster id had only `tell` before and would otherwise lose delivery. The stop (with `escalation=`) is recorded before the send; `escalation_sent=`/`escalation_to=` or, after the wake is queued, `escalation_failed=` follow. The fix-check command and every runner pass send one still pending; a failed send is not retried (firstmate has the wake with the text).
- Test helper `wait_fix_state` in `tests/fm-session-runner.test.sh` now also waits for a stop's escalation to settle, since the stop is recorded before the send.

Test: `tests/fm-pr-merge.test.sh` `test_partial_critical_is_checked`, `test_fix_check_once_per_head`, `test_new_scope_widens_the_check`, `test_two_failures_escalate_once`, `test_one_list_per_round`; plus the existing fix-check and review tests named below, each run once and passing.
Planned test (kept for reference): `tests/fm-review-proof.test.sh` - `test_partial_critical_*` (every label order is written `critical: partial:` and is checked, with and without round one's critical findings and with no reviewer installed); `test_fix_check_once_per_head` (a restart mid-check adopts the answer and spends one attempt; the same head is never judged twice); `test_new_scope_widens_the_check`; `test_two_failures_escalate_once` (the two-failed-checks replay: the second failure stops, sends one `ask` whose text holds the outstanding list and full head, records delivery, sends nothing more on later passes or a restart, and a failed send wakes firstmate with the text).
The existing `test_review_rounds`, `test_round_two_fix_check`, `test_fix_check_ruling` and `test_fix_check_gates_the_merge` are run once to show nothing they cover changed.
Risk: concurrency (a detached check, a runner pass and firstmate's own command can meet one record; everything stays under the session-runner lock and the attempt claim).

### 3. Fixed, Accepted or Blocked at the merge check

Approach:
- Proof of a pass: `_fm_fc_pass` also records `pass_n=<n>`, `pass_sum=<sha256 of <n>.answer.md>` and `pass_reviewer=<harness>/<model>`; the short-circuit "already passed at this head" applies only when that proof verifies.
- `fm_review_proof_verdict <state> <data> <task> <head>` prints one line per finding of the checked round, `<id>\tFixed|Accepted|Blocked\t<why and evidence path>`, and a last line `VERDICT: clear|blocked`:
  - Fixed: the latest verified pass (answer file present, sum matching, parsing as a pass of exactly that round's findings less those accepted whole, its link line `proven` and distinct, its head equal to `<head>`) marks it `FIXED`.
  - Accepted: a verified ruling entry excuses it whole; one excused in part is Fixed for the rest and Accepted for the part, shown as both.
  - Blocked: everything else, each with its reason: no check, check failed or errored, pass at another head, pass with no proof (a reset by hand), ruling missing a field, ruling not firstmate's, ruling not the architect's, ruling for another round or base.
  Missing, ambiguous or not-independent links from item 1 add their own Blocked lines.
- A ruling verifies only when all hold: the file's sha256 equals `ruling_sum=` in the fix-check record, which only `fm_fix_check_rule` writes (a file planted without the command, or edited after it, fails); its round and base equal the record's; it has `By: architect-<repo>` equal to the spec's architect from firstmate's own task record (`_fm_fc_architect`); it has `Answer-to: <escalation id>` equal to an escalation firstmate itself recorded as delivered for this round and base whose outstanding list names that finding; its `Ruling:` link is https and not on a forge (github.com, any host in `config/github-hosts`, the project's own forge host), so no pull request, comment, commit or file a builder can write is accepted as the decision; and each entry has its reason, `risk: <residual risk>`, `owner: <owner>` and a follow-up https issue link (`deferred <link>`, or `settled <ref> | follow-up <link>`).
  `fix-ruling` refuses at once anything it can check itself (missing field, wrong architect, forge link, unknown or undelivered escalation) and stores nothing; a mailbox name with no link, or a link with no `Answer-to`, is refused.
- Merge check: replaces the bare `state=pass` test with the verdict at the live head (still pinned with `--expected-head` as today); it refuses on `VERDICT: blocked`, printing the table, and on a hand-set pass demotes the record to `state=error` with `proof_hold` before refusing, so the version before refuses too.
  A changed head after a pass is Blocked ("passed at X, the pull request is at Y"), as the pin already refuses.
- Show: `bin/fm-session-runner.sh proof <task-id>` prints the same table and the evidence paths (exit 0 clear, 1 blocked, 2 usage); the run report and the stop note include the table; no new dashboard.
- Exceptions never count as passes: an Accepted finding is never written into a pass's answer or counted as `FIXED`, the reviewer prompt still says what is excused, and the excused file stays beside each answer.

Decisions:
- Authority for Accepted is the chain firstmate alone can create: its own escalation id, delivered, answered by the spec's architect, recorded through `fix-ruling` with its sum in firstmate's own record; a `By:` name alone, a builder's status line, or a ruling in a pull request or comment proves nothing.
  Residual risk, stated in the PR: every agent on the Mac runs as one user, so a process that rewrites both the ruling and firstmate's own record together is not stopped by this; the check stops planted text, hand resets and stale rulings, which is what the replays show.
- A ruling recorded before a stop (with no escalation to answer) is refused; reason: the stop's escalation is the one place firstmate asks the architect about these findings, and a ruling must answer it.

Built (session 4), and where it differs from the approach above:
- The verdict lives in `bin/fm-review-proof-lib.sh` ("THE VERDICT", "RULING AUTHORITY"), shared by the merge check and the new `fm-session-runner.sh proof <task-id>`.
- A pass is proven by its fix-check attempt's findings line, which now carries `sum` (sha256 of `<n>.answer.md`), not by new keys in the fix-check record; the record's `pass_head` must still match. The fix check's "already passed" short-circuit applies only to a proven pass, so a pass set by hand or by the version before is checked again.
- Delivered escalations are kept as `asked=<question>@<to>` in the fix-check record (the latest stop's `escalation=` is overwritten by a later stop); a ruling's `By:` must be the `<to>` of its `Answer-to:` question, and each finding it names must be in that question's outstanding list.
- A ruling without `By:` and `Answer-to:` is still stored and narrows the check, as #112 does, but its findings stay Blocked; a ruling naming either is refused, storing nothing, unless the whole authority chain holds. Reason: keeps #112's early narrowing (a ruling after one failure) working while Accepted needs firstmate's own chain.
- No recovery of a version-before pass from answer files: answer files are as writable as the record, so such a pass is Blocked and the check re-run, the safer of the two.
- A demoted pass gets `state=error`, `demoted=` and `reason=`, keeping `pass_head` as evidence; a pass proven for its own head but not the current one is not demoted.
- The refusal keeps the old phrases ("have not passed their fix check", "not the expected head ... again for the new head") and prints the table under them.

Test: `tests/fm-pr-merge.test.sh` `test_merge_shows_fixed_accepted_or_blocked`, through the actual `bin/fm-pr-merge.sh`: a repeated failure is Blocked; a planted ruling, an edited ruling and a stale ruling stay Blocked; a forge link, a mailbox name alone, another mailbox, an unasked question and a missing residual risk are refused storing nothing; mixed rulings merge only with R2.1 Accepted, R2.2 Fixed with a part Accepted, R2.3 Fixed; a pass at an old head is Blocked after a push; `proof` shows the lines; a ruling with no authority leaves its finding Blocked; the replays' hand-set pass is refused and demoted so the version before refuses too.
Planned test (kept for reference): `tests/fm-review-proof.test.sh` - `test_verdict_*` through the actual `bin/fm-pr-merge.sh` with fake `gh`: a pass at an old head is Blocked after a push; mixed rulings (one whole, one in part with the rest fixed, one unnamed and fixed) merge only with every line Fixed or Accepted; a planted ruling file, a ruling edited after recording, a ruling with a forge link, a ruling by another mailbox, a ruling with no `Answer-to`, and an old-format ruling all stay Blocked; a hand-set `state=pass` (the replays' reset) is Blocked and demoted so the version-before merge block also refuses; a repeated failure stays Blocked through a further pass; a pass recorded by the version before is recovered from its unique answer file, and two candidate answers are Blocked.
Risk: data (the merge check rewrites a hand-set pass in firstmate's record; a wrong demotion could block a good merge, never pass a bad one).

## Delivery notes

- Leave `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh` alone: ripplez #1248 changes them at the same time.
- Each item's version-before proof runs the base commit's scripts against that item's records in a temporary root, as item 1's test line says.
- The replays: two scripts kept under the task's private data folder (not committed) build each case in a temporary home with neutral names, run the version before's and this version's actual `bin/fm-pr-merge.sh` against it with fake `gh`, and print both outcomes; the PR description carries their results (the version before merges both, this version blocks both with the reasons, and the two-failed-checks case merges only once its rulings answer the delivered escalation).
- The PR description also says where later builds' evidence is kept (`data/review-links.jsonl`, `data/<task>/review-<n>.md`, `data/<task>/fix-check/`, `data/<task>/fix-ruling`, `state/<task>.fix-check`, the ledger's `review.*` records, and `fm-session-runner.sh proof <task>`), so firstmate can give the architect the live cutoff (the merge commit) and those locations for the next ten qualifying builds.
- Lint only the changed files with `bin/fm-lint.sh`'s linters; run `bin/fm-doc-audience-check.sh` after the doc changes; run each touched test file once.

## Sessions

- Session 1 (planning): read the spec, traced the review, fix-check, ruling, spawn and merge code and the two replay cases, wrote this plan.
- Session 2 (item 1, claude-opus-5-5): built `bin/fm-review-proof-lib.sh` and wired it into `fm-spawn.sh`, `fm-session-runner.sh review`, the fix check, the merge check and the ledger; item 1 passes its tests.
  Version-before proof (base d6adc5e4 run against this item's records, kept in the task's private data folder): its merge check refuses a held build, with and without a passed check under the hold, and its ledger writer appends beside the new members.
  What tried and failed: nothing reverted; the forge read first accepted a head-only answer as a branch name, now it needs the branch and head both.
- Session 3 (item 2, claude-opus-5-5): partial criticals, one list per round, one check per head with restart take-up, new scope, and one recorded escalation per stop; item 2 passes its tests.
  Tests run once each and passing: `tests/fm-pr-merge.test.sh` the five new tests plus `test_fix_check_gates_the_merge`, `test_review_links_gate_the_merge`, `test_fix_check_is_linked_and_recorded`, `test_fix_check_claims_one_attempt`, `test_invalid_fix_check_answers_keep_merge_closed`; `tests/fm-session-runner.test.sh` `test_review_rounds`, `test_round_two_partial_fix_moves_up_a_model`, `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_reads_the_builds_own_diff`, `test_fix_check_ruling_stays_with_its_round`, `test_ledger_records_quick_checks_and_review_rounds`, `test_gap_stays_until_recorded_fixed`, `test_light_critical_fix_is_checked_after_round_one`, `test_limits_wait_at_a_fix_check_handoff`, `test_stop_only_a_plan_can_fix_asks_the_architect`; `tests/fm-fleet-ledger.test.sh` its four review tests. Shellcheck clean on every changed `bin/` file (`bin/fm-pr-merge.sh` keeps one warning at its line 1699 that this build did not touch).
  Version-before proof (base d6adc5e4, kept in the task's private data folder): it reads a `critical: partial:` line as a critical finding, reads a stopped record carrying the escalation keys as stopped and refuses a further check, and its merge check refuses on `state=stopped`.
  What tried and failed: the first escalation recorded its failure before queuing the wake, so a reader could see the failure before firstmate was told; the order is now wake first. Case-only fixture names collided on the Mac's case-blind disk; fixtures are numbered instead.

- Session 4 (quick-check gaps G1-G6 and item 3, claude-opus-5-5): gaps fixed as listed above (commit 1045b3f8); item 3 built and passing.
  Tests run once each and passing: `tests/fm-fleet-ledger.test.sh` its four review tests; `tests/fm-pr-merge.test.sh` `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_fix_check_is_linked_and_recorded`, `test_fix_check_once_per_head`, `test_one_list_per_round`, `test_fix_check_gates_the_merge`, `test_two_failures_escalate_once`, `test_new_scope_widens_the_check`, `test_invalid_fix_check_answers_keep_merge_closed`, `test_fix_check_claims_one_attempt`, `test_merge_shows_fixed_accepted_or_blocked`; `tests/fm-session-runner.test.sh` `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round`, `test_fix_check_reads_the_builds_own_diff`, `test_light_critical_fix_is_checked_after_round_one`. Shellcheck on the changed files only: no new warnings.
  Version-before proof (base d6adc5e4, kept in the task's private data folder): it reads a demoted record as not passed (its merge check refuses any state but pass), and reads a ruling with `by=`, `answer_to=` and eight-field entries for its link and what it excuses.
  What tried and failed: the first verdict treated a pass proven at its own head but not the current one as unproven and demoted it; it is now judged at its own `pass_head`. A full `bin/fm-lint.sh` run was stopped at firstmate's request (the Mac was overloaded); only changed files are linted.

- Session 5 (review round 1, claude-opus-5-5): all 19 findings fixed in order, grouped where they were one fix, as listed under "Review round 1".
  Tests run once each at the end and passing: `tests/fm-pr-merge.test.sh` `test_fix_check_gates_the_merge`, `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_review_counts_only_for_its_build_head_and_reviewer`, `test_fix_check_is_linked_and_recorded`, `test_partial_critical_is_checked`, `test_fix_check_once_per_head`, `test_new_scope_widens_the_check`, `test_a_required_review_widens_the_check`, `test_new_paths_keep_stops_levels_and_gates`, `test_two_failures_escalate_once`, `test_one_list_per_round`, `test_merge_shows_fixed_accepted_or_blocked`, `test_invalid_fix_check_answers_keep_merge_closed`, `test_fix_check_claims_one_attempt`; `tests/fm-session-runner.test.sh` `test_review_rounds`, `test_round_two_partial_fix_moves_up_a_model`, `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_reads_the_builds_own_diff`, `test_fix_check_ruling_stays_with_its_round`, `test_ledger_records_quick_checks_and_review_rounds`, `test_light_critical_fix_is_checked_after_round_one`, `test_stop_only_a_plan_can_fix_asks_the_architect`; `tests/fm-fleet-ledger.test.sh` its four review tests. After the lint fixes, the two tests that drive the touched lines once more. ShellCheck on the changed files: no new warnings (`bin/fm-pr-merge.sh` keeps its untouched line-1750 warning).
  Version-before proof (base d6adc5e4, kept in the task's private data folder): it reads a verdict-held record as not passed and due, reads a ruling with `reply=`/`reply_sum=` for its link and entries, and appends a `review.findings` beside one carrying `list`.
  Replays rerun against this version (private data folder): both linked builds merge under the version before and are refused here; the same build run through this version merges only once the architect's answer on the Bridge names the accepted findings.
  What tried and failed: the verdict first demoted a proven pass whose ruling had only changed scope; scope changes now block without demoting. The view first dropped a fix check's `prompt_sum`, so a cut-off verdict could not be finished; it now keeps the whole findings line. The review hold check first ran only when the links file existed, so a reviewer from before links slipped through; it now also runs when a task record names the build.

- Session 6 (review round 1 fix check, claude-opus-5-5): F1.1 to F1.6 fixed in order, one commit each, as listed under "Review round 1 fix check".
  Tests run once each against the final code and passing: `tests/fm-pr-merge.test.sh` `test_fix_check_gates_the_merge`, `test_review_links_gate_the_merge`, `test_unproven_links_block_only_their_build`, `test_fix_check_is_linked_and_recorded`, `test_fix_check_once_per_head`, `test_a_required_review_widens_the_check`, `test_new_paths_keep_stops_levels_and_gates`, `test_two_failures_escalate_once`, `test_one_list_per_round`, `test_merge_shows_fixed_accepted_or_blocked`, `test_review_counts_only_for_its_build_head_and_reviewer`; `tests/fm-fleet-ledger.test.sh` `test_review_is_linked_to_its_build_before_it_starts`, `test_review_that_cannot_be_linked_holds_only_its_builds`; `tests/fm-session-runner.test.sh` `test_round_two_fix_check`, `test_fix_check_ruling`, `test_fix_check_ruling_stays_with_its_round`. ShellCheck on the changed files: no new warnings beyond the files' usual `A && B || C` notes (`bin/fm-pr-merge.sh` keeps its untouched warning, now at line 1760).
  Version-before proof: the only record this session changes is the `answered` line of `data/review-links.jsonl` (a new `profile` key), a file the version before never opens (no script of base d6adc5e4 names it); the fix-check record and the ruling keep their keys.
  What tried and failed: the first F1.4 spawn test asserted with a fixed-string grep anchored by `^`, which never matched; the escalation's new wording first broke `test_two_failures_escalate_once`'s old phrase, now updated.

## Last good commit

- 160ebe1b - item 1 (link each review and fix check).
- a3963412 - item 2 (one list, one check per head, proven escalation).
- 1045b3f8 - item 1 quick-check gaps G1-G6.
- e447d3fc - item 3 (Fixed, Accepted or Blocked at the merge check).
- fc43ac5c - review round 1, R1.1 to R1.19 (plus the lint fixes after it).
- ac3511d8 - review round 1 fix check, F1.1 to F1.6 (plus the test-wording fix after it).

## Notes for later sessions

- `tests/fm-session-runner.test.sh` `test_a_picked_account_under_the_floor_holds_the_next_session` fails on the base commit too (expected `account-wait`, got `relaunched`); it is not caused by this build.
- The whole `tests/fm-pr-merge.test.sh` file takes more than 20 minutes; run its affected tests by name.
- `bin/fm-doc-audience-check.sh` reports this `PROGRESS.md` as unclassified; it is the build's notes file, to be dealt with at delivery.
