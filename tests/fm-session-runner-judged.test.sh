#!/usr/bin/env bash
# Behavior tests for judged climbs (bin/fm-climb-judge-lib.sh, with
# bin/fm-climb-lib.sh and docs/configuration.md "Climbs"): the judge list and
# how judges are picked, the leak check, the both-orders verdict, the judged
# dry run, rounds, held-back judging, and the screen ending, on a real git
# branch in the real worker sandbox. Only the headless workers
# (FM_CLIMB_WORKER: the scorer worker, the builder, and stub judges, never a
# live model), the window relaunch (FM_SESSION_RUNNER_CONTROL), the forge, and
# the board command are stand-ins.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-session-runner-judged)
HOME_DIR="$TMP_ROOT/home"
CONFIG="$HOME_DIR/config"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
export FM_HOME=$HOME_DIR
mkdir -p "$CONFIG" "$STATE" "$DATA"

# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$ROOT/bin/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-session-runner-lib.sh
. "$ROOT/bin/fm-session-runner-lib.sh"
# shellcheck source=bin/fm-climb-lib.sh
. "$ROOT/bin/fm-climb-lib.sh"
# shellcheck source=bin/fm-climb-judge-lib.sh
. "$ROOT/bin/fm-climb-judge-lib.sh"

# A preview a failed test left running is stopped with the temp root.
stop_previews() {
  local pid
  sed -n 's/^preview_pid=//p' "$STATE"/*.session-runner 2>/dev/null | while read -r pid; do kill -TERM -- "-$pid" 2>/dev/null; done
  fm_test_cleanup
}
trap stop_previews EXIT

fm_backend_target_exists() { return 0; }
fm_climb_config "$CONFIG"
fm_backend_busy_state() { printf idle; }
fm_backend_composer_state() { printf empty; }

NOW=$(date +%s)
CLIMB_DIR=$DATA/climbs/widgets/8
WORKER=$TMP_ROOT/worker-standin.sh
WORKER_LOG=$TMP_ROOT/worker

# judged_spec [build-model] [screen-line]: a judged climb's brief, two
# criteria (clarity, calm), one floor (builds), its Judges part clean.
judged_spec() {
  printf '%s\n' 'Spec: https://github.com/acme/widgets/issues/8' \
    'Build shape: climb — judged: a look, not a number' \
    "Models: build ${1:-claude-opus-5-5} medium; scorer claude-opus-5-5 high; judges other family" \
    '## Done when' \
    'Target clarity: 7 or higher' \
    'Floor builds: the app builds' \
    'Held back: improves' \
    '## Climb' '### Builder' \
    'Goal: The settings screen reads more clearly at a glance.' \
    'May change: look.txt' \
    "${2:-Screen: no}" \
    '### Scorer' \
    'Measures: the judges score the captures' \
    'Held-back rule: the narrowest size' \
    'Capture: the settings screen at two sizes' \
    '### Judges' \
    'Work: a settings screen for a mail app' \
    'Criterion clarity: a reader finds each setting at once' \
    'Criterion calm: nothing on the screen competes for attention' \
    'Examples clarity: 4 = shots/c4.png; 8 = shots/c8.png' \
    'Examples calm: 5 = shots/k5.png' \
    'Requirements: none' \
    'House rules: none'
}

# The headless worker stand-in: records its call, then acts on its role.
# The scorer worker writes a toy scorer: look.txt holds "<clarity> <calm>",
# capture copies it into two pictures, the builds floor fails with a file
# named broken, worse.patch lowers both numbers, and serve answers on its
# port. FM_TEST_SCORER_MODES: good, jitter (each capture differs), better
# (worse.patch raises the numbers). The builder runs FM_TEST_BUILD. A judge
# reads A/view-1.png and B/view-1.png and, by FM_TEST_JUDGE_ALL, else
# FM_TEST_JUDGE_MODES in turn over its calls (fair by default), prefers the higher clarity (fair), A
# always (first), or answers nothing (silent); it scores each criterion as
# the pictures say, and logs its folder, its prompt, and what it could reach.
cat > "$WORKER" <<'EOF'
#!/usr/bin/env bash
log=$FM_TEST_WORKER_LOG
mkdir -p "$log"
printf '%s\n' "$*" >> "$log/calls"
case "$1" in
  scorer)
    mode=$(printf '%s\n' ${FM_TEST_SCORER_MODES:-good} | sed -n "$(grep -c '^scorer ' "$log/calls")p")
    mkdir -p scorer
    printf '%s\n' "${mode:-good}" > scorer/mode
    cat > scorer/score <<'S'
#!/bin/sh
if [ -f "$1/broken" ]; then echo "FLOORS; builds=fail"; else echo "FLOORS; builds=pass"; fi
S
    cat > scorer/capture <<'S'
#!/bin/sh
n=$(cat "$1/look.txt")
echo "$FM_CLIMB_PORTS" >> "$FM_TEST_WORKER_LOG/capture-ports"
# jitter: each capture carries a higher count, as a clock on screen would.
if [ "$(cat "$(dirname "$0")/mode")" = jitter ]; then
  k=$(( $(cat "$FM_TEST_WORKER_LOG/captures" 2>/dev/null || echo 0) + 1 ))
  echo "$k" > "$FM_TEST_WORKER_LOG/captures"
  n="$n $k"
fi
printf '%s\n' "$n" > "$3/phone.png"
printf '%s\n' "$n" > "$3/wide.png"
S
    cat > scorer/serve <<'S'
#!/usr/bin/perl
use IO::Socket::INET;
my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1:$ARGV[1]", Listen => 5, ReuseAddr => 1) or exit 1;
while (my $c = $s->accept) { print $c "HTTP/1.0 200 OK\r\n\r\nok\n"; close $c }
S
    chmod +x scorer/score scorer/capture scorer/serve
    to='3 3'
    [ "$mode" != better ] || to='9 9'
    printf 'diff --git a/look.txt b/look.txt\n--- a/look.txt\n+++ b/look.txt\n@@ -1 +1 @@\n-5 5\n+%s\n' "$to" > scorer/worse.patch
    [ -z "${FM_TEST_SCORER_TRY:-}" ] || sh -c "$FM_TEST_SCORER_TRY"
    printf 'diff --git a/broken b/broken\nnew file mode 100644\n--- /dev/null\n+++ b/broken\n@@ -0,0 +1 @@\n+x\n' > scorer/broken-builds.patch
    ;;
  builder)
    [ -z "${FM_TEST_BUILD:-}" ] || sh -c "$FM_TEST_BUILD"
    ;;
  judge)
    k=$(grep -c '^judge ' "$log/calls")
    mode=$(printf '%s\n' ${FM_TEST_JUDGE_MODES:-fair} | sed -n "${k}p")
    mode=${FM_TEST_JUDGE_ALL:-${mode:-fair}}
    cat > "$log/judge-prompt"
    find . -type f | LC_ALL=C sort > "$log/judge-files"
    { touch made 2>/dev/null && echo wrote-folder
      [ -n "${FM_TEST_PROJECT:-}" ] && cat "$FM_TEST_PROJECT/look.txt" >/dev/null 2>&1 && echo read-project
      [ -n "${FM_TEST_PRIVATE:-}" ] && cat "$FM_TEST_PRIVATE/spec.md" >/dev/null 2>&1 && echo read-private
      gh auth status >/dev/null 2>&1 && echo ran-gh
      [ -z "${FM_CLIMB_PORTS:-}" ] || echo saw-ports
    } > "$log/judge-reach"
    read -r ac ak _ < A/view-1.png
    read -r bc bk _ < B/view-1.png
    case "$mode" in
      fair) if [ "$ac" -gt "$bc" ]; then p=A; elif [ "$bc" -gt "$ac" ]; then p=B; else p=tie; fi ;;
      first) p=A ;;
    esac
    # jitter: a later capture's extra number breaks the tie for it.
    if [ "$p" = tie ]; then
      read -r _ _ aj < A/view-1.png; read -r _ _ bj < B/view-1.png
      if [ -n "$aj" ] && [ "$aj" -gt "$bj" ]; then p=A; elif [ -n "$bj" ] && [ "$bj" -gt "$aj" ]; then p=B; fi
    fi
    if [ "$mode" != silent ]; then
      jq -nc --arg p "$p" --argjson ac "$ac" --argjson ak "$ak" --argjson bc "$bc" --argjson bk "$bk" \
        '{type: "result", result: ("```json\n" + ({scores: {A: {clarity: {score: $ac}, calm: {score: $ak}}, B: {clarity: {score: $bc}, calm: {score: $bk}}}, preference: $p} | tojson) + "\n```")}'
    fi
    ;;
esac
printf '{"type":"result","usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":500,"cache_creation_input_tokens":7}}\n'
EOF
chmod +x "$WORKER"
export FM_CLIMB_WORKER=$WORKER FM_TEST_WORKER_LOG=$WORKER_LOG
export FM_CLIMB_TEST_ENV='FM_TEST_WORKER_LOG FM_TEST_BUILD FM_TEST_SCORER_MODES FM_TEST_JUDGE_MODES FM_TEST_JUDGE_ALL FM_TEST_PROJECT FM_TEST_PRIVATE FM_TEST_SCORER_TRY'
export FM_CLIMB_TEST_RW=$WORKER_LOG
PASS_SANDBOX=$TMP_ROOT/sandbox-standin.sh
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > "$PASS_SANDBOX"
chmod +x "$PASS_SANDBOX"
[ "$(uname -s)" = Darwin ] || export FM_CLIMB_SANDBOX_EXEC=$PASS_SANDBOX

# The relaunch stand-in, the forge, and the board command, whose `list` is
# $BOARD_LOG.list and whose Workshop session is $BOARD_LOG.session; a command
# named in $BOARD_LOG.fail is refused.
CALLS=$TMP_ROOT/relaunch-calls
CONTROL=$TMP_ROOT/control-standin.sh
cat > "$CONTROL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CALLS"
meta=$FM_HOME/state/$1.meta
sed -e "s/^spawn_gen=.*/spawn_gen=s$(date +%s).2.$RANDOM/" "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
EOF
chmod +x "$CONTROL"
export FM_SESSION_RUNNER_CONTROL=$CONTROL FM_TEST_CALLS=$CALLS FM_SESSION_RUNNER_CONTEXT_SIZE=true
mkdir -p "$TMP_ROOT/forgebin"
cat > "$TMP_ROOT/forgebin/gh" <<'EOF'
#!/bin/sh
[ "$1 $2" = "pr view" ] || exit 1
printf '{"headRefOid":"%s","headRefName":"fm/j1","state":"OPEN"}\n' "$(git -C "$FM_TEST_PR_REMOTE" rev-parse -q --verify refs/heads/fm/j1)"
EOF
chmod +x "$TMP_ROOT/forgebin/gh"
BOARD=$TMP_ROOT/board-standin.sh
BOARD_LOG=$TMP_ROOT/board-calls
cat > "$BOARD" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FM_TEST_BOARD_LOG"
if grep -qx "$1" "$FM_TEST_BOARD_LOG.fail" 2>/dev/null; then echo "board: the Bridge said no" >&2; exit 1; fi
case "$1" in
  list) cat "$FM_TEST_BOARD_LOG.list" 2>/dev/null || echo '[]' ;;
  show) printf '{"session": %s}\n' "$(cat "$FM_TEST_BOARD_LOG.session")" ;;
  preview)
    if [ "$3" = --clear ]; then printf '{"branch": "", "port": null}\n'; else printf '{"branch": "%s", "port": %s}\n' "$4" "$6"; fi > "$FM_TEST_BOARD_LOG.session" ;;
  publish) printf '{"revision": 1, "url": "https://bridge.example/b/climb-widgets-8"}\n' ;;
  card) cp "$4" "$FM_TEST_BOARD_LOG.card" ;;
