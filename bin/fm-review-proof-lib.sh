# shellcheck shell=bash
# fm-review-proof-lib.sh - write-once proof that each review and fix check
# judged the build it names, and the holds that keep an unproven merge closed.
# Sourced by bin/fm-spawn.sh, bin/fm-session-runner-lib.sh (the handover and
# the fix check) and bin/fm-pr-merge.sh, never executed. Needs jq, and
# fm-wake-lib.sh sourced (locks, wakes); fm-board-lib.sh is sourced below.
#
# WHY. A review or fix check that cannot be tied to the build, pull request
# and commit it judged proves nothing, and proof kept in records that are
# rewritten in place can be lost or changed by a cut or a rerun. So every
# proof here is a file written once, named by what it proves, and never
# edited; the merge check reads each one once and checks its sum.
#
# ONE RULE FOR EVERY PROOF (fm_proof_publish, fm_proof_read).
#   A proof is <folder>/<name>. Its first line is one JSON object (jq -c) with
#   `v` (1) and `kind`; its second and last line is `sha256=<hex>`, the sum of
#   the first line and its newline. It is built in `.<name>.tmp.<pid>` in the
#   same folder and published by `ln <temp> <name>`: one atomic step that
#   never replaces a file, so the name appears whole or not at all. (Bash has
#   no portable no-replace rename on macOS and Linux; link(2) gives the same
#   guarantee.) Publishing a name that exists with the same bytes is
#   "already published"; with other bytes it refuses, naming both sums.
#   Readers ignore dot names, so a temp file a cut leaves is never read.
#   A read takes the whole file once into memory, checks the sum, and every
#   later use parses that copy. Missing, unreadable, a bad or absent sum, a
#   second sum line, or a first line that is not one JSON object is refused
#   with the reason.
#
# THE PROOFS OF A LINK (item 1 of ripplez #1249; the merge check reads them all).
#   data/<builder>/link-<attempt>  kind=link. A review or fix check of that
#       builder, written before its reviewer starts:
#       {v, kind, attempt, type: review|fix-check, builder, spec, pr, branch,
#        head (the pull request's full head read from the forge at dispatch),
#        round, reviewer: {task, harness, model}, status: proven |
#        not-independent, why, recovered (true when written by recovery)}
#   data/review-proof/unlinked-<attempt>  kind=unlinked. A review whose
#       builder could not be proven: {v, kind, attempt, type, of (its
#       `Review of:` as written), pr, head, candidates: [task ids],
#       reviewer, status: missing | ambiguous, why}. It blocks the merge of
#       every candidate and of the pull request it names until a link-<attempt>
#       is recovered into exactly one builder's folder.
#   data/<builder>/launchfail-<attempt>  kind=launchfail. The reviewer never
#       started, so the attempt is asked for no findings.
#   data/<builder>/profile-<attempt>-<gen>  kind=profile. A relaunch of the
#       reviewer on another harness or model: {harness, model, gen}.
#   data/<builder>/findings-<attempt>  kind=findings. The attempt's findings
#       handed to the builder: {attempt, type, builder, pr, head (copied from
#       that attempt's own link, never a shared value), round, to_fix, filed,
#       partial, listed (the sha256 of each finding the review's own findings
#       file brought, when it brought one), widened (the widening file, for a
#       review that widened its round)} for a review, {..., verdict: pass|fail|error, results,
#       ruling_sha256} for a fix check (bin/fm-fix-check-lib.sh
#       _fm_fc_proof_findings owns `results`).
#   data/<builder>/escalation-<round>-<k>, asked-<round>-<k>  a stopped
#       build's escalation and the proof it was delivered
#       (bin/fm-fix-check-lib.sh "TWO FAILURES").
#   data/<builder>/answer-<n>  the Bridge's record of question <n> with the
#       architect's answer, byte for byte as the Bridge sent it (the one proof
#       that is not a JSON line; its sum is held in ruling-<n>).
#   data/<builder>/ruling-<n>  kind=ruling. The findings that answer accepts
#       (A RULING FROM THE BRIDGE below).
#   data/review-proof/told-<id>  kind=told. The architect was told once.
#   An attempt is the reviewer task id and its launch, `<task>.<spawn gen>`;
#   a fix check's is `<builder>-fc<n>`, n its prompt number.
#
# ONE ROUND RECORD PER HANDOVER (item 4 of ripplez #1249).
#   data/<builder>/round-<n>  kind=round. Everything one review round's
#       handover handed over, published once by its handover
#       (bin/fm-session-runner-lib.sh fm_session_runner_review) after every
#       other write but the last: {v, kind, task, round, pr, head (the branch
#       tip the corrections start from), links (the review attempts handed
#       over in it), findings: [{id, text, sha256 of the text, critical,
#       partial, state: open}], filed (the findings filed as bug issues),
#       gaps: [{item, text, entry, state}] (each quick-check gap that became a
#       finding, its resolution kept here and only mirrored into the standing
#       record by the last write), sessions: [{id, ended_by, tip}] (the
#       session the handover closed, once per id), checklist
#       (review-<n>.md, itself written once), checklist_sha256, require (the
#       fix check it asks for, or null), message}.
#   The handover's first write is the hold round:<n> (HOLDS) and its last
#   lifts it, only once round-<n> reads clean (fm_review_round_read); a
#   rerun resumes a held round and never rebuilds a published one. The merge
#   check (fm_review_rounds_verdict) blocks while round:<n> stands, naming
#   whether round-<n> is published, and blocks every round record that does
#   not read clean.
#
# PROVEN (fm_review_link_resolve). The builder is the one ship task in this
#   home whose record's branch= is the pull request's head branch and whose
#   project's origin is the pull request's repository, read from the forge
#   (`gh pr view <url> --json headRefName,headRefOid,url`); a `Review of:
#   <task id>` must name that same task, and its pull request is that task's
#   pr=, or else the pull request for its branch. Text a builder writes - its
#   status lines, pull request body or comments, commits, worktree or state
#   files - is never read as evidence. The spec is the builder's spec=. The
#   round is one more than the rounds handed to the builder (its run record's
#   round=, else its data/<builder>/review-<n>.md files). The reviewer is
#   independent when it is another task and runs on a harness the builder was
#   never dispatched on or, both models known, a model the builder was never
#   dispatched on (its task record and data/dispatch-record.jsonl); anything
#   else is not-independent.
#
# HOLDS (fm_review_hold, fm_review_hold_lift). The version before refuses a
#   merge while state/<id>.fix-check says required=1 and a state other than
#   pass. A hold writes required=1, state=error and reason=<why> there, keeps
#   the record's own values as held_required=, held_state= and held_reason=,
#   and adds a token to hold= (`link:<attempt>` while a review has not been
#   handed over, `round:<n>` while a review round's handover is under way,
#   `verdict` while the merge check finds the links unproven).
#   Lifting removes one token; the last one restores the held values. While
#   hold= stands, bin/fm-fix-check-lib.sh reads and writes those three keys
#   through held_*, so a real check keeps working. This version never takes
#   state=pass alone as proof. Every hold write takes state/.<id>.fix-check.lock.
#
# THE MERGE CHECK (fm_review_links_verdict) prints one line per attempt that
#   names the build or its pull request, `<attempt>\tLinked|Blocked\t<why>`,
#   then `LINKS: clear` or `LINKS: blocked`. Blocked: an unreadable proof; a
#   link that is not-independent or names another builder; an unlinked
#   attempt with no recovered link; a link of this pull request whose
#   findings are missing, unreadable or name another attempt or head; a
#   findings record with no link. Links of another pull request of the same
#   build are left out. Each Blocked attempt reaches the architect once. Then
#   THE FINDINGS VERDICT (below) shows each critical finding of the last
#   review round Fixed, Accepted or Blocked; one Blocked refuses too.

# _fm_rp_sha256: the hex sha256 of standard input.
_fm_rp_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -c1-64
  else
    shasum -a 256 | cut -c1-64
  fi
}

