# ripplez #1025 - give each build one set of instructions

Spec: jjtylr/ripplez#1025, built session by session (plan, then one item per session) on claude-opus-5-5 medium.

## Background, read once

What breaks today, traced through the code:

- `bin/fm-brief.sh --session-by-session` writes the `# Spec build` section with the forced line `This build runs session by session.` (`FM_SESSION_RUNNER_LINE`) plus the full `## Session by session` part, which tells the builder its first session only plans.
- `bin/fm-spawn.sh` renders `data/<id>/launch-brief.md` and already cuts parts by the spec copy's Build shape (`fm_session_runner_brief_cut`, which today only drops `## Climb build` when the shape is not a climb), but it keeps the forced line and the session part even when the spec says `one session`.
- `fm_session_runner_mode` (`bin/fm-session-runner-lib.sh`) returns `planned` for any brief carrying the spec-build marker plus the forced line, whatever the shape, so a one-session spec is routed to the runner.
- `fm_session_runner_task` then, on the first pass that creates the run record, calls `_fm_sr_stop ... "its brief says this build runs session by session, but the spec's Build shape says one session"` and prints `one-session`: the run record reads `outcome=stopped`, the ledger gets `build.stopped` and opens the wait `fm:run` on `firstmate`.
- The worker was already launched and keeps building as one conversation; nothing ever closes that wait, because `_fm_sr_ledger_resumed` runs only on passes where the run is not stopped, and a stopped run without go-on returns `stopped` before it.
  A brief later rescaffolded without the forced line selects `skip`, whose branch returns before any wait handling at all.
  So the Bridge keeps reporting the build as stopped while it opens its PR.

## Plan

### 1. One plan before launch

Approach: reconcile at the two places that read the brief, the launch render and the runner's mode, and leave every other shape alone.

- Launch render (`fm_session_runner_brief_cut` in `bin/fm-session-runner-lib.sh`, applied by `bin/fm-spawn.sh` to every launch brief): when the shape it is given is `one-session`, also drop the forced line `FM_SESSION_RUNNER_LINE` inside `# Spec build` and the whole `## Session by session` part (plus `## Climb build`, as now).
  The worker then gets one consistent brief: the notes rules, the Done-when checklist, review rounds and the Definition of done, with no "first session only plans" instruction.
  Decision: correct the rendered launch brief, never the task's own `brief.md`, because spawn already treats `brief.md` as the source and never rewrites it, and a relaunch must re-render the same way.
  Decision: do it at spawn, not in `fm-brief.sh`, because the scaffold runs before the spec is known (the spec copy is read at launch); `fm-brief.sh` keeps writing the same section.
- Runner mode (`fm_session_runner_mode`): a brief with the spec-build marker and the forced line whose spec shape is `one-session` returns `skip` (one conversation, items passing still recorded by `_fm_sr_ledger_one_session`), instead of `planned`.
  Decision: this also covers launch briefs saved by the older render (the five failing cases all hold the forced line and a one-session copy), so they read as one conversation without a relaunch.
  Decision: keep the legacy case unchanged - a brief with only the forced line and no spec-build marker still gets the one-session stop - because the spec keeps "supported legacy jobs" working and that is their documented behaviour; the stop code in `fm_session_runner_task` stays for them.
  Decision: shapes other than `one-session` (session by session, tickets, a climb, unknown text) keep today's routing; only the one contradiction the spec names is reconciled.
- Unsafe to reconcile, held once: a task whose run record shows a session-by-session run under way (record exists, `planned=1`, not the one-session stop, not finished) but whose current spec copy now reads `one-session` is not quietly turned into one conversation.
  The runner keeps routing it by its record as `planned`, so its normal spec checks (`_fm_sr_spec_copy`: spec-shape, spec-items, spec-read, spec-label) raise their one keyed decision as today.
  Decision: no new hold key is added when an existing check already holds once with a precise reason; the build session confirms by test that the spec-shape decision fires and the reconciliation does not bypass it.
  `bin/fm-spawn.sh`'s own snapshot check against the baseline (`fm_spec_snapshot_start`) also still refuses a relaunch whose spec changed shape, before any render.
- A missing or changed spec: unchanged paths - spawn still refuses a spec build naming no spec, a pasted spec, and a copy that fails `fm_spec_snapshot_start`; the reconciliation reads only the copy that passed those checks.
- Model of the single worker: `bin/fm-spawn.sh` already picks the build role when `BRIEF_SHAPE` is not session-by-session, so the one worker starts on the build model with no planning session; confirm in the test, change nothing.
- Docs: rewrite the `docs/configuration.md` "Session-by-session builds" sentence "A brief forced session by session against a spec that says `one session` ... stops the run before its first session ends" to the new behaviour (spec build: launched as one conversation with the session part cut; legacy forced-only brief: still stops), and the `--session-by-session` paragraph above it; update the lib header comment for `fm_session_runner_mode` and `fm_session_runner_brief_cut`, and `bin/fm-brief.sh`'s `--session-by-session` help line.
- Run `bin/fm-lint.sh` and `bin/fm-doc-audience-check.sh`.

