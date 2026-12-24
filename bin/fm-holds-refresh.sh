#!/usr/bin/env bash
# fm-holds-refresh.sh - publish this home's held work-list items as state/holds.json.
#
# Usage: fm-holds-refresh.sh [--best-effort]
#
# state/holds.json is a small document the Bridge reads the same way it reads
# state/home-summary.json (docs/configuration.md "Holds file" owns the fields):
#   {"written_at": <ISO 8601 UTC>, "holds": [{item, spec, hold_kind,
#    hold_reason, hold_until, held_at}, ...]}
# One entry per held work-list item, an empty list when nothing is held. A hold
# whose hold-until date has arrived is expired and is not listed.
#
# The file is rewritten whole on every refresh, from the home's own backlog, so a
# stale or missing file heals on the next refresh. The writer is bin/fm-captain-hold.sh
# after every hold, release, or close, plus session start, teardown, and the
# watcher's side-band publication (which is what drops an expired hold).
#
# held_at comes from the machine-written "Captain hold set:" line a captain hold
# keeps in its task body. A hold without one keeps the held_at an earlier file
# recorded for the same item, kind, and reason, else this refresh's time.
# spec is the item's recorded spec (spec= in state/<id>.meta), else the spec its
# body names on a "Spec <issue URL>" or "Spec <owner>/<repo>#<n>" line, else null.
#
# With config/bridge-signals (docs/configuration.md "Bridge signals"), each
# entry but a limits one also carries `on`, and spec is the item's recorded
# spec, else the spec of the origin its hold was raised from, else the body
# line. `on` is `parked` for a dated hold or a kind other than captain, else
# what data/<id>/hold-on.json (bin/fm-captain-hold.sh) records for this hold's
# stamp, else `parked` for a Bridge Hold and `josh` for the rest.
#
# A release check's hold (its record format is owned by bin/fm-hold-reason-lib.sh)
# also carries `check`, the check's occurrence id, and `held_by`, the holders in
# the record in order (`check`, then `captain` when the captain's own Hold was
# added beside it); its reason is the record's reasons joined, its held_at the
# record's first set time when the body has no stamp, and its `on` is `parked`.
#
# While the Claude limits gate reads low (fm_claude_limits_gate in
# bin/fm-claude-limits-lib.sh; this script reads state/claude-limits.json and
# never writes it), each waiting Claude item also gets one display-only entry
# of hold_kind "limits", beside any captain entry it has: hold_reason
# "Claude limits low: <n>% left, resets <Sun 13 Dec, 5:00 PM Central>", where
# <n> is the roomier account's reading, hold_until the reset's Central date,
# and held_at the time the gate went low. A waiting item is a queued one whose
# recorded harness (harness= in state/<id>.meta) is claude, or, with no
# recorded harness, whose home's crew harness (bin/fm-harness.sh crew) is; or
# an in-flight one on claude that the session runner marked as waiting
# (state/claude-limits-blocked/<id>) and whose turn is not running
# (state/<id>.busy-state). Nothing in firstmate reads these entries back. An
# ok, unknown, or stale gate, or a home with no config/claude-accounts, adds
# none, and a work-list read that fails here only leaves them out.
#
# Publication is atomic: a unique temporary file in the state directory is
# renamed over the file, serialized by a home-local lock, so a reader sees the
# prior or the new complete document and never a torn one. With --best-effort a
# failure is silent and the exit status is zero, so a caller's own result never
# depends on this side-band file.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
HOLDS_FILE="$STATE/holds.json"
HOLDS_LOCK="$STATE/.holds-refresh.lock"
HOLDS_TIMEOUT=${FM_HOLDS_REFRESH_TIMEOUT:-20}
BEST_EFFORT=0
HOLDS_TMP=
HOLDS_LOCK_HELD=0

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  '') ;;
  --best-effort) BEST_EFFORT=1 ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
case "$HOLDS_TIMEOUT" in
  ''|*[!0-9]*|0) HOLDS_TIMEOUT=20 ;;
esac

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-claude-limits-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-claude-limits-lib.sh"

# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
holds_cleanup() {
  [ -z "$HOLDS_TMP" ] || rm -f -- "$HOLDS_TMP" 2>/dev/null || true
  if [ "$HOLDS_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$HOLDS_LOCK" || true
    HOLDS_LOCK_HELD=0
  fi
}

holds_fail() {
  [ "$BEST_EFFORT" -eq 1 ] || printf 'fm-holds-refresh: %s\n' "$1" >&2
  exit "${2:-1}"
}

# Turn the decoded `tasks-axi list` rows into the holds document. Arguments:
# previous file, state directory, now (UTC), today (local date), and for the
# limits entries the crew harness, reason, date, and held_at (an empty reason
# adds none), then the data directory and 1 when config/bridge-signals is set.
# Rows after a `@@limits` line are the queued and in-flight items
# the limits entries are chosen from.
holds_document() {  # <previous-file> <state-dir> <now> <today> <crew-harness> <reason> <until> <held-at> <data-dir> <signals>
  perl -MJSON::PP -MMIME::Base64=encode_base64,decode_base64 -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my ($previous, $state, $now, $today, $crew, $lreason, $luntil, $lheld, $data, $signals) = @ARGV;
    $lreason //= "";
    my $json = JSON::PP->new->allow_nonref->canonical;
    my %kept;
    if (open(my $fh, "<:encoding(UTF-8)", $previous)) {
      local $/;
      my $old = eval { $json->decode(<$fh>) };
      if (ref($old) eq "HASH" && ref($old->{holds}) eq "ARRAY") {
        for my $h (@{$old->{holds}}) {
          next unless ref($h) eq "HASH" && defined $h->{item} && defined $h->{held_at};
          $kept{join("\0", $h->{item}, $h->{hold_kind} // "", $h->{hold_reason} // "")} = $h->{held_at};
        }
      }
    }
    sub fields {
      my ($line) = @_;
      my @out;
      while ($line =~ /\G(?:"((?:[^"\\]|\\.)*)"|([^,]*))(?:,|\z)/gc) {
        push @out, defined $1 ? $json->decode("\"$1\"") : $2;
        last if pos($line) >= length($line);
      }
      return @out;
    }
    sub value { my ($v) = @_; return (!defined $v || $v eq "" || $v eq "-") ? undef : $v; }
    # The hold record of a release check (bin/fm-hold-reason-lib.sh), or undef.
    sub check_record {
      my ($stored) = @_;
      return undef unless defined $stored && $stored =~ /\Afm-hold-v2:([A-Za-z0-9+\/]+={0,2})\z/;
      my $payload = $1;
      my $bytes = decode_base64($payload);
      return undef unless encode_base64($bytes, "") eq $payload;
      my $rec = eval { JSON::PP->new->utf8->decode($bytes) };
      return undef unless ref($rec) eq "HASH" && ($rec->{v} // "") eq "2" && ref($rec->{holds}) eq "ARRAY" && @{$rec->{holds}};
      my $first = $rec->{holds}[0];
      return undef unless ref($first) eq "HASH" && ($first->{by} // "") eq "check" && defined $first->{occurrence};
      return undef if grep { ref($_) ne "HASH" || !defined $_->{reason} || ref($_->{reason}) } @{$rec->{holds}};
      return $rec;
    }
    sub meta_field {
      my ($id, $key) = @_;
      open(my $meta, "<", "$state/$id.meta") or return undef;
      while (my $m = <$meta>) {
        if ($m =~ /^\Q$key\E=(\S+)$/) { close $meta; return $1; }
      }
      close $meta;
      return undef;
    }
    sub spec_of {
      my ($id, $body) = @_;
      my $spec = meta_field($id, "spec");
      if (!defined $spec) {
        my $text = $body;
        $text =~ s/\\n/\n/g;
        if ($text =~ m{\bSpec:?[ \t]+(?:https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)|([\w.-]+/[\w.-]+)\#(\d+))}) {
          $spec = defined $1 ? "$1#$2" : "$3#$4";
        }
      }
      return $spec;
    }
    sub hold_on_record {
      my ($id, $stamp) = @_;
      open(my $fh, "<", "$data/$id/hold-on.json") or return {};
      local $/;
      my $rec = eval { JSON::PP->new->utf8->decode(<$fh>) };
      close $fh;
      return (ref($rec) eq "HASH" && ($rec->{set} // "") eq $stamp) ? $rec : {};
    }
    # A queued item waits when it would start on Claude; an in-flight one when
    # the session runner marked it waiting and its turn is not running.
    sub limits_waiting {
      my ($id, $st) = @_;
      my $harness = meta_field($id, "harness");
      if ($st eq "queued") { return (($harness // $crew // "") eq "claude"); }
      return 0 unless $st eq "in_flight" && ($harness // "") eq "claude" && -e "$state/claude-limits-blocked/$id";
      if (open(my $busy, "<", "$state/$id.busy-state")) {
        my $b = <$busy> // "";
        close $busy;
        return 0 if $b =~ /(?:^|\s)state=busy(?:\s|$)/;
      }
      return 1;
    }
    my (@names, @holds, @limits, %seen, $mode);
    $mode = "held";
    while (my $line = <STDIN>) {
      chomp $line;
      if ($line eq "\@\@limits") { $mode = "limits"; @names = (); next; }
      if ($line =~ /^tasks\[\d+\]\{([^}]*)\}:$/) { @names = split /,/, $1; next; }
      next unless @names && $line =~ /^  (.*)$/;
      my @values = fields($1);
      my %row;
      @row{@names} = @values;
      my $id = value($row{id}) // next;
      next if (value($row{state}) // "") eq "done";
      if ($mode eq "limits") {
        next if $lreason eq "" || $seen{$id}++;
        next unless limits_waiting($id, value($row{state}) // "");
        push @limits, {
          item => $id, spec => spec_of($id, $row{body} // ""), hold_kind => "limits", hold_reason => $lreason,
          hold_until => value($luntil), held_at => value($lheld) // $now,
        };
        next;
      }
      my $kind = value($row{hold_kind});
      my $reason = value($row{hold_reason});
      next unless defined $kind && defined $reason;
      my $until = value($row{hold_until});
      next if defined $until && $until le $today;
      my $body = $row{body} // "";
      my $held_at = $body =~ /^Captain hold set:[ \t]*(\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}Z)?)[ \t]*$/m ? $1 : undef;
      my %extra;
      my $record = $kind eq "captain" ? check_record($reason) : undef;
      if ($record) {
        $reason = join("; ", map { $_->{reason} } @{$record->{holds}});
        $extra{check} = $record->{holds}[0]{occurrence};
        $extra{held_by} = [map { $_->{by} } @{$record->{holds}}];
        $held_at //= $record->{holds}[0]{set};
      }
      my $spec;
      if ($signals) {
        my $rec = hold_on_record($id, $held_at // "");
        $extra{on} = ($kind ne "captain" || defined $until || $record) ? "parked"
          : $rec->{on} // ($reason =~ /^Bridge Hold:/ ? "parked" : "josh");
        # The Bridge card a hold on Josh asks him through, as this lifecycle recorded it.
        $extra{card} = $rec->{card} if $extra{on} eq "josh" && defined $rec->{card} && $rec->{card} ne "";
        my @origins = $body =~ /^Captain hold origin: (\S+)$/mg;
        $spec = meta_field($id, "spec") // $rec->{spec};
        $spec //= meta_field($origins[-1], "spec") if @origins;
      }
      $held_at //= $kept{join("\0", $id, $kind, $reason)} // $now;
      push @holds, {
        item => $id, spec => $spec // spec_of($id, $body), hold_kind => $kind, hold_reason => $reason,
        hold_until => $until, held_at => $held_at, %extra,
        ($reason =~ /\[move ([A-Za-z0-9._:-]+)\]/ ? (move => $1) : ()),
      };
    }
    print $json->encode({written_at => $now, holds => [@holds, @limits]}), "\n";
  ' "$@"
}

# limits_rows: when the Claude limits gate reads low, sets LIMITS_ARGS to the
# limits arguments of holds_document and LIMITS_ROWS to the queued and
# in-flight rows the entries are chosen from; leaves both empty otherwise.
# Display only, so a failed read leaves the entries out rather than failing
# the refresh.
LIMITS_ARGS=("" "" "" "")
LIMITS_ROWS=
limits_rows() {
  local gate reset reason until held crew queued flight
  [ -e "$CONFIG/claude-accounts" ] || return 0
  gate=$(fm_claude_limits_gate "$STATE" "$CONFIG")
  case "$gate" in low\ *) reset=${gate#low } ;; *) return 0 ;; esac
  reason="Claude limits low: $(fm_claude_limits_best "$STATE")% left, resets $(fm_claude_limits_central "$reset")"
  until=$(TZ=America/Chicago jq -rn --arg t "$reset" '$t | sub("\\.[0-9]+"; "") | fromdateiso8601 | strflocaltime("%Y-%m-%d")' 2>/dev/null) || until=
  held=$(jq -r '.low_since | if type == "number" then todate else empty end' "$STATE/claude-limits.json" 2>/dev/null) || held=
  crew=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-harness.sh" crew 2>/dev/null) || crew=
  queued=$(FM_TASKS_AXI_TIMEOUT="$HOLDS_TIMEOUT" fm_backlog_row_list "$DATA" --state queued --fields body 2>/dev/null) || return 0
  flight=$(FM_TASKS_AXI_TIMEOUT="$HOLDS_TIMEOUT" fm_backlog_row_list "$DATA" --state in_flight --fields body 2>/dev/null) || return 0
  LIMITS_ARGS=("$crew" "$reason" "$until" "$held")
  LIMITS_ROWS=$(printf '%s\n%s\n' "$queued" "$flight")
}

holds_refresh_once() {
  local rows doc now today signals
  mkdir -p "$STATE" 2>/dev/null || holds_fail "state directory is unavailable: $STATE"
  trap holds_cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  fm_lock_acquire_wait "$HOLDS_LOCK"
  HOLDS_LOCK_HELD=1
  rows=$(FM_TASKS_AXI_TIMEOUT="$HOLDS_TIMEOUT" fm_backlog_row_list "$DATA" \
    --state held --fields hold_kind,hold_reason,hold_until,body 2>&1) \
    || holds_fail "could not read the held work-list items"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  today=$(date +%Y-%m-%d)
  limits_rows
  signals=
  [ ! -e "$CONFIG/bridge-signals" ] || signals=1
  doc=$({ printf '%s\n' "$rows" | fm_hold_reason_decode_stream toon keep-records; printf '@@limits\n%s\n' "$LIMITS_ROWS"; } \
    | holds_document "$HOLDS_FILE" "$STATE" "$now" "$today" "${LIMITS_ARGS[@]}" "$DATA" "$signals") \
    || holds_fail "could not build the holds document"
  printf '%s\n' "$doc" | jq -e '(.written_at | type) == "string" and (.holds | type) == "array"' \
    >/dev/null 2>&1 || holds_fail "the holds document is malformed"
  HOLDS_TMP=$(umask 077; mktemp "$STATE/.holds.json.XXXXXX") \
    || holds_fail "could not create an atomic publication file in $STATE"
  printf '%s\n' "$doc" > "$HOLDS_TMP" || holds_fail "could not write the holds document"
  mv -f -- "$HOLDS_TMP" "$HOLDS_FILE" 2>/dev/null || holds_fail "atomic holds replacement failed: $HOLDS_FILE"
  HOLDS_TMP=
}

rc=0
(holds_refresh_once) || rc=$?
# state/moves.json carries its own written_at, which the Bridge reads as
# freshness, and its presence tells the Bridge this home takes moves, so every
# refresh writes it, creating the empty record in a home that has none.
FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-moves.sh" touch >/dev/null 2>&1 \
  || { [ "$BEST_EFFORT" -eq 1 ] || echo "fm-holds-refresh: could not write $STATE/moves.json" >&2; [ "$rc" -ne 0 ] || rc=1; }
[ "$BEST_EFFORT" -eq 1 ] && exit 0
exit "$rc"
