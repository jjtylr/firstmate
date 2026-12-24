#!/usr/bin/env bash
# fm-bridge-hold-note.sh - act on a Bridge "hold" or "resume" note without a model turn.
#
# Usage: fm-bridge-hold-note.sh <note-file>
#
# The Bridge's Inbox gives every released spec a Hold button. Pressing it (or
# Resume) sends this home a mailbox note from sender `bridge` whose body is
#   hold <owner>/<repo>#<N> [reason text]
#   resume <owner>/<repo>#<N>
# bin/fm-inbox.sh calls this script on a saved note before it wakes firstmate,
# so a hold takes effect even when firstmate is mid-turn. docs/configuration.md
# "Bridge hold notes" owns the behavior.
#
# hold   finds the work-list item for the spec (spec= in state/<id>.meta, else a
#        "Spec <issue URL>" or "Spec <owner>/<repo>#<n>" line in its body, the way
#        bin/fm-holds-refresh.sh resolves it) and holds it for the captain through
#        bin/fm-captain-hold.sh hold, with a reason naming the Bridge Hold. When
#        no item exists yet it first adds a queued item for the spec. A repeat
#        of an active hold changes nothing. The hold is passed as `--on parked`
#        (docs/configuration.md "Bridge signals"): Josh's own Hold asks him
#        nothing.
# resume lifts the hold on each held item for the spec through
#        bin/fm-captain-hold.sh answer --release. When no item for the spec is
#        held it changes nothing and appends one `check: bridge-hold` wake that
#        says so.
#
# The same handler takes the Bridge's other In flight moves (docs/configuration.md
# "Bridge move notes"), each signed `bridge`, its first line ending in the move
# id as ` move <id>` (a note without it is not taken):
#   order <owner>/<repo> #a,#b,... rev N      the project's standing order
#   sooner <owner>/<repo>#N                   start this spec first among eligible specs
#   park <owner>/<repo>#N / unpark <owner>/<repo>#N
#   model <owner>/<repo>#N <model>            account <owner>/<repo>#N <account>
#   level <owner>/<repo>#N light|standard|heavy
# Each is recorded `received` in state/moves.json (bin/fm-moves.sh owns the
# file) and main is woken with one `check: bridge-move` line; nothing is
# started. Main's dispatch marks it made or refused. Park and unpark are made
# here at once: park holds the spec's released item with `--on parked`, the
# reason tagged `[move <id>]`, and unpark lifts only the hold that tag names.
# A move id already recorded changes nothing, except a park or unpark still
# `received`, which was interrupted and is finished by the redelivered note.
#
# A release check (ripplez #1248) may hold a spec; nothing automatic lifts it:
#   hold <owner>/<repo>#<N> auto <occurrence> <reason>
#   resume <owner>/<repo>#<N> if-only <occurrence>
# Both are taken only from a note signed `bridge` with a numeric message id, and
# only when the whole message is that one line: <occurrence> is 1-64 of
# A-Z a-z 0-9 . _ : -, <reason> 1-200 characters with no control character. A
# Hold whose first word after the spec is `auto`, or that has `auto` opening a
# later line, and a Resume with any line after the first or any word after the
# spec but a valid `if-only <occurrence>`, are refused (exit 1), never read as
# plain. The automatic Hold holds each free item for the spec, creating one as a
# plain Hold does, through bin/fm-captain-hold.sh check-hold, and leaves an item
# held by anyone exactly as it is; the lead's `if-only` Resume lifts each item
# whose sole hold is that occurrence through check-release, and leaves any other
# hold in place. Occurrences are recorded in state/bridge-hold-applied/occurrences
# (`<occurrence> <spec> held|lifted`): an automatic Hold whose occurrence is
# there changes nothing, and the lead's Resume records `lifted` before it lifts,
# so a delayed copy never re-holds. A plain Hold uses `hold --beside-check`: a
# free item is held as before, an item held only by a release check gets the
# captain's own mark beside the check's, a hold already the captain's is left as
# it is, and a hold of another kind is replaced by the captain's, naming it;
# Park uses `hold --if-free`. Hold and resume notes are handled one at a time
# per home (state/.bridge-holds.lock).
#
# Each Bridge message id is applied once: applied ids are recorded in
# state/bridge-hold-applied/ids (`<message id> <spec> <verb>` lines; the two
# automatic forms add the occurrence and the outcome, with `auto-hold` or
# `if-only` as the verb), and a note whose id is already there, or a plain note
# older than a later plain note already applied for the same spec, is
# acknowledged and changes nothing, so a redelivered Hold after a later Resume
# cannot re-hold. A hold on a spec whose task has a running worker
# also leaves state/<id>.hold-stop, which the session-runner pass (bin/fm-session-runner-lib.sh)
# turns into `bin/fm-control.sh <id> exit` once the worker's turn has ended; a
# resume drops it. Every applied note rewrites state/holds.json (bin/fm-holds-refresh.sh).
#
# Exit status: 0 the note was handled (the caller acknowledges it); 10 the note
# is not a Bridge hold or resume note, so the caller handles it as usual; any
# other status means the action failed (the reason is on stderr) and the caller
# leaves the note for firstmate, which sees it as an ordinary note.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG"

