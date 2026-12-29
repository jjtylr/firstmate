# ripplez #1626: resume on the right branch with shorter plans

Spec: https://github.com/jjtylr/ripplez/issues/1626 (each session reads the copy in its own instructions, together with these notes).
Branch `fm/ripplez-1626-resume-branch`, cut from main at 99ff0aa3.
These notes replace an earlier build's notes that main still carried in this file.

## What happens today

- `bin/fm-brief.sh` writes `brief.md` once, with Setup saying "detached HEAD on a clean default branch" and "create your branch".
- `bin/fm-spawn.sh` (about 5166-5290) renders `launch-brief.md` from it at every launch and relaunch, then adds open gaps and the one progress note.
- So every later session is told to create the branch, and its note says to continue on it.
- The `# Spec build` section (`fm_session_runner_brief_section`) gives planning, item and review rules to every session, whatever its job.

## Plan

### 1. Start each session from the state of its branch

- Approach: decide at render time in `bin/fm-spawn.sh`, through new functions in `bin/fm-session-runner-lib.sh`; `brief.md` and the scaffold's Setup text stay as they are.
  Reason: only the launch can see the worktree, an older task's brief gets the fix on its next relaunch, and the version before can still render every brief.
- Applies only when `fm_session_runner_mode` says `planned` or `legacy`; one-session builds, climbs, ordinary ships and scouts render byte for byte as before.
- Start state, read from the recorded worktree and branch without changing either:
  - `create`: a first launch; or a relaunch whose HEAD is detached and clean (untracked files count as dirty), with no commit outside every branch, no local or origin branch of the task's name, no merge or rebase under way, and setup still outstanding: a planning session, or a build without planning whose first session is still the last.
    A git read that fails is a stop, never a clean checkout.
    The step tells the worker to check the same facts itself before `git checkout -b`, and to stop as blocked when one fails.
  - `continue`: HEAD is the task's branch, with no merge, rebase or unmerged path.
    The step says the branch exists, never create or switch, uncommitted changes are the last session's work to read and keep, and the checkout may not be clean.
  - `stop`: anything else, naming what was found.
    The step says to change nothing (no create, switch, reset, stash or clean), append `blocked`, and wait for an inbox message that settles it.
    Reason for launching a worker that stops, not refusing the launch: the open blocker already holds the run and tells firstmate, and a refusal would remove the relaunch used to repair such a checkout.
- The render replaces the "at a detached HEAD on a clean ..." sentence and the "reate your branch:" step, keeps a `Base branch:` line and the no-mistakes step 2, and when it finds no such step in an older brief it adds the block at the top of Setup (or a Setup of its own before the spec build section), saying it replaces any other create instruction.
- Session job: `FM_SPAWN_SESSION_ROLE` when the runner relaunches, else the run record's phase, else plan.
  The runner also hands over the item in a new `FM_SPAWN_SESSION_ITEM`; a relaunch by hand takes the record's item while it still fails in the committed notes, else the first failing one.
  The progress note decides when it names another item.
- The `# Spec build` section is cut to that job: planning lines only in a plan session, the one-item lines only in a build session, the findings line (naming `review-<round>.md`) only in a review session.
  Known generated lines are matched by their opening words, old and new wording; any other line, such as a hand edit, is kept.
  The marker, forced line, notes binding and headings stay, because the runner reads its mode from `launch-brief.md`.
- A plan session on an existing branch is told the notes may be missing, unfinished or another build's, and never to take the plan as complete without checking it.
- Test: `tests/fm-control-relaunch.test.sh`, `test_session_build_starts_from_its_branch_state` and `test_an_older_session_build_keeps_its_instructions`, reading the whole rendered brief with its note: interrupted just before and just after branch creation, then an item and a review session with dirty files; a wrong branch, a detached HEAD with the branch present, own commits on a detached HEAD, and a merge under way, each stopping with HEAD, refs and `git status` unchanged; and an older brief that keeps its inbox, gap, hold line, current spec and latest note.
  `tests/fm-session-runner.test.sh` gets the item hand-over; a first launch is checked in `tests/fm-builder-skills.test.sh`, which already spawns a spec build.
