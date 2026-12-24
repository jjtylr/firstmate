# One remover for every queued alert (ripplez #1269, cut)

Build notes for `fm/ripplez-1269-one-remover`, cut fresh from `origin/main` at `4a798185`.

## Every path that removes a queued row on main today

Found by reading every writer of `state/.wake-queue` (`grep` for the queue path and every replace, move, remove or truncate in `bin/`, `bin/backends/`, `.pi/` and the Node and Python helpers).

| Remover on main | Where | What it removes today |
|---|---|---|
| Main's acknowledgement | `bin/fm-wake-drain.sh --ack-through` (main actor) | Re-claims every row not granted to the branch at or below the cutoff, then removes them, presented or not. |
| Branch acknowledgement, shell report path | same script with `FM_SUPERVISION_ACTOR=branch`, run by the supervision host's engine turn (`bin/fm-supervision-host.sh`) | Every granted row at or below the cutoff, whether or not a report was saved. |
| Branch acknowledgement, Pi report path | same script, run by the Pi branch's bash tool (`.pi/extensions/fm-branch-supervision.ts`) | Same as the shell path. |
| Direct acknowledgement attempt | `bin/fm-wake-drain.sh --ack-through` run without a drain before it | For main, every unreserved row at or below the cutoff, never shown. |
| Malformed-row repair | `retire_unconsumable_rows_locked` in `bin/fm-wake-drain.sh` | Every row with fewer than five fields or no numeric sequence. |
| Task cleanup | `fm_wake_queue_prune_task` in `bin/fm-wake-lib.sh`, called by `bin/fm-teardown.sh` for the task and for a retired secondmate's child tasks | Stale rows for the task's recorded endpoint, its signal rows and its check rows, never shown and with no report. |
| Mail enqueue rollback | `mail_rollback_wake_locked` in `bin/fm-mail.sh` | The check row it just appended. |

Checked and not removers: grant `activate`, `publish`, `release` and `deactivate` in `bin/fm-wake-grant.sh` change only the grant files; the Pi extension and the supervision host never write the queue (they release grants and acknowledge through the drain); `fm_wake_restore_queue` only prepends and has no caller; the drain's `: > queue` runs only on an already empty queue; every other reader (`fm-watch.sh`, `fm-guard.sh`, `fm-procevent.sh`, `fm-push-transition-lib.sh`, the pending-reply, merge-outcome and review-turn libraries) appends or reads.

## Plan

### 1. One remover for every queued alert

Approach: one function, `fm_wake_remove_rows_locked` in `bin/fm-wake-lib.sh`, called with the queue lock held and a list of exact row ids (a sequence number, or `raw:<whole row>` for a row that has no sequence).
`fm_wake_remove_rows` wraps it with a bounded lock wait for callers that do not already hold the lock.
Every remover above calls it and nothing else rewrites the queue to drop a row.

Evidence the remover accepts, checked inside the one lock for each row:

- **Main was shown it.** Main's drain writes `state/.main-presented-evidence` after it prints `WAKE_ACK_REQUIRED`: a version line, the session stamp, then one line per presented row holding the row's task at that moment and the whole row.
  The record counts only while its session stamp matches the current session, the row in the queue is byte for byte the recorded row, and the row's task now is the recorded task.
- **Its own report is saved.** A branch report goes through `fm-wake-grant.sh report`, which writes an append-only reservation to `state/.wake-reservations` before the outcome is saved: the reservation id, the grant generation, the reported task, and each reserved row's task and whole content.
  The outcome is saved unchanged, read back, and a `saved <id> <outcome seq> <checksum of the stored row>` line follows.
  The record counts only when the reservation is complete and saved, the outcome store holds a row at that sequence with the reserved task and that checksum, the grant generation and granted rows still match, the row is byte for byte the reserved row, and its task now is the reserved task.

Decisions and reasons:

- The task of a row is resolved the way the dispatch owner resolves it (`.pi/extensions/lib/fm-branch-dispatch.ts`): a signal row by its status-log key, a stale row through the one task whose metadata records that window or terminal, a check row by its task check script or parked-gate key; anything else has no task.
  Two task records claiming one endpoint, or metadata that cannot be read, is an unreadable task check, so nothing is removed.
- A report reserves the granted rows whose task is the reported task; in a grant where no row names a task (a heartbeat or away check review) it reserves every granted row.
  So a report saved for one task never clears another task's alert.
- The reservation is written, the lock released, the outcome saved, then the saved line written under the lock again, so the queue lock is never held while waiting on the outcome store's lock.
- Rows folded into one presented line by the drain's duplicate collapse count as presented, as they do today: the drain shows the newest of identical rows.
- A row an acknowledgement names but the remover keeps leaves the claim or grant anyway, so it goes back to main's next drain rather than waiting on the branch.
- Malformed-row repair keeps working through the remover: main's drain prints each unusable row, records it as presented, then removes exactly those rows.
- Mail enqueue rollback now goes through the remover, which refuses a row nobody was shown, so the row stays queued and is delivered; the mail journal already treats that as the safe outcome.
- Task cleanup removes only rows the remover accepts; an alert for a torn-down task that main has not yet seen stays queued until main sees it.
- Every refusal names the row and the reason on stderr, and a new row that arrives meanwhile is never named, so never touched.
- New records are new files and the outcome store is unchanged, so the version before reads everything this version writes.
  A first build put a `[report=<id>]` tag in the stored wake text; it was dropped because it changed what main sees and what the store holds.

Test: `tests/fm-wake-one-remover.test.sh` - (a) `test_main_ack_never_removes_a_row_its_drain_never_presented`, (b) `test_cleanup_keeps_a_row_whose_task_changed`, one test per seam variant, and `test_report_for_one_alert_never_clears_the_other`.

## Done when

- [x] 1. One remover for every queued alert

## Log

- Tests committed first (`49ce4f58`) and run on main's code: all 22 fail (the reservation and store tests because main has no report reservation).
- Fix in `930a41b7`, `51eac469` and the lint commit after it; `tests/fm-wake-one-remover.test.sh` passes 22 of 22 at the final code, and lint is clean on every changed script.
- Tried and dropped: tagging the stored outcome's wake text with the report id (it changed what main sees and broke existing checks); replaced by the stored row's checksum in the reservation's saved line.
- Existing tests that depended on the old removal were updated (listed in the pull request).
- Rollback proved both ways in a disposable home with main's scripts.
- Three failures in untouched code (remote liveness timing, watcher owner staging, teardown build-output trim) were not compared with main: that run was stopped on instruction. They are on the pull request's follow-up list with the files not run.
- Last good commit: the tip of this branch.
