# Start a released build once when its Mac has room (part one) - build notes

Spec: jjtylr/ripplez#1289, "Firstmate: start a released build once when its Mac has room", part one as re-planned after https://github.com/jjtylr/firstmate/pull/133 failed four fix checks.
Branch: `fm/ripplez-1289-room-and-queue`, cut fresh from `origin/main` at 4a798185.
Delivery: direct-PR to jjtylr/firstmate, one PR whose body says `Closes jjtylr/ripplez#1289` and links https://github.com/jjtylr/firstmate/pull/133.
Build shape: session by session (vital: a stale record or two starters could start one build twice or on the wrong choice).
Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium. The line has no range, so the plan entries carry no Size or Model lines.
Sessions: session 1 plans (this file); sessions 2, 3 and 4 each build one item, in order 1, 2, 3.

## Words used here

- **Room**: physical room on one Mac: the share of processor time idle, free memory, and the 1-minute load average. A home's lane cap and a project's capacity are not room; they are limits of their own.
- **Root home**: the local root Firstmate home every local second mate's parent chain ends at (`fm_firstmate_root_home`). Machine-wide records already live in its `state/`: the lane admission lock, review turns, project capacity.
- **Room sample**: the one processor, memory and load reading of a Mac, kept in the root home's `state/.cpu-idle`.
- **Start queue**: the per-home record of approved, prepared work that a launch refused for capacity, which the home's watcher starts once when room opens.
- **Entry**: one task's record in the start queue. **Claim**: the directory that makes one starter the only one for an entry.
- **Tick**: one pass of the start queue, run by the home's watcher.
- **Personal Hold**: a Hold on a backlog item (a Bridge Hold reaches it through `bin/fm-bridge-hold-note.sh` and `bin/fm-captain-hold.sh`).

## What exists, and what this build takes from PR 133

