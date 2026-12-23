# shellcheck shell=bash
# fm-review-proof-lib.sh - link each review and fix check to the build it judges.
# Sourced, never executed, by bin/fm-spawn.sh (a fresh review worker),
# bin/fm-fix-check-lib.sh (a fix check), bin/fm-session-runner-lib.sh (a review
# round handed over) and bin/fm-pr-merge.sh (the merge check). Needs
# bin/fm-wake-lib.sh sourced (fm_lock_acquire_wait, fm_wake_append), jq, and
# gh for the forge read; bin/fm-board-lib.sh is sourced here when absent.
#
# WHY. A review worker is a fresh ship or scout whose brief says
# "Review of: <task id or PR URL>" (bin/fm-dispatch-facts-lib.sh). Before this
# file, nothing tied a review to the build, the head and the round it judged:
# a review of a build that had not yet recorded its pull request was linked to
# nothing, and a merge could go ahead with no review's findings ever handed
# over. Every review and fix check is now an attempt with one link line, and
# the merge check refuses while any attempt that names the pull request or its
# build is not proven.
#
# RECORD. data/review-links.jsonl, append-only, one JSON object a line, written
# under state/.review-links.lock. Nothing is rewritten, so the evidence of each
# attempt stays. The first line of an attempt:
#   v          1
#   at         epoch of the line
#   kind       review | fix-check
#   attempt    <reviewer task>@<spawn_gen> for a review,
#              <builder task>:fix-check:<n> for a fix check
#   reviewer   {task, harness, model}
#   builder    the build's task id, or null
#   candidates the task ids that could be the build (more than one: ambiguous)
#   spec       <owner>/<repo>#<n> from the build's task record, or null
#   pr         the pull request's URL, or null
#   head       the full commit the reviewer was given, or null
#   round      the review round it opens (fix check: the round it checks), or null
#   link       proven | missing | ambiguous | not-independent
#   why        what is missing, for a link that is not proven
# A later line with the same attempt and an `event` adds to it:
#   "relinked"  a missing or ambiguous link proven afterwards; carries builder,
#               candidates, spec, pr, round and link as now known. The head is
#               never replaced: only the head the reviewer was given counts.
#   "findings"  the attempt's findings were handed over: round, to_fix, head,
#               and list, the attempt whose handover was the round's one list
#               when several reviews were handed over together; for a fix
#               check, its verdict, or error (to_fix null) when it ended
#               without one.
#   "told"      the architect was told of missing evidence: about (link, or
#               findings for a review whose findings were never handed over;
#               a line without it is about the link), to, sent (0 or 1).
#   "launch-failed" the spawn that wrote the first line failed before its
#               worker was committed: status. Such an attempt reviewed
#               nothing, so no handover is asked of it, but an unproven link
#               still blocks.
# The version before never opens this file.
#
# PROOF. A link is proven only from firstmate's own records and the forge: the
# build is the one ship task in this home whose task record's branch= is the
# pull request's head branch (read with gh) and whose project's origin is the
# pull request's repository. A "Review of: <task id>" must name that task.
# Nothing a builder writes (status lines, the pull request's text, comments,
# commits or files) is read. A forge read that fails is missing, no match is
# missing, two or more are ambiguous. A review of a build with no pull request
# yet records the build's local branch tip as its head and stays missing until
# the merge check or the handover finds the pull request on that branch.
# The reviewer is distinct when it is another task and, against every harness
# and model the build was launched on (data/dispatch-record.jsonl and its task
# record), its model differs where both models are known and its harness
# differs where either is not; else not-independent, which no later line can
# prove.
#
# RECOVERY. fm_review_proof_problems re-proves, once per call, each missing or
# ambiguous attempt it is about to block on, and appends "relinked" only for a
# unique proven match whose head the reviewer was given is known and is that
# build's: the commit is in the build's own copy and the pull request's head
# now holds it. Anything else stays blocked.
#
# THE ARCHITECT. Every attempt that keeps a build from merging, an unproven
# link or findings never handed over, wakes firstmate and is told to the
# spec's architect once (fm_review_link_report), at the spawn that found it or
# at the merge check that refused on it.
#
# THE HOLD. The merge check of a build with an unproven attempt writes a hold
# into state/<id>.fix-check, which the version before reads first: required=1,
# state=error, proof_hold=<why>, and the record's own required and state kept
# as held_required and held_state. The version before so refuses the merge;
# this version reads and writes required and state through held_* while a hold
# stands (bin/fm-fix-check-lib.sh), and a later merge check that finds every
# attempt proven lifts the hold and puts them back.

