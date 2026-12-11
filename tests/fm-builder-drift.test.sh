#!/usr/bin/env bash
# Behavior tests for bin/fm-builder-drift.sh, the daily check that every home's
# builders start with the four base rules, only the skills the inventory gives
# them, and no Claude account-service tools. The homes are throwaway folders
# holding a project clone and the fixture inventory
# (tests/fixtures/builder-skills.toml); Claude, Pi, ssh, and the Bridge board
# are stand-ins, and each probe goes through the real spawn configuration.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-builder-drift)
DRIFT="$ROOT/bin/fm-builder-drift.sh"
FAKEBIN="$TMP_ROOT/bin"
SHARED="$TMP_ROOT/shared-skills"
BOARD_LOG="$TMP_ROOT/board.log"
SSH_LOG="$TMP_ROOT/ssh.log"
mkdir -p "$FAKEBIN"

skill_folder() {  # <dir> <name>
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: a test skill\n---\nbody\n' "$2" > "$1/$2/SKILL.md"
}
skill_folder "$SHARED" gh-axi
skill_folder "$SHARED" no-mistakes

# The inventory's repository, read from its main as every home reads it.
INV_REPO="$TMP_ROOT/inv-repo"
mkdir -p "$INV_REPO/config"
git -C "$INV_REPO" init -q -b main
cp "$ROOT/tests/fixtures/builder-skills.toml" "$INV_REPO/config/builder-skills.toml"
git -C "$INV_REPO" add -A
git -C "$INV_REPO" -c user.name=t -c user.email=t@t commit -qm inventory

cat > "$FAKEBIN/board" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_BOARD_LOG"
SH

# Claude: shows every skill it was offered - the user's, a plugin's, the
# checkout's, and the handed ones - less those the launch settings turn off;
# $FM_TEST_STICKY stays on whatever the settings say, as a skill a harness
# update starts loading would. $FM_TEST_CLAUDE_TOOLS are its tools.
cat > "$FAKEBIN/claude" <<'SH'
#!/usr/bin/env bash
settings='{}' hand= context=no channel=no
if [ "$*" = 'auth status' ]; then exit 0; fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --settings) settings=$2; shift ;;
    --add-dir) if [ -d "$2/.claude/skills" ]; then hand=$2; fi; shift ;;
    --append-system-prompt) channel=yes; shift ;;
    -p) [ "$2" = /context ] || exit 11; context=yes; shift ;;
  esac
  shift
done
[ "$context" = yes ] || exit 12
if [ "${FM_TASK_ID:-}" = fm-drift-probe ]; then
  [ "$channel" = yes ] && [ "$PWD" = "$FM_HOME/checkout" ] &&
    [ -d "$FM_TASK_INBOX" ] && [ -z "${CLAUDE_CONFIG_DIR+x}" ] || exit 13
fi
skills="user-extra planted:planted-skill"
for d in .agents/skills/*/ "$hand"/.claude/skills/*/; do [ -f "$d/SKILL.md" ] && skills="$skills $(basename "$d")"; done
[ -z "${FM_TEST_STICKY:-}" ] || skills="$skills $FM_TEST_STICKY"
jq -cn --arg skills "$skills" --argjson settings "$settings" --arg sticky "${FM_TEST_STICKY:-}" --arg tools "Bash Read ${FM_TEST_CLAUDE_TOOLS:-}" '
  ($settings.skillOverrides // {}) as $off
  | {type: "system", subtype: "init",
     skills: [$skills | split(" ")[] | select(. != "") | select(. == $sticky or ($off[.] != "off"))] | unique,
     plugins: (if ($settings.enabledPlugins // {})["planted@market"] == false then []
               else [{name: "planted", path: "/plugins/planted", source: "planted@market"}] end),
     tools: ([$tools | split(" ")[] | select(. != "")] +
       (if $settings.disableAllHooks == true and $settings.disableClaudeAiConnectors != true
         then ["mcp__claude_ai_Test__list"] else [] end))}'
jq -cn '{type: "result", result: "## Context Usage\n"}'
SH

# Pi: lists the skills its --skill flags name, and $FM_TEST_PI_STICKY besides.
cat > "$FAKEBIN/pi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --help ]; then
  printf '%s\n' '  --skill <path>  Load a skill' '  --no-skills  Disable skills' '  --no-approve  Ignore project-local files'
  exit 0
fi
names=
while [ "$#" -gt 0 ]; do
  case "$1" in --skill) names="$names $(basename "$2")"; shift ;; esac
  shift
done
IFS= read -r request
[ "$request" = '{"type":"get_commands","id":"fm-builder-skills"}' ] || exit 11
[ "${FM_TASK_ID:-}" = fm-drift-probe ] && [ "$PWD" = "$FM_HOME/checkout" ] || exit 12
[ -z "${FM_TEST_PI_STICKY:-}" ] || names="$names $FM_TEST_PI_STICKY"
jq -cn --arg names "$names" '{type: "response", id: "fm-builder-skills", success: true,
  data: {commands: [$names | split(" ")[] | select(. != "") | {name: ("skill:" + .), source: "skill"}]}}'
