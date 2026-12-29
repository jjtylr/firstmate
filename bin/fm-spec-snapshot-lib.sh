# shellcheck shell=bash
# fm-spec-snapshot-lib.sh - one read of a spec build's tracker issue per
# session start. Sourced, never executed, after bin/fm-session-runner-lib.sh
# (whose spec-line readers it uses). docs/configuration.md "Session-by-session
# builds" owns what a home sees; this header owns the records and the read.
#
# WHY. A builder used to work from the spec text pasted into its brief when the
# task was created, so an edit to the spec never reached a later session, and
# the brief, the runner's model choice, and a quick check could each see
# different words. Each session start now reads the issue once, and that one
# copy is what all three use.
#
# APPLIES (fm_spec_snapshot_applies) to a ship task whose brief carries the
# spec build section (bin/fm-brief.sh --spec-build) and whose recorded spec is a
# tracker issue, <owner>/<repo>#<n>. A spec build spawned with --spec none
# keeps the text its brief carries.
#
# RECORDS, under data/<id>/spec/:
#   <nnn>.json  one copy handed to a session: {ref, read_at, state, title,
#               labels, body}
#   <nnn>.md    that copy's body, carriage returns removed
#   pending.*   the read under way, numbered only once a session takes it
#   current     the <nnn> of the copy the open session's instructions carry
#               (bin/fm-spawn.sh writes it when it renders the launch brief,
#               and the runner's own relaunch writes the same value after it)
#   baseline    shape=<the Build shape line's words> and items=<the Done-when
#               numbers, comma-joined> of the first copy, or of the copy
#               `bin/fm-session-runner.sh spec-accept` last accepted
#   passed.tsv  bin/fm-session-runner-lib.sh's record of each passed item's
#               words ("CHANGED WORDS" there)
#
# THE READ. `gh api repos/<owner>/<repo>/issues/<n>`, one try
# (fm_spec_snapshot_read), or with `wait` retried every
# FM_SPEC_SNAPSHOT_RETRY_SECS (20) seconds for FM_SPEC_SNAPSHOT_WINDOW_SECS
# (180) seconds. FM_SPEC_SNAPSHOT_GH names another command for the read, and
# FM_SPEC_SNAPSHOT_READ_SECS (30) bounds one try.
#
# STOP CASES (fm_spec_snapshot_verdict). A copy cannot start a session when the
# issue has no `build` label (spec-label), when its Build shape line differs
# from the baseline's (spec-shape), or when its Done-when numbers do
# (spec-items). A read that still fails after the window is spec-read. The
# runner raises each as a `needs-decision [key=<that key>]` status line
# (bin/fm-session-runner-lib.sh "SPEC COPY"); a launch or relaunch made by hand
# refuses with the same words (fm_spec_snapshot_start).

if ! declare -F fm_run_timed >/dev/null 2>&1; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-timeout-lib.sh"
fi

# shellcheck disable=SC2034 # read by bin/fm-session-runner-lib.sh
FM_SPEC_SNAPSHOT_KEYS='spec-read spec-label spec-shape spec-items'

