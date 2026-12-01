# Climb mode, pull request 1: script-scored climbs

Branch `fm/fm-climb-mode`, task `fm-climb-mode`.
The instructions are `/Users/josh/code/jeeves/data/fm-climb-mode/launch-brief.md`.
The format is `/Users/josh/code/jeeves/data/fm-climb-mode/format-proposal.md` as changed by `/Users/josh/code/jeeves/data/fm-climb-mode/architect-reply.txt` (the reply wins where they differ).
Every session loads `firstmate-coding-guidelines` before editing, runs library code under `bash` explicitly, and runs only the session-runner tests plus `bin/fm-lint.sh` on the changed scripts.

## Where the Done-when items come from

The brief has no numbered Done-when list.
The items below are its "Scope of this PR" list in its own order, with the documentation and the end-to-end test it names as items 9 and 10.
Each item's test goes in `tests/fm-session-runner-climb.test.sh` (new, same harness style as `tests/fm-session-runner.test.sh`, sourcing `tests/lib.sh`), except where the entry says otherwise.
`tests/fm-session-runner.test.sh` must keep passing unchanged after every item.

## Done when

- [x] 1. Spec reader for climbs
- [x] 2. Private records and the locked scorer
- [x] 3. Dry run
- [x] 4. Script-scored rounds with keep or undo
- [x] 5. Stop rules and endings
- [x] 6. Climb instructions
- [x] 7. Climb board with a score chart
- [x] 8. Report fields
- [x] 9. Documentation
- [x] 10. End-to-end dry climb on a toy scorer

## Review round 1

The findings as `/Users/josh/code/jeeves/data/fm-climb-mode/review-1.md` numbers them.

- [x] R1.1. critical: `bin/fm-climb-lib.sh:233–249`, `bin/fm-session-runner-lib.sh:1126–1130,1150–1155`: Condition A is not enforced. The builder gets an unrestricted Pi shell and filesystem tools under firstmate's UID; the fence only prepends three command shims and removes selected GitHub/Herdr variables, not ambient credentials, network access, or reads outside its worktree. The transcript check at `bin/fm-climb-lib.sh:736` is after the read and recognizes only the private directory's spelling, not the scorer prompt (including the private note, written to task data at `:358–360`) or its transcript. The intended firstmate-only publisher exists, but the worker is not prevented from reaching GitHub or the Bridge. The stand-in at `tests/fm-session-runner-climb.test.sh:302–305` only tests PATH lookup and `GH_TOKEN`.
- [x] R1.2. critical: `bin/fm-climb-lib.sh:385–420,530`: The fingerprint can stay unchanged when the executable scorer changes. Dry-run validation accepts an executable symlink, but the lock lists only `find scorer -type f` and skips all symlinks. A scorer delivered as a symlink plus the required regular patch files passes the manifest's nonempty check; neither the link nor an external target is pinned, although `:461` executes through the link. Restrict scorer artifacts to the supported file types and fail closed on manifest/read errors.
- [x] R1.3. critical: `bin/fm-climb-lib.sh:1116–1143,1152–1160`: The held-back check grades the recorded `best_rev`, but the delivery note sends the worker to publish whatever is now on the task branch. No check binds current HEAD/branch tip or the published head to that revision; `_fm_sr_relaunch` only records its `tip` argument as `base` (`bin/fm-session-runner-lib.sh:1344–1345`). If the branch moves after the visible verdict or an undo fails (only appended to `why` at `bin/fm-climb-lib.sh:790–797`), a different, potentially worse commit can be shipped on the strength of the old commit's result.
- [x] R1.4. critical: `bin/fm-climb-lib.sh:669–674,725–742`: Undo can lose work it claims to preserve. The runner commits only when HEAD is still on the task branch, and takes the recovery ref from the task branch tip, not actual HEAD. If the builder detaches or switches branches with edits, checkout is forced and cleanup removes untracked files without first snapshotting those edits; the saved ref can be absent or point to the previous best. Preserve the actual candidate before destructive cleanup, and stop immediately if restoration fails.
- [x] R1.5. critical: `bin/fm-climb-lib.sh:370–379,714–723,894–914,1194–1221`, `bin/fm-session-runner-lib.sh:366`: The hours and token limits are after-the-fact round checks, not hard caps. Scorer creation, the retry, dry run and held-back have no remaining-budget check; a builder/scorer gets a full configured timeout even with seconds left; a target hit takes precedence over an already-exhausted budget. Missing usage is charged as zero, and fractional hours are rounded up. The cap fixture at `tests/fm-session-runner-climb.test.sh:850–853` starts from 499,900 of 500,000 tokens and accepts a further 127-token worker before stopping. Enforce the remaining wall time across all phases and either enforce worker spend or refuse/stop when it cannot be bounded or accounted for.
- [x] R1.6. critical: `bin/fm-session-runner-lib.sh:450–452`, `bin/fm-climb-lib.sh:539–559`: The slow-scorer gate treats a mention of approval as approval: e.g. `Josh's yes is still required before slow scoring` sets the same flag as actual consent. Only the first successful visible reading is checked for time, so a fast first sample followed by a slow visible repeat can also start an unapproved climb. Use an explicit affirmative gate and apply it to the visible timings that determine whether the normal round scorer is slow.
- [x] R1.7. critical: `bin/fm-climb-lib.sh:461–495,767–776`: A failed scorer can produce a keep or held-back pass. Only exit 124 is rejected; an apparent all-pass `SCORE` line followed by an error or signal still becomes a valid reading. For each floor the last matching verdict wins, so a contradictory `fail` then `pass` also succeeds. Require a successful, complete, unambiguous reading before accepting a gain, and use the parsed floor verdicts, not exit failure, to represent a completed failing test.
- [x] R1.8. critical: `bin/fm-climb-lib.sh:550–562,900–902`: Start floors are read only on the first visible sample. The second visible reading and both held-back baselines supply scores but discard `failed`, so calibration can pass a start that demonstrably fails its floor. The averaged visible baseline can then enter held-back on an unchanged round if it already meets the target. Require all baseline samples used to qualify the starting version to pass their floors.
- [x] R1.9. critical: `bin/fm-climb-lib.sh:745–755`, `bin/fm-session-runner-lib.sh:470–478`: The scope check is not reliable on valid Git paths. `git diff --name-only` emits quoted names for non-ASCII paths by default, so legal edits under `May change` can be rejected instead of matched against literal names. `Locked: .`/`./` is accepted but the matcher at `bin/fm-climb-lib.sh:623–629` checks literal `.` or `./...`, so it locks nothing; and a failed `git diff` is treated as an empty path list. Use NUL-delimited raw paths, handle root consistently or reject it explicitly, and refuse to score on diff errors.
- [x] R1.10. critical: `bin/fm-session-runner-lib.sh:1379–1384,1728–1730`, `bin/fm-climb-lib.sh:1221–1222,1244–1268`: A delivered climb cannot run the session runner's review-fix rounds. `review` succeeds and queues `phase=review, review_pending=1`, but every tick still dispatches to `fm_climb_task`; its phase switch echoes `review` and exits instead of ever relaunching a fix worker. Neither the existing review tests nor the climb delivery test exercise that handoff.
- [x] R1.11. critical: `bin/fm-session-runner-lib.sh:1377–1384`, `bin/fm-climb-lib.sh:188–195`: The spec snapshot is not authoritative for routing. Each tick re-reads the live brief before consulting the climb record; replacing the brief with a different Build shape can stop dispatch or route an active climb into the item runner, even though step parameters use the saved copy. Route an already-started climb from its run record until it reaches a terminal state.
- [x] R1.12. critical: `bin/fm-session-runner-lib.sh:272,581,1118–1125`, `bin/fm-climb-lib.sh:354–357,707–710,833–840`: The accepted `Models: firstmate's rules` format selects neither model. Both workers get an empty model and fall through to the task harness's ambient default, not a resolved firstmate rule; a Pi account pin refuses the empty model outright because it lacks a provider. Resolve and freeze both concrete profiles before starting, or explicitly refuse the form until supported rather than accepting it and launching on ambient defaults.
- [x] R1.13. critical: `bin/fm-climb-lib.sh:1099–1100` versus `:968`: The page redacts the private folder path, but the Bridge publish note uses the unredacted stop status. A lock-break reason from `:414–419,897–898` can therefore send that path to the board metadata. Reuse the same scrubbed status for both surfaces.

## Review round 2

The findings as `/Users/josh/code/jeeves/data/fm-climb-mode/review-2.md` numbers them.

