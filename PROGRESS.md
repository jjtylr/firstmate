# Save each report before clearing its alert: built against every seam at once

Spec: jjtylr/ripplez#1269, read 2026-12-23T18:23:48Z (body unchanged since its sign-off), as re-planned by its architect on 23 December at 12:20 PM Central after the fix check of https://github.com/jjtylr/firstmate/pull/138 failed at b8ba208c.
That plan keeps the report-id design (the architect's plan of 23 December, 5:16 AM Central) and adds a failure table, by seam, that this build is built against as a whole.
Branch: `fm/ripplez-1269-every-seam`, cut fresh from `origin/main` at 19f1581a.
Delivered as one new direct pull request in jjtylr/firstmate whose body says `Closes jjtylr/ripplez#1269`, links https://github.com/jjtylr/firstmate/pull/128, https://github.com/jjtylr/firstmate/pull/132 and https://github.com/jjtylr/firstmate/pull/138, lists the four failed checks as found, holds the failure table with each row's test, compares the old and new paths, states the rollback proof, and says what was carried over and rerun here.
PR 128, PR 132, PR 138 and their branches stay open and untouched; nothing is pushed there.
Files other builds own stay untouched: the session runner (`bin/fm-session-runner-lib.sh`), the fix check and `bin/fm-pr-merge.sh` (ripplez #1249), `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh` (ripplez #1248), `bin/fm-capacity.sh` and `bin/fm-spawn.sh` (ripplez #1289), except the five one-line `FM_TASK_LAUNCH` exports in `bin/fm-spawn.sh` that item 1 needs (as PR 138 carried them); review-request tracking (ripplez #1329).

## Done when

Nothing that passed on PR 128, PR 132 or PR 138 counts here until it passes on this branch.
Items 1-3 are the spec's own; 4-11 are the rows of the failure table, in its order (seam 1 is item 4, seam 8 is item 11); 12 is the part of the plan no spec item covers (the two critical sequences carried from PR 138).

- [x] 1. Short status command for new ship and scout launch briefs (spec item 1)
- [ ] 2. Verdict saved against the granted alerts before they are acknowledged, on the shell and Pi paths (spec item 2)
- [ ] 3. Interrupt and replay finish once; old and new paths compared (spec item 3)
- [ ] 4. Entering a report: the launch carries its own grant, read once; a delayed report past a turn change reserves nothing (seam 1, finding 4)
- [ ] 5. Reserve: no id for a missing, ended or superseded grant, a changed row or task, a failed index write or a duplicate id (seam 2)
- [ ] 6. Save: refused for an unknown or not-live reservation; a failed store write saves nothing; a lost saved mark is found by id; a late save binds nothing (seam 3)
- [ ] 7. One shared cover check for every reader, comparing the row's task now; a row that changed task is not covered (seam 4, finding 5)
- [ ] 8. Acknowledge confirms the outcome is in the store; an index ahead of the store consumes nothing (seam 5, finding 7)
- [ ] 9. One keep check for every other path that removes a queued row; cleanup keeps a released alert whose report is uncertain (seam 6, finding 8)
- [ ] 10. No prune: reservation records are append-only (seam 7, finding 6)
- [ ] 11. Republish and rollback as PR 138 built them, rerun here; this version's records stay readable by the version before it (seam 8)
- [ ] 12. The two critical sequences carried from PR 138 still fail at 875718f9 and pass here, with their changed-fact cases (plan, Tests)

Tangles: items 2, 5, 6, 7 and 8 share one index, one grant record and one shared check.
PR 138's core is brought over piece by piece in the seam that owns it, each piece already in its final shape (see "The rule, in code"): the grant record, index and `reserve` in item 5, `save` and grant ending in item 6, the shared check and the acknowledgement in items 7 and 8, and the report surfaces, main's limits and the carried tests in item 2. A later item may adjust an earlier item's code, rerunning that item's tests.
Item 1 is independent; item 3 needs items 2 and 6-8; items 11 and 12 run last because they read the final record formats.
The architect's answer of 23 December, 12:37 PM Central settled the rule's wording (below) and main's acknowledgement as the one exemption, with limits, and ruled no smaller slice.
Items 1 and 11, the comparison script (item 3) and the status command are carried from PR 138 and rerun here, not rebuilt.

Sessions, at most 11 in all (firstmate's limit is the plan's count); the build stops and goes back to the architect if it reaches the limit before the fix check passes:
- S1. Plan (done); updated in S2 for the architect's answer.
- S2. Item 1 (carried, rerun).
- S3. Items 5 and 10 together: the grant record with row checksums, the token, the report index and its one writer, `reserve`, and no prune.
- S4. Item 4: the report command's entry on the shell and Pi paths.
- S5. Item 6: `save` under the grant lock, the outcome tag, and the finisher that runs before a grant ends.
- S6. Items 7 and 8 together: the shared check for every reader and the acknowledgement that confirms the store and records both tokens.
- S7. Item 2: the report surfaces, main's acknowledgement limits, and the carried before-acknowledgement tests.
- S8. Item 9: the keep check for every other remover.
- S9. Item 3: replay, the architect's three new replay tests on both paths, and the carried comparison rerun.
- S10. Items 11 and 12: republish, rollback and the two critical sequences, carried and rerun.
- S11. The Definition of done: merge main, sweep the table, the whole named test files and lint at the final head, the pull request.

## Why the earlier builds stopped

- PR 128 matched a saved outcome to an interrupted report by task, summary checksum and the outcome store's tail; its checks found same-summary reports replay could confuse and a grant token two publications could share.
- PR 132 hardened that matching and gave every grant a fresh random value; its check failed on two critical sequences (a late save bound to another report's alert; a delayed report clearing a replacement alert that reused its sequence) and a republish that kept the old mapping.
- PR 138 gave every report its own id from reserve through save to cover; its check passed both critical sequences and found no matching by summary, floor or time, but failed on four seams:
  - Finding 4 (critical): the shell report command checks the turn in one read of the host's turn file, then reads that file again for the grant, so a report delayed across a host turnover pairs its stale turn with the next turn's grant.
  - Finding 5 (critical): the readers that decide which rows a report answers compare the row's bytes, token and id but not the row's task now, so a row whose task mapping changed with its bytes unchanged inherits the old task's coverage.
  - Finding 6 (not critical): grant ending prunes the report index, which the plan rules append-only.
  - Finding 7 (critical in a mismatched home): the branch acknowledgement trusts the index's saved and cover lines without confirming the outcome is still in the store.
  - Finding 8 (critical under the queue rule): task cleanup removes a released alert whose report is uncertain.
- The architect's diagnosis: each round fixed the instance found and not the rule at every seam. This build implements the rule once and routes every seam through it.

## Words

- A *row* is one queued alert line in `state/.wake-queue` (epoch, sequence, kind, key, payload); its *row checksum* is `cksum` of the whole line (`<crc>-<length>`).
- The *grant* is the supervision branch's claim on rows: `state/.branch-eligible-rows` (sequences, the format every version reads), the owner record `state/.branch-eligible-owner`, and the *row-task record* `state/.branch-eligible-row-tasks` this build writes beside them.
- The *grant token* identifies one publication: `<owner generation>.<grant value>.<cksum of the row-task record>`, the grant value being 32 hex characters from `/dev/urandom`, fresh per record.
- A *report id* is 32 lowercase hex characters from `/dev/urandom`, minted by reserve, never reused.
- The *report index* is the append-only file `state/.wake-report-index` (`bin/fm-wake-grant.sh`'s header owns its format).
- The *outcome store* is `state/branch-outcomes.jsonl` (`bin/fm-branch-outcome.sh`); a report's outcome carries the tag `[report=<id>]` at the end of its `wake` text, never a new JSON key (main's validator accepts only three exact key sets).
- The *launch* of a report is what it was started under: on the shell path the host turn id (`FM_BRANCH_REPORT_TURN`), on Pi `pi:<accepted generation>`; its *actor* is `branch`.
- The *task now* of a row is the task the live grant's row-task record maps it to (`-` for a row that names none). A row with no live grant has no task now.
- *Confirmed in the store*: the outcome store holds a terminated row whose `wake` ends in that exact tag, at the outcome sequence the index's `saved` line names, for the reservation's task.

## The rule, in code

The rule the fix check judges against (the architect's answer of 23 December, 12:37 PM Central, replacing the rule paragraph of the 12:20 PM plan): a queued alert row leaves the queue only when all of these hold at the moment it is consumed:
(a) an outcome carrying report id R is present in the outcome store itself;
(b) R was saved while its reservation was live under the exact grant token, task, actor and launch it was reserved with; the append-only index shows this: R's `saved` mark stands before any `retired` or `superseded` line for R;
(c) R's reservation recorded this exact row and its whole content, and the reservation's task equals the row's task now;
(d) the acknowledgement comes from a grant that is live now and holds this exact row now, and it names that live grant's token and R; the later token is fine.
In every other case the row stays queued; where a report for it is in doubt, it shows as `UNCERTAIN REPORT`. Each operation fails closed when it blocks or times out, raises or cannot parse, finds its input missing, or finds it stale.
The binding moment is the save: a reservation retired or superseded after a save that landed while it was live may still clear its own rows, once, under a later live grant (replay, spec item 3); a save that lands after a retire or supersede is late, binds nothing and clears nothing.

How each part is read in code:
- (a) is `fm_wake_report_outcome <store> <id>` (the one store reader, by exact tag), checked against the `saved` line's outcome sequence and the reservation's task, at the moment of the check, never from the index alone.
- (b) is read from the index's order: the first `saved` line for R comes before any `retired`, `superseded` or `late` line for R. Save (item 6) does the live check, the store write and the `saved` mark under the one grant lock, so a `saved` mark can only be written while the grant is live.
- (c) the reserve line records each row as `<seq>:<row checksum>:<task now at reserve>`; the shared check compares all three with the queue and the live row-task record at the moment of the check. A republish with another task mapping changes the row's task now, so a saved report under the old mapping no longer covers it.
- (d) the branch acknowledgement names `--grant <token>` equal to the live token at both lock phases, the row must be in that live grant's rows file and row-task record now, and `--report <R>`. On consumption the acknowledgement appends `consumed <id> <live token> <reservation token> <seq>:<checksum> <epoch>` to the index for each row, so the trail shows a replay.

One function implements (a)-(c) for every reader: `fm_wake_report_answered_locked` in `bin/fm-wake-lib.sh`.
Inputs: the index, the store, the live row-task record (or none), an optional list of report ids, an optional row filter (granted rows file, cutoff).
Output: one line `<seq><TAB><row checksum><TAB><outcome seq><TAB><report id>` per queued row that a report answers under all three parts (the first saved such report in index order, so the answer is deterministic).
It returns non-zero, printing nothing, when the index, the store or the queue cannot be read or parsed (fail closed: the caller consumes nothing and binds nothing).
Cover lines stay as a record of which report answered a row first (reserve's replay test and the drain's presentation read them through this function), but a cover line never answers a row by itself: the function re-checks (a)-(c) every time, so a stale cover line cannot clear a row whose task, content or store row changed.

One function implements the keep check for every other remover: `fm_wake_report_keep_rows_locked` in `bin/fm-wake-lib.sh`.
It prints every queued row (whole line) that must not be removed: a row named (by sequence and whole-row checksum) by a reservation or an `acted` line, unless a reservation naming it is saved and confirmed in the store.
Non-zero, printing nothing, when the index, store or queue cannot be read; the caller then removes nothing.
Decision: a row with several reservations is removable once one of them is saved and confirmed. Reason: the harm the rule prevents is a row leaving with no saved report of its own; one confirmed report answers it, and a row the branch acknowledged by that report would leave anyway.
Decision: an `acted` line with no confirmed saved report also keeps the row. Reason: the rule keeps any row whose report is in doubt, and an action recorded with no report is the doubt PR 138 already shows as `UNCERTAIN REPORT`.

### Every reader that decides which rows a report answers

Each one goes through `fm_wake_report_answered_locked`; none keeps its own matching.
- R1. The branch acknowledgement's consumed set, at both lock phases (`fm_wake_report_covered_rows_locked` on PR 138; `bin/fm-wake-drain.sh`).
- R2. The ids the drain adds as `--report` to a replayed wake's printed acknowledgement (`fm_wake_report_covering_ids_locked` on PR 138).
- R3. The drain's `REPORTED` and `UNCERTAIN REPORT` lines, both actors (`fm_wake_report_row_states_locked` on PR 138): `REPORTED` only from this function; with no live grant (main's view) nothing is `REPORTED`, and a row with a saved report prints `UNCERTAIN REPORT ... saved as outcome S (report R) for task T, not confirmed for this alert as it is now`.
- R4. The finisher's cover step (`fm_wake_report_finish_locked`): appends a `cover` line only for a row this function answers under the live grant; with no live grant it records `saved` or `late` and covers nothing.
- R5. `fm-wake-grant.sh cover` (prints the rows this report answers).
- R6. `fm-wake-grant.sh bound GENERATION`, and through it the host's `record_replayed_receipts` and Pi's replay-only acceptance.
- R7. `fm-wake-grant.sh reserve`'s replay test (a chosen row already answered under this token: rows `-`; under another token: refuse as a replay).
- R8. The keep check (item 9) reads "saved and confirmed" through the same store reader and `saved` parsing, not its own.
Each session that touches one of these re-greps `bin/` and `.pi/` for `wake-report-index`, `REPORT_INDEX`, `cover`, `bound` and `[report=` and adds any reader found to this list and to the shared function.

### Every path that removes a queued row or an index record

- D1. The branch acknowledgement (`bin/fm-wake-drain.sh`, `--grant ... --report ...`): consumes only the rows R1 answers, at both lock phases (items 2 and 8).
- D2. Main's acknowledgement (`bin/fm-wake-drain.sh` without `--grant`): the one exemption from the report rule, as the architect answered (spec item 2: main's own drain, escalation and silent routine outcomes keep their meaning), with these limits, built and tested in item 2:
  - It applies only when the actor is main (the drain's existing actor check) and the acknowledgement names no grant; an actor missing, unparseable or not main consumes nothing.
  - It consumes only rows main's drain presented to main (the existing presented-row claim, `.main-eligible-rows`/`.main-presented-rows`); a row in doubt was presented as `UNCERTAIN REPORT`, so main clears it knowingly.
  - It never takes a row a live branch grant holds: `claim_main_rows_locked` already excludes the live grant's rows; item 2 cites it in the drain's header and proves it with a test, and if any path is found where it does not, main's acknowledgement goes through the keep check too.
  - An acknowledgement that names a grant follows the report rule even from main (it needs `--report` and the shared check), never main's exemption.
  Named in the pull request as the one exemption.
- D3. Task cleanup (`fm_wake_queue_prune_task` in `bin/fm-wake-lib.sh`, called from `bin/fm-teardown.sh` for the task and for a secondmate's child task): keep check (item 9).
- D4. Main's repair of unusable rows (`retire_unconsumable_rows_locked` in `bin/fm-wake-drain.sh`): keep check (a row with no sequence cannot be named by a reservation, so it passes; routed anyway so no remover is outside it).
- D5. Mail's rollback of the row it just appended (`mail_rollback_wake_locked` in `bin/fm-mail.sh`, within one hold of the queue lock): keep check, same reason; if the keep check blocks or keeps the row, the rollback fails as it already does on a failed write.
- D6. Grant ending and replacement: release, activate, deactivate, a republish that writes a new record (`bin/fm-wake-grant.sh`), and main's reclaim of a dead owner's grant (`reclaim_stale_branch_grant_locked`). They remove grant files, never a queued row and never an index line; each finishes its reports and appends `retired`/`superseded` only (items 9, 10).
- D7. Index rewriting: PR 138's `fm_wake_report_prune_locked` and its five callers. Not carried (item 10); nothing on this branch rewrites, truncates or deletes the index.
- Not removers, checked: the drain's `: > "$FM_WAKE_QUEUE"` runs only when the queue is already empty; `fm_wake_restore_queue` puts drained rows back.
Each session that touches a remover re-greps `bin/` and `.pi/` for writes to `.wake-queue` (`_fm_atomic_replace`, `mv`, `>`, `rm`) and to `.wake-report-index`, and adds any path found here.

## How to run tests

- Never run tests or lint on this Mac (it serves production). Run them on the test host through `bin/fm-offload.sh --kind tests` (by path from this worktree; see `--help`), one job at a time, only when its one-minute load is under 24. Have each job print `BASH_VERSION` first (bash 5.3 at `/opt/homebrew/bin/bash`).
- A timeout under load, or a refusal for memory, is neither a fault nor a pass: rerun just that test when the host is quiet.
- During the build run only the cases an item changes; the whole named files and `bin/fm-lint.sh` (split into parts) run once, at the final head, in the Definition of done.
- The offload copy has no git history: spawn and brief tests need a `git bundle` of HEAD and origin/main sent with the job and committed on top of the copied tree, and `TMPDIR` under `/tmp` (PR 138 found this).
- A test that must fail at an earlier head (findings 4, 5, 7, 8 at b8ba208c; the two critical sequences at 875718f9) is written so that it drives only interfaces both trees have, and is run by unpacking `git archive <sha>` of the whole tree into a temporary folder, copying in only the new test file, and running it there; it uses only helpers present in that tree's `tests/` (or defines its own). The log of both runs goes in the build's notes folder outside the worktree, and both results go into the pull request.
- Logs and scratch stay outside the worktree, in the build's notes folder in the firstmate home.
- The test host is reserved for another job's one deciding run from 07:15 to 08:30 UTC on 24 December 2026 (it needs the host's load under 2): start no test, push or other job there that would still be running at 07:45 UTC, and none between 07:15 and 08:30 UTC. Stop nothing already running; editing and work elsewhere go on. The window ends by itself at 08:30 UTC, with no all-clear to wait for.

## Plan

### 1. Short status command for new ship and scout launch briefs

Carry PR 138's item 1 as built (it came from PR 132 and passed there), then rerun every test here.
- Files: `bin/fm-task-status.sh` (new), `bin/fm-brief.sh` (rule 4 renders the command; a one-line plain append for a home stepped back; ship and scout briefs record a cleared wait as `working`), `bin/fm-classify-lib.sh` (`[closes=own]`, `clear-own`, fold version 10), `bin/fm-fleet-ledger.sh` header, `bin/backends/t3code.sh` comment, `docs/configuration.md` (`FM_TASK_LAUNCH`), `docs/fleet-ledger.md`, `docs/scripts.md`, `docs/t3code-backend.md`, and in `bin/fm-spawn.sh` exactly the five one-line `FM_TASK_LAUNCH` exports (pane export, launch-env allowlist, Bridge env, T3 env, polytoken keep-list).
- Take them with `git diff 19f1581a b8ba208c -- <path>` per file and apply only item 1's hunks (read each hunk; none of the grant, index or replay code comes with them). Main moved since PR 138's base, so resolve each hunk against main by hand where it does not apply.
- Approach as built: `fm-task-status.sh <state>/<task>.status <config-dir> <verb> [--key] [--on] [--wait job] [--until] [--] <note>`; stamps the time; under the task record's lock checks `FM_TASK_ID` equals the status file's task and `FM_TASK_LAUNCH` equals the record's `spawn_gen`; validates verb, wait tags, `--until` (must read back as written, so February 30 is refused) and decision key; refuses a multiline note or a forged head; writes `[closes=own]` on `done`/`failed` so a completion never closes a supervisor's decision; appends; then runs the ledger and doorbell. A doorbell failure after the write is recovered once by the watcher's ordinary status scan. A launch with no `FM_TASK_LAUNCH` is refused with the plain append line it can still use.
- Decisions carried, decided again here with PR 138's reasons (restate in "Item 1, as built" when building): command form with both paths; rule 4 maps every status line elsewhere in the brief in one sentence; `FM_TASK_LAUNCH` rides beside `FM_TASK_ID`; supervisor-reserved keys (`pending-reply-`, `remote-reply-continuity-`, `captain-hold-`) do not block completion and stay open through `[closes=own]`; secondmate charters keep the old recipe (the spec names only ship and scout briefs).
- Old briefs already running keep the old append recipe and it keeps working unchanged (`test_old_brief_recipe_still_works`).
Test: `tests/fm-task-status.test.sh` whole: `test_writes_one_stamped_line`, `test_refuses_another_task_or_stale_launch`, `test_refuses_injection_and_bad_tags`, `test_decision_rules`, `test_notification_failure_recovers_once`, `test_watcher_recovers_failed_notification_once`, `test_old_brief_recipe_still_works`, `test_reads_like_the_recipe_line`, `test_rendered_brief_command_works`, `test_new_brief_after_going_back`, `test_a_cleared_wait_records_working`, `test_checks_hold_through_the_append`; PR 138's cases in `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh` (`test_relaunch_gives_the_replacement_a_fresh_launch_token`, `test_launch_exports_task_launch_token`), and its `FM_TASK_LAUNCH` fixture lines in `tests/fm-backend-t3code.test.sh` and `tests/fm-polytoken-harness.test.sh`.
Rollback for this item: main's `status_open_decisions` on a status file holding a supervisor decision and a `done [closes=own]` line reads it as `done` (item 11 runs it).
Risk: concurrency (the command and a spawn or relaunch can write the task record at once; it holds the record's lock across its checks and append).

Item 1, as built (session 2, claude-opus-5-5; passes; commit 3cab9a3c):
- Carried from PR 138 at b8ba208c, not rebuilt: every file below is PR 138's version (main had not changed any of them since PR 138's last merge of main, 7c347c49), except `docs/configuration.md` (PR 138's one `FM_TASK_LAUNCH` line applied onto main's newer file) and `docs/scripts.md` (only the `fm-task-status.sh` row; PR 138's `fm-wake-grant.sh` row belongs to item 2).
  Files: `bin/fm-task-status.sh`, `bin/fm-brief.sh`, `bin/fm-classify-lib.sh`, `bin/fm-fleet-ledger.sh` (header), `bin/backends/t3code.sh` (comment), `bin/fm-spawn.sh` (exactly the five one-line `FM_TASK_LAUNCH` exports), `docs/fleet-ledger.md`, `docs/t3code-backend.md`, and the tests `tests/fm-task-status.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh`, and the `FM_TASK_LAUNCH` lines in `tests/fm-backend-t3code.test.sh` and `tests/fm-polytoken-harness.test.sh`.
  Every hunk was read: none carries grant, index or replay code. Left for item 2: PR 138's `tests/lib.sh` helpers, its `.agents/skills/operational-home-layout/SKILL.md` lines and its `docs/scripts.md` grant row.
- Decisions carried as PR 138 decided them, with its reasons (listed in the plan above); none changed.
- Tests on the test host (bash 5.3.20), logs `logs/item1-run1.log` and `logs/item1-run2.log` in the build's notes folder: `tests/fm-task-status.test.sh` whole (12 cases, includes `test_old_brief_recipe_still_works`: the old append recipe keeps working unchanged), `tests/fm-classify-decision-key.test.sh` whole, `tests/fm-brief.test.sh` whole, `tests/fm-spawn-compact-adviser-disable.test.sh` whole, `test_spawn_leases_slot_creates_thread_and_starts_launch_turn` and `test_polytoken_launch_carries_the_hybrid_contract`: all pass.
- What failed first, from the test runner, not the change: `tests/fm-backend-t3code.test.sh` and `tests/fm-polytoken-harness.test.sh` call their cases as bare lines instead of `fm_test_run`, so the first run's single-case selection ran each file whole. The T3 case passed in that whole run and failed only when rerun over its own leftover fixture; the polytoken file stopped at an earlier case whose local REST stub never reported its port on the test host (PR 138 saw the same on main there). The runner now drops bare case lines and runs only the named case; both pass alone.
- Runner for later sessions: a job script (kept in this session's scratch space, not in the repository) copied into the worktree root with a `git bundle` of HEAD and `origin/main` for the offload only, then removed: it rebuilds git history from the bundle, sets `TMPDIR` under `/tmp`, prints `BASH_VERSION`, and runs each `FILE` whole or `FILE:case1,case2` alone.
- The rollback proof for this item (main's `status_open_decisions` reading `[closes=own]` as `done`) runs with item 11.

### 2. Verdict saved against the granted alerts before they are acknowledged, on the shell and Pi paths

Carry PR 138's core (its items 2 and 4 as built at b8ba208c), rebuilt on the shared check and the keep check from the start.
- Grant record (`bin/fm-wake-grant.sh publish GENERATION [--unscoped] SEQUENCE[=TASK]...`): rows file unchanged; row-task record header `fm-branch-grant-tasks-v1<TAB><scoped 0|1><TAB><grant value>` and one line per row `<seq><TAB><task or -><TAB><row checksum at publish>`.
  Decision: the row checksum joins the row-task record. Reason: seam 2 refuses a row whose content differs from the grant's, which needs the grant's content; the token is a checksum of the record, so a different alert reusing a sequence now also gets a new token. No released version reads this record.
  `token GENERATION` prints the live token; a record without a valid value yields none; publish writes nothing and exits 1 when it cannot read a value.
- Report index lines (`fm-wake-report-v1<TAB><kind><TAB>...`, one `printf >>` per line under the queue lock, through one writer `fm_wake_report_index_append_locked`):
  `reserve <id> <token> <task> <actor> <launch> <epoch> <rows>` with rows `<seq>:<checksum>:<task now>` joined by `,` or `-`;
  `saved <id> <outcome seq>`; `cover <id> <outcome seq> <seq>:<checksum>`; `late <id> <outcome seq>`; `retired <id> <reason> <epoch>`; `superseded <id> <new token> <epoch>`; `acted <token> <task> <seq>:<checksum> <epoch> <action>`.
- `reserve --grant TOKEN --task TASK --actor ACTOR --launch LAUNCH [SEQUENCE...]`, `save ID --actor --launch -- <append args>`, `cover ID --actor --launch`, `bound GENERATION`, `acted TASK ACTION` as PR 138 built them, with the refusals of items 5 and 6, the readers of R5-R7 through `fm_wake_report_answered_locked`, and no prune anywhere.
- Outcome tag (`bin/fm-branch-outcome.sh`): `append --report ID` writes `<wake> [report=<id>]`; a `--wake` containing `[report=` is refused (exit 2); `bin/fm-branch-report.sh` rewrites `[report=` to `(report=` in a defaulted wake reason.
- Drain (`bin/fm-wake-drain.sh`): the branch acknowledgement is `--grant <token> [--report <id>]... --ack-through N --recovery-generation G`, `--report` accepted anywhere; no `--report`, or an id with no `reserve` line, consumes nothing (exit 1); the token must equal the live token at both lock phases; the consumed set is R1 at both phases, intersected whole; other granted rows at or below the cutoff stay queued and are named (exit 3). Main refuses `--report` as a usage error that consumes nothing. Inactive-outcome and secondmate stall receipts retire only for consumed rows.
- Report surfaces: `bin/fm-branch-report.sh` (`--rows`; reserve, save, cover; prints `recorded seq N [verdict] as report <id>; add --report <id> to the WAKE_ACK_REQUIRED command`) with item 4's single read; Pi `fm_branch_report` (optional `rows`; reserve, `save`, cover inside the existing ownership block, launch `pi:<accepted generation>`); `bin/fm-branch-prompt.sh` steps 4 and 5; `bin/fm-supervision-host.sh` publishes with the dispatch's `grant=` line; `.pi/extensions/lib/fm-branch-dispatch.ts` and `bin/fm-branch-dispatch.mjs` pass each row's task (`SEQUENCE=TASK`).
- Lease guard (`bin/fm-lease-lib.sh`): before a branch action runs `fm-wake-grant.sh acted`; an action that cannot be recorded is refused.
- Main's acknowledgement keeps the four limits listed under D2; the drain's header states them and cites `claim_main_rows_locked` for the live-grant exclusion.
- `fm_wake_queue_prune_task` uses the keep check (item 9) plus PR 138's "a row the live grant holds is kept".
- Docs: `bin/fm-wake-grant.sh` header owns the record, index and tag formats (rewritten: append-only, no prune); `bin/fm-wake-drain.sh`, `bin/fm-branch-outcome.sh`, `bin/fm-branch-report.sh`, `bin/fm-lease-lib.sh` headers; `docs/watcher-continuity.md` "Per-actor acknowledgement" (one paragraph pointing at the grant script's header); `docs/pi-supervision-branch.md`, `docs/supervision-host.md`, `docs/scripts.md`; `.agents/skills/operational-home-layout/SKILL.md` names the two new state files; `docs/configuration.md` only where it names these files.
- Tests carried and rebuilt on this interface: `tests/fm-wake-report-before-ack.test.sh`, the helpers in `tests/lib.sh` (`fm_test_report_branch_grant`, `fm_test_ack_reports`), `tests/wake-helpers.sh`, `tests/supervision-host-helpers.sh`, and PR 138's edits to existing tests that acknowledged as the branch with no report (`tests/fm-wake-queue.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-supervision-host-drain.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-inactive-reconcile.test.sh`, `tests/fm-pi-branch-extension.test.sh`, its dispatch fixture advancing each row's epoch).
Test: `tests/fm-wake-report-before-ack.test.sh` whole on this branch: `test_acknowledgement_without_a_saved_report_keeps_the_alert`, `test_an_unknown_report_id_consumes_nothing`, `test_one_report_clears_only_the_alerts_it_names` (two alerts, one report naming one: the other stays; a report naming both clears both once), `test_a_failed_report_leaves_its_alert_pending`, `test_a_grant_ending_during_the_save_leaves_the_alert_pending`, `test_a_report_failing_after_its_verdict_is_written_leaves_the_alert_pending`, `test_a_stale_grant_binds_nothing`, `test_an_alert_arriving_after_the_grant_survives`, `test_a_report_binds_only_its_own_task_and_grant`, `test_main_drain_and_acknowledgement_keep_their_meaning`, `test_cleanup_keeps_a_granted_alert_until_it_is_reported`, `test_an_unscoped_grant_still_binds_only_the_reported_task`, `test_an_acknowledgement_is_bound_to_its_grant_and_each_whole_row`, `test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant`, `test_a_report_cannot_save_or_cover_under_another_actor_or_launch`, `test_a_forged_report_tag_is_refused`, `test_the_existing_claim_lease_actor_turn_and_recovery_checks_still_refuse`; main's exemption: `test_main_acknowledgement_consumes_what_it_was_shown` (main drains, is shown the rows including one `UNCERTAIN REPORT`, and its acknowledgement consumes them; changed fact: the same call from the branch actor with no grant consumes nothing), `test_main_acknowledgement_never_takes_a_row_a_live_grant_holds`, `test_main_acknowledgement_with_a_missing_or_bad_actor_consumes_nothing`, `test_an_acknowledgement_naming_a_grant_follows_the_report_rule_even_from_main`; Pi: `tests/fm-pi-branch-extension.test.sh` `test_pi_branch_acknowledgement_requires_a_saved_report` (direct and unknown-id acknowledgements through Pi's bash tool refused, then `fm_branch_report`, then the acknowledgement naming its id clears it), `test_pi_branch_two_alerts_and_a_failed_report`, `test_pi_branch_report_under_an_ended_grant_leaves_the_alert_pending`; host: `tests/fm-supervision-host-drain.test.sh` `test_report_surface_enforces_actor_turn_and_scope` and `test_report_before_ack_keeps_main_outcomes_and_silence`; and the changed cases of the existing files listed above.
Risk: data (a wrong binding lets an acknowledgement clear an alert whose outcome was never saved).

### 3. Interrupt and replay finish once; old and new paths compared

- One finisher, `fm_wake_report_finish_locked`, runs under the queue lock first in every reader (reserve, cover, bound, the drain's presentation for both actors, the branch acknowledgement) and in every path that ends or replaces a grant (D6). It marks `saved` a reservation under the live token whose tagged outcome the store holds for its task, marks `late` one whose grant ended first, and appends `cover` lines only through `fm_wake_report_answered_locked` under the live grant. A store it cannot read finishes nothing and binds nothing.
- Drain presentation (R3): `REPORTED: row N is already answered by saved outcome S (report R); acknowledge it, and do not report or act on it again`, or `UNCERTAIN REPORT: row N ...` naming an action, a late save, an unconfirmed report, or a report saved for a task or content the row no longer has.
- Host `record_replayed_receipts` and Pi's replay-only acceptance read `bound` (R6). The prompt's replay lines as PR 138 printed them.
- Lease release after an acknowledgement: no change (activation releases every branch lease; a second release is a no-op).
- Old and new comparison: copy PR 138's comparison script from the build notes in the firstmate home into this build's notes folder, point it at main and at this branch, on the same fabricated examples: worker status (20 honest updates, stale launch, another task, forged `done` in a multiline note: calls, rule-4 instruction bytes, output bytes, ms per call, lines written, updates missed, duplicates, wrong lines accepted; brief bytes, `<epoch>` to type, command bytes) and the supervision branch (one alert; acknowledged before the report, which then fails; two alerts, one report; replay after a saved report; both critical sequences; and new rows for findings 4, 5, 7 and 8: calls, instruction bytes per turn times turns, output bytes, ms, outcomes saved, alerts still queued, missed, duplicates). No real model runs, so tokens are reported as not measured unless a real measurement is found. Say that the audit's 914 direct writes and 60 unguarded command sequences are opportunities, not lost alerts or promised savings. Tables go under "Old and new paths compared" here and in the pull request; rerun at the final head if code changed after.
Test: `tests/fm-wake-report-replay.test.sh` whole, rebuilt from PR 138's file: `test_interrupt_before_the_save_reports_once_on_replay`, `test_interrupt_after_the_save_finishes_without_a_second_report` (stopped between the store append and the `saved` line, and between `saved` and `cover`), `test_acknowledgement_alone_finishes_an_interrupted_report`, `test_interrupt_after_binding_and_after_ack` (stopped between the acknowledgement and the lease release: replay consumes nothing twice and releases once), `test_interrupted_report_finishes_only_its_own_alert`, `test_unreadable_store_keeps_the_alert_visible`, `test_same_summary_reports_are_simply_two_ids`, `test_follow_up_report_never_finishes_another_alert` (both orders), `test_interrupt_after_an_action_before_the_report` (an `acted` row replays `UNCERTAIN REPORT` naming the action; an action that cannot be recorded is refused), `test_replay_skips_an_action_proved_complete` (a real steer through `bin/fm-send.sh` with a stubbed pane runs exactly once across replay; with one fact changed, stopped before the report, the replay shows `UNCERTAIN REPORT ... steer` and does not steer again), `test_no_match_by_summary_floor_or_time`; host: `tests/fm-supervision-host.test.sh` `test_replayed_wake_already_reported_is_handled_without_a_second_report`, `test_turn_killed_between_save_and_acknowledgement_is_recovered_by_the_restart`, `test_turn_killed_between_acknowledgement_and_lease_release_is_recovered_by_the_restart` (stub engine modes `stop-after-save`, `stop-after-ack`, `captain-noack`, `replay`); the comparison tables filled in.
The architect's three replay tests, each beside a case with one fact changed, each run on the shell path (the host's stub engine and `bin/fm-branch-report.sh`, in `tests/fm-supervision-host.test.sh`) and on the Pi path (`fm_branch_report` and Pi's bash tool, in `tests/fm-pi-branch-extension.test.sh`):
- `test_crash_between_save_and_acknowledgement_clears_once_under_the_next_grant`: the turn saves its report and stops before acknowledging; the grant ends at turn end (retired, the `saved` mark before it); a new grant comes up with a new token; the next turn's drain shows the row `REPORTED`, its acknowledgement names the new token and R, and the row clears once with no second report (one outcome; the `consumed` line names both tokens). Changed fact: the save lands after the retire line (the store append is held past the release), so the outcome is `late` and the row stays queued as `UNCERTAIN REPORT`.
- `test_saved_then_superseded_by_another_mapping_stays_queued`: saved, then superseded by a republish with another task mapping for that row: the row stays queued, shown `UNCERTAIN REPORT`. Changed fact: a byte-identical republish (the same token), so it clears once.
- `test_finisher_unable_to_read_the_store_at_grant_end_leaves_the_row_uncertain`: the turn's store append landed but its `saved` mark did not; at grant end the store is unreadable to the finisher; the grant still ends, and once the store is readable again the outcome is `late` and the row stays queued as `UNCERTAIN REPORT`. Changed fact: the store is readable at grant end, so the finisher writes `saved` before the retire line and the row clears once on replay.
Old and new paths compared: carried from PR 138 (its comparison script from the build notes in the firstmate home), rerun at this head against main, not rebuilt.
Risk: data (a replay that covers the wrong row clears an alert without its own report).

### 4. Entering a report: the launch carries its own grant, read once (finding 4)

- Host (`bin/fm-supervision-host.sh`): read the token before writing the turn file (as now) and export `FM_BRANCH_REPORT_GRANT="$token"` beside `FM_BRANCH_REPORT_TURN` in the engine subshell; unset it with the others at start-up. The turn file keeps `grant=` for the host's own readers and for an older report command, never as this command's source of the grant.
- `bin/fm-branch-report.sh`: the launch is `FM_SUPERVISION_ACTOR` + `FM_BRANCH_REPORT_TURN` + `FM_BRANCH_REPORT_GRANT`, taken from the environment once. The turn file is read exactly once, into a variable (`snapshot=$(cat -- "$TURN_FILE")` after the regular-file check); every field (`turn`, `tasks`, `unscoped`, `rows`, `wake`, `posture`, `grant`) is parsed from that snapshot. Refuse with nothing reserved or saved when: the grant is missing from the environment; the snapshot's `turn` is not the launch's turn; the snapshot's `grant` is not the launch's grant (the turn changed since launch); the file is missing, not regular, or cannot be read or parsed. Reserve runs under the launch's grant, so a report delayed after its single read past a turnover finds its token no longer live and reserve refuses (exit 1); the row stays queued.
  Decision: refuse when `FM_BRANCH_REPORT_GRANT` is absent rather than fall back to the file. Reason: the file is the second read the finding names; a host of the previous version that exports no grant pairs with a report command of the previous version, and a mixed pair only refuses (the row stays queued for main).
- Pi (`fm_branch_report`): the token, generation and task scope are set together for one prompt from one `token` read (as PR 138); the tool takes the prompt's grant and scope in one synchronous read at its start, before any await, and reserve runs under that captured token. A prompt whose grant cannot be read never opens; a report outside any wake prompt (a heartbeat follow-up) saves an untagged outcome that binds no alert, as main's meaning requires.
Test (new file `tests/fm-wake-report-seams.test.sh`, written first, must fail at b8ba208c):
- `test_a_report_delayed_past_a_turn_change_reserves_nothing`: one home, task alpha, alert r1 queued; grant g1 published `1=alpha`, its token read, the turn file written for turn g1.1 with that token; the report starts for alpha with `FM_BRANCH_REPORT_TURN=g1.1` and `FM_BRANCH_REPORT_GRANT=<g1 token>` and is held at the first of two points: a `sed` shim in front of the copied `bin/` that blocks the first time it is asked for `grant=` from the turn file, and an `fm-wake-grant.sh` shim that blocks at `reserve`. While it is held, the test releases g1, queues the replacement alert r2 for alpha, activates and publishes g2 `2=alpha`, and rewrites the turn file for turn g2.1 with g2's token; then it lets the report go, and runs g2's branch drain and its printed acknowledgement with `--report <id>` for any id the report printed.
  Expect: the report fails, the store holds no outcome, the index holds no reservation, r2 is still queued and r1 too, and the acknowledgement consumes nothing. At b8ba208c the second read takes g2's token, the report reserves r2 under g2, saves and covers it, and the acknowledgement clears r2: the test fails there.
- `test_a_report_without_a_turn_change_reserves_its_own_alert` (one fact changed: no turnover while it is held): the same report reserves r1 under g1, saves once, covers r1, and g1's acknowledgement clears r1 once.
- Shell entry, blocks/raises/missing/stale: `test_report_entry_refuses_a_missing_or_unreadable_turn` (no grant in the environment; turn file missing, a symlink, unreadable; `turn` differs; `grant` differs) — each refuses, nothing reserved or saved, the row stays queued; `test_report_entry_killed_while_blocked_saves_nothing` (held at reserve and killed: nothing reserved, nothing saved, row queued).
- Pi entry: `test_pi_branch_report_under_an_ended_grant_leaves_the_alert_pending` (carried) and new `test_pi_branch_report_when_reserve_fails_saves_nothing` (the grant script fails or hangs-and-is-killed at reserve under Pi's tool: no outcome, row queued).
Risk: concurrency (a report process outlives its turn and races the next turn's publish).

### 5. Reserve (seam 2)

- Under the queue lock, after the finisher: the live token must equal `--grant` (missing, ended, retired or superseded grant: no id, exit 1). Rows chosen with PR 138's `select_rows_locked` rule (the task's only unanswered row, or the named rows widened to their folded group; a row of another task refused; an unscoped grant's rows that name no task).
- Each chosen row's whole current checksum must equal the row-task record's checksum, and its task in the record must be the report's task (or `-` in an unscoped grant): otherwise not reserved, exit 4 naming the row.
- The id: 32 hex from `/dev/urandom`; an id already present anywhere in the index refuses (exit 1, nothing written) rather than retrying.
  Decision: refuse, not re-mint. Reason: the table says refuse, and a collision means the random source is broken; the caller saves nothing.
- The `reserve` line is written in one append; if the write fails, no id is printed and the command exits 1, so save has no id to use (and an id with no `reserve` line is refused by save in any case).
Test (in `tests/fm-wake-report-seams.test.sh`): `test_reserve_refuses_without_a_live_grant` (no grant; released; superseded by a republish with another mapping; a token from another generation: no id, index unchanged); `test_reserve_refuses_a_row_whose_content_or_task_differs` (the queued row rewritten with the same sequence after publish; a row mapped to beta for an alpha report: not reserved); `test_reserve_index_write_failure_gives_no_id` (index made unwritable, or a directory: no id, exit 1, then save of any id refuses); `test_reserve_refuses_an_id_already_in_the_index` (a `/dev/urandom` stand-in through a test-only `FM_WAKE_REPORT_ID_SOURCE` read only when `FM_TEST_MODE=1`, returning an id the index already holds: refused, nothing appended); `test_reserve_killed_while_waiting_for_the_lock_writes_nothing` (the test holds the queue lock; the reserve is killed: no line).
Risk: data.

### 6. Save, and ending a grant (seam 3, as the architect's answer amends it)

Save (`fm-wake-grant.sh save ID --actor ACTOR --launch LAUNCH -- <append args>`):
- The live check, the store write and the `saved` mark all happen inside the one grant lock, the wake queue lock that release, activate, deactivate, publish and main's reclaim already take (`bin/fm-wake-grant.sh`, `reclaim_stale_branch_grant_locked`). Under it: the finisher runs; then refuse (exit 1, nothing appended to the store) when the id is unknown, its `reserve` line is not there exactly once, it already has a `saved`, `late`, `retired` or `superseded` line, its token is not the live token, or actor, launch or `--task` differ from the reservation; a live check that raises or cannot parse its records refuses too. Then the store append runs while the lock is still held, and `saved ID SEQ` is appended before the lock is released.
- The lock is taken with a bounded wait (`fm_lock_acquire_wait_bounded`, its time stated in the script's header); a wait that runs out saves nothing (exit 1) and the row stays queued.
- Lock order: wake queue lock, then the outcome store's lock inside it, never the reverse.
  Decision: nest the store append inside the queue lock, reversing PR 138's "no nested locks". Reason: the architect ruled the live check, store write and saved mark go under the one grant lock, which closes the window in which a grant could end between save's check and its append; the cost is that a new alert's enqueue waits behind one store append.
  The session building this item greps every path that takes `.branch-outcomes.lock` (the store's own commands, the drain's backstop and presentation, the host, Pi) and records here that none of them then takes the queue lock while holding it; if one does, that path is changed to release the store lock first, or the session stops with `needs-decision [on=architect]`.
- If a store append lands anyway after the reservation was retired or superseded (possible only through a path outside this command), the finisher records it `late`: it binds nothing and clears nothing.
- A store write that fails or is killed: nothing saved, no `saved` line, row queued. A process killed after the store append and before its `saved` mark: the next finisher under a live grant writes `saved` by id; once the grant has ended, `late` (item 3's tests).

Ending a grant (release, activate, deactivate, a republish with a new record, main's reclaim):
- Under the same lock the finisher runs first: for each open reservation under the ending token it looks for an outcome carrying R in the store and appends R's `saved` mark before the `retired` or `superseded` line.
- If the finisher blocks, raises or cannot read the store, the grant still ends: the closing lines are appended for every reservation with no `saved` mark, so an outcome found later counts as `late`, and its rows stay queued as `UNCERTAIN REPORT`. Every alert is kept; only the replay is lost.

Test (in `tests/fm-wake-report-seams.test.sh`): `test_save_refuses_an_unknown_or_not_live_reservation` (unknown id; an id whose grant was released; superseded; another actor, launch or task: nothing in the store); `test_save_refuses_when_the_grant_lock_is_held_past_its_wait` (the test holds the queue lock longer than save's bounded wait: exit 1, nothing in the store, row queued); `test_a_grant_ending_waits_for_a_save_in_progress` (the store append is held inside save; a release started meanwhile waits on the lock and ends the grant only after `saved` is written, so the reservation's `saved` stands before its `retired` line and the row clears once on replay; changed fact: the release takes the lock first, so the save is refused and nothing is stored); `test_save_store_failure_saves_nothing` (the store append exits non-zero, and separately is held and killed: no outcome, no `saved` line, row queued, acknowledgement consumes nothing); `test_a_lost_saved_mark_is_found_by_id` (the process killed after the store append: the next reader under the live grant writes `saved` by id and the acknowledgement clears the row once, one outcome; changed fact: the grant ended first, so the outcome is `late` and the row stays `UNCERTAIN REPORT`); `test_save_after_retire_is_late_and_clears_nothing` (carried `test_save_after_retirement_is_kept_and_covers_nothing`, plus superseded); `test_a_grant_still_ends_when_its_finisher_cannot_read_the_store` (store unreadable at release: the grant ends, the reservation gets its closing line, the row stays queued; the full replay pair is item 3's).
Risk: concurrency (save and grant ending race on one lock; the store lock is now taken inside it).

### 7. One shared cover check for every reader, comparing the row's task now (finding 5)

- Implement `fm_wake_report_answered_locked` (see "The rule, in code") and route R1-R8 through it; remove `fm_wake_report_covered_rows_locked`, `fm_wake_report_covering_ids_locked` and the matching inside `fm_wake_report_row_states_locked`, the finisher and the grant script's `cover`, `bound` and `reserve` so nothing keeps a private copy. Each reader passes the live row-task record; a reader with no live grant gets no answered rows.
- The reserved task of each row is the record's task at reserve; the check requires it to equal the row's task in the live record now, besides the whole-row checksum, the `saved` line and the store row. A row already gone is a no-op. An unreadable or blocked store or index binds nothing (the function returns non-zero and the caller consumes and covers nothing).
Test (written first, must fail at b8ba208c):
- `test_a_row_that_changed_task_with_unchanged_bytes_stays_queued`: one home, alert r1 (a stale row whose bytes do not name its task); grant g1 `1=alpha`; alpha's report on r1 reserves, saves and covers under g1; no acknowledgement; g1 released; g2 activated and published `1=beta` (the same row bytes, now mapped to beta); g2's branch drain and its printed acknowledgement, plus an acknowledgement naming alpha's report id explicitly.
  Expect: r1 still queued; the drain shows it `UNCERTAIN REPORT` naming alpha's saved report, never `REPORTED`; `bound g2` prints nothing; the printed acknowledgement adds no `--report`. At b8ba208c the drain shows `REPORTED`, adds alpha's id, and the acknowledgement clears r1: the test fails there.
- `test_a_row_with_the_same_task_is_covered_once` (one fact changed: g2 is published `1=alpha`): the drain shows `REPORTED`, its printed acknowledgement names alpha's id and clears r1 once; no second outcome.
- Blocks/fails: `test_cover_readers_bind_nothing_when_the_store_cannot_be_read` (store mode 000, and a FIFO in its place: every reader R1-R6 answers nothing; acknowledgement consumes nothing; row shown `UNCERTAIN REPORT`); `test_cover_of_a_row_already_gone_is_a_no_op`; `test_every_reader_uses_the_shared_check` (one fixture with one answered and three unanswered rows, each unanswered for one reason: changed bytes, changed task, store row missing; asserts the same answer from R1 the acknowledgement, R2 the printed ids, R3 the presentation, R5 `cover`, R6 `bound`, R7 `reserve`'s replay refusal).
Risk: data.

### 8. Acknowledge confirms the outcome is in the store (finding 7)

- The acknowledgement's consumed set is R1 from the shared check, which confirms the outcome carrying R is present in the store at both lock phases; it no longer trusts the index's `saved` and `cover` lines alone. The row must also be in the live grant's rows file and row-task record now (part (d)). For each row it consumes it appends `consumed <id> <live token> <reservation token> <seq>:<checksum> <epoch>` to the index, under the lock, before replacing the queue; a failed append consumes nothing. Store unreadable or blocked, a token mismatch, no id or an unknown id: consumes nothing (exit 1); an index ahead of the store (a `saved` line whose outcome is not in the store): consumes nothing and the drain shows `UNCERTAIN REPORT`.
Test (written first, must fail at b8ba208c):
- `test_an_index_ahead_of_the_store_consumes_nothing`: one home, alert r1, grant g1 `1=alpha`; alpha reports on r1 (reserve, save, cover); the outcome store is then replaced by its copy from before the save (as a restore leaves it); the branch drain and its printed acknowledgement naming alpha's id.
  Expect: r1 still queued, shown `UNCERTAIN REPORT`; exit non-zero; the store unchanged. At b8ba208c the acknowledgement consumes r1: the test fails there.
- `test_an_outcome_in_the_store_is_consumed_once` (one fact changed: the store is left intact): consumed once; a second run of the same acknowledgement consumes nothing more.
- `test_an_acknowledgement_records_both_tokens` (a replay under a later grant: the `consumed` line names the live token and the reservation's token, which differ; changed fact: acknowledged in the same grant, so the two tokens are equal).
- Blocks/fails (shell): `test_acknowledgement_refuses_without_a_store_token_or_id` (store unreadable; a FIFO; the token of another publication; no `--report`; an unknown id: nothing consumed each time); `test_acknowledgement_killed_while_blocked_consumes_nothing` (the test holds the queue lock; the acknowledgement is killed).
- Pi: new `test_pi_acknowledgement_refuses_an_index_ahead_of_the_store` (through Pi's bash tool after `fm_branch_report`, the store restored to before the save: nothing consumed; with the store intact, consumed once); carried `test_pi_branch_acknowledgement_requires_a_saved_report` for the no-id and unknown-id cases on Pi.
Risk: data.

### 9. One keep check for every other path that removes a queued row (finding 8)

- Implement `fm_wake_report_keep_rows_locked` (see "The rule, in code") and route D3, D4 and D5 through it: each remover computes its removal set as before, subtracts every row the keep check prints (compared whole), and removes nothing if the keep check returns non-zero. `fm_wake_queue_prune_task` keeps both the rows a live grant holds and the rows the keep check prints.
- D6 grant-ending paths: confirm each removes no queued row and no index line (they finish reports, then append `retired`/`superseded`).
Test (written first, must fail at b8ba208c):
- `test_cleanup_keeps_a_released_alert_whose_report_is_uncertain`: one home, alpha's alert r1 (a signal on `alpha.status`, which task cleanup removes), grant g1 `1=alpha`; alpha's report reserves r1 and is killed before its save; g1 released (the reservation is retired); task cleanup for alpha (`fm_wake_queue_prune_task <state> alpha`).
  Expect: r1 still queued; main's drain presents it with `UNCERTAIN REPORT`. At b8ba208c cleanup removes r1: the test fails there.
- `test_cleanup_removes_a_released_alert_whose_report_is_saved` (one fact changed: the report saved and its outcome is confirmed in the store before the release): cleanup removes r1.
- Blocks/fails: `test_cleanup_removes_nothing_when_the_keep_check_fails` (index unreadable; store unreadable: queue byte-identical); `test_cleanup_keeps_an_alert_with_an_action_and_no_report`; `test_mail_rollback_and_unusable_row_repair_go_through_the_keep_check` (each path's own case still works, and a fixture row named by an unsaved reservation is kept); `test_grant_ending_paths_remove_no_row_and_no_index_line` (release, activate, deactivate, a republish with a new record, and main's reclaim of a dead owner's grant, each on a home holding an unsaved reservation: queue rows and every index line kept, a `retired`/`superseded` line appended).
Risk: data.

### 10. No prune: reservation records are append-only (finding 6)

- Do not carry `fm_wake_report_prune_locked` or any of its callers (release, activate, deactivate, republish, main's reclaim, and PR 138's earlier acknowledgement call). Nothing on this branch rewrites, truncates or deletes `state/.wake-report-index`; the header says so and names compaction as its own later spec.
Test: `test_a_reservation_with_no_queued_row_is_still_in_the_index` (a report reserved and retired whose row then left through main's acknowledgement; after release, activate, deactivate, republish and reclaim the index still holds its `reserve` line and every earlier line byte for byte, as a prefix of the file); carried `test_retired_record_is_still_in_the_index`; and `test_every_grant_path_only_appends_to_the_index` (each public command that touches the index - publish, activate, release, deactivate, reserve, save, cover, bound, acted, both actors' drains and the branch acknowledgement - run in turn on one home, the index copied before each: every run leaves the earlier file as an exact prefix).
Decision: the append-only proof is a behavior test, not a scan of the source. Reason: the repo's test rules forbid asserting implementation source bytes.
Risk: none (the index only grows; its size is a later spec).

### 11. Republish and rollback as PR 138 built them, rerun here (seam 8)

- Republish: the token is kept only when the new record is byte-identical to the live one (rows, every row's task and checksum, scope); any other publish over the same live rows writes a new record and supersedes open reservations; a publish over a live grant of other rows changes nothing and exits 1; never reports success while keeping the old mapping.
- Rollback: records this version writes stay readable by main (19f1581a). Records changed: the outcome store row (tag inside `wake`), the status file (`[closes=own]`), the report index and row-task record (new files main ignores), the host turn file (`grant=`), the launch environment (`FM_TASK_LAUNCH`, `FM_BRANCH_REPORT_GRANT`).
Test: `test_a_republish_with_another_mapping_or_scope_gets_a_new_token` and `test_an_old_acknowledgement_consumes_nothing_under_a_republished_grant` (carried); `tests/fm-wake-report-id.test.sh` `test_previous_version_reads_this_versions_records` (rebuilt: one home built by this version holding an id-tagged outcome with its saved and cover lines, a reservation retired by a release, one superseded by a republish, an unsaved reservation, an `acted` line, the row-task record with checksums, and a `[closes=own]` completion beside a supervisor's open decision; then main's scripts: the store's `list`, `unread`, `present`, `lookup` and `processed-init` work and show the tag, main appends after it; main's supervision drain runs under this version's grant; main refuses `--grant/--report` as a usage error that consumes nothing; main's grant publish, release, activate and deactivate run; main's own drain presents every alert and its acknowledgement consumes them; main reads `[closes=own]` as `done`; the index is byte-identical afterwards) and `test_this_version_runs_on_a_home_the_previous_version_left`; both need the previous tree in `FM_TEST_PREVIOUS_BIN` (`git archive origin/main bin` unpacked) and report a skip without it, so the run passes it. Plus a run of the old append recipe from a brief rendered by main against this version's home (`test_old_brief_recipe_still_works`, item 1).
Risk: data (a record main cannot read would stop main's drain on rollback).

### 12. The two critical sequences carried from PR 138 (plan, Tests)

Carry PR 138's `tests/fm-wake-report-id.test.sh` sequence cases and rerun them at this head, and again at 875718f9 where both first cases must still fail.
Test:
- `test_late_save_of_the_first_report_leaves_the_third_reports_alert_queued`: one grant, alpha's distinct alerts r1 and r2; A reports r1 with summary S and is held before its save; B reports r1 with S, saves and covers; C reports r2 with S and is killed before its save; A is released, saves and finishes; replay (release, activate a new generation, publish, branch drain, printed acknowledgement). Expect r2 still queued and `UNCERTAIN REPORT`, never `REPORTED`; r1 consumed once; exactly two outcomes. Fails at 875718f9 (replay binds A's outcome to r2).
- `test_first_report_saved_before_the_third_reserves_covers_its_own_alert_once` (one fact changed: A's save lands right after B reserves, before C reserves): r1 covered once by A; B covers nothing; r2 queued and uncertain; two outcomes.
- `test_delayed_report_binds_nothing_to_the_replacement_alert`: A reserves r1 under grant A and is held; grant A released and grant B published for a different alert reusing sequence 1; A saves. Expect the replacement still queued however the acknowledgement is run; A's outcome kept and late. Fails at 875718f9 (the replacement reads `REPORTED`).
- `test_delayed_report_without_a_replacement_covers_its_own_alert` (one fact changed: no release, no replacement): A binds and covers its own row once.
- The file's fixture must also write `FM_BRANCH_REPORT_GRANT` (item 4) and still run unchanged at 875718f9 (which ignores it).
Risk: data.

### Delivery (after items 1-12 pass)

- Merge `origin/main` into the branch; if PR 133 (ripplez #1289) landed, re-check the five `FM_TASK_LAUNCH` lines in `bin/fm-spawn.sh`.
- Sweep every row of the failure table against the code (each seam's refusal is in the code and has its test), and re-grep for readers and removers (lists above).
- At the final head, once each on the test host: the test files PR 138's body names (`tests/fm-task-status.test.sh`, `tests/fm-wake-report-before-ack.test.sh`, `tests/fm-wake-report-replay.test.sh`, `tests/fm-wake-report-id.test.sh` with the previous tree, `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-wake-queue.test.sh`, `tests/fm-backend-t3code.test.sh`, `tests/fm-inactive-reconcile.test.sh`, `tests/fm-polytoken-harness.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-supervision-host-drain.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-pi-branch-extension.test.sh`) plus `tests/fm-wake-report-seams.test.sh`, and `bin/fm-lint.sh` split into parts.
- `docs/configuration.md` and every changed script header match what ships.
- Open the pull request as the brief's Definition of done says; it contains no private names, machines, addresses, accounts or card text.

## Decisions

Decisions are recorded under the item they belong to, with their reasons; the reading of the rule's part (b) is under "The rule, in code".

## Old and new paths compared

Filled in by item 3.

## Sessions

- Session 1 (planning, claude-opus-5-5): read the spec, the architect's plan and failure table, the failed check of PR 138, and PR 138's code at b8ba208c; wrote this plan. Nothing built.
- Session 2 (claude-opus-5-5): updated the plan for the architect's answer of 12:37 PM Central (the rule's wording, save under the grant lock, main's limits, the three replay tests, eleven sessions); carried item 1 from PR 138 and reran its tests: item 1 passes.

## Last good commit

3cab9a3c (item 1 passes); notes after it.