NOT_MINE=10

[ "$#" -eq 1 ] && [ -f "$1" ] || { echo "usage: fm-bridge-hold-note.sh <note-file>" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || exit "$NOT_MINE"

# The note's text after the `--` line, then the Bridge message inside it.
text=$(awk 'found { print; next } /^--$/ { found=1 }' "$1")
message=$(printf '%s' "$text" | jq -r 'select(type == "object" and .kind == "note" and .sender == "bridge") | .body // empty' 2>/dev/null) \
  || exit "$NOT_MINE"
mid=$(printf '%s' "$text" | jq -r '.id // empty | tostring' 2>/dev/null) || mid=
[ -n "$message" ] || exit "$NOT_MINE"
# A command substitution drops trailing line breaks, so ask the message itself.
broken=$(printf '%s' "$text" | jq -r '.body | test("[\r\n]")' 2>/dev/null) || broken=true
first=$(printf '%s\n' "$message" | sed -n 1p)
later=$(printf '%s\n' "$message" | sed -n '2,$p')
MOVE_RE='^[[:space:]]*(order|sooner|park|unpark|model|account|level)[[:space:]]+'
SPEC_RE='([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)#([0-9]+)'
move_verb=
verb='' spec='' extra='' mode=plain occ='' check_reason=''
refuse() {  # <why>: the note is not applied and is left for firstmate
  printf 'fm-bridge-hold-note: refused, %s: %s\n' "$1" "$first" >&2
  exit 1
}
if [[ $first =~ $MOVE_RE ]]; then
  move_verb=${BASH_REMATCH[1]}
elif ! [[ $first =~ ^[[:space:]]*(hold|resume)[[:space:]]+${SPEC_RE}([[:space:]].*)?$ ]]; then
  exit "$NOT_MINE"
else
  verb=${BASH_REMATCH[1]} spec="${BASH_REMATCH[2]}#${BASH_REMATCH[3]}" extra=${BASH_REMATCH[4]:-}
  extra=$(printf '%s' "$extra" | tr -d '\n\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$verb" in
    hold)
      if [[ $extra =~ ^auto([[:space:]]|$) ]]; then
        mode=auto
      elif printf '%s\n' "$later" | grep -Eq '^[[:space:]]*auto([[:space:]]|$)'; then
        refuse "an automatic Hold must be one line"
      fi
      ;;
    resume)
      [ -z "$later" ] || refuse "a Resume must be one line"
      if [ -n "$extra" ]; then
        [[ $extra =~ ^if-only([[:space:]]|$) ]] || refuse "a Resume takes nothing after the spec but if-only <occurrence>"
        mode=if-only
      fi
      ;;
  esac
  if [ "$mode" != plain ]; then
    [ "$broken" = false ] || refuse "an automatic note must be one line"
    [[ $mid =~ ^[0-9]+$ ]] || refuse "an automatic note needs its numeric message id"
    if [ "$mode" = auto ]; then
      [[ $first =~ ^hold\ ${SPEC_RE}\ auto\ ([A-Za-z0-9._:-]{1,64})\ ([^[:space:]].*)$ ]] \
        || refuse "an automatic Hold is: hold <owner>/<repo>#<N> auto <occurrence> <reason>"
      occ=${BASH_REMATCH[3]} check_reason=${BASH_REMATCH[4]}
      if [ "${#check_reason}" -gt 200 ] || [[ $check_reason =~ [[:cntrl:]] ]]; then
        refuse "an automatic Hold's reason is 1-200 characters with no control character"
      fi
    else
      [[ $first =~ ^resume\ ${SPEC_RE}\ if-only\ ([A-Za-z0-9._:-]{1,64})$ ]] \
        || refuse "the lead's Resume is: resume <owner>/<repo>#<N> if-only <occurrence>"
      occ=${BASH_REMATCH[3]}
    fi
  fi
  extra=$(printf '%s' "$extra" | cut -c1-200)
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

