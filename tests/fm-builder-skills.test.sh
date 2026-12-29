#!/usr/bin/env bash
# Behavior tests for the skills a builder starts with
# (bin/fm-builder-skills-lib.sh, applied by bin/fm-spawn.sh). The inventory is
# tests/fixtures/builder-skills.toml; the forge read, the Bridge board, and the
# Claude start-record probe are stand-ins, and every launch goes through the
# real bin/fm-spawn.sh with the fake pane the spawn suites use. The token-free
# check against the real harnesses is tests/fm-builder-skills-live.test.sh.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-builder-skills)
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

for name in gh-axi no-mistakes; do skill_folder "$SHARED" "$name"; done

# checkout <dir> <origin slug or -> <skill...>: a git checkout holding the
# skills the way the projects do, in .agents/skills with .claude/skills
# linking to it.
checkout() {
  local dir=$1 slug=$2 name
  shift 2
  mkdir -p "$dir/.agents/skills"
  git -C "$dir" init -q
  [ "$slug" = - ] || git -C "$dir" remote add origin "git@github.com:$slug.git"
  for name in "$@"; do skill_folder "$dir/.agents/skills" "$name"; done
  ln -s ../.agents/skills "$dir/.claude-skills-link"
  mkdir -p "$dir/.claude"
  mv "$dir/.claude-skills-link" "$dir/.claude/skills"
}

listed() {  # <list-text>: "skill <name>" and "missing <name>" lines, sorted
  printf '%s\n' "$1" | awk -F'\t' '$1 == "skill" || $1 == "missing" { print $1 " " $2 }' | LC_ALL=C sort
}

expect_list() {  # <what> <list-text> <expected lines...>
  local what=$1 got want
  got=$(listed "$2")
  shift 2
  want=$(printf '%s\n' "$@" | LC_ALL=C sort)
  [ "$got" = "$want" ] || fail "$what: the list is"$'\n'"$got"$'\n'"and should be"$'\n'"$want"
}

test_the_list_follows_the_inventory() {
  local d=$TMP_ROOT/lists out spec
  checkout "$d/bridge-work" acme/bridge to-spec wayfinder research
  checkout "$d/ui" acme/ui-kit bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize impeccable turborepo
  checkout "$d/garden-folder" acme/stash verify-viewer planner
  checkout "$d/edge" - impeccable
  checkout "$d/tools" acme/tools afk ahoy
  checkout "$d/ui-short" acme/ui-kit bklit-ui shadcn unit-tests council
  spec="$d/spec.md"
  printf 'Area: ui\nSkills: impeccable\n' > "$spec"

  out=$(fm_builder_skills_list "$INVENTORY" "$d/bridge-work" "$d/bridge-work" direct-PR /nonexistent) || fail "listing a listed project failed"
  expect_list "a listed project with no skills of its own (direct-PR)" "$out" "skill gh-axi"
  assert_contains "$out" $'project\tbridge' "the checkout should be matched by its origin remote"
  out=$(fm_builder_skills_list "$INVENTORY" "$d/bridge-work" "$d/bridge-work" no-mistakes /nonexistent)
  expect_list "the same project when the task runs the pipeline" "$out" "skill gh-axi" "skill no-mistakes"

  out=$(fm_builder_skills_list "$INVENTORY" "$d/ui" "$d/ui" direct-PR /nonexistent)
  expect_list "a listed project's own skills, without one it holds but does not list" "$out" \
    "skill bklit-ui" "skill shadcn" "skill unit-tests" "skill council" "skill nucleo-icons" "skill nucleo-customize" "skill gh-axi"
  out=$(fm_builder_skills_list "$INVENTORY" "$d/ui" "$d/ui" direct-PR "$spec")
  expect_list "a spec that names impeccable on its Skills line" "$out" \
    "skill bklit-ui" "skill shadcn" "skill unit-tests" "skill council" "skill nucleo-icons" "skill nucleo-customize" "skill gh-axi" "skill impeccable"
  printf '%s\n' "$out" | grep -qx $'skill\tbklit-ui\t'"$(cd "$d/ui/.agents/skills/bklit-ui" && pwd -P)" ||
    fail "a repository skill should come from the checkout's own .agents/skills"
  printf '%s\n' "$out" | grep -qx $'skill\tgh-axi\t'"$(cd "$SHARED/gh-axi" && pwd -P)" ||
    fail "a skill every builder gets should come from the shared folder"

  out=$(fm_builder_skills_list "$INVENTORY" "$d/garden-folder" "$d/garden-folder" direct-PR /nonexistent)
  expect_list "a project matched by its remote though its folder has another name" "$out" "skill verify-viewer" "skill gh-axi"
  out=$(fm_builder_skills_list "$INVENTORY" "$d/edge" "$d/edge" direct-PR /nonexistent)
  expect_list "a project matched by its folder name when it has no remote" "$out" "skill gh-axi"
  out=$(fm_builder_skills_list "$INVENTORY" "$d/tools" "$d/tools" direct-PR /nonexistent)
  expect_list "a project the inventory does not list" "$out" "skill afk" "skill ahoy" "skill gh-axi"
  assert_contains "$out" $'project\t\n' "an unlisted project should be reported as unlisted"
  out=$(fm_builder_skills_list "$INVENTORY" "$d/ui-short" "$d/ui-short" direct-PR /nonexistent)
  expect_list "listed skills with no folder" "$out" \
    "skill bklit-ui" "skill shadcn" "skill unit-tests" "skill council" "missing nucleo-icons" "missing nucleo-customize" "skill gh-axi"

  printf '[every]\nskills = ["gh-axi"]\nmystery = ["x"]\n' > "$d/bad.toml"
  if out=$(fm_builder_inventory_parse "$d/bad.toml"); then fail "an unknown key should not parse"; fi
  assert_contains "$out" "line 3" "a parse failure should name its line"
  pass "fm-builder-skills: a builder's list is its project's skills, the shared ones, the pipeline one for a no-mistakes task, and impeccable only on request; an unlisted project gets its own"
}

