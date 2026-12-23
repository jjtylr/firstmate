# Save each report before clearing its alert: every report carries its own id

Spec: jjtylr/ripplez#1269 (signed-off body sha256 bcd76181...), read 2026-12-23T11:18:16Z, as re-planned by its architect on 23 December (answer 39856) after the fix check of https://github.com/jjtylr/firstmate/pull/132 failed at 875718f9.
Branch: `fm/ripplez-1269-report-id`, cut fresh from `origin/main` at a8dae9ef.
Delivered as one new direct pull request in jjtylr/firstmate that says `Closes jjtylr/ripplez#1269`, names https://github.com/jjtylr/firstmate/pull/128 and https://github.com/jjtylr/firstmate/pull/132 as its starting point and why each stopped.
PR 128, PR 132 and their branches stay open and untouched; nothing is pushed there.
Do not touch files other builds own: `bin/fm-session-runner-lib.sh`, the fix check and `bin/fm-pr-merge.sh` (ripplez #1249), `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh` (ripplez #1248), `bin/fm-capacity.sh` and `bin/fm-spawn.sh` (ripplez #1289), except the five one-line `FM_TASK_LAUNCH` exports item 1 carries (answered under item 1).

## Done when

Nothing that passed on PR 128 or PR 132 counts here until it passes on this branch.

- [x] 1. Short status command for new ship and scout launch briefs (spec item 1)
- [x] 2. Verdict saved against the granted alerts, by report id, before they are acknowledged (spec item 2)
- [x] 3. Interrupt and replay finish once, by report id; old and new paths compared (spec item 3)
- [x] 4. Reservation records are append-only; a late save under a superseded or retired reservation binds nothing (plan part 4)
- [x] 5. A republish keeps the grant token only when byte-identical (plan part 5, the check's third finding)
- [x] 6. Rollback: main reads a home holding id-tagged outcome rows and the append-only reservation records (plan, Tests)

Items 2-5 are tangled through one index and one grant record: build them in the order 2, 3, 4, 5, and each later item may adjust code the earlier one wrote, rerunning the earlier item's tests.
Item 1 is independent of them; item 6 runs last because it reads the final record formats.
Recommended session order: 2, 3, 4, 5, 1, 6, then the Definition of done.

## Why the earlier builds stopped

- PR 128 built spec items 1-3 with replay that matched a saved outcome to an interrupted report by task, summary checksum and outcome-store tail; its two fix checks found same-summary reports that replay could confuse and a grant token two publications could share.
- PR 132 hardened that matching (collision marks, a group guard) and gave every grant a fresh random value.
  Its fix check (`data/fm-1269-check/report.md` in the firstmate home) failed on two critical sequences and one smaller finding:
  - Sequence 1: on one grant, A reserves r1 with summary S and stops before saving; B reserves r1 with S, saves and covers r1, which deletes the collision mark; C reserves r2 with S and stops without saving; A's delayed save is then the first matching outcome above C's floor, so replay binds A's outcome to r2 and the acknowledgement clears r2, which nobody answered.
  - Sequence 2: A reserves sequence 1 under grant A and is delayed; the owner releases A and publishes grant B for a different alert reusing sequence 1 under the same generation; A saves and covers, and `cover` reselects sequence 1 from B and binds it, so B's valid token clears an alert with no report.
  - Finding 3: a publish with the same sequences but a different task mapping or `--unscoped` exits 0 while keeping the old mapping, scope and token.
- Root cause (ruling 39856): which report belongs to which alert was worked out afterwards from summary, floor and time.
  This build removes that inference: every report gets a durable id at reserve, and save, cover, replay and acknowledgement all go by that id.

## How the pieces fit on main (a8dae9ef)

- A worker reports with the long `echo ... >> state/<id>.status && ledger && doorbell` recipe `bin/fm-brief.sh` renders as `STATUS_APPEND`; it types its own `[at=<epoch>]` and nothing checks the verb, tags, key, task or launch.
- Supervision branch: the supervision host (`bin/fm-supervision-host.sh`, report command `bin/fm-branch-report.sh`) or the Pi extension (`.pi/extensions/fm-branch-supervision.ts`, tool `fm_branch_report`) publishes a grant with `bin/fm-wake-grant.sh` (`state/.branch-eligible-rows`, owner record `state/.branch-eligible-owner`), the branch model drains (`bin/fm-wake-drain.sh`), reports (`bin/fm-branch-outcome.sh append`), then runs the drain's printed `--ack-through` itself, which consumes every granted row at or below the cutoff whether or not a report was saved.
- The outcome store's validator (`last_seq` in `bin/fm-branch-outcome.sh`) accepts only three exact key sets, so main refuses the whole store if a row gains a JSON key.
  So the report id can never be a new JSON key; it rides as a tag inside the existing `wake` string (decided under item 2).
- Main's drain reclaims a dead owner's grant itself (`reclaim_stale_branch_grant_locked` in `bin/fm-wake-drain.sh`), without going through `fm-wake-grant.sh`.
- The outcome store has its own lock and never takes the wake queue lock; this build never nests the two (no store lock is taken while the queue lock is held).

## Quick-check gaps

- [x] G1. `test_decision_rules` now checks that a successful `done` (with a supervisor's `pending-reply-` decision open) and a successful `failed` (in a second home) each append exactly one `<verb> [closes=own] [at=N]: <note>` line, that the classifier reads it as the latest, terminal event, and that the supervisor decision stays open after it.
- [x] G2. `test_watcher_recovers_failed_notification_once` now enables the fast-wake doorbell as well as the ledger; the failing stub logs each call, the test asserts both the ledger and the doorbell were tried and failed, and the real watcher still wakes once and records the line once.
- [x] G3. New `tests/fm-spawn-compact-adviser-disable.test.sh` `test_relaunch_gives_the_replacement_a_fresh_launch_token`: a task record with an earlier launch token, an actual `bin/fm-control.sh relaunch` (through `bin/fm-spawn.sh --relaunch`), then the replacement agent started by the relaunch's own launch command reports through `bin/fm-task-status.sh` and is recorded with the fresh token, while the old worker's `done` is refused (exit 3) and writes nothing.
- [x] G4. A correctly formatted `--until` that is not a real time (`2030-02-30T03:04Z`, `2030-01-02T24:30Z`, `2030-13-02T03:04Z`) is now refused: macOS `date -j -f` rolls February 30 forward to March 2, so `fm_utc_iso_to_epoch` accepted it; `bin/fm-task-status.sh` now also requires the time to read back as written (header updated), and `test_refuses_injection_and_bad_tags` has the three cases.
  Decision: the read-back check is in `bin/fm-task-status.sh`, not `fm_utc_iso_to_epoch`. Reason: that helper has other callers whose leniency this item does not own.
- [x] G5. New `tests/fm-pi-branch-extension.test.sh` `test_pi_branch_report_under_an_ended_grant_leaves_the_alert_pending` runs entirely through Pi's own tools: the branch's direct acknowledgement through Pi's bash tool is refused ("names no saved report") and keeps the alert; the grant then ends under the branch; Pi's `fm_branch_report` is refused ("no longer current") and saves nothing; every acknowledgement Pi's bash tool runs afterwards, as printed or naming a report id, consumes nothing. The success path on Pi stays in `test_pi_branch_acknowledgement_requires_a_saved_report` (direct and unknown-id acknowledgements through Pi refused, then `fm_branch_report` saves the tagged outcome and covers the alert, then the acknowledgement through Pi naming its id clears it) and `test_pi_branch_two_alerts_and_a_failed_report` (two alerts on Pi, a report naming one, a report the store cannot save, then the acknowledgement through Pi).
- [x] G6. `test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse` now runs the report-and-acknowledgement flow while main holds alpha's lease: the refused branch action records no `acted` line; an acknowledgement naming no report is refused and keeps the alert; the branch reports and acknowledges alpha's alert, which clears it; main's lease file is byte-identical afterwards and the branch's action on alpha is still refused (exit 6).
- [x] G7. Two new cases in `tests/fm-wake-report-before-ack.test.sh`, through a copy of `bin/` whose outcome store runs a hook before or after the real append: `test_a_grant_ending_during_the_save_leaves_the_alert_pending` (the grant is released after save's checks and before the append: the outcome is kept, nothing is saved or covered, the report says it answers no alert, and acknowledgements under the ended grant and under the next grant, naming the report, leave the alert queued, never shown `REPORTED`); `test_a_report_failing_after_its_verdict_is_written_leaves_the_alert_pending` (the index turns unwritable right after the append: the verdict is in the store, the saved line cannot be written, the report fails saying not to report again, the acknowledgement naming it consumes nothing and the drain shows `UNCERTAIN REPORT`; once the index is writable the next reader records the save by id and the same acknowledgement clears the alert once, with one outcome stored).
  Found by the second case and fixed: when the saved line could not be written, `save` printed no outcome seq, so the report command said "outcome store append failed (nothing recorded)" although the verdict was stored. `save` now prints the seq in that case too, and the report says "recorded seq N as report ID, but it is not bound to its alerts, so they stay queued; do not report it again" (header updated).
- [x] G8. `tests/fm-supervision-host-drain.test.sh` `test_report_before_ack_keeps_main_outcomes_and_silence` (main's side of the report-before-ack flow, on a host home) now also drains main a second time after both acknowledgements: the captain escalation is presented again with its `mark-processed --through 1` line (the branch's and main's wake acknowledgements never process it), the visible routine outcome is not repeated, the silent routine outcome never appears, and the store holds all three; it already checked the first presentation and that the silent row stays stored. `tests/fm-wake-report-before-ack.test.sh` runs with the host off, so its main case cannot show the presented section; this case is the main case for that.
- [x] G9. Two real-turn cases in `tests/fm-supervision-host.test.sh`, through the host and its stub engine with two new modes (`stop-after-save`, `stop-after-ack` in `tests/supervision-host-helpers.sh`): the turn claims its lease and reports (and, in the second, acknowledges), then blocks, and the test kills the host outright there; the bounded engine's watchdog stops the engine. A fresh host then recovers through its own restart path (activation releases the branch's leases, its grant replaces the dead one), nothing reconstructed or released by the test.
  `test_turn_killed_between_save_and_acknowledgement_is_recovered_by_the_restart`: the restart's drain shows the alert `REPORTED` and its printed acknowledgement names the saved report's id; the turn acknowledges with no second report (one outcome), the lease the killed turn held is released, and the turn counts as handled.
  `test_turn_killed_between_acknowledgement_and_lease_release_is_recovered_by_the_restart`: the alert stays consumed, the restart releases the held lease, runs no second turn and saves no second outcome.
- [x] G10. New `tests/fm-wake-report-replay.test.sh` `test_replay_skips_an_action_proved_complete`: the branch steers for real through `bin/fm-send.sh` (stubbed tmux pane; each steer that runs leaves one durable record in the task's inbox, so the record count is the execution count), the steer is recorded against the alert (`acted`), then the report saved after it is the proof it completed (its cover supersedes the action record); the turn stops before its acknowledgement. On replay the drain shows the alert `REPORTED`, not uncertain, the replay turn follows the prompt's rule (act only on a row neither `REPORTED` nor `UNCERTAIN REPORT`) and acknowledges: the steer ran exactly once, one outcome, alert consumed. With one fact changed (stopped after the steer, before the report) the replay shows `UNCERTAIN REPORT ... steer (fm-send)`, the turn does not steer again, and the alert stays queued.
- [x] G11. The comparison script (`data/ripplez-1269-report-id/s7/compare.sh` in the firstmate home, output `s7/compare-run1.log`) now gives every example its own row with calls, instruction bytes, output bytes, elapsed time, missed updates and duplicates: worker status per example (20 honest updates, stale launch, another task, forged line in a multiline note), and supervision per example with the branch prompt bytes it reads (per turn, times the turns the example takes). Tables under "Old and new paths compared" replaced.
- Tests for G9 and G10 (Stojack, bash 5.3.20, log `data/ripplez-1269-report-id/s7/gaps-run1.log`): the two new host cases with `test_replayed_wake_already_reported_is_handled_without_a_second_report`, and `test_replay_skips_an_action_proved_complete` with `test_interrupt_after_an_action_before_the_report`: all pass.
- Tests for G5-G8 (Stojack, bash 5.3.20, log `data/ripplez-1269-report-id/s6/gaps-run1.log`): `tests/fm-wake-report-before-ack.test.sh` whole (17 cases), `test_report_before_ack_keeps_main_outcomes_and_silence`, and `tests/fm-pi-branch-extension.test.sh` whole: all pass. (The log's trailing reruns of four cases in the same process fail only because the runner reran them over their own leftover homes; the runner now runs a file without `fm_test_run` whole, once.)
- Tests for G1-G4 (Stojack, bash 5.3.20, logs `data/ripplez-1269-report-id/s5/gaps-run1.log` and `gaps-run2.log`): `tests/fm-task-status.test.sh` whole (12 cases) passes; `test_relaunch_rebuilds_the_switch`, `test_relaunch_gives_the_replacement_a_fresh_launch_token` and `test_launch_exports_task_launch_token` pass.

## Plan

Words used below.
A *row* is one queued alert line in `state/.wake-queue`; its *row checksum* is `cksum` of the whole line (epoch, sequence, kind, key, payload), so a different alert that reuses a sequence never matches.
The *grant token* is the identity of one publication (item 2).
A *report id* is 32 lowercase hex characters from `/dev/urandom`, minted by reserve and never reused, like the grant value.
The *report index* is the new append-only file `state/.wake-report-index` (item 2 owns its format; `bin/fm-wake-grant.sh`'s header states it in full and every other mention points there).

### 1. Short status command for new ship and scout launch briefs

Carry over from PR 132 at 875718f9 (plan part 6), then rerun every test here.
Files to carry: `bin/fm-task-status.sh` (new), `bin/fm-brief.sh` (rule 4 renders the command; one-line plain append for a home stepped back to a version without it; ship and scout briefs say to record a cleared wait as `working`), `bin/fm-classify-lib.sh` (`[closes=own]`, `clear-own`, fold version 10), `bin/fm-fleet-ledger.sh` header, `bin/backends/t3code.sh` comment, `docs/configuration.md`, `docs/fleet-ledger.md`, `docs/scripts.md`, `docs/t3code-backend.md`, `.agents/skills/operational-home-layout/SKILL.md` lines that name the command, and the matching tests.
Take them with `git show 875718f9:<path>` and diff each against main so only item 1's lines come over; none of PR 132's grant, index or replay code comes with them.
Approach as built there: the command is `fm-task-status.sh <state>/<task>.status <config-dir> <verb> [--key] [--on] [--wait job] [--until] [--] <note>`; it stamps the time, checks `FM_TASK_ID` equals the status file's task and `FM_TASK_LAUNCH` equals the task record's `spawn_gen` under the task record's lock (the lock spawn and relaunch hold when they replace the launch token), validates verb, wait and decision key, refuses multiline notes, writes `[closes=own]` on `done`/`failed` so a completion never closes a supervisor's decision, appends, then runs the ledger and doorbell; a doorbell failure after the write is recovered once by the watcher's ordinary status scan.
A launch with no `FM_TASK_LAUNCH` (started by an older version) is refused with the plain append line it can still use.
Old briefs already running keep their recipe and it keeps working unchanged.
Secondmate charters keep the old recipe (the spec names only ship and scout briefs).
Decisions kept from PR 132, with their reasons, are in its `PROGRESS.md` "Item 1, as built" and R1.6-R1.9; restate each one here when building, as decided again on this branch.
Open question (raised as `needs-decision` at the end of the planning session, key `spawn-launch-token`): PR 132 exported `FM_TASK_LAUNCH` from five one-line spots in `bin/fm-spawn.sh` (pane exports, launch-env allowlist, Bridge env, T3 env, polytoken keep-list), and this build's instructions leave `bin/fm-spawn.sh` to ripplez #1289.
The launch token is minted at spawn and nothing else reaches the worker's environment, so without those lines the command cannot reject a stale launch, which spec item 1 requires.
Recommendation: carry the five lines; PR https://github.com/jjtylr/firstmate/pull/133 (ripplez #1289) changes `bin/fm-spawn.sh` only in other hunks (329, 905, 2528, 2667, 3686-3730, 4845-5039, 5131, 9883), so the two merge without a textual conflict.
Alternatives: wait for PR 133 to land and add the lines on top (same lines, later); or ship item 1 without launch binding (fails spec item 1).
Answered (firstmate, 2026-12-23, option A): carry the five one-line `FM_TASK_LAUNCH` exports in `bin/fm-spawn.sh` and nothing else in that file.
PR 133 is still changing after its review: if it lands first, merge main and re-check those five lines before the done line.
Test: `tests/fm-task-status.test.sh` whole: `test_writes_one_stamped_line`, `test_decision_rules`, `test_refuses_another_task_or_stale_launch`, `test_refuses_injection_and_bad_tags`, `test_notification_failure_recovers_once`, `test_watcher_recovers_failed_notification_once`, `test_old_brief_recipe_still_works`, `test_rendered_brief_command_works`, `test_checks_hold_through_the_append`, `test_new_brief_after_going_back`; plus the cases PR 132 added to `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh` and `tests/fm-spawn-compact-adviser-disable.test.sh`, and its small fixture edits in `tests/fm-backend-t3code.test.sh`, `tests/fm-polytoken-harness.test.sh` and `tests/fm-inactive-reconcile.test.sh` where they belong to item 1.
During the session run only those files.
Rollback: main reads a `[closes=own]` completion as `done` (it clears every decision, as before); prove it with main's `status_open_decisions` on a status file holding one.
Risk: concurrency (the command and a spawn or relaunch can write the task record at once; it holds the record's lock across its checks and append).

Item 1, as built (session 3, claude-opus-5-5; passes; commit bfb961ef):
- Carried from 875718f9 by applying `git diff ceedf8be 875718f9` (ceedf8be is PR 132's base; main's only change since, PR 131, touches none of these files) for exactly: `bin/fm-task-status.sh`, `bin/fm-brief.sh`, `bin/fm-classify-lib.sh`, `bin/fm-fleet-ledger.sh` header, `bin/backends/t3code.sh` comment, `docs/configuration.md` (`FM_TASK_LAUNCH`), `docs/fleet-ledger.md`, `docs/scripts.md`, `docs/t3code-backend.md`, `tests/fm-task-status.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh`, and the `FM_TASK_LAUNCH` fixture lines in `tests/fm-backend-t3code.test.sh` and `tests/fm-polytoken-harness.test.sh`.
  Every one of those hunks is item 1 only (checked by reading each); no grant, index or replay code came with them.
- Left out, because they belong to items 2-3: PR 132's `.agents/skills/operational-home-layout/SKILL.md` hunk (it names the grant's row-task record and `.wake-row-outcomes`, not the command), the `docs/pi-supervision-branch.md`, `docs/supervision-host.md` and `docs/watcher-continuity.md` hunks, and the `tests/fm-inactive-reconcile.test.sh` edit (it reports a branch grant before acknowledging).
- `bin/fm-spawn.sh`: exactly the five one-line `FM_TASK_LAUNCH` exports (pane export, launch-env allowlist, Bridge env, T3 env, polytoken keep-list) and nothing else, as answered.
  Decision: PR 132's comment lines in that file (two header paragraphs, the polytoken comment's name list, the pane-export comment) are not carried. Reason: the answer allows only the five lines; the token is documented in `bin/fm-task-status.sh`'s header and `docs/configuration.md`, so the one gap is that `bin/fm-spawn.sh`'s own header and the polytoken comment do not name `FM_TASK_LAUNCH` (follow-up for firstmate once PR 133 lands, not a behavior difference).
- Decisions kept from PR 132, decided again here with the same reasons:
  - Command form `fm-task-status.sh <state>/<task>.status <config-dir> <verb> [--key] [--on] [--wait job] [--until] [--] <note>`, not `--task <id>`: a home may override `state/` and `config/` separately, so the brief names both paths anyway, and the task is the file's name, which `FM_TASK_ID` must equal.
  - Rule 4 maps every `<state> [tags] [at=<epoch>]: <note>` line elsewhere in the brief onto the command in one sentence instead of rewriting each: those lines live in several owners (`bin/fm-dod-lib.sh`, `bin/fm-session-runner-lib.sh`, which another build owns, the ask-user block).
  - `FM_TASK_LAUNCH` rides beside `FM_TASK_ID` on its existing channels, not as an `export` inside the launch command: a launch-command export would change launch text many harness tests pin.
  - `done`/`failed` are refused only while a decision the task raised itself is open; a supervisor-reserved key (`pending-reply-`, `remote-reply-continuity-`, `captain-hold-`) does not block completion and stays open after it, through the `[closes=own]` tag (fold version 10): the worker cannot close those keys, and changing what an untagged completion means would reopen decisions past completions settled.
  - A launch with no `FM_TASK_LAUNCH` (started by an earlier version) is refused with the plain append line it can still use; a new brief's rule 4 also carries a one-line plain append for a home stepped back to a version without the command (R1.6).
  - A non-default pause or resolve verb rides on the rendered command as an environment assignment: the worker's environment does not hold firstmate's.
  - Ship and scout briefs record a cleared wait as `working`, never `resolved` (R1.8); secondmate charters keep the old recipe and text (the spec names only ship and scout briefs).
  - The command holds the task record's lock (the one spawn and relaunch hold while publishing a new `spawn_gen`) across its launch and decision checks and its append, and re-checks when the status file grew meanwhile (R1.9).
- Tests run on Stojack (bash 5.3.20), logs under `data/ripplez-1269-report-id/s3/` in the firstmate home: `tests/fm-task-status.test.sh` whole (12 cases), `tests/fm-classify-decision-key.test.sh` whole, `tests/fm-spawn-compact-adviser-disable.test.sh` whole, `tests/fm-brief.test.sh` whole (54 cases), and `test_spawn_leases_slot_creates_thread_and_starts_launch_turn` (t3code) and `test_polytoken_launch_carries_the_hybrid_contract` (polytoken) alone: all pass.
- Rollback proof (passes): on one status file holding a supervisor `pending-reply-` decision, a task-raised decision and a `done [closes=own]` line, main's (a8dae9ef) `status_open_decisions` returns nothing (the completion clears every decision, as before), and this branch's keeps only the supervisor decision.
- What failed first, all from the job's copy rather than the change: the offload copy has no git history, so the "previous version" cases (`merge-base HEAD origin/main`) and every spawn case (firstmate-history check) refused; fixed by sending a `git bundle` of HEAD and origin/main with the job and committing the copied tree on top of it.
  `tests/fm-brief.test.sh`'s `test_branch_prefix_command_is_shell_safe` then failed only because the job's temp path contains a `.fm-offload.*` component, which git refuses inside a branch name; with `TMPDIR` under `/tmp` the whole file passes. Later sessions: run spawn and brief tests the same way (bundle, `TMPDIR=/tmp/...`).

### 2. Verdict saved against the granted alerts, by report id, before they are acknowledged

Plan parts 1 and 2, the in-turn half of part 3, and from part 6 the fresh grant token and the exact-token acknowledgement.

Grant record and token (carried from PR 132's item 5, simplified):
- `publish GENERATION [--unscoped] SEQUENCE[=TASK]...` writes, beside the unchanged rows file, the row-task record `state/.branch-eligible-row-tasks`: header `fm-branch-grant-tasks-v1<TAB><scoped 0|1><TAB><grant value>` and one `<seq><TAB><task or ->` line per row.
  The grant value is 32 hex characters from `/dev/urandom`, fresh per record; publish writes nothing and exits 1 when it cannot read one.
  Decision: no outcome-store tail (floor) in the header. Reason: the ruling takes out every match by floor; with ids nothing reads it. No released version reads this record, so its shape is ours to set.
- Token: `<owner generation>.<grant value>.<cksum of the record>` (`fm_wake_branch_grant_token_locked` in `bin/fm-wake-lib.sh`); a record without a valid value yields no token.
- New subcommand `token GENERATION` prints the live token, so the host and Pi record the token their turn was granted under (host turn file gains `grant=<token>`; Pi keeps `wakeGrantToken` beside `wakeGrantGeneration`).
- Dispatch passes each row's task: `scopeForUnreadWake` gains `taskBySeq`, `grantRowArgs` builds `SEQUENCE=TASK` arguments, `bin/fm-branch-dispatch.mjs scope` prints a `grant=` line the host passes straight to publish (carried from PR 132).

Report index, append-only, one record per line, every line `fm-wake-report-v1<TAB><kind><TAB>...`, written only under the wake queue lock with one `printf >>` per line (state the full format in `bin/fm-wake-grant.sh`'s header):
- `reserve <id> <token> <task> <actor> <launch> <epoch> <rows>`: rows is `<seq>:<row checksum>` joined by `,`, or `-` for a report that answers no alert (a further report in the same wake, or a fleet heartbeat follow-up).
- `saved <id> <outcome seq>`: the outcome was saved while the reservation was live.
- `cover <id> <outcome seq> <seq>:<row checksum>`: that exact row is answered by that report.
- items 3 and 4 add `late`, `retired`, `superseded` and `acted` lines.
Decision: a new file, not PR 132's rewritten `.wake-row-outcomes`. Reason: the ruling requires reservation records that are never deleted or rewritten; a separate append-only file keeps that obvious and leaves main's files untouched.
Decision: the index is pruned only of dead records: under the queue lock during a branch acknowledgement, every line of a report id whose reserved rows have all left the queue (by whole row) and whose grant is no longer live is dropped, keeping every other line byte for byte. Reason: without it the file grows without bound; a save under a pruned id finds no record and binds nothing, the same outcome as a late save.

Reserve: `fm-wake-grant.sh reserve --grant TOKEN --task TASK --actor ACTOR --launch LAUNCH [SEQUENCE...]` (replaces PR 132's `cover-check --reserve`):
- Under the queue lock: the live token must equal TOKEN (else refuse, exit 1: the grant is no longer current); choose rows with PR 132's `select_rows_locked` rule (the task's only unanswered row, or the named rows widened to their folded group, a row of another task refused, an unscoped grant's rows that name no task), minus its floor logic.
- A chosen row already covered is left out; if every chosen row is covered by a report reserved under this same token, the report answers nothing new (rows `-`, it still saves); if covered by a report reserved under another token, refuse (exit 4): the wake is a replay, acknowledge instead.
  Decision: "answered in this wake" is read from the covering report's reserved token, not an outcome-store floor. Reason: it is by id, and the ruling takes floors out.
- Mint the id, append the `reserve` line, print the id and the chosen rows (`<id> <seq ...>` on one line).

Save: `fm-wake-grant.sh save ID --actor ACTOR --launch LAUNCH -- <fm-branch-outcome.sh append arguments>`:
- Under the queue lock, refuse (exit 1, nothing saved) unless the id's reservation exists, has no `saved`/`late`/`retired`/`superseded` line, its token is the live token, and actor and launch match the reservation; release the lock.
- Run `fm-branch-outcome.sh append ... --report ID` (store lock only); it prints the outcome seq.
- Under the queue lock again: if the reservation is still live, append `saved ID SEQ`; item 4 adds the late branch. Print the seq.
- Decision: no nested locks (check, append, record). Reason: the store lock is never taken under the queue lock anywhere today; nesting risks a deadlock and holds the watcher's enqueue behind a whole-store validation. Item 4 closes the window between check and append.

Outcome row tag (`bin/fm-branch-outcome.sh`):
- `append --report ID` (routine and captain only) writes the row's `wake` as `<wake> [report=<id>]` (or `[report=<id>]` when the wake is empty); no new JSON key, so main's validator and every reader read the row as before.
- `append` refuses a `--wake` text that already contains `[report=`, so no caller can forge another report's tag.
- One reader helper `fm_wake_report_outcome <store> <id>` (in `bin/fm-wake-lib.sh`) prints `<seq><TAB><task>` for the row whose `wake` ends in that exact tag, ignoring an unterminated last line; it is the only way anything finds a saved outcome for a report.

Cover: `fm-wake-grant.sh cover ID --actor ACTOR --launch LAUNCH`:
- Under the queue lock: the reservation exists, actor and launch match, it has a `saved ID SEQ` line, and outcome SEQ carries the tag ID and the reservation's task (else refuse, exit 4).
- For each reserved `<seq>:<checksum>`: when a queued row has that sequence and that whole-row checksum and no `cover` line yet, append `cover ID SEQ <seq>:<checksum>`; print the rows covered.
- Never selects rows itself: it only covers rows the reservation named.
  Decision: cover reads nothing but the id's own records and the queue. Reason: PR 132's cover reselected rows by sequence from whatever grant was live, which is the check's second sequence.
- `bound GENERATION` (host and Pi replay counting) prints `<seq><TAB><outcome seq><TAB><id>` for each granted, queued row with a `cover` line.

Acknowledgement (`bin/fm-wake-drain.sh`):
- The branch's `WAKE_ACK_REQUIRED` line is `bin/fm-wake-drain.sh --grant <token> [--report <id>]... --ack-through N --recovery-generation G`; the drain adds a `--report` for each report id already covering a presented row (a replay).
- Parser: `--grant` first as on PR 132; `--report <id>` may appear any number of times anywhere before or after `--ack-through ... --recovery-generation ...`, so a model that appends it at the end still works; every reader of the `--ack-through ... --recovery-generation ...` tail is unchanged.
- A branch acknowledgement with no `--report`, or naming an id with no `reserve` line in the index, consumes nothing and exits 1.
  It must also name the live token at both lock phases (PR 132's `branch_grant_unchanged_locked`, carried).
  It consumes only granted rows at or below the cutoff that have a `cover` line for one of the named ids whose row checksum still matches the queued row whole; other granted rows at or below the cutoff stay queued and are named, exit 3 (PR 132's message, carried).
- Main's acknowledgement is unchanged and refuses `--report` as a usage error that consumes nothing.
- The inactive-outcome receipts and secondmate stall receipts retire only for consumed rows (PR 132's handling of the lock drop, carried).

Report surfaces:
- `bin/fm-branch-report.sh`: gains `--rows <seq,...>`; reads `grant=` and the turn id from the turn record; runs reserve (actor `branch`, launch = the turn id), then save, then cover; prints `recorded seq N [verdict] as report <id>; add --report <id> to the WAKE_ACK_REQUIRED command`.
  A failure after the save says not to report again (the acknowledgement-side finish is item 3).
- Pi `fm_branch_report` tool: optional `rows`; inside the existing ownership block runs reserve (launch `pi:<accepted generation>`), then `save` in place of the direct outcome append (same delivery and cursor handling after it), then cover; its result names the report id the same way.
- `bin/fm-branch-prompt.sh` steps 4 and 5: name rows when several alerts; after the report, run the printed acknowledgement with `--report <id>` for each report made in this turn.
- `bin/fm-supervision-host.sh`: publish with `$grant`, record `grant=` and `generation=` in the turn file.
- `fm_wake_queue_prune_task` keeps a row the branch grant holds (PR 132's R1.1, carried) so a cleanup the branch runs cannot drop the alert it is handling before its report.

Docs: `bin/fm-wake-grant.sh` header (owner of the record, index and tag formats), `bin/fm-wake-drain.sh` header (`--grant`, `--report`), `bin/fm-branch-outcome.sh` header (the tag inside `wake`), `bin/fm-branch-report.sh` header, `docs/watcher-continuity.md` "Per-actor acknowledgement" (one paragraph, pointing at the grant script's header), `docs/pi-supervision-branch.md`, `docs/supervision-host.md`; `docs/configuration.md` only where it names these files.

Test: rebuild `tests/fm-wake-report-before-ack.test.sh` from PR 132's file on the id interface, throwaway homes, fabricated alerts for tasks `alpha` and `beta`:
`test_acknowledgement_without_a_saved_report_keeps_the_alert` (no `--report`: exit 1, row kept), `test_an_unknown_report_id_consumes_nothing` (new: a well-formed id the index does not hold: exit 1, nothing consumed; this is the brief's checkable failure), `test_one_report_clears_only_the_alerts_it_names` (two alerts, one report naming one: the other stays; naming both clears both once), `test_a_failed_report_leaves_its_alert_pending`, `test_a_stale_grant_binds_nothing` (reserve under a token no longer live: refused, nothing saved), `test_an_alert_arriving_after_the_grant_survives`, `test_a_report_binds_only_its_own_task_and_grant`, `test_an_unscoped_grant_still_binds_only_the_reported_task`, `test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row` (includes the no-grant refusal, PR 128's first-check R1.4 case), `test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant` (PR 132's item 5 case: identical live republish keeps the token; after release and republish of the same row the tokens differ and grant A's acknowledgement consumes nothing; B's consumes once), `test_a_report_cannot_save_or_cover_under_another_actor_or_launch` (new), `test_a_forged_report_tag_is_refused` (new: `--wake` containing `[report=`), `test_cleanup_keeps_a_granted_alert_until_it_is_reported`, `test_main_drain_and_acknowledgement_keep_their_meaning`, `test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse`;
Pi: `tests/fm-pi-branch-extension.test.sh` `test_pi_branch_acknowledgement_requires_a_saved_report` and `test_pi_branch_two_alerts_and_a_failed_report` (from PR 132, on ids);
host: `tests/fm-supervision-host-drain.test.sh` `test_report_surface_enforces_actor_turn_and_scope` and `test_report_before_ack_keeps_main_outcomes_and_silence` (from PR 132, on ids).
Existing tests that acknowledged as the branch with no report save one first through a `tests/lib.sh` helper (PR 132's `fm_test_report_branch_grant` and `fm_test_ack_grant`, updated to pass `--report`); carry `tests/fm-wake-queue.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/supervision-host-helpers.sh`, `tests/wake-helpers.sh` and `tests/fm-wake-drain-outcome-backstop.test.sh` edits the same way.
During the session run only the files this item changes.
Risk: data (a wrong binding lets an acknowledgement clear an alert whose outcome was never saved).

Item 2, as built (session 4, claude-opus-5-5):
- Base: applied PR 132's diff (ceedf8be..875718f9) for the grant, wake library, drain, report surfaces, dispatch, Pi extension and their tests, then removed every summary, floor and collision path and rebuilt binding on report ids. Nothing of `fm_wake_coverage_resolve_locked`, `fm_wake_summary_sum`, `.wake-row-outcomes` or `cover-check` remains.
- Row-task record header is three fields (`fm-branch-grant-tasks-v1`, scoped, value); no floor. Token as planned.
- `bin/fm-wake-grant.sh`: `token`, `reserve`, `save`, `cover`, `bound` as planned; its header owns the record, index and tag formats.
  Decision: `save` checks `--task` in the append arguments equals the reserved task. Reason: the security line binds reports to their task, and save is where the task reaches the store.
  Decision: when the grant ended between save's check and its append, `save` keeps the outcome, records no `saved` line, prints the seq and exits 1 ("answers no alert"). Reason: an outcome saved after its grant ended must cover nothing; item 4 turns this into a `late` line.
  Decision: `cover` covers only rows still queued whole, never requires the token to be live. Reason: item 3's replay covers under a later grant; a stale report still cannot cover, because it can only save while its own grant is live.
- Outcome tag: `append --report ID` writes `<wake> [report=<id>]`; any `--wake` containing `[report=` is refused (exit 2). `fm_wake_report_outcome` finds a row by the exact tag immediately before `","verdict":"`, which escaped text cannot imitate, ignoring an unterminated last line.
  Decision: `bin/fm-branch-report.sh` rewrites `[report=` to `(report=` in a defaulted wake reason. Reason: a status line quoted in the turn's wake reason must not make an honest report fail as a forged tag.
- Drain: `--report <id>` is taken out of the arguments wherever it appears; a branch acknowledgement with none, or naming an id with no `reserve` line, consumes nothing (exit 1); main refuses `--report` (exit 2). Consumption is `fm_wake_report_covered_rows_locked`: granted, at or below the cutoff, and covered by a named id whose reserve line names that exact `<seq>:<checksum>` and whose `saved` line names the covering outcome.
  The branch's printed acknowledgement adds `--report <id>` for every report already covering a presented row (a turn that reported and stopped before acknowledging).
  Pruning (`fm_wake_report_prune_locked`) runs at the end of every branch acknowledgement.
- Left for item 3 (removed from what PR 132 carried): the drain's `REPORTED` and `UNCERTAIN REPORT` lines, the finisher, the host's `record_replayed_receipts`, Pi's replay-only acceptance, the lease guard's `acted` records, and the replay test cases (host and Pi).
- Fixture change: `tests/fm-pi-branch-extension.test.sh`'s `dispatch` helper wrote the byte-identical row `1<TAB>1<TAB>signal...` for every wake, so a second wake was the same whole row an earlier report had answered and reserve correctly refused it as a replay. It now advances the row's epoch per dispatch (sequence stays 1), as real rows always differ. Two other assertions pinned the untagged wake text (`"wake":"signal: working"`, `"wake":"signal: alpha.status"`) and now expect the `[report=<id>]` tag.
- Test helpers: `fm_test_report_branch_grant` reserves, saves and covers through the real script and prints the id; `fm_test_ack_reports <state>` prints `--report <id>` for each reservation; the host stub names the ids its turn's reports printed.
- Tests run on Stojack (bash 5.3.20), logs under `data/ripplez-1269-report-id/s4/` in the firstmate home, all pass:
  `tests/fm-wake-report-before-ack.test.sh` whole (15 cases, run1); `tests/fm-supervision-host-drain.test.sh` whole and `tests/fm-supervision-host.test.sh` whole (29, run3); `tests/fm-pi-branch-extension.test.sh` whole (run4, includes `test_pi_branch_acknowledgement_requires_a_saved_report` and `test_pi_branch_two_alerts_and_a_failed_report`); the changed cases of `tests/fm-wake-queue.test.sh` (eight branch acknowledgement cases), `tests/fm-wake-drain-outcome-backstop.test.sh` and `tests/fm-inactive-reconcile.test.sh` (run2).
- What failed first: run2's host suite timed out once waiting for a host to stop on TERM while Stojack ran far over its load limit; the whole file passed on run3 with no change. Run2/run3 found the two wake-text assertions and the Pi fixture above.

### 3. Interrupt and replay finish once, by report id; old and new paths compared

Plan part 3 (replay by id only, `UNCERTAIN REPORT`), from part 6 the lease-guard action records, the R1.2 case and the comparison tables.

- One finisher, `fm_wake_report_finish_locked` in `bin/fm-wake-lib.sh`, run under the queue lock first by every reader: `reserve`, `cover`, `bound`, the drain's presentation (both actors) and the branch acknowledgement.
  For each reservation with no `saved`/`late` line whose outcome `fm_wake_report_outcome` finds (by its id only): if the reservation is live, append `saved` (the save completed and its process stopped before recording it).
  Then for each `saved` id, cover its reserved rows exactly as `cover` does (same sequence, same whole-row checksum, still queued, not yet covered).
  So whichever runs first after an interruption finishes the binding once; nothing is ever matched by summary, floor or time.
- Replay across a new grant: a reservation saved while its grant was live keeps its `saved` line when the grant later ends (item 4 records that at retirement), so the next turn's drain covers the identical row under its new grant and shows it `REPORTED`, and that turn's acknowledgement names the id the drain printed.
  Decision: binding needs the reservation's own token only at reserve and save; replay then binds by id and whole row under any later grant. Reason: every turn publishes a new token, so requiring the live token at replay would leave every interrupted report uncertain and force a second report, which spec item 3 forbids; a stale report cannot use this, because it can only save while its own grant is live (item 4), and it covers only the exact rows it reserved.
- Drain presentation (both actors) prints after the rows: `REPORTED: row N is already answered by saved outcome S (report <id>); acknowledge it, and do not report or act on it again`, and `UNCERTAIN REPORT: row N ...` for a row named by a reservation with no saved outcome, by a `late` save, or by an `acted` line, as PR 132 printed them; never inside the row lines.
- Action records (PR 132's R1.5, carried onto the index): before the branch steers, controls, cleans up or fails over approval for a task, `fm_lease_guard` runs `fm-wake-grant.sh acted TASK ACTION`, which appends `acted <token> <task> <seq>:<row checksum> <epoch> <action>` for each granted row of the task (in an unscoped grant with none, each row that names no task); an action that cannot be recorded is refused. A `cover` for the row supersedes it.
- Host: `record_replayed_receipts` counts outcomes already covering a granted row (from `bound`) as this turn's receipts; Pi accepts a prompt with no new report when every claimed row was covered before it started (both carried from PR 132).
- `bin/fm-branch-prompt.sh`: the replay lines (`REPORTED` and `UNCERTAIN REPORT`) as on PR 132, plus that the printed acknowledgement already names the ids of `REPORTED` rows.
- Leases: no change expected (activation releases every branch lease; prove a second release is a no-op as PR 132 did).

Critical sequence 1 (test first, at 875718f9, where it must fail): new file `tests/fm-wake-report-id.test.sh`, one throwaway home, task `alpha`, distinct non-folded alerts r1 and r2, one grant.
The file must run unchanged on both trees, so it drives only interfaces both have: `bin/fm-wake-grant.sh activate`/`publish`/`release`, `bin/fm-branch-report.sh --task alpha --rows N --summary S` as the branch actor with a host turn record, the branch drain, and the printed acknowledgement.
To stop a report between its reservation and its save, the test runs a copy of `bin/` in which `fm-branch-outcome.sh` is a shim that waits on a per-report FIFO before running the real append; "stops" is killing that report while it waits.
The acknowledgement step adds `--report <id>` for each id a report printed (`--report [0-9a-f]{32}`), and nothing on a tree whose reports print none.
Assertions read the queue and the drain's `REPORTED`/`UNCERTAIN REPORT` lines, which both trees print.
- `test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued`: A reports r1 with S and is held before its save; B reports r1 with S, saves and covers; C reports r2 with S and is killed before its save; A is released, saves and finishes; replay (release, activate a new generation, publish, branch drain, acknowledgement).
  Expect: r2 still queued and shown `UNCERTAIN REPORT`, never `REPORTED`; r1 consumed once; the store holds exactly two outcomes (A's and B's).
  At 875718f9: replay binds A's outcome to r2 and the acknowledgement consumes it, so the test fails.
- `test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once` (one fact changed: when A's save lands): A is released right after B reserves, before B saves and before C reserves; then B saves, C reserves r2 and is killed, replay.
  Expect: r1 covered once, by A's outcome; B's outcome is saved and covers nothing (r1 was already answered); r2 still queued and `UNCERTAIN REPORT`; two outcomes stored.
  Why they differ: an outcome covers only rows its own reservation named and no saved report answered first, so in the first case A's late outcome covers nothing (B answered r1, and A never reserved r2), and in the second A answers r1 first; in both, only C's own saved outcome could cover r2.
- If the first case truly cannot be made to fail at 875718f9, stop with `needs-decision [on=architect]` and the evidence.

Also in `tests/fm-wake-report-replay.test.sh`, rebuilt from PR 132's file on ids: `test_interrupt_before_the_save_reports_once_on_replay`, `test_interrupt_after_the_save_finishes_without_a_second_report` (interrupted between saving and recording `saved`, and between `saved` and `cover`), `test_acknowledgement_alone_finishes_an_interrupted_report`, `test_interrupt_after_binding_and_after_ack` (between acknowledging and releasing the lease: replay consumes nothing twice and releases once), `test_interrupted_report_finishes_only_its_own_alert`, `test_unreadable_store_keeps_the_alert_visible`, `test_same_summary_reports_are_simply_two_ids` (replaces PR 132's collision tests: two unfinished reports with the same summary and overlapping rows, either order, each binds only its own saved outcome's rows, an unsaved one leaves its rows `UNCERTAIN REPORT`), `test_follow_up_report_never_finishes_another_alert` (PR 128's first-check R1.2 case, both orders), `test_interrupt_after_an_action_before_the_report` (an `acted` row replays `UNCERTAIN REPORT` naming the action; an action that cannot be recorded is refused), `test_no_match_by_summary_floor_or_time` (new: an outcome with the right task and summary but no tag, or another id's tag, covers nothing);
host replay `tests/fm-supervision-host.test.sh` `test_replayed_wake_already_reported_is_handled_without_a_second_report` and `test_report_without_acknowledgement_hands_the_wake_to_main`.

Old and new paths compared: rerun PR 128's comparison (its script is `data/ripplez-1269-save-before-clear/s4/compare.sh` in the firstmate home; copy it under this build's data folder and point it at this branch) on the same fabricated examples: worker status (20 runs: brief bytes, rule 4 bytes, `<epoch>` to type, command bytes, output bytes, ms per status, stale launch, other task and forged `done` lines written) and supervision branch, one turn each (one alert; acknowledged before the report, which then fails; two alerts, one report; replay after a saved report; and new rows for the two critical sequences): calls, output bytes, ms, outcomes saved, alerts still queued, lost and duplicates; branch prompt bytes.
No real model runs, so tokens are reported as not measured unless the session finds a real measurement.
The audit's 914 direct writes and 60 unguarded command sequences are opportunities, not lost alerts or promised savings; say exactly that.
Results go into this file under "Old and new paths compared" and into the pull request; rerun at the final head if code changed after.
Test: critical sequence 1 in `tests/fm-wake-report-id.test.sh`: `test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued` fails at 875718f9 and passes at head, beside `test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once` passing at head; plus `tests/fm-wake-report-replay.test.sh` whole (the ten cases listed above), `tests/fm-supervision-host.test.sh` `test_replayed_wake_already_reported_is_handled_without_a_second_report` and `test_report_without_acknowledgement_hands_the_wake_to_main`, item 2's test files rerun, and the comparison script's tables filled in under "Old and new paths compared".
During the session run only the files this item changes.
Risk: data (a replay that covers the wrong row clears an alert without its own report).

Item 3, as built (session 5, claude-opus-5-5):
- `bin/fm-wake-lib.sh`: `fm_wake_report_finish_locked` (the one finisher), `fm_wake_report_row_states_locked` (what the drain prints per row), `fm_wake_report_index_append_locked` (the one index writer, used by the grant script too); pruning also drops `acted` lines whose token is not live and whose row is gone.
- The finisher runs first in `reserve` (a store it cannot read refuses the reservation), `cover`, `bound`, the drain's presentation (both actors) and branch acknowledgement, and in every path that ends or replaces a grant: `activate`, `publish` of a new record, `release`, `deactivate`, and main's reclaim of a dead owner's grant.
  Decision: the grant-ending paths finish their reports now, not in item 4. Reason: without it, a save that landed while its grant was live but stopped before its saved line would be left uncertain after the release that every replay starts with, forcing a second report, which spec item 3 forbids; item 4 adds the `retired`/`superseded`/`late` lines on top.
- `cover` keeps its refusals (actor, launch, saved line, tag) and then lets the finisher do the covering; it prints the rows this report covers.
- `save`: when another reader's finisher recorded this save's saved line while the append ran, save treats it as its own success.
  Reason: found while wiring the finisher into `reserve`; without it a concurrent drain would make an honest save report "answers no alert".
- `acted TASK ACTION` (carried from PR 132's R1.5 onto the index): `acted <token> <task> <seq>:<sum> <epoch> <action>` for each granted, queued row of the task (unscoped grant with none: rows that name no task); no live grant records nothing; a failed write makes `fm_lease_guard` refuse the action (exit 3).
- Drain: after the presented rows, `REPORTED: row N is already answered by saved outcome S (report <id>); ...`, or `UNCERTAIN REPORT: row N had an action (...) started at ...` (an acted line wins), or `UNCERTAIN REPORT: row N had a report started at ... that is not confirmed saved; ...`.
- Host `record_replayed_receipts` and Pi's replay-only acceptance restored from PR 132, reading `bound`'s three fields; prompt lines for `REPORTED` and `UNCERTAIN REPORT` restored.
- Decision: pruning moved from the branch acknowledgement to the grant-ending paths (and main's reclaim), with no live token.
  Reason: `test_interrupted_report_finishes_only_its_own_alert` found that an acknowledgement exiting 3 pruned a report the same printed acknowledgement still names, so running it again after the remaining report was refused ("not a report this home holds"); once a grant has ended none of its printed acknowledgements can succeed, so nothing pruned then is still named. A pruned reservation still binds nothing (a save under it finds no record), and a report whose rows are still queued is never pruned.
  `test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant` now expects the refusal of report A (pruned when its grant ended) rather than exit 3; the queue assertion is unchanged.
- Docs: `bin/fm-wake-grant.sh` header ("Replay", "Actions", the acted line, pruning), `bin/fm-wake-drain.sh` header, `bin/fm-lease-lib.sh` header, `docs/watcher-continuity.md` (one bullet), `docs/supervision-host.md` and `docs/pi-supervision-branch.md` (one clause each).
- Tests: new `tests/fm-wake-report-id.test.sh` (critical sequence 1, both cases) and `tests/fm-wake-report-replay.test.sh` (the ten cases), host `test_replayed_wake_already_reported_is_handled_without_a_second_report` with stub modes `captain-noack` and `replay`.
  The unreadable-store case makes the store unreadable (mode 000) rather than appending a non-JSON line as PR 132 did: the reader finds a report's row by its exact tag, so a bad line elsewhere does not hide it.
- Fails first (Stojack, `s5/seq1-run1.log`): at 875718f9 `test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued` fails: the replay drain prints `REPORTED: row 2 is already answered by saved outcome 2` (A's late outcome bound to C's alert), as the check described. At head both cases pass.
- Tests run on Stojack (bash 5.3.20), logs under `data/ripplez-1269-report-id/s5/` in the firstmate home, all pass: `tests/fm-wake-report-id.test.sh` and `tests/fm-wake-report-replay.test.sh` whole (`replay-run3`), `tests/fm-wake-report-before-ack.test.sh` whole (`replay-run3`), `tests/fm-supervision-host-drain.test.sh` and `tests/fm-pi-branch-extension.test.sh` whole (`item2-rerun-b`), `tests/fm-supervision-host.test.sh` whole across `item2-rerun-b`, `host-run2` and `host-run3` (the one failure in `item2-rerun-b` was this session's own assertion using a fixed-string matcher for a pattern), the seven branch-acknowledgement cases of `tests/fm-wake-queue.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-inactive-reconcile.test.sh`, `tests/fm-branch-supervision.test.sh` and `tests/fm-approval-failover.test.sh` (lease guard callers) whole (`item2-rerun-a`).
- Comparison script: `data/ripplez-1269-report-id/s5/compare.sh` in the firstmate home (PR 128's, given the turn record's grant token, `--report <id>` on acknowledgements, and rows for the two critical sequences); output `s5/compare-run1.log`. Rerun at the final head.

### 4. Reservation records are append-only; a late save binds nothing

Plan part 4, and with it the check's second sequence.

- Retiring: every path that ends a grant runs `fm_wake_report_retire_locked <reason>` under the queue lock before it changes the grant files: `activate`, `release`, `deactivate`, and main's `reclaim_stale_branch_grant_locked` (retired); a `publish` that writes a new record (superseded).
  For each reservation under the ending token with no `saved`/`late` line it first records `saved ID SEQ` for an outcome `fm_wake_report_outcome` already finds (that save landed while the reservation was live), then appends `retired <id> <reason> <epoch>` or `superseded <id> <new token> <epoch>`.
  Nothing is ever deleted or rewritten except item 2's pruning of dead records.
- Save's second step: when the reservation was retired or superseded between its check and its append, append `late ID SEQ`; the outcome stays in the store (kept), covers nothing, and the report command exits 1 saying so; its alert stays queued and the drain shows it `UNCERTAIN REPORT`.
- The finisher: an outcome found for a retired or superseded reservation with no `saved` line becomes `late`, never `saved`.
- Two reports on one row under one grant are two ids: neither supersedes the other (item 3's `test_same_summary_reports_are_simply_two_ids`).
- Docs: `bin/fm-wake-grant.sh` header (retire, supersede, late), `docs/watcher-continuity.md` one sentence.

Critical sequence 2 (test first, at 875718f9, where it must fail), in `tests/fm-wake-report-id.test.sh` with the same shim:
- `test_delayed_report_binds_nothing_to_the_replacement_alert`: grant A publishes sequence 1 for `alpha`; report A on row 1 is held before its save; release grant A; replace queue row 1 with a different `alpha` alert that reuses sequence 1 (fabricated, as a lost sequence counter would); publish grant B (same generation, `1=alpha`); release report A, which saves and finishes; branch drain under B; run B's printed acknowledgement, first as printed (no id), then with report A's id if it printed one.
  Expect: row 1 still queued after both, not shown `REPORTED`; report A's outcome kept in the store; nothing covers row 1.
  At 875718f9: A's `cover` reselects row 1 from grant B and binds it, and B's acknowledgement consumes it, so the test fails.
- `test_delayed_report_without_a_replacement_covers_its_own_alert` (one fact changed: no release and no replacement): report A is held, then released; it saves and covers row 1; grant A's printed acknowledgement with A's id consumes row 1 once, and running it again consumes nothing more.
  Why they differ: a report covers only the whole row it reserved, and only after saving while its own grant was live; with a replacement, its grant ended before its save and the row is a different alert, so it covers nothing; without one, both hold.
- Also: `test_save_after_retirement_is_kept_and_covers_nothing` (the outcome is appended through the outcome script with the retired id's tag, as a save racing the release would leave it: kept, `late`, row stays `UNCERTAIN REPORT`), and `test_retired_record_is_still_in_the_index` (the `reserve` line is byte-identical after release, with a `retired` line after it).
- If the first case truly cannot be made to fail at 875718f9, stop with `needs-decision [on=architect]` and the evidence.

Test: critical sequence 2 in `tests/fm-wake-report-id.test.sh`: `test_delayed_report_binds_nothing_to_the_replacement_alert` fails at 875718f9 and passes at head, beside `test_delayed_report_without_a_replacement_covers_its_own_alert` passing at head; plus `test_save_after_retirement_is_kept_and_covers_nothing` and `test_retired_record_is_still_in_the_index`, with items 2 and 3's test files rerun.
During the session run only the files this item changes, plus items 2 and 3's test files.
Risk: concurrency (a save racing a release or republish of its grant).

Item 4, as built (session 6, claude-opus-5-5):
- `bin/fm-wake-lib.sh`: new `fm_wake_report_retire_locked <index> <store> <ending-token> retired|superseded <reason|new-token>`: each reservation under the ending token with no saved, late, retired or superseded line gets its saved line when the store already holds its tagged outcome (it landed while the grant was live), else `retired <id> <reason> <epoch>` or `superseded <id> <new token> <epoch>`. The finisher gains the late rule: a retired or superseded reservation with no saved or late line whose tagged outcome turns up gets `late <id> <seq>`, never `saved`. `fm_wake_report_row_states_locked` gains a `late` state (after `acted`, before `started`).
- `bin/fm-wake-grant.sh`: `finish_before_grant_ends` now finishes, then retires, then prunes. Reasons: `activated`, `released`, `deactivated`; a publish that writes a new record supersedes with the new record's token (computed from the new record before it replaces the old one), or retires as `republished` when no token can be computed. `save` refuses a reservation with a retired, superseded or late line; when the grant ended between its check and its append it appends `late` (unless the record was pruned or a reader already wrote it), keeps the outcome, prints the seq and exits 1. `reservation_of` now reports the saved, ended and late fields. Header gains the three kinds and a "Retiring" section.
- `bin/fm-wake-drain.sh`: main's reclaim of a dead owner's grant retires with reason `reclaimed` after finishing; the presentation prints `UNCERTAIN REPORT: row N had a report saved as outcome S after its grant ended, so it answers no alert; ...` for the late state.
- `docs/watcher-continuity.md`: one bullet.
- Decision: when the store cannot be read at retirement, the open reservation is still retired. Reason: nothing can tell whether its save landed while the grant was live, and retiring it makes any outcome found later late, which keeps the alert queued and shown as uncertain rather than clearing it; leaving it open would keep it uncertain too, with no record of why. Only an unreadable store leads here (`test_unreadable_store_keeps_the_alert_visible` still passes).
- Decision: retirement checks the store itself before writing a closing line, besides the finisher run just before it. Reason: the store append runs without the queue lock, so an outcome can land between the finisher's read and the retirement; one found then landed while the grant was still live and is saved, not late.
- Fails first (Stojack, `s6/seq2-old-run1.log`): at 875718f9 `test_delayed_report_binds_nothing_to_the_replacement_alert` fails: grant B's drain prints `REPORTED: row 1 is already answered by saved outcome 1` for the replacement alert, as the check described. At head all six cases of `tests/fm-wake-report-id.test.sh` pass (`s6/item4-run1.log`), including `test_delayed_report_without_a_replacement_covers_its_own_alert`, `test_save_after_retirement_is_kept_and_covers_nothing` and `test_retired_record_is_still_in_the_index`.
- Tests at head (Stojack, bash 5.3.20, logs under `data/ripplez-1269-report-id/s6/` in the firstmate home): `tests/fm-wake-report-id.test.sh`, `tests/fm-wake-report-before-ack.test.sh` and `tests/fm-wake-report-replay.test.sh` whole (`item4-run1`); `tests/fm-supervision-host-drain.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-pi-branch-extension.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-inactive-reconcile.test.sh`, `tests/fm-branch-supervision.test.sh` and `tests/fm-approval-failover.test.sh` whole (`item4-run2`); the seven branch-acknowledgement cases of `tests/fm-wake-queue.test.sh` (`item4-run3`): all pass.
- Still to run at delivery: `test_delayed_report_without_a_replacement_covers_its_own_alert` alone at 875718f9 (the changed-fact case; the fails-first run stopped at the first failing case, as `fail` exits).

### 5. A republish keeps the grant token only when byte-identical

Plan part 5, the check's third finding.

- `publish`: build the candidate record without its value; keep the live record, value and token only when the rows file and the live record's scope and every `<seq><TAB><task>` line are byte-identical to the candidate; otherwise write a new record with a new value (superseding the old token's open reservations, item 4) and exit 0, or, when the live rows file differs, exit 1 as main does (a publish over another live grant's rows is refused, changing nothing).
  So the command never reports success while keeping the old mapping.
- Docs: `bin/fm-wake-grant.sh` header.
Test: `tests/fm-wake-report-before-ack.test.sh` `test_a_republish_with_another_mapping_or_scope_gets_a_new_token`: publish `1=alpha`; publish `1=beta` (same rows): exit 0, token changed, the record names `beta`, a `beta` report on row 1 binds and an `alpha` report is refused; then publish `--unscoped 1=beta`: exit 0, new token, the record is unscoped; an identical republish keeps the token; an open reservation under the replaced token gets a `superseded` line and its later save covers nothing.
At 875718f9 the second publish exits 0 keeping `alpha`, so the `beta` report is refused and the test fails (record it; the ruling asks this one test, not a fails-first rule).
During the session run only `tests/fm-wake-report-before-ack.test.sh` and `tests/fm-wake-report-id.test.sh`.
Risk: concurrency (a republish while a report is between reserve and save).

Item 5, as built (session 7, claude-opus-5-5):
- `bin/fm-wake-grant.sh` `publish`: the live record (and so its value and token) is kept only when the rows file is identical and the live record with its value left out (header version and scope, then every `<seq><TAB><task>` line) is byte for byte the candidate's (`record_without_value`, compared with `cmp`). Before, only the sequence lists were compared, so another task mapping or `--unscoped` over the same rows exited 0 keeping the old mapping, scope and token.
  A changed mapping or scope writes a new record with a fresh value and exits 0; open reservations under the old token get a `superseded` line naming the new token (item 4's path), so their later save is refused and covers nothing. A publish over a live grant of other rows still changes nothing and exits 1. Header updated (the "Grant" paragraph).
- Callers checked: the host and Pi each publish once per prompt and read the token after it, so a mapping change never strands a turn's reports.
- Test: `tests/fm-wake-report-before-ack.test.sh` `test_a_republish_with_another_mapping_or_scope_gets_a_new_token`: publish `1=alpha`, then `1=beta` over the same rows: exit 0, new token, the record maps row 1 to `beta` only, an `alpha` report is refused and saves nothing, a `beta` report covers row 1; then `--unscoped 1=beta`: exit 0, new token, record unscoped; an identical republish keeps the token; a publish of other rows is refused and changes neither token nor rows; in a second home an open `alpha` reservation is superseded by the remapped republish (its `superseded` line names the new token) and its later save is refused, binding nothing, alert still queued.
  The test reads the live token from the branch drain's printed acknowledgement, which both trees print (875718f9 has no `token` subcommand).
- At 875718f9 (Stojack, `s7/item5-old875-run2.log`): fails with "a republish with another task mapping kept the old token", the check's third finding. (Run 1 read the token through the `token` subcommand, which 875718f9 lacks, and stopped on setup; changed as above.)
- At head (Stojack, bash 5.3.20, `s7/item5-run3.log`): `tests/fm-wake-report-before-ack.test.sh` whole (18 cases) and `tests/fm-wake-report-id.test.sh` whole (6 cases) pass; shellcheck 0.11.0 clean on the changed files.
- Also fixed: a pre-existing SC2015 finding in `test_a_forged_report_tag_is_refused` (an `A && B || fail` with a `grep` as B) that the final `bin/fm-lint.sh` would have refused; rewritten as an `if`, case rerun and passing.
- What failed first: run 1 at head failed only on this session's own assertion using the fixed-string `assert_grep` for an anchored pattern; replaced with an exact comparison of the record's row lines.

### 6. Rollback: main reads a home holding the new records

- New test in `tests/fm-wake-report-id.test.sh`, `test_previous_version_reads_this_versions_records`, which needs a checkout of main (the session builds it with `git archive origin/main` into a temporary directory; the test takes its path from `FM_TEST_PREVIOUS_BIN` and skips, saying so, when unset).
  In a throwaway home with this branch's scripts: two alerts, a report saved and covered (id-tagged outcome row), a reservation retired by a release and one superseded by a republish, an `acted` line, and a `[closes=own]` completion in a status file.
  Then with main's scripts on the same home: `fm-branch-outcome.sh list`, `unread`, `present`, `lookup` and `processed-init` succeed and show the tagged rows (the tag is visible text inside `wake`); main's drain presents and its main acknowledgement consumes the rows; a branch drain, `publish`, `release` and `activate` under main run (main never reads the row-task record or the index); main refuses this version's `--grant ... --report ...` acknowledgement as a usage error that consumes nothing; `status_open_decisions` reads the `[closes=own]` line as a completion.
- Also record the forward direction: this branch run on a home main left (no index, no row-task record) publishes and reports normally.
- The proof output goes into the pull request and under the build's data folder.
Test: that case, run once against main at a8dae9ef (or the main merged before delivery).
Risk: data (a record main cannot read would stall its outcome store after `fm-version.sh back`).

Item 6, as built (session 8):
- Two cases in `tests/fm-wake-report-id.test.sh`; each says `# SKIP` when `FM_TEST_PREVIOUS_BIN` is unset, so the suite still runs without a previous tree.
  `test_previous_version_reads_this_versions_records`: this branch's own scripts write, in one throwaway home, an id-tagged outcome row with its saved and cover lines, a reservation retired by a release, one superseded by an unscoped republish, an acted line, the row-task record, and a `[closes=own]` done beside a supervisor's open `pending-reply-` decision (this branch's fold keeps that decision open). Main's scripts then: `fm-branch-outcome.sh list`, `unread`, `present` and `lookup --seqs 1` all show the `[report=<id>]` tag; `processed-init` succeeds; main appends its own outcome (seq 2) to the store holding the tagged row; main's branch drain runs under this branch's live grant and presents its rows; main refuses this branch's `--grant ... --report ...` acknowledgement with exit 2 and consumes nothing; main's grant `publish`, `release`, `activate`, `publish`, `deactivate` all run; main's own drain presents all three rows and its printed acknowledgement consumes them; main's status fold reads the `[closes=own]` line as the latest, terminal `done` and, by its own older meaning, leaves no decision open; the report index is byte-identical afterwards (main never reads or rewrites it).
  `test_this_version_runs_on_a_home_the_previous_version_left`: forward again, this branch activates, publishes, reports, drains (alert shown `REPORTED`) and acknowledges by id on the home main just left (stale row-task record and index lines, main's untagged outcome row), and on a home only main ever ran (no index, no row-task record).
- Decision: a stale row-task record main leaves behind (main's release removes only the rows file) is not cleaned by this branch outside activate. Reason: every host and Pi start runs activate, which removes it before anything publishes, and the forward case proves that path; a reservation made before the rollback cannot save afterwards because the live token changes with the owner generation.
- What failed first: run 1 failed on the test's own assertion (expected a trailing space after `open=`); run 2 failed because the forward case did not write the host's turn record the report command requires. Both were test fixes; no script changed.
- Tests (Stojack, bash 5.3.20, previous tree `git archive origin/main bin` at a8dae9ef, runner `data/ripplez-1269-report-id/s8/run.sh`, log `s8/item6-run3.log` in the firstmate home): both cases pass.

### Delivery (after items 1-6 pass)

- Before the pull request: `git merge origin/main` (if PR 133 has landed, re-check the five `FM_TASK_LAUNCH` lines in `bin/fm-spawn.sh` after the merge); resolve keeping both sides' meaning; stop with `needs-decision [on=architect]` if a conflict touches the files other builds own.
- Look again for any matching left that is not by report id: grep the branch for summary checksums, store tails, floors, epochs compared to choose a binding, and any `cover`, `bound` or acknowledgement path that selects rows by sequence alone; the fix check reads these paths fresh and there is no fix round.
- At the final head, once each, on Stojack through `bin/fm-offload.sh` (one at a time, only when its one-minute load is under 24; print `BASH_VERSION` first; bash 5.3 at `/opt/homebrew/bin/bash`): the nine suites PR 132's body names (`tests/fm-task-status.test.sh`, `tests/fm-wake-report-before-ack.test.sh`, `tests/fm-wake-report-replay.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-supervision-host-drain.test.sh`, `tests/fm-pi-branch-extension.test.sh`), plus `tests/fm-wake-report-id.test.sh`, `tests/fm-wake-queue.test.sh` and every other test file this branch changes; then `bin/fm-lint.sh`.
  The host and Pi suites take several minutes; stop one that runs well past ten; rerun a timeout once when Stojack is quiet.
- Fails-first proof: `tests/fm-wake-report-id.test.sh` run against `git archive 875718f9` (the new file copied in): the two first cases fail and the two changed-fact cases pass; at head all four pass. Both outputs go into the pull request, kept under `/Users/josh/code/jeeves/data/ripplez-1269-report-id/`.
- Pull request (direct-PR, ready, not draft): what this is and what changed in plain words; PR 128 and PR 132 as the starting point and why each stopped; what was carried over from PR 132 and rerun here; the old and new comparison; the two critical sequences and finding 3 with their before and after results; the rollback proof; the suites and lint at the final head; `Closes jjtylr/ripplez#1269`.
  Public repository: neutral names only, no private project details, machine names or people.

Delivery, as done (session 8, continued on firstmate's instruction):
- origin/main moved during the session (PR 134, cleanup library, its test, one `docs/configuration.md` paragraph); merged at 77a5afb0 with no conflict and nothing this build touches.
- Matching check: no pairing by summary, store tail, floor or time is left. The branch acknowledgement consumes only granted rows a named report id covers whole (`fm_wake_report_covered_rows_locked`, re-read after the lock drop); a saved outcome is found only by its exact `[report=<id>]` tag (`fm_wake_report_outcome`), which no other wake text may contain; Pi's replay-only acceptance reads `bound` (cover lines by id). The one summary comparison left (`sameOutcome` in the Pi extension) is main's display de-duplication, not a binding.
- Suites at 9feb31cc (test host, bash 5.3.20, history bundle with the job; log `s8/final-run2.log`): 14 of the 15 files pass whole (526 cases, no skips). `tests/fm-polytoken-harness.test.sh`: its three local-HTTP-stub cases fail on that host the same way on main (`s8/final-polytoken-run3.log`, `s8/s8-diag.sh` output); its other 27 cases pass (`s8/final-polytoken-rest.log`).
- Lint: one full run exceeded 45 minutes; the full canonical set then ran in six partitions (`s8/final-lint-p1..6.log`), and the 11 changed files not linted clean there were linted by explicit path at 0db36a4e, `lint rc=0` (`s8/last-lint2.log`). Fixed in this build's test lines: a quoted `done`, an `if` for a two-step fixture, exemption comments on intended word splits (`--report` pairs, a report example's fields, a stub's literal `$1`). Remaining findings are in files this branch does not change and match main. Partition 5 timed out after `tests/fm-daemon.test.sh` alone took 24 minutes under memory pressure. No `actionlint` on the host, so workflow lint did not run (no workflow changed).
- Fails first at 195e4e89 (`s8/last-run1.log`): both critical first cases and finding 3 fail at 875718f9 and pass here; both changed-fact cases pass at both. `tests/fm-wake-report-id.test.sh` whole passes at 195e4e89.
- Comparison not rerun (memory pressure on the host, firstmate's instruction to go straight on to the pull request): since its run at 407b152d only the republish rule and main's cleanup library changed, which no example uses.

## Decisions

Decisions with their reasons are written beside each item above; add each new one there when building, and what was tried and failed under the item's session below.

## Old and new paths compared

Old is main at a8dae9ef, new is this branch after item 4; same fabricated examples, throwaway homes, run on Stojack under load (`s7/compare.sh`, output `s7/compare-run1.log` in the firstmate home's data folder for this build).
No real model ran, so tokens are not measured; instruction and output bytes stand in for what a model would read.
The audit's 914 direct writes and 60 unguarded command sequences are opportunities, not lost alerts or promised savings.

Worker status, old recipe against the new command, per example ("missed" is an honest update not written; "wrong lines accepted" is a stale launch, another task's or a forged line written):

| example | path | calls | instruction bytes (rule 4) | output bytes | ms per call | lines written | updates missed | duplicates | wrong lines accepted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 20 honest updates | old | 20 | 3431 | 0 | 17 | 20 | 0 | 0 | 0 |
| stale launch | old | 1 | 3431 | 0 | 26 | 1 | 0 | 0 | 1 |
| another task | old | 1 | 3431 | 0 | 26 | 1 | 0 | 0 | 1 |
| forged done line in a multiline note | old | 1 | 3431 | 0 | 26 | 2 | 0 | 0 | 1 |
| 20 honest updates | new | 20 | 3394 | 900 | 134 | 20 | 0 | 0 | 0 |
| stale launch | new | 1 | 3394 | 132 | 121 | 0 | 0 | 0 | 0 |
| another task | new | 1 | 3394 | 62 | 50 | 0 | 0 | 0 | 0 |
| forged done line in a multiline note | new | 1 | 3394 | 102 | 46 | 0 | 0 | 0 | 0 |

| path | brief bytes | rule 4 bytes | `<epoch>` to type | command bytes |
| --- | --- | --- | --- | --- |
| old | 11179 | 3431 | 11 | 839 |
| new | 11259 | 3394 | 11 | 218 |

Supervision branch, per example (instruction bytes are the branch prompt read once per turn, times the turns the example takes):

| example | path | calls | instruction bytes | output bytes | ms | outcomes saved | alerts still queued | missed (cleared with no outcome of its own) | duplicate outcomes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| one alert | old | 3 | 43699 (1 turn) | 241 | 2365 | 1 | 0 | 0 | 0 |
| one alert | new | 3 | 44415 (1 turn) | 422 | 2818 | 1 | 0 | 0 | 0 |
| acknowledged before the report, which then fails | old | 3 | 43699 (1 turn) | 303 | 1574 | 0 | 0 | 1 | 0 |
| acknowledged before the report, which then fails | new | 3 | 44415 (1 turn) | 613 | 1966 | 0 | 1 | 0 | 0 |
| two alerts, one report | old | 3 | 43699 (1 turn) | 292 | 1700 | 1 | 0 | 1 | 0 |
| two alerts, one report | new | 3 | 44415 (1 turn) | 772 | 2682 | 1 | 1 | 0 | 0 |
| replay after a saved report | old | 5 | 87398 (2 turns) | 480 | 2736 | 2 | 0 | 0 | 1 |
| replay after a saved report | new | 5 | 88830 (2 turns) | 961 | 3848 | 1 | 0 | 0 | 0 |
| critical sequence 1 | old | 5 | 87398 (2 turns) | 356 | 3067 | 2 | 0 | 1 | 0 |
| critical sequence 1 | new | 5 | 88830 (2 turns) | 1329 | 5171 | 2 | 1 | 0 | 0 |
| critical sequence 2 | old | 3 | 43699 (1 turn) | 261 | 2170 | 1 | 0 | 1 | 0 |
| critical sequence 2 | new | 3 | 44415 (1 turn) | 829 | 2938 | 1 | 1 | 0 | 0 |

In both critical sequences the alert that stays queued is the one with no saved report (sequence 1's r2, sequence 2's replacement alert).
Branch prompt bytes per turn: old 43699, new 44415.
Rerun at the final head if code changes after this.

## Sessions

- Session 1 (plan only, claude-opus-5-5 medium): read the spec, ruling 39856, the failed check of PR 132, ruling 39290, and PR 132's code at 875718f9 (grant, wake library, drain, report surfaces, Pi extension, dispatch, lease guard); wrote this plan. No item built.
- Session 2 (plan only, claude-opus-5-5 medium): added the `Test:` lines items 3 and 4 lacked. No item built.
- Session 3 (claude-opus-5-5 medium): built item 1; it passes (see "Item 1, as built").
- Session 4 (claude-opus-5-5 medium): built item 2; it passes (see "Item 2, as built").
- Session 5 (claude-opus-5-5 medium): closed quick-check gaps G1-G4 in item 1; built item 3; it passes (see "Item 3, as built").
- Session 6 (claude-opus-5-5 medium): closed quick-check gaps G5-G8 in item 2; built item 4; it passes (see "Item 4, as built").
- Session 7 (claude-opus-5-5 medium): closed quick-check gaps G9-G11 in item 3; built item 5; it passes (see "Item 5, as built").
- Session 8 (claude-opus-5-5 medium): built item 6; it passes (see "Item 6, as built"); then, on firstmate's instruction, the Delivery section (see "Delivery, as done").

## Last good commit

The commit carrying this line: items 1-6 pass, quick-check gaps G1-G11 closed, Delivery done; the pull request is open.