# fm_proof_publish <dir> <name> <json>: publish one proof (see the header).
# Sets FM_PROOF_STATUS to published or exists; on a refusal sets FM_PROOF_WHY
# and fails.
fm_proof_publish() {
  local dir=$1 name=$2 body=$3 final tmp sum t pid
  FM_PROOF_STATUS='' FM_PROOF_WHY=''
  case "$name" in '' | .* | */*) FM_PROOF_WHY="'$name' is not a proof name"; return 1 ;; esac
  final=$dir/$name
  body=$(jq -ce 'if type == "object" then . else error("not an object") end' <<< "$body" 2>/dev/null) && [ -n "$body" ] \
    && [[ "$body" != *$'\n'* ]] || { FM_PROOF_WHY="the $name record is not one JSON object"; return 1; }
  mkdir -p "$dir" 2>/dev/null || { FM_PROOF_WHY="the folder $dir could not be made"; return 1; }
  sum=$(printf '%s\n' "$body" | _fm_rp_sha256) || { FM_PROOF_WHY='no sha256 tool'; return 1; }
  # A temp name a cut left behind is dropped once its writer is gone.
  for t in "$dir/.$name".tmp.*; do
    [ -e "$t" ] || continue
    pid=${t##*.}
    case "$pid" in '' | *[!0-9]*) continue ;; esac
    kill -0 "$pid" 2>/dev/null || rm -f -- "$t"
  done
  tmp=$dir/.$name.tmp.${BASHPID:-$$}
  if ! printf '%s\nsha256=%s\n' "$body" "$sum" > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    FM_PROOF_WHY="$final could not be written"
    return 1
  fi
  if ln -- "$tmp" "$final" 2>/dev/null; then
    rm -f -- "$tmp"
    FM_PROOF_STATUS=published
    return 0
  fi
  rm -f -- "$tmp"
  if [ -f "$final" ] && [ "$(cat -- "$final" 2>/dev/null; printf x)" = "$(printf '%s\nsha256=%s\nx' "$body" "$sum")" ]; then
    FM_PROOF_STATUS=exists
    return 0
  fi
  if [ -e "$final" ]; then
    FM_PROOF_WHY="$final is already published with other content ($(sed -n 's/^sha256=//p' "$final" 2>/dev/null | head -n 1), not $sum)"
  else
    FM_PROOF_WHY="$final could not be published"
  fi
  return 1
}

# fm_proof_read <file>: read one proof once (see the header). Sets
# FM_PROOF_BODY to its JSON line; on a refusal sets FM_PROOF_WHY and fails.
# With FM_TEST_SEAM=1, FM_PROOF_SEAM_AFTER_READ runs right after the read.
fm_proof_read() {
  local file=$1 raw body rest sum
  FM_PROOF_BODY='' FM_PROOF_WHY=''
  if [ ! -e "$file" ]; then FM_PROOF_WHY="$file is missing"; return 1; fi
  raw=$(cat -- "$file" 2>/dev/null && printf x) || raw=''
  [[ "$raw" == *x ]] || { FM_PROOF_WHY="$file could not be read"; return 1; }
  raw=${raw%x}
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_PROOF_SEAM_AFTER_READ:-}" ]; then
    eval "$FM_PROOF_SEAM_AFTER_READ" || true
  fi
  [[ "$raw" == *$'\n'* ]] || { FM_PROOF_WHY="$file has no sha256 line"; return 1; }
  body=${raw%%$'\n'*}
  rest=${raw#*$'\n'}
  case "$rest" in
    sha256=*$'\n') rest=${rest%$'\n'} ;;
    *) FM_PROOF_WHY="$file has no sha256 line as its last line"; return 1 ;;
  esac
  [[ "$rest" != *$'\n'* ]] || { FM_PROOF_WHY="$file has more than one line after its record"; return 1; }
  sum=${rest#sha256=}
  [ "$(printf '%s\n' "$body" | _fm_rp_sha256)" = "$sum" ] \
    || { FM_PROOF_WHY="$file does not match its sha256 ($sum)"; return 1; }
  jq -e 'type == "object" and .v == 1 and (.kind | type) == "string"' <<< "$body" >/dev/null 2>&1 \
    || { FM_PROOF_WHY="$file's record is not one versioned JSON object"; return 1; }
  FM_PROOF_BODY=$body
}

# _fm_rp_get <json> <jq filter>: one raw value of a record read once.
_fm_rp_get() { jq -r "$2 // empty" <<< "$1" 2>/dev/null; }

# --- holds ----------------------------------------------------------------------

# _fm_rp_kv <file> <key>: one key of a key=value record.
_fm_rp_kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

# _fm_rp_kv_write <file> <key=value | !key>...: replace those keys, and drop
# each !key, in one rename, keeping every other line (the same shape as the
# session runner's writer).
_fm_rp_kv_write() {
  local rec=$1 tmp kv
  shift
  tmp=$(mktemp "$rec.tmp.XXXXXX" 2>/dev/null) || return 1
  {
    if [ -f "$rec" ]; then
      awk -F= -v keys="$(for kv in "$@"; do kv=${kv#!}; printf '%s ' "${kv%%=*}"; done)" '
        BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
        !($1 in drop)' "$rec" || exit 1
    fi
    for kv in "$@"; do case "$kv" in '!'*) ;; *) printf '%s\n' "$kv" ;; esac; done
  } > "$tmp" && mv -f "$tmp" "$rec" && return 0
  rm -f "$tmp"
  return 1
}

# _fm_rp_hold_locked <state> <id> <command...>: run it under the record's lock.
_fm_rp_hold_locked() {
  local lock="$1/.$2.fix-check.lock" rc
  shift 2
  fm_lock_acquire_wait_bounded "$lock" 60 2>/dev/null || return 1
  "$@" && rc=0 || rc=$?
  fm_lock_release "$lock" >/dev/null 2>&1 || true
  return "$rc"
}

_fm_rp_hold_add() {  # <file> <token> <why>
  local file=$1 tokens
  tokens=$(_fm_rp_kv "$file" hold)
  case " $tokens " in *" $2 "*) return 0 ;; esac
  if [ -z "$tokens" ]; then
    _fm_rp_kv_write "$file" required=1 state=error "reason=$3" "hold=$2" \
      "held_required=$(_fm_rp_kv "$file" required)" "held_state=$(_fm_rp_kv "$file" state)" \
      "held_reason=$(_fm_rp_kv "$file" reason)"
  else
    _fm_rp_kv_write "$file" required=1 state=error "reason=$3" "hold=$tokens $2"
  fi
}

_fm_rp_hold_drop() {  # <file> <token>
  local file=$1 tokens left t
  tokens=$(_fm_rp_kv "$file" hold)
  case " $tokens " in *" $2 "*) ;; *) return 0 ;; esac
  left=
  for t in $tokens; do [ "$t" = "$2" ] || left="$left${left:+ }$t"; done
  if [ -n "$left" ]; then
    _fm_rp_kv_write "$file" "hold=$left"
  elif ! grep -v -e '^hold=' -e '^held_[a-z]*=' -e '^required=' -e '^state=' -e '^reason=' "$file" | grep -qv '=$' \
    && [ -z "$(_fm_rp_kv "$file" held_required)$(_fm_rp_kv "$file" held_state)$(_fm_rp_kv "$file" held_reason)" ]; then
    # A record the hold created, with nothing of its own, goes again, in one
    # write: the version before reads that file as round two's check.
    rm -f "$file"
  else
    _fm_rp_kv_write "$file" "required=$(_fm_rp_kv "$file" held_required)" "state=$(_fm_rp_kv "$file" held_state)" \
      "reason=$(_fm_rp_kv "$file" held_reason)" '!hold' '!held_required' '!held_state' '!held_reason'
  fi
}

# fm_review_hold <state> <id> <token> <why>: hold the build for the version
# before (see HOLDS). A token already held is kept.
fm_review_hold() {
  [ -n "$2" ] && [ -n "$3" ] || return 1
  _fm_rp_hold_locked "$1" "$2" _fm_rp_hold_add "$1/$2.fix-check" "$3" "${4:-review proof is not complete}"
}

# fm_review_hold_lift <state> <id> <token>: drop one token; the last restores
# the record's own values.
fm_review_hold_lift() {
  [ -f "$1/$2.fix-check" ] || return 0
  _fm_rp_hold_locked "$1" "$2" _fm_rp_hold_drop "$1/$2.fix-check" "$3"
}

# fm_review_holds <state> <id>: the tokens held, space-separated.
fm_review_holds() { _fm_rp_kv "$1/$2.fix-check" hold; }

# --- links ----------------------------------------------------------------------

# _fm_rp_repo <dir>: owner/repo of a checkout's origin on GitHub.
_fm_rp_repo() {
  git -C "$1" remote get-url origin 2>/dev/null \
    | sed -E -n 's#^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)([^/]+/[^/]+)$#\2#p' | sed 's/\.git$//'
}

# _fm_rp_pr_repo <url>: owner/repo of a GitHub pull request URL.
_fm_rp_pr_repo() { printf '%s\n' "$1" | sed -n 's#^https://github\.com/\([^/]*/[^/]*\)/pull/[0-9][0-9]*$#\1#p'; }

# _fm_rp_round <state> <data> <builder>: the round a review of it opens.
_fm_rp_round() {
  local n f
  if [ -f "$1/$3.session-runner" ]; then
    n=$(_fm_rp_kv "$1/$3.session-runner" round)
    case "$n" in '' | *[!0-9]*) n=0 ;; esac
    printf '%s\n' $((n + 1))
    return 0
  fi
  n=1
  for f in "$2/$3"/review-[0-9]*.md; do [ ! -f "$f" ] || n=$((n + 1)); done
  printf '%s\n' "$n"
}

