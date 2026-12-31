#!/usr/bin/env bash
# fm-control.sh relaunch: the transactional replace-the-agent verb.
#
# Relaunch is the only control verb that changes durable records, so these
# tests pin the transaction itself, hermetically (stubbed session provider, no
# real agent):
#   1. A same-harness relaunch keeps every identity axis and reuses the SAME
#      endpoint and worktree - it replaces an agent, it never forks a task.
#   2. A harness switch is one ordinary relaunch: the record follows, the
#      previous harness's per-task wiring is cleared, and profile axes chosen
#      for the old harness do not silently carry to the new one.
#   3. The progress note is required where the replacement needs it, lands in
#      the instructions the replacement reads, and never rewrites a charter.
#   4. A refusal before the agent is stopped changes nothing.
#   5. A launch failure after the agent is stopped keeps the prior record,
#      reports the concrete state, and preserves the work.
#   6. fm-spawn --relaunch refuses on its own: a live agent, a contradicting
#      flag, an extra positional, or a backend that cannot prove the previous
#      agent exited.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-trace-context-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tasks-axi-lib.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
BRIEF="$ROOT/bin/fm-brief.sh"
X_LINK="$ROOT/bin/fm-x-link.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
TASK_TMPS=()

relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap relaunch_cleanup EXIT

# The same lifecycle-modelling tmux stub as tests/fm-control.test.sh: the
# harness's exit command stops the agent, and a launch-brief literal starts the
# harness named in `becomes`.
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    # The ordered record of what reaches the pane, for replay into a real shell.
    if [ "$literal" = 1 ]; then printf 'literal\t%s\n' "$payload"
    elif [ "${2:-}" = Enter ]; then printf 'line\t%s\n' "$payload"
    else printf 'key\t%s\n' "$payload"
    fi >> "$D/writes"
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged")
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_TRACE_RELEASE" ]; do /bin/sleep 0.01; done
          fi
          ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit)
          printf 'zsh' > "$D/command"
          [ -z "${FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP:-}" ] || exit 1
          ;;
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
          cat "$D/becomes" > "$D/command"
          [ -z "${FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START:-}" ] || exit 1
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        C-u)
          # A composer clear empties the modelled composer unless the test
          # models one whose text survives the key.
          # FM_FAKE_CLEAR_REDRAW_READS delays the redraw by that many composer
          # reads; FM_FAKE_CLEAR_BREAKS_READ makes every later read fail.
          if [ -n "${FM_FAKE_CLEAR_BREAKS_READ:-}" ]; then
            : > "$D/read-broken"
          elif [ -n "${FM_FAKE_CLEAR_REDRAW_READS:-}" ]; then
            printf '%s' "$FM_FAKE_CLEAR_REDRAW_READS" > "$D/redraw-reads"
          elif [ -z "${FM_FAKE_CLEAR_KEEPS_TEXT:-}" ]; then
            : > "$D/composer"
          fi
          ;;
        'export GOTMPDIR='*)
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_TRACE_RELEASE" ]; do /bin/sleep 0.01; done
          fi
          ;;
        'export TRACEPARENT='*)
          [ -z "${FM_FAKE_TRACE_EXPORTED:-}" ] || : > "$FM_FAKE_TRACE_EXPORTED"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*)
          if [ -n "${FM_FAKE_CWD_RACE_READY:-}" ]; then
            : > "$FM_FAKE_CWD_RACE_READY"
            /bin/sleep 1
          fi
          cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    [ -z "${FM_FAKE_COMPOSER_READ_FAIL:-}" ] || exit 1
    [ ! -f "$D/read-broken" ] || exit 1
    # The plain-text capture (no -e) is what names the composer's text.
    if [ -n "${FM_FAKE_TEXT_CAPTURE_FAIL:-}" ]; then
      case " $* " in *' -e '*) ;; *) exit 1 ;; esac
    fi
    if [ -f "$D/redraw-reads" ]; then
      left=$(cat "$D/redraw-reads")
      if [ "$left" -le 0 ]; then
        rm -f "$D/redraw-reads"; : > "$D/composer"
      else
        printf '%s' "$((left - 1))" > "$D/redraw-reads"
      fi
    fi
    if [ -s "$D/composer" ]; then
      printf '╭────╮\n│ %s  │\n╰────╯\n' "$(cat "$D/composer")"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows)
    # The three shapes real tmux answers a per-session inventory with. The
    # first two are DEFINITIVE and classify `missing`; the third is not and
    # classifies `unreadable`.
    if [ -f "$D/server-dead" ]; then
      echo 'no server running on /tmp/tmux-1000/default' >&2
      exit 1
    fi
    if [ -f "$D/session-missing" ]; then
      echo "can't find session: $(cat "$D/session-name")" >&2
      exit 1
    fi
    if [ -f "$D/inventory-broken" ]; then
      echo 'lost server' >&2
      exit 1
    fi
    [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
  new-session)
    # Nothing in the relaunch path may ever create a session; recording the
    # call is how a refusal test proves that.
    shift
    ses=
    while [ $# -gt 0 ]; do
      case "$1" in
        -s) ses=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$ses" >> "$D/created-sessions"
    exit 0 ;;
  new-window)
    # Model the one thing an endpoint re-creation depends on: the window now
    # appears in the session inventory, so the very next agent-state read stops
    # answering `missing`. Echo a stable window id the way the real -P -F does.
    shift
    name=
    while [ $# -gt 0 ]; do
      case "$1" in
        -n) name=${2:-}; shift 2 ;;
        -c|-t) shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$name" >> "$D/windows"
    printf '%s\n' "$name" >> "$D/created-windows"
    printf '@9\n'
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LOCK_WAITING:-}" ] || : > "$FM_FAKE_LOCK_WAITING"
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> [id] -> echoes a case dir with a live claude ship task.
new_case() {
  local id=${2:-t1} dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' fmses > "$dir/fake/session-name"
  make_tmux_stub "$dir"
  printf '%s\n' "$dir"
}

# Run a fixture's Git setup without the caller's Git variables, configuration,
# templates or hooks.
isolated_git_setup() (  # <command> [args...]
  unset -v "${!GIT_@}" XDG_CONFIG_HOME
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$TMP_ROOT/git-setup-home" && HOME="$TMP_ROOT/git-setup-home" "$@"
)

# The starting content every ship task shares: a project with one commit and
# its bare origin. Neither names a path, so a copy cannot point back here.
build_ship_seed() {  # <dir>
  fm_git_init_commit "$1/proj" &&
    git clone --quiet --bare "$1/proj" "$1/proj.origin.git" &&
    git -C "$1/proj.origin.git" remote remove origin &&
    [ "$(git -C "$1/proj" rev-parse --verify main)" = "$(git -C "$1/proj.origin.git" rev-parse --verify main)" ]
}

# add_ship_repo <case-dir> <branch>: the case's own project, origin and linked
# worktree, as fm_git_worktree lays them out. The seed is built once per run of
# this file and renamed into place only when whole; no case works in it.
add_ship_repo() {
  local dir=$1 branch=$2 seed="$TMP_ROOT/ship-seed"
  if [ ! -d "$seed" ]; then
    rm -rf "$seed.partial"
    if ! isolated_git_setup build_ship_seed "$seed.partial" || ! mv "$seed.partial" "$seed"; then
      fail "could not prepare the starting repository for ship tasks"
    fi
  fi
  # cp would merge into a repository that is already there.
  if [ -e "$dir/proj" ] || [ -e "$dir/proj.origin.git" ]; then fail "$dir already holds a project"; fi
  if ! cp -R "$seed/proj" "$seed/proj.origin.git" "$dir/" ||
    ! isolated_git_setup git -C "$dir/proj" remote add origin "file://$dir/proj.origin.git" ||
    ! isolated_git_setup git -C "$dir/proj" worktree add --quiet -b "$branch" "$dir/wt"; then
    fail "could not prepare the repositories of $dir"
  fi
}

# add_ship_task <case-dir> <id> [harness] [session]
add_ship_task() {
  local dir=$1 id=$2 harness=${3:-claude} ses=${4:-fmses}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  add_ship_repo "$dir" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  {
    echo "window=$ses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$ses" > "$dir/fake/session-name"
  printf '%s' "$wt" > "$dir/fake/cwd"
  TASK_TMPS+=("/tmp/fm-$id")
}

run_control() {  # <case-dir> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), and a relaunch reaches it through fm-control.sh, so this runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u ENABLE_TOOL_SEARCH \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_REAL_GIT="${FM_REAL_GIT:-}" FM_FAKE_GIT_FAILURE="${FM_FAKE_GIT_FAILURE:-}" \
    FM_REAL_MV="${FM_REAL_MV:-}" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL="${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" \
    FM_FAKE_META_PUBLISH_MV_FAIL="${FM_FAKE_META_PUBLISH_MV_FAIL:-}" \
    FM_FAKE_TRACE_PREPARE="${FM_FAKE_TRACE_PREPARE:-}" \
    FM_FAKE_TRACE_RELEASE="${FM_FAKE_TRACE_RELEASE:-}" \
    FM_FAKE_META_WRITER_READY="${FM_FAKE_META_WRITER_READY:-}" \
    "${CONTROL_BIN:-$CONTROL}" "$@" 2>&1
}

run_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so it runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u ENABLE_TOOL_SEARCH \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "${SPAWN_BIN:-$SPAWN}" "$@" 2>&1
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

journal_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.control-relaunch" | tail -1 | cut -d= -f2-
}

make_git_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "${FM_FAKE_GIT_FAILURE:-}:$*" in
  head:*' rev-parse --verify HEAD'|head:*' symbolic-ref -q HEAD') exit 128 ;;
  status:*' status --porcelain') exit 128 ;;
esac
exec "$FM_REAL_GIT" "$@"
SH
  chmod +x "$1/fakebin/git"
}

make_mv_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fqx 'phase=complete' "$path"; then
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_META_PUBLISH_MV_FAIL:-}" ]; then
  for path in "$@"; do
    [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
  done
fi
source_path=
target_path=
for path in "$@"; do
  source_path=$target_path
  target_path=$path
done
if [ -n "${FM_FAKE_META_WRITER_TARGET:-}" ] \
   && [ "$target_path" = "$FM_FAKE_META_WRITER_TARGET" ] \
   && grep -q '^x_request=' "$source_path" 2>/dev/null; then
  : > "$FM_FAKE_META_WRITER_READY"
  while [ ! -e "$FM_FAKE_META_WRITER_RELEASE" ]; do /bin/sleep 0.01; done
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$1/fakebin/mv"
}

make_rm_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_RM_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_RM_FAIL_PATH" ]; then
    exit 1
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$1/fakebin/rm"
}

# Give a case home a real backlog carrying <id>, so the relaunch path's paired
# backlog transition (bin/fm-backlog-transition-lib.sh) is live rather than
# skipped for want of a backlog file.
seed_backlog() {  # <case-dir> <id> <queued|in_flight>
  local dir=$1 id=$2 want=$3 file="$1/home/data/backlog.md"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$file"
  tasks-axi add "$id" "relaunch fixture task" --kind ship --file "$file" >/dev/null
  [ "$want" != in_flight ] || tasks-axi start "$id" --file "$file" >/dev/null
}

backlog_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$1/home/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# Shadow tasks-axi so every `start` fails and every other verb is real. A
# relaunch that re-reads the row before acting never calls it; one that assumes
# it must re-run the transition trips over it.
break_tasks_axi_start() {  # <case-dir>
  local dir=$1 real
  real=$(command -v tasks-axi)
  cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "start refused"' >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$dir/fakebin/tasks-axi"
}

# --- 1. same-harness relaunch -----------------------------------------------

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint() {
  local dir out rc gen_before gen_after
  dir=$(new_case same rl1)
  add_ship_task "$dir" rl1 claude
  gen_before=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" rl1)
  printf 'busy_gen=%s\n' "$gen_before" >> "$dir/home/state/rl1.meta"
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" rl1 idle --gen "$gen_before" --source claude-hook --event stop
  printf 'claude_session_id=0a1b2c3d-1111-4222-8333-444455556666\n' >> "$dir/home/state/rl1.meta"
  out=$(run_control "$dir" rl1 relaunch --note "stopped mid-refactor"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl1 harness=claude from=claude" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl1 window)" = "fmses:fm-rl1" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" rl1 worktree)" = "$dir/wt" ] \
    || fail "the worktree must be reused, not reallocated"
  [ "$(meta_field "$dir" rl1 kind)" = ship ] || fail "kind must survive the relaunch"
  [ "$(meta_field "$dir" rl1 project)" = "$dir/proj" ] || fail "project must survive the relaunch"
  gen_after=$(meta_field "$dir" rl1 busy_gen)
  [ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] \
    || fail "a relaunch must arm a fresh busy generation, got '$gen_after'"
  assert_grep "v1 gen=$gen_before seq=2 state=idle source=claude-hook event=stop" "$dir/home/state/rl1.busy-last" \
    "a relaunch must keep the old worker's last busy record"
  [ -z "$(meta_field "$dir" rl1 claude_session_id)" ] \
    || fail "a relaunch must not carry a recorded claude session id forward"
  [ "$(journal_field "$dir" rl1 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/exit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "cd -- '$dir/wt'" "$dir/fake/keys" "the replacement launch must enter the recorded worktree"
  assert_grep "Firstmate operational input waiting: read" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a same-harness relaunch replaces the agent in the same endpoint and worktree"
}

file_identity() { stat -c '%d:%i' "$1" 2>/dev/null || stat -f '%d:%i' "$1"; }  # <file>

# Every ship task starts from copies of one prepared repository, so two tasks of
# the same name must share nothing, whatever the first one left behind.
test_ship_setups_share_no_state_between_cases() {
  local first second out rc base object repo before hooks marker path seed="$TMP_ROOT/ship-seed"
  hooks="$TMP_ROOT/caller-hooks"
  marker="$TMP_ROOT/caller-hook-ran"
  mkdir -p "$hooks"
  printf '#!/bin/sh\n: > "%s"\n' "$marker" > "$hooks/post-checkout"
  chmod +x "$hooks/post-checkout"
  printf '[core]\n\thooksPath = %s\n' "$hooks" > "$TMP_ROOT/caller-gitconfig"

  first=$(new_case shared-first rl90)
  second=$(new_case shared-second rl90)
  GIT_CONFIG_GLOBAL="$TMP_ROOT/caller-gitconfig" add_ship_task "$first" rl90 claude
  [ ! -e "$marker" ] || fail "the setup ran the caller's post-checkout hook"
  GIT_CONFIG_GLOBAL="$TMP_ROOT/caller-gitconfig" \
    git -C "$first/proj" worktree add --quiet --detach "$first/hook-control" HEAD
  [ -e "$marker" ] || fail "fixture broken: the caller's post-checkout hook never fires"

  # What an interrupted case can leave: work, refs, no window, an open journal.
  base=$(git -C "$first/proj" rev-parse main)
  printf 'committed\n' > "$first/wt/left.txt"
  git -C "$first/wt" add left.txt
  git -C "$first/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm left
  git -C "$first/wt" push -q origin HEAD:refs/heads/left
  git -C "$first/proj" branch left-ref
  printf 'unfinished\n' >> "$first/wt/README.md"
  printf 'unfinished\n' >> "$first/proj/README.md"
  : > "$first/fake/windows"
  printf 'phase=launching\n' > "$first/home/state/rl90.control-relaunch"
  before=$(checkout_facts "$first/wt"; git -C "$first/proj.origin.git" for-each-ref)

  add_ship_task "$second" rl90 claude
  for repo in proj wt; do
    [ -z "$(git -C "$second/$repo" status --porcelain)" ] || fail "the second task's $repo did not start clean"
    [ "$(git -C "$second/$repo" rev-parse HEAD)" = "$base" ] || fail "the second task's $repo did not start at the base commit"
  done
  assert_equals "$(printf 'refs/heads/main\nrefs/heads/task-rl90')" \
    "$(git -C "$second/proj" for-each-ref --format='%(refname)')" "the second task started with another case's refs"
  assert_equals refs/heads/main "$(git -C "$second/proj.origin.git" for-each-ref --format='%(refname)')" \
    "the second task's origin started with another case's refs"
  assert_equals "$(cd "$second/proj/.git" && pwd -P)" \
    "$(git -C "$second/wt" rev-parse --path-format=absolute --git-common-dir)" "the worktree belongs to another repository"
  assert_equals "file://$second/proj.origin.git" "$(git -C "$second/wt" remote get-url origin)" \
    "the worktree points at another origin"
  ! grep -rqF -e "$seed" -e "$first" "$second/proj/.git" "$second/proj.origin.git" \
    || fail "the second task's Git records name the prepared repository or another case"
  object="objects/${base:0:2}/${base:2}"
  for path in "$seed/proj/.git" "$seed/proj.origin.git" "$first/proj/.git" "$first/proj.origin.git" "$second/proj/.git" "$second/proj.origin.git"; do
    [ -f "$path/$object" ] || fail "no loose base object in $path"
    [ ! -e "$path/objects/info/alternates" ] || fail "$path borrows another repository's objects"
  done
  for path in "$seed" "$first"; do
    for repo in proj/.git proj.origin.git; do
      [ "$(file_identity "$path/$repo/$object")" != "$(file_identity "$second/$repo/$object")" ] \
        || fail "the second task shares its $repo base object with $path"
    done
  done

  out=$(run_control "$second" rl90 relaunch --note "same name, own task"); rc=$?
  expect_code 0 "$rc" "the second task should relaunch"$'\n'"$out"
  [ "$(journal_field "$second" rl90 phase)" = complete ] || fail "the second task's journal should end complete"
  [ "$(meta_field "$second" rl90 worktree)" = "$second/wt" ] || fail "the relaunch left the second task's worktree"
  assert_equals "$before" "$(checkout_facts "$first/wt"; git -C "$first/proj.origin.git" for-each-ref)" \
    "the second task changed the first one's repositories"
  assert_equals phase=launching "$(cat "$first/home/state/rl90.control-relaunch")" "the second task changed the first one's journal"
  [ ! -s "$first/fake/literal" ] && [ ! -s "$first/fake/keys" ] || fail "the relaunch reached the first task's agent"
  pass "ship setups of one name share no repository, origin, object, window or journal, and run no caller hook"
}

# A lane relaunched after its PR was recorded keeps that PR as its record's
# tail, so the armed merge poll still validates against it.
test_relaunch_keeps_a_recorded_pr_valid_for_the_merge_poll() {
  local dir out rc url=https://github.com/example/repo/pull/7 check
  dir=$(new_case keeps-pr rl44)
  add_ship_task "$dir" rl44 claude
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *headRefOid*) printf '%s\n' 0123456789abcdef0123456789abcdef01234567 ;;
  *isDraft*) printf '%s\n' '{"isDraft":false}' ;;
  *state*) printf '%s\n' MERGED ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/fakebin/gh"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-pr-check.sh" rl44 "$url" 2>&1); rc=$?
  expect_code 0 "$rc" "the executable merge-poll registration should succeed"$'\n'"$out"
  check="$dir/home/state/rl44.check.sh"
  [ -f "$check" ] || fail "fm-pr-check did not arm the merge poll: $out"

  out=$(run_control "$dir" rl44 relaunch --note "address review"); rc=$?
  expect_code 0 "$rc" "a relaunch of a lane with a recorded PR should succeed"$'\\n'"$out"
  [ -n "$(meta_field "$dir" rl44 control_relaunch_tx)" ] || fail "the relaunch transaction id was not recorded"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" bash "$check")
  [ "$out" = merged ] || fail "the armed merge poll stopped accepting the relaunched record: '$out'"
  pass "fm-control relaunch: a recorded PR stays valid to the armed merge poll"
}

test_relaunch_drops_the_park_record() {
  local dir out rc
  dir=$(new_case unpark rl50)
  add_ship_task "$dir" rl50 claude
  printf 'parked_at=1 outcome=stopped\n' > "$dir/home/state/rl50.control-parked"
  out=$(run_control "$dir" rl50 relaunch --note "resuming after a park"); rc=$?
  expect_code 0 "$rc" "relaunching a parked worker should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/rl50.control-parked" ] \
    || fail "a relaunched worker must not stay parked"
  pass "fm-control relaunch: the replacement agent is not left parked"
}

test_direct_spawn_relaunch_drops_the_park_record() {
  local dir out rc
  dir=$(new_case unpark-direct rl51)
  add_ship_task "$dir" rl51 claude
  printf 'parked_at=1 outcome=stopped\n' > "$dir/home/state/rl51.control-parked"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl51 --relaunch); rc=$?
  expect_code 0 "$rc" "a direct fm-spawn --relaunch of a parked worker should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/rl51.control-parked" ] \
    || fail "a worker relaunched directly through fm-spawn must not stay parked"
  pass "fm-spawn --relaunch: the replacement agent is not left parked"
}

