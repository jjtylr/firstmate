# Progress: Claude limits gate (jjtylr/ripplez#578)

Branch `spec/578-limits-hold`. The pull request in `jjtylr/firstmate` says `Closes jjtylr/ripplez#578`.
Every later session builds the one item its note names and nothing else.
Build order is the item order: 2 reads what 1 measures, 3 to 5 read what 2 writes, 6 reads the same file, 7 documents all of it.
Before editing shared tracked material, load `firstmate-coding-guidelines` (one sentence per line in Markdown, plain dashes, `shellcheck`-clean `bin/*.sh`, tests drive executables and never assert source bytes).
Run only the named test files with `bin/fm-test-run.sh <file>`; never the whole suite.

## Plan

### Shared design (every item relies on it)

Names, so no session invents its own:

- `bin/fm-claude-limits-lib.sh` is the read side and the pure decision.
  It holds `fm_claude_limits_gate` (prints `go`, `low <reset UTC time>` or `unknown <why>`; reads only `state/claude-limits.json` and the clock; never writes, never calls `quota-axi`) and `fm_claude_limits_decide` (pure: rows in, `low|ok|unknown` plus fields out).
  Both live here so a test can source them without running a tick.
- `bin/fm-claude-limits.sh` has subcommands `tick` and `status` and owns the header that documents them.
- Constants, each overridable by the named variable: `FM_CLAUDE_LIMITS_LINE` (15), `FM_CLAUDE_LIMITS_RECHECK_SECONDS` (900), the post-reset rhythm (300 for the hour after a known reset), `FM_CLAUDE_LIMITS_STALE_SECONDS` (7200), the 30-minute reading freshness, and `FM_CLAUDE_LIMITS_NOW` (a moved clock for tests).
- The gate file `state/claude-limits.json` is `{state, accounts: [{account, remaining, resetsAt, read_at, error}], low_since, next_check_at, checked_at, episode, notice}`, written whole and atomically (unique temp file in `state/`, then `mv`) only by the tick, under a home-local lock (`state/.claude-limits.lock`, the `fm_lock_acquire` family the holds refresh uses).
- Home paths always come from `FM_HOME`, `FM_STATE_OVERRIDE`, `FM_CONFIG_OVERRIDE`, `FM_DATA_OVERRIDE`, exactly as `bin/fm-holds-refresh.sh` and `bin/fm-claude-account-quota.sh` resolve them, so two homes never share a file.
- Times shown to Josh are Central, via `TZ=America/Chicago` and a helper that works with both GNU and BSD `date` (`-d @epoch` then `-r epoch`).
  One helper function, in the lib, formats `Sun 13 Dec, 5:00 PM`.
- Tests: plain bash sourcing `tests/lib.sh`, a stand-in `quota-axi` on `PATH`, temporary homes, and a stand-in `claude` where a sign-in check runs.
  Read `tests/fm-claude-account-quota.test.sh` first: it already has the stand-in `quota-axi` and snapshot fixtures to extend.
  Never touch a real account, the real Bridge or a real work list.

Open reading to settle early in item 1 (cannot be settled by planning): where `windows[]` and `limitingWindowIds` sit in the quota-axi snapshot.
The spec says `limitingWindowIds` are in each scope's `effectiveAvailability` entry and the window's `resetsAt` is in the provider row's `windows[]`.
Check that against the existing fixture before writing the jq.

### 1. Every declared account is measurable, and one function decides

Approach:

- Add `resetsAt=<UTC time or ->` as the last field of each `scope=` row in `fm_account_quota_report` (`bin/fm-account-quota-lib.sh`).
  Value: the latest `resetsAt` among the windows named by that scope's `limitingWindowIds`; `-` when none.
  It is additive and printed for Codex rows too (same lib), so update the Codex test's expectation only if it asserts whole lines.
  Update the lib header's output section and `bin/fm-claude-account-quota.sh`'s own header if it lists fields.
- Keychain read for `ordinary` (the evidence firstmate found: the live login is in the macOS Keychain, `~/.claude/.credentials.json` is a stale copy, so `--profile-only` says `auth_required`).
  Design: in the Claude branch of the read loop, when the entry is `ordinary` and the `--profile-only` read comes back unmeasured with `auth_required`, retry once with an ambient read that needs no one:
  `env -u CLAUDE_CONFIG_DIR -u CLAUDE_CODE_OAUTH_TOKEN -u FM_CLAUDE_ACCOUNT -u QUOTA_AXI_SNAPSHOT quota-axi --provider claude --json --no-credential-refresh`, bound by the same `fm_run_timed`.
  With `CLAUDE_CONFIG_DIR` unset, `ordinary` is exactly the ambient account (the docs say `ordinary` unsets the variable), so the isolation promise in the lib header still holds for this one entry.
  Do not pass `--allow-keychain-prompt` (a locked or unapproved Keychain then fails and the row is `uncertainty`, so the gate is unknown and fails open) and do not pass `--allow-claude-inference` (it spends a request).
  Never print, log or copy a token; the builder only handles the JSON quota-axi prints.
  When quota-axi returns schema 6, bind the row with the existing `quota_row` join (`fm-quota-axi-lib.sh`) on the `default` account key.
  The builder may not call a real account to prove it (brief rule), so the proof is the stand-in test; the live proof is D7 and is firstmate's.
  If no no-sign-in read can be justified from `quota-axi`'s documented flags, say so on the pull request with the evidence and leave `ordinary` unmeasured (the gate stays unknown for that home); do not guess.
