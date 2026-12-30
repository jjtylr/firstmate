# ripplez #1634: report the model and the wait at each handoff

Spec: https://github.com/jjtylr/ripplez/issues/1634 (each session reads the copy in its own instructions, together with these notes).
Branch `fm/ripplez-1634-handoff-report`, cut from main at 04a03282.
These notes replace an earlier build's notes that main still carried in this file.

## What happens today

- `fm_session_runner_close` writes a session's row with the `model` in `state/<id>.meta` at that moment.
  After a relaunch by hand, or after any replacement made before the next pass, that is already the next worker's model.
- `model_why` comes from the run record, which a relaunch by hand never updates, so the earlier session's reason carries over.
- The run record's `started` is the pass's time, not the launch's.
  The launch time is the epoch in `spawn_gen`, which is also the ledger's `at`.
- The worker's last idle event is gone by the time the next session is running: `do_exit` in `bin/fm-control.sh` retires the busy record, and the launch arms a new one.
- One of the two builds in Done when 1 could be read here: only its session replaced by hand had the wrong model.
  The other build's records are not in this home, so the replay takes its sequence and its two times from the spec.

## Plan

### 1. Bind each session to its own launch

- Approach: keep one line per launch, take the facts from it when the session opens, and write the row from those facts only.
- Launch log: `data/<id>/launches.jsonl`, append-only, written only for builds run session by session (`SESSION_MODE` planned or legacy).
  - `bin/fm-spawn.sh` appends `{v, event: "launched", gen, at, harness, model, effort, model_why, via, tx, pass}` where it writes the ledger's launch record, after its commit point.
    `gen` is the whole `spawn_gen`, `at` its epoch, `tx` the control relaunch's id, and a model or effort of `default` or empty is null.
  - `bin/fm-control.sh` appends `{v, event: "up", tx, gen}` once `wait_agent_state` has proved the new agent alive.
  - A launch counts as confirmed only when its `up` line exists (changed in review round 1).
  - A failed append prints a warning and never fails the launch.
  - Reason for a log and not only the run record: two launches can fall between two passes, and the runner sees only the last.
- Identity is the whole `spawn_gen` string, never its second, so two launches in one second stay apart.
- Automatic or by hand: `_fm_sr_relaunch` passes a fresh token in `FM_SPAWN_SESSION_PASS`, which the launch line keeps as `pass`.
  The runner takes the line carrying its own token, and opens the session on that line's `gen`.
  If the task record already names another launch, the next pass then sees a replacement as it does today.
- Reason for the model: split the choice inside `spawn_ledger_model_opts` into its own function, used by the ledger as now and by the launch line whether or not the model differs from the spec's.
  The ledger's output must stay byte for byte the same.
- Run record: every place that opens a session (first pass, replacement by hand, `_fm_sr_relaunch`) also writes `launch_gen`, `launch_at`, `launch_model`, `launch_why` and `launch_by` (`first`, `runner` or `hand`).
  They count only while `launch_gen` equals `gen`, because an older version would keep the keys and move `gen` on.
- Where the facts come from, in order: the launch line for that `gen`; else the task record, only while its `spawn_gen` equals that `gen`; else unknown.
  With no launch line, the runner's own reason is kept only for a session the runner launched.
- Row: `model` and `model_why` come from those facts, and a new member `launch: {gen, at, by, confirmed}` is added.
  A launch by control with no `up` line has `confirmed: false` and a null model, reason and `at`.
  `started`, `ended`, tokens, counts and `ended_by` stay as they are.
- A fix that posts done before the next pass: the closing branch still writes one row with today's window, now with the closed session's own model.
  The replacement has no row, so the report names it from the launch log on one line, "Launches with no session row", with its model and reason.
  The current open session's launch is never on that line.
  Reason for not giving it a row: that would split an accounting window and could add to the token and empty-session counts that stop a build, which "Left out" excludes.
- Report on older rows (no `launch` member): the file is never rewritten.
  A row that ended `relaunched-by-firstmate` shows its model as unknown, because that is the case known to hold the next model.
  Any other older row shows its recorded model, and one line lists those sessions as recorded before launches were kept.
  A null model prints `unknown`, and the `Models:` line leaves it out.
- A climb's report and rounds stay as they are.
- Test: `tests/fm-session-runner.test.sh`, `test_each_session_keeps_its_own_launch` (both sequences from Done when 1 through first, automatic and hand launches; a hand fix that posts done before the next pass; two launches in one second) and `test_no_model_is_claimed_without_its_launch` (missing model, failed launch, a launch never confirmed, older rows, a run record left by an older version).
  `tests/fm-control-relaunch.test.sh`, `test_a_session_build_logs_each_launch` (the real spawn and control write the lines, and a failed launch leaves none confirmed).
  `tests/fm-fleet-ledger.test.sh` as it stands proves the ledger is unchanged.
- Risk: data

### 2. Show the wait at each handoff

- Approach: the wait belongs to the session that was waited for, so it goes on the next session's row and the earlier row is never touched.
- Three times: idle (the earlier worker's final idle event), check (the pass's `now`), launch (`at` of the confirmed automatic launch).
  The ledger's `ts` is never used.