test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text() {
  local dir out rc
  dir=$(new_case pending-exit rl43)
  add_ship_task "$dir" rl43 claude
  printf 'i' > "$dir/fake/composer"

  out=$(run_control "$dir" rl43 relaunch --note "preserve the pending draft"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command into pending composer text"
  assert_contains "$out" "composer visibly holds pending text" \
    "the refusal should name the pending composer text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a pending composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be concatenated onto pending composer text"
  pass "fm-control relaunch: pending composer text refuses before the exit command is typed"
}

# A worker whose session died mid-typing leaves text that is not work in its
# composer, and every lifecycle path refused on it. --discard-composer is the
# explicit way past that refusal: it names the text, clears it with the
# adapter's verified key, and only then types the exit command.
test_discard_composer_clears_pending_text_before_exit() {
  local dir out rc
  dir=$(new_case discard-exit rl53)
  add_ship_task "$dir" rl53 claude
  printf 'i' > "$dir/fake/composer"

  out=$(run_control "$dir" rl53 exit --discard-composer); rc=$?
  expect_code 0 "$rc" "exit --discard-composer should stop the agent"$'\n'"$out"
  assert_contains "$out" "discarding rl53's pending composer text: i" \
    "the discarded text should be named"
  assert_contains "$out" "stopped rl53" "the agent should be reported stopped"
  assert_grep "C-u" "$dir/fake/keys" "the composer should be cleared with Ctrl+U"
  [ "$(grep -c '' "$dir/fake/literal")" = 1 ] \
    || fail "only the exit command should be typed: $(cat "$dir/fake/literal")"
  assert_grep "/exit" "$dir/fake/literal" "the exit command should be typed once, alone"

  dir=$(new_case discard-relaunch rl54)
  add_ship_task "$dir" rl54 claude
  printf 'i' > "$dir/fake/composer"
  out=$(run_control "$dir" rl54 relaunch --discard-composer --note "session died mid-typing"); rc=$?
  expect_code 0 "$rc" "relaunch --discard-composer should replace the agent"$'\n'"$out"
  assert_contains "$out" "relaunched rl54" "the replacement should come up"
  pass "fm-control --discard-composer: names and clears pending text, then exits or relaunches"
}

test_discard_composer_refuses_what_it_cannot_clear() {
  local dir out rc
  dir=$(new_case discard-stuck rl55)
  add_ship_task "$dir" rl55 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_KEEPS_TEXT=1 FM_CONTROL_DISCARD_PRESSES=3 FM_CONTROL_SETTLE_WAIT=0.05 \
    run_control "$dir" rl55 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "a composer that stays pending must refuse"
  assert_contains "$out" "still reads 'pending' after 3 presses" "the refusal should say the clear did not take"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a failed discard must leave the agent running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed onto what remains"

  dir=$(new_case discard-unverified rl56)
  add_ship_task "$dir" rl56 codex
  printf 'codex' > "$dir/fake/command"
  printf 'i' > "$dir/fake/composer"
  out=$(run_control "$dir" rl56 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "a harness with no verified composer clear must refuse"
  assert_contains "$out" "no composer clear is verified for codex" "the refusal should name the harness"
  [ ! -s "$dir/fake/keys" ] || ! grep -qx 'C-u' "$dir/fake/keys" \
    || fail "no clear key may reach an unverified harness"
  pass "fm-control --discard-composer: refuses a clear that does not take or is not verified"
}

# The clear key returns before the agent redraws, so a press must wait for the
# composer to settle rather than spend the press budget on stale reads, and a
# read that turns unreadable stops the presses outright.
test_discard_composer_waits_for_redraw_and_stops_on_unreadable() {
  local dir out rc
  dir=$(new_case discard-slow-redraw rl57)
  add_ship_task "$dir" rl57 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_REDRAW_READS=3 FM_CONTROL_DISCARD_PRESSES=1 \
    run_control "$dir" rl57 exit --discard-composer); rc=$?
  expect_code 0 "$rc" "a delayed redraw should still clear on one press"$'\n'"$out"
  [ "$(grep -cx 'C-u' "$dir/fake/keys")" = 1 ] \
    || fail "a delayed redraw should not cost another press: $(cat "$dir/fake/keys")"
  assert_grep "/exit" "$dir/fake/literal" "the exit command should follow the settled clear"

  dir=$(new_case discard-read-breaks rl58)
  add_ship_task "$dir" rl58 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_BREAKS_READ=1 run_control "$dir" rl58 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "an unreadable composer after a press must refuse"
  assert_contains "$out" "after 1 press(es)" "the refusal should stop at the first unreadable read"
  [ "$(grep -cx 'C-u' "$dir/fake/keys")" = 1 ] \
    || fail "no further press may follow an unreadable read: $(cat "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must be left running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed after an unreadable read"
  pass "fm-control --discard-composer: waits for the redraw and stops on an unreadable composer"
}

test_discard_composer_refuses_text_it_cannot_name() {
  local dir out rc
  dir=$(new_case discard-unnamed rl59)
  add_ship_task "$dir" rl59 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_TEXT_CAPTURE_FAIL=1 run_control "$dir" rl59 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "pending text that cannot be named must refuse"
  assert_contains "$out" "could not be captured to name it" "the refusal should say the text was not named"
  ! grep -qx 'C-u' "$dir/fake/keys" || fail "no clear key may be sent for unnamed text"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must be left running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed"
  [ "$(cat "$dir/fake/composer")" = i ] || fail "the composer text must be left untouched"
  pass "fm-control --discard-composer: refuses pending text it cannot capture and name"
}

test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven() {
  local dir out rc
  dir=$(new_case unproven-exit rl44)
  add_ship_task "$dir" rl44 claude

  out=$(FM_FAKE_COMPOSER_READ_FAIL=1 \
    run_control "$dir" rl44 relaunch --note "preserve on an unreadable composer"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command when the composer state cannot be proven empty"
  assert_contains "$out" "not proven empty" \
    "the refusal should name the unproven composer state, not claim pending text"
  assert_not_contains "$out" "visibly holds pending text" \
    "an unreadable composer is not the same claim as observed pending text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "an unproven composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be typed when the composer state is not proven empty"
  pass "fm-control relaunch: an unreadable composer fails safe before the exit command is typed"
}

test_relaunch_from_linked_home_preserves_recorded_worktree() {
  local dir out rc head fetch_head
  dir=$(new_case linked-home rl42)
  add_ship_task "$dir" rl42 claude
  git -C "$dir/proj" worktree add --quiet --detach "$dir/secondmate" HEAD
  sed "s|^project=.*|project=$dir/secondmate|" "$dir/home/state/rl42.meta" > "$dir/linked.meta"
  mv "$dir/linked.meta" "$dir/home/state/rl42.meta"
  printf 'committed task work\n' > "$dir/wt/task.txt"
  git -C "$dir/wt" add task.txt
  git -C "$dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm task-work
  head=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'unfinished task work\n' >> "$dir/wt/task.txt"
  fetch_head=$(git -C "$dir/wt" rev-parse --git-path FETCH_HEAD)

  out=$(run_control "$dir" rl42 relaunch --note "continue from linked home"); rc=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# evidence begin: linked-home relaunch\n'
    printf '$ bin/fm-control.sh rl42 relaunch --note "continue from linked home"\n%s\nexit=%s\n' "$out" "$rc"
    printf 'worker HEAD before=%s after=%s\n' "$head" "$(git -C "$dir/wt" rev-parse HEAD)"
    printf 'saved task metadata:\n'; cat "$dir/home/state/rl42.meta"
    printf 'worker status:\n'; git -C "$dir/wt" status --short
    printf 'preserved task.txt:\n'; cat "$dir/wt/task.txt"
    if [ -e "$fetch_head" ]; then
      printf 'worker FETCH_HEAD:\n'; cat "$fetch_head"
    else
      printf 'worker FETCH_HEAD absent\n'
    fi
    printf '# evidence end\n'
  fi
  expect_code 0 "$rc" "a linked spawning home should relaunch its recorded copy"$'\n'"$out"
  [ "$(meta_field "$dir" rl42 worktree)" = "$dir/wt" ] || fail "relaunch replaced the recorded copy"
  [ "$(meta_field "$dir" rl42 project)" = "$dir/secondmate" ] || fail "relaunch replaced the linked spawning home"
  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head" ] || fail "relaunch reset committed task work"
  assert_grep 'unfinished task work' "$dir/wt/task.txt" "relaunch discarded unfinished task work"
  [ ! -e "$fetch_head" ] || fail "relaunch fetched instead of preserving the recorded copy"
  pass "fm-control relaunch: a linked spawning home preserves committed and unfinished work in the recorded copy"
}

# A standalone clone is a legitimate task copy: fresh spawn's isolation check
# (spawn_worktree_isolated) accepts it because its git dir is not the recorded
# project's common git dir, even though its own --git-dir and --git-common-dir
# are equal. The relaunch isolation check must draw the same boundary, or every
# clone-layout task starts once and can never be restarted. The fixture drives
# a codex task because Claude's own launch-time trust pre-registration refuses
# any path that is not a linked worktree of the project (bin/fm-claude-trust.sh).
test_relaunch_accepts_a_standalone_clone_worktree() {
  local dir out rc
  dir=$(new_case clone-wt rl45)
  add_ship_task "$dir" rl45 codex
  printf 'codex' > "$dir/fake/command"
  printf 'codex' > "$dir/fake/becomes"
  git -C "$dir/proj" worktree remove --force "$dir/wt"
  git clone -q "$dir/proj" "$dir/wt"
  [ "$(git -C "$dir/wt" rev-parse --path-format=absolute --git-dir --git-common-dir | sort -u | wc -l | tr -d ' ')" = 1 ] \
    || fail "fixture broken: the clone's git-dir and git-common-dir must be equal"
  [ "$(git -C "$dir/wt" rev-parse --path-format=absolute --git-common-dir)" != \
    "$(git -C "$dir/proj" rev-parse --path-format=absolute --git-common-dir)" ] \
    || fail "fixture broken: the clone must not share the recorded project's common git dir"

  out=$(run_control "$dir" rl45 relaunch --note "continue in the clone"); rc=$?
  expect_code 0 "$rc" "a standalone clone worktree should relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched rl45 harness=codex" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl45 worktree)" = "$dir/wt" ] \
    || fail "the recorded copy must be reused, not reallocated"
  [ "$(meta_field "$dir" rl45 window)" = "fmses:fm-rl45" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(journal_field "$dir" rl45 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/quit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "encode launch-brief" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a recorded worktree that is a standalone clone relaunches"
}

# The remaining refused case still stops the old agent first: the isolation
# check lives only in the launch owner, so on the `relaunch` verb a refusal
# ends as a failed launch with no replacement running.
test_relaunch_refusal_of_the_project_primary_checkout_still_leaves_no_replacement() {
  local dir out rc
  dir=$(new_case projwt-stop rl46)
  add_ship_task "$dir" rl46 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl46.meta"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"

  out=$(run_control "$dir" rl46 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a worktree that is the project primary checkout should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ "$(cat "$dir/fake/command")" = zsh ] \
    || fail "the launch-owner refusal fires after the old agent has stopped"
  assert_no_grep "Firstmate operational input waiting: read" "$dir/fake/literal" \
    "a refused relaunch must leave no replacement launched"
  [ "$(journal_field "$dir" rl46 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed launch, got '$(journal_field "$dir" rl46 phase)'"
  pass "fm-control relaunch: the project primary checkout is refused after stop, leaving no replacement"
}

test_relaunch_preserves_durable_task_metadata() {
  local dir out rc
  dir=$(new_case durable-meta rl19)
  add_ship_task "$dir" rl19 claude
  {
    printf '%s\n' 'x_request=request-19'
    printf '%s\n' 'decisions_reviewed=1'
    printf '%s\n' 'pr=https://github.com/example/repo/pull/19'
    printf '%s\n' 'pr_head=0123456789012345678901234567890123456789'
  } >> "$dir/home/state/rl19.meta"
  fm_pr_poll_prepare "$dir/home/state" rl19 github \
    https://github.com/example/repo/pull/19 github.com example/repo 19 \
    "$ROOT/bin/fm-pr-poll.sh" \
    || fail "could not prepare the PR poll fixture for relaunch"
  fm_pr_poll_publish_prepared \
    || fail "could not publish the PR poll fixture for relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl19 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "the PR poll fixture did not authenticate before relaunch"

  out=$(run_control "$dir" rl19 relaunch --note "continuing review work"); rc=$?
  expect_code 0 "$rc" "relaunch should preserve durable metadata"$'\n'"$out"
  [ "$(meta_field "$dir" rl19 pr)" = "https://github.com/example/repo/pull/19" ] \
    || fail "the task PR must survive relaunch"
  [ "$(meta_field "$dir" rl19 pr_head)" = "0123456789012345678901234567890123456789" ] \
    || fail "the task PR head must survive relaunch"
  [ "$(meta_field "$dir" rl19 x_request)" = "request-19" ] \
    || fail "the task X request must survive relaunch"
  [ "$(meta_field "$dir" rl19 decisions_reviewed)" = 1 ] \
    || fail "the task decision state must survive relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl19 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "relaunch must keep an armed PR poll authenticated"
  pass "fm-control relaunch: an armed PR poll survives replacement launch publication"
}

test_traced_relaunch_keeps_an_armed_pr_poll_authenticated() {
  local dir out rc
  dir=$(new_case traced-pr-poll rl52)
  add_ship_task "$dir" rl52 claude
  {
    printf '%s\n' 'pr=https://github.com/example/repo/pull/52'
    printf '%s\n' 'pr_head=0123456789012345678901234567890123456789'
    printf '%s\n' 'x_request=request-52'
  } >> "$dir/home/state/rl52.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  fm_pr_poll_prepare "$dir/home/state" rl52 github \
    https://github.com/example/repo/pull/52 github.com example/repo 52 \
    "$ROOT/bin/fm-pr-poll.sh" \
    || fail "could not prepare the PR poll fixture for traced relaunch"
  fm_pr_poll_publish_prepared \
    || fail "could not publish the PR poll fixture for traced relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl52 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "the PR poll fixture did not authenticate before traced relaunch"

  out=$(run_control "$dir" rl52 relaunch --note "continuing traced review"); rc=$?
  expect_code 0 "$rc" "traced relaunch should succeed"$'\n'"$out"
  fm_trace_context_valid "$(meta_field "$dir" rl52 traceparent)" \
    || fail "traced relaunch must record the replacement trace carrier"
  [ "$(grep -c '^traceparent=' "$dir/home/state/rl52.meta")" = 1 ] \
    || fail "traced relaunch must leave exactly one trace carrier"
  [ "$(meta_field "$dir" rl52 x_request)" = request-52 ] \
    || fail "traced relaunch must keep the X request"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl52 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "traced relaunch must keep an armed PR poll authenticated"
  pass "fm-control relaunch: a traced replacement keeps an armed PR poll authenticated"
}

test_relaunch_serializes_concurrent_durable_metadata_publication() {
  local dir control_pid link_pid rc i=0 traceparent prepare launch_release waiting ready release
  dir=$(new_case metadata-race rl28)
  add_ship_task "$dir" rl28 claude
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  prepare="$dir/trace-prepare"
  launch_release="$dir/trace-release"
  waiting="$dir/meta-writer-waiting"
  ready="$dir/meta-writer-ready"
  release="$dir/meta-writer-release"
  FM_REAL_MV=$(command -v mv) \
    FM_FAKE_TRACE_PREPARE="$prepare" \
    FM_FAKE_TRACE_RELEASE="$launch_release" \
    run_control "$dir" rl28 relaunch --note "continue after publication" > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$prepare" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$prepare" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach trace delivery"
  }
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_LOCK_WAITING="$waiting" \
    FM_FAKE_META_WRITER_TARGET="$dir/home/state/rl28.meta" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_META_WRITER_RELEASE="$release" \
    "$X_LINK" rl28 request-28 --carry-count 1 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while [ ! -e "$waiting" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$waiting" ] && [ ! -e "$ready" ] || {
    : > "$launch_release"
    : > "$release"
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "a durable metadata writer was not blocked during relaunch delivery"
  }
  : > "$launch_release"
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$link_pid" "$control_pid" 2>/dev/null || true
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "durable metadata writer did not resume after relaunch delivery committed"
  }
  : > "$release"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent X metadata publication should serialize"$'\n'"$(cat "$dir/link.out")"
  wait "$control_pid"; rc=$?
  expect_code 0 "$rc" "relaunch should complete before serialized metadata publication"$'\n'"$(cat "$dir/control.out")"
  [ "$(meta_field "$dir" rl28 x_request)" = request-28 ] \
    || fail "relaunch erased metadata published concurrently through the X interface"
  [ "$(meta_field "$dir" rl28 x_followups)" = 1 ] \
    || fail "relaunch erased the concurrent follow-up count"
  traceparent=$(meta_field "$dir" rl28 traceparent)
  fm_trace_context_valid "$traceparent" \
    || fail "concurrent metadata publication erased the replacement's trace carrier"
  pass "fm-control relaunch: delivery and concurrent task metadata publication serialize"
}

test_disabled_relaunch_clears_prior_trace_context() {
  local dir out rc
  dir=$(new_case trace-off rl33)
  add_ship_task "$dir" rl33 claude
  printf '%s\n' 'traceparent=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbb-01' \
    >> "$dir/home/state/rl33.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s off\n' "$$" > "$dir/home/state/.trace-context-effective"

  out=$(run_control "$dir" rl33 relaunch --note "crossing trace boundary"); rc=$?
  expect_code 0 "$rc" "disabled relaunch should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl33 traceparent)" ] \
    || fail "disabled relaunch must remove the prior trace carrier from metadata"
  grep -q '^unset TRACEPARENT; .*claude' "$dir/fake/literal" \
    || fail "disabled relaunch must clear the pane carrier before replacement launch"
  ! grep -q '^export TRACEPARENT=' "$dir/fake/literal" \
    || fail "disabled relaunch must not export a replacement trace carrier"
  pass "fm-control relaunch: disabling tracing clears metadata and pane context"
}

test_relaunch_appends_the_progress_note_to_the_instructions() {
  local dir out rc brief launch_brief first_line role_line task_line before
  dir=$(new_case note rl2)
  add_ship_task "$dir" rl2 claude
  cp "$ROOT/AGENTS.md" "$dir/wt/AGENTS.md"
  brief="$dir/home/data/rl2/brief.md"
  before=$(cat "$brief")
  out=$(run_control "$dir" rl2 relaunch --note "reproduced the crash in parser.go"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  [ "$(cat "$brief")" = "$before" ] || fail "a relaunch must leave the task's own instructions as they were written"
  launch_brief="$dir/home/data/rl2/launch-brief.md"
  assert_grep "Exercise relaunch behavior for rl2." "$launch_brief" "the original instructions must reach the replacement"
  assert_grep "# Progress note" "$launch_brief" "the note should be a dated section in the instructions"
  assert_grep "reproduced the crash in parser.go" "$launch_brief" "the note text should reach the replacement"
  assert_grep "reproduced the crash in parser.go" "$dir/home/state/rl2.control-relaunch.note" \
    "the note should also be preserved beside the transaction record"
  first_line=$(sed -n '1p' "$launch_brief")
  [ "$first_line" = '# Current worker role contract' ] ||
    fail "a Firstmate-worktree relaunch did not establish the crewmate identity first"
  role_line=$(grep -n '^# Current worker role contract$' "$launch_brief" | cut -d: -f1)
  task_line=$(grep -n '^# Task$' "$launch_brief" | head -1 | cut -d: -f1)
  [ "$role_line" -lt "$task_line" ] || fail "the relaunched worker identity followed its task content"
  assert_grep "$dir/home/state/rl2.inbox" "$launch_brief" \
    "the Firstmate-worktree relaunch omitted the worker's exact steering inbox"
  assert_grep 'do not reject it as another home' "$launch_brief" \
    "the Firstmate-worktree relaunch did not distinguish its inbox from cross-home state"
  pass "fm-control relaunch: progress and the Firstmate-worktree worker identity reach the replacement"
}

# A relaunch carries one progress note, its own. Earlier notes stay out of the
# replacement's instructions, whether an earlier relaunch recorded them or an
# older firstmate appended them to the brief itself.
test_relaunch_carries_only_the_latest_progress_note() {
  local dir out rc brief launch
  dir=$(new_case latest-note rl60)
  add_ship_task "$dir" rl60 claude
  brief="$dir/home/data/rl60/brief.md"
  launch="$dir/home/data/rl60/launch-brief.md"
  printf '\n## Progress note (2026-01-01T00:00:00Z)\n\nan appended note from long ago\n\n## Progress note (2026-01-02T00:00:00Z)\n\nthe last appended note\n' >> "$brief"
  out=$(run_control "$dir" rl60 relaunch --note "first note: the parser test is red"); rc=$?
  expect_code 0 "$rc" "the first relaunch should succeed"$'\n'"$out"
  assert_grep "first note: the parser test is red" "$launch" "the first relaunch lost its note"
  assert_no_grep "an appended note from long ago" "$launch" "a note appended to the brief long ago reached the replacement"
  assert_no_grep "the last appended note" "$launch" "an appended note reached the replacement beside the new one"
  printf 'claude' > "$dir/fake/command"
  out=$(run_control "$dir" rl60 relaunch --note "second note: the parser test is green"); rc=$?
  expect_code 0 "$rc" "the second relaunch should succeed"$'\n'"$out"
  assert_grep "second note: the parser test is green" "$launch" "the second relaunch lost its note"
  assert_no_grep "first note: the parser test is red" "$launch" "the note before the latest one reached the replacement"
  [ "$(grep -c 'Progress note (' "$launch")" = 1 ] || fail "the replacement got $(grep -c 'Progress note (' "$launch") progress notes, not one"
  assert_grep "Exercise relaunch behavior for rl60." "$launch" "the task itself must still reach the replacement"
  assert_grep "first note: the parser test is red" "$dir/home/data/rl60/progress-notes.log" "the earlier note should be kept for audit"
  assert_grep "second note: the parser test is green" "$dir/home/data/rl60/progress-notes.log" "the latest note should be kept for audit"
  pass "fm-control relaunch: the replacement gets only the latest progress note"
}

# What must outlive one relaunch is the task's standing record, which every
# launch renders until each entry is resolved.
test_relaunch_renders_the_standing_record_until_resolved() {
  local dir out rc launch standing_line note_line
  dir=$(new_case standing rl61)
  add_ship_task "$dir" rl61 claude
  launch="$dir/home/data/rl61/launch-brief.md"
  out=$(FM_HOME="$dir/home" "$ROOT/bin/fm-standing.sh" rl61 add "Build on the smaller model from here on.") \
    || fail "could not add a standing instruction: $out"
  ( . "$ROOT/bin/fm-standing-lib.sh"
    fm_standing_add "$dir/home/data" rl61 gap 2 "the test never kills the upload" s3-2.json >/dev/null ) \
    || fail "could not add a quick-check gap"
  out=$(run_control "$dir" rl61 relaunch --note "session one of two"); rc=$?
  expect_code 0 "$rc" "the first relaunch should succeed"$'\n'"$out"
  assert_grep "# Standing instructions and open gaps" "$launch" "the replacement got no standing section"
  assert_grep "- I1 (added " "$launch" "the standing instruction did not reach the replacement under its id"
  assert_grep "): Build on the smaller model from here on." "$launch" "the standing instruction did not reach the replacement"
  assert_grep "- G1 (item 2): the test never kills the upload" "$launch" "the open gap did not reach the replacement"
  standing_line=$(grep -n '^# Standing instructions and open gaps$' "$launch" | cut -d: -f1)
  note_line=$(grep -n '^# Progress note (' "$launch" | cut -d: -f1)
  [ "$standing_line" -lt "$note_line" ] || fail "the standing record should come before the progress note"
  printf 'claude' > "$dir/fake/command"
  out=$(run_control "$dir" rl61 relaunch --note "session two of two"); rc=$?
  expect_code 0 "$rc" "the second relaunch should succeed"$'\n'"$out"
  assert_grep "): Build on the smaller model from here on." "$launch" "the instruction was handed over once, not until resolved"
  assert_grep "- G1 (item 2): the test never kills the upload" "$launch" "the gap was handed over once, not until resolved"
  FM_HOME="$dir/home" "$ROOT/bin/fm-standing.sh" rl61 resolve I1 >/dev/null || fail "could not resolve the instruction"
  FM_HOME="$dir/home" "$ROOT/bin/fm-standing.sh" rl61 resolve G1 "not to be fixed" >/dev/null || fail "could not resolve the gap"
  printf 'claude' > "$dir/fake/command"
  out=$(run_control "$dir" rl61 relaunch --note "after both were resolved"); rc=$?
  expect_code 0 "$rc" "the third relaunch should succeed"$'\n'"$out"
  assert_no_grep "Standing instructions and open gaps" "$launch" "a resolved record was still rendered"
  pass "fm-control relaunch: standing instructions and open gaps reach every replacement until resolved"
}

has_line() { grep -qxF -- "$1" "$2"; }  # <whole-line> <file>

# The stand-in for `gh api repos/<owner>/<repo>/issues/<n>`.
SPEC_GH="$TMP_ROOT/spec-gh.sh"
cat > "$SPEC_GH" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_SPEC_DIR/reads"
[ ! -e "$FM_TEST_SPEC_DIR/fail" ] || exit 1
jq -n --rawfile body "$FM_TEST_SPEC_DIR/body" --slurpfile labels "$FM_TEST_SPEC_DIR/labels" \
  '{number: 7, state: "open", labels: ($labels[0] | map({name: .})), body: $body}'
SH
chmod +x "$SPEC_GH"

# spec_issue <dir> <build-shape> <item-1-words> [third-item-words]
spec_issue() {
  mkdir -p "$1"
  printf 'Area: uploads\nBuild shape: %s\nModels: plan claude-fable-5-2 high; build claude-opus-5-5 medium\n\n## Done when\n\n1. %s\n2. Resume works.\n%s\n## Out of scope\n\nNothing else.\n' \
    "$2" "$3" "${4:+3. $4$'\n'}" > "$1/body"
  [ -f "$1/labels" ] || printf '["build"]\n' > "$1/labels"
}

# add_spec_build <case-dir> <id>: a ship task that is a spec build of
# acme/uploads#7, its brief naming the spec without pasting it.
add_spec_build() {
  local dir=$1 id=$2
  add_ship_task "$dir" "$id" claude
  printf 'spec=acme/uploads#7\n' >> "$dir/home/state/$id.meta"
  ( . "$ROOT/bin/fm-session-runner-lib.sh"
    printf '\n'
    fm_session_runner_brief_section "spec/7-uploads"
    printf '# Definition of done\nOpen a pull request.\n' ) >> "$dir/home/data/$id/brief.md"
}

test_relaunch_gives_a_spec_build_one_fresh_copy_of_its_spec() {
  local dir out rc launch intent_line copy_line spec_line
  dir=$(new_case spec-copy rl62)
  add_spec_build "$dir" rl62
  launch="$dir/home/data/rl62/launch-brief.md"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces.'
  out=$(run_control "$dir" rl62 relaunch --note "session two"); rc=$?
  expect_code 0 "$rc" "a spec build relaunch should succeed"$'\n'"$out"
  has_line '1. Uploads go in pieces.' "$launch" || fail "the replacement did not get the spec as it stands"
  assert_grep 'The spec as it stood when this session started, acme/uploads#7, read ' "$launch" \
    "the copy does not say which spec it is and when it was read"
  assert_grep 'It replaces any other copy of the spec in these instructions.' "$launch" \
    "the copy does not say it replaces any other"
  intent_line=$(grep -n "^## Captain's intent$" "$launch" | cut -d: -f1)
  copy_line=$(grep -nxF '1. Uploads go in pieces.' "$launch" | head -1 | cut -d: -f1)
  spec_line=$(grep -n '^## Firstmate spec$' "$launch" | cut -d: -f1)
  [ "$intent_line" -lt "$copy_line" ] && [ "$copy_line" -lt "$spec_line" ] \
    || fail "the spec copy should close the captain's intent, before the Firstmate spec"
  has_line '### Done when' "$launch" || fail "the copy's headings should sit below the intent heading"
  [ "$(wc -l < "$dir/issue/reads" | tr -d ' ')" = 1 ] || fail "one session start read the issue $(wc -l < "$dir/issue/reads") times"
  # A session-by-session build has no climb part.
  ! has_line '## Climb build' "$launch" || fail "a session-by-session build still carries the climb part"
  assert_no_grep 'firstmate'"'"'s runner builds a climb round by round' "$launch" "the climb part's words are still there"
  has_line '## Session by session' "$launch" || fail "the session rules were cut with the climb part"
  has_line '# Definition of done' "$launch" || fail "what follows the climb part was cut with it"
  # The issue is edited; the next session gets the new words and not the old.
  spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces of 5 MB.'
  printf 'claude' > "$dir/fake/command"
  out=$(run_control "$dir" rl62 relaunch --note "session three"); rc=$?
  expect_code 0 "$rc" "the next relaunch should succeed"$'\n'"$out"
  has_line '1. Uploads go in pieces of 5 MB.' "$launch" || fail "an edit to the issue did not reach the next session"
  ! has_line '1. Uploads go in pieces.' "$launch" || fail "the next session still carries the old words"
  # A caller that already read the issue hands its copy over, and it is not read again.
  : > "$dir/issue/reads"
  printf 'claude' > "$dir/fake/command"
  out=$(FM_SPAWN_SPEC_SNAPSHOT="$dir/home/data/rl62/spec/001.md" run_control "$dir" rl62 relaunch --note "session four"); rc=$?
  expect_code 0 "$rc" "a relaunch handed its copy should succeed"$'\n'"$out"
  has_line '1. Uploads go in pieces.' "$launch" || fail "the copy handed over was not the one rendered"
  [ ! -s "$dir/issue/reads" ] || fail "a relaunch handed its copy read the issue again"

  cp "$launch" "$dir/original-brief"
  local pointer="$dir/home/data/rl62/spec/current"
  cp "$pointer" "$dir/original-pointer"
  spec_issue "$dir/issue" 'session by session — long: two items' 'Words the failed replacement never received.'
  printf 'claude' > "$dir/fake/command"
  printf 'zsh' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl62 relaunch --note 'attempt that does not start'); rc=$?
  expect_code 1 "$rc" "an unconfirmed replacement must fail: $out"
  assert_contains "$out" 'did not come up' 'the fixture should reach replacement confirmation'
  cmp -s "$launch" "$dir/original-brief" || fail 'an unconfirmed replacement changed the published brief'
  cmp -s "$pointer" "$dir/original-pointer" || fail 'an unconfirmed replacement advanced the current spec'
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: each session of a spec build gets one fresh copy of its spec, without the climb part"
}

# add_scaffolded_build <case-dir> <id>: a session-by-session build of
# acme/uploads#7 whose brief is the whole one bin/fm-brief.sh writes.
add_scaffolded_build() {
  local dir=$1 id=$2 brief="$1/home/data/$2/brief.md"
  add_ship_task "$dir" "$id" claude
  printf 'spec=acme/uploads#7\n' >> "$dir/home/state/$id.meta"
  rm -f "$brief"
  FM_HOME="$dir/home" "$ROOT/bin/fm-brief.sh" "$id" proj --mode no-mistakes --spec-build >/dev/null || fail "could not scaffold $id"
  sed -e 's/^{TASK}$/Build the uploads spec./' -e 's/^{FIRSTMATE_SPEC}$/Hold: do not touch the billing page./' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces.'
}

checkout_facts() { git -C "$1" rev-parse HEAD; git -C "$1" symbolic-ref -q HEAD; git -C "$1" for-each-ref; git -C "$1" status --porcelain; cat "$1/edit.txt" 2>/dev/null; }  # <worktree>

# start_session <case-dir> <id> <note>: relaunch, and fail when it changed the checkout.
start_session() {
  local before out rc
  before=$(checkout_facts "$1/wt")
  printf 'claude' > "$1/fake/command"
  out=$(run_control "$1" "$2" relaunch --note "$3"); rc=$?
  expect_code 0 "$rc" "the relaunch should succeed ($3)"$'\n'"$out"
  assert_equals "$before" "$(checkout_facts "$1/wt")" "the relaunch changed the checkout ($3)"
}

run_record() { ( . "$ROOT/bin/fm-session-runner-lib.sh"; fm_session_runner_set "$1/home/state" "$2" "${@:3}" ); }  # <case-dir> <id> <key=value>...

test_session_build_starts_from_its_branch_state() {
  local dir wt launch br=fm/rl80 create='git checkout -b fm/rl80 --' what
  dir=$(new_case start-state rl80)
  wt="$dir/wt"
  launch="$dir/home/data/rl80/launch-brief.md"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  add_scaffolded_build "$dir" rl80

  # Interrupted just before the branch was created.
  git -C "$wt" checkout -q --detach
  run_record "$dir" rl80 session=1 planned=1 phase=plan item= round=0
  start_session "$dir" rl80 'before the branch'
  assert_grep "$create" "$launch" "a clean first checkout was not told to create the branch"
  for what in 'git symbolic-ref -q HEAD' 'git status --porcelain' "git for-each-ref refs/heads/$br refs/remotes/origin/$br" 'must each print nothing'; do
    assert_grep "$what" "$launch" "the worker was not told to check before creating the branch: $what"
  done
  assert_equals 1 "$(grep -cxF 'before the branch' "$launch")" "the latest note is not in the brief once"
  assert_grep 'no-mistakes doctor' "$launch" "the second Setup step was lost"
  assert_grep 'Verify isolation before anything else' "$launch" "the isolation check was lost"

  # A dirty checkout, and one with commits of its own, stop while setup is outstanding too.
  printf 'x\n' > "$wt/edit.txt"
  start_session "$dir" rl80 'dirty before the branch'
  assert_grep 'its HEAD is detached with uncommitted or untracked files' "$launch" "a dirty first checkout was not stopped"
  assert_no_grep 'git checkout -b' "$launch" "a dirty first checkout was told to create the branch"
  rm "$wt/edit.txt"
  what=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" commit -q --allow-empty -m 'on no branch'
  start_session "$dir" rl80 'own commit before the branch'
  assert_grep 'its HEAD is detached on commits that are on no branch' "$launch" "commits on no branch were not stopped"
  git -C "$wt" checkout -q --detach "$what"
  git -C "$wt" branch -q "$br"
  start_session "$dir" rl80 'the branch exists elsewhere'
  assert_grep "its HEAD is detached although the branch $br exists" "$launch" "an existing branch was not stopped"
  git -C "$wt" branch -q -D "$br"
  start_session "$dir" rl80 'clean again'

  # Interrupted just after the brief's own command ran, with nothing committed
  # and an edit in the checkout.
  # shellcheck disable=SC2016 # The backticks are literal brief text.
  what=$(sed -n 's/^ *Then create your branch: `\(.*\)`$/\1/p' "$launch")
  assert_equals "$create" "$what" "the brief does not give the one command to run"
  ( cd "$wt" && eval "$what" ) 2>/dev/null || fail "the brief's own command did not create the branch"
  printf 'half a plan\n' > "$wt/edit.txt"
  start_session "$dir" rl80 'after the branch'
  assert_no_grep 'git checkout -b' "$launch" "a session on the branch was told to create it"
  assert_no_grep 'on a clean' "$launch" "a session on the branch was told its checkout is clean"
  assert_grep "Continue on \`$br\`: it exists" "$launch" "the session was not told to continue on its branch"
  assert_grep 'keep them' "$launch" "the session was not told to keep the uncommitted work"
  assert_grep 'never take the plan as complete unchecked' "$launch" "an interrupted plan could pass as complete"
  assert_grep 'Your first session only plans' "$launch" "a planning session lost its planning rules"
  assert_no_grep 'Every later session builds the one item' "$launch" "a planning session got the build rules"
  assert_grep 'Verify isolation before anything else' "$launch" "the isolation check was lost on the branch"

  # An item session, relaunched by hand: its recorded item has passed since.
  printf '## Done when\n\n- [x] 1. Pieces\n- [ ] 2. Resume\n' > "$wt/PROGRESS.md"
  git -C "$wt" add PROGRESS.md
  git -C "$wt" commit -q -m notes
  run_record "$dir" rl80 session=3 phase=build item=1
  start_session "$dir" rl80 'an item'
  assert_grep 'This session builds item 2, or the item its progress note names' "$launch" "the item was not the one still failing"
  assert_grep 'Every later session builds the one item' "$launch" "an item session lost its rules"
  assert_grep 'Uncommitted changes are the last' "$launch" "an item session was not told to keep the edits"
  for what in 'Your first session only plans' 'First read the spec and the code and write your plan' 'Give every plan entry' \
    "The review's findings come in" 'git checkout -b' 'on a clean'; do
    assert_no_grep "$what" "$launch" "an item session was told: $what"
  done
  # A recorded item that still fails is kept, though an earlier one fails too.
  printf '## Done when\n\n- [ ] 1. Pieces\n- [ ] 2. Resume\n' > "$wt/PROGRESS.md"
  git -C "$wt" commit -q -am 'item 1 reopened'
  run_record "$dir" rl80 item=2
  start_session "$dir" rl80 'Build item 1 (Pieces) and nothing else.'
  assert_grep 'This session builds item 2, or the item its progress note names when that is another one' "$launch" "the unfinished item was lost, or the note cannot win"
  assert_equals 1 "$(grep -cxF 'Build item 1 (Pieces) and nothing else.' "$launch")" "the note naming another item was lost"

  # The review's fixes, half done.
  run_record "$dir" rl80 phase=review item=R1 round=1
  start_session "$dir" rl80 'the review'
  assert_grep "review findings listed in \`$dir/home/data/rl80/review-1.md\`" "$launch" "the review session was not given its findings"
  assert_grep "The review's findings come in" "$launch" "the review session lost its rules"
  assert_grep 'keep those already ticked in the notes and go on from the first that is not' "$launch" "the review would start its fixes again"
  assert_grep 'Uncommitted changes are the last' "$launch" "a review session was not told to keep the edits"
  for what in 'Your first session only plans' 'First read the spec and the code and write your plan' 'Give every plan entry' \
    'Every later session builds the one item' 'git checkout -b' 'on a clean'; do
    assert_no_grep "$what" "$launch" "a review session was told: $what"
  done
  run_record "$dir" rl80 phase=build item=2 round=0

  # Every other state stops and stays as it is.
  for what in unmerged other detached dirty own gone; do
    case "$what" in
      unmerged) git -C "$wt" rev-parse HEAD > "$(git -C "$wt" rev-parse --path-format=absolute --git-path MERGE_HEAD)" ;;
      other) rm "$(git -C "$wt" rev-parse --path-format=absolute --git-path MERGE_HEAD)"; git -C "$wt" checkout -q -b elsewhere ;;
      detached) git -C "$wt" checkout -q --detach "$br" ;;
      dirty) git -C "$wt" branch -q -m "$br" kept ;;
      own) rm "$wt/edit.txt"; git -C "$wt" commit -q --allow-empty -m 'on no branch' ;;
      gone) git -C "$wt" checkout -q --detach kept ;;
    esac
    start_session "$dir" rl80 "stop $what"
    assert_grep '1. Change nothing: do not create, switch, reset' "$launch" "the checkout did not stop the session ($what)"
    assert_grep 'blocked [key=session-start]' "$launch" "the stop is not reported ($what)"
    assert_no_grep 'git checkout -b' "$launch" "a stopped session was told to create the branch ($what)"
  done
  assert_grep 'is missing although this build is past its setup' "$launch" "a lost branch was not named"
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: a session creates its branch, continues on it, or stops, from the checkout as it stands"
}

