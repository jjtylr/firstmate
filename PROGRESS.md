# Review turns - build notes

Spec: jjtylr/ripplez#1224, "Firstmate: give waiting reviews a turn across teams on X".
Branch: `fm/ripplez-1224-review-turns`.
Delivery: direct-PR to jjtylr/firstmate, one PR whose body says `Closes jjtylr/ripplez#1224`.
Proof and scratch output go to `/Users/josh/code/jeeves/data/ripplez-1224-review-turns/`, never into the worktree.

## What exists today (traced in session 1)

- `bin/fm-spawn.sh` admits a fresh ship or scout in this order: Claude limits gate (exit 75, reason `limits`), project capacity under the shared project-identity lock (exit 75, `deferred: project ... admits N worker(s)`), then lane capacity under the machine-wide lane admission lock `<local root home>/state/.lane-admission.lock` (120 s bounded wait, exit 75 on timeout), where `bin/fm-capacity.sh --spawn-gate` exit 75 is the machine-pressure refusal.
  The lane lock is held until task metadata is published and released by the EXIT trap (`SPAWN_LANE_ADMISSION_LOCK_HELD`, around line 2305).
  Relaunches and `--secondmate` spawns skip every one of these gates.
- Only the `--spawn-gate` exit 75 is "turned away for machine pressure" (its `deferred:` line names `full: N of M lanes` or the constraints).
  The project-capacity deferral, the Claude limits deferral and the 120 s lock timeout are not machine pressure, and they all record the same fleet-ledger wait `fm:capacity` on `capacity` (`spawn_ledger_capacity_wait`), which is why the ledger alone cannot prove machine pressure.
- A review is a fresh ship or scout whose brief carries a `Review of: <task id or PR URL>` line; `fm_facts_read` (`bin/fm-dispatch-facts-lib.sh`) reads it as the `review-of` fact, and `fm_facts_review_task` resolves it to the reviewed task in that home.
  Today fm-spawn reads the facts only after the gates (around line 4975), so the new code reads them earlier from the same brief.
- Nothing retries a deferred spawn mechanically: the deferral leaves the backlog item queued and the home's firstmate re-dispatches it at its next teardown or heartbeat re-evaluation.
  `bin/fm-session-runner.sh` only relaunches sessions (`fm-control.sh relaunch`), which the gates never see.
- A home's wake queue is `state/.wake-queue`, appended with `fm_wake_append <kind> <key> <payload>` (`bin/fm-wake-lib.sh`) with `STATE`, `FM_WAKE_QUEUE` and `FM_WAKE_QUEUE_LOCK` pointed at that home; the append rings that home's watcher doorbell.
  `fm_firstmate_root_home` resolves the local root home, and `fm_local_firstmate_state_dirs` lists every local home's state.
  The watcher polls every `FM_POLL` (15 s) seconds and a doorbell cuts that short.
- Backlog states are queued, in-progress, blocked, held, done; a captain hold leaves the item `held`.

## Plan

The shared design below is used by both items; each item's entry follows it.

All of it is inert unless the switch is on and the clock is before the hard end.

- **Switch.** `config/review-turns` in the local root home (the home `fm_firstmate_root_home` resolves), so one file governs every home on the machine.
  First non-comment line `on` turns it on; anything else, an absent file, or an unreadable file is off.
  An optional line `turn-seconds <N>` (10 to 300, default 90) sets how long a turn lasts; a malformed line is read as off for the whole file, never as a refusal of the spawn.
  Every fm-spawn and every watcher cycle reads it fresh, so turning it off needs no restart of any worker or home.
  The library holds the hard end as a constant, 1799020740 (2027-01-03T23:59:00Z); at or after it the feature is off whatever the file says, and nothing is written.
  A test seam `FM_REVIEW_TURNS_NOW` moves the clock.
  Decision: the hard end is a constant in code rather than a line in the switch file, because the spec says it ends "whatever the switch says".
- **New code home.** `bin/fm-review-turn-lib.sh`, sourced by `bin/fm-spawn.sh` and `bin/fm-watch.sh`; its header owns the record formats and rules, `docs/configuration.md` gets a "Review turns (config/review-turns)" section owning the switch and behaviour, and fm-spawn's header gets one short paragraph pointing at both.
  Decision: a library rather than more inline fm-spawn code, because the watcher needs the same turn-ended test and fm-spawn is already 9,800 lines.
- **Waiting-review record.** When the switch is on and a fresh review's `--spawn-gate` returns 75, fm-spawn (still under the lane lock, one small file write) creates `<root>/state/review-turns/waits/<home-key>--<task>`, where `<home-key>` is a short hash of the review home's absolute path.
  Fields, one `key=value` per line: `home=<abs home>`, `task=<id>`, `review_of=<value>`, `deferred_at=<epoch of first machine-pressure refusal>`, `turn=` (empty until a turn is granted, then the turn id).
  A later refusal of the same task with the same `review_of` keeps the original `deferred_at` and never clears `turn=`; a different `review_of` (replaced work) rewrites the record with a new `deferred_at`.
  The record is removed when that task starts (its metadata is published), and any contender drops a record it finds ineligible.
  Decision: only the lane gate's own exit 75 writes a record, because that is the one refusal that proves machine pressure; project limits, Claude limits and the lock timeout write none (spec: "Project limits alone ... confer no priority").