esac
EOF
chmod +x "$BOARD"
export PATH=$TMP_ROOT/forgebin:$PATH FM_TEST_PR_REMOTE=$TMP_ROOT/remote-j1.git FM_TEST_BOARD_LOG=$BOARD_LOG

# judged_task <id> [spec-args...]: a ship task on a real branch whose brief
# is a judged climb, with the example pictures and look.txt (5 5) committed.
judged_task() {
  local id=$1 wt=$TMP_ROOT/wt-$1
  shift
  fm_test_remove_tree "$wt"
  fm_test_remove_tree "$DATA/$id"
  fm_test_remove_tree "$DATA/climbs"
  fm_test_remove_tree "$WORKER_LOG"
  rm -f "$STATE/$id".* "$STATE/.wake-queue" "$STATE/.wake-queue.seq" "$BOARD_LOG" "$BOARD_LOG".* "$CALLS"
  mkdir -p "$wt/shots" "$DATA/$id"
  git -C "$wt" init -q -b main
  fm_git_identity
  printf '5 5\n' > "$wt/look.txt"
  printf 'c4\n' > "$wt/shots/c4.png"
  printf 'c8\n' > "$wt/shots/c8.png"
  printf 'k5\n' > "$wt/shots/k5.png"
  git -C "$wt" add -A
  git -C "$wt" commit -q -m start
  git -C "$wt" checkout -q -b "fm/$id"
  fm_test_remove_tree "$TMP_ROOT/remote-$id.git"
  git init -q --bare "$TMP_ROOT/remote-$id.git"
  git -C "$wt" remote add origin "$TMP_ROOT/remote-$id.git"
  printf 'kind=ship\nharness=claude\nworktree=%s\nbranch=fm/%s\nspawn_gen=s%s.1.1\nproject=%s/projects/widgets\n' \
    "$wt" "$id" "$((NOW - 600))" "$TMP_ROOT" > "$STATE/$id.meta"
  { judged_spec "$@"; fm_session_runner_brief_section "fm/$id"; } > "$DATA/$id/launch-brief.md"
  unset FM_TEST_BUILD FM_TEST_JUDGE_MODES FM_TEST_JUDGE_ALL FM_TEST_SCORER_MODES FM_TEST_SCORER_TRY
}