- Risk: none

### 2. Plan briefly, and let the current spec win

- Approach: reword the planning line in the scaffold and the plan-session render.
  The plan is for a session that reads the current spec and the notes together: do not copy the spec, name an example by section and item ("Done when 1", "Failure row 1"), and write approach, technical decisions with reasons, proof, risks, rulings and changed assumptions once each.
  The `### <n>.` entries, the `## Done when` checklist, `Test:`, `Risk:` and the conditional `Size:` and `Model:` lines keep their format; the parser is not changed.
- The scaffold keeps the opening words "Your first session only plans" and the Notes line that one-session builds also read, so those builds see no change.
- Item and review sessions are told: read the spec above and the plan entry together, the spec wins, revise the entry and its `Test:` before building when they differ, record the changed assumption, and stop with `needs-decision` when the spec does not settle it.
- The launch makes a changed spec visible: when this session's copy differs from the task's lowest-numbered copy in `data/<id>/spec/`, the section says so and gives both paths to compare.
  Reason for whole copies, not item hashes: a changed example can sit outside Done when, where the item hash does not look.
  Reason for the first copy, not a new "planned from" record: no new record for the version before to read, and the only cost is a notice that stays after the entry was revised.
- Test: `tests/fm-control-relaunch.test.sh`, new `test_a_changed_spec_never_loses_to_the_plan`, with a made-up usage spec whose item 1 and a second section's item 1 both exist: after planning, the review link goes from unknown to verified, and the next brief holds the new words, not the old, plus the notice and both paths; with no change there is no notice.
  `tests/fm-session-runner.test.sh`, new `test_a_concise_plan_is_accepted_and_a_missing_test_is_caught`: a short plan with section-and-item references moves to building, and the same plan without one `Test:` line is planned again.
- Proof outside the suite: one headless builder run on that rendered brief in a throwaway home and repository, which must update the proof to count the review linked to both build and spec once, or stop before building; the transcript goes in the task's data folder, not here.
- Risk: none

### Both items

- Docs that must match: headers of `bin/fm-session-runner-lib.sh`, `bin/fm-spawn.sh` and `bin/fm-brief.sh`, and `docs/configuration.md` "Session-by-session builds".
- The pull request shows before and after text and bytes for a plan, item and review session, notes included, rendered by 99ff0aa3 and by this branch from the same fixture.
- Run once each, one file at a time: `fm-control-relaunch`, `fm-session-runner`, `fm-brief`, `fm-builder-skills`, `fm-session-runner-climb`; lint only the files the home's lint list prints, and `bin/fm-doc-audience-check.sh` for the docs.
- Size: about 200 lines of code, 300 of tests, 30 of docs.
- To name in the pull request, not fix: a climb's delivery session has the same create-and-continue conflict.
  An inherited, fully ticked root `PROGRESS.md` was listed here too; review round 1 made it part of this change.

## Done when

- [x] 1. Start each session from the state of its branch
- [x] 2. Plan briefly, and let the current spec win

## Session log

### Item 1

- The code: `fm_session_runner_start_state`, `fm_session_runner_setup_outstanding`, `fm_session_runner_open_item`, `fm_session_runner_start_render` and `fm_session_runner_job_cut` in `bin/fm-session-runner-lib.sh`, called where `bin/fm-spawn.sh` renders the launch brief.
- A review session is given `review-<round>.md` by the record's round, not by its item, because later review sessions are handed an item such as `R1.2`.
- The quick-check gaps line stays in review sessions too, so an open gap is never hidden.
- For item 2: `fm_session_runner_job_cut` matches lines by their opening words, so a reworded planning line must keep its opening or be added there.
- Tried and dropped: passing the new Setup text to awk with `-v`, which macOS awk refuses when it holds a newline; it goes through the environment.
- `bin/fm-doc-audience-check.sh` reports the root `PROGRESS.md` as unclassified; main at 99ff0aa3 carries that file too.
- Passed: the new tests, and `fm-session-runner`, `fm-session-runner-climb`, `fm-brief` and `fm-builder-skills` whole.
  `fm-control-relaunch`: every test but six passes.
  Those six are the `test_rex_...` relaunch tests, which stop because no Rex server can be reached here; they fail the same way on 99ff0aa3.
  `test_prepublication_failure_keeps_concurrent_durable_metadata` failed once with other tests running beside it and passed alone; it also failed once on 99ff0aa3, so it depends on timing.