fake_board() {  # <path>: a board command that records each call
  cat > "$1" <<'SH'
#!/usr/bin/env bash
[ ! -e "$FM_TEST_BOARD_DIR/fail" ] || exit 1
printf '%s\n' "$*" >> "$FM_TEST_BOARD_DIR/calls"
SH
  chmod +x "$1"
}

test_inventory_read_is_one_bounded_try_then_the_last_good_copy() {
  local d=$TMP_ROOT/read home out rc gh start
  home="$d/home"
  mkdir -p "$home/config" "$home/state" "$d/board"
  export FM_TEST_BOARD_DIR="$d/board"
  fake_board "$d/board.sh"
  gh="$d/gh.sh"
  cat > "$gh" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$FM_TEST_GH_DIR/count" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$n" > "$FM_TEST_GH_DIR/count"
printf '%s\n' "$*" >> "$FM_TEST_GH_DIR/calls"
[ ! -f "$FM_TEST_GH_DIR/hang" ] || sleep 12
[ "$n" -gt "$(cat "$FM_TEST_GH_DIR/fails")" ] || exit 1
cat "$FM_TEST_GH_DIR/inventory"
SH
  chmod +x "$gh"
  export FM_BUILDER_SKILLS_GH="$gh" FM_TEST_GH_DIR="$d"
  cp "$INVENTORY" "$d/inventory"
  printf 'inventory-repo=acme/bridge\nboard=%s\nalert-project=fleet\n' "$d/board.sh" > "$home/config/builder-skills"

  # A good read replaces the last good copy and raises no alert.
  printf '0\n' > "$d/fails"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait); rc=$?
  expect_code 0 "$rc" "a good read should read the inventory: $out"
  [ "$out" = "$home/state/builder-skills.inventory.toml" ] || fail "the read should name the last good copy, got $out"
  cmp -s "$out" "$INVENTORY" || fail "the last good copy should hold what was read"
  [ "$(cat "$d/count")" = 1 ] || fail "the read should have been tried once, was $(cat "$d/count")"
  assert_contains "$(cat "$d/calls")" "repos/acme/bridge/contents/config/builder-skills.toml?ref=main" "the read should ask for main's copy"
  [ ! -s "$d/board/calls" ] || fail "a read that succeeds raises no alert"

  # A read that fails is not retried: the last good copy and one alert, with
  # the same sender id when it happens again the same day.
  rm -f "$d/count"
  printf '99\n' > "$d/fails"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait); rc=$?
  expect_code 0 "$rc" "a failing read with a last good copy should go on: $out"
  [ "$out" = "$home/state/builder-skills.inventory.toml" ] || fail "a failing read should use the last good copy"
  [ "$(cat "$d/count")" = 1 ] || fail "a failing read should be tried once, was $(cat "$d/count")"
  [ "$(wc -l < "$d/board/calls" | tr -d ' ')" = 1 ] || fail "a failing read should raise exactly one alert: $(cat "$d/board/calls")"
  assert_contains "$(cat "$d/board/calls")" "alert --project fleet --key builder-skills:inventory --state start" "the alert should name its key"
  fm_builder_inventory_read "$home/config" "$home/state" wait >/dev/null
  [ "$(awk '{ print $NF }' "$d/board/calls" | sort -u | wc -l | tr -d ' ')" = 1 ] ||
    fail "a second alert the same day should send the same sender id: $(cat "$d/board/calls")"

  # A call that hangs is stopped at the read timeout.
  : > "$d/hang"
  : > "$d/board/calls"
  start=$SECONDS
  out=$(FM_BUILDER_SKILLS_READ_TIMEOUT=2 fm_builder_inventory_read "$home/config" "$home/state" wait) || fail 'a hung read should use the cache'
  [ "$((SECONDS - start))" -lt 8 ] || fail 'a hung forge invocation escaped its two-second read timeout'
  cmp -s "$out" "$INVENTORY" || fail 'a hung read must not replace the cached inventory'
  [ "$(wc -l < "$d/board/calls" | tr -d ' ')" = 1 ] || fail 'a hung read with a cache should raise one alert'
  rm -f "$d/hang"

  # A read that does not parse counts as a failed read.
  printf 'nonsense\n' > "$d/inventory"
  printf '0\n' > "$d/fails"
  : > "$d/board/calls"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait)
  cmp -s "$out" "$INVENTORY" || fail "an inventory that does not parse should not replace the last good copy"
  assert_contains "$(cat "$d/board/calls")" "does not parse" "the alert should say the inventory does not parse"

  # No copy at all: stop.
  rm -f "$home/state/builder-skills.inventory.toml"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait); rc=$?
  expect_code 2 "$rc" "with no copy at all the read should stop: $out"
  assert_contains "$out" $'builder-skills-inventory\t' "the stop should name its decision"

  # A checkout is read from main, never from its working copy.
  git -C "$d" init -q -b main inv-repo
  mkdir -p "$d/inv-repo/config"
  cp "$INVENTORY" "$d/inv-repo/config/builder-skills.toml"
  git -C "$d/inv-repo" add -A && git -C "$d/inv-repo" -c user.name=t -c user.email=t@t commit -qm inventory
  printf 'not committed\n' > "$d/inv-repo/config/builder-skills.toml"
  printf 'inventory-checkout=%s\n' "$d/inv-repo" > "$home/config/builder-skills"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait) || fail "a checkout read failed: $out"
  cmp -s "$out" "$INVENTORY" || fail "a checkout should be read from main, not its working copy"

  # Once a checkout has a GitHub origin, this home's stale refs cannot mask
  # changes to the upstream inventory or a forge outage.
  git -C "$d/inv-repo" remote add origin https://github.com/acme/bridge.git
  git -C "$d/inv-repo" update-ref refs/remotes/origin/main HEAD
  printf '[every]\nskills = ["new-upstream-skill"]\n' > "$d/inventory"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" fresh) || fail "upstream read failed: $out"
  cmp -s "$out" "$d/inventory" || fail 'the stale local main hid the new upstream inventory'
  [ "$(git -C "$d/inv-repo" show refs/remotes/origin/main:config/builder-skills.toml)" = "$(< "$INVENTORY")" ] || fail 'the read changed the tracking ref'
  printf '99\n' > "$d/fails"
  out=$(fm_builder_inventory_read "$home/config" "$home/state" fresh); rc=$?
  expect_code 2 "$rc" 'a strict drift read cannot succeed from cache'
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait) || fail 'a builder should use the last known upstream copy'
  cmp -s "$out" "$d/inventory" || fail 'fallback must use the last upstream copy, not stale local refs'
  unset FM_BUILDER_SKILLS_GH FM_TEST_GH_DIR FM_TEST_BOARD_DIR
  pass "fm-builder-skills: the forge read is one bounded try, then the last good copy is used with one alert; with no copy the start stops; a checkout is read from main"
}