- Update the header of `bin/fm-account-quota-lib.sh` (the `--profile-only` paragraph) to say what the `ordinary` retry reads and why.
- `fm_claude_limits_decide` (in the new lib) takes the account rows plus per-account sign-in verdicts, the previous gate file's accounts (for each account's last known reset), and `now`, and returns state `low|ok|unknown`, the lowest-numbered reading detail, and the earliest reset.
  Rules, straight from assumption 3, in this order:
  1. Only `scope=all_models` or `scope=all_products` rows count.
     A model or product scope row is ignored.
  2. An account with an `uncertainty:` row, a missing or non-numeric `remaining`, or a vendor rate-limit is unreadable, so the result is unknown unless another launch-eligible account was measured at 15 or more (ok), because ok needs only one good fresh reading.
     An unreadable account beside a low one is unknown.
  3. Launch-eligible: the sign-in check (`fm_worker_account_check claude <declared> <root> <executable>`, as `bin/fm-spawn.sh` makes it) passes.
     An ineligible account is left out.
     The check prints an error on failure and returns 1 for a timeout too; treat a check whose stderr says it timed out as unknown rather than ineligible, so a slow 1Password read cannot make a roomy account vanish and the gate read low by mistake.
     No eligible account is unknown.
  4. Fresh: a reading counts only if taken within 30 minutes (`now - read_at <= 1800`) and after that account's last known reset (the previous file's `resetsAt` for it).
     A reading with no fresh read counts as unknown, not as its old number.
  5. Low needs every eligible account fresh and under the line (`remaining < 15`, so exactly 15 is ok), a usable `resetsAt` on each low reading, and the earliest reset still in the future.
     A low reading with a missing, malformed or past reset is unknown.
  6. Two limiting windows give the later reset (done in the lib in the first bullet); the gate's reset is the earliest reset among accounts, because the first account to recover reopens the gate.