# A brief from before these steps, its Setup holding other words, is rendered
# whole: the block goes on top and nothing else is lost.
test_a_session_build_logs_each_launch() {
  local dir log out rc gen
  dir=$(new_case launches rl83)
  log="$dir/home/data/rl83/launches.jsonl"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  add_scaffolded_build "$dir" rl83
  git -C "$dir/wt" checkout -q --detach
  run_record "$dir" rl83 session=1 planned=1 phase=plan item= round=0
  out=$(FM_SPAWN_SESSION_PASS=pass-1 FM_SPAWN_MODEL_WHY='the plan picked it' \
    run_control "$dir" rl83 relaunch --model claude-opus-5-5 --effort medium --note 'by the runner'); rc=$?
  expect_code 0 "$rc" "the relaunch should succeed"$'\n'"$out"
  gen=$(meta_field "$dir" rl83 spawn_gen)
  assert_equals '["claude","claude-opus-5-5","medium","the plan picked it","control","pass-1"]' \
    "$(jq -c --arg gen "$gen" 'select(.event == "launched" and .gen == $gen) | [.harness, .model, .effort, .model_why, .via, .pass]' "$log")" \
    "the launch is kept under its own generation"
  assert_equals "$(printf '%s' "$gen" | sed 's/^s\([0-9]*\).*/\1/')" "$(jq 'select(.event == "launched") | .at' "$log")" "with its time"
  assert_equals "$(meta_field "$dir" rl83 control_relaunch_tx)" "$(jq -r --arg gen "$gen" 'select(.event == "up" and .gen == $gen) | .tx' "$log")" \
    "and is confirmed once its agent is up"
  # A replacement that never comes up is kept, and never confirmed.
  printf 'claude' > "$dir/fake/command"
  printf 'zsh' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl83 relaunch --note 'never starts'); rc=$?
  expect_code 1 "$rc" "an unconfirmed replacement must fail: $out"
  assert_contains "$out" 'did not come up' 'the fixture should reach replacement confirmation'
  assert_equals 2 "$(jq -s '[.[] | select(.event == "launched")] | length' "$log")" "the second launch is kept"
  assert_equals null "$(jq -sc '[.[] | select(.event == "launched")][1].pass' "$log")" "as one the runner did not make"
  assert_equals 1 "$(jq -s '[.[] | select(.event == "up")] | length' "$log")" "a failed launch was confirmed"
  # A task that is not a session build keeps none.
  dir=$(new_case no-launches rl84)
  add_ship_task "$dir" rl84 claude
  out=$(run_control "$dir" rl84 relaunch --note 'plain task'); rc=$?
  expect_code 0 "$rc" "a plain relaunch should succeed"$'\n'"$out"
  [ ! -e "$dir/home/data/rl84/launches.jsonl" ] || fail "a task that is not a session build kept its launch"
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: a session build keeps each launch, and confirms only one that came up"
}

test_an_older_session_build_keeps_its_instructions() {
  local dir launch top old
  dir=$(new_case start-older rl81)
  launch="$dir/home/data/rl81/launch-brief.md"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  add_scaffolded_build "$dir" rl81
  sed 's/^1\. First action: create your branch: .*/1. Make the branch for this task./' "$dir/home/data/rl81/brief.md" > "$dir/older"
  printf '\n## Progress note (2026-01-01T00:00:00Z)\n\nan older note\n' >> "$dir/older"
  cp "$dir/older" "$dir/home/data/rl81/brief.md"
  ( . "$ROOT/bin/fm-standing-lib.sh"
    fm_standing_add "$dir/home/data" rl81 gap 1 "the test never kills the upload" s2-1.json >/dev/null ) || fail "could not add a gap"
  git -C "$dir/wt" checkout -q -b fm/rl81
  run_record "$dir" rl81 session=2 planned=1 phase=build item=1 round=0
  start_session "$dir" rl81 'the latest note'
  cmp -s "$dir/older" "$dir/home/data/rl81/brief.md" || fail "the task's own brief was rewritten"
  top=$(grep -n '^1\. Continue on .*: it exists' "$launch" | cut -d: -f1)
  old=$(grep -n 'Make the branch for this task' "$launch" | cut -d: -f1)
  [ -n "$top" ] && [ -n "$old" ] && [ "$top" -lt "$old" ] || fail "the block is not above the older Setup words"
  assert_grep "replaces any other instruction here about creating the task's branch" "$launch" "the older words still stand"
  assert_grep "$dir/home/state/rl81.inbox" "$launch" "the steering inbox was lost"
  assert_grep 'Hold: do not touch the billing page.' "$launch" "the hold was lost"
  assert_grep '- G1 (item 1): the test never kills the upload' "$launch" "the open gap was lost"
  has_line '1. Uploads go in pieces.' "$launch" || fail "the current spec was lost"
  assert_grep 'the latest note' "$launch" "the latest note was lost"
  assert_no_grep 'an older note' "$launch" "an older note came back"
  spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces of 5 MB.'
  start_session "$dir" rl81 'after an edit'
  has_line '1. Uploads go in pieces of 5 MB.' "$launch" || fail "the older brief did not get the edited spec"
  ! has_line '1. Uploads go in pieces.' "$launch" || fail "the older brief still carries the words before the edit"
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: an older session build keeps its inbox, hold, gap, spec, and latest note"
}

# usage_issue <issue-dir> <review-link>: a made-up spec with an item 1 in two sections.
usage_issue() {
  mkdir -p "$1"
  printf '["build"]\n' > "$1/labels"
  cat > "$1/body" <<EOF
Build shape: session by session — long: two items
Models: plan claude-fable-5-2 high; build claude-opus-5-5 medium

## Done when
1. The usage page counts each review once.
2. The page names the week.

## Examples
1. A review linked to a build. Its link to the spec is $2.
EOF
}

test_a_changed_spec_never_loses_to_the_plan() {
  local dir wt launch copies old='build each item from it alone' wins='Where they differ the spec wins' changed="The spec has changed since this build's first session"
  dir=$(new_case plan-older rl82)
  wt="$dir/wt"
  launch="$dir/home/data/rl82/launch-brief.md"
  copies="$dir/home/data/rl82/spec"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  add_scaffolded_build "$dir" rl82
  assert_no_grep "$old" "$dir/home/data/rl82/brief.md" "a new brief still asks for a plan that stands alone"
  # A brief from before this wording is given the new one when it plans.
  awk '/^Your first session only plans/ { print "Your first session only plans: write the plan fully enough that a fresh session can build each item from it alone, commit it with every item unchecked, and end your turn without building anything."; next } { print }' \
    "$dir/home/data/rl82/brief.md" > "$dir/older"
  cp "$dir/older" "$dir/home/data/rl82/brief.md"
  usage_issue "$dir/issue" unknown
  git -C "$wt" checkout -q -b fm/rl82
  run_record "$dir" rl82 session=1 planned=1 phase=plan item= round=0
  start_session "$dir" rl82 'the planning session'
  assert_no_grep "$old" "$launch" "a planning session was told to write a plan that stands alone"
  assert_grep 'reads the current spec and these notes together' "$launch" "a planning session was not told who reads the plan"
  assert_grep 'name an example by its section and item' "$launch" "a planning session was not told how to name an example"
  assert_no_grep "$wins" "$launch" "a planning session got the rule for building from a plan"
  assert_no_grep "$changed" "$launch" "an unchanged spec was called changed"

  printf '## Plan\n\n### 1. Count once\n\n- Approach: count by review; Examples 1 has no known spec link.\n- Test: test_a_build_link_counts_once\n- Risk: none\n\n## Done when\n\n- [ ] 1. Count once\n- [ ] 2. Week\n' > "$wt/PROGRESS.md"
  git -C "$wt" add PROGRESS.md
  git -C "$wt" commit -q -m plan
  run_record "$dir" rl82 session=2 phase=build item=1
  start_session "$dir" rl82 'an item, same spec'
  assert_grep "$wins" "$launch" "an item session was not told the spec wins"
  assert_no_grep "$changed" "$launch" "an unchanged spec was called changed for an item"

  usage_issue "$dir/issue" verified
  start_session "$dir" rl82 'an item, changed spec'
  has_line '1. A review linked to a build. Its link to the spec is verified.' "$launch" || fail "the item session did not get the revised example"
  assert_no_grep 'link to the spec is unknown' "$launch" "the item session still carries the old example"
  assert_grep "$changed: compare \`$copies/001.md\` (then) with \`$copies/$(cat "$copies/current").md\` (now)" "$launch" "the change was not named with both copies"
  # shellcheck disable=SC2016 # The backticks are literal brief text.
  assert_grep 'revise the entry and its `Test:` line to the spec as it stands' "$launch" "the session was not told to revise its test"
  assert_grep 'needs-decision [on=architect]' "$launch" "the session was not told when to stop"
  assert_equals 1 "$(grep -cF "$wins" "$launch")" "the rule is not given once"

  run_record "$dir" rl82 phase=review item=R1 round=1
  start_session "$dir" rl82 'the review, changed spec'
  assert_grep "$wins" "$launch" "a review session was not told the spec wins"
  assert_grep "$changed" "$launch" "a review session was not told of the change"
  cmp -s "$dir/older" "$dir/home/data/rl82/brief.md" || fail "the task's own brief was rewritten"
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: a spec changed after planning is named, and the plan never wins over it"
}

test_relaunch_keeps_the_climb_part_of_a_climb() {
  local dir out rc launch
  dir=$(new_case spec-climb rl63)
  add_spec_build "$dir" rl63
  launch="$dir/home/data/rl63/launch-brief.md"
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_TEST_SPEC_DIR="$dir/issue" FM_SPEC_SNAPSHOT_WINDOW_SECS=0
  spec_issue "$dir/issue" 'climb — script: the score falls round by round' 'Target latency: 40 or lower'
  out=$(run_control "$dir" rl63 relaunch --note "the climb reached its target"); rc=$?
  expect_code 0 "$rc" "a climb relaunch should succeed"$'\n'"$out"
  has_line '## Climb build' "$launch" || fail "a climb lost its climb part"
  assert_grep 'In your first session, end your turn at once' "$launch" "a climb lost its first-session stop"
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS
  pass "fm-control relaunch: a climb keeps its climb part"
}

test_relaunch_refuses_a_spec_that_cannot_start_a_session_before_stop() {
  local dir out rc what
  export FM_SPEC_SNAPSHOT_GH="$SPEC_GH" FM_SPEC_SNAPSHOT_WINDOW_SECS=0 FM_SPEC_SNAPSHOT_RETRY_SECS=0
  for what in read label shape items; do
    dir=$(new_case "spec-stop-$what" "rl64$what")
    add_spec_build "$dir" "rl64$what"
    export FM_TEST_SPEC_DIR="$dir/issue"
    spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces.'
    out=$(run_control "$dir" "rl64$what" relaunch --note "session two"); rc=$?
    expect_code 0 "$rc" "the first relaunch should succeed ($what)"$'\n'"$out"
    printf 'claude' > "$dir/fake/command"
    : > "$dir/fake/literal"
    case "$what" in
      read) : > "$dir/issue/fail" ;;
      label) printf '["spec"]\n' > "$dir/issue/labels" ;;
      shape) spec_issue "$dir/issue" 'one session — small' 'Uploads go in pieces.' ;;
      items) spec_issue "$dir/issue" 'session by session — long: two items' 'Uploads go in pieces.' 'A third thing.' ;;
    esac
    out=$(run_control "$dir" "rl64$what" relaunch --note "session three"); rc=$?
    expect_code 1 "$rc" "a spec that cannot start a session must refuse the relaunch ($what)"$'\n'"$out"
    assert_contains "$out" "needs-decision [spec-$what]" "the refusal should name the decision ($what)"
    grep -Eq "^needs-decision \\[key=spec-$what\\].*\\[at=[0-9]+\\]: " "$dir/home/state/rl64$what.status" ||
      fail "the refusal should leave a keyed decision in the task status ($what)"
    assert_contains "$out" "its agent was not touched" "the refusal should say the agent still runs ($what)"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "the old agent was stopped for a relaunch that was refused ($what)"
    [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch typed into the pane ($what)"
    assert_no_grep "session three" "$dir/home/data/rl64$what/launch-brief.md" "a refused relaunch changed the running agent's instructions ($what)"
  done
  unset FM_SPEC_SNAPSHOT_GH FM_TEST_SPEC_DIR FM_SPEC_SNAPSHOT_WINDOW_SECS FM_SPEC_SNAPSHOT_RETRY_SECS
  pass "fm-control relaunch: an unreadable, unlabelled, reshaped, or renumbered spec refuses before the old agent stops"
}

# A relaunch gives the replacement only the skills the inventory gives its
# project (bin/fm-builder-skills-lib.sh), and a home with no copy of the
# inventory refuses the relaunch before the old agent stops.
test_relaunch_gives_the_builder_only_its_skills() {
  local dir id=rl-skills out rc launch got want wt_real s
  dir=$(new_case skills "$id")
  add_ship_task "$dir" "$id" pi
  printf 'pi' > "$dir/fake/command"
  printf 'pi' > "$dir/fake/becomes"
  mkdir -p "$dir/wt/.agents/skills/local-skill"
  printf -- '---\nname: local-skill\ndescription: test\n---\n' > "$dir/wt/.agents/skills/local-skill/SKILL.md"
  for s in gh-axi no-mistakes; do
    mkdir -p "$dir/shared/$s"
    printf -- '---\nname: %s\ndescription: test\n---\n' "$s" > "$dir/shared/$s/SKILL.md"
  done
  mkdir -p "$dir/inv/config" "$dir/home/config"
  git -C "$dir/inv" init -q -b main
  cp "$ROOT/tests/fixtures/builder-skills.toml" "$dir/inv/config/builder-skills.toml"
  git -C "$dir/inv" add -A && git -C "$dir/inv" -c user.name=t -c user.email=t@t commit -qm inventory
  printf 'inventory-checkout=%s\n' "$dir/inv" > "$dir/home/config/builder-skills"
  pi_with_skill_flags() {
    printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode --skill <path> --no-skills --no-approve\\n"\n' > "$dir/fakebin/pi"
    chmod +x "$dir/fakebin/pi"
  }
  pi_with_skill_flags
  export FM_BUILDER_SHARED_SKILLS_DIR="$dir/shared"
  out=$(run_control "$dir" "$id" relaunch --note "session two"); rc=$?
  expect_code 0 "$rc" "a relaunch with the inventory should succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(grep -vx -e /exit -e /quit "$dir/fake/literal")")
  fm_test_argument_recorder "$dir/fakebin/pi"
  FM_TEST_ARGUMENTS="$dir/arguments" PATH="$dir/fakebin:$PATH" HOME="$dir/user-home" bash -c "$launch" ||
    fail "could not run the relaunch command"
  got=$(for ((s = 1; s <= $(cat "$dir/arguments/count"); s++)); do cat "$dir/arguments/$s"; printf '\n'; done)
  wt_real=$(cd "$dir/wt" && pwd -P)
  want=$(printf '%s\n' "$(cd "$dir/shared/gh-axi" && pwd -P)" "$wt_real/.agents/skills/local-skill" "$(cd "$dir/shared/no-mistakes" && pwd -P)")
  [ "$(printf '%s\n' "$got" | awk 'p { print; p = 0 } /^--skill$/ { p = 1 }')" = "$want" ] ||
    fail "the replacement should be named exactly its skills; it was given"$'\n'"$got"
  printf '%s\n' "$got" | grep -qx -- --no-skills || fail "the replacement should start with skill discovery off"
  printf '%s\n' "$got" | grep -qx -- --no-approve || fail "the replacement should not ask to trust the checkout"

  # The next start reads the forge's changed main even though the local main
  # still carries the old inventory. Switch to Claude through the same path.
  git -C "$dir/inv" remote add origin git@github.com:acme/bridge.git
  cat > "$dir/gh.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_INVENTORY_CALLS"
printf '[every]\nskills = ["gh-axi"]\n[projects.wt]\nskills = []\n'
SH
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '{"type":"system","subtype":"init","skills":["gh-axi","local-skill","no-mistakes"]}' \
  '{"type":"result","result":"## Context Usage"}'
SH
  chmod +x "$dir/gh.sh" "$dir/probe.sh"
  printf claude > "$dir/fake/becomes"
  : > "$dir/fake/literal"
  out=$(FM_TEST_INVENTORY_CALLS="$dir/forge-calls" FM_BUILDER_SKILLS_GH="$dir/gh.sh" \
    FM_BUILDER_SKILLS_CLAUDE="$dir/probe.sh" run_control "$dir" "$id" relaunch --harness claude --note 'refreshed inventory'); rc=$?
  expect_code 0 "$rc" "a Claude replacement should read the changed upstream: $out"
  assert_grep 'repos/acme/bridge/contents/config/builder-skills.toml?ref=main' "$dir/forge-calls" 'relaunch should read the actual main'
  launch=$(fm_test_launch_unframe "$(grep -vx -e /exit -e /quit "$dir/fake/literal")")
  fm_test_argument_recorder "$dir/fakebin/claude"
  FM_TEST_ARGUMENTS="$dir/claude-arguments" PATH="$dir/fakebin:$PATH" HOME="$dir/user-home" bash -c "$launch" ||
    fail 'could not replay the Claude relaunch command'
  local settings=
  for ((s = 1; s < $(cat "$dir/claude-arguments/count"); s++)); do
    [ "$(< "$dir/claude-arguments/$s")" != --settings ] || settings=$(< "$dir/claude-arguments/$((s + 1))")
  done
  assert_equals off "$(jq -r '.skillOverrides["no-mistakes"]' <<< "$settings")" 'Claude must no longer get the removed pipeline skill'
  assert_equals null "$(jq -r '.skillOverrides["gh-axi"]' <<< "$settings")" 'Claude must keep the shared skill still in main'

  # No copy of the inventory at all: the relaunch refuses and the agent runs on.
  pi_with_skill_flags
  rm -f "$dir/home/state/builder-skills.inventory.toml"
  printf 'inventory-repo=acme/bridge\n' > "$dir/home/config/builder-skills"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$dir/gh.sh"
  chmod +x "$dir/gh.sh"
  printf 'claude' > "$dir/fake/command"
  : > "$dir/fake/literal"
  out=$(FM_BUILDER_SKILLS_GH="$dir/gh.sh" run_control "$dir" "$id" relaunch --note "session four"); rc=$?
  expect_code 1 "$rc" "a home with no copy of the inventory should refuse the relaunch"$'\n'"$out"
  assert_contains "$out" "needs-decision [builder-skills-inventory]" "the refusal should name the decision"
  grep -Eq '^needs-decision \[key=builder-skills-inventory\].*\[at=[0-9]+\]: ' "$dir/home/state/$id.status" ||
    fail 'the inventory refusal should leave a keyed decision in the task status'
  assert_contains "$out" "its agent was not touched" "the refusal should say the agent still runs"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the old agent was stopped for a relaunch that was refused"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch typed into the pane"
  unset FM_BUILDER_SHARED_SKILLS_DIR
  unset -f pi_with_skill_flags
  for s in "/tmp/fm-$id"+*; do
    [ ! -e "$s" ] || TASK_TMPS+=("$s")
  done
  pass 'fm-control relaunch: Pi gets exactly its skills, Claude sees the new upstream inventory, and no copy refuses before stop'
}

# A relaunch hands the replacement the same role contract a first launch does,
# so the four base rules reach every later session too. The replacement's launch
# command is run with a stand-in that records what it was given, and the brief is
# read back the way that harness reads it: Pi from its launch argument, Claude
# from the record its doorbell names.
test_relaunch_brief_carries_the_four_base_rules() {
  local dir id harness other mode tmp
  # relaunched <harness-before> <harness-after> <note> [relaunch flags...]: one
  # relaunch of $id in $dir, checked in the launch brief on disk and in the
  # brief the replacement harness is given as its prompt. It reads $dir and $id
  # from the loop below, which sets both before each call.
  # shellcheck disable=SC2031
  relaunched() {
    local before=$1 after=$2 note=$3 out rc launch prompt source
    shift 3
    source="$dir/home/data/$id/brief.md"
    prompt="$dir/prompt"
    : > "$dir/fake/literal"
    printf '%s' "$before" > "$dir/fake/command"
    printf '%s' "$after" > "$dir/fake/becomes"
    printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
    chmod +x "$dir/fakebin/pi"
    rm -f "$dir/fakebin/claude"
    out=$(run_control "$dir" "$id" relaunch --note "$note" "$@"); rc=$?
    expect_code 0 "$rc" "a relaunch from $before to $after should succeed ($note)"$'\n'"$out"
    fm_test_assert_base_rules "$dir/home/data/$id/launch-brief.md" "$after relaunch brief ($note)" "$source"
    launch=$(fm_test_launch_unframe "$(grep -vx -e /exit -e /quit "$dir/fake/literal")")
    fm_test_argument_recorder "$dir/fakebin/$after"
    FM_TEST_ARGUMENTS="$dir/arguments" PATH="$dir/fakebin:$PATH" HOME="$dir/user-home" bash -c "$launch" ||
      fail "could not run the $after relaunch command ($note)"
    fm_test_delivered_brief "$after" "$dir/arguments" "$dir/home/state" "$prompt" "$after relaunch ($note)"
    fm_test_assert_base_rules "$prompt" "$after relaunch brief as the harness receives it ($note)" "$source"
    assert_grep "$note" "$prompt" "the $after replacement did not receive its progress note ($note)"
  }
  for harness in claude pi; do
    other=pi
    [ "$harness" != pi ] || other=claude
    id="rl-rules-$harness"
    dir=$(new_case "rules-$harness" "$id")
    add_ship_task "$dir" "$id" "$harness"
    relaunched "$harness" "$harness" "first replacement"
    relaunched "$harness" "$harness" "second replacement"
    relaunched "$harness" "$harness" "a new conversation" --fresh-conversation
    relaunched "$harness" "$other" "moved to the other harness" --harness "$other"
    relaunched "$other" "$harness" "moved back" --harness "$harness"
    for tmp in "/tmp/fm-$id"+*; do
      [ ! -e "$tmp" ] || TASK_TMPS+=("$tmp")
    done
    for mode in direct-PR local-only; do
      id="rl-rules-$harness-$mode"
      dir=$(new_case "rules-$harness-$mode" "$id")
      add_ship_task "$dir" "$id" "$harness"
      sed "s/^mode=.*/mode=$mode/" "$dir/home/state/$id.meta" > "$dir/home/state/$id.meta.tmp" &&
        mv "$dir/home/state/$id.meta.tmp" "$dir/home/state/$id.meta"
      relaunched "$harness" "$harness" "a $mode ship"
      for tmp in "/tmp/fm-$id"+*; do
        [ ! -e "$tmp" ] || TASK_TMPS+=("$tmp")
      done
    done
  done
  unset -f relaunched
  pass "fm-control relaunch: Claude and Pi replacements receive the four base rules at every relaunch, in every ship mode, across a harness switch and a new conversation"
}

test_relaunch_note_inbox_listing_is_safe_on_empty_inbox() {
  local dir out rc brief cmd inbox shell_name status
  dir=$(new_case notelist rl2b)
  add_ship_task "$dir" rl2b claude
  out=$(run_control "$dir" rl2b relaunch --note "resume"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2b/progress-note.md"
  # shellcheck disable=SC2016
  cmd=$(sed -n 's/^`\(find [^`]*\)`.*/\1/p' "$brief" | head -1)
  [ -n "$cmd" ] || fail "the progress note does not give a find-based inbox listing command"
  inbox="$dir/home/state/rl2b.inbox"
  for shell_name in bash zsh; do
    command -v "$shell_name" >/dev/null 2>&1 || continue
    rm -rf "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: absent inbox listing was not silent success (exit $status): $out"
    mkdir -p "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: empty inbox listing was not silent success (exit $status): $out"
    : > "$inbox/1000.msg"
    : > "$inbox/999.msg"
    out=$("$shell_name" -c "$cmd" 2>&1 | sed 's#.*/##' | tr '\n' ' ')
    [ "$out" = "999.msg 1000.msg " ] || fail "$shell_name: messages not listed in numeric order: $out"
  done
  pass "fm-control relaunch: the progress note's inbox listing is silent on an empty inbox"
}

test_relaunch_requires_a_note_for_a_ship_task() {
  local dir out rc before
  dir=$(new_case nonote rl3)
  add_ship_task "$dir" rl3 claude
  before=$(cat "$dir/home/data/rl3/brief.md")
  out=$(run_control "$dir" rl3 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  assert_contains "$out" "requires --note" "the refusal should name the missing note"
  [ "$(cat "$dir/home/data/rl3/brief.md")" = "$before" ] \
    || fail "a refused relaunch must not touch the instructions"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a ship task refuses without the progress note its replacement needs"
}

# --- 2. harness switch -------------------------------------------------------

test_harness_switch_moves_the_record_and_clears_prior_wiring() {
  local dir out rc
  dir=$(new_case switch rl4)
  add_ship_task "$dir" rl4 claude
  # Wiring the previous claude incarnation left in the worktree.
  mkdir -p "$dir/wt/.claude"
  printf '{"hooks":{}}\n' > "$dir/wt/.claude/settings.local.json"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl4 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the outcome should name both harnesses"
  [ "$(meta_field "$dir" rl4 harness)" = codex ] || fail "the record should follow the switch"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "the previous harness's per-task wiring must be cleared on a switch"
  assert_grep "codex" "$dir/fake/literal" "the replacement launch should be the new harness"
  [ "$(journal_field "$dir" rl4 from_harness)" = claude ] || fail "the journal should record the origin harness"
  [ "$(journal_field "$dir" rl4 to_harness)" = codex ] || fail "the journal should record the target harness"
  pass "fm-control relaunch: switching harness is one ordinary relaunch, and the old wiring goes with the old agent"
}

test_refused_relaunch_onto_polytoken_keeps_the_project_hook_layer() {
  local dir out rc
  dir=$(new_case polytokenownhooks rl45)
  add_ship_task "$dir" rl45 claude
  # The project's own polytoken hook layer and a same-named facet, neither
  # generated by firstmate; the refused arm and its abort cleanup must keep both.
  mkdir -p "$dir/wt/.polytoken/facets"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$dir/wt/.polytoken/hooks.json"
  printf -- '---\nname: firstmate-worker\n---\nproject facet\n' \
    > "$dir/wt/.polytoken/facets/firstmate-worker.md"
  printf 'polytoken' > "$dir/fake/becomes"
  # Profile validation precedes the hook-layer refusal, so the fixture must
  # advertise its explicit pin without requiring a real Polytoken installation.
  cat > "$dir/fakebin/polytoken" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'print models') printf '%s\n' 'zai/glm-5.3-flash' 'zai/glm-5.3-flash(low)' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/polytoken"
  out=$(run_control "$dir" rl45 relaunch --harness polytoken \
    --model zai/glm-5.3-flash --effort low --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a relaunch onto polytoken over a project hook layer must refuse"$'\n'"$out"
  assert_contains "$out" "not firstmate's to clobber" \
    "the refusal must come from the polytoken arm"$'\n'"$out"
  assert_contains "$(cat "$dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "an aborted relaunch must leave the project's own hook layer in place"
  assert_contains "$(cat "$dir/wt/.polytoken/facets/firstmate-worker.md" 2>/dev/null)" "project facet" \
    "an aborted relaunch must leave a facet it did not generate in place"
  [ "$(meta_field "$dir" rl45 harness)" = claude ] \
    || fail "a refused relaunch must keep the prior record"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch onto polytoken must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch onto polytoken must not stop the agent"
  pass "fm-control relaunch: a refused relaunch onto polytoken keeps the project's own hook layer and the running agent"
}

test_refused_polytoken_profile_leaves_the_running_agent() {
  local dir out rc
  dir=$(new_case polytokenprofile rl47)
  add_ship_task "$dir" rl47 claude
  printf 'polytoken' > "$dir/fake/becomes"
  cat > "$dir/fakebin/polytoken" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'print models') printf '%s\n' 'zai/glm-5.3-flash' 'zai/glm-5.3-flash(low)' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/polytoken"
  out=$(run_control "$dir" rl47 relaunch --harness polytoken --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a switch onto polytoken with default axes must refuse"$'\n'"$out"
  assert_contains "$out" "requires concrete --model and --effort" \
    "the refusal must name the missing worker profile"$'\n'"$out"
  out=$(run_control "$dir" rl47 relaunch --harness polytoken \
    --model zai/unlisted --effort low --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a switch onto an unlisted polytoken model must refuse"$'\n'"$out"
  assert_contains "$out" "is not listed by 'polytoken print models'" \
    "the refusal must come from the polytoken catalog"$'\n'"$out"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused polytoken profile must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused polytoken profile must not stop the agent"
  [ "$(meta_field "$dir" rl47 harness)" = claude ] || fail "a refused polytoken profile must keep the prior record"
  [ ! -e "$dir/wt/.polytoken" ] || fail "a refused polytoken profile must write no wiring"
  pass "fm-control relaunch: a refused polytoken profile leaves the running agent untouched"
}

test_relaunch_off_opencode_removes_tracked_wiring() {
  local dir out
  dir=$(new_case opencodetracked rl78)
  add_ship_task "$dir" rl78 opencode
  mkdir -p "$dir/wt/.opencode/plugins"
  printf 'prior busy plugin\n' > "$dir/wt/.opencode/plugins/fm-busy-state.js"
  git -C "$dir/wt" add .opencode/plugins/fm-busy-state.js
  git -C "$dir/wt" -c user.email=t@t -c user.name=t commit -q -m "tracked prior wiring"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl78 --relaunch --harness claude)
  assert_contains "$out" "spawned rl78 harness=claude" "the relaunch off opencode should complete"
  [ ! -e "$dir/wt/.opencode/plugins/fm-busy-state.js" ] \
    || fail "retiring opencode wiring must still remove tracked files as on main"
  pass "fm-spawn --relaunch: tracked opencode wiring is retired as on main"
}

test_relaunch_from_a_raw_polytoken_launch_keeps_the_project_layers() {
  local dir out
  dir=$(new_case polytokenrawprior rl46)
  add_ship_task "$dir" rl46 polytoken
  # A raw-launched polytoken task never had firstmate wiring, so the tracked
  # project hook layer and an untracked facet it did not generate both belong
  # to the project and must outlive the prior-wiring retirement.
  mkdir -p "$dir/wt/.polytoken/facets"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$dir/wt/.polytoken/hooks.json"
  git -C "$dir/wt" add .polytoken/hooks.json
  git -C "$dir/wt" -c user.email=t@t -c user.name=t commit -q -m "project hook layer"
  printf -- '---\nname: firstmate-worker\n---\nproject facet\n' \
    > "$dir/wt/.polytoken/facets/firstmate-worker.md"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl46 --relaunch --harness claude)
  assert_contains "$out" "spawned rl46 harness=claude" "the relaunch off polytoken should complete"
  assert_contains "$(cat "$dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "retiring the prior polytoken wiring must keep the project's tracked hook layer"
  assert_contains "$(cat "$dir/wt/.polytoken/facets/firstmate-worker.md" 2>/dev/null)" "project facet" \
    "retiring the prior polytoken wiring must keep a facet firstmate did not generate"
  [ -z "$(git -C "$dir/wt" status --porcelain -- .polytoken/hooks.json)" ] \
    || fail "the tracked project hook layer must be left unmodified"
  pass "fm-spawn --relaunch: retiring a raw polytoken launch's wiring keeps the project's own layers"
}

test_harness_switch_does_not_carry_the_old_profile_axes() {
  local dir out rc
  dir=$(new_case profile rl5)
  add_ship_task "$dir" rl5 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=xhigh/' \
    "$dir/home/state/rl5.meta" > "$dir/home/state/rl5.meta.tmp"
  mv "$dir/home/state/rl5.meta.tmp" "$dir/home/state/rl5.meta"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl5 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl5 model)" = default ] \
    || fail "a model chosen for the old harness must not carry to a different one"
  [ "$(meta_field "$dir" rl5 effort)" = default ] \
    || fail "an effort chosen for the old harness must not carry to a different one"
  pass "fm-control relaunch: a harness switch resets model and effort unless they are named too"
}