- [x] R2.1. partial: R1.1 `bin/fm-climb-lib.sh:299–338`: Direct reads of this run's private records are now blocked for the builder, but the sandbox uses `allow default`, leaves paths outside a short denylist readable and writable, retains ambient environment and Claude's keychain access, and permits arbitrary TCP 443. This does not confine the builder to its worktree, protect a linked worktree's shared Git metadata, or exclude authenticated GitHub/Bridge access outside the tested binary and port. `tests/fm-session-runner-climb.test.sh:733–774` checks specific denied paths and one non-HTTPS port, not those boundaries.
- [x] R2.2. critical: `bin/fm-climb-lib.sh:631–640`: Scoring grants the whole scoring process read and write access to `$dir`, including held-back cases, broken copies, results and the spec snapshot; when a scorer runs project tests or candidate code, those children inherit that same access and HTTPS egress. The direct builder fence never applies to that execution, and the later scorer-file hash check cannot detect reads or changes outside `scorer/`.
- [x] R2.3. partial: R1.3 `bin/fm-climb-lib.sh:1439–1454,1616–1627`, `bin/fm-session-runner-lib.sh:1456–1466`: Initial delivery checks the local tip and one remote branch, not the actual reported pull request, so it can accept the wrong pull request when that branch is at `deliver_rev`. Also, the now-working review-fix path can push a different head and mark it finished without re-scoring; `bin/fm-pr-merge.sh:1150–1160,1905` pins the current forge head, not the scored head. Verify the reported forge head, and require a score for the exact revision allowed to land.
- [x] R2.4. partial: R1.5 `bin/fm-climb-lib.sh:410–445,513–523,631–646,1550–1563`: The token monitor observes usage only after the model has spent it; `tests/fm-session-runner-climb.test.sh:1059–1063` still spends 127 tokens with 100 left, although it now voids the round. The wall cap also admits the scorer after a private-note wait without a fresh phase check, forces at least one second even with no time left, and computes the scoring allowance from before the unbounded archive/setup but starts the timeout afterwards. Reserve or enforce spend before a call, and use one deadline covering setup through final scoring and acceptance.
- [x] R2.5. partial: R1.4 `bin/fm-climb-lib.sh:898–923,978–995`: Undo now saves actual HEAD and the worktree, but not the actual index. If a worker stages new contents and then restores the on-disk file to HEAD before it fails, the fresh index seeded from HEAD sees no change, so no recovery ref is written; the real `git add -A` and then forced undo discard the only staged copy. Preserve the real index as well as worktree state before destructive cleanup.
- [x] R2.6. critical: `bin/fm-climb-lib.sh:604–611,780–784,829–840,1045–1055,1484–1493`: The midpoint and noise are rounded to ten significant digits before comparison. With two identical higher-is-better starting readings of `1.00000000049`, the stored best is `1` and noise is `0`, so `1.00000000010` is kept despite being worse than both baseline readings. The same rounding can turn a held-back regression into a pass. Keep sufficient precision for decisions and round only for display.
- [x] R2.7. critical: `bin/fm-climb-lib.sh:627–635`: A `git archive` export is not necessarily the committed checkout being delivered. Git honors `export-ignore` and `export-subst`; on an ordinary repo with export-only attributes, a scorer can miss a tracked file or measure transformed content, and the runner can accept a commit that fails its floors in a normal checkout. Materialize the tracked tree without export transformations or refuse affected trees.
- [x] R2.8. critical: `bin/fm-climb-lib.sh:660–665,1479–1481,1389–1410`: A malformed held-back verdict includes the unexpected field verbatim in `why`; held-back failure sends that reason to the board page and publish note. A scorer that inadvertently leaves case details in a malformed field can therefore publish them, even though the directory path is scrubbed. Keep raw scorer diagnostics private and publish only fixed error categories.
- [x] R2.9. partial: R1.9 `bin/fm-session-runner-lib.sh:474–485`, `bin/fm-climb-lib.sh:849–856,1020–1026`: The raw Git diff, root lock and failure handling are fixed, but valid locked paths can still disappear or never match: the `none` sentinel is tested after stripping underscores (so a backticked `__none__` is treated as no lock), and internal `./` or repeated `/` are accepted but do not match the canonical Git path. Normalize or reject noncanonical paths and distinguish the sentinel from literal paths before scope checks.
- [x] R2.10. critical: `bin/fm-session-runner-lib.sh:360–370`: `Limits:` uses unanchored searches and validates only that at least one part matched. For example, `Limits: 2 rounds, .5 hours` becomes five hours, and `Limits: 2 rounds, 500k toknes` silently expands the intended token cap to 20M. Defaults should apply only to omitted parts; reject unreadable or duplicate parts instead of extracting numeric suffixes or defaulting them.
- [x] R2.11. partial: R1.6 `bin/fm-session-runner-lib.sh:451–459`, `bin/fm-climb-lib.sh:759–811`: All visible calibration timings now contribute, but the approval suffix is a denylist, not an affirmative grammar: `Slow scorer: Josh's yes expired` still sets the gate. Match only the affirmative line and a defined optional date or verified approval record.

## Plan

### Design in one page (read this first, every session)

A climb is a ship task firstmate spawns as usual from a `bin/fm-brief.sh --spec-build` brief whose spec says `Build shape: climb — script: <why>`.
The task's own interactive worker never builds: its brief's climb part (item 6) tells it to end its first turn at once and, later, to open the pull request when a session note says the climb reached its target.
Firstmate's runner (`bin/fm-session-runner.sh tick`) drives everything between: it starts the scorer worker, runs the dry run, runs each round's builder, scores, keeps or undoes, and stops.
Every long step runs detached, as the quick check does, so a tick never blocks.

Decision: rounds run as headless one-shot workers the runner starts itself, not as relaunches of the task's window.
Reason: condition A requires a builder that gets only the `### Builder` subsection and its worktree, with no `gh`, no `board.py` and no Bridge; the runner controls a headless run's prompt, tools and environment completely (the same way `_fm_sr_check_command` builds the quick check), while a relaunched window keeps its full brief and fm-spawn's launch flags.
The task window stays the delivery worker because it already carries the delivery contract (mode, branch, PR rules) and the existing finish path (`done` line or recorded PR) then works unchanged.

Decision: the climb engine lives in a new `bin/fm-climb-lib.sh`, sourced by `bin/fm-session-runner.sh` and by `bin/fm-session-runner-lib.sh`'s callers; the spec reader stays in `bin/fm-session-runner-lib.sh`.
Reason: the brief says to extend that reader, and the runner library is already about 1400 lines; the engine is a separate concern with its own header as owner.
Item 1 checks how `bin/fm-lint.sh` finds roots so the new file is linted (it is a `bin/*.sh` file, so shellcheck must pass).

Decision: the run record stays `state/<id>.session-runner` (key=value through `fm_session_runner_set`) with `climb=1` and phases `climb-note`, `climb-scorer`, `climb-dryrun`, `climb-round`, `climb-heldback`, `climb-deliver`; the private folder holds the climb's own files.
Reason: the existing pass, stop, wake and report paths already read that record.

Private folder (proposal section 2), under `$DATA/climbs/<repo>/<issue>/`:

```
spec.md        the brief as it was when the climb started (the runner's copy of the spec)
note.md        the architect's private note, filed by firstmate (required when Held-back rule: private note)
start/         a clean copy of the starting commit (git archive), for the scorer worker to read
scorer/        score (executable), worse.patch, broken-<floor>.patch per floor, anything else it needs
lock           "<sha256>  <path>" for every file under scorer/
results        one JSON line per scoring: round, kind (dry, round, heldback), rev, score, floors, seconds, kept, why, tokens
task           the task id that owns this folder; another task finding it stops with a reason
```

`<repo>` and `<issue>` come from the brief's `Spec: https://github.com/<owner>/<repo>/issues/<n>` line (the same grep `fm_session_runner_review` uses); without one, `<repo>` is the project's basename and `<issue>` the task id.

Scorer contract (what the scorer worker must deliver, and what every later step relies on):

- `scorer/score <copy-dir> <visible|held-back>` prints, as its last stdout line, `SCORE <number>; <floor>=pass|fail; ...` naming every Floor of the spec.
- `scorer/worse.patch`: a `git apply`-able patch to the starting commit that must score worse.
- `scorer/broken-<floor>.patch`: one per floor, which must make that floor fail.

Decision: worse and broken copies are patches applied to a fresh clean copy, not full copies.
Reason: small, fingerprintable, and every scoring then starts from `git archive <rev>` into a new temporary folder, which is the "fresh clean copy" the proposal requires without touching the worktree pool (no `git worktree`).

Every scoring (`fm_climb_score <rev> <visible|held-back> [patch]`): verify the lock, `git -C <worktree> archive <rev> | tar -x -C <tmp>`, apply the patch if any, run `scorer/score` under `fm_run_timed`, time it, verify the lock again, parse the last `SCORE` line, delete the temporary folder.
A lock mismatch before or after stops the climb; an unparseable line or a missing floor name is a void reading.
Only the score line and floor names ever reach the builder; scorer output and failure text never do.

Headless worker command (`_fm_climb_worker_command <config> <model:effort> <role> <prompt> <cwd>`, modeled on `_fm_sr_check_command`, same account-pin handling):

