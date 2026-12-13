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
#       kind is order, sooner, park, unpark, model or account. Prints
#       `received`, `refused <reason>`, or `duplicate`. A move id already
#       recorded changes nothing. An order for a project whose standing
#       revision is the same or newer is refused as old; a model that is not
#       allowed or an account not in config/claude-accounts is refused.
#   fm-moves.sh made <move-id> [--hold-item <task-id>]
#   fm-moves.sh refused <move-id> <reason>
#       Mark a move. Both are idempotent for a move already in that state, and
#       refuse to change a move that has reached the other.
#   fm-moves.sh pick <owner/repo> [--skip <spec>=<reason>]... [--no-record] -- <eligible spec>...
#       Main's dispatch step. <eligible spec> are the specs the existing gates
#       (start-when, blockers, account floor, capacity and lanes) let through,
#       as owner/repo#N, in the order main would otherwise take them. Prints
#       them one per line in priority order: specs with an open Sooner first, in
#       the order the Sooners were made, then the project's standing order, then
#       the rest. Recording marks the standing order's move made with the
#       revision used, marks the Sooner `made` when its spec comes out first,
#       and notes the reason beside a Sooner whose spec was skipped.
#   fm-moves.sh touch
#       Rewrite the file with a fresh written_at (the holds refresh calls it).
#   fm-moves.sh retire-park <park-move-id>
#       Note that a park's hold has been lifted, so a later unpark leaves it alone.
#   fm-moves.sh setting <owner/repo#N> <model|account>
#       The value in force for every later launch of that spec, the first
#       included (the latest move that was not refused), or nothing.
#   fm-moves.sh list [--state received|made|refused] [--kind <kind>]
#       The moves, one JSON object per line.
#   fm-moves.sh order <owner/repo>
#       The project's standing order: `rev <N>` then one spec per line.
#
# state/moves.json is {"v":1,"moves":[...],"order":{"<owner/repo>":{"rev":N,
# "specs":[...],"move":"<id>","used_rev":N|null}}}. Each move has id, kind,
# spec, project, state (received, made or refused), repo, at (when it last changed), received_at, applied_at (or
# null), reason (or null), seq, and its kind's fields (value, rev, specs,
# hold_item). Written atomically under a lock, so a handler and main's dispatch
# never lose each other's write.
#
# Exit status: 0 done; 1 the operation was refused or failed (reason on stderr); 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
FILE="$STATE/moves.json"

command -v jq >/dev/null 2>&1 || { echo "fm-moves: jq is required" >&2; exit 1; }
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
die() { printf 'fm-moves: %s\n' "$*" >&2; exit 1; }

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

LOCKED=0
lock() {
  mkdir -p "$STATE" || die "cannot create $STATE"
  fm_lock_acquire_wait "$STATE/.moves.lock" || die "cannot lock state/moves.json"
  LOCKED=1
  trap unlock EXIT
}
unlock() { [ "$LOCKED" -eq 0 ] || fm_lock_release "$STATE/.moves.lock" || true; LOCKED=0; }

load() {  # print the current document
  if [ -s "$FILE" ]; then
    jq -e '.v == 1 and (.moves | type == "array") and (.order | type == "object")' "$FILE" >/dev/null 2>&1 \
      || die "$FILE is not a moves record; leaving it alone"
    cat "$FILE"
  else
    printf '{"v":1,"moves":[],"order":{}}\n'
  fi
}

store() {  # read the new document on stdin
  local tmp="$FILE.tmp.$$"
  if ! { jq -c --arg at "$(now)" '.written_at = $at | .moves |= map(.repo = .project | .at = (.applied_at // .received_at))' > "$tmp" && mv -f "$tmp" "$FILE"; }; then rm -f "$tmp"; die "cannot write $FILE"; fi
}

