# ripplez #594 session 2: Firstmate's holds, stops and silent homes reach Josh

Spec: https://github.com/jjtylr/ripplez/issues/594.
This branch builds item 5 only.
Items 1-4 are session 1's, in jjtylr/ripplez.

## Plan

**Item 5, two small file additions**, both behind the per-home `config/bridge-signals` flag.
`fm-captain-hold.sh hold --on` records who a hold waits on, `state/holds.json` and the ledger wait carry it with the task's spec, a Bridge Hold writes `parked`, and `fm-captain-hold.sh classify` records the holds already open.
`fm-wake-drain.sh` and `fm-watch.sh` write `state/heartbeat.json`.

Test: `bin/fm-test-run.sh tests/fm-bridge-signals.test.sh`

**Item 6, live check**, is firstmate's after both pull requests merge.

## Done when

- [x] 5. Two small file additions.
- [ ] 6. D6 (live, both merged).