# Every open item that names the spec, one id per line.
items_for_spec() {  # <spec>
  local rows
  rows=$("$SCRIPT_DIR/fm-tasks-axi.sh" list --fields body 2>&1) || return 1
  printf '%s\n' "$rows" | perl -MJSON::PP -e '
    use strict; use warnings;
    my ($state, $spec) = @ARGV;
    my $json = JSON::PP->new->allow_nonref;
    sub fields {
      my ($line) = @_;
      my @out;
      while ($line =~ /\G(?:"((?:[^"\\]|\\.)*)"|([^,]*))(?:,|\z)/gc) {
        push @out, defined $1 ? $json->decode("\"$1\"") : $2;
        last if pos($line) >= length($line);
      }
      return @out;
    }
    my @names;
    while (my $line = <STDIN>) {
      chomp $line;
      if ($line =~ /^tasks\[\d+\]\{([^}]*)\}:$/) { @names = split /,/, $1; next; }
      next unless @names && $line =~ /^  (.*)$/;
      my %row; @row{@names} = fields($1);
      next if !defined $row{id} || $row{id} eq "" || ($row{state} // "") eq "done";
      my $found;
      if (open(my $meta, "<", "$state/$row{id}.meta")) {
        while (my $m = <$meta>) { if ($m =~ /^spec=(\S+)$/) { $found = $1; last } }
        close $meta;
      }
      if (!defined $found) {
        my $text = $row{body} // ""; $text =~ s/\\n/\n/g;
        $found = defined $1 ? "$1#$2" : "$3#$4"
          if $text =~ m{\bSpec:?[ \t]+(?:https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)|([\w.-]+/[\w.-]+)\#(\d+))};
      }
      next unless defined $found;
      $found =~ s{^https://github\.com/([^/]+/[^/]+)/issues/(\d+)$}{$1#$2};
      print "$row{id}\n" if lc($found) eq lc($spec);
    }
  ' "$STATE" "$1"
}

captain_open() {  # <id>: succeed when the item is held for the captain
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$1" >/dev/null 2>&1
}

# ---- Bridge moves other than hold and resume ---------------------------------
MOVES="$SCRIPT_DIR/fm-moves.sh"
CAPTAIN="$SCRIPT_DIR/fm-captain-hold.sh"

move_wake() {  # <move-id> <kind> <spec-or-project>
  fm_wake_append check "bridge-move:$1" \
    "check: bridge-move - the Bridge sent move $1 ($2 $3); recorded in state/moves.json, nothing started - read it at the next dispatch (bin/fm-moves.sh)" \
    2>/dev/null || true
}

move_state() {  # <move-id>: the move's recorded state, or nothing
  "$MOVES" list | jq -r --arg id "$1" 'select(.id == $id) | .state'
}

# A move note's first line is exactly `<verb> <arguments> move <id>`: the id is
# the one anchored tail, and a note without it is not taken.
move_note() {  # <verb> <first line>
  local verb=$1 line=${2%$'\r'} id rest target value='' rev specs res
  local -a words=()
  if [[ $line =~ ^(.*[^[:space:]])[[:space:]]+move[[:space:]]+([A-Za-z0-9._:-]{1,64})[[:space:]]*$ ]]; then
    rest=${BASH_REMATCH[1]} id=${BASH_REMATCH[2]}
  else
    echo "fm-bridge-hold-note: a $verb move must end with ' move <id>': $line" >&2
    return 1
  fi
  read -r -a words <<< "$rest"
  case "$verb" in
    order)
      # order <owner>/<repo> #a,#b,... rev N
      [ "${#words[@]}" -eq 5 ] && [ "${words[3]}" = rev ] \
        && [[ ${words[2]} =~ ^\#[0-9]+(,\#[0-9]+)*$ ]] && [[ ${words[4]} =~ ^[0-9]+$ ]] \
        || { echo "fm-bridge-hold-note: bad order note: $line" >&2; return 1; }
      target=${words[1]} specs=${words[2]} rev=${words[4]}
      res=$("$MOVES" record "$id" order "$target" --rev "$rev" --specs "$specs") || return 1
      ;;
    sooner|park|unpark)
      [ "${#words[@]}" -eq 2 ] || { echo "fm-bridge-hold-note: bad $verb note: $line" >&2; return 1; }
      target=${words[1]}
      res=$("$MOVES" record "$id" "$verb" "$target") || return 1
      ;;
    model|account|level)
      [ "${#words[@]}" -eq 3 ] || { echo "fm-bridge-hold-note: bad $verb note: $line" >&2; return 1; }
      target=${words[1]} value=${words[2]}
      res=$("$MOVES" record "$id" "$verb" "$target" --value "$value") || return 1
      ;;
  esac
  case "$res" in
    duplicate)
      # A park or unpark still `received` was interrupted before its hold was
      # placed or lifted: the redelivered note finishes it.
      case "$verb" in park|unpark) ;; *) return 0 ;; esac
      [ "$(move_state "$id")" = received ] || return 0
      ;;
    refused*) move_wake "$id" "$verb" "$target"; return 0 ;;
    received) ;;
    *) echo "fm-bridge-hold-note: unexpected answer from fm-moves.sh: $res" >&2; return 1 ;;
  esac
  case "$verb" in
    park) move_park "$id" "$target" || return 1 ;;
    unpark) move_unpark "$id" "$target" || return 1 ;;
  esac
  move_wake "$id" "$verb" "$target"
  return 0
}