- Row member `handoff: {from_gen, idle_at, checked_at, launched_at, total_seconds, after_check_seconds, unknown}`, held in the run record until the row is written.
  `unknown` is a short plain reason when `total_seconds` is null.
  The first session has no `handoff`.
- `after_check_seconds` needs only a confirmed automatic launch no earlier than its check.
  It is shown by itself, labelled as the part after the check, when the total is unknown.
- `total_seconds` is given only when all of these hold, and is otherwise null, never 0:
  1. At the check the busy record is idle, from the harness's own source, with a normal turn end (the event list in `_fm_sr_finished_turn`, moved into one shared function).
  2. Its busy generation matches the sidecar and the `busy_gen` of the task record whose `spawn_gen` is the session being closed.
  3. After the exit, the sealed last record (below) has the same generation and is exactly one event later, and that event is `session-end`.
  4. No event of that generation was refused.
  5. Nothing else shows a later turn: `state/<id>.turn-ended` is no more than one second newer than the idle event, and `fm-worker-commits` has no later commit of that launch.
  6. idle <= check <= launch.
- Sealed last record: `bin/fm-busy-event.sh` `retire` and `arm` move the outgoing record to `state/<id>.busy-last`, under the writer's lock, before they remove or replace it.
  `arm` with no record to replace leaves the file alone, because `retire` has just written it.
  Reason: that is the only point where no later event of the old worker can land, and it needs no polling.
- Refused events: `apply` appends to `state/<id>.busy-missed` when the lock times out or the write fails for the current generation.
  Sealing copies that fact into `busy-last` as a second line and removes the file.
  The busy record's own format does not change, because an older reader rejects an unknown field.
- Why an event count and not the worker's identity: a resume and a second idle are two more events, so the sealed record is no longer one event later.
  An observation that stopped after the idle leaves no `session-end`, or a refused event, or a newer `turn-ended`, and each gives unknown.
  Claude's Stop hook touches `turn-ended` separately from the record, so that file still moves when the record's write is lost.
- What an exit posts, checked on Claude Code 2.1.358 with a private config folder: `/exit` fires `SessionEnd` and no `UserPromptSubmit`.
  Pi's extension posts nothing on exit, and Gemini posts its end twice, so their totals stay unknown.
  That is a missing end, not a fault to fix here.
- Report: one `Handoff wait` column at the end of the per-session table (`46s (16s after the check)`, `unknown (16s after the check)`, `unknown`, or `-` for a first session), and one summary line with how many automatic handoffs are fully timed, their seconds, and the reasons for the rest.
  The line says the wait includes the idle time before a session is acted on and any hold.
- Cleanup: add `busy-last` and `busy-missed` to both removal lists in `bin/fm-teardown.sh`.
- Test: `tests/fm-session-runner.test.sh`, `test_a_handoff_wait_is_given_only_when_seen_throughout`, with `settle-seconds` lowered, a stand-in clock, and the real busy writer: 100, 130, 146 gives 46 and 16; the spec's two real times give 16 and an unknown total; observation stopped after 100 with a hidden resume and an idle at 120 gives 16 only; one case per condition of Failure row 1; the same replay with another next model leaves the earlier row byte for byte the same.
  `tests/fm-busy-state.test.sh`, `test_a_replaced_worker_leaves_its_last_record` and `test_a_refused_event_is_kept_with_the_last_record`.
  `tests/fm-control-relaunch.test.sh`, one case that a real relaunch leaves the old worker's sealed record in place.
- Risk: concurrency

## Done when

- [x] 1. Bind each session to its own launch
- [x] 2. Show the wait at each handoff

## Review round 1