Test: `tests/fm-session-runner.test.sh` `test_spec_build_opt_in` changed so a spec build forced session by session with a one-session Build shape prints `skip`, writes no run record, no wake and no ledger stop, while a legacy forced-only brief with a one-session shape still prints `one-session`; a new case in the same file shows `fm_session_runner_brief_cut one-session` drops the forced line and the `## Session by session` part and keeps `# Spec build`, the notes and the marker, while `session-by-session` and `climb` keep theirs; a new case that a planned run under way whose next spec copy reads one session still holds on the spec-shape decision (no skip).
If `tests/fm-spawn-dispatch-profile.test.sh`'s launch-brief case (around its `## Climb build` assertions) can take a one-session forced brief cheaply, add that the rendered launch brief has no forced line and the first session gets the build role; otherwise the lib-level case covers the render.
Risk: none

### 2. The right wait clears

Approach: a stopped run whose stop is the one-session shape stop, and whose same job has since made confirmed progress, clears its `fm:run` wait in the ledger exactly once; nothing else about the run changes.

- Record the stop precisely: `_fm_sr_stop` also writes `stop_at=<at>` (the same time as the ledger's `build.stopped` and wait records) and the one-session stop passes `stop_kind=shape`.
  For a record written before this (the real cases), the shape stop is recognised by its exact reason text, and its time is read from the task's last `build.stopped` record in `state/fleet-ledger.jsonl`; with neither, nothing clears (fails safe).
- New helper `_fm_sr_ledger_recovered <config> <state> <data> <meta> <id> <now>` in `bin/fm-session-runner-lib.sh`, called by `fm_session_runner_task` on the `skip` path and on the stopped path (before `_fm_sr_ask_settle`), so it runs whichever way the brief now routes.
  It acts only when all hold: the run record exists with `outcome=stopped`, no `go_on`, the stop is the shape stop, the ledger's open-waits record (`state/.<id>.fleet-ledger-waits`) holds `fm:run` on `firstmate`, and `stop_cleared` in the record differs from this stop's `stop_at`.
  Confirmed progress is evidence stamped at or after both the stop time and the launch time of the task's current `spawn_gen` (`_fm_sr_gen_epoch`): a branch tip commit (committer time of the branch tip in the task's worktree, `refs/heads/<branch>`) newer than that bound and different from the tip recorded at the stop, or a `working` or `done` line in the task's status file stamped `[at=]` at or after that bound.
  Decision: bound by the current spawn_gen's launch so a stale worker of an older launch, or an event from before a relaunch, never counts; bound by the stop time so the event that caused the stop never counts.
  Decision: a failed relaunch leaves `spawn_gen` and the tip as they were and writes no `working` line of the job, so it clears nothing; if it did move `spawn_gen`, the bound only gets later.
  On a match it writes `waiting <id> fm:run clear --at <evidence time>` through `_fm_sr_ledger`, then `stop_cleared=<stop_at>` and `recovered_at=<evidence time>` in the run record; the record write is what makes a repeated pass, a restart or a repeated event a no-op, and the ledger's own rule (clearing a wait that is not open writes nothing) is the second guard.
  Decision: a later stop sets a new `stop_at` and opens a new wait, which `stop_cleared` does not match and whose bound is later than any old evidence, so old evidence never clears a newer wait.
  Decision: it clears only `fm:run`, and only on `firstmate`; architect stops, `fm:hold`, status-key decisions and blockers, `fm:pause`, review records and every other wait are left alone, and it never relaunches, starts a session or changes `outcome`, so there is no second builder and the runner still starts nothing.
  Decision: other firstmate stops (failed relaunch, missing notes, model floor) keep needing go-on; only the shape stop, where the job was never broken, clears on progress, because the spec asks about that stop and widening it would weaken real stops.
- Another job: the helper reads only `<id>`'s own record, status file, meta and waits file, so another task's events cannot reach it; the test proves a second task's progress leaves the first's wait open.
- In flight through review: on the skip path `_fm_sr_ledger_one_session` keeps recording items passing, and review rounds record as today; the test shows `build.progress` and `review_started` after the clear with no reopened `fm:run`.
- Docs: `docs/fleet-ledger.md` `fm:run` row's "closes when" gains "or, for a shape stop, the same job's confirmed progress"; `docs/configuration.md` "Session-by-session builds" gets one sentence; the lib header's FLEET LEDGER and STOPS paragraphs name the rule.
- Run `bin/fm-lint.sh` and `bin/fm-doc-audience-check.sh`.

