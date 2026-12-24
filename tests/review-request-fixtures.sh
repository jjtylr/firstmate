#!/usr/bin/env bash
# tests/review-request-fixtures.sh - a disposable main home with a requesting
# mate and a reviewing mate, a fake forge, and helpers for driving
# bin/fm-review-request.sh. Sourced by the review-request test files.
#
# FM_REVIEW_REQUEST_CODE_ROOT names the code under test (default: this
# checkout), so the same cases can run against another version's copy.
#
# Fake forge: $W/forge holds one file per answer, named after the request
# with "/", "?", "=" and "&" turned into "_": pr_<number>.json for
# `gh pr view`, and the api path for `gh api` (for example
# repos_acme_widgets_branches_main.json). A sibling .sleep file delays the
# answer and a .rc file replaces it with that exit status (404 prints the
# forge's not-found error). The last head read before a reviewer starts
# (the FINAL_HEAD read) answers from .final.json, .final.rc and .final.sleep
# when they exist, so the head can change after readiness was read. Every
# call is appended to $W/forge/calls, and with the read that made it to
# $W/forge/seams.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RR_CODE=${FM_REVIEW_REQUEST_CODE_ROOT:-$ROOT}
RR_REPO=github.com/acme/widgets
RR_KIND=example/review
RR_GUARD=review-guard
RR_LOGIN=review-bot

rr_test_key() {  # <pr-number> <head> [repo] [kind]
  printf '%s\0%s\0%s\0%s' "${3:-$RR_REPO}" "$1" "$2" "${4:-$RR_KIND}" | shasum -a 256 | cut -c1-16
}

# rr_in_repo <repo> <command...>: run a fixture helper for another repository.
rr_in_repo() { local RR_REPO=$1; shift; "$@"; }

# The fake forge's name for RR_REPO's owner and name: acme_widgets.
rr_slug() { local r=${RR_REPO#*/}; printf '%s\n' "${r//\//_}"; }
# The fake forge's file for pull request <n> of RR_REPO.
rr_pr_file() { if [ "$RR_REPO" = github.com/acme/widgets ]; then printf '%s/forge/pr_%s.json\n' "$W" "$1"; else printf '%s/forge/pr_%s_%s.json\n' "$W" "$(rr_slug)" "$1"; fi; }

rr_sha() {  # <seed> -> a 40-hex commit id
  printf '%s' "$1" | shasum -a 1 | cut -c1-40
}

rr_route_line() {  # [login]
  printf 'route requester=req reviewer=rev repo=%s review=%s guard=%s login=%s\n' \
    "$RR_REPO" "$RR_KIND" "$RR_GUARD" "${1:-$RR_LOGIN}"
}

# rr_world <name> [deliver on|off]: sets W, MAIN, REQ, REV.
rr_world() {
  W="$RR_TMP/$1"
  MAIN="$W/main" REQ="$W/req" REV="$W/rev"
  mkdir -p "$MAIN/state" "$MAIN/config" "$MAIN/data" "$REQ/state" "$REV/state" "$W/forge" "$W/holds"
  printf -- '- req - builds the app (home: %s; scope: app builds; projects: widgets; added 2026-01-01)\n- rev - reviews builds (home: %s; scope: reviews; projects: widgets; added 2026-01-01)\n' \
    "$REQ" "$REV" > "$MAIN/data/secondmates.md"
  fm_write_secondmate_meta "$MAIN/state/req.meta" "$REQ" "sess:fm-req" widgets claude
  fm_write_secondmate_meta "$MAIN/state/rev.meta" "$REV" "sess:fm-rev" widgets claude
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$REV/.fm-secondmate-parent"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$REQ/.fm-secondmate-parent"
  { printf 'deliver %s\n' "${2:-on}"; rr_route_line; } > "$MAIN/config/review-route"
  rr_protect
  rr_fakebin
}

# rr_protect [required check...]: RR_REPO's base branch requires these checks
# (default: the guard).
rr_protect() {
  local ctx='' c
  [ $# -gt 0 ] || set -- "$RR_GUARD"
  for c in "$@"; do ctx="$ctx${ctx:+,}\"$c\""; done
  printf '[]\n' > "$W/forge/repos_$(rr_slug)_rules_branches_main.json"
  printf '{"protected":true,"protection":{"required_status_checks":{"contexts":[%s],"checks":[]}}}\n' \
    "$ctx" > "$W/forge/repos_$(rr_slug)_branches_main.json"
}

rr_fakebin() {
  local fb="$W/fakebin"
  mkdir -p "$fb"
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
F=$FM_FAKE_FORGE
jqx=
printf '%s\n' "$*" >> "$F/argv"
case "${1:-} ${2:-}" in
  "pr view")
    key="pr_${3##*/}" r=${3%/pull/*} r=${r#https://*/}
    [ "$r" = acme/widgets ] || key="pr_${r//\//_}_${3##*/}" ;;
  api*)
    shift
    [ "${1:-}" != --paginate ] || shift
    case "${1:-}" in --hostname) shift 2 ;; esac
    path=$1
    shift
    while [ $# -gt 0 ]; do
      case "$1" in --jq) jqx=$2; shift 2 ;; *) shift ;; esac
    done
    key=$(printf '%s' "$path" | tr '/?=&' '____')
    ;;
  *) exit 2 ;;