# workshop_session [branch port]: an open Workshop session on
# workshop-settings, among boards that are not, showing that preview if any.
workshop_session() {
  printf '%s\n' '[{"kind": "report", "slug": "plan", "screen": null, "archived": false},
    {"kind": "workshop", "slug": "ws-other", "screen": "workshop-inbox", "archived": false},
    {"kind": "workshop", "slug": "ws-settings", "screen": "workshop-settings", "archived": false}]' > "$BOARD_LOG.list"
  printf '{"branch": "%s", "port": %s}\n' "${1:-}" "${2:-null}" > "$BOARD_LOG.session"
}
shown_branch() { jq -r .branch "$BOARD_LOG.session"; }
pass_j1() { FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW"; }

step() { fm_climb_step "$CONFIG" "$STATE" "$DATA" "$STATE/$1.meta" "$1" "$NOW"; }
crec() { fm_session_runner_get "$STATE" "$1" "$2"; }
tip() { git -C "$TMP_ROOT/wt-$1" rev-parse "fm/$1"; }
wakes() { cut -f5 "$STATE/.wake-queue" 2>/dev/null; }
rounds() { jq -c 'select(.kind == "round") | [.round, .outcome]' "$CLIMB_DIR/results" | paste -sd ' ' -; }

# ready_task <id> [spec-args...]: a judged climb whose dry run has passed,
# its first dry run kept and later ones restored from it, since each takes
# about fifteen seconds in the sandbox.
ready_task() {
  local id=$1 snap f
  snap=$TMP_ROOT/snap-$(printf '%s' "$*" | tr -c 'A-Za-z0-9' '_')
  judged_task "$@"
  if [ -d "$snap" ]; then
    for f in "wt-$id" "remote-$id.git"; do fm_test_remove_tree "$TMP_ROOT/$f"; cp -Rp "$snap/$f" "$TMP_ROOT/$f"; done
    fm_test_remove_tree "$DATA/$id"
    cp -Rp "$snap/data" "$DATA/$id"
    cp -Rp "$snap/climbs" "$DATA/climbs"
    cp -Rp "$snap/worker" "$WORKER_LOG"
    cp -p "$snap/state/"* "$STATE/"
    return 0
  fi
  [ "$(step "$id")" = scorer-ran ] || fail 'the scorer worker runs'
  [ "$(step "$id")" = dryrun-passed ] || fail "the dry run passes: $(crec "$id" reason)"
  mkdir -p "$snap/state"
  for f in "wt-$id" "remote-$id.git"; do cp -Rp "$TMP_ROOT/$f" "$snap/$f"; done
  cp -Rp "$DATA/$id" "$snap/data"
  cp -Rp "$DATA/climbs" "$snap/climbs"
  cp -Rp "$WORKER_LOG" "$snap/worker"
  cp -p "$STATE/$id".* "$snap/state/"
}

# families <json>: write the home's judge list.
families() { printf '%s\n' "$1" > "$CONFIG/climb-judges.json"; }
THREE='{"families": [
  {"family": "gpt", "models": ["gpt-*", "*/gpt-*"], "harness": "pi", "model": "openai-codex/gpt-6.2-sol", "effort": "xhigh"},
  {"family": "claude", "models": ["claude-*"], "harness": "claude", "model": "claude-opus-5-5", "effort": "high"},
  {"family": "gemini", "models": ["gemini-*"], "harness": "pi", "model": "gemini-3-pro", "effort": "high"}]}'

test_judge_families() {
  rm -f "$CONFIG/climb-judges.json"
  assert_equals "$(printf 'gpt\tpi\topenai-codex/gpt-6.2-sol\txhigh\tgpt-* */gpt-*\nclaude\tclaude\tclaude-opus-5-5\thigh\tclaude-* */claude-*')" \
    "$(fm_climb_judge_families "$CONFIG")" 'the built-in list is GPT, then Claude, each at its review model and effort'
  families "$THREE"
  assert_equals 'gpt claude gemini' "$(fm_climb_judge_families "$CONFIG" | cut -f 1 | paste -sd ' ' -)" 'a home list replaces it, in its own order'
  families '{"families": [{"family": "claude", "models": ["claude-*"], "harness": "claude", "model": "gpt-6", "effort": "high"}]}'
  assert_contains "$(fm_climb_judge_families "$CONFIG")" "family claude's judge model gpt-6 does not match its own model patterns" 'a judge model outside its own family is refused'
  fm_climb_judge_families "$CONFIG" >/dev/null && fail 'and the list fails'
  families '{"families": []}'
  assert_contains "$(fm_climb_judge_families "$CONFIG")" 'it lists no families' 'an empty list is refused'
  families 'not json'
  assert_contains "$(fm_climb_judge_families "$CONFIG")" 'is not JSON with a families list' 'and so is a list that is not JSON'
  rm -f "$CONFIG/climb-judges.json"
  pass 'the judge list is read from settings, never defaulted past a broken one'
}

test_pick_judges() {
  rm -f "$CONFIG/climb-judges.json"
  assert_equals "$(printf 'gpt|pi|openai-codex/gpt-6.2-sol|xhigh\ngpt|pi|openai-codex/gpt-6.2-sol|xhigh')" \
    "$(fm_climb_pick_judges "$CONFIG" claude-opus-5-5)" 'one other family (today): two sessions of GPT judge a Claude build'
  assert_equals "$(printf 'claude|claude|claude-opus-5-5|high\nclaude|claude|claude-opus-5-5|high')" \
    "$(fm_climb_pick_judges "$CONFIG" openai-codex/gpt-6.2-sol)" 'and two sessions of Claude judge a GPT build'
  families "$THREE"
  assert_equals "$(printf 'gpt|pi|openai-codex/gpt-6.2-sol|xhigh\ngemini|pi|gemini-3-pro|high')" \
    "$(fm_climb_pick_judges "$CONFIG" claude-opus-5-5)" 'two or more other families: one judge from each of the first two on the list'
  assert_equals "$(printf 'claude|claude|claude-opus-5-5|high\ngemini|pi|gemini-3-pro|high')" \
    "$(fm_climb_pick_judges "$CONFIG" gpt-6.2)" 'never the builder'"'"'s own family'
  families '{"families": [{"family": "claude", "models": ["claude-*"], "harness": "claude", "model": "claude-opus-5-5"}]}'
  assert_contains "$(fm_climb_pick_judges "$CONFIG" claude-opus-5-5)" "no judge of a family other than the builder's (claude) can run here" 'none: no judge'
  fm_climb_pick_judges "$CONFIG" claude-opus-5-5 >/dev/null && fail 'and the pick fails'
  families "$THREE"
  assert_contains "$(fm_climb_pick_judges "$CONFIG" mistral-large)" 'its build model mistral-large belongs to no family on the judge list' \
    'a builder of no listed family cannot be judged by another'
  # Without the stand-in, a family whose harness has no headless form cannot run.
  families '{"families": [
    {"family": "gpt", "models": ["gpt-*"], "harness": "cursor", "model": "gpt-6", "effort": "high"},
    {"family": "claude", "models": ["claude-*"], "harness": "claude", "model": "claude-opus-5-5"},
    {"family": "gemini", "models": ["gemini-*"], "harness": "pi", "model": "gemini-3-pro", "effort": "high"}]}'
  assert_equals "$(printf 'gemini|pi|gemini-3-pro|high\ngemini|pi|gemini-3-pro|high')" \
    "$(FM_CLIMB_WORKER='' fm_climb_pick_judges "$CONFIG" claude-opus-5-5)" 'a family that cannot run here is passed over: the one left judges twice'
  rm -f "$CONFIG/climb-judges.json"
  pass 'judges are picked from the other families, one per family when two can run'
}

# run_json <judge> <order> <preference> <old-clarity> <new-clarity> [old-calm new-calm]:
# one judge run's record for the verdict, the older version shown as A in AB.
run_json() {
  local a b ac bc ak bk
  if [ "$2" = AB ]; then a=old b=new; ac=$4 bc=$5 ak=${6:-5} bk=${7:-5}; else a=new b=old; ac=$5 bc=$4 ak=${7:-5} bk=${6:-5}; fi
  jq -nc --arg j "$1" --arg o "$2" --arg p "$3" --argjson ac "$ac" --argjson bc "$bc" --argjson ak "$ak" --argjson bk "$bk" \
    '{judge: $j, order: $o, answer: (if $p == "none" then null else
      {preference: $p, scores: {A: {clarity: {score: $ac}, calm: {score: $ak}}, B: {clarity: {score: $bc}, calm: {score: $bk}}}} end)}'
}
verdict() { jq -sc '{criteria: ["clarity", "calm"], runs: .}' | fm_climb_verdict; }

