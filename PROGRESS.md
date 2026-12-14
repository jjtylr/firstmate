# Progress: a new version reaches one mate first (run A)

Spec: https://github.com/jjtylr/ripplez/issues/767 (run A, in jjtylr/firstmate: Done-when items 1 and 2).
Item 3 is run B, built by the second mate rz in ripplez; nothing here changes ripplez.
The pull request says `Part of jjtylr/ripplez#767`.
Delivery: direct-PR to jjtylr/firstmate main from `fm/767-one-mate-first`.

## Done when

- [x] 1. Each home says whether its mate is up
- [x] 2. One command gives one home one exact version, and nothing else moves it

## Checked before building

The brief asked the planning session to check two paths before any building.
Both can work as the spec says; what each needs is below and in item 2's plan.

### The remote mate bliss (`pass`)

- Today `fm-update.sh` reaches bliss through `fm-on.sh bliss fm-remote-secondmate-control.sh update bliss` (`bin/fm-update.sh` registry loop).
  On the host, `cmd_update` runs the host code root's own `fm-update.sh` with `FM_HOME` set to that code root, so it reads the code root's `config/self-update-source`, then `cmd_sync` moves the home to the code root's new HEAD and prints `synced: <commit> ...` or `current: <commit>`.
- **The first pass, from a host copy older than this build, works through that same `update`.**
  Main has put `origin live` in bliss's code root, so once `pass` has moved `live` to the commit, the old host's `fm-update.sh` fast-forwards its code root to exactly that commit and `cmd_sync` follows it.
  `pass` then checks that the printed commit is the one it asked for, and reports a mismatch instead of recording it.
  Limit: the old host only fast-forwards, so a first pass that would move bliss back is refused by the host; `pass` reports that and records nothing.
- **The second pass cannot use `update`**, because after this build the host's own `fm-update.sh` moves nothing (item 2), so the old `cmd_update` would fail its "updated or already current" check.
  This build adds a host verb `fm-remote-secondmate-control.sh give-version <id> <commit>`: it imports the exact commit (from the code root's origin, then the home's origin), moves the code root to it (clean tracked files required; forward or back, the same move rule as a local home), then moves the home to it with the same move rule, and prints `given: <commit>`.
  `pass` tries `give-version` first; a host that answers `unknown command: give-version` is an older copy and gets the `update` path above.
- The remote launch's sync in `bin/fm-spawn.sh` and the startup sweep in `bin/fm-bootstrap.sh` both call the host's `sync <id> <parent-commit>`; with a version record in main's home they no longer call it (item 2, "nothing else moves a home").
  The host-side `sync` and `update` verbs stay as they are, so an older parent still works against a newer host.
