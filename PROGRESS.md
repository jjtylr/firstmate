# Progress: track a review request through to its verdict

Spec: jjtylr/ripplez#1329. Branch: `fm/ripplez-1329-review-request`, cut from firstmate main at 7c347c49.
Build shape: session by session. Session 1 planned; session 2 built item 1, then items 2 and 3 on firstmate's instruction to carry on through to an open pull request.

## Terms used below

- **Main**: the main firstmate home that supervises both mates. The request travels through it.
- **Requesting mate**: the secondmate home whose ship child built the pull request that needs the review.
- **Reviewing mate**: the secondmate home that runs the required review and posts the review mark.
- **Review mark**: an existing commit status context, named in private configuration, that the reviewing mate posts on the exact head commit. It is the only proof that the review happened.
- **Guard**: an existing check on the pull request that waits for the review mark and is re-run after it lands. It is shown separately and never counts as proof.
- **Route**: one private configuration line in main naming requesting mate, reviewing mate, repository, review kind (the mark's context), guard context, and the forge login allowed to post the mark.
- **Request key**: `sha256(repository NUL pull-request-number NUL full-head-sha NUL review-kind)`, first 16 hex characters. One durable request per key.

## Plan

Shape, shared by all three items. One new script, `bin/fm-review-request.sh`, with a library `bin/fm-review-request-lib.sh` that owns the record format, the readiness check and the phase derivation. Its header owns the mechanics; `docs/configuration.md` gets one section, "Review requests (config/review-route)", owning the switch and the route format in operator terms. No new service, daemon, permission, mark, or review round (spec "Left out").

Records (all `key=value`, written whole through a temp file and `mv`, schema `fm-review-request.v1`):

- Main: `state/review-requests/<key>` - the request. Fields: `key repo pr_url pr_number head kind requester requester_task reviewer route_line_cksum ready_at found_at persisted_at phase phase_at delivered_at delivery_id delivery_attempts picked_up_at claim_task reviewer_started_at verdict verdict_at verdict_ref guard_state guard_at withdrawn_reason escalated_stall escalated_at`. `phase` is one of `requested picked-up waiting-capacity reviewer-started changes-needed marked withdrawn`, always re-derived from facts on each pass and only recorded for display and timing.
- Main: `state/review-requests/<key>.log` - one tab-separated line per phase change, for the item 3 figures.
- Reviewing mate: `state/review-claims/<key>/` - atomic `mkdir` claim, holding `claim` (`key task claimed_at pr_url head kind`). Never removed automatically.

Decisions that hold across items:

- **Main holds the request, not either mate.** Reason: the spec says "through main", main already supervises both mates and can read both local homes, and it is the one place a restart of either mate cannot lose the record.
- **Readiness is one function, `fm_review_request_ready`**, called from the watcher's check sweep in main (normal path), from the same sweep after restart (restart), and before every later step (dispatch, claim, start, result). Reason: spec item 1, "one readiness check on the normal path, existing poll and restart". It reads only durable facts: the route line, the requesting mate's task record (`state/<task>.meta`: `pr=`, `pr_head=`, kind ship, not a scout or secondmate), the task's newest crew status line through the existing `pr_check_reported_url`-style reader (a ready `done:` PR line, or a `paused` review wait that names only that PR), and the forge (pull request open, not draft, head equal to `pr_head`, the review kind present in the base branch's required contexts through `github_read_required_contexts`, no successful review mark on that head, every other check settled and green except the guard). It never parses prose from status notes, inboxes or chat.
- **Automatic delivery is off unless `config/review-route` exists in main and its first line is `deliver on`.** `deliver off` (or deleting that line) stops sending but the scan still records and keeps every request; turning it back on sends what is outstanding. Reason: brief says off by default, and the spec asks to show disabling without losing requests.
- **Delivery reuses `bin/fm-send.sh`** to the reviewing mate with `--fire-and-forget rr-<key>`: one delivery id per request, so a resend is the same delivery and the existing inbox deduplicates it. Persist the request record (phase `requested`, `persisted_at`) before calling fm-send. Reason: spec "persist before sending", "retry the same delivery with a bound"; fm-send's fire-and-forget id already gives idempotent resend.
- **The message is a fixed template** naming the key, the pull request URL, the full head, the review kind, and the one command the reviewing mate runs: `bin/fm-review-request.sh claim <key> <review-task-id>` before it spawns the reviewer, and `Review request: <key>` as a line in that reviewer's instructions. Nothing in the message is evidence of anything.
- **Claim once before starting is enforced in code, not left to the mate.** `claim` takes the atomic `mkdir` in the reviewing mate's home after rechecking readiness through main's record; a second claim for the same key prints the existing holder and exits nonzero. `bin/fm-spawn.sh` gets the smallest possible hook (one sourced function call near the existing `Review of:` handling): a brief with `Review request: <key>` must hold that key's claim under its own task id, and a brief whose `Review of:` names a pull request with a claim held by a different task is refused. Reason: "one request starts two reviewers" is the spec's checkable failure; the PR names this `fm-spawn.sh` change because #1289's build also touches that file.
- **Proof of review is only the review mark** read from the forge's commit statuses for the exact head, with state success and creator login equal to the route's allowed login. A message, a builder's text, a status line, a request record or a claim never proves or clears anything. Reason: spec item 2 and the "forged evidence" row.
- **Shared view through existing status.** Each phase change is delivered to both mates as one fire-and-forget `fm-send` with delivery id `rr-<key>-<phase>` (their existing durable task inbox), carrying the same head, owner (who owes the next action), timestamps and next action, and `bin/fm-review-request.sh show [<key>|--pr <url>]` prints the same view from main's record. Reason: both mates already read their inbox; no Bridge UI or new surface (spec "Left out").

