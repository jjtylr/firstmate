#!/usr/bin/env bash
# fm-session-runner-lib.sh - run a long build one fresh session per Done-when
# item. Sourced, never executed; bin/fm-session-runner.sh is the entry point
# the watcher calls, and docs/configuration.md "Session-by-session builds" owns
# how a build opts in, the spec lines it reads, and the stop limits, and "Climbs"
# there owns a climb's.
#
# WHY. A long build that keeps one conversation drifts as its context fills.
# A session-by-session build keeps its notes on its own branch
# instead, so each item can start from a fresh conversation that reads the spec
# and that file.
#
# OPT-IN (fm_session_runner_mode). A local ship task is run this way when its
# instructions (data/<id>/launch-brief.md, or data/<id>/brief.md before launch)
# carry the spec build section bin/fm-brief.sh --spec-build writes and the
# spec's `Build shape:` line starts with "session by session", or when they
# hold the exact line FM_SESSION_RUNNER_LINE (bin/fm-brief.sh
# --session-by-session) and the spec's Build shape is not one session. A spec that asks for it in a brief without either
# gets one wake asking firstmate to rescaffold, because the builder would not
# know to stop after each item. A task on another host is skipped. A Pi session
# is started as a new conversation in the same window (bin/fm-control.sh
# relaunch --fresh-conversation).
#
# SPEC LINES (fm_session_runner_spec, read from the spec copy the open session
# was given, or from the brief when the task takes none - "SPEC COPY" below).
# docs/configuration.md "Session-by-session builds" owns them:
#   Build shape: session by session - <tags>: <why>  | one session - ... | tickets - ...
#   Models: plan <model> <effort>; build <model> <effort>; range <model>-<model>
#   Planned: <n> items, <s> sessions, about <h> hours
# A build with the spec build section is PLANNED: session 1 only plans, later
# sessions build one item each on the spec's builder (or, with a range, the
# plan's pick, or, without one, the home's start model when it applies:
# _fm_sr_item_model), a stuck item moves one model up before the build stops, and
# the session limit is <s> and the hour limit twice <h>. A brief with only
# FM_SESSION_RUNNER_LINE runs as before this existed. Each session starts on
# the harness that runs its model (_fm_sr_relaunch).
#
# PROGRESS.MD. The committed file at the tip of the task's branch, never the
# working copy. Its items are checklist lines, `- [x] 3. name` passing and
# `- [ ] 3. name` not, read under `Done when` and `Review round <n>` headings
# when the file has either and from the whole file otherwise. An item's key is
# R<n>.<k> (F<n>.<k> for a fix check's, bin/fm-fix-check-lib.sh) or its
# leading number when it has one, else its whole text with
# commas read as semicolons. A planned build's plan is the `## Plan` section:
# one `### <n>. name` entry per item with `Test:` and `Risk:`, and with a range
# `Size:` and `Model:` lines.
#
# A PASS (fm_session_runner_task) acts on a session only when it has stopped:
# its busy record reads idle with a turn ended in this session at least
# settle-seconds ago, the live classifier agrees, no status decision, blocker,
# pause, or failure of the worker's is open, its steering inbox is empty, and
# the turn left no background task or scheduled wake-up
# (fm_busy_background_count). One left past background-seconds gets one
# `check: session-runner` wake and the run keeps waiting. Then it closes and
# records the session and either finishes the run (a `done` line or a recorded
# PR), stops it with one `check: session-runner` wake, or relaunches a fresh
# session through bin/fm-control.sh relaunch with a note.
# A relaunch made by someone else (a new spawn_gen) closes the open session
# and opens the next one without a relaunch of the runner's own.
#
# FINISHED SESSIONS (_fm_sr_pause_closable). A worker that ends a finished
# session with a pause asking for the next one does not hold its own build. A
# pass closes the worker's open `paused` line itself and goes on in the same
# pass when the session's turn has ended as above, the line was written in this
# session with no `[on=]` tag or `[on=other-work]`, its words ask for a session
# to come ("next session", "fresh session(s)", or "session <n+1>" in session
# <n>, any case), and the committed PROGRESS.md shows this session's job done
# (_fm_sr_job_done: its item ticked, or the plan complete after a planning
# session). The close is one `resolved` line of the runner's own, under the
# pause's key (_fm_sr_pause_close), and the next session's note quotes the
# pause and asks for a fresh pause if its words name something not done yet.
# Anything else holds as before. Time held after a session's turn ended (a
# pause, decision, blocker, captain hold, or spec decision) is counted in the
# limits-wait record below and left out of the hour cap.
#
# CLAUDE LIMITS (bin/fm-claude-limits.sh owns the gate). Once a Claude task's
# session has stopped, and before anything for the next session is written, a
# pass reads the home's limits gate once. While it reads low the pass prints
# limits-wait and changes nothing of the run: no record key, ledger line, spec
# copy, close, or relaunch, so the next pass takes up the same intent. It
# touches state/claude-limits-blocked/<id> (the gate's notice counts them) and
# counts the wait in state/<id>.session-runner-blocked (blocked_secs and
# blocked_mark), which the hour cap subtracts. A task with a running turn, a
# Codex task, and an ok, unknown, or stale gate go on as before. The runner's
# own relaunch passes --despite-limits, since this pass already read the gate.
# A pass waits the same way, printing account-wait, while the account the
# Bridge's moves set on the spec is itself under the start floor
# (bin/fm-moves.sh floor, which tells firstmate once per account and reset),
# whatever the others have left. It leaves claude-limits-blocked/ alone, because that wait is the captain's pick.
#
# SPEC COPY (_fm_sr_spec_copy; bin/fm-spec-snapshot-lib.sh owns the read, its
# records, and when it applies). A spec build of a tracker issue reads its
# issue once at each session start, after the open session has stopped and
# before it is closed. That one copy is handed to the launch for the brief
# (FM_SPAWN_SPEC_SNAPSHOT), read for the next session's model, and given to
# the quick check of each item that session passes. A read that fails is tried
# again at each pass (one a minute) for FM_SPEC_SNAPSHOT_WINDOW_SECS (180)
# seconds. A read that still fails, a spec without its `build` label, a changed
# Build shape line, or changed Done-when numbering starts no session: the
# runner appends one `needs-decision [key=spec-read|spec-label|spec-shape|
# spec-items]` line to the task's status file (`[on=external]` for the read,
# `[on=architect]` for the others), which holds the run and tells firstmate. It reads the spec again at every pass and appends
# the `resolved` line itself once the spec reads as the build expects, which
# `bin/fm-session-runner.sh spec-accept` makes true for a changed shape or
# numbering that is to stand. When an item's words change after it passed, its
# check runs again on them ("CHANGED WORDS" below).
#
# QUICK CHECK (planned builds). Each item a build session passes gets one
# detached cross-family check (fm_session_runner_check): the review profile
# config/crew-dispatch.json names for the builder's family, run headless and
# read-only on the item's Done-when line, its plan's test, and the session's
# diff. Each gap it finds becomes a gap entry in the task's standing record
# (bin/fm-standing-lib.sh) at the next pass, and every launch renders every open
# entry, so a gap reaches each later session until the committed PROGRESS.md
# ticks it under a `Quick-check gaps` heading, `- [x] G<n>. <what was done>`,
# or a review round takes it as a finding.
#
# REVIEW ROUNDS (fm_session_runner_review). Firstmate hands each review round's
# findings to the run; a fresh session fixes them as a checklist. Round two
# fixes only critical findings and round one's fixes it finds only partly done
# (`partial:`), and files the rest as `bug` issues; there is no round three.
# The spec's review level (bin/fm-moves.sh level) sets how many rounds there
# are: one at light, two at standard and heavy. It is read as each round is
# handed over, so a level raised after round one opens round two.
# When round two holds a partly done fix and the build is planned, its fix
# sessions run one model up from the spec's builder (_fm_sr_next_up), or on the
# builder when the spec names nothing above it, and say so in their record.
# The last round's critical fixes get a fix check before the run finishes, and
# round one's need one before the merge when no round two follows
# (bin/fm-fix-check-lib.sh owns it). A ship task with a recorded pull request
# and no run takes the same handover; each review linked to the round gets its
# own findings proof (bin/fm-review-proof-lib.sh owns the links).
#
# WHEN A BUILD STOPS (config/session-runner, all optional; defaults in
# parentheses). A build is stopped by one count: its empty sessions in total
# since its release or its last go-on (a building or review session whose close
# records no newly passed item, `empty_sessions` in the run record; a session
# that ends because every item passes is never empty). The second empty
# session steps the next session one model up for the item it was on, once per
# release and once more after each go-on (_fm_sr_up_for, planned builds only);
# the third empty session stops the build. No session limit and no hours limit
# stop a build: `max-sessions`, `max-hours`, a spec's Planned line, and a run
# record's max_sessions and max_hours are read without error and ignored by a
# build (a climb's review round keeps them).
#   max-tokens=<n>          (20000000) input + output + cache-write tokens a
#                                 build may use from its release, and again from
#                                 each go-on; cache reads are recorded but not
#                                 counted
#   max-idle-sessions=<n>   (2)   planning sessions in a row that pass no new
#                                 item (and a climb's review rounds)
#   settle-seconds=<n>      (120) idle time before a stopped session is acted on
#   check-seconds=<n>       (900) time limit of one quick check
#   background-seconds=<n>  (3600) idle time with background work still pending
#                                 before firstmate is told
#   quick-check=0                 turns quick checks off for the home
#   floor-projects=<a,b>          projects added to the Opus floor (darkpoolz
#                                 always has it)
#   enabled=0                     turns the runner off for the whole home
#   max-sessions=<n>, max-hours=<n>  read and ignored by a build (a climb's
#                                 review round still stops at them)
#
# STOPS. A stop only the spec's plan can fix is its architect's
# (_fm_sr_stop_architect): three empty sessions, the token limit, a plan never
# complete, or a spec naming no model an item needs. When another stop (a
# missing PROGRESS.md, a failed relaunch, an unmet model floor) and the third
# empty close happen at once, the other is made and named first. If firstmate
# started the next session before the third empty close was recorded, that
# session runs to its end and the build stops after it, naming it. Its fm:run
# wait is on architect, and a detached step (fm_session_runner_ask)
# asks the architect once per stop with `<board command> ask --from
# <climb-board-as> --to architect-<repo> --id fm-stop-<id>-s<session>`
# (fm_board_command, _fm_fc_architect), a question of at most
# FM_SR_QUESTION_MAX characters (_fm_sr_stop_question). The stop's ask record
# (state/<id>.session-runner-ask), written before the stop itself, keeps how
# far the stop and the sending got until a pass settles it
# (_fm_sr_ask_settle): a question that cannot be sent, whose step never
# started within FM_SR_ASK_GRACE seconds, whose step died, or whose stopping
# pass ended before handing it on moves the wait to firstmate, with the
# stop's time, and the wake carries its text; nothing retries it. Every other stop is firstmate's (_fm_sr_stop). The
# stopped record and its wait carry one time. bin/fm-session-runner.sh go-on
# (fm_session_runner_go_on) answers "go on": it empties the count of empty
# sessions, renews the step-up, sets max_tokens to the tokens used so far plus
# max-tokens, and sets go_on, and keeps outcome=stopped until the next session
# starts, so the next pass starts it without closing one again and a runner
# without go-on does nothing. A stop before that session starts is firstmate's.
# A token stop reached when an item was due its step-up records due_step, which
# the session after go-on takes if the item still fails (else the run's report
# says it was dropped).
#
# RECORDS. state/<id>.session-runner holds the run's current state (key=value).
# data/<id>/sessions.jsonl gets one JSON object per closed session: number,
# phase, item, model, why it ran on that model for a planned build session or a round two
# (model_why, else null), started, ended, tokens {input, output, cache_read,
# cache_write} or null, passed and reopened item keys, the count of empty sessions after it (`empty`, null for a
# planning session; `go_on: true` on the first session after a go-on), the items passing and
# failing at its end, the items whose quick-check gaps it was given to fix
# first, the branch
# tip, and how it ended. "Reopened" are items some PROGRESS.md commit in the
# session turned from passing back to failing. data/<id>/quick-checks/ holds one
# JSON result per check (`recorded` once its gaps are in the standing record)
# beside the prompt it was given, data/<id>/review-<n>.md each round's checklist and
# filed bugs, and data/<id>/session-runner-report.md is rewritten from those
# records whenever the run stops or finishes. A failed relaunch leaves
# bin/fm-control.sh's output in data/<id>/session-runner-relaunch.log.
#
# FLEET LEDGER. While the home's opt-in fleet activity ledger is on
# (docs/fleet-ledger.md owns its records), the run also writes there, through
# _fm_sr_ledger: its planning and building phases, the items passing each time
# the committed checklist changes, each quick check started and done, a model
# step-up, a stop (with a wait on the architect or firstmate until the run goes
# on, "STOPS", or, for the Build shape stop, until the same job makes progress,
# _fm_sr_ledger_recovered), and each review round's findings. A spec build run as one
# conversation gets the items passing and its review rounds recorded the same
# way.

FM_SESSION_RUNNER_LINE='This build runs session by session.'
FM_SESSION_RUNNER_SPEC_LINE='This is a spec build: keep its notes and sessions as this section says.'
FM_SR_SHAPE_STOP_REASON="its brief says this build runs session by session, but the spec's Build shape says one session"
FM_SR_FLOOR_PROJECTS_BUILTIN=darkpoolz

# fm_session_runner_config <config-dir>: set the caps; fail when the home
# turned the runner off.
fm_session_runner_config() {
  local file=$1/session-runner line key value
  FM_SR_MAX_SESSIONS=8
  FM_SR_MAX_HOURS=12
  FM_SR_MAX_TOKENS=20000000
  FM_SR_MAX_IDLE=2
  FM_SR_SETTLE=120
  FM_SR_CHECK_SECS=900
  FM_SR_BACKGROUND_SECS=3600
  FM_SR_QUICK_CHECK=1
  FM_SR_FLOOR_PROJECTS=$FM_SR_FLOOR_PROJECTS_BUILTIN
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    [ "$key:$value" != enabled:0 ] || return 1
    [ "$key:$value" != quick-check:0 ] || FM_SR_QUICK_CHECK=0
    if [ "$key" = floor-projects ]; then
      FM_SR_FLOOR_PROJECTS="$FM_SR_FLOOR_PROJECTS,$value"
      continue
    fi
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      max-sessions) FM_SR_MAX_SESSIONS=$value ;;
      max-hours) FM_SR_MAX_HOURS=$value ;;
      max-tokens) FM_SR_MAX_TOKENS=$value ;;
      max-idle-sessions) FM_SR_MAX_IDLE=$value ;;
      settle-seconds) FM_SR_SETTLE=$value ;;
      check-seconds) FM_SR_CHECK_SECS=$value ;;
      background-seconds) FM_SR_BACKGROUND_SECS=$value ;;
    esac
  done < "$file"
  return 0
}

# fm_session_runner_brief <data-dir> <id>: the task's instructions file.
fm_session_runner_brief() {
  local brief
  for brief in "$1/$2/launch-brief.md" "$1/$2/brief.md"; do
    [ -f "$brief" ] || continue
    printf '%s\n' "$brief"
    return 0
  done
  return 1
}

# fm_session_runner_opted_in <data-dir> <id>: the runner runs this task.
fm_session_runner_opted_in() {
  local brief
  brief=$(fm_session_runner_brief "$1" "$2") || return 1
  case "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" in
    planned | legacy) return 0 ;;
  esac
  return 1
}

# fm_session_runner_mode <brief-file> <spec>: how the runner treats the task:
#   planned       a spec build (bin/fm-brief.sh --spec-build) whose spec's Build
#                 shape asks for session by session, or one forced session by
#                 session with that section whose shape is not one session:
#                 plan first, then one item each
#   legacy        a brief carrying FM_SESSION_RUNNER_LINE without the spec
#                 build section: one item each, as before plans and models
#                 (a one-session shape stops it, in fm_session_runner_task)
#   climb         a spec build whose spec's Build shape is climb
#   unscaffolded  the spec asks for session by session or a climb, and the
#                 brief lacks the spec build section (and, for session by
#                 session, the line)
#   skip          anything else, including a spec build forced session by
#                 session whose spec's Build shape says one session: its spec
#                 decides, so it runs as one conversation (its launch brief is
#                 cut to match, fm_session_runner_brief_cut)
fm_session_runner_mode() {
  local brief=$1 spec=$2 marker=0 forced=0
  grep -qxF "$FM_SESSION_RUNNER_SPEC_LINE" "$brief" 2>/dev/null && marker=1
  grep -qxF "$FM_SESSION_RUNNER_LINE" "$brief" 2>/dev/null && forced=1
  if [ "$(_fm_sr_kv "$spec" shape)" = climb ]; then
    if [ "$marker" = 1 ]; then printf 'climb\n'; else printf 'unscaffolded\n'; fi
    return 0
  fi
  if [ "$marker" = 1 ] && [ "$(_fm_sr_kv "$spec" shape)" = one-session ]; then
    printf 'skip\n'
    return 0
  fi
  if [ "$(_fm_sr_kv "$spec" shape)" = session-by-session ] || [ "$forced" = 1 ]; then
    if [ "$marker" = 1 ]; then printf 'planned\n'
    elif [ "$forced" = 1 ]; then printf 'legacy\n'
    else printf 'unscaffolded\n'
    fi
    return 0
  fi
  printf 'skip\n'
}

# --- the spec's lines -------------------------------------------------------

# _fm_sr_plain: markdown lines on stdin -> the same lines with block quotes,
# list bullets, checkboxes, bold markers, and backticks taken off.
_fm_sr_plain() {
  sed -e 's/^[[:space:]>]*//' -e 's/^[-*+][[:space:]]\{1,\}//' -e 's/^\[[ xX]\][[:space:]]*//' \
    -e 's/\*\*//g' -e 's/__//g' -e 's/`//g'
}

_fm_sr_model_ok() {  # <token>: a model id with an optional :effort
  case "$1" in
    '' | *[!A-Za-z0-9._/:-]* | :* | *: | *:*:*) return 1 ;;
  esac
  return 0
}

_fm_sr_model() { printf '%s\n' "${1%%:*}"; }
_fm_sr_effort() { case "$1" in *:*) printf '%s\n' "${1#*:}" ;; esac; }
_fm_sr_with_effort() { printf '%s%s\n' "$(_fm_sr_model "$1")" "${2:+:$2}"; }  # <model> <effort>

# _fm_sr_claude_names: text on stdin with Claude's spoken model names
# ("Opus 5.5") written as their ids ("claude-opus-5-5").
_fm_sr_claude_names() {
  perl -pe 's/\b(Fable|Opus|Sonnet|Haiku)\s+(\d+)\.(\d+)\b/"claude-" . lc($1) . "-$2-$3"/gie'
}

# _fm_sr_model_effort <words>: "<model> [<effort>]" -> model:effort, or fail.
_fm_sr_model_effort() {
  local model effort extra
  read -r model effort extra <<< "$(printf '%s' "$1" | _fm_sr_claude_names)"
  [ -z "$extra" ] && _fm_sr_model_ok "$model" || return 1
  case "$model" in *:*) return 1 ;; esac
  case "$effort" in '' | low | medium | high | xhigh | max) ;; *) return 1 ;; esac
  printf '%s\n' "$model${effort:+:$effort}"
}

# fm_session_runner_spec_model <spec-file> <plan|build>: the model the spec's
# Models line names for that session role, without its effort, Claude's spoken
# names written as ids ("Opus 5.5" -> claude-opus-5-5) and any other name kept
# in the spec's own words ("GPT 6.2 Sol"); nothing when the spec has no Models
# line, the line defers to firstmate's rules, or it names no model for the
# role. The fleet ledger's spec_model reads it (bin/fm-spawn.sh), so unlike
# fm_session_runner_spec it takes a name of several words.
fm_session_runner_spec_model() {
  local line rest part role value
  line=$(_fm_sr_plain < "$1" 2>/dev/null | grep -i -m 1 '^models:') || return 0
  rest=${line#*:}
  case "$(printf '%s' "$rest" | tr '[:upper:]' '[:lower:]')" in *firstmate*) return 0 ;; esac
  while [ -n "$rest" ]; do
    part=${rest%%;*}
    [ "$part" != "$rest" ] && rest=${rest#*;} || rest=
    part=$(printf '%s' "$part" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    role=$(printf '%s' "${part%%[[:space:]]*}" | tr '[:upper:]' '[:lower:]')
    case "${role%:}" in
      plan | planning | planner) [ "$2" = plan ] || continue ;;
      build | builder) [ "$2" = build ] || continue ;;
      *) continue ;;
    esac
    value=$(printf '%s' "${part#"${part%%[[:space:]]*}"}" | _fm_sr_claude_names \
      | sed -E 's/^[[:space:]]+//; s/[[:space:]]+(low|medium|high|xhigh|max)$//I; s/:(low|medium|high|xhigh|max)$//I')
    [ -z "$value" ] || printf '%s\n' "$value"
    return 0
  done
}

# fm_model_same <model> <model>: succeed when the two name the same model by
# name and version, ignoring case, a provider prefix ("openai-codex/"), an
# effort suffix, Claude's "claude-" prefix, and whether words are joined by
# spaces, dots, dashes or underscores ("GPT 6.2 Sol" is openai-codex/gpt-6.2-sol).
fm_model_same() {
  local a b
  a=$(_fm_model_key "$1") b=$(_fm_model_key "$2")
  [ -n "$a" ] && [ "$a" = "$b" ]
}

_fm_model_key() {
  printf '%s' "$1" | _fm_sr_claude_names | tr '[:upper:]' '[:lower:]' \
    | sed -E 's#^.*/##; s/:.*$//; s/\[[^]]*\]$//; s/[[:space:]._-]+/-/g; s/^-+//; s/-+$//; s/^claude-//'
}

# fm_session_runner_spec <brief-file> prints the spec lines it reads, one
# key=value each:
#   shape     session-by-session, one-session, tickets, climb, or the line's
#             own text
#   vital     1 when a session-by-session shape's tags (its words before the
#             first colon) hold the word vital, any case
#   climb     script or judged, from a climb's Build shape (its kind after an
#             em dash, en dash, or hyphen)
#   models    rules, when the Models line defers to firstmate's rules
#   plan, build, scorer   <model>[:<effort>]
#   judges    other-family
#   low, high     the range's two ends, lowest first
#   sessions, hours, items, rounds   from the Planned line, the estimate
#   limit_rounds, limit_hours, limit_tokens   a climb's caps, from its Limits
#             line, 10, 6 and 20000000 for any part it leaves out
# A line that cannot be read prints error=<why> instead of its keys. The
# Models line must name a build model, a plan model too when the shape is
# session by session, and a scorer model and no plan model or range in a
# climb; scorer and judges are words of a climb only.
fm_session_runner_spec() {
  local brief=$1 line low rest part role value err='' plan='' build='' rlow='' rhigh='' n shape='' kind
  local scorer='' judges=''
  line=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^build shape:') || line=
  if [ -n "$line" ]; then
    low=$(printf '%s' "${line#*:}" | sed 's/^[[:space:]]*//' | tr '[:upper:]' '[:lower:]')
    case "$low" in
      'session by session'* | session-by-session*) shape='session-by-session' ;;
      'one session'*) shape='one-session' ;;
      tickets*) shape=tickets ;;
      climb | climb[!a-z]*) shape=climb ;;
      *) shape=$(printf '%s' "${line#*:}" | sed 's/^[[:space:]]*//') ;;
    esac
    printf 'shape=%s\n' "$shape"
    # Its tags are the words before the line's first colon after the label.
    if [ "$shape" = session-by-session ] && printf '%s' "${low%%:*}" | grep -qiw vital; then
      printf 'vital=1\n'
    fi
    if [ "$shape" = climb ]; then
      # The architect writes an em dash before the kind; an en dash or a hyphen
      # reads the same, since specs are typed by hand.
      kind=$(printf '%s' "$low" | perl -CSD -ne 'print lc $1 if /^climb\s*(?:\x{2014}|\x{2013}|-+)\s*(script|judged)\b/i')
      if [ -n "$kind" ]; then
        printf 'climb=%s\n' "$kind"
      else
        printf 'error=the Build shape line says climb but not script or judged\n'
      fi
    fi
  fi
  line=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^models:') || line=
  if [ -n "$line" ]; then
    rest=${line#*:}
    case "$(printf '%s' "$rest" | tr '[:upper:]' '[:lower:]')" in
      *firstmate*) rest=; printf 'models=rules\n' ;;
    esac
    while [ -n "$rest" ]; do
      part=${rest%%;*}
      [ "$part" != "$rest" ] && rest=${rest#*;} || rest=
      part=$(printf '%s' "$part" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
      [ -n "$part" ] || continue
      role=$(printf '%s' "${part%%[[:space:]]*}" | tr '[:upper:]' '[:lower:]')
      role=${role%:}
      value=$(printf '%s' "${part#"${part%%[[:space:]]*}"}" | sed 's/^[[:space:]]*//')
      case "$role" in
        plan | planning | planner)
          plan=$(_fm_sr_model_effort "$value") || err="the plan model '$value' is not one model id and an effort"
          [ "$shape" != climb ] || err="a climb names no plan model"
          ;;
        scorer)
          if [ "$shape" != climb ]; then
            err="'$role' is not plan, build, or range"
          else
            scorer=$(_fm_sr_model_effort "$value") || err="the scorer model '$value' is not one model id and an effort"
          fi
          ;;
        judges)
          if [ "$shape" != climb ]; then
            err="'$role' is not plan, build, or range"
          elif [ "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]' | tr -s '[:space:]' ' ' | sed 's/ $//')" = 'other family' ]; then
            judges=other-family
          else
            err="judges takes only 'other family', not '$value'"
          fi
          ;;
        build | builder)
          build=$(_fm_sr_model_effort "$value") || err="the build model '$value' is not one model id and an effort"
          ;;
        range)
          value=$(printf '%s' "$value" | _fm_sr_claude_names | perl -CSD -pe 's/\s*(\x{2013}|\x{2014}|\s+to\s+|\s+-\s+)\s*/\t/')
          rlow=${value%%$'\t'*}
          rhigh=${value#*$'\t'}
          if [ "$rlow" = "$value" ] || ! _fm_sr_model_ok "$rlow" || ! _fm_sr_model_ok "$rhigh"; then
            err="the range '${part#* }' is not two model ids joined by a dash"
            rlow='' rhigh=''
          fi
          [ "$shape" != climb ] || err="a climb names no range"
          ;;
        *) err="'$role' is not plan, build, or range" ;;
      esac
    done
    case "$line" in
      *[Ff]irstmate*) ;;
      *)
        # Only a session-by-session build has a planning session to name.
        [ -n "$err" ] || [ -n "$plan" ] || [ "$shape" != session-by-session ] || err="it names no plan model"
        [ -n "$err" ] || [ -n "$build" ] || err="it names no build model"
        [ -n "$err" ] || [ -n "$scorer" ] || [ "$shape" != climb ] || err="it names no scorer model"
        ;;
    esac
    if [ -n "$err" ]; then
      printf 'error=the Models line cannot be read: %s\n' "$err"
    else
      [ -z "$plan" ] || printf 'plan=%s\n' "$plan"
      [ -z "$build" ] || printf 'build=%s\n' "$build"
      [ -z "$scorer" ] || printf 'scorer=%s\n' "$scorer"
      [ -z "$judges" ] || printf 'judges=%s\n' "$judges"
      [ -z "$rlow" ] || printf 'low=%s\nhigh=%s\n' "$rlow" "$rhigh"
    fi
  fi
  line=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^planned:') || line=
  if [ -n "$line" ]; then
    n=$(printf '%s\n' "${line#*:}" | grep -o -i '[0-9][0-9]*[[:space:]]*items\{0,1\}' | head -n 1 | grep -o '^[0-9]*')
    [ -z "$n" ] || printf 'items=%s\n' "$n"
    n=$(printf '%s\n' "${line#*:}" | grep -o -i '[0-9][0-9]*[[:space:]]*sessions\{0,1\}' | head -n 1 | grep -o '^[0-9]*')
    [ -z "$n" ] || [ "$n" -lt 1 ] || printf 'sessions=%s\n' "$n"
    n=$(printf '%s\n' "${line#*:}" | grep -o -i '[0-9][0-9.]*[[:space:]]*h' | head -n 1 | grep -o '^[0-9][0-9.]*')
    # Whole hours, rounded up.
    [ -z "$n" ] || printf 'hours=%s\n' "$(awk -v h="$n" 'BEGIN { n = int(h); if (n < h) n++; if (n < 1) n = 1; print n }')"
    n=$(printf '%s\n' "${line#*:}" | grep -o -i '[0-9][0-9]*[[:space:]]*rounds\{0,1\}' | head -n 1 | grep -o '^[0-9]*')
    [ -z "$n" ] || printf 'rounds=%s\n' "$n"
  fi
  if [ "$shape" = climb ]; then
    line=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^limits:') || line=
    _fm_sr_limits "${line#*:}" "$line"
  fi
  return 0
}

# _fm_sr_limits <text> <whole-line>: a climb's caps from the text after
# "Limits:", each part it leaves out at its default. Its parts, split at
# commas, semicolons, and "and", must each read whole as <n> rounds,
# <n> hours (h, hr, hrs; a decimal with a leading digit), or <n> tokens
# (after k, thousand, m, or million, or none), each at most once; anything
# else, no part at all, or a cap of zero prints error=<why>.
_fm_sr_limits() {
  perl -e '
    my ($t, $line) = (lc($ARGV[0]), $ARGV[1]);
    my %cap = (rounds => 10, hours => 6, tokens => 20000000); my %got;
    my %unit = (m => 1e6, million => 1e6, k => 1e3, thousand => 1e3);
    sub bad { print "error=the Limits line cannot be read: $_[0]\n"; exit }
    $t =~ s/^\s+|\s+$//g; $t =~ s/\.$//;
    for my $p (split /\s*(?:[,;]|\band\b)\s*/, $t) {
      next if $p eq "" && $t ne "";
      my ($k, $v);
      if ($p =~ /^(\d+)\s*rounds?$/) { ($k, $v) = ("rounds", $1) }
      elsif ($p =~ /^(\d+(?:\.\d+)?)\s*(?:hours?|hrs?|h)$/) { ($k, $v) = ("hours", $1 + 0) }
      elsif ($p =~ /^(\d+(?:\.\d+)?)\s*(k|thousand|m|million)?\s*tokens?$/) {
        $v = $1 * ($unit{$2 // ""} // 1);
        bad("\"$p\" is not a whole number of tokens") if $v != int($v);
        $k = "tokens";
      } else { bad("\"$p\" is not <n> rounds, <n> hours, or <n> tokens") }
      bad("it names $k twice") if $got{$k}++;
      $cap{$k} = $v;
    }
    bad("it names no rounds, hours, or tokens") if $line ne "" && !%got;
    bad("a cap of zero stops the climb before it starts") if !$cap{rounds} || !$cap{hours} || !$cap{tokens};
    print "limit_rounds=$cap{rounds}\nlimit_hours=$cap{hours}\nlimit_tokens=$cap{tokens}\n";
  ' "$1" "$2"
}

_fm_sr_kv() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1; }  # <kv-text> <key>

# fm_session_runner_spec_items <brief-file> prints "<n>\t<text>" for each
# numbered item under the spec's first Done-when heading.
fm_session_runner_spec_items() {
  _fm_sr_plain < "$1" | awk '
    function flush() { if (n != "") { gsub(/[[:space:]]+/, " ", text); sub(/ $/, "", text); print n "\t" text; got = 1 } n = ""; text = "" }
    /^#+[[:space:]]/ {
      if (inside) { flush(); if (got) exit; inside = 0 }
      if (tolower($0) ~ /done[ -]when/) inside = 1
      next
    }
    !inside { next }
    match($0, /^[0-9]+[.)][[:space:]]+/) {
      flush()
      n = substr($0, 1, RLENGTH); sub(/[.)].*$/, "", n)
      text = substr($0, RLENGTH + 1)
      next
    }
    n != "" && $0 ~ /[^[:space:]]/ { text = text " " $0 }
    END { flush() }'
}