# Park: hold the released spec's item for later. A spec with no open item has
# merged or never been released; one whose worker has started is past the
# point a park can reach; one already held for a decision is already stopped,
# so the park is made without a second hold and its unpark lifts nothing.
# Each step can be repeated: a hold this park already placed is found by its
# tag, so a park interrupted after holding is only marked made.
move_park() {  # <move-id> <spec>
  local id=$1 spec=$2 items item kind rc
  items=$(items_for_spec "$spec") || { echo "fm-bridge-hold-note: could not read the work list" >&2; return 1; }
  item=$(printf '%s\n' "$items" | sed -n 1p)
  if [ -z "$item" ]; then
    "$MOVES" refused "$id" "no open work item for $spec: it has merged, or has not been released" >/dev/null || return 1
    return 0
  fi
  if ! "$CAPTAIN" tagged "$item" "[move $id]" >/dev/null 2>&1; then
    if [ -f "$STATE/$item.meta" ]; then
      kind=$(sed -n 's/^kind=//p' "$STATE/$item.meta" | head -n 1)
      if [ "$kind" = ship ]; then
        "$MOVES" refused "$id" "$spec has already started building, so a park no longer applies" >/dev/null || return 1
        return 0
      fi
    fi
    # Decided under the task's lock: an item already held for the captain gets
    # no second hold and its unpark lifts nothing; a hold of another kind is
    # replaced by the park's, naming what it replaced.
    rc=0
    "$CAPTAIN" hold "$item" --reason "Bridge Park: the captain parked $spec from the Bridge [move $id]" --on parked --if-free >/dev/null \
      || rc=$?
    case "$rc" in
      0) ;;
      3) "$MOVES" made "$id" >/dev/null || return 1; return 0 ;;
      *) echo "fm-bridge-hold-note: could not hold $item" >&2; return 1 ;;
    esac
  fi
  "$MOVES" made "$id" --hold-item "$item" >/dev/null || return 1
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}

# Unpark: lift the hold the spec's latest live park placed, and only if its
# reason still carries that park's tag; the tag check and the release are one
# step under the task's lock (fm-captain-hold.sh answer --if-tagged). A park on
# the spec still in progress is finished first, so park and unpark apply in the
# order they were made.
move_unpark() {  # <move-id> <spec>
  local id=$1 spec=$2 park item decision pending rc=0 err
  pending=$("$MOVES" list --kind park --state received | jq -r --arg s "$spec" 'select(.spec == $s) | .id') || return 1
  while IFS= read -r park; do
    [ -n "$park" ] || continue
    move_park "$park" "$spec" || return 1
  done <<< "$pending"
  park=$("$MOVES" list --kind park --state made | jq -rs --arg s "$spec" \
    '[.[] | select(.spec == $s and (.hold_item // "") != "" and (.unparked // false | not))] | sort_by(.seq) | last // empty | "\(.id) \(.hold_item)"') \
    || return 1
  if [ -n "$park" ]; then
    item=${park#* } park=${park%% *}
    decision=$(mktemp "${TMPDIR:-/tmp}/fm-bridge-unpark.XXXXXX") || return 1
    printf 'unpark %s (from the Bridge, move %s)\n' "$spec" "$id" > "$decision"
    err=$("$CAPTAIN" answer "$item" --decision-file "$decision" --release --if-tagged "[move $park]" 2>&1 >/dev/null) || rc=$?
    rm -f "$decision"
    case "$rc" in
      0) rm -f "$STATE/$item.hold-stop" ;;
      3) ;;  # the park's hold is gone or was replaced: nothing of the park's to lift
      *)
        "$MOVES" refused "$id" "the hold could not be lifted: $(printf '%s' "$err" | tail -n 1)" >/dev/null || return 1
        return 0
        ;;
    esac
    # The park is retired before the unpark is marked made, so a redelivered
    # unpark never finds that park live again.
    "$MOVES" retire-park "$park" >/dev/null || return 1
  fi
  "$MOVES" made "$id" >/dev/null || return 1
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}

