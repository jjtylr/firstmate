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
# Each Bridge message id is applied once: applied ids are recorded in
# state/bridge-hold-applied/ids (`<message id> <spec> <verb>` lines), and a note
# whose id is already there, or older than a later note already applied for the
# same spec, is acknowledged and changes nothing, so a redelivered Hold after a
# later Resume cannot re-hold. A hold on a spec whose task has a running worker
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
first=$(printf '%s\n' "$message" | sed -n 1p)
if ! [[ $first =~ ^[[:space:]]*(hold|resume)[[:space:]]+([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)\#([0-9]+)([[:space:]].*)?$ ]]; then
  exit "$NOT_MINE"
fi
verb=${BASH_REMATCH[1]} spec="${BASH_REMATCH[2]}#${BASH_REMATCH[3]}" extra=${BASH_REMATCH[4]:-}
extra=$(printf '%s' "$extra" | tr -d '\n\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | cut -c1-200)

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

# Apply each Bridge message id once, in the order the notes were stored.
APPLIED_DIR="$STATE/bridge-hold-applied"
APPLIED="$APPLIED_DIR/ids"
case "$mid" in
  ''|*[!0-9]*) mid= ;;
esac
if [ -n "$mid" ] && [ -f "$APPLIED" ]; then
  # Already applied, or a later note for this spec was applied first.
  awk -v mid="$mid" -v spec="$spec" '$1 == mid || ($2 == spec && $1 + 0 > mid + 0) { found = 1 } END { exit !found }' "$APPLIED" \
    && exit 0
fi
record_applied() {
  [ -n "$mid" ] || return 0
  mkdir -p "$APPLIED_DIR" && printf '%s %s %s\n' "$mid" "$spec" "$verb" >> "$APPLIED"
  "$SCRIPT_DIR/fm-holds-refresh.sh" --best-effort || true
}

reason="Bridge Hold: the captain held $spec from the Bridge${extra:+ - $extra}"
ids=$(items_for_spec "$spec") || { echo "fm-bridge-hold-note: could not read the work list" >&2; exit 1; }

case "$verb" in
  hold)
    id=$(printf '%s\n' "$ids" | sed -n 1p)
    if [ -z "$id" ]; then
      id=$(printf 'hold-%s' "$(printf '%s' "$spec" | tr '/#' '--' | tr -c 'A-Za-z0-9._\n-' '-')" | cut -c1-80)
      repo=${spec#*/}; repo=${repo%%#*}
      "$SCRIPT_DIR/fm-tasks-axi.sh" add "$id" "Build $spec" --kind ship --repo "$repo" --body "Spec $spec" >/dev/null \
        || { echo "fm-bridge-hold-note: could not add an item for $spec" >&2; exit 1; }
    fi
    if ! captain_open "$id"; then
      "$SCRIPT_DIR/fm-captain-hold.sh" hold "$id" --reason "$reason" --on parked >/dev/null \
        || { echo "fm-bridge-hold-note: could not hold $id" >&2; exit 1; }
    fi
    # A running build worker stops at its turn end (the session-runner pass).
    [ ! -f "$STATE/$id.meta" ] || [ "$(sed -n 's/^kind=//p' "$STATE/$id.meta" | head -n 1)" != ship ] \
      || : > "$STATE/$id.hold-stop"
    ;;
  resume)
    released=0
    decision=$(mktemp "${TMPDIR:-/tmp}/fm-bridge-hold-note.XXXXXX") || exit 1
    trap 'rm -f "$decision"' EXIT
    printf 'resume %s (from the Bridge)\n' "$spec" > "$decision"
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      captain_open "$id" || continue
      "$SCRIPT_DIR/fm-captain-hold.sh" answer "$id" --decision-file "$decision" --release >/dev/null \
        || { echo "fm-bridge-hold-note: could not release $id" >&2; exit 1; }
      rm -f "$STATE/$id.hold-stop"
      released=1
    done <<< "$ids"
    if [ "$released" -eq 0 ]; then
      fm_wake_append check "bridge-hold:$spec:$(date +%s)" \
        "check: bridge-hold - the Bridge asked to resume $spec, but no held work-list item names that spec; nothing changed" \
        2>/dev/null || true
    fi
    ;;
esac
record_applied
exit 0
