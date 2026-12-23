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
#   escalation=<question id>, escalation_to=, escalation_sent=<epoch>,
#   escalation_failed=<why>, escalation_tries=<n>, escalation_retry_at=<epoch>
#                  the latest stop's escalation (ESCALATION)
#   asked=<question id>@<to>[#<n>],...  every escalation of this check
#                  delivered, with the Bridge's number for it when it went as a
#                  question
#   ruling_sum=<sha256>  the ruling fix-ruling recorded with its authority
#   demoted=<why>  a pass the merge check found no proof for (state=error)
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
#          worker. The second stops the build (state=stopped; a run stops as
#          bin/fm-session-runner-lib.sh _fm_sr_stop does), appends one wake,
#          and escalates once (ESCALATION below).
# Each check writes its prompt and answer under data/<id>/fix-check/.
#
# ONE CHECK PER HEAD. A head is judged once: a pass holds for its head, and a
# head the check failed at needs new fixes first. A check a restart cut short
# (its attempt linked at this head, with no verdict recorded) is taken up as
# the same attempt. Its answer is used without asking again only when the
# attempt's "answered" line, written before the answer was saved, holds the
# answer's sha256 and the sha256 of the prompt it answers, and both still
# match; any other answer file, however well formed, is ignored and the
# reviewer is asked once more. A check whose verdict was recorded but whose
# outcome a restart cut off is finished from that verdict, its answer and
# prompt matching the sums its findings line holds, without judging the head
# again. The attempt's review.started record is written once, also when a
# restart fell between its link and that record. A check that ends without a
# verdict records that on its attempt, so the next is a new one.
#
# SCOPE. The prompt names the paths the findings name (_fm_fc_named_paths).
# When they name any and the fixes change files none of them covers, those
# files are listed as new scope and the answer must hold one `SCOPE: clear` or
# `SCOPE: <problem>` line; a problem fails the check as one more open line,
# `- [ ] F<round>.<k>. new scope: <problem>`, numbered after the round's last
# finding. Findings that name no path leave the whole diff in their scope.
# The check also widens to the build's reviews: while one of them is not yet
# handed over the check does not run (an error, no failed fix), and a pass
# keeps the build's reviews as they stood, so a review asked for after it
# makes the pass stop counting at the merge check until that review is handed
# over and the corrections checked again.
#
# ESCALATION. Each stop asks the spec's architect once, as question
# fixcheck-<id>-r<round>-<fails>: `<board command> ask --from <roster id>
# --to architect-<repo> --id <question> <text>` (the roster id of
# config/session-runner climb-board-as=; without one, `tell --to ... --id`).
# The text, data/<id>/fix-check/escalation-<round>-<fails>.md, lists every
# finding still not fixed and the full head; each try's output is added
# beside it to .out. The stop is recorded before the send, with escalation=,
# then escalation_sent=<epoch> and escalation_to= once the command succeeds
# (for `ask`, once it also printed the Bridge's `question #<n>`, kept in
# asked= as the receipt the architect's answer is read by), or
# escalation_failed=<why>. A failed or cut-off send (a restart between the
# stop and the send, or after the Bridge took it but before it was recorded)
# is sent again, with the same question id, by the next fix-check command or
# runner pass, up to five tries with a growing wait; firstmate is woken with
# the text at the first failure and the last, and `bin/fm-session-runner.sh
# escalate <task-id>` tries once more at once. The Bridge takes a question id
# once, so a repeat never asks twice. The merge refusal names the question
# and whether it arrived.
#
# A RULING. The spec's architect may rule that some findings are deferred to
# another issue or settled; `bin/fm-session-runner.sh fix-ruling <task-id>
# <ruling-file>` records it for the current check, and every later check of
# that round reads it by itself. The file has one `Ruling: <https link>` line,
# the link to where the architect wrote it, and one line per finding:
#   <id> | deferred <https issue link> | whole | <reason>
#   <id> | settled <reference> | part: <the part ruled on> | <reason>
# For its findings to show Accepted at the merge check it also has
# `By: architect-<repo>` and `Answer-to: <question id>` lines, the
# architect's answer to that question on the Bridge accepts each finding in
# so many words, `ACCEPT <id>` or `ACCEPT <id> PART: <the part>` with the
# ruling's own scope, and names it no other way, and each entry
# ends `| risk: <residual risk> | owner: <owner>`, plus `| follow-up: <https
# issue link>` when settled; bin/fm-review-proof-lib.sh "RULING AUTHORITY"
# owns what they must prove, and a ruling naming either line is refused,
# storing nothing, unless they do. One with neither only narrows the check.
# The id is R<round>.<k> or F<round>.<k>; blank and `#` lines are skipped. A
# finding excused whole is not judged. One excused in part is judged, and the
# reviewer is told that part is out of scope. A finding the ruling does not
# name is judged as before. Nothing is stored when the file has no link, names
# an id that is not one of that round's critical findings, names one twice,
# lacks an entry's reference or reason, would excuse every finding whole (that
# needs a decision), or the task has no fix check required. It is stored as
# data/<id>/fix-ruling (round=, base=, ruling=, by= and answer_to= when given,
# reply= and reply_sum= for the architect's answer the Bridge gave,
# then one tab-separated entry= line each: id, kind, reference, part, reason,
# risk, owner, follow-up (with authority, these four as the architect's
# answer states them, byte for byte, no control character in any), the sha256 of the finding's text as the round's
# findings held it, and the head its outstanding list was sent at, empty for a
# ruling with no authority; with authority, a finding whose text is not the
# text of its line in that list is refused), its sha256 as the record's ruling_sum= when its
# authority was proven, and holds only for the round and base of the record it was given
# for, so a later round's check ignores it; the review files are not changed.
# A new ruling with proven authority, not the same one again, grants one more
# check (one with none only narrows the check, leaving a stop and a failed
# head as they are): a stopped check becomes due again, so a run's next pass starts it and a pass lets the run
# finish, and a head the check failed at may be checked again; the fails count
# goes on, so one more failure stops it again. The ruling never passes the
# check: a fresh reviewer must still pass the rest at the head, and the merge
# gate lands only that head. Each check under a ruling writes
# data/<id>/fix-check/<n>.excused.md beside its answer, and its pass, failure
# note, and stop name what was excused and by which link, so no excused finding
# is reported as fixed. The version before ignores the ruling and checks
# everything.

# While the merge check holds a build for an unproven review link
# (bin/fm-review-proof-lib.sh "THE HOLD"), required and state are read and
# written through the record's held_required and held_state.
_fm_fc_rec() { fm_review_proof_fc_file "$1" "$2" | tr -d '\n'; }

fm_fix_check_get() {  # <state> <id> <key>
  fm_review_proof_fc_get "$1" "$2" "$3"
}