# _fm_rp_independent <data> <state> <builder> <reviewer task> <harness> <model>:
# succeed when the reviewer is independent of the builder (see PROVEN); prints
# why not.
_fm_rp_independent() {
  local data=$1 state=$2 b=$3 rt=$4 rh=$5 rm=$6 pairs h m
  [ "$rm" != default ] || rm=
  [ "$rt" != "$b" ] || { printf 'the reviewer is the build task itself\n'; return 1; }
  [ -n "$rh" ] || { printf 'the reviewer has no harness\n'; return 1; }
  pairs=$(printf '%s\t%s\n' "$(_fm_rp_kv "$state/$b.meta" harness)" "$(_fm_rp_kv "$state/$b.meta" model)")
  if [ -f "$data/dispatch-record.jsonl" ]; then
    pairs="$pairs"$'\n'$(jq -Rr --arg t "$b" '(try fromjson catch null)
      | select(type == "object" and .task == $t and (.event == "dispatch.spawned" or .event == "dispatch.relaunched"))
      | "\(.profile.harness // "")\t\(.profile.model // "")"' "$data/dispatch-record.jsonl" 2>/dev/null)
  fi
  while IFS=$'\t' read -r h m; do
    [ -n "$h$m" ] || continue
    [ "$m" != default ] || m=
    [ "$h" = "$rh" ] || continue
    if [ -z "$rm" ] || [ -z "$m" ]; then
      printf 'the reviewer runs on %s, as the builder was dispatched, and a model of the two is not known\n' "$rh"
      return 1
    fi
    if [ "$m" = "$rm" ]; then
      printf 'the reviewer runs on %s %s, a profile the builder was dispatched on\n' "$rh" "$rm"
      return 1
    fi
  done <<< "$pairs"
  return 0
}

# fm_review_link_resolve <state> <data> <type> <review-of> <reviewer task>
# <harness> <model>: print the link of one review or fix check as one JSON
# object (see PROVEN), with `status` proven, not-independent, missing or
# ambiguous. Reads the forge once.
fm_review_link_resolve() {
  local state=$1 data=$2 type=$3 of=$4 rt=$5 rh=$6 rm=$7
  local url='' view='' branch='' head='' repo='' meta t cands='' n=0 builder='' why='' status spec round taskpr proj
  [ "$rm" != default ] || rm=
  case "$of" in
    https://*) url=$of ;;
    *)
      if [ -f "$state/$of.meta" ]; then
        url=$(_fm_rp_kv "$state/$of.meta" pr)
        if [ -z "$url" ]; then
          branch=$(_fm_rp_kv "$state/$of.meta" branch)
          proj=$(_fm_rp_kv "$state/$of.meta" project)
          repo=$(_fm_rp_repo "$proj")
          if [ -n "$branch" ] && [ -n "$repo" ]; then
            view=$(fm_run_timed "${FM_REVIEW_PROOF_FORGE_SECS:-30}" gh pr view "$branch" --repo "$repo" --json headRefName,headRefOid,url 2>/dev/null) || view=
          fi
        fi
      fi
      ;;
  esac
  if [ -z "$view" ] && [ -n "$url" ]; then
    view=$(fm_run_timed "${FM_REVIEW_PROOF_FORGE_SECS:-30}" gh pr view "$url" --json headRefName,headRefOid,url 2>/dev/null) || view=
  fi
  if [ -n "$view" ]; then
    branch=$(_fm_rp_get "$view" .headRefName)
    head=$(_fm_rp_get "$view" .headRefOid)
    url=$(_fm_rp_get "$view" .url)
    printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?' || head=
  fi
  repo=$(_fm_rp_pr_repo "$url")
  if [ -z "$head" ] || [ -z "$branch" ] || [ -z "$repo" ]; then
    status=missing
    why="the pull request ${url:-of $of} could not be read from the forge (its head branch and full head)"
    [ -n "$url" ] || why="no pull request is recorded for $of"
  else
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      t=${meta##*/}
      t=${t%.meta}
      [ "$t" != "$rt" ] || continue
      [ "$(_fm_rp_kv "$meta" kind)" = ship ] || continue
      [ "$(_fm_rp_kv "$meta" branch)" = "$branch" ] || continue
      [ "$(_fm_rp_repo "$(_fm_rp_kv "$meta" project)")" = "$repo" ] || continue
      taskpr=$(_fm_rp_kv "$meta" pr)
      [ -z "$taskpr" ] || [ "$taskpr" = "$url" ] || continue
      cands="$cands$t"$'\n'
      n=$((n + 1))
    done
    cands=$(printf '%s' "$cands" | LC_ALL=C sort -u)
    if [ "$n" = 0 ]; then
      status=missing
      why="no ship task in this home has branch $branch of $repo"
    elif [ "$n" -gt 1 ]; then
      status=ambiguous
      why="more than one task has branch $branch of $repo: $(printf '%s' "$cands" | paste -sd ' ' -)"
    else
      builder=$cands
      case "$of" in
        https://*) status=proven ;;
        *) if [ "$of" = "$builder" ]; then status=proven; else
             status=missing
             why="the review names $of, but $url belongs to $builder"
             cands=$(printf '%s\n%s\n' "$of" "$builder" | LC_ALL=C sort -u)
             builder=
           fi ;;
      esac
    fi
  fi
  # A task named as written is a candidate even when the forge cannot be read.
  case "$of" in https://*) ;; *) [ ! -f "$state/$of.meta" ] || [ -n "$builder" ] || cands=$(printf '%s\n%s\n' "$cands" "$of" | grep . | LC_ALL=C sort -u) ;; esac
  if [ -z "$cands" ] && [ -n "$url" ]; then
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      [ "$(_fm_rp_kv "$meta" pr)" = "$url" ] || continue
      t=${meta##*/}
      cands="$cands${t%.meta}"$'\n'
    done
    cands=$(printf '%s' "$cands" | LC_ALL=C sort -u)
  fi
  spec='' round=''
  if [ "$status" = proven ]; then
    if ! why=$(_fm_rp_independent "$data" "$state" "$builder" "$rt" "$rh" "$rm"); then
      status=not-independent
    else
      why=
    fi
    spec=$(_fm_rp_kv "$state/$builder.meta" spec)
    round=$(_fm_rp_round "$state" "$data" "$builder")
  fi
  jq -cn --arg type "$type" --arg of "$of" --arg builder "$builder" --arg spec "$spec" --arg pr "$url" \
    --arg branch "$branch" --arg head "$head" --arg round "$round" --arg rt "$rt" --arg rh "$rh" --arg rm "$rm" \
    --arg status "$status" --arg why "$why" --arg cands "$cands" '
    def n: if . == "" then null else . end;
    {type: $type, of: $of, builder: ($builder | n), spec: ($spec | n), pr: ($pr | n), branch: ($branch | n),
     head: ($head | n), round: (if $round == "" then null else ($round | tonumber) end),
     reviewer: {task: $rt, harness: ($rh | n), model: ($rm | n)}, status: $status, why: ($why | n),
     candidates: ($cands | split("\n") | map(select(. != "")))}'
}

# fm_review_link_publish <data> <attempt> <link-json>: publish the link where it
# belongs: data/<builder>/link-<attempt> when the builder is known, else
# data/review-proof/unlinked-<attempt>. Prints the published path.
fm_review_link_publish() {
  local data=$1 attempt=$2 link=$3 builder dir name body
  builder=$(_fm_rp_get "$link" .builder)
  if [ -n "$builder" ]; then
    dir=$data/$builder name=link-$attempt
    body=$(jq -c --arg a "$attempt" '{v: 1, kind: "link", attempt: $a, type, builder, spec, pr, branch, head, round,
      reviewer, status, why, recovered: (.recovered // false)}' <<< "$link") || return 1
  else
    dir=$data/review-proof name=unlinked-$attempt
    body=$(jq -c --arg a "$attempt" '{v: 1, kind: "unlinked", attempt: $a, type, of, pr, head, candidates, reviewer,
      status, why}' <<< "$link") || return 1
  fi
  fm_proof_publish "$dir" "$name" "$body" || return 1
  printf '%s\n' "$dir/$name"
}

# fm_review_link_find <data> <attempt>: the path of the attempt's link: its
# link-<attempt> in exactly one builder folder, else its unlinked record.
# Fails when there is none, or links in more than one folder.
fm_review_link_find() {
  local data=$1 attempt=$2 f found='' n=0
  for f in "$data"/*/link-"$attempt"; do
    [ -f "$f" ] || continue
    found=$f
    n=$((n + 1))
  done
  [ "$n" -le 1 ] || return 1
  if [ -n "$found" ]; then printf '%s\n' "$found"; return 0; fi
  [ -f "$data/review-proof/unlinked-$attempt" ] || return 1
  printf '%s\n' "$data/review-proof/unlinked-$attempt"
}

# fm_review_link_line <link-json>: the line the reviewer's launch brief gets.
fm_review_link_line() {
  jq -r 'if .status == "proven" then
      "Review link: this review is of build task \(.builder), pull request \(.pr), at head \(.head), review round \(.round). Review that head, and say in your report which commit you read."
    elif .head != null then
      "Review link: firstmate could not prove which build this review is of (\(.status): \(.why // "")); review commit \(.head), and say in your report which commit you read."
    else
      "Review link: firstmate could not link this review to one build (\(.status): \(.why // "")); review what your instructions name, and say in your report which commit you read."
    end' <<< "$1"
}

# fm_review_link_hold_all <state> <link-json> <attempt>: hold every build the
# link names (its builder, else its candidates) with link:<attempt>.
fm_review_link_hold_all() {
  local state=$1 link=$2 attempt=$3 t why rc=0
  why="review $attempt has not handed over its findings"
  [ "$(_fm_rp_get "$link" .status)" = proven ] || why="review $attempt is not linked to one build ($(_fm_rp_get "$link" .status))"
  while IFS= read -r t; do
    [ -n "$t" ] && [ -f "$state/$t.meta" ] || continue
    fm_review_hold "$state" "$t" "link:$attempt" "$why" || rc=1
  done < <(jq -r '(if .builder != null then [.builder] else .candidates end)[]' <<< "$link" 2>/dev/null)
  return "$rc"
}

# _fm_rp_architect <state> <builder>: the repository whose architect hears of
# missing evidence: the spec's, else the project's directory name.
_fm_rp_architect() {
  local repo
  repo=$(_fm_rp_kv "$1/$2.meta" spec | sed -n 's|^[^/#]*/\([^/#]*\)#[0-9][0-9]*$|\1|p')
  [ -n "$repo" ] || repo=$(basename "$(_fm_rp_kv "$1/$2.meta" project)" 2>/dev/null)
  printf '%s\n' "$repo"
}

# fm_review_tell_once <config> <state> <data> <builder> <id> <note>: tell the
# architect of the build's spec once, by board id; a home without a board
# command, or a send that fails, gets a wake carrying the note. The told-<id>
# proof makes every later call a no-op.
fm_review_tell_once() {
  local config=$1 state=$2 data=$3 b=$4 id=$5 note=$6 repo cmd body
  id=$(printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '-')
  [ ! -e "$data/review-proof/told-$id" ] || return 0
  body=$(jq -cn --arg id "$id" --arg b "$b" --arg note "$note" '{v: 1, kind: "told", id: $id, builder: $b, note: $note}')
  fm_proof_publish "$data/review-proof" "told-$id" "$body" || return 0
  [ "$FM_PROOF_STATUS" = published ] || return 0
  repo=$(_fm_rp_architect "$state" "$b")
  cmd=$(fm_board_command "$config" 2>/dev/null) || cmd=
  if [ -z "$repo" ] || [ -z "$cmd" ] || ! "$cmd" tell --to "architect-$repo" "$note" --id "$id" >/dev/null 2>&1; then
    fm_wake_append check "board-tell:$id" "check: board-tell $id: tell architect-${repo:-SPEC-REPO}: $note" 2>/dev/null || true
  fi
  return 0
}

# _fm_rp_link_named <link-json>: the builds a link names, one per line: its
# builder, else its candidates.
_fm_rp_link_named() { jq -r '(if .builder != null then [.builder] else (.candidates // []) end)[]' <<< "$1" 2>/dev/null; }

# fm_review_launch_failed <state> <data> <attempt> <exit status>: the reviewer
# never started: publish launchfail-<attempt> beside its link and lift the
# holds it put on the builds it names.
fm_review_launch_failed() {
  local state=$1 data=$2 attempt=$3 status=$4 path link t rc=0
  path=$(fm_review_link_find "$data" "$attempt") || return 1
  fm_proof_read "$path" || return 1
  link=$FM_PROOF_BODY
  fm_proof_publish "${path%/*}" "launchfail-$attempt" \
    "$(jq -cn --arg a "$attempt" --arg s "$status" '{v: 1, kind: "launchfail", attempt: $a, status: ($s | tonumber? // $s)}')" || return 1
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    fm_review_hold_lift "$state" "$t" "link:$attempt" || rc=1
  done < <(_fm_rp_link_named "$link")
  return "$rc"
}

# fm_review_relaunch_link <state> <data> <attempt> <harness> <model> <gen>:
# a relaunched reviewer continues its own attempt: read its link once, and
# when it now runs on another harness or model than the link and its last
# profile record name, publish profile-<attempt>-<gen> beside the link before
# it starts. Prints the link; fails with FM_PROOF_WHY.
fm_review_relaunch_link() {
  local state=$1 data=$2 attempt=$3 h=$4 m=$5 gen=$6 path link was f at best=-1
  [ "$m" != default ] || m=
  if ! path=$(fm_review_link_find "$data" "$attempt"); then
    FM_PROOF_WHY="its attempt $attempt has no link, or links in more than one build's folder"
    return 1
  fi
  fm_proof_read "$path" || return 1
  link=$FM_PROOF_BODY
  [ "$(_fm_rp_get "$link" .attempt)" = "$attempt" ] || { FM_PROOF_WHY="$path names another attempt"; return 1; }
  was=$(jq -r '"\(.reviewer.harness // "")\t\(.reviewer.model // "")"' <<< "$link")
  for f in "${path%/*}/profile-$attempt"-*; do
    [ -f "$f" ] || continue
    fm_proof_read "$f" || return 1
    # The newest profile record names what the reviewer last ran on.
    at=$(jq -r '.at // 0' <<< "$FM_PROOF_BODY")
    case "$at" in '' | *[!0-9]*) at=0 ;; esac
    [ "$at" -lt "$best" ] && continue
    best=$at
    was=$(jq -r '"\(.harness // "")\t\(.model // "")"' <<< "$FM_PROOF_BODY")
  done
  if [ "$was" != "$h"$'\t'"$m" ]; then
    fm_proof_publish "${path%/*}" "profile-$attempt-$gen" \
      "$(jq -cn --arg a "$attempt" --arg g "$gen" --arg h "$h" --arg m "$m" --arg at "$(date +%s)" \
        '{v: 1, kind: "profile", attempt: $a, gen: $g, harness: $h, model: (if $m == "" then null else $m end), at: ($at | tonumber)}')" \
      || return 1
  fi
  printf '%s\n' "$link"
}

# fm_review_relaunch_refuse <config> <state> <data> <reviewer> <why>: a
# reviewer that cannot continue a linked attempt holds the build it names
# (review_of_task, else the task whose pr= is review_of, else review_of as a
# task), wakes firstmate and tells the architect once.
fm_review_relaunch_refuse() {
  local config=$1 state=$2 data=$3 id=$4 why=$5 of of_task t note
  of=$(_fm_rp_kv "$state/$id.meta" review_of)
  of_task=$(_fm_rp_kv "$state/$id.meta" review_of_task)
  {
    [ -z "$of_task" ] || printf '%s\n' "$of_task"
    case "$of" in
      *://*) grep -lxF "pr=$of" "$state"/*.meta 2>/dev/null | sed 's#.*/##; s#\.meta$##' ;;
      ?*) printf '%s\n' "$of" ;;
    esac
  } | LC_ALL=C sort -u | while IFS= read -r t; do
    [ -n "$t" ] && [ "$t" != "$id" ] && [ -f "$state/$t.meta" ] || continue
    fm_review_hold "$state" "$t" "relaunch:$id" "review $id was relaunched without its link: $why" \
      || echo "warning: could not hold $t for review $id's unlinked relaunch" >&2
    note="The review $id of $t was relaunched but could not continue a linked attempt ($why), so it was not started, and $t cannot merge until this is resolved. Evidence: $id's task record and data/$t/ in firstmate's home."
    fm_wake_append check "review-relaunch:$id:$t" "check: review-relaunch $id: $note" 2>/dev/null || true
    fm_review_tell_once "$config" "$state" "$data" "$t" "reviewrelaunch-$id-$t" "$note"
  done
}

# fm_review_tell_unproven <config> <state> <data> <attempt> <link-json>: an
# unproven link reaches the architect of every build it names, once each.
fm_review_tell_unproven() {
  local config=$1 state=$2 data=$3 attempt=$4 link=$5 t note
  note="The review $(_fm_rp_get "$link" .reviewer.task) could not be linked to one build ($(_fm_rp_get "$link" .status): $(_fm_rp_get "$link" .why)), so the builds it may be of cannot merge until it is proven. Evidence: data/review-proof/ in firstmate's home."
  while IFS= read -r t; do
    [ -n "$t" ] && [ -f "$state/$t.meta" ] || continue
    fm_review_tell_once "$config" "$state" "$data" "$t" "reviewproof-$t-$attempt" "$note"
  done < <(_fm_rp_link_named "$link")
  return 0
}

# fm_review_started_once <config> <state> <data> <attempt> <link-json>: the ledger's
# review.started for the attempt, written once (bin/fm-fleet-ledger.sh skips
# an attempt it already holds).
fm_review_started_once() {
  local config=$1 state=$2 data=$3 attempt=$4 link=$5 rt of pr round
  [ -e "$config/fleet-ledger" ] || return 0
  rt=$(_fm_rp_get "$link" .reviewer.task)
  # `of`, `pr` and `round` keep their meaning (docs/fleet-ledger.md) when the
  # link is unproven: the reviewed task as named when this home holds it, the
  # pull request as named or recorded, and that task's next round.
  of=$(_fm_rp_get "$link" .builder)
  if [ -z "$of" ]; then
    of=$(_fm_rp_get "$link" .of)
    case "$of" in *://* | '') of= ;; *) [ -f "$state/$of.meta" ] || of= ;; esac
  fi
  pr=$(_fm_rp_get "$link" .pr)
  round=$(_fm_rp_get "$link" .round)
  [ -n "$round" ] || [ -z "$of" ] || round=$(_fm_rp_round "$state" "$data" "$of")
  FM_HOME=${FM_HOME:-} FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config "${FM_REVIEW_PROOF_BIN:-$(dirname "${BASH_SOURCE[0]}")}/fm-fleet-ledger.sh" \
    review_started "$rt" "${of:--}" "${pr:--}" "${round:--}" --attempt "$attempt" --kind "$(_fm_rp_get "$link" .type)" \
    --head "$(_fm_rp_get "$link" .head)" --link "$(_fm_rp_get "$link" .status)" \
    --harness "$(_fm_rp_get "$link" .reviewer.harness)" --model "$(_fm_rp_get "$link" .reviewer.model)"
}

# fm_review_findings_publish <data> <link-path> <counts-json>: publish the
# attempt's findings record, its head copied from that link read once.
# Prints "<attempt>\t<head>"; fails naming why.
fm_review_findings_publish() {
  local data=$1 path=$2 counts=$3 link attempt builder body
  fm_proof_read "$path" || return 1
  link=$FM_PROOF_BODY
  [ "$(_fm_rp_get "$link" .kind)" = link ] || { FM_PROOF_WHY="$path is not a link"; return 1; }
  attempt=$(_fm_rp_get "$link" .attempt)
  builder=$(_fm_rp_get "$link" .builder)
  body=$(jq -c --argjson c "$counts" '{v: 1, kind: "findings", attempt, type, builder, pr, head, round} + $c' <<< "$link") || return 1
  fm_proof_publish "$data/$builder" "findings-$attempt" "$body" || return 1
  printf '%s\t%s\n' "$attempt" "$(_fm_rp_get "$link" .head)"
}

# fm_review_links_open <data> <builder> <round>: the link paths of the round
# that are proven and have neither findings nor a failed launch, one per line.
fm_review_links_open() {
  local data=$1 b=$2 round=$3 f attempt
  for f in "$data/$b"/link-*; do
    [ -f "$f" ] || continue
    attempt=${f##*/link-}
    [ ! -e "$data/$b/findings-$attempt" ] && [ ! -e "$data/$b/launchfail-$attempt" ] || continue
    fm_proof_read "$f" || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .type)" = review ] || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .status)" = proven ] || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .round)" = "$round" ] || continue
    printf '%s\n' "$f"
  done
}

# fm_review_round_named <data> <builder> <round> <attempts>: the reviews named
# for a handover (one attempt per line) are every review of the round that is
# open, and nothing else. Prints why not and fails.
fm_review_round_named() {
  local data=$1 b=$2 round=$3 named=$4 a f r left=''
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    f=$data/$b/link-$a
    fm_proof_read "$f" || { printf 'review %s is not linked to %s (%s)\n' "$a" "$b" "$FM_PROOF_WHY"; return 1; }
    r=$(_fm_rp_get "$FM_PROOF_BODY" .round)
    if [ -e "$data/$b/findings-$a" ]; then
      printf 'review %s was already handed over, in review round %s\n' "$a" "$r"
      return 1
    fi
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .type)" = review ] || { printf '%s is a fix check, not a review\n' "$a"; return 1; }
    if [ "$r" != "$round" ]; then
      printf 'review %s is of review round %s, which is already handed over; this handover is round %s\n' "$a" "$r" "$round"
      return 1
    fi
    if [ "$(_fm_rp_get "$FM_PROOF_BODY" .status)" != proven ] || [ -e "$data/$b/launchfail-$a" ]; then
      printf 'review %s is not a proven review that ran (%s)\n' "$a" "$(_fm_rp_get "$FM_PROOF_BODY" .status)"
      return 1
    fi
  done <<< "$named"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    a=${f##*/link-}
    printf '%s\n' "$named" | grep -qxF -- "$a" || left="$left${left:+, }$a"
  done < <(fm_review_links_open "$data" "$b" "$round")
  [ -z "$left" ] || { printf 'review round %s of %s also has %s, not named here; name every review of the round with --review, their findings in one file, so the builder gets one list\n' "$round" "$b" "$left"; return 1; }
}

# fm_review_links_unhanded <data> <builder> <pr-url>: the proven reviews of the
# build's pull request, of any round, that ran and are not handed over yet,
# one attempt per line. A fix check waits for them (widening for a required
# review).
fm_review_links_unhanded() {
  local data=$1 b=$2 url=$3 f a
  for f in "$data/$b"/link-*; do
    [ -f "$f" ] || continue
    a=${f##*/link-}
    [ ! -e "$data/$b/findings-$a" ] && [ ! -e "$data/$b/launchfail-$a" ] || continue
    fm_proof_read "$f" || { printf '%s\n' "$a"; continue; }
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .type)" = review ] || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .status)" = proven ] || continue
    [ "$(_fm_rp_get "$FM_PROOF_BODY" .pr)" = "$url" ] || continue
    printf '%s\n' "$a"
  done
}