test_gh_without_a_login_on_a_checkout_home_uses_the_cached_copy() {
  local d=$TMP_ROOT/nologin home out rc start
  home="$d/home"
  mkdir -p "$home/config" "$home/state" "$d/board"
  export FM_TEST_BOARD_DIR="$d/board"
  fake_board "$d/board.sh"
  # A checkout whose GitHub origin names the inventory, and a gh that is not logged in.
  git -C "$d" init -q -b main inv-repo
  git -C "$d/inv-repo" remote add origin https://github.com/acme/bridge.git
  cat > "$d/gh.sh" <<'SH'
#!/usr/bin/env bash
echo 'To get started with GitHub CLI, please run:  gh auth login' >&2
exit 4
SH
  chmod +x "$d/gh.sh"
  export FM_BUILDER_SKILLS_GH="$d/gh.sh"
  printf 'inventory-checkout=%s\nboard=%s\nalert-project=fleet\n' "$d/inv-repo" "$d/board.sh" > "$home/config/builder-skills"

  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait); rc=$?
  expect_code 2 "$rc" "with no login and no copy the read should stop: $out"
  [ ! -s "$d/board/calls" ] || fail "a stop with no copy raises no alert"

  cp "$INVENTORY" "$home/state/builder-skills.inventory.toml"
  start=$SECONDS
  out=$(fm_builder_inventory_read "$home/config" "$home/state" wait); rc=$?
  expect_code 0 "$rc" "with no login the read should fall back to the cached copy: $out"
  [ "$out" = "$home/state/builder-skills.inventory.toml" ] || fail "the fallback should name the cached copy, got $out"
  [ "$((SECONDS - start))" -lt 8 ] || fail 'a gh with no login should not hold the start'
  [ "$(wc -l < "$d/board/calls" | tr -d ' ')" = 1 ] || fail "the fallback should raise exactly one alert: $(cat "$d/board/calls")"
  assert_contains "$(cat "$d/board/calls")" "builder-skills:inventory" "the alert should name the inventory failure"
  unset FM_BUILDER_SKILLS_GH FM_TEST_BOARD_DIR
  pass "fm-builder-skills: a gh with no login on a home with a checkout falls back to the cached copy with one alert, without waiting"
}

# The spawn world for one launch: a home whose config names the inventory, a
# project whose remote and skills are the ui-kit's, and stand-ins for the board
# and Claude's start-record probe.
spawn_world() {  # <name> <harness> [no-config]
  local name=$1 harness=$2 dir
  dir="$TMP_ROOT/$name"
  CASE_DIR=$dir
  HOME_DIR="$dir/home"
  PROJ_DIR="$dir/project"
  WT_DIR="$dir/wt"
  LAUNCH_LOG="$dir/launch.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_test_spawn_home "$HOME_DIR" "$harness"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  # The remote reads as the ui-kit's while every fetch still reaches the local
  # origin the fixture made.
  git -C "$PROJ_DIR" config "url.$PROJ_DIR.origin.git.insteadOf" git@github.com:acme/ui-kit.git
  git -C "$PROJ_DIR" remote set-url origin git@github.com:acme/ui-kit.git
  # The skills are on the project's main, where the launch starts the task.
  for s in bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize impeccable turborepo; do
    skill_folder "$PROJ_DIR/.agents/skills" "$s"
  done
  mkdir -p "$PROJ_DIR/.claude"
  ln -s ../.agents/skills "$PROJ_DIR/.claude/skills"
  git -C "$PROJ_DIR" add -A
  git -C "$PROJ_DIR" -c user.name=t -c user.email=t@t commit -qm skills
  git -C "$PROJ_DIR" push -q origin HEAD
  mkdir -p "$dir/board" "$dir/inv-repo/config"
  fake_board "$dir/board.sh"
  git -C "$dir/inv-repo" init -q -b main
  cp "$INVENTORY" "$dir/inv-repo/config/builder-skills.toml"
  git -C "$dir/inv-repo" add -A && git -C "$dir/inv-repo" -c user.name=t -c user.email=t@t commit -qm inventory
  [ "${3:-}" = no-config ] ||
    printf 'inventory-checkout=%s\nboard=%s\nalert-project=fleet\n' "$dir/inv-repo" "$dir/board.sh" > "$HOME_DIR/config/builder-skills"
  cat > "$dir/probe.sh" <<'SH'
#!/usr/bin/env bash
{ pwd -P; printf '%s\n' "$@"; } > "$FM_TEST_PROBE_DIR/call"
[ ! -e "$FM_TEST_PROBE_DIR/fail" ] || exit 1
printf '%s\n' '{"type":"system","subtype":"hook_started"}'
jq -cn --arg skills "$FM_TEST_PROBE_SKILLS" '{type: "system", subtype: "init",
  skills: ($skills | split(" ")),
  plugins: [{name: "planted", path: "/plugins/planted", source: "planted@market"},
            {name: "cc-plugin-verbs", path: "builtin", source: "cc-plugin-verbs@builtin"}],
  tools: ["Bash", "Read"]}'
