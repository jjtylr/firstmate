#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the one path firstmate uses to merge a task's
# PR, which must record pr= and any available pr_head= into the task's meta so
# fm-teardown.sh's landed-check has a PR reference to verify against, even on
# repos with no PR CI where the usual "checks green" fm-pr-check.sh trigger
# never fires.
#
# The test_* functions below name the covered merge, refusal, live-head,
# away-authority, outcome-publication, and recovery behavior directly.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-merge-tests)
BASE_PATH=$PATH

# The GitLab fixture. A placeholder host that resolves nowhere, and a namespace
# deeper than one group, because a GitLab project has no owner/repository pair.
MR_HOST=gitlab.example
MR_PATH=group/subgroup/project
MR_PROJECT_URL="https://$MR_HOST/$MR_PATH"
MR_URL="$MR_PROJECT_URL/-/merge_requests/7"
MR_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
MR_STALE_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# The Forgejo fixture. A placeholder host that resolves nowhere, exactly two
# path segments (owner/repository, no subgroup nesting), and the plural
# "pulls" route Forgejo/Gitea use.
FJ_HOST=forgejo.example
FJ_OWNER=fixture
FJ_REPO=fixture-repo
FJ_LOGIN=fm-fixture
FJ_URL="https://$FJ_HOST/$FJ_OWNER/$FJ_REPO/pulls/9"
FJ_HEAD=cccccccccccccccccccccccccccccccccccccccc
FJ_STALE_HEAD=dddddddddddddddddddddddddddddddddddddddd

JQ_BIN=$(command -v jq) || fail "these tests read glab's JSON with the real jq, which was not found"
REAL_MV=$(command -v mv) || fail "these tests need mv to simulate a failed poll publish"

# Build a fresh sandbox for one test case: a state dir with task metadata and a
# directory for its forge-command mocks. Echoes the case directory.
# make_case <name> [shared-base-repo [scoped|legacy]]
make_case() {
  local name=$1 seed=${2:-} flavor=${3:-} case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/home/data" "$case_dir/home/config" "$fakebin"
  if [ -n "$seed" ]; then
    git clone -q "$seed" "$case_dir/wt" || fail 'clone shared fixture base'
    if [ "$flavor" = scoped ]; then
      printf 'widgets\n' > "$case_dir/home/config/spec-progress-projects"
    fi
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
      FM_DATA_OVERRIDE="$case_dir/home/data" "$ROOT/bin/fm-brief.sh" task-x1 widgets --mode local-only --spec-build >/dev/null \
      || fail 'scaffold the build before registering metadata'
  else
    fm_git_init_commit "$case_dir/wt"
  fi
  git -C "$case_dir/wt" update-ref refs/remotes/origin/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  fm_test_tasks_toml "$case_dir/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
    > "$case_dir/home/data/backlog.md"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
  printf '%s\n' \
    'state=MERGED' \
    'merged=true' \
    'queued=false' \
    'base=main' > "$case_dir/github-outcome"
  : > "$case_dir/github-rules"
  # The base branch the forge reports by default: unprotected, with no ruleset
  # rule, so nothing is required unless a case says otherwise.
  write_github_required "$case_dir"
  : > "$case_dir/gh.log"
  # The worktree is a git copy whose HEAD is on a remote-tracking ref, as a
  # pushed ship task's is, so fm-pr-check.sh's named-head gate accepts it when
  # the forge supplies no head (GitLab). No project clone exists on disk.
  printf '%s\n' "$case_dir"
}

# The base branch's required checks as GitHub reports them: the classic branch
# protection summary on the branch, and the active ruleset rules for it. Each
# name is given as classic:<context> or ruleset:<context>; with no names the
# branch is unprotected and has no rules. Args: case_dir [kind:name]...
write_github_required() {
  local case_dir=$1 spec contexts='' checks='' rules='' protected=false
  shift
  for spec in "$@"; do
    case "$spec" in
      classic:*)
        protected=true
        contexts="${contexts:+$contexts,}\"${spec#classic:}\""
        checks="${checks:+$checks,}{\"context\":\"${spec#classic:}\",\"app_id\":null}"
        ;;
      ruleset:*)
        rules="${rules:+$rules,}{\"type\":\"required_status_checks\",\"parameters\":{\"required_status_checks\":[{\"context\":\"${spec#ruleset:}\"}]}}"
        ;;
      *) fail "write_github_required: unknown spec '$spec'" ;;
    esac
  done
  printf '{"name":"main","protected":%s,"protection":{"enabled":%s,"required_status_checks":{"enforcement_level":"%s","contexts":[%s],"checks":[%s]}}}\n' \
    "$protected" "$protected" "$([ "$protected" = true ] && echo non_admins || echo off)" "$contexts" "$checks" \
    > "$case_dir/github-branch.json"
  printf '[{"type":"deletion"}%s]\n' "${rules:+,$rules}" > "$case_dir/github-required-rules.json"
}

# Live GitHub JSON for the pre-merge verify, plus gh-axi for the
# post-merge fallback view. Merge itself is `gh pr merge --match-head-commit`.
# Args: case_dir head_sha
write_github_live_json() {
  local case_dir=$1 head=$2
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
}

write_github_red_json() {
  local case_dir=$1 head=$2 name=$3
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"$name","status":"COMPLETED","conclusion":"FAILURE"}]}
JSON
}

# One CheckRun rollup entry the way GitHub reports it. A conclusion or timestamp
# of "-" is emitted as JSON null. Args: name status conclusion [startedAt]
# [completedAt]
check_run() {
  local name=$1 status=$2 conclusion=$3 started=${4:--} completed=${5:-${4:--}}
  local conclusion_json='null' started_json='null' completed_json='null'
  [ "$conclusion" = - ] || conclusion_json="\"$conclusion\""
  [ "$started" = - ] || started_json="\"$started\""
  [ "$completed" = - ] || completed_json="\"$completed\""
  printf '{"__typename":"CheckRun","name":"%s","status":"%s","conclusion":%s,"startedAt":%s,"completedAt":%s}' \
    "$name" "$status" "$conclusion_json" "$started_json" "$completed_json"
}

status_context() {
  local name=$1 state=$2
  printf '{"__typename":"StatusContext","context":"%s","state":"%s"}' "$name" "$state"
}

# Live GitHub JSON whose rollup holds the given entries verbatim, so a test can
# put several runs of one check name at the same head the way GitHub does after
# it cancels a pull request's in-flight run and re-triggers it. mergeStateStatus
# stays CLEAN because that is what GitHub reports for exactly this case.
# Args: case_dir head_sha <rollup-entry-json>...
write_github_rollup_json() {
  local case_dir=$1 head=$2 entry rollup=''
  shift 2
  for entry in "$@"; do
    rollup="${rollup:+$rollup,}$entry"
  done
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[$rollup]}
JSON
}

assert_logged_gh_merge() {
  local case_dir=$1 number=$2 repo=$3 head line extra=
  shift 3
  head=$(cat "$case_dir/github-head")
  [ "$#" -eq 0 ] || extra=" $*"
  line="pr merge $number --repo $repo --match-head-commit $head$extra"
  grep -qxF "$line" "$case_dir/gh.log" \
    || fail "expected gh merge line: $line"$'\n'"got: $(grep '^pr merge ' "$case_dir/gh.log" || true)"
}

add_gh_mocks() {
  local case_dir=$1 head=$2
  write_github_live_json "$case_dir" "$head"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    [ "$#" -eq 5 ] && [ "${4:-}" = --repo ] || exit 2
    printf 'pull_request:\n  number: %s\n  state: %s\n' "$3" "${FM_TEST_GH_MERGE_STATE:-merged}"
    ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    case " $* " in
      *statusCheckRollup*)
        view_json=$FM_TEST_GH_VIEW_JSON
        if [ -f "${FM_TEST_GH_UPDATE_VIEW:-}" ] && [ -f "${FM_TEST_GH_UPDATE_DONE:-}" ]; then
          view_json=$FM_TEST_GH_UPDATE_VIEW
        fi
        if [ -n "${FM_TEST_GH_MERGEABLE_SEQUENCE:-}" ]; then
          call_n=$(( $(cat "$FM_TEST_GH_MERGEABLE_CALLS" 2>/dev/null || echo 0) + 1 ))
          printf '%s\n' "$call_n" > "$FM_TEST_GH_MERGEABLE_CALLS"
          call_m=$(sed -n "${call_n}p" "$FM_TEST_GH_MERGEABLE_SEQUENCE")
          [ -n "$call_m" ] || call_m=$(tail -n1 "$FM_TEST_GH_MERGEABLE_SEQUENCE")
          # An optional second word overrides the first check's conclusion.
          read -r call_m call_c <<< "$call_m"
          call_h=
          view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
          if [ -f "$view_dir/github-head-by-call" ]; then
            call_h=$(sed -n "${call_n}p" "$view_dir/github-head-by-call")
          fi
          jq -c --arg m "$call_m" --arg c "${call_c:-}" --arg h "$call_h" \
            '.mergeable = $m | if $h != "" then .headRefOid = $h else . end | if $c != "" then .statusCheckRollup[0].conclusion = $c else . end' \
            "$view_json"
        else
          cat "$view_json"
        fi
        if [ -f "${FM_TEST_GH_UPDATE_VIEW:-}" ] && [ -f "${FM_TEST_GH_UPDATE_DONE:-}" ] \
          && [ -f "${FM_TEST_GH_UPDATE_FINAL_VIEW:-}" ]; then
          cp "$FM_TEST_GH_UPDATE_FINAL_VIEW" "$FM_TEST_GH_UPDATE_VIEW"
        fi
        if [ -f "${FM_TEST_AWAY_RECORD_AFTER_VIEW:-}" ]; then
          if [ -s "${FM_TEST_AWAY_RECORD_AFTER_VIEW}" ]; then
            cp "$FM_TEST_AWAY_RECORD_AFTER_VIEW" "$FM_STATE_OVERRIDE/.afk-contract"
          else
            rm -f "$FM_STATE_OVERRIDE/.afk-contract"
          fi
        fi
        view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
        if [ -f "$view_dir/github-head-after-view" ]; then
          cp "$view_dir/github-head-after-view" "$view_dir/github-server-head"
          rm -f "$view_dir/github-head-after-view"
        fi
        exit 0
        ;;
      *headRefName,headRefOid*)
        [ -f "$(dirname "$FM_TEST_GH_HEAD")/github-head-branch" ] || exit 1
        # When asked, a third field: isCrossRepository, false unless the case
        # says the head branch is in a fork (github-cross-repo).
        case " $* " in
          *isCrossRepository*)
            printf '%s\t%s\t%s\n' "$(cat "$(dirname "$FM_TEST_GH_HEAD")/github-head-branch")" "$(cat "$FM_TEST_GH_HEAD")" \
              "$(cat "$(dirname "$FM_TEST_GH_HEAD")/github-cross-repo" 2>/dev/null || echo false)" ;;
          *) printf '%s\t%s\n' "$(cat "$(dirname "$FM_TEST_GH_HEAD")/github-head-branch")" "$(cat "$FM_TEST_GH_HEAD")" ;;
        esac
        exit 0
        ;;
      *headRefOid*)
        cat "$FM_TEST_GH_HEAD"
        exit 0
        ;;
      *isDraft*)
        cat "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" --json state --jq "*)
        # Another pull request's state, from github-pr-state lines
        # `<url> <STATE>`; unknown when the case names none.
        awk -v u="$3" '$1 == u { print $2; found = 1 } END { exit !found }' \
          "$(dirname "$FM_TEST_GH_HEAD")/github-pr-state" 2>/dev/null || exit 1
        exit 0
        ;;
      *" --json title,body "*)
        [ -f "${FM_TEST_GH_TEXT_JSON:-}" ] || exit 1
        cat "$FM_TEST_GH_TEXT_JSON"
        exit 0
        ;;
    esac
    ;;
  "pr merge")
    [ -z "${FM_TEST_GH_MERGE_ARGS:-}" ] || printf '%s\0' "$@" > "$FM_TEST_GH_MERGE_ARGS"
    if [ -n "${FM_TEST_META_AT_MERGE:-}" ] && [ -f "${FM_STATE_OVERRIDE:-}/task-x1.meta" ]; then
      cat "$FM_STATE_OVERRIDE/task-x1.meta" > "$FM_TEST_META_AT_MERGE"
    fi
    # The forge call runs inside the merge's critical section, so a real
    # away-record change attempted from here is the TOCTOU itself: whatever
    # happens to it happens between the authority read and the merge.
    if [ -x "${FM_TEST_AWAY_MUTATE_AT_MERGE:-}" ]; then
      away_rc=0
      "$FM_TEST_AWAY_MUTATE_AT_MERGE" > "$FM_TEST_AWAY_MUTATE_OUT" 2>&1 || away_rc=$?
      printf '%s\n' "$away_rc" > "$FM_TEST_AWAY_MUTATE_RC"
      "$FM_TEST_ROOT/bin/fm-afk-contract.sh" words \
        > "$FM_TEST_AWAY_WORDS_AT_MERGE" 2>/dev/null \
        || printf 'no-live-record\n' > "$FM_TEST_AWAY_WORDS_AT_MERGE"
    fi
    view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
    if [ -f "$view_dir/github-server-head" ]; then
      match=
      prev=
      for arg in "$@"; do
        if [ "$prev" = "--match-head-commit" ]; then
          match=$arg
        fi
        prev=$arg
      done
      if [ -n "$match" ] && [ "$match" != "$(cat "$view_dir/github-server-head")" ]; then
        printf 'error: head out of date\n' >&2
        exit 1
      fi
    fi
    if [ -n "${FM_TEST_GH_MERGE_OUTPUT:-}" ]; then
      printf '%s\n' "$FM_TEST_GH_MERGE_OUTPUT"
    else
      printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}"
    fi
    merge_rc=0
    if [ -f "${FM_TEST_GH_MERGE_RC_FILE:-}" ]; then
      merge_rc=$(cat "$FM_TEST_GH_MERGE_RC_FILE")
    fi
    exit "$merge_rc"
    ;;
  "api graphql")
    if [ -f "${FM_TEST_GH_GRAPHQL_FAIL:-}" ]; then
      echo 'error: could not reach the GitHub API' >&2
      exit 1
    fi
    cat "$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *)
    # The required-check reads: the branch itself, and its rules read without
    # the merge-queue filter the queue reader below applies.
    case " $* " in
      *" repos/"*"/pulls/"*"/update-branch "*)
        [ "${2:-}" = --method ] && [ "${3:-}" = PUT ] || exit 2
        expected=
        for arg in "$@"; do
          case "$arg" in expected_head_sha=*) expected=${arg#expected_head_sha=} ;; esac
        done
        [ -n "$expected" ] || exit 2
        server_head="$(dirname "$FM_TEST_GH_VIEW_JSON")/github-server-head"
        current=$(cat "$server_head" 2>/dev/null || cat "$FM_TEST_GH_HEAD")
        if [ "$current" != "$expected" ]; then
          printf 'gh: Head branch was modified. Review and try again. (HTTP 422)\n' >&2
          exit 1
        fi
        cp "$FM_TEST_GH_UPDATE_HEAD" "$FM_TEST_GH_HEAD"
        cp "$FM_TEST_GH_UPDATE_HEAD" "$server_head"
        : > "$FM_TEST_GH_UPDATE_DONE"
        printf '{"message":"Updating pull request branch."}\n'
        exit 0
        ;;
      *" repos/"*"/commits/"*"/check-runs"*)
        case "$*" in
          *"/commits/$(cat "$FM_TEST_GH_HEAD")/check-runs"*) ;;
          *) exit 1 ;;
        esac
        cat "$FM_TEST_GH_RUNS"
        exit $?
        ;;
      *" repos/"*"/rules/branches/"*merge_queue*) ;;
      *" repos/"*"/rules/branches/"*)
        if [ -f "${FM_TEST_GH_REQUIRED_RULES_FAIL:-}" ]; then
          cat "$FM_TEST_GH_REQUIRED_RULES_FAIL" >&2
          exit 1
        fi
        cat "$FM_TEST_GH_REQUIRED_RULES"
        exit 0
        ;;
      *" repos/"*"/branches/"*)
        if [ -f "$FM_TEST_GH_BRANCH_FAIL-after-update" ] && [ -f "$FM_TEST_GH_UPDATE_DONE" ]; then
          cat "$FM_TEST_GH_BRANCH_FAIL-after-update" >&2
          exit 1
        fi
        if [ -f "${FM_TEST_GH_BRANCH_FAIL:-}" ]; then
          cat "$FM_TEST_GH_BRANCH_FAIL" >&2
          exit 1
        fi
        cat "$FM_TEST_GH_BRANCH"
        exit 0
        ;;
    esac
    if [ -f "${FM_TEST_GH_RULES_FAIL_BODY:-}" ]; then
      cat "$FM_TEST_GH_RULES_FAIL_BODY" >&2
      exit 1
    fi
    if [ -f "${FM_TEST_GH_RULES_FAIL:-}" ]; then
      exit 1
    fi
    cat "$FM_TEST_GH_RULES"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

# gh mock that fails the merge call but succeeds live verify, so a real merge
# failure is distinguishable from the recording step.
add_gh_mocks_merge_fails() {
  local case_dir=$1
  local head=${2:-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}
  add_gh_mocks "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  printf 'error: pr merge failed\n' > "$case_dir/github-merge-output"
}

# Flag the shared gh mock so GraphQL outcome reads fail while live verify and
# merge still succeed. Args: case_dir [head_sha ignored]
add_gh_mock_outcome_read_fails() {
  local case_dir=$1
  : > "$case_dir/github-graphql-fail"
}

# gh-axi mock that merges but cannot answer its own view, so a case can prove
# what happens when neither reader can establish the outcome. Args: case_dir
add_gh_axi_mock_view_fails() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
}

add_failing_poll_publish_mv() {
  local case_dir=$1
  cat > "$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.fm-pr-poll-data.*) exit 1 ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
}

# glab mock recording every invocation together with the GITLAB_HOST it was
# given, so a test can prove the instance came from the URL. `mr view` answers
# from the case's JSON payload; marker files in the case dir drive the failure
# modes, so no test has to leak environment into a shared runner.
add_glab_mock() {
  local case_dir=$1
  cat > "$case_dir/fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf 'GITLAB_HOST=%s %s\n' "${GITLAB_HOST-<unset>}" "$*" >> "$FM_TEST_GLAB_LOG"
case_dir=$(dirname "$FM_TEST_GLAB_JSON")
case "${1:-} ${2:-}" in
  "mr view")
    [ ! -e "$case_dir/glab-view-fails" ] || exit 1
    if [ -e "$case_dir/glab-merge-called" ] && [ ! -e "$case_dir/glab-stays-open" ]; then
      cat "$case_dir/mr-post.json"
    else
      cat "$FM_TEST_GLAB_JSON"
      if [ -f "$case_dir/glab-head-after-view" ]; then
        cp "$case_dir/glab-head-after-view" "$case_dir/glab-server-head"
        rm -f "$case_dir/glab-head-after-view"
      fi
    fi
    exit 0
    ;;
  "mr merge")
    if [ -f "$case_dir/glab-server-head" ]; then
      sha=
      prev=
      for arg in "$@"; do
        if [ "$prev" = "--sha" ]; then
          sha=$arg
        fi
        prev=$arg
      done
      if [ -n "$sha" ] && [ "$sha" != "$(cat "$case_dir/glab-server-head")" ]; then
        echo "error: head out of date" >&2
        exit 1
      fi
    fi
    [ ! -e "$case_dir/glab-merge-fails" ] || { echo "error: mr merge failed" >&2 ; exit 1 ; }
    : > "$case_dir/glab-merge-called"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/glab"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
}

# write_mr_json <file> [<field>=<value> ...]
# A merge request payload that satisfies every pre-merge condition, with the
# named fields overridden so one case drives exactly one condition. Values are
# written into the JSON as-is, so a value may carry a JSON escape.
write_mr_json() {
  local file=$1 kv key value
  local state=opened detail=mergeable conflicts=false discussions=true
  local head=$MR_HEAD pipeline_sha=$MR_HEAD pipeline_status=success pipeline=present
  local merge_when_pipeline_succeeds=false merge_after=null
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      detail) detail=$value ;;
      conflicts) conflicts=$value ;;
      discussions) discussions=$value ;;
      head) head=$value ;;
      pipeline_sha) pipeline_sha=$value ;;
      pipeline_status) pipeline_status=$value ;;
      pipeline) pipeline=$value ;;
      merge_when_pipeline_succeeds) merge_when_pipeline_succeeds=$value ;;
      merge_after) merge_after=$value ;;
      *) fail "write_mr_json: unknown field '$key'" ;;
    esac
  done
  if [ "$pipeline" = present ]; then
    pipeline=$(printf '{"sha":"%s","status":"%s"}' "$pipeline_sha" "$pipeline_status")
  fi
  printf '{"iid":7,"state":"%s","detailed_merge_status":"%s","has_conflicts":%s,' \
    "$state" "$detail" "$conflicts" > "$file"
  printf '"blocking_discussions_resolved":%s,"sha":"%s","head_pipeline":%s,' \
    "$discussions" "$head" "$pipeline" >> "$file"
  printf '"merge_when_pipeline_succeeds":%s,"merge_after":%s}\n' \
    "$merge_when_pipeline_succeeds" "$merge_after" >> "$file"
}

# tea mock recording every invocation, so a test can prove the login and
# --repo slug used. "login list" answers from a fixture logins file; a plain
# read of /repos/.../pulls/<n> answers from pr.json (or pr-post.json once a
# merge has been recorded, mirroring add_glab_mock's post-merge switch);
# /repos/.../commits/<sha>/status answers its first page from tea-status.json
# and page <n> from tea-status-page<n>.json, an empty page once that file is
# absent, so a case can put a failing context past the first page; a POST to
# .../pulls/<n>/merge is the one path that can actually record a merge. The
# repository read /repos/{owner}/{repo} answers from tea-repo.json, or a
# default_merge_style of merge when that file is absent.
# Verified against a real Forgejo instance that "tea api" reports an
# HTTP-level failure with exit status 0 and the error only in the body
# (docs/forgejo-tea-integration.md), so every branch here exits 0 too - a test
# that wants a merge refused writes tea-merge-fails and expects fm-pr-merge.sh
# to detect it only through the follow-up confirm read, never through this
# mock's own exit status.
add_tea_mock() {
  local case_dir=$1
  cat > "$case_dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
set -u
log_dir=$(dirname "$FM_TEST_TEA_LOG")
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"

if [ "${1:-} ${2:-}" = "login list" ]; then
  cat "$log_dir/tea-logins.json"
  exit 0
fi

[ "${1:-}" = api ] || exit 0
shift
endpoint= do_value= head_commit_id=
while [ $# -gt 0 ]; do
  case "$1" in
    -X) shift 2 ;;
    --login|--repo) shift 2 ;;
    -f)
      case "$2" in
        Do=*) do_value=${2#Do=} ;;
        head_commit_id=*) head_commit_id=${2#head_commit_id=} ;;
      esac
      shift 2
      ;;
    /repos/*) endpoint=$1; shift ;;
    *) shift ;;
  esac
done
case "$endpoint" in
  */status|*/status\?*)
    [ ! -e "$log_dir/tea-status-fails" ] || exit 1
    page=1
    case "$endpoint" in
      *page=*) page=${endpoint##*page=}; page=${page%%&*} ;;
    esac
    if [ "$page" = 1 ]; then
      cat "$log_dir/tea-status.json"
    elif [ -e "$log_dir/tea-status-page$page.json" ]; then
      cat "$log_dir/tea-status-page$page.json"
    else
      printf '{"state":"","total_count":0,"statuses":[]}\n'
    fi
    ;;
  "/repos/{owner}/{repo}")
    [ ! -e "$log_dir/tea-repo-fails" ] || exit 1
    if [ -e "$log_dir/tea-repo.json" ]; then
      cat "$log_dir/tea-repo.json"
    else
      printf '{"default_merge_style":"merge"}\n'
    fi
    ;;
  */merge)
    if [ -e "$log_dir/tea-merge-fails" ]; then
      printf '{"message":"merge failed"}\n'
    elif [ -e "$log_dir/tea-expected-head" ] \
      && [ "$head_commit_id" != "$(cat "$log_dir/tea-expected-head")" ]; then
      printf '{"message":"head out of date"}\n'
    else
      : > "$log_dir/tea-merge-called"
      printf '%s\n' "$do_value" > "$log_dir/tea-merge-do"
      : > "$log_dir/tea-merged"
      printf '{}\n'
    fi
    ;;
  *)
    [ ! -e "$log_dir/tea-view-fails" ] || exit 1
    if [ -e "$log_dir/tea-merged" ] && [ -s "$log_dir/tea-post-merge-view-failures" ]; then
      left=$(cat "$log_dir/tea-post-merge-view-failures")
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$log_dir/tea-post-merge-view-failures"
        exit 1
      fi
    fi
    if [ -e "$log_dir/tea-merged" ]; then
      cat "$log_dir/pr-post.json"
    else
      cat "$log_dir/pr.json"
      if [ -f "$log_dir/tea-head-after-view" ]; then
        cp "$log_dir/tea-head-after-view" "$log_dir/tea-expected-head"
        rm -f "$log_dir/tea-head-after-view"
      fi
    fi
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tea"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
}

# write_forgejo_pr_json <file> [<field>=<value> ...]
# A pull request payload that satisfies every pre-merge condition by default,
# with named fields overridden so one case drives exactly one condition.
write_forgejo_pr_json() {
  local file=$1 kv key value
  local state=open mergeable=true merged=false draft=false head=$FJ_HEAD
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      mergeable) mergeable=$value ;;
      merged) merged=$value ;;
      draft) draft=$value ;;
      head) head=$value ;;
      *) fail "write_forgejo_pr_json: unknown field '$key'" ;;
    esac
  done
  printf '{"state":"%s","mergeable":%s,"merged":%s,"draft":%s,"head":{"sha":"%s"}}\n' \
    "$state" "$mergeable" "$merged" "$draft" "$head" > "$file"
}

# write_forgejo_status_json <file> [state=<value>] [total_count=<n>]
# Defaults to a successful combined status; total_count=0 renders the
# unconfigured-CI shape verified against a real instance (empty state, zero
# count), regardless of any state= override.
write_forgejo_status_json() {
  local file=$1 kv key value
  local state=success total=1
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      total_count) total=$value ;;
      *) fail "write_forgejo_status_json: unknown field '$key'" ;;
    esac
  done
  if [ "$total" = 0 ]; then
    printf '{"state":"","total_count":0,"statuses":[]}\n' > "$file"
  else
    printf '{"state":"%s","total_count":%s,"statuses":[%s]}\n' "$state" "$total" \
      "$(seq "$total" | sed "s/.*/{\"context\":\"ci-&\",\"status\":\"$state\"}/" | paste -sd, -)" \
      > "$file"
  fi
}

# write_tea_logins_json <file> <name> <url> [<name> <url> ...]
# Reproduces the multi-line pretty-printed shape of a real
# `tea login list --output json` (docs/forgejo-tea-integration.md). The login
# match parses it as JSON, so tests/fm-pr-check-security.test.sh pins the
# compact single-line shapes separately.
write_tea_logins_json() {
  local file=$1 name url first=1
  shift
  : > "$file"
  printf '[\n' >> "$file"
  while [ "$#" -gt 0 ]; do
    name=$1
    url=$2
    shift 2
    [ "$first" = 1 ] || printf ',\n' >> "$file"
    first=0
    printf '  {\n    "name": "%s",\n    "url": "%s",\n    "ssh_host": "",\n    "user": "",\n    "default": "false"\n  }' \
      "$name" "$url" >> "$file"
  done
  printf '\n]\n' >> "$file"
}

# make_forgejo_case <name> [<pr-field>=<value> ...]: a case dir with the tea
# mock, a matching login fixture, a pull request payload, and a successful
# combined status. Echoes the case dir.
make_forgejo_case() {
  local name=$1 case_dir
  shift
  case_dir=$(make_case "$name")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  add_tea_mock "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/tea.log"
  write_tea_logins_json "$case_dir/tea-logins.json" "$FJ_LOGIN" "https://$FJ_HOST"
  write_forgejo_pr_json "$case_dir/pr.json" "$@"
  write_forgejo_pr_json "$case_dir/pr-post.json" state=closed mergeable=false merged=true head="$FJ_HEAD"
  write_forgejo_status_json "$case_dir/tea-status.json"
  printf '%s\n' "$FJ_HEAD" > "$case_dir/tea-expected-head"
  printf '%s\n' "$case_dir"
}

# make_gitlab_case <name> [<field>=<value> ...]: a case dir with both forge
# mocks and a merge request payload. Echoes the case dir.
make_gitlab_case() {
  local name=$1 case_dir
  shift
  case_dir=$(make_case "$name")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" cccccccccccccccccccccccccccccccccccccccc
  add_glab_mock "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/glab.log"
  write_mr_json "$case_dir/mr.json" "$@"
  write_mr_json "$case_dir/mr-post.json" state=merged
  printf '%s\n' "$case_dir"
}

# mirror_path_without <dir> <tool> [<bindir> ...]: the whole search path
# re-exposed by symlink except one tool, because a real copy anywhere on PATH
# would prove nothing. The named bindirs are mirrored ahead of the search path,
# so the case's own mocks answer for every tool that is not the omitted one and
# the refusal names that tool alone whatever the host happens to have installed.
mirror_path_without() {
  local dir=$1 omit=$2 search bindir entry name
  shift 2
  mkdir -p "$dir"
  search=$(printf '%s\n' "$@"; printf '%s\n' "$BASE_PATH" | tr ':' '\n')
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=${entry##*/}
      [ "$name" = "$omit" ] && continue
      [ -e "$dir/$name" ] || ln -s "$entry" "$dir/$name" 2>/dev/null
    done
  done <<EOF
$search
EOF
  ! PATH="$dir" command -v "$omit" >/dev/null 2>&1 \
    || fail "the $omit-free search path still resolved $omit"
}

# The merge line glab was asked to run, so a test asserts one exact invocation
# rather than a substring of the whole log.
glab_merge_line() {
  grep -F ' mr merge ' "$1" || true
}

run_pr_merge() {
  local case_dir=$1 rc; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="${FM_TEST_HOME:-$case_dir/home}" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_RULES="$case_dir/github-rules" \
  FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
  FM_TEST_GH_MERGEABLE_SEQUENCE="${FM_TEST_GH_MERGEABLE_SEQUENCE:-}" \
  FM_TEST_GH_MERGEABLE_CALLS="$case_dir/mergeable-calls" \
  FM_TEST_GH_UPDATE_VIEW="$case_dir/github-view-after-update.json" \
  FM_TEST_GH_UPDATE_FINAL_VIEW="$case_dir/github-view-after-update-final.json" \
  FM_TEST_GH_UPDATE_DONE="$case_dir/github-update-done" \
  FM_TEST_GH_UPDATE_HEAD="$case_dir/github-head-after-update" \
  FM_TEST_GH_HEAD="$case_dir/github-head" \
  FM_TEST_GH_TEXT_JSON="$case_dir/github-text.json" \
  FM_TEST_GH_MERGE_ARGS="$case_dir/github-merge-args" \
  FM_TEST_GH_RUNS="$case_dir/github-runs.json" \
  FM_TEST_GH_MERGE_RC_FILE="$case_dir/github-merge-rc" \
  FM_TEST_GH_MERGE_OUTPUT="$(cat "$case_dir/github-merge-output" 2>/dev/null || true)" \
  FM_TEST_GH_GRAPHQL_FAIL="$case_dir/github-graphql-fail" \
  FM_TEST_GH_RULES_FAIL="$case_dir/github-rules-fail" \
  FM_TEST_GH_RULES_FAIL_BODY="$case_dir/github-rules-fail-body" \
  FM_TEST_GH_BRANCH="$case_dir/github-branch.json" \
  FM_TEST_GH_BRANCH_FAIL="$case_dir/github-branch-fail" \
  FM_TEST_GH_REQUIRED_RULES="$case_dir/github-required-rules.json" \
  FM_TEST_GH_REQUIRED_RULES_FAIL="$case_dir/github-required-rules-fail" \
  FM_TEST_META_AT_MERGE="$case_dir/meta-at-merge" \
  FM_TEST_AWAY_RECORD_AFTER_VIEW="$case_dir/away-record-after-view" \
  FM_TEST_ROOT="$ROOT" \
  FM_TEST_AWAY_MUTATE_AT_MERGE="${FM_TEST_AWAY_MUTATE_AT_MERGE:-}" \
  FM_TEST_AWAY_MUTATE_OUT="$case_dir/away-mutate-output" \
  FM_TEST_AWAY_MUTATE_RC="$case_dir/away-mutate-rc" \
  FM_TEST_AWAY_WORDS_AT_MERGE="$case_dir/away-words-at-merge" \
  FM_TEST_REAL_MV="$REAL_MV" \
  FM_TEST_GLAB_LOG="$case_dir/glab.log" \
  FM_TEST_GLAB_JSON="$case_dir/mr.json" \
  FM_TEST_TEA_LOG="$case_dir/tea.log" \
  HOME="${FM_TEST_USER_HOME:-$case_dir/user-home}" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_MERGE" "$@"
  rc=$?
  if [ "${case_dir##*/}" = unsafe-url-segment ] && [ "$rc" -eq 2 ]; then
    echo 'error: PR URL must match https://github.com/<owner>/<repo>/pull/<number>' >&2
    return 1
  fi
  return "$rc"
}

write_github_outcome() {
  local case_dir=$1 state=$2 merged=$3 queued=$4 base=$5
  printf '%s\n' \
    "state=$state" \
    "merged=$merged" \
    "queued=$queued" \
    "base=$base" > "$case_dir/github-outcome"
}

write_away_record() {
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-afk-contract.sh" enter "$@" >/dev/null
}

test_verified_merge_records_pr_and_head() {
  local case_dir rc
  case_dir=$(make_case records-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" deadbeefcafefeed0000000000000000deadbeef
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-before-merge: fm-pr-merge should succeed"
  assert_grep 'pr=https://github.com/example/repo/pull/9' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr_head= was not recorded"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "fm-pr-merge records pr= and pr_head= for a verified GitHub merge"
}

# The forge call is the point of no return: once gh-axi has merged, nothing this
# script does afterwards can un-merge it. Proving pr= is already in the task's
# meta at that moment is what makes a later failure unable to lose the merge.
test_pr_metadata_is_recorded_before_the_forge_call() {
  local case_dir rc
  case_dir=$(make_case records-ahead-of-forge-call)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/meta-at-merge"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-ahead-of-forge-call: fm-pr-merge should succeed"
  assert_logged_gh_merge "$case_dir" 62 example/repo --squash
  assert_grep 'pr=https://github.com/example/repo/pull/62' "$case_dir/meta-at-merge" \
    "records-ahead-of-forge-call: the merge ran before pr= was recorded"
  pass "fm-pr-merge records pr= before the forge call can land the merge"
}

test_merge_failure_propagates_after_recording() {
  local case_dir rc
  case_dir=$(make_case merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/13 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "merge-fails: fm-pr-merge should propagate the gh-axi merge failure"
  assert_grep 'pr=https://github.com/example/repo/pull/13' "$case_dir/state/task-x1.meta" \
    "merge-fails: pr= should already be recorded even though the merge itself failed"
  pass "fm-pr-merge propagates a real merge failure without silently succeeding"
}

test_github_merged_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-merged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1010101010101010101010101010101010101010
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-merged: a merged PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/51 is merged' \
    "$case_dir/stdout" "github-verified-merged: success was not reported as verified"
  assert_grep 'api graphql' "$case_dir/gh.log" \
    "github-verified-merged: the PR outcome was not read back after merging"
  pass "fm-pr-merge verifies a genuinely merged GitHub pull request"
}

test_github_verified_merge_requires_poll_recording() {
  local case_dir rc
  case_dir=$(make_case github-poll-recording-fails)
  add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111
  add_failing_poll_publish_mv "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/55 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-poll-recording-fails: poll setup failure should fail the merge wrapper"
  assert_grep 'error: could not publish PR poll' "$case_dir/stderr" \
    "github-poll-recording-fails: poll setup failure was not reported"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-poll-recording-fails: failed poll setup was reported as a verified merge"
  assert_grep 'pr=https://github.com/example/repo/pull/55' "$case_dir/state/task-x1.meta" \
    "github-poll-recording-fails: metadata was not retained for the attempted merge"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-poll-recording-fails: the failed poll setup left a runnable poll"
  pass "fm-pr-merge refuses to claim a merge when poll recording fails"
}

test_github_open_unqueued_outcome_refuses() {
  local case_dir rc
  case_dir=$(make_case github-open-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2020202020202020202020202020202020202020
  write_github_outcome "$case_dir" OPEN false false master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/52 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-open-unqueued: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-open-unqueued: refusal did not name the concrete observed state"
  assert_grep 'pr=https://github.com/example/repo/pull/52' "$case_dir/state/task-x1.meta" \
    "github-open-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-open-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge refuses a GitHub merge call that leaves the PR open and unqueued"
}

# GitHub reports mergeable=UNKNOWN for a short while after a push or a base
# branch change while it recomputes mergeability. When that is the only
# failing condition, the gate re-reads and re-checks every live condition on
# a bounded retry instead of refusing a pull request that is simply pending.
test_github_mergeable_unknown_retries_then_succeeds() {
  local case_dir rc head
  head=4242424242424242424242424242424242424242
  case_dir=$(make_case github-mergeable-unknown-then-mergeable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/83 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-mergeable-unknown-then-mergeable: a merge should succeed once mergeable resolves"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-then-mergeable: expected exactly 2 mergeable reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-unknown-then-mergeable: the wrapper attempted more than one merge"
  assert_grep 'pr=https://github.com/example/repo/pull/83' "$case_dir/state/task-x1.meta" \
    "github-mergeable-unknown-then-mergeable: pr= was not recorded"
  pass "fm-pr-merge retries a bounded number of times when mergeable is UNKNOWN and merges once it resolves"
}

# Every attempt still reads mergeable=UNKNOWN: the bound is spent and the gate
# reports mergeability as still pending rather than calling the pull request
# unmergeable, never attempting a merge on an unresolved read.
test_github_mergeable_unknown_exhausts_bound_and_reports_pending() {
  local case_dir rc head
  head=4343434343434343434343434343434343434343
  case_dir=$(make_case github-mergeable-unknown-exhausted)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-unknown-exhausted: a mergeable read that never resolves must still fail"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 5 ] \
    || fail "github-mergeable-unknown-exhausted: expected exactly 5 bounded mergeable reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-exhausted: a merge was attempted while mergeable never resolved"
  assert_grep "mergeability for https://github.com/example/repo/pull/84 is still being computed by GitHub; retry shortly" \
    "$case_dir/stderr" \
    "github-mergeable-unknown-exhausted: the exhausted retry did not report mergeability as still pending"
  pass "fm-pr-merge reports mergeability still pending after its bounded UNKNOWN retry is spent"
}

# A check that turns red between two UNKNOWN reads must refuse on the re-check:
# the retry re-reads every live condition, not only mergeable.
test_github_mergeable_unknown_retry_rechecks_checks() {
  local case_dir rc head
  head=4545454545454545454545454545454545454545
  case_dir=$(make_case github-mergeable-unknown-check-turns-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN 'UNKNOWN FAILURE' > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-unknown-check-turns-red: a check that turned red must refuse"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-check-turns-red: expected exactly 2 reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: the re-check did not refuse the red check"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: a red check was reported as mergeability pending"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-check-turns-red: gh pr merge ran after a check turned red"
  pass "fm-pr-merge refuses on the UNKNOWN re-check when a check turned red between reads"
}

# A real conflict (mergeable=CONFLICTING) is a different condition from GitHub
# still computing mergeability, and must refuse immediately like every other
# refusal, never retried.
test_github_mergeable_conflicting_is_not_retried() {
  local case_dir rc head
  head=4444444444444444444444444444444444444444
  case_dir=$(make_case github-mergeable-conflicting)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.mergeable = "CONFLICTING"' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-conflicting: a genuine conflict must refuse"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-conflicting: a genuine conflict was retried instead of refused immediately"
  assert_grep 'mergeable is "CONFLICTING", not MERGEABLE' "$case_dir/stderr" \
    "github-mergeable-conflicting: the conflict was not named"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-conflicting: a genuine conflict was reported as still being computed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-conflicting: gh pr merge ran on a conflicting PR"
  pass "fm-pr-merge refuses a genuine mergeable conflict immediately, without retrying"
}

test_github_unreadable_outcome_keeps_pr_bookkeeping() {
  local case_dir rc
  case_dir=$(make_case github-outcome-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3131313131313131313131313131313131313131
  add_gh_mock_outcome_read_fails "$case_dir" 3131313131313131313131313131313131313131
  add_gh_axi_mock_view_fails "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-outcome-read-fails: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" "github-outcome-read-fails: the unreadable outcome was not reported"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" "github-outcome-read-fails: the refusal did not name both failed reads"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-outcome-read-fails: an unproved merge was reported as verified"
  # The merge call itself returned success, so the pull request may well have
  # landed. Losing the reference here would leave teardown with nothing to
  # verify against and no merge poll to catch up.
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-outcome-read-fails: a successful merge call lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-outcome-read-fails: no merge poll was armed for a merge that may have landed"
  pass "fm-pr-merge keeps PR bookkeeping when it cannot read a successful merge call's outcome"
}

test_github_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-refusal-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-refusal-quotes-forge: an unproved merge must fail"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's own explanation was discarded on the refusal"
  assert_grep "not this script's verdict" "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's text was not marked as the forge's own"
  assert_grep 'error: GitHub merge outcome was not successful: state=OPEN, merged=false, isInMergeQueue=false' \
    "$case_dir/stderr" "github-refusal-quotes-forge: the wrapper's own verdict was lost"
  # A forge sentence about the merge queue must never stand on its own line, or
  # it reads as this script's verdict rather than as quoted forge output.
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-refusal-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'will be added to the merge queue' "$case_dir/stdout" \
    "github-refusal-quotes-forge: the forge's unverified report leaked to stdout"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-refusal-quotes-forge: an unproved merge was reported as verified"
  pass "fm-pr-merge refuses with the forge's own output quoted apart from its verdict"
}

test_github_auto_merge_without_queue_refuses_legibly() {
  local case_dir rc spelling
  for spelling in --auto --auto=true; do
    case_dir=$(make_case "github-auto-no-queue${spelling#--auto}")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
    write_github_outcome "$case_dir" OPEN false false main
    : > "$case_dir/github-rules"
    : > "$case_dir/gh-axi.log"
    : > "$case_dir/gh.log"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      --attended-override -- "$spelling" --merge \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "github-auto-no-queue: an armed but unlanded auto-merge must still fail"
    assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
      "github-auto-no-queue: refusal did not name the concrete observed state"
    assert_grep 'auto-merge was requested and armed for https://github.com/example/repo/pull/66' \
      "$case_dir/stderr" "github-auto-no-queue: the refusal never explained the armed auto-merge"
    assert_grep 'nothing is merged or in the merge queue yet' "$case_dir/stderr" \
      "github-auto-no-queue: the refusal left the operator to infer the pending state"
    assert_logged_gh_merge "$case_dir" 66 example/repo "$spelling" --merge
    [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
      || fail "github-auto-no-queue: the wrapper attempted more than one merge"
    assert_grep 'pr=https://github.com/example/repo/pull/66' "$case_dir/state/task-x1.meta" \
      "github-auto-no-queue: the attempted merge lost its PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "github-auto-no-queue: the attempted merge did not leave its poll armed"
  done
  pass "fm-pr-merge explains an armed auto-merge that landed nothing on a queue-less base"
}

test_github_failed_merge_never_claims_armed_auto_merge() {
  local case_dir rc
  case_dir=$(make_case github-auto-merge-command-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-auto-merge-command-fails: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-auto-merge-command-fails: refusal did not name the concrete observed state"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: a failed merge command was reported as an armed auto-merge"
  assert_grep 'auto-merge was requested for https://github.com/example/repo/pull/67' \
    "$case_dir/stderr" \
    "github-auto-merge-command-fails: the refusal never said auto-merge had only been requested"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-auto-merge-command-fails: a failed merge command was reported as verified"
  pass "fm-pr-merge never reports auto-merge as armed when the merge command failed"
}

test_github_failed_merge_with_queue_flags_never_claims_acceptance() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-queue-flags: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: refusal did not name the concrete observed state"
  assert_no_grep 'was accepted with the exact flags' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an accepted request"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an armed auto-merge"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the failed merge command lost its concrete retry guidance"
  assert_grep 'task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the retry guidance named no queue flags"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-queue-flags: a failed merge command was reported as verified"
  pass "fm-pr-merge claims no acceptance for a failed merge command carrying queue flags"
}

test_github_accepted_queue_flags_do_not_echo_back_the_same_command() {
  local case_dir rc
  case_dir=$(make_case github-accepted-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/68 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-accepted-queue-flags: an unproved merge must still fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-accepted-queue-flags: refusal did not name the concrete observed state"
  assert_grep 'this run refuses even though the request for https://github.com/example/repo/pull/68 was accepted with the exact flags base branch main requires (--auto --merge)' \
    "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal did not explain that the right flags were already used"
  assert_grep "re-check the pull request's merge queue state" "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal named no concrete next step"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal echoed back the command that just refused"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-accepted-queue-flags: an unproved merge was reported as verified"
  pass "fm-pr-merge does not echo back queue flags the caller already used"
}

test_github_mismatched_queue_flags_still_name_the_retry() {
  local case_dir rc
  case_dir=$(make_case github-mismatched-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8282828282828282828282828282828282828282
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/69 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mismatched-queue-flags: an unproved merge must still fail"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-mismatched-queue-flags: a caller method the queue does not use lost its retry guidance"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-mismatched-queue-flags: the exact compatible flags were not named"
  pass "fm-pr-merge still names retry flags when the caller used a different method"
}

test_github_unrecognised_queue_method_still_names_the_queue() {
  local case_dir rc
  case_dir=$(make_case github-unrecognised-queue-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8383838383838383838383838383838383838383
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=FASTFORWARD\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unrecognised-queue-method: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue, but its configured merge method (FASTFORWARD) is not one this script recognises' \
    "$case_dir/stderr" \
    "github-unrecognised-queue-method: a readable queue rule produced no queue mention"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unrecognised-queue-method: retry flags were named for a method nothing recognises"
  assert_no_grep '--auto --' "$case_dir/stderr" \
    "github-unrecognised-queue-method: a merge method was guessed for the caller"
  pass "fm-pr-merge names the queue requirement even when its method is unrecognised"
}

test_github_unreadable_queue_rules_are_not_reported_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8484848484848484848484848484848484848484
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules-fail"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-queue-rules: an unproved merge must fail"
  assert_grep 'the branch rules for base branch main could not be read' "$case_dir/stderr" \
    "github-unreadable-queue-rules: an unreadable rules response read like a queue-less base"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unreadable-queue-rules: retry flags were named from rules nothing could read"
  pass "fm-pr-merge distinguishes unreadable branch rules from a base with no merge queue"
}

# A repository whose plan does not expose branch rules answers the rules
# endpoint with a 403 whose body is GitHub's own plan-upgrade message, not a
# generic auth or rate-limit failure. That repository cannot have a
# merge_queue rule either, so it must read as no queue rather than unreadable
# - an attended read still fails the merge here only because the queue-aware
# outcome read (api graphql) was never set up for this case, exactly like the
# no-queue-rule case below; the queue read itself is proven by the absence of
# 'merge-queue' wording in the refusal.
test_github_plan_gated_403_reads_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-plan-gated-403)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8989898989898989898989898989898989898989
  write_github_outcome "$case_dir" OPEN false false main
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-plan-gated-403: an unproved merge must fail"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was read as an unreadable or present queue rule"
  assert_no_grep 'could not be read' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was reported as an unreadable rules response"
  pass "fm-pr-merge reads a plan-gated 403 on branch rules as no merge queue, not unreadable"
}

# The practical effect of the fix: while away, a private repository's plan-gated 403
# must no longer refuse the merge the way any other unreadable queue response
# does.
test_away_plan_gated_403_does_not_block_the_merge() {
  local case_dir rc url head
  head=cececececececececececececececececececece
  url=https://github.com/example/repo/pull/91
  case_dir=$(make_case away-plan-gated-403)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-plan-gated-403: a private repo's plan-gated 403 must not block an away merge"
  assert_logged_gh_merge "$case_dir" 91 example/repo --squash
  pass "away merge proceeds on a plan-gated 403 because that repository cannot have a merge queue"
}

test_github_no_queue_rule_says_nothing_about_a_queue() {
  local case_dir rc
  case_dir=$(make_case github-no-queue-rule)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8585858585858585858585858585858585858585
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-no-queue-rule: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-no-queue-rule: refusal did not name the concrete observed state"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-no-queue-rule: a base with no queue rule was told it requires the merge queue"
  pass "fm-pr-merge says nothing about a merge queue when the base branch has no queue rule"
}

test_github_unmerged_fallback_cannot_replace_queue_aware_read() {
  local case_dir rc
  case_dir=$(make_case github-unmerged-fallback)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8686868686868686868686868686868686868686
  add_gh_mock_outcome_read_fails "$case_dir"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view") printf 'pull_request:\n  number: %s\n  state: open\n' "$3" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unmerged-fallback: an unproved merge must fail"
  assert_grep 'pr view 73 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-unmerged-fallback: the fallback view was not consulted"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback was treated as a readable outcome"
  assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback reached detailed outcome handling"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unmerged-fallback: an unproved merge was reported as verified"
  pass "fm-pr-merge accepts only a proved merge from the gh-axi fallback"
}

test_github_unreadable_outcome_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-outcome-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8787878787878787878787878787878787878787
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  add_gh_axi_mock_view_fails "$case_dir"
  add_gh_mock_outcome_read_fails "$case_dir" 8787878787878787878787878787878787878787
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-outcome-quotes-forge: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the unreadable outcome was not reported"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the forge's only evidence was discarded"
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-unreadable-outcome-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unreadable-outcome-quotes-forge: an unproved merge was reported as verified"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-unreadable-outcome-quotes-forge: the attempted merge lost its merge poll"
  pass "fm-pr-merge quotes the forge output when it cannot read the outcome either"
}

test_github_failed_gh_read_falls_back_to_gh_axi() {
  local case_dir rc
  case_dir=$(make_case github-gh-read-falls-back)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  add_gh_mock_outcome_read_fails "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-gh-read-falls-back: a merge the gh-axi view proves must succeed"
  assert_grep 'pr view 63 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-gh-read-falls-back: the gh-axi view was never consulted after gh's read failed"
  assert_grep 'verified: https://github.com/example/repo/pull/63 is merged' \
    "$case_dir/stdout" "github-gh-read-falls-back: the proven merge was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/63' "$case_dir/state/task-x1.meta" \
    "github-gh-read-falls-back: the merged PR was not recorded for teardown"
  pass "fm-pr-merge falls back to the gh-axi view when gh's read fails"
}

test_github_failed_merge_names_an_observed_landed_state() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-actually-landed)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" MERGED true false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-actually-landed: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the original forge error was masked"
  assert_grep 'state=MERGED, merged=true, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the observed landed state was never named"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-actually-landed: a failed merge command was reported as verified"
  assert_grep 'pr=https://github.com/example/repo/pull/64' "$case_dir/state/task-x1.meta" \
    "github-failed-merge-actually-landed: the landed PR lost its reference"
  pass "fm-pr-merge names a landed state hiding behind a failed GitHub merge command"
}

test_github_without_gh_still_uses_gh_axi_merge() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/60 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing, before recording"
}

test_github_without_gh_failed_read_keeps_bookkeeping() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh-read-fails: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh-read-fails: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh-read-fails: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh-read-fails: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing rather than merging blind"
}

test_github_zero_exit_queue_required_refuses_with_exact_retry() {
  local case_dir rc
  case_dir=$(make_case github-zero-exit-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2121212121212121212121212121212121212121
  write_github_outcome "$case_dir" OPEN false false 'release/2026'
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/56 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-zero-exit-queue-required: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the concrete observed state"
  assert_grep 'base branch release/2026 requires the merge queue' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the exact compatible flags"
  assert_grep 'api --paginate repos/example/repo/rules/branches/release%2F2026' "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue rules were not read with pagination and encoded branch path"
  assert_logged_gh_merge "$case_dir" 56 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-zero-exit-queue-required: the wrapper attempted more than one merge"
  assert_no_grep --auto "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue flags were auto-applied to the attempted merge"
  assert_grep 'pr=https://github.com/example/repo/pull/56' "$case_dir/state/task-x1.meta" \
    "github-zero-exit-queue-required: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-zero-exit-queue-required: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge reports exact queue retry flags after a zero-exit false success"
}

test_github_closed_unqueued_outcome_omits_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-closed-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2323232323232323232323232323232323232323
  write_github_outcome "$case_dir" CLOSED false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-closed-unqueued: an unproved merge must fail"
  assert_grep 'state=CLOSED, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-closed-unqueued: refusal did not name the concrete observed state"
  assert_no_grep 'requires the merge queue' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received unusable queue guidance"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received retry flags"
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-closed-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-closed-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge omits merge-queue retry guidance for a closed GitHub PR"
}

test_github_queued_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-queued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3030303030303030303030303030303030303030
  write_github_outcome "$case_dir" OPEN false true master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/53 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-queued: a queued PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/53 is queued' \
    "$case_dir/stdout" "github-verified-queued: success was not reported as queued"
  assert_no_grep 'merged:' "$case_dir/stdout" \
    "github-verified-queued: the forge CLI's unverified merged report leaked through"
  assert_grep 'pr=https://github.com/example/repo/pull/53' "$case_dir/state/task-x1.meta" \
    "github-verified-queued: the queued PR was not recorded for teardown"
  pass "fm-pr-merge accepts and accurately reports a GitHub merge-queue entry"
}

test_github_queue_required_refusal_names_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/54 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-queue-required: an incompatible direct merge must fail"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-queue-required: the original forge failure was not preserved"
  assert_grep 'base branch master requires the merge queue' "$case_dir/stderr" \
    "github-queue-required: refusal did not name the queue requirement"
  grep -F -- '--attended-override -- --auto --merge' "$case_dir/stderr" >/dev/null \
    || fail "github-queue-required: refusal did not name the exact compatible flags"
  assert_logged_gh_merge "$case_dir" 54 example/repo --squash
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-queue-required: the failed forge call did not leave the merge poll armed"
  pass "fm-pr-merge explains how to retry with the required GitHub merge queue method"
}

test_github_agreeing_queue_rules_keep_retry_guidance() {
  local case_dir rc
  case_dir=$(make_case github-agreeing-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2424242424242424242424242424242424242424
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\nmerge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/58 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-agreeing-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue' "$case_dir/stderr" \
    "github-agreeing-queue-rules: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules omitted exact retry flags"
  assert_no_grep 'exact retry flags are ambiguous' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules were reported as ambiguous"
  pass "fm-pr-merge aggregates agreeing merge-queue rules"
}

test_github_conflicting_queue_rules_report_ambiguity() {
  local case_dir rc
  case_dir=$(make_case github-conflicting-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2525252525252525252525252525252525252525
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\nmerge_method=SQUASH\nmerge_method=SQUASH\n' \
    > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/59 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-conflicting-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main has conflicting merge queue methods (MERGE, SQUASH)' \
    "$case_dir/stderr" \
    "github-conflicting-queue-rules: conflicting methods were not named"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep '--attended-override -- --auto --squash' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep 'SQUASH, SQUASH' "$case_dir/stderr" \
    "github-conflicting-queue-rules: a repeated queue method was named twice"
  pass "fm-pr-merge reports ambiguity for conflicting merge-queue rules"
}

test_extra_merge_args_forwarded() {
  local case_dir rc
  case_dir=$(make_case extra-args)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "extra-args: branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "extra-args: refusal did not name --attended-override"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "extra-args: gh pr merge ran despite the denylist"

  case_dir=$(make_case extra-args-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 \
    --attended-override -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "extra-args-attended: attended override should merge"
  assert_logged_gh_merge "$case_dir" 15 example/repo --squash --delete-branch
  pass "fm-pr-merge refuses branch deletion unless --attended-override is passed"
}

test_missing_meta_refuses_before_merge() {
  local case_dir fakebin rc
  case_dir="$TMP_ROOT/missing-meta"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  add_gh_mocks "$case_dir" 3333333333333333333333333333333333333333
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" missing-x1 https://github.com/example/repo/pull/21 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "missing-meta: fm-pr-merge should refuse"
  assert_grep 'error: task metadata is unavailable' "$case_dir/stderr" \
    "missing-meta: refusal did not explain missing meta"
  [ ! -s "$case_dir/gh.log" ] || fail "missing-meta: gh pr merge was invoked"
  assert_absent "$case_dir/state/missing-x1.check.sh" \
    "missing-meta: fm-pr-check should not arm a poll for an unknown task"
  pass "fm-pr-merge refuses before merging when task meta is missing"
}

test_malformed_url_refuses_before_merge() {
  local case_dir rc
  case_dir=$(make_case malformed-url)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4444444444444444444444444444444444444444
  : > "$case_dir/gh-axi.log"

  set +e
  # A near-miss GitLab URL: one namespace segment where a project needs at
  # least two. A well-formed merge request URL is merged now, so the refusal
  # has to be proven on a URL that genuinely does not parse.
  run_pr_merge "$case_dir" task-x1 'https://gitlab.com/example/-/merge_requests/1' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 2 "$rc" "malformed-url: fm-pr-merge should refuse a malformed merge request URL"
  assert_grep 'error: invalid PR merge request' "$case_dir/stderr" \
    "malformed-url: refusal was not fixed and non-probing"
  assert_no_grep 'pr=https://gitlab.com/example/-/merge_requests/1' "$case_dir/state/task-x1.meta" \
    "malformed-url: malformed PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "malformed-url: malformed PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "malformed-url: gh-axi pr merge was invoked for a malformed URL"
  pass "fm-pr-merge refuses malformed PR URLs before calling gh-axi"
}

test_help_prints_usage_and_exits_zero() {
  local case_dir rc flag
  case_dir=$(make_case help)
  for flag in --help -h; do
    set +e
    run_pr_merge "$case_dir" "$flag" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 0 "$rc" "help: fm-pr-merge $flag must exit 0"
    assert_grep 'fm-pr-merge.sh <task-id> <pr-url>' "$case_dir/stdout" \
      "help: $flag must print the usage line from the header on stdout"
    assert_grep 'Merge method on GitHub defaults to --squash' "$case_dir/stdout" \
      "help: $flag must print the whole header, not a truncated range"
    assert_no_grep '^#' "$case_dir/stdout" \
      "help: $flag must strip the comment markers"
    [ ! -s "$case_dir/stderr" ] || fail "help: $flag wrote to stderr: $(cat "$case_dir/stderr")"
    [ ! -s "$case_dir/gh.log" ] || fail "help: $flag invoked gh"
  done
  pass "fm-pr-merge --help and -h print the header usage and exit 0"
}

test_rejects_unsafe_url_segments_before_recording() {
  local case_dir rc
  case_dir=$(make_case unsafe-url-segment)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : > "$case_dir/gh-axi.log"

  set +e
  # shellcheck disable=SC2016  # Literal command substitution probes URL parsing safety.
  run_pr_merge "$case_dir" task-x1 'https://github.com/evil$(echo pwned)/repo/pull/7' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unsafe-url-segment: fm-pr-merge should refuse unsafe owner/repo characters"
  assert_grep 'PR URL must match https://github.com/<owner>/<repo>/pull/<number>' "$case_dir/stderr" \
    "unsafe-url-segment: refusal did not explain the expected URL shape"
  # shellcheck disable=SC2016  # Literal command substitution must not reach meta.
  assert_no_grep 'pr=https://github.com/evil$(echo pwned)/repo/pull/7' "$case_dir/state/task-x1.meta" \
    "unsafe-url-segment: unsafe PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "unsafe-url-segment: unsafe PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unsafe-url-segment: gh-axi pr merge was invoked for an unsafe URL"
  pass "fm-pr-merge refuses unsafe PR URL segments before recording state"
}

test_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/5 -- --repo wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "repo-override: fm-pr-merge should refuse repo override flags"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/5' "$case_dir/state/task-x1.meta" \
    "repo-override: PR URL was recorded before rejecting repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "repo-override: repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "repo-override: gh-axi pr merge was invoked despite repo override"
  pass "fm-pr-merge refuses repo override args before recording state"
}

# A bundled short-option cluster carries -R without ever being exactly -R, and
# both CLIs expand it one character at a time, so the guard has to read the
# whole cluster. On GitLab that redirect names an instance, not only a
# repository, so it must refuse before anything is recorded or read.
test_bundled_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case bundled-repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" abababababababababababababababababababab
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/6 -- -dR wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "bundled-repo-override: fm-pr-merge should refuse a bundled repo override"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "bundled-repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/6' "$case_dir/state/task-x1.meta" \
    "bundled-repo-override: PR URL was recorded before rejecting the bundled repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "bundled-repo-override: a bundled repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "bundled-repo-override: gh-axi pr merge was invoked despite the bundled repo override"

  case_dir=$(make_gitlab_case bundled-repo-override-gitlab)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- -yR https://other.example/g/p \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "bundled-repo-override-gitlab: fm-pr-merge should refuse a bundled instance override"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "bundled-repo-override-gitlab: refusal did not explain the repo override"
  assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "bundled-repo-override-gitlab: the URL was recorded before rejecting the bundled override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "bundled-repo-override-gitlab: a bundled override armed a merge poll"
  [ ! -s "$case_dir/glab.log" ] \
    || fail "bundled-repo-override-gitlab: glab was invoked despite the bundled override"

  # Only a cluster carrying the repository flag is refused: every other short
  # cluster is still the caller's business and still reaches the forge.
  case_dir=$(make_case bundled-non-repo-cluster)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" bcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbc
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/8 -- -d \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "bundled-non-repo-cluster: -d is branch deletion and must be refused"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "bundled-non-repo-cluster: refusal did not name --attended-override"

  case_dir=$(make_case bundled-delete-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" bcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbc
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/8 --attended-override -- -d \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "bundled-delete-attended: attended override should merge"
  assert_logged_gh_merge "$case_dir" 8 example/repo --squash -d
  pass "fm-pr-merge refuses a bundled short-option repo override and refuses -d unless attended"
}

test_explicit_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case explicit-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/22 -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "explicit-merge-method: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 22 example/repo --merge
  pass "fm-pr-merge does not add default --squash when the caller passes an explicit merge method"
}

test_method_equals_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case method-equals-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/23 -- --method=merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "method-equals-merge-method: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 23 example/repo --method=merge
  pass "fm-pr-merge respects --method=<value> as an explicit merge method"
}

test_parses_pr_url_for_gh_axi() {
  local case_dir
  case_dir=$(make_case url-parsing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/my-org/my-repo/pull/126 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "url-parsing: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 126 my-org/my-repo --squash
  pass "fm-pr-merge parses a GitHub PR URL into gh-axi number and --repo arguments"
}

test_gitlab_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-merges: a well-formed merge request URL should merge, not error"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merges: pr= was not recorded before merging"
  assert_grep "GITLAB_HOST=$MR_HOST mr view 7 -R $MR_PROJECT_URL -F json" "$case_dir/glab.log" \
    "gitlab-merges: the pre-merge state was not read from the project URL"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-merges: unexpected merge invocation: '$merge_line'"
  assert_grep "successful pipeline at head $MR_HEAD" "$case_dir/stderr" \
    "gitlab-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "gitlab-merges: a merge request reached the GitHub CLI"
  pass "fm-pr-merge merges a GitLab merge request through glab instead of refusing it"
}

test_gitlab_host_comes_from_the_url() {
  local case_dir rc host path project_url url
  host=gl.self-hosted.example
  path=deep/nested/group/project
  project_url="https://$host/$path"
  url="$project_url/-/merge_requests/31"
  case_dir=$(make_gitlab_case gitlab-host-from-url)

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-host-from-url: a self-hosted merge request should merge"
  assert_grep "GITLAB_HOST=$host mr view 31 -R $project_url -F json" "$case_dir/glab.log" \
    "gitlab-host-from-url: the read did not use the host from the URL"
  assert_grep "GITLAB_HOST=$host mr merge 31 -R $project_url" "$case_dir/glab.log" \
    "gitlab-host-from-url: the merge did not use the host from the URL"
  assert_no_grep 'gitlab.com' "$case_dir/glab.log" \
    "gitlab-host-from-url: a host was assumed instead of taken from the URL"
  assert_no_grep '<unset>' "$case_dir/glab.log" \
    "gitlab-host-from-url: glab was left to resolve the instance from its own default"
  pass "fm-pr-merge takes the GitLab instance from the URL rather than assuming one"
}

test_gitlab_imposes_no_merge_method() {
  local case_dir rc merge_line flag
  case_dir=$(make_gitlab_case gitlab-no-method)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-no-method: merge should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  for flag in --squash --rebase --merge --method; do
    case "$merge_line" in
      *"$flag"*) fail "gitlab-no-method: '$flag' was imposed on GitLab: '$merge_line'" ;;
    esac
  done
  pass "fm-pr-merge imposes no merge method on GitLab, leaving the project's own one"
}

test_gitlab_extra_args_forwarded() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-extra-args)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-extra-args: source-branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "gitlab-extra-args: refusal did not name --attended-override"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-extra-args: glab ran despite the denylist"

  case_dir=$(make_gitlab_case gitlab-extra-args-attended)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "gitlab-extra-args-attended: attended override should merge"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes --remove-source-branch" ] \
    || fail "gitlab-extra-args-attended: extra glab flags were not forwarded: '$merge_line'"
  pass "fm-pr-merge refuses GitLab source-branch deletion unless --attended-override is passed"
}

test_gitlab_merge_failure_propagates() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-merge-fails)
  : > "$case_dir/glab-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-merge-fails: a failing glab merge should not report success"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merge-fails: pr= should already be recorded even though the merge failed"
  pass "fm-pr-merge propagates a real glab merge failure without silently succeeding"
}

# Each pre-merge condition, driven one at a time, so no condition can be
# carried by another. The refusal names that condition, no merge is attempted,
# and pr= is still recorded and the poll still armed exactly as the GitHub path
# leaves them when live verification or the gh merge fails.
test_gitlab_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "detail|detail=need_rebase|detailed_merge_status is \"need_rebase\", not mergeable" \
    "conflicts|conflicts=true|has_conflicts is \"true\", not false" \
    "discussions|discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "pipeline-status|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "pipeline-sha|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "no-pipeline|pipeline=null|the head pipeline status is \"none\", not success"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_gitlab_case "gitlab-refuse-$name" "${spec%%|*}")

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $MR_URL" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the merge request"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "gitlab-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each GitLab pre-merge condition independently"
}

test_gitlab_reports_every_failing_condition() {
  local case_dir rc expected
  case_dir=$(make_gitlab_case gitlab-refuse-all \
    state=closed detail=conflict conflicts=true discussions=false \
    pipeline_status=failed "pipeline_sha=$MR_STALE_HEAD")

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-refuse-all: fm-pr-merge should refuse"
  for expected in \
    'state is "closed", not open' \
    'detailed_merge_status is "conflict", not mergeable' \
    'has_conflicts is "true", not false' \
    'blocking_discussions_resolved is "false", not true' \
    'the head pipeline status is "failed", not success' \
    "the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD"
  do
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-all: '$expected' was not reported"
  done
  pass "fm-pr-merge reports every failing GitLab condition, not only the first"
}

test_gitlab_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a GitLab task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$MR_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $MR_STALE_HEAD disagrees with the live head $MR_HEAD" \
    "$case_dir/stderr" "gitlab-stale-head: the stale recorded head was trusted silently"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *"--sha $MR_HEAD"*) : ;;
    *) fail "gitlab-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$MR_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "gitlab-stale-head: the recording step no longer drops an unresolvable GitLab head"
  pass "fm-pr-merge reports a stale recorded head and verifies the live one"
}

test_gitlab_unreadable_state_refuses() {
  local case_dir rc name
  for name in view-fails not-an-object split-value; do
    case_dir=$(make_gitlab_case "gitlab-unreadable-$name")
    case "$name" in
      view-fails) : > "$case_dir/glab-view-fails" ;;
      not-an-object) printf '[]\n' > "$case_dir/mr.json" ;;
      # A value carrying a newline splits into a line no field name matches, so
      # it must refuse rather than be truncated into a value a check accepts.
      split-value) write_mr_json "$case_dir/mr.json" 'state=opened\nnot-a-field' ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-unreadable-$name: fm-pr-merge should refuse"
    assert_grep 'could not read the GitLab merge request state before merging' \
      "$case_dir/stderr" "gitlab-unreadable-$name: refusal did not name the unreadable state"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-unreadable-$name: a merge was attempted on an unreadable state"
  done
  pass "fm-pr-merge refuses an unreadable GitLab merge request state rather than merging blind"
}

test_gitlab_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the GitLab merge request head commit before merging' \
    "$case_dir/stderr" "gitlab-invalid-head: refusal did not name the unreadable head"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a GitLab head commit it cannot validate"
}

test_gitlab_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in glab jq; do
    if [ "$tool" = glab ]; then other=jq; else other=glab; fi
    case_dir=$(make_gitlab_case "gitlab-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    # One tool absent, the other still answered by this case's own mock, so the
    # refusal names exactly one tool on a host that ships neither.
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "gitlab-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_GLAB_LOG="$case_dir/glab.log" \
    FM_TEST_GLAB_JSON="$case_dir/mr.json" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a GitLab merge request requires $tool on PATH" \
      "$case_dir/stderr" "gitlab-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "gitlab-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when glab or jq is absent"
}

# tea_merge_line <tea.log> [n]: the nth (default: last) merge invocation logged
# against a .../pulls/<n>/merge endpoint, or empty if none.
tea_merge_line() {
  grep -F '/merge' "$1" 2>/dev/null | tail -1
}

test_forgejo_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-merges: a well-formed pull request URL should merge, not error"
  assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
    "forgejo-merges: pr= was not recorded before merging"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/9" "$case_dir/tea.log" \
    "forgejo-merges: the pre-merge state was not read through the resolved login and repo slug"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO -X POST /repos/{owner}/{repo}/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-merges: unexpected merge invocation: '$merge_line'" ;;
  esac
  assert_grep "successful combined status at head $FJ_HEAD" "$case_dir/stderr" \
    "forgejo-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "forgejo-merges: a pull request reached the GitHub CLI"
  pass "fm-pr-merge merges a Forgejo pull request through tea api instead of refusing it"
}

test_forgejo_login_resolves_from_the_host() {
  local case_dir rc host url
  host=git.self-hosted.example
  url="https://$host/$FJ_OWNER/$FJ_REPO/pulls/12"
  case_dir=$(make_forgejo_case forgejo-login-from-host)
  write_tea_logins_json "$case_dir/tea-logins.json" \
    other "https://unrelated.example" "$FJ_LOGIN" "https://$host:3000"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-login-from-host: the matching login (port stripped) should be resolved and merge"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/12" "$case_dir/tea.log" \
    "forgejo-login-from-host: the login was not resolved from the URL's host"
  assert_no_grep 'other' "$case_dir/tea.log" \
    "forgejo-login-from-host: an unrelated login name leaked into a tea invocation"
  pass "fm-pr-merge resolves the tea login by matching the PR's host against every registered login"
}

test_forgejo_refuses_when_login_is_ambiguous() {
  local case_dir rc name
  for name in none two; do
    case_dir=$(make_forgejo_case "forgejo-login-$name")
    case "$name" in
      none) write_tea_logins_json "$case_dir/tea-logins.json" unrelated "https://elsewhere.example" ;;
      two) write_tea_logins_json "$case_dir/tea-logins.json" a "https://$FJ_HOST" b "https://$FJ_HOST" ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-login-$name: fm-pr-merge should refuse"
    assert_grep "requires exactly one 'tea login' registered for that host" "$case_dir/stderr" \
      "forgejo-login-$name: refusal did not name the login requirement"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-login-$name: a PR reference was recorded despite the ambiguous login"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-login-$name: a merge was attempted with an unresolved login"
  done
  pass "fm-pr-merge refuses when zero or more than one tea login matches the pull request's host"
}

test_forgejo_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "mergeable|mergeable=false|mergeable is \"false\", not true" \
    "draft|draft=true|the pull request is a draft"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_forgejo_case "forgejo-refuse-$name" "${spec%%|*}")

    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $FJ_URL" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the pull request"
    assert_grep "$expected" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the failing condition"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "forgejo-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each Forgejo pre-merge condition independently"
}

test_forgejo_unconfigured_ci_refuses_as_none() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-ci-none)
  write_forgejo_status_json "$case_dir/tea-status.json" total_count=0

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-ci-none: an open, mergeable PR with no configured CI should still refuse"
  assert_grep 'the combined commit status is "none", not success' "$case_dir/stderr" \
    "forgejo-ci-none: an absent combined status was not reported as none"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-ci-none: a merge was attempted with no configured CI"
  pass "fm-pr-merge treats an unconfigured Forgejo combined status as none, refusing rather than skipping the check"
}

# The combined status endpoint computes its state from one page of contexts,
# so a failing context on a later page must still refuse the merge, and a
# head whose every page is green must still merge.
test_forgejo_combined_status_reads_every_page() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-status-page2-red)
  write_forgejo_status_json "$case_dir/tea-status-page2.json" state=failure

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-status-page2-red: a failing context on page 2 should refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "forgejo-status-page2-red: the later page's failure was not reported"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-status-page2-red: a merge was attempted past a failing later page"

  case_dir=$(make_forgejo_case forgejo-status-page2-green)
  write_forgejo_status_json "$case_dir/tea-status-page2.json"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-status-page2-green: every green page should merge"
  assert_grep 'page=2' "$case_dir/tea.log" \
    "forgejo-status-page2-green: the second status page was never read"
  pass "fm-pr-merge reads every Forgejo combined-status page before merging"
}

test_forgejo_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a Forgejo task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$FJ_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $FJ_STALE_HEAD disagrees with the live head $FJ_HEAD" \
    "$case_dir/stderr" "forgejo-stale-head: the stale recorded head was trusted silently"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$FJ_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "forgejo-stale-head: the recording step no longer drops an unresolvable Forgejo head"
  pass "fm-pr-merge reports a stale recorded head and binds the merge to the live one instead"
}

test_forgejo_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the Forgejo pull request head commit before merging' \
    "$case_dir/stderr" "forgejo-invalid-head: refusal did not name the unreadable head"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a Forgejo head commit it cannot validate"
}

test_forgejo_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in tea jq; do
    if [ "$tool" = tea ]; then other=jq; else other=tea; fi
    case_dir=$(make_forgejo_case "forgejo-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "forgejo-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_TEA_LOG="$case_dir/tea.log" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a Forgejo pull request requires $tool on PATH" \
      "$case_dir/stderr" "forgejo-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "forgejo-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when tea or jq is absent"
}

# The single most consequential finding in docs/forgejo-tea-integration.md:
# "tea api" reports an HTTP-level failure (a head-out-of-date rejection
# included) with exit status 0, verified against a real instance. A rejected
# merge here must therefore be caught only by the follow-up confirm read, not
# by trusting this mock's own (successful) exit status.
test_forgejo_rejected_merge_is_never_trusted_by_exit_status() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-rejected-merge)
  : > "$case_dir/tea-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-rejected-merge: a rejected merge must fail even though tea api itself exits 0"
  assert_grep "Forgejo did not confirm $FJ_URL as merged" "$case_dir/stderr" \
    "forgejo-rejected-merge: refusal did not report the unconfirmed merge"
  assert_grep '"message":"merge failed"' "$case_dir/stderr" \
    "forgejo-rejected-merge: the forge's own rejection body was not quoted"
  [ ! -e "$case_dir/tea-merged" ] || fail "forgejo-rejected-merge: the mock recorded a landed merge"
  pass "fm-pr-merge never trusts tea api's exit status alone; a rejected merge is caught by the confirm read"
}

test_forgejo_transient_confirm_read_failure_still_persists_authority() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-confirm-retry)
  printf '2\n' > "$case_dir/tea-post-merge-view-failures"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-confirm-retry: a landed merge must not fail on a transient read-back failure"
  [ -e "$case_dir/tea-merged" ] || fail "forgejo-confirm-retry: the mock did not record the merge"
  [ "$(cat "$case_dir/tea-post-merge-view-failures")" = 0 ] \
    || fail "forgejo-confirm-retry: the confirmation read was not retried"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "forgejo-confirm-retry: the merge authority was not persisted: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  if grep -q "did not confirm" "$case_dir/stderr"; then
    fail "forgejo-confirm-retry: a landed merge was reported as unconfirmed"
  fi
  pass "fm-pr-merge retries a failed Forgejo confirmation read and persists the merge authority"
}

test_forgejo_merge_method_and_extra_args() {
  local case_dir rc merge_line style variant

  # With no method named, the repository's own default_merge_style decides,
  # whichever style it is.
  for style in squash rebase merge; do
    case_dir=$(make_forgejo_case "forgejo-default-method-$style")
    printf '{"default_merge_style":"%s"}\n' "$style" > "$case_dir/tea-repo.json"
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" \
      || fail "forgejo-default-method-$style: an unqualified merge should succeed: $(cat "$case_dir/stderr")"
    [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = "$style" ] \
      || fail "forgejo-default-method-$style: the unqualified merge did not use the repository's default style"
  done

  # A named method wins without the repository read deciding anything.
  case_dir=$(make_forgejo_case forgejo-named-beats-default)
  printf '{"default_merge_style":"rebase"}\n' > "$case_dir/tea-repo.json"
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-named-beats-default: --merge should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = merge ] \
    || fail "forgejo-named-beats-default: a named method was overridden by the repository default"

  # An unreadable or unrecognized default refuses before any merge.
  for variant in unreadable unknown missing; do
    case_dir=$(make_forgejo_case "forgejo-default-$variant")
    case "$variant" in
      unreadable) : > "$case_dir/tea-repo-fails" ;;
      unknown) printf '{"default_merge_style":"manually-merged"}\n' > "$case_dir/tea-repo.json" ;;
      missing) printf '{"message":"not found"}\n' > "$case_dir/tea-repo.json" ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "forgejo-default-$variant: a merge with no readable default style must be refused"
    assert_grep "the repository's default merge style could not be read" "$case_dir/stderr" \
      "forgejo-default-$variant: refusal did not name the unreadable default style"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-default-$variant: a merge was attempted without a readable default style"
  done

  case_dir=$(make_forgejo_case forgejo-squash-method)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-squash-method: --squash should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = squash ] \
    || fail "forgejo-squash-method: --squash did not select Do=squash"

  case_dir=$(make_forgejo_case forgejo-unsupported-arg)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --admin-something-unrecognized \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-unsupported-arg: an unrecognized extra argument must be refused"
  assert_grep 'extra merge arguments are not yet supported for Forgejo merges' "$case_dir/stderr" \
    "forgejo-unsupported-arg: refusal did not name the unsupported-argument reason"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-unsupported-arg: a merge was attempted despite the unsupported argument"

  pass "fm-pr-merge maps --squash/--rebase to Forgejo's Do field, defaults to the repository's default merge style, and refuses any other extra argument"
}

test_gitlab_head_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-head-override)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --sha "$MR_STALE_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-head-override: fm-pr-merge should refuse a caller head override"
  assert_grep 'extra merge arguments must not override the head commit' "$case_dir/stderr" \
    "gitlab-head-override: refusal did not explain the head override"
  assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-head-override: the URL was recorded before rejecting the head override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "gitlab-head-override: a head override armed a merge poll"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-head-override: glab was invoked despite the head override"
  pass "fm-pr-merge refuses a GitLab head override before recording state"
}

test_github_still_forwards_sha_arg() {
  local case_dir rc
  case_dir=$(make_case github-sha-arg)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" dddddddddddddddddddddddddddddddddddddddd
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/44 -- --sha abc123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-sha-arg: a caller --sha must be refused on GitHub too"
  assert_grep 'extra merge arguments must not override the head commit' "$case_dir/stderr" \
    "github-sha-arg: refusal did not name the head override"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-sha-arg: gh pr merge ran despite the head override"
  pass "fm-pr-merge refuses a caller --sha on GitHub because the head comes from the live read"
}

# --expected-head is optional. These cases pin the caller-supplied commit on
# every forge the script merges, and they refuse when that commit is not the
# one the forge write would bind.
test_expected_head_matching_reaches_each_forge() {
  local case_dir rc merge_line old long
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  long=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  [ "${#old}" -eq 40 ] || fail "expected-head-match: fixture sha is not 40 characters"
  [ "${#long}" -eq 64 ] || fail "expected-head-match: fixture sha is not 64 characters"

  case_dir=$(make_case expected-head-gh-match)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/201 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match: a matching head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 201 example/repo --squash
  assert_grep "green at head $old" "$case_dir/stderr" \
    "expected-head-gh-match: the verified line did not name the supplied head"

  case_dir=$(make_case expected-head-gh-match-64)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$long"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/202 \
    --expected-head "$long" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match-64: a 64-character head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 202 example/repo --squash

  case_dir=$(make_gitlab_case expected-head-gl-match)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gl-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-match: the forge was not bound to the supplied head: '$merge_line'"

  case_dir=$(make_forgejo_case expected-head-fj-match)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-fj-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-match: the forge was not bound to the supplied head: '$merge_line'" ;;
  esac
  pass "fm-pr-merge sends a matching --expected-head to each forge"
}

test_expected_head_mismatch_refuses_before_merge() {
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-before)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$new"
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/203 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-before: a replaced head must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-before: the refusal did not name both heads"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-before: gh pr merge ran after the live head moved"

  case_dir=$(make_gitlab_case expected-head-gl-before \
    head="$MR_STALE_HEAD" pipeline_sha="$MR_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-before: a replaced head must refuse"
  assert_grep "the live head is \"$MR_STALE_HEAD\", not the expected head $MR_HEAD" \
    "$case_dir/stderr" "expected-head-gl-before: the refusal did not name both heads"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-gl-before: glab mr merge ran after the live head moved"

  case_dir=$(make_forgejo_case expected-head-fj-before head="$FJ_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-before: a replaced head must refuse"
  assert_grep "the live head is \"$FJ_STALE_HEAD\", not the expected head $FJ_HEAD" \
    "$case_dir/stderr" "expected-head-fj-before: the refusal did not name both heads"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-before: a Forgejo merge ran after the live head moved"
  pass "fm-pr-merge refuses before any merge write when the live head differs from --expected-head"
}

# A climb's merge expects the commit its scorer last accepted
# (bin/fm-climb-lib.sh "ENDINGS"), and waits for its run to finish.
test_climb_merge_pins_the_scored_head() {
  local case_dir rc scored other
  scored=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  other=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case climb-unfinished)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$scored"
  printf 'climb=1\noutcome=running\ndeliver_rev=%s\n' "$scored" > "$case_dir/state/task-x1.session-runner"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/211 > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "climb-unfinished: a climb whose fixes are not yet scored must refuse"
  assert_grep 'is a climb whose latest version has not been scored and delivered' "$case_dir/stderr" \
    "climb-unfinished: the refusal did not say why"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "climb-unfinished: gh pr merge ran"

  case_dir=$(make_case climb-moved)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$other"
  printf 'climb=1\noutcome=finished\ndeliver_rev=%s\n' "$scored" > "$case_dir/state/task-x1.session-runner"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/212 > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "climb-moved: a head other than the scored commit must refuse"
  assert_grep "the live head is \"$other\", not the expected head $scored" "$case_dir/stderr" \
    "climb-moved: the refusal did not name both heads"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "climb-moved: gh pr merge ran"

  case_dir=$(make_case climb-scored)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$scored"
  printf 'climb=1\noutcome=finished\ndeliver_rev=%s\n' "$scored" > "$case_dir/state/task-x1.session-runner"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/213 > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "climb-scored: the scored head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 213 example/repo --squash
  pass "fm-pr-merge lands a climb only at the commit its scorer accepted, once its run has finished"
}

# The fix check of review round two's critical fixes (bin/fm-fix-check-lib.sh),
# driven through the real review and fix-check commands of
# bin/fm-session-runner.sh with a stand-in reviewer (pi) and Bridge command,
# then the real merge gate.
# fix_case <name> <run|conversation|scoped|legacy> [answer...]: a task whose build is done,
# whose review round one is behind it, and whose round two has one critical
# finding and one partly done fix; each answer is what the reviewer says to
# one fix check, in order.
fix_case() {
  local name=$1 kind=$2 case_dir n=0 a
  shift 2
  case "$kind" in
    scoped|legacy) case_dir=$(make_case "$name" "$TMP_ROOT/notes-base" "$kind") ;;
    *) case_dir=$(make_case "$name") ;;
  esac || fail "make fix fixture $name"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/answers"
  for a in "$@"; do n=$((n + 1)); printf '%s\n' "$a" > "$case_dir/answers/$n"; done
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$case_dir/wt" "project=$case_dir/project" "kind=ship" "mode=direct-PR" \
    "branch=main" "harness=claude" "model=claude-opus-5-5" "spec=acme/widgets#77" \
    "pr=https://github.com/example/repo/pull/301"
  {
    printf '# Task\nSpec: https://github.com/acme/widgets/issues/77\n\n'
    printf 'This is a spec build: keep its notes and sessions as this section says.\n'
  } > "$case_dir/home/data/task-x1/launch-brief.md"
  case "$kind" in
    scoped|legacy) cp "$case_dir/home/data/task-x1/brief.md" "$case_dir/home/data/task-x1/launch-brief.md" ;;
  esac
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"pi","model":"openai-codex/gpt-6.2-sol","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}' \
    > "$case_dir/home/config/crew-dispatch.json"
  printf 'board=%s\nalert-project=Firstmate\n' "$case_dir/fakebin/board" > "$case_dir/home/config/builder-skills"
  cat > "$case_dir/fakebin/board" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CASE/board.log"
SH
  cat > "$case_dir/fakebin/pi" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$FM_TEST_CASE/answers.n" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$n" > "$FM_TEST_CASE/answers.n"
# The review links as they stand when the checker starts.
[ ! -f "${FM_DATA_OVERRIDE:-}/review-links.jsonl" ] || cp "$FM_DATA_OVERRIDE/review-links.jsonl" "$FM_TEST_CASE/links.$n"
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$FM_TEST_CASE/prompt.$n" ;; esac; done
printf '%s\n' "$*" > "$FM_TEST_CASE/reviewer-args.$n"
if [ -e "$FM_TEST_CASE/answers/$n.hold" ]; then
  touch "$FM_TEST_CASE/answers/$n.ready"
  for ((i=0; i<500; i++)); do
    [ ! -e "$FM_TEST_CASE/answers/$n.hold" ] && break
    sleep 0.05
  done
fi
cat "$FM_TEST_CASE/answers/$n" || exit
if [ -f "$FM_TEST_CASE/answers/$n.exit" ]; then
  exit "$(cat "$FM_TEST_CASE/answers/$n.exit")"
fi
SH
  chmod +x "$case_dir/fakebin/board" "$case_dir/fakebin/pi"
  printf 'done [at=1]: PR https://github.com/example/repo/pull/301\n' > "$case_dir/state/task-x1.status"
  printf '# Review round 1 of task-x1\n' > "$case_dir/home/data/task-x1/review-1.md"
  if [ "$kind" = run ]; then
    printf 'session=4\nopen=0\noutcome=finished\nphase=review\nround=1\nround_mark=0\nplanned=0\n' \
      > "$case_dir/state/task-x1.session-runner"
  fi
  if [ -n "${FIX_FINDINGS:-}" ]; then
    printf '%s\n' "$FIX_FINDINGS" > "$case_dir/findings.md"
  else
    printf '%s\n' '- critical: resume can double-count a piece' '- partial: R1.1 the retry test is still missing' > "$case_dir/findings.md"
  fi
  [ "${FIX_NO_REVIEWER:-0}" != 1 ] || mv "$case_dir/fakebin/pi" "$case_dir/fakebin/pi.off"
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" > "$case_dir/review.out" 2>&1 \
    || fail "$name: round two was not taken: $(cat "$case_dir/review.out")"
  printf '%s\n' "$case_dir"
}

# review_link_case <name>: a case whose task-x1 is the ship task on the pull
# request's branch fm/task-x1 of example/repo, built on claude, with its pull
# request recorded and done.
review_link_case() {
  local case_dir
  case_dir=$(make_case "$1") || fail "make review-link fixture $1"
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'fm/task-x1\n' > "$case_dir/github-head-branch"
  git init -q "$case_dir/project"
  git -C "$case_dir/project" remote add origin https://github.com/example/repo.git
  printf '%s\n' branch=fm/task-x1 harness=claude model=claude-opus-5-5 pr=https://github.com/example/repo/pull/301 \
    >> "$case_dir/state/task-x1.meta"
  printf 'done [at=1]: PR https://github.com/example/repo/pull/301\n' > "$case_dir/state/task-x1.status"
  printf '%s\n' "$case_dir"
}

# review_link_line <case_dir> <attempt> <link> <head|-> <pr> [<candidate>]:
# one review's link line as bin/fm-spawn.sh writes it.
review_link_line() {
  jq -cn --arg a "$2" --arg link "$3" --arg head "$4" --arg pr "$5" --arg c "${6:-}" '
    {v: 1, at: 1, attempt: $a, kind: "review", reviewer: {task: ($a | sub("@.*"; "")), harness: "pi", model: "gpt-6.2"},
     builder: (if $c == "" then null else $c end), candidates: (if $c == "" then [] else [$c] end), spec: null, pr: $pr,
     head: (if $head == "-" then null else $head end), round: null, link: $link, why: "the forge could not be read",
     instructed: ($head != "-")}' \
    >> "$1/home/data/review-links.jsonl"
}

test_review_links_gate_the_merge() {
  local case_dir head rc out pr=https://github.com/example/repo/pull/301
  # The missing-linkage replay: a review of this pull request that was never
  # linked, its head unknown, and an unproven review of another build.
  case_dir=$(review_link_case review-link-missing)
  review_link_line "$case_dir" rev-1@s1 missing - "$pr"
  review_link_line "$case_dir" rev-9@s1 ambiguous - https://github.com/example/repo/pull/999 task-z9
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "a review never linked refuses the merge"
  assert_grep 'review rev-1@s1 by rev-1: link missing' "$case_dir/merge.err" "the refusal names the review"
  assert_no_grep 'rev-9' "$case_dir/merge.err" "another build's review is not this build's problem"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "gh pr merge ran for an unlinked review"
  { grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" && grep -qx 'state=error' "$case_dir/state/task-x1.fix-check"; } \
    || fail "the hold is not written the way the version before reads it"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "it stays refused: its head can never be recovered"

  # A review whose head is known is re-proved once its build is found, and
  # then waits for its findings; another build's unproven review stays apart.
  case_dir=$(review_link_case review-link-recover)
  head=$(cat "$case_dir/github-head")
  review_link_line "$case_dir" rev-1@s1 missing "$head" "$pr"
  review_link_line "$case_dir" rev-9@s1 ambiguous - https://github.com/example/repo/pull/999 task-z9
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "a proven review with no findings handed over refuses the merge"
  assert_grep 'its findings of round 1 were never handed over' "$case_dir/merge.err" "the refusal says what is missing"
  assert_equals '["relinked","task-x1","proven"]' \
    "$(jq -c 'select(.event == "relinked") | [.event, .builder, .link]' "$case_dir/home/data/review-links.jsonl")" "the unique match is recorded"
  printf 'No findings.\n' > "$case_dir/findings.md"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" 2>&1) || fail "the clean round was not handed over: $out"
  assert_equals "[\"findings\",1,0,\"$head\"]" \
    "$(jq -c 'select(.event == "findings") | [.event, .round, .to_fix, .head]' "$case_dir/home/data/review-links.jsonl")" \
    "the findings are recorded against the review"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 2>&1) && fail "the same review was handed over twice"
  assert_contains "$out" 'were already handed over' "a second handover of one review is refused"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "the merge goes ahead once the review is linked and handed over: $(cat "$case_dir/merge.err")"
  assert_no_grep '^proof_hold=.' "$case_dir/state/task-x1.fix-check" "the hold is lifted"
  assert_no_grep '^required=1' "$case_dir/state/task-x1.fix-check" "and the record asks for no fix check again"
  pass "a review not proven linked, or whose findings were never handed over, blocks only its own build's merge"
}

# review_link_json <case_dir> <kind> <attempt> <link> <head|-> <pr> <builder|-> <candidate>...:
# one link line, for the cases review_link_line cannot write.
review_link_json() {
  local case_dir=$1 kind=$2 a=$3 link=$4 head=$5 pr=$6 b=$7
  shift 7
  jq -cn --arg kind "$kind" --arg a "$a" --arg link "$link" --arg head "$head" --arg pr "$pr" --arg b "$b" \
    --argjson c "$(printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
    {v: 1, at: 1, attempt: $a, kind: $kind, reviewer: {task: (if $kind == "review" then ($a | sub("@.*"; "")) else null end), harness: "pi", model: "gpt-6.2"},
     builder: (if $b == "-" then null else $b end), candidates: $c, spec: null, pr: $pr,
     head: (if $head == "-" then null else $head end), round: null, link: $link, why: "planted",
     instructed: ($head != "-" and (env.FM_TEST_UNINSTRUCTED // "") == "")}' \
    >> "$case_dir/home/data/review-links.jsonl"
}

# other_task <case_dir> <task> <branch> [pr-number]: one more ship task of the
# case's home on that branch of example/repo.
other_task() {
  fm_write_meta "$1/state/$2.meta" "window=fm-$2" "worktree=$1/wt" "project=$1/project" kind=ship mode=no-mistakes \
    "branch=$3" harness=claude model=claude-opus-5-5 ${4:+"pr=https://github.com/example/repo/pull/$4"}
}

# Missing or ambiguous evidence: each kind blocks only the builds it names,
# visibly, and reaches the architect once; recovery takes only a unique match
# tied to the head the reviewer was given; an unrelated pull request in the
# same home merges meanwhile.
test_unproven_links_block_only_their_build() {
  local case_dir head side rc pr=https://github.com/example/repo/pull/301 variant
  for variant in review-ambiguous review-hint-ambiguous review-uninstructed review-untied review-unknown-head fix-check-missing fix-check-ambiguous findings-missing; do
    case_dir=$(review_link_case "unproven-$variant")
    head=$(cat "$case_dir/github-head")
    printf 'board=%s\n' "$case_dir/fakebin/board" > "$case_dir/home/config/builder-skills"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/board.log"\n' "$case_dir" > "$case_dir/fakebin/board"
    chmod +x "$case_dir/fakebin/board"
    other_task "$case_dir" task-x3 fm/task-x3 302
    case "$variant" in
      review-ambiguous)
        # Two builds on the pull request's branch, the head known: still two.
        other_task "$case_dir" task-x2 fm/task-x1
        review_link_json "$case_dir" review rev-1@s1 ambiguous "$head" "$pr" - task-x1 task-x2 ;;
      review-hint-ambiguous)
        # The brief named task-x1, but two builds are on the branch: a named
        # task never settles it.
        other_task "$case_dir" task-x2 fm/task-x1
        review_link_json "$case_dir" review rev-1@s1 missing "$head" "$pr" task-x1 task-x1 ;;
      review-uninstructed)
        # The pull request's own head, but the reviewer was never told to read it.
        FM_TEST_UNINSTRUCTED=1 review_link_json "$case_dir" review rev-1@s1 missing "$head" "$pr" task-x1 task-x1 ;;
      review-untied)
        # One build on the branch, but the head the reviewer was given is not
        # one the pull request holds.
        side=$(git -C "$case_dir/wt" commit-tree -m side "$(git -C "$case_dir/wt" rev-parse 'HEAD^{tree}')")
        review_link_json "$case_dir" review rev-1@s1 missing "$side" "$pr" task-x1 task-x1 ;;
      review-unknown-head)
        review_link_json "$case_dir" review rev-1@s1 missing 2222222222222222222222222222222222222222 "$pr" task-x1 task-x1 ;;
      fix-check-missing)
        review_link_json "$case_dir" fix-check task-x1:fix-check:1 missing - "$pr" task-x1 task-x1 ;;
      fix-check-ambiguous)
        other_task "$case_dir" task-x2 fm/task-x1
        review_link_json "$case_dir" fix-check task-x1:fix-check:1 ambiguous "$head" "$pr" - task-x1 task-x2 ;;
      findings-missing)
        review_link_json "$case_dir" review rev-1@s1 proven "$head" "$pr" task-x1 task-x1 ;;
    esac
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$variant: the affected pull request is refused"
    assert_no_grep "pr merge 301 " "$case_dir/gh.log" "$variant: gh pr merge ran for the affected pull request"
    case "$variant" in
      review-ambiguous) assert_grep 'review rev-1@s1 by rev-1: link ambiguous' "$case_dir/merge.err" "$variant: the refusal names it" ;;
      review-hint-ambiguous|review-uninstructed|review-untied|review-unknown-head) assert_grep 'review rev-1@s1 by rev-1: link missing' "$case_dir/merge.err" "$variant: the refusal names it" ;;
      fix-check-missing) assert_grep 'fix-check task-x1:fix-check:1 by pi/gpt-6.2: link missing' "$case_dir/merge.err" "$variant: the refusal names it" ;;
      fix-check-ambiguous) assert_grep 'fix-check task-x1:fix-check:1 by pi/gpt-6.2: link ambiguous' "$case_dir/merge.err" "$variant: the refusal names it" ;;
      findings-missing) assert_grep 'were never handed over (bin/fm-session-runner.sh review task-x1' "$case_dir/merge.err" "$variant: the refusal names it" ;;
    esac
    assert_equals 0 "$(jq -sc '[.[] | select(.event == "relinked")] | length' "$case_dir/home/data/review-links.jsonl")" "$variant: nothing is recovered"
    { grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" && grep -qx 'state=error' "$case_dir/state/task-x1.fix-check"; } \
      || fail "$variant: the hold is not written the way the version before reads it"
    # The architect is told, once.
    assert_equals 1 "$(grep -c . "$case_dir/board.log")" "$variant: one note to the architect"
    if [ "$variant" = findings-missing ]; then
      assert_contains "$(cat "$case_dir/board.log")" 'tell --to architect-repo The review rev-1@s1 of task-x1 was never handed over' "$variant: the note says what is missing"
      assert_contains "$(cat "$case_dir/board.log")" '--id reviewfindings-rev-1-s1' "$variant: under its own id"
    else
      assert_contains "$(cat "$case_dir/board.log")" 'could not be linked to the build it judges' "$variant: the note says what is missing"
      assert_contains "$(cat "$case_dir/board.log")" '--id reviewlink-' "$variant: under its own id"
    fi
    assert_equals 1 "$(jq -sc '[.[] | select(.event == "told" and .sent == 1)] | length' "$case_dir/home/data/review-links.jsonl")" "$variant: the delivery is recorded"
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$variant: it stays refused"
    assert_equals 1 "$(grep -c . "$case_dir/board.log")" "$variant: a second refusal tells nobody again"
    # The unrelated build in the same home merges meanwhile.
    set +e
    run_pr_merge "$case_dir" task-x3 https://github.com/example/repo/pull/302 > "$case_dir/x3.out" 2> "$case_dir/x3.err"
    rc=$?
    set -e
    expect_code 0 "$rc" "$variant: an unrelated pull request still merges: $(cat "$case_dir/x3.err")"
    assert_logged_gh_merge "$case_dir" 302 example/repo --squash
    assert_absent "$case_dir/state/task-x3.fix-check" "$variant: the unrelated build is not held"
  done
  # A note to the architect that could not be delivered is sent again at the
  # next refusal, and the refusal says which notes have not arrived.
  case_dir=$(review_link_case unproven-told-later)
  printf 'board=%s\n' "$case_dir/fakebin/board" > "$case_dir/home/config/builder-skills"
  printf '#!/usr/bin/env bash\n[ ! -e "%s/board.fail" ] || exit 3\nprintf "%%s\\n" "$*" >> "%s/board.log"\n' "$case_dir" "$case_dir" > "$case_dir/fakebin/board"
  chmod +x "$case_dir/fakebin/board"
  touch "$case_dir/board.fail"
  review_link_json "$case_dir" review rev-1@s1 missing 2222222222222222222222222222222222222222 "$pr" task-x1 task-x1
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'told-later: the build is refused'
  assert_grep 'the note to its architect is not yet delivered; the next merge check sends it again' "$case_dir/merge.err" 'told-later: the refusal says the note has not arrived'
  assert_absent "$case_dir/board.log" 'told-later: nothing was delivered'
  rm -f "$case_dir/board.fail"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'told-later: it stays refused'
  assert_equals 1 "$(grep -c 'could not be linked to the build it judges' "$case_dir/board.log")" 'told-later: the note is delivered on the next refusal'
  assert_grep '(its architect is told)' "$case_dir/merge.err" 'told-later: and the refusal says so'
  assert_equals 1 "$(grep -c 'check: review-link rev-1@s1' "$case_dir/state/.wake-queue")" 'told-later: firstmate was woken once'
  fix_merge "$case_dir" 301
  assert_equals 1 "$(grep -c 'could not be linked to the build it judges' "$case_dir/board.log")" 'told-later: a delivered note is not sent again'
  pass "missing, ambiguous or untied review and fix-check links block only their build, reach the architect once, retrying an undelivered note, and leave unrelated merges moving"
}

# A review counts only for the pull request it judged, by a reviewer distinct
# on every profile it ran on, and a clean last round only for the head it
# read; a launch that failed blocks nothing; a review from before links
# blocks until firstmate hands it over.
test_review_counts_only_for_its_build_head_and_reviewer() {
  local case_dir head rc out pr=https://github.com/example/repo/pull/301 variant base0
  for variant in other-pr profile clean-moved clean-merged clean-other-merge clean-edited-merge clean-merge-drops-reviewed clean-head clean-no-head launch-failed legacy legacy-unwritable legacy-failed-launch; do
    case_dir=$(review_link_case "review-counts-$variant")
    head=$(cat "$case_dir/github-head")
    base0=
    printf 'No findings.\n' > "$case_dir/findings.md"
    case "$variant" in
      other-pr)
        review_round_line "$case_dir" rev-1@s1 1
        jq -c '.pr = "https://github.com/example/repo/pull/999"' "$case_dir/home/data/review-links.jsonl" > "$case_dir/links.tmp"
        mv "$case_dir/links.tmp" "$case_dir/home/data/review-links.jsonl"
        fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
        fix_merge "$case_dir" 301
        expect_code 1 "$rc" "$variant: a review of another pull request does not count"
        assert_grep 'it judged https://github.com/example/repo/pull/999, not this pull request' "$case_dir/merge.err" "$variant: the refusal says why" ;;
      profile)
        # Relaunched on the build's own maker.
        review_round_line "$case_dir" rev-1@s1 1
        printf '%s\n' '{"v":1,"at":2,"attempt":"rev-1@s1","event":"profile","harness":"claude","model":"claude-sonnet-5-5"}' >> "$case_dir/home/data/review-links.jsonl"
        fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
        fix_merge "$case_dir" 301
        expect_code 1 "$rc" "$variant: a reviewer relaunched on the build's maker does not count"
        assert_grep 'its reviewer is not distinct from the build: the reviewer runs claude-sonnet-5-5, from anthropic' "$case_dir/merge.err" "$variant: the refusal says why" ;;
      clean-moved|clean-merged|clean-other-merge|clean-edited-merge|clean-merge-drops-reviewed)
        if [ "$variant" = clean-merge-drops-reviewed ]; then
          # The build's reviewed change, on top of the base the merge will meet.
          base0=$head
          printf 'the reviewed change\n' > "$case_dir/wt/reviewed.txt"
          git -C "$case_dir/wt" add reviewed.txt
          git -C "$case_dir/wt" commit -q -m 'the reviewed change'
          head=$(git -C "$case_dir/wt" rev-parse HEAD)
          add_gh_mocks "$case_dir" "$head"
        fi
        review_round_line "$case_dir" rev-1@s1 1
        fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
        if [ "$variant" = clean-moved ]; then
          printf 'more\n' > "$case_dir/wt/more.txt"
          git -C "$case_dir/wt" add more.txt
          git -C "$case_dir/wt" commit -q -m 'a change after the clean round'
        else
          # Only the base branch merged in after the clean round; or another
          # branch, never on the base; or the base, with an edit of the merge's own.
          git -C "$case_dir/wt" checkout -q -b side "${base0:-$head}"
          printf 'from the base\n' > "$case_dir/wt/base.txt"
          git -C "$case_dir/wt" add base.txt
          git -C "$case_dir/wt" commit -q -m 'on the base branch'
          [ "$variant" = clean-other-merge ] || git -C "$case_dir/wt" update-ref refs/remotes/origin/main HEAD
          git -C "$case_dir/wt" checkout -q -
          if [ "$variant" = clean-merge-drops-reviewed ]; then
            # The merge keeps the merge base's version of the reviewed file (it
            # never had it), so every file of the result matches one parent and
            # `git diff-tree --cc` is empty, yet the reviewed change is gone.
            git -C "$case_dir/wt" merge -q --no-ff --no-commit side >/dev/null 2>&1
            git -C "$case_dir/wt" rm -q reviewed.txt
            git -C "$case_dir/wt" commit -q --no-edit
            [ -z "$(git -C "$case_dir/wt" diff-tree --cc --no-commit-id -p HEAD)" ] || fail "$variant: the fixture's merge shows a combined diff"
          elif [ "$variant" = clean-edited-merge ]; then
            git -C "$case_dir/wt" merge -q --no-ff --no-commit side >/dev/null 2>&1
            printf 'slipped in\n' > "$case_dir/wt/more.txt"
            git -C "$case_dir/wt" add more.txt
            git -C "$case_dir/wt" commit -q --no-edit
          else
            git -C "$case_dir/wt" merge -q --no-ff --no-edit side
          fi
        fi
        add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
        fix_merge "$case_dir" 301
        if [ "$variant" != clean-merged ]; then
          expect_code 1 "$rc" "$variant: a change after a clean last round is not reviewed"
          assert_grep "was clean at $head, but the pull request is at" "$case_dir/merge.err" "$variant: the refusal names both heads"
        else
          expect_code 0 "$rc" "$variant: a merge of the base branch alone after a clean round goes ahead: $(cat "$case_dir/merge.err")"
        fi ;;
      clean-head|clean-no-head)
        # A clean last round at the pull request's own head merges; the same
        # round with no head it read recorded is Blocked (one fact differs).
        review_round_line "$case_dir" rev-1@s1 1
        if [ "$variant" = clean-no-head ]; then
          jq -c '.head = null' "$case_dir/home/data/review-links.jsonl" > "$case_dir/links.tmp"
          mv "$case_dir/links.tmp" "$case_dir/home/data/review-links.jsonl"
        fi
        fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
        fix_merge "$case_dir" 301
        if [ "$variant" = clean-head ]; then
          expect_code 0 "$rc" "$variant: a clean round at the head merges: $(cat "$case_dir/merge.err")"
        else
          expect_code 1 "$rc" "$variant: a clean round with no reviewed head is Blocked"
          assert_grep 'was clean, but no head it read is recorded' "$case_dir/merge.err" "$variant: the refusal says why"
        fi ;;
      launch-failed)
        # A launch that failed, linked missing, reviewed nothing; the retried
        # review is proven and handed over.
        review_link_line "$case_dir" rev-1@s0 missing - "$pr"
        printf '%s\n' '{"v":1,"at":2,"attempt":"rev-1@s0","event":"launch-failed","status":1}' >> "$case_dir/home/data/review-links.jsonl"
        review_round_line "$case_dir" rev-1@s1 1
        fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
        fix_merge "$case_dir" 301
        expect_code 0 "$rc" "$variant: a failed launch blocks nothing: $(cat "$case_dir/merge.err")" ;;
      legacy)
        # A review worker launched before links: its task record names the build.
        fm_write_meta "$case_dir/state/rev-old.meta" window=fm-rev-old "worktree=$case_dir/wt" kind=scout harness=pi model=gpt-6.2 \
          "review_of=task-x1" "review_of_task=task-x1"
        fix_merge "$case_dir" 301
        expect_code 1 "$rc" "$variant: a review from before links blocks the merge"
        assert_grep 'review rev-old@legacy by rev-old: link missing: it started before reviews were linked' "$case_dir/merge.err" "$variant: the refusal says why"
        assert_equals 1 "$(jq -sc '[.[] | select(.legacy == true)] | length' "$case_dir/home/data/review-links.jsonl")" "$variant: it is given one link line"
        out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-old 2>&1) || fail "$variant: the handover failed: $out"
        fix_merge "$case_dir" 301
        # Handed over by firstmate, its link counts; but the head it read is
        # unknown, so its clean round cannot stand for the pull request's head.
        expect_code 1 "$rc" "$variant: a clean legacy round with no head it read does not open the merge"
        assert_no_grep 'link missing' "$case_dir/merge.err" "$variant: its link is no longer what blocks"
        assert_grep 'was clean, but no head it read is recorded' "$case_dir/merge.err" "$variant: its unknown head is" ;;
      legacy-unwritable)
        # The same, but its link line cannot be written: it still blocks.
        fm_write_meta "$case_dir/state/rev-old.meta" window=fm-rev-old "worktree=$case_dir/wt" kind=scout harness=pi model=gpt-6.2 \
          "review_of=task-x1" "review_of_task=task-x1"
        mkdir -p "$case_dir/home/data"
        : > "$case_dir/home/data/review-links.jsonl"
        chmod 444 "$case_dir/home/data/review-links.jsonl"
        fix_merge "$case_dir" 301
        chmod 644 "$case_dir/home/data/review-links.jsonl"
        expect_code 1 "$rc" "$variant: a review from before links whose link cannot be written blocks the merge"
        assert_grep 'review rev-old@legacy by rev-old: link missing: it started before reviews were linked, and its link line could not be recorded' "$case_dir/merge.err" "$variant: the refusal says why"
        grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail "$variant: the refusal is not held for the version before" ;;
      legacy-failed-launch)
        # A reviewer whose only link line is a launch that failed, then
        # running anyway on the task record that names the build: it blocks.
        review_link_line "$case_dir" rev-old@s0 proven "$head" "$pr" task-x1
        printf '%s\n' '{"v":1,"at":2,"attempt":"rev-old@s0","event":"launch-failed","status":1}' >> "$case_dir/home/data/review-links.jsonl"
        fm_write_meta "$case_dir/state/rev-old.meta" window=fm-rev-old "worktree=$case_dir/wt" kind=scout harness=pi model=gpt-6.2 \
          "review_of=task-x1" "review_of_task=task-x1"
        fix_merge "$case_dir" 301
        expect_code 1 "$rc" "$variant: a reviewer with only a failed launch on record blocks the merge"
        assert_grep 'review rev-old@legacy by rev-old: link missing' "$case_dir/merge.err" "$variant: the refusal says why" ;;
    esac
  done
  pass "a review counts only for its own pull request, by a reviewer distinct on every profile, a clean round only for the head it read, a failed launch blocks nothing, and a review from before links blocks until handed over"
}

# A branch name proves a build only for a head in the pull request's own
# repository: a review of a pull request whose head is a fork's branch of the
# same name is attributed to no build, even when one ship task here is on it.
test_a_fork_branch_proves_no_build() {
  local case_dir head variant rc
  for variant in fork own; do
    case_dir=$(review_link_case "fork-$variant")
    head=$(cat "$case_dir/github-head")
    [ "$variant" = own ] || printf 'true\n' > "$case_dir/github-cross-repo"
    review_link_line "$case_dir" rev-1@s1 missing "$head" https://github.com/example/repo/pull/301
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$variant: a review never handed over keeps the merge refused"
    if [ "$variant" = fork ]; then
      assert_equals 0 "$(jq -sc '[.[] | select(.event == "relinked")] | length' "$case_dir/home/data/review-links.jsonl")" "fork: the review is not relinked to the build on a fork's branch name"
    else
      assert_equals '"task-x1"' "$(jq -sc '[.[] | select(.event == "relinked")] | .[0].builder' "$case_dir/home/data/review-links.jsonl")" "own: the review is relinked to the build on its own repository's branch"
    fi
  done
  pass "a fork's branch of the same name proves no build"
}

# Each fix-check attempt has one review.started and one review.findings in the
# ledger: a repeated write is left out, an attempt that ended with no verdict
# gets its record, and a record whose write failed is written at the next
# check, once.
test_ledger_holds_one_pair_per_attempt() {
  local case_dir ledger
  case_dir=$(fix_case ledger-once conversation $'R2.1: FIXED maybe\nSCOPE: clear\nVERDICT: pass' "$FIX_FAIL" "$FIX_PASS")
  : > "$case_dir/home/config/fleet-ledger"
  ledger=$case_dir/state/fleet-ledger.jsonl
  # The same review.started twice, as a restart between the write and its
  # caller's own record of it would send it.
  local i
  for i in 1 2; do
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
      "$ROOT/bin/fm-fleet-ledger.sh" review_started task-x1 task-x1 https://github.com/example/repo/pull/301 2 \
      --kind fix-check --attempt task-x1:fix-check:9 >/dev/null 2>&1 || fail "the review.started write $i failed"
  done
  assert_equals 1 "$(jq -sc '[.[] | select(.event == "review.started" and .attempt == "task-x1:fix-check:9")] | length' "$ledger")" 'a repeated review.started is written once'
  # An answer that cannot be used ends the attempt with no verdict: it still
  # gets its review.findings.
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 && fail 'an unusable answer passed'
  assert_equals '[1,1]' "$(jq -sc '[([.[] | select(.event == "review.started" and .attempt == "task-x1:fix-check:1")] | length), ([.[] | select(.event == "review.findings" and .attempt == "task-x1:fix-check:1" and .error != null)] | length)]' "$ledger")" \
    'the attempt with no verdict has one review.started and one review.findings'
  # The next check's review.findings cannot be written: its "recorded" line is
  # not written either, and the check after writes it, once.
  fix_push "$case_dir" 'count a resumed piece once too'
  # shellcheck disable=SC2016 # the $1 and $@ belong to the stand-in script
  printf '#!/usr/bin/env bash\ncase "$1" in review_findings) exit 1 ;; esac\nexec %q "$@"\n' "$ROOT/bin/fm-fleet-ledger.sh" > "$case_dir/ledger-fails"
  chmod +x "$case_dir/ledger-fails"
  FM_SESSION_RUNNER_LEDGER="$case_dir/ledger-fails" fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || true
  assert_equals 0 "$(jq -sc '[.[] | select(.event == "review.findings" and .attempt == "task-x1:fix-check:2")] | length' "$ledger")" 'the failed write left no record'
  assert_equals null "$(jq -sc '[.[] | select(.attempt == "task-x1:fix-check:2" and .event == "recorded")] | .[0]' "$case_dir/home/data/review-links.jsonl")" 'and is not marked written'
  fix_push "$case_dir" 'release reservations'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'the third check did not pass'
  assert_equals 1 "$(jq -sc '[.[] | select(.event == "review.findings" and .attempt == "task-x1:fix-check:2")] | length' "$ledger")" 'the missing record is written at the next check, once'
  pass "the ledger holds one review.started and one review.findings per fix-check attempt, through repeats, errors and failed writes"
}

# A handover cut off after its checklist was written is taken up as the same
# round, and a clean last round whose pull request moved takes a replacement
# review of the new head without a round past the level's last.
test_handover_resumes_and_replaces_without_an_extra_round() {
  local case_dir out rc head2
  # Cut off: review-1.md is written, but rev-1's findings were never recorded.
  case_dir=$(review_link_case handover-resume)
  review_round_line "$case_dir" rev-1@s1 1
  mkdir -p "$case_dir/home/data/task-x1"
  printf '# Review round 1 of task-x1\n\nNothing to fix before merge in this round.\n' > "$case_dir/home/data/task-x1/review-1.md"
  printf 'No findings.\n' > "$case_dir/findings.md"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" 2>&1) || fail "resume: the handover was refused: $out"
  assert_contains "$out" 'round 1:' "resume: the same round is taken up again"
  assert_equals 1 "$(jq -sc '[.[] | select(.attempt == "rev-1@s1" and .event == "findings")] | .[0].round' "$case_dir/home/data/review-links.jsonl")" "resume: rev-1's findings are recorded as round one's"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "resume: the build merges: $(cat "$case_dir/merge.err")"

  # Replace: two clean rounds, then a push; a review of the new head replaces
  # round two's proof.
  case_dir=$(review_link_case handover-replace)
  printf 'No findings.\n' > "$case_dir/findings.md"
  review_round_line "$case_dir" rev-1@s1 1
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "replace: round one was refused"
  review_round_line "$case_dir" rev-2@s1 2
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "replace: round two was refused"
  printf 'later\n' > "$case_dir/wt/later.txt"
  git -C "$case_dir/wt" add later.txt
  git -C "$case_dir/wt" commit -q -m 'an ordinary change after the last round'
  head2=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head2"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "replace: the moved head needs a review"
  review_round_line "$case_dir" rev-3@s1 3
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-3 2>&1) || fail "replace: the replacement review was refused: $out"
  assert_contains "$out" "clean again at $head2" "replace: it replaces round two's proof"
  assert_absent "$case_dir/home/data/task-x1/review-3.md" "replace: no third round is written"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "replace: the new head merges: $(cat "$case_dir/merge.err")"
  # One with findings stays refused: rounds still stop at the level's last.
  review_round_line "$case_dir" rev-4@s1 3
  printf -- '- the log is noisy\n' > "$case_dir/findings2.md"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings2.md" --review rev-4 2>&1) && fail "replace: a replacement with findings was taken: $out"
  pass "an interrupted handover resumes its round, and a clean last round takes a replacement review of a moved head"
}

# A fix check's scope is fixed before its checker starts: a review asked for
# while it runs is not credited to its pass, and with no path the findings
# name, every file the fixes change needs the checker's scope verdict.
test_check_scope_is_taken_before_it_starts() {
  local case_dir out
  case_dir=$(fix_case scope-at-start conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  # Right after the prompt is built, a review of the build is asked for.
  FM_TEST_SEAM=1 FM_FC_SEAM_AFTER_READ="printf '%s\n' '{\"v\":1,\"at\":2,\"attempt\":\"rev-late@s1\",\"kind\":\"review\",\"reviewer\":{\"task\":\"rev-late\",\"harness\":\"pi\",\"model\":\"gpt-6.2\"},\"builder\":\"task-x1\",\"candidates\":[\"task-x1\"],\"spec\":null,\"pr\":\"https://github.com/example/repo/pull/301\",\"head\":null,\"round\":null,\"link\":\"proven\",\"why\":null}' >> '$case_dir/home/data/review-links.jsonl'" \
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "late-review: the check did not pass"
  assert_equals '""' "$(jq -sc '[.[] | select(.event == "findings" and (.attempt | test("fix-check")))] | last | .reviews' "$case_dir/home/data/review-links.jsonl")" \
    "late-review: the pass records the reviews as they stood when it started"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "late-review: a review asked for mid-check was credited to the pass: $out"
  assert_contains "$out" 'a review of the build was asked for after the check' "late-review: the pass stops counting"
  # The findings name no path: the checker is asked for its scope verdict on
  # the file the fixes changed, and an answer without one is refused.
  assert_contains "$(cat "$case_dir/prompt.1")" 'The findings name no file path' 'no-path: the prompt says so'
  assert_contains "$(cat "$case_dir/prompt.1")" 'which no finding names: resume.txt.' 'no-path: and lists every changed file as possible new scope'
  case_dir=$(fix_case scope-no-path conversation $'R2.1: FIXED\nVERDICT: pass')
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 && fail "no-path: an answer with no scope verdict passed"
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail "no-path: the answer with no scope verdict is not recorded as one that could not be used"
  pass "a check's reviews are taken before it starts, and findings naming no path still get a scope verdict"
}

# A retry at the head a check passed on, whose pass no longer holds (its scope
# changed), opens that check's saved answer once: the bytes the pass was
# judged from are the bytes the same attempt is taken up with.
test_a_retry_opens_its_answer_once() {
  local case_dir
  case_dir=$(fix_case retry-once conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the check did not pass"
  assert_present "$case_dir/home/data/task-x1/fix-check/1.answer.md" "the pass's answer is saved"
  sed -i.bak 's/^\(- \[ \] R2\.1\. critical: .*\)$/\1, and loses one/' "$case_dir/home/data/task-x1/review-2.md"
  # Every read of a saved answer goes through cat (fm_review_proof_read).
  cat > "$case_dir/fakebin/cat" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in *fix-check/*.answer.md) printf '%s\n' "$a" >> "$FM_TEST_CASE/answer-opens" ;; esac; done
exec /bin/cat "$@"
SH
  chmod +x "$case_dir/fakebin/cat"
  fix_runner "$case_dir" fix-check task-x1 > "$case_dir/retry.out" 2>&1 || true
  rm -f "$case_dir/fakebin/cat"
  assert_equals 1 "$(grep -c 'fix-check/1.answer.md' "$case_dir/answer-opens" 2>/dev/null || true)" "the retry opens the saved answer once: $(cat "$case_dir/retry.out")"
  pass "a retry whose pass no longer holds opens the saved answer once"
}

# A fix check counts only for the pull request it is linked to, and evidence
# of a pull request that landed is history for the task's later one.
test_evidence_counts_only_for_its_pull_request() {
  local case_dir rc
  # A fix check of pull request 301 (with no review linked, as after a
  # migrated handover) is no evidence for a later pull request 302 of the
  # same task at the same head.
  case_dir=$(fix_case later-pr conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "later-pr: the check did not run"
  sed -i.bak 's#^pr=.*#pr=https://github.com/example/repo/pull/302#' "$case_dir/state/task-x1.meta"
  printf 'done [at=2]: PR https://github.com/example/repo/pull/302\n' > "$case_dir/state/task-x1.status"
  fix_merge "$case_dir" 302
  expect_code 1 "$rc" "later-pr: a fix check of another pull request does not open the merge"
  assert_grep 'no fix check of this round has a verdict' "$case_dir/merge.err" "later-pr: the refusal says no check of this pull request has a verdict"

  # A clean review of 301 that landed does not block 302.
  case_dir=$(review_link_case landed-history)
  printf 'No findings.\n' > "$case_dir/findings.md"
  review_round_line "$case_dir" rev-1@s1 1
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "landed: the handover failed"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "landed: 301 merges: $(cat "$case_dir/merge.err")"
  assert_equals '"https://github.com/example/repo/pull/301"' "$(jq -sc '[.[] | select(.event == "landed")] | map(.pr) | unique | .[0]' "$case_dir/home/data/review-links.jsonl")" "landed: its review is marked landed"
  sed -i.bak 's#^pr=.*#pr=https://github.com/example/repo/pull/302#' "$case_dir/state/task-x1.meta"
  printf 'done [at=2]: PR https://github.com/example/repo/pull/302\n' > "$case_dir/state/task-x1.status"
  fix_merge "$case_dir" 302
  expect_code 0 "$rc" "landed: 301's landed review does not block 302: $(cat "$case_dir/merge.err")"
  assert_no_grep 'not this pull request' "$case_dir/merge.err" "landed: no mismatch is reported"

  # A clean review of 301 that a merge queue, or a merge outside the merge
  # command, landed: 302 is blocked while the forge shows 301 open or cannot
  # say, and judged on its own evidence once the forge shows 301 merged.
  case_dir=$(review_link_case merged-elsewhere)
  printf 'No findings.\n' > "$case_dir/findings.md"
  review_round_line "$case_dir" rev-1@s1 1
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "merged-elsewhere: the handover failed"
  sed -i.bak 's#^pr=.*#pr=https://github.com/example/repo/pull/302#' "$case_dir/state/task-x1.meta"
  printf 'done [at=2]: PR https://github.com/example/repo/pull/302\n' > "$case_dir/state/task-x1.status"
  fix_merge "$case_dir" 302
  expect_code 1 "$rc" "merged-elsewhere: with 301's state unknown its review still blocks 302"
  assert_grep 'not this pull request' "$case_dir/merge.err" "merged-elsewhere: the refusal names the other pull request"
  printf 'https://github.com/example/repo/pull/301 OPEN\n' > "$case_dir/github-pr-state"
  fix_merge "$case_dir" 302
  expect_code 1 "$rc" "merged-elsewhere: with 301 still open its review blocks 302"
  printf 'https://github.com/example/repo/pull/301 MERGED\n' > "$case_dir/github-pr-state"
  fix_merge "$case_dir" 302
  expect_code 0 "$rc" "merged-elsewhere: once the forge shows 301 merged, its review does not block 302: $(cat "$case_dir/merge.err")"
  assert_equals '"https://github.com/example/repo/pull/301"' "$(jq -sc '[.[] | select(.event == "landed")] | map(.pr) | unique | .[0]' "$case_dir/home/data/review-links.jsonl")" "merged-elsewhere: its review is marked landed"
  pass "a fix check counts only for its own pull request, and a landed pull request's evidence is history, however it merged"
}

# version_before_admits <state> <head>: succeed when the version before
# (origin/main before review proof) would let task-x1 merge at <head>: its own
# fix-check gate, copied from its bin/fm-pr-merge.sh, judged on the records
# alone, with no merge check of this version run first.
version_before_admits() {
  local rec="$1/task-x1.fix-check" st ph
  [ ! -f "$1/task-x1.fix-check-one" ] || grep -qx 'required=1' "$rec" 2>/dev/null || rec="$1/task-x1.fix-check-one"
  [ -f "$rec" ] && grep -qx 'required=1' "$rec" || return 0
  st=$(sed -n 's/^state=//p' "$rec" | head -n 1)
  ph=$(sed -n 's/^pass_head=//p' "$rec" | head -n 1)
  [ "$st" = pass ] && [ "$ph" = "$2" ]
}

# A home rolled back to the version before never lands a fix-check pass this
# version has not judged in full, nor a push made after a clean handover.
test_version_before_reads_no_unjudged_pass() {
  local case_dir head head2 rc
  # A fix check passes: until a merge check of this version judges the full
  # verdict, the version before reads no pass.
  case_dir=$(fix_case rollback-pass conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the check did not run"
  assert_equals pass "$(sed -n 's/^held_state=//p' "$case_dir/state/task-x1.fix-check")" "this version reads the pass behind the hold"
  version_before_admits "$case_dir/state" "$head" && fail "pass: the version before lands a pass no merge check judged"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "pass: this version's merge check judges it and merges: $(cat "$case_dir/merge.err")"
  version_before_admits "$case_dir/state" "$head" || fail "pass: once judged, the version before reads the pass at its head"

  # A clean round handed over, then a push: the version before lands only the
  # head that round was judged at.
  case_dir=$(review_link_case rollback-clean)
  head=$(cat "$case_dir/github-head")
  printf 'No findings.\n' > "$case_dir/findings.md"
  review_round_line "$case_dir" rev-1@s1 1
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "clean: the handover failed"
  printf 'unreviewed\n' > "$case_dir/wt/late.txt"
  git -C "$case_dir/wt" add late.txt
  git -C "$case_dir/wt" commit -q -m 'a push after the clean handover'
  head2=$(git -C "$case_dir/wt" rev-parse HEAD)
  version_before_admits "$case_dir/state" "$head2" && fail "clean: the version before lands a push no review read"
  version_before_admits "$case_dir/state" "$head" || fail "clean: the version before still lands the head the clean round was judged at"
  # This version reads no fix check required from the pin.
  add_gh_mocks "$case_dir" "$head"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "clean: this version merges the judged head: $(cat "$case_dir/merge.err")"

  # A clean round handed over while the pull request's head cannot be read:
  # with no hold before it, the handover writes one rather than reporting
  # success with neither a hold nor a pin.
  case_dir=$(review_link_case rollback-unread)
  head=$(cat "$case_dir/github-head")
  printf 'No findings.\n' > "$case_dir/findings.md"
  review_round_line "$case_dir" rev-1@s1 1
  mv "$case_dir/github-head-branch" "$case_dir/github-head-branch.off"
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" > "$case_dir/handover.out" 2>&1 || fail "unread: the handover failed"
  assert_grep 'the hold on task-x1 stays' "$case_dir/handover.out" "unread: the handover says the build is held"
  version_before_admits "$case_dir/state" "$head" && fail "unread: the version before lands a head no check could compare"
  mv "$case_dir/github-head-branch.off" "$case_dir/github-head-branch"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "unread: once the head can be read, this version's merge check judges and merges it: $(cat "$case_dir/merge.err")"
  pass "the version before reads no fix-check pass until this version judged it, and lands only the head a clean round was judged at"
}

# A clean last round is proven only for the head its judgment read on the
# forge: a push between that judgment and the forge's mergeability read leaves
# the merge refused, never bound to the newer, unreviewed head.
test_clean_review_binds_its_head() {
  local case_dir head head2 rc variant
  for variant in pushed same; do
    case_dir=$(review_link_case "clean-binds-$variant")
    head=$(cat "$case_dir/github-head")
    printf 'No findings.\n' > "$case_dir/findings.md"
    review_round_line "$case_dir" rev-1@s1 1
    fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "$variant: the handover failed"
    if [ "$variant" = pushed ]; then
      # The review evidence is judged at $head; the mergeability read then sees
      # a newer push.
      printf 'unreviewed\n' > "$case_dir/wt/late.txt"
      git -C "$case_dir/wt" add late.txt
      git -C "$case_dir/wt" commit -q -m 'a push after the review was judged'
      head2=$(git -C "$case_dir/wt" rev-parse HEAD)
      jq -c --arg h "$head2" '.headRefOid = $h' "$case_dir/github-view.json" > "$case_dir/view.tmp"
      mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    fi
    : > "$case_dir/gh.log"
    fix_merge "$case_dir" 301
    if [ "$variant" = pushed ]; then
      expect_code 1 "$rc" "$variant: a push after the clean review was judged is not merged"
      assert_no_grep 'pr merge' "$case_dir/gh.log" "$variant: the forge is never asked to merge"
      assert_grep "the clean review round was judged only at $head" "$case_dir/merge.err" "$variant: the refusal names the judged head"
    else
      expect_code 0 "$rc" "$variant: the judged head merges: $(cat "$case_dir/merge.err")"
      assert_grep "--match-head-commit $head" "$case_dir/gh.log" "$variant: the merge is bound to the judged head"
    fi
  done
  pass "a clean review round binds the merge to the head it was judged at"
}

# link_head_edit <case_dir> <attempt> <link|findings> <jq-filter>: rewrite one
# line of that attempt in data/review-links.jsonl (its link line, or its
# findings line), as a hand edit of the file would.
link_head_edit() {
  local f="$1/home/data/review-links.jsonl"
  jq -c --arg a "$2" --arg which "$3" "if .attempt == \$a and ((\$which == \"link\" and (has(\"event\") | not)) or (\$which == \"findings\" and .event == \"findings\")) then $4 else . end" \
    "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

test_link_head_is_the_only_head() {
  local case_dir rc fixed old att variant
  # A fix check that passed: its link fixed one head, its findings line must
  # name that same head, and nothing else stands in for it.
  # FM_LH_ONLY="fix-no-head review-other-head ..." runs only the cases it names.
  for variant in same other-head no-head; do
    [ -z "${FM_LH_ONLY:-}" ] || case " $FM_LH_ONLY " in *" fix-$variant "*) ;; *) continue ;; esac
    case_dir=$(fix_case "link-head-fix-$variant" conversation "$FIX_PASS")
    old=$(git -C "$case_dir/wt" rev-parse HEAD)
    fix_push "$case_dir" 'count each piece once'
    fixed=$(git -C "$case_dir/wt" rev-parse HEAD)
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "fix $variant: the fix check did not pass"
    att=$(jq -r 'select(.kind == "fix-check") | .attempt' "$case_dir/home/data/review-links.jsonl" | tail -n 1)
    [ -n "$att" ] || fail "fix $variant: no fix check is linked"
    case "$variant" in
      other-head) link_head_edit "$case_dir" "$att" link ".head = \"$old\"" ;;
      no-head) link_head_edit "$case_dir" "$att" findings 'del(.head)' ;;
    esac
    fix_merge "$case_dir" 301
    case "$variant" in
      same)
        expect_code 0 "$rc" "fix same: a pass whose findings name the link's head merges: $(cat "$case_dir/merge.err")"
        assert_grep "match-head-commit $fixed" "$case_dir/gh.log" "fix same: at that head" ;;
      other-head)
        expect_code 1 "$rc" "fix other-head: findings naming another head than the link's are not a pass"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "fix other-head: the forge is never asked to merge"
        assert_grep "R2.1"$'\t'"Blocked"$'\t'"its latest check $att recorded head $fixed with its findings, but its link fixed $old" "$case_dir/merge.err" \
          "fix other-head: R2.1 is Blocked, naming both heads: $(cat "$case_dir/merge.err")" ;;
      no-head)
        expect_code 1 "$rc" "fix no-head: findings with no head are not a pass"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "fix no-head: the forge is never asked to merge"
        assert_grep "R2.1"$'\t'"Blocked"$'\t'"its latest check $att recorded no head with its findings; its link fixed $fixed" "$case_dir/merge.err" \
          "fix no-head: R2.1 is Blocked, naming the link's head: $(cat "$case_dir/merge.err")" ;;
    esac
  done

  # A clean last review round: it holds only for the head its link fixed,
  # whatever head its findings line names.
  for variant in same other-head no-head; do
    [ -z "${FM_LH_ONLY:-}" ] || case " $FM_LH_ONLY " in *" review-$variant "*) ;; *) continue ;; esac
    case_dir=$(review_link_case "link-head-review-$variant")
    old=$(cat "$case_dir/github-head")
    printf 'No findings.\n' > "$case_dir/findings.md"
    review_round_line "$case_dir" rev-1@s1 1
    fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail "review $variant: the handover failed"
    fixed=$old
    if [ "$variant" = other-head ]; then
      # A change after the head the review was given; the findings line is
      # then made to name the pull request's new head.
      printf 'unreviewed\n' > "$case_dir/wt/late.txt"
      git -C "$case_dir/wt" add late.txt
      git -C "$case_dir/wt" commit -q -m 'a change no review read'
      fixed=$(git -C "$case_dir/wt" rev-parse HEAD)
      add_gh_mocks "$case_dir" "$fixed"
      link_head_edit "$case_dir" rev-1@s1 findings ".head = \"$fixed\""
    elif [ "$variant" = no-head ]; then
      link_head_edit "$case_dir" rev-1@s1 findings 'del(.head)'
    fi
    : > "$case_dir/gh.log"
    fix_merge "$case_dir" 301
    case "$variant" in
      same)
        expect_code 0 "$rc" "review same: a clean round whose findings name the link's head merges: $(cat "$case_dir/merge.err")"
        assert_grep "match-head-commit $old" "$case_dir/gh.log" "review same: at that head" ;;
      other-head)
        expect_code 1 "$rc" "review other-head: a clean round whose findings name another head than the link's is not merged"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "review other-head: the forge is never asked to merge"
        assert_grep "its findings record names head $fixed while its link fixed $old" "$case_dir/merge.err" \
          "review other-head: the refusal names both heads: $(cat "$case_dir/merge.err")" ;;
      no-head)
        expect_code 1 "$rc" "review no-head: a clean round whose findings name no head is not merged"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "review no-head: the forge is never asked to merge"
        assert_grep "its findings record names head (none) while its link fixed $old" "$case_dir/merge.err" \
          "review no-head: the refusal names the link's head: $(cat "$case_dir/merge.err")" ;;
    esac
  done
  pass "the head fixed in a check's or review's link is the only head: findings naming another head, or none, are Blocked"
}

# The version before review proof: origin/main's own bin/ at that commit, from
# FM_VERSION_BEFORE_TREE (a tree holding its bin/) or extracted from this
# repository's history. Prints the tree; fails when neither is there.
VERSION_BEFORE_COMMIT=a8dae9efc3933ae9b9b9931a2b671a445667d463
version_before_tree() {
  local t="$TMP_ROOT/version-before"
  if [ -n "${FM_VERSION_BEFORE_TREE:-}" ] && [ -x "$FM_VERSION_BEFORE_TREE/bin/fm-pr-merge.sh" ]; then
    printf '%s\n' "$FM_VERSION_BEFORE_TREE"
    return 0
  fi
  if [ ! -x "$t/bin/fm-pr-merge.sh" ]; then
    mkdir -p "$t"
    git -C "$ROOT" archive "$VERSION_BEFORE_COMMIT" bin 2>/dev/null | tar -x -C "$t" 2>/dev/null || true
  fi
  [ -x "$t/bin/fm-pr-merge.sh" ] || return 1
  printf '%s\n' "$t"
}

# before_merge <case_dir> <tree|->: the version before's merge command on
# task-x1's pull request 301 (or, with -, its copied gate at the forge's
# head); sets rc.
before_merge() {
  set +e
  if [ "$2" = - ]; then
    version_before_admits "$1/state" "$(cat "$1/github-head")"
    rc=$?
    [ "$rc" = 0 ] || echo "the version before's gate: have not passed their fix check (copied gate)" > "$1/merge-before.err"
  else
    ( PR_MERGE="$2/bin/fm-pr-merge.sh"; run_pr_merge "$1" task-x1 https://github.com/example/repo/pull/301 ) \
      > "$1/merge-before.out" 2> "$1/merge-before.err"
    rc=$?
  fi
  set -e
}

# The trap that interrupts a handover after a given write. Before each simple
# command it asks whether any record in the case's state or home changed
# since the last change it saw (lock folders, their holders' pid files and
# temporary files are not records); when one has, it counts one write, and at the stop number it kills
# the handover's whole process group, so the handover dies right after that
# write. set -T carries it into functions, subshells and command
# substitutions, and BASH_ENV into every bash script the handover runs.
iw_trap_file() {
  local f="$TMP_ROOT/interrupt-after-write.bash"
  [ -f "$f" ] || cat > "$f" <<'SH'
set -T
__fm_iw_check() {
  local __fm_iw_n __fm_iw_f
  [ -n "${FM_IW_COUNT:-}" ] || return 0
  __fm_iw_f=$(find "$FM_IW_STATE" "$FM_IW_HOME" \( -name '*.lock' -o -name '*.owner.*' -o -name pid -o -name pid-start -o -name pid-identity \
    -o -name '*.tmp' -o -name '*.tmp.*' -o -name 'tmp.*' \) -prune \
    -o -type f -newer "$FM_IW_STAMP" -print -quit 2>/dev/null)
  [ -n "$__fm_iw_f" ] || return 0
  touch "$FM_IW_STAMP"
  __fm_iw_n=$(( $(cat "$FM_IW_COUNT") + 1 ))
  printf '%s\n' "$__fm_iw_n" > "$FM_IW_COUNT"
  printf '%s %s\n' "$__fm_iw_n" "${__fm_iw_f##*/}" >> "$FM_IW_COUNT.log"
  if [ -n "${FM_IW_STOP:-}" ] && [ "$__fm_iw_n" -ge "$FM_IW_STOP" ]; then kill -KILL 0; fi
  return 0
}
trap '__fm_iw_check' DEBUG
SH
  printf '%s\n' "$f"
}

# iw_runner <case_dir> <stop|''> <args...>: bin/fm-session-runner.sh as
# fix_runner runs it, in its own process group under the trap; sets rc and
# leaves the count of writes it saw in <case_dir>/iw.count.
iw_runner() {
  local case_dir=$1 stop=$2 trapf
  shift 2
  trapf=$(iw_trap_file)
  printf '0\n' > "$case_dir/iw.count"
  : > "$case_dir/iw.count.log"
  touch "$case_dir/iw.stamp"
  set +e
  FM_IW_STATE="$case_dir/state" FM_IW_HOME="$case_dir/home" FM_IW_STAMP="$case_dir/iw.stamp" \
    FM_IW_COUNT="$case_dir/iw.count" FM_IW_STOP="$stop" BASH_ENV="$trapf" \
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_DATA_OVERRIDE="$case_dir/home/data" FM_TEST_CASE="$case_dir" FM_TEST_GH_LOG="$case_dir/gh.log" \
    FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
    PATH="$case_dir/fakebin:$PATH" perl -e 'setpgrp(0, 0); exec @ARGV or exit 127' \
    "$ROOT/bin/fm-session-runner.sh" "$@" > "$case_dir/iw.out" 2>&1
  rc=$?
  set -e
}

# iw_fixture <case_dir> <scenario>: the build as it stands before its
# handover; prints the handover's arguments after the findings file.
iw_fixture() {
  local case_dir=$1
  : > "$case_dir/home/config/fleet-ledger"
  case "$2" in
    clean)
      # Not run session by session, no hold before the handover, a clean round.
      review_round_line "$case_dir" rev-1@s1 1
      printf 'No findings.\n' > "$case_dir/findings.md"
      ;;
    critical)
      # Held by its reviews' launch; two reviews handed over as one list, with
      # a critical finding.
      review_round_line "$case_dir" rev-1@s1 1
      review_round_line "$case_dir" rev-2@s1 1
      printf '%s\n' held_required= held_state= required=1 state=error "proof_hold=review rev-2@s1's findings are not yet handed over" \
        > "$case_dir/state/task-x1.fix-check"
      printf '%s\n' '- critical: a name hides a race' '- a log line is noisy' > "$case_dir/findings.md"
      printf '%s\n' --review rev-1 --review rev-2
      ;;
    session)
      # Run session by session, its last session open, a clean round.
      review_round_line "$case_dir" rev-1@s1 1
      printf 'session=3\nopen=0\noutcome=running\nphase=build\nround=0\nround_mark=0\nplanned=0\n' > "$case_dir/state/task-x1.session-runner"
      printf 'No findings.\n' > "$case_dir/findings.md"
      ;;
  esac
}

# iw_finished <case_dir> <scenario> <tree|-> <what>: after a handover that
# finished, both merge commands behave as after one never interrupted.
iw_finished() {
  local case_dir=$1 scenario=$2 vb=$3 what=$4
  assert_no_regex '^handover_[a-z]*=.' "$case_dir/state/task-x1.fix-check" "$what: no handover marker is left"
  fix_merge "$case_dir" 301
  if [ "$scenario" = critical ]; then
    expect_code 1 "$rc" "$what: the new merge command refuses while the fix check is due"
    assert_grep 'have not passed their fix check' "$case_dir/merge.err" "$what: because the fix check is due"
    before_merge "$case_dir" "$vb"
    expect_code 1 "$rc" "$what: the version before refuses while the fix check is due"
  else
    expect_code 0 "$rc" "$what: the new merge command merges: $(cat "$case_dir/merge.err")"
    before_merge "$case_dir" "$vb"
    expect_code 0 "$rc" "$what: the version before merges the pinned head: $(cat "$case_dir/merge-before.err")"
  fi
}

# Item 8 (bin/fm-review-proof-lib.sh "THE HANDOVER"): a handover interrupted
# after any write it makes leaves the merge refused by this version and by
# the version before, and the same handover run again finishes as the same
# round. FM_IW_SCENARIOS picks scenarios (clean critical session).
test_handover_interrupted_after_every_write() {
  local scenario case_dir vb n i rc args out snap what
  vb=$(version_before_tree) || {
    vb=-
    echo "note: the version before's merge command ($VERSION_BEFORE_COMMIT) is not available here; its copied fix-check gate (version_before_admits) judges in its place"
  }
  for scenario in ${FM_IW_SCENARIOS:-clean critical session}; do
    case_dir=$(review_link_case "interrupt-$scenario")
    args=$(iw_fixture "$case_dir" "$scenario")
    rm -rf "$case_dir.pristine"
    cp -R "$case_dir" "$case_dir.pristine"
    # The writes the handover makes, counted on a run left to finish.
    # shellcheck disable=SC2086 # args are separate words
    iw_runner "$case_dir" '' review task-x1 "$case_dir/findings.md" $args
    expect_code 0 "$rc" "$scenario: the handover runs: $(cat "$case_dir/iw.out")"
    n=$(cat "$case_dir/iw.count")
    cp "$case_dir/iw.count.log" "$case_dir.pristine.writes"
    echo "$scenario: writes: $(tr '\n' ' ' < "$case_dir.pristine.writes")"
    [ "$n" -gt 3 ] || fail "$scenario: only $n writes were seen, so the trap watched nothing"
    iw_finished "$case_dir" "$scenario" "$vb" "$scenario uninterrupted"
    i=1
    while [ "$i" -le "$n" ]; do
      rm -rf "$case_dir"
      cp -R "$case_dir.pristine" "$case_dir"
      # shellcheck disable=SC2086
      iw_runner "$case_dir" "$i" review task-x1 "$case_dir/findings.md" $args
      [ "$rc" != 0 ] || fail "$scenario: the handover was not interrupted after write $i of $n: $(cat "$case_dir/iw.out")"
      if [ "$i" = "$n" ]; then
        # After its last write, the lift, the handover has finished.
        iw_finished "$case_dir" "$scenario" "$vb" "$scenario after write $i of $n"
        i=$((i + 1))
        continue
      fi
      snap="$case_dir.snap"
      rm -rf "$snap"
      mkdir -p "$snap"
      cp -R "$case_dir/state" "$case_dir/home" "$snap/"
      what="$scenario: after write $i of $n ($(sed -n "${i}s/^[0-9]* //p" "$case_dir.pristine.writes"))"
      before_merge "$case_dir" "$vb"
      expect_code 1 "$rc" "$what the version before refuses"
      assert_grep 'have not passed their fix check (error)' "$case_dir/merge-before.err" \
        "$what the version before reads the handover's hold"
      fix_merge "$case_dir" 301
      expect_code 1 "$rc" "$what the new merge command refuses"
      assert_grep 'handover of review round 1 was cut off before it finished' "$case_dir/merge.err" \
        "$what the new merge command refuses because the handover was cut off: $(head -n 3 "$case_dir/merge.err")"
      rm -rf "${case_dir:?}/state" "${case_dir:?}/home"
      cp -R "$snap/state" "$snap/home" "$case_dir/"
      # The same handover, run again, finishes as the same round.
      # shellcheck disable=SC2086
      out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" $args 2>&1) \
        || fail "$scenario: after write $i of $n the handover could not be finished: $out"
      assert_contains "$out" 'round 1:' "$scenario: after write $i of $n it finishes round 1"
      assert_absent "$case_dir/home/data/task-x1/review-2.md" "$scenario: after write $i of $n no second round is written"
      if [ "$scenario" = critical ]; then
        assert_equals '[["rev-1@s1",1],["rev-2@s1",1]]' \
          "$(jq -sc '[.[] | select(.event == "findings") | [.attempt, .round]]' "$case_dir/home/data/review-links.jsonl")" \
          "$scenario: after write $i of $n one findings line per review of the list"
        assert_equals '["rev-1@s1","rev-2@s1"]' \
          "$(jq -sc '[.[] | select(.event == "review.findings") | .attempt] | sort' "$case_dir/state/fleet-ledger.jsonl")" \
          "$scenario: after write $i of $n one review.findings per review"
        assert_equals 1 "$(find "$case_dir/state/task-x1.inbox" -maxdepth 1 -name '*.msg' | grep -c .)" \
          "$scenario: after write $i of $n one message to the builder"
      else
        assert_equals '[["rev-1@s1",1]]' \
          "$(jq -sc '[.[] | select(.event == "findings") | [.attempt, .round]]' "$case_dir/home/data/review-links.jsonl")" \
          "$scenario: after write $i of $n one findings line"
        assert_equals '["rev-1@s1"]' \
          "$(jq -sc '[.[] | select(.event == "review.findings") | .attempt] | sort' "$case_dir/state/fleet-ledger.jsonl")" \
          "$scenario: after write $i of $n one review.findings"
      fi
      [ "$scenario" != session ] || assert_equals 1 "$(sed -n 's/^round=//p' "$case_dir/state/task-x1.session-runner")" \
        "$scenario: after write $i of $n the run records round 1"
      iw_finished "$case_dir" "$scenario" "$vb" "$scenario resumed after write $i of $n"
      i=$((i + 1))
    done
    echo "$scenario: interrupted after each of its $n writes"
  done
  pass "a handover interrupted after any write leaves both merge commands refusing, and run again finishes as the same round"
}

test_fix_check_is_linked_and_recorded() {
  local case_dir head head2 rc out pr=https://github.com/example/repo/pull/301
  case_dir=$(fix_case fix-linked conversation "$FIX_FAIL" "$FIX_PASS")
  : > "$case_dir/home/config/fleet-ledger"
  fix_push "$case_dir" 'count each piece once'
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the first check did not run"
  # When the checker started, its attempt was already linked to the build,
  # spec, pull request, full head and round, with a distinct reviewer.
  assert_equals "[\"task-x1:fix-check:1\",\"fix-check\",\"task-x1\",\"acme/widgets#77\",\"$pr\",\"$head\",2,\"proven\",\"pi\",\"openai-codex/gpt-6.2-sol\"]" \
    "$(jq -c 'select(.event == null) | [.attempt, .kind, .builder, .spec, .pr, .head, .round, .link, .reviewer.harness, .reviewer.model]' "$case_dir/links.1")" \
    "the first check's link as it stood when its checker started"
  assert_equals 0 "$(jq -sc '[.[] | select(.event == "findings" or .event == "answered")] | length' "$case_dir/links.1")" "and its verdict was not yet recorded"
  fix_push "$case_dir" 'count a resumed piece once too'
  head2=$(git -C "$case_dir/wt" rev-parse HEAD)
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "the second check did not run"
  assert_equals "[\"task-x1:fix-check:2\",\"$head2\",2]" \
    "$(jq -c 'select(.event == null and .attempt == "task-x1:fix-check:2") | [.attempt, .head, .round]' "$case_dir/links.2")" \
    "the second check was linked at its own head before its checker started"
  assert_equals "$(printf '%s\n' \
    "[\"task-x1:fix-check:1\",\"fix-check\",\"task-x1\",\"acme/widgets#77\",\"$pr\",2,\"proven\",\"pi\",\"$head\"]" \
    "[\"task-x1:fix-check:2\",\"fix-check\",\"task-x1\",\"acme/widgets#77\",\"$pr\",2,\"proven\",\"pi\",\"$head2\"]")" \
    "$(jq -c 'select(.event == null) | [.attempt, .kind, .builder, .spec, .pr, .round, .link, .reviewer.harness, .head]' "$case_dir/home/data/review-links.jsonl")" \
    "each check is one linked attempt at the head it read"
  assert_equals "$(printf '%s\n' '["review.started","task-x1:fix-check:1","fix-check","task-x1"]' '["review.findings","task-x1:fix-check:1",1,1]' \
    '["review.started","task-x1:fix-check:2","fix-check","task-x1"]' '["review.findings","task-x1:fix-check:2",0,1]')" \
    "$(jq -c 'select(.kind == "fix-check") | if .event == "review.started" then [.event, .attempt, .kind, .of] else [.event, .attempt, .to_fix, .critical] end' "$case_dir/state/fleet-ledger.jsonl")" \
    "one review.started and one review.findings per check"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "a passed, linked fix check merges: $(cat "$case_dir/merge.err")"

  # A checker on the build's own model is not distinct: no check runs, nothing
  # is linked, and the merge stays refused.
  case_dir=$(fix_case fix-same-model conversation "$FIX_PASS")
  printf '%s\n' '{"rules":[{"when":"review","use":{"harness":"pi","model":"claude-opus-5-5","effort":"xhigh","provider":"codex"},"facts":["review:claude"]}]}' \
    > "$case_dir/home/config/crew-dispatch.json"
  fix_push "$case_dir" 'count each piece once'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a checker on the build's own model ran: $out"
  assert_contains "$out" "the fix check's reviewer is not independent of the build: the reviewer runs claude-opus-5-5, from anthropic, the maker of a model the build was launched on" "the refusal says why"
  assert_absent "$case_dir/answers.n" "the checker was never asked"
  assert_equals 0 "$(cat "$case_dir/home/data/review-links.jsonl" 2>/dev/null | jq -sc '[.[] | select(.kind == "fix-check")] | length')" "no fix-check attempt is linked"
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail "the check is not recorded as one that could not run"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" "the merge stays refused"
  # Another spelling of the build's model, and another model of its maker, are
  # not distinct either.
  for model in anthropic/Claude-Opus-5-5 claude-sonnet-5-5; do
    case_dir=$(fix_case "fix-same-maker-${model##*/}" conversation "$FIX_PASS")
    printf '%s\n' "{\"rules\":[{\"when\":\"review\",\"use\":{\"harness\":\"pi\",\"model\":\"$model\",\"effort\":\"xhigh\",\"provider\":\"codex\"},\"facts\":[\"review:claude\"]}]}" \
      > "$case_dir/home/config/crew-dispatch.json"
    fix_push "$case_dir" 'count each piece once'
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a checker on $model ran: $out"
    assert_contains "$out" 'from anthropic, the maker of a model the build was launched on' "$model is not distinct"
    assert_absent "$case_dir/answers.n" "$model: the checker was never asked"
  done
  pass "each fix check is linked to its build, spec, pull request, head and round before its distinct checker starts, with one review.started and review.findings; a checker that is not distinct, by model, spelling or maker, checks nothing"
}

# A round-two finding marked both partial and critical, in either order and
# either form, is written so either version's fix check sees it, and is
# checked whatever round one had and whether or not this home has a reviewer.
test_partial_critical_is_checked() {
  local case_dir variant line rc v=0
  for variant in 'partial: critical:' 'critical: partial:' '[Partial] [CRITICAL]' 'PARTIAL: [critical]'; do
    v=$((v + 1))
    for reviewer in 1 0; do
      case_dir=$(FIX_FINDINGS="- $variant the retry still double-counts a piece" FIX_NO_REVIEWER=$((1 - reviewer)) \
        fix_case "partial-crit-$reviewer-$v" conversation)
      line=$(grep '^- \[ \] R2\.1\.' "$case_dir/home/data/task-x1/review-2.md")
      assert_equals '- [ ] R2.1. critical: partial: the retry still double-counts a piece' "$line" "'$variant' (reviewer $reviewer) is written as a critical partial finding"
      grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" || fail "'$variant' (reviewer $reviewer): no fix check is required"
      assert_equals "$(printf 'R2.1\tpartial: the retry still double-counts a piece')" \
        "$(sed -n 's/^- \[ \] \(R2\.[0-9][0-9]*\)\. critical: \(.*\)$/\1\t\2/p' "$case_dir/home/data/task-x1/review-2.md")" \
        "'$variant': the critical line is the shape the fix check of either version reads"
      fix_merge "$case_dir" 301
      expect_code 1 "$rc" "'$variant' (reviewer $reviewer): the merge waits for the fix check"
    done
  done
  # The installed checker is given the partial critical finding itself, in its prompt.
  case_dir=$(FIX_FINDINGS='- partial: critical: the retry still double-counts a piece' fix_case partial-crit-prompt conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'the check of the partial critical finding did not run'
  assert_contains "$(cat "$case_dir/prompt.1")" '- R2.1: partial: the retry still double-counts a piece' 'the checker is asked about the partial critical finding'
  assert_contains "$(cat "$case_dir/prompt.1")" 'R2.1: FIXED' 'and must answer for it by its id'
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "its pass opens the merge: $(cat "$case_dir/merge.err")"
  # A plain partial line is still critical only when round one had a critical
  # finding and the home can check it.
  case_dir=$(FIX_FINDINGS='- partial: the retry test is still missing' fix_case partial-plain conversation)
  assert_equals '- [ ] R2.1. partial: the retry test is still missing' "$(grep '^- \[ \] R2' "$case_dir/home/data/task-x1/review-2.md")" "a plain partial stays partial"
  # In round one the partial label means nothing, and the finding stays critical.
  case_dir=$(make_case partial-crit-round-one) || fail 'make round-one fixture'
  mkdir -p "$case_dir/home/data/task-x1"
  printf '%s\n' 'kind=ship' 'pr=https://github.com/example/repo/pull/301' >> "$case_dir/state/task-x1.meta"
  printf 'done [at=1]: PR https://github.com/example/repo/pull/301\n' > "$case_dir/state/task-x1.status"
  printf '%s\n' '- partial: critical: a piece is lost on restart' > "$case_dir/findings.md"
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" >/dev/null 2>&1 || fail 'round one was not taken'
  assert_equals '- [ ] R1.1. critical: a piece is lost on restart' "$(grep '^- \[ \] R1' "$case_dir/home/data/task-x1/review-1.md")" "round one keeps it critical"
  pass "a partial critical finding is checked as critical in every label order, with or without a reviewer"
}

# fix_check_pid <case_dir>: wait for the held reviewer, then print the
# check's recorded owner.
fix_check_held_pid() {
  local i
  for ((i=0; i<200; i++)); do
    [ ! -e "$1/answers/1.ready" ] || break
    sleep 0.05
  done
  [ -e "$1/answers/1.ready" ] || fail 'the reviewer never started'
  sed -n 's/^pid=//p' "$1/state/task-x1.fix-check"
}

# sha256_of <file>
sha256_of() { shasum -a 256 "$1" | awk '{ print $1 }'; }

# A restart at each boundary of one check: while the checker runs (its answer
# never recorded, or recorded before it was saved), between its link and its
# review.started record, and after its verdict was recorded but before the
# outcome was saved. Each is the same attempt, judged once, with one
# review.started and one review.findings, and an answer file put there any
# other way is never taken.
test_fix_check_once_per_head() {
  local case_dir pid rc out variant n
  for variant in rerun planted answered other-answer unstarted other-profile unsaved; do
    case_dir=$(fix_case "fix-restart-$variant" conversation "$FIX_PASS" "$FIX_PASS")
    : > "$case_dir/home/config/fleet-ledger"
    fix_push "$case_dir" 'count each piece once'
    case "$variant" in
      rerun|planted|answered|other-answer)
        touch "$case_dir/answers/1.hold"
        fix_runner "$case_dir" fix-check task-x1 > "$case_dir/first.out" 2>&1 &
        pid=$(fix_check_held_pid "$case_dir")
        # The machine restarts: the check's owner dies mid-check.
        kill -9 "$pid" 2>/dev/null || true
        wait 2>/dev/null || true
        rm -f "$case_dir/answers/1.hold"
        grep -qx 'state=running' "$case_dir/state/task-x1.fix-check" || fail "$variant: the cut-short check is not left running"
        if [ "$variant" = planted ]; then
          # A whole, passing answer that firstmate never recorded.
          printf '%s\n' "$FIX_PASS" > "$case_dir/home/data/task-x1/fix-check/1.answer.md"
        elif [ "$variant" = answered ] || [ "$variant" = other-answer ]; then
          # The answer was recorded, then saved, and the restart came before
          # its verdict; other-answer's receipt names another reviewer profile.
          printf '%s\n' "$FIX_PASS" > "$case_dir/home/data/task-x1/fix-check/1.answer.md"
          jq -cn --arg s "$(sha256_of "$case_dir/home/data/task-x1/fix-check/1.answer.md")" \
            --arg p "$(sha256_of "$case_dir/home/data/task-x1/fix-check/1.prompt.md")" \
            --arg pf "$([ "$variant" = answered ] && echo pi/openai-codex/gpt-6.2-sol || echo codex/gpt-6.2)" \
            '{v: 1, at: 2, attempt: "task-x1:fix-check:1", event: "answered", sum: $s, prompt_sum: $p, profile: $pf}' >> "$case_dir/home/data/review-links.jsonl"
        fi ;;
      other-profile)
        # A check cut short on another reviewer profile: its answer, recorded
        # for its prompt, is not taken up by this profile.
        mkdir -p "$case_dir/home/data/task-x1/fix-check"
        printf 'other prompt\n' > "$case_dir/home/data/task-x1/fix-check/1.prompt.md"
        printf '%s\n' "$FIX_PASS" > "$case_dir/home/data/task-x1/fix-check/1.answer.md"
        jq -cn --arg head "$(git -C "$case_dir/wt" rev-parse HEAD)" --arg s "$(sha256_of "$case_dir/home/data/task-x1/fix-check/1.answer.md")" '
          {v: 1, at: 1, attempt: "task-x1:fix-check:1", kind: "fix-check", reviewer: {task: null, harness: "codex", model: "gpt-6.2"},
           builder: "task-x1", candidates: ["task-x1"], spec: "acme/widgets#77", pr: "https://github.com/example/repo/pull/301",
           head: $head, round: 2, link: "proven", why: null},
          {v: 1, at: 2, attempt: "task-x1:fix-check:1", event: "answered", sum: $s, prompt_sum: "x", profile: "codex/gpt-6.2"}' >> "$case_dir/home/data/review-links.jsonl"
        printf 'state=running\npid=999999\nattempt=gone\n' >> "$case_dir/state/task-x1.fix-check" ;;
      unstarted)
        # The link was written, and the restart came before review.started.
        jq -cn --arg head "$(git -C "$case_dir/wt" rev-parse HEAD)" '
          {v: 1, at: 1, attempt: "task-x1:fix-check:1", kind: "fix-check", reviewer: {task: null, harness: "pi", model: "openai-codex/gpt-6.2-sol"},
           builder: "task-x1", candidates: ["task-x1"], spec: "acme/widgets#77", pr: "https://github.com/example/repo/pull/301",
           head: $head, round: 2, link: "proven", why: null}' >> "$case_dir/home/data/review-links.jsonl"
        printf 'state=running\npid=999999\nattempt=gone\n' >> "$case_dir/state/task-x1.fix-check" ;;
      unsaved)
        # The verdict was recorded, and the restart came before the outcome.
        fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'unsaved: the first check did not pass'
        sed -i.bak -e 's/^state=.*/state=running/' -e 's/^pass_head=.*/pass_head=/' -e 's/^head=.*/head=/' -e 's/^pid=.*/pid=999999/' \
          "$case_dir/state/task-x1.fix-check" ;;
    esac
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: the check after the restart did not pass: $out"
    case "$variant" in
      answered|unsaved) n=1 ;;
      unstarted|other-profile) n=1 ;;
      *) n=2 ;;
    esac
    assert_equals "$n" "$(cat "$case_dir/answers.n")" "$variant: the reviewer was asked $n time(s)"
    if [ "$variant" = other-profile ]; then
      # Another profile's check is never taken up: this one is a new attempt,
      # linked to the profile that judged it.
      assert_equals '["task-x1:fix-check:1","task-x1:fix-check:2"]' \
        "$(jq -sc '[.[] | select(.event == null) | .attempt]' "$case_dir/home/data/review-links.jsonl")" "$variant: a new attempt"
      assert_equals 'pi' "$(jq -sr '[.[] | select(.event == null and .attempt == "task-x1:fix-check:2")][0].reviewer.harness' "$case_dir/home/data/review-links.jsonl")" \
        "$variant: linked to the profile that judged it"
    else
      assert_equals '["task-x1:fix-check:1"]' \
        "$(jq -sc '[.[] | select(.event == null) | .attempt]' "$case_dir/home/data/review-links.jsonl")" "$variant: the restart is the same attempt"
      assert_equals '[["review.started","task-x1:fix-check:1"],["review.findings","task-x1:fix-check:1"]]' \
        "$(jq -sc '[.[] | select(.kind == "fix-check") | [.event, .attempt]]' "$case_dir/state/fleet-ledger.jsonl")" \
        "$variant: one review.started and one review.findings through the restart"
    fi
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: asking again at the passed head failed: $out"
    assert_contains "$out" 'already passed at' "$variant: a head is not judged twice"
    fix_merge "$case_dir" 301
    expect_code 0 "$rc" "$variant: the merge goes ahead at the checked head: $(cat "$case_dir/merge.err")"
  done
  pass "a fix check a restart cut short is the same attempt, judged once, uses only an answer firstmate recorded, and writes each ledger record once"
}

# The findings and the ruling are read once: the prompt and the checksums
# kept with the verdict come from the same bytes. A writer that changes the
# findings after they were read, while the checker runs, leaves the pass
# judged against what the checker saw, so the merge check finds the findings
# changed and refuses; with the one fact undone (the findings as the checker
# saw them) the same pass merges.
test_fix_check_hashes_what_it_judged() {
  local case_dir out rc review
  case_dir=$(fix_case fix-read-once conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  review=$case_dir/home/data/task-x1/review-2.md
  cp "$review" "$case_dir/review.kept"
  out=$(FM_TEST_SEAM=1 FM_FC_SEAM_AFTER_READ="sed -i.bak 's/^\\(- \\[ \\] R2\\.1\\. critical: .*\\)\$/\\1 and a socket/' '$review'" \
    fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the check did not pass: $out"
  assert_grep 'and a socket' "$review" 'the seam changed the findings mid-check'
  assert_not_contains "$(cat "$case_dir/prompt.1")" 'and a socket' 'the checker judged the findings as they were read'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'findings changed after they were read: the pass does not count for them'
  assert_contains "$(verdict_line "$case_dir" R2.1)" "the round's findings changed after the check that passed at" 'the refusal says why'
  cp "$case_dir/review.kept" "$review"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "the findings as the checker saw them: the same pass merges: $(cat "$case_dir/merge.err")"
  assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tFixed\t' 'and R2.1 is Fixed'
  pass "a fix check reads its findings and ruling once, and the checksums it keeps are of the bytes the checker judged"
}

# read_once_swap <case_dir> <file> <command>: arrange for <command> to run
# once, right after the first read of <file> that hashes it. Two triggers
# share one marker, so the swap happens once whichever fires first: a shasum
# stand-in first on the case's PATH, which runs the command after hashing
# <file> by name (a version that takes its checksum from the file and then
# opens it again sees the file swapped between those reads), and the test
# seam FM_RP_SEAM_AFTER_READ, run right after a version that reads once has
# read it (its checksum is taken from memory, so the stand-in never sees the
# file named). Undo it with read_once_unswap.
read_once_swap() {
  local real
  real=$(PATH=$BASE_PATH command -v shasum) || fail 'the real shasum was not found'
  rm -f "$1/swapped"
  printf '#!/usr/bin/env bash\n[ -e %q ] && exit 0\ntouch %q\n%s\n' "$1/swapped" "$1/swapped" "$3" > "$1/swap-once"
  # shellcheck disable=SC2016 # the stand-in's own "$@" and $? expand when it runs
  printf '#!/usr/bin/env bash\n%q "$@"\nrc=$?\nfor a in "$@"; do [ "$a" != %q ] || %q; done\nexit "$rc"\n' "$real" "$2" "$1/swap-once" > "$1/fakebin/shasum"
  chmod +x "$1/swap-once" "$1/fakebin/shasum"
}
read_once_unswap() { rm -f "$1/fakebin/shasum" "$1/swap-once"; }

# Item 4 of ripplez #1249's second build (the re-plan's "read once"): the
# restarted fix check and the merge check each read the answer and the ruling
# once, and judge only those bytes. Right after that read the answer is
# replaced, or the ruling withdrawn; the result follows the bytes that were
# read and verified, and a partial pass never becomes a whole Fixed.
# FM_READ_ONCE_CASE=<variant> runs one variant alone.
test_answer_and_ruling_are_read_once() {
  local case_dir out rc variant ruling answer_file rfile
  local two_fail=$'R2.1: NOT FIXED - still counts twice\nR2.2: NOT FIXED - no timeout\nSCOPE: clear\nVERDICT: fail'
  local two_pass=$'R2.1: FIXED\nR2.2: FIXED\nSCOPE: clear\nVERDICT: pass'
  for variant in restart-answer merge-answer merge-ruling merge-ruling-ok; do
    [ -z "${FM_READ_ONCE_CASE:-}" ] || [ "$FM_READ_ONCE_CASE" = "$variant" ] || continue
    if [ "$variant" = restart-answer ]; then
      # A check cut off after its failing answer was recorded and saved.
      case_dir=$(fix_case "read-once-$variant" conversation "$FIX_FAIL")
      fix_push "$case_dir" 'count each piece once'
      touch "$case_dir/answers/1.hold"
      fix_runner "$case_dir" fix-check task-x1 > "$case_dir/first.out" 2>&1 &
      out=$(fix_check_held_pid "$case_dir")
      kill -9 "$out" 2>/dev/null || true
      wait 2>/dev/null || true
      rm -f "$case_dir/answers/1.hold"
      answer_file=$case_dir/home/data/task-x1/fix-check/1.answer.md
      printf '%s\n' "$FIX_FAIL" > "$answer_file"
      jq -cn --arg s "$(sha256_of "$answer_file")" --arg p "$(sha256_of "$case_dir/home/data/task-x1/fix-check/1.prompt.md")" \
        '{v: 1, at: 2, attempt: "task-x1:fix-check:1", event: "answered", sum: $s, prompt_sum: $p, profile: "pi/openai-codex/gpt-6.2-sol"}' \
        >> "$case_dir/home/data/review-links.jsonl"
      # The restart; right after its one read, the answer becomes a pass.
      read_once_swap "$case_dir" "$answer_file" "printf '%s\n' $(printf '%q' "$FIX_PASS") > $(printf '%q' "$answer_file")"
      out=$(FM_TEST_SEAM=1 FM_RP_SEAM_AFTER_READ="$case_dir/swap-once" fix_runner "$case_dir" fix-check task-x1 2>&1) || true
      read_once_unswap "$case_dir"
      assert_present "$case_dir/swapped" "$variant: the answer was swapped after it was read"
      assert_grep 'R2.1: FIXED' "$answer_file" "$variant: the answer file now holds a pass"
      assert_equals 1 "$(cat "$case_dir/answers.n")" "$variant: the recorded answer is used, the checker not asked again"
      assert_equals 1 "$(jq -sr '[.[] | select(.event == "findings" and .attempt == "task-x1:fix-check:1")] | last | .to_fix' "$case_dir/home/data/review-links.jsonl")" \
        "$variant: the verdict recorded is the fail that was read and verified, not the swapped pass: $out"
      assert_no_regex '^pass_head=.' "$case_dir/state/task-x1.fix-check" "$variant: no pass is recorded"
      fix_merge "$case_dir" 301
      expect_code 1 "$rc" "$variant: the merge is refused"
      continue
    fi
    # Two failed checks stop the build; the architect accepts part of R2.1
    # on the Bridge and firstmate records it; a third check passes the rest.
    case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a timed-out write keeps per-process reservations' \
      fix_case "read-once-$variant" conversation "$two_fail" "$two_fail" "$two_pass")
    board_ask_stub "$case_dir"
    fake_bridge "$case_dir"
    fix_push "$case_dir" 'count each piece once'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the first failed check is not an error"
    fix_push "$case_dir" 'count a resumed piece once too'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the second failed check is not an error"
    bridge_reply "$case_dir" 7 architect-widgets architect-widgets $'ACCEPT R2.1 PART: the resume path\nReason: the lock change covers it\nRisk: a resume can still miss a piece\nOwner: widgets team\nFollow-up: https://issues.example/acme/widgets/91\n\nFix the rest.'
    ruling=$case_dir/ruling.md
    printf '%s\n' 'Ruling: https://github.com/acme/widgets/issues/77#issuecomment-9' 'By: architect-widgets' 'Answer-to: fixcheck-task-x1-r2-2' \
      'R2.1 | settled abc123 | part: the resume path | the lock change covers it | risk: a resume can still miss a piece | owner: widgets team | follow-up: https://issues.example/acme/widgets/91' \
      > "$ruling"
    out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "$variant: the ruling was refused: $out"
    fix_push "$case_dir" 'release reservations'
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: the third check did not pass: $out"
    answer_file=$case_dir/home/data/task-x1/fix-check/3.answer.md
    rfile=$case_dir/home/data/task-x1/fix-ruling
    [ -f "$answer_file" ] && [ -f "$rfile" ] || fail "$variant: the pass's answer or the ruling is missing"
    case "$variant" in
      merge-answer)
        # Right after the merge check's one read, the answer drops R2.2.
        read_once_swap "$case_dir" "$answer_file" "printf 'R2.1: FIXED\nSCOPE: clear\nVERDICT: pass\n' > $(printf '%q' "$answer_file")"
        FM_TEST_SEAM=1 FM_RP_SEAM_AFTER_READ="$case_dir/swap-once" fix_merge "$case_dir" 301
        read_once_unswap "$case_dir"
        assert_present "$case_dir/swapped" "$variant: the answer was swapped after it was read"
        assert_no_grep 'R2.2: FIXED' "$answer_file" "$variant: the answer file no longer holds R2.2"
        expect_code 0 "$rc" "$variant: the verdict follows the answer that was read and verified: $(cat "$case_dir/merge.err")"
        assert_contains "$(verdict_line "$case_dir" R2.2)" $'R2.2\tFixed\t' "$variant: R2.2 is Fixed from the verified bytes"
        assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tFixed, Accepted in part\t' "$variant: R2.1 is fixed with its part accepted"
        assert_no_regex '^demoted=.' "$case_dir/state/task-x1.fix-check" "$variant: the verified pass is not demoted" ;;
      merge-ruling)
        # The ruling does not verify (the Bridge cannot be read), so R2.1's
        # accepted part is not accepted; right after the read it is withdrawn.
        fake_bridge_stop "$case_dir"
        read_once_swap "$case_dir" "$rfile" "rm -f $(printf '%q' "$rfile")"
        FM_TEST_SEAM=1 FM_RP_SEAM_AFTER_READ="$case_dir/swap-once" fix_merge "$case_dir" 301
        read_once_unswap "$case_dir"
        assert_present "$case_dir/swapped" "$variant: the ruling was withdrawn after it was read"
        assert_absent "$rfile" "$variant: the ruling file is gone"
        expect_code 1 "$rc" "$variant: a partial pass under a ruling that does not verify never becomes a whole Fixed"
        assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\tfixed but for the part the resume path, which the ruling does not verify' \
          "$variant: R2.1 stays Blocked for its part"
        assert_contains "$(verdict_line "$case_dir" R2.2)" $'R2.2\tFixed\t' "$variant: R2.2 is Fixed" ;;
      merge-ruling-ok)
        # The ruling verifies; right after the read it is withdrawn.
        read_once_swap "$case_dir" "$rfile" "rm -f $(printf '%q' "$rfile")"
        FM_TEST_SEAM=1 FM_RP_SEAM_AFTER_READ="$case_dir/swap-once" fix_merge "$case_dir" 301
        read_once_unswap "$case_dir"
        assert_present "$case_dir/swapped" "$variant: the ruling was withdrawn after it was read"
        assert_absent "$rfile" "$variant: the ruling file is gone"
        expect_code 0 "$rc" "$variant: the ruling read and verified holds: $(cat "$case_dir/merge.err")"
        assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tFixed, Accepted in part\tfixed by the pass at this head; accepted in part (the resume path)' \
          "$variant: R2.1 is Fixed, Accepted in part from the bytes read, never a whole Fixed" ;;
    esac
    fake_bridge_stop "$case_dir"
  done
  pass "the restarted fix check and the merge check read the answer and the ruling once and judge only those bytes: a swapped answer or a withdrawn ruling after that read changes nothing"
}

# A handover lifts a build's hold only once nothing keeps the build back:
# with its fix check required, only when the full verdict at the pull
# request's head is clear. The pair differs in one fact, whether the pull
# request moved past the head the check passed at. The handover's own call
# (fm_review_proof_lift, as bin/fm-session-runner-lib.sh makes it after a
# review is handed over) is made on a held record whose links are all proven.
test_handover_lifts_a_hold_only_on_a_clear_verdict() {
  local case_dir out rc variant
  for variant in moved unmoved; do
    case_dir=$(fix_case "lift-$variant" conversation "$FIX_PASS")
    fix_push "$case_dir" 'count each piece once'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the check did not pass"
    # A review's hold, as its launch writes it, over the passed record.
    sed -i.bak -e 's/^state=pass$/state=error/' "$case_dir/state/task-x1.fix-check"
    printf '%s\n' held_required=1 held_state=pass "proof_hold=review rev-9's findings are not yet handed over" >> "$case_dir/state/task-x1.fix-check"
    [ "$variant" = unmoved ] || fix_push "$case_dir" 'a change no check read'
    out=$(FM_HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" FM_TEST_GH_LOG="$case_dir/gh.log" FM_TEST_GH_HEAD="$case_dir/github-head" \
      FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" FM_TEST_CASE="$case_dir" bash -c '
      . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-review-proof-lib.sh"
      fm_review_proof_lift "$2/home/config" "$2/state" "$2/home/data" task-x1 "$2/state/task-x1.meta" https://github.com/example/repo/pull/301 && echo lifted || echo kept' \
      _ "$ROOT" "$case_dir" 2>&1)
    fix_merge "$case_dir" 301
    if [ "$variant" = moved ]; then
      # Expected: kept, because the verdict at the new head is Blocked.
      assert_contains "$out" kept "$variant: the hold is kept while the verdict is not clear"
      grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail "$variant: the version before would read a pass"
      expect_code 1 "$rc" "$variant: the merge is refused"
    else
      # Expected: lifted, because every finding is Fixed at the head.
      assert_contains "$out" lifted "$variant: the hold is lifted on a clear verdict"
      expect_code 0 "$rc" "$variant: the merge goes ahead: $(cat "$case_dir/merge.err")"
    fi
  done
  pass "a handover lifts a hold only once the full verdict at the pull request's head is clear"
}

# A handover with no pull request address recorded for its build keeps the
# build's hold (item 6 of the second build of ripplez #1249): nothing then
# shows which head the reviews read. The handover says why and tells the
# spec's architect once; the findings are still recorded. The pair differs in
# one fact, whether the task record names the pull request.
test_handover_without_an_address_keeps_the_hold() {
  local case_dir out rc variant hold
  for variant in no-address address; do
    case_dir=$(review_link_case "handover-$variant")
    printf 'board=%s\n' "$case_dir/fakebin/board" > "$case_dir/home/config/builder-skills"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/board.log"\n' "$case_dir" > "$case_dir/fakebin/board"
    chmod +x "$case_dir/fakebin/board"
    [ "$variant" = address ] || sed -i.bak '/^pr=/d' "$case_dir/state/task-x1.meta"
    # The hold the review's launch wrote, and its proven link line.
    printf '%s\n' held_required= held_state= required=1 state=error "proof_hold=review rev-1's findings are not yet handed over" \
      > "$case_dir/state/task-x1.fix-check"
    review_round_line "$case_dir" rev-1@s1 1
    printf 'No findings.\n' > "$case_dir/findings.md"
    out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 2>&1) || fail "$variant: the clean round was not handed over: $out"
    assert_equals '["rev-1@s1",1,0]' "$(jq -sc '[.[] | select(.event == "findings")] | last | [.attempt, .round, .to_fix]' "$case_dir/home/data/review-links.jsonl")" \
      "$variant: the findings are recorded either way"
    hold=$(sed -n 's/^proof_hold=//p' "$case_dir/state/task-x1.fix-check")
    if [ "$variant" = address ]; then
      # Expected: lifted, the pull request at the head the clean round read.
      # (Lifted into a pin of the judged head for the version before, or emptied.)
      case "$hold" in '' | reviewed:*) ;; *) fail "$variant: the hold is kept with the address recorded: $hold" ;; esac
      # This version reads required through held_required while a pin stands.
      if [ -n "$hold" ]; then
        assert_equals '' "$(sed -n 's/^held_required=//p' "$case_dir/state/task-x1.fix-check")" "$variant: the record asks for no fix check"
      else
        assert_no_regex '^required=1' "$case_dir/state/task-x1.fix-check" "$variant: the record asks for no fix check"
      fi
      case "$out" in *'the hold on task-x1 stays'*) fail "$variant: the handover reports a kept hold: $out" ;; esac
      [ ! -s "$case_dir/board.log" ] || fail "$variant: the architect was told: $(cat "$case_dir/board.log")"
      continue
    fi
    # Expected: kept, the version before reading it as not passed.
    assert_contains "$hold" 'no pull request address is recorded for task-x1' "$variant: the hold names the missing address"
    { grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" && grep -qx 'state=error' "$case_dir/state/task-x1.fix-check"; } \
      || fail "$variant: the version before would not read the hold"
    assert_contains "$out" 'the hold on task-x1 stays: no pull request address is recorded for task-x1' "$variant: the handover says why"
    assert_equals 1 "$(grep -c . "$case_dir/board.log")" "$variant: one note to the architect"
    assert_contains "$(cat "$case_dir/board.log")" 'tell --to architect-repo The review rev-1@s1 of task-x1 was handed over, but no pull request address is recorded' \
      "$variant: the note says what is missing"
    assert_contains "$(cat "$case_dir/board.log")" '--id reviewhandover-rev-1-s1' "$variant: under its own id"
    assert_equals '[["handover",1]]' "$(jq -sc '[.[] | select(.event == "told") | [.about, .sent]]' "$case_dir/home/data/review-links.jsonl")" \
      "$variant: the delivery is recorded"
    out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 2>&1) && fail "$variant: a second handover of the review was taken: $out"
    assert_equals 1 "$(grep -c . "$case_dir/board.log")" "$variant: nobody is told again"
    # With the address recorded, the merge check judges the hold as before.
    printf 'pr=https://github.com/example/repo/pull/301\n' >> "$case_dir/state/task-x1.meta"
    fix_merge "$case_dir" 301
    expect_code 0 "$rc" "$variant: the merge check with the address recorded lifts the hold: $(cat "$case_dir/merge.err")"
  done
  pass "a handover with no pull request address recorded keeps the build's hold, says why, and tells the architect once"
}

test_new_scope_widens_the_check() {
  local case_dir out rc
  case_dir=$(FIX_FINDINGS='- critical: resume.txt counts a resumed piece twice' \
    fix_case fix-scope conversation $'R2.1: FIXED\nVERDICT: pass' \
    $'R2.1: FIXED\nSCOPE: other.txt drops the guard on empty input\nVERDICT: fail' \
    $'R2.1: FIXED\nSCOPE: clear\nVERDICT: pass')
  printf 'count each piece once\n' >> "$case_dir/wt/resume.txt"
  printf 'no guard\n' > "$case_dir/wt/other.txt"
  git -C "$case_dir/wt" add resume.txt other.txt
  git -C "$case_dir/wt" commit -q -m fix
  git -C "$case_dir/wt" update-ref refs/remotes/origin/main HEAD
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "an answer with no SCOPE line passed: $out"
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail 'a missing SCOPE line is not an error'
  assert_contains "$(cat "$case_dir/prompt.1")" 'The findings name these paths: resume.txt.' 'the prompt names the affected paths'
  assert_contains "$(cat "$case_dir/prompt.1")" 'which no finding names: other.txt.' 'and lists the new scope'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "a scope problem is not an error: $out"
  assert_contains "$(cat "$case_dir/home/data/task-x1/fix-check-1.md")" '- [ ] F2.2. new scope: other.txt drops the guard on empty input' \
    'a scope problem goes back as one more open finding'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'a scope problem refuses the merge'
  printf 'guard\n' > "$case_dir/wt/other.txt"
  git -C "$case_dir/wt" commit -q -am guard
  git -C "$case_dir/wt" update-ref refs/remotes/origin/main HEAD
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the clear scope did not pass: $out"
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "the merge goes ahead once the new scope is clear: $(cat "$case_dir/merge.err")"
  pass "fixes that change files the findings do not name are judged as new scope in the same check"
}

# fix_review_line <case_dir> <attempt>: a proven review of task-x1, at its
# pull request's head, with no findings handed over yet.
fix_review_line() {
  jq -cn --arg a "$2" --arg head "$(git -C "$1/wt" rev-parse HEAD)" '
    {v: 1, at: 1, attempt: $a, kind: "review", reviewer: {task: ($a | sub("@.*"; "")), harness: "pi", model: "gpt-6.2"},
     builder: "task-x1", candidates: ["task-x1"], spec: "acme/widgets#77", pr: "https://github.com/example/repo/pull/301",
     head: $head, round: null, link: "proven", why: null, instructed: true}' >> "$1/home/data/review-links.jsonl"
}

# A review of the build that is asked for besides the round's findings widens
# the correction check: the check waits for it, and a pass from before it was
# asked for stops counting; the merge stays closed until it is handed over.
test_a_required_review_widens_the_check() {
  local case_dir out rc
  case_dir=$(fix_case fix-widen-open conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  fix_review_line "$case_dir" rev-7@s1
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "a check ran while a review of the build was open: $out"
  assert_contains "$out" 'review(s) rev-7@s1 of the build are not yet handed over' 'the check says what it waits for'
  assert_absent "$case_dir/answers.n" 'the checker was not asked'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'the merge stays closed'
  assert_grep 'review rev-7@s1 by rev-7: its findings of round ? were never handed over' "$case_dir/merge.err" 'naming the review'

  case_dir=$(fix_case fix-widen-later conversation "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'the check did not pass'
  fix_review_line "$case_dir" rev-8@s1
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'a pass from before a required review does not open the merge'
  assert_grep 'review rev-8@s1 by rev-8: its findings of round ? were never handed over' "$case_dir/merge.err" 'the review is named'
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "proof says clear with a review asked for after the pass: $out"
  assert_contains "$out" 'a review of the build was asked for after the check that passed' 'and the pass stops counting'
  assert_no_grep '^demoted=' "$case_dir/state/task-x1.fix-check" 'a proven pass whose scope widened is not demoted'
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail 'the version before is not held'
  pass "a review of the build asked for besides the round widens the correction check: the check waits for it, an earlier pass stops counting, and the merge stays closed"
}

# The new paths together keep what was stricter before: one list refuses a
# reviewer that is not independent; a stopped build stays stopped when a
# widening review is open, and its escalation is not sent again; the light
# level still refuses a second round handed over as one list.
test_new_paths_keep_stops_levels_and_gates() {
  local case_dir out rc
  # One list holding a review by the build's own maker.
  case_dir=$(review_link_case gates-not-independent)
  review_round_line "$case_dir" rev-1@s1 1
  jq -cn --arg head "$(cat "$case_dir/github-head")" '
    {v: 1, at: 1, attempt: "rev-2@s1", kind: "review", reviewer: {task: "rev-2", harness: "claude", model: "claude-sonnet-5-5"},
     builder: "task-x1", candidates: ["task-x1"], spec: null, pr: "https://github.com/example/repo/pull/301",
     head: $head, round: 1, link: "not-independent", why: "the reviewer runs claude-sonnet-5-5, from anthropic", instructed: true}' \
    >> "$case_dir/home/data/review-links.jsonl"
  printf '%s\n' '- a log line is noisy' > "$case_dir/findings.md"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 --review rev-2 2>&1) && fail "one list took a review that is not independent: $out"
  assert_contains "$out" 'review rev-2@s1 is not independent of task-x1' 'the list refuses it, naming it'
  [ ! -e "$case_dir/home/data/task-x1/review-1.md" ] || fail 'the refused list wrote a round'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'and the merge stays closed'

  # A stopped build with a widening review open: still stopped, asked once.
  case_dir=$(fix_case gates-stopped conversation "$FIX_FAIL" "$FIX_FAIL")
  board_ask_stub "$case_dir"
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'stopped: the first failed check is not an error'
  fix_push "$case_dir" 'count a resumed piece once too'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'stopped: the second failed check is not an error'
  fix_review_line "$case_dir" rev-9@s1
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "stopped: a stopped build took a check: $out"
  assert_contains "$out" 'stopped after its second failed fix check' 'stopped: the stop wins over the widening'
  assert_equals 1 "$(grep -c . "$case_dir/board.asked")" 'stopped: the escalation is not sent again'
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-9 2>&1) && fail "stopped: a stopped build took another round: $out"
  assert_absent "$case_dir/home/data/task-x1/review-3.md" 'stopped: no round is handed over past the stop'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'stopped: the merge stays closed'

  # The light level: a second round is refused even as one list.
  case_dir=$(review_link_case gates-light)
  printf 'spec=acme/widgets#42\n' >> "$case_dir/state/task-x1.meta"
  jq -n '{v: 1, order: {}, moves: [{id: "l", kind: "level", spec: "acme/widgets#42", project: "acme/widgets", state: "received", seq: 1, value: "light"}]}' > "$case_dir/state/moves.json"
  review_round_line "$case_dir" rev-1@s1 1
  printf '%s\n' '- a log line is noisy' > "$case_dir/findings.md"
  fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 >/dev/null 2>&1 || fail 'light: round one was not taken'
  review_round_line "$case_dir" rev-2@s1 2
  review_round_line "$case_dir" rev-3@s1 2
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-2 --review rev-3 2>&1) && fail "light: a second round was taken as one list: $out"
  assert_contains "$out" 'light' 'light: the level refuses it'
  pass "one list refuses a reviewer that is not independent, a stop outlasts a widening review and is asked once, and the light level refuses a second round given as one list"
}

# The two-failed-checks replay: the second failure stops the build and asks
# the architect once, with the whole outstanding list and the full head; the
# delivery is recorded with the Bridge's number for the question and named at
# the merge check. A failed send is tried again until it is delivered, and a
# send the Bridge took before a restart cut off its receipt asks nothing twice.
FIX2_FAIL=$'R2.1: NOT FIXED - a resumed piece is still counted twice\nR2.2: NOT FIXED - the lock is never released\nSCOPE: clear\nVERDICT: fail'
test_two_failures_escalate_once() {
  local case_dir out rc head variant full
  for variant in delivered failed restart lost; do
    case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a crashed worker keeps the lock' \
      fix_case "fix-escalate-$variant" conversation "$FIX2_FAIL" "$FIX2_FAIL")
    board_ask_stub "$case_dir"
    [ "$variant" != failed ] || touch "$case_dir/board.fail"
    [ "$variant" != lost ] || touch "$case_dir/board.lose"
    fix_push "$case_dir" 'count each piece once'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the first failed check is not an error"
    fix_push "$case_dir" 'count a resumed piece once too'
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: the second failed check is not an error: $out"
    grep -qx 'state=stopped' "$case_dir/state/task-x1.fix-check" || fail "$variant: the build did not stop"
    grep -qx 'escalation=fixcheck-task-x1-r2-2' "$case_dir/state/task-x1.fix-check" || fail "$variant: the escalation is not recorded"
    # What reaches the architect: the whole question, every outstanding finding
    # and the full head, not only its first line.
    full=$(cat "$case_dir/board.full")
    assert_contains "$full" "ask --from fm-home --to architect-widgets --id fixcheck-task-x1-r2-2 The build task-x1 stopped" "$variant: one question to the spec's architect"
    assert_contains "$full" "Outstanding at head $head of https://github.com/example/repo/pull/301:" "$variant: the question carries the full head"
    assert_contains "$full" '- [ ] F2.1. resume can double-count a piece (not fixed: a resumed piece is still counted twice)' "$variant: and the first outstanding finding"
    assert_contains "$full" '- [ ] F2.2. a crashed worker keeps the lock (not fixed: the lock is never released)' "$variant: and the second"
    # shellcheck disable=SC2016 # The backticks are literal text.
    assert_contains "$full" 'one line per finding you accept, `ACCEPT <id>` for the whole finding or `ACCEPT <id> PART: <the part>`' "$variant: and how to accept one"
    case "$variant" in
      failed)
        assert_contains "$out" 'could not be sent' 'failed: the stop says the question was not sent'
        grep -q '^escalation_failed=.' "$case_dir/state/task-x1.fix-check" || fail 'failed: the failed send is not recorded'
        assert_grep 'board-tell fixcheck-task-x1-r2-2: the question to architect-widgets could not be sent' "$case_dir/state/.wake-queue" 'failed: firstmate is woken'
        assert_grep 'run bin/fm-session-runner.sh escalate task-x1' "$case_dir/state/.wake-queue" 'failed: with the command that sends it'
        fix_merge "$case_dir" 301
        assert_grep 'was not delivered' "$case_dir/merge.err" 'failed: the refusal says it was not delivered'
        # A later pass, once its wait is over, tries again; the Bridge is
        # still down, so it is still not delivered.
        sed -i.bak 's/^escalation_retry_at=.*/escalation_retry_at=0/' "$case_dir/state/task-x1.fix-check"
        fix_runner "$case_dir" tick >/dev/null 2>&1 || true
        grep -qx 'escalation_tries=2' "$case_dir/state/task-x1.fix-check" || fail 'failed: a later pass did not try again'
        # The cause clears: the next try delivers it, with the same id.
        rm -f "$case_dir/board.fail"
        out=$(fix_runner "$case_dir" escalate task-x1 2>&1) || fail "failed: escalate did not deliver it: $out"
        assert_contains "$out" 'fixcheck-task-x1-r2-2 is delivered to architect-widgets' 'failed: escalate says it is delivered'
        ;;
      restart)
        # The Bridge took the question, then a restart lost the local record
        # of it: the next pass sends the same id, and the Bridge asks nothing twice.
        sed -i.bak -e 's/^escalation_sent=.*/escalation_sent=/' -e 's/^asked=.*/asked=/' "$case_dir/state/task-x1.fix-check"
        fix_merge "$case_dir" 301
        assert_grep 'is not yet sent' "$case_dir/merge.err" 'restart: the refusal says the question is not sent'
        fix_runner "$case_dir" tick >/dev/null 2>&1 || true
        ;;
      lost)
        # The Bridge took it but its answer was lost: not delivered as far as
        # this home knows, so it is sent again, under the same id.
        grep -q '^escalation_failed=.' "$case_dir/state/task-x1.fix-check" || fail 'lost: a lost answer counted as delivered'
        sed -i.bak 's/^escalation_retry_at=.*/escalation_retry_at=0/' "$case_dir/state/task-x1.fix-check"
        fix_runner "$case_dir" tick >/dev/null 2>&1 || true
        ;;
    esac
    grep -qx 'asked=fixcheck-task-x1-r2-2@architect-widgets#7' "$case_dir/state/task-x1.fix-check" || fail "$variant: the delivery and the Bridge's number are not recorded: $(cat "$case_dir/state/task-x1.fix-check")"
    assert_equals 1 "$(grep -c . "$case_dir/board.asked")" "$variant: the Bridge was asked one question"
    # Every try, the failed ones too, sent the same question id, and its
    # delivery is recorded once.
    assert_equals 0 "$(grep '^ask ' "$case_dir/board.log" | grep -vc -- '--id fixcheck-task-x1-r2-2 ' || true)" "$variant: every try used the same question id"
    assert_equals 1 "$(sed -n 's/^asked=//p' "$case_dir/state/task-x1.fix-check" | tr ',' '\n' | grep -c .)" "$variant: the delivery is recorded once"
    assert_contains "$(cat "$case_dir/home/data/task-x1/fix-check/escalation-2-2.out")" 'exit 0' "$variant: the command's output is kept"
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$variant: a stopped build's merge is refused"
    assert_grep 'its architect was asked (fixcheck-task-x1-r2-2, delivered to architect-widgets at' "$case_dir/merge.err" "$variant: the refusal names the delivered question"
    # Nothing is sent again once delivered: not by another fix-check command, not by a pass.
    out=$(grep -c . "$case_dir/board.log")
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 && fail "$variant: a stopped build took a third check"
    fix_runner "$case_dir" tick >/dev/null 2>&1 || true
    assert_equals "$out" "$(grep -c . "$case_dir/board.log")" "$variant: a delivered question is not sent again"
  done
  pass "two failed fix checks stop the build and ask its architect once, with every outstanding finding and the full head; a failed or cut-off send is tried again until delivered, and the Bridge is never asked twice"
}

# review_round_line <case_dir> <attempt> <round> [findings-round]: a proven
# review of task-x1 for that round.
review_round_line() {
  jq -cn --arg a "$2" --argjson r "$3" --arg head "$(cat "$1/github-head")" '
    {v: 1, at: 1, attempt: $a, kind: "review", reviewer: {task: ($a | sub("@.*"; "")), harness: "pi", model: "gpt-6.2"},
     builder: "task-x1", candidates: ["task-x1"], spec: null, pr: "https://github.com/example/repo/pull/301",
     head: $head, round: $r, link: "proven", why: null}' >> "$1/home/data/review-links.jsonl"
}

test_one_list_per_round() {
  local case_dir out rc inbox
  case_dir=$(review_link_case one-list)
  : > "$case_dir/home/config/fleet-ledger"
  review_round_line "$case_dir" rev-1@s1 1
  review_round_line "$case_dir" rev-2@s1 1
  review_round_line "$case_dir" rev-3@s1 1
  printf '%s\n' '- a log line is noisy' '- critical: a name hides a race' '- the retry has no limit' > "$case_dir/findings.md"
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" 2>&1) && fail "three reviews of one round were handed over as if one"
  assert_contains "$out" 'more than one review not yet handed over' 'open reviews of a round are refused without naming them'
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-3 2>&1) && fail 'naming only the latest review left two out'
  assert_contains "$out" 'also has review(s) rev-1@s1 rev-2@s1 not yet handed over' 'naming only the latest is refused, naming the others'
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 --review rev-3 2>&1) && fail 'a review of the round was left out'
  assert_contains "$out" 'also has review(s) rev-2@s1 not yet handed over' 'leaving any review out is refused'
  [ ! -e "$case_dir/home/data/task-x1/review-1.md" ] || fail 'a refused handover wrote a round'
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-1 --review rev-2 --review rev-3 2>&1) || fail "the one list was not taken: $out"
  assert_equals '[["rev-1@s1",1,"rev-3@s1"],["rev-2@s1",1,"rev-3@s1"],["rev-3@s1",1,"rev-3@s1"]]' \
    "$(jq -sc '[.[] | select(.event == "findings") | [.attempt, .round, .list]]' "$case_dir/home/data/review-links.jsonl")" \
    'every review is closed by the one list'
  assert_equals '[["rev-1@s1",null,"rev-3@s1",3],["rev-2@s1",null,"rev-3@s1",3],["rev-3@s1",["rev-1@s1","rev-2@s1"],"rev-3@s1",3]]' \
    "$(jq -sc '[.[] | select(.event == "review.findings") | [.attempt, .joined, .list, .to_fix]]' "$case_dir/state/fleet-ledger.jsonl")" \
    'one review.findings per review, the list naming the reviews it joined'
  # The same builder receives the one list, with every finding, once.
  inbox=$(find "$case_dir/state/task-x1.inbox" -maxdepth 1 -name '*.msg' | sort)
  assert_equals 1 "$(printf '%s\n' "$inbox" | grep -c .)" 'one message to the builder'
  out=$(cat "$inbox")
  assert_contains "$out" 'Review round 1 of your build, one list from rev-1@s1 rev-2@s1 rev-3@s1' 'the message says it is one list from every review'
  assert_contains "$out" '- [ ] R1.1. a log line is noisy' 'with the first finding'
  assert_contains "$out" '- [ ] R1.2. critical: a name hides a race' 'the second'
  assert_contains "$out" '- [ ] R1.3. the retry has no limit' 'and the third'
  assert_equals "\"${inbox##*/}\"" "$(jq -sc '[.[] | select(.event == "findings") | .delivered] | unique | .[0]' "$case_dir/home/data/review-links.jsonl")" \
    'the delivery is recorded with the handover'
  # A review of round one that arrives after round one was handed over.
  review_round_line "$case_dir" rev-4@s1 1
  out=$(fix_runner "$case_dir" review task-x1 "$case_dir/findings.md" --review rev-4 2>&1) && fail "a late review opened a second list for its round: $out"
  assert_contains "$out" 'judged round 1 of task-x1, which was already handed over from rev-1@s1, rev-2@s1, rev-3@s1' 'the late review is refused, naming the handover'
  [ ! -e "$case_dir/home/data/task-x1/review-2.md" ] || fail 'the late review opened round two'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'the late review, never handed over, keeps the merge closed'
  assert_grep 'review rev-4@s1 by rev-4: its findings of round 1 were never handed over' "$case_dir/merge.err" 'and an earlier review left without findings would too'
  pass "a round's reviews go to the same builder as one delivered list naming every review, each review gets its own record, and a late review of a handed-over round is refused"
}

# Item 3 (bin/fm-review-proof-lib.sh "THE VERDICT"): the merge check shows each
# critical finding Fixed, Accepted or Blocked at the pull request's head, and
# merges only when none is Blocked.
FIX3_FAIL=$'R2.1: NOT FIXED - still counts twice\nR2.2: NOT FIXED - no timeout\nR2.3: NOT FIXED - still leaks\nSCOPE: clear\nVERDICT: fail'
FIX3_PASS=$'R2.2: FIXED\nR2.3: FIXED\nSCOPE: clear\nVERDICT: pass'

# verdict_line <case_dir> <finding>: that finding's line of the last refusal or merge.
verdict_line() {
  cat "$1/merge.err" "$1/merge.out" 2>/dev/null | sed -n "s/^  \($2\)	/\1	/p" | tail -n 1
}

# fake_bridge <case_dir>: a stand-in Bridge on 127.0.0.1 that serves the
# question records in <case_dir>/bridge/<n>.json at /api/mail/questions/<n>,
# named as the home's Bridge in config/bridge-chat. It stops with
# fake_bridge_stop, or by itself after ten minutes or once its folder is gone.
fake_bridge() {
  local i
  mkdir -p "$1/bridge"
  rm -f "$1/bridge.port"
  python3 -I - "$1/bridge" > "$1/bridge.port" 2>"$1/bridge.err" <<'PY' &
import http.server, os, sys, time
root = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        n = self.path.rsplit("/", 1)[-1]
        path = os.path.join(root, n + ".json")
        if not self.path.startswith("/api/mail/questions/") or not n.isdigit() or not os.path.isfile(path):
            self.send_response(404)
            self.end_headers()
            return
        with open(path, "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.timeout = 1
end = time.time() + 600
while time.time() < end and os.path.isdir(root):
    server.handle_request()
PY
  printf '%s\n' "$!" > "$1/bridge.pid"
  for ((i=0; i<600; i++)); do [ ! -s "$1/bridge.port" ] || break; sleep 0.05; done
  [ -s "$1/bridge.port" ] || fail "the stand-in Bridge did not start: $(cat "$1/bridge.err" 2>/dev/null)"
  printf 'url=http://127.0.0.1:%s\n' "$(cat "$1/bridge.port")" > "$1/home/config/bridge-chat"
}
fake_bridge_stop() { kill "$(cat "$1/bridge.pid" 2>/dev/null)" 2>/dev/null || true; }

# bridge_reply <case_dir> <number> <to> <sender> <body> [<question-file>]:
# the Bridge's record of question <number>, asked by this home's roster id
# (fm-home) with the text of <question-file> (by default the build's stop
# escalation, as firstmate sent it), put to <to> and answered by <sender>
# with a reply that answers that question.
bridge_reply() {
  local qfile=${6:-$1/home/data/task-x1/fix-check/escalation-2-2.md}
  jq -cn --argjson id "$2" --arg to "$3" --arg s "$4" --arg b "$5" --arg q "$(cat "$qfile" 2>/dev/null)" \
    '{id: $id, state: "answered", sender: "fm-home", to: $to, body: $q,
      reply: {id: ($id * 10 + 1), sender: $s, body: $b, answers: $id}}' > "$1/bridge/$2.json"
}

# board_ask_stub <case_dir>: a board command whose `ask` takes each question
# id once, as the Bridge does, and prints the Bridge's number for it (7, 8, ...),
# also when asked again with the same id. Every call's whole text goes to
# board.full, its first line to board.log, and each question the Bridge took to
# board.asked. With board.fail present every call fails; with board.lose the
# Bridge takes the question but the answer is lost on the way back, once.
board_ask_stub() {
  printf 'climb-board-as=fm-home\n' > "$1/home/config/session-runner"
  cat > "$1/fakebin/board" <<'SH'
#!/usr/bin/env bash
printf '%s\n--\n' "$*" >> "$FM_TEST_CASE/board.full"
printf '%s\n' "$*" | head -n 1 >> "$FM_TEST_CASE/board.log"
[ ! -e "$FM_TEST_CASE/board.fail" ] || exit 3
if [ "$1" = ask ]; then
  id='' to=''
  args=("$@")
  for ((i=0; i<${#args[@]}; i++)); do
    case "${args[$i]}" in --id) id=${args[$((i+1))]} ;; --to) to=${args[$((i+1))]} ;; esac
  done
  n=$(awk -v id="$id" '$1 == id { print $2 }' "$FM_TEST_CASE/board.asked" 2>/dev/null)
  if [ -z "$n" ]; then
    n=$(( $(wc -l < "$FM_TEST_CASE/board.asked" 2>/dev/null || echo 0) + 7 ))
    printf '%s %s\n' "$id" "$n" >> "$FM_TEST_CASE/board.asked"
  fi
  if [ -e "$FM_TEST_CASE/board.lose" ]; then rm -f "$FM_TEST_CASE/board.lose"; exit 4; fi
  printf 'question sender id: %s (pass --id %s on a retry)\n' "$id" "$id"
  printf 'question #%s asked of %s; it expires at 2026-12-31T00:00:00Z\n' "$n" "$to"
fi
SH
  chmod +x "$1/fakebin/board"
}

test_merge_shows_fixed_accepted_or_blocked() {
  local case_dir out rc head ruling sum base answer
  local good forge_link=https://github.com/acme/widgets/issues/77#issuecomment-9
  case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a timed-out write keeps per-process reservations\n- critical: the sweep leaks a handle' \
    fix_case verdict-mixed conversation "$FIX3_FAIL" "$FIX3_FAIL" "$FIX3_PASS" "$FIX3_PASS")
  board_ask_stub "$case_dir"
  fake_bridge "$case_dir"
  ruling=$case_dir/ruling.md
  # A repeated failure stops the build, and its question to the architect is
  # delivered, the Bridge's number for it kept as the receipt.
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'the first failed check is not an error'
  fix_push "$case_dir" 'count a resumed piece once too'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'the second failed check is not an error'
  grep -qx 'state=stopped' "$case_dir/state/task-x1.fix-check" || fail 'two failures did not stop the build'
  grep -qx 'asked=fixcheck-task-x1-r2-2@architect-widgets#7' "$case_dir/state/task-x1.fix-check" || fail 'the delivered question is not recorded with its number'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'a stopped build is refused'
  assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\tthe check stopped after its second failure' 'a repeated failure is Blocked'

  # A planted ruling, written into the build's data without the command, with
  # every field a real one has: still Blocked.
  printf '%s\n' round=2 "base=$(sed -n 's/^base=//p' "$case_dir/state/task-x1.fix-check")" 'ruling=https://board.example/cards/42' \
    by=architect-widgets answer_to=fixcheck-task-x1-r2-2 reply=71 reply_sum=0 \
    "entry=R2.1	deferred	https://issues.example/acme/widgets/90		moved to its own spec	a resume can still count twice	widgets team	https://issues.example/acme/widgets/90" \
    > "$case_dir/home/data/task-x1/fix-ruling"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'a planted ruling does not open the merge'
  assert_contains "$(verdict_line "$case_dir" R2.1)" 'excused whole, but the ruling on file was not recorded by firstmate' 'a planted ruling stays Blocked'
  rm -f "$case_dir/home/data/task-x1/fix-ruling"

  # What the command refuses, storing nothing: an answer the Bridge does not
  # hold yet, a builder's answer in the architect's place, an answer that does
  # not name the finding, a mailbox name alone, another mailbox, a question
  # firstmate never asked, an entry with no residual risk.
  good=$'Ruling: '"$forge_link"$'\nBy: architect-widgets\nAnswer-to: fixcheck-task-x1-r2-2'
  local entry1=$'\nR2.1 | deferred https://issues.example/90 | whole | moved | risk: r | owner: o'
  local -a bad=("$good$entry1" "$good$entry1" "$good$entry1"
    $'Ruling: https://board.example/cards/42\nBy: architect-widgets'"$entry1"
    "${good/By: architect-widgets/By: architect-other}$entry1"
    "${good/fixcheck-task-x1-r2-2/fixcheck-task-x1-r2-1}$entry1"
    "$good"$'\nR2.1 | deferred https://issues.example/90 | whole | moved | owner: o'
    "$good$entry1" "$good$entry1" "$good$entry1"
    "$good"$'\nR2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: someone else'
    "$good"$'\nR2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: widgets team')
  local -a why=('has no answer from architect-widgets on the Bridge' 'has no answer from architect-widgets on the Bridge'
    'does not name R2.1' 'a mailbox name alone proves nothing' 'but fixcheck-task-x1-r2-2 was asked of architect-widgets'
    'which is no question firstmate delivered' 'R2.1 has no residual risk'
    'names R2.1 on a line that does not accept it' 'accepts only part of R2.1 (the resume path), not the whole'
    'names R2.1 on a line that does not accept it'
    'states the owner for R2.1 as "widgets team", not the ruling'"'"'s "someone else"'
    'does not state the reason for R2.1')
  local i
  for i in "${!bad[@]}"; do
    case "$i" in
      0) bridge_reply "$case_dir" 7 architect-widgets architect-widgets ''
         jq -c '.state = "waiting" | .reply = null' "$case_dir/bridge/7.json" > "$case_dir/bridge/7.tmp" && mv "$case_dir/bridge/7.tmp" "$case_dir/bridge/7.json" ;;
      1) bridge_reply "$case_dir" 7 architect-widgets task-x1 'R2.1 is accepted, deferred to issue 90' ;;
      2) bridge_reply "$case_dir" 7 architect-widgets architect-widgets 'R2.2 can wait; the rest must be fixed' ;;
      3) answer=$'ACCEPT F2.1\nReason: moved to its own spec\nRisk: a resume can still count twice\nOwner: widgets team\nFollow-up: https://issues.example/acme/widgets/90\n\nACCEPT F2.2 PART: per-process reservations\nReason: they move with the lock\nRisk: reservations outlive a crash\nOwner: widgets team\nFollow-up: https://issues.example/acme/widgets/91\n\nFix the rest.'
         bridge_reply "$case_dir" 7 architect-widgets architect-widgets "$answer" ;;
      # The architect's own answer, but it rejects the finding, accepts only a
      # part of it, or accepts it and takes it back: none accepts it whole.
      7) bridge_reply "$case_dir" 7 architect-widgets architect-widgets $'ACCEPT R2.2 PART: per-process reservations\nR2.1 is not accepted; fix it.' ;;
      8) bridge_reply "$case_dir" 7 architect-widgets architect-widgets 'ACCEPT R2.1 PART: the resume path' ;;
      9) bridge_reply "$case_dir" 7 architect-widgets architect-widgets $'ACCEPT R2.1\nOn second thought, R2.1 must be fixed.' ;;
      # The architect accepts it, but the ruling's terms are not the answer's,
      # or the answer states none: the ruling file's own text is no approval.
      10) bridge_reply "$case_dir" 7 architect-widgets architect-widgets "$answer" ;;
      11) bridge_reply "$case_dir" 7 architect-widgets architect-widgets 'ACCEPT R2.1' ;;
    esac
    printf '%s\n' "${bad[$i]}" > "$ruling"
    out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "refused ruling $i was taken: $out"
    assert_contains "$out" "${why[$i]}" "the refusal says why: $out"
    assert_contains "$out" 'nothing was stored' 'and that nothing was stored'
    assert_absent "$case_dir/home/data/task-x1/fix-ruling" "refused ruling $i stored nothing"
  done
  bridge_reply "$case_dir" 7 architect-widgets architect-widgets "$answer"

  # The question the ruling rests on must be firstmate's own escalation. A
  # planted receipt: firstmate's record of the delivered question is pointed
  # at question #9, which the same architect answered with the same ACCEPT
  # lines, but which is not this build's escalation (another build's stop,
  # with another head and list). Expected: refused, storing nothing, because
  # question #9's text holds neither this escalation's head nor its list.
  printf 'The build task-x9 stopped.\n\nOutstanding at head %s of https://github.com/example/repo/pull/309:\n\n- [ ] F2.1. another build\n\nAnswer-to: fixcheck-task-x1-r2-2\n' \
    "$(printf '9%.0s' $(seq 40))" > "$case_dir/other-question.md"
  bridge_reply "$case_dir" 9 architect-widgets architect-widgets "$answer" "$case_dir/other-question.md"
  sed -i.bak 's/^asked=fixcheck-task-x1-r2-2@architect-widgets#7$/asked=fixcheck-task-x1-r2-2@architect-widgets#9/' "$case_dir/state/task-x1.fix-check"
  printf '%s\n' "$good" \
    'R2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: widgets team' > "$ruling"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "a ruling resting on a planted question number was taken: $out"
  assert_contains "$out" "question #9 on the Bridge is not firstmate's escalation fixcheck-task-x1-r2-2: its text does not hold the head" 'the planted number is refused for its text'
  assert_absent "$case_dir/home/data/task-x1/fix-ruling" 'the planted number stored nothing'
  # The same question #9 asked by someone else than firstmate, or answered by
  # a reply to another question, is refused the same way.
  jq -c '.body = $b' --arg b "$(cat "$case_dir/home/data/task-x1/fix-check/escalation-2-2.md")" "$case_dir/bridge/9.json" > "$case_dir/bridge/9.tmp"
  jq -c '.sender = "task-x1"' "$case_dir/bridge/9.tmp" > "$case_dir/bridge/9.json"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "a question asked by the builder was taken: $out"
  assert_contains "$out" 'it was asked by task-x1, not by firstmate (fm-home)' 'a question the builder asked is refused'
  jq -c '.reply.answers = 3' "$case_dir/bridge/9.tmp" > "$case_dir/bridge/9.json"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "a reply to another question was taken: $out"
  assert_contains "$out" 'does not answer it (it answers 3)' 'a reply to another question is refused'
  # One fact changed: the receipt is the real escalation's number, #7, which
  # the architect answered with the same lines. Expected: recorded, and R2.1
  # Accepted at the merge check, because #7 is firstmate's own question with
  # this escalation's head and list.
  sed -i.bak 's/^asked=fixcheck-task-x1-r2-2@architect-widgets#9$/asked=fixcheck-task-x1-r2-2@architect-widgets#7/' "$case_dir/state/task-x1.fix-check"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "the ruling on the real escalation was refused: $out"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) || true
  assert_contains "$out" $'R2.1\tAccepted\t' 'resting on the real escalation, R2.1 is Accepted'
  rm -f "$case_dir/home/data/task-x1/fix-ruling"
  sed -i.bak '/^ruling_sum=/d' "$case_dir/state/task-x1.fix-check"

  # Mixed rulings, written up on the spec's issue (a forge link, which proves
  # nothing by itself) and resting on the architect's own answer on the
  # Bridge: R2.1 accepted whole, R2.2 accepted in part with the rest to be
  # fixed, R2.3 not named.
  printf '%s\n' "$good" \
    'R2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: widgets team' \
    'R2.2 | settled abc123 | part: per-process reservations | they move with the lock | risk: reservations outlive a crash | owner: widgets team | follow-up: https://issues.example/acme/widgets/91' \
    > "$ruling"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "the ruling was refused: $out"
  assert_contains "$out" 'its findings show Accepted, answering fixcheck-task-x1-r2-2 by architect-widgets' 'the command says it accepts'
  grep -q '^ruling_sum=[0-9a-f]\{64\}$' "$case_dir/state/task-x1.fix-check" || fail 'the ruling is not summed in the record'
  grep -qx 'reply=71' "$case_dir/home/data/task-x1/fix-ruling" || fail "the architect's answer the ruling rests on is not recorded"
  # The answer on the Bridge changes after the ruling was recorded: Blocked
  # until the ruling is recorded again from what the architect now says.
  bridge_reply "$case_dir" 7 architect-widgets architect-widgets "$answer Also R2.3."
  fix_merge "$case_dir" 301
  assert_contains "$(verdict_line "$case_dir" R2.1)" "the architect's answer on the Bridge is not the one the ruling was recorded from" 'a changed answer stays Blocked'
  bridge_reply "$case_dir" 7 architect-widgets architect-widgets "$answer"
  # The Bridge cannot be read at the merge check: Blocked, never assumed.
  fake_bridge_stop "$case_dir"
  fix_merge "$case_dir" 301
  assert_contains "$(verdict_line "$case_dir" R2.1)" 'could not be read from the Bridge' 'an unreadable Bridge leaves the finding Blocked'
  fake_bridge "$case_dir"
  # Edited after it was recorded: Blocked.
  cp "$case_dir/home/data/task-x1/fix-ruling" "$case_dir/ruling.kept"
  sed -i.bak 's/widgets team/someone else/' "$case_dir/home/data/task-x1/fix-ruling"
  fix_merge "$case_dir" 301
  assert_contains "$(verdict_line "$case_dir" R2.1)" 'the ruling on file is not the one firstmate recorded' 'an edited ruling stays Blocked'
  cp "$case_dir/ruling.kept" "$case_dir/home/data/task-x1/fix-ruling"
  # The one more check passes the rest at a new head.
  fix_push "$case_dir" 'release reservations; close the handle'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the granted check did not pass: $out"
  assert_not_contains "$(cat "$case_dir/prompt.3")" 'R2.1:' 'the finding accepted whole is not judged'
  # A stale ruling: given for another base than the check's.
  base=$(sed -n 's/^base=//p' "$case_dir/state/task-x1.fix-check")
  sed -i.bak "s/^base=.*/base=$(git -C "$case_dir/wt" rev-parse HEAD)/" "$case_dir/home/data/task-x1/fix-ruling"
  sum=$(sed -n 's/^ruling_sum=//p' "$case_dir/state/task-x1.fix-check")
  fix_merge "$case_dir" 301
  assert_contains "$(verdict_line "$case_dir" R2.1)" 'given for another round or base' 'a stale ruling stays Blocked'
  cp "$case_dir/ruling.kept" "$case_dir/home/data/task-x1/fix-ruling"
  # A changed head: the pass holds only for its own.
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  fix_push "$case_dir" 'one more change'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'a push after the pass refuses the merge'
  assert_contains "$(verdict_line "$case_dir" R2.3)" "it passed at $head, but the pull request is at $(git -C "$case_dir/wt" rev-parse HEAD)" 'a pass at an old head is Blocked'
  assert_no_grep '^demoted=' "$case_dir/state/task-x1.fix-check" 'a pass proven for its own head is not demoted'
  { grep -qx 'held_state=pass' "$case_dir/state/task-x1.fix-check" && grep -qx 'state=error' "$case_dir/state/task-x1.fix-check"; } \
    || fail 'the refused pass is not held, so the version before would merge the new head'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "the check at the new head did not pass: $out"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) || fail "proof says blocked: $out"
  assert_contains "$out" $'R2.1\tAccepted\taccepted whole: reason: moved to its own spec; risk: a resume can still count twice; owner: widgets team; follow-up: https://issues.example/acme/widgets/90; decision: question #7, reply #71 from architect-widgets on the Bridge' 'proof shows the accepted finding as the architect stated it'
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "the merge goes ahead with every finding Fixed or Accepted: $(cat "$case_dir/merge.err")"
  assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tAccepted\t' 'R2.1 is Accepted, not Fixed'
  assert_contains "$(verdict_line "$case_dir" R2.2)" $'R2.2\tFixed, Accepted in part\tfixed by the pass at this head; accepted in part (per-process reservations)' 'R2.2 is fixed with a part accepted'
  assert_contains "$(verdict_line "$case_dir" R2.3)" $'R2.3\tFixed\t' 'R2.3 is Fixed'
  assert_grep "match-head-commit $head" "$case_dir/gh.log" 'at the head the check passed on'
  [ "$sum" = "$(sed -n 's/^ruling_sum=//p' "$case_dir/state/task-x1.fix-check")" ] || fail 'the ruling sum moved'
  # The cases below go on judging this same pull request, so its evidence is
  # put back as not yet landed (a landed pull request's evidence is history).
  jq -c 'select(.event != "landed")' "$case_dir/home/data/review-links.jsonl" > "$case_dir/links.tmp"
  mv "$case_dir/links.tmp" "$case_dir/home/data/review-links.jsonl"
  # The pass holds only for the scope its checker saw. A new ruling that no
  # longer narrows R2.2 does not turn R2.2's partial pass into a whole one.
  printf '%s\n' "$good" \
    'R2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: widgets team' \
    > "$ruling"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "the narrower ruling was refused: $out"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "proof says clear after the ruling changed: $out"
  assert_contains "$out" $'R2.2\tBlocked\tthe ruling that narrows the check changed after the check that passed at' 'a pass under another ruling is Blocked'
  assert_contains "$out" $'R2.3\tBlocked\tthe ruling that narrows the check changed' 'every finding of that pass is'
  # Nor does a pass survive an edit to the findings it judged.
  cp "$case_dir/ruling.kept" "$case_dir/home/data/task-x1/fix-ruling"
  sed -i.bak "s/^ruling_sum=.*/ruling_sum=$sum/" "$case_dir/state/task-x1.fix-check"
  sed -i.bak 's/the sweep leaks a handle/the sweep leaks a handle and a socket/' "$case_dir/home/data/task-x1/review-2.md"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "proof says clear after the findings changed: $out"
  assert_contains "$out" $'R2.3\tBlocked\tthe round'"'"'s findings changed after the check that passed at' 'a pass of other findings is Blocked'
  # Nor does a pass that recorded no scope at all (its findings line as an
  # earlier version wrote it, with only the answer's checksum).
  cp "$case_dir/home/data/task-x1/review-2.md.bak" "$case_dir/home/data/task-x1/review-2.md"
  fix_runner "$case_dir" proof task-x1 >/dev/null 2>&1 || fail 'the restored findings and ruling do not clear again'
  out=$(jq -c 'select(.event == "findings")' "$case_dir/home/data/review-links.jsonl" | tail -n 1 \
    | jq -c 'del(.findings_sum, .ruling_sum, .checked, .reviews)')
  printf '%s\n' "$out" >> "$case_dir/home/data/review-links.jsonl"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "proof says clear for a pass with no scope: $out"
  assert_contains "$out" $'R2.3\tBlocked\tthe pass at '"$head"' records no scope' 'a pass with no recorded scope is Blocked'
  fake_bridge_stop "$case_dir"

  # A ruling with no authority still narrows the check, as before, but its
  # findings stay Blocked.
  case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a timed-out write keeps per-process reservations' \
    fix_case verdict-narrow conversation $'R2.1: NOT FIXED - still counts twice\nR2.2: NOT FIXED - no timeout\nSCOPE: clear\nVERDICT: fail' $'R2.2: FIXED\nSCOPE: clear\nVERDICT: pass')
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'narrow: the failed check is not an error'
  printf '%s\n' 'Ruling: https://board.example/cards/7' 'R2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved' > "$ruling"
  out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "narrow: the ruling was refused: $out"
  assert_contains "$out" 'the findings it excuses stay Blocked' 'narrow: the command says so'
  fix_push "$case_dir" 'release reservations'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'narrow: the check did not pass'
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'narrow: a finding excused with no authority keeps the merge closed'
  assert_contains "$(verdict_line "$case_dir" R2.1)" 'excused whole, but the ruling answers no question firstmate asked the architect' 'narrow: R2.1 is Blocked'
  assert_contains "$(verdict_line "$case_dir" R2.2)" $'R2.2\tFixed' 'narrow: R2.2 is Fixed'
  # The version before reads only required= and state=, and would merge a
  # pass: the refusal holds the record so it refuses too, and lifts the hold
  # itself once every finding is Fixed or Accepted.
  { grep -qx 'required=1' "$case_dir/state/task-x1.fix-check" && grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" \
    && grep -q '^proof_hold=verdict: R2.1 Blocked' "$case_dir/state/task-x1.fix-check" && grep -qx 'held_state=pass' "$case_dir/state/task-x1.fix-check"; } \
    || fail "narrow: the refusal is not held for the version before: $(cat "$case_dir/state/task-x1.fix-check")"
  out=$(fix_runner "$case_dir" proof task-x1 2>&1) && fail "narrow: proof says clear under the hold: $out"
  assert_contains "$out" $'R2.2\tFixed' 'narrow: this version still reads the pass through the hold'
  # The next merge check keeps the hold while it judges the verdict again: the
  # record never shows the version before a pass at any forge read on the way
  # (where an interruption could leave it), and is still held after.
  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh.real"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
cat "$FM_TEST_CASE/state/task-x1.fix-check" >> "$FM_TEST_CASE/record.seen"
printf -- '--\n' >> "$FM_TEST_CASE/record.seen"
exec "$(dirname "$0")/gh.real" "$@"
SH
  chmod +x "$case_dir/fakebin/gh"
  FM_TEST_CASE=$case_dir fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'narrow: the second merge check refuses too'
  [ -s "$case_dir/record.seen" ] || fail 'narrow: the forge was not read during the merge check'
  ! grep -qx 'state=pass' "$case_dir/record.seen" || fail 'narrow: the hold is lifted before the verdict is judged again'
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail 'narrow: the hold is gone after the second refusal'
  mv -f "$case_dir/fakebin/gh.real" "$case_dir/fakebin/gh"

  # The replays' reset: a failed check set to pass by hand, with a reason.
  case_dir=$(fix_case verdict-hand conversation "$FIX_FAIL" "$FIX_PASS")
  fix_push "$case_dir" 'count each piece once'
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'hand: the failed check is not an error'
  sed -i.bak -e 's/^state=.*/state=pass/' -e "s/^pass_head=.*/pass_head=$head/" -e 's/^reason=.*/reason=checked by a scout by hand/' "$case_dir/state/task-x1.fix-check"
  fix_merge "$case_dir" 301
  expect_code 1 "$rc" 'hand: a pass set by hand is refused'
  assert_grep 'its recorded pass had no proof and no longer counts' "$case_dir/merge.err" 'hand: the refusal says so'
  assert_contains "$(verdict_line "$case_dir" R2.1)" "its latest check failed at $head" 'hand: the finding is Blocked'
  grep -qx 'state=error' "$case_dir/state/task-x1.fix-check" || fail 'hand: the record is not demoted, so the version before would merge'
  grep -q '^demoted=its latest check failed' "$case_dir/state/task-x1.fix-check" || fail 'hand: the demotion is not recorded'
  grep -qx "pass_head=$head" "$case_dir/state/task-x1.fix-check" || fail 'hand: the evidence of the reset is not kept'
  out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "hand: the head the check failed at was checked again: $out"
  fix_push "$case_dir" 'count a resumed piece once too'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail 'hand: the real check did not pass'
  fix_merge "$case_dir" 301
  expect_code 0 "$rc" "hand: a real pass merges: $(cat "$case_dir/merge.err")"
  pass "the merge check shows each critical finding Fixed, Accepted or Blocked at the head, takes Accepted only from firstmate's recorded ruling answering its delivered question, and no planted, edited or stale ruling, hand reset or old pass stands in"
}

# An approval holds only for the finding text the architect approved: fix-ruling
# records that text's sha256 and the head on the entry, and the merge check
# works the sum out again over the text as it is now (ripplez #1249 item 5).
test_approval_is_tied_to_its_finding() {
  local case_dir out rc ruling variant esc_head entry want
  local fail2=$'R2.1: NOT FIXED - still counts twice\nR2.2: NOT FIXED - no timeout\nSCOPE: clear\nVERDICT: fail'
  local good=$'Ruling: https://github.com/acme/widgets/issues/77#issuecomment-9\nBy: architect-widgets\nAnswer-to: fixcheck-task-x1-r2-2'
  # FM_APPROVAL_CASE runs one variant alone (to show each finding against an older build).
  for variant in ${FM_APPROVAL_CASE:-unchanged rewritten}; do
    case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a timed-out write keeps per-process reservations' \
      fix_case "approval-$variant" conversation "$fail2" "$fail2" $'R2.2: FIXED\nSCOPE: clear\nVERDICT: pass')
    board_ask_stub "$case_dir"
    fake_bridge "$case_dir"
    ruling=$case_dir/ruling.md
    fix_push "$case_dir" 'count each piece once'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the first failed check is not an error"
    fix_push "$case_dir" 'count a resumed piece once too'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$variant: the second failed check is not an error"
    grep -qx 'asked=fixcheck-task-x1-r2-2@architect-widgets#7' "$case_dir/state/task-x1.fix-check" || fail "$variant: the question to the architect was not delivered"
    esc_head=$(sed -n 's/^Outstanding at head \([0-9a-f]*\) of .*/\1/p' "$case_dir/home/data/task-x1/fix-check/escalation-2-2.md")
    [ -n "$esc_head" ] || fail "$variant: the outstanding list names no head"
    bridge_reply "$case_dir" 7 architect-widgets architect-widgets $'ACCEPT R2.1\nReason: moved to its own spec\nRisk: a resume can still count twice\nOwner: widgets team\nFollow-up: https://issues.example/acme/widgets/90'
    printf '%s\n' "$good" \
      'R2.1 | deferred https://issues.example/acme/widgets/90 | whole | moved to its own spec | risk: a resume can still count twice | owner: widgets team' > "$ruling"
    if [ "$variant" = unchanged ]; then
      # At recording: the finding's text is no longer the text the architect
      # was shown in the outstanding list, so nothing is stored.
      cp "$case_dir/home/data/task-x1/review-2.md" "$case_dir/review-2.kept"
      sed -i.bak 's/resume can double-count a piece/resume can double-count a piece and drop another/' "$case_dir/home/data/task-x1/review-2.md"
      out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "a ruling for a finding rewritten since the architect saw it was taken: $out"
      assert_contains "$out" "R2.1's text in data/task-x1/review-2.md is not the text the architect was shown" 'the refusal says the text changed'
      assert_contains "$out" 'nothing was stored' 'and that nothing was stored'
      assert_absent "$case_dir/home/data/task-x1/fix-ruling" 'a rewritten finding stored no ruling'
      cp "$case_dir/review-2.kept" "$case_dir/home/data/task-x1/review-2.md"
    fi
    out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "$variant: the ruling was refused: $out"
    if [ "$variant" = unchanged ]; then
      # The entry carries the sha256 of the text approved and the head it was approved at.
      entry=$(sed -n 's/^entry=//p' "$case_dir/home/data/task-x1/fix-ruling")
      want=$(printf '%s' 'resume can double-count a piece' | shasum -a 256 | awk '{ print $1 }')
      assert_equals "$want" "$(printf '%s\n' "$entry" | cut -f 9)" "the approval records the sum of the finding's text"
      assert_equals "$esc_head" "$(printf '%s\n' "$entry" | cut -f 10)" 'the approval records the head it was given at'
    fi
    fix_push "$case_dir" 'release reservations'
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: the granted check did not pass: $out"
    if [ "$variant" = rewritten ]; then
      # The finding is rewritten under the same id after the approval.
      sed -i.bak 's/resume can double-count a piece/resume can double-count a piece and drop another/' "$case_dir/home/data/task-x1/review-2.md"
    fi
    fix_merge "$case_dir" 301
    if [ "$variant" = rewritten ]; then
      expect_code 1 "$rc" 'rewritten: a finding rewritten after its approval keeps the merge closed'
      assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\tthe approval is void: its text in data/task-x1/review-2.md changed after the architect approved it at '"$esc_head" 'rewritten: R2.1 is Blocked, not Accepted'
      assert_no_grep 'pr merge' "$case_dir/gh.log" 'rewritten: gh pr merge ran'
    else
      expect_code 0 "$rc" "unchanged: the merge goes ahead: $(cat "$case_dir/merge.err")"
      assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tAccepted\taccepted whole: reason: moved to its own spec' 'unchanged: R2.1 stays Accepted'
      assert_contains "$(verdict_line "$case_dir" R2.1)" "approved at $esc_head" 'unchanged: the Accepted line names the head it was approved at'
      assert_contains "$(verdict_line "$case_dir" R2.2)" $'R2.2\tFixed\t' 'unchanged: R2.2 is Fixed'
    fi
    fake_bridge_stop "$case_dir"
  done
  pass 'an approval records the sha256 of the finding text it approved and its head, and a finding rewritten after it was approved is Blocked'
}

# Each approval term is the architect's answer's own field: a term holding a
# tab, a line break, a carriage return or any other control character is
# refused, a stored entry with more or fewer than its ten fields is Blocked,
# each stored term must be the answer's byte for byte, and nothing in the
# reason can show as the risk, owner or follow-up (ripplez #1249 item 10).
# FM_TERMS_CASE runs some cases alone, FM_TERMS_SEPS some separators.
_terms_case() {  # <variant>; prints the case dir, stopped, its question delivered as #7
  local case_dir fail2=$'R2.1: NOT FIXED - still counts twice\nR2.2: NOT FIXED - no timeout\nSCOPE: clear\nVERDICT: fail'
  case_dir=$(FIX_FINDINGS=$'- critical: resume can double-count a piece\n- critical: a timed-out write keeps per-process reservations' \
    fix_case "terms-$1" conversation "$fail2" "$fail2" $'R2.2: FIXED\nSCOPE: clear\nVERDICT: pass')
  board_ask_stub "$case_dir"
  fake_bridge "$case_dir"
  fix_push "$case_dir" 'count each piece once'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$1: the first failed check is not an error"
  fix_push "$case_dir" 'count a resumed piece once too'
  fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$1: the second failed check is not an error"
  grep -qx 'asked=fixcheck-task-x1-r2-2@architect-widgets#7' "$case_dir/state/task-x1.fix-check" || fail "$1: the question to the architect was not delivered"
  printf '%s\n' "$case_dir"
}

# _terms_answer <case_dir> <body> [<json string>]: the architect's answer on
# the Bridge, each @C@ in <body> replaced by the character the JSON string
# literal names (so a NUL reaches the Bridge's record, as no shell string can).
_terms_answer() {
  local c=${3:-}
  [ -n "$c" ] || c='""'
  bridge_reply "$1" 7 architect-widgets architect-widgets "$2"
  jq -c --argjson c "$c" '.reply.body |= (split("@C@") | join($c))' "$1/bridge/7.json" > "$1/bridge/7.tmp" \
    && mv "$1/bridge/7.tmp" "$1/bridge/7.json"
}

# _terms_resum <case_dir>: the fix-check record's ruling_sum set to the
# ruling file as it now is, so only what was edited in it differs.
_terms_resum() {
  sed -i.bak "s/^ruling_sum=.*/ruling_sum=$(shasum -a 256 "$1/home/data/task-x1/fix-ruling" | awk '{ print $1 }')/" "$1/state/task-x1.fix-check"
}

test_approval_terms_are_fields() {
  local case_dir out rc ruling variant entry t s i seps json where name
  local good=$'Ruling: https://github.com/acme/widgets/issues/77#issuecomment-9\nBy: architect-widgets\nAnswer-to: fixcheck-task-x1-r2-2'
  local -a label=(reason 'residual risk' owner follow-up)
  local -a word=('moved to its own spec' 'a resume can still count twice' 'widgets team' 'https://issues.example/acme/widgets/90')
  # Where each term holds the character: in place of its first space (the
  # follow-up has none: before its last path segment).
  local -a at=('moved@C@to its own spec' 'a@C@resume can still count twice' 'widgets@C@team' 'https://issues.example/acme/widgets@C@/90')
  local -a atend=('moved to its own spec@C@' 'a resume can still count twice@C@' 'widgets team@C@' 'https://issues.example/acme/widgets/90@C@')
  # name|json string|where|what the refusal calls it
  local -a sep=('tab|"\t"|at|a tab (U+0009)' 'line-break|"\n"|at|a line break (U+000A)'
    'cr|"\r"|at|a carriage return (U+000D)' 'cr-end|"\r"|end|a carriage return (U+000D)'
    'vt|"\u000b"|at|the control character U+000B' 'ff|"\u000c"|at|the control character U+000C'
    'nul|"\u0000"|at|the control character U+0000' 'esc|"\u001b"|at|the control character U+001B'
    'us|"\u001f"|at|the control character U+001F' 'del|"\u007f"|at|the control character U+007F'
    'nel|"\u0085"|at|the control character U+0085' 'ls|"\u2028"|at|a line separator (U+2028)'
    'ps|"\u2029"|at|a paragraph separator (U+2029)')
  ruling_for() {  # <reason> <risk> <owner> <follow-up>
    printf '%s\n' "$good" "R2.1 | settled abc123 | whole | $1 | risk: $2 | owner: $3 | follow-up: $4"
  }
  answer_for() {  # <reason> <risk> <owner> <follow-up>
    printf 'ACCEPT R2.1\nReason: %s\nRisk: %s\nOwner: %s\nFollow-up: %s\n\nFix the rest.' "$1" "$2" "$3" "$4"
  }
  for variant in ${FM_TERMS_CASE:-separators reason-as-risk pair extra-field missing-field byte-for-byte}; do
    case_dir=$(_terms_case "$variant")
    ruling=$case_dir/ruling.md
    case "$variant" in
      separators)
        # Each term in turn, each character in turn: refused, naming the term
        # and the character, and nothing stored. The ruling file states the
        # same words, the character as a space (in the follow-up, left out).
        for s in "${sep[@]}"; do
          IFS='|' read -r seps json where name <<< "$s"
          case " ${FM_TERMS_SEPS:-$seps} " in *" $seps "*) ;; *) continue ;; esac
          for i in 0 1 2 3; do
            local -a w=("${word[@]}") r=("${word[@]}")
            if [ "$where" = end ]; then w[i]=${atend[$i]}; else w[i]=${at[$i]}; fi
            [ "$i" = 3 ] || [ "$where" = end ] || r[i]=${w[$i]//@C@/ }
            _terms_answer "$case_dir" "$(answer_for "${w[@]}")" "$json"
            ruling_for "${r[@]}" > "$ruling"
            out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "separators: $seps in the ${label[$i]} was recorded: $out"
            assert_contains "$out" "states the ${label[$i]} for R2.1 with $name in it" "separators: $seps in the ${label[$i]} is refused, naming both: $out"
            assert_contains "$out" 'nothing was stored' "separators: $seps in the ${label[$i]}: and nothing was stored"
            assert_absent "$case_dir/home/data/task-x1/fix-ruling" "separators: $seps in the ${label[$i]} stored nothing"
          done
        done
        ;;
      reason-as-risk)
        # The reason holds tabs between four pieces, and the real risk, owner
        # and follow-up differ. A ruling stating those pieces as its terms is
        # refused, and no Accepted line ever shows a piece of the reason as
        # the risk, owner or follow-up.
        _terms_answer "$case_dir" "$(answer_for $'moved\tpiece risk\tpiece owner\thttps://issues.example/acme/widgets/66' "${word[1]}" "${word[2]}" "${word[3]}")"
        ruling_for moved 'piece risk' 'piece owner' https://issues.example/acme/widgets/66 > "$ruling"
        out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) && fail "reason-as-risk: a ruling taking the reason's pieces as its terms was recorded: $out"
        assert_contains "$out" 'states the reason for R2.1 with a tab (U+0009) in it' "reason-as-risk: the refusal names the tab: $out"
        fix_push "$case_dir" 'release reservations'
        fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || true
        fix_merge "$case_dir" 301
        expect_code 1 "$rc" 'reason-as-risk: the merge is refused'
        out=$(cat "$case_dir/merge.err" "$case_dir/merge.out")
        assert_not_contains "$out" 'piece risk' 'reason-as-risk: no line shows a piece of the reason as the risk'
        assert_not_contains "$out" 'piece owner' 'reason-as-risk: or as the owner'
        assert_not_contains "$out" 'widgets/66' 'reason-as-risk: or as the follow-up'
        assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\t' 'reason-as-risk: R2.1 is Blocked'
        ;;
      *)
        # A clean answer. For the pair, a ruling file stating the same terms
        # in other case and with a final full stop: recorded, and each stored
        # term is the answer's own bytes, not the ruling file's wording. The
        # other cases word the ruling file as the answer does, so only their
        # own edit differs.
        _terms_answer "$case_dir" "$(answer_for "${word[@]}")"
        if [ "$variant" = pair ]; then
          ruling_for 'Moved to its own spec.' 'A resume can still count twice.' 'Widgets Team' "${word[3]}" > "$ruling"
        else
          ruling_for "${word[@]}" > "$ruling"
        fi
        out=$(fix_runner "$case_dir" fix-ruling task-x1 "$ruling" 2>&1) || fail "$variant: the clean ruling was refused: $out"
        entry=$(sed -n 's/^entry=//p' "$case_dir/home/data/task-x1/fix-ruling")
        assert_equals 10 "$(printf '%s\n' "$entry" | awk -F '\t' '{ print NF }')" "$variant: the entry has ten fields"
        for i in 0 1 2 3; do
          assert_equals "${word[$i]}" "$(printf '%s\n' "$entry" | cut -f $((i + 5)))" "$variant: the stored ${label[$i]} is the answer's, byte for byte"
        done
        fix_push "$case_dir" 'release reservations'
        out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$variant: the granted check did not pass: $out"
        cp "$case_dir/home/data/task-x1/fix-ruling" "$case_dir/ruling.kept"
        case "$variant" in
          pair)
            fix_merge "$case_dir" 301
            expect_code 0 "$rc" "pair: the merge goes ahead: $(cat "$case_dir/merge.err")"
            assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tAccepted\taccepted whole: reason: moved to its own spec; risk: a resume can still count twice; owner: widgets team; follow-up: https://issues.example/acme/widgets/90; decision: question #7' 'pair: R2.1 is Accepted with exactly the answer'"'"'s terms'
            ;;
          extra-field|missing-field)
            # Hand-written: one field more, or the tenth taken off; the
            # record's sum follows, so only the field count differs.
            if [ "$variant" = extra-field ]; then
              awk '/^entry=/ { $0 = $0 "\textra" } { print }' "$case_dir/ruling.kept" > "$case_dir/home/data/task-x1/fix-ruling"
              t=11
            else
              awk -F '\t' -v OFS='\t' '/^entry=/ { NF = 9 } { print }' "$case_dir/ruling.kept" > "$case_dir/home/data/task-x1/fix-ruling"
              t=9
            fi
            _terms_resum "$case_dir"
            fix_merge "$case_dir" 301
            expect_code 1 "$rc" "$variant: an entry with $t fields keeps the merge closed"
            assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\t' "$variant: R2.1 is Blocked"
            assert_contains "$(verdict_line "$case_dir" R2.1)" "its entry for R2.1 has $t fields, not the 10 this version writes" "$variant: the line names the field count"
            assert_no_grep 'pr merge' "$case_dir/gh.log" "$variant: gh pr merge ran"
            ;;
          byte-for-byte)
            # The stored owner changed in case only: no longer the answer's bytes.
            sed 's/	widgets team	/	Widgets team	/' "$case_dir/ruling.kept" > "$case_dir/home/data/task-x1/fix-ruling"
            cmp -s "$case_dir/ruling.kept" "$case_dir/home/data/task-x1/fix-ruling" && fail 'byte-for-byte: the owner was not edited'
            _terms_resum "$case_dir"
            fix_merge "$case_dir" 301
            expect_code 1 "$rc" 'byte-for-byte: an owner that differs in case keeps the merge closed'
            assert_contains "$(verdict_line "$case_dir" R2.1)" $'R2.1\tBlocked\t' 'byte-for-byte: R2.1 is Blocked'
            assert_contains "$(verdict_line "$case_dir" R2.1)" 'states the owner for R2.1 as "widgets team", not the recorded "Widgets team"' 'byte-for-byte: the line names the term'
            ;;
        esac
        ;;
    esac
    fake_bridge_stop "$case_dir"
  done
  unset -f ruling_for answer_for
  pass 'each approval term is its own field of the architect'"'"'s answer: a control character in any term is refused, an entry with an extra or missing field is Blocked, stored terms must be the answer'"'"'s byte for byte, and nothing in the reason shows as the risk, owner or follow-up'
}

fix_runner() {  # <case_dir> <args...>
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_DATA_OVERRIDE="$case_dir/home/data" FM_TEST_CASE="$case_dir" FM_TEST_GH_LOG="$case_dir/gh.log" \
    FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
    PATH="$case_dir/fakebin:$PATH" "$ROOT/bin/fm-session-runner.sh" "$@"
}

# fix_push <case_dir> <file-text>: the builder commits a fix and pushes it,
# so the forge's head moves to it.
fix_push() {
  printf '%s\n' "$2" >> "$1/wt/resume.txt"
  git -C "$1/wt" add resume.txt
  git -C "$1/wt" commit -q -m fix
  git -C "$1/wt" update-ref refs/remotes/origin/main HEAD
  add_gh_mocks "$1" "$(git -C "$1/wt" rev-parse HEAD)"
}

fix_merge() {  # <case_dir> <pr-number>; sets rc
  set +e
  run_pr_merge "$1" task-x1 "https://github.com/example/repo/pull/$2" > "$1/merge.out" 2> "$1/merge.err"
  rc=$?
  set -e
}

# Run only this case with FM_PR_MERGE_PROGRESS_ONLY=1 bin/fm-test-run.sh tests/fm-pr-merge.test.sh.
progress_fixture_head() {
  local dir=$1 head
  head=$(git -C "$dir/wt" rev-parse HEAD)
  git -C "$dir/wt" update-ref refs/remotes/origin/main "$head"
  add_gh_mocks "$dir" "$head"
  write_github_required "$dir" classic:ci
  write_github_red_json "$dir" "$head" ci
}

progress_fixture_check() {
  local dir=$1 lane=$2 head
  head=$(git -C "$dir/wt" rev-parse HEAD)
  assert_equals "verified-$lane" "$(git -C "$dir/wt" show "$head:outcome-$lane.txt")" 'required check reads the exact head'
  write_github_live_json "$dir" "$head"
  printf 'required check passed %s %s\n' "$lane" "$head"
}

progress_fixture_notes() {
  awk '/^Progress notes: / {print $3}' "$1/home/data/task-x1/brief.md"
}

progress_fixture_ms() { python3 -I -c 'import time; print(time.monotonic_ns() // 1000000)'; }

test_progress_notes_merge_rehearsal() (
  set -e
  local seed=$TMP_ROOT/notes-base flavor lane dir note head order landed old new rc
  local started checking checked finished
  fm_git_init_commit "$seed"
  printf '# Prior build\n\n## Done when\n- [x] 1. prior build\n' > "$seed/PROGRESS.md"
  git -C "$seed" add PROGRESS.md
  git -C "$seed" commit -qm 'shared notes from a prior build'

  for flavor in scoped legacy; do
    for lane in a b; do
      dir=$(fix_case "notes-$flavor-$lane" "$flavor")
      note=$(progress_fixture_notes "$dir")
      if [ "$flavor" = scoped ]; then
        [ -n "$note" ] || fail 'scoped brief must bind a file'
      else
        assert_equals '' "$note" 'legacy brief has no binding'
        note=PROGRESS.md
      fi
      mkdir -p "$dir/wt/$(dirname "$note")"
      assert_contains "$(< "$dir/home/data/task-x1/brief.md")" "Keep your notes in \`$note\`" 'scaffold names the notes for this build'
      assert_contains "$(< "$dir/home/data/task-x1/review-2.md")" "as $note lines under" 'review handoff names the same notes'
      # A fresh fixture reviewer bases its verdict only on the diff it receives.
      cat > "$dir/fakebin/pi" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$FM_TEST_CASE/answers.n" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$n" > "$FM_TEST_CASE/answers.n"
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$FM_TEST_CASE/prompt.$n" ;; esac; done
if grep -Fqx -- "+verified-${FM_TEST_CASE##*-}" "$FM_TEST_CASE/prompt.$n"; then
  printf 'R2.1: FIXED\nSCOPE: clear\nVERDICT: pass\n'
else
  printf 'R2.1: NOT FIXED - fixture assertion does not pass\nSCOPE: clear\nVERDICT: fail\n'
fi
SH
      printf '## Plan\n### 1. %s\nTest: verify-%s\n## Done when\n- [x] 1. %s\n## Review round 2\n- [x] R2.1. fixture %s\n' \
        "$lane" "$lane" "$lane" "$lane" > "$dir/wt/$note"
      printf 'pending-%s\n' "$lane" > "$dir/wt/outcome-$lane.txt"
      git -C "$dir/wt" add -- "$note" "outcome-$lane.txt"
      git -C "$dir/wt" commit -qm 'initial review fix'
      progress_fixture_head "$dir"
      fix_runner "$dir" fix-check task-x1
      assert_contains "$(< "$dir/home/data/task-x1/fix-check-1.md")" "Fix them as $note lines" 'failed fix check names the same notes'
      printf '\n## Review round 2 fix check\n- [x] F2.1. verified %s\n' "$lane" >> "$dir/wt/$note"
      printf 'verified-%s\n' "$lane" > "$dir/wt/outcome-$lane.txt"
      git -C "$dir/wt" add -- "$note" "outcome-$lane.txt"
      git -C "$dir/wt" commit -qm 'fix review finding'
      progress_fixture_head "$dir"
      progress_fixture_check "$dir" "$lane"
      fix_runner "$dir" fix-check task-x1
      fix_merge "$dir" 301
      expect_code 0 "$rc" 'initial gate requires the check and independent fixture review'
      head=$(git -C "$dir/wt" rev-parse HEAD)
      assert_grep "match-head-commit $head" "$dir/gh.log" 'initial merge accepts only the checked head'
    done
  done

  for order in ab ba; do
    landed="$TMP_ROOT/notes-landed-$order"
    git clone -q "$seed" "$landed"
    for lane in "${order:0:1}" "${order:1:1}"; do
      dir="$TMP_ROOT/notes-scoped-$lane"
      git -C "$landed" fetch -q "$dir/wt" HEAD
      git -C "$landed" merge -q --no-edit FETCH_HEAD
    done
    for lane in a b; do
      dir="$TMP_ROOT/notes-scoped-$lane"
      note=$(progress_fixture_notes "$dir")
      assert_equals "$(git -C "$dir/wt" rev-parse "HEAD:$note")" "$(git -C "$landed" rev-parse "HEAD:$note")" 'both committed records survive intact'
      assert_equals 2 "$(< "$dir/answers.n")" 'no repeat review was needed for scoped notes'
    done
    assert_equals "$(git -C "$seed" rev-parse HEAD:PROGRESS.md)" \
      "$(git -C "$landed" rev-parse HEAD:PROGRESS.md)" 'the shared root notes stay unchanged'
    printf 'scoped merge %s: both records and shared root preserved, no repeat check or gate wait\n' "$order"
  done

  dir=$TMP_ROOT/notes-legacy-b
  git -C "$dir/wt" fetch -q "$TMP_ROOT/notes-legacy-a/wt" HEAD
  old=$(git -C "$dir/wt" rev-parse HEAD)
  if git -C "$dir/wt" merge --no-edit FETCH_HEAD; then fail 'legacy notes did not conflict'; fi
  assert_equals PROGRESS.md "$(git -C "$dir/wt" diff --name-only --diff-filter=U)" 'shared notes are the only conflict'
  git -C "$dir/wt" checkout --ours -- PROGRESS.md
  git -C "$dir/wt" add PROGRESS.md
  git -C "$dir/wt" commit -qm 'resolve the legacy notes conflict'
  progress_fixture_head "$dir"
  new=$(git -C "$dir/wt" rev-parse HEAD)
  [ "$old" != "$new" ] || fail 'conflict resolution must change the head'
  started=$(progress_fixture_ms)
  fix_merge "$dir" 301
  expect_code 1 "$rc" 'old proof is not valid for the changed head'
  assert_grep 'again for the new head' "$dir/merge.err" 'merge gate calls for fresh fix proof'
  checking=$(progress_fixture_ms)
  progress_fixture_check "$dir" b
  fix_runner "$dir" fix-check task-x1
  checked=$(progress_fixture_ms)
  fix_merge "$dir" 301
  expect_code 0 "$rc" 'fresh proof unlocks the new head'
  finished=$(progress_fixture_ms)
  assert_grep "match-head-commit $new" "$dir/gh.log" 'fresh merge is pinned to the new head'
  assert_equals 3 "$(< "$dir/answers.n")" 'legacy notes required a third review'
  printf 'legacy repeat: required check and fresh fix review %sms; gate wait/overhead excluding checks %sms\n' \
    "$((checked - checking))" "$((checking - started + finished - checked))"
  pass 'scoped builds merge in either order without repeating proof for either head'
)

FIX_PASS=$'R2.1: FIXED\nSCOPE: clear\nVERDICT: pass'
FIX_FAIL=$'R2.1: NOT FIXED - a resumed piece is still counted twice\nSCOPE: clear\nVERDICT: fail'

test_fix_check_claims_one_attempt() {
  local case_dir pid i rc variant answer
  for variant in fail superseded; do
    answer=$FIX_FAIL
    [ "$variant" != superseded ] || answer=$FIX_PASS
    case_dir=$(fix_case "fix-claim-$variant" run "$answer")
    fix_push "$case_dir" 'count each piece once'
    touch "$case_dir/answers/1.hold"
    fix_runner "$case_dir" fix-check task-x1 > "$case_dir/first.out" 2>&1 &
    pid=$!
    for ((i=0; i<200; i++)); do
      [ ! -e "$case_dir/answers/1.ready" ] || break
      sleep 0.05
    done
    [ -e "$case_dir/answers/1.ready" ] || fail 'first reviewer never started'
    if fix_runner "$case_dir" fix-check task-x1 > "$case_dir/second.out" 2>&1; then
      fail 'a concurrent fix check succeeded while the original reviewer was held'
    fi
    assert_grep 'already has a running fix check' "$case_dir/second.out" 'the second call refused at claim time'
    assert_equals 1 "$(cat "$case_dir/answers.n")" 'only the claimant reached the reviewer'
    if [ "$variant" = superseded ]; then
      # Model a replacement decision before the detached reviewer returns.
      printf 'required=1\nstate=stopped\nfails=2\n' > "$case_dir/state/replace"
      mv "$case_dir/state/replace" "$case_dir/state/task-x1.fix-check"
    fi
    rm -f "$case_dir/answers/1.hold"
    rc=0; wait "$pid" || rc=$?
    if [ "$variant" = superseded ]; then
      expect_code 1 "$rc" 'a late pass was refused'
      assert_grep 'superseded; its result was ignored' "$case_dir/first.out" 'the late result was rejected at completion'
      grep -qxF state=stopped "$case_dir/state/task-x1.fix-check" || fail 'the late result changed stopped state'
    else
      expect_code 0 "$rc" 'the first finding was returned once'
      if fix_runner "$case_dir" fix-check task-x1 > "$case_dir/repeat.out" 2>&1; then fail 'the same failed head was checked twice'; fi
      assert_grep 'push the next fixes' "$case_dir/repeat.out" 'another failure requires a new head'
      grep -qxF fails=1 "$case_dir/state/task-x1.fix-check" || fail 'one head spent more than one attempt'
    fi
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" 'merge stays closed after refusal'
  done
  pass 'one fix-check owner at a time; the same head cannot spend two attempts and a late pass cannot undo a stop'
}

test_invalid_fix_check_answers_keep_merge_closed() {
  local kind case_dir rc i
  for kind in run conversation; do
    case_dir=$(fix_case "fix-invalid-$kind" "$kind" "$FIX_PASS" \
      $'R2.1: NOT FIXED - still broken\nR2.1: FIXED\nSCOPE: clear\nVERDICT: pass' \
      $'R2.1: FIXED maybe\nSCOPE: clear\nVERDICT: pass' \
      $'R2.1: FIXED\nSCOPE: clear\nVERDICT: fail\nSCOPE: clear\nVERDICT: pass' \
      $'R2.1: FIXED\nR2.99: FIXED\nSCOPE: clear\nVERDICT: pass' \
      $'R2.1: NOT FIXED - \nSCOPE: clear\nVERDICT: fail' "$FIX_PASS")
    printf '124\n' > "$case_dir/answers/1.exit"
    fix_push "$case_dir" 'count each piece once'
    for i in 1 2 3 4 5 6; do
      if fix_runner "$case_dir" fix-check task-x1 > "$case_dir/check.out" 2>&1; then
        fail "$kind: malformed or incomplete answer $i succeeded"
      fi
      grep -qxF 'state=error' "$case_dir/state/task-x1.fix-check" || fail "$kind: invalid answer $i is an error"
      grep -qxF 'fails=0' "$case_dir/state/task-x1.fix-check" || fail "$kind: invalid answer $i does not count as a failed fix"
      fix_merge "$case_dir" 301
      expect_code 1 "$rc" "$kind: invalid answer $i cannot unlock merge"
    done
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$kind: gh pr merge ran after a bad answer"
    fix_runner "$case_dir" fix-check task-x1 > "$case_dir/check.out" 2>&1 || fail "$kind: a valid answer should recover: $(cat "$case_dir/check.out")"
    fix_merge "$case_dir" 301
    expect_code 0 "$rc" "$kind: only the complete successful review unlocks merge"
  done
  pass 'malformed, contradictory, and nonzero-exit reviews never unlock the merge gate'
}

test_fix_check_gates_the_merge() {
  local kind case_dir rc out fixed
  for kind in run conversation; do
    # Pass, then merge, at that head only.
    case_dir=$(fix_case "fix-pass-$kind" "$kind" "$FIX_PASS")
    assert_contains "$(cat "$case_dir/review.out")" 'critical fix(es)' "$kind: round two says its critical fixes get a fix check"
    fix_push "$case_dir" 'count each piece once'
    fixed=$(git -C "$case_dir/wt" rev-parse HEAD)
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$kind: the merge is refused before the fix check passes"
    assert_grep 'have not passed their fix check' "$case_dir/merge.err" "$kind: the refusal did not say why"
    assert_grep "run bin/fm-session-runner.sh fix-check task-x1" "$case_dir/merge.err" "$kind: the refusal did not say what to run"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$kind: gh pr merge ran before the fix check"
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$kind: the fix check did not pass: $out"
    assert_contains "$out" "fix check: passed at $fixed" "$kind: the pass names its head"
    assert_contains "$(cat "$case_dir/prompt.1")" 'R2.1: resume can double-count a piece' "$kind: the reviewer is given the critical finding"
    assert_not_contains "$(cat "$case_dir/prompt.1")" 'retry test is still missing' "$kind: and only the critical one"
    assert_contains "$(cat "$case_dir/prompt.1")" '+count each piece once' "$kind: with the diff of its fixes"
    assert_contains "$(cat "$case_dir/reviewer-args.1")" '--no-session --no-extensions --no-skills' "$kind: by a fresh, headless reviewer"
    assert_contains "$(cat "$case_dir/reviewer-args.1")" '--tools read,grep,find,ls' "$kind: that only reads"
    fix_merge "$case_dir" 301
    expect_code 0 "$rc" "$kind: the merge goes ahead after the pass: $(cat "$case_dir/merge.err")"
    assert_logged_gh_merge "$case_dir" 301 example/repo --squash
    assert_grep "match-head-commit $fixed" "$case_dir/gh.log" "$kind: the merge is pinned to the head the check passed on"

    # A push after the pass voids it.
    case_dir=$(fix_case "fix-moved-$kind" "$kind" "$FIX_PASS")
    fix_push "$case_dir" 'count each piece once'
    fixed=$(git -C "$case_dir/wt" rev-parse HEAD)
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$kind: the fix check did not pass"
    fix_push "$case_dir" 'one more change'
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$kind: a push after the pass refuses the merge"
    assert_grep "not the expected head $fixed" "$case_dir/merge.err" "$kind: the refusal did not name the passed head"
    assert_grep 'run bin/fm-session-runner.sh fix-check task-x1 again for the new head' "$case_dir/merge.err" \
      "$kind: the refusal did not say to check again"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$kind: gh pr merge ran after a push"

    # Fail, fix again, pass, then merge.
    case_dir=$(fix_case "fix-retry-$kind" "$kind" "$FIX_FAIL" "$FIX_PASS")
    fix_push "$case_dir" 'count each piece once'
    printf 'done [at=2]: PR https://github.com/example/repo/pull/301\n' >> "$case_dir/state/task-x1.status"
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$kind: a failed fix is not an error: $out"
    assert_contains "$(cat "$case_dir/home/data/task-x1/fix-check-1.md")" \
      '- [ ] F2.1. resume can double-count a piece (not fixed: a resumed piece is still counted twice)' \
      "$kind: the failed fix goes back as a checklist line with why"
    if [ "$kind" = run ]; then
      assert_contains "$out" 'one more fix session starts' "$kind: the run starts one more fix session"
      grep -qx 'review_pending=1' "$case_dir/state/task-x1.session-runner" || fail "$kind: no fix session is due"
      grep -qx 'fix_check=1' "$case_dir/state/task-x1.session-runner" || fail "$kind: the fix session is not marked as the fix check's"
    else
      assert_contains "$out" 'send' "$kind: firstmate is told to send the file to the worker"
    fi
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$kind: a failed fix check refuses the merge"
    fix_push "$case_dir" 'count a resumed piece once too'
    fixed=$(git -C "$case_dir/wt" rev-parse HEAD)
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$kind: the second fix check did not pass: $out"
    assert_not_contains "$(cat "$case_dir/prompt.2")" 'retry test is still missing' "$kind: the retry is given only the critical finding"
    fix_merge "$case_dir" 301
    expect_code 0 "$rc" "$kind: the merge goes ahead after the retry passes: $(cat "$case_dir/merge.err")"
    assert_grep "match-head-commit $fixed" "$case_dir/gh.log" "$kind: at the retried head"
    [ ! -s "$case_dir/board.log" ] || fail "$kind: the architect was told of a build that passed"

    # Fail twice: the build stops, the architect is told, the merge is refused.
    case_dir=$(fix_case "fix-stop-$kind" "$kind" "$FIX_FAIL" "$FIX_FAIL")
    fix_push "$case_dir" 'count each piece once'
    fix_runner "$case_dir" fix-check task-x1 >/dev/null 2>&1 || fail "$kind: the first failed check is not an error"
    fix_push "$case_dir" 'count a resumed piece once too'
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) || fail "$kind: the second failed check is not an error: $out"
    assert_contains "$out" 'the build is stopped and architect-widgets is asked (fixcheck-task-x1-r2-2), delivered' "$kind: the second failure stops the build"
    assert_contains "$(cat "$case_dir/board.log")" 'tell --to architect-widgets The build task-x1 stopped' "$kind: the spec's architect is told"
    assert_contains "$(cat "$case_dir/board.log")" 'Still not fixed: F2.1. resume can double-count a piece' "$kind: what is still not fixed"
    assert_contains "$(cat "$case_dir/board.log")" '--id fixcheck-task-x1-r2-2' "$kind: with one id for this stop, so a retry is one note"
    assert_equals 1 "$(grep -c -- '--id fixcheck-' "$case_dir/board.log")" "$kind: once"
    assert_grep 'fix check twice' "$case_dir/state/.wake-queue" "$kind: firstmate is woken"
    if [ "$kind" = run ]; then
      grep -qx 'outcome=stopped' "$case_dir/state/task-x1.session-runner" || fail "$kind: the run did not stop"
    fi
    out=$(fix_runner "$case_dir" fix-check task-x1 2>&1) && fail "$kind: a stopped build took a third check"
    assert_contains "$out" 'stopped after its second failed fix check' "$kind: and says so"
    fix_merge "$case_dir" 301
    expect_code 1 "$rc" "$kind: a stopped build's merge is refused"
    assert_grep 'failed their fix check twice' "$case_dir/merge.err" "$kind: the refusal did not say why"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$kind: gh pr merge ran for a stopped build"
  done
  pass "fm-pr-merge lands round two's critical fixes only at the head their fix check passed on, for a run and a one-conversation build"
}

test_expected_head_push_after_verify_is_refused_by_the_forge() {
  local case_dir rc merge_line old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-after)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' "$new" > "$case_dir/github-head-after-view"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/204 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-after: the forge must refuse the stale supplied head"
  assert_logged_gh_merge "$case_dir" 204 example/repo --squash
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gh-after: the forge refusal was not surfaced"
  assert_no_grep "--match-head-commit $new" "$case_dir/gh.log" \
    "expected-head-gh-after: the merge was bound to the head that landed after verification"

  case_dir=$(make_gitlab_case expected-head-gl-after)
  printf '%s\n' "$MR_STALE_HEAD" > "$case_dir/glab-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-after: the forge must refuse the stale supplied head"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-after: the forge was not asked for the supplied head: '$merge_line'"
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gl-after: the forge refusal was not surfaced"

  case_dir=$(make_forgejo_case expected-head-fj-after)
  printf '%s\n' "$FJ_STALE_HEAD" > "$case_dir/tea-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-after: the forge must refuse the stale supplied head"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-after: the forge was not asked for the supplied head: '$merge_line'" ;;
  esac
  assert_no_grep "head_commit_id=$FJ_STALE_HEAD" "$case_dir/tea.log" \
    "expected-head-fj-after: the merge was bound to the head that landed after verification"
  assert_grep 'Forgejo did not confirm' "$case_dir/stderr" \
    "expected-head-fj-after: a rejected forge match was treated as merged"
  pass "fm-pr-merge binds the forge write to the supplied head after that head moves"
}

test_expected_head_later_preflight_does_not_adopt_a_new_head() {
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd
  case_dir=$(make_case expected-head-gh-preflight)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  printf '%s\n' "$old" "$new" > "$case_dir/github-head-by-call"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/205 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-preflight: a head that moves between preflight reads must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-preflight: the later read was not compared with the supplied head"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-preflight: a later preflight adopted the new head and merged it"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "expected-head-gh-preflight: expected exactly 2 live reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  pass "fm-pr-merge does not replace --expected-head when a later preflight reads a new head"
}

test_expected_head_bad_inputs_refuse_before_effects() {
  local case_dir rc name code needle full other
  full=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  other=dddddddddddddddddddddddddddddddddddddddd
  for name in malformed short7 short12 upper missing equals equals-full twice \
    conflict-sha conflict-match; do
    case_dir=$(make_case "expected-head-bad-$name")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$full"
    : > "$case_dir/gh-axi.log"
    case "$name" in
      malformed)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz'
        ;;
      short7)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abc1234
        ;;
      short12)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abcdef123456
        ;;
      upper)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
        ;;
      missing)
        code=2
        needle='requires a full commit sha'
        set -- --expected-head
        ;;
      equals)
        code=2
        needle='separate full commit sha argument'
        set -- --expected-head=
        ;;
      equals-full)
        code=2
        needle='separate full commit sha argument'
        set -- "--expected-head=$full"
        ;;
      twice)
        code=2
        needle='may be specified only once'
        set -- --expected-head "$full" --expected-head "$other"
        ;;
      conflict-sha)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --sha "$other"
        ;;
      conflict-match)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --match-head-commit "$other"
        ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/210 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code "$code" "$rc" "expected-head-bad-$name"
    assert_grep "$needle" "$case_dir/stderr" \
      "expected-head-bad-$name: refusal did not name the bad input"
    assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
      "expected-head-bad-$name: state was recorded before the bad input was refused"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "expected-head-bad-$name: a bad input armed a merge poll"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "expected-head-bad-$name: gh pr merge ran for a bad input"
  done
  pass "fm-pr-merge refuses a malformed, abbreviated, missing, or conflicting --expected-head before any effect"
}

test_expected_head_keeps_existing_refusals() {
  local case_dir rc head
  head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

  case_dir=$(make_case expected-head-draft)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/211 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-draft: a draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-draft: the draft refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-draft: gh pr merge ran on a draft"

  case_dir=$(make_case expected-head-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/212 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-red: a red check must still refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "expected-head-red: the red check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-red: gh pr merge ran on a red check"

  case_dir=$(make_case expected-head-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci classic:validate
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/213 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-required: a missing required check must still refuse"
  assert_grep "required check 'validate' has not reported at head $head" "$case_dir/stderr" \
    "expected-head-required: the missing required check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-required: gh pr merge ran with a required check unreported"

  case_dir=$(make_case expected-head-hold)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  # Queued is enough. The hold check reads the captain-hold mark, and
  # fm-tasks-axi.sh refuses add --start without a dispatch record.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-tasks-axi.sh" add task-x1 "Held merge" --kind ship --repo example \
    > "$case_dir/hold-add.out" 2> "$case_dir/hold-add.err" \
    || fail "expected-head-hold: could not add the task: $(cat "$case_dir/hold-add.err")"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --reason "captain merge approval pending" \
    > "$case_dir/hold.out" 2> "$case_dir/hold.err" \
    || fail "expected-head-hold: could not hold the task: $(cat "$case_dir/hold.err")"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/214 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-hold: a captain hold must still refuse"
  assert_grep 'still held for the captain' "$case_dir/stderr" \
    "expected-head-hold: the hold refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-hold: gh pr merge ran while the task was held"

  case_dir=$(make_gitlab_case expected-head-review discussions=false)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-review: unresolved review discussion must still refuse"
  assert_grep 'blocking_discussions_resolved is "false", not true' "$case_dir/stderr" \
    "expected-head-review: the discussion refusal was skipped"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-review: glab mr merge ran with review discussion open"

  case_dir=$(make_forgejo_case expected-head-fj-draft draft=true)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-draft: a Forgejo draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-fj-draft: the draft refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-draft: a Forgejo merge ran on a draft"

  case_dir=$(make_forgejo_case expected-head-fj-status)
  write_forgejo_status_json "$case_dir/tea-status.json" state=failure
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-status: a failed combined status must still refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "expected-head-fj-status: the status refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-status: a Forgejo merge ran on a failed status"

  case_dir=$(make_case expected-head-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/215 \
    --expected-head "$head" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "expected-head-away: an attended-only waiver while away must still refuse"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "expected-head-away: the authority refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-away: gh pr merge ran against the away authority"

  case_dir=$(make_case expected-head-identity)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/216 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-identity: a different recorded PR must still refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "expected-head-identity: the task identity refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-identity: gh pr merge ran for a task bound to another PR"
  pass "fm-pr-merge keeps draft, hold, review, check, authority, and identity refusals when --expected-head matches"
}

# --- durable merge outcome ---------------------------------------------------
# A merge that lands must leave a record outside the merging agent's memory.
# bin/fm-merge-outcome-lib.sh owns where that record goes; these cases pin the
# behavior through the real merge entrypoint.

# make_home_case <name> [<route> [<parent-home>]]: a case dir whose home is a
# secondmate home bound to a parent, or a plain main home when no route is
# given. Echoes the case dir; the home is "$case_dir/home".
make_home_case() {
  local name=$1 route=${2:-} parent=${3:-} case_dir home
  case_dir=$(make_case "$name")
  home="$case_dir/home"
  mkdir -p "$home" "$case_dir/wt"
  if [ -n "$route" ]; then
    printf '%s\n' mate-x >"$home/.fm-secondmate-home"
    {
      printf 'schema=fm-secondmate-parent.v1\n'
      printf 'route=%s\n' "$route"
      [ "$route" != local ] || printf 'parent_home=%s\n' "$parent"
    } >"$home/.fm-secondmate-parent"
  fi
  printf '%s\n' "$case_dir"
}

parent_reply_lines() {  # <file> <url>
  grep -c -F "$2" "$1" 2>/dev/null || true
}

test_secondmate_merge_reports_upward_once() {
  local case_dir replies url
  url=https://github.com/example/repo/pull/61
  case_dir=$(make_home_case secondmate-merge-reports remote)
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-reports: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "secondmate-merge-reports: the landed PR was not reported upward"
  [ "$(grep -c 'merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-reports: one merge produced more than one upward merge line"
  # The merge path registers the PR first, and that registration publishes the
  # child's ready line on the same channel from fm-pr-check itself.
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "secondmate-merge-reports: the registration's ready line was not reported upward"

  # The same merge again: the forge accepts it in this fixture, so only the
  # at-most-once contract can keep the parent from being told twice.
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout2" 2>"$case_dir/stderr2" || fail "secondmate-merge-reports: repeat merge failed"
  [ "$(grep -c 'merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-reports: a repeat merge of the same PR duplicated the upward line"
  [ "$(parent_reply_lines "$replies" "$url")" -eq 2 ] \
    || fail "secondmate-merge-reports: a repeat merge changed the upward lines: $(cat "$replies")"
  pass "a merge a secondmate home performs itself is reported upward exactly once"
}

# A secondmate home holding config/parent-channel-quiet merges and registers
# the PR as usual, but neither the PR-ready line nor the merged line reaches the
# parent channel; the merge is still recorded so a repeat stays silent.
test_quiet_secondmate_merge_reports_nothing_upward() {
  local case_dir replies url
  url=https://github.com/example/repo/pull/65
  case_dir=$(make_home_case secondmate-merge-quiet remote)
  mkdir -p "$case_dir/home/config"
  : >"$case_dir/home/config/parent-channel-quiet"
  add_gh_mocks "$case_dir" 5656565656565656565656565656565656565656
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-quiet: merge failed"

  [ ! -s "$replies" ] \
    || fail "secondmate-merge-quiet: a quiet home reported routine build news upward: $(cat "$replies")"
  [ -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "secondmate-merge-quiet: the quiet merge was not recorded as handled"
  pass "a quiet secondmate home merges without a PR-ready or merged line upward"
}

test_secondmate_merge_reports_on_the_local_route() {
  local case_dir parent_status url
  url=https://github.com/example/repo/pull/62
  case_dir=$(make_home_case secondmate-merge-local local "$TMP_ROOT/secondmate-merge-local/parent")
  mkdir -p "$TMP_ROOT/secondmate-merge-local/parent/state"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : >"$case_dir/gh-axi.log"
  parent_status="$TMP_ROOT/secondmate-merge-local/parent/state/mate-x.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-local: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" <(sed -E 's/ \[at=[0-9]+\]//' "$parent_status") \
    "secondmate-merge-local: the landed PR did not reach the parent home's channel"
  [ ! -e "$case_dir/state/parent-replies.status" ] \
    || fail "secondmate-merge-local: a local-route report also wrote the remote reply channel"
  pass "a locally routed secondmate home reports the landed PR into its parent's own channel"
}

test_failed_merge_reports_nothing() {
  local case_dir rc
  case_dir=$(make_home_case failed-merge-silent remote)
  add_gh_mocks_merge_fails "$case_dir"
  : >"$case_dir/gh-axi.log"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "failed-merge-silent: a failed merge should propagate"
  # The registration's ready line is a fact of its own; only a merge line
  # would misreport the unlanded merge.
  assert_no_grep 'merged-task-x1' "$case_dir/state/parent-replies.status" \
    "failed-merge-silent: a merge that never landed was reported as landed"
  pass "a refused or failed merge reports no outcome"
}

test_gitlab_refusal_reports_nothing() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-refusal-silent state=merged)
  mkdir -p "$case_dir/home"
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' >"$case_dir/home/.fm-secondmate-parent"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-refusal-silent: a refused GitLab merge should exit non-zero"
  # Registration succeeds before the later GitLab pre-merge refusal, so the
  # PR-ready fact is expected; only a merged outcome would be false.
  assert_no_grep 'merged-task-x1' "$case_dir/state/parent-replies.status" \
    "gitlab-refusal-silent: a refused merge request was reported as landed"
  pass "a GitLab merge refused before the forge call reports no outcome"
}

test_gitlab_merge_reports_upward() {
  local case_dir url
  case_dir=$(make_gitlab_case gitlab-merge-reports)
  mkdir -p "$case_dir/home"
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' >"$case_dir/home/.fm-secondmate-parent"
  url=$MR_URL

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "gitlab-merge-reports: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" \
    <(sed -E 's/ \[at=[0-9]+\]//' "$case_dir/state/parent-replies.status") \
    "gitlab-merge-reports: a landed merge request was not reported upward"
  pass "a landed GitLab merge request is reported upward on the same channel"
}

test_queued_gitlab_merge_leaves_the_poll_armed() {
  local case_dir
  case_dir=$(make_gitlab_case queued-gitlab-merge)
  mkdir -p "$case_dir/home"
  : >"$case_dir/glab-stays-open"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" \
    || fail "queued-gitlab-merge: accepted merge command failed"

  assert_absent "$case_dir/state/.wake-queue" \
    "queued-gitlab-merge: a queued merge was reported as landed"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "queued-gitlab-merge: the merge poll was not left armed"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "queued-gitlab-merge: a queued merge was marked as reported"
  pass "a queued GitLab merge stays silent and leaves confirmation to the armed poll"
}

test_main_home_merge_leaves_a_durable_wake() {
  local case_dir url
  url=https://github.com/example/repo/pull/64
  case_dir=$(make_home_case main-merge-wake)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : >"$case_dir/gh-axi.log"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "main-merge-wake: merge failed"

  assert_grep "$url" "$case_dir/state/.wake-queue" \
    "main-merge-wake: a merge this home performed left no durable record naming the PR"
  [ "$(grep -c -F "$url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "main-merge-wake: one merge produced more than one durable record"
  assert_absent "$case_dir/state/parent-replies.status" \
    "main-merge-wake: a main home wrote a parent reply channel it does not have"
  pass "a merge a main home performs itself leaves one durable wake naming the PR"
}

test_queued_github_merge_leaves_the_poll_armed() {
  local case_dir url
  url=https://github.com/example/repo/pull/66
  case_dir=$(make_home_case queued-github-merge)
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  write_github_outcome "$case_dir" OPEN false true main
  : >"$case_dir/gh-axi.log"

  FM_TEST_GH_MERGE_STATE=open FM_TEST_HOME="$case_dir/home" \
    run_pr_merge "$case_dir" task-x1 "$url" \
      >"$case_dir/stdout" 2>"$case_dir/stderr" \
    || fail "queued-github-merge: accepted merge command failed"

  assert_absent "$case_dir/state/.wake-queue" \
    "queued-github-merge: a queued merge was reported as landed"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "queued-github-merge: the merge poll was not left armed"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "queued-github-merge: a queued merge was marked as reported"
  pass "a queued GitHub merge stays silent and leaves confirmation to the armed poll"
}

test_distinct_merged_prs_keep_distinct_wakes() {
  local case_dir first_url second_url
  first_url=https://github.com/example/repo/pull/68
  second_url=https://github.com/example/repo/pull/69
  case_dir=$(make_home_case distinct-merge-wakes)
  add_gh_mocks "$case_dir" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  : >"$case_dir/gh-axi.log"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$first_url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "distinct-merge-wakes: first merge failed"
  rm -f "$case_dir/state/task-x1.check.sh" \
    "$case_dir/state/task-x1.pr-poll" \
    "$case_dir/state/task-x1.pr-poll-registration"
  # The first PR's merge is already confirmed (the notified marker
  # fm_merge_outcome_report wrote), so the task's next PR is accepted with
  # pr= still bound to the first URL; no hand-edit of the recorded identity.
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$second_url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "distinct-merge-wakes: second merge failed"

  [ "$(grep -c -F "$first_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: first merge wake was missing or duplicated"
  [ "$(grep -c -F "$second_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: second merge wake was missing or duplicated"
  FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-wake-drain.sh" \
    >"$case_dir/drain.out" 2>"$case_dir/drain.err" \
    || fail "distinct-merge-wakes: wake drain failed"
  assert_grep "$first_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the first PR"
  assert_grep "$second_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the second PR"
  pass "distinct merged PRs for one task retain distinct captain-facing wakes"
}

test_uncommitted_marker_retry_is_never_silent() {
  local case_dir url count
  url=https://github.com/example/repo/pull/67
  case_dir=$(make_home_case uncommitted-wake-retry)
  add_gh_mocks "$case_dir" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  : >"$case_dir/gh-axi.log"
  cat >"$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  *.pr-poll-merge-notified)
    if mkdir "$FM_TEST_MARKER_FAILURE.claim" 2>/dev/null; then
      exit 1
    fi
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
  export FM_TEST_MARKER_FAILURE="$case_dir/marker-failure"
  export FM_TEST_REAL_MV
  FM_TEST_REAL_MV=$(command -v mv)

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "uncommitted-wake-retry: landed merge was reported as failed"
  assert_grep 'could not record the outcome' "$case_dir/stderr-1" \
    "uncommitted-wake-retry: failed marker commit was not loud"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "uncommitted-wake-retry: failed commit disarmed the retry poll"
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: failed marker commit lost the durable outcome"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: failed marker commit was treated as complete"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "uncommitted-wake-retry: retry failed"
  unset FM_TEST_MARKER_FAILURE FM_TEST_REAL_MV
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: retry left the merge silent"
  [ -f "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: retry did not commit the canonical marker"
  pass "an uncommitted marker retry preserves at least one durable outcome"
}

test_secondmate_without_parent_binding_is_loud() {
  local case_dir rc url
  url=https://github.com/example/repo/pull/65
  case_dir=$(make_home_case unbound-secondmate)
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : >"$case_dir/gh-axi.log"
  # A secondmate identity with no parent binding: exactly the seeding gap that
  # let three real merges land in silence.
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "unbound-secondmate: the merge itself landed and must not be reported as failed"
  assert_grep 'could not report it upward' "$case_dir/stderr" \
    "unbound-secondmate: a merge that could not be reported upward said nothing about it"
  assert_absent "$case_dir/state/.wake-queue" \
    "unbound-secondmate: a secondmate home fell back to the main-home record"
  pass "a secondmate home that cannot report upward says so instead of merging in silence"
}

test_github_behind_update_refuses_concurrent_head_change() {
  local case_dir rc scenario old_head raced_head updated_head actual_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  raced_head=cccccccccccccccccccccccccccccccccccccccc
  updated_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in no-pin expected-pin; do
    case_dir=$(make_case "github-behind-concurrent-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$updated_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$raced_head" > "$case_dir/github-head-after-view"
    printf '%s\n' "$updated_head" > "$case_dir/github-head-after-update"
    set -- --update-branch
    [ "$scenario" != expected-pin ] || set -- "$@" --expected-head "$old_head"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6189 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    actual_head=$(cat "$case_dir/github-server-head")
    [ "$actual_head" = "$raced_head" ] \
      || fail "github-behind-concurrent-$scenario: unchecked replacement head was changed to $actual_head; expected $raced_head"
    expect_code 1 "$rc" "github-behind-concurrent-$scenario: a concurrent push must refuse"
    assert_grep 'HTTP 422' "$case_dir/stderr" \
      "github-behind-concurrent-$scenario: refusal must surface the head-mismatch response"
    assert_absent "$case_dir/github-update-done" \
      "github-behind-concurrent-$scenario: the rejected update changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-concurrent-$scenario: merged after the head mismatch"
    [ "$(grep -c '/pulls/6189/update-branch' "$case_dir/gh.log")" -eq 1 ] \
      || fail "github-behind-concurrent-$scenario: must make one bound request without retrying the replacement head"
    assert_grep "api --method PUT repos/example/repo/pulls/6189/update-branch -f expected_head_sha=$old_head" \
      "$case_dir/gh.log" "github-behind-concurrent-$scenario: update did not name the preflight head"
  done
  pass "fm-pr-merge refuses a concurrent source-head change before updating, with or without --expected-head"
}

test_github_updated_head_other_refusals_stop_waiting() {
  local case_dir rc blocker waiting visibility visible_head reason reads advice violations=''
  local old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for visibility in updated delayed; do
    visible_head=$new_head
    [ "$visibility" != delayed ] || visible_head=$old_head
    for blocker in draft closed conflict required-source; do
      for waiting in pending missing; do
        case_dir=$(make_case "github-behind-blocker-$visibility-$blocker-$waiting")
        add_gh_mocks "$case_dir" "$old_head"
        write_github_required "$case_dir" ruleset:ci
        jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        jq --arg head "$visible_head" --arg waiting "$waiting" --arg blocker "$blocker" '
          .mergeStateStatus = "CLEAN" | .headRefOid = $head |
          .statusCheckRollup = (if $waiting == "pending" then
            [{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]
          else [] end) |
          if $blocker == "draft" then .isDraft = true
          elif $blocker == "closed" then .state = "CLOSED"
          elif $blocker == "conflict" then .mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"
          else . end' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
        printf '%s\n' "$visible_head" > "$case_dir/github-head-after-update"
        case "$blocker" in
          draft) reason='the pull request is a draft' ;;
          closed) reason='state is "CLOSED", not open' ;;
          conflict) reason='mergeStateStatus is DIRTY' ;;
          required-source)
            reason='the branch protection summary for base branch main could not be read'
            printf '%s\n' 'HTTP 502: required-check source unavailable' > "$case_dir/github-branch-fail-after-update"
            ;;
        esac
        set +e
        FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
          run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6190 --update-branch \
          > "$case_dir/stdout" 2> "$case_dir/stderr"
        rc=$?
        set -e
        expect_code 1 "$rc" "$visibility-$blocker-$waiting: the updated head must refuse"
        assert_grep "$reason" "$case_dir/stderr" "$visibility-$blocker-$waiting: missing the actual refusal reason"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "$visibility-$blocker-$waiting: merged despite a blocker"
        assert_absent "$case_dir/state/.control-task-x1.lock" "$visibility-$blocker-$waiting: task control lock remained held"
        assert_absent "$case_dir/state/.afk-contract.lock" "$visibility-$blocker-$waiting: away-authority lock remained held"
        [ "$(grep -c '/pulls/6190/update-branch' "$case_dir/gh.log")" -eq 1 ] \
          || fail "$visibility-$blocker-$waiting: the update request was repeated"
        reads=$(grep -c 'statusCheckRollup' "$case_dir/gh.log")
        advice=false
        if grep -q 'checks are not ready\|once its checks pass' "$case_dir/stderr"; then advice=true; fi
        printf 'observation: visibility=%s blocker=%s waiting=%s preflight_reads=%s retry_advice=%s\n' \
          "$visibility" "$blocker" "$waiting" "$reads" "$advice"
        # Collect every masking combination before reporting a regression failure.
        [ "$reads" -eq 2 ] || violations="$violations $visibility-$blocker-$waiting retried after the blocker;"
        [ "$advice" = false ] || violations="$violations $visibility-$blocker-$waiting suggested waiting for checks;"
      done
    done
  done
  [ -z "$violations" ] || fail "$violations"
  pass "fm-pr-merge immediately refuses draft, closed, conflicting, or unreadable updated heads despite pending or missing checks"
}

if [ "${FM_PR_MERGE_PROGRESS_ONLY:-0}" = 1 ]; then
  test_progress_notes_merge_rehearsal
  exit $?
fi

test_progress_notes_merge_rehearsal
test_github_updated_head_other_refusals_stop_waiting
test_github_behind_update_refuses_concurrent_head_change
test_github_zero_exit_queue_required_refuses_with_exact_retry
test_github_closed_unqueued_outcome_omits_retry_flags
test_github_agreeing_queue_rules_keep_retry_guidance
test_github_conflicting_queue_rules_report_ambiguity
test_verified_merge_records_pr_and_head
test_pr_metadata_is_recorded_before_the_forge_call
test_merge_failure_propagates_after_recording
test_github_open_unqueued_outcome_refuses
test_github_mergeable_unknown_retries_then_succeeds
test_github_mergeable_unknown_exhausts_bound_and_reports_pending
test_github_mergeable_unknown_retry_rechecks_checks
test_github_mergeable_conflicting_is_not_retried
test_github_unreadable_outcome_keeps_pr_bookkeeping
test_github_refusal_quotes_the_forge_output
test_github_unreadable_outcome_refusal_quotes_the_forge_output
test_github_accepted_queue_flags_do_not_echo_back_the_same_command
test_github_mismatched_queue_flags_still_name_the_retry
test_github_unrecognised_queue_method_still_names_the_queue
test_github_unreadable_queue_rules_are_not_reported_as_no_queue
test_github_plan_gated_403_reads_as_no_queue
test_github_no_queue_rule_says_nothing_about_a_queue
test_github_unmerged_fallback_cannot_replace_queue_aware_read
test_github_auto_merge_without_queue_refuses_legibly
test_github_failed_merge_never_claims_armed_auto_merge
test_github_failed_merge_with_queue_flags_never_claims_acceptance
test_github_failed_gh_read_falls_back_to_gh_axi
test_github_failed_merge_names_an_observed_landed_state
test_github_without_gh_still_uses_gh_axi_merge
test_github_without_gh_failed_read_keeps_bookkeeping
test_github_merged_outcome_is_verified
test_github_verified_merge_requires_poll_recording
test_github_queued_outcome_is_verified
test_github_queue_required_refusal_names_retry_flags
test_extra_merge_args_forwarded
test_missing_meta_refuses_before_merge
test_malformed_url_refuses_before_merge
test_help_prints_usage_and_exits_zero
test_rejects_unsafe_url_segments_before_recording
test_repo_override_args_refuse_before_recording
test_bundled_repo_override_args_refuse_before_recording
test_explicit_merge_method_not_overridden
test_method_equals_merge_method_not_overridden
test_parses_pr_url_for_gh_axi
test_github_still_forwards_sha_arg
test_gitlab_url_resolves_and_merges
test_gitlab_host_comes_from_the_url
test_gitlab_imposes_no_merge_method
test_gitlab_extra_args_forwarded
test_gitlab_merge_failure_propagates
test_gitlab_each_condition_refuses_independently
test_gitlab_reports_every_failing_condition
test_gitlab_stale_recorded_head_is_reported
test_gitlab_unreadable_state_refuses
test_gitlab_invalid_head_refuses
test_gitlab_missing_tool_refuses_before_recording
test_forgejo_url_resolves_and_merges
test_forgejo_login_resolves_from_the_host
test_forgejo_refuses_when_login_is_ambiguous
test_forgejo_each_condition_refuses_independently
test_forgejo_unconfigured_ci_refuses_as_none
test_forgejo_combined_status_reads_every_page
test_forgejo_stale_recorded_head_is_reported
test_forgejo_invalid_head_refuses
test_forgejo_missing_tool_refuses_before_recording
test_forgejo_rejected_merge_is_never_trusted_by_exit_status
test_forgejo_transient_confirm_read_failure_still_persists_authority
test_forgejo_merge_method_and_extra_args

# The merge gate asks whether the task is still held for the captain. A home
# that carries no backlog records no captain calls at all, so nothing can be
# held and the merge must proceed; a backlog that EXISTS but cannot be read may
# hide a live hold, so that one must refuse. The two states are distinct and
# only the second is a refusal.
test_absent_backlog_still_merges() {
  local case_dir rc
  case_dir=$(make_case absent-backlog-merges)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/data/backlog.md"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "absent-backlog-merges: a home with no backlog must still merge"
  assert_no_grep 'held for the captain' "$case_dir/stderr" \
    "absent-backlog-merges: an absent backlog was read as a captain hold"
  assert_logged_gh_merge "$case_dir" 61 example/repo --squash
  pass "fm-pr-merge proceeds when the home carries no backlog at all"
}

test_unreadable_backlog_refuses_the_merge() {
  local case_dir rc
  case_dir=$(make_case unreadable-backlog-refuses)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6262626262626262626262626262626262626262
  : > "$case_dir/gh-axi.log"
  chmod 000 "$case_dir/home/data/backlog.md"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$case_dir/home/data/backlog.md"

  expect_code 1 "$rc" "unreadable-backlog-refuses: an unreadable authority record must refuse"
  assert_grep 'refusing to merge' "$case_dir/stderr" \
    "unreadable-backlog-refuses: the refusal did not say it refused to merge"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-backlog-refuses: the forge merge ran despite an unreadable record"
  pass "fm-pr-merge refuses when the backlog exists but cannot be read"
}

test_unreadable_backend_config_refuses_the_merge() {
  local case_dir rc
  case_dir=$(make_case unreadable-backend-config-refuses)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6363636363636363636363636363636363636363
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/data/backlog.md"
  chmod 000 "$case_dir/home/.tasks.toml"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$case_dir/home/.tasks.toml"

  expect_code 1 "$rc" "unreadable-backend-config-refuses: an unreadable authority route must refuse"
  assert_grep 'tasks-axi backend configuration cannot be read' "$case_dir/stderr" \
    "unreadable-backend-config-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-backend-config-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its configured backend cannot be read"
}

test_unreadable_user_backend_config_refuses_the_merge() {
  local case_dir rc user_config
  case_dir=$(make_case unreadable-user-backend-config-refuses)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6464646464646464646464646464646464646464
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "$user_config"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$user_config"

  expect_code 1 "$rc" "unreadable-user-backend-config-refuses: an unreadable authority route must refuse"
  assert_grep "tasks-axi backend configuration cannot be read at $user_config" "$case_dir/stderr" \
    "unreadable-user-backend-config-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-user-backend-config-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its user backend configuration cannot be read"
}

test_untraversable_user_backend_config_directory_refuses_the_merge() {
  local case_dir rc user_config
  case_dir=$(make_case untraversable-user-backend-config-directory-refuses)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "${user_config%/*}"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 755 "${user_config%/*}"

  expect_code 1 "$rc" "untraversable-user-backend-config-directory-refuses: an unreadable authority route must refuse"
  assert_grep "tasks-axi backend configuration cannot be read at $user_config" "$case_dir/stderr" \
    "untraversable-user-backend-config-directory-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "untraversable-user-backend-config-directory-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its user backend configuration directory cannot be traversed"
}

test_absent_user_backend_config_directory_and_backlog_still_merge() {
  local case_dir rc
  case_dir=$(make_case absent-user-backend-config-directory-and-backlog-merges)
  mkdir -p "$case_dir/wt" "$case_dir/user-home"
  add_gh_mocks "$case_dir" 6767676767676767676767676767676767676767
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "absent-user-backend-config-directory-and-backlog-merges: sound defaults and no backlog must permit merging"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "absent-user-backend-config-directory-and-backlog-merges: the forge must merge exactly once"
  assert_logged_gh_merge "$case_dir" 67 example/repo --squash
  pass "fm-pr-merge proceeds once when its user configuration directory and backlog are genuinely absent"
}

test_backend_override_bypasses_unreadable_user_config() {
  local case_dir rc user_config
  case_dir=$(make_case backend-override-bypasses-unreadable-user-config)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6565656565656565656565656565656565656565
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "$user_config"

  set +e
  TASKS_AXI_BACKEND=markdown FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$user_config"

  expect_code 0 "$rc" "backend-override-bypasses-unreadable-user-config: an explicit backend must bypass config"
  assert_logged_gh_merge "$case_dir" 65 example/repo --squash
  pass "fm-pr-merge honors a backend override over an unreadable user configuration"
}

test_github_behind_update_requires_opt_in_and_passing_guards() {
  local case_dir rc scenario head
  head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  for scenario in no-consent red draft unreadable-authority away-queue; do
    case_dir=$(make_case "github-behind-guard-$scenario")
    add_gh_mocks "$case_dir" "$head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    case "$scenario" in
      red)
        jq '.statusCheckRollup[0].conclusion = "FAILURE"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      draft)
        jq '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      unreadable-authority) chmod 000 "$case_dir/home/data/backlog.md" ;;
      away-queue)
        printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
        write_away_record "$case_dir" --words 'merge task-x1 when green'
        ;;
    esac
    set +e
    if [ "$scenario" = no-consent ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 --update-branch \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    rc=$?
    set -e
    chmod 644 "$case_dir/home/data/backlog.md"
    [ "$rc" -ne 0 ] || fail "github-behind-guard-$scenario: the merge must refuse"
    assert_no_grep '/update-branch' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge reached the forge"
    [ "$(cat "$case_dir/github-head")" = "$head" ] \
      || fail "github-behind-guard-$scenario: the source head changed"
    if [ "$scenario" = no-consent ]; then
      assert_grep 'requires explicit --update-branch consent' "$case_dir/stderr" \
        "github-behind-guard-no-consent: refusal did not explain the opt-in"
    fi
  done
  pass "fm-pr-merge updates behind branches only with explicit opt-in after all guards pass"
}

test_github_behind_update_keeps_expected_head_pin() {
  local case_dir rc scenario expected old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in initial-mismatch updated-mismatch; do
    case_dir=$(make_case "github-behind-expected-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    expected=$old_head
    [ "$scenario" != initial-mismatch ] || expected=cccccccccccccccccccccccccccccccccccccccc
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6188 \
      --update-branch --expected-head "$expected" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-expected-$scenario: a mismatched head must refuse"
    assert_grep "not the expected head $expected" "$case_dir/stderr" \
      "github-behind-expected-$scenario: refusal must retain the caller's head pin"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-expected-$scenario: merged a head the caller did not pin"
    if [ "$scenario" = initial-mismatch ]; then
      assert_no_grep '/update-branch' "$case_dir/gh.log" \
        "github-behind-expected-$scenario: updated before the caller's head matched"
      [ "$(cat "$case_dir/github-head")" = "$old_head" ] \
        || fail "github-behind-expected-$scenario: changed the unapproved source head"
    else
      assert_grep "api --method PUT repos/example/repo/pulls/6188/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
        "github-behind-expected-$scenario: explicit consent should permit the update"
      [ "$(cat "$case_dir/github-head")" = "$new_head" ] \
        || fail "github-behind-expected-$scenario: the consented update did not advance"
    fi
  done
  pass "fm-pr-merge retains --expected-head before and after a consented behind-branch update"
}

test_github_updated_head_failure_refuses_without_waiting_for_pending() {
  local case_dir rc kind old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for kind in check-run status-context; do
    case_dir=$(make_case "github-behind-failed-and-pending-$kind")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" --arg kind "$kind" '
      .mergeStateStatus = "CLEAN" | .headRefOid = $head |
      .statusCheckRollup = (if $kind == "check-run" then
        [{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"},
         {"__typename":"CheckRun","name":"slow","status":"IN_PROGRESS","conclusion":null}]
      else
        [{"__typename":"StatusContext","context":"ci","state":"FAILURE"},
         {"__typename":"StatusContext","context":"slow","state":"PENDING"}]
      end)' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    set +e
    FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6185 --update-branch \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-failed-and-pending-$kind: a failed check must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal did not name the failure"
    assert_no_grep 'checks are not ready' "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal obscured failure with a timeout"
    [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
      || fail "github-behind-failed-and-pending-$kind: retried after a known failure"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-failed-and-pending-$kind: merged the failed head"
  done
  pass "fm-pr-merge refuses failed updated checks immediately while other checks are pending"
}

test_github_behind_updates_and_rechecks_before_merge() {
  local case_dir rc old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case github-behind-green)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-green: green updated head should merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6178/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-green: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6178 example/repo --merge
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-green: the updated head was not recorded before the merge"

  case_dir=$(make_case github-behind-delayed-head)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  cp "$case_dir/github-view.json" "$case_dir/github-view-after-update.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-delayed-head: the old visible head should be awaited: $(cat "$case_dir/stderr")"
  [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 3 ] \
    || fail "github-behind-delayed-head: did not wait for the new head"
  assert_grep "--match-head-commit $new_head" "$case_dir/gh.log" \
    "github-behind-delayed-head: did not merge the verified new head"
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-delayed-head: the updated head was not recorded before merging"

  case_dir=$(make_case github-behind-pending-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.statusCheckRollup[0].status = "COMPLETED" | .statusCheckRollup[0].conclusion = "SUCCESS"' \
    "$case_dir/github-view-after-update.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6180 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-pending-after-update: pending new check should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6180 example/repo --merge

  case_dir=$(make_case github-behind-red-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6179 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-red-after-update: failed new check must refuse"
  assert_grep "api --method PUT repos/example/repo/pulls/6179/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-red-after-update: the branch was not updated"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-behind-red-after-update: the failed new check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-red-after-update: the failed updated head was merged"
  grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "github-behind-red-after-update: the updated head was not recorded"
  case_dir=$(make_case github-behind-default-squash)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6181 --update-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-default-squash: default method should update and merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6181/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-default-squash: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6181 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6182 --update-branch -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-update: transient UNKNOWN should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6182 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-waived-red)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN" | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6186 --update-branch --allow-red ci -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-waived-red: UNKNOWN beside a waived failure should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6186 example/repo --squash

  case_dir=$(make_case github-behind-unreadable-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  printf '[]\n' > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6187 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-unreadable-after-update: an unreadable updated state must refuse"
  assert_grep 'could not read the GitHub pull request state' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: the read failure was not reported"
  assert_no_grep 'head moved again' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: a read failure was reported as a head change"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-unreadable-after-update: an unverified head was merged"

  case_dir=$(make_case github-behind-pending-cap)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6183 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-pending-cap: checks still pending past the cap must stop"
  assert_grep "api --method PUT repos/example/repo/pulls/6183/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-pending-cap: the branch was not updated"
  assert_grep "was updated to $new_head but its checks are not ready; run the merge again once its checks pass" "$case_dir/stderr" \
    "github-behind-pending-cap: the stop message was not printed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-pending-cap: an unverified head was merged"
  pass "fm-pr-merge updates a green behind branch and merges only after the new head is green"
}

test_github_red_checks_refuse_and_allow_red_waives_named() {
  local case_dir rc head
  head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  case_dir=$(make_case github-red-checks)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/80 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-red: a red check must refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "github-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-red: gh pr merge ran on a red PR"

  case_dir=$(make_case github-allow-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/81 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "github-allow-red: named waiver should merge"
  assert_logged_gh_merge "$case_dir" 81 example/repo --squash
  pass "fm-pr-merge refuses red GitHub checks and waives only a named --allow-red check"
}

# A draft cannot be merged, and neither can a pull request whose draft state the
# forge did not report as a boolean; both refuse before any merge call.
test_github_draft_or_unreadable_draft_state_refuses() {
  local case_dir rc head label filter
  head=dddddddddddddddddddddddddddddddddddddddd
  for label in draft unreadable; do
    case_dir=$(make_case "github-$label")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    case "$label" in
      draft) filter='.isDraft = true' ;;
      *) filter='del(.isDraft)' ;;
    esac
    jq -c "$filter" "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
    mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-$label: a pull request not read as non-draft must refuse"
    assert_grep "the pull request is a draft" "$case_dir/stderr" \
      "github-$label: the draft state was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-$label: gh pr merge ran without a non-draft reading"
    assert_no_grep 'declare a wait instead of done' "$case_dir/stderr" \
      "github-$label: the arm-time draft refusal preempted the merge refusal"
    grep -qxF 'pr=https://github.com/example/repo/pull/82' "$case_dir/state/task-x1.meta" \
      || fail "github-$label: pr= was not recorded before the merge refusal"
  done
  pass "fm-pr-merge refuses a draft pull request and one with no boolean draft state"
}

# When the base branch advances, GitHub cancels a pull request's in-flight run
# and re-triggers it, leaving the cancelled run in the rollup beside the passing
# re-run while reporting the pull request itself CLEAN. The merge must follow the
# current run rather than the one that re-run replaced.
test_superseded_failed_check_run_no_longer_refuses() {
  local case_dir head
  head=cccccccccccccccccccccccccccccccccccccccc
  case_dir=$(make_case github-superseded-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED CANCELLED 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-superseded-red: a failed run replaced by a passing re-run must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 90 example/repo --squash
  pass "fm-pr-merge merges when a failed check run was replaced by a passing re-run"
}

# Legacy status contexts remain independent from check runs, even when their
# reported names match.
test_check_runs_never_supersede_status_contexts() {
  local case_dir rc head
  head=cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd
  case_dir=$(make_case github-cross-check-kind)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(status_context ci FAILURE)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-cross-check-kind: a failing status context must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-cross-check-kind: the status context was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-cross-check-kind: a passing check run hid a failing status context"
  pass "fm-pr-merge never lets a check run supersede a legacy status context"
}

# The inverse, and the one that matters most: a check whose current run failed is
# still red however many earlier runs of it passed.
test_current_failed_check_run_still_refuses() {
  local case_dir rc head
  head=dddddddddddddddddddddddddddddddddddddddd
  case_dir=$(make_case github-current-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/91 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-current-red: a currently failing check must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-current-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-current-red: gh pr merge ran on a currently failing check"
  pass "fm-pr-merge still refuses when a check's current run failed after an earlier pass"
}

# Run generation follows startedAt rather than the order overlapping runs finish.
test_late_finishing_old_success_does_not_hide_current_failure() {
  local case_dir rc head
  head=dededededededededededededededededededede
  case_dir=$(make_case github-old-success-finishes-last)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:01Z 2026-01-01T00:00:10Z)" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:09Z 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/98 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-old-success-finishes-last: the later-started failure must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-old-success-finishes-last: the current failure was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-old-success-finishes-last: completion order hid the current failure"
  pass "fm-pr-merge uses start order when the old success finishes last"
}

# A cancelled old run may settle after the passing re-run that superseded it.
test_late_finishing_old_cancellation_is_superseded() {
  local case_dir head
  head=dfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdf
  case_dir=$(make_case github-old-cancellation-finishes-last)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED CANCELLED 2026-01-01T00:00:01Z 2026-01-01T00:00:10Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z 2026-01-01T00:00:09Z)"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/99 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-old-cancellation-finishes-last: the passing re-run must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 99 example/repo --squash
  pass "fm-pr-merge supersedes an old cancellation that finishes last"
}

# A re-run that has not finished proves nothing, so it can neither be superseded
# nor supersede: the check stays red whether the run it replaces passed or failed.
test_unfinished_rerun_keeps_a_check_red() {
  local case_dir rc head prior
  head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  for prior in FAILURE SUCCESS; do
    case_dir=$(make_case "github-pending-rerun-$prior")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    write_github_rollup_json "$case_dir" "$head" \
      "$(check_run ci COMPLETED "$prior" 2026-01-01T00:00:01Z)" \
      "$(check_run ci IN_PROGRESS - -)"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/92 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-pending-rerun-$prior: an unfinished re-run must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-pending-rerun-$prior: the pending check was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-pending-rerun-$prior: gh pr merge ran with a re-run still in flight"
  done
  pass "fm-pr-merge keeps a check red while its re-run is still in flight"
}

# Supersession is scoped to one check name, which is also the name --allow-red
# matches, so a newer passing check never clears a different check's failure.
test_supersession_never_crosses_check_names() {
  local case_dir rc head
  head=ffffffffffffffffffffffffffffffffffffffff
  case_dir=$(make_case github-cross-name)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/93 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-cross-name: another check passing must not clear this failure"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "github-cross-name: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-cross-name: gh pr merge ran on a red check of a different name"
  pass "fm-pr-merge never lets one check's pass clear another check's failure"
}

# Supersession has to be proven from the forge's own start timestamps, so a run
# GitHub dated in any other way is treated as undated and clears nothing.
test_undated_runs_never_supersede() {
  local case_dir rc spec label older newer
  local head=0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a
  set -- \
    'undated-failure|-|2026-01-01T00:00:09Z' \
    'undated-pass|2026-01-01T00:00:01Z|-' \
    'fractional-pass|2026-01-01T00:00:01Z|2026-01-01T00:00:09.500Z' \
    'offset-pass|2026-01-01T00:00:01Z|2026-01-01T00:00:09+00:00'
  for spec in "$@"; do
    label=${spec%%|*}
    older=${spec#*|}
    older=${older%%|*}
    newer=${spec##*|}
    case_dir=$(make_case "github-undated-$label")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    write_github_rollup_json "$case_dir" "$head" \
      "$(check_run ci COMPLETED FAILURE "$older")" \
      "$(check_run ci COMPLETED SUCCESS "$newer")"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/94 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-undated-$label: an unproven supersession must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-undated-$label: the red check was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-undated-$label: gh pr merge ran on an unproven supersession"
  done
  pass "fm-pr-merge clears a failure only on a proven later pass of the same check"
}

# A superseded failure changes nothing about the waiver: --allow-red still covers
# exactly the named check, still needs every other check green, and the merge is
# still bound to the verified head.
test_allow_red_still_waives_only_the_current_failure() {
  local case_dir rc head
  head=0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b
  case_dir=$(make_case github-superseded-allow-red-wrong-name)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 \
    --allow-red ci > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "superseded-allow-red-wrong-name: waiving the green check must not merge"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "superseded-allow-red-wrong-name: the unwaived red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "superseded-allow-red-wrong-name: gh pr merge ran with an unwaived red check"

  case_dir=$(make_case github-superseded-allow-red-named)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:09Z)"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/96 \
    --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "superseded-allow-red-named: the named waiver should merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 96 example/repo --squash
  pass "fm-pr-merge keeps --allow-red scoped to its named check beside a superseded failure"
}

test_allow_red_is_refused_while_away() {
  local case_dir rc head
  head=abababababababababababababababababababab
  case_dir=$(make_case github-allow-red-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away: --allow-red must be refused while away"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away: refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away: gh pr merge ran despite away --allow-red"

  case_dir=$(make_case github-allow-red-away-after-view)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away-after-view: late away publication must refuse --allow-red"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away-after-view: late refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away-after-view: gh pr merge ran after late away publication"
  pass "fm-pr-merge rechecks away presence before an attended red merge"
}

# A quiet-mode record is a present captain, not an away posture: the attended
# red-check waiver still works and the merge is recorded as attended.
test_quiet_record_keeps_merges_attended() {
  local case_dir head url
  head=adadadadadadadadadadadadadadadadadadadad
  url=https://github.com/example/repo/pull/84
  case_dir=$(make_case quiet-allow-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  FM_AFK_MODE=quiet write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "quiet-allow-red: the attended waiver was refused under quiet mode: $(cat "$case_dir/stderr")"
  assert_no_grep 'attended-only' "$case_dir/stderr" \
    "quiet-allow-red: quiet mode was treated as away"
  assert_logged_gh_merge "$case_dir" 84 example/repo --squash
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "quiet-allow-red: the persisted merge authority is not attended: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  pass "fm-pr-merge keeps a quiet-mode home's merges attended, the named red-check waiver included"
}

test_allow_red_requires_one_separate_name() {
  local case_dir rc head
  head=afafafafafafafafafafafafafafafafafafafaf

  case_dir=$(make_case github-allow-red-equals)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/87 \
    --allow-red=lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-equals: equals form must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-equals: gh pr merge ran for the equals alias"

  case_dir=$(make_case github-allow-red-duplicate)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 \
    --allow-red lint --allow-red unit > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-duplicate: duplicate waiver must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-duplicate: gh pr merge ran for duplicate waivers"
  pass "fm-pr-merge accepts exactly one separately named red-check waiver"
}

test_away_record_permits_any_green_merge_under_away_authority() {
  local case_dir rc url head
  head=acacacacacacacacacacacacacacacacacacacac
  url=https://github.com/example/repo/pull/83

  # No yolo, no per-task grant: the record's presence is the whole mechanical
  # fact, so a green merge proceeds and the ledger tags it away.
  case_dir=$(make_case away-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-green: a green merge under the record should succeed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-green: the durable outcome did not tag away"
  assert_no_grep 'away-grant' "$case_dir/state/.wake-queue" \
    "away-green: the retired away-grant tag reappeared"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = away ] \
    || fail "away-green: the persisted merge authority is not away: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"

  # A yolo=on task merges under the same away authority: the posture, not the
  # task's standing autonomy, is what the ledger records while away.
  case_dir=$(make_case away-yolo)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-yolo: yolo green merge should succeed"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-yolo: the durable outcome did not tag away"

  # --attended-override re-enables forge flags for an explicit instruction; it
  # never skips the record read, and the merge still lands under away authority.
  case_dir=$(make_case away-attended-override)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge it when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --attended-override \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-attended-override: a green merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-attended-override: the durable outcome did not tag away"

  # Without the record the merge is attended and the ledger row stays untagged.
  case_dir=$(make_case attended-untagged)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "attended-untagged: an attended green merge should succeed"
  case "$(grep -F "merge landed: task-x1 $url" "$case_dir/state/.wake-queue")" in
    *"$url") ;;
    *) fail "attended-untagged: the attended outcome carried an authority tag: $(grep -F 'merge landed' "$case_dir/state/.wake-queue")" ;;
  esac
  pass "while the away-posture record exists any green merge lands under away authority, yolo or not, and attended merges stay untagged"
}

# While the away-posture record exists main is parked, so the supervision
# branch actor may reach the merge gate - and meets exactly the gate main
# would: any task merges green at its live head under away authority, a red
# one is refused whatever the words say, and without the record the branch is
# refused at the role partition before any forge call
# (docs/pi-supervision-branch.md "Postures").
test_away_branch_actor_merges_green_under_the_record() {
  local case_dir rc url head
  head=dadadadadadadadadadadadadadadadadadadada
  url=https://github.com/example/repo/pull/93

  case_dir=$(make_case away-branch-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  FM_SUPERVISION_ACTOR=branch run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-attended: an attended branch must be refused at the partition"
  assert_grep 'the supervision branch never performs this action' "$case_dir/stderr" \
    "away-branch-attended: refusal lost the partition wording"
  [ ! -e "$case_dir/gh.log" ] || assert_no_grep 'pr ' "$case_dir/gh.log" \
    "away-branch-attended: gh ran for an attended branch merge"

  # No yolo and no grant list: the record alone relocates the green merge.
  case_dir=$(make_case away-branch-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-branch-green: a green merge must succeed for the branch under the record: $(cat "$case_dir/stderr")"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-green: the relocation note was not printed"
  assert_logged_gh_merge "$case_dir" 93 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-branch-green: the durable outcome did not tag away"

  # The green gate is absolute in this posture for the branch as for main: a
  # red check refuses on its own, and the attended waiver is refused too.
  case_dir=$(make_case away-branch-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-09-01T00:00:00Z"}'
  write_away_record "$case_dir" --words 'merge task-x1 even if lint is red'
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-branch-red: a red check must refuse the branch whatever the words say"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-branch-red: refusal did not name the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a red branch merge while away"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-branch-red: --allow-red must stay attended-only for the branch"
  assert_grep 'allow-red is attended-only' "$case_dir/stderr" \
    "away-branch-red: refusal did not name the attended-only waiver"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a waived red branch merge while away"
  pass "under the away-posture record the branch merges a green task, is refused on a red check with or without --allow-red, and is refused at the partition while attended"
}

# The race this closes: a branch merge passes the opening partition
# because the live record exists, then the captain returns and archives that
# record during the slow forge preflight. The locked authority recheck must
# treat that archive as absence and refuse the branch before gh pr merge.
# An empty away-record-after-view file is the mock's archive-during-view hook.
test_away_branch_refuses_when_record_archived_during_preflight() {
  local case_dir rc url head
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  url=https://github.com/example/repo/pull/127

  case_dir=$(make_case away-branch-archived-during-preflight)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  : > "$case_dir/away-record-after-view"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-archived-during-preflight: an archived record must refuse the branch under the lock"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: the opening partition never saw the live record"
  assert_grep 'the supervision branch never performs this action' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: refusal lost the partition wording"
  assert_grep 'pr view' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: the forge preflight never ran"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: gh pr merge ran after the record was archived"
  pass "a branch merge refuses under the lock when the away record is archived during preflight"
}

test_away_posture_refuses_asynchronous_merge_paths() {
  local case_dir rc url head merge_line
  head=abababababababababababababababababababab
  url=https://github.com/example/repo/pull/89

  case_dir=$(make_case away-auto-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-auto-refused: auto-merge must be attended-only"
  assert_grep '--auto is attended-only' "$case_dir/stderr" \
    "away-auto-refused: refusal did not name the asynchronous flag"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-auto-refused: gh pr merge ran for an away auto-merge request"

  case_dir=$(make_case away-queue-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-queue-refused: a required merge queue must refuse before submission"
  assert_grep 'merge-queue state does not prove an immediate merge' "$case_dir/stderr" \
    "away-queue-refused: refusal did not explain the away restriction"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-queue-refused: gh received a merge that could enter its queue"

  case_dir=$(make_gitlab_case away-gitlab-auto)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --auto-merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-auto: GitLab auto-merge must refuse"
  assert_grep 'GitLab auto-merge is attended-only' "$case_dir/stderr" \
    "away-gitlab-auto: refusal did not name auto-merge"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-auto: glab received an asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-configured merge_when_pipeline_succeeds=true)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-configured: configured auto-merge must refuse"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-configured: glab received a configured asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-sync)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-gitlab-sync: an immediate merge under the record should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *" --auto-merge=false") ;;
    *) fail "away-gitlab-sync: the final glab flag did not force an immediate merge: '$merge_line'" ;;
  esac
  pass "away posture permits immediate merges but refuses every asynchronous path"
}

test_away_record_does_not_bypass_red_or_identity() {
  local case_dir rc head
  head=adadadadadadadadadadadadadadadadadadadad
  case_dir=$(make_case away-record-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-record-red: the record must not waive red checks"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-record-red: C1 did not refuse the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-record-red: gh pr merge ran on a red PR while away"

  case_dir=$(make_case pr-identity-mismatch)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "pr-identity: a different recorded URL must refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "pr-identity: refusal did not name the recorded URL"
  pass "the away record does not bypass red checks, and a recorded pr= must match the URL"
}

test_unreadable_away_record_refuses_merge() {
  local case_dir rc
  case_dir=$(make_case away-unreadable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" aeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeae
  printf 'not-a-contract\n' > "$case_dir/state/.afk-contract"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-unreadable: an unreadable away record must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable: gh pr merge ran despite an unreadable record"
  pass "an unreadable away-posture record refuses the merge instead of skipping the record"
}

# The race this closes: the away record is read for merge authority and the
# forge is called afterwards, so an archive (the captain's return) or a
# replacement of the words landing in between would merge on authority that no
# longer holds.
# away_change_script writes the change the gh mock attempts from inside the
# forge call, which IS that window. Its body drives the real away-record
# commands /afk and the return use, never a file edit, and takes a one-second
# lock bound so a contended case refuses quickly instead of waiting.
away_change_script() {  # <case-dir> <name>; script body on stdin
  local case_dir=$1 name=$2 path
  path="$case_dir/$name"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'set -eu\n'
    printf 'export FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT=1\n'
    printf 'CONTRACT="%s/bin/fm-afk-contract.sh"\n' "$ROOT"
    cat
  } > "$path"
  chmod +x "$path"
  printf '%s\n' "$path"
}

# Two away-record changes, each attempted from inside the merge's critical
# section: the archive a captain return performs, and the replacement /afk with
# new words performs. Neither may land there, and the merge must still complete
# on the authority it read.
test_away_record_cannot_change_between_the_authority_read_and_the_merge() {
  local case_dir rc mutate
  case_dir=$(make_case away-archive-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" archive-at-merge <<'SH'
"$CONTRACT" archive
SH
  )

  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-archive-at-merge: the green merge should still land"
  [ -s "$case_dir/away-mutate-rc" ] \
    || fail "away-archive-at-merge: the archive was never attempted inside the merge"
  [ "$(cat "$case_dir/away-mutate-rc")" != 0 ] \
    || fail "away-archive-at-merge: the archive landed inside the merge's critical section"
  assert_grep 'locked by live process' "$case_dir/away-mutate-output" \
    "away-archive-at-merge: the refused archive did not name the live holder"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-archive-at-merge: the record this merge read was not still standing at the forge call"
  assert_grep "merge landed: task-x1 https://github.com/example/repo/pull/71 away" \
    "$case_dir/state/.wake-queue" \
    "away-archive-at-merge: the landed merge was not recorded under the away authority it read"
  # The lock goes with the merge rather than leaking: the captain's return
  # archives the record on its first try once the merge is done.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-afk-contract.sh" archive >/dev/null \
    || fail "away-archive-at-merge: the record stayed locked after the merge"

  case_dir=$(make_case away-replace-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" replace-at-merge <<'SH'
"$CONTRACT" enter --words 'hold everything for my return'
SH
  )
  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-replace-at-merge: the green merge should still land"
  [ "$(cat "$case_dir/away-mutate-rc" 2>/dev/null || true)" != 0 ] \
    || fail "away-replace-at-merge: the replacement landed inside the critical section"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-replace-at-merge: the words were replaced inside the merge's critical section"
  pass "no away-record archive or replacement lands between the authority read and the merge"
}

# The same serialization from the other side. A record change that wins the
# race lands BEFORE the in-lock authority read, and the merge then answers to
# what it finds there: an unreadable record refuses rather than merging on the
# record the opening partition saw. The lock decides an order, it never lets a
# stale read through.
test_a_record_made_unreadable_before_the_merge_refuses_it() {
  local case_dir rc
  case_dir=$(make_case away-unreadable-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d
  printf 'not-a-contract\n' > "$case_dir/away-record-after-view"
  write_away_record "$case_dir" --words 'merge task-x1 when green'

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "away-unreadable-before-merge: a record made unreadable before the authority read must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable-before-merge: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable-before-merge: gh pr merge ran on a record that could not be read"
  pass "a record made unreadable before the merge's own authority read refuses the merge"
}

# Fail closed. The lock is what makes the authority read and the merge one
# action, so a merge that cannot take it has no locked window to merge in and
# refuses - including on this attended case, where the record is absent and
# there is no away authority to read at all.
test_merge_refuses_when_the_away_record_cannot_be_locked() {
  local case_dir rc holder_pid i lock
  case_dir=$(make_case away-lock-unavailable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e
  lock="$case_dir/state/.afk-contract.lock"

  FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 10
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$case_dir/holder.ready" "$case_dir/release-holder" &
  holder_pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$case_dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$case_dir/holder.ready" ] \
    || { kill "$holder_pid" 2>/dev/null || true; fail "away-lock-unavailable: the fixture never took the record lock"; }

  export FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT=1
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT
  : > "$case_dir/release-holder"
  wait "$holder_pid" || fail "away-lock-unavailable: the fixture holder did not release cleanly"

  expect_code 1 "$rc" "away-lock-unavailable: an unlockable away record must refuse the merge"
  assert_grep 'could not be locked for the merge' "$case_dir/stderr" \
    "away-lock-unavailable: refusal did not name the lock it could not take"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-lock-unavailable: gh pr merge ran without the away-record lock"
  pass "a merge that cannot lock the away record refuses instead of merging unlocked"
}

test_allow_red_refused_on_gitlab() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-allow-red)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-allow-red: --allow-red must not apply on GitLab"
  assert_grep '--allow-red does not apply to GitLab' "$case_dir/stderr" \
    "gitlab-allow-red: refusal did not name GitLab"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-allow-red: glab ran despite --allow-red"
  pass "fm-pr-merge refuses --allow-red on GitLab"
}

# A required check that never reported has no entry in the rollup at all, so
# it can only be found missing by reading the forge's own required set. Each
# case drives the GitHub path through the public entrypoint with a faked forge.
# Args: case_dir pr_number [merge args]...; sets RC.
run_required_case() {
  local case_dir=$1 number=$2
  shift 2
  set +e
  run_pr_merge "$case_dir" task-x1 "https://github.com/example/repo/pull/$number" "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_required_producer_identity() {
  local case_dir head kind variant expected app
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for kind in classic ruleset; do
    for variant in wrong correct unreadable malformed stale waived; do
      case_dir=$(make_case "required-producer-$kind-$variant")
      add_gh_mocks "$case_dir" "$head"
      write_github_required "$case_dir" "$kind:ci"
      if [ "$kind" = classic ]; then
        jq '.protection.required_status_checks.checks[0].app_id = 15368' \
          "$case_dir/github-branch.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-branch.json"
      else
        jq '.[1].parameters.required_status_checks[0].integration_id = 15368' \
          "$case_dir/github-required-rules.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-required-rules.json"
      fi
      app=42
      [ "$variant" != correct ] || app=15368
      printf '{"check_runs":[{"name":"ci","app":{"id":%s},"head_sha":"%s"}]}\n' \
        "$app" "$head" > "$case_dir/github-runs.json"
      case "$variant" in
        unreadable) rm "$case_dir/github-runs.json" ;;
        malformed) printf '{}' > "$case_dir/github-runs.json" ;;
        stale) printf '{"check_runs":[{"name":"ci","app":{"id":15368},"head_sha":"bbbb"}]}' > "$case_dir/github-runs.json" ;;
      esac
      expected=1
      if [ "$variant" = waived ]; then
        run_required_case "$case_dir" 110 --attended-override --allow-missing ci -- --admin
        expected=0
      else
        run_required_case "$case_dir" 110 --attended-override -- --admin
        [ "$variant" != correct ] || expected=0
      fi
      expect_code "$expected" "$RC" "producer-$kind-$variant: $(cat "$case_dir/stderr")"
      if [ "$expected" = 1 ]; then
        assert_grep "required check 'ci' has not reported" "$case_dir/stderr" "producer absence not reported"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "wrong producer reached merge"
      else
        assert_grep 'pr merge' "$case_dir/gh.log" "accepted producer did not merge"
      fi
      case "$variant" in
        unreadable|malformed|stale)
          assert_grep 'required check producers at head' "$case_dir/stderr" "producer read error not reported" ;;
      esac
    done
  done
  pass "fm-pr-merge enforces required producer identity and named waivers"
}

# A head with hundreds of long-named check runs makes even the retained
# producer set (name and app id per run) larger than the 128 KB Linux allows
# one command-line argument, so it must reach jq without passing through argv.
test_required_producer_identity_survives_a_large_check_run_set() {
  local case_dir head
  head=a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2
  case_dir=$(make_case required-producer-large)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci
  jq '.protection.required_status_checks.checks[0].app_id = 15368' \
    "$case_dir/github-branch.json" > "$case_dir/updated.json"
  mv "$case_dir/updated.json" "$case_dir/github-branch.json"
  jq -nc --arg head "$head" --arg pad "$(printf '%0500d' 0)" '
    {check_runs: ([range(300) | {name: "job-\(.)-\($pad)", app: {id: 42}, head_sha: $head}]
      + [{name: "ci", app: {id: 15368}, head_sha: $head}])}' \
    > "$case_dir/github-runs.json"
  [ "$(jq -c '[.check_runs[] | {name, app: {id: .app.id}}]' "$case_dir/github-runs.json" | wc -c)" -gt 131072 ] \
    || fail "producer-large: the retained producer set must exceed one argument's 128 KB limit"
  run_required_case "$case_dir" 112 --attended-override -- --admin
  expect_code 0 "$RC" "producer-large: a green required check must merge: $(cat "$case_dir/stderr")"
  assert_grep 'pr merge' "$case_dir/gh.log" "producer-large: the accepted producer did not merge"
  pass "fm-pr-merge reads a check-run set larger than one command-line argument"
}

# A commit status carries no app id to compare, so an app-bound required context
# that arrives as a green status matches by name, while the same context left
# unreported still refuses.
test_app_bound_required_status_context_matches_by_name() {
  local case_dir head kind variant
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  for kind in classic ruleset; do
    for variant in reported absent; do
      case_dir=$(make_case "required-app-status-$kind-$variant")
      add_gh_mocks "$case_dir" "$head"
      if [ "$variant" = reported ]; then
        write_github_rollup_json "$case_dir" "$head" \
          "$(check_run ci COMPLETED SUCCESS)" \
          "$(status_context 'license/cla' SUCCESS)"
      fi
      write_github_required "$case_dir" "$kind:license/cla"
      if [ "$kind" = classic ]; then
        jq '.protection.required_status_checks.checks[0].app_id = 865473' \
          "$case_dir/github-branch.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-branch.json"
      else
        jq '.[1].parameters.required_status_checks[0].integration_id = 865473' \
          "$case_dir/github-required-rules.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-required-rules.json"
      fi
      printf '{"check_runs":[{"name":"ci","app":{"id":42},"head_sha":"%s"}]}\n' \
        "$head" > "$case_dir/github-runs.json"
      run_required_case "$case_dir" 111
      if [ "$variant" = reported ]; then
        expect_code 0 "$RC" "app-status-$kind-reported: a green app-bound status must merge: $(cat "$case_dir/stderr")"
        assert_logged_gh_merge "$case_dir" 111 example/repo --squash
      else
        expect_code 1 "$RC" "app-status-$kind-absent: an unreported app-bound status must refuse"
        assert_grep "required check 'license/cla' has not reported" "$case_dir/stderr" \
          "app-status-$kind-absent: the unreported status was not named"
        assert_no_grep 'pr merge' "$case_dir/gh.log" \
          "app-status-$kind-absent: gh pr merge ran with the status unreported"
      fi
    done
  done
  pass "fm-pr-merge matches an app-bound required commit status by name"
}

test_required_partial_reads_report_all_failures() {
  local case_dir head variant
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for variant in branch rules both; do
    case_dir=$(make_case "required-partial-$variant")
    add_gh_mocks "$case_dir" "$head"
    write_github_required "$case_dir" classic:validate ruleset:lint
    case "$variant" in
      branch|both) printf 'read failed' > "$case_dir/github-branch-fail" ;;
    esac
    case "$variant" in
      rules|both) printf 'read failed' > "$case_dir/github-required-rules-fail" ;;
    esac
    run_required_case "$case_dir" 111
    expect_code 1 "$RC" "partial-$variant must refuse"
    case "$variant" in
      branch|both) assert_grep 'branch protection summary for base branch main could not be read' "$case_dir/stderr" "lost branch error" ;;
    esac
    case "$variant" in
      rules|both) assert_grep 'branch rules for base branch main could not be read' "$case_dir/stderr" "lost rules error" ;;
    esac
    case "$variant" in
      branch) assert_grep "required check 'lint' has not reported" "$case_dir/stderr" "lost rules requirement" ;;
      rules) assert_grep "required check 'validate' has not reported" "$case_dir/stderr" "lost classic requirement" ;;
    esac
    assert_no_grep 'pr merge' "$case_dir/gh.log" "partial read reached merge"
  done
  pass "fm-pr-merge reports known missing checks and all independent read errors"
}

test_required_check_that_never_reported_refuses() {
  local case_dir head kind
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for kind in classic ruleset; do
    case_dir=$(make_case "github-required-absent-$kind")
    add_gh_mocks "$case_dir" "$head"
    write_github_required "$case_dir" "$kind:ci" "$kind:validate"
    run_required_case "$case_dir" 90
    expect_code 1 "$RC" "required-absent-$kind: an unreported required check must refuse"
    assert_grep "required check 'validate' has not reported at head $head" "$case_dir/stderr" \
      "required-absent-$kind: the unreported required check was not named"
    assert_grep 'these required checks have not reported: validate' "$case_dir/stderr" \
      "required-absent-$kind: the summary did not name the unreported check"
    assert_no_grep "required check 'ci'" "$case_dir/stderr" \
      "required-absent-$kind: a reported green required check was called missing"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "required-absent-$kind: gh pr merge ran with a required check unreported"
    assert_no_grep 'verified: ' "$case_dir/stderr" \
      "required-absent-$kind: the refusal still claimed a verified head"
  done
  pass "fm-pr-merge refuses when a required check from branch protection or a ruleset never reported"
}

test_required_checks_reported_and_green_merge() {
  local case_dir head
  head=a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2
  case_dir=$(make_case github-required-present)
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS)" \
    "$(status_context 'license/cla' SUCCESS)"
  write_github_required "$case_dir" classic:ci ruleset:license/cla ruleset:ci
  run_required_case "$case_dir" 91
  expect_code 0 "$RC" "required-present: every required check reported and green must merge: $(cat "$case_dir/stderr")"
  assert_grep 'api repos/example/repo/branches/main' "$case_dir/gh.log" \
    "required-present: the branch protection summary was not read"
  assert_grep 'api --paginate repos/example/repo/rules/branches/main' "$case_dir/gh.log" \
    "required-present: the branch rules were not read"
  assert_grep "every unwaived required check reported and every unwaived check green at head $head" \
    "$case_dir/stderr" "required-present: the verified line did not state the required checks reported"
  assert_logged_gh_merge "$case_dir" 91 example/repo --squash
  pass "fm-pr-merge merges when every required check reported and is green"
}

test_red_and_unreported_checks_are_reported_together() {
  local case_dir head
  head=a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3
  case_dir=$(make_case github-red-and-unreported)
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run lint COMPLETED FAILURE)"
  sed 's/"isDraft":false/"isDraft":true/' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  write_github_required "$case_dir" classic:lint ruleset:validate
  run_required_case "$case_dir" 92
  expect_code 1 "$RC" "red-and-unreported: must refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "red-and-unreported: the draft condition was dropped"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "red-and-unreported: the red check was dropped"
  assert_grep "required check 'validate' has not reported" "$case_dir/stderr" \
    "red-and-unreported: the unreported required check was dropped"
  assert_grep 'these checks are not green: lint' "$case_dir/stderr" \
    "red-and-unreported: the red summary was dropped"
  assert_grep 'these required checks have not reported: validate' "$case_dir/stderr" \
    "red-and-unreported: the unreported summary was dropped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "red-and-unreported: gh pr merge ran"
  pass "fm-pr-merge reports a red check and an unreported required check together with every other failure"
}

test_unreadable_required_set_refuses() {
  local case_dir head label
  head=a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4
  for label in branch-read-fails branch-shape rules-read-fails rules-forbidden rules-shape; do
    case_dir=$(make_case "github-required-unreadable-$label")
    add_gh_mocks "$case_dir" "$head"
    case "$label" in
      branch-read-fails)
        printf 'gh: Not Found (HTTP 404)\n' > "$case_dir/github-branch-fail"
        ;;
      branch-shape)
        printf '{"name":"main","protected":true}\n' > "$case_dir/github-branch.json"
        ;;
      rules-read-fails)
        printf 'gh: Not Found (HTTP 404)\n' > "$case_dir/github-required-rules-fail"
        ;;
      rules-forbidden)
        printf 'gh: Resource not accessible by personal access token (HTTP 403)\n' \
          > "$case_dir/github-required-rules-fail"
        ;;
      rules-shape)
        printf '[{"type":"required_status_checks","parameters":{}}]\n' \
          > "$case_dir/github-required-rules.json"
        ;;
    esac
    # A waiver names one check, so it can never stand in for a required set
    # that could not be read.
    run_required_case "$case_dir" 93 --allow-missing validate
    expect_code 1 "$RC" "required-unreadable-$label: an unreadable required set must refuse"
    case "$label" in
      branch-*)
        assert_grep 'the branch protection summary for base branch main could not be read, so a required check that has not reported cannot be ruled out' \
          "$case_dir/stderr" "required-unreadable-$label: the refusal did not name the unreadable source"
        ;;
      rules-*)
        assert_grep 'the branch rules for base branch main could not be read, so a required check that has not reported cannot be ruled out' \
          "$case_dir/stderr" "required-unreadable-$label: the refusal did not name the unreadable source"
        ;;
    esac
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "required-unreadable-$label: gh pr merge ran on an unreadable required set"
  done

  # GitHub's plan-gated refusal means the repository cannot have branch rules
  # at all, which is a readable answer, so the classic set alone decides.
  case_dir=$(make_case github-required-plan-gated)
  add_gh_mocks "$case_dir" "$head"
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n' \
    > "$case_dir/github-required-rules-fail"
  run_required_case "$case_dir" 94
  expect_code 0 "$RC" "required-plan-gated: a plan without branch rules must not read as unreadable: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 94 example/repo --squash

  case_dir=$(make_case github-required-plan-gated-classic-absent)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:validate
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n' \
    > "$case_dir/github-required-rules-fail"
  run_required_case "$case_dir" 95
  expect_code 1 "$RC" "required-plan-gated-classic-absent: a classic required check must still be enforced"
  assert_grep "required check 'validate' has not reported" "$case_dir/stderr" \
    "required-plan-gated-classic-absent: the unreported classic check was not named"
  pass "fm-pr-merge refuses when the required checks cannot be read, and tells a plan without rules apart"
}

test_allow_missing_waives_only_the_named_unreported_check() {
  local case_dir head
  head=a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5

  case_dir=$(make_case github-allow-missing-named)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci ruleset:validate
  run_required_case "$case_dir" 96 --allow-missing validate
  expect_code 0 "$RC" "allow-missing-named: the named waiver should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 96 example/repo --squash

  case_dir=$(make_case github-allow-missing-other-missing)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate ruleset:e2e
  run_required_case "$case_dir" 97 --allow-missing validate
  expect_code 1 "$RC" "allow-missing-other-missing: another unreported check must still refuse"
  assert_grep "required check 'e2e' has not reported" "$case_dir/stderr" \
    "allow-missing-other-missing: the other unreported check was not named"
  assert_no_grep "required check 'validate'" "$case_dir/stderr" \
    "allow-missing-other-missing: the waived check was still reported"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-other-missing: gh pr merge ran with an unwaived unreported check"

  case_dir=$(make_case github-allow-missing-other-red)
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_github_required "$case_dir" ruleset:validate
  run_required_case "$case_dir" 98 --allow-missing validate
  expect_code 1 "$RC" "allow-missing-other-red: a red check must still refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "allow-missing-other-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-other-red: gh pr merge ran with a red check"

  # The waiver covers absence only: a required check that did report red is
  # not missing, and waiving it takes --allow-red.
  case_dir=$(make_case github-allow-missing-names-red)
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_github_required "$case_dir" classic:lint
  run_required_case "$case_dir" 99 --allow-missing lint
  expect_code 1 "$RC" "allow-missing-names-red: a reported red check must not be waived as missing"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "allow-missing-names-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-names-red: gh pr merge ran with a red required check"
  pass "fm-pr-merge --allow-missing waives only its named unreported check"
}

test_allow_missing_follows_the_allow_red_rules() {
  local case_dir head
  head=a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6

  case_dir=$(make_case github-allow-missing-equals)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  run_required_case "$case_dir" 100 --allow-missing=validate
  expect_code 2 "$RC" "allow-missing-equals: the equals form must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-equals: gh pr merge ran for the equals form"

  case_dir=$(make_case github-allow-missing-duplicate)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate ruleset:e2e
  run_required_case "$case_dir" 101 --allow-missing validate --allow-missing e2e
  expect_code 2 "$RC" "allow-missing-duplicate: a second waiver must be refused"
  assert_grep '--allow-missing may be specified only once' "$case_dir/stderr" \
    "allow-missing-duplicate: the refusal did not say single use"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-duplicate: gh pr merge ran for two waivers"

  case_dir=$(make_case github-allow-missing-away)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_required_case "$case_dir" 102 --allow-missing validate
  expect_code 2 "$RC" "allow-missing-away: the waiver must be refused while away"
  assert_grep '--allow-missing is attended-only' "$case_dir/stderr" \
    "allow-missing-away: the refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-away: gh pr merge ran despite an away waiver"

  case_dir=$(make_case github-allow-missing-away-after-view)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
  run_required_case "$case_dir" 102 --allow-missing validate
  expect_code 2 "$RC" "allow-missing-away-after-view: late away publication must refuse the waiver"
  assert_grep '--allow-missing is attended-only' "$case_dir/stderr" \
    "allow-missing-away-after-view: the late refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-away-after-view: gh pr merge ran after late away publication"

  case_dir=$(make_case github-unreported-away)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_required_case "$case_dir" 103
  expect_code 1 "$RC" "unreported-away: the away record must not waive an unreported check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreported-away: gh pr merge ran with an unreported check while away"

  case_dir=$(make_gitlab_case gitlab-allow-missing)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-missing validate \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 2 "$RC" "gitlab-allow-missing: the waiver must not apply on GitLab"
  assert_grep '--allow-missing does not apply to GitLab' "$case_dir/stderr" \
    "gitlab-allow-missing: the refusal did not name GitLab"
  assert_grep '--allow-no-pipeline waives only a merge request with no head pipeline' "$case_dir/stderr" \
    "gitlab-allow-missing: the refusal did not point at the GitLab no-pipeline waiver"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-allow-missing: glab ran despite the waiver"
  pass "fm-pr-merge --allow-missing is single use, attended-only, and GitHub-only like --allow-red"
}

test_allow_red_refused_on_forgejo() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-allow-red)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-allow-red: --allow-red must not apply on Forgejo"
  assert_grep '--allow-red does not apply to Forgejo' "$case_dir/stderr" \
    "forgejo-allow-red: refusal did not name Forgejo"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-allow-red: tea ran despite --allow-red"
  pass "fm-pr-merge refuses --allow-red on Forgejo"
}

test_allow_missing_refused_on_forgejo() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-allow-missing)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-missing validate \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-allow-missing: --allow-missing must not apply on Forgejo"
  assert_grep '--allow-missing does not apply to Forgejo' "$case_dir/stderr" \
    "forgejo-allow-missing: refusal did not name Forgejo"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-allow-missing: tea ran despite --allow-missing"
  pass "fm-pr-merge refuses --allow-missing on Forgejo"
}

# --allow-no-pipeline is for a GitLab repository that deliberately runs no merge
# request pipeline: it waives only a head_pipeline GitLab reports as null, and
# the merge stays bound to the verified head.
test_allow_no_pipeline_merges_only_a_null_head_pipeline() {
  local case_dir rc merge_line name spec expected
  case_dir=$(make_gitlab_case gitlab-no-pipeline-waived pipeline=null)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "gitlab-no-pipeline-waived: a merge request with no head pipeline should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-no-pipeline-waived: unexpected merge invocation: '$merge_line'"
  assert_grep "at head $MR_HEAD, with no head pipeline, waived by --allow-no-pipeline" "$case_dir/stderr" \
    "gitlab-no-pipeline-waived: the waived verification was not reported"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-flag-absent pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-flag-absent: no head pipeline must still refuse by default"
  assert_grep 'the head pipeline status is "none", not success' "$case_dir/stderr" \
    "gitlab-no-pipeline-flag-absent: the refusal did not name the missing pipeline"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-flag-absent: a merge was attempted without the waiver"

  # A pipeline that exists is a verdict, never an absence, so the waiver does
  # not reach it; and every other condition still holds beside the waiver.
  set -- \
    "failed|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "running|pipeline_status=running|the head pipeline status is \"running\", not success" \
    "canceled|pipeline_status=canceled|the head pipeline status is \"canceled\", not success" \
    "stale|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "not-mergeable|pipeline=null detail=ci_must_pass|detailed_merge_status is \"ci_must_pass\", not mergeable" \
    "discussions|pipeline=null discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "conflicts|pipeline=null conflicts=true|has_conflicts is \"true\", not false"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    # shellcheck disable=SC2086 # the field list is deliberately word-split
    case_dir=$(make_gitlab_case "gitlab-no-pipeline-refuse-$name" ${spec%%|*})
    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "gitlab-no-pipeline-refuse-$name: the waiver must not merge"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-no-pipeline-refuse-$name: the refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-no-pipeline-refuse-$name: a merge was attempted despite the refusal"
  done

  # An absent head_pipeline field is unreadable state, not a reported absence.
  case_dir=$(make_gitlab_case gitlab-no-pipeline-field-missing)
  "$JQ_BIN" -c 'del(.head_pipeline)' "$case_dir/mr.json" > "$case_dir/mr.json.new"
  mv "$case_dir/mr.json.new" "$case_dir/mr.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-field-missing: an unread pipeline field must not be waived"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-field-missing: a merge was attempted on an unread pipeline field"
  pass "fm-pr-merge --allow-no-pipeline waives only a null GitLab head pipeline and keeps every other condition"
}

test_allow_no_pipeline_is_attended_only_and_gitlab_only() {
  local case_dir rc head
  case_dir=$(make_gitlab_case gitlab-no-pipeline-away pipeline=null)
  write_away_record "$case_dir" --words 'merge task-x1'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-away: the waiver must be refused while away"
  assert_grep '--allow-no-pipeline is attended-only' "$case_dir/stderr" \
    "gitlab-no-pipeline-away: the refusal did not name attended-only"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-away: glab merged despite an away waiver"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-equals pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline=true \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-equals: a value must be refused"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-no-pipeline-equals: glab ran for a valued flag"

  head=abababababababababababababababababababab
  case_dir=$(make_case github-no-pipeline)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-no-pipeline: the waiver must not apply on GitHub"
  assert_grep '--allow-no-pipeline applies only to GitLab' "$case_dir/stderr" \
    "github-no-pipeline: the refusal did not name GitLab"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-no-pipeline: gh pr merge ran despite the waiver"

  case_dir=$(make_forgejo_case forgejo-no-pipeline)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-no-pipeline: the waiver must not apply on Forgejo"
  assert_grep '--allow-no-pipeline applies only to GitLab' "$case_dir/stderr" \
    "forgejo-no-pipeline: the refusal did not name GitLab"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-no-pipeline: tea ran despite the waiver"
  pass "fm-pr-merge --allow-no-pipeline is attended-only, takes no value, and applies only to GitLab"
}

test_gitlab_head_override_args_refuse_before_recording
test_secondmate_merge_reports_upward_once
test_quiet_secondmate_merge_reports_nothing_upward
test_secondmate_merge_reports_on_the_local_route
test_gitlab_merge_reports_upward
test_queued_gitlab_merge_leaves_the_poll_armed
test_failed_merge_reports_nothing
test_gitlab_refusal_reports_nothing
test_main_home_merge_leaves_a_durable_wake
test_queued_github_merge_leaves_the_poll_armed
test_distinct_merged_prs_keep_distinct_wakes
test_uncommitted_marker_retry_is_never_silent
test_secondmate_without_parent_binding_is_loud
test_absent_backlog_still_merges
test_unreadable_backlog_refuses_the_merge
test_unreadable_backend_config_refuses_the_merge
test_unreadable_user_backend_config_refuses_the_merge
test_untraversable_user_backend_config_directory_refuses_the_merge
test_absent_user_backend_config_directory_and_backlog_still_merge
test_backend_override_bypasses_unreadable_user_config
test_github_behind_update_requires_opt_in_and_passing_guards
test_github_behind_update_keeps_expected_head_pin
test_github_updated_head_failure_refuses_without_waiting_for_pending
test_github_behind_updates_and_rechecks_before_merge
test_github_red_checks_refuse_and_allow_red_waives_named
test_github_draft_or_unreadable_draft_state_refuses
test_superseded_failed_check_run_no_longer_refuses
test_check_runs_never_supersede_status_contexts
test_current_failed_check_run_still_refuses
test_late_finishing_old_success_does_not_hide_current_failure
test_late_finishing_old_cancellation_is_superseded
test_unfinished_rerun_keeps_a_check_red
test_supersession_never_crosses_check_names
test_undated_runs_never_supersede
test_allow_red_still_waives_only_the_current_failure
test_allow_red_is_refused_while_away
test_quiet_record_keeps_merges_attended
test_allow_red_requires_one_separate_name
test_away_record_permits_any_green_merge_under_away_authority
test_away_branch_actor_merges_green_under_the_record
test_away_branch_refuses_when_record_archived_during_preflight
test_away_posture_refuses_asynchronous_merge_paths
test_away_plan_gated_403_does_not_block_the_merge
test_away_record_does_not_bypass_red_or_identity
test_unreadable_away_record_refuses_merge
test_away_record_cannot_change_between_the_authority_read_and_the_merge
test_a_record_made_unreadable_before_the_merge_refuses_it
test_merge_refuses_when_the_away_record_cannot_be_locked
test_allow_red_refused_on_gitlab
test_required_check_that_never_reported_refuses
test_required_checks_reported_and_green_merge
test_red_and_unreported_checks_are_reported_together
test_unreadable_required_set_refuses
test_allow_missing_waives_only_the_named_unreported_check
test_allow_missing_follows_the_allow_red_rules

test_required_producer_identity
test_required_producer_identity_survives_a_large_check_run_set
test_app_bound_required_status_context_matches_by_name
test_required_partial_reads_report_all_failures
test_allow_red_refused_on_forgejo
test_allow_missing_refused_on_forgejo
test_allow_no_pipeline_merges_only_a_null_head_pipeline
test_allow_no_pipeline_is_attended_only_and_gitlab_only
test_expected_head_matching_reaches_each_forge
test_expected_head_mismatch_refuses_before_merge
test_climb_merge_pins_the_scored_head
test_fix_check_gates_the_merge
test_review_links_gate_the_merge
test_unproven_links_block_only_their_build
test_review_counts_only_for_its_build_head_and_reviewer
test_a_fork_branch_proves_no_build
test_ledger_holds_one_pair_per_attempt
test_handover_resumes_and_replaces_without_an_extra_round
test_check_scope_is_taken_before_it_starts
test_a_retry_opens_its_answer_once
test_evidence_counts_only_for_its_pull_request
test_version_before_reads_no_unjudged_pass
test_clean_review_binds_its_head
test_link_head_is_the_only_head
test_handover_interrupted_after_every_write
test_fix_check_is_linked_and_recorded
test_partial_critical_is_checked
test_fix_check_once_per_head
test_fix_check_hashes_what_it_judged
test_answer_and_ruling_are_read_once
test_handover_lifts_a_hold_only_on_a_clear_verdict
test_handover_without_an_address_keeps_the_hold
test_new_scope_widens_the_check
test_a_required_review_widens_the_check
test_new_paths_keep_stops_levels_and_gates
test_two_failures_escalate_once
test_one_list_per_round
test_merge_shows_fixed_accepted_or_blocked
test_approval_is_tied_to_its_finding
test_approval_terms_are_fields
test_invalid_fix_check_answers_keep_merge_closed
test_fix_check_claims_one_attempt
test_expected_head_push_after_verify_is_refused_by_the_forge
test_expected_head_later_preflight_does_not_adopt_a_new_head
test_expected_head_bad_inputs_refuse_before_effects
test_expected_head_keeps_existing_refusals

# The squash-summary cases. A no-mistakes PR body: the operator intent first,
# then the drafted summary, then the appendix and its attestation comment.
SQUASH_TITLE='fix: wake once when a ready PR degrades'
SQUASH_BODY=$'## Intent\n\nraw operator brief with ~/private/paths\n\n## What Changed\n\n- Wake the merge poll once when a ready PR degrades.\n- Add shared PR polling helpers.\n\n  Indented detail line.\n### Notes\n- A subheading stays in the section.\n\n## Risk Assessment\n\nlow\n\n## Pipeline\n\n<!-- no-mistakes-pipeline-attestation:v1 {} -->\n'
SQUASH_SECTION=$'- Wake the merge poll once when a ready PR degrades.\n- Add shared PR polling helpers.\n\n  Indented detail line.\n### Notes\n- A subheading stays in the section.'

# Args: case_dir title body. Writes the PR title and body gh reports.
write_github_text() {
  jq -n --arg t "$2" --arg b "$3" '{title: $t, body: $b}' > "$1/github-text.json"
}

# The value gh pr merge received for one flag, or the literal ABSENT.
# Args: case_dir flag
github_merge_flag_value() {
  local arg prev='' found=ABSENT
  while IFS= read -r -d '' arg; do
    if [ "$prev" = "$2" ]; then
      found=$arg
    fi
    prev=$arg
  done < "$1/github-merge-args"
  printf '%s' "$found"
}

test_squash_summary_uses_title_and_what_changed() {
  local case_dir
  case_dir=$(make_case squash-summary)
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/home/config/pr-squash-summary"
  write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  expect_code 0 "$?" "squash-summary: the merge should succeed: $(cat "$case_dir/stderr")"
  set -e
  grep -qzx -- '--squash' "$case_dir/github-merge-args" \
    || fail "squash-summary: the default squash method was dropped"
  [ "$(github_merge_flag_value "$case_dir" --subject)" = "$SQUASH_TITLE (#61)" ] \
    || fail "squash-summary: unexpected subject '$(github_merge_flag_value "$case_dir" --subject)'"
  [ "$(github_merge_flag_value "$case_dir" --body)" = "$SQUASH_SECTION" ] \
    || fail "squash-summary: unexpected body: '$(github_merge_flag_value "$case_dir" --body)'"
  pass "fm-pr-merge squash-merges with the PR title and only its What Changed section when opted in"
}

test_squash_summary_reads_crlf_bodies() {
  local case_dir
  case_dir=$(make_case squash-summary-crlf)
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/home/config/pr-squash-summary"
  write_github_text "$case_dir" "$SQUASH_TITLE" "${SQUASH_BODY//$'\n'/$'\r\n'}"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  expect_code 0 "$?" "squash-summary-crlf: the merge should succeed: $(cat "$case_dir/stderr")"
  set -e
  [ "$(github_merge_flag_value "$case_dir" --body)" = "$SQUASH_SECTION" ] \
    || fail "squash-summary-crlf: a web-edited CRLF body did not yield the bare section"
  pass "fm-pr-merge reads the What Changed section from a CRLF PR body"
}

# Every case where the summary must not be applied leaves today's merge line.
test_squash_summary_falls_back_to_repository_default() {
  local case_dir label
  for label in no-flag no-section empty-section unreadable merge-method rebase-method; do
    case_dir=$(make_case "squash-fallback-$label")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    [ "$label" = no-flag ] || : > "$case_dir/home/config/pr-squash-summary"
    case "$label" in
      no-section) write_github_text "$case_dir" "$SQUASH_TITLE" $'## Summary\n\nno drafted section\n' ;;
      empty-section) write_github_text "$case_dir" "$SQUASH_TITLE" $'## What Changed\n\n\n## Testing\n\nok\n' ;;
      unreadable) ;;
      *) write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY" ;;
    esac
    set +e
    if [ "$label" = merge-method ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 -- --merge \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    elif [ "$label" = rebase-method ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 -- --rebase \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    expect_code 0 "$?" "squash-fallback-$label: the merge should still succeed: $(cat "$case_dir/stderr")"
    set -e
    if [ "$label" = merge-method ]; then
      assert_logged_gh_merge "$case_dir" 63 example/repo --merge
    elif [ "$label" = rebase-method ]; then
      assert_logged_gh_merge "$case_dir" 63 example/repo --rebase
    else
      assert_logged_gh_merge "$case_dir" 63 example/repo --squash
    fi
    if [ "$label" = no-flag ]; then
      # Without the flag the run is today's: the exact merge line above, no
      # read of the PR text, and nothing new on stderr.
      assert_no_grep 'title,body' "$case_dir/gh.log" \
        "squash-fallback-no-flag: the PR text was read without the opt-in"
      assert_no_grep 'squash commit' "$case_dir/stderr" \
        "squash-fallback-no-flag: the opt-in reported on a run without it"
    fi
    if [ "$label" = unreadable ]; then
      assert_grep 'keeps the repository default' "$case_dir/stderr" \
        "squash-fallback-unreadable: the unread PR text was not reported"
    fi
  done
  pass "fm-pr-merge keeps the repository's squash text when not opted in, the section is absent or empty, the PR text is unreadable, or the method is merge or rebase"
}

test_squash_summary_caller_commit_text_wins() {
  local case_dir spelling
  for spelling in subject subject-eq body body-file short-t short-b short-cluster-b short-F; do
    case_dir=$(make_case "squash-caller-$spelling")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    : > "$case_dir/home/config/pr-squash-summary"
    write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY"
    set -- --squash
    case "$spelling" in
      subject) set -- "$@" --subject 'caller subject' ;;
      subject-eq) set -- "$@" '--subject=caller subject' ;;
      body) set -- "$@" --body 'caller body' ;;
      body-file) set -- "$@" --body-file /dev/null ;;
      short-t) set -- "$@" -t 'caller subject' ;;
      short-b) set -- "$@" -b 'caller body' ;;
      short-cluster-b) set -- "$@" -sb 'caller body' ;;
      short-F) set -- "$@" -F /dev/null ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 -- "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    expect_code 0 "$?" "squash-caller-$spelling: the merge should succeed: $(cat "$case_dir/stderr")"
    set -e
    assert_logged_gh_merge "$case_dir" 64 example/repo "$@"
    assert_no_grep 'What Changed\|Wake the merge poll' "$case_dir/gh.log" \
      "squash-caller-$spelling: the PR summary was added beside the caller's own commit text"
  done
  pass "fm-pr-merge never adds the PR summary when the caller passed its own subject or body"
}

test_squash_summary_leaves_gitlab_and_forgejo_untouched() {
  local case_dir merge_line
  case_dir=$(make_gitlab_case squash-gitlab)
  : > "$case_dir/home/config/pr-squash-summary"
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "squash-gitlab: the merge should succeed: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "squash-gitlab: the opt-in changed the GitLab merge: '$merge_line'"
  case_dir=$(make_forgejo_case squash-forgejo)
  : > "$case_dir/home/config/pr-squash-summary"
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "squash-forgejo: the merge should succeed: $(cat "$case_dir/stderr")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD") : ;;
    *) fail "squash-forgejo: the opt-in changed the Forgejo merge: '$merge_line'" ;;
  esac
  pass "fm-pr-merge leaves GitLab and Forgejo merges unchanged under the squash-summary opt-in"
}

# Fenced code is never read as a heading: a fenced "## What Changed" in the
# intent is not the section, and a "## " line inside a ``` or ~~~ block in the
# section does not end it (CommonMark: a fence closes only on a run of the
# same character at least as long as the one that opened it).
test_squash_summary_ignores_headings_inside_code_fences() {
  local case_dir label body want
  for label in fenced-heading-in-section fenced-section-before-real-one \
    inline-code-in-section inline-code-before-section; do
    case "$label" in
      # A backtick run whose info string holds a backtick is inline code
      # (CommonMark), so it opens no fence that could hide a heading.
      inline-code-in-section)
        body=$'## What Changed\n\n```fm --help``` now lists the flag.\n- Keep the rest.\n\n## Risk Assessment\n\nlow\n\n<!-- no-mistakes-pipeline-attestation:v1 {} -->\n'
        want=$'```fm --help``` now lists the flag.\n- Keep the rest.'
        ;;
      inline-code-before-section)
        body=$'## Intent\n\nRun ```fm --help``` first.\n\n## What Changed\n\n- Real summary.\n\n## Testing\n\nok\n'
        want='- Real summary.'
        ;;
      fenced-heading-in-section)
        body=$'## What Changed\n\n- Document the config file.\n\n````md\n## Usage\n```\nfm --help\n````\n\n~~~\n## Not a heading\n~~~\n- Keep the rest.\n\n## Risk Assessment\n\nlow\n'
        want=$'- Document the config file.\n\n````md\n## Usage\n```\nfm --help\n````\n\n~~~\n## Not a heading\n~~~\n- Keep the rest.'
        ;;
      fenced-section-before-real-one)
        body=$'## Intent\n\nExample body:\n\n```\n## What Changed\n- fake summary\n```\n\n## What Changed\n\n- Real summary.\n\n## Testing\n\nok\n'
        want='- Real summary.'
        ;;
    esac
    case_dir=$(make_case "squash-fence-$label")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    : > "$case_dir/home/config/pr-squash-summary"
    write_github_text "$case_dir" "$SQUASH_TITLE" "$body"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    expect_code 0 "$?" "squash-fence-$label: the merge should succeed: $(cat "$case_dir/stderr")"
    set -e
    [ "$(github_merge_flag_value "$case_dir" --body)" = "$want" ] \
      || fail "squash-fence-$label: unexpected body: '$(github_merge_flag_value "$case_dir" --body)'"
  done
  pass "fm-pr-merge ignores headings inside fenced code, and treats a backtick run holding a backtick as inline code, when reading the What Changed section"
}

test_squash_summary_uses_title_and_what_changed
test_squash_summary_reads_crlf_bodies
test_squash_summary_falls_back_to_repository_default
test_squash_summary_caller_commit_text_wins
test_squash_summary_leaves_gitlab_and_forgejo_untouched
test_squash_summary_ignores_headings_inside_code_fences

# The merge trust check (bin/fm-pr-merge.sh "Merge trust check"). A stand-in
# uv checks it was called with the exact command, then runs the stand-in
# gate_trust.py, which records the head it was given and exits with the code
# in the checkout's trust-exit file, writing trust-stderr to its stderr.
add_trust_checkout() {  # <case_dir> [setting-file-name]
  local case_dir=$1 setting=${2:-example__repo} checkout
  checkout="$case_dir/trust-checkout"
  mkdir -p "$checkout/scripts" "$case_dir/home/config/merge-trust"
  cat > "$checkout/scripts/gate_trust.py" <<'PY'
import os, sys, time
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
with open(os.path.join(here, "trust-heads"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
sleep = os.path.join(here, "trust-sleep")
if os.path.exists(sleep):
    time.sleep(int(open(sleep).read()))
err = os.path.join(here, "trust-stderr")
if os.path.exists(err):
    sys.stderr.write(open(err).read())
code = os.path.join(here, "trust-exit")
sys.exit(int(open(code).read()) if os.path.exists(code) else 0)
PY
  cat > "$case_dir/fakebin/uv" <<'SH'
#!/usr/bin/env bash
co=$4
[ "$#" -eq 7 ] && [ "$1 $2 $3" = "run --no-env-file --project" ] && [ "$5" = python ] \
  && [ "$6" = "$co/scripts/gate_trust.py" ] || { echo "stand-in uv: unexpected call: $*" >&2; exit 64; }
exec python3 "$6" "$7"
SH
  chmod +x "$case_dir/fakebin/uv"
  printf '%s\n' "$checkout" > "$case_dir/home/config/merge-trust/$setting"
}

assert_no_gh_merge() {  # <case_dir> <label>
  ! grep -q '^pr merge ' "$1/gh.log" || fail "$2: the pull request merged after the trust check refused"
}

test_merge_trust_absent_setting_unchanged() {
  local case_dir
  case_dir=$(make_case trust-absent)
  add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
  add_trust_checkout "$case_dir" other__repo
  printf '1\n' > "$case_dir/trust-checkout/trust-exit"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "trust-absent: a repository with no setting should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 71 example/repo --squash
  [ ! -e "$case_dir/trust-checkout/trust-heads" ] || fail "trust-absent: the trust check ran for a repository with no setting"
  pass "fm-pr-merge runs no trust check for a repository with no merge trust setting"
}

test_merge_trust_pass_merges_the_checked_head() {
  local case_dir head=7272727272727272727272727272727272727272
  case_dir=$(make_case trust-pass)
  add_gh_mocks "$case_dir" "$head"
  add_trust_checkout "$case_dir" Example__Repo
  run_pr_merge "$case_dir" task-x1 https://github.com/EXAMPLE/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "trust-pass: a passing trust check should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 72 EXAMPLE/repo --squash
  [ "$(cat "$case_dir/trust-checkout/trust-heads")" = "$head" ] \
    || fail "trust-pass: the trust check did not receive exactly the merged head: $(cat "$case_dir/trust-checkout/trust-heads")"
  pass "fm-pr-merge merges after the trust check passes, matching the setting without regard to case"
}

test_merge_trust_checks_the_updated_head() {
  local case_dir old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case trust-updated-head)
  add_gh_mocks "$case_dir" "$old_head"
  add_trust_checkout "$case_dir"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "trust-updated-head: the updated head should merge: $(cat "$case_dir/stderr")"
  assert_grep "--match-head-commit $new_head" "$case_dir/gh.log" "trust-updated-head: did not merge the updated head"
  [ "$(cat "$case_dir/trust-checkout/trust-heads")" = "$new_head" ] \
    || fail "trust-updated-head: the trust check saw '$(cat "$case_dir/trust-checkout/trust-heads")', not the updated head that merged"
  pass "fm-pr-merge runs the trust check on the head left by a branch update, the head that merges"
}

test_merge_trust_failing_exits_refuse_with_script_text() {
  local case_dir code rc
  for code in 1 2 3; do
    case_dir=$(make_case "trust-exit-$code")
    add_gh_mocks "$case_dir" 7474747474747474747474747474747474747474
    add_trust_checkout "$case_dir"
    printf '%s\n' "$code" > "$case_dir/trust-checkout/trust-exit"
    printf 'gate says no %s\n' "$code" > "$case_dir/trust-checkout/trust-stderr"
    rc=0
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ "$rc" -ne 0 ] || fail "trust-exit-$code: a trust check exit $code was accepted"
    assert_no_gh_merge "$case_dir" "trust-exit-$code"
    assert_grep "gate says no $code" "$case_dir/stderr" "trust-exit-$code: the script's own text was not shown"
    assert_grep "the trust check's own text" "$case_dir/stderr" "trust-exit-$code: the script's text was not marked as its own"
  done
  pass "fm-pr-merge refuses on trust check exits 1, 2 and 3 and shows the script's own text"
}

test_merge_trust_bad_settings_refuse() {
  local case_dir label rc
  for label in empty blank two-lines relative symlink no-script unreadable no-uv timeout; do
    case_dir=$(make_case "trust-bad-$label")
    add_gh_mocks "$case_dir" 7575757575757575757575757575757575757575
    add_trust_checkout "$case_dir"
    local setting="$case_dir/home/config/merge-trust/example__repo"
    case "$label" in
      empty) : > "$setting" ;;
      blank) printf '\n' > "$setting" ;;
      two-lines) printf '%s\n%s\n' "$case_dir/trust-checkout" "$case_dir/trust-checkout" > "$setting" ;;
      relative) printf 'trust-checkout\n' > "$setting" ;;
      symlink)
        mv "$setting" "$case_dir/real-setting"
        ln -s "$case_dir/real-setting" "$setting"
        ;;
      no-script) rm "$case_dir/trust-checkout/scripts/gate_trust.py" ;;
      unreadable) chmod 000 "$setting" ;;
      timeout) printf '5\n' > "$case_dir/trust-checkout/trust-sleep" ;;
    esac
    rc=0
    if [ "$label" = no-uv ]; then
      # A PATH holding the mocks and the system tools, without any uv.
      mkdir -p "$case_dir/sysbin"
      ln -s "$JQ_BIN" "$case_dir/sysbin/jq"
      rm "$case_dir/fakebin/uv"
      PATH="$case_dir/fakebin:$case_dir/sysbin:/usr/bin:/bin" \
        "$BASH" -c 'command -v uv' >/dev/null 2>&1 && fail "trust-bad-no-uv: uv is still on the test PATH"
      PATH="$case_dir/sysbin:/usr/bin:/bin" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      assert_grep "uv, which runs it, was not found" "$case_dir/stderr" "trust-bad-no-uv: missing uv was not named"
    else
      FM_PR_MERGE_TRUST_TIMEOUT=1 run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    chmod 644 "$setting" 2>/dev/null || true
    [ "$rc" -ne 0 ] || fail "trust-bad-$label: the merge was accepted"
    assert_no_gh_merge "$case_dir" "trust-bad-$label"
    assert_grep "refusing to merge" "$case_dir/stderr" "trust-bad-$label: no refusal reason: $(cat "$case_dir/stderr")"
  done
  assert_grep "ran past 1 seconds" "$TMP_ROOT/trust-bad-timeout/stderr" "trust-bad-timeout: the time bound was not named"
  pass "fm-pr-merge refuses, never skips, when the trust setting is bad, uv is missing, or the check runs too long"
}

test_merge_trust_override_flags_still_refuse() {
  local case_dir label rc
  for label in attended-admin allow-red allow-missing; do
    case_dir=$(make_case "trust-override-$label")
    add_gh_mocks "$case_dir" 7676767676767676767676767676767676767676
    add_trust_checkout "$case_dir"
    printf '1\n' > "$case_dir/trust-checkout/trust-exit"
    rc=0
    case "$label" in
      attended-admin)
        run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/76 --attended-override -- --admin \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
      allow-red)
        write_github_red_json "$case_dir" 7676767676767676767676767676767676767676 lint
        run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/76 --allow-red lint \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
      allow-missing)
        write_github_required "$case_dir" classic:deploy
        run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/76 --allow-missing deploy \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
    esac
    [ "$rc" -ne 0 ] || fail "trust-override-$label: the override merged past a refusing trust check"
    assert_no_gh_merge "$case_dir" "trust-override-$label"
    [ -s "$case_dir/trust-checkout/trust-heads" ] \
      || fail "trust-override-$label: the refusal came before the trust check ran: $(cat "$case_dir/stderr")"
  done
  pass "fm-pr-merge's trust check is not waived by --attended-override, --admin, --allow-red or --allow-missing"
}

test_merge_trust_refuses_later_merges() {
  local case_dir rc
  case_dir=$(make_case trust-auto)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  add_trust_checkout "$case_dir"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/77 --attended-override -- --auto --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "trust-auto: auto-merge was accepted with a trust check on"
  assert_no_gh_merge "$case_dir" trust-auto
  assert_grep "auto-merge would land the pull request later" "$case_dir/stderr" "trust-auto: wrong refusal: $(cat "$case_dir/stderr")"

  case_dir=$(make_case trust-queue)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  add_trust_checkout "$case_dir"
  printf 'merge_method=SQUASH\n' > "$case_dir/github-rules"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/77 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "trust-queue: a merge-queue base was accepted with a trust check on"
  assert_no_gh_merge "$case_dir" trust-queue
  assert_grep "merge queue: single" "$case_dir/stderr" "trust-queue: wrong refusal: $(cat "$case_dir/stderr")"
  pass "fm-pr-merge refuses auto-merge and a merge-queue base while a trust check is on"
}

test_merge_trust_absent_setting_unchanged
test_merge_trust_pass_merges_the_checked_head
test_merge_trust_checks_the_updated_head
test_merge_trust_failing_exits_refuse_with_script_text
test_merge_trust_bad_settings_refuse
test_merge_trust_override_flags_still_refuse
test_merge_trust_refuses_later_merges