if [ -n "$move_verb" ]; then
  # One move at a time per home, so a park and an unpark never interleave.
  mkdir -p "$STATE" || exit 1
  fm_lock_acquire_wait "$STATE/.bridge-moves.lock" || { echo "fm-bridge-hold-note: cannot lock the moves" >&2; exit 1; }
  trap 'fm_lock_release "$STATE/.bridge-moves.lock" || true' EXIT
  move_note "$move_verb" "$first"
  exit $?
fi

# Hold and resume notes one at a time per home, so a Hold and the lead's Resume
# never interleave on the occurrence record.
mkdir -p "$STATE" || exit 1
fm_lock_acquire_wait "$STATE/.bridge-holds.lock" || { echo "fm-bridge-hold-note: cannot lock the hold notes" >&2; exit 1; }
CLEANUP_FILE=
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
hold_note_cleanup() {
  [ -z "$CLEANUP_FILE" ] || rm -f -- "$CLEANUP_FILE"
  fm_lock_release "$STATE/.bridge-holds.lock" || true
}
trap hold_note_cleanup EXIT

# Apply each Bridge message id once, in the order the notes were stored.
APPLIED_DIR="$STATE/bridge-hold-applied"
APPLIED="$APPLIED_DIR/ids"
OCCURRENCES="$APPLIED_DIR/occurrences"
case "$mid" in
  ''|*[!0-9]*) mid= ;;
esac
plain=
[ "$mode" != plain ] || plain=1
if [ -n "$mid" ] && [ -f "$APPLIED" ]; then
  # Already applied, or, for a plain note, a later plain note for this spec was
  # applied first. A release check's notes never fence a plain one.
  awk -v mid="$mid" -v spec="$spec" -v plain="$plain" '
    $1 == mid { found = 1 }
    plain == 1 && $2 == spec && $3 != "auto-hold" && $3 != "if-only" && $1 + 0 > mid + 0 { found = 1 }
    END { exit !found }' "$APPLIED" && exit 0