# /context's Skills table also shows skills the start record leaves out, and
# a handed skill whose name another skill uses as <data folder>:<skill>.
# A skill folder in the user's own Claude skills folder is listed with source User.
user=
for f in "$FM_TEST_PROBE_DIR"/user-home/.claude/skills/*/SKILL.md; do
  [ -f "$f" ] || continue
  n=${f%/SKILL.md}
  user="$user| ${n##*/} | User | ~5 |\n"
done
jq -cn --arg user "$user" --arg hand "${FM_TEST_PROBE_HAND:-}" --arg shadow "${FM_TEST_PROBE_SHADOW:-}" '{type: "result", total_cost_usd: 0,
  result: ("## Context Usage\n\n### Skills\n\n| Skill | Source | Tokens |\n|-------|--------|--------|\n"
    + "| hidden-planner | Project | ~10 |\n| keybindings-help | Built-in | ~80 |\n| bklit-ui | Project | ~100 |\n"
    + (if $hand == "" then "" else "| " + $hand + ":gh-axi | Project | ~5 |\n" end)
    + (if $shadow == "" then "" else "| " + $shadow + " | User | ~5 |\n" end)
    + $user
    + "\n### Memory Files\n\n| Type | Path | Tokens |\n|------|------|--------|\n| User | /x | 1 |\n")}'
SH
  chmod +x "$dir/probe.sh"
  cat > "$FAKEBIN_DIR/pi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --help ]; then
  if [ -e "$FM_TEST_PROBE_DIR/old-pi" ]; then
    printf '%s\n' 'Options: --help --tui-mode <mode> --approve'
  else
    printf '%s\n' 'Options: --help --tui-mode <mode> --approve' '  --skill <path>  Load a skill' '  --no-skills, -ns  Disable skills' '  --no-approve, -na  Ignore project-local files'
  fi
fi
exit 0
SH
  chmod +x "$FAKEBIN_DIR/pi"
  export FM_BUILDER_SKILLS_CLAUDE="$dir/probe.sh" FM_TEST_PROBE_DIR="$dir" FM_TEST_BOARD_DIR="$dir/board"
  export FM_TEST_PROBE_SKILLS="user-extra planted:planted-skill turborepo bklit-ui shadcn unit-tests council nucleo-icons nucleo-customize gh-axi plugin-authoring"
}

spawn_task() {  # <id> <spawn args...>
  local id=$1
  shift
  fm_test_spawn_brief "$HOME_DIR" "$id"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" "$@"
}

# run_launch <harness>: run the launch command the pane was given, with a
# stand-in harness that records each argument it gets.
run_launch() {
  local harness=$1 launch
  launch=$(fm_test_launch_unframe "$(cat "$LAUNCH_LOG")")
  [ -n "$launch" ] || fail "the spawn typed no launch command"
  # Pi's launch names the executable it resolved, the stand-in in the fake
  # bin, so the recorder takes its place for this one run.
  mkdir -p "$CASE_DIR/runbin"
  fm_test_argument_recorder "$CASE_DIR/runbin/$harness"
  [ ! -e "$FAKEBIN_DIR/$harness" ] || cp -p "$FAKEBIN_DIR/$harness" "$CASE_DIR/$harness.kept"
  cp -p "$CASE_DIR/runbin/$harness" "$FAKEBIN_DIR/$harness"
  FM_TEST_ARGUMENTS="$CASE_DIR/arguments" PATH="$CASE_DIR/runbin:$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" bash -c "$launch" ||
    fail "could not run the $harness launch command"
  if [ -e "$CASE_DIR/$harness.kept" ]; then mv -f "$CASE_DIR/$harness.kept" "$FAKEBIN_DIR/$harness"; else rm -f "$FAKEBIN_DIR/$harness"; fi
}

argument_after() {  # <option>: the value the launch gave that option, else nothing
  local n count
  count=$(cat "$CASE_DIR/arguments/count")
  for ((n = 1; n < count; n++)); do
    [ "$(cat "$CASE_DIR/arguments/$n")" = "$1" ] && { cat "$CASE_DIR/arguments/$((n + 1))"; return 0; }
  done
  return 0
}

