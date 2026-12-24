# shellcheck shell=bash
# fm-fix-check-lib.sh - the fix check of the last review round's critical findings.
# Sourced by bin/fm-session-runner-lib.sh, never executed;
# `bin/fm-session-runner.sh fix-check <task-id>` is the command, and the
# merge gate in bin/fm-pr-merge.sh reads the record.
#
# WHY. Review rounds stop at two, and at one when the spec's review level is
# light (bin/fm-session-runner-lib.sh "REVIEW ROUNDS"), so nothing looked again
# at the fixes of that last round's critical findings before the pull request
# merged. What follows says round two; at light it is round one. At the other
# levels round one's critical findings need the check too, unless a round two is
# handed over, which looks at their fixes itself and drops round one's record. A fresh reviewer now reads only
# those findings and the diff of their fixes at the pull request's head.
#
# WHEN. fm_session_runner_review writes the record when round two has at
# least one `critical:` finding, for a session-by-session run and for a spec
# build run as one conversation alike. For a run, the pass that sees round
# two's fresh `done` line starts the check detached instead of finishing the
# run, and the first pass after the check passes finishes it. A climb
# finishes by rescoring its fixes, as before, and firstmate runs its check
# once the rescored version is delivered, as for a one-conversation build. For a one-conversation build firstmate
# runs the command once the worker has pushed its fixes and reported done; the
# merge gate refuses until it passes, so it cannot be forgotten.
#
# RECORD. state/<id>.fix-check for round two, key=value. Round one's is
# state/<id>.fix-check-one and is read only while the first file asks for no
# check: the version before reads that file and can only check round two, so a
# round-one check written there would block a merge it could never clear. When
# round one's check fails, the first file gets its fails= line alone, because
# the runner of either version names the worker's fix-check-<n>.md from it.
#   required=1     a fix check must pass before the pull request merges
#   round=<n>      the review round it checks; 2 in a record without it
#   by_hand=1      round one's, where a round two may still come: no pass
#                  starts the first check, so firstmate runs it or hands over
#                  round two
#   base=<sha>     the branch tip when that round was handed over; the diff
#                  the reviewer reads runs from here to the checked head
#                  (THE CHECK)
#   state=due | queued | running | pass | fail | error | stopped
#   fails=<n>      checks that found a fix not done (two stop the build)
#   fail_head=<sha> latest head found not fixed; a retry needs a new head
#   started=<epoch> when the check was queued or claimed
#   pid, attempt   live owner and unique claim of a running check
#   head=<sha>     the head the latest check read
#   pass_head=<sha> the head a pass holds for, and only that head
#   reason=<text>  why the latest check could not run (state=error)
#   ruled_after=<n> checks asked before the latest ruling's grant; none of
#                  them is taken up after it (ONE CHECK PER HEAD)
#
# THE CHECK (fm_fix_check_run). It reads the pull request's head from the
# forge, gives a fresh headless, read-only reviewer (the review profile of
# the builder's family, as a quick check uses) only round two's critical
# findings, from data/<id>/review-<round>.md, and the build's own diff from
# <base> to <head>, within the quick check's time limit.
#   The diff. When nothing on the build's own line (the first parents from
#   head back to base) merged in commits base does not hold, it is
#   `git diff <base> <head>`, as before. When some merge brought in commits of
#   the task's base_branch= (else the default branch: origin/HEAD, then main
#   or master), the newest such commit M is merged into base with
#   `git merge-tree --write-tree` - conflicts left as markers, its objects in
#   a private store so the task's copy is not touched - and the diff runs from
#   that tree to head. It so leaves out what came only from the branch and
#   keeps everything the build did: its own commits, its edits to files the
#   branch also changed, and how it resolved each conflict. Commits merged in
#   from any other branch stay in. A commit counts as the branch's when the
#   forge's tip of it (fetched when absent), origin/<branch> or <branch> holds
#   it. The check ends as an error, below, when the build's own changes cannot
#   be told apart (no branch to read, two merges where neither holds the
#   other, M holding one of the build's own commits, git failing), and when
#   the diff is over FM_FC_DIFF_MAX (400000) bytes, rather than judging a cut
#   diff. The prompt's heading over the diff says which of the two it is.
# The answer is one `R<round>.<k>: FIXED` or
# `R<round>.<k>: NOT FIXED - <why>` line per finding and a last line `VERDICT: pass`
# or `VERDICT: fail`. Anything else is an error: it does not count as a failed
# fix, it tells firstmate once, and the check is run again by hand.
#   pass   records pass_head; a run's next pass finishes it.
#   fail   the first writes data/<id>/fix-check-1.md, the findings still open
#          as `- [ ] F<round>.<k>. ...` lines for a `## Review round <round> fix check`
#          heading in the build's notes; a run starts one more fix session on it,
#          and for a one-conversation build firstmate sends the file to the
#          worker. The second publishes its escalation, then stops the build
#          (state=stopped; a run stops as bin/fm-session-runner-lib.sh
#          _fm_sr_stop does), appends one wake, and asks the architect of the
#          spec's repository on the Bridge, proving delivery ("TWO FAILURES"
#          below); no automatic check runs again.
# Each check writes its prompt, answer and the reviewer's exit (<n>.rc) under
# data/<id>/fix-check/.
#
# NEW SCOPE. The affected paths are the files the corrections change that the
# findings name. When the findings name any, the files changed beyond them are
# new scope: the prompt lists them, and the answer must carry one
# `SCOPE: clear` or `SCOPE: problem - <why>` line before its VERDICT; a
# problem fails the check and goes back as `- [ ] F<round>.0. new scope beyond
# the findings: <files> (problem: <why>)`. When the findings name no file, the
# whole diff is the corrections and no SCOPE line is asked.
# WIDENING FOR A REVIEW. A review of this pull request that ran and is not yet
# handed over (bin/fm-review-proof-lib.sh fm_review_links_unhanded) makes the
# check an error, asking for its handover, so the corrections are judged with
# every required review's findings; one linked after the last round widens
# that round (bin/fm-session-runner-lib.sh "WIDENING"), and its critical
# findings are judged with the round's own.
# ONE CHECK PER HEAD. A head is judged once: a pass or failure recorded for it
# is not asked again, and a check of the same round, head and reviewer that a
# cut stopped after the reviewer answered (exit 0 in <n>.rc, its answer still
# one line per finding) is taken up instead of asking again, whether or not
# its findings record was written, unless a ruling granted another check after
# it (ruled_after=<checks asked before the grant>). Any other linked check a
# cut left without findings is recorded as an error, once.
# Before its reviewer runs, check <n> publishes its link data/<id>/link-<id>-fc<n>
# (the build, pull request, head, round and reviewer), and its outcome, pass,
# fail or error, as data/<id>/findings-<id>-fc<n>; a link a cut left without
# findings is closed as an error by the next check (bin/fm-review-proof-lib.sh).
# A reviewer that is not independent of the builder is an error, not a check.
#
# A RULING. The spec's architect may rule that some findings are deferred to
# another issue or settled; `bin/fm-session-runner.sh fix-ruling <task-id>
# <ruling-file>` records it for the current check, and every later check of
# that round reads it by itself. The file has one `Ruling: <https link>` line,
# the link to where the architect wrote it, and one line per finding:
#   <id> | deferred <https issue link> | whole | <reason>
#   <id> | settled <reference> | part: <the part ruled on> | <reason>
# The id is R<round>.<k> or F<round>.<k>; blank and `#` lines are skipped. A
# finding excused whole is not judged. One excused in part is judged, and the
# reviewer is told that part is out of scope. A finding the ruling does not
# name is judged as before. Nothing is stored when the file has no link, names
# an id that is not one of that round's critical findings, names one twice,
# lacks an entry's reference or reason, would excuse every finding whole (that
# needs a decision), or the task has no fix check required. It is stored as
# data/<id>/fix-ruling (round=, base=, ruling=, then one tab-separated entry=
# line each) and holds only for the round and base of the record it was given
# for, so a later round's check ignores it; the review files are not changed.
# A new ruling, not the same one again, grants one more check: a stopped check
# becomes due again, so a run's next pass starts it and a pass lets the run
# finish, and a head the check failed at may be checked again; the fails count
# goes on, so one more failure stops it again. The ruling never passes the
# check: a fresh reviewer must still pass the rest at the head, and the merge
# gate lands only that head. Each check under a ruling writes
# data/<id>/fix-check/<n>.excused.md beside its answer, and its pass, failure
# note, and stop name what was excused and by which link, so no excused finding
# is reported as fixed. The version before ignores the ruling and checks
# everything.