esac
printf '%s\n' "$key" >> "$F/calls"
printf '%s %s\n' "$key" "${FM_RR_SEAM:-}" >> "$F/seams"
v=
[ "${FM_RR_SEAM:-}" != FINAL_HEAD ] || v=.final
[ ! -f "$F/$key$v.sleep" ] || sleep "$(cat "$F/$key$v.sleep")"
if [ -f "$F/$key$v.rc" ]; then
  rc=$(cat "$F/$key$v.rc")
  if [ "$rc" = 404 ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
  echo "gh: fake failure" >&2
  exit "$rc"
fi
[ -n "$v" ] && [ ! -f "$F/$key$v.json" ] && v=
[ -f "$F/$key$v.json" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
if [ -n "$jqx" ]; then jq -r "$jqx" < "$F/$key$v.json"; else cat "$F/$key$v.json"; fi
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n' ;;
  capture-pane) printf '\n' ;;
  list-windows) printf 'fm-req\nfm-rev\n' ;;
esac
exit 0
SH
  cat > "$W/hold.sh" <<'SH'
#!/usr/bin/env bash
# fm-captain-hold.sh open <task> --distinguish-absent, from marker files.
[ ! -f "$FM_FAKE_HOLDS/$2.rc" ] || exit "$(cat "$FM_FAKE_HOLDS/$2.rc")"
[ -e "$FM_FAKE_HOLDS/$2" ] && exit 0
exit 3
SH
  chmod +x "$fb/gh" "$fb/tmux" "$W/hold.sh"
}

# rr_task <task> <pr-number> <head> [status line]: a requesting-mate ship task
# that reported its pull request ready, with a green forge answer: open, not a
# draft, the guard pending and required, other checks green, no mark.
rr_task() {
  local task=$1 n=$2 head=$3
  fm_write_meta "$REQ/state/$task.meta" "kind=ship" "branch=fm/$task" \
    "pr=https://${RR_REPO}/pull/$n" "pr_head=$head"
  printf 'done [at=1700000000]: PR https://%s/pull/%s\n' "$RR_REPO" "$n" > "$REQ/state/$task.status"
  [ -z "${4:-}" ] || printf '%s\n' "$4" >> "$REQ/state/$task.status"
  rr_pr "$n" "$head" "fm/$task"
  rr_statuses "$head"
}

# rr_pr <number> <head> <branch> [state] [draft] [build status/conclusion]
rr_pr() {
  local build=${6:-COMPLETED/SUCCESS}
  cat > "$(rr_pr_file "$1")" <<JSON
{"state":"${4:-OPEN}","isDraft":${5:-false},"headRefOid":"$2","headRefName":"$3","baseRefName":"main",
 "statusCheckRollup":[
  {"__typename":"StatusContext","context":"$RR_GUARD","state":"PENDING"},
  {"__typename":"CheckRun","name":"build","status":"${build%/*}","conclusion":"${build#*/}","startedAt":"2026-01-01T00:00:00Z"}
 ]}
JSON
}

