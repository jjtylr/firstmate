#!/usr/bin/env bash
# fm-moves.sh - the one owner of state/moves.json, the record of the moves Josh
# makes on the Bridge's In flight board (docs/configuration.md "Bridge move notes").
#
# The no-model note handler (bin/fm-bridge-hold-note.sh) records each move here
# as `received` and starts nothing. Main's dispatch reads the standing order
# and the open moves from here, and marks each one `made` or `refused` with the
# reason. The Bridge reads the file back to show whether a move was made.
#
# Usage:
#   fm-moves.sh record <move-id> <kind> <spec-or-project> [--value <v>] [--rev <N>] [--specs <#a,#b,...>]
#       kind is order, sooner, park, unpark, model, account or level. Prints
#       `received`, `refused <reason>`, or `duplicate`. A move id already
#       recorded changes nothing. An order for a project whose standing
#       revision is the same or newer is refused as old. A model is allowed
#       when a profile in config/crew-dispatch.json names it, and never a Fable
#       model; an account is named by the safe id state/moves.json's `choices`
#       gives it (resolve_account turns it into config/claude-accounts' own
#       entry; an op:// reference is never recorded, shown or refused with its
#       text); a model and an account set on one spec must go together (the
#       model runs on claude); a level is one of `choices.levels`. Raising a
#       spec's level is taken until the spec has shipped, and lowering it only
#       before the spec's first review starts.
#   fm-moves.sh made <move-id> [--hold-item <task-id>]
#   fm-moves.sh refused <move-id> <reason>
#       Mark a move. Both are idempotent for a move already in that state, and
#       refuse to change a move that has reached the other.
#   fm-moves.sh pick <owner/repo> [--skip <spec>=<reason>]... [--no-record] -- <eligible spec>...
#       Main's dispatch step. <eligible spec> are the specs the existing gates
#       (start-when, blockers, account floor, capacity and lanes) let through,
#       as owner/repo#N, in the order main would otherwise take them. Prints
#       them one per line in priority order (RANK_JQ below owns it): specs with
#       an open Sooner first, in the order the Sooners were made, then the
#       project's standing order, then the specs on the Lead Advisor's list
#       (bin/fm-advisor-order.sh read, once, before the lock) in its order, then
#       the rest. Recording marks the standing order's move made with the
#       revision used, notes the reason beside a Sooner whose spec was skipped,
#       and keeps in `advisor` what each ranked spec's pick used of the list.
#       A Sooner stays received until `started`.
#   fm-moves.sh rank <advisor-json>
#       The shared line's order (bin/fm-start-queue.sh): one JSON object per
#       line on stdin, {key, spec, since, moves, review}, each read against its
#       own home's moves record; prints the keys first to last, every review
#       (review true) first, oldest first. Only reads.
#   fm-moves.sh started <owner/repo#N>
#       The spec's build has really started (bin/fm-spawn.sh, fresh launches):
#       marks its open Sooners made, and reports to the Bridge once, in the
#       background, what its pick used (FM_ADVISOR_PICK when set, else `advisor`).
#   fm-moves.sh touch
#       Rewrite the file with a fresh written_at and `choices`, creating the
#       empty record when the home has none (the holds refresh calls it, so
#       every home that refreshes its holds tells the Bridge it takes moves).
#   fm-moves.sh retire-park <park-move-id>
#       Note that a park's hold has been lifted, so a later unpark leaves it alone.
#   fm-moves.sh setting <owner/repo#N> <model|account|level>
#       The value in force for every later launch of that spec, the first
#       included (the latest move that was not refused), or nothing.
#   fm-moves.sh level <owner/repo#N> [--review]
#       The spec's review level: light, standard or heavy, and standard when no
#       level move stands. Every level has one review; heavy adds a rehearsal
#       and the captain's yes. --review is the review's own read: in the same
#       step it marks an open level move made and notes that the spec's review
#       has started, so no lowering lands in between. A record that cannot be
#       read exits 1.
#   fm-moves.sh review-started <owner/repo#N>
#       Note that the spec's first review has started (kept from then on).
#   fm-moves.sh heavy-open
#       The specs whose current level is heavy, in lower case, one per line.
#       Whether each is still open is GitHub's to say (bin/fm-review-level.sh).
#       A record that cannot be read exits 1.
#   fm-moves.sh floor <owner/repo#N>
#       Exits 0 and prints why when the account the spec's moves set is under
#       the start floor (bin/fm-claude-limits-lib.sh); exits 1 when it is not.
#       This and a launch it stops wake main once per account and reset, so the
#       captain is asked once however many builds wait on that account. Both
#       judge the reading, name the line and decide the wake on one clock,
#       FM_CLAUDE_LIMITS_NOW when set, else the clock read once at start.
#   fm-moves.sh launch <owner/repo#N> <harness> <model> <account> [--despite-limits]
#       Called by every launch of the spec's worker (bin/fm-spawn.sh, fresh and
#       relaunched). Prints `model=<m>` and `account=<a>`: the values the
#       spec's moves set, else the ones given (either may be empty). Refuses
#       (exit 1, reason on stderr) a set model the dispatch rules do not run on
#       <harness>, a set account on a harness other than claude, and a setting
#       that is no longer allowed. The account printed is the list's own entry. Marks the open setting moves made,
#       a level move with them. Exits 75, changing nothing, when the set
#       account is under the start floor: the build waits for the captain's
#       choice and never moves to another account. --despite-limits skips that check.
#   fm-moves.sh list [--state received|made|refused] [--kind <kind>]
#       The moves, one JSON object per line.
#   fm-moves.sh order <owner/repo>
#       The project's standing order: `rev <N>` then one spec per line.
#
# state/moves.json is {"v":1,"moves":[...],"order":{"<owner/repo>":{"rev":N,
# "specs":[...],"move":"<id>","used_rev":N|null}}}. Each move has id, kind,
# spec, project, state (received, made or refused), repo, at (when it last changed), received_at, applied_at (or
# null), reason (or null), seq, and its kind's fields (value, rev, specs,
# hold_item). It also carries "choices":{"levels":[...]}, with "models":[...]
# and "accounts":[{"id","name","models":[...]}] beside it when the home's lists
# give something to choose (docs/configuration.md "Bridge move notes"); every
# write refreshes it. "reviews":{"<owner/repo#N>":<UTC>} holds when each spec's
# first review started, and "advisor":{"<owner/repo#N>":{"used_revision":N|null,
# "reason":...,"at":<UTC>}} what its last pick used of the Lead Advisor's list,
# until it starts or for two days. A file
# that exists but is empty is a lost record, not an empty one: it is left alone. Written atomically under a lock, so a handler and main's dispatch
# never lose each other's write.
#
# Exit status: 0 done; 1 the operation was refused or failed (reason on stderr); 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
FILE="$STATE/moves.json"