Test: a new case in `tests/fm-session-runner.test.sh` (beside `test_ledger_follows_a_one_conversation_spec_build`), with the ledger on and synthetic fixtures only: replay a recorded shape stop (an old-style run record with the reason text and a `build.stopped` ledger row, and the new-style one with `stop_kind=shape`), then a failed relaunch (`FM_SESSION_RUNNER_CONTROL` stub that fails; spawn_gen unchanged) and a pass - wait still open; then a stale-worker commit timed before the current spawn_gen's launch - still open; then another task's progress - still open; then a new spawn_gen and a commit after it - exactly one `task.waiting` `fm:run` `null` record; then repeated passes and a repeated status line - no further record; then a fresh stop on the same task (new `stop_at`) with only old evidence - the new wait stays open; and an `fm:hold` wait and an open `needs-decision` key on the task stay open throughout, and no relaunch is ever called by the runner.
Risk: data

## Done when

- [x] 1. One plan before launch
- [x] 2. The right wait clears

## Item 1, as built

- `fm_session_runner_brief_cut one-session` drops `FM_SESSION_RUNNER_LINE` and the `## Session by session` part inside `# Spec build` (and the climb part, as before); a forced line outside that section is left alone.
- `fm_session_runner_mode` returns `skip` for any brief with the spec-build marker whose spec shape is `one-session`, forced or not; a legacy forced-only brief still returns `legacy` and gets the one-session stop.
- `fm_session_runner_task` keeps a run already under way on its route: when the mode is that `skip`, the run record says `planned=1`, and its stop reason is not the shape stop, it routes as `planned`, so the spec checks hold once on `spec-shape`.
  Decision: a record stopped by the shape stop (the real cases) is not "under way", so it reads as one conversation; item 2 then clears its wait.
- The shape stop's reason is now the constant `FM_SR_SHAPE_STOP_REASON`, which item 2 reuses to recognise old records.
- Spawn's role pick (`spawn_ledger_model_opts`) was already `build` for a one-session shape; unchanged.
- Docs: `docs/configuration.md` "Session-by-session builds", `bin/fm-brief.sh` and `bin/fm-spawn.sh` headers, and the lib's OPT-IN and mode comments.
- Tests (passing): `tests/fm-session-runner.test.sh` `test_spec_build_opt_in` (forced spec build against one session -> `skip`, no record, wake or session; legacy forced-only -> `one-session`), new `test_one_session_spec_gives_one_set_of_instructions` and `test_run_under_way_keeps_its_checks_when_the_spec_says_one_session`; `test_spec_stop_cases`, `test_ledger_follows_a_one_conversation_spec_build`, `test_brief_flag` and `test_only_opted_in_local_ship_builds` re-run and pass; `tests/fm-spawn-dispatch-profile.test.sh` `test_spec_build_launch_takes_one_fresh_copy_of_its_spec` gained a one-session forced case on the real launch render.
- Tried and failed: a first under-way test named its spec copy `one.md`; copies must be numbered (`099.md`) or the runner falls back to the brief.

## Item 2, as built

- `_fm_sr_stop` records `stop_at=<at>`, the time its `build.stopped` row and `fm:run` wait carry; the Build shape stop also sets `stop_kind=shape`.
- New `_fm_sr_ledger_recovered` in `bin/fm-session-runner-lib.sh`, called on the `skip` path (the real cases, whose brief now reads as one conversation) and on the stopped path before `_fm_sr_ask_settle` (a legacy forced-only brief).
  It clears `fm:run` only when the run is stopped with no go-on, the wait is open on `firstmate`, the stop is the shape stop (`stop_kind=shape`, or an empty kind with the exact `FM_SR_SHAPE_STOP_REASON`), and `stop_cleared` is not already this stop's time.
  The stop's time is `stop_at`, else the task's last `build.stopped` ledger row with that reason; with neither, or no launch time in `spawn_gen`, nothing clears.
  Confirmed progress: replaced in review round 1, below.
  It writes `waiting <id> fm:run clear --at <evidence time>`, then `stop_cleared=<stop time>` and `recovered_at=<evidence time>`, but only once the ledger's waits file no longer holds `fm:run`, so a failed ledger write is retried next pass.
  Decision: the run record stays `outcome=stopped` and nothing is relaunched, so no second builder; other firstmate stops (failed relaunch, missing notes, model floor) and architect stops are untouched.
  Decision: skipped the plan's "tip differs from the tip at the stop" check; the committer time after the stop already excludes the stop's own tip.