test_harness_switch_resolves_a_prefixed_recorded_harness() {
  local dir out rc auth
  dir=$(new_case prefixcontrol rl32)
  add_ship_task "$dir" rl32 grok-2
  printf 'grok-2' > "$dir/fake/command"
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl32.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl32.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"

  out=$(run_control "$dir" rl32 relaunch --harness claude --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "relaunch should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(sed -n '1p' "$dir/fake/literal")" = /exit ] \
    || fail "relaunch should stop a grok-prefixed task with grok's exit command"
  [ "$(meta_field "$dir" rl32 harness)" = claude ] \
    || fail "relaunch should publish the explicitly selected replacement harness"
  [ "$(journal_field "$dir" rl32 from_harness)" = grok-2 ] \
    || fail "relaunch should retain the recorded harness basename in its provenance"
  assert_contains "$out" "harness=claude from=grok-2" \
    "relaunch should report the recorded-to-selected harness transition"
  [ ! -e "$auth" ] && [ ! -e "$dir/home/state/rl32.grok-turnend-token" ] \
    && [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "relaunch should retire wiring owned by the prefixed prior harness"
  pass "fm-control relaunch: a prefixed recorded harness can switch adapters transactionally"
}

test_prefixed_recorded_harness_requires_explicit_replacement() {
  local dir out rc meta brief
  dir=$(new_case prefixrefuse rl34)
  add_ship_task "$dir" rl34 grok-2
  printf 'grok-2' > "$dir/fake/command"
  meta="$dir/home/state/rl34.meta"
  brief="$dir/home/data/rl34/brief.md"
  cp "$meta" "$dir/meta.before"
  cp "$brief" "$dir/brief.before"

  out=$(run_control "$dir" rl34 relaunch --note "continue safely"); rc=$?
  expect_code 1 "$rc" "implicit relaunch from a prefixed command should refuse"
  assert_contains "$out" "original launch command cannot be reconstructed from its recorded basename" \
    "the refusal should name the missing launch identity"
  assert_contains "$out" "would substitute the canonical adapter 'grok'" \
    "the refusal should name the unsafe substitution"
  assert_contains "$out" "Pass an explicit --harness" \
    "the refusal should name the deliberate replacement path"
  cmp -s "$meta" "$dir/meta.before" \
    || fail "a refused prefixed relaunch must leave metadata byte-identical"
  cmp -s "$brief" "$dir/brief.before" \
    || fail "a refused prefixed relaunch must leave instructions byte-identical"
  [ "$(cat "$dir/fake/command")" = grok-2 ] \
    || fail "a refused prefixed relaunch must leave the original agent alive"
  [ -z "$(cat "$dir/fake/literal")" ] && [ -z "$(cat "$dir/fake/keys")" ] \
    || fail "a refused prefixed relaunch must deliver no lifecycle input"
  [ ! -e "$dir/home/state/rl34.control-relaunch" ] \
    || fail "a refused prefixed relaunch must not create a durable journal"
  pass "fm-control relaunch: a prefixed command requires an explicit replacement harness"
}

test_same_harness_relaunch_keeps_the_profile_axes() {
  local dir out rc
  dir=$(new_case keepprofile rl6)
  add_ship_task "$dir" rl6 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=high/' \
    "$dir/home/state/rl6.meta" > "$dir/home/state/rl6.meta.tmp"
  mv "$dir/home/state/rl6.meta.tmp" "$dir/home/state/rl6.meta"
  # The task is on a spec, and this home's fleet activity ledger is on.
  printf 'spec=acme/web#5\n' >> "$dir/home/state/rl6.meta"
  mkdir -p "$dir/home/config"
  : > "$dir/home/config/fleet-ledger"
  out=$(run_control "$dir" rl6 relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl6 model)" = opus ] || fail "the model should carry across a same-harness relaunch"
  [ "$(meta_field "$dir" rl6 effort)" = high ] || fail "the effort should carry across a same-harness relaunch"
  assert_equals 'dispatch.relaunched rl6 claude/opus/high control' \
    "$(jq -r '"\(.event) \(.task) \(.profile.harness)/\(.profile.model)/\(.profile.effort) \(.via)"' "$dir/home/data/dispatch-record.jsonl")" \
    "the relaunch appends its new profile to the dispatch record"
  [ "$(meta_field "$dir" rl6 spec)" = 'acme/web#5' ] || fail "the task's spec should carry across a relaunch"
  assert_equals '["task.relaunched","rl6","acme/web#5","claude","opus","control",2]' \
    "$(jq -c '[.event, .task, .spec, .harness, .model, .via, .v]' "$dir/home/state/fleet-ledger.jsonl")" \
    "the relaunch is in the fleet ledger with the task's spec"
  assert_equals "$(meta_field "$dir" rl6 spawn_gen | sed 's/^s\([0-9]*\)\..*/\1/')" "$(jq .at "$dir/home/state/fleet-ledger.jsonl")" \
    "the relaunch is timed by the launch its task record names"
  pass "fm-control relaunch: a same-harness relaunch keeps the profile axes and the spec it was running with and records the relaunch"
}

test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop() {
  local dir out rc id=rl-ultra
  dir=$(new_case native-ultra "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  sed 's|^model=default$|model=codex-native/gpt-6-astra|; s/^effort=default$/effort=ultra/' \
    "$dir/home/state/$id.meta" > "$dir/home/state/$id.meta.tmp"
  mv "$dir/home/state/$id.meta.tmp" "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --model openai-codex/gpt-6-astra --note "invalid native effort transfer"); rc=$?
  expect_code 1 "$rc" "Ultra transferred to ordinary Pi"
  assert_contains "$out" "ultra effort requires pi or pi-signed" "model-aware relaunch refusal missing"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "invalid Ultra relaunch stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "invalid Ultra relaunch sent lifecycle input"
  out=$(run_control "$dir" "$id" relaunch --note "preserve explicit native effort"); rc=$?
  expect_code 0 "$rc" "native Ultra relaunch failed: $out"
  [ "$(meta_field "$dir" "$id" effort)" = ultra ] || fail "relaunch lost Ultra metadata"
  [ "$(meta_field "$dir" "$id" model)" = codex-native/gpt-6-astra ] || fail "relaunch lost native model"
  assert_contains "$(cat "$dir/fake/literal")" "--codex-effort 'ultra'" "relaunch lost native flag"
  assert_not_contains "$(cat "$dir/fake/literal")" "--thinking 'ultra'" "relaunch used an invalid Pi level"
  pass "native Ultra relaunch preserves its profile and rejects an unsupported model before stopping"
}

# A fake claude that answers `claude auth status` the way the real runner
# does: signed in only when the selected config root holds a stored login.
make_claude_auth_stub() {  # <case-dir>
  cat > "$1/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  chmod +x "$1/fakebin/claude"
}

test_signed_out_worker_account_pin_refuses_before_stop() {
  local dir out rc id=rl-acct-out
  dir=$(new_case acct-out "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch --note "account signed out"); rc=$?
  expect_code 1 "$rc" "a relaunch under a signed-out account pin must refuse"
  assert_contains "$out" "config/claude-account pins Claude workers to $dir/work, which is not signed in" \
    "the refusal should name the pin and the signed-out root"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a signed-out pin must refuse before the running agent stops"
  [ ! -s "$dir/fake/literal" ] || fail "a signed-out pin must refuse before any lifecycle input is sent"
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "a refused relaunch must leave the task record untouched"
  pass "fm-control relaunch: a signed-out worker account pin refuses before the old agent stops"
}

test_worker_account_pin_follows_the_relaunch() {
  local dir out rc id=rl-acct
  dir=$(new_case acct "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  : > "$dir/work/.credentials.json"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  out=$(run_control "$dir" "$id" relaunch --note "pinned account"); rc=$?
  expect_code 0 "$rc" "a relaunch under a signed-in account pin should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/work" ] || fail "the relaunched record should carry the pinned account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/work'" \
    "the replacement should launch under the pinned root"
  assert_contains "$(cat "$dir/fake/literal")" '"disableClaudeAiConnectors":true' \
    "the relaunched Claude worker must start without claude.ai connectors"
  rm "$dir/home/config/claude-account"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" "$id" relaunch --note "pin removed"); rc=$?
  expect_code 0 "$rc" "a relaunch after the pin is removed should succeed"$'\n'"$out"
  assert_no_grep "account=" "$dir/home/state/$id.meta" "a relaunch without a pin must drop the previous account from the record"
  assert_not_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR=" \
    "an unpinned replacement must launch exactly as before"
  pass "fm-control relaunch: the replacement follows the home's current worker account pin"
}

# add_listed_task <case-dir> <id> <recorded-account>: a live Claude ship
# recorded on <recorded-account> in a home declaring two signed-in accounts,
# first and second, plus a signed-out one.
add_listed_task() {
  local dir=$1 id=$2 recorded=$3
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/first" "$dir/second" "$dir/signed-out"
  : > "$dir/first/.credentials.json"
  : > "$dir/second/.credentials.json"
  printf '%s\n' "$dir/first" "default $dir/second" "$dir/signed-out" > "$dir/home/config/claude-accounts"
  [ -z "$recorded" ] || echo "account=$recorded" >> "$dir/home/state/$id.meta"
}

test_account_list_relaunch_reuses_the_recorded_account() {
  local dir out rc id=rl-list
  dir=$(new_case list-reuse "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  out=$(run_control "$dir" "$id" relaunch --note "same account"); rc=$?
  expect_code 0 "$rc" "a relaunch under a list should reuse the recorded account"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "the relaunched record should keep the recorded account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/first'" \
    "the replacement should launch under the recorded account"
  : > "$dir/fake/literal"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" "$id" --relaunch); rc=$?
  expect_code 0 "$rc" "a direct fm-spawn --relaunch under a list should reuse the recorded account"$'\n'"$out"
  assert_contains "$out" "account=$dir/first" "the direct relaunch should report the recorded account"
  pass "fm-control relaunch: a declared account list keeps the account the task records"
}

test_bridge_moves_hold_for_a_relaunch() {
  local dir out rc id=rl-moves
  dir=$(new_case moves "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  echo "spec=acme/widgets#42" >> "$dir/home/state/$id.meta"
  printf '%s\n' '{"default": [{"harness": "claude", "model": "claude-opus-5-5"}]}' > "$dir/home/config/crew-dispatch.json"
  FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$ROOT/bin/fm-moves.sh" record mv-a account acme/widgets#42 --value second >/dev/null || fail "account move not recorded"
  FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$ROOT/bin/fm-moves.sh" record mv-m model acme/widgets#42 --value claude-opus-5-5 >/dev/null || fail "model move not recorded"
  jq -n --arg a "$dir/first" --arg b "$dir/second" --argjson now "$(date +%s)" '{state: "ok", best: 80, checked_at: $now, accounts: [
    {account: $a, remaining: 80, resetsAt: ($now + 90000 | todate), read_at: $now, error: null, eligible: true}, {account: $b, remaining: 6, resetsAt: ($now + 90000 | todate), read_at: $now, error: null, eligible: true}]}' \
    > "$dir/home/state/claude-limits.json"
  out=$(run_control "$dir" "$id" relaunch --note "moves"); rc=$?
  [ "$rc" -ne 0 ] || fail "a relaunch onto a picked account under the start floor should refuse"
  assert_contains "$out" "account second has 6% of its week left" "and say why"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "the refused relaunch should change nothing"
  out=$(run_control "$dir" "$id" relaunch --note "moves" --despite-limits); rc=$?
  expect_code 0 "$rc" "a relaunch of a spec with moves should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "the relaunch should take the account the move set"
  [ "$(meta_field "$dir" "$id" model)" = claude-opus-5-5 ] || fail "the relaunch should take the model the move set"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/second'" "the replacement launches under the move's account"
  # A reviewer of the spec, with no builder task here, keeps its own account.
  id=rl-review
  dir=$(new_case moves-review "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  printf 'spec=acme/widgets#42\nreview_of=https://github.com/acme/widgets/pull/9\n' >> "$dir/home/state/$id.meta"
  FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$ROOT/bin/fm-moves.sh" record mv-a account acme/widgets#42 --value second >/dev/null || fail "account move not recorded"
  out=$(run_control "$dir" "$id" relaunch --note "review"); rc=$?
  expect_code 0 "$rc" "a relaunch of a reviewer should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "a reviewer's relaunch took the builder's account"
  [ -n "$(meta_field "$dir" "$id" review_of)" ] || fail "the relaunch dropped the record that it is a reviewer"
  pass "fm-control relaunch: the model and account the Bridge's moves set hold for the relaunch, and not for a reviewer's"
}

test_account_list_relaunch_moves_only_on_explicit_account() {
  local dir out rc id=rl-list-move
  dir=$(new_case list-move "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/second" --note "first is exhausted"); rc=$?
  expect_code 0 "$rc" "an explicit --account relaunch should move the task"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "the relaunched record should name the new account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/second'" \
    "the replacement should launch under the explicitly chosen account"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" "$id" relaunch --note "stay"); rc=$?
  expect_code 0 "$rc" "a later plain relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "a later relaunch should keep the moved account"
  pass "fm-control relaunch: only an explicit --account moves a task to another declared account"
}

test_account_list_relaunch_refusals_happen_before_stop() {
  local dir out rc id=rl-list-refuse case_name recorded flag needle
  for case_name in undeclared newline signed-out unrecorded removed wrong-harness; do
    dir=$(new_case "list-refuse-$case_name" "$id")
    recorded="$dir/first"
    flag=()
    case "$case_name" in
      undeclared)
        flag=(--account "$dir/elsewhere")
        needle="account '$dir/elsewhere' is not declared in config/claude-accounts" ;;
      newline)
        flag=(--account "$dir/elsewhere"$'\n'"$dir/second")
        needle="--account must name one config/claude-accounts entry exactly, with no control characters" ;;
      signed-out)
        flag=(--account "$dir/signed-out")
        needle="config/claude-accounts pins Claude workers to $dir/signed-out, which is not signed in" ;;
      unrecorded)
        recorded=
        needle="must name one with --account" ;;
      removed)
        recorded="$dir/retired"
        needle="account '$dir/retired' is not declared in config/claude-accounts" ;;
      wrong-harness)
        flag=(--harness codex --account "$dir/second")
        needle="needs config/codex-accounts, which this home does not declare" ;;
    esac
    add_listed_task "$dir" "$id" "$recorded"
    cp "$dir/home/state/$id.meta" "$dir/meta-before"
    out=$(run_control "$dir" "$id" relaunch ${flag[@]+"${flag[@]}"} --note "refuse $case_name"); rc=$?
    expect_code 1 "$rc" "the $case_name relaunch must refuse"$'\n'"$out"
    assert_contains "$out" "$needle" "the $case_name refusal should say why"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "the $case_name refusal must happen before the running agent stops"
    [ ! -s "$dir/fake/literal" ] || fail "the $case_name refusal must send no lifecycle input"
    cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the $case_name refusal must leave the task record untouched"
  done
  pass "fm-control relaunch: undeclared, newline-split, signed-out, unrecorded, retired, and wrong-runner accounts refuse before the old agent stops"
}

make_codex_auth_stub() {  # <case-dir>
  cat > "$1/fakebin/codex" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = login ] && [ "${2:-}" = status ] || exit 0
[ -f "${CODEX_HOME:-$HOME/.codex}/auth.json" ]
SH
  chmod +x "$1/fakebin/codex"
}

test_codex_account_list_relaunch_keeps_or_moves_the_recorded_account() {
  local dir out rc id=rl-codex-list
  dir=$(new_case codex-list "$id")
  add_ship_task "$dir" "$id" codex
  printf 'codex' > "$dir/fake/command"
  printf 'codex' > "$dir/fake/becomes"
  make_codex_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/first" "$dir/second" "$dir/signed-out"
  : > "$dir/first/auth.json"
  : > "$dir/second/auth.json"
  printf '%s\n' "$dir/first" "$dir/second" "$dir/signed-out" > "$dir/home/config/codex-accounts"
  echo "account=$dir/first" >> "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --note "same account"); rc=$?
  expect_code 0 "$rc" "a Codex relaunch under a list should reuse the recorded account"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "the relaunched record should keep the recorded Codex account"
  assert_contains "$(cat "$dir/fake/literal")" "CODEX_HOME='$dir/first'" \
    "the replacement should launch under the recorded Codex home"
  : > "$dir/fake/literal"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/signed-out" --note "refuse"); rc=$?
  expect_code 1 "$rc" "a signed-out Codex account must refuse"$'\n'"$out"
  assert_contains "$out" "config/codex-accounts pins Codex workers to $dir/signed-out, which is not signed in" "the refusal should say why"
  [ "$(cat "$dir/fake/command")" = codex ] || fail "the refusal must happen before the running agent stops"
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the refusal must leave the task record untouched"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/second" --note "first is exhausted"); rc=$?
  expect_code 0 "$rc" "an explicit --account relaunch should move the Codex task"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "the relaunched record should name the new Codex account"
  assert_contains "$(cat "$dir/fake/literal")" "CODEX_HOME='$dir/second'" \
    "the replacement should launch under the explicitly chosen Codex home"
  pass "fm-control relaunch: a Codex task keeps its recorded account, refuses a signed-out one before stopping, and moves only on --account"
}

check_secondmate_token_relaunch() {
  local dir=$1 id=$2 pin=$3 out rc ref=op://firstmate/claude-account-2/credential
  printf '%s\n' "$ref" > "$pin"
  cat > "$dir/fakebin/security" <<'SH'
#!/usr/bin/env bash
printf '%s\n' fixture-service-key
SH
  cat > "$dir/fakebin/op" <<'SH'
#!/usr/bin/env bash
[[ $# = 2 && $1 = read && $2 = op://firstmate/claude-account-2/credential &&
   ${OP_SERVICE_ACCOUNT_TOKEN:-} = fixture-service-key ]] || exit 2
printf '%s\n' fixture-oauth-token
SH
  cat > "$dir/fakebin/claude" <<SH
#!/usr/bin/env bash
[ "\$*" = 'auth status' ] || exit 0
[ "\${CLAUDE_CODE_OAUTH_TOKEN:-}" = fixture-oauth-token ] || exit 2
printf 'checked\n' >> '$dir/token-checks'
if [ -f '$dir/reject-token' ]; then
  printf '%s\n' "\$CLAUDE_CODE_OAUTH_TOKEN" >&2
  printf '{"loggedIn":false}\n'
else
  printf '{"loggedIn":true,"authMethod":"oauth_token"}\n'
fi
SH
  chmod +x "$dir/fakebin/security" "$dir/fakebin/op" "$dir/fakebin/claude"
  : > "$dir/reject-token"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch); rc=$?
  expect_code 1 "$rc" 'relaunch must refuse the newly pinned token when the sign-in check fails'
  assert_contains "$out" 'Claude did not accept the OAuth token' 'the refusal must name the failing check'
  assert_not_contains "$out" 'fixture-oauth-token' 'the sign-in failure must not disclose the token'
  [ "$(<"$dir/token-checks")" = checked ] || fail 'the token must reach the sign-in check'
  [ "$(<"$dir/fake/command")" = claude ] || fail 'the running Claude mate must remain alive'
  [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] || fail 'a failed token check must send no lifecycle input'
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail 'a failed token check must preserve metadata'
  rm "$dir/reject-token"
  out=$(run_control "$dir" "$id" relaunch); rc=$?
  expect_code 0 "$rc" "the secondmate should relaunch once the token passes: $out"
  [ "$(meta_field "$dir" "$id" account)" = "$ref" ] || fail 'the replacement must record the current per-mate pin'
  assert_grep "launch '$ref'" "$dir/fake/literal" 'the replacement must launch on its token pin, not its previously recorded account'
  pass 'fm-control relaunch: the local Claude secondmate must pass its current token check before the old agent stops'
}

test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop() {
  local dir out rc id=rl-sm-acct harness file variable pin
  for harness in claude pi; do
    dir=$(new_case "sm-account-$harness" "$id")
    add_ship_task "$dir" "$id" "$harness"
    make_claude_auth_stub "$dir"
    cat > "$dir/fakebin/pi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --help) printf 'Options: --tui-mode\n' ;;
  auth)
    if grep -qx "$4" "$PI_CODING_AGENT_DIR/signed-in" 2>/dev/null; then
      printf '{"status":"ready"}\n'
    else
      printf '{"status":"not_ready","reason":"credentials_not_configured"}\n'
      exit 1
    fi ;;
esac
SH
    chmod +x "$dir/fakebin/pi"
    file=claude-account; variable=CLAUDE_CONFIG_DIR
    if [ "$harness" = pi ]; then file=pi-account; variable=PI_CODING_AGENT_DIR; fi
    printf '%s' "$harness" > "$dir/fake/command"
    printf '%s' "$harness" > "$dir/fake/becomes"
    mkdir -p "$dir/wt/state" "$dir/wt/data" "$dir/wt/bin" \
      "$dir/home/config/secondmate-accounts/$id" "$dir/primary" "$dir/mate" "$dir/new-mate"
    printf '%s\n' "$id" > "$dir/wt/.fm-secondmate-home"
    printf '# agents\n' > "$dir/wt/AGENTS.md"
    printf '# charter\n' > "$dir/wt/data/charter.md"
    printf '%s openai-codex/gpt-5.5\n' "$harness" > "$dir/home/config/secondmate-harness"
    {
      printf 'window=fmses:fm-%s\nendpoint_task_id=%s\n' "$id" "$id"
      printf 'worktree=%s\nproject=%s\nhome=%s\n' "$dir/wt" "$dir/wt" "$dir/wt"
      printf 'harness=%s\nkind=secondmate\nmode=secondmate\nyolo=off\nmodel=default\neffort=default\n' "$harness"
    } > "$dir/home/state/$id.meta"
    : > "$dir/primary/.credentials.json"
    : > "$dir/mate/.credentials.json"
    : > "$dir/new-mate/.credentials.json"
    printf 'openai-codex\n' > "$dir/primary/signed-in"
    printf 'openai-codex\n' > "$dir/mate/signed-in"
    printf 'openai-codex\n' > "$dir/new-mate/signed-in"
    printf '%s\n' "$dir/primary" > "$dir/home/config/$file"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$dir/home/config/$file"
    pin="$dir/home/config/secondmate-accounts/$id/$file"
    printf '%s\n' "$dir/mate" > "$pin"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "the secondmate should relaunch on its $harness pin: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/mate'" "the replacement must use the mate's pin"
    [ "$(meta_field "$dir" "$id" account)" = "$dir/mate" ] || fail "the record must name the mate's account"
    printf '%s\n' "$dir/new-mate" > "$pin"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$pin"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "a changed durable pin should govern relaunch: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/new-mate'" "relaunch must not reuse the old recorded account"
    rm "$dir/new-mate/.credentials.json" "$dir/new-mate/signed-in"
    cp "$dir/home/state/$id.meta" "$dir/meta-before"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 1 "$rc" "a signed-out mate account must refuse before stop"
    assert_contains "$out" "$pin" "the refusal must name the mate setting"
    assert_contains "$out" 'not signed in' "the refusal must name the reason"
    [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "the running mate must remain alive"
    [ ! -s "$dir/fake/literal" ] || fail "the refused relaunch must send no lifecycle input"
    cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the refused relaunch must preserve metadata"
    rm "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "removing the mate pin should restore the primary's pin: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/primary'" "an absent mate setting must restore the primary's pin"
    if [ "$harness" = claude ]; then check_secondmate_token_relaunch "$dir" "$id" "$pin"; fi
  done
  pass "fm-control relaunch: mate pins are re-read for Claude and Pi, and unusable pins refuse before stopping the agent"
}

test_pi_exclude_tools_follow_the_relaunch() {
  local dir out rc id=rl-pi-excl
  dir=$(new_case pi-exclude "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  mkdir -p "$dir/home/config"
  printf '%s\n' '# hide writes' 'mcp__srv__writeTool' 'mcp__srv__adminTool' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "keep exclusions"); rc=$?
  expect_code 0 "$rc" "a Pi relaunch with exclusions should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--exclude-tools 'mcp__srv__writeTool,mcp__srv__adminTool'" \
    "the relaunched Pi worker must keep the home's tool exclusions"
  rm "$dir/home/config/crew-exclude-tools"
  : > "$dir/fake/literal"
  printf pi > "$dir/fake/command"
  out=$(run_control "$dir" "$id" relaunch --note "exclusions removed"); rc=$?
  expect_code 0 "$rc" "a Pi relaunch after the file is removed should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/fake/literal")" "--exclude-tools" \
    "a relaunch without the file must launch with no exclusions"
  pass "fm-control relaunch: a Pi replacement keeps the home's tool exclusions"
}

