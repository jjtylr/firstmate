# shellcheck shell=bash
# fm-fix-check-lib.sh - the fix check of a review's critical findings.
# Sourced by bin/fm-session-runner-lib.sh, never executed;
# `bin/fm-session-runner.sh fix-check <task-id>` is the command, and the
# merge gate in bin/fm-pr-merge.sh reads the record.
#
# WHY. A pull request gets one review (ripplez's docs/merging.md). When it
# changes something a revert cannot undo, a fresh reviewer reads its critical
# findings once more, with the diff of their fixes at the pull request's head.
#
# WHEN. fm_session_runner_review writes the record when a review handed over
# with --cannot-undo has at least one `critical:` finding, for a
# session-by-session run and for a spec build run as one conversation alike.
# For a run, the pass that sees the review's fresh `done` line starts the check
# detached instead of finishing the run, and the first pass after the check
# passes finishes it. A climb finishes by rescoring its fixes, and firstmate
# runs its check once the rescored version is delivered. For a one-conversation
# build firstmate runs the command once the worker has pushed its fixes and
# reported done; the merge gate refuses until it passes.
#
# RECORD. One file per review, key=value: state/<id>.fix-check-one for a task's
# first review and state/<id>.fix-check-<round> for a later one, which is of
# another of its pull requests. Every command here reads the one that names the
# task's current pull request, and the merge gate the one that names the pull
# request it lands. One written before pr= was kept (state/<id>.fix-check among
# them) is read only when none does.
#   pr=<url>       the pull request the review was of
#   critical=<n>   how many critical findings the review had
#   required=1     a fix check must pass before the pull request merges; empty when
#                  the review asked for none
#   round=<n>      the review round it checks; 2 in a record without it
#   by_hand=1      no pass starts the first check, so firstmate runs it; only in
#                  records from when a round two could follow
#   base=<sha>     the branch tip when that round was handed over; the diff
#                  the reviewer reads runs from here to the checked head
#                  (THE CHECK)
#   state=due | queued | running | pass | error | stopped
#                  (fail in records from when a failed check went back once)
#   fails=<n>      checks that found a fix not done; each stops the build
#   fail_head=<sha> latest head found not fixed
#   started=<epoch> when the check was queued or claimed
#   pid, attempt   live owner and unique claim of a running check
#   head=<sha>     the head the latest check read
#   pass_head=<sha> the head a pass holds for, and only that head
#   reason=<text>  why the latest check could not run (state=error)
#
# THE CHECK (fm_fix_check_run). It reads the pull request's head from the
# forge, gives a fresh headless, read-only reviewer (the review profile of
# the builder's family, as a quick check uses) only the review's critical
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
# THE ANSWER. One line per finding and a last line `VERDICT: pass` or
# `VERDICT: fail`. The prompt gives the reviewer the merge bar: a finding is
# NOT FIXED only when what is left of it would, in ordinary use:
#   1. lose or wrongly rewrite stored data
#   2. leak a secret
#   3. act or spend as the user without asking
#   4. do the wrong thing with admin rights on a Mac
#   5. take a live app down, or hang it
#   6. show a check as passed when it failed or never ran
#   7. not do its main job
# Each finding line is one of:
#   R<round>.<k>: FIXED
#   R<round>.<k>: FOLLOW-UP - <reason>
#   R<round>.<k>: NOT FIXED - case <1-7> - steps: <ordinary steps that reach it>
# A NOT FIXED fails when it names a case 1 to 7 and gives words after it, in any
# capitals and whatever stands between them (`Case 1: resume a run`). One that
# names no such case counts as a FOLLOW-UP, its words kept. The verdict comes
# from the finding lines: any NOT FIXED with a case fails, else the check
# passes; a last line of fail is no error when only such a demoted NOT FIXED
# made it disagree. A missing, repeated, unknown or empty finding line, a case
# with no words after it, a missing or misplaced verdict line,
# or one that disagrees otherwise is an error: it does not count as a failed
# fix, it tells firstmate once, and the check is run again by hand. Every
# FOLLOW-UP, with its finding id and reason, is listed in
# data/<id>/fix-check/<n>.follow-up.md beside the answer, and the check's
# output names that file on a pass and on a fail, for the follow-up issue.
#   pass   records pass_head; a run's next pass finishes it. A later head keeps
#          the pass when only the base branch came in or only tests changed
#          since (fm_fix_check_still_counts); bin/fm-pr-merge.sh asks.
#   fail   stops the build (state=stopped; a run stops as
#          bin/fm-session-runner-lib.sh _fm_sr_stop does), appends one wake,
#          and tells the architect of the spec's repository on the Bridge
#          (`<board command> tell --to architect-<repo> <note> --id
#          fixcheck-<id>[-<round>]`, the board command of bin/fm-board-lib.sh); a home
#          without one, or a send that fails, gets a wake carrying the note.
#          There is no second check unless a ruling, below, grants one.
# Each check writes its prompt and answer under data/<id>/fix-check/.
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
# finish; one more failure stops it again. The ruling never passes the
# check: a fresh reviewer must still pass the rest at the head, and the merge
# gate lands only that head. Each check under a ruling writes
# data/<id>/fix-check/<n>.excused.md beside its answer, and its pass, failure
# note, and stop name what was excused and by which link, so no excused finding
# is reported as fixed. The version before ignores the ruling and checks
# everything.