### 1. Find or create one durable request when a frozen commit needs the review

Approach: add `bin/fm-review-request-lib.sh` (record read/write, key, route parse, `fm_review_request_ready`) and `bin/fm-review-request.sh scan`. Wire `scan` into `bin/fm-watch.sh`'s check sweep next to `fm-pr-check.sh scan`, run only when `config/review-route` exists, bounded by the same check timeout (`run_check_capture`). For each route, walk the requesting mate's home (found through `data/secondmates.md` via `bin/fm-secondmate-registry-lib.sh`; local homes only, a remote mate is skipped with one log line, spec "Left out") for ship tasks with `pr=` on the route's repository; for each ready one compute the key, create the record if absent (`found_at`, `ready_at` = the ready status line's `at=`), and when delivery is on and the record is `requested` with no confirmed delivery, persist then send. A record whose task is no longer ready is set `withdrawn` with the reason (closed, draft, head replaced, held, task gone), and redelivery stops. A replaced head is a new key; the old key goes `withdrawn` with `head replaced`.

Bounded retry: a send that fails or is unconfirmed is retried on later passes with the same delivery id, at most `FM_REVIEW_REQUEST_MAX_SENDS` (3) times; after that the record carries `escalated_stall=delivery` and one check wake to main names it. Concurrency: every record mutation takes a per-key owner-checked `mkdir` lock (`fm-wake-lib.sh` style); a second concurrent scan skips a locked key.

Test: `tests/fm-review-request.test.sh`, item 1 cases, in disposable homes (main, requesting mate, reviewing mate) with a fake `gh` that serves pull request, required contexts and commit statuses from files:
- `ready_sweep_creates_one_request` - a ready frozen commit yields one record and one delivery by the next pass; the stopped-twin shape (task not ready, same pending guard) yields none.
- `lost_wake_or_buried_request` (failure row 1) - no wake and a ready line followed by a working-prose line: the pass still finds it from durable facts; record written before the send (kill between write and send, rerun sends once).
- `lost_receipt_concurrent_restart` (failure row 2) - an unconfirmed send is retried with the same delivery id up to the bound; two scans at once produce one record and one inbox message; a restart after enqueue does not enqueue a second.
- `withdrawn_before_dispatch` (failure row 6, dispatch part) - closed, draft, held, replaced head: no send, old record withdrawn, redelivery stops.
- `missing_or_forged_evidence_readiness` (failure row 8, readiness part) - missing `pr_head`, unreadable required contexts, a route naming another mate's task, a status line naming a different PR: no request, and `show` prints the missing proof.
- `delivery_off_keeps_records` - with `deliver off` records are made and kept, nothing is sent; switching on sends each outstanding request once.

Risk: concurrency

### 2. Claim, start, verdict and the shared view

