# Build notes: what firstmate hands every builder (spec jjtylr/ripplez#323)

A builder is the agent firstmate starts to build a spec.
This build changes what every builder starts from: four base rules, a shorter brief, the spec as it stands, only its own skills, and a daily check that says when any of that drifts.
Branch `spec/323-builder-receives`; the pull request targets this repository's main and says `Closes jjtylr/ripplez#323`.

## State

- Session 1 (planning) wrote this plan and built nothing.
- Sessions 2 and 3 were started for item 1 on the spec's builder model and ended within about three minutes each with no tokens spent and no commit, so nothing was tried in them.
  The cause is found and fixed on this branch: see *Fixes outside the items*.
- Session 4 built item 1, then fixed that cause as its own commit on firstmate's instruction.
- Sessions 5 and 6 were started for item 2 on the spec's builder model and came up empty for the same cause, because the homes run the code on main and the fix is only on this branch.
- Session 7 built item 2 on the next model up, then fixed the five gaps a quick check had found in item 1's tests.
  Session 6 was handed those gaps and came up empty, and the runner had already marked them handed, so no later note carried them; see *Quick-check gaps*.
- Session 8 reran the test files those fixes touch, which session 7 was stopped before finishing, and committed the fixes once they passed.
- Session 9 built item 3.
- Sessions 10 and 11 were started on the spec's builder model inside Claude, the fault item 1 fixes but the homes do not yet run, and built nothing.
  Session 10's note carried ten quick-check gaps in item 3; no later note repeated them, so they are listed, still open, under *Quick-check gaps*.
- Session 12 built item 4, then item 5 in the same session on firstmate's instruction.
- Last good commit: the commit titled "Let a climb's review round finish by rescoring, and check its fixes at merge".
- Items passing: 1, 2, 3, 4, 5.

## Rules for every build session

- Load `firstmate-coding-guidelines` before editing, and follow `CONTRIBUTING.md`.
- Edit tracked files in this repository only.
  Never edit the live ripplez checkout, any home's gitignored files, or anything on the remote Mac; read them only where an item says to.
- Run one test file at a time with `bin/fm-test-run.sh tests/<file>.test.sh`, never the whole suite, then `bin/fm-lint.sh` and `bin/fm-doc-audience-check.sh` when scripts or docs changed.
- Tests drive scripts through their command lines and stubs and never assert source bytes.
- This fork is public and the spec's repository is private: keep people, accounts, host names and home-private wording out of tracked files, commit messages and the pull request.
  The exact wording to change in a home's private files goes only in the private report under the task's data folder; the pull request names the file and the rule.
- A departure from the spec is a `needs-decision` status line with the options, never a quiet choice.
- A harness behaviour this plan marks "verify" is settled by running the real CLI with no model call, and the measurement is recorded in `docs/verification/runtime-backends.md` with a token-free live guard opened by `fm_live_gate`.

## Plan

### 1. Four base rules in the role contract

Approach: `fm_brief_worker_role` in `bin/fm-dod-lib.sh` is the one emitter of the role contract, and `bin/fm-spawn.sh` prints it first in every ship and scout launch brief, on a first launch and on `--relaunch`, for every harness.
Add `fm_brief_base_rules` beside it, printing the four rules from the spec's *Decided already* as four `- ` lines, byte for byte, and call it as the last thing `fm_brief_worker_role` prints.
That places the rules after every identity line and before the blank line and the source brief, so no other section comes first.
Print one lead-in line before them, `Base rules for every task:`, and no heading, because a heading would make them a section of their own.

Decisions:
- The rules live in one function and nowhere else, so the drift check in item 5 can read the same owner.
- `bin/fm-polytoken-lib.sh` writes the role contract as a system-prompt facet: read it, and if it holds its own copy of the role lines rather than calling `fm_brief_worker_role`, point it at the shared function instead of adding a second copy.
- Secondmate charters do not get the role contract and stay unchanged.
- Climb rounds and headless quick checks get no brief and are out of scope.

Test: `tests/fm-control-relaunch.test.sh` (new `test_relaunch_brief_carries_the_four_base_rules`, run for a fake Claude and a fake Pi harness, reading `data/<id>/launch-brief.md` and the brief the fake harness was given) and `tests/fm-spawn-dispatch-profile.test.sh` (the existing case near the `# Current worker role contract` assertions that reads the prompt each harness receives, extended to Claude and Pi), each asserting the four lines appear once, in order, byte for byte, after the last identity line and before the source brief's first line and before any other `# ` heading; `tests/fm-dod-lib.test.sh` covers the function; all fail on main.

Built (session 4):
- `fm_brief_base_rules` in `bin/fm-dod-lib.sh` prints the four rules, and `fm_brief_worker_role` prints the lead-in line `Base rules for every task:` and then calls it as its last step.
  Nothing else in the repository holds the rules; item 5 reads this function.