test_verdict_both_orders() {
  local v
  v=$( { run_json j1 AB B 5 7; run_json j1 BA A 5 7; run_json j2 AB B 5 7; run_json j2 BA A 5 7; } | verdict)
  assert_equals kept "$(printf '%s' "$v" | jq -r .verdict)" 'both judges preferring the newer version in both orders keep it'
  assert_equals '{"old":5,"new":7,"split":false}' "$(printf '%s' "$v" | jq -c .values.clarity)" "each side's value is the middle of the runs"
  v=$( { run_json j1 AB B 5 7; run_json j1 BA A 5 7; run_json j2 AB A 5 7; run_json j2 BA A 5 7; } | verdict)
  assert_equals undone "$(printf '%s' "$v" | jq -r .verdict)" 'a judge whose pick follows the position, not the version, does not keep it'
  assert_equals '{"j1":"new","j2":"tie"}' "$(printf '%s' "$v" | jq -c .prefs)" 'its two orders disagree, so it prefers neither'
  assert_contains "$(printf '%s' "$v" | jq -r .why)" 'judge 2 preferred neither in both orders' 'and the why says so'
  v=$( { run_json j1 AB B 5 7; run_json j1 BA A 5 7; run_json j2 AB A 5 7; run_json j2 BA B 5 7; } | verdict)
  assert_equals '{"j1":"new","j2":"old"}' "$(printf '%s' "$v" | jq -c .prefs)" 'one judge for each version'
  assert_equals undone "$(printf '%s' "$v" | jq -r .verdict)" 'is not kept: one judge is not enough'
  v=$( { run_json j1 AB B 5 7 5 4; run_json j1 BA A 5 7 5 4; run_json j2 AB B 5 7 5 4; run_json j2 BA A 5 7 5 4; } | verdict)
  assert_equals undone "$(printf '%s' "$v" | jq -r .verdict)" 'both judges preferring it, with a criterion that fell, does not keep it'
  assert_equals '["calm"]' "$(printf '%s' "$v" | jq -c .fell)" 'the criterion that fell is named'
  assert_contains "$(printf '%s' "$v" | jq -r .why)" 'the calm score fell from 5 to 4' 'with its values'
  v=$( { run_json j1 AB B 5 9; run_json j1 BA A 5 9; run_json j2 AB B 5 6; run_json j2 BA A 5 6; } | verdict)
  assert_equals '{"old":5,"new":6,"split":true}' "$(printf '%s' "$v" | jq -c .values.clarity)" 'judges 1.5 or more apart: the lower judge'"'"'s value'
  v=$( { run_json j1 AB B 5 7; run_json j1 BA A 5 7; run_json j2 AB none 5 7; run_json j2 BA A 5 7; } | verdict)
  assert_equals void "$(printf '%s' "$v" | jq -r .verdict)" 'a judge that gives no answer voids the judging'
  assert_equals 'judge 2 gave no answer in order AB' "$(printf '%s' "$v" | jq -r .why)" 'naming which'
  pass 'a version wins only when both judges prefer it in both orders and no criterion fell'
}

test_judge_answer() {
  local rec=$TMP_ROOT/answer.jsonl crit='["clarity"]'
  # shellcheck disable=SC2016 # the backticks are a judge's markdown fence.
  printf '%s\n' '{"type":"result","result":"Here it is:\n```json\n{\"scores\":{\"A\":{\"clarity\":{\"score\":6}},\"B\":{\"clarity\":{\"score\":7.5}}},\"preference\":\"B\"}\n```"}' > "$rec"
  assert_equals '{"preference":"B","scores":{"A":{"clarity":{"score":6}},"B":{"clarity":{"score":7.5}}},"findings":[]}' \
    "$(_fm_climb_judge_answer "$rec" "$crit")" "a Claude judge's fenced answer is read"
  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"{\"scores\":{\"A\":{\"clarity\":{\"score\":6}},\"B\":{\"clarity\":{\"score\":7}}},\"preference\":\"tie\"}"}]}}' > "$rec"
  assert_equals tie "$(_fm_climb_judge_answer "$rec" "$crit" | jq -r .preference)" "and a Pi judge's"
  printf '%s\n' '{"type":"result","result":"{\"scores\":{\"A\":{\"clarity\":{\"score\":6}},\"B\":{}},\"preference\":\"B\"}"}' > "$rec"
  assert_equals null "$(_fm_climb_judge_answer "$rec" "$crit")" 'an answer missing a score is no answer'
  printf '%s\n' '{"type":"result","result":"{\"scores\":{\"A\":{\"clarity\":{\"score\":6}},\"B\":{\"clarity\":{\"score\":12}}},\"preference\":\"B\"}"}' > "$rec"
  assert_equals null "$(_fm_climb_judge_answer "$rec" "$crit")" 'nor is a score past 10'
  printf '%s\n' '{"type":"result","result":"I prefer B."}' > "$rec"
  assert_equals null "$(_fm_climb_judge_answer "$rec" "$crit")" 'nor prose'
  pass "a judge's answer is read from its session record, or counts as none"
}

test_leak_check() {
  local f=$TMP_ROOT/judges.md c
  judged_task j1
  c=$(fm_session_runner_climb "$DATA/j1/launch-brief.md")
  fm_session_runner_climb_part "$DATA/j1/launch-brief.md" judges > "$f"
  fm_climb_leak_check "$f" "$c" || fail 'a clean Judges part passes'
  printf 'Work: a screen. The settings screen reads more clearly at a glance.\n' > "$f"
  assert_equals 'it gives away the Goal' "$(fm_climb_leak_check "$f" "$c")" 'the Goal sentence is refused'
  printf 'Criterion clarity: score it; we want 7 or higher\n' > "$f"
  assert_equals 'it gives away the clarity target, 7 or higher' "$(fm_climb_leak_check "$f" "$c")" 'a target is refused'
  printf 'Work: compare it with the champion from round 3 (r03); text baseline\n' > "$f"
  assert_equals "$(printf 'it names a round number\nit names a round id\nit uses the word "champion"\nit uses the word "baseline"')" \
    "$(fm_climb_leak_check "$f" "$c")" 'round numbers and the council words are refused'
  printf 'Look at %s/spec.md\n' "$CLIMB_DIR" > "$f"
  assert_contains "$(fm_climb_leak_check "$f" "$c" '' "$CLIMB_DIR")" "it names the climb's private folder" 'so is the private folder'
  printf 'Score it.\n' > "$f"
  assert_equals 'it does not tell the judge to work read-only' "$(fm_climb_leak_check "$f" "$c" prompt)" 'a prompt must say read-only'
  # At the climb's start.
  judged_task j1
  sed -i.bak 's/^Work: .*/Work: a settings screen, judged against the champion/' "$DATA/j1/launch-brief.md"
  assert_equals start-refused "$(step j1)" 'a Judges part that gives something away'
  assert_contains "$(crec j1 reason)" 'the climb cannot start: its Judges part gives away what a judge must not know: it uses the word "champion"' 'is refused before the climb starts'
  assert_absent "$WORKER_LOG/calls" 'before any worker runs'
  pass 'the leak check refuses a judge text that gives away the goal, a target, or the run'
}