all_arguments() {
  local n count
  count=$(cat "$CASE_DIR/arguments/count")
  for ((n = 1; n <= count; n++)); do printf '%s\n' "$(cat "$CASE_DIR/arguments/$n")"; done
}

test_claude_launch_turns_off_every_other_skill_and_plugin() {
  local out settings data_real
  spawn_world claude-launch claude
  export FM_TEST_PROBE_HAND=cl1
  out=$(spawn_task cl1 --mode direct-PR --yolo off); expect_code 0 "$?" "the Claude spawn failed: $out"
  data_real=$(cd "$HOME_DIR/data/cl1" && pwd -P)
  [ "$(sed -n 1p "$CASE_DIR/call")" = "$(cd "$WT_DIR" && pwd -P)" ] || fail "the probe should start Claude in the task's checkout"
  assert_contains "$(cat "$CASE_DIR/call")" "$data_real" "the probe should carry the launch's own --add-dir grants"
  assert_contains "$(cat "$CASE_DIR/call")" '"disableAllHooks":true' "the probe should start with hooks off"
  assert_contains "$(cat "$CASE_DIR/call")" "/context" "the probe should only ask for /context"
  run_launch claude
  settings=$(argument_after --settings)
  [ -n "$settings" ] || fail "the Claude launch should carry one --settings value"
  [ "$(printf '%s' "$settings" | jq -c '[.skillOverrides | to_entries[] | select(.value == "off") | .key] | sort')" = '["hidden-planner","keybindings-help","planted:planted-skill","plugin-authoring","turborepo","user-extra"]' ] ||
    fail "the launch should turn off exactly the skills outside the list: $settings; the list was $(cat "$HOME_DIR/data/cl1/builder-skills.tsv")"
  [ "$(printf '%s' "$settings" | jq -c '.enabledPlugins')" = '{"planted@market":false}' ] ||
    fail "the launch should turn off every installed plugin and no built-in one: $settings"
  [ "$(printf '%s' "$settings" | jq -r '.disableClaudeAiConnectors')" = true ] || fail "the launch should keep the connectors off: $settings"
  [ -L "$HOME_DIR/data/cl1/.claude/skills/gh-axi" ] || fail "gh-axi should be handed over under the task's data folder"
  [ ! -e "$HOME_DIR/data/cl1/.claude/skills/bklit-ui" ] || fail "a skill Claude finds in the checkout should not be handed over twice"
  [ ! -e "$HOME_DIR/data/cl1/.claude/skills/no-mistakes" ] || fail "a direct-PR builder should not be handed no-mistakes"
  [ ! -s "$CASE_DIR/board/calls" ] || fail "a launch with every skill in place raises no alert: $(cat "$CASE_DIR/board/calls")"

  unset FM_TEST_PROBE_HAND
  # A no-mistakes ship is handed the pipeline skill too.
  out=$(spawn_task cl2 --mode no-mistakes --yolo off); expect_code 0 "$?" "the no-mistakes Claude spawn failed: $out"
  [ -L "$HOME_DIR/data/cl2/.claude/skills/no-mistakes" ] || fail "a no-mistakes builder should be handed no-mistakes"

  : > "$CASE_DIR/fail"
  : > "$LAUNCH_LOG"
  out=$(spawn_task cl3 --mode direct-PR --yolo off); expect_code 1 "$?" "a failed probe must stop the launch: $out"
  [ ! -s "$LAUNCH_LOG" ] || fail "a failed probe sent a launch command"
  [ "$(wc -l < "$CASE_DIR/board/calls" | tr -d ' ')" = 1 ] || fail "a failed probe should raise one alert: $(cat "$CASE_DIR/board/calls")"
  assert_contains "$(cat "$CASE_DIR/board/calls")" "builder-skills:probe:claude" "the alert should name the probe"
  rm -f "$CASE_DIR/fail"
  pass "fm-spawn: a Claude builder's launch turns off every skill outside its list, including those only /context shows, and every installed plugin, and is handed the shared skills"
}

test_claude_refuses_shadowed_allowed_names() {
  local out
  spawn_world claude-user-shadow claude
  out=$(FM_TEST_PROBE_SHADOW=bklit-ui spawn_task shadow1 --mode direct-PR --yolo off)
  expect_code 1 "$?" "an allowed name from the user config must not launch: $out"
  assert_contains "$out" 'Claude skill bklit-ui has source User' 'the refusal should name the user source'
  [ ! -s "$LAUNCH_LOG" ] || fail "a user skill shadow sent a launch command"

  # The same through a real folder in ~/.claude/skills named like an allowed skill.
  spawn_world claude-user-folder claude
  skill_folder "$CASE_DIR/user-home/.claude/skills" gh-axi
  out=$(spawn_task shadow3 --mode direct-PR --yolo off)
  expect_code 1 "$?" "a user skill folder named like an allowed skill must not launch: $out"
  assert_contains "$out" 'Claude skill gh-axi has source User' 'the refusal should name the user skill folder'
  [ ! -s "$LAUNCH_LOG" ] || fail "a user skill folder sent a launch command"

  spawn_world claude-checkout-shadow claude
  skill_folder "$PROJ_DIR/.agents/skills" gh-axi
  git -C "$PROJ_DIR" add -A
  git -C "$PROJ_DIR" -c user.name=t -c user.email=t@t commit -qm shadow
  git -C "$PROJ_DIR" push -q origin HEAD
  out=$(spawn_task shadow2 --mode direct-PR --yolo off)
  expect_code 1 "$?" "the other repository must not supply a shared skill: $out"
  assert_contains "$out" 'shadows the selected skill' 'the refusal should identify the other repository'
  [ ! -s "$LAUNCH_LOG" ] || fail "a checkout skill shadow sent a launch command"
  pass "fm-spawn: an allowed name from the user config or the wrong checkout cannot substitute for the selected skill"
}

