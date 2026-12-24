#!/usr/bin/env bash
# fm-bridge-hold-note.sh - act on a Bridge "hold" or "resume" note without a model turn.
#
# Usage: fm-bridge-hold-note.sh <note-file>
#
# The Bridge's Inbox gives every released spec a Hold button. Pressing it (or
# Resume) sends this home a mailbox note from sender `bridge` whose body is
#   hold <owner>/<repo>#<N> [reason text]
#   hold <owner>/<repo>#<N> auto <check-id> [reason text]
#   resume <owner>/<repo>#<N>
#   resume <owner>/<repo>#<N> if-auto <check-id>
# bin/fm-inbox.sh calls this script on a saved note before it wakes firstmate,
# so a hold takes effect even when firstmate is mid-turn. docs/configuration.md
# "Bridge hold notes" owns the behavior.
#
# hold   finds the work-list item for the spec (spec= in state/<id>.meta, else a
#        "Spec <issue URL>" or "Spec <owner>/<repo>#<n>" line in its body, the way
#        bin/fm-holds-refresh.sh resolves it) and holds it for the captain through
#        bin/fm-captain-hold.sh hold, with a reason naming the Bridge Hold. When
#        no item exists yet it first adds a queued item for the spec. A repeat
#        of an active hold changes nothing, except that a plain Hold takes over
#        every item for the spec an automatic check holds, so that check's
#        Resume no longer lifts it. The hold is passed as `--on parked`
#        (docs/configuration.md "Bridge signals"): Josh's own Hold asks him
#        nothing. A `[move` in the reason text is stored as `(move`, so typed
#        text never reads as a Park's tag.
# hold ... auto <check-id> is an automatic check's Hold (the check id is 1-64
#        letters, digits, '.', '_', ':' or '-', and the note must carry a numeric
#        message id; anything else is refused). It holds every open item for the
#        spec that has no hold at all, as that check's own
#        (bin/fm-captain-hold.sh hold --auto), and leaves every held item as it
#        is: it never takes over a person's, a decision's, a Park's, or another
#        check's hold.
# resume lifts the hold on each held item for the spec through
#        bin/fm-captain-hold.sh answer --release. When no item for the spec is
#        held it changes nothing and appends one `check: bridge-hold` wake that
#        says so. Any other words after the spec, or on a later line, are
#        refused, never ignored.
# resume ... if-auto <check-id> is an automatic check's Resume (same check id
#        and message id rules as its Hold). It lifts each item whose hold that
#        check still owns (bin/fm-captain-hold.sh answer --release --if-auto,
#        which compares and releases in one step under the item's lock) and
#        leaves every other hold as it is: a plain Hold or Park that took it
#        over, a decision's, or another check's. Leaving everything held is an
#        expected outcome, recorded with the note and never woken about. It
#        never falls back to a plain release.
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
# here at once: park holds the spec's released item with `--on parked` and
# `--park <id>` (the reason tagged `[move <id>]`, the occurrence recorded), and
# unpark lifts only the hold that park still owns.
# A move id already recorded changes nothing, except a park or unpark still
# `received`, which was interrupted and is finished by the redelivered note.
#
# Hold and resume notes run one at a time per home, under the lock moves take.
# Each Bridge message id is applied once: applied ids are recorded in
# state/bridge-hold-applied/ids (`<message id> <spec> <verb>` lines; an
# automatic Hold adds `auto:<check-id> held=<n> kept=<n>`, an automatic
# Resume `auto:<check-id> lifted=<n> kept=<n>`, and a plain note
# `decided=<id>,...`, each item it held or released, empty when none; a plain
# record without the field, from the version before, decided every item), and
# a note whose id is already there is acknowledged and changes nothing. Order
# is kept per stream (the person's plain notes, and each check's notes): a
# note older than a later applied note of its own stream for the spec changes
# nothing, so a redelivered Hold after a later Resume cannot re-hold, except
# that a plain note hides an older plain Hold only on the items it decided
# (the Hold still takes over an automatic hold on every other item, and is
# skipped whole only when every open item was decided) and hides an older
# plain Resume when it decided any item; an automatic Hold older than a later
# applied plain Resume changes nothing; and a plain Resume leaves a hold an
# automatic check placed with a later message. A newer note of another stream
# never hides an older one: each item's ownership settles that order. The id is recorded only once every item is
# handled: a note that stops part way is left for redelivery, and its retry
# lifts only holds the check still owns, never one placed meanwhile. Until
# then its steps are kept in state/bridge-hold-applied/partial (see PARTIAL
# below): the retry counts every item it already decided and never releases
# a hold placed on it since (a plain Resume's release mark, see mark_release,
# tells its own stopped release from a hold placed in the same second), a
# plain Hold's retry holds again, with the person's reason, each item it tried
# and now finds free unless a later applied plain note decided that item, and
# a delayed older note reads those steps as it reads applied records. A hold on a spec whose task has a running worker
# (each item a plain Hold holds or takes over, and each an automatic Hold
# holds) also leaves state/<id>.hold-stop, which the session-runner pass (bin/fm-session-runner-lib.sh)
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
first=$(printf '%s\n' "$message" | sed -n 1p)
MOVE_RE='^[[:space:]]*(order|sooner|park|unpark|model|account|level)[[:space:]]+'
move_verb=
verb='' spec='' extra=''
if [[ $first =~ $MOVE_RE ]]; then
  move_verb=${BASH_REMATCH[1]}