Approach: add `claim <key> <task>` (run in the reviewing mate's home; reads main's record through the route's main home path, rechecks readiness, atomic `mkdir`), the `bin/fm-spawn.sh` hook described above, and phase derivation in `scan`: `picked-up` when the claim exists; `waiting-capacity` when the claiming task's review-turn wait record (`state/review-turns/waits/...`, owned by `bin/fm-review-turn-lib.sh`) or a lane-gate refusal for it exists and it has no `state/<task>.meta`; `reviewer-started` when the reviewing mate has `state/<task>.meta` for the claiming task and its instructions carry `Review request: <key>`; `changes-needed` when the review mark on the head is failure/error from the allowed login, or the reviewer reports changes needed through its `done:` line pointing at its report; `marked` when the mark is success from the allowed login on the current head. On `marked` or `changes-needed`, main delivers the verdict to the requesting mate (fire-and-forget id `rr-<key>-verdict`) pointing at the reviewing mate's result (the reviewer's report path, or the mark's target URL), and reads the guard separately (`guard_state` pending/rerun-needed/green/red). The requesting mate still merges; nothing here merges, marks, or re-runs checks.

Adoption: when the reviewing mate already has exactly one review task whose `Review of:` names this pull request and whose recorded reviewed head equals the request head, `scan` records the adoption as the claim (writes the claim for that task) instead of asking for a pickup. Two candidates, or one whose head cannot be proven, sets `escalated_stall=ambiguous-adoption` and sends one notice to the reviewing mate before any start; `claim` refuses until it is resolved.

Stalls: no pickup after `FM_REVIEW_REQUEST_PICKUP_GRACE` (default 30 min after confirmed delivery), or no phase progress after `FM_REVIEW_REQUEST_STALL` (default 2 h), first resends once (bounded recovery), then escalates once per stall (`escalated_stall=<phase>@<phase_at>`) to the mate that owes the next action through its inbox and one check wake in main. A capacity wait is reported once as a capacity wait, not a stall. Other requests and other work continue.

Rechecks: readiness is rerun before dispatch (item 1), claim, start (the spawn hook checks the record is not withdrawn and its head equals the brief's) and result (a mark on an older head never clears a newer head; the old key is withdrawn and the new head is a new request).

Test: `tests/fm-review-request.test.sh`, item 2 cases:
- `claim_once_then_start` - one claim, a second claim refused, spawn with `Review request:` refused without the claim, a second `Review of:` spawn for a claimed pull request refused (fake spawn path).
- `manual_review_adopted` (failure row 3) - one matching manual review task is adopted; two, or one with an unprovable head, escalate to the reviewing mate and block the claim.
- `restart_between_claim_launch_receipt` (failure row 4) - claim made, process killed before spawn, before meta, before the delivery receipt: rerun reconciles the actual reviewer and never starts a second; a timeout alone escalates rather than restarting.
- `no_pickup_or_stale_escalates_once` (failure row 5) - bounded resend, then exactly one escalation per stall to the owing mate; capacity wait reported separately; an unrelated request still progresses.
- `withdraw_at_claim_start_result` (failure row 6, later parts) - withdrawal or a new head between steps stops claim/start, and a stale mark cannot clear the new head.
- `verdict_when_requester_offline_and_guard_fails` (failure row 7) - verdict delivered later from the record without another review; guard shown red/rerun-needed and the gate stays visible.
- `forged_evidence_never_clears` (failure row 8, proof part) - a mark from another login, a mark on another head, a request record set to `marked` by hand, a builder `done:` line saying "reviewed": none yields `marked`.
- `shared_view_same_for_both` - both mates' inbox notices and `show` carry identical head, owner, timestamps and next action for each phase.

Risk: concurrency

### 3. Replay the failure table, figures, off switch and rollback

Approach: `tests/fm-review-request-replay.test.sh` replays every failure-table row end to end through the real `scan` in the watcher sweep, the real `fm-send` inbox delivery, the real `claim`, and the `fm-spawn` hook (with a fake runtime backend as other spawn tests use), and prints for each row the elapsed time, the number of actual reviewer starts (must be 0 or 1), and the final phase. Add `bin/fm-review-request.sh report [--last <n>]` reading the `.log` files: per request ready-to-dispatch time (`ready_at` to `picked_up_at` and to `reviewer_started_at`), unclaimed requests, and duplicate starts (more than one reviewer task carrying the key), over the last n eligible builds (default 10). The report only reads; nothing on the merge path calls it. Document in `docs/configuration.md` how to turn delivery on and off and that off keeps every request; state in the script header and the doc that the live first handoff and the ten-build figures are measured after merge.

Rollback: prove the previous version reads this version's records - run the commit before this branch's `bin/fm-watch.sh` check sweep, `bin/fm-wake-drain.sh`, `bin/fm-crew-state.sh` and `bin/fm-spawn.sh` refusal path against homes holding `state/review-requests/`, `state/review-claims/`, the `.log` files and the delivered inbox notices, and show they ignore or plainly display them with no error and that task status stays readable.

Test: `tests/fm-review-request-replay.test.sh`:
- `replay_failure_table` - one case per failure row through the real delivery and claim paths, printing elapsed time and starts; asserts starts <= 1 and no clearance without the mark.
- `report_figures` - ready-to-dispatch time, unclaimed and duplicate-start counts on a synthetic ten-build history.
- `disable_keeps_requests` - `deliver off` mid-flight keeps every record and claim; on again resumes with no duplicate send.
- `rollback_reads_records` - previous version's sweep, drain and crew-state run cleanly over the new records.

Risk: data

## Done when

- [x] 1. Find or create one durable request
- [x] 2. Claim, start, verdict and shared view
- [x] 3. Replay, figures, off switch, rollback

## Notes

### Item 1 (session 2): what was built and decided

- `bin/fm-review-request-lib.sh` owns the route file, the key, the record and `fm_rr_ready`; `bin/fm-review-request.sh` has `scan` and `show`. `bin/fm-watch.sh` runs `scan` in the check sweep while `config/review-route` exists, right after the PR-record scan, and queues only a cut at the check bound (the scan queues its own notices).
- Route lines are `route requester=<id> reviewer=<id> repo=<host>/<owner>/<repo> review=<context> guard=<check> login=<login>`, field=value tokens, so the route reads plainly and an unknown or missing field makes the whole file invalid (reported once by a `check: review-request:` wake), never a quiet misroute.
- The ready-report reader moved from `bin/fm-pr-check.sh` into `bin/fm-dod-lib.sh` as `fm_dod_reported_pr_url`, unchanged, because sourcing `fm-pr-check.sh` runs it. `fm-pr-check.sh` calls the moved function; its header still owns the rule. The PR should name this.
- Readiness distinguishes `ready`, `not-ready` (withdraws open requests of that task), `missing` (a fact could not be read: nothing created or withdrawn, kept for `show`), `marked` (the review already landed on that head: left for item 2), and `elsewhere` (not a candidate: skipped quietly).
- Delivery goes only to requests found ready in the same pass, which is the recheck before dispatch. A marked secondmate send with `--fire-and-forget <key>` uses fm-send's idempotent inbox write, and the message body is fixed for a key, so a resend after a lost receipt lands on the same inbox record. Each attempt is counted in the record before it is made; three attempts, then one wake.
- Each task's last non-ready verdict is kept in `state/review-requests/.task-<mate>--<task>` for `show`. Its fields are tab-separated with `-` for empty, because `read` joins adjacent tabs (that was the one failed test run).
- The message tells the reviewing mate to run `bin/fm-review-request.sh claim <key> <task>`, which item 2 adds.
- Not done in item 1, by the plan: claim, phases after `requested`, the shared view, stall escalation other than delivery, and the rollback proof (item 3).

### Item 2: what was built and decided

- `claim <key> <job> [--resolve]` runs in the reviewing mate's home and reads main's request through that home's `.fm-secondmate-parent` binding. It refuses a withdrawn request, a request for another mate, a route main no longer has, a request adopted by another job, an ambiguous request without `--resolve`, and a head that moved, then takes one atomic `mkdir` under `state/review-claims/<key>/`.
- `bin/fm-spawn.sh` gets one sourced library and one call, `fm_rr_spawn_gate`, right after it reads `Review of:` from the brief, plus a header pointer. That is the only `fm-spawn.sh` change; the PR names it because #1289's build also touches that file.
- Phases are derived on every pass from facts, never from the record's own phase, so a hand-edited phase is overwritten. changes-needed comes only from a failing or erroring review mark from the route's login. A reviewer's `done:` line is not used, because it can land before the mark and would send a wrong verdict for a few minutes.
- waiting-capacity reads the existing review-turn wait record in main's `state/review-turns/waits/` (main is the root home of its mates), matched by the reviewer's home and job, so no new record was needed.
- Adoption is written into main's record (`adopted=1`, `claim_task`), not into the reviewing mate's home, so main never writes into a mate's state. The spawn check reads it too.
- Notices are one fire-and-forget send per request, name and recipient, counted before each attempt and bounded like the request itself. Every value in a notice is set once, so a resend has the same body and lands on the same inbox record.
- A withdrawn request that was sent or claimed tells the reviewing mate to stop.
- Tried and failed: the real spawn refuses in the build host's copy, which has no git history, so the test runs the spawn from a copy of the code root with its own history. A config line granting the home publication did not help, because the history check comes first.

### Item 3: what was built and decided

- `bin/fm-review-request.sh report [--last <n>]` reads the records and the reviewing mate's jobs: per request the seconds from ready to delivered, to picked up (ready-to-dispatch) and to reviewer started, whether it was claimed, and how many reviewer jobs carry its key; then the median ready-to-dispatch time, unclaimed requests and duplicate starts. It only reads; nothing on the merge path calls it.
- The shared fixtures moved to `tests/review-request-helpers.sh` so the replay suite uses the same homes and fake forge.
- `tests/fm-review-request-replay.test.sh` replays each failure row through the real send, claim and spawn and prints one line per row with elapsed seconds, reviewer starts and final phase. The rollback case runs the previous version (the merge-base, 7c347c49) from `FM_REVIEW_REQUEST_OLD_ROOT`: its watcher sweep, wake drain and current-state read run cleanly over every record this version writes, and they change none of them. Without that variable the case says it was skipped; on the build host the job clones that commit first.
- Still to come after the merge, by firstmate: turning the local route on, the first live handoff, and the figures over ten eligible builds (read with `report`).
- Seen on the rehearsal: with eleven requests found at once, one delivery fell past the scan's 25-second budget and was claimed before a later pass sent it; the scan carries on next sweep, so nothing is lost, but a large backlog is delivered over several sweeps.

### Test runs

- `tests/fm-review-request.test.sh`: 8 of 8 pass on the build host (bash 5.3), including the real watcher sweep and the real fm-send inbox.
- After item 3: `tests/fm-review-request-replay.test.sh` 11 of 11 pass in 186 s with the previous version given; every row shows at most one reviewer start.
- After item 2: 16 of 16 pass, including the real `bin/fm-spawn.sh` refusals and start, and lint on the review-request scripts and test is clean.
- `tests/fm-pr-check-security.test.sh`: 92 of 92 pass after the ready-report reader moved (871 s on the build host).
- `bin/fm-lint.sh` on the changed scripts and the new test: clean.
- The build host refused runs for memory pressure for about 40 minutes of this session; runs went through once it cleared.

- Last good commit: item 3.
- Stays out of `bin/fm-pr-merge.sh`, the session runner, the fix check, the outcome and acknowledgement path, `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh` and `bin/fm-capacity.sh`. `bin/fm-spawn.sh` gets one small hook (item 2) and the PR names it.
- Tests and lint run only on the build host through `bin/fm-offload.sh`, one at a time, under its load rule.
- Build host quiet window: on 24 December from 07:15 to 08:30 UTC (1:15 to 2:30 AM Central) the build host is held for another project's deciding run, which needs its load under 2. Start no tests, pushes or other jobs on it that would still run at 07:45 UTC, and start none between 07:15 and 08:30 UTC. Stop nothing already running; editing and work elsewhere go on. The window ends by itself at 08:30 UTC, with no all-clear to wait for.

## Review round 1

- [ ] R1.1. critical: decide that a review is required from the configured guard, keep the mark as the only proof
- [ ] R1.2. critical: one admission decision under one lock for every reviewer start and claim
- [ ] R1.3. critical: recheck at claim, dispatch and spawn; retry withdrawal notices; keep each occurrence apart
- [ ] R1.4. critical: per-request budget, resume from a cursor, send first, isolate and report bad records
- [ ] R1.5. critical: keep the forge's status order; show a verdict only from current proof
- [ ] R1.6. critical: with no route the spawn gate refuses nothing
- [ ] R1.7. publish claims whole; tell no launch, live and uncertain launches apart; repair; valid capacity waits
- [ ] R1.8. retryable verdict, fixed delivery text, guard changes and withdrawals told to both mates
- [ ] R1.9. count recorded launches and keep them after cleanup; a missing count fails
- [ ] R1.10. failure-table tests exercise the real case for every row; pin the rollback test
- [ ] R1.11. take private details out of PROGRESS.md and correct its coverage claims