# _fm_sr_kv_all <kv-text> <key>: every value of a key that may repeat.
_fm_sr_kv_all() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

# fm_session_runner_climb <brief-file> prints a climb spec's own lines, one
# key=value each, read from the brief as it stands (headings and lines inside
# code fences are skipped):
#   target    <name> <number> <lower|higher>     one per Target item
#   floor     <name> <what must hold>             one per Floor item
#   heldback  improves
#     (the Done-when items, numbered or not, under the first Done-when heading)
#   part_builder, part_scorer, part_judges   1 for each such sub-heading
#   goal, score, screen, measures, heldback_rule, capture, work,
#   requirements, house_rules   the one-line keys under the Climb heading
#   score_name, score_unit, score_dir   the Score line's three parts
#   screen_app    the app key after "yes" on the Screen line
#   private_note  1 when the Held-back rule is "private note"
#   may_change, locked   one path each, read from the raw line so `__` and
#                        `**` survive, written as git names it (no empty or
#                        . segment); `Locked: none`, bold or not, is none,
#                        while `none` in backticks or __none__ is a path
#   criterion <name> <definition>, examples <name> <paths>   one per line
#   gate_slow_scorer  1 when a line under Gates for release reads
#                     `Slow scorer: Josh's yes` (or the captain's), with
#                     nothing after it but the date of the yes (2026-11-30,
#                     30 Nov 2026, Nov 30, 2026; after a comma, "on", or
#                     in brackets)
# A line it cannot read adds error=<why>; fm_session_runner_climb_check says
# which required line is missing.
fm_session_runner_climb() {
  perl -CSD -e '
    use strict; use warnings;
    my ($fence, $dw, $dwdone, $climb, $climbdone, $gate, $part) = (0, 0, 0, 0, 0, 0, "");
    my (@items, $cur, %seen, @err, @out);
    my %single = ("goal" => "goal", "score" => "score", "screen" => "screen", "measures" => "measures",
      "held-back rule" => "heldback_rule", "held back rule" => "heldback_rule", "capture" => "capture",
      "work" => "work", "requirements" => "requirements", "house rules" => "house_rules");
    sub plain { my $s = shift; $s =~ s/\*\*//g; $s =~ s/__//g; $s =~ s/`//g; $s =~ s/\s+/ /g; $s =~ s/^ | $//g; return $s }
    sub name_ok { return $_[0] =~ /^[a-z][a-z0-9-]*$/ }
    sub item_end { push @items, $cur if defined $cur; undef $cur }
    while (my $l = <>) {
      chomp $l; $l =~ s/\r$//;
      if ($l =~ /^\s*(?:```|~~~)/) { $fence = !$fence; next }
      next if $fence;
      my $s = $l; $s =~ s/^[\s>]*//;
      if ($s =~ /^(#+)\s+(.*)$/) {
        my $lvl = length $1; my $t = lc plain($2); $t =~ s/\s*#+$//;
        if ($dw) { item_end(); $dw = 0; $dwdone = 1 }
        if ($climb && $lvl <= $climb) { $climb = 0; $climbdone = 1 }
        $gate = 0 if $gate && $lvl <= $gate;
        if (!$dwdone && $t =~ /done[ -]when/) { $dw = 1; next }
        if (!$climb && !$climbdone && $t eq "climb") { $climb = $lvl; $part = ""; next }
        if (!$gate && $t =~ /^gates? for release\b/) { $gate = $lvl; next }
        if ($climb) {
          $part = $t =~ /^(builder|scorer|judges)$/ ? $1 : "other";
          push @out, "part_$part=1" if $part ne "other" && !$seen{"part $part"}++;
        }
        next;
      }
      if ($gate) {
        # Only the affirmative line counts, with at most the date of the yes
        # after it: anything else after the yes (asking, awaiting, expiring,
        # conditioning) is not the yes.
        (my $g = lc plain($s)) =~ s/^[-*+]\s+//;
        $g =~ s/\x{2019}/\x27/g;
        my $mon = qr/jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?/;
        my $date = qr/\d{4}-\d{2}-\d{2}|\d{1,2}\s+$mon(?:\s+\d{4})?|$mon\s+\d{1,2}(?:,?\s+\d{4})?/;
        if ($g =~ /^slow scor(?:er|ing)\s*:\s*(?:josh|the captain|captain)(?:\x27s)?\s+yes\b(.*)$/) {
          my $rest = $1;
          push @out, "gate_slow_scorer=1"
            if ($rest =~ /^\s*\.?\s*$/ || $rest =~ /^(?:\s*[,;:]\s*|\s+)(?:(?:on|given)\s+)?(?:$date)\s*\.?\s*$/
                || $rest =~ /^\s*\(\s*(?:(?:on|given)\s+)?(?:$date)\s*\)\s*\.?\s*$/) && !$seen{gate}++;
        }
      }
      if ($dw) {
        $s =~ s/^[-*+]\s+//; $s =~ s/^\[[ xX]\]\s*//;
        if ($s !~ /\S/) { item_end(); next }
        if ($s =~ s/^\d+[.)]\s+//) { item_end(); $cur = { n => 1, t => $s } }
        elsif (plain($s) =~ /^(?:target|floor|held[ -]back)\b/i) { item_end(); $cur = { n => 0, t => $s } }
        elsif (defined $cur) { $cur->{t} .= " $s" }
        next;
      }
      next unless $climb;
      $s =~ s/^[-*+]\s+//;
      next unless $s =~ /^(\*\*|__)?([A-Za-z][A-Za-z0-9 -]*?)(?:\1)?\s*:(?:\1)?\s*(.*?)\s*$/;
      my ($k, $raw) = (lc $2, $3); $k =~ s/\s+/ /g;
      my $v = plain($raw);
      if ($k eq "may change" || $k eq "locked") {
        my $key = $k eq "locked" ? "locked" : "may_change";
        push @err, "the Climb part has two $k lines" if $seen{$key}++;
        # Only a plain none (bold or not) locks nothing: `none` and __none__
        # are paths.
        (my $bare = $raw) =~ s/^\s+|\s+$//g;
        $bare =~ s/^\*\*(.*)\*\*$/$1/;
        next if $key eq "locked" && $bare =~ /^none\.?$/i;
        for my $p (split /;/, $raw) {
          $p =~ s/^\s+|\s+$//g; $p =~ s/^`//; $p =~ s/`$//; $p =~ s/^\s+|\s+$//g;
          next if $p eq "";
          if ($p =~ /[*?\[]/) { push @err, "the $k path $p has a wildcard; name plain files or folders"; next }
          if ($p =~ m{^/} || $p =~ m{(?:^|/)\.\.(?:/|$)}) { push @err, "the $k path $p leaves the project"; next }
          # As git names it: no empty or . segment, so src//a/./b is src/a/b.
          my $c = join "/", grep { $_ ne "" && $_ ne "." } split m{/}, $p;
          push @out, "$key=" . ($c eq "" ? "." : $c);
        }
      } elsif ($k =~ /^(criterion|examples) (\S+)$/) {
        my ($what, $n) = ($1, $2);
        if (!name_ok($n)) { push @err, "the $what name $n is not one lowercase word"; next }
        push @err, "the Climb part has two $what $n lines" if $seen{"$what $n"}++;
        my $val = $what eq "examples" ? do { (my $x = $raw) =~ s/`//g; $x } : $v;
        push @out, "$what=$n $val";
      } elsif (my $key = $single{$k}) {
        push @err, "the Climb part has two $k lines" if $seen{$key}++;
        push @out, "$key=$v";
        if ($key eq "score") {
          my @f = map { my $x = $_; $x =~ s/^\s+|\s+$//g; $x } split /,/, $v;
          if (@f >= 3 && name_ok($f[0]) && $f[-1] =~ /^(lower|higher) is better\.?$/i) {
            push @out, "score_name=$f[0]", "score_unit=" . join(", ", @f[1 .. $#f - 1]), "score_dir=" . lc $1;
          } else {
            push @err, "the Score line is not <name>, <unit>, lower or higher is better";
          }
        } elsif ($key eq "screen") {
          if ($v =~ /^no\.?$/i) { $out[-1] = "screen=no" }
          elsif ($v =~ /^yes\b[,:;]?\s*(.*?)\.?$/i) { $out[-1] = "screen=yes"; push @out, "screen_app=$1" if $1 ne "" }
          else { push @err, "the Screen line says neither no nor yes" }
        } elsif ($key eq "heldback_rule" && $v =~ /^private note\.?$/i) {
          push @out, "private_note=1";
        }
      }
    }
    item_end();
    for my $it (@items) {
      my $t = plain($it->{t});
      if ($t =~ /^target\b/i) {
        if ($t =~ /^target\s+(\S+?)\s*:\s*(\d+(?:\.\d+)?)\s+or\s+(lower|higher)\s*\.?$/i && name_ok($1)) {
          push @err, "two Target items name $1" if $seen{"target $1"}++;
          push @out, "target=$1 $2 " . lc $3;
        } else {
          push @err, "the Done-when item \"$t\" is not Target <name>: <number> or lower|higher";
        }
      } elsif ($t =~ /^floor\b/i) {
        if ($t =~ /^floor\s+(\S+?)\s*:\s*(\S.*)$/i && name_ok($1)) {
          push @err, "two Floor items name $1" if $seen{"floor $1"}++;
          push @out, "floor=$1 $2";
        } else {
          push @err, "the Done-when item \"$t\" is not Floor <name>: <what must hold>";
        }
      } elsif ($t =~ /^held[ -]back\b/i) {
        if ($t =~ /^held[ -]back\s*:\s*improves\s*\.?$/i) { push @out, "heldback=improves" unless $seen{heldback}++ }
        else { push @err, "the Done-when item \"$t\" is not Held back: improves" }
      } elsif ($it->{n}) {
        push @err, "a climb holds only Target, Floor and Held back items in Done when, not \"$t\"";
      }
    }
    print "$_\n" for @out;
    print "error=$_\n" for @err;
  ' "$1"
}

# fm_session_runner_climb_part <brief-file> <builder|scorer|judges> prints
# that sub-heading's lines under the Climb heading word for word (quote
# markers dropped, blank lines at either end trimmed), up to the next heading
# of its level or above; it fails, printing nothing, when there is none.
# Headings inside code fences do not count.
fm_session_runner_climb_part() {
  perl -CSD -e '
    use strict; use warnings;
    my $want = shift @ARGV;
    my ($fence, $climb, $climbdone, $in, @out) = (0, 0, 0, 0);
    sub plain { my $s = shift; $s =~ s/\*\*|__|`//g; $s =~ s/\s+/ /g; $s =~ s/^ | $//g; return lc $s }
    while (my $l = <>) {
      chomp $l; $l =~ s/\r$//;
      my $s = $l; $s =~ s/^\s*(?:>\s?)+//;
      if ($s =~ /^\s*(?:```|~~~)/) { $fence = !$fence; push @out, $s if $in; next }
      if (!$fence && $s =~ /^(#+)\s+(.*)$/) {
        my $lvl = length $1; (my $t = plain($2)) =~ s/\s*#+$//;
        if ($in && $lvl <= $in) { last }
        if ($climb && $lvl <= $climb) { $climb = 0; $climbdone = 1 }
        if (!$climb && !$climbdone && $t eq "climb") { $climb = $lvl; next }
        if ($climb && !$in && $t eq $want) { $in = $lvl; next }
        push @out, $s if $in;
        next;
      }
      push @out, $s if $in;
    }
    shift @out while @out && $out[0] !~ /\S/;
    pop @out while @out && $out[-1] !~ /\S/;
    exit 1 unless @out;
    print "$_\n" for @out;
  ' "$2" "$1"
}

# fm_session_runner_climb_check <spec> <climb>: the output of
# fm_session_runner_spec and fm_session_runner_climb for one brief. Prints the
# first reason a climb cannot start as error=<why> and fails, or prints
# nothing. Required: Build shape, Models, a Target, Held back, Goal, May
# change, Screen, Measures, and Held-back rule; Score in a script-scored
# climb; Capture, Work, Criterion, and Examples in a judged one. Each Target
# names the Score (script) or a Criterion (judged), and a Models line that
# names models says judges other family exactly when a Judges part exists.
fm_session_runner_climb_check() {
  local spec=$1 climb=$2 kind err name names key
  err=$(_fm_sr_kv "$spec" error)
  [ -n "$err" ] || err=$(_fm_sr_kv "$climb" error)
  if [ -z "$err" ]; then
    kind=$(_fm_sr_kv "$spec" climb)
    if [ "$(_fm_sr_kv "$spec" shape)" != climb ]; then err="its Build shape line does not say climb"
    elif [ -z "$(_fm_sr_kv "$spec" build)" ] && [ "$(_fm_sr_kv "$spec" models)" != rules ]; then err="it has no Models line"
    elif [ -z "$(_fm_sr_kv "$climb" target)" ]; then err="its Done when has no Target item"
    elif [ -z "$(_fm_sr_kv "$climb" heldback)" ]; then err="its Done when has no Held back item"
    fi
  fi
  if [ -z "$err" ]; then
    for key in goal:Goal may_change:'May change' screen:Screen measures:Measures heldback_rule:'Held-back rule'; do
      [ -n "$(_fm_sr_kv "$climb" "${key%%:*}")" ] || { err="its Climb part has no ${key#*:} line"; break; }
    done
  fi
  if [ -z "$err" ]; then
    if [ "$kind" = script ]; then
      [ -n "$(_fm_sr_kv "$climb" score)" ] || err="a script-scored climb has no Score line"
      names=$(_fm_sr_kv "$climb" score_name)
    else
      for key in capture:Capture work:Work criterion:Criterion examples:Examples; do
        [ -n "$(_fm_sr_kv "$climb" "${key%%:*}")" ] || { err="a judged climb has no ${key#*:} line"; break; }
      done
      names=$(_fm_sr_kv_all "$climb" criterion | cut -d ' ' -f 1)
      if [ -z "$err" ]; then
        while IFS= read -r name; do
          [ -z "$name" ] || printf '%s\n' "$names" | grep -qxF "$name" || { err="Examples $name names no Criterion"; break; }
        done <<< "$(_fm_sr_kv_all "$climb" examples | cut -d ' ' -f 1)"
      fi
    fi
  fi
  if [ -z "$err" ]; then
    while IFS= read -r name; do
      printf '%s\n' "$names" | grep -qxF "$name" && continue
      if [ "$kind" = script ]; then err="Target $name names no score: the Score line's name is $names"
      else err="Target $name names no Criterion"
      fi
      break
    done <<< "$(_fm_sr_kv_all "$climb" target | cut -d ' ' -f 1)"
  fi
  if [ -z "$err" ] && [ "$(_fm_sr_kv "$spec" models)" != rules ]; then
    if [ -n "$(_fm_sr_kv "$spec" judges)" ] && [ -z "$(_fm_sr_kv "$climb" part_judges)" ]; then
      err="its Models line says judges other family, but it has no Judges part"
    elif [ -z "$(_fm_sr_kv "$spec" judges)" ] && [ -n "$(_fm_sr_kv "$climb" part_judges)" ]; then
      err="it has a Judges part, but its Models line does not say judges other family"
    fi
  fi
  [ -n "$err" ] || return 0
  printf 'error=%s\n' "$err"
  return 1
}

# --- PROGRESS.md -------------------------------------------------------------

# fm_session_runner_items: PROGRESS.md on stdin -> "<key>\t<1|0>" per item in
# file order, nonzero when it lists none.
fm_session_runner_items() {
  local out
  out=$(_fm_sr_item_lines) || return 1
  printf '%s\n' "$out" | awk -F '\t' '{ print $1 "\t" $2 }'
}

# _fm_sr_item_lines: PROGRESS.md on stdin -> "<key>\t<1|0>\t<text>".
_fm_sr_item_lines() {
  awk '
    { lines[NR] = $0 }
    /^#+[[:space:]]+.*([Dd]one when|[Rr]eview round)/ { scoped = 1 }
    END {
      inside = !scoped
      for (i = 1; i <= NR; i++) {
        line = lines[i]
        if (line ~ /^#+[[:space:]]/) {
          if (scoped) inside = (line ~ /[Dd]one when|[Rr]eview round/)
          continue
        }
        if (!inside) continue
        if (line !~ /^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+[^[:space:]]/) continue
        mark = line; sub(/^[[:space:]]*[-*][[:space:]]+\[/, "", mark); mark = substr(mark, 1, 1)
        text = line; sub(/^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+/, "", text)
        sub(/[[:space:]]+$/, "", text)
        key = text
        if (match(text, /^[RF][0-9]+\.[0-9]+/)) {
          key = substr(text, RSTART, RLENGTH)
        } else if (match(text, /^(Item[[:space:]]+)?[0-9]+/)) {
          key = substr(text, RSTART, RLENGTH); sub(/^Item[[:space:]]+/, "", key)
        }
        gsub(/\t/, " ", key); gsub(/,/, ";", key)
        if (key in seen) continue
        seen[key] = 1
        name = text; gsub(/\t/, " ", name)
        printf "%s\t%d\t%s\n", key, (mark == " " ? 0 : 1), name
        n++
      }
      exit(n ? 0 : 1)
    }'
}

# fm-version.py checks this capability marker in a target tree before moving a home.
# fm-version-capability: scoped-progress-notes-v1
# fm_session_runner_notes_path <data> <id> [project]: the original scaffold owns the
# binding. Neither a new spec copy nor a change in opt-in can change it.
fm_session_runner_notes_path() {
  local brief=$1/$2/brief.md binding path project=${3:-}
  if [ -e "$brief" ] || [ -L "$brief" ]; then
    binding=$(FM_SR_NOTES_PROJECT=$project LC_ALL=C awk -v marker="$FM_SESSION_RUNNER_SPEC_LINE" '
      /^# / { section = ($0 == "# Spec build"); next }
      /^## / { section = 0; next }
      section && $0 == marker { section = 2; next }
      section == 2 && /^Progress notes:/ {
        if (++count > 1 || $0 !~ /^Progress notes: /) bad = 1
        print $0
      }
      section == 2 && /^Progress project:/ {
        if (++projects > 1 || $0 !~ /^Progress project: /) bad = 1
        project = substr($0, length("Progress project: ") + 1)
      }
      END {
        expected = ENVIRON["FM_SR_NOTES_PROJECT"]
        if (bad || (count && expected != "" && project != expected)) exit 1
      }
    ' "$brief") || return 1
  fi
  if [ -z "${binding:-}" ]; then
    printf 'PROGRESS.md\n'
    return 0
  fi
  path=${binding#Progress notes: }
  [[ "$path" =~ ^\.firstmate-progress/[a-f0-9]{32}\.md$ ]] || return 1
  printf '%s\n' "$path"
}

_fm_sr_progress_at() {  # <worktree> <rev> [notes-path]
  local path=${3:-PROGRESS.md} entry
  if [ "$path" != PROGRESS.md ]; then
    entry=$(git -C "$1" ls-tree "$2" -- "$path" 2>/dev/null) || return 1
    case "$entry" in '100644 blob '* | '100755 blob '*) ;; *) return 1 ;; esac
  fi
  git -C "$1" show "$2:$path" 2>/dev/null
}

# fm_session_runner_items_at <worktree> <rev> [notes-path]: the items at rev.
fm_session_runner_items_at() {
  _fm_sr_progress_at "$1" "$2" "${3:-PROGRESS.md}" | fm_session_runner_items
}

# fm_session_runner_plan: PROGRESS.md on stdin -> "<key>\t<field>\t<value>"
# for each test, size, model, and risk line of its `## Plan` entries.
fm_session_runner_plan() {
  _fm_sr_plain | awk '
    /^##[[:space:]]/ && !/^###/ { inplan = (tolower($0) ~ /^##[[:space:]]+plan/); key = ""; next }
    !inplan { next }
    /^###[[:space:]]/ {
      head = $0; sub(/^###[[:space:]]+/, "", head); key = ""
      if (match(head, /^R[0-9]+\.[0-9]+/)) key = substr(head, RSTART, RLENGTH)
      else if (match(head, /^(Item[[:space:]]+)?[0-9]+/)) { key = substr(head, RSTART, RLENGTH); sub(/^Item[[:space:]]+/, "", key) }
      next
    }
    key == "" { next }
    match(tolower($0), /^(test|size|model|risk)[[:space:]]*:/) {
      field = tolower(substr($0, 1, RLENGTH)); sub(/[[:space:]]*:$/, "", field)
      value = substr($0, RLENGTH + 1); sub(/^[[:space:]]+/, "", value); sub(/[[:space:]]+$/, "", value)
      if (value != "" && !((key, field) in seen)) { seen[key, field] = 1; print key "\t" field "\t" value }
    }'
}

_fm_sr_plan_field() {  # <plan-lines> <key> <field>
  printf '%s\n' "$1" | awk -F '\t' -v k="$2" -v f="$3" '$1 == k && $2 == f { print $3; exit }'
}

# Sorted item keys with the given mark, one per line.
_fm_sr_keys() {  # <items> <1|0>
  printf '%s\n' "$1" | awk -F '\t' -v m="$2" 'NF >= 2 && $2 == m { print $1 }' | LC_ALL=C sort
}

_fm_sr_minus() {  # <list-a> <list-b> -> keys in a and not in b
  LC_ALL=C comm -23 <(printf '%s\n' "$1" | grep . | LC_ALL=C sort -u) <(printf '%s\n' "$2" | grep . | LC_ALL=C sort -u)
}

_fm_sr_csv() { grep . | paste -sd, - ; }

# fm_session_runner_history <worktree> <base-rev|-> <tip-rev> [notes-path] prints
#   passed=<keys>  reopened=<keys>  passing=<keys>  failing=<keys>
# (comma-joined, one per line). passed is passing at tip and not at base;
# reopened is every item a PROGRESS.md commit after base turned from passing to
# not passing. Fails when the tip lists no items.
fm_session_runner_history() {
  local wt=$1 base=$2 tip=$3 path=${4:-PROGRESS.md} items start_pass prev cur commit reopened='' range
  items=$(fm_session_runner_items_at "$wt" "$tip" "$path") || return 1
  start_pass=
  if [ "$base" != - ]; then
    start_pass=$(_fm_sr_keys "$(fm_session_runner_items_at "$wt" "$base" "$path")" 1)
    range="$base..$tip"
  else
    range=$tip
  fi
  prev=$start_pass
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    cur=$(fm_session_runner_items_at "$wt" "$commit" "$path") || continue
    cur=$(_fm_sr_keys "$cur" 1)
    reopened=$(printf '%s\n%s\n' "$reopened" "$(_fm_sr_minus "$prev" "$cur")")
    prev=$cur
  done < <(git -C "$wt" log --reverse --format=%H "$range" -- "$path" 2>/dev/null)
  printf 'passed=%s\n' "$(_fm_sr_minus "$(_fm_sr_keys "$items" 1)" "$start_pass" | _fm_sr_csv)"
  printf 'reopened=%s\n' "$(printf '%s\n' "$reopened" | grep . | LC_ALL=C sort -u | _fm_sr_csv)"
  printf 'passing=%s\n' "$(_fm_sr_keys "$items" 1 | _fm_sr_csv)"
  printf 'failing=%s\n' "$(_fm_sr_keys "$items" 0 | _fm_sr_csv)"
}

# --- run record -----------------------------------------------------------

_fm_sr_rec() { printf '%s/%s.session-runner' "$1" "$2"; }

fm_session_runner_get() {  # <state> <id> <key>
  # A task with no run record answers nothing without starting sed and head.
  [ -e "$1/$2.session-runner" ] || return 0
  sed -n "s/^$3=//p" "$(_fm_sr_rec "$1" "$2")" 2>/dev/null | head -n 1
}

# fm_session_runner_set <state> <id> <key=value>...: rewrite the record with
# the given keys replaced.
fm_session_runner_set() {
  local rec
  rec=$(_fm_sr_rec "$1" "$2")
  shift 2
  _fm_sr_kv_write "$rec" "$@"
}

# _fm_sr_kv_write <file> <key=value>...: rewrite a key=value record with the
# given keys replaced.
_fm_sr_kv_write() {
  local rec=$1 tmp kv
  shift
  tmp=$(mktemp "$rec.tmp.XXXXXX") || return 1
  {
    [ -f "$rec" ] && awk -F= -v keys="$(for kv in "$@"; do printf '%s ' "${kv%%=*}"; done)" '
      BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
      !($1 in drop)' "$rec"
    for kv in "$@"; do printf '%s\n' "$kv"; done
  } > "$tmp" && mv -f "$tmp" "$rec" && return 0
  rm -f "$tmp"
  return 1
}

_fm_sr_gen_epoch() {  # <spawn_gen> -> its launch epoch
  printf '%s\n' "$1" | sed -n 's/^s\([0-9][0-9]*\)\..*/\1/p'
}

_fm_sr_json_keys() {  # <csv> -> JSON array of strings
  printf '%s\n' "$1" | tr , '\n' | grep . | jq -R . | jq -sc .
}

# --- fleet ledger ---------------------------------------------------------------

# _fm_sr_ledger <state> <fm-fleet-ledger.sh arguments...>: one record in the
# home's opt-in fleet activity ledger. Off costs one file test, and a failure
# changes nothing here. FM_SR_CONFIG is the config directory of the pass,
# review, or check under way.
_fm_sr_ledger() {
  local state=$1 config=${FM_SR_CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  shift
  [ -e "$config/fleet-ledger" ] || return 0
  FM_HOME=${FM_HOME:-} FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config \
    "${FM_SESSION_RUNNER_LEDGER:-$FM_SR_BIN/fm-fleet-ledger.sh}" "$@" >/dev/null 2>&1 || true
}

# _fm_sr_ledger_progress <state> <id> <worktree> <tip> [notes-path]: record the
# items passing in the committed notes at <tip> when their count differs from the last
# one recorded, timed by the commit that last changed the file. The tip and
# count last seen are kept in state/.<id>.fleet-ledger-progress.
_fm_sr_ledger_progress() {
  local state=$1 id=$2 wt=$3 tip=$4 config=${FM_SR_CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  local memo="$1/.$2.fleet-ledger-progress" path=${5:-PROGRESS.md} items n m at
  [ -e "$config/fleet-ledger" ] && [ -n "$tip" ] || return 0
  [ "$(sed -n 1p "$memo" 2>/dev/null)" != "$tip" ] || return 0
  if items=$(fm_session_runner_items_at "$wt" "$tip" "$path"); then
    n=$(_fm_sr_keys "$items" 1 | grep -c .)
    m=$(printf '%s\n' "$items" | grep -c .)
    if [ "$n/$m" != "$(sed -n 2p "$memo" 2>/dev/null)" ]; then
      at=$(git -C "$wt" log -1 --format=%ct "$tip" -- "$path" 2>/dev/null) || at=
      case "$at" in '' | *[!0-9]*) _fm_sr_ledger "$state" progress "$id" "$n" "$m" ;;
        *) _fm_sr_ledger "$state" progress "$id" "$n" "$m" "$at" ;;
      esac
    fi
  else
    n=$(sed -n 2p "$memo" 2>/dev/null | cut -d/ -f1)
    m=$(sed -n 2p "$memo" 2>/dev/null | cut -d/ -f2)
  fi
  printf '%s\n%s\n' "$tip" "${n:+$n/$m}" > "$memo" 2>/dev/null || true
}

# _fm_sr_ledger_one_session <config> <state> <meta> <id> <brief> [notes-path]: the items
# passing of a spec build the runner does not drive, read at each pass.
_fm_sr_ledger_one_session() {
  local wt branch tip
  [ -e "$1/fleet-ledger" ] || return 0
  grep -qxF "$FM_SESSION_RUNNER_SPEC_LINE" "$5" 2>/dev/null || return 0
  wt=$(fm_meta_get "$3" worktree)
  branch=$(fm_meta_get "$3" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || return 0
  FM_SR_CONFIG=$1 _fm_sr_ledger_progress "$2" "$4" "$wt" "$tip" "${6:-PROGRESS.md}"
}

# _fm_sr_ledger_resumed <state> <id>: clear the wait a stop opened, once the
# run is no longer stopped. The row is read from the ledger's own record of
# open waits (bin/fm-fleet-ledger.sh), so a run that never stopped costs one
# file test.
_fm_sr_ledger_resumed() {
  grep -q "^fm:run$(printf '\t')" "$1/.$2.fleet-ledger-waits" 2>/dev/null || return 0
  _fm_sr_ledger "$1" waiting "$2" fm:run clear
}

# _fm_sr_finished_turn <state> <meta> <id> <since>: print when the task's
# current worker generation finished a turn, when its busy record shows one at
# or after <since>. bin/fm-busy-event.sh refuses a write from any other
# generation, so an earlier worker cannot make this record. Only a normal turn
# end the harness itself reported counts: not a failed or interrupted turn, a
# session's exit, or a record firstmate wrote. The names are those the
# adapters post (bin/fm-spawn.sh); an unknown one proves nothing. Command
# Code's run-end is left out because its mod posts it for an interrupted run too.
_fm_sr_finished_turn() {
  local state=$1 meta=$2 id=$3 since=$4 gen busy turn source event end
  gen=$(fm_meta_get "$meta" busy_gen)
  [ -n "$gen" ] && [ "$(fm_busy_current_gen "$state" "$id")" = "$gen" ] || return 1
  busy=$(fm_busy_record_read "$state" "$id" 2>/dev/null) || return 1
  read -r turn source event _ <<< "$busy"
  [ "$turn" = idle ] || return 1
  case "$source" in fm-*) return 1 ;; esac
  fm_busy_source_trusted "$(fm_meta_get "$meta" harness)" "$source" || return 1
  case "$event" in
    stop | after-agent | agent-settled | agent-end | session-idle | session-status-idle | session-execution-succeeded | idle) ;;
    *) return 1 ;;
  esac
  end=$(_fm_sr_turn_end "$state" "$id" "$since") || return 1
  # The record may have been replaced between the two reads.
  [ "$(fm_busy_record_read "$state" "$id" 2>/dev/null)" = "$busy" ] || return 1
  printf '%s\n' "$end"
}

# _fm_sr_ledger_recovered <state> <meta> <id>: clear the fm:run wait of a
# shape stop (FM_SR_SHAPE_STOP_REASON) once the same job has made confirmed
# progress, exactly once per stop. The job was never broken by that stop, so
# its own progress is the recovery; every other stop keeps its
# wait until the run goes on or finishes.
# Confirmed progress is a commit the task's current worker made after the stop,
# in a turn that worker has finished since (_fm_sr_finished_turn). The commit
# must be on the task's branch and recorded under the current spawn_gen in
# state/<id>.git-hooks/fm-worker-commits, which firstmate's post-commit hook
# writes with the launch the committing process started under
# (bin/fm-git-strip-ai-trailers.sh), so an earlier worker's leftover process
# never counts, whenever it writes. A status line names no writer and is not
# read. Without such a record (hooks not installed, a T3 or Bridge launch, a
# launch from before the record existed) the wait stays open. The stop's time is
# the record's stop_at, else, for a record written before it, the task's last
# build.stopped row in the ledger with that reason; with neither, or with no
# launch time, nothing clears. stop_cleared=<stop time>, written once the
# ledger has closed the wait, makes a repeated pass, a restart, or a repeated
# event a no-op, and a later stop has a later time and a wait of its own. Only
# this task's own records, branch and wait are read; the run stays stopped and
# nothing is started.
_fm_sr_ledger_recovered() {
  local state=$1 meta=$2 id=$3 kind at bound end wt branch spawn_gen gen made commit found=0
  [ "$(fm_session_runner_get "$state" "$id" outcome)" = stopped ] || return 0
  [ -z "$(fm_session_runner_get "$state" "$id" go_on)" ] || return 0
  grep -q "^fm:run$(printf '\t')firstmate$(printf '\t')" "$state/.$id.fleet-ledger-waits" 2>/dev/null || return 0
  kind=$(fm_session_runner_get "$state" "$id" stop_kind)
  case "$kind" in
    shape) ;;
    '') [ "$(fm_session_runner_get "$state" "$id" reason)" = "$FM_SR_SHAPE_STOP_REASON" ] || return 0 ;;
    *) return 0 ;;
  esac
  at=$(fm_session_runner_get "$state" "$id" stop_at)
  if [ -z "$at" ]; then
    at=$(jq -r --arg task "$id" --arg reason "$FM_SR_SHAPE_STOP_REASON" \
      'select(.event == "build.stopped" and .task == $task and .reason == $reason) | .at // empty' \
      "$state/fleet-ledger.jsonl" 2>/dev/null | tail -n 1)
  fi
  case "$at" in '' | *[!0-9]*) return 0 ;; esac
  [ "$(fm_session_runner_get "$state" "$id" stop_cleared)" != "$at" ] || return 0
  spawn_gen=$(fm_meta_get "$meta" spawn_gen)
  bound=$(_fm_sr_gen_epoch "$spawn_gen")
  case "$bound" in '' | *[!0-9]*) return 0 ;; esac
  [ "$bound" -gt "$at" ] || bound=$((at + 1))
  end=$(_fm_sr_finished_turn "$state" "$meta" "$id" "$bound") || return 0
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  while read -r gen made commit; do
    [ "$gen" = "$spawn_gen" ] || continue
    case "$made" in '' | *[!0-9]*) continue ;; esac
    [ "$made" -ge "$bound" ] && [ "$made" -le "$end" ] || continue
    git -C "$wt" merge-base --is-ancestor "$commit" "refs/heads/$branch" 2>/dev/null || continue
    found=1
    break
  done 2>/dev/null < "$state/$id.git-hooks/fm-worker-commits"
  [ "$found" = 1 ] || return 0
  _fm_sr_ledger "$state" waiting "$id" fm:run clear --at "$end"
  # Marked cleared only once the ledger has closed the wait, so a failed write
  # is retried by the next pass.
  ! grep -q "^fm:run$(printf '\t')" "$state/.$id.fleet-ledger-waits" 2>/dev/null || return 0
  fm_session_runner_set "$state" "$id" "stop_cleared=$at" "recovered_at=$end"
}

# fm_session_runner_close <state> <data> <meta> <id> <ended> <how>: record the
# open session and update the run totals; prints the session's history lines.
fm_session_runner_close() {
  local state=$1 data=$2 meta=$3 id=$4 ended=$5 how=$6
  local n started base wt branch tip hist usage fresh=0 total streak passed gaps phase empties empty=null goon=false path
  path=$(fm_session_runner_notes_path "$data" "$id") || return 1
  n=$(fm_session_runner_get "$state" "$id" session)
  started=$(fm_session_runner_get "$state" "$id" started)
  base=$(fm_session_runner_get "$state" "$id" base)
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  local had
  had=$(jq -c --argjson n "${n:-0}" 'select(.session == $n) | {ended_by, tip}' "$data/$id/sessions.jsonl" 2>/dev/null | sort -u)
  if [ -n "$had" ] && [ "${FM_SR_CLOSE_ONCE:-}" = 1 ] && [ "$had" != "$(jq -cn --arg h "$how" --arg t "$tip" '{ended_by: $h, tip: $t}')" ]; then
    FM_SR_CLOSE_WHY="session $n of $id already has a different close recorded ($(printf '%s' "$had" | paste -sd ' ' -)), not ended_by $how at ${tip:-no tip}"
    return 1
  fi
  hist=
  [ -z "$tip" ] || hist=$(fm_session_runner_history "$wt" "${base:--}" "$tip" "$path") || hist=
  usage=$("${FM_SESSION_RUNNER_CONTEXT_SIZE:-$FM_SR_BIN/fm-context-size.sh}" --usage "$meta" "$started" "$ended" "$data/$id/pi-conversations" 2>/dev/null \
    | jq -c 'select(.status == "read") | {input, output, cache_read, cache_write}' 2>/dev/null)
  [ -n "$usage" ] || usage=null
  [ "$usage" = null ] || fresh=$(printf '%s' "$usage" | jq '.input + .output + .cache_write')
  passed=$(printf '%s\n' "$hist" | sed -n 's/^passed=//p')
  gaps=$(fm_session_runner_get "$state" "$id" gaps)
  phase=$(fm_session_runner_get "$state" "$id" phase)
  # A building or review session that passed no new item and did not close as
  # all-passing (every item passes, no PR) is empty; the run keeps the numbers of its empty
  # sessions since its release or last go-on. Planning has its own streak,
  # and a climb's review round keeps the old rule.
  if [ "$phase" != plan ] && [ "$(fm_session_runner_get "$state" "$id" climb)" != 1 ]; then
    empties=$(fm_session_runner_get "$state" "$id" empty_sessions)
    # A set of session ids: the same close again adds nothing.
    if [ -z "$passed" ] && [ "$how" != all-passing ] && ! printf '%s\n' "$empties" | tr ',' '\n' | grep -qxF -- "$n"; then
      empties=${empties:+$empties,}$n
      fm_session_runner_set "$state" "$id" "empty_sessions=$empties"
    fi
    empty=0
    [ -z "$empties" ] || empty=$(printf '%s\n' "$empties" | tr ',' '\n' | grep -c .)
  fi
  [ "$(fm_session_runner_get "$state" "$id" resumed_session)" != "$n" ] || goon=true
  mkdir -p "$data/$id"
  # One close per session id: a row already recorded for this session (a cut
  # between the row and the record's open=0) is not added again; with
  # FM_SR_CLOSE_ONCE=1 (the review handover) a recorded close that ended
  # another way, or at another tip, is a different close and is refused,
  # naming both, in FM_SR_CLOSE_WHY.
  if [ -n "$had" ]; then :; else
  jq -nc --argjson session "$n" --argjson started "$started" --argjson ended "$ended" \
    --argjson tokens "$usage" --arg tip "$tip" --arg how "$how" \
    --arg phase "$(fm_session_runner_get "$state" "$id" phase)" \
    --arg item "$(fm_session_runner_get "$state" "$id" item)" \
    --arg model "$(fm_meta_get "$meta" model)" \
    --arg why "$(fm_session_runner_get "$state" "$id" model_why)" \
    --argjson passed "$(_fm_sr_json_keys "$passed")" \
    --argjson reopened "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^reopened=//p')")" \
    --argjson passing "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^passing=//p')")" \
    --argjson failing "$(_fm_sr_json_keys "$(printf '%s\n' "$hist" | sed -n 's/^failing=//p')")" \
    --argjson gaps "$(_fm_sr_json_keys "$gaps")" --argjson empty "$empty" --argjson goon "$goon" \
    '{session: $session, phase: (if $phase == "" then "build" else $phase end),
      item: (if $item == "" then null else $item end), model: (if $model == "" then null else $model end),
      model_why: (if $why == "" then null else $why end),
      started: $started, ended: $ended, tokens: $tokens, passed: $passed,
      reopened: $reopened, passing: $passing, failing: $failing, gap_fixes: $gaps, tip: $tip, ended_by: $how, empty: $empty}
      + (if $goon then {go_on: true} else {} end)' \
    >> "$data/$id/sessions.jsonl"
  fi
  total=$(( $(fm_session_runner_get "$state" "$id" tokens) + fresh ))
  streak=$(fm_session_runner_get "$state" "$id" idle_streak)
  if [ -n "$passed" ]; then streak=0; else streak=$((streak + 1)); fi
  fm_session_runner_set "$state" "$id" open=0 "tokens=$total" "idle_streak=$streak" "tip=$tip" gaps=
  _fm_sr_ledger_progress "$state" "$id" "$wt" "$tip" "$path"
  printf '%s\n' "$hist"
}