# fm_fix_check_record <state> <id> <pr>: the record for that pull request
# ("RECORD" above); a path with no file when there is none.
fm_fix_check_record() {
  local f
  if [ -n "$3" ]; then
    for f in "$1/$2.fix-check-"*; do
      if grep -qxF "pr=$3" "$f" 2>/dev/null; then printf '%s' "$f"; return 0; fi
    done
  fi
  for f in "$1/$2.fix-check" "$1/$2.fix-check-"*; do
    if grep -qx 'required=1' "$f" 2>/dev/null && ! grep -q '^pr=.' "$f"; then printf '%s' "$f"; return 0; fi
  done
  printf '%s/%s.fix-check' "$1" "$2"
}
_fm_fc_rec() { fm_fix_check_record "$1" "$2" "$(sed -n 's/^pr=//p' "$1/$2.meta" 2>/dev/null | tail -n 1)"; }

fm_fix_check_get() {  # <state> <id> <key>
  sed -n "s/^$3=//p" "$(_fm_fc_rec "$1" "$2")" 2>/dev/null | head -n 1
}

fm_fix_check_set() {  # <state> <id> <key=value>...
  local file
  file=$(_fm_fc_rec "$1" "$2")
  shift 2
  _fm_sr_kv_write "$file" "$@"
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
  case "$(fm_fix_check_round "$1" "$2")" in 1) printf 'one\n' ;; 2) printf 'two\n' ;; *) fm_fix_check_round "$1" "$2" ;; esac
}

# fm_fix_check_auto <state> <id>: a pass may start the check that is due.
fm_fix_check_auto() {
  [ "$(fm_fix_check_get "$1" "$2" by_hand)" != 1 ] || [ "$(fm_fix_check_get "$1" "$2" state)" != due ]
}

# fm_fix_check_require <state> <id> <base> <round> <pr> <1 when a check is
# asked for> <critical findings>: write that review's record.
fm_fix_check_require() {
  local rec=$1/$2.fix-check-$4
  [ "$4" != 1 ] || rec=$1/$2.fix-check-one
  _fm_sr_kv_write "$rec" "pr=$5" "critical=$7" "required=$6" "round=$4" by_hand= "base=$3" state=due fails=0 fail_head= started= pid= attempt= head= pass_head= reason=
}