- **Eligibility** of a waiting record, checked by a contender before it takes the lane lock (read-only), then re-checked for file facts under the lock:
  the home and `data/<task>/brief.md` exist; the brief's `review-of` fact equals `review_of`; `state/<task>.meta` is absent (not started); the reviewed task resolves through `fm_facts_review_task` and still has its `state/<reviewed>.meta` (not cleaned up); the review's backlog item reads `queued` through that home's `bin/fm-tasks-axi.sh show` (held, blocked, done, missing or unreadable is ineligible); `turn=` is empty (one turn per wait, ever); `deferred_at` is under 24 hours old; and the owning home's watcher is healthy (`fm_watcher_healthy <home>/state`), since a home with no live watcher cannot receive the prompt.
  Any failure to read a fact means ineligible, which restores ordinary ordering and never refuses a spawn (spec: "Missing priority evidence restores ordinary ordering").
  Decision: backlog reads happen before the lane lock so the lock is never held across a subprocess that might block; the cheap file re-check under the lock closes the race except for a hold placed in that window, which only costs one turn that the owner will not take (it expires, see item 2).
- **Contender rule** (under the lane lock, only after `--spawn-gate` admitted, fresh ship or scout only, switch on):
  1. If a live turn exists (`<root>/state/review-turns/turn`, not ended, see item 2) and names this spawn's home and task, take it: remove the turn file and this task's waiting record, and continue to launch.
  2. If a live turn exists for another review, yield: exit 75 with one `deferred:` line naming the review, the turn's end time, and that a `review-turn-retry` notification will ask for this task again, unless this contender already yielded to a different turn (then it launches as today); a contender that yielded to this same turn yields again, which renews nothing because the turn keeps its own end time.
  3. With no live turn: if this contender has never yielded and the oldest eligible waiting review exists (earliest `deferred_at`, ties broken by home path then task id, compared as plain strings), grant that review a turn and yield.
     Otherwise launch as today.
  A review that is itself a contender is treated the same way, except that its own waiting record never makes it yield to itself.
  Granting writes the turn file atomically (`turn_id=<epoch>-<home-key>-<task>`, `home=`, `task=`, `granted_at=`, `ends_at=granted_at+turn-seconds`, `yielded_home=`, `yielded_task=`) and sets the waiting record's `turn=`.
  The contender records its yield in its own home's `state/review-turn-yields/<task>` (`turn_id=`, `at=`), which is what "already yielded" reads, and which its successful launch removes.
  Decision: a contender yields to at most one turn and a waiting review gets at most one turn, so a stream of fresh builds can neither renew a turn nor be held back more than one turn length each (spec: "Repeated attempts cannot renew the same turn or starve new work").
  Decision: "congested" means an eligible waiting review exists; with none, the spawn path is byte-for-byte today's (spec: "Leave ... uncongested starts alone").
  Decision: same-home and cross-home contenders are treated alike; the observed case is cross-home, and treating the same home's builds differently would need a rule the spec does not give.
- **After the lane lock is released** (the yield path releases it explicitly before doing anything else, so nothing waits inside it):
  the yielding spawn appends `check: review-turn <task>` to the owning home's wake queue, with a payload that says the review was refused for machine pressure since `<deferred_at>` and now holds the next opening until `<ends_at>`, and to dispatch it again now exactly as it was dispatched; and it writes `state/review-turn-retry/<task>` in its own home (`turn_id=`, `due=<ends_at>`), which item 2's watcher check turns into its own `check: review-turn-retry <task>` wake.
- **Records of who yielded to whom** use the existing fleet-ledger `task.waiting` records under the existing `fm:capacity` key, only where that home has `config/fleet-ledger`:
  the yielding build `waiting <build> fm:capacity review --origin <review task>`; the review on its grant `waiting <review> fm:capacity turn --origin <build task>`; on the turn's expiry or refusal the review goes back to `on capacity`; the review's and the build's eventual `task.dispatched` close their waits exactly as today.
  The turn file and the waiting and yield files also carry the times, and the `deferred:` lines say why.
  Decision: no new ledger event, because the spec says to use existing records and an older reader already handles any `on` value and `origin`; `docs/fleet-ledger.md`'s `fm:capacity` row gains the two `on` values.

### 1. One turn under pressure

Approach: build the switch, the library, the waiting record, eligibility, the contender rule with the grant and the yield, the owning-home prompt wake and the ledger records above, wired into `bin/fm-spawn.sh` at the lane-capacity admission block (around lines 4878-4912) and at metadata publication (where the turn and waiting record are removed on a start).
The review-of fact is read from the brief before the gates only when the switch is on, so an off switch adds one file test.
Replay fixture (neutral names, no private facts): two isolated temporary homes under one temporary root home, `alpha` owning `review-a` (`Review of: build-a`, whose `state/build-a.meta` holds a ready PR line) and `beta` owning `build-b`, both projects plain local git repos, the fake terminal and worktree tool of `tests/fm-lane-capacity-integration.test.sh`, and a fixed lane cap where the real `fm-capacity.sh --spawn-gate` decides from synthetic `state/*.meta` records.
Replay timeline, shifted onto the fake clock: at T0 the cap is full, `review-a` is refused (exit 75, waiting record written with `deferred_at=T0`); at T0+377 s one lane frees (a synthetic record removed) and `build-b` is dispatched: it must exit 75 naming `review-a`, `alpha`'s wake queue must gain `check: review-turn review-a`, and `beta` must hold a retry record; then `review-a` is dispatched and launches, removing the turn; then `build-b` is dispatched and is deferred by the ordinary full cap (no second yield).
Variants in the same test: the same timeline with `review-a`'s backlog item held, where `build-b` launches at once and nothing is written; two waiting reviews with different `deferred_at` (the earlier gets the turn) and equal `deferred_at` (the lower home path then task id gets it, run twice to prove it is stable); a review refused only by project capacity, a review whose brief was replaced with another `Review of:`, a review whose reviewed task was cleaned up, a scout with no `Review of:`, and a hand-written waiting record whose task is already started, each of which gives no turn; and the switch off and the clock past the hard end, where the whole spawn output and every record match a run with no switch file.
Test: `tests/fm-review-turns.test.sh`, cases `replay_one_opening_review_goes_first`, `replay_held_review_build_goes`, `earliest_deferral_and_stable_ties`, `no_priority_without_machine_pressure_evidence`, `off_and_expired_change_nothing`.
Risk: concurrency.