# fm_session_runner_report <data> <state> <id>: the run's summary in Markdown.
# A climb's report (docs/configuration.md "Climbs") also lists its scorer
# workers, and a judged climb's judge runs, as sessions and carries its
# Report fields (fm_climb_fields) and board.
fm_session_runner_report() {
  local data=$1 state=$2 id=$3 log=$1/$3/sessions.jsonl checks rounds climb=0 workers='[]' fields='' board='' dir
  if [ "$(fm_session_runner_get "$state" "$id" climb)" = 1 ]; then
    climb=1
    dir=$(fm_session_runner_get "$state" "$id" climb_dir)
    workers=$(jq -c 'select(.kind == "scorer" or .kind == "judge") | {session: null, phase: "climb",
      item: (if .kind == "scorer" then "scorer-\(.run)" else "judge-\(.label)-\(.judge)-\(.order)" end), model, started, ended,
      tokens, passed: [], reopened: [], passing: [], failing: [], gap_fixes: [],
      ended_by: (if .exit == 0 then "ended" else "exit status \(.exit)" end)}' "$dir/results" 2>/dev/null | jq -sc .) || workers='[]'
    [ -n "$workers" ] || workers='[]'
    ! declare -F fm_climb_fields >/dev/null || fields=$(fm_climb_fields "$state" "$id")
    board=$(fm_session_runner_get "$state" "$id" board_url)
    [ -n "$board" ] || [ ! -f "$data/$id/climb-board.html" ] || board=$data/$id/climb-board.html
    [ -z "$board" ] || board="- Climb board: $board"
    [ -z "$(fm_session_runner_get "$state" "$id" board_error)" ] \
      || board="${board:-- Climb board: not written}; its last publish failed: $(fm_session_runner_get "$state" "$id" board_error)"
  fi
  [ -s "$log" ] || [ "$workers" != '[]' ] || { printf 'No session of %s has been recorded.\n' "$id"; return 0; }
  checks=$(cat "$data/$id"/quick-checks/*.json 2>/dev/null | jq -sc 'sort_by(.started)' 2>/dev/null) || checks='[]'
  [ -n "$checks" ] || checks='[]'
  rounds=$(for f in "$data/$id"/review-[0-9]*.md; do
    [ -f "$f" ] || continue
    printf '%s\t%s\t%s\t%s\n' "$(basename "$f" .md | sed 's/^review-//')" \
      "$(grep -c '^- \[ \] R' "$f" 2>/dev/null || true)" "$(grep -c '^- Filed: ' "$f" 2>/dev/null || true)" \
      "$(grep -c '^- \[ \] R[0-9.]*\. partial: ' "$f" 2>/dev/null || true)"
  done | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {round: .[0], fix: (.[1] | tonumber), filed: (.[2] | tonumber), partial: (.[3] | tonumber)})')
  [ -n "$rounds" ] || rounds='[]'
  jq -rs --arg id "$id" --arg outcome "$(fm_session_runner_get "$state" "$id" outcome)" \
    --arg reason "$(fm_session_runner_get "$state" "$id" reason)" \
    --arg empties "$(fm_session_runner_get "$state" "$id" empty_sessions)" \
    --arg stepnote "$(fm_session_runner_get "$state" "$id" step_note)" \
    --argjson checks "$checks" --argjson rounds "$rounds" --argjson climb "$climb" --argjson workers "$workers" \
    --arg fields "$fields" --arg board "$board" '
    (. + $workers | sort_by(.started)) |
    def tok(f): [.[] | .tokens | select(. != null) | f] | add // 0;
    def keys(f): [.[] | f[]] | unique;
    def list(a): if (a | length) == 0 then "none" else (a | join(", ")) end;
    def hm(s): "\(s / 3600 | floor)h \(s % 3600 / 60 | floor)m";
    def slot: if .phase == "plan" then "plan" elif (.item // "") != "" then .item elif (.passed | length) > 0 then .passed[0] else "-" end;
    (map(select(.tokens == null)) | length) as $unread
    | (last.passing | length) as $pass | ((last.passing + last.failing) | length) as $all
    | "# \(if $climb == 1 then "Climb" else "Session-by-session build" end) \($id)\n",
      "- Outcome: \(if $outcome == "" then "running" else $outcome end)\(if $reason != "" then " (\($reason))" else "" end)",
      "- Sessions: \(length)\(if $climb == 1 then ", counting the task window and every scorer\(if any(.[]; (.item // "") | startswith("judge-")) then ", round, and judge" else " and round" end) worker" else "" end)",
      "- Hours: \(hm(last.ended - first.started)) from the first session start to the last session end",
      (if $climb == 1 then empty else
        "- Empty sessions since release or the last go-on: \(if $empties == "" then 0 else ($empties | split(",") | length) end)\(if $empties != "" then " (session\(if ($empties | split(",") | length) > 1 then "s" else "" end) \($empties | split(",") | join(", ")))" else "" end)",
        ($stepnote | select(. != "") | "- Step-up: \(.)") end),
      (if $climb == 1 then ($fields | select(. != "")), ($board | select(. != "")) else empty end),
      "- Tokens\(if $climb == 1 then " in all, counting the task window" else "" end): input \(tok(.input)), output \(tok(.output)), cache read \(tok(.cache_read)), cache write \(tok(.cache_write))\(if $unread > 0 then "; \($unread) session(s) unreadable, not counted" else "" end)",
      "- Models: \(list([.[] | .model // empty] | unique))",
      (if $climb == 1 then empty else
        "- Items passing at the end: \($pass) of \($all)",
        "- Items passed: \(keys(.passed) | length) (\(list(keys(.passed))))",
        "- Items reopened: \(keys(.reopened) | length) (\(list(keys(.reopened))))" end),
      (if ($checks | length) > 0 then
        "- Quick checks: \($checks | length), \([$checks[] | select(.status == "gaps")] | length) with gaps (\(list([$checks[] | select(.status == "gaps") | .item] | unique))), \([$checks[] | select(.status != "gaps" and .status != "clear")] | length) not run or unreadable"
       else empty end),
      (if ($rounds | length) > 0 then
        "- Review rounds: \($rounds | length) (\([$rounds[] | "round \(.round): \(.fix) to fix\(if .partial > 0 then " (\(.partial) partly done fixes from round one)" else "" end), \(.filed) filed as bugs"] | join("; ")))"
       else empty end),
      (if ([.[] | select(.model_why != null)] | length) > 0 then
        "- Model reasons: \([.[] | select(.model_why != null) | "session \(.session) on \(.model // "-"): \(.model_why)"] | join("; "))"
       else empty end),
      (if $climb == 1 then empty else
        "",
        "## Per item",
        "",
        "| Item | Sessions | Models | Minutes | Input | Output | Cache read | Cache write |",
        "|---|---|---|---|---|---|---|---|",
        (group_by(slot) | sort_by(.[0].session) | .[]
          | "| \(.[0] | slot) | \(length) | \(list([.[] | .model // empty] | unique)) | \([.[] | (.ended - .started)] | add / 60 | floor) | \(tok(.input)) | \(tok(.output)) | \(tok(.cache_read)) | \(tok(.cache_write)) |") end),
      "",
      "## Per session",
      "",
      "| Session | Phase | Item | Model | Minutes | Input | Output | Cache read | Cache write | Passed | Reopened | Gaps fixed first | Ended by |",
      "|---|---|---|---|---|---|---|---|---|---|---|---|---|",
      (.[] | "| \(.session // "-") | \(.phase // "build") | \(.item // "-") | \(.model // "-") | \((.ended - .started) / 60 | floor) | \(.tokens.input // "-") | \(.tokens.output // "-") | \(.tokens.cache_read // "-") | \(.tokens.cache_write // "-") | \(list(.passed)) | \(list(.reopened)) | \(list(.gap_fixes // [])) | \(.ended_by) |")
  ' < <(cat "$log" 2>/dev/null || true)
}

_fm_sr_write_report() {  # <data> <state> <id>
  fm_session_runner_report "$1" "$2" "$3" > "$1/$3/session-runner-report.md" 2>/dev/null || true
}

# _fm_sr_step_dropped <state> <data> <id> <why>: a step-up a stop kept is
# dropped; the run's report says why.
_fm_sr_step_dropped() {
  fm_session_runner_set "$1" "$3" "step_note=$4" due_step=
  _fm_sr_write_report "$2" "$1" "$3"
}

# _fm_sr_stop <state> <data> <id> <reason> [at]: end the run and tell firstmate
# once. The stop and its fm:run wait carry one time, <at> or now, because a
# reader finds a stop's reason by it.
_fm_sr_stop() {
  local state=$1 data=$2 id=$3 reason=$4 at=${5:-} n
  case "$at" in '' | *[!0-9]*) at=$(date +%s) ;; esac
  n=$(fm_session_runner_get "$state" "$id" session)
  fm_session_runner_set "$state" "$id" outcome=stopped "reason=$reason" open=0 "stop_session=$n" stop_kind= go_on= stop_cause= "stop_at=$at"
  _fm_sr_write_report "$data" "$state" "$id"
  _fm_sr_ledger "$state" stopped "$id" "$reason" "$at"
  _fm_sr_ledger "$state" waiting "$id" fm:run firstmate --at "$at"
  fm_wake_append check "session-runner:$id:$n" \
    "check: session-runner $id stopped after session $n: $reason; no further session starts; summary: bin/fm-session-runner.sh report $id" \
    2>/dev/null || true
}

# _fm_sr_board_as <config>: this home's roster id on the Bridge
# (config/session-runner climb-board-as=, the id climbs publish as).
_fm_sr_board_as() {
  local line v=
  [ -f "$1/session-runner" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in climb-board-as=*) v=${line#*=} ;; esac
  done < "$1/session-runner"
  printf '%s\n' "$v"
}

# _fm_sr_spec_link <meta> <data> <id>: the spec's issue URL, from the task
# record's spec= line, else the brief's Spec: line; empty when neither names one.
_fm_sr_spec_link() {
  local ref brief
  ref=$(fm_meta_get "$1" spec)
  case "$ref" in
    https://*) printf '%s\n' "$ref"; return 0 ;;
    */*\#*)
      printf 'https://github.com/%s/issues/%s\n' "${ref%%#*}" "${ref##*#}"
      return 0
      ;;
  esac
  brief=$(fm_session_runner_brief "$2" "$3") || return 0
  _fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | grep -o 'https://[^ )>]*' | head -n 1
}

FM_SR_QUESTION_MAX=2000

# _fm_sr_stop_question <state> <data> <meta> <id> <session> <reason> [due-item]:
# the question to the spec's architect for a stop only its plan can fix
# ("STOPS"), at most FM_SR_QUESTION_MAX characters. What the last sessions
# tried is cut first, then the list of sessions, never the reason or the
# answers.
_fm_sr_stop_question() {
  local state=$1 data=$2 meta=$3 id=$4 n=$5 reason=$6 due=${7:-} LC_ALL=C
  local link wt branch tip progress items total pass item phase name tried sessions head answers room path
  path=$(fm_session_runner_notes_path "$data" "$id") || return 1
  link=$(_fm_sr_spec_link "$meta" "$data" "$id")
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  progress=
  [ -z "$tip" ] || progress=$(_fm_sr_progress_at "$wt" "$tip" "$path") || progress=
  items=$(printf '%s\n' "$progress" | _fm_sr_item_lines | awk -F '\t' 'NF >= 2 { print $1 "\t" $2 }')
  total=$(printf '%s\n' "$items" | grep -c .)
  pass=$(_fm_sr_keys "$items" 1 | grep -c .)
  phase=$(fm_session_runner_get "$state" "$id" phase)
  item=$(fm_session_runner_get "$state" "$id" item)
  head="The build $id${link:+ of $link} stopped after session $n: $reason. Items passing: $pass of $total."
  if [ "$phase" = plan ]; then
    head="$head It was still planning, so no item had started."
  elif [ -n "$item" ]; then
    name=$(_fm_sr_name "$(printf '%s\n' "$progress" | _fm_sr_item_lines)" "$item")
    [ "${#name}" -le 160 ] || name="${name:0:160}..."
    head="$head It was on item $item${name:+ ($name)}."
  fi
  [ -z "$due" ] || head="$head Item $due was due its step-up to the next model up when the token limit was reached; going on gives it that step-up if it still fails."
  # What was tried: the lines under PROGRESS.md headings that name trying or
  # failing, those naming the item when any do, the last six.
  tried=$(printf '%s\n' "$progress" | awk '
    /^#+ / { keep = (tolower($0) ~ /tried|failed/); next }
    keep && NF { sub(/^[-*] +/, ""); print }')
  if [ -n "$item" ] && printf '%s\n' "$tried" | grep -qiE "(item|^) *${item//./\\.}([^0-9]|\$)"; then
    tried=$(printf '%s\n' "$tried" | grep -iE "(item|^) *${item//./\\.}([^0-9]|\$)")
  fi
  tried=$(printf '%s\n' "$tried" | grep . | tail -n 6 | paste -sd ' ' -)
  [ -n "$tried" ] || tried='nothing is written there.'
  sessions=$(jq -r '"\(.session) \(.phase // "build")\(if .item then " item \(.item)" else "" end) on \(.model // "an unrecorded model")"' \
    "$data/$id/sessions.jsonl" 2>/dev/null | paste -sd ';' - | sed 's/;/; /g')
  answers="Answer with one of: go on (firstmate then runs: bin/fm-session-runner.sh go-on $id --stop $n); the spec must change: what; leave it stopped (the branch is kept and nothing is merged)."
  # The report's path and the answers are the kept end; the head is cut only
  # past its reason, which a stop keeps short, and never into the end.
  answers="Full report: $data/$id/session-runner-report.md. $answers"
  sessions="Sessions so far: ${sessions:-none recorded}."
  tried="What its last sessions tried, from $path: $tried"
  room=$((FM_SR_QUESTION_MAX - ${#answers} - 1))
  [ "${#head}" -le "$room" ] || head="${head:0:$((room - 3))}..."
  room=$((room - ${#head} - 1))
  if [ $((${#tried} + 1 + ${#sessions})) -le "$room" ]; then
    head="$head $tried $sessions"
  elif [ $((${#sessions} + 5)) -lt "$room" ]; then
    head="$head ${tried:0:$((room - ${#sessions} - 5))}... $sessions"
  elif [ "$room" -gt 4 ]; then
    head="$head ${tried:0:$((room - 4))}..."
  fi
  printf '%s %s\n' "$head" "$answers"
}

# _fm_sr_stop_architect <config> <state> <data> <meta> <id> <now> <reason>
# [due-item]: end the run at a stop only the spec's plan can fix ("STOPS"):
# the fm:run wait is on architect, and the architect is asked once per stop by
# a detached step (fm_session_runner_ask), so a slow Bridge never holds up the
# pass. Until a pass settles the ask (_fm_sr_ask_settle), the stop's ask
# record keeps it in hand: a question that cannot be sent, or whose sending
# step died, moves the wait to firstmate, with the stop's time, and wakes
# firstmate with its text. A climb's stop stays firstmate's.
_fm_sr_stop_architect() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6 reason=$7 due=${8:-} cause=${9:-} n text cmd as repo qid why=''
  # A climb's review round stops as climbs always have.
  if [ "$(fm_session_runner_get "$state" "$id" climb)" = 1 ]; then
    _fm_sr_stop "$state" "$data" "$id" "$reason" "$now"
    return 0
  fi
  n=$(fm_session_runner_get "$state" "$id" session)
  # Stopping again before the session go-on granted has started is not a new
  # stop the architect can answer with the same session number: firstmate
  # looks at why the architect's answer could not be carried out.
  if [ -n "$(fm_session_runner_get "$state" "$id" go_on)" ]; then
    _fm_sr_stop "$state" "$data" "$id" "the architect's go-on after session $n could not start a session: $reason" "$now"
    return 0
  fi
  text=$(_fm_sr_stop_question "$state" "$data" "$meta" "$id" "$n" "$reason" "$due")
  repo=$(_fm_fc_architect "$meta" "$data" "$id")
  cmd=$(fm_board_command "$config")
  as=$(_fm_sr_board_as "$config")
  qid="fm-stop-$id-s$n"
  if [ -z "$cmd" ]; then
    why='this home names no board command'
  elif [ -z "$as" ]; then
    why='this home names no roster id (climb-board-as)'
  fi
  mkdir -p "$data/$id"
  printf '%s\n' "$text" > "$data/$id/stop-question.txt"
  # One record per stop: the stop's session and time, the question's id and
  # addressee, and how far its sending got. It is written "staged" before the
  # stop is, so a pass that ends anywhere between here and "pending" leaves a
  # record the next pass settles (_fm_sr_ask_settle).
  rm -f "$(_fm_sr_ask_rec "$state" "$id")"
  _fm_sr_kv_write "$(_fm_sr_ask_rec "$state" "$id")" "stop=$n" "at=$now" "qid=$qid" "repo=$repo" \
    "cmd=$cmd" "as=$as" state=staged "why=$why" pid=
  fm_session_runner_set "$state" "$id" outcome=stopped "reason=$reason" open=0 "stop_session=$n" stop_kind=architect "due_step=$due" "stop_cause=$cause"
  _fm_sr_write_report "$data" "$state" "$id"
  _fm_sr_ledger "$state" stopped "$id" "$reason" "$now"
  _fm_sr_ledger "$state" waiting "$id" fm:run architect --at "$now"
  if [ -n "$why" ]; then
    fm_session_runner_ask_set "$state" "$id" state=failed
  else
    fm_session_runner_ask_set "$state" "$id" state=pending
    _fm_sr_ask_launch "$config" "$state" "$data" "$id" "$n"
  fi
  _fm_sr_ask_settle "$config" "$state" "$data" "$id" "$now"
}

_fm_sr_ask_rec() { printf '%s/%s.session-runner-ask' "$1" "$2"; }
fm_session_runner_ask_get() { sed -n "s/^$3=//p" "$(_fm_sr_ask_rec "$1" "$2")" 2>/dev/null | head -n 1; }  # <state> <id> <key>
fm_session_runner_ask_set() { local f; f=$(_fm_sr_ask_rec "$1" "$2"); shift 2; _fm_sr_kv_write "$f" "$@"; }  # <state> <id> <key=value>...

# _fm_sr_ask_launch <config> <state> <data> <id> <stop>: start the detached
# step that sends a stop's question (fm-session-runner.sh ask).
_fm_sr_ask_launch() {
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$2 FM_CONFIG_OVERRIDE=$1 FM_DATA_OVERRIDE=$3 \
    nohup "${FM_SESSION_RUNNER_ENTRY:-$FM_SR_BIN/fm-session-runner.sh}" ask "$4" "$5" </dev/null >/dev/null 2>&1 &
}

# fm_session_runner_ask <config> <state> <data> <id> <stop>: claim only this
# stop's pending question under the same lock as the pass and go-on. Drop the
# lock for the 60-second Bridge call, then record the result only if this
# step still owns the ask. A pass tells firstmate (_fm_sr_ask_settle).
fm_session_runner_ask() {
  local state=$2 data=$3 id=$4 n=$5 qid repo cmd as text pid lock rc=0
  lock="$state/.session-runner.lock"
  fm_current_pid pid || return 1
  fm_lock_acquire_wait_bounded "$lock" 120 || return 1
  if [ "$(fm_session_runner_ask_get "$state" "$id" stop)" != "$n" ] \
    || [ "$(fm_session_runner_ask_get "$state" "$id" state)" != pending ]; then
    fm_lock_release "$lock"
    return 1
  fi
  qid=$(fm_session_runner_ask_get "$state" "$id" qid)
  repo=$(fm_session_runner_ask_get "$state" "$id" repo)
  cmd=$(fm_session_runner_ask_get "$state" "$id" cmd)
  as=$(fm_session_runner_ask_get "$state" "$id" as)
  text=$(cat "$data/$id/stop-question.txt" 2>/dev/null) \
    && fm_session_runner_ask_set "$state" "$id" state=sending "pid=$pid" || rc=1
  fm_lock_release "$lock" || return 1
  [ "$rc" = 0 ] || return 1
  if fm_run_timed 60 "$cmd" ask --from "$as" --to "architect-$repo" --id "$qid" "$text" >/dev/null 2>&1; then
    set -- state=sent
  else
    set -- state=failed "why=the Bridge refused it ($cmd ask)"
  fi
  fm_lock_acquire_wait_bounded "$lock" 120 || return 1
  if [ "$(fm_session_runner_ask_get "$state" "$id" stop)" = "$n" ] \
    && [ "$(fm_session_runner_ask_get "$state" "$id" state)" = sending ] \
    && [ "$(fm_session_runner_ask_get "$state" "$id" pid)" = "$pid" ]; then
    fm_session_runner_ask_set "$state" "$id" "$@" pid= || rc=1
  fi
  fm_lock_release "$lock" || return 1
  return "$rc"
}

FM_SR_ASK_GRACE=${FM_SR_ASK_GRACE:-120}

# _fm_sr_ask_settle <config> <state> <data> <id> <now>: act on how far a
# stopped run's question got, once. Sent: one wake saying whom the run waits
# on and what to do with each answer. Failed, never started within
# FM_SR_ASK_GRACE seconds, its sending step gone, or still "staged" because
# the pass that stopped the run ended before handing the question on: the
# wait moves to firstmate with the stop's time (with the stop's own record
# first when the ledger lacks it), and one wake carries the question. The ask
# is marked "told" only after the wait has moved and the wake is queued, so a
# pass that ends between them repeats that step rather than losing it.
# Nothing is sent again.
_fm_sr_ask_settle() {
  local config=$1 state=$2 data=$3 id=$4 now=$5 st n at qid repo why text pid reason
  st=$(fm_session_runner_ask_get "$state" "$id" state)
  case "$st" in sent | failed | pending | sending | staged) ;; *) return 0 ;; esac
  n=$(fm_session_runner_ask_get "$state" "$id" stop)
  [ "$(fm_session_runner_get "$state" "$id" outcome)" = stopped ] \
    && [ "$(fm_session_runner_get "$state" "$id" stop_kind)" = architect ] \
    && [ "$(fm_session_runner_get "$state" "$id" stop_session)" = "$n" ] || return 0
  at=$(fm_session_runner_ask_get "$state" "$id" at)
  qid=$(fm_session_runner_ask_get "$state" "$id" qid)
  repo=$(fm_session_runner_ask_get "$state" "$id" repo)
  why=$(fm_session_runner_ask_get "$state" "$id" why)
  pid=$(fm_session_runner_ask_get "$state" "$id" pid)
  reason=$(fm_session_runner_get "$state" "$id" reason)
  case "$st" in
    pending)
      [ $((now - at)) -ge "$FM_SR_ASK_GRACE" ] || return 0
      why='the step that sends it never started'
      # Close the claim before handing off, even if this pass ends before told.
      fm_session_runner_ask_set "$state" "$id" state=failed "why=$why" || return 0
      ;;
    sending)
      case "$pid" in '' | *[!0-9]*) ;; *) ! kill -0 "$pid" 2>/dev/null || return 0 ;; esac
      why='the step sending it stopped before it finished, so it may or may not have reached the Bridge'
      ;;
    staged)
      # Settles run under the runner's lock, so a staged record here is one
      # the stopping pass left behind: it may have ended before the report or
      # the stop's ledger record.
      [ -f "$data/$id/session-runner-report.md" ] || _fm_sr_write_report "$data" "$state" "$id"
      FM_SR_CONFIG=$config _fm_sr_ledger_has_stop "$state" "$id" "$at" \
        || FM_SR_CONFIG=$config _fm_sr_ledger "$state" stopped "$id" "$reason" "$at"
      why='the pass that stopped the run ended before handing the question on'
      ;;
  esac
  if [ "$st" = sent ]; then
    fm_wake_append check "session-runner:$id:$n" \
      "check: session-runner $id stopped after session $n: $reason; no further session starts; only its plan can fix this, so architect-$repo was asked (question $qid) and its answer comes to this home's mailbox: for go on, run bin/fm-session-runner.sh go-on $id --stop $n; for the spec must change, pass the change to architect-$repo with tell --ask, and once the spec is changed on its issue run spec-accept if its shape or numbering changed, then go-on; for leave it stopped, do nothing, the branch is kept and nothing merges; summary: bin/fm-session-runner.sh report $id" \
      2>/dev/null || return 0
    fm_session_runner_ask_set "$state" "$id" state=told pid= || true
    return 0
  fi
  text=$(cat "$data/$id/stop-question.txt" 2>/dev/null) || text=
  fm_session_runner_set "$state" "$id" stop_on=firstmate
  FM_SR_CONFIG=$config _fm_sr_ledger "$state" waiting "$id" fm:run firstmate --at "$at"
  fm_wake_append check "session-runner:$id:$n" \
    "check: session-runner $id stopped after session $n: $reason; no further session starts; only its plan can fix this, but the question to architect-$repo could not be sent ($why), so send it yourself with board ask --to architect-$repo --id $qid, and act on its answer as bin/fm-session-runner.sh go-on's help says: $text; summary: bin/fm-session-runner.sh report $id" \
    2>/dev/null || return 0
  fm_session_runner_ask_set "$state" "$id" state=told pid= || true
}

# _fm_sr_ledger_has_stop <state> <id> <at>: whether this home's ledger already
# holds the task's build.stopped record at <at>; true when the ledger is off,
# so nothing is written then.
_fm_sr_ledger_has_stop() {
  local config=${FM_SR_CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  [ -e "$config/fleet-ledger" ] || return 0
  [ -f "$1/fleet-ledger.jsonl" ] || return 1
  jq -e --arg task "$2" --argjson at "$3" \
    'select(.event == "build.stopped" and .task == $task and .at == $at)' "$1/fleet-ledger.jsonl" >/dev/null 2>&1
}

# fm_session_runner_go_on <config> <state> <data> <id> <stop-session> [ignored] <now>:
# the architect's "go on" for a run stopped where only its plan can fix it
# ("STOPS"). It starts nothing: it empties the run's count of empty sessions,
# renews the step-up, sets the token ceiling to the tokens used so far plus
# max-tokens, keeps the run's phase and item as they were, and closes the
# fm:run wait; the next pass starts the session. A session count given
# (the sixth argument) is accepted and ignored: no session or hours limit
# remains. The run record keeps outcome=stopped, with the grant in go_on, until
# that session starts, so a runner without go-on reads a stopped run and does
# nothing. It refuses, changing nothing, when the run is not stopped, its stop
# is not one its architect is asked about, <stop-session> is not its latest
# stop, it is already going on, or the stop was a spec naming no model the
# next item needs and the spec as it reads now still names none.
fm_session_runner_go_on() {
  local config=$1 state=$2 data=$3 id=$4 stop=$5 now=$7 n tokens outcome kind last why
  [ -f "$(_fm_sr_rec "$state" "$id")" ] || { printf '%s has no session-by-session run in this home; nothing changed\n' "$id"; return 1; }
  [ "$(fm_session_runner_get "$state" "$id" climb)" != 1 ] || { printf '%s is a climb, which go-on does not take; nothing changed\n' "$id"; return 1; }
  outcome=$(fm_session_runner_get "$state" "$id" outcome)
  [ "$outcome" = stopped ] || { printf '%s is not stopped (it is %s); nothing changed\n' "$id" "${outcome:-not started}"; return 1; }
  kind=$(fm_session_runner_get "$state" "$id" stop_kind)
  [ "$kind" = architect ] || { printf "%s stopped where firstmate must act, not where only its plan can fix it; nothing changed\n" "$id"; return 1; }
  last=$(fm_session_runner_get "$state" "$id" stop_session)
  [ "$last" = "$stop" ] || { printf '%s last stopped after session %s, not session %s; nothing changed\n' "$id" "$last" "$stop"; return 1; }
  [ -z "$(fm_session_runner_get "$state" "$id" go_on)" ] \
    || { printf '%s is already going on after its stop after session %s; nothing changed\n' "$id" "$stop"; return 1; }
  if [ "$(fm_session_runner_get "$state" "$id" stop_cause)" = floor-unmet ]; then
    why=$(_fm_sr_go_on_model "$config" "$state" "$data" "$id") \
      || { printf '%s cannot go on yet: %s; change the spec first; nothing changed\n' "$id" "$why"; return 1; }
  fi
  fm_session_runner_config "$config" || true
  n=$(fm_session_runner_get "$state" "$id" session)
  tokens=$(fm_session_runner_get "$state" "$id" tokens)
  case "$tokens" in '' | *[!0-9]*) tokens=0 ;; esac
  _fm_sr_blocked_note "$state" "$id" "$now" 0
  fm_session_runner_set "$state" "$id" "go_on=1" \
    "resumed_why=$(fm_session_runner_get "$state" "$id" reason)" \
    "max_tokens=$((tokens + FM_SR_MAX_TOKENS))" \
    idle_streak=0 empty_sessions= stepped= stop_on= step_note= || return 1
  rm -f "$(_fm_sr_ask_rec "$state" "$id")"
  _fm_sr_ledger "$state" waiting "$id" fm:run clear --at "$now"
  printf '%s goes on from session %s: its count of empty sessions starts again, it may use %s more tokens, and the step-up is renewed; the next pass starts session %s\n' \
    "$id" "$n" "$FM_SR_MAX_TOKENS" "$((n + 1))"
}

# _fm_sr_go_on_model <config> <state> <data> <id>: succeed when the spec as it
# reads now names a model for the run's next item; else print why not and
# fail. A spec build of a tracker issue reads the issue once, as the pass will
# (nothing is kept); any other reads the spec copy or brief it has.
_fm_sr_go_on_model() {
  local config=$1 state=$2 data=$3 id=$4 meta brief ref specfile spec tmp wt branch tip lines next due path
  path=$(fm_session_runner_notes_path "$data" "$id") || return 1
  meta=$state/$id.meta
  brief=$(fm_session_runner_brief "$data" "$id") || { printf 'its brief cannot be read\n'; return 1; }
  ref=$(fm_meta_get "$meta" spec)
  specfile=$(fm_spec_snapshot_current "$data" "$id") || specfile=$brief
  tmp=
  if fm_spec_snapshot_applies "$brief" "$ref"; then
    tmp=$(mktemp "${TMPDIR:-/tmp}/fm-sr-go-on.XXXXXX") || { printf 'no room to read the spec\n'; return 1; }
    if ! fm_spec_snapshot_read "$ref" "$tmp.json" || ! jq -r .body "$tmp.json" > "$tmp.md" 2>/dev/null; then
      rm -f "$tmp" "$tmp.json" "$tmp.md"
      printf '%s could not be read from its tracker, so whether it now names a model could not be checked\n' "$ref"
      return 1
    fi
    specfile=$tmp.md
  fi
  spec=$(fm_session_runner_spec "$specfile")
  [ -z "$tmp" ] || rm -f "$tmp" "$tmp.json" "$tmp.md"
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  lines=
  [ -z "$tip" ] || lines=$(_fm_sr_progress_at "$wt" "$tip" "$path" | _fm_sr_item_lines) || lines=
  due=$(fm_session_runner_get "$state" "$id" due_step)
  next=${due:-$(_fm_sr_first "$lines")}
  [ -n "$next" ] || return 0
  if ! why=$(_fm_sr_item_model "$spec" "$(_fm_sr_progress_at "$wt" "$tip" "$path" | fm_session_runner_plan)" "$meta" "$next" \
    "$(fm_session_runner_get "$state" "$id" start_model)"); then
    printf '%s\n' "$why"
    return 1
  fi
}

# fm_session_runner_held <state> <id> [but-spec]: succeed when a worker
# decision, blocker, pause, failure, or unread steer means the session is not
# ours. With but-spec, the runner's own open spec decisions
# (FM_SPEC_SNAPSHOT_KEYS) do not count, so a pass can read the spec again.
fm_session_runner_held() {
  local f=$1/$2.status verb open
  open=$(status_own_open_decisions "$f" 2>/dev/null)
  [ -z "${3:-}" ] || open=$(printf '%s\n' "$open" | _fm_sr_not_spec_keys)
  [ -z "$open" ] || return 0
  [ -z "$(status_declared_wait_line "$f" 2>/dev/null)" ] || return 0
  status_line_verb "$(last_status_line "$f" 2>/dev/null)" verb 2>/dev/null || verb=
  [ "$verb" != failed ] || return 0
  compgen -G "$1/$2.inbox/*.msg" >/dev/null && return 0
  return 1
}

# _fm_sr_pause_closable <state> <id> <session> <started> [but-spec]: print the
# worker's open pause line and succeed when that pause is all that holds the
# run and it asks only for the next session ("FINISHED SESSIONS"): a `paused`
# line stamped at or after <started>, with no `[on=]` tag or `[on=other-work]`
# and no `[wait=job]`, whose words hold "next session", "fresh session", or
# "session <session+1>" in any case. A decision or blocker (but-spec as in
# fm_session_runner_held), a failure, or an unread steer fails it.
_fm_sr_pause_closable() {
  local f=$1/$2.status n=$3 started=$4 open line on head at words
  open=$(status_own_open_decisions "$f" 2>/dev/null)
  [ -z "${5:-}" ] || open=$(printf '%s\n' "$open" | _fm_sr_not_spec_keys)
  [ -z "$open" ] || return 1
  ! compgen -G "$1/$2.inbox/*.msg" >/dev/null || return 1
  line=$(status_declared_wait_line "$f" 2>/dev/null)
  status_is_paused "$line" || return 1
  ! status_is_job_wait "$line" || return 1
  head=${line%%:*}
  case "$head" in
    *\[on=*)
      status_line_on "$line" on || return 1
      [ "$on" = other-work ] || return 1
      ;;
  esac
  at=$(status_line_at_epoch "$line") || return 1
  case "$started" in '' | *[!0-9]*) return 1 ;; esac
  [ "$at" -ge "$started" ] || return 1
  words=$(status_line_note "$line" | tr '[:upper:]' '[:lower:]')
  printf '%s\n' "$words" | grep -Eq "next session|fresh session|(^|[^a-z])session $((n + 1))([^0-9]|\$)" || return 1
  printf '%s\n' "$line"
}

# _fm_sr_plan_missing <items> <plan-lines>: the item keys with no plan entry
# holding a Test line, comma-joined; empty when the plan is complete.
_fm_sr_plan_missing() {
  local k
  printf '%s\n' "$1" | awk -F '\t' 'NF >= 2 { print $1 }' | while IFS= read -r k; do
    [ -n "$(_fm_sr_plan_field "$2" "$k" test)" ] || printf '%s\n' "$k"
  done | _fm_sr_csv
}

# _fm_sr_job_done <state> <id> <worktree> <tip> [notes-path]: succeed, printing
# how, when the committed notes at <tip> show the open session's own job done: in
# a build session the item its note named is ticked, and after a planning
# session the plan is complete. A review session's job is never read as done.
_fm_sr_job_done() {
  local state=$1 id=$2 wt=$3 tip=$4 progress items item
  [ -n "$tip" ] || return 1
  progress=$(_fm_sr_progress_at "$wt" "$tip" "${5:-PROGRESS.md}") || return 1
  items=$(printf '%s\n' "$progress" | _fm_sr_item_lines | awk -F '\t' 'NF >= 2 { print $1 "\t" $2 }')
  [ -n "$items" ] || return 1
  case "$(fm_session_runner_get "$state" "$id" phase)" in
    build)
      item=$(fm_session_runner_get "$state" "$id" item)
      [ -n "$item" ] && _fm_sr_keys "$items" 1 | grep -qxF -- "$item" || return 1
      printf 'item %s is ticked\n' "$item"
      ;;
    plan)
      [ -z "$(_fm_sr_plan_missing "$items" "$(printf '%s\n' "$progress" | fm_session_runner_plan)")" ] || return 1
      printf 'the plan is complete\n'
      ;;
    *) return 1 ;;
  esac
}

# _fm_sr_turn_end <state> <id> <since>: print the epoch the task's turn ended
# when its busy record reads idle with a turn ended at or after <since>.
_fm_sr_turn_end() {
  local busy ts
  busy=$(fm_busy_record_read "$1" "$2" 2>/dev/null) || return 1
  case "$busy" in idle\ *) ;; *) return 1 ;; esac
  ts=$(sed -n 's/.* ts=\([0-9][0-9]*\).*/\1/p' "$(fm_busy_record_path "$1" "$2")" 2>/dev/null | head -n 1)
  case "$ts" in '' | *[!0-9]*) return 1 ;; esac
  [ "$ts" -ge "${3:-0}" ] || return 1
  printf '%s\n' "$ts"
}

# _fm_sr_held_note <state> <id> <now> [kind]: count a held pass against the
# hour cap once the open session's turn has ended, from that turn's end; a
# held pass while the turn still runs settles any held time instead. <kind>
# is what holds it, as _fm_sr_blocked_note takes it (default status).
_fm_sr_held_note() {
  local ts
  if ts=$(_fm_sr_turn_end "$1" "$2" "$(fm_session_runner_get "$1" "$2" started)"); then
    _fm_sr_blocked_note "$1" "$2" "$3" 1 "$ts" "${4:-status}"
  else
    _fm_sr_blocked_note "$1" "$2" "$3" 0
  fi
}

# _fm_sr_pause_close <config> <state> <id> <session> <now> <pause-line> <how>
# [but-spec]: when <pause-line> is still the open pause and still closable,
# one status line of the runner's own closing the finished session's pause,
# under the pause's own key, appended without waking firstmate when firstmate
# already read the pause (fm_wake_status_append_self_announced), and recorded
# in the fleet ledger. Fails, writing nothing, when the line cannot be appended.
# Workers append without a lock, so a pause, decision, or blocker under the
# same key can land between the last read and the close, and the close would
# close it too. After the close the runner reads what landed between the
# pause and its own line, and appends the latest such line again after it,
# so that wait stays open; it then fails, so no session starts.
_fm_sr_pause_close() {
  local key rc=0 cur mark between line again='' k
  # A pause, decision, blocker, or steer that arrived since the pass first
  # read the pause holds.
  cur=$(_fm_sr_pause_closable "$2" "$3" "$4" "$(fm_session_runner_get "$2" "$3" started)" ${8:+"$8"}) || return 1
  [ "$cur" = "$6" ] || return 1
  key=$(_fm_decision_key "$6" '') || key=
  mark="the session runner closed this pause: session $4 finished its job ($7), so session $(($4 + 1)) starts"
  fm_wake_status_append_self_announced "$2" "$2/$3.status" \
    "resolved${key:+ [key=$key]} [at=$5]: $mark" >/dev/null 2>&1 || rc=$?
  [ "$rc" != 2 ] || return 1
  between=$(awk -v pause="$6" -v mark="$mark" '
    $0 == pause { n = 0; seen = 1; next }
    seen && $1 == "resolved" && index($0, mark) { found = 1; exit }
    seen { kept[++n] = $0 }
    END { if (found) for (i = 1; i <= n; i++) print kept[i] }' "$2/$3.status" 2>/dev/null) || between=
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$(status_line_verb "$line" 2>/dev/null)" in paused | needs-decision | blocked) ;; *) continue ;; esac
    k=$(_fm_decision_key "$line" '') || continue
    [ "$k" = "$key" ] && again=$line
  done <<EOF
$between
EOF
  [ -z "$again" ] || printf '%s\n' "$again" >> "$2/$3.status" || true
  FM_SR_CONFIG=$1 _fm_sr_ledger "$2" appended "$1" "$2/$3.status"
  [ -z "$again" ]
}

# _fm_sr_captain_held <id>: succeed when the task's work-list item is held for
# the captain (bin/fm-captain-hold.sh open). A hold that cannot be read counts as
# not held, so a broken work list never stops a build on its own.
_fm_sr_captain_held() {
  "${FM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/bin/fm-captain-hold.sh" open "$1" >/dev/null 2>&1
}

# "<key>\t..." lines on stdin, without the runner's own spec decisions.
_fm_sr_not_spec_keys() {
  awk -F '\t' -v keys="$FM_SPEC_SNAPSHOT_KEYS" '
    BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) spec[k[i]] = 1 }
    NF && !($1 in spec)'
}

