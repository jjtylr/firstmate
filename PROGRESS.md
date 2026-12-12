# Run B of jjtylr/ripplez#612: firstmate's `bridge` backend

This branch builds run B of the spec (Done-when items 7 and 8) in `jjtylr/firstmate`.
Run A (the runner `scripts/builder_sdk.py` and the Bridge's build routes) is merged in ripplez main (29e2381a or later; read at 3a20e5bb).
Item 9 (run C, the real build) is a later task and is not planned here.
This file stays on the branch through the reviews; firstmate asks for its removal in one last commit before the merge.

## Done when

- [x] 7. Firstmate's `bridge` backend
- [x] 8. Firstmate supervises a runner as it does any builder

## Review round 1

- [x] R1.1. critical: `bin/backends/bridge.sh:354,372`, `bin/fm-control.sh:908`, `bin/fm-teardown.sh:4070` — Cleanup does not require positive proof of a clean close. A missing state file returns success, and an exited runner with no recorded live child returns success even when `close` is null or the last close was uncertain (scratch: fake runner stopped without a close, `turn=idle close=null`, `fm_backend_kill` returned 0). Public `exit` skips the close check for `dead`, and teardown trusts the adapter even under `--force`. A child never recorded, or a runner still starting, can then hold the worktree while it is handed back. Require a clean result from the matching runner incarnation plus valid process evidence, or keep the lease and refuse with a readable line. Test each on its own: a dead runner with no close, a missing state file, and a `clean` report while a recorded process is still alive.
- [x] R1.2. critical: `bin/fm-backend.sh:1065` — Endpoint validation checks only the folder's basename, so `<elsewhere>/check.bridge` is accepted for `<home>/state/check.meta` (scratch: rc=0 on the foreign path). Two homes can use one task id, so a wrong pointer can close another home's runner and let teardown go on. Require the canonical folder beside this task's own record and refuse a symlink, before any close or control.
- [x] R1.3. `bin/fm-backend.sh:426`, `docs/configuration.md:1098` — `config/backend=bridge` selects the backend with no flag. Item 7 allows only `--backend bridge` or `FM_BACKEND=bridge`. Refuse that config value with a readable line, correct the docs, and test it.
- [x] R1.4. `bin/fm-spawn.sh:2243,5775` — A failed start can leave things behind. The abort path looks only at state on disk, not at the process just launched, so a start that times out before the state file appears (or while it still describes the previous runner) can leave the detached runner going; and any failure after the provisional record is published leaves the slot leased even when the runner is provably closed. Track the pending launch, undo a confirmed failure and its lease, and keep a usable recovery record when the close is uncertain.
- [x] R1.5. `bin/fm-spawn.sh:5682,6957,8998` — With tracing on, the task record is rewritten before the runner starts through a temp file made with the caller's umask, so it is 0644 and not 0600 at that moment. Use the private writer there too, and test the mode at runner start with tracing on.
- [x] R1.6. `bin/backends/bridge.sh:479,500`, `bin/fm-watch.sh:2584` — A matching process and a saved `needs-you` state count as proof of a current wait, so a hung runner reads as waiting on the captain for ever and never as a wedge; and an unreadable state file counts as no ask, which closes a real wait in the ledger. Tell apart a healthy waiting runner (its state or frames still fresh by the runner's own contract), an unreadable state, and an ended wait. Test the wedge threshold branch itself while an ask waits, with a short threshold: the PR lists it as never exercised.
- [x] R1.7. `bin/fm-spawn.sh:5753,8387,8569` — A relaunch without `--fresh-conversation` reads the session id from the mutable state file, after the old record's `bridge_sdk_session_id` has been dropped. Where the two disagree it resumes the wrong session. Take the recorded id before the new record is published.
- [x] R1.8. `docs/bridge-backend.md` — A task id longer than eight characters cannot register with the Bridge today: the runner's registration (ripplez `scripts/builder_sdk.py:548`) redacts every long value in its environment, `task` and the worktree included. The real start used `brl1`, so it did not show. The fix is in ripplez and is with its architect: change nothing in ripplez and do not work around it by dropping variables. Say it in the docs and the PR description as a limit that must clear before run C, and correct the description's claim for D10's real start to say the id was short.
- [x] R1.9. `tests/fm-backend-bridge.test.sh:338,382` and `tests/fm-backend-bridge-token-live.test.sh:52` — Close D10's real test gaps, as a few strong checks: the Bridge-unreachable case compares firstmate's view with the Bridge up and down, with the fake runner really trying to register; the fresh relaunch records a nonempty session id that differs from the old one; a remote second mate is refused before any sync or launch; one ordinary `fm-send.sh` steer and one Escape go through the normal entry points; and the bad-reference test says which refusal it saw, a missing Keychain item or a bad reference read, instead of accepting either as proof. Quick-check lines for item 7 not named here were reviewed and need no work: tick them with "reviewed, no change needed". In the PR description, say which computer the two real checks ran on and what shows both sleeps were gone before the slot was returned.
- [x] R1.10. Quick check, item 7: Exclusive selection: the test exercises `--backend bridge`, resolves `FM_BACKEND=bridge`, and checks one no-selection environment. It does not rule out selection through `config/backend` or other auto-detection conditions. - done with R1.3: config/backend=bridge is refused, and every runtime marker the detector reads, alone and together, is tested never to select bridge.
- [x] R1.11. Quick check, item 7: Refusals: it tests Codex, raw launch, and a local secondmate, but not the full non-Claude harness restriction or the remote-secondmate entry point. The capability row is not a runtime refusal test. - the remote-secondmate entry point is tested in R1.9; the rest reviewed, no change needed.
- [x] R1.12. Quick check, item 7: Account selection: the fixture supplies one default 1Password reference. It does not prove that normal account-selection precedence is preserved or that the pilot’s actual config contains exactly one 1Password reference and makes it the default. - reviewed, no change needed.
- [x] R1.13. Quick check, item 7: Launch: the test checks selected settings and hooks, shim text, and the fake runner’s process group, working directory, and some environment variables. It does not prove normal hook parity, actual SDK argument forwarding through the shim, or detached launch of the production `builder_sdk.py` with the full task environment. - reviewed, no change needed.
- [x] R1.14. Quick check, item 7: Control: the idle composer assertion checks the internal `empty` value, not a caller-facing `ready` verdict. The test sends a native `interrupt` and directly exercises C-c, but never sends Escape through the key dispatcher. Post-launch send is tested through a helper, not `fm-send.sh`. - done in R1.9: an fm-send.sh steer rings an idle runner (its composer verdict is the shared `empty`, which every caller reads as ready) and fm-send.sh --key Escape interrupts.
- [x] R1.15. Quick check, item 7: Close safety: the successful exit has no recorded child; the uncertain teardown combines an explicit `uncertain` report with a live child. That does not prove that exit and teardown independently require a positive clean-close report and reject a still-live recorded process even if the runner reports `clean`. - done with R1.1: exit and teardown are each tested on a runner killed without a close, a missing state file, and a clean report while a recorded process runs.
- [x] R1.16. Quick check, item 7: Bridge outage: the fake runner never attempts registration, and the test only excludes two error strings from crew-state output. It does not compare Firstmate’s view with the Bridge reachable versus unreachable. - done in R1.9.
- [x] R1.17. Quick check, item 7: Relaunch: the fresh case checks that `--resume` and the old metadata value are absent, not that a nonempty, different SDK session ID was recorded. Neither case exercises the session runner passing `--fresh-conversation` for each new build and review, and the control test only pins the `resume` refusal, not the unchanged verb set. - the fresh case is done in R1.9; the rest reviewed, no change needed.
- [x] R1.18. Quick check, item 7: Bad reference: the separate launcher test permits a missing-Keychain failure instead of an actual bad-reference read, and allows 30 seconds for a 20-second deadline. It checks that no runner starts, not directly that no Claude/API call is made. - done in R1.9.
- [x] R1.19. Quick check, item 7: Real start: the fake suite cannot prove the live check. The write-up reports a real API answer and registration with a disposable Bridge, but does not establish that the check ran on X and that the required run A Bridge accepted it. - done in R1.9: the docs and PR say the checks ran on the Mac that runs the live Bridge, and that the start used a short id.
- [x] R1.20. Quick check, item 7: Real teardown: the write-up reports both sleeps gone after teardown, but does not show command output establishing that both were gone before Treehouse returned the worktree, or that the check ran on X. - done in R1.9: the docs and PR say what shows both sleeps gone before the return, and the fake suite now checks it at the return itself.
- [x] R1.21. Quick check, item 7: Evidence: the supplied material does not show the commands and output posted on Firstmate’s PR or the PR evidence linked from the spec issue. - reviewed, no change needed.

## Review round 2

- [x] R2.1. partial: R1.1 `bin/backends/bridge.sh:414–428,448–456` — Close can still succeed without process evidence. It silently drops an unreadable `close-watch`, accepts an initial array without validating its entries, and turns a failed final process-list read into an empty list. For example, after the first `exit` refuses because a child survived a `clean` close, the runner's final list can be empty and `close-watch` can be the only evidence of that child; a read failure on retry discards it and allows return. Distinguish an absent journal from an unreadable one and require a valid, internally consistent final state and process list.
- [x] R2.2. partial: R1.2 `bin/fm-backend.sh:786–788,1073–1090` — Only the lifecycle validator enforces the home binding. The shared target resolver still returns the raw `bridge_folder` without that check; the normal sender (`bin/fm-send.sh:415,454`) and watcher (`bin/fm-watch.sh:1011,5137`) use it directly. A misplaced pointer can still steer or probe a different home's runner. Use the same canonical-folder check in both resolution paths.
- [x] R2.3. partial: R1.4 (rollback) `bin/fm-spawn.sh:9500–9514,2152–2157` — If the backlog commit fails twice after a fresh Bridge runner has taken its brief, spawn removes the task record before its EXIT trap tries to close the runner. If that close is unproven, the trap keeps the lease but cannot keep the already-deleted record; the diagnosed recovery command cannot find the task. Defer rollback until the Bridge close has been proven.
- [x] R2.4. partial: R1.4 (relaunch) `bin/fm-spawn.sh:8446,8549–8554,5764–5787` — The replacement record drops the old close binding before the new runner is ready. A replacement that exits before writing state leaves the old clean state but no matching incarnation in metadata; a replacement that writes state and closes cleanly before readiness also leaves no binding because the abort returns before recording it. A failed relaunch thus strands a proven-closed lease, and both teardown and the next control relaunch refuse it. Reproduced in a throwaway home: `FM_BRIDGE_FAKE_REFUSE` made `fm-control.sh relaunch --fresh-conversation` exit 1; `state.json` still showed `closed` and `clean`, metadata had no `bridge_incarnation`, and `fm-control.sh exit` refused with recorded incarnation `none`. Preserve the prior binding when no replacement state was written; persist the matched binding when the replacement wrote a proven close.
- [x] R2.5. partial: R1.6 `bin/backends/bridge.sh:575–579,601–615` — A missing `state.json` is treated as proof that no ask is open, so the watcher clears an existing wait without checking the socket. With the fake runner waiting on `ASK sample`, the ask helper returned `sample`/0 with the file and returned 1 after moving it aside, while the socket still reported `needs-you` for `sample`. Treat an absent state file as unknown unless there is independent proof the ask ended.

## What run A gives us (read before building)

These are facts read from ripplez at 3a20e5bb; every later step depends on them.

- **Runner CLI.** `scripts/builder_sdk.py --contract` prints the contract (`ripplez/builds/contract.py`: `CONTRACT = "1"`).
  A run takes `--task --home --worktree --folder --cli` (all required), plus `--model --effort --bridge --account --repo --spec --resume <sdk session id>`.
  It exits 2 with one `builder: ...` stderr line for a missing argument, a socket path over 103 characters, a `PermissionRequest` hook in any settings file, an unusable policy, or another runner holding `<folder>/runner.lock`.
- **Token.** It reads the per-build token from `RIPPLEZ_BUILD_TOKEN` and pops it before anything else; `--bridge` without the token exits 2.
  It also drops from its own environment every variable whose value has a token or key shape, so the launch shim must add the account credential itself (the token launcher does).
- **Files in `--folder`.** `runner.sock` (mode 600, one JSON object a line, verbs `send {text}`, `interrupt`, `close`, `state`), `state.json` (atomic, mode 600), `capture.log`, `runner.log`, `policy.log`, `controls.log`, `not-mine.log`, `runner.lock` (flock, holds the runner pid).
- **`state.json` keys.** `contract task home pid incarnation sdk_session_id turn step on ask last_frame_at context limits cli_pid processes close left bridge updated_at`.
  `turn` is one of `starting idle working needs-you stopped closing closed failed`.
  `ask` is null or `{id, tool_use_id, since, card}`; while it is open `turn=needs-you` and `on=josh`.
  `close` is null, `clean` or `uncertain`; `left` lists the pids still alive after an uncertain close.
  `bridge` is `none`, `registering`, `registered`, or `refused...`.
- **Socket answers.** `send` answers `{ok, uuid}`; `interrupt` `{ok, was}`; `close` answers only once the close is over, `{ok, close: clean|uncertain, left: [...]}`; while `turn=starting` or closing, `send` and `interrupt` answer `{ok: false, error: "the session is <turn>"}`.
- **Exit codes.** 0 clean close, 3 uncertain close, 1 session ended by itself or a refused permission mode, 2 refused start.
- **Registration.** The Bridge accepts `POST /api/builds/register` only when `home` is a roster mate with `placement=local` whose home holds `state/<task>.meta`, changed within seven days, with `backend=bridge` and `bridge_token_sha256=<sha256 hex of the token>` (lowercase, 64 hex).
  The roster comes from `~/code/jeeves/bin/fm-roster.sh --json` in production, or a fixture file (`RIPPLEZ_PLANE_ROSTER_SOURCE=fixture`, `RIPPLEZ_PLANE_ROSTER_FIXTURE=<file>`); the primary home's roster id is `main`.
  Runner routes take loopback, so a disposable plane on `127.0.0.1:<spare port>` accepts a local runner.
- **The policy** (`config/builder-policy.toml`) already lets a build write `*/state/{task}.status`, `*/state/{task}.inbox/*` and `*/data/{task}/*`, and run firstmate's status, ledger and inbox commands; `RIPPLEZ_BUILDER_POLICY` names another policy file (a `test = true` one for tests).
- **D8a's ledger lines** (`tests/test_builds_work_record.py`): `{"v":2,"ts":<t>,"at":<t>,"event":"task.waiting","task":<task>,"spec":<spec>,"key":"bridge:ask:<tool-use id>","on":"josh"}`, then the same with `"on":null`.
  The Bridge links a wait to its card by the `bridge:ask:` prefix (`ripplez/plane/builds/asks.py` `WAIT_KEY`).
- **Test helpers in a ripplez clone.** `tests/stand_in_api.py` is a stand-in Messages API driven by the prompt text (`SLEEP<n>` makes a `Bash sleep <n>` call, `TOOL <name> <json>` any call, otherwise `ok`), used with a synthetic `ANTHROPIC_API_KEY`; `tests/builds_bridge_stand_in.py` answers register, readings, poll and ack (no asks).
  An ask needs the real plane: `ripplez/plane` from the clone with the memory store and a roster fixture.

## Plan

### 7. Firstmate's `bridge` backend

**Approach.** Add a tenth runtime backend, `bridge`, modelled on `t3code` (the nearest: no terminal, a leased Treehouse worktree, the first prompt delivered as a message rather than typed).
The adapter is `bin/backends/bridge.sh`; every primitive talks to the runner's socket or reads its files.
It is chosen only by `--backend bridge` or `FM_BACKEND=bridge` (and `config/backend`, which is the same explicit choice), never by `fm_backend_detect`.

**Configuration** (`config/bridge-backend`, one `key=value` per line, gitignored like every `config/` file; documented in `docs/configuration.md`):

- `runner=<absolute path of a ripplez checkout>`: the adapter runs `uv run --project <runner> --frozen python <runner>/scripts/builder_sdk.py`.
- `url=<the Bridge's address>`: passed as `--bridge`. Absent means the runner starts without a Bridge (firstmate's view is the same; asks are refused with "the Bridge can't take asks").
- `home=<roster id>`: passed as `--home`; default `main`.
- Decision: one file with three keys rather than three files, because the three always travel together and a missing `runner=` must refuse spawn with one line naming the file.
- Test seams (env, documented in the adapter header only): `FM_BRIDGE_RUNNER_COMMAND` replaces the whole runner command (a fake runner, or a clone's real one); `FM_BRIDGE_LAUNCHER` replaces the token launcher inside the shim (used only to run the real CLI against the stand-in API with a synthetic key, so no real token ever reaches a stand-in).

**The task folder.** `$STATE/<id>.bridge/` (mode 700), beside `<id>.inbox`.
Decision: the runner's files are runtime records firstmate owns and cleanup removes, while `data/<id>/` holds proof and is never removed.
Spawn refuses, before any mutation, when `<folder>/runner.sock` would exceed 103 characters or the folder path holds `:` or whitespace (the target string must be one atom; see below).

**Capability row** in `fm_backend_capability` (`bin/fm-backend.sh`):
`visible-capture=no push=no keys='Escape C-c' state-verified=yes exit=yes relaunch=yes secondmate=no remote-secondmate=no supervisor=no required-tools='uv jq treehouse'`.
Decision: `jq` because the adapter reads `state.json` with it and `jq` is not in bootstrap's common list; `treehouse` because spawn leases the worktree through it as `t3code` does.
Add `bridge` to `FM_BACKEND_KNOWN` and `FM_BACKEND_SPAWN`, to `fm_backend_source` (siblings `fm-composer-lib.sh`), and an arm in every per-op dispatcher in `bin/fm-backend.sh`: `capture`, `rendered_capture` (none), `send_key`, `send_text_submit`, `kill`, `busy_state`, `composer_state`, `target_exists`, `agent_state`, `agent_alive`, `has_push` (no), `events_capable` (no), `runtime_check`, `validate_harness`.

**Target and endpoint validation.**
The target string is the task folder's absolute path.
`fm_backend_target_of_meta` returns `bridge_folder=` for `backend=bridge`.
`fm_backend_validate_task_endpoint` gains a `bridge` arm: `endpoint_task_id` equals the id, `window=fm-<id>`, `bridge_folder` is exactly one absolute path equal to `$STATE/<id>.bridge` (resolved), `bridge_pid` is digits; the validated target is the folder.
`fm_backend_resolve_selector` needs no change (an exact task id routes through meta); `fm_backend_meta_for_window` must find the meta by folder path (check `fm_backend_meta_index_build` indexes the target).

**Adapter primitives** (`bin/backends/bridge.sh`):

- Socket calls go through one helper, `bin/backends/bridge-socket.py` (stdlib only, run as `uv run --no-project --quiet python <helper> <socket> <json>`, prints the answer line, exits 1 on no answer within its timeout; `close` gets a timeout above the runner's 30 s close).
  Decision: `uv` is already required and avoids depending on a system `python3`; `nc -U` differs across platforms.
- `send_text_submit` sends `{"verb":"send","text":...}`; success is `ok: true`.
- `send_key` maps `Escape` and `C-c` to `{"verb":"interrupt"}`; any other key is refused.
- `capture <folder> <lines>` is `tail -n <lines> capture.log`.
- `busy_state` and `agent_state` read `state.json` plus the runner's pid: alive when `pid` is alive with the start time recorded in meta (`bridge_pid_started`, from `ps -o lstart=`; guards pid reuse) and `turn` is not `closed`/`failed`; dead when the pid is gone or `turn` is `closed`/`failed`; missing when the folder or `state.json` is absent.
  Busy is `working` or `needs-you`; idle is `idle` or `stopped`; `starting` is busy.
  Decision: the runner's state file is the native source, as T3's session status is for `t3code`, so `fm_busy_classify` accepts both native busy and idle for `bridge` (extend its `t3code` arm in `bin/fm-busy-lib.sh`); the hooks still write the busy generation the watcher's turn-ended wakes use.
- `composer_state` is `empty` ("ready") when `turn=idle`, otherwise `unknown`.
- `kill` (exit and cleanup) sends `close`, then confirms: the answer says `clean`, `state.json` says `close=clean`, the runner pid is gone, and no pid from `processes` or `left` is alive.
  An `uncertain` close, or any recorded process still alive, returns 1 with one line: `task <id>: the builder's close was uncertain; pids <...> may still hold <worktree>; refusing cleanup` so Treehouse never gets the worktree back.
  A runner already dead with `close=clean` is a success; dead with no clean close checks the recorded processes and refuses if any lives.

**Spawn** (`bin/fm-spawn.sh`), in the order spawn already runs:

1. Refusals before any mutation, in one block beside `t3code`'s: harness not `claude`; `--secondmate` (capability `secondmate=no`) and remote secondmates; a raw launch command; `config/claude-permission-mode` other than bypass (the runner runs `bypassPermissions` only); `config/launch-env-allowlist` (decide while building whether it can apply to the runner's environment; if it can, apply it, else refuse like `t3code`).
   `bridge` is never auto-detected, so `fm_backend_detect` is untouched.
2. Account: `fm_worker_account_select` as today (it runs the real `fm-claude-token-launch.sh check` under `FM_WORKER_ACCOUNT_CHECK_SECONDS`); then refuse unless the declared account is a `op://` reference: `error: backend=bridge needs a 1Password-reference Claude account in this pilot; <ordinary|folder> account '<name>' is refused`.
   With no declared account at all, refuse the same way.
3. Contract: run the runner with `--contract` (bounded) and compare with the pinned `FM_BRIDGE_CONTRACT=1` in the adapter; a mismatch or no answer refuses: `error: the builder runner at <runner> speaks contract <x>; firstmate's bridge backend speaks 1; refusing to start`.
4. Worktree: lease with `treehouse get --lease --lease-holder <id>`, validate, freshen the base: the `t3code` branch's steps, shared rather than copied (factor the lease into a function both call).
5. Hooks and settings: the Claude branch already writes `.claude/settings.local.json` with the busy hooks; for `bridge` add the keys a pane launch passes through inline `--settings`, since the SDK owns the CLI's arguments: `disableClaudeAiConnectors`, `feedbackDrafts: off`, the attribution policy unless `config/keep-ai-trailers`, the builder skills (`BUILDER_SKILLS_CLAUDE`, as `t3code`), and `permissions.additionalDirectories` for the task channels `claude_add_dirs_flag` grants.
   Write no `PermissionRequest` hook (the runner refuses to start on one).
6. Trust: skip the trust step for `bridge` (an SDK session has no trust prompt); extend the `$BACKEND != t3code` condition.
7. Launch shim: `<folder>/claude` (mode 700): `#!/bin/sh` then `exec <FM_ROOT>/bin/fm-claude-token-launch.sh launch '<op ref>' "$@"`; `FM_BRIDGE_LAUNCHER` replaces the launcher path in tests.
8. Token: 32 random bytes as hex (`od -An -tx1 -N32 /dev/urandom`), its SHA-256 (`shasum -a 256`); the token lives only in a shell variable and the runner's environment (exported in the launching subshell, never on an argv), and only `bridge_token_sha256=<hex>` reaches meta.
   The meta is written (mode 600) before the runner starts, so the Bridge can check the registration.
9. Start: in a subshell with the task's launch environment (the same facts the pane path exports: `GOTMPDIR`, `COMPACT_ADVISER_DISABLE=1`, `FM_TASK_INBOX`, `FM_TASK_ID`, `FM_HOME`, the Git hooks override, `LAVISH_AXI_HOST` when configured, `TRACEPARENT` once recorded, `CLAUDE_CODE_SEND_FEEDBACK=0`; build the list from one place shared with the pane path rather than copying it), `cd` into the worktree, `export RIPPLEZ_BUILD_TOKEN`, and start the runner detached in its own process group (`perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV'`, stdin `/dev/null`, stdout and stderr to `<folder>/runner.out`), with `--task <id> --home <home> --worktree <wt> --folder <folder> --cli <folder>/claude --model --effort --account <op ref> --repo --spec` and `--bridge <url>` when configured.
10. Wait (bounded, about 60 s) for `state.json` with this start's pid and `turn=idle`; on exit or timeout, read `runner.out`'s last lines into one error, close whatever started, release the lease, and fail.
11. Record `backend=bridge`, `endpoint_task_id=<id>`, `window=fm-<id>`, `bridge_folder`, `bridge_socket`, `bridge_pid`, `bridge_pid_started`, `bridge_incarnation`, `bridge_token_sha256` (step 8), and, once the first turn reports it, `bridge_sdk_session_id`.
12. First prompt: `send` the encoded launch brief (`fm-operational-input.sh encode launch-brief`), as `t3code` sends it as the thread's first message.
    Then wait (bounded) for `sdk_session_id` in `state.json` and append it to meta; the relaunch path below also falls back to `state.json` when meta lacks it.
13. Abort cleanup on any failure after the runner started: `close` it, then release the lease, as `t3code`'s abort path does.

**Relaunch** (`fm-spawn.sh <id> --relaunch`, reached from `fm-control.sh relaunch`, which first runs `do_exit`):
with `--fresh-conversation` (the session runner's `_fm_sr_relaunch` always passes it) start a new runner with no `--resume`; without it, start one with `--resume <bridge_sdk_session_id>`.
Each relaunch gets a new token and hash and a new incarnation; the folder, worktree and lease stay.

**Control** (`bin/fm-control.sh`, verbs unchanged, `resume` stays refused): `interrupt` goes through `send_key` like every backend; `do_exit` gets a `bridge` arm before the harness exit command: `close` through the adapter's kill confirmation, `stopped` on a clean close, `die` with the uncertain line otherwise.

**Teardown** (`bin/fm-teardown.sh`): `fm_backend_kill bridge` as above; the leased worktree returns as `t3code`'s does, only after the kill succeeded; the task folder is removed after the worktree returns.

**Docs**, where the neighbours are documented: `docs/bridge-backend.md` (like `docs/t3code-backend.md`: what it is, setup, the contract version, what crosses, limits), its row in `docs/documentation-audiences.json`, the backend list and `config/bridge-backend` in `docs/configuration.md`, the `bridge` lines in `docs/agent-control.md`, and the dated real-check result in `docs/verification/runtime-backends.md`.
Run `bin/fm-doc-audience-check.sh`.
No `AGENTS.md` change (the backend is opt-in and the skills already route by capability); check `harness-adapters` for a backend list that must name it.

**Test:** `tests/fm-backend-bridge.test.sh` (D10), against a fake runner `tests/bridge-fake-runner.py` that speaks the socket verbs and writes `state.json` and `capture.log` like the real one, with knobs for its contract, an uncertain close, a refused start and the Bridge unreachable:

- spawn through `fm-spawn.sh --backend bridge` on the fake runner: the meta fields, the shim's content, the token absent from meta, argv (`ps` while it runs) and every file under the folder, its hash present; the brief arrives as the first `send`;
- the capability row, every key; `fm_backend_detect` never answers `bridge`;
- refusals: harness `codex`, `--secondmate`, a raw command, an ordinary account and a folder account (the restriction), a contract mismatch, a missing `runner=`, a too-long folder path; each starts nothing and leases nothing;
- control: `fm-control.sh interrupt` (Escape and C-c reach the socket as `interrupt`), `exit` (clean), `relaunch` with and without `--fresh-conversation` (the fake records whether it got `--resume <id>`);
- the watcher's poll and `fm-crew-state.sh` on the fake's states;
- teardown: clean; uncertain close refuses with the line and keeps the worktree leased;
- the Bridge unreachable: spawn, control and teardown read the same;
- the real `fm-claude-token-launch.sh check` with a bad `op://` reference (through spawn, real `op`): a readable error within `FM_WORKER_ACCOUNT_CHECK_SECONDS`, nothing started, no model call (gated with `fm_live_gate`, token-free, skipped where `op` is absent).

Plus the two real checks, run once by hand and recorded on the PR (script under `data/612-bridge-backend/`, not committed):

- **Real start:** an isolated firstmate home (its own `FM_HOME`, state, config, ledger, a scratch project with its own Treehouse pool), a disposable plane from my own ripplez clone on `127.0.0.1:<spare port>` with the memory store and a roster fixture naming the isolated home `main`; `fm-spawn.sh --backend bridge` with the account `default`, the real launcher, the real CLI and the real API; the brief is one short prompt ("Reply with the word ready.") so the turn ends with no tool call; evidence: the answer in `capture.log`, the plane's `GET /api/builds` showing the registration, the meta.
  Run any other `op` command with `env -u FM_CLAUDE_ACCOUNT`.
- **Real teardown:** the same home, the real CLI on the clone's stand-in API (`FM_BRIDGE_LAUNCHER` execs `claude` with the stand-in's base URL and a synthetic key), a test policy that allows `sleep`, and a project command hook that starts its own session (`perl -MPOSIX -e 'POSIX::setsid(); exec "sleep", 600'` in the background); prompt `SLEEP300`; once both are running, `fm-teardown.sh`; evidence: the worktree returned only after `ps` shows neither alive.

Also run, by name, the existing suites for each script changed (at least `fm-backend.test.sh`, `fm-backend-t3code.test.sh`, `fm-spawn-*.test.sh` touched by the lease refactor, `fm-control.test.sh`, `fm-control-relaunch.test.sh`, `fm-teardown.test.sh`, `fm-teardown-endpoint-safety.test.sh`, `fm-watch-triage.test.sh`, `fm-crew-state.test.sh`, `fm-busy-adapter-wiring.test.sh`), and `shellcheck` on the changed files; not the full suite or the full `bin/fm-lint.sh`.

**Build order across sessions** (item 7 is the bulk of run B; each step is a commit):
(a) the dispatcher: capability row, lists, target, validation, adapter with its socket helper, and the fake runner with the adapter-level cases;
(b) spawn, relaunch, control and teardown with their D10 cases;
(c) the two real checks and the docs.

Size: hard. Risk: concurrency (a detached runner and every process it starts must be gone before a worktree is reused).

### 8. Firstmate supervises a runner as it does any builder

**Approach.** Most of this comes from item 7: the hooks spawn writes fire under the SDK because the runner loads the project and local settings.
Item 8 adds the ask's ledger wait, the crew-state reading, and the proof.

- **Ledger key.** `bin/fm-fleet-ledger.sh waiting` accepts only `fm:<name>` keys today; widen it to also accept `bridge:ask:<id>` with `<id>` in `[A-Za-z0-9_-]` (a tool-use id such as `toolu_01Ab...`), nothing else.
  Status-line keys cannot hold `:`, so `bridge:` is as safe from collisions as `fm:`.
  Add one row to `docs/fleet-ledger.md`'s *Waits firstmate's scripts know* table (`bridge:ask:<tool-use id>`, `josh`, opens when a Bridge build's runner shows an ask, closes when it ends) and update the usage line in the script header.
- **Writing the wait.** A new adapter function `fm_backend_bridge_ask_sync <state-dir> <id> <folder>` reads `state.json`'s `ask.tool_use_id`; it keeps the last written key in `$STATE/<id>.bridge-ask` and, on a change, clears the old key (`waiting <id> <old> clear`) and opens the new one (`waiting <id> bridge:ask:<used> josh`); with no ask and a remembered key, it clears it.
  The watcher calls it once per poll for each `bridge` task, beside its busy read; teardown clears an open one first (the ledger's `cleaned_up` already closes every open wait, so this only keeps the remembered file honest).
  Decision: the remembered file rather than reading the ledger's waits file, so the adapter never parses another script's private state.
- **The watcher.** A task whose runner shows an ask open is waiting on the captain by design, not wedged: defer the wedge ladder for it as `wedge_defer_t3code_running` does for T3 (one function, `wedge_defer_bridge_ask`, true while `turn=needs-you` and `on=josh`).
- **Crew-state.** For `bridge`, before the busy verdict: when `state.json` shows an ask open, emit `blocked` with source `pane` and detail `waiting on josh: the builder asks to run a command (ask <id>)`.
  Decision: `pane` because the runner's state file is this backend's endpoint reading, and a new source word would change the line's documented vocabulary.
- **Trust.** Already skipped in item 7; the test proves the first prompt runs.
- `.status` stays the builder's own report: nothing here writes to it.

**Test:** `tests/fm-backend-bridge-supervision-live-e2e.test.sh` (D11), token-free so `fm_live_gate` runs it wherever its tools are present (the real `claude` CLI, `uv`, a ripplez clone named by `FM_BRIDGE_TEST_RIPPLEZ`), and skips naming what is absent:

- an isolated firstmate home with its own ledger (`config/fleet-ledger` on), a real `fm-spawn.sh --backend bridge` whose hooks are the ones spawn really writes, the real `builder_sdk.py` from the clone on the stand-in API (`FM_BRIDGE_LAUNCHER`), and the clone's plane on a spare loopback port (memory store, roster fixture) so asks can open;
- the scenario: the first prompt (proves no trust step), a prompt, a `Stop` (an interrupt from `fm-control.sh`), a mid-turn interrupt, a failed turn (`StopFailure`, from the stand-in answering 401 with `refuse`), an ask (a test policy that asks for one command) seen by the watcher and then ended by an interrupt, and the close (`SessionEnd`) through teardown; background work recorded as the `Stop` hook records it today;
- at each step, record by meaning: `fm-crew-state.sh`'s state word, the watcher's wake reason (one poll of `fm-watch.sh` in the isolated home), and the ledger's transition (event and `on`), ignoring session ids, times and backend wording;
- the default-backend half: the same steps on tmux through the suites' fake route (the real `fm-spawn` on a fake pane, as `tests/fm-busy-adapter-wiring.test.sh` does, with Claude's hook commands from the written `settings.local.json` run for each event as Claude would run them); the ask step has no default-backend counterpart and is compared with D8a instead;
- assert the two step tables equal; assert the ask's two ledger lines carry exactly D8a's members (`v ts at event task spec key on`, `key=bridge:ask:<id>`, `on` `josh` then null) and nothing else; assert `fm-crew-state.sh` printed `blocked` on the captain while the ask was open.

Also `tests/fm-fleet-ledger.test.sh` gains cases for the widened key (accepted shape, refused shapes) and the existing suite passes.

Size: standard. Risk: none (reads the runner's files, writes only the ledger through its own script).

## Item 7 as built (session 2)

What changed from the plan, and why:

- **Socket client in Perl, not a Python helper.** `bin/backends/bridge.sh` speaks the socket with core Perl (`IO::Socket::UNIX`), which `bin/` already uses widely and which starts in milliseconds; a `uv run` Python helper on every send, key and probe would have been slow and is one more file. Answers are read with `jq`.
- **Runner identity by argv.** The adapter counts the runner's pid as the runner only while `ps` shows `--folder <this folder>` in its argv, so a reused pid never reads as it; no start time needs recording in meta. Recorded processes are checked by pid and the `lstart` the runner wrote.
- **Lease like Herdr.** Spawn leases through the existing `spawn_lease_task_slot` with a `BRIDGE_LEASED` abort flag, so the existing fresh-base freshen and slot claim run unchanged; no lease refactor was needed.
- **Teardown closes before reaping.** The close runs beside hc's kept-terminal close, before `reap_task_worktree_processes`, so the runner (not the reaper) ends everything and an uncertain close refuses even under `--force`.
- **Settings and channel.** The runner owns the CLI's arguments, so the session keys a pane passes inline (connectors off, feedback drafts off, attribution, builder skills, `permissions.additionalDirectories` for the task channels) go into the worktree's `.claude/settings.local.json`; the task-worker channel statement rides `CLAUDE.local.md` through a shared `spawn_claude_channel_file_install` that t3code now also uses.
- **`config/launch-env-allowlist` is refused** for bridge, as for t3code: the runner, not a pane shell, hands the CLI its environment (the plan's open question).
- **Lookups.** `bridge_folder=` answers window-to-task, meta-for-window and the meta index the way `t3_thread_id=` does, so the watcher, peek and send resolve a folder target.
- **Busy.** `fm_busy_classify` takes the runner's native busy and idle first (`bridge-native`), falling through to the hook record only when the state file is unreadable.

Checks (all at commit d1d5916d or later):

- `bash tests/fm-backend-bridge.test.sh` (D10's suite, fake runner): capability row, endpoint validation, spawn (meta, mode 600, token absent everywhere but the runner's environment, hash recorded, brief first, settings, no trust), every refusal (codex, raw, ordinary, folder and missing account, contract mismatch, missing runner, non-bypass mode, runner refusing to start, secondmate, long folder), control (interrupt by Escape and C-c, exit as a confirmed close), crew state, relaunch with and without `--fresh-conversation`, the watcher on a dead runner, teardown clean and uncertain, the Bridge unreachable.
- `bash tests/fm-backend-bridge-token-live.test.sh`: the real token launcher with a bad `op://` reference refuses in 3 s, starting and spending nothing.
- Existing suites for every changed script, run by name, pass: `fm-backend`, `fm-backend-t3code`, `fm-bootstrap`, `fm-busy-adapter-wiring`, `fm-busy-state`, `fm-crew-state`, `fm-control`, `fm-control-relaunch`, `fm-teardown`, `fm-teardown-endpoint-safety`, `fm-watch-meta-index`, `fm-watch-triage`, `fm-spawn-pool-base-freshen`, `fm-spawn-worktree-settle`.
  `fm-spawn-herdr-lease` fails one case ("the herdr pane did not receive an explicit FM_HOME export before launch"), and fails the same way on an unmodified copy of main, so it predates this branch.
- `bin/fm-lint.sh --fast` on every changed script and test: clean.
- Real start and real teardown in an isolated home against a disposable Bridge from a private ripplez clone (recorded in `docs/verification/runtime-backends.md` "Bridge"; scripts and outputs under the task's data folder, `real/`).

Observed, for run A's owners (not changed here): the SDK warns at start that `can_use_tool` "will not be invoked" under `bypassPermissions`; run A's D4 is what proves the ask order, so this is only noted. Claude Code 2.1.346 also refuses a bare `sleep 300` Bash call ("Blocked: standalone sleep"), so the real teardown check ran `sh -c 'sleep 300'`.

## Item 8 as built (session 3)

What changed from the plan, and why:

- **Ledger key.** `fm-fleet-ledger.sh waiting` takes `bridge:ask:<id>` (id `[A-Za-z0-9_-]`) beside `fm:<name>`; other `bridge:` shapes are a usage error. `docs/fleet-ledger.md` has the row.
- **The remembered key lives in the task folder** (`<folder>/ledger-ask`), not `state/<id>.bridge-ask`: the folder is the runner's runtime record cleanup already removes, and the ledger's `cleaned_up` closes any wait still open.
- **An open ask is read only from a live runner** (`fm_backend_bridge_open_ask`: probe `needs-you`, `on` `josh`, an id the key can carry), so a runner gone with an ask in its file reads as none.
- **The watcher** calls `bridge_ask_sync` once a poll for each bridge window at the top of its stale loop, and `wedge_defer_bridge_ask` keeps the wedge ladder off a build waiting on an ask.
- **Crew state** reports an open ask `blocked`, source `pane`, `waiting on the captain (on=josh): permission ask <id> is open as a card`, before the busy verdict.
- **Interrupt record (new, not in the plan).** The real runner showed the SDK fires no `Stop` hook for an interrupt, as a pane fires none for Escape, which left the hook record busy. `fm-control.sh interrupt` on bridge now records the ended turn idle (`--current-gen --source fm-interrupt --event interrupt`), as `fm-send.sh`'s Claude Escape path does, so the record reads as it does on a pane. The open question in the plan is answered: no `Stop` after an interrupt.
- **D11's shape.** The default-backend half runs the real `fm-spawn` on the suites' fake tmux pane and runs Claude's hook commands from the `settings.local.json` spawn wrote; its pane is a wrapper over the suites' stub whose `capture-pane` prints a screen the test paints per step, so the watcher sees a pane change where the runner's transcript changes (the stub's empty screen never repaints, which made the stale wakes differ). Its interrupt records what `fm-send.sh --key Escape` records for Claude.
- **The failed turn** uses `CLAUDE_CODE_MAX_RETRIES=0` in the test launcher: with retries on, the CLI retried a 401 for over two minutes before the turn failed.
- **The watcher in the test** is drained and acknowledged after each wake (`fm-wake-drain.sh` and its `--ack-through`), as firstmate does, or its next run wakes on `check: rearm-resurface`. Each run takes up to about 35 s to start on this Mac, so the ask's records are awaited with a bounded run that stops once the record lands.

Checks:

- `FM_BRIDGE_TEST_RIPPLEZ=<ripplez clone> bash tests/fm-backend-bridge-supervision-live-e2e.test.sh` (D11): the bridge and default runs' rows equal at every step (first prompt, prompt running and ended, background left, interrupt running and interrupted, failed turn, closed); the ask's two ledger lines carry D8a's members in D8a's order; crew state blocked on josh; no wake while the ask waited; no `.status` written.
- `bash tests/fm-backend-bridge.test.sh`: adds the open-ask case against the fake runner (crew state, the watcher's ledger write, once only, the closing record).
- `bash tests/fm-fleet-ledger.test.sh`: adds the `bridge:ask:` key case.
- Existing suites for every changed script, run by name, pass: `fm-backend-bridge` (98 s), `fm-crew-state` (576 s), `fm-control` (245 s), `fm-control-relaunch` (1016 s), `fm-watch-triage` (1728 s), `fm-watch-meta-index` (9 s), `fm-busy-adapter-wiring` (259 s), `fm-fleet-ledger` (170 s).
- `shellcheck -x` and `bin/fm-lint.sh --fast` on every changed script and test: clean.
- D11 took 5 to 6 minutes a run here; the rows are recorded in `docs/verification/runtime-backends.md` ("Supervision").
- Not exercised live: `wedge_defer_bridge_ask` needs the wedge timer to cross its threshold while an ask waits; the D11 run shows the watcher does not wake while the ask is open, and the deferral reads the same `fm_backend_bridge_open_ask` the tests prove.

## Review round 1 as fixed (session 4)

- **R1.1, the close proof.** `fm_backend_bridge_kill` claims a close only on positive proof: a real task folder, a state file that parses and lists processes, the incarnation the record names (or the one spawn launched), the runner gone and no runner holding `runner.lock`, `close` recorded `clean`, and nothing recorded before or after any close still running.
  Because the runner rewrites its process list at the close, the adapter keeps what it saw before each close in the folder's `close-watch`, so a refused "clean" close stays refused on a rerun (a first try without it passed teardown on the second attempt).
  Exit routes a bridge task through the proof whatever its state reads (dead included); teardown removes the task folder last, beside the other per-task folders, so a rerun still finds the proof.
  Decision: no automatic recovery from an uncertain or missing close; the record and lease stay until a person decides, as the finding asks.
- **R1.2.** The folder must equal the resolved state directory of the record plus `<id>.bridge`, and must not be a symlink.
- **R1.3.** `fm_backend_explicit_name` returns 2 with a readable line for `config/backend=bridge`; `fm_backend_resolve` and spawn stop on it rather than falling back to auto-detection.
- **R1.4.** The fake runner now writes `runner.lock` first and closes on SIGTERM, as the real one does.
  Spawn's abort closes the runner before the record rollback: one that wrote this start's state goes through the close proof; one that did not is sent SIGTERM by the launched pid (the runner writes its state before starting the CLI, so one that never wrote it started nothing).
  A proven close undoes the record and returns a clean lease; an unproven one keeps the record (with the incarnation) and the lease.
  The runner and lease flags now stay set until the spawn commits, and an unconfirmed brief keeps the record.
- **R1.5.** The trace rewrite and the first record write use `umask 077` and mode 600 for bridge only (other backends unchanged).
- **R1.6.** The real runner writes `state.json` only on change, so file age cannot tell a hung runner from a long wait.
  Decision: health is a `state` call on the runner's socket answering within `FM_BRIDGE_PROBE_SECONDS` (default 5) with the same ask; `fm_backend_bridge_open_ask` returns 0 healthy, 1 none, 2 unknown, and only 0 defers the wedge ladder or reports blocked, while 2 never moves the ledger.
  The test runs the watcher's wedge threshold with `FM_STALE_ESCALATE_SECS=1` against a healthy ask (deferred) and a SIGSTOPped runner (escalated as a possible wedge).
- **R1.7.** The session id is read from the record when the relaunch takes its folder, before the record is rewritten; checked to fail with the old read.
- **R1.8.** ripplez already merged the registration fix (jjtylr/ripplez#682, "a registration's named fields keep environment values they equal") on ripplez main before this session, so the docs state it as the runner version a long task id needs, not as an open limit; D11's task id is now twelve characters, so its ask proves a long id registers.
- **R1.9.** Tests added as listed in the finding; the bad-reference test now counts only a real `op read` failure and skips, naming why, on a missing Keychain item.

Checks for round 1 (at ca8b705d or later; logs under the task's data folder, `runs/s4/`):

- `bash tests/fm-backend-bridge.test.sh`: 17 of 17 pass (332 s).
- `bash tests/fm-backend-bridge-token-live.test.sh`: passes on a real `op read` failure, in 2 s.
- `FM_BRIDGE_TEST_RIPPLEZ=<clone at 1744042b> bash tests/fm-backend-bridge-supervision-live-e2e.test.sh` (D11): both checks pass with task id `svbridge51ba`.
- Existing suites by name, all pass: `fm-backend`, `fm-backend-t3code`, `fm-bootstrap`, `fm-teardown-endpoint-safety`, `fm-spawn-pool-base-freshen`, `fm-spawn-worktree-settle`, `fm-control`.
  `fm-teardown` stopped at its 25-minute limit after 130 cases (133 results) passed; its 42 remaining cases then passed alone from a temporary, uncommitted copy (651 s), as firstmate's steer asked.
- `bin/fm-lint.sh --fast` on every changed script and test: clean.

## Review round 2 as fixed (session 5)

- **R2.1.** `fm_backend_bridge_process_lines` reads a state file's process list whole or fails: every entry an object with a positive integer pid and a one-line start time.
  `fm_backend_bridge_close_watch` tells an absent journal (no earlier close) from a symlinked, unreadable or damaged one, which refuses; it is read (and so checked) before it is written to.
  The final state must read whole after the close (a failed read is never an empty list), and a clean close must hold together: turn `closed` or `failed`, `left` and `processes` empty, as the runner writes it.
  The close result now comes from the state file only for that check; the socket answer is still read for the refusal's wording.
- **R2.2.** One check, `fm_backend_bridge_folder_of_meta`, serves both `fm_backend_target_of_meta` and endpoint validation.
  Decision: a misplaced pointer resolves to no target, never to the `window=` alias, so fm-send.sh, the watcher and crew state never reach another home's runner; the resolver returns 0 with nothing printed, since `fm-send.sh` runs under `set -e` and its callers already test for an empty target.
- **R2.3.** When the backlog refuses the In flight move after the brief, spawn closes the runner and proves it before the rollback; an unproven close keeps the record and lease with a message naming `fm-control.sh <id> exit`.
- **R2.4.** The replacement record keeps the old `bridge_incarnation` until the new runner is recorded; an abort that proves a relaunch replacement's close records that replacement's incarnation.
- **R2.5.** With the task folder present and no state file, `fm_backend_bridge_open_ask` asks the runner's socket: an ask it shows is open (0), none shown is none (1), no answer is unknown (2).
  A missing task folder still reads as none, as before (teardown's `cleaned_up` closes any wait).
- Each new test was checked to fail against the code before its fix.

Checks for round 2 (logs under the task's data folder, `runs/s5/`):

- `bash tests/fm-backend-bridge.test.sh`: 20 of 20 pass (284 s).
- Existing suites by name, all pass: `fm-backend` (44, 64 s), `fm-backlog-atomicity` (103, 563 s), `fm-spawn-worktree-settle` (5, 39 s).
- `shellcheck -x` and `bin/fm-lint.sh --fast` on every changed script and test: clean.

## Last good commit

Round 1 fixed through the commit that carries this note.

## Judgment calls so far

- Task folder `state/<id>.bridge/`, not `data/<id>/`: runtime records cleanup owns, apart from never-removed proof.
- `config/bridge-backend` with `runner=`, `url=`, `home=` (default `main`).
- `required-tools='uv jq treehouse'`.
- `config/claude-permission-mode` other than bypass is refused for `bridge`, since the runner runs `bypassPermissions` only.
- Crew-state reports an open ask as `blocked`, source `pane`.
- Test seams `FM_BRIDGE_RUNNER_COMMAND` and `FM_BRIDGE_LAUNCHER`, so the real teardown and D11 run the real CLI on the stand-in API without a real token reaching a stand-in.

## Open questions for the build sessions

- Answered in session 3: the SDK fires no `Stop` hook after an interrupt, as a pane fires none; the bridge interrupt records the idle turn as the pane's Escape path does.
- Whether `config/launch-env-allowlist` can apply to the runner's environment (decide in step 1 of spawn; refuse if not).

## Sessions

- Session 1 (plan, Opus 5.5 high): read the spec, run A at 3a20e5bb and firstmate's backend, spawn, control, watcher, teardown and ledger code; wrote this plan.
- Session 2 (build item 7, Opus 5.5): built the adapter, dispatcher arms, spawn, control and teardown paths, the fake runner and D10's suite, the live bad-reference test, the docs, and ran the two real checks.
- Session 3 (build item 8, Opus 5.5): the ask's ledger wait, crew state and wedge deferral, the bridge interrupt's idle record, the fake runner's ask, D11's live comparison, and the docs.
- Session 4 (review round 1, Opus 5.5): findings R1.1 to R1.21.
- Session 5 (review round 2, Opus 5.5): findings R2.1 to R2.5.

## Last good commit (before round 1)

e946b3b8 (items 7 and 8 pass).