SH

# ssh: runs the probe of $FM_TEST_REMOTE_HOME as the remote's login shell
# would, from that home's own copy of the script; down when $FM_TEST_SSH_DOWN.
cat > "$FAKEBIN/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_SSH_LOG"
if [ -n "${FM_TEST_SSH_DOWN:-}" ]; then
  echo 'ssh: connect to host stojack port 22: Operation timed out' >&2
  exit 255
fi
cmd=${*: -1}
case "$cmd" in "zsh -lc "*) ;; *) echo "not a login shell: $cmd" >&2; exit 1 ;; esac
# The login shell gets one quoted command string, as a remote sshd hands it on.
eval "set -- ${cmd#zsh -lc }"
bash -c "$1"
SH
chmod +x "$FAKEBIN"/*

# make_home <dir>: a home with the inventory configured and one clone of the
# ui-kit project, whose checkout holds its own skills and two the inventory
# leaves out.
make_home() {
  local home=$1 proj=$1/projects/ui-kit s
  mkdir -p "$home/config" "$home/state" "$home/data"
  printf 'ordinary\n' > "$home/config/claude-account"
  printf 'inventory-checkout=%s\nboard=%s\nalert-project=fleet\n' "$INV_REPO" "$FAKEBIN/board" > "$home/config/builder-skills"
  mkdir -p "$proj"
  git -C "$proj" init -q -b main
  git -C "$proj" remote add origin git@github.com:acme/ui-kit.git
  for s in bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize impeccable turborepo; do skill_folder "$proj/.agents/skills" "$s"; done
  git -C "$proj" add -A
  git -C "$proj" -c user.name=t -c user.email=t@t commit -qm skills
}
MAIN="$TMP_ROOT/main"
DPZ="$TMP_ROOT/dpz"
REMOTE="$TMP_ROOT/remote"
make_home "$MAIN"
make_home "$DPZ"
make_home "$REMOTE"
# Use wrappers so each probe runs the fixture's tracked code via its real path.
for home in "$MAIN" "$DPZ" "$REMOTE"; do
  mkdir -p "$home/bin"
  cat > "$home/bin/assert-probe-environment" <<'SH'
for override in FM_ROOT_OVERRIDE FM_CONFIG_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE; do
  if [ -n "${!override+x}" ]; then
    echo "probe inherited $override" >&2
    exit 1
  fi
done
SH
  printf '#!/usr/bin/env bash\n. %q\nexec %q "$@"\n' "$home/bin/assert-probe-environment" "$DRIFT" > "$home/bin/fm-builder-drift.sh"
  chmod +x "$home/bin/fm-builder-drift.sh"
done
# The remote home runs its own copy of the script; an older one, whose role
# contract lacks the first rule, when $FM_TEST_REMOTE_OLD is set.
mkdir -p "$REMOTE/bin"
cat > "$REMOTE/bin/fm-builder-drift.sh" <<SH
#!/usr/bin/env bash
. "$REMOTE/bin/assert-probe-environment"
if [ -n "\${FM_TEST_REMOTE_OLD:-}" ]; then
  "$DRIFT" "\$@" | jq -c '.rules |= .[1:]'
elif [ -n "\${FM_TEST_REMOTE_DROP_ROW:-}" ]; then
  "$DRIFT" "\$@" | jq -c '.builders |= .[1:]'
elif [ -n "\${FM_TEST_REMOTE_WRONG_EXPECTED:-}" ]; then
  "$DRIFT" "\$@" | jq -c '.builders[] |= (.expected -= ["council"] | .skills -= ["council"])'
else
  exec "$DRIFT" "\$@"
fi
SH
chmod +x "$REMOTE/bin/fm-builder-drift.sh"

homes() {  # <line>...: the main home's config/builder-drift
  printf '%s\n' '# homes the drift check reads' "$@" > "$MAIN/config/builder-drift"
}
ALL=("main $MAIN" "dpz $DPZ" "stojack ssh:stojack:$REMOTE")

run_drift() {  # sets OUT and RC
  : > "$BOARD_LOG"
  OUT=$(PATH="$FAKEBIN:$PATH" FM_HOME="$MAIN" FM_BUILDER_SHARED_SKILLS_DIR="$SHARED" FM_BUILDER_SKILLS_CLAUDE="$FAKEBIN/claude" \
    FM_BUILDER_DRIFT_SSH="$FAKEBIN/ssh" FM_TEST_BOARD_LOG="$BOARD_LOG" FM_TEST_SSH_LOG="$SSH_LOG" \
    "$DRIFT" run 2>&1)
  RC=$?
}

alerts() { grep -c . "$BOARD_LOG" 2>/dev/null || true; }

test_old_local_home_is_not_probed_with_the_checking_home_code() {
  local old="$TMP_ROOT/old"
  make_home "$old"
  homes "old $old"
  run_drift
  expect_code 1 "$RC" 'a missing local probe must not appear clean'
  assert_equals 1 "$(alerts)" 'a missing local probe raises one alert'
  assert_contains "$OUT" 'home old could not be checked' 'the report names the old home'
  assert_contains "$(< "$BOARD_LOG")" 'the home has no executable probe' 'the alert says what is missing'
  pass 'drift check: a local home must run its own probe'
}

test_clean_run_raises_nothing() {
  local h
  homes "${ALL[@]}"
  # Explicit homes must not inherit the checking process's overrides, even
  # after a remote login shell. The endpoint wrappers reject inherited names.
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$MAIN/state" FM_CONFIG_OVERRIDE="$MAIN/config" \
    FM_DATA_OVERRIDE="$MAIN/data" FM_PROJECTS_OVERRIDE="$MAIN/projects" \
    CLAUDE_CONFIG_DIR="$TMP_ROOT/wrong-ambient-account" run_drift
  expect_code 0 "$RC" "a clean run exits 0: $OUT"
  assert_equals 0 "$(alerts)" 'a clean run raises no alert'
  assert_equals '' "$(find "$MAIN/state" "$MAIN/data" "$DPZ/state" "$DPZ/data" "$REMOTE/state" "$REMOTE/data" -type f ! -name builder-skills.inventory.toml)" \
    'the probe leaves no live task records (only the inventory reader may update its cache)'
  assert_contains "$OUT" 'ok   ui-kit on claude: bklit-ui, council, gh-axi, no-mistakes, nucleo-customize, nucleo-icons, shadcn, unit-tests' \
    'Claude shows exactly the inventory'"'"'s skills'
  assert_contains "$OUT" 'ok   ui-kit on pi: bklit-ui, council, gh-axi, no-mistakes, nucleo-customize, nucleo-icons, shadcn, unit-tests' 'and so does Pi'
  for h in claude pi; do
    assert_contains "$OUT" "ok   ui-kit on $h: bklit-ui, council, gh-axi, impeccable, nucleo-customize, nucleo-icons, shadcn, unit-tests" \
      'the explicit direct-PR spec loads the requested skill without the pipeline skill'
  done
  assert_contains "$OUT" "home stojack (ssh:stojack:$REMOTE)" 'the remote home is checked'
  assert_contains "$(tail -n 1 "$SSH_LOG")" '-o BatchMode=yes -o ConnectTimeout=15 stojack zsh -lc' 'over ssh without a prompt, through a login shell'
  assert_contains "$OUT" 'clean: every home matches' 'and the run says so'
  pass 'drift check: a clean run raises nothing and prints every comparison'
}

# A home that routes work through dispatch rules refuses a spawn with no
# recorded resolution, and one with a pane backend records pane ids; the probe
# starts no task and no pane, so it needs neither.
test_probe_needs_no_dispatch_resolution_or_pane() {
  homes "main $MAIN"
  printf '{"rules":[],"default":{"harness":"claude"}}\n' > "$MAIN/config/crew-dispatch.json"
  printf 'herdr\n' > "$MAIN/config/backend"
  run_drift
  rm -f "$MAIN/config/crew-dispatch.json" "$MAIN/config/backend"
  expect_code 0 "$RC" "a home with dispatch rules and herdr is probed like any other: $OUT"
  assert_equals 0 "$(alerts)" 'and raises no alert'
  pass 'drift check: dispatch rules and a pane backend do not stop the probe'
}

test_extra_skill_raises_one_alert() {
  homes "dpz $DPZ"
  FM_TEST_STICKY=turborepo run_drift
  unset FM_TEST_STICKY
  expect_code 1 "$RC" 'a difference exits 1'
  assert_equals 1 "$(alerts)" 'one alert'
  assert_contains "$(cat "$BOARD_LOG")" "alert --project fleet --key builder-drift:dpz:extra:ui-kit:claude --state start --title Builder drift: dpz's claude builders of ui-kit have extra skills: turborepo" \
    'naming the skill, the project, the harness and the home'
  FM_TEST_PI_STICKY=council-extra run_drift
  unset FM_TEST_PI_STICKY
  assert_equals 1 "$(alerts)" 'one alert for Pi'
  assert_contains "$(cat "$BOARD_LOG")" "--title Builder drift: dpz's pi builders of ui-kit have extra skills: council-extra" 'naming Pi'
  pass 'drift check: an extra skill raises one alert, naming what and where'
}

test_missing_rule_raises_one_alert() {
  homes "${ALL[@]}"
  FM_TEST_REMOTE_OLD=1 run_drift
  unset FM_TEST_REMOTE_OLD
  expect_code 1 "$RC" 'a missing rule exits 1'
  assert_equals 1 "$(alerts)" 'one alert'
  assert_contains "$(cat "$BOARD_LOG")" "--key builder-drift:stojack:rule:" 'for the remote home'
  assert_contains "$(cat "$BOARD_LOG")" "--title Builder drift: stojack's builders lack the base rule \"A shared Mac." 'naming the rule and the home'
  pass 'drift check: a home whose role contract lacks a rule raises one alert'
}

test_account_tool_raises_one_alert() {
  homes "main $MAIN"
  FM_TEST_CLAUDE_TOOLS=mcp__claude_ai_Gmail__search_threads run_drift
  expect_code 1 "$RC" 'an account tool exits 1'
  assert_equals 1 "$(alerts)" 'one alert, from Claude alone'
  assert_contains "$(cat "$BOARD_LOG")" "--title Builder drift: main's claude builders of ui-kit have Claude account tools: mcp__claude_ai_Gmail__search_threads" \
    'naming the tool, the project, the harness and the home'
  # Other MCP tools are not compared.
  FM_TEST_CLAUDE_TOOLS=mcp__nucleo__search_icons run_drift
  expect_code 0 "$RC" "an MCP tool other than the account's services is not compared: $OUT"
  pass "drift check: a Claude account tool raises one alert; other MCP tools are not compared"
}

test_unreachable_home_raises_one_alert_and_retries_are_one() {
  local first second
  homes "${ALL[@]}"
  FM_TEST_SSH_DOWN=1 run_drift
  expect_code 1 "$RC" 'an unreachable home exits 1'
  assert_equals 1 "$(alerts)" 'one alert'
  assert_contains "$(cat "$BOARD_LOG")" '--title Builder drift: home stojack could not be checked' 'naming the home'
  assert_contains "$(cat "$BOARD_LOG")" 'ssh: connect to host stojack port 22: Operation timed out' 'and the first error line'
  assert_contains "$OUT" 'ok   ui-kit on claude' 'the other homes are still checked'
  first=$(sed -n 's/.* --id \(fm-[0-9a-f]*\).*/\1/p' "$BOARD_LOG")
  FM_TEST_SSH_DOWN=1 run_drift
  unset FM_TEST_SSH_DOWN
  second=$(sed -n 's/.* --id \(fm-[0-9a-f]*\).*/\1/p' "$BOARD_LOG")
  [ -n "$first" ] || fail 'the alert carried no sender id'
  assert_equals "$first" "$second" 'a retry the same day sends the same sender id, so the Bridge keeps one alert'
  pass 'drift check: an unreachable home raises one alert, and a retry the same day is the same alert'
}