# _fm_sr_spec_open <state> <id>: the runner's spec decisions still open, one
# key per line.
_fm_sr_spec_open() {
  status_own_open_decisions "$1/$2.status" 2>/dev/null | awk -F '\t' -v keys="$FM_SPEC_SNAPSHOT_KEYS" '
    BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) spec[k[i]] = 1 }
    ($1 in spec) { print $1 }'
}

# _fm_sr_status_append <state> <id> <line>: one status line of the runner's
# own, which wakes firstmate as a worker's does.
_fm_sr_status_append() {
  printf '%s\n' "$3" >> "$1/$2.status" || return 1
  _fm_sr_ledger "$1" appended "${FM_SR_CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}" "$1/$2.status"
}

# fm_session_preflight_decision <state> <id> <key> <reason>: record a
# spawn/control refusal even when no endpoint was provisioned, once per key.
fm_session_preflight_decision() {
  local state=$1 id=$2 key=$3 reason=$4 on
  case "$key" in
    spec-read | builder-skills-inventory) on=external ;;
    spec-label | spec-shape | spec-items) on=architect ;;
    *) return 1 ;;
  esac
  mkdir -p "$state" || return 1
  if status_own_open_decisions "$state/$id.status" 2>/dev/null | cut -f1 | grep -Fx -- "$key" >/dev/null; then
    return 0
  fi
  _fm_sr_status_append "$state" "$id" "needs-decision [key=$key] [on=$on] [at=$(date +%s)]: $reason"
}

# fm_session_preflight_clear <state> <id> <keys>: close only these checks'
# decisions when the corresponding preflight can read an acceptable input.
fm_session_preflight_clear() {
  local state=$1 id=$2 keys=$3 key rest
  while IFS=$'\t' read -r key rest; do
    case " $keys " in
      *" $key "*) _fm_sr_status_append "$state" "$id" "resolved [key=$key] [at=$(date +%s)]: $key no longer prevents launch" || return 1 ;;
    esac
  done < <(status_own_open_decisions "$state/$id.status" 2>/dev/null)
}

# _fm_sr_done <state> <meta> <id> [mark]: a done line, or a recorded PR; with
# mark (a review round's start), only a done line appended after the status
# file's first <mark> lines.
_fm_sr_done() {
  local verb line f=$1/$3.status
  line=$(last_status_line "$f" 2>/dev/null) || line=
  status_line_verb "$line" verb 2>/dev/null || verb=
  if [ -n "${4:-}" ]; then
    [ "$verb" = "done" ] && [ "$(wc -l < "$f" 2>/dev/null | tr -d ' ')" -gt "$4" ]
    return
  fi
  [ -z "$(fm_meta_get "$2" pr)" ] || return 0
  [ "$verb" = "done" ]
}

# --- models ----------------------------------------------------------------

_fm_sr_claude_rank() {  # <model> -> 1 haiku, 2 sonnet, 3 opus, 4 fable, 0 unknown
  case "$1" in
    *claude*haiku* | *claude*Haiku*) printf 1 ;;
    *claude*sonnet* | *claude*Sonnet*) printf 2 ;;
    *claude*opus* | *claude*Opus*) printf 3 ;;
    *claude*fable* | *claude*Fable*) printf 4 ;;
    *) printf 0 ;;
  esac
}

_fm_sr_is_fable() { case "$1" in *[Ff]able*) return 0 ;; esac; return 1; }

# _fm_sr_named <spec>: the models the Models line names, one per line, without
# effort; a model the runner moves to is always one of these or a plan's pick
# inside the range.
_fm_sr_named() {
  local key
  for key in plan build low high; do
    _fm_sr_model "$(_fm_sr_kv "$1" "$key")"
  done | grep . | awk '!seen[$0]++'
}

# _fm_sr_in_range <spec> <model>: the model is one of the range's ends, or a
# Claude model ranked between them. A Fable model only when the line names one.
_fm_sr_in_range() {
  local spec=$1 m=$2 lo hi r
  lo=$(_fm_sr_kv "$spec" low)
  hi=$(_fm_sr_kv "$spec" high)
  [ -n "$lo" ] || return 1
  if _fm_sr_is_fable "$m" && ! _fm_sr_named "$spec" | grep -q '[Ff]able'; then
    return 1
  fi
  [ "$m" != "$lo" ] && [ "$m" != "$hi" ] || return 0
  case "$m:$lo:$hi" in claude*:claude*:claude*) ;; *) return 1 ;; esac
  r=$(_fm_sr_claude_rank "$m")
  [ "$r" -gt 0 ] && [ "$r" -ge "$(_fm_sr_claude_rank "$lo")" ] && [ "$r" -le "$(_fm_sr_claude_rank "$hi")" ]
}

# _fm_sr_next_up <spec> <model>: the one model a stuck item moves to, or fail:
# the lowest-ranked model the line names above it (within the range when there
# is one). Without a Claude rank to compare, the range's high end, or without a
# range the planning model.
_fm_sr_next_up() {
  local spec=$1 cur=$2 cr c r best='' best_r=99 range=0
  [ -z "$(_fm_sr_kv "$spec" low)" ] || range=1
  cr=$(_fm_sr_claude_rank "$cur")
  while IFS= read -r c; do
    [ -n "$c" ] && [ "$c" != "$cur" ] || continue
    if [ "$range" = 1 ]; then
      _fm_sr_in_range "$spec" "$c" || continue
    else
      [ "$c" = "$(_fm_sr_model "$(_fm_sr_kv "$spec" plan)")" ] || continue
    fi
    r=$(_fm_sr_claude_rank "$c")
    if [ "$cr" -gt 0 ] && [ "$r" -gt "$cr" ] && [ "$r" -lt "$best_r" ]; then
      best=$c best_r=$r
    fi
  done < <(_fm_sr_named "$spec")
  if [ -z "$best" ] && [ "$cr" = 0 ]; then
    if [ "$range" = 1 ]; then
      [ "$cur" = "$(_fm_sr_kv "$spec" low)" ] && best=$(_fm_sr_kv "$spec" high)
    else
      best=$(_fm_sr_model "$(_fm_sr_kv "$spec" plan)")
    fi
    [ "$best" != "$cur" ] || best=
  fi
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# _fm_sr_up_for <spec-kv> <start-model> <meta>: the model a stuck build item
# steps up to from the model its session ran on, as "<model>\t<effort>" (the
# effort empty to keep the session's): an item on the start model goes to the
# spec's builder with the builder's effort, any other one model up
# (_fm_sr_next_up). Fails when there is none above.
_fm_sr_up_for() {
  local spec=$1 start=$2 cur up
  cur=$(_fm_sr_model "$(fm_meta_get "$3" model)")
  if _fm_sr_start_applies "$spec" "$start" && [ "$cur" = "$(_fm_sr_model "$start")" ]; then
    printf '%s\t%s\n' "$(_fm_sr_model "$(_fm_sr_kv "$spec" build)")" "$(_fm_sr_effort "$(_fm_sr_kv "$spec" build)")"
    return 0
  fi
  up=$(_fm_sr_next_up "$spec" "$cur") || return 1
  printf '%s\t\n' "$up"
}

_fm_sr_floored_project() {  # <meta>
  local project
  project=$(basename "$(fm_meta_get "$1" project)" 2>/dev/null) || return 1
  [ -n "$project" ] || return 1
  case ",$FM_SR_FLOOR_PROJECTS," in *",$project,"*) return 0 ;; esac
  return 1
}

# _fm_sr_start_profile <config> prints the START MODEL, "<model>:<effort>" (or
# "<model>" with no effort): the first profile of the first
# config/crew-dispatch.json rule whose `facts` hold `whole-spec`, when it is a
# Claude model on the claude harness. Prints "-" when there is no file, it
# cannot be read, no rule holds the fact, or its profile is another harness's
# or not a Claude model. A run keeps what this printed when it began
# (start_model in its record).
_fm_sr_start_profile() {
  local rules=$1/crew-dispatch.json out m
  [ -f "$rules" ] || { printf -- '-\n'; return 0; }
  out=$(jq -r '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [(.rules // [])[] | select(any((.facts // [])[]; . == "whole-spec"))] | first // empty
    | profiles(.use) | first // empty | "\(.harness // "")\t\(.model // "")\t\(.effort // "")"' "$rules" 2>/dev/null) || out=
  m=$(printf '%s' "$out" | cut -f2)
  if [ "$(printf '%s' "$out" | cut -f1)" != claude ] || [ "$(_fm_sr_claude_rank "$m")" = 0 ] \
    || ! _fm_sr_model_ok "$m" || case "$m" in *:*) true ;; *) false ;; esac; then
    printf -- '-\n'
    return 0
  fi
  _fm_sr_with_effort "$m" "$(printf '%s' "$out" | cut -f3)"
}

# _fm_sr_start_applies <spec> <start-model>: the start model governs this
# build's items: the run recorded one, the spec names its builder without a
# range or firstmate's rules, and that builder is a Claude model ranked above
# the start model.
_fm_sr_start_applies() {
  local spec=$1 start=$2 build
  [ -n "$start" ] && [ "$start" != - ] || return 1
  [ -z "$(_fm_sr_kv "$spec" low)" ] && [ "$(_fm_sr_kv "$spec" models)" != rules ] || return 1
  build=$(_fm_sr_model "$(_fm_sr_kv "$spec" build)")
  [ "$(_fm_sr_claude_rank "$build")" -gt "$(_fm_sr_claude_rank "$(_fm_sr_model "$start")")" ]
}

