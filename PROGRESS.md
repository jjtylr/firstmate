# Progress: ripplez #649 run B (items 3 and 4)

Spec: https://github.com/jjtylr/ripplez/issues/649 (read 2026-12-12T07:52:52Z).
Contract: ripplez `docs/BOARDS.md`, section "Firstmate and the Bridge: who is right about what", at ripplez 0c469d18.
Build to that text alone.
The status-file reader is `ripplez/plane/work/mate_status.py`; check a written file with it in a private ripplez clone, never in the live ripplez folder.
Branch: `fm/649-keep-main`, direct PR to jjtylr/firstmate main, saying `Part of jjtylr/ripplez#649`.
This file stays on the branch through the reviews; firstmate asks for its removal in one last commit before the merge.

## Done when

- [x] 3. Start page first in every fresh start's digest
- [x] 4. Main keeper and the Bridge status file

## Review round 1

Findings of the first review, numbered as the review numbers them.

- [x] R1.1. Keeper closes its own main when the Rex read fails
- [x] R1.2. Keeper can close a main that takes the lock mid-pass
- [x] R1.3. Pass lock stolen from a live holder
- [x] R1.4. Recycled pid of another harness blocks recovery
- [x] R1.5. Start log trusted without validation
- [x] R1.6. Chat note sent before the failure is recorded is ignored
- [x] R1.7. stop and resume report success when the marker write fails
- [x] R1.8. Page text can forge digest sections and read-check words
- [x] R1.9. Page fetch spends the lock path budget
- [x] R1.10. D5 fixture lacks a verified harness ancestry
- [x] R1.11. Keeper launch prompt not marked operational
- [x] R1.12. Status trusts unvalidated start-page record and mixed samples
- [x] R1.13. Plist drops Rex server choice; unload hides bootout errors
- [x] R1.14. D5 gaps: real hook paths, placement, timing, outage
- [x] R1.15. Every fresh-start path through the real hook
- [x] R1.16. Whole page byte for byte in the named report
- [x] R1.17. Read confirmation required and covers the page
- [x] R1.18. Digest names who is right and to correct a note
- [x] R1.19. Five-second fetch bound proved
- [x] R1.20. Fallback line wording and unconfigured silence
- [x] R1.21. Outage starts complete with lock and wakes as normal
- [x] R1.22. Hold reason recorded and cleared - answered without a new test, see below
- [x] R1.23. Card outcome posted when done - answered without a new test, see below
- [x] R1.24. AGENTS.md states both rules - answered without a new test, see below

## Review round 2

Findings of the second review, numbered as the review numbers them.

- [x] R2.1. A file timestamp is not a process identity for the session lock
- [x] R2.2. Empty Rex process view taken as evidence the owner is outside
- [x] R2.3. Restored-shell and lost-to-other closes not fenced and rechecked
- [x] R2.4. Pass lock held by the wrapper, not by the process doing the pass
- [x] R2.5. Reused pid after a fast restart still accepted as the lock owner
- [x] R2.6. Torn start-log rows still counted
- [x] R2.7. Read-check report and word record can diverge
- [x] R2.8. Conversation record not bound to the readiness observation; version and future-time checks loose
- [x] R2.9. Failed launchctl print taken as absence; reinstall replaces the plist before bootout
- [x] R2.10. Keeper can hold the claim lock across unbounded Rex calls
- [x] R2.11. Rex launch not recoverable between creation and the pending record

### Round 2 decisions