- bliss has no status job (showing bliss's state is out of scope), so `pass` restarts bliss with today's restart (`fm-secondmate-restart.sh`, remote path through `fm-remote-secondmate-relaunch.sh`) and takes that restart's own proof of a running agent as the finish, not a `can_receive` reading.

### Armed watches after a move (`fm-procevent-when.sh rebind-all`)

- `rebind-all` re-hashes each registered watch's action against its current bytes, under the watch's source lock, and leaves alone a watch whose action lives outside the home's checkout.
  Run right after a move, with the home's own copy (`FM_HOME=<home> FM_ROOT_OVERRIDE=<home> <home>/bin/fm-procevent-when.sh rebind-all`), it keeps every watch that did not come due during the move, forward or back, because the older version's copy has the same verb.
- **It is not enough on its own for a watch that comes due during the move.**
  Between the checkout changing `bin/` and the rebind, a watch whose condition holds reloads its binding, finds the action's bytes changed, and ends with a `rejected` outcome without running the action (`cmd_run`, before the fired marker is claimed).
  The watch is then gone, though its action never ran.
- So `give` also snapshots every armed watch (`state/when/when-*.spec`) before it moves, and after the rebind compares: a snapshotted watch that is still registered is fine; one that ended `rejected` for the binding during the move, with no fired marker, is armed again from the snapshot (same condition, action and options, with its deadline counted from the original arming) through the home's own `fm-procevent-when.sh arm`; one that cannot be armed again (its action is missing in the new version, the arm refuses) is handed to the mate as a note through the home's own `fm-inbox.sh note`, naming the watch, its condition and its action.
  This is an addition the spec's outcome needs, not a departure from it.

## Plan

### 1. Each home says whether its mate is up

Risk: concurrency (it runs every minute beside the session, the watcher and deliveries, and must never block or race them).

**What it is.** A new script, `bin/fm-mate-status.sh`, run by a LaunchAgent in each local home every 60 seconds.
It writes the home's `state/bridge-status.json` to ripplez's `docs/BOARDS.md` "The status file" (version 1; every field always written, null where it has no value) and keeps a two-day log of its readings for item 2.

**Commands** (exact flags go in the script header and `--help`):

- `tick`: one pass, what launchd runs; runs in the home named by `FM_HOME`.
- `install <home> [--dir <plist-dir>]`: writes `<plist-dir>/com.firstmate.<mate>.status.plist` (default `~/Library/LaunchAgents`) running `<home>/bin/fm-mate-status.sh tick` with `FM_HOME=<home>` every 60 seconds and at load, its output in `<home>/state/mate-status/launchd.log`, then loads it with `launchctl bootstrap gui/<uid>`.
  It runs the home's own copy of the script, so a version given to that home brings its own status job with it.
- `remove <home> [--dir <plist-dir>]`: boots the job out, proves it is unloaded, removes the plist and the home's `state/bridge-status.json`; the readings log stays (it is a record, and nothing reads it once the job is gone).
  A failed bootout, a job still loaded, or an unreadable state is an error and keeps the plist.
- `show <home> [--dir <plist-dir>]`: prints the last reading (state, reason, since, session, commit, time), the plist's path and the program path the job runs, and whether launchd has it loaded.
- `look <home>`: one reading computed and printed, nothing written; item 2's `give` uses it from its own clone so a broken status job in the new version cannot fool it.
- Test seams, as PR 86's: `--dir` for the plist folder and `FM_MATE_STATUS_LAUNCHCTL` for the launchctl to run.
  A test's mate id comes from its scratch home, so its label is a scratch label too.

**One pass.**

- Locks to avoid (it takes none of them): the session lock `state/.lock` and its claim lock `state/.lock.acquire` (and `.steal`), `state/.fm-lease-command.lock`, `state/.claude-autoarm.lock`, the watcher's `state/.watch.lock`, `state/.wake-queue.lock`, `state/.control-<id>.lock`, `state/.pr-poll-publish-<id>.lock`, `state/.secondmate-liveness-<id>.lock`, `state/.secondmate-relaunch.lock`, the away locks (`.supervise-daemon.lock`, `.afk-launch.lock`, `.cursor-park-owner.lock`, `.afk-contract.lock`), `state/inbox/.replies.lock`, and the Bridge sink's `state/bridge-chat/*.lock`.
  `fm-inbox.sh ready` takes no lock (its header and code agree); its only possible write is creating a missing `state/`, so the pass checks `state/` exists first.
- Its own lock `state/mate-status/.lock` (a `mkdir` lock holding pid and process start time; a live holder makes a second pass exit 0 at once; a holder that is gone is taken over).
- One deadline of 30 seconds for the whole pass: `tick` runs the pass under `fm_exec_timed` (`bin/fm-timeout-lib.sh`), which runs it in its own process group and ends that group, so everything it started ends with it.
- It only looks: it never starts, stops, signals or types into anything, opens no window, and never takes the session lock, its claim lock (`state/.lock.acquire`) or any lock the watcher or a delivery takes (the exact list is under "Locks to avoid" below).
- `mate` is the home's roster id: the id in a second mate's `.fm-secondmate-home` marker (`bin/fm-home-seed.sh`), or `main` for a home with no marker (`bin/fm-roster.sh` reserves `main` for main).
  This differs from PR 86, which read `lead=` from `config/bridge-chat`; the marker is present in every seeded home, while `config/bridge-chat` is optional.
- The owner: `fm_session_lock_inspect` (`bin/fm-session-lock-lib.sh`, read-only) gives alive, gone or unclear, the pid, and for a live owner its process start time (`fm_pid_start_time`).
- Readiness: `fm-inbox.sh ready` for the home, read for the same owner (`ready_for` from PR 86: an owner change between the two reads is read again once, and if it still differs nothing is believed).
- The owner is read again just before writing; if its pid or start time changed, the pass writes nothing and the next pass decides.
- States, counted with a small record `state/mate-status/seen` (`<session-key> <condition> <first-seen-epoch>`, where the session key is `pid:start` or `none`, and the condition is `no-session` or `not-ready`), so each clock runs from the first pass that saw that session in that condition:
  - `working`: a live owner and `ready` says `can_receive`.
  - `starting`: no session, or a live session that is not `can_receive`, for the first five minutes from the first pass that saw it.
    A live session still in its first turn stays `starting` for up to 30 minutes: "in its first turn" is the same signal the long-turn allowance reads (`fm_autoarm_midturn_healthy`, `bin/fm-wake-lib.sh`), that no wake is yet recorded for this session's pid: the autoarm ledger `state/.claude-autoarm-epoch` (read with `fm_autoarm_ledger_read`) has no `session_pid` equal to the lock's pid.
    A home whose harness writes no such ledger therefore counts every session as in its first turn for those 30 minutes, which only delays `not-listening`, never shows a live session as `down`.
    So a restart or a `/clear` never shows as down.
  - After those windows: `down` (no live owner) or `not-listening` (a live owner that is not `can_receive`, or an owner that could not be identified).
  - `stopped` is never written.
- Away mode is not a fault: with away or quiet mode recorded (`ready`'s `posture` is `away` or `quiet`, the same `state/.afk` and `state/.afk-contract` records `fm_afk_mode` reads), a live session that `ready` calls unready reads `working`, and the log line carries `away=1` so item 2's `check` says *can't tell* for that time.
- The reason is for Josh:
  - main `down`: nothing starts it by itself, and the one line to type on X to start it (`cd <home> && bin/fm-claude-main.sh`, the same start PR 86's keeper ran).
  - a second mate `down`: main starts it again, but only while the watcher's own record says it is still trying; otherwise that it has stopped trying, and why.
    That record is in main's home, found through the mate's `.fm-secondmate-parent` (`parent_home=`): no `state/.secondmate-relaunch-bound-<id>` means the watcher is still trying (its attempts are in `state/.secondmate-relaunch-<id>`); that file present means it stopped, with when and the endpoint state it last read (`bin/fm-watch.sh`, the relaunch limit).
    Reading it is read-only and takes none of the liveness locks.
  - `not-listening`: PR 86's `not_listening_reason` words.
- `conversation`: null when no session; otherwise its four fields, each from today's records where they give it, else null:
  - `began_at`: the time `state/.lock-session` (the conversation id) was last written, counted only when `state/.main-presented-session` names the same lock pid and the same conversation id, so it belongs to this owner.
  - `read_page`: null; no record today says whether a start read the Bridge's start page whole.
  - `context_tokens` and `context_percent`: `bin/fm-context-size.sh` on the endpoint record main keeps for that mate (main's `state/<id>.meta` for a second mate; main's own endpoint record for main), read-only under its own three-second deadline; null when it says unknown.
  - All of them count only when the owner, read again after them, is the same pid and process start time (PR 86's `write_status` rule).
- `start.since` keeps the time the mate came into that state (PR 86's `since_for`, one file per mate under `state/mate-status/`).
- The file is written whole by a temporary file and a rename (PR 86's `write_status`), skipped when `state/` or the file is a link, and a read-only `state/` makes the pass write nothing and exit 0 with one line in its launchd log.
- The log: one line per pass in `state/mate-status/readings.log`: epoch, state, session key, the commit checked out (`git -C <home> rev-parse HEAD`, read-only), away flag; lines older than two days are dropped by a whole-file rewrite and rename, so a reader never sees half a line (PR 86's `valid_log` pattern).

**Reused from PR 86** (`origin/fm/649-keep-main`, `bin/fm-main-keeper.sh`): `write_status`, `lock_owner`, `ready_for`, `ready_json`, `ready_word`, `not_listening_reason`, `since_for`, the log rewrite, the LaunchAgent install, bootout and state reading, and their tests in `tests/fm-main-keeper.test.sh` (the stand-in session, the scratch LaunchAgent folder and fake `launchctl`, and the `FM_TEST_RIPPLEZ` check that runs ripplez's `mate_status.read_file` on each written file).
Nothing that starts, stops, fences or waits for main is taken.
`fm_session_lock_inspect` is already on main, so PR 86's lock-library changes are not needed.

**Decisions.**

- A script of its own rather than a mode of an existing one, because it must run alone every minute with nothing else loaded and a hard deadline.
- The job runs the home's own copy, as the spec says; item 2's `give` reads with its own clone's `look`, so a fault in the new copy is still seen.
- `remove` keeps the readings log: the home is otherwise as it is today, and no record is lost.

**Docs.** `docs/configuration.md` gets a "Mate status job" section (the operator contract: commands, files, states); `docs/scripts.md` gets the script; the script header owns the mechanics.

Test: `tests/fm-mate-status.test.sh` (D1), on scratch homes with a stand-in session process holding a scratch session lock, a stand-in `fm-inbox.sh ready`, a scratch LaunchAgent folder and fake `launchctl`: each state and its edges at five minutes; a session replaced in four; a first turn of 12 minutes, which stays `starting`, and one of 31, which does not; the lock gone at the first read and back at the second; a reused pid; `ready` hanging, failing and printing rubbish; a hung pass while a session takes its lock and a note is delivered; two passes at once; a read-only `state/`; install, show and remove.
For each written file, ripplez's `mate_status.read_file` (from `FM_TEST_RIPPLEZ`, read-only) returns the state meant.
Time is driven by an injectable clock (`FM_MATE_STATUS_NOW`) rather than waiting.
Evidence: the command and its output in the pull request.

### 2. One command gives one home one exact version, and nothing else moves it

Risk: data (it moves checkouts and writes the record every home's version rests on) and concurrency (two commands, a move beside the watcher, workers and deliveries).

**What it is.** A new script, `bin/fm-version.sh`, run from a clone of firstmate of its own outside every home, with main's home and code root named explicitly: `fm-version.sh --home <main-home> --root <main-code-root> <command> ...`.
It checks they belong together (the root is a firstmate checkout; the home is the root or a home whose records name it; neither is the command's own clone; the clone is inside no home or registered home) and refuses otherwise.
It calls only its own clone's helpers (`fm-secondmate-restart.sh`, `fm-spawn.sh`, `fm-mate-status.sh look`, `fm-on.sh`) with `FM_HOME=<main-home>` and `FM_ROOT_OVERRIDE=<main-code-root>`, never a home's copy, except the home's own `fm-procevent-when.sh` and `fm-inbox.sh` for that home's own watches and notes.

**The record.** One file in main's home, `state/versions.json`, written whole by a temporary file and a rename, before anything moves:

- for each home (main, each local second mate, bliss): its id, kind (main, local, remote), path, version, the version before, and every version it has run with when it started and stopped running it (for "a version a home ran before is always allowed" and "every home has run it for a day");
- the move under way, if any: home, from, to, the step reached, when it started, the command's pid and process start time, the `--anyway` reason if given, the session seen before the move, the workers live before the move, and the watch snapshot's folder;
- each `--anyway` reason, kept with the version it let through.

Two commands at once: a lock beside the record (`state/versions.lock`, pid and process start time); a live holder makes the second refuse; a holder that is gone means a killed command, and the next one takes over the lock and reads the move under way.

**Moving one checkout** (one function, used for every home and for bliss's code root on its host): refuse a changed tracked file (`git status --porcelain --untracked-files=no` not empty); make the commit present (a linked worktree already has it; a standalone clone imports it from main's root, as `FF_IMPORT_FROM` does); then a detached home moves with `git checkout --detach <commit>`, and a home on its default branch (main's) moves that branch with `git merge --ff-only` forward or `git reset --keep` back, but back only when the commit it leaves is reachable from a remote-tracking ref, so no commit is ever lost.
Gitignored operational folders are never touched.

**`give <mate> <commit> [--anyway "<reason>"]`**, as steps written to the record before each is taken:

1. Check: the mate is in main's registry (or is main); the commit is a full commit id present in main's root; the try-gate passes (below) or `--anyway` gives a reason; no other move is under way.
2. Snapshot: the session (from `look`), the live workers (the home's `state/*.meta` that are not second mates), the armed watches.
3. Move the checkout; then rebind and restore watches (see "Armed watches" above).
4. Restart the mate as today's update does, with the clone's `fm-secondmate-restart.sh` (its open work saved first).
   A mate that is down is moved, then started with the clone's ordinary secondmate recovery launch.
5. Confirm: poll `look` every 15 seconds until a session that is not the one from step 2 is `working` (`can_receive`) on the new commit.
   It waits while the reading is `starting`, so up to 30 minutes for a live session in its first turn.
   If it reads `down` or `not-listening`, go to 6.
6. Put back: move the checkout to the version it had, rebind and restore watches, start the mate on that, confirm the same way, and say so.
   If no mate comes up on the old version either, `give` writes the home's status file once through the clone's writer, under the status job's own lock, as `down` with a reason naming both versions, prints the same to main, and exits non-zero.
7. Finish: the record gets version, the version before and the version history; the move is cleared.

Main's home is moved the same way, but nothing restarts main's session: `give main` moves the checkout, prints that main must read its instructions again, records the step "waiting for main's answer", and then waits (bounded, 30 minutes) for main to answer a note that reached main through the Bridge (a note in main's inbox with a `bridge-` request id, written after the move, with a reply).
Main runs `give main` in the background so its own turn is free to answer.
No answer in time: the checkout goes back and `give` says so.
A version that changes how main is launched (`fm-claude-main.sh`, its flags or hook settings) says so in its pull request and takes effect at the next start by hand; `give main` prints a warning when the move changes `bin/fm-claude-main.sh` or the hook settings files.

**A killed command run again** reads the move under way and what is really checked out and running (HEAD, `look`), and goes on from there: HEAD still at "from" redoes the move; HEAD at "to" with a fresh working session finishes; HEAD at "to" without one confirms or puts back; a put-back under way finishes the put-back.
Whatever it cannot finish it prints as what is left.

**The try-gate.** Any mate but `rz` needs `check rz <commit>` to pass; main needs dpz and ui on the commit (record and HEAD) and each `working` now (`look`).
A version the home ran before is always allowed.
`--anyway "<reason>"` skips the gate for that one home and the reason is recorded.

**`check rz <commit>`**: passed, failed or can't tell, with why, from rz's readings log and records:

- Passed: one hour of `working` readings in one session on that commit, with no gap over five minutes; in that hour a note main sent through the Bridge answered (a handled `bridge-` note in rz's inbox with a reply in that hour), a worker started and finished (a task in rz's home whose launch and `done:` both fall in the hour), and each worker live before the move still there or finished.
- A new session starts the hour again; `starting` never counts.
- `down` or `not-listening` on that commit: failed.
- A gap in the readings, away mode, a spent usage allowance, or no worker started and finished: can't tell, never passed.
  Where no build is due, main asks `rz` for one small read-only job; `check` names that as the next step when the only thing missing is a worker.

**`back <mate>`** is `give` with the version before from the record (it ran there, so the gate always allows it).
**`status`** prints each home's version, the one before, the move under way and the last `check` for each version, read-only, and runs from any copy.

**`pass <commit>`**: refuses unless every local home (main and each local second mate) runs the commit (record and HEAD); moves `live` with `git push origin <commit>:refs/heads/live` from the clone (no force, so `live` only moves forward); then gives bliss that exact commit, its code root and its home (see "The remote mate bliss" above), restarts it, and records it.
The command's own clone is not moved by `pass`.

**The command's own clone** moves only by `fm-version.sh advance-self <commit>`, which refuses unless every local home's record shows it ran that commit for at least a day; `status` says whether the clone is on such a version.
The first run, with no record yet, is the one exception, since no home has run anything under the record.

**Nothing else moves a home.** With `state/versions.json` present in main's home:

- `fm-update.sh` moves nothing (main, local second mates or bliss) and prints `fm-version.sh status`; its restart and nudge lines say none.
- The startup sweep in `fm-bootstrap.sh`, the sync before a local or remote launch and relaunch in `fm-spawn.sh`, and the liveness recovery leave every home at its version: not moved, no divergence record, no reset; each prints that the home is held at its recorded version.
- `fm-fleet-sync.sh` leaves a home at its version: the gate is in the script itself, refusing to fast-forward or re-attach a path that is main's home, main's code root, or any home in the record, and printing that it is held.
  That holds every caller: the cleanup of a firstmate build (`fm-teardown.sh:4448`), the refresh after a merged pull request (`AGENTS.md`, section 8), and the start sweep's `projects/` pass.
- The host verbs `sync` and `update` are no longer called for bliss by a parent that has the record.
- The gate is one small library, `bin/fm-version-lib.sh` (`fm_version_record_present`, `fm_version_holds_path`), sourced by `fm-ff-lib.sh` (`process_secondmate`, which covers the start sweep and the update's local mates), `fm-spawn.sh` (the local sync at `:4705` and the remote sync at `:1710`), `fm-bootstrap.sh` (the remote sync at `:680`), `fm-update.sh`, `fm-fleet-sync.sh` and `fm-merge-local.sh`, so the rule has one owner.
- Without the record (a home that has never used `fm-version.sh`, such as any other firstmate user's), everything behaves exactly as today; a record that is present but unreadable refuses every move rather than falling back.
- The exact call sites are under "Paths that move a firstmate checkout" below.
- `fm-merge-local.sh` refuses to land into a home that has a recorded version (main's home, main's code root, or any home in the record), before anything moves, and says to use `fm-version.sh give` instead (the architect's answer, now in item 2).
  The check runs before the clean-tree check and the two-tree checkout, through `fm_version_holds_path`, so a refused landing moves nothing.
- The list of every script that can move a firstmate checkout, posted on the spec issue, is the list to hold (below, under "Paths that move a firstmate checkout").

**It works when the new version is the fault**: the clone runs only its own helpers, reads the mate with its own `look`, and puts the home back with its own move function.

**`AGENTS.md`** gets one rule under "How we work", with its reason: a version leaves the home's records readable by the version before it, always; a change that cannot do that is not given by this command, it gets a spec and a rollout of its own.

**Docs.** `docs/configuration.md` gets a "Versions (state/versions.json)" section (the operator contract) and its self-update-source section notes that the record replaces it once present; `bin/fm-update.sh`'s header and `.agents/skills/updatefirstmate/SKILL.md` say the new steps (`status`, then `give rz`, `check rz`, `give` each in turn, `pass`); `docs/scripts.md` gets the script.

**Build order inside this item** (so a session that runs out can resume from the last commit; each step is committed with its tests passing):

1. The record, the lock, the move function, `status`, and `give`/`back` for a local second mate with confirm and put-back.
2. Kill-and-rerun at each step.
3. Watches: snapshot, rebind, re-arm, note.
4. `check` and the try-gate, `--anyway`.
5. Main's home.
6. Nothing else moves a home: `fm-version-lib.sh` and its callers in `fm-ff-lib.sh`, `fm-update.sh`, `fm-bootstrap.sh`, `fm-spawn.sh` (which carries the liveness recovery and a relaunch), `fm-fleet-sync.sh` and `fm-merge-local.sh` (its refusal), and the `tests/fm-update.test.sh` changes.
7. `pass`, the host verb `give-version`, and the old-copy fallback.
8. `advance-self`, `AGENTS.md`, docs and the skill.

Test: `tests/fm-version.test.sh` (D2), on scratch clones laid out as on X (main's checkout cloned from a stand-in GitHub bare repository, the mates' homes linked worktrees of main's, bliss a standalone clone reached through a fake `ssh` via `FM_SSH_BIN`), with stand-in mates (scratch session-lock holders, stand-in `fm-inbox.sh ready`, a stand-in relaunch) and a worker in each: `give rz` moves only `rz`; every other path run during the trial and after a `back` (update, startup sweep, relaunch, liveness recovery) leaves it there; each reason `check` can fail or not tell, alone; a firstmate build cleaned up while main's home is behind `origin/main`, which stays there (through `fm-teardown.sh`'s call of `fm-fleet-sync.sh`, and through `fm-fleet-sync.sh` named directly as after a merged pull request); a local-only landing into a home with a recorded version, refused by `fm-merge-local.sh` with nothing moved (branch, HEAD and working tree the same before and after) and a message naming `give`; dpz and main refused before their time; `give` killed at each step and run again; a new version whose mate never comes up, which ends with the old one running; one whose first turn lasts 12 minutes, which is not put back; a mate that crashes and comes back every few minutes, which never passes; a watch coming due during a `give` and a `back`; two passes to a stand-in for bliss, the first from an old copy (a clone at `a36a387b`, before this build); `back` with the mate killed, with a broken new version, and with a queued note and a worker's record written by the new version, which the old one then handles; a changed tracked file refuses.
`tests/fm-update.test.sh` changes only where the update now moves nothing.
Time is driven by injectable clocks and short test bounds rather than real waiting.
Evidence: the command and its output in the pull request.

## Paths that move a firstmate checkout

Read from `a36a387b`, none of them run; posted on the spec issue: https://github.com/jjtylr/ripplez/issues/767#issuecomment-7681554785

Item 2 must cover these (each ends in `ff_target`, `bin/fm-ff-lib.sh:503` and `:473`, except where named):

- `bin/fm-update.sh:166`, `:173` (main's home), `:271`, `:331` (local mates), `:291` (bliss through the host's `update`, `bin/fm-remote-secondmate-control.sh:517` and `:498`).
- `bin/fm-bootstrap.sh:539` (local mates at main's start) and `:680` (bliss, host `sync`).
- `bin/fm-spawn.sh:4705` (a local mate before its launch: a relaunch through `fm-control.sh:1634`, which `fm-secondmate-restart.sh:323`, `fm-alert-wake.sh:82` and `fm-approval-failover.sh:91` call; the liveness recovery through `fm-secondmate-liveness-lib.sh:379`/`:381`, which `fm-watch.sh:1288`, `fm-bootstrap.sh:836` and `fm-secondmate-restart.sh:275` call).
- `bin/fm-spawn.sh:1710` (bliss before its launch, host `sync`).
- `bin/fm-fleet-sync.sh:319` (`merge --ff-only`) and `:498` (`checkout <default>`), reached from `fm-teardown.sh:4448`, from firstmate after a merged pull request, and from `fm-bootstrap.sh:376`.

- `bin/fm-merge-local.sh:211`-`212` (`read-tree -m -u` and `update-ref`), landing a local-only firstmate build into main's home: refused when the home has a recorded version (added to the spec on the architect's answer).

Only a worker's copy, another project's clone, or a scratch copy (no change): `fm-spawn.sh:5521`, `fm-teardown.sh:4194` and `:4213`, `fm-climb-lib.sh:1292`-`1293`, `:1362`, `:1457`, `fm-live-lab.sh:555`, and `fm-home-seed.sh`/`fm-remote-home-provision.sh`, which create new homes.
A remote restart moves nothing (`fm-remote-secondmate-control.sh:307`, `:364` set `FM_SKIP_SECONDMATE_SYNC=1`).

An old script reaching a home ahead of its target (main's installed scripts while `rz` is ahead, in the rehearsal) records a divergence and leaves it; the one exception is a newer version whose tree is the same as the target's, which `ff_target`'s `reset --keep` moves back, harmlessly, since the bytes are the same.

## Notes

### Judgment calls

- The version record gates "nothing else moves a home" by its presence in main's home; without it firstmate behaves as today, because firstmate is a shared template and other users have no record.
- `remove` keeps the status job's readings log.
- bliss's move is finished on the restart's own proof of a running agent, since bliss has no status job.
- `pass` moves `live` without force, so it only moves forward.
- `give main` waits for main's answer to a Bridge note in the background rather than in main's own turn.
- The mate id comes from the home's `.fm-secondmate-home` marker, or `main`, not from `config/bridge-chat`, since the marker is in every seeded home.
- `conversation.read_page` is written null: no record today says whether a start read the page whole.
- The fleet-sync gate sits in `fm-fleet-sync.sh` itself, so every caller is held, not only the cleanup.
- `fm-merge-local.sh`'s refusal applies to any home in the record, not only main's, since any of them can be a task's project path.

### Decisions answered

- **`fm-merge-local.sh` and main's home:** the architect chose option (a), refuse to land into a home with a recorded version and say to use `give`; it is now in item 2 and D2 on the issue, and in the plan above.

### Item 1, as built (session 2)

Built: `bin/fm-mate-status.sh` (`tick`, `look`, `install`, `remove`, `show`), `tests/fm-mate-status.test.sh` (D1, 16 cases), `docs/configuration.md` "Mate status job", and a row in `docs/scripts.md`.
Check: `FM_TEST_RIPPLEZ=<ripplez checkout> bash tests/fm-mate-status.test.sh` passes all 16, and ripplez's `mate_status.read_file` read 37 written files with the state meant.
Two deliberate breaks were caught: the five-minute edge moved to 301 seconds, and the first-turn limit moved to 1900 seconds.
No existing script was changed, so no other suite's behavior moved; `tests/fm-inbox.test.sh` still passes.

Decisions, each with its reason:

- A session seen `working` that stops being `can_receive` reads `not-listening` at once, not five more minutes of `starting`.
  `starting` names a session coming up, and the Bridge already waits ten minutes before a not-listening row reaches the Inbox, so a short lapse raises no row.
  The first-five-minutes and first-turn windows apply only to a session not yet seen working.
- A `ready` that hangs, fails or prints something that is not its JSON counts as not read: `ready` is null, and after the windows the mate is `not-listening` with a reason saying ready could not be read.
  Only a `ready` whose own lock read names another pid, twice, means the owner changed, and then the pass writes nothing.
- `ready` runs under its own 8-second bound and `fm-context-size.sh` under 5 seconds, both inside the 30-second pass deadline (28 seconds, then TERM to the group and KILL two seconds later).
  Every bounded step runs through `fm_exec_timed` in the pass's own process group, so the pass deadline also ends it.
- A live harness whose process start time cannot be read counts as an owner that cannot be identified, so its readings are never tied to a later process reusing its pid.
- Away and quiet mode count only for a live session that `ready` calls unready: it reads `working` and the log says `away=1`.
- The readings log line has six tab-separated fields: `<epoch> <state> <session> <commit> away=<0|1> ready=<word|->`, where the session is `none`, `pid/<pid>/<start time>` or `unclear/<pid>`.
  Item 2's `check` reads it.
- `look <home>` prints `key=value` lines (`mate`, `state`, `reason`, `since`, `ready`, `session`, `commit`, `away`, `owner_changed`) and writes nothing; item 2's `give` runs it from its own clone.
- `remove` keeps everything under `state/mate-status/` (the readings log and the clocks) and removes only the plist and `state/bridge-status.json`.
- The test-only clock `FM_MATE_STATUS_NOW` and deadline `FM_MATE_STATUS_PASS_SECONDS` are read only under `FM_TEST_SEAM=1`, so neither can leak into a live job.
- The tests run the real `fm-inbox.sh ready` against a stand-in session (a process named claude), with a wrapper only for the hang, fail, rubbish, other-owner and take-the-lock cases.

### Item 2, as built (sessions 3 and 4)

Session 3 built the command, the record, `give`, `back`, `resume` and the watches, and was moved to another account part-way; session 4 finished the item.

Built:

- `bin/fm-version.sh` (the command; its header owns the operator contract) in front of `bin/fm-version.py` (the implementation): `init`, `status`, `give`, `back`, `resume`, `check`, `pass`, `advance-self`, and an internal `_move` that a remote host's `give-version` uses so the move rule has one owner.
- `bin/fm-version-lib.sh`, the one owner of "nothing else moves a home", used by `fm-ff-lib.sh` (`ff_target`, so the start sweep, a launch, a relaunch and the liveness recovery), `fm-update.sh`, `fm-bootstrap.sh` and `fm-spawn.sh` (the remote syncs), `fm-fleet-sync.sh` (so a firstmate build's cleanup and the refresh after a merged pull request) and `fm-merge-local.sh` (refuses, naming `give`).
- `fm-remote-secondmate-control.sh give-version <id> <commit>`: moves the host's code root, then the home, to the exact commit and prints `given: <commit>`.
- `AGENTS.md` gets the rule that a version leaves the home's records readable by the version before it; `docs/configuration.md` gets "Versions (state/versions.json)"; `docs/scripts.md` gets the row; `/updatefirstmate` says the new steps.

Check: `tests/fm-version.test.sh` (D2, 17 named cases; run one with `FM_VERSION_TESTS=<name>`), and `tests/fm-update.test.sh` with one new case (T0, the update moves nothing with a record).
`tests/fm-version.test.sh` passes all 17 in 299 seconds; `bin/fm-lint.sh` on the 13 changed scripts is clean.
The suites of the scripts the change touches pass unchanged: `fm-update` (20), `fm-fleet-sync` (32), `fm-merge-local` (11), `fm-secondmate-sync` (33), `fm-bootstrap` (43) and `fm-secondmate-liveness` (29).
`fm-remote-secondmate-lifecycle-e2e` passes 22 cases and then fails "fleet snapshot projects mixed local and remote structured state" on a timeout ("structured home ledger collection timed out"), in the fleet snapshot, which this change does not touch; whether it fails on the base commit too is in the pull request.

Decisions, each with its reason:

- The command is a thin `bin/fm-version.sh` in front of `bin/fm-version.py`: the record is JSON and the move is a small state machine, which Python keeps short and testable; `bin/` already holds Python helpers.
- The hold sits in `ff_target` itself, so every caller that fast-forwards a second mate's home is held by one check, and in `fm-fleet-sync.sh`'s `sync_project`, so every caller of the refresh is held, not only the cleanup.
- `pass` pushes `live` from main's code root, not from the command's clone: that is the remote that holds `live` in production, and in a test it is the scratch stand-in, so no test can reach the real repository.
- A home that is no git checkout is accepted beside its code root (as `tests/fm-update.test.sh` lays one out); once the record exists, the code root given must be the one it names, so a wrong pairing still refuses.
- The try-gate for main asks for every local second mate on the commit and working, a superset of the spec's dpz and ui.
- `check` uses the latest run of working readings that lasts an hour, and asks for the note, the worker and the allowance inside that run; it reads workers from the home's fleet ledger and its status logs, and a spent allowance from ledger lines naming a usage limit, allowance or rate limit.
- A watch whose fire was refused during the move is armed again as `<name>-again`, because `arm` refuses while the refused fire's captured result is unhandled; a watch whose action is gone from the new version stays registered and is handed to the mate as a note, not retired.
- A firstmate build's cleanup is tested through `fm-fleet-sync.sh` named directly with main's home, the exact call `fm-teardown.sh` makes; a whole teardown needs a live worker record and adds nothing the hold depends on.
- The bootstrap sweep and a launch's local sync are tested through `ff_target` and `process_secondmate`, the functions both call, rather than through a whole session start or spawn.

Tried and failed: building every test fleet from the whole repository took minutes per fleet; the fleets are now built from snapshots of `bin/`, `.gitignore` and `AGENTS.md` (the old copy from `a36a387b`, the new from this build).
A stand-in Bridge answer written on a timer raced `give main` and was fixed to wait for the record's `waiting-for-main` step.

Left for main, as the spec says, and not run here: every step of "How it goes live".
`PROGRESS.md` itself is reported unclassified by `bin/fm-doc-audience-check.sh`; it is this build's notes file, which firstmate reads at the branch tip.

### Last good commit

Item 1: `cba75862`; item 2: the commit that ticks it in this file, on `fm/767-one-mate-first`.