# fm_review_recover <state> <data> <builder>: re-prove every unlinked attempt
# that names the build or its pull request; only a unique proven match is
# recovered, as link-<attempt> in that builder's folder (recovered: true),
# keeping the head the review was given at dispatch (an unlinked record with
# no head is never recovered). Prints each recovered attempt.
fm_review_recover() {
  local state=$1 data=$2 b=$3 f u url of rt rh rm link attempt reviewed
  url=$(_fm_rp_kv "$state/$b.meta" pr)
  for f in "$data/review-proof"/unlinked-*; do
    [ -f "$f" ] || continue
    fm_proof_read "$f" || continue
    u=$FM_PROOF_BODY
    jq -e --arg b "$b" --arg url "$url" '(.candidates | index($b)) != null or ($url != "" and .pr == $url) or .of == $b' <<< "$u" >/dev/null 2>&1 || continue
    attempt=$(_fm_rp_get "$u" .attempt)
    ! fm_review_link_find "$data" "$attempt" | grep -q '/link-' || continue
    of=$(_fm_rp_get "$u" .of)
    rt=$(_fm_rp_get "$u" .reviewer.task)
    rh=$(_fm_rp_get "$u" .reviewer.harness)
    rm=$(_fm_rp_get "$u" .reviewer.model)
    # The head is the one the review was given at dispatch: a review whose
    # head was never read cannot show what it judged, so it stays unlinked.
    reviewed=$(_fm_rp_get "$u" .head)
    [ -n "$reviewed" ] || continue
    link=$(fm_review_link_resolve "$state" "$data" "$(_fm_rp_get "$u" .type)" "$of" "$rt" "$rh" "$rm") || continue
    [ "$(_fm_rp_get "$link" .status)" = proven ] && [ "$(_fm_rp_get "$link" .builder)" = "$b" ] || continue
    link=$(jq -c --arg h "$reviewed" '. + {head: $h, recovered: true}' <<< "$link") || continue
    fm_review_link_publish "$data" "$attempt" "$link" >/dev/null || continue
    printf '%s\n' "$attempt"
  done
}

# fm_review_round_read <data> <builder> <round> <pr-url>: read round-<round>
# once and check it: its sum, kind, task, round and pull request, its
# checklist's bytes against checklist_sha256, and each review it lists handed
# over in that round. Sets FM_PROOF_BODY; fails with FM_PROOF_WHY naming what
# differs.
fm_review_round_read() {
  local data=$1 b=$2 round=$3 url=$4 f=$1/$2/round-$3 body v a fb
  fm_proof_read "$f" || { FM_PROOF_WHY="review round $round of $b is not recorded cleanly: $FM_PROOF_WHY"; return 1; }
  body=$FM_PROOF_BODY
  for v in "kind round" "task $b" "round $round"; do
    [ "$(_fm_rp_get "$body" ".${v%% *}")" = "${v#* }" ] \
      || { FM_PROOF_WHY="$f names ${v%% *} $(_fm_rp_get "$body" ".${v%% *}" | grep . || printf '(none)'), not ${v#* }"; return 1; }
  done
  if [ -n "$url" ] && [ "$(_fm_rp_get "$body" .pr)" != "$url" ]; then
    FM_PROOF_WHY="$f names the pull request $(_fm_rp_get "$body" .pr | grep . || printf '(none)'), not $url"
    return 1
  fi
  v=$(_fm_rp_sha256 < "$data/$b/$(_fm_rp_get "$body" .checklist)" 2>/dev/null) || v=
  if [ "$v" != "$(_fm_rp_get "$body" .checklist_sha256)" ]; then
    FM_PROOF_WHY="$f says its checklist's sum is $(_fm_rp_get "$body" .checklist_sha256), but data/$b/$(_fm_rp_get "$body" .checklist) sums to ${v:-(unreadable)}"
    return 1
  fi
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    fm_proof_read "$data/$b/findings-$a" || { FM_PROOF_WHY="$f lists review $a, whose findings record does not read: $FM_PROOF_WHY"; return 1; }
    fb=$FM_PROOF_BODY
    [ "$(_fm_rp_get "$fb" .round)" = "$round" ] \
      || { FM_PROOF_WHY="$f lists review $a, whose findings record is of round $(_fm_rp_get "$fb" .round), not $round"; return 1; }
  done < <(jq -r '.links[]? // empty' <<< "$body")
  FM_PROOF_BODY=$body
}