elif ! [[ $first =~ ^[[:space:]]*(hold|resume)[[:space:]]+([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)\#([0-9]+)([[:space:]].*)?$ ]]; then
  exit "$NOT_MINE"
else
  verb=${BASH_REMATCH[1]} spec="${BASH_REMATCH[2]}#${BASH_REMATCH[3]}" extra=${BASH_REMATCH[4]:-}
  extra=$(printf '%s' "$extra" | tr -d '\n\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
fi

# An automatic Hold is `hold <spec> auto <check-id> [reason]`: the owner comes
# only from these validated words of the trusted note, never from reason text.
auto=''
if [ "$verb" = hold ] && [[ $extra =~ ^auto([[:space:]]|$) ]]; then
  if ! [[ $extra =~ ^auto[[:space:]]+([A-Za-z0-9._:-]{1,64})([[:space:]]+(.*))?$ ]]; then
    echo "fm-bridge-hold-note: an automatic hold must be 'hold <spec> auto <check-id> [reason]': $first" >&2
    exit 1
  fi
  auto=${BASH_REMATCH[1]} extra=${BASH_REMATCH[3]:-}
  [[ $mid =~ ^[0-9]{1,20}$ ]] || { echo "fm-bridge-hold-note: an automatic hold needs a numeric message id" >&2; exit 1; }
fi
# A Resume is plain, or exactly `resume <spec> if-auto <check-id>`; other words
# are refused rather than ignored, so a malformed condition never lifts a hold.
# The whole body is the command: anything on a later line is refused too, so a
# condition after a line break is never read as a plain Resume.
if [ "$verb" = resume ] && [ -n "$(printf '%s\n' "$message" | sed 1d | tr -d '[:space:]')" ]; then
  echo "fm-bridge-hold-note: a resume is one line, 'resume <spec>' or 'resume <spec> if-auto <check-id>': $first" >&2
  exit 1
fi
if [ "$verb" = resume ] && [ -n "$extra" ]; then
  if ! [[ $extra =~ ^if-auto[[:space:]]+([A-Za-z0-9._:-]{1,64})$ ]]; then
    echo "fm-bridge-hold-note: a resume must be 'resume <spec>' or 'resume <spec> if-auto <check-id>': $first" >&2
    exit 1
  fi
  auto=${BASH_REMATCH[1]} extra=''
  [[ $mid =~ ^[0-9]{1,20}$ ]] || { echo "fm-bridge-hold-note: an automatic resume needs a numeric message id" >&2; exit 1; }
fi
# Typed text never reads as a Park's `[move <id>]` tag.
extra=$(printf '%s' "$extra" | sed 's/\[move/(move/g' | cut -c1-200)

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

captain_open() {  # <id>: 0 held for the captain, 1 not, anything else cannot tell
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$1" >/dev/null 2>&1
}

# Whether <id> is held, failing the note when the backlog cannot tell: a read
# error is never taken to mean the item is free.
held_or_fail() {  # <id>: 0 held, 1 not held; exits 1 when it cannot tell
  local rc=0
  captain_open "$1" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) echo "fm-bridge-hold-note: cannot tell whether $1 is held (exit $rc); nothing changed for it" >&2; exit 1 ;;
  esac
}

auto_owner() {  # <id>: print `<check-id> <message-id>` when an automatic check placed the item's hold
  # --placed: a placement whose owner is still pending is that check's too.
  "$SCRIPT_DIR/fm-captain-hold.sh" owner "$1" --placed 2>/dev/null
}

auto_owned() {  # <id>: succeed when an automatic check placed the item's hold
  auto_owner "$1" >/dev/null
}

# FM_BRIDGE_HOLD_NOTE_TEST_PAUSE=<file> lets a test stop a note after it has
# read an item's hold and before it applies its change (an automatic Resume's
# lift, a plain Hold's or a Park's hold), until the test removes <file> (at
# most ten seconds).
test_pause() {
  local n=0
  [ -n "${FM_BRIDGE_HOLD_NOTE_TEST_PAUSE:-}" ] || return 0
  : > "$FM_BRIDGE_HOLD_NOTE_TEST_PAUSE.reached"
  while [ -e "$FM_BRIDGE_HOLD_NOTE_TEST_PAUSE" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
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
# tag, so a park interrupted after holding only writes its record if that is
# still missing (fm-captain-hold.sh hold --park finishes it) and is marked made.
move_park() {  # <move-id> <spec>
  local id=$1 spec=$2 items item kind rc err reason
  items=$(items_for_spec "$spec") || { echo "fm-bridge-hold-note: could not read the work list" >&2; return 1; }
  item=$(printf '%s\n' "$items" | sed -n 1p)
  if [ -z "$item" ]; then
    "$MOVES" refused "$id" "no open work item for $spec: it has merged, or has not been released" >/dev/null || return 1
    return 0
  fi
  reason="Bridge Park: the captain parked $spec from the Bridge"
  if "$CAPTAIN" tagged "$item" "[move $id]" >/dev/null 2>&1; then
    rc=0
    err=$("$CAPTAIN" hold "$item" --reason "$reason" --park "$id" --on parked --keep-other-holds 2>&1 >/dev/null) || rc=$?
    case "$rc" in
      0|3) ;;
      *) echo "fm-bridge-hold-note: could not finish the park's hold on $item: $(printf '%s' "$err" | tail -n 1)" >&2; return 1 ;;
    esac
  else
    if [ -f "$STATE/$item.meta" ]; then
      kind=$(sed -n 's/^kind=//p' "$STATE/$item.meta" | head -n 1)
      if [ "$kind" = ship ]; then
        "$MOVES" refused "$id" "$spec has already started building, so a park no longer applies" >/dev/null || return 1
        return 0
      fi
    fi
    # An automatic check's hold is not a stop of the Park's own: the Park
    # takes it over, so that check's Resume cannot lift the Park. Any other
    # captain hold already stops the spec; that is decided under the item's
    # lock (--keep-other-holds), so a decision placed meanwhile stays.
    test_pause
    rc=0
    err=$("$CAPTAIN" hold "$item" --reason "$reason" --park "$id" --on parked \
      --keep-other-holds 2>&1 >/dev/null) || rc=$?
    case "$rc" in
      0) ;;
      3)
        "$MOVES" made "$id" >/dev/null || return 1
        return 0
        ;;
      *) echo "fm-bridge-hold-note: could not hold $item: $(printf '%s' "$err" | tail -n 1)" >&2; return 1 ;;
    esac
  fi
  "$MOVES" made "$id" --hold-item "$item" >/dev/null || return 1
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}