valid_spec() { [[ $1 =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\#[0-9]+$ ]]; }
valid_project() { [[ $1 =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; }
valid_id() { [[ $1 =~ ^[A-Za-z0-9._:-]{1,64}$ ]]; }

# A model a move may set: a plain model id, and never a Fable model.
refuse_model() {  # <value> -> reason on stdout when refused
  case "$1" in
    ''|*[!A-Za-z0-9._:-]*) printf 'not a model name'; return 0 ;;
  esac
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *fable*) printf 'a Fable model is never set by a move; the captain approves Fable in the spec'"'"'s Models line' ;;
  esac
}

# An account a move may set: one declared in config/claude-accounts.
refuse_account() {  # <value> -> reason on stdout when refused
  local list="$CONFIG/claude-accounts" line entry
  if [ ! -f "$list" ]; then printf 'this home declares no config/claude-accounts'; return 0; fi
  while IFS= read -r line || [ -n "$line" ]; do
    entry=${line#default }
    [ -n "$entry" ] && [ "$entry" = "$1" ] && return 0
  done < "$list"
  printf '%s is not an account in config/claude-accounts' "$1"
}

cmd_record() {
  local id=${1:-} kind=${2:-} target=${3:-} value='' rev='' specs='' project spec='' reason='' doc out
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
    sooner|park|unpark|model|account)
      valid_spec "$target" || die "$kind names a spec owner/repo#N, got: $target"
      spec=$target project=${target%%#*}
      ;;
    *) die "unknown move kind: $kind" ;;
  esac
  case "$kind" in
    model) reason=$(refuse_model "$value") ;;
    account) reason=$(refuse_account "$value") ;;
  esac
  lock
  doc=$(load)
  if printf '%s' "$doc" | jq -e --arg id "$id" '.moves | any(.id == $id)' >/dev/null; then
    printf 'duplicate\n'
    return 0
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
  printf '%s' "$out" | store
  if [ -n "$reason" ]; then printf 'refused %s\n' "$reason"; else printf 'received\n'; fi
}

mark() {  # <id> <made|refused> <reason> <hold-item>
  local id=$1 to=$2 reason=$3 hold=$4 doc cur out
  valid_id "$id" || die "bad move id: $id"
  lock
  doc=$(load)
  cur=$(printf '%s' "$doc" | jq -r --arg id "$id" '.moves[] | select(.id == $id) | .state')
  [ -n "$cur" ] || die "no move $id"
  if [ "$cur" = "$to" ]; then printf '%s\n' "$to"; return 0; fi
  [ "$cur" = received ] || die "move $id is already $cur; it is not changed to $to"
  out=$(printf '%s' "$doc" | jq -c --arg id "$id" --arg to "$to" --arg reason "$reason" --arg hold "$hold" --arg at "$(now)" '
    .moves |= map(if .id == $id then
        .state = $to | .applied_at = $at | .reason = (if $reason == "" then null else $reason end)
        | (if $hold != "" then .hold_item = $hold else . end)
      else . end)') || die "could not mark the move"
  printf '%s' "$out" | store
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

cmd_pick() {
  local project=${1:-} record=1 doc out first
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
  lock
  doc=$(load)
  # Sooners ahead, the standing order next, then the rest as given.
  local elig_json skip_json
  elig_json=$(printf '%s\n' "${eligible[@]+"${eligible[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')
  skip_json=$(printf '%s\n' "${skips[@]+"${skips[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')
  out=$(printf '%s' "$doc" | jq -c --arg p "$project" --argjson elig "$elig_json" --argjson skips "$skip_json" --arg at "$(now)" '
    ([.moves[] | select(.kind == "sooner" and .state == "received" and .project == $p and (.spec as $s | $elig | index($s)))]
       | sort_by(.seq) | map(.spec)) as $sooner
    | ((.order[$p].specs // []) | map($p + "#" + tostring)) as $order
    | ($sooner + ($order | map(select(. as $s | $elig | index($s)))) + $elig) as $all
    | ($all | reduce .[] as $s ([]; if index($s) then . else . + [$s] end)) as $ranked
    | {ranked: $ranked, doc: (
        (if ($ranked | length) > 0 and ($sooner | index($ranked[0])) then
           .moves |= map(if .kind == "sooner" and .state == "received" and .project == $p and .spec == $ranked[0]
                         then .state = "made" | .applied_at = $at | .reason = null else . end)
         else . end)
        | .moves |= map(. as $m | if $m.kind == "sooner" and $m.state == "received" and $m.project == $p
                           then ([$skips[] | select(startswith($m.spec + "="))] | .[0]) as $hit
                                | if $hit then .reason = ($hit | sub("^[^=]*="; "")) else . end
                           else . end)
        | (if .order[$p] != null and ($ranked | length) > 0 then
             .order[$p].used_rev = .order[$p].rev
             | (.order[$p].move) as $mid
             | .moves |= map(if .id == $mid and .state == "received" then .state = "made" | .applied_at = $at else . end)
           else . end))}') || die "could not rank the eligible specs"
  first=$(printf '%s' "$out" | jq -r '.ranked[]')
  [ "$record" -eq 0 ] || printf '%s' "$out" | jq -c .doc | store
  [ -z "$first" ] || printf '%s\n' "$first"
}

cmd_touch() {  # refresh written_at so the Bridge reads the file as current
  local doc
  [ -s "$FILE" ] || return 0
  lock
  doc=$(load)
  printf '%s' "$doc" | store
}

cmd_retire_park() {  # <park-move-id>: its hold is lifted, so no later unpark lifts it again
  local doc
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  lock
  doc=$(load)
  printf '%s' "$doc" | jq -c --arg id "$1" '.moves |= map(if .id == $id then .unparked = true else . end)' | store
}

cmd_setting() {
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  case "$2" in model|account) ;; *) die "setting is model or account: $2" ;; esac
  load | jq -r --arg s "$1" --arg k "$2" \
    '[.moves[] | select(.kind == $k and .spec == $s and .state != "refused")] | sort_by(.seq) | last | .value // empty'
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
  load | jq -c --arg st "$state" --arg k "$kind" \
    '.moves[] | select(($st == "" or .state == $st) and ($k == "" or .kind == $k))'
}

cmd_order() {
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  load | jq -r --arg p "$1" '.order[$p] // empty | "rev \(.rev)", (.specs[] | $p + "#" + tostring)'
}

case "${1:-}" in
  record) shift; cmd_record "$@" ;;
  made) shift; cmd_made "$@" ;;
  refused) shift; cmd_refused "$@" ;;
  pick) shift; cmd_pick "$@" ;;
  touch) shift; cmd_touch ;;
  retire-park) shift; cmd_retire_park "$@" ;;
  setting) shift; cmd_setting "$@" ;;
  list) shift; cmd_list "$@" ;;
  order) shift; cmd_order "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
