# Progress: ripplez #675 (Builds: Sonnet first, and stops reach the planner)

Spec: https://github.com/jjtylr/ripplez/issues/675 (copy read 2026-12-12T08:46:55Z).
Branch: `fm/675-sonnet-first` in jjtylr/firstmate. PR must say `Closes jjtylr/ripplez#675`.
Session 1 (plan) on Opus 5.5 high. Items are built one per session; each later session reads this file and the spec alone.

Rules every session keeps (from the brief):
- Build and test only in this worktree and on scratch homes (own FM_HOME, state, config, ledger) with stand-ins for `fm-control.sh`, the ledger where a case says so, and the board command. Never run the runner against a live home, never run `board.py` against the live Bridge, never make a real model call.
- Run only the named suites (`bash tests/fm-session-runner.test.sh`, `bash tests/fm-fleet-ledger.test.sh`, and the suite of any other script changed), plus `shellcheck` on changed files. Not the full suite, not the full `bin/fm-lint.sh`. Rerun a timing failure alone before counting it.
- `bin/*.sh` changes follow `firstmate-coding-guidelines`: one sentence per line in Markdown, no em dash, the owner doc changes with the rule (`docs/configuration.md` "Session-by-session builds", `docs/fleet-ledger.md` "Waits"), script headers own mechanics.
- No private names, hosts, home paths or account names in tests, docs, commits or the PR. Real status lines for D1 are copied with only the words the spec quotes.
- A departure from the spec is a `needs-decision` status line with options; never decided quietly.
- End a finished session by ending the turn. Do not write a `paused` line at the end of a session: today's runner (which drives this build) starts no session while a pause is open.

## Plan

Code map (all in `bin/fm-session-runner-lib.sh` unless named):
- `fm_session_runner_task` is one pass. Order today: run record made on first pass, outcome/closing, gen change, captain hold (`_fm_sr_captain_held`), worker holds (`fm_session_runner_held`), idle (`_fm_sr_idle`), background work, Claude limits gate (`_fm_sr_limits_low`, `_fm_sr_blocked_note`), tip, spec copy (`_fm_sr_spec_copy`), review handoff, close (`fm_session_runner_close`), plan completeness, caps, model choice, `_fm_sr_relaunch`.
- `_fm_sr_item_model` picks a build session's model; `_fm_sr_next_up` the step-up; `_fm_sr_floored_project` the Opus floor; `fm_session_runner_plan` reads `Test:`/`Size:`/`Model:`/`Risk:` lines.
- `_fm_sr_stop` writes outcome=stopped, the report, ledger `stopped` and `waiting fm:run firstmate`, and one `check: session-runner` wake. Climbs (`bin/fm-climb-lib.sh`) and the fix check (`bin/fm-fix-check-lib.sh`) also call it and must stay unchanged.
- Status grammar: `bin/fm-classify-lib.sh` (`status_declared_wait_line`, `status_line_on`, `status_line_at_epoch`, `status_own_open_decisions`). A keyless `resolved` line closes a keyless `paused` line (both fold to the keyless phase key).
- `fm_wake_status_append_self_announced` (`bin/fm-wake-lib.sh`) appends a home's own bookkeeping status line without waking the session when the watcher already read everything before it, and wakes otherwise (the safe direction).
- Ledger: `bin/fm-fleet-ledger.sh` (`waiting`, `stopped`, `appended`), contract in `docs/fleet-ledger.md`.
- Board: `fm_board_command` (`bin/fm-board-lib.sh`) gives the board command (`config/builder-skills` `board=`, else `config/session-runner` `climb-board=`); the roster id climbs use is `config/session-runner` `climb-board-as=`. `_fm_fc_architect` (`bin/fm-fix-check-lib.sh`) gives the spec's repo.
- Tests: `tests/fm-session-runner.test.sh` drives whole passes with `run_task <now>`, `reset`, `progress`, `idle_at`, `planned_brief`, `plan_entry`, `planned_session_one`, `next_session`, `ledger_on`/`ledger_rows`; the relaunch stand-in records calls in `$CALLS`.

### 1. A finished session's pause gets its next session

