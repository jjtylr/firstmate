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
  - `create`: a first launch; or a relaunch whose HEAD is detached and clean (untracked files count as dirty), with no commit outside every branch, no local or origin branch of the task's name, no merge or rebase under way, and a run record that is absent or still in its plan phase.
    The step tells the worker to check the same facts itself before `git checkout -b`, and to stop as blocked when one fails.
  - `continue`: HEAD is the task's branch, with no merge, rebase or unmerged path.
    The step says the branch exists, never create or switch, uncommitted changes are the last session's work to read and keep, and the checkout may not be clean.
  - `stop`: anything else, naming what was found.
    The step says to change nothing (no create, switch, reset, stash or clean), append `blocked`, and wait for an inbox message that settles it.
    Reason for launching a worker that stops, not refusing the launch: the open blocker already holds the run and tells firstmate, and a refusal would remove the relaunch used to repair such a checkout.
- The render replaces the "at a detached HEAD on a clean ..." sentence and the "reate your branch:" step, keeps a `Base branch:` line and the no-mistakes step 2, and when it finds no such step in an older brief it adds the block at the top of Setup, saying it replaces any other create instruction.
- Session job: `FM_SPAWN_SESSION_ROLE` when the runner relaunches, else the run record's phase, else plan.
  The runner also hands over the item in a new `FM_SPAWN_SESSION_ITEM`; a relaunch by hand takes the record's item while it still fails in the committed notes, else the first failing one.
  The progress note decides when it names another item.
- The `# Spec build` section is cut to that job: planning lines only in a plan session, the one-item lines only in a build session, the findings line (naming `review-<round>.md`) only in a review session.
  Known generated lines are matched by their opening words, old and new wording; any other line, such as a hand edit, is kept.
  The marker, forced line, notes binding and headings stay, because the runner reads its mode from `launch-brief.md`.
- A plan session on an existing branch is told the notes may be missing, unfinished or another build's, and never to take the plan as complete without checking it.
- Test: `tests/fm-control-relaunch.test.sh`, new `test_session_build_starts_from_its_branch_state`, reading the whole rendered brief with its note: interrupted just before and just after branch creation, then an item and a review session with dirty files; a wrong branch, a detached HEAD with the branch present, own commits on a detached HEAD, and a merge under way, each stopping with HEAD, refs and `git status` unchanged; and an older brief that keeps its inbox, gap, hold line, current spec and latest note.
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
- To name in the pull request, not fix: a climb's delivery session has the same create-and-continue conflict; and a root `PROGRESS.md` inherited from main with every item ticked makes the runner stop a build interrupted before its first notes commit as "every item passes".

## Done when

- [ ] 1. Start each session from the state of its branch
- [ ] 2. Plan briefly, and let the current spec win