fi
record_applied() {  # [<verb and outcome>]
  if [ -n "$mid" ]; then
    if ! { mkdir -p "$APPLIED_DIR" && printf '%s %s %s\n' "$mid" "$spec" "${1:-$verb}" >> "$APPLIED"; }; then
      echo "fm-bridge-hold-note: could not record message $mid as applied" >&2
      return 1
    fi
  fi
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}
occurrence_recorded() {  # <held|lifted|any>
  [ -f "$OCCURRENCES" ] || return 1
  awk -v o="$occ" -v s="$spec" -v w="$1" '$1 == o && $2 == s && (w == "any" || $3 == w) { f = 1 } END { exit !f }' "$OCCURRENCES"
}
record_occurrence() {  # <held|lifted>
  ! occurrence_recorded "$1" || return 0
  if ! { mkdir -p "$APPLIED_DIR" && printf '%s %s %s\n' "$occ" "$spec" "$1" >> "$OCCURRENCES"; }; then
    echo "fm-bridge-hold-note: could not record occurrence $occ" >&2
    return 1
  fi
}
stop_marker() {  # <id>: a running build worker stops at its turn end (the session-runner pass)
  [ ! -f "$STATE/$1.meta" ] || [ "$(sed -n 's/^kind=//p' "$STATE/$1.meta" | head -n 1)" != ship ] \
    || : > "$STATE/$1.hold-stop"
}
drop_stop_marker() {  # <id>
  rm -f -- "${STATE:?}/${1:?}.hold-stop"
}
new_item_for_spec() {  # prints the id of a new queued item for the spec
  local new repo
  new=$(printf 'hold-%s' "$(printf '%s' "$spec" | tr '/#' '--' | tr -c 'A-Za-z0-9._\n-' '-')" | cut -c1-80)
  repo=${spec#*/}; repo=${repo%%#*}
  "$SCRIPT_DIR/fm-tasks-axi.sh" add "$new" "Build $spec" --kind ship --repo "$repo" --body "Spec $spec" >/dev/null \
    || { echo "fm-bridge-hold-note: could not add an item for $spec" >&2; return 1; }
  printf '%s\n' "$new"
}
# One outcome word per item for the applied record: what the step printed
# (`held`, `duplicate`, `kept`, `free`, `lifted`), the item, and any holder.
outcome_word() {  # <step output> <id>
  local word holder
  word=${1%% *}
  holder=$(printf '%s' "$1" | awk '{ print $3 }')
  printf '%s:%s%s' "$word" "$2" "${holder:+:$holder}"
}

reason="Bridge Hold: the captain held $spec from the Bridge${extra:+ - $extra}"
spec_items=$(items_for_spec "$spec") || { echo "fm-bridge-hold-note: could not read the work list" >&2; exit 1; }

case "$verb:$mode" in
  hold:auto)
    if occurrence_recorded any; then
      record_applied "auto-hold $occ duplicate" || exit 1
      exit 0
    fi
    if [ -z "$spec_items" ]; then
      spec_items=$(new_item_for_spec) || exit 1
    fi
    outcome=
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      rc=0
      out=$("$CAPTAIN" check-hold "$id" "$occ" --reason "Release check $occ held $spec: $check_reason") || rc=$?
      case "$rc" in
        0) stop_marker "$id" ;;
        3) ;;
        *) echo "fm-bridge-hold-note: could not hold $id for the release check" >&2; exit 1 ;;
      esac
      outcome="$outcome,$(outcome_word "$out" "$id")"
    done <<< "$spec_items"
    record_occurrence held || exit 1
    record_applied "auto-hold $occ ${outcome#,}" || exit 1
    ;;
  resume:if-only)
    # Recorded first, so no copy of this occurrence's Hold ever holds again.
    record_occurrence lifted || exit 1
    outcome=
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      rc=0
      out=$("$CAPTAIN" check-release "$id" "$occ") || rc=$?
      case "$rc" in
        0) drop_stop_marker "$id" ;;
        3) ;;
        *) echo "fm-bridge-hold-note: could not lift the release check's hold on $id" >&2; exit 1 ;;
      esac
      outcome="$outcome,$(outcome_word "$out" "$id")"
    done <<< "$spec_items"
    [ -n "$outcome" ] || outcome=,none
    record_applied "if-only $occ ${outcome#,}" || exit 1
    ;;
  hold:plain)
    id=$(printf '%s\n' "$spec_items" | sed -n 1p)
    if [ -z "$id" ]; then
      id=$(new_item_for_spec) || exit 1
    fi
    # Decided under the task's lock: a free item is held, an item held only by a
    # release check gets the captain's own mark beside it, a captain hold is
    # left, and a hold of another kind is replaced by the captain's, naming it.
    rc=0
    "$CAPTAIN" hold "$id" --reason "$reason" --on parked --beside-check >/dev/null || rc=$?
    case "$rc" in
      0|3) ;;
      *) echo "fm-bridge-hold-note: could not hold $id" >&2; exit 1 ;;
    esac
    stop_marker "$id"
    record_applied || exit 1
    ;;
  resume:plain)
    released=0
    decision=$(mktemp "${TMPDIR:-/tmp}/fm-bridge-hold-note.XXXXXX") || exit 1
    CLEANUP_FILE=$decision
    printf 'resume %s (from the Bridge)\n' "$spec" > "$decision"
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      captain_open "$id" || continue
      "$SCRIPT_DIR/fm-captain-hold.sh" answer "$id" --decision-file "$decision" --release >/dev/null \
        || { echo "fm-bridge-hold-note: could not release $id" >&2; exit 1; }
      drop_stop_marker "$id"
      released=1
    done <<< "$spec_items"
    if [ "$released" -eq 0 ]; then
      fm_wake_append check "bridge-hold:$spec:$(date +%s)" \
        "check: bridge-hold - the Bridge asked to resume $spec, but no held work-list item names that spec; nothing changed" \
        2>/dev/null || true
    fi
    record_applied || exit 1
    ;;
esac
exit 0
