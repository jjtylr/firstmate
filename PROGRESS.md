# Progress: track a review request through to its verdict (restart from main)

Spec: the tracker issue the pull request closes, built only from its signed body (sha256 without a final newline `7edeb265fface5b2126f3952314d2b07bea028f6850e6a3a5074316249fdc5ec`, checked in session 1).
Branch: this one, cut fresh from main at `4a798185`.
Delivery: a pull request to jjtylr/firstmate that closes that issue.
Build shape: session by session.
Session 1 planned; sessions 2 to 4 each build one item, in order 1, 2, 3.
Proof and scratch output go to the task's private data folder, never into the worktree.

The earlier build, https://github.com/jjtylr/firstmate/pull/139, stays open and untouched as the record.
Nothing from its code is carried over.
This plan keeps its outside shape (the command name, the route line, the request key and the `Review request:` brief line) on purpose, so that each test below can run unchanged against a copy of that PR's head `dd57eba8` and show the failure there as well as on main.
That outside shape is an interface, not code: every line of the scripts is written fresh from this plan.

## Terms used below

- **Main**: the main firstmate home that supervises both mates.
  The request is kept there and travels through it.
- **Requesting mate**: the secondmate home whose ship task built the pull request that needs the review.
- **Reviewing mate**: the secondmate home that starts the reviewer and whose reviewer posts the review mark.
- **Review mark**: an existing commit status, named in private configuration, that the route's forge login posts on the exact head commit.
  It is the only proof of review.
- **Guard**: an existing required check on the pull request that waits for the review mark and is re-run after it lands.
  It says a review is needed; it is shown separately and never counts as proof.
- **Route**: one line of main's private `config/review-route`: `route requester=<mate> reviewer=<mate> repo=<host>/<owner>/<name> review=<mark context> guard=<check name> login=<forge login>`.
  At most one route per repository; a file that names two for one repository is refused whole.
- **Request key**: the first 16 hex characters of `sha256(repository NUL pull-request-number NUL full-head-sha NUL review-kind)`, where the review kind is the route's mark context.
  One durable request per key.
- **Occurrence**: one opening of a request.
  A request that ended and is found ready again on the same head is a new occurrence with its own delivery, claim and notices.
- **Claim**: the reviewing mate's record that one job will review one occurrence.
- **Launch receipt**: the record the reviewing mate's spawn writes, under the admission lock, for every reviewer start it admits; it carries the head read at that moment and is kept after cleanup.
- **Gap**: a read that did not return a fresh, successful answer.
  Each gap is written down once and reported once until the same read next succeeds.

## What exists today (traced in session 1)

- `bin/fm-pr-check.sh` records `pr=` and the forge's `pr_head=` in a ship's `state/<id>.meta` when the ship reports its PR ready, and its scan does this from the status log on every check sweep, so a lost wake is already reconciled for the ready record itself.
- `bin/fm-watch.sh` runs each check through `run_check_capture` with `CHECK_TIMEOUT` (default 30 seconds); whatever the check prints becomes one `check:` wake for main.
- `bin/fm-send.sh <mate-id> --fire-and-forget <delivery-id> <text>` writes a durable record into a task's inbox (a secondmate is a task in main's home); a resend with the same delivery id lands on the record already there (`bin/fm-task-inbox-lib.sh`).
  An acknowledged record moves into the inbox's `handled/`, which is a durable fact main can read without asking anyone.
- `bin/fm-spawn.sh` reads a brief's `Review of: <task id or PR URL>` line (`REVIEW_OF`, `REVIEW_OF_TASK`) for every fresh ship or scout, and records `review_started` in the fleet ledger.
  It has no review admission today: two reviewers for one head can both start.
- `bin/fm-review-turn-lib.sh` records a review turned away for machine pressure in `<root>/state/review-turns/waits/<home-key>--<task>` with `review_of=`; that record is the existing capacity-wait fact.
- `bin/fm-timeout-lib.sh` `fm_run_timed <seconds> <command...>` returns 124 on a timeout and the command's own status otherwise; every read below goes through it.
- `bin/fm-secondmate-registry-lib.sh` parses `data/secondmates.md` records (`home:` field) and `bin/fm-secondmate-parent-lib.sh` parses a mate home's parent binding, so main finds both mates' homes and the reviewing mate finds main's home without new configuration.
- `bin/fm-classify-lib.sh` gives the typed verb of a task's newest crew status line (`last_crew_status_line`, `status_line_verb`), so readiness can use typed verbs without reading the prose of any line.

## Size budget

PR 139 grew to about 4,500 lines, mostly in its two review-request scripts.
This build's budget is about 1,200 lines of production code (library and command), at most 25 lines in `bin/fm-spawn.sh`, at most 25 in `bin/fm-watch.sh`, about 60 lines of documentation, and about 1,300 lines of tests and helpers: about 2,600 in all.
The plan below stays inside it by using one read helper, one gap recorder and one readiness function for every seam, and by keeping delivery on the existing inbox.
If any build session sees production code passing 1,500 lines or the branch passing 3,200, it stops with `needs-decision [on=architect]` before building further.