- Lint: the ten files the home's list prints.
  Left in `tests/fm-control-relaunch.test.sh` are two SC2031 notes (`control_pid=$!`, `holder=$!`) that 99ff0aa3 has too.
  `bin/fm-spawn.sh` hit the linter's memory ceiling, so its cross-file codes (SC1091, SC2034, SC2153, SC2329) were not checked.
- Last good commit: the one that ticks item 1.

### Item 2

- The code: `FM_SR_PLAN_LINE` is the one planning rule, written by the scaffold; `fm_session_runner_job_cut` gives it to a planning session in place of the old generated line, and puts the "spec wins" rule and the changed-spec line right under the section's opening line.
  Reason for that place: a planned build is recognised by that exact line, so every such brief has it.
- `fm_spec_snapshot_first` in `bin/fm-spec-snapshot-lib.sh` prints the first copy; `bin/fm-spawn.sh` compares it with this session's.
- The changed-spec line reaches planning and review sessions too, not only item sessions.
- The first copy can come from an earlier, refused launch; the only effect is a line saying the spec changed when the plan already has the new words.
- Proof outside the suite: one headless builder on the rendered brief, in a throwaway repository whose plan said the review's spec link was unknown.
  It revised the plan entry and its test first, then made a review with a verified build link and a verified spec link count once (2 before, 1 after), and recorded the changed assumption.
- Item 1's quick check found its tests too thin, so they now also cover: the three checks before creation, the three stops while setup is outstanding, the brief's own create command run and then interrupted, a named item that still fails, a note naming another item, kept edits and no plan-only words in item and review sessions, and an edited spec in an older brief.
- Passed: `fm-control-relaunch`, `fm-session-runner`, `fm-session-runner-climb`, `fm-session-runner-judged`, `fm-brief` and `fm-builder-skills`, in parts.
  `test_prepublication_failure_keeps_concurrent_durable_metadata` failed once with other tests beside it and passed alone, as under item 1.
  The Rex relaunch tests passed this time.
- Lint: the same files and the same leftovers as item 1.
- Last good commit: the one that ticks item 2.

## Quick-check gaps

No gap was listed in the session's instructions; the five findings of item 1's quick check are answered by the tests named under item 2.

## Review round 1

- [x] R1.1. Tell this build's plan from inherited notes

- The code: `_fm_sr_notes_inherited` in `bin/fm-session-runner-lib.sh`; while planning, notes that no commit of this build's own has changed are another build's.
  The pass, the session's close, the pause check and the architect's question then read none of their items, and the next session plans.
- Decision: ask git which commits touched the notes, not a new record or a mark in the file, so the version before has nothing new to read and the earlier notes stay untouched.
- Decision: two such sessions in a row stop the build, by the existing limit on planning sessions.
- A base branch that cannot be read keeps the old reading.
- Test: `test_inherited_notes_keep_the_build_planning` in `tests/fm-session-runner.test.sh`.
- Passed after the fix, whole, one at a time, on Stojack: `fm-session-runner`, `fm-session-runner-climb`, `fm-session-runner-judged` and `fm-control-relaunch`.
  The last first stopped at its first test, because the copy sent there has no git history; it passed once the scratch copy had a commit.
- Lint: the 11 files the home's list prints, with the same leftovers as item 1.
- Last good commit: the one that ticks R1.1.