- `quota-axi` missing (the lib's `error: quota-axi not installed` block) is unknown.

Test: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh` (decide cases D1) and `bin/fm-test-run.sh tests/fm-claude-account-quota.test.sh` (the reset-time row, the `ordinary` Keychain retry and its token-free guarantee).
Each D1 case in the spec's list must fail against the code before this item (write the case, see it fail, then pass).

### 2. The tick is its own bounded watcher job

Approach:

- `bin/fm-claude-limits.sh tick`:
  1. Resolve paths; exit 0 writing nothing when `config/claude-accounts` is absent.
  2. Re-arm any undelivered notice (item 5 owns this) first, because it needs no reading.
  3. Read the gate file; if `now < next_check_at` stop.
  4. Take the home-local lock without waiting for long; if held, stop.
  5. Run `fm_claude_account_quota` (the existing script, so the lib owns the read), run each sign-in check, call `fm_claude_limits_decide`, then write the whole file atomically.
  6. Transitions: entering low sets `low_since` and opens an episode (`episode` + 1); entering ok closes it.
     Staying low with the account still under 15 after a reset passed keeps `low_since` and takes the new reset time.
  7. `next_check_at = now + 900`, or `now + 300` when any recorded `resetsAt` lies within the previous hour.
     The hour after a known reset is what the 5-minute rhythm means; it applies in every state.
- `bin/fm-claude-limits-lib.sh` `fm_claude_limits_gate`: missing, empty, invalid JSON, or `checked_at` older than `FM_CLAUDE_LIMITS_STALE_SECONDS` is `unknown`; low is `low <reset UTC>`; ok is `go`; unknown is `unknown <why>`.
  A home with no `config/claude-accounts` prints `unknown no accounts declared`, and every caller tests that the file exists before it reads the gate, so a plain home never changes behavior.
- Watcher job in `bin/fm-watch.sh`: a new `claude_limits_detached`, a copy of `session_runner_detached`'s shape (PID variable, `kill -0`, `touch "$STATE/.claude-limits-tick"`, hand it `FM_HOME`, `FM_STATE_OVERRIDE`, `FM_CONFIG_OVERRIDE`, `FM_DATA_OVERRIDE`), started from the same poll block that starts the session runner, on its own tick constant (60 seconds is enough because the tick itself obeys `next_check_at`), and **not** inside `home_summary_refresh_detached`.
  The job is bounded with `fm_run_timed` (new variable `FM_CLAUDE_LIMITS_TICK_TIMEOUT`, default 300; each account read already has its own 60-second bound).
  Skipped while its previous run lives.
- The tick writes only `state/claude-limits.json`, its temp files, `state/claude-limits-blocked/*` removals, and the chat queue and wake record items 5 describes.
- Additive field: the degraded-wake memory (`unknown_told`) goes in the gate file so a restart does not repeat the wake; one degraded `check: claude-limits` wake per unknown episode, repeated only after a good reading in between.
  Flag it on the pull request as an additive field.

Test: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh` (tick cases with `FM_CLAUDE_LIMITS_NOW`) and a new case in the watcher tests (`tests/fm-watch-*.test.sh`; pick the one that already starts a stubbed job, or add `tests/fm-watch-claude-limits.test.sh` if none fits).
D2 list as written: no read before `next_check_at`, a read at 15 minutes, at 5 minutes inside the post-reset hour, low-then-ok closes the episode, low-then-still-low takes the new reset, low-then-no-fresh-read is unknown, stale or missing or empty or invalid file is unknown, a stuck summary refresh does not delay it, two homes with distinct overrides write only their own files, the home's file listing is identical apart from the gate file and temp files.

### 3. A fresh spawn and a relaunch are refused while low

Approach:

- `bin/fm-spawn.sh`: one early block, after the away-mode preflight and the harness resolution and before the project-capacity, lane-admission, brief, endpoint, worktree and record steps (around the `spawn_refuse_if_away_spend_cap` call at ~2453; the builder confirms nothing is created earlier).
  Condition: `RELAUNCH=0`, `KIND` is ship or scout, resolved harness is `claude`, and `config/claude-accounts` exists.
  Read the gate; on `low <reset>` print `deferred: Claude limits are low (<n>% left on the roomier); no Claude build starts before about <Central clock time>; task <id> was not launched and its backlog item stays queued` and `exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"` (75).
  `<n>` is the best (highest) eligible remaining, taken from the gate file's accounts.
  Unknown, ok, stale, missing: no output, spawn as today.
  The gate does not validate `config/claude-accounts`: but with a planted low gate and an invalid list the existing refusal (exit 1, raised later at account selection) must still win, so when the gate reads low, first run `fm_worker_account_list claude "$CONFIG"` and skip the gate if it fails, letting the existing refusal speak.
  The away-mode preflight that exits 1 for a held item is not met: the queued item is not held.
- Batch callers (the two loops near ~2370 and ~2454 that print `batch: DEFERRED ... project or this machine's lanes are at capacity`): they cannot tell why a child exited 75.
  Hand-off: the batch exports a temp file path (`FM_SPAWN_DEFER_REASON_FILE`); a limits deferral writes `limits` into it before exiting 75; the batch prints `batch: DEFERRED <id> (<repo>) - Claude limits are low, so it stays queued` for that and keeps the capacity text for any other 75.
  Exit code stays 75 when nothing else failed.
- `bin/fm-control.sh relaunch`: add `--despite-limits` to argument parsing (an apply-to-`relaunch`-only flag, extend the existing "apply to 'relaunch' only" check and the usage text).
  In the validation that runs before anything is stopped (the function holding the account and pin checks at ~1155, or immediately before `safe_checkpoint`), when the target harness is `claude`, the kind is not secondmate, `config/claude-accounts` exists and `--despite-limits` is absent: a low gate prints `refused: Claude limits are low until about <Central clock time>; nothing was stopped` and exits non-zero, so the old worker, its pane and its conversation are untouched.
  A relaunch onto another harness is not gated.
  Secondmates are not gated (the spec words the control gate as "a Claude task"; a mate is persistent home infrastructure, and refusing its recovery is the worse side).
  Flag that choice on the pull request.
- The session runner passes `--despite-limits` itself (item 4), because it read the gate in the same pass; otherwise a gate flipping between the runner's read and the control script's read would make the relaunch fail and `_fm_sr_stop` the whole build.
- Update the `bin/fm-spawn.sh` header (the capacity paragraph at ~285) and `bin/fm-control.sh` header and usage for the new refusal and flag.

Test: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh` (spawn and control cases), `tests/fm-spawn-batch.test.sh` (batch label, one limited Claude item deferred and one Codex item spawned), `tests/fm-control-relaunch.test.sh`, and whichever spawn test file covers the capacity `deferred:` refusals (find with `grep -l 'deferred:' tests/fm-spawn*.test.sh tests/fm-capacity*.test.sh`).
Cases as D3: no endpoint, worktree, record or backlog change (directory listings before and after identical), ok/unknown/stale/missing spawn as today, Codex and secondmate not gated, away-mode repeated dispatch defers again without a hold, invalid list still refuses, relaunch refuses with the stand-in recording no exit and no keys, `--despite-limits` relaunches, a captain-held item behaves as today.

### 4. The runner waits without losing its place, and the wait doesn't count against the hour

Approach:

- In `bin/fm-session-runner-lib.sh`, the per-task pass: one gate read placed after the idle and background checks (the task is idle at a session boundary) and **before** `_fm_sr_spec_copy`, the review handoff, the fix-check handoff, the item boundary and `_fm_sr_relaunch` (all at ~1990 to ~2130), so none of the state those write exists yet.
  Condition: gate is `low`, the task's harness (from meta) is `claude`, and the task is idle at a boundary.
  Then: touch `state/claude-limits-blocked/<id>`, add to the blocked time, print `limits-wait` as the pass's answer and return with nothing else changed.
  A task with a running turn never reaches this point (the busy check returns first), so it goes on as today.
  A Codex task is not blocked.
  A captain-held task still returns `held` first (that check is left alone).
- Blocked time: the spec puts `blocked_secs` and `blocked_mark` in the runner's task state, but also requires the runner's state file to be byte-identical while blocked.
  The first blocked pass has to set the mark, so both cannot hold in one file.
  Decision: keep `blocked_secs` and `blocked_mark` in a sibling file `state/<id>.session-runner-blocked` (same key=value helpers), so the runner record and the ledger stay byte-identical and a restart still counts the gap.
  A blocked pass adds the time since the mark (setting the mark on the first); an unblocked pass adds the final gap and clears the mark.
  Flag this on the pull request as the one reading that reconciles two lines of the spec.
- The cap at ~2086 compares `now - first - blocked_secs` against `hours * 3600`; no other place counts the hour (grep `first` in the runner and `fm-session-runner.sh` while building).
- `_fm_sr_relaunch` adds `--despite-limits` to its args (see item 3).
- Never write `.hold-stop` and never send an exit to a running worker; blocked passes touch only the sidecar and the marker file.

Test: `bin/fm-test-run.sh tests/fm-session-runner.test.sh` (new cases) with a stand-in `fm-control.sh` that logs calls and a gate file that goes low then ok.
Separately for a review handoff, a fix-check handoff and an ordinary boundary: runner record and ledger byte-identical across a blocked pass, `relaunch` never called, worker generation, worktree and uncommitted changes untouched; once ok, exactly one relaunch with the pending review or next item intact.
A build blocked overnight past its hour cap, with a runner restart partway, then recovers and does not take `max-hours`; an hour of real work after that still stops at the cap.
Running-turn and Codex tasks not blocked; no `.hold-stop`, no exit sent.

### 5. Josh is told once per episode per home, by code

Approach:

- `bin/fm-bridge-chat.py`: new subcommand `notice --key <key>` (text on stdin).
  It checks the key against a new sink record of sent keys (`SINK/sent-keys`) and against the queue; sent: nothing; already queued: restart the sender only; otherwise enqueue `{kind: "notice", key, body, targets: [lead-<lead>]}` and start the sender.
  Calling it again with the same key and text is therefore both the dedupe and the re-arm.
  When a record carrying a `key` finishes `deliver`, record the key in `sent-keys` (written the way `remember_sent` writes its file).
  Update the module docstring's usage line.
  A home without `config/bridge-chat` queues nothing (the existing `read_config` returns no settings) and the subcommand prints `unsent` so the tick records the notice as unsent.
  The existing `landed()` repair covers a lost HTTP response; at most one repeat, as the spec says.
- The tick: when an episode opens or closes, write the immutable `notice` object into the gate file (`{key, kind: open|close, text, at}`) as part of the same atomic write, then call `notice --key limits:<home>:<episode>:<open|close>`, then append one `check: claude-limits` wake with `fm_wake_append check` (key includes the episode and kind so a repeat does not queue twice).
  On every tick run, even before `next_check_at`, call `notice --key` again for the notice not yet confirmed sent.
  That is the one thing a tick does before `next_check_at` (no read, no write of the file); say so in the header.
  How the tick learns "sent": `fm-bridge-chat.py status`-style subcommand output, or a `notice --key ... --check` exit code; pick one and test it.
- Texts, in Central time, exactly as the spec words them.
  `<home>` is the lead name from `config/bridge-chat` when present, otherwise the home directory's name.
  `<n>` on close is the best eligible remaining; `<k>` is the count of files in `state/claude-limits-blocked/`, which the tick clears when the episode closes.
- Nothing is said to Josh for unknown, a moved reset or a second refused dispatch; unknown sends firstmate only its degraded `check:` wake (item 2).
- Update the `bin/fm-bridge-chat.py` docstring and the *Bridge chat* section's mention of notices in `docs/configuration.md` (item 7 writes the new section; this item only keeps the Python docstring true).

Test: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh` (notice cases) and `bin/fm-test-run.sh tests/fm-bridge-chat.test.sh` (a `notice --key` case against `tests/fixtures/fm-bridge-standin.py`).
Cases as D5: five blocked starts in one episode give one open and one close notice with the Central reset time and the close count; a Bridge down past the sender's 30-minute retry in a quiet home still gets the message once back because the next tick re-arms; the same key never queues twice; a lost HTTP response and a death between recording the message id and advancing the queue repair with at most one repeat; a second episode tells again; no `config/bridge-chat` sends nothing and still wakes firstmate; the wake reaches the watcher's wake path (read the wake record via the same helper other tests use); main and a second mate post to their own chats.

### 6. The wait is shown in the holds file

Approach:

- `bin/fm-holds-refresh.sh` (reads `state/claude-limits.json`, never writes it): after building the captain-hold entries, when the gate reads `low` (use `fm_claude_limits_gate`, so a stale or invalid file adds none), add one entry per waiting Claude item:
  `{item, spec, hold_kind: "limits", hold_reason: "Claude limits low: <n>% left, resets <Sun 13 Dec, 5:00 PM Central>", hold_until: <reset's Central date>, held_at: <low_since>}`.
  Spec resolution reuses the perl's existing meta and body lookup (extend `holds_document` with a second row list rather than copying the lookup).
  An item that also has a captain hold keeps its captain entry beside the limits one.
- Which items wait: queued items (`fm_backlog_row_list --state queued`) and items between sessions (a session-runner record exists, the task's meta harness is `claude`, and no session is running) whose harness is Claude.
  A queued item that was never dispatched has no recorded harness; count it when the home's static crew harness resolution (`bin/fm-harness.sh`) says Claude.
  Dispatch profiles can still send it elsewhere, so this can over-list one display line; the gate itself, which actually decides the start, is exact.
  Flag this as a judgment call on the pull request.
  Codex items and running items get none.
- The existing `held_at` memory (`$kept{...}`) keys on item, kind and reason; the reason text carries the remaining percentage, so a moved number looks like a new hold; use `low_since` as `held_at` directly for limits entries.
- The file's shape does not change; only `hold_kind: "limits"` entries are added.

Test: `bin/fm-test-run.sh tests/fm-holds-refresh.test.sh` with a stand-in gate file.
Cases as D5b: low adds one entry per waiting Claude item with spec, reason and date; Codex and running items get none; a captain-held item shows both entries; ok, unknown and stale add none.
The ripplez-side reader fixture check runs only if ripplez#563 has merged (check `gh-axi pr view` there); otherwise note on the pull request that it did not.

### 7. Docs, the rule line, and the live check

Approach:

- `docs/configuration.md`: a *Claude limits gate* section beside *Several Claude accounts* (line 2404): the 15% line and "under means less than", low/ok/unknown, what waits (fresh Claude ship and scout starts, the runner's next session, a relaunch) and what does not (running work, merges, Codex, secondmates), the gate file and its single writer, the rhythm, the 2-hour stale rule, the notice, `--despite-limits`, and `status`.
  The script header owns mechanics; the doc cross-refers rather than restates.
  Update the *Holds file* section (line 142) for the new `hold_kind` value, and *Bridge chat* (line 2548) for `notice --key`.
  Run `bin/fm-doc-audience-check.sh`; follow `docs/documentation-audiences.md` for where each fact belongs.
- `bin/fm-claude-limits.sh status`: cached-only; prints the gate and each declared account's last reading and its age from `state/claude-limits.json`, `config/claude-accounts` and the clock; makes no `quota-axi` call, no 1Password fallback read, no request and no write.
  Test: run it against a temporary home and prove the state folder listing and file bytes are identical before and after, with a stand-in `quota-axi` that fails if called.
- `.agents/skills/quota-array-dispatch/SKILL.md`, *Declared account lists*: say the wait is the script's and the model places no hold.
- `AGENTS.md`: touched only if its text states the old rule (grep `15%` and `roomier`); expected untouched.
- `PROGRESS.md` in the PR: leave D7 and the `data/captain-shared.md` rule-line replacement unchecked, and say so on the pull request (they are firstmate's after the merge).
- Then the Definition of done: rebase on `origin/main`, `bin/fm-lint.sh`, `bin/fm-doc-audience-check.sh`, `bin/fm-test-run.sh --check-coverage` (add a `tests/fm-test-ci-timings.tsv` row if the new test file needs one; serial membership is derived), every new and amended test file, push, open a ready pull request with the spec's Report section (sessions, models, hours, tokens; each judgment call, including where the code differs from the assumptions; each home's account readings; anything left undone), each check's command and output, and `Closes jjtylr/ripplez#578`.

Test: `bin/fm-lint.sh`, `bin/fm-doc-audience-check.sh`, `bin/fm-test-run.sh --check-coverage` (D6), plus `bin/fm-test-run.sh tests/fm-claude-limits.test.sh` for the status case.

## Done when

- [x] 1. Every declared account is measurable, and one function decides
- [x] 2. The tick is its own bounded watcher job
- [x] 3. A fresh spawn and a relaunch are refused while low
- [x] 4. The runner waits without losing its place, and the wait doesn't count against the hour
- [ ] 5. Josh is told once per episode per home, by code
- [ ] 6. The wait is shown in the holds file
- [ ] 7. Docs, the rule line, and the live check (D7 and the `data/captain-shared.md` line stay firstmate's after the merge)

## Quick-check gaps

- [x] G1. A stand-in cannot prove a real Keychain read, and the brief forbids calling a real account before D7, so the proof is quota-axi's own rule plus this Mac's grant marker, read without touching an account.
  All three homes (main, dpz, ui) declare the same two accounts: `default op://firstmate/claude-account-2/credential` and `ordinary`.
  The op:// entry is read from its usage snapshot with the existing unattended fallback (a login Keychain service key, no prompt), as dispatch already reads it.
  For `ordinary`, quota-axi 0.1.57 (`dist/src/providers/claude.js`, `hasKeychainAccessMarker`) reads the Keychain value without `--allow-keychain-prompt` only when its grant marker exists, and otherwise reports `keychain_prompt_required` without prompting.
  The marker for the unsuffixed `Claude Code-credentials` service and this macOS user exists (`~/.cache/quota-axi/claude-keychain-access-granted-e9c5dce8-account-386a85d8c88778b0`, dated 26 Nov; the two hashes were recomputed from the service name and user name), and the three homes share this Mac and user, so the ambient read needs no sign-in in any of them.
  The live reading of each home stays D7 (firstmate's, after the merge); the pull request carries this evidence and says so.
- [x] G2. `tests/fm-claude-limits.test.sh` `test_an_ordinary_login_with_no_keychain_grant_leaves_the_gate_unknown` runs the real tick in a temporary home whose `ordinary` credential file is signed out and whose stand-in Keychain answers `keychain_prompt_required`: the gate file is unknown with that reason, `fm_claude_limits_gate` prints `unknown ...` (builds start as usual), firstmate gets one wake, and a granted read of the same login then measures it.
  The pull request records G1's evidence, and the judgment-call list below now says the pull request must name any home without an unattended read.
- [x] G3. `windowed_account` now adds an unreferenced window that resets later (`seven_day_sonnet`, 9 Jan) beside the earlier one, and the new `test_each_scope_takes_only_its_own_limiting_windows` covers an `all_products` row and a `model:opus` row limited by a different window.
  Both cases fail against a lib that takes the latest reset across all windows (checked by swapping that mutant in).
- [x] G4. `test_decide_reads_nothing_and_writes_nothing` runs the decision and the reading parser in a sealed folder with logging stand-ins for quota-axi, claude, security, op and curl: no file changes and no tool is called.
  `test_the_tick_records_the_decision_unchanged` runs the real tick over seven scenarios (low, ok, exactly 15, unreadable, signed out, no reset, a moved line) and checks that each gate file's verdict equals `fm_claude_limits_decide` over the readings that same file records, so the tick adds no rule of its own.
- [x] G5. Each case was run alone against the pre-item code (`48f24771`): every item-1 case in `tests/fm-claude-account-quota.test.sh` fails there (both reset cases, the Keychain read, the no-grant case, and the rate-limit case), and the older cases pass as before.
  The rate-limit case now first shows a signed-out `ordinary` being read again as the ambient account, then the same home rate-limited and not read again, so it fails on code with no ambient read at all.
  Every decide case in `tests/fm-claude-limits.test.sh` fails before item 1 because `bin/fm-claude-limits-lib.sh` did not exist.
- [x] G6. `tests/fm-watch-claude-limits.test.sh` `test_a_stuck_holds_refresh_does_not_delay_the_tick` runs the watcher with a one-second recheck and requires two whole ticks (four account reads) logged after the stuck refresh's `tasks-axi` call, while that refresh is never started again, so the ticks run outside it.
  `test_a_stuck_tick_is_not_started_again_and_is_ended_at_its_timeout` holds a tick open and shows the summary and holds refresh calling `tasks-axi` again and again meanwhile, so a slow tick cannot delay them.
- [x] G7. The same stuck-tick case: with a tick held open and the watcher polling every second, no second tick starts in 2.5 seconds; with `FM_CLAUDE_LIMITS_TICK_TIMEOUT=4` the next tick starts only after the first tick process (found by the stand-in walking its ancestors to `fm-claude-limits.sh`) is gone, and the ended tick wrote no gate file.
  Finding: the account read the ended tick had started lives on until its own 60-second bound in `bin/fm-account-quota-lib.sh`; it is bounded and writes nothing, so it is left as is and named on the pull request.
- [x] G8. `test_the_tick_gets_the_watchers_resolved_paths` moves state and config away from `FM_HOME` (no `FM_HOME/config` exists) and starts the watcher with `FM_DATA_OVERRIDE` unset: the gate file lands only in the moved state, and the stand-in `quota-axi` sees the watcher's resolved home, state, config and `FM_HOME/data` paths, which only the watcher's hand-off can supply.
- [x] G9. `test_an_idle_home_reads_again_at_a_known_reset`: an idle home whose low account resets ten seconds after start; the watcher's tick sets `next_check_at` to the reset, reads again at it and reopens (ok), with exactly two reads of each account.
- [x] G10. The early-tick case now compares the whole home listing with checksums before and after, counts sign-in checks (the stand-in `claude` logs each), and fails on any call to stand-in `op`, `security` or `curl`; the no-account case checks the same.
- [x] G11. The recovery case now brings the roomier back at exactly 15 and checks the episode closes with `best` 15.
- [x] G12. The still-low case checks the refreshed account's recorded `resetsAt` is its newly reported reset, its new `remaining`, and that both accounts' `read_at` equal the moved tick time.
- [x] G13. The direct two-home case lists each home with checksums around the other's tick and requires it unchanged; the watcher two-home case checks each gate file records only its own accounts and that each tick ran on its own paths.
  `test_no_other_watcher_job_writes_the_gate_file` plants a gate file not yet due and lets the summary, holds, session-runner and gate jobs run several turns: the file's bytes are unchanged.
- [x] G14. `test_every_tick_path_writes_only_the_gate_file_and_the_wake_queue` runs seven tick paths in one home (measured ok, early, measured low, an unknown reading, a report that fails as a whole, a tick that finds the lock held by another live process, and a plain home) and allows only the gate file, plus the wake queue's own files (`.wake-queue*`, `.watcher-down`) on the two unknown paths; no temporary file or lock is left on any path and no other tool is called.

## Judgment calls to put on the pull request

1. Blocked time lives in a sidecar file, not the runner record, so the record and ledger stay byte-identical while blocked (item 4).
2. A tick before `next_check_at` still re-arms an undelivered notice (item 5), because the spec asks for both "does nothing before it" and "re-arms on every run".
3. A sign-in check that times out makes the gate unknown rather than leaving that account out (item 1).
4. `unknown_told` is an additive gate-file field (item 2).
5. Secondmate relaunches are not gated by `fm-control.sh` (item 3).
6. A queued, never-dispatched item counts as Claude when the home's static crew harness is Claude (item 6).
7. The runner passes `--despite-limits` so a gate flipping mid-pass cannot stop a build (items 3 and 4).
8. When the gate reads low and the account list is invalid, the existing refusal wins over the deferral (item 3).
9. The `ordinary` Keychain read is an ambient `quota-axi --provider claude --json --no-credential-refresh` with every profile selector and environment token unset, taken only when the `--profile-only` read measured nothing for a reason other than a vendor rate limit (item 1).
   It reads the Keychain only where an earlier `quota-axi --allow-keychain-prompt` grant left quota-axi's access marker, so it never prompts; without that grant the row stays unmeasured and the gate fails open in that home.
   This Mac holds that marker for the ordinary login (G1), so all three homes should measure `ordinary`; the live reading is D7 (firstmate's, after the merge).
   The pull request names any home where no unattended read exists, with the evidence, and that home's gate stays unknown (fail-open).
10. Each reading's `read_at` is the tick's own time: the report prints no per-row reading time, and a 1Password entry's old snapshot is already an uncertainty row, so it can never count as a fresh low reading (item 1).
11. The report now binds a schema 6 snapshot to its `default` account row through the shared `quota_row` join, so an ambient read that expands to several Claude accounts still reports the ordinary one (item 1).
12. The gate file carries four additive fields (`why`, `reset`, `best`, `unknown_told`) and a per-account `eligible` flag; `unknown_told` keeps the degraded wake to once per run of unknown readings across restarts (item 2).
13. The next read is never later than the next known reset still to come, so the gate reopens at the reset rather than up to 15 minutes after it (item 2).
14. The spawn gate sits just before the project-capacity check, after account selection, so an invalid `config/claude-accounts` keeps its own exit-1 refusal with no extra code; nothing is created before that point (item 3).
15. A batch shares one harness across its pairs, so the spec's "one limited Claude item deferred and one Codex item spawned in the same batch" cannot happen; the test runs a Claude batch (named as a limits deferral) and a Codex batch under the same low gate (spawned), and the existing capacity batch case keeps the capacity label (item 3).
16. `fm-control.sh relaunch` gates when the target harness is Claude, so a Codex task relaunched onto Claude also waits; a relaunch that moves a task off Claude is not gated (item 3).
    The spec says both "a relaunch for a Claude task" is gated and "a relaunch that moves the task to another harness is not gated"; this reading keeps every new Claude start behind the gate.
17. A captain-held in-flight task's relaunch today stops the old agent and then fails at the work-list check; under a low gate it is now refused earlier, with nothing stopped, and under an ok gate it behaves exactly as with no gate (item 3).
18. The spawn and batch cases live in `tests/fm-project-capacity.test.sh` beside the other `deferred:` cases, and the relaunch cases in `tests/fm-control-relaunch.test.sh`, because those files already build the spawn and relaunch worlds; `tests/fm-claude-limits.test.sh` holds the message-helper cases (item 3).
19. The session runner's limits wait sits after its idle and background checks and before the spec copy and every handoff, so a captain hold, a held status decision, a running turn and leftover background work all answer first as today; the first pass of a run still opens its run record before the gate, because that record belongs to the session already running (item 4).
20. A session closed after a limits wait records its end at the close, so its `ended` time and the run report's hours include the wait; only the hour cap subtracts it (item 4).
21. A Codex worker's turn end is not read by this firstmate yet (`fm_busy_codex_semantic_source`), so the Codex case in the runner test takes its stopped turn as given; a Pi task is also shown not held, with its turn end read for real (item 4).
22. The account read a timed-out tick had started lives on until that read's own 60-second bound in `bin/fm-account-quota-lib.sh`; it is bounded and writes nothing, so it is left as is (G7).

## Notes

- Session 1 (plan): read the quota libs, `fm-spawn.sh` capacity and batch paths, `fm-control.sh` relaunch validation, the runner pass, the watcher job pattern, `fm-bridge-chat.py` sender and `fm-holds-refresh.sh`; wrote this plan; built nothing.
- Session 2 (item 1): `bin/fm-account-quota-lib.sh` prints `resetsAt=` last on every scope row (latest reset among the scope's `limitingWindowIds`), binds rows with `quota_row`, and reads `ordinary` once more as the ambient account when its `--profile-only` read measures nothing (not for a rate limit).
  New `bin/fm-claude-limits-lib.sh` holds `fm_claude_limits_readings` (report block to JSON readings) and `fm_claude_limits_decide` (the pure low/ok/unknown decision); `fm_claude_limits_gate` is item 2's.
  New `tests/fm-claude-limits.test.sh` (decide cases) is registered as a standalone family and mapped from both new bin files in `bin/fm-test-run.sh`; it lands in the portable serial lane with no timing hint yet.
  `tests/fm-claude-account-quota.test.sh` gained the reset-time, Keychain ambient-read, no-grant and rate-limited cases; the new cases fail against the pre-item lib (checked by swapping the old lib in).
  `docs/configuration.md` *Several Claude accounts* line on the quota read now mentions the ambient `ordinary` read.
  Checks: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh`, `tests/fm-claude-account-quota.test.sh` and `tests/fm-codex-account-quota.test.sh` pass; `--check-coverage` ok.
  `bin/fm-doc-audience-check.sh` reports only `unclassified: PROGRESS.md`, from the plan commit: item 7 must settle it before the pull request (classify `PROGRESS.md` in `docs/documentation-audiences.json` or follow how earlier spec builds handled it).
- Session 3 (item 2): new `bin/fm-claude-limits.sh tick` (header owns the rhythm, episodes, gate file fields and the degraded wake) and `fm_claude_limits_gate` in the lib (prints `go`, `low <reset>` or `unknown <why>`; unknown for no account list, a missing, empty, invalid, multi-document or non-object file, a file over `FM_CLAUDE_LIMITS_STALE_SECONDS` old, a recorded unknown, and a low file whose reset is missing or has passed).
  `bin/fm-watch.sh` starts the tick as its own detached job (`claude_limits_detached`, every `FM_CLAUDE_LIMITS_TICK_SECS` (60), bounded by `fm_run_timed` at `FM_CLAUDE_LIMITS_TICK_TIMEOUT` (300), skipped while the previous one lives), only when `config/claude-accounts` exists, outside `home_summary_refresh_detached`.
  Decisions: the gate file adds `why`, `reset`, `best`, `unknown_told` and an `eligible` flag per account (additive; flag on the pull request); times are epoch seconds except `reset` and `resetsAt`; an account whose new reading carries no reset keeps its last known `resetsAt`, so "after its last reset" still has a reset to compare with; `next_check_at` is never later than the next known reset still to come, so the first read after a reset happens at it; an unknown reading leaves an open episode open (only ok closes it); the degraded wake is appended before the gate file is written, so a crash between repeats it rather than losing it.
  Clearing `state/claude-limits-blocked/` at episode close is left to item 5, which needs the count first.
  Tests: `tests/fm-claude-limits.test.sh` gained the tick and gate cases; new `tests/fm-watch-claude-limits.test.sh` drives the real watcher (stuck holds refresh, two homes, a plain home) and joins the `watcher-wake-lock` family and the changed-file map.
  Checks: `bin/fm-test-run.sh tests/fm-claude-limits.test.sh`, `tests/fm-watch-claude-limits.test.sh`, `tests/fm-watch-beacon-progress.test.sh`, `tests/fm-watch-arm.test.sh`, `tests/fm-claude-account-quota.test.sh`, `bin/fm-lint.sh`, `--check-coverage` all pass.
  `tests/fm-watch-beacon-progress.test.sh` failed once on its own timing guard (11 of 14 slow captures in its window) while the machine's load was about 20, and passed when run again; its home declares no accounts, so the new job is never started there.
- Session 4 (gaps G1 to G5, then item 3): the gap fixes are listed under *Quick-check gaps*.
  Item 3: `bin/fm-spawn.sh` reads `fm_claude_limits_gate` for a fresh Claude ship or scout in a home with `config/claude-accounts`, just before the capacity checks, and on low prints the spec's `deferred:` line and exits 75; the batch hands each child `FM_SPAWN_DEFER_REASON_FILE` and prints `batch: DEFERRED <id> (<repo>) - Claude limits are low, so it stays queued` when the child wrote `limits` there.
  `bin/fm-control.sh relaunch` gained `--despite-limits` and `relaunch_limits_gate`, run right after `resolve_relaunch_profile` and before anything is checkpointed or stopped; low prints `refused: Claude limits are low until about <Central>; nothing was stopped` and exits 1.
  The lib gained `fm_claude_limits_best` and `fm_claude_limits_central` (Central time through jq's `strflocaltime` under `TZ=America/Chicago`, so GNU and BSD `date` differences do not matter).
  The session runner does not pass `--despite-limits` yet; item 4 adds it.
  Every new-behavior case fails against the pre-item scripts (checked by swapping them in); the keep-working cases pass on both.
- Session 5 (gaps G6 to G14, then item 4): the gap fixes are listed under *Quick-check gaps*; they change tests only.
  Item 4: `fm_session_runner_task` reads the gate once (`_fm_sr_limits_low`: the task's meta harness is `claude`, the home declares `config/claude-accounts`, and `fm_claude_limits_gate` prints `low ...`), after the idle and background checks and before the spec copy, the review and fix-check handoffs, the session close and the relaunch.
  On low the pass touches `state/claude-limits-blocked/<id>`, counts the wait in the sidecar `state/<id>.session-runner-blocked` (`blocked_secs`, `blocked_mark`; judgment call 1), prints `limits-wait` and returns; an unblocked pass adds the last gap and clears the mark, writing nothing when no mark is set.
  The hour cap compares `now - first - blocked_secs`; `_fm_sr_relaunch` passes `--despite-limits` (judgment call 7); the lib header documents the wait and the cap.
  Tests: five new cases in `tests/fm-session-runner.test.sh` (item boundary, review handoff, fix-check handoff, an overnight wait past a 2-hour cap with the runner down from 3h to 15h, and the not-held cases: running turn, Codex, Pi, ok, unknown, stale, no account list).
  Each blocked pass compares a snapshot of the run record, every run file in `data/<id>/`, the fleet ledger and its memos, the task meta (generation), the state folder's names, and the worktree's head, status, uncommitted edit and untracked file.
  The four new-behavior cases fail against the pre-item lib (checked by swapping it in, each case alone); the not-held case passes on both.
- Last good commit: the item 4 commit on this branch.
