# Claude limits rule - build notes

Spec: jjtylr/ripplez#1268, "Firstmate: share the rule for low build accounts".
Branch: `fm/ripplez-1268-allowance-rule`.
Delivery: direct-PR to jjtylr/firstmate, one PR whose body says `Closes jjtylr/ripplez#1268`.
Proof and scratch output go to `/Users/josh/code/jeeves/data/ripplez-1268-allowance-rule/`, never into the worktree.
Build shape: session by session. Session 1 planned; sessions 2-4 each build one item, in order 1, 2, 3.

## What exists today (traced in session 1)

- The Claude limits gate is `bin/fm-claude-limits.sh tick` (the only writer of `state/claude-limits.json`, run by the watcher about once a minute) plus the pure reader `bin/fm-claude-limits-lib.sh`.
  The line is the environment variable `FM_CLAUDE_LIMITS_LINE` (default 15), read separately by every process that sources the lib.
- Readers of the gate: `bin/fm-spawn.sh` (fresh Claude ship or scout, exit 75), `bin/fm-control.sh relaunch` (refuses before stopping the worker), `bin/fm-session-runner-lib.sh` `_fm_sr_limits_low` (limits-wait at a session boundary), and `bin/fm-holds-refresh.sh` (display-only `limits` hold entries).
  All of them call `fm_claude_limits_gate`, which trusts the `state` the tick wrote; the file does not record which line it was decided under.