test_incomplete_inputs_are_not_clean() {
  local empty="$TMP_ROOT/empty-home"
  homes
  run_drift
  expect_code 1 "$RC" 'empty config is not a clean run'
  assert_contains "$OUT" 'no homes configured' 'the report says the home list was empty'
  mkdir -p "$empty/bin" "$empty/config" "$empty/state"
  cp "$MAIN/bin/fm-builder-drift.sh" "$empty/bin/fm-builder-drift.sh"
  cp "$MAIN/config/builder-skills" "$empty/config/builder-skills"
  homes "empty $empty"
  run_drift
  expect_code 1 "$RC" 'no projects is not a clean run'
  assert_contains "$OUT" 'empty returned an incomplete builder matrix' 'the report names the home with no projects'
  homes "remote ssh:stojack:$REMOTE"
  FM_TEST_REMOTE_DROP_ROW=1 run_drift
  expect_code 1 "$RC" 'one missing result is not a clean run'
  assert_equals 1 "$(alerts)" 'the incomplete matrix raises one alert'
  assert_contains "$OUT" 'remote returned an incomplete builder matrix' 'the report names the missing coverage'
  mv "$MAIN/config/builder-skills" "$MAIN/config/builder-skills.saved"
  run_drift
  mv "$MAIN/config/builder-skills.saved" "$MAIN/config/builder-skills"
  expect_code 1 "$RC" 'no reference inventory is not a clean run'
  assert_contains "$OUT" 'no readable reference inventory' 'the report names the missing reference'
  pass 'drift check: empty or incomplete inputs cannot pass'
}