- Docs: `docs/configuration.md` "Session-by-session builds" (one sentence), `docs/fleet-ledger.md` `fm:run` row, lib header FLEET LEDGER paragraph.
- Test (passing): `tests/fm-session-runner.test.sh` `test_shape_stop_wait_clears_once_the_same_job_recovers`, synthetic fixtures only: an old-style recorded shape stop, a failed relaunch, a stale worker's commit and status line before the current launch, another task's progress, then the recovered job's commit (one clear, timed by it); repeated passes, status lines, a checklist commit and a done line add nothing and never reopen it; an `fm:hold` wait, a `needs-decision` key and the other task's `fm:run` stay open; the runner makes no relaunch; then a legacy brief's real shape stop clears once on progress, a newer shape stop is not cleared by older progress but is by its own, and a real firstmate stop is never cleared by progress.
  Confirmed it fails with the helper disabled.
  Re-ran and passing: `test_ledger_follows_a_one_conversation_spec_build`, `test_spec_build_opt_in`, `test_run_under_way_keeps_its_checks_when_the_spec_says_one_session`, `test_failed_relaunch_stops`, `test_firstmates_stops_stay_with_firstmate`, `test_ledger_records_phases_progress_step_up_and_stop`.
- Tried and failed: asserting a status-line decision from `state/.<id>.fleet-ledger-waits`; those waits are folded from status lines, so the test reads them from the ledger's `task.waiting` rows.

## Review round 1

- [x] R1.1. A late old-worker write cleared a newer wait
  Recovery now needs a turn the current worker generation finished after the stop: the busy record's generation matches both the armed one and the task record's `busy_gen`, its source is the task's own harness, and its event is a normal turn end.
  Work (a commit or a `working` or `done` line) dated between the stop, or the current launch when later, and that turn's end is still required, but proves nothing by itself; `--at` and `recovered_at` are the turn's end.
  Decision: no new record or status format; when no such record exists (a harness that records no turns, a mismatch, a failed turn) the wait stays open.
  Decision: the wait clears at a turn's end, not mid-turn, because the busy record holds no earlier proof of work by that generation.
  Superseded in part by round 2: work is now a commit recorded under the current launch, and status lines no longer count.
  Test: `test_late_old_worker_writes_never_clear_a_newer_wait`, seen failing on the old code first; `test_shape_stop_wait_clears_once_the_same_job_recovers` now supplies turn records.

## Review round 2

- [x] R2.1. A replacement's turn vouched for an old worker's late write
  Every pane launch exports its `spawn_gen` as `FIRSTMATE_WORKER_GEN` beside the git hooks setting it already carried; firstmate's `post-commit` hook appends `<gen> <committer epoch> <commit>` to `state/<id>.git-hooks/fm-worker-commits`.
  Recovery needs such a record under the current `spawn_gen`, on the task's branch, between the stop (or launch) and the end of a turn that worker finished.
  Decision: an environment value, because a leftover process of an earlier launch keeps its own even after a relaunch replaces the hooks directory; the file lives in that directory, so relaunch and teardown already clear it.
  Decision: status lines no longer count, since their format names no writer.
  The wait stays open for a T3 or Bridge launch, a home that keeps AI trailers without the push guard, a launch from before this change, and a replacement that commits nothing.
  Test: `test_replacement_turn_never_vouches_for_old_worker_writes`, seen failing on the old reader first; `test_launch_preserves_inherited_git_config` checks the launch passes the generation.
- [x] R2.2. An interrupted Command Code run counted as a finished turn
  `run-end` is off the accepted list, so a Command Code job leaves the wait open.
  Test: `test_interrupted_command_code_run_leaves_the_wait_open`, seen failing first.

## Sessions

- Session 1 (plan): read the spec and traced `bin/fm-brief.sh`, `bin/fm-spawn.sh`'s launch render, `fm_session_runner_mode`, the one-session stop, `_fm_sr_stop`, `_fm_sr_ledger_resumed` and `bin/fm-fleet-ledger.sh`'s waits; wrote this plan; built nothing.
- Session 2 (item 1, claude-opus-5-5): built and tested item 1 as above.
- Session 3 (item 2, claude-opus-5-5): built and tested item 2 as above.
  `bin/fm-lint.sh --fast` passes on the five changed shell files; the whole-repo lint was stopped part way on firstmate's instruction.
  `bin/fm-doc-audience-check.sh` fails on the unclassified `PROGRESS.md` that `main` already carries.
