# Progress: track a review request through to its verdict

Spec: the tracker issue this pull request closes.
Build shape: session by session.
Session 1 planned; session 2 built items 1 to 3; session 3 fixed review round 1, which reworked the readiness check, the admission of reviewers and the scan; session 4 fixes what the fix check of round 1 found still open.

## Terms used below

- **Main**: the main firstmate home that supervises both mates.
  The request travels through it.
- **Requesting mate**: the secondmate home whose ship child built the pull request that needs the review.
- **Reviewing mate**: the secondmate home that runs the required review and posts the review mark.
- **Review mark**: an existing commit status context, named in private configuration, that the reviewing mate posts on the exact head commit.
  It is the only proof that the review happened.
- **Guard**: an existing required check on the pull request that waits for the review mark and is re-run after it lands.
  It decides that a review is required; it is shown separately and never counts as proof.
- **Route**: one private configuration line in main naming requesting mate, reviewing mate, repository, review mark, guard, and the forge login allowed to post the mark.
- **Request key**: `sha256(repository NUL pull-request-number NUL full-head-sha NUL review-kind)`, first 16 hex characters.
  One durable request per key.
- **Occurrence**: one opening of a request on its head.
  A request withdrawn and found ready again on the same head is a new occurrence with its own delivery, claim and notices.
- **Launch receipt**: the record the admission check writes in the reviewing mate's home for every reviewer start it admits, kept after cleanup.

## Plan

Shape, shared by all three items.
One script, `bin/fm-review-request.sh`, with a library `bin/fm-review-request-lib.sh` that owns the records, the readiness check, the reviewer derivation and the admission check.
Their headers own the mechanics; `docs/configuration.md` "Review requests (config/review-route)" owns the switch and the route format in operator terms.
No new service, daemon, permission, mark, or review round (spec "Left out").

Records (all `key=value`, written whole through a temporary file and a rename, schema `fm-review-request.v1`; the library header lists every field):

- Main: `state/review-requests/<key>` - the request; `<key>.log`, one line per phase change; `<key>.d/`, each notice's text as first sent.
- Reviewing mate: `state/review-claims/<key>/claim` - the claim, published whole (written in a fresh directory renamed into place), moved aside and never deleted when replaced or released.
- Reviewing mate: `state/review-launches/<job>.<epoch>.<pid>` - one launch receipt per admitted reviewer start.

Decisions that hold across items:

- **Main holds the request, not either mate.**
  Reason: the spec says "through main", main already supervises both mates and can read both local homes, and it is the one place a restart of either mate cannot lose the record.
- **A review is required when the guard is a required check on the base branch and, on the head, waits for the mark (pending) or fails on a mark that is not a success.**
  A guard that has not reported, or that failed with no mark on the head, is not asking for a review, and `show` lists that build as skipped with the reason.
  The review mark need not be required, and the guard never proves the review.
  Reason: on the intended repository the guard is the required check and the mark is a separate status the guard reads (review round 1, finding 1).
- **Readiness is one function, `fm_rr_ready`**, called from the watcher's check sweep in main (normal path and restart) and again at claim, at every reviewer start and right before every send.
  It reads only durable facts: the task record (a ship with `pr=`, `pr_head=` and `branch=`), the task's typed status lines (a later working update does not hide the ready report; a later stop or wait does), its backlog hold, and the forge (open, not a draft, on the task's branch, at the recorded head, the guard required and waiting or failing on the mark, no success mark, every other check green).
  It never parses prose.
- **Every claim and every reviewer start passes one admission check** (`fm_rr_admit`) under one lock in the reviewing mate's home.
  It rechecks readiness, derives the request's reviewer with the same function scan shows (`fm_rr_reviewer_for`), and refuses a second reviewer.
  A start that names the pull request but no request is admitted as the request's reviewer when an open, unclaimed request exists for the head it reviews, and is recorded as a launch either way.
  Reason: a scan-time adoption left a gap between delivery and the next scan in which two reviewers could start (finding 2).
- **Proof of review is only the review mark**, the newest from the route's login on the exact head in the forge's own order.
  A message, a builder's text, a status line, a request record or a claim never proves or clears anything, and `show` presents a verdict only while the last read mark on the head backs it.
- **Automatic delivery is off unless `config/review-route` has `deliver on`.**
  Off still records and keeps every request.
  With no route file, the admission check refuses nothing and writes nothing.
