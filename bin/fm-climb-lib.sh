#!/usr/bin/env bash
# fm-climb-lib.sh - run a climb: a build that raises a score one round at a
# time, each round kept or undone by a scorer the builder cannot edit.
# Sourced, never executed, after bin/fm-session-runner-lib.sh (whose reader,
# fm_session_runner_spec and fm_session_runner_climb, owns the spec lines),
# bin/fm-wake-lib.sh, bin/fm-backend.sh, bin/fm-timeout-lib.sh, and
# bin/fm-worker-account-lib.sh. docs/configuration.md "Session-by-session
# builds" owns how a build opts in and the spec lines.
#
# PRIVATE FOLDER (fm_climb_dir). $DATA/climbs/<repo>/<issue>/, outside every
# project copy, from the brief's `Spec: https://github.com/<owner>/<repo>/issues/<n>`
# line, else <project basename>/<task id>:
#   spec.md   the brief as it stood when the climb started; the climb reads
#             only this copy, so editing the issue mid-climb changes nothing
#   task      the task id that owns the folder; another task is refused
#   note.md   the architect's private note, filed by firstmate when the
#             Held-back rule is "private note"; the climb waits for it
#   start/    the starting commit (git archive), for the scorer worker
#   scorer/   what the scorer worker delivers: score, worse.patch, and one
#             broken-<floor>.patch per floor
#   lock      "<sha256>  scorer/<path>" per scorer file, sorted by path
#   results   one JSON line per worker run and per scoring
# Prompts and session records of the climb's workers are kept in
# data/<task>/climb/, never in the project copy.
#
# THE LOCK (fm_climb_lock, fm_climb_lock_ok). Once the dry run passes the
# scorer files are made read-only, their fingerprints written to `lock`, and
# the fingerprint of `lock` kept as climb_lock in the run record. Before that
# fm_climb_lock_ok checks nothing. Same Mac user, permission prompts off: the
# lock catches a changed scorer, not one that was read; the builder is never
# given the folder's path.
#
# WORKERS (_fm_climb_worker_command). One headless, one-shot run on the
# model the spec names, on the harness of the first config/crew-dispatch.json
# profile with that model, else the task's own harness, honoring the home's
# worker account pin (_fm_sr_check_command). Every worker runs without GitHub
# tokens, with an empty GH_CONFIG_DIR, and with refusing gh, gh-axi, and
# board.py shims first on PATH. FM_CLIMB_WORKER names a stand-in command for
# tests: it is run as `<stand-in> <role> <harness> <model> <effort>` with the
# prompt on stdin, in the same environment.
#
# CONFIG (config/session-runner, optional): climb-scorer-seconds=<n> (3600),
# the time limit of one scorer worker.

# fm_climb_config <config-dir>: read the climb's keys.
fm_climb_config() {
  local file=$1/session-runner line key value
  FM_CLIMB_SCORER_SECS=3600
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      climb-scorer-seconds) FM_CLIMB_SCORER_SECS=$value ;;
    esac
  done < "$file"
  return 0
}

_fm_climb_sha() {  # <file> -> its SHA-256 in hex; fails with no tool for it
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    return 1
  fi
}

