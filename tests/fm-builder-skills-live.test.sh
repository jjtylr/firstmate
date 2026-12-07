#!/usr/bin/env bash
# Live guard for the skills a builder starts with (bin/fm-builder-skills-lib.sh).
# For each installed harness (Claude, Pi) it launches a builder through the real
# bin/fm-spawn.sh into throwaway checkouts shaped like a planning-heavy project
# and a UI project, with an unwanted user skill (and, for Claude, an installed
# plugin) planted in a throwaway config. It then starts the real harness with
# exactly the arguments the launch gave it, stopping before any prompt is sent
# (Claude: `-p /context`; Pi: one RPC `get_commands`), and checks the skills it
# lists equal the inventory's list. On Pi it also starts the launch in a private
# pseudo-terminal in the fresh, untrusted checkout and checks that the
# interactive composer appears without a project-trust question. No model call is made, so the guard runs by default where
# the tools are installed; FM_BUILDER_SKILLS_LIVE=0 turns it off.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate default-on FM_BUILDER_SKILLS_LIVE jq git script

HARNESSES=()
for h in claude pi; do
  if command -v "$h" >/dev/null 2>&1; then
    HARNESSES+=("$h")
  else
    printf '# %s absent: not checked\n' "$h"
  fi
done
if [ "${#HARNESSES[@]}" -eq 0 ]; then
  [ "${FM_BUILDER_SKILLS_LIVE:-${FM_LIVE:-}}" != 1 ] || fail "FM_BUILDER_SKILLS_LIVE was requested but neither claude nor pi is installed"
  printf 'skip: live: claude and pi absent\n'
  exit 0
fi

TMP_ROOT=$(fm_test_tmproot fm-builder-skills-live)
INVENTORY="$ROOT/tests/fixtures/builder-skills.toml"
SHARED="$TMP_ROOT/shared-skills"
export FM_BUILDER_SHARED_SKILLS_DIR="$SHARED"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
# shellcheck source=bin/fm-board-lib.sh
. "$ROOT/bin/fm-board-lib.sh"
# shellcheck source=bin/fm-builder-skills-lib.sh
. "$ROOT/bin/fm-builder-skills-lib.sh"

skill_folder() {  # <dir> <name>
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: a test skill\n---\nbody\n' "$2" > "$1/$2/SKILL.md"
}
for s in gh-axi no-mistakes; do skill_folder "$SHARED" "$s"; done

# A throwaway Claude config holding an unwanted user skill and an installed
# plugin with a skill of its own, both set up with Claude's own local commands.
CLAUDE_CFG="$TMP_ROOT/claude-config"
if [[ " ${HARNESSES[*]} " == *" claude "* ]]; then
  mkdir -p "$CLAUDE_CFG/skills" "$TMP_ROOT/market/.claude-plugin" "$TMP_ROOT/market/planted/.claude-plugin"
  skill_folder "$CLAUDE_CFG/skills" user-extra
  printf '{"name":"planted","version":"1.0.0","description":"a test plugin"}\n' > "$TMP_ROOT/market/planted/.claude-plugin/plugin.json"
  skill_folder "$TMP_ROOT/market/planted/skills" planted-skill
  printf '{"name":"fmtest","owner":{"name":"test"},"plugins":[{"name":"planted","source":"./planted","description":"a test plugin"}]}\n' \
    > "$TMP_ROOT/market/.claude-plugin/marketplace.json"
  CLAUDE_CONFIG_DIR="$CLAUDE_CFG" fm_run_timed 120 claude plugin marketplace add "$TMP_ROOT/market" >/dev/null 2>&1 ||
    fail "claude $(claude --version 2>/dev/null): could not add the throwaway marketplace"
  CLAUDE_CONFIG_DIR="$CLAUDE_CFG" fm_run_timed 120 claude plugin install planted@fmtest >/dev/null 2>&1 ||
    fail "claude $(claude --version 2>/dev/null): could not install the throwaway plugin"
fi