# fm_fix_check_findings <data> <id> <round>: that round's critical findings, one
# "R<round>.<k>\t<text>" line each.
fm_fix_check_findings() {
  sed -n "s/^- \[ \] \(R$3\.[0-9][0-9]*\)\. critical: \(.*\)\$/\1\t\2/p" "$1/$2/review-$3.md" 2>/dev/null
}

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
  local state=$1 data=$2 id=$3 input=$4 round base findings parsed new file tmp grant=''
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
  if [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
    fm_fix_check_set "$state" "$id" state=due fail_head= started= pid= attempt= reason=
    grant="; the stopped check may run once more at the pull request's head"
    if [ -f "$(_fm_sr_rec "$state" "$id")" ] && fm_fix_check_auto "$state" "$id"; then
      grant="$grant, and the run's next pass starts it"
    else
      grant="$grant: run bin/fm-session-runner.sh fix-check $id"
    fi
  fi
  printf '%s: the ruling at %s is recorded for review round %s'"'"'s fix check (%s)%s\n' \
    "$id" "$(printf '%s\n' "$parsed" | sed -n 's/^ruling=//p')" "$round" \
    "$(_fm_fc_excused "$(printf '%s\n' "$parsed" | sed -n 's/^entry=//p')")" "$grant"
}

# _fm_fc_ruling <state> <data> <id>: the stored ruling for the current check,
# its link on the first line and its entries after; nothing when none is
# stored or it was given for another round or base.
_fm_fc_ruling() {
  local file=$2/$3/fix-ruling
  [ -f "$file" ] || return 0
  [ "$(sed -n 's/^round=//p' "$file" | head -n 1)" = "$(fm_fix_check_round "$1" "$3")" ] || return 0
  [ "$(sed -n 's/^base=//p' "$file" | head -n 1)" = "$(fm_fix_check_get "$1" "$3" base)" ] || return 0
  sed -n 's/^ruling=//p' "$file" | head -n 1
  sed -n 's/^entry=//p' "$file"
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
    echo "error: $2 stopped after a failed fix check; it needs a decision, not another check" >&2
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

# _fm_fc_test_path <path>: a file that only tests read. A name git had to quote
# is none.
_fm_fc_test_path() {
  case "$1" in
    \"*) return 1 ;;
    tests/* | test/* | */tests/* | */test/* | */__tests__/* | __tests__/*) return 0 ;;
  esac
  case "${1##*/}" in *.test.* | *.spec.* | *_test.* | test_*.py | conftest.py) return 0 ;; esac
  return 1
}

