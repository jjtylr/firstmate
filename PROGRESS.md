# Save each report before clearing its alert

Spec: jjtylr/ripplez#1269 (signed-off body sha256 bcd76181...).
Branch: `fm/ripplez-1269-save-before-clear`, delivered as one direct pull request in jjtylr/firstmate that says `Closes jjtylr/ripplez#1269`.
Do not touch `bin/fm-session-runner-lib.sh`, `bin/fm-bridge-hold-note.sh` or `bin/fm-captain-hold.sh` (other builds own them).

## How the pieces fit today (traced in session 1)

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

## Quick-check gaps

- [x] G1. The ship and scout brief test now also asserts each brief has dropped the old append recipe: no `>> '<task>.status'` append, no ledger or doorbell call, and no `echo` recipe line.
- [x] G2. New `tests/fm-spawn-compact-adviser-disable.test.sh` case: a real ship and scout spawn of a scaffolded brief starts an agent that runs the brief's own status command with only the environment the launch gives it; the agent sees the task id and the task record's launch token, and the line is written.
- [x] G3. The decision test now refuses `resolved --key apx` and a keyless `resolved` while a different decision (`api`) is open, and that decision stays open.
- [x] G4. A completion now leaves a supervisor-raised decision open, and the test checks it after a successful `done`.
  This needed a fold change, not only a test: `bin/fm-classify-lib.sh` folded a ship or scout's `done`/`failed` as clearing every open decision, supervisor-raised ones included, which contradicts "a completion never closes another decision".
  As revised in review round 1 (R1.7): a `done`/`failed` the status command writes carries a `[closes=own]` head tag, and only a tagged completion keeps supervisor-raised decisions open; an untagged one (every older recipe line and all history before the tag) still closes every decision, so an upgrade never reopens what an earlier completion settled.
  New `tests/fm-classify-decision-key.test.sh` cases cover both forms in both folds and the per-key reader, and that the version before folds the same untagged history the same way; `docs/fleet-ledger.md` says the same.
  Rollback: the previous version reads a tagged line as `done` and clears every decision on it, as it always did; a version-10 cursor does not match its version 9, so it rebuilds.
- [x] G5. New `tests/fm-task-status.test.sh` case runs the real watcher (`bin/fm-watch.sh`) after a status whose ledger and doorbell calls both failed: it wakes once naming the status, records the line once in the ledger, and a later watcher round neither wakes again nor records it twice.
- [x] G6. New `tests/fm-task-status.test.sh` case unpacks the previous version's `bin/` (the merge base with `origin/main`), scaffolds a brief with it, runs that brief's own append recipe as written, and checks the lines read as the same open decision the status command then sees and resolves.

## Plan

### 1. Short status command for new launch briefs

Approach:
- New script `bin/fm-task-status.sh` (header owns its contract and `--help`):
  `fm-task-status.sh --task <id> <state> [--key <slug>] [--on <job|other-work|architect|reviewer|external>] [--wait job] [--until <YYYY-MM-DDTHH:MMZ>] [--] <note>`.
  It builds the same line the old recipe writes (`<state> [key=..] [on=..] [wait=job] [at=<now>]: <note>`, with `until` kept inside the note as today), stamps the time itself (reuse `status_stamp_line`/the `[at=` form from `bin/fm-classify-lib.sh`), appends to `$STATE/<task>.status`, then runs the same opt-in ledger `appended` call and doorbell ring the old recipe runs (reuse `fm_watcher_ring_doorbell`, `bin/fm-fleet-ledger.sh appended`).
- Binding: refuse unless `FM_TASK_ID` equals `--task` (different task, or a non-worker shell), the task record `state/<task>.meta` exists with exactly one `spawn_gen`, and `FM_TASK_LAUNCH` equals it (stale launch: an old process left running after a relaunch).
  `bin/fm-spawn.sh` exports `FM_TASK_LAUNCH=<spawn_gen>` everywhere it already exports `FM_TASK_ID` (pane exports, bridge env, T3 env, the polytoken keep-list, the remote/env forwarding list near line 9386).
  Check the meta is written with the new spawn_gen before the worker env is built; if not, mint the token earlier.