On main today (unchanged since PR 133's merge base a8dae9ef in every file this build edits: `bin/fm-capacity.sh`, `bin/fm-spawn.sh`, `bin/fm-watch.sh`, `bin/fm-moves.sh`, `tests/fm-capacity.test.sh`; only `docs/configuration.md` moved, in unrelated sections):
- `bin/fm-capacity.sh` with a fixed lane cap and `min-cpu-idle`, `min-mem-free`, `max-load1` reads the processor-idle reading from each home's own `state/.cpu-idle` (`idle= secs= at=`), taken by `--sample-cpu` under that home's own sampler lock. Four homes on one Mac keep four readings taken at different minutes (31.12%, 44.70%, 24.82% and a stale 43.33% were seen) and can disagree whether the Mac is full. Memory and load are read live at each verdict, and an unknown memory or load reading adds no limit, so an unknown reading can admit.
- `bin/fm-spawn.sh` defers a fresh ship or scout with exit 75 for the Claude limits gate, project capacity (`config/project-capacity`), and lane capacity under the machine-wide lane admission lock `<root>/state/.lane-admission.lock` with review turns; the fresh spec copy (`fm_spec_snapshot_start`, which refuses a missing `build` label) and the backlog transition (which refuses a held or blocked item) come after, still under the lock. Every capacity deferral says "dispatch it again", and nothing does: a model turn or a hand-written retry script has to.
- The home's task-set lock is taken early in a fresh spawn (`bin/fm-spawn.sh` around line 2670) and held through publication; its role (`task-spawn`) is written a moment after the lock is taken (`fm_lock_set_role`, `bin/fm-wake-lib.sh:672`).
- The watcher polls every 15 s, publishes `state/lane-capacity.json` at most every 30 s and runs the review-turn retry scan; it never spawns.

From PR 133 at d84b869b (`git fetch origin fm/ripplez-1289-start-when-room`; never merge from it, push nothing there), copy only what the spec names. None of it counts as already passed: each copied test is run and shown failing before its code lands, and the reviewer checks it against the table.
- **Copy**: the room-sample code in `bin/fm-capacity.sh` (whole file at d84b869b: it has no reservation code; "reserve" in it is the captain's reserve flag); new `bin/fm-start-queue.sh` (whole file, minus the words "a tracking home's release choices" in its header and the `choice` reason's reservation meaning); `tests/fm-capacity.test.sh` (whole file); `tests/fm-start-queue.test.sh` (whole file; it has no reservation code); the capacity, queue and watcher parts of `tests/fm-start-when-room-replay.test.sh` and its measures; the mixed-version cases for these files (the `.cpu-idle` line, the `room` member, the queue records, the old watcher beside entries); `docs/configuration.md` "Lane capacity" changes and "Start queue" section, minus every reservation sentence.
- **Re-create by hand, not copied** (the spec does not name them, so they are written fresh, using PR 133's hunks only as a reading aid): the start-queue hooks in `bin/fm-spawn.sh` (`SPAWN_ARGV`, the claim guard before the task-set lock, `spawn_queue_wait` beside every capacity deferral, the lane gate's words split into full, unknown and lanes, the `room-at` note, the `ahead` priority recheck, the worker-choice check after the fresh spec copy, the `stage` note before provisioning, `started` after a hand-run success) and the one `start_queue_tick_detached` hook in `bin/fm-watch.sh`.
- **Never carried over** (part two, ripplez #1380): reservations, accepts, receipts, deliveries, `forward`/`receive`/`release-check`/`guard`, the interlock moves, the moves relay in the watcher, the reserved-builds rollback gate in `bin/fm-version.py`/`bin/fm-version.sh`, any reader of another home's moves record, `--task`/`--report-moved` on `fm-moves.sh launch`, and `tests/fm-move-forward.test.sh`. `bin/fm-moves.sh`, `bin/fm-control.sh`, `bin/fm-version.*` stay as on main.

## Rules for every session

- Tests first: write or copy the item's tests, run them against the code before the item (main's, or the previous item's), and record that each fails for the named reason; only then write the code.
- No tests and no lint on the shared build Mac this worker runs on. Run them on the test Mac named in the instructions through `bin/fm-offload.sh --kind tests -- <command>`, one at a time, only when that Mac's 1-minute load is under 24; have the job print `BASH_VERSION` (bash 5.3 at `/opt/homebrew/bin/bash`) and the source commit first. Respect the quiet window the instructions name. A timeout under load or a memory refusal is neither a fault nor a pass: run that test again when it is quiet.
- The offload copy has no Git history: for the mixed-version cases, pass the version before as an unpacked `bin/` (`FM_REPLAY_OLD_BIN`, made with `git archive origin/main bin`), or make the copy a Git repository with main as its base, as PR 133 did.
- Proof goes to the task folder outside the repository, never into the worktree.
- This repository is public: no machine names, home or route names, people, accounts, internal addresses or card text in code, tests, docs, commits, this file or the PR. Fixtures use neutral names.
- Leave alone the files other builds own: `bin/fm-pr-merge.sh`, `bin/fm-session-runner-lib.sh`, the fix check, `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh`, the alert drain, the outcome store, the review-request files. If an item needs one, stop with `needs-decision [on=firstmate]`. Nothing below needs one: holds are read, never written.
- `docs/configuration.md` and every changed script header must match what ships.
- Records this version writes stay readable by the version before (AGENTS.md "How we work"): each item names its records, and item 3 proves it.

## Plan

### 1. One room sample per Mac

Approach:
- Copy `bin/fm-capacity.sh` and `tests/fm-capacity.test.sh` from d84b869b.
- One sample per Mac, owned by the root home: `<root>/state/.cpu-idle`, taken by the existing `fm-capacity.sh --sample-cpu` under `<root>/state/.cpu-idle-sampler.lock`, so every local home starts at most one sampler and all of them read the same line. No second sampler: the existing one is moved, not duplicated.
- The line keeps its old fields and adds the other readings of the same minute, taken at the end of the processor window: `idle=<pct> secs=<window> at=<epoch> mem_free=<pct> mem_measure=<memorystatus|meminfo> load1=<x> cores=<n> v=2`. The version before reads only `idle`, `secs` and `at`.
- The processor window counts only when `top` finished and printed its second reading; a run cut off, failed or short of its second reading gives no sample. The window is bounded (`FM_CPU_IDLE_SAMPLE_GRACE`, 30 s past the window, through `bin/fm-timeout-lib.sh`).
- A home with `min-cpu-idle` judges `min-cpu-idle`, `min-mem-free` and `max-load1` from that one sample, so homes judging the same minute agree. Every other check stays as it is and still refuses on its own: the live memory floor, disk, a fresh pressure beat (its level, battery, memory, disk and load), the captain reserve, the home's lane cap. Per-project limits (`config/project-capacity`) and per-home lane caps keep their own refusal words.
- Unknown is not full. A required reading that is missing, older than `FM_CPU_IDLE_MAX_AGE` (180 s), dated in the future by any margin, unparsable, out of range, or lacking its window or memory measure makes the decision `unknown` with reason `unknown: <reading> <missing|stale Ns (limit Ns)|invalid|unreadable (why)>`. It starts the one bounded refresh (one detached sampler) and defers with exit 75; it never admits. `fm_review_turn_pressure` keeps treating unknown as not machine-full.
- The published `state/lane-capacity.json` gains a `room` member, only with `min-cpu-idle` (a plain fixed cap's document stays byte-identical), and the report a `Room:` line: `sample_at, window_s, age_s, cpu_idle_pct, mem_free_pct, mem_measure, load1, cores, thresholds {min_cpu_idle, min_mem_free, max_load1}, lanes {home, cap, machine}, decision room|full|unknown, reasons[], next_check_at, source "root-sample", monitor {read: false, reused: [], differences: [...]}`.
- The machine monitor's minute readings are not reused, because no measure matches: firstmate's limit is the share of processor time idle over one 60 s `top -l 2` window, `kern.memorystatus_level` (or MemAvailable/MemTotal) as percent free, and the 1-minute load average; the monitor gives cores in use averaged over 1 and 5 minutes, a 60-minute peak, free GB, pressure and swapping. The `room.monitor.differences` list, the header and docs/configuration.md "Lane capacity" name each source, unit and window. The start limits stay firstmate's own: 25% idle, 20% free memory, load under 48.
- The sampler rings the doorbell of every local home holding a start-queue entry when it writes a sample; inert until item 2 adds entries, kept because it is part of the copied file.

Decisions and reasons:
- The root home's state rather than a new shared directory: machine-wide records already live there and every local home resolves it.
- Extend the existing line rather than a new file: one sampler, one record, and the version before still reads it.
- Memory and load sampled with the processor window rather than live at each verdict: the spec asks that all homes agree on the same fresh sample.
- A home on this version whose root home still runs the version before reads a line with no memory or load reading: that is `unknown` (missing), so it never admits on half a sample; the new sampler, started by the bounded refresh, writes a full line into the same file. Item 3 proves this case.

Table rows under this item:
- Room sample missing, stale, from the future, malformed, out of range, or a window that never finished: unknown, never admits, one bounded refresh (passing, session 2). Tests: `tests/fm-capacity.test.sh` `test_room_unknown_readings` and `test_room_sample_needs_a_finished_window`. The queue half (the entry stays queued with the reason) is item 2's `test_an_unusable_reading_after_the_bounded_refresh_stays_queued`.

Test: `tests/fm-capacity.test.sh`, all of it, with these named cases: `test_room_sample_is_shared_by_local_homes` (four homes under one root with old readings 31.12, 44.70, 24.82 and a stale 43.33 all report the same processor idle and the same decision once one root sample exists), `test_room_limits_either_side` (24.9 refuses and 25.0 admits; 19.9 refuses and 20 admits; 47.9 admits and 48 refuses), `test_room_unknown_readings`, `test_room_sample_needs_a_finished_window`, `test_room_keeps_every_other_check`, `test_room_reads_no_monitor` (one sample runs one processor window and calls no network tool or other sampler), `test_room_document_and_report` (every listed field, sample time and next check against the expected clock), `test_fixed_cap_document_has_no_room`, `test_cpu_idle_start_limit` (rewritten), plus one new case, `test_the_watchers_share_one_sample_and_admission_reads_it_under_the_lock` (the real watchers of a root home and a second mate take the one sample with no hand step; the mate's spawn-gate verdict reads the root's reading, not its own old 44.70%, while the lane admission lock is held; adapted from PR 133's queue test G9 without the queue). Run once each beside it: `tests/fm-review-turns.test.sh`, `tests/fm-lane-capacity-integration.test.sh` (load-sensitive: run when quiet).
Records: `<root>/state/.cpu-idle` (extended line), `state/lane-capacity.json` (`room` member with `min-cpu-idle` only); a second mate's own old `state/.cpu-idle` is left in place and no longer read.
Risk: concurrency (several homes and one sampler share one record).

### 2. Start each queued build once when room opens

Approach:
- Copy `bin/fm-start-queue.sh` and `tests/fm-start-queue.test.sh` from d84b869b; re-create the `bin/fm-spawn.sh` hooks and the `bin/fm-watch.sh` tick hook listed above, without any reservation hunk.
- Entry, one per task in the owning home, `state/start-queue/<task>.entry`, key=value written whole through a temporary file and `mv` (record shape in the `fm-start-queue.sh` header). `bin/fm-spawn.sh` notes it when a fresh ship or scout defers with exit 75 for room (full), an unknown reading, the home's lanes, project capacity, the lane admission lock or a review turn, and only after the brief and dispatch record passed and its backlog item exists and is dispatchable (approved, prepared work). The deferral says whether the entry was recorded. A task that already has its record is never queued.
- The watcher runs one detached `fm-start-queue.sh tick` per poll when an entry exists (one glob when none). A room or unknown wait is due only on a root sample newer than the one it was last tried on (one try per sample, never a loop); lanes, project, lock or turn waits after 30 s; other waits after 300 s. The sampler's doorbell brings a fresh sample with room to the watcher within seconds, inside 30 s.
- Order: the live review turn's holder first; open Sooners (`fm-moves.sh pick --no-record`), then the oldest refusal; a room wait yields to an older room wait in another local home whose watcher beat in the last 45 s, unless that one is held, blocked or already tried on this sample. A queued spawn asks `fm-start-queue.sh ahead` under the lane admission lock and defers (`priority`) when another entry should go first.
- One start: the tick claims the entry (`mkdir <task>.claim`, holding the tick's pid, then the run's, then the spawn's own `spawn-pid`), sets `state=starting`, and starts the run detached; the run executes `bin/fm-spawn.sh` with the recorded arguments, bounded. A hand-run spawn of the same task defers while a claim is live or awaits settling. The spawn writes `stage` in the claim before it creates any endpoint, local copy or record.
- Under the existing locks the spawn rechecks everything again: room (item 1), the dispatch record and the home's own moves (current authorization), the fresh spec copy's `build` label, holds and blocked state (backlog transition), priority (`ahead`) and review turns.
- Worker choice resolved and recorded as part of the launch: a queued spec build reads the spec's `Models:` line from the fresh copy taken at that start: the planning model and effort for the first session of a session-by-session build, otherwise the build model and effort; on the recorded harness when this home's dispatch rules run that model there; says what it changed; records harness, model, effort and account in the task record and ledger as any launch does. A Bridge model move and a recorded `--dispatch-override` stand. A missing or unreadable `Models:` line, or a model the rules do not run there, fails the entry naming the missing fact; nothing falls back.
- Outcome: exit 0 moves the entry to `done/` and queues one `check: queued-start <task> started` wake (firstmate confirms the worker as after any spawn); exit 75 queues it again with the new reason; a hold that landed while it waited sends it back skipped; any other exit fails the entry with the spawn's last error line and queues one `check: queued-start <task> failed: <fact>` wake to the owning home.
- Restart safety: an entry left `starting`, or left with a claim, whose tick, run and spawn are all gone is settled before any retry: a task record no older than the claim with its backlog item In flight means it started; no newer record, no `stage` and a Queued item means nothing was made, so it waits again; anything else fails as "start uncertain: <what was found>" and is never retried blind.
- The ledger's existing `waiting fm:capacity` record stays open while queued; nothing new in the ledger contract (ripplez#1271 owns wait attribution).
- Docs: docs/configuration.md "Start queue" (from PR 133, minus reservations) with cross-references from "Lane capacity" and "Project capacity"; headers of `fm-start-queue.sh`, `fm-spawn.sh`, `fm-watch.sh`.

New beyond PR 133, each for a table row PR 133 did not probe:
- A damaged entry (empty, `null`, truncated, missing or wrong `v`, `task` not its file name, unknown `state`, `argv` not a non-empty JSON array of strings, a timing field not a number) is never started, claimed, ordered ahead of another, or counted by `ahead`/`yields_to_older`; the tick queues one `check: queued-start <task> unreadable: <why>` wake per damaged content (keyed on the task and the file's checksum), so it is reported once. A later capacity refusal of the same task rewrites the entry whole (keeping `first_refused_at` only when it reads as a number).
- A GitHub label or body read that blocks, fails or is missing launches nothing and is recorded for the next pass: under a claim, the spawn's spec-copy stops `spec-read` and `spec-label` write their reason kind (`spec`) to `FM_START_QUEUE_REASON_FILE`, and the tick keeps the entry queued with the spawn's reason, due again after the 300 s back-off. `spec-shape` and `spec-items` (the spec changed under the build) stay real failures. The queue's run bounds the read with a shorter `FM_SPEC_SNAPSHOT_WINDOW_SECS` (one or two tries) so a background start does not hold the machine-wide lane admission lock for the hand-run 180 s window.

Added by the architect's confirmation of this plan (applies to item 2; item 1 unchanged):
- Repeated receipt, same home: the same release reaching the same home twice (a repeated Bridge move note, a repeated dispatch of the same task, a note replayed after a restart).
  - One entry per task under its stable id, looked up and written under the lane admission lock, so two receipts at the same moment cannot both pass find-or-create; a second receipt finds the entry and changes nothing.
  - The entry never carries account or level choices; the launch resolves the worker choice from the current moves, so a later receipt with a newer choice only finds the entry.
  - A receipt after the task started, finished, was spawned and lost (uncertain; reconciled first, as the crash-after-spawn row says), or was stopped by a Hold creates no entry and starts nothing.
  - An existing entry or task record that cannot be read (damaged, null, truncated): the receipt starts nothing, never writes a fresh entry over it, and it is reported once to the owning mate. Only a truly absent file counts as missing; a failed read never counts as no entry. (This replaces the earlier "a later refusal rewrites a damaged entry whole".)
  - Test: `test_a_repeated_receipt_makes_one_entry_and_at_most_one_start`: the same note twice in a row, two at once, one replayed after a restart, one after the start, one over a damaged entry; each shows one entry and at most one start.
- GitHub label or body read:
  - Read under the existing lock in this attempt only; a read from an earlier pass never counts.
  - Its own bound: 20 seconds (`FM_SPEC_SNAPSHOT_WINDOW_SECS` for a queued start), well under the hand-run 180 s wait; stated in the docs and header.
  - Blocks, times out, raises, fails or returns nothing: release the lock at once, start nothing, keep the entry queued with the exact reason.
  - Each distinct reason reported once, not every pass; the 300 s retry applies to that entry only, and other eligible entries keep their turn and the 30 s start on fresh room.
  - Read succeeds with a no (label gone, or the body hash no longer the signed one): a real refusal, not transient: not started, keeps that reason, reported once to the owning mate, eligible again only on a fresh read that matches.
  - Probes, failing first: a read hung past 20 s, an error exit, an empty reply, the label removed, the body changed; each shows the lock released, nothing launched, the entry queued with its reason, and a hand start waiting on the lock still getting it. These extend `test_a_failed_or_missing_spec_read_launches_nothing_and_waits`.

Decisions and reasons:
- The watcher runs `bin/fm-spawn.sh` itself, through the claim: no model polling, no remembering, and the spawn stays the one launcher, so every existing check still applies.
- Per-home queue with a machine index in the root home: only the owning home may start its own task (authority), while the index gives one machine-wide order.
- A start with unclear evidence is never retried automatically: a duplicate start is worse than a short wait for firstmate.
- "A repeated receipt", in this same-home part, is the same release reaching the home twice (a repeated Bridge note or a repeated dispatch of the same task): it finds the entry or the task's record and neither queues nor starts the task again. Receipts between homes are part two.
- The queue's lock list stays as PR 133 had it (lane admission lock as exit 75 `lock`; the worktree-pool and project locks and a task-set lock held by another spawn waited out by their words), because item 3 must reproduce the replay flake on this code before fixing it.

Table rows under this item:
- Admission lock or worktree-pool lock held: wait again, not failed. Test: `tests/fm-start-queue.test.sh` `test_a_held_admission_or_pool_lock_waits_again` (PR 133's `test_a_busy_project_lock_is_waited_out_not_failed`, extended: the lane admission lock held past its bound and the project's worktree-pool lock held by another spawn each leave the entry queued with that reason, no failure wake).
- Queue entry file damaged, null or truncated: not started, reported once. Test: `test_a_damaged_entry_is_never_started_and_reported_once` (new).
- Spawn crash after spawn: uncertain, settled before any retry. Tests: `test_a_start_cut_off_at_each_boundary_is_never_doubled` (real queued launches killed with `kill -9` while the endpoint is made, after the provisional record, and with only the run killed) and `test_a_stranded_claim_is_settled_and_a_new_tick_lock_is_kept`.
- The spec's Models line missing: fails, naming the missing fact, no fallback. Test: `test_a_queued_spec_build_launches_on_its_plan`, with a new case for a copy with no `Models:` line at all (fails with "Models line" in the notice, no start).
- GitHub label or body read blocks, fails or is missing: nothing launched, reason recorded for the next pass. Test: `test_a_failed_or_missing_spec_read_launches_nothing_and_waits` (new; a stand-in `gh` that hangs past its bound, exits non-zero, and returns the issue without its `build` label: each leaves no task record, the entry `queued` with the reason, no failure wake, and the next due pass reads again; with the label back it starts once).
- The room sample row's queue half: `test_an_unusable_reading_after_the_bounded_refresh_stays_queued`.

Test: `tests/fm-start-queue.test.sh`, all of it: PR 133's 25 cases (among them one entry per refusal and one try per sample, fresh room starting it once within 30 s, racing ticks and a hand spawn starting it once, a personal Hold keeping it queued and visible, an unknown reading keeping it queued, Sooner then oldest, home and project limits apart from room, the review turn's holder tried first, a started task never queued again, only approved work queued and a failed write said, the watcher skipping to the next eligible entry within 30 s and rechecking room and holds under the lock with no model wake while waiting, a future sample time never holding the queue) plus the three new cases above and a repeated-dispatch case in `test_a_started_task_is_not_queued_again`. Run once each beside it: `tests/fm-project-capacity.test.sh`, `tests/fm-review-turns.test.sh`, `tests/fm-capacity.test.sh`.
Records: `state/start-queue/<task>.entry`, `state/start-queue/<task>.claim/`, `state/start-queue/done/`, `<root>/state/start-queue-index/`; all new paths the version before never names.
Risk: concurrency (several watchers, the queue's runs and hand-run spawns race for one start).

### 3. Replay the local path, the flake, mixed versions

Approach:
- New `tests/fm-start-when-room-replay.test.sh`, local builds only, from PR 133's replay with every reservation step removed: a root home and a local second mate run their real watchers (re-armed after each notification as supervision does), with stand-in `gh`, probes, `top` and terminal, controlled sample files, no real worker. Local builds `lb` (root), `l2` (root), `hb` (root, given a personal Hold through a real Bridge Hold note before the opening) and a waiting review `rv` (mate). Steps: dispatch on a full Mac (each refused once and kept in the queue); restart both watchers (entries survive); no busy loop while full (tries per sample counted); a stand-in local retry script racing the queue, then retired; one opening with the review waiting (review turns on: the review takes it); recovery (only the queue starts the builds); a repeated dispatch after the starts.
  Assertions: one actual start per valid task, none for `hb` and no session after its Hold, the review first, no busy loop, each build started by the queue within 30 s of the sample its own start judged under the lock, no false failure wake.
  Measures printed, each from its own record: time truly capacity-blocked (first full verdict `first_full_at` to the fresh sample its start judged `room_seen_at`), apart from time on an unknown reading and on other waits, and time from fresh room to start (`room_seen_at` to the start).
- The flake, before any fix. At PR 133's head the replay once failed with `lb` `failed` instead of `queued` after the watchers stopped; the failure was not dumped, and a rerun passed. Leading cause from the code: `bin/fm-spawn.sh` takes the home's task-set lock and writes its role a moment later; a second spawn in the same home that meets the lock inside that gap refuses with "locked by another operation" (exit 1), and the queue's run waits again only for the words "locked by another spawn", the Treehouse slot words and the project-lock words, so it fails the entry. In the replay `lb` is the entry the queue tries while the test's own hand spawns of other root tasks run, so the first assertion on `lb`'s state after the restart is where it shows. Other candidates the session must rule in or out: "locked by a forced teardown", a backlog-transition contention error, and a spec-read failure.
  Steps: (1) the replay dumps every entry with `error=` on any failed assertion; (2) a deterministic probe per candidate against item 2's code (for the leading one: hold the home's task-set lock with a live owner and no role while a queued start runs, and assert the entry stays `queued`), each run once to see which leaves `failed`; (3) the replay at item 2's code on the test Mac up to ten times or until a failure, to match the dumped `error=` to a probe. Record the cause with that evidence. If the replay does not fail again, the PR says so and names the cause from the probe and the code path, and claims no more.
  Then the fix, chosen over more words in the list: under a claim, `bin/fm-spawn.sh` writes reason kind `lock` to `FM_START_QUEUE_REASON_FILE` for every lock-contention refusal (task-set lock of any role, project lock, Treehouse slot, lane admission bound), and the run waits again on that kind, not on wording.
  Test: `tests/fm-start-queue.test.sh` `test_a_queued_start_meeting_a_busy_task_set_lock_stays_queued` (name final once the cause is confirmed), failing first at item 2's code.
  Then the replay passes five runs in a row at one head; one failure starts the count again, and a pass on a rerun proves nothing.
- Mixed versions and rollback for these files, `test_the_version_before_reads_the_records_and_versions_mix` (PR 133's capacity, queue and watcher cases, none of its reservation ones), against main's `bin/` (`FM_REPLAY_OLD_BIN` or the merge base): the version before judges the new sample line the same (admit at 30.5% idle, defer at 20.5%); it publishes beside a document with `room`; its watcher runs beside queue entries and starts nothing, leaving them as they were; its spawn of a queued task by hand starts it once and this version then settles the entry as started; a root home on the version before writes a three-field line and this version reads it as unknown, never admits, and is full again after its own sampler writes; roll forward: this version starts the queued work once from what the version before left.
- Retiring local retry scripts: docs/configuration.md says the queue replaces them and that one left running costs a waiting review its turn (from PR 133).

Decisions and reasons:
- Stand-ins for GitHub and the terminal: no live launch, no live Bridge, no real build.
- The flake is fixed by a typed reason rather than by adding the missing words: the table says a held lock waits again, and matching words is what let a new wording turn a wait into a failure.

Table rows under this item:
- Watchers stop mid-replay: build `lb` failed instead of queued. Reproduced by `test_a_queued_start_meeting_a_busy_task_set_lock_stays_queued` (or the probe the evidence points to) first; then `tests/fm-start-when-room-replay.test.sh` `test_the_whole_path_starts_each_local_build_once` passes five runs in a row at one head.

Test: `tests/fm-start-when-room-replay.test.sh` (`test_the_whole_path_starts_each_local_build_once`, `test_the_version_before_reads_the_records_and_versions_mix`) five times in a row at one head, plus the reproduction test, plus items 1 and 2's test files once more only if this item changed their code.
Risk: concurrency.

### Before the PR (after item 3)

Merge main into the branch; at the final head run once each the test files this branch added or changed, then `bin/fm-lint.sh` in four parts (one whole run has passed its 45-minute limit), all on the test Mac. Lint findings in files identical to main are listed, not fixed. `bin/fm-doc-audience-check.sh` on the changed docs. The PR says `Closes jjtylr/ripplez#1289`, links PR 133, claims only what the probes show, says why the machine monitor's figures differ from firstmate's start limits, and lists the timings.

## Done when

- [x] 1. One room sample per Mac
- [ ] 2. Start each queued build once when room opens
- [ ] 3. Replay the local path, the flake, mixed versions

## Sessions

- Session 1 (plan, claude-opus-5-5 high): read the spec, PR 133's notes, code and failed check, and main's code; wrote this plan; nothing built. The spec body matched its signed checksum.

- Session 2 (build item 1, claude-opus-5-5): confirmed the spec body still matches its signed checksum.
  Copied `bin/fm-capacity.sh` and `tests/fm-capacity.test.sh` whole from d84b869b (no reservation code in either; main had not moved in either file), and the "Lane capacity" paragraph of docs/configuration.md (only the min-cpu-idle paragraph; the start-queue cross-references wait for item 2).
  Wrote the new case `test_the_watchers_share_one_sample_and_admission_reads_it_under_the_lock` in `tests/fm-capacity.test.sh`: the real watchers of a root home and a local mate keep one sample in the root, and a real `bin/fm-spawn.sh` in the mate defers on the root's 10.0% reading (not the mate's own 44.70%), with the gate's live memory probe run only while the lane admission lock is held, and nothing launched.
  Tests first, on the test Mac with main's `bin/fm-capacity.sh` swapped in: every room case failed for its named reason (no shared sample, four samplers taking four readings, the old load-against-cores words, no `room` member, a three-field line, no sample in the root home).
  Then on the new code: `tests/fm-capacity.test.sh` passed whole (28 cases, 89 s); `tests/fm-review-turns.test.sh` passed (507 s; its version-before case skips in the offload copy); `tests/fm-lane-capacity-integration.test.sh` passed (63 s; its fixed-cap baseline case skips because the offload copy has no history, and `test_fixed_cap_scenarios` pins fixed-cap output instead).
  What went wrong on the way: the first integration and review-turn runs refused because the offload copy has no Git history, which the spawn's publishing check needs; the job now makes its copy a Git repository first. One integration run failed its burst case on the test Mac's own memory-pressure warning (unfaked host reading, code unchanged from main); rerun when quiet, it passed.
  Note for the PR: `bin/fm-doc-audience-check.sh` reports `PROGRESS.md` as unclassified; decide before the PR whether the notes file leaves the branch or is classified.

Last good commit: the item 1 commit (see `git log`).