# _fm_sr_item_model <spec> <plan-lines> <meta> <key> [start-model] prints
# "<model>\t<why>[\t<effort>]" for the item's build sessions; the effort is
# printed only when it is not the spec builder's. When the start model governs
# (_fm_sr_start_applies), an item starts on it with its profile's effort,
# unless the Build shape is vital, the plan marks the item's `Risk:` data or
# concurrency, or the project is floored and the plan does not mark it
# `Risk: none`; those start on the spec's builder. Otherwise: the plan's pick
# when the spec's range holds it, else the spec's builder. In a floored
# project an item the plan does not mark `Risk: none` runs on Opus or above.
# Fails, printing why, when the line names no such model.
_fm_sr_item_model() {
  local spec=$1 plan=$2 meta=$3 key=$4 start=${5:-} build suggested risk chosen why c best_r=99 r floor=''
  build=$(_fm_sr_model "$(_fm_sr_kv "$spec" build)")
  if _fm_sr_start_applies "$spec" "$start"; then
    risk=$(_fm_sr_plan_field "$plan" "$key" risk | tr '[:upper:]' '[:lower:]')
    if [ "$(_fm_sr_kv "$spec" vital)" = 1 ]; then
      why="the spec's Build shape is vital, so the spec's builder"
    else
      case "$risk" in
        data* | concurrency*) why="the plan marks its risk ${risk%%[!a-z]*}, so the spec's builder" ;;
        none | 'none '* | none[.,-]*) why= ;;
        *)
          why=
          ! _fm_sr_floored_project "$meta" \
            || why="$(basename "$(fm_meta_get "$meta" project)") is on the Opus floor and the plan marks its risk ${risk:-unstated}, so the spec's builder"
          ;;
      esac
    fi
    if [ -n "$why" ]; then
      printf '%s\t%s\n' "$build" "$why"
    else
      printf '%s\t%s\t%s\n' "$(_fm_sr_model "$start")" "an ordinary item starts on the dispatch file's whole-spec model" "$(_fm_sr_effort "$start")"
    fi
    return 0
  fi
  if [ -z "$(_fm_sr_kv "$spec" low)" ]; then
    printf '%s\t%s\n' "$build" "the spec's builder"
    return 0
  fi
  suggested=$(_fm_sr_plan_field "$plan" "$key" model | _fm_sr_claude_names)
  suggested=${suggested%%[[:space:]]*}
  # Sentence punctuation after the id is not part of it: "claude-sonnet-5-5."
  # is "claude-sonnet-5-5". An inner full stop ("gpt-6.2-sol") stays.
  while :; do
    case $suggested in *[.,\;:\)]) suggested=${suggested%?} ;; *) break ;; esac
  done
  if [ -n "$suggested" ] && _fm_sr_in_range "$spec" "$suggested"; then
    chosen=$suggested
    why="the plan's pick"
  elif [ -n "$suggested" ]; then
    chosen=$build
    why="the plan's pick $suggested is outside the spec's range, so the spec's builder"
  else
    chosen=$build
    why="no pick in the plan, so the spec's builder"
  fi
  if [ -z "$chosen" ]; then
    printf '%s\t%s\n' "" "$why"
    return 0
  fi
  if _fm_sr_floored_project "$meta"; then
    risk=$(_fm_sr_plan_field "$plan" "$key" risk | tr '[:upper:]' '[:lower:]')
    case "$risk" in
      none | 'none '* | none[.,-]*) ;;
      *)
        if [ "$(_fm_sr_claude_rank "$chosen")" -lt 3 ]; then
          while IFS= read -r c; do
            r=$(_fm_sr_claude_rank "$c")
            if [ "$r" -ge 3 ] && [ "$r" -lt "$best_r" ] && { _fm_sr_in_range "$spec" "$c" || [ "$c" = "$build" ]; }; then
              floor=$c best_r=$r
            fi
          done < <(_fm_sr_named "$spec")
          if [ -z "$floor" ]; then
            printf 'item %s must run on Opus or above in %s, and the spec names no such model in its range\n' \
              "$key" "$(basename "$(fm_meta_get "$meta" project)")"
            return 1
          fi
          chosen=$floor
          why="raised to the Opus floor, because the plan marks its risk ${risk:-unstated}"
        fi
        ;;
    esac
  fi
  printf '%s\t%s\n' "$chosen" "$why"
}

# --- quick check -------------------------------------------------------------

# _fm_sr_review_profile <config> <harness> <model> prints "<harness>\t<model>\t<effort>"
# of the cross-family review rule config/crew-dispatch.json names for the
# builder's provider family (its `review:<family>` fact), or prints why not
# and fails.
_fm_sr_review_profile() {
  local rules=$1/crew-dispatch.json harness=$2 model=$3 family out
  [ -f "$rules" ] || { printf 'no config/crew-dispatch.json\n'; return 1; }
  family=$(jq -r --arg h "$harness" --arg m "$model" '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [((.rules // [])[] | profiles(.use)[]), profiles(.default // null)[], ((.tiers // {})[] | profiles(.use)[])]
    | map(select(.harness == $h and (.model // "") == $m and (.provider | type) == "string")) | first | .provider // empty' "$rules" 2>/dev/null) || family=
  [ -n "$family" ] || family=$(fm_quota_single_provider_for_harness "$harness" 2>/dev/null) || family=
  [ -n "$family" ] || { printf 'the builder %s has no provider family in the rules\n' "$harness${model:+:$model}"; return 1; }
  out=$(jq -r --arg f "review:$family" '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [(.rules // [])[] | select(any((.facts // [])[]; . == $f))] | first // empty
    | if (.approval // "") == "captain" then "approval"
      else (profiles(.use) | first // empty | "\(.harness)\t\(.model // "")\t\(.effort // "")") end' "$rules" 2>/dev/null) || out=
  case "$out" in
    '') printf 'no rule declares the review:%s fact\n' "$family"; return 1 ;;
    approval) printf 'the review:%s rule waits for the captain per job\n' "$family"; return 1 ;;
  esac
  printf '%s\n' "$out"
}

# _fm_sr_check_command <config> <harness> <model> <effort> <prompt-file> [write|judge]
# fills the array FM_SR_CHECK_ARGV (and FM_SR_CHECK_STDIN) with a headless,
# read-only, one-shot run of that profile, honoring the home's worker account
# pin; sets FM_SR_CHECK_WHY and fails when it cannot. With write (a climb's
# worker, bin/fm-climb-lib.sh) the run may also edit, write, and run commands
# in its working folder, approves those tools without asking, refuses gh and
# board commands, and prints its session record as JSON lines. With judge (a
# climb's judge, bin/fm-climb-judge-lib.sh) it keeps the read tools only, no
# command or web tool, approves them without asking, and prints its session
# record as JSON lines. Call it
# directly, never in a command substitution, which would lose the array.
_fm_sr_check_command() {
  local config=$1 harness=$2 model=$3 effort=$4 prompt=$5 write=${6:-} pin root providers provider
  FM_SR_CHECK_STDIN=/dev/null
  FM_SR_CHECK_WHY=
  FM_SR_CHECK_ARGV=(env -u HERDR_PANE_ID -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_SESSION)
  case "$harness" in
    pi | pi-signed)
      pin=$(fm_worker_account_resolve "$harness" "$config" config/pi-account 2>&1) || { FM_SR_CHECK_WHY=$pin; return 1; }
      provider=
      if [ -n "$pin" ]; then
        IFS=$'\t' read -r _ root providers <<< "$pin"
        provider=$(fm_worker_account_pi_provider "$model") \
          || { FM_SR_CHECK_WHY="config/pi-account needs a provider-qualified model, not $model"; return 1; }
        case " $providers " in *" $provider "*) ;; *) FM_SR_CHECK_WHY="config/pi-account does not declare provider $provider"; return 1 ;; esac
        FM_SR_CHECK_ARGV+=("PI_CODING_AGENT_DIR=$root")
      fi
      FM_SR_CHECK_ARGV+=("$harness" -p --no-session --no-extensions --no-skills --no-prompt-templates --no-context-files)
      if [ "$write" = write ]; then
        FM_SR_CHECK_ARGV+=(--tools 'read,bash,edit,write,grep,find,ls' --mode json)
      elif [ "$write" = judge ]; then
        FM_SR_CHECK_ARGV+=(--tools 'read,grep,find,ls' --mode json)
      else
        FM_SR_CHECK_ARGV+=(--tools 'read,grep,find,ls')
      fi
      [ -z "$provider" ] || FM_SR_CHECK_ARGV+=(--provider "$provider")
      [ -z "$model" ] || FM_SR_CHECK_ARGV+=(--model "$model")
      [ -z "$effort" ] || FM_SR_CHECK_ARGV+=(--thinking "$effort")
      # Pi reads an @file as an attachment, so a worker is told to follow it.
      [ -z "$write" ] || FM_SR_CHECK_ARGV+=('Your instructions are the attached file. Follow them now, without asking.')
      FM_SR_CHECK_ARGV+=("@$prompt")
      ;;
    claude)
      [ ! -e "$config/claude-accounts" ] || { FM_SR_CHECK_WHY='config/claude-accounts needs an account chosen per job'; return 1; }
      pin=$(fm_worker_account_resolve claude "$config" config/claude-account 2>&1) || { FM_SR_CHECK_WHY=$pin; return 1; }
      if [ -n "$pin" ]; then
        IFS=$'\t' read -r _ root _ <<< "$pin"
        local shed
        for shed in $FM_WORKER_ACCOUNT_CLAUDE_SHED; do FM_SR_CHECK_ARGV+=(-u "$shed"); done
        [ -z "$root" ] || FM_SR_CHECK_ARGV+=("CLAUDE_CONFIG_DIR=$root")
        [ -n "$root" ] || FM_SR_CHECK_ARGV+=(-u CLAUDE_CONFIG_DIR)
      fi
      if [ "$write" = write ]; then
        # --restricted refuses bypassPermissions, so the tools are approved by name.
        FM_SR_CHECK_ARGV+=(claude -p --restricted --tools 'Read,Edit,Write,Bash,Grep,Glob'
          --allowedTools 'Read,Edit,Write,Bash,Grep,Glob' --permission-mode dontAsk
          --disallowedTools 'Bash(gh *),Bash(gh-axi *),Bash(*board.py*)'
          --no-session-persistence --strict-mcp-config --output-format stream-json --verbose)
      elif [ "$write" = judge ]; then
        FM_SR_CHECK_ARGV+=(claude -p --restricted --tools 'Read,Grep,Glob' --allowedTools 'Read,Grep,Glob' --permission-mode dontAsk
          --no-session-persistence --strict-mcp-config --output-format stream-json --verbose)
      else
        FM_SR_CHECK_ARGV+=(claude -p --restricted --tools 'Read,Grep,Glob' --no-session-persistence --strict-mcp-config)
      fi
      [ -z "$model" ] || FM_SR_CHECK_ARGV+=(--model "$model")
      [ -z "$effort" ] || FM_SR_CHECK_ARGV+=(--effort "$effort")
      FM_SR_CHECK_STDIN=$prompt
      ;;
    *)
      FM_SR_CHECK_WHY="the $harness review profile has no headless check form"
      return 1
      ;;
  esac
  return 0
}

# <data> <id> <session> <item> [recheck-copy]
_fm_sr_check_file() {
  printf '%s/%s/quick-checks/s%s-%s%s.json' "$1" "$2" "$3" "$(printf '%s' "$4" | tr -c 'A-Za-z0-9._-' '_')" "${5:+-recheck-$5}"
}

# fm_session_runner_check <config> <state> <data> <meta> <id> <session> <item> <base> <tip> [spec-file] [recheck-copy]
# runs one quick check and writes its JSON result: status clear, gaps,
# skipped (with a reason), or failed. The Done-when line is read from
# <spec-file>, the spec copy of the session that passed the item, or from the
# brief when the task has none. With <recheck-copy>, the number of the spec
# copy whose changed words are being checked ("CHANGED WORDS"), the result goes
# to its own file and a check that could not run tells firstmate once.
fm_session_runner_check() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 session=$6 item=$7 base=$8 tip=$9 specfile=${10:-} recheck=${11:-}
  local out dir started brief line test wt profile ph pm pe prompt result status gaps reason='' rc path
  out=$(_fm_sr_check_file "$data" "$id" "$session" "$item" "$recheck")
  dir=$(dirname "$out")
  mkdir -p "$dir" || return 1
  started=$(date +%s)
  FM_SR_CONFIG=$config
  _fm_sr_ledger "$state" check_started "$id" "$session" "$item" "$started"
  _fm_sr_check_write() {  # <status> <gaps> <reason> [model]
    local ended
    ended=$(date +%s)
    jq -nc --arg item "$item" --argjson session "$session" --arg status "$1" --arg gaps "$2" --arg reason "$3" \
      --arg model "${4:-}" --argjson started "$started" --argjson ended "$ended" --arg base "$base" --arg tip "$tip" \
      --arg recheck "$recheck" \
      '{item: $item, session: $session, status: $status, gaps: $gaps, reason: $reason, model: $model,
        started: $started, ended: $ended, base: $base, tip: $tip, recorded: false}
       + (if $recheck == "" then {} else {recheck: $recheck} end)' > "$out.tmp" && mv -f "$out.tmp" "$out" \
      && _fm_sr_ledger "$state" check_done "$id" "$session" "$item" "$1" "$ended"
    case "$recheck:$1" in
      :* | *:clear | *:gaps) ;;
      *)
        fm_wake_append check "session-runner:$id:recheck:$item:$recheck" \
          "check: session-runner $id: item $item's Done-when words changed in the spec, and the quick check of the new words could not run (${3:-$1}); the item stays passing unchecked on them" \
          2>/dev/null || true
        ;;
    esac
  }
  brief=$specfile
  [ -n "$brief" ] && [ -f "$brief" ] || brief=$(fm_session_runner_brief "$data" "$id") || brief=
  line=
  [ -z "$brief" ] || line=$(fm_session_runner_spec_items "$brief" | awk -F '\t' -v k="$item" '$1 == k { print $2; exit }')
  if [ -z "$line" ]; then
    _fm_sr_check_write skipped '' "the spec carries no Done-when line numbered $item"
    return 0
  fi
  wt=$(fm_meta_get "$meta" worktree)
  if ! path=$(fm_session_runner_notes_path "$data" "$id"); then
    _fm_sr_check_write skipped '' 'invalid progress notes binding in the original brief'
    return 0
  fi
  test=$(_fm_sr_progress_at "$wt" "$tip" "$path" | fm_session_runner_plan | awk -F '\t' -v k="$item" '$1 == k && $2 == "test" { print $3; exit }')
  if ! profile=$(_fm_sr_review_profile "$config" "$(fm_meta_get "$meta" harness)" "$(fm_meta_get "$meta" model)"); then
    _fm_sr_check_write skipped '' "$profile"
    return 0
  fi
  IFS=$'\t' read -r ph pm pe <<< "$profile"
  prompt="${out%.json}.prompt.md"
  {
    printf 'You are making one quick check of one item of a build, in a few minutes.\n'
    printf 'Answer only this question: does the test the builder wrote really prove what the Done-when line below asks?\n'
    printf 'Compare what the test asserts with every claim in the Done-when line. Review nothing else, run nothing, and change no files.\n\n'
    printf 'Done-when item %s: %s\n\n' "$item" "$line"
    printf "The builder's plan names this test: %s\n\n" "${test:-none recorded}"
    printf 'The change the item passed with (git diff %s..%s):\n\n```diff\n' "${base:0:12}" "${tip:0:12}"
    git -C "$wt" diff "$base" "$tip" 2>/dev/null | head -c 200000
    printf '\n```\n\n'
    printf 'You may read files under this directory to see the test in full; they may already hold later work, so the diff above is what passed.\n\n'
    printf 'Answer in exactly one of these shapes, with nothing after it:\n\nGAPS: none\n\nor\n\nGAPS:\n- <what the Done-when line asks that the test does not prove, one per line>\n'
  } > "$prompt"
  if ! _fm_sr_check_command "$config" "$ph" "$pm" "$pe" "$prompt"; then
    _fm_sr_check_write skipped '' "$FM_SR_CHECK_WHY" "$pm"
    return 0
  fi
  result=$( cd "$wt" && fm_run_timed "$FM_SR_CHECK_SECS" "${FM_SR_CHECK_ARGV[@]}" < "$FM_SR_CHECK_STDIN" 2>/dev/null ) && rc=0 || rc=$?
  if [ -n "$recheck" ] && [ "$rc" != 0 ]; then
    _fm_sr_check_write failed '' "the reviewer exited $rc" "$pm"
    return 0
  fi
  status=$(printf '%s\n' "$result" | awk '
    /^[[:space:]]*GAPS:[[:space:]]*[Nn]one[[:space:]]*$/ { print "clear"; exit }
    /^[[:space:]]*GAPS:/ { print "gaps"; exit }')
  case "$status" in
    clear) _fm_sr_check_write clear '' '' "$pm" ;;
    gaps)
      gaps=$(printf '%s\n' "$result" | awk '/^[[:space:]]*GAPS:/ { on = 1; next } on && /^[[:space:]]*[-*][[:space:]]/ { sub(/^[[:space:]]*[-*][[:space:]]+/, ""); print }')
      if [ -n "$gaps" ]; then
        _fm_sr_check_write gaps "$gaps" '' "$pm"
      else
        _fm_sr_check_write failed '' 'the answer said GAPS but listed none' "$pm"
      fi
      ;;
    *) _fm_sr_check_write failed '' "no GAPS line in the answer (exit $rc)" "$pm" ;;
  esac
  return 0
}

# _fm_sr_start_checks <config> <state> <data> <id> <session> <items-csv> <base> <tip> [spec-file]:
# one detached check per item, so the builder's next session is never held.
_fm_sr_start_checks() {
  local config=$1 state=$2 data=$3 id=$4 session=$5 items=$6 base=$7 tip=$8 specfile=${9:-} item
  [ "$FM_SR_QUICK_CHECK" = 1 ] || return 0
  [ -n "$items" ] && [ -n "$tip" ] && [ "$base" != - ] && [ -n "$base" ] || return 0
  mkdir -p "$data/$id/quick-checks"
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data \
      nohup "${FM_SESSION_RUNNER_ENTRY:-$FM_SR_BIN/fm-session-runner.sh}" check "$id" "$session" "$item" "$base" "$tip" ${specfile:+"$specfile"} \
      </dev/null >/dev/null 2>&1 &
  done < <(printf '%s\n' "$items" | tr , '\n')
}

# _fm_sr_gaps_record <data> <id> <now>: add every finished check's gaps to the
# task's standing record (bin/fm-standing-lib.sh), one gap entry per line of
# the check's answer, and mark the check file recorded. A check that finishes
# while a relaunch is under way is picked up by the next pass, and its gaps
# reach the session after that one.
_fm_sr_gaps_record() {
  local f item gap name
  for f in "$1/$2"/quick-checks/*.json; do
    [ -f "$f" ] || continue
    jq -e '.status == "gaps" and (.recorded != true)' "$f" >/dev/null 2>&1 || continue
    name=${f##*/}
    item=$(jq -r '.item // ""' "$f")
    while IFS= read -r gap; do
      [ -n "$gap" ] || continue
      fm_standing_add "$1" "$2" gap "$item" "$gap" "$name" "$3" >/dev/null || return 1
    done < <(jq -r '.gaps | split("\n")[] | select(length > 0)' "$f")
    jq -c '.recorded = true' "$f" > "$f.tmp" && mv -f "$f.tmp" "$f"
  done
}

# _fm_sr_gaps_ticked <data> <id> <worktree> <rev> <now> [notes-path]: resolve each
# open gap the committed notes at <rev> tick under a `Quick-check gaps` heading,
# `- [x] G<n>. <what was done>`.
_fm_sr_gaps_ticked() {
  local entry
  [ -n "$4" ] || return 0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    fm_standing_resolve "$1" "$2" "$entry" "ticked in ${6:-PROGRESS.md} at ${4:0:12}" "$5" || true
  done < <(_fm_sr_progress_at "$3" "$4" "${6:-PROGRESS.md}" | awk '
    /^#+[[:space:]]/ { inside = (tolower($0) ~ /quick-check gaps/); next }
    inside && match($0, /^[[:space:]]*[-*][[:space:]]+\[[xX]\][[:space:]]+G[0-9]+/) {
      line = substr($0, RSTART, RLENGTH); sub(/^.*G/, "G", line); print line
    }')
}

# _fm_sr_gap_rows <data> <id>: the open gaps as "<item>\t<text>\t<entry-id>".
_fm_sr_gap_rows() {
  fm_standing_open "$1" "$2" gap | jq -r '"\(.item)\t\(.text)\t\(.id)"'
}

# --- the brief's builder rules ------------------------------------------------

# fm_session_runner_brief_section <branch> [session-by-session] [notes-path project]: the
# "# Spec build" section bin/fm-brief.sh --spec-build writes into a ship
# brief: the notes rules every spec build follows, the session rules that
# apply when its spec's Build shape asks for session by session, and the
# climb part that replaces both when the Build shape is a climb (the window
# then only opens the pull request; bin/fm-climb-lib.sh builds). With a second
# argument (bin/fm-brief.sh --session-by-session) it also carries
# FM_SESSION_RUNNER_LINE, which runs the build session by session unless its
# Build shape says one session (fm_session_runner_mode).
fm_session_runner_brief_section() {
  local branch=$1 forced='' path=${3:-PROGRESS.md} binding='' notes
  [ -z "${2:-}" ] || forced="$FM_SESSION_RUNNER_LINE"$'\n'
  notes="\`PROGRESS.md\` at the root of \`$branch\`"
  if [ "$path" != PROGRESS.md ]; then
    binding="Progress notes: $path"$'\n'"Progress project: $4"$'\n'
    notes="\`$path\` on \`$branch\` (create its directory if needed; leave the shared root \`PROGRESS.md\` and other builds' notes untouched)"
  fi
  cat <<EOF
# Spec build
$FM_SESSION_RUNNER_SPEC_LINE
$binding$forced
## Notes
Keep your notes in $notes, and commit it every time it changes: firstmate reads only the committed file at the tip of the branch, never your working copy.
First read the spec and the code and write your plan into it, under a \`## Plan\` heading: one \`### <n>. <short name>\` entry per Done-when item, with the approach, each decision and its reason, and a \`Test:\` line naming the test that proves what the item asks.
Under a \`## Done when\` heading, list the spec's Done-when items as a checklist, one line per item: \`- [x] <n>. <short name>\` once the item passes its check and \`- [ ] <n>. <short name>\` while it does not, where <n> is the item's number in the spec.
Each time an item passes, commit the work and update the notes: the items passing, each decision with its reason, what you tried that failed, and the last good commit.
Two items tangled together are done together, and the notes say so.
Your final report gives your sessions, models, hours, and tokens (input, output, cache read); in a session-by-session build firstmate's record of each session supplies them per item.
After your PR opens, a review may find problems, and there are two review rounds at most, one when the spec's review level is light: fix every finding of round one; in round two fix only the critical ones (correctness, security, data loss) and the ones marked \`partial:\`, which are round one's fixes only partly done, because firstmate files the rest as \`bug\` issues, so do not file those yourself.

## Session by session
This part applies when the spec's \`Build shape:\` line starts with "session by session", or when this brief says this build runs session by session.
Each session is a fresh conversation: firstmate ends it when you end your turn and starts the next one on this branch with these same instructions and a short note naming what that session does.
Your first session only plans: write the plan fully enough that a fresh session can build each item from it alone, commit it with every item unchecked, and end your turn without building anything.
Give every plan entry a \`Risk:\` line: \`data\` when the item could quietly corrupt data, \`concurrency\` when it runs several things at once, otherwise \`none\`.
When the spec's \`Models:\` line has a range, give each plan entry two more lines: \`Size:\` (routine, standard, or hard) and \`Model:\` suggesting one model from the range with one line of reason (Sonnet for routine work such as docs, glossary entries, config, or plain wiring; Opus for standard; Fable for hard, only when the line names it).
Every later session builds the one item its note names and nothing else: make it pass its check, update the notes, commit, and end your turn.
When an item will not pass, record what you tried and end your turn; after two sessions in a row with no item passing, firstmate gives the stuck item one session on the next model up, and stops the build if it still fails.
When these instructions list open quick-check gaps, fix those first, tick each one in \`$path\` as that list says, and then build your own item.
When no item is left failing, do not stop: go straight on to the Definition of done in the same session.
Each review round's findings come in a fresh session whose note lists them: add them to \`$path\` under a \`## Review round <r>\` heading as the note numbers them, \`- [ ] R<r>.<k>. <short name>\`, fix them in order, ticking and committing each, and when all pass push the fixes to the PR and append a fresh \`done\` status line.
Status lines work as usual, and firstmate starts no new session while a decision, blocker, or wait of yours is open.
End a finished session by ending your turn, with no \`paused\` line: a pause is only for something the next session cannot start without, and carries its \`[on=…]\` tag.

## Climb build
This part applies when the spec's \`Build shape:\` line starts with "climb", and then the Notes and Session by session parts above do not: firstmate's runner builds a climb round by round with workers of its own, and commits each kept change to \`$branch\` itself.
In your first session, end your turn at once, without reading the code, planning, building, or writing \`$path\`.
While the climb runs, do not change \`$branch\`, look for or run its scorer, or append status lines.
When a later session's note says the climb reached its target, open the pull request as the Definition of done says, with \`Closes #<n>\` and the Report fields the note gives, without changing the branch first.
After the pull request opens, each review round's findings come in a fresh session as the Session by session part says, in \`$path\` that holds only the review rounds.

EOF
}

# fm_session_runner_brief_cut <shape>: a brief on stdin, printed without the
# `## Climb build` part of its spec build section unless <shape> is climb
# (fm_session_runner_spec's shape key), and, when <shape> is one-session,
# also without that section's FM_SESSION_RUNNER_LINE and `## Session by session`
# part, so a spec that says one session gives one consistent set of
# instructions whatever the scaffold forced. bin/fm-spawn.sh applies it each
# time it renders a launch brief, because the scaffold cannot see the spec when
# it runs.
fm_session_runner_brief_cut() {
  if [ "$1" = climb ]; then
    cat
    return
  fi
  awk -v one="$([ "$1" = one-session ] && echo 1)" -v forced="$FM_SESSION_RUNNER_LINE" '
    /^#[[:space:]]/ { inside = ($0 == "# Spec build"); skip = 0 }
    inside && /^## Climb build[[:space:]]*$/ { skip = 1; next }
    inside && one && /^## Session by session[[:space:]]*$/ { skip = 1; next }
    skip && /^##[[:space:]]/ { skip = 0 }
    inside && one && $0 == forced { next }
    !skip { print }'
}

# --- one pass ----------------------------------------------------------------

_fm_sr_first() {  # <items> [prefix-filter] -> first failing key in file order
  printf '%s\n' "$1" | awk -F '\t' -v p="${2:-}" 'NF >= 2 && $2 == 0 && (p == "" || index($1, p) == 1) { print $1; exit }'
}

_fm_sr_name() {  # <item-lines> <key>
  printf '%s\n' "$1" | awk -F '\t' -v k="$2" '$1 == k { print $3; exit }'
}

# _fm_sr_model_harnesses <config> <model>: the harness of each
# config/crew-dispatch.json profile naming <model>, one per line in file order;
# nothing when there is no such file or profile.
_fm_sr_model_harnesses() {
  local rules=$1/crew-dispatch.json
  [ -f "$rules" ] || return 0
  jq -r --arg m "$2" '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [((.rules // [])[] | profiles(.use)[]), profiles(.default // null)[], ((.tiers // {})[] | profiles(.use)[])]
    | map(select((.model // "") == $m and (.harness | type) == "string") | .harness)[]' "$rules" 2>/dev/null || true
}

# _fm_sr_relaunch <state> <data> <meta> <id> <now> <tip> <note> <phase> <item> [model] [gap-items] [model-why] [spec-file]
# <spec-file> is the spec copy this pass took for the session ("SPEC COPY"),
# handed to the launch in FM_SPAWN_SPEC_SNAPSHOT so it reads the issue no
# second time.
# A session's model can belong to another harness than the task is on (a Pi-run
# builder after a Claude planning session, or the step back up). The relaunch
# keeps the task's harness when a profile names the model on it or no profile
# names the model at all; otherwise it passes the first harness a profile names
# for the model, because bin/fm-control.sh relaunch never re-resolves a ship's
# harness itself and would start the model on a harness that cannot run it.
_fm_sr_relaunch() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 tip=$6 note=$7 phase=$8 item=$9 model=${10:-} gaps=${11:-} mwhy=${12:-} specfile=${13:-} n m e h log why
  # The pass read the limits gate itself; a gate that turned low since then
  # must not make the relaunch fail and stop the whole build.
  local -a args=("$id" relaunch --note "$note" --fresh-conversation --despite-limits)
  n=$(fm_session_runner_get "$state" "$id" session)
  if [ -n "$model" ]; then
    m=$(_fm_sr_model "$model")
    e=$(_fm_sr_effort "$model")
    h=$(_fm_sr_model_harnesses "${FM_SR_CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}" "$m")
    if [ -n "$h" ] && ! printf '%s\n' "$h" | grep -qxF -- "$(fm_meta_get "$meta" harness)"; then
      args+=(--harness "$(printf '%s\n' "$h" | head -n 1)")
    fi
    args+=(--model "$m")
    [ -z "$e" ] || args+=(--effort "$e")
  fi
  # A file, never a pipe: a process the relaunch leaves behind cannot hold it.
  log="$data/$id/session-runner-relaunch.log"
  mkdir -p "$data/$id"
  # The launch records the session's role and why it runs on its model in the
  # fleet ledger (bin/fm-spawn.sh), before this run's record below holds them.
  if ! FM_HOME=$FM_HOME FM_SPAWN_SPEC_SNAPSHOT=$specfile FM_SPAWN_SESSION_ROLE=$phase FM_SPAWN_MODEL_WHY=$mwhy \
    "${FM_SESSION_RUNNER_CONTROL:-$FM_SR_BIN/fm-control.sh}" "${args[@]}" >"$log" 2>&1; then
    why=$(grep -m 1 -E '^(error|REFUSED):' "$log") || why=$(grep . "$log" | tail -n 1)
    why=$(printf '%s' "$why" | tr '\t\r' '  ' | cut -c1-300)
    _fm_sr_stop "$state" "$data" "$id" "the relaunch for session $((n + 1)) failed (bin/fm-control.sh $id relaunch${why:+: $why}); full output in data/$id/session-runner-relaunch.log" "$now"
    printf 'relaunch-failed\n'
    return 0
  fi
  rm -f "$log"
  _fm_sr_start_session "$state" "$id" "session=$((n + 1))" "started=$now" "base=$tip" \
    "gen=$(fm_meta_get "$meta" spawn_gen)" open=1 "phase=$phase" "item=$item" "gaps=$gaps" "model_why=$mwhy" pause_words=
  [ -z "$specfile" ] || fm_spec_snapshot_set_current "$data" "$id" "$specfile"
  printf 'relaunched\n'
}

# Commit the new session and consume any go-on grant in the same record write.
_fm_sr_start_session() {
  local state=$1 id=$2
  shift 2
  if [ -n "$(fm_session_runner_get "$state" "$id" go_on)" ]; then
    set -- "$@" outcome=running reason= go_on= resumed_why= stop_cause= "resumed_session=$(( $(fm_session_runner_get "$state" "$id" session) + 1 ))"
  fi
  fm_session_runner_set "$state" "$id" "$@"
}

# _fm_sr_idle <state> <meta> <id> <since> <now>: succeed when the task's
# window ended a turn after <since>, at least FM_SR_SETTLE seconds ago, and is
# still idle; else print busy or settling and fail.
_fm_sr_idle() {
  local state=$1 meta=$2 id=$3 since=$4 now=$5 busy ts
  busy=$(fm_busy_record_read "$state" "$id" 2>/dev/null) || { printf 'busy\n'; return 1; }
  case "$busy" in idle\ *) ;; *) printf 'busy\n'; return 1 ;; esac
  ts=$(sed -n 's/.* ts=\([0-9][0-9]*\).*/\1/p' "$(fm_busy_record_path "$state" "$id")" 2>/dev/null | head -n 1)
  case "$ts" in '' | *[!0-9]*) printf 'busy\n'; return 1 ;; esac
  [ "$ts" -ge "${since:-0}" ] || { printf 'busy\n'; return 1; }
  [ $((now - ts)) -ge "$FM_SR_SETTLE" ] || { printf 'settling\n'; return 1; }
  case "$(fm_busy_classify_live "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" \
    "$(fm_meta_get "$meta" harness)" "$id" "$state" 2>/dev/null)" in
    idle\ *) return 0 ;;
  esac
  printf 'busy\n'
  return 1
}

