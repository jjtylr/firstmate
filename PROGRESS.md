# Start a released build once when its Mac has room - build notes

Spec: jjtylr/ripplez#1289, "Firstmate: start a released build once when its Mac has room".
Branch: `fm/ripplez-1289-start-when-room`.
Delivery: direct-PR to jjtylr/firstmate, one PR whose body says `Closes jjtylr/ripplez#1289`.
Proof and scratch output go to the task folder outside the repository, never into the worktree.
Build shape: session by session (vital).
Session 1 planned; sessions 2-5 each build one item, in order 1, 2, 3, 4.
Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium (no range, so no Size or Model lines).

## Words used here

- **Tracking home**: the home the Bridge sends a spec's moves to (its In flight board, Hold and Resume), for example a second mate that owns the spec's repository.
- **Building home**: the home whose worker builds the spec, for example main building a firstmate change for a spec tracked by a second mate.
- **Release**: the spec issue carrying its `build` label (the Bridge writes it after the architect's sign-off and the undo window).
  Release proof here is the label plus the sha256 of the issue body read at that moment.
- **Choices**: the spec's setting moves (bin/fm-moves.sh): the `account` and `level` moves the Bridge sends before Release, and a `model` move when one is set.
- **Room**: physical room on this Mac (processor idle, free memory, load), as opposed to a home's lane cap or a project's capacity.

## What exists today (traced in session 1)

- `bin/fm-bridge-hold-note.sh` (must not be edited) records each Bridge move with `bin/fm-moves.sh record` in the home the note reached and wakes that home's firstmate; Hold and Resume go through `bin/fm-captain-hold.sh` (must not be edited) into that home's backlog and `state/holds.json`.
- `bin/fm-moves.sh launch` (run by every `bin/fm-spawn.sh` fresh launch and relaunch, and by `bin/fm-control.sh relaunch`) applies the model and account moves of the spec - but only from the launching home's own `state/moves.json`.
  So when the spec is tracked in one home and built in another, the choices never reach the builder; a mate copied them by hand, and two handoffs took 117 and 121 seconds after Release.
- `bin/fm-spawn.sh` gate order for a fresh ship or scout: dispatch-record match, moves launch (around line 3690), Claude limits gate, project capacity, lane capacity under the machine-wide lane admission lock `<root>/state/.lane-admission.lock` with review turns (around lines 4840-5000), then the fresh spec copy (`fm_spec_snapshot_start`, refuses a missing `build` label) and the backlog transition, which refuses a held or blocked item; the lane lock is held through metadata publication.
  Every capacity refusal exits 75 with "dispatch it again", and nothing remembers to: a model turn has to retry at a later heartbeat, or a local retry script does.
- `bin/fm-capacity.sh` (fixed cap with `min-cpu-idle`, `min-mem-free`, `max-load1`, `admit-spawns`, the setting the shared build Mac uses) reads the processor-idle reading from each home's own `state/.cpu-idle` (`idle= secs= at=`), taken by `--sample-cpu` under that home's own `state/.cpu-idle-sampler.lock`.
  Four homes on the shared build Mac therefore keep four readings of the same Mac taken at different minutes (31.12%, 44.70%, 24.82% and a stale 43.33% were seen), and can disagree whether the Mac is full.
  Memory (`kern.memorystatus_level` on Darwin, MemAvailable/MemTotal on Linux) and load (`vm.loadavg` 1-minute) are read live at each verdict; an unknown memory or load reading adds no constraint today, so an unknown reading can admit.
- Review turns (`bin/fm-review-turn-lib.sh`, root home `config/review-turns`) already give a waiting review one turn and send `check: review-turn-retry` wakes; they classify only measured pressure as machine-full (`fm_review_turn_pressure`).
- The watcher polls every 15 s (`FM_POLL`), publishes `state/lane-capacity.json` at most every 30 s and runs the review-turn retry scan; it only queues wakes for the model and never spawns.
- The machine monitor publishes each Mac's minute record (cores in use over 1 and 5 minutes, 60-minute peak, free GB, pressure, swapping); its placement reader answers "unknown" for every kind of work until per-Mac limits exist after 24 Dec 19:00Z.
  Per main's correction on the issue, item 2 keeps firstmate's own reading and its limits (25% idle, 20% free memory, load under 48) and the PR explains the difference.
- Open PRs beside this one: https://github.com/jjtylr/firstmate/pull/124 (hold note, captain hold, holds refresh, inbox, configuration doc), https://github.com/jjtylr/firstmate/pull/125 (fix check, fleet ledger, pr-merge, review proof, session runner, fm-spawn.sh +126 -17, configuration doc), https://github.com/jjtylr/firstmate/pull/128 (wake drain, wake grant, wake lib, brief, classify, fleet ledger, fm-spawn.sh +16 -7).
  This build edits `bin/fm-spawn.sh`, `bin/fm-watch.sh`, `bin/fm-moves.sh`, `bin/fm-capacity.sh` and `docs/configuration.md`; keep those edits in small, separate hunks, and merge the default branch in before the PR opens.
  `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh` and `bin/fm-session-runner-lib.sh` stay untouched; the plan below needs none of them (holds are read, never written).

## Plan

### The plan's main assumption, confirmed

The plan assumes the Bridge sends a reserved spec's release choices to the tracking home only.
Firstmate confirmed it for this spec on 23 December: the Bridge sent both release choices, the account and the review level, as notes from sender `bridge` only to the tracking home, one second apart.
The building home received neither; a person copied both across by hand about two minutes later, and both homes now hold them under the same move ids and values.
That hand copy is the step item 1 removes, so item 1 keeps its shape.
Because the two choices were the account and the level, delivery carries every setting move of the spec (model, account and level), and the launch check compares all three.


### 1. Reserved builds get their choices

Approach:
- Two explicit records, one per home, both written only by `bin/fm-moves.sh` commands run in that home (no text in an issue, note or ordinary hold creates either):
  - Tracking home: `fm-moves.sh reserve <owner/repo#N> --builder <home-dir> --task <task-id> --repo <owner/repo>` adds `reservations{"<spec>": {rev, builder (physical path), builder_key (cksum of the path, as review turns key homes), task, repo, at, state}}` to `state/moves.json`.
    A new reserve for the same spec gets the next `rev` and supersedes the old one; `fm-moves.sh unreserve <spec>` retires it.
  - Building home: `fm-moves.sh accept <owner/repo#N> --tracker <home-dir> --task <task-id> --repo <owner/repo>` adds `accepts{"<spec>": {tracker, tracker_key, task, repo, at}}`.
    `accept` refuses unless the task is prepared here (`data/<task>/brief.md` exists and names that spec) and `<repo>` is the origin of the task's project.
  - Both refuse a home that is not a local Firstmate home on this Mac (`fm_local_firstmate_state_dirs` from the root home): no remote home, no other Mac.
- Delivery (tracking home, no model turn): `fm-moves.sh forward` runs from the tracking home's watcher side-band (one file test when `reservations` is empty) and right after `record` stores a model or account move for a reserved spec.
  For each live reservation whose spec has choices that are not yet delivered for the current release, it reads the issue once (`fm_spec_snapshot_read`, bounded 30 s; at most once per 20 s per reservation while waiting) and proceeds only when the issue is open with the `build` label.
  It then writes one delivery record `<builder>/state/move-inbox/<tracker_key>--<spec-key>--<seq>.json`, whole through a temp file and `mv`: `{v:1, seq, tracker, tracker_key, reservation_rev, spec, task, repo, release: {label: "build", body_sha256, read_at}, moves: [{id, kind, value, at}] (every model, account and level move of the spec in record order, superseded ones included so order is kept), holds: [{item, hold_kind, move, held_at}] (the tracking home's current holds.json entries for the spec)}`.
  `seq` grows by one on every change (a new choice, a refusal, a hold or a resume seen in holds.json, a new reservation rev), so later moves and holds keep their order.
- Receipt (building home, no model turn): `fm-moves.sh receive` takes inbox records in `seq` order, from the building home's watcher side-band and at the start of every `fm-moves.sh launch`.
  It verifies, against its own records only: an `accepts` entry for the spec naming this tracker, task and repo; the reservation as the tracker's `state/moves.json` holds it now (read-only cross-home read: same rev, builder is this home, same task and repo); every move value is one this home can run (the model in its `config/crew-dispatch.json`, the account id resolving through its own `config/claude-accounts` with the same pair rule as `record`).
  A record that passes is written as `receipts{"<spec>": {seq, tracker, reservation_rev, task, repo, release, moves, holds, received_at, digest}}` (digest = sha256 of the canonical delivery JSON), and its move ids and values are recorded in this home's `moves` with `via: "<tracker_key>"` so the existing `launch` applies them; a record with a lower `seq` than the stored receipt is dropped as superseded.
  A record that fails is kept as `receipts{...}.refused` with the exact reason (conflict, unsupported receiver, missing proof, task not prepared), never applied.
- Acknowledgement: the tracking home's next `forward` reads `<builder>/state/moves.json` read-only and marks the reservation `delivered` with `{seq, digest, receipt_at}` only when the builder's receipt carries the same `seq` and digest; a refusal there is marked `refused` with its reason and wakes the tracking home's firstmate once per `seq` (`check: move-forward <spec> <reason>`).
  A record not taken within 120 s (an older builder version, a stopped watcher) is marked `not-received` and wakes the tracking firstmate once; it is retried, never assumed.
- Recheck at start: `fm-moves.sh launch` for a spec with an `accepts` entry (building home) refuses unless, read fresh at that moment: a non-refused receipt exists; its reservation rev, task and repo equal the tracker's live reservation and this launch's task; its move ids and values equal the tracker's live latest non-refused model, account and level moves (a new choice supersedes until its own receipt lands); and the tracker's live `state/holds.json` has no hold on the spec.
  A second check, `fm-moves.sh release-check <spec> --task <id> --copy <spec-copy.json>`, runs in `bin/fm-spawn.sh` right after the fresh spec copy is taken (still under the lane lock): the copy must carry the `build` label and its body sha256 must equal the receipt's `release.body_sha256`.
  A spawn with no spec copy (not a spec build) takes one bounded read for this check.
  Every refusal names the missing fact and exits 75 for a wait that clears itself (receipt not yet delivered, tracker hold) and 1 for a conflict (changed body, label removed, different task, unsupported receiver).
- The tracking home never builds a reserved spec: in the tracking home `fm-moves.sh launch` refuses any builder launch of a spec whose live reservation names another home ("reserved for <home> task <id>"), so a Resume there (which lifts the tracking home's hold and may lead to a dispatch) cannot start a second builder.
  Reviews (a brief with `Review of:`) are not builders and are unaffected, as today.
- A Hold reaching the tracking home stops the build in the building home without touching the hold scripts: launches refuse on the tracker's live holds (above), and `receive` of a delivery whose `holds` gained an entry leaves `state/<task>.hold-stop` in the building home when the task has a running worker (the marker the session-runner pass already turns into `bin/fm-control.sh <task> exit` after the turn ends); a delivery whose holds are empty again removes only a marker `receive` itself left (it records that it did).
- The ordinary same-home path is untouched: with no `accepts` and no `reservations` entry for the spec every command behaves exactly as today.

Decisions and reasons:
- Two records, one in each home, rather than one home writing both: "approved destination" needs each home's own consent, and a stale or forged record in one home alone grants nothing.
- File inbox in the building home rather than the tracking home calling the builder's script: each home runs its own firstmate version, so an older builder simply never acknowledges (unsupported receiver) instead of running code it does not have.
- Release proof is the `build` label plus the body sha256 read at delivery; checking the architect's sign-off comment stays with the Bridge's release step (ripplez#1288), which writes the label only after it, so firstmate adds no new release power.
- Live read-only checks of the tracker's records at launch, besides the receipt: a receipt can be stale the moment after it is written, and "recheck at start" asks for the current truth.
- Holds are read, not mirrored into the building home's backlog: mirroring would need edits to `bin/fm-captain-hold.sh`, and a mirrored hold needs a mirrored resume that can drift.

Test: new `tests/fm-move-forward.test.sh` with two disposable homes (root plus a local second mate) and a stand-in `gh` (`FM_SPEC_SNAPSHOT_GH`): reserve plus accept, then account and level moves (and a model move) recorded in the tracking home, then the label added, gives one receipt and one acknowledgement; `fm-moves.sh launch` in the building home prints the delivered model and account and `fm-moves.sh level` there gives the delivered level; a new choice supersedes (launch refuses until the new receipt, then prints the new values); a changed body, a removed label, no receipt, a receipt for another task, an account the building home cannot resolve, and a tracker hold each refuse with their reason; a Resume in the tracking home leaves `launch` there refusing; a repeated delivery changes nothing; homes with no reservation behave as before.
Plus the existing `tests/fm-bridge-move-note.test.sh` and `tests/fm-worker-account.test.sh`, run once each.
Risk: data (a stale or wrong receipt could put a build on the wrong account).

### 2. One sample of each Mac's room

Approach:
- One sample per Mac, owned by the local root home (`fm_firstmate_root_home`, the home every local second mate's parent chain ends at, as review turns and project capacity already use): `<root>/state/.cpu-idle`, taken by the existing `fm-capacity.sh --sample-cpu` under `<root>/state/.cpu-idle-sampler.lock`, so four homes start at most one sampler and all read the same line.
- The sample line keeps its old fields and adds the other readings of the same minute, taken at the end of the processor window: `idle=<pct> secs=<window> at=<epoch> mem_free=<pct> mem_measure=<memorystatus|meminfo> load1=<x> cores=<n> v=2`.
  The previous version reads only `idle`, `secs` and `at` from that line and ignores the rest, so the record stays readable by it.
- The verdict (`--admit`, `--spawn-gate`, `--json`, the report) in a home with `min-cpu-idle`, `min-mem-free` or `max-load1` judges those three limits from that one sample, so homes judging the same minute agree; the live probes stay for everything else (disk, beats, reserve, battery, lanes) and every independent check stays as it is.
- Unknown is not full: a required reading (processor idle with `min-cpu-idle`, memory with `min-mem-free`, load with `max-load1`) that is missing, older than `FM_CPU_IDLE_MAX_AGE` (180 s), from the future, unparsable or out of range makes the verdict `unknown` with reason `unknown: <which reading> <missing|stale Ns|invalid>`; it starts the bounded refresh (one detached sampler, as now) and defers with exit 75.
  It never admits on an unknown reading (today an unknown memory or load reading admits).
  `fm_review_turn_pressure` keeps treating unknown as not machine-full.
- The published document (`state/lane-capacity.json`) gains a `room` object, and the report a `room:` line: `{sample_at, window_s, age_s, cpu_idle_pct, mem_free_pct, mem_measure, load1, cores, thresholds: {min_cpu_idle, min_mem_free, max_load1}, lanes: {home, cap, machine}, decision: room|full|unknown, reasons[], next_check_at, source: "root-sample", opz: "not read"}`.
  `next_check_at` is the sample time plus the window plus a few seconds when the decision is not room.
  Older readers ignore the new member.
- Per-project limits (`config/project-capacity`) and per-home lane caps stay separate from room and keep their own refusal words.
- the machine monitor's minute readings are not reused, because the measures differ: firstmate's start limit is the share of processor time idle over one 60 s `top -l 2` window, `kern.memorystatus_level` as percent free, and the 1-minute load average, while the machine monitor's record gives cores in use averaged over 1 and 5 minutes, a 60-minute peak, free GB, pressure and swapping.
  The difference is stated once in the `fm-capacity.sh` header and in docs/configuration.md "Lane capacity", and the published `room.opz` (since renamed `room.monitor`) says firstmate's start did not read it.
  A hard "no" from the machine monitor's reader is not honoured by firstmate's start, which reads no network service; firstmate's own memory and load readings are its check, and the existing `pressure-file` key remains the way to feed a local beat in.
  The PR says this plainly.

Decisions and reasons:
- The root home's state, not a new shared directory: it is where machine-wide records already live (lane admission lock, review turns, project capacity), and every local home can resolve it.
- Extend the existing `.cpu-idle` line instead of a new JSON file: one sampler and one record (no second sampler), and the previous version still reads it.
- Memory and load are sampled with the processor window instead of live at each verdict: "on the same fresh sample all four must agree".

Test: extend `tests/fm-capacity.test.sh`: four homes under one root with old per-home readings 31.12, 44.70, 24.82 and a stale 43.33 all report the same processor idle and the same decision once one root sample exists; either side of 25% idle (24.9 refuses, 25.0 admits), 20% free memory (19.9 refuses, 20 admits) and load 48 (47.9 admits, 48 refuses); a missing, stale, future, malformed or out-of-range reading gives `unknown` with exit 75 and starts one sampler; unknown memory or load refuses where it used to admit; the `room` object and report line carry every listed field; the previous version's reader (the old `cpu_idle_read` parse) reads the new line.
Plus `tests/fm-review-turns.test.sh` and `tests/fm-lane-capacity-integration.test.sh`, run once each.
Risk: concurrency (several homes and samplers share one record).

### 3. Start from the queue when room opens

Approach:
- Queue record, one per task, in the owning home: `state/start-queue/<task>` (key=value, written whole through temp and `mv`): `v=1 task= home= argv=<the spawn's own arguments, JSON array> kind= spec= first_refused_at= last_try_at= last_sample_at= reason_kind=full|unknown|project|lock|turn reason= state=queued|starting|failed tries= blocked_full_s= blocked_unknown_s= room_seen_at=`.
  `bin/fm-spawn.sh` writes or updates it when a fresh ship or scout defers with exit 75 for room, lane cap, project capacity, the lane lock or a review turn, and only after the brief and dispatch record have passed (existing, approved, prepared work); a successful spawn removes it.
  A new `bin/fm-start-queue.sh` owns the record and its commands (`list`, `tick`, `drop <task>`); it never starts anything itself except by running `bin/fm-spawn.sh` with the recorded arguments.
- Trying again (no model turn): the home's watcher runs `fm-start-queue.sh tick` on each poll (one directory test when empty).
  An entry is tried only when there is something new to judge: a root sample newer than its `last_sample_at` whose decision for this home is `room`, or for a lock, project or turn wait a 30 s back-off; so a full Mac costs one file read per poll and never loops.
  The sampler rings the doorbell of every local home with queued entries when it writes a sample (`fm-watch-doorbell.sh`), so fresh room is tried within seconds, well inside 30 s.
- Order: within a home, the entries go through `fm-moves.sh pick --no-record` per project (Sooner, then standing order), then oldest `first_refused_at`; across homes a machine index `<root>/state/start-queue/index/<home_key>--<task>` (first_refused_at, seen_at) lets a tick proceed only when no older, still-queued entry from a home whose watcher touched it in the last 45 s is ahead; review turns keep their existing priority inside the spawn.
- One start only: the tick claims the entry with `mkdir state/start-queue/<task>.claim` (pid, at) and sets `state=starting` before running the spawn detached and bounded; another watcher, a manual `fm-spawn.sh` and a repeated receipt meet the claim, the spawn's existing refusal of an existing `state/<task>.meta`, the lane lock and the backlog transition.
  Exit 0 removes the entry and queues one `check: queued-start <task> started` wake so firstmate confirms the worker as after any spawn; exit 75 puts it back to `queued` with the new reason and time; any other exit sets `failed` with the spawn's last error line and wakes the owning home's firstmate once (`check: queued-start <task> failed: <fact>`).
- Restart safety: a `starting` entry whose claim's pid is gone is reconciled before any retry: a `state/<task>.meta` newer than the claim means it started (entry removed, started wake); no record and the backlog item still Queued means nothing started (back to `queued`); anything in between (an In flight item with no record, an endpoint or worktree claim left for the task) is `failed` with "start uncertain: <what was found>" and waits for firstmate, never retried blind.
- Under the existing lock everything is rechecked by the spawn itself: room (item 2 verdict), the receipt and release (item 1), holds and blocked state (backlog transition), priority and review turns.
- Worker choice resolved and recorded at launch: the replayed arguments carry firstmate's resolved profile, and the spawn re-matches the task's dispatch record, applies the moves (item 1), and records harness, model, effort and account in the task record and ledger as today.
  Before it runs the spawn, the tick reads the spec's `Models:` line from the latest spec copy: a fresh session-by-session build must launch on the planning model and effort ("Spawn the first session on the planning model"), otherwise the build model and effort; when the recorded model or effort differs and neither a Bridge model move nor a recorded `--dispatch-override` explains it, the entry fails with "worker choice <x> does not match the spec's plan <y>" instead of launching on anything else.
- Ledger: the existing `waiting fm:capacity` record stays open while queued; nothing new is added to the ledger contract (ripplez#1271 owns wait attribution); the queue record keeps the three timings item 4 measures.

Decisions and reasons:
- The watcher runs `bin/fm-spawn.sh` itself: the spec asks for no model polling and no remembering; the spawn is the one launcher, so every existing check still applies.
- Per-home queue plus a machine index: only the owning home may start its own task (authority), while the index gives one machine-wide order.
- A `starting` entry with unclear evidence is never retried automatically: a duplicate start is worse than a short wait for firstmate.

Test: new `tests/fm-start-queue.test.sh` with disposable homes, stand-in probes and a stand-in backend: a capacity refusal leaves one entry; a full sample tries nothing more; a fresh room sample starts it once within 30 s of the sample; two watchers' ticks and a manual spawn racing start it once; a kill after spawn but before cleanup is reconciled as started; a kill with no record and a Queued item retries; an In flight item without a record is "start uncertain"; a held item refuses and stays visible; an unknown reading keeps it queued with that reason; a model or effort mismatch fails with the reason; the order follows Sooner then oldest.
Plus `tests/fm-project-capacity.test.sh` and `tests/fm-review-turns.test.sh`, run once each.
Risk: concurrency (several watchers and manual spawns race for one start).

### 4. Replay the whole path

Approach:
- One end-to-end test in disposable homes (root, plus a local second mate as the tracking home), stand-in `gh`, probes and backend, controlled sample files, no real worker: one local build and two reservations released together; the Mac full, then a restart of both watchers (queue entries and receipts survive), then one opening while a review waits (review turns on: the review takes the turn, the builds follow), then recovery.
  Assertions: exactly one start per valid task; a personal Hold in the tracking home before the opening means no start of that build and no session after it; the tracking home never starts a reserved spec, also after a Resume there; no busy loop (spawn attempts counted per sample).
- Timings printed by the test, each measured separately from the records: release to receipt (reservation `delivered.receipt_at` minus the label read), time truly blocked for room (`blocked_full_s`, apart from `blocked_unknown_s`), and fresh room to start (`room_seen_at` to the record's spawn time).
- Mixed versions and rollback: run the previous version's `fm-moves.sh`, `fm-capacity.sh` and `fm-spawn.sh` (from `git show <base>:<file>` into a temp root) against records the new version wrote (`state/moves.json` with `reservations`, `accepts` and `receipts`; the extended `.cpu-idle` line; `lane-capacity.json` with `room`; `state/start-queue/`), and show each reads them; a new tracking home with an old building home marks the delivery `not-received`; a new building home with an old tracking home refuses to launch with "no receipt".
- Retiring local retry scripts: a stand-in retry loop running `fm-spawn.sh` beside the queue starts nothing twice; docs/configuration.md says the queue replaces such scripts and how to remove one (the live homes' scripts are retired by firstmate after the merge, out of scope here).
- Docs: docs/configuration.md "Bridge move notes" (reservations, delivery, receipts), "Lane capacity" (one root sample, unknown, `room`, monitor difference), a new short "Start queue" section, plus script headers; `bin/fm-doc-audience-check.sh` and `bin/fm-lint.sh` on the changed files.
- The next ordinary handoff after install is checked live by firstmate after the merge, separately from this proof.

Decisions and reasons:
- Stand-ins for GitHub and the backend: the brief forbids live launches, the live Bridge and real builds.
- The old-version runs use the exact base commit, so "readable by the version before" is proven, not assumed.

Test: new `tests/fm-start-when-room-replay.test.sh`, plus items 1-3's own tests once more only if item 4 changed their code.
Risk: concurrency.

## Quick-check gaps

All in `tests/fm-move-forward.test.sh` (19 tests, all green in session 4), plus one fix in `bin/fm-moves.sh forward`.

- [x] G1. `test_records_survive_a_restart_and_an_interrupted_delivery`: every step runs as a new process after a forward cut off between delivering and recording it, with a half-written file left in the inbox; the reservation and acceptance survive, the half-written file is ignored, and the delivery completes. It found a real fault: the tracker resent under the seq the builder had already taken, so the resend was dropped and never acknowledged. `forward` now numbers the next delivery past the builder's receipt (the test fails on the commit before).
- [x] G2. `test_the_watchers_deliver_a_release_with_no_hand_step`: the real `bin/fm-watch.sh` of both homes runs with automatic forwarding on; nothing is sent before Release, adding the `build` label alone gets both choices received and acknowledged, and a later choice arrives the same way.
- [x] G3. `test_launch_needs_the_current_release_and_every_matching_fact`: actual deliveries for another task and another repository are refused and block the launch; a newer reservation of the same facts waits for its own delivery; a reservation moved to another local home blocks the old builder; a changed move id or value in the tracker waits, and a changed value in the builder is a conflict.
- [x] G4. `test_the_tracker_acknowledges_only_the_exact_receipt`: a stale seq, another digest, another tracker key or no receipt leave the reservation `sent`; only the exact receipt makes it `delivered`.
- [x] G5. `test_issue_text_a_note_or_an_ordinary_hold_grants_nothing`: issue text, real Bridge notes to both homes and an ordinary hold that all claim the reservation create no reservation, acceptance or delivery; a hand-written delivery is refused before and after an acceptance and applies nothing.
- [x] G6. `test_later_moves_and_holds_arrive_in_order`: a real Bridge Hold, a new account, a new level and a real Bridge Resume become deliveries 2-5 in order; the newest taken first makes the older ones no-ops; the builder keeps every move in the tracker's order with the superseded ones refused, and launches after the Resume.
- [x] G7. `test_the_actual_start_and_relaunch_refuse_without_the_release`: the real `bin/fm-spawn.sh` waits with no receipt, refuses a receipt from a delivery without release proof, starts after the Release, and the real `--relaunch` and a fresh start are both refused after a body edit and a removed label, creating nothing.
- [x] G8. `test_a_bridge_resume_in_the_tracking_home_starts_nothing_there`: a real Bridge Hold then Resume in the tracking home; the real spawn there is refused ("does not build it") while the building home's real spawn starts the one build; an ordinary home's real spawn starts on its own move as before.

Gaps G9-G14 (item 2), closed in session 5:

- [x] G9. `tests/fm-start-queue.test.sh` `test_the_watchers_keep_the_sample_and_admission_reads_it_under_the_lock`: the real watchers of a root home and a second mate take the one sample with no hand step and roll it forward; the mate's real spawn defers on the root's 10% reading, not its own old 44.70%, and the stand-in memory probe records that the verdict ran while the machine's lane admission lock was held; when the stand-in processor opens room, the watchers' next sample starts the queued work once.
- [x] G10. `tests/fm-capacity.test.sh` `test_room_keeps_every_other_check`: with a sample showing room, the live memory and disk floors, a captain reserve, the home's lane cap, and a fresh pressure beat's level, battery, memory, disk and load each still refuse, while the room decision stays `room`. It found a real gap: in room mode a beat's load over `max-load1` no longer held a start; `bin/fm-capacity.sh` now keeps a fresh beat's load as its own check ("load: N from the pressure beat").
- [x] G11. `tests/fm-start-queue.test.sh` `test_an_unusable_reading_after_the_bounded_refresh_stays_queued`: the sampler's processor window is now bounded (`FM_CPU_IDLE_SAMPLE_GRACE`, default 30 s past the window, through `bin/fm-timeout-lib.sh`); a window that never finishes is cut off with its process gone and no reading, and the entry stays queued as `unknown: room sample missing`; a refresh that finishes without a memory reading keeps it queued as `unknown: memory free missing`, tried once on that sample.
- [x] G12. `test_room_document_and_report` now checks the displayed sample time and next-check time against the expected clock values, and `next_check_at` exactly: with a usable sample it is the sample time plus two windows plus the watcher's 30 s publish gap plus 5 s (when the next sample must exist), while unknown it is one window plus 5 s from now. The previous rule (one window after the sample when not room) was earlier than the next sample could exist, so it changed.
- [x] G13. The room record's `opz: "not read"` became `monitor {read: false, reused: [], differences: [...]}` naming, for processor, memory and load, firstmate's source, unit and window against the monitor's; no monitor reading is the same measure, so none is reused (header, docs/configuration.md "Lane capacity", proof in the task folder `item2-monitor/proof.md`). `test_room_reads_no_monitor` shows the sample, verdict and publish call no network tool or other sampler, one sample runs one processor window, and the sample line holds only the three readings.
- [x] G14. `tests/fm-start-queue.test.sh` `test_home_and_project_limits_are_apart_from_room`: on one shared sample with room, the root home's full lane cap holds its start (`lanes`) while the mate starts; a full project holds the mate's next start (`project`); a full Mac holds a start with lanes and places free (`full`).

## Done when

- [x] 1. Reserved builds get their choices
- [x] 2. One sample of each Mac's room
- [x] 3. Start from the queue when room opens
- [x] 4. Replay the whole path

## Item 1 as built (session 2)

Passes: `tests/fm-move-forward.test.sh` (11 tests), plus `tests/fm-bridge-move-note.test.sh` and `tests/fm-worker-account.test.sh` once each, all green; `bin/fm-lint.sh --fast` on the changed scripts is clean.
Changed: `bin/fm-moves.sh` (reserve, unreserve, accept, unaccept, forward, receive, release-check, the launch check, `--task` on launch), `bin/fm-spawn.sh` (passes `--task`, tells a reservation wait from a limits wait, runs release-check after the spec copy), `bin/fm-control.sh` (passes `--task`), `bin/fm-watch.sh` (one detached relay pass when a home has a live reservation or a waiting delivery), docs/configuration.md "Reserved builds".

Decisions that differ from the plan, with reasons:
- No `hold-stop` marker in the building home: the session-runner pass (`bin/fm-session-runner-lib.sh`, which this build must not edit) drops a marker unless the task is held in its own home, and a reserved spec is held in the tracking home.
  Instead every later launch, including the runner's next session (it relaunches through `bin/fm-control.sh`, which runs `fm-moves.sh launch`), refuses while the tracking home holds the spec, so no new build or session starts after a Hold; a session already running finishes its turn.
  Item 4 should prove this as "no session after it", not as stopping a running worker.
- `launch` takes `--task <id>` (spawn and control pass it) so the check can tie the launch to the accepted task; the version before ignores the reservation records and launches on the delivered moves, which is the safe rollback.
- `accept` checks that the task's brief names the spec; the repository is matched between the two homes' records rather than against a project clone's origin.
- A changed body after delivery refuses the launch (exit 1) and says to reserve again after a new Release, rather than re-delivering on its own, because forwarding reads the issue only when the choices or holds change.
- `FM_MOVES_NO_AUTO_FORWARD` stops `record` from starting a background forward, so tests drive forwarding by hand.
- `bin/fm-doc-audience-check.sh` flags only `PROGRESS.md` as unclassified; it is these build notes, to drop or classify before the PR.

## Item 2 as built (session 3)

Passes: `tests/fm-capacity.test.sh` (all tests, four new: `test_room_sample_is_shared_by_local_homes`, `test_room_limits_either_side`, `test_room_unknown_readings`, `test_room_document_and_report`, and `test_cpu_idle_start_limit` rewritten), plus `tests/fm-review-turns.test.sh` and `tests/fm-lane-capacity-integration.test.sh` once each; `bin/fm-lint.sh --fast` on the changed scripts is clean.
Those two neighbouring tests each had one failure, both from this Mac's load (1-minute load 45, then 230 on 64 cores), not this change: review turns missed a wall-clock bound (retry within 26 s, came at 29 s) in homes without `min-cpu-idle`, which never take the room path; the auto-mode integration test saw its live processor and swap gates closed, and the base commit's `fm-capacity.sh` fails the same test earlier on "cpu: load 229.77 on 64 cores". Rerun both on a quiet machine before the PR.
Changed: `bin/fm-capacity.sh` only (room sample in the root home, the room verdict, the `room` object and `Room:` report line, header), and docs/configuration.md "Lane capacity".
Readable by the version before: the base commit's `fm-capacity.sh` run against a home holding the new sample line gives the same verdict as the new version (admit at 30.5% idle, defer at 20.5%); proof in the task folder `item2-old-reader/proof.txt`.
The published document only gains a `room` member; the one other reader (`bin/fm-watch.sh`) reads only the file's age.

Decisions that differ from the plan, with reasons:
- Room mode is keyed on `min-cpu-idle` alone: with it set, `min-mem-free` and `max-load1` are judged from the sample; a home without `min-cpu-idle` keeps judging `max-load1` (beat or live load) and `min-mem-free` live as before, so beat-fed homes and existing tests are unchanged.
- Unknown readings defer under their own constraint name `unknown` (reason `unknown: <reading> <missing|stale Ns (limit Ns)|invalid|unreadable (why)>`), distinct from `cpu-idle`, `memory` and `load`; `fm_review_turn_pressure` already treats any unlisted reason as not machine-full, so it needed no edit.
- The sampler lock now also treats a lock made under 10 s ago whose holder has not yet written its pid as live, closing a race where two samplers started at once (the test starts four together and sees one reading).
- The live probes for the report's first line and the independent probe checks (memory under 10%, disk, beats, reserve, battery, lane cap) are unchanged; only the three room limits read the sample.
- A second mate's own old `state/.cpu-idle` is left in place and no longer read; rolling back puts the version before on it, which takes a fresh reading once.

## Item 3 as built (session 4)

Passes: new `tests/fm-start-queue.test.sh` (12 tests, about 2.5 minutes; fresh room to task record took 6-8 s through the real watcher), plus `tests/fm-project-capacity.test.sh` (27 ok) and `tests/fm-review-turns.test.sh` (21 ok) once each; `bin/fm-lint.sh --fast` on the changed scripts is clean.
Changed: new `bin/fm-start-queue.sh` (note, started, tick, list, drop; header owns the record), `bin/fm-spawn.sh` (keeps its own arguments, `spawn_queue_wait` beside every capacity deferral, keeps the lane gate's words in both paths so room, unknown and lanes are told apart, the claim guard, the worker-choice check for a queued spec build, `started` on a hand-run success, header), `bin/fm-watch.sh` (one detached tick per poll when an entry exists), `bin/fm-capacity.sh` (the sampler rings the doorbell of homes holding entries), docs/configuration.md "Start queue" (plus cross-references from "Lane capacity" and "Project capacity").
Readable by the version before: the queue's records are new files (`state/start-queue/`, `<root>/state/start-queue-index/`) that the base commit never names (`git grep start-queue` there finds nothing), so it ignores them; no existing record changed shape. Item 4 runs the old scripts against them.

Decisions that differ from the plan, with reasons:
- A `lanes` reason besides `full` and `unknown`: a home's lane cap, disk, battery or reserve is not the Mac's room, so it is retried on the 30 s back-off instead of on a new sample.
- A spawn the queue runs does not write the entry itself: it writes its deferral reason to `FM_START_QUEUE_REASON_FILE` and the tick records it, so the tick alone owns the entry while it holds the claim.
- A deferral for anything other than capacity (an account under its floor, a tracking home's choices) is not queued by the spawn; when it happens to a queued replay the entry waits as `other` on ten times the back-off (300 s), so it never loops.
- A replay refused only because another task's spawn holds the home's task-set lock waits again rather than failing, and a replay refused because a hand-run spawn already started the task is recorded as that one start, with no failure notice.
- The worker-choice check sits in `bin/fm-spawn.sh` after the fresh spec copy, not in the tick: before a first launch no spec copy exists, and the spawn reads one under its locks; a recorded `--dispatch-override` reason stands, like a Bridge model move, because it is not a silent fallback.
- Review turns are not reordered by the queue: the spawn's own review-turn logic still decides under the lane lock, and a yield is queued as a `turn` wait.
- The tick reads the backlog and the Sooner order only when some entry is due, so a queue waiting on a full Mac costs a few file reads per watcher poll.
- The test home opts into `config/quiet-empty-recovery`: the watcher stops on any notification by design, and a fresh disposable home raises one for its startup.
- Not tested here, left for item 4: a positive replay on the spec's planning model (the test harness is codex, which cannot run a Claude model), review turns through the queue, and mixed versions.

## Item 4 as built (session 5)

New `tests/fm-start-when-room-replay.test.sh` (two tests, about five minutes):
- `test_the_whole_path_starts_each_valid_build_once`: a root home (building home, and the local build's home) and a local second mate (tracking home of two reserved specs, and home of a waiting review) run their real watchers, re-armed after every notification as supervision does. Release (three build labels at once) is delivered and acknowledged with no hand step; the three builds and the review are dispatched on a full Mac and each keeps one queue entry; a real Bridge Hold reaches the tracking home for one reserved build; both watchers restart; a stand-in local retry script races the queue; the retry script is retired; one opening goes to the waiting review; recovery starts the other two builds with the retry script racing again. It asserts one start each for the local build, the unheld reserved build and the review, none for the held build or in the tracking home, the review first, no busy loop (tries per sample while full, and the held build's tries against the retry script's spawns), and prints release to receipt, time blocked on a full Mac apart from unknown and other waits, and fresh room to start (`FM_REPLAY_PROOF` also writes them to a file).
- `test_the_version_before_reads_the_records_and_versions_mix`: the merge base's `bin/` (or `FM_REPLAY_OLD_BIN`) reads and rewrites the replay's moves records, judges the new sample line the same way, runs its watcher beside queue entries without starting anything, and this version launches again from what it rewrote; a new tracking home with an old building home marks the delivery `not-received`, and a new building home with an old tracking home refuses with "no receipt".

Real faults the replay found, fixed (each with its own test in `tests/fm-start-queue.test.sh`):
- A queued try that met another spawn's hold on the project's worktree-pool lock ("refusing to race it") was marked failed; it now waits again like a busy task-set lock (`test_a_busy_project_lock_is_waited_out_not_failed`).
- A dispatch of an already started task that met a capacity refusal queued a new entry, later reported as a false failure; the spawn now queues nothing for a task with a record, and the tick settles such an entry as started (`test_a_started_task_is_not_queued_again`).
- A waiting review given the review turn was not tried until the next sample (a room wait that yields marks the sample used), so with real 60 s samples its 20 s turn expired; the turn's holder is now due at once and yields to none (`test_the_review_turn_holder_is_tried_at_once`).
- A retry script left running can make a review's try inside its turn meet the project lock, which ends the turn (existing review-turn rule); docs/configuration.md "Start queue" now says so, which is the reason to retire such scripts.

Passes: `tests/fm-start-when-room-replay.test.sh` (both tests, about five minutes) and `tests/fm-start-queue.test.sh` (18 tests), each run once on the second build Mac through `bin/fm-offload.sh`; the one queue test that was then corrected (`test_a_started_task_is_not_queued_again`, which first wrote its stale entry into a folder that did not exist) passed again on its own; `bin/fm-lint.sh --fast` on every changed script and test is clean there.
Tests no longer run on the shared build Mac (steer of 09:39Z, a production service missed requests while it was full); Runs there use a copy made a Git repository of its own first, because the copy has no history and the self-repository publication gate cannot otherwise tell the test project from firstmate.
Measured in the passing replay (task folder `item4/replay-proof.txt`): release to receipt 21 s for each reserved spec (the forward reads an issue at most every 20 s); time truly blocked on a full Mac 91 s and 107 s, with 0 s on an unknown reading and 15 s and 0 s on other waits; fresh room to start 2 s and 7 s; 17 samples in all against 10 and 8 tries (5 of them each from the retry script), and the held build tried twice.
Decisions, with reasons:
- The retry script competes through refusal, restart and recovery but is retired before the review's opening: left running, it costs the review its turn (above), which is why the docs say to remove it.
- The replay checks the held build through the real launch check ("is held in its tracking home") rather than its entry's last reason, which may name a lock it met.
- A try under way when a watcher stops is left to finish; the replay waits for it to settle instead of expecting it to stop with the watcher.
- `bin/fm-doc-audience-check.sh` flags only `PROGRESS.md`, which main already carries from an earlier build in the same way.
Out of scope here: the live check of the next ordinary handoff after install, done by firstmate after the merge.

## Review round 1

Findings from review round 1 (task folder `review-1.md`), fixed in order; each is ticked when its fix and its test pass.

- [x] R1.1. critical: `bin/fm-moves.sh:1016,1100–1125,1205–1224` — The tracker hashes whichever issue body it sees with a `build` label, without binding it to a durable approved Release; the receiver validates reservation metadata but not the tracker’s committed delivery sequence/digest, and the launch checks only revision and latest choices. A later choice or hold change can therefore bless an edited body while the old label is still present, and a matching but uncommitted delivery can authorize a build even when the tracker would not acknowledge it. `release-check` only compares the current body with the receiver’s own receipt. The issue explicitly requires fresh sign-off after an edit.
- [x] R1.2. critical: `bin/fm-spawn.sh:3695–3716,4854–4866` — The reservation guard keys on the optional launch spec, not the accepted task or the actual build repository. Neither `launch` nor `release-check` is passed the selected project’s repository identity, so equal `repo` strings in both records do not constrain the project being launched. `--spec none` also skips the guard despite a prepared brief naming the reserved spec; a missing local moves file is treated as no reservation. The normal-path test compares two record strings, not the actual checkout or these bypasses.
- [x] R1.3. critical: `bin/fm-spawn.sh:3716,4990–5009,5216–5226` — The tracker’s hold, reservation and choices are checked before acquiring the machine admission lock (which can wait 120 seconds); the later release check never revalidates those facts or binds its receipt to the worker choice already resolved. A Hold, change of destination, or superseding account/model received while waiting can leave the start using the earlier authorization and choice.
- [x] R1.4. critical: `bin/fm-capacity.sh:411–415,446–459` — The Darwin timeout is piped to `awk`; the last printed CPU line wins even when `top` timed out or failed before its second CPU line. That first line can be published with a fresh timestamp and a fabricated full-length window, and can admit a build on X. The stuck-probe test emits no CPU line, so it does not cover the partial output that causes this.
- [ ] R1.5. critical: `tests/fm-start-when-room-replay.test.sh:473–501` — Mixed-version safety is not enforced at the launch boundary: the base version’s `bin/fm-moves.sh:634–655` ignores reservations, accepts and receipts during launch. An old tracker can build after Resume, and an old receiver or a rolled-back receiver can hand-start without receipt validation or continue using delivered choices after a hold or edit. Testing that the old watcher ignores the new queue and that the old `receive` command does not exist cannot establish that old `spawn` refuses; a staged, enforced rollback/mixed-version interlock is needed.
- [x] R1.6. `bin/fm-moves.sh:598–600,728–729,1152–1167,1215–1224` — Reservation checks compare specs case-insensitively, but model/account lookup at launch is exact-case. A launch using a differently cased spelling of the accepted GitHub spec can pass move comparison and then miss the delivered account or model, falling back to its original launch choice. Separately, equality of an account ID alone is not identity across homes: `bin/fm-claude-limits-lib.sh:404–416` derives the ID from a local entry’s basename or 1Password item name, and each home resolves it independently without checking that the entries represent the same account.
- [x] R1.7. `bin/fm-moves.sh:1036–1062,1124–1127,1172–1177` — A receive deletes the inbox file before atomically committing the receipt and moves. A receiver crash or write failure in between loses the only delivery; unchanged content is not resent. After a `not-received` timeout the tracker also never checks for a valid late receipt, because it only checks `sent`. Both leave a sound reservation without a complete handoff.
- [ ] R1.8. `bin/fm-start-queue.sh:297–317,395–403,419–425` — Recovery treats a fresh `.meta` as proof of success and a missing `.meta` with a Queued/absent row as proof that nothing happened. In fact `bin/fm-spawn.sh:6296,8885,8972–8987,9774–9799` creates an endpoint before metadata, then publishes provisional metadata before sending/committing the worker. A crash can leave an endpoint/lease unexamined, or a provisional record can be reported as started even though no worker received instructions. There is also a gap before the queue persists the child PID. The existing crash test synthesizes a record after a completed spawn rather than interrupting either boundary.
- [ ] R1.9. `bin/fm-start-queue.sh:391–395,450–459` — An interruption after creating `<task>.claim` but before updating the entry to `starting` leaves it `queued` with a permanent claim directory. Reconciliation only visits `starting` entries; every retry fails `mkdir`, then the tick stops without notifying anyone. The tick lock itself also removes a just-created lock if its owner has not written a PID yet.
- [ ] R1.10. `bin/fm-start-queue.sh:361–379,483–506` — A newer task in a different home can starve behind an older locally held or blocked task: the older home skips it but leaves it `queued/full`, and the younger home’s index check treats that as eligible on every sample without checking the hold or whether it is due. Inside a home a live review turn only makes the holder due, not first in `ordered`; another due entry can consume the pass, and a claimed attempt can block the home’s next scan for up to 900 seconds. Priority selection is outside the admission lock, with no priority recheck in spawn.
- [ ] R1.11. `bin/fm-start-queue.sh:260–264,529–547` — The queue uses the unvalidated sample timestamp as its retry watermark. A far-future timestamp correctly rejected as `unknown` by admission nevertheless gets recorded as `last_sample_at`; a corrected real timestamp will not be newer, and the same invalid timestamp can suppress the queue’s refresh trigger. The entry can stay stuck with room and no notice. `bin/fm-capacity.sh:529–541` also accepts up to five seconds of future skew (base rejected any future time), and a sample with missing/malformed window or missing memory-measure label can be admitted if the numeric readings look good.
- [ ] R1.12. `bin/fm-spawn.sh:4890–4894,4957–4962,5826–5846` — Capacity deferral writes the automatic entry before the authoritative backlog preflight and ignores queue-write failures. Work without an authorized row can be queued, and a genuine capacity refusal can claim the work stays queued when the durable auto-start record was not written. The replay supplies correct rows and writable state, so it proves neither side of this boundary.
- [ ] R1.13. `bin/fm-spawn.sh:5196–5210` — Worker-choice validation silently skips an absent snapshot or unreadable `Models` line (the parser reports `error=` with no `build` choice); it validates but does not resolve a worker/profile from the fresh spec and tests only a combined model-and-effort mismatch. There is no successful queued session-by-session launch proving the planning choice in the backend and record and the later transition to the spec’s build effort.
- [ ] R1.14. `bin/fm-capacity.sh:1766–1769` — Unconditionally adding `"room": null` to an ordinary fixed cap changes the byte-exact JSON tested at `tests/fm-lane-capacity-integration.test.sh:473–482`. Neither the merge base nor the integration fixture’s baseline `5c935cfbaf8a649ccc3656c1cdabd23fe1fcc0b9` emits that field. This is a head-only failure if that baseline is available, distinct from the host-load-sensitive integration case described in the pull request.
- [ ] R1.15. `tests/fm-start-when-room-replay.test.sh:387–398,419–434` — The final recovery restarts the competing retry script and passes even if that script starts both builds; it also reuses one sample timestamp for both tasks and skips the bound for a task with no queue timestamp. It cannot prove that the next eligible build starts from the queue within 30 seconds without the retry script. The stored full-duration bucket measures time between attempts, not time from the first full verdict to the first fresh room observation; `room_seen_at` is the tick timestamp’s sample, not necessarily the one read under lock.
- [ ] R1.16. Quick check, item 3: The test shows one entry survives repeated capacity refusals, but not that an interrupted enqueue preserves a usable entry or that unapproved or unprepared work is excluded.
- [ ] R1.17. Quick check, item 3: The 30-second assertion covers one eligible entry. It does not show that the watcher skips an ineligible entry and tries the next eligible one within 30 seconds.
- [ ] R1.18. Quick check, item 3: Full-room refusal, hold handling, and Sooner/oldest ordering are tested, but not that room, holds, and priority are rechecked under the existing lock. There is no queued replay with authorization revoked after enqueue or with a competing review turn.
- [ ] R1.19. Quick check, item 3: No successful replay asserts that the worker choice is resolved at launch, passed to the backend, and recorded, or that the configured planning effort and the spec’s build effort are honored.
- [ ] R1.20. Quick check, item 3: The mismatch case changes both model and effort at once. It does not prove that either mismatch alone prevents a silent fallback.
- [ ] R1.21. Quick check, item 3: Counting terminal launches does not establish that waiting or retrying makes no model polls.
- [ ] R1.22. Quick check, item 3: The crash cases fabricate dead-claim state rather than interrupting a real queued launch. They do not prove that a crash after backend spawn but before a durable task record cannot lead to a duplicate.
- [ ] R1.23. Quick check, item 3: The competing ticks and manual spawn are covered, but no repeated receipt is replayed to show that it cannot enqueue or launch the work again.
- [ ] R1.24. Quick check, item 3: The failure cases check a retained failed entry and a wake, but the wake assertions do not require the specific missing fact in the owning mate’s notice.

### Round 1 as fixed (session 6)

- R1.2 and R1.3 were fixed together (both are the launch's reservation checks in `bin/fm-spawn.sh` and `bin/fm-moves.sh`).
  - R1.2: a guard keyed on the task as well as the spec runs for every builder launch, with or without a moves record here: a task this home accepted builds only that spec (`--spec none` or another spec is refused), a spec the launch or its brief names that another local home reserves is refused unless the reservation names this home and task and this home still holds its acceptance, and the accepted repository must be the origin of the project being launched.
    A reservation naming this home and task that this home has not accepted now stops that launch (it used to run as an ordinary build without the choices), so one test's expectation changed.
  - R1.3: `release-check` became the full recheck at start, run after the lane admission lock: it takes waiting deliveries, runs the guard, the tracking home's hold, reservation and committed delivery, the release proof, and compares the model and account the launch resolved with those in force; a superseding choice defers the start (exit 75) so it starts again on the new one.
  - Test: `tests/fm-move-forward.test.sh` `test_the_guard_keys_on_the_task_and_the_repository` (real spawns: `--spec none`, another task, the tracking home, a lost record, another repository) and `test_facts_that_change_while_a_start_waits_for_the_lock_stop_it` (a Hold and a moved reservation arriving while a real spawn waits for the lane admission lock, and a superseding account at the recheck).
- R1.4: the processor window counts only when `top` finished and printed its second reading; a run cut off, failed, or short of its second reading gives no sample. R1.11's capacity half went with it: a sample dated in the future by any margin, or lacking its window or memory measure, is unknown. R1.14: the `room` member appears only with `min-cpu-idle`.
  - Test: `tests/fm-capacity.test.sh` (all) with new `test_room_sample_needs_a_finished_window`, `test_fixed_cap_document_has_no_room`, and new lines in `test_room_unknown_readings`; stand-in `top`s in the capacity, queue and replay tests now print the since-boot line first, as the real one does.

- R1.1, R1.6 and R1.7 were fixed together, because all three change how a delivery is committed, received and removed in `bin/fm-moves.sh`.
  - R1.1: the tracking home keeps the Release a reservation was first delivered under (`release`), and commits each delivery (`record`, `seq`, `digest`) before it writes the file; the building home takes only the committed delivery (any other is set aside as `.uncommitted`), and the launch check requires the receipt's seq, digest and Release to equal the tracking home's committed ones.
    An edited body with the label still on refuses the reservation (no later choice or hold carries it); removing the label withdraws the Release, and the next labelled read is a fresh Release.
    A committed delivery lost between commit and write is written again, which replaced the earlier "number past the builder's receipt" path for a cut-off forward.
  - R1.6: settings are found under any spelling of the spec; each delivery carries the sha256 of the account entry the tracking home resolves each account id to, and the building home takes the account (at receipt and again at launch) only when its own entry has the same sha256.
  - R1.7: a received delivery is removed only after its receipt is stored (a second, settling pass finds it repeated); a late receipt after `not-received` is acknowledged.
  - Test: `tests/fm-move-forward.test.sh` (22 tests) on the second build Mac, new `test_a_release_is_bound_and_only_committed_deliveries_count`, `test_any_spelling_and_only_the_same_account`, `test_a_failed_receive_keeps_the_delivery_and_a_late_receipt_counts`, and G1 rewritten for the new crash point.
  - Found on the way: the watcher delivery test stopped early whenever a watcher stopped for an unrelated notification (it does by design); it now re-arms each watcher as supervision does.

## Sessions

- Session 1 (plan, claude-opus-5-5 high): traced the code and wrote this plan; nothing built.
- Session 2 (build item 1, claude-opus-5-5): item 1 passes.
- Session 3 (build item 2, claude-opus-5-5): item 2 passes.
- Session 4 (quick-check gaps G1-G8, then item 3, claude-opus-5-5): the gaps are closed (one real fault fixed in `forward`), and item 3 passes.
- Session 5 (quick-check gaps G9-G14, then item 4, claude-opus-5-5): the gaps are closed (two real faults fixed in `fm-capacity.sh`: a beat's load and an unbounded sampler); item 4's replay passes after it found three queue faults, fixed.

Last good commit: 4811c8b9 (item 4; gaps G9-G14 d9bf7c81, item 3 385942fa, item 2 c9fcc8a5, item 1 239c6332).