# Unpark: lift the hold the spec's latest live park placed, and only while that
# park still owns it (its hold-owner record matches the open hold); the check
# and the release are one step under the task's lock (fm-captain-hold.sh
# answer --if-park). A park on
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
    err=$("$CAPTAIN" answer "$item" --decision-file "$decision" --release --if-park "$park" 2>&1 >/dev/null) || rc=$?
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

# One hold or resume note at a time per home, and never beside a move.
mkdir -p "$STATE" || exit 1
fm_lock_acquire_wait "$STATE/.bridge-moves.lock" || { echo "fm-bridge-hold-note: cannot lock the Bridge notes" >&2; exit 1; }
trap 'fm_lock_release "$STATE/.bridge-moves.lock" || true' EXIT

# Apply each Bridge message id once, in the order the notes were stored.
APPLIED_DIR="$STATE/bridge-hold-applied"
APPLIED="$APPLIED_DIR/ids"
# What a note not yet recorded in ids has done so far, so its retry keeps each
# item's actual result and a delayed older note sees it: one line per step,
# `<mid> <spec> <verb> <step>`, where <step> is `auto:<check-id>` (an automatic
# note has started), `try=<item> <hold identity or ->` (a plain note is about
# to change the item) or `decided=<item>` (it held or released the item).
# A note's lines are removed once its id is recorded in ids.
PARTIAL="$APPLIED_DIR/partial"
case "$mid" in
  ''|*[!0-9]*) mid= ;;