# _fm_sr_limits_low <config> <state> <meta> <now>: succeed when the task runs
# on Claude and the home's Claude limits gate reads low
# (bin/fm-claude-limits-lib.sh). A home with no config/claude-accounts pays one
# file test; an ok, unknown, stale, or missing gate never waits.
_fm_sr_limits_low() {
  [ "$(fm_meta_get "$3" harness)" = claude ] || return 1
  [ -e "$1/claude-accounts" ] || return 1
  case "$(fm_claude_limits_gate "$2" "$1" "$4" 2>/dev/null)" in low\ *) return 0 ;; esac
  return 1
}

# _fm_sr_account_low <config> <state> <meta> <now>: succeed, printing why, when
# the account the Bridge's moves set on the task's spec is under the start
# floor at <now>, the same clock the pass reads the fleet gate on.
_fm_sr_account_low() {
  local spec
  [ "$(fm_meta_get "$3" harness)" = claude ] || return 1
  [ -e "$1/claude-accounts" ] && [ -s "$2/moves.json" ] || return 1
  spec=$(fm_meta_get "$3" spec)
  [ -n "$spec" ] || return 1
  FM_STATE_OVERRIDE=$2 FM_CONFIG_OVERRIDE=$1 FM_CLAUDE_LIMITS_NOW=$4 "$FM_SR_BIN/fm-moves.sh" floor "$spec" 2>/dev/null
}

_fm_sr_blocked_rec() { printf '%s/%s.session-runner-blocked' "$1" "$2"; }

# _fm_sr_blocked_secs <state> <id>: the seconds the run has waited on the
# Claude limits gate, settled up to its last pass.
_fm_sr_blocked_secs() {
  local v
  v=$(sed -n 's/^blocked_secs=//p' "$(_fm_sr_blocked_rec "$1" "$2")" 2>/dev/null | head -n 1)
  case "$v" in '' | *[!0-9]*) printf '0\n' ;; *) printf '%s\n' "$v" ;; esac
}

# _fm_sr_blocked_note <state> <id> <now> <1|0> [from] [kind]: count a pass
# against the limits wait or a hold. A blocked pass (1) adds the time since
# the mark and sets the mark to now; with no mark set it starts from <from>
# when given (a held turn's end), but never before the last settle
# (blocked_last), so no span is counted twice. It keeps <kind>, what holds the
# run: `status` (the worker's status lines) or anything else (the Claude
# limits gate, a captain hold), which status lines never release. An
# unblocked pass (0) adds the last gap, clears the mark, and records the
# settle, and writes nothing when no mark is set. The
# record sits beside the run record, so a blocked pass leaves the run record
# and the ledger as they were, and a runner restart in the middle of a wait
# still counts the gap.
_fm_sr_blocked_note() {
  local rec secs mark last from=${5:-} kind=${6:-} end hint
  rec=$(_fm_sr_blocked_rec "$1" "$2")
  mark=$(sed -n 's/^blocked_mark=//p' "$rec" 2>/dev/null | head -n 1)
  [ "$4" = 1 ] || kind=$(sed -n 's/^blocked_kind=//p' "$rec" 2>/dev/null | head -n 1)
  last=$(sed -n 's/^blocked_last=//p' "$rec" 2>/dev/null | head -n 1)
  case "$mark" in *[!0-9]*) mark= ;; esac
  case "$last" in *[!0-9]*) last= ;; esac
  [ "$4" = 1 ] || [ -n "$mark" ] || return 0
  case "$from" in *[!0-9]*) from= ;; esac
  if [ -z "$mark" ] && [ "$4" = 1 ] && [ -n "$from" ]; then
    mark=$from
    [ -z "$last" ] || [ "$mark" -ge "$last" ] || mark=$last
  fi
  secs=$(_fm_sr_blocked_secs "$1" "$2")
  end=$3
  # A settle ends the held span where the hold ended, when that is on record:
  # for a hold by status lines, the first line after the mark after which the
  # status no longer holds the run (_fm_sr_status_release); and the worker's
  # turn starting again; not this later pass.
  if [ "$4" = 0 ] && [ -n "$mark" ]; then
    if [ "$kind" = status ]; then
      hint=$(_fm_sr_status_release "$1" "$2" "$mark") || hint=
      [ -z "$hint" ] || [ "$hint" -ge "$end" ] || end=$hint
    fi
    hint=$(sed -n 's/.* state=busy .* ts=\([0-9][0-9]*\).*/\1/p' "$(fm_busy_record_path "$1" "$2" 2>/dev/null)" 2>/dev/null | head -n 1)
    [ -z "$hint" ] || [ "$hint" -le "$mark" ] || [ "$hint" -ge "$end" ] || end=$hint
  fi
  [ -z "$mark" ] || [ "$end" -le "$mark" ] || secs=$((secs + end - mark))
  mark=
  if [ "$4" = 1 ]; then mark=$3; else last=$3 kind=; fi
  _fm_sr_kv_write "$rec" "blocked_secs=$secs" "blocked_mark=$mark" "blocked_kind=$kind" ${last:+"blocked_last=$last"}
}

# _fm_sr_status_release <state> <id> <mark>: print the time of the first
# status line stamped after <mark> after which the worker's status no longer
# holds the run (no open decision or blocker, no declared wait, not failed),
# reading the status file as it stood after each such line. A line that
# releases nothing, such as one resolving another key, is not the end of the
# hold. Fails when no line after <mark> releases it.
_fm_sr_status_release() {
  local f=$1/$2.status tmp at line part verb
  [ -f "$f" ] || return 1
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-sr-release.XXXXXX") || return 1
  part=$tmp/$2.status
  : > "$part"
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%s\n' "$line" >> "$part" || break
    at=$(status_line_at_epoch "$line" 2>/dev/null) || continue
    [ "$at" -gt "$3" ] || continue
    rm -f "$(_fm_open_decisions_cursor_path "$part")"
    [ -n "$(status_own_open_decisions "$part" 2>/dev/null)" ] && continue
    [ -z "$(status_declared_wait_line "$part" 2>/dev/null)" ] || continue
    status_line_verb "$(last_status_line "$part" 2>/dev/null)" verb 2>/dev/null || verb=
    [ "$verb" != failed ] || continue
    rm -rf "$tmp"
    printf '%s\n' "$at"
    return 0
  done < "$f"
  rm -rf "$tmp"
  return 1
}

# _fm_sr_spec_copy <state> <data> <id> <spec-ref> <now>: the spec copy for the
# session this pass is about to start ("SPEC COPY"). Prints its path, or
# prints the pass's answer and fails: spec-read while a failed read is still
# inside its window, held once a stop case has its decision line. A decision
# of the runner's own closes by itself on the first pass whose read is good.
_fm_sr_spec_copy() {
  local state=$1 data=$2 id=$3 ref=$4 now=$5 out key why open okey since n on=architect
  open=$(_fm_sr_spec_open "$state" "$id")
  n=$(fm_session_runner_get "$state" "$id" session)
  if out=$(fm_spec_snapshot_start "$data" "$id" "$ref"); then
    fm_session_runner_set "$state" "$id" spec_read_since=
    while IFS= read -r okey; do
      [ -z "$okey" ] || _fm_sr_status_append "$state" "$id" "resolved [key=$okey] [at=$now]: the spec reads as this build expects again"
    done <<< "$open"
    printf '%s\n' "$out"
    return 0
  fi
  key=${out%%$'\t'*}
  why=${out#*$'\t'}
  if [ "$key" = spec-read ]; then
    since=$(fm_session_runner_get "$state" "$id" spec_read_since)
    case "$since" in
      '' | *[!0-9]*)
        since=$now
        fm_session_runner_set "$state" "$id" "spec_read_since=$now"
        ;;
    esac
    if [ $((now - since)) -lt "${FM_SPEC_SNAPSHOT_WINDOW_SECS:-180}" ]; then
      printf 'spec-read\n'
      return 1
    fi
    why="$why for $(( (now - since) / 60 )) minutes"
    on=external
  else
    fm_session_runner_set "$state" "$id" spec_read_since=
  fi
  while IFS= read -r okey; do
    [ -z "$okey" ] || [ "$okey" = "$key" ] \
      || _fm_sr_status_append "$state" "$id" "resolved [key=$okey] [at=$now]: no longer the reason; see $key"
  done <<< "$open"
  printf '%s\n' "$open" | grep -qxF -- "$key" \
    || _fm_sr_status_append "$state" "$id" "needs-decision [key=$key] [on=$on] [at=$now]: $why, so session $((n + 1)) was not started; $(fm_spec_snapshot_options "$key" "$id"); the build goes on by itself once the spec reads as it expects"
  printf 'held\n'
  return 1
}

# CHANGED WORDS. data/<id>/spec/passed.tsv keeps one row per item a build
# session passed: "<item>\t<hash of its Done-when words>\t<base>\t<tip>\t<session>",
# the words being those of the spec copy that session was given. When a later
# copy's words for an item still passing differ, the item's quick check runs
# again on the new words over the same diff. Its request is kept separately in
# recheck-<item>.tsv until a later runner pass sees the result. Only clear or
# gaps promotes the hash, and only if the original passing row still matches.
# A missing or unusable result leaves the old hash available for the next
# snapshot to retry. Gaps join the standing record like any other check.

# _fm_sr_passed_record <data> <id> <spec-file> <items-csv> <base> <tip> <session>
_fm_sr_passed_record() {
  local file=$1/$2/spec/passed.tsv item hash
  [ -n "$5" ] && [ "$5" != - ] && [ -n "$6" ] || return 0
  mkdir -p "$1/$2/spec" && touch "$file" || return 0
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    hash=$(fm_spec_snapshot_item_hash "$3" "$item")
    [ -n "$hash" ] || continue
    { awk -F '\t' -v k="$item" '$1 != k' "$file"; printf '%s\t%s\t%s\t%s\t%s\n' "$item" "$hash" "$5" "$6" "$7"; } > "$file.tmp" \
      && mv -f "$file.tmp" "$file"
  done < <(printf '%s\n' "$4" | tr , '\n')
}

# _fm_sr_recheck_complete <data> <id>: reconcile under the runner's lock,
# rather than letting a detached check rewrite the passing record.
_fm_sr_recheck_complete() {
  local data=$1 id=$2 file pending item hash base tip session new copy result row
  file=$data/$id/spec/passed.tsv
  [ -s "$file" ] || return 0
  for pending in "$data/$id/spec/"recheck-*.tsv; do
    [ -f "$pending" ] || continue
    IFS=$'\t' read -r item hash base tip session new copy < "$pending" || continue
    result=$(_fm_sr_check_file "$data" "$id" "$session" "$item" "$copy")
    case "$(jq -r '.status' "$result" 2>/dev/null)" in
      clear | gaps)
        row=$(awk -F '\t' -v k="$item" '$1 == k' "$file")
        if [ "$row" = "$item"$'\t'"$hash"$'\t'"$base"$'\t'"$tip"$'\t'"$session" ]; then
          { awk -F '\t' -v k="$item" '$1 != k' "$file"; printf '%s\t%s\t%s\t%s\t%s\n' "$item" "$new" "$base" "$tip" "$session"; } > "$file.tmp" || continue
          mv -f "$file.tmp" "$file" || continue
        fi
        ;;
      failed | skipped) ;;
      *) continue ;;
    esac
    rm -f "$pending"
  done
}

# _fm_sr_recheck_changed <config> <state> <data> <id> <new-spec-file> <items>
_fm_sr_recheck_changed() {
  local config=$1 state=$2 data=$3 id=$4 specfile=$5 items=$6 file rows item hash base tip session new copy pending
  file=$data/$id/spec/passed.tsv
  [ -s "$file" ] || return 0
  copy=$(basename "$specfile" .md)
  rows=$(cat "$file")
  while IFS=$'\t' read -r item hash base tip session; do
    [ -n "$item" ] || continue
    printf '%s\n' "$items" | awk -F '\t' -v k="$item" '$1 == k && $2 == 1 { f = 1 } END { exit !f }' || continue
    new=$(fm_spec_snapshot_item_hash "$specfile" "$item")
    [ -n "$new" ] && [ "$new" != "$hash" ] || continue
    if [ "$FM_SR_QUICK_CHECK" = 1 ]; then
      pending=$data/$id/spec/recheck-$item.tsv
      [ "$(awk -F '\t' '{print $7}' "$pending" 2>/dev/null)" != "$copy" ] || continue
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$item" "$hash" "$base" "$tip" "$session" "$new" "$copy" > "$pending.tmp" || continue
      mv -f "$pending.tmp" "$pending" || continue
      mkdir -p "$data/$id/quick-checks"
      FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data \
        nohup "${FM_SESSION_RUNNER_ENTRY:-$FM_SR_BIN/fm-session-runner.sh}" check "$id" "$session" "$item" "$base" "$tip" "$specfile" "$copy" \
        </dev/null >/dev/null 2>&1 &
    else
      fm_wake_append check "session-runner:$id:recheck:$item:$copy" \
        "check: session-runner $id: item $item's Done-when words changed in the spec, and the quick check of the new words could not run (quick checks are turned off for this home); the item stays passing unchecked on them" \
        2>/dev/null || true
    fi
  done <<< "$rows"
}

# fm_session_runner_task <config> <state> <data> <meta> <id> <now> prints
# skip|off|finished|stopped|held|busy|settling|background|limits-wait|spec-read|relaunched|
# <stopped reason>, or for a climb what fm_climb_task prints.
fm_session_runner_task() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6
  local gen rgen outcome busy ts started wt branch tip items lines failing hist n note brief spec
  local phase planned plan_lines next model why up stepped streak passed left
  local gaps gap_items round limit hours missing name stuck effort mwhy mode climb empties ecount carried third
  local ref snap=0 specfile newspec='' k pause but pdone start='' resumed due hfrom tlimit out held pw path
  local binding_notice=$state/$id.progress-binding-notified
  FM_SR_CONFIG=$config
  fm_meta_get_to mode "$meta" kind
  [ "$mode" = ship ] || { printf 'skip\n'; return 0; }
  fm_meta_get_to mode "$meta" remote_host
  [ -z "$mode" ] || { printf 'skip\n'; return 0; }
  # A climb that has started is routed by its run record, never by the brief,
  # which may have changed since; once delivered, a review round handed to it
  # (phase review) runs its fix sessions below like any build's.
  mode=
  if [ "$(fm_session_runner_get "$state" "$id" climb)" = 1 ]; then
    [ "$(fm_session_runner_get "$state" "$id" phase)" = review ] \
      || { fm_climb_task "$config" "$state" "$data" "$meta" "$id" "$now"; return 0; }
    mode='climb-review'
  fi
  brief=$(fm_session_runner_brief "$data" "$id") || { printf 'skip\n'; return 0; }
  if ! path=$(fm_session_runner_notes_path "$data" "$id"); then
    if [ ! -e "$binding_notice" ] && fm_wake_append check "session-runner:$id:notes-binding" \
      "check: session-runner $id: invalid progress notes binding in the original brief" 2>/dev/null; then
      : > "$binding_notice"
    fi
    printf 'invalid-notes-binding\n'
    return 0
  fi
  [ ! -e "$binding_notice" ] || rm -f -- "$binding_notice"
  # The spec's lines are those of the copy the open session was given; a task
  # with no copy keeps the text its brief carries.
  specfile=$(fm_spec_snapshot_current "$data" "$id") || specfile=$brief
  spec=$(fm_session_runner_spec "$specfile")
  [ -n "$mode" ] || mode=$(fm_session_runner_mode "$brief" "$spec")
  # A session-by-session run already under way whose spec copy now says one
  # session is not quietly made one conversation: it keeps its route, and its
  # spec checks (_fm_sr_spec_copy) hold on the changed shape.
  if [ "$mode" = skip ] && [ "$(_fm_sr_kv "$spec" shape)" = one-session ] \
    && [ "$(fm_session_runner_get "$state" "$id" planned)" = 1 ] \
    && [ "$(fm_session_runner_get "$state" "$id" reason)" != "$FM_SR_SHAPE_STOP_REASON" ] \
    && grep -qxF "$FM_SESSION_RUNNER_SPEC_LINE" "$brief" 2>/dev/null; then
    mode=planned
  fi
  ref=$(fm_meta_get "$meta" spec)
  ! fm_spec_snapshot_applies "$brief" "$ref" || snap=1
  case "$mode" in
    skip)
      _fm_sr_ledger_recovered "$state" "$meta" "$id"
      _fm_sr_ledger_one_session "$config" "$state" "$meta" "$id" "$brief" "$path"
      printf 'skip\n'
      return 0
      ;;
    # A climb never runs item by item: bin/fm-climb-lib.sh runs it.
    climb) fm_climb_task "$config" "$state" "$data" "$meta" "$id" "$now"; return 0 ;;
    climb-review) planned=0 ;;
    unscaffolded)
      [ "$(fm_session_runner_get "$state" "$id" outcome)" != unscaffolded ] || { printf 'unscaffolded\n'; return 0; }
      if [ -f "$(_fm_sr_rec "$state" "$id")" ] || ! fm_session_runner_config "$config"; then
        printf 'skip\n'
        return 0
      fi
      fm_session_runner_set "$state" "$id" session=0 outcome=unscaffolded open=0 || return 1
      fm_wake_append check "session-runner:$id:unscaffolded" \
        "check: session-runner $id: $(if [ "$(_fm_sr_kv "$spec" shape)" = climb ]; then
          printf "its spec's Build shape is a climb, but its brief was made without bin/fm-brief.sh --spec-build, so the climb cannot run; relaunch it with that section"
        else
          printf "its spec's Build shape asks for session by session, but its brief was made without bin/fm-brief.sh --spec-build, so the builder will not stop after each item; relaunch it with that section, or leave it to run as one conversation"
        fi)" \
        2>/dev/null || true
      printf 'unscaffolded\n'
      return 0
      ;;
    planned) planned=1 ;;
    *) planned=0 ;;
  esac
  # A brief rescaffolded after the wake above starts a run of its own.
  [ "$(fm_session_runner_get "$state" "$id" outcome)" != unscaffolded ] || rm -f "$(_fm_sr_rec "$state" "$id")"
  if ! fm_session_runner_config "$config"; then
    # With the runner off, the build runs as one conversation.
    _fm_sr_ledger_one_session "$config" "$state" "$meta" "$id" "$brief" "$path"
    printf 'off\n'
    return 0
  fi
  gen=$(fm_meta_get "$meta" spawn_gen)
  if [ ! -f "$(_fm_sr_rec "$state" "$id")" ]; then
    started=$(_fm_sr_gen_epoch "$gen")
    phase=build
    [ "$planned" = 0 ] || phase=plan
    fm_session_runner_set "$state" "$id" session=1 "started=${started:-$now}" base=- "gen=$gen" \
      "first=${started:-$now}" idle_streak=0 empty_sessions= tokens=0 open=1 outcome=running "planned=$planned" "phase=$phase" \
      item= round=0 || return 1
    _fm_sr_ledger "$state" phase "$id" "$phase" "${started:-$now}"
    # The spec's Planned sessions and hours set no limit; they are still read.
    if [ "$planned" = 1 ]; then
      fm_session_runner_set "$state" "$id" "start_model=$(_fm_sr_start_profile "$config")"
    fi
    if [ -n "$(_fm_sr_kv "$spec" error)" ]; then
      _fm_sr_stop "$state" "$data" "$id" "$(_fm_sr_kv "$spec" error)" "$now"
      printf 'spec-unreadable\n'
      return 0
    fi
    if [ "$(_fm_sr_kv "$spec" shape)" = one-session ]; then
      _fm_sr_stop "$state" "$data" "$id" "$FM_SR_SHAPE_STOP_REASON" "$now"
      fm_session_runner_set "$state" "$id" stop_kind=shape
      printf 'one-session\n'
      return 0
    fi
  fi
  _fm_sr_recheck_complete "$data" "$id"
  outcome=$(fm_session_runner_get "$state" "$id" outcome)
  case "$outcome" in finished | unscaffolded) printf '%s\n' "$outcome"; return 0 ;; esac
  phase=$(fm_session_runner_get "$state" "$id" phase)
  planned=$(fm_session_runner_get "$state" "$id" planned)
  round=$(fm_session_runner_get "$state" "$id" round)
  if [ "$phase" = review ]; then
    _fm_sr_done "$state" "$meta" "$id" "$(fm_session_runner_get "$state" "$id" round_mark)" && outcome=closing
  elif _fm_sr_done "$state" "$meta" "$id"; then
    outcome=closing
  fi
  if [ "$outcome" = closing ]; then
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" pr >/dev/null
    # Round two's critical fixes are checked first, by a detached fix check;
    # once it passes, a later pass finishes the run (bin/fm-fix-check-lib.sh).
    # A climb rescores its fixes instead, and its check is run by hand.
    if [ "$phase" = review ] && [ "$mode" != climb-review ] && fm_fix_check_due "$state" "$id" && fm_fix_check_auto "$state" "$id"; then
      case "$(fm_fix_check_get "$state" "$id" state)" in
        stopped) printf 'stopped\n'; return 0 ;;
        error) printf 'fix-check-error\n'; return 0 ;;
        running)
          if _fm_fc_live "$state" "$id"; then
            printf 'fix-check\n'
            return 0
          fi
          ;;
        queued)
          ts=$(fm_fix_check_get "$state" "$id" started)
          if [ -n "$ts" ] && [ $((now - ts)) -lt 120 ]; then
            printf 'fix-check\n'
            return 0
          fi
          ;;
      esac
      fm_fix_check_set "$state" "$id" state=queued "started=$now" pid= attempt=
      FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data \
        nohup "${FM_SESSION_RUNNER_ENTRY:-$FM_SR_BIN/fm-session-runner.sh}" fix-check "$id" </dev/null >/dev/null 2>&1 &
      printf 'fix-check\n'
      return 0
    fi
    # A climb's fixes are scored before the run finishes (fm_climb_rescore).
    if [ "$mode" = climb-review ]; then
      fm_session_runner_set "$state" "$id" phase=climb-rescore review_pending=0
      fm_climb_task "$config" "$state" "$data" "$meta" "$id" "$now"
      return 0
    fi
    fm_session_runner_set "$state" "$id" outcome=finished reason= review_pending=0
    _fm_sr_write_report "$data" "$state" "$id"
    _fm_sr_ledger_resumed "$state" "$id"
    printf 'finished\n'
    return 0
  fi
  if [ "$outcome" = stopped ] && [ -z "$(fm_session_runner_get "$state" "$id" go_on)" ]; then
    _fm_sr_ledger_recovered "$state" "$meta" "$id"
    _fm_sr_ask_settle "$config" "$state" "$data" "$id" "$now"
    printf 'stopped\n'
    return 0
  fi
  _fm_sr_ledger_resumed "$state" "$id"
  # A relaunch someone else made starts the next session.
  rgen=$(fm_session_runner_get "$state" "$id" gen)
  if [ -n "$gen" ] && [ "$gen" != "$rgen" ]; then
    started=$(_fm_sr_gen_epoch "$gen")
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "${started:-$now}" relaunched-by-firstmate >/dev/null
    _fm_sr_start_session "$state" "$id" "session=$(( $(fm_session_runner_get "$state" "$id" session) + 1 ))" \
      "started=${started:-$now}" "base=$(fm_session_runner_get "$state" "$id" tip)" "gen=$gen" open=1 review_pending=0
    # A step-up a stop kept for the session after go-on is dropped when
    # firstmate started that session first.
    if [ -n "$(fm_session_runner_get "$state" "$id" due_step)" ]; then
      _fm_sr_step_dropped "$state" "$data" "$id" "the step-up for item $(fm_session_runner_get "$state" "$id" due_step) was dropped: a session started outside the runner before the runner launched one"
    fi
  fi
  # A captain hold on the build's work-list item starts no new session; a
  # session already running finishes (docs/configuration.md "Bridge hold notes").
  # Held time after the session's turn ended is not counted against the hour
  # cap ("FINISHED SESSIONS").
  _fm_sr_captain_held "$id" && { _fm_sr_held_note "$state" "$id" "$now" captain; printf 'held\n'; return 0; }
  n=$(fm_session_runner_get "$state" "$id" session)
  pause=
  but=
  [ "$snap" != 1 ] || but='but-spec'
  if fm_session_runner_held "$state" "$id" ${but:+"$but"}; then
    pause=$(_fm_sr_pause_closable "$state" "$id" "$n" "$(fm_session_runner_get "$state" "$id" started)" ${but:+"$but"}) \
      || { _fm_sr_held_note "$state" "$id" "$now"; printf 'held\n'; return 0; }
    # The pause held the run until this pass, even when this pass releases it.
    _fm_sr_held_note "$state" "$id" "$now"
  fi
  busy=$(_fm_sr_idle "$state" "$meta" "$id" "$(fm_session_runner_get "$state" "$id" started)" "$now") \
    || { [ "$busy" != busy ] || _fm_sr_blocked_note "$state" "$id" "$now" 0; printf '%s\n' "$busy"; return 0; }
  ts=$(sed -n 's/.* ts=\([0-9][0-9]*\).*/\1/p' "$(fm_busy_record_path "$state" "$id")" 2>/dev/null | head -n 1)
  # A turn that left background work behind is not the end of the session: the
  # worker will be re-invoked, and a relaunch would only open its exit picker.
  if left=$(fm_busy_background_count "$state" "$id") && [ "$left" -gt 0 ]; then
    _fm_sr_blocked_note "$state" "$id" "$now" 0
    if [ $((now - ts)) -ge "$FM_SR_BACKGROUND_SECS" ] \
      && [ "$(fm_session_runner_get "$state" "$id" background_told)" != "$n" ]; then
      fm_wake_append check "session-runner:$id:$n:background" \
        "check: session-runner $id: session $n ended its turn $(((now - ts) / 60)) minutes ago and still has $left background task(s) or scheduled wake-up(s), so the next session waits for them; look at the worker" \
        2>/dev/null && fm_session_runner_set "$state" "$id" "background_told=$n"
    fi
    printf 'background\n'
    return 0
  fi
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || tip=
  # A pause the session ended with is closed only once its own job is done.
  pdone=
  if [ -n "$pause" ]; then
    pdone=$(_fm_sr_job_done "$state" "$id" "$wt" "$tip" "$path") \
      || { _fm_sr_held_note "$state" "$id" "$now"; printf 'held\n'; return 0; }
  fi
  # The one read of the Claude limits gate, before anything for the next
  # session is written: while it reads low a Claude task waits here with its
  # run record, ledger, and worker as they are, and the next pass takes up the
  # same intent. The wait is not counted against the hour cap.
  # The picked account is read first, so its notice goes out also while every
  # account is low (bin/fm-moves.sh floor sends it, once per account and reset).
  why=$(_fm_sr_account_low "$config" "$state" "$meta" "$now") || why=
  if _fm_sr_limits_low "$config" "$state" "$meta" "$now"; then
    mkdir -p "$state/claude-limits-blocked" && touch "$state/claude-limits-blocked/$id"
    _fm_sr_blocked_note "$state" "$id" "$now" 1 '' limits
    printf 'limits-wait\n'
    return 0
  fi
  if [ -n "$why" ]; then
    _fm_sr_blocked_note "$state" "$id" "$now" 1 '' limits
    printf 'account-wait\n'
    return 0
  fi
  _fm_sr_blocked_note "$state" "$id" "$now" 0

  # The one read of the spec for the session about to start, before the open
  # session is closed, so a held pass records nothing. A spec decision holds
  # the run like any other, so its time is not counted against the hour cap.
  if [ "$snap" = 1 ]; then
    newspec=$(_fm_sr_spec_copy "$state" "$data" "$id" "$ref" "$now") || {
      [ "$newspec" != held ] || _fm_sr_held_note "$state" "$id" "$now"
      printf '%s\n' "$newspec"
      return 0
    }
    spec=$(fm_session_runner_spec "$newspec")
  fi
  # The runner closes the finished session's pause itself, by the status
  # reader's own rule, so the ledger's fm:pause wait closes with it.
  if [ -n "$pause" ]; then
    # Its words are kept before the close, until a session starts, so a pass
    # that ends or a stop in between never loses them; a pause whose words
    # cannot be kept stays open.
    fm_session_runner_set "$state" "$id" "pause_words=$(status_line_note "$pause")" \
      || { _fm_sr_held_note "$state" "$id" "$now"; printf 'held\n'; return 0; }
    _fm_sr_pause_close "$config" "$state" "$id" "$n" "$now" "$pause" "$pdone" ${but:+"$but"} || {
      fm_session_runner_set "$state" "$id" pause_words= || true
      _fm_sr_held_note "$state" "$id" "$now"
      printf 'held\n'
      return 0
    }
  fi

  lines=
  [ -z "$tip" ] || lines=$(_fm_sr_progress_at "$wt" "$tip" "$path" | _fm_sr_item_lines) || lines=
  items=$(printf '%s\n' "$lines" | awk -F '\t' 'NF >= 2 { print $1 "\t" $2 }')
  # The snapshot can change at any session boundary, including review handoff
  # and completion. Check previously passing items before either can return.
  [ -z "$newspec" ] || _fm_sr_recheck_changed "$config" "$state" "$data" "$id" "$newspec" "$items"

  # A review round firstmate handed over starts its fresh session now.
  if [ "$(fm_session_runner_get "$state" "$id" review_pending)" = 1 ] && [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ]; then
    model=
    why=
    [ "$planned" != 1 ] || model=$(_fm_sr_kv "$spec" build)
    # Round one's fixes found only partly done move round two one model up.
    if [ "$planned" = 1 ] && [ "$round" = 2 ] && [ "$(fm_session_runner_get "$state" "$id" review_partial)" -gt 0 ] 2>/dev/null; then
      if up=$(_fm_sr_next_up "$spec" "$(_fm_sr_model "$model")"); then
        _fm_sr_ledger "$state" step_up "$id" "R$round" "$(_fm_sr_model "$model")" "$up" "$now"
        model=$(_fm_sr_with_effort "$up" "$(_fm_sr_effort "$model")")
        why="one model up, for round one's partly done fixes"
      else
        why="the same model, for round one's partly done fixes, because the spec's models name none above $(_fm_sr_model "$model")"
      fi
    fi
    note="Review round $round of your PR found the problems listed in $data/$id/review-$round.md. This is session $((n + 1)), a fresh session on the same branch with the same instructions: add the listed findings to $path under a \`## Review round $round\` heading exactly as that file numbers them, fix them in order, ticking and committing each, and when all pass push the fixes to the PR and append a fresh done status line.${why:+ This round runs on $(_fm_sr_model "$model") ($why).}"
    k=R
    if [ "$(fm_session_runner_get "$state" "$id" fix_check)" = 1 ]; then
      k=F
      note="The fix check of review round $round's critical fixes found some not fixed, as $data/$id/fix-check-$(fm_fix_check_get "$state" "$id" fails).md lists. This is session $((n + 1)), a fresh session on the same branch with the same instructions: add those lines to $path under a \`## Review round $round fix check\` heading exactly as that file numbers them, fix them in order, ticking and committing each, and when all pass push the fixes to the PR and append a fresh done status line. A second failed fix check stops the build.${why:+ This round runs on $(_fm_sr_model "$model") ($why).}"
    fi
    fm_session_runner_set "$state" "$id" review_pending=0 "review_model=${why:+$model}" "review_why=$why"
    _fm_sr_relaunch "$state" "$data" "$meta" "$id" "$now" "$tip" "$note" review "$k$round" "$model" "" "$why" "$newspec"
    return 0
  fi

  # A run set going again by go-on has no open session to close.
  resumed=$(fm_session_runner_get "$state" "$id" go_on)
  if [ -z "$lines" ]; then
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" no-progress-file >/dev/null
    _fm_sr_stop "$state" "$data" "$id" "session $n stopped with no Done-when checklist in a committed $path on $branch" "$now"
    printf 'no-progress-file\n'
    return 0
  fi
  failing=$(_fm_sr_keys "$items" 0 | _fm_sr_csv)
  if [ -z "$failing" ]; then
    hist=
    [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
      || hist=$(fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" all-passing)
    passed=$(printf '%s\n' "$hist" | sed -n 's/^passed=//p')
    if [ "$phase" = build ] && [ -n "$newspec" ] && [ -n "$passed" ]; then
      _fm_sr_passed_record "$data" "$id" "$specfile" "$passed" "$(fm_session_runner_get "$state" "$id" base)" "$tip" "$n"
      _fm_sr_recheck_changed "$config" "$state" "$data" "$id" "$newspec" "$(printf '%s\n' "$passed" | tr ',' '\n' | awk 'NF { print $0 "\t1" }')"
    fi
    if [ "$phase" = review ]; then
      _fm_sr_stop "$state" "$data" "$id" "every item and review $round finding passes but session $n stopped without a fresh done line" "$now"
    else
      _fm_sr_stop "$state" "$data" "$id" "every Done-when item passes but session $n stopped without opening its PR" "$now"
    fi
    printf 'all-passing\n'
    return 0
  fi
  hist=
  [ "$(fm_session_runner_get "$state" "$id" open)" != 1 ] \
    || hist=$(fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" items-failing)
  passed=$(printf '%s\n' "$hist" | sed -n 's/^passed=//p')
  plan_lines=
  [ "$planned" != 1 ] || plan_lines=$(_fm_sr_progress_at "$wt" "$tip" "$path" | fm_session_runner_plan)
  if [ "$phase" = plan ]; then
    missing=$(_fm_sr_plan_missing "$items" "$plan_lines")
    if [ -z "$missing" ]; then
      phase=build
      fm_session_runner_set "$state" "$id" phase=build idle_streak=0
      _fm_sr_ledger "$state" phase "$id" build "$now"
    fi
  elif [ "$phase" = build ] && [ "$planned" = 1 ] && [ -n "$passed" ]; then
    # A check reads the words the session that passed the item was given.
    if [ "$specfile" != "$brief" ]; then
      _fm_sr_start_checks "$config" "$state" "$data" "$id" "$n" "$passed" "$(fm_session_runner_get "$state" "$id" base)" "$tip" "$specfile"
    else
      _fm_sr_start_checks "$config" "$state" "$data" "$id" "$n" "$passed" "$(fm_session_runner_get "$state" "$id" base)" "$tip"
    fi
    if [ "$snap" = 1 ]; then
      _fm_sr_passed_record "$data" "$id" "$specfile" "$passed" "$(fm_session_runner_get "$state" "$id" base)" "$tip" "$n"
      [ -z "$newspec" ] || _fm_sr_recheck_changed "$config" "$state" "$data" "$id" "$newspec" \
        "$(printf '%s\n' "$passed" | tr ',' '\n' | awk 'NF { print $0 "\t1" }')"
    fi
  fi
  _fm_sr_gaps_record "$data" "$id" "$now"
  _fm_sr_gaps_ticked "$data" "$id" "$wt" "$tip" "$now" "$path"
  stepped=$(fm_session_runner_get "$state" "$id" stepped)
  streak=$(fm_session_runner_get "$state" "$id" idle_streak)
  climb=$(fm_session_runner_get "$state" "$id" climb)
  empties=$(fm_session_runner_get "$state" "$id" empty_sessions)
  ecount=0
  [ -z "$empties" ] || ecount=$(printf '%s\n' "$empties" | tr ',' '\n' | grep -c .)
  # The step-up is due when the session just closed was the second empty one
  # and its item still fails; a token stop on that pass keeps it (due_step),
  # and go-on gives it. Only a step-up there is to give is promised.
  due=
  if [ "$climb" != 1 ] && [ "$phase" = build ] && [ "$planned" = 1 ] && [ "$ecount" = 2 ] && [ -z "$stepped" ] \
    && [ "${empties##*,}" = "$n" ]; then
    due=$(fm_session_runner_get "$state" "$id" item)
    [ -n "$due" ] || due=$(_fm_sr_first "$lines")
    case ",$failing," in *",$due,"*) ;; *) due= ;; esac
    [ -z "$due" ] || _fm_sr_up_for "$spec" "$(fm_session_runner_get "$state" "$id" start_model)" "$meta" >/dev/null || due=
  fi
  # A climb's review round keeps the session and hours caps, the hours counted
  # from go-on, less the time held since.
  if [ "$climb" = 1 ]; then
    limit=$(fm_session_runner_get "$state" "$id" max_sessions)
    [ -n "$limit" ] || limit=$FM_SR_MAX_SESSIONS
    hours=$(fm_session_runner_get "$state" "$id" max_hours)
    [ -n "$hours" ] || hours=$FM_SR_MAX_HOURS
    hfrom=$(fm_session_runner_get "$state" "$id" hours_from)
    [ -n "$hfrom" ] || hfrom=$(fm_session_runner_get "$state" "$id" first)
    held=$(fm_session_runner_get "$state" "$id" hours_held)
    case "$held" in '' | *[!0-9]*) held=0 ;; esac
    if [ "$n" -ge "$limit" ]; then
      _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "the $limit-session cap is reached with items $failing still failing"
      printf 'max-sessions\n'; return 0
    fi
    if [ $((now - hfrom - $(_fm_sr_blocked_secs "$state" "$id") + held)) -ge $((hours * 3600)) ]; then
      _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "the $hours-hour cap is reached with items $failing still failing"
      printf 'max-hours\n'; return 0
    fi
  fi
  tlimit=$(fm_session_runner_get "$state" "$id" max_tokens)
  [ -n "$tlimit" ] || tlimit=$FM_SR_MAX_TOKENS
  if [ "$(fm_session_runner_get "$state" "$id" tokens)" -ge "$tlimit" ]; then
    [ -n "$due" ] || due=$(fm_session_runner_get "$state" "$id" due_step)
    _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "the $tlimit-token cap is reached with items $failing still failing" "$due"
    printf 'max-tokens\n'; return 0
  fi

  # What the next session does, and on which model.
  model=
  why=
  gaps=
  gap_items=
  carried=$(fm_session_runner_get "$state" "$id" due_step)
  [ -z "$carried" ] || due=$carried
  note="Session-by-session build: session $n ended with items ${failing//,/, } still failing$(printf '%s\n' "$passed" | sed -n 's/^\(..*\)$/ (it passed \1)/p' | sed 's/,/, /g')."
  if [ "$phase" = plan ]; then
    if [ "$streak" -ge "$FM_SR_MAX_IDLE" ]; then
      _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "$FM_SR_MAX_IDLE sessions in a row ended without a complete plan; items $missing have no plan entry with a Test line"
      printf 'no-progress\n'; return 0
    fi
    next=plan
    model=$(_fm_sr_kv "$spec" plan)
    note="$note This is session $((n + 1)), a fresh session on the same branch with the same instructions. The plan in $path is not complete: items ${missing//,/, } have no plan entry with a Test line. Finish the plan only, commit it, and end your turn."
  else
    if [ "$phase" = review ]; then
      k=R
      [ "$(fm_session_runner_get "$state" "$id" fix_check)" != 1 ] || k=F
      next=$(_fm_sr_first "$lines" "$k$round.")
      [ -n "$next" ] || next=$(_fm_sr_first "$lines")
    else
      next=$(_fm_sr_first "$lines")
    fi
    effort=$(_fm_sr_effort "$(_fm_sr_kv "$spec" build)")
    if [ "$planned" = 1 ] && [ "$phase" = build ]; then
      start=$(fm_session_runner_get "$state" "$id" start_model)
      why=$(_fm_sr_item_model "$spec" "$plan_lines" "$meta" "$next" "$start") || {
        _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "$why" '' floor-unmet
        printf 'floor-unmet\n'; return 0
      }
      model=${why%%$'\t'*}
      why=${why#*$'\t'}
      case "$why" in
        *$'\t'*)
          [ -z "${why#*$'\t'}" ] || effort=${why#*$'\t'}
          why=${why%%$'\t'*}
          ;;
      esac
      [ -z "$model" ] || model=$(_fm_sr_with_effort "$model" "$effort")
    elif [ "$planned" = 1 ]; then
      model=$(fm_session_runner_get "$state" "$id" review_model)
      [ -n "$model" ] || model=$(_fm_sr_kv "$spec" build)
      why=$(fm_session_runner_get "$state" "$id" review_why)
    fi
    if [ "$climb" = 1 ]; then
      if [ "$streak" -ge "$FM_SR_MAX_IDLE" ]; then
        _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "$FM_SR_MAX_IDLE sessions in a row passed no new item; items $failing still failing"
        printf 'no-progress\n'; return 0
      fi
    elif [ "$ecount" -ge 3 ]; then
      # Every other stop above has been made first; this one names the sessions.
      third=$(printf '%s\n' "$empties" | cut -d, -f3)
      why="three sessions finished nothing: sessions $(printf '%s\n' "$empties" | sed 's/,/, /g; s/\(.*\), /\1 and /'); items $failing still failing"
      [ "$n" -le "$third" ] || why="$why; session $n was already running when the third closed, so it ran to its end first"
      _fm_sr_stop_architect "$config" "$state" "$data" "$meta" "$id" "$now" "$why"
      printf 'no-progress\n'; return 0
    fi
    if [ "$phase" != build ] || [ "$planned" != 1 ]; then
      [ -z "$carried" ] || _fm_sr_step_dropped "$state" "$data" "$id" "the step-up for item $carried was dropped: the run is not a planned build"
      due=
    fi
    if [ -n "$due" ]; then
      stuck=$due
      up=
      case ",$failing," in
        *",$stuck,"*) up=$(_fm_sr_up_for "$spec" "$start" "$meta") || up= ;;
      esac
      if [ -n "$up" ]; then
        [ -z "${up#*$'\t'}" ] || effort=${up#*$'\t'}
        up=${up%%$'\t'*}
        next=$stuck
        model=$(_fm_sr_with_effort "$up" "$effort")
        why="one model up, for item $stuck alone; if it passes nothing, the build stops"
        fm_session_runner_set "$state" "$id" "stepped=$stuck" due_step= step_note=
        _fm_sr_ledger "$state" step_up "$id" "$stuck" "$(_fm_sr_model "$(fm_meta_get "$meta" model)")" "$up" "$now"
        if [ -n "$carried" ]; then
          note="$note Item $stuck was due its step-up when the run stopped."
        else
          note="$note Two sessions of this build have passed nothing."
        fi
      elif [ -n "$carried" ]; then
        case ",$failing," in
          *",$stuck,"*) _fm_sr_step_dropped "$state" "$data" "$id" "the step-up for item $stuck was dropped: the spec's models name none above $(fm_meta_get "$meta" model)" ;;
          *) _fm_sr_step_dropped "$state" "$data" "$id" "the step-up for item $stuck was dropped: it passed before the next session started" ;;
        esac
      fi
    fi
    name=$(_fm_sr_name "$lines" "$next")
    note="$note This is session $((n + 1)), a fresh session on the same branch with the same instructions."
    # Every gap not yet recorded as fixed goes to this next session, fixed
    # first; the launch lists them from the standing record.
    gaps=$(_fm_sr_gap_rows "$data" "$id")
    gap_items=$(printf '%s\n' "$gaps" | cut -f1 | grep . | LC_ALL=C sort -u | _fm_sr_csv)
    if [ -n "$gaps" ]; then
      note="$note First fix the open quick-check gaps these instructions list ($(printf '%s\n' "$gaps" | cut -f3 | paste -sd, - | sed 's/,/, /g'), in items ${gap_items//,/, }, which had passed), and tick each in $path under a \`## Quick-check gaps\` heading."
    fi
    if [ "$phase" = review ]; then
      if [ "$k" = F ]; then
        note="$note Go on fixing what review round $round's fix check found from $next, as $data/$id/fix-check-$(fm_fix_check_get "$state" "$id" fails).md lists it.${why:+ This round runs on $(_fm_sr_model "$model") ($why).}"
      else
        note="$note Go on fixing review round $round's findings from $next, as $data/$id/review-$round.md lists them.${why:+ This round runs on $(_fm_sr_model "$model") ($why).}"
      fi
    elif [ "$planned" = 1 ]; then
      note="$note Build item $next${name:+ ($name)} and nothing else${model:+, on $(_fm_sr_model "$model")}${why:+ ($why)}: when it passes its check, update $path, commit, and end your turn."
    else
      note="$note Read the spec and the committed $path, then take the next item that is not passing."
    fi
  fi
  if [ -n "$resumed" ]; then
    note="The run stopped after session $n ($(fm_session_runner_get "$state" "$id" resumed_why)), and its architect said to go on. $note"
  fi
  pw=$(fm_session_runner_get "$state" "$id" pause_words)
  if [ -n "$pw" ] && [ "$phase" != review ]; then
    note="$note Session $n ended with this pause, which the runner closed: \"$pw\". If those words name something not done yet, end your turn with a paused line that says what it is on, with its [on=…] tag."
  fi
  mwhy=
  # A planned build records why each build session had its model.
  if [ "$phase" = review ] || { [ "$phase" = build ] && [ "$planned" = 1 ]; }; then mwhy=$why; fi
  out=$(_fm_sr_relaunch "$state" "$data" "$meta" "$id" "$now" "$tip" "$note" "$phase" "$next" "$model" "$gap_items" "$mwhy" "$newspec")
  printf '%s\n' "$out"
}

