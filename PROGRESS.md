# Progress: separate notes for each build

## Done when

- [x] 1. Resume the right work
- [x] 2. Merge without a notes conflict

## Plan

### 1. Resume the right work

Risk: data

Start with the reader, with no production writer or activation in this session.
Use a single notes-path resolver in `bin/fm-session-runner-lib.sh` for the task's original `data/<id>/brief.md`, not the mutable launch brief, a spec snapshot, a branch-name guess, the latest config, or a search of the Git tree.
The new binding is a generated `Progress notes:` field in the scaffold's `# Spec build` section, with a path of the form `.firstmate-progress/<opaque-build-id>.md`.
This binds the notes to one dispatch of one spec, including a spec supplied inline, without publishing the spec, task, project or home identifiers in the filename.
Validate the field in its generated section and the complete relative path against a strict lowercase token grammar; reject duplicate or invalid bindings rather than silently reading root notes.
An old scaffold with no binding reads root `PROGRESS.md` exactly as before.
A scoped binding whose file does not exist at the selected commit is missing notes, never a reason to read root notes or any other build's file.
Treat the binding as immutable for the task, including before its first notes commit and after config rollback.

Resolve the path once per runner operation and pass it explicitly to the Git readers; preserve the root default for existing helper callers and fixtures where no task context is available.
Trace `_fm_sr_progress_at`, `fm_session_runner_items_at`, and `fm_session_runner_history`, including their path-limited history since session base, checklist time, and base/parent reads used to detect reopened items.
Carry the path into session close/report, architect stop summaries, next-item/model selection, `_fm_sr_job_done`, the main task pass (plan, item and review checklist), the detached `check` command (plan Test line, using the supplied tip), and quick-check gap closure.
Read the actual current item's record and Test line before deciding what resumes or what evidence to reuse.
Do not change spec snapshot adjudication, accounting, review limits, check dispatch or the merge gate.
For scoped notes read regular committed file blobs only; a dirty copy, another file arriving through main, or a missing/non-file entry cannot supply proof.

Extend `tests/fm-session-runner.test.sh` with isolated homes and fixture Git repos using the real runner and manually bound scaffold records, with fixture doubles only for external effects such as relaunch and review.
Use the existing runner test seams and exercise the executable for the detached check path; do not start a watcher, live backend, or Bridge.
Prove an unbound legacy build still resumes its committed root notes even with a stale working copy and a scoped record on its branch.
Start two scoped builds from a base carrying a believable root checklist and an unrelated scoped note; neither may read those as its own before committing its notes.
Give both the same item numbers and different plan Test lines and completion sets; interrupt and relaunch both, with a main update that modifies root notes and carries another scoped record.
Assert the next item and plan, check prompt and attribution, review/fix and quick-check gap ticks, passed and reopened history and checklist time per build, including one genuine reopen and foreign reopens that do not count.
Include an invalid-binding case that cannot fall back to the root; preserve the existing uncommitted-notes test.
Verify the resolved path stays the same when the future config file is absent or removed and that an in-flight legacy build stays on root when it is present.

Test: `bin/fm-test-run.sh tests/fm-session-runner.test.sh`; preserve the targeted reader proof and command output for the delivery description.

### 2. Merge without a notes conflict

Risk: data

Add the writer after the committed reader proof.
`bin/fm-brief.sh` chooses the binding only when scaffolding a fresh spec build and the exact project name is a line in this home's `config/spec-progress-projects`.
Use the same project-name convention as spawn and its delivery registry; no wildcard, repo-name substring, project aliases, parent/root-home fallback or inherited configuration.
Check an opted-in scaffold describes the actual project at first spawn, before launch; don't select again on relaunch or move an existing task onto the new path.
Generate a new opaque identifier per scaffold, not a slug from branch or issue text, so reused branch prefixes, IDs and unrelated specs cannot select the same note.
Keep the binding and worker instructions together in the original scaffold so making a new spec snapshot or launch brief cannot allocate a different file.
Never seed new notes by copying root notes, edit root notes from a scoped build, migrate old files, or transfer evidence between tasks.
Maintain the current flow for unconfigured homes, other projects, legacy tasks and ordinary ships; check both session-by-session and one-session spec build scaffolds.

Have `fm_session_runner_brief_section` render the actual path everywhere it instructs a worker to write notes (setup, normal item, climb shape, gaps and review rounds).
Use the same resolver for the runner's resume and review handoffs, its missing-file diagnostics, `fm-standing-lib.sh` gap instructions on launch (via the existing spawn integration), and `fm-fix-check-lib.sh` failure/retry text, including one-session review handoff.
The fix check reviews the existing base-to-forge-head diff with a fresh reviewer and binds its verdict to that head; change only the location instructions, not the diff or evidence policy.
Inspect the brief render and relaunch seams shared by primary harnesses and backends; this is text and commit selection upstream of adapter transport, not a vendor signal test.
Do not exercise Herdr lifecycle commands.