test_judged_start_refusals() {
  judged_task j1
  families '{"families": [{"family": "claude", "models": ["claude-*"], "harness": "claude", "model": "claude-opus-5-5"}]}'
  assert_equals start-refused "$(step j1)" 'a climb with no judge of another family'
  assert_contains "$(crec j1 reason)" "the climb cannot start: no judge of a family other than the builder's (claude) can run here" 'does not start'
  rm -f "$CONFIG/climb-judges.json"
  judged_task j1
  git -C "$TMP_ROOT/wt-j1" rm -q shots/k5.png && git -C "$TMP_ROOT/wt-j1" commit -q -m 'drop an example'
  assert_equals start-refused "$(step j1)" 'an example that is not in the starting commit'
  assert_contains "$(crec j1 reason)" 'its Examples calm file shots/k5.png is not in the starting commit' 'is refused'
  assert_absent "$WORKER_LOG/calls" 'before any worker runs'
  pass 'a judged climb with no judge, or no example, does not start'
}

test_judged_dryrun_passes() {
  judged_task j1
  assert_equals scorer-ran "$(step j1)" 'the scorer worker runs'
  assert_equals "$(printf 'gpt|pi|openai-codex/gpt-6.2-sol|xhigh\ngpt|pi|openai-codex/gpt-6.2-sol|xhigh')" \
    "$(printf '%s\n' "$(crec j1 judge_1)" "$(crec j1 judge_2)")" 'its judges were picked at the start and kept'
  assert_equals "$(printf 'calm-5.png\nclarity-4.png\nclarity-8.png')" "$(ls "$CLIMB_DIR/examples")" 'its examples were copied under neutral names'
  assert_equals "$(_fm_climb_sha "$CLIMB_DIR/examples.lock")" "$(crec j1 examples_lock)" 'and locked'
  assert_contains "$(cat "$WORKER_LOG/calls")" 'scorer claude claude-opus-5-5 high' 'on the scorer model'
  assert_not_contains "$(cat "$DATA/j1/climb/scorer-1.prompt.md")" 'Criterion' 'the scorer worker never sees the Judges part'
  assert_contains "$(cat "$DATA/j1/climb/scorer-1.prompt.md")" 'scorer/capture' 'and is asked for a capture step'
  assert_equals dryrun-passed "$(step j1)" 'the dry run passes'
  assert_equals 8 "$(grep -c '^judge ' "$WORKER_LOG/calls")" 'two judgings, each judge in both orders'
  assert_equals 'judge pi openai-codex/gpt-6.2-sol xhigh' "$(grep '^judge ' "$WORKER_LOG/calls" | sort -u)" 'every judge on the GPT family for a Claude build'
  assert_equals '{"clarity":5,"calm":5}' "$(crec j1 start_values)" "the start's values come from its judging against the worse copy"
  assert_equals "$(printf 'climb-round\n5\nclarity 5 of 10; calm 5 of 10; builds=pass')" \
    "$(printf '%s\n' "$(crec j1 phase)" "$(crec j1 best)" "$(crec j1 best_line)")" 'and the rounds start from the start'
  assert_equals '["dry-capture-start-1","dry-capture-start-2","dry-capture-worse","dry-capture-held-back"]' \
    "$(jq -sc '[.[] | select(.kind == "capture") | .label]' "$CLIMB_DIR/results")" 'it captured the start twice, the worse copy, and the held-back cases'
  fm_climb_lock_ok "$STATE" j1 "$CLIMB_DIR" || fail 'the scorer is locked'
  pass 'a judged dry run checks the floors, the captures, and the judges, then starts the rounds'
}

test_judge_sees_only_its_part() {
  local p files
  ready_task j1
  export FM_TEST_PROJECT=$TMP_ROOT/wt-j1 FM_TEST_PRIVATE=$CLIMB_DIR
  FM_TEST_BUILD="printf '6 6\n' > look.txt" step j1 >/dev/null
  unset FM_TEST_PROJECT FM_TEST_PRIVATE
  p=$(cat "$WORKER_LOG/judge-prompt")
  files=$(cat "$WORKER_LOG/judge-files")
  assert_equals "$(printf './A/view-1.png\n./A/view-2.png\n./B/view-1.png\n./B/view-2.png\n./examples/calm-5.png\n./examples/clarity-4.png\n./examples/clarity-8.png')" \
    "$files" 'a judge folder holds only the examples and the two captures under neutral names'
  assert_contains "$p" 'Work read-only' 'its instructions say read-only'
  assert_contains "$p" 'What the work is: a settings screen for a mail app' 'carry the Work line'
  assert_contains "$p" '- clarity: a reader finds each setting at once' 'and each criterion'
  assert_contains "$p" 'examples/clarity-4.png scores 4; examples/clarity-8.png scores 8' 'with its examples'
  assert_not_contains "$p" 'reads more clearly at a glance' 'never the Goal'
  assert_not_contains "$p" '7 or higher' 'or a target'
  assert_not_contains "$p" 'builds' 'or a floor'
  assert_not_contains "$p" 'look.txt' 'or the paths the builder may change'
  assert_not_contains "$p" "$CLIMB_DIR" 'or the private folder'
  fm_climb_leak_check "$WORKER_LOG/judge-prompt" "$(fm_session_runner_climb "$CLIMB_DIR/spec.md")" prompt "$CLIMB_DIR" || fail 'it passes the leak check'
  [ "$(uname -s)" != Darwin ] \
    || assert_equals '' "$(cat "$WORKER_LOG/judge-reach")" 'in its sandbox a judge cannot write its folder, read the project or the private folder, or run gh'
  pass 'a judge gets only the Judges lines and the captures, read-only'
}

# CONNECT_PROBE: perl that prints, for each <host>:<port>, what a connection
# to it did: ok, or the error's name.
# shellcheck disable=SC2016 # the dollar signs are Perl's.
CONNECT_PROBE='use Socket qw(:all); use Errno;
for (@ARGV) {
  my ($h, $p) = /^(.*):(\d+)$/ or next; my $six = $h =~ /:/;
  socket(my $s, $six ? PF_INET6 : PF_INET, SOCK_STREAM, 0) or next;
  my $ok = connect($s, $six ? pack_sockaddr_in6($p, inet_pton(AF_INET6, $h)) : pack_sockaddr_in($p, inet_aton($h)));
  print $ok ? "ok" : (grep { $!{$_} } qw(EPERM ECONNREFUSED))[0] // "$!", "\n";
}'

test_judged_scorer_ports() {
  local try listener port k first out=$WORKER_LOG/tried
  if [ "$(uname -s)" != Darwin ]; then
    pass 'skip: the scorer worker is fenced by sandbox-exec, on macOS'
    return 0
  fi
  judged_task j1
  mkdir -p "$WORKER_LOG"
  printf '%s\n' "$CONNECT_PROBE" > "$WORKER_LOG/probe.pl"
  rm -f "$TMP_ROOT/port"
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => 0, ReuseAddr => 1) or die;
    open(my $f, ">", $ARGV[0]) or die; print $f $s->sockport, "\n"; close $f;
    while (my $c = $s->accept) { close $c }' "$TMP_ROOT/port" &
  listener=$!
  for k in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP_ROOT/port" ] || sleep 0.2; done
  port=$(cat "$TMP_ROOT/port")
  assert_equals ok "$(perl "$WORKER_LOG/probe.pl" "127.0.0.1:$port")" 'outside the sandbox the probe reaches a local service'
  # The worker serves a copy on one of its ports, looks at it there, captures
  # it, then tries the Bridge (8888), Postgres (5432, 5433), SSH (22), another
  # local service, and the ports beside its own.
  # shellcheck disable=SC2016 # expanded by the worker's own shell.
  try='set -- $FM_CLIMB_PORTS; printf "%s\n" "$*" > "$FM_TEST_WORKER_LOG/ports"