command -v jq >/dev/null 2>&1 || { echo "fm-moves: jq is required" >&2; exit 1; }
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-claude-limits-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-claude-limits-lib.sh"

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
die() { printf 'fm-moves: %s\n' "$*" >&2; exit 1; }

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# The one clock this command judges the Claude limits rule on: the picked
# account's reading, the line its message names and the notification all use
# it, so one floor or launch never splits across a rule boundary. The session
# runner passes its own pass clock as FM_CLAUDE_LIMITS_NOW.
LIMITS_NOW=${FM_CLAUDE_LIMITS_NOW:-}
case "$LIMITS_NOW" in '' | *[!0-9]*) LIMITS_NOW=$(date +%s) ;; esac

LOCKED=0
lock() {
  mkdir -p "$STATE" || die "cannot create $STATE"
  fm_lock_acquire_wait "$STATE/.moves.lock" || die "cannot lock state/moves.json"
  LOCKED=1
  trap unlock EXIT
}
unlock() { [ "$LOCKED" -eq 0 ] || fm_lock_release "$STATE/.moves.lock" || true; LOCKED=0; }

load() {  # print the current document
  if [ -e "$FILE" ]; then
    [ -s "$FILE" ] || die "$FILE is empty, so its moves are lost; leaving it alone"
    jq -e '.v == 1 and (.moves | type == "array") and (.order | type == "object")' "$FILE" >/dev/null 2>&1 \
      || die "$FILE is not a moves record; leaving it alone"
    cat "$FILE"
  else
    printf '{"v":1,"moves":[],"order":{}}\n'
  fi
}