_fm_rp_links() { printf '%s/review-links.jsonl' "${1%/}"; }

_fm_rp_meta() {  # <meta-file> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

# _fm_rp_repo <url>: print host/owner/repo, lower case, from a pull request URL
# or a git remote URL.
_fm_rp_repo() {
  printf '%s\n' "$1" | sed -E \
    -e 's#^[a-z+]+://([^@/]*@)?##' -e 's#^[^@/]*@([^:/]+):#\1/#' \
    -e 's#\.git/?$##' -e 's#/(pull|pulls|merge_requests|-)(/.*)?$##' \
    | awk -F/ 'NF >= 3 { print tolower($1 "/" $2 "/" $3) }'
}

# _fm_rp_forge_head <pr-url>: print "<branch>\t<full sha>" read from the forge.
_fm_rp_forge_head() {
  local out
  if declare -F fm_run_timed >/dev/null; then
    out=$(fm_run_timed "${FM_REVIEW_PROOF_GH_SECS:-30}" gh pr view "$1" --json headRefName,headRefOid --jq '[.headRefName, .headRefOid] | @tsv' 2>/dev/null) || return 1
  else
    out=$(gh pr view "$1" --json headRefName,headRefOid --jq '[.headRefName, .headRefOid] | @tsv' 2>/dev/null) || return 1
  fi
  [[ "$out" != *$'\n'* && "$out" == *$'\t'* ]] || return 1
  printf '%s' "${out#*$'\t'}" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' || return 1
  [ -n "${out%%$'\t'*}" ] || return 1
  printf '%s\n' "$out"
}

# _fm_rp_candidates <state> <branch> <repo> <exclude-task>: the ship tasks of
# this home on that branch of that repository, one a line.
_fm_rp_candidates() {
  local meta task project origin
  for meta in "${1%/}"/*.meta; do
    [ -f "$meta" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    [ "$task" != "$4" ] || continue
    [ "$(_fm_rp_meta "$meta" kind)" = ship ] || continue
    [ "$(_fm_rp_meta "$meta" branch)" = "$2" ] || continue
    project=$(_fm_rp_meta "$meta" project)
    origin=$(git -C "$project" remote get-url origin 2>/dev/null) || continue
    [ "$(_fm_rp_repo "$origin")" = "$3" ] || continue
    printf '%s\n' "$task"
  done
}

# _fm_rp_rounds <data> <builder>: the review rounds already handed over.
_fm_rp_rounds() {
  local f n=0
  for f in "${1%/}/$2"/review-[0-9]*.md; do
    case "$f" in *-filed.tsv) continue ;; esac
    [[ "${f##*/}" =~ ^review-[0-9]+\.md$ ]] || continue
    [ ! -f "$f" ] || n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# fm_review_proof_independent <state> <data> <builder> <reviewer-task>
# <harness> <model>: succeed when the reviewer is distinct ("PROOF" above);
# else print why and fail.
fm_review_proof_independent() {
  local state=$1 data=$2 builder=$3 rtask=$4 rh=$5 rm=$6 profiles h m path
  [ "$rtask" != "$builder" ] || { printf 'the reviewer is the build itself\n'; return 1; }
  [ "$rm" != default ] || rm=
  [ -n "$rh" ] || { printf "the reviewer's harness is not recorded\n"; return 1; }
  path="${data%/}/dispatch-record.jsonl"
  profiles=$(
    if [ -f "$path" ]; then
      jq -Rnr --arg task "$builder" '
        inputs | (try fromjson catch null)
        | select(type == "object" and .task == $task
            and (.event == "dispatch.spawned" or .event == "dispatch.relaunched")
            and (.profile.harness | type) == "string" and .profile.harness != "")
        | "\(.profile.harness)\t\(.profile.model // "")"' "$path" 2>/dev/null
    fi
    h=$(_fm_rp_meta "$state/$builder.meta" harness)
    [ -z "$h" ] || printf '%s\t%s\n' "$h" "$(_fm_rp_meta "$state/$builder.meta" model)"
  )
  [ -n "$profiles" ] || { printf "the build's harness and model are not recorded, so the reviewer cannot be shown to differ\n"; return 1; }
  while IFS=$'\t' read -r h m; do
    [ -n "$h" ] || continue
    [ "$m" != default ] || m=
    if [ -n "$m" ] && [ -n "$rm" ]; then
      [ "$m" != "$rm" ] || { printf 'the reviewer runs %s, a model the build was launched on\n' "$rm"; return 1; }
    elif [ "$h" = "$rh" ]; then
      printf 'the reviewer runs on %s, as the build did, and the models cannot be told apart\n' "$rh"
      return 1
    fi
  done <<< "$profiles"
  return 0
}

# fm_review_link_resolve <state> <data> <kind> <review-of> <reviewer-task>
# <harness> <model> [<spec>]: print one link object (without at, v and
# attempt) for a review of <review-of>, a task id or a pull request URL.
fm_review_link_resolve() {
  local state=$1 data=$2 kind=$3 of=$4 rtask=$5 rh=$6 rm=$7 spec=${8:-}
  local hint='' pr='' head='' branch='' repo='' link=proven why='' builder='' cands='' n round='' forge wt
  case "$of" in
    *://*) pr=$of ;;
    *) hint=$of; [ -f "$state/$hint.meta" ] && pr=$(_fm_rp_meta "$state/$hint.meta" pr) ;;
  esac
  if [ -z "$pr" ]; then
    link=missing
    if [ -n "$hint" ] && [ -f "$state/$hint.meta" ]; then
      builder=$hint cands=$hint
      why="$hint has recorded no pull request yet"
      wt=$(_fm_rp_meta "$state/$hint.meta" worktree)
      branch=$(_fm_rp_meta "$state/$hint.meta" branch)
      [ -z "$wt" ] || [ -z "$branch" ] || head=$(git -C "$wt" rev-parse --verify -q "refs/heads/$branch^{commit}" 2>/dev/null) || head=
    else
      why="no task $of in this home"
    fi
  elif ! forge=$(_fm_rp_forge_head "$pr"); then
    link=missing why="the head of $pr could not be read from the forge"
    builder=$hint cands=$hint
  else
    branch=${forge%%$'\t'*} head=${forge#*$'\t'}
    repo=$(_fm_rp_repo "$pr")
    cands=$(_fm_rp_candidates "$state" "$branch" "$repo" "$rtask")
    n=$(printf '%s' "$cands" | grep -c .)
    if [ -n "$hint" ] && ! printf '%s\n' "$cands" | grep -qxF "$hint"; then
      link=missing why="$hint is not the ship task on $pr's branch $branch in this home"
      cands=$hint builder=$hint
    elif [ -n "$hint" ]; then
      builder=$hint cands=$hint
    elif [ "$n" = 0 ]; then
      link=missing why="no ship task of this home is on $pr's branch $branch"
    elif [ "$n" -gt 1 ]; then
      link=ambiguous why="$n ship tasks of this home are on $pr's branch $branch: $(printf '%s' "$cands" | paste -sd ' ' -)"
    else
      builder=$cands
    fi
  fi
  if [ "$link" = proven ]; then
    why=$(fm_review_proof_independent "$state" "$data" "$builder" "$rtask" "$rh" "$rm") || link=not-independent
  fi
  if [ -n "$builder" ] && [ -f "$state/$builder.meta" ]; then
    [ -n "$spec" ] || spec=$(_fm_rp_meta "$state/$builder.meta" spec)
    [ "$kind" != review ] || round=$(( $(_fm_rp_rounds "$data" "$builder") + 1 ))
  fi
  jq -cn --arg kind "$kind" --arg rtask "$rtask" --arg rh "$rh" --arg rm "$rm" --arg builder "$builder" \
    --arg cands "$cands" --arg spec "$spec" --arg pr "$pr" --arg head "$head" --arg round "$round" \
    --arg link "$link" --arg why "$why" '
    def n: if . == "" then null else . end;
    {kind: $kind, reviewer: {task: $rtask, harness: ($rh | n), model: ($rm | if . == "default" then "" else . end | n)},
     builder: ($builder | n), candidates: ($cands | split("\n") | map(select(. != ""))),
     spec: ($spec | n), pr: ($pr | n), head: ($head | n), round: ($round | n | if . == null then null else tonumber end),
     link: $link, why: ($why | n)}'
}

# fm_review_link_append <state> <data> <attempt> <link-json> [<event>]: append
# one line under the lock. Without an event, an attempt that already has its
# first line is left alone (a relaunch or a retried call adds nothing) and the
# call prints "exists".
fm_review_link_append() {
  local state=$1 data=$2 attempt=$3 json=$4 event=${5:-} file lock line rc=0
  file=$(_fm_rp_links "$data")
  lock="${state%/}/.review-links.lock"
  mkdir -p "${file%/*}" || return 1
  line=$(jq -cn --argjson x "$json" --arg attempt "$attempt" --arg event "$event" --arg at "$(date +%s)" \
    '{v: 1, at: ($at | tonumber), attempt: $attempt} + (if $event == "" then {} else {event: $event} end) + $x') || return 1
  fm_lock_acquire_wait "$lock" || return 1
  if [ -z "$event" ] && [ -f "$file" ] && jq -Rne --arg a "$attempt" \
    'any(inputs | (try fromjson catch null) | select(type == "object"); .attempt == $a and (has("event") | not))' "$file" >/dev/null 2>&1; then
    printf 'exists\n'
  else
    printf '%s\n' "$line" >> "$file" || rc=1
  fi
  fm_lock_release "$lock" || true
  return "$rc"
}

# fm_review_links_view <data>: every attempt with its later lines folded in,
# as a JSON array in the order the attempts began.
fm_review_links_view() {
  local file
  file=$(_fm_rp_links "$1")
  [ -f "$file" ] || { printf '[]\n'; return 0; }
  jq -Rnc '
    reduce (inputs | (try fromjson catch null) | select(type == "object" and (.attempt | type) == "string")) as $l
      ({order: [], by: {}};
        if ($l | has("event") | not) then
          if .by[$l.attempt] then . else .order += [$l.attempt] | .by[$l.attempt] = $l end
        elif .by[$l.attempt] == null then .
        elif $l.event == "relinked" then
          .by[$l.attempt] += ($l | {builder, candidates, spec, pr, round, link, why}) | .by[$l.attempt].relinked = $l.at
        elif $l.event == "findings" then .by[$l.attempt].findings = ($l | {at, round, to_fix, head} + (if has("error") then {error} else {} end) + (if has("list") then {list} else {} end))
        elif $l.event == "told" then .by[$l.attempt].told[$l.about // "link"] = ($l | {at, to, sent})
        elif $l.event == "launch-failed" then .by[$l.attempt].launch_failed = $l.at
        else . end)
    | [.order[] as $a | .by[$a]]' "$file"
}

# fm_review_link_find <data> <builder> <round>: print the attempt id of the
# latest proven review of that build and round with no findings handed over;
# exit 1 when there is none, 2 (printing them) when the latest is not proven.
fm_review_link_find() {
  local view row link attempt
  view=$(fm_review_links_view "$1") || return 1
  row=$(jq -nr --argjson v "$view" --arg b "$2" --argjson r "$3" '
    [$v[] | select(.kind == "review" and .launch_failed == null and (.builder == $b or ((.candidates // []) | index($b))) and (.round == $r or .round == null) and (.findings == null))]
    | if length == 0 then empty else last | "\(.link)\t\(.attempt)" end') || return 1
  [ -n "$row" ] || return 1
  IFS=$'\t' read -r link attempt <<< "$row"
  printf '%s\n' "$attempt"
  [ "$link" = proven ] || return 2
}

# _fm_rp_relink <state> <data> <attempt-json> <pr>: re-prove one missing or
# ambiguous attempt; print the relinked object and succeed only for a unique
# proven match whose given head is known.
_fm_rp_relink() {
  local state=$1 data=$2 a=$3 pr=$4 head rtask rh rm hint of now kind
  head=$(jq -r '.head // ""' <<< "$a")
  [ -n "$head" ] || return 1
  rtask=$(jq -r '.reviewer.task // ""' <<< "$a")
  rh=$(jq -r '.reviewer.harness // ""' <<< "$a")
  rm=$(jq -r '.reviewer.model // ""' <<< "$a")
  kind=$(jq -r '.kind' <<< "$a")
  hint=$(jq -r '.builder // ""' <<< "$a")
  of=$(jq -r '.pr // ""' <<< "$a")
  [ -n "$of" ] || of=$pr
  [ -n "$of" ] || of=$hint
  [ -n "$of" ] || return 1
  now=$(fm_review_link_resolve "$state" "$data" "$kind" "$of" "$rtask" "$rh" "$rm") || return 1
  [ "$(jq -r .link <<< "$now")" = proven ] || return 1
  if [ -n "$hint" ] && [ "$(jq -r .builder <<< "$now")" != "$hint" ]; then return 1; fi
  # The head the reviewer was given must be the build's: in its own copy, and
  # held by the pull request's head now.
  local b wt now_head
  b=$(jq -r .builder <<< "$now")
  wt=$(_fm_rp_meta "$state/$b.meta" worktree)
  now_head=$(jq -r '.head // ""' <<< "$now")
  [ -n "$wt" ] && [ -n "$now_head" ] || return 1
  git -C "$wt" cat-file -e "$head^{commit}" 2>/dev/null || return 1
  git -C "$wt" merge-base --is-ancestor "$head" "$now_head" 2>/dev/null || return 1
  # The round it opened stays the round it was given.
  jq -c --argjson a "$a" '. + {round: ($a.round // .round)} | {builder, candidates, spec, pr, round, link, why}' <<< "$now"
}

# fm_review_proof_problems <state> <data> <task> <pr-url>: print one line per
# attempt that keeps this build from merging, re-proving what it can first
# ("RECOVERY" above); exit 0 when there is none, 1 when there is. Each line is
# `<kind> <attempt> by <reviewer>: <why>`.
fm_review_proof_problems() {
  local state=$1 data=$2 task=$3 pr=$4 view a attempt relinked out='' line
  view=$(fm_review_links_view "$data") || return 1
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    attempt=$(jq -r .attempt <<< "$a")
    if relinked=$(_fm_rp_relink "$state" "$data" "$a" "$pr") \
      && fm_review_link_append "$state" "$data" "$attempt" "$relinked" relinked >/dev/null; then
      continue
    fi
    line=$(jq -r '"\(.kind) \(.attempt) by \(.reviewer.task // "\(.reviewer.harness // "?")/\(.reviewer.model // "?")"): link \(.link): \(.why // "not proven")"' <<< "$a")
    out="$out$line"$'\n'
  done < <(jq -c --arg t "$task" --arg pr "$pr" '.[]
    | select(.link != "proven")
    | select(.builder == $t or ((.candidates // []) | index($t)) or ($pr != "" and .pr == $pr))' <<< "$view")
  view=$(fm_review_links_view "$data") || return 1
  # The latest proven review of each round must have had its findings handed over;
  # an earlier one of the same round was replaced by it.
  out="$out$(jq -r --arg t "$task" '
    [.[] | select(.kind == "review" and .link == "proven" and .builder == $t and .launch_failed == null)]
    | group_by(.round) | .[] | last | select(.findings == null)
    | "review \(.attempt) by \(.reviewer.task): its findings of round \(.round) were never handed over (bin/fm-session-runner.sh review \($t) <findings-file> --review \(.reviewer.task))"' <<< "$view")"
  out=$(printf '%s' "$out" | grep . || true)
  [ -n "$out" ] || return 0
  printf '%s\n' "$out"
  return 1
}

# fm_review_proof_fc_get <state> <id> <key>: the fix-check record's value as
# this version reads it ("THE HOLD" above). <file> is chosen as
# bin/fm-fix-check-lib.sh's _fm_fc_rec does.
fm_review_proof_fc_file() {
  local two="${1%/}/$2.fix-check"
  if [ -f "${1%/}/$2.fix-check-one" ] && [ "$(_fm_rp_fc_raw "$two" required)" != 1 ]; then
    printf '%s/%s.fix-check-one\n' "${1%/}" "$2"
  else
    printf '%s\n' "$two"
  fi
}
_fm_rp_fc_raw() {  # <file> <key>: required and state through a hold's held_* keys
  local v
  case "$2" in
    required|state)
      if [ -n "$(_fm_rp_meta "$1" proof_hold)" ]; then
        v=$(_fm_rp_meta "$1" "held_$2")
        printf '%s\n' "$v"
        return 0
      fi ;;
  esac
  _fm_rp_meta "$1" "$2"
}
fm_review_proof_fc_get() { _fm_rp_fc_raw "$(fm_review_proof_fc_file "$1" "$2")" "$3"; }

_fm_rp_kv_write() {  # <file> <key=value>...
  local rec=$1 tmp kv
  shift
  tmp=$(mktemp "$rec.tmp.XXXXXX") || return 1
  {
    [ -f "$rec" ] && awk -F= -v keys="$(for kv in "$@"; do printf '%s ' "${kv%%=*}"; done)" '
      BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
      !($1 in drop)' "$rec"
    for kv in "$@"; do printf '%s\n' "$kv"; done
  } > "$tmp" && mv -f "$tmp" "$rec" && return 0
  rm -f "$tmp"
  return 1
}

# fm_review_proof_hold <state> <id> <why> / fm_review_proof_release <state> <id>
fm_review_proof_hold() {
  local file="${1%/}/$2.fix-check" why
  why=$(printf '%s' "$3" | tr '\n' ' ' | cut -c1-400)
  if [ -n "$(_fm_rp_meta "$file" proof_hold)" ]; then
    _fm_rp_kv_write "$file" "proof_hold=$why"
  else
    _fm_rp_kv_write "$file" "held_required=$(_fm_rp_meta "$file" required)" "held_state=$(_fm_rp_meta "$file" state)" \
      required=1 state=error "proof_hold=$why"
  fi
}
fm_review_proof_release() {
  local file="${1%/}/$2.fix-check"
  [ -n "$(_fm_rp_meta "$file" proof_hold)" ] || return 0
  _fm_rp_kv_write "$file" "required=$(_fm_rp_meta "$file" held_required)" "state=$(_fm_rp_meta "$file" held_state)" \
    proof_hold= held_required= held_state=
}

# fm_review_link_report <config> <state> <data> <attempt> <link-json>
# [link|findings]: missing evidence for an attempt ("THE ARCHITECT" above)
# wakes firstmate and tells the spec's architect once per attempt and subject
# (sender id reviewlink-<attempt> or reviewfindings-<attempt>); the send is
# recorded as a "told" line, and an attempt already told of that subject is
# left alone. Without a board command, or when the send fails, the note goes
# to firstmate as a board-tell wake to send by hand.
fm_review_link_report() {
  local config=$1 state=$2 data=$3 attempt=$4 json=$5 about=${6:-link} why repo note cmd sent=0 id to
  if jq -e --arg a "$attempt" --arg about "$about" 'any(.[]; .attempt == $a and ((.told // {})[$about] != null))'     <<< "$(fm_review_links_view "$data")" >/dev/null 2>&1; then
    return 0
  fi
  repo=$(jq -r '[.spec // "" | capture("^[^/]+/(?<r>[^#]+)#") | .r][0] // ""' <<< "$json" 2>/dev/null) || repo=
  [ -n "$repo" ] || repo=$(jq -r '[.pr // "" | capture("^https?://[^/]+/[^/]+/(?<r>[^/]+)/") | .r][0] // ""' <<< "$json" 2>/dev/null) || repo=
  if [ "$about" = findings ]; then
    why=$(jq -r '"the findings of review round \(.round // "?") were never handed over"' <<< "$json")
    note="The review $attempt of $(jq -r '.builder // "?"' <<< "$json") was never handed over to its builder, so that build cannot merge until its findings are handed over (bin/fm-session-runner.sh review). Evidence: data/review-links.jsonl."
    id="reviewfindings-$(printf '%s' "$attempt" | tr -c 'A-Za-z0-9._-' '-')"
  else
    why=$(jq -r '"\(.link): \(.why // "")"' <<< "$json")
    note="The review $attempt could not be linked to the build it judges ($why), so that build cannot merge until the link is proven or the review is redone. Evidence: data/review-links.jsonl."
    id="reviewlink-$(printf '%s' "$attempt" | tr -c 'A-Za-z0-9._-' '-')"
  fi
  fm_wake_append check "review-$about:$attempt" "check: review-$about $attempt: $why" 2>/dev/null || true
  if [ -n "$repo" ]; then
    # shellcheck source=bin/fm-board-lib.sh
    declare -F fm_board_command >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/fm-board-lib.sh"
    cmd=$(fm_board_command "$config" 2>/dev/null) || cmd=
    if [ -n "$cmd" ] && "$cmd" tell --to "architect-$repo" "$note" --id "$id" >/dev/null 2>&1; then
      sent=1
    fi
  fi
  fm_review_link_append "$state" "$data" "$attempt" \
    "$(jq -cn --arg to "${repo:+architect-$repo}" --arg about "$about" --argjson sent "$sent" '{about: $about, to: (if $to == "" then null else $to end), sent: $sent}')" told >/dev/null || true
  to=the-spec-architect
  [ -z "$repo" ] || to=architect-$repo
  [ "$sent" = 1 ] || fm_wake_append check "board-tell:$id" "check: board-tell $id: tell $to: $note" 2>/dev/null || true
}

# fm_review_proof_report_problems <config> <state> <data> <problems>: tell the
# architect of each attempt fm_review_proof_problems printed, once each.
fm_review_proof_report_problems() {
  local config=$1 state=$2 data=$3 line attempt about json view
  view=$(fm_review_links_view "$data") || return 0
  while IFS= read -r line; do
    attempt=$(printf '%s\n' "$line" | awk '{ print $2 }')
    [ -n "$attempt" ] || continue
    about='link'
    case "$line" in *' were never handed over '*) about=findings ;; esac
    json=$(jq -c --arg a "$attempt" '[.[] | select(.attempt == $a)] | last // empty' <<< "$view")
    [ -n "$json" ] || continue
    fm_review_link_report "$config" "$state" "$data" "$attempt" "$json" "$about" || true
  done <<< "$4"
}

# fm_review_link_hold_named <state> <link-json>: an unproven link holds every
# build it names (its builder and candidates) at once, so a rollback before
# their merge check still refuses them.
fm_review_link_hold_named() {
  local state=$1 json=$2 t why
  why=$(jq -r '"review \(.reviewer.task) not linked: \(.link): \(.why // "")"' <<< "$json") || return 1
  while IFS= read -r t; do
    [ -n "$t" ] && [ -f "${state%/}/$t.meta" ] || continue
    fm_review_proof_hold "$state" "$t" "$why" || true
  done < <(jq -r '[.builder // empty] + (.candidates // []) | unique | .[]' <<< "$json")
}
