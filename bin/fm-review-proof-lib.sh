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
#   instructed true when the reviewer's launch brief named that head
# A later line with the same attempt and an `event` adds to it:
#   "relinked"  a missing or ambiguous link proven afterwards; carries builder,
#               candidates, spec, pr, round and link as now known. The head is
#               never replaced: only the head the reviewer was given counts.
#               A findings line's head must be that head: one that names
#               another head, or none, is Blocked, never used in its place.
#   "findings"  the attempt's findings were handed over: round, to_fix, head,
#               and list, the attempt whose handover was the round's one list
#               when several reviews were handed over together; for a fix
#               check, its verdict, with sum and prompt_sum, the sha256 of its
#               answer and prompt, findings_sum, of the round's critical
#               findings as they stood, ruling_sum, of the ruling that
#               narrowed it ("" for none), checked, the findings it judged,
#               and reviews, the build's reviews as they stood (a review asked
#               for later makes the pass stop counting); or error (to_fix
#               null) when it ended without one.
#   "told"      the architect was told of missing evidence: about (link, or
#               findings for a review whose findings were never handed over;
#               a line without it is about the link), to, sent (0 or 1).
#   "launch-failed" the spawn that wrote the first line failed before its
#               worker was committed: status. Such an attempt reviewed
#               nothing, so it neither blocks nor is asked for a handover.
#   "started"   its review.started ledger record was written (or the ledger
#               is off); an attempt without it gets the record at its next
#               relaunch or resumed check, so a restart between the launch and
#               the record loses nothing and writes nothing twice.
#   "landed"    the pull request it names merged (bin/fm-pr-merge.sh, after
#               the forge confirmed it, or fm_review_proof_problems, when the
#               forge shows another pull request of the task merged): pr.
#               A landed attempt is history: it
#               no longer blocks, and it is never evidence for a later pull
#               request of the same task.
#   "recorded"  a fix check's review.findings ledger record was written after
#               its findings line.
#   "answered"  a fix check's answer, before it was saved: sum, the sha256
#               of the answer, prompt_sum, of the prompt it answers, and
#               profile, the <harness>/<model> that gave it. A check a
#               restart cut short is taken up only on its own reviewer
#               profile, and uses a saved answer only when all three still
#               match; on another profile it is a new attempt.
#   "profile"   a relaunched review now runs on another harness or model:
#               harness, model. Each must be distinct from the build too.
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
# record), its model comes from another maker where both makers are known
# (from the model's name, else a harness that runs one maker's models), and
# otherwise both models are known, differ once their provider prefix, date and
# spelling are taken off, and run on another harness; else not-independent,
# which no later line can prove. A relaunch on another harness or model adds a
# "profile" line, and each profile must be distinct. The head is the reviewer's
# only when its launch brief named it (instructed: true).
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
# at the merge check that refused on it. So does a handover that keeps a
# build's hold because no pull request address is recorded for the build.
#
# THE HOLD. The merge check of a build with an unproven attempt writes a hold
# into state/<id>.fix-check, which the version before reads first: required=1,
# state=error, proof_hold=<why>, and the record's own required and state kept
# as held_required and held_state. The version before so refuses the merge;
# this version reads and writes required and state through held_* while a hold
# stands (bin/fm-fix-check-lib.sh), and a later merge check that finds every
# attempt proven lifts the hold and puts them back. The same hold is written
# when a review starts (bin/fm-spawn.sh), until its findings are handed over,
# and by a merge check that refuses a record the version before would read as
# a pass (proof_hold=verdict: ..., judged again at each merge check), so every
# refusal of this version is a refusal of the version before too.
# A fix check's pass is itself written behind the same hold
# (proof_hold=verdict: a pass waits ..., bin/fm-fix-check-lib.sh _fm_fc_pass),
# so the version before never reads a pass this version has not judged in
# full at merge time; the merge check, or a handover whose full verdict is
# clear, lifts it. When a hold is lifted and no fix check is required but a
# clean last round was judged at a head (fm_review_proof_problems'
# `reviewed-head`), the record is pinned instead of emptied
# (fm_review_proof_pin): required=1, state=pass, pass_head=<that head>,
# proof_hold=reviewed: ..., the record's own values kept as held_*. The
# version before then merges only that head; this version reads no fix check
# required, and a new hold on a pinned record sets state=error again.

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
# FM_RP_FORGE_CROSS is left as the forge's isCrossRepository for it: true
# when the head branch lives in another repository (a fork), false when in
# the pull request's own, empty when the forge did not say; and
# FM_RP_FORGE_OUT as what it printed, for a caller that ran it without a
# subshell to keep both.
_fm_rp_forge_head() {
  local out
  FM_RP_FORGE_CROSS='' FM_RP_FORGE_OUT=''
  if declare -F fm_run_timed >/dev/null; then
    out=$(fm_run_timed "${FM_REVIEW_PROOF_GH_SECS:-30}" gh pr view "$1" --json headRefName,headRefOid,isCrossRepository --jq '[.headRefName, .headRefOid, (.isCrossRepository | tostring)] | @tsv' 2>/dev/null) || return 1
  else
    out=$(gh pr view "$1" --json headRefName,headRefOid,isCrossRepository --jq '[.headRefName, .headRefOid, (.isCrossRepository | tostring)] | @tsv' 2>/dev/null) || return 1
  fi
  [[ "$out" != *$'\n'* && "$out" == *$'\t'* ]] || return 1
  case "$out" in *$'\t'*$'\t'*) FM_RP_FORGE_CROSS=${out##*$'\t'}; out=${out%$'\t'*} ;; esac
  case "$FM_RP_FORGE_CROSS" in true|false|'') ;; *) FM_RP_FORGE_CROSS= ;; esac
  printf '%s' "${out#*$'\t'}" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' || return 1
  [ -n "${out%%$'\t'*}" ] || return 1
  FM_RP_FORGE_OUT=$out
  printf '%s\n' "$out"
}

# _fm_rp_forge_state <pr-url>: the pull request's state on the forge (OPEN,
# CLOSED or MERGED); fails when it cannot be read.
_fm_rp_forge_state() {
  local out
  if declare -F fm_run_timed >/dev/null; then
    out=$(fm_run_timed "${FM_REVIEW_PROOF_GH_SECS:-30}" gh pr view "$1" --json state --jq .state 2>/dev/null) || return 1
  else
    out=$(gh pr view "$1" --json state --jq .state 2>/dev/null) || return 1
  fi
  case "$out" in OPEN|CLOSED|MERGED) printf '%s\n' "$out" ;; *) return 1 ;; esac
}

# _fm_rp_spec_key <spec>: a spec as owner/repo#n, from that form or the
# issue's URL; anything else as it is.
_fm_rp_spec_key() {
  printf '%s\n' "$1" | sed -E 's#^https://github\.com/([^/]+/[^/]+)/issues/([0-9]+).*$#\1\#\2#' | tr '[:upper:]' '[:lower:]'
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

# _fm_rp_family <model>: the model's name without its provider prefix, date
# or bracketed suffix, lower case, so two spellings of one model compare
# equal; empty when the model is not known.
_fm_rp_family() {
  local m
  m=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$m" in '' | default) return 0 ;; esac
  m=${m##*/}
  m=${m%%\[*}
  m=${m%%:*}
  printf '%s\n' "$m" | sed -E 's/-(20[0-9]{6}|latest)$//'
}

# _fm_rp_vendor <harness> <model>: who makes the model the reviewer or build
# runs, from the model's name when it says, else from a harness that runs one
# vendor's models only; empty when neither tells.
_fm_rp_vendor() {
  case "$(_fm_rp_family "$2")" in
    claude* | opus* | sonnet* | haiku* | fable*) printf 'anthropic\n'; return 0 ;;
    gpt* | o[0-9]* | codex*) printf 'openai\n'; return 0 ;;
    gemini*) printf 'google\n'; return 0 ;;
    grok*) printf 'xai\n'; return 0 ;;
    kimi*) printf 'moonshot\n'; return 0 ;;
  esac
  case "$1" in
    claude) printf 'anthropic\n' ;;
    codex) printf 'openai\n' ;;
    gemini) printf 'google\n' ;;
    grok) printf 'xai\n' ;;
    kimi) printf 'moonshot\n' ;;
  esac
}