# fm_review_rounds_verdict <state> <data> <builder> <pr-url>: one line per
# review round that is not proven handed over, `round-<n>\tBlocked\t<why>`,
# then `ROUNDS: clear` or `ROUNDS: blocked`.
fm_review_rounds_verdict() {
  local state=$1 data=$2 b=$3 url=$4 t n f blocked=0
  for t in $(fm_review_holds "$state" "$b"); do
    case "$t" in round:*) ;; *) continue ;; esac
    n=${t#round:}
    blocked=1
    if [ -e "$data/$b/round-$n" ]; then
      printf 'round-%s\tBlocked\tthe handover of review round %s published its record but did not make its last write; run bin/fm-session-runner.sh review %s again to finish it\n' "$n" "$n" "$b"
    else
      printf 'round-%s\tBlocked\tthe handover of review round %s did not finish: data/%s/round-%s is missing; run bin/fm-session-runner.sh review %s again (with the same findings) to finish it\n' "$n" "$n" "$b" "$n" "$b"
    fi
  done
  for f in "$data/$b"/round-*; do
    [ -f "$f" ] || continue
    n=${f##*/round-}
    case "$n" in '' | *[!0-9]*) continue ;; esac
    fm_review_round_read "$data" "$b" "$n" "$url" && continue
    blocked=1
    printf 'round-%s\tBlocked\t%s\n' "$n" "$FM_PROOF_WHY"
  done
  if [ "$blocked" = 1 ]; then printf 'ROUNDS: blocked\n'; return 1; fi
  printf 'ROUNDS: clear\n'
}

# fm_review_links_verdict <state> <data> <builder> <pr-url>: the merge check of
# the links (see THE MERGE CHECK). Exit 0 when clear, 1 when blocked.
fm_review_links_verdict() {
  local state=$1 data=$2 b=$3 url=$4 f attempt l fd why blocked=0 lines='' u lp t
  _fm_rp_line() { lines="$lines$1"$'\t'"$2"$'\t'"$3"$'\n'; [ "$2" != Blocked ] || blocked=1; }
  for f in "$data/$b"/link-*; do
    [ -e "$f" ] || continue
    attempt=${f##*/link-}
    case "$attempt" in .* | *.tmp.*) continue ;; esac
    if ! fm_proof_read "$f"; then _fm_rp_line "$attempt" Blocked "its link cannot be trusted: $FM_PROOF_WHY"; continue; fi
    l=$FM_PROOF_BODY
    if [ "$(_fm_rp_get "$l" .kind)" != link ] || [ "$(_fm_rp_get "$l" .attempt)" != "$attempt" ] || [ "$(_fm_rp_get "$l" .builder)" != "$b" ]; then
      _fm_rp_line "$attempt" Blocked "$f names another attempt or build ($(_fm_rp_get "$l" .attempt), $(_fm_rp_get "$l" .builder))"
      continue
    fi
    # Only links of this pull request count: an earlier one's reviews stay with it.
    [ "$(_fm_rp_get "$l" .pr)" = "$url" ] || continue
    if [ -e "$data/$b/launchfail-$attempt" ]; then
      if fm_proof_read "$data/$b/launchfail-$attempt" && [ "$(_fm_rp_get "$FM_PROOF_BODY" .attempt)" = "$attempt" ]; then continue; fi
      _fm_rp_line "$attempt" Blocked "its failed-launch record cannot be trusted: ${FM_PROOF_WHY:-it names another attempt}"
      continue
    fi
    if [ "$(_fm_rp_get "$l" .status)" != proven ]; then
      _fm_rp_line "$attempt" Blocked "its $(_fm_rp_get "$l" .type) is not independent: $(_fm_rp_get "$l" .why)"
      continue
    fi
    fd=$data/$b/findings-$attempt
    if [ ! -e "$fd" ]; then
      _fm_rp_line "$attempt" Blocked "its $(_fm_rp_get "$l" .type) of head $(_fm_rp_get "$l" .head) has no findings handed over"
      continue
    fi
    if ! fm_proof_read "$fd"; then _fm_rp_line "$attempt" Blocked "its findings cannot be trusted: $FM_PROOF_WHY"; continue; fi
    if [ "$(_fm_rp_get "$FM_PROOF_BODY" .attempt)" != "$attempt" ]; then
      _fm_rp_line "$attempt" Blocked "$fd names attempt $(_fm_rp_get "$FM_PROOF_BODY" .attempt)"
      continue
    fi
    if [ "$(_fm_rp_get "$FM_PROOF_BODY" .head)" != "$(_fm_rp_get "$l" .head)" ]; then
      _fm_rp_line "$attempt" Blocked "its findings name head $(_fm_rp_get "$FM_PROOF_BODY" .head), its link head $(_fm_rp_get "$l" .head)"
      continue
    fi
    _fm_rp_line "$attempt" Linked "$(_fm_rp_get "$l" .type) of head $(_fm_rp_get "$l" .head), round $(_fm_rp_get "$l" .round), by $(_fm_rp_get "$l" .reviewer.task)$([ "$(_fm_rp_get "$l" .recovered)" != true ] || printf ', recovered')"
  done
  # A findings record with no link of its own proves nothing.
  for f in "$data/$b"/findings-*; do
    [ -e "$f" ] || continue
    attempt=${f##*/findings-}
    [ -e "$data/$b/link-$attempt" ] || _fm_rp_line "$attempt" Blocked "$f has no link of its own"
  done
  for f in "$data/review-proof"/unlinked-*; do
    [ -e "$f" ] || continue
    attempt=${f##*/unlinked-}
    case "$attempt" in .* | *.tmp.*) continue ;; esac
    if ! fm_proof_read "$f"; then
      # An unreadable record may name this build: it cannot be ruled out.
      if grep -qF -e "\"$b\"" -e "\"$url\"" "$f" 2>/dev/null; then _fm_rp_line "$attempt" Blocked "its unlinked record cannot be trusted: $FM_PROOF_WHY"; fi
      continue
    fi
    u=$FM_PROOF_BODY
    jq -e --arg b "$b" --arg url "$url" '(.candidates | index($b)) != null or ($url != "" and .pr == $url) or .of == $b' <<< "$u" >/dev/null 2>&1 || continue
    [ ! -e "$data/review-proof/launchfail-$attempt" ] || continue
    if ! lp=$(fm_review_link_find "$data" "$attempt"); then
      _fm_rp_line "$attempt" Blocked "it is linked into more than one build's folder"
      continue
    fi
    case "$lp" in
      */link-*) continue ;;  # recovered: its builder's folder judges it
    esac
    why=$(_fm_rp_get "$u" .why)
    _fm_rp_line "$attempt" Blocked "review $(_fm_rp_get "$u" .reviewer.task) could not be linked to one build ($(_fm_rp_get "$u" .status): $why)"
  done
  # A reviewer relaunched without its link holds the build until it is
  # relaunched linked.
  for t in $(fm_review_holds "$state" "$b"); do
    case "$t" in relaunch:*) _fm_rp_line "${t#relaunch:}" Blocked "review ${t#relaunch:} was relaunched without a link to continue" ;; esac
  done
  printf '%s' "$lines"
  if [ "$blocked" = 1 ]; then printf 'LINKS: blocked\n'; return 1; fi
  printf 'LINKS: clear\n'
}

# fm_review_merge_gate <config> <state> <data> <builder> <pr-url> [head]: the
# merge check. Prints the links verdict, then THE FINDINGS VERDICT at <head>
# (read from the forge when it is not given and a fix check is needed); on
# blocked, holds the build with `verdict`, tells the architect once per
# blocked review attempt, and fails. On clear, lifts the link holds whose
# findings are in and `verdict`.
fm_review_merge_gate() {
  local config=$1 state=$2 data=$3 b=$4 url=$5 head=${6:-} out rc frc fout t attempt status why rout rrc
  # A review round whose handover did not finish, or whose record does not
  # read clean, blocks first (ONE ROUND RECORD PER HANDOVER).
  rout=$(fm_review_rounds_verdict "$state" "$data" "$b" "$url") && rrc=0 || rrc=$?
  if [ "$rrc" != 0 ]; then
    printf '%s\n' "$rout"
    while IFS=$'\t' read -r attempt status why; do
      [ "$status" = Blocked ] || continue
      fm_review_tell_once "$config" "$state" "$data" "$b" "reviewproof-$b-$attempt" \
        "The pull request $url of $b cannot merge: $attempt is Blocked ($why). Evidence: data/$b/ in firstmate's home."
    done <<< "$rout"
    return 1
  fi
  out=$(fm_review_links_verdict "$state" "$data" "$b" "$url") && rc=0 || rc=$?
  printf '%s\n' "$out"
  fout=$(fm_review_findings_verdict "$state" "$data" "$b" "$url" "${head:--}") && frc=0 || frc=$?
  printf '%s\n' "$fout"
  if [ "$rc" != 0 ] || [ "$frc" != 0 ]; then
    fm_review_hold "$state" "$b" verdict "the reviews and fixes of $b are not all proven (fm-session-runner.sh proof $b)" \
      || echo "warning: could not hold $b's fix-check record for the version before" >&2
    while IFS=$'\t' read -r attempt status why; do
      [ "$status" = Blocked ] || continue
      fm_review_tell_once "$config" "$state" "$data" "$b" "reviewproof-$b-$attempt" \
        "The pull request $url of $b cannot merge: review $attempt is Blocked ($why). Evidence: data/$b/ and data/review-proof/ in firstmate's home."
    done <<< "$out"
    return 1
  fi
  # Clear means every link of this pull request is handed over and every
  # unlinked attempt naming it recovered elsewhere or never launched, so no
  # link hold is still owed; the record's own values come back.
  for t in $(fm_review_holds "$state" "$b"); do
    case "$t" in
      verdict | link:*) fm_review_hold_lift "$state" "$b" "$t" || return 1 ;;
    esac
  done
  return 0
}

# --- rulings from the Bridge and the findings verdict (items 3 and 6) ------------

# fm_proof_publish_raw <dir> <name> <file>: publish <file>'s bytes as they are
# under <dir>/<name>, by one `ln` that never replaces a file (the one proof
# that is not a JSON line: the Bridge's answer, kept byte for byte). <file>
# must be in <dir>. Same bytes already there is "exists"; other bytes refuse.
fm_proof_publish_raw() {
  local dir=$1 name=$2 src=$3 final=$1/$2
  FM_PROOF_STATUS='' FM_PROOF_WHY=''
  if ln -- "$src" "$final" 2>/dev/null; then FM_PROOF_STATUS=published; return 0; fi
  if [ -f "$final" ] && cmp -s -- "$src" "$final"; then FM_PROOF_STATUS=exists; return 0; fi
  if [ -e "$final" ]; then
    FM_PROOF_WHY="$final is already saved with other content ($(_fm_rp_sha256 < "$final"), not $(_fm_rp_sha256 < "$src"))"
  else
    FM_PROOF_WHY="$final could not be published"
  fi
  return 1
}

# fm_proof_read_raw <file>: read a raw proof once. Sets FM_PROOF_RAW to its
# bytes and FM_PROOF_RAW_SUM to their sha256; fails with FM_PROOF_WHY. The
# same test seam as fm_proof_read runs right after the read.
fm_proof_read_raw() {
  local file=$1 raw
  FM_PROOF_RAW='' FM_PROOF_RAW_SUM='' FM_PROOF_WHY=''
  [ -e "$file" ] || { FM_PROOF_WHY="$file is missing"; return 1; }
  raw=$(cat -- "$file" 2>/dev/null && printf x) || raw=''
  [[ "$raw" == *x ]] || { FM_PROOF_WHY="$file could not be read"; return 1; }
  raw=${raw%x}
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_PROOF_SEAM_AFTER_READ:-}" ]; then
    eval "$FM_PROOF_SEAM_AFTER_READ" || true
  fi
  FM_PROOF_RAW=$raw
  FM_PROOF_RAW_SUM=$(printf '%s' "$raw" | _fm_rp_sha256)
}

