# Fleet activity ledger

The fleet activity ledger is an opt-in, append-only file that outside tools can read to follow what a firstmate home is doing: which tasks were dispatched and relaunched, what their workers reported, how a spec build moved through its plan, items, checks, and review rounds, what each task is waiting on, when a PR became ready for review, when the work merged, and when the task was cleaned up.
It is the stable, documented hook for firstmate status; this page is its contract, and this is version 2 of it.

## Turning it on and off

Create the presence flag `config/fleet-ledger` in a firstmate home to turn the ledger on, and delete it to turn the ledger off.
The flag is local, gitignored, per home, and not inherited by second mate homes, so each home that should publish a ledger needs its own flag.
While the flag is absent, each producer performs one file-existence test and nothing else: no process starts and nothing is written.

## The file

The ledger is `state/fleet-ledger.jsonl` in that home, in JSON Lines format: one JSON object per line, each ending in a newline.
Records are only ever appended, in the order they are written.

Every record carries these members:

| Member  | Meaning                                                                                 |
| ------- | --------------------------------------------------------------------------------------- |
| `v`     | Record format version, currently `2`                                                    |
| `ts`    | Unix time in seconds when the record was written                                        |
| `at`    | Unix time in seconds when the thing happened, or `null` when its source gives no time   |
| `event` | One of the event names below                                                            |
| `task`  | The firstmate task id the record is about                                               |
| `spec`  | The spec the task works toward, as `<owner>/<repo>#<n>`, or `null`                      |

Readers must ignore members and events they do not recognize, so later versions can add them without breaking existing readers.

`at` is the time to order and measure by.
It comes from the source of the thing: a status line's own `[at=<epoch>]` stamp, the commit that changed a checklist, the moment a session or a check started or ended.
It is `null` for a status line that carries no readable stamp and for a merge firstmate only noticed on a later poll; `ts` is then no more than the latest the thing can have happened.
A record written as the thing happens has `at` equal to `ts`.
`task.dispatched` and `task.relaunched` are timed by the launch itself, the moment the worker's session counts from, so a build's first `build.phase` record is never timed before its `task.dispatched`: the two carry the same `at`, a few seconds before the dispatch record's `ts`.

`spec` is the tracker issue the task's job works toward.
A task gets it at launch, from `bin/fm-spawn.sh --spec`, from a `Spec:` line in its instructions, or, for a review, from the reviewed task or the issue the reviewed pull request closes; `bin/fm-spawn.sh`'s header owns that order.
It is recorded in the task's record, so a relaunch keeps it and every record of the task carries it.
A captain hold raised from a task carries that task's spec.
A task with no spec, such as a second mate or a job outside any spec, has `null`.

### Version 1 records

A file written before this version holds records with `"v":1`, which have no `at` and no `spec`, and only the five events `task.dispatched`, `task.status`, `task.pr_ready`, `task.merged`, and `task.cleaned_up`, with the members they have today.
The file is never rewritten, so a reader meets both versions in one file and treats a version 1 record's `ts` as its only time.

## Events

