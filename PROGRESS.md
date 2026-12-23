# ripplez #1248 - keep newer holds on automatic Resume

Spec: https://github.com/jjtylr/ripplez/issues/1248 (read 2026-12-22T23:25:23Z).
Branch: `fm/ripplez-1248-conditional-resume`.
Delivery: one direct pull request in jjtylr/firstmate whose description says `Closes jjtylr/ripplez#1248`.

## Done when

- [x] 1. Automatic Hold with a persistent owner
- [x] 2. Conditional automatic Resume

## What exists today

- `bin/fm-bridge-hold-note.sh` takes a Bridge note `hold <owner>/<repo>#N [reason]` or `resume <owner>/<repo>#N`.
  `hold` holds only the first open work-list item for the spec (creating `hold-<spec>` when none exists) through `bin/fm-captain-hold.sh hold --on parked`, and skips an item already held for the captain (`captain_open`), so a plain Hold on a held item changes nothing.
  `resume` lifts every captain-held item for the spec with `answer --release`, whoever placed the hold.
  Trailing words on `resume` are ignored, so an older receiver reads `resume X if-auto <id>` as a plain resume.
- Each Bridge message id is applied once: `state/bridge-hold-applied/ids` holds `<mid> <spec> <verb>` lines, and a note whose id is there, or older than a later applied note for the same spec, changes nothing.
  The check, the apply and the record run with no lock today; only move notes take `state/.bridge-moves.lock`.
- `bin/fm-captain-hold.sh answer --release --if-tagged <text>` checks the hold reason and releases in one step under the task's control lock (`state/.control-<id>.lock`), exiting 3 when the tag is gone; Unpark uses it.
  The tag lives in free reason text, which is exactly what this spec says an owner must not come from.
- `command_hold` keeps the existing `Captain hold set:` stamp when re-holding an item already held, so a re-hold is not a new lifecycle by stamp alone.
  `data/<id>/hold-on.json` binds who a hold waits on to that stamp, and is written only with `config/bridge-signals`.
- `state/<id>.hold-stop` is left by a Bridge Hold on a ship item; the session runner exits the worker at turn end, and a resume removes it.
- `bin/fm-holds-refresh.sh` rebuilds `state/holds.json` whole from the backlog and the `data/<id>/` sidecars, so the file after a restart is whatever those durable records say.
  It also turns any `[move <id>]` text in a reason into a `move` field, free text included.

## Plan

The owner is a structured sidecar, never reason text.
`data/<id>/hold-owner.json` is `{"set": <hold-set stamp>, "reason_sha256": <sha256 of the stored hold reason>, "auto": <check id>, "message": <Bridge message id>, "spec": <spec>}`.
It is written and read only by `bin/fm-captain-hold.sh`, under the task's control lock.
An owner counts only while the task has an open captain hold whose stamp and stored reason both still match the record; anything else (no record, a stale stamp, a changed reason, an unreadable file) means "no automatic owner".
Binding the reason as well as the stamp matters because a re-hold keeps the stamp, a release and re-hold inside one second reuses it, and an older version re-holding never clears this file.
The reason hash can only make a lift fail, never succeed: authority still comes from the record.

Wire grammar (agreed with the architect, unchanged): `hold <spec> auto <id> <reason>` and `resume <spec> if-auto <id>`.
The check id must match `[A-Za-z0-9._:-]{1,64}` (the move-id rule).
An automatic note must carry a numeric Bridge message id, because the occurrence and the older-note rule depend on it.

All Bridge hold and resume notes take the same home lock moves take (`state/.bridge-moves.lock`) around check, apply and record, so a duplicate delivered twice at once, or a hold and a resume, never interleave.
Non-Bridge actors (firstmate's own holds, decision answers) still interleave, and the per-task control lock is what makes the compare and release safe against them.

### 1. Automatic Hold with a persistent owner

Approach:
- Handler parse: a `hold` whose first word after the spec is exactly `auto` is automatic; it must be `auto <valid-id>` followed by an optional reason, else the note is refused (exit 1: nothing changes, the note is left for firstmate as an ordinary note).
  A plain `hold` is everything else, as today.
- `fm-captain-hold.sh hold <id> ... --auto <check-id> --auto-message <mid> --auto-spec <spec>`: under the task's lock, if the task already has any hold (captain, including a date-expired captain call, or any other tasks-axi hold kind) it holds nothing and exits 3; otherwise it holds as usual and writes `hold-owner.json` for the new stamp and stored reason.
  Decision: the "is it free" test sits inside `command_hold` under the lock, not in the handler, so a hold placed between the handler's read and the apply wins (an automatic Hold cannot take over a human, decision, Park or unrelated hold, including another check's).
