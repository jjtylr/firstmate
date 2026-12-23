# Save each report before clearing its alert: exact grant re-plan

Spec: jjtylr/ripplez#1269 (signed-off body sha256 bcd76181...), as re-planned by its architect after the second fix check on https://github.com/jjtylr/firstmate/pull/128 failed.
Branch: `fm/ripplez-1269-exact-grant`, cut from 28e7b6ef (the head of PR 128), delivered as one new direct pull request in jjtylr/firstmate that links PR 128, records both of its failed fix checks as found, and says `Closes jjtylr/ripplez#1269`.
PR 128 and its branch stay as they are; nothing is pushed there.
Items 1-3 were built, reviewed (review round 1, R1.1-R1.15) and fix-checked twice on PR 128; their review checklists and session log live there: https://github.com/jjtylr/firstmate/pull/128.
Do not touch files other builds own: `bin/fm-session-runner-lib.sh`, the fix check and `bin/fm-pr-merge.sh` (ripplez #1249), `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh` (ripplez #1248), `bin/fm-capacity.sh` and `bin/fm-spawn.sh` (ripplez #1289).

## Done when

- [x] 1. Short status command for new launch briefs (built on PR 128)
- [x] 2. Verdict saved against granted alerts before acknowledgement (built on PR 128)
- [x] 3. Interrupt and replay finish once; old and new compared (built on PR 128)
- [x] 4. Same-summary reservations collide on any overlap (F1.2)
- [x] 5. Every published grant gets a token never reused (F1.4)

## How the pieces fit (traced on PR 128, session 1)

- A worker reports by running the long `echo ... >> state/<id>.status && ledger && doorbell` recipe that `bin/fm-brief.sh` renders as `STATUS_APPEND` (around line 553-560).
  The worker types `[at=<epoch>]` itself, and nothing checks the verb, tags, key, task or launch.
  The watcher's ordinary status scan (and `bin/fm-fleet-ledger.sh capture`, offset-based) already picks up any appended line whether or not the doorbell rang.
- Each launch already gets a fresh `spawn_gen=` token in `state/<id>.meta` (`bin/fm-spawn.sh`, header near line 868; reader `fm_backlog_meta_spawn_gen` in `bin/fm-backlog-transition-lib.sh`).
  Workers receive `FM_TASK_ID`, `FM_TASK_INBOX` and `FM_HOME` in their environment on every backend, but not the launch token.
- Decision folding lives in `bin/fm-classify-lib.sh` `_fm_decision_fold_action`: `done:`/`failed:` on a ship or scout clears every open decision, `needs-decision`/`blocked` open a key, `resolved` closes one key.
- Supervision branch (Pi extension `.pi/extensions/fm-branch-supervision.ts` or the supervision host `bin/fm-supervision-host.sh` + `bin/fm-branch-report.sh`):
  the host or extension publishes a grant (`bin/fm-wake-grant.sh`, rows in `state/.branch-eligible-rows`, owner pid/identity/generation in `state/.branch-eligible-owner`), the branch model drains (`bin/fm-wake-drain.sh`), reports (`fm_branch_report` tool or `bin/fm-branch-report.sh` -> `bin/fm-branch-outcome.sh append`), then runs the drain's `--ack-through` itself and releases its leases.
  Nothing stops the model from acknowledging before (or without) reporting: the drain's branch ack consumes every granted row at or below the cutoff.
  The host counts a turn handled when the turn has a receipt in `state/.supervision-host-receipts` and no granted row is left queued; Pi checks only that `durableReportRevision` advanced.
  So an acknowledgement with a failed or missing report removes the alert from the queue and the outcome store never holds it.
- Per-row task resolution already exists in the dispatch owner (`scopeForUnreadWake` in `.pi/extensions/lib/fm-branch-dispatch.ts`, `taskByWakeKey`); `bin/fm-branch-dispatch.mjs scope` prints `rows=`, `tasks=`, `unscoped=` but not which row is which task.
- The outcome store validator (`last_seq` in `bin/fm-branch-outcome.sh`) accepts only three exact key sets, so the previous version would refuse the whole store if a row gained a field.
  Any binding between an outcome and the alerts it covers therefore must NOT be a new field on outcome rows.

## Plan

Items 1-3 are the spec's own and were built on PR 128 (their as-built decisions are kept below).
This build adds two items, one per cause the second fix check found; both are failures of the spec's Done-when items 2 and 3 as written, so they add no scope.
The second fix check's words: R1.2 (F1.2) "If a later same-summary reservation covers every row of an earlier in-flight reservation plus another row, the collision check misses the overlap, and replay can bind the earlier verdict to the extra row." R1.4 (F1.4) "Republishing under the same owner generation with a reused sequence, the same task, and an unchanged store floor yields the same token, so an old ack can accept the replacement grant and consume its row once bound."

### 1. Short status command for new launch briefs

Built on PR 128 (`bin/fm-task-status.sh`, `FM_TASK_LAUNCH`, brief rule 4). Not changed by this build.
Approach as built: new ship and scout briefs render one short `fm-task-status.sh <status file> <config dir> <verb> [--key] [--on] [--wait job] [--until] -- <note>` command in place of the long append recipe; the command stamps the time, checks `FM_TASK_ID` and `FM_TASK_LAUNCH` against the task record under its lock, validates the verb, wait and decision key, refuses multiline notes, writes `[closes=own]` on a completion so it never closes another decision, then runs the ledger and doorbell; the watcher's status scan recovers a line whose doorbell failed, once. The old recipe still works for launches that carry it. Decisions and reasons: "Item 1, as built" and R1.6-R1.9 under Decisions.
Test: `tests/fm-task-status.test.sh` (whole): `test_writes_one_stamped_line`, `test_decision_rules`, `test_refuses_another_task_or_stale_launch`, `test_refuses_injection_and_bad_tags`, `test_notification_failure_recovers_once`, `test_watcher_recovers_failed_notification_once`, `test_old_brief_recipe_still_works`, `test_rendered_brief_command_works`, `test_checks_hold_through_the_append`, `test_new_brief_after_going_back`; plus `tests/fm-classify-decision-key.test.sh` and `tests/fm-brief.test.sh` whole (decision fold and rendered brief unchanged for old lines), run once at the final head.
Risk: concurrency (the command and spawn or relaunch can write the task record at once; it holds the record's lock across its checks and append).

### 2. Verdict saved against the granted alerts before they are acknowledged

Built on PR 128 (grant row-task record, `.wake-row-outcomes` bindings, branch acknowledgement consumes only bound rows). Item 5 below repairs its grant token.
Approach as built: the grant publishes which task each row belongs to; a branch report (shell `fm-branch-report.sh` or Pi `fm_branch_report`) saves its outcome first and then binds it to the granted rows of its own task, fingerprinted by the whole queue row; the branch acknowledgement names its grant and consumes only rows bound under that grant, so an acknowledgement with no saved report, a failed report or a stale grant leaves the alert queued, and a row arriving after the grant is never consumed. Main's drain, escalation and silent routine outcomes are unchanged. Decisions and reasons: "Item 2, as built" and R1.1, R1.3, R1.4, F1.4 under Decisions.
Test: `tests/fm-wake-report-before-ack.test.sh` (whole): `test_acknowledgement_without_a_saved_report_keeps_the_alert`, `test_a_failed_report_leaves_its_alert_pending`, `test_a_stale_grant_binds_nothing`, `test_one_report_clears_only_the_alerts_it_names`, `test_an_alert_arriving_after_the_grant_survives`, `test_a_report_binds_only_its_own_task_and_grant`, `test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row`, `test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse`, `test_main_drain_and_acknowledgement_keep_their_meaning`; Pi path `tests/fm-pi-branch-extension.test.sh` `test_pi_branch_acknowledgement_requires_a_saved_report` and `test_pi_branch_two_alerts_and_a_failed_report`; host path `tests/fm-supervision-host-drain.test.sh` `test_report_surface_enforces_actor_turn_and_scope` and `test_report_before_ack_keeps_main_outcomes_and_silence`. All run once whole at the final head; item 5's new case is added to the first file.
Risk: data (a wrong binding lets an acknowledgement clear an alert whose outcome was never saved).

### 3. Interrupt and replay finish once; old and new paths compared

Built on PR 128 (reservations, `REPORTED` / `UNCERTAIN REPORT`, host and Pi replay counting, comparison table below). Item 4 below repairs its same-summary collision rule.
Approach as built: before saving, a report reserves its rows (`cover-check --reserve`); on replay, whichever runs first under the queue lock (cover-check, cover, bound, the drain, the acknowledgement) binds a reservation to its saved outcome once, so the alert finishes without a second report; a reservation with no matching outcome, and any row with a recorded steer, control, cleanup or approval action, shows as `UNCERTAIN REPORT` and stays queued for reconciliation; the host counts already-bound rows as receipts and Pi accepts a prompt whose claimed rows were bound before it started. The old and new paths are compared on the same examples under "Old and new paths compared". Decisions and reasons: "Item 3, as built" and R1.2, R1.5, F1.2 under Decisions.
Test: `tests/fm-wake-report-replay.test.sh` (whole): `test_interrupt_before_the_save_reports_once_on_replay`, `test_interrupt_after_the_save_finishes_without_a_second_report`, `test_interrupt_after_binding_and_after_ack`, `test_interrupt_after_an_action_before_the_report`, `test_acknowledgement_alone_finishes_an_interrupted_report`, `test_unreadable_store_keeps_the_alert_visible`, `test_interrupted_report_finishes_only_its_own_alert`, `test_same_summary_on_another_alert_binds_only_its_own`, `test_follow_up_report_never_finishes_another_alert`; host replay `tests/fm-supervision-host.test.sh` `test_replayed_wake_already_reported_is_handled_without_a_second_report` and `test_report_without_acknowledgement_hands_the_wake_to_main`. All run once whole at the final head; item 4's new cases are added to the first file.
Risk: data (a replay that binds the wrong outcome clears an alert without its own report).

### 4. Same-summary reservations collide on any overlap (F1.2)

Cause: `cover-check --reserve` in `bin/fm-wake-grant.sh` looks for another unfinished same-task, same-summary reservation only on rows outside the new report's own set (`!($2 in want)`), then replaces the reservation lines on the rows it shares.
So a later report on {r1, r2} after an unfinished report on {r1} sees no collision, overwrites r1's line with its own real checksum and a newer store tail, and on replay the earlier report's saved outcome (same task, same summary, saved after that tail) finishes both r1 and r2 (`fm_wake_coverage_resolve_locked` in `bin/fm-wake-lib.sh`).

Approach:
- Write side (`bin/fm-wake-grant.sh` cover-check `--reserve`): the collision test matches every unfinished reservation line for the same task whose checksum is this summary's, on any row, inside or outside the new report's set, so equal, subset, superset and partial overlaps all collide, whichever report reserved first.
  The existing rewrite then still replaces the shared rows' lines with the new report's, and marks every remaining line of the colliding report, and every new line, unprovable.
  This also covers a report that reserves no rows (it already runs the test with an empty set).
- Collided marker keeps the summary: an unprovable line records `-<checksum>` in its checksum field instead of a bare `-`, and the collision test matches `<checksum>` or `-<checksum>`.
  Decision: keep the checksum behind the marker. Reason: with a bare `-`, a third report with the same summary sees no collision with the first two, records a real checksum, and on replay either of their saved outcomes would finish it; collisions must hold pairwise for every unfinished report, not only the first two.
  Resolution already never matches it (a computed checksum never starts with `-`), so the drain shows those rows as `UNCERTAIN REPORT` and they stay queued.
- Read side guard (`fm_wake_coverage_resolve_locked` in `bin/fm-wake-lib.sh`): before binding, group the unfinished reservation lines with a real checksum by (task, checksum); a group whose lines do not all carry one report's store tail and start time came from more than one report, so none of its lines is finished by matching the store (they stay uncertain).
  Decision: add the guard even though the write rule should make such a group impossible. Reason: the brief names `bin/fm-wake-lib.sh` as this item's owner, and resolution is where a wrong binding actually happens; the guard keeps replay from binding a row outside the reservation its outcome is proved to come from even when the index was left by a version without the write rule (an earlier commit of this build). Lines one report writes share its tail and start time (one awk pass), so a single report is never caught by it.
- Each report still binds through its own `cover` exactly as today; only replay-by-matching changes.
  A retry of a report whose save failed collides with its own stale reservation and becomes unprovable too; that is accepted, since it cannot be told apart from a second report and stays visible as `UNCERTAIN REPORT` only if the retry is also interrupted.
- Docs: `bin/fm-wake-grant.sh` header "Replay" paragraph (owner of the rule and the `-<checksum>` form), the `fm_wake_coverage_resolve_locked` comment, and the `docs/watcher-continuity.md` "Report before acknowledgement" bullet on same-summary reports (one sentence: any overlap, either order, pairwise).
- Rollback: the version before this build (`origin/main`) never reads `.wake-row-outcomes`; 28e7b6ef reads `-<checksum>` as a checksum no outcome matches, so the row stays uncertain, the same as a bare `-`.
  Prove it in the item's session: with an index holding `-<checksum>` lines, `origin/main`'s drain and acknowledgement run unchanged, and 28e7b6ef's drain shows the row as `UNCERTAIN REPORT`.

Test: new cases in `tests/fm-wake-report-replay.test.sh`, throwaway homes, fabricated alerts for one task `alpha`, real scripts:
- (a) the re-plan's exact sequence: alerts r1 and r2 granted to alpha; `cover-check g1 alpha --reserve "nothing to do" 1` (the earlier unfinished report); `cover-check g1 alpha --reserve "nothing to do" 1 2` (the later one); both outcomes saved with `fm-branch-outcome.sh append --task alpha --summary "nothing to do"` in that order; no `cover` (the interrupt); replay with a fresh generation (`replay_grant`).
  Expect: no binding line for r2 and none for r1, both drains show `UNCERTAIN REPORT` for rows 1 and 2, the branch acknowledgement exits 3, both rows still queued, exactly two outcomes in the store.
- (b) the same with one fact changed: the later report's summary differs.
  Expect: r2 is bound only to the later report's outcome; r1 is bound to an outcome of a report that reserved r1 and never to anything else; the branch acknowledgement then consumes both rows once, the store still holds two outcomes and no third report is accepted.
- (c) table over the four overlap shapes, both orders: three alerts; reports A and B with the same summary on (equal) A{1} B{1}, (subset) A{1,2} B{1}, (superset) A{1} B{1,2}, (partial) A{1,2} B{2,3}; each shape run with A reserving first and with B reserving first; both save, neither covers, replay.
  Expect for every row: no row in A or B is bound by replay, each stays queued and `UNCERTAIN REPORT`, a row in neither is untouched, and the store holds exactly two outcomes.
- (d) pairwise: three same-summary reports on r1, r2, r3 reserved one after another, all saved, none covered, replay: none of the three rows is bound.
- (e) read-side guard: an index fabricated with two reservations for alpha with the same real checksum but different store tails and start times on r1 and r2, plus one matching saved outcome: resolution binds neither row.
- Fails at 28e7b6ef: (a), the superset rows of (c) and (d) (run the new cases against `git archive 28e7b6ef` with the new test file copied in); passes at head.
  The existing replay cases (`test_same_summary_on_another_alert_binds_only_its_own`, `test_follow_up_report_never_finishes_another_alert`, `test_interrupted_report_finishes_only_its_own_alert`) must still pass, so the round-one fixes stay fixed.
During the session run only `tests/fm-wake-report-replay.test.sh` and `tests/fm-wake-report-before-ack.test.sh`, plus `bin/fm-lint.sh` on the changed files.
Risk: data (a wrong replay binding clears an alert with another report's verdict).

### 5. Every published grant gets a token never reused (F1.4)

Cause: the grant token (`fm_wake_branch_grant_token_locked` in `bin/fm-wake-lib.sh`) is `<owner generation>.<cksum of the row-task record>`, and that record holds only the scoped flag, the outcome-store tail and each `<seq><TAB><task>` line.
Every one of those can repeat when a grant is published again under the same generation, so an acknowledgement prepared under grant A is accepted by a replacement grant B and consumes B's row once it is bound.

Approach:
- `bin/fm-wake-grant.sh publish` mints a fresh value for every record it writes: 32 lowercase hex characters (128 bits) read from `/dev/urandom` (`od -An -N16 -tx1`), checked against `^[0-9a-f]{32}$`; if it cannot be read, publish fails (exit 1) and writes nothing.
  It goes in the row-task record's header as a fourth field: `fm-branch-grant-tasks-v1<TAB><scoped><TAB><store last seq><TAB><nonce>`.
  Decision: a random value, not a counter under the queue lock. Reason: no new state file to keep, migrate or roll back, and nothing a home cleanup can reset into reuse; a 128-bit random value repeats with negligible probability. A counter would need its own file and still repeat if that file were removed.
  Decision: keep the record's version name `fm-branch-grant-tasks-v1`. Reason: no released version wrote or reads this record (it is new in PR 128), so there is no older reader to tell apart.
- A republish of the identical live grant (rows file present and equal, record's row list equal: the path that keeps the record today) keeps its record and so its nonce and token: it is the same publication, and an outcome saved under it still binds.
  Every other publish writes a new record with a new nonce, including a publish after a release or after the rows were consumed; a record whose header has no valid nonce (left by an earlier commit of this build) is always replaced.
- Token: `<generation>.<nonce>.<cksum of the record>`, so the token names one publication even if two records ever shared a checksum. Callers already treat it as opaque `[A-Za-z0-9._-]+`.
  A record with no valid nonce yields no token, so the branch drain prints no `--grant` and its acknowledgement is refused (consumes nothing) until the next publish.
- Readers of the header updated to the four-field form in one change: `select_rows_locked` (now `n == 4` and a valid nonce), `acted` (scoped flag, unchanged position), `cover`'s floor (field 3, unchanged).
- Acknowledgement (`bin/fm-wake-drain.sh`): `branch_grant_unchanged_locked` already compares the named token with the current one exactly at both lock phases, and the second phase consumes only whole rows it read as bound and still bound; confirm by test that with the new token an old acknowledgement consumes nothing, and change code there only if the test shows a gap.
- Docs: `bin/fm-wake-grant.sh` header (record format, nonce, when a record is kept or replaced), `fm_wake_branch_grant_token_locked` comment, `bin/fm-wake-drain.sh` header line on `--grant`, `docs/watcher-continuity.md` bullet on the branch's `WAKE_ACK_REQUIRED` (token names one publication), and `docs/configuration.md` only if it names the record's fields (it does not today; check).
- Rollback: the version before this build never reads `.branch-eligible-row-tasks` and refuses any `--grant` acknowledgement as a usage error that consumes nothing (the next drain prints its own command).
  Prove it in the item's session: with a four-field record present, `origin/main`'s drain, acknowledgement, release and publish run unchanged.

Test: new case in `tests/fm-wake-report-before-ack.test.sh`, throwaway home, the re-plan's exact sequence:
grant A: one queued alert, seq 1 for alpha; activate g1, publish g1 `1=alpha`; branch drain, keep its printed acknowledgement (A's token).
Release g1; replace the queue row with a different alpha alert that reuses seq 1 (fabricated, as a lost sequence counter would); publish g1 `1=alpha` again (grant B: same generation, same sequence, same task, store tail unchanged because nothing was saved).
Report under B (`fm-branch-report.sh --task alpha`), so B's row is bound.
Run A's acknowledgement: expect exit 1, nothing consumed, row 1 still queued and still bound.
Then one fact changed: drain under B and run B's printed acknowledgement: expect exit 0, row 1 consumed; running it a second time consumes nothing more.
Also assert A's and B's tokens differ, and that an identical live republish (no release between) keeps the token.
Fails at 28e7b6ef (the two tokens are equal, so A's acknowledgement consumes row 1); passes at head.
The existing case `test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row` and the no-grant refusal from the first fix check must still pass.
During the session run only `tests/fm-wake-report-before-ack.test.sh`, `tests/fm-wake-report-replay.test.sh` and `tests/fm-wake-queue.test.sh` (its branch acknowledgement cases read the token), plus `bin/fm-lint.sh` on the changed files.
Risk: concurrency (a grant republished while an acknowledgement prepared under the previous grant is in flight).

### Delivery (after items 4 and 5 pass)

- Merge `origin/main` into this branch; PR 128 conflicts with main in `PROGRESS.md` (resolve by keeping these notes) and possibly elsewhere: resolve keeping both sides' meaning, and stop with `needs-decision [on=architect]` if a conflict touches the files other builds own.
- At the final head, once each: the suites PR 128's body names, whole: `tests/fm-task-status.test.sh`, `tests/fm-wake-report-before-ack.test.sh`, `tests/fm-wake-report-replay.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-supervision-host-drain.test.sh`, `tests/fm-pi-branch-extension.test.sh`; then `bin/fm-lint.sh`. Expect several minutes for the host and Pi suites; stop one that runs well past ten.
- Fails-before proof: the new item 4 and item 5 cases run against `git archive 28e7b6ef` (new test files copied in) fail, and pass at head; both outputs go into the pull request, kept under `/Users/josh/code/jeeves/data/ripplez-1269-exact-grant/`.
- New pull request (direct-PR, ready, not draft): links PR 128, records its two failed fix checks (R1.2 and R1.4 as worded above) as found, keeps PR 128's "What this is", "What changed", the old and new paths comparison and the rollback statement, adds a short "Re-plan" section for items 4 and 5 with their before/after test results, and says `Closes jjtylr/ripplez#1269`.
  Public repository: neutral names only, no private project details.

## Decisions

- Writer-side refusal of `done`/`failed` while a decision is open, rather than changing the decision fold (see item 1).
- Alert-to-outcome binding in a sidecar coverage file, never a new outcome-store field (see item 2).
- The branch keeps its own acknowledgement step; the drain enforces the order. Reason: reuses the existing ack, recovery-generation and receipt code instead of moving acknowledgement into the report path.
- A report answers only its own task's rows in every grant; an unscoped (heartbeat or away) grant only adds rows that name no task. Reason: a whole-fleet turn reports on several tasks, but one task's verdict must never clear another task's alert (review round 1, R1.3).
- Item 1, as built (session 2):
  - Command form is `fm-task-status.sh <state>/<task>.status <config-dir> <verb> [--key] [--on] [--wait job] [--until] [--] <note>` rather than `--task <id>`.
    Reason: the brief must name the exact status file and config directory anyway (a home may override `state/` and `config/` separately), and the task is the file's name; `FM_TASK_ID` must equal it.
  - Rule 4 maps every `<state> [tags] [at=<epoch>]: <note>` line elsewhere in the brief onto the command in one sentence, instead of rewriting each of those lines.
    Reason: those lines live in several owners (`bin/fm-dod-lib.sh`, `bin/fm-session-runner-lib.sh`, which another build owns, and the ask-user block); one mapping keeps the brief short and leaves them unchanged.
  - `FM_TASK_LAUNCH` rides beside `FM_TASK_ID` (pane export lines, the launch-env allowlist, the Bridge env, the T3 env, the polytoken keep-list), not as a new `export` inside the launch command.
    Reason: a launch-command export would change the exact launch text that many harness tests pin; the pane export path is the one `FM_TASK_ID` already proves on every backend.
  - `done`/`failed` are refused only while a decision the task raised itself is open; a supervisor-reserved decision (`pending-reply-`, `remote-reply-continuity-`, `captain-hold-`) does not block completion.
    Reason: the worker cannot close those keys, so refusing on them would leave it unable to finish.
  - A launch with no `FM_TASK_LAUNCH` (started by an earlier version, e.g. after a rollback) is refused with the plain append line it can still use, so it is never left with no way to report.
  - A non-default pause or resolve verb is carried on the rendered command as an environment assignment, because the worker's environment does not hold firstmate's.
  - Secondmate charters keep the old recipe (the spec names only ship and scout launch briefs).

- Item 2, as built (session 3):
  - The grant's row tasks ride as `SEQUENCE=TASK` publish arguments (`--unscoped` first when the wake is not task-scoped), from `scopeForUnreadWake`'s new `taskBySeq`; `bin/fm-branch-dispatch.mjs` prints them as a `grant=` line the host passes straight to publish.
    Reason: one owner (the dispatch module) resolves rows to tasks for both hosts; the rows file keeps its exact format.
  - The task record header carries the outcome-store tail at publish time, and binding needs an outcome for the same task saved after it.
    Reason: an older outcome (or a model calling `cover` by hand with one) cannot clear a new alert.
  - The binding fingerprint is the whole queue row (epoch, kind, key, payload), not the sequence alone.
    Reason: a binding never matches a different alert, even where a fixture or a lost counter reuses a sequence.
  - `cover-check` and `cover` compare only the owner record's generation, not the owner process's liveness.
    Reason: they run in the branch's shell, whose sandbox may not see the host's process (the drain skips that check for the branch for the same reason); a dead owner's grant is reclaimed by main, leaving nothing to bind.
  - Rows folded into a presented row are bound with it; rows already bound are skipped, so each row is bound once.
  - A further report in the same wake after its alerts were answered is saved and binds nothing; a report on an alert answered by an outcome saved before the current grant (a replayed wake) is refused, naming that outcome.
    Reason: refusing every second report would block a later escalation (routine, then captain) in the same wake, and a heartbeat review reports several tasks over one heartbeat alert.
  - The acknowledgement's bound-row set is kept in memory across the point where it drops the queue lock, and the drain only sweeps `.wake-row-outcomes.tmp.*` scratch, never the grant's task-record scratch (made before the lock, like the rows file's).
  - Existing tests that acknowledged as the branch with no report now save one first through `fm_test_report_branch_grant` (tests/lib.sh), which uses the real outcome store and grant scripts.
  - The Pi `fm_branch_report` tool gained an optional `rows` parameter; the test's typebox stub gained `Integer` and `Array`.
  - Not done here (item 3): the host's and Pi's "handled" checks still count receipts / report revisions, and replay after an interrupted save is item 3's reservation work.

- Item 3, as built (session 4):
  - The reservation is a second line kind in `.wake-row-outcomes` (`fm-wake-row-reserve-v1`, 10 fields: the row's fields, the store tail when the report began, the task, a `cksum` of the summary, and the start time), written by `cover-check --reserve <summary>` and replaced by the binding in `cover`.
    Reason: one index for both, so the prune, the sweep of scratch files and the queue lock already cover it, and no second store or queue.
  - Resolution (`fm_wake_coverage_resolve_locked` in `bin/fm-wake-lib.sh`) binds a reservation to the first saved outcome after its store tail with the same task and summary checksum; with no such outcome it leaves the reservation, and the drain shows the alert as `UNCERTAIN REPORT`.
    It never drops a reservation on its own, because a report may be between its reservation and its save in another process; the next report on that alert replaces it.
    Reason: dropping on "no match" would let a concurrent drain lose the reservation of a report that is about to save, which could then be reported twice.
  - cover-check, cover, the new `bound` subcommand, the drain's presentation (both actors) and the branch acknowledgement each resolve first, under the queue lock.
    So whichever runs first after an interruption finishes the binding once, and a store that cannot be read refuses a new report rather than risk a second outcome.
  - The drain prints a `REPORTED:` or `UNCERTAIN REPORT:` line after the rows it presents, never inside the rows, so every reader of the row lines is unchanged.
  - Host: `record_replayed_receipts` adds each outcome already bound to a granted row as a receipt of the turn before the engine runs, so a replay that only acknowledges is handled and names its captain outcomes through the existing receipt path.
    Pi: a prompt with no new report is accepted when every claimed row was already bound before it started (`bound`).
  - Leases: no change was needed; the host's activation and the Pi activation already release every branch lease, and the test proves a second release is a no-op.
  - A report whose binding failed after the save now tells the branch not to report again, because the acknowledgement finishes the binding.
  - Rollback: the version before this build (`origin/main`) never reads `.wake-row-outcomes`; within this build, the item-2 commit's prune keeps only binding lines, so a reservation left when stepping back to it is dropped and that alert is simply reported again.

- Review round 1, as fixed (session 5):
  - R1.1: a task cleanup keeps any queued row the branch grant holds (`fm_wake_queue_prune_task`), so the branch can clean up, then report and acknowledge the same alert; main reclaims a dead owner's grant and consumes the kept row as before.
  - R1.2: when a report reserves while another unconfirmed report on the same task with the same summary sits on other rows, both reservations record `-` as their checksum, so neither is finished by matching the store; each binds only through its own `cover`, or stays an uncertain report. Reason: the outcome store cannot gain a field naming the attempt (the previous version's validator refuses unknown keys).
  - R1.3: a report answers only its own task's rows in every grant; an unscoped grant adds only rows that name no task.
  - R1.4: the branch's acknowledgement command names its grant (`--grant <generation>.<checksum of the row-task record>`, placed first so every reader of the `--ack-through ... --recovery-generation ...` tail is unchanged); the acknowledgement refuses another grant at both lock phases and deletes only whole rows it read as bound and still bound. `--grant` stays optional so existing callers keep working, but the drain always prints it for the branch.
  - R1.5: before the branch steers, controls, cleans up or fails over approval for a task, `fm_lease_guard` records the action against the grant's rows for the task (`fm-wake-row-acted-v1` lines in the same index); the replay drain shows those alerts as `UNCERTAIN REPORT` naming the action. An action that cannot be recorded is refused. Reason: the guard is the one place every mutating branch action already passes, so no prompt step can be skipped.
  - R1.6: rule 4 of a new brief carries a one-line plain append for when the command is missing after `fm-version.sh back`.
  - R1.7: see G4 above (`[closes=own]` tag instead of changing the meaning of every past completion).
  - R1.8: ship and scout briefs tell the worker to record a cleared wait as `working`, never `resolved`; the secondmate charter keeps its text.
  - R1.9: the status command holds the task record's lock (the one spawn and relaunch hold while publishing a new launch token) across its launch and decision checks and its append, and re-checks when the status file grew while it checked (writers that take no lock).

- Review round 1 fix check, as fixed (session 6):
  - F1.2: a further report whose alerts an outcome under this grant already answers binds nothing but still saves an outcome, so `cover-check --reserve` now writes its reservation on those answered rows, and the same-summary rule (R1.2) marks both reports' checksums `-` whichever reserved first. Reason: that report skipped the reservation, so its saved outcome could finish another alert's interrupted report on replay. A reservation on a bound row changes nothing the row reads as (bound wins) and goes once its outcome is saved.
  - F1.4: a branch acknowledgement naming no grant is refused and consumes nothing; the drain's "nothing was acknowledged" remedy names the grant too. Reason: a tokenless acknowledgement adopted whatever grant was current, so it could not reject a grant replaced before it started. Main's acknowledgement is unchanged.
    The tests that rebuilt a branch acknowledgement from its sequence and generation now pass the printed grant (`fm_test_ack_grant` in `tests/lib.sh`); the branch stale-acknowledgement case now expects the previous wake's whole command to be refused.
  - Rollback: no record format changed. The version before this build never reads `.wake-row-outcomes` and already refuses `--grant`; within this build a reservation on a bound row reads as bound.

- Item 4, as built (session 3 of this build):
  - Write side (`bin/fm-wake-grant.sh` cover-check `--reserve`): the collision test now matches every unfinished reservation for the same task whose checksum is this summary's, on any row, inside or outside the new report's rows; the `!($2 in want)` condition that missed equal and superset overlaps is gone.
  - Collided lines record `-<checksum>` instead of a bare `-`, and the test matches `<checksum>`, `-<checksum>` or a bare `-`, so collisions hold pairwise for any number of reports.
    Decision beyond the plan: a bare `-` (left by an earlier commit of this build) collides with every report on its task. Reason: it names no summary, so treating it as a possible match only makes rows uncertain and visible, never wrongly bound.
  - Read side (`fm_wake_coverage_resolve_locked` in `bin/fm-wake-lib.sh`): reservations with a real checksum are grouped by (task, checksum); a group whose lines carry more than one (store tail, start time) pair is never finished by matching the store.
  - Docs: `bin/fm-wake-grant.sh` header "Replay", the resolver's comment, and one sentence in `docs/watcher-continuity.md` "Report before acknowledgement".
  - Test (new cases in `tests/fm-wake-report-replay.test.sh`): `test_later_same_summary_report_on_more_rows_binds_nothing` (the re-plan's exact sequence, then the different-summary change), `test_same_summary_overlap_table` (equal, subset, superset, partial, both orders), `test_three_same_summary_reports_all_collide`, `test_resolution_refuses_a_checksum_two_reports_share`.
    At 28e7b6ef all four fail (the re-plan's sequence binds `1:1 2:1`, the table fails first on equal, the third report binds `3:1`, the read guard binds `1:1 2:1`); at this commit the whole file passes (13/13) and `tests/fm-wake-report-before-ack.test.sh` passes whole; `bin/fm-lint.sh` on the changed files is clean.
    Outputs: `data/ripplez-1269-exact-grant/item4/` in the firstmate home (`before.out`, `replay-head.out`, `before-ack-head.out`, `rollback.out`).
  - Rollback proved: with an index holding `-<checksum>` lines, 28e7b6ef's branch drain shows both rows as `UNCERTAIN REPORT`, and `origin/main`'s drain and acknowledgement run unchanged (consume both rows, exit 0; it never reads the index).
    Stepping back to 28e7b6ef itself brings back its own collision rule for new reports; that is the earlier version's behaviour, not a record it cannot read.
- Item 5, as built (session 4 of this build):
  - `bin/fm-wake-grant.sh publish` mints a grant value for every record it writes: 32 lowercase hex characters from `/dev/urandom` (`od -An -N16 -tx1`); if it cannot be read, publish exits 1 and writes nothing. It is the header's fourth field: `fm-branch-grant-tasks-v1<TAB><scoped><TAB><store last seq><TAB><value>`.
  - An identical live republish (rows file equal, record's row list equal, record has a valid value) keeps the record, value and token; every other publish writes a new record, including over a record with no valid value.
  - Token (`fm_wake_branch_grant_token_locked`, `bin/fm-wake-lib.sh`): `<generation>.<value>.<cksum of record>`; new helper `fm_wake_branch_grant_nonce` reads the value. A record with no valid value yields no token, so its acknowledgement is refused.
  - `select_rows_locked` requires the four-field header with a valid value; `cover`'s floor and `acted` read fields 2 and 3, unchanged.
  - Acknowledgement (`bin/fm-wake-drain.sh`): no code change needed. `branch_grant_unchanged_locked` already compares the named token exactly at both lock phases, and the test shows the old acknowledgement now consumes nothing. Header comment updated.
  - Docs: `bin/fm-wake-grant.sh` header (record format, value, when kept or replaced), the token function's comment, `bin/fm-wake-drain.sh` header, `docs/watcher-continuity.md` bullet on the branch's `WAKE_ACK_REQUIRED`. `docs/configuration.md` does not name the record or token, so it is unchanged.
  - Test: `test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant` in `tests/fm-wake-report-before-ack.test.sh` (the re-plan's exact sequence, plus: an identical live republish keeps the token; A and B tokens differ; B's acknowledgement consumes row 1 once; one saved outcome).
    At 28e7b6ef it fails (grant A's acknowledgement exits 0 and consumes B's row); at this commit the file passes whole (13/13), `tests/fm-wake-report-replay.test.sh` passes whole (13/13) and `tests/fm-wake-queue.test.sh` passes; `bin/fm-lint.sh` on the changed files is clean.
    Outputs: `data/ripplez-1269-exact-grant/item5/` in the firstmate home (`before.out`, `before-ack-head.out`, `rollback.out`).
  - Rollback proved: with a four-field record present, `origin/main`'s branch drain, acknowledgement, release, publish and main drain run unchanged (exit 0); it never reads the record. Stepping back to 28e7b6ef would read a four-field header as malformed and refuse binding (alerts stay queued, nothing is lost) until the grant is released and published again, writing a three-field record; 28e7b6ef was never released.

## Old and new paths compared

Fabricated examples in throwaway homes; old is `origin/main`, new is this branch (from `s5/compare.out`, rerun on the review-round-1 code).

Worker status, 20 runs each:

| path | brief bytes | rule 4 bytes | `<epoch>` to type | command bytes | output bytes | ms per status | stale launch lines written | other task lines written | forged `done` lines |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| old | 11608 | 3672 | 11 | 1080 | 0 | 20 | 1 | 1 | 1 |
| new | 11514 | 3481 | 11 | 278 | 45 | 149 | 0 | 0 | 0 |

The remaining `<epoch>` mentions are the other brief lines that name a status; rule 4 maps each onto the command, and the command stamps the time.
The new command is slower per call, about 130 ms: a script start, its checks, and taking the task record's lock.

Supervision branch, one turn per example:

| example | path | calls | output bytes | ms | outcomes saved | alerts still queued | lost / duplicates |
| --- | --- | --- | --- | --- | --- | --- | --- |
| one-alert | old | 3 | 241 | 2448 | 1 | 0 | none |
| one-alert | new | 3 | 265 | 2348 | 1 | 0 | none |
| ack-before-report (report then fails) | old | 3 | 303 | 1722 | 0 | 0 | 1 alert cleared with no outcome |
| ack-before-report (report then fails) | new | 3 | 531 | 1880 | 0 | 1 | none |
| two alerts, one report | old | 3 | 292 | 1937 | 1 | 0 | 1 alert cleared with no outcome of its own |
| two alerts, one report | new | 3 | 521 | 2641 | 1 | 1 | none |
| replay after a saved report | old | 5 | 480 | 2965 | 2 | 0 | 1 duplicate outcome |
| replay after a saved report | new | 5 | 688 | 3680 | 1 | 0 | none |

Branch prompt bytes: old 43699, new 44256.
The audit's 914 direct writes and 60 unguarded command sequences are opportunities this closes, not counted lost alerts or promised savings.

## Sessions

- PR 128 sessions 1-6 (claude-opus-5-5): planned and built items 1-3 and fixed review round 1 and the first fix check; their log is on https://github.com/jjtylr/firstmate/pull/128.
- Session 1 of this build (plan only, claude-opus-5-5 medium): read the re-plan and the second fix check, traced `cover-check --reserve`, `fm_wake_coverage_resolve_locked`, `publish` and `fm_wake_branch_grant_token_locked`, and wrote items 4 and 5. No item built.
- Session 2 of this build (plan only, claude-opus-5-5 medium): completed the plan entries for items 1-3 (as-built approach, Test and Risk lines naming the existing tests that prove them). No item built.
- Session 3 of this build (claude-opus-5-5 medium): built item 4; it passes its check.
- Session 4 of this build (claude-opus-5-5 medium): built item 5; it passes its check. Then delivery, on firstmate's instruction: merged `origin/main` (05c93912; only `PROGRESS.md` conflicted, these notes kept); ran the nine suites once at that head: eight pass (fm-task-status, fm-wake-report-before-ack, fm-wake-report-replay, fm-spawn-compact-adviser-disable, fm-classify-decision-key, fm-brief, fm-supervision-host, fm-supervision-host-drain); fm-pi-branch-extension failed one case on its 2.5 s wait while nine suites shared a loaded machine, then passed whole alone (57 ok). Nothing under `.pi/` or that test changed between 28e7b6ef and this head. Lint on X was stopped at firstmate's request (machine memory) and rerun whole on stojack via `bin/fm-offload.sh`: exit 1 on findings only in five files this branch leaves identical to main (one SC2034 warning in `bin/fm-pr-merge.sh`, unused `MERGE_TRUST_SETTING`, same lines on main; SC2030/SC2031/SC2329 info in three tests and `bin/fm-fleet-snapshot.sh`), and stojack has no actionlint; the files this branch changes lint clean. Pull request: https://github.com/jjtylr/firstmate/pull/132. Outputs: `data/ripplez-1269-exact-grant/final-head/` in the firstmate home.

## Last good commit

The item 5 commit ("Every published grant gets a token never reused") - items 1-5 pass; main merged at 05c93912, suites and lint run, pull request https://github.com/jjtylr/firstmate/pull/132 open; review is next.