### 2. No stranded work

Approach: every way a turn ends, what clears it, what the yielding build then does, and the longest the build waits (T is turn-seconds, default 90 s; P is the watcher poll, 15 s):

| Turn ends by | What clears it | The yielding build then | Longest wait for the build |
| --- | --- | --- | --- |
| Taken: the review launches | The review's fm-spawn removes the turn file and its waiting record at metadata publication, then appends `check: review-turn-retry` to the yielding home | Retried at once and admitted or ordinarily deferred by today's limits | The review's own spawn time |
| Review cannot start: its retry is refused by any gate or fails before publication | The review's fm-spawn EXIT path, as the turn holder, removes the turn file, leaves the waiting record with `turn=` set (so no second turn), and appends `check: review-turn-retry` to the yielding home after its locks are released | Retried at once | A few seconds after the refusal, under 30 s |
| Cancelled: the review's item is done, removed, or its brief deleted or replaced | Any reader (contender or the yielding home's watcher) finds the turn's review ineligible and treats the turn as ended; the next contender under the lane lock removes it | The watcher check fires the retry wake | P |
| Held after the grant | Same as cancelled: a held item is ineligible | The watcher check fires the retry wake | P |
| Owner dead: the owning home's watcher is not healthy | Same: an unhealthy owner makes the turn ended for every reader | The watcher check fires the retry wake | P |
| Machine restarted | The turn file survives but `ends_at` is in the past or its owner's watcher is not yet up, so it reads as ended; the yielding home's retry record survives and its watcher fires the wake on its first cycle | Retried by its first watcher cycle, and by the normal session-start re-evaluation of queued work | First watcher cycle after restart |
| Expired | `now >= ends_at` makes it ended for every reader | The watcher check fires the retry wake | T + P (105 s by default) |
| Switched off, or past the hard end | Every reader treats every turn and waiting record as absent, and fm-spawn writes nothing | The watcher check fires the retry wake on its next cycle, then the build launches by today's rules | P |

The watcher check: each cycle, only when `state/review-turn-retry/` exists (one directory test otherwise), for each retry record whose turn has ended by the rules above, append `check: review-turn-retry <task>` ("the review turn it yielded to has ended; dispatch it again now") to this home's own queue and remove the record; this is one file per yielded task, not a fleet scan, and no model is asked anything until the wake.
A dead or restarted yielding watcher loses nothing, because the record is durable and the queued backlog item is untouched.
Contention: all grant, take and yield decisions are made under the existing lane admission lock, so two homes and a third contender serialize there; the cross-home wake appends happen after that lock is released, and the yield path holds no lock when it exits.
Lost-task proof: a yield, like every capacity deferral, exits 75 before any brief render, endpoint, worktree, record or backlog move, so the task stays queued exactly as before.
Rollback proof: running the previous version's `bin/` (the merge base) over a home holding every new record shows the same spawn output and verdicts as a home without them, and the previous version's `bin/fm-fleet-ledger.sh` and its waits-file reader accept the new `on` values; this is the proof that records written by this version stay readable by the version before it.
Test: `tests/fm-review-turns.test.sh`, cases `race_two_homes_and_third_contender` (three spawns started together against one opening, repeated 10 times: exactly one launch per opening, one turn at most, no duplicate launch and every non-launched task still queued with its brief), `reviewer_refused_build_retried_within_30s`, `turn_ends_cancelled_held_owner_dead_restart_expired_off` (one sub-case per table row, each asserting the turn reads ended and the retry wake is queued within the stated bound on the fake clock), `no_renewal_no_starvation` (repeated contender attempts against one turn, then a fresh contender after it ends, which never yields again), `relaunch_running_and_uncongested_untouched`, and `previous_version_reads_new_records`.
Also run once each: `tests/fm-lane-capacity-integration.test.sh`, `tests/fm-project-capacity.test.sh`, the fleet-ledger test that covers `waiting`, and `bin/fm-lint.sh` limited to the changed files; and `bin/fm-doc-audience-check.sh`.
Risk: concurrency.

Items 1 and 2 share one library and one test file; item 2 builds on item 1's grant and yield and is built after it.

## Done when

- [x] 1. One turn under pressure
- [x] 2. No stranded work

## Sessions