- R2.2 to R2.4 and R2.6 to R2.11 are tangled (the bounded Rex calls, the fence, the launch record, and the status record share `bin/fm-main-keeper.sh` and `bin/fm-session-start.sh`), so they were done and committed together.
- R2.1 and R2.5 (fixed together): `bin/fm-lock.sh` writes `state/.lock-incarnation` (`<pid> <process start time>`, from `fm_pid_start_time`) under the claim lock before line 1 names that pid. `fm_session_lock_pid_other_incarnation` calls a live pid stale only when that record names the same pid with a different start time. The lock file's time is no longer read. A lock with no record, a record for another pid, or a start time that cannot be read keeps today's verdict, so a lock written before this change is never taken from a live owner; the cost is that such a legacy lock whose pid was reused by another harness still blocks until its next acquisition writes the record.
- R2.2: `owner_in_block` reads the window's processes itself and says `out` only when Rex says the window is gone, or the view lists at least one process and the harness search below a shell succeeded, and the owner's ancestry was walked without meeting them. An empty view or a failed search below a shell is `unknown`.
- R2.3: every destructive close now takes the fence and reads its facts again there: the restored-shell scan and its close run after the fence is taken (each window's state is read under it just before its close), and a lost start's close re-reads the lock owner (same pid, still alive) and where it runs (`out`) under the fence.
- R2.4: the pass lock is taken by the `__pass` process itself, the one that does the pass, not by the outer `tick`. Every Rex call that opens, closes, or relabels a window runs in a child bounded by `FM_KEEPER_REX_OP_SECONDS` (15) through `fm_exec_timed` with the pass as its owner, so it ends when the pass ends.
- R2.6: the start log keeps a row only when it is a whole record of its own event (each event's fields are checked) and lies before the file's last newline.
- R2.7: a digest read-check word is recorded first and printed only once recorded; the parent keeps a recorded word only when its own line is in the report; no words file means the digest prints no words of its own; when the read record cannot be written, the pointer says there is nothing to confirm.
- R2.8: `state/start-page.json` now carries `lock_start`, the lock pid's process start time. The status file reads the record once, with readiness and context size, and reports the conversation only when, after all of them, the lock still names the same pid with the same start time and the record names both; otherwise the conversation is null and readiness unknown. A version must be the integer 1, and `began_at` must not be after now.
- R2.9: only `launchctl print`'s "could not find service" (exit 113) means not loaded; any other failure changes nothing. `install` writes the new plist beside the old one and moves it into place only after a loaded job is proven unloaded. The flags part: the brief defines "main's account, model and start flags stay as they are" as the keeper starting main through `bin/fm-claude-main.sh`, which it does; carrying over flags once typed by hand would mean parsing Claude's own options (some take several values), so it is left as documented.
- R2.10: the fence is held at most `FM_KEEPER_FENCE_HOLD_SECONDS` (45), well inside a start's 120-second budget: each Rex call under it is bounded, and one that would not fit in what is left is not made and waits for the next pass.
- R2.11: before Rex is asked for a window, `pending` is written and read back with a launch id; the window is created labeled `firstmate-k<id>` and relabeled `firstmate` once its ids are known. A pass that finds a record with no window looks for that label: found, the record is completed; read in full and not found after `FM_KEEPER_LAUNCH_GRACE_SECONDS` (60), it is a failed start. A record that cannot be written means no window is asked for. The test safety guard for Rex now allows `window rename` inside the test's own sessions.

### Round 1 decisions

- R1.1: which window the lock's owner runs in is `in`, `out`, or `unknown`; only `out` (the window is gone, or its processes were read and the owner's whole ancestry walked without meeting them) closes the keeper's window. `unknown` keeps the pending start.
- R1.2: the fence is the session lock's own claim lock, `state/.lock.acquire`, which every session takes before writing `state/.lock` (`bin/fm-lock.sh`). The keeper holds it, through the same owner-checked helpers in `bin/fm-wake-lib.sh`, around every close of its window and every new start, after reading the lock once more. Reason: one existing mutex already orders lock publication, so no new protocol.
- R1.3: the pass lock uses the same owner-checked lock helpers (reaped only when its recorded process is gone or its pid names a newer process), and each pass runs in a child bounded by `FM_KEEPER_PASS_SECONDS` (300), so a hung pass ends and frees the lock instead of being stolen from.
- R1.4: fixed in the session lock itself, not only in the keeper, because a recycled pid naming another harness blocked main's own lock acquisition too: `fm_session_lock_pid_postdates` treats a pid whose process started more than a minute after the lock file was written as not the owner. Used by `fm_session_lock_inspect` and by `bin/fm-lock.sh`'s reclaim checks; anything it cannot read keeps today's verdict. The turn-end guards and the Stop auto-arm keep today's behavior.
- R1.5: the start log is rewritten whole by rename on each event; readers take only whole lines (numeric epoch no more than five minutes ahead, an event word); anything else is ignored and dropped by the next write.
- R1.6: a failed or short start records when main was last known up (the start's own time, or the last pass that saw the session alive, `alive-at`); a Bridge note at or after that moment resets the count once, and the reset names the note so it is never used twice.
- R1.7: `stop` writes its marker by rename and reads it back before it ends anything; `resume` checks the marker is gone before saying so.
- R1.8 and R1.9: the parent of the digest reads the page, on its own 5-second bound before the digest's runtime bound starts, and prints it between `BEGIN START PAGE` and `END START PAGE` with every line prefixed `> ` and control characters other than tab dropped. Read-check words are recorded by the writers as they print them, never scanned from the report. A compact re-emit on a non-Claude primary keeps its cue first.
- R1.10 and R1.14 to R1.21: D5 now runs the real hook inside a stand-in harness (a process named claude), so the real lock is held across a startup and its `/clear`, a compaction, and a second mate's start, restart, and `/clear`.
- R1.11: main's first prompt goes as the operational-input doorbell (`bin/fm-operational-input.sh record session-start`), because Claude drops the invisible envelope mark from a launch prompt.
- R1.12: `conversation` is read only from a version 1 `start-page.json` of the same lock owner with a well-formed past `began_at`; readiness is used only when `fm-inbox.sh ready` read the same lock owner (read twice; otherwise `not-listening`, "its session lock changed hands while it was being read", with no conversation). The owner-change case has no test: it needs the lock to change hands between two reads inside one pass.
- R1.13: the plist carries `REX_SERVER` and `REX_BIN_DIR` when the installing shell set them; `unload` checks `launchctl print`, fails and keeps the plist when bootout fails or leaves the job loaded. The docs and header now say a keeper's start uses the wrapper's own model and flags and the recorded account, and that a model or flag once given by hand is not carried over.
- R1.20: no change. The fallback says "the captain", and a home with no Bridge prints nothing, because the brief says the repository is public (no people's names) and that a home with no Bridge configured starts exactly as today with no new line.
- R1.22 to R1.24: no new test. These are instructions to firstmate itself (record a hold reason when it decides it cannot start a released spec, post a card's outcome when its thing is done); proving firstmate follows them needs a real model session, which this build may not run. The mechanism under R1.22 (`fm-captain-hold.sh hold ... --on firstmate`, then `fm-tasks-axi.sh unhold`) is already covered by `tests/fm-bridge-signals.test.sh`; posting an outcome is ripplez's board command; and the coding guidelines forbid tests that assert the bytes of a source file such as `AGENTS.md`.

## Plan

Read before building either item: the contract section named above (about 150 lines), and the headers of the scripts each item names.
Shared rules for both items:

- The Bridge's address and the mate's id come from the home's existing `config/bridge-chat` (`url=` and `lead=`; `docs/configuration.md` "Bridge chat" owns the format).
  Decision: reuse it rather than add a second file holding the same address, so the address has one owner.
  A home whose `config/bridge-chat` is absent, malformed, or has no `lead=` has no Bridge for these purposes: its start is exactly as today with no new line, and the keeper writes no status file for it.
  Parse it with the same rules `bin/fm-bridge-chat.py` uses (a line it does not take turns the whole file off); if that parser is reachable as a subcommand, call it rather than parse twice (for example add a read-only `bin/fm-bridge-chat.py address` printing `url` and `lead`, or reuse an existing one).
- Nothing tracked names a private hostname, a home path, an account, or a person.
  Captain-facing text in the digest says "the captain", never a name.
- Tests run only on scratch homes (`FM_HOME`, `state/`, `config/` under a temp dir), a stub HTTP server on 127.0.0.1, a private Rex server through `tests/rex-test-safety.sh`, and a stand-in `claude`.
  Never the live home, the live Rex server, launchd, or a real model call.

### 3. Start page first in every fresh start's digest

What it does: on a fresh conversation (new session, `/clear`, a second mate's restart) `bin/fm-session-start.sh` fetches `GET <url>/api/mates/<lead>/start-page` and prints it whole as the digest's first section, so the conversation starts from the Bridge's record instead of its own notes.

Approach:

- New small library `bin/fm-start-page-lib.sh` (sourced by `fm-session-start.sh`; the keeper in item 4 reads only the record it leaves):
  - `fm_start_page_address <config-dir>`: prints `url` and `lead`, or returns 1 when no Bridge is configured (rule above).
  - `fm_start_page_fetch <url> <lead> <out-file>`: one GET with `curl -sS --max-time 5 --connect-timeout 5`, wrapped in `fm_run_timed 6` from `bin/fm-timeout-lib.sh` so a hung resolver cannot outlive the bound.
    Read at most 64 KiB.
    Success only when the status is 200 and the first line is exactly `<!-- ripplez-start-page v1 -->`.
    Anything else (timeout, refused, non-200, no version, an unknown version, empty body) returns 1 with a short plain reason (`timed out after 5 seconds`, `the Bridge answered 503`, `the page carried no version it knows`), and what was read is not shown: the contract says an unknown version reads as not known.
- In `bin/fm-session-start.sh`:
  - New first stage `start-page`, added at the front of `SESSION_START_STAGES` so a truncation banner names it, and run in the child before `lock`.
    Decision: the page is printed before the lock section because the spec says it is the digest's first section; the fetch is the only network call on the blocking path and the spec gives it 5 seconds, so the header's "no network on the blocking path" paragraph must be patched to name this one bounded exception and why.
  - It runs for every digest kind: full startup, `--reemit` (a `/clear` or compaction), and a second mate's startup in its own home, because each is a fresh conversation reading the digest.
    It does not run under `--confirm-read`.
    A lock-refused (read-only) session still prints the page, since reading it changes nothing.
  - Section heading `START PAGE (from the Bridge)`, then one framing line: where the captain's notes or this home's notes disagree with the page, the Bridge is right about the captain's cards, answers, outcomes, and what merged and closed; this home is right about its workers and the holds it applied; the inbox is right about messages to act on; correct the note that disagrees.
    Then the page verbatim.
  - When the fetch fails: one line only, `START PAGE: the Bridge's start page could not be read (<reason>), so check the Bridge before asking the captain for anything.`
    When no Bridge is configured: nothing at all.
  - In `--pointer` mode the page lands in the report file like every other section, never in the hook's printed pointer (Claude cuts hook output).
    Add one read-check word right after the page (raise the parent's word count from 4 to 5 and give `print_read_check` the new position), so confirming the read covers the page.
  - In a compact re-emit (no pointer, non-Claude primary) the page is still printed whole: it is at most 6,000 characters by contract and is the point of a fresh start.
  - Add the page to the read-once contract text so the conversation does not fetch it again.
  - After the digest, when this session holds the lock, write `state/start-page.json` atomically (temp file, rename): `{"v":1,"at":<epoch>,"source":"<startup|clear|compact|...>","read_page":true|false,"lock_pid":<pid or null>,"session_id":<id or null>}`.
    `read_page` is true only when the page was printed whole.
    Item 4 reads it for `conversation.began_at` and `conversation.read_page`.
    Written only by a lock-holding session, so a refused session never claims the conversation.
- `AGENTS.md`: two short lines, placed where they belong (section 7 intake and section 10 decisions), patching existing language rather than adding a paragraph:
  - a released spec firstmate cannot start yet gets its reason recorded when firstmate decides that (`bin/fm-captain-hold.sh hold <id> --on firstmate --reason ...`), and the hold is released when the work starts;
  - a card's outcome is posted on its board when the thing it asked about is done.
  Check `bin/fm-captain-hold.sh` help for the exact `--on` values before writing (today `josh|parked|firstmate`).
- Docs: `docs/configuration.md` "Bridge chat" gains one or two sentences saying the same file names where the start page comes from, with a link to a new short subsection (or `docs/sessionstart-nudge.md`, whichever owns the digest's sections today; check `docs/documentation-audiences.json` before choosing) describing the page section, the 5-second bound, the failure line, and `state/start-page.json`.
  The script header of `bin/fm-session-start.sh` owns the mechanics; docs point to it.

Test: `tests/fm-session-start-page.test.sh` (new; D5), against a scratch home and a Python stub server on 127.0.0.1 with modes `ok`, `hang` (accepts, never answers), `fail` (500), `noversion`, and `down` (closed port).
It asserts, by running the real scripts:

- a new session (`bin/fm-sessionstart-run.sh` with a `startup` payload and `FM_SESSIONSTART_POINTER=1`), a `/clear` (`clear` payload after a completed startup, the `--reemit` path), and a second mate's restart (a scratch home carrying `.fm-secondmate-home` and its own `config/bridge-chat` with another `lead=`) each put the page whole, byte for byte, as the first section of the report file, with a read-check word after it, and never in the hook's printed output;
- `hang`, `fail`, `noversion`, and `down` each give the one fallback line, the start finishes within its bound plus 5 seconds, the lock is acquired exactly as without a Bridge, and a wake queued before the start is presented by the wake-queue section as before;
- a home with no `config/bridge-chat` prints no page section and no fallback line (the digest has no `START PAGE` text);
- `state/start-page.json` records `read_page` true after `ok` and false after `hang`.
Also run by name: `tests/fm-session-start.test.sh`, `tests/fm-sessionstart-nudge.test.sh`, any `tests/fm-sessionstart-run*.test.sh`, and `shellcheck` on every changed script.

### 4. Main keeper and the Bridge status file

What it does: a per-user LaunchAgent, `com.firstmate.main.keep`, runs one firstmate script at login and every two minutes.
When main's session lock has no live owner, it starts main through `bin/fm-claude-main.sh` in a Rex window and keeps a durable count of failed starts.
Each run also writes `state/bridge-status.json` for every local home, so the Bridge's In flight row shows whether each mate is up.

New script `bin/fm-main-keeper.sh` (one owner; its header owns the mechanics and `--help`), state under `state/main-keeper/` in main's home:

- `tick`: one pass (what launchd runs).
  Takes `state/main-keeper/.lock` (mkdir lock, stale after 10 minutes) so two passes never overlap; a pass that cannot take it exits 0.
  Exits at once in a home carrying `.fm-secondmate-home` (only main is kept).
- `install [--dir <LaunchAgents dir>]`: writes `~/Library/LaunchAgents/com.firstmate.main.keep.plist` (`ProgramArguments` = this script and `tick`; `RunAtLoad` true; `StartInterval` 120; `EnvironmentVariables` `FM_HOME` and the installing shell's `PATH`; stdout and stderr to `state/main-keeper/launchd.log`), then `launchctl bootstrap gui/<uid> <plist>`.
  `unload`: `launchctl bootout gui/<uid>/com.firstmate.main.keep` and removes the plist.
  `FM_KEEPER_LAUNCHCTL` names the `launchctl` to run, so tests use a stand-in; both commands are idempotent.
- `stop [--reason <text>]`: stops main on purpose.
  Writes `state/main-keeper/stopped` (time and reason) first, then, only when `bin/fm-session-lock-lib.sh`'s `fm_session_lock_inspect` reads the lock as `held` by a live verified harness, sends that one pid SIGTERM and waits up to 30 seconds for the lock to lose its live owner.
  Decision: the spec's "one command stops main on purpose" is read as really stopping it; the keeper's own passes never kill or type into a live main, and this command is only ever run by hand.
  `resume`: removes the marker; the next pass starts main if it is still gone.
- `status`: prints the keeper's state, the recent start log, and the limit window, for an operator.

What a `tick` decides for main (in this order):

1. Read the lock with `fm_session_lock_inspect "$STATE"`.
   `held` by a live harness means main is alive: never start, never kill, never type.
   If a start of ours is pending and the owner is not inside the block we opened (the block's process chain from `fm_backend_rex_live_pids` does not hold the lock pid), close our block (`block close` by its exact recorded id) and record `lost-to-other`: this is "a start that loses the lock to another, such as one typed by hand, closes the window it opened".
   If the owner is ours, the pending start becomes a success once `fm-inbox.sh ready` says `can_receive` true; a start whose owner holds the lock but is not `can_receive` after 10 minutes is left running (it is alive) and the state reads `not-listening`.
2. `stopped` marker present: do nothing.
3. A pending start of ours with no live owner yet: wait while the block's harness is alive and the start is under 5 minutes old; when the block is gone, its harness is gone, or 5 minutes pass, record a failed start (closing our block if it still exists).
   Claude exiting before its session starts is therefore a failed start.
4. A success whose session lost its live owner within 10 minutes of starting is recorded once as a short start.
5. Limits: three failed or short starts within the last hour, or six within the last 24 hours, counted only after the latest `reset` line, mean `down` with the reason, and no start.
   The way out: the hour (or the day) passing, which ages the records out; or a note from the Bridge in main's inbox (`state/inbox/`, a pending note whose request id starts `bridge-`, newer than the latest counted start), which appends a `reset` line.
   The log is `state/main-keeper/starts.log`, one line per event (`<epoch> <event> <detail>`), so the count survives a restart of the Mac.
6. Otherwise, with no live owner: start main.
   - Rex server: `rex --autostart=false api call server.status`; when unreachable, `rex server start` (the adapter's `fm_backend_rex_bin` finds the CLI; `REX_SERVER` in the environment selects a non-default server, which is how tests point at their private one).
   - Window: in the Rex session of main's last recorded endpoint (`state/supervisor-clear/main.endpoint`, `backend=rex`, `target=<session>:<block>`) when that session still exists, else in the home's labeled session through the adapter's existing adopt-or-create path (`fm_backend_rex_create_task`).
     The tab is labeled `firstmate`, and its block gets the home-scoped label (`fm_backend_rex_scoped_name main`).
     Before opening, an existing block with that label whose agent state is a bare shell (`fm_backend_rex_agent_state` = `dead`, as after Rex restores a session) is closed; one that is alive or ambiguous is left alone and nothing is started this pass.
     So a restored window holding only a shell is never taken for main.
   - Command: `rex window new -s <session> firstmate --focus=false --cwd <home> --json -- /usr/bin/env PATH=<keeper's PATH> FM_HOME=<home> [CLAUDE_CONFIG_DIR=<recorded account>] <root>/bin/fm-claude-main.sh '<first prompt>'`.
     Decision: `PATH` is pinned to the keeper's own (captured at install) so the `claude` that runs is the one the operator's shell found, and so a test's stand-in `claude` cannot be bypassed by the login shell's path order.
     Decision: `CLAUDE_CONFIG_DIR` is passed only when `main.endpoint` recorded an account other than `ordinary`, so main keeps the account it last ran on; model and flags are whatever `bin/fm-claude-main.sh` gives with no arguments, unchanged.
     Decision: one short first prompt is passed through (`fm-claude-main.sh` passes arguments to `claude`), saying the keeper started this session after the last one ended and to take the helm from the start-up report.
     Without a first turn, main reads nothing, arms no watcher, and never reaches `can_receive`.
     A prompt is an argument, not an account, model, or start flag.
   - Record the pending start: `state/main-keeper/pending` with the epoch, session, window and block ids.

The status file, written each pass for main's home and each local second mate's home (`data/secondmates.md` entries with a home and no `host:`; a remote mate is skipped), for a home with a Bridge `lead=` only:

- Written whole, atomically (temp file in the same `state/`, then rename), never through a symlinked `state/` or file.
- `v` 1; `mate` the home's `lead=`; `written_at` now as ISO 8601 UTC with `Z`.
- `start.state` and `start.reason`:
  - main: `stopped` (marker, with its reason) when the marker is set and no live owner; `working` when held and `can_receive` is true; `starting` while a start of ours is pending; `not-listening` when held but not `can_receive`, with the reason from `ready`'s `wake_consumer.reason` or posture in plain words; `down` when there is no live owner and the keeper is not starting it (a limit, with "write anything in its chat and it tries again"; or the last start's failure).
  - a second mate: `working`, `not-listening`, or `down` ("no session holds its lock; main restarts its second mates"), from that home's lock and `ready`; never `starting` or `stopped`, since the keeper does not start mates.
  - `reason` is always a non-empty string for `down`, `stopped`, `not-listening`, and `null` otherwise.
- `start.since`: kept in `state/main-keeper/status-since.<mate>` and changed only when `start.state` changes; never after `written_at`.
- `ready`: from `FM_HOME=<home> bin/fm-inbox.sh ready`'s `can_receive`: `can_receive` for true, `cannot_receive` for false, `unknown` for its unknown, and `null` when the command fails.
  Decision: the contract says "the word `fm-inbox.sh ready` printed", but `ready` prints JSON; the example's `can_receive` is used for true and the other two words are chosen to match. The Bridge does not show this field.
- `conversation`: `null` when no live session holds the lock.
  Otherwise all four fields, each `null` when unknown: `began_at` and `read_page` from `state/start-page.json` (item 3) when its `lock_pid` equals the current lock pid; `context_tokens` (integer) and `context_percent` (0 to 100) from `bin/fm-context-size.sh` on `state/supervisor-clear/main.endpoint` for main, and on main's own record of the mate for a second mate (the same record `bin/fm-supervisor-clear.sh` measures).
- Every field always written, `null` where it has no value; check one file of each state with `mate_status.read_file` in a private ripplez clone.

Docs: a "Main keeper" subsection in `docs/configuration.md` next to "Bridge signals", with the install, unload, stop, and resume commands, what a pass does, the limits and their way out, and the status file (pointing at the ripplez contract for its fields rather than restating them); one row in `docs/scripts.md`; `docs/rex-backend.md` "Supervisor clear" neighbour gets one line pointing to it.
`docs/documentation-audiences.json` is updated only if a new prose file is added (none planned).

Test: `tests/fm-main-keeper.test.sh` (new; D6), on a scratch home, a private Rex server from `tests/rex-test-safety.sh` (capability-skip when Rex is absent; the guard's session-label rule may need the test to pre-create an `fm-test-`labeled session recorded as main's last endpoint), and a stand-in `claude` first on the pinned `PATH` that runs the real session start in the scratch home, stays alive, and keeps the watcher beacon fresh so `ready` can say `can_receive`.
It runs `bin/fm-main-keeper.sh tick` directly (with environment knobs to shorten the 5- and 10-minute waits) and asserts:

- killed (the stand-in's pid ended), the next passes start it again exactly once, and a wake queued before the kill is presented and acknowledged by the new session;
- a start by hand in the same moment (a second stand-in started outside the keeper that wins the lock) leaves one lock holder and one window: the keeper closes the block it opened;
- a restored window holding only a shell, carrying main's label, is not taken for main: it is closed and a new start is made;
- main alive and busy for an hour (time knobs, many passes) starts nothing and never types into its block;
- a stand-in that exits before its session starts counts as a failed start;
- three failed starts in an hour give `down` with the reason and no fourth start; an hour passing (a log with older stamps) lets it try again; a Bridge note in the inbox lets it try again; six in a day the same, with the day passing;
- `stop` ends the stand-in by its pid and no pass starts it; the status file says `stopped`; `resume` lets the next pass start it;
- `install` and `unload` against a scratch LaunchAgents folder and a stand-in `launchctl` write and remove the plist and call `bootstrap` and `bootout` once each;
- each status file written passes `mate_status.read_file` from a private ripplez clone (skipped with a note when no clone is available), and a second mate's home gets its own file.
Also run by name: `tests/fm-backend-rex.test.sh`, `tests/fm-supervisor-clear.test.sh`, `tests/fm-claude-main.test.sh`, and `shellcheck` on every changed script.
Nothing in this test touches the live home, the live Rex server, launchd, or any process it did not start.

## Decisions

- Reuse `config/bridge-chat` for the Bridge address and mate id (one owner for the address).
- The page prints before the lock section, as the spec's "first section"; its 5-second fetch is the one network call on the blocking start path.
- `ready` words: `can_receive`, `cannot_receive`, `unknown`, or null.
- `stop` really stops main (SIGTERM to the verified lock owner); passes never do.
- The keeper pins `PATH`, keeps main's recorded account, and passes one first prompt so the new session takes a first turn.

- Item 3 (built in session 2): the request lives in `bin/fm-bridge-chat.py start-page`, not a new shell library with curl, because that script already owns `config/bridge-chat`'s parser; one owner for the address. `bin/fm-session-start.sh` bounds the whole call to 5 seconds with `fm_run_timed`, and the Python per-read timeout is 10 seconds so the outer bound alone decides (a 5-second inner timeout raced it and gave an unstable reason).
- Item 3: the read-once line about the page is printed only when a page was printed, so a home with no Bridge prints no new text at all.
- Item 3: in Claude pointer mode a digest holding the page always goes to the report file, even when it would fit the hook output, so the page is never in the hook's printed output.
- Item 3: `state/start-page.json` keeps `began_at` across a compaction by the same lock owner; a startup, new, clear, or unnamed source starts a new conversation.
- Item 3: on non-Claude primaries a compact re-emit prints the page whole too (at most 6,000 characters by contract); this can push a compact re-emit past 10,000 characters on those harnesses.

- Item 4 (built in session 3): the mate id comes from a new read-only `bin/fm-bridge-chat.py lead`, so `config/bridge-chat` keeps one parser.
- Item 4: the keeper opens main's tab with `rex window new ... --shell none -- /usr/bin/env PATH=<install PATH> FM_HOME=<home> [CLAUDE_CONFIG_DIR=<recorded account>] bin/fm-claude-main.sh '<first prompt>'`, so the window closes when Claude exits and a closed window reads as a failed start; it never types into a tab.
- Item 4: a lock whose recorded pid is now a live process that is not a harness (pid reuse after a reboot) reads as no live owner, so main is started; a lock that cannot be classified at all is left alone and reads as `not-listening`.
- Item 4: a block labeled as main holding anything other than a bare shell (or unreadable) stops the start, with `down` and the reason, rather than risk a second main.
- Item 4: a stop on purpose clears the last success, so it never counts as a short start.
- Item 4: a start that cannot open a window counts as a failed start; Rex's server failing to start does not count (no main was launched), and the keeper simply tries again next pass with `down` and the reason.

## Open questions for the build

- Answered in session 3: `rex server start` is not reachable through the test's safety guard, so D6 puts a small wrapper in front of the guard that restarts the test's own private server on that one call.
- Answered in session 3: the stand-in `claude` (a bash script whose interpreter is a symlink named `claude`, so `ps` names it claude) runs the real session start and then touches `state/.last-watcher-beat` every second; `ready` resolves its supervision model from the lock holder (claude, autoarm), so a fresh beacon gives `can_receive`.

## Item 3 checks (session 2)

- `bash tests/fm-session-start-page.test.sh`: 5 of 5 ok (D5).
- `bash tests/fm-bridge-chat.test.sh`: 22 ok. `bash tests/fm-sessionstart-nudge.test.sh`: 25 ok.
- `bash tests/fm-session-start.test.sh`: first run stopped at `concurrent session-lock acquisition produced 2 winners`, a test of `bin/fm-lock.sh` alone, which this change does not touch (a timing failure on the busy Mac); run again alone: 71 of 71 ok, rc 0.
- `shellcheck -x` on the changed scripts: clean.
- `bin/fm-doc-audience-check.sh` reports only `unclassified: PROGRESS.md`, which goes before the merge.

## Item 4 checks (session 3)

- `FM_TEST_RIPPLEZ=<private ripplez clone> bash tests/fm-main-keeper.test.sh`: 12 of 12 ok (D6), including every written status file through ripplez `plane/work/mate_status.py` `read_file` in a private clone (working, down, not-listening, stopped, starting).
- `shellcheck -x bin/fm-main-keeper.sh tests/fm-main-keeper.test.sh`: clean.
- `bin/fm-doc-audience-check.sh` reports only `unclassified: PROGRESS.md`, which goes before the merge.
- Run by name: `tests/fm-backend-rex.test.sh` 42 ok; `tests/fm-bridge-chat.test.sh` 22 ok; `tests/fm-claude-main.test.sh` 4 ok; `tests/fm-supervisor-clear.test.sh` 19 ok.
- `tests/fm-test-run.test.sh` (the change there is one family line, checked with `bin/fm-test-run.sh --list --family rex`): 28 ok and none failing when its 10-minute timeout stopped it; it is a 92-case suite, left to CI.

## Last good commit

Item 3: e52c6fdb "Start page first in every fresh start's digest", with its notes in the commit after it.

Item 4: 0d864843 "Main keeper: start main again when it is gone, and write the Bridge status file", with its notes in the commit after it.

## Review round 1 checks (session 4)

- `FM_TEST_RIPPLEZ=<private ripplez clone> bash tests/fm-main-keeper.test.sh`: 20 of 20 ok in 313s, every written status file through ripplez `mate_status.read_file`.
- `bash tests/fm-session-start-page.test.sh`: 4 of 4 ok. The budget check fails on the previous digest code ("a hanging Bridge spent the digest's budget"); the new keeper tests for R1.1, R1.2, and R1.3 each fail on the previous keeper.
- Run by name: `tests/fm-session-start.test.sh` 71 ok; `tests/fm-sessionstart-nudge.test.sh` 25 ok; `tests/fm-bridge-chat.test.sh` 22 ok; `tests/fm-watcher-lock.test.sh` 72 ok; `tests/fm-session-lock-ancestry.test.sh` 34 ok; `tests/fm-session-lock-windows-consumers.test.sh` 4 ok; `tests/fm-claude-main.test.sh` 4 ok.
- `tests/fm-session-lock-ps-denied.test.sh`: 22 ok, 1 failing (`control-byte routes disagree`, a ps rendering check); it fails the same way with this branch's lock change taken out, so it is not this change.
- `shellcheck -x` on every changed script: clean. `bin/fm-doc-audience-check.sh`: only `unclassified: PROGRESS.md`.

Last good commit: the commit that adds this section.

## Review round 2 checks (session 5)

- `FM_TEST_RIPPLEZ=<private ripplez clone> bash tests/fm-main-keeper.test.sh`: 25 of 25 ok, rc 0, every written status file through ripplez `mate_status.read_file`. New cases: an empty process view is no proof (R2.2); the restored shell is read under the claim lock, and a lost start is closed only while the other owner still holds (R2.3); the pass lock names the pass, so killing the outer tick lets no second pass in (R2.4); the claim lock is held only seconds around a hanging launch (R2.10); a lost launch answer is found by its label, and no window is asked for without its record (R2.11); torn failure rows do not count (R2.6); the conversation record must be the same process (R2.8); install and unload with an unreadable or stuck launchctl (R2.9).
- `bash tests/fm-session-lock-ancestry.test.sh`: 35 ok, rc 0, including the new incarnation case (R2.1, R2.5).
- `bash tests/fm-session-start-page.test.sh`: 5 of 5 ok, including a read-check word printed only once recorded (R2.7).
- Run by name: `fm-session-start` 71 ok; `fm-sessionstart-nudge` 25 ok; `fm-backend-rex` 42 ok (the Rex test guard now allows `window rename` in test sessions); `fm-bridge-chat` 22 ok; `fm-claude-main` 4 ok; `fm-watcher-lock` 72 ok; `fm-session-lock-windows-consumers` 4 ok.
- `tests/fm-session-lock-ps-denied.test.sh`: 22 ok, 1 failing (`control-byte routes disagree`), the same ps rendering failure as round 1, which fails without this branch's change too.
- `shellcheck -x` on every changed script: clean.
- Main had no new commits to take in.

Last good commit: the commit that adds this section.

## Review round 2 fix check

- [x] F2.1. Session lock owner: a sidecar with the live pid and a garbage start value must read as indeterminate, not reclaimable
- [x] F2.10. Keeper fence: bound the fence and the Rex call watchdog by a clock that cannot step backward
- [x] F2.11. Keeper launch: a failed post-launch pending write must not rename away the label that recovers the window

## Review round 2 fix check: checks (session 6)

- F2.1: `bash tests/fm-session-lock-ancestry.test.sh`: 35 ok, rc 0. The incarnation case now also writes the live pid with start values `garbage`, `x`, `0`, a Linux-shaped `proc-starttime=12` on a ps-shaped host, a truncated date, and a date with trailing text: each reads `held blocks`, and `fm-lock.sh` refuses to take the lock on a garbage value. A start value is compared only when it is a well-formed start time of the same shape as the one read now.
- F2.10: `bash tests/fm-timeout-lib.test.sh`: 33 ok, rc 0. New case: under a Perl wall clock that steps backward, `fm_exec_timed 1 1 sleep 30` ends at its bound; on the previous library it ran the full 30 seconds. The keeper's fence hold is measured on the monotonic clock too, and no fenced call is made when that clock cannot be read.
- F2.10 and F2.11: `FM_TEST_RIPPLEZ=<private ripplez clone> bash tests/fm-main-keeper.test.sh`: 27 ok, rc 0, every status file through the Bridge's reader. New cases: the claim lock is let go within its bound around a hanging launch under a backward wall clock (held 30 seconds with the previous keeper and library); a launch record that cannot be written after Rex answers leaves the window with its launch label, the next pass finds it, and there is one start and one window (the previous keeper renamed it away).
- `shellcheck -x` on every changed file: clean.
- Main had no new commits to take in.
- Run by name: `tests/fm-session-start.test.sh` 71 ok, rc 0; `tests/fm-pi-bash-timeout.test.sh` 1 ok, rc 0.

Last good commit: the commit that adds this section.

## Review round 2 fix check, second time

- [x] F3.1. Session lock: a live lock is taken only when both start times parse as real dates (or both as whole-number ticks), are of the same kind, and differ
- [x] F3.2. Keeper claim: nothing unbounded runs under the claim on the lock
- [ ] F3.3. Keeper lost launch: "no such window" only from a clean, parsed Rex list without the label; any other reply is "not known"