- Every `hold` without `--auto` removes `hold-owner.json` under the same lock before it holds.
  Decision: this is the generic takeover; a plain Bridge Hold, a firstmate decision hold, or a Park placed on an automatically held item all end the automatic ownership, so no later automatic Resume can lift them.
- Every `answer` that releases or closes removes `hold-owner.json` after the backlog change succeeds.
- Handler, automatic hold: every open work-list item for the spec that is free gets the hold (creating `hold-<spec>` first when the spec has no item, as plain Hold does); an item already held is left alone; a ship item gets `hold-stop` as today.
  Decision: "each eligible item" in the spec means every open item for the spec that has no hold now.
- Handler, plain hold: holds the first item as today, and also re-holds (takes over) every other item for the spec whose hold has an automatic owner (`fm-captain-hold.sh owner <id>` prints the owner or exits 1).
  Decision: a plain Hold on an item held by a human, a decision or a Park still changes nothing, because those holds have no automatic owner and no automatic Resume can lift them; only automatic ownership needs taking over, which keeps Park, Unpark and decision cards exactly as they are (re-holding a decision hold with `--on parked` would drop its card).
  If an automatic Resume lifts that other item between the read and the re-hold, the re-hold holds it again: the race resolves toward holding.
- Park (`move_park`): an item already held for the captain counts as "already stopped" only when its hold has no automatic owner; an automatically held item is re-held by the Park with its `[move <id>]` tag.
  Decision: without this a Park on an automatically held spec is made with no hold of its own, and the automatic Resume then lifts the only hold, so the Park would be lost (the spec's checkable failure names a Park).
- Reasons: the automatic hold reason is `Bridge Hold: automatic check <id> held <spec> from the Bridge - <reason>`, starting `Bridge Hold:` so an older `fm-holds-refresh.sh` without a `hold-on.json` still files it as `parked`; it is passed `--on parked` like a plain Bridge Hold.
  Free reason text from any Bridge Hold has `[move` neutralized (to `(move`) before it is stored, so reason text can never look like a Park tag to Unpark or to the holds file.
- `bin/fm-holds-refresh.sh` adds `auto: <check id>` (and `auto_message: <mid>`) to an entry whose hold has a matching owner record; a taken-over hold has neither.
  It reads the same rule as `fm-captain-hold.sh owner` (stamp and reason match) and never trusts reason text for it.
- Docs and headers to update: `docs/configuration.md` "Bridge hold notes", "Holds file" (`auto`), and the `data/<id>/` layout line where `hold-on.json` is listed; headers of `bin/fm-bridge-hold-note.sh`, `bin/fm-captain-hold.sh`, `bin/fm-holds-refresh.sh`.

Older-version readability, per record:
- `data/<id>/hold-owner.json` is new; the version before never reads it, and a stale one is harmless to the new version because of the stamp and reason binding.
- `state/holds.json` gains optional `auto` and `auto_message` fields; the version before reads back only `item`, `hold_kind`, `hold_reason` and `held_at` (the `kept` map).
- The automatic hold reason is ordinary reason text to the version before.
- Proof: extract the previous commit's `bin/` with `git archive` into a temporary directory (no worktree) and run its `fm-holds-refresh.sh` and `fm-captain-hold.sh open` against a home the new version wrote; record the commands and output in the PR.

Test: `tests/fm-bridge-hold-note.test.sh` new cases - `test_auto_hold_records_its_owner_across_a_restart` (auto hold on two items, holds.json shows `auto`; plain Hold takes over, `auto` gone and reason is the plain Bridge Hold; delete holds.json and rerun `fm-holds-refresh.sh` in a new process, same result), `test_auto_hold_never_takes_over_another_hold` (decision hold, Park, plain Bridge Hold, another check's auto hold each keep their reason and owner), `test_reason_text_never_grants_an_owner` (a plain hold reason containing `auto <id>` words or `[move x]` gets no owner and no `move` field), `test_malformed_auto_hold_is_refused`; `tests/fm-bridge-move-note.test.sh` `test_park_takes_over_an_automatic_hold`.
Risk: data
Size: standard
Model: claude-opus-5-5 (the spec's one build model)

### 2. Conditional automatic Resume

Approach:
- Handler parse: a `resume` with trailing words must be exactly `if-auto <valid-id>`; anything else (missing id, bad id, extra words, a plain resume with junk) is refused with exit 1, so it lifts nothing and is left for firstmate.
  Decision: never fall back to a plain release; today's "ignore trailing words" is what makes an older receiver dangerous, and this version stops doing it.
- `fm-captain-hold.sh answer <id> --decision-file F --release --if-auto <check-id>`: under the task's control lock, the owner record is read and compared against the open hold's stamp and reason and the check id; on a match it releases and removes the record; otherwise it lifts nothing and exits 3 (the `--if-tagged` shape).
  The decision file text is deterministic per note (`resume <spec> if-auto <id> (from the Bridge, message <mid>)`), so an interrupted answer retried by the same note replays idempotently.
- Handler, conditional resume: for every open item for the spec, call that answer; 0 counts as lifted (and removes `hold-stop`), 3 counts as kept (an item not held at all also removes a stale `hold-stop`), anything else fails the note (exit 1, nothing recorded applied, so redelivery retries).
  No wake for a kept item: a no-op is the expected outcome of the race this spec fixes, and it is recorded instead.
- Applied record: `state/bridge-hold-applied/ids` lines gain trailing fields for automatic notes, `<mid> <spec> <verb> auto:<id> lifted=<n> kept=<n>` for a resume and `<mid> <spec> hold auto:<id> held=<n> kept=<n>` for a hold.
  The version before reads only fields 1 and 2 (its `awk` rule), so the record stays readable; prove it by running the previous commit's handler against a file the new version wrote.
- Partial application and retry: the applied id is recorded only after every item is handled.
  If the note stops after lifting some items, the retry finds those items no longer held (exit 3, nothing lifted) and lifts the rest whose owner still matches.
  A hold placed on a lifted item meanwhile has no matching owner (a non-automatic hold removed the record; a new automatic hold arrives as a newer note, whose applied id makes this older note skip entirely), so the retry never lifts it.
- Duplicates and delayed notes keep the existing rules: an applied id changes nothing, and a note older than a later applied note for the same spec changes nothing.
- Plain `resume`, Park and Unpark keep their behavior; a plain resume still lifts every held item for the spec and its answer removes any owner record.
- Away posture: `answer --release` is refused while away, as for a plain resume, so the note is left for firstmate; the docs say firstmate must lift it only with the same `--if-auto` answer, never a plain release.
- Rollback note for the pull request: turn the Bridge sender off, then drain or set aside every waiting `resume ... if-auto` note before going back a version, because the version before reads it as a plain resume.
- Out of scope here: proving the installed version in the six live homes (firstmate does it after the merge), the Bridge sender, and anything ripplez #1249 touches (session runner, fix check, `bin/fm-pr-merge.sh`).

Test: `tests/fm-bridge-hold-note.test.sh` new cases - `test_auto_resume_lifts_only_its_own_hold` (same owner lifts; different check, missing owner, plain-taken-over, decision and Park holds stay held and the note is acknowledged with `kept=` recorded), `test_auto_resume_after_takeover_between_read_and_apply` (a test pause hook `FM_BRIDGE_HOLD_NOTE_TEST_PAUSE`, like `FM_REVIEW_TURN_TEST_PAUSE`, stops the handler after its read; a firstmate decision hold lands; the resume then lifts nothing), `test_malformed_conditional_resume_is_refused` (no id, bad id, extra words: nothing lifted, note left pending), `test_duplicate_and_older_notes_change_nothing` (redelivered resume, delayed older automatic Hold and Resume after a plain Hold replaced it), `test_partial_resume_retry_finishes_without_lifting_a_new_hold` (a stand-in tasks-axi refuses the second item's `unhold` once; a decision hold lands on the first item; the retry lifts only the second), `test_plain_resume_park_and_unpark_unchanged` (existing cases still pass), and a `bin/fm-captain-hold.sh answer --if-auto` case in `tests/fm-captain-hold-lifecycle.test.sh`.
Risk: concurrency
Size: standard
Model: claude-opus-5-5 (the spec's one build model)

## Wire note for the sender's spec

A plain Hold whose free reason starts with the word `auto` is indistinguishable on the wire from an automatic Hold; the Bridge sender must never send a typed reason in that position (for example by prefixing it).
This is a constraint on the sender, not a wire change.

## Architect ruling (Bridge message 37633, 22 Dec)

1. Wire format unchanged: the Bridge's sender never puts free text straight after the spec, and ripplez #1250 keeps that rule, so the wire note above is settled.
2. `hold <spec> auto <id> ...` is an automatic Hold only on a note signed by `bridge`; a hold a person types or one from any other sender is always a plain Hold, whatever its first word, and the malformed-`auto` refusal applies only to notes signed `bridge`.
   The handler already takes only `bridge` notes (any other sender is left for firstmate as an ordinary note), so this held already; item 1 adds `test_auto_hold_only_from_the_bridge`.
3. Park taking over an automatic hold is approved, within #1248, on these conditions, each shown in isolated-home tests:
   - the Park replaces the automatic owner under the same task lock the conditional Resume uses (item 1: `command_hold` drops the owner under the task's control lock);
   - the new owner is written to holds.json and survives a restart (item 1: `test_park_takes_over_an_automatic_hold`);
   - a later `resume ... if-auto` with the old id leaves the item parked and is acknowledged as a no-op (item 2: add to its tests);
   - a delayed automatic Hold, with the old id or a new one, cannot take over from the Park (item 1: same test);
   - Unpark lifts only the Park's own hold (item 1: same test).

## Session 2 (item 1)

Built item 1; it passes.
- `bin/fm-captain-hold.sh`: `hold --auto <check-id> --auto-message <mid>` and `owner <task-id>`; every hold stages, drops and on failure restores `hold-owner.json` with the other hold sidecars; `close_answered` drops it after a lift or close.
- Decision: the record stores the decoded hold `reason` itself, not its sha256 as planned, so the shell and Perl readers compare the same text without a second hashing rule; the record holds nothing the backlog does not already hold.
- Decision: the owner record is written after the hold is placed, so an interruption between leaves a hold with no owner, which no automatic Resume can lift (the safe direction).
- `bin/fm-bridge-hold-note.sh`: parses `auto`, neutralizes `[move` in reason text, takes `state/.bridge-moves.lock` for hold and resume notes too (the resume path's EXIT trap now releases it as well), automatic Hold holds each free item and records `auto:<id> held=<n> kept=<n>`, plain Hold takes over automatically owned items, Park takes over an automatically owned hold.
- `bin/fm-holds-refresh.sh`: `auto` and `auto_message` from a matching owner record.
- `docs/configuration.md`: Holds file, Bridge hold notes, Bridge move notes.
- Tests run once each, all passing: `tests/fm-bridge-hold-note.test.sh` and `tests/fm-bridge-move-note.test.sh` (34), `tests/fm-holds-refresh.test.sh`, `tests/fm-captain-hold-card.test.sh` (12), and `tests/fm-captain-hold-lifecycle.test.sh` (42) except `test_hold_reason_round_trips_awkward_characters`, which reads the session-start report and fails identically on the unchanged previous commit on this machine (an environment difference, not this change); shellcheck on the changed files (one SC1091 info note already there before).
- Older-version proof: the previous commit's `bin/` (from `git archive`) runs `fm-holds-refresh.sh`, `fm-captain-hold.sh open` and `fm-bridge-hold-note.sh` against a home the new version wrote: all read it; the old handler also lifts on a later plain resume, which is why the rollback turns the sender off first.
  Kept in the task's private proof log for the PR.
- Tried and failed: nothing of note.

## Session 3 (item 2)

Built item 2; it passes.
- `bin/fm-captain-hold.sh answer --release --if-auto <check-id>`: under the task's control lock, the owner record must match the open hold (stamp and reason) and name the check, else nothing is lifted and it exits 3; `--if-auto` without `--release`, with `--if-tagged`, or with a malformed id is refused.
  The check runs before the replay branch, so an answer interrupted after writing its resolution record and before `unhold` is finished by a retry (the stamp and reason are unchanged, so the owner still matches).
- `bin/fm-bridge-hold-note.sh`: `resume <spec> if-auto <id>` parsed with a numeric message id required; any other words after a resume's spec are refused, never ignored.
  Each captain-held item is lifted through `--if-auto`; exit 3 counts as kept while the item is still held, and as already lifted (stale `hold-stop` removed) when it is not.
  Decision: an item with no captain hold is skipped before the answer, so an automatic Resume on a spec with nothing held needs no attended posture and is a plain recorded no-op.
  Decision: no wake for a conditional Resume, even when it lifts nothing; the outcome is in the applied record `auto:<id> lifted=<n> kept=<n>`.
  The decision file is `resume <spec> if-auto <id> (from the Bridge, message <mid>)`, the same on every delivery of one note, so a retry replays rather than recording a second answer.
  `FM_BRIDGE_HOLD_NOTE_TEST_PAUSE` stops an automatic Resume after it has read an item as held and before the lift, for the race test.
- `docs/configuration.md` "Bridge hold notes": the conditional Resume, refusal of other words, away posture, interrupted retry, and the rollback order (sender off, drain or set aside waiting `if-auto` notes).
- Tests run once each, all passing: the six new cases in `tests/fm-bridge-hold-note.test.sh` (the twelve earlier cases passed in the same full run), `tests/fm-bridge-move-note.test.sh` whole (now also showing the old check's Resume leaves a Park in place as a recorded no-op), and the new `test_answer_if_auto_lifts_only_the_named_owner` in `tests/fm-captain-hold-lifecycle.test.sh`.
  Shellcheck on the changed files: no new findings.
- Older-version proof: the only record this item changes is `state/bridge-hold-applied/ids`; the previous version's skip rule (fields 1 and 2 only) applied to lines this version writes skips the applied and older ids and applies a newer one.
- Tried and failed: a first version of the own-hold test asserted an empty wake queue, but the Park in its setup wakes firstmate by design; the queue is now cleared after setup.

## Review round 1

- [x] R1.1. critical: `bin/fm-bridge-hold-note.sh:351` — Any newer ledger entry for the spec suppresses the older note, even when the newer note changed nothing. A delayed plain Hold can be acknowledged without taking ownership after a newer automatic no-op; the next matching Resume can then lift the hold the person meant to keep. Conversely, a newer no-op from a different check can silently discard a delayed or retried Resume that still owns items. The filter ignores verb, owner and outcome; its test covers a newer effective replacement, not a newer no-op (`tests/fm-bridge-hold-note.test.sh:365`).
- [x] R1.2. critical: `bin/fm-bridge-hold-note.sh:281` and `:419` — Park and plain Hold decide that an automatic owner is replaceable before acquiring the task lock, then call an unconditional Hold. A decision can replace the automatic hold between those operations; Park can overwrite that decision and Unpark can then release the replacement, or plain Hold can erase the decision's card. The shared Bridge lock does not serialize direct decision holds; `bin/fm-captain-hold.sh:1782` acquires the task lock but `:1792` only checks existing ownership for the automatic writer, not for a takeover.
- [x] R1.3. critical: `bin/fm-captain-hold.sh:1866` and `:1883` — An interruption between committing the hold and writing its owner creates a permanent ownerless stop: a Hold retry treats it as already held (`:1792`), and Resume acknowledges a missing owner as a no-op (`:2069`; `bin/fm-bridge-hold-note.sh:445`). The timed-out isolated test actually left `x1` with a stamped captain hold in the fixture backlog during its initial automatic Hold, with no owner sidecar or applied ID. A sidecar write failure has the same gap. Recover only a demonstrably matching interrupted placement without claiming a human hold.
- The other twelve points are fixed too: they are described in the pull request.

## Session 4 (review round 1)

Fixed all fifteen findings; each has its own commit.
- R1.1: the older-note rule now keeps order per stream (the person's plain notes, and each check's notes, read from the applied record's `auto:<id>` field). A newer note of another stream, even a no-op, never hides an older one; ownership under each item's lock settles cross-stream order. Two cross-stream rules stay: an automatic Hold older than a later applied plain Resume is skipped, and a plain Resume leaves an item whose automatic owner was placed by a later message.
  Decision: a delayed older automatic Resume after a plain Hold took over is now applied as a recorded no-op (`lifted=0 kept=1`) instead of skipped; the hold stays either way.
  Known limit, recorded: when the person's Hold and Resume bracket a check's Hold but the Resume arrives after it, the check's Hold finds the item held and keeps it, then the Resume lifts it, so the item ends free where the true order would leave the check's hold; this can lose a check's hold, never the person's.
- R1.2: `fm-captain-hold.sh hold --keep-other-holds` decides under the task's lock that an open captain hold is only an automatic one before taking it over (exit 3 otherwise). Plain Hold and Park use it; Park no longer reads first.
- R1.3: the automatic owner is written before the hold lands, bound to the stamp just written and the reason about to be stored; a failed placement keeps its record, and a retry of the same check and message whose record matches the open hold's reason finishes it (stamp not compared, because a failed placement restores the body without it). Any other hold through the script removes the record, so the retry never claims another's hold.
- Redelivery: `fm-inbox.sh` hands a still-pending Bridge note to the handler on every delivery, before the already-announced short-circuit.
- Read errors: a probe that cannot tell (exit 2 from `open`, or from `owner`, which now exits 2 when the task cannot be read) fails the note; nothing is removed or recorded.
- Applied record: a failed append to the applied record fails the note.
- Unpark: `hold --park <move-id>` appends the tag itself and records `{set, reason, park}` in `hold-owner.json`; every other hold stores `[move` as `(move`; Unpark uses `answer --release --if-park`, which needs the record to match the open hold, or, with no record at all (a Park from before records were kept), the tag.
  Older-version readability: the version before never reads `hold-owner.json` and still lifts a Park by its tag, which this version keeps writing; this version reads a Park record as no automatic owner.
- More tests: tests for an external (non-captain) hold, both items' owner and message across a restart and both after takeover, missing and malformed message ids on automatic Hold and Resume, and a stale owner with the same reason and a different stamp.
- Tests run once each: every new and changed case in `tests/fm-bridge-hold-note.test.sh` and the rest of that file, the park and unpark cases of `tests/fm-bridge-move-note.test.sh` plus the new `test_unpark_lifts_only_its_own_park_occurrence`, `tests/fm-inbox.test.sh`, `tests/fm-captain-hold-card.test.sh`, and `tests/fm-captain-hold-lifecycle.test.sh` except `test_hold_reason_round_trips_awkward_characters` (the environment failure noted in session 2). Shellcheck on the changed files: no new findings.
- Tried and failed: the first kill-after-hold test killed the hold script's parent (bash runs the last command of a subshell with exec); it now walks up to the hold script itself.

## Fix check of round 1 (session 4, continued)

The fix check named two points as not fixed (R1.3 and the Unpark fallback); both are settled.
- R1.3: the retry now compares the hold-set stamp too. The owner record is written as `pending` just before the hold and finished (no `pending`) after it; a pending record grants nothing (`owner`, `--if-auto` and `holds.json` ignore it), and only the same check and message's retry, matching the hold's own stamp and reason, finishes it. When the backlog reports a failure, the hold script reads the task back: an automatic placement that did not land restores the earlier record and body; one that landed, or cannot be read, keeps its stamp and pending record for the retry. Any other hold that fails after it may have landed drops the owner record instead of restoring an older automatic one.
  Tests (in `test_an_interrupted_automatic_hold_keeps_its_owner`): a kill after landing and a failure after landing are both finished by their retry; a decision placed meanwhile, a hold written straight into the backlog with the same reason after a placement that did not land, and a person's hold with the same reason that lands and then fails are never claimed.
  Residual, stated in the pull request: a hold written straight into the backlog with the automatic hold's exact reason, in the moment after a placement was killed before its hold landed, is indistinguishable from that placement and its retry would finish it; captain holds are placed only through the hold script, which removes the record.
- Unpark: with no owner record, an Unpark lifts a hold only when its whole reason is the one a Park writes (`Bridge Park: the captain parked <spec> from the Bridge [move <id>]`), not one that merely contains the tag. Older Parks still need this path: live homes may hold Parks placed before records were kept. Test: an older decision with no record whose reason contains the tag stays held; an older Park's own hold is still lifted.
- Tests run once each: the two changed cases, plus the cases that rely on the owner record (`test_an_unrecorded_note_is_not_acknowledged`, `test_a_stale_owner_never_owns_a_later_hold_with_the_same_reason`, `test_auto_hold_records_its_owner_across_a_restart`, `test_reason_text_never_grants_an_owner`, `test_park_takes_over_an_automatic_hold`, `test_unpark_lifts_only_a_hold_still_tagged`, `test_park_and_unpark_hold_only_their_own_hold`, `test_answer_if_auto_lifts_only_the_named_owner`); all pass. Shellcheck: no new findings.

## Second fix check (session 4, continued)

- R1.3: a Hold that landed but stopped with a pending owner could be stranded: the same check's newer Resume lifted nothing (a pending record grants nothing) and was recorded, so the Hold's retry was then skipped as older. Now the Resume passes its own message id (`answer --if-auto <check-id> --auto-message <message-id>`), and a pending record counts for it when it names the same check, an earlier message, and the hold's own stamp and reason. Any hold placed since removes or mismatches that record, so it is never lifted.
  Test `test_a_newer_resume_lifts_its_check_stranded_hold`: failed before the change ("the check's newer Resume left its own stranded hold"), passes after; it also shows a decision placed between the stranded Hold and the Resume stays.
  Tests that cover it, run once each, all pass: that test, `test_an_interrupted_automatic_hold_keeps_its_owner`, `test_auto_resume_lifts_only_its_own_hold`, `test_auto_resume_after_takeover_between_read_and_apply`, `test_partial_resume_retry_finishes_without_lifting_a_new_hold`, `test_a_stale_owner_never_owns_a_later_hold_with_the_same_reason`, `test_answer_if_auto_lifts_only_the_named_owner`. Shellcheck: nothing new.

## Review round 1 fix check

- [x] F1.3. A newer Hold from the same check could record a no-op against the pending hold, so the original Hold's retry was skipped as older and its owner stayed unfinished.
  Fix: an automatic Hold that finds the task held now checks, under the task's lock, whether the open hold is its own check's placement from an earlier message left pending (same check, earlier message, the hold's own stamp and reason); if so it finishes that record unchanged (only `pending` goes, the earlier message stays) and still holds nothing more (exit 3, recorded as a no-op).
  A hold anyone placed since removes or mismatches the record, so it is never claimed; another check's Hold never finishes it.
  Test `test_a_newer_hold_finishes_its_check_stranded_hold`: failed before the change ("expected 'chk 1', got ''"), passes after; it also shows another check's Hold leaves the record pending and a decision placed in between is never claimed or lifted.
  Tests run once each, all pass: that test, `test_a_newer_resume_lifts_its_check_stranded_hold`, `test_an_interrupted_automatic_hold_keeps_its_owner`, `test_auto_hold_never_takes_over_another_hold`, `test_auto_hold_records_its_owner_across_a_restart`, `test_a_stale_owner_never_owns_a_later_hold_with_the_same_reason`, `test_duplicate_hold_after_resume_changes_nothing`. Shellcheck on the changed files: no findings.
  Older-version readability: the record format is unchanged; the version before never reads `hold-owner.json`.

## Second fix check of round 1

- [x] R1.1. A delayed plain Hold must take over a pending automatic hold even when a newer note for the spec changed nothing, so the owning check's next Resume cannot lift it.
  Ruling (architect-ripplez, question 37978): a plain Hold is skipped as older only when a later applied plain note decided that hold; a note that changed nothing never hides it; a delayed plain Hold always takes over a pending or finished automatic hold.
  Fix: `owner --placed` and `--keep-other-holds` count a `pending` owner record that matches the open hold's stamp and reason as the check's; the handler's plain Hold and plain Resume use it. Plain notes record `decided=<0|1>`, and the older-note rule ignores a `decided=0` plain note (a record without the field, from the version before, still counts as deciding). `owner` now exits 1 rather than jq's 4 when a record does not match.
  Tests, each failed before its change: `test_a_delayed_plain_hold_takes_over_a_pending_automatic_hold` (another check's no-op in between, pending owner), `test_only_a_deciding_plain_note_hides_a_delayed_plain_hold` (the ruling's exact sequence with the person's own no-op Resume: still held, hold shows the person; then the person's Resume that took effect: delayed Hold skipped, item free).
  Older-version readability: the version before reads only the first two fields of an applied line, and never reads `hold-owner.json`.
- Test scripts at the new head, each run once, one at a time under `nice -n 19`: `tests/fm-bridge-hold-note.test.sh` 29 of 29 pass; `tests/fm-bridge-move-note.test.sh` 23 of 23; `tests/fm-captain-hold-lifecycle.test.sh` 43 pass, with `test_hold_reason_round_trips_awkward_characters` failing as it has on this machine since session 2 (it reads the session-start report and fails the same way on the commit before this build's changes; it touches no code changed here), so the rest of that file was run with that one case left out. Shellcheck on the changed files: only the SC1091 info note that was there before.
- R1.3's last case (a direct backlog edit with the same reason after a crash) is accepted by the ruling, not changed; the PR body's "Accepted" section records it.

## Last good commit

The review round 1 commits (see `git log`).
