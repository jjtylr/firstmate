# Bridge runtime backend

The `bridge` backend runs one Claude builder as one Agent SDK session inside a builder runner that firstmate starts and supervises, instead of in a terminal pane.
The runner is ripplez's `scripts/builder_sdk.py`; the Bridge, ripplez's plane, watches it live, steers it from In flight, and turns its permission questions into cards.
Firstmate still decides what gets built and when, and its own view of a build never needs the Bridge: with the Bridge down, a Bridge build looks the same to firstmate and only the live readings and asks stop.
[`bin/backends/bridge.sh`](../bin/backends/bridge.sh) owns the primitives; [`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.

## Setup

Pick `bridge` for a Claude ship or scout whose build the Bridge should run and watch.
It is experimental and explicit-only: `--backend bridge` for one task, or `FM_BACKEND=bridge`; it is never auto-detected, and it is never the default.
Every other harness, a raw launch command, `--secondmate`, and a remote secondmate are refused at spawn.

Prerequisites:

- A ripplez checkout whose runner speaks this backend's contract version (below), with its Python environment synced, so `uv run --project <checkout> --frozen` can start it.
- `uv`, `jq`, `perl`, and `treehouse`.
- A 1Password-reference Claude account (`op://vault/item/field`) in `config/claude-accounts` or `config/claude-account`, resolved as every Claude spawn resolves one ([`configuration.md`](configuration.md#worker-account-pin-configclaude-account-configpi-account)).
  In this pilot an ordinary or folder account is refused with a readable line, because the account's credential must reach only the CLI, through the token launcher.
- No `config/claude-permission-mode` other than `bypass`, and no `config/launch-env-allowlist`: the runner runs its one permission mode under its builder policy, and it, not a pane shell, hands the CLI its environment.

Configure the runner in the local, gitignored `config/bridge-backend`, one `key=value` a line:

| Key | Meaning |
| --- | --- |
| `runner=` | Required: the absolute path of the ripplez checkout the runner runs from. |
| `url=` | The Bridge's address, passed to the runner as `--bridge`. Absent, the runner builds without a Bridge: no readings and no asks, and a call its policy would put to a person as an ask is refused with "the Bridge can't take asks". |
| `home=` | This home's roster id, which the Bridge checks a registration against. Default `main`. |

## The contract

Firstmate pins the runner's contract version (`FM_BACKEND_BRIDGE_CONTRACT` in the adapter, today `1`).
Spawn runs the runner's `--contract` first and refuses a mismatch, or no answer, before it leases or records anything, with one line naming both versions.

**The per-build token.** Each start generates 32 random bytes as hex and hands them to the runner only in its environment (`RIPPLEZ_BUILD_TOKEN`), never on an argument list or in a file.
Only the token's SHA-256 reaches the task record, as `bridge_token_sha256=`, written mode 600 before the runner starts, so the Bridge can check the runner's registration against it.
The runner removes the token from its own environment before it starts the SDK client, so neither the launch shim, the CLI, nor anything they start ever holds it.
A relaunch gets a new token.

**The launch shim.** `<folder>/claude` (mode 700) runs `bin/fm-claude-token-launch.sh launch <op:// reference>` with the SDK's arguments, so the account's token reaches only the CLI's own process.

**The runner's files** live in the task folder `state/<id>.bridge/` (mode 700): its socket `runner.sock` (one JSON object a line; verbs `send`, `interrupt`, `close`, `state`), `state.json`, the transcript `capture.log`, its own logs, the launch shim, and `runner.out` (its stdout and stderr).
The folder's socket path must fit 103 characters, so spawn refuses a home whose state path is too long.

## Task shape and metadata

A bridge task records `window=fm-<id>` as the shared alias, plus `bridge_folder=` (the backend target), `bridge_socket=`, `bridge_contract=`, `bridge_token_sha256=`, `bridge_pid=` (the runner's own pid), `bridge_incarnation=`, and, once the session's first frame reports it, `bridge_sdk_session_id=`.
The record is mode 600.

## Lifecycle

**Spawn** leases a Treehouse slot durably (as Herdr does), writes the worktree's hooks as for any Claude task, and writes into the worktree's `.claude/settings.local.json` the session keys a pane launch passes on the command line (connectors off, feedback drafts off, the attribution policy unless `config/keep-ai-trailers`, the builder skills, and the task-channel directories), since the runner owns the CLI's arguments.
The Claude task-worker channel statement rides the worktree's `CLAUDE.local.md`, as for T3 Code.
Spawn writes no `PermissionRequest` hook (the runner refuses to start on one) and skips the trust step, because an SDK session has no trust prompt.
It then starts the runner detached in its own session and process group, in the worktree, with the task's launch environment, waits for it to report `idle`, records it, and sends the launch brief as the session's first message.
A runner that refuses to start, exits, or misses the wait fails the spawn with its last words; anything it started is closed, and the clean lease goes back.

**Steering.** A message (`fm-send.sh`) is a socket `send`; sent mid-turn it joins the turn.
Escape and Ctrl+C are both the runner's `interrupt`, which ends the turn and keeps the session; the backend has no other keys.
The Agent SDK fires no `Stop` hook for an interrupt, as a Claude pane fires none for Escape, so `fm-control.sh interrupt` records an ended turn idle the way `fm-send.sh`'s Claude Escape path does (source `fm-interrupt`, no turn-ended notification).
The composer reads ready when the runner is `idle` or `stopped`.

**Exit and teardown.** `exit` is the runner's `close`, which ends the session and every process the CLI started.
It is confirmed only when the runner reports a clean close, its own process is gone, and no process it recorded still runs as the same process.
An uncertain close refuses with one line naming the pids left, and teardown refuses the same way, even under `--force`, before anything in the worktree is reaped, so Treehouse never hands on a worktree a builder or anything it started may still hold.
Teardown removes the task folder once the slot is back.

**Relaunch.** `fm-control.sh relaunch --fresh-conversation`, which the session runner asks for at each new build or review session, starts a new runner on a new SDK session.
Without it, the replacement runner carries on the recorded session with `--resume <bridge_sdk_session_id>`, memory kept.
Either way the task folder, the worktree, and the lease stay, and the record gets the new runner's pid, incarnation, and token hash.
`fm-control.sh`'s verbs are unchanged; `resume` stays refused there.

## Liveness and busy state

The runner's state file is this backend's native reading, as T3's session status is for `t3code`.
The runner's pid counts as the runner only while its argument list names this task folder, so a reused pid never reads as it.

| Runner reading | Busy | Agent state |
| --- | --- | --- |
| `starting`, `working`, `needs-you` (an ask open), `closing` | busy | alive |
| `idle`, `stopped` | idle | alive |
| `closed`, `failed` while the runner still runs | unknown | alive |
| runner gone, nothing it recorded still running | unknown | dead |
| runner gone, a process it recorded still running | unknown | ambiguous |
| no task folder or no state file | unknown | missing |
| a state file that does not parse | unknown | unreadable |

The busy classifier takes the runner's busy and idle as native (`bridge-native`); the worktree's Claude hooks still write the busy generation the watcher's turn-ended notifications use.

## Supervision

Firstmate supervises a Bridge build as it supervises a Claude builder in a pane.
The hooks spawn writes fire inside the SDK session, because the runner loads the user, project, and local settings: `UserPromptSubmit` opens a busy turn, `Stop` closes it with a turn-ended notification and records background work left running, `StopFailure` closes a failed turn, and `SessionEnd` closes the session.

**An open ask.** While the runner shows a permission ask open (turn `needs-you`, `on` `josh`), the build waits on the captain's answer to the ask's card, not on firstmate:

- `fm-crew-state.sh` reports it `blocked`, source `pane`, naming the ask.
- The watcher, once a poll, writes the fleet ledger's `task.waiting` with key `bridge:ask:<tool-use id>` and `on` `josh`, and the closing record (`on` null) when the ask ends ([`fleet-ledger.md`](fleet-ledger.md#waits-firstmates-scripts-know)); the key last written is kept in the task folder's `ledger-ask`.
- The wedge ladder treats the wait as a wait and never reports the quiet transcript as a wedge.

`state/<id>.status` stays the builder's own report; nothing here writes it.

## Active limits

- Claude ships and scouts only; no secondmates, local or remote, and no other harness.
- No visible capture and no pushed events: capture reads the redacted transcript, and the watcher polls.
- One 1Password-reference account per build; ordinary and folder accounts are refused in this pilot.
- The runner runs `bypassPermissions` under its builder policy only, so `config/claude-permission-mode` other than `bypass` is refused.

## Verification

- `tests/fm-backend-bridge.test.sh` - spawn, control, crew state, relaunch, and teardown through their normal entry points against `tests/bridge-fake-runner.py`, the capability row, every refusal, the account restriction, a contract mismatch, the Bridge unreachable, an uncertain close, and an open ask's crew state and ledger wait.
- `tests/fm-backend-bridge-supervision-live-e2e.test.sh` - the hooks spawn really writes, under ripplez's real runner and the real CLI on ripplez's stand-in Messages API, with a disposable Bridge for the ask, compared step by step with the same scenario on the default backend's fake pane; it runs where `FM_BRIDGE_TEST_RIPPLEZ` names a ripplez checkout, spends no tokens, and takes about six minutes.
- [`verification/runtime-backends.md`](verification/runtime-backends.md#bridge) records the real start, the real teardown, and the bad-reference refusal.