# fm_fix_check_still_counts <wt> <checked> <head> <base-branch>: the check that
# passed at <checked> still counts at <head>, because <head> is <checked> with
# the base branch merged in as git merges it by itself, but for test files. A
# rebase that comes to the same files counts too. FM_FC_COUNTS_WHY says what was
# found either way; a commit, branch or merge that cannot be read is a no.
# shellcheck disable=SC2034 # bin/fm-pr-merge.sh reads FM_FC_COUNTS_WHY
fm_fix_check_still_counts() {
  local wt=$1 checked=$2 head=$3 branch=$4 c t main objects q out tree rc files f tests=0
  FM_FC_COUNTS_WHY="what changed since $checked could not be read"
  for c in "$checked" "$head"; do
    git -C "$wt" cat-file -e "$c^{commit}" 2>/dev/null \
      || fm_run_timed 60 git -C "$wt" fetch -q origin "$c" >/dev/null 2>&1 || return 1
  done
  if [ -z "$branch" ]; then
    branch=$(git -C "$wt" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || branch=origin/main
    branch=${branch#origin/}
  fi
  # The newest commit of the base branch that <head> holds. The branch is the
  # forge's: the task's own copy of it can hold commits nobody reviewed.
  t=$(fm_run_timed 60 git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR == 1 { print $1 }')
  [ -n "$t" ] || return 1
  git -C "$wt" cat-file -e "$t^{commit}" 2>/dev/null \
    || fm_run_timed 60 git -C "$wt" fetch -q origin "$t" >/dev/null 2>&1 || return 1
  main=$(git -C "$wt" merge-base "$head" "$t" 2>/dev/null) || return 1
  objects=$(git -C "$wt" rev-parse --path-format=absolute --git-path objects 2>/dev/null) || return 1
  q=$(mktemp -d "${TMPDIR:-/tmp}/fm-fix-check.XXXXXX") || return 1
  # The merge goes to a private store, as in _fm_fc_own_diff. After its tree come
  # the names of the files it could not merge, then what <head> has otherwise.
  out=$(
    export GIT_OBJECT_DIRECTORY=$q GIT_ALTERNATE_OBJECT_DIRECTORIES=$objects
    rc=0
    tree=$(git -C "$wt" merge-tree --write-tree --name-only --no-messages "$checked" "$main" 2>/dev/null) || rc=$?
    [ "$rc" -le 1 ] || exit 1
    printf '%s\n' "$tree" | sed 1d
    git -C "$wt" -c core.quotePath=true diff-tree -r --no-renames --ignore-submodules=none --name-only "${tree%%$'\n'*}" "$head" 2>/dev/null
  ) && rc=0 || rc=$?
  rm -rf "$q"
  [ "$rc" = 0 ] || return 1
  files=$(printf '%s\n' "$out" | sed '/^$/d' | sort -u)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    _fm_fc_test_path "$f" || { FM_FC_COUNTS_WHY="more than $branch and tests changed since then: $f"; return 1; }
    tests=$((tests + 1))
  done <<< "$files"
  FM_FC_COUNTS_WHY="only $branch came in"
  if git -C "$wt" merge-base --is-ancestor "$main" "$checked" 2>/dev/null; then FM_FC_COUNTS_WHY="only $tests test file(s) changed"
  elif [ "$tests" -gt 0 ]; then FM_FC_COUNTS_WHY="only $branch came in and $tests test file(s) changed"; fi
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
  local url head base findings wt profile ph pm pe dir n prompt answer rc verdict parsed open follow ruling link entries excused notes diff size
  fm_session_runner_notes_path "$data" "$id" >/dev/null || {
    echo "error: $id has an invalid progress notes binding in its original brief" >&2
    return 1
  }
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
  # A record from when a failed check went back once, with nothing pushed since.
  if [ "$(fm_fix_check_get "$state" "$id" fail_head)" = "$head" ]; then
    open=$(sed -n 's/^- \[ \] F/F/p' "$data/$id/fix-check-$(fm_fix_check_get "$state" "$id" fails).md" 2>/dev/null)
    "${finish[@]}" _fm_fc_fail "$config" "$state" "$data" "$meta" "$id" "$head" "$open" "$url"
    return
  fi
  findings=$(fm_fix_check_findings "$data" "$id" "$round")
  [ -n "$findings" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" "data/$id/review-$round.md lists no critical finding"; return 1; }
  # A ruling ("A RULING" above) takes out what it excuses whole, and notes the
  # part it excuses of the rest.
  ruling=$(_fm_fc_ruling "$state" "$data" "$id")
  link='' entries='' excused='' notes=''
  if [ -n "$ruling" ]; then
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
  profile=$(_fm_sr_review_profile "$config" "$(fm_meta_get "$meta" harness)" "$(fm_meta_get "$meta" model)") \
    || { rm -f "$diff"; "${finish[@]}" _fm_fc_error "$state" "$id" "$profile"; return 1; }
  IFS=$'\t' read -r ph pm pe <<< "$profile"
  dir=$data/$id/fix-check
  mkdir -p "$dir"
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
    printf 'You may read files under this directory to see code in full; it may not be at that head, so the diff above is what you judge.\n\n'
    printf 'Answer with one line per finding, in this exact shape, and then a last line, with nothing after it:\n\n'
    printf '%s\n' "$findings" | awk -F '\t' '{ ids = ids (NR > 1 ? ", " : "") $1 }
      END { print "Answer exactly these ids, each once: " ids "."
            print "Give no line for any other id, even one the diff or a notes file in it names.\n" }'
    printf '%s\n' "$findings" | awk -F '\t' 'NR == 1 {
        print $1 ": FIXED"
        print $1 ": FOLLOW-UP - <what is left and why it is small, in one line>"
        print $1 ": NOT FIXED - case <1-7> - steps: <the ordinary steps that reach it and what then goes wrong, in one line>" }'
    printf 'VERDICT: pass (no finding NOT FIXED) or VERDICT: fail (any NOT FIXED)\n\n'
    printf 'FIXED: the change fixes the finding.\n'
    printf 'NOT FIXED: what is left of the finding would, in ordinary use, do one of these seven:\n'
    printf '1. lose or wrongly rewrite stored data\n'
    printf '2. leak a secret\n'
    printf '3. act or spend as the user without asking\n'
    printf '4. do the wrong thing with admin rights on a Mac\n'
    printf '5. take a live app down, or hang it\n'
    printf '6. show a check as passed when it failed or never ran\n'
    printf '7. not do its main job\n'
    printf 'Name the case by its number and the ordinary steps that reach it. A rare case, an unusual setup, or steps no ordinary use takes is not NOT FIXED.\n'
    printf 'FOLLOW-UP: anything left that is none of the seven, however real; it goes into a follow-up issue and does not fail the check.\n'
  } > "$prompt"
  rm -f "$diff"
  _fm_sr_check_command "$config" "$ph" "$pm" "$pe" "$prompt" \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" "$FM_SR_CHECK_WHY"; return 1; }
  answer=$( cd "$wt" && fm_run_timed "$FM_SR_CHECK_SECS" "${FM_SR_CHECK_ARGV[@]}" < "$FM_SR_CHECK_STDIN" 2>/dev/null ) && rc=0 || rc=$?
  printf '%s\n' "$answer" > "$dir/$n.answer.md"
  if [ -n "$link" ]; then
    {
      printf 'Excused by the architect'"'"'s ruling at %s, so not checked as fixed:\n\n' "$link"
      printf '%s\n' "$entries" | awk -F '\t' '{ printf "- %s %s, %s: %s\n", $1, ($4 == "" ? "whole" : "in part (" $4 "; the rest was checked)"), ($2 == "deferred" ? "deferred to " $3 : "settled (" $3 ")"), $5 }'
    } > "$dir/$n.excused.md"
    excused=" Excused, not fixed, by the ruling at $link: $excused."
  fi
  if [ "$rc" != 0 ] || ! parsed=$(_fm_fc_answer "$findings" "$dir/$n.answer.md"); then
    "${finish[@]}" _fm_fc_error "$state" "$id" "the reviewer's answer was not one line per finding and a VERDICT line (exit $rc; see data/$id/fix-check/$n.answer.md)"
    return 1
  fi
  verdict=${parsed%%$'\n'*}
  follow=$(printf '%s\n' "$parsed" | awk 'sub(/^follow\t/, "")')
  if [ -n "$follow" ]; then
    {
      printf 'Follow-ups the fix check found at %s: none fails the check, and each belongs in the follow-up issue.\n\n' "${head:0:12}"
      printf '%s\n' "$follow"
    } > "$dir/$n.follow-up.md"
    follow="fix check: $(printf '%s\n' "$follow" | grep -c .) follow-up(s) for the follow-up issue are listed in $dir/$n.follow-up.md"
  fi
  if [ "$verdict" = pass ]; then
    "${finish[@]}" _fm_fc_pass "$state" "$data" "$id" "$head" || return 1
    printf 'fix check: passed at %s; it holds only for that head.%s\n' "$head" "$excused"
    [ -z "$follow" ] || printf '%s\n' "$follow"
    return 0
  fi
  open=$(printf '%s\n' "$parsed" | awk 'sub(/^open\t/, "")')$'\n'
  "${finish[@]}" _fm_fc_fail "$config" "$state" "$data" "$meta" "$id" "$head" "$open" "$url" "$excused" || return 1
  [ -z "$follow" ] || printf '%s\n' "$follow"
}

# _fm_fc_answer <findings-tsv> <answer-file>: accept exactly one complete
# line per known finding and a final verdict line ("THE ANSWER" above). Prints
# the verdict the finding lines give, then one `open<TAB><id, finding and why>` per
# NOT FIXED with a case and one `follow<TAB><list line>` per FOLLOW-UP.
_fm_fc_answer() {
  awk '
    NR == FNR {
      key = $0; sub(/\t.*/, "", key)
      if (key in findings) bad = 1
      order[++count] = key
      findings[key] = substr($0, length(key) + 2)
      next
    }
    verdict != "" { bad = 1; next }
    /^VERDICT: (pass|fail)$/ { verdict = substr($0, 10); next }
    {
      key = $0; sub(/:.*/, "", key)
      answer = substr($0, length(key) + 1)
      if (!(key in findings) || seen[key]++) { bad = 1; next }
      if (answer == ": FIXED") next
      if (answer ~ /^: FOLLOW-UP - [[:space:]]*[^[:space:]]/) {
        sub(/^: FOLLOW-UP - [[:space:]]*/, "", answer)
        follow[key] = answer
      } else if (answer ~ /^: NOT FIXED - [[:space:]]*[^[:space:]]/) {
        sub(/^: NOT FIXED - [[:space:]]*/, "", answer)
        words = tolower(answer)
        if (match(words, /(^|[^a-z])cases?[^a-z0-9]*[1-7]([^0-9]|$)/)) {
          words = substr(words, RSTART + RLENGTH - 1)
          sub(/^[1-7]/, "", words)
          sub(/^[^a-z0-9]*steps?[^a-z0-9]*/, "", words)
          if (words !~ /[a-z0-9]/) bad = 1
          open[key] = answer
          failed = 1
        } else {
          follow[key] = "given as NOT FIXED without one of the seven cases: " answer
          demoted = 1
        }
      } else bad = 1
    }
    END {
      if (bad || !count || verdict == "") exit 1
      for (i = 1; i <= count; i++) if (!seen[order[i]]) exit 1
      want = (failed ? "fail" : "pass")
      if (verdict != want && !(verdict == "fail" && demoted)) exit 1
      print want
      for (i = 1; i <= count; i++) {
        key = order[i]
        if (key in open) printf "open\tF%s. %s (not fixed: %s)\n", substr(key, 2), findings[key], open[key]
        if (key in follow) printf "follow\t- %s: %s (follow-up: %s)\n", key, findings[key], follow[key]
      }
    }' <(printf '%s\n' "$1") "$2"
}

_fm_fc_pass() {  # <state> <data> <id> <head>
  fm_fix_check_set "$1" "$3" state=pass "head=$4" "pass_head=$4" started= pid= attempt= reason=
}

_fm_fc_fail() {  # <config> <state> <data> <meta> <id> <head> <open-lines> <pr-url> [excused]
  local config=$1 state=$2 data=$3 meta=$4 id=$5 head=$6 open=$7 url=$8 excused=${9:-} fails run=0 note cmd repo word key
  word=$(fm_fix_check_round_word "$state" "$id")
  fails=$(( $(fm_fix_check_get "$state" "$id" fails) + 1 ))
  [ ! -f "$(_fm_sr_rec "$state" "$id")" ] || run=1
  note="The build $id stopped: the fixes for review round $word's critical findings failed their fix check at ${head:0:12}, so its pull request ($url) cannot merge. Still not fixed: $(printf '%s' "$open" | awk '{ printf "%s%s", (NR > 1 ? "; " : ""), $0 }').$excused"
  if [ "$run" = 1 ]; then
    _fm_sr_stop "$state" "$data" "$id" "review round $word's critical fixes failed their fix check; its architect is told"
  else
    fm_wake_append check "session-runner:$id:fix-check-stopped" "check: session-runner $id: $note" 2>/dev/null || true
  fi
  repo=$(_fm_fc_architect "$meta" "$data" "$id")
  # One note per review: a repeated id is the same note to the Bridge.
  key=fixcheck-$id
  [ "$word" = one ] || key=$key-$word
  cmd=$(fm_board_command "$config")
  if [ -z "$cmd" ] || ! "$cmd" tell --to "architect-$repo" "$note" --id "$key" >/dev/null 2>&1; then
    fm_wake_append check "board-tell:$key" \
      "check: board-tell $key: the note to architect-$repo could not be sent${cmd:+ with $cmd}; send it: $note" 2>/dev/null || true
  fi
  fm_fix_check_set "$state" "$id" state=stopped "fails=$fails" "head=$head" "fail_head=$head" started= pid= attempt=
  printf 'fix check: failed at %s; the build is stopped and architect-%s is told.%s\n' "$head" "$repo" "$excused"
  return 0
}

if ! declare -F fm_board_command >/dev/null; then
  # shellcheck source=bin/fm-board-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-board-lib.sh"
fi
