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
# previous file, state directory, now (UTC), today (local date).
holds_document() {  # <previous-file> <state-dir> <now> <today>
  perl -MJSON::PP -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my ($previous, $state, $now, $today) = @ARGV;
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
    my (@names, @holds);
    while (my $line = <STDIN>) {
      chomp $line;
      if ($line =~ /^tasks\[\d+\]\{([^}]*)\}:$/) { @names = split /,/, $1; next; }
      next unless @names && $line =~ /^  (.*)$/;
      my @values = fields($1);
      my %row;
      @row{@names} = @values;
      my $id = value($row{id}) // next;
      next if (value($row{state}) // "") eq "done";
      my $kind = value($row{hold_kind});
      my $reason = value($row{hold_reason});
      next unless defined $kind && defined $reason;
      my $until = value($row{hold_until});
      next if defined $until && $until le $today;
      my $body = $row{body} // "";
      my $held_at = $body =~ /^Captain hold set:[ \t]*(\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}Z)?)[ \t]*$/m ? $1 : undef;
      $held_at //= $kept{join("\0", $id, $kind, $reason)} // $now;
      my $spec;
      if (open(my $meta, "<", "$state/$id.meta")) {
        while (my $m = <$meta>) {
          if ($m =~ /^spec=(\S+)$/) { $spec = $1; last; }
        }
        close $meta;
      }
      if (!defined $spec) {
        my $text = $body;
        $text =~ s/\\n/\n/g;
        if ($text =~ m{\bSpec:?[ \t]+(?:https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)|([\w.-]+/[\w.-]+)\#(\d+))}) {
          $spec = defined $1 ? "$1#$2" : "$3#$4";
        }
      }
      push @holds, {
        item => $id, spec => $spec, hold_kind => $kind, hold_reason => $reason,
        hold_until => $until, held_at => $held_at,
      };
    }
    print $json->encode({written_at => $now, holds => \@holds}), "\n";
  ' "$1" "$2" "$3" "$4"
}

holds_refresh_once() {
  local rows doc now today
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
  doc=$(printf '%s\n' "$rows" | fm_hold_reason_decode_stream \
    | holds_document "$HOLDS_FILE" "$STATE" "$now" "$today") \
    || holds_fail "could not build the holds document"
  printf '%s\n' "$doc" | jq -e '(.written_at | type) == "string" and (.holds | type) == "array"' \
    >/dev/null 2>&1 || holds_fail "the holds document is malformed"
  HOLDS_TMP=$(umask 077; mktemp "$STATE/.holds.json.XXXXXX") \
    || holds_fail "could not create an atomic publication file in $STATE"
  printf '%s\n' "$doc" > "$HOLDS_TMP" || holds_fail "could not write the holds document"
  mv -f -- "$HOLDS_TMP" "$HOLDS_FILE" 2>/dev/null || holds_fail "atomic holds replacement failed: $HOLDS_FILE"
  HOLDS_TMP=
}

if (holds_refresh_once); then
  exit 0
else
  rc=$?
fi
[ "$BEST_EFFORT" -eq 1 ] && exit 0
exit "$rc"