_fm_spec_snapshot_ref_ok() {  # <owner>/<repo>#<n>
  local owner repo n
  case "$1" in ?*/?*'#'?*) ;; *) return 1 ;; esac
  owner=${1%%/*}
  repo=${1#*/}
  n=${repo#*#}
  repo=${repo%%#*}
  case "$owner" in '' | *[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$repo" in '' | *[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$n" in '' | 0* | *[!0-9]*) return 1 ;; esac
  return 0
}

# fm_spec_snapshot_applies <brief-file> <spec-ref>: this task's sessions each
# take a fresh copy of the spec.
fm_spec_snapshot_applies() {
  [ -f "$1" ] && grep -qxF "$FM_SESSION_RUNNER_SPEC_LINE" "$1" 2>/dev/null && _fm_spec_snapshot_ref_ok "$2"
}

# fm_spec_snapshot_read <spec-ref> <out.json>: one read of the issue.
fm_spec_snapshot_read() {
  local ref=$1 out=$2 owner repo n raw
  owner=${ref%%/*}
  repo=${ref#*/}
  n=${repo#*#}
  repo=${repo%%#*}
  raw=$(fm_run_timed "${FM_SPEC_SNAPSHOT_READ_SECS:-30}" "${FM_SPEC_SNAPSHOT_GH:-gh}" api "repos/$owner/$repo/issues/$n" 2>/dev/null) || return 1
  printf '%s' "$raw" | jq -e --arg ref "$ref" --argjson at "$(date +%s)" '
    select(type == "object" and (.body | type) == "string")
    | {ref: $ref, read_at: $at, state: (.state // ""), title: (.title // ""),
       labels: [(.labels // [])[] | (if type == "object" then .name else . end) | select(type == "string")],
       body: (.body | gsub("\r"; ""))}' > "$out.tmp" 2>/dev/null \
    && mv -f "$out.tmp" "$out" && return 0
  rm -f "$out.tmp"
  return 1
}

# fm_spec_snapshot_pending <data> <id> <spec-ref> [wait]: read the issue into
# data/<id>/spec/pending.json and pending.md. With wait, a failed read is
# retried until the window closes. Fails when the read did.
fm_spec_snapshot_pending() {
  local dir=$1/$2/spec ref=$3 wait=${4:-} deadline
  mkdir -p "$dir" || return 1
  deadline=$(( $(date +%s) + ${FM_SPEC_SNAPSHOT_WINDOW_SECS:-180} ))
  until fm_spec_snapshot_read "$ref" "$dir/pending.json"; do
    [ "$wait" = wait ] && [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep "${FM_SPEC_SNAPSHOT_RETRY_SECS:-20}"
  done
  jq -r .body "$dir/pending.json" > "$dir/pending.md"
}

_fm_spec_snapshot_shape() {  # <copy.md> -> the Build shape line's words
  _fm_sr_plain < "$1" | grep -i -m 1 '^build shape:' | sed 's/^[^:]*:[[:space:]]*//' | tr -s '[:space:]' ' ' | sed 's/ $//'
}

_fm_spec_snapshot_items() {  # <copy.md> -> the Done-when numbers, comma-joined
  fm_session_runner_spec_items "$1" | cut -f1 | paste -sd, -
}

# fm_spec_snapshot_verdict <data> <id> <copy.md>: succeed when the copy can
# start a session; else print "<key>\t<why>" and fail.
fm_spec_snapshot_verdict() {
  local dir=$1/$2/spec md=$3 json=${3%.md}.json ref shape items was
  ref=$(jq -r '.ref // "the spec"' "$json" 2>/dev/null) || ref='the spec'
  if ! jq -e '.labels | index("build")' "$json" >/dev/null 2>&1; then
    printf 'spec-label\t%s does not carry its build label\n' "$ref"
    return 1
  fi
  [ -f "$dir/baseline" ] || return 0
  shape=$(_fm_spec_snapshot_shape "$md")
  was=$(sed -n 's/^shape=//p' "$dir/baseline" | head -n 1)
  if [ "$shape" != "$was" ]; then
    printf "spec-shape\t%s's Build shape line changed from '%s' to '%s'\n" "$ref" "$was" "$shape"
    return 1
  fi
  items=$(_fm_spec_snapshot_items "$md")
  was=$(sed -n 's/^items=//p' "$dir/baseline" | head -n 1)
  if [ "$items" != "$was" ]; then
    printf "spec-items\t%s's Done-when numbering changed from '%s' to '%s'\n" "$ref" "$was" "$items"
    return 1
  fi
  return 0
}

# fm_spec_snapshot_baseline_set <data> <id> <copy.md>: make this copy's Build
# shape line and Done-when numbers the ones later copies are held to.
fm_spec_snapshot_baseline_set() {
  local dir=$1/$2/spec
  printf 'shape=%s\nitems=%s\n' "$(_fm_spec_snapshot_shape "$3")" "$(_fm_spec_snapshot_items "$3")" > "$dir/baseline.tmp" \
    && mv -f "$dir/baseline.tmp" "$dir/baseline"
}

# fm_spec_snapshot_commit <data> <id>: number the pending copy, set the baseline
# when the task has none, and print the copy's .md path.
fm_spec_snapshot_commit() {
  local dir=$1/$2/spec last n
  [ -f "$dir/pending.json" ] && [ -f "$dir/pending.md" ] || return 1
  last=$(find "$dir" -maxdepth 1 -name '[0-9]*.json' 2>/dev/null | sed -n 's|.*/\([0-9][0-9]*\)\.json$|\1|p' | sort -n | tail -n 1)
  n=$(printf '%03d' $(( 10#${last:-0} + 1 )))
  mv -f "$dir/pending.json" "$dir/$n.json" && mv -f "$dir/pending.md" "$dir/$n.md" || return 1
  [ -f "$dir/baseline" ] || fm_spec_snapshot_baseline_set "$1" "$2" "$dir/$n.md" || return 1
  printf '%s\n' "$dir/$n.md"
}

# fm_spec_snapshot_start <data> <id> <spec-ref> [wait]: the copy for a session
# about to start. Prints its .md path, or prints "<key>\t<why>" and fails: a
# failed read, or a copy fm_spec_snapshot_verdict refuses.
fm_spec_snapshot_start() {
  local why
  if ! fm_spec_snapshot_pending "$1" "$2" "$3" "${4:-}"; then
    printf 'spec-read\t%s could not be read from its tracker\n' "$3"
    return 1
  fi
  if ! why=$(fm_spec_snapshot_verdict "$1" "$2" "$1/$2/spec/pending.md"); then
    printf '%s\n' "$why"
    return 1
  fi
  fm_spec_snapshot_commit "$1" "$2"
}

# fm_spec_snapshot_options <key> <task-id>: what firstmate can do about a stop
# case, as the end of its decision line.
fm_spec_snapshot_options() {
  case "$1" in
    spec-read) printf 'options: restore the read (the tracker, its login, or the issue), or stop the build' ;;
    spec-label) printf 'options: put the build label back, or stop the build' ;;
    *) printf 'options: restore the spec, or accept the change with bin/fm-session-runner.sh spec-accept %s' "$2" ;;
  esac
}

# fm_spec_snapshot_owned <data> <id> <path>: the path is one of this task's
# numbered copies.
fm_spec_snapshot_owned() {
  case "$3" in "$1/$2/spec/"[0-9]*.md) [ -f "$3" ] && [ -f "${3%.md}.json" ] ;; *) return 1 ;; esac
}

# fm_spec_snapshot_set_current <data> <id> <copy.md>, and
# fm_spec_snapshot_current <data> <id>, which prints the current copy's .md
# path or fails when the task has none.
fm_spec_snapshot_set_current() {
  local dir=$1/$2/spec n
  n=$(basename "$3" .md)
  printf '%s\n' "$n" > "$dir/current.tmp" && mv -f "$dir/current.tmp" "$dir/current"
}

fm_spec_snapshot_current() {
  local dir=$1/$2/spec n
  n=$(sed -n 1p "$dir/current" 2>/dev/null)
  case "$n" in '' | *[!0-9]*) return 1 ;; esac
  [ -f "$dir/$n.md" ] || return 1
  printf '%s\n' "$dir/$n.md"
}

# fm_spec_snapshot_first <data> <id>: print the lowest-numbered copy's .md path,
# the one the build's first session was given, or fail when the task has none.
fm_spec_snapshot_first() {
  local copy
  for copy in "$1/$2/spec/"[0-9]*.md; do
    [ -f "$copy" ] || return 1
    printf '%s\n' "$copy"
    return 0
  done
}

# fm_spec_launch_checkpoint <task-data>: preserve both published inputs in a
# private directory on the same filesystem, including whether each existed.
fm_spec_launch_checkpoint() {
  local task=$1 save path
  save=$(mktemp -d "$task/.launch-checkpoint.XXXXXX") || return 1
  for path in launch-brief.md spec/current; do
    [ -e "$task/$path" ] || continue
    if ! cp -p -- "$task/$path" "$save/${path##*/}"; then
      rm -rf -- "$save"
      return 1
    fi
  done
  printf '%s\n' "$save"
}

# fm_spec_launch_restore <task-data> <checkpoint>: restore the two published
# inputs, leaving the checkpoint in place if a restore fails.
fm_spec_launch_restore() {
  local task=$1 save=$2 path rc=0
  for path in launch-brief.md spec/current; do
    if [ -f "$save/${path##*/}" ]; then
      cp -p -- "$save/${path##*/}" "$save/restore" && mv -f -- "$save/restore" "$task/$path" || rc=1
    else
      rm -f -- "$task/$path" || rc=1
    fi
  done
  return "$rc"
}

# fm_spec_snapshot_item_hash <copy.md> <item>: a hash of the item's Done-when
# words in that copy, empty when the copy has no such item.
fm_spec_snapshot_item_hash() {
  local text
  text=$(fm_session_runner_spec_items "$1" | awk -F '\t' -v k="$2" '$1 == k { print $2; exit }')
  [ -n "$text" ] || return 0
  printf '%s' "$text" | git hash-object --stdin
}

# fm_spec_snapshot_insert <copy.md>: a brief on stdin, printed with the copy
# placed at the end of `## Captain's intent` (just before `## Firstmate spec`),
# or, in a brief without that heading, before the first top-level heading after
# `# Task`, or at the end. The copy's headings are pushed down to level three or
# below, so the whole copy stays inside the intent subsection every reader of
# the brief takes by heading (bin/fm-brief-heading-lib.sh).
fm_spec_snapshot_insert() {
  local md=$1 json=${1%.md}.json ref at
  ref=$(jq -r '.ref // ""' "$json" 2>/dev/null) || ref=
  at=$(jq -r '.read_at // 0 | todate' "$json" 2>/dev/null) || at=
  FM_SPEC_COPY=$md FM_SPEC_REF=$ref FM_SPEC_AT=$at perl -e '
    use strict; use warnings;
    sub fence { my ($l, $st) = @_;
      if ($l =~ /^ {0,3}(`{3,}|~{3,})(.*)$/) {
        my ($m, $rest) = ($1, $2);
        if (!$st->{on}) { $st->{on} = 1; $st->{c} = substr($m, 0, 1); $st->{n} = length $m }
        elsif (substr($m, 0, 1) eq $st->{c} && length($m) >= $st->{n} && $rest =~ /^\s*$/) { $st->{on} = 0 }
        return 1;
      }
      return $st->{on};
    }
    open my $fh, "<", $ENV{FM_SPEC_COPY} or exit 1;
    my @copy = <$fh>; close $fh;
    chomp @copy;
    shift @copy while @copy && $copy[0] !~ /\S/;
    pop @copy while @copy && $copy[-1] !~ /\S/;
    my ($min, %st) = (7);
    for my $l (@copy) { next if fence($l, \%st); $min = length $1 if $l =~ /^ {0,3}(#{1,6})(?:\s|$)/ && length $1 < $min }
    my $push = $min < 3 ? 3 - $min : 0;
    %st = ();
    for my $l (@copy) { next if fence($l, \%st); $l =~ s/^( {0,3})(#{1,6})(?=\s|$)/$1 . ("#" x $push) . $2/e }
    my @block = ("The spec as it stood when this session started" . ($ENV{FM_SPEC_REF} ne "" ? ", $ENV{FM_SPEC_REF}" : "")
      . ($ENV{FM_SPEC_AT} ne "" ? ", read $ENV{FM_SPEC_AT}" : "")
      . ". It replaces any other copy of the spec in these instructions.", "", @copy, "");
    my @brief = <STDIN>; chomp @brief;
    my ($task, $at) = (0, -1);
    %st = ();
    for my $i (0 .. $#brief) {
      next if fence($brief[$i], \%st);
      if ($brief[$i] eq "# Task") { $task = 1; next }
      next unless $task;
      if ($brief[$i] eq "## Firstmate spec") { $at = $i; last }
      if ($brief[$i] =~ /^#(?:\s|$)/) { $at = $i; last }
    }
    if ($at < 0) { push @brief, "", @block }
    else {
      unshift @block, "" if $at > 0 && $brief[$at - 1] =~ /\S/;
      splice @brief, $at, 0, @block;
    }
    print "$_\n" for @brief;
  '
}