# --- review rounds -------------------------------------------------------------

# _fm_sr_findings_parse <round> <file>: a findings file's findings, one
# "<c>\t<text>" line each (c: 1 critical, 2 partial, 3 both, 0 neither).
# One "- " line per finding; indented lines continue the finding above. The
# leading labels are read in any order and case (`partial: critical:`,
# `[partial] [critical]`), so a partly done critical fix stays critical. In
# round one `partial:` is kept as text.
_fm_sr_findings_parse() {
  awk -v round="$1" '
    function flush() { if (t != "") print c "\t" t; t = ""; c = 0 }
    /^[-*][[:space:]]+/ { flush(); t = $0; sub(/^[-*][[:space:]]+/, "", t)
      cr = 0; pa = 0
      while (1) {
        l = tolower(t)
        if (l ~ /^\[critical\]/ || l ~ /^critical:/) cr = 1
        else if (l ~ /^\[partial\]/ || l ~ /^partial:/) pa = 1
        else break
        sub(/^(\[[A-Za-z]*\]|[A-Za-z]*:)[[:space:]]*/, "", t)
      }
      if (pa && round == 1) { t = "partial: " t; pa = 0 }
      c = cr + 2 * pa
      next }
    /^[[:space:]]+[^[:space:]]/ && t != "" { x = $0; sub(/^[[:space:]]+/, "", x); t = t " " x; next }
    { flush() }
    END { flush() }' "$2"
}

# _fm_sr_listed_counts <counts-json> <attempt>: the counts of a review's
# findings record, with `listed`, the sums of the findings that review's own
# file brought (FM_SR_LISTED_ROWS), when it brought one.
_fm_sr_listed_counts() {
  local rows
  printf '%s\n' "${FM_SR_LISTED_ROWS:-}" | awk -F '\t' -v a="$2" '$1 == a { f = 1 } END { exit !f }' || { printf '%s\n' "$1"; return 0; }
  rows=$(printf '%s\n' "${FM_SR_LISTED_ROWS:-}" | awk -F '\t' -v a="$2" '$1 == a && $2 != "" { print $2 }')
  jq -c --arg l "$rows" '. + {listed: ($l | split("\n") | map(select(. != "")))}' <<< "$1"
}

# _fm_sr_file_bugs <data> <meta> <id> <round> <bugs> <spec> <area> <brief>:
# file each finding of <bugs> (one per line) not yet filed as a `bug` issue on
# the spec's tracker, recording each in data/<id>/review-<round>-filed.tsv so a
# retry skips it. Fails naming why.
_fm_sr_file_bugs() {
  local data=$1 meta=$2 id=$3 round=$4 bugs=$5 spec=$6 area=$7 brief=$8
  local repo pr num ledger text filed title body out url
  [ -n "$spec" ] || [ -z "$brief" ] || spec=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | grep -o 'https://github\.com/[^/ ]*/[^/ ]*/issues/[0-9]*' | head -n 1)
  # Else the spec the task record names (bin/fm-spawn.sh --spec).
  [ -n "$spec" ] || spec=$(fm_meta_get "$meta" spec | sed -n 's|^\([^/#]*/[^/#]*\)#\([0-9][0-9]*\)$|https://github.com/\1/issues/\2|p')
  [ -n "$area" ] || [ -z "$brief" ] || area=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^area:' | sed 's/^[Aa]rea:[[:space:]]*//')
  case "$spec" in
    https://github.com/*/*/issues/[0-9]*) ;;
    *) echo "error: round 2 must file its non-critical findings as bug issues on the spec's tracker, and no spec link was found (pass --spec <issue URL>, carry a 'Spec: <issue URL>' line in the brief, or spawn the task with --spec); nothing changed" >&2; return 1 ;;
  esac
  repo=$(printf '%s\n' "$spec" | sed 's#https://github.com/\([^/]*/[^/]*\)/issues/.*#\1#')
  pr=$(fm_meta_get "$meta" pr)
  num=${spec##*/}
  ledger="$data/$id/review-$round-filed.tsv"
  mkdir -p "$data/$id"
  touch "$ledger"
  while IFS= read -r text; do
    [ -n "$text" ] || continue
    filed=$(T=$text awk -F '\t' '$1 == ENVIRON["T"] { print $2; exit }' "$ledger")
    [ -z "$filed" ] || continue
    title=$(printf '%s' "$text" | cut -c1-90)
    body="Found by review round 2 of #$num ($spec) and left unfixed before merge: review rounds stop at two, and this finding is neither critical nor one of round one's fixes left partly done.

$text
${area:+
Area: $area}
Spec: $spec${pr:+
PR: $pr}"
    out=$("${FM_SESSION_RUNNER_GH:-gh-axi}" issue create -R "$repo" --title "$title" --body "$body" --label bug 2>&1) || {
      echo "error: filing a bug issue on $repo failed: $out; the issues filed so far are in $ledger, and a retry skips them" >&2
      return 1
    }
    url=$(printf '%s\n' "$out" | grep -o 'https://github\.com/[^ ]*/issues/[0-9]*' | head -n 1)
    printf '%s\t%s\n' "$text" "${url:-filed}" >> "$ledger"
  done <<< "$bugs"
}

# _fm_sr_review_clean <file> [reviews]: a handover with no findings is a clean
# round only when it says so in words, so an empty or cut-short file is not
# one: <file> says `No findings.` (or is empty when reviews bring their own
# files) and so does each named review's own file. Prints why not and fails.
_fm_sr_review_clean() {
  local file=$1 reviews=${2:-} r own=0 f
  _fm_sr_says_none() { tr '[:upper:]\n' '[:lower:] ' < "$1" | grep -Eqx '[[:space:]]*no findings\.?[[:space:]]*'; }
  while IFS= read -r r; do
    case "$r" in *=*) own=1; f=${r#*=}
      _fm_sr_says_none "$f" || { echo "error: $f, review ${r%%=*}'s findings, lists no findings (one '- ' line each, or the words 'No findings.' for a clean review)" >&2; return 1; } ;;
    esac
  done <<< "$reviews"
  [ "$own" = 1 ] && [ ! -s "$file" ] && return 0
  _fm_sr_says_none "$file" || { echo "error: $file lists no findings (one '- ' line each, or the words 'No findings.' for a clean round)" >&2; return 1; }
}

# _fm_sr_findings_merge <round> <file> [reviews]: the one list of a handover:
# <file>'s findings, then each named review's own file (lines
# "<attempt>=<file>" in [reviews]), a text two of them share listed once with
# both labels. Prints the "<c>\t<text>" lines; with FM_SR_LISTED set to a file,
# writes "<attempt>\t<sha256 of the text>" there for each review's own findings.
_fm_sr_findings_merge() {
  local round=$1 file=$2 reviews=${3:-} r all
  all=$(_fm_sr_findings_parse "$round" "$file")
  while IFS= read -r r; do
    case "$r" in *=*) ;; *) continue ;; esac
    local own t c
    own=$(_fm_sr_findings_parse "$round" "${r#*=}")
    all="$all"$'\n'"$own"
    if [ -n "${FM_SR_LISTED:-}" ]; then
      printf '%s\t\n' "${r%%=*}" >> "$FM_SR_LISTED"
      while IFS=$'\t' read -r c t; do
        [ -n "$c" ] || continue
        printf '%s\t%s\n' "${r%%=*}" "$(printf '%s' "$t" | _fm_rp_sha256)" >> "$FM_SR_LISTED"
      done <<< "$own"
    fi
  done <<< "$reviews"
  printf '%s\n' "$all" | awk -F '\t' 'NF >= 2 { t = $0; sub(/^[^\t]*\t/, "", t)
      if (!(t in c)) { order[++n] = t; c[t] = 0 }
      c[t] = or_(c[t], $1) }
    function or_(a, b,   r, bit) { r = 0; for (bit = 1; bit <= 2; bit *= 2) if (int(a / bit) % 2 || int(b / bit) % 2) r += bit; return r }
    END { for (i = 1; i <= n; i++) print c[order[i]] "\t" order[i] }'
}


# _fm_sr_review_settle <state> <data> <id> <now>: every review of the build
# whose findings proof is recorded gets its ledger review.findings (written
# once per attempt; bin/fm-fleet-ledger.sh skips one it holds) and loses its
# link:<attempt> hold. The handover calls it after it records findings and
# again at its start, so a handover cut between the two is settled by the
# next one. Fails naming a hold it could not lift.
_fm_sr_review_settle() {
  local state=$1 data=$2 id=$3 now=$4 f body attempt
  for f in "$data/$id"/findings-*; do
    [ -f "$f" ] || continue
    fm_proof_read "$f" || continue
    body=$FM_PROOF_BODY
    [ "$(_fm_rp_get "$body" .type)" = review ] || continue
    attempt=$(_fm_rp_get "$body" .attempt)
    [ "$attempt" = "${f##*/findings-}" ] || continue
    _fm_sr_ledger "$state" review_findings "$id" "$(_fm_rp_get "$body" .round)" "$(_fm_rp_get "$body" .to_fix)" \
      "$(_fm_rp_get "$body" .filed)" "$(_fm_rp_get "$body" .partial)" "$now" \
      --attempt "$attempt" --kind review --head "$(_fm_rp_get "$body" .head)" --link proven
    fm_review_hold_lift "$state" "$id" "link:$attempt" || {
      echo "error: review $attempt's findings are recorded, but its hold on $id could not be lifted; run this handover again" >&2
      return 1
    }
  done
  return 0
}

# WIDENING (_fm_sr_review_widen). A review of the pull request linked after its
# last review round was handed over (its link's round is one past the last)
# cannot open another round, and must not stay unhanded, since that keeps the
# fix check and the merge waiting for ever. Named with --review, every such
# review is handed over together into that last round: its findings continue
# the round's numbering (R<round>.<k>) in data/<id>/widen-<round>-<n>.md,
# written once and never edited; in round two only its critical and partial
# findings are fixed and the rest filed as `bug` issues, as the round's own
# were. A critical one asks the fix check again: a passed check becomes due,
# and a round that asked for none asks for one from the branch tip now. Each
# review gets its findings record and ledger record, its hold lifted, and the
# builder gets the widening once in its instruction inbox. The fix check and
# the merge check read the round's critical findings with its widenings
# (bin/fm-review-proof-lib.sh fm_review_round_critical); the version before
# reads only review-<round>.md.
_fm_sr_review_widen() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 file=$6 spec=$7 area=$8 now=$9 reviews=${10} last=${11} next=${12} brief=${13} path=${14}
  local out findings k=0 n=1 crit text label fix='' bugs='' critical=0 f wfile tmp lp attempt counts handed='' wt tip sent listed
  if ! out=$(fm_review_round_named "$data" "$id" "$next" "$(printf '%s' "$reviews" | sed 's/=.*//')"); then
    printf 'error: %s; no findings were handed over\n' "$out" >&2
    return 1
  fi
  listed=$(mktemp "${TMPDIR:-/tmp}/fm-sr-listed.XXXXXX") || { echo "error: no temporary file for the findings" >&2; return 1; }
  findings=$(FM_SR_LISTED=$listed _fm_sr_findings_merge "$last" "$file" "$reviews")
  FM_SR_LISTED_ROWS=$(cat "$listed" 2>/dev/null)
  rm -f "$listed"
  [ -n "$findings" ] || _fm_sr_review_clean "$file" "$reviews" || return 1
  k=$(cat "$data/$id/review-$last.md" "$data/$id/widen-$last"-*.md 2>/dev/null | grep -c "^- \[ \] R$last\.[0-9][0-9]*\. ")
  for f in "$data/$id/widen-$last"-*.md; do [ ! -f "$f" ] || n=$((n + 1)); done
  while IFS=$'\t' read -r crit text; do
    [ -n "$crit" ] || continue
    if [ "$last" = 1 ] || [ "$crit" != 0 ]; then
      k=$((k + 1))
      label=
      if [ "$crit" = 1 ] || [ "$crit" = 3 ]; then critical=$((critical + 1)); label='critical: '; fi
      [ "$crit" != 2 ] && [ "$crit" != 3 ] || label="${label}partial: "
      fix="$fix- [ ] R$last.$k. $label$text"$'\n'
    else
      bugs="$bugs$text"$'\n'
    fi
  done <<< "$findings"
  if [ -n "$bugs" ]; then
    _fm_sr_file_bugs "$data" "$meta" "$id" "$last" "$bugs" "$spec" "$area" "$brief" || return 1
  fi
  wfile=$data/$id/widen-$last-$n.md
  tmp=$data/$id/.widen-$last-$n.md.tmp.$$
  {
    printf '# Review round %s of %s, widened by review %s\n\n' "$last" "$id" "$(printf '%s' "$reviews" | sed 's/=.*//' | paste -sd ',' - | sed 's/,/, /g')"
    if [ -n "$fix" ]; then
      # shellcheck disable=SC2016 # the backticks are literal Markdown
      printf 'Fix these too, as %s lines under `## Review round %s`:\n\n%s' "$path" "$last" "$fix"
    else
      printf 'Nothing more to fix before merge.\n'
    fi
    if [ -n "$bugs" ]; then
      printf '\nFiled as bug issues instead of fixed:\n\n'
      printf '%s' "$bugs" | while IFS= read -r text; do
        T=$text awk -F '\t' '$1 == ENVIRON["T"] { print "- Filed: " $2 " " $1; exit }' "$data/$id/review-$last-filed.tsv"
      done
    fi
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "error: $wfile could not be written; nothing was handed over" >&2; return 1; }
  if ! fm_proof_publish_raw "$data/$id" "widen-$last-$n.md" "$tmp"; then
    rm -f "$tmp"
    echo "error: $FM_PROOF_WHY; nothing was handed over" >&2
    return 1
  fi
  rm -f "$tmp"
  if [ "$critical" -gt 0 ]; then
    if [ "$(fm_fix_check_get "$state" "$id" required)" = 1 ]; then
      fm_fix_check_set "$state" "$id" state=due pass_head= started= pid= attempt= reason= \
        || { echo "error: $wfile is written, but the fix check could not be asked again; run this handover again" >&2; return 1; }
    else
      wt=$(fm_meta_get "$meta" worktree)
      tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$(fm_meta_get "$meta" branch)^{commit}" 2>/dev/null)
      fm_fix_check_require "$state" "$id" "$tip" "$last" \
        || { echo "error: $wfile is written, but the fix check could not be asked for; run this handover again" >&2; return 1; }
    fi
  fi
  counts=$(jq -cn --arg k "$(printf '%s' "$fix" | grep -c .)" --arg f "$(printf '%s' "$bugs" | grep -c .)" --arg w "widen-$last-$n.md" \
    '{to_fix: ($k | tonumber), filed: ($f | tonumber), partial: 0, widened: $w}')
  while IFS= read -r lp; do
    [ -n "$lp" ] || continue
    attempt=$(fm_review_findings_publish "$data" "$lp" "$(_fm_sr_listed_counts "$counts" "${lp##*/link-}")") || {
      echo "error: the findings of review ${lp##*/link-} could not be recorded: $FM_PROOF_WHY; run this handover again" >&2
      return 1
    }
    handed="$handed$attempt"$'\n'
  done < <(fm_review_links_open "$data" "$id" "$next")
  _fm_sr_review_settle "$state" "$data" "$id" "$now" || return 1
  if sent=$(fm_task_inbox_write_idempotent "$state" "$id" "$(cat "$wfile")" 2>/dev/null) && [ -n "$sent" ]; then
    sent="sent to its worker's instruction inbox ($sent)"
  else
    fm_wake_append check "session-runner:$id:widen-$last-$n" \
      "check: session-runner $id: review round $last's widening could not be put in its worker's instruction inbox; send $wfile to it with bin/fm-send.sh" 2>/dev/null || true
    sent="not put in its worker's instruction inbox, so send it (bin/fm-send.sh)"
  fi
  printf 'round %s widened: %s more finding(s) to fix, %s critical, %s; %s filed as bug issues; see %s%s\n' "$last" \
    "$(printf '%s' "$fix" | grep -c .)" "$critical" "$sent" "$(printf '%s' "$bugs" | grep -c .)" "$wfile" \
    "$([ "$critical" = 0 ] || printf '; the fix check is due again and judges them with the round'"'"'s own (bin/fm-session-runner.sh fix-check %s)' "$id")"
}