test_claude_exclude_tools_follow_the_relaunch() {
  local dir out rc id=rl-claude-excl
  dir=$(new_case claude-exclude "$id")
  add_ship_task "$dir" "$id" claude
  printf claude > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  mkdir -p "$dir/home/config"
  printf '%s\n' '# hide unused schemas' 'Workflow' 'mcp__srv' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "keep exclusions"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch with exclusions should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--disallowedTools 'Workflow,mcp__srv' --append-system-prompt " \
    "the relaunched Claude worker must keep the home's tool exclusions"
  rm "$dir/home/config/crew-exclude-tools"
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  out=$(run_control "$dir" "$id" relaunch --note "exclusions removed"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch after the file is removed should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/fake/literal")" "--disallowedTools" \
    "a relaunch without the file must launch with no exclusions"
  pass "fm-control relaunch: a Claude replacement keeps the home's tool exclusions"
}

test_exclude_tools_refusals_happen_before_the_agent_stops() {
  local dir out rc id=rl-excl-refuse
  dir=$(new_case excl-refuse "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'two words' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "bad list"); rc=$?
  expect_code 1 "$rc" "a malformed exclusion list must refuse the relaunch"
  assert_contains "$out" "config/crew-exclude-tools has a malformed entry" "refusal must name the entry"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "a malformed exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  printf '%s\n' 'mcp__srv__writeTool' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --harness codex --note "switch runtime"); rc=$?
  expect_code 1 "$rc" "relaunching onto a runtime that cannot hide tools must refuse"
  assert_contains "$out" "config/crew-exclude-tools" "refusal must name the config file"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "an unhonorable exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  pass "fm-control relaunch: exclusion-list refusals happen before the running agent stops"
}

# config/crew-opt-in-tools (docs/configuration.md "Lean worker tools"): the
# task's recorded opt-in rides every relaunch. These cases execute the launch
# the stub received against an argv-capturing stand-in for the harness, kept
# off the relaunch's own PATH so no probe can reach it.
write_lean_list() {  # <case-dir>
  mkdir -p "$1/home/config"
  printf '%s\n' '# opt-in tools' 'mcp__claude-in-chrome' 'mcp__meta-ads' 'Artifact' 'claude.ai-connectors' \
    > "$1/home/config/crew-opt-in-tools"
}

# relaunch_argv <case-dir> <harness>: execute the replacement launch the stub
# received after the previous agent's exit and write its NUL-separated argv to
# <case-dir>/argv.
relaunch_argv() {
  local dir=$1 harness=$2 launch
  launch=$(awk '$0 == "/exit" || $0 == "/quit" { buf = ""; next } { buf = buf $0 "\n" } END { printf "%s", buf }' "$dir/fake/literal")
  launch=$(fm_test_launch_unframe "${launch%$'\n'}")
  mkdir -p "$dir/argvbin"
  cat > "$dir/argvbin/$harness" <<'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$FM_ARGV_OUT"
SH
  chmod +x "$dir/argvbin/$harness"
  : > "$dir/argv"
  FM_ARGV_OUT="$dir/argv" PATH="$dir/argvbin:$PATH" bash -c "$launch" >/dev/null 2>&1 \
    || fail "could not execute the replacement $harness launch"
  [ -s "$dir/argv" ] || fail "the replacement launch never reached $harness"
}

relaunch_argv_after() {  # <case-dir> <flag>
  tr '\0' '\n' < "$1/argv" | awk -v flag="$2" 'found { print; exit } $0 == flag { found = 1 }'
}

test_lean_tools_opt_in_follows_the_relaunch_and_a_harness_switch() {
  local dir out rc id=rl-lean
  dir=$(new_case lean "$id")
  add_ship_task "$dir" "$id" claude
  printf 'opt_in_tools=mcp__meta-ads\n' >> "$dir/home/state/$id.meta"
  write_lean_list "$dir"
  out=$(run_control "$dir" "$id" relaunch --note "keep the opt-in"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch with a recorded opt-in should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" opt_in_tools)" = mcp__meta-ads ] || fail "the relaunch dropped the recorded opt-in"
  [ "$(grep -c '^opt_in_tools=' "$dir/home/state/$id.meta")" = 1 ] || fail "the relaunch duplicated the opt-in record"
  relaunch_argv "$dir" claude
  [ "$(relaunch_argv_after "$dir" --disallowedTools)" = 'mcp__claude-in-chrome,Artifact' ] \
    || fail "the Claude replacement must hide the lean entries the task did not opt in to: $(relaunch_argv_after "$dir" --disallowedTools)"
  printf '%s' "$(relaunch_argv_after "$dir" --settings)" | jq -e '.disableClaudeAiConnectors == true and .env.ENABLE_TOOL_SEARCH == "true"' >/dev/null \
    || fail "the Claude replacement must switch connector loading off and pin tool search literally"
  assert_grep 'Opted in for this task: mcp__meta-ads.' "$dir/home/data/$id/launch-brief.md" \
    "the replacement's launch brief must name its opted-in tools"

  # A runtime that cannot hide tools relaunches with its usual tools and a
  # visible notice, and the record keeps the opt-in for a later switch back.
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  printf codex > "$dir/fake/becomes"
  out=$(run_control "$dir" "$id" relaunch --harness codex --note "switch to codex"); rc=$?
  expect_code 0 "$rc" "the lean list must not block a relaunch onto codex"$'\n'"$out"
  assert_contains "$out" "notice: config/crew-opt-in-tools is not applied to this codex launch" \
    "the skipped lean list must be visible on relaunch"
  [ "$(meta_field "$dir" "$id" opt_in_tools)" = mcp__meta-ads ] || fail "a harness switch dropped the recorded opt-in"
  relaunch_argv "$dir" codex
  tr '\0' '\n' < "$dir/argv" | grep -q -e '--disallowedTools' -e 'disableClaudeAiConnectors' \
    && fail "the codex replacement must receive no Claude tool flags"
  assert_not_contains "$(cat "$dir/home/data/$id/launch-brief.md")" '# Worker tools' \
    "a skipped lean list must not tell the codex worker tools are missing"

  : > "$dir/fake/literal"
  printf codex > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  out=$(run_control "$dir" "$id" relaunch --harness claude --note "back to claude"); rc=$?
  expect_code 0 "$rc" "a relaunch back onto Claude should succeed"$'\n'"$out"
  relaunch_argv "$dir" claude
  [ "$(relaunch_argv_after "$dir" --disallowedTools)" = 'mcp__claude-in-chrome,Artifact' ] \
    || fail "switching back to Claude must restore the same opt-in"
  pass "fm-control relaunch: the recorded opt-in follows the replacement, survives a codex switch with a notice, and applies again on Claude"
}

test_lean_tools_relaunch_refusals_and_unlisted_opt_in() {
  local dir out rc id=rl-lean-refuse
  dir=$(new_case lean-refuse "$id")
  add_ship_task "$dir" "$id" claude
  printf 'opt_in_tools=mcp__retired-server\n' >> "$dir/home/state/$id.meta"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'two words' > "$dir/home/config/crew-opt-in-tools"
  out=$(run_control "$dir" "$id" relaunch --note "bad list"); rc=$?
  expect_code 1 "$rc" "a malformed lean list must refuse the relaunch"
  assert_contains "$out" "config/crew-opt-in-tools has a malformed entry" "the refusal must name the entry"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a malformed lean list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"

  # An opt-in entry the list no longer names is simply available, not a refusal.
  write_lean_list "$dir"
  out=$(run_control "$dir" "$id" relaunch --note "list changed"); rc=$?
  expect_code 0 "$rc" "a recorded opt-in the list no longer names must not block the relaunch"$'\n'"$out"
  relaunch_argv "$dir" claude
  [ "$(relaunch_argv_after "$dir" --disallowedTools)" = 'mcp__claude-in-chrome,mcp__meta-ads,Artifact' ] \
    || fail "the replacement must hide every current lean entry"
  out=$(run_spawn "$dir" "$id" --relaunch --opt-in-tools mcp__meta-ads); rc=$?
  expect_code 1 "$rc" "fm-spawn --relaunch must refuse a new opt-in"
  assert_contains "$out" "--relaunch reuses the task's recorded opt-in tools" "the refusal must explain itself"

  # A recorded single-connector opt-in the list no longer allows (the list now
  # hides the other connectors only through claude.ai-connectors) keeps
  # connector loading off and reports that connector as not loaded.
  sed 's/^opt_in_tools=.*/opt_in_tools=mcp__claude_ai_Higgsfield/' "$dir/home/state/$id.meta" > "$dir/meta.tmp"
  mv "$dir/meta.tmp" "$dir/home/state/$id.meta"
  printf '%s\n' 'mcp__claude_ai_Higgsfield' >> "$dir/home/config/crew-opt-in-tools"
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  out=$(run_control "$dir" "$id" relaunch --note "connector no longer allowed"); rc=$?
  expect_code 0 "$rc" "a recorded connector opt-in the list no longer allows must not block the relaunch"$'\n'"$out"
  relaunch_argv "$dir" claude
  printf '%s' "$(relaunch_argv_after "$dir" --settings)" | jq -e '.disableClaudeAiConnectors == true' >/dev/null \
    || fail "an unallowed connector opt-in must leave connector loading off"
  assert_grep 'Not loaded for this task: mcp__claude-in-chrome, mcp__meta-ads, Artifact, claude.ai-connectors (automatic claude.ai connector loading), mcp__claude_ai_Higgsfield.' \
    "$dir/home/data/$id/launch-brief.md" "the replacement's brief must report the connector as not loaded"
  pass "fm-control relaunch: a malformed lean list refuses before the agent stops, and a stale opt-in entry does not"
}

test_lean_tools_promotion_records_the_opt_in_for_the_relaunch() {
  local dir home id=rl-lean-promote brief out
  dir=$(new_case lean-promote "$id")
  home="$dir/home"
  fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
  FM_HOME="$home" "$BRIEF" "$id" firstmate --scout >/dev/null || fail "could not scaffold the scout brief"
  brief="$home/data/$id/brief.md"
  sed 's/{TASK}/Check the lean tool opt-in on promotion./; s/{FIRSTMATE_SPEC}/Keep the opt-in for the ship./' \
    "$brief" > "$brief.filled"
  mv "$brief.filled" "$brief"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/wt"
    echo "project=$dir/proj"
    echo "harness=claude"
    echo "kind=scout"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "opt_in_tools=mcp__claude-in-chrome"
  } > "$home/state/$id.meta"
  TASK_TMPS+=("/tmp/fm-$id")
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$dir/wt" > "$dir/fake/cwd"
  write_lean_list "$dir"

  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$PROMOTE" "$id" --mode no-mistakes --yolo off --opt-in-tools mcp__google-ads-ro 2>&1)
  expect_code 1 "$?" "promotion must refuse an opt-in the lean list does not name"
  assert_contains "$out" "config/crew-opt-in-tools does not list" "the promotion refusal must explain itself"
  grep -qx 'kind=scout' "$home/state/$id.meta" || fail "a refused promotion changed the task record"

  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$PROMOTE" "$id" --mode no-mistakes --yolo off --opt-in-tools mcp__meta-ads,mcp__claude-in-chrome 2>&1) \
    || fail "promotion with a listed opt-in should succeed: $out"
  [ "$(meta_field "$dir" "$id" opt_in_tools)" = mcp__meta-ads,mcp__claude-in-chrome ] \
    || fail "promotion must replace the recorded opt-in"
  [ "$(grep -c '^opt_in_tools=' "$home/state/$id.meta")" = 1 ] || fail "promotion duplicated the opt-in record"
  assert_contains "$out" "the running worker keeps the tools it launched with" "promotion must say how the opt-in is adopted"
  assert_contains "$out" "bin/fm-control.sh $id relaunch" "promotion must name the relaunch that adopts the opt-in"

  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" "$id" --relaunch) || fail "the promoted relaunch should succeed: $out"
  relaunch_argv "$dir" claude
  [ "$(relaunch_argv_after "$dir" --disallowedTools)" = 'Artifact' ] \
    || fail "the promoted replacement must hide only the entries the ship did not opt in to: $(relaunch_argv_after "$dir" --disallowedTools)"
  assert_grep 'Opted in for this task: mcp__claude-in-chrome, mcp__meta-ads.' "$home/data/$id/launch-brief.md" \
    "the promoted replacement's launch brief must name the ship's opt-in"
  pass "fm-promote --opt-in-tools: the ship's opt-in is validated, recorded once, and adopted by the next relaunch"
}

test_explicit_model_wins_over_the_recorded_one() {
  local dir out rc
  dir=$(new_case explicit rl7)
  add_ship_task "$dir" rl7 claude
  out=$(run_control "$dir" rl7 relaunch --model sonnet --effort low --note "dialling down"); rc=$?
  expect_code 0 "$rc" "relaunch with explicit axes should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl7 model)" = sonnet ] || fail "an explicit model should be recorded"
  [ "$(meta_field "$dir" rl7 effort)" = low ] || fail "an explicit effort should be recorded"
  pass "fm-control relaunch: explicit model and effort win over the recorded ones"
}

test_relaunch_onto_an_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case badharness rl8)
  add_ship_task "$dir" rl8 claude
  out=$(run_control "$dir" rl8 relaunch --harness someagent --note "x"); rc=$?
  expect_code 1 "$rc" "an unverified target harness should refuse"
  assert_contains "$out" "not a verified harness" "the refusal should name the unverified adapter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: refuses to relaunch onto an adapter with no verified mechanics"
}

test_prior_harness_turnend_registry_entry_is_cleared() {
  local dir auth
  dir=$(new_case grokauth rl9)
  add_ship_task "$dir" rl9 grok
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl9.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl9.turn-ended" > "$auth"
  printf 'grok' > "$dir/fake/command"
  printf 'grok' > "$dir/fake/becomes"
  run_control "$dir" rl9 relaunch --note "restart on the same runtime" >/dev/null
  [ ! -e "$auth" ] \
    || fail "the previous incarnation's turn-end registry entry must not outlive it"
  pass "fm-control relaunch: the retired incarnation's global turn-end token is revoked"
}

test_wiring_removal_failure_refuses_before_replacement_arm() {
  local dir hook out rc real_rm
  dir=$(new_case wiring-failure rl29)
  add_ship_task "$dir" rl29 claude
  hook="$dir/wt/.claude/settings.local.json"
  mkdir -p "${hook%/*}"
  printf '{}\n' > "$hook"
  real_rm=$(command -v rm)
  make_rm_failure_stub "$dir"
  out=$(FM_REAL_RM="$real_rm" FM_FAKE_RM_FAIL_PATH="$hook" \
    run_control "$dir" rl29 relaunch --note "retry after wiring cleanup"); rc=$?
  expect_code 1 "$rc" "an undeletable prior hook must fail closed"$'\n'"$out"
  assert_contains "$out" "could not retire claude wiring" \
    "the failure should identify prior wiring cleanup"
  [ -e "$hook" ] || fail "the fixture should retain the undeletable prior hook"
  assert_no_grep "Firstmate operational input waiting: read" "$dir/fake/literal" \
    "replacement launch must not be armed after wiring cleanup fails"
  [ "$(journal_field "$dir" rl29 phase)" = failed:launching ] \
    || fail "the transaction should record the partial launch failure"
  [ "$(journal_field "$dir" rl29 rollback)" = prior-record-kept ] \
    || fail "unpublished rollback should retain the live durable record"
  pass "fm-control relaunch: wiring cleanup failure refuses replacement arming"
}

test_turnend_auth_paths_are_owned_by_the_control_adapter() {
  local dir state grok_path kimi_path token_path
  dir=$(fm_test_tmproot fm-control-auth)
  state="$dir/state"
  mkdir -p "$state"
  printf 'fm.111111111111\n' > "$state/x.grok-turnend-token"
  printf 'fm.222222222222\n' > "$state/x.kimi-turnend-token"
  token_path=$(fm_control_harness_turnend_token_path grok "$state" x)
  [ "$token_path" = "$state/x.grok-turnend-token" ] \
    || fail "the grok token path should be computed without reading it"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok fm.111111111111)
  [ "$grok_path" = "$dir/gh/hooks/fm-turn-end.d/fm.111111111111" ] \
    || fail "grok's registry path should resolve under GROK_HOME, got '$grok_path'"
  kimi_path=$(HOME="$dir/kh" fm_control_harness_turnend_auth_path kimi fm.222222222222)
  [ "$kimi_path" = "$dir/kh/.kimi-code/fm-turn-end.d/fm.222222222222" ] \
    || fail "kimi's registry path should resolve under the home store, got '$kimi_path'"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok 'not a token/../..')
  [ -z "$grok_path" ] || fail "a malformed token must resolve to no path, got '$grok_path'"
  pass "fm-control-lib: one owner resolves each harness's turn-end registry entry, and refuses a malformed token"
}

test_secondmate_relaunch_picks_up_the_configured_harness_pin() {
  local dir home out rc
  dir=$(new_case smpin sm3)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'codex some-model high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm3"
  printf '# secondmate brief\n' > "$home/data/sm3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm3"
    echo "endpoint_task_id=sm3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm3.meta"
  printf '%s\n' "fm-sm3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm3 relaunch); rc=$?
  expect_code 0 "$rc" "a configured secondmate harness should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm3 to_harness)" = codex ] \
    || fail "a secondmate relaunch should pick up the configured harness pin, got '$(journal_field "$dir" sm3 to_harness)'"
  [ "$(journal_field "$dir" sm3 to_model)" = some-model ] \
    || fail "the configured model token should come with the pin"
  [ "$(journal_field "$dir" sm3 to_effort)" = high ] \
    || fail "the configured effort token should come with the pin"
  assert_not_contains "$out" "not a verified harness" "codex is a verified harness"
  pass "fm-control relaunch: a secondmate relaunch re-resolves its durable configured harness pin"
}

# The relaunch half of the opt-in scope: a pin file that declares no
# "mate <id>:" line is read exactly as it was before that grammar existed, so a
# second default line and a fourth token must not stop the relaunch. The mate
# still lands on the first line's runtime.
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line() {
  local dir home out rc
  dir=$(new_case smlegacy sml2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml2"
  printf 'codex some-model high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sml2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sml2"
    echo "endpoint_task_id=sml2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml2.meta"
  printf '%s\n' "fm-sml2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml2 relaunch); rc=$?
  expect_code 0 "$rc" "a legacy pin file must not refuse a secondmate relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sml2 to_harness)" = codex ] \
    || fail "the relaunch should take the first line's harness, got '$(journal_field "$dir" sml2 to_harness)'"
  [ "$(journal_field "$dir" sml2 to_model)" = some-model ] \
    || fail "the relaunch should take the first line's model token, got '$(journal_field "$dir" sml2 to_model)'"
  [ "$(journal_field "$dir" sml2 to_effort)" = high ] \
    || fail "the relaunch should take the first line's effort token, got '$(journal_field "$dir" sml2 to_effort)'"
  pass "fm-control relaunch: a legacy secondmate pin file still relaunches the mate onto its first line"
}

test_secondmate_claude_relaunch_keeps_local_settings() {
  local dir home prior settings out rc
  dir=$(new_case smlocal sml)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml"
  printf 'codex\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-local-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin" "$dir/smhome/.claude"
  printf 'sml\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  prior='{"permissions":{"allow":["Bash(echo hi)"]}}'
  printf '%s\n' "$prior" > "$dir/smhome/.claude/settings.local.json"
  printf '%s\n' '{"feedbackDrafts":"on"}' > "$home/state/sml.claude-settings.json"
  printf 'gen=retired\n' > "$dir/smhome/.fm-busy-stop"
  {
    echo "window=fmses:fm-sml"
    echo "endpoint_task_id=sml"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml.meta"
  printf '%s\n' "fm-sml" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml relaunch); rc=$?
  expect_code 0 "$rc" "a claude secondmate relaunch should retire wiring without touching local settings"$'\n'"$out"
  settings="$dir/smhome/.claude/settings.local.json"
  [ "$(cat "$settings")" = "$prior" ] \
    || fail "relaunch rewrote the mate home's settings.local.json"
  [ ! -e "$home/state/sml.claude-settings.json" ] \
    || fail "relaunch left the retired claude settings file in place"
  [ ! -e "$dir/smhome/.fm-busy-stop" ] \
    || fail "relaunch left the retired Stop pointer in the mate home"
  pass "fm-control relaunch: a claude secondmate keeps settings.local.json and retires the state settings file and the Stop pointer"
}

# A relaunched Claude secondmate keeps the supervisor start cuts, and a cut named
# in the mate home's own config/supervisor-claude-keep is back at the next relaunch.
test_secondmate_claude_relaunch_keeps_supervisor_cuts() {
  local dir home out rc
  dir=$(new_case smcuts smc)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smc"
  printf 'claude\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smc/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-cuts-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin" "$dir/smhome/config"
  printf 'smc\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smc"
    echo "endpoint_task_id=smc"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smc.meta"
  printf '%s\n' "fm-smc" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" smc relaunch); rc=$?
  expect_code 0 "$rc" "a claude secondmate relaunch should succeed"$'\n'"$out"
  assert_grep "--disallowedTools 'Agent,Workflow,ScheduleWakeup,ListAgents,ReportFindings,mcp__claude-artifacts,Artifact,ArtifactComments,ArtifactData,ArtifactCheck' --no-chrome --settings " \
    "$dir/fake/literal" "the relaunched Claude secondmate must keep the supervisor start cuts"
  jq -e '.disableClaudeAiConnectors == true' "$home/state/smc.claude-settings.json" >/dev/null \
    || fail "the relaunched Claude secondmate's settings file lost the connector cut"
  printf 'chrome\n' > "$dir/smhome/config/supervisor-claude-keep"
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  out=$(run_control "$dir" smc relaunch); rc=$?
  expect_code 0 "$rc" "a claude secondmate relaunch with a kept cut should succeed"$'\n'"$out"
  assert_grep "ArtifactCheck' --settings " "$dir/fake/literal" \
    "the relaunch should keep the other cuts"
  assert_no_grep "--no-chrome" "$dir/fake/literal" \
    "a cut named in the mate home's keep file must be back at the next relaunch"
  pass "fm-control relaunch: a Claude secondmate keeps the supervisor start cuts and picks up its keep file"
}

# The captain's per-mate override line must win at the relaunch decision, so a
# later change to the default pin cannot migrate a mate that has its own runtime
# ruling onto the default. Synthetic mate ids only - no real home's pin values.
test_secondmate_relaunch_lands_on_the_per_mate_pin() {
  local dir home out rc
  dir=$(new_case smpinmate smp1)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp1"
  printf 'codex default-model high\nmate smp1: claude mate-model xhigh\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp1/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp1"
    echo "endpoint_task_id=smp1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp1.meta"
  printf '%s\n' "fm-smp1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'claude' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp1 relaunch); rc=$?
  expect_code 0 "$rc" "a per-mate pin should relaunch that mate onto its own runtime"$'\n'"$out"
  [ "$(journal_field "$dir" smp1 to_harness)" = claude ] \
    || fail "the mate's own override should win over the default pin, got '$(journal_field "$dir" smp1 to_harness)'"
  [ "$(journal_field "$dir" smp1 to_model)" = mate-model ] \
    || fail "the override's model token should be used, got '$(journal_field "$dir" smp1 to_model)'"
  [ "$(journal_field "$dir" smp1 to_effort)" = xhigh ] \
    || fail "the override's effort token should be used, got '$(journal_field "$dir" smp1 to_effort)'"
  pass "fm-control relaunch: a mate with a per-mate override line lands on that override, not the default pin"
}

# A mate with no override line keeps resolving through the default line, so
# adding the override grammar cannot change any other mate's resolution.
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate() {
  local dir home out rc
  dir=$(new_case smdefault smp2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp2"
  printf 'codex default-model high\nmate some-other-mate: claude opus max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp2"
    echo "endpoint_task_id=smp2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp2.meta"
  printf '%s\n' "fm-smp2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp2 relaunch); rc=$?
  expect_code 0 "$rc" "an unpinned mate should relaunch onto the default pin"$'\n'"$out"
  [ "$(journal_field "$dir" smp2 to_harness)" = codex ] \
    || fail "a mate with no override must take the default harness, got '$(journal_field "$dir" smp2 to_harness)'"
  [ "$(journal_field "$dir" smp2 to_model)" = default-model ] \
    || fail "the default model token should be used, got '$(journal_field "$dir" smp2 to_model)'"
  [ "$(journal_field "$dir" smp2 to_effort)" = high ] \
    || fail "the default effort token should be used, got '$(journal_field "$dir" smp2 to_effort)'"
  pass "fm-control relaunch: a mate with no override line still resolves the default pin"
}

# A pin file this home cannot parse must stop the relaunch, because the
# alternative is launching the mate onto whatever it happened to run last time -
# the silent migration the override grammar exists to prevent.
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop() {
  local dir home out rc
  dir=$(new_case smbadminpin smp3)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp3"
  printf 'codex default-model high\nmate smp3: claude mate-model xhigh\nmate smp3: grok other-model max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp3"
    echo "endpoint_task_id=smp3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp3.meta"
  printf '%s\n' "fm-smp3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" smp3 relaunch); rc=$?
  expect_code 1 "$rc" "an unparseable configured pin must refuse the relaunch"$'\n'"$out"
  assert_contains "$out" "config/secondmate-harness" \
    "the refusal should name the pin file the mate cannot be resolved from"
  assert_contains "$out" "line 3" "the refusal should name the offending line"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused relaunch must not stop or replace the running agent"
  [ "$(meta_field "$dir" smp3 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an unparseable secondmate pin refuses before anything is stopped"
}

test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop() {
  local dir home out rc
  dir=$(new_case invalid-effort sm6)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm6"
  printf 'codex some-model impossible\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sm6/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "an invalid configured effort should be ignored before stop"$'\n'"$out"
  assert_contains "$out" "effort token 'impossible'" \
    "relaunch should surface the same warning as a normal secondmate spawn"
  [ "$(journal_field "$dir" sm6 to_effort)" = default ] \
    || fail "invalid configured effort should normalize to default"
  pass "fm-control relaunch: invalid configured effort is ignored before stop"
}

# muse is a verified adapter, but only for crewmates and scouts: it has no
# primary supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate.
# That refusal alone is not enough here, because the launch owner is reached
# only AFTER the running agent has been stopped - a secondmate would be left
# with no agent at all. The control plane asks the same capability question
# before it touches anything, so the refusal lands while the agent is still up.
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop() {
  local dir home out rc
  dir=$(new_case smkind sm7)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm7"
  printf '# secondmate brief\n' > "$home/data/sm7/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm7\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm7"
    echo "endpoint_task_id=sm7"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm7.meta"
  printf '%s\n' "fm-sm7" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm7 relaunch --harness muse); rc=$?
  expect_code 1 "$rc" "a crewmate-only adapter should refuse a secondmate relaunch"
  assert_contains "$out" "not verified to run a secondmate task" \
    "the refusal should name the kind the adapter cannot run"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the refusal must land before the running agent is stopped"
  [ "$(meta_field "$dir" sm7 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an adapter unverified for this task kind refuses before the agent is stopped"
}

test_explicit_secondmate_harness_ignores_configured_profile_axes() {
  local dir home out rc
  dir=$(new_case smexplicit sm4)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude opus high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm4"
  printf '# secondmate brief\n' > "$home/data/sm4/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm4\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm4"
    echo "endpoint_task_id=sm4"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=opus"
    echo "effort=high"
    echo "home=$dir/smhome"
  } > "$home/state/sm4.meta"
  printf '%s\n' "fm-sm4" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm4 relaunch --harness codex); rc=$?
  expect_code 0 "$rc" "an explicit secondmate harness should relaunch"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 model)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured model"
  [ "$(meta_field "$dir" sm4 effort)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured effort"
  printf 'claude opus high\nmate sm4: claude opus high\nmate sm4: codex other-model max\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore an unreadable configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  # The same explicit profile must succeed whatever the file holds, including a
  # legacy file whose later lines and fourth token the strict rules would have
  # rejected, and a file with no usable line at all.
  printf 'claude opus high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a legacy configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  printf '# only a comment\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a configured pin with no usable line"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  pass "fm-control relaunch: explicit secondmate harness resets unnamed profile axes"
}

test_ship_relaunch_ignores_the_crew_harness_config() {
  local dir out
  dir=$(new_case crewcfg rl20)
  add_ship_task "$dir" rl20 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  out=$(run_control "$dir" rl20 relaunch --note "same worker, same runtime")
  assert_contains "$out" "harness=claude from=claude" \
    "a ship relaunch must keep its recorded harness rather than re-reading crew config"
  [ "$(meta_field "$dir" rl20 harness)" = claude ] \
    || fail "a ship relaunch must not silently move onto the configured crew harness"
  pass "fm-control relaunch: a ship task keeps its recorded harness instead of re-reading crew config"
}

test_spawn_relaunch_without_a_harness_reuses_the_recorded_one() {
  local dir out
  dir=$(new_case spawnharness rl21)
  add_ship_task "$dir" rl21 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl21 --relaunch)
  [ "$(meta_field "$dir" rl21 harness)" = claude ] \
    || fail "fm-spawn --relaunch without --harness must reuse the recorded harness, got '$(meta_field "$dir" rl21 harness)'"
  assert_contains "$out" "spawned rl21 harness=claude" "the launch should report the recorded harness"
  pass "fm-spawn --relaunch: with no explicit harness it reuses the task's recorded one, never the crew default"
}

# A pane shell may still be busy when the next line arrives, and its Return can
# then arrive as Ctrl-J. Where Ctrl-J is bound to something other than submit, a
# second line typed with no gap leaves the first one unsubmitted. So replay what a
# relaunch writes into a real interactive zsh with that binding and a slow prompt,
# with no gap between writes, and require the agent to start. Only the `cd` is
# waited on, as spawn itself waits for the directory to change before continuing.
test_spawn_relaunch_pane_writes_start_the_agent_despite_a_ctrl_j_binding() {
  local dir out rc
  command -v zsh >/dev/null 2>&1 || { echo "skip: zsh not found (typed-ahead launch replay)"; return 0; }
  command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found (typed-ahead launch replay)"; return 0; }
  dir=$(new_case typeahead rl60)
  add_ship_task "$dir" rl60 claude
  printf 'zsh' > "$dir/fake/command"
  : > "$dir/fake/writes"
  out=$(run_spawn "$dir" rl60 --relaunch); rc=$?
  expect_code 0 "$rc" "relaunch into the idle pane should succeed"$'\n'"$out"

  mkdir -p "$dir/standin" "$dir/zdot" "$dir/replay-home"
  printf '#!/bin/sh\n: > "%s"\n' "$dir/agent-started" > "$dir/standin/claude"
  chmod +x "$dir/standin/claude"
  cat > "$dir/zdot/.zshrc" <<EOF
PATH='$dir/standin':\$PATH
precmd() { sleep 0.4 }
bindkey '^j' down-line-or-search
EOF
  cat > "$dir/replay.py" <<'PY'
import os, pty, select, signal, sys, time

writes, zdot, home, marker = sys.argv[1:]
shown = b''

def drain(fd, seconds, until=None):
    global shown
    end = time.time() + seconds
    while time.time() < end and not (until and os.path.exists(until)):
        if select.select([fd], [], [], 0.01)[0]:
            try:
                shown += os.read(fd, 4096)
            except OSError:
                return

records = open(writes).read().splitlines()
pid, fd = pty.fork()
if pid == 0:
    os.execvpe('zsh', ['zsh', '-d', '-i'], {
        'ZDOTDIR': zdot, 'HOME': home, 'PATH': os.environ['PATH'], 'TERM': 'xterm-256color'})
drain(fd, 2.0)
for record in records:
    kind, text = record.split('\t', 1)
    if kind == 'key':
        assert text == 'Enter', 'unexpected key: ' + text
        text = ''
    os.write(fd, (text + ('' if kind == 'literal' else '\r')).encode())
    if text.startswith('cd '):
        drain(fd, 2.0)
drain(fd, 20.0, until=marker)
os.kill(pid, signal.SIGKILL)
os.waitpid(pid, 0)
if not os.path.exists(marker):
    sys.stdout.write(shown.decode(errors='replace')[-2000:])
    sys.exit(1)
PY
  out=$(python3 -I "$dir/replay.py" "$dir/fake/writes" "$dir/zdot" "$dir/replay-home" \
    "$dir/agent-started" 2>&1); rc=$?
  expect_code 0 "$rc" "the relaunch's pane writes must start the agent in a shell that binds Ctrl-J away from submit"$'\n'"$(cat "$dir/fake/writes")"$'\n'"$out"
  pass "fm-spawn --relaunch: its pane writes start the agent with no gap, even where Ctrl-J does not submit"
}