# One launch: <harness> <project: bridge|ui-kit|unlisted> <mode>. Sets CASE_DIR, WT_DIR,
# HOME_DIR and ID, and leaves the recorded launch arguments in
# $CASE_DIR/arguments.
launch_builder() {
  local harness=$1 project=$2 mode=$3 dir proj s launch fakebin out
  dir="$TMP_ROOT/$harness-$project-$mode"
  CASE_DIR=$dir
  HOME_DIR="$dir/home"
  proj="$dir/$project"
  WT_DIR="$dir/wt"
  ID="live-$harness-$project-$mode"
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_test_spawn_home "$HOME_DIR" "$harness"
  fm_git_worktree "$proj" "$WT_DIR" "wt-$ID"
  git -C "$proj" config "url.$proj.origin.git.insteadOf" "git@github.com:acme/$project.git"
  git -C "$proj" remote set-url origin "git@github.com:acme/$project.git"
  if [ "$project" = bridge ]; then
    for s in to-spec to-tickets wayfinder grilling research; do skill_folder "$proj/.agents/skills" "$s"; done
    # A skill the model may use but no one types, which Claude's start record
    # leaves out and only /context shows.
    mkdir -p "$proj/.agents/skills/hidden-planner"
    printf -- '---\nname: hidden-planner\ndescription: a test skill\nuser-invocable: false\n---\nbody\n' > "$proj/.agents/skills/hidden-planner/SKILL.md"
  elif [ "$project" = ui-kit ]; then
    for s in bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize impeccable turborepo; do skill_folder "$proj/.agents/skills" "$s"; done
  else
    for s in repo-check repo-style impeccable; do skill_folder "$proj/.agents/skills" "$s"; done
  fi
  mkdir -p "$proj/.claude"
  ln -s ../.agents/skills "$proj/.claude/skills"
  printf '# %s\n' "$project" > "$proj/AGENTS.md"
  git -C "$proj" add -A
  git -C "$proj" -c user.name=t -c user.email=t@t commit -qm skills
  git -C "$proj" push -q origin HEAD
  mkdir -p "$dir/inv-repo/config" "$dir/board"
  git -C "$dir/inv-repo" init -q -b main
  cp "$INVENTORY" "$dir/inv-repo/config/builder-skills.toml"
  git -C "$dir/inv-repo" add -A && git -C "$dir/inv-repo" -c user.name=t -c user.email=t@t commit -qm inventory
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\n' "$dir/board/calls" > "$dir/board.sh"
  chmod +x "$dir/board.sh"
  printf 'inventory-checkout=%s\nboard=%s\nalert-project=fleet\n' "$dir/inv-repo" "$dir/board.sh" > "$HOME_DIR/config/builder-skills"
  # The Pi user skills live under the throwaway HOME the launch runs with.
  mkdir -p "$HOME_DIR/user-home/.pi/agent/skills" "$HOME_DIR/user-home/.agents/skills"
  skill_folder "$HOME_DIR/user-home/.pi/agent/skills" user-extra
  skill_folder "$HOME_DIR/user-home/.agents/skills" user-agents-extra
  fm_test_spawn_brief "$HOME_DIR" "$ID"
  out=$(FM_TEST_CLAUDE_CONFIG_DIR=$([ "$harness" = claude ] && printf '%s' "$CLAUDE_CFG") FM_FAKE_LAUNCH_LOG="$dir/launch.log" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$fakebin" "$ID" "$proj" --mode "$mode" --yolo off) ||
    fail "$harness $project $mode: the real launch failed: $out"
  [ ! -s "$dir/board/calls" ] || fail "$harness $project $mode: the launch raised an alert: $(cat "$dir/board/calls")"
  launch=$(fm_test_launch_unframe "$(cat "$dir/launch.log")")
  mkdir -p "$dir/runbin"
  fm_test_argument_recorder "$dir/runbin/$harness"
  # Pi's launch names the executable it resolved; the recorder takes its place.
  launch=${launch//"$(shell_quote_path "$(command -v "$harness")")"/"$dir/runbin/$harness"}
  FM_TEST_ARGUMENTS="$dir/arguments" PATH="$dir/runbin:$fakebin:$PATH" HOME="$HOME_DIR/user-home" bash -c "$launch" ||
    fail "$harness $project $mode: could not run the launch command"
  [ -s "$dir/arguments/count" ] || fail "$harness $project $mode: the launch did not start the harness"
}

shell_quote_path() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

# launch_arguments: the arguments the launch gave the harness, without the
# last one, which is the prompt.
launch_arguments() {
  local n count
  count=$(cat "$CASE_DIR/arguments/count")
  LAUNCH_ARGS=()
  for ((n = 1; n < count; n++)); do LAUNCH_ARGS+=("$(cat "$CASE_DIR/arguments/$n")"); done
}

expected_skills() {  # <project> <mode>
  {
    printf 'gh-axi\n'
    [ "$2" != no-mistakes ] || printf 'no-mistakes\n'
    [ "$1" != ui-kit ] || printf '%s\n' bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize
    [ "$1" != unlisted ] || printf '%s\n' repo-check repo-style
  } | LC_ALL=C sort
}

check_claude() {  # <project> <mode>
  local project=$1 mode=$2 got want
  launch_builder claude "$project" "$mode"
  launch_arguments
  ( cd "$WT_DIR" && CLAUDE_CONFIG_DIR="$CLAUDE_CFG" HOME="$HOME_DIR/user-home" \
    fm_run_timed 120 claude "${LAUNCH_ARGS[@]}" -p /context --output-format stream-json --verbose --no-session-persistence ) \
    < /dev/null > "$CASE_DIR/probe.jsonl" 2>&1 || true
  grep -q '"subtype":"init"' "$CASE_DIR/probe.jsonl" ||
    fail "claude $(claude --version): the launch's own arguments did not start: $(head -c 400 "$CASE_DIR/probe.jsonl")"
  got=$(fm_builder_probe_skills claude "$CASE_DIR/probe.jsonl" "$ID")
  want=$(expected_skills "$project" "$mode")
  [ "$got" = "$want" ] ||
    fail "claude $(claude --version): a $project $mode builder lists"$'\n'"$got"$'\n'"and the inventory gives"$'\n'"$want"
  jq -e 'select(.subtype == "init") | [.plugins[] | select(.name == "planted")] | length == 0' "$CASE_DIR/probe.jsonl" >/dev/null ||
    fail "claude $(claude --version): the planted plugin still loads for a $project builder"
  printf 'ok - live: claude %s: a %s %s builder lists exactly %s\n' "$(claude --version | awk '{ print $1 }')" "$project" "$mode" "$(printf '%s' "$got" | tr '\n' ' ')"
}

check_pi() {  # <project> <mode>
  local project=$1 mode=$2 got want screen rc shell_cmd
  local -a terminal
  launch_builder pi "$project" "$mode"
  launch_arguments
  ( cd "$WT_DIR" && printf '%s\n' '{"type":"get_commands","id":"live"}' |
    HOME="$HOME_DIR/user-home" fm_run_timed 60 pi "${LAUNCH_ARGS[@]}" --mode rpc --no-session ) > "$CASE_DIR/probe.jsonl" 2>&1 || true
  grep -q '"type":"response"' "$CASE_DIR/probe.jsonl" ||
    fail "pi $(pi --version): the launch's own arguments did not answer: $(head -c 400 "$CASE_DIR/probe.jsonl")"
  got=$(fm_builder_probe_skills pi "$CASE_DIR/probe.jsonl")
  want=$(expected_skills "$project" "$mode")
  [ "$got" = "$want" ] ||
    fail "pi $(pi --version): a $project $mode builder lists"$'\n'"$got"$'\n'"and the inventory gives"$'\n'"$want"
  # The same launch, interactive, in the fresh untrusted checkout: no trust
  # question. Stopped after a few seconds; no prompt is sent.
  screen="$CASE_DIR/screen"
  if [ "$(uname -s)" = Linux ]; then
    printf -v shell_cmd '%q ' pi "${LAUNCH_ARGS[@]}"
    terminal=(script -q -c "$shell_cmd" /dev/null)
  else
    terminal=(script -q /dev/null pi "${LAUNCH_ARGS[@]}")
  fi
  # Keep the input pipe open without sending bytes. Capture script's stdout;
  # the transcript file may not be flushed when the timeout kills script.
  rc=0
  ( cd "$WT_DIR" && sleep 11 | HOME="$HOME_DIR/user-home" TERM=xterm-256color SHELL="$(command -v bash)" \
    fm_run_timed 10 "${terminal[@]}" ) > "$screen.raw" 2>&1 || rc=$?
  perl -pe 's/\e\[[0-9;?]*[A-Za-z]//g; s/\e\][^\a]*\a//g' "$screen.raw" > "$screen"
  ! grep -q 'Trust project folder' "$screen" ||
    fail "pi $(pi --version): a $project builder in a fresh checkout stopped at the project-trust question"
  [ "$rc" = 124 ] || fail "pi $(pi --version): $project interactive start exited before the observation window (exit $rc)"
  # The startup key hints and context-usage footer are separate TUI signals.
  grep -Eq 'escape interrupt|[0-9]+\.[0-9]+%/[0-9]' "$screen" ||
    fail "pi $(pi --version): $project did not reach an interactive composer"
  printf 'ok - live: pi %s: a %s %s builder lists exactly %s and starts without the trust question\n' "$(pi --version)" "$project" "$mode" "$(printf '%s' "$got" | tr '\n' ' ')"
}

check_drift_probe() {
  local harness=$1 out expected
  printf 'Build shape: session by session\nSkills: impeccable\n' > "$CASE_DIR/drift-spec.md"
  out=$(FM_HOME="$HOME_DIR" HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR="$CLAUDE_CFG" \
    "$ROOT/bin/fm-spawn.sh" --builder-probe "$INVENTORY" "$CASE_DIR/drift-spec.md" \
    live-drift "$CASE_DIR/ui-kit" --mode direct-PR --yolo off --harness "$harness") ||
    fail "$harness $("$harness" --version): the drift launch failed"
  expected=$({ expected_skills ui-kit direct-PR; printf 'impeccable\n'; } | LC_ALL=C sort)
  assert_equals "$expected" "$(jq -r .skills <<< "$out")" "$harness: drift reads the requested skill from the delivered spec"
  assert_contains "$(jq -r .brief <<< "$out")" 'Base rules for every task:' "$harness: drift gets the launch brief"
  assert_equals '' "$(jq -r .tools <<< "$out")" "$harness: drift sees no account-service tools"
  pass "$harness $("$harness" --version): the real pre-prompt drift launch matches the inventory"
}

for h in "${HARNESSES[@]}"; do
  check_"$h" bridge direct-PR
  check_"$h" ui-kit no-mistakes
  check_drift_probe "$h"
  check_"$h" unlisted direct-PR
  check_"$h" unlisted no-mistakes
done
pass "fm-builder-skills live: every installed harness, launched as a builder, lists exactly the skills the inventory gives it"
fm_test_cleanup