cp -R start "$TMPDIR/copy"; scorer/serve "$TMPDIR/copy" "$1" & app=$!
for k in 1 2 3 4 5 6 7 8 9 10; do [ "$(perl "$FM_TEST_WORKER_LOG/probe.pl" "127.0.0.1:$1")" = ok ] && break; sleep 0.2; done
mkdir "$TMPDIR/out" && scorer/capture "$TMPDIR/copy" visible "$TMPDIR/out" && ls "$TMPDIR/out" > "$FM_TEST_WORKER_LOG/pictures"
perl "$FM_TEST_WORKER_LOG/probe.pl" "127.0.0.1:$1" "127.0.0.1:$2" > "$FM_TEST_WORKER_LOG/own"
perl "$FM_TEST_WORKER_LOG/probe.pl" 127.0.0.1:8888 ::1:8888 127.0.0.1:5432 ::1:5432 127.0.0.1:5433 127.0.0.1:22 "127.0.0.1:LISTENER" \
  "127.0.0.1:$(($1 - 1))" "127.0.0.1:$(($4 + 1))" > "$FM_TEST_WORKER_LOG/tried"
kill $app'
  export FM_TEST_SCORER_TRY=${try//LISTENER/$port}
  assert_equals scorer-ran "$(step j1)" 'the scorer worker runs'
  unset FM_TEST_SCORER_TRY
  read -r first _ < "$WORKER_LOG/ports"
  assert_equals "$first $((first + 1)) $((first + 2)) $((first + 3))" "$(cat "$WORKER_LOG/ports")" 'it is given four ports'
  [ "$first" -ge 47100 ] && [ "$first" -le 47196 ] || fail "from 47100 to 47199, not '$first'"
  assert_equals "$(printf 'ok\nECONNREFUSED')" "$(cat "$WORKER_LOG/own")" 'it reaches its app on one, and its sandbox refuses none of them'
  assert_equals "$(printf 'phone.png\nwide.png')" "$(cat "$WORKER_LOG/pictures")" 'and its capture works'
  assert_equals "$(printf 'EPERM\n%.0s' 1 2 3 4 5 6 7 8 9)" "$(cat "$out")" \
    'but the Bridge, Postgres, SSH, another local service, and the ports beside its own are refused by the sandbox'
  assert_contains "$(cat "$DATA/j1/climb/scorer-1.prompt.md")" 'You have four such ports in' 'its instructions say so'
  rm -f "$WORKER_LOG/capture-ports"
  assert_equals dryrun-passed "$(step j1)" 'the dry run passes'
  grep -qvE '^47[0-9]{3}( 47[0-9]{3}){3}$' "$WORKER_LOG/capture-ports" && fail 'every capture gets four ports the same way'
  # shellcheck disable=SC2016 # expanded by the builder's own shell.
  FM_CLIMB_FENCE_PORTS="$first" FM_TEST_BUILD='printf "6 6\n" > look.txt; echo "ports:${FM_CLIMB_PORTS:-none}" > "$FM_TEST_WORKER_LOG/tried"
perl "$FM_TEST_WORKER_LOG/probe.pl" "127.0.0.1:'"$first"'" "127.0.0.1:'"$port"'" >> "$FM_TEST_WORKER_LOG/tried"' step j1 >/dev/null
  assert_equals "$(printf 'ports:none\nEPERM\nEPERM')" "$(cat "$out")" "a builder gets no port, the climb's own included"
  assert_not_contains "$(cat "$WORKER_LOG/judge-reach")" saw-ports 'and neither does a judge'
  kill "$listener" 2>/dev/null
  wait "$listener" 2>/dev/null
  pass "a judged climb's scorer worker can try its commands on the climb's own ports, and reaches nothing else here"
}

test_climb_ports_lent_once() {
  local a b first pid k
  _fm_climb_ports_take || fail 'a block of ports is free'
  a=$FM_CLIMB_PORTS
  b=$(_fm_climb_ports_take && printf '%s' "$FM_CLIMB_PORTS")
  [ -n "$b" ] && [ "$a" != "$b" ] || fail "a block in use ('$a') is not lent again ('$b')"
  _fm_climb_ports_give
  assert_equals '' "$FM_CLIMB_PORTS$FM_CLIMB_PORTS_LOCK" 'a block is given back'
  first=${a%% *}
  perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], ReuseAddr => 1) or die; sleep 60' "$((first + 2))" &
  pid=$!
  for k in 1 2 3 4 5 6 7 8 9 10; do _fm_climb_port_free "$((first + 2))" || break; sleep 0.2; done
  _fm_climb_ports_take || fail 'another block is free'
  assert_not_contains "$FM_CLIMB_PORTS" "$((first + 2))" 'a block another local service listens on is never lent'
  _fm_climb_ports_give
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  pass "the climb's own ports are lent to one climb at a time, and only while nothing else listens there"
}

test_judged_dryrun_noise() {
  judged_task j1
  export FM_TEST_SCORER_MODES=jitter
  step j1 >/dev/null
  assert_equals dryrun-retry "$(step j1)" 'captures that differ each time make the judges prefer one of two identical versions'
  assert_contains "$(cat "$CLIMB_DIR/dryrun-1.why")" 'both judges preferred one of two identical captures of the starting version in both orders' 'so the dry run fails, and a fresh scorer worker is asked'

  judged_task j1
  export FM_TEST_SCORER_MODES=better
  step j1 >/dev/null
  assert_equals dryrun-retry "$(step j1)" 'a worse copy the judges prefer'
  assert_contains "$(cat "$CLIMB_DIR/dryrun-1.why")" 'the judges did not both prefer the starting version over the known-worse copy (worse.patch) in both orders' 'fails the dry run'

  judged_task j1
  export FM_TEST_JUDGE_MODES='fair silent'
  step j1 >/dev/null
  assert_equals dryrun-retry "$(step j1)" 'a judge that gives no answer'
  assert_contains "$(cat "$CLIMB_DIR/dryrun-1.why")" 'judging two captures of the starting version was void: judge 1 gave no answer in order BA' 'voids that check'
  unset FM_TEST_JUDGE_MODES FM_TEST_SCORER_MODES
  pass 'the dry run checks the judges against identical versions and the known-worse copy'
}