# A repository may install one skill twice, for Claude and for the other
# harnesses, with copies that differ.
test_claude_launches_with_the_checkouts_own_second_copy() {
  local out
  spawn_world claude-two-copies claude
  rm "$PROJ_DIR/.claude/skills"
  skill_folder "$PROJ_DIR/.claude/skills" bklit-ui
  printf 'for Claude\n' >> "$PROJ_DIR/.claude/skills/bklit-ui/SKILL.md"
  git -C "$PROJ_DIR" add -A
  git -C "$PROJ_DIR" -c user.name=t -c user.email=t@t commit -qm copies
  git -C "$PROJ_DIR" push -q origin HEAD
  out=$(spawn_task two1 --mode direct-PR --yolo off)
  expect_code 0 "$?" "a checkout's own two copies of a skill must not refuse the launch: $out"
  [ ! -e "$HOME_DIR/data/two1/.claude/skills/bklit-ui" ] || fail "the checkout's own Claude copy should not be handed over twice"
  pass "fm-spawn: a skill the checkout installs for Claude as well as for others starts with the checkout's copies"
}

# A checkout of firstmate itself carries its own copy of the shared skills.
test_firstmate_checkout_uses_its_own_shared_skill() {
  local out common own
  spawn_world claude-firstmate claude
  skill_folder "$PROJ_DIR/.agents/skills" gh-axi
  git -C "$PROJ_DIR" add -A
  git -C "$PROJ_DIR" -c user.name=t -c user.email=t@t commit -qm gh-axi
  git -C "$PROJ_DIR" push -q origin HEAD
  # Firstmate's lineage without copying its history: borrow its objects.
  common=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)
  printf '%s/objects\n' "$common" >> "$PROJ_DIR/.git/objects/info/alternates"
  # And this home's authority to publish to it, as a firstmate task needs.
  git -C "$PROJ_DIR" remote add upstream https://github.com/acme/ui-kit
  printf 'maintainer github.com/acme/ui-kit\n' > "$HOME_DIR/config/firstmate-role"
  out=$(spawn_task own1 --mode direct-PR --yolo off)
  expect_code 0 "$?" "a firstmate checkout's own gh-axi must not refuse the launch: $out"
  own=$(cd "$WT_DIR/.agents/skills/gh-axi" && pwd -P)
  grep -qx $'skill\tgh-axi\t'"$own" "$HOME_DIR/data/own1/builder-skills.tsv" ||
    fail "a firstmate builder should get its checkout's gh-axi: $(cat "$HOME_DIR/data/own1/builder-skills.tsv")"
  [ ! -e "$HOME_DIR/data/own1/.claude/skills/gh-axi" ] || fail "gh-axi should not be handed over twice"
  pass "fm-spawn: a Claude builder on firstmate itself starts with its checkout's own shared skills"
}

test_pi_launch_names_exactly_its_skills() {
  local out want got wt_real
  spawn_world pi-launch pi
  wt_real=$(cd "$WT_DIR" && pwd -P)
  out=$(spawn_task pi1 --mode no-mistakes --yolo off); expect_code 0 "$?" "the Pi spawn failed: $out"
  run_launch pi
  got=$(all_arguments | awk 'p { print; p = 0 } /^--skill$/ { p = 1 }')
  want=$(printf '%s\n' "$wt_real/.agents/skills/bklit-ui" "$wt_real/.agents/skills/council" \
    "$(cd "$SHARED/gh-axi" && pwd -P)" "$(cd "$SHARED/no-mistakes" && pwd -P)" \
    "$wt_real/.agents/skills/nucleo-customize" "$wt_real/.agents/skills/nucleo-icons" \
    "$wt_real/.agents/skills/shadcn" "$wt_real/.agents/skills/unit-tests")
  [ "$got" = "$want" ] || fail "the Pi launch should name exactly its skills; got"$'\n'"$got"
  all_arguments | grep -qx -- --no-skills || fail "the Pi launch should turn skill discovery off"
  all_arguments | grep -qx -- --no-approve || fail "the Pi launch should not ask to trust the checkout"
  [ ! -s "$CASE_DIR/board/calls" ] || fail "a Pi launch with its flags raises no alert"

  # A scout gets the list of the builder it serves (here the project's
  # registered mode, the pipeline by default).
  out=$(spawn_task pi2 --scout); expect_code 0 "$?" "the Pi scout spawn failed: $out"
  run_launch pi
  all_arguments | grep -qx "$(cd "$SHARED/no-mistakes" && pwd -P)" || fail "a scout should get the same list as the builder it serves: $(cat "$HOME_DIR/data/pi2/builder-skills.tsv"); mode $(cd "$ROOT" && FM_HOME="$HOME_DIR" bin/fm-project-mode.sh project 2>&1)"

  : > "$CASE_DIR/old-pi"
  : > "$LAUNCH_LOG"
  out=$(spawn_task pi3 --mode direct-PR --yolo off); expect_code 1 "$?" "Pi without skill flags must not launch: $out"
  [ ! -s "$LAUNCH_LOG" ] || fail "Pi without skill flags received a launch command"
  [ "$(wc -l < "$CASE_DIR/board/calls" | tr -d ' ')" = 1 ] || fail "an older Pi should raise one alert"
  rm -f "$CASE_DIR/old-pi"
  pass "fm-spawn: a Pi builder or scout is launched with --no-approve, --no-skills and one --skill per skill on its list"
}