# store <document>: replace the file atomically. It runs in the caller's shell
# and dies on any failure, so no caller reports a move it did not save.
store() {
  local tmp="$FILE.tmp.$$" choices ids
  [ -n "${1:-}" ] || die "refusing to write an empty document to $FILE"
  choices=$(choices_json) || die "could not list this home's choices"
  # An account move recorded before ids existed holds the list's own entry;
  # the file keeps only the id.
  ids=$(account_table | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {key: .[1], value: .[0]}) | from_entries')
  [ -n "$ids" ] || ids='{}'
  if ! { printf '%s' "$1" | jq -c --arg at "$(now)" --arg choices "$choices" --argjson ids "$ids" '
        .written_at = $at
        | .moves |= map(.repo = .project | .at = (.applied_at // .received_at)
                        | if .kind == "account" and (.value | type) == "string" and $ids[.value] != null then .value = $ids[.value] else . end)
        | if $choices == "" then del(.choices) else .choices = ($choices | fromjson) end' > "$tmp" \
      && mv -f "$tmp" "$FILE"; }; then
    rm -f "$tmp"
    die "cannot write $FILE"
  fi
}

valid_spec() { [[ $1 =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\#[0-9]+$ ]]; }
valid_project() { [[ $1 =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; }
valid_id() { [[ $1 =~ ^[A-Za-z0-9._:-]{1,64}$ ]]; }

# The harnesses this home's dispatch rules run <model> on: every profile in
# config/crew-dispatch.json (rules, default and tiers) that names it, one
# harness per line. Fails when the file is unreadable.
model_harnesses() {  # <model>
  jq -r --arg m "$1" '
    ([(.rules // [])[] | .use] + [.default // empty] + [(.tiers // {})[] | .use])
    | map(if type == "array" then .[] else . end)
    | map(select(type == "object" and .model == $m) | .harness) | unique | .[]' "$CONFIG/crew-dispatch.json" 2>/dev/null
}

# A model a move may set: one this home's dispatch rules allow builds, and
# never a Fable model.
refuse_model() {  # <value> -> reason on stdout when refused
  local harnesses
  case "$1" in
    ''|*[!A-Za-z0-9._:/-]*|*://*) printf 'not a model name'; return 0 ;;
  esac
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *fable*) printf 'a Fable model is never set by a move; the captain approves Fable in the spec'"'"'s Models line'; return 0 ;;
  esac
  if [ ! -f "$CONFIG/crew-dispatch.json" ]; then
    printf 'this home has no config/crew-dispatch.json, so no model is allowed for builds by a move'
    return 0
  fi
  harnesses=$(model_harnesses "$1") || { printf 'config/crew-dispatch.json is unreadable, so %s is not known to be allowed' "$1"; return 0; }
  [ -n "$harnesses" ] || printf '%s is not a model this home'"'"'s dispatch rules (config/crew-dispatch.json) allow builds' "$1"
}

# The accounts a move may name: every entry of config/claude-accounts with a
# safe id, as fm_claude_limits_account_rows gives it (bin/fm-claude-limits-lib.sh
# owns the id rule; an op:// reference itself never leaves the home), so the
# Bridge sees the same ids in the published gate file.
account_rows() {  # every entry that has an id: <id> TAB <entry>, one per line
  fm_claude_limits_account_rows "$CONFIG"
}

# account_rows without any id that two entries would share: neither is offered,
# so a note can never land on the wrong account.
account_table() {
  account_rows | awk -F'\t' '{ n[$1]++; id[NR] = $1; row[NR] = $0 } END { for (i = 1; i <= NR; i++) if (n[id[i]] == 1) print row[i] }'
}

# The one place an account a move names is resolved to the list's own entry.
# Prints the entry and returns 0, or prints the refusal reason (never an op://
# reference) and returns 1. With `legacy`, an exact list entry also resolves,
# for an account move recorded before ids existed.
resolve_account() {  # <id> [legacy]
  local value=$1 rid rentry shown list="$CONFIG/claude-accounts"
  if [[ $value =~ ^[A-Za-z0-9.-]{1,64}$ ]]; then shown=$value; else shown='that account'; fi
  if [ ! -f "$list" ]; then printf 'this home declares no config/claude-accounts'; return 1; fi
  if [ ! -r "$list" ]; then printf 'config/claude-accounts is unreadable, so %s is not known to be an account' "$shown"; return 1; fi
  while IFS=$'\t' read -r rid rentry; do
    if [ "$rid" = "$value" ]; then printf '%s' "$rentry"; return 0; fi
  done < <(account_table)
  if account_rows | cut -f1 | grep -qxF -- "$value"; then
    printf '%s names more than one account in config/claude-accounts, so it is not offered' "$shown"; return 1
  fi
  if [ "${2:-}" = legacy ]; then
    local line
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "${line#default }" ] && [ "${line#default }" = "$value" ] && { printf '%s' "$value"; return 0; }
    done < "$list"
  fi
  printf '%s is not an account id this home offers' "$shown"; return 1
}

# The first profile of the rule that reviews Claude builds, when it is a GPT
# model on a harness the fix check can run headless (_fm_sr_check_command in
# bin/fm-session-runner-lib.sh) and does not wait for the captain per job.
gpt_reviews() {
  jq -e '[(.rules // [])[] | select(any((.facts // [])[]; . == "review:claude"))] | first
    | select((.approval // "") != "captain") | .use | if type == "array" then first else . end
    | (.harness == "pi" or .harness == "pi-signed") and ((.model // "") | test("gpt"; "i"))' \
    "$CONFIG/crew-dispatch.json" >/dev/null 2>&1
}

# The review levels this home can follow, lowest first. Light and heavy rest on
# GPT's review, so a home whose worker settings name no usable one stays at
# standard, as it was before levels. Heavy ends in the
# captain's yes on a Bridge card, which only a home with config/bridge-signals
# can record (bin/fm-captain-hold.sh), so no other home offers it.
levels() {
  if ! gpt_reviews; then printf 'standard\n'; return 0; fi
  printf 'light\nstandard\n'
  [ ! -e "$CONFIG/bridge-signals" ] || printf 'heavy\n'
}

level_rank() {
  case "$1" in light) printf 1 ;; standard) printf 2 ;; heavy) printf 3 ;; *) return 1 ;; esac
}

refuse_level() {  # <value> -> reason on stdout when refused
  if ! level_rank "$1" >/dev/null; then
    printf 'not a review level; the levels are light, standard and heavy'
  elif [ "$1" != standard ] && ! gpt_reviews; then
    printf 'this home cannot follow %s: config/crew-dispatch.json has no usable GPT rule for reviewing Claude builds (review:claude)' "$1"
  elif ! levels | grep -qx -- "$1"; then
    printf 'this home cannot follow %s: it has no config/bridge-signals, so it cannot record the yes %s ends in' "$1" "$1"
  fi
}

# Whether the spec's first review has started: noted in the record, or, for a
# review from before the record noted it, seen in this home's task records.
review_started() {  # <document> <spec>
  local meta id
  printf '%s' "$1" | jq -e --arg s "$2" \
    '(.reviews // {}) | keys | any(ascii_downcase == ($s | ascii_downcase))' >/dev/null 2>&1 && return 0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    sed -n 's/^spec=//p' "$meta" | head -n 1 | grep -qixF -- "$2" || continue
    grep -Eq '^review_of(_task)?=.' "$meta" && return 0
    id=$(basename "$meta" .meta)
    [ ! -f "$DATA/$id/review-1.md" ] || return 0
  done
  return 1
}

# Raising a level is taken until the last merge, which closes the spec's issue;
# lowering it only before the first review. The issue is read only for a raise,
# and one that cannot be read refuses nothing.
refuse_level_change() {  # <document> <spec> <value> -> reason on stdout when refused
  local current from to
  current=$(level_of "$1" "$2")
  from=$(level_rank "$current") && to=$(level_rank "$3") || return 0
  if [ "$to" -lt "$from" ]; then
    review_started "$1" "$2" || return 0
    printf 'the first review of %s has started, so its level stays %s and can only be raised' "$2" "$current"
  elif [ "$to" -gt "$from" ] && [ "$(GH_HOST=github.com fm_run_timed 15 gh api "repos/${2%%#*}/issues/${2##*#}" --jq .state 2>/dev/null)" = closed ]; then
    printf '%s has shipped, so its level can no longer change' "$2"
  fi
}

# What a move may name, from the same lists and checks a move is judged by: the
# review levels this home follows, and the build models config/crew-dispatch.json allows (never a Fable one) and each
# account with the models the dispatch rules run on claude. The levels need
# neither list; models and accounts are left out together when either list is
# missing, unreadable or empty, so no partial promise is made.
choices_json() {
  local lists
  lists=$(list_choices_json)
  [ -n "$lists" ] || lists='{}'
  levels | jq -Rnc --argjson lists "$lists" '$lists + {levels: [inputs]}'
}

list_choices_json() {
  local m models='' claude='' rows
  [ -f "$CONFIG/crew-dispatch.json" ] || return 0
  while IFS= read -r m; do
    [ -n "$m" ] && [ -z "$(refuse_model "$m")" ] || continue
    models+="$m"$'\n'
    if model_harnesses "$m" | grep -qx claude; then claude+="$m"$'\n'; fi
  done < <(jq -r '
    ([(.rules // [])[] | .use] + [.default // empty] + [(.tiers // {})[] | .use])
    | map(if type == "array" then .[] else . end)
    | map(select(type == "object") | .model | select(type == "string")) | unique | .[]' "$CONFIG/crew-dispatch.json" 2>/dev/null)
  rows=$(account_table | cut -f1)
  [ -n "$models" ] && [ -n "$claude" ] && [ -n "$rows" ] || return 0
  jq -nc --arg models "$models" --arg claude "$claude" --arg ids "$rows" '
    def lines: split("\n") | map(select(. != ""));
    {models: ($models | lines),
     accounts: ($ids | lines | map({id: ., name: ., models: ($claude | lines)}))}' 2>/dev/null
}

# A Claude account and a model go together only when the dispatch rules run
# that model on Claude.
refuse_pair() {  # <model> <account id> -> reason on stdout when refused
  local why
  [ -n "$1" ] && [ -n "$2" ] || return 0
  [ -f "$CONFIG/crew-dispatch.json" ] || return 0
  why=$(resolve_account "$2" legacy) || { printf '%s' "$why"; return 0; }
  model_harnesses "$1" | grep -qx claude \
    || printf 'model %s runs on %s, which takes no Claude account, so account %s cannot apply to it' \
      "$1" "$(model_harnesses "$1" | paste -sd, -)" "$2"
}

cmd_record() {
  local id=${1:-} kind=${2:-} target=${3:-} value='' rev='' specs='' project spec='' reason='' doc out got
  [ "$#" -ge 3 ] || { usage >&2; exit 2; }
  shift 3
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --value) shift; value=${1:-} ;;
      --rev) shift; rev=${1:-} ;;
      --specs) shift; specs=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_id "$id" || die "move id is not [A-Za-z0-9._:-]{1,64}: $id"
  case "$kind" in
    order)
      valid_project "$target" || die "order names a project owner/repo, got: $target"
      case "$rev" in ''|*[!0-9]*) die "order needs --rev <N>" ;; esac
      project=$target
      ;;
    sooner|park|unpark|model|account|level)
      valid_spec "$target" || die "$kind names a spec owner/repo#N, got: $target"
      spec=$target project=${target%%#*}
      ;;
    *) die "unknown move kind: $kind" ;;
  esac
  case "$kind" in
    model) reason=$(refuse_model "$value") ;;
    account) got=$(resolve_account "$value") || reason=$got ;;
    level) reason=$(refuse_level "$value") ;;
  esac
  # A value that could be a secret reference is never kept in the record.
  case "$kind:$value" in
    account:*[!A-Za-z0-9.-]*|model:*://*|level:*[!a-z]*) value='' ;;
  esac
  lock
  doc=$(load) || exit 1
  if printf '%s' "$doc" | jq -e --arg id "$id" '.moves | any(.id == $id)' >/dev/null; then
    printf 'duplicate\n'
    return 0
  fi
  if [ -z "$reason" ]; then
    case "$kind" in
      model) reason=$(refuse_pair "$value" "$(setting_of "$doc" "$spec" account)") ;;
      account) reason=$(refuse_pair "$(setting_of "$doc" "$spec" model)" "$value") ;;
      level) reason=$(refuse_level_change "$doc" "$spec" "$value") ;;
    esac
  fi
  if [ "$kind" = order ]; then
    local standing
    standing=$(printf '%s' "$doc" | jq -r --arg p "$project" '.order[$p].rev // -1')
    if [ "$rev" -le "$standing" ]; then
      reason="revision $rev is not newer than the standing revision $standing for $project; ignored"
    fi
  fi
  out=$(printf '%s' "$doc" | jq -c \
    --arg id "$id" --arg kind "$kind" --arg spec "$spec" --arg project "$project" \
    --arg value "$value" --arg rev "$rev" --arg specs "$specs" --arg reason "$reason" --arg at "$(now)" '
    ((.moves | map(.seq) | max // 0) + 1) as $seq
    | ($specs | split(",") | map(select(. != "") | if startswith("#") then $project + . else . end)) as $list
    | ({id: $id, kind: $kind, spec: (if $spec == "" then null else $spec end), project: $project,
       state: (if $reason == "" then "received" else "refused" end),
       received_at: $at, applied_at: (if $reason == "" then null else $at end),
       reason: (if $reason == "" then null else $reason end), seq: $seq}
      + (if $value != "" then {value: $value} else {} end)
      + (if $rev != "" then {rev: ($rev | tonumber), specs: $list} else {} end)) as $move
    # A newer move of the same kind on the same spec replaces an open older one.
    | .moves |= map(if $reason == "" and .state == "received" and .kind == $kind and .spec == $move.spec
                       and $kind != "order" and $kind != "park" and $kind != "unpark"
                    then .state = "refused" | .applied_at = $at | .reason = "superseded by " + $id else . end)
    | .moves += [$move]
    | if $kind == "order" and $reason == "" then
        # The older order that never reached dispatch is replaced.
        .moves |= map(if .kind == "order" and .project == $project and .state == "received" and .id != $id
                      then .state = "refused" | .applied_at = $at | .reason = "replaced by revision " + $rev else . end)
        | .order[$project] = {rev: ($rev | tonumber), specs: ($list | map(sub("^.*#"; "") | tonumber)), move: $id, used_rev: null}
      else . end') || die "could not record the move"
  store "$out"
  if [ -n "$reason" ]; then printf 'refused %s\n' "$reason"; else printf 'received\n'; fi
}

mark() {  # <id> <made|refused> <reason> <hold-item>
  local id=$1 to=$2 reason=$3 hold=$4 doc cur out
  valid_id "$id" || die "bad move id: $id"
  lock
  doc=$(load) || exit 1
  cur=$(printf '%s' "$doc" | jq -r --arg id "$id" '.moves[] | select(.id == $id) | .state')
  [ -n "$cur" ] || die "no move $id"
  if [ "$cur" = "$to" ]; then printf '%s\n' "$to"; return 0; fi
  [ "$cur" = received ] || die "move $id is already $cur; it is not changed to $to"
  out=$(printf '%s' "$doc" | jq -c --arg id "$id" --arg to "$to" --arg reason "$reason" --arg hold "$hold" --arg at "$(now)" '
    .moves |= map(if .id == $id then
        .state = $to | .applied_at = $at | .reason = (if $reason == "" then null else $reason end)
        | (if $hold != "" then .hold_item = $hold else . end)
      else . end)') || die "could not mark the move"
  store "$out"
  printf '%s\n' "$to"
}

cmd_made() {
  local id=${1:-} hold=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --hold-item) shift; hold=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  mark "$id" made '' "$hold"
}

cmd_refused() {
  [ "$#" -eq 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
  mark "$1" refused "$2" ''
}

# The one order every pick and every start for room follows. Input: an array
# of candidates {key, spec, project, since, sooner, jpos}: sooner is the
# earliest open Sooner on the spec as [received_at, seq], or null; jpos is the
# spec's place in its project's standing order, or null. $list is the Lead
# Advisor's list in force, or []. Josh's Sooners come first, earliest first.
# Then every spec in a standing order or on the list: the list decides which
# project each place goes to, and inside a project the standing order decides
# which spec takes it, then the list. The rest go last, longest wait first.
# Output: the keys, first to last.
# shellcheck disable=SC2016 # jq program
RANK_JQ='
  def rank($list):
    ($list | to_entries | map({key: .value, value: .key}) | from_entries) as $lpos
    | map(. + {lpos: $lpos[.spec // ""]}) as $all
    | ($all | map(select(.review == true)) | sort_by(.since, .key)) as $g0
    | ($all | map(select(.review != true))) as $c
    | ($c | map(select(.sooner != null)) | sort_by(.sooner, .since, .key)) as $g1
    | ($c | map(select(.sooner == null and (.jpos != null or .lpos != null)))) as $g2
    | ($c | map(select(.sooner == null and .jpos == null and .lpos == null)) | sort_by(.since, .key)) as $g3
    | ($g2 | group_by(.project)
       | map({key: .[0].project, value: sort_by(.jpos // 1e9, .lpos // 1e9, .since, .key)}) | from_entries) as $pools
    | (reduce ($g2 | sort_by(.lpos // 1e9, .since, .key) | .[].project) as $p
        ({out: [], n: {}}; .out += [$pools[$p][.n[$p] // 0]] | .n[$p] = ((.n[$p] // 0) + 1))).out as $mid
    | ($g0 + $g1 + $mid + $g3) | map(.key);
  def sooner_of($s): [.moves[] | select(.kind == "sooner" and .state == "received" and .spec == $s)]
    | sort_by(.received_at, .seq) | first | if . == null then null else [.received_at, .seq] end;
  def jpos_of($p; $s): (.order[$p].specs // []) | index($s | sub("^.*#"; "") | tonumber);'

# The Lead Advisor's list in force (bin/fm-advisor-order.sh read), read once.
advisor_read() { "$SCRIPT_DIR/fm-advisor-order.sh" read 2>/dev/null || printf '{"use":"none","reason":"unread"}\n'; }

cmd_pick() {
  local project=${1:-} record=1 doc out first advisor
  local -a skips=() eligible=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --skip) shift; skips+=("${1:-}") ;;
      --no-record) record=0 ;;
      --) shift; eligible=("$@"); break ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_project "$project" || die "pick names a project owner/repo, got: $project"
  local s
  for s in "${eligible[@]+"${eligible[@]}"}"; do valid_spec "$s" || die "not a spec: $s"; done
  # The Bridge is read before the lock, so a slow answer holds up no write.
  advisor=$(advisor_read)
  lock
  doc=$(load) || exit 1
  local elig_json skip_json
  elig_json=$(printf '%s\n' "${eligible[@]+"${eligible[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')
  skip_json=$(printf '%s\n' "${skips[@]+"${skips[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')
  out=$(printf '%s' "$doc" | jq -c --arg p "$project" --argjson elig "$elig_json" --argjson skips "$skip_json" \
      --argjson adv "$advisor" --arg at "$(now)" "$RANK_JQ"'
    (if $adv.use == "list" then $adv.specs else [] end) as $list
    | (if $adv.use == "list" then {used_revision: $adv.revision, reason: null}
       else {used_revision: null, reason: $adv.reason} end) as $used
    | . as $doc
    | ($elig | reduce .[] as $s ([]; if index($s) then . else . + [$s] end)) as $uniq
    | ($uniq | to_entries | map(.value as $s | {key: $s, spec: $s, project: $p, since: .key,
         sooner: ($doc | sooner_of($s)), jpos: ($doc | jpos_of($p; $s))}) | rank($list)) as $ranked
    | {ranked: $ranked, doc: (
        .moves |= map(. as $m | if $m.kind == "sooner" and $m.state == "received" and $m.project == $p
                         then ([$skips[] | select(startswith($m.spec + "="))] | .[0]) as $hit
                              | if $hit then .reason = ($hit | sub("^[^=]*="; "")) else . end
                         else . end)
        | .advisor = ((.advisor // {}) | with_entries(select(.value.at > ($at | fromdateiso8601 - 172800 | todate))))
        | reduce $ranked[] as $s (.; .advisor[$s] = ($used + {at: $at}))
        | (if .order[$p] != null and ($ranked | length) > 0 then
             .order[$p].used_rev = .order[$p].rev
             | (.order[$p].move) as $mid
             | .moves |= map(if .id == $mid and .state == "received" then .state = "made" | .applied_at = $at else . end)
           else . end))}') || die "could not rank the eligible specs"
  first=$(printf '%s' "$out" | jq -r '.ranked[]') || die "could not rank the eligible specs"
  if [ "$record" -eq 1 ]; then
    out=$(printf '%s' "$out" | jq -c .doc) || die "could not rank the eligible specs"
    store "$out"
  fi
  [ -z "$first" ] || printf '%s\n' "$first"
}

# rank <advisor-json>: the builds waiting for room across this Mac's homes
# (bin/fm-start-queue.sh), one JSON object per line on stdin: {key, spec, since,
# moves, review}, spec "" when the build names none and moves the path of its own
# home's state/moves.json. Prints the keys first to last, reviews first. It only reads.
cmd_rank() {
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  local line spec moves list='[]' c cands='[]'
  if printf '%s' "$1" | jq -e '.use == "list"' >/dev/null 2>&1; then list=$(printf '%s' "$1" | jq -c .specs); fi
  while IFS= read -r line; do
    spec=$(printf '%s' "$line" | jq -r '.spec // ""') || continue
    moves=$(printf '%s' "$line" | jq -r '.moves // ""')
    c=$(printf '%s' "$line" | jq -c '. + {project: (.spec | sub("#.*"; "")), sooner: null, jpos: null}')
    if valid_spec "$spec" && [ -s "$moves" ]; then
      c=$(jq -c --argjson c "$c" "$RANK_JQ"' $c + {sooner: sooner_of($c.spec), jpos: jpos_of($c.project; $c.spec)}' "$moves" 2>/dev/null) || c=$(printf '%s' "$line" | jq -c '. + {project: (.spec | sub("#.*"; "")), sooner: null, jpos: null}')
    fi
    cands=$(jq -cn --argjson a "$cands" --argjson c "$c" '$a + [$c]')
  done
  jq -rn --argjson c "$cands" --argjson list "$list" "$RANK_JQ"' $c | rank($list) | .[]'
}

# started <spec>: the spec's build has really started (bin/fm-spawn.sh, fresh
# launches only). Its open Sooners are made now, and not before, so a launch
# refused for room keeps them. What the pick for it used is reported to the
# Bridge once, in the background: FM_ADVISOR_PICK ({used_revision, reason}) when
# the start passes it (a start for room, or a fresh start's check of the line),
# else what the last pick recorded.
cmd_started() {
  if [ "$#" -ne 1 ] || ! valid_spec "$1"; then usage >&2; exit 2; fi
  local doc out used=''
  [ -f "$FILE" ] || [ -n "${FM_ADVISOR_PICK:-}" ] || return 0
  if [ -f "$FILE" ]; then
    lock
    doc=$(load) || exit 1
    used=$(printf '%s' "$doc" | jq -c --arg s "$1" '.advisor[$s] // empty')
    out=$(printf '%s' "$doc" | jq -c --arg s "$1" --arg at "$(now)" '
      .moves |= map(if .kind == "sooner" and .state == "received" and .spec == $s
                    then .state = "made" | .applied_at = $at | .reason = null else . end)
      | if .advisor then del(.advisor[$s]) else . end') || die "could not mark $1 started"
    [ "$out" = "$(printf '%s' "$doc" | jq -c .)" ] || store "$out"
    unlock
  fi
  used=${FM_ADVISOR_PICK:-$used}
  [ -n "$used" ] || return 0
  ( "$SCRIPT_DIR/fm-advisor-order.sh" report "$1" \
      "$(printf '%s' "$used" | jq -r '.used_revision // ""' 2>/dev/null)" \
      "$(printf '%s' "$used" | jq -r '.reason // ""' 2>/dev/null)" </dev/null >/dev/null 2>&1 & )
}

cmd_touch() {  # refresh written_at, creating the empty record when there is none
  local doc
  lock
  doc=$(load) || exit 1
  store "$doc"
}

cmd_retire_park() {  # <park-move-id>: its hold is lifted, so no later unpark lifts it again
  local doc
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  lock
  doc=$(load) || exit 1
  doc=$(printf '%s' "$doc" | jq -c --arg id "$1" '.moves |= map(if .id == $id then .unparked = true else . end)') \
    || die "could not note the park's lifted hold"
  store "$doc"
}

setting_of() {  # <document> <spec> <model|account|level>: the value in force, or nothing
  printf '%s' "$1" | jq -r --arg s "$2" --arg k "$3" \
    '[.moves[] | select(.kind == $k and .spec == $s and .state != "refused")] | sort_by(.seq) | last | .value // empty'
}

# The spec's review level. GitHub reads a repository name in any case, and a
# pull request may spell it another way than the note did, so this does too.
level_of() {  # <document> <spec>
  printf '%s' "$1" | jq -r --arg s "$2" \
    '[.moves[] | select(.kind == "level" and (.spec | ascii_downcase) == ($s | ascii_downcase) and .state != "refused")]
     | sort_by(.seq) | last | .value // "standard"'
}

cmd_level() {
  local spec=${1:-} review=0 doc level out
  case "$#:${2:-}" in 1:) ;; 2:--review) review=1 ;; *) usage >&2; exit 2 ;; esac
  valid_spec "$spec" || die "level names a spec owner/repo#N, got: $spec"
  [ "$review" = 0 ] || lock
  doc=$(load) || exit 1
  level=$(level_of "$doc" "$spec") || level=
  level_rank "$level" >/dev/null || die "the level of $spec could not be read from $FILE"
  if [ "$review" = 1 ]; then
    out=$(printf '%s' "$doc" | jq -c --arg s "$spec" --arg at "$(now)" '
      .moves |= map(if .kind == "level" and .state == "received" and (.spec | ascii_downcase) == ($s | ascii_downcase)
                    then .state = "made" | .applied_at = $at | .reason = null else . end)
      | .reviews[$s] //= $at') || die "could not note the review"
    store "$out"
  fi
  printf '%s\n' "$level"
}

cmd_review_started() {
  local doc out
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  valid_spec "$1" || die "review-started names a spec owner/repo#N, got: $1"
  lock
  doc=$(load) || exit 1
  out=$(printf '%s' "$doc" | jq -c --arg s "$1" --arg at "$(now)" '.reviews[$s] //= $at') || die "could not note the review"
  store "$out"
}

heavy_open() {  # <document>
  printf '%s' "$1" | jq -r '[.moves[] | select(.kind == "level" and .state != "refused") | .spec |= ascii_downcase]
    | group_by(.spec) | .[] | sort_by(.seq) | last | select(.value == "heavy") | .spec'
}

cmd_heavy_open() {
  local doc
  doc=$(load) || exit 1
  heavy_open "$doc" || die "the levels could not be read from $FILE"
}

# Tell main once that builds wait on an account this low. The reset is read to
# the hour, because two readings of one reset can differ by a second. Call it
# with the lock held, with the reading account_reading gave.
tell_low() {  # <account id> <reading> <spec> <why>
  local told="$STATE/.account-low-told" key
  key="$1 $(jq -rn --arg t "${2#* }" '$t | sub("\\.[0-9]+"; "") | (fromdateiso8601 + 1800) / 3600 | floor')" || return 0
  ! grep -qxF -- "$key" "$told" 2>/dev/null || return 0
  fm_wake_append check "account-low:${key/ /:}" \
    "check: account-low - $3 waits: $4; ask the captain on a card whether to wait for the reset or pick another account, because no other account is used without that pick" \
    2>/dev/null || return 0
  { tail -n 50 "$told" 2>/dev/null; printf '%s\n' "$key"; } > "$told.tmp.$$" && mv -f "$told.tmp.$$" "$told"
}

# The account's `<remaining> <reset>` when it is too low to start a session on,
# by this home's last reading of it at LIMITS_NOW; returns 1 when it is not
# known to be.
account_reading() {  # <entry>
  fm_claude_limits_account_low "$STATE" "$CONFIG" "$1" "$LIMITS_NOW"
}

# Why that reading is too low, under that account's line in the rule in force
# at LIMITS_NOW.
account_low() {  # <account id> <reading> <entry>
  printf 'account %s has %s%% of its week left, under the %s%% a start needs, until about %s' \
    "$1" "${2%% *}" "$(fm_claude_limits_line "$CONFIG" "$LIMITS_NOW" "$STATE" "$3")" "$(fm_claude_limits_central "${2#* }")"
}

cmd_floor() {
  local doc id entry low reading
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  [ -e "$FILE" ] || return 1
  lock
  doc=$(load) || exit 1
  id=$(setting_of "$doc" "$1" account)
  [ -n "$id" ] && entry=$(resolve_account "$id" legacy) || return 1
  reading=$(account_reading "$entry") || return 1
  low=$(account_low "$id" "$reading" "$entry")
  tell_low "$id" "$reading" "$1" "$low"
  printf '%s\n' "$low"
}

cmd_setting() {
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  case "$2" in model|account|level) ;; *) die "setting is model, account or level: $2" ;; esac
  local doc
  doc=$(load) || exit 1
  setting_of "$doc" "$1" "$2"
}

# The launch of a spec's worker, fresh or relaunched, applies the model and
# account its moves set (bin/fm-spawn.sh and bin/fm-control.sh call this).
cmd_launch() {  # <spec> <harness> <model> <account> [--despite-limits]
  local spec=${1:-} harness=${2:-} model=${3:-} account=${4:-} low reading doc set_model set_account harnesses reason out ids entry
  case "$#:${5:-}" in 4:|5:--despite-limits) ;; *) usage >&2; exit 2 ;; esac
  valid_spec "$spec" || die "launch names a spec owner/repo#N, got: $spec"
  [ -f "$FILE" ] || { printf 'model=%s\naccount=%s\n' "$model" "$account"; return 0; }
  lock
  doc=$(load) || exit 1
  set_model=$(setting_of "$doc" "$spec" model)
  set_account=$(setting_of "$doc" "$spec" account)
  if [ -n "$set_model" ]; then
    reason=$(refuse_model "$set_model")
    [ -z "$reason" ] || die "the model move for $spec set $set_model, which no longer applies: $reason; launch refused"
    if [ -f "$CONFIG/crew-dispatch.json" ]; then
      harnesses=$(model_harnesses "$set_model") || die "config/crew-dispatch.json is unreadable; launch refused"
      printf '%s\n' "$harnesses" | grep -qxF "$harness" \
        || die "the model move for $spec set $set_model, which this home's dispatch rules run on $(printf '%s' "$harnesses" | paste -sd, -), not $harness; launch it with --harness $(printf '%s\n' "$harnesses" | sed -n 1p)"
    fi
    model=$set_model
  fi
  if [ -n "$set_account" ]; then
    [ "$harness" = claude ] || die "the account move for $spec set Claude account $set_account, and this launch is on $harness; launch it on claude"
    entry=$(resolve_account "$set_account" legacy) || die "the account move for $spec set an account that no longer applies: $entry; launch refused"
    if [ -z "${5:-}" ] && reading=$(account_reading "$entry"); then
      low=$(account_low "$set_account" "$reading" "$entry")
      tell_low "$set_account" "$reading" "$spec" "$low"
      printf 'fm-moves: %s waits: %s. Ask the captain on a card: wait for the reset, or pick another account. No other account is used without that pick\n' "$spec" "$low" >&2
      exit 75
    fi
    account=$entry
  fi
  # The setting is in force from this launch on, so its open move is made.
  ids=$(printf '%s' "$doc" | jq -c --arg s "$spec" '
    [["model", "account", "level"][] as $k | [.moves[] | select(.kind == $k and .state != "refused"
        and (.spec == $s or ($k == "level" and (.spec | ascii_downcase) == ($s | ascii_downcase))))]
     | sort_by(.seq) | last // empty | select(.state == "received") | .id]')
  if [ "$ids" != '[]' ]; then
    out=$(printf '%s' "$doc" | jq -c --argjson ids "$ids" --arg at "$(now)" '
      .moves |= map(if (.id as $i | $ids | index($i)) then .state = "made" | .applied_at = $at | .reason = null else . end)') \
      || die "could not mark the settings made"
    store "$out"
  fi
  printf 'model=%s\naccount=%s\n' "$model" "$account"
}

cmd_list() {
  local state='' kind=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --state) shift; state=${1:-} ;;
      --kind) shift; kind=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  local doc
  doc=$(load) || exit 1
  printf '%s' "$doc" | jq -c --arg st "$state" --arg k "$kind" \
    '.moves[] | select(($st == "" or .state == $st) and ($k == "" or .kind == $k))'
}

cmd_order() {
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  local doc
  doc=$(load) || exit 1
  printf '%s' "$doc" | jq -r --arg p "$1" '.order[$p] // empty | "rev \(.rev)", (.specs[] | $p + "#" + tostring)'
}

case "${1:-}" in
  record) shift; cmd_record "$@" ;;
  made) shift; cmd_made "$@" ;;
  refused) shift; cmd_refused "$@" ;;
  pick) shift; cmd_pick "$@" ;;
  rank) shift; cmd_rank "$@" ;;
  started) shift; cmd_started "$@" ;;
  touch) shift; cmd_touch ;;
  retire-park) shift; cmd_retire_park "$@" ;;
  setting) shift; cmd_setting "$@" ;;
  level) shift; cmd_level "$@" ;;
  review-started) shift; cmd_review_started "$@" ;;
  heavy-open) shift; cmd_heavy_open ;;
  floor) shift; cmd_floor "$@" ;;
  launch) shift; cmd_launch "$@" ;;
  list) shift; cmd_list "$@" ;;
  order) shift; cmd_order "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