fm_fix_check_set() {  # <state> <id> <key=value>...
  local file kv
  local -a kvs=()
  file=$(_fm_fc_rec "$1" "$2")
  shift 2
  for kv in "$@"; do
    case "$kv" in
      required=*|state=*) [ -z "$(sed -n 's/^proof_hold=//p' "$file" 2>/dev/null | head -n 1)" ] || kv="held_$kv" ;;
    esac
    kvs+=("$kv")
  done
  _fm_sr_kv_write "$file" "${kvs[@]}"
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
  fm_fix_check_set "$1" "$2" required=1 "round=$4" "by_hand=${5:-}" "base=$3" state=due fails=0 fail_head= started= pid= attempt= head= pass_head= reason= \
    escalation= escalation_to= escalation_sent= escalation_failed= escalation_tries= escalation_retry_at= asked= ruling_sum= demoted=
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
    tolower($0) ~ /^[[:space:]]*by:/ {
      if (by != "") { refuse("it has more than one By: line"); next }
      l = $0; sub(/^[^:]*:/, "", l); by = trim(l)
      if (by !~ /^[A-Za-z0-9._-]+$/) { refuse("its By: line is not one mailbox name"); next }
      next
    }
    tolower($0) ~ /^[[:space:]]*answer-to:/ {
      if (q != "") { refuse("it has more than one Answer-to: line"); next }
      l = $0; sub(/^[^:]*:/, "", l); q = trim(l)
      if (q !~ /^[A-Za-z0-9._-]+$/) { refuse("its Answer-to: line is not one question id"); next }
      next
    }
    {
      rest = $0
      for (i = 1; i <= 3; i++) {
        p = index(rest, "|")
        if (!p) { refuse("line " NR " is not `<id> | deferred <issue link> or settled <reference> | whole or part: <what> | <reason>`"); next }
        fld[i] = trim(substr(rest, 1, p - 1)); rest = substr(rest, p + 1)
      }
      # After the reason: `| risk: <residual risk>`, `| owner: <owner>` and,
      # for a settled finding, `| follow-up: <https issue link>`.
      risk = ""; owner = ""; follow = ""
      np = split(rest, piece, "|"); reason = trim(piece[1])
      for (i = 2; i <= np; i++) {
        t = trim(piece[i]); lt = tolower(t)
        if (lt ~ /^risk:/) { risk = trim(substr(t, 6)); continue }
        if (lt ~ /^owner:/) { owner = trim(substr(t, 7)); continue }
        if (lt ~ /^follow-up:/) { follow = trim(substr(t, 11)); continue }
        reason = reason "|" piece[i]
      }
      reason = trim(reason)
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
      if (follow == "" && kind == "deferred") follow = ref
      if (follow != "" && follow !~ /^https:\/\/[^[:space:]]+$/) { refuse(fld[1] "'"'"'s follow-up is not one https:// link"); next }
      entry[++m] = id "\t" kind "\t" ref "\t" part "\t" reason "\t" risk "\t" owner "\t" follow
      if (part == "") whole++
    }
    END {
      if (!bad && link == "") refuse("it has no Ruling: line with the link to where the architect wrote it")
      if (!bad && !m) refuse("it names no finding")
      if (!bad && whole == total) refuse("it would excuse every finding whole, so no check would remain; that needs a decision, not a ruling")
      if (bad) { print why; exit 1 }
      print "ruling=" link
      if (by != "") print "by=" by
      if (q != "") print "answer_to=" q
      for (i = 1; i <= m; i++) print "entry=" entry[i]
    }') || { printf '%s\n' "$out"; return 1; }
  printf '%s\n' "$out" | grep -v '^entry='
  printf '%s\n' "$out" | grep '^entry=' | LC_ALL=C sort
}

# fm_fix_check_rule <config> <state> <data> <id> <ruling-file>: record a
# ruling for the current check ("A RULING" above). Run it under the
# session-runner lock.
fm_fix_check_rule() {
  local config=$1 state=$2 data=$3 id=$4 input=$5 meta=$2/$4.meta round base findings parsed new file tmp grant='' ehead='' eid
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
  # Authority (bin/fm-review-proof-lib.sh "RULING AUTHORITY"): a ruling that
  # names an architect or a question must prove both, or nothing is stored; one
  # that names neither only narrows the check, and its findings stay Blocked.
  local authority=1 awhy
  if printf '%s\n' "$parsed" | grep -q '^by=\|^answer_to='; then
    # Not in a command substitution: the reply it read is kept in FM_RP_REPLY_*.
    awhy=$(mktemp "${TMPDIR:-/tmp}/fm-ruling-why.XXXXXX") || { echo "error: no temporary file; nothing was stored" >&2; return 1; }
    if ! fm_review_proof_ruling_authority "$config" "$state" "$data" "$id" "$meta" "$(fm_meta_get "$meta" pr)" "$parsed" > "$awhy" 2>&1; then
      echo "error: the ruling was refused and nothing was stored: $(cat "$awhy")" >&2
      rm -f "$awhy"
      return 1
    fi
    rm -f "$awhy"
    # The approval is of the finding as the architect was shown it: its text
    # in the round's findings is the text of its line in the outstanding list,
    # and the head recorded is the one that list was sent at.
    local q esc etext
    q=$(printf '%s\n' "$parsed" | sed -n 's/^answer_to=//p' | head -n 1)
    esc=$data/$id/fix-check/escalation-${q##*-r}.md
    ehead=$(sed -n 's/^Outstanding at head \([0-9a-f]\{40,64\}\) of .*/\1/p' "$esc" 2>/dev/null | head -n 1)
    [ -n "$ehead" ] || { echo "error: the ruling was refused and nothing was stored: the outstanding list of $q names no full head" >&2; return 1; }
    while IFS= read -r eid; do
      [ -n "$eid" ] || continue
      etext=$(printf '%s\n' "$findings" | awk -F '\t' -v k="$eid" '$1 == k { sub(/^[^\t]*\t/, ""); print; exit }')
      FM_FC_LINE="- [ ] F${eid#R}. $etext (not fixed: " awk 'index($0, ENVIRON["FM_FC_LINE"]) == 1 { f = 1 } END { exit !f }' "$esc" \
        || { echo "error: the ruling was refused and nothing was stored: $eid's text in data/$id/review-$round.md is not the text the architect was shown in the outstanding list of $q; ask the architect again" >&2; return 1; }
    done < <(printf '%s\n' "$parsed" | sed -n 's/^entry=//p' | cut -f 1)
    # Each entry's reason, risk, owner and follow-up are stored as the
    # architect's answer states them, byte for byte, not as the ruling file
    # words them (bin/fm-review-proof-lib.sh "RULING AUTHORITY").
    parsed=$(printf '%s\n' "$parsed" | grep -v '^entry='; printf 'reply=%s\nreply_sum=%s\n' "$FM_RP_REPLY_ID" "$FM_RP_REPLY_SUM"
      printf '%s\n' "$parsed" | grep '^entry=' | FM_FC_TERMS=$FM_RP_TERMS awk -F '\t' -v OFS='\t' '
        BEGIN { n = split(ENVIRON["FM_FC_TERMS"], a, "\n"); for (i = 1; i <= n; i++) if (split(a[i], e, "\t") == 5) t[e[1]] = e[2] "\t" e[3] "\t" e[4] "\t" e[5] }
        { id = substr($1, 7) }
        !(id in t) { bad = 1; exit }
        { print $1, $2, $3, $4, t[id] }
        END { exit bad }') \
      || { echo "error: the ruling was refused and nothing was stored: the architect's terms could not be stored for every entry" >&2; return 1; }
  else
    authority=0
  fi
  # Each entry carries the sha256 of the finding text it was given for and the
  # head it was ruled at (none for a ruling with no authority), so an approval
  # never carries over to a rewritten finding (bin/fm-review-proof-lib.sh
  # "RULING AUTHORITY").
  local line tied=''
  while IFS= read -r line; do
    case "$line" in
      entry=*) eid=${line#entry=}; eid=${eid%%$'\t'*}
        tied+="$line"$'\t'"$(fm_review_proof_finding_sum "$findings" "$eid")"$'\t'"$ehead"$'\n' ;;
      *) tied+="$line"$'\n' ;;
    esac
  done <<< "$parsed"
  parsed=${tied%$'\n'}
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
  if [ "$authority" = 1 ]; then
    fm_fix_check_set "$state" "$id" "ruling_sum=$(_fm_rp_sha256 "$file")"
  else
    fm_fix_check_set "$state" "$id" ruling_sum=
  fi
  # Only a ruling with proven authority grants another check: one that names
  # no architect and no question narrows the check but leaves a stop, and a
  # head the check failed at, as they are.
  if [ "$authority" != 1 ]; then
    :
  elif [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ]; then
    fm_fix_check_set "$state" "$id" state=due fail_head= started= pid= attempt= reason=
    grant="; the stopped check may run once more at the pull request's head"
    if [ -f "$(_fm_sr_rec "$state" "$id")" ] && fm_fix_check_auto "$state" "$id"; then
      grant="$grant, and the run's next pass starts it"
    else
      grant="$grant: run bin/fm-session-runner.sh fix-check $id"
    fi
  elif [ -n "$(fm_fix_check_get "$state" "$id" fail_head)" ]; then
    fm_fix_check_set "$state" "$id" fail_head=
    grant="; the head the check failed at may be checked once more"
  fi
  if [ "$authority" = 1 ]; then
    grant="$grant; at the merge check its findings show Accepted, answering $(printf '%s\n' "$parsed" | sed -n 's/^answer_to=//p') by $(printf '%s\n' "$parsed" | sed -n 's/^by=//p')"
  else
    grant="$grant; it answers no question firstmate asked the architect (By: and Answer-to:), so it grants no further check$([ "$(fm_fix_check_get "$state" "$id" state)" != stopped ] || printf ' (the check stays stopped)') and at the merge check the findings it excuses stay Blocked"
  fi
  printf '%s: the ruling at %s is recorded for review round %s'"'"'s fix check (%s)%s\n' \
    "$id" "$(printf '%s\n' "$parsed" | sed -n 's/^ruling=//p')" "$round" \
    "$(_fm_fc_excused "$(printf '%s\n' "$parsed" | sed -n 's/^entry=//p')")" "$grant"
}

# _fm_fc_ruling <state> <id> <ruling-bytes>: the stored ruling, as read once
# (fm_review_proof_read), for the current check, its link on the first line
# and its entries after; nothing when none is stored or it was given for
# another round or base.
_fm_fc_ruling() {
  [ -n "$3" ] || return 0
  [ "$(printf '%s\n' "$3" | sed -n 's/^round=//p' | head -n 1)" = "$(fm_fix_check_round "$1" "$2")" ] || return 0
  [ "$(printf '%s\n' "$3" | sed -n 's/^base=//p' | head -n 1)" = "$(fm_fix_check_get "$1" "$2" base)" ] || return 0
  printf '%s\n' "$3" | sed -n 's/^ruling=//p' | head -n 1
  printf '%s\n' "$3" | sed -n 's/^entry=//p'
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

# _fm_fc_named_paths <findings-tsv>: the file paths the findings name, one a
# line: words holding a slash or ending in a file extension, without quotes,
# backticks or a :line suffix.
_fm_fc_named_paths() {
  printf '%s\n' "$1" | cut -f 2- | tr -s ' \t()[]{}<>,;"'"'"'`' '\n' \
    | sed -e 's/[.:]*$//' -e 's/:[0-9][0-9]*\(-[0-9][0-9]*\)*$//' -e 's|^\./||' -e 's|^[ab]/||' \
    | grep -E '^[A-Za-z0-9_.@+-]+(/[A-Za-z0-9_.@+-]+)+/?$|^[A-Za-z0-9_@+-][A-Za-z0-9_.@+-]*\.[A-Za-z][A-Za-z0-9]{0,7}$' \
    | grep -Ev '^https?:|^[0-9.]+$' | LC_ALL=C sort -u
}

# _fm_fc_new_scope <named-paths> <diff-file>: the files the diff changes that
# no named path covers (the same file, a file under a named directory, or a
# named bare file name).
_fm_fc_new_scope() {
  sed -n 's|^diff --git a/.* b/\(.*\)$|\1|p' "$2" | LC_ALL=C sort -u | FM_FC_NAMED=$1 awk '
    BEGIN { n = split(ENVIRON["FM_FC_NAMED"], p, "\n") }
    {
      f = $0
      for (i = 1; i <= n; i++) {
        q = p[i]; sub(/\/$/, "", q)
        if (q == "") continue
        if (f == q || index(f, q "/") == 1) next
        if (length(f) > length(q) && substr(f, length(f) - length(q)) == "/" q) next
      }
      print f
    }'
}

# _fm_fc_attempt_error <state> <data> <attempt> <round> <head> <why>: the
# attempt ended with no verdict; record it, so the next check is a new attempt.
# Its review.findings ledger record says so too (--error, every finding it
# was given still open), and "recorded" is written only once that record is.
_fm_fc_attempt_error() {
  local n=${7:-0} id=${3%%:fix-check:*}
  fm_review_link_append "$1" "$2" "$3" \
    "$(jq -cn --argjson round "$4" --arg head "$5" --arg why "$6" '{round: $round, to_fix: null, head: $head, error: $why}')" findings >/dev/null 2>&1 || true
  _fm_sr_ledger_checked "$1" review_findings "$id" "$4" "$n" 0 0 --kind fix-check --attempt "$3" --head "$5" --critical "$n" \
    --error "$(printf '%s' "$6" | tr '\n' ' ' | cut -c1-300)" \
    && fm_review_link_append "$1" "$2" "$3" '{}' recorded >/dev/null 2>&1 || true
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
# not run or the build is already stopped. The round's findings are read
# once, into a private copy, and the ruling and a saved answer once, into
# memory; the prompt, the findings and ruling checksums kept with its verdict,
# the paths it names, its last finding number, the answer it parses and the
# answer checksum it records all come from those same bytes, so a file
# changed or withdrawn after it was read cannot make the recorded verdict or
# scope differ from the one judged.
fm_fix_check_run() {
  local snap rc=0
  snap=$(mktemp -d "${TMPDIR:-/tmp}/fm-fix-check-read.XXXXXX") || { echo "error: no temporary folder to read $5's findings into" >&2; return 1; }
  mkdir -p "$snap/$5"
  FM_FC_SNAP=$snap _fm_fix_check_run "$@" || rc=$?
  rm -rf "$snap"
  return "$rc"
}

_fm_fc_snapshot() {  # <data> <id> <round>: copy the findings into $FM_FC_SNAP once (the ruling is read once into memory)
  [ ! -f "$1/$2/review-$3.md" ] || cp -p "$1/$2/review-$3.md" "$FM_FC_SNAP/$2/review-$3.md"
}

_fm_fix_check_run() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 now=$6 read
  local url head base findings wt profile ph pm pe dir n prompt answer rc verdict parsed open path ruling link entries excused notes diff size rbytes abytes
  path=$(fm_session_runner_notes_path "$data" "$id") || {
    echo "error: $id has an invalid progress notes binding in its original brief" >&2
    return 1
  }
  local attempt=$$.$now.$RANDOM round
  local -a finish=(_fm_fc_locked "$state" _fm_fc_finish "$state" "$id" "$attempt")
  # A stop whose escalation a restart cut off is sent now, once.
  [ "$(fm_fix_check_get "$state" "$id" state)" != stopped ] \
    || _fm_fc_locked "$state" fm_fix_check_escalate "$config" "$state" "$data" "$meta" "$id" || true
  _fm_fc_locked "$state" _fm_fc_claim "$state" "$id" "$attempt" "$now" || return 1
  _fm_fc_ledger_recover "$state" "$data" "$id"
  round=$(fm_fix_check_round "$state" "$id")
  url=$(fm_meta_get "$meta" pr)
  [ -n "$url" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" 'the task records no pull request'; return 1; }
  head=$(fm_run_timed 60 gh pr view "$url" --json headRefOid --jq .headRefOid 2>/dev/null) || head=
  printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' && [[ "$head" != *$'\n'* ]] \
    || { "${finish[@]}" _fm_fc_error "$state" "$id" "the head of $url could not be read from the forge"; return 1; }
  # The ruling is read once, into memory (bin/fm-review-proof-lib.sh "THE
  # VERDICT"): the pass below, the scope kept with the verdict and what the
  # ruling excuses all take these bytes, never the file again.
  fm_review_proof_read "$data/$id/fix-ruling" || true
  rbytes=$FM_RP_BYTES
  # A pass holds for its head only with its proof (bin/fm-review-proof-lib.sh
  # "THE VERDICT"); one set by hand, or by the version before, is checked again.
  # The answer it reads is kept (FM_RP_PASS_AT_*), so the same attempt taken
  # up below is judged from those bytes, never opened a second time.
  FM_RP_PASS_AT_ATTEMPT='' FM_RP_PASS_AT_BYTES=''
  if [ "$(fm_fix_check_get "$state" "$id" pass_head)" = "$head" ] && fm_review_proof_pass_at "$config" "$state" "$data" "$id" "$head" "$rbytes"; then
    "${finish[@]}" _fm_fc_pass "$state" "$data" "$id" "$head" || return 1
    printf 'fix check: already passed at %s\n' "$head"
    return 0
  fi
  if [ "$(fm_fix_check_get "$state" "$id" fail_head)" = "$head" ]; then
    "${finish[@]}" fm_fix_check_set "$state" "$id" state=fail started= pid= attempt= || return 1
    printf 'error: the fix check already failed at %s; push the next fixes before checking again\n' "$head" >&2
    return 1
  fi
  _fm_fc_snapshot "$data" "$id" "$round" || { "${finish[@]}" _fm_fc_error "$state" "$id" "data/$id/review-$round.md could not be read"; return 1; }
  read=$FM_FC_SNAP
  findings=$(fm_fix_check_findings "$read" "$id" "$round")
  [ -n "$findings" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" "data/$id/review-$round.md lists no critical finding"; return 1; }
  # Widening ("SCOPE" above): a review of the build still to hand over is part
  # of what the corrections must answer, so the check waits for it.
  local open_reviews
  open_reviews=$(fm_review_proof_open_reviews "$data" "$id")
  [ -z "$open_reviews" ] || { "${finish[@]}" _fm_fc_error "$state" "$id" "review(s) $open_reviews of the build are not yet handed over; hand their findings over (bin/fm-session-runner.sh review $id <findings-file> --review <reviewer>) before the corrections are checked"; return 1; }
  # The build's reviews as they stand now, before the checker is given its
  # prompt: the verdict records this set, so a review asked for while the
  # check runs is not credited to it and makes its pass stop counting.
  local scope_reviews
  scope_reviews=$(fm_review_proof_review_set "$data" "$id")
  # The scope this check sees, kept with its verdict (bin/fm-review-proof-lib.sh
  # "findings"): the round's findings, and the ruling narrowing them.
  local scope_fsum scope_rsum
  scope_fsum=$(_fm_rp_findings_sum "$read" "$id" "$round")
  scope_rsum=$(_fm_rp_ruling_sum "$state" "$id" "$rbytes")
  # A ruling ("A RULING" above) takes out what it excuses whole, and notes the
  # part it excuses of the rest.
  ruling=$(_fm_fc_ruling "$state" "$id" "$rbytes")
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
  # One check per head ("ONE CHECK PER HEAD" above): the latest check of this
  # round at this head whose verdict was never recorded is taken up again as
  # the same attempt, and its answer, when it has a whole one, is used as it is.
  # A check whose verdict was recorded but whose outcome a restart cut off is
  # finished from that verdict, never judged again.
  # Only a check by the same reviewer profile (harness and model) is taken up:
  # a check on another profile is a new attempt, linked to the profile it runs
  # on, so a resumed check never keeps another reviewer's link or answer.
  local prior='' prior_json adopt=0 reconcile=0
  prior_json=$(fm_review_links_view "$data" | jq -c --arg b "$id" --argjson r "$round" --arg h "$head" '
    [.[] | select(.kind == "fix-check" and .builder == $b and .round == $r and .head == $h)] | last // empty' 2>/dev/null) || prior_json=
  if [ -n "$prior_json" ] && { [ "$(jq -r '.reviewer.harness // ""' <<< "$prior_json")" != "$ph" ] \
    || [ "$(jq -r '.reviewer.model // ""' <<< "$prior_json")" != "$pm" ] || [ "$(jq -r '.profiles // [] | length' <<< "$prior_json")" != 0 ]; }; then
    prior_json=
  fi
  if [ -n "$prior_json" ]; then
    if [ "$(jq -r '.findings == null' <<< "$prior_json")" = true ]; then
      prior=$(jq -r .attempt <<< "$prior_json")
    elif [ "$(jq -r '.findings.error == null' <<< "$prior_json")" = true ]; then
      prior=$(jq -r .attempt <<< "$prior_json") reconcile=1
    fi
  fi
  case "${prior##*:fix-check:}" in '' | *[!0-9]*) prior='' reconcile=0 ;; *) n=${prior##*:fix-check:} ;; esac
  prompt=$dir/$n.prompt.md
  # The paths the findings name, and what the fixes changed outside them:
  # that new scope is judged in the same check.
  local named extra='' scope=0 last
  last=$(sed -n "s/^- \[[ x]\] R$round\.\([0-9][0-9]*\)\. .*/\1/p" "$read/$id/review-$round.md" 2>/dev/null | sort -n | tail -n 1)
  named=$(_fm_fc_named_paths "$findings")
  # With no path the findings name, nothing the fixes change can be told to be
  # theirs: every changed file is judged as possible new scope.
  extra=$(_fm_fc_new_scope "$named" "$diff")
  [ -z "$extra" ] || scope=1
  # Each check is an attempt linked to this build, its head and round
  # (bin/fm-review-proof-lib.sh); a reviewer not shown distinct checks nothing.
  local fc_attempt="$id:fix-check:$n" fc_why fc_link
  fc_why=$(fm_review_proof_independent "$state" "$data" "$id" "$fc_attempt" "$ph" "$pm") \
    || { rm -f "$diff"; "${finish[@]}" _fm_fc_error "$state" "$id" "the fix check's reviewer is not independent of the build: $fc_why"; return 1; }
  fc_link=$(jq -cn --arg id "$id" --arg ph "$ph" --arg pm "$pm" --arg spec "$(fm_meta_get "$meta" spec)" --arg pr "$url" --arg head "$head" --argjson round "$round" '
    def n: if . == "" then null else . end;
    {kind: "fix-check", reviewer: {task: null, harness: $ph, model: ($pm | n)}, builder: $id, candidates: [$id],
     spec: ($spec | n), pr: $pr, head: $head, round: $round, link: "proven", why: null, instructed: true}') || fc_link=
  if [ -z "$fc_link" ] || ! fm_review_link_append "$state" "$data" "$fc_attempt" "$fc_link" >/dev/null; then
    rm -f "$diff"
    "${finish[@]}" _fm_fc_error "$state" "$id" "the fix check's link could not be recorded in data/review-links.jsonl"
    return 1
  fi
  # Its review.started record, once: also for a check a restart cut off
  # between its link and that record.
  if [ "$(fm_review_links_view "$data" | jq -r --arg a "$fc_attempt" '[.[] | select(.attempt == $a)] | last | .started // ""')" = "" ]; then
    _fm_sr_ledger_checked "$state" review_started "$id" "$id" "$url" "$round" --kind fix-check --attempt "$fc_attempt" --head "$head" \
      --link proven --harness "$ph" ${pm:+--model "$pm"} \
      && fm_review_link_append "$state" "$data" "$fc_attempt" '{}' started >/dev/null 2>&1 || true
  fi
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
    if [ -n "$named" ]; then
      printf 'The findings name these paths: %s.\n' "$(printf '%s\n' "$named" | paste -sd ',' - | sed 's/,/, /g')"
    else
      printf 'The findings name no file path, so no changed file can be told to be part of their fixes.\n'
    fi
    if [ "$scope" = 1 ]; then
      printf 'The fixes also change these files, which no finding names: %s.\n' "$(printf '%s\n' "$extra" | paste -sd ',' - | sed 's/,/, /g')"
      printf 'That is new scope: judge whether those changes are needed by the fixes and break nothing.\n'
    fi
    printf '\nYou may read files under this directory to see code in full; it may not be at that head, so the diff above is what you judge.\n\n'
    printf 'Answer with one line per finding, in this exact shape, and then a last line, with nothing after it:\n\n'
    printf '%s\n' "$findings" | awk -F '\t' '{ ids = ids (NR > 1 ? ", " : "") $1 }
      END { print "Answer exactly these ids, each once: " ids "."
            print "Give no line for any other id, even one the diff or a notes file in it names.\n" }'
    printf '%s\n' "$findings" | awk -F '\t' '{ print $1 ": FIXED" }' | head -n 1
    printf '%s\n' "$findings" | awk -F '\t' '{ print $1 ": NOT FIXED - <why, in one line>" }' | head -n 1
    if [ "$scope" = 1 ]; then
      printf 'SCOPE: clear (the new scope is sound) or SCOPE: <the problem, in one line>\n'
      printf 'VERDICT: pass (every finding FIXED and SCOPE: clear) or VERDICT: fail (any NOT FIXED, or a SCOPE problem)\n'
    else
      printf 'VERDICT: pass (every finding FIXED) or VERDICT: fail (any NOT FIXED)\n'
    fi
  } > "$prompt"
  rm -f "$diff"
  # Test seam, read only under FM_TEST_SEAM=1: a command run once the round's
  # findings and ruling were read, as a writer changing them mid-check would.
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_FC_SEAM_AFTER_READ:-}" ]; then bash -c "$FM_FC_SEAM_AFTER_READ"; fi
  # An answer is used again only when firstmate recorded its sum, and the sum
  # of the prompt it answers, before saving it, and both still match: an
  # answer file put there any other way is never taken. The answer is read
  # once, into memory: its sum is compared, parsed and recorded from those
  # bytes, never from the file again.
  local psum asum='' tmp_answer recorded
  psum=$(_fm_rp_sha256 "$prompt")
  if [ "$reconcile" = 1 ]; then
    recorded=$(jq -c '.findings' <<< "$prior_json")
  elif [ -n "$prior" ]; then
    recorded=$(jq -c '.answered // empty' <<< "$prior_json")
  else
    recorded=
  fi
  abytes=''
  if [ -n "$recorded" ]; then
    if [ -n "$FM_RP_PASS_AT_ATTEMPT" ] && [ "$FM_RP_PASS_AT_ATTEMPT" = "$fc_attempt" ]; then
      abytes=$FM_RP_PASS_AT_BYTES
    else
      fm_review_proof_read "$dir/$n.answer.md" || true
      abytes=$FM_RP_BYTES
    fi
    _fm_rp_seam_after_read
    asum=$(_fm_rp_sha256_bytes "$abytes")
  fi
  if [ -n "$recorded" ] && [ -n "$abytes" ] && [ "$(jq -r '.sum // ""' <<< "$recorded")" = "$asum" ] \
    && [ "$(jq -r '.prompt_sum // ""' <<< "$recorded")" = "$psum" ] \
    && { [ "$reconcile" = 1 ] || [ "$(jq -r '.profile // ""' <<< "$recorded")" = "$ph/$pm" ]; }; then
    adopt=1
    rc=0
  elif [ "$reconcile" = 1 ]; then
    _fm_fc_attempt_error "$state" "$data" "$fc_attempt" "$round" "$head" "its recorded verdict's answer or prompt no longer matches what was recorded" "$(printf '%s\n' "$findings" | grep -c .)"
    "${finish[@]}" _fm_fc_error "$state" "$id" "check $n's recorded verdict at $head was cut off before its outcome was saved, and its answer or prompt no longer matches what firstmate recorded; run the check again"
    return 1
  fi
  if [ "$adopt" != 1 ]; then
    _fm_sr_check_command "$config" "$ph" "$pm" "$pe" "$prompt" \
      || { _fm_fc_attempt_error "$state" "$data" "$fc_attempt" "$round" "$head" "$FM_SR_CHECK_WHY" "$(printf '%s\n' "$findings" | grep -c .)"; "${finish[@]}" _fm_fc_error "$state" "$id" "$FM_SR_CHECK_WHY"; return 1; }
    answer=$( cd "$wt" && fm_run_timed "$FM_SR_CHECK_SECS" "${FM_SR_CHECK_ARGV[@]}" < "$FM_SR_CHECK_STDIN" 2>/dev/null ) && rc=0 || rc=$?
    tmp_answer=$(mktemp "$dir/.answer.XXXXXX") || { "${finish[@]}" _fm_fc_error "$state" "$id" 'no temporary file for the answer'; return 1; }
    abytes="$answer"$'\n'
    printf '%s' "$abytes" > "$tmp_answer"
    asum=$(_fm_rp_sha256_bytes "$abytes")
    if ! fm_review_link_append "$state" "$data" "$fc_attempt" "$(jq -cn --arg s "$asum" --arg p "$psum" --arg pf "$ph/$pm" '{sum: $s, prompt_sum: $p, profile: $pf}')" answered >/dev/null \
      || ! mv -f "$tmp_answer" "$dir/$n.answer.md"; then
      rm -f "$tmp_answer"
      "${finish[@]}" _fm_fc_error "$state" "$id" "check $n's answer could not be recorded"
      return 1
    fi
  fi
  if [ -n "$link" ]; then
    {
      printf 'Excused by the architect'"'"'s ruling at %s, so not checked as fixed:\n\n' "$link"
      printf '%s\n' "$entries" | awk -F '\t' '{ printf "- %s %s, %s: %s\n", $1, ($4 == "" ? "whole" : "in part (" $4 "; the rest was checked)"), ($2 == "deferred" ? "deferred to " $3 : "settled (" $3 ")"), $5 }'
    } > "$dir/$n.excused.md"
    excused=" Excused, not fixed, by the ruling at $link: $excused."
  fi
  if [ "$rc" != 0 ] || ! parsed=$(FM_FC_LAST=$last _fm_fc_answer "$findings" <(printf '%s' "$abytes") "$scope"); then
    _fm_fc_attempt_error "$state" "$data" "$fc_attempt" "$round" "$head" "the answer was not one line per finding and a VERDICT line (exit $rc)" "$(printf '%s\n' "$findings" | grep -c .)"
    "${finish[@]}" _fm_fc_error "$state" "$id" "the reviewer's answer was not one line per finding and a VERDICT line (exit $rc; see data/$id/fix-check/$n.answer.md)"
    return 1
  fi
  verdict=${parsed%%$'\n'*}
  open=${parsed#*$'\n'}
  [ "$verdict" != pass ] || open=
  if [ "$reconcile" = 1 ]; then
    [ "$(jq -r '.recorded // ""' <<< "$prior_json")" != "" ] \
      || _fm_fc_findings_ledger "$state" "$data" "$id" "$fc_attempt" "$round" "$head" "$(printf '%s' "$open" | grep -c .)" "$(printf '%s\n' "$findings" | grep -c .)"
  else
    _fm_fc_findings "$state" "$data" "$id" "$fc_attempt" "$round" "$head" "$(printf '%s' "$open" | grep -c .)" "$(printf '%s\n' "$findings" | grep -c .)" "$psum" \
      "$scope_fsum" "$scope_rsum" "$(printf '%s\n' "$findings" | cut -f 1 | paste -sd ' ' -)" "$scope_reviews" "$asum"
  fi
  if [ "$verdict" = pass ]; then
    "${finish[@]}" _fm_fc_pass "$state" "$data" "$id" "$head" || return 1
    printf 'fix check: passed at %s; it holds only for that head.%s\n' "$head" "$excused"
    return 0
  fi
  open=${parsed#*$'\n'}$'\n'
  "${finish[@]}" _fm_fc_fail "$config" "$state" "$data" "$meta" "$id" "$head" "$open" "$url" "$path" "$excused"
}

# _fm_fc_answer <findings-tsv> <answer-file> [scope]: accept exactly one
# complete line per known finding, with scope 1 exactly one SCOPE line, and a
# final verdict consistent with all answers. A SCOPE problem is one more open
# finding, numbered after the round's last, marked `new scope:`.
_fm_fc_answer() {
  awk -v scope="${3:-0}" -v last="${FM_FC_LAST:-0}" '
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
      if (scope != 1 || scoped++) { bad = 1; next }
      s = $0; sub(/^SCOPE:[[:space:]]*/, "", s); sub(/[[:space:]]+$/, "", s)
      if (s == "") bad = 1
      else if (s != "clear") { newscope = s; failed = 1 }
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
      if (bad || !count || verdict != (failed ? "fail" : "pass")) exit 1
      if (scope == 1 && !scoped) exit 1
      for (i = 1; i <= count; i++) if (!seen[order[i]]) exit 1
      print verdict
      for (i = 1; i <= count; i++) {
        key = order[i]
        k = key; sub(/^[^.]*\./, "", k); if (k + 0 > last) last = k + 0
        pre = key; sub(/\.[^.]*$/, "", pre)
        if (key in open) printf "- [ ] F%s. %s (not fixed: %s)\n", substr(key, 2), findings[key], open[key]
      }
      if (newscope != "") printf "- [ ] F%s.%d. new scope: %s\n", substr(pre, 2), last + 1, newscope
    }' <(printf '%s\n' "$1") "$2"
}

# _fm_fc_findings <state> <data> <id> <attempt> <round> <head> <still-open>
# <checked> <prompt-sum> <findings-sum> <ruling-sum> <checked-ids> <reviews>
# <answer-sum>: one check's verdict as its attempt's findings line and one
# review.findings record of kind fix-check. The answer's sum is the one taken
# over the bytes that were parsed, never the saved file hashed again.
_fm_fc_findings() {
  fm_review_link_append "$1" "$2" "$4" \
    "$(jq -cn --argjson round "$5" --argjson k "$7" --arg head "$6" --arg sum "${14}" --arg psum "${9:-}" \
      --arg fsum "${10:-}" --arg rsum "${11:-}" --arg checked "${12:-}" --arg reviews "${13:-}" \
      '{round: $round, to_fix: $k, head: $head, sum: $sum} + (if $psum == "" then {} else {prompt_sum: $psum} end)
       + (if $fsum == "" then {} else {findings_sum: $fsum, ruling_sum: $rsum, checked: ($checked | split(" ") | map(select(. != ""))), reviews: $reviews} end)')" findings >/dev/null \
    || echo "warning: could not record fix check $4's verdict in data/review-links.jsonl" >&2
  _fm_fc_findings_ledger "$@"
}
# _fm_fc_ledger_recover <state> <data> <id>: every earlier fix-check attempt of
# the build whose review.started or review.findings ledger record is missing
# (its "started" or "recorded" line never written, as after a restart or a
# ledger write that failed) gets it now from its link lines, once each: the
# ledger leaves out a record it already holds for that attempt.
_fm_fc_ledger_recover() {
  local state=$1 data=$2 id=$3 a att model
  local -a mopt=()
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    att=$(jq -r .attempt <<< "$a")
    if [ "$(jq -r '.started // ""' <<< "$a")" = "" ]; then
      model=$(jq -r '.reviewer.model // ""' <<< "$a")
      mopt=()
      [ -z "$model" ] || mopt=(--model "$model")
      _fm_sr_ledger_checked "$state" review_started "$id" "$id" "$(jq -r '.pr // "-"' <<< "$a")" "$(jq -r '.round // "-"' <<< "$a")" \
        --kind fix-check --attempt "$att" --head "$(jq -r '.head' <<< "$a")" --link "$(jq -r .link <<< "$a")" \
        --harness "$(jq -r '.reviewer.harness // "-"' <<< "$a")" ${mopt[@]+"${mopt[@]}"} \
        && fm_review_link_append "$state" "$data" "$att" '{}' started >/dev/null 2>&1 || true
    fi
    if [ "$(jq -r '.findings != null and .recorded == null' <<< "$a")" = true ]; then
      if [ "$(jq -r '.findings.error // ""' <<< "$a")" != "" ]; then
        _fm_sr_ledger_checked "$state" review_findings "$id" "$(jq -r .findings.round <<< "$a")" 0 0 0 --kind fix-check --attempt "$att" \
          --head "$(jq -r '.findings.head' <<< "$a")" --error "$(jq -r '.findings.error' <<< "$a" | cut -c1-300)" \
          && fm_review_link_append "$state" "$data" "$att" '{}' recorded >/dev/null 2>&1 || true
      else
        _fm_sr_ledger_checked "$state" review_findings "$id" "$(jq -r .findings.round <<< "$a")" "$(jq -r .findings.to_fix <<< "$a")" 0 0 --kind fix-check \
          --attempt "$att" --head "$(jq -r '.findings.head' <<< "$a")" \
          && fm_review_link_append "$state" "$data" "$att" '{}' recorded >/dev/null 2>&1 || true
      fi
    fi
  done < <(fm_review_links_view "$data" | jq -c --arg b "$id" '.[] | select(.kind == "fix-check" and .builder == $b and .head != null
    and (.started == null or (.findings != null and .recorded == null)))' 2>/dev/null)
}
_fm_fc_findings_ledger() {  # as _fm_fc_findings: its review.findings record, then "recorded" once it is written
  _fm_sr_ledger_checked "$1" review_findings "$3" "$5" "$7" 0 0 --kind fix-check --attempt "$4" --head "$6" --critical "$8" \
    && fm_review_link_append "$1" "$2" "$4" '{}' recorded >/dev/null 2>&1 || true
}

# A pass is written behind a verdict hold (bin/fm-review-proof-lib.sh "THE
# HOLD"), so the version before, which would land it at its head without
# judging a ruling or its scope, reads it as not passed until a merge check
# (or a handover) finds the full verdict clear and lifts the hold. A hold
# already standing for another reason is kept as it is.
_fm_fc_pass() {  # <state> <data> <id> <head>
  case "$(sed -n 's/^proof_hold=//p' "$1/$3.fix-check" 2>/dev/null | head -n 1)" in
    '' | reviewed:*)
      fm_review_proof_hold "$1" "$3" "verdict: a pass at $4 waits for the merge check's full verdict at that head" || return 1 ;;
  esac
  fm_fix_check_set "$1" "$3" state=pass "head=$4" "pass_head=$4" started= pid= attempt= reason=
}

_fm_fc_fail() {  # <config> <state> <data> <meta> <id> <head> <open-lines> <pr-url> <notes-path> [excused]
  local config=$1 state=$2 data=$3 meta=$4 id=$5 head=$6 open=$7 url=$8 excused=${10:-} fails run=0 mark note cmd repo round word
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
  note="The build $id stopped: the fixes for review round $word's critical findings failed their fix check twice, the second time at ${head:0:12}, so its pull request ($url) cannot merge. Still not fixed: $(printf '%s' "$open" | sed 's/^- \[ \] //' | paste -sd ';' - | sed 's/;/; /g').$excused"
  if [ "$run" = 1 ]; then
    _fm_sr_stop "$state" "$data" "$id" "review round $word's critical fixes failed their fix check twice; its architect is asked (fixcheck-$id-r$round-$fails)"
  else
    fm_wake_append check "session-runner:$id:fix-check-stopped" "check: session-runner $id: $note" 2>/dev/null || true
  fi
  # One escalation per stop ("ESCALATION" above): its text is kept and the
  # stop recorded first, so a restart before the send sends it once more.
  local qid=fixcheck-$id-r$round-$fails
  mkdir -p "$data/$id/fix-check"
  {
    printf '%s\n\n' "$note"
    printf 'Outstanding at head %s of %s:\n\n' "$head" "$url"
    printf '%s' "$open"
    [ -z "$excused" ] || printf '\n%s\n' "${excused# }"
    # shellcheck disable=SC2016 # the backticks are literal Markdown
    printf '\nTo accept a finding rather than have it fixed, answer this question with one line per finding you accept, `ACCEPT <id>` for the whole finding or `ACCEPT <id> PART: <the part>` for only part of it, and its reason, residual risk, owner and follow-up issue; a finding your answer names in any other way is not accepted. Firstmate records your answer as the ruling (bin/fm-session-runner.sh fix-ruling %s, with `By: architect-%s` and `Answer-to: %s`), reading it from the Bridge. Or leave the build stopped.\n' "$id" "$(_fm_fc_architect "$meta" "$data" "$id")" "$qid"
  } > "$data/$id/fix-check/escalation-$round-$fails.md"
  fm_fix_check_set "$state" "$id" state=stopped "fails=$fails" "head=$head" "fail_head=$head" started= pid= attempt= \
    "escalation=$qid" escalation_to= escalation_sent= escalation_failed= escalation_tries= escalation_retry_at=
  fm_fix_check_escalate "$config" "$state" "$data" "$meta" "$id"
  repo=$(_fm_fc_architect "$meta" "$data" "$id")
  if [ -n "$(fm_fix_check_get "$state" "$id" escalation_sent)" ]; then
    printf 'fix check: failed a second time at %s; the build is stopped and architect-%s is asked (%s), delivered.%s\n' "$head" "$repo" "$qid" "$excused"
  else
    printf 'fix check: failed a second time at %s; the build is stopped, and its question to architect-%s (%s) could not be sent (%s), so firstmate is woken with it and later passes send it again.%s\n' \
      "$head" "$repo" "$qid" "$(fm_fix_check_get "$state" "$id" escalation_failed)" "$excused"
  fi
  return 0
}

# fm_fix_check_escalate <config> <state> <data> <meta> <id> [now]: send a
# stopped check's escalation that is not yet delivered ("ESCALATION" above).
# A failed send is tried again by later calls, at most FM_FC_ESCALATE_TRIES
# (5) times in all, each no sooner than the one before allows; the same
# question id goes every time, so a question the Bridge took before a crash is
# not asked twice. `now` set to `force` tries once more whatever the count (the
# escalate command). Run it under the session-runner lock. Never fails the
# caller.
FM_FC_ESCALATE_TRIES=5
fm_fix_check_escalate() {
  local config=$1 state=$2 data=$3 meta=$4 id=$5 force=${6:-} qid file text repo cmd as via out rc=0 why asked tries next now number
  [ "$(fm_fix_check_get "$state" "$id" state)" = stopped ] || return 0
  qid=$(fm_fix_check_get "$state" "$id" escalation)
  [ -n "$qid" ] || return 0
  [ -z "$(fm_fix_check_get "$state" "$id" escalation_sent)" ] || return 0
  tries=$(fm_fix_check_get "$state" "$id" escalation_tries)
  case "$tries" in '' | *[!0-9]*) tries=0 ;; esac
  now=$(date +%s)
  if [ "$force" != force ] && [ -n "$(fm_fix_check_get "$state" "$id" escalation_failed)" ]; then
    [ "$tries" -lt "$FM_FC_ESCALATE_TRIES" ] || return 0
    next=$(fm_fix_check_get "$state" "$id" escalation_retry_at)
    case "$next" in '' | *[!0-9]*) next=0 ;; esac
    [ "$now" -ge "$next" ] || return 0
  fi
  tries=$((tries + 1))
  file=$data/$id/fix-check/escalation-${qid##*-r}.md
  text=$(cat "$file" 2>/dev/null) || text=
  repo=$(_fm_fc_architect "$meta" "$data" "$id")
  cmd=$(fm_board_command "$config")
  as=$(_fm_sr_board_as "$config" 2>/dev/null) || as=
  number=
  if [ -z "$text" ]; then
    why="its text data/$id/fix-check/${file##*/} is missing"
  elif [ -z "$cmd" ]; then
    why='this home names no board command'
  else
    if [ -n "$as" ]; then
      via=ask
      out=$(fm_run_timed 60 "$cmd" ask --from "$as" --to "architect-$repo" --id "$qid" "$text" 2>&1) || rc=$?
      # The Bridge's own number for the question, the receipt its answer is read by.
      number=$(printf '%s\n' "$out" | sed -n 's/^question #\([0-9][0-9]*\) asked of .*/\1/p' | head -n 1)
    else
      via=tell
      out=$(fm_run_timed 60 "$cmd" tell --to "architect-$repo" "$text" --id "$qid" 2>&1) || rc=$?
    fi
    printf '%s %s to architect-%s, try %s, exit %s, at %s:\n%s\n' "$cmd" "$via" "$repo" "$tries" "$rc" "$now" "$out" >> "${file%.md}.out" 2>/dev/null || true
    [ "$rc" = 0 ] || why="$cmd $via exited $rc"
    [ -n "${why:-}" ] || [ "$via" != ask ] || [ -n "$number" ] || why="$cmd ask printed no question number, so its delivery is not proven"
  fi
  if [ -z "${why:-}" ]; then
    asked=$(fm_fix_check_get "$state" "$id" asked)
    fm_fix_check_set "$state" "$id" "escalation_to=architect-$repo" "escalation_sent=$now" escalation_failed= escalation_retry_at= \
      "escalation_tries=$tries" "asked=${asked:+$asked,}$qid@architect-$repo${number:+#$number}"
    return 0
  fi
  # Firstmate hears of the first failure and of the last try; the wake is
  # queued before the failure is recorded, so a reader that sees the failure
  # finds firstmate already told.
  if [ "$tries" = 1 ] || [ "$tries" -ge "$FM_FC_ESCALATE_TRIES" ] || [ "$force" = force ]; then
    fm_wake_append check "board-tell:$qid:$tries" \
      "check: board-tell $qid: the question to architect-$repo could not be sent ($why, try $tries of $FM_FC_ESCALATE_TRIES$([ "$tries" -lt "$FM_FC_ESCALATE_TRIES" ] && printf '; later passes try again' || printf '; no more automatic tries')); once the cause is cleared, run bin/fm-session-runner.sh escalate $id, which sends the same question and records its delivery; its text: $(printf '%s' "$text" | tr -s '\n' ' ')" 2>/dev/null || true
  fi
  fm_fix_check_set "$state" "$id" "escalation_to=architect-$repo" "escalation_failed=$why" "escalation_tries=$tries" \
    "escalation_retry_at=$((now + 60 * tries * tries))"
  return 0
}

if ! declare -F fm_review_proof_fc_get >/dev/null; then
  # shellcheck source=bin/fm-review-proof-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-review-proof-lib.sh"
fi
if ! declare -F fm_board_command >/dev/null; then
  # shellcheck source=bin/fm-board-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-board-lib.sh"
fi