# fm_review_round_critical <data> <builder> <round>: the round's critical
# findings, one "R<round>.<k>\t<text>" line each, from its checklist
# data/<builder>/review-<round>.md and then each widening of it,
# widen-<round>-<n>.md in order (bin/fm-session-runner-lib.sh "WIDENING").
fm_review_round_critical() {
  local f n=1
  {
    cat "$1/$2/review-$3.md" 2>/dev/null
    while f=$1/$2/widen-$3-$n.md; [ -f "$f" ]; do cat "$f"; n=$((n + 1)); done
  } | sed -n "s/^- \[ \] \(R$3\.[0-9][0-9]*\)\. critical: \(.*\)\$/\1\t\2/p"
}

# fm_review_finding_sum <text>: the sha256 of a finding's text, as the round's
# checklist holds it after `R<round>.<k>. critical: `.
fm_review_finding_sum() { printf '%s' "$1" | _fm_rp_sha256; }

# _fm_rp_fc_file <state> <id>: the fix-check record that is in force (round
# two's, else round one's), and _fm_rp_fc_val <state> <id> <key>: one key of
# it, read through held_* while a hold stands (HOLDS).
_fm_rp_fc_file() {
  local rec=$1/$2.fix-check key=required
  [ -z "$(_fm_rp_kv "$rec" hold)" ] || key=held_required
  if [ -f "$1/$2.fix-check-one" ] && [ "$(_fm_rp_kv "$rec" "$key")" != 1 ]; then
    printf '%s\n' "$1/$2.fix-check-one"
  else
    printf '%s\n' "$rec"
  fi
}
_fm_rp_fc_val() {
  local file key=$3
  file=$(_fm_rp_fc_file "$1" "$2")
  case "$key" in required | state | reason) [ -z "$(_fm_rp_kv "$file" hold)" ] || key=held_$key ;; esac
  _fm_rp_kv "$file" "$key"
}

# A RULING FROM THE BRIDGE. `bin/fm-session-runner.sh fix-ruling <task-id>`
# (no file) records the spec's architect's answer to firstmate's own delivered
# escalation (data/<id>/escalation-<round>-<k> and its asked-<round>-<k>, from
# bin/fm-fix-check-lib.sh "TWO FAILURES"). It reads question <n> (the asked
# record's) once from the Bridge (bin/fm-bridge-chat.py question, within
# FM_REVIEW_PROOF_BRIDGE_SECS, 30) and saves the bytes as they came as
# data/<id>/answer-<n> (fm_proof_publish_raw). From those bytes, read once, it
# checks the answer (_fm_rp_answer_judge) and publishes data/<id>/ruling-<n>:
#   {v, kind: "ruling", builder, round, question, escalation, escalation_sha256,
#    asked, asked_sha256, answer, answer_sha256, to, head (the escalation's full
#    head), accepted: [{id, part (null for the whole finding), sha256 (the
#    finding's text when it was escalated)}]}
# The four terms are never copied into it: each time they are shown they are
# read again from the saved answer. A Bridge that cannot be read in time, or a
# missing or refused answer, records no ruling.
#
# THE ANSWER (_fm_rp_answer_judge). The saved bytes are one JSON object (or one
# wrapped in `data`), and they are Firstmate's own question, answered by the
# spec's architect: its id is <n>; it was put to the escalation's `to`, which
# is architect-<repo> of the build's spec in firstmate's own task record; its
# sender is the roster id the escalation was asked from; its text names the
# escalation's id, its full head and every outstanding finding's text; and its
# reply is from that architect and answers question <n>. A finding is accepted
# only by a reply line `ACCEPT <id>` (the whole finding) or
# `ACCEPT <id> PART: <the part>` (any case for ACCEPT and PART; R<round>.<k> or
# F<round>.<k>), followed by its four terms on their own lines, `Reason: `,
# `Risk: `, `Owner: ` and `Follow-up: `, each term every byte after its label
# (the one space after the colon included) up to the line feed, nothing
# trimmed. Any other line naming the finding (a mention, a rejection, a
# withdrawal), a second ACCEPT line for it, a term stated twice or not at all,
# a follow-up that is not an https link, a finding that is not outstanding in
# the escalation, or a term holding a tab, line feed, carriage return,
# U+0000-U+001F, U+007F-U+009F, U+2028 or U+2029 accepts nothing for that
# finding, naming the term and the character. A mailbox name alone, or text in
# a pull request, comment, commit, local copy or state file, proves nothing.