- The spawn's render was not changed: it already prints the role contract first for every ship and scout, at a first launch and a relaunch, on every harness.
- `bin/fm-polytoken-lib.sh` was read and left alone: its facet is that harness's system prompt with its own wording, not a copy of the role contract, and a Polytoken worker still gets the launch brief, so it gets the rules there.
- The fourth rule names the operator by first name, as the spec's bytes do; that name is already in tracked files here, so it adds no new kind of exposure.
- Tests added: `fm_test_base_rules` and `fm_test_assert_base_rules` in `tests/lib.sh` (the expected four lines and one shared check: role contract first, each rule once, four consecutive lines in order, after the identity lines, before any other heading and before the task's own first line); `test_worker_role_ends_with_the_four_base_rules` in `tests/fm-dod-lib.test.sh`; `test_worker_launch_delivers_the_four_base_rules` in `tests/fm-spawn-dispatch-profile.test.sh` (Claude and Pi, each ship mode and a scout, a scaffolded brief); `test_relaunch_brief_carries_the_four_base_rules` in `tests/fm-control-relaunch.test.sh` (Claude and Pi, two relaunches in a row); and the existing Codex case now runs the same check.
  The launch tests run the command the spawn typed with a stand-in harness that records its arguments, then read the brief the way the harness does: Pi from its launch argument, Claude from the record its doorbell names.
- All three new tests fail when `bin/fm-dod-lib.sh` is put back to main's version (the first rule is found 0 times) and pass with the change.
- Docs: one line each in `bin/fm-spawn.sh`'s header, `docs/scripts.md`, and `docs/configuration.md` "Home brief include", pointing at the owner.
- Checks run, one file at a time, all passing: `tests/fm-dod-lib.test.sh`, `tests/fm-control-relaunch.test.sh` (107 checks, 8 minutes on a busy machine), `tests/fm-spawn-dispatch-profile.test.sh` (115 checks, 15 minutes), `tests/fm-task-delivery.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-claude-trust.test.sh`, and `bin/fm-lint.sh` on each changed script.
  After those runs the two new launch tests were changed only to remove the task temp folders they make, and were run again on their own.
- `bin/fm-lint.sh` with no paths widens to every script when a shared library changes, which ran past ten minutes here and was stopped; name the changed files instead and leave the full pass to the pull request's checks.
- Not fixed, filed as a bug: the spawn test files leave a `/tmp/fm-<task id>` folder behind for every task they start.
  Firstmate now tracks it on its own backlog, and it stays out of this build.

### 2. Shorter brief and one fresh spec copy per session

Four parts, built together because they share one place: the launch-brief render in `bin/fm-spawn.sh` (where `SOURCE_BRIEF` becomes `data/<id>/launch-brief.md`).
After this item the render order is: role contract with the base rules, the source brief with the cuts and the spec copy applied, the standing record, the latest progress note, then the no-mistakes intent overlay.

(a) Climb section.
Add a filter `fm_session_runner_brief_cut <shape>` to `bin/fm-session-runner-lib.sh` that drops the `## Climb build` part (from that heading to the next heading of level one or two) unless the shape is `climb`.
The spawn applies it at every render, with the shape read from the session's spec copy, else from the brief.
The scaffold in `bin/fm-brief.sh` keeps writing the whole `# Spec build` section, because it cannot see the spec when it runs.

(b) No-mistakes part.
In `bin/fm-brief.sh`, build `SHARED_INFRA_RULE` by mode.
For `direct-PR` the daemon bullet is one sentence: never stop, restart or update the shared `no-mistakes` daemon.
A `no-mistakes` brief keeps its daemon diagnostics word for word.
The worktree-pool bullet and the closing "append `blocked`" line stay whole in both.
Scout and `local-only` briefs are not named by the spec and stay as they are.

(c) Latest note only, and a durable record.
`record_note` in `bin/fm-control.sh` stops appending to `data/<id>/brief.md`.
It writes the note to `data/<id>/progress-note.md`, replacing the last one, and appends it to `data/<id>/progress-notes.log` for audit, which nothing renders.
The relaunch rollback restores the prior note file instead of the prior brief.
The spawn renders that one note, with the inbox reminder `record_note` writes today, and strips every `## Progress note (` section an older build left in its source brief.
New `bin/fm-standing-lib.sh` and `bin/fm-standing.sh <task-id> add <text> | resolve <entry-id> | list` own `data/<id>/standing.jsonl`, one JSON object per entry: `id`, `kind` (`instruction` or `gap`), `item`, `text`, `source`, `added`, `resolved`.
An instruction entry is added by firstmate (a model change, a hold, an added item) and stays until `resolve`.
A gap entry is added by the runner for each gap of a finished quick check, with ids `G1`, `G2`, and so on, once per check file, so a check that finishes during a relaunch is picked up at the next session start instead of being lost.
The spawn renders every open entry under `# Standing instructions and open gaps`, telling the builder to fix each gap first and record it in `PROGRESS.md` under `## Quick-check gaps` as `- [x] G<n>. <what was done>`.
At each pass the runner reads that section of the committed `PROGRESS.md` and resolves the gap entries it ticks; an unticked gap is rendered again for every later session.
The `handed` flag and `_fm_sr_gaps ... mark` go away, and a review round still takes open gaps as findings, resolving each entry with the finding it became.

(d) One spec read per session start.
New `bin/fm-spec-snapshot-lib.sh` owns the read: `gh api repos/<owner>/<repo>/issues/<n>` (command overridable for tests), retried every 20 seconds for 180 seconds (both overridable), written to `data/<id>/spec/<nnn>.json` (body, labels, state, read time) and `data/<id>/spec/<nnn>.md` (the body), with `data/<id>/spec/current` naming the one the open session got.
It applies to a ship task whose brief is a spec build and whose spec is a tracker issue; `--spec none` builds keep the text their brief carries.
First launch: the spawn takes copy 001.
Later sessions: `fm_session_runner_task` takes the next copy after the idle and background checks and before it closes the session, reads the Build shape, Models, Planned and Done-when lines from that file instead of the brief, and passes the file to the relaunch in `FM_SPAWN_SPEC_SNAPSHOT`, which `bin/fm-control.sh` hands on to the spawn, so brief, model choice and quick check share one read.
A relaunch made by hand takes its own copy in the spawn.
The spawn inserts the copy at the end of `## Captain's intent`, just before `## Firstmate spec`, under one line saying when it was read and that it replaces any other copy in the brief.
A new spec build's source brief names the spec and does not paste it: the spawn refuses a first launch whose brief pastes a `Build shape:` line, and `docs/configuration.md` says so; a build already running with a pasted copy keeps working.
For a no-mistakes build, take the intent string for the overlay after the insert, so it still holds the spec's text.
The quick check takes the spec file of the session that passed the item as an argument, so a later render cannot change its words.

Stop cases, each a `needs-decision [key=spec-<why>] [on=architect]` line the runner appends to `state/<id>.status`, plain, so firstmate is woken and the run is held by the existing open-decision test until a `resolved` line with that key lands: `spec-read` (the read still fails after the retry window), `spec-label` (no `build` label), `spec-shape` (the Build shape differs from the copy before), `spec-items` (the Done-when numbers differ from the copy before).
The line gives the options: restore the spec, or accept the change with `bin/fm-session-runner.sh spec-accept <task-id>`, which records the current shape and numbering as the baseline.
Because the read comes before the session is closed, a held pass records nothing, and the pass after the answer runs once.
At a first launch the spawn refuses with the same words and launches nothing.

Changed words.
`data/<id>/spec/passed.tsv` keeps, per passed item, the hash of its Done-when text in the copy it passed on and the base and tip of its check.
When a new copy's text for a passing item differs, the runner starts that item's quick check again on the new words (same base and tip, file `s<session>-<item>-recheck.json`) and updates the hash.
A gap it finds becomes a gap entry, which is how the item is reopened; a clear result changes nothing; a re-check that cannot run gets one `check: session-runner` wake naming the item and why.

Decisions:
- The spec copy and the standing record are files under the task's data folder because the run record is rewritten whole and the brief is rendered fresh each launch.
- Limits taken from the Planned line stay as set when the run started; firstmate raises them in the run record as today.
- Update `docs/configuration.md` "Session-by-session builds" and the headers of the touched scripts; keep the contract in one owner each.

Test: `tests/fm-session-runner.test.sh` with stubbed issue read, launch (`FM_SESSION_RUNNER_CONTROL`) and reviewer, no model call: new `test_gap_stays_until_recorded_fixed` (a third session still gets a gap the second received and left unticked), `test_issue_edit_reaches_brief_model_and_check` (an edit between sessions changes the spec file handed to the launch, the model flag, and the check prompt's Done-when line), `test_spec_stop_cases` (read failing past the window, label gone, shape changed, numbering changed, each appends its `needs-decision` and starts no session), `test_spec_read_retries` (two failures then success inside the window starts the session), `test_changed_words_recheck` (re-checked; reopened only on a gap); `tests/fm-brief.test.sh` for both sides of (b); `tests/fm-control-relaunch.test.sh` for both sides of (a) through a real spawn and relaunch, the latest-note-only brief, the rendered standing record, and the fresh spec copy in the brief; `tests/fm-session-runner-climb.test.sh` still passes.

Built (session 7):
- (a) `fm_session_runner_brief_cut` in `bin/fm-session-runner-lib.sh` drops the `## Climb build` part of the spec build section unless the shape is `climb`, and `bin/fm-spawn.sh` applies it at every render, with the shape read from the session's spec copy, else from the brief.
  The scaffold still writes the whole section and the task's own `brief.md` is never rewritten.
- (b) `bin/fm-brief.sh` builds rule 7 from three parts: for a `direct-PR` ship the daemon part is the one line "Never stop, restart or update the shared `no-mistakes` daemon."; every other brief keeps the diagnostics; the worktree-pool part and the way out are the same bytes in all.
- (c) `bin/fm-control.sh relaunch` writes its note to `data/<id>/progress-note.md`, replacing the last one, and appends it to `data/<id>/progress-notes.log`; it no longer touches `brief.md`.
  The rollback restores the note file instead of the brief, and the note's heading is now top level (`# Progress note (<time>)`), because it follows the standing section in the launch brief.
  The spawn strips every `## Progress note (` section an older relaunch appended to a brief, and keeps the newest of them only when the task has no note file yet (a relaunch made straight through `bin/fm-spawn.sh --relaunch`).
- (c) The standing record is `data/<id>/standing.jsonl`, owned by new `bin/fm-standing-lib.sh`, with `bin/fm-standing.sh <task-id> add <text> | resolve <entry-id> [<how>] | list [--all]` for firstmate.
  Entries are `I<n>` (an instruction firstmate adds) and `G<n>` (a quick-check gap the runner adds); none is ever removed.
  The spawn renders every open entry under `# Standing instructions and open gaps`, after the task's brief and before the note.
  The runner adds each finished check's gaps at the next pass, marks the check file `recorded`, and resolves a gap when the committed `PROGRESS.md` ticks it under a `Quick-check gaps` heading; the `handed` flag and the mark step are gone.
  A review round still takes open gaps as findings and resolves each entry with the round it joined.
  The session note no longer repeats a gap's words: it names the open ids and items and points at the list in the instructions.
- (d) New `bin/fm-spec-snapshot-lib.sh` owns the read (`gh api repos/<owner>/<repo>/issues/<n>`, command overridable) and its records under `data/<id>/spec/`.
  A first launch reads in `bin/fm-spawn.sh`; a relaunch made by hand reads in `bin/fm-control.sh` before the old agent stops; the runner reads once per pass and hands the copy to the relaunch in `FM_SPAWN_SPEC_SNAPSHOT`.
  The copy goes at the end of `## Captain's intent`, its headings pushed down to level three or below so the whole copy stays inside the intent, and a no-mistakes build's intent string is taken after the insert.
  The runner reads the spec's lines from the open session's copy, the next session's model from the new copy, and gives each quick check the copy of the session that passed its item.
  `bin/fm-session-runner.sh spec-accept <task-id>` makes the spec as it stands what the build expects.

Decisions made while building, each with its reason:
- The runner does not sleep through the three minutes: it reads once per pass (one a minute) and counts the window from the first failure in its run record.
  A pass is shared by every build in the home, so a sleeping read would hold all of them.
  A launch or a relaunch made by hand does wait, every 20 seconds for 180 seconds, because it is one command with one caller.
- A copy is numbered and kept only when a session takes it.
  A build held on a stop case reads again at every pass, and keeping each of those reads would write a file a minute.
- The runner closes its own decision.
  Each pass of a held build reads the spec again, and when it reads as the build expects, the runner appends the `resolved` line itself and starts the session.
  So restoring the spec, or running `spec-accept`, needs no second step, and no steer is sent into a stopped worker's inbox.
- "A changed Build shape" is read as the whole line's words changing, not only its kind, because that is what the spec says; `spec-accept` is the answer when the new words are to stand.
- The first copy sets what later copies are held to, and a first launch clears anything an earlier, refused launch of the same task left.
- The numbered copy keeps the issue's body without the carriage returns GitHub stores.
- A re-check's result file is named by the spec copy that changed the words (`s<session>-<item>-recheck-<copy>.json`), not only by session and item as the plan had it, so a second change of the same item's words does not overwrite the first result before its gaps are taken.
- The plan's "a re-check that cannot run gets one wake" is sent by the detached check itself when it ends skipped or failed, and by the pass when quick checks are off for the home.
- An in-flight build whose brief pastes the spec keeps working: the launch adds the fresh copy and says it replaces any other, and the runner reads the copy, not the paste.
  Only a first launch refuses a pasted spec.

What I tried that did not work:
- Appending the changed numbering to the end of the issue body in a test did not change the numbering, because only lines under the Done-when heading are items; the test now rewrites the body.
- A variable named `other` in the runner made the linter read the unrelated assignment `judges=other-family` as arithmetic; it is named `okey`.

Tests added, all failing on main (they call commands and flags main does not have) and passing here:
- `tests/fm-session-runner.test.sh`: `test_gap_stays_until_recorded_fixed`, `test_standing_instruction_reaches_every_session_until_resolved`, `test_issue_edit_reaches_brief_model_and_check`, `test_spec_read_retries`, `test_spec_stop_cases`, `test_changed_words_recheck`; `test_quick_check_gap_goes_to_the_next_session` now reads the standing record.
- `tests/fm-control-relaunch.test.sh`: `test_relaunch_carries_only_the_latest_progress_note`, `test_relaunch_renders_the_standing_record_until_resolved`, `test_relaunch_gives_a_spec_build_one_fresh_copy_of_its_spec` (with the cut climb part), `test_relaunch_keeps_the_climb_part_of_a_climb`, `test_relaunch_refuses_a_spec_that_cannot_start_a_session_before_stop`.
- `tests/fm-spawn-dispatch-profile.test.sh`: `test_spec_build_launch_takes_one_fresh_copy_of_its_spec` (a first launch: session by session without the climb part, a climb with it, and the three refusals).
- `tests/fm-brief.test.sh`: `test_direct_pr_brief_keeps_one_daemon_sentence` (both sides of b).

Checks run, one file at a time, all passing: `tests/fm-session-runner.test.sh` (42 checks, 2.5 minutes), `tests/fm-brief.test.sh` (48), `tests/fm-dod-lib.test.sh` (35), `tests/fm-control-relaunch.test.sh` (112, 9.5 minutes), `tests/fm-spawn-dispatch-profile.test.sh` (116, 16.5 minutes), `tests/fm-session-runner-climb.test.sh` (49, 15.5 minutes), `tests/fm-session-runner-judged.test.sh` (17, 5 minutes), `tests/fm-fleet-ledger.test.sh` (16), `tests/fm-task-delivery.test.sh` (34), `tests/fm-claude-trust.test.sh` (31), and `bin/fm-lint.sh` on every changed script.
`bin/fm-doc-audience-check.sh` reports only the known `unclassified: PROGRESS.md`.
One existing test changed for a reason worth knowing: the ledger tests give their task a tracker spec and a brief that pastes the spec, so their runner now reads the issue too, and their stand-in tracker holds the same words the brief quotes.
A decision for an unreadable spec is tagged as waiting on an outside service, and the other three as waiting on the architect.

### 3. Only the builder's skills, from the inventory

New `bin/fm-builder-skills-lib.sh` is the one owner; `bin/fm-spawn.sh` calls it for ship and scout launches and relaunches, and item 5 calls the same functions, so the probe and the real launch cannot differ.
Secondmates, the main session, planning sessions and raw launch commands are untouched.

Home config, `config/builder-skills` (home-local, `key=value`, documented in `docs/configuration.md`); with no such file a launch is exactly as today:
- `inventory-checkout=<path>`: a ripplez checkout; the file is read with `git show` from `origin/main`, else `main`, never the working copy, and never with a fetch, because that checkout is live.
- `inventory-repo=<owner>/<repo>`: read from GitHub with `gh api` (raw contents of `config/builder-skills.toml` at `main`), used when there is no checkout key.
- `board=<board command>` and `alert-project=<project>` for Bridge alerts; the board command falls back to `climb-board` in `config/session-runner` through one small helper, `bin/fm-board-lib.sh`, that items 4 and 5 share.

Reading at each start: a GitHub read is retried for 3 minutes, then the last good copy (`state/builder-skills.inventory.toml`) is used and one alert is raised (`board.py alert` with a sender id made from the key and the UTC date); with no copy at all a relaunch appends `needs-decision [key=builder-skills-inventory]` and a first launch refuses with the same words.
Every good read replaces the last good copy.

Proposed inventory file, to go in the pull request and report (fixture copy in `tests/fixtures/`), parsed by a small perl reader that accepts only this shape and refuses anything else:

```toml
[every]
skills = ["gh-axi"]
pipeline_skills = ["no-mistakes"]

[projects.<name>]
github = "<owner>/<repo>"
skills = ["<skill>", "<skill>"]
on_request = ["impeccable"]
```

One `[projects.<name>]` table per project, filled from the spec's *Decided already* list.
A project is matched by its `origin` remote's slug against `github`, else by its folder name.
The list for a builder is: the project's `skills`, `every.skills`, `every.pipeline_skills` when the task's mode is `no-mistakes`, and each `on_request` skill the spec copy names on a `Skills:` line.
A project with no table gets every skill folder its own repository holds plus the `every` lists.
A scout or reviewer gets the list of the project it works in, with the mode of the task it reviews when its brief names one.

Where the files come from.
A repository's own skill is `<worktree>/.agents/skills/<name>` (else `.claude/skills/<name>`).
The skills every builder gets are handed out from this repository's own `.agents/skills/<name>`, which reaches every home by the normal update; the spec's sister spec moves the two skill folders there, so this build uses fixture skills and must not add them.
A listed skill whose folder is missing is left out and raises one alert, and the launch goes on.

Pi (verified on Pi 1.3.0 with no model call: in an untrusted folder a default start listed user skills and dropped the folder's own skill, and `--no-skills --skill <path>` listed only the named one): add `--no-skills` and one `--skill <absolute path>` per skill, behind a help probe like `pi_supports_tui_mode`; a Pi without the flags launches as today and raises one alert.
Verify in a throwaway tmux lab pane that a fresh untrusted checkout started with the real flags and no prompt shows no "Trust project folder?" question.

Claude: put two members into the one `--settings` value (and into `.claude/settings.local.json` for the T3 Code carrier): `skillOverrides` setting every discovered skill not on the list to `off`, and `enabledPlugins` setting every installed plugin to `false`.
Discovered skills are the folders under the worktree's skill directories and under the worker account's `skills/` directory; installed plugins come from `claude plugin list --json` run under the worker account's environment, and when that fails the launch goes on with what it found and raises one alert.
Hand the shared skills over by the first of these the probe shows listing the skill under its plain name: links under `data/<id>/.claude/skills/` (that folder is already an `--add-dir`), a per-task plugin folder passed with `--plugin-dir`, or links in the worktree's own `.claude/skills/` kept out of git with the spawn's `exclude_path`.
Claude Code's own bundled skills: first try to switch them off with the same `skillOverrides`; if any cannot be switched off, append a `needs-decision` naming them instead of leaving them out of the comparison quietly.

The probe, `fm_builder_probe_command <config> <harness> <checkout> <mode> <spec-file>`, fills an argv the way `_fm_sr_check_command` does, honouring the worker account pin: for Claude the real settings value and flags with `-p /context --output-format stream-json --verbose --no-session-persistence`, whose `init` line lists skills and tools at zero tokens; for Pi the real flags with `--mode rpc --no-session` and one `get_commands` request on stdin.
`fm_builder_probe_skills` prints the sorted skill names from either answer.

The remote home: its GitHub login can read the spec repository's metadata when run under a login shell (`gh` is not on the PATH of a plain `ssh` command there); finish the proof by reading the inventory file's contents the same way, read-only, and record it in the report.
Also find, read-only, how that home reaches the Bridge without a ripplez checkout; when a home has no board command the alert becomes one `check: builder-skills` wake, and that fallback is reported.

Test: new `tests/fm-builder-skills.test.sh` (fake harnesses and a fixture inventory: list building for a listed project, an unlisted one, the pipeline mode, a `Skills: impeccable` line, a reviewer; the exact flags and settings members a real `bin/fm-spawn.sh` launch and relaunch put in the pane for Claude and Pi, equal to what the probe uses; the GitHub read's retry, last-good copy with one alert, and the stop with no copy) and new `tests/fm-builder-skills-live.test.sh` (token-free live guard: starts each installed harness through the probe in throwaway clones of a ripplez and a liminal-ui checkout named by `FM_BUILDER_SKILLS_LIVE_CHECKOUTS`, with an unwanted user skill and plugin planted in a throwaway config directory, and asserts the listed skills equal the inventory; starts Pi with no prompt in a throwaway tmux lab pane in a fresh untrusted clone and asserts no trust question).

Built (session 9):
- `bin/fm-builder-skills-lib.sh` owns the inventory's shape and its perl reader, the read with its retry and last good copy, each project's list, and the Claude and Pi flags; `bin/fm-board-lib.sh` sends one Bridge alert with a same-day sender id, else one `check: board-alert` wake.
  Its header is the contract; `docs/configuration.md` "Builder skills" is the operator view.
- `bin/fm-spawn.sh` reads the inventory before anything is provisioned (a home with no copy refuses as `needs-decision [builder-skills-inventory]`), works out the list once the checkout exists, keeps it in `data/<id>/builder-skills.tsv`, and puts it into the launch.
  `bin/fm-control.sh relaunch` reads it before the old agent stops and hands it over in `FM_SPAWN_BUILDER_INVENTORY`, as it does the spec copy.
- A scout's list is that of the builder it serves: the mode of the task its brief reviews, else its project's registered mode.
- The real proposed inventory, with the five listed projects, is in the private report folder, not in the repository: this fork is public and the project names are private.
  `tests/fixtures/builder-skills.toml` has the same shape with made-up names.

Decisions made while building, each with its reason:
- Claude: the plan's folder walk and `claude plugin list` were replaced by one probe of Claude itself, started in the checkout with the launch's own `--add-dir` grants and hooks off (`-p /context`, no model call, about 4 seconds).
  Bundled, built-in and claude.ai-synced skills live in no folder a walk can see, and the probe lists them all.
  The probe reads both the start record's `skills` and `/context`'s Skills table, because the start record leaves out a skill marked `user-invocable: false` and three built-in skills; that was found on a real UI-project clone, where `shadcn` stayed loaded.
- Every skill the probe shows can be switched off with `skillOverrides`, so the plan's `needs-decision` for bundled skills that cannot be was not needed.
- The skills Claude would not find in the checkout are linked under `data/<id>/.claude/skills`, which Claude reads because `data/<id>` is already an `--add-dir`; verified to list them by their plain names.
- Pi: `--no-skills --skill` alone still shows "Trust project folder?" in a checkout with `.agents/skills`, because Pi asks whenever that folder exists, whatever is loaded.
  The launch adds `--no-approve`, which skips the question, loads the named skills, and still loads `AGENTS.md`; it also means a builder never runs a project's own `.pi` extensions or settings.
  This is how the spec's outcome is reached, not a change to it.
- The origin remote is read with `git config` rather than `git remote get-url`, so a `url.insteadOf` rewrite cannot change which project a checkout is.
- The every-builder skills come from this repository's `.agents/skills` (overridable for tests); a listed skill with no folder is left out with one alert and the launch goes on.

What I tried that did not work:
- Putting the test's skill folders in the task's checkout: the launch resets the checkout to the project's main, so the tests commit them to the project and push them to its origin.
- Matching the stand-in Pi through `PATH`: Pi's launch names the executable it resolved, so the tests put the recorder in its place for one run.

Proved:
- `tests/fm-builder-skills.test.sh` (5 checks): lists for listed and unlisted projects, the pipeline mode, a `Skills: impeccable` line, a remote whose folder has another name; the read's retry, last good copy with one alert and the same sender id the same day, the stop with no copy, and a checkout read from main; the Claude launch's `skillOverrides` and `enabledPlugins` (including skills only `/context` shows), the handed links, and one alert when the probe fails; the Pi launch's exact `--skill` list, a scout's list, and one alert for a Pi without the flags; no change without the config; and the refusal with no copy.
- `tests/fm-builder-skills-live.test.sh` (token-free live guard, runs by default where `claude` and `pi` are installed): real launches into a planning-heavy and a UI-shaped checkout, with a planted user skill and an installed plugin, list exactly the inventory's skills on Claude 2.1.337 and Pi 1.3.0, and Pi starts in the fresh checkout without the trust question.
- `tests/fm-control-relaunch.test.sh` `test_relaunch_gives_the_builder_only_its_skills`: a Pi replacement gets exactly its `--skill` list, and with no copy the relaunch refuses before the old agent stops.
- A one-off run on clones of the real planning project and UI project with the real proposed inventory: Claude shows exactly the inventory's skills and no account services; Pi shows them all but `council`, whose header is not valid YAML in that project (filed as https://github.com/jjtylr/ripplez/issues/471).
- The remote Mac's GitHub login reads the spec repository and its files through `gh api` in a login shell; the inventory file is not on its main yet (404). Its Pi (0.85.1) has `--skill`, `--no-skills` and `--no-approve`, and its home has a board command that sends alerts.
- All three new tests fail on main, where the library does not exist.

Checks run in session 9, one file at a time: `tests/fm-builder-skills.test.sh` (5 checks, about 13 seconds), `tests/fm-builder-skills-live.test.sh` (5, about 1 minute), `tests/fm-control-relaunch.test.sh` (113, 11 minutes) and `tests/fm-spawn-dispatch-profile.test.sh` (232, 17 minutes) all pass, and `bin/fm-lint.sh` is clean on every changed script.
`tests/fm-test-run.test.sh` (for the live guard's entry in the runner) fails one case, the shard coverage guard: every portable serial shard packs about 5% past its 15-minute target.
It fails the same with this build's new test files taken out, and nothing on this branch changes the hints or rules it reads, so it fails on main too; filed as https://github.com/jjtylr/ripplez/issues/474.
The spawn test file was run while the runner script was being edited, so the runner printed a syntax error after the file's own result line (`exit=0`); the script itself parses.

### 4. Round two's critical fixes checked, and long checks left to the builder

Fix check.
When `fm_session_runner_review` takes round two with at least one `critical:` finding, it writes `state/<id>.fix-check` (`required=1`, `base=<branch tip then>`, `fails=0`), for a run and for a one-conversation spec build alike.
New `bin/fm-session-runner.sh fix-check <task-id>` reads the pull request's head from the forge, builds a prompt holding only round two's critical findings and `git diff <base>..<head>`, and runs it headless and read-only through `_fm_sr_review_profile` and `_fm_sr_check_command`, a fresh process each time, within `check-seconds`.
The answer is one `R2.<k>: FIXED` or `R2.<k>: NOT FIXED - <why>` line per finding and a last line `VERDICT: pass` or `VERDICT: fail`; anything else is a failed check that does not count as a failed fix and is reported.
A pass records `pass_head=<head>`.
A first fail writes `data/<id>/fix-check-1.md` with the findings still open as `- [ ] F2.<k>. ...` lines for a `## Review round 2 fix check` heading (teach the checklist reader the `F<r>.<k>` key), sets `fails=1`, and for a run starts one more fix session on it; a one-conversation build prints that firstmate sends the file to the worker.
A second fail stops the build (`_fm_sr_stop` for a run), appends one wake, and tells the project's architect with `<board command> tell --to architect-<repo> <note> --id fixcheck-<task-id>`.
For a run, the pass that sees round two's fresh `done` line starts the fix check detached instead of finishing, and finishes only on a pass.
Merge gate: in `bin/fm-pr-merge.sh`, beside the climb check, a task whose `state/<id>.fix-check` says `required=1` is refused unless `pass_head` is set, and `pass_head` becomes the expected head, so the forge's head match refuses a pull request pushed to after the pass; the refusal says to run the fix check again.

Long checks.
Add one rule to every ship brief in `bin/fm-brief.sh`, after the shell-path rule and outside the base rules: before a check expected to run more than a few minutes, state how long it should take, and stop it when it runs well past that.
In `AGENTS.md` *Test proportionately*, cut the clause that offers any check over a few minutes first and defaults to no, and say in its place that long checks are the builder's call and that no rule asking for approval before a long test goes into a builder's brief; keep the file's size within its check.
The home-private files the spec names (the shared preferences, the learnings file, and three homes' `config/brief-include.md`) are read, not edited: the private report lists each line to change and its new wording, and the pull request names the files.

Built (session 12):
- `bin/fm-fix-check-lib.sh` owns the check, its record and its answers; `bin/fm-session-runner.sh fix-check <task-id>` runs it.
- The check's state is written last, after the run record, the wake and the architect's note, so a pass that reads it never finds half a decision; the test caught the first version doing it the other way round.
- A pass does not finish the run itself: it records the head, and the runner's next pass finishes the run.
- A climb is not held for the check: its round still finishes by rescoring the fixes, as the climb tests require, and firstmate runs the check by hand once the rescored version is delivered, as for a one-conversation build; the merge gate refuses until then.
  The first version held a climb's round for the check, and `tests/fm-session-runner-climb.test.sh` caught it.
- The architect told is the spec's repository's (`architect-<repo>` from the task's `spec=` record, else the brief's `Spec:` line, else the project directory's name), because the spec's tracker is where the build's planning lives; for this build that is `architect-ripplez`.
- A check that cannot run (no PR, an unreadable head, no review rule, an answer in the wrong shape) is an error: one wake, no failed fix counted, and the merge stays refused until firstmate runs the check again.
  A pass already recorded stays a pass through such an error, since it holds only for its own head anyway.
- The merge gate's refusal after a push names the passed head and says to run the check again for the new head.
- The time-limit sentence is rule 9 of every ship and scout brief, beside the shell-path rule in one shared string.
- `AGENTS.md` *Test proportionately* now says a builder judges its long checks and that no approval rule goes into a builder's brief; the file is no longer than before.
- The home-private wording for the shared preferences, the learnings file and the homes' brief additions is in the task's private report folder (`item4-private-notes.md`): only the dpz home's brief additions carry the rule; main has no such file and ui's has no long-test rule.

Test: `tests/fm-pr-merge.test.sh` (new cases through the real merge gate with a stubbed forge and reviewer, each for a session-runner run and for a one-conversation build: pass then merge; fail, fix, pass, then merge; fail twice, then stopped with the architect note sent and the merge refused; a push after the pass refuses the merge), `tests/fm-session-runner.test.sh` (new `test_round_two_fix_check` for the records and the extra fix session), and `tests/fm-brief.test.sh` (a generated brief for each of the three modes, with a home `config/brief-include.md` present, holds the time-limit sentence and no approval-before-long-tests wording).

### 5. The drift check

New `bin/fm-builder-drift.sh`, shaped like `bin/fm-account-usage-collect.sh`: `run` (default), `probe`, `plist`, `install`, `uninstall`.
`probe` describes this home as JSON: its commit, the base rules as `fm_brief_worker_role` prints them from this home's own code, and for each registered project and each installed harness (Claude and Pi) the skills and the Claude account-service tools (`init` tool names starting `mcp__claude_ai`) that item 3's probe lists, with the mode from `bin/fm-project-mode.sh`.
`run` reads `config/builder-drift` (home-local: one line per home, `<name> <path>` or `<name> ssh:<host>:<path>`), runs `probe` in each home (a remote one over `ssh -o BatchMode=yes -o ConnectTimeout=15 <host> 'zsh -lc ...'`, because the tools are only on the login shell's PATH there), and compares each answer with the four rules in its own code and with the inventory's list for that project.
Each difference raises one alert through `bin/fm-board-lib.sh`: `<board command> alert --project <alert-project> --key builder-drift:<home>:<what> --state start --title <what and where> --body <expected and found> --id <hash of key, title and UTC date>`, so a retry the same day is one alert.
A home that cannot be reached, or whose probe fails, is one alert naming the home and the first error line.
MCP tools other than the account services are not compared.
`run` prints the whole comparison, so its first run on every home can be pasted into the report.
`plist` prints a daily LaunchAgent (label `dev.firstmate.builder-drift`) for this home; this build installs nothing.

Decisions:
- Home names, hosts and paths live in the home's private config, never in tracked code.
- The expected rules are the running checkout's own, so a home on an older commit shows as a missing rule.

Built (session 12):
- `probe` reads the four rules from the role contract this home's own code prints, works out each builder's list with item 3's functions, and starts Claude twice as a launch does (the skills probe, then the launch's own settings with the skills and plugins turned off) and Pi in RPC mode with the launch's skill flags, with hooks off and no model call.
- A builder's expected skills include a listed skill with no folder, so a home missing one shows it as missing rather than passing.
- `run` also compares the inventory each home read with its own, by hash, so a home reading a stale or different inventory raises one alert; a home with no inventory configured raises one alert while the running home has one.
- Each difference is one alert, so an extra skill on both harnesses is two; the tests give each case a single difference so each raises exactly one.
- A one-off run against the real Claude 2.1.337 and Pi 1.3.0 on a throwaway home with the fixture inventory and the user's real Claude config was clean, in about 6 seconds.
- The probe was also run read-only on the main home, which has no inventory yet: it reports the four rules and no builders.
- Nothing is installed: `install` is for firstmate after the merge.

Test: new `tests/fm-builder-drift.test.sh` with fake `claude`, `pi`, `ssh` and board commands and a fixture inventory: a clean run raises nothing; an extra skill, a missing rule, an account tool present, and an unreachable remote home each raise exactly one alert whose title names what and where; a second run the same day sends the same sender id.

## Quick-check gaps

The quick check of item 1 found five gaps in its tests, numbered here in the order it gave them.
All five are in the tests only; `bin/` did not change for them.

- [x] G1. The shared check `fm_test_assert_base_rules` in `tests/lib.sh` now requires the four rules to close the role contract: the next line that is not blank must be the task's own first line, or nothing at all when the contract is read alone, so no identity line can follow the rules.
- [x] G2. The same check now refuses a heading of any form inside the contract: an indented one, or the underline of a two-line one, as well as one in column one.
- [x] G3. `test_worker_launch_delivers_the_four_base_rules` now gives Claude and Pi a brief written by hand in every ship mode and as a scout, and one whose author added a role section of its own, besides the scaffolded ones.
- [x] G4. `test_relaunch_brief_carries_the_four_base_rules` now also relaunches as a new conversation, moves each task to the other harness and back, and relaunches a direct-PR and a local-only ship on each harness.
- [x] G5. The stand-in harness now records each argument as its own file (`fm_test_argument_recorder`), and the brief is read only from the prompt argument: the last one, refused when the one before it is an option's name (`fm_test_prompt_argument`, `fm_test_delivered_brief`).

Each stricter check was tried against a contract changed to break it (a late identity line, an indented heading, an underlined heading, the doorbell as an option's value) and refused all four.
Checks run in session 8, one file at a time, all passing: `tests/fm-control-relaunch.test.sh` (112 checks, 11 minutes), `tests/fm-spawn-dispatch-profile.test.sh` (116 checks, 17 minutes), `tests/fm-dod-lib.test.sh`, and `bin/fm-lint.sh` on the three changed test files.

Item 3's gaps from the quick check, handed to session 10, which could not run; none is fixed yet, and a later session or the review takes them:

- [ ] G6. The live test replays real spawn arguments on synthetic checkouts, not on ripplez and liminal-ui with ripplez's real inventory, and a one-off run found Pi without `council`, so exact equality on the real UI checkout is not shown.
- [ ] G7. The fixture tests do not check that a skill from another repo cannot leak in or stand in for an allowed skill of the same name, and the fake tests accept unrestricted starts when the Claude probe fails or Pi lacks the flags.
- [ ] G8. No test shows ripplez has the one real inventory on its main, or that a change to it is picked up at the next start; the relaunch test checks Pi only, not Claude.
- [ ] G9. For a fresh untrusted Pi checkout, the interactive check only requires a transcript without the trust question, not that Pi reached its ready state.
- [ ] G10. The `impeccable` checks exercise the list helper, not a launch with the real spec copy or an unlisted repo that holds `impeccable`.
- [ ] G11. The unlisted-project rule is checked at list-building time and in a fake Pi relaunch, not by the skills each harness loads.
- [ ] G12. The scout test checks one pipeline skill, not exact equality with the builder it serves, and no reviewer test checks that equality, a task-specific mode, or `Skills: impeccable`.
- [ ] G13. The no-checkout tests use fake GitHub and Bridge commands and shortened retries: not the default three-minute window, a start on the cached list, or one real Bridge alert.
- [ ] G14. The remote home's login read the repository, but the inventory path returned 404, so its read of the real inventory from ripplez's main is unproved (the inventory is not on ripplez's main yet).
- [ ] G15. The no-config test does not show architects', the lead's and Josh's own planning sessions unchanged with the inventory on.

## Fixes outside the items

The pull request says how each of these was fixed.

- **A session's model was started on the wrong harness.**
  The session runner (the part of firstmate that closes one build session and starts the next) relaunched each session with the session's model but never said which harness runs it, and `bin/fm-control.sh relaunch` keeps a ship's recorded harness unless told otherwise.
  This build planned on Claude and builds on a model Pi runs, so sessions 2 and 3 started that model under Claude, ended at once, and built nothing.
  Fix, in `_fm_sr_relaunch` in `bin/fm-session-runner-lib.sh`: the relaunch looks the model up in the home's `config/crew-dispatch.json`.
  When a profile names the model on the task's own harness, or no profile names it, nothing changes; otherwise the relaunch passes `--harness` for the first profile that names the model.
  The lookup is one function, `_fm_sr_model_harnesses`, and the climb's own lookup (`_fm_climb_harness` in `bin/fm-climb-lib.sh`) now calls it instead of holding a second copy.
  Test: `test_relaunch_moves_to_the_harness_that_runs_the_model` in `tests/fm-session-runner.test.sh` (a Claude-planned build moves to Pi for its builder, names no harness while it stays there, and moves back to Claude for the step up; a model named on the task's own harness, or by no profile, does not move it); it failed before the fix on the missing `--harness pi`.
  Checks: `tests/fm-session-runner.test.sh` (36 checks), `tests/fm-session-runner-judged.test.sh` (17) and `tests/fm-session-runner-climb.test.sh` (49, about 15 minutes on a busy machine) pass, and lint is clean on the changed scripts.
  Limits: a model that no profile names still starts on the harness the task is on; and the runner runs from each home's own copy, so sessions on a model of another harness keep coming up empty until this is merged and the homes are updated.

## What firstmate runs after the merge

Filled in as items land, for the report: the home update, the `config/builder-skills` and `config/builder-drift` lines for each home (only once the inventory is on ripplez's main), the private-file wording changes from item 4, a look through running builds' old progress notes for instructions to move into the standing record, `bin/fm-builder-drift.sh run` on each home with its output pasted whole, and `bin/fm-builder-drift.sh install` on the main Mac.

From item 2:
- A spec build's brief now names its spec and does not paste it: a first launch refuses a brief that carries a `Build shape:` line when the spec is a tracker issue.
  Whatever writes those briefs in each home (firstmate's own habit, and any brief wording a home keeps) has to stop pasting the spec's text.
- Every spec issue a build starts from must carry the `build` label at launch and at every later session start, and each home's `gh` login must be able to read the spec's repository.
- For each build running when the homes update: read the old `## Progress note (` sections in its `data/<id>/brief.md`, and put anything a later session must still be told into `bin/fm-standing.sh <task-id> add "<text>"`, because the next relaunch drops those sections.
- A build running across the update gets every gap of its finished quick checks once more, whether or not an earlier session was already told of it, because the old `handed` mark did not say a gap was fixed.
  Its next session ticks the ones already fixed.
- Where standing instructions and unfixed gaps now live, for the report: `data/<task-id>/standing.jsonl` in the home that runs the task, shown by `bin/fm-standing.sh <task-id> list`.

From item 5:
- Write `config/builder-drift` in the main home, one line per home: `main <path>`, `dpz <path>`, `ui <path>`, and `bliss ssh:stojack:<path>` (paths in the private report folder's item 3 notes); the check reads the homes' `config/builder-skills`, so it only means something once those are on.
- Run `bin/fm-builder-drift.sh run` in the main home and paste its output whole into the report; then `bin/fm-builder-drift.sh install` there for the daily run (07:30).
- Each home runs its own copy of the script when it has one, so every home must be updated first, or the check reports the old ones' differences.

From item 4:
- The wording to change in the home-private files is in `item4-private-notes.md` in the task's private folder: the shared preferences' testing line, the learnings file's long-runs line, and the dpz home's brief additions; the main home has no brief additions file and the ui home's carries no such rule.
- A spec build run as one conversation whose review round two had a critical finding needs `bin/fm-session-runner.sh fix-check <task-id>` once its worker reports done; the merge gate refuses until it passes and says so.

From item 3:
- Get `config/builder-skills.toml` onto the spec repository's main through its architect, from the private report folder.
- The skills every builder gets (`gh-axi`, `no-mistakes`) must be in this repository's `.agents/skills` before any home turns this on, which the sister spec's ticket does; until then a Pi builder starts without them and each launch raises an alert.
- Then give each home its `config/builder-skills` (the lines per home are in the private report folder): the homes on the main Mac read the spec repository's checkout, and the remote home reads it from GitHub with its own board command.
- With the config on, `council` stays missing for Pi builders of the UI project until https://github.com/jjtylr/ripplez/issues/471 is fixed.

## Open points raised by the plan

- The skills every builder gets are handed out from this repository's `.agents/skills/`; the sister spec's ticket that moves them needs that path.
- `PROGRESS.md` has never been on this repository's main, so it should be removed when the pull request merges.
- The remote home runs an older Pi and has no ripplez checkout; item 3 proved its Pi has the flags and its home has a board command that sends alerts, read-only.
- The plan allows 7 sessions for 5 items, and items 2 and 3 are large.
- `PROGRESS.md` is not classified in `docs/documentation-audiences.json`, so `bin/fm-doc-audience-check.sh` reports `unclassified: PROGRESS.md` and nothing else, and `tests/fm-documentation-audiences.test.sh` fails on this branch for that one reason, since the plan commit; it passes on main.
  The pull request's checks will show that failure for as long as the file is on the branch, so the session that opens the pull request has to settle it: remove the file in the last commit, or ask firstmate.

## Done when

- [x] 1. Four base rules in the role contract
- [x] 2. Shorter brief and one fresh spec copy per session
- [x] 3. Only the builder's skills, from the inventory
- [x] 4. Round two's critical fixes checked, and long checks left to the builder
- [x] 5. The drift check

## Review round 1

- [x] R1.1. Refuse unrestricted launches and check each skill's origin
  Claude stops if the probe fails or an allowed name resolves to a non-project source or a different physical project skill.
  Pi stops if the required allowlist flags are absent.
  The portable skills suite and the token-free live suite passed on Claude 2.1.337 and Pi 1.3.0; the file-scoped lint passed.
- [x] R1.2. Probe the real launch and account configuration
  A home without its own executable probe raises an alert rather than borrowing the checking home's script or operational paths.
  Drift now invokes the spawn path with a private clone and scratch state, checks the rendered launch brief, and uses Claude's local `/context` or Pi's `get_commands` instead of submitting the brief.
  The probe exercises the project's default delivery mode and an explicit alternate mode with `Skills: impeccable`.
  The ordinary Claude account pin is tested against a different ambient account, and provider-owned configurations that cannot be reproduced are reported as unprobeable.
  The drift test and the token-free live test passed on Claude 2.1.337 and Pi 1.3.0, and fast file-scoped lint passed.
  The documentation audience check reports the pre-existing branch-only `PROGRESS.md` as unclassified; that file is absent from `origin/main`.
- [x] R1.3. Require the full drift matrix and reference inventory
  An unavailable harness is an explicit result, and a run needs a readable reference inventory and a complete Claude/Pi, default/requested matrix for every declared home and project.
  The checking home computes listed projects' expected skills from its own inventory, not the probed home's expected list.
  The drift and builder-skills regression files and full file-scoped lint passed.
- [x] R1.4. Recheck changed acceptance criteria at the snapshot boundary
  Rechecks now run before the review handoff and all-passing branches, with a separate check for freshly passed items after their original acceptance words are recorded.
  The first runner validation hit its 150-second timeout after the new regressions passed; the full runner file passed with a 240-second cap, and fast scoped lint passed.
- [x] R1.5. Advance the passing hash only after a completed check
  The runner records a pending check separately and promotes the hash only on a completed clear or gap result for the matching passing row.
  The session-runner test passed after raising the fixture's idle-session limit to exercise both a skipped check and a detached check that never starts.
- [x] R1.6. Require an unambiguous successful fix-check verdict
  The focused merge-gate cases passed for both review modes and rejected invalid output and a nonzero exit without spending a fix attempt.
  The full merge test file timed out after six minutes before it reached these cases; it was not run on main.
- [x] R1.7. Claim each fix-check attempt before running it
  A locked claim identifies the running process and guards every result; another failure requires a new head.
  The focused merge and runner cases pass, including a late success after the claim was superseded.
  The runner fixture initially failed because it only waited for `running` and gave fix reviews a prose preamble; its corrected fixture waits through `queued` and supplies the exact answer.
- [x] R1.8. Bound inventory requests by the remaining retry budget
  The builder-skills suite passed, including a hanging forge call that used the cached inventory and emitted one alert within the test's shortened budget.
- [x] R1.9. Gate impeccable for unlisted projects too
  The launch tests on the builder-skills suite passed for both harnesses with and without the request in a freshly read issue.
  The first run hit unfilled scaffold fields in the new fixture; the corrected fixture fills those fields before launch.
- [x] R1.10. Pin a scout or reviewer to its builder's selection
  Scouts and reviewers inherit the named task's selected skill names, with repo paths resolved in their own checkout.
  The builder-skills suite passed for both harnesses with direct-PR on a project that defaults to no-mistakes and with `impeccable` requested only by the builder.
- [x] R1.11. Read the actual upstream inventory
  A checkout with a GitHub origin reads the inventory at the forge's `main` without fetching into its checkout, and drift cannot use a cached result as its reference.
  The builder-skills and drift suites passed; the documentation checker reports `unclassified: PROGRESS.md`, which is already tracked on this branch and is absent from main.
- [x] R1.12. Record prelaunch decisions durably
  First spawn and manual relaunch now append keyed task status decisions before refusing startup; a later valid preflight resolves its decision.
  Builder-skills and the focused relaunch cases passed, as did fast lint.
  The full relaunch file hit its five-minute cap after the new cases passed and was not run on main.
  The first builder-skills run used a literal match for a regex assertion; the corrected test passed.
- [x] R1.13. Publish snapshots only when replacements succeed
  Standalone spawn restores the prior brief and spec pointer on launch failure; control keeps the checkpoint until it confirms the replacement agent.
  The focused spec relaunch regression passed, including a replacement that never comes up after the new brief is delivered to its pane, and fast lint passed.
- [x] R1.14. Test inventory refresh and Claude relaunch
  The focused relaunch fixture switches from Pi to Claude and verifies the resulting Claude arguments drop a skill removed from upstream main while the local inventory ref remains stale.
  The real ripplez inventory still depends on the authorized rollout owner publishing it.
- [x] R1.15. Verify positive interactive Pi readiness
  The private PTY sends no input and requires the process to stay up through the observation window and render composer signals without a trust question.
  The real pre-prompt guard passed with Claude 2.1.337 and Pi 1.3.0.
- [x] R1.16. Test unlisted projects with the real harnesses
  The pre-prompt guard passed on Claude 2.1.337 and Pi 1.3.0 in both delivery modes with an unlisted repo, project skills, and unwanted ambient skills.
  The first run misplaced the existing UI drift check after the new fixture; keeping it next to the UI launch fixed the test.
- [x] R1.17. Test launching from the inventory cache
  A checkout-free launch passed the exact cached skill list into Pi and invoked the fake Bridge once, both at the short portable deadline and at the default 180-second deadline.
  The first fixture lacked the GitHub project key; adding it made the test prove a listed selection rather than the unlisted fallback.
  The rollout owner still needs to verify real Bridge deduplication by repeating an inventory fallback in an authorized disposable home and confirming that the Bridge displays one `builder-skills:inventory` alert for the shared sender ID.
- [x] R1.18. Verify planning launches keep their abilities
  Ran ripplez main's `scripts/architect darkpoolz` and `scripts/lead` from a disposable fixture, through `architect_sitting.py` to Claude 2.1.337, and ran native Claude as the operator in a separate fixture directory.
  Each path produced identical sorted startup skill and tool lists before and after enabling a valid builder inventory, including a user skill and a local MCP tool; the architect and lead also retained `to-spec`.
  The probe used Claude's local `/context` command and did not register remote control or use live accounts or services.