- [x] R1.1. A failed first launch is reported as a confirmed session
  - A `launched` line now says only that the launch was delivered, and carries the worker's `busy_gen`.
  - A launch of any kind is confirmed only by an `up` line: from `bin/fm-control.sh` as before, or added by a pass, a close or a report once that launch's own worker reported a turn or made a commit.
  - The busy writer notes the first turn of each worker in `state/<id>.busy-started`; the seed, firstmate's own events and an exit alone are not one.
  - A launch with no kept line (T3's unproven delivery) needs the same evidence, read through the task record while that still names it.
  - Reason for using a turn and not the terminal or a process check: it belongs to one exact worker, survives its replacement, and needs no polling.
  - Limits: a harness that reports no turns (Codex) is confirmed only by a commit or by `bin/fm-control.sh`; a build already running when this is installed shows an unknown first model unless its worker takes another turn or has a commit.

## The three known weak spots in the review handover

They stay as they are; this is how the new records behave in each.

1. A hand relaunch in the same second as the handover: the launch is matched by its whole identity, so its model is right whichever way the review logic decides.
   The wait is unknown, because the launch was by hand.
2. A missing `round_started` or `started`, or an unreadable `spawn_gen`: neither field is read by the new records.
   With no `spawn_gen` there is no identity, so the model and the times are unknown.
   With one whose epoch cannot be read, the model stands and the times are unknown.
3. A message landing between the idle check and the exit: the sealed record is more than one event later, so the total is unknown and only the part after the check is shown.

## Rules for both items

- The version before must read everything: only new members, keys and files; no meaning changes.
  It leaves `busy-last` behind at cleanup, which is one small file that nothing else reads.
- Update the headers of the scripts changed, `docs/configuration.md` "Session-by-session builds" (the rows and the report), and the list of files in `bin/fm-busy-lib.sh`.
- `tests/fm-session-runner-climb.test.sh` and `tests/fm-session-runner-judged.test.sh` are not edited, and should not need a run while a climb's output is unchanged.
- Give `tests/fm-session-runner.test.sh` a switch for running only the new cases, then run the whole file once at the end of the item.
- Expected size: about 300 lines of code and 400 of tests.
- Session 2 builds item 1, session 3 builds item 2 and opens the pull request.

## Risks

- A hook that Claude never starts, for one whole turn between two good events, leaves no trace unless that turn commits.
  No local record can rule it out without reading transcripts, which "Left out" excludes; say so in the pull request.
- `tests/fm-control-relaunch.test.sh` or a cleanup test may expect no busy file after a retire; check for that before changing `retire`.
- The reason split in `bin/fm-spawn.sh` sits next to the ledger's own words, so run the ledger test right after it.

## Rulings and changed assumptions

- No ruling is needed and nothing departs from the spec.
- Item 1, `via` in the launch log is `fresh`, `spawn` or `control` (the plan had only the last two), so a first launch is told from one by hand.
- Item 1, a launch with no kept line and no sign that its worker started shows an unknown model, even while the task record still names it, because nothing proves that agent came up.
  A build already running when this version is installed therefore has at most one row with an unknown model.
- Item 1, the run record also keeps `launch_confirmed`; a close reads the log again when it is 0, because the `up` line can land after a pass opened the session.
- Item 1, an unconfirmed launch with no row is counted in the report, never named as a model that ran.
- Item 2, a launch that never got past its seed record leaves no last record: nothing ran, and a dispatch that is rolled back then leaves no file behind.
- Item 2, the total also needs the exit's own time to fall between the check and the launch.
- Item 2, the runner's launch must have been kept with its own token; without that line the launch counts as not recorded, and neither time is shown.
- Item 2, the wait's test is two cases: `test_a_handoff_shows_its_wait` and `test_a_handoff_not_seen_throughout_shows_no_full_wait`.
- The spec's 100 and 130 are closer than the default 120-second settle time, so the replay lowers that setting for the test only.

## Log

- Session 1: plan only. Last good commit: 310622cc.
- Session 2: item 1 passes.
  Run whole, one file at a time, each split into parallel parts: `tests/fm-session-runner.test.sh` (115 calls), `tests/fm-control-relaunch.test.sh` (135) and `tests/fm-fleet-ledger.test.sh` (21).
  `FM_SR_ONLY='test_a test_b'` runs only the named cases of the first (session 3 put it in place of `FM_SR_LAUNCH_ONLY=1`).
  A first launch through the real spawn is proved in `tests/fm-fleet-ledger.test.sh`, `test_a_session_build_keeps_its_first_launch`.
  A split of `tests/fm-session-runner.test.sh` must keep `test_one_review` before `test_follow_ups_without_a_spec_link`, which uses a variable the first one sets.
- Lint: clean but for two SC2031 notes in `tests/fm-control-relaunch.test.sh`, which main has too (at its lines 3113 and 3415); say so in the pull request, do not fix them here.
  ShellCheck reaches its memory ceiling on `bin/fm-spawn.sh`, `tests/fm-session-runner.test.sh` and `tests/fm-fleet-ledger.test.sh`, and passes them on its retry without cross-file checks.
- `bin/fm-doc-audience-check.sh` names only `PROGRESS.md` as unclassified; main carries that file too.
- A climb's report was compared on one made-up climb with the code before and after: the same bytes.
- Session 3: item 2 passes.
  Run in parallel parts, one file at a time: `tests/fm-busy-state.test.sh`, `tests/fm-session-runner.test.sh`, `tests/fm-control-relaunch.test.sh`, `tests/fm-control.test.sh` and `tests/fm-busy-adapter-wiring.test.sh` whole; the cleanup cases of `tests/fm-teardown.test.sh` and the failed-dispatch cases of `tests/fm-backlog-atomicity.test.sh`.
  `tests/fm-session-runner-climb.test.sh` passes whole (49 cases).
  Lint: only the two SC2031 notes named above are left.
  A split must leave `$(dirname "$0")` alone: the stand-in scripts inside the tests use it.
- Session 4: review round 1, R1.1 fixed.
  Run in parallel parts: `tests/fm-session-runner.test.sh`, `tests/fm-busy-state.test.sh` and `tests/fm-busy-adapter-wiring.test.sh` whole; the launch cases of `tests/fm-control-relaunch.test.sh` and `tests/fm-fleet-ledger.test.sh`, and the busy cleanup case of `tests/fm-teardown.test.sh`.