| Event              | Extra members                                               | Written when |
| ------------------ | ----------------------------------------------------------- | ------------ |
| `task.dispatched`  | `kind`, `project`, `harness`, `model`, and sometimes `spec_model`, `model_why` | A new worker or second mate is launched. |
| `task.relaunched`  | `harness`, `model`, `via`, and sometimes `spec_model`, `model_why` | An existing task's worker is launched again, by firstmate or by a session-by-session build starting its next session. |
| `task.status`      | `state`, `key`, `text`                                      | A complete, nonblank line in the task's status log is captured. |
| `task.waiting`     | `key`, `on`, and sometimes `origin`, `until`                | A wait of the task opens, changes whom it is on, or closes; see [Waits](#waits). |
| `task.pr_ready`    | `pr`                                                        | Firstmate records the task's PR as ready for review. |
| `task.merged`      | `via` (`"pr"` or `"local"`), plus `pr` when `via` is `"pr"` | The task's PR merge is recorded, or its local-only branch landed. |
| `task.cleaned_up`  | none                                                        | The task's worker and local copy were removed. |
| `build.phase`      | `phase` (`"plan"` or `"build"`)                             | A session-by-session build starts planning, or its plan is complete and building starts. |
| `build.progress`   | `passing`, `total`                                          | The number of Done-when items passing in a spec build's committed checklist changes. |
| `check.started`    | `session`, `item`                                           | A quick check of one passed item starts. |
| `check.done`       | `session`, `item`, `status`                                 | That quick check ends. |
| `build.step_up`    | `item`, `from`, `to`                                        | A stuck item, a review round, or a whole job moves up a model. |
| `build.stopped`    | `reason`                                                    | A session-by-session build stops and starts no further session. |
| `review.started`   | `of`, `pr`, `round`, and optionally `kind`, `attempt`, `head`, `link`, `reviewer` | A worker is launched to review a task or pull request, or a fix check starts. |
| `review.findings`  | `round`, `to_fix`, `filed`, `partial`, and optionally `kind`, `attempt`, `head`, `critical`, `joined`, `list` | A review round's findings are handed to the build, or a fix check gives its verdict. |
| `review.done`      | `round`                                                     | The build reports that round's fixes done, or the round had nothing to fix. |

`task.dispatched` members: `kind` is `ship`, `scout`, or `secondmate`; `project` is the project directory name, or `null` for a remote second mate; `harness` names the agent tool; `model` is the requested model, or `null` for the tool's default.

`task.relaunched` members: `harness` and `model` are those of the new worker, and `via` is `control` for a relaunch through `bin/fm-control.sh` and `spawn` otherwise.

Both launch records of a ship or scout may carry two optional members, and a reader must accept a record without either.
`spec_model` is the model the spec's `Models:` line names for the session's role, `plan` for a session-by-session build's planning session and `build` otherwise, written as the line names it with Claude's spoken names as ids, such as `claude-opus-5-5` or `GPT 6.2 Sol`; it is absent when the spec has no such line or the line leaves the models to firstmate's rules.
`model_why` is present only beside a `spec_model` that differs from `model`, comparing name and version and ignoring case, a provider prefix such as `openai-codex/`, and an effort.
It says what decided the launched model, the first of these that applies: a Bridge Move, the `--dispatch-override` text, a tier step-up and its reason, the session runner's own reason for that session, or, on a fresh launch that took its clear dispatch resolution's profile, where that profile came from (`dispatch rule rule_<n>` or `dispatch default profile`, from the resolution's `source`).
It is absent when none of those applies, and also when the launch named no model.
A launch that fails writes neither record, so a failed step-up adds nothing.

`task.pr_ready` members: `pr` is the PR's full URL.
It is written each time firstmate records a PR for the task, so registering a replacement PR, or the same PR again, writes another record; recording the PR again as part of merging it writes none.

`task.status` members: `state` is the status line's leading word, such as `working`, `needs-decision`, `blocked`, `paused`, `done`, `failed`, or `resolved`, or `null` when the line has none.
`key` is the line's `[key=...]` decision key, or `null`.
`text` is the status line after its first colon, verbatim, capped at 2000 characters; if the line has no colon, it is the whole line.

`build.phase` and the session records are written for a build that runs session by session ([configuration](configuration.md#session-by-session-builds-configsession-runner)).
`build.progress` is written for every spec build, read from the committed `PROGRESS.md` at the tip of its branch: `passing` of `total` Done-when items pass, and `at` is the time of the commit that last changed that file.
A one-conversation spec build's checklist is read about once a minute, so its `ts` can trail its `at` by that long.

`check.started` and `check.done` members: `session` is the number of the session that passed the item, `item` is the item's key, and `status` is `clear`, `gaps`, `skipped`, or `failed`.

`build.step_up` members: `item` is the stuck item's key, `R2` for a second review round moved up because round one's fixes were only partly done, or `null` when the whole job moved one worker tier up; `from` and `to` are model ids, and `from` is `null` when the earlier model is not recorded.

`build.stopped` members: `reason` is the runner's own sentence, capped at 2000 characters.
A stop also opens the wait `fm:run`, with the same `at` as the `build.stopped` record, so a reader finds the stop's reason by that time.

`review.started` members: the record's `task` is the reviewing worker, `of` is the reviewed task's id when this home holds that task, else `null`, `pr` is the reviewed pull request's URL, or `null`, and `round` is the number of the round this review opens: one more than the rounds already handed to the reviewed task, or `null` when `of` is.
When the review is linked (`bin/fm-review-proof-lib.sh`), `of`, `pr` and `round` come from the proven link even when the build had not yet recorded its pull request, and the optional members say which attempt this is: `kind` is `review` or `fix-check`, `attempt` the attempt's id in `data/review-links.jsonl`, `head` the full commit the reviewer was given, `link` one of `proven`, `missing`, `ambiguous` or `not-independent`, and `reviewer` `{harness, model}`.
A fix check's `review.started` has the build as both `task` and `of`.
Each attempt gets one `review.started`: a restart between a review's launch, or a fix check's link, and that record is repaired at the review's next relaunch or the check's next run, never written twice.
`review.findings` and `review.done` are about the reviewed build's task.
On `review.findings`, `attempt` and `head` name the review the findings came from, `list` the review whose record stands for the round's one list, `joined` (on that record) the round's other reviews whose findings the same list holds, and `critical` counts the critical findings; each review of a round gets its own record, and only the list's opens or closes the round; one of `kind` `fix-check` is one check's verdict, with `to_fix` the findings still not fixed, and opens or closes no round.
`to_fix` is the number of findings the build must fix, `filed` the number filed as `bug` issues instead, and `partial` how many of `to_fix` are round one's fixes found only partly done.
They are written when firstmate hands the round over with `bin/fm-session-runner.sh review`, which takes any finished ship build; findings sent to a worker only as a message are not recorded.

## Waits

A `task.waiting` record says what a task is waiting on.
A wait is identified by its `task` and `key`, and `on` is one of the ten values below while the wait is open and `null` in the record that closes it.
A record for a wait already open changes whom it is on.
A task can have several waits open at once.

| `on`         | Meaning                                                   | Written by |
| ------------ | --------------------------------------------------------- | ---------- |
| `josh`       | The captain must answer or approve                        | A captain hold; a ready PR in a task whose merges need the captain |
| `parked`     | The captain set a later date, so nobody should chase it   | A captain hold with a deferral date, or one stated `parked` |
| `architect`  | A planning answer                                         | A worker's tag; a session-by-session build stopped where only its plan can fix it |
| `reviewer`   | A review, by a person or an agent                         | A PR parked on review; a worker's tag |
| `firstmate`  | Firstmate must act                                        | A `needs-decision` or `blocked` line with no tag; a session-by-session build stopped where firstmate must act, or whose question to its architect could not be sent |
| `job`        | The worker's own run, check, or command                   | A worker's tag |
| `other-work` | Another spec, task, or PR must land first                 | A worker's tag |
| `capacity`   | This machine has no room to start the task                | A launch deferred for capacity |
| `external`   | Something outside the fleet: a service, a vendor, data    | A worker's tag |
| `unstated`   | A pause that does not say what it is on                   | A `paused` line with no tag |

No value is ever guessed from a line's prose.

### Waits from status lines

A worker, or a firstmate script writing a status line, says what a wait is on with one `[on=<value>]` tag before the line's first colon, beside its key and time tags, as in `paused [on=job] [at=1790000000]: tests running`.
A tag that is repeated or not one of the ten values is read as no tag.
Firstmate's status reader ignores the tag, so a tagged line is the same event with the same key, time, and text as the line without it.

The ledger writes these waits itself, by the status reader's own opening and closing rules, so a reader never works them out from `task.status` records:

- A `needs-decision` or `blocked` line opens a wait under the line's key, `default` when it states none, on its tag or else `firstmate`.
  A `resolved` or `captain-held` line with that key closes it, and so does a ship's or scout's `done` or `failed` line, which closes every one.
  A decision another home relayed into this log, such as a second mate's captain hold, opens nothing here.
- A `paused` line opens the wait `fm:pause` on its tag, or else `unstated`.
  The task's next status event closes it, except a `resolved` line for another key.

The record's `at` is the line's own stamp.

### Waits firstmate's scripts know

These use keys beginning `fm:` or `bridge:ask:`, which a status line's key can never be.

| `key`         | `on`                 | Opens                                                                 | Closes |
| ------------- | -------------------- | --------------------------------------------------------------------- | ------ |
| `fm:hold`     | `josh`, `parked`, or `firstmate` | A task is held for the captain; `parked` when the hold has a date, and [Bridge signals](configuration.md#bridge-signals-configbridge-signals) lets a hold state who it waits on | The hold is answered, released, or reconciled; under Bridge signals, a re-hold under another spec also clears the old spec's wait before opening the new one |
| `fm:merge`    | `josh`               | A PR is recorded as ready in a task whose merges need the captain      | The merge is recorded |
| `fm:run`      | `architect` or `firstmate` | A session-by-session build stops: on `architect` for a stop only the spec's plan can fix, moved to `firstmate` when the question cannot be sent, else on `firstmate` ([Session-by-session builds](configuration.md#session-by-session-builds-configsession-runner)) | The run goes on (`go-on`) or finishes, or, for a stop on the spec's Build shape, the job's current worker commits after the stop and finishes that turn |
| `fm:capacity` | `capacity`, `reviewer`, or `firstmate` | A launch is deferred because the project or the machine is at capacity; under [Review turns](configuration.md#review-turns-configreview-turns) a fresh build that yielded the opening waits on `reviewer` with the review as `origin`, and the review granted the turn waits on `firstmate` with that build as `origin` | The task is launched |
| `bridge:ask:<tool-use id>` | `josh` | A [Bridge build](bridge-backend.md)'s runner shows a permission ask open, as the watcher reads its state file | The ask ends: answered, refused, interrupted, or the runner closed |

A captain hold is a backlog task with its own id, which is the record's `task`.
Its `origin` member names the task it was raised from, when the hold named one, and its `spec` is that task's spec; `until` is the deferral date, `YYYY-MM-DD`.
The closing record carries the same `spec` and `origin` as the opening one.
A hold is recorded only in the home that owns it.

Opening one of these waits again with the same `on`, or closing one that is not open, writes nothing.
`task.cleaned_up` is preceded by a closing record for every wait of that task still open.

Example:

```json
{"v":2,"ts":1790132857,"at":1790132851,"event":"task.dispatched","task":"build-290","spec":"acme/webapp#290","kind":"ship","project":"webapp","harness":"claude","model":"claude-fable-5-2"}
{"v":2,"ts":1790132910,"at":1790132851,"event":"build.phase","task":"build-290","spec":"acme/webapp#290","phase":"plan"}
{"v":2,"ts":1790134001,"at":1790133920,"event":"build.progress","task":"build-290","spec":"acme/webapp#290","passing":0,"total":4}
{"v":2,"ts":1790134001,"at":1790134001,"event":"build.phase","task":"build-290","spec":"acme/webapp#290","phase":"build"}
{"v":2,"ts":1790134006,"at":1790134003,"event":"task.relaunched","task":"build-290","spec":"acme/webapp#290","harness":"claude","model":"claude-fable-5-2","via":"control"}
{"v":2,"ts":1790136500,"at":1790136410,"event":"build.progress","task":"build-290","spec":"acme/webapp#290","passing":1,"total":4}
{"v":2,"ts":1790136501,"at":1790136501,"event":"check.started","task":"build-290","spec":"acme/webapp#290","session":2,"item":"1"}
{"v":2,"ts":1790136590,"at":1790136590,"event":"check.done","task":"build-290","spec":"acme/webapp#290","session":2,"item":"1","status":"clear"}
{"v":2,"ts":1790137000,"at":1790137000,"event":"task.status","task":"build-290","spec":"acme/webapp#290","state":"paused","key":null,"text":" full test run, until 2026-09-28T02:10Z"}
{"v":2,"ts":1790137000,"at":1790137000,"event":"task.waiting","task":"build-290","spec":"acme/webapp#290","key":"fm:pause","on":"job"}
{"v":2,"ts":1790137900,"at":1790137900,"event":"task.status","task":"build-290","spec":"acme/webapp#290","state":"done","key":null,"text":" PR https://github.com/acme/webapp/pull/7 checks green"}
{"v":2,"ts":1790137900,"at":1790137900,"event":"task.waiting","task":"build-290","spec":"acme/webapp#290","key":"fm:pause","on":null}
{"v":2,"ts":1790137910,"at":1790137910,"event":"task.pr_ready","task":"build-290","spec":"acme/webapp#290","pr":"https://github.com/acme/webapp/pull/7"}
{"v":2,"ts":1790137960,"at":1790137960,"event":"review.started","task":"review-290","spec":"acme/webapp#290","of":"build-290","pr":"https://github.com/acme/webapp/pull/7","round":1}
{"v":2,"ts":1790139000,"at":1790139000,"event":"review.findings","task":"build-290","spec":"acme/webapp#290","round":1,"to_fix":2,"filed":0,"partial":0}
{"v":2,"ts":1790140200,"at":1790140200,"event":"review.done","task":"build-290","spec":"acme/webapp#290","round":1}
{"v":2,"ts":1790140900,"at":null,"event":"task.merged","task":"build-290","spec":"acme/webapp#290","via":"pr","pr":"https://github.com/acme/webapp/pull/7"}
{"v":2,"ts":1790140960,"at":1790140960,"event":"task.cleaned_up","task":"build-290","spec":"acme/webapp#290"}
```

## Limits

- A worker using the current status command in its instructions records its line immediately after appending it, while the ledger is enabled.
  The supervision monitor's regular poll is the backstop: it records any line the immediate write missed, and does not record again a line that write already recorded.
  These lines still trail the status log by up to one poll interval, or until the monitor next runs when none is running:
  - lines firstmate itself writes to a task's status log, such as a recorded answer, a failed launch, a relayed pending reply, or a second mate's report line;
  - lines from workers whose instructions predate this, or that append without running the instruction's full command;
  - lines a remote second mate reports, which reach this home through firstmate's relay;
  - lines written while the immediate record fails, for example when the ledger file cannot be written.
  Recording `task.pr_ready`, `task.merged`, `review.findings`, or `task.cleaned_up` first records that task's pending status lines.
- Captured status lines are delivered at least once unless a write fails or a crash loses unflushed records: an interrupted capture can repeat records, including the `task.waiting` and `review.done` records its lines imply, so a reader that must not double-count should tolerate duplicates.
- A status record can appear just before its task's `task.dispatched` record when the worker writes a status line in the moment between its launch and that record.
- When a home turns the ledger on, status lines already in a live task's log are recorded on that task's next capture (which may be a worker status command, PR registration, merge, cleanup, or monitor poll), with their waits and their own `at`; tasks dispatched or cleaned up while the flag was absent have no record of that, and a wait a script opened while it was absent has no closing record either.
- A build's phases, checks, step-ups, and stops are recorded as they happen, so those of a build under way when the ledger is turned on are not recorded.
- A launch deferred for capacity and never retried leaves its `fm:capacity` wait open.
- There is no sequence number and no gap detection.
- Writes are plain appends with no forced flush to disk, so a machine crash can lose the newest records.
- The file is never rotated and grows until truncated.
  To truncate it, stop reading, then empty it with `: > state/fleet-ledger.jsonl`; later records append to the empty file.
- The ledger copies status text verbatim from the home's `state/` directory and adds no scrubbing, so give its readers exactly the trust you give `state/`.
- A second mate on another computer writes its ledger there, where a reader on this one cannot open it.

## Not included

These are possible follow-ups, deliberately left out of this version:

- session start, away-mode, and quiet-mode events;
- the deploy that makes merged work live, which no firstmate script performs;
- whether a worker is currently working or idle, and when a turn ends; see the [runtime backend event sources](architecture.md#runtime-session-backends) for native activity observations;
- sequence numbers and gap detection;
- rotation and continuity across rotated files;
- backfill or replay of events from before the ledger was turned on;
- secret scrubbing beyond what status lines already contain, and privacy guarantees stronger than those of `state/`.

`bin/fm-fleet-ledger.sh`'s header owns the writer mechanics and lists every producer.