Extend `tests/fm-brief.test.sh` and the runner fixtures for real scaffold output, exact per-home/per-project matching, scoped paths unique across two new builds, correct relaunch/standing/review/fix-check handoff, a legacy build still keeping root and a post-rollback new scaffold getting root while both active scoped builds resume their own notes.
Use the existing `tests/fm-pr-merge.test.sh` fix-check gate fixtures for head-bound proof, or their established seam in the rehearsal; do not add a gate or weaken the final-head requirement.

For the isolated rehearsal, make two branch pairs from the same fixture base using disjoint code changes and overlapping checklist numbers.
Have the real brief and runner guide the scoped pair through initial notes, interrupted/resumed builds, the independent check and review flow, review fixes, and at least one fix-check failure and repair.
Use stand-in forge and relaunch boundaries as needed in fixtures; distinguish deterministic reviewer doubles from independent review evidence.
Save an exact-head evidence ledger with check counts and verdicts, review results, commit IDs, and what the gate refuses.
Merge the scoped pair into separate copies of the fixture main in both orders without updating either checked branch unnecessarily; both records must be byte-identical to their respective tips and the seeded root byte-identical to the base.
Also move main into an active test branch to confirm the selection survives; if a branch head changes, show its old evidence rejected and obtain fresh proof for that head.

Rehearse the legacy comparison with the same changes and both branches writing root notes; show the only conflict and resolve it in the fixture to identify the new head and actual repeat gate.
Measure repeated check execution and gate waiting as separate observed elapsed totals, using explicit start/finish markers, with matching scoped runs and all required first-pass checks intact.
Report the difference in each category separately in the delivery description, including zero if observed; mark fixture times as such, and do not present historical observations or simulated waiting as measured production savings.
Keep raw scratch logs outside the worktree and private tracker context out of all published material.

Document the opt-in in `docs/configuration.md` under Session-by-session builds: add one line containing the exact registered project name to `<home>/config/spec-progress-projects`, after updating the intended home through its existing rollout.
Removing that line stops new scoped scaffolds without changing active bindings or notes.
Do not activate any home in this task; provide the actual trial line privately to firstmate and use a generic placeholder in public text.
Config rollback is the trial stop switch; a code version from before the reader cannot read scoped notes.
Keep the reader commit deployable on its own for a reader-first rollout, and require the previous rollback version to contain that reader before opening the trial to scoped builds.
Do not tell an operator to roll back past the reader with scoped builds active.
Stop activation if an in-flight build loses or inherits progress.

Test: targeted `bin/fm-test-run.sh` for the runner, brief and exercised merge-gate fixture; isolated legacy and scoped merge rehearsal, `bin/fm-doc-audience-check.sh`, and changed-file `bin/fm-lint.sh` before delivery.

## State at reader handoff

Reader implementation and regression fixtures are committed at `e3f760ac`.
The legacy fixture resumed from committed root notes despite dirty edits and a scoped record, and a scoped build missing its own notes stopped instead of reading either of the other notes.
Two scoped fixture builds took main changes that reopened foreign items, but resumed different items and used only their own plan Test lines, check results, ledger timestamps, gap fixes and reopen history after the config was removed.
The round-two review and fix-check retry also passed with legacy and scoped notes.
The standard targeted runner command reached its four-minute bound after the scoped reader test and the preceding cases passed; it did not finish the suite.
The focused invocation of the reader and both fix-check cases completed successfully, as did pinned lint for the changed shell files.

At the reader handoff, no production brief code selected the new path yet.
The previous root notes remain in the base commit `79d1cbf8`.
No live configuration, project checkout or endpoint was changed.

## State at delivery

The writer, handoffs, tests and operator documentation are committed at `b952c533`.
The full brief suite and the focused reader, gap and review/fix cases passed.
Pinned lint passed on the changed scripts, with fast lint on the large spawn script after full analysis reached the local timeout.
The documentation audit reports the already-tracked root notes as unclassified on both the base and the branch; the maintained documentation passed in a temporary index excluding only those task notes.

The isolated replay exercised the real runner, fresh fix-check subprocesses, the real merge gate and local Git merges with fixture forge and reviewer boundaries.
Both scoped merge orders preserved both notes byte for byte and left the root unchanged, with no repeated checks or gate wait from notes.
The legacy comparison conflicted only on `PROGRESS.md`; its resolution changed the branch head, so the merge gate refused the old proof and accepted only after checks and review ran again.
The fixture observed 505 ms of repeat check and review execution and 5,894 ms of repeat gate handling, excluding check execution.
These are local measurements, not production queue time estimates.
No home was enabled.

## Review round 1

- [x] R1.1. Protect active builds from a rollback past the scoped reader
- [x] R1.2. Commit the repeatable merge rehearsal and timings
- [x] R1.3. Report an invalid notes binding only once

The version fixture refused a readerless rollback both before and after opt-out, then rolled back to a reader-capable version with an active binding.
The committed merge rehearsal preserves both notes in both orders and measures only the repeat proof and gate overhead attributable to the root-file conflict.
The runner regression consumes the invalid-binding alert, runs another pass, and verifies there is no duplicate until the binding has been repaired and becomes invalid again.