# fm_climb_dir <data> <brief> <meta> <id>: the climb's private folder.
fm_climb_dir() {
  local data=$1 brief=$2 meta=$3 id=$4 spec repo issue
  spec=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | grep -o 'https://github\.com/[^/ ]*/[^/ ]*/issues/[0-9]*' | head -n 1)
  if [ -n "$spec" ]; then
    repo=$(printf '%s\n' "$spec" | sed 's#https://github.com/[^/]*/\([^/]*\)/issues/.*#\1#')
    issue=${spec##*/}
  else
    repo=$(basename "$(fm_meta_get "$meta" project)")
    issue=$id
  fi
  case "$repo" in '' | . | .. | */*) repo=$id ;; esac
  printf '%s/climbs/%s/%s\n' "$data" "$repo" "$issue"
}

# _fm_climb_results <dir> <json>: append one line to the folder's results.
_fm_climb_results() { printf '%s\n' "$2" >> "$1/results"; }

# fm_climb_start <state> <data> <meta> <id> <now>: take the climb's private
# copies and open its run record: spec.md, task, start/, and the record keys
# climb=1, climb_dir, start_rev, first, the Limits caps, and the phase
# (climb-note while a private note is wanted, else climb-scorer). Prints why
# and fails when the climb cannot start.
fm_climb_start() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 brief dir owner wt branch rev spec climb started phase
  brief=$(fm_session_runner_brief "$data" "$id") || { printf 'the task has no instructions file\n'; return 1; }
  dir=$(fm_climb_dir "$data" "$brief" "$meta" "$id")
  owner=$(cat "$dir/task" 2>/dev/null) || owner=
  if [ -n "$owner" ] && [ "$owner" != "$id" ]; then
    printf 'its private folder %s belongs to task %s\n' "$dir" "$owner"
    return 1
  fi
  wt=$(fm_meta_get "$meta" worktree)
  branch=$(fm_meta_get "$meta" branch)
  rev=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || rev=
  [ -n "$rev" ] || { printf 'its branch %s has no commit in %s\n' "$branch" "$wt"; return 1; }
  mkdir -p "$dir" "$data/$id/climb" || { printf 'its private folder %s cannot be made\n' "$dir"; return 1; }
  printf '%s\n' "$id" > "$dir/task"
  cp "$brief" "$dir/spec.md" || { printf 'the spec cannot be copied to %s\n' "$dir"; return 1; }
  rm -rf "${dir:?}/start"
  mkdir -p "$dir/start"
  if ! git -C "$wt" archive "$rev" | tar -x -C "$dir/start"; then
    printf 'the starting commit %s cannot be copied to %s/start\n' "$rev" "$dir"
    return 1
  fi
  spec=$(fm_session_runner_spec "$dir/spec.md")
  climb=$(fm_session_runner_climb "$dir/spec.md")
  phase='climb-scorer'
  [ "$(_fm_sr_kv "$climb" private_note)" != 1 ] || [ -f "$dir/note.md" ] || phase='climb-note'
  started=$(_fm_sr_gen_epoch "$(fm_meta_get "$meta" spawn_gen)")
  fm_session_runner_set "$state" "$id" climb=1 "climb_dir=$dir" "start_rev=$rev" "first=${started:-$now}" \
    session=1 "started=${started:-$now}" open=0 outcome=running "phase=$phase" climb_tokens=0 scorer_runs=0 \
    "limit_rounds=$(_fm_sr_kv "$spec" limit_rounds)" "limit_hours=$(_fm_sr_kv "$spec" limit_hours)" \
    "limit_tokens=$(_fm_sr_kv "$spec" limit_tokens)" || { printf 'its run record cannot be written\n'; return 1; }
}

# fm_climb_note <state> <id>: with the private note filed, move on to the
# scorer and print note-filed; else tell firstmate once where to file it and
# print note-waiting.
fm_climb_note() {
  local state=$1 id=$2 dir
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if [ -f "$dir/note.md" ]; then
    fm_session_runner_set "$state" "$id" phase=climb-scorer
    printf 'note-filed\n'
    return 0
  fi
  if [ "$(fm_session_runner_get "$state" "$id" note_asked)" != 1 ]; then
    fm_wake_append check "session-runner:$id:climb-note" \
      "check: session-runner $id: its climb's Held-back rule is a private note; file the architect's note at $dir/note.md and the climb starts on the next pass" \
      2>/dev/null || true
    fm_session_runner_set "$state" "$id" note_asked=1
  fi
  printf 'note-waiting\n'
}

# _fm_climb_harness <config> <meta> <model>: the harness of the first
# config/crew-dispatch.json profile naming <model>, else the task's own.
_fm_climb_harness() {
  local rules=$1/crew-dispatch.json h=
  [ ! -f "$rules" ] || h=$(jq -r --arg m "$3" '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [((.rules // [])[] | profiles(.use)[]), profiles(.default // null)[], ((.tiers // {})[] | profiles(.use)[])]
    | map(select((.model // "") == $m and (.harness | type) == "string")) | first | .harness // empty' "$rules" 2>/dev/null) || h=
  [ -n "$h" ] || h=$(fm_meta_get "$2" harness)
  printf '%s\n' "$h"
}

# _fm_climb_fence <dir>: make <dir> a deny folder (refusing gh, gh-axi, and
# board.py shims) beside an empty gh config folder <dir>/gh.
_fm_climb_fence() {
  local tool
  mkdir -p "$1/bin" "$1/gh" || return 1
  for tool in gh gh-axi board.py; do
    printf '#!/bin/sh\necho "%s is not available to a climb worker" >&2\nexit 1\n' "$tool" > "$1/bin/$tool"
    chmod +x "$1/bin/$tool"
  done
}

# _fm_climb_worker_command <config> <harness> <model> <effort> <prompt-file> <role> <fence-dir>
# fills FM_CLIMB_ARGV and FM_CLIMB_STDIN with one headless worker run that
# may read, write, and run commands in its working folder; sets FM_CLIMB_WHY
# and fails when it cannot. Call it directly, never in a command substitution.
_fm_climb_worker_command() {
  local config=$1 harness=$2 model=$3 effort=$4 prompt=$5 role=$6 fence=$7
  FM_CLIMB_WHY=
  FM_CLIMB_STDIN=$prompt
  FM_CLIMB_ARGV=(env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GH_ENTERPRISE_HOST -u GH_HOST
    -u HERDR_PANE_ID -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_SESSION
    "GH_CONFIG_DIR=$fence/gh" "PATH=$fence/bin:$PATH")
  if [ -n "${FM_CLIMB_WORKER:-}" ]; then
    FM_CLIMB_ARGV+=("$FM_CLIMB_WORKER" "$role" "$harness" "$model" "$effort")
    return 0
  fi
  if ! _fm_sr_check_command "$config" "$harness" "$model" "$effort" "$prompt" write; then
    FM_CLIMB_WHY=$FM_SR_CHECK_WHY
    return 1
  fi
  FM_CLIMB_ARGV+=("${FM_SR_CHECK_ARGV[@]}")
  FM_CLIMB_STDIN=$FM_SR_CHECK_STDIN
}

# _fm_climb_usage <session-record>: the worker's tokens as JSON {input,
# output, cache_read, cache_write}, or null when the record holds none. Reads
# Claude's stream-json `result` event and the sum of Pi's json-mode
# assistant `message_end` events.
_fm_climb_usage() {
  [ -s "$1" ] || { printf 'null\n'; return 0; }
  jq -sc '
    [.[] | objects] as $ev
    | ([$ev[] | select(.type == "result" and (.usage | type) == "object") | .usage] | last) as $c
    | if $c != null then
        {input: ($c.input_tokens // 0), output: ($c.output_tokens // 0),
         cache_read: ($c.cache_read_input_tokens // 0), cache_write: ($c.cache_creation_input_tokens // 0)}
      else
        [$ev[] | select(.type == "message_end" and .message.role == "assistant" and (.message.usage | type) == "object") | .message.usage] as $p
        | if ($p | length) == 0 then null
          else {input: ([$p[].input // 0] | add), output: ([$p[].output // 0] | add),
                cache_read: ([$p[].cacheRead // 0] | add), cache_write: ([$p[].cacheWrite // 0] | add)} end
      end' "$1" 2>/dev/null || printf 'null\n'
}

# _fm_climb_scorer_prompt <dir> <climb> [failure-reasons]: the scorer
# worker's instructions on stdout: the Scorer lines, the Score line, the
# targets, floors, paths, and the private note, never the Goal.
# shellcheck disable=SC2016 # the backticks are markdown in the prompt.
_fm_climb_scorer_prompt() {
  local dir=$1 climb=$2 reasons=${3:-} floors floor
  floors=$(_fm_sr_kv_all "$climb" floor)
  printf 'You are writing the scorer for a climb: a build that tries to raise one score a round at a time, each change kept only when this scorer says it is better.\n'
  printf 'Another worker makes the changes later; it never sees your files or this folder, and you never change the project.\n\n'
  printf 'Your working folder is %s.\n' "$dir"
  printf 'start/ holds a clean copy of the project at its starting version. Read it; do not change it.\n'
  printf 'Write everything you deliver into scorer/, and write nowhere else.\n\n'
  printf '## What the spec asks the scorer to measure\n\n'
  printf 'Score: %s\n' "$(_fm_sr_kv "$climb" score)"
  printf 'Measures: %s\n' "$(_fm_sr_kv "$climb" measures)"
  printf 'Held-back rule: %s\n' "$(_fm_sr_kv "$climb" heldback_rule)"
  [ -z "$(_fm_sr_kv "$climb" capture)" ] || printf 'Capture: %s\n' "$(_fm_sr_kv "$climb" capture)"
  _fm_sr_kv_all "$climb" target | while read -r name num dir_; do printf 'Target %s: %s or %s\n' "$name" "$num" "$dir_"; done
  while IFS= read -r floor; do
    [ -n "$floor" ] || continue
    printf 'Floor %s: %s\n' "${floor%% *}" "${floor#* }"
  done <<< "$floors"
  printf 'May change (the only paths the builder may change): %s\n' "$(_fm_sr_kv_all "$climb" may_change | paste -sd ';' - | sed 's/;/; /g')"
  printf 'Locked (the builder may never change these): %s\n' "$(_fm_sr_kv_all "$climb" locked | paste -sd ';' - | sed 's/;/; /g' | grep . || printf 'none')"
  if [ -f "$dir/note.md" ]; then
    printf "\n## The architect's private note\n\n"
    cat "$dir/note.md"
    printf '\n'
  fi
  printf '\n## What to deliver in scorer/\n\n'
  printf -- '- scorer/score: an executable run as `scorer/score <copy-folder> visible` or `scorer/score <copy-folder> held-back`, where <copy-folder> is a fresh clean copy of some version of the project. It scores that copy on the visible cases, or on the held-back cases the builder is never shown, and prints as its last line exactly `SCORE <number>; <floor>=pass|fail; ...`'
  if [ -n "$floors" ]; then
    printf ', naming every floor: %s' "$(printf '%s\n' "$floors" | cut -d ' ' -f 1 | paste -sd ' ' - | sed 's/ /, /g')"
  fi
  printf '.\n'
  printf -- '- scorer/worse.patch: a patch `git apply` takes on the starting version that makes it score clearly worse.\n'
  while IFS= read -r floor; do
    [ -n "$floor" ] || continue
    printf -- '- scorer/broken-%s.patch: a patch on the starting version that makes the %s floor fail.\n' "${floor%% *}" "${floor%% *}"
  done <<< "$floors"
  printf -- '- Anything else the score command needs, such as the held-back cases, also under scorer/.\n\n'
  printf 'One scoring, setup included, should take under about two minutes. Score the starting copy yourself before you finish to see it works.\n'
  printf 'The score command must not change the copy it is given in a way that changes a second scoring, and must print no test output or failure text on its last line.\n'
  printf 'Do not use gh, GitHub, or any board; push nothing. End when the files are in scorer/.\n'
  if [ -n "$reasons" ]; then
    printf '\n## A first scorer failed its dry run\n\n%s\n\nWrite a new scorer that does not fail these checks.\n' "$reasons"
  fi
}

# fm_climb_scorer <config> <state> <data> <meta> <id> [failure-reasons]: run
# one scorer worker in the private folder, record it, and move on to the dry
# run. Prints scorer-ran, or scorer-unstartable after stopping the climb with
# the reason.
fm_climb_scorer() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 reasons=${6:-}
  local dir spec climb scorer model effort harness k prompt record fence started rc usage fresh
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  spec=$(fm_session_runner_spec "$dir/spec.md")
  climb=$(fm_session_runner_climb "$dir/spec.md")
  scorer=$(_fm_sr_kv "$spec" scorer)
  model=$(_fm_sr_model "$scorer")
  effort=$(_fm_sr_effort "$scorer")
  harness=$(_fm_climb_harness "$config" "$meta" "$model")
  k=$(( $(fm_session_runner_get "$state" "$id" scorer_runs) + 1 ))
  mkdir -p "$dir/scorer" "$data/$id/climb"
  prompt=$data/$id/climb/scorer-$k.prompt.md
  record=$data/$id/climb/scorer-$k.jsonl
  _fm_climb_scorer_prompt "$dir" "$climb" "$reasons" > "$prompt"
  fence=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-fence.XXXXXX") || return 1
  if ! _fm_climb_fence "$fence" || ! _fm_climb_worker_command "$config" "$harness" "$model" "$effort" "$prompt" scorer "$fence"; then
    rm -rf "${fence:?}"
    fm_session_runner_set "$state" "$id" "scorer_runs=$k"
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer worker on $model cannot start: ${FM_CLIMB_WHY:-its worker fence cannot be made}"
    printf 'scorer-unstartable\n'
    return 0
  fi
  started=$(date +%s)
  ( cd "$dir" && fm_run_timed "$FM_CLIMB_SCORER_SECS" "${FM_CLIMB_ARGV[@]}" < "$FM_CLIMB_STDIN" > "$record" 2>/dev/null ) && rc=0 || rc=$?
  rm -rf "${fence:?}"
  usage=$(_fm_climb_usage "$record")
  fresh=0
  [ "$usage" = null ] || fresh=$(printf '%s' "$usage" | jq '.input + .output + .cache_write')
  _fm_climb_results "$dir" "$(jq -nc --argjson run "$k" --arg harness "$harness" --arg model "$model" --arg effort "$effort" \
    --argjson started "$started" --argjson ended "$(date +%s)" --argjson exit "$rc" --argjson tokens "$usage" \
    '{kind: "scorer", run: $run, harness: $harness, model: $model, effort: $effort, started: $started, ended: $ended, exit: $exit, tokens: $tokens}')"
  fm_session_runner_set "$state" "$id" "scorer_runs=$k" "scorer_exit=$rc" phase=climb-dryrun \
    "climb_tokens=$(( $(fm_session_runner_get "$state" "$id" climb_tokens) + fresh ))"
  printf 'scorer-ran\n'
}

# _fm_climb_lock_list <dir>: "<sha256>  scorer/<path>" for every scorer file,
# sorted by path.
_fm_climb_lock_list() {
  local f sum
  ( cd "$1" && find scorer -type f -print 2>/dev/null | LC_ALL=C sort ) | while IFS= read -r f; do
    sum=$(_fm_climb_sha "$1/$f") || return 1
    printf '%s  %s\n' "$sum" "$f"
  done
}

# fm_climb_lock <state> <id> <dir>: make the scorer files read-only, write
# their fingerprints to <dir>/lock, and keep lock's own fingerprint as
# climb_lock in the run record.
fm_climb_lock() {
  local state=$1 id=$2 dir=$3 list sum
  find "$dir/scorer" -type f -exec chmod a-w {} + 2>/dev/null || return 1
  list=$(_fm_climb_lock_list "$dir") && [ -n "$list" ] || return 1
  rm -f "$dir/lock"
  printf '%s\n' "$list" > "$dir/lock" || return 1
  chmod a-w "$dir/lock"
  sum=$(_fm_climb_sha "$dir/lock") || return 1
  fm_session_runner_set "$state" "$id" "climb_lock=$sum"
}

# fm_climb_lock_ok <state> <id> <dir>: succeed while the scorer is as locked
# (or not yet locked); else print what changed and fail.
fm_climb_lock_ok() {
  local state=$1 id=$2 dir=$3 want sum
  want=$(fm_session_runner_get "$state" "$id" climb_lock)
  [ -n "$want" ] || return 0
  sum=$(_fm_climb_sha "$dir/lock" 2>/dev/null) || sum=
  if [ "$sum" != "$want" ]; then
    printf "the scorer's lock list %s/lock changed or is gone\n" "$dir"
    return 1
  fi
  if [ "$(_fm_climb_lock_list "$dir")" != "$(cat "$dir/lock")" ]; then
    printf 'a scorer file in %s/scorer changed, appeared, or went missing since the lock\n' "$dir"
    return 1
  fi
  return 0
}

# fm_climb_step <config> <state> <data> <meta> <id> <now>: one step of the
# climb's current phase; prints what it did. A climb that cannot start is
# stopped with one `check: session-runner` wake.
fm_climb_step() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6 why phase
  fm_climb_config "$config"
  if [ "$(fm_session_runner_get "$state" "$id" climb)" != 1 ]; then
    if ! why=$(fm_climb_start "$state" "$data" "$meta" "$id" "$now"); then
      fm_session_runner_set "$state" "$id" session=1 open=0
      _fm_sr_stop "$state" "$data" "$id" "the climb cannot start: $why"
      printf 'start-refused\n'
      return 0
    fi
  fi
  [ "$(fm_session_runner_get "$state" "$id" outcome)" = running ] || { printf '%s\n' "$(fm_session_runner_get "$state" "$id" outcome)"; return 0; }
  phase=$(fm_session_runner_get "$state" "$id" phase)
  case "$phase" in
    climb-note)
      [ "$(fm_climb_note "$state" "$id")" = note-filed ] || { printf 'note-waiting\n'; return 0; }
      fm_climb_scorer "$config" "$state" "$data" "$meta" "$id"
      ;;
    climb-scorer) fm_climb_scorer "$config" "$state" "$data" "$meta" "$id" ;;
    *) printf '%s\n' "$phase" ;;
  esac
}