## The rule at every seam

One helper, `rr_read <limit> <out-var> <command...>`, runs every read in the request path under `fm_run_timed`.
It returns one of five answers: `ok`, `failed` (the command raised or exited nonzero, or the file is not a readable regular file), `missing` (the thing does not exist), `blocked` (the time limit cut it), or, after the caller compares it with the head it is tied to, `stale`.
A local file read is a timed `cat` of a path checked to be a regular file and not a link; only exit 0 of the whole read counts, so a failed or cut read never counts as end of file.
A start, a delivery or a clearance happens only on `ok` answers read in this pass and tied to the head read in this pass.
Every other answer starts nothing, sends nothing and clears nothing, and goes to one gap recorder, `rr_gap <subject> <seam> <answer>`, which writes `state/review-requests/gaps/<hash>` before anything returns and prints one line for the watcher's `check: review-request:` wake only when that gap file is new.
A later `ok` for the same subject and seam removes the gap file, so a new failure is reported again.

Every read in the request path, with its time limit and what each answer does.
Limits are seconds and each has an environment override for tests (`FM_REVIEW_REQUEST_<NAME>_LIMIT`).

| # | Read | Limit | Blocked, failed or missing | Stale |
| --- | --- | --- | --- | --- |
| 1 | Route file `config/review-route` (main), by the scan and by every claim and reviewer start | 2 | Every claim and reviewer start that names a request is refused; a manual start still works (row 10). The scan's final pass ends each open request as `route-changed` for good, writes it, and tells both mates. Missing counts here too. | The request's saved route line differs from the current one for its repository: end it as `route-changed`, tell both mates, and reopen it as a new occurrence on the current route when it is still ready. |
| 2 | Mate registry `data/secondmates.md` (main) and the reviewing mate's parent binding | 2 | That route's mates are unknown: no delivery, claim or start on it; open requests stay open; gap once. | A mate's home no longer matches the request's saved home: treated as a route change (read 1, stale). |
| 3 | Task listing of the requesting mate's `state/*.meta` | own limit, at most 3 and never past the end of the first half of the pass | Discovery does nothing this pass and keeps its reserved half for the next; gap once. | - |
| 4 | Discovery cursor `state/review-requests/.cursor` (main) | 2 | Read: start at the first task. Write: the failure is a gap reported once, and the next pass resumes from the last cursor written. | Names a task that is gone: resume at the next task that exists, in stable order. |
| 5 | A task's `state/<id>.meta` (`kind`, `pr`, `pr_head`, `branch`) and newest typed status verb, in the requesting mate's home | 2 | No request is made or sent for that task this pass; an open request stays open; gap once. Missing meta (the task was cleaned up) ends the request as `withdrawn: task gone`. | `pr_head` differs from the request's head: the request ends as `superseded` and the new head is a new key. |
| 6 | The task's backlog hold in the requesting mate's home | 5 | No delivery, claim or start; open request stays open; gap once. | - |
| 7 | Forge pull request (`state`, `draft`, `head.sha`, `head.ref`, `base.ref`) | 8 | No delivery, claim, start or verdict; open request stays open; gap once. | Head differs from the request's head: no start; the scan ends the request as `superseded`. |
| 8 | Forge required checks on the base branch (is the guard required) | 8 | The need is unknown: the request stays open, nothing is cleared or skipped, and the gap is written before any early return, including when a current success mark is present. | Same as unknown. |
| 9 | Forge statuses and check runs on the head (guard state, review mark from the route's login, other checks) | 8 | Same as read 8: need unknown, gap written first; no verdict is shown or sent from this pass. | A mark or guard result for another commit is never read as this head's. |
| 10 | Request record `state/review-requests/<key>` (main), read whole once | 2 | No send, claim or start for that key; gap once; a damaged record is never rewritten from a guess. | - |
| 11 | Claim `state/review-claims/<key>/claim` (reviewing mate) | 2 | No new claim or start for that key, and the scan shows the phase as unknown; gap once. | A claim for another occurrence is not this occurrence's claim. |
| 12 | Launch receipts `state/review-launches/*` and the reviewer's task meta and endpoint liveness (reviewing mate) | 2 for files, 5 for liveness | The reviewer's state is unknown: the claim holds, no other reviewer starts, and the reviewing mate is told once; never released on a timeout alone. | A receipt for another head is not a start of this request. |
| 13 | Delivery acknowledgement: the delivery's record under main's `state/<mate>.inbox/handled/` | 2 | Treated as not yet picked up; the stall clock (item 2) decides any reminder. | A record from another occurrence is not this occurrence's pickup. |
| 14 | Capacity wait `state/review-turns/waits/*` in the local root home | 2 | Not shown as a capacity wait; gap once. | A wait for another pull request or head is not this request's. |
| 15 | Pull request head re-read by the reviewer start, under the admission lock just before launch | 8 | The start is refused. | Moved: the start is refused. |
| 16 | `show`: the request record once and the live head once | 2 and 8 | No verdict is shown; the missing proof is named. | The mark is not on the live head: no verdict. |

Sends are not reads but are bounded the same way: each `fm-send.sh` call has 8 seconds, and a send that fails or is cut is retried with the same delivery id and text on later passes, at most three times, then reported once.

## Plan

Shape, shared by all three items.
One library, `bin/fm-review-request-lib.sh`, owns the route file, the records, the key, `rr_read`, `rr_gap`, the readiness function and the admission check.
One command, `bin/fm-review-request.sh`, owns `scan`, `claim`, `show`, `report` and `repair`.
Their headers own the mechanics; `docs/configuration.md` "Review requests (config/review-route)" owns the switch and the route format in operator terms, and `docs/scripts.md` lists the command.
No new service, daemon, permission, mark, review round, Bridge UI or mailbox limit (spec "Left out").

Records, all `key=value` lines with a `schema=fm-review-request.v1` line, written whole through a temporary file and a rename:

- Main: `state/review-requests/<key>` - the request: key, occurrence, route line as saved, both mates and their homes, repository, pull request, head, task, phase, owner of the next action, next action, timestamps for each phase, delivery attempts, the mark and guard as last read, the result link, and the end reason.
- Main: `state/review-requests/<key>.log` - one line per phase change, appended.
- Main: `state/review-requests/gaps/<hash>` and `.cursor`.
- Reviewing mate: `state/review-claims/<key>/claim` - key, occurrence, job id, head, claimed at.
  A replaced or released claim is moved aside, never deleted.
- Reviewing mate: `state/review-launches/<job>.<epoch>.<pid>` - key, occurrence, job, head read under the lock, spawning pid and its start time, then the endpoint once launched.

Decisions that hold across items:

- **Main holds the request.**
  Reason: the spec says "through main"; main already reads both local mate homes and a restart of either mate cannot lose it.
- **One readiness function, `rr_ready`, is the only judge**, run by the scan on every check sweep (normal path, a lost wake and a restart all reach it) and again inside `claim`, the reviewer start and before every send.
  Ready means: a ship task in the requesting mate's home with `pr=` and `pr_head=` recorded; its newest typed status verb is not `needs-decision`, `blocked`, `failed` or `paused` (a `working` or `done` line keeps it ready, and no line's prose is read); not held on its backlog; the pull request is open, not a draft, on the task's branch, with the forge head equal to `pr_head`; the guard is a required check on the base branch and has not passed on that head; every other check on the head is green; and no success mark from the route's login is on that head.
  Reason: these are all durable facts, so readiness never depends on a message arriving (row 1).