# A promoted scout records kind=ship and a custom ship branch in its meta, but
# its brief is the scout scaffold: it never gained a Ship branch line, and a
# relaunch cannot regenerate the brief (--branch-prefix is refused there). The
# recorded branch is authoritative, so the relaunch must proceed on it.
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch() {
  local dir out
  dir=$(new_case promotebranch rl42)
  add_ship_task "$dir" rl42 claude
  printf 'branch=fix/rl42\n' >> "$dir/home/state/rl42.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl42 --relaunch)
  assert_contains "$out" "spawned rl42" "the relaunch should complete on the recorded branch"
  assert_contains "$out" "records no ship branch" "the brief gap should be reported, not silent"
  assert_contains "$out" "recorded branch fix/rl42" "the relaunch should name the branch it adopted"
  [ "$(meta_field "$dir" rl42 branch)" = "fix/rl42" ] \
    || fail "the recorded branch must survive the relaunch"
  pass "fm-spawn --relaunch: a promoted scout with a recorded custom branch relaunches on it instead of being refused"
}

test_promoted_scout_relaunch_receives_the_current_delivery_contract() {
  local dir home id brief launch out mode rule
  for mode in no-mistakes direct-PR local-only; do
    id="rl-promoted-${mode}"
    dir=$(new_case "promoted-scout-$mode" "$id")
    home="$dir/home"
    fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
    FM_HOME="$home" "$BRIEF" "$id" firstmate --scout >/dev/null \
      || fail "$mode: could not scaffold the scout brief"
    brief="$home/data/$id/brief.md"
    sed 's/{TASK}/Fix the promotion relaunch contract./; s/{FIRSTMATE_SPEC}/Preserve the current delivery mode./' \
      "$brief" > "$brief.filled"
    mv "$brief.filled" "$brief"
    {
      echo "window=fmses:fm-$id"
      echo "endpoint_task_id=$id"
      echo "worktree=$dir/wt"
      echo "project=$dir/proj"
      echo "harness=claude"
      echo "kind=scout"
      echo "tasktmp=/tmp/fm-$id"
      echo "model=default"
      echo "effort=default"
    } > "$home/state/$id.meta"
    printf '%s\n' "fm-$id" > "$dir/fake/windows"
    printf '%s' "$dir/wt" > "$dir/fake/cwd"

    out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      "$PROMOTE" "$id" --mode "$mode" --yolo off 2>&1) \
      || fail "$mode: scout promotion should succeed: $out"
    assert_grep 'This is a SCOUT task' "$brief" \
      "$mode: the reproduction fixture lost the original scout delivery text"
    assert_grep 'Never push to any remote and never open a PR' "$brief" \
      "$mode: the reproduction fixture lost the stale scout prohibition"

    printf 'zsh' > "$dir/fake/command"
    out=$(run_spawn "$dir" "$id" --relaunch) \
      || fail "$mode: promoted scout relaunch should succeed: $out"
    launch="$home/data/$id/launch-brief.md"
    assert_grep "This task is now kind=ship with mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the promoted task identity"
    assert_grep 'Any earlier "Never push" or scout-only delivery language in this file is superseded' "$launch" \
      "$mode: the replacement launch left the stale scout prohibition readable at face value"
    case "$mode" in
      direct-PR)
        rule="1. Never push to the default branch (push only your \`fm/$id\` branch). Never merge a PR." ;;
      local-only)
        rule="1. Never push to any remote and never open a PR. Work only on your \`fm/$id\` branch; firstmate handles the merge into local \`main\`." ;;
      *)
        rule='1. Never push to the default branch. Never merge a PR.' ;;
    esac
    assert_grep "$rule" "$launch" \
      "$mode: the replacement launch did not receive the current ship push and merge safety rule"
    assert_grep "git checkout -b fm/$id" "$launch" \
      "$mode: the replacement launch did not receive its promoted branch name"
    assert_grep 'Inventory this worktree' "$launch" \
      "$mode: the replacement launch did not receive the scratch-state inventory step"
    assert_grep 'Carry over only the intended fix changes' "$launch" \
      "$mode: the replacement launch did not receive the carry-over boundary"
    assert_grep "Delivery contract: mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the actual ship delivery mode"
  done
  pass "fm-promote/fm-spawn --relaunch: the current ship contract supersedes stale scout delivery text"
}

# fm-spawn arms per-task wiring on harness PREFIXES, because a task launched
# from a raw command records that command's basename rather than the exact
# adapter name. Retirement must resolve the same way, or a task recorded as
# `grok-2` would have its turn-end token and hook pointer armed and never
# retired - leaving a registry entry that outlives the agent that owned it.
test_prefixed_prior_harness_wiring_is_still_retired() {
  local dir auth
  dir=$(new_case prefixwiring rl30)
  add_ship_task "$dir" rl30 grok-2
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl30.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl30.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl30 --relaunch --harness claude >/dev/null
  [ ! -e "$auth" ] \
    || fail "a prefixed prior harness must still have its turn-end registry entry revoked"
  [ ! -e "$dir/home/state/rl30.grok-turnend-token" ] \
    || fail "a prefixed prior harness must still have its private token retired"
  [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "a prefixed prior harness must still have its worktree hook pointer removed"
  pass "fm-spawn --relaunch: wiring armed under a prefixed harness name is still retired"
}

# muse installs no hook; its busy source is its own session event log, bound to
# the pane by two firstmate-owned sidecars. Relaunching AWAY from muse must
# retire that binding, or a retired incarnation's session pin outlives the agent
# that produced it.
test_muse_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case musewiring rl31)
  add_ship_task "$dir" rl31 muse
  printf 'sessions_root=/nonexistent\nworkspace_root=%s\nbinding_id=1.2.3\n' "$dir/wt" \
    > "$dir/home/state/rl31.muse-session"
  printf '/nonexistent/session.jsonl\n' > "$dir/home/state/rl31.muse-session-current"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl31 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl31.muse-session" ] \
    || fail "the retired muse incarnation's session binding must not outlive it"
  [ ! -e "$dir/home/state/rl31.muse-session-current" ] \
    || fail "the retired muse incarnation's resolved session pin must not outlive it"
  pass "fm-spawn --relaunch: switching away from muse retires its session binding"
}

test_cursor_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case cursorwiring rl35)
  add_ship_task "$dir" rl35 cursor
  printf 'workspace=%s\nprior_conversation=old-conversation\n' "$dir/wt" \
    > "$dir/home/state/rl35.cursor-session"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl35 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl35.cursor-session" ] \
    || fail "the retired cursor incarnation's session binding must not outlive it"
  pass "fm-spawn --relaunch: switching away from cursor retires its session binding"
}

# --- 3 and 4. refusals before the agent is touched ---------------------------

test_missing_worktree_refuses_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nowt rl10)
  add_ship_task "$dir" rl10 claude
  rm -rf "$dir/wt"
  out=$(run_control "$dir" rl10 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a missing worktree should refuse"
  assert_contains "$out" "recorded worktree" "the refusal should name the missing local copy"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  pass "fm-control relaunch: an unaccountable local copy refuses before the agent is touched"
}

# A restart must never put a worker back in a primary home or a
# repository's primary checkout; the recorded worktree is the only launch cwd.
test_relaunch_refuses_a_recorded_worktree_that_is_the_primary_home() {
  local dir out rc
  dir=$(new_case homewt rl11)
  add_ship_task "$dir" rl11 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/home#" "$dir/home/state/rl11.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl11 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "a worktree that is the primary home should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary home"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: a recorded worktree that is the primary home refuses"
}

test_relaunch_refuses_a_recorded_worktree_that_is_the_project_primary_checkout() {
  local dir out rc
  dir=$(new_case projwt rl12)
  add_ship_task "$dir" rl12 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl12.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl12 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "a worktree that is the project primary checkout should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: a recorded worktree that is the project primary checkout refuses"
}

# Inherited Git location overrides must not disguise the primary checkout:
# a linked worktree's GIT_DIR plus the primary checkout as GIT_WORK_TREE would
# make the git-dir and common-dir probes disagree.
test_relaunch_refuses_the_primary_checkout_under_inherited_git_overrides() {
  local dir out rc linked_gd
  dir=$(new_case projwtenv rl13)
  add_ship_task "$dir" rl13 claude
  linked_gd=$(git -C "$dir/wt" rev-parse --absolute-git-dir)
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl13.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(GIT_DIR="$linked_gd" GIT_WORK_TREE="$dir/proj" run_spawn "$dir" rl13 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "the primary checkout should refuse even under inherited GIT_DIR/GIT_WORK_TREE"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: inherited Git overrides do not hide the project primary checkout"
}

test_missing_instructions_refuse_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nobrief rl11)
  add_ship_task "$dir" rl11 claude
  rm -f "$dir/home/data/rl11/brief.md"
  out=$(run_control "$dir" rl11 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "missing instructions should refuse"
  assert_contains "$out" "no instructions" "the refusal should name the missing instructions"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a worker with nothing to work from is never launched"
}

test_checkpoint_refusal_leaves_the_record_byte_identical() {
  local dir before after
  dir=$(new_case bytes rl12)
  add_ship_task "$dir" rl12 claude
  before=$(cat "$dir/home/state/rl12.meta")
  rm -rf "$dir/wt/.git"
  run_control "$dir" rl12 relaunch --note "x" >/dev/null 2>&1
  after=$(cat "$dir/home/state/rl12.meta")
  [ "$before" = "$after" ] || fail "a refused relaunch must leave the durable record byte-identical"
  pass "fm-control relaunch: a refusal before the agent is stopped leaves the durable record untouched"
}

test_checkpoint_refuses_uninspectable_head_and_status() {
  local dir out rc real_git
  real_git=$(command -v git)

  dir=$(new_case badhead rl22)
  add_ship_task "$dir" rl22 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=head \
    run_control "$dir" rl22 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable HEAD should refuse"
  assert_contains "$out" "HEAD cannot be inspected" "the refusal should name the failed HEAD proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "HEAD inspection failure must not stop the agent"

  dir=$(new_case badstatus rl23)
  add_ship_task "$dir" rl23 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=status \
    run_control "$dir" rl23 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable worktree status should refuse"
  assert_contains "$out" "status cannot be inspected" "the refusal should name the failed dirty-state proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "status inspection failure must not stop the agent"
  pass "fm-control relaunch: checkpoint inspection failures refuse before stopping"
}

# --- 5. failure after the agent is stopped -----------------------------------

test_launch_failure_keeps_the_prior_record_and_reports_it() {
  local dir out rc before
  dir=$(new_case rollback rl13)
  add_ship_task "$dir" rl13 claude
  before=$(cat "$dir/home/state/rl13.meta")
  # The endpoint's shell is not in the recorded worktree, so the launch owner
  # refuses AFTER the previous agent has already been stopped.
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_control "$dir" rl13 relaunch --harness codex --note "carry this forward"); rc=$?
  expect_code 1 "$rc" "a failed launch should fail closed"$'\n'"$out"
  assert_contains "$out" "no agent is running" "the failure should say no agent is running"
  assert_contains "$out" "$dir/wt" "the failure should say where the work is preserved"
  [ "$(cat "$dir/home/state/rl13.meta")" = "$before" ] \
    || fail "a failed launch must keep the prior durable record"
  [ "$(journal_field "$dir" rl13 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed phase, got '$(journal_field "$dir" rl13 phase)'"
  [ "$(journal_field "$dir" rl13 rollback)" = "prior-record-kept" ] \
    || fail "the journal should record what the rollback did"
  assert_grep "carry this forward" "$dir/home/data/rl13/progress-note.md" \
    "the progress note must survive so a later recovery still has it"
  pass "fm-control relaunch: a launch failure after the stop keeps the prior record and reports the real state"
}

test_prepublication_failure_keeps_concurrent_durable_metadata() {
  local dir control_pid link_out rc i=0
  dir=$(new_case rollback-race rl30)
  add_ship_task "$dir" rl30 claude
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  FM_FAKE_CWD_RACE_READY="$dir/cwd-race-ready" \
    run_control "$dir" rl30 relaunch --harness codex --note "preserve concurrent metadata" \
      > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$dir/cwd-race-ready" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$dir/cwd-race-ready" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach its pre-publication endpoint check"
  }
  link_out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    "$X_LINK" rl30 request-30 --carry-count 2 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 2>&1); rc=$?
  expect_code 0 "$rc" "concurrent durable metadata publication should succeed"$'\n'"$link_out"
  wait "$control_pid"; rc=$?
  expect_code 1 "$rc" "the staged pre-publication launch failure should fail closed"
  [ "$(meta_field "$dir" rl30 x_request)" = request-30 ] \
    || fail "rollback erased the concurrent X request"
  [ "$(meta_field "$dir" rl30 x_followups)" = 2 ] \
    || fail "rollback erased the concurrent follow-up count"
  [ "$(journal_field "$dir" rl30 rollback)" = prior-record-kept ] \
    || fail "pre-publication rollback should leave the live record untouched"
  pass "fm-control relaunch: unpublished rollback keeps concurrent durable metadata"
}

test_post_publication_launch_failure_keeps_the_new_record() {
  local dir out rc
  dir=$(new_case published rl24)
  add_ship_task "$dir" rl24 claude
  printf 'codex' > "$dir/fake/becomes"
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl24 relaunch --harness codex --note "keep the published record"); rc=$?
  expect_code 1 "$rc" "a post-publication launch failure should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl24 harness)" = codex ] \
    || fail "a published replacement record must not be rewritten to the prior harness"
  [ -n "$(meta_field "$dir" rl24 control_relaunch_tx)" ] \
    || fail "the published replacement record should identify its relaunch transaction"
  [ "$(journal_field "$dir" rl24 rollback)" = none-new-record-kept ] \
    || fail "the journal should record that the published replacement record was kept"
  pass "fm-control relaunch: post-publication failure keeps the new durable record"
}

test_stop_transport_failure_reconciles_a_dead_agent() {
  local dir out rc
  dir=$(new_case stopfail rl25)
  add_ship_task "$dir" rl25 claude
  out=$(FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP=1 \
    run_control "$dir" rl25 relaunch --note "preserve this after stop"); rc=$?
  expect_code 1 "$rc" "a stop transport failure should fail closed"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the fixture should stop the old agent before reporting transport failure"
  [ "$(journal_field "$dir" rl25 phase)" = failed:stopping ] \
    || fail "the journal should retain the pre-stop phase on a partial stop"
  [ "$(journal_field "$dir" rl25 rollback)" = prior-record-kept-agent-dead ] \
    || fail "rollback should reconcile the observed dead agent"
  assert_contains "$out" "no agent is running" "the failure should report the reconciled dead state"
  assert_grep "preserve this after stop" "$dir/home/data/rl25/progress-note.md" \
    "the progress note should survive once the old agent has stopped"
  pass "fm-control relaunch: partial stop reconciles actual agent state"
}

test_complete_journal_failure_rolls_back_from_durable_phase() {
  local dir out rc real_mv
  dir=$(new_case completejournal rl27)
  add_ship_task "$dir" rl27 claude
  printf 'codex' > "$dir/fake/becomes"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL=1 \
    run_control "$dir" rl27 relaunch --harness codex --note "keep durable phase honest"); rc=$?
  expect_code 1 "$rc" "a failed complete journal replacement should fail closed"$'\n'"$out"
  [ "$(journal_field "$dir" rl27 phase)" = failed:launching ] \
    || fail "rollback should start from the last durable launching phase"
  [ "$(journal_field "$dir" rl27 rollback)" = none-new-agent-confirmed ] \
    || fail "rollback should retain the confirmed-running replacement"
  [ "$(meta_field "$dir" rl27 harness)" = codex ] \
    || fail "journal failure must not rewrite the published replacement record"
  assert_contains "$out" "replacement is running" \
    "journal failure should report the confirmed-running replacement"
  assert_not_contains "$out" "no running agent could be confirmed" \
    "journal failure should not contradict the confirmed agent state"
  pass "fm-control relaunch: failed journal replacement preserves durable phase"
}

test_prepublication_abort_retires_replacement_wiring_and_busy_state() {
  local dir out rc real_mv meta
  dir=$(new_case prepublishcleanup rl28)
  add_ship_task "$dir" rl28 claude
  meta="$dir/home/state/rl28.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl28 relaunch --note "clean partial replacement state"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl28 harness)" = claude ] \
    || fail "a failed publication should retain the prior durable record"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "an aborted replacement should remove its harness wiring"
  [ ! -e "$dir/home/state/rl28.busy-gen" ] \
    || fail "an aborted replacement should retire its busy generation"
  [ ! -e "$dir/home/state/rl28.busy-state" ] \
    || fail "an aborted replacement should remove its seeded busy record"
  [ "$(journal_field "$dir" rl28 rollback)" = prior-record-kept ] \
    || fail "the journal should record the unpublished replacement rollback"
  pass "fm-spawn relaunch: prepublication abort removes replacement state"
}

test_journal_records_the_checkpoint_it_proved() {
  local dir head
  dir=$(new_case journal rl14)
  add_ship_task "$dir" rl14 claude
  printf 'scratch\n' > "$dir/wt/uncommitted.txt"
  head=$(git -C "$dir/wt" rev-parse HEAD)
  run_control "$dir" rl14 relaunch --note "keeping the scratch file" >/dev/null
  [ "$(journal_field "$dir" rl14 worktree_head)" = "$head" ] \
    || fail "the checkpoint should record the head it preserved"
  [ "$(journal_field "$dir" rl14 worktree_dirty)" = yes ] \
    || fail "the checkpoint should record that uncommitted work was present"
  [ -f "$dir/wt/uncommitted.txt" ] || fail "uncommitted work must survive a relaunch"
  pass "fm-control relaunch: the checkpoint records the exact unlanded work it preserved"
}

# --- secondmate child-work safety -------------------------------------------

test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter() {
  local dir home out rc
  dir=$(new_case sm sm1)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  {
    echo "window=fmses:fm-sm1"
    echo "endpoint_task_id=sm1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm1.meta"
  printf '%s\n' "fm-sm1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  # No --note: a secondmate reconciles its own home's records at startup, so
  # the note is optional there.
  out=$(run_control "$dir" sm1 relaunch); rc=$?
  expect_code 0 "$rc" "a checkpointed secondmate should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm1 children)" = 2 ] \
    || fail "the checkpoint must account for the secondmate's child work, got '$(journal_field "$dir" sm1 children)'"
  assert_not_contains "$out" "requires --note" "a secondmate relaunch must not demand a progress note"
  [ "$(cat "$dir/smhome/data/charter.md")" = "# charter" ] \
    || fail "a secondmate's standing charter must never be rewritten by a relaunch"
  assert_present "$dir/smhome/state/c1.meta" "child records must survive the relaunch"
  assert_present "$dir/smhome/state/c2.meta" "child records must survive the relaunch"
  pass "fm-control relaunch: a secondmate's child work is accounted for and its charter is left alone"
}

test_secondmate_relaunch_refuses_an_unmarked_home() {
  local dir home out rc
  dir=$(new_case smbad sm2)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state"
  printf 'someone-else\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm2"
    echo "endpoint_task_id=sm2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
  } > "$home/state/sm2.meta"
  printf '%s\n' "fm-sm2" > "$dir/fake/windows"
  out=$(run_control "$dir" sm2 relaunch); rc=$?
  expect_code 1 "$rc" "a home marked for another secondmate should refuse"
  assert_contains "$out" "not marked as its own seeded secondmate home" \
    "the refusal should name the identity mismatch"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a secondmate home that is not this secondmate's is refused"
}

test_secondmate_checkpoint_refuses_unreadable_child_state() {
  local dir home out rc
  dir=$(new_case smchildren sm5)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state/bad.meta"
  printf 'sm5\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm5"
    echo "endpoint_task_id=sm5"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "home=$dir/smhome"
  } > "$home/state/sm5.meta"
  printf '%s\n' "fm-sm5" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "a non-readable child record should refuse"
  assert_contains "$out" "not a readable regular file" "the refusal should name the unreadable child record"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child record failure must not stop the secondmate"
  pass "fm-control relaunch: unreadable child records fail checkpoint"
  if [ "$(id -u)" = 0 ]; then
    pass "fm-control relaunch: unlistable state check skipped as root (mode 000 does not restrict root)"
    return 0
  fi
  rmdir "$dir/smhome/state/bad.meta"
  printf 'window=x:c1\n' > "$dir/smhome/state/c1.meta"
  chmod 000 "$dir/smhome/state"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  chmod 755 "$dir/smhome/state"
  expect_code 1 "$rc" "an unlistable state directory should refuse"
  assert_contains "$out" "no readable state directory" \
    "the refusal should name the unlistable home state directory"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "unlistable child state must not stop the secondmate"
  pass "fm-control relaunch: unlistable state fails checkpoint"
}

test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk() {
  local dir home out rc real_find
  dir=$(new_case smfindrace sm6)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  : > "$dir/smhome/state/.hash-0"
  : > "$dir/smhome/state/.count-0"
  : > "$dir/smhome/state/.last-0"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  real_find=$(command -v find)
  cat > "$dir/fakebin/find" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "$dir/smhome/state" ]; then
    echo "find: \$arg/.hash-0: No such file or directory" >&2
    exit 1
  fi
done
exec "$real_find" "\$@"
SH
  chmod +x "$dir/fakebin/find"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "a vanished watcher scratch file must not refuse relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched sm6" "readable child metas must still allow the replacement launch"
  [ "$(journal_field "$dir" sm6 children)" = 2 ] \
    || fail "readable child metas must still be counted, got '$(journal_field "$dir" sm6 children)'"
  pass "fm-control relaunch: a vanished watcher scratch file does not fail the child-record checkpoint"
}

test_concurrent_relaunch_is_refused() {
  local dir out rc lock holder i
  dir=$(new_case lock rl19)
  add_ship_task "$dir" rl19 claude
  lock="$dir/home/state/.control-rl19.lock"
  # A live holder of this task's control lock, taken through the same lock
  # library fm-control uses.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  i=0
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || { kill "$holder" 2>/dev/null; fail "could not stage a held control lock"; }
  printf 'held\n' > "$dir/home/state/rl19.composer-dialog"
  out=$(run_control "$dir" rl19 relaunch --note "concurrent"); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "a second concurrent control action should refuse"
  assert_contains "$out" "another lifecycle action is already running" \
    "the refusal should name the concurrent action"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused concurrent relaunch must not stop the agent"
  [ "$(cat "$dir/home/state/rl19.composer-dialog" 2>/dev/null)" = held ] \
    || fail "a refused concurrent relaunch must not remove the lock holder's dialog file"
  pass "fm-control relaunch: two control actions on one task serialize instead of interleaving"
}

# shellcheck disable=SC2031
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock() {
  local dir out rc lock holder i=0
  dir=$(new_case spawnlock rl26)
  add_ship_task "$dir" rl26 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.control-rl26.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the lifecycle lock"
  out=$(run_spawn "$dir" rl26 --relaunch --harness claude); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "direct relaunch spawn should refuse a held lifecycle lock"
  assert_contains "$out" "another lifecycle action is already running" \
    "direct relaunch spawn should name lifecycle contention"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "contended direct relaunch spawn must deliver no launch bytes"
  pass "fm-spawn relaunch: direct entry participates in lifecycle serialization"
}

# shellcheck disable=SC2031
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution() {
  local dir out rc lock holder i=0
  dir=$(new_case promotelock rl29)
  add_ship_task "$dir" rl29 claude
  lock="$dir/home/state/.control-rl29.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the promotion lifecycle lock"
  out=$(FM_HOME="$dir/home" "$PROMOTE" rl29 --mode direct-PR --yolo on 2>&1); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "promotion should refuse a concurrent lifecycle action"
  assert_contains "$out" "another lifecycle action is already running" \
    "promotion should lock before interpreting the task metadata"
  [ "$(meta_field "$dir" rl29 kind)" = ship ] \
    || fail "a contended promotion must leave task metadata unchanged"
  pass "fm-promote: promotion participates in lifecycle serialization"
}

# --- 6. fm-spawn --relaunch's own refusals -----------------------------------

test_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case live rl15)
  add_ship_task "$dir" rl15 claude
  out=$(run_spawn "$dir" rl15 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a live endpoint should refuse"
  assert_contains "$out" "positively agent-free endpoint" "the refusal should demand an agent-free endpoint"
  assert_contains "$out" "fm-control.sh rl15 exit" "the refusal should point at the way to stop it"
  pass "fm-spawn --relaunch: refuses to launch a second agent into a live endpoint"
}

test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection() {
  local dir meta target out rc
  dir=$(new_case symlink-meta rl37)
  add_ship_task "$dir" rl37 claude
  meta="$dir/home/state/rl37.meta"
  target="$dir/foreign-task-record"
  mv "$meta" "$target"
  ln -s "$target" "$meta"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
: > "$dir/relaunch-endpoint-inspected"
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl37 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching from symlinked metadata should refuse"
  assert_contains "$out" "task record resolves outside its authorized directory" \
    "relaunch did not identify the unsafe task record"
  [ -L "$meta" ] || fail "relaunch replaced or removed the symlinked record"
  assert_present "$target" "relaunch removed the foreign record target"
  assert_absent "$dir/relaunch-endpoint-inspected" \
    "relaunch inspected or acted on an endpoint from unsafe metadata"
  pass "fm-spawn --relaunch: symlinked records refuse before inspection"
}

test_spawn_relaunch_keeps_its_early_meta_lock_continuous() {
  local dir lock out rc
  dir=$(new_case continuous-meta-lock rl38)
  add_ship_task "$dir" rl38 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.meta-rl38.lock"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ -d "$lock" ]; then
  if [ ! -e "$dir/lock-observation-started" ]; then
    : > "$dir/lock-observation-started"
    : > "$lock/continuity-sentinel"
  elif [ ! -e "$lock/continuity-sentinel" ]; then
    : > "$dir/meta-lock-was-recreated"
  fi
fi
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl38 --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "relaunch with one continuous meta lock should succeed"$'\n'"$out"
  assert_present "$dir/lock-observation-started" \
    "test did not observe the relaunch-held meta lock"
  assert_absent "$dir/meta-lock-was-recreated" \
    "relaunch released or recreated its already-held meta lock"
  pass "fm-spawn --relaunch: keeps its early meta lock continuous"
}

test_spawn_relaunch_refuses_a_pending_authoritative_close() {
  local dir meta marker out rc
  dir=$(new_case pending-close rl36)
  add_ship_task "$dir" rl36 claude
  meta="$dir/home/state/rl36.meta"
  printf 'spawn_gen=spawn-pending\n' >> "$meta"
  cp "$meta" "$dir/meta.before"
  mkdir -p "$dir/wt/.claude"
  printf 'prior wiring\n' > "$dir/wt/.claude/settings.local.json"
  marker="$dir/home/state/rl36.backlog-close"
  printf 'id=rl36\ndata=%s\nspawn_gen=spawn-pending\narg=--note\narg=local%%20main\n' \
    "$dir/home/data" > "$marker"
  printf 'zsh' > "$dir/fake/command"

  out=$(run_spawn "$dir" rl36 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching over a pending close should refuse"
  assert_contains "$out" "pending authoritative backlog close" \
    "the refusal should identify the close that still owns the task"
  cmp -s "$dir/meta.before" "$meta" \
    || fail "pending-close refusal replaced the task incarnation"
  assert_grep 'prior wiring' "$dir/wt/.claude/settings.local.json" \
    "pending-close refusal cleared the prior worker wiring"
  assert_present "$marker" "pending-close refusal discarded the authoritative close"
  pass "fm-spawn --relaunch: pending closes refuse before replacement begins"
}

test_spawn_relaunch_refuses_contradicting_flags() {
  local dir out rc
  dir=$(new_case flags rl16)
  add_ship_task "$dir" rl16 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl16 --relaunch --backend herdr); rc=$?
  expect_code 1 "$rc" "--backend should be refused alongside --relaunch"
  assert_contains "$out" "recorded backend" "the refusal should name the recorded backend rule"
  out=$(run_spawn "$dir" rl16 --relaunch --scout); rc=$?
  expect_code 1 "$rc" "--scout should be refused alongside --relaunch"
  assert_contains "$out" "recorded kind" "the refusal should name the recorded kind rule"
  out=$(run_spawn "$dir" rl16 "$dir/proj" --relaunch); rc=$?
  expect_code 1 "$rc" "a project positional should be refused alongside --relaunch"
  assert_contains "$out" "takes the task id only" "the refusal should name the positional rule"
  pass "fm-spawn --relaunch: every identity axis comes from the record, and a contradicting flag refuses"
}

test_spawn_relaunch_refuses_an_unrecorded_task() {
  local dir out rc
  dir=$(new_case norecord rl17)
  add_ship_task "$dir" rl17 claude
  out=$(run_spawn "$dir" nosuchtask --relaunch); rc=$?
  expect_code 1 "$rc" "an unrecorded task should refuse"
  assert_contains "$out" "needs an existing task record" "the refusal should name the missing record"
  pass "fm-spawn --relaunch: an unrecorded task is refused"
}

test_spawn_relaunch_refuses_a_pane_outside_the_worktree() {
  local dir out rc
  dir=$(new_case wrongcwd rl18)
  add_ship_task "$dir" rl18 claude
  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_spawn "$dir" rl18 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a pane outside the worktree should refuse"
  assert_contains "$out" "not its recorded worktree" "the refusal should name the wrong location"
  [ ! -s "$dir/fake/keys" ] || fail "a refused tmux relaunch must send nothing to the pane"
  pass "fm-spawn --relaunch: refuses to start a replacement outside the copy holding its work"
}

# --- 7. reclaiming a task whose endpoint is gone ----------------------------
#
# Before this, `missing` was a terminal state: fm-spawn --relaunch accepted only
# `dead` and told the caller to stop the agent first, while fm-control exit
# refused `missing` outright and told the caller to reconcile the task first -
# and there is no reconcile verb. Each command named the other as its
# prerequisite, so a task whose pane or workspace was destroyed could not be
# reclaimed by anything, and any no-mistakes approval it was parked on had no
# seat left to answer it.

# strand_endpoint <case-dir> <id>: make a tmux endpoint read `missing` the way
# a destroyed window does - a successful session inventory that omits the exact
# window.
strand_endpoint() {  # <case-dir> <id>
  : > "$1/fake/windows"
}