Approach:
- New `_fm_sr_pause_closable <state> <id> <session-n> <started> [but-spec]`: succeeds, printing the pause line, only when the run would be held by nothing but the worker's declared pause:
  - no own open decision or blocker (with but-spec, the runner's own spec keys ignored as today), last event not `failed`, steering inbox empty;
  - `status_declared_wait_line` is a `paused` line (not captain-held);
  - its `[on=…]` tag is absent or `other-work`, and it has no `[wait=job]` tag (`status_is_job_wait`); any other tag holds;
  - its `[at=]` stamp is at or after the run record's `started` (written in this session); an unstamped line holds;
  - its words, case-insensitive, contain `next session`, `fresh session` or `fresh sessions`, or `session <n+1>` as a whole number (`session 4` matches in session 3, `session 41` does not).
- In the pass, where `fm_session_runner_held` succeeds today: if `_fm_sr_pause_closable` also succeeds, remember the line and do not return `held` yet; otherwise return `held` as today. Captain hold stays before it, unchanged.
- The idle check and background check then run as today (turn ended, settled, no background work).
- Then, before the limits gate, read the committed PROGRESS.md at the tip (side-effect free): the job is done when, in phase `build`, the run record's `item` is ticked; in phase `plan`, every Done-when item has a plan entry with a `Test:` line (the same test the pass uses for plan completeness; pull it into a helper `_fm_sr_plan_missing`). In phase `review` (and any other), not closable. Not done: return `held`, nothing written.
- Limits gate and spec copy then run in the order they are now; a limits-wait or spec hold returns with the pause still open and nothing written.
- Just before the open session is closed, append one runner-owned keyless line with `fm_wake_status_append_self_announced`: `resolved [at=<now>]: the session runner closed this pause: session <n> finished its job (<item> ticked | the plan is complete), so session <n+1> starts`, then `_fm_sr_ledger "$state" appended <config> <status>` so the ledger captures it and the `fm:pause` wait closes. Then the pass goes on as usual (close, caps, model, relaunch).
- The next session's note gets one more sentence: `Session <n> ended with this pause, which the runner closed: "<the pause's words>". If those words name something not done yet, end your turn with a paused line saying what it is on, with its [on=…] tag.` Keep the words as the status note (after the colon), cut to 500 characters.
- Store the pause words in the run record (`pause_words=`) only between the close and the relaunch in the same pass; clear it at relaunch. Simpler: hold them in a local and pass into the note; the pass that closes is the pass that relaunches unless a cap stops the run, in which case the words go nowhere (the run stopped anyway).
- Brief: in `fm_session_runner_brief_section`'s Session by session part, add: `End a finished session by ending your turn, with no paused line; a pause is only for something the next session cannot start without, and carries its [on=…] tag.` Patch the existing "Status lines work as usual…" sentence rather than adding a paragraph.
- Hour cap leaves out held time. Generalize the limits-gate record (`state/<id>.session-runner-blocked`, `blocked_secs`, `blocked_mark`) to count held time too:
  - A pass that returns `held` (captain hold, worker hold, pause not closable, PROGRESS not done) after the session's turn has ended (`fm_busy_record_read` idle with `ts` at or after the run's `started`) calls `_fm_sr_blocked_note … 1`, with the mark starting at the turn's end `ts` the first time (new optional fifth argument: the mark to use when none is set). Held while the turn still runs is not left out.
  - Spec-copy holds (`_fm_sr_spec_copy` prints `held`) count the same way, since they are decisions; `spec-read` inside its window does not (it is a read, not a hold).
  - The first unheld pass's existing `_fm_sr_blocked_note … 0` call settles the gap, as for the limits gate.
  - Update the CAPS comment (`max-hours`) and `docs/configuration.md` to say "less time waited on the Claude limits gate or held".
- Decision: the close is a `resolved` line through `fm_wake_status_append_self_announced` because it is the one primitive that closes the pause by the status reader's own rules (so the ledger's `fm:pause` closes with it) and does not wake firstmate when firstmate already read the pause. Reason: the spec asks for a status event of the runner's own that does not wake firstmate.
- Decision: review-phase sessions are never closable. Reason: the spec names only an item ticked or a plan complete, and "everything else holds as today".