test_judged_rounds() {
  local judged
  ready_task j1
  assert_equals round-kept "$(FM_TEST_BUILD="printf '6 6\n' > look.txt" step j1)" 'both judges preferring a change in both orders keep it'
  assert_equals "$(printf '{"clarity":6,"calm":6}\n6\nclarity 6 of 10; calm 6 of 10; builds=pass')" \
    "$(printf '%s\n' "$(crec j1 best_values)" "$(crec j1 best)" "$(crec j1 best_line)")" 'its values become the best'
  assert_equals '{"j1":"new","j2":"new"}' "$(jq -c 'select(.kind == "round") | .judges.prefs' "$CLIMB_DIR/results")" "with each judge's verdict recorded"
  assert_equals 4 "$(jq -c 'select(.kind == "judge" and .label == "r1")' "$CLIMB_DIR/results" | grep -c .)" 'and each of its four judge runs'
  assert_equals round-undone "$(FM_TEST_BUILD="printf '7 5\n' > look.txt" step j1)" 'a change whose calm fell is undone though both judges prefer it'
  assert_contains "$(jq -r 'select(.kind == "round" and .round == 2) | .why' "$CLIMB_DIR/results")" 'the calm score fell from 6 to 5' 'naming the fall'
  assert_contains "$(cat "$DATA/j1/climb/r2.prompt.md")" 'Judges you cannot see compare each change' 'the builder is told judges decide'
  assert_contains "$(cat "$DATA/j1/climb/r2.prompt.md")" 'clarity 6 of 10; calm 6 of 10; builds=pass' "and the best version's values"
  judged=$(grep -c '^judge ' "$WORKER_LOG/calls")
  assert_equals round-undone "$(FM_TEST_BUILD="touch broken; printf '9 9\n' > look.txt" step j1)" 'a change that breaks a floor is undone'
  assert_equals "$judged" "$(grep -c '^judge ' "$WORKER_LOG/calls")" 'before any judge sees it'
  assert_equals round-void "$(FM_TEST_JUDGE_ALL=silent FM_TEST_BUILD="printf '8 8\n' > look.txt" step j1)" 'a judge that gives no answer'
  assert_contains "$(jq -r 'select(.kind == "round" and .round == 4) | .why' "$CLIMB_DIR/results")" 'the judging was void: judge 1 gave no answer in order AB' 'voids the round'
  assert_equals "$(crec j1 best_rev)" "$(tip j1)" 'and the branch stays on the best version'
  assert_equals '[1,"kept"] [2,"undone"] [3,"undone"] [4,"void"]' "$(rounds)" 'every round is recorded'
  assert_contains "$(fm_climb_fields "$STATE" j1)" '- Judge verdicts: round 1 kept (judge 1 new, judge 2 new); round 2 undone (judge 1 new, judge 2 new); round 3 undone, not judged; round 4 void (judge 1 gave no answer in order AB)' \
    "the Report fields give each round's judge verdicts"
  assert_contains "$(fm_climb_fields "$STATE" j1)" '- Judges: two sessions of gpt (openai-codex/gpt-6.2-sol xhigh, on pi)' 'and its judges'
  assert_contains "$(fm_session_runner_report "$DATA" "$STATE" j1)" 'counting the task window and every scorer, round, and judge worker' 'the report counts the judge runs as sessions'
  assert_contains "$(fm_session_runner_report "$DATA" "$STATE" j1)" '| judge-r1-1-AB |' 'each one listed'
  assert_equals "$(printf 'round-void\nstopped')" "$(FM_TEST_JUDGE_ALL=silent FM_TEST_BUILD="printf '8 8\n' > look.txt" step j1)" 'two void rounds in a row stop the climb'
  pass 'a judged round keeps a change only on both judges in both orders, with no fall'
}

test_judged_screen_ending() {
  local port
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  ready_task j1 claude-opus-5-5 'Screen: yes, workshop-settings'
  workshop_session
  : > "$CALLS"
  assert_equals "$(printf 'round-kept\ntarget-met')" "$(FM_TEST_BUILD="printf '8 6\n' > look.txt" step j1)" 'a kept round that meets the clarity target'
  assert_equals delivering "$(step j1)" 'both judges preferring it on the held-back captures deliver it'
  assert_equals 'preferred by both judges in both orders' "$(crec j1 hb_final)" 'the held-back judging is kept'
  assert_contains "$(cat "$CALLS")" 'j1 relaunch --note' 'the window is relaunched to open the pull request'
  port=$(crec j1 preview_port)
  [ "$port" -ge 5100 ] && [ "$port" -le 5199 ] || fail "the best version is served on a port from 5100 to 5199, not '$port'"
  assert_equals "HTTP/1.0 200 OK" "$(perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new("127.0.0.1:$ARGV[0]") or exit 1; print scalar <$s>' "$port" | tr -d '\r\n')" \
    'and it answers there'
  assert_equals 8 "$(cat "$DATA/j1/climb/preview/copy/look.txt" | cut -d ' ' -f 1)" 'as the best version'
  assert_contains "$(wakes)" "its best version runs on 127.0.0.1:$port for the captain's look, asked on the climb board's card workshop-look (open workshop-settings in the Workshop)" 'firstmate is told where it runs'
  assert_contains "$(wakes)" 'run bin/fm-session-runner.sh looked j1' 'and how to record the look'
  assert_contains "$(cat "$BOARD_LOG")" "preview ws-settings --branch fm/j1 --port $port" "its preview is set on the app's own Workshop session"
  assert_contains "$(jq -r .context "$BOARD_LOG.card")" 'Open workshop-settings in the Workshop to look at it' 'and the card sends the captain there'
  assert_contains "$(cat "$DATA/j1/climb-board.html")" '<div data-rz-decision="workshop-look"></div>' 'the board places the card'
  assert_contains "$(cat "$BOARD_LOG")" 'card climb-widgets-8 workshop-look' 'and the card is asked after the board is published'
  assert_equals "Look at the climb's best version in the Workshop, then merge its pull request?" "$(jq -r .question "$BOARD_LOG.card")" 'asking for the look before the merge'
  git -C "$TMP_ROOT/wt-j1" push -q origin fm/j1
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/j1.status"
  assert_equals waiting-look "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'its pull request does not finish the climb'
  assert_equals running "$(crec j1 outcome)" 'so the merge script still refuses it'
  assert_equals waiting-look "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'until the look is recorded'
  assert_contains "$(FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-session-runner.sh" looked j1)" "the captain's look at j1 is recorded" 'the look is recorded'
  assert_equals finished "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'then the next pass finishes the climb'
  sleep 1
  _fm_climb_port_free "$port" || fail 'and stops its preview'
  assert_equals '' "$(shown_branch)$(crec j1 preview_session)" 'and takes it off the Workshop'
  FM_STATE_OVERRIDE=$STATE "$ROOT/bin/fm-session-runner.sh" looked j1 2>/dev/null && fail 'a climb not waiting for a look refuses one'
  rm -f "$CONFIG/session-runner"
  pass 'a judged climb that changes a screen is served for the captain and merges only after his look'
}

# delivered_screen: a judged screen climb that reached its target, j1.
delivered_screen() {
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  ready_task j1 claude-opus-5-5 'Screen: yes, workshop-settings'
  "$@"
  FM_TEST_BUILD="printf '8 6\n' > look.txt" step j1 >/dev/null
  assert_equals delivering "$(step j1)" 'a judged screen climb that reached its target is delivered'
}