- Session 1 (plan only): traced the admission path, wrote this plan; nothing built.
- Session 2 (plan only): put the plan under a `## Plan` heading so each item's entry and `Test:` line are found there; rechecked the named functions and line numbers in `bin/fm-spawn.sh`, `bin/fm-wake-lib.sh` and `bin/fm-dispatch-facts-lib.sh`; nothing built.
- Session 3 (item 1, claude-opus-5-5): built `bin/fm-review-turn-lib.sh` (switch, hard end, waiting records, eligibility, decision, grant, yield, owning-home prompt) and wired it into `bin/fm-spawn.sh`'s lane-capacity block and its record publication; documented it in `docs/configuration.md` "Review turns", `docs/fleet-ledger.md`'s `fm:capacity` row and fm-spawn's header; `tests/fm-review-turns.test.sh` passes all five item 1 cases (about 2 minutes).
  Also run once and passing: `tests/fm-lane-capacity-integration.test.sh`, `tests/fm-project-capacity.test.sh`, `tests/fm-fleet-ledger.test.sh`; `bin/fm-lint.sh` on the three changed scripts is clean.

- Session 4 (item 2, claude-opus-5-5): built turn endings and retries: the review's spawn gives its turn up on start or on any exit without a record (`spawn_review_turn_abort` in fm-spawn's EXIT path, after its locks are released) and retries the build that granted it at once; `fm-review-turn-lib.sh retry-scan <home>` (the library is now also a small command) sends each yielded build's retry once its turn has ended, run by the yielding home's watcher each poll while it holds a retry record (`review_turn_retry_tick` in `bin/fm-watch.sh`).
  `tests/fm-review-turns.test.sh` passes all eleven cases (item 1's five and item 2's six, 7 min 21 s; the ten races saw 15 yields); `bin/fm-lint.sh` on the four changed files is clean.
  Also run once and passing: `tests/fm-lane-capacity-integration.test.sh` (5 cases), `tests/fm-project-capacity.test.sh` (27 cases). `bin/fm-doc-audience-check.sh` flags only this notes file, which is unclassified by design.