- **Each notice is tried at most once per scan pass**, and a stop notice an occurrence could not send stays listed in `stop_owed` after the head reopens.
  Reason: the pass that reopens a head used to spend the old stop's retries and then forget it (fix check F1.3).
- **Delivery reuses `bin/fm-send.sh --fire-and-forget`** with a delivery id fixed for the key and occurrence and a text fixed when first sent, so a resend lands on the record already in the inbox.
- **Shared view through each mate's existing inbox.**
  Each phase is sent to both mates with the same head, owner, times and next action; `show` prints the same view.

### 1. Find or create one durable request when a frozen commit needs the review

Approach: `scan` in the watcher's check sweep, while `config/review-route` exists.
Each pass retries owed stop notices and withdraws requests whose task is gone (no forge reads), then checks tasks with an open request, then every other task, each group resuming after the task the last pass stopped at.
Each task gets its own forge budget and runs on its own, so one slow read or damaged record stops only that task, and each such failure is reported once.
A ready task's request is created or reopened under the key's lock and written before any send; a task no longer ready withdraws its open requests; a replaced head is a new key.

Test: `tests/fm-review-request.test.sh` - `test_ready_sweep_creates_one_request`, `test_lost_wake_or_buried_request` (row 1), `test_lost_receipt_concurrent_restart` (row 2), `test_withdrawn_before_dispatch` and `test_withdrawal_notice_retried` (row 6, dispatch part), `test_missing_or_forged_evidence_readiness` (row 8, readiness part), `test_scan_budget_and_isolation`, `test_delivery_off_keeps_records`, `test_invalid_route_reported_once`, `test_watcher_sweep_runs_the_scan`.

Risk: concurrency

### 2. Claim, start, verdict and the shared view

