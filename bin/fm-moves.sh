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
#       them one per line in priority order: specs with an open Sooner first, in
#       the order the Sooners were made, then the project's standing order, then
#       the rest. Recording marks the standing order's move made with the
#       revision used, marks the Sooner `made` when its spec comes out first,
#       and notes the reason beside a Sooner whose spec was skipped.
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
#       level move stands. --review is a review round's own read: in the same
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
#   fm-moves.sh launch <owner/repo#N> <harness> <model> <account> [--despite-limits] [--task <id>]
#                [--brief-spec <spec>] [--project-dir <dir>] [--report-moved]
#       Called by every launch of the spec's worker (bin/fm-spawn.sh, fresh and
#       relaunched, and bin/fm-control.sh, both naming the task). For a
#       reserved spec it first takes any waiting delivery (receive) and then
#       runs the reservation check below; otherwise it prints `model=<m>` and
#       `account=<a>`: the values the
#       spec's moves set, else the ones given (either may be empty). Refuses
#       (exit 1, reason on stderr) a set model the dispatch rules do not run on
#       <harness>, a set account on a harness other than claude, and a setting
#       that is no longer allowed. The account printed is the list's own entry. Marks the open setting moves made,
#       a level move with them; with --report-moved, moved_model= and
#       moved_account= also say (1) whether a move set the value printed. Exits 75, changing nothing, when the set
#       account is under the start floor: the build waits for the captain's
#       choice and never moves to another account. --despite-limits skips that check.
#   fm-moves.sh reserve <owner/repo#N> --builder <home-dir> --task <id> --repo <owner/repo>
#   fm-moves.sh unreserve <owner/repo#N>
#       In the tracking home: the spec is built by task <id> in <home-dir>, a
#       local Firstmate home reachable from this one (never a remote home or
#       another Mac), changing <repo>. A new reserve for the spec raises its
#       `rev` and supersedes the old; the same one again changes nothing.
#       unreserve retires it. Refused when <home-dir>'s installed version (its
#       checkout's bin/fm-moves.sh) lacks the marker below or cannot be read.
#   fm-moves.sh accept <owner/repo#N> --tracker <home-dir> --task <id> --repo <owner/repo>
#   fm-moves.sh unaccept <owner/repo#N>
#       In the building home: take that spec's choices from <home-dir> for task
#       <id>, whose brief here must name the spec. A changed acceptance drops
#       the old receipt; unaccept drops both. Refused, like reserve, when this
#       home's installed version ($FM_HOME/bin/fm-moves.sh) cannot check it.
#   fm-moves.sh forward
#       In the tracking home (the watcher runs it, and recording a setting move
#       for a reserved spec starts it): for each live reservation whose choices
#       or holds changed since they were last sent, read the issue (at most once
#       per FM_MOVES_FORWARD_READ_SECS, 20) and, once it is open with its
#       `build` label, commit one delivery to this record, then write it into
#       the building home's state/move-inbox/. The Release is the latest
#       addition of the label (one GraphQL read gives it and the body's last
#       edit): a body edited after it is no Release and refuses the
#       reservation. The body read at the first delivery is bound as the
#       reservation's Release: a later read with another body refuses the
#       reservation, a read without the label withdraws the Release, and a
#       later labelling of an unedited body is a fresh one. A committed delivery
#       missing from the inbox and not received is written again. A delivery
#       is acknowledged (`delivered`, also after `not-received`) only when
#       the building home's receipt carries its seq and digest; a refused one,
#       or one not taken within FM_MOVES_FORWARD_ACK_SECS (120), wakes this
#       home's firstmate once (`check: move-forward`).
#   fm-moves.sh receive
#       In the building home (the watcher and every launch run it): take the
#       deliveries in seq order. One the tracking home did not commit (its
#       record's seq and digest) is set aside as .uncommitted and changes
#       nothing. One that matches this home's acceptance and the tracking
#       home's live reservation, carries its release proof and names choices
#       this home can run (an account only when its entry here has the sha256
#       the delivery gives) is recorded as the receipt and its moves are
#       recorded here under their own ids (`via`); any other is recorded as a
#       refused receipt with the reason and applies nothing. A repeated or
#       older delivery changes nothing. A delivery file is removed only after
#       its receipt is stored.
#   fm-moves.sh release-check <owner/repo#N> --task <id> [--copy <spec-copy.json>]
#                [--brief-spec <spec>] [--project-dir <dir>] [--model <m> --account <a>]
#       bin/fm-spawn.sh's recheck at start, after its fresh spec copy and the
#       lane admission lock: takes waiting deliveries, runs the guard, the
#       reservation check below and, for an accepted spec, the release proof
#       (the copy or one bounded read must be open, carry `build`, and have the
#       body the delivery was released with: the body's sha256 is compared with
#       the signed and delivered one, so a body edited and put back byte for
#       byte passes, and the edit-time check is forward's, at delivery). With --model/--account, the
#       model and account in force must still be the ones given, else it exits
#       75 (`choice` written to FM_MOVES_WAIT_FILE) so the start is made again
#       on the new choice.
#   fm-moves.sh guard --task <id> [--brief-spec <spec>] [--project-dir <dir>]
#       The guard alone, for a builder launch that names no spec. With no
#       readable record here and no brief spec, every other local home's
#       reservations are looked up by this home and <id>: one naming them, or a
#       record there that exists but cannot be read, refuses the launch.
#   The guard (launch, guard and release-check): a task this home accepted
#   builds that spec and no other; a spec the launch or its brief names that
#   this home reserves, or accepted for another task, is refused; a spec any
#   other local home reserves is refused unless the reservation names this
#   home and task and this home holds its acceptance, and any spec is refused
#   while another local home's record cannot be read; the accepted repository
#   must be the origin of --project-dir, forge host included (a reservation's
#   owner/repo is on github.com, where its spec is read). It runs with or
#   without a record here.
#   Another home's record cannot be read when its state/moves.json exists but
#   is empty, not JSON, not version 1 with a moves list, or has a reservations
#   section that is not a map whose every entry carries rev (and seq, when
#   present) as numbers and builder, builder_key, task, repo and state as
#   strings. An absent reservations section is no reservations, and unknown
#   extra fields are allowed. Every check that gates a start or a change
#   refuses on it: the guard, the launch check below, the building home's
#   receipt (refused with that reason) and the tracking home's delivery and
#   acknowledgement (nothing is sent or acknowledged, and the reservation's
#   reason says why). bin/fm-version.sh's rollback gate reads every home's
#   record the same way.
#   The mixed-version interlock: every write gives each spec with a live
#   reservation or an acceptance one model and one account move marked
#   `interlock` that the version before cannot apply, so its launch of that
#   spec refuses and it refuses new model or account moves for it; this
#   version ignores them, and they go when the reservation is retired or the
#   acceptance dropped. Those moves cannot reach a launch that names no spec or
#   spells it in another case, so the rollback itself is gated too:
#   bin/fm-version.sh refuses to give a home a version without the marker
#   below while it holds a live reservation or an acceptance, or another local
#   home's live reservation names it as the building home, or any of those
#   homes' records cannot be read.
# fm-version-capability: reserved-builds-v1
#   The launch check of a reserved spec: in the tracking home a launch of a
#   spec reserved for another home is refused (exit 1), Resume or not. In the
#   building home a launch of an accepted spec must name the accepted task and
#   is refused (exit 1) for a refused delivery, a tracking home's record that
#   cannot be read, a reservation the tracking home no longer holds for this
#   home and task, or this home's own choices differing from the tracking
#   home's; it waits (exit 75, `reserved` written to FM_MOVES_WAIT_FILE) with no
#   receipt yet, a receipt for an older reservation, a newer choice not yet
#   received, no tracking home's record, tracking holds that cannot be read,
#   or a hold on the spec in the tracking home's state/holds.json.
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
# first review started. A reserved build adds "reservations" (tracking home:
# {"<spec>":{rev, builder, builder_key, task, repo, at, state (pending, sent,
# delivered, refused, not-received or retired), seq, digest, content_digest,
# release (the Release first delivered under: {label, body_sha256, read_at,
# labeled_at, edited_at}),
# record (the committed delivery itself), read_at, sent_at, receipt_at,
# reason}}), "accepts" (building home:
# {"<spec>":{tracker, tracker_key, task, repo, at}}) and "receipts" (building
# home: {"<spec>":{seq, tracker_key, reservation_rev, task, repo, release:
# {label, body_sha256, read_at}, moves: [{kind, id, value}], holds, accounts
# ({<id>: sha256 of the tracking home's entry}), received_at, digest,
# refused}}); a home key is the cksum of the home's
# physical state directory, and the version before keeps all three untouched.
# A file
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
# shellcheck source=bin/fm-spec-snapshot-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-spec-snapshot-lib.sh"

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
        | if $choices == "" then del(.choices) else .choices = ($choices | fromjson) end
        # The mixed-version interlock: every spec with a live reservation or
        # an acceptance carries one model and one account move that the
        # version before cannot apply, newest of their kind, so its launch of
        # that spec refuses and it refuses to record a new model or account
        # move for it; this version ignores them (`interlock`). They are
        # rewritten on every store and go with the reservation or acceptance.
        | ([(.reservations // {}) | to_entries[] | select(.value.state != "retired") | .key]
           + [(.accepts // {}) | keys[]] | unique) as $locked
        | .moves |= map(select((.interlock // false) | not))
        | reduce $locked[] as $s (.;
            (.moves | map(.seq // 0) | max // 0) as $m
            | ($s | sub("#.*$"; "")) as $p
            | .moves += [
                {id: ("interlock-model:" + ($s | ascii_downcase)), kind: "model", spec: $s, project: $p, repo: $p,
                 state: "made", value: "reserved-build", seq: ($m + 1), interlock: true,
                 received_at: $at, applied_at: $at, at: $at,
                 reason: "a reserved build launches only on a version that checks its reservation"},
                {id: ("interlock-account:" + ($s | ascii_downcase)), kind: "account", spec: $s, project: $p, repo: $p,
                 state: "made", value: "reserved-build", seq: ($m + 2), interlock: true,
                 received_at: $at, applied_at: $at, at: $at,
                 reason: "a reserved build launches only on a version that checks its reservation"}])' > "$tmp" \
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
  # A setting move for a spec reserved for another home goes on to it at once.
  case "$kind" in
    model|account|level)
      if [ -z "$reason" ] && [ -z "${FM_MOVES_NO_AUTO_FORWARD:-}" ] && [ -n "$(entry_of "$out" reservations "$spec")" ]; then
        ("$0" forward </dev/null >/dev/null 2>&1 &)
      fi ;;
  esac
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
  doc=$(load) || exit 1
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
  first=$(printf '%s' "$out" | jq -r '.ranked[]') || die "could not rank the eligible specs"
  if [ "$record" -eq 1 ]; then
    out=$(printf '%s' "$out" | jq -c .doc) || die "could not rank the eligible specs"
    store "$out"
  fi
  [ -z "$first" ] || printf '%s\n' "$first"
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

# GitHub reads a spec's repository in any case, so a setting is found under any
# spelling of it, as the reservation checks match it.
setting_of() {  # <document> <spec> <model|account|level>: the value in force, or nothing
  printf '%s' "$1" | jq -r --arg s "$2" --arg k "$3" \
    '[.moves[] | select(.kind == $k and ((.spec // "") | ascii_downcase) == ($s | ascii_downcase) and .state != "refused"
                         and ((.interlock // false) | not))]
     | sort_by(.seq) | last | .value // empty'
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

# Why that reading is too low, under the line of the rule in force at LIMITS_NOW.
account_low() {  # <account id> <reading>
  printf 'account %s has %s%% of its week left, under the %s%% a start needs, until about %s' \
    "$1" "${2%% *}" "$(fm_claude_limits_line "$CONFIG" "$LIMITS_NOW")" "$(fm_claude_limits_central "${2#* }")"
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
  low=$(account_low "$id" "$reading")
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
cmd_launch() {  # <spec> <harness> <model> <account> [--despite-limits] [--task <id>]
  local spec=${1:-} harness=${2:-} model=${3:-} account=${4:-} low reading doc set_model set_account harnesses reason out ids entry
  local despite='' task='' got rc bspec='' pdir='' report=''
  [ "$#" -ge 4 ] || { usage >&2; exit 2; }
  shift 4
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --despite-limits) despite=1 ;;
      --task) shift; task=${1:-} ;;
      --brief-spec) shift; bspec=${1:-} ;;
      --project-dir) shift; pdir=${1:-} ;;
      --report-moved) report=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_spec "$spec" || die "launch names a spec owner/repo#N, got: $spec"
  if [ ! -f "$FILE" ]; then
    # No record here: nothing is accepted, but another home's reservation of
    # the spec still stops a launch that is not its build.
    task_guard '{"v":1,"moves":[],"order":{}}' "$spec" "$task" "$bspec" "$pdir" || die "$WHY; launch refused"
    printf 'model=%s\naccount=%s\n' "$model" "$account"
    [ -z "$report" ] || printf 'moved_model=\nmoved_account=\n'
    return 0
  fi
  lock
  doc=$(load) || exit 1
  task_guard "$doc" "$spec" "$task" "$bspec" "$pdir" || die "$WHY; launch refused"
  # A reserved spec launches only on choices received from its tracking home
  # and still current there, and never in the tracking home itself.
  got=$(receive_doc "$doc") || exit 1
  if [ "$got" != "$doc" ]; then store "$got"; doc=$got; fi
  receive_settle "$doc"
  rc=0
  reserved_check "$doc" "$spec" "$task" || rc=$?
  if [ "$rc" -eq 75 ]; then
    [ -z "${FM_MOVES_WAIT_FILE:-}" ] || printf 'reserved\n' > "$FM_MOVES_WAIT_FILE" 2>/dev/null || true
    printf 'fm-moves: %s waits: %s\n' "$spec" "$WHY" >&2
    exit 75
  fi
  [ "$rc" -eq 0 ] || die "$WHY; launch refused"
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
    if [ -z "$despite" ] && reading=$(account_reading "$entry"); then
      low=$(account_low "$set_account" "$reading")
      tell_low "$set_account" "$reading" "$spec" "$low"
      printf 'fm-moves: %s waits: %s. Ask the captain on a card: wait for the reset, or pick another account. No other account is used without that pick\n' "$spec" "$low" >&2
      [ -z "${FM_MOVES_WAIT_FILE:-}" ] || printf 'limits\n' > "$FM_MOVES_WAIT_FILE" 2>/dev/null || true
      exit 75
    fi
    account=$entry
  fi
  # The setting is in force from this launch on, so its open move is made.
  ids=$(printf '%s' "$doc" | jq -c --arg s "$spec" '
    [["model", "account", "level"][] as $k | [.moves[] | select(.kind == $k and .state != "refused"
        and ((.spec // "") | ascii_downcase) == ($s | ascii_downcase) and ((.interlock // false) | not))]
     | sort_by(.seq) | last // empty | select(.state == "received") | .id]')
  if [ "$ids" != '[]' ]; then
    out=$(printf '%s' "$doc" | jq -c --argjson ids "$ids" --arg at "$(now)" '
      .moves |= map(if (.id as $i | $ids | index($i)) then .state = "made" | .applied_at = $at | .reason = null else . end)') \
      || die "could not mark the settings made"
    store "$out"
  fi
  printf 'model=%s\naccount=%s\n' "$model" "$account"
  # --report-moved: also say whether a move set each value printed.
  [ -z "$report" ] || printf 'moved_model=%s\nmoved_account=%s\n' \
    "$([ -n "$set_model" ] && printf 1)" "$([ -n "$set_account" ] && printf 1)"
}

# ---- Reserved builds: a spec tracked in one home and built in another ----
# (docs/configuration.md "Reserved builds"; the records are described in the
# header above.)

state_phys() { (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P); }
home_key() { printf '%s' "$1" | cksum | awk '{print $1}'; }  # <physical state dir>
own_key() { local p; p=$(state_phys "$STATE") || return 1; home_key "$p"; }
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
valid_task() { [[ $1 =~ ^[A-Za-z0-9._-]{1,80}$ ]]; }
epoch() { date +%s; }
sha_of() { shasum -a 256 | awk '{print $1}'; }

# The physical state directory of <home> when it is a local Firstmate home on
# this Mac reachable from this one (the same walk machine-wide records use);
# otherwise the reason, and 1. A remote home or another Mac never qualifies.
local_home_state() {  # <home-dir>
  local st s
  st=$(state_phys "$1/state") || { printf '%s has no state directory' "$1"; return 1; }
  if ! declare -F secondmate_registry_parse_line >/dev/null; then
    # shellcheck source=bin/fm-secondmate-registry-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  fi
  fm_local_firstmate_state_dirs "$STATE" || { printf '%s' "${FM_LOCAL_FIRSTMATE_ERROR:-the local homes could not be listed}"; return 1; }
  for s in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    if [ "$s" -ef "$st" ]; then printf '%s' "$st"; return 0; fi
  done
  printf '%s is not a local Firstmate home reachable from this one' "$1"
  return 1
}

# Another home's state/moves.json, read only. Returns 2 when there is none,
# and 1 when it cannot be read: empty, not JSON, not version 1 with a moves
# list, or a reservations section that is not a map of entries each carrying
# rev and seq (when present) as numbers and builder, builder_key, task, repo
# and state as strings. An absent (or null) reservations section is no
# reservations, and unknown extra fields are allowed, so the version before
# can still rewrite the file. Every caller that gates a start or a change
# treats 1 as a refusal.
read_other() {  # <state-dir>
  local f="$1/moves.json"
  [ -e "$f" ] || return 2
  [ -s "$f" ] && jq -e '.v == 1 and (.moves | type == "array")
    and (.reservations == null or (.reservations | type == "object" and all(.[];
      type == "object" and (.rev | type == "number") and (.seq == null or (.seq | type == "number"))
      and all(.builder, .builder_key, .task, .repo, .state; type == "string"))))' "$f" >/dev/null 2>&1 && cat "$f"
}

# The physical state directories of the local Firstmate homes reachable from
# this one, other than this one, one per line; nothing when they cannot be listed.
other_local_states() {
  local s
  if ! declare -F secondmate_registry_parse_line >/dev/null; then
    # shellcheck source=bin/fm-secondmate-registry-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  fi
  fm_local_firstmate_state_dirs "$STATE" 2>/dev/null || return 0
  for s in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    [ "$s" -ef "$STATE" ] || printf '%s\n' "$s"
  done
}

# The owner/repo of a project clone's origin, as a forge names it.
# The project's origin as <host>/<owner>/<repo>, the host in lower case: the
# origin URL as configured (an insteadOf alias is how it is fetched, not which
# repository it is), in https, ssh or scp form. Fails for a local path or a
# path that is not exactly <owner>/<repo>.
origin_repo() {  # <project-dir>
  local u host path
  u=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || u=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  case "$u" in
    *://*) u=${u#*://}; host=${u%%/*}; path=${u#*/}; [ "$path" != "$u" ] || return 1 ;;
    *:*) host=${u%%:*}; path=${u#*:}; case "$host" in */*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  host=${host##*@}; host=${host%%:*}
  case "$host" in '' | file | localhost | *[!A-Za-z0-9.-]*) return 1 ;; esac
  path=${path%/}; path=${path%.git}; path=${path#/}
  valid_project "$path" || return 1
  printf '%s/%s' "$(lc "$host")" "$path"
}

# Why <home>'s installed version cannot check a reservation, or nothing when it
# can: its checkout's bin/fm-moves.sh must carry the reserved-builds marker
# (the one bin/fm-version.sh's rollback gate reads). A version that cannot be
# read counts as too old.
reader_why() {  # <home-dir>
  local f="$1/bin/fm-moves.sh" rc=0
  grep -qx '# fm-version-capability: reserved-builds-v1' "$f" 2>/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) printf "%s's installed version predates reserved builds, so it cannot check a reservation; update it first" "$1" ;;
    *) printf "%s's installed version cannot be read (%s), so it counts as too old to check a reservation" "$1" "$f" ;;
  esac
}

# The guard of a launch that names no spec, in a home with no readable record:
# every other local home's reservations are looked up by this home and <task>.
# Sets WHY and returns 1 when one names them, or when a home's record exists
# but cannot be read (read_other) or looked up: it counts as a match.
lost_record_guard() {  # <task>
  local task=$1 ok row doc_o hit rc
  WHY=
  ok=$(own_key) || ok=
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    rc=0
    doc_o=$(read_other "$row") || rc=$?
    [ "$rc" -ne 2 ] || continue
    if [ "$rc" -ne 0 ] || ! hit=$(printf '%s' "$doc_o" | jq -er --arg k "$ok" --arg t "$task" \
        'first((.reservations // {}) | to_entries[] | select(.value.state != "retired" and .value.builder_key == $k and .value.task == $t) | .key) // ""'); then
      WHY="${row%/state}'s moves record cannot be read, so whether it reserves task $task for this home is unknown"
      return 1
    fi
    if [ -n "$hit" ]; then
      WHY="${row%/state} reserves task $task for this home to build $hit, and this home has no moves record holding its acceptance; restore state/moves.json or accept it again, and launch it with --spec $hit"
      return 1
    fi
  done < <(other_local_states)
  return 0
}

# The reservation guard of a builder launch, keyed on the task as well as the
# spec, with the lock held when this home has a record. Sets WHY and returns 1
# when the launch is not the reserved build it would have to be:
# - a task this home accepted builds that spec and no other (an absent or
#   different launch spec, `--spec none` included, is refused);
# - a spec the launch or its brief names that this home reserves for another
#   home, or accepted for another task, is refused;
# - a spec any other local home reserves is refused unless the reservation
#   names this home and task and this home still holds its acceptance (a lost
#   record grants nothing), and so is any spec while another local home's
#   record cannot be read (read_other), since it may reserve it;
# - the accepted repository must be the origin of the project being launched.
# Returns 0 otherwise, and at once for a launch that names no task.
task_guard() {  # <document> <spec or ''> <task> <brief spec or ''> <project dir or ''>
  local doc=$1 spec=$2 task=$3 bspec=$4 pdir=$5 acc k s a2 row rk rt rb ok origin seen='' doc_o rc
  local -a others=()
  WHY=
  [ -n "$task" ] || return 0
  acc=$(printf '%s' "$doc" | jq -c --arg t "$task" 'first((.accepts // {}) | to_entries[] | select(.value.task == $t)) // empty')
  if [ -n "$acc" ]; then
    k=$(printf '%s' "$acc" | jq -r .key)
    if [ "$(lc "$spec")" != "$(lc "$k")" ]; then
      WHY="task $task is accepted here to build $k, and this launch names ${spec:-no spec}; launch it with --spec $k"
      return 1
    fi
  fi
  ok=$(own_key) || ok=
  if [ -n "$spec$bspec" ]; then
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      rc=0
      doc_o=$(read_other "$row") || rc=$?
      [ "$rc" -ne 2 ] || continue
      if [ "$rc" -ne 0 ]; then
        WHY="${row%/state}'s moves record cannot be read, so whether it reserves ${spec:-$bspec} for another build is unknown"
        return 1
      fi
      others+=("$doc_o")
    done < <(other_local_states)
  fi
  for s in "$spec" "$bspec"; do
    [ -n "$s" ] || continue
    case " $seen " in *" $(lc "$s") "*) continue ;; esac
    seen="$seen $(lc "$s")"
    if entry_of "$doc" reservations "$s" | jq -e '.value.state != "retired"' >/dev/null 2>&1; then
      WHY="$s is reserved for task $(entry_of "$doc" reservations "$s" | jq -r .value.task) in another home; this home tracks it and does not build it"
      return 1
    fi
    a2=$(entry_of "$doc" accepts "$s")
    if [ -n "$a2" ] && [ "$(printf '%s' "$a2" | jq -r .value.task)" != "$task" ]; then
      WHY="$s is accepted here for task $(printf '%s' "$a2" | jq -r .value.task), not $task"
      return 1
    fi
    while IFS=$'\t' read -r rk rt rb; do
      [ -n "$rk" ] || continue
      if [ "$rk" = "$ok" ] && [ "$rt" = "$task" ]; then
        [ -n "$a2" ] && continue
        WHY="$s is reserved for this home's task $task, and this home holds no acceptance of it; accept it again before launching"
      else
        WHY="$s is reserved for task $rt in $rb; this launch is not that build"
      fi
      return 1
    done < <(for doc_o in "${others[@]+"${others[@]}"}"; do
               entry_of "$doc_o" reservations "$s" | jq -r 'select(.value.state != "retired") | [.value.builder_key, .value.task, .value.builder] | @tsv'
             done)
  done
  if [ -n "$acc" ] && [ -n "$pdir" ]; then
    origin=$(origin_repo "$pdir") || { WHY="the project being launched has no forge origin to check against $k's reservation"; return 1; }
    if [ "$(lc "$origin")" != "github.com/$(lc "$(printf '%s' "$acc" | jq -r .value.repo)")" ]; then
      WHY="task $task's reservation changes github.com/$(printf '%s' "$acc" | jq -r .value.repo), and this launch is in $origin"
      return 1
    fi
  fi
  return 0
}

# The entry of a spec-keyed map, matched in any case: prints {key, value} or nothing.
entry_of() {  # <document> <map> <spec>
  printf '%s' "$1" | jq -c --arg m "$2" --arg s "$(lc "$3")" \
    'first((.[$m] // {}) | to_entries[] | select(.key | ascii_downcase == $s)) // empty'
}

# The jq definition both homes judge choices by: for one spec, the latest move
# of each setting kind that is not refused, as {kind, id, value}.
# shellcheck disable=SC2016 # jq's own variables
JQ_LATEST='def latest($s): [.[] | select((.kind == "model" or .kind == "account" or .kind == "level")
    and ((.spec // "") | ascii_downcase) == $s and .state != "refused" and ((.interlock // false) | not))]
  | group_by(.kind) | map(sort_by(.seq) | last | {kind, id, value}) | sort_by(.kind);'

cmd_reserve() {
  local spec=${1:-} builder='' task='' repo='' st key doc out res why
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --builder) shift; builder=${1:-} ;;
      --task) shift; task=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_spec "$spec" || die "reserve names a spec owner/repo#N, got: $spec"
  valid_task "$task" || die "reserve needs --task <task-id>"
  valid_project "$repo" || die "reserve needs --repo <owner/repo>, the repository the build changes"
  [ -n "$builder" ] || die "reserve needs --builder <home-dir>"
  st=$(local_home_state "$builder") || die "cannot reserve $spec for $builder: $st"
  [ ! "$st" -ef "$STATE" ] || die "the building home is this home; a spec built where it is tracked needs no reservation"
  why=$(reader_why "${st%/state}")
  [ -z "$why" ] || die "cannot reserve $spec: $why"
  key=$(home_key "$st")
  lock
  doc=$(load) || exit 1
  res=$(entry_of "$doc" reservations "$spec")
  if [ -n "$res" ] && printf '%s' "$res" | jq -e --arg k "$key" --arg t "$task" --arg r "$repo" \
      '.value.state != "retired" and .value.builder_key == $k and .value.task == $t and .value.repo == $r' >/dev/null; then
    printf 'unchanged rev %s\n' "$(printf '%s' "$res" | jq -r .value.rev)"
    : > "$STATE/.move-forward"
    return 0
  fi
  out=$(printf '%s' "$doc" | jq -c --arg s "$spec" --argjson old "${res:-null}" --arg b "${st%/state}" --arg k "$key" \
    --arg t "$task" --arg r "$repo" --arg at "$(now)" '
    .reservations = ((.reservations // {}) | if $old then del(.[$old.key]) else . end)
    | .reservations[$s] = {rev: (($old.value.rev // 0) + 1), builder: $b, builder_key: $k, task: $t, repo: $r,
                           at: $at, state: "pending", seq: ($old.value.seq // 0), reason: null}') \
    || die "could not record the reservation"
  store "$out"
  : > "$STATE/.move-forward"
  printf 'reserved rev %s\n' "$(printf '%s' "$out" | jq -r --arg s "$spec" '.reservations[$s].rev')"
}

cmd_unreserve() {
  local doc res out
  { [ "$#" -eq 1 ] && valid_spec "$1"; } || { usage >&2; exit 2; }
  lock
  doc=$(load) || exit 1
  res=$(entry_of "$doc" reservations "$1")
  [ -n "$res" ] || { printf 'none\n'; return 0; }
  out=$(printf '%s' "$doc" | jq -c --argjson e "$res" --arg at "$(now)" \
    '.reservations[$e.key] |= (.state = "retired" | .at = $at)') || die "could not retire the reservation"
  store "$out"
  printf 'retired\n'
}

cmd_accept() {
  local spec=${1:-} tracker='' task='' repo='' st key doc out acc brief_spec why
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --tracker) shift; tracker=${1:-} ;;
      --task) shift; task=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_spec "$spec" || die "accept names a spec owner/repo#N, got: $spec"
  valid_task "$task" || die "accept needs --task <task-id>"
  valid_project "$repo" || die "accept needs --repo <owner/repo>, the repository the build changes"
  [ -n "$tracker" ] || die "accept needs --tracker <home-dir>"
  st=$(local_home_state "$tracker") || die "cannot accept $spec from $tracker: $st"
  [ ! "$st" -ef "$STATE" ] || die "the tracking home is this home; a spec built where it is tracked needs no acceptance"
  why=$(reader_why "$FM_HOME")
  [ -z "$why" ] || die "cannot accept $spec: $why"
  # Only work already prepared here is accepted: its brief names this spec.
  if ! declare -F fm_facts_brief_spec >/dev/null; then
    # shellcheck source=bin/fm-dispatch-facts-lib.sh
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-dispatch-facts-lib.sh"
  fi
  [ -f "$DATA/$task/brief.md" ] || die "task $task is not prepared in this home (no data/$task/brief.md)"
  brief_spec=$(fm_facts_brief_spec "$DATA/$task/brief.md") || brief_spec=
  [ "$(lc "$brief_spec")" = "$(lc "$spec")" ] \
    || die "task $task's brief names ${brief_spec:-no spec}, not $spec"
  key=$(home_key "$st")
  lock
  doc=$(load) || exit 1
  acc=$(entry_of "$doc" accepts "$spec")
  out=$(printf '%s' "$doc" | jq -c --arg s "$brief_spec" --argjson old "${acc:-null}" --arg h "${st%/state}" --arg k "$key" \
    --arg t "$task" --arg r "$repo" --arg at "$(now)" '
    ($old != null and $old.value.tracker_key == $k and $old.value.task == $t and $old.value.repo == $r) as $same
    | .accepts = ((.accepts // {}) | if $old then del(.[$old.key]) else . end)
    | .accepts[$s] = (if $same then $old.value else {tracker: $h, tracker_key: $k, task: $t, repo: $r, at: $at} end)
    # A receipt made under another acceptance grants nothing under this one.
    | if $same then . else .receipts = ((.receipts // {}) | with_entries(select(.key | ascii_downcase != ($s | ascii_downcase)))) end') \
    || die "could not record the acceptance"
  store "$out"
  mkdir -p "$STATE/move-inbox" || die "cannot create $STATE/move-inbox"
  printf 'accepted\n'
}

cmd_unaccept() {
  local doc out
  { [ "$#" -eq 1 ] && valid_spec "$1"; } || { usage >&2; exit 2; }
  lock
  doc=$(load) || exit 1
  out=$(printf '%s' "$doc" | jq -c --arg s "$(lc "$1")" '
    .accepts = ((.accepts // {}) | with_entries(select(.key | ascii_downcase != $s)))
    | .receipts = ((.receipts // {}) | with_entries(select(.key | ascii_downcase != $s)))') || die "could not drop the acceptance"
  store "$out"
  printf 'dropped\n'
}

# What the tracking home sends for one reservation, before the release proof:
# every setting move of the spec in record order (superseded ones included, so
# the order is kept) and the spec's current holds here.
delivery_content() {  # <document> <reservation entry> <holds document>
  printf '%s' "$1" | jq -cS --argjson e "$2" --argjson holds "$3" --arg tk "$(own_key)" --arg th "${STATE%/state}" '
    ($e.key | ascii_downcase) as $s
    | {v: 1, tracker: $th, tracker_key: $tk, reservation_rev: $e.value.rev, spec: $e.key,
       task: $e.value.task, repo: $e.value.repo,
       moves: ([.moves[] | select((.kind == "model" or .kind == "account" or .kind == "level")
                 and ((.spec // "") | ascii_downcase) == $s and ((.interlock // false) | not))
               | {id, kind, spec, value: (.value // null), state, reason: (.reason // null), seq}] | sort_by(.seq)),
       holds: [($holds.holds // [])[] | select(((.spec // "") | ascii_downcase) == $s and .hold_kind != "limits")
               | {item, hold_kind, move: (.move // null), held_at: (.held_at // null)}]}'
}

# delivery_content plus `accounts`: for each account id its moves name, the
# sha256 of the entry this home resolves it to, so the building home can tell
# that the same id names the same account there (an id is derived per home).
delivery_full() {  # <document> <reservation entry> <holds document>
  local out id entry map='{}'
  out=$(delivery_content "$1" "$2" "$3") || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    entry=$(resolve_account "$id" legacy) || continue
    map=$(printf '%s' "$map" | jq -c --arg i "$id" --arg h "$(printf '%s' "$entry" | sha_of)" '.[$i] = $h')
  done < <(printf '%s' "$out" | jq -r '[.moves[] | select(.kind == "account" and (.value | type) == "string") | .value] | unique | .[]')
  printf '%s' "$out" | jq -cS --argjson a "$map" '. + {accounts: $a}'
}

# Why <id> does not name, in this home, the account the tracking home's
# delivery means by it (its entry's sha256 in `accounts`), or nothing.
account_mismatch() {  # <id> <accounts map json>
  local entry want
  want=$(printf '%s' "$2" | jq -r --arg i "$1" '.[$i] // empty' 2>/dev/null)
  [ -n "$want" ] || { printf 'missing proof of which account %s is in the tracking home' "$1"; return 0; }
  entry=$(resolve_account "$1" legacy) || { printf '%s' "$entry"; return 0; }
  [ "$(printf '%s' "$entry" | sha_of)" = "$want" ] \
    || printf 'account %s names a different account here than in the tracking home' "$1"
}

# Wake the tracking home's firstmate once for one delivery's outcome.
tell_forward() {  # <spec> <seq> <what>
  fm_wake_append check "move-forward:$1:$2" "check: move-forward - $1: $3" 2>/dev/null || true
}

# Where a committed delivery lands in its building home's inbox.
delivery_path() {  # <reservation entry>
  printf '%s/state/move-inbox/%s--%s--%s.json' "$(printf '%s' "$1" | jq -r .value.builder)" "$(own_key)" \
    "$(lc "$(printf '%s' "$1" | jq -r .key)" | tr '/#' '--')" "$(printf '%s' "$1" | jq -r .value.seq)"
}

# Write the reservation's committed delivery (its `record`) into the building
# home's inbox, whole through a temporary file.
deliver_record() {  # <reservation entry>
  local path tmp
  path=$(delivery_path "$1")
  tmp="$(dirname "$path")/.$(own_key)--$(printf '%s' "$1" | jq -r .value.seq).tmp.$$"
  if ! { mkdir -p "$(dirname "$path")" && printf '%s' "$1" | jq -cS '.value.record' > "$tmp" && mv -f "$tmp" "$path"; }; then
    rm -f "$tmp"
    echo "fm-moves: could not deliver $(printf '%s' "$1" | jq -r .key) to $(dirname "$path")" >&2
    return 1
  fi
}

# One read of a reserved spec's Release, for the tracking home's delivery: the
# issue's state, labels and body as the spec copy has them, plus when its
# `build` label was last added (labeled_at) and when its body was last edited
# (edited_at, null when never), in one GraphQL read through the same command
# as the spec copy (FM_SPEC_SNAPSHOT_GH, bounded by FM_SPEC_SNAPSHOT_READ_SECS).
# The Release is that labelling: a body edited after it was not signed off.
release_read() {  # <owner/repo#N> <out.json>
  local ref=$1 out=$2 owner repo n raw
  owner=${ref%%/*}; repo=${ref#*/}; n=${repo#*#}; repo=${repo%%#*}
  # shellcheck disable=SC2016 # GraphQL variables
  raw=$(fm_run_timed "${FM_SPEC_SNAPSHOT_READ_SECS:-30}" "${FM_SPEC_SNAPSHOT_GH:-gh}" api graphql \
    -f query='query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) {
      issue(number: $number) { state body lastEditedAt labels(first: 100) { nodes { name } }
        timelineItems(itemTypes: [LABELED_EVENT], last: 100) { nodes { ... on LabeledEvent { createdAt label { name } } } } } } }' \
    -F owner="$owner" -F name="$repo" -F number="$n" 2>/dev/null) || return 1
  printf '%s' "$raw" | jq -e --arg ref "$ref" --argjson at "$(date +%s)" '
    .data.repository.issue | select(type == "object" and (.body | type) == "string")
    | {ref: $ref, read_at: $at, state: ((.state // "") | ascii_downcase),
       labels: [(.labels.nodes // [])[] | .name | select(type == "string")],
       body: (.body | gsub("\r"; "")),
       labeled_at: ([(.timelineItems.nodes // [])[] | select(.label.name? == "build") | .createdAt | select(type == "string")] | sort | last),
       edited_at: (.lastEditedAt // null)}' > "$out.tmp" 2>/dev/null && mv -f "$out.tmp" "$out" && return 0
  rm -f "$out.tmp"
  return 1
}

# Within cmd_forward: set a reservation's reason to <why> in its `doc`, marking
# it `changed` only when the reason is new.
forward_note() {  # <reservation entry> <why>
  printf '%s' "$1" | jq -e --arg w "$2" '.value.reason == $w' >/dev/null && return 0
  doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$1" | jq -r .key)" --arg w "$2" '.reservations[$k] |= (.reason = $w)')
  changed=1
}

# The tracking home's delivery pass (the watcher runs it, and a recorded setting
# move for a reserved spec starts it). The issue is read outside the lock.
cmd_forward() {
  local doc pending tmpd spec res e read_at changed=0 holds out cdig rec dig file bdoc rcpt now_s seq sha bound rel rc
  [ -f "$FILE" ] || return 0
  doc=$(load) || exit 1
  if ! printf '%s' "$doc" | jq -e '(.reservations // {}) | any(.state != "retired")' >/dev/null; then
    rm -f "$STATE/.move-forward"
    return 0
  fi
  if [ -f "$STATE/holds.json" ]; then
    holds=$(jq -c 'select(.holds | type == "array")' "$STATE/holds.json" 2>/dev/null) || holds=
  else
    holds='{"holds":[]}'
  fi
  [ -n "$holds" ] || { echo "fm-moves: state/holds.json is unreadable, so nothing is forwarded" >&2; return 1; }
  now_s=$(epoch)
  # The reservations whose choices changed since they were last sent need the
  # release read first, at most once per FM_MOVES_FORWARD_READ_SECS (20) each.
  pending=$(printf '%s' "$doc" | jq -c '(.reservations // {}) | to_entries[] | select(.value.state != "retired")')
  tmpd=$(mktemp -d "${TMPDIR:-/tmp}/fm-moves-forward.XXXXXX") || die "no temporary directory"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpd'" EXIT
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    cdig=$(delivery_full "$doc" "$e" "$holds" | sha_of)
    [ "$cdig" != "$(printf '%s' "$e" | jq -r '.value.content_digest // ""')" ] || continue
    read_at=$(printf '%s' "$e" | jq -r '.value.read_at // 0')
    [ $((now_s - read_at)) -ge "${FM_MOVES_FORWARD_READ_SECS:-20}" ] || continue
    spec=$(printf '%s' "$e" | jq -r .key)
    release_read "$spec" "$tmpd/$(lc "$spec" | tr '/#' '--').json" || : > "$tmpd/$(lc "$spec" | tr '/#' '--').failed"
  done <<< "$pending"
  lock
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpd'; unlock" EXIT
  doc=$(load) || exit 1
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    spec=$(printf '%s' "$e" | jq -r .key)
    res=$(entry_of "$doc" reservations "$spec")
    [ -n "$res" ] && [ "$(printf '%s' "$res" | jq -r .value.state)" != retired ] || continue
    out=$(delivery_full "$doc" "$res" "$holds")
    cdig=$(printf '%s' "$out" | sha_of)
    file="$tmpd/$(lc "$spec" | tr '/#' '--')"
    if [ "$cdig" != "$(printf '%s' "$res" | jq -r '.value.content_digest // ""')" ]; then
      if [ -f "$file.failed" ]; then
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" \
          '.reservations[$k] |= (.read_at = $t | .reason = "waiting: the spec could not be read")'); changed=1
        continue
      fi
      [ -f "$file.json" ] || continue
      if ! jq -e '.state == "open" and (.labels | index("build"))' "$file.json" >/dev/null 2>&1; then
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" \
          '.reservations[$k] |= (.read_at = $t | .reason = "waiting: the spec is not released (open, with its build label)"
             | if .release != null then .release = null | .state = "pending" else . end)'); changed=1
        continue
      fi
      # The Release is the latest addition of the build label, and only a body
      # not edited since then was signed off: a body edited after it is never
      # bound, first delivery or not. The release this reservation was first
      # delivered under is kept, so a later choice or hold never blesses a body
      # edited since; a removed label withdraws it, and a label added again
      # after the edit (a later labeled_at) is a fresh Release.
      sha=$(jq -j .body "$file.json" | sha_of)
      local lat edt
      lat=$(jq -r '.labeled_at // ""' "$file.json")
      edt=$(jq -r '.edited_at // ""' "$file.json")
      if [ -z "$lat" ] || { [ -n "$edt" ] && [[ "$edt" > "$lat" ]]; }; then
        if [ "$(printf '%s' "$res" | jq -r .value.state)" != refused ]; then
          tell_forward "$spec" "release-$(printf '%s' "$res" | jq -r .value.rev)-${lat:-none}" "its body was edited after its build label was added (${edt:-unknown} after ${lat:-no labelling found}), so that labelling is no Release of this body: nothing is delivered and nothing launches until the label is removed and added again after sign-off"
        fi
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" --arg at "$(now)" \
          '.reservations[$k] |= (.read_at = $t | .state = "refused" | .at = $at
             | .reason = "the spec'"'"'s body was edited after its build label was added; a fresh Release is needed")'); changed=1
        continue
      fi
      bound=$(printf '%s' "$res" | jq -r '.value.release.body_sha256 // ""')
      if [ -n "$bound" ] && [ "$lat" != "$(printf '%s' "$res" | jq -r '.value.release.labeled_at // ""')" ] \
          && printf '%s' "$res" | jq -e '.value.release.labeled_at != null' >/dev/null; then
        # A fresh Release since the bound one: it binds this body.
        res=$(printf '%s' "$res" | jq -c '.value.release = null')
        bound=
      fi
      if [ -n "$bound" ] && [ "$bound" != "$sha" ]; then
        if [ "$(printf '%s' "$res" | jq -r .value.state)" != refused ]; then
          tell_forward "$spec" "release-$(printf '%s' "$res" | jq -r .value.rev)" "its body changed since its Release, so nothing more is delivered and nothing launches until a fresh Release (the build label removed and added again after sign-off) or a new reservation"
        fi
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" --arg at "$(now)" \
          '.reservations[$k] |= (.read_at = $t | .state = "refused" | .at = $at
             | .reason = "the spec'"'"'s body changed since its Release; a fresh Release is needed")'); changed=1
        continue
      fi
      seq=$(( $(printf '%s' "$res" | jq -r '.value.seq // 0') + 1 ))
      # A receipt already ahead of this record (a record restored from before a
      # delivery) is passed, so the next delivery is taken and acknowledged.
      rc=0
      bdoc=$(read_other "$(printf '%s' "$res" | jq -r .value.builder)/state") || rc=$?
      [ "$rc" -ne 2 ] || bdoc=
      if [ "$rc" -eq 1 ]; then
        forward_note "$res" "the building home's moves record cannot be read, so nothing is delivered until it can"
        continue
      fi
      rcpt=
      [ -z "$bdoc" ] || rcpt=$(entry_of "$bdoc" receipts "$spec")
      if [ -n "$rcpt" ] && printf '%s' "$rcpt" | jq -e --argjson seq "$seq" --arg tk "$(own_key)" \
          '.value.tracker_key == $tk and (.value.seq | type == "number") and .value.seq >= $seq' >/dev/null; then
        seq=$(( $(printf '%s' "$rcpt" | jq -r .value.seq) + 1 ))
      fi
      rel=$(printf '%s' "$res" | jq -c --arg sha "$sha" --argjson ra "$(jq -r .read_at "$file.json")" --arg lat "$lat" \
        --arg edt "$edt" '.value.release // {label: "build", body_sha256: $sha, read_at: $ra, labeled_at: $lat,
          edited_at: (if $edt == "" then null else $edt end)}')
      rec=$(printf '%s' "$out" | jq -cS --argjson seq "$seq" --argjson rel "$rel" '. + {seq: $seq, release: $rel}')
      dig=$(printf '%s' "$rec" | sha_of)
      local key target
      key=$(printf '%s' "$res" | jq -r .value.builder_key)
      # The builder named at reserve time must still be the same local home.
      if ! target=$(local_home_state "$(printf '%s' "$res" | jq -r .value.builder)") || [ "$(home_key "$target")" != "$key" ]; then
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" \
          '.reservations[$k] |= (.read_at = $t | .reason = "the building home is no longer a local home reachable from this one")'); changed=1
        continue
      fi
      # The delivery is committed here before it is written there: the
      # building home takes only a delivery this record already holds.
      doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --argjson t "$now_s" --argjson seq "$seq" \
        --arg dig "$dig" --arg cdig "$cdig" --arg at "$(now)" --argjson rec "$rec" --argjson rel "$rel" \
        '.reservations[$k] |= (.read_at = $t | .seq = $seq | .digest = $dig | .content_digest = $cdig | .release = $rel
                               | .record = $rec | .sent_at = $t | .state = "sent" | .reason = null | .at = $at)')
      store "$doc"
      changed=0
      res=$(entry_of "$doc" reservations "$spec")
      deliver_record "$res" || continue
    fi
    # The acknowledgement: only the builder's own receipt of this exact delivery.
    # A late receipt after `not-received` is acknowledged the same way.
    case "$(printf '%s' "$res" | jq -r .value.state)" in sent|not-received) ;; *) continue ;; esac
    seq=$(printf '%s' "$res" | jq -r .value.seq)
    rc=0
    bdoc=$(read_other "$(printf '%s' "$res" | jq -r .value.builder)/state") || rc=$?
    [ "$rc" -ne 2 ] || bdoc=
    if [ "$rc" -eq 1 ]; then
      forward_note "$res" "the building home's moves record cannot be read, so its receipt cannot be checked and nothing is acknowledged"
      continue
    fi
    rcpt=
    [ -z "$bdoc" ] || rcpt=$(entry_of "$bdoc" receipts "$spec")
    if [ -n "$rcpt" ] && printf '%s' "$rcpt" | jq -e --argjson seq "$seq" --arg d "$(printf '%s' "$res" | jq -r .value.digest)" \
        --arg tk "$(own_key)" '.value.seq == $seq and .value.digest == $d and .value.tracker_key == $tk' >/dev/null; then
      if printf '%s' "$rcpt" | jq -e '.value.refused' >/dev/null; then
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --arg why "$(printf '%s' "$rcpt" | jq -r .value.refused)" \
          --arg at "$(now)" '.reservations[$k] |= (.state = "refused" | .reason = $why | .at = $at)')
        tell_forward "$spec" "$seq" "the building home refused delivery $seq of its choices: $(printf '%s' "$rcpt" | jq -r .value.refused); nothing launches until it is fixed"
      else
        doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --arg r "$(printf '%s' "$rcpt" | jq -r .value.received_at)" \
          --arg at "$(now)" '.reservations[$k] |= (.state = "delivered" | .receipt_at = $r | .reason = null | .at = $at)')
      fi
      changed=1
    elif [ ! -e "$(delivery_path "$res")" ] && printf '%s' "$res" | jq -e '.value.record | type == "object"' >/dev/null; then
      # Committed here but not in the building home's inbox and not received
      # (a forward cut off between the two): the same delivery is written again.
      deliver_record "$res" || true
    elif [ "$(printf '%s' "$res" | jq -r .value.state)" = sent ] \
        && [ $((now_s - $(printf '%s' "$res" | jq -r '.value.sent_at // 0'))) -ge "${FM_MOVES_FORWARD_ACK_SECS:-120}" ]; then
      doc=$(printf '%s' "$doc" | jq -c --arg k "$(printf '%s' "$res" | jq -r .key)" --arg at "$(now)" \
        '.reservations[$k] |= (.state = "not-received" | .reason = "the building home has not taken the delivery; its watcher is stopped or its version cannot receive one" | .at = $at)')
      tell_forward "$spec" "$seq" "delivery $seq of its choices has not been received by the building home; check that home's watcher and version"
      changed=1
    fi
  done <<< "$pending"
  [ "$changed" -eq 0 ] || store "$doc"
}

# The building home's receipt of the inbox, applied to <document>; prints the
# new document. Each record is judged against this home's own acceptance and
# the tracking home's live reservation, and never grants more than they do.
receive_doc() {  # <document>
  local doc=$1 f rec spec acc rcpt why tdoc tres seq dig latest name rc
  local -a files=()
  [ -d "$STATE/move-inbox" ] || { printf '%s' "$doc"; return 0; }
  while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done < <(
    for f in "$STATE"/move-inbox/*.json; do
      [ -f "$f" ] || continue
      name=${f##*--}; printf '%s\t%s\n' "${name%.json}" "$f"
    done | sort -n | cut -f2-)
  for f in "${files[@]+"${files[@]}"}"; do
    if ! rec=$(jq -cS 'select(.v == 1 and (.seq | type == "number") and (.moves | type == "array") and (.holds | type == "array")
        and (.spec | type == "string") and (.tracker_key | type == "string"))' "$f" 2>/dev/null) || [ -z "$rec" ]; then
      mv -f "$f" "$f.invalid" 2>/dev/null || rm -f "$f"
      continue
    fi
    spec=$(printf '%s' "$rec" | jq -r .spec)
    seq=$(printf '%s' "$rec" | jq -r .seq)
    dig=$(printf '%s' "$rec" | sha_of)
    rcpt=$(entry_of "$doc" receipts "$spec")
    # A repeated or older delivery changes nothing.
    if [ -n "$rcpt" ] && printf '%s' "$rcpt" | jq -e --argjson seq "$seq" --arg tk "$(printf '%s' "$rec" | jq -r .tracker_key)" \
        '.value.tracker_key == $tk and .value.seq >= $seq' >/dev/null; then
      rm -f "$f"; continue
    fi
    why=
    acc=$(entry_of "$doc" accepts "$spec")
    if [ -z "$acc" ]; then
      why="this home has not accepted $spec"
    elif ! printf '%s' "$acc" | jq -e --argjson r "$rec" '.value.tracker_key == $r.tracker_key' >/dev/null; then
      why="sent by a home this home did not accept $spec from"
    elif ! printf '%s' "$acc" | jq -e --argjson r "$rec" '.value.task == $r.task and .value.repo == $r.repo' >/dev/null; then
      why="conflict: the delivery names task $(printf '%s' "$rec" | jq -r .task) in $(printf '%s' "$rec" | jq -r .repo), and this home accepted task $(printf '%s' "$acc" | jq -r .value.task) in $(printf '%s' "$acc" | jq -r .value.repo)"
    elif ! printf '%s' "$rec" | jq -e '.release.label == "build" and ((.release.body_sha256 // "") | length) == 64' >/dev/null; then
      why="missing release proof"
    else
      rc=0
      tdoc=$(read_other "$(printf '%s' "$acc" | jq -r .value.tracker)/state") || rc=$?
      [ "$rc" -eq 0 ] || tdoc=
      tres=
      [ -z "$tdoc" ] || tres=$(entry_of "$tdoc" reservations "$spec")
      if [ "$rc" -eq 1 ]; then
        why="the tracking home's moves record cannot be read, so this delivery cannot be checked"
      elif [ -z "$tres" ] || ! printf '%s' "$tres" | jq -e --argjson r "$rec" --arg ok "$(own_key)" '
          .value.state != "retired" and .value.rev == $r.reservation_rev and .value.builder_key == $ok
          and .value.task == $r.task and .value.repo == $r.repo' >/dev/null; then
        why="the tracking home's live reservation does not match this delivery"
      elif printf '%s' "$tres" | jq -e --argjson seq "$seq" '(.value.seq // 0) > $seq' >/dev/null; then
        # The tracking home has committed a newer delivery: this one is old.
        rm -f "$f"; continue
      elif ! printf '%s' "$tres" | jq -e --argjson seq "$seq" --arg d "$dig" '.value.seq == $seq and .value.digest == $d' >/dev/null; then
        # Not a delivery the tracking home committed (written by anything
        # else, or by a version that does not commit first): it grants nothing
        # and leaves the receipt as it was.
        mv -f "$f" "$f.uncommitted" 2>/dev/null || rm -f "$f"
        continue
      else
        why=$(supported "$rec" "$(printf '%s' "$acc" | jq -r .key)")
      fi
    fi
    latest=$(printf '%s' "$rec" | jq -c --arg s "$(lc "$spec")" "$JQ_LATEST"' .moves | latest($s)')
    doc=$(printf '%s' "$doc" | jq -c --argjson r "$rec" --arg dig "$dig" --arg why "$why" --argjson latest "$latest" \
      --arg at "$(now)" --arg key "$( [ -n "$acc" ] && printf '%s' "$acc" | jq -r .key || printf '%s' "$spec")" '
      .receipts = ((.receipts // {}) | with_entries(select(.key | ascii_downcase != ($key | ascii_downcase))))
      | .receipts[$key] = {seq: $r.seq, tracker_key: $r.tracker_key, reservation_rev: $r.reservation_rev,
                           task: $r.task, repo: $r.repo, release: $r.release, moves: $latest, holds: $r.holds, accounts: ($r.accounts // {}),
                           received_at: $at, digest: $dig, refused: (if $why == "" then null else $why end)}') \
      || { echo "fm-moves: could not record the receipt of $f" >&2; continue; }
    [ -n "$why" ] || doc=$(apply_delivered "$doc" "$rec" "$(printf '%s' "$acc" | jq -r .key)") \
      || { echo "fm-moves: could not apply the delivered moves of $f" >&2; continue; }
    # The file stays until the receipt is stored: the caller's settle pass
    # removes it then, as a repeated delivery.
  done
  printf '%s' "$doc"
}

# Why this home cannot run the delivery's choices, or nothing: each kind's
# latest choice is judged by the same rules a move recorded here is.
supported() {  # <record> <spec>
  local latest model='' account='' level='' why
  latest=$(printf '%s' "$1" | jq -c --arg s "$(lc "$2")" "$JQ_LATEST"' .moves | latest($s)')
  model=$(printf '%s' "$latest" | jq -r '.[] | select(.kind == "model") | .value // empty')
  account=$(printf '%s' "$latest" | jq -r '.[] | select(.kind == "account") | .value // empty')
  level=$(printf '%s' "$latest" | jq -r '.[] | select(.kind == "level") | .value // empty')
  if [ -n "$model" ]; then why=$(refuse_model "$model"); [ -z "$why" ] || { printf 'unsupported receiver: %s' "$why"; return 0; }; fi
  if [ -n "$account" ]; then
    why=$(resolve_account "$account") || { printf 'unsupported receiver: %s' "$why"; return 0; }
    why=$(account_mismatch "$account" "$(printf '%s' "$1" | jq -c '.accounts // {}')")
    [ -z "$why" ] || { printf 'unsupported receiver: %s' "$why"; return 0; }
  fi
  if [ -n "$level" ]; then why=$(refuse_level "$level"); [ -z "$why" ] || { printf 'unsupported receiver: %s' "$why"; return 0; }; fi
  why=$(refuse_pair "$model" "$account"); [ -z "$why" ] || printf 'unsupported receiver: %s' "$why"
}

# Record the delivered moves here under their own ids, in their order, so the
# ordinary launch applies them. A move refused in the tracking home (superseded
# there) is refused here too; a move already recorded keeps its state.
apply_delivered() {  # <document> <record> <spec as accepted here>
  printf '%s' "$1" | jq -c --argjson r "$2" --arg s "$3" --arg at "$(now)" '
    reduce $r.moves[] as $m (.;
      if any(.moves[]; .id == $m.id) then
        if $m.state == "refused" then
          .moves |= map(if .id == $m.id and .state == "received"
                        then .state = "refused" | .applied_at = $at | .reason = ($m.reason // "refused in the tracking home") else . end)
        else . end
      else
        ((.moves | map(.seq) | max // 0) + 1) as $seq
        | (if $m.state != "refused" then
             .moves |= map(if .state == "received" and .kind == $m.kind and ((.spec // "") | ascii_downcase) == ($s | ascii_downcase)
                           then .state = "refused" | .applied_at = $at | .reason = "superseded by " + $m.id else . end)
           else . end)
        | .moves += [{id: $m.id, kind: $m.kind, spec: $s, project: ($s | sub("#.*$"; "")),
                      state: (if $m.state == "refused" then "refused" else "received" end),
                      received_at: $at, applied_at: (if $m.state == "refused" then $at else null end),
                      reason: (if $m.state == "refused" then ($m.reason // "refused in the tracking home") else null end),
                      seq: $seq, via: $r.tracker_key}
                     + (if $m.value != null then {value: $m.value} else {} end)]
      end)'
}

cmd_receive() {
  local doc out
  [ -d "$STATE/move-inbox" ] || return 0
  lock
  doc=$(load) || exit 1
  out=$(receive_doc "$doc") || exit 1
  [ "$out" = "$doc" ] || store "$out"
  receive_settle "$out"
}

# After the receipts are stored, the deliveries they took are removed (a second
# pass finds each one repeated). A crash before this leaves them to be found
# repeated next time; a crash before the store leaves them to be taken again.
receive_settle() {  # <stored document>
  receive_doc "$1" >/dev/null 2>&1 || true
}

# The launch check of a reserved spec, with the lock held. Sets WHY and
# returns 0 when the launch may go ahead, 75 for a wait that clears itself and
# 1 for a refusal firstmate must settle. A spec with no acceptance or
# reservation here returns 0 at once: the ordinary same-home path.
reserved_check() {  # <document> <spec> <task>
  local doc=$1 spec=$2 task=$3 acc res rcpt tdoc tres tholds mine theirs got rc
  WHY=
  res=$(entry_of "$doc" reservations "$spec")
  if [ -n "$res" ] && printf '%s' "$res" | jq -e '.value.state != "retired"' >/dev/null; then
    WHY="$spec is reserved for task $(printf '%s' "$res" | jq -r .value.task) in $(printf '%s' "$res" | jq -r .value.builder); this home tracks it and does not build it"
    return 1
  fi
  acc=$(entry_of "$doc" accepts "$spec")
  [ -n "$acc" ] || return 0
  if [ "$task" != "$(printf '%s' "$acc" | jq -r .value.task)" ]; then
    WHY="$spec is accepted here for task $(printf '%s' "$acc" | jq -r .value.task), not ${task:-an unnamed launch}"
    return 1
  fi
  rcpt=$(entry_of "$doc" receipts "$spec")
  if [ -z "$rcpt" ]; then WHY="no receipt yet of $spec's release choices from its tracking home"; return 75; fi
  got=$(printf '%s' "$rcpt" | jq -r '.value.refused // empty')
  if [ -n "$got" ]; then WHY="the delivery of $spec's choices was refused: $got"; return 1; fi
  rc=0
  tdoc=$(read_other "$(printf '%s' "$acc" | jq -r .value.tracker)/state") || rc=$?
  if [ "$rc" -eq 1 ]; then
    WHY="$(printf '%s' "$acc" | jq -r .value.tracker)'s moves record cannot be read, so $spec's reservation and choices cannot be checked"
    return 1
  fi
  if [ "$rc" -ne 0 ]; then WHY="the tracking home's moves record cannot be read, so $spec's choices cannot be checked"; return 75; fi
  tres=$(entry_of "$tdoc" reservations "$spec")
  if [ -z "$tres" ] || ! printf '%s' "$tres" | jq -e --argjson a "$acc" --arg ok "$(own_key)" '
      .value.state != "retired" and .value.builder_key == $ok and .value.task == $a.value.task and .value.repo == $a.value.repo' >/dev/null; then
    WHY="the tracking home holds no live reservation of $spec for this home's task $task"
    return 1
  fi
  if ! printf '%s' "$tres" | jq -e --argjson r "$rcpt" '.value.rev == $r.value.reservation_rev' >/dev/null; then
    WHY="the receipt is for an older reservation of $spec; waiting for the current one"
    return 75
  fi
  # The receipt must be of the delivery the tracking home committed, under the
  # Release it still holds.
  case "$(printf '%s' "$tres" | jq -r .value.state)" in
    refused) WHY="the tracking home refuses $spec's delivery: $(printf '%s' "$tres" | jq -r '.value.reason // "no reason given"')"; return 1 ;;
    pending) WHY="the tracking home has no current Release of $spec delivered${tres:+ ($(printf '%s' "$tres" | jq -r '.value.reason // "waiting"'))}"; return 75 ;;
  esac
  if printf '%s' "$tres" | jq -e --argjson r "$rcpt" '(.value.seq // 0) > $r.value.seq' >/dev/null; then
    WHY="a newer delivery of $spec from the tracking home has not been received here yet"
    return 75
  fi
  if ! printf '%s' "$tres" | jq -e --argjson r "$rcpt" '.value.seq == $r.value.seq and .value.digest == $r.value.digest
      and .value.release.body_sha256 == $r.value.release.body_sha256' >/dev/null; then
    WHY="the receipt of $spec is not of a delivery its tracking home committed"
    return 1
  fi
  theirs=$(printf '%s' "$tdoc" | jq -c --arg s "$(lc "$spec")" "$JQ_LATEST"' .moves | latest($s)')
  if [ "$theirs" != "$(printf '%s' "$rcpt" | jq -c '.value.moves')" ]; then
    WHY="a newer choice for $spec in the tracking home has not been received here yet"
    return 75
  fi
  mine=$(printf '%s' "$doc" | jq -c --arg s "$(lc "$spec")" "$JQ_LATEST"' .moves | latest($s)')
  if [ "$mine" != "$theirs" ]; then
    WHY="conflict: this home's own choices for $spec ($mine) differ from the tracking home's ($theirs)"
    return 1
  fi
  got=$(printf '%s' "$theirs" | jq -r '.[] | select(.kind == "account") | .value // empty')
  if [ -n "$got" ]; then
    got=$(account_mismatch "$got" "$(printf '%s' "$rcpt" | jq -c '.value.accounts // {}')")
    if [ -n "$got" ]; then WHY="$got; $spec's delivered account cannot be used here"; return 1; fi
  fi
  tholds=$(jq -c --arg s "$(lc "$spec")" '[(.holds // [])[] | select(((.spec // "") | ascii_downcase) == $s and .hold_kind != "limits")]' \
    "$(printf '%s' "$acc" | jq -r .value.tracker)/state/holds.json" 2>/dev/null) || tholds=
  if [ -z "$tholds" ]; then WHY="the tracking home's holds cannot be read, so whether $spec is held is unknown"; return 75; fi
  if [ "$tholds" != '[]' ]; then
    WHY="$spec is held in its tracking home ($(printf '%s' "$tholds" | jq -r '.[0].hold_kind'))"
    return 75
  fi
  return 0
}

# A builder launch that names no spec (`--spec none`): only the reservation
# guard applies.
cmd_guard() {  # --task <id> [--brief-spec <spec>] [--project-dir <dir>]
  local task='' bspec='' pdir='' doc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) shift; task=${1:-} ;;
      --brief-spec) shift; bspec=${1:-} ;;
      --project-dir) shift; pdir=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_task "$task" || die "guard needs --task <task-id>"
  if [ -f "$FILE" ]; then
    doc=$(load) || exit 1
  else
    doc='{"v":1,"moves":[],"order":{}}'
    [ -n "$bspec" ] || lost_record_guard "$task" || die "$WHY; launch refused"
  fi
  task_guard "$doc" "" "$task" "$bspec" "$pdir" || die "$WHY; launch refused"
}

# The recheck at start, run by bin/fm-spawn.sh after its fresh spec copy and,
# for a fresh ship or scout, under the machine's lane admission lock: every
# fact the launch was let through on is read again, since a Hold, a new
# reservation or a superseding choice may have arrived while it waited.
cmd_release_check() {
  local spec=${1:-} task='' copy='' doc acc rcpt tmp='' want bspec='' pdir='' model='' account='' compare=0
  local rc set_model set_account entry got
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) shift; task=${1:-} ;;
      --copy) shift; copy=${1:-} ;;
      --brief-spec) shift; bspec=${1:-} ;;
      --project-dir) shift; pdir=${1:-} ;;
      --model) shift; model=${1:-}; compare=1 ;;
      --account) shift; account=${1:-}; compare=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  valid_spec "$spec" || die "release-check names a spec owner/repo#N, got: $spec"
  if [ ! -f "$FILE" ]; then
    task_guard '{"v":1,"moves":[],"order":{}}' "$spec" "$task" "$bspec" "$pdir" || die "$WHY; launch refused"
    return 0
  fi
  lock
  doc=$(load) || exit 1
  got=$(receive_doc "$doc") || exit 1
  if [ "$got" != "$doc" ]; then store "$got"; doc=$got; fi
  receive_settle "$doc"
  task_guard "$doc" "$spec" "$task" "$bspec" "$pdir" || die "$WHY; launch refused"
  rc=0
  reserved_check "$doc" "$spec" "$task" || rc=$?
  if [ "$rc" -eq 75 ]; then printf 'fm-moves: %s waits: %s\n' "$spec" "$WHY" >&2; exit 75; fi
  [ "$rc" -eq 0 ] || die "$WHY; launch refused"
  # The choice this launch resolved must still be the one in force.
  if [ "$compare" = 1 ]; then
    set_model=$(setting_of "$doc" "$spec" model)
    if [ -n "$set_model" ] && [ "$set_model" != "$model" ]; then
      printf 'fm-moves: %s waits: its model changed to %s while this start waited; it starts again on it\n' "$spec" "$set_model" >&2
      [ -z "${FM_MOVES_WAIT_FILE:-}" ] || printf 'choice\n' > "$FM_MOVES_WAIT_FILE" 2>/dev/null || true
      exit 75
    fi
    set_account=$(setting_of "$doc" "$spec" account)
    if [ -n "$set_account" ]; then
      entry=$(resolve_account "$set_account" legacy) || die "the account move for $spec set an account that no longer applies: $entry; launch refused"
      if [ "$entry" != "$account" ]; then
        printf 'fm-moves: %s waits: its account changed to %s while this start waited; it starts again on it\n' "$spec" "$set_account" >&2
        [ -z "${FM_MOVES_WAIT_FILE:-}" ] || printf 'choice\n' > "$FM_MOVES_WAIT_FILE" 2>/dev/null || true
        exit 75
      fi
    fi
  fi
  acc=$(entry_of "$doc" accepts "$spec")
  [ -n "$acc" ] || return 0
  unlock
  rcpt=$(entry_of "$doc" receipts "$spec")
  want=$(printf '%s' "$rcpt" | jq -r '.value.release.body_sha256 // empty')
  [ -n "$want" ] || die "the receipt of $spec carries no release proof"
  if [ -z "$copy" ]; then
    tmp=$(mktemp "${TMPDIR:-/tmp}/fm-moves-release.XXXXXX") || die "no temporary file"
    if ! fm_spec_snapshot_read "$spec" "$tmp"; then
      rm -f "$tmp"
      echo "fm-moves: $spec could not be read to check its release" >&2
      exit 75
    fi
    copy=$tmp
  fi
  local verdict
  verdict=$(jq -r --arg w "$want" '
    if (.labels | index("build")) == null then "its build label has been removed since the release"
    elif .state != "open" then "its issue is \(.state)"
    else "ok" end' "$copy" 2>/dev/null) || verdict="its copy cannot be read"
  if [ "$verdict" = ok ] && [ "$(jq -j .body "$copy" | sha_of)" != "$want" ]; then
    verdict="its body has changed since the release; it needs a fresh Release (the build label removed and added again after sign-off) before it starts"
  fi
  [ -z "$tmp" ] || rm -f "$tmp"
  [ "$verdict" = ok ] || die "$spec cannot start: $verdict"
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
  touch) shift; cmd_touch ;;
  retire-park) shift; cmd_retire_park "$@" ;;
  setting) shift; cmd_setting "$@" ;;
  level) shift; cmd_level "$@" ;;
  review-started) shift; cmd_review_started "$@" ;;
  heavy-open) shift; cmd_heavy_open ;;
  floor) shift; cmd_floor "$@" ;;
  launch) shift; cmd_launch "$@" ;;
  reserve) shift; cmd_reserve "$@" ;;
  unreserve) shift; cmd_unreserve "$@" ;;
  accept) shift; cmd_accept "$@" ;;
  unaccept) shift; cmd_unaccept "$@" ;;
  forward) shift; cmd_forward ;;
  receive) shift; cmd_receive ;;
  release-check) shift; cmd_release_check "$@" ;;
  guard) shift; cmd_guard "$@" ;;
  list) shift; cmd_list "$@" ;;
  order) shift; cmd_order "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