Test: `tests/fm-session-runner.test.sh`, new cases (D1):
- `test_finished_session_pause_gets_next_session`: three real lines, each in a planned build with the item named in the note ticked at the tip: untagged `waiting for the next session, which builds item 2` (session 3, item 2 ticked), `[on=other-work]` `item 11 is the next session`, `[on=other-work]` `ready for session 4 to build item 3` (session 3). Each: one relaunch, a `resolved` line appended, the next note quoting the words, and with `ledger_on` the ledger's `fm:pause` wait closed (`task.waiting` with `on: null`).
- `test_genuine_pause_holds`: `waiting for develop to be rebuilt` with the item ticked holds; `session 11 was given item 7, which cannot pass yet` in session 11 holds; one case for each hold: `[on=external]` tag, `[wait=job]`, words without the phrases, item not ticked, a pause stamped before the session started, an open `needs-decision`, an open `blocked`, a `failed` line, an unread steer in the inbox, a captain hold (stand-in `fm-captain-hold.sh` via FM_ROOT or the existing case's method), and a review-phase session. Each: no relaunch, no line appended.
- `test_held_time_is_not_counted_against_the_hour_cap`: a run with an 8-hour cap held 8 hours after its session's turn ended, then released, starts its next session; a run not held over the cap stops as today.
- Fails-before check: copy the repo's `bin/` and `tests/` into a temp folder (never a new worktree), put the old lib there with `git show <commit-before>:bin/fm-session-runner-lib.sh`, run the new test file against it, and record that the three-lines case and the cap case fail.
- `fm_session_runner_held` itself stays as it is: `bin/fm-climb-lib.sh` calls it, and climbs are unchanged.
- Run: `bash tests/fm-session-runner.test.sh`, `shellcheck bin/fm-session-runner-lib.sh`.

Size: hard.
Risk: none.

### 2. Build sessions start on the dispatch file's model

Approach:
- New `_fm_sr_start_profile <config>`: from `config/crew-dispatch.json`, the first rule whose `facts` hold `whole-spec`, its first profile (`use` as array or object; same `profiles()` jq helper `_fm_sr_review_profile` uses). Prints `<model>:<effort>` when its harness is `claude` and its model is a Claude model (`_fm_sr_claude_rank` > 0); prints `-` when there is no file, it cannot be read, there is no such rule, or it names another harness or a non-Claude model.
- At run start (the block that writes a new run record), also write `start_model=<that>`. A run record without a `start_model` key (begun before this) keeps today's rule to its end. Planned builds only; legacy runs write nothing.
- Spec: `fm_session_runner_spec` prints `vital=1` when the Build shape line's value, before its first colon, holds the word `vital` (case-insensitive, whole word). The baseline comparison in `bin/fm-spec-snapshot-lib.sh` reads only `shape` and items; check it still does.
- `_fm_sr_item_model` gains the start-model rule, applied only when all hold: the record's `start_model` is set and not `-`; the spec has no range (`low` empty) and is not `models=rules`; the spec's builder is a Claude model ranked above the start model. Then:
  - the item starts on the spec's builder when `vital=1` (why: "the Build shape is vital"), when the plan's `Risk:` for the item starts with `data` or `concurrency` (why: "the plan marks its risk <risk>"), or when the project is floored and the plan does not mark it `Risk: none` (why: "<project> is on the Opus floor and the plan marks its risk <risk|unstated>");
  - otherwise it starts on the start model with the start profile's effort (why: "an ordinary item starts on the dispatch file's whole-spec model"). A missing or unreadable `Risk:` counts as `none` outside floor projects.
  - It prints `<model>\t<why>\t<effort>`; the caller uses the printed effort when present, else the spec builder's effort as today.
  - Everything else falls through to today's code unchanged (range picks, floor raising in a range, builder).
- Step-up: when the streak reaches `max-idle-sessions` for a build item whose current session ran on the start model (record key `item_on=start`, set when the relaunch chooses the start model, cleared otherwise), the next-up model is the spec's builder with the builder's effort, recorded as a step-up as today (`stepped=<item>`, ledger `step_up`, why "one model up, for item X alone; if it does not pass, the build stops"). If it passes nothing either, the run stops as today (the `stepped = stuck` branch). An item already on the builder uses `_fm_sr_next_up` as today. The next item goes back through `_fm_sr_item_model`, so it starts on the start model again.
- Planning sessions, review rounds and fix checks: untouched code paths.
- Why: record it for every build session of a run that has a `start_model` key (pass `mwhy` to `_fm_sr_relaunch` for build sessions too, so `sessions.jsonl` `model_why` is set; the report's "Model reasons" line already lists every `model_why`). The relaunch note already carries `(why)`. Runs without the key keep `model_why` null for build sessions as today, so existing tests stay untouched.
- Brief: change the Session by session sentence about the range so `Risk:` is asked on every plan entry, range or not: keep `Size:` and `Model:` for a range only, and move `Risk:` to its own sentence (`Give every plan entry a Risk: line: data …, concurrency …, otherwise none.`).
- Docs: `docs/configuration.md` "Session-by-session builds" says how a build session's model is chosen (start model, the three reasons for the builder, the step-up to the builder, the unchanged cases, the record key). Patch the existing model paragraph; header comment SPEC LINES paragraph gets one line.
- Decision: the start model is computed from the home's dispatch file once, at run start, and kept in the record. Reason: the spec says so, and a run already going when this merges has no key and keeps its models.

Test: `tests/fm-session-runner.test.sh`, new cases (D2), each writing `$CONFIG/crew-dispatch.json` with a `whole-spec` rule (`claude`, `claude-sonnet-5-5`, `medium`) before the first pass:
- ordinary item starts on Sonnet at medium; `vital` tag starts it on the builder; `Risk: data` and `Risk: concurrency` start it on the builder; a floor project with `Risk: standard` or no Risk line starts on the builder, with `Risk: none` on Sonnet;
- two sessions passing nothing step the item to the builder (ledger `step_up` from Sonnet to Opus, `stepped` set); a third passing nothing stops the run; after the stepped item passes, the next item starts on Sonnet again;
- an item already on the builder (vital) steps up as today;
- unchanged cases choose today's model: a range; `Models: firstmate's rules`; a non-Claude builder; a builder ranked no higher (Sonnet builder); no dispatch file; unreadable JSON; no `whole-spec` rule; the rule naming a Pi/Codex model; and a run record without `start_model` (written by hand before the first pass of an already running build) keeps the builder;
- the session record's `model_why` and the relaunch note's reason are set.
- Run: `bash tests/fm-session-runner.test.sh`, `shellcheck bin/fm-session-runner-lib.sh`.

Size: standard.
Risk: none.

### 3. A stop only a plan can fix goes to the architect

Approach:
- Ledger: `bin/fm-fleet-ledger.sh waiting` takes `--at <epoch>` (same `num_ok` check), used as the record's `at` instead of now for both open and clear; header usage and `docs/fleet-ledger.md` updated; `fm:run`'s row says `on` is `architect` for a stop only a plan can fix, else `firstmate`. Extend `tests/fm-fleet-ledger.test.sh` with one case for `--at`.
- `_fm_sr_stop` keeps its signature and behavior for every caller (climbs, fix check, the firstmate stops), except that it stamps `stopped` and `waiting` with the same time (pass `--at`/`<at>` from one `now`) and records `stop_session=<n>`.
- New `_fm_sr_stop_architect <config> <state> <data> <meta> <id> <now> <reason> [due-step-item]` for the architect's stops in `fm_session_runner_task`: the session, hour and token caps; no item moving (the build `no-progress` stops, including the step-up that also passed nothing); a plan never complete (the plan `no-progress` stop); a spec that names no model an item needs (`floor-unmet`). It writes what `_fm_sr_stop` writes but the wait goes on `architect`, then asks once:
  - Once per stop: `asked=<n>` in the run record; a pass that reads a stopped run never asks again (the pass returns `stopped` before reaching the stop code anyway; the key makes it explicit and testable).
  - The command: `<board> ask --from <roster id> --to architect-<repo> --id <id> <text>` where board is `fm_board_command`, roster id is `config/session-runner` `climb-board-as=`, repo is `_fm_fc_architect`, id is `fm-stop-<task>-s<n>`, run with a time limit (`fm_run_timed 60` from `bin/fm-timeout-lib.sh`, already sourced by the entry script; check the lib is available in tests).
  - Can't send (no board command, no roster id, or the command fails): the wait moves to `firstmate` with `--at <the stop's time>`, and one wake carries the text. No retry.
  - Sent: one wake as today, saying the question went to `architect-<repo>` and what to do with each answer (go on: run the go-on line; spec must change: `tell --ask` the architect, change the spec, `spec-accept` if shape or numbering changed, then go-on; leave stopped: nothing, the branch is kept).
- The question text (new `_fm_sr_stop_question`), at most 2,000 characters: the build (task id) and its spec link; why it stopped; items passing of total; the item it was on and what its last two sessions tried where PROGRESS.md says (lines of the committed PROGRESS.md at the tip under any heading other than Plan, Done when, Review round, Quick-check gaps that mention the item's key, plus `Tried`/`Failed` lines in the item's plan entry); sessions so far with their models (from `sessions.jsonl`); the report path (`data/<id>/session-runner-report.md`); and the three answers with the paste line `bin/fm-session-runner.sh go-on <id> --stop <n> --sessions <N>`. When over 2,000, only the "tried" part is cut (with "…"), never the reason or the answers. A cap reached on the same pass as a due step-up says "item X was due its step-up to <model>; go-on gives it".
- Due step-up: when a cap stops the run while `idle_streak >= max-idle-sessions` and a step-up was still available for the stuck item, record `due_step=<item>`. After go-on, the next pass steps that item up (as the streak branch does) and clears `due_step`.
- `go-on`: `bin/fm-session-runner.sh go-on <task-id> --stop <n> --sessions <N>` (N a whole number ≥ 1), under the runner's lock (`fm_lock_acquire_wait_bounded`, as `review` does), calls new `fm_session_runner_go_on <config> <state> <data> <id> <stop> <N> <now>`. It refuses, changing nothing, with exit 1 and a reason, when the run is not `outcome=stopped` or `stop_session` is not `<n>` (late, repeated, wrong, running, finished). It sets: `outcome=running reason= max_sessions=<session + N> hours_from=<now> hours_blocked_base=<blocked_secs now> max_hours=<2N> max_tokens=<tokens + N * cap / planned sessions> idle_streak=0 stepped= resumed=1 stop_session= asked=`, keeps phase and item, and clears the `fm:run` wait (ledger `waiting fm:run clear`). It starts nothing.
  - `planned_sessions` is written at run start (the Planned line's sessions, else `FM_SR_MAX_SESSIONS`) so the token share has a divisor.
  - The hour check uses `hours_from` (else `first`) and subtracts only held time since go-on (`blocked_secs - hours_blocked_base`). The token check uses the record's `max_tokens`, else `FM_SR_MAX_TOKENS`.
- The pass after go-on (`resumed=1`, `open=0`): does not close a session again (no second `sessions.jsonl` row, no quick checks), goes through the same limits gate, holds and spec read, and relaunches one session whose note says the run was stopped at session n for <reason> and the architect said go on for N more; then clears `resumed`. A second pass at the same moment finds the session open and starts nothing.
- Help text in the entry script's header and usage; `docs/configuration.md` "Session-by-session builds" says which stops go to the architect, the config lines that send the question, and what firstmate does with each answer; the wake's words say it too.
- Decision: the roster id is `climb-board-as=` and the board command `fm_board_command`. Reason: the spec says homes that already name a board command and roster id for climbs can send it, and no new setting is asked for.
- Decision: firstmate still gets one wake when the question is sent. Reason: today's stop wakes firstmate; the spec asks that the wake's own words tell firstmate what to do with each answer, and moves only the wait to the architect.
- Decision: `waiting` takes its time as `--at <epoch>`, since `waiting` already takes named options after its positionals.
- D5: clone jjtylr/ripplez into a temp folder (never `~/code/ripplez`), and run its `ledger_waits` and `stopped_episodes` (`ripplez/plane/work/states.py`, and wherever they live) over the ledger lines a scratch run writes for a stop, a wait moved to firstmate, and a go-on; check the wait's reason is the stop's and the build counts as moved only at go-on. Record the command and output for the PR. A fault in ripplez is a `bug` issue there (Area: build, link #675), not a change.

Test: `tests/fm-session-runner.test.sh`, new cases (D4) with a stand-in board command recording its arguments:
- each architect stop (session cap, hour cap, token cap, no item moving, step-up passed nothing, plan never complete, floor-unmet): the ledger `fm:run` wait `on: architect` with the same `at` as `build.stopped`, and the board called once with `ask --from … --to architect-<repo> --id fm-stop-w1-s<n>`; firstmate's stops (failed relaunch, all passing without PR, no checklist) keep `on: firstmate` and ask nothing;
- a second pass on the stopped run asks nothing more;
- no board command, no roster id, and a failing board command: the wait goes to `firstmate` with the stop's time and the wake carries the text;
- a stop before any item exists and one with 30 failing items: the text is at most 2,000 characters and keeps the reason and the three answers;
- go-on after each kind of stop starts one session at the next pass, at most N sessions in all, and a second pass at the same moment starts none; a late, repeated or wrong `--stop`, a running run and a finished run change nothing (record byte-identical);
- a cap on the same pass as a due step-up: the question says so, and after go-on the item steps up.
- `tests/fm-fleet-ledger.test.sh`: `waiting … --at <epoch>` writes that `at`.
- D5 evidence: the clone path, the command and its output, kept for the PR.
- Run: `bash tests/fm-session-runner.test.sh`, `bash tests/fm-fleet-ledger.test.sh`, `shellcheck bin/fm-session-runner-lib.sh bin/fm-session-runner.sh bin/fm-fleet-ledger.sh`.

Size: hard.
Risk: none.

### Last steps (Definition of done, after item 3)

- Take in main (`git -C <wt> fetch origin && git -C <wt> merge origin/main`), and check whether #612 run B (`fm/612-bridge-backend`) or #649 run B (`fm/649-keep-main`) changed `bin/fm-session-runner-lib.sh` or `bin/fm-fleet-ledger.sh` and merged; take that in and say so in the PR.
- `bin/fm-doc-audience-check.sh`, `shellcheck` on changed files.
- Push, open a non-draft PR against jjtylr/firstmate main with `Closes jjtylr/ripplez#675`, the Report fields, each check's command and output, failing tests and whether they fail on main too, and how the fork now differs from upstream.
- Write the config lines each home (main, dpz, ui) needs to send the architect question to `/Users/josh/code/jeeves/data/675-sonnet-first/home-config.md` (not the PR), and name that file in the ready line.

## Done when

- [x] 1. A finished session's pause gets its next session
- [x] 2. Build sessions start on the dispatch file's model
- [x] 3. A stop only a plan can fix goes to the architect

## Decisions

- See each plan entry. No departure from the spec so far.
- Item 1 (session 2, Opus 5.5 medium):
  - The pause check sits where `fm_session_runner_held` holds today; `fm_session_runner_held` itself is unchanged, so climbs are unchanged.
  - The job-done read (`_fm_sr_job_done`) runs after the idle and background checks and before the limits gate, so the limits gate, captain hold and spec-copy stops keep their order; a pass that is not done returns `held` and writes nothing.
  - The close (`_fm_sr_pause_close`) is appended after the spec copy reads clean, just before the open session is closed, under the pause's own key (keyless for a keyless pause), through `fm_wake_status_append_self_announced`, then the ledger's `appended`. A failed append returns `held`, so the pause is never left open behind a new session.
  - A pause tag that does not read (`[on=<unknown>]`) holds, since it is not "missing".
  - Held time: `_fm_sr_blocked_note` takes an optional start (the held turn's end) and keeps `blocked_last` (the last settle) so a span is never counted twice when a pass settles and a later check holds in the same pass (spec-copy decisions). A busy pass or a background wait settles any held time, so time worked is never left out. Held while the turn still runs is counted, as today.
  - Review-phase sessions never close a pause (the spec names only an item ticked or a plan complete).

- Item 2 (session 3, Opus 5.5 medium):
  - `_fm_sr_start_profile` reads the first profile of the first `whole-spec` rule; it prints `-` for no file, unreadable JSON, no rule, a non-`claude` harness, or a non-Claude model. The run record keeps it as `start_model` for planned runs when the run begins; a record with no key (a run begun before this) keeps today's rule to its end.
  - `_fm_sr_start_applies` gates the new rule: a start model recorded, no range, not `Models: firstmate's rules`, and a Claude builder ranked above the start model. Everything else falls through to the old `_fm_sr_item_model` code unchanged.
  - `vital` is read only from a session-by-session shape's tags (words before the first colon), case-insensitive, whole word; `fm_session_runner_spec` prints `vital=1`. The spec-copy baseline compares the raw shape line, so it is unaffected.
  - The step-up for an item whose session ran on the start model (the task's recorded model equals the start model) goes to the spec's builder with the builder's effort, not to `_fm_sr_next_up` (which in a no-range spec would pick the planning model). The stop after it and the next item's start model come from the existing code paths.
  - `model_why` is recorded for build sessions only when the run's start model is a real model (not `-`), so homes without the rule, and every existing test, keep `model_why` null for build sessions as today. The relaunch note already carried the reason.
  - The brief asks every plan entry for a `Risk:` line; `Size:` and `Model:` stay range-only.
  - Tests: `test_build_sessions_start_on_the_dispatch_files_model`, `test_start_model_item_steps_up_to_the_builder`, `test_start_model_unchanged_cases`. `planned_brief` takes its Build shape from `$SHAPE` (default unchanged).

- Item 3 (session 4, Opus 5.5 medium):
  - The architect's stops (`_fm_sr_stop_architect`) are every cap, every "no item moving" stop (the step-up that passed nothing, no model above, and the plain two-sessions stop of a run without a plan or in a review round), the plan never complete, and `floor-unmet`. Every other stop keeps `_fm_sr_stop` on firstmate, and climbs and the fix check are untouched.
  - The wait opens on `architect` first, then the question is sent; a question that cannot be sent moves the wait to `firstmate` with the stop's time (two records, the second at the same `at`). Reason: the stop is on record before a send that may take up to its 60-second limit, and the Bridge's reader keeps the stop's reason for the moved wait because both carry the stop's time.
  - `asked=<session>` is written before the send, so a crash during the send never asks twice; nothing retries.
  - The roster id is `config/session-runner` `climb-board-as=` and the board command `fm_board_command`; no new setting.
  - Firstmate still gets one wake for a sent question, saying whom it waits on and what to do with each answer; an unsent one carries the question's text.
  - `go-on` accepts only an architect stop (`stop_kind=architect`): a stop where firstmate must act (a failed relaunch, no PR, no checklist) is refused. Reason: the spec's answers are the architect's, and the other stops need firstmate's fix, not more sessions.
  - `go-on` writes `planned_sessions` (the sessions first planned, the record's `max_sessions` before its first go-on, else the home cap), `max_sessions=<session+N>`, `max_hours=2N` from `hours_from=<now>` less held time since (`hours_held`), `max_tokens=<tokens + N * cap / planned>`, `idle_streak=0`, `stepped=`, and `resumed=N`. The pass after it closes no session (the stopped one is already closed) and its note says the architect said go on.
  - A cap reached with the stuck item due its step-up records `due_step`, the question says so, and the next session after go-on steps that item up and clears it.
  - The question cuts what was tried first, then the list of sessions, and never the reason or the answers. "What was tried" is the lines under `PROGRESS.md` headings naming trying or failing, those naming the item when any do, the last six.
  - The firstmate stops inside the pass now pass the pass's own time, so their stop and wait carry it too.
  - `fm-fleet-ledger.sh waiting` takes `--at <at>`; other commands' clears keep "now".
  - The old ledger case that expected one `firstmate` wait now expects the `architect` wait moved to `firstmate` (no board in that case).

- Review round 1 (session 5, Opus 5.5 medium):
  - R1.1: the item title is cut to 160 characters, and the question is built from a kept end (report path and answers) and a head cut only past the reason; what was tried goes first, then the sessions list.
  - R1.2 and R1.3 (done together): the question is sent by a detached step (`fm-session-runner.sh ask`), and the stop keeps an ask record (`state/<id>.session-runner-ask`) until a pass settles it: sent wakes firstmate; refused, never started within 120 seconds, or died while sending moves the wait to firstmate with the stop's time and the text. Nothing retries. Tests run the step inside the pass through a stand-in launcher; one case runs the real detached step with a slow board.
  - R1.4 and R1.5 (done together, both in go-on): go-on keeps `outcome=stopped` with the grant in `go_on` until the granted session starts, so the runner before this change reads the run as stopped (checked on a scratch copy against 75474e97: `r1-4-revert-check.txt` in the task folder). A repeated go-on is refused while the grant waits. After a `floor-unmet` stop go-on reads the spec once and refuses until it names a model. A stop before the granted session starts is firstmate's, so the old answer cannot set it going again.
  - R1.6: a closable pause's held time is counted before the pass releases it, and its words are kept in the run record (`pause_words`) until a session starts.
  - R1.7: the pause is read again just before the close and must still be the open, closable pause. Workers append without a lock, so this is the closest check there is.
  - R1.8: a due step-up is recorded only when `_fm_sr_up_for` finds a model above.
  - R1.9: a settle ends held time at the first status line after the mark, or the worker's turn restarting, when earlier than the pass.
  - R1.10 to R1.18: `test_start_model_quick_check_cases` and `test_brief_asks_risk_on_every_plan_entry`. Every planned build session now records `model_why`, not only runs with a start model (the spec asks each session's record to say why). The three homes' dispatch files were read read-only with `_fm_sr_start_profile`: each gives Sonnet 5.5 at medium.
  - R1.19: D3 is firstmate's live check after the merge, as the brief says; nothing to build here.

- Review round 2 (session 6, Opus 5.5 medium):
  - R2.1: the ask record is written `staged` before the stop is, and becomes `pending` (or `failed`) only after the report and the stop's ledger records. A later pass that finds it still `staged` writes the report if missing and the stop's ledger record if the ledger lacks one at that time (`_fm_sr_ledger_has_stop`, so the Bridge never sees two stops), and moves the wait to firstmate with the stop's time and the question. Passes hold the runner's lock, so `staged` seen by a later pass always means the stopping pass ended. `told` is written only after the wait has moved and the wake is queued, so a pass that ends between them repeats that step (a second wake at worst) instead of losing it. Test: `test_stop_left_part_way_is_settled_by_the_next_pass`, which fails on the round-one code.
  - R2.2: the pause's words are kept in the run record before the close, and a pass whose save fails holds with the pause still open. A close that then fails drops the words again, so a later session never carries a pause it did not end with. Test: two new cases in `test_closable_pause_keeps_its_held_time_and_words` (a failed save holds; a pass that ends right after the close leaves the words for the next pass's session), the first failing on the round-one code.
  - R2.3: the gap cannot be closed by reading closer, and a shared lock would need every worker's shell append to take it. Instead the close is checked after the fact: once its own `resolved` line is appended, the runner reads the lines between the pause it closed and that line, and when a pause, decision, or blocker under the same key landed there, appends the latest such line again after its own, so that wait is open again (in the status reader and, on the ledger's next capture, the ledger), and the pass holds. A line landing after the runner's own line was never closed by it. Test: a new case in `test_pause_closes_only_while_it_is_still_the_open_pause` (an untagged "database down" pause appended just before the runner's line), failing on the round-one code.
  - R2.4: a held pass now records what holds the run (`blocked_kind`): `status` for the worker's pause, decision, or blocker, `captain` for a captain hold, `limits` for the Claude limits gate. A settle after a status hold ends the held span at the first status line after which the status no longer holds the run, found by reading the status file as it stood after each later line (`_fm_sr_status_release`), so a line resolving another key does not end it. A captain hold or limits wait takes no end from status lines, only from the worker's turn starting again or the pass. Test: two new cases in `test_held_time_ends_where_the_hold_did` (a different key resolved an hour into a pause; a status line during a captain hold), the first failing on the round-one code.
  - D5 rerun on the round-two code with ripplez's own reader: the same results as before (`d5-round2/` in the task folder).

## Tried and failed

- Nothing failed for item 1.
- Nothing failed for item 2.
- Review round 1: the detached-ask case first allowed a whole pass 4 seconds against a 4-second Bridge, which a busy machine exceeded in the full run; it now uses a 20-second Bridge.
- Review round 2: the first draft of R2.4's case passed on the old code too, because a held pass between the irrelevant line and the release moved the mark past that line; the case now has no pass in between, as in the finding.
- Item 3: the first draft of the hour case could not tell hours counted from go-on from hours counted from the first session (the session cap stopped it first); the case now raises the session limit by hand to isolate the hour cap.

## Last good commit

- Item 1: the commit "Close a finished session's own pause and leave held time out of the hour cap" (see `git log`).
- Item 2: the commit "Start build items on the dispatch file's whole-spec model and step up to the builder" (see `git log`).
- Item 3: the commit "Ask the spec's architect about a stop only its plan can fix, and go on at its word" (see `git log`).
- Review round 1: the commit "Send the architect question detached, keep a granted run stopped until it starts, and keep pause time and words", and the test follow-up after it (see `git log`).

## Quick-check gaps

- [x] G1. `test_eligible_pause_waits_for_the_turn_to_end`: an eligible pause stays open, with no session started and nothing closed, while the worker is busy, while its idle turn has not settled, and while background work remains; it closes once the turn has ended clean.
- [x] G2. `test_pause_reads_only_the_committed_progress`: an item ticked only in the working copy, and a plan complete only in the working copy, keep the pause; committing them closes it.
- [x] G3. The phrase cases add singular "a fresh session", "the NEXT Session", and "SESSION 4" in session 3.
- [x] G4. Every positive case asserts the runner appended exactly one status line.
- [x] G5. The planning case asserts the ledger's `fm:pause` close at the pass's time, no wake, and the first build session's note carrying the pause's words and the re-pause instruction.
- [x] G6. `test_closed_pause_can_be_reasserted`: session 4 pauses again `[on=other-work]` after session 3's pause was closed, and that pause holds the run on later passes with no fifth session.
- [x] G7. `test_brief_says_finished_sessions_end_without_a_pause`: the brief's Session by session part says to end a finished session by ending the turn with no paused line, keeping a tagged pause for what the next session cannot start without.
- [x] G8. The hour-cap case also holds a run 8 hours of an 8-hour cap by a decision, a blocker, and a captain hold raised before the turn ended, and each starts its next session with the held time left out.
- [x] G9. The three named D1 lines and the 8-hour cap case were run against the library before item 1 (commit 266dfd69) on a scratch copy: each line's pass answered `held` with no session started and no pause closed, and the cap case answered `max-hours`. Output kept in the task folder (`g9-fails-before.txt`).

## Review round 1

- [x] R1.1. Bounded item title in the architect question
- [x] R1.2. Board ask does not hold up the pass
- [x] R1.3. Stop is not terminal until the question is delivered or moved to firstmate
- [x] R1.4. A revert reads a resumed record safely
- [x] R1.5. A new stop before a launch is a new stop
- [x] R1.6. A closable pause keeps its held time and stays open until launch
- [x] R1.7. Close only the pause that is still current
- [x] R1.8. Promise a step-up only when one exists
- [x] R1.9. Held time ends at the hold's recorded end
- [x] R1.10. Test: an earlier nonmatching rule is skipped; the homes' dispatch files
- [x] R1.11. Test: ordinary item takes the dispatch profile's effort
- [x] R1.12. Test: nonvital tag and unreadable Risk
- [x] R1.13. Test: step-up launch arguments
- [x] R1.14. Test: range with a pick, lower builder, unreadable file, other-harness relaunch
- [x] R1.15. Test: stored start model kept after a dispatch change; legacy run to completion
- [x] R1.16. Test: plan, review and fix-check models unchanged with the rule
- [x] R1.17. Test: brief asks Risk on every entry
- [x] R1.18. Test: model reasons in the report and every build session record
- [x] R1.19. D3 is firstmate's post-merge check

## Review round 2

- [x] R2.1. partial: The ask record exists before the stop and wait are durable, and the told state follows the wait move
- [x] R2.2. partial: The pause's words are saved before its close, and a failed save keeps the pause open
- [x] R2.3. partial: Close only the pause that is still current, with no gap for a same-key pause
- [x] R2.4. partial: Held time ends at the line that releases the hold
