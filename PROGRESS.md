# Progress

Spec: https://github.com/jjtylr/ripplez/issues/708 (a build stops once three of its sessions have finished nothing, counted in total).
One session, built in this repository.

## Plan

### 1. Empty sessions are counted in total
- Approach: `fm_session_runner_close` (bin/fm-session-runner-lib.sh) decides if the closing session is empty (building or review phase, not a climb, no newly passed item, not closed as `all-passing` or `pr`) and keeps the numbers in the run record's `empty_sessions` (comma list). Each row gains `empty` (the count after it, `null` for plan rows) and `go_on: true` on the first session after a go-on (`resumed_session` is written when a session consumes the go-on grant). A run record with no `empty_sessions` is an empty list, so live runs start at zero on upgrade. Planning keeps `idle_streak` and `max-idle-sessions` unchanged.
- Decision: a climb's review round keeps the old rule, so `empty` is `null` for climbs and the old streak and caps still run for them.
- Test: D1 cases in `tests/fm-session-runner.test.sh` (empty, passed, empty, passed, empty; usage-limit close; review before its checklist; planning).
- Risk: none

### 2. One step-up, then the stop
- Approach: in the session-end judgement a step-up is due when the closed session is the second empty one (count 2, last entry is this session, step not yet spent) and its item still fails and a model above exists; the next session runs one model up for that item (`stepped=<item>`). At count 3 the build stops through `_fm_sr_stop_architect` with "three sessions finished nothing: sessions a, b and c; items x still failing". The stop sits after the floor-unmet check so that stop is named first. If firstmate already started the next session (outside relaunch), the stop is made at that session's end and names it.
- Decision: a step-up kept by a token stop (`due_step`) is dropped, with a `step_note` shown in the report, when the item passed, no model is above, or a session started outside the runner first.
- Test: D1 step-up cases (empty, empty; step-up passes; item passed outside; token stop with a step-up due then go-on; outside relaunch at the third close).
- Risk: none

### 3. No session limit and no hours limit; one token limit per grant
- Approach: the session and hours checks now run only for a climb's review round. Builds ignore `max_sessions`/`max_hours` (still read). The spec's `Planned:` no longer writes them. Go-on sets `max_tokens` to the tokens used so far plus `max-tokens`, empties `empty_sessions`, clears `stepped`, and takes no session count (`--sessions N` is accepted and ignored). The report drops the limits and lists the empty sessions.
- Test: D1 (a build passing every session crosses Planned sessions, `max-sessions=2` and `max-hours=1`; go-on with and without `--sessions`; an older stop refused; three more empty closes stop again).
- Risk: none

### 4. The text matches
- Approach: the runner's header comments, `fm-session-runner.sh` help, `docs/configuration.md` (spec lines, step-up rule, stop rule and records section, `session-runner` keys, go-on answer), `docs/scripts.md`, and the stop question's answers and wake text name the new rule.
- Test: the stop-question assertions in the test file (answers text) and the whole file passing (D2); D3 is the measurement on the pull request.
- Risk: none

## Done when

- [x] 1. Empty sessions are counted in total
- [x] 2. One step-up, then the stop
- [x] 3. No session limit and no hours limit; one token limit per grant
- [x] 4. The text matches

## Notes

- Items 1 to 3 are tangled in one function (the session-end judgement) and are built together.
- Judgement call: only a close as `all-passing` (every item passes, no PR) is exempt from being empty. A review round closed by the worker's done line with no newly passed item counts as empty, because the spec's own 12 Dec table (2846) counts those rows. A close by `pr` finishes the run, so this changes only the count carried into a later review round.
- Judgement call: the climb review round keeps today's caps and streak (`climb=1` in the run record), as the spec says climbs are out of this change.
- Judgement call: the hours bookkeeping (`blocked_secs`, `hours_from`) stays, because a climb's review round still uses it.
- Tests that used the session or hours cap as a quick stop now stop on the token limit (`max-tokens=100`) or on three empty sessions; tests about gaps and re-checks clear `empty_sessions` between sessions so the rule does not stop them.
- D3 is a measurement over copies of the three homes' `sessions.jsonl` files; its table is on the pull request.