# The pull request with that guard state.
rr_guard() {  # <pr-number> <head> <branch> <guard state>: the pull request with that guard state
  rr_pr "$1" "$2" "$3"
  sed -i.bak "s/\"state\":\"PENDING\"/\"state\":\"$4\"/" "$W/forge/pr_$1.json"
  rm -f "$W/forge/pr_$1.json.bak"
}

# rr_statuses <head> [state login]...: commit statuses on <head>, newest first.
rr_statuses() {
  local head=$1 out='' sep=''
  shift
  while [ $# -ge 2 ]; do
    out="$out$sep{\"context\":\"$RR_KIND\",\"state\":\"$1\",\"creator\":{\"login\":\"$2\"},\"target_url\":\"https://example.invalid/result/$2\"}"
    sep=,
    shift 2
  done
  out="$out$sep{\"context\":\"$RR_GUARD\",\"state\":\"pending\",\"creator\":{\"login\":\"ci-bot\"},\"target_url\":\"\"}"
  printf '[%s]\n' "$out" > "$W/forge/repos_$(rr_slug)_commits_${head}_statuses.json"
}

rr_env() {
  env PATH="$W/fakebin:$PATH" FM_HOME="$MAIN" FM_TEST_SEAM=1 \
    FM_FAKE_FORGE="$W/forge" FM_FAKE_HOLDS="$W/holds" FM_REVIEW_REQUEST_HOLD_CMD="$W/hold.sh" \
    FM_SEND_SETTLE=0 "$@"
}

rr_scan() {  # [env assignments...]
  rr_env "$@" bash "$RR_CODE/bin/fm-review-request.sh" scan >> "$W/scan.out" 2>> "$W/scan.err"
}

rr_show() {  # <key>
  rr_env bash "$RR_CODE/bin/fm-review-request.sh" show "$1" 2>&1
}

# Inbox records in main's inbox for <mate> whose body names <text>.
rr_inbox_count() {  # <mate> <text>
  local n=0 f
  for f in "$MAIN/state/$1.inbox"/*.msg "$MAIN/state/$1.inbox/handled"/*.msg; do
    [ -f "$f" ] || continue
    grep -qF -- "$2" "$f" && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# Lines in main's wake queue that name <text>.
rr_wake_count() {  # <text>
  local n
  n=$(grep -cF -- "$1" "$MAIN/state/.wake-queue" 2>/dev/null) || n=0
  printf '%s\n' "$n"
}

rr_record() { printf '%s\n' "$MAIN/state/review-requests/$1"; }

rr_field_of() {  # <key> <field>
  sed -n "s/^$2=//p" "$(rr_record "$1")" 2>/dev/null | head -n 1
}

rr_is_open() {  # <key>
  [ "$(rr_field_of "$1" open)" = 1 ]
}

rr_reset_forge_calls() { : > "$W/forge/calls"; : > "$W/forge/seams"; }

# The reviewing mate's side: rr_rev <command> [args...] in the reviewing home.
rr_rev() {
  rr_env FM_HOME="$REV" bash "$RR_CODE/bin/fm-review-request.sh" "$@"
}

# rr_admit <job> <pid> [--key <key>] [--review-of <url>]: what bin/fm-spawn.sh
# runs just before the endpoint; prints the receipt path, fails on a refusal.
# A keyed start names its request's pull request as its brief's Review of:,
# as the request text asks, unless the caller gives one.
rr_admit() {
  local out
  out=$(rr_admit_line "$@") || return 1
  printf '%s\n' "${out%%$'\t'*}"
}

rr_admit_line() {  # the same, printing admit's whole line: receipt, head, read at
  local job=$1 pid=$2 a has_of=0 key=''
  shift 2
  for a in "$@"; do [ "$a" != --review-of ] || has_of=1; [ "${prev:-}" != --key ] || key=$a; local prev=$a; done
  if [ -n "$key" ] && [ "$has_of" = 0 ] && [ -f "$(rr_record "$key")" ]; then
    set -- "$@" --review-of "$(rr_field_of "$key" pr_url)"
  fi
  rr_rev admit "$job" --pid "$pid" "$@"
}

# A task record for <job> in the reviewing home, as a published spawn leaves.
rr_job_running() { fm_write_meta "$REV/state/$1.meta" "kind=scout" "window=fake:$1"; }
rr_job_cleaned() { rm -f "$REV/state/$1.meta"; }

# A pid that has exited.
rr_dead_pid() { local p; sleep 0 & p=$!; wait "$p" 2>/dev/null; printf '%s\n' "$p"; }

# Receipts in the reviewing home for <key>.
rr_receipts() {  # <key>
  grep -lx "key=$1" "$REV/state/review-launches"/* 2>/dev/null | wc -l | tr -d ' '
}

# The body of the newest inbox record for <mate> naming <text>, without its
# delivery token.
rr_inbox_body() {  # <mate> <text>
  local f last=''
  for f in "$MAIN/state/$1.inbox"/*.msg "$MAIN/state/$1.inbox/handled"/*.msg; do
    [ -f "$f" ] || continue
    grep -qF -- "$2" "$f" && last=$f
  done
  [ -n "$last" ] || return 1
  sed -n '/^--$/,$p' "$last" | sed '1d' | sed 's/^.*\[rr [0-9a-f]*\] //'
}

RR_TMP=$(fm_test_tmproot fm-review-request)
RR_TMP=$(cd "$RR_TMP" && pwd -P)

# rr_watch_poll: one real watcher check sweep in main (bin/fm-watch.sh), ended
# a second after it writes .last-check; fails when no sweep finished in 60s.
rr_watch_poll() {
  rm -f "$MAIN/state/.last-check"
  # shellcheck disable=SC2016 # Perl code, not shell
  rr_env FM_CHECK_INTERVAL=0 FM_POLL=0.05 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
    perl -MPOSIX=WNOHANG -MTime::HiRes=time,sleep -e '
      my ($stop, $left) = (shift, shift); my $pid = fork; die unless defined $pid;
      if (!$pid) { exec @ARGV } my $end = time + $left; my $seen = 0;
      while (waitpid($pid, WNOHANG) == 0) {
        if (!$seen && -e $stop) { $seen = 1; $end = time + 1 }
        if (time > $end) { kill "TERM", $pid; waitpid $pid, 0; exit 124 }
        sleep 0.05 }
      exit($? >> 8)' "$MAIN/state/.last-check" 60 bash "$RR_CODE/bin/fm-watch.sh" \
    >> "$W/watch.out" 2>> "$W/watch.err" || true
  [ -e "$MAIN/state/.last-check" ] || fail "the watcher finished no check sweep: $(tail -n 5 "$W/watch.err" 2>/dev/null)"
}

# Request records (not logs) in main whose fields name this tuple.
rr_records_for() {  # <repo> <pr-number> <head> <kind>
  local n=0 f
  for f in "$MAIN/state/review-requests"/*; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *.*) continue ;; esac
    grep -qx "repo=$1" "$f" && grep -qx "pr=$2" "$f" && grep -qx "head=$3" "$f" && grep -qx "kind=$4" "$f" && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# The attempts counted on <key>'s owed notice tagged <tag>.
rr_owed_attempts() {  # <key> <tag>
  local f
  for f in "$MAIN/state/review-requests/$1.notices"/*; do
    [ -f "$f" ] && grep -qx "tag=$2" "$f" && sed -n 's/^attempts=//p' "$f"
  done | head -n 1
}

# rr_head_after_readiness <moved|missing|raises|blocks>: pull request 7's
# readiness reads answer as they do now, and only the last head read before
# a start sees the change.
rr_head_after_readiness() {
  local f="$W/forge/pr_7"
  rm -f "$f.final.json" "$f.final.rc" "$f.final.sleep"
  case "$1" in
    moved) cp "$f.json" "$f.keep"; rr_pr 7 "$H2" fm/t1; mv "$f.json" "$f.final.json"; mv "$f.keep" "$f.json" ;;
    missing) printf '404\n' > "$f.final.rc" ;;
    raises) printf '1\n' > "$f.final.rc" ;;
    blocks) printf '5\n' > "$f.final.sleep" ;;
  esac
  rr_reset_forge_calls
}