esac
# A note's stream is its sender's: the person's plain notes are one stream and
# each automatic check's notes another (`auto:<check-id>` in the record).
if [ -n "$auto" ]; then stream="auto:$auto"; else stream=plain; fi
# hidden: the items a later plain note decided, which a delayed plain Hold
# leaves alone (one id per line).
hidden=''
if [ -n "$mid" ] && { [ -f "$APPLIED" ] || [ -f "$PARTIAL" ]; }; then
  # Skip the whole note when it was already applied; or a later note of the
  # same check for this spec was applied or started first; or this is an
  # automatic Hold and the person's later Resume for the spec released an item
  # first.
  # A later plain note decided the items its `decided=<id>,...` lists (none
  # when the list is empty), and the items its unrecorded steps decided; a
  # record without the field, from the version before, decided every item. A
  # delayed plain Hold is skipped only on the items a later plain note
  # decided; a delayed plain Resume is skipped whole when a later plain note
  # decided any item.
  # A later note of another stream never hides this one: ownership, checked
  # under each item's lock, settles that order.
  files=()
  [ ! -f "$APPLIED" ] || files+=("$APPLIED")
  [ ! -f "$PARTIAL" ] || files+=("$PARTIAL")
  hidden=$(awk -v mid="$mid" -v spec="$spec" -v stream="$stream" -v verb="$verb" -v ids="$APPLIED" '
    FILENAME == ids && $1 == mid { whole = 1; next }
    FILENAME != ids && ($1 == mid || $4 !~ /^(auto:|decided=.)/) { next }
    $2 == spec && $1 + 0 > mid + 0 {
      s = ($4 ~ /^auto:/) ? $4 : "plain"
      if (s == stream && s != "plain") whole = 1
      if (verb == "hold" && stream != "plain" && s == "plain" && $3 == "resume") whole = 1
      if (s == "plain" && stream == "plain") {
        if ($4 !~ /^decided=/) whole = 1
        else if ($4 != "decided=") {
          if (verb != "hold") whole = 1
          else { n = split(substr($4, 9), d, ","); for (i = 1; i <= n; i++) if (d[i] != "") hide[d[i]] = 1 }
        }
      }
    }
    END {
      if (whole) { print "-"; exit }
      for (h in hide) print h
    }' "${files[@]}") || { echo "fm-bridge-hold-note: could not read $APPLIED_DIR" >&2; exit 1; }
  [ "$hidden" != - ] || exit 0
fi
applied_extra=''
# A note whose id cannot be recorded is not acknowledged: without the record
# its redelivery would have no duplicate or order fence. The note fails and is
# left for redelivery, which re-applies it (each step is safe to repeat).
record_applied() {
  [ -n "$mid" ] || return 0
  if ! { mkdir -p "$APPLIED_DIR" && printf '%s %s %s%s\n' "$mid" "$spec" "$verb" "$applied_extra" >> "$APPLIED"; } 2>/dev/null; then
    echo "fm-bridge-hold-note: could not record message $mid as applied in $APPLIED" >&2
    exit 1
  fi
  # The note's own steps are in its record now; a stop before this rewrite
  # leaves lines that only repeat what the record says.
  if [ -f "$PARTIAL" ]; then
    if ! { awk -v m="$mid" '$1 != m' "$PARTIAL" > "$PARTIAL.tmp.$$" && mv -f "$PARTIAL.tmp.$$" "$PARTIAL"; } 2>/dev/null; then
      rm -f -- "${PARTIAL:?}.tmp.$$"
    fi
  fi
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}

# This note's steps (see PARTIAL). A step that cannot be recorded fails the
# note before it changes the item, so the retry never loses what it did.
step_add() {  # <step...>
  [ -n "$mid" ] || return 0
  if ! { mkdir -p "$APPLIED_DIR" && printf '%s %s %s %s\n' "$mid" "$spec" "$verb" "$*" >> "$PARTIAL"; } 2>/dev/null; then
    echo "fm-bridge-hold-note: could not record the progress of message $mid in $PARTIAL" >&2
    exit 1
  fi
}
step_done() {  # <step>: this note already recorded <step>
  [ -n "$mid" ] && [ -f "$PARTIAL" ] \
    && awk -v m="$mid" -v s="$spec" -v f="$1" '$1 == m && $2 == s && $4 == f { found = 1 } END { exit !found }' "$PARTIAL"
}
step_tried() {  # <item>: print the hold identity this note's last try on <item> recorded
  [ -n "$mid" ] && [ -f "$PARTIAL" ] \
    && awk -v m="$mid" -v s="$spec" -v f="try=$1" '$1 == m && $2 == s && $4 == f { v = $5; found = 1 } END { if (found) print v; exit !found }' "$PARTIAL"
}
is_hidden() {  # <item>
  printf '%s\n' "$hidden" | grep -qxF -- "$1"
}
drop_hold_stop() {  # <id>
  rm -f -- "${STATE:?}/${1:?}.hold-stop"
}
# A plain Resume's release mark, data/<item>/bridge-release: `<mid> <hold
# identity>`, written just before it releases the hold with that identity.
# Every hold placed on a free item removes it (bin/fm-captain-hold.sh hold),
# so on a retry the mark tells this note's own stopped release from a hold
# placed after it in the same second. The version before neither writes nor
# reads it.
mark_release() {  # <item> <identity>
  [ -n "$mid" ] || return 0
  local f="$DATA/$1/bridge-release"
  if ! { mkdir -p "$DATA/$1" && printf '%s %s\n' "$mid" "$2" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"; } 2>/dev/null; then
    rm -f -- "$f.tmp.$$"
    echo "fm-bridge-hold-note: could not mark the release of $1; nothing changed for it" >&2
    exit 1
  fi
}
release_marked() {  # <item> <identity>: this note's mark for that hold is still on <item>
  [ -n "$mid" ] && [ "$(cat "$DATA/$1/bridge-release" 2>/dev/null)" = "$mid $2" ]
}
drop_release_mark() {  # <item>: remove this note's mark, never another note's
  local f="$DATA/$1/bridge-release"
  [ -n "$mid" ] && [ -f "$f" ] || return 0
  case "$(cat "$f" 2>/dev/null)" in "$mid "*) rm -f -- "$f" ;; esac
}

if [ -n "$auto" ]; then
  reason="Bridge Hold: automatic check $auto held $spec from the Bridge${extra:+ - $extra}"
else
  reason="Bridge Hold: the captain held $spec from the Bridge${extra:+ - $extra}"
fi
ids=$(items_for_spec "$spec") || { echo "fm-bridge-hold-note: could not read the work list" >&2; exit 1; }

# A running build worker stops at its turn end (the session-runner pass).
mark_hold_stop() {  # <id>
  [ ! -f "$STATE/$1.meta" ] || [ "$(sed -n 's/^kind=//p' "$STATE/$1.meta" | head -n 1)" != ship ] \
    || : > "$STATE/$1.hold-stop"
}

hold_item() {  # <id> [hold args...]: hold <id> with this note's reason
  local id=$1
  shift
  "$SCRIPT_DIR/fm-captain-hold.sh" hold "$id" --reason "$reason" --on parked "$@" >/dev/null
}

# An automatic note that has started is newer than every earlier note of its
# check, even before it is recorded: an older one arriving meanwhile changes
# nothing.
[ -z "$auto" ] || step_done "auto:$auto" || step_add "auto:$auto"

case "$verb" in
  hold)
    # The items a later plain note decided are closed now: an older plain
    # Hold never opens a fresh one in their place.
    [ -n "$ids" ] || [ -z "$hidden" ] || exit 0
    if [ -z "$ids" ]; then
      id=$(printf 'hold-%s' "$(printf '%s' "$spec" | tr '/#' '--' | tr -c 'A-Za-z0-9._\n-' '-')" | cut -c1-80)
      repo=${spec#*/}; repo=${repo%%#*}
      "$SCRIPT_DIR/fm-tasks-axi.sh" add "$id" "Build $spec" --kind ship --repo "$repo" --body "Spec $spec" >/dev/null \
        || { echo "fm-bridge-hold-note: could not add an item for $spec" >&2; exit 1; }
      ids=$id
    fi
    if [ -n "$auto" ]; then
      # Every item with no hold becomes this check's; a held item is left as
      # it is, and fm-captain-hold.sh checks that again under the item's lock.
      held=0 kept=0
      while IFS= read -r id; do
        [ -n "$id" ] || continue
        rc=0
        err=$(hold_item "$id" --auto "$auto" --auto-message "$mid" 2>&1) || rc=$?
        case "$rc" in
          0) held=$((held + 1)); mark_hold_stop "$id" ;;
          3) kept=$((kept + 1)) ;;
          *) echo "fm-bridge-hold-note: could not hold $id: $(printf '%s' "$err" | tail -n 1)" >&2; exit 1 ;;
        esac
      done <<< "$ids"
      applied_extra=" auto:$auto held=$held kept=$kept"
    else
      # The first item is held as before; every item an automatic check holds
      # is taken over, so that check's Resume leaves it held. Whether a hold
      # is only an automatic one is decided again under the item's lock
      # (--keep-other-holds), so a decision placed meanwhile is never replaced.
      # Each item this note holds or takes over is a step of its own, so a
      # retry after a stop keeps it decided and asks its worker to stop.
      first_id=$(printf '%s\n' "$ids" | sed -n 1p)
      decided='' open=0
      while IFS= read -r id; do
        [ -n "$id" ] || continue
        # This note decided the item on an earlier, interrupted delivery.
        if step_done "decided=$id"; then
          open=1 decided=${decided:+$decided,}$id
          if held_or_fail "$id" && ! is_hidden "$id"; then mark_hold_stop "$id"; fi
          continue
        fi
        # A later plain note already decided this item: this Hold is older.
        if is_hidden "$id"; then continue; fi
        open=1
        # This note stopped after trying the item: a hold on it that is no
        # automatic check's is this note's own (or one that replaced it), and
        # a free item is held again, since this Hold is the newest word on it
        # whether or not its takeover landed before the release.
        tried=0
        if step_tried "$id" >/dev/null; then
          tried=1
          if held_or_fail "$id"; then
            rc=0; auto_owned "$id" || rc=$?
            case "$rc" in
              0) ;;
              1) step_add "decided=$id"; decided=${decided:+$decided,}$id; mark_hold_stop "$id"; continue ;;
              *) echo "fm-bridge-hold-note: could not read the hold on $id" >&2; exit 1 ;;
            esac
          fi
        fi
        if [ "$tried" -eq 0 ] && [ "$id" != "$first_id" ]; then
          rc=0; auto_owned "$id" || rc=$?
          case "$rc" in
            0) ;;
            1) continue ;;
            *) echo "fm-bridge-hold-note: could not read the hold on $id" >&2; exit 1 ;;
          esac
        fi
        test_pause
        step_add "try=$id -"
        rc=0
        err=$(hold_item "$id" --keep-other-holds 2>&1) || rc=$?
        case "$rc" in
          0) step_add "decided=$id"; decided=${decided:+$decided,}$id; mark_hold_stop "$id" ;;
          3) ;;
          *) echo "fm-bridge-hold-note: could not hold $id: $(printf '%s' "$err" | tail -n 1)" >&2; exit 1 ;;
        esac
      done <<< "$ids"
      # Every open item was decided by a later plain note: the whole Hold is
      # older and is not recorded, as a duplicate is not.
      [ "$open" -eq 1 ] || exit 0
      is_hidden "$first_id" || mark_hold_stop "$first_id"
      applied_extra=" decided=$decided"
    fi
    ;;
  resume)
    if [ -n "$auto" ]; then
      # The decision text is the same on every delivery of this note, so a
      # retry of an interrupted lift finishes it rather than recording twice.
      decision=$(mktemp "${TMPDIR:-/tmp}/fm-bridge-hold-note.XXXXXX") || exit 1
      trap 'rm -f "$decision"; fm_lock_release "$STATE/.bridge-moves.lock" || true' EXIT
      printf 'resume %s if-auto %s (from the Bridge, message %s)\n' "$spec" "$auto" "$mid" > "$decision"
      lifted=0 kept=0
      while IFS= read -r id; do
        [ -n "$id" ] || continue
        if ! held_or_fail "$id"; then
          drop_hold_stop "$id"
          continue
        fi
        test_pause
        rc=0
        err=$("$SCRIPT_DIR/fm-captain-hold.sh" answer "$id" --decision-file "$decision" --release --if-auto "$auto" --auto-message "$mid" 2>&1 >/dev/null) || rc=$?
        case "$rc" in
          0) lifted=$((lifted + 1)); drop_hold_stop "$id" ;;
          3)
            # Someone else's hold stays; a hold this note already lifted on
            # an earlier, interrupted delivery is simply gone.
            if held_or_fail "$id"; then kept=$((kept + 1)); else drop_hold_stop "$id"; fi
            ;;
          *) echo "fm-bridge-hold-note: could not resume $id: $(printf '%s' "$err" | tail -n 1)" >&2; exit 1 ;;
        esac
      done <<< "$ids"
      applied_extra=" auto:$auto lifted=$lifted kept=$kept"
      record_applied
      exit 0
    fi
    released='' newer=0
    decision=$(mktemp "${TMPDIR:-/tmp}/fm-bridge-hold-note.XXXXXX") || exit 1
    trap 'rm -f "$decision"; fm_lock_release "$STATE/.bridge-moves.lock" || true' EXIT
    printf 'resume %s (from the Bridge)\n' "$spec" > "$decision"
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      # This note released the item on an earlier, interrupted delivery: it
      # stays decided, and a hold placed on it since is left alone.
      if step_done "decided=$id"; then
        released=${released:+$released,}$id
        drop_release_mark "$id"
        held_or_fail "$id" || drop_hold_stop "$id"
        continue
      fi
      if ! held_or_fail "$id"; then
        # Free now: a try that stopped part way had released it.
        if step_tried "$id" >/dev/null; then
          step_add "decided=$id"; released=${released:+$released,}$id; drop_release_mark "$id"; drop_hold_stop "$id"
        fi
        continue
      fi
      # The open hold's identity, `<hold-set stamp>#<resolution records>`; a
      # read that cannot tell fails the note, never reads the item as free.
      cur=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$id" --identity 2>/dev/null) && [ -n "$cur" ] \
        || { echo "fm-bridge-hold-note: cannot read the hold on $id; nothing changed for it" >&2; exit 1; }
      # A try that stopped part way: the hold it found is still there (same
      # stamp and records), or its release stopped after writing its record
      # (same stamp, one record more, and this note's release mark still on
      # the item), and the release is applied again; anything else is a hold
      # placed after this note released the item, even one placed in the same
      # second (every hold placed on a free item clears the mark first).
      if tried=$(step_tried "$id"); then
        if [ "$cur" != "$tried" ] && ! { [ "${cur%%#*}" = "${tried%%#*}" ] \
          && [ "${cur##*#}" = "$(( ${tried##*#} + 1 ))" ] && release_marked "$id" "$tried"; }; then
          step_add "decided=$id"; released=${released:+$released,}$id
          drop_release_mark "$id"
          continue
        fi
      fi
      # A delayed Resume leaves a hold an automatic check placed after it.
      if [ -n "$mid" ]; then
        rc=0; owner=$(auto_owner "$id") || rc=$?
        case "$rc" in
          0) if [ "${owner##* }" -gt "$mid" ]; then newer=$((newer + 1)); continue; fi ;;
          1) ;;
          *) echo "fm-bridge-hold-note: could not read the hold on $id" >&2; exit 1 ;;
        esac
      fi
      step_add "try=$id $cur"
      mark_release "$id" "$cur"
      "$SCRIPT_DIR/fm-captain-hold.sh" answer "$id" --decision-file "$decision" --release >/dev/null \
        || { echo "fm-bridge-hold-note: could not release $id" >&2; exit 1; }
      step_add "decided=$id"
      drop_release_mark "$id"
      drop_hold_stop "$id"
      released=${released:+$released,}$id
    done <<< "$ids"
    applied_extra=" decided=$released"
    if [ -z "$released" ] && [ "$newer" -eq 0 ]; then
      fm_wake_append check "bridge-hold:$spec:$(date +%s)" \
        "check: bridge-hold - the Bridge asked to resume $spec, but no held work-list item names that spec; nothing changed" \
        2>/dev/null || true
    fi
    ;;
esac
record_applied
exit 0