- Session 5 (review round 1, claude-opus-5-5): fixed R1.1 to R1.18 (below). `tests/fm-review-turns.test.sh` passes all 16 cases in 10 min 25 s (the ten races saw 13 yields); `tests/fm-lane-capacity-integration.test.sh` (5) and `tests/fm-project-capacity.test.sh` (27) pass; `bin/fm-lint.sh` on the four changed scripts is clean.
  The item 1 and 2 notes above describe the first build; where they differ (90 s turns, claims renamed for one minute, the watcher's every-poll scan, the reserve flag as pressure), the Review round 1 notes and the library header are current.

- Session 6 (review round 1 fix check, claude-opus-5-5): fixed F1.2, F1.3, F1.4 and F1.7 (below), one commit each. `tests/fm-review-turns.test.sh` passes all 16 cases in 11 min 17 s; `bin/fm-lint.sh` on the three changed scripts is clean and the test file has no ShellCheck warnings (three unused loop variables removed). Where they differ from the Review round 1 notes (a 25 s turn, a 10 s wake-lock wait), the fix-check notes and the library header are current.

- Session 7 (review round 1 fix check 2, claude-opus-5-5): fixed G1.2, G1.3, G1.4 (no code, by ruling) and G1.7 (below). The new and affected review-turn cases pass, run once each in parallel (at most 80 s); lint is clean.

## Decisions made while building

- Item 1. Machine pressure in the fixtures is one shared `reserve-flag` file named by every home's fixed-cap `config/lane-capacity` (cap 9, `admit-spawns`): present means no opening, removed means one opening, read by the real `fm-capacity.sh --spawn-gate`. Reason: it is a synthetic capacity reading that is machine-wide across homes, which a fixed per-home cap is not, without the publish and damping steps of auto mode.
- Item 1. The replay's last step launches the build (its one yield is spent and no turn is live) instead of deferring it on a full cap, because with the flag removed the opening is still free; this proves "no second yield" directly.
- Item 1. Fleet-ledger waits use existing `on` values, not the plan's `review` and `turn`: the ledger's writer accepts only a fixed set (`on_ok` in `bin/fm-fleet-ledger.sh`), and it skips a wait whose `on` is unchanged. So the yielding build waits on `reviewer` (origin: the review) and the granted review on `firstmate` (origin: the build), which is also what each truly waits on; no ledger change is needed, so the version before reads them unchanged.
- Item 1. The yielding build's deferral says "dispatch it again once that turn ends"; item 2 adds the watcher's `review-turn-retry` notification and should then name it in that line and in `docs/configuration.md`.
- Item 1. Turn liveness under the lane lock re-reads only file facts; backlog and watcher facts come from the list read before the lock (`fm_review_turn_prepare`), and a turn whose review is not on that list counts as ended. Item 2 still owns everything that happens when a turn ends (retry wakes, the review's own refusal or failure on its EXIT path).

- Item 2. A retry is sent once: whoever first renames the retry record to `<task>.claimed.<pid>` queues the wake and removes it; a claim over a minute old (the sender died mid-send, or the machine restarted) is put back by the next scan. Reason: the review's spawn and the yielding home's watcher can both see the turn end at once, and a duplicate retry would dispatch twice.
- Item 2. The turn records only the build that granted it, so "taken" and "could not start" retry that build at once; any other build that yielded to the same live turn is retried by its own watcher's next poll (within 15 s). Reason: no list of yielders in a shared file, so no read-modify-write under contention.
- Item 2. "If the reviewer cannot start" is read as the review's spawn exiting without its record (any refusal or failure, checked: lane gate and project limit). If the review's home never dispatches it at all, the build waits the turn (90 s default) plus one poll; the 30 s bound applies to a start that fails.
- Item 2. The watcher runs the scan as a bounded subprocess (`fm_run_timed 20`), not by sourcing more libraries into the watcher, and only while `state/review-turn-retry/` holds a file; otherwise the cost is one directory test.
- Item 2. When a retry is sent, the yielding build's ledger wait goes back to `capacity` (origin: the review), recording when the turn ended; the wake line says why (taken, could not start, expired, held or blocked, cancelled or replaced, owner not running, off).
- Item 2. The rollback proof unpacks the merge base's `bin/` with `git archive` into the test's temporary directory (no worktree) and runs that fm-spawn over a home holding every new record; it skips itself once the merge base already has review turns.
- Item 2. Yield records (`state/review-turn-yields/<task>`) of a build that is cancelled before it ever starts are left behind; they are inert (they only stop that task yielding again).

## Tried and failed

- Item 1. The fake watcher's background `sleep` inherited the fixture's stdout, so `c=$(make_case ...)` waited for it forever; it now redirects its output.

- Item 2. The retry-scan command first failed every backlog read because `fm-backlog-transition-lib.sh` needs `fm-tasks-axi-lib.sh` sourced first.
- Item 2. The restart case first lost its retry: a claim left by a sender that died was never returned, so the scan now returns claims over a minute old.

## Last good commit

The commit that ticks the review round 1 fix check 2 (session 7); `git log` on this branch names it "Fix the review round 1 second fix check".

## Review round 1

- [x] R1.1. critical: `bin/fm-review-turn-lib.sh:191`, `:236`, `:367` — Delivery of the review’s own prompt can end its turn: the real watcher exits on an actionable wake (`bin/fm-push-transition-lib.sh:115`), and Claude explicitly does not re-arm until the handling turn ends (`docs/supervision-protocols/claude.md:9`); during that healthy gap a yielding watcher can send the build’s retry or a contender can delete the turn and take the opening before the review dispatches. The fixture’s sleeping fake owner never exits on delivery.
- [x] R1.2. critical: `bin/fm-spawn.sh:4942–4951`, `bin/fm-review-turn-lib.sh:281–288`, `:409–417` — A killed yielding spawn can spend the review’s turn before either durable retry obligation or owner prompt exists: stop it after the shared grant commits and before the per-home writes. Neither home can replay that unfinished grant; the build remains queued without the prompt promised by the deferral, and the review can spend its sole turn without ever hearing about it. Per-home write failures are also ignored after committing the grant.
- [x] R1.3. critical: `bin/fm-review-turn-lib.sh:332–340`, `:384–387` — Sender death is neither bounded nor exactly-once: death after claim but before append leaves the retry ineligible for recovery until `find -mmin +1` (already beyond 30 seconds); death after append but before unlink can append it again after the first wake was acknowledged. The restart fixture backdates a pre-append claim to 2020, so it proves neither property.
- [x] R1.4. critical: `bin/fm-review-turn-lib.sh:350–371`, `bin/fm-watch.sh:1909–1919`, `bin/fm-spawn.sh:4932` — The 30-second retry bound is not enforced: a healthy owner that cannot dispatch leaves the turn live for the default 90 seconds plus polling; even if it does attempt a spawn, it can be stuck in the 120-second admission-lock wait before the refusal cleanup runs. The passing timing test measures one immediate gate refusal with no contenders, not these paths.
- [x] R1.5. critical: `bin/fm-spawn.sh:2375`, `bin/fm-review-turn-lib.sh:306–313` — A review’s abort can delete another review’s new turn: the abort runs without the lane lock, checks ownership, then separately reads fields and unlinks the shared pathname. A contender can expire A and write B between that check and unlink; A then removes B’s valid turn, letting another build take its opening.
- [x] R1.6. critical: `bin/fm-review-turn-lib.sh:268–272` — If the oldest waiting review itself retries first while a younger review waits and there is no active turn, the loop skips the oldest review’s own record and grants the younger review the opening instead. The ordering test always sends a separate build as the contender and misses this inversion.
- [x] R1.7. critical: `bin/fm-spawn.sh:4924–4942`, `bin/fm-review-turn-lib.sh:204–208`, `:233–236` — Grant and expiry use pre-lock evidence: a hold or switch-off while a build queues for the lock can still cause it to yield, and a contender whose snapshot predates a newly registered wait can clear another contender’s valid grant as missing from that snapshot. Refreshing the clock only before the lock also lets a queued spawn apply a turn past expiry or across the trial cutoff.
- [x] R1.8. `bin/fm-spawn.sh:2319–2322`, `:8843–8850`, `bin/fm-wake-lib.sh:3003–3008` — On review failure or start, the cross-home retry can wait for the target wake-queue lock while still holding the spawning home’s task-set lock; the added path therefore waits inside a lock and can stall other lifecycle operations in that home. The per-poll retry worker can separately add up to 20 seconds to an active watcher pass, with a fresh backlog probe per retry record (`bin/fm-watch.sh:1909–1919`, `bin/fm-review-turn-lib.sh:367–398`).
- [x] R1.9. `bin/fm-spawn.sh:4962–4964`, `bin/fm-capacity.sh:1037–1054`, `:1277–1285`, `:1323` — Exit 75 does not prove machine pressure: a missing reading or unavailable auto budget returns the same status, and the code registers that refusal as priority anyway; the pressure fixture uses a reserve flag, not independently measured saturation.
- [x] R1.10. `bin/fm-review-turn-lib.sh:157–164`, `:176–181` — Replacement with the same `Review of:` text inherits the original wait or spent turn: a re-scoped brief or a changed head on the same pull-request URL is indistinguishable from the old review, because only that string and the existence of metadata are checked.
- [x] R1.11. `bin/fm-review-turn-lib.sh:107–112`, `:278` — `turn-seconds 090` passes the decimal range check but is expanded as invalid octal in Bash arithmetic when a turn is granted, aborting a spawn instead of launching normally or granting a 90-second turn.
- [x] R1.12. `tests/fm-review-turns.test.sh:50–51`, `:346–349`, `:588–595` — Two advertised protections can pass without exercising their target: the purported unrelated scout is a ship, and the relaunch case captures but never checks its exit status, so a relaunch that fails before admission still passes the negative assertions.
- [x] R1.13. Quick check, item 1: The replay matches the 22 Dec times and order with stand-in tasks, but does not use the Ripplez and Liminal UI dispatch records. Removing the shared pressure flag proves admission reopened, not that exactly one slot was available: the build also launches while the review is still in flight.
- [x] R1.14. Quick check, item 1: The test checks that the owning home’s queue contains a prompt, then manually retries the review. It does not assert exactly one prompt or check that the prompt asks for an immediate retry.
- [x] R1.15. Quick check, item 1: The tie cases only compare reviews in different homes. They do not prove deterministic selection when equally old reviews share a home.
- [x] R1.16. Quick check, item 1: The fixtures do not isolate dispatch facts from task names: the positive task is named `review-a`, and the supposed unrelated scout is created as `--kind ship`, so no actual scout is tested.
- [x] R1.17. Quick check, item 1: The replacement case changes `Review of:` to a target with no state record, so it does not prove that replacing the target with other valid work invalidates the old wait. The stale case removes the reviewed work but does not test an aged-out wait for otherwise valid work.
- [x] R1.18. Quick check, item 1: The “unverified demand” cases start with a real machine-pressure refusal and then mark the review started or remove its watcher. They do not test whether an otherwise plausible wait with no verified queued demand is denied priority.

R1.1 to R1.11 share one library and were fixed together in one commit; R1.12 to R1.18 are the test changes that prove them, in the same commit.
How each was fixed (bin/fm-review-turn-lib.sh's header owns the rules):

- R1.1. A turn's liveness reads file facts only (switch, clock, the wait still holding); the owner's watcher and backlog are read only when granting, so delivering the prompt cannot end the turn. Test: `test_prompt_delivery_keeps_turn`.
- R1.2. A grant writes the build's yield and retry records, the owner's prompt (`prompts/<turn_id>`) and the wait's spent count before the turn itself, all under the lane lock; any failed write grants nothing. A prompt a killed spawn never sent is sent by the yielding home's next check, and a wait counts as spent only once its prompt went out (at most two grants otherwise). Test: `test_killed_yielder_leaves_retry_and_prompt`.
- R1.3. The rename claim and the one-minute recovery are gone: each wake is queued under that home's own wake-queue lock (a dead holder is reclaimed by the next), skipped when a row for the same turn is already queued, and its record removed before the lock is released. Test: `test_sender_death_is_bounded_and_once`.
- R1.4. `turn-seconds` is now 10 to 25 (default 25), and the yielding spawn leaves a one-shot timer that runs the retry scan at the turn's end, so the build is asked again within 30 s whatever the review does; the watcher is the backstop after a restart. Test: the timer case in `test_reviewer_refused_build_retried_within_30s` (review never dispatched, then stuck on the lane lock).
- R1.5. A refused review's EXIT path retakes the lane lock (10 s at most) before removing a turn, and only one naming its own task. Test: `test_fresh_evidence_under_the_lock`, abort case.
- R1.6. Walking the eligible waits, a contender that reaches its own wait launches instead of granting a younger one. Test: `order-self` in `test_earliest_deferral_and_stable_ties`.
- R1.7. The switch and clock are read again under the lane lock, and the backlog and watcher are read again there for the one review about to be granted; liveness never uses the pre-lock list. Test: `test_fresh_evidence_under_the_lock` (hold, switch-off, expiry while queued).
- R1.8. The review's retry is queued from the EXIT path after every lock is released (the task-set lock included); the watcher runs the scan only when a retry record is due, with a 5 s bound, and the scan reads no backlog. Test: `test_watcher_backstop`.
- R1.9. Only a refusal whose every reason is a measured full machine records a wait (`fm_review_turn_pressure`); a missing or unreadable reading, a captain reserve, battery, or a damped budget does not. Test: the classifier and reserve cases in `test_no_priority_without_machine_pressure_evidence`.
- R1.10. A wait also records its brief's checksum and the reviewed work's task, pr= and worktree head; any change starts a new wait. Test: `rescoped` and `new-head` cases.
- R1.11. `turn-seconds` is read as decimal (`10#`); 012 grants 12 s and 090 is out of range, so off. Test: `test_off_expired_and_malformed_change_nothing`.
- R1.12. The scout case spawns a real `--scout` with a scout backlog item; the relaunch case checks its exit status (the fake terminal now reports an agent-free pane). Tests: `scout` case, `test_relaunch_running_and_uncongested_untouched`.
- R1.13. Machine pressure is a synthetic memory reading judged by the real lane gate (`min-mem-free 20`), and every launch sets it back to full, so an opening admits exactly one worker; the replay's build retry then meets ordinary pressure. Reviews are identified only by a `Review of:` pull-request URL resolved through the home's dispatch record, with neutral numbered task ids (this repository is public, so no real records are copied).
- R1.14. The replay asserts exactly one prompt row and that it asks to dispatch the review again now.
- R1.15. Equal deferrals in one home go to the lower task id, run twice.
- R1.16. Task ids no longer say what they are; the scout is a real scout.
- R1.17. `replaced` points the brief at other valid reviewed work; `aged-out` asks 24 hours after a refusal of still-valid work.
- R1.18. `not-queued` (backlog row removed) and `finished` (done) leave a plausible wait with no queued demand, and give no turn.

Decision: the 30-second bound shortens the turn to 25 s at most (20 s since F1.4), so a review's home has that long to dispatch it after the prompt. Reason: the spec bounds the build's wait at 30 s if the reviewer cannot start, and a home that never dispatches is that case.

## Review round 1 fix check

- [x] F1.2. `bin/fm-spawn.sh:4942–4951`, `bin/fm-review-turn-lib.sh:281–288`, `:409–417` — A killed yielding spawn can spend the review’s turn before either durable retry obligation or owner prompt exists: stop it after the shared grant commits and before the per-home writes. Neither home can replay that unfinished grant; the build remains queued without the prompt promised by the deferral, and the review can spend its sole turn without ever hearing about it. Per-home write failures are also ignored after committing the grant. (not fixed: A kill after commit leaves a prompt record, but the watcher only scans at retry expiry, when it discards the unsent prompt; two such kills exhaust the review’s grants without notifying it.)
- [x] F1.3. `bin/fm-review-turn-lib.sh:332–340`, `:384–387` — Sender death is neither bounded nor exactly-once: death after claim but before append leaves the retry ineligible for recovery until `find -mmin +1` (already beyond 30 seconds); death after append but before unlink can append it again after the first wake was acknowledged. The restart fixture backdates a pre-append claim to 2020, so it proves neither property. (not fixed: If the sender dies after append and the wake is acknowledged before recovery, the queue lookup finds nothing and the surviving retry record causes a duplicate.)
- [x] F1.4. `bin/fm-review-turn-lib.sh:350–371`, `bin/fm-watch.sh:1909–1919`, `bin/fm-spawn.sh:4932` — The 30-second retry bound is not enforced: a healthy owner that cannot dispatch leaves the turn live for the default 90 seconds plus polling; even if it does attempt a spawn, it can be stuck in the 120-second admission-lock wait before the refusal cleanup runs. The passing timing test measures one immediate gate refusal with no contenders, not these paths. (not fixed: The 25-second turn plus the timer’s extra second and up to 10 seconds waiting for the wake-queue lock can exceed 30 seconds, even when the timer survives.)
- [x] F1.7. `bin/fm-spawn.sh:4924–4942`, `bin/fm-review-turn-lib.sh:204–208`, `:233–236` — Grant and expiry use pre-lock evidence: a hold or switch-off while a build queues for the lock can still cause it to yield, and a contender whose snapshot predates a newly registered wait can clear another contender’s valid grant as missing from that snapshot. Refreshing the clock only before the lock also lets a queued spawn apply a turn past expiry or across the trial cutoff. (not fixed: The clock is refreshed before the capacity gate, not at the decision, so an expired turn can still be honored; a new grant can also cross the cutoff during eligibility checks without a final recheck.)

How each was fixed:

- F1.2. Every home's watcher now runs the retry scan when the root home holds a pending prompt, so a prompt a killed granting spawn left reaches the owner at the next poll (15 s) while the turn lasts. A turn that ends with its prompt never tried gives its grant back (the spent record's turn_id becomes `returned-<id>`, claimed by a rename so it happens once); only a delivery that was tried and failed counts toward the two-grant cap. Tests: `kill-unsent` (two kills in a row, then a prompted turn, then no more) and `watcher-prompt` in `test_watcher_backstop`.
- F1.3. Under the target home's wake-queue lock the sender first stamps the record with the sequence its wake will take (`sent_seq=`), then queues it, then removes the record. A later sender that finds the stamp skips the wake when the row is still queued or the home has issued that sequence since (queued, then acknowledged), and queues it only when that sequence was never issued; a failed append removes the stamp. A dead holder's lock is reclaimed as before. Remaining edge: a lost or reset `.wake-queue.seq` counter makes an unissued stamp look unissued, so that case can repeat a wake rather than lose it. Tests: `sender-queued`, `sender-acknowledged`, `sender-stamped` in `test_sender_death_is_bounded_and_once`.
- F1.4. The turn is now 10 to 20 s (default 20), the yield timer sleeps exactly to the turn's end (no extra second) and scans with its clock pinned there, and every review-turn wake waits at most 5 s for a home's wake-queue lock (it was 10 s), so the timer asks for the build at most about 26 s after it yielded. A config of 21 s or more is out of range and turns the feature off, like any malformed value; nothing has been switched on anywhere yet. Tests: the `timer` case in `test_reviewer_refused_build_retried_within_30s` (default turn, the review's spawn stuck on the lane lock, another process holding the yielding home's wake-queue lock 4 s past the turn's end; retry within 26 s) and `over-ceiling` in `test_off_expired_and_malformed_change_nothing`.
- F1.7. `fm_review_turn_decide` reads the switch and the clock again at the decision itself (after the lane gate and the sweep of stale waits), and once more after the backlog and watcher reads of the review about to be granted, just before writing the grant; the turn's id and end come from that last reading. So an expired turn is not honoured, and no grant crosses a switch-off or the 2027-01-03T23:59Z hard end. Also fixed on the way: sending a prompt no longer clears the granting build's turn details when the switch went off in between. Tests: `gate-expiry`, `gate-cutoff`, `read-cutoff` and `prompt-after-off` in `test_fresh_evidence_under_the_lock` (the fake disk reading moves the clock while the lane gate runs under the lock, or arms the backlog read to move it).

## Review round 1 fix check 2

The spec's architect ruled on these four (ripplez#1224, comment 7968860791): G1.2 and G1.7 fixed fully with a failing-first test; G1.3 needs at least once, not exactly once; G1.4 needs no more code, the next watcher poll is enough when the wake-queue lock stays busy.

- [x] G1.2. A watcher can delete the review's prompt before the turn and its spent record are committed. A prompt whose turn is not committed yet must survive the watcher's scan.
- [x] G1.3. A sender that dies after stamping its sequence number but before appending can have its retry dropped as already sent. Recognise a sent retry by its own identity; when unsure, send again.
- [x] G1.4. If the wake-queue lock stays busy past the timer's five-second attempt, the retry waits for the next watcher poll and can pass 30 seconds.
- [x] G1.7. The clock is read before the existing turn's file checks and before the new turn's records are written. Read it at the decision, and again right before the commit.

How each was fixed (all in `bin/fm-review-turn-lib.sh`, one commit, since they share the same few functions):

- G1.2. `fm_review_turn_send_prompt` drops a prompt that is not live only when its own `ends_at` has passed, its committed turn (the turn file names its id) has ended, or the switch is off. A prompt with no committed turn and time left belongs to a grant still being written under the lane lock, and is left for that spawn. Test: `test_uncommitted_prompt_survives_watcher` (a test-only pause holds a real grant between its spent record and its turn while both homes' scans run; before the fix the scan removed the prompt and the owner was never prompted).
- G1.3. The `sent_seq` stamp and the sequence comparison are gone: the one record both sides read is the retry (or prompt) record itself. Under the home's wake-queue lock, the wake is queued unless a queued row already carries that turn, then the record is removed. A sender that dies before removing it leaves the record, and the next scan sends it again. Test: `test_sender_death_is_bounded_and_once` kills the sender between queuing and removing (`FM_REVIEW_TURN_TEST_KILL=after-wake`): with the row still queued nothing is added; after it was acknowledged the retry is sent again (before the fix it was lost), and the second dispatch of the build that started is refused, with one window opened.
- G1.4. No code, per the ruling. Within normal running the timer asks for the build within about 26 s; when the yielding home's wake-queue lock stays busy for more than 5 s, the retry comes at that home's next watcher poll. `docs/configuration.md` and the pull request say so.
- G1.7. `fm_review_turn_live` reads the clock again after the turn's file checks (never earlier than the clock it was given, so the timer's pinned clock reads the same), and `fm_review_turn_commit_grant` checks the switch and the clock right before writing the turn; if the hard end, a switch-off or the turn's end has passed, it commits nothing and puts the spent count back. Test: `test_clock_at_decision_and_commit` (a fake `cksum` moves the clock during the file checks; a wrapped writer moves it past the hard end while the spent record is written).

Each test failed against cb494cb1's library (with only the test hooks added) and passes now. Run once each, in parallel: the three tests above plus `test_fresh_evidence_under_the_lock` (80 s), `test_killed_yielder_leaves_retry_and_prompt` (33 s) and `test_watcher_backstop` (15 s), all passing. `bin/fm-lint.sh` on the two changed scripts is clean.

## Review round 1 fix check 3

- [x] H1.2. `fm_review_turn_send_prompt` read liveness before the turn file's id, so a grant committed between the two reads looked like a committed turn that had ended and its prompt was dropped.
- [x] H1.4. `fm_review_turn_retry_scan` ran each retry's fleet-ledger write in the foreground before the next retry, so a slow ledger write delayed another build's retry.
- [x] H1.7. `fm_review_turn_still_before` compared its last clock reading only with the turn's end; the hard end was checked against an earlier reading.

How each was fixed (all in `bin/fm-review-turn-lib.sh`, one commit, since they share the same few functions):

- H1.2. The turn file's id is read before the liveness check, and only that earlier reading can say "its committed turn has ended"; a turn committed after it leaves the prompt for the granting spawn or the next scan. The same shape was in `fm_review_turn_end_why` (id matched, then liveness re-read the turn file, which a new turn could have replaced): it now counts the turn as live only when the liveness read names the same id. Test: `test_prompt_kept_when_grant_commits_mid_read` (a wrapped liveness check commits the turn right after it reads; the prompt survives and the next scan sends it once).
- H1.4. The scan queues every due retry first and writes the ledger lines after all of them; outside a scan (a review's own exit path) the single retry writes its line straight after, as before. Test: `test_retries_queued_before_ledger_writes` (the ledger's lock is held; both retries are queued within 5 s, and both ledger lines are written once it frees).
- H1.7. The one last reading is compared with both the turn's end and `FM_REVIEW_TURNS_HARD_END`. Every decision path (`fm_review_turn_live`, the grant's commit) ends in this check, so the earlier two-reading spots in `fm_review_turn_decide` are covered by it. Test: `test_one_reading_against_both_ends`.

Each new test failed against 80847bae's library and passes now. Run once each, in parallel: the three tests above plus `test_uncommitted_prompt_survives_watcher`, `test_clock_at_decision_and_commit`, `test_killed_yielder_leaves_retry_and_prompt`, `test_watcher_backstop`, `test_sender_death_is_bounded_and_once`, `test_replay_one_opening_review_goes_first`, `test_turn_ends_cancelled_held_owner_dead_restart_expired_off` and `test_fresh_evidence_under_the_lock`, all passing. `bin/fm-lint.sh` on the two changed files is clean.