Approach: `claim` and the spawn gate both go through the admission check.
Scan derives the phase from the review mark first, then from the claim and launch receipts (`reviewer-started` when the reviewer's start is recorded and its job had a record; `picked-up` for a claim whose launch is in progress, stopped or not yet made; `waiting-capacity` only for a valid, unexpired review-turn wait for this pull request and request).
Verdicts go to the requesting mate and keep being retried while the head is current; a later guard change and a withdrawal go to both mates.
Stalls get one reminder, then one escalation per stall.
`repair` shows a claim and its launch and, with `--release`, frees one whose reviewer is not running; nothing is released on time alone.

Test: `tests/fm-review-request.test.sh` - `test_claim_once_then_start`, `test_manual_review_adopted` (row 3), `test_restart_between_claim_launch_receipt` (row 4), `test_no_pickup_or_stale_escalates_once` (row 5), `test_withdraw_at_claim_start_result` (row 6, later parts), `test_verdict_when_requester_offline_and_guard_fails` (row 7), `test_forged_evidence_never_clears` (row 8, proof part), `test_shared_view_same_for_both`, `test_route_removed_refuses_nothing`.

Risk: concurrency

### 3. Replay the failure table, figures, off switch and rollback

Approach: `tests/fm-review-request-replay.test.sh` replays each row's real case through the real send, claim and spawn and prints elapsed seconds, recorded starts and the final phase.
`report` counts starts from launch receipts, which cleanup keeps, and fails when a reviewing home cannot be read.
The rollback case runs the version this branch last merged from main, pinned by commit, and fails when it is missing.

Test: `tests/fm-review-request-replay.test.sh` - `test_replay_row_1` to `test_replay_row_8`, `test_report_figures`, `test_disable_keeps_requests`, `test_rollback_reads_records`.

Risk: data

## Done when

- [x] 1.
      Find or create one durable request
- [x] 2.
      Claim, start, verdict and shared view
- [x] 3.
      Replay, figures, off switch, rollback

## Notes

- `bin/fm-spawn.sh` gets one sourced library, one call to `fm_rr_spawn_gate` after it reads `Review of:` (passing the task id it resolved too), and a header pointer.
  The pull request names this change.
- The ready-report reader moved from `bin/fm-pr-check.sh` into `bin/fm-dod-lib.sh` as `fm_dod_reported_pr_url`, unchanged, because sourcing `fm-pr-check.sh` runs it.
- Each task's last skipped or missing verdict is kept in `state/review-requests/.task-<mate>--<task>` for `show`, tab-separated with `-` for empty, because `read` joins adjacent tabs.
- The watcher's scan keeps its own budget below the check bound, and a cut at the bound is queued once until a pass completes.
- Every send in a scan is bounded too (`FM_REVIEW_REQUEST_SEND_BUDGET`, a budget apart from the forge reads), and the stop-notice retries before the task checks take at most half the pass and resume from `state/review-requests/.cursor-pre` (fix check F1.4).
  Tried and failed: one budget for a task's reads and sends together cut real sends on a loaded test host after a slow read, so sends got their own.
- Tried and failed: the real spawn refuses in a copy with no git history, so the tests run the spawn from a copy of the code root with its own history.
- Tried and failed: an associative array for each job's launch state; the library keeps to features every supported shell has.
- The live part of item 3 (turning the local route on, the first real handoff, and the figures over ten eligible builds, read with `report`) is firstmate's after the merge.
- Rows the tests do not cover: a forge that stays slow for every task in every pass (each task still gets its own budget and the cursor moves on, but nothing is delivered for the slow one until the forge answers), and endpoint liveness on runtimes other than the terminal stub the tests use.

### Test runs

- Fix check of round 1, at the final head of session 4: `tests/fm-review-request.test.sh` 19 of 19 and `tests/fm-review-request-replay.test.sh` 11 of 11 pass with bash 5.3, the rollback case against the pinned previous version; `bin/fm-lint.sh` on every changed script and test, in four parts, is clean.
- `tests/fm-review-request.test.sh`: 19 of 19 pass at the final head, with bash 5.3, including the real watcher sweep, the real send into a mate's inbox and the real spawn.
- `tests/fm-review-request-replay.test.sh`: 11 of 11 pass at the final head in about 4 minutes, with the rollback case run against the pinned previous version; every row shows at most one recorded reviewer start.
- `bin/fm-lint.sh` on every changed script and test, in four parts: clean.
- `bin/fm-doc-audience-check.sh` reports `PROGRESS.md` as unclassified, as it does on main, where other builds' notes file sits too.
- Failed runs on the way, each fixed: endpoint reads by window name in the test terminal stub; a stopped launch counted beside a later launch under the same job name (only a job's newest launch is read from its record now); a shared temporary cursor file between concurrent scans.

## Review round 1

Findings 1 to 10 are tangled (one rework of the readiness check, the admission of reviewers and the scan), so they were fixed and committed together; finding 11 is this file.

- [x] R1.1. critical: decide that a review is required from the configured guard, keep the mark as the only proof
- [x] R1.2. critical: one admission decision under one lock for every reviewer start and claim
- [x] R1.3. critical: recheck at claim, dispatch and spawn; retry withdrawal notices; keep each occurrence apart
- [x] R1.4. critical: per-request budget, resume from a cursor, send first, isolate and report bad records
- [x] R1.5. critical: keep the forge's status order; show a verdict only from current proof
- [x] R1.6. critical: with no route the spawn gate refuses nothing
- [x] R1.7. publish claims whole; tell no launch, live and uncertain launches apart; repair; valid capacity waits
- [x] R1.8. retryable verdict, fixed delivery text, guard changes and withdrawals told to both mates
- [x] R1.9. count recorded launches and keep them after cleanup; a missing count fails
- [x] R1.10. failure-table tests exercise the real case for every row; pin the rollback test
- [x] R1.11. take private details out of PROGRESS.md and correct its coverage claims

## Review round 1 fix check

- [x] F1.1. readiness accepts only a guard that waits for the mark or fails on it; an absent guard or one failing with no mark is skipped and shown
- [x] F1.2. a keyed reviewer start must name the request's own pull request
- [x] F1.3. a stop notice that fails on the pass that reopens the same head stays owed
- [x] F1.4. the withdrawal and send prepass keeps within the scan's budget
- [x] F1.5. a failed forge read clears the shown verdict
- [x] F1.6. with no route the spawn gate refuses nothing, even a brief naming several requests

## Ruling 41925

The second fix check failed at 7dd7e61c; the architect's ruling 41925 (with its addition 41931) gives one closed list of corrections, built in this order on this branch.
The addition is a hard limit on every change: nothing may start a reviewer for a repository or route the configuration does not name, or for a commit that is not the pull request's current head.

- [x] R0. routes: one route per repository, a refused configuration ends open requests, the saved route must equal the current one at dispatch, claim, start and result, and the spawn gate looks up claims by key, never by route
- [x] R1. requirement: a review is owed while the required guard has not passed on the head and no current mark is there; an unreadable guard or required-checks read leaves the need unknown and the request open
- [x] R4. scan: a stated budget per pass with at least half reserved for finding newly ready builds, each side with its own cursor
- [x] R5. show: state, head and result link from one mark record, never an older link

### Seams, variants and tests

Every test named here was run first at 7dd7e61c (failing) and then at the new head (passing); the logs are kept with the task's private records.

R0, routes:

- Route read in the scan.
  Refused for two routes on one repository, unreadable (raised), a directory in its place (raised), and a pipe in its place (a read that would block; the file is refused before any read): `test_route_config_refused`.
  Changed reviewer before dispatch, changed login after delivery and a claim, the repository's route line removed, and the file removed (shown by `show`, no claim taken): `test_route_change_ends_request`.
- Dispatch: the saved route must be the current one, so a changed reviewer is never sent the request and the next pass opens it on the current route: `test_route_change_ends_request` (first case).
- Claim: refused on a changed route, a removed file and a refused file: `test_route_change_ends_request`, `test_route_config_refused`.
- Start: a keyed start under a refused file is refused, and a start by pull request alone is refused by another job's claim on the head whatever route made it: `test_url_start_checks_every_claim`.
- Result: no verdict goes to the old reviewer after the route changes: `test_route_change_ends_request` (last case).
- Decision: with the route file removed altogether the start check still refuses nothing and writes nothing (round one's F1.6, which the second fix check passed), and `show` lists each open request as route changed; a claim refuses a start by pull request alone while the file exists, valid or refused.

R1, requirement (all in `test_review_owed_until_guard_passes`):

- Guard on the head: absent (never run), failed, cancelled, errored and pending each make the request; a guard pass ends it; a mark on an older head is ignored.
- Guard read raised (a check list that is not a list), required-checks read missing (refused), required-checks read blocked to its timeout, and the pull request read blocked to its timeout: the open request stays open with the gap recorded and reported once, and the next poll reads again.
- Decision: when the need is unknown, a mark read in the same pass is kept as read instead of cleared, because the ruling says nothing is cleared then; a mark that could not be read is still not shown as a verdict (R5).

R4, scan (all in `test_discovery_keeps_its_share`, with the earlier `test_scan_budget_and_isolation`):

- Budget: B seconds per pass (default 15, never past the check bound minus 5); the stop-notice retries and then the tasks with an open request share the first B/2, and discovery runs from then to the end; time a side leaves goes to the other.
- Tried and failed: giving the stop-notice retries only a quarter of the pass cut real sends on a loaded host, which used up their attempts, so they share the whole first half with the open requests.
  Bound: discovery starts at least one task every pass, so every newly ready build is checked within N passes for N builds without an open request, and within one pass when their checks fit in B/2.
- Open requests whose lookups block to their timeout, enough to fill every pass: the newly ready build still gets its request in the first pass, and the open side's cursor moves on past the blocked checks in the next.
- A check that raises: reported once over two passes, and the other task is still checked.
- A stale cursor naming a task that is gone: the pass resumes at the next task that exists in stable order, and no task is lost.
- A failed read (the earlier slow-forge and damaged-record cases) moves on and is reported once.
- Tried and failed: the first run at 7dd7e61c stopped while making its four open requests in one default pass on a loaded host, so the setup now gets up to three larger passes and the run at 7dd7e61c fails where the open requests starve discovery.

R5, show (all in `test_show_takes_one_mark_record`, with the earlier `test_forged_evidence_never_clears`):

- A newer mark with the same state: `show` links that mark's own result, never the older link.
- A newer mark with no link: `show` shows its state with the result link missing, never an older link.
- A newer mark from another login with the same context: not the mark; `show` keeps the route's own.
- The mark read blocked to its timeout, raised (a payload that is not a list), and no mark on the head: no verdict shown; a mark on another head and a hand-edited verdict show none either (earlier tests).
- The mark's state, head, id and link are kept together from the one status record, read with a separator that keeps an empty field in its place.

### Final runs for ruling 41925

- `tests/fm-review-request.test.sh`: 25 of 25 pass with bash 5.3 at 1cf44f35; the only later change is the lint fix, after which the three tests that use that line passed again.
- `tests/fm-review-request-replay.test.sh`: 11 of 11 pass at 1cf44f35, every failure-table row with at most one recorded start, and the rollback case against the pinned previous version.
- `bin/fm-lint.sh` on the two changed scripts and the two changed test files: clean.
- Main was not merged in, as the ruling's instructions say.