- Validation: state in working|needs-decision|blocked|paused|done|failed|resolved; `--on` value from the fixed list (same list the brief documents); `--wait` only `job` and only with `paused`; `--until` exact UTC form; `--key` must pass `_fm_decision_slug_ok` and the reserved-prefix rule; `resolved --key K` only when K is currently open (`status_open_decisions`), `resolved` with no key only when the default key is open.
  The note must be one line: refuse any newline, carriage return or other control character, and refuse a note that starts with a status verb/tag pattern (injection of a second line or a fake head).
- "A completion never closes another decision": the classify fold clears every open decision on `done:`/`failed:` and readers of the old version must keep that meaning, so the command refuses `done`/`failed` while any decision or blocker is open, naming the open keys and telling the worker to get the answer or record `resolved --key <k>` first.
  Decision: enforce at the writer, not by changing the fold. Reason: the fold is read by every version and by firstmate's own records; changing it alters decision authority (out of scope) and breaks rollback.
- Notification: the append is the record. If the ledger call or doorbell fails after a successful append, exit 0 and say the line is recorded and the watcher picks it up on its next scan; never append a second time.
  The existing watcher status scan and the offset-based ledger capture recover it exactly once.
- Exit codes: 0 recorded, 2 usage/validation, 3 refused binding (task/launch), 1 append failed (nothing written).
- `bin/fm-brief.sh`: ship and scout scaffolds replace the rule-4 recipe and its "Substitute `<epoch>`" sentence with the short command (absolute path, `--task <id>` filled in) and one line saying firstmate stamps the time.
  Rewrite the other ship/scout lines that tell the worker to append `blocked [at=<epoch>]: ...` etc. to use the same command form, without growing the brief.
  Secondmate charters keep their current text (not in scope: "new ship and scout launch briefs").
  The old recipe text stays valid: nothing about the status file format changes, so a brief already running keeps working.