test_unlisted_launch_respects_fresh_skill_request() {
  local harness request out id config_file gh brief content consumer want got settings
  for harness in claude pi; do
    spawn_world "unlisted-$harness" "$harness"
    config_file="$CASE_DIR/inv-repo/config/builder-skills.toml"
    printf '[every]\nskills = ["gh-axi"]\npipeline_skills = ["no-mistakes"]\n' > "$config_file"
    git -C "$CASE_DIR/inv-repo" add config/builder-skills.toml
    git -C "$CASE_DIR/inv-repo" -c user.name=t -c user.email=t@t commit -qm unlist
    gh="$CASE_DIR/spec-gh"
    cat > "$gh" <<'SH'
#!/usr/bin/env bash
jq -n --rawfile body "$FM_TEST_SKILL_SPEC" '{number: 7, state: "open", labels: [{name: "build"}], body: $body}'
SH
    chmod +x "$gh"
    export FM_TEST_SKILL_SPEC="$CASE_DIR/issue.md"
    FM_TEST_PROBE_SKILLS="$FM_TEST_PROBE_SKILLS impeccable"
    for request in no yes; do
      id="$harness-$request"
      printf 'Build shape: session by session\n\n## Done when\n\n1. Pass a test.\n' > "$FM_TEST_SKILL_SPEC"
      if [ "$request" = yes ]; then
        printf 'Build shape: session by session\nSkills: impeccable\n\n## Done when\n\n1. Pass a test.\n' > "$FM_TEST_SKILL_SPEC"
      fi
      FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" "$id" project --mode direct-PR --spec-build >/dev/null || fail 'could not scaffold the spec build'
      brief="$HOME_DIR/data/$id/brief.md"
      content=$(< "$brief")
      content=${content//'{TASK}'/Build the UI spec.}
      content=${content//'{FIRSTMATE_SPEC}'/Spec: acme\/ui-kit#7}
      printf '%s\n' "$content" > "$brief"
      : > "$LAUNCH_LOG"
      out=$(FM_SPEC_SNAPSHOT_GH="$gh" FM_SPEC_SNAPSHOT_WINDOW_SECS=0 FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
        fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --mode direct-PR --yolo off --spec 'acme/ui-kit#7')
      expect_code 0 "$?" "$harness unlisted spec build ($request) failed: $out"
      assert_grep "git checkout -b fm/$id --" "$HOME_DIR/data/$id/launch-brief.md" 'a first session creates its branch'
      assert_grep 'must each print nothing' "$HOME_DIR/data/$id/launch-brief.md" 'a first session checks its checkout before creating the branch'
      run_launch "$harness"
      if [ "$harness" = claude ]; then
        out=$(argument_after --settings | jq -r '.skillOverrides.impeccable // "absent"')
        if [ "$request" = yes ]; then assert_equals absent "$out" 'Claude should keep the explicitly requested skill'
        else assert_equals off "$out" 'Claude should turn off the unrequested skill'; fi
      else
        out=$(all_arguments | awk 'p { print; p = 0 } /^--skill$/ { p = 1 }')
        if [ "$request" = yes ]; then assert_contains "$out" '/impeccable' 'Pi includes the requested skill';
        else assert_not_contains "$out" '/impeccable' 'Pi omits the unrequested skill'; fi
      fi
    done
    # The builder's task mode is direct-PR even though the project defaults to
    # no-mistakes. Neither consumer's own brief requests impeccable.
    want=$(fm_builder_skills_names "$(< "$HOME_DIR/data/$id/builder-skills.tsv")")
    for consumer in scout reviewer; do
      local -a args=(--scout)
      [ "$consumer" != reviewer ] || args=(--mode direct-PR --yolo off)
      fm_test_spawn_brief "$HOME_DIR" "$consumer" "Review of: $id"
      : > "$LAUNCH_LOG"
      out=$(FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" \
        "$consumer" "$PROJ_DIR" "${args[@]}")
      expect_code 0 "$?" "$harness $consumer failed: $out"
      got=$(fm_builder_skills_names "$(< "$HOME_DIR/data/$consumer/builder-skills.tsv")")
      assert_equals "$want" "$got" "$harness $consumer gets the builder's complete selected list"
      grep -qxF "review_of_task=$id" "$HOME_DIR/state/$consumer.meta" || fail 'the association was not recorded'
      run_launch "$harness"
      if [ "$harness" = pi ]; then
        got=$(all_arguments | awk -F/ 'p { print $NF; p = 0 } /^--skill$/ { p = 1 }')
        assert_equals "$want" "$got" 'Pi is passed exactly the selected list'
      else
        settings=$(argument_after --settings)
        assert_equals null "$(printf '%s' "$settings" | jq -c '.skillOverrides.impeccable')" 'Claude keeps the requested skill'
        [ ! -e "$HOME_DIR/data/$consumer/.claude/skills/no-mistakes" ] || fail 'Claude inherited the project mode instead of the task mode'
      fi
    done
  done
  unset FM_TEST_SKILL_SPEC
  pass 'fresh specs control impeccable on both unlisted Claude and Pi launches, and serving workers inherit the selected skills'
}

test_cached_inventory_reaches_the_harness() {
  local out start window=2 want got
  spawn_world cached-launch pi
  printf 'inventory-repo=acme/bridge\nboard=%s\nalert-project=fleet\n' "$CASE_DIR/board.sh" > "$HOME_DIR/config/builder-skills"
  cat > "$CASE_DIR/forge" <<'SH'
#!/usr/bin/env bash
if [ -e "$FM_TEST_PROBE_DIR/forge-down" ]; then sleep 210; exit 1; fi
cat "$FM_TEST_PROBE_DIR/forge-inventory"
SH
  chmod +x "$CASE_DIR/forge"
  printf '[every]\nskills = ["gh-axi"]\n[projects.ui-kit]\ngithub = "acme/ui-kit"\nskills = ["council"]\n' > "$CASE_DIR/forge-inventory"
  out=$(FM_BUILDER_SKILLS_GH="$CASE_DIR/forge" spawn_task cache1 --mode direct-PR --yolo off)
  expect_code 0 "$?" "the first start should cache the forge inventory: $out"
  run_launch pi
  want=$(all_arguments | awk -F/ 'p { print $NF; p = 0 } /^--skill$/ { p = 1 }')
  assert_equals $'council\ngh-axi' "$want" 'the first start must receive the fixture inventory'
  : > "$CASE_DIR/forge-down"
  : > "$LAUNCH_LOG"
  start=$SECONDS
  out=$(FM_BUILDER_SKILLS_READ_TIMEOUT=$window FM_BUILDER_SKILLS_GH="$CASE_DIR/forge" spawn_task cache2 --mode direct-PR --yolo off)
  expect_code 0 "$?" "the checkout-free start should continue on its cached inventory: $out"
  [ "$((SECONDS - start))" -ge "$window" ] && [ "$((SECONDS - start))" -lt "$((window + 20))" ] ||
    fail "cached launch did not finish near the ${window}s timeout (elapsed $((SECONDS - start))s)"
  run_launch pi
  got=$(all_arguments | awk -F/ 'p { print $NF; p = 0 } /^--skill$/ { p = 1 }')
  assert_equals "$want" "$got" 'the second harness must receive the exact cached skill list'
  assert_equals 1 "$(wc -l < "$CASE_DIR/board/calls" | tr -d ' ')" 'one cached launch should send one Bridge alert'
  assert_grep 'builder-skills:inventory' "$CASE_DIR/board/calls" 'the alert must name the inventory failure'
  pass "a checkout-free launch uses its cached skill list after the ${window}s forge timeout and sends one alert"
}

test_no_inventory_changes_nothing_and_no_copy_refuses() {
  local out settings
  spawn_world no-config claude no-config
  out=$(spawn_task nc1 --mode direct-PR --yolo off); expect_code 0 "$?" "a spawn without the config failed: $out"
  [ ! -e "$CASE_DIR/call" ] || fail "a home that names no inventory should not probe"
  run_launch claude
  settings=$(argument_after --settings)
  [ "$(printf '%s' "$settings" | jq -c 'has("skillOverrides") or has("enabledPlugins")')" = false ] ||
    fail "a home that names no inventory launches as before: $settings"

  spawn_world no-copy pi
  printf 'inventory-repo=acme/bridge\n' > "$HOME_DIR/config/builder-skills"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$CASE_DIR/gh.sh"
  chmod +x "$CASE_DIR/gh.sh"
  out=$(FM_BUILDER_SKILLS_GH="$CASE_DIR/gh.sh" spawn_task nc2 --mode direct-PR --yolo off); rc=$?
  expect_code 1 "$rc" "a home with no copy of the inventory should refuse the launch: $out"
  assert_contains "$out" "needs-decision [builder-skills-inventory]" "the refusal should name the decision"
  grep -Eq '^needs-decision \[key=builder-skills-inventory\].*\[at=[0-9]+\]: ' "$HOME_DIR/state/nc2.status" ||
    fail 'the inventory refusal should leave a keyed decision in the task status'

  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" nc3 project --mode direct-PR --spec-build >/dev/null || fail 'could not scaffold the spec build'
  local brief="$HOME_DIR/data/nc3/brief.md" content
  content=$(< "$brief")
  content=${content//'{TASK}'/Build the UI spec.}
  content=${content//'{FIRSTMATE_SPEC}'/Spec: acme\/ui-kit#7}
  printf '%s\n' "$content" > "$brief"
  out=$(FM_SPEC_SNAPSHOT_GH="$CASE_DIR/gh.sh" FM_SPEC_SNAPSHOT_WINDOW_SECS=0 \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" nc3 "$PROJ_DIR" \
    --mode direct-PR --yolo off --spec 'acme/ui-kit#7'); rc=$?
  expect_code 1 "$rc" "an unreadable first-session spec should refuse the launch: $out"
  grep -Eq '^needs-decision \[key=spec-read\].*\[at=[0-9]+\]: ' "$HOME_DIR/state/nc3.status" ||
    fail 'the spec refusal should leave a keyed decision in the task status'
  [ ! -s "$LAUNCH_LOG" ] || fail "a refused launch typed into the pane"
  pass "fm-spawn: with no inventory named nothing changes, and with no copy of it the launch refuses as a decision"
}

test_the_list_follows_the_inventory
test_inventory_read_is_one_bounded_try_then_the_last_good_copy
test_gh_without_a_login_on_a_checkout_home_uses_the_cached_copy
test_claude_launch_turns_off_every_other_skill_and_plugin
test_claude_refuses_shadowed_allowed_names
test_firstmate_checkout_uses_its_own_shared_skill
test_claude_launches_with_the_checkouts_own_second_copy
test_pi_launch_names_exactly_its_skills
test_no_inventory_changes_nothing_and_no_copy_refuses
test_cached_inventory_reaches_the_harness
test_unlisted_launch_respects_fresh_skill_request
fm_test_cleanup