# ONE ROUND RECORD PER HANDOVER. Every check and refusal comes before the
# first write, so a refused handover changes nothing; a build with no pull
# request address (its record's pr=, else the address on its done line) is
# refused there too. The writes, in order:
#   H1  the hold round:<n> in state/<id>.fix-check (bin/fm-review-proof-lib.sh
#       "HOLDS"), which the version before refuses;
#   H2  the open session's close, once per session id (fm_session_runner_close:
#       a recorded close is not added again, a different one is refused), and
#       the run's outcome=finished; the review noted for the spec's level;
#   H3  recovered review links and settled reviews; the quick-check gaps
#       recorded into the standing record (none is resolved here);
#   H4  round two's other findings filed as bug issues, each receipt in
#       review-<n>-filed.tsv, which a rerun skips;
#   H5  the checklist data/<id>/review-<n>.md, main's format, written once
#       (same bytes again goes on, other bytes refuse);
#   H6  one findings-<attempt> per review of the round, each head from its
#       own link; H7 their ledger records, once each;
#   H8  the one list in a non-run builder's instruction inbox, once;
#   H9  the run record's round, phase and outcome, and its report;
#   H10 the round record data/<id>/round-<n> (bin/fm-review-proof-lib.sh
#       "ONE ROUND RECORD PER HANDOVER"), published once;
#   H11 the last write (_fm_sr_review_last), from round-<n> only, once it
#       reads clean: its gaps mirrored as resolved, round one's check dropped
#       in round two, the fix check it asks for written under the hold, and
#       the hold lifted.
# A write that fails or blocks leaves the hold, publishes no round and fails
# naming it. A rerun finds the hold and resumes round <n>; when round-<n> is
# already published it only checks it and makes the last write.
# fm_session_runner_review <config> <state> <data> <meta> <id> <findings-file> <spec-url> <area> <now> [reviews]
# hands one review round's findings to a run. [reviews] is the review attempts
# named with --review, one per line: when given, they must be every review of
# this round linked and not yet handed over, so the builder gets one
# consolidated list; a review of a round already handed over is refused. Prints what it did; returns 1
# with the reason when the round cannot be taken, having changed nothing but
# finishing a run whose done line the passes had not yet read.
# A spec build that is not run session by session (its brief carries the spec
# build section and it has no run record), and any ship task with a recorded
# pull request, gets the same round: the checklist
# file, round two's bug issues, and the round's fleet ledger record. Nothing
# starts a session for it, so firstmate sends the checklist to its worker, and
# its round number is one more than its data/<id>/review-<n>.md files.
fm_session_runner_review() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 file=$6 spec=$7 area=$8 now=$9 reviews=${10:-}
  local brief round findings gaps gap_rows entry wt crit k=0 partial=0 critical=0 fix='' bugs='' text repo num filed ledger out url title body pr mark
  local since='' run=1 f fixcheck='' path level=standard levelspec last=2 unmet=0 unchecked='' label
  path=$(fm_session_runner_notes_path "$data" "$id") || {
    printf 'error: %s has an invalid progress notes binding in its original brief\n' "$id" >&2
    return 1
  }
  FM_SR_CONFIG=$config
  brief=$(fm_session_runner_brief "$data" "$id") || brief=
  # A build without a session plan gets the same round once it has a
  # recorded pull request, so its reviews are linked and handed over too
  # (bin/fm-review-proof-lib.sh).
  if [ ! -f "$(_fm_sr_rec "$state" "$id")" ]; then
    run=0
    if { [ -z "$brief" ] || ! grep -qxF "$FM_SESSION_RUNNER_SPEC_LINE" "$brief" 2>/dev/null; } \
      && { [ "$(fm_meta_get "$meta" kind)" != ship ] || [ -z "$(fm_meta_get "$meta" pr)" ]; }; then
      echo "error: $id is neither a session-by-session build nor a ship task with a recorded pull request" >&2
      return 1
    fi
  fi
  fm_session_runner_config "$config" || true
  # A climb finishes only through its own check that a scored version is
  # pushed and is its pull request's head, a review round's fixes included.
  if [ "$(fm_session_runner_get "$state" "$id" climb)" = 1 ] && [ "$(fm_session_runner_get "$state" "$id" outcome)" != finished ]; then
    echo "error: $id is a climb whose latest version has not been scored and delivered, so a review round cannot start" >&2
    return 1
  fi
  # ONE ROUND RECORD PER HANDOVER (see the header of fm_session_runner_review):
  # a handover a cut left behind holds round:<n>, and the next one resumes
  # that round instead of opening another.
  local resume finishing=0
  resume=$(_fm_sr_round_held "$state" "$id")
  if [ -n "$resume" ]; then
    round=$resume
    # A cut before the close leaves the session open: the resumed handover
    # closes it (once per session id) and repeats the run's later sets.
    [ "$run" = 0 ] || [ "$(fm_session_runner_get "$state" "$id" outcome)" = finished ] || finishing=1
  elif [ "$run" = 0 ]; then
    if ! _fm_sr_done "$state" "$meta" "$id"; then
      echo "error: $id has not finished its build (no done line or recorded PR yet), so a review round cannot start" >&2
      return 1
    fi
  elif [ "$(fm_session_runner_get "$state" "$id" outcome)" != finished ]; then
    [ "$(fm_session_runner_get "$state" "$id" phase)" != review ] || since=$(fm_session_runner_get "$state" "$id" round_mark)
    if ! _fm_sr_done "$state" "$meta" "$id" "$since"; then
      echo "error: $id has not finished its build or its last review round (no done line yet), so a review round cannot start" >&2
      return 1
    fi
    finishing=1
  fi
  # No pull request address, no handover: nothing is written without one.
  pr=$(_fm_sr_pr_address "$state" "$meta" "$id")
  [ -n "$pr" ] || { echo "error: $id has no recorded pull request address (no pr= in its record and none on its done line), so no review round is handed over; nothing changed" >&2; return 1; }
  if [ -z "$resume" ] && [ "$run" = 1 ]; then
    round=$(( $(fm_session_runner_get "$state" "$id" round) + 1 ))
  elif [ -z "$resume" ]; then
    round=1
    for f in "$data/$id"/review-[0-9]*.md; do
      [ ! -f "$f" ] || round=$((round + 1))
    done
  fi
  # The spec's review level sets the last round (bin/fm-moves.sh owns it).
  levelspec=$(fm_meta_get "$meta" spec)
  [ -n "$levelspec" ] || levelspec=$spec
  [ -n "$levelspec" ] || [ -z "$brief" ] || levelspec=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | grep -o 'https://github\.com/[^/ ]*/[^/ ]*/issues/[0-9]*' | head -n 1)
  levelspec=$(printf '%s\n' "$levelspec" | sed 's|^https://github\.com/\([^/]*/[^/]*\)/issues/\([0-9][0-9]*\).*$|\1#\2|')
  if [[ $levelspec =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\#[0-9]+$ ]]; then
    level=$(FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data "$FM_SR_BIN/fm-moves.sh" level "$levelspec") || {
      echo "error: the review level of $levelspec could not be read (reason above), so a review round cannot start" >&2
      return 1
    }
  else
    levelspec=
  fi
  [ "$level" != light ] || last=1
  # WIDENING: a review of the pull request that ran after its last round was
  # handed over joins that round instead of opening another.
  if [ -z "$resume" ] && [ "$round" -gt "$last" ] && [ -n "$reviews" ]; then
    if [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
      echo "error: $id stopped after its second failed fix check; it needs a decision, not another review round" >&2
      return 1
    fi
    _fm_sr_review_widen "$config" "$state" "$data" "$meta" "$id" "$file" "$spec" "$area" "$now" "$reviews" "$last" "$round" "$brief" "$path"
    return $?
  fi
  if [ "$round" -gt "$last" ]; then
    if [ "$last" = 1 ]; then
      echo "error: $levelspec is at the light review level, which has one review round; file what remains as bug issues, or have its level raised for a second round" >&2
    else
      echo "error: $id has had its two review rounds; file what remains as bug issues instead of a third round" >&2
    fi
    return 1
  fi
  if [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
    echo "error: $id stopped after its second failed fix check; it needs a decision, not another review round" >&2
    return 1
  fi
  # A round already published is never rebuilt: the rerun verifies it and does
  # only the last write.
  if [ -e "$data/$id/round-$round" ]; then
    _fm_sr_review_last "$config" "$state" "$data" "$meta" "$id" "$round" "$last" "$run"
    return $?
  fi
  # One consolidated list: the reviews named must be every open review of the
  # round (bin/fm-review-proof-lib.sh fm_review_round_named). Checked before
  # the hold, so a refusal changes nothing; an unlinked review this build
  # could recover is not open yet, so naming it is refused until a handover
  # without --review recovers it.
  # A resumed round was named by the handover the cut stopped, whose reviews
  # may already be handed over; its checklist, written once, refuses other
  # findings.
  if [ -z "$resume" ] && [ -n "$reviews" ] && ! out=$(fm_review_round_named "$data" "$id" "$round" "$(printf '%s' "$reviews" | sed 's/=.*//')"); then
    printf 'error: %s; no findings were handed over\n' "$out" >&2
    return 1
  fi
  # H1, the first write: the hold the version before refuses (required=1,
  # state=error), kept until the round record is published and checked.
  fm_review_hold "$state" "$id" "round:$round" "handover of review round $round under way; rerun bin/fm-session-runner.sh review $id to finish it" || {
    echo "error: the hold on $id for review round $round could not be written; nothing was handed over" >&2
    return 1
  }
  # H2, the session close, once per session id, and the run finished.
  if [ "$finishing" = 1 ]; then
    if [ "$(fm_session_runner_get "$state" "$id" open)" = 1 ]; then
      FM_SR_CLOSE_ONCE=1 fm_session_runner_close "$state" "$data" "$meta" "$id" "$now" pr >/dev/null || {
        echo "error: $FM_SR_CLOSE_WHY; the handover of review round $round is held, and nothing was published" >&2
        return 1
      }
    fi
    fm_session_runner_set "$state" "$id" outcome=finished reason= review_pending=0
  fi
  # The review is noted as started for the spec's level (bin/fm-moves.sh).
  if [ -n "$levelspec" ]; then
    FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config FM_DATA_OVERRIDE=$data "$FM_SR_BIN/fm-moves.sh" level "$levelspec" --review >/dev/null || {
      echo "error: the review of $levelspec could not be noted for its level (reason above); the handover of review round $round is held, rerun it" >&2
      return 1
    }
  fi
  # An unlinked review that now proves to be of this build, and of no other,
  # is recovered into it before its findings are handed over, and a review a
  # cut handover left with its findings recorded but not settled gets its
  # ledger record and loses its hold now.
  fm_review_recover "$state" "$data" "$id" >/dev/null || true
  _fm_sr_review_settle "$state" "$data" "$id" "$now" || return 1
  # Findings: one "- " line each (_fm_sr_findings_parse), the named reviews'
  # own files after the handover's file.
  local listed
  listed=$(mktemp "${TMPDIR:-/tmp}/fm-sr-listed.XXXXXX") || { echo "error: no temporary file for the findings" >&2; return 1; }
  findings=$(FM_SR_LISTED=$listed _fm_sr_findings_merge "$round" "$file" "$reviews")
  FM_SR_LISTED_ROWS=$(cat "$listed" 2>/dev/null)
  rm -f "$listed"
  # Every gap still open joins the round as a finding.
  _fm_sr_gaps_record "$data" "$id" "$now" || {
    echo "error: the quick-check gaps of $id could not be recorded; the handover of review round $round is held, rerun it" >&2
    return 1
  }
  wt=$(fm_meta_get "$meta" worktree)
  _fm_sr_gaps_ticked "$data" "$id" "$wt" \
    "$(git -C "$wt" rev-parse --verify -q "refs/heads/$(fm_meta_get "$meta" branch)^{commit}" 2>/dev/null)" "$now" "$path"
  gap_rows=$(_fm_sr_gap_rows "$data" "$id")
  gaps=
  [ -z "$gap_rows" ] || gaps=$(printf '%s\n' "$gap_rows" | awk -F '\t' '{ print "0\tQuick check, item " $1 ": " $2 }')
  findings=$(printf '%s\n%s\n' "$findings" "$gaps" | grep .)
  # A clean round says so in words, so an empty or cut-short file is not one.
  [ -n "$findings" ] || _fm_sr_review_clean "$file" "$reviews" || return 1
  # A fix of round one's critical findings found only partly done is critical
  # again, so its last correction gets the fresh check too. Which finding a
  # partial line is about is the reviewer's prose, so any of them counts. It is
  # written as a critical line, which is what either version's check looks for.
  # Only in a home that can run the check: no third round could clear it.
  if [ "$round" = 2 ] && [ -n "$(fm_fix_check_findings "$data" "$id" 1)" ]; then
    unchecked=$(fm_fix_check_reviewer "$config" "$meta") && unmet=1
  fi
  while IFS=$'\t' read -r crit text; do
    [ -n "$crit" ] || continue
    label=
    if [ "$round" = 1 ] || [ "$crit" != 0 ]; then
      k=$((k + 1))
      if [ "$crit" = 1 ] || [ "$crit" = 3 ] || { [ "$crit" = 2 ] && [ "$unmet" = 1 ]; }; then
        critical=$((critical + 1))
        label='critical: '
      fi
      if [ "$crit" = 2 ] || [ "$crit" = 3 ]; then
        partial=$((partial + 1))
        label="${label}partial: "
      fi
      fix="$fix- [ ] R$round.$k. $label$text"$'\n'
    else
      bugs="$bugs$text"$'\n'
    fi
  done <<< "$findings"
  if [ -n "$bugs" ]; then
    _fm_sr_file_bugs "$data" "$meta" "$id" "$round" "$bugs" "$spec" "$area" "$brief" || return 1
  fi
  # H5, the checklist, main's format, written once: a rerun that builds the
  # same bytes goes on, other bytes stop the handover naming both sums.
  local list_tmp=$data/$id/.review-$round.md.tmp.$$
  {
    printf '# Review round %s of %s\n\n' "$round" "$id"
    if [ -n "$fix" ]; then
      # shellcheck disable=SC2016 # the backticks are literal Markdown
      printf 'Fix these%s, as %s lines under `## Review round %s`:\n\n%s' "$( [ "$run" = 0 ] || printf ' in a fresh session')" "$path" "$round" "$fix"
      [ "$partial" = 0 ] || [ "$run" = 0 ] || printf "\n%s of these are round one's fixes only partly done (partial:), so the fix session runs one model up when the spec names one.\n" "$partial"
    else
      printf 'Nothing to fix before merge in this round.\n'
    fi
    if [ -n "$bugs" ]; then
      printf '\nFiled as bug issues instead of fixed (round 2 fixes only critical findings and partly done round-one fixes):\n\n'
      awk -F '\t' '{ print "- Filed: " $2 " " $1 }' "$data/$id/review-$round-filed.tsv"
    fi
  } > "$list_tmp" 2>/dev/null || { rm -f "$list_tmp"; echo "error: data/$id/review-$round.md could not be written; the handover of review round $round is held, rerun it" >&2; return 1; }
  if ! fm_proof_publish_raw "$data/$id" "review-$round.md" "$list_tmp"; then
    rm -f "$list_tmp"
    echo "error: $FM_PROOF_WHY; the handover of review round $round is held, and nothing more was written" >&2
    return 1
  fi
  rm -f "$list_tmp"
  # Critical fixes are checked before the pull request merges
  # (bin/fm-fix-check-lib.sh). Round two has itself looked again at round one's
  # fixes, so it replaces their check. Where a round two may still come, round
  # one's check is asked for only in a home that can run it; elsewhere nothing
  # but a second round could clear the merge. What is asked for is decided
  # here and written by the last write, from the round record.
  local require=null tip
  tip=$(git -C "$wt" rev-parse --verify -q "refs/heads/$(fm_meta_get "$meta" branch)^{commit}" 2>/dev/null) || tip=
  if [ "$critical" -gt 0 ] && [ "$round" != "$last" ] && ! out=$(fm_fix_check_reviewer "$config" "$meta"); then
    fixcheck="; this home has no reviewer for a fix check ($out), so nothing but a second round looks at its $critical critical fix(es) before the pull request merges"
  elif [ "$critical" -gt 0 ]; then
    require=$(jq -cn --arg b "$tip" --arg r "$round" --arg h "$([ "$round" = "$last" ] || printf 1)" '{base: $b, round: ($r | tonumber), by_hand: $h}')
    if [ "$round" != "$last" ]; then
      fixcheck="; its $critical critical fix(es) need a second round, or a fix check (bin/fm-session-runner.sh fix-check $id), before the pull request merges"
    elif [ "$run" = 1 ] && [ "$(fm_session_runner_get "$state" "$id" climb)" = 1 ]; then
      fixcheck="; its $critical critical fix(es) need a fix check before the pull request merges: once the climb has rescored and delivered them, run bin/fm-session-runner.sh fix-check $id"
    elif [ "$run" = 1 ]; then
      fixcheck="; its $critical critical fix(es) get a fix check when the session reports done, before the run finishes"
    else
      fixcheck="; its $critical critical fix(es) need a fix check before the pull request merges: once the worker reports done, run bin/fm-session-runner.sh fix-check $id"
    fi
  fi
  [ "$partial" = 0 ] || [ -z "$unchecked" ] \
    || fixcheck="$fixcheck; this home has no reviewer for a fix check ($unchecked), so none is asked for on its $partial partly done fix(es) before the pull request merges"
  # H6 and H7: one findings proof per linked review of this round, each head
  # copied from that review's own link (bin/fm-review-proof-lib.sh), then its
  # ledger record once and its hold lifted. A round with no linked review keeps
  # one ledger record, also written once.
  local proofs lp attempt counts handed='' nbugs
  nbugs=$(printf '%s' "$bugs" | grep -c .)
  proofs=$(fm_review_links_open "$data" "$id" "$round")
  counts=$(jq -cn --arg k "$k" --arg f "$nbugs" --arg p "$partial" \
    '{to_fix: ($k | tonumber), filed: ($f | tonumber), partial: ($p | tonumber)}')
  while IFS= read -r lp; do
    [ -n "$lp" ] || continue
    attempt=$(fm_review_findings_publish "$data" "$lp" "$(_fm_sr_listed_counts "$counts" "${lp##*/link-}")") || {
      echo "error: the findings of review ${lp##*/link-} could not be recorded: $FM_PROOF_WHY; the handover of review round $round is held, rerun it" >&2
      return 1
    }
    handed="$handed${attempt%%$'\t'*}"$'\n'
  done <<< "$proofs"
  # Reviews of this round handed over by a cut handover before this one.
  for lp in "$data/$id"/findings-*; do
    [ -f "$lp" ] || continue
    fm_proof_read "$lp" || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .type)" = review ] && [ "$(_fm_rp_get "$FM_PROOF_BODY" .round)" = "$round" ] || continue
    printf '%s' "$handed" | grep -qxF -- "${lp##*/findings-}" || handed="$handed${lp##*/findings-}"$'\n'
  done
  if [ -z "$handed" ]; then
    _fm_sr_ledger "$state" review_findings "$id" "$round" "$k" "$nbugs" "$partial" "$now" --attempt "$id-round-$round" --kind review
  fi
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_SR_SEAM_AFTER_FINDINGS_PROOF:-}" ] || eval "$FM_SR_SEAM_AFTER_FINDINGS_PROOF"
  _fm_sr_review_settle "$state" "$data" "$id" "$now" || return 1
  # H8: the builder of a build not run session by session gets the round's one
  # list once, in its own instruction inbox; the same list again is the record
  # already there.
  local msg sent
  if [ -z "$fix" ]; then
    msg=$(printf 'round %s: nothing to fix; %s finding(s) filed as bug issues' "$round" "$nbugs")
  elif [ "$run" = 0 ]; then
    if sent=$(fm_task_inbox_write_idempotent "$state" "$id" "$(cat "$data/$id/review-$round.md")" 2>/dev/null) && [ -n "$sent" ]; then
      sent="so its one list was sent to its worker's instruction inbox ($sent)"
    else
      fm_wake_append check "session-runner:$id:review-$round-list" \
        "check: session-runner $id: review round $round's list could not be put in its worker's instruction inbox; send $data/$id/review-$round.md to it with bin/fm-send.sh" 2>/dev/null || true
      sent="and its list could not be put in its worker's instruction inbox, so send it (bin/fm-send.sh)"
    fi
    msg=$(printf 'round %s: %s finding(s) to fix, recorded for %s, which is not run session by session, %s; %s filed as bug issues; see %s%s' \
      "$round" "$k" "$id" "$sent" "$nbugs" "$data/$id/review-$round.md" "$fixcheck")
  else
    msg=$(printf 'round %s: %s finding(s) to fix in a fresh session%s; %s filed as bug issues; see %s%s' "$round" "$k" \
      "$( [ "$partial" = 0 ] || printf ", %s of them round one's fixes only partly done" "$partial")" \
      "$nbugs" "$data/$id/review-$round.md" "$fixcheck")
  fi
  # H9: the run record's round, phase and outcome, and its report; each a set
  # a rerun repeats to the same values.
  if [ "$run" = 1 ] && [ -z "$fix" ]; then
    fm_session_runner_set "$state" "$id" "round=$round"
    _fm_sr_write_report "$data" "$state" "$id"
  elif [ "$run" = 1 ]; then
    mark=$(wc -l < "$state/$id.status" 2>/dev/null | tr -d ' ')
    fm_session_runner_set "$state" "$id" "round=$round" "round_started=$now" \
      "round_mark=${mark:-0}" phase=review review_pending=1 "review_partial=$partial" \
      outcome=running reason= idle_streak=0 fix_check=0
    _fm_sr_ledger_resumed "$state" "$id"
  fi
  # H10: the round record, published once (bin/fm-review-proof-lib.sh "ONE
  # ROUND RECORD PER HANDOVER").
  local body sessions
  # The session this handover closed, once per session id.
  sessions=$(jq -sc --arg n "$(fm_session_runner_get "$state" "$id" session)" \
    '[.[] | select((.session | tostring) == $n and .ended_by == "pr") | {id: .session, ended_by, tip}] | unique_by(.id)' \
    "$data/$id/sessions.jsonl" 2>/dev/null) || sessions='[]'
  [ -n "$sessions" ] || sessions='[]'
  body=$(jq -cn --arg t "$id" --arg r "$round" --arg pr "$pr" --arg h "$tip" --arg fix "$fix" --arg bugs "$bugs" \
    --arg gaps "$gap_rows" --arg links "$handed" --arg sum "$(_fm_rp_sha256 < "$data/$id/review-$round.md")" \
    --argjson req "$require" --argjson sessions "$sessions" --arg msg "$msg" '
    def lines: split("\n") | map(select(. != ""));
    {v: 1, kind: "round", task: $t, round: ($r | tonumber), pr: $pr, head: $h, links: ($links | lines),
     findings: [$fix | lines[] | capture("^- \\[ \\] (?<id>R[0-9]+\\.[0-9]+)\\. (?<label>(critical: )?(partial: )?)(?<text>.*)$")
       | {id, text, critical: (.label | test("critical")), partial: (.label | test("partial")), state: "open"}],
     filed: ($bugs | lines),
     gaps: [$gaps | lines[] | split("\t") | {item: .[0], text: .[1], entry: .[2], state: "resolved: became a finding of this round"}],
     sessions: $sessions, checklist: ("review-" + $r + ".md"), checklist_sha256: $sum, require: $req, message: $msg}') \
    || { echo "error: review round $round's record could not be built; the handover is held, rerun it" >&2; return 1; }
  body=$(jq -c '.findings |= map(. + {sha256: null})' <<< "$body") || return 1
  local i ftext
  for i in $(jq -r '.findings | keys[]' <<< "$body"); do
    ftext=$(jq -r --argjson i "$i" '.findings[$i].text' <<< "$body")
    body=$(jq -c --argjson i "$i" --arg s "$(fm_review_finding_sum "$ftext")" '.findings[$i].sha256 = $s' <<< "$body") || return 1
  done
  # Test seams: with FM_TEST_SEAM=1, a cut right before the round record and
  # right before the last write.
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_SR_SEAM_BEFORE_ROUND:-}" ] || eval "$FM_SR_SEAM_BEFORE_ROUND"
  fm_proof_publish "$data/$id" "round-$round" "$body" || {
    echo "error: review round $round's record could not be published: $FM_PROOF_WHY; the handover is held, rerun it" >&2
    return 1
  }
  # H11: the last write.
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_SR_SEAM_BEFORE_LAST:-}" ] || eval "$FM_SR_SEAM_BEFORE_LAST"
  _fm_sr_review_last "$config" "$state" "$data" "$meta" "$id" "$round" "$last" "$run"
}

# _fm_sr_review_last <config> <state> <data> <meta> <id> <round> <last> <run>:
# the handover's last write, from its published round record only: the record
# is read once and must check (its sum, kind, task, round, pull request, and
# its checklist's bytes); then each quick-check gap it names is resolved in
# the standing record (a view the round record owns), round one's check is
# dropped when this is round two, the fix check it asks for is written (under
# the hold, so the version before still refuses), and the hold round:<round>
# is lifted, as the very last write. Prints the round's message; fails, with
# the hold kept, naming why.
_fm_sr_review_last() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 round=$6 body why entry req open
  if ! fm_review_round_read "$data" "$id" "$round" "$(_fm_sr_pr_address "$state" "$meta" "$id")"; then
    echo "error: $FM_PROOF_WHY; the hold on $id stays and the merge is blocked" >&2
    return 1
  fi
  body=$FM_PROOF_BODY
  open=$(fm_standing_open "$data" "$id" gap | jq -r '.id' 2>/dev/null)
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    printf '%s\n' "$open" | grep -qxF -- "$entry" || continue
    fm_standing_resolve "$data" "$id" "$entry" "became a finding of review round $round" "$(date +%s)" || {
      echo "error: quick-check gap $entry could not be marked a finding of review round $round; the hold on $id stays, rerun the handover" >&2
      return 1
    }
  done < <(jq -r '.gaps[].entry // empty' <<< "$body")
  [ "$round" != 2 ] || fm_fix_check_drop_one "$state" "$id"
  req=$(jq -c '.require' <<< "$body")
  if [ "$req" != null ]; then
    fm_fix_check_require "$state" "$id" "$(jq -r .base <<< "$req")" "$round" "$(jq -r .by_hand <<< "$req")" || {
      echo "error: the fix check of review round $round could not be asked for; the hold on $id stays, rerun the handover" >&2
      return 1
    }
  fi
  fm_review_hold_lift "$state" "$id" "round:$round" || {
    echo "error: review round $round is recorded, but the hold on $id could not be lifted; rerun the handover" >&2
    return 1
  }
  why=$(jq -r .message <<< "$body")
  printf '%s\n' "$why"
}

# _fm_sr_round_held <state> <id>: the round of a handover a cut left holding
# (a round:<n> hold), else nothing.
_fm_sr_round_held() {
  fm_review_holds "$1" "$2" | tr ' ' '\n' | sed -n 's/^round:\([0-9][0-9]*\)$/\1/p' | sort -n | tail -n 1
}

# _fm_sr_pr_address <state> <meta> <id>: the build's pull request address: its
# record's pr=, else the https address on its latest done line that has one.
_fm_sr_pr_address() {
  local pr
  pr=$(fm_meta_get "$2" pr)
  [ -n "$pr" ] || pr=$(grep '^done' "$1/$3.status" 2>/dev/null | grep -o 'https://[^ ]*' | tail -n 1)
  printf '%s\n' "$pr"
}

# _fm_sr_stop_held <state> <meta> <id> <now>: a Bridge hold applied to a task
# with a running worker leaves state/<id>.hold-stop (bin/fm-bridge-hold-note.sh).
# Once the worker's turn has ended this exits it through bin/fm-control.sh, which
# keeps its worktree and every change, and drops the marker; a relaunch after the
# hold lifts goes the normal way. The marker is dropped unused when the hold has
# already been lifted, and kept when the exit fails so the next pass tries again.
_fm_sr_stop_held() {
  local state=$1 meta=$2 id=$3 now=$4 marker
  marker="$state/$id.hold-stop"
  [ -f "$marker" ] || return 0
  if ! _fm_sr_captain_held "$id"; then
    rm -f "$marker"
    return 0
  fi
  FM_SR_SETTLE=0 _fm_sr_idle "$state" "$meta" "$id" 0 "$now" >/dev/null || return 0
  if FM_HOME=$FM_HOME "${FM_SESSION_RUNNER_CONTROL:-$FM_SR_BIN/fm-control.sh}" "$id" exit >/dev/null 2>&1; then
    rm -f "$marker"
  fi
  return 0
}

# fm_session_runner_tick <config> <state> <data> [now]: one pass over the
# home's recorded tasks. Needs fm-backend.sh, fm-busy-lib.sh,
# fm-classify-lib.sh, and fm-wake-lib.sh sourced, and FM_HOME set.
fm_session_runner_tick() {
  local config=$1 state=$2 data=$3 now=${4:-$(date +%s)} meta id
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    _fm_sr_stop_held "$state" "$meta" "$id" "$now"
    fm_session_runner_task "$config" "$state" "$data" "$meta" "$id" "$now" >/dev/null || true
  done
}

FM_SR_BIN=${FM_SR_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
# shellcheck source=bin/fm-standing-lib.sh
. "$FM_SR_BIN/fm-standing-lib.sh"
# shellcheck source=bin/fm-spec-snapshot-lib.sh
. "$FM_SR_BIN/fm-spec-snapshot-lib.sh"
# shellcheck source=bin/fm-fix-check-lib.sh
. "$FM_SR_BIN/fm-fix-check-lib.sh"
# shellcheck source=bin/fm-review-proof-lib.sh
. "$FM_SR_BIN/fm-review-proof-lib.sh"
if ! declare -F fm_task_inbox_write_idempotent >/dev/null; then
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$FM_SR_BIN/fm-task-inbox-lib.sh"
fi
# shellcheck source=bin/fm-claude-limits-lib.sh
. "$FM_SR_BIN/fm-claude-limits-lib.sh"
if ! declare -F fm_run_timed >/dev/null; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_SR_BIN/fm-timeout-lib.sh"
fi