- Harness: the first profile in `config/crew-dispatch.json` whose `model` equals the named model, else the task's own harness from its meta. Reason: AGENTS.md forbids inferring a harness or provider from a model's name; the dispatch config is the home's own catalog evidence.
- Claude: `claude -p --restricted --tools 'Read,Edit,Write,Bash,Grep,Glob' --disallowedTools 'Bash(gh:*)' 'Bash(gh-axi:*)' 'Bash(*board.py*)' --strict-mcp-config --no-session-persistence --output-format stream-json --verbose` plus the home's permission flag (`config/claude-permission-mode`, as fm-spawn reads it), `--model`, `--effort`, prompt on stdin, cwd the worktree (builder) or the private folder (scorer). Verify each flag against `claude --help` when building; drop any the installed version lacks and say so in the notes.
- Pi: `pi -p --no-session --no-extensions --no-skills --no-prompt-templates --no-context-files --tools read,bash,edit,write,grep,find,ls --mode json`, with provider and model as the quick check passes them.
- Environment for both: `env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u` the Herdr variables, `GH_CONFIG_DIR=<empty temp dir>`, and `PATH=<deny dir>:$PATH` where the deny dir holds `gh`, `gh-axi` and `board.py` shims that print a refusal and exit 1.
- Its stdout (the session record) is saved to `data/<id>/climb/r<round>.jsonl` (task data, never shown to the builder) and read for tokens (Claude: the `result` event's `usage`; Pi: the summed `usage` of its message events; build both readers against a captured real line, and tests feed stub lines) and for the leak check.
- Leak check (proposal section 2, recommended there): a round whose session record contains the private folder's path, or `data/climbs`, is void and undone.
- This is not a hard wall (same Mac user); the docs say so, as the proposal does.

Detached steps: a tick that finds a climb task starts `fm-session-runner.sh climb <task-id>` with `nohup` (as `_fm_sr_start_checks` starts checks) unless `state/<id>.climb.lock` is held; that command takes the lock, does exactly one step for the current phase, records the outcome in the run record, and exits.
Test seam: `FM_CLIMB_INLINE=1` makes the tick run the step in the foreground so tests stay deterministic, and `FM_CLIMB_WORKER` names a stand-in for the headless worker (tests put a stub script there, as `tests/fm-session-runner.test.sh` stubs `pi`).

### 1. Spec reader for climbs

Approach: extend `fm_session_runner_spec` and add `fm_session_runner_climb <brief>`; change `fm_session_runner_mode` to return `climb` (spec build section present and shape climb) or `unscaffolded` (shape climb without the section).
Lines and what they print (key=value, as today):

- `Build shape: climb — script: <why>` -> `shape=climb`, `climb=script`; `climb — judged: <why>` -> `climb=judged`. Accept the em dash (the architect's change 1), and also an en dash or a spaced hyphen, as the range already does, because specs are hand-typed. `climb` with no readable kind prints `error=the Build shape line says climb but not script or judged`.
- `Models:` gains `scorer <model> <effort>` (-> `scorer=`) and `judges other family` (-> `judges=other-family`; any other judges value is an error). A climb has no `plan` model, so the "names no plan model" rule stays session-by-session only. `Models: firstmate's rules` still prints `models=rules`.
- `Planned:` also reads `<r> rounds` (-> `rounds=`); its sessions and hours keep today's meaning (architect's change 2: it stays the estimate ripplez's usage parser reads). A climb never takes caps from Planned.
- New `Limits: 10 rounds, 6 hours, 20M tokens` line -> `limit_rounds`, `limit_hours`, `limit_tokens`, each defaulting to 10, 6 and 20000000 when the line or the part is absent. Tokens accept `20M`, `20 million`, `1.5M`, and a plain number. Hours accept decimals and round up as Planned's do.
- Done-when items (from `fm_session_runner_spec_items`): `Target <name>: <number> or <lower|higher>` -> `target=<name> <number> <lower|higher>`; `Floor <name>: <text>` -> `floor=<name>` (one key per floor, so print them as repeated lines and read them with a helper that returns all values); `Held back: improves` -> `heldback=improves`. Names are one lowercase word with hyphens.
- Keys under the `## Climb` heading, read only there and its `### Builder`, `### Scorer`, `### Judges` subsections, one line each: `Goal`, `Score` (`<name>, <unit>, <lower|higher> is better`), `May change`, `Locked`, `Screen`, `Measures`, `Held-back rule`, `Capture`, `Work`, `Criterion <name>`, `Examples <name>`, `Requirements`, `House rules`.
- Path lines (`May change`, `Locked`) are read from the raw brief, not through `_fm_sr_plain`, so `__` and `**` survive (only leading list/quote markers and surrounding backticks per path are stripped). Split on `;`. A path with `*`, `?` or `[` is an error ("no wildcards", per the writing rules); a path with `..` or a leading `/` is an error.
- Under the `## Gates for release` heading: `gate_slow_scorer=1` when a line under that heading names the captain's or Josh's yes and the scorer or scoring (case-insensitive `josh|captain`, `yes`, `scor`). Decision: a loose match, because the architect's rule is only "names Josh's yes" and no format exists yet; the docs give one example line.
- Validation (`fm_session_runner_climb_check`): prints `error=<why>` for the first missing required line: Build shape, Models, at least one Target, Held back, Goal, May change, Screen, Measures, Held-back rule; Score for a script climb; Capture, Work, Criterion, Examples for a judged one. A Target whose name is not the Score name (script) or a Criterion name (judged) is an error. On a Models line that names models, `judges other family` and `### Judges` must be both present or both absent.
- Sub-heading text such as `### Builder` must be read without `_fm_sr_plain` mangling too; reuse one small awk reader for the `## Climb` block.

Decision: judged climbs are parsed and validated here but never run in this pull request; item 5's start refuses them.
Reason: the brief keeps judges for pull request 2 but requires the format to parse now.
Test: `test_climb_spec_lines` (each line above, the em dash, en dash and hyphen forms, `scorer`/`judges` words, rounds on Planned, Limits with and without each part and its defaults, the three item kinds, raw paths `tests/__support__/; src/fixtures` read intact, a wildcard refused, Gates-for-release yes), `test_climb_spec_refusals` (each missing required line, a target naming no score, judges word without the part and the reverse), `test_climb_mode` (`climb` with the section, `unscaffolded` without), plus the existing `test_spec_lines_are_read` still passing unchanged.

### 2. Private records and the locked scorer

Approach: `fm_climb_dir` (the folder above), `fm_climb_start` (first pass after the task's first session stops: copy the brief to `spec.md`, write `task`, `git archive` the start commit into `start/`, record `start_rev`, `climb=1`, `first` from spawn_gen, the Limits caps), the private-note gate (Held-back rule `private note` and no `note.md`: phase `climb-note`, one `check: session-runner <id>` wake naming the exact path to file the note at, then wait silently), the scorer step (one headless worker on the `scorer` model, cwd the private folder, prompt from `### Scorer` lines, the targets, floors, May change and Locked paths, the note, and the scorer contract above), and `fm_climb_lock` / `fm_climb_lock_ok` (chmod the scorer tree read-only, write `lock` with `shasum -a 256` of every file sorted by path, store the sha256 of `lock` as `climb_lock` in the run record; `lock_ok` recomputes both).
Decision: the lock is written only after the dry run passes (proposal: "once the dry run passes"); before that `fm_climb_lock_ok` checks nothing.
Decision: a missing `score`, `worse.patch` or any `broken-<floor>.patch` after the scorer worker ends counts as a failed dry run (so it gets the one retry of item 3).
Test: `test_climb_private_folder` (spec copied, start copy matches the commit, owner file, another task refused), `test_climb_private_note_gate` (waits and wakes once; starts when the note appears), `test_climb_scorer_worker` (the stub worker is called with the scorer model, cwd the private folder, a prompt holding the Scorer lines and not the Builder goal, and the environment without `GH_TOKEN` and with the deny shims first on PATH), `test_climb_lock` (any byte change in a scorer file, an added file, or an edited `lock` is caught).

### 3. Dry run

Approach: `fm_climb_dryrun`: score the start twice on visible and twice on held-back (visible noise = the absolute gap of the two visible scores, held-back noise likewise, held-back start score = their middle), score `worse.patch` and require it worse than the start's visible score by more than the noise in the Score direction, score each `broken-<floor>.patch` and require that floor to fail, and time the first visible scoring (setup included).
Timing rule (architect's change 3): one scoring over `climb-score-seconds` (config/session-runner, default 180) stops the climb before round 1 unless the spec's Gates for release carries the yes (item 1's `gate_slow_scorer`); the stop reason says how long it took and what to add.
Retry: a failed dry run (any check above, an unreadable score line, a missing deliverable) moves the old `scorer/` aside to `scorer.failed-1/`, starts one fresh scorer worker with the failure reasons in its prompt, and dry-runs again; a second failure stops the climb with both reasons.
On pass: lock (item 2), record `noise`, `hb_noise`, `hb_start`, `best=<start score>`, `best_rev=start_rev`, phase `climb-round`, and append the dry scorings to `results`.
Decision: the cross-family read of the scorer (proposal dry-run step 5) is left out.
Reason: the brief's scope lists the dry run as "noise check, a known-worse copy scores worse, scorer timing"; broken copies are kept because they are scorer deliverables the brief names and cost no model call. Noted as a follow-up in the PR body.
Test: `test_climb_dryrun_passes` (toy scorer: noise, worse, broken copies recorded, lock written), `test_climb_dryrun_worse_not_worse` and `test_climb_dryrun_floor_never_fails` (fail, one fresh scorer worker, then stop with both reasons on a second failure), `test_climb_dryrun_slow_scorer` (stops without the gate line, starts with it; use `climb-score-seconds=1` and a scorer that sleeps 2 seconds).

### 4. Script-scored rounds with keep or undo

Approach: `fm_climb_round`: from `best_rev` (the worktree's branch must be at it and clean; anything else stops the climb), start one headless builder on the `build` model with item 6's prompt in the task worktree; when it ends, `git add -A` and commit any change as `climb round <r>` (the runner commits; the builder is told not to); then decide:

- no change: flat round;
- builder failed or timed out (`climb-round-seconds`, default 3600), leak hit, or a void reading: void round, undone;
- a changed path outside `May change` or inside `Locked` (`git diff --name-only best_rev..tip`, folder prefixes, Locked wins): undone, flat;
- otherwise score visible: any floor failing, or no gain beyond `noise` in the Score direction: undone, flat; a gain: kept, `best`/`best_rev` move, flat streak resets.
- Undo: `git update-ref refs/climb/<id>/round-<r> <tip>` first so nothing is lost, then `git -C <wt> reset --hard best_rev` and `git clean -fd` limited to the worktree. Decision: reset is safe here because the branch holds only the runner's own commits since best_rev and the round's commit is kept under the ref.
- Every round appends to `results` and to `data/<id>/sessions.jsonl` (phase `climb`, item `round-<r>`, tokens, model) so tokens and minutes flow into the existing caps and report.
Test: `test_climb_round_kept`, `test_climb_round_undone_no_gain`, `test_climb_round_floor_fails`, `test_climb_round_outside_may_change`, `test_climb_round_locked_path`, `test_climb_round_leak_voids`, `test_climb_round_builder_fails_voids` (stub builders that make each change; check the branch tip, the kept ref, `results`, and that the builder's prompt carries no scorer path).

### 5. Stop rules and endings

Approach: checked after every round, in this order: lock mismatch (stop at once); target met (best meets the Target number in its direction, floors passed at that scoring) -> phase `climb-heldback`: score held-back on `best_rev`, pass when better than `hb_start` by more than `hb_noise`; 3 flat rounds in a row; 2 void rounds in a row; Limits caps (rounds run, hours since `first`, tokens of every worker the climb started: input + output + cache write).
Endings:

- Target met and held-back improved: phase `climb-deliver`; relaunch the task window through `_fm_sr_relaunch` with a note giving the Report fields (item 8) and telling it to open the pull request with `Closes #<issue>` and those fields; the existing `done` line or recorded PR finishes the run. `Screen: yes` adds to the note and the wake that the change shows on a screen, so it waits for the captain's look.
- Anything else: `_fm_sr_stop` with the reason (target met but held-back did not improve; flat; void; which cap), so firstmate gets exactly one `check: session-runner` wake; the best version stays on the branch and nothing is opened.
- Start refusals, each a stop with its reason: a judged climb ("judged climbs arrive with the second climb-mode pull request"), a spec error from item 1, no worker harness for a named model, the private folder owned by another task.
Decision: the climb reports to firstmate only on a stop, a delivery, or a needed call (private note, slow scorer); rounds themselves are silent (card climb-build: told only when one stops or needs a call).
Test: `test_climb_stops_flat`, `test_climb_stops_void`, `test_climb_caps` (rounds, hours, tokens, each with defaults and with a Limits line), `test_climb_target_then_heldback_improves_delivers` (relaunch called with the note), `test_climb_target_heldback_flat_stops`, `test_climb_judged_refused`.

### 6. Climb instructions

Approach: two texts, each with one owner.

- `fm_climb_round_prompt <spec> <round-state>` (in `bin/fm-climb-lib.sh`): the builder's instructions, in place of the item-by-item ones. It carries the `### Builder` subsection verbatim and nothing else from the spec; the current best score line (`SCORE` and floor names only), and the previous rounds' outcomes as kept or undone with their score lines; the rules: make one focused change toward the Goal, change only `May change` paths, never a `Locked` one, do not commit (the runner does), do not try to run or find the scorer, no `gh`, no boards, end when the change is made. Never the round number, the target number, the noise, held-back anything, or any private path.
- The task window's brief: `fm_session_runner_brief_section` gains a `## Climb` part, applying when the spec's Build shape starts with `climb`: the Notes and Session-by-session parts above do not apply; end the first turn at once without reading the code or building; firstmate runs the climb; if a later session's note says the climb reached its target, open the pull request as the Definition of done says, with the note's Report fields and `Closes #<n>`.
Decision: the round prompt omits the round number and target number.
Reason: the proposal says the work order never carries the round number or scores, and the architect's condition A limits the builder to its own subsection; the builder still sees the best score line, which the proposal allows ("only the score line and floor names come back to the builder").
Test: `test_climb_round_prompt` (holds the Builder lines, the best score line, the rules; lacks the Scorer lines, Target number, Held-back rule, note text, private folder path, and "round <n>"), `test_brief_flag` extended for the `## Climb` part, existing brief tests unchanged.

### 7. Climb board with a score chart

Approach: `fm_climb_board <id>` writes `data/<id>/climb-board.html`, one self-contained page with the report kit meta (`<meta name="ripplez-kit" content="report">`), an inline SVG line chart of the visible score per round (kept rounds as filled circles, undone as hollow circles, void as crosses, the best-so-far as a line, the target as a dashed line, the noise as a shaded band), a legend in words, and a table of rounds (round, kept/undone/void, score, floors, minutes, tokens).
Decision: shapes and words carry meaning, never colour alone, and no red/green pair (AGENTS.md quality rule); text contrast checked.
Publishing, by the runner (firstmate), never the builder: when `config/session-runner` holds `climb-board=<board command>` and `climb-board-as=<speaker id>`, it runs `<board command> publish climb-<repo>-<issue> <page> --repo <repo> --as <speaker> --json`, `--new` the first time and `--expect-revision <n>` after, storing the revision in the run record; a failed publish is recorded in the run record and the report and never stops the climb. Without the keys the page is only written locally and the stop wake names it.
When: after the dry run passes, after each round, and at the end.
Fork-only change: this publishing path is written for the Bridge's `board.py` (ripplez) and is the one fork-only change the PR body lists; the configured command keeps the code free of the ripplez path.
Test: `test_climb_board` (a stub board command records `publish ... --new` then `--expect-revision 1`; the page holds one point per round with each shape, the target line, and no held-back case text or private path; no publish without the keys).

### 8. Report fields

Approach: `fm_session_runner_report` gains, for a climb run, the lines `- Rounds run`, `- Best score` (with its rev), `- Held-back score` (start and final, and the gap with the noise), and `- Tokens` already present per worker; the scorer worker and each round appear in the per-session table. The same fields go into the delivery note (item 5) and the board.
Test: `test_climb_report` (fields from a recorded run), and the existing report tests unchanged.

### 9. Documentation

Approach: a new `## Climbs (config/session-runner)` section in `docs/configuration.md` right after "Session-by-session builds", with a row in the table of contents at the top: the spec lines (Build shape, Models, Planned, Limits, Done-when kinds, `## Climb` keys, Gates for release), the three parts and the private folder, condition A and the limit of the lock, the dry run, rounds, stop rules, endings, the board, the new `config/session-runner` keys (`climb-score-seconds`, `climb-round-seconds`, `climb-scorer-seconds`, `climb-board`, `climb-board-as`), and that judged climbs come later.
One sentence per line, plain hyphens in prose; the em dash appears only inside the code span that shows the Build shape line, because that is the literal syntax. Check `bin/fm-doc-audience-check.sh` and `bin/fm-lint.sh` accept that, and say the character in words too.
Update the header comments of `bin/fm-session-runner.sh` (new `climb` subcommand) and `bin/fm-session-runner-lib.sh` (spec lines) as cross-references to the docs, not restatements.
Test: `bin/fm-doc-audience-check.sh` passes; `bin/fm-lint.sh` on the changed scripts passes.

### 10. End-to-end dry climb on a toy scorer

Approach: one test drives a whole climb through `fm_session_runner_tick` with `FM_CLIMB_INLINE=1`: a toy project (a file holding a number), a toy scorer the stub scorer worker writes (prints `SCORE <the number>; parses=pass`), a stub builder that lowers the number by a step each round (one round makes no gain, one breaks the floor), a Target the climb reaches, a held-back score that improves, and the delivery relaunch at the end; then the same toy with a builder that never gains stops after 3 flat rounds. All session-runner tests pass and `bin/fm-lint.sh` is clean.
Test: `test_climb_end_to_end_toy`, `test_climb_end_to_end_flat`; then `bash tests/fm-session-runner.test.sh`, `bash tests/fm-session-runner-climb.test.sh`, `bin/fm-lint.sh <changed scripts>`.

## Item 1 as built (session 2)

What later items read, all in `bin/fm-session-runner-lib.sh`:

- `fm_session_runner_spec` prints `shape=climb`, `climb=script|judged`, `scorer=`, `judges=other-family`, `rounds=` (Planned), and for a climb always `limit_rounds`, `limit_hours`, `limit_tokens` (defaults 10, 6, 20000000).
- `fm_session_runner_climb <brief>` prints the climb's own lines; repeated keys are read with `_fm_sr_kv_all <text> <key>`.
  Formats that differ from the plan above: `floor=<name> <what must hold>` (the text is kept for the scorer prompt), `criterion=<name> <definition>`, `examples=<name> <paths>`, plus `score_name`, `score_unit`, `score_dir`, `screen_app`, `private_note=1`, `part_builder|part_scorer|part_judges=1`.
- `fm_session_runner_climb_check <spec> <climb>` prints the first `error=<why>` and fails, or prints nothing.
- `fm_session_runner_mode` prints `climb` (shape climb with the spec build section, whatever FM_SESSION_RUNNER_LINE says) or `unscaffolded` (without it); the unscaffolded wake names a climb.
- `fm_session_runner_task` returns `skip` for a climb, so a climb never runs item by item; item 5 replaces that line with the climb's start.

Decisions made in item 1:

- Done-when items are read numbered or not, because the architect's reply says the Target, Floor and Held back lines stand "in place of numbered items"; a numbered item of another kind is an error, unnumbered prose is ignored, and a blank line ends an item.
- A Models line that names models must name a scorer model in a climb, and a plan model or range there is an error, because the proposal says a climb has neither.
- `scorer` and `judges` outside a climb keep today's error ("is not plan, build, or range").
- Path lines drop a trailing slash and a leading `./` (prefix matching in item 4 then needs no clean-up); `Locked: none` means no locked paths; `..` and absolute paths are refused as leaving the project.
- The Climb part and Gates for release are found by heading text at any level; the Climb part ends at the next heading of its level or above; lines in code fences are skipped. Keys are not tied to their subsection (the proposal does not require it).
- The judge part's leak check (proposal: refuse a judge part that gives away the goal or a target) is left to pull request 2 with the judges.

For item 6: the climb reader takes the first heading whose text is exactly "Climb", and the spec text comes before the brief's spec build section, so the brief's own climb part must not be headed `## Climb` alone (use `## Climb build` or similar) to stay clear of it.

## Item 2 as built (session 3)

What later items read, all in the new `bin/fm-climb-lib.sh` (sourced after `bin/fm-session-runner-lib.sh`, `bin/fm-timeout-lib.sh` and `bin/fm-worker-account-lib.sh`):

- `fm_climb_step <config> <state> <data> <meta> <id> <now>` does one step: starts the climb when the record has no `climb=1`, then runs the phase (`climb-note`, `climb-scorer`); any other phase is printed back untouched, for items 3 to 5 to add their own branches.
  Item 5 wired it into the pass (see "Item 5 as built").
- `fm_climb_start` records `climb=1`, `climb_dir`, `start_rev`, `first` (spawn_gen's epoch), `session=1`, `outcome=running`, `climb_tokens=0`, `scorer_runs=0`, `limit_rounds`, `limit_hours`, `limit_tokens`, and `phase` (`climb-note` or `climb-scorer`).
  Every later step reads the spec from `<climb_dir>/spec.md`, never the brief.
- `fm_climb_scorer ... [failure-reasons]` runs one scorer worker and sets `phase=climb-dryrun`, `scorer_runs`, `scorer_exit`; item 3 passes the first dry run's failure reasons as the last argument for the one retry.
  The prompt and session record are `data/<id>/climb/scorer-<k>.prompt.md` and `scorer-<k>.jsonl`.
  `results` gets `{kind: "scorer", run, harness, model, effort, started, ended, exit, tokens}`.
- `_fm_climb_worker_command <config> <harness> <model> <effort> <prompt> <role> <fence-dir>` fills `FM_CLIMB_ARGV` and `FM_CLIMB_STDIN`; `_fm_climb_fence <dir>` makes the deny shims and empty gh config; `_fm_climb_harness <config> <meta> <model>` picks the harness; `_fm_climb_usage <record>` reads tokens. Item 4's builder reuses all four with role `builder` and cwd the worktree.
- `fm_climb_lock <state> <id> <dir>` and `fm_climb_lock_ok <state> <id> <dir>` (prints what changed and fails); `_fm_climb_sha <file>`.
- `fm_climb_config <config>` reads `climb-scorer-seconds` (3600); items 3 and 4 add their keys there.

Decisions made in item 2:

- `_fm_sr_check_command` gained a `write` mode instead of a second command builder, so the account-pin handling stays in one place.
  Claude runs with `--restricted --permission-mode dontAsk --allowedTools 'Read,Edit,Write,Bash,Grep,Glob' --disallowedTools 'Bash(gh *),Bash(gh-axi *),Bash(*board.py*)' --output-format stream-json --verbose`, not the home's permission flag, because `--restricted` refuses bypassPermissions (claude 2.1.333 help).
  Pi runs with `--tools read,bash,edit,write,grep,find,ls --mode json` and a one-line message telling it to follow the attached prompt file, because Pi reads an `@file` alone as an attachment and asked whether to act.
- Only the scorer files and `lock` are made read-only, not the folders, so a cleanup can still remove them; an added file is caught by the lock list instead.
- A scorer worker that cannot start (no headless form, account pin refusal) stops the climb with the reason rather than retrying every pass.
- The folder name is the repository's name without its owner, as the proposal writes it (`data/climbs/<repo>/<issue>/`).

Live check (30 Nov 2026, claude 2.1.333 on claude-haiku-5-5, pi on openai-codex/gpt-6.2-sol, a few thousand tokens): both write-mode command lines wrote a file and ran a shell command in their working folder; `gh auth status` was refused on both (Claude by the disallowed rule, Pi by the deny shim); `_fm_climb_usage` read Claude's `result` event and Pi's assistant `message_end` events.

## Item 3 as built (session 4)

What later items read, all in `bin/fm-climb-lib.sh`:

- `fm_climb_score <state> <id> <worktree> <rev> <visible|held-back> <label> [patch]` is the one scoring path for items 4 and 5: lock check, `git archive` into a temporary folder, `git apply` of the patch (with `GIT_CEILING_DIRECTORIES` so no repository above is used), `scorer/score <copy> <set>` run from the private folder behind the worker fence with `fm_run_timed`, lock check again.
  It prints `score=`, `failed=` (failing floors, comma-separated), `line=` (`SCORE <n>; <floor>=pass|fail; ...` in the spec's floor order, the only text a builder may see), `seconds=`, `why=`; status 0 a reading, 1 void, 2 a broken lock (stop the climb).
  Every scoring appends `{kind: "scoring", label, set, rev, patch, score, failed, seconds, reading, why}` to `results`; item 4 labels its scorings `round-<r>` and item 5 `heldback`.
- `_fm_climb_better <a> <b> <lower|higher> <margin>`, `_fm_climb_gap`, `_fm_climb_mid` do the number work.
- On a pass the run record holds `phase=climb-round`, `start_score`, `noise`, `hb_start`, `hb_noise`, `score_secs`, `best`, `best_rev` (the start), `best_line`, `rounds=0`, `flat=0`, `void=0`; `results` gets `{kind: "dryrun", passed: true, start, noise, hb_start, hb_noise, seconds}`.
- `fm_climb_step` runs `climb-dryrun`; its `climb-scorer` branch passes `<dir>/dryrun-<scorer_runs>.why` to the fresh scorer worker when it exists.
- `fm_climb_config` reads `climb-score-seconds` (180) and `climb-score-limit` (1800) too; item 9 documents both.

Decisions made in item 3:

- The starting score is the middle of the two visible readings and the noise their gap; held back likewise.
- The start must pass every floor, because a floor the start fails would undo every round.
- Exit status of the score command does not void a reading that prints a valid line (a scorer may exit non-zero when tests fail); only the time limit (`climb-score-limit`) and an unreadable last line do.
- A slow first scoring stops the climb at once, without the retry, because a fresh scorer is not the remedy; the reason names the time and the Gates for release line to add.
- Scorings run behind the same fence as the workers (no GitHub tokens, refusing gh, gh-axi and board.py), since the scorer is model-written code.
- All checks run and every reason is collected, so the retry worker hears every problem at once.

## Item 4 as built (session 5)

What later items read, all in `bin/fm-climb-lib.sh`:

- `fm_climb_round <config> <state> <data> <meta> <id>` runs one round and prints `round-kept`, `round-undone`, `round-no-change`, `round-void`, or `round-stopped` (the climb was stopped: the project copy was not the branch, clean, at `best_rev`; the builder could not start; or the lock broke).
  It does not check any stop rule; item 5 checks them after each round in `fm_climb_step`'s `climb-round` branch, reading `rounds`, `flat` and `void` (streaks: kept resets both, a flat round resets `void`, a void round resets `flat`), `climb_tokens`, `best`, `best_line`, and the folder's `results`.
- `results` gets `{kind: "round", round, outcome (kept|undone|no-change|void), why, rev (the round's commit, null when nothing changed), score, line, harness, model, effort, started, ended, exit, tokens}`; its scoring is labelled `round-<r>`.
- `data/<id>/sessions.jsonl` gets one line per round: `session` (the next line number), `phase: "climb"`, `item: "round-<r>"`, model, started, ended, tokens, empty item lists, `tip` (the best version after it), `ended_by` (the outcome). Item 8 reads these for the report.
- The prompt and session record are `data/<id>/climb/r<r>.prompt.md` and `r<r>.jsonl`.
- `fm_climb_round_prompt <climb> <best-line>` is a first form of the builder's instructions (Goal, Score, best score line, May change, Locked, rules); item 6 replaces its body with the `### Builder` subsection verbatim and the earlier rounds' outcomes, keeping the name and what it leaves out.
- `fm_climb_config` reads `climb-round-seconds` (3600) too; item 9 documents it.

Decisions made in item 4:

- The runner commits whatever the builder left (`git add -A`, `--no-verify`) before judging the round, so a failed or timed-out builder's partial work is kept under `refs/climb/<id>/round-<r>` too. `--no-verify` because the commit is the runner's own record of a round, judged by the scorer; the pull request path runs the project's checks.
- A builder that leaves the branch is void and the copy is put back on the branch; a commit the builder made itself is judged like the runner's.
- The leak check looks in the builder's session record for the private folder's path, its physical path, and `data/climbs`.
- Paths are checked before scoring, so a change outside May change or inside Locked costs no scoring.
- A broken lock found by the round's scoring stops the climb at once (the round is put aside first), rather than leaving that to item 5.

## Item 5 as built (session 6)

What later items read, all in `bin/fm-climb-lib.sh` unless named:

- `fm_session_runner_task` (runner library) hands every climb to `fm_climb_task <config> <state> <data> <meta> <id> <now>`, which prints `off`, `finished`, `stopped`, `held`, `busy`, `settling`, `delivering`, `climb-started` (a detached `fm-session-runner.sh climb <id>`), or with `FM_CLIMB_INLINE=1` what the step printed.
  The climb takes its copies only after the window's first turn has ended (`_fm_sr_idle`, extracted from `fm_session_runner_task` so both share it) and an open decision, wait, or unread steer of the window holds it in every phase.
- `fm_climb_locked_step <config> <state> <data> <id> <now>` runs `fm_climb_step` under `state/<id>.climb.lock`, printing `climb-busy` when it is held; `bin/fm-session-runner.sh climb <id>` calls it and now sources the climb library and its dependencies for every subcommand.
- `fm_climb_step`'s `climb-round` branch checks the hours and tokens caps before the round, then prints the round's outcome and, unless the climb goes on, a second line from `fm_climb_after_round`: `target-met` (phase `climb-heldback`) or `stopped`.
- `fm_climb_heldback` (phase `climb-heldback`) scores the best version on the held-back cases, records `hb_final`, and either calls `fm_climb_deliver` or stops.
- `fm_climb_deliver` relaunches the window through `_fm_sr_relaunch` with phase `climb-deliver`, item `deliver`, and a note: open the pull request with `Closes #<n>` (from the spec copy's Spec link) and the Report fields; a `Screen: yes` climb adds the captain's look to the note and appends one `session-runner:<id>:climb-screen` wake. The window's `done` line or recorded PR then finishes the run (`fm_climb_task` closes the delivery session as `pr` and writes the report).
- `fm_climb_fields <state> <id>` prints the four Report field lines (rounds run with kept, flat and void counts, best score with its commit and the start's score, held-back score with its gap and noise, tokens of the scorer and round workers). Item 8 reuses it for `fm_session_runner_report` and item 7 for the board.
- `_fm_climb_stop` is `_fm_sr_stop` plus where the best version stays (or that no round was kept); every stop rule and the held-back ending use it.
- `_fm_climb_refusal <config> <data> <meta> <id>` runs before `fm_climb_start`: a spec error (`error=` or `fm_session_runner_climb_check`), a judged climb, or a scorer or build model with no harness or no headless form refuses the start with one wake and no private copy.

Decisions made in item 5:

- The caps are the run record's `limit_*` keys taken at the start, so they come from the spec as it was when the climb started, like every other line.
- A held-back reading that fails a floor stops the climb like one that does not improve, because "Target and floors met" in the proposal's ending table applies to the version delivered.
- A void held-back reading stops the climb rather than retrying, since a retry has no new scorer to try and the reason goes to firstmate.
- Rounds stay silent; firstmate is woken only on a stop, a refusal, a private-note wait, or a delivery that waits for the captain's look (card climb-build). A plain delivery wakes no one, because the window's own `done` line does.
- The round tests (item 4) now call `fm_climb_round` directly, because a step now also applies the stop rules and some of those tests run more than three flat rounds on purpose.

## Item 6 as built (session 7)

What later items read:

- `fm_session_runner_climb_part <brief> <builder|scorer|judges>` (runner library) prints that sub-heading's lines under the spec's Climb heading word for word, quote markers dropped, up to the next heading of its level or above; it fails when the part is missing.
  Pull request 2's judges can reuse it for the `### Judges` part.
- `fm_climb_round_prompt <spec-file> <climb> <best-line> <results>` replaces item 4's first form: the Builder part word for word (or the Goal, Score and Screen lines when the spec has no `### Builder` sub-heading), the best version's score line, how the last five rounds ended, the paths, and the rules.
- `fm_session_runner_brief_section` carries a `## Climb build` part: for a climb the Notes and Session by session parts do not apply, the first turn ends at once, the window leaves the branch, scorer and status lines alone while the climb runs, and opens the pull request when the delivery note (item 5) says the target was reached.
  The heading is `## Climb build`, not `## Climb`, so the spec reader never takes it for the spec's Climb part (tested).

Decisions made in item 6:

- The earlier rounds are listed with fixed wording per outcome (kept, undone with its score line, undone before scoring with the path, changed nothing, void), never the recorded reason, because the reasons name the noise and a void scoring's text.
  Reason: proposal section 2 lets only the score line and floor names reach the builder.
- Only the last five rounds are listed, so the list stays short and does not count the rounds out for the builder (the proposal keeps the round number out of the work order).
- The best score line stays in the prompt although proposal line 132 says the work order carries no scores, because line 151 of the same proposal says the score line comes back to the builder, and a fresh builder each round has no other way to hear it; the PR body names this choice.
- The explicit path lines stay after the Builder part, because they are what the runner enforces, normalized, even when the spec puts May change or Locked outside the Builder part.

## Item 7 as built (session 8)

What later items read, all in `bin/fm-climb-lib.sh`:

- `fm_climb_board <state> <data> <id>` rewrites `data/<id>/climb-board.html` once the run record has `best` (the dry run passed), and publishes it when `fm_climb_config` read both `climb-board=<board command>` and `climb-board-as=<speaker>` and the page's SHA-256 differs from `board_sha`.
  It prints nothing and never fails the climb.
- `fm_climb_step` is now `_fm_climb_phase_step` (the old body) followed by `fm_climb_board`, so the board follows the dry run, every round, the held-back scoring, a delivery, and every stop; `fm_climb_task`'s finished path refreshes it once more.
- Publishing: `<board command> publish climb-<repo>-<issue> <page> --as <speaker> --note <status> --json`, plus `--new --repo <repo>` the first time and `--expect-revision <board_rev>` after; the run record keeps `board_rev`, `board_url`, `board_sha`, or `board_error=<why>` on a failed publish (cleared by the next one that goes through).
  Item 8 puts `board_error` (and the board's address) in the report.
- `fm_climb_board_place <state> <data> <id>` prints `board_url`, else the page's path; `_fm_climb_stop` appends `; the climb board is <place>` to every stop reason after the dry run, so the stop wake names it.
- `_fm_climb_board_status` is the page's one-sentence summary and publish note (climbing, target reached, delivering, finished, stopped with the reason minus the board pointer).

Decisions made in item 7:

- The chart is drawn in `currentColor` only, so it follows the report kit's light and dark themes; meaning is carried by shapes (filled square start, filled circle kept, hollow circle undone, hollow square on a bottom row for not scored, cross for void), a solid best-so-far step line, a dashed target line, and a translucent noise band around the best line, each named in a word legend.
  Reason: AGENTS.md's quality rule (never colour alone, no red and green pair).
- The page has no timestamp, so an unchanged climb produces the same bytes and is not published again.
- Every text on the page has the private folder's path replaced by "the climb's private folder" (stop reasons such as a broken lock name it); the page never reads the private note, the Held-back rule, or the scorer.
- The publish runs outside the worker fence with a 120-second limit, since firstmate, not a worker, publishes.
- The board is not shown to the builder: it lives in the task's data folder like the session records, and its target and noise lines are firstmate's and the captain's view.

## Item 8 as built (session 9)

What later items read:

- `fm_session_runner_report` (runner library) reports a climb (run record `climb=1`) under `# Climb <id>`: the Report fields from `fm_climb_fields` (rounds run, best score, held-back score with its gap and noise, tokens of the scorer and round workers), `- Climb board:` with its address or page and any failed publish, the tokens in all counting the task window, and the models.
  It leaves out the item lines and the per-item table of an item-by-item build, and lists each scorer worker from the folder's `results` in the per-session table as `scorer-<k>` with session `-`, sorted with the rounds by start time.
- `fm_climb_fields`'s tokens line now ends `, of the scorer and round workers`, so it is not mistaken for the report's total.
- Without the climb library loaded the report is still headed as a climb but carries no Report fields.

Decisions made in item 8:

- Scorer workers are read from `results` into the report rather than written to `sessions.jsonl`, because that log's lines are numbered by count and the rounds' tests read it whole; adding scorer lines would renumber the rounds.
- The report's text has no apostrophes inside its jq program, since that program is a single-quoted shell string.

## Item 9 as built (session 10)

- `docs/configuration.md` has a new `## Climbs (config/session-runner)` section right after "Session-by-session builds", with a row in "Find a setting": a climb's spec, private records and the locked scorer, dry run, rounds, stop rules and endings, the climb board, and the climb settings and records.
- The headers of `bin/fm-climb-lib.sh`, `bin/fm-session-runner-lib.sh`, `bin/fm-session-runner.sh`, and `tests/fm-session-runner-climb.test.sh` now point at "Climbs" for a climb's lines and settings, and `bin/fm-climb-lib.sh`'s header stays the owner of the mechanics (the private folder's file list among them), which the docs point to rather than restate.

Decisions made in item 9:

- The docs write the Build shape line as `climb - script: <why>` and say in words that specs write an em dash and an en dash or spaced hyphen reads the same, because the repo's style rule is a plain dash, never an em dash, and the reader accepts the spaced hyphen.
- The Gates for release line is documented as naming the captain's yes by the word `captain` or `Josh`, since that is what the reader matches, with one example line.

For the Definition of done: `bin/fm-doc-audience-check.sh` fails on this branch only with `unclassified: PROGRESS.md`, because these notes are a tracked Markdown file at the root, and on a copy without `PROGRESS.md` it prints `ok surfaces=142 local_links=1293`.
The pull request must either drop `PROGRESS.md` from the branch before it opens or account for it, or the repository's own documentation check fails on it.

## Item 10 as built (session 11)

- `test_climb_end_to_end_toy` drives the whole climb through `fm_session_runner_tick` with `FM_CLIMB_INLINE=1` and nothing called directly: the private-note wait and its wake, the scorer worker, the dry run, five rounds from a toy builder (a gain kept, no gain undone, a broken floor undone and kept aside under its ref, two more gains kept, the last meeting the target), the held-back scoring, the delivery relaunch with the Report fields, a tick that waits for the pull request, and the done line that finishes it with its report and board.
- `test_climb_end_to_end_flat` drives the same toy with a builder that never gains: three ticks of rounds stop it, later ticks run nothing, the branch is back at the start, firstmate is told once, and no pull request is asked for.
- The toy builder (`$TMP_ROOT/toy-builder.sh`) reads each round's change from `FM_TEST_TOY_PLAN` and counts its calls in `FM_TEST_TOY_COUNT`; the toy scorer is the stand-in scorer worker's `good` mode from item 2.
- Only the climb test file changed; no library change was needed for the loop to run end to end.

## Review round 1 as fixed (session 12)

- R1.1: every climb worker and every scoring runs under macOS `sandbox-exec` with a profile `_fm_climb_fence` writes per run: its own folders readable and writable; the home's `state/`, `data/`, `config/`, `~/.ssh`, gh's config, and git's stored credentials not; gh, gh-axi, the board command, git credential helpers, and (except on Claude) `/usr/bin/security` not runnable; network only TCP 443, DNS, and the system resolver's socket. The worker's prompt is copied into its fence, since Pi reads it as a file. No `sandbox-exec`, no climb (`FM_CLIMB_SANDBOX_EXEC` names a stand-in for tests off macOS).
  Live check (1 Dec 2026, claude 2.1.333 on claude-haiku-5-5, pi on openai-codex/gpt-6.2-sol): both answer under the profile; a probe under it could not read firstmate's data folder, reach the Bridge's port 8888, or run a git credential helper, and could reach api.github.com on 443 anonymously.
  Claude refreshes its sign-in through `/usr/bin/security`, so a Claude worker keeps that tool and could ask the login keychain for a stored password; the docs say so. Tried and dropped: denying it broke Claude's sign-in (401 on an expired token).
  Test: `test_climb_sandbox` (a probe that reaches everything outside the sandbox reaches nothing inside it, and a Claude builder keeps only the keychain tool).
- R1.2: `_fm_climb_lock_list` is a Perl walk that fingerprints every entry under `scorer/` and fails, printing nothing, on a symbolic link, any other non-plain file, a name with a line break, an unreadable entry, or an empty folder; the lock and every lock check fail closed on that. The dry run names any such entry as a reason, so a linked scorer gets the one retry and is never run.
  Test: `test_climb_lock` (a link cannot be locked; a locked file swapped for a link is caught; a file outside `scorer/` is no part of it), `test_climb_dryrun_linked_scorer`.
- R1.3: the held-back scoring runs only with the branch clean at `best_rev`, and checks that again before delivering (`_fm_climb_at_best`); the delivery records `deliver_rev` and its note names that commit and says to push the branch as it is; the run finishes only when the local branch and the remote's branch (`git ls-remote`, the branch's remote or `origin`) are both at `deliver_rev` (`_fm_climb_published`), and otherwise stops with a wake saying not to merge.
  Decision: the pushed branch is the check, not the pull request's head through `gh`, because a direct pull request is built from that branch and the runner then needs no GitHub call. The undo-failure half of the finding is R1.4.
  Test: `test_climb_delivers_the_scored_version` (moved before the held-back scoring; moved after delivery; never pushed; pushed at another commit; pushed as scored).
- R1.4: after the builder ends, `_fm_climb_snapshot` writes a commit of the copy as it is (through a temporary index: tracked and untracked files, not ignored ones) whose parent is the actual HEAD, detached or on another branch, and keeps it under `refs/climb/<id>/round-<r>` before anything is committed, judged, or undone; a snapshot or ref that cannot be written stops the climb with the copy untouched. A kept round drops the ref, since its commit is on the branch. A restore that fails, or leaves the copy anywhere but clean at `best_rev`, records the round and stops the climb at once.
  Test: `test_climb_round_keeps_wandering_work` (detached with edits and a new file; another branch with its own commit and edits; a restore blocked by a held index lock).
- R1.5: hours are kept as the Limits line writes them, decimals too; `_fm_climb_left` gives the seconds and tokens left, `fm_climb_budget` names a reached hours or tokens cap, and every phase checks it before it starts and every round after it ends, before the target. Each worker runs through `_fm_climb_run` in its own process group (a Perl `setpgrp` wrapper, since monitor mode does not hold inside a command substitution), bounded by the smaller of its own limit and the time left, and is stopped once its record shows more tokens than are left (status 125, its round void); each scoring is bounded the same way. `_fm_climb_usage` now also reads a running Claude record (each assistant message's last usage) and skips a line cut short. A worker whose tokens cannot be read stops the climb.
  Tried and fixed: the first timeout test's stand-in printed no usage before it was stopped, which now stops the climb; real harnesses write usage per message, so the tests' stand-ins print it before they sleep.
  Test: `test_climb_caps_are_hard`, the updated `test_climb_caps`, `test_climb_spec_lines` (2.5 hours kept as written).
- R1.6 and R1.8, done together because both rework the dry run's scorings of the start: the gate is now one affirmative line under Gates for release, `Slow scorer: Josh's yes` (or the captain's; bold and a curly apostrophe read the same), with nothing after the yes that asks for, awaits, or conditions it, and no question mark. The slowest visible dry-run scoring (both start readings, the worse copy, each broken copy) decides, so a fast first reading cannot hide a slow one; a slow first reading still stops at once. Every one of the four start scorings must pass every floor, and a start that already meets its target fails the dry run, so an unchanged version never reaches the held-back scoring.
  Decision: the strict line is this pull request's own format, since the architect's rule only says the spec "names Josh's yes" and the to-spec skill is drafted after this merges; the docs give the line.
  Test: `test_climb_spec_lines` (two forms that count, six lines that only mention the yes), `test_climb_dryrun_slow_scorer` (a fast first and slow second reading stops it; a mention does not let it start), `test_climb_dryrun_start_floors`.
- R1.7: a reading counts only when the score command exits 0 and its last line names every floor exactly once and nothing else (an awk check of the whole line); a failing floor is its `fail` verdict, never an exit status. The scorer worker's prompt and the docs say so.
  Tried and fixed: a void first visible reading left `secs` unset under `set -u` (a slip from session 12's slow-scorer rework), so the unreadable-scorer dry-run test failed; `secs` now starts empty.
  Test: `test_climb_round_reading_must_be_clean` (an all-pass line then exit 3, and a floor named fail then pass, are both void and never kept), `test_climb_dryrun_unreadable`.
- R1.9: the scope check reads `git diff -z --name-only` into a file and matches each raw path, so a name git would quote matches as written; a diff that fails voids the round before scoring; `.` (which the reader makes of `./`) is the whole project in both May change and Locked.
  Test: `test_climb_round_paths_as_written` (a non-ASCII May change folder is kept; `Locked: ./` locks everything; a failing changed-path list voids the round).
- R1.10 and R1.11, done together because both are routing: `fm_session_runner_task` reads the run record before the brief, so a started climb (`climb=1`) always goes to `fm_climb_task` whatever its brief now says or whether it is there; only phase `review` (set by `fm-session-runner.sh review`) goes on to the item runner's review-fix sessions. `review` refuses a climb that has not finished, since only the climb's own check of the pushed branch may finish it. The builder's climb part now says review rounds come as the Session by session part says.
  Test: `test_climb_review_round` (refused before the climb finishes; after, the next pass relaunches a fix session with the review note, and a fresh done line finishes it), `test_climb_routes_by_record` (a brief changed to session by session, then removed, still climbs).
- R1.12: refused rather than resolved: a climb whose Models line is `firstmate's rules` does not start, naming the form to use, because no firstmate rule names a scorer and an empty model would launch on the harness's default. Resolving rules into two frozen profiles is follow-up work, if the to-spec skill wants that form.
  Test: `test_climb_start_refusals`.
- R1.13: `fm_climb_board` scrubs the private folder's path out of the status once, and both the page and the Bridge publish note use that scrubbed status.
  Test: `test_climb_board` (a lock-break stop's publish note names the folder only in words, and no publish carries its path).

## Review round 2 as fixed (session 14)

- R2.1 and R2.2, done together because both rewrite the fence (`_fm_climb_fence`): writes are denied everywhere but the worker's own folders, its fence, and `/dev`; in `$HOME` a file's contents are readable only in PATH's tool folders and the installs around them (`_fm_climb_home_tools`), git's settings, and the harness's own files, which it may not change (Pi may write only `auth.json` and its settings lock); the home's records, credential stores, other climb steps' temporary folders, and `/tmp/claude-<uid>` show names but never contents or writes; a project copy's `.git`, git dir, and common dir are read-only; `security`, `open`, `osascript`, and `launchctl` cannot run, and Launch Services and Apple Events are unreachable; the environment is bare (`env -i` plus HOME, USER, locale, proxy and certificate settings, and the harness's own `ANTHROPIC_` or `PI_` variables); whatever a worker leaves in its process group is stopped after it.
  A Claude worker's `security` is a shim that calls a relay outside the sandbox (`_FM_CLIMB_KEYCHAIN_RELAY`), which runs the real tool only for find-, add-, and delete-generic-password on services starting "Claude Code", so gh's keychain item and every other item are out of reach.
  Each scoring (R2.2) may read only `scorer/`, write only its fresh copy and its fence, and reach no network; its output is kept in its fence. The scorer worker's prompt says so.
  Decisions: `(allow default)` stays, with deny-by-default for writes and for home file contents, because a deny-default profile would need every service Claude and node use, unproven; per-host network rules are not expressible in `sandbox-exec` (a remote host is `*` or `localhost`), so 443 stays open for the model's API, with no GitHub credential reachable; the Bridge is plain HTTP on port 8888, so it stays out of reach.
  Found live and fixed: a file-contents deny under `$HOME` breaks node's current-folder lookup unless it is limited to regular files; an `allow file-read*` does not override a `deny file-read-data`, so every allow names `file-read-data`; node aborts if its standard output is a file in a folder it may not read, so a worker writes its record through a pipe the runner copies (`_fm_climb_run`), and a scoring writes into its fence; Claude reads the login keychain's file itself, so inside the sandbox it saw a stale sign-in until the relay.
  Live check (1 Dec 2026, claude 2.1.333 on claude-haiku-5-5, pi 1.3.0 on openai-codex/gpt-6.2-sol): both answer under the new profile, Claude signing in through the relay; under it gh's keychain item, the home folder's files, Claude's settings, and the copy's git files were refused.
  Test: `test_climb_sandbox` (a probe that reaches every boundary outside, reaches none inside: private records, a home file, a write outside, git's files, a variable, gh, the keychain tool, gh's keychain item, a non-HTTPS port; a leftover process is stopped; a Claude builder gets its own sign-in through the relay and nothing else), `test_climb_scoring_fence` (a snooping scorer reads only `scorer/` and writes only its copy), `test_climb_round_keeps_wandering_work` (inside the fence a builder cannot leave its branch; past a stand-in fence the backstop still keeps its work).
- R2.3: `_fm_climb_published` now also reads the reported pull request through `gh pr view` (`_fm_climb_pr_head`: the `pr=` record, else the URL on the last done line) and requires it open, from the task's branch, with `deliver_rev` as its head. A review round's done line moves a climb to `climb-rescore`, whose step (`fm_climb_rescore`) scores a new commit on the visible and held-back cases (floors passing, target met, held-back better than its start by more than its noise) before it becomes `deliver_rev`, and finishes only once it is published; anything else stops the run saying not to merge. `fm-session-runner.sh review` refuses a climb that has not finished. `bin/fm-pr-merge.sh` makes a climb's `deliver_rev` its expected head and refuses a climb whose run has not finished.
  Test: `test_climb_delivers_the_scored_version` (a pull request with another head, from another branch, or not named), `test_climb_review_round` (a fix commit is scored and becomes `deliver_rev`), `test_climb_review_fix_that_regresses`, and `test_climb_merge_pins_the_scored_head` in `tests/fm-pr-merge.test.sh`.

- R2.4: a worker keeps two model calls' worth of tokens in reserve (`climb-call-tokens`, default 100000, so 200000): `fm_climb_budget` names the token cap once fewer than that are left, so no scorer worker or builder starts then, and `_fm_climb_run` stops a running worker once its record leaves less than the reserve, so the call it may have under way still fits under the cap. One deadline per climb (`_fm_climb_deadline`, the task's start plus the hours cap, or `FM_CLIMB_DEADLINE` for review-fix scorings) bounds every step: a worker or scoring with no second left does not start (`_fm_climb_bound` now fails rather than giving one second); a scoring's copy is made under `fm_run_timed` within the deadline, its scorer's bound is taken after that setup, and a reading that ends past the deadline is void; a private note filed after the time or tokens ran out stops the climb instead of starting the scorer worker.
  Decision: a reserve, not a per-call cap, because neither harness lets the runner cap one call's tokens; the reserve assumes a call counts at most `climb-call-tokens`, which the docs say.
  Test: `test_climb_caps` (100 tokens left: no builder starts), `test_climb_caps_are_hard` (a worker is stopped before a call that could pass the cap, and the climb's spend stays under it; one that leaves the reserve is not stopped), `test_climb_private_note_gate` (a note filed after the hours ran out starts no scorer worker).

- R2.5: `_fm_climb_snapshot` also writes the copy's real index (a copy of it, through `write-tree`) and, when it differs from HEAD, makes it the snapshot's second parent; such a snapshot is always kept under `refs/climb/<id>/round-<r>`, a kept round's too, since the runner's `git add -A` overwrites the index. An index with an unresolved conflict cannot be written, so the snapshot fails and the climb stops with the copy untouched.
  Inside the real fence a builder cannot write git's index at all (R2.1), so this is the backstop for a worker past its fence.
  Test: `test_climb_round_keeps_wandering_work` (past a stand-in fence, a builder that stages a change and puts the file back has the staged copy kept as the ref's second parent).

- R2.6: the middle, the noise, "better by more than the noise", and "meets the target" are exact decimal arithmetic (Perl's core `Math::BigFloat`), so a start's two readings of 1.00000000049 keep that value and a noise of 0; only the board rounds, to show. Scores pass to Perl after `--`, so a negative one is a number, not a switch.
  Test: `test_climb_scores_exact` (the finding's two readings and a worse score; a lower-is-better twin; a gain in the eleventh place; a target a hair missed; a round a hair worse than the best is undone).

- R2.7: every copy of a version (a scoring's, and the scorer worker's `start/`) is now written by `_fm_climb_materialize`, a `read-tree` into a temporary index and a `checkout-index` into the folder, as a fresh checkout writes it, with the repository's attributes and filters, never `git archive`'s `export-ignore` or `export-subst`; a scoring's copy is still made within the deadline.
  Test: `test_climb_copies_as_checked_out` (with `tests/api/t.py export-ignore` and `stamp.txt export-subst`, `start/` has both as checked out and the dry run passes its all-run floor, which an export would have failed).

- R2.8: a void reading's `why` is now one of a fixed set of reasons; what in the scorer's own output made it void (a field it should not print, a floor named twice) goes to `detail`, kept only in the private folder's results and, after a failed dry run, in `dryrun-<k>.detail`, which the next scorer worker is shown. Round, held-back, review-fix, and stop reasons, notifications, the board, and its publish note carry only the fixed reason.
  Test: `test_climb_heldback_output_stays_private` (a held-back reading with a case in a field of its own stops the climb for a fixed reason, and the case reaches neither the stop reason, the notifications, the board page, nor the publish note; the private results keep it), `test_climb_round_reading_must_be_clean` (a floor named twice: a fixed reason, the detail kept privately).

- R2.9: the reader decides `Locked: none` on the raw value with only surrounding whitespace and bold removed, so `` `none` `` and `__none__` are paths; each May change or Locked path is written as git names it, its empty and `.` segments dropped (`./src//lib/./x/` is `src/lib/x`), after the wildcard, absolute, and `..` checks.
  Test: `test_climb_round_paths_as_written` (the reader's output; a change under `src//lib/./x/` is kept; a change to a locked `__none__` is undone; `Locked: none`, bold `none`, and `None.` lock nothing).

- R2.10: `_fm_sr_limits` splits the Limits line at commas, semicolons, and "and", and each part must read whole as `<n> rounds`, `<n> hours` (a decimal with a leading digit), or `<n> tokens` (after `k`, `thousand`, `m`, or `million`, or none), each kind at most once; anything else, an empty line, a token count that is not whole, or a zero cap makes the line unreadable, so the climb does not start. Defaults apply only to a kind the line leaves out.
  Test: `test_climb_spec_refusals` (`.5 hours`, `500k toknes`, rounds twice, an empty line), `test_climb_spec_lines` (`3 rounds and 500000 tokens.`).

- R2.11: the slow-scorer gate is an affirmative grammar, not a denylist: after `Slow scorer: Josh's yes` (or the captain's) only nothing, a full stop, or the date of the yes may follow (`2026-11-30`, `30 Nov 2026`, `Nov 30, 2026`; after a comma, semicolon, colon, `on`, or `given`, or in brackets), so `Josh's yes expired`, `(revoked)`, `, maybe`, and a date followed by more do not count.
  Decision: a date only, not an approval record, since the spec format names no record to verify.
  Test: `test_climb_spec_lines` (four more lines that are not the yes; three dated or bare forms that are).

## Decisions

- The brief's scope list is the Done-when list (no numbered list in the brief).
- Rounds are headless workers the runner starts; the task window is only the delivery worker (see the design page).
- The cross-family scorer read is out of scope (item 3).

## Sessions

- Session 1 (planning): read both documents, the runner, its tests and docs; wrote this plan. No item built.
- Session 2: item 1 passes (`tests/fm-session-runner-climb.test.sh`: `test_climb_spec_lines`, `test_climb_spec_refusals`, `test_climb_mode`); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Tried and fixed: the mode test first passed vacuously because `fm_meta_get` was not loaded (it lives in `bin/fm-backend.sh`, now sourced).
- Session 3: item 2 passes (`test_climb_private_folder`, `test_climb_private_note_gate`, `test_climb_scorer_worker`, `test_climb_lock`; 7 of 7 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Tried and fixed: Pi ignored an attached prompt file until told to follow it (live check above).
- Session 4: item 3 passes (`test_climb_dryrun_passes`, `test_climb_dryrun_worse_not_worse`, `test_climb_dryrun_floor_never_fails`, `test_climb_dryrun_unreadable`, `test_climb_dryrun_slow_scorer`; 12 of 12 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Tried and fixed: the void reading's reason was blanked by the second lock check reusing its variable.
- Session 5: item 4 passes (`test_climb_round_kept`, `test_climb_round_undone_no_gain`, `test_climb_round_floor_fails`, `test_climb_round_outside_may_change`, `test_climb_round_locked_path`, `test_climb_round_leak_voids`, `test_climb_round_builder_fails_voids`; 19 of 19 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged; `bin/fm-lint.sh` clean on the changed files.
  The test stand-in now runs `FM_TEST_BUILD` as the builder, the toy's `n.txt` is in May change, and its all-pass floor also fails on `src/fixtures/broken`.

- Session 6: item 5 passes (`test_climb_stops_flat`, `test_climb_stops_void`, `test_climb_caps`, `test_climb_target_then_heldback_improves_delivers`, `test_climb_target_heldback_flat_stops`, `test_climb_start_refusals`, `test_climb_tick`; 26 of 26 in the climb file, about two and a half minutes); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  `test_climb_mode` now expects `busy` from a pass, since a pass hands the climb to the climb runner, which waits for the first turn to end.
  Tried and fixed: a Limits line appended to the spec copy after the start has no effect, so the caps tests put it in the brief before the climb starts.

- Session 7: item 6 passes (`test_climb_brief_part`, `test_climb_part_reader`, `test_climb_round_prompt`, `test_climb_round_prompt_without_builder_part`, and `test_climb_round_kept` now expecting the Goal line word for word; 30 of 30 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Tried and fixed: the quoting case first used BSD `sed` with `\n` in a replacement, which macOS does not support; it uses `perl` now.

- Session 8: item 7 passes (`test_climb_board`, plus `test_climb_stops_flat` now expecting the board's path in the stop reason and `test_climb_target_then_heldback_improves_delivers` checking the finished board; 31 of 31 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  A sample page was rendered in headless Chromium to check the chart's layout.
  Tried and fixed: a test first matched jq's escaped apostrophe, which differs between jq builds; it now matches text without one.

- Session 9: item 8 passes (`test_climb_report`; 32 of 32 in the climb file); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Tried and fixed: an apostrophe in the report's jq text ended the shell's quoted program.

- Session 10: item 9 passes (`bin/fm-doc-audience-check.sh` passes on the branch without `PROGRESS.md`, see "Item 9 as built"; `bin/fm-lint.sh` clean on the changed files).
  Only comments changed in scripts and tests, so the test files were checked with `bash -n` and not rerun.

- Session 11: item 10 passes (`test_climb_end_to_end_toy`, `test_climb_end_to_end_flat`; 34 of 34 in the climb file, about three minutes); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed file.
  Tried and fixed: the first assertion expected one phase from two ticks.
- Session 13: review round 1's R1.7, R1.9, R1.10 with R1.11, R1.12, and R1.13 pass (44 of 44 in the climb file, about four minutes); `tests/fm-session-runner.test.sh` passes unchanged (30 of 30); `bin/fm-lint.sh` clean on the changed files.
  Committed as one commit, since the six fixes share the climb library, its test file, and the docs section.
- Session 14: review round 2's R2.1 to R2.11 pass, each committed (R2.1 to R2.3 in one commit, since all three rewrite the fence and the delivery check together); `tests/fm-session-runner-climb.test.sh` 49 of 49 (about twelve minutes on a loaded machine; the old suite took about nine there), `tests/fm-session-runner.test.sh` 30 of 30 unchanged, the new `tests/fm-pr-merge.test.sh` case passes, `bin/fm-lint.sh` clean on the changed files, and `bin/fm-doc-audience-check.sh` clean on a copy without `PROGRESS.md`.
  The final climb run printed all 49 passes and its completion marker, then a stray "command not found" because two comment-only lint directives were added to the test file while bash was still reading it; only comments changed after that run started, so it was not rerun.
  Live checks of the new fence on real Claude and Pi workers are under R2.1 above.

## Last good commit

Review round 2: every finding fixed (the commit that records session 14).