- **Every claim and every reviewer start passes one admission check, `rr_admit`, under one lock** (`state/review-claims/.admit.lock` in the reviewing mate's home).
  It rereads the route file, the request record and the claim, runs `rr_ready`, and for a start rereads the head (read 15) and writes the launch receipt before releasing the lock.
  Reason: one decision point means no second reviewer can slip between two checks.
- **Proof of review is only the review mark** from the route's login on the exact head, newest first in the forge's own order.
  A message, a builder's text, a status line, a request record or a claim never proves or clears anything.
- **Automatic delivery is off unless `config/review-route` has the line `deliver on`.**
  Off still finds, records and ends requests and sends nothing, so turning it off keeps every request.
- **Delivery uses the existing inbox**: `bin/fm-send.sh <mate> --fire-and-forget rr-<key>-<occurrence>-<phase> <text>` with the text fixed when first written into the record, so a resend lands on the same inbox record.
  Reason: the spec allows no new mailbox, and the inbox already deduplicates by delivery id.
- **The watcher runs the scan whenever the route file exists or any open request exists**, so removing the file still gets the final pass that ends open requests.
  Reason: PR 139's watcher skipped the scan with the file gone, so requests were never ended and told (fix check, R0).
- **A claim is never released on time alone.**
  An unknown reviewer state escalates once to the reviewing mate; `repair <key> --release` frees a claim only when the reviewer is proven not running.
  Reason: spec row 4.

### 1. Find or create one durable request when a frozen commit needs the review

Approach:
- `scan` in main, from the watcher's check sweep (one call in `bin/fm-watch.sh`, beside the `fm-pr-check.sh scan` call, run through `run_check_capture`).
- Pass budget B = `FM_REVIEW_REQUEST_SCAN_BUDGET` (default 15, never more than `CHECK_TIMEOUT` minus 5).
  The first half is shared by the route read, the final pass for a broken route, the open requests and the task listing (read 3, with its own limit inside that half); the second half is reserved for discovery of tasks with no open request, resuming from the cursor (read 4).
  Time one side leaves goes to the other.
- For each ready task: create or reopen the request under the key's lock, write the record, then (with `deliver on`) send it to the reviewing mate.
  The record is always written before the send.
- A task no longer ready ends its open request as `withdrawn` with the typed reason (closed, draft, held, a stop verb, task gone), or `superseded` for a new head, and stops redelivery; both mates are told once.
- A route-file read that is not `ok` runs the final pass: each open request ends as `route-changed`, written and sent to both mates; nothing else runs.

Test: `tests/fm-review-request.test.sh`, one named case per row this item owns:
- Failure case "Lost wake or request buried in a working update": `test_row1_lost_wake_buried_update` - no wake exists and a `working:` line follows the ready report; one pass creates and sends one request.
- Failure case "Lost receipt, concurrent sends or restart after enqueue": `test_row2_lost_receipt_concurrent_restart` - a send that fails after enqueue, two concurrent scans, and a kill between write and send each end with one inbox record and at most three attempts.
- Failure case "Owner withdraws, replaces the commit, closes, holds or returns to draft", dispatch part: `test_row6_withdraw_before_dispatch` - each of the five changes before delivery ends the request with its reason, sends nothing more, and a replaced head opens a new key.
- Failure case "Missing, stale, conflicting or forged evidence", readiness part: `test_row8_evidence_readiness` - a missing `pr_head`, a head the forge does not report, a mark from another login and a builder's "reviewed" text make no request and no clearance, and `show` names the missing proof.
- Seam "Route file", scan part: `test_seam_route_final_pass` - missing, unreadable, directory, FIFO that blocks, a read that raises, and two routes for one repository each end every open request as `route-changed` once, written and told to both mates; a changed route line ends and reopens on the new route.
- Seam "Guard and required checks": `test_seam_guard_unknown_recorded_first` - required checks unreadable, guard rollup blocking, and guard unreadable while a current success mark is present each keep the request open and write the gap once before the scan returns.
- Seam "Task list and cursor": `test_seam_listing_and_cursor` - a listing that blocks past its limit still leaves discovery its half next pass; open requests that each block cannot starve a newly ready task; a failed cursor write is reported once and the next pass resumes from the last cursor written.
- Hard limit "any change that can lose a request": `test_limit_no_request_lost` - delivery off, a failed send, a restart and a route change each leave the request record on disk.

Risk: concurrency

### 2. Claim, start, verdict and the shared view

Approach:
- `claim <key> <job>` in the reviewing mate's home takes the admission lock, runs `rr_admit`, and writes the claim once; a second claim for the same occurrence is refused.
- `bin/fm-spawn.sh` gets two calls: `rr_spawn_admit` just before the worker's endpoint is created, and `rr_spawn_launched` once the endpoint (`META_WINDOW`) is known, which adds it to the receipt.
  A fresh ship or scout whose brief has `Review request: <key>` must hold that key's claim, and `rr_admit` rereads the head under the lock and writes the receipt before launch; any answer that is not `ok` refuses the start.
  A brief with only `Review of: <PR>` is a manual start: when an open request exists for that pull request's live head and is unclaimed, it is adopted (claimed for this job) under the same lock; when more than one request or no readable head matches, the start is refused and the reviewing mate is told what to resolve with `claim`; when nothing matches, it is an ordinary manual start and still works.
  A manual start is refused only while a claim in the home for that pull request's live head has a reviewer that is running or whose state is unknown; a claim whose reviewer has ended does not block it.
  A relaunch is never gated: it is the same reviewer.
- The scan works out each open request's phase from recorded facts alone, in this order: `marked` (success mark on the head), `changes-needed` (failure or error mark on the head), `reviewer-started` (receipt with an endpoint that is alive), `waiting-capacity` (a capacity wait for this pull request and head), `picked-up` (a claim, or the delivery acknowledged), `requested` (delivered).
- Each phase change is sent once to both mates with the same text: head, owner of the next action, the phase's timestamps, and the next action.
  `show` prints the same view.
- A verdict goes to the requesting mate pointing at the mark's result link, and is retried with its fixed delivery id while the head is current; the guard's state after the mark is shown and sent separately, and the requesting mate still merges.
- Stalls: no pickup 30 minutes after delivery, or no progress 2 hours after pickup or start, gets one reminder through the inbox's own re-ring and then one escalation to the mate that owes the next action; a capacity wait is reported once as a capacity wait instead; other requests continue.
- Before claim, start and verdict, `rr_ready` runs again; a stale or ended request starts and clears nothing, and a verdict for an older head never clears a newly ready head.
- `repair <key> [--release]` shows a claim and its launch; `--release` frees it only when the reviewer is proven not running.

Test: `tests/fm-review-request.test.sh`, one named case per row this item owns:
- Failure case "A manual review already reached the reviewing mate through another inbox": `test_row3_manual_review_adopted` - a matching manual start is adopted as the request's one reviewer; two candidate heads refuse the start and tell the reviewing mate before any start.
- Failure case "Restart between claim, launch and receipt": `test_row4_restart_claim_launch_receipt` - a kill after the claim, after the receipt and after the launch each end with the actual reviewer reconciled and no second start, including an endpoint that opened before its task meta was written; nothing is released on a timeout.
- Failure case "No pickup or stale progress": `test_row5_stall_escalates_once` - one reminder and one escalation per stall to the responsible mate, a capacity wait reported separately, and an unrelated request still delivered in the same pass.
- Failure case "Owner withdraws, replaces the commit, closes, holds or returns to draft", later parts: `test_row6_recheck_claim_start_result` - each change between delivery and claim, claim and start, and start and verdict refuses the next step and stops redelivery; an old verdict does not clear the new head.
- Failure case "Requesting mate offline at verdict or guard rerun fails": `test_row7_verdict_offline_guard_fails` - the verdict is recovered and delivered when the inbox is back, without another review, and a failing guard rerun stays visible.
- Failure case "Missing, stale, conflicting or forged evidence", proof part: `test_row8_forged_evidence_never_clears` - a mark from another login, on another commit, a hand-edited request record and a message saying "approved" clear nothing.
- Seam "Route file", start part: `test_seam_route_refuses_keyed_start` - with the file missing, unreadable, a directory, a FIFO that blocks, a read that raises, or naming two routes for one repository, a claim and a start that name a request are refused, while an ordinary manual start still works.
- Seam "Pull request head": `test_seam_head_reread_at_launch` - the head moved, missing, raising and blocking at the re-read under the lock each refuse the start, and an admitted start's receipt carries the head read there.
- Seam "Show": `test_seam_show_live_head` - after the head moves with no new scan, `show` gives no verdict; a mark on the live head is shown; a record being rewritten during `show` is read once, whole.
- Seam "the PR 139 test at lines 769-781": `test_route_removed_keyed_start_refused` (in `tests/fm-review-request-replay.test.sh`, through the real spawn) - a request claimed in a disposable home, the route file removed, and a start naming that request is refused (that PR's test required it to succeed).
- Hard limits: `test_limit_one_reviewer_per_change` (two starts, keyed and manual, for one head admit one), `test_limit_only_mark_clears`, `test_limit_unrouted_repo_refused` (a request-naming start for a repository or route the file does not name is refused), `test_limit_not_current_head_refused` (these two, like the seam above, start through the real spawn in the replay file).
- Shared view: `test_shared_view_same_for_both` - both mates' inbox records for each phase carry the same head, owner, timestamps and next action as `show`.

Risk: concurrency

### 3. Replay the failure table, figures, off switch and rollback

Approach:
- `tests/fm-review-request-replay.test.sh` replays each failure-case row through the real `bin/fm-send.sh` delivery into a mate's inbox, the real `claim` and the real `bin/fm-spawn.sh` start (with the test terminal stub and a fake `gh` from `fm_fakebin`), and prints for each row the elapsed seconds, the recorded reviewer starts and the final phase.
- `report` (main) prints, over the newest ten eligible requests, the time from ready to reviewer start, the requests never claimed, and the reviewer starts recorded per head (read from launch receipts, which cleanup keeps); it only reads, fails when a mate's records cannot be read, and is on no merge path.
- The off switch: the test turns `deliver on` off and back on and shows every request kept and each still-ready, undelivered request sent once after.
- Rollback: the test extracts the pinned previous version (the commit this branch last merged from main) with `git archive` into a temporary folder (no git worktree), runs that version's watcher wake drain, inbox reader and `bin/fm-crew-state.sh` against a home holding every record this build writes, and checks each still reads and nothing is lost.
- The live part (the first real handoff after installation, and the figures over ten eligible builds) is firstmate's after the merge; the PR says so.

Test: `tests/fm-review-request-replay.test.sh`: `test_replay_row_1` to `test_replay_row_8`, `test_report_figures`, `test_disable_keeps_requests`, `test_rollback_reads_records`.

Risk: data

### Limits confirmed by the spec's architect (ruling 42615)

- Kept from PR 139 is only the outside shape: the command name, the route-line format, the request key and the `Review request:` brief line.
  No code, file, hunk or test of PR 139 is used; every test is written fresh from the body's failure cases and its "Restart from main" table.
- The body wins where the shape and the body differ: the key is repository, pull request, full commit and review kind only; the route is saved in the request as a field, never in the key, and the spawn gate looks a claim up by that key, never by route.
  Where PR 139's key or route format holds anything else, or accepts two routes for one repository, this build follows the body and the test shows the difference.
- For each row the PR records where it fails (main or `dd57eba8`) and which assertion fails there.
  On main a failure that is only a missing command or a setup error proves nothing about the row, so each test's setup must run on main (it builds the home with plain files) and its row assertion is what fails; where the behaviour exists at `dd57eba8`, the row must fail there for its own reason.
  The case at that PR's test lines 769-781 is a row with the opposite result.

### How each test shows it fails before this build

Each test file takes `FM_REVIEW_REQUEST_CODE_ROOT` (default: this checkout) as the code under test.
Before the pull request, each test file runs three times on the test host: at the final head (must pass), on a `git archive` copy of main `4a798185` (fails: no scan, no admission), and on a `git archive` copy of `dd57eba8` (the seam rows and hard limits must fail there; any row that passes at both is reported and its test fixed).
The PR body carries the three results per test.

### Records readable by the version before

Every record this build adds is new (`state/review-requests/`, `state/review-claims/`, `state/review-launches/`), so the version before ignores it; the only shared surfaces it writes are ordinary inbox records and `check: review-request:` wakes, which `test_rollback_reads_records` reads with the previous version.
No existing record's format changes.

## Done when

- [x] 1. Find or create one durable request
- [x] 2. Claim, start, verdict and shared view
- [x] 3. Replay, figures, off switch and rollback

## Quick-check gaps

- [x] G1. `test_item1_frozen_commit_requested`: the requesting mate's build goes from no pull request, to an open pull request with no frozen head, to a frozen head whose own checks still run, and each stage makes no request and cannot be claimed; once its checks finish and it reports the frozen commit ready, one request for the phone-review kind goes through main into the reviewing mate's inbox, naming both mates, the task, the head and its proof.
- [x] G2. `test_item1_one_record_per_tuple`: counts the durable request records for each repository, pull request, full commit and review kind after concurrent and repeated passes (one each), and shows that the same pull request number and commit in another repository, and a changed review kind, each give a distinct key with one record of its own.
- [x] G3. `test_item1_one_readiness_on_every_path`: the real `bin/fm-watch.sh` check sweep sends a request no wake or notice named; after a pass killed between writing and sending, the first real poll sends it; and a hold is refused with the same readiness reason by a claim, a reviewer start and the watcher's poll.
- [x] G4. `test_item1_refused_outside_route_or_need`: a ready-looking task of another registered mate, a requesting-mate task in a repository with no route, and one whose base branch does not require the guard each make no request, and a message naming each as needing review makes it neither claimable nor startable.

## Notes

- Session 1 (plan only): spec body hash checked; plan written; nothing built.
- Overlap with builds running beside this one: `bin/fm-spawn.sh` gets two calls and one sourced library (named in the PR); no change to `bin/fm-pr-merge.sh`, the session runner, the fix check, the alert drain, the outcome store, `bin/fm-bridge-hold-note.sh` or `bin/fm-capacity.sh`; the admission lock is this build's own, not the lane-admission lock.
- Tests and lint run only on the test host through `bin/fm-offload.sh`, one at a time, when its one-minute load is under 24, with each job printing `BASH_VERSION` first.
- Session 2 (plan only): the runner did not find the three `Test:` lines because each began `Test (`; rewrote them as `Test:` lines with the same cases, and checked that the runner's own plan reader now finds a test and a risk for items 1, 2 and 3. Nothing built.
- Session 3 (item 1 built, passes): `bin/fm-review-request-lib.sh` (route file, key, records, `rr_read`, `rr_gap`), `bin/fm-review-request.sh` (`scan`, a first `show`), one call in `bin/fm-watch.sh`'s check sweep, the docs section "Review requests (config/review-route)" and the `docs/scripts.md` rows; `tests/fm-review-request.test.sh` with `tests/review-request-fixtures.sh`.
  All eight item 1 cases pass on the test host under bash 5.3.
  Decisions:
  - The forge reads reuse firstmate's own merge-path readers: `gh pr view --json ...statusCheckRollup` for the pull request and its checks, `github_read_required_contexts` (branch protection and rulesets) for whether the guard is required, and `github_checks_not_green` for "every other check is green" (`bin/fm-pr-lib.sh` stays their one owner); only the commit statuses read is new, because the rollup does not carry the poster's login that proves the mark.
  - Every reader runs as a subcommand of the command under `fm_run_timed`, because the timeout mechanism cannot run a shell function.
  - Each new gap is queued as a `check: review-request:` wake by the scan itself before the gap is written, as `fm-pr-check.sh scan` does, so a gap is never lost when another wake ends the watcher's cycle first.
  - End notices go only to mates of a request that was delivered; a request found while delivery was off ends quietly but stays on record.
  - The open requests stop early enough to leave the listing its own limit inside the first half, so blocked open requests cannot take the time discovery needs.
  Tried and failed: the first run of the withdrawal case showed a stop line ignored, because the status-verb reader was only loaded through another library on some paths; the command now loads `bin/fm-classify-lib.sh` itself.
  Not yet run against `main` or `dd57eba8`: that three-way run is done once before the pull request, as the plan says.
  Size so far: 931 lines of production code, 510 of tests and fixtures, 9 in `bin/fm-watch.sh`.
- Session 4 (item 2 built, passes): `claim`, `admit`, `launched` and `repair` in `bin/fm-review-request.sh` for the reviewing mate's home; phases, the shared view, verdicts, guard state and stall escalation in the scan; two calls in `bin/fm-spawn.sh` (admission before the backlog preflight, so before any endpoint, worktree or record, and the endpoint into the receipt once the task record is committed); docs and header updated.
  All fifteen item 2 cases and the eight item 1 cases pass together on the test host under bash 5.3 (537 seconds); shellcheck passes on the changed scripts and on `bin/fm-spawn.sh`.
  Decisions:
  - The reviewer's state comes from its launch receipt and its job's task record, not from a terminal probe: tmux absence cannot be proven from a record (`fm_control_endpoint_absence_verdict`), so a task record that exists means running, a receipt that recorded its endpoint and lost its record means cleaned up, and a receipt with no endpoint whose spawn has exited means unknown.
    Reason: an unknown reviewer must never be taken as gone on a timeout; it holds the claim, is reported once, and only the same job may start again (the spawn's own duplicate guard covers a second endpoint of the same job).
  - `launched` runs after the task record and backlog move are committed, not when the endpoint opens.
    Reason: a kill between the endpoint opening and the record being written then reads as unknown, never as cleaned up.
  - Admission runs before the backlog preflight in `bin/fm-spawn.sh`, which is after the lane and project capacity checks, so a capacity deferral writes no receipt.
    A spawn refused after admission for another reason leaves an unknown receipt; the same job may start again, and `repair --release --endpoint-gone` frees it for another job.
  - The keyed start needs a claim made first with `claim`; a start with only `Review of:` adopts the one open request on the live head by claiming it in the same lock.
  - Every message carries a `[rr <delivery id>]` token, so a pickup is read from the inbox's `handled/` and a resend is byte-identical; phase notices are tagged per phase (and per guard state after a verdict) and sent once each.
  - A marked head whose guard has passed ends the request as reviewed; a failed guard rerun keeps it open with the requesting mate owing a rerun and no other review.
  - `show` gives no verdict when the live head is not the request's head.
  - The reviewing mate's commands never write main's gap records (`RR_GAP_QUIET`); they print refusals, which reach the reviewing mate through its own spawn.
  Tried and failed: the first runs showed the reviewing side's reads given no time (its read deadline was unset outside the scan), a new request's requesting mate missing its "requested" view (a new request skipped the phase step), and a test helper not stripping fm-send's own marker; all fixed.
  `tests/fm-review-turns.test.sh`, whose reviewers start through the real `bin/fm-spawn.sh` with `Review of:`, passes all 21 cases with the new hook (420 seconds).
  It needs git history for the spawn's self-repository check, which the test host's copy does not carry, so that job first commits its copy into a throwaway local repository.
  Size: production code is 1,478 lines (`bin/fm-review-request.sh` 1,210, the library 268), 17 lines in `bin/fm-spawn.sh`, 11 in `bin/fm-watch.sh`; tests and fixtures 1,007.
  This is close to the plan's 1,500-line stop: item 3 adds `report`, so its session must keep `report` small or trim first, and stop with `needs-decision [on=architect]` if production code would pass 1,500.
- Session 5 (quick-check gaps G1 to G4, then item 3 built, passes):
  the four gap cases are in `tests/fm-review-request.test.sh` (fixtures gained a second repository, a build-check state, required-check control and one real watcher poll); `tests/fm-review-request-replay.test.sh` replays each failure-case row through the real `bin/fm-send.sh`, the real `claim` and the real `bin/fm-spawn.sh` in the reviewing mate's home (fake terminal, fake forge) and prints each row's elapsed seconds, reviewer starts and final phase; `report` was added to `bin/fm-review-request.sh`; docs name it.
  All eleven item 3 cases pass on the test host under bash 5.3, as do the four gap cases, and the whole item 1 and 2 file passes again after the receipt fix below.
  Decisions:
  - `report` reads the newest ten delivered requests by found time and counts a reviewer start as a launch receipt that recorded its endpoint, one per job, so a duplicate start is a second job launched on one request; the time is from found to the first such start.
    Reason: receipts are kept after cleanup and carry the admission time, so the figure needs no new record.
  - The rollback case runs the version before (an extracted copy, `FM_REVIEW_REQUEST_PREV_ROOT`, fetched by the test job from the merge base) against a home holding every record this build writes: its wake drain shows the review-request wake, its inbox reader reads every request and notice, its crew-state reader reads both mates and the reviewer, and no record changes.
  - Concurrent reviewer starts in one home can be turned away by the spawn's own task-set lock; the replay retries the claimant once and still sees one start and none for the other job.
  Tried and failed: the first replay of row 4 read an admitted start with no endpoint as ended. The receipt reader split its line on tabs, and `read` merges empty tab-separated fields, so an empty start time shifted every later field; the reader now separates fields with a unit separator, and a dead spawn with no recorded start time reads as unknown rather than starting.
  Size: production code is 1,500 lines (the command 1,238, the library 262), so `report` fit by sharing one digest helper in the library and tightening the command's header; 17 lines in `bin/fm-spawn.sh`, 11 in `bin/fm-watch.sh`.
- Definition of done, same session: every case was run alone against copies of main `4a798185` and of `dd57eba8` (results in the pull request).
  Every case fails on main, but three failed there only at their setup (the claim command does not exist on main), and they passed at `dd57eba8`: the route-removed seam and the unrouted and not-current hard limits.
  The ruling says a setup failure on main proves nothing, so those three moved to the replay file and now start the reviewer through the real `bin/fm-spawn.sh`: on main the reviewer starts, which is the row's own failure.
  `test_item1_refused_outside_route_or_need` passed on main because nothing exists there; it now has a routed control task that must get a request, so it fails on main for its own reason.
  Size: the branch is 3,249 lines without these notes (production 1,500, docs 34, tests and fixtures 1,687), 49 lines past the plan's 3,200 mark. All of the excess is in tests, and it was reached after the last item was built; no building followed it.
  Final checks at the head on the test host: all 24 and all 14 cases pass. Lint then found notes in three test files (subshell assignments, single-quoted code, `ls | grep`). They were fixed and the cases they touch were run again and pass.
  Lint covers the 9 files the lint-list script selected (base `4a798185`, 9 of 731), one file at a time, and all pass; the workflow lint passes with actionlint 1.7.12.
  `tests/fm-progress-sweep.test.sh` is affected by the branch but not checked: ShellCheck on it has a known memory fault on the test host, so that check was stopped, twice, by its own process id. Findings in `bin/fm-pr-merge.sh` and `tests/fm-control-relaunch.test.sh` are in files identical to main and are listed in the pull request, not fixed.
- Last good commit before review round 1: `d31b7422`.

## Review round 1

Each finding is fixed under the architect's ruling on the first failed fix check, which states one rule for every seam and wins where the check report differs.
Findings 1 to 10 touch the same few functions (admission, the receipts, the notices and the scan loop), so they were fixed together and are ticked together; the notes below say what each one changed.

Decisions:
- The last head read is admit's last step, and admit is now the spawn's last step before `W="fm-$ID"`, where every backend creates its endpoint. Reason: the ruling puts nothing between that read and the endpoint. The head goes into the receipt (`head_read=`, `head_read_at=`) and into the launch brief as a `Review head:` line; a refused read marks the receipt `refused=`, and one that cannot be marked stays unknown, so it holds.
- Receipts are read per key from every opening, plus manual receipts with no key matched by pull request. Running, starting or unknown, for any job, refuses a start. `repair --release --endpoint-gone` settles unknown receipts (`settled=`) under the lock. Reason: the ruling's Restart rule.
- A keyed start needs both brief lines, `Review request:` and `Review of:`; the request text asks for both. Reason: finding 3's brief identity check needs the brief's pull request.
- Notices are files, `<key>.notices/<n>-<epoch>.<id>.owed`, renamed `.told` on a receipt. Reason: a record rewrite on reroute could not delete them, and a crash between send and rename resends the same id. Each owed notice is tried once a pass; past three attempts it is reported once and kept.
- Owed notices flush while delivery is on, or when the route file cannot be used (the final pass); with delivery off they are kept.
- The guard state is the newest run in the rollup returned with the head; several runs that cannot be ordered are unknown. Reason: the rollup is read in one answer with `headRefOid`, so it is that head's; reruns are the old-run risk.
- The scan budget default is 25 seconds (the cap under the 30-second check timeout) and each request has 8. Reason: with sends inside each request's limit, the old 15-second pass left about 4 seconds for every open request, and notices never went (9 touched cases failed on the first run for this).
- A manual start is gated only in the route's reviewing home. A home with no route file takes no lock and writes nothing.
- Tried and failed: the first run of the touched cases stopped at row 2, whose count of delivery reports also caught the requesting mate's failed notice; the count now names the reviewing mate. The second run failed 9 of 46: the head probes, because the last read used the forge read's name and the fixture never saw it, and 7 cases from the time budget above.
- Not run, by the order of 24 December and the steering after it: runs against main, `dd57eba8` and `d31b7422`, whole test files, the rollback case and lint. One ShellCheck of the two scripts ran on the main Mac by mistake.

- [x] R1.1. The head at launch
- [x] R1.2. A second reviewer
- [x] R1.3. One repository identity
- [x] R1.4. Owed notices
- [x] R1.5. Guard, checks and show
- [x] R1.6. Failed writes
- [x] R1.7. Failed reads taken as absence
- [x] R1.8. Scan time and pickup
- [x] R1.9. No route
- [x] R1.10. The figures
- [x] R1.11. Public text
- [x] R1.12. Proof for every finding (each probe and touched row run once at the new head; the runs on the earlier code were stopped by the order of 24 December, see the notes)
- [x] R1.13. Shared view through each mate's own inbox, all six phases
- [x] R1.14. Unclaimed keyed start through the real spawn
- [x] R1.15. Verdict and changes needed reach the requesting mate with the link
- [x] R1.16. Another status context from the route's login
- [x] R1.17. A passed guard rerun shown separately
- [x] R1.18. The requesting mate still merges

- Tests: the 46 touched cases ran once each on the test host under bash 5.3. 37 passed at `d8ca6419`; the 9 that failed there pass at the commit that gave each request room for its sends, which changed only the time limits and the last read's name.
- Last good commit: this one.