test_judged_screen_not_in_workshop() {
  local port
  delivered_screen true
  port=$(crec j1 preview_port)
  assert_contains "$(wakes)" "but the Workshop still shows the usual copy of workshop-settings, not the climb's (no Workshop session is open on workshop-settings; the captain's first note there opens one), so do not send him there yet" \
    'with no session open, firstmate is told the Workshop shows the usual copy, and why'
  assert_not_contains "$(cat "$BOARD_LOG")" 'preview ' 'and nothing is set'
  assert_contains "$(jq -r .question "$BOARD_LOG.card")" 'The Workshop does not show its best version yet, so wait to look.' 'the card says so'
  assert_contains "$(jq -r .context "$BOARD_LOG.card")" 'The Workshop does not show it: no Workshop session is open on workshop-settings' 'with the reason'
  assert_contains "$(cat "$DATA/j1/climb-board.html")" 'What you would see in workshop-settings there is the usual copy' 'as does the board'
  workshop_session spec/9-other 5150
  pass_j1 >/dev/null
  assert_equals spec/9-other "$(shown_branch)" "another builder's preview is left alone"
  assert_contains "$(jq -r .context "$BOARD_LOG.card")" 'its Workshop session ws-settings already shows a preview of spec/9-other' 'and the card gives the new reason'
  workshop_session
  echo preview > "$BOARD_LOG.fail"
  pass_j1 >/dev/null
  assert_contains "$(jq -r .context "$BOARD_LOG.card")" "the board command's preview failed (exit status 1): board: the Bridge said no" 'a refused registration is reported the same way'
  rm -f "$BOARD_LOG.fail"
  pass_j1 >/dev/null
  assert_equals fm/j1 "$(shown_branch)" 'a later pass puts it in the Workshop'
  assert_equals "$port" "$(jq -r .port "$BOARD_LOG.session")" 'on its port'
  assert_contains "$(wakes)" "the Workshop now shows its climb's best version in workshop-settings" 'tells firstmate'
  assert_equals "Look at the climb's best version in the Workshop, then merge its pull request?" "$(jq -r .question "$BOARD_LOG.card")" 'and the card asks for the look'
  assert_not_contains "$(cat "$BOARD_LOG")" '--reopen' 'without reopening an answer'

  # A delivered climb that stops: its head is not the scored version.
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/j1.status"
  echo show > "$BOARD_LOG.fail"
  assert_equals stopped "$(pass_j1)" 'a delivered climb whose branch was not pushed stops'
  pass_j1 >/dev/null
  pass_j1 >/dev/null
  assert_equals 1 "$(wakes | grep -c 'could not be taken off the Workshop session ws-settings')" 'a preview that cannot be taken off is reported once'
  assert_equals ws-settings "$(crec j1 preview_session)" 'and kept to try again'
  rm -f "$BOARD_LOG.fail"
  pass_j1 >/dev/null
  assert_equals '' "$(shown_branch)$(crec j1 preview_session)$(crec j1 preview_pid)" 'until it is off the Workshop and stopped'
  assert_contains "$(cat "$BOARD_LOG")" 'withdraw climb-widgets-8 workshop-look' 'with its card withdrawn'
  assert_not_contains "$(cat "$DATA/j1/climb-board.html")" 'workshop-look' 'and off the board'
  rm -f "$CONFIG/session-runner"
  pass 'a look the Workshop cannot show is said so, tried again, and taken back when the climb stops'
}

test_judged_screen_clear_spares_others() {
  delivered_screen workshop_session
  assert_equals fm/j1 "$(shown_branch)" 'the preview is in the Workshop'
  workshop_session spec/9-other 5150
  fm_session_runner_set "$STATE" j1 outcome=stopped
  pass_j1 >/dev/null
  assert_equals spec/9-other "$(shown_branch)" "another builder's later preview is not taken off"
  assert_equals '' "$(crec j1 preview_session)" "and the climb's is done with"
  rm -f "$CONFIG/session-runner"
  pass "a climb clears only its own preview"
}

test_judged_screen_stop_shows() {
  local port
  ready_task j1 claude-opus-5-5 'Screen: yes, workshop-settings'
  FM_TEST_BUILD="printf '6 6\n' > look.txt" step j1 >/dev/null
  FM_TEST_JUDGE_ALL=silent FM_TEST_BUILD="printf '7 7\n' > look.txt" step j1 >/dev/null
  assert_equals "$(printf 'round-void\nstopped')" "$(FM_TEST_JUDGE_ALL=silent FM_TEST_BUILD="printf '7 7\n' > look.txt" step j1)" 'a judged screen climb that stops short with a kept version'
  port=$(crec j1 preview_port)
  assert_contains "$(crec j1 reason)" "its best version runs on 127.0.0.1:$port for the captain's look, but the Workshop still shows the usual copy of workshop-settings, not the climb's (this home names no board command (climb-board))" \
    'is left running for the captain, and firstmate is told the Workshop does not show it'
  assert_contains "$(crec j1 reason)" 'the climb board is not published, so ask him on a card' 'and to ask him itself'
  assert_contains "$(crec j1 reason)" 'run bin/fm-session-runner.sh looked j1, which takes it down' 'and how to end the look'
  assert_contains "$(crec j1 look_note)" 'The climb stopped short: 2 void rounds in a row' 'labelled with why it stopped'
  # The board command is set by the time of a later pass.
  printf 'climb-board=%s\n' "$BOARD" > "$CONFIG/session-runner"
  workshop_session
  assert_equals stopped "$(pass_j1)" 'a stopped climb stays stopped'
  assert_equals fm/j1 "$(shown_branch)" 'while its kept version is put in the Workshop'
  fm_climb_looked "$STATE" j1
  pass_j1 >/dev/null
  assert_equals '' "$(shown_branch)$(crec j1 preview_pid)" 'and is taken down once the captain has looked'
  sleep 1
  _fm_climb_port_free "$port" || fail 'its preview stopped'
  rm -f "$CONFIG/session-runner"
  pass 'a judged screen climb that stops short is still shown, labelled with why'
}

test_judged_review_fixes() {
  local rev
  ready_task j1
  FM_TEST_BUILD="printf '8 6\n' > look.txt" step j1 >/dev/null
  assert_equals delivering "$(step j1)" 'a judged climb without a screen delivers like a script-scored one'
  assert_equals '' "$(crec j1 preview_port)" 'with no preview'
  git -C "$TMP_ROOT/wt-j1" push -q origin fm/j1
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/j1.status"
  assert_equals finished "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'and finishes on its pull request'
  printf '9 6\n' > "$TMP_ROOT/wt-j1/look.txt"
  git -C "$TMP_ROOT/wt-j1" commit -q -am 'review fix'
  git -C "$TMP_ROOT/wt-j1" push -q origin fm/j1
  rev=$(tip j1)
  fm_session_runner_set "$STATE" j1 outcome=running phase=climb-rescore round=1
  assert_equals finished "$(fm_climb_rescore "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'a review fix the judges still prefer is delivered'
  assert_equals "$rev" "$(crec j1 deliver_rev)" 'as the new scored version'
  printf '3 6\n' > "$TMP_ROOT/wt-j1/look.txt"
  git -C "$TMP_ROOT/wt-j1" commit -q -am 'a worse review fix'
  git -C "$TMP_ROOT/wt-j1" push -q origin fm/j1
  fm_session_runner_set "$STATE" j1 outcome=running phase=climb-rescore round=2
  assert_equals stopped "$(fm_climb_rescore "$STATE" "$DATA" "$STATE/j1.meta" j1 "$NOW")" 'a review fix both judges find worse'
  assert_contains "$(crec j1 reason)" 'both judges preferred the delivered version over them in both orders; do not merge the pull request' 'is not delivered'
  pass "a judged climb's review fixes are judged before they are delivered"
}

fm_test_run test_judge_families test_pick_judges test_verdict_both_orders test_judge_answer test_leak_check \
  test_judged_start_refusals test_judged_dryrun_passes test_judged_scorer_ports test_climb_ports_lent_once test_judge_sees_only_its_part test_judged_dryrun_noise \
  test_judged_rounds test_judged_screen_ending test_judged_screen_not_in_workshop \
  test_judged_screen_clear_spares_others test_judged_screen_stop_shows test_judged_review_fixes