# _fm_rp_answer_judge <state> <builder> <escalation-json> <asked-json> <answer
# bytes>: print {accepted: [{id, part, sha256, terms: {reason, risk, owner,
# follow_up}}], refused: {<id>: why}} for the answer (THE ANSWER above), or
# print why it is no answer to that escalation and fail.
_fm_rp_answer_judge() {
  local state=$1 b=$2 esc=$3 asked=$4 raw=$5 view q to from qid head architect t
  if ! view=$(printf '%s' "$raw" | jq -c 'if type == "object" and (.data | type) == "object" then .data else . end' 2>/dev/null) \
    || ! jq -e 'type == "object"' <<< "$view" >/dev/null 2>&1; then
    printf 'the saved answer is not one JSON object\n'
    return 1
  fi
  q=$(_fm_rp_get "$asked" .question)
  to=$(_fm_rp_get "$esc" .to)
  from=$(_fm_rp_get "$asked" .from)
  qid=$(_fm_rp_get "$esc" .qid)
  head=$(_fm_rp_get "$esc" .head)
  architect="architect-$(_fm_rp_architect "$state" "$b")"
  [ "$to" = "$architect" ] || { printf 'the escalation went to %s, not the spec'"'"'s architect %s\n' "${to:-nobody}" "$architect"; return 1; }
  [ "$(jq -r '.id | tostring' <<< "$view")" = "$q" ] || { printf 'the saved answer is not question #%s\n' "$q"; return 1; }
  [ "$(jq -r '.to // ""' <<< "$view")" = "$to" ] || { printf 'question #%s was not put to %s\n' "$q" "$to"; return 1; }
  [ -n "$from" ] && [ "$(jq -r '.sender // ""' <<< "$view")" = "$from" ] \
    || { printf 'question #%s was asked by %s, not by firstmate (%s)\n' "$q" "$(jq -r '.sender // "nobody"' <<< "$view")" "${from:-no roster id}"; return 1; }
  jq -e --arg s "$qid" '(.body // "") | contains($s)' <<< "$view" >/dev/null 2>&1 || { printf 'question #%s does not name the escalation %s\n' "$q" "$qid"; return 1; }
  jq -e --arg s "$head" '($s != "") and ((.body // "") | contains($s))' <<< "$view" >/dev/null 2>&1 || { printf 'question #%s does not hold the escalation'"'"'s head %s\n' "$q" "$head"; return 1; }
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    jq -e --arg s "$t" '(.body // "") | contains($s)' <<< "$view" >/dev/null 2>&1 || { printf 'question #%s does not hold the outstanding finding "%s"\n' "$q" "$t"; return 1; }
  done < <(jq -r '.findings[] | .text // empty' <<< "$esc")
  [ "$(jq -r '.reply.sender // ""' <<< "$view")" = "$to" ] || { printf 'question #%s has no reply from %s\n' "$q" "$to"; return 1; }
  [ "$(jq -r '.reply.answers // "" | tostring' <<< "$view")" = "$q" ] || { printf "question #%s's reply does not answer it\n" "$q"; return 1; }
  jq -c --argjson esc "$esc" '
    def hex4: [(. / 4096 | floor) % 16, (. / 256 | floor) % 16, (. / 16 | floor) % 16, . % 16]
      | map("0123456789ABCDEF"[.:.+1]) | join("");
    def charname: if . == 9 then "a tab (U+0009)" elif . == 10 then "a line feed (U+000A)"
      elif . == 13 then "a carriage return (U+000D)" else "the character U+" + hex4 end;
    def badchar: explode | map(select(. < 32 or (. >= 127 and . <= 159) or . == 8232 or . == 8233)) | first;
    def idnorm: ascii_upcase | if startswith("F") then "R" + .[1:] else . end;
    def labels: [["Reason: ", "reason"], ["Risk: ", "risk"], ["Owner: ", "owner"], ["Follow-up: ", "follow_up"]];
    def names: {reason: "reason", risk: "residual risk", owner: "owner", follow_up: "follow-up"};
    def refuse($id; $why): if .bad[$id] == null then .bad[$id] = $why else . end;
    ($esc.findings | map({key: .id, value: .}) | from_entries) as $out
    | ((.reply.body // "") | split("\n")) as $lines
    | reduce $lines[] as $l ({cur: null, acc: {}, bad: {}};
        ([labels[] | select(. as $p | $l | startswith($p[0]))] | first) as $lab
        | if ($l | test("^accept +[rf][0-9]+\\.[0-9]+"; "i")) then
            ($l | capture("^accept +(?<id>[rf][0-9]+\\.[0-9]+)(?<rest>.*)$"; "i")) as $m
            | ($m.id | idnorm) as $id
            | if .acc[$id] != null or .bad[$id] != null then .cur = null | refuse($id; "more than one ACCEPT line names it")
              elif $m.rest == "" then .cur = $id | .acc[$id] = {part: null, terms: {}}
              elif ($m.rest | test("^ part: ."; "i")) then .cur = $id | .acc[$id] = {part: $m.rest[7:], terms: {}}
              else .cur = null | refuse($id; "its ACCEPT line is neither `ACCEPT \($id)` nor `ACCEPT \($id) PART: <the part>`")
              end
          elif .cur != null and $lab != null then
            if .acc[.cur].terms[$lab[1]] != null then refuse(.cur; "its \(names[$lab[1]]) is stated twice")
            else .acc[.cur].terms[$lab[1]] = $l[($lab[0] | length):] end
          else
            .cur = null
            | reduce ([$l | scan("[RrFf][0-9]+\\.[0-9]+")] | map(idnorm) | unique)[] as $id (.;
                refuse($id; "a line other than its ACCEPT line names it"))
          end)
    | reduce (.acc | keys[]) as $id (.;
        if .bad[$id] != null then .
        elif $out[$id] == null or $out[$id].text == null then refuse($id; "it is not an outstanding finding of the escalation")
        else reduce ("reason", "risk", "owner", "follow_up") as $k (.;
            (.acc[$id].terms[$k] // "") as $v
            | if $v == "" then refuse($id; "its answer states no \(names[$k]) (a line `\(labels[] | select(.[1] == $k) | .[0])<\(names[$k])>` under its ACCEPT line)")
              elif ($v | badchar) != null then refuse($id; "its \(names[$k]) holds \($v | badchar | charname)")
              elif $k == "follow_up" and ($v | startswith("https://") | not) then refuse($id; "its follow-up is not an https link")
              else . end)
        end)
    | . as $r
    | {accepted: [$r.acc | to_entries[] | select($r.bad[.key] == null)
                  | {id: .key, part: .value.part, sha256: $out[.key].sha256, terms: .value.terms}],
       refused: $r.bad}' <<< "$view" 2>/dev/null \
    || { printf 'the answer could not be read as ACCEPT lines and terms\n'; return 1; }
}

# _fm_rp_ruling_chain <state> <data> <builder> <round> <escalation-name>: read
# the escalation-<name> and asked-<name> proofs once each and check they are
# one delivered question of this round. Sets FM_RP_ESC, FM_RP_ESC_SUM,
# FM_RP_ASKED and FM_RP_ASKED_SUM; fails with FM_PROOF_WHY.
_fm_rp_ruling_chain() {
  local data=$2 b=$3 round=$4 name=$5
  FM_RP_ESC='' FM_RP_ESC_SUM='' FM_RP_ASKED='' FM_RP_ASKED_SUM=''
  fm_proof_read "$data/$b/escalation-$name" || return 1
  FM_RP_ESC=$FM_PROOF_BODY
  FM_RP_ESC_SUM=$(printf '%s\n' "$FM_RP_ESC" | _fm_rp_sha256)
  [ "$(_fm_rp_get "$FM_RP_ESC" .kind)" = escalation ] && [ "$(_fm_rp_get "$FM_RP_ESC" .builder)" = "$b" ] \
    && [ "$(_fm_rp_get "$FM_RP_ESC" .round)" = "$round" ] \
    || { FM_PROOF_WHY="escalation-$name is not an escalation of $b's review round $round"; return 1; }
  fm_proof_read "$data/$b/asked-$name" || { FM_PROOF_WHY="escalation-$name is not proven delivered: $FM_PROOF_WHY"; return 1; }
  FM_RP_ASKED=$FM_PROOF_BODY
  FM_RP_ASKED_SUM=$(printf '%s\n' "$FM_RP_ASKED" | _fm_rp_sha256)
  [ "$(_fm_rp_get "$FM_RP_ASKED" .escalation)" = "escalation-$name" ] && [ "$(_fm_rp_get "$FM_RP_ASKED" .escalation_sha256)" = "$FM_RP_ESC_SUM" ] \
    || { FM_PROOF_WHY="asked-$name does not deliver escalation-$name as it now reads"; return 1; }
  _fm_rp_get "$FM_RP_ASKED" .question | grep -Eqx '[0-9]+' \
    || { FM_PROOF_WHY="escalation-$name went with no question number, so the Bridge holds no answer to read"; return 1; }
}

# fm_review_ruling_save <state> <data> <builder>: A RULING FROM THE BRIDGE for
# the latest delivered escalation of the round in force. Prints the accepted
# findings as one JSON array ({id, part, sha256, terms}) and the question's
# number on the line before it; fails printing why, having stored no ruling.
fm_review_ruling_save() {
  local state=$1 data=$2 b=$3 round f k best='' name q tmp rc judged acc refused review cur id sum body
  round=$(_fm_rp_fc_val "$state" "$b" round)
  round=${round:-2}
  for f in "$data/$b/asked-$round"-*; do
    [ -f "$f" ] || continue
    k=${f##*-}
    case "$k" in '' | *[!0-9]*) continue ;; esac
    [ -n "$best" ] && [ "$best" -ge "$k" ] || best=$k
  done
  [ -n "$best" ] || { printf 'no escalation of review round %s of %s is proven delivered, so there is no answer to read\n' "$round" "$b"; return 1; }
  name=$round-$best
  _fm_rp_ruling_chain "$state" "$data" "$b" "$round" "$name" || { printf '%s\n' "$FM_PROOF_WHY"; return 1; }
  q=$(_fm_rp_get "$FM_RP_ASKED" .question)
  if [ ! -e "$data/$b/answer-$q" ]; then
    tmp=$data/$b/.answer-$q.tmp.${BASHPID:-$$}
    FM_HOME=${FM_HOME:-} fm_run_timed "${FM_REVIEW_PROOF_BRIDGE_SECS:-30}" \
      python3 "${FM_REVIEW_PROOF_BIN:-$(dirname "${BASH_SOURCE[0]}")}/fm-bridge-chat.py" question "$q" > "$tmp" 2>/dev/null && rc=0 || rc=$?
    if [ "$rc" != 0 ] || [ ! -s "$tmp" ]; then
      rm -f -- "$tmp"
      printf 'the answer to question #%s could not be read from the Bridge (exit %s); no ruling was recorded\n' "$q" "$rc"
      return 1
    fi
    if ! fm_proof_publish_raw "$data/$b" "answer-$q" "$tmp"; then
      rm -f -- "$tmp"
      printf '%s\n' "$FM_PROOF_WHY"
      return 1
    fi
    rm -f -- "$tmp"
  fi
  fm_proof_read_raw "$data/$b/answer-$q" || { printf '%s\n' "$FM_PROOF_WHY"; return 1; }
  judged=$(_fm_rp_answer_judge "$state" "$b" "$FM_RP_ESC" "$FM_RP_ASKED" "$FM_PROOF_RAW") || { printf 'question #%s: %s\n' "$q" "$judged"; return 1; }
  acc=$(jq -c .accepted <<< "$judged")
  refused=$(jq -r '.refused | to_entries[] | "\(.key): \(.value)"' <<< "$judged" | paste -sd ';' - | sed 's/;/; /g')
  [ "$(jq 'length' <<< "$acc")" -gt 0 ] || { printf 'the architect'"'"'s answer to question #%s accepts no finding%s\n' "$q" "${refused:+ ($refused)}"; return 1; }
  # Each accepted finding's text is still the text the architect was shown,
  # and a check is left to run: every finding accepted whole needs a
  # decision on the pull request, not a ruling.
  review=$(fm_review_round_critical "$data" "$b" "$round")
  if [ "$(jq '[.[] | select(.part == null)] | length' <<< "$acc")" -ge "$(printf '%s\n' "$review" | grep -c .)" ]; then
    printf 'the architect'"'"'s answer to question #%s accepts every finding whole, so no check would remain; that needs a decision, not a ruling\n' "$q"
    return 1
  fi
  while IFS=$'\t' read -r id sum; do
    [ -n "$id" ] || continue
    cur=$(printf '%s\n' "$review" | awk -F '\t' -v id="$id" '$1 == id { sub(/^[^\t]*\t/, ""); print; exit }')
    [ "$(fm_review_finding_sum "$cur")" = "$sum" ] || { printf '%s'"'"'s text changed since escalation-%s showed it to the architect\n' "$id" "$name"; return 1; }
  done < <(jq -r '.[] | "\(.id)\t\(.sha256)"' <<< "$acc")
  body=$(jq -cn --arg b "$b" --arg r "$round" --arg q "$q" --arg e "escalation-$name" --arg es "$FM_RP_ESC_SUM" \
    --arg a "asked-$name" --arg as "$FM_RP_ASKED_SUM" --arg an "answer-$q" --arg ans "$FM_PROOF_RAW_SUM" \
    --arg to "$(_fm_rp_get "$FM_RP_ESC" .to)" --arg h "$(_fm_rp_get "$FM_RP_ESC" .head)" --argjson acc "$acc" \
    '{v: 1, kind: "ruling", builder: $b, round: ($r | tonumber), question: ($q | tonumber), escalation: $e, escalation_sha256: $es,
      asked: $a, asked_sha256: $as, answer: $an, answer_sha256: $ans, to: $to, head: $h,
      accepted: [$acc[] | {id, part, sha256}]}') || { printf 'jq failed\n'; return 1; }
  fm_proof_publish "$data/$b" "ruling-$q" "$body" || { printf '%s\n' "$FM_PROOF_WHY"; return 1; }
  printf '%s\n%s\n' "$q" "$acc"
}

# _fm_rp_ruling_verify <state> <data> <builder> <round> <ruling-path>: check
# one ruling-<n> proof at the merge: it reads clean, is of this build and
# round, its escalation and delivery read clean and match its sums, and the
# saved answer, read once, matches its sum and still accepts each finding it
# names with the same scope (THE ANSWER). Prints the accepted findings as one
# JSON array ({id, part, sha256, terms, question, answer, to}); fails with
# FM_PROOF_WHY.
_fm_rp_ruling_verify() {
  local state=$1 data=$2 b=$3 round=$4 path=$5 r name q judged miss
  fm_proof_read "$path" || return 1
  r=$FM_PROOF_BODY
  [ "$(_fm_rp_get "$r" .kind)" = ruling ] && [ "$(_fm_rp_get "$r" .builder)" = "$b" ] \
    || { FM_PROOF_WHY="${path##*/} is not a ruling of $b"; return 1; }
  [ "$(_fm_rp_get "$r" .round)" = "$round" ] || { FM_PROOF_WHY="${path##*/} is for review round $(_fm_rp_get "$r" .round), not $round"; return 1; }
  q=$(_fm_rp_get "$r" .question)
  [ "${path##*/}" = "ruling-$q" ] || { FM_PROOF_WHY="${path##*/} names question $q"; return 1; }
  name=$(_fm_rp_get "$r" .escalation)
  name=${name#escalation-}
  _fm_rp_ruling_chain "$state" "$data" "$b" "$round" "$name" || return 1
  [ "$FM_RP_ESC_SUM" = "$(_fm_rp_get "$r" .escalation_sha256)" ] && [ "$FM_RP_ASKED_SUM" = "$(_fm_rp_get "$r" .asked_sha256)" ] \
    || { FM_PROOF_WHY="${path##*/} does not match escalation-$name and its delivery as they now read"; return 1; }
  [ "$(_fm_rp_get "$FM_RP_ASKED" .question)" = "$q" ] || { FM_PROOF_WHY="${path##*/} answers question $q, but escalation-$name was asked as question $(_fm_rp_get "$FM_RP_ASKED" .question)"; return 1; }
  [ "$(_fm_rp_get "$r" .head)" = "$(_fm_rp_get "$FM_RP_ESC" .head)" ] || { FM_PROOF_WHY="${path##*/} names head $(_fm_rp_get "$r" .head), its escalation $(_fm_rp_get "$FM_RP_ESC" .head)"; return 1; }
  fm_proof_read_raw "$data/$b/answer-$q" || return 1
  [ "$FM_PROOF_RAW_SUM" = "$(_fm_rp_get "$r" .answer_sha256)" ] \
    || { FM_PROOF_WHY="answer-$q no longer matches its sha256 in ${path##*/} ($FM_PROOF_RAW_SUM, not $(_fm_rp_get "$r" .answer_sha256))"; return 1; }
  judged=$(_fm_rp_answer_judge "$state" "$b" "$FM_RP_ESC" "$FM_RP_ASKED" "$FM_PROOF_RAW") || { FM_PROOF_WHY="answer-$q: $judged"; return 1; }
  # Every finding the ruling accepts must still be accepted by the saved
  # answer with the same scope and text; one that is not makes the whole
  # ruling not count, naming why.
  miss=$(jq -r --argjson r "$r" '. as $j | [$r.accepted[] as $x
      | select([$j.accepted[] | select(.id == $x.id and .part == $x.part and .sha256 == $x.sha256)] | length == 0)
      | "\($x.id) (\($j.refused[$x.id] // "the answer accepts it with another scope or text"))"] | join("; ")' <<< "$judged" 2>/dev/null) \
    || miss='its accepted findings could not be compared with the answer'
  [ -z "$miss" ] || { FM_PROOF_WHY="${path##*/} accepts what answer-$q does not: $miss"; return 1; }
  jq -c --argjson r "$r" --arg q "$q" --arg to "$(_fm_rp_get "$FM_RP_ESC" .to)" '
    [.accepted[] as $a | $r.accepted[] | select(.id == $a.id and .part == $a.part and .sha256 == $a.sha256)
     | . + {terms: $a.terms, question: ($q | tonumber), answer: ("answer-" + $q), to: $to}]' <<< "$judged"
}

# THE FINDINGS VERDICT (fm_review_findings_verdict). The round whose critical
# findings need a fix check is the fix-check record's when it says required=1,
# else the latest round a fix check was already linked for (a record reset by
# hand after a check started does not take the check away). For that round,
# read from data/<id>/review-<round>.md once, it prints one line per critical
# finding,
# `<id>\tFixed|Accepted|Blocked\t<why and the proof>`, then `FINDINGS: clear`
# or `FINDINGS: blocked`:
#   Fixed     a fix check's findings-<id>-fc<n> proof, read once, with verdict
#             pass, at the pull request's current head, for this round, whose
#             own link is a proven fix check of this build and pull request at
#             that head by a reviewer independent of the build (judged again
#             here from the build's own records), and which judged this finding's text
#             as it is now (its sha256) FIXED, under the rulings now in force
#             (the sum of data/<id>/fix-ruling it recorded is today's).
#   Accepted  a ruling-<n> proof firstmate made from the architect's own answer
#             (A RULING FROM THE BRIDGE) that still verifies
#             (_fm_rp_ruling_verify: its saved answer still accepts every
#             finding it names, with the same scope), accepting this finding's text as it is
#             now, with the four terms shown from the saved answer. One
#             accepted in part is Accepted only when a pass as above judged the
#             rest FIXED with that same part taken out; otherwise Blocked.
#   Blocked   everything else, with the reason: no check, a failed or errored
#             check, a pass at another head or under other rulings or of other
#             text, the record saying pass with no proof, a part taken out by a
#             ruling that is not the architect's verified answer, a ruling that
#             does not verify (named), a stop after two failed checks.
# An Accepted finding is never counted FIXED, and the check never judges what a
# ruling excused whole.

# fm_review_findings_verdict <state> <data> <builder> <pr-url> <head|->: THE
# FINDINGS VERDICT at <head>, or at the forge's head when it is `-` and a fix
# check is needed. Exit 0 when clear, 1 when blocked.
fm_review_findings_verdict() {
  local state=$1 data=$2 b=$3 url=$4 head=$5 round='' n f last=0 review crit raw rsum='' fstate
  local -a ids=() texts=()
  local fixed_json='[]' acc_json='[]' notes='' passes_elsewhere='' p l pn id t sum line status why blocked=0 fx ax fails
  # The round in force: the fix-check record's when it says required=1, else
  # the latest round a fix check was already linked for, so resetting the
  # record by hand after a check started does not take the check away. A home
  # that never asked for a check (no reviewer to run one) has neither.
  if [ "$(_fm_rp_fc_val "$state" "$b" required)" = 1 ]; then
    round=$(_fm_rp_fc_val "$state" "$b" round)
    round=${round:-2}
  else
    for f in "$data/$b/link-$b-fc"*; do
      [ -f "$f" ] || continue
      fm_proof_read "$f" || continue
      n=$(_fm_rp_get "$FM_PROOF_BODY" .round)
      case "$n" in '' | *[!0-9]*) continue ;; esac
      [ "$n" -le "$last" ] || last=$n
    done
    [ "$last" = 0 ] || round=$last
  fi
  if [ -n "$round" ]; then
    crit=$(fm_review_round_critical "$data" "$b" "$round")
    [ -n "$crit" ] || { printf 'R%s\tBlocked\ta fix check is required for review round %s, but data/%s/review-%s.md lists no critical finding\nFINDINGS: blocked\n' "$round" "$round" "$b" "$round"; return 1; }
  fi
  if [ -z "$round" ]; then printf 'FINDINGS: clear\n'; return 0; fi
  if [ "$head" = - ]; then
    head=$(fm_run_timed "${FM_REVIEW_PROOF_FORGE_SECS:-30}" gh pr view "$url" --json headRefOid --jq .headRefOid 2>/dev/null) || head=
  fi
  if ! printf '%s' "$head" | grep -Eqx '[0-9a-f]{40}([0-9a-f]{24})?'; then
    printf 'R%s\tBlocked\tthe head of %s could not be read from the forge, so no fix can be shown Fixed\nFINDINGS: blocked\n' "$round" "$url"
    return 1
  fi
  while IFS=$'\t' read -r id t; do
    [ -n "$id" ] || continue
    ids+=("$id")
    texts+=("$t")
  done <<< "$crit"
  # The rulings in force: the bytes of data/<id>/fix-ruling, read once, when it
  # is for this round and the record's base (as the check reads it).
  if [ -f "$data/$b/fix-ruling" ]; then
    raw=$(cat "$data/$b/fix-ruling" 2>/dev/null && printf x) || raw=x
    raw=${raw%x}
    if [ "$(printf '%s' "$raw" | sed -n 's/^round=//p' | head -n 1)" = "$round" ] \
      && [ "$(printf '%s' "$raw" | sed -n 's/^base=//p' | head -n 1)" = "$(_fm_rp_fc_val "$state" "$b" base)" ]; then
      rsum=$(printf '%s' "$raw" | _fm_rp_sha256)
    fi
  fi
  # Passing checks at this head, each read once with its own link.
  for p in "$data/$b/findings-$b-fc"*; do
    [ -f "$p" ] || continue
    pn=${p##*-fc}
    case "$pn" in '' | *[!0-9]*) continue ;; esac
    fm_proof_read "$p" || { notes="$notes; findings-$b-fc$pn cannot be trusted: $FM_PROOF_WHY"; continue; }
    fx=$FM_PROOF_BODY
    [ "$(_fm_rp_get "$fx" .verdict)" = pass ] && [ "$(_fm_rp_get "$fx" .round)" = "$round" ] || continue
    if [ "$(_fm_rp_get "$fx" .head)" != "$head" ]; then
      passes_elsewhere="$passes_elsewhere${passes_elsewhere:+, }$(_fm_rp_get "$fx" .head) (check $pn)"
      continue
    fi
    fm_proof_read "$data/$b/link-$b-fc$pn" || { notes="$notes; check $pn's link cannot be trusted: $FM_PROOF_WHY"; continue; }
    l=$FM_PROOF_BODY
    if [ "$(_fm_rp_get "$l" .type)" != fix-check ] || [ "$(_fm_rp_get "$l" .builder)" != "$b" ] || [ "$(_fm_rp_get "$l" .pr)" != "$url" ] \
      || [ "$(_fm_rp_get "$l" .status)" != proven ] || [ "$(_fm_rp_get "$l" .head)" != "$head" ] || [ "$(_fm_rp_get "$l" .attempt)" != "$b-fc$pn" ]; then
      notes="$notes; check $pn's link is not a proven, independent fix check of this pull request at $head"
      continue
    fi
    # Independence is judged again here from the builder's own records, never
    # taken from the link's status alone.
    if ! why=$(_fm_rp_independent "$data" "$state" "$b" "$(_fm_rp_get "$l" .reviewer.task)" \
      "$(_fm_rp_get "$l" .reviewer.harness)" "$(_fm_rp_get "$l" .reviewer.model)"); then
      notes="$notes; check $pn's reviewer is not independent of $b: $why"
      continue
    fi
    if [ "$(_fm_rp_get "$fx" .ruling_sha256)" != "$rsum" ]; then
      notes="$notes; check $pn passed under other rulings than the ones now in force"
      continue
    fi
    fixed_json=$(jq -c --argjson fx "$fx" --arg n "$pn" --arg who "$(_fm_rp_get "$l" .reviewer.harness) $(_fm_rp_get "$l" .reviewer.model)" \
      '. + [($fx.results // [])[] | . + {check: ($n | tonumber), who: $who}]' <<< "$fixed_json") || true
  done
  # Rulings made by fix-ruling from the architect's own answer.
  for p in "$data/$b"/ruling-*; do
    [ -f "$p" ] || continue
    # The check runs in a subshell, so its reason comes back as its output.
    if ax=$(_fm_rp_ruling_verify "$state" "$data" "$b" "$round" "$p" || { printf '%s' "$FM_PROOF_WHY"; exit 1; }); then
      acc_json=$(jq -c --argjson ax "$ax" '. + $ax' <<< "$acc_json")
    else
      notes="$notes; ${p##*/} does not count: $ax"
    fi
  done
  fstate=$(_fm_rp_fc_val "$state" "$b" state)
  fails=$(_fm_rp_fc_val "$state" "$b" fails)
  for n in "${!ids[@]}"; do
    id=${ids[$n]}
    t=${texts[$n]}
    sum=$(fm_review_finding_sum "$t")
    ax=$(jq -c --arg id "$id" --arg s "$sum" 'map(select(.id == $id and .sha256 == $s)) | first // empty' <<< "$acc_json")
    fx=$(jq -c --arg id "$id" --arg s "$sum" 'map(select(.id == $id and .sha256 == $s and .result == "FIXED")) | first // empty' <<< "$fixed_json")
    status=Blocked why=''
    if [ -n "$ax" ]; then
      line=$(jq -r '"\(.to) accepted \(if .part == null then "it" else "the part \"\(.part)\"" end) in \(.answer) (question #\(.question)): reason \"\(.terms.reason)\", residual risk \"\(.terms.risk)\", owner \"\(.terms.owner)\", follow-up \(.terms.follow_up)"' <<< "$ax")
      if [ "$(jq -r '.part // ""' <<< "$ax")" = '' ]; then
        status=Accepted why=$line
      elif [ -n "$fx" ] && [ "$(jq -r '.part // ""' <<< "$fx")" = "$(jq -r '.part // ""' <<< "$ax")" ]; then
        status=Accepted why="$line; the rest Fixed: $(jq -r '"check \(.check) by \(.who) passed it at "' <<< "$fx")$head"
      else
        why="$line, but the rest has no passing fix check at head $head with that part taken out"
      fi
    elif [ -n "$fx" ] && [ "$(jq -r '.part // ""' <<< "$fx")" = '' ]; then
      status=Fixed why="$(jq -r '"check \(.check) by \(.who) passed it at "' <<< "$fx")$head (data/$b/findings-$b-fc$(jq -r .check <<< "$fx"))"
    elif [ -n "$fx" ]; then
      why="check $(jq -r .check <<< "$fx") passed it with the part \"$(jq -r .part <<< "$fx")\" taken out by a ruling that is not the architect's verified answer"
    elif jq -e --arg id "$id" 'any(.[]; .id == $id and .result == "FIXED")' <<< "$fixed_json" >/dev/null 2>&1; then
      why="its text changed since the fix check judged it"
    elif jq -e --arg id "$id" 'any(.[]; .id == $id and .result == "excused")' <<< "$fixed_json" >/dev/null 2>&1; then
      why="the check at head $head did not judge it, excused by a ruling that is not the architect's verified answer"
    elif [ "$fstate" = stopped ]; then
      why="the build stopped after two failed fix checks; only a verified ruling or a check it grants can clear it"
    elif [ -n "$passes_elsewhere" ]; then
      why="the pull request's head $head is not the expected head $passes_elsewhere, where a fix check passed; run bin/fm-session-runner.sh fix-check $b again for the new head"
    elif [ "$fstate" = pass ]; then
      why="the fix-check record says pass, but no fix-check proof shows a pass of it at head $head"
    else
      why="no passing fix check covers it at head $head (the check is ${fstate:-due})"
    fi
    # A failed check stays visible after a ruling grants another one.
    [ "$status" = Blocked ] && [ "${fails:-0}" -gt 0 ] 2>/dev/null && [ "$fstate" != stopped ] \
      && why="$why; $fails fix check(s) of review round $round failed before"
    [ "$status" != Blocked ] || { blocked=1; why="$why${notes}"; }
    printf '%s\t%s\t%s\n' "$id" "$status" "$why"
  done
  if [ "$blocked" = 1 ]; then printf 'FINDINGS: blocked\n'; return 1; fi
  printf 'FINDINGS: clear\n'
}

if ! declare -F fm_board_command >/dev/null; then
  # shellcheck source=bin/fm-board-lib.sh
  . "$(dirname "${BASH_SOURCE[0]}")/fm-board-lib.sh"
fi