# A hold (bin/fm-review-proof-lib.sh "HOLDS") sets required=1 and state=error
# in state/<id>.fix-check for the version before and keeps the record's own
# required, state and reason as held_*; while hold= stands, those three keys
# are read and written through held_*, so the check itself is unchanged.
_fm_fc_held() {  # <file>: the record carries a hold
  [ -n "$(sed -n 's/^hold=//p' "$1" 2>/dev/null | head -n 1)" ]
}

_fm_fc_rec() {
  local key=required
  _fm_fc_held "$1/$2.fix-check" && key=held_required
  if [ -f "$1/$2.fix-check-one" ] && ! grep -qx "$key=1" "$1/$2.fix-check" 2>/dev/null; then
    printf '%s/%s.fix-check-one' "$1" "$2"
  else
    printf '%s/%s.fix-check' "$1" "$2"
  fi
}

fm_fix_check_get() {  # <state> <id> <key>
  local file key=$3
  file=$(_fm_fc_rec "$1" "$2")
  case "$key" in required | state | reason) ! _fm_fc_held "$file" || key=held_$key ;; esac
  sed -n "s/^$key=//p" "$file" 2>/dev/null | head -n 1
}

fm_fix_check_set() {  # <state> <id> <key=value>...
  local file kv lock="$1/.$2.fix-check.lock" rc
  local -a kvs=()
  file=$(_fm_fc_rec "$1" "$2")
  shift 2
  fm_lock_acquire_wait_bounded "$lock" 60 2>/dev/null || return 1
  for kv in "$@"; do
    case "$kv" in
      required=* | state=* | reason=*) if _fm_fc_held "$file"; then kv=held_$kv; fi ;;
    esac
    kvs+=("$kv")
  done
  _fm_sr_kv_write "$file" "${kvs[@]}" && rc=0 || rc=$?
  fm_lock_release "$lock" >/dev/null 2>&1 || true
  return "$rc"
}

# fm_fix_check_due <state> <id>: succeed when a fix check is required and has
# not passed.
fm_fix_check_due() {
  [ "$(fm_fix_check_get "$1" "$2" required)" = 1 ] && [ "$(fm_fix_check_get "$1" "$2" state)" != pass ]
}

# fm_fix_check_round <state> <id>: the review round the check is for, and
# fm_fix_check_round_word: the same as a word.
fm_fix_check_round() {
  local round
  round=$(fm_fix_check_get "$1" "$2" round)
  printf '%s\n' "${round:-2}"
}
fm_fix_check_round_word() {
  if [ "$(fm_fix_check_round "$1" "$2")" = 1 ]; then printf 'one\n'; else printf 'two\n'; fi
}

# fm_fix_check_auto <state> <id>: a pass may start the check that is due.
fm_fix_check_auto() {
  [ "$(fm_fix_check_get "$1" "$2" by_hand)" != 1 ] || [ "$(fm_fix_check_get "$1" "$2" state)" != due ]
}

# fm_fix_check_drop_one <state> <id>: round two is handed over, so round one's
# check is no longer asked for; one still running finds its record gone.
fm_fix_check_drop_one() { rm -f "$1/$2.fix-check-one"; }

# fm_fix_check_reviewer <config> <meta>: this home can run the check on this
# build; prints why not when it cannot. A program that is installed but fails
# when run is still a reviewer. Needs fm-quota-axi-lib.sh sourced.
fm_fix_check_reviewer() {
  local profile ph pm pe program wt
  profile=$(_fm_sr_review_profile "$1" "$(fm_meta_get "$2" harness)" "$(fm_meta_get "$2" model)") \
    || { printf '%s\n' "$profile"; return 1; }
  IFS=$'\t' read -r ph pm pe <<< "$profile"
  _fm_sr_check_command "$1" "$ph" "$pm" "$pe" /dev/null || { printf '%s\n' "$FM_SR_CHECK_WHY"; return 1; }
  # The check runs the program named as the harness, found on PATH by env from
  # the build's copy, so a relative PATH entry is looked up from there too. A
  # copy that cannot be entered is no missing program: the check stays asked for.
  wt=$(fm_meta_get "$2" worktree)
  ( cd "$wt" >/dev/null 2>&1 || exit 0; program=$(type -P "$ph") && [ -x "$program" ] ) || { printf 'its program %s is not installed, or not on PATH\n' "$ph"; return 1; }
}

# fm_fix_check_require <state> <id> <base> <round> [by-hand]: that round has
# critical findings.
fm_fix_check_require() {
  [ "$4" != 1 ] || : > "$1/$2.fix-check-one"
  fm_fix_check_set "$1" "$2" required=1 "round=$4" "by_hand=${5:-}" "base=$3" state=due fails=0 fail_head= started= pid= attempt= head= pass_head= reason=
}

# fm_fix_check_findings <data> <id> <round>: that round's critical findings, one
# "R<round>.<k>\t<text>" line each.
# A widening's findings follow the checklist's (bin/fm-session-runner-lib.sh
# "WIDENING").
fm_fix_check_findings() { fm_review_round_critical "$1" "$2" "$3"; }