- The picked account (a Bridge `account` move on a spec) goes through `bin/fm-moves.sh` `account_low` -> `fm_claude_limits_account_low`, which compares that account's stored reading against the reader's own `FM_CLAUDE_LIMITS_LINE`, and checks only the file's `checked_at` (2 hours), not the reading's age (30 minutes in the decision).
  `fm-moves.sh launch` (called by every spawn and relaunch of a spec's worker) exits 75 and `fm-moves.sh floor` (called by the session runner) prints account-wait; both wake main once per account and reset with `check: account-low`, which leads to a card.
- So two thresholds exist today: the tick's process environment decides the fleet gate, and whichever process runs `fm-moves.sh` decides the picked-account floor.
  A process that does not inherit the hand-set line uses 15, which is how a picked account at 8% held a build while the fleet gate (decided with the hand-set line) did not.
  The freshness windows differ too (30 minutes for the gate decision, 2 hours for the picked account).
- PR https://github.com/jjtylr/firstmate/pull/125 changes `bin/fm-session-runner-lib.sh` but none of its limits code (`_fm_sr_limits_low`, `_fm_sr_account_low`, the limits-wait block), so the overlap is the header only.
  Merge the default branch in before the PR opens.
- Tests: `tests/fm-claude-limits.test.sh` (decide, tick, gate), `tests/fm-watch-claude-limits.test.sh`, plus limits cases in `tests/fm-project-capacity.test.sh` (spawn), `tests/fm-control-relaunch.test.sh` (relaunch), `tests/fm-session-runner.test.sh` (limits-wait, account-wait), `tests/fm-worker-account.test.sh` (moves floor and launch), `tests/fm-holds-refresh.test.sh`.
  `tests/fm-claude-limits.test.sh` sets `FM_CLAUDE_LIMITS_LINE=10` in two places; those move to the config file.

## Plan

### 1. One dated rule for every reader

Approach:
- New home config file `config/claude-limits-exception`: plain `key=value` lines and `#` comments, read as data with awk/sed, never sourced or run.
  Keys, all required, no others: `from` and `until` (UTC, `YYYY-MM-DDTHH:MMZ` or `...:SSZ`), `line` (a percentage 0-100, at most one decimal), `holds` (`yes` or `no`).
  The rollout writes `from=<rollout time>`, `until=2026-12-29T19:30:00Z`, `line=1`, `holds=no`, taken from main's approved note at rollout (not from this repository).
- New lib function `fm_claude_limits_rule <config-dir> [<now>]` prints the effective rule as one JSON object:
  `{version: 1, kind: standing|temporary, from, until, holds, line, standing_line: 15, max_age_seconds: 1800, key, error}`.
  Temporary applies only while `from <= now < until` (strict: at exactly `until` the standing rule is back).
  Outside the window, with no file, or with a file that fails validation, the rule is standing: `holds: true`, `line: 15`, and `error` names a validation failure (null otherwise).
  `key` is a canonical string of kind, line, holds, from, until, so readers can tell whether a gate file was decided under the rule in force now.
- Validation refuses the whole file (standing rule plus `error`) for: a missing, repeated or unknown key, a malformed time or number, `until <= from`, a window longer than 31 days, a file over 4 KB, or a key whose value names a path or contains anything other than the documented characters.
  A file whose `until` has already passed is not an error: it is simply not in force, so an exception installed late is never reinstated.
- The standing line becomes a fixed 15 in code. `FM_CLAUDE_LIMITS_LINE` is no longer read anywhere, because a per-process environment value is what made two thresholds; the only way to change the rule is the dated config file.
  (Rollout order in the PR: install the config file first, which the old code ignores; then fast-forward the code; then remove the hand-set line. No home is without the exception before it ends.)
- `fm_claude_limits_decide` takes the rule JSON as a fourth argument. With `holds: false` the state is never low: measured readings give ok (best as before), unmeasured ones give unknown as before. With `holds: true` the strict `< line` boundary applies as today.
- `fm_claude_limits_gate`: when the gate file's recorded rule key (item 2 adds `rule` to the file) is missing or differs from the rule in force now, the reader re-decides from the file's stored `accounts` with the current rule and the same clock (stored accounts serve as both readings and previous accounts, so a reading from before a passed reset counts as unmeasured). Otherwise it trusts the file as today. So a launch one second after `until` applies the standing rule even before the next tick, and an installed exception lifts a low file at once.
  Item 1 records a minimal `rule_key` on the file so this works on its own; item 2 replaces it with the published `rule` object (and keeps reading `rule_key`).
- `fm_claude_limits_account_low` uses the current rule: never low while `holds` is false; otherwise the reading must be clean, numeric, under the current line, read within `max_age_seconds` (1800) of now, with its reset still ahead, in a file not older than the stale limit. Same freshness as the decision, so a stale or missing picked-account reading never holds.
- The tick: decides with `fm_claude_limits_rule "$CONFIG" "$NOW"`; caps `next_check_at` at the next rule boundary (`from` or `until`) still to come; when the file's rule key differs from the rule in force, it re-decides from the stored readings without measuring (no extra quota polling) and handles episodes and notices as usual; uses the rule's line in notice and wake text.
  An episode closed because a temporary rule says low cannot hold gets one close notice whose text says builds may start again under a temporary rule until `<Central time>`; it is still the one close notice of that episode.
  A rule file that fails validation gets one `check: claude-limits` wake per distinct file content (key from its checksum) so firstmate can fix it; nothing reaches the captain.
- `fm-moves.sh` `account_low` text uses the rule's line. The session runner, `fm-spawn.sh` and `fm-control.sh` need no code change because they read through the lib; their headers and the runner header get one sentence each pointing at the dated rule (runner header edit waits until after merging main, see item 3).
- Unchanged on purpose: a provider refusal or rate-limited quota read stays an unmeasured reading (unknown, never low, never retried sooner than the normal rhythm); no account is ever switched; `--despite-limits` keeps its meaning; the operator's own transfer procedure (`fm-control.sh relaunch --account`) is untouched.

Decisions and reasons:
- Config file, not environment: the spec says "use configuration for the dated exception", and the environment is per process, which is the defect.
- All four keys required: the record must state its window and whether low can hold, so nothing defaults silently.
- 31-day cap on the window: the rule is meant to be temporary; a mistyped year must not create a standing exception.
- Reader re-decides on a rule mismatch rather than trusting the file or failing open: gives the same answer at the same clock in launch, relaunch, the runner and moves, without waiting for a tick.
- An invalid file falls back to the standing rule (not to "no hold"): the safe reading of a broken exception is "no exception"; firstmate is woken once to fix it.

Test: `tests/fm-claude-limits.test.sh` new cases - rule parsing (valid, missing key, unknown key, bad time, window over 31 days, until <= from, path-like value), temporary window strictness at `until - 1` / `until` / `until + 1`, an expired file installed late stays standing, `holds=no` never decides low (fresh 0.5%), account_low never low under `holds=no` and not low for a reading older than 30 minutes, a gate file decided under the temporary rule reads low at `until` with fresh 8% readings and no tick in between, a restart (fresh process, same clock) gives the same answer, and the existing `FM_CLAUDE_LIMITS_LINE=10` cases rewritten to the config file. Plus the existing limits cases in `tests/fm-worker-account.test.sh` and `tests/fm-session-runner.test.sh` (account-wait, limits-wait) run once.
Risk: none (the decision changes; the gate file keeps every field it has, and item 2 proves old readers).

### 2. Publish the rule for the Bridge

Approach:
- The tick writes the effective rule into `state/claude-limits.json`, adding fields only (every existing field keeps its name, type and meaning, so the older reader works unchanged):
  - `version: 1` (the contract version; a file without it is an old record),
  - `rule: {home, scope: "account-wide weekly", kind, from, until, holds, line, standing_line, max_age_seconds, key, error}`, where `home` is the name the notices already use (`config/bridge-chat` `lead=`, else the home folder's name),
  - `code`: the commit the home's code root runs (short hash, or null when it cannot be read), so what a home actually runs is recorded apart from what has merged,
  - per account: `id` (the existing safe id from `fm-moves.sh` account ids: plain name, `op://` item name, or folder name; null when the entry has none) and `evidence`: `fresh`, `stale`, `missing`, `rate-limited`, `contradictory`, `error`, `ineligible` or `unchecked`, plus `observed_at` (the reading time as UTC) beside the existing `read_at` and `resetsAt`,
  - `best_account`: the safe id of the account behind `best` (the fleet's best eligible measured account), kept separate from any picked account.
- Evidence classes, so nothing unmeasured reads as zero: `rate-limited` for a provider rate limit; `stale` for a reading older than `max_age_seconds` or from before its account's last passed reset, or quota-axi's own "reading is ... old"; `missing` for no row, no account-wide scope or percentage, no usage snapshot, or quota-axi not installed; `contradictory` for a percentage outside 0-100 or two different account-wide readings for one account in one report; `ineligible` / `unchecked` for a failed or unfinished sign-in check; `error` for anything else; `remaining` stays null for every class but `fresh` (and `contradictory` is treated as unmeasured by the decision).
- The shared safe-id function moves from `fm-moves.sh` into a lib both scripts source (or the lib gets a copy that `fm-moves.sh` calls), so the Bridge sees the same ids its account moves use; `op://` references never appear in the new fields.
- `bin/fm-claude-limits.sh status` prints the rule in force (kind, window, holds, line, any error) and the code commit.
- `docs/configuration.md` "Claude limits gate" gets: the dated rule file (keys, validation, expiry, late installation), and one "Bridge contract" subsection listing every field above, the meaning of each evidence class, how a reader applies the rule over time (temporary while `from <= t < until`, then `standing_line` with `holds: true`), that a record without `version` is an old record whose threshold is unknown (show state and reset, judge nothing), and that a `version` other than 1 is unsupported and must be shown as unreadable, never guessed.
  The section on account moves (line 274) drops `FM_CLAUDE_LIMITS_LINE` for the rule. Script headers match.
- Example records for the Ripplez builder, with neutral account names, in the PR description: an old record (today's shape), a new record under the temporary rule, a new record after expiry, and an unsupported `version: 2` record.

Decisions and reasons:
- Add to the existing file rather than a second file: the spec asks to publish the rule "with the existing home limits reading", and one atomic write keeps the rule and the readings it judged consistent.
- Safe ids, not entries: entries can be `op://` references, which must not leave the home in a record meant for the Bridge.

Test: `tests/fm-claude-limits.test.sh` new cases - a tick writes `version`, `rule`, `code`, `best_account` and per-account `id`/`evidence`/`observed_at`; each evidence class from a fixture report (rate-limited, stale age, missing scope, out-of-range percentage, signed-out, unfinished check) with `remaining` null; no `op://` text in the new fields; the old reader (`git show <base>:bin/fm-claude-limits-lib.sh`, sourced from a temp copy) reads a new file and gives the same gate answer as before for ok, low and unknown files, and a new reader reads an old file (no `rule`) by re-deciding.
Risk: data (changes a record other versions and the Bridge read; proven backwards compatible by the old-reader case).

### 3. Replay both sides of expiry

Approach:
- New test file `tests/fm-claude-limits-rule.test.sh` (registered in `bin/fm-test-run.sh` beside the other limits tests) that builds two disposable homes (a main home and a second mate home, each with `config/claude-accounts` of two neutral accounts, a stand-in quota-axi and claude as in `tests/fm-claude-limits.test.sh`, and the same `config/claude-limits-exception`), and replays one clock at `until - 60`, `until` and `until + 60` for fresh readings of 0.5%, 8%, 14.9% and exactly 15%, and a three-hour-old reading.
- For each case it records, in each home: the tick's decision and notices, the fresh-launch answer (`fm-spawn.sh` limits gate, using the `tests/fm-project-capacity.test.sh` pattern), the relaunch answer (`fm-control.sh relaunch` gate, using the `tests/fm-control-relaunch.test.sh` pattern), the session runner's boundary answer (`limits-wait` / `account-wait` / go), and the picked-account answer (`fm-moves.sh floor` and `launch`), and asserts they agree.
- Expected: before expiry nothing holds, no notice, no `account-low` or `claude-limits low` wake, including at 0.5%; after expiry 0.5%, 8% and 14.9% hold, exactly 15% does not, and the three-hour-old reading holds nothing (unknown); a picked account at 8% beside a roomier fleet holds only that spec after expiry, never before.
- Recovery: after expiry with a low episode open, a reset with fresh readings at or over 15% gives exactly one close notice; repeated ticks, a restart (fresh processes) and a stale reading in between add none.
- Rollback: the older reader (base commit's `bin/fm-claude-limits-lib.sh`) reads each new gate file and gives the same fleet answer as the new reader with the standing rule; note in the PR that a rollback before expiry needs the hand-set line back, since the older reader has no dated rule.
- Merge the default branch in (PR https://github.com/jjtylr/firstmate/pull/125 if landed), then make the one-sentence session runner header edit, rerun the runner's limits cases once.
- The PR description carries the replay table on both sides of expiry, the example records from item 2, the rollout steps in order (write the config file in each home with `config/claude-accounts`, from main's approved note; fast-forward; remove the hand-set line; check `fm-claude-limits.sh status` shows the temporary rule and the code commit), and a table for firstmate to fill at rollout of what each home actually runs, separate from the merge.

Decisions and reasons:
- A separate replay test file: the replay crosses spawn, relaunch, the runner and moves, which no single existing test file covers; the per-script cases stay in their own files.

Test: `tests/fm-claude-limits-rule.test.sh` (the replay above), plus `tests/fm-session-runner.test.sh` limits cases after the merge of main.
Risk: none (tests and docs; the header edit changes no code).

## Done when

- [x] 1. One dated rule for every reader
- [x] 2. Publish the rule for the Bridge
- [x] 3. Replay both sides of expiry

## Item 1 as built (session 2)

What changed:
- `bin/fm-claude-limits-lib.sh`: `fm_claude_limits_rule` (reads `config/claude-limits-exception` as data with jq, validates it, prints the rule object), `fm_claude_limits_line`, `fm_claude_limits_decide` takes the rule as an optional fourth argument (default the standing rule), `fm_claude_limits_gate` re-decides when the file's rule key is not the rule in force, `fm_claude_limits_account_low` follows the rule (never low while holds is false; needs a reading at most 30 minutes old). `FM_CLAUDE_LIMITS_LINE` and `FM_CLAUDE_LIMITS_FRESH_SECONDS` are gone; the standing line is the constant `FM_CLAUDE_LIMITS_STANDING_LINE`.
- `bin/fm-claude-limits.sh` tick: decides under the rule, records `rule_key`, re-decides stored readings (no measuring, no sign-in check, keeps `checked_at` and `next_check_at`) when the rule moved before the next check, uses the rule's line in texts, a temporary-rule close notice text, one wake per distinct faulty rule file (`rule_error_told`).
- `bin/fm-moves.sh` names the rule's line. `docs/configuration.md` gets the "Dated rule" subsection and the account-move floor sentence points at it.
- Test fixtures in `tests/fm-session-runner.test.sh`, `tests/fm-control-relaunch.test.sh` and `tests/fm-review-level.test.sh` gained `read_at` on their planted picked-account readings, as every real gate file has, because the picked account now needs a fresh reading.

Decisions that differ from the plan, with reasons:
- A gate file with no rule key counts as `standing:15` rather than always being re-decided: many tests (and the files homes hold at rollout) carry no key; in a standing home that is the rule they were decided under, and in a home with the dated rule the key still differs, so it is re-decided. Every file the new tick writes carries a key.
- `next_check_at` is not capped at a rule boundary: that would add a quota read at each boundary (the spec forbids extra polling). Instead a tick that sees the rule moved re-decides the stored readings at once, and every reader re-decides on its own, so launch and the tick agree from the first second.
- The rule object carries `next_change` (the next boundary still ahead), for item 2's Bridge contract.
- `bin/fm-spawn.sh` and `bin/fm-control.sh` headers are unchanged: they already point at the limits lib as the owner, which now owns the rule (one-owner rule).

Check run (each once): `tests/fm-claude-limits.test.sh` whole (all pass, about 3.5 minutes, with seven new cases: rule validation, window strictness and late install, holds=no decide, picked account across until including 0.5/8/14.9/15 and three-hour-old and 31-minute-old readings, gate and tick crossing until with no new reading and a fresh process agreeing, installing an exception closing a low episode once, faulty file wake once per content); the limits cases of `tests/fm-session-runner.test.sh`, `tests/fm-worker-account.test.sh`, `tests/fm-review-level.test.sh`, and `test_bridge_moves_hold_for_a_relaunch` in `tests/fm-control-relaunch.test.sh`; `bin/fm-lint.sh` on the changed files (the two SC2031 infos it prints for `tests/fm-control-relaunch.test.sh` are on lines this build did not touch).

Open for later items: `bin/fm-doc-audience-check.sh` reports `PROGRESS.md` unclassified; settle before the PR (item 3).

## Item 2 as built (session 3)

What changed:
- `bin/fm-claude-limits.sh` tick writes, beside every existing field: `version: 1`, `rule` (the rule object plus `home` and `scope: "account-wide"`), `code` (12-character commit of the code root, null when git cannot say), `best_account`, and on each account `id`, `observed_at` and `evidence`. `rule_key` stays, equal to `rule.key`.
- `bin/fm-claude-limits-lib.sh`: `fm_claude_limits_account_rows` (the safe-id rule, moved from `bin/fm-moves.sh`, which now calls it) and `fm_claude_limits_evidence` (id, observed_at, evidence class). `fm_claude_limits_readings` now marks a reading that contradicts itself (two different percentages for the chosen account-wide scope, or one outside 0 to 100) with an error starting `contradictory:`, so it is unmeasured instead of judged.
- `status` prints the rule in force, the code the last tick ran, and each account's evidence (after any error, so older status text keeps its prefix).
- `docs/configuration.md` "Bridge contract" subsection: every published field, the evidence classes, how to apply the rule over time, old (no `version`) and unsupported (`version` other than 1) records.

Decisions that differ from the plan, with reasons:
- `remaining` keeps its existing meaning (null whenever the read had an error, else the measured number) rather than being nulled for every class but fresh: changing an existing field's meaning would break the older reader, and `evidence` already says whether to trust it. The contract says only `fresh` is a measurement.
- `rule.scope` is `account-wide`, not "account-wide weekly": the percentage is quota-axi's account-wide effective remaining, which the code does not tie to one window.
- `best_account` is the id of a fresh eligible account whose remaining equals `best`, null when `best` is null or that account has no id.

Check run (each once): `tests/fm-claude-limits.test.sh` whole (all pass, about 2 minutes) with three new cases (the tick publishes the rule, ids, evidence, best account and code, before and after `until`; every evidence class from fixture report rows, none reading as zero, no `op://` text, shared ids unpublished; the reader from the base commit ddcb2bdd gives the same gate, best and account answers for new low, ok, unknown records and the same gate answer for a temporary-rule record, and the new reader reads records stripped of the published fields alike) and the status case extended; `tests/fm-bridge-move-note.test.sh` (account ids, all pass); `bin/fm-lint.sh` on the changed files.

Known for item 3: the base reader judges a picked account under its own `FM_CLAUDE_LIMITS_LINE` while a temporary rule is in force, so a rollback before expiry needs the hand-set line back (already in the item 3 plan).

## Quick-check gaps

- [x] G1. `test_the_rollout_rule_ends_on_29_december_at_19_30_utc` (`tests/fm-claude-limits.test.sh`) installs the rollout file with the approved values (`from=2026-12-22T00:00Z`, `until=2026-12-29T19:30Z`, `line=1`, `holds=no`) and proves it is in force at 19:29:59 UTC on 29 December 2026, the standing rule from 19:30:00 (and one second and one day later), across a fresh process, and never after a late install. Reading main's approved note is a rollout step, not code: the public repository must never parse that private note, so the code reads only `config/claude-limits-exception`; `docs/configuration.md` "Dated rule" now says the operator writes the file from the instruction approved at the time and nothing else is read for it, and the PR's rollout steps name the note as the source.
- [x] G2. `test_a_dated_rule_lets_the_next_session_start_until_it_ends` (`tests/fm-session-runner.test.sh`) runs the real tick at 0.5% and a real runner pass: one minute before `until` the next session starts (one relaunch); at `until`, with no new tick, the same reading gives limits-wait. The replay (`test_replay_both_sides_of_the_rule_end_in_two_homes`) runs real fresh spawns (`bin/fm-spawn.sh`) at 0.5%, 8%, 14.9% and 15% on both sides: before `until` each goes on past the limits gate, from `until` each under 15% is deferred.
- [x] G3. Both tests above check the wake queue at every point before `until`: no `account-low` wake (the one that asks for a card) and no `claude-limits` wake (the wait alert), no recorded notice, and no build marked as waiting; after `until` exactly one of each.
- [x] G4. `test_a_provider_refusal_under_the_rule_stays_a_refusal_with_no_retry`: with the dated rule in force, a provider rate limit on both accounts is published as `rate-limited` with no percentage, the gate reads unknown (not room, not low), the next read keeps the normal 15-minute rhythm, two early ticks read nothing more, no wait notice is sent, and firstmate is told once; after `until` the same refusal beside a fresh 0.5% reading still decides nothing low.

## Item 3 as built (session 4)

What changed (tests and one doc sentence; no code):
- `tests/fm-claude-limits.test.sh`: four new cases. The rollout rule's exact end (G1). A provider refusal under the rule (G4). Recovery after the end: fresh 8% and 0.5% are ok before `until` and low at it (one open notice), a missing then a refused reading in between give unknown and no notice, fresh 15% and 40% after the reset close the episode with one notice, and later ticks and a fresh process add none. The replay: two homes (`main`, `mate`) with the rollout file, the same clock at 19:29 UTC, 19:30 UTC and 19:31 UTC on 29 December 2026, fresh readings of 0.5%, 8%, 14.9% and exactly 15% on both accounts, and a reading three hours old; at each point the real tick, a real fresh Claude spawn, a real relaunch (both from the gate spy root, each reading the gate once), and the picked account's `fm-moves.sh floor` and `launch` must agree, the two homes must give the same answers, and the reader from before dated rules (ddcb2bdd) must give the same fleet answer on each record the tick wrote.
- `tests/fm-session-runner.test.sh`: the runner case (G2, G3).
- `docs/configuration.md` "Dated rule": one sentence on where the file comes from (G1).

Decisions that differ from the plan, with reasons:
- The replay lives in `tests/fm-claude-limits.test.sh`, not a new file: that file already has the real spawn and relaunch fixture (`start_home`, `run_start`) and the tick stand-ins, so a new file would copy them.
- A spawn the gate lets go on is stopped by a full project capacity (`config/project-capacity` admits one worker, held by the recorded task) right after the gate: a whole launch through the stand-in terminal waits 60 seconds on its worktree check, which made the replay take about 15 minutes. The capacity deferral proves the spawn passed the limits gate and launches nothing.
- A relaunch the gate lets go on then stops at the stand-in pane's composer check, after the gate; the case reads the gate verdict from the spy and the absence of the limits refusal.
- No session runner header edit: the runner header already points at `bin/fm-claude-limits.sh` and the lib as the owners of the gate and rule, the same reason the spawn and control headers were left alone in item 1, and it keeps this branch off the header lines PR https://github.com/jjtylr/firstmate/pull/125 changes.
- Main had not moved past this branch's base (ddcb2bdd) and PR 125 was still open, so there was nothing to merge in.

Replay results (both homes identical; "went on" means past the limits gate):

| Reading | 19:29 UTC | 19:30 UTC | 19:31 UTC |
| --- | --- | --- | --- |
| 0.5% fresh | went on, picked account goes, no notice | held: spawn deferred, relaunch refused, picked account waits, one alert and one account notice | held, no further notice |
| 8% fresh | went on | held | held |
| 14.9% fresh | went on | held | held |
| 15% fresh | went on | went on | went on |
| 0.5% three hours old | went on (unknown) | went on (unknown) | went on (unknown) |

Check run (each once): `tests/fm-claude-limits.test.sh` whole (49 cases, all pass, 4 min 42 s); the two picked-account and dated-rule cases of `tests/fm-session-runner.test.sh` (pass, 12 s); `bin/fm-lint.sh` on both test files (clean). `bin/fm-doc-audience-check.sh` reports `PROGRESS.md` unclassified, as it does for the `PROGRESS.md` main already tracks from earlier builds.

## Review round 1

- [x] R1.1. critical: `bin/fm-claude-limits-lib.sh:319–325` trusts a same-rule cached `low` for up to two hours by `checked_at` without aging the underlying readings. If the tick stops after recording a fresh 8% at 19:30 and the reset is still ahead, a 20:01 launch/relaunch/session still waits; both the picked-account helper and Bridge contract reject the same reading after 30 minutes. The replay's three-hour case dies at the two-hour outer check and misses this window.
- [x] R1.2. critical: `bin/fm-claude-limits-lib.sh:349–352` lets a clean numeric reading hold a picked account even when its sign-in check was unfinished (`eligible: null`). The tick can save a fresh 8% and `evidence: unchecked` together when that check times out; the fleet and Bridge treat that reading as unknown, but `fm-moves.sh floor` and `launch` can defer and ask for a card. Apply the same evidence rule, leaving actual sign-in refusals to the sign-in check.
- [x] R1.3. critical: `bin/fm-claude-limits-lib.sh:257` stamps every observation with the tick's time, not the provider snapshot's observation time. The quota reporter knows a token-backed snapshot's `refreshedAt` (`bin/fm-account-quota-lib.sh:164,240`) but does not carry it on a measured row, and uses a separate wall clock for the initial age check (`:214`). A 29-minute-old snapshot accepted by the tick can hold well after its 30-minute lifetime and can look newer than a reset. Publish and compare the original observation with one clock.
- [x] R1.4. critical: `bin/fm-claude-limits-lib.sh:168–180` treats any on-disk text beginning with `!` as a trusted internal I/O diagnostic, copies the rest verbatim into `rule.error`, and sends it on a wake (`bin/fm-claude-limits.sh:455`). A malformed exception starting with `!` and containing a private path or reference puts it directly in an allowlisted Bridge field. Use a separate error value and emit only fixed diagnostics, never file contents.
- [x] R1.5. `bin/fm-claude-limits.sh:392–411,474` preserves the old episode and hands over its pending open notice if an exception takes effect after the readings aged out: redecision is `unknown`, not `ok`, even though policy lifted the wait. The pending notice can announce a wait during `holds=no`, and if the episode survives until expiry the next `low` does not produce a new open notice. Resolve or supersede the policy-lifted wait independently of measurement recovery; cover pending notices and a restart.
- [x] R1.6. `bin/fm-session-runner-lib.sh:2584,2596` passes the session's captured `now` to the fleet gate but not to the picked-account check; `bin/fm-moves.sh:580,593–595` then evaluates the rule independently for the decision, explanation and notification. A pass straddling expiry can allow by the fleet's earlier clock while a fresh picked reading holds by the later clock, or refuse under one snapshot without its matching notice. The runner test injects `FM_CLAUDE_LIMITS_NOW` into both paths, hiding the real split.
- [x] R1.7. `docs/configuration.md:3164–3171` cannot give the Bridge parity at the start of a valid future exception: the standing record contains `next_change` but no upcoming line or `holds`, and may remain on disk past `from` until the next tick, while local readers switch immediately. Also `rule.key` does not change for every documented field (e.g. an added future `next_change` or a new error both leave `standing:15`). Define what to do at both boundaries with a pre-boundary record, and specify the key as a decision key rather than a record revision.
- [x] R1.8. `tests/fm-claude-limits.test.sh:1419–1426,1657–1662` only proves file readability, not rollback parity: it skips the old picked reader while the exception applies, strips fields from new records instead of comparing a real old-writer baseline, and compares the fleet only after each fresh boundary write. The stated rollback (restore the old 1% line) still blocks a fresh picked account at 0.5%; after expiry the old fleet reader accepts a still-cached temporary `ok` record until it is recomputed. Document and prove a rollback that covers both transitions instead of equating readable records with equivalent decisions.
- [x] R1.9. Quick check, item 2: The publication test checks the rule fields and observation time, but not the published reset or eligibility fields, or that path- and credential-backed accounts expose only their existing safe IDs in the Bridge fields.
- [x] R1.10. Quick check, item 2: Backwards compatibility is shown only for the fixtures tested. The old reader is not compared on an old-format baseline, and the picked-account comparison is skipped under the temporary rule.
- [x] R1.11. Quick check, item 2: The evidence fixtures prove helper classification, but not that the tick publishes each non-fresh class correctly or that the Bridge treats each as unknown rather than zero.
- [x] R1.12. Quick check, item 2: The `op://` check uses a fixture without such a reference in its readings. It does not prove that the Bridge fields exclude arbitrary paths, credential references, or executable policy.
- [x] R1.13. Quick check, item 2: The test does not verify that the single documented Bridge contract matches the published record and its semantics.
- [x] R1.14. Quick check, item 2: The test does not prove that old, new, and unsupported-version example records were supplied to the Ripplez builder.

### Review round 1 as fixed (session 5)

- R1.1: the gate decides a recorded low again at every read (stored readings, same clock), so a low holds only while its readings are within 30 minutes, the same second as the picked account. Test `test_a_low_gate_ages_with_its_readings_when_the_tick_stops`. Planted low gate files in other tests now carry a fresh account, as every real file does.
- R1.2: `fm_claude_limits_account_low` uses the published evidence rule (one shared jq definition, `FM_CLAUDE_LIMITS_EVIDENCE_JQ`): only `fresh` evidence can hold, so an unfinished or failed sign-in check never makes a low wait. Test `test_a_picked_account_with_an_unfinished_sign_in_check_never_holds` (plants the timed-out check, because only an op:// check can time out). Picked-account fixtures gained `eligible: true`.
- R1.3: the quota report prints `observedAt` (a token entry's capture time, else the snapshot's refreshedAt) before `resetsAt`, and measures every age on `FM_ACCOUNT_QUOTA_NOW`, which the tick sets to its clock; readings use it as `read_at`, never later than the clock. Test `test_a_reading_is_timed_by_its_provider_snapshot`; `tests/fm-claude-account-quota.test.sh`, `tests/fm-codex-account-quota.test.sh`, `tests/fm-dispatch-resolve.test.sh` pass unchanged.
- R1.4: file I/O faults are a separate fixed value, and an unknown key is named only as "a key is not from, until, line or holds". Test extended: a file starting with `!` holding a path and a reference reaches neither the record nor the wake.
- R1.5: a rule with `holds=no` closes an open episode whatever the readings say; an open notice never handed over becomes `superseded` and no close notice is made. Tests `test_a_wait_the_rule_lifts_closes_with_aged_readings_and_its_pending_notice` (pending notice, restart, new episode after the end) and `..._after_its_notice_went_out_is_closed_once`.
- R1.6: `fm-moves.sh` reads its clock once (`LIMITS_NOW`) and judges, names the line and decides the wake from one reading; the session runner passes its pass clock. Test `test_one_pass_judges_the_fleet_and_the_picked_account_on_its_own_clock` runs with no injected clock while the wall clock is past `until`.
- R1.7: the rule carries `next` (the rule at `next_change`); the contract gives three steps to pick the rule at any time from one record, and defines the key as a decision key. Test `test_the_bridge_switches_rules_at_each_boundary_from_the_record_alone` with a reference reader written from the contract (`bridge_rule`, `bridge_picked`).
- R1.8 and R1.10 (done together): "Rolling back" in `docs/configuration.md`: line 0, not 1, while `holds=no` is in force; at `until` remove it and set `next_check_at` to 0. Test `test_a_rollback_gives_the_same_decisions_on_both_sides_of_the_rule_end` runs the older tick and reader (ddcb2bdd, from `git archive`) on their own records (the old baseline) and on this version's, for 0.5, 8, 14.9 and 15, and shows why the step is needed. The older-reader test no longer skips the picked account under the dated rule.
- R1.9, R1.11, R1.12 (done together): `test_a_tick_publishes_every_evidence_class_and_only_safe_ids` runs a real tick over eight accounts (fresh, rate-limited, missing, contradictory, error, stale by snapshot age, signed out, op:// entry), checks resets, sign-in results, observation time, best account, the Bridge reading each non-fresh one as unknown, and that the contract fields hold no path or reference and the rule only its documented names.
- R1.13: `test_the_documented_bridge_contract_is_the_published_record` parses the contract's field and evidence lists from `docs/configuration.md` and compares them with a written record and the evidence code; the replay now also checks the Bridge's reading at every point.
- R1.14: `docs/examples/claude-limits/{old,temporary,standing,unsupported}.json`, written by real ticks (old by the older code) with neutral accounts, linked from the contract and classified in `docs/documentation-audiences.json`; `test_the_example_records_for_the_bridge_match_what_each_version_writes`.

Check run (each once): `tests/fm-claude-limits.test.sh` whole (59 cases, all pass, 5 min 26 s); the limits cases of `tests/fm-session-runner.test.sh`, `tests/fm-project-capacity.test.sh`, `tests/fm-control-relaunch.test.sh`, `tests/fm-holds-refresh.test.sh`, `tests/fm-bridge-signals.test.sh`, `tests/fm-review-level.test.sh`, `tests/fm-worker-account.test.sh`; `bin/fm-lint.sh` on the changed shell files (clean).

## Sessions

- Session 1 (claude-opus-5-5, medium): traced the gate, its readers and PR 125; wrote this plan. No code changed.
- Session 2 (claude-opus-5-5, medium): built item 1; it passes its check.
- Session 3 (claude-opus-5-5, medium): built item 2; it passes its check.
- Session 4 (claude-opus-5-5, medium): fixed quick-check gaps G1-G4 on item 1, built item 3; it passes its check.
- Session 5 (claude-opus-5-5, medium): fixed review round 1, R1.1-R1.14.

## Last good commit

7d866333 (item 3 and gaps G1-G4)