test_reference_skills_are_not_taken_from_the_probe() {
  homes "remote ssh:stojack:$REMOTE"
  FM_TEST_REMOTE_WRONG_EXPECTED=1 run_drift
  expect_code 1 "$RC" 'a remote cannot suppress a missing skill by changing its own expected list'
  assert_equals 2 "$(alerts)" 'the reference detects the missing skill on both harnesses'
  assert_contains "$OUT" "remote's claude builders of ui-kit lack skills: council" 'the named missing skill is compared against the reference'
  pass 'drift check: the reference inventory determines listed project skills'
}

test_daily_schedule_is_defined_not_installed() {
  local plist
  plist=$(HOME="$TMP_ROOT/user-home" FM_HOME="$MAIN" "$DRIFT" plist)
  assert_contains "$plist" '<string>dev.firstmate.builder-drift</string>' 'the LaunchAgent has its label'
  assert_contains "$plist" '<key>Hour</key><integer>7</integer>' 'and runs daily'
  assert_contains "$plist" "<key>FM_HOME</key><string>$MAIN</string>" 'for this home'
  [ ! -e "$TMP_ROOT/user-home/Library/LaunchAgents" ] || fail 'printing the schedule installed it'
  pass 'drift check: the daily schedule is printed, and only install installs it'
}

test_old_local_home_is_not_probed_with_the_checking_home_code
test_clean_run_raises_nothing
test_probe_needs_no_dispatch_resolution_or_pane
test_extra_skill_raises_one_alert
test_missing_rule_raises_one_alert
test_account_tool_raises_one_alert
test_unreachable_home_raises_one_alert_and_retries_are_one
test_incomplete_inputs_are_not_clean
test_reference_skills_are_not_taken_from_the_probe
test_daily_schedule_is_defined_not_installed