# _fm_fc_ruling_parse <ruling-file> <findings-tsv>: print the ruling as
# `ruling=<link>` and sorted `entry=<id>\t<deferred|settled>\t<ref>\t<part>\t<reason>`
# lines; on a refusal print why and fail.
_fm_fc_ruling_parse() {
  local out
  out=$(tr '\t\r' '  ' < "$1" | FM_FC_FINDINGS=$2 awk '
    function trim(x) { sub(/^[[:space:]]+/, "", x); sub(/[[:space:]]+$/, "", x); return x }
    function refuse(m) { if (!bad) why = m; bad = 1 }
    BEGIN {
      n = split(ENVIRON["FM_FC_FINDINGS"], f, "\n")
      for (i = 1; i <= n; i++) { k = f[i]; sub(/\t.*/, "", k); if (k != "") { known[k] = 1; total++ } }
    }
    bad { next }
    /^[[:space:]]*(#|$)/ { next }
    tolower($0) ~ /^[[:space:]]*ruling:/ {
      if (link != "") { refuse("it has more than one Ruling: line"); next }
      l = $0; sub(/^[^:]*:/, "", l); l = trim(l)
      if (l !~ /^https:\/\/[^[:space:]]+$/) { refuse("its Ruling: line is not one https:// link to where the architect wrote it"); next }
      link = l; next
    }
    {
      rest = $0
      for (i = 1; i <= 3; i++) {
        p = index(rest, "|")
        if (!p) { refuse("line " NR " is not `<id> | deferred <issue link> or settled <reference> | whole or part: <what> | <reason>`"); next }
        fld[i] = trim(substr(rest, 1, p - 1)); rest = substr(rest, p + 1)
      }
      reason = trim(rest)
      id = fld[1]
      if (id ~ /^F[0-9]+\.[0-9]+$/) id = "R" substr(id, 2)
      if (!(id in known)) { refuse(fld[1] " is not one of this round'"'"'s critical findings"); next }
      if (id in seen) { refuse(fld[1] " is named twice"); next }
      seen[id] = 1
      d = fld[2]; kind = d; sub(/[[:space:]].*/, "", kind); kind = tolower(kind)
      ref = (index(d, " ") ? trim(substr(d, index(d, " ") + 1)) : "")
      if (kind == "deferred") {
        if (ref !~ /^https:\/\/[^[:space:]]+$/) { refuse(fld[1] " is deferred without one https:// link to the issue it moved to"); next }
      } else if (kind == "settled") {
        if (ref == "") { refuse(fld[1] " is settled without a reference"); next }
      } else { refuse(fld[1] " is neither deferred nor settled"); next }
      s = fld[3]
      if (tolower(s) == "whole") part = ""
      else if (tolower(s) ~ /^part:/) {
        part = trim(substr(s, 6))
        if (part == "") { refuse(fld[1] " is excused in part without naming the part"); next }
      } else { refuse(fld[1] " says neither whole nor part: <what>"); next }
      if (reason == "") { refuse(fld[1] " has no reason"); next }
      entry[++m] = id "\t" kind "\t" ref "\t" part "\t" reason
      if (part == "") whole++
    }
    END {
      if (!bad && link == "") refuse("it has no Ruling: line with the link to where the architect wrote it")
      if (!bad && !m) refuse("it names no finding")
      if (!bad && whole == total) refuse("it would excuse every finding whole, so no check would remain; that needs a decision, not a ruling")
      if (bad) { print why; exit 1 }
      print "ruling=" link
      for (i = 1; i <= m; i++) print "entry=" entry[i]
    }') || { printf '%s\n' "$out"; return 1; }
  printf '%s\n' "$out" | sed -n '1p'
  printf '%s\n' "$out" | sed '1d' | LC_ALL=C sort
}

# fm_fix_check_rule <state> <data> <id> <ruling-file>: record a ruling for the
# current check ("A RULING" above). Run it under the session-runner lock.
fm_fix_check_rule() {
  local state=$1 data=$2 id=$3 input=$4 round base findings parsed
  if [ "$(fm_fix_check_get "$state" "$id" required)" != 1 ]; then
    echo "error: $id has no fix check required, so it takes no ruling; nothing was stored" >&2
    return 1
  fi
  [ -f "$input" ] || { echo "error: no ruling file at $input; nothing was stored" >&2; return 1; }
  round=$(fm_fix_check_round "$state" "$id")
  base=$(fm_fix_check_get "$state" "$id" base)
  findings=$(fm_fix_check_findings "$data" "$id" "$round")
  [ -n "$findings" ] || { echo "error: data/$id/review-$round.md lists no critical finding; nothing was stored" >&2; return 1; }
  parsed=$(_fm_fc_ruling_parse "$input" "$findings") \
    || { echo "error: the ruling was refused and nothing was stored: $parsed" >&2; return 1; }
  _fm_fc_rule_store "$state" "$data" "$id" "$round" "$base" "$parsed"
}

# fm_fix_check_rule_bridge <config> <state> <data> <id>: `fix-ruling <task-id>`
# with no file. Records the spec's architect's answer to the build's latest
# delivered escalation, read from the Bridge (bin/fm-review-proof-lib.sh "A
# RULING FROM THE BRIDGE": data/<id>/answer-<n> and ruling-<n>), then stores
# the findings it accepts for the check as data/<id>/fix-ruling in the version
# before's format (one `entry=<id>\tdeferred\t<follow-up>\t<part>\t<reason>`
# line each, the terms as the answer states them; this version never reads
# the terms back from it) and grants one more check as any new ruling does.
# Run it under the session-runner lock.
fm_fix_check_rule_bridge() {
  local config=$1 state=$2 data=$3 id=$4 round base out q acc link url parsed
  if [ "$(fm_fix_check_get "$state" "$id" required)" != 1 ]; then
    echo "error: $id has no fix check required, so it takes no ruling; nothing was stored" >&2
    return 1
  fi
  round=$(fm_fix_check_round "$state" "$id")
  base=$(fm_fix_check_get "$state" "$id" base)
  out=$(fm_review_ruling_save "$state" "$data" "$id") || { echo "error: no ruling was recorded: $out" >&2; return 1; }
  q=${out%%$'\n'*}
  acc=${out#*$'\n'}
  url=$(sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*//p' "$config/bridge-chat" 2>/dev/null | head -n 1 | sed 's#[[:space:]]*$##; s#/*$##')
  link="bridge question $q"
  case "$url" in https://*) link="$url/api/mail/questions/$q" ;; esac
  parsed=$(printf 'ruling=%s\n' "$link"
    jq -r '.[] | "entry=\(.id)\tdeferred\t\(.terms.follow_up)\t\(.part // "")\t\(.terms.reason)"' <<< "$acc" | LC_ALL=C sort)
  _fm_fc_rule_store "$state" "$data" "$id" "$round" "$base" "$parsed" || return 1
  printf '%s: the architect'"'"'s answer to question #%s is saved as data/%s/answer-%s and its ruling as data/%s/ruling-%s; the merge check shows %s Accepted while that ruling verifies\n' \
    "$id" "$q" "$id" "$q" "$id" "$q" "$(jq -r '[.[] | .id + (if .part == null then "" else " (in part)" end)] | join(", ")' <<< "$acc")"
}

# _fm_fc_rule_store <state> <data> <id> <round> <base> <parsed>: store a
# ruling (`ruling=<link>` and `entry=` lines) as data/<id>/fix-ruling, in the
# version before's format, and grant one more check when it is new.
_fm_fc_rule_store() {
  local state=$1 data=$2 id=$3 round=$4 base=$5 parsed=$6 new file tmp grant=''
  new=$(printf 'round=%s\nbase=%s\n%s' "$round" "$base" "$parsed")
  file=$data/$id/fix-ruling
  if [ -f "$file" ] && [ "$(cat "$file")" = "$new" ]; then
    printf '%s already has this ruling for review round %s'"'"'s fix check; nothing changed, and no further check is granted\n' "$id" "$round"
    return 0
  fi
  tmp=$(mktemp "$file.tmp.XXXXXX") || { echo "error: could not store the ruling" >&2; return 1; }
  if ! { printf '%s\n' "$new" > "$tmp" && mv -f "$tmp" "$file"; }; then
    rm -f "$tmp"
    echo "error: could not store the ruling" >&2
    return 1
  fi
  # Checks answered before this grant are never taken up after it.
  local asked
  asked=$(find "$data/$id/fix-check" -name '*.prompt.md' 2>/dev/null | wc -l | tr -d ' ')
  if [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
    fm_fix_check_set "$state" "$id" state=due fail_head= started= pid= attempt= reason= "ruled_after=$asked"
    grant="; the stopped check may run once more at the pull request's head"
    if [ -f "$(_fm_sr_rec "$state" "$id")" ] && fm_fix_check_auto "$state" "$id"; then
      grant="$grant, and the run's next pass starts it"
    else
      grant="$grant: run bin/fm-session-runner.sh fix-check $id"
    fi
  elif [ -n "$(fm_fix_check_get "$state" "$id" fail_head)" ]; then
    fm_fix_check_set "$state" "$id" fail_head= "ruled_after=$asked"
    grant="; the head the check failed at may be checked once more"
  fi
  printf '%s: the ruling at %s is recorded for review round %s'"'"'s fix check (%s)%s\n' \
    "$id" "$(printf '%s\n' "$parsed" | sed -n 's/^ruling=//p')" "$round" \
    "$(_fm_fc_excused "$(printf '%s\n' "$parsed" | sed -n 's/^entry=//p')")" "$grant"
}

# _fm_fc_ruling <state> <data> <id>: the stored ruling for the current check,
# read once: the sha256 of the file's bytes on the first line, its link on the
# second and its entries after; nothing when none is stored or it was given for
# another round or base. The check records that sum with its verdict, so the
# merge check can tell a pass judged under other rulings
# (bin/fm-review-proof-lib.sh "THE FINDINGS VERDICT").
_fm_fc_ruling() {
  local file=$2/$3/fix-ruling raw
  [ -f "$file" ] || return 0
  raw=$(cat "$file" 2>/dev/null && printf x) || return 0
  raw=${raw%x}
  [ "$(printf '%s' "$raw" | sed -n 's/^round=//p' | head -n 1)" = "$(fm_fix_check_round "$1" "$3")" ] || return 0
  [ "$(printf '%s' "$raw" | sed -n 's/^base=//p' | head -n 1)" = "$(fm_fix_check_get "$1" "$3" base)" ] || return 0
  printf '%s' "$raw" | _fm_rp_sha256
  printf '%s' "$raw" | sed -n 's/^ruling=//p' | head -n 1
  printf '%s' "$raw" | sed -n 's/^entry=//p'
}

# _fm_fc_excused <entries>: one line naming what a ruling excuses.
_fm_fc_excused() {
  printf '%s\n' "$1" | awk -F '\t' 'NF >= 5 {
      what = ($4 == "" ? "whole" : "in part: " $4)
      how = ($2 == "deferred" ? "deferred to " $3 : "settled (" $3 ")")
      printf "%s%s %s, %s", (n++ ? "; " : ""), $1, what, how
    }'
}

# _fm_fc_architect <meta> <data> <id>: the repository whose architect hears of
# a stop: the spec's, from the task record or the brief's Spec line, else the
# project's own directory name.
_fm_fc_architect() {
  local spec brief
  spec=$(fm_meta_get "$1" spec | sed -n 's|^[^/#]*/\([^/#]*\)#[0-9][0-9]*$|\1|p')
  if [ -z "$spec" ]; then
    brief=$(fm_session_runner_brief "$2" "$3") || brief=
    [ -z "$brief" ] || spec=$(_fm_sr_plain < "$brief" | grep -i -m 1 '^spec:' | sed -n 's|.*https://github\.com/[^/ ]*/\([^/ ]*\)/issues/[0-9].*|\1|p')
  fi
  [ -n "$spec" ] || spec=$(basename "$(fm_meta_get "$1" project)")
  printf '%s\n' "$spec"
}

# _fm_fc_error <state> <id> <reason>: a check that could not run.
_fm_fc_error() {
  fm_fix_check_set "$1" "$2" state=error "reason=$3" started= pid= attempt=
  fm_wake_append check "session-runner:$2:fix-check-error:$(fm_fix_check_get "$1" "$2" fails)" \
    "check: session-runner $2: the fix check of review round $(fm_fix_check_round_word "$1" "$2")'s critical fixes could not run ($3); it counts as no failed fix, and the pull request cannot merge until it passes: run bin/fm-session-runner.sh fix-check $2" \
    2>/dev/null || true
  printf 'error: the fix check could not run: %s\n' "$3" >&2
  return 1
}

# _fm_fc_locked <state> <command...>: run it under the home's session-runner
# lock, so a pass never reads a half-made decision.
_fm_fc_locked() {
  local lock=$1/.session-runner.lock rc
  shift
  fm_lock_acquire_wait_bounded "$lock" 120 || { echo "error: a session-runner pass held its lock for two minutes" >&2; return 1; }
  "$@" && rc=0 || rc=$?
  fm_lock_release "$lock" >/dev/null 2>&1 || true
  return "$rc"
}

# _fm_fc_live <state> <id>: a running claim still has its owner.
_fm_fc_live() {
  local pid
  pid=$(fm_fix_check_get "$1" "$2" pid)
  case "$pid" in '' | 0 | *[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

# Claim and finish both use the same lock as the runner pass. A result from a
# superseded review cannot write anything, including its retry note or wake.
_fm_fc_claim() {  # <state> <id> <attempt> <now>
  local current
  current=$(fm_fix_check_get "$1" "$2" state)
  if [ "$(fm_fix_check_get "$1" "$2" required)" != 1 ]; then
    echo "error: $2 has no fix check due: its last review round had no critical finding" >&2
    return 1
  fi
  if [ "$current" = stopped ]; then
    echo "error: $2 stopped after its second failed fix check; it needs a decision, not another check" >&2
    return 1
  fi
  if [ "$current" = running ] && _fm_fc_live "$1" "$2"; then
    echo "error: $2 already has a running fix check" >&2
    return 1
  fi
  fm_fix_check_set "$1" "$2" state=running "pid=$$" "attempt=$3" "started=$4" reason=
}

# The most the reviewer is shown of the build's own diff, in bytes.
FM_FC_DIFF_MAX=400000

# _fm_fc_main_tips <wt> <branch>: the commits that may be <branch>'s tip, one
# per line: the forge's, fetched when absent, then the local copy's
# remote-tracking and local branch. A stale one only leaves more in the diff.
_fm_fc_main_tips() {
  local wt=$1 branch=$2 sha ref
  if git -C "$wt" remote get-url origin >/dev/null 2>&1; then
    sha=$(fm_run_timed 60 git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR == 1 { print $1 }') || sha=
    if [ -n "$sha" ] && { git -C "$wt" cat-file -e "$sha^{commit}" 2>/dev/null \
      || fm_run_timed 60 git -C "$wt" fetch -q origin "$sha" >/dev/null 2>&1; }; then
      printf '%s\n' "$sha"
    fi
  fi
  for ref in "refs/remotes/origin/$branch" "refs/heads/$branch"; do
    git -C "$wt" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true
  done
}

# _fm_fc_own_diff <wt> <base> <head> <base-branch> <out>: write to <out> the
# build's own diff from <base> to <head> ("THE CHECK" above) and set
# FM_FC_DIFF_FROM to what it runs from: empty when nothing was merged in from
# the branch and it is plain `git diff <base> <head>`, else "<branch> <sha>",
# the branch's newest commit merged in. Returns 1 with FM_FC_DIFF_WHY when the
# build's own changes cannot be told apart.
_fm_fc_own_diff() {
  local wt=$1 base=$2 head=$3 branch=$4 out=$5
  local rest cands='' tips t main='' c objects q tree rc own
  FM_FC_DIFF_FROM='' FM_FC_DIFF_WHY=''
  # The commits brought in by the merges on the build's own line (the first
  # parents from head back to base), other than those base already holds.
  while read -r _ _ rest; do
    for c in $rest; do
      git -C "$wt" merge-base --is-ancestor "$c" "$base" 2>/dev/null || cands="$cands$c"$'\n'
    done
  done < <(git -C "$wt" rev-list --first-parent --merges --parents "$head" "^$base" 2>/dev/null)
  if [ -z "$cands" ]; then
    git -C "$wt" diff "$base" "$head" > "$out" 2>/dev/null \
      || { FM_FC_DIFF_WHY="git diff $base $head failed"; return 1; }
    return 0
  fi
  if [ -z "$branch" ]; then
    branch=$(git -C "$wt" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || branch=
    branch=${branch#origin/}
    for c in main master; do
      [ -z "$branch" ] || break
      if git -C "$wt" rev-parse --verify --quiet "refs/remotes/origin/$c" >/dev/null 2>&1 \
        || git -C "$wt" rev-parse --verify --quiet "refs/heads/$c" >/dev/null 2>&1; then
        branch=$c
      fi
    done
    [ -n "$branch" ] || { FM_FC_DIFF_WHY="the build merged commits in since review's base, and the task's local copy names no default branch to tell them apart by"; return 1; }
  fi
  tips=$(_fm_fc_main_tips "$wt" "$branch")
  [ -n "$tips" ] || { FM_FC_DIFF_WHY="the build merged commits in since review's base, and $branch could not be read to tell them apart"; return 1; }
  # Of those, the ones that came from the branch, and the newest of them.
  local -a from=()
  while read -r c; do
    [ -n "$c" ] || continue
    for t in $tips; do
      if git -C "$wt" merge-base --is-ancestor "$c" "$t" 2>/dev/null; then from+=("$c"); break; fi
    done
  done <<< "$cands"
  if [ "${#from[@]}" = 0 ]; then
    git -C "$wt" diff "$base" "$head" > "$out" 2>/dev/null \
      || { FM_FC_DIFF_WHY="git diff $base $head failed"; return 1; }
    return 0
  fi
  for t in "${from[@]}"; do
    for c in "${from[@]}"; do
      git -C "$wt" merge-base --is-ancestor "$c" "$t" 2>/dev/null || continue 2
    done
    main=$t
    break
  done
  [ -n "$main" ] || { FM_FC_DIFF_WHY="the build merged $branch in more than once and no one merge holds the others"; return 1; }
  # Main must hold none of the build's own commits, or taking it out would
  # take them out too.
  own=$(git -C "$wt" rev-list --first-parent "$head" "^$base" 2>/dev/null) \
    || { FM_FC_DIFF_WHY="the build's own commits could not be listed"; return 1; }
  for c in $own; do
    if git -C "$wt" merge-base --is-ancestor "$c" "$main" 2>/dev/null; then
      FM_FC_DIFF_WHY="$branch at $main already holds the build's own commit $c"
      return 1
    fi
  done
  # Base with the branch merged in, as git would merge it, conflicts left as
  # markers; the diff from there to head is what the build itself did. Its
  # objects go to a private store, so the task's copy is left as it was.
  objects=$(git -C "$wt" rev-parse --path-format=absolute --git-path objects 2>/dev/null) \
    || { FM_FC_DIFF_WHY="the task's object store could not be found"; return 1; }
  q=$(mktemp -d "${TMPDIR:-/tmp}/fm-fix-check.XXXXXX") || { FM_FC_DIFF_WHY='no temporary directory'; return 1; }
  tree=$(GIT_OBJECT_DIRECTORY=$q GIT_ALTERNATE_OBJECT_DIRECTORIES=$objects \
    git -C "$wt" merge-tree --write-tree "$base" "$main" 2>/dev/null) && rc=0 || rc=$?
  tree=${tree%%$'\n'*}
  if { [ "$rc" = 0 ] || [ "$rc" = 1 ]; } && printf '%s' "$tree" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' \
    && GIT_OBJECT_DIRECTORY=$q GIT_ALTERNATE_OBJECT_DIRECTORIES=$objects git -C "$wt" diff "$tree" "$head" > "$out" 2>/dev/null; then
    rm -rf "$q"
    FM_FC_DIFF_FROM="$branch $main"
    return 0
  fi
  rm -rf "$q"
  FM_FC_DIFF_WHY="git could not merge $branch at $main into $base (exit $rc)"
  return 1
}

_fm_fc_finish() {  # <state> <id> <attempt> <command> [args...]
  if [ "$(fm_fix_check_get "$1" "$2" state)" != running ] || [ "$(fm_fix_check_get "$1" "$2" attempt)" != "$3" ]; then
    echo "error: $2 fix check was superseded; its result was ignored" >&2
    return 1
  fi
  shift 3
  "$@"
}

# fm_fix_check_run <config> <state> <data> <meta> <id> <now>: run one fix
# check and act on it. Prints what it decided; returns 1 when the check could
# not run or the build is already stopped.
fm_fix_check_run() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6
  local url head base findings wt profile ph pm pe dir n prompt answer rc verdict parsed open path ruling link entries excused notes diff size
  local scope='' changed f named='' adopt='' unhanded
  path=$(fm_session_runner_notes_path "$data" "$id") || {
    echo "error: $id has an invalid progress notes binding in its original brief" >&2
    return 1
  }
  # A stopped build takes no check, but an escalation not yet proven
  # delivered is sent again, with the same id, first ("TWO FAILURES").
  if [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
    fm_fix_check_deliver "$config" "$state" "$data" "$id" >/dev/null
    echo "error: $id stopped after its second failed fix check; it needs a decision, not another check; $FM_FC_ESCALATION" >&2
    return 1
  fi
  local attempt=$$.$now.$RANDOM round
  local -a finish=(_fm_fc_locked "$state" _fm_fc_finish "$state" "$id" "$attempt")
  _fm_fc_locked "$state" _fm_fc_claim "$state" "$id" "$attempt" "$now" || return 1
  round=$(fm_fix_check_round "$state" "$id")
  url=$(fm_meta_get "$meta" pr)
  [ -n "$url" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" 'the task records no pull request'; return 1; }
  head=$(fm_run_timed 60 gh pr view "$url" --json headRefOid --jq .headRefOid 2>/dev/null) || head=
  printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' && [[ "$head" != *$'\n'* ]] \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" "the head of $url could not be read from the forge"; return 1; }
  if [ "$(fm_fix_check_get "$state" "$id" pass_head)" = "$head" ]; then
    "${finish[@]}" _fm_fc_pass "$state" "$data" "$id" "$head" || return 1
    printf 'fix check: already passed at %s\n' "$head"
    return 0
  fi
  if [ "$(fm_fix_check_get "$state" "$id" fail_head)" = "$head" ]; then
    "${finish[@]}" fm_fix_check_set "$state" "$id" state=fail started= pid= attempt= || return 1
    printf 'error: the fix check already failed at %s; push the next fixes before checking again\n' "$head" >&2
    return 1
  fi
  # Widening for a required review: a review of this pull request that ran
  # and is not handed over yet is part of what the corrections answer, so the
  # check waits for its handover.
  unhanded=$(fm_review_links_unhanded "$data" "$id" "$url" | paste -sd ' ' -)
  if [ -n "$unhanded" ]; then
    "${finish[@]}" _fm_fc_error "$state" "$id" "review $unhanded of this pull request ran and is not handed over; hand it over (bin/fm-session-runner.sh review $id <findings-file> --review <attempt>) so the check covers its findings"
    return 1
  fi
  findings=$(fm_fix_check_findings "$data" "$id" "$round")
  [ -n "$findings" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" "data/$id/review-$round.md lists no critical finding"; return 1; }
  local findings_all=$findings ruling_sum=''
  # A ruling ("A RULING" above) takes out what it excuses whole, and notes the
  # part it excuses of the rest.
  ruling=$(_fm_fc_ruling "$state" "$data" "$id")
  link='' entries='' excused='' notes=''
  if [ -n "$ruling" ]; then
    ruling_sum=${ruling%%$'\n'*}
    ruling=${ruling#*$'\n'}
    link=${ruling%%$'\n'*}
    entries=${ruling#*$'\n'}
    excused=$(_fm_fc_excused "$entries")
    findings=$(awk -F '\t' 'NR == FNR { if ($4 == "") skip[$1] = 1; next } !($1 in skip)' <(printf '%s\n' "$entries") <(printf '%s\n' "$findings"))
    notes=$(printf '%s\n' "$entries" | awk -F '\t' '$4 != "" { printf "%s\t%s, which is %s\n", $1, $4, ($2 == "deferred" ? "deferred to " $3 : "settled (" $3 ")") }')
    [ -n "$findings" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" "the ruling at $link leaves no finding to check; that needs a decision"; return 1; }
  fi
  base=$(fm_fix_check_get "$state" "$id" base)
  wt=$(fm_meta_get "$meta" worktree)
  git -C "$wt" cat-file -e "$head^{commit}" 2>/dev/null \
    || fm_run_timed 60 git -C "$wt" fetch -q origin "$head" >/dev/null 2>&1 \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" "the pull request's head $head is not in the task's local copy and could not be fetched"; return 1; }
  git -C "$wt" cat-file -e "$base^{commit}" 2>/dev/null \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" "review round $round's base commit ${base:-(none)} is not in the task's local copy"; return 1; }
  diff=$(mktemp "${TMPDIR:-/tmp}/fm-fix-check-diff.XXXXXX") \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" 'no temporary file for the diff'; return 1; }
  if ! _fm_fc_own_diff "$wt" "$base" "$head" "$(fm_meta_get "$meta" base_branch)" "$diff"; then
    rm -f "$diff"
    "${finish[@]}" _fm_fc_error "$state" "$id" "the build's own changes since review round $round's base could not be told apart from what it merged in: $FM_FC_DIFF_WHY"
    return 1
  fi
  size=$(wc -c < "$diff" | tr -d ' ')
  if [ "$size" -gt "$FM_FC_DIFF_MAX" ]; then
    rm -f "$diff"
    "${finish[@]}" _fm_fc_error "$state" "$id" "the diff of the build's own changes since review round $round's base is too large to judge whole ($size bytes, more than $FM_FC_DIFF_MAX)"
    return 1
  fi
  # The affected paths ("NEW SCOPE" above): the files the corrections change
  # that the findings name; when the findings name any, the files changed
  # beyond them are new scope, judged in the same check.
  changed=$(sed -n 's#^diff --git a/\(.*\) b/.*$#\1#p' "$diff" | LC_ALL=C sort -u)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if printf '%s\n' "$findings" | grep -qF -- "$f"; then named="$named$f"$'\n'; else scope="$scope$f"$'\n'; fi
  done <<< "$changed"
  [ -n "$named" ] || scope=''
  profile=$(_fm_sr_review_profile "$config" "$(fm_meta_get "$meta" harness)" "$(fm_meta_get "$meta" model)") \
    || { rm -f "$diff"; "${finish[@]}" _fm_fc_error "$state" "$id" "$profile"; return 1; }
  IFS=$'\t' read -r ph pm pe <<< "$profile"
  dir=$data/$id/fix-check
  mkdir -p "$dir"
  # A check of this round already answered at this head, on this reviewer,
  # whose outcome a cut kept from being acted on is taken up, never asked
  # again ("ONE CHECK PER HEAD" above); any other linked check a cut left
  # without findings ended without a verdict and is recorded as an error, once.
  adopt=$(_fm_fc_adoptable "$state" "$data" "$id" "$round" "$head" "$ph" "$pm" "$findings" "$scope")
  local fc_old
  for fc_old in "$data/$id/link-$id-fc"*; do
    [ -f "$fc_old" ] && [ ! -e "$data/$id/findings-${fc_old##*/link-}" ] || continue
    [ "${fc_old##*-fc}" != "$adopt" ] || continue
    _fm_fc_proof_findings "$config" "$state" "$data" "$id" "${fc_old##*/link-}" error "$(fm_fix_check_findings "$data" "$id" "$round" | grep -c .)"
  done
  if [ -n "$adopt" ]; then
    rm -f "$diff"
    n=$adopt
    rc=0
  else
  n=$(( $(find "$dir" -name '*.prompt.md' 2>/dev/null | wc -l | tr -d ' ') + 1 ))
  prompt=$dir/$n.prompt.md
  {
    printf 'You are checking, once, whether the fixes for some review findings really fix them.\n'
    printf 'A review of a pull request found the critical problems below, and the builder then pushed fixes.\n'
    printf 'Judge each finding only by the change below. Review nothing else, run nothing, and change no files.\n\n'
    printf 'The findings:\n\n'
    printf '%s\n' "$findings" | awk -F '\t' 'NR == FNR { if (NF > 1) part[$1] = $2; next }
      { print "- " $1 ": " $2
        if ($1 in part) print "  Out of scope here: " part[$1] ", by the architect. Judge only the rest of this finding." }' <(printf '%s\n' "$notes") -
    if [ -z "$FM_FC_DIFF_FROM" ]; then
      printf '\nThe fixes (git diff %s..%s):\n\n```diff\n' "${base:0:12}" "${head:0:12}"
    else
      printf '\nThe fixes: the changes the build itself made from %s to %s, without what merging %s (up to %s) brought in. This is the diff to %s from %s with %s merged in; where the two conflicted, the diff shows the conflict markers going and how the build resolved them:\n\n```diff\n' \
        "${base:0:12}" "${head:0:12}" "${FM_FC_DIFF_FROM%% *}" "$(printf '%.12s' "${FM_FC_DIFF_FROM#* }")" "${head:0:12}" "${base:0:12}" "${FM_FC_DIFF_FROM%% *}"
    fi
    cat "$diff"
    printf '\n```\n\n'
    if [ -n "$scope" ]; then
      printf 'The findings name %s. These files changed beyond them, so they are new scope, and you judge them in this same check: %s.\n' \
        "$(printf '%s' "$named" | paste -sd ',' - | sed 's/,/, /g')" "$(printf '%s' "$scope" | paste -sd ',' - | sed 's/,/, /g')"
      printf 'Say whether those changes are safe and belong to these fixes.\n\n'
    fi
    printf 'You may read files under this directory to see code in full; it may not be at that head, so the diff above is what you judge.\n\n'
    printf 'Answer with one line per finding, in this exact shape, and then a last line, with nothing after it:\n\n'
    printf '%s\n' "$findings" | awk -F '\t' '{ ids = ids (NR > 1 ? ", " : "") $1 }
      END { print "Answer exactly these ids, each once: " ids "."
            print "Give no line for any other id, even one the diff or a notes file in it names.\n" }'
    printf '%s\n' "$findings" | awk -F '\t' '{ print $1 ": FIXED" }' | head -n 1
    printf '%s\n' "$findings" | awk -F '\t' '{ print $1 ": NOT FIXED - <why, in one line>" }' | head -n 1
    [ -z "$scope" ] || printf 'SCOPE: clear (the new scope is safe and belongs to the fixes) or SCOPE: problem - <why, in one line>, once, before the last line\n'
    printf 'VERDICT: pass (every finding FIXED%s) or VERDICT: fail (any NOT FIXED%s)\n' \
      "$([ -z "$scope" ] || printf ' and SCOPE: clear')" "$([ -z "$scope" ] || printf ' or a SCOPE problem')"
  } > "$prompt"
  rm -f "$diff"
  fi
  # The check is linked to this build, pull request, head, round and
  # reviewer before the reviewer runs (bin/fm-review-proof-lib.sh), and every
  # outcome from here on is its findings record.
  local fc_attempt="$id-fc$n" fc_link fc_why
  local -a fc_done=(_fm_fc_proof_findings "$config" "$state" "$data" "$id" "$fc_attempt" --findings "$findings_all" --entries "$entries" --ruling-sum "$ruling_sum")
  if [ -z "$adopt" ]; then
  if ! fc_why=$(_fm_rp_independent "$data" "$state" "$id" "$id-fix-check" "$ph" "$pm"); then
    "${finish[@]}" _fm_fc_error "$state" "$id" "its reviewer is not independent of the builder: $fc_why"
    return 1
  fi
  if ! fc_link=$(jq -cn --arg b "$id" --arg spec "$(fm_meta_get "$meta" spec)" --arg pr "$url" --arg branch "$(fm_meta_get "$meta" branch)" \
    --arg head "$head" --arg round "$round" --arg rt "$id-fix-check" --arg rh "$ph" --arg rm "$pm" '
    def n: if . == "" then null else . end;
    {type: "fix-check", of: $b, builder: $b, spec: ($spec | n), pr: $pr, branch: ($branch | n), head: $head,
     round: ($round | tonumber), reviewer: {task: $rt, harness: $rh, model: ($rm | n)}, status: "proven", why: null, candidates: []}') \
    || ! fm_review_link_publish "$data" "$fc_attempt" "$fc_link" >/dev/null; then
    "${finish[@]}" _fm_fc_error "$state" "$id" "the fix check could not be linked to its build: ${FM_PROOF_WHY:-jq failed}"
    return 1
  fi
  fm_review_started_once "$config" "$state" "$data" "$fc_attempt" "$fc_link" >/dev/null 2>&1 || true
  _fm_sr_check_command "$config" "$ph" "$pm" "$pe" "$prompt" \
    || { "${fc_done[@]}" error "$(printf '%s\n' "$findings" | grep -c .)"; "${finish[@]}" _fm_fc_error "$state" "$id" "$FM_SR_CHECK_WHY"; return 1; }
  answer=$( cd "$wt" && fm_run_timed "$FM_SR_CHECK_SECS" "${FM_SR_CHECK_ARGV[@]}" < "$FM_SR_CHECK_STDIN" 2>/dev/null ) && rc=0 || rc=$?
  printf '%s\n' "$answer" > "$dir/$n.answer.md"
  # Its exit, written after the answer, is what lets a restart take the
  # answer up: an answer with no exit beside it is never adopted.
  printf '%s\n' "$rc" > "$dir/$n.rc"
  fi
  # Test seams: with FM_TEST_SEAM=1, a cut right after the answer and right
  # after its findings record.
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_FC_SEAM_AFTER_ANSWER:-}" ] || eval "$FM_FC_SEAM_AFTER_ANSWER"
  if [ -n "$link" ]; then
    {
      printf 'Excused by the architect'"'"'s ruling at %s, so not checked as fixed:\n\n' "$link"
      printf '%s\n' "$entries" | awk -F '\t' '{ printf "- %s %s, %s: %s\n", $1, ($4 == "" ? "whole" : "in part (" $4 "; the rest was checked)"), ($2 == "deferred" ? "deferred to " $3 : "settled (" $3 ")"), $5 }'
    } > "$dir/$n.excused.md"
    excused=" Excused, not fixed, by the ruling at $link: $excused."
  fi
  if [ "$rc" != 0 ] || ! parsed=$(_fm_fc_answer "$findings" "$dir/$n.answer.md" "$scope"); then
    "${fc_done[@]}" error "$(printf '%s\n' "$findings" | grep -c .)"
    "${finish[@]}" _fm_fc_error "$state" "$id" "the reviewer's answer was not one line per finding and a VERDICT line (exit $rc; see data/$id/fix-check/$n.answer.md)"
    return 1
  fi
  verdict=${parsed%%$'\n'*}
  [ -e "$data/$id/findings-$fc_attempt" ] \
    || "${fc_done[@]}" --open "${parsed#"$verdict"}" "$verdict" "$(printf '%s' "${parsed#"$verdict"}" | grep -c '^- \[ \]')"
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ -z "${FM_FC_SEAM_AFTER_FINDINGS:-}" ] || eval "$FM_FC_SEAM_AFTER_FINDINGS"
  [ -z "$adopt" ] || printf 'fix check: took up check %s, already answered at %s; no reviewer was asked again\n' "$n" "$head"
  if [ "$verdict" = pass ]; then
    "${finish[@]}" _fm_fc_pass "$state" "$data" "$id" "$head" || return 1
    printf 'fix check: passed at %s; it holds only for that head.%s\n' "$head" "$excused"
    return 0
  fi
  open=${parsed#*$'\n'}$'\n'
  "${finish[@]}" _fm_fc_fail "$config" "$state" "$data" "$meta" "$id" "$head" "$open" "$url" "$path" "$excused"
}

# _fm_fc_adoptable <state> <data> <id> <round> <head> <harness> <model>
# <findings-tsv> <scope>: the number of this round's check already answered at
# <head> by that reviewer, with exit 0 recorded and an answer that still reads
# as one line per finding, whose outcome was not acted on (no findings record,
# or one a cut left before the record's state moved), and that is newer than
# the last ruling's grant. Prints nothing when there is none.
_fm_fc_adoptable() {
  local state=$1 data=$2 id=$3 round=$4 head=$5 ph=$6 pm=$7 findings=$8 scope=$9 f n after best='' v
  after=$(fm_fix_check_get "$state" "$id" ruled_after)
  case "$after" in '' | *[!0-9]*) after=0 ;; esac
  for f in "$data/$id/link-$id-fc"*; do
    [ -f "$f" ] || continue
    n=${f##*-fc}
    case "$n" in '' | *[!0-9]*) continue ;; esac
    [ "$n" -gt "$after" ] || continue
    [ "$(cat "$data/$id/fix-check/$n.rc" 2>/dev/null)" = 0 ] || continue
    fm_proof_read "$f" || continue
    jq -e --arg h "$head" --arg r "$round" --arg rh "$ph" --arg rm "$pm" \
      '.head == $h and (.round | tostring) == $r and .reviewer.harness == $rh and (.reviewer.model // "") == $rm' \
      <<< "$FM_PROOF_BODY" >/dev/null 2>&1 || continue
    if [ -e "$data/$id/findings-$id-fc$n" ]; then
      fm_proof_read "$data/$id/findings-$id-fc$n" || continue
      v=$(_fm_rp_get "$FM_PROOF_BODY" .verdict)
      [ "$v" = pass ] || [ "$v" = fail ] || continue
    fi
    _fm_fc_answer "$findings" "$data/$id/fix-check/$n.answer.md" "$scope" >/dev/null 2>&1 || continue
    [ -n "$best" ] && [ "$best" -gt "$n" ] || best=$n
  done
  printf '%s' "$best"
}

# _fm_fc_proof_findings <config> <state> <data> <id> <attempt> [--findings
# <tsv>] [--entries <ruling entries>] [--ruling-sum <sha>] [--open <lines>]
# <pass|fail|error> <count>: the check's findings record
# (bin/fm-review-proof-lib.sh), its head from its own link, and its ledger
# record once. A pass or fail also records what it judged: `results`, one
# {id, sha256 of the finding's text, result FIXED | not fixed | excused, part
# (the part a ruling took out, or null)} per critical finding of the round,
# and `ruling_sha256`, the sum of the ruling it ran under (null for none). A
# record that cannot be written leaves the attempt Blocked at the merge, and
# says so.
_fm_fc_proof_findings() {
  local config=$1 state=$2 data=$3 id=$4 attempt=$5 out head round all='' ents='' rsum='' open_lines='' verdict count results=null
  shift 5
  while [ "$#" -gt 2 ]; do
    case "$1" in
      --findings) all=$2 ;;
      --entries) ents=$2 ;;
      --ruling-sum) rsum=$2 ;;
      --open) open_lines=$2 ;;
      *) break ;;
    esac
    shift 2
  done
  verdict=$1 count=$2
  if [ "$verdict" != error ] && [ -n "$all" ]; then
    results=$(printf '%s\n' "$all" | while IFS=$'\t' read -r fid ftext; do
        [ -n "$fid" ] || continue
        jq -cn --arg id "$fid" --arg t "$ftext" --arg sum "$(printf '%s' "$ftext" | _fm_rp_sha256)" \
          --arg ents "$ents" --arg open "$open_lines" '
          ($ents | split("\n") | map(split("\t")) | map(select(.[0] == $id)) | first) as $e
          | ("F" + ($id | ltrimstr("R"))) as $f
          | {id: $id, sha256: $sum,
             result: (if $e != null and ($e[3] // "") == "" then "excused"
                      elif ($open | split("\n") | any(startswith("- [ ] " + $f + ". "))) then "not fixed"
                      else "FIXED" end),
             part: (if $e != null and ($e[3] // "") != "" then $e[3] else null end)}'
      done | jq -sc .) || results=null
  fi
  out=$(fm_review_findings_publish "$data" "$data/$id/link-$attempt" \
    "$(jq -cn --arg v "$verdict" --arg o "$count" --argjson r "$results" --arg rs "$rsum" \
      '{verdict: $v, to_fix: ($o | tonumber), filed: 0, partial: 0} + (if $r == null then {} else {results: $r, ruling_sha256: (if $rs == "" then null else $rs end)} end)')") \
    || { echo "warning: the fix check's findings record could not be written ($FM_PROOF_WHY); its merge stays Blocked" >&2; return 0; }
  head=${out#*$'\t'}
  round=$(fm_fix_check_round "$state" "$id")
  FM_SR_CONFIG=$config _fm_sr_ledger "$state" review_findings "$id" "$round" "$count" 0 0 \
    --attempt "$attempt" --kind fix-check --head "$head" --link proven
  return 0
}

# _fm_fc_answer <findings-tsv> <answer-file> [scope]: accept exactly one
# complete line per known finding, with new scope (files, one per line) one
# `SCOPE: clear` or `SCOPE: problem - <why>` line and without it none, and a
# final verdict consistent with all answers. A scope problem is an open line
# `F<round>.0`.
_fm_fc_answer() {
  awk -v scope="$(printf '%s' "${3:-}" | paste -sd ',' - | sed 's/,/, /g')" '
    NR == FNR {
      key = $0; sub(/\t.*/, "", key)
      if (key in findings) bad = 1
      order[++count] = key
      findings[key] = substr($0, length(key) + 2)
      next
    }
    verdict != "" { bad = 1; next }
    /^VERDICT: (pass|fail)$/ { verdict = substr($0, 10); next }
    /^SCOPE:/ {
      if (scope == "" || scoped++) { bad = 1; next }
      if ($0 == "SCOPE: clear") next
      if ($0 ~ /^SCOPE: problem - [[:space:]]*[^[:space:]]/) {
        why = $0; sub(/^SCOPE: problem - [[:space:]]*/, "", why)
        failed = 1
      } else bad = 1
      next
    }
    {
      key = $0; sub(/:.*/, "", key)
      answer = substr($0, length(key) + 1)
      if (!(key in findings) || seen[key]++) { bad = 1; next }
      if (answer == ": FIXED") next
      if (answer ~ /^: NOT FIXED - [[:space:]]*[^[:space:]]/) {
        sub(/^: NOT FIXED - [[:space:]]*/, "", answer)
        open[key] = answer
        failed = 1
      } else bad = 1
    }
    END {
      if (bad || !count || verdict != (failed ? "fail" : "pass") || (scope != "" && !scoped)) exit 1
      for (i = 1; i <= count; i++) if (!seen[order[i]]) exit 1
      print verdict
      for (i = 1; i <= count; i++) {
        key = order[i]
        if (key in open) printf "- [ ] F%s. %s (not fixed: %s)\n", substr(key, 2), findings[key], open[key]
      }
      if (why != "") { r = order[1]; sub(/^R/, "", r); sub(/\..*/, "", r); printf "- [ ] F%s.0. new scope beyond the findings: %s (problem: %s)\n", r, scope, why }
    }' <(printf '%s\n' "$1") "$2"
}

_fm_fc_pass() {  # <state> <data> <id> <head>
  fm_fix_check_set "$1" "$3" state=pass "head=$4" "pass_head=$4" started= pid= attempt= reason=
}

_fm_fc_fail() {  # <config> <state> <data> <meta> <id> <head> <open-lines> <pr-url> <notes-path> [excused]
  local config=$1 state=$2 data=$3 meta=$4 id=$5 head=$6 open=$7 url=$8 excused=${10:-} fails run=0 mark note repo round word
  round=$(fm_fix_check_round "$state" "$id")
  word=$(fm_fix_check_round_word "$state" "$id")
  fails=$(( $(fm_fix_check_get "$state" "$id" fails) + 1 ))
  [ ! -f "$(_fm_sr_rec "$state" "$id")" ] || run=1
  if [ "$fails" -lt 2 ]; then
    {
      printf '# Review round %s fix check of %s\n\n' "$round" "$id"
      printf 'The fix check found these critical findings of review round %s not fixed at %s.\n' "$round" "${head:0:12}"
      # shellcheck disable=SC2016 # the backticks are literal Markdown
      printf 'Fix them as %s lines under `## Review round %s fix check`, ticking and committing each, then push the fixes to the pull request and append a fresh done status line.\n\n' "$9" "$round"
      printf '%s' "$open"
      [ -z "$excused" ] || printf '\n%s\n' "${excused# }"
    } > "$data/$id/fix-check-$fails.md"
    # For the version before ("RECORD" above).
    [ "$round" != 1 ] || _fm_sr_kv_write "$state/$id.fix-check" "fails=$fails"
    if [ "$run" = 1 ]; then
      mark=$(wc -l < "$state/$id.status" 2>/dev/null | tr -d ' ')
      fm_session_runner_set "$state" "$id" phase=review review_pending=1 "round_mark=${mark:-0}" fix_check=1 outcome=running reason=
    fi
    # The state is written last, so whoever reads it finds the rest done.
    fm_fix_check_set "$state" "$id" state=fail "fails=$fails" "head=$head" "fail_head=$head" started= pid= attempt=
    if [ "$run" = 1 ]; then
      printf 'fix check: failed at %s; one more fix session starts on %s.%s\n' "$head" "$data/$id/fix-check-$fails.md" "$excused"
    else
      printf 'fix check: failed at %s; %s is not run session by session, so send %s to its worker (bin/fm-send.sh), and run this check again once it reports done.%s\n' \
        "$head" "$id" "$data/$id/fix-check-$fails.md" "$excused"
    fi
    return 0
  fi
  note="The build $id stopped: the fixes for review round $word's critical findings failed their fix check twice, the second time at $head, so its pull request ($url) cannot merge. Still not fixed: $(printf '%s' "$open" | sed 's/^- \[ \] //' | paste -sd ';' - | sed 's/;/; /g').$excused"
  repo=$(_fm_fc_architect "$meta" "$data" "$id")
  # The escalation is published before the stop, so a cut anywhere after it
  # leaves a stopped build whose escalation the next fix-check sends.
  _fm_fc_escalation "$data" "$id" "$round" "$fails" "$head" "$url" "$open" "architect-$repo" "$note" || {
    echo "error: the escalation of $id's second failed fix check could not be recorded ($FM_PROOF_WHY); nothing was stopped, run the fix check again" >&2
    return 1
  }
  if [ "$run" = 1 ]; then
    _fm_sr_stop "$state" "$data" "$id" "review round $word's critical fixes failed their fix check twice; its architect is asked"
  else
    fm_wake_append check "session-runner:$id:fix-check-stopped" "check: session-runner $id: $note" 2>/dev/null || true
  fi
  # The escalation is sent before the state is written, so whoever reads the
  # stop finds its delivery, or the wake saying it is not delivered, done.
  fm_fix_check_deliver "$config" "$state" "$data" "$id" >/dev/null
  fm_fix_check_set "$state" "$id" state=stopped "fails=$fails" "head=$head" "fail_head=$head" started= pid= attempt=
  printf 'fix check: failed a second time at %s; the build is stopped and no further check runs; %s.%s\n' "$head" "$FM_FC_ESCALATION" "$excused"
  return 0
}

# TWO FAILURES. The second failed check publishes, before the stop,
# data/<id>/escalation-<round>-<fails> (bin/fm-review-proof-lib.sh "ONE RULE
# FOR EVERY PROOF"): {kind: "escalation", builder, pr, head (full), round,
# fails, qid (fixcheck-<id>-r<round>-<fails>), to (architect-<repo>), findings:
# [{id, text, sha256 of the text}] (every one still open), text}. It is sent as
# `<board command> ask --from <roster id> --to <to> --id <qid> <text>` (the
# roster id is config/session-runner's climb-board-as=), and only a send the
# Bridge took publishes data/<id>/asked-<round>-<fails> {kind: "asked",
# escalation, escalation_sha256, qid, to, from, question (the first number in
# the Bridge's reply, else null), output}: the proof it was delivered. A send
# that fails, or a home with no board command or roster id, wakes firstmate
# with the whole text; every later fix-check of the stopped build sends it
# again with the same id, which the Bridge takes once, until asked-* exists,
# and then sends nothing more.

# _fm_fc_escalation <data> <id> <round> <fails> <head> <url> <open-lines> <to>
# <note>: publish the escalation (above); one already published is kept.
_fm_fc_escalation() {
  local data=$1 id=$2 round=$3 fails=$4 head=$5 url=$6 open=$7 to=$8 note=$9 qid crit body
  qid="fixcheck-$id-r$round-$fails"
  [ ! -e "$data/$id/escalation-$round-$fails" ] || { fm_proof_read "$data/$id/escalation-$round-$fails"; return; }
  crit=$(fm_fix_check_findings "$data" "$id" "$round")
  body=$(printf '%s' "$open" | sed -n 's/^- \[ \] F\([0-9][0-9]*\.[0-9][0-9]*\)\. .*$/\1/p' | while IFS= read -r k; do
      t=$(printf '%s\n' "$crit" | awk -F '\t' -v id="R$k" '$1 == id { print substr($0, length($1) + 2); exit }')
      jq -cn --arg id "R$k" --arg t "$t" --arg sum "$(printf '%s' "$t" | _fm_rp_sha256)" \
        '{id: $id, text: (if $id | endswith(".0") then null else $t end), sha256: (if $id | endswith(".0") then null else $sum end)}'
    done | jq -sc --arg b "$id" --arg pr "$url" --arg h "$head" --arg r "$round" --arg f "$fails" --arg q "$qid" --arg to "$to" \
      --arg open "$open" --arg note "$note" \
      '{v: 1, kind: "escalation", builder: $b, pr: $pr, head: $h, round: ($r | tonumber), fails: ($f | tonumber), qid: $q, to: $to,
        findings: ., open: $open, text: ($note + " Escalation " + $q + " at head " + $h + ".")}') \
    || { FM_PROOF_WHY='jq failed'; return 1; }
  fm_proof_publish "$data/$id" "escalation-$round-$fails" "$body"
}

# fm_fix_check_deliver <config> <state> <data> <id>: send each escalation of
# the build not yet proven delivered (TWO FAILURES) and set FM_FC_ESCALATION
# to one clause naming the latest and whether it was delivered.
fm_fix_check_deliver() {
  local config=$1 data=$3 id=$4 f name esc qid to text cmd as out rc q why
  FM_FC_ESCALATION='no escalation of it is recorded'
  for f in "$data/$id"/escalation-*; do
    [ -f "$f" ] || continue
    name=${f##*/escalation-}
    if [ -e "$data/$id/asked-$name" ]; then
      if fm_proof_read "$data/$id/asked-$name"; then
        FM_FC_ESCALATION="its escalation escalation-$name was delivered to $(_fm_rp_get "$FM_PROOF_BODY" .to) (question $(_fm_rp_get "$FM_PROOF_BODY" .question | grep . || printf 'not numbered'), id $(_fm_rp_get "$FM_PROOF_BODY" .qid))"
      else
        FM_FC_ESCALATION="its escalation escalation-$name has a delivery record that cannot be trusted ($FM_PROOF_WHY)"
      fi
      continue
    fi
    if ! fm_proof_read "$f"; then
      FM_FC_ESCALATION="its escalation escalation-$name cannot be trusted ($FM_PROOF_WHY), so it was not sent"
      fm_wake_append check "fix-check-escalation:$id:$name" "check: fix-check $id: $FM_FC_ESCALATION; tell the spec's architect that the build stopped after two failed fix checks" 2>/dev/null || true
      continue
    fi
    esc=$FM_PROOF_BODY
    qid=$(_fm_rp_get "$esc" .qid)
    to=$(_fm_rp_get "$esc" .to)
    text=$(_fm_rp_get "$esc" .text)
    cmd=$(fm_board_command "$config" 2>/dev/null) || cmd=
    as=$(_fm_sr_board_as "$config" 2>/dev/null) || as=
    why=
    if [ -z "$cmd" ]; then
      why='this home names no board command'
    elif [ -z "$as" ]; then
      why='this home names no roster id (climb-board-as)'
    else
      out=$(fm_run_timed 60 "$cmd" ask --from "$as" --to "$to" --id "$qid" "$text" 2>/dev/null) && rc=0 || rc=$?
      if [ "$rc" = 0 ]; then
        q=$(printf '%s' "$out" | grep -oE '[0-9]+' | head -n 1)
        if fm_proof_publish "$data/$id" "asked-$name" "$(jq -cn --arg e "escalation-$name" --arg es "$(printf '%s\n' "$esc" | _fm_rp_sha256)" \
          --arg q "$qid" --arg to "$to" --arg from "$as" --arg n "$q" --arg out "$out" \
          '{v: 1, kind: "asked", escalation: $e, escalation_sha256: $es, qid: $q, to: $to, from: $from,
            question: (if $n == "" then null else ($n | tonumber) end), output: $out}')"; then
          FM_FC_ESCALATION="its escalation escalation-$name was delivered to $to (question ${q:-not numbered}, id $qid)"
          continue
        fi
        why="the Bridge took it, but its delivery record could not be written ($FM_PROOF_WHY)"
      else
        why="the Bridge did not take it ($cmd ask exited $rc)"
      fi
    fi
    FM_FC_ESCALATION="its escalation escalation-$name is not proven delivered ($why); run bin/fm-session-runner.sh fix-check $id to send it again"
    fm_wake_append check "fix-check-escalation:$id:$name" \
      "check: fix-check $id: the escalation to $to (id $qid) is not proven delivered ($why); send it with board ask --to $to --id $qid, or run bin/fm-session-runner.sh fix-check $id to try again: $text" \
      2>/dev/null || true
  done
  return 0
}

if ! declare -F fm_board_command >/dev/null; then
  # shellcheck source=bin/fm-board-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-board-lib.sh"
fi