# Every tmux `missing` refuses on BOTH verbs, whatever produced it. tmux is the
# one verified backend whose absence cannot be proven from a task record: the
# record carries no socket identity for the endpoint, and any inventory
# describes only the server this process happens to address. So a window that
# is merely on a server this seat cannot reach is indistinguishable from one
# that was destroyed, and neither verb will guess.
assert_tmux_missing_refuses() {  # <case-dir> <id> <what-was-staged>
  local dir=$1 id=$2 what=$3 out rc brief_before

  out=$(run_spawn "$dir" "$id" --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunch must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_absent "$dir/fake/created-windows" "a refused relaunch must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused relaunch must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must send nothing into any pane ($what)"

  brief_before=$(cat "$dir/home/data/$id/brief.md")
  out=$(run_control "$dir" "$id" exit); rc=$?
  expect_code 1 "$rc" "exit must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_not_contains "$out" "endpoint-gone" \
    "exit must not report a stop it cannot see ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused exit must send nothing into any pane ($what)"

  out=$(run_control "$dir" "$id" relaunch --note "this note must never reach a live agent"); rc=$?
  expect_code 1 "$rc" "the relaunch transaction must fail closed ($what)"$'\n'"$out"
  [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] \
    || fail "a refused relaunch edited instructions an agent that may still be running is reading ($what)"
  assert_absent "$dir/home/data/$id/progress-note.md" \
    "a refused relaunch left its note where a launch of the running agent's task would render it ($what)"
  assert_absent "$dir/fake/created-windows" "a refused transaction must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused transaction must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused transaction must launch nothing ($what)"
}

test_tmux_refuses_a_window_missing_from_its_session() {
  local dir
  dir=$(new_case tmux-gone rl60)
  add_ship_task "$dir" rl60 claude
  strand_endpoint "$dir" rl60
  assert_tmux_missing_refuses "$dir" rl60 "window absent from a readable session inventory"
  pass "tmux: a window absent from its session refuses both verbs rather than being assumed gone"
}

test_tmux_refuses_a_session_that_cannot_be_found() {
  local dir
  dir=$(new_case tmux-nosession rl61)
  add_ship_task "$dir" rl61 claude
  # Real tmux's answer to a renamed session, and to a different
  # TMUX_TMPDIR/socket: definitive about the SESSION, silent about whether the
  # window and its agent survived elsewhere.
  : > "$dir/fake/session-missing"
  assert_tmux_missing_refuses "$dir" rl61 "recorded session not found"
  pass "tmux: an unfindable session refuses both verbs, so a live agent is never duplicated"
}

test_tmux_refuses_when_the_server_is_gone() {
  local dir
  dir=$(new_case tmux-noserver rl62)
  add_ship_task "$dir" rl62 claude
  # No server on the socket this process addresses. Another server may still be
  # running the task's window, and the record cannot say which socket is its.
  : > "$dir/fake/server-dead"
  assert_tmux_missing_refuses "$dir" rl62 "no tmux server on this socket"
  pass "tmux: a dead server on this socket refuses both verbs rather than proving absence"
}

test_reclaim_refuses_an_unreadable_endpoint() {
  local dir out rc
  dir=$(new_case gone-unreadable rl63)
  add_ship_task "$dir" rl63 claude
  # The inventory itself fails non-definitively. That is not evidence of
  # absence, and reading it as one is exactly how two agents end up in one
  # endpoint.
  : > "$dir/fake/inventory-broken"

  out=$(run_spawn "$dir" rl63 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "an unreadable endpoint must still refuse"
  assert_contains "$out" "positively agent-free endpoint" \
    "only a POSITIVELY proven agent-free endpoint may be relaunched into"
  assert_absent "$dir/fake/created-windows" \
    "a refused relaunch must not create an endpoint"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must launch nothing"
  pass "reclaim: an unclassifiable endpoint is still refused, so two agents cannot share one"
}

# --- herdr: a stopped server is not a destroyed endpoint --------------------
#
# Stopping and restarting a named Herdr server preserves workspace, tab, pane
# and label ids; only the harness processes and their registrations die
# (docs/herdr-backend.md "Restart and liveness behavior"). The recovery-grade
# classifier still reads a stopped server as `missing`, so a reclaim that
# believed that verdict would abandon a pane that was about to come back and
# open a second tab beside it.
#
# Canned/stateful fake only - never a real herdr session.
make_herdr_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  # The herdr server-ensure poll must actually wait between reads, so this case
  # keeps the real sleep rather than the tmux cases' instant stub.
  rm -f "$fb/sleep"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
printf '%s\n' "$*" >> "$D/herdr-log"
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  if [ -f "$D/herdr-stopped" ]; then
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":false}}\n'
  else
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":true}}\n'
  fi
  exit 0
fi
if [ "${1:-}" = server ]; then
  rm -f "$D/herdr-stopped"
  exit 0
fi
if [ -f "$D/herdr-stopped" ]; then
  # Every operational call against a stopped server fails at the transport,
  # with no JSON body to classify.
  echo 'error: could not connect to the herdr server' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'pane get')
    if [ "${3:-}" = "$(cat "$D/herdr-pane")" ]; then
      printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s"}}}\n' \
        "${3:-}" "$(cat "$D/cwd")"
    else
      # Only the pane this case says survived can be read back. Any other pane
      # id is structurally gone, which is herdr's `pane_not_found`.
      printf '{"error":{"code":"pane_not_found"}}\n'
    fi
    exit 0 ;;
  'pane read')
    [ -f "$D/herdr-screen" ] || exit 0
    cat "$D/herdr-screen"
    exit 0 ;;
  'agent get')
    if [ -f "$D/herdr-agent-registration" ]; then
      cat "$D/herdr-agent-registration"
    elif [ -f "$D/herdr-agent-live" ]; then
      # The agent came back with its server. Nothing here is reclaimable.
      printf '{"result":{"agent":{"agent_status":"idle"}}}\n'
    else
      # A pane that comes back holding no agent is the adoptable state.
      printf '{"error":{"code":"agent_not_found"}}\n'
    fi
    exit 0 ;;
  'pane process-info')
    # A retained registration with a shell-only pane models an exited agent
    # whose Herdr status authority still belongs to its previous session.
    if [ -f "$D/herdr-screen" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"codex","argv":["codex"],"cmdline":"codex"}]}}}\n' \
        "$(cat "$D/herdr-pane")"
    elif [ -f "$D/herdr-agent-registration" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[]}}}\n' \
        "$(cat "$D/herdr-pane")"
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n' \
        "$(cat "$D/herdr-pane")"
    fi
    exit 0 ;;
  'pane send-text')
    # Mirrors the tmux fake's `becomes`: delivering the launch brief is what
    # makes an agent exist on this pane, so the control plane's alive-wait can
    # observe the replacement come up. A launch arrives as a short line sourcing
    # the staged launch file rather than the literal command, so read that file
    # back before deciding what was delivered - exactly as the tmux fake above
    # and tests/fixtures.sh do.
    payload=${4:-}
    case "$payload" in
      ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
    esac
    case "$payload" in
      *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
        printf '%s\n' "$payload" > "$D/launched-command"
        : > "$D/herdr-agent-live" ;;
    esac
    exit 0 ;;
  'workspace list')
    printf '{"result":{"workspaces":[]}}\n'
    exit 0 ;;
  'workspace create')
    if [ -f "$D/herdr-workspace-create-fails" ]; then
      echo 'error: workspace create failed' >&2
      exit 1
    fi
    printf '{"result":{"workspace":{"workspace_id":"wsnew"},"tab":{"tab_id":"seedtab"}}}\n'
    exit 0 ;;
  'tab list')
    printf '{"result":{"tabs":[]}}\n'
    exit 0 ;;
  'tab create')
    # The re-created endpoint. Recording it lets a case prove the pane the
    # record ends up naming is the one this call minted.
    printf '%s\n' "$*" >> "$D/herdr-created-tabs"
    printf '{"result":{"tab":{"tab_id":"tabnew"},"root_pane":{"pane_id":"%%9"}}}\n'
    # From here on the new pane is the one that reads back.
    printf '%s' '%9' > "$D/herdr-pane"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/herdr-agent-registration" ]; then
  case "$*" in
    '-axo pid=,ppid=,comm=') printf '4242 1 bash\n' ;;
    '-p 4242 -o args=') printf 'bash\n' ;;
    *) exec /bin/ps "$@" ;;
  esac
else
  exec /bin/ps "$@"
fi
SH
  chmod +x "$fb/ps"
}

# add_herdr_ship_task <case-dir> <id> [session] [surviving-pane]: a ship task
# recorded on the herdr backend, with its server stopped so its endpoint
# classifies `missing`. <surviving-pane> is the pane id the fake will answer for
# once that server is back; default is the recorded one (it survived the
# restart). Pass a different id to model a pane that genuinely did not.
add_herdr_ship_task() {  # <case-dir> <id> [session] [surviving-pane]
  local dir=$1 id=$2 ses=${3:-fmlab} survivor=${4:-'%7'}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise a herdr reclaim safely.

## Firstmate spec
Keep the recorded endpoint when it outlives its server.
EOF
  {
    echo "window=$ses:%7"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=herdr"
    echo "herdr_session=$ses"
    echo "herdr_workspace_id=ws1"
    echo "herdr_tab_id=tab1"
    echo "herdr_pane_id=%7"
  } > "$home/state/$id.meta"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s' "$survivor" > "$dir/fake/herdr-pane"
  : > "$dir/fake/herdr-log"
  : > "$dir/fake/herdr-stopped"
  TASK_TMPS+=("/tmp/fm-$id")
}

# Sets HERDR_CASE_DIR rather than echoing it, so callers invoke it as a plain
# statement. A `dir=$(herdr_case_or_skip ...)` would run add_herdr_ship_task in
# a command-substitution subshell, where its TASK_TMPS registration would
# mutate a discarded copy and the EXIT trap would never remove the
# out-of-tmproot /tmp/fm-<id> root the spawn creates.
HERDR_CASE_DIR=
herdr_case_or_skip() {  # <name> <id> [session] [surviving-pane]
  HERDR_CASE_DIR=
  command -v jq >/dev/null 2>&1 || return 1
  HERDR_CASE_DIR=$(new_case "$1" "$2")
  add_herdr_ship_task "$HERDR_CASE_DIR" "$2" "${3:-fmlab}" "${4:-%7}"
  make_herdr_stub "$HERDR_CASE_DIR"
  return 0
}

test_herdr_relaunch_refuses_codex_hook_dialogs_without_input() {
  local dir id=rl-codex-hooks view name out rc
  herdr_case_or_skip codex-hook-dialogs "$id" || return 0
  dir=$HERDR_CASE_DIR
  awk '{sub(/^harness=claude$/, "harness=codex"); print}' "$dir/home/state/$id.meta" > "$dir/codex-meta"
  mv "$dir/codex-meta" "$dir/home/state/$id.meta"
  rm "$dir/fake/herdr-stopped"
  printf '%s\n' '{"result":{"agent":{"agent":"codex","agent_status":"idle"}}}' > "$dir/fake/herdr-agent-registration"
  for view in picker browser; do
    case "$view" in
      picker) name='Codex hook review picker' ;;
      browser) name='Codex hook browser' ;;
    esac
    cp "$ROOT/tests/fixtures/codex-0.172.0-hooks/$view.txt" "$dir/fake/herdr-screen"
    : > "$dir/fake/herdr-log"
    out=$(run_control "$dir" "$id" relaunch --note 'preserve any hidden draft'); rc=$?
    expect_code 1 "$rc" "guarded relaunch must refuse at the Codex $view: $out"
    assert_contains "$out" "blocked on a prompt: $name" "the refusal must name the Codex dialog"
    assert_contains "$out" 'Resolve the dialog in Codex' "the refusal must leave the decision with the operator"
    # shellcheck disable=SC2016 # $1 expands in the child shell, not this test shell.
    out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      bash -c '. "$1/bin/fm-backend.sh"; fm_backend_send_text_submit herdr fmlab:%7 "sample text" 2 0 0' \
      _ "$ROOT" 2>&1); rc=$?
    expect_code 1 "$rc" "a shared submit must also refuse at the Codex $view: $out"
    assert_contains "$out" "blocked on a prompt: $name" "the submit preflight must name the dialog"
    assert_no_regex '^pane send([ -]|$)' "$dir/fake/herdr-log" "no input may reach the blocked pane"
    [ ! -e "$dir/fake/launched-command" ] || fail 'the replacement agent must not launch'
  done
  pass 'fm-control relaunch and shared submit: the Codex picker and hook browser both stop before any input'
}

test_herdr_relaunch_resumes_only_the_registered_pi_session() {
  local dir out rc=0 command registered
  for registered in pi claude; do
    herdr_case_or_skip "resume-$registered" "resume-$registered" || {
      echo "skip - herdr relaunch needs jq (the herdr adapter parses JSON with it)"
      return 0
    }
    dir=$HERDR_CASE_DIR
    rm -f "$dir/fake/herdr-stopped"
    sed -i 's/^harness=claude$/harness=pi/' "$dir/home/state/resume-$registered.meta"
    # Keep the pane's status authority registered to an existing Pi session,
    # while process-info proves that its previous agent has exited.
    printf '{"result":{"agent":{"agent":"%s","agent_status":"idle","agent_session":{"kind":"path","value":"/tmp/pi-bound-session.jsonl"}}}}\n' \
      "$registered" > "$dir/fake/herdr-agent-registration"
    out=$(run_spawn "$dir" "resume-$registered" --relaunch --harness pi) || rc=$?
    expect_code 0 "$rc" "Herdr Pi relaunch should complete ($registered registration)"$'\n'"$out"
    command=$(cat "$dir/fake/launched-command")
    if [ "$registered" = pi ]; then
      assert_contains "$command" "--session '/tmp/pi-bound-session.jsonl'" \
        "the replacement Pi must resume the session that owns Herdr status authority"
    else
      assert_not_contains "$command" "--session" \
        "a Pi replacement must not resume a foreign adapter's conversation"
    fi
    rc=0
  done
  pass "fm-spawn --relaunch: resumes the bound Pi session only for a Pi registration"
}