# fm_review_proof_independent <state> <data> <builder> <reviewer-task>
# <harness> <model>: succeed when the reviewer is distinct ("PROOF" above);
# else print why and fail.
fm_review_proof_independent() {
  local state=$1 data=$2 builder=$3 rtask=$4 rh=$5 rm=$6 profiles h m path rv bv rf bf
  [ "$rtask" != "$builder" ] || { printf 'the reviewer is the build itself\n'; return 1; }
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
  rf=$(_fm_rp_family "$rm")
  rv=$(_fm_rp_vendor "$rh" "$rm")
  while IFS=$'\t' read -r h m; do
    [ -n "$h" ] || continue
    bf=$(_fm_rp_family "$m")
    bv=$(_fm_rp_vendor "$h" "$m")
    # Two makers known: they must differ, so a second spelling, another size
    # or another runner of the build's own maker is not an independent eye.
    if [ -n "$rv" ] && [ -n "$bv" ]; then
      [ "$rv" != "$bv" ] || { printf 'the reviewer runs %s, from %s, the maker of a model the build was launched on (%s/%s)\n' "${rm:-$rh}" "$rv" "$h" "${m:-default}"; return 1; }
      continue
    fi
    # A maker unknown: both models must be known and differ, on another harness.
    if [ -z "$rf" ] || [ -z "$bf" ] || [ "$h" = "$rh" ] || [ "$rf" = "$bf" ]; then
      printf 'the reviewer (%s/%s) cannot be shown to differ from the build (%s/%s)\n' "$rh" "${rm:-default}" "$h" "${m:-default}"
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
  elif ! _fm_rp_forge_head "$pr" > /dev/null; then
    link=missing why="the head of $pr could not be read from the forge"
    builder=$hint cands=$hint
  else
    forge=$FM_RP_FORGE_OUT
    branch=${forge%%$'\t'*} head=${forge#*$'\t'}
    repo=$(_fm_rp_repo "$pr")
    cands=$(_fm_rp_candidates "$state" "$branch" "$repo" "$rtask")
    n=$(printf '%s' "$cands" | grep -c .)
    if [ -z "$hint" ] && [ "$n" = 1 ] && [ "$FM_RP_FORGE_CROSS" != false ]; then
      # A branch name proves the build only for a head in the pull
      # request's own repository: a fork's branch of the same name, or a
      # forge that does not say, is attributed to no build here.
      link=missing cands=''
      why="$pr's head branch $branch is $([ "$FM_RP_FORGE_CROSS" = true ] && printf 'in a fork' || printf 'not shown to be in %s' "$repo"), so its name proves no build of this home"
    elif [ -z "$hint" ] && [ "$n" = 1 ] && [ -n "$(_fm_rp_meta "$state/$cands.meta" pr)" ] && [ "$(_fm_rp_meta "$state/$cands.meta" pr)" != "$pr" ]; then
      link=missing
      why="the ship task on $pr's branch $branch, $cands, records another pull request ($(_fm_rp_meta "$state/$cands.meta" pr)), so the review is attributed to no build"
      cands=''
    elif [ "$n" -gt 1 ]; then
      # A task named in the brief never settles two builds on one branch.
      link=ambiguous why="$n ship tasks of this home are on $pr's branch $branch: $(printf '%s' "$cands" | paste -sd ' ' -)"
    elif [ -n "$hint" ] && ! printf '%s\n' "$cands" | grep -qxF "$hint"; then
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
  # The build's own spec is the authority: a review naming another spec is
  # attributed to no build, and the spec its link carries is the build's.
  if [ -n "$builder" ] && [ -f "$state/$builder.meta" ] && [ -n "$(_fm_rp_meta "$state/$builder.meta" spec)" ]; then
    if [ -n "$spec" ] && [ "$(_fm_rp_spec_key "$spec")" != "$(_fm_rp_spec_key "$(_fm_rp_meta "$state/$builder.meta" spec)")" ]; then
      link=missing why="the review names spec $spec, but $builder is the build of spec $(_fm_rp_meta "$state/$builder.meta" spec), so it is attributed to no build"
      builder='' cands=''
    else
      spec=$(_fm_rp_meta "$state/$builder.meta" spec)
    fi
  fi
  if [ -n "$builder" ] && [ -f "$state/$builder.meta" ]; then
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
        elif $l.event == "findings" then .by[$l.attempt].findings = ($l | del(.v, .attempt, .event))
        elif $l.event == "told" then .by[$l.attempt].told[$l.about // "link"] = ($l | {at, to, sent})
        elif $l.event == "launch-failed" then .by[$l.attempt].launch_failed = $l.at
        elif $l.event == "started" then .by[$l.attempt].started = $l.at
        elif $l.event == "recorded" then .by[$l.attempt].recorded = $l.at
        elif $l.event == "landed" then .by[$l.attempt].landed = ($l | {at, pr})
        elif $l.event == "answered" then .by[$l.attempt].answered = ($l | {at, sum, prompt_sum, profile})
        elif $l.event == "profile" then .by[$l.attempt].profiles = ((.by[$l.attempt].profiles // []) + [$l | {at, harness, model}])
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
  # Only a head the reviewer was told to read (its launch brief named it).
  [ "$(jq -r '.instructed // false' <<< "$a")" = true ] || return 1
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
# `<kind> <attempt> by <reviewer>: <why>`. What keeps a build back:
#   - an attempt naming it or its pull request whose link is not proven (an
#     attempt whose launch failed reviewed nothing and is left out);
#   - a proven review of it whose findings were never handed over, one that
#     judged another pull request, or one whose reviewer (any profile it ran
#     on) is no longer distinct from the build;
#   An attempt whose pull request landed (a "landed" line) is history and
#   is left out of all of these, so a later pull request of the same task is
#   judged only on its own evidence; another pull request of the task that
#   the forge shows merged gets its "landed" lines here first, so one merged
#   by a queue or outside bin/fm-pr-merge.sh is history too;
#   - a last handed-over round that was clean (nothing to fix) at a head the
#     pull request has since moved past with anything but clean merges of
#     its base branch, each judged by its tree (_fm_rp_only_base_merges), or
#     with no head fixed in its link, or whose findings line names another
#     head than its link's, or none;
#   - a review worker of this home whose task record names the build or its
#     pull request (review_of_task=, review_of=) but has no link line: one
#     that started before reviews were linked. It gets a link line,
#     `<task>@legacy`, missing and legacy, and blocks like any unproven one;
#     handing its findings over with `bin/fm-session-runner.sh review <build>
#     <file> --review <its task>` proves it from its own task record (the
#     head it read stays unknown), or the worker is cleaned up once its
#     findings were handed over before.
# When nothing keeps the build back and its last handed-over round was clean,
# the one line printed is `reviewed-head <sha>`: the full pull request head
# that clean round was judged against on the forge read above (the head it
# read, or that head with only clean base merges on top). The merge check
# binds the merge to exactly that head, so a push after this judgment, or a
# branch update by the merge itself, makes the forge refuse until the new
# head is judged again.
fm_review_proof_problems() {
  local state=$1 data=$2 task=$3 pr=$4 view a attempt relinked out='' line rtask rh rm why meta latest lhead fhead forge phead wt reviewed='' opr
  view=$(fm_review_links_view "$data") || return 1
  # Another pull request of this task that the forge shows merged is history
  # even when bin/fm-pr-merge.sh did not see it land (a merge queue that took
  # it later, or a merge made outside it): its attempts get their "landed"
  # line now. One whose state cannot be read, or that is still open or was
  # closed unmerged, is left as it is and keeps blocking below.
  if [ -n "$pr" ]; then
    while IFS= read -r opr; do
      [ -n "$opr" ] || continue
      [ "$(_fm_rp_forge_state "$opr" 2>/dev/null)" = MERGED ] || continue
      fm_review_link_landed "$state" "$data" "$task" "$opr" || true
    done < <(jq -r --arg t "$task" --arg pr "$pr" '[.[] | select(.landed == null and (.pr // "") != "" and .pr != $pr
      and (.builder == $t or ((.candidates // []) | index($t))))] | map(.pr) | unique | .[]' <<< "$view")
    view=$(fm_review_links_view "$data") || return 1
  fi
  # Review workers of this home that name the build and were never linked get
  # a link line now, legacy and missing, so they block, are told to the
  # architect once, and can be handed over like any other review.
  for meta in "${state%/}"/*.meta; do
    [ -f "$meta" ] || continue
    rtask=${meta##*/}; rtask=${rtask%.meta}
    [ "$rtask" != "$task" ] || continue
    [ "$(_fm_rp_meta "$meta" review_of_task)" = "$task" ] || { [ -n "$pr" ] && [ "$(_fm_rp_meta "$meta" review_of)" = "$pr" ]; } || continue
    # Only a link line of that reviewer that names this build, and whose
    # launch did not fail, accounts for it.
    jq -e --arg r "$rtask" --arg t "$task" --arg pr "$pr" 'any(.[]; .kind == "review" and .reviewer.task == $r and .launch_failed == null
      and (.builder == $t or ((.candidates // []) | index($t)) or ($pr != "" and .pr == $pr)))' <<< "$view" >/dev/null 2>&1 && continue
    fm_review_link_append "$state" "$data" "$rtask@legacy" "$(jq -cn --arg r "$rtask" --arg t "$task" --arg pr "$pr" \
      --arg h "$(_fm_rp_meta "$meta" harness)" --arg m "$(_fm_rp_meta "$meta" model)" --arg spec "$(_fm_rp_meta "$state/$task.meta" spec)" '
      def n: if . == "" or . == "default" then null else . end;
      {kind: "review", reviewer: {task: $r, harness: ($h | n), model: ($m | n)}, builder: $t, candidates: [$t], spec: ($spec | n),
       pr: ($pr | n), head: null, round: null, link: "missing", legacy: true, instructed: false,
       why: "it started before reviews were linked, so nothing shows which head it read or that its findings were handed over; hand them over with bin/fm-session-runner.sh review \($t) <findings-file> --review \($r), or clean the worker up once they were"}')" >/dev/null \
      || out="${out}review $rtask@legacy by $rtask: link missing: it started before reviews were linked, and its link line could not be recorded in data/review-links.jsonl, so it blocks until that file can be written and its findings are handed over"$'\n'
  done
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
    | select(.link != "proven" and .launch_failed == null and .landed == null)
    | select(.builder == $t or ((.candidates // []) | index($t)) or ($pr != "" and .pr == $pr))' <<< "$view")
  view=$(fm_review_links_view "$data") || return 1
  # Every proven review of this build, each with its findings handed over, of
  # this pull request, by a reviewer still distinct on every profile it ran on.
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    attempt=$(jq -r .attempt <<< "$a")
    rtask=$(jq -r '.reviewer.task // "?"' <<< "$a")
    if [ "$(jq -r '.findings == null' <<< "$a")" = true ]; then
      out="${out}review $attempt by $rtask: its findings of round $(jq -r '.round // "?"' <<< "$a") were never handed over (bin/fm-session-runner.sh review $task <findings-file> --review $rtask)"$'\n'
    fi
    if [ -n "$pr" ] && [ "$(jq -r '.pr // ""' <<< "$a")" != "" ] && [ "$(jq -r .pr <<< "$a")" != "$pr" ]; then
      out="${out}review $attempt by $rtask: it judged $(jq -r .pr <<< "$a"), not this pull request $pr"$'\n'
    fi
    while IFS=$'\t' read -r rh rm; do
      why=$(fm_review_proof_independent "$state" "$data" "$task" "$rtask" "$rh" "$rm") \
        || out="${out}review $attempt by $rtask: its reviewer is not distinct from the build: $why"$'\n'
    done < <(jq -r '[.reviewer] + (.profiles // []) | .[] | "\(.harness // "")\t\(.model // "")"' <<< "$a")
  done < <(jq -c --arg t "$task" '.[] | select(.kind == "review" and .link == "proven" and .builder == $t and .launch_failed == null and .landed == null)' <<< "$view")
  # A clean last round holds only for the head it read.
  latest=$(jq -c --arg t "$task" '[.[] | select(.kind == "review" and .link == "proven" and .builder == $t and .landed == null and .findings != null and .findings.round != null)]
    | sort_by(.findings.round) | last // empty' <<< "$view")
  if [ -n "$latest" ] && [ "$(jq -r '.findings.to_fix' <<< "$latest")" = 0 ] && [ -n "$pr" ]; then
    # The head fixed in the link is the only head the clean round holds for.
    lhead=$(jq -r '.head // ""' <<< "$latest")
    fhead=$(jq -r '.findings.head // ""' <<< "$latest")
    attempt=$(jq -r .attempt <<< "$latest")
    if [ -z "$lhead" ]; then
      out="${out}review $attempt by $(jq -r .reviewer.task <<< "$latest"): its round $(jq -r .findings.round <<< "$latest") was clean, but no head it read is recorded in its link, so nothing shows it read the pull request's head; hand over a review of that head"$'\n'
    elif [ "$fhead" != "$lhead" ]; then
      out="${out}review $attempt by $(jq -r .reviewer.task <<< "$latest"): its round $(jq -r .findings.round <<< "$latest") was clean, but its findings record names head ${fhead:-(none)} while its link fixed $lhead; hand over a review of the pull request's head"$'\n'
    else
      if ! forge=$(_fm_rp_forge_head "$pr"); then
        out="${out}review $attempt by $(jq -r .reviewer.task <<< "$latest"): the pull request's head could not be read to compare with the head ${lhead:0:12} its clean round read"$'\n'
      else
        phead=${forge#*$'\t'}
        wt=$(_fm_rp_meta "$state/$task.meta" worktree)
        if [ "$phead" != "$lhead" ] && ! { [ -n "$wt" ] && git -C "$wt" cat-file -e "$phead^{commit}" 2>/dev/null \
          && _fm_rp_only_base_merges "$wt" "$lhead" "$phead" "$(_fm_rp_meta "$state/$task.meta" base_branch)"; }; then
          out="${out}review $attempt by $(jq -r .reviewer.task <<< "$latest"): its round $(jq -r .findings.round <<< "$latest") was clean at $lhead, but the pull request is at $phead with changes no review read; hand over a review of that head"$'\n'
        else
          reviewed=$phead
        fi
      fi
    fi
  fi
  out=$(printf '%s' "$out" | grep . || true)
  if [ -z "$out" ]; then
    [ -z "$reviewed" ] || printf 'reviewed-head %s\n' "$reviewed"
    return 0
  fi
  printf '%s\n' "$out"
  return 1
}

# _fm_rp_only_base_merges <worktree> <from> <to> [<base-branch>]: succeed
# when <to> is <from> with only the base branch merged in: <from> is an
# ancestor of <to>, every commit on the first-parent line from <to> back to
# <from> is a merge, each of its other parents is on the base branch (the
# task's base_branch, else origin's default, else main or master, as the
# local copy knows it), and the merge is judged by its tree: it has exactly
# two parents, `git merge-tree --write-tree` on them reports no conflict, and
# the tree it writes is exactly the merge commit's tree. A conflict, a third
# parent, a different tree (an edit of its own, or a reviewed change thrown
# away even where every file matches one parent), a git without
# --write-tree (before 2.38), a merge of any other branch, or a base that
# cannot be read, fails, so the round needs a review of the new head.
_fm_rp_only_base_merges() {
  local wt=$1 from=$2 to=$3 branch=${4:-} c tip='' line mtree
  local -a refs=() row=()
  git -C "$wt" merge-base --is-ancestor "$from" "$to" 2>/dev/null || return 1
  if [ -z "$branch" ]; then
    branch=$(git -C "$wt" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || branch=
    branch=${branch#origin/}
  fi
  if [ -n "$branch" ]; then
    refs=("refs/remotes/origin/$branch" "refs/heads/$branch")
  else
    refs=(refs/remotes/origin/main refs/remotes/origin/master refs/heads/main refs/heads/master)
  fi
  for c in "${refs[@]}"; do
    tip=$(git -C "$wt" rev-parse --verify --quiet "$c^{commit}" 2>/dev/null) && [ -n "$tip" ] && break
    tip=
  done
  [ -n "$tip" ] || return 1
  while read -r line; do
    [ -n "$line" ] || continue
    read -ra row <<< "$line"
    [ "${#row[@]}" -eq 3 ] || return 1
    git -C "$wt" merge-base --is-ancestor "${row[2]}" "$tip" 2>/dev/null || return 1
    mtree=$(git -C "$wt" merge-tree --write-tree "${row[1]}" "${row[2]}" 2>/dev/null) || return 1
    mtree=${mtree%%$'\n'*}
    [ -n "$mtree" ] && [ "$mtree" = "$(git -C "$wt" rev-parse --verify --quiet "${row[0]}^{tree}" 2>/dev/null)" ] || return 1
  done < <(git -C "$wt" rev-list --first-parent --parents "$from..$to" 2>/dev/null || printf 'x\n')
  return 0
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

_fm_rp_kv_write() {  # <file> <key=value>...: fails on a record that is not a plain file
  local rec=$1 tmp kv
  shift
  [ ! -e "$rec" ] || [ -f "$rec" ] || return 1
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
# _fm_rp_hold_kvs, _fm_rp_release_kvs and _fm_rp_pin_kvs print, one per line,
# the keys each writes, so the handover can write one of them and lift its
# own marker in the same replacement of the record ("THE HANDOVER" below).
_fm_rp_hold_kvs() {  # <file> <why>
  local file=$1 why held
  why=$(printf '%s' "$2" | tr '\n' ' ' | cut -c1-400)
  held=$(_fm_rp_meta "$file" proof_hold)
  if [ -n "$held" ]; then
    case "$held" in
      # A pinned record reads as a pass to the version before: a hold makes it
      # an error again, keeping what the pin kept.
      reviewed:*) printf '%s\n' required=1 state=error pass_head= "proof_hold=$why" ;;
      *) printf '%s\n' "proof_hold=$why" ;;
    esac
  else
    printf '%s\n' "held_required=$(_fm_rp_meta "$file" required)" "held_state=$(_fm_rp_meta "$file" state)" \
      required=1 state=error "proof_hold=$why"
  fi
  # A hold written while a handover runs stands on its own: the handover no
  # longer lifts it as the hold it made itself.
  [ -z "$(_fm_rp_meta "$file" handover_round)" ] || printf 'handover_own=\n'
}
_fm_rp_release_kvs() {  # <file>
  local file=$1
  [ -n "$(_fm_rp_meta "$file" proof_hold)" ] || return 0
  printf '%s\n' "required=$(_fm_rp_meta "$file" held_required)" "state=$(_fm_rp_meta "$file" held_state)" \
    proof_hold= held_required= held_state=
  if grep -q '^held_pass_head=' "$file" 2>/dev/null; then
    printf '%s\n' "pass_head=$(_fm_rp_meta "$file" held_pass_head)" held_pass_head=
  fi
}
_fm_rp_pin_kvs() {  # <state> <id> <reviewed-head>
  local file="${1%/}/$2.fix-check" head=$3 hreq hstate hpass
  if [ -z "$head" ] || [ "$(fm_review_proof_fc_get "$1" "$2" required)" = 1 ] \
    || [ "$(_fm_rp_fc_raw "${1%/}/$2.fix-check-one" required)" = 1 ]; then
    _fm_rp_release_kvs "$file"
    return
  fi
  if [ -n "$(_fm_rp_meta "$file" proof_hold)" ]; then
    hreq=$(_fm_rp_meta "$file" held_required); hstate=$(_fm_rp_meta "$file" held_state)
    if grep -q '^held_pass_head=' "$file" 2>/dev/null; then hpass=$(_fm_rp_meta "$file" held_pass_head)
    else hpass=$(_fm_rp_meta "$file" pass_head); fi
  else
    hreq=$(_fm_rp_meta "$file" required); hstate=$(_fm_rp_meta "$file" state); hpass=$(_fm_rp_meta "$file" pass_head)
  fi
  printf '%s\n' "held_required=$hreq" "held_state=$hstate" "held_pass_head=$hpass" \
    required=1 state=pass "pass_head=$head" "proof_hold=reviewed: the clean last round was judged at $head; the version before merges only that head"
}
_fm_rp_kvs_write() {  # <file> <kvs, one per line>: nothing to write succeeds
  local -a kvlist=()
  local kv
  while IFS= read -r kv; do [ -z "$kv" ] || kvlist+=("$kv"); done <<< "$2"
  [ "${#kvlist[@]}" -gt 0 ] || return 0
  _fm_rp_kv_write "$1" "${kvlist[@]}"
}
fm_review_proof_hold() {
  local file="${1%/}/$2.fix-check"
  _fm_rp_kvs_write "$file" "$(_fm_rp_hold_kvs "$file" "$3")"
}
# A record a handover is still writing is left alone (and this fails): only
# the handover's own last write lifts its hold ("THE HANDOVER" below).
fm_review_proof_release() {
  local file="${1%/}/$2.fix-check"
  [ -z "$(_fm_rp_meta "$file" handover_round)" ] || return 1
  _fm_rp_kvs_write "$file" "$(_fm_rp_release_kvs "$file")"
}

# fm_review_proof_pin <state> <id> <reviewed-head>: lift the build's hold, if
# any, leaving the clean last round's head pinned for the version before
# ("THE HOLD" above): only when no fix check is required in either record,
# else this is fm_review_proof_release. It too leaves a record a handover is
# still writing alone, and fails.
fm_review_proof_pin() {
  local file="${1%/}/$2.fix-check"
  [ -z "$(_fm_rp_meta "$file" handover_round)" ] || return 1
  _fm_rp_kvs_write "$file" "$(_fm_rp_pin_kvs "$1" "$2" "$3")"
}

# THE HANDOVER. A review round's handover (bin/fm-session-runner-lib.sh
# fm_session_runner_review) makes its first write the hold the version before
# refuses, and lifts it only in its last write, so a handover cut off after
# any write leaves both versions refusing the merge. The first write
# (fm_review_proof_handover_begin) puts into state/<id>.fix-check, in one
# replacement of the record, a hold when none stands (the record's own
# required and state kept as held_*, as "THE HOLD" says, and
# proof_hold=handover: ...), or a hold over a pin (as fm_review_proof_hold
# does), and the marker: handover_round=<n> (the round being handed over),
# handover_sum=<sha256 of the findings file>, handover_own=1 when the hold is
# the handover's own (none stood before), and, once the round's one list is
# known, handover_list=<its review attempts, or none> and
# handover_lead=<the attempt that stands for the list>, or
# handover_list=replace:<attempt> for a review replacing a clean last
# round's proof. The version before reads only required=1 and state=error
# from it, and refuses.
# While the marker stands, the merge check refuses before anything else,
# fm_review_proof_release and fm_review_proof_pin leave the record alone, and
# a hold written by anyone else clears handover_own, so the handover never
# lifts a hold it did not make. A handover run again finds the marker, takes
# up that round, and must be given the same findings file; reviews of its
# list whose findings are already recorded for the round get no second line.
# A handover refused before it records a review's findings takes its marker
# back in one write (fm_review_proof_handover_undo): its own hold is lifted
# into the record's own values, a hold that stood stays (a pin stays a hold
# with handover-refused text, judged again by the merge check). Its last
# write (fm_review_proof_lift_apply) applies what the lift decided
# (fm_review_proof_lift_decide): a pin, a release, a hold with its reason, or
# the hold kept, in the same replacement that removes every handover_* key,
# so the pin is on disk before, never after, the hold goes.

# fm_review_proof_handover_round <state> <id>: the round a handover cut off
# before it finished is handing over, or nothing.
fm_review_proof_handover_round() { _fm_rp_meta "${1%/}/$2.fix-check" handover_round; }
fm_review_proof_handover_get() { _fm_rp_meta "${1%/}/$2.fix-check" "handover_$3"; }

# fm_review_proof_handover_begin <state> <id> <round> <findings-sum>
fm_review_proof_handover_begin() {
  local file="${1%/}/$2.fix-check" held why
  why="handover: review round $3 of $2 is being handed over and has not finished"
  held=$(_fm_rp_meta "$file" proof_hold)
  if [ -z "$held" ]; then
    _fm_rp_kv_write "$file" "held_required=$(_fm_rp_meta "$file" required)" "held_state=$(_fm_rp_meta "$file" state)" \
      required=1 state=error "proof_hold=$why" "handover_round=$3" "handover_sum=$4" handover_own=1 handover_list= handover_lead=
  else
    case "$held" in
      reviewed:*) _fm_rp_kv_write "$file" required=1 state=error pass_head= "proof_hold=$why" \
        "handover_round=$3" "handover_sum=$4" handover_own= handover_list= handover_lead= ;;
      *) _fm_rp_kv_write "$file" "handover_round=$3" "handover_sum=$4" handover_own= handover_list= handover_lead= ;;
    esac
  fi
}

# fm_review_proof_handover_list <state> <id> <list> [<lead>]
fm_review_proof_handover_list() {
  _fm_rp_kv_write "${1%/}/$2.fix-check" "handover_list=$3" "handover_lead=${4:-}"
}

_FM_RP_HANDOVER_CLEAR='handover_round=
handover_sum=
handover_own=
handover_list=
handover_lead='

# fm_review_proof_handover_undo <state> <id>
fm_review_proof_handover_undo() {
  local file="${1%/}/$2.fix-check" kvs='' held
  [ -n "$(_fm_rp_meta "$file" handover_round)" ] || return 0
  held=$(_fm_rp_meta "$file" proof_hold)
  if [ "$(_fm_rp_meta "$file" handover_own)" = 1 ]; then
    kvs=$(_fm_rp_release_kvs "$file")
  elif [ "${held#handover:}" != "$held" ]; then
    kvs="proof_hold=handover refused: review round $(_fm_rp_meta "$file" handover_round) of $2 was not handed over; its merge check judges its evidence again"
  fi
  _fm_rp_kvs_write "$file" "$(printf '%s\n' "$kvs" | grep -v '^handover_')
$_FM_RP_HANDOVER_CLEAR"
}

# fm_review_proof_lift <config> <state> <data> <id> <meta> <pr-url>: lift the
# build's hold, for a caller other than the merge check (the handover), only
# when nothing keeps the build back: every review attempt naming it is
# proven and handed over (fm_review_proof_problems), and, when its fix check
# is required, the full verdict at the pull request's current head finds
# every finding Fixed or Accepted with a proven pass recorded for that head.
# Anything else, a head that cannot be read included, keeps the hold.
# When nothing is required and the last round was clean, the hold is lifted
# into a pin of the head that round was judged at (fm_review_proof_pin), and
# a build with no hold is pinned the same way.
# With no pull request address the hold is kept before any other check,
# whether or not a fix check is required, because nothing can then show
# which head the reviews read: its proof_hold= text says so, and the reason
# is left in FM_RP_LIFT_WHY for the caller to show and report (empty for
# every other refusal of a build already held).
# A build with no hold is never left unprotected: when it has no address but
# has handed-over review evidence, when its review evidence keeps it back, or
# when the pin cannot be written, a hold is written instead, the reason is
# left in FM_RP_LIFT_WHY, and the call fails. FM_RP_LIFT_NOADDR is 1 when the
# reason is the missing address (the one the architect is told of, about
# "handover"); any other reason only wakes firstmate.
# It is fm_review_proof_lift_decide, which writes no fix-check record and
# leaves the decision in FM_RP_LIFT_KVS (a build whose hold the handover made
# itself is decided as a build with no hold), then fm_review_proof_lift_apply,
# its one write, which also removes a handover's marker ("THE HANDOVER").
# shellcheck disable=SC2034 # FM_RP_LIFT_NOADDR is read by bin/fm-session-runner-lib.sh
fm_review_proof_lift_decide() {
  local config=$1 state=$2 data=$3 id=$4 meta=$5 pr=$6 head file="$2/$4.fix-check"
  local rv
  FM_RP_LIFT_WHY='' FM_RP_LIFT_NOADDR='' FM_RP_LIFT_KVS='' FM_RP_LIFT_PINNED=''
  if [ -z "$(_fm_rp_meta "$file" proof_hold)" ] || [ "$(_fm_rp_meta "$file" handover_own)" = 1 ]; then
    # Nothing to lift; a clean last round judged at a head is still pinned
    # for the version before ("THE HOLD" above). When that cannot be done -
    # no pull request address for a build with handed-over review evidence,
    # review evidence that keeps the build back, or a pin that cannot be
    # written - a hold is written instead, so the version before is never
    # left with neither a hold nor a pin.
    local view
    if [ -z "$pr" ]; then
      view=$(fm_review_links_view "$data" 2>/dev/null) || view='[]'
      if ! jq -e --arg t "$id" 'any(.[]; .kind == "review" and .builder == $t and .landed == null and .findings != null)' <<< "$view" >/dev/null 2>&1; then
        FM_RP_LIFT_KVS=$(_fm_rp_release_kvs "$file")
        return 0
      fi
      FM_RP_LIFT_NOADDR=1
      FM_RP_LIFT_WHY="no pull request address is recorded for $id, so the head its reviews read cannot be checked; record the address (pr= in its task record) and hand the review over again, or run its merge check"
    elif ! rv=$(fm_review_proof_problems "$state" "$data" "$id" "$pr" 2>/dev/null); then
      FM_RP_LIFT_WHY="$id's review evidence keeps it back: $(printf '%s' "$rv" | head -n 3 | tr '\n' ' ')run its merge check once that is settled"
    else
      rv=$(printf '%s\n' "$rv" | sed -n 's/^reviewed-head //p' | head -n 1)
      if [ -z "$rv" ]; then
        FM_RP_LIFT_KVS=$(_fm_rp_release_kvs "$file")
        return 0
      fi
      FM_RP_LIFT_KVS=$(_fm_rp_pin_kvs "$state" "$id" "$rv")
      FM_RP_LIFT_PINNED=$rv
      return 0
    fi
    FM_RP_LIFT_KVS=$(_fm_rp_hold_kvs "$file" "$FM_RP_LIFT_WHY")
    return 1
  fi
  if [ -z "$pr" ]; then
    FM_RP_LIFT_NOADDR=1
    FM_RP_LIFT_WHY="no pull request address is recorded for $id, so the head its reviews read cannot be checked; record the address (pr= in its task record) and hand the review over again, or run its merge check"
    FM_RP_LIFT_KVS=$(_fm_rp_hold_kvs "$file" "$FM_RP_LIFT_WHY")
    return 1
  fi
  rv=$(fm_review_proof_problems "$state" "$data" "$id" "$pr" 2>/dev/null) || return 1
  if [ "$(fm_review_proof_fc_get "$state" "$id" required)" = 1 ]; then
    [ -n "$pr" ] || return 1
    if declare -F fm_run_timed >/dev/null; then
      head=$(fm_run_timed "${FM_REVIEW_PROOF_GH_SECS:-30}" gh pr view "$pr" --json headRefOid --jq .headRefOid 2>/dev/null) || return 1
    else
      head=$(gh pr view "$pr" --json headRefOid --jq .headRefOid 2>/dev/null) || return 1
    fi
    [[ "$head" != *$'\n'* ]] && printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' || return 1
    fm_review_proof_verdict "$config" "$state" "$data" "$id" "$meta" "$pr" "$head" >/dev/null 2>&1 || return 1
    [ "$(fm_review_proof_fc_get "$state" "$id" state)" = pass ] && [ "$(fm_review_proof_fc_get "$state" "$id" pass_head)" = "$head" ] || return 1
  fi
  FM_RP_LIFT_KVS=$(_fm_rp_pin_kvs "$state" "$id" "$(printf '%s\n' "$rv" | sed -n 's/^reviewed-head //p' | head -n 1)")
}

# fm_review_proof_lift_apply <state> <id>: write what the decision left in
# FM_RP_LIFT_KVS (nothing, for a hold kept as it stands) and remove a
# handover's marker, in one replacement of the record.
fm_review_proof_lift_apply() {
  local file="${1%/}/$2.fix-check" kvs
  kvs=$(printf '%s\n' "${FM_RP_LIFT_KVS:-}" | grep -v '^handover_')
  [ -n "$(_fm_rp_meta "$file" handover_round)" ] && kvs="$kvs
$_FM_RP_HANDOVER_CLEAR"
  _fm_rp_kvs_write "$file" "$kvs"
}

fm_review_proof_lift() {
  local rc=0
  fm_review_proof_lift_decide "$@" || rc=1
  if ! fm_review_proof_lift_apply "$2" "$4"; then
    if [ "$rc" = 0 ] && [ -n "${FM_RP_LIFT_PINNED:-}" ]; then
      FM_RP_LIFT_WHY="the clean last round of $4 was judged at $FM_RP_LIFT_PINNED, but that head could not be pinned in its fix-check record"
      fm_review_proof_hold "$2" "$4" "$FM_RP_LIFT_WHY" && { FM_RP_LIFT_PINNED=; return 1; }
    fi
    [ -z "$FM_RP_LIFT_WHY" ] || FM_RP_LIFT_WHY="$FM_RP_LIFT_WHY; the record could not be written, so do not merge $4 until its merge check passes"
    FM_RP_LIFT_PINNED=
    return 1
  fi
  FM_RP_LIFT_PINNED=
  return "$rc"
}

# fm_review_link_landed <state> <data> <task> <pr-url>: the forge confirmed
# that pull request merged: every attempt of the task, or naming it, that
# names that pull request gets a "landed" line, once.
fm_review_link_landed() {
  local state=$1 data=$2 task=$3 pr=$4 a rc=0
  [ -n "$pr" ] && [ -f "$(_fm_rp_links "$data")" ] || return 0
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    fm_review_link_append "$state" "$data" "$a" "$(jq -cn --arg pr "$pr" '{pr: $pr}')" landed >/dev/null || rc=1
  done < <(fm_review_links_view "$data" | jq -r --arg t "$task" --arg pr "$pr" '.[]
    | select(.landed == null and .pr == $pr and (.builder == $t or ((.candidates // []) | index($t))))
    | .attempt' 2>/dev/null)
  return "$rc"
}

# fm_review_link_report <config> <state> <data> <attempt> <link-json>
# [link|findings|handover]: missing evidence for an attempt ("THE ARCHITECT"
# above) wakes firstmate and tells the spec's architect once per attempt and
# subject (sender id reviewlink-<attempt>, reviewfindings-<attempt>, or
# reviewhandover-<attempt> for a handover whose build has no pull request
# address, so its hold stays); the send is
# recorded as a "told" line, and an attempt already told of that subject is
# left alone. Without a board command, or when the send fails, firstmate is
# woken with the note once, and each later report of the attempt sends it
# again under the same id until one is delivered.
fm_review_link_report() {
  local config=$1 state=$2 data=$3 attempt=$4 json=$5 about=${6:-link} why repo note cmd sent=0 id to told
  told=$(jq -r --arg a "$attempt" --arg about "$about" '[.[] | select(.attempt == $a) | (.told // {})[$about] | select(. != null) | .sent] | last // ""' \
    <<< "$(fm_review_links_view "$data")" 2>/dev/null) || told=
  [ "$told" != 1 ] || return 0
  repo=$(jq -r '[.spec // "" | capture("^[^/]+/(?<r>[^#]+)#") | .r][0] // ""' <<< "$json" 2>/dev/null) || repo=
  [ -n "$repo" ] || repo=$(jq -r '[.pr // "" | capture("^https?://[^/]+/[^/]+/(?<r>[^/]+)/") | .r][0] // ""' <<< "$json" 2>/dev/null) || repo=
  if [ "$about" = findings ]; then
    why=$(jq -r '"the findings of review round \(.round // "?") were never handed over"' <<< "$json")
    note="The review $attempt of $(jq -r '.builder // "?"' <<< "$json") was never handed over to its builder, so that build cannot merge until its findings are handed over (bin/fm-session-runner.sh review). Evidence: data/review-links.jsonl."
    id="reviewfindings-$(printf '%s' "$attempt" | tr -c 'A-Za-z0-9._-' '-')"
  elif [ "$about" = handover ]; then
    why="no pull request address is recorded for $(jq -r '.builder // "?"' <<< "$json")"
    note="The review $attempt of $(jq -r '.builder // "?"' <<< "$json") was handed over, but no pull request address is recorded for that build, so the head its reviews read cannot be checked and the build stays held from merging until the address is recorded and its merge check or a later handover finds nothing else holding it back. Evidence: data/review-links.jsonl."
    id="reviewhandover-$(printf '%s' "$attempt" | tr -c 'A-Za-z0-9._-' '-')"
  else
    why=$(jq -r '"\(.link): \(.why // "")"' <<< "$json")
    note="The review $attempt could not be linked to the build it judges ($why), so that build cannot merge until the link is proven or the review is redone. Evidence: data/review-links.jsonl."
    id="reviewlink-$(printf '%s' "$attempt" | tr -c 'A-Za-z0-9._-' '-')"
  fi
  # Firstmate is woken the first time; a note not yet delivered is sent again,
  # under the same id, each time the attempt is reported.
  [ -n "$told" ] || fm_wake_append check "review-$about:$attempt" "check: review-$about $attempt: $why" 2>/dev/null || true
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
  [ "$sent" = 1 ] || [ -n "$told" ] || fm_wake_append check "board-tell:$id" "check: board-tell $id: tell $to: $note (the next merge check of the build sends it again)" 2>/dev/null || true
}

# fm_review_proof_told <data> <attempt> <link|findings|handover>: print 1 when the
# architect's note about that attempt was delivered, 0 when not yet.
fm_review_proof_told() {
  fm_review_links_view "$1" | jq -r --arg a "$2" --arg about "$3" \
    '[.[] | select(.attempt == $a) | (.told // {})[$about] | select(. != null) | .sent] | last // 0' 2>/dev/null || printf '0\n'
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

# fm_review_link_hold_named <state> <link-json> [<why>]: a review holds every
# build it names (its builder and candidates) from its launch, an unproven
# link with why it is not proven, a proven one until its findings are handed
# over, so a rollback before their merge check still refuses them. The merge
# check, or the handover, lifts the hold once nothing keeps the build back.
# Fails when any hold could not be written; bin/fm-spawn.sh then launches
# nothing.
fm_review_link_hold_named() {
  local state=$1 json=$2 t why=${3:-} names rc=0
  [ -n "$why" ] || why=$(jq -r '"review \(.reviewer.task) not linked: \(.link): \(.why // "")"' <<< "$json") || return 1
  names=$(jq -r '[.builder // empty] + (.candidates // []) | unique | .[]' <<< "$json") || return 1
  while IFS= read -r t; do
    [ -n "$t" ] && [ -f "${state%/}/$t.meta" ] || continue
    fm_review_proof_hold "$state" "$t" "$why" || rc=1
  done <<< "$names"
  return "$rc"
}

# fm_review_link_started <config> <state> <data> <attempt> [<of>] [<pr>]:
# write a review's review.started ledger record from its link line, when the
# ledger is on and the attempt has none yet, then mark it "started". <of> and
# <pr> stand in for an unproven link's build and pull request.
fm_review_link_started() {
  local config=$1 state=$2 data=$3 attempt=$4 a of pr round
  local -a opts=()
  a=$(fm_review_links_view "$data" | jq -c --arg a "$attempt" '[.[] | select(.attempt == $a)] | last // empty' 2>/dev/null) || a=
  [ -n "$a" ] || return 1
  [ "$(jq -r '.started // ""' <<< "$a")" = "" ] || return 0
  if [ -e "$config/fleet-ledger" ]; then
    if [ "$(jq -r .link <<< "$a")" = proven ]; then
      of=$(jq -r '.builder // "-"' <<< "$a")
    else
      of=${5:-$(jq -r '.builder // "-"' <<< "$a")}
    fi
    pr=$(jq -r '.pr // ""' <<< "$a"); [ -n "$pr" ] || pr=${6:--}
    round=$(jq -r '.round // "-"' <<< "$a")
    opts=(--kind "$(jq -r .kind <<< "$a")" --attempt "$attempt" --link "$(jq -r .link <<< "$a")")
    [ "$(jq -r '.reviewer.harness // ""' <<< "$a")" = "" ] || opts+=(--harness "$(jq -r .reviewer.harness <<< "$a")")
    [ "$(jq -r '.reviewer.model // ""' <<< "$a")" = "" ] || opts+=(--model "$(jq -r .reviewer.model <<< "$a")")
    [ "$(jq -r '.head // ""' <<< "$a")" = "" ] || opts+=(--head "$(jq -r .head <<< "$a")")
    FM_HOME=${FM_HOME:-} FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config "$(dirname "${BASH_SOURCE[0]}")/fm-fleet-ledger.sh" review_started \
      "$(jq -r '.reviewer.task // "-"' <<< "$a")" "$of" "$pr" "$round" "${opts[@]}" || return 1
  fi
  fm_review_link_append "$state" "$data" "$attempt" '{}' started >/dev/null
}

# ---------------------------------------------------------------------------
# THE VERDICT (Fixed, Accepted or Blocked). The merge check of a build whose
# fix check is required (bin/fm-fix-check-lib.sh) and
# `bin/fm-session-runner.sh proof <task-id>` show one line per critical
# finding of the checked round, and the merge goes ahead only when every line
# is Fixed or Accepted:
#   Fixed     the latest verdict of that round's fix check is a pass at the
#             pull request's current head, its attempt is linked proven, its
#             reviewer is still distinct from every profile the build ran on,
#             its answer file data/<id>/fix-check/<n>.answer.md is the one
#             firstmate recorded (its sha256 is the `sum` of the attempt's
#             findings line) and holds `<id>: FIXED` for that finding.
#   Accepted  a verified ruling (RULING AUTHORITY below) excuses it whole; one
#             excused in part is `Fixed, Accepted in part` when the rest is
#             Fixed. An accepted finding is never counted as fixed. Its line
#             shows the reason, residual risk, owner and follow-up as the
#             architect's verified answer states them, that answer's place
#             on the Bridge (question and reply number) as the decision, and
#             the head the approval was given at; nothing from the ruling
#             file's own text.
#   Blocked   everything else, with its reason: no check, a failed or
#             errored check, a stop, a pass at another head, a pass with no
#             proof (set by hand, or by the version before: run the check
#             again), a ruling that does not verify, an excused finding with
#             no verified ruling, an approval void because the finding's text
#             changed after it was given.
# The merge check reads the answer and the ruling once each, into memory
# (fm_review_proof_read), before it judges anything: each checksum is taken
# over those bytes, and those same bytes are parsed and shown, so a file
# replaced or withdrawn after that read changes nothing in the verdict. The
# restart path of the fix check does the same (bin/fm-fix-check-lib.sh).
# A record that says state=pass with no verified pass is demoted to
# state=error with demoted=<why> (fm_review_proof_demote), so the version
# before refuses the merge too; pass_head stays as evidence.
#
# RULING AUTHORITY. The fix-ruling record data/<id>/fix-ruling (written only by
# `bin/fm-session-runner.sh fix-ruling`) holds round=, base=, ruling=, by=,
# answer_to= and tab-separated entry= lines (id, deferred|settled, reference,
# part, reason, risk, owner, follow-up, finding sum, head). A ruling accepts
# findings only when all of these hold:
#   - its sha256 is the fix-check record's ruling_sum=, which only the
#     fix-ruling command writes, so a file planted or edited afterwards fails;
#   - its round and base are the fix-check record's, so a stale one fails;
#   - answer_to= is a question firstmate itself delivered for this check: one
#     of the record's asked= entries, `<question id>@<to>#<n>`, written when a
#     stop's escalation is sent as a Bridge question numbered <n>; by= is that
#     question's <to>, the spec's architect; and that question's outstanding
#     list (data/<id>/fix-check/escalation-<round>-<n>.md) names the finding;
#   - the architect's answer is read from the Bridge itself, question <n>
#     (bin/fm-bridge-chat.py "QUESTIONS"), never from a file in this home: the
#     question was put to by=, is firstmate's own escalation (asked by this
#     home's roster id, naming the question id, holding the escalation file's
#     full head and every outstanding finding; _fm_rp_question_is_escalation),
#     its reply answers that question and is from by=, and the reply accepts
#     each finding the ruling accepts with exactly the ruling's scope: a line
#     `ACCEPT R<round>.<k>` (whole) or `ACCEPT R<round>.<k> PART: <the part>`,
#     and no line naming the finding that does anything else
#     (_fm_rp_reply_accepts), so a mention, a rejection or a narrower answer
#     accepts nothing. fix-ruling stores the reply's id
#     and sha256 as reply= and reply_sum=, and the merge check reads the
#     Bridge again and needs the same reply; a Bridge that cannot be read
#     leaves the findings Blocked;
#   - its ruling= link is https (where the decision is written up; the
#     authority is the Bridge's reply, so the link's host proves nothing
#     either way);
#   - each entry has its reason, a residual risk, an owner and a follow-up
#     https link (the deferred issue, or follow-up: for a settled one), and
#     the architect's answer states each of them for that finding, on
#     `Reason:`, `Risk:`, `Owner:` and `Follow-up:` lines right under its
#     ACCEPT line, each read as its own field (_fm_rp_reply_term_fields),
#     the same as the ruling file's once case, blanks and a final full stop
#     are set aside; a term the answer does not state, states otherwise, or
#     states with a tab, a line break, a carriage return or any other
#     control character in it accepts nothing (fix-ruling refuses, naming the
#     term and the character). The entry stores the answer's own terms, byte
#     for byte, as its fields 5 to 8: still ten tab-separated fields on one
#     entry= line. At the merge check an entry with more or fewer than ten
#     fields voids the ruling, and each of fields 5 to 8 must be the answer's
#     term byte for byte, or the approval is void;
#   - each approval is tied to its finding: fix-ruling records on the entry
#     the sha256 of the finding's text (fm_review_proof_finding_sum), having
#     checked that text is the text of the finding's line in the outstanding
#     list the architect was shown, and that list's full head; the merge check
#     works the sum out again over the text as it is now, and a missing or
#     different sum voids that one approval, so the finding is Blocked (a
#     finding accepted in part stays Blocked for the part).
# An escalation sent as a one-way note (no roster id to ask from) has no
# answer on the Bridge to read, so nothing it led to shows Accepted.
# A mailbox name alone, a builder's status line, or text in a pull request,
# comment, commit, local copy or state file proves nothing.

_fm_rp_sha256() {  # <file>
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" 2>/dev/null | awk '{ print $1 }'
  else sha256sum "$1" 2>/dev/null | awk '{ print $1 }'; fi
}

# _fm_rp_sha256_bytes <bytes>: the sha256 of those bytes, taken from memory,
# never by opening a file again.
_fm_rp_sha256_bytes() {
  printf '%s' "$1" | { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; } | awk '{ print $1 }'
}

# fm_review_proof_finding_sum <findings-tsv> <R<round>.<k>>: the sha256 of
# that finding's text as the round's findings list holds it (the
# `R<round>.<k>\t<text>` lines fm_fix_check_findings prints: the text after
# `critical: `, no trailing newline). An approval records it when the ruling
# is recorded and the merge check works it out again (RULING AUTHORITY).
fm_review_proof_finding_sum() {
  _fm_rp_sha256_bytes "$(printf '%s\n' "$1" | awk -F '\t' -v k="$2" '$1 == k { sub(/^[^\t]*\t/, ""); print; exit }')"
}

# fm_review_proof_read <file>: read the file once into FM_RP_BYTES, every byte
# but a NUL (a shell variable cannot hold one, so a file with one never
# matches its recorded sum and blocks), and succeed; with no file, or one that
# cannot be read, leave FM_RP_BYTES empty and fail. An empty file reads as no
# file. Every later use of that file takes these bytes, never the file again.
fm_review_proof_read() {
  local b
  FM_RP_BYTES=''
  { b=$(cat -- "$1" && printf x); } 2>/dev/null || return 1
  FM_RP_BYTES=${b%x}
  [ -n "$FM_RP_BYTES" ]
}

# _fm_rp_seam_after_read: a test seam, read only under FM_TEST_SEAM=1: a
# command run once each path has read its answer and ruling, as a writer
# replacing or withdrawing them right after that read would.
_fm_rp_seam_after_read() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_RP_SEAM_AFTER_READ:-}" ]; then bash -c "$FM_RP_SEAM_AFTER_READ" || true; fi
}

# fm_review_proof_fc_set <state> <id> <key=value>...: write the fix-check
# record as bin/fm-fix-check-lib.sh's fm_fix_check_set does, through a hold.
fm_review_proof_fc_set() {
  local file kv hold
  local -a kvs=()
  file=$(fm_review_proof_fc_file "$1" "$2")
  hold=$(_fm_rp_meta "$file" proof_hold)
  shift 2
  for kv in "$@"; do
    case "$kv" in required=*|state=*) [ -z "$hold" ] || kv="held_$kv" ;; esac
    kvs+=("$kv")
  done
  _fm_rp_kv_write "$file" "${kvs[@]}"
}

# _fm_rp_bridge_question <number>: the Bridge's own record of that question,
# as one JSON line (bin/fm-bridge-chat.py "QUESTIONS"); fails with the reason.
_fm_rp_bridge_question() {
  local out
  if declare -F fm_run_timed >/dev/null; then
    out=$(fm_run_timed "${FM_REVIEW_PROOF_BRIDGE_SECS:-30}" python3 "$(dirname "${BASH_SOURCE[0]}")/fm-bridge-chat.py" question "$1" 2>&1) || { printf '%s\n' "${out:-the Bridge could not be read}" | tail -n 1; return 1; }
  else
    out=$(python3 "$(dirname "${BASH_SOURCE[0]}")/fm-bridge-chat.py" question "$1" 2>&1) || { printf '%s\n' "${out:-the Bridge could not be read}" | tail -n 1; return 1; }
  fi
  printf '%s\n' "$out"
}

# fm_review_proof_ruling_authority <config> <state> <data> <id> <meta>
# <pr-url> <ruling-text> [stored]: check the ruling's authority (RULING
# AUTHORITY above, all but its sum, round and base), reading the architect's
# answer from the Bridge. Prints nothing and succeeds when it holds, setting
# FM_RP_REPLY_ID and FM_RP_REPLY_SUM to the answer it read, FM_RP_DECISION to
# that answer's place on the Bridge, and FM_RP_TERMS to one
# `<id>\t<reason>\t<risk>\t<owner>\t<follow-up>` line per entry as the
# architect's answer states them, byte for byte; else prints why and fails.
# Each entry's reason, residual risk, owner and follow-up must be stated in
# the answer itself, each as its own field under the finding's ACCEPT line
# (_fm_rp_reply_term_fields), with no control character in it, and match the
# ruling's: text in the ruling file alone is never approval. A ruling file
# being recorded is matched once case, blanks and a final full stop are set
# aside; a stored ruling (`stored`, at every merge check) must have exactly
# the 10 fields this version writes on each entry, and its fields 5 to 8
# must be the answer's terms byte for byte.
fm_review_proof_ruling_authority() {
  local config=$1 state=$2 data=$3 id=$4 text=$7 mode=${8:-} by q link asked to number entry eid part round f esc view body fields nf
  local -a want=() got=() label=(reason 'residual risk' owner follow-up) tag=(Reason Risk Owner Follow-up) key=(reason risk owner follow_up)
  local j terms_all=''
  FM_RP_REPLY_ID='' FM_RP_REPLY_SUM='' FM_RP_DECISION='' FM_RP_TERMS=''
  by=$(printf '%s\n' "$text" | sed -n 's/^by=//p' | head -n 1)
  q=$(printf '%s\n' "$text" | sed -n 's/^answer_to=//p' | head -n 1)
  link=$(printf '%s\n' "$text" | sed -n 's/^ruling=//p' | head -n 1)
  if [ -z "$by" ] && [ -z "$q" ]; then
    printf 'it names no question of firstmate it answers and no architect (By: and Answer-to:)\n'; return 1
  fi
  [ -n "$by" ] || { printf 'it answers %s but names no architect (By:)\n' "$q"; return 1; }
  [ -n "$q" ] || { printf 'it names %s but answers no question firstmate asked (Answer-to:); a mailbox name alone proves nothing\n' "$by"; return 1; }
  case "$link" in https://*) ;; *) printf 'its Ruling: link is not https\n'; return 1 ;; esac
  asked=$(fm_review_proof_fc_get "$state" "$id" asked | tr ',' '\n' | sed -n "s/^$(printf '%s' "$q" | sed 's/[.[\*^$/]/\\&/g')@//p" | tail -n 1)
  [ -n "$asked" ] || { printf 'it answers %s, which is no question firstmate delivered for this fix check\n' "$q"; return 1; }
  to=${asked%%#*}
  number=
  [ "$to" = "$asked" ] || number=${asked#*#}
  [ "$to" = "$by" ] || { printf 'it is by %s, but %s was asked of %s\n' "$by" "$q" "$to"; return 1; }
  [ -n "$number" ] || { printf '%s went to %s as a one-way note, so the Bridge holds no answer to it; Accepted needs the question asked (config/session-runner climb-board-as=)\n' "$q" "$to"; return 1; }
  round=$(fm_review_proof_fc_get "$state" "$id" round)
  round=${round:-2}
  esc="$data/$id/fix-check/escalation-${q##*-r}.md"
  [ "${q#fixcheck-"$id"-r"$round"-}" != "$q" ] && [ -f "$esc" ] \
    || { printf 'the outstanding list of %s is not in data/%s/fix-check\n' "$q" "$id"; return 1; }
  # The architect's answer, as the Bridge holds it: its question is the one
  # firstmate asked, put to that architect, and the reply is that architect's.
  view=$(_fm_rp_bridge_question "$number") || { printf "the architect's answer to %s (question #%s) could not be read from the Bridge: %s\n" "$q" "$number" "$view"; return 1; }
  [ "$(jq -r '.to // ""' <<< "$view" 2>/dev/null)" = "$to" ] \
    || { printf 'question #%s on the Bridge was not put to %s\n' "$number" "$to"; return 1; }
  f=$(_fm_rp_question_is_escalation "$config" "$view" "$number" "$q" "$esc")
  [ -z "$f" ] || { printf 'question #%s on the Bridge is not firstmate'"'"'s escalation %s: %s\n' "$number" "$q" "$f"; return 1; }
  [ "$(jq -r '.reply.sender // ""' <<< "$view" 2>/dev/null)" = "$by" ] \
    || { printf 'question #%s (%s) has no answer from %s on the Bridge (%s)\n' "$number" "$q" "$by" "$(jq -r '.state // "unknown"' <<< "$view" 2>/dev/null)"; return 1; }
  [ "$(jq -r '.reply.answers // ""' <<< "$view")" = "$number" ] \
    || { printf "question #%s's reply #%s does not answer it (it answers %s)\n" "$number" "$(jq -r '.reply.id // "?"' <<< "$view")" "$(jq -r '.reply.answers // "nothing"' <<< "$view")"; return 1; }
  # A shell variable holds no NUL: drop it here as the shell would, without
  # its warning (a NUL in a term is refused below, from the JSON itself).
  body=$(jq -r '.reply.body // "" | gsub("\u0000"; "")' <<< "$view")
  [ -n "$body" ] || { printf "the architect's answer to question #%s is empty\n" "$number"; return 1; }
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    eid=${entry%%$'\t'*}
    if [ "$mode" = stored ]; then
      nf=$(printf '%s\n' "$entry" | awk -F '\t' '{ print NF; exit }')
      [ "$nf" = 10 ] || { printf 'its entry for %s has %s fields, not the 10 this version writes; record the ruling again\n' "$eid" "$nf"; return 1; }
    fi
    f=$(printf '%s\n' "$entry" | awk -F '\t' '
      { e = $1 }
      $5 == "" { print e " has no reason"; exit }
      $6 == "" { print e " has no residual risk (risk:)"; exit }
      $7 == "" { print e " has no owner (owner:)"; exit }
      $8 !~ /^https:\/\/[^[:space:]]+$/ { print e " has no follow-up https link (follow-up:, or the deferred issue)"; exit }')
    [ -z "$f" ] || { printf '%s\n' "$f"; return 1; }
    grep -Fq -- "- [ ] F${eid#R}. " "$esc" || { printf '%s is not in the outstanding list of %s\n' "$eid" "$q"; return 1; }
    # The answer itself accepts the finding, in so many words, and the scope:
    # the scope is the architect's, not the ruling file's.
    part=$(printf '%s\n' "$entry" | cut -f 4)
    f=$(_fm_rp_reply_accepts "$body" "$eid" "$part")
    [ -z "$f" ] || { printf "the architect's answer to question #%s (reply #%s) %s\n" "$number" "$(jq -r '.reply.id // "?"' <<< "$view")" "$f"; return 1; }
    # The approval's terms are the architect's: each stated in the answer and
    # the same as the ruling's.
    fields=$(_fm_rp_reply_term_fields "$view" "$eid") && [ -n "$fields" ] \
      || { printf "the architect's answer to question #%s could not be read for the terms of %s\n" "$number" "$eid"; return 1; }
    f=$(jq -r 'if has("conflict") then "conflict\t" + .conflict elif has("bad") then "bad\t" + .bad + "\t" + (.char | tostring) else "" end' <<< "$fields")
    case "$f" in
      conflict$'\t'*) f=${f#conflict$'\t'}; [ "$f" != follow_up ] || f=follow-up
        printf "the architect's answer to question #%s states %s for %s twice, differently\n" "$number" "$f" "$eid"; return 1 ;;
      bad$'\t'*) f=${f#bad$'\t'}
        for j in 0 1 2 3; do [ "${key[$j]}" != "${f%%$'\t'*}" ] || break; done
        printf "the architect's answer to question #%s (reply #%s) states the %s for %s with %s in it; each term must be one line of plain text\n" \
          "$number" "$(jq -r '.reply.id // "?"' <<< "$view")" "${label[$j]}" "$eid" "$(_fm_rp_char_name "${f#*$'\t'}")"
        return 1 ;;
    esac
    # Each term is its own field of the answer; none holds a tab or a line
    # break, so each is taken with its own read.
    for j in 0 1 2 3; do
      got[j]=$(jq -r --arg k "${key[$j]}" '.[$k] // ""' <<< "$fields")
      want[j]=$(printf '%s\n' "$entry" | cut -f $((j + 5)))
    done
    for j in 0 1 2 3; do
      [ -n "${got[$j]:-}" ] || { printf "the architect's answer to question #%s (reply #%s) does not state the %s for %s (a '%s: ...' line under its ACCEPT line)\n" "$number" "$(jq -r '.reply.id // "?"' <<< "$view")" "${label[$j]}" "$eid" "${tag[$j]}"; return 1; }
      if [ "$mode" = stored ]; then
        [ "${got[$j]}" = "${want[$j]:-}" ] \
          || { printf "the architect's answer to question #%s states the %s for %s as \"%s\", not the recorded \"%s\" (byte for byte)\n" "$number" "${label[$j]}" "$eid" "${got[$j]}" "${want[$j]:-}"; return 1; }
      else
        [ "$(_fm_rp_norm "${got[$j]}")" = "$(_fm_rp_norm "${want[$j]:-}")" ] \
          || { printf "the architect's answer to question #%s states the %s for %s as \"%s\", not the ruling's \"%s\"\n" "$number" "${label[$j]}" "$eid" "${got[$j]}" "${want[$j]:-}"; return 1; }
      fi
    done
    [[ ${got[3]} =~ ^https://[^[:space:]]+$ ]] \
      || { printf "the architect's answer to question #%s states the follow-up for %s as \"%s\", which is not one https link\n" "$number" "$eid" "${got[3]}"; return 1; }
    terms_all+="$eid"$'\t'"${got[0]}"$'\t'"${got[1]}"$'\t'"${got[2]}"$'\t'"${got[3]}"$'\n'
  done < <(printf '%s\n' "$text" | sed -n 's/^entry=//p')
  FM_RP_TERMS=$terms_all
  FM_RP_DECISION="question #$number, reply #$(jq -r '.reply.id // "?"' <<< "$view") from $by on the Bridge"
  FM_RP_REPLY_ID=$(jq -r '.reply.id // ""' <<< "$view")
  FM_RP_REPLY_SUM=$(printf '%s' "$body" | { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; } | awk '{ print $1 }')
  return 0
}

# _fm_rp_question_is_escalation <config> <question-json> <number> <question
# id> <escalation-file>: print why the Bridge's record of question <number>
# is not firstmate's own escalation <question id>, nothing when it is. It must
# be asked by this home's own roster id (climb-board-as= in
# config/session-runner), carry that question id (the Bridge's own client id
# for it when its record shows one, which it does not today, else the
# question's text, which names it), hold the escalation file's full head and
# every outstanding finding line. (That its reply answers it is checked with
# the reply, in fm_review_proof_ruling_authority.)
_fm_rp_question_is_escalation() {
  local config=$1 view=$2 number=$3 q=$4 esc=$5 as body head line cid
  as=$(sed -n 's/^climb-board-as=//p' "$config/session-runner" 2>/dev/null | tail -n 1)
  [ -n "$as" ] || { printf 'this home has no roster id (climb-board-as= in config/session-runner) to show it asked it\n'; return 0; }
  [ "$(jq -r '.sender // ""' <<< "$view")" = "$as" ] \
    || { printf 'it was asked by %s, not by firstmate (%s)\n' "$(jq -r '.sender // "nobody"' <<< "$view")" "$as"; return 0; }
  cid=$(jq -r '.mail_sender_id // .client_id // ""' <<< "$view")
  body=$(jq -r '.body // ""' <<< "$view")
  if [ -n "$cid" ]; then
    [ "$cid" = "$q" ] || { printf 'its client id is %s, not %s\n' "$cid" "$q"; return 0; }
  else
    printf '%s\n' "$body" | grep -Fq -- "$q" || { printf 'its text does not name %s\n' "$q"; return 0; }
  fi
  head=$(sed -n 's/^Outstanding at head \([0-9a-f]\{40,64\}\) of .*/\1/p' "$esc" | head -n 1)
  [ -n "$head" ] || { printf 'the escalation file names no full head\n'; return 0; }
  printf '%s\n' "$body" | grep -Fq -- "$head" || { printf 'its text does not hold the head %s\n' "$head"; return 0; }
  while IFS= read -r line; do
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s\n' "$body" | grep -Fqx -- "$line" || printf '%s\n' "$body" | sed 's/[[:space:]]*$//' | grep -Fqx -- "$line" \
      || { printf 'its text does not hold the outstanding finding "%s"\n' "$line"; return 0; }
  done < <(grep -E '^- \[ \] F[0-9]+\.[0-9]+\. ' "$esc")
  grep -Eq '^- \[ \] F[0-9]+\.[0-9]+\. ' "$esc" || { printf 'the escalation file lists no outstanding finding\n'; return 0; }
  return 0
}

# _fm_rp_reply_accepts <reply-body> <R<round>.<k>> [<part>]: print why the
# architect's reply does not accept that finding with exactly that scope,
# nothing when it does. The reply must hold a line `ACCEPT <id>` for a finding
# accepted whole, or `ACCEPT <id> PART: <the part>` for one accepted in part
# (any case; the id as R<round>.<k> or F<round>.<k>), and every other line
# that names the finding must be another such line with the same scope. So a
# reply that only mentions the finding, rejects it, accepts it on one line and
# takes it back on another, or accepts another part, accepts nothing.
_fm_rp_reply_accepts() {
  printf '%s\n' "$1" | awk -v k="${2#R}" -v want="$3" '
    function norm(s) { s = tolower(s); gsub(/[[:space:]]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s); sub(/[.]$/, "", s); return s }
    BEGIN { kk = k; gsub(/[.]/, "[.]", kk); re = "(^|[^A-Za-z0-9.])[RrFf]" kk "([^0-9]|$)"; want = norm(want) }
    {
      line = $0; sub(/\r$/, "", line)
      if (line !~ re) next
      named = 1
      l = line; sub(/^[[:space:]>*-]*/, "", l); sub(/[[:space:]]*[.;,]?[[:space:]]*$/, "", l)
      if (tolower(l) !~ "^accept[[:space:]]+[rf]" kk "([^0-9]|$)") { why = "names " id() " on a line that does not accept it (\"" line "\")"; exit }
      rest = l; sub(/^[A-Za-z]+[[:space:]]+[A-Za-z][0-9]+\.[0-9]+/, "", rest)
      got = ""
      if (rest ~ /^[[:space:]]*$/) got = ""
      else if (tolower(rest) ~ /^[[:space:]]+part:[[:space:]]*[^[:space:]]/) { got = rest; sub(/^[[:space:]]+[A-Za-z]+:/, "", got); got = norm(got) }
      else { why = "accepts " id() " with words that are not its scope (\"" line "\"); write ACCEPT " id() " or ACCEPT " id() " PART: <the part>"; exit }
      if (got != want) { why = (want == "" ? "accepts only part of " id() " (" got "), not the whole" : (got == "" ? "accepts the whole of " id() ", not the part " want : "accepts the part \"" got "\" of " id() ", not \"" want "\"")); exit }
      ok = 1
    }
    function id() { return "R" k }
    END {
      if (why != "") { print why; exit }
      if (!named) { print "does not name R" k; exit }
      if (!ok) print "does not accept R" k
    }'
}

# _fm_rp_norm <text>: lower case, runs of blanks as one space, no blank or
# full stop at either end; how an answer's terms are compared with a ruling's.
_fm_rp_norm() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//' -e 's/\.$//'
}

# _fm_rp_reply_term_fields <question-json> <R<round>.<k>>: the terms the
# architect's reply states for that finding, each as its own field, read
# from the Bridge's record as JSON (never through a shell variable, which
# drops a NUL, and never by splitting on tabs). Prints one JSON object:
# {reason, risk, owner, follow_up} as strings ("" for a term not stated);
# {bad: <term>, char: <code point>} for the first term holding a control
# character (U+0000 to U+001F, U+007F to U+009F: tab, line feed, carriage
# return, vertical tab, form feed, NUL, escape, next-line among them) or a
# line or paragraph separator (U+2028, U+2029); {bad: <term>, char: 10,
# next: <line>} for a term running on to a next line; or {conflict: <term>}
# for a term stated twice with different bytes. The body is split on line
# feeds only. The terms are the `Reason:`, `Risk:`, `Owner:` and `Follow-up:`
# (or `Followup:`) lines (any case, an optional leading `- `, `>` or `*`)
# right under a line accepting the finding, up to a blank line or another
# ACCEPT line; each is the text after its label's colon with leading and
# trailing spaces removed and nothing else removed.
_fm_rp_reply_term_fields() {
  jq -c --arg k "${2#R}" '
    def strip: sub("^[ \t>*-]*"; "");
    def kre: $k | gsub("[.]"; "[.]");
    def accepts_it: strip | ascii_downcase | test("^accept[ \t]+[rf]" + kre + "([^0-9]|$)");
    def accepts_any: strip | ascii_downcase | test("^accept[ \t]+[rf][0-9]+[.][0-9]+");
    def blank: test("^[ \t\r\u000b\u000c]*$");
    def badchar: [explode[] | select(. < 32 or (. >= 127 and . < 160) or . == 8232 or . == 8233)] | first;
    {"reason": "reason", "risk": "risk", "owner": "owner", "follow-up": "follow_up", "followup": "follow_up"} as $keys
    | reduce ((.reply.body // "") | split("\n"))[] as $line ({inb: false, lt: null, t: {}, err: null};
        if .err != null then .
        elif ($line | accepts_it) then .inb = true | .lt = null
        elif (.inb | not) then .
        elif ($line | blank) or ($line | accepts_any) then .inb = false | .lt = null
        else ($line | strip | split(":")) as $p
          | ($keys[$p[0] | ascii_downcase | gsub("^[ \t]+|[ \t]+$"; "")]) as $key
          | if ($p | length) > 1 and $key != null then
              ($p[1:] | join(":") | sub("^ +"; "") | sub(" +$"; "")) as $v
              | ($v | badchar) as $c
              | if $c != null then .err = {bad: $key, char: $c}
                elif .t[$key] != null and .t[$key] != $v then .err = {conflict: $key}
                else .t[$key] = $v | .lt = $key end
            elif .lt != null then .err = {bad: .lt, char: 10, next: $line}
            else .inb = false end
        end)
    | if .err != null then .err
      else {reason: (.t.reason // ""), risk: (.t.risk // ""), owner: (.t.owner // ""), follow_up: (.t.follow_up // "")} end' <<< "$1"
}

# _fm_rp_char_name <code point>: how a refusal names that character.
_fm_rp_char_name() {
  case "$1" in
    9) printf 'a tab (U+0009)' ;;
    10) printf 'a line break (U+000A)' ;;
    13) printf 'a carriage return (U+000D)' ;;
    8232) printf 'a line separator (U+2028)' ;;
    8233) printf 'a paragraph separator (U+2029)' ;;
    *) printf 'the control character U+%04X' "$1" ;;
  esac
}

# fm_review_proof_pass_attempt <state> <data> <id> <round> [<pr-url>]: print
# the latest verdict of that round's fix check of that pull request (any,
# when none is given), leaving out a check whose pull request landed, as a
# JSON object (the attempt with its findings line), or nothing when it has
# none.
fm_review_proof_pass_attempt() {
  fm_review_links_view "$2" | jq -c --arg b "$3" --argjson r "$4" --arg pr "${5:-}" '
    [.[] | select(.kind == "fix-check" and .builder == $b and .round == $r and .landed == null
      and ($pr == "" or .pr == $pr) and .findings != null and .findings.error == null)] | last // empty' 2>/dev/null
}

# _fm_rp_pass_why <config> <state> <data> <id> <attempt-json> <head>
# <answer-bytes> <ruling-bytes> <pr-url>: print why that verdict is not a
# verified pass of that pull request (its link must name it, and the spec
# the build's task record names, as well as the build, round and head)
# at <head>, nothing when it is one, judging the attempt's answer and the
# ruling by the bytes the caller read once (fm_review_proof_read; empty for
# none). A reason that starts `scope: ` is a proven pass whose scope has
# changed since: it no longer counts, but it is not a pass without proof.
_fm_rp_pass_why() {
  local state=$2 data=$3 id=$4 a=$5 head=$6 abytes=$7 rbytes=$8 pr=${9:-} n sum rh rm ahead fhead why
  [ -n "$a" ] || { printf 'no fix check of this round has a verdict\n'; return 0; }
  [ "$(jq -r .link <<< "$a")" = proven ] || { printf 'its latest check %s is not linked proven\n' "$(jq -r .attempt <<< "$a")"; return 0; }
  [ -n "$pr" ] && [ "$(jq -r '.pr // ""' <<< "$a")" = "$pr" ] \
    || { printf 'its latest check %s is linked to %s, not this pull request %s\n' "$(jq -r .attempt <<< "$a")" "$(jq -r '.pr // "no pull request"' <<< "$a")" "${pr:-(none recorded)}"; return 0; }
  [ "$(jq -r '.builder // ""' <<< "$a")" = "$id" ] || { printf 'its latest check %s is linked to another build\n' "$(jq -r .attempt <<< "$a")"; return 0; }
  [ "$(jq -r '.spec // ""' <<< "$a")" = "$(_fm_rp_meta "${state%/}/$id.meta" spec)" ] \
    || { printf 'its latest check %s is linked to spec %s, not the spec %s the build names\n' "$(jq -r .attempt <<< "$a")" "$(jq -r '.spec // "none"' <<< "$a")" "$(_fm_rp_meta "${state%/}/$id.meta" spec)"; return 0; }
  # The head fixed in the link is the only head: a findings line that names
  # another head, or none, is not a verdict on the head the check was given.
  ahead=$(jq -r '.head // ""' <<< "$a")
  fhead=$(jq -r '.findings.head // ""' <<< "$a")
  [ -n "$ahead" ] || { printf 'its latest check %s has no head fixed in its link\n' "$(jq -r .attempt <<< "$a")"; return 0; }
  [ -n "$fhead" ] || { printf 'its latest check %s recorded no head with its findings; its link fixed %s\n' "$(jq -r .attempt <<< "$a")" "$ahead"; return 0; }
  [ "$fhead" = "$ahead" ] || { printf 'its latest check %s recorded head %s with its findings, but its link fixed %s\n' "$(jq -r .attempt <<< "$a")" "$fhead" "$ahead"; return 0; }
  [ "$(jq -r '.findings.to_fix' <<< "$a")" = 0 ] || { printf 'its latest check failed at %s\n' "$ahead"; return 0; }
  [ "$ahead" = "$head" ] || { printf 'it passed at %s, but the pull request is at %s\n' "$ahead" "$head"; return 0; }
  rh=$(jq -r '.reviewer.harness // ""' <<< "$a")
  rm=$(jq -r '.reviewer.model // ""' <<< "$a")
  why=$(fm_review_proof_independent "$state" "$data" "$id" "$(jq -r .attempt <<< "$a")" "$rh" "$rm") \
    || { printf 'its checker is not distinct: %s\n' "$why"; return 0; }
  n=$(jq -r '.attempt' <<< "$a"); n=${n##*:fix-check:}
  sum=$(jq -r '.findings.sum // ""' <<< "$a")
  [ -n "$sum" ] || { printf 'the pass at %s has no answer checksum recorded\n' "$ahead"; return 0; }
  [ -n "$abytes" ] && [ "$(_fm_rp_sha256_bytes "$abytes")" = "$sum" ] \
    || { printf 'the answer data/%s/fix-check/%s.answer.md is not the one firstmate recorded\n' "$id" "$n"; return 0; }
  # The pass holds only for the scope its checker saw: the same findings, the
  # same ruling narrowing them (or none), the same reviews of the build, and
  # the prompt it answered. A pass that recorded none of these (one from
  # before they were kept) is not proven for any scope: check again.
  [ "$(jq -r '.findings | has("findings_sum") and has("ruling_sum") and has("reviews") and has("checked") and ((.prompt_sum // "") != "")' <<< "$a")" = true ] \
    || { printf 'scope: the pass at %s records no scope (the findings, ruling, reviews and prompt it judged); check again\n' "$ahead"; return 0; }
  [ "$(jq -r '.findings.findings_sum' <<< "$a")" = "$(_fm_rp_findings_sum "$data" "$id" "$(jq -r .round <<< "$a")")" ] \
    || { printf "scope: the round's findings changed after the check that passed at %s\n" "$ahead"; return 0; }
  [ "$(jq -r '.findings.ruling_sum // ""' <<< "$a")" = "$(_fm_rp_ruling_sum "$state" "$id" "$rbytes")" ] \
    || { printf 'scope: the ruling that narrows the check changed after the check that passed at %s; check again\n' "$ahead"; return 0; }
  [ "$(jq -r '.findings.reviews' <<< "$a")" = "$(fm_review_proof_review_set "$data" "$id")" ] \
    || { printf 'scope: a review of the build was asked for after the check that passed at %s (%s); its findings must be handed over and checked\n' "$ahead" "$(fm_review_proof_review_set "$data" "$id")"; return 0; }
  sum=$(jq -r '.findings.prompt_sum' <<< "$a")
  [ "$(_fm_rp_sha256 "$data/$id/fix-check/$n.prompt.md")" = "$sum" ] \
    || { printf 'the prompt data/%s/fix-check/%s.prompt.md is not the one the answer was given to\n' "$id" "$n"; return 0; }
  [ "$(fm_review_proof_fc_get "$state" "$id" pass_head)" = "$head" ] \
    || { printf "the fix-check record does not hold the pass for %s\n" "$head"; return 0; }
  return 0
}

# _fm_rp_findings_sum <data> <id> <round>: the sha256 of that round's critical
# findings as the fix check reads them.
_fm_rp_findings_sum() {
  sed -n "s/^- \[ \] \(R$3\.[0-9][0-9]*\)\. critical: \(.*\)\$/\1\t\2/p" "$1/$2/review-$3.md" 2>/dev/null \
    | { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; } | awk '{ print $1 }'
}

# fm_review_proof_review_set <data> <id>: the build's reviews (every review
# attempt naming it as its build, but launches that failed), one line, sorted,
# space separated; and fm_review_proof_open_reviews: those whose findings are
# not yet handed over.
fm_review_proof_review_set() {
  fm_review_links_view "$1" | jq -r --arg b "$2" '[.[] | select(.kind == "review" and .launch_failed == null and .builder == $b) | .attempt] | sort | join(" ")' 2>/dev/null
}
fm_review_proof_open_reviews() {
  fm_review_links_view "$1" | jq -r --arg b "$2" '[.[] | select(.kind == "review" and .launch_failed == null
    and (.builder == $b or ((.candidates // []) | index($b))) and .findings == null) | .attempt] | join(" ")' 2>/dev/null
}

# _fm_rp_ruling_sum <state> <id> <ruling-bytes>: the sha256 of the ruling, as
# read once (fm_review_proof_read), when it holds for the current check (its
# round and base), or nothing when none does.
_fm_rp_ruling_sum() {
  local round
  [ -n "$3" ] || return 0
  round=$(fm_review_proof_fc_get "$1" "$2" round)
  [ "$(printf '%s\n' "$3" | sed -n 's/^round=//p' | head -n 1)" = "${round:-2}" ] || return 0
  [ "$(printf '%s\n' "$3" | sed -n 's/^base=//p' | head -n 1)" = "$(fm_review_proof_fc_get "$1" "$2" base)" ] || return 0
  _fm_rp_sha256_bytes "$3"
}

# _fm_rp_answer_read <data> <id> <attempt-json>: read that attempt's answer
# file once into FM_RP_BYTES (empty when there is none).
_fm_rp_answer_read() {
  local n
  FM_RP_BYTES=''
  [ -n "$3" ] || return 0
  n=$(jq -r '.attempt' <<< "$3"); n=${n##*:fix-check:}
  case "$n" in '' | *[!0-9]*) return 0 ;; esac
  fm_review_proof_read "$1/$2/fix-check/$n.answer.md" || true
}

# fm_review_proof_pass_at <config> <state> <data> <id> <head> <ruling-bytes>:
# succeed when the round's latest verdict is a verified pass at <head>, with
# the ruling as the caller read it once; the answer is read once here, and
# left for the caller as FM_RP_PASS_AT_BYTES with its attempt id in
# FM_RP_PASS_AT_ATTEMPT, so a caller going on with that same attempt uses
# these bytes and never opens the answer again.
fm_review_proof_pass_at() {
  local round a
  round=$(fm_review_proof_fc_get "$2" "$4" round)
  a=$(fm_review_proof_pass_attempt "$2" "$3" "$4" "${round:-2}" "$(_fm_rp_meta "${2%/}/$4.meta" pr)")
  _fm_rp_answer_read "$3" "$4" "$a"
  # shellcheck disable=SC2034 # read by bin/fm-fix-check-lib.sh _fm_fix_check_run
  FM_RP_PASS_AT_BYTES=$FM_RP_BYTES
  # shellcheck disable=SC2034 # read by bin/fm-fix-check-lib.sh _fm_fix_check_run
  FM_RP_PASS_AT_ATTEMPT=$([ -z "$a" ] || jq -r '.attempt // ""' <<< "$a")
  [ -z "$(_fm_rp_pass_why "$1" "$2" "$3" "$4" "$a" "$5" "$FM_RP_BYTES" "${6:-}" "$(_fm_rp_meta "${2%/}/$4.meta" pr)")" ]
}

# fm_review_proof_verdict <config> <state> <data> <id> <meta> <pr-url> <head>:
# print one `<finding>\t<Fixed|Accepted|Fixed, Accepted in part|Blocked>\t<why>`
# line per critical finding of the checked round ("THE VERDICT" above), then
# `VERDICT: clear` or `VERDICT: blocked`, and, when the record says pass with
# no verified pass, `UNPROVEN-PASS: <why>`. Exit 0 clear, 1 blocked.
fm_review_proof_verdict() {
  local config=$1 state=$2 data=$3 id=$4 meta=$5 pr=$6 head=$7
  local round base st findings a pass_why='' answer='' abytes rtext rwhy='' accepted='' out terms='' decision=
  [ "$(fm_review_proof_fc_get "$state" "$id" required)" = 1 ] || { printf 'VERDICT: clear\n'; return 0; }
  round=$(fm_review_proof_fc_get "$state" "$id" round); round=${round:-2}
  base=$(fm_review_proof_fc_get "$state" "$id" base)
  st=$(fm_review_proof_fc_get "$state" "$id" state)
  findings=$(sed -n "s/^- \[ \] \(R$round\.[0-9][0-9]*\)\. critical: \(.*\)\$/\1\t\2/p" "$data/$id/review-$round.md" 2>/dev/null)
  if [ -z "$findings" ]; then
    printf 'R%s\tBlocked\tdata/%s/review-%s.md lists no critical finding to judge\nVERDICT: blocked\n' "$round" "$id" "$round"
    return 1
  fi
  # The answer and the ruling, read once each: everything below judges and
  # shows these bytes, never the files again.
  a=$(fm_review_proof_pass_attempt "$state" "$data" "$id" "$round" "$pr")
  _fm_rp_answer_read "$data" "$id" "$a"
  abytes=$FM_RP_BYTES
  fm_review_proof_read "$data/$id/fix-ruling" || true
  rtext=$FM_RP_BYTES
  _fm_rp_seam_after_read
  if [ -z "$head" ]; then
    pass_why="the pull request's head could not be read"
  else
    pass_why=$(_fm_rp_pass_why "$config" "$state" "$data" "$id" "$a" "$head" "$abytes" "$rtext" "$pr")
    pass_why=${pass_why#scope: }
    [ -n "$pass_why" ] || answer=$abytes
  fi
  case "$st" in
    stopped) pass_why="the check stopped after its second failure${pass_why:+ ($pass_why)}" ;;
    pass) ;;
    *) [ -n "$pass_why" ] || pass_why="the check is ${st:-due}" ;;
  esac
  # The ruling.
  local why_file
  why_file=$(mktemp "${TMPDIR:-/tmp}/fm-ruling-why.XXXXXX") || why_file=/dev/null
  if [ -n "$rtext" ]; then
    if [ "$(printf '%s\n' "$rtext" | sed -n 's/^round=//p' | head -n 1)" != "$round" ] \
      || [ "$(printf '%s\n' "$rtext" | sed -n 's/^base=//p' | head -n 1)" != "$base" ]; then
      rwhy='the ruling on file was given for another round or base'
    elif [ -z "$(fm_review_proof_fc_get "$state" "$id" ruling_sum)" ]; then
      if [ -z "$(printf '%s\n' "$rtext" | sed -n 's/^by=//p')" ]; then
        rwhy='the ruling answers no question firstmate asked the architect (By: and Answer-to:), so it only narrowed the check'
      else
        rwhy='the ruling on file was not recorded by firstmate'
      fi
    elif [ "$(_fm_rp_sha256_bytes "$rtext")" != "$(fm_review_proof_fc_get "$state" "$id" ruling_sum)" ]; then
      rwhy='the ruling on file is not the one firstmate recorded (planted or edited after)'
    elif ! fm_review_proof_ruling_authority "$config" "$state" "$data" "$id" "$meta" "$pr" "$rtext" stored > "$why_file" 2>&1; then
      rwhy="the ruling does not verify: $(cat "$why_file")"
    elif [ "$FM_RP_REPLY_ID" != "$(printf '%s\n' "$rtext" | sed -n 's/^reply=//p' | head -n 1)" ] \
      || [ "$FM_RP_REPLY_SUM" != "$(printf '%s\n' "$rtext" | sed -n 's/^reply_sum=//p' | head -n 1)" ]; then
      rwhy="the architect's answer on the Bridge is not the one the ruling was recorded from"
    else
      rwhy=
      accepted=$(printf '%s\n' "$rtext" | sed -n 's/^entry=//p')
      terms=$FM_RP_TERMS
      decision=$FM_RP_DECISION
    fi
  fi
  [ "$why_file" = /dev/null ] || rm -f "$why_file"
  # Each approval holds only for the finding text it was given for: its
  # recorded sum is worked out again over the text as it is now, and a
  # missing or different one voids that approval (RULING AUTHORITY).
  local void='' kept='' e eid esum ehead
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    eid=${e%%$'\t'*}
    esum=$(printf '%s\n' "$e" | cut -f 9)
    ehead=$(printf '%s\n' "$e" | cut -f 10)
    if [ -z "$esum" ]; then
      void+="$eid"$'\t'"the approval records no finding text it was given for, so it cannot be tied to the finding as it is now; ask the architect again"$'\n'
    elif [ "$esum" != "$(fm_review_proof_finding_sum "$findings" "$eid")" ]; then
      void+="$eid"$'\t'"its text in data/$id/review-$round.md changed after the architect approved it at ${ehead:-an unrecorded head}; ask the architect again"$'\n'
    else
      kept+="$e"$'\n'
    fi
  done <<< "$accepted"
  accepted=$kept
  # What an Accepted line shows comes from the architect's verified answer:
  # its place on the Bridge and the terms it states, never the ruling file's
  # own text.
  out=$(FM_RP_FINDINGS=$findings FM_RP_ACCEPTED=$accepted FM_RP_VOID=$void FM_RP_ALL=$(printf '%s\n' "$rtext" | sed -n 's/^entry=//p') \
    FM_RP_PASS_WHY=$pass_why FM_RP_RULING_WHY=$rwhy FM_RP_ANSWER=$answer FM_RP_TERMS=$terms FM_RP_DECISION=$decision awk -F '\t' '
    BEGIN {
      n = split(ENVIRON["FM_RP_TERMS"], a, "\n")
      for (i = 1; i <= n; i++) { split(a[i], e, "\t"); if (e[1] != "") term[e[1]] = "reason: " e[2] "; risk: " e[3] "; owner: " e[4] "; follow-up: " e[5] }
      n = split(ENVIRON["FM_RP_ACCEPTED"], a, "\n")
      for (i = 1; i <= n; i++) { split(a[i], e, "\t"); if (e[1] != "" && (e[1] in term)) { acc[e[1]] = 1; part[e[1]] = e[4]; how[e[1]] = term[e[1]] "; decision: " ENVIRON["FM_RP_DECISION"] "; approved at " e[10] } }
      n = split(ENVIRON["FM_RP_VOID"], a, "\n")
      for (i = 1; i <= n; i++) { split(a[i], e, "\t"); if (e[1] != "") void[e[1]] = e[2] }
      n = split(ENVIRON["FM_RP_ALL"], a, "\n")
      for (i = 1; i <= n; i++) { split(a[i], e, "\t"); if (e[1] != "") { named[e[1]] = 1; npart[e[1]] = e[4] } }
      n = split(ENVIRON["FM_RP_ANSWER"], a, "\n")
      for (i = 1; i <= n; i++) { l = a[i]; if (l ~ /^R[0-9]+\.[0-9]+: FIXED$/) { sub(/: FIXED$/, "", l); fixed[l] = 1 } }
      pw = ENVIRON["FM_RP_PASS_WHY"]; rw = ENVIRON["FM_RP_RULING_WHY"]
      m = split(ENVIRON["FM_RP_FINDINGS"], f, "\n")
      for (i = 1; i <= m; i++) {
        id = f[i]; sub(/\t.*/, "", id); if (id == "") continue
        if (id in void) {
          bad = 1
          if (pw == "" && (id in fixed) && npart[id] != "") print id "\tBlocked\tfixed but for the part " npart[id] ", whose approval is void: " void[id]
          else print id "\tBlocked\tthe approval is void: " void[id]
          continue
        }
        if (id in acc && part[id] == "") { print id "\tAccepted\taccepted whole: " how[id]; continue }
        if (pw == "" && (id in fixed)) {
          if (id in acc) print id "\tFixed, Accepted in part\tfixed by the pass at this head; accepted in part (" part[id] "): " how[id]
          else if (id in named && npart[id] != "") { print id "\tBlocked\tfixed but for the part " npart[id] ", which " (rw != "" ? rw : "no verified ruling accepts"); bad = 1 }
          else print id "\tFixed\tthe pass at this head holds it FIXED"
          continue
        }
        bad = 1
        if (id in named && npart[id] == "") print id "\tBlocked\texcused whole, but " (rw != "" ? rw : "no verified ruling accepts it")
        else if (pw != "") print id "\tBlocked\t" pw
        else print id "\tBlocked\tthe passing answer does not hold it FIXED"
      }
      print (bad ? "VERDICT: blocked" : "VERDICT: clear")
    }')
  printf '%s\n' "$out"
  # A record that says pass is judged at its own pass_head: a pass that is
  # proven there but not at the current head still holds for that head.
  if [ "$st" = pass ]; then
    pass_why=$(_fm_rp_pass_why "$config" "$state" "$data" "$id" "$a" "$(fm_review_proof_fc_get "$state" "$id" pass_head)" "$abytes" "$rtext" "$pr")
    [ -z "$pass_why" ] || [ "${pass_why#scope: }" != "$pass_why" ] || printf 'UNPROVEN-PASS: %s\n' "$pass_why"
  fi
  [ "${out##*$'\n'}" = 'VERDICT: clear' ]
}

# fm_review_proof_demote <state> <id> <why>: a pass with no proof stops
# counting, for this version and the version before ("THE VERDICT" above).
fm_review_proof_demote() {
  fm_review_proof_fc_set "$1" "$2" state=error "demoted=$(printf '%s' "$3" | tr '\n' ' ' | cut -c1-300)" \
    "reason=the recorded pass had no proof: $(printf '%s' "$3" | tr '\n' ' ' | cut -c1-300)"
}