- Docs: `docs/configuration.md` (any place the status recipe/doorbell/ledger producer list is described), `bin/fm-fleet-ledger.sh` producer list (`bin/fm-task-status.sh appended`), `bin/fm-brief.sh` header, `bin/fm-spawn.sh` header (env exports).
Test: new `tests/fm-task-status.test.sh`: in a temp home with a synthetic task meta, a valid call appends one stamped line; refusals for wrong `FM_TASK_ID`, missing/stale `FM_TASK_LAUNCH`, multiline and control-character notes, bad state/on/wait/until/key, `resolved` for a key that is not open; `done` while a decision is open is refused and the open decision survives; a forced doorbell/ledger failure after the append leaves exactly one line and one ledger record after `fm-fleet-ledger.sh capture`; the line the old echo recipe writes and the line the new command writes classify the same under the current classify lib and under the previous version's `bin/fm-classify-lib.sh` (git show of the parent commit into the temp dir).
Extend `tests/fm-brief.test.sh`: a generated ship and scout brief carries the short command, and running that exact rendered command (with the env a spawn gives) appends the line; extend the spawn env test that already checks `FM_TASK_ID` (find it with grep in `tests/fm-spawn-*.test.sh` / backend tests) to check `FM_TASK_LAUNCH` equals the meta `spawn_gen`.
Risk: data (a wrong refusal or a double append would hide or duplicate a worker's status).
Size: standard.
Model: claude-opus-5-5 medium - new script plus spawn wiring across backends needs care, not hard reasoning.

### 2. Verdict saved against the granted alerts before they are acknowledged

Approach:
- Row-to-task map at grant time: `bin/fm-branch-dispatch.mjs scope` also prints `rowtasks=<seq>:<task|-> ...` from the dispatch owner's existing resolution (`taskByWakeKey`; `-` for heartbeat/check rows).
  `bin/fm-wake-grant.sh publish` takes an optional `--row-tasks <file|list>` and writes it to `state/.branch-eligible-row-tasks` beside the rows file, under the queue lock and the same owner/generation check; `release` and `activate` remove it with the rows file.
  Pi's `writeEligibleRowsSnapshot` passes the same map from its `scope`.
  The rows file keeps its exact format so the previous version still reads a live grant.
- Coverage record: `state/.wake-row-outcomes`, one line per covered alert: `fm-wake-row-outcome-v1<TAB><row seq><TAB><row fingerprint><TAB><outcome seq><TAB><task>`.
  The fingerprint is a checksum of the whole queue row, so a line can never match a different alert.
  It is an index from an alert to the outcome that answers it, not a second outcome store: the outcome itself stays only in `branch-outcomes.jsonl`, the alert only in the wake queue.
  Decision: a sidecar rather than a new outcome field. Reason: the previous version's store validator refuses unknown fields (see trace), so a new field would break rollback.
  Lines whose row is no longer queued are dropped under the queue lock by every ack and grant release (bounded to queued rows).
- New subcommand `fm-wake-grant.sh cover <generation> <outcome-seq> <task> <row>...`: under the queue lock, owner must match the generation (stale grant refused), every row must be in the current grant and still queued, each row in a task-scoped grant must resolve to `<task>` (an unscoped heartbeat/check grant may name any granted row), and a row already covered by another outcome is refused.
  A pre-check form `fm-wake-grant.sh cover-check ...` (same rules, writes nothing) runs before the store append so a report that could not be bound is refused before anything is saved.
- Which rows a report covers: `fm-branch-report.sh --rows <seq,...>` and Pi tool parameter `rows` (array of integers).
  Without it: a one-row grant covers that row; otherwise the one granted row that resolves to the reported task; otherwise refuse before saving, listing the granted rows and their tasks and asking for `--rows`.
  So one outcome never clears a second alert unless it names both.
  In a task-scoped grant every named row must belong to the reported task (keeps the existing task scope); an unscoped grant (heartbeat review) may name rows of several tasks.
- Report paths: `bin/fm-branch-report.sh` = existing actor/turn/scope checks -> cover-check -> store append -> cover -> receipt; Pi `fm_branch_report` = existing ownership/scope checks -> cover-check -> append -> cover (both through `fm-wake-grant.sh`, one owner).
  A failed cover after a successful append is reported as an error; the alert stays pending (item 3 makes the replay finish it without a second report).
- Acknowledgement: `bin/fm-wake-drain.sh --ack-through` as the branch actor consumes only granted rows at or below the cutoff that have a matching coverage line; any granted row at or below the cutoff without one is kept, and the drain exits non-zero naming each kept row ("row N has no saved outcome: report it, then run the acknowledgement again").
  Main's acknowledgement is unchanged (main does not report; its drain, escalation and BRANCH OUTCOMES keep their meaning), except that it also drops coverage lines for rows it consumes.
  A row that arrived after the grant was published is not in the grant and is untouched (already true; tested).
  Silent routine outcomes and captain outcomes cover rows exactly like any other outcome.
- Branch drain presentation (branch actor only) marks a granted row that is already covered: `already reported as outcome S; acknowledge only`.
- `bin/fm-branch-prompt.sh` step 4/5 text: say the report names the alerts it covers (`--rows`/`rows` when the wake has several), and that the acknowledgement refuses an alert with no saved report; drop the paragraph accepting a duplicate outcome on replay (item 3 replaces it).
  The prompt stays prefix-stable (fixed text only).
- Docs: `docs/pi-supervision-branch.md`, `docs/supervision-host.md`, `docs/watcher-continuity.md` "Per-actor acknowledgement" (one owner: patch it, cross-reference elsewhere), script headers of every changed script, `docs/configuration.md` if any state file list there names grant files.
Test: new `tests/fm-wake-report-before-ack.test.sh` in a temp home with fabricated queue rows and a grant published through `fm-wake-grant.sh` with a live owner pid: (a) branch ack with no report keeps the row and exits non-zero, via the drain directly (the "direct acknowledgement attempt") and via the host-style shell report path; (b) two rows for one task, a report without `--rows` is refused before saving, a report with `--rows <first>` lets only the first be acknowledged, a report naming both clears both; (c) a report whose store append fails (unwritable store) leaves its alert pending; (d) a stale grant (wrong generation) refuses cover and ack, alert pending; (e) a row appended after the grant survives the branch ack; (f) a task-scoped grant refuses `--rows` naming another task's row; (g) main's drain and ack on the same queue behave as before (rows claimed, acknowledged, BRANCH OUTCOMES section unchanged).
Pi path: extend `tests/fm-pi-branch-extension.test.sh` (its harness drives the extension's report tool against a temp home) so the `rows` parameter, the pre-save refusal and the ack refusal are exercised through the tool and the bash drain.
Rollback proof in the same test: with `.branch-eligible-row-tasks` and `.wake-row-outcomes` present, the previous version's `fm-wake-drain.sh` and `fm-branch-outcome.sh` (git show of the parent commit) still drain, acknowledge and list.
Risk: concurrency (grant, report and ack race across the host/extension, the branch and main under the queue lock).
Size: hard.
Model: claude-opus-5-5 medium - the range names only Opus; this item carries the most risk, so keep the session to this item.

### 3. Interrupt and replay finish once; old and new paths compared

Approach:
- Make "save" one recoverable unit: before the store append, `cover-check` writes a reservation line `fm-wake-row-reserve-v1<TAB><row seq><TAB><fingerprint><TAB><store last seq><TAB><task><TAB><summary checksum>` in the same coverage file; after the append, `cover` replaces it with the outcome line.
  On replay (next cover-check, drain presentation, or ack for that row), a reservation is resolved by looking only at store rows after the recorded last seq: an outcome with the same task and summary checksum finishes the binding (no second report); none means the report was never saved and the reservation is dropped so the row is reported normally.
  A reservation that cannot be resolved (store unreadable, or a later outcome for the task whose checksum does not match) is never consumed and is presented by both drains as `UNCERTAIN REPORT: row N ...; reconcile before acknowledging` - visible, not guessed.
- After save, before ack: the next branch turn (or main, when the host hands the wake back) sees `already reported as outcome S`; the report path refuses a second report for a covered row and the ack consumes it.
  Host: count a turn handled when no granted row is left queued and every granted row was covered by an outcome (this turn's receipts or an earlier saved outcome found in the coverage file before grant release), and name covered captain outcomes in the `branch-outcome:` exit line from those outcome seqs.
  Pi: the same rule replaces the bare `durableReportRevision` advance check.
- After ack, before lease release: nothing left to redo; the existing turn-end `release_branch_leases` (host) and activation `release-actor` (Pi) release the lease once.
- Proved actions are not repeated because each step is proved by durable state (outcome row, coverage line, row gone from queue, lease file gone) and the next step reads that proof first.
  No new retry budget: a replay happens only when the existing watcher re-presents the row.
- Comparison of old and new paths on the same fabricated examples (proof script kept outside the worktree under the task data folder; results go into the PR description):
  worker status: one status of each kind written with the old recipe and the new command - calls per status, instruction bytes in the brief (rule 4 + all `[at=<epoch>]` mentions), command bytes typed, output bytes, elapsed time, missed updates (stale launch / wrong task accepted, multiline injection) and duplicates (notification failure).
  supervision: one-alert and two-alert grants, with and without an interrupted step, old drain vs new - calls, prompt/tool output bytes, elapsed time, alerts lost (acknowledged with no saved outcome), duplicate outcomes on replay.
  Measured tokens: use the host's engine usage line if a real engine run is available in a temp home; otherwise say tokens were not measured and give bytes only.
  State plainly that the audit's 914 direct writes and 60 unguarded command sequences are opportunities, not counted lost alerts or promised savings.
Test: new `tests/fm-wake-report-replay.test.sh` (temp home, fabricated rows, branch actor driven through the real scripts): kill between reservation and append, between append and cover, between cover and ack, between ack and lease release; each replay ends with exactly one outcome row per alert, the alert consumed exactly once, the lease released, and no second report accepted; an unresolvable reservation keeps its row and appears in both drains as `UNCERTAIN REPORT`.
Host handled-count change covered by extending `tests/fm-supervision-host-drain.test.sh` (replay turn with no receipt but covered rows counts handled and names the captain outcome).
Risk: data (a wrong replay decision either duplicates an outcome or drops an alert).
Size: hard.
Model: claude-opus-5-5 medium - only Opus is in range.

Items 2 and 3 share the coverage file; item 3 builds on item 2's subcommands and must not change item 2's line format except by adding the reservation line kind.

## Done when

- [x] 1. Short status command for new launch briefs
- [x] 2. Verdict saved against granted alerts before acknowledgement
- [x] 3. Interrupt and replay finish once; old and new compared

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

## Sessions

- Session 1 (plan only): traced the code above and wrote this plan. No item built.
- Session 2 (claude-opus-5-5): built item 1.
  First tried exporting `FM_TASK_LAUNCH` at the head of the launch command next to `FM_TASK_INBOX`; dropped it because it changes the exact launch line harness tests pin, and moved it to the `FM_TASK_ID` channels.
  Checks run once each: `tests/fm-task-status.test.sh` (new, 7/7), `tests/fm-brief.test.sh` (54/54), `tests/fm-spawn-compact-adviser-disable.test.sh` (new launch-token case included), `tests/fm-backend-t3code.test.sh`, `tests/fm-polytoken-harness.test.sh`; shellcheck on every changed script and test.
  Rollback: the parent commit's `bin/fm-classify-lib.sh` reads each line the command writes (verb, key, wait tag) and folds the same open decisions; the status format, task record and ledger records are unchanged, and the T3 env block only gains a key its `FM_T3CODE_ENV_KEYS` list names, which the previous version already removes on respawn.

- Session 3 (claude-opus-5-5): built item 2.
  Tried first: refusing any second report on an answered alert; it broke a heartbeat review reporting several tasks and a later escalation in the same wake, so the refusal now applies only to an alert answered under an earlier grant.
  Tried first: checking the owner process's liveness in `cover`; it failed where the branch's shell cannot inspect the host, so binding checks the generation only.
  Checks run once each on the final code: `tests/fm-wake-report-before-ack.test.sh` (new, 7/7), `tests/fm-pi-branch-extension.test.sh` (new case for the Pi path), `tests/fm-supervision-host-drain.test.sh`, `tests/fm-wake-queue.test.sh`, `tests/fm-inactive-reconcile.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-supervision-host.test.sh`, `tests/fm-supervision-host-park.test.sh`, `tests/fm-branch-supervision.test.sh`; `bin/fm-lint.sh` on every changed script and test.
  Rollback (proof script and output kept in the task data folder): the previous version drains, acknowledges, reports with the new turn record, lists the store, and releases and republishes a grant with `.branch-eligible-row-tasks` and `.wake-row-outcomes` present; back on this version a stale index line is pruned by the next acknowledgement and a stale task record is replaced on publish.
  `tests/fm-supervision-host-park.test.sh` once timed out waiting 60s for a host to stop while four suites and other agents' runs shared the machine; run alone it passed 20/20.
  `bin/fm-doc-audience-check.sh` flags only `PROGRESS.md` (these notes), which is unclassified by design until the build ends.

- Session 4 (claude-opus-5-5): fixed quick-check gaps G1-G6 on item 1 (G4 needed the decision-fold change above), then built item 3.
  Tried first: dropping a reservation with no saved outcome at resolution time; replaced by keeping it (see the item 3 decision) after tracing the race with a report mid-save.
  The Pi replay case first failed only because the test fixture rewrites the queue row on every dispatch; dispatching the same wake twice fixed the fixture, not the code.
  Each new host and Pi replay case was run once with its code change removed and failed, so neither is vacuous.
  Checks run once each on the final code: `tests/fm-wake-report-replay.test.sh` (new, 6/6), `tests/fm-wake-report-before-ack.test.sh`, `tests/fm-supervision-host.test.sh` (new replay case), `tests/fm-supervision-host-drain.test.sh`, `tests/fm-supervision-host-park.test.sh`, `tests/fm-pi-branch-extension.test.sh` (new replay case), `tests/fm-wake-queue.test.sh`, `tests/fm-branch-supervision.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-inactive-reconcile.test.sh`; for the gaps, `tests/fm-task-status.test.sh` (9/9), `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-classify-decision-key.test.sh`, `tests/fm-wake-drain-open-decisions*.test.sh`, `tests/fm-watch-open-decisions.test.sh`, `tests/fm-pending-reply.test.sh`; `bin/fm-lint.sh` on every changed script and test.
  Old and new paths compared on the same fabricated examples by `compare.sh` in the task data folder (`s4/compare.out`); the table is for the pull request description.
  Tokens were not measured: no real engine ran, so the comparison gives calls, bytes and time only.

- Session 5 (claude-opus-5-5): fixed review round 1, R1.1-R1.15 in order (decisions above).
  Each code fix (R1.1-R1.9) got a test that was run once with the fix removed and failed, so none is vacuous.
  Tried first for R1.4: a grant token over the row list as well as its task record; a partial acknowledgement shrinks the row list, so re-running the same acknowledgement after reporting the rest was refused. The token now covers the row-task record only.
  Tried first for R1.4: passing the re-read bound rows to awk with `-v`; BSD awk refuses a newline in a `-v` value, so they go through a scratch file.
  Tried first for R1.14: asserting that a wrong recovery generation keeps the alert; by design it consumes a reported row by sequence and only leaves the recovery episode pending, so the test asserts that.
  Rollback for the records this round changes: the version before never reads `.wake-row-outcomes` (so the new action lines are inert to it), reads a `[closes=own]` completion as `done`, refuses an acknowledgement carrying `--grant` as a usage error that consumes nothing (the next drain prints its own command), and a brief's plain-append fallback line is a line it always read.
  Checks run once each on the final code: `tests/fm-wake-report-before-ack.test.sh` (12/12), `tests/fm-wake-report-replay.test.sh` (8/8), `tests/fm-task-status.test.sh` (12/12), `tests/fm-classify-decision-key.test.sh`, `tests/fm-brief.test.sh` (54/54), `tests/fm-pi-branch-extension.test.sh` (57/57), `tests/fm-supervision-host-drain.test.sh` (18/18), `tests/fm-supervision-host.test.sh` (30/30), `tests/fm-supervision-host-park.test.sh` (20/20), `tests/fm-teardown.test.sh` (178/178), `tests/fm-wake-queue.test.sh` (90/90), `tests/fm-inactive-reconcile.test.sh`, `tests/fm-branch-supervision.test.sh`, `tests/fm-wake-drain-outcome-backstop.test.sh`, `tests/fm-approval-failover.test.sh`, `tests/fm-send-resolve-key.test.sh`, `tests/fm-control-relaunch.test.sh` (133/133), `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-wake-drain-open-decisions*.test.sh`, `tests/fm-watch-open-decisions.test.sh`; `bin/fm-lint.sh` on every changed script and test.
  The comparison was rerun on the final code (`s5/compare.out`); the status command now costs about 130 ms per call, up from about 50, because it takes the task record's lock.

- Session 6 (claude-opus-5-5): fixed the review round 1 fix check, F1.2 and F1.4 in order (decisions above).
  Each new test case was run once with its fix removed and failed (the replay case's interrupted-first order; the no-grant acknowledgement exited 0).
  Checks run once each on the final code: `tests/fm-wake-report-replay.test.sh` (9/9), `tests/fm-wake-report-before-ack.test.sh` (12/12), `tests/fm-wake-queue.test.sh` (90/90), `tests/fm-wake-drain-outcome-backstop.test.sh` (18/18), `tests/fm-inactive-reconcile.test.sh` (60/60), `tests/fm-supervision-host-drain.test.sh` (18/18), `tests/fm-supervision-host.test.sh` (30/30), `tests/fm-branch-supervision.test.sh` (38/38), `tests/fm-pi-branch-extension.test.sh` (57/57); `bin/fm-lint.sh` on every changed script and test.
  The Pi suite first failed one case only because its harness rebuilt the branch acknowledgement without the grant; it now passes the printed grant.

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

## Review round 1

- [x] R1.1. critical: `bin/fm-teardown.sh:4359` — Both branch paths can lose an alert during ordinary cleanup without even reaching acknowledgement. The prompt explicitly puts teardown before reporting (`bin/fm-branch-prompt.sh:87`); successful teardown prunes that task’s signal/stale rows unconditionally (`bin/fm-wake-lib.sh:3238`). The following report then cannot bind the removed alert (`bin/fm-wake-grant.sh:167,200`), so a worker following the documented sequence can finish cleanup and leave neither the wake nor its verdict.
- [x] R1.2. critical: `bin/fm-wake-lib.sh:3364` — Replay can silently bind the wrong verdict. After an interrupted reservation for one alert, a later verdict for a different alert on the same task with the same ordinary summary is also after the first reservation’s store floor. The recovery scan matches only task, summary checksum and floor, not the save attempt, verdict or covered rows. The second report can therefore bind both alerts even if it named only its own, and the first disappears on acknowledgement. The two-alert replay test uses different summaries and never exercises the ambiguity.
- [x] R1.3. critical: `bin/fm-wake-grant.sh:208` — When a heartbeat or away check makes a grant unscoped, explicit row selection no longer requires the named task to match the row’s recorded owner. A whole-fleet turn may report on several tasks, but that should not allow one task’s verdict to clear a different task’s alert. Both the shell wrapper and Pi tool use this selector; the negative task-ownership test covers only a scoped grant.
- [x] R1.4. critical: `bin/fm-wake-drain.sh:1043` — A branch ack is not tied to a grant or turn, and after dropping the queue lock it only checks that some eligible-row list exists. It then deletes by the sequence numbers collected before dropping the lock (`:1016,1031,1060`), without intersecting them again with the live grant and the full row identity. A replaced grant is not refused; if a sequence is reused during the gap after removal of the old row, this can delete the replacement alert without a report. The watcher recovery generation does not identify the branch grant.
- [x] R1.5. `bin/fm-branch-prompt.sh:87` — An interruption after an action but before the report tool starts reserving rows looks like an ordinary untouched wake. A steer is one example: the next branch sees neither `REPORTED` nor `UNCERTAIN REPORT`, because the only uncertainty evidence is written by the report helper after the action (`bin/fm-wake-grant.sh:324`). Replay therefore has no reason to reconcile first and can repeat an already-issued steer. The replay tests start at the reservation step and do not prove action recovery.
- [x] R1.6. `bin/fm-brief.sh:572` — Moving a home back strands workers already using the new brief: it points to an absolute command in the home’s code checkout, and rollback removes that command (`bin/fm-version.sh:46`, `:77`). The fallback diagnostic in the new command cannot run when the command is gone. The old-brief test exercises old brief → new readers, not new brief still running → prior checkout. Disk-format compatibility alone does not cover this case.
- [x] R1.7. `bin/fm-classify-lib.sh:1641` — The forced rebuild applies the changed terminal rule to old history. A retained ship/scout log containing a supervisor key followed by a pre-upgrade `done` or `failed` with no separate resolution was closed under v9 and becomes open under v10 (`:1205,1289`). The new test verifies the intended behavior for a *new* terminal event, not that an upgrade preserves prior settlements.
- [x] R1.8. `bin/fm-task-status.sh:215` — An honest worker cannot record that an ordinary pause cleared using the command the new brief prescribes. The brief directs workers to write `resolved` after a wait (`bin/fm-brief.sh:897,1002`), but `paused` does not open a decision (`bin/fm-classify-lib.sh:1179`), so the command refuses. A coincident open keyless blocker makes the same call resolve that blocker instead. Give ordinary wait completion a distinct status instruction.
- [x] R1.9. `bin/fm-task-status.sh:242` — The generation and open-key checks are not atomic with the append (`:189–215`). If an in-flight write crosses a relaunch it can append after its launch was replaced; if a decision opens after a `done` check but before the write, the terminal fold clears it. The new negative tests change the launch or open set before invoking the command and do not exercise that window.
- [x] R1.10. Quick check, item 2: The named shell test never invokes Pi’s `fm_branch_report`; the separate Pi test shows the single-alert ordering, but not the two-alert or failure cases.
- [x] R1.11. Quick check, item 2: The shell success case checks that acknowledgement clears the row after the report returns, but does not verify that the expected verdict is in the durable store and bound to that exact alert before acknowledgement.
- [x] R1.12. Quick check, item 2: The stale-grant case rejects the report and `cover`, but never attempts acknowledgement using the stale grant.
- [x] R1.13. Quick check, item 2: The test covers a store append failure, not a failure after the verdict is saved but before it is bound to the alert.
- [x] R1.14. Quick check, item 2: The test uses a valid claim, actor, turn, and recovery token; it does not show that the existing claim, lease, actor, turn, and recovery checks still reject invalid attempts.
- [x] R1.15. Quick check, item 2: The main case checks ordinary drain and acknowledgement, but not `BRANCH OUTCOMES` output, escalation delivery, or that silent routine outcomes stay silent.

## Review round 1 fix check

- [x] F1.2. `bin/fm-wake-lib.sh:3364` — Replay can silently bind the wrong verdict. After an interrupted reservation for one alert, a later verdict for a different alert on the same task with the same ordinary summary is also after the first reservation’s store floor. The recovery scan matches only task, summary checksum and floor, not the save attempt, verdict or covered rows. The second report can therefore bind both alerts even if it named only its own, and the first disappears on acknowledgement. The two-alert replay test uses different summaries and never exercises the ambiguity. (not fixed: A follow-up verdict on an already-bound alert reserves no rows, so it skips the collision check and can still be replay-bound to a different alert with the same task and summary.)
- [x] F1.4. `bin/fm-wake-drain.sh:1043` — A branch ack is not tied to a grant or turn, and after dropping the queue lock it only checks that some eligible-row list exists. It then deletes by the sequence numbers collected before dropping the lock (`:1016,1031,1060`), without intersecting them again with the live grant and the full row identity. A replaced grant is not refused; if a sequence is reused during the gap after removal of the old row, this can delete the replacement alert without a report. The watcher recovery generation does not identify the branch grant. (not fixed: Whole-row revalidation closes the sequence-reuse race, but a tokenless branch acknowledgement still adopts the current grant and cannot reject a grant replaced before it starts.)

## Last good commit

1a2d978d (session 6) - every Done-when item, every review round 1 finding and both fix-check findings pass; this notes commit follows it.