# A session-by-session build's Pi session is a NEW conversation that keeps the
# window's status binding: the bound session file is moved aside and the same
# path is resumed, which Pi opens as an empty session there.
test_herdr_fresh_conversation_moves_the_bound_pi_session_aside() {
  local dir out rc=0 command bound archived
  herdr_case_or_skip fresh-pi fresh-pi || {
    echo "skip - herdr relaunch needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  rm -f "$dir/fake/herdr-stopped"
  sed 's/^harness=claude$/harness=pi/' "$dir/home/state/fresh-pi.meta" > "$dir/meta.tmp" \
    && mv "$dir/meta.tmp" "$dir/home/state/fresh-pi.meta"
  bound="$dir/pi-sessions/2026-11-30T10-00-00-000Z_bound.jsonl"
  mkdir -p "$dir/pi-sessions"
  printf '{"type":"session","id":"old"}\n' > "$bound"
  printf '{"result":{"agent":{"agent":"pi","agent_status":"idle","agent_session":{"kind":"path","value":"%s"}}}}\n' \
    "$bound" > "$dir/fake/herdr-agent-registration"
  out=$(run_spawn "$dir" fresh-pi --relaunch --harness pi --fresh-conversation) || rc=$?
  expect_code 0 "$rc" "a fresh-conversation Pi relaunch should complete"$'\n'"$out"
  command=$(cat "$dir/fake/launched-command")
  assert_contains "$command" "--session '$bound'" \
    "the replacement must keep the path Herdr's status authority is bound to"
  [ ! -e "$bound" ] || fail "the previous conversation must be moved off the bound path, so Pi starts a new one there"
  archived=$(find "$dir/home/data/fresh-pi/pi-conversations" -name '*-2026-11-30T10-00-00-000Z_bound.jsonl' 2>/dev/null | head -n 1)
  [ -n "$archived" ] || fail "the previous conversation must be kept under data/<id>/pi-conversations"
  assert_contains "$(cat "$archived")" '"id":"old"' "the kept conversation is the previous one"
  out=$(run_spawn "$dir" fresh-pi --fresh-conversation) && fail "--fresh-conversation without --relaunch must be refused"
  assert_contains "$out" "--fresh-conversation applies only to --relaunch" "and say why"
  pass "fm-spawn --relaunch --fresh-conversation: a new Pi conversation on the bound session path"
}

test_herdr_reclaim_adopts_a_pane_that_outlived_its_server() {
  local dir out rc=0 log stray
  herdr_case_or_skip gone-herdr rl68 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl68 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a pane that outlived its stopped server is adoptable"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "server --session fmlab" \
    "the reclaim must bring the RECORDED session's server back before deciding anything"
  assert_contains "$log" "agent get %7 --session fmlab" \
    "the reclaim must re-read the recorded pane once its server is running"
  assert_not_contains "$log" "workspace create" \
    "adopting a preserved pane must not create a workspace"
  assert_not_contains "$log" "tab create" \
    "adopting a preserved pane must not open a second tab beside it"
  # Every call belongs to the session the record names. A rebind resolves its
  # container from the ambient session instead, which is how the preserved pane
  # ends up orphaned in a workspace nothing points at.
  stray=$(printf '%s\n' "$log" | grep -v -- '--session fmlab$' | grep -v '^status --json$' || true)
  [ -z "$stray" ] || fail "a herdr reclaim touched a session the record does not name: $stray"
  assert_contains "$out" "window=fmlab:%7" "the reclaim should report the adopted endpoint"
  [ "$(meta_field "$dir" rl68 herdr_pane_id)" = '%7' ] \
    || fail "the adopted record's pane id changed, got $(meta_field "$dir" rl68 herdr_pane_id)"
  [ "$(meta_field "$dir" rl68 herdr_tab_id)" = tab1 ] \
    || fail "the adopted record's tab id changed, got $(meta_field "$dir" rl68 herdr_tab_id)"
  [ "$(meta_field "$dir" rl68 window)" = 'fmlab:%7' ] \
    || fail "the adopted record's endpoint moved, got $(meta_field "$dir" rl68 window)"
  assert_contains "$log" "pane send-text %7 " \
    "the replacement's launch brief must be delivered into the adopted pane"
  pass "reclaim: a herdr pane that outlived its stopped server is adopted, never orphaned beside a new tab"
}

test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server() {
  local dir out rc=0
  herdr_case_or_skip gone-herdr-exit rl72 || {
    echo "skip - herdr exit needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_control "$dir" rl72 exit) || rc=$?
  expect_code 0 "$rc" "a pane that outlived its stopped server holds no agent, which is success"$'\n'"$out"
  assert_contains "$out" "already-stopped" \
    "the endpoint is there and idle, which is the ordinary already-stopped outcome"
  assert_not_contains "$out" "endpoint-gone" \
    "a pane that survived its server's restart was never gone"
  [ "$(meta_field "$dir" rl72 window)" = 'fmlab:%7' ] \
    || fail "exit must leave the recorded endpoint exactly as it found it"
  pass "fm-control exit: a herdr pane that outlived its stopped server is already-stopped, not gone"
}

test_herdr_rebind_stays_in_the_recorded_session() {
  local dir out rc=0 log
  # The record names session `fmlab`; this seat has no ambient HERDR_SESSION, so
  # the adapter's own default is `default`. The recorded pane does NOT come back
  # with the server, so this reclaim really does rebind - and the rebind must
  # land in `fmlab`, never in `default`.
  herdr_case_or_skip gone-herdr-pin rl73 fmlab '%none' || {
    echo "skip - herdr rebind needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl73 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a herdr pane that did not survive its server should be rebound"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "tab create" "a destroyed pane must be replaced by a fresh tab"
  [ -z "$(grep -v -- '--session fmlab$' <<<"$log" | grep -v '^status --json$' || true)" ] \
    || fail "the rebind used a herdr session the record does not name: $log"
  [ "$(meta_field "$dir" rl73 herdr_session)" = fmlab ] \
    || fail "the rebound record left its recorded herdr session, got $(meta_field "$dir" rl73 herdr_session)"
  [ "$(meta_field "$dir" rl73 window)" = 'fmlab:%9' ] \
    || fail "the rebound endpoint should be the new pane in the recorded session, got $(meta_field "$dir" rl73 window)"
  [ "$(meta_field "$dir" rl73 herdr_pane_id)" = '%9' ] \
    || fail "the rebound record should name the pane the reclaim minted, got $(meta_field "$dir" rl73 herdr_pane_id)"
  pass "reclaim: a herdr rebind is created in the session the record names, never the ambient one"
}

# A Rex Server stop discards the session, so the recorded block reads gone and
# the relaunch rebinds into a fresh block. Runs against the shared stateful rex
# fake (tests/rex-fake-fixture.sh); the real rex CLI is never called.
REX_CLAUDE_SESSION=0a1b2c3d-1111-4222-8333-444455556666
REX_CLAUDE_LIVE_SESSION=9f8e7d6c-5555-4444-8333-222211110000

rex_claude_case() {  # <name> <id> <recorded-harness> <recorded-claude-session-id|-> <transcript yes|no> <live-session-id|->
  local dir id=$2 harness=$3 recorded=$4 n uuid ids sess win blk
  dir=$(new_case "$1" "$id")
  make_rex_fake "$dir/rex"
  ids=$(fake_rex "$dir/rex" new fmlab)
  sess=$(jq -r '.session_id' <<<"$ids")
  win=$(jq -r '.initial_windows[0].window_id' <<<"$ids")
  blk=$(jq -r '.initial_windows[0].block_ids[0]' <<<"$ids")
  fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
  mkdir -p "$dir/home/data/$id"
  printf '# Task\n## Captain'"'"'s intent\nExercise rex claude relaunch.\n\n## Firstmate spec\nKeep the conversation.\n' > "$dir/home/data/$id/brief.md"
  {
    echo "window=${sess#session:}:${blk#block:}"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/wt"
    echo "project=$dir/proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=rex"
    echo "rex_server=unix:///fake/rex.sock"
    echo "rex_session_id=$sess"
    echo "rex_window_id=$win"
    echo "rex_block_id=$blk"
    [ "$recorded" = - ] || echo "claude_session_id=$recorded"
  } > "$dir/home/state/$id.meta"
  TASK_TMPS+=("/tmp/fm-$id")
  mkdir -p "$dir/home/config"
  [ "${REX_CLAUDE_RESUME_KEY-on}" = absent ] || printf '%s\n' "${REX_CLAUDE_RESUME_KEY-on}" > "$dir/home/config/rex-claude-resume"
  if [ "$5" = yes ]; then
    mkdir -p "$dir/user-home/.claude/projects/p"
    : > "$dir/user-home/.claude/projects/p/$recorded.jsonl"
  fi
  # The replacement block gets the next ids the fake mints; its foreground
  # process is this test shell, which is alive.
  for n in 4 5 6 7 8 9 10 11 12; do
    uuid=$(printf '%08x-0000-7000-8000-%012x' "$n" "$n")
    printf '{"foreground":{"pid":%s,"name":"claude","path":"/usr/bin/claude","argv0":"claude","cwd":"%s"},"ancestors":[],"last_exit":null}\n' \
      "$$" "$dir/wt" > "$dir/rex/fake/process/$uuid.json"
  done
  if [ "$6" != - ]; then
    mkdir -p "$dir/user-home/.claude/sessions"
    printf '{"pid":%s,"cwd":"%s","sessionId":"%s"}\n' "$$" "$dir/wt" "$6" \
      > "$dir/user-home/.claude/sessions/$$.json"
  fi
  mv "$dir/rex/bin/rex" "$dir/rex/bin/rex-fake"
  cat > "$dir/rex/bin/rex" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    ". '"*"'") staged=${a#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || cat "$staged" >> "$FM_REX_FAKE_DIR/launched" ;;
  esac
done
exec "$(dirname "$0")/rex-fake" "$@"
SH
  chmod +x "$dir/rex/bin/rex"
  fake_rex "$dir/rex" server stop
  printf '%s' "$dir"
}

run_rex_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u TERM_PROGRAM -u REX_SESSION -u REX_BLOCK -u REX_SERVER \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    REX_BIN_DIR="$dir/rex/bin" FM_REX_FAKE_DIR="$dir/rex/fake" FM_REX_FAKE_DEAD_PID=99999999 \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
}

test_rex_claude_relaunch_resumes_the_recorded_conversation() {
  local dir out rc=0 launched
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-resume rx1 claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  out=$(run_rex_spawn "$dir" rx1 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch should succeed"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  launched=$(cat "$dir/rex/fake/launched")
  assert_contains "$launched" "claude --resume '$REX_CLAUDE_SESSION' --dangerously-skip-permissions" \
    "a claude worker whose conversation is on disk must reopen it, keeping the rest of the launch line"
  assert_contains "$launched" "--settings" "the resumed launch must keep its full flag set"
  [ "$(meta_field "$dir" rx1 claude_session_id)" = "$REX_CLAUDE_LIVE_SESSION" ] \
    || fail "the record must hold the session the replacement reports, got '$(meta_field "$dir" rx1 claude_session_id)'"
  pass "fm-spawn --relaunch: a Rex claude worker resumes its recorded conversation and records the live session"
}

test_rex_fresh_conversation_overrides_claude_resume() {
  local dir out rc=0
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-fresh rxfresh claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  out=$(run_rex_spawn "$dir" rxfresh --relaunch --harness claude --fresh-conversation) || rc=$?
  expect_code 0 "$rc" "a fresh Rex Claude relaunch should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/rex/fake/launched")" '--resume' "an explicit fresh conversation must win over the opt-in"
  assert_equals "$REX_CLAUDE_LIVE_SESSION" "$(meta_field "$dir" rxfresh claude_session_id)" \
    "the next relaunch must see the replacement conversation's id"
  : > "$dir/user-home/.claude/projects/p/$REX_CLAUDE_LIVE_SESSION.jsonl"
  : > "$dir/rex/fake/launched"
  fake_rex "$dir/rex" server stop || fail "could not stop the fake server between launches"
  out=$(run_rex_spawn "$dir" rxfresh --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "an ordinary relaunch after the fresh one should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/rex/fake/launched")" "--resume '$REX_CLAUDE_LIVE_SESSION'" \
    "an ordinary relaunch must resume the new conversation"
  pass "fm-spawn --relaunch: fresh Rex Claude conversations override resume and record the new id"
}

test_rex_claude_relaunch_keeps_the_recorded_pr_identity() {
  local dir out rc=0 url=https://github.com/example/repo/pull/7
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-pr rx5 claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  printf 'pr=%s\n' "$url" >> "$dir/home/state/rx5.meta"
  out=$(run_rex_spawn "$dir" rx5 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch with a recorded PR should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rx5 claude_session_id)" = "$REX_CLAUDE_LIVE_SESSION" ] \
    || fail "the relaunch must record the live session"
  fm_pr_metadata_identity_parse "$dir/home/state/rx5.meta" \
    || fail "the relaunched record must keep a valid PR identity"$'\n'"$(cat "$dir/home/state/rx5.meta")"
  [ "$FM_PR_META_URL" = "$url" ] || fail "the PR identity changed to '$FM_PR_META_URL'"
  pass "fm-spawn --relaunch: a Rex claude relaunch keeps the recorded PR identity valid"
}

test_rex_pi_to_claude_relaunch_does_not_resume_an_old_claude_session() {
  local dir out rc=0 launched
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-pi-claude rx2 pi "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  out=$(run_rex_spawn "$dir" rx2 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a pi to claude Rex relaunch should succeed"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  launched=$(cat "$dir/rex/fake/launched")
  assert_contains "$launched" "claude --dangerously-skip-permissions" "the replacement claude must launch"
  assert_not_contains "$launched" "--resume" \
    "a claude session id left from before the pi work must not be reopened"
  pass "fm-spawn --relaunch: a pi to claude Rex relaunch starts a fresh claude session"
}

test_rex_claude_relaunch_without_a_live_session_file_drops_the_old_id() {
  local dir out rc=0
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-no-record rx3 claude "$REX_CLAUDE_SESSION" yes -)
  out=$(run_rex_spawn "$dir" rx3 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch should succeed without a session file"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  [ -z "$(meta_field "$dir" rx3 claude_session_id)" ] \
    || fail "a relaunch whose record step finds no session must not keep the old id, got '$(meta_field "$dir" rx3 claude_session_id)'"
  pass "fm-spawn --relaunch: a Rex claude relaunch that records no session leaves no stale id"
}

test_rex_claude_resume_is_off_unless_the_home_opts_in() {
  local dir out rc launched key
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  for key in absent off; do
    rc=0
    dir=$(REX_CLAUDE_RESUME_KEY=$key rex_claude_case "rex-optout-$key" "rx4$key" claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
    out=$(run_rex_spawn "$dir" "rx4$key" --relaunch --harness claude) || rc=$?
    expect_code 0 "$rc" "a Rex claude relaunch should succeed with the key $key"$'\n'"$out"
    assert_not_contains "$out" "rex-claude-resume" "with the key $key the opt-in read must print nothing"
    launched=$(cat "$dir/rex/fake/launched")
    assert_contains "$launched" "claude --dangerously-skip-permissions" "the replacement claude must launch"
    assert_not_contains "$launched" "--resume" "with the key $key a recorded conversation must not be reopened"
    [ -z "$(meta_field "$dir" "rx4$key" claude_session_id)" ] \
      || fail "with the key $key no session id may be recorded, got '$(meta_field "$dir" "rx4$key" claude_session_id)'"
  done
  pass "fm-spawn --relaunch: Rex claude resume stays off unless config/rex-claude-resume is on"
}

test_herdr_reclaim_refuses_an_agent_that_came_back() {
  local dir out rc log
  herdr_case_or_skip gone-herdr-alive rl74 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  # The server was stopped, so the first read says `missing` - but starting it
  # brings the pane AND its agent back. A rebind here would put a second agent
  # in this task's worktree, which is the whole reason absence is re-proven.
  : > "$dir/fake/herdr-agent-live"

  out=$(run_spawn "$dir" rl74 --relaunch --harness claude); rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 1 "$rc" "a returning agent must refuse, never be duplicated"$'\n'"$out"$'\n'"$log"
  assert_contains "$out" "alive" "the refusal should name the state it actually read"
  assert_not_contains "$log" "tab create" "a refused reclaim must not mint a second tab"
  assert_not_contains "$log" "workspace create" "a refused reclaim must not create a workspace"
  [ "$(meta_field "$dir" rl74 herdr_pane_id)" = '%7' ] \
    || fail "a refused reclaim rewrote the record's pane id"
  pass "reclaim: a herdr agent that came back with its server refuses, so one worktree keeps one agent"
}

test_herdr_reclaim_keeps_the_task_whole() {
  local dir out rc=0 head_before
  herdr_case_or_skip gone-herdr-work rl75 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf 'landed on the branch\n' > "$dir/wt/committed.txt"
  git -C "$dir/wt" add committed.txt
  git -C "$dir/wt" -c user.email=t@example.com -c user.name=t commit -qm "work in progress"
  head_before=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'never committed\n' > "$dir/wt/dirty.txt"

  # A reclaim rebinds the ENDPOINT and nothing else. Everything that identifies
  # the task must come through untouched: a record row the reclaim does not
  # own, the armed watcher check and the private binding that authorizes it,
  # and the status log the supervisor reads.
  printf '%s\n' "pr=https://example.invalid/pr/7" >> "$dir/home/state/rl75.meta"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$dir/home/state/rl75.check.sh"
  chmod 0700 "$dir/home/state/rl75.check.sh"
  FM_HOME="$dir/home" "$ROOT/bin/fm-check-register.sh" rl75 >/dev/null \
    || fail "could not arm a custom check for the reclaim fixture"
  printf 'working: parked on an approval nobody can answer\n' >> "$dir/home/state/rl75.status"

  out=$(run_control "$dir" rl75 relaunch --note "the pane was destroyed; pick the work back up") || rc=$?
  expect_code 0 "$rc" "the owning seat should be able to reclaim a task whose pane is gone"$'\n'"$out"

  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "a reclaim moved the worktree's HEAD"
  [ "$(git -C "$dir/wt" rev-parse --abbrev-ref HEAD)" = "task-rl75" ] \
    || fail "a reclaim changed the worktree's branch"
  assert_contains "$(cat "$dir/wt/dirty.txt")" "never committed" \
    "a reclaim destroyed or rewrote an uncommitted change"
  assert_present "$dir/wt/committed.txt" "a reclaim destroyed committed work"

  [ "$(meta_field "$dir" rl75 worktree)" = "$dir/wt" ] \
    || fail "a reclaim must keep the recorded worktree"
  [ "$(meta_field "$dir" rl75 pr)" = "https://example.invalid/pr/7" ] \
    || fail "a reclaim dropped a record row it does not own"
  assert_present "$dir/home/state/rl75.check.sh" "a reclaim retired the task's armed check"
  assert_present "$dir/home/state/rl75.check-trust" "a reclaim broke the armed check's registration"
  assert_contains "$(cat "$dir/home/state/rl75.status")" "parked on an approval nobody can answer" \
    "a reclaim truncated the status log"
  assert_contains "$(cat "$dir/home/data/rl75/launch-brief.md")" "the pane was destroyed" \
    "the replacement must inherit the progress note"
  [ "$(journal_field "$dir" rl75 exit_result)" = endpoint-gone ] \
    || fail "the transaction should record that the endpoint was already gone"
  pass "reclaim: a herdr reclaim rebinds the endpoint and leaves the whole rest of the task alone"
}

test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause() {
  local dir out rc
  # No HERDR_* env at all, which is how an operator reclaims from ssh or cron.
  # The adapter's ambient session then reads `default` while the record names
  # `fmlab`, but the cross-session launcher guard was never consulted - this
  # seat claims no launcher pane, so placement fell back to the recorded
  # session's labeled container and the container failed for its own reason.
  herdr_case_or_skip gone-herdr-plain rl77 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  : > "$dir/fake/herdr-workspace-create-fails"

  out=$(run_spawn "$dir" rl77 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a container that cannot be ensured must refuse"$'\n'"$out"
  assert_contains "$out" "fmlab" "the refusal should name the session the reclaim was targeting"
  assert_not_contains "$out" "this seat is running in herdr session" \
    "a seat with no launcher pane never hit the cross-session guard, so the refusal must not blame one"
  assert_not_contains "$out" "a reclaim never moves a task to another session" \
    "the operator must not be sent to re-run from another seat when that would not help"
  pass "reclaim: a rebind refused from a plain shell reports the real cause, not a fabricated session mismatch"
}

test_herdr_reclaim_of_a_secondmate_names_its_own_owner() {
  local dir out rc
  herdr_case_or_skip gone-herdr-secondmate rl76 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf '%s\n' "kind=secondmate" "home=$dir/wt" >> "$dir/home/state/rl76.meta"

  out=$(run_spawn "$dir" rl76 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a secondmate reclaim belongs to the secondmate respawn path"
  assert_contains "$out" "--secondmate" "the refusal should name the path that owns this recovery"
  assert_not_contains "$(cat "$dir/fake/herdr-log")" "tab create" \
    "the refusal must happen before any endpoint is created"
  pass "reclaim: a herdr secondmate whose endpoint is gone is sent to its own respawn owner"
}

test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case reverify rl40)
  add_ship_task "$dir" rl40 claude
  seed_backlog "$dir" rl40 in_flight
  break_tasks_axi_start "$dir"

  out=$(run_control "$dir" rl40 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch must not re-run a transition the row already reflects"$'\n'"$out"
  [ "$(backlog_state "$dir" rl40)" = in_flight ] \
    || fail "a relaunch changed an already In-flight item to $(backlog_state "$dir" rl40)"
  pass "relaunch re-reads the backlog item instead of blindly re-running the transition"
}

test_relaunch_moves_a_drifted_item_back_in_flight() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case drifted rl41)
  add_ship_task "$dir" rl41 claude
  seed_backlog "$dir" rl41 queued

  out=$(run_control "$dir" rl41 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch onto a drifted item should succeed"$'\n'"$out"
  [ "$(backlog_state "$dir" rl41)" = in_flight ] \
    || fail "a relaunch left its item at $(backlog_state "$dir" rl41)"
  pass "relaunch heals an item that drifted out of In flight while the task stayed live"
}

test_relaunch_of_a_held_item_refuses_before_stopping_the_worker() {
  local dir out rc
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog check is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case held-relaunch rl42)
  add_ship_task "$dir" rl42 claude
  seed_backlog "$dir" rl42 queued
  tasks-axi hold rl42 --reason "captain decision pending" --kind captain \
    --file "$dir/home/data/backlog.md" >/dev/null

  out=$(run_control "$dir" rl42 relaunch --note "picking the work back up"); rc=$?
  expect_code 1 "$rc" "a relaunch of a held item must refuse"$'\n'"$out"
  assert_contains "$out" "not dispatchable" \
    "the refusal should name the item as not dispatchable"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused relaunch of a held item must leave the worker running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "a refused relaunch of a held item must not send the exit command"
  [ ! -e "$dir/home/state/rl42.control-relaunch" ] \
    || fail "a refused relaunch of a held item must not begin a relaunch journal"
  [ "$(meta_field "$dir" rl42 harness)" = claude ] \
    || fail "a refused relaunch of a held item must leave the task record unchanged"
  pass "fm-control relaunch: a held backlog item refuses before the worker is stopped"
}

test_away_branch_relaunch_accepts_existing_dispatchable_items() {
  local dir id out rc state
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }

  for state in in_flight queued; do
    id="rl-away-$state"
    dir=$(new_case "away-$state" "$id")
    add_ship_task "$dir" "$id" claude
    seed_backlog "$dir" "$id" "$state"
    FM_HOME="$dir/home" "$ROOT/bin/fm-afk-contract.sh" enter --spend 1 >/dev/null \
      || fail "away entry failed for a $state relaunch"

    rc=0
    out=$(FM_SUPERVISION_ACTOR=branch run_control "$dir" "$id" relaunch \
      --note "continue the existing task under away supervision") || rc=$?
    expect_code 0 "$rc" "the away branch must relaunch an existing $state item"$'\n'"$out"
    assert_contains "$out" "relaunched $id" \
      "the away branch did not complete the existing $state task's relaunch"
    [ "$(backlog_state "$dir" "$id")" = in_flight ] \
      || fail "the away branch left a relaunched $state item at $(backlog_state "$dir" "$id")"
  done
  pass "away supervision relaunches existing In-flight and queued items under the saturated fresh-spawn spend cap"
}

test_exit_and_relaunch_remove_the_dialog_file() {
  local dir out rc
  dir=$(new_case dialog-file-exit rl70)
  add_ship_task "$dir" rl70 claude
  out=$(run_control "$dir" rl70 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl70.composer-dialog" ] \
    || fail "exit should remove the dialog file"

  dir=$(new_case dialog-file-relaunch rl71)
  add_ship_task "$dir" rl71 claude
  out=$(run_control "$dir" rl71 relaunch --note "replace the agent"); rc=$?
  expect_code 0 "$rc" "relaunch should replace the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl71.composer-dialog" ] \
    || fail "relaunch should remove the dialog file"
  pass "fm-control removes the dialog file after exit and after relaunch"
}

# The lock release removes paths at or under the control lock with rm, so a
# recording rm sees the state directory at the moment of release without a
# second overlapping command.
test_exit_removes_the_dialog_file_before_releasing_the_lock() {
  local dir out rc lock sink trace
  dir=$(new_case dialog-file-order rl72)
  add_ship_task "$dir" rl72 claude
  lock="$dir/home/state/.control-rl72.lock"
  sink="$dir/home/state/rl72.composer-dialog"
  trace="$dir/fake/rm-trace"
  cat > "$dir/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    "$lock"|"$lock"/*)
      if [ -e "$sink" ]; then echo present; else echo absent; fi >> "$trace"
      break
      ;;
  esac
done
exec "$(command -v rm)" "\$@"
SH
  chmod +x "$dir/fakebin/rm"
  out=$(run_control "$dir" rl72 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$lock" ] || fail "exit should release the control lock"
  [ "$(tail -n 1 "$trace" 2>/dev/null)" = absent ] \
    || fail "the dialog file must be gone when the control lock is released, got: $(cat "$trace" 2>/dev/null)"
  pass "fm-control exit removes the dialog file before it releases the control lock"
}

if [ "${1:-}" = test_rex_fresh_conversation_overrides_claude_resume ]; then
  fm_test_run test_rex_fresh_conversation_overrides_claude_resume
  exit
fi

test_relaunch_off_opencode_removes_tracked_wiring
test_exit_and_relaunch_remove_the_dialog_file
test_exit_removes_the_dialog_file_before_releasing_the_lock
test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint
test_ship_setups_share_no_state_between_cases
test_relaunch_keeps_a_recorded_pr_valid_for_the_merge_poll
test_relaunch_drops_the_park_record
test_direct_spawn_relaunch_drops_the_park_record
test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text
test_discard_composer_clears_pending_text_before_exit
test_discard_composer_refuses_what_it_cannot_clear
test_discard_composer_waits_for_redraw_and_stops_on_unreadable
test_discard_composer_refuses_text_it_cannot_name
test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven
test_relaunch_from_linked_home_preserves_recorded_worktree
test_relaunch_accepts_a_standalone_clone_worktree
test_relaunch_refusal_of_the_project_primary_checkout_still_leaves_no_replacement
test_relaunch_preserves_durable_task_metadata
test_traced_relaunch_keeps_an_armed_pr_poll_authenticated
test_relaunch_serializes_concurrent_durable_metadata_publication
test_disabled_relaunch_clears_prior_trace_context
test_relaunch_appends_the_progress_note_to_the_instructions
test_relaunch_carries_only_the_latest_progress_note
test_relaunch_renders_the_standing_record_until_resolved
test_relaunch_gives_a_spec_build_one_fresh_copy_of_its_spec
test_a_session_build_logs_each_launch
test_session_build_starts_from_its_branch_state
test_an_older_session_build_keeps_its_instructions
test_a_changed_spec_never_loses_to_the_plan
test_relaunch_keeps_the_climb_part_of_a_climb
test_relaunch_refuses_a_spec_that_cannot_start_a_session_before_stop
test_relaunch_brief_carries_the_four_base_rules
test_relaunch_gives_the_builder_only_its_skills
test_relaunch_note_inbox_listing_is_safe_on_empty_inbox
test_relaunch_requires_a_note_for_a_ship_task
test_harness_switch_moves_the_record_and_clears_prior_wiring
test_refused_relaunch_onto_polytoken_keeps_the_project_hook_layer
test_refused_polytoken_profile_leaves_the_running_agent
test_relaunch_from_a_raw_polytoken_launch_keeps_the_project_layers
test_harness_switch_does_not_carry_the_old_profile_axes
test_harness_switch_resolves_a_prefixed_recorded_harness
test_prefixed_recorded_harness_requires_explicit_replacement
test_same_harness_relaunch_keeps_the_profile_axes
test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop
test_signed_out_worker_account_pin_refuses_before_stop
test_worker_account_pin_follows_the_relaunch
test_account_list_relaunch_reuses_the_recorded_account
test_account_list_relaunch_moves_only_on_explicit_account
test_bridge_moves_hold_for_a_relaunch
test_account_list_relaunch_refusals_happen_before_stop
test_codex_account_list_relaunch_keeps_or_moves_the_recorded_account
test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop
test_pi_exclude_tools_follow_the_relaunch
test_claude_exclude_tools_follow_the_relaunch
test_exclude_tools_refusals_happen_before_the_agent_stops
test_lean_tools_opt_in_follows_the_relaunch_and_a_harness_switch
test_lean_tools_relaunch_refusals_and_unlisted_opt_in
test_lean_tools_promotion_records_the_opt_in_for_the_relaunch
test_explicit_model_wins_over_the_recorded_one
test_relaunch_onto_an_unverified_harness_is_refused
test_prior_harness_turnend_registry_entry_is_cleared
test_wiring_removal_failure_refuses_before_replacement_arm
test_turnend_auth_paths_are_owned_by_the_control_adapter
test_secondmate_relaunch_picks_up_the_configured_harness_pin
test_secondmate_claude_relaunch_keeps_local_settings
test_secondmate_claude_relaunch_keeps_supervisor_cuts
test_secondmate_relaunch_lands_on_the_per_mate_pin
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop
test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop
test_explicit_secondmate_harness_ignores_configured_profile_axes
test_ship_relaunch_ignores_the_crew_harness_config
test_spawn_relaunch_without_a_harness_reuses_the_recorded_one
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch
test_promoted_scout_relaunch_receives_the_current_delivery_contract
test_prefixed_prior_harness_wiring_is_still_retired
test_muse_session_binding_is_retired_on_a_harness_switch
test_cursor_session_binding_is_retired_on_a_harness_switch
test_missing_worktree_refuses_before_stopping_anything
test_relaunch_refuses_a_recorded_worktree_that_is_the_primary_home
test_relaunch_refuses_a_recorded_worktree_that_is_the_project_primary_checkout
test_relaunch_refuses_the_primary_checkout_under_inherited_git_overrides
test_missing_instructions_refuse_before_stopping_anything
test_checkpoint_refusal_leaves_the_record_byte_identical
test_checkpoint_refuses_uninspectable_head_and_status
test_launch_failure_keeps_the_prior_record_and_reports_it
test_prepublication_failure_keeps_concurrent_durable_metadata
test_post_publication_launch_failure_keeps_the_new_record
test_stop_transport_failure_reconciles_a_dead_agent
test_complete_journal_failure_rolls_back_from_durable_phase
test_prepublication_abort_retires_replacement_wiring_and_busy_state
test_journal_records_the_checkpoint_it_proved
test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter
test_secondmate_relaunch_refuses_an_unmarked_home
test_secondmate_checkpoint_refuses_unreadable_child_state
test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk
test_concurrent_relaunch_is_refused
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution
test_spawn_relaunch_pane_writes_start_the_agent_despite_a_ctrl_j_binding
test_spawn_relaunch_refuses_a_live_agent
test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection
test_spawn_relaunch_keeps_its_early_meta_lock_continuous
test_spawn_relaunch_refuses_a_pending_authoritative_close
test_spawn_relaunch_refuses_contradicting_flags
test_spawn_relaunch_refuses_an_unrecorded_task
test_spawn_relaunch_refuses_a_pane_outside_the_worktree
test_tmux_refuses_a_window_missing_from_its_session
test_tmux_refuses_a_session_that_cannot_be_found
test_tmux_refuses_when_the_server_is_gone
test_reclaim_refuses_an_unreadable_endpoint
test_herdr_relaunch_refuses_codex_hook_dialogs_without_input
test_herdr_relaunch_resumes_only_the_registered_pi_session
test_herdr_fresh_conversation_moves_the_bound_pi_session_aside
test_herdr_reclaim_adopts_a_pane_that_outlived_its_server
test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server
test_herdr_rebind_stays_in_the_recorded_session
test_herdr_reclaim_refuses_an_agent_that_came_back
test_rex_claude_relaunch_resumes_the_recorded_conversation
test_rex_fresh_conversation_overrides_claude_resume
test_rex_claude_relaunch_keeps_the_recorded_pr_identity
test_rex_pi_to_claude_relaunch_does_not_resume_an_old_claude_session
test_rex_claude_relaunch_without_a_live_session_file_drops_the_old_id
test_rex_claude_resume_is_off_unless_the_home_opts_in
test_herdr_reclaim_keeps_the_task_whole
test_herdr_reclaim_of_a_secondmate_names_its_own_owner
test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause
test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it
test_relaunch_moves_a_drifted_item_back_in_flight
test_relaunch_of_a_held_item_refuses_before_stopping_the_worker
test_away_branch_relaunch_accepts_existing_dispatchable_items

# --- Claude limits gate -----------------------------------------------------
# A ship or scout relaunched onto Claude in a home that declares
# config/claude-accounts reads the limits gate (bin/fm-claude-limits-lib.sh)
# and, while it reads low, refuses before the old agent is touched. The gate
# file is planted as bin/fm-claude-limits.sh tick writes it. Every case runs
# from a copy of the code root whose fm_claude_limits_gate logs each call
# (tests/lib.sh fm_test_limits_gate_spy_root), so a case shows whether the
# relaunch asked the gate, and that its verdict came from that function.

LIMITS_SPY_ROOT=
limits_spy_root() {
  [ -n "$LIMITS_SPY_ROOT" ] || LIMITS_SPY_ROOT=$(fm_test_limits_gate_spy_root "$TMP_ROOT/spy-root")
}

# LIMITS_RESET: the reset a planted low gate names, on a whole minute, so the
# refusal's Central clock time is checked against date(1)'s reading of it.
LIMITS_RESET=$(( ($(date +%s) + 2 * 86400) / 60 * 60 ))

plant_limits_gate() {  # <case-dir> <low|ok|unknown>
  local now
  now=$(date +%s)
  jq -n --arg s "$2" --argjson c "$now" --argjson r "$LIMITS_RESET" '{
    state: $s, why: (if $s == "unknown" then "first: could not read" else "" end),
    reset: (if $s == "low" then ($r | todate) else null end), best: 9, accounts: [{account: "a", remaining: 9, resetsAt: ($r | todate), read_at: $c, error: null, eligible: true}],
    low_since: (if $s == "low" then $c else null end), next_check_at: ($c + 900),
    checked_at: $c, episode: 1, notice: null, unknown_told: false}' > "$1/home/state/claude-limits.json"
}

# limits_refusal: the whole refusal line, its time read by date(1).
limits_refusal() {
  local fmt='%a %-d %b, %-I:%M %p' when
  when=$(TZ=America/Chicago date -r "$LIMITS_RESET" "+$fmt" 2>/dev/null || TZ=America/Chicago date -d "@$LIMITS_RESET" "+$fmt")
  printf 'refused: Claude limits are low until about %s Central; nothing was stopped\n' "$when"
}

# limits_control / limits_spawn <case-dir> <args...>: run_control / run_spawn
# from the spy root, with gate reads logged to <case-dir>/gate.log.
limits_control() {
  local dir=$1
  shift
  limits_spy_root
  CONTROL_BIN="$LIMITS_SPY_ROOT/bin/fm-control.sh" FM_TEST_GATE_LOG="$dir/gate.log" run_control "$dir" "$@"
}

gate_reads() { [ -s "$1/gate.log" ] && wc -l < "$1/gate.log" | tr -d ' ' || printf '0\n'; }

# A Claude conversation the old agent holds, under its recorded account.
plant_conversation() {  # <case-dir>
  mkdir -p "$1/first/projects/wt"
  printf '{"type":"user","message":"the work so far"}\n' > "$1/first/projects/wt/conversation.jsonl"
}

# agent_snapshot <case-dir> <id>: everything that shows the old agent and its
# pane - the running command, the windows, every key, line, or literal sent
# (the ordered pane record holds any exit), any session or window created,
# the task record, the progress note, and the account's conversations.
agent_snapshot() {
  local dir=$1 id=$2 f
  for f in command windows writes literal keys created-sessions created-windows; do
    printf -- '--- %s\n' "$f"
    [ ! -e "$dir/fake/$f" ] || cat "$dir/fake/$f"
  done
  printf -- '--- record\n'; cat "$dir/home/state/$id.meta"
  printf -- '--- note\n'; [ ! -e "$dir/home/data/$id/progress-note.md" ] || cat "$dir/home/data/$id/progress-note.md"
  printf -- '--- conversations\n'
  ( cd "$dir/first" && find . -type f -print | LC_ALL=C sort | while IFS= read -r p; do printf '%s %s\n' "$p" "$(cksum < "$p")"; done )
}

test_a_low_limits_gate_refuses_a_claude_relaunch_before_touching_the_agent() {
  local dir out rc id=rl-limits kind before
  for kind in ship scout; do
    dir=$(new_case "limits-low-$kind" "$id")
    add_listed_task "$dir" "$id" "$dir/first"
    plant_conversation "$dir"
    [ "$kind" = ship ] || sed -i.bak 's/^kind=ship$/kind=scout/' "$dir/home/state/$id.meta"
    plant_limits_gate "$dir" low
    before=$(agent_snapshot "$dir" "$id")
    out=$(limits_control "$dir" "$id" relaunch --note "next session"); rc=$?
    expect_code 1 "$rc" "a $kind relaunch under a low gate must refuse"$'\n'"$out"
    assert_contains "$out" "$(limits_refusal)" "the $kind refusal is not the spec's line with the planted reset in Central time"
    assert_equals "$before" "$(agent_snapshot "$dir" "$id")" \
      "a $kind relaunch refused for limits touched the agent, its pane, its record, or its conversation"
    [ "$(cat "$dir/gate.log")" = "$dir/home/state	low $(jq -r .reset "$dir/home/state/claude-limits.json")" ] ||
      fail "the $kind refusal did not come from one fm_claude_limits_gate read: $(cat "$dir/gate.log")"
  done
  pass "fm-control relaunch: a low Claude limits gate refuses a ship or scout with the planted Central reset, before the agent, its pane, its record, or its conversation is touched"
}

test_despite_limits_relaunches_under_a_low_gate_without_reading_it() {
  local dir out rc id=rl-limits-despite
  dir=$(new_case limits-despite "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  plant_limits_gate "$dir" low
  out=$(limits_control "$dir" "$id" relaunch --despite-limits --note "operator means it"); rc=$?
  expect_code 0 "$rc" "--despite-limits should relaunch under a low gate"$'\n'"$out"
  assert_contains "$out" "relaunched $id harness=claude" "the relaunch should report the replacement"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/first'" "the replacement keeps the recorded account"
  [ "$(gate_reads "$dir")" = 0 ] || fail "--despite-limits still read the gate (fm-control or fm-spawn --relaunch): $(cat "$dir/gate.log")"
  out=$(limits_control "$dir" "$id" exit --despite-limits); rc=$?
  expect_code 1 "$rc" "--despite-limits must apply to relaunch only"$'\n'"$out"
  pass "fm-control relaunch: --despite-limits relaunches under a low gate without reading it, and applies to relaunch only"
}

test_fm_spawn_relaunch_is_not_gated() {
  local dir out rc id=rl-limits-spawn
  dir=$(new_case limits-spawn-relaunch "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  plant_limits_gate "$dir" low
  printf 'zsh' > "$dir/fake/command"
  limits_spy_root
  out=$(SPAWN_BIN="$LIMITS_SPY_ROOT/bin/fm-spawn.sh" FM_TEST_GATE_LOG="$dir/gate.log" run_spawn "$dir" "$id" --relaunch); rc=$?
  expect_code 0 "$rc" "fm-spawn --relaunch under a low gate should relaunch"$'\n'"$out"
  assert_not_contains "$out" "Claude limits" "fm-spawn --relaunch printed a limits line"
  [ "$(gate_reads "$dir")" = 0 ] || fail "fm-spawn --relaunch read the limits gate: $(cat "$dir/gate.log")"
  pass "fm-spawn --relaunch is never gated: it does not read the limits gate"
}

test_an_ok_or_unknown_limits_gate_relaunches_as_today() {
  local dir out rc id=rl-limits-ok gate verdict
  for gate in ok unknown; do
    dir=$(new_case "limits-$gate" "$id")
    add_listed_task "$dir" "$id" "$dir/first"
    plant_limits_gate "$dir" "$gate"
    out=$(limits_control "$dir" "$id" relaunch --note "next session"); rc=$?
    expect_code 0 "$rc" "a relaunch under a $gate gate should succeed"$'\n'"$out"
    assert_not_contains "$out" "Claude limits" "a relaunch under a $gate gate printed a limits line"
    verdict=$(cut -f2 "$dir/gate.log")
    case "$gate:$verdict" in ok:go | unknown:"unknown first: could not read") ;;
      *) fail "a relaunch under a $gate gate did not read it once through fm_claude_limits_gate: $(cat "$dir/gate.log")" ;;
    esac
  done
  pass "fm-control relaunch: an ok or unknown Claude limits gate is read and relaunches as today"
}

test_a_relaunch_off_claude_is_not_gated_and_one_onto_claude_is() {
  local dir out rc id=rl-limits-off before
  dir=$(new_case limits-off "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  plant_limits_gate "$dir" low
  printf 'codex' > "$dir/fake/becomes"
  out=$(limits_control "$dir" "$id" relaunch --harness codex --note "moving off Claude"); rc=$?
  expect_code 0 "$rc" "a relaunch onto codex under a low Claude gate should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the relaunch should move the task to codex"
  [ "$(gate_reads "$dir")" = 0 ] || fail "a relaunch off Claude read the gate: $(cat "$dir/gate.log")"
  # Now a Codex task: moving it onto Claude is a new Claude start, so it waits.
  before=$(agent_snapshot "$dir" "$id")
  out=$(limits_control "$dir" "$id" relaunch --harness claude --account "$dir/first" --note "back onto Claude"); rc=$?
  expect_code 1 "$rc" "a relaunch onto Claude under a low gate must refuse"$'\n'"$out"
  assert_contains "$out" "$(limits_refusal)" "the refusal onto Claude is not the spec's line"
  assert_equals "$before" "$(agent_snapshot "$dir" "$id")" "a refused relaunch onto Claude touched the Codex agent"
  [ "$(gate_reads "$dir")" = 1 ] || fail "a relaunch onto Claude did not read the gate once: $(cat "$dir/gate.log")"
  pass "fm-control relaunch: a relaunch off Claude never reads the gate, and one onto Claude waits on it like any Claude start"
}

test_a_captain_held_task_relaunches_exactly_as_today_beside_the_gate() {
  local dir out rc id=rl-limits-held gate today_rc today_out today_snap shape
  command -v tasks-axi >/dev/null 2>&1 || { pass "skip: tasks-axi absent"; return 0; }
  for gate in none ok low unknown; do
    dir=$(new_case "limits-held-$gate" "$id")
    add_listed_task "$dir" "$id" "$dir/first"
    seed_backlog "$dir" "$id" in_flight
    tasks-axi hold "$id" --reason "captain decision pending" --kind captain --file "$dir/home/data/backlog.md" >/dev/null
    cp "$dir/home/data/backlog.md" "$dir/backlog-before"
    [ "$gate" = none ] || plant_limits_gate "$dir" "$gate"
    out=$(limits_control "$dir" "$id" relaunch --note "held"); rc=$?
    shape=$(printf '%s\n' "$out" | sed -e "s#$dir#CASE#g" -e 's/[0-9-]\{10\}T[0-9:]\{8\}Z/TIME/g')
    if [ "$gate" = none ]; then
      today_rc=$rc
      today_out=$shape
      today_snap=$(agent_snapshot "$dir" "$id" | sed -e "s#$dir#CASE#g" -e 's/[0-9-]\{10\}T[0-9:]\{8\}Z/TIME/g')
      assert_contains "$out" "is not dispatchable" "a captain-held task's relaunch with no gate file did not meet its hold"
    else
      expect_code "$today_rc" "$rc" "a captain-held task under a $gate gate must exit as with no gate"$'\n'"$out"
      assert_equals "$today_out" "$shape" "a captain-held task under a $gate gate must print exactly what it prints with no gate"
      assert_equals "$today_snap" "$(agent_snapshot "$dir" "$id" | sed -e "s#$dir#CASE#g" -e 's/[0-9-]\{10\}T[0-9:]\{8\}Z/TIME/g')" \
        "a captain-held task under a $gate gate must leave the agent and its record as with no gate"
    fi
    [ "$(gate_reads "$dir")" = 0 ] || fail "a captain-held task's relaunch read the gate under a $gate gate: $(cat "$dir/gate.log")"
    cmp -s "$dir/backlog-before" "$dir/home/data/backlog.md" || fail "the $gate case changed the work list or its captain hold"
  done
  pass "fm-control relaunch: a captain-held task's relaunch never reads the gate and behaves exactly as with no gate, low included, and its hold is untouched"
}

test_a_low_limits_gate_refuses_a_claude_relaunch_before_touching_the_agent
test_despite_limits_relaunches_under_a_low_gate_without_reading_it
test_fm_spawn_relaunch_is_not_gated
test_an_ok_or_unknown_limits_gate_relaunches_as_today
test_a_relaunch_off_claude_is_not_gated_and_one_onto_claude_is
test_a_captain_held_task_relaunches_exactly_as_today_beside_the_gate
