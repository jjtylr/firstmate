#!/usr/bin/env bash
# Behavior tests for climbs (bin/fm-session-runner-lib.sh's climb reader,
# bin/fm-climb-lib.sh, and docs/configuration.md "Climbs"):
# the spec lines a climb adds, read from a real brief file, how a run treats a
# climb brief, and the climb's private folder, private-note wait, scorer
# worker, lock, dry run, rounds, stop rules, and endings, on a real git
# branch. Only the headless worker (FM_CLIMB_WORKER), the window relaunch
# (FM_SESSION_RUNNER_CONTROL), and the window's busy state are stand-ins.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-session-runner-climb)
HOME_DIR="$TMP_ROOT/home"
CONFIG="$HOME_DIR/config"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
export FM_HOME=$HOME_DIR
mkdir -p "$CONFIG" "$STATE" "$DATA/w1"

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

fm_backend_target_exists() { return 0; }
fm_backend_busy_state() { printf idle; }
fm_backend_composer_state() { printf empty; }

SPEC=$TMP_ROOT/spec.md

# script_spec [Limits-line]: the worked example of a script-scored climb, with
# its spec lines dressed as an issue writes them.
# shellcheck disable=SC2016 # the backticks are markdown, not expansions.
script_spec() {
  printf '%s\n' '# Task' '## Captain'"'"'s intent' \
    '**Build shape:** climb — script: the time is measured by code' \
    '- Models: build claude-opus-5-5 medium; scorer Opus 5.5 high' \
    'Planned: 8 rounds, 4 sessions, about 3.5 hours' \
    "${1-}" \
    '' '## Done when' '' \
    '1. Target seconds: 12 or lower' \
    '2. Floor all-run: every test in tests/api that ran at the start' \
    '   still runs' \
    '3. Floor all-pass: every one of those tests passes' \
    '4. Held back: improves' \
    '' '## Climb' '' '### Builder' '' \
    'Goal: The API tests finish sooner because their **shared** setup does less work.' \
    'Score: seconds, wall-clock seconds, lower is better' \
    '**May change:** `tests/__support__/`; ./src/fixtures; tests/conftest.py' \
    'Locked: tests/api; pyproject.toml' \
    'Screen: no' \
    '' '### Scorer' '' \
    'Measures: wall-clock time of the tests in tests/api, median of three runs' \
    'Held-back rule: private note' \
    '' '# Definition of done' 'Goal: not a climb line, it is outside the Climb part'
}

# judged_spec: a judged climb with its Judges part.
judged_spec() {
  printf '%s\n' 'Build shape: climb – judged: a look, not a number' \
    'Models: build openai-codex/gpt-6.2-sol high; scorer claude-opus-5-5 high; judges other family' \
    '## Done when' \
    'Target clarity: 7 or higher' \
    'Floor builds: the app builds' \
    'Held back: improves' \
    '## Climb' '### Builder' \
    'Goal: The settings screen reads more clearly.' \
    'May change: app/settings' \
    'Screen: yes, workshop-settings' \
    '### Scorer' \
    'Measures: the judges score the captures' \
    'Held-back rule: the two narrowest sizes' \
    'Capture: the settings screen at three sizes' \
    '### Judges' \
    'Work: a settings screen for a mail app' \
    'Criterion clarity: a reader finds each setting at once' \
    'Examples clarity: 4 = docs/__shots__/a.png; 8 = docs/shots/b.png' \
    'Requirements: none' \
    'House rules: none'
}

spec() { fm_session_runner_spec "$SPEC"; }
climb() { fm_session_runner_climb "$SPEC"; }
check() { fm_session_runner_climb_check "$(spec)" "$(climb)"; }

test_climb_spec_lines() {
  local s c
  script_spec > "$SPEC"
  s=$(spec)
  assert_equals "$(printf 'shape=climb\nclimb=script\nbuild=claude-opus-5-5:medium\nscorer=claude-opus-5-5:high\nsessions=4\nhours=4\nrounds=8\nlimit_rounds=10\nlimit_hours=6\nlimit_tokens=20000000')" "$s" \
    'the Build shape with an em dash, the scorer word, rounds on Planned, and the default caps without a Limits line'
  script_spec 'Limits: 12 rounds, 2.5 hours, 1.5M tokens' > "$SPEC"
  s=$(spec)
  assert_contains "$s" "$(printf 'limit_rounds=12\nlimit_hours=2.5\nlimit_tokens=1500000')" 'the Limits line sets the caps, hours as written'
  assert_contains "$s" 'hours=4' 'Planned keeps its meaning as the estimate'
  script_spec 'Limits: 4 hours, 20 million tokens' > "$SPEC"
  assert_contains "$(spec)" "$(printf 'limit_rounds=10\nlimit_hours=4\nlimit_tokens=20000000')" 'a part the Limits line leaves out takes its default'
  script_spec 'Limits: 3 rounds and 500000 tokens.' > "$SPEC"
  assert_contains "$(spec)" "$(printf 'limit_rounds=3\nlimit_hours=6\nlimit_tokens=500000')" 'a plain token count is read'
  script_spec > "$SPEC"
  c=$(climb)
  assert_contains "$c" "$(printf 'target=seconds 12 lower\nfloor=all-run every test in tests/api that ran at the start still runs\nfloor=all-pass every one of those tests passes\nheldback=improves')" \
    'the three Done-when kinds, a wrapped floor joined'
  assert_contains "$c" "$(printf 'may_change=tests/__support__\nmay_change=src/fixtures\nmay_change=tests/conftest.py\nlocked=tests/api\nlocked=pyproject.toml')" \
    'path lines keep their underscores, lose backticks, a leading ./ and a trailing slash'
  assert_contains "$c" 'goal=The API tests finish sooner because their shared setup does less work.' 'prose lines lose their bold'
  assert_contains "$c" "$(printf 'score_name=seconds\nscore_unit=wall-clock seconds\nscore_dir=lower')" 'the Score line in its three parts'
  assert_contains "$c" "$(printf 'screen=no\npart_scorer=1\nmeasures=wall-clock time of the tests in tests/api, median of three runs\nheldback_rule=private note\nprivate_note=1')" \
    'the Scorer part, and a private note asked for'
  assert_contains "$c" 'part_builder=1' 'the Builder part is seen'
  assert_equals 1 "$(printf '%s\n' "$c" | grep -c '^goal=')" 'a key outside the Climb part is not read'
  assert_not_contains "$c" 'gate_slow_scorer' 'no slow scorer is allowed without a Gates for release line'
  assert_equals '' "$(check)" 'the worked example can start'
  { script_spec; printf '%s\n' '## Gates for release' '- Slow scorer: Josh'"'"'s yes, 30 Nov 2026'; } > "$SPEC"
  assert_contains "$(climb)" 'gate_slow_scorer=1' "a Gates for release line giving Josh's yes for a slow scorer allows one"
  # shellcheck disable=SC1112 # the curly apostrophe is the case under test.
  { script_spec; printf '%s\n' '## Gates for release' '- **Slow scorer:** the captain’s yes'; } > "$SPEC"
  assert_contains "$(climb)" 'gate_slow_scorer=1' "so does the captain's, in bold and with a curly apostrophe"
  local yes
  for yes in "Slow scorer: Josh's yes on 2026-11-30." "Slow scorer: Josh's yes (Nov 30, 2026)" "Slow scorer: Josh's yes."; do
    { script_spec; printf '%s\n' '## Gates for release' "- $yes"; } > "$SPEC"
    assert_contains "$(climb)" 'gate_slow_scorer=1' "and so does the yes with only its date after it: $yes"
  done
  local no
  for no in "Josh's yes is still required before slow scoring" "Slow scorer: Josh's yes is needed first" \
    "Slow scorer: needs Josh's yes" "Slow scorer: Josh's yes?" "Slow scorer: Josh's yes once the timing is known" \
    "A slow scorer waits for Josh's yes" "Slow scorer: Josh's yes expired" "Slow scorer: Josh's yes (revoked)" \
    "Slow scorer: Josh's yes, maybe" "Slow scorer: Josh's yes, 30 Nov, then withdrawn"; do
    { script_spec; printf '%s\n' '## Gates for release' "- $no"; } > "$SPEC"
    assert_not_contains "$(climb)" 'gate_slow_scorer' "a line that only mentions the yes is not the yes: $no"
  done

  printf '%s\n' 'Build shape: climb - script: x' > "$SPEC"
  assert_contains "$(spec)" 'climb=script' 'a hyphen reads like the em dash'
  judged_spec > "$SPEC"
  s=$(spec)
  assert_contains "$s" "$(printf 'shape=climb\nclimb=judged\nbuild=openai-codex/gpt-6.2-sol:high\nscorer=claude-opus-5-5:high\njudges=other-family')" \
    'a judged climb with an en dash and the judges word'
  c=$(climb)
  assert_contains "$c" "$(printf 'screen=yes\nscreen_app=workshop-settings')" 'a Screen line with its app key'
  assert_contains "$c" "$(printf 'part_judges=1\nwork=a settings screen for a mail app\ncriterion=clarity a reader finds each setting at once\nexamples=clarity 4 = docs/__shots__/a.png; 8 = docs/shots/b.png')" \
    'the Judges part, Examples paths read raw'
  assert_contains "$c" "$(printf 'target=clarity 7 higher\nfloor=builds the app builds\nheldback=improves')" 'Done-when items need no numbers'
  assert_equals '' "$(fm_session_runner_climb_check "$s" "$c")" 'the judged example parses whole'
  pass 'climb spec lines are read'
}

# refused <expected-error> <msg>: the brief in $SPEC cannot start.
refused() {
  local out
  out=$(check) && fail "$2 (it was accepted)"
  assert_contains "$out" "$1" "$2"
  case "$out" in error=*) ;; *) fail "$2 (no error line: $out)" ;; esac
}

# script_with <sed-expression>: the worked example edited.
script_with() { script_spec | sed -e "$1" > "$SPEC"; }

test_climb_spec_refusals() {
  printf '%s\n' 'Build shape: climb: x' > "$SPEC"
  assert_contains "$(spec)" 'error=the Build shape line says climb but not script or judged' 'a climb must say its kind'
  script_with 's/; scorer Opus 5.5 high//'
  refused 'the Models line cannot be read: it names no scorer model' 'a climb names its scorer model'
  script_with 's/Models: build/Models: plan claude-opus-5-5 high; build/'
  refused 'the Models line cannot be read: a climb names no plan model' 'a climb has no planning session'
  script_with 's/scorer Opus 5.5 high/scorer Opus 5.5 high; judges two of them/'
  refused "the Models line cannot be read: judges takes only 'other family'" 'judges take only the family rule'
  printf '%s\n' 'Build shape: session by session — x' 'Models: plan claude-opus-5-5 high; build claude-opus-5-5 medium; scorer claude-opus-5-5 high' > "$SPEC"
  assert_contains "$(spec)" "error=the Models line cannot be read: 'scorer' is not plan, build, or range" 'scorer is a word of climbs only'
  script_spec 'Limits: as long as it takes' > "$SPEC"
  refused 'the Limits line cannot be read' 'a Limits line it cannot read'
  script_spec 'Limits: 0 rounds' > "$SPEC"
  refused 'the Limits line cannot be read: a cap of zero' 'a zero cap'
  script_spec 'Limits: 2 rounds, .5 hours' > "$SPEC"
  refused 'the Limits line cannot be read: ".5 hours" is not <n> rounds, <n> hours, or <n> tokens' 'an hours part without its leading digit, never read as 5 hours'
  script_spec 'Limits: 2 rounds, 500k toknes' > "$SPEC"
  refused 'the Limits line cannot be read: "500k toknes" is not <n> rounds, <n> hours, or <n> tokens' 'a misspelt part, never left at its default'
  script_spec 'Limits: 2 rounds, 3 rounds' > "$SPEC"
  refused 'the Limits line cannot be read: it names rounds twice' 'a part named twice'
  script_spec 'Limits:' > "$SPEC"
  refused 'the Limits line cannot be read: it names no rounds, hours, or tokens' 'an empty Limits line'
  script_with 's/^- Models:.*//'
  refused 'it has no Models line' 'Models is required'
  script_with 's/^1\. Target.*//'
  refused 'its Done when has no Target item' 'a Target is required'
  script_with 's/^4\. Held back.*//'
  refused 'its Done when has no Held back item' 'Held back is required'
  script_with 's/^4\. Held back.*/4. Held back: sometimes/'
  refused 'is not Held back: improves' 'Held back takes only improves'
  script_with 's/^1\. Target seconds: 12 or lower/1. Target seconds: twelve or so/'
  refused 'is not Target <name>: <number> or lower|higher' 'a Target it cannot read'
  script_with 's/^1\. Target seconds/1. Target minutes/'
  refused "Target minutes names no score: the Score line's name is seconds" 'a target must name the score'
  script_with 's/^2\. Floor all-run:/2. Floor All Run:/'
  refused 'is not Floor <name>: <what must hold>' 'floor names are one lowercase word'
  script_with 's/^3\. Floor all-pass/3. Floor all-run/'
  refused 'two Floor items name all-run' 'floor names are distinct'
  script_with 's/^4\. Held back: improves/4. Held back: improves\n5. The code is tidy/'
  refused 'a climb holds only Target, Floor and Held back items' 'a numbered item of another kind'
  local key
  for key in 'Goal:Goal' 'May change:May change' 'Screen:Screen' 'Measures:Measures' 'Held-back rule:Held-back rule'; do
    script_with "/^\(\*\*\)\{0,1\}${key%%:*}:/d"
    refused "its Climb part has no ${key#*:} line" "${key#*:} is required"
  done
  script_with '/^Score:/d'
  refused 'a script-scored climb has no Score line' 'a script-scored climb needs its Score'
  script_with 's/^Score: .*/Score: seconds, fast is good/'
  refused 'the Score line is not' 'a Score line it cannot read'
  script_with 's/^Screen: no/Screen: maybe/'
  refused 'the Screen line says neither no nor yes' 'Screen is no or yes'
  script_with 's|^Locked: tests/api|Locked: tests/api/*.py|'
  refused 'the locked path tests/api/*.py has a wildcard' 'no wildcards in a path line'
  script_with 's|^\*\*May change:\*\* .*|May change: src/**/fixtures|'
  refused 'the may change path src/**/fixtures has a wildcard' 'a double star is a wildcard, not bold'
  script_with 's|^Locked: tests/api|Locked: ../other|'
  refused 'the locked path ../other leaves the project' 'a path stays inside the project'
  script_with 's|^Locked: tests/api|Locked: /etc|'
  refused 'the locked path /etc leaves the project' 'an absolute path is refused'
  script_with 's/^Goal: .*/&\nGoal: again/'
  refused 'the Climb part has two goal lines' 'a key said twice'
  script_with 's/^Held-back rule: private note/&\n### Judges\nWork: x/'
  refused 'it has a Judges part, but its Models line does not say judges other family' 'a Judges part needs the judges word'
  script_with 's/scorer Opus 5.5 high/scorer Opus 5.5 high; judges other family/'
  refused 'its Models line says judges other family, but it has no Judges part' 'and the judges word needs the part'
  judged_spec | sed '/^Capture:/d' > "$SPEC"
  refused 'a judged climb has no Capture line' 'a judged climb names its captures'
  judged_spec | sed 's/^Target clarity/Target speed/' > "$SPEC"
  refused 'Target speed names no Criterion' 'a judged target names a criterion'
  judged_spec | sed 's/^Examples clarity/Examples speed/' > "$SPEC"
  refused 'Examples speed names no Criterion' 'examples belong to a criterion'
  pass 'climb specs missing or garbling a required line are refused'
}

test_climb_mode() {
  local brief=$DATA/w1/launch-brief.md
  { script_spec; fm_session_runner_brief_section fm/w1; } > "$brief"
  assert_equals climb "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" 'a climb spec build is a climb'
  assert_equals 1 "$(fm_session_runner_opted_in "$DATA" w1 >/dev/null && echo 0 || echo 1)" 'it is never run item by item'
  printf 'kind=ship\nspawn_gen=s1.1.1\n' > "$STATE/w1.meta"
  assert_equals busy "$(fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 100)" 'a pass hands a climb to the climb runner, which waits for the first turn to end'
  assert_equals '' "$(fm_session_runner_get "$STATE" w1 outcome)" 'and records no session run'
  { script_spec; fm_session_runner_brief_section fm/w1 forced; } > "$brief"
  assert_equals climb "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" 'the session-by-session line does not make a climb item by item'
  script_spec > "$brief"
  assert_equals unscaffolded "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" 'a climb without the spec build section'
  assert_equals unscaffolded "$(fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 100)" 'is not run'
  assert_contains "$(cut -f5 "$STATE/.wake-queue")" "its spec's Build shape is a climb, but its brief was made without bin/fm-brief.sh --spec-build" 'and firstmate is told so'
  pass 'a climb brief is a climb, never an item-by-item run'
}

# shellcheck disable=SC2016 # the backticks are literal brief text.
test_climb_brief_part() {
  local home=$TMP_ROOT/brief-home brief
  mkdir -p "$home/data" "$home/state" "$home/config"
  FM_HOME=$home bash "$ROOT/bin/fm-brief.sh" c1 demo --mode direct-PR --spec-build >/dev/null || fail 'a spec-build brief is made'
  brief=$(cat "$home/data/c1/brief.md")
  assert_contains "$brief" "$(printf '## Climb build\nThis part applies when the spec'"'"'s `Build shape:` line starts with "climb", and then the Notes and Session by session parts above do not')" \
    'a spec-build brief carries the climb part'
  assert_contains "$brief" 'In your first session, end your turn at once, without reading the code, planning, building, or writing `PROGRESS.md`.' 'which ends the first turn at once'
  assert_contains "$brief" 'While the climb runs, do not change `fm/c1`, look for or run its scorer, or append status lines.' 'leaves the branch to the runner'
  assert_contains "$brief" 'open the pull request as the Definition of done says, with `Closes #<n>` and the Report fields the note gives' 'and opens the pull request when told'
  { script_spec; fm_session_runner_brief_section fm/w1; } > "$SPEC"
  local before
  before=$(script_spec > "$TMP_ROOT/bare.md"; fm_session_runner_climb "$TMP_ROOT/bare.md")
  assert_equals "$before" "$(climb)" "the climb part is not read as the spec's Climb part"
  assert_equals "$(fm_session_runner_climb_part "$TMP_ROOT/bare.md" builder)" "$(fm_session_runner_climb_part "$SPEC" builder)" 'nor as its Builder part'
  pass 'a spec-build brief tells the window to leave a climb to the runner'
}

# shellcheck disable=SC2016 # the backticks are literal brief text.
test_climb_part_reader() {
  script_spec > "$SPEC"
  assert_equals "$(printf '%s\n' 'Goal: The API tests finish sooner because their **shared** setup does less work.' \
    'Score: seconds, wall-clock seconds, lower is better' '**May change:** `tests/__support__/`; ./src/fixtures; tests/conftest.py' \
    'Locked: tests/api; pyproject.toml' 'Screen: no')" "$(fm_session_runner_climb_part "$SPEC" builder)" 'the Builder part word for word'
  assert_equals "$(printf '%s\n' 'Measures: wall-clock time of the tests in tests/api, median of three runs' 'Held-back rule: private note')" \
    "$(fm_session_runner_climb_part "$SPEC" scorer)" 'the Scorer part, up to the next heading of its level or above'
  script_spec | perl -pe 's/^/> /; s/^> Screen: no\n/> ```\n> ## not a heading\n> ```\n> Screen: no\n/' > "$SPEC"
  assert_contains "$(fm_session_runner_climb_part "$SPEC" builder)" "$(printf '```\n## not a heading\n```\nScreen: no')" 'quote markers dropped, a heading in a code fence kept as text'
  fm_session_runner_climb_part "$SPEC" judges >/dev/null && fail 'a part the spec lacks fails'
  printf '## Climb\nGoal: faster\n' > "$SPEC"
  fm_session_runner_climb_part "$SPEC" builder >/dev/null && fail 'a Climb part without sub-headings has no Builder part'
  pass 'a Climb sub-part is read word for word'
}

# --- the private folder, the note, the scorer worker, the lock --------------

WORKER=$TMP_ROOT/worker-standin.sh
WORKER_LOG=$TMP_ROOT/worker
NOW=$(date +%s)
CLIMB_DIR=$DATA/climbs/widgets/7

# The headless worker stand-in: records its arguments, folder, environment,
# and prompt, writes a scorer when it is the scorer worker, runs the shell
# text FM_TEST_BUILD in the project copy when it is the builder (exiting with
# its status), and prints a Claude result event with its tokens.
cat > "$WORKER" <<'EOF'
#!/usr/bin/env bash
log=$FM_TEST_WORKER_LOG
mkdir -p "$log"
printf '%s\n' "$*" >> "$log/calls"
pwd -P > "$log/pwd"
printf '%s\n' "${GH_TOKEN-unset}" > "$log/gh-token"
{ gh auth status; printf 'gh=%s\n' "$?"; board.py publish x; printf 'board=%s\n' "$?"; } > "$log/fence" 2>&1
cat > "$log/prompt"
rc=0
if [ "$1" = builder ] && [ -n "${FM_TEST_BUILD:-}" ]; then sh -c "$FM_TEST_BUILD" || rc=$?; fi
if [ "$1" = scorer ]; then
  # The toy scorer: the score is the number in n.txt (doubled on the
  # held-back cases); all-run fails without tests/api/t.py, all-pass fails
  # with a file named broken, at the top or in src/fixtures. FM_TEST_SCORER_MODES gives each scorer run's
  # mode in turn: good, noisy (visible scores alternate by one), lax (floors
  # never fail), flat (worse.patch makes it better), garbled (no SCORE line),
  # empty (delivers nothing), slow (the first scoring takes two seconds),
  # linked (scorer/score is a link to a file outside scorer/), slow2 (the
  # second scoring takes two seconds), flaky (the second scoring fails
  # all-pass), hbfail (the held-back cases fail all-run), met (visible
  # scores are 25 lower, so the start meets the target),
  # fitted (the held-back cases always score as the start does).
  run=$(grep -c '^scorer ' "$log/calls")
  mode=$(printf '%s\n' ${FM_TEST_SCORER_MODES:-good} | sed -n "${run}p")
  mode=${mode:-good}
  if [ "$mode" != empty ]; then
    mkdir -p scorer
    printf '%s\n' "$mode" > scorer/mode
    cat > scorer/score <<'SCORE'
#!/bin/sh
mode=$(cat "$(dirname "$0")/mode")
count=$FM_TEST_WORKER_LOG/scorings
c=$(( $(cat "$count" 2>/dev/null || echo 0) + 1 ))
echo "$c" > "$count"
echo "$mode" >> "$FM_TEST_WORKER_LOG/modes"
[ "$mode" != slow ] || [ "$c" != 1 ] || sleep 2
[ "$mode" != slow2 ] || [ "$c" != 2 ] || sleep 2
n=$(cat "$1/n.txt")
[ "$mode" != fitted ] || [ "$2" != held-back ] || n=30
if [ "$2" = held-back ]; then n=$((n * 2)); elif [ "$mode" = noisy ]; then n=$((n + c % 2)); fi
run=pass ok=pass
[ -f "$1/tests/api/t.py" ] || run=fail
[ ! -f "$1/broken" ] && [ ! -f "$1/src/fixtures/broken" ] || ok=fail
[ "$mode" != lax ] || { run=pass; ok=pass; }
[ "$mode" != flaky ] || [ "$c" != 2 ] || ok=fail
[ "$mode" != hbfail ] || [ "$2" != held-back ] || run=fail
[ "$mode" != met ] || [ "$2" = held-back ] || n=$((n - 25))
# snoop: tries to read and write past its fence, and to reach the network,
# writing what it managed to the log.
if [ "$mode" = snoop ]; then
  d=$(dirname "$(dirname "$0")")
  { cat "$d/results" >/dev/null 2>&1 && echo read-results; cat "$d/spec.md" >/dev/null 2>&1 && echo read-spec
    cat "$d/scorer.failed-1/worse.patch" >/dev/null 2>&1 && echo read-failed; touch "$d/planted" 2>/dev/null && echo wrote-private
    touch "$(dirname "$0")/planted" 2>/dev/null && echo wrote-scorer; cat "$(dirname "$0")/mode" >/dev/null 2>&1 && echo read-scorer
    touch "$1/made" 2>/dev/null && echo wrote-copy
    if [ -n "${FM_TEST_NET:-}" ]; then
      perl -MIO::Socket::INET -e 'exit(IO::Socket::INET->new(PeerAddr => "127.0.0.1:443", Timeout => 3) ? 0 : 1)' 2>/dev/null && echo reached-https
    fi
  } >> "$FM_TEST_WORKER_LOG/snoop"
fi
echo "ran some tests"
[ "$mode" != garbled ] || { echo "score: $n"; exit 0; }
# After the dry run's seven scorings: crashy prints an all-pass line, then
# fails; twice names a floor twice, fail then pass.
[ "$mode" != crashy ] || [ "$c" -le 7 ] || { echo "SCORE 1; all-run=pass; all-pass=pass"; exit 3; }
[ "$mode" != twice ] || [ "$c" -le 7 ] || { echo "SCORE 1; all-run=fail; all-run=pass; all-pass=pass"; exit 0; }
# leaky: after the dry run, its held-back reading names a case in a field of
# its own.
[ "$mode" != leaky ] || [ "$c" -le 7 ] || [ "$2" != held-back ] || { echo "SCORE 20; all-run=pass; all-pass=pass; case=secret-case-17"; exit 0; }
echo "SCORE $n; all-run=$run; all-pass=$ok"
SCORE
    chmod +x scorer/score
    # linked: the score command is a link to a file outside scorer/.
    if [ "$mode" = linked ]; then mv scorer/score "$log/linked-score"; ln -s "$log/linked-score" scorer/score; fi
    worse=60
    [ "$mode" != flat ] || worse=29
    printf 'diff --git a/n.txt b/n.txt\n--- a/n.txt\n+++ b/n.txt\n@@ -1 +1 @@\n-30\n+%s\n' "$worse" > scorer/worse.patch
    printf 'diff --git a/tests/api/t.py b/tests/api/t.py\ndeleted file mode 100644\n--- a/tests/api/t.py\n+++ /dev/null\n@@ -1 +0,0 @@\n-test\n' > scorer/broken-all-run.patch
    printf 'diff --git a/broken b/broken\nnew file mode 100644\n--- /dev/null\n+++ b/broken\n@@ -0,0 +1 @@\n+x\n' > scorer/broken-all-pass.patch
  fi
fi
[ -n "${FM_TEST_NO_USAGE:-}" ] || printf '{"type":"result","usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":500,"cache_creation_input_tokens":7}}\n'
exit "$rc"
EOF
chmod +x "$WORKER"
export FM_CLIMB_WORKER=$WORKER FM_TEST_WORKER_LOG=$WORKER_LOG
# The fence passes a worker only a bare environment and lets it write only
# its own folders, so the stand-in's variables and its log are named to it.
export FM_CLIMB_TEST_ENV='FM_TEST_WORKER_LOG FM_TEST_BUILD FM_TEST_SCORER_MODES FM_TEST_NO_USAGE FM_TEST_TOY_COUNT FM_TEST_TOY_PLAN FM_TEST_NET'
export FM_CLIMB_TEST_RW=$WORKER_LOG
# Off macOS there is no sandbox-exec, so a stand-in runs the command as it is;
# test_climb_sandbox then checks only that a climb needs a sandbox.
# A test of what the runner does when a worker gets past its fence uses the
# same stand-in.
PASS_SANDBOX=$TMP_ROOT/sandbox-standin.sh
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > "$PASS_SANDBOX"
chmod +x "$PASS_SANDBOX"
[ "$(uname -s)" = Darwin ] || export FM_CLIMB_SANDBOX_EXEC=$PASS_SANDBOX

# climb_task <id> [held-back-rule]: a ship task on a real branch whose brief
# is the worked example with a Spec link, as bin/fm-brief.sh --spec-build
# writes it, with the toy's n.txt added to May change.
climb_task() {
  local id=$1 rule=${2:-private note} wt=$TMP_ROOT/wt-$1
  fm_test_remove_tree "$wt"
  fm_test_remove_tree "$DATA/$id"
  fm_test_remove_tree "$WORKER_LOG"
  rm -f "$STATE/$id".* "$STATE/.wake-queue" "$STATE/.wake-queue.seq"
  mkdir -p "$wt" "$DATA/$id"
  git -C "$wt" init -q -b main
  fm_git_identity
  printf '30\n' > "$wt/n.txt"
  mkdir -p "$wt/tests/api"
  printf 'test\n' > "$wt/tests/api/t.py"
  git -C "$wt" add -A
  git -C "$wt" commit -q -m start
  git -C "$wt" checkout -q -b "fm/$id"
  fm_test_remove_tree "$TMP_ROOT/remote-$id.git"
  git init -q --bare "$TMP_ROOT/remote-$id.git"
  git -C "$wt" remote add origin "$TMP_ROOT/remote-$id.git"
  printf 'kind=ship\nharness=pi\nworktree=%s\nbranch=fm/%s\nspawn_gen=s%s.1.1\nproject=%s/projects/widgets\n' \
    "$wt" "$id" "$((NOW - 600))" "$TMP_ROOT" > "$STATE/$id.meta"
  { printf 'Spec: https://github.com/acme/widgets/issues/7\n'
    script_spec | sed -e "s|^Held-back rule: private note|Held-back rule: $rule|" -e 's|tests/conftest.py$|tests/conftest.py; n.txt|'
    fm_session_runner_brief_section "fm/$id"; } > "$DATA/$id/launch-brief.md"
}

step() { fm_climb_step "$CONFIG" "$STATE" "$DATA" "$STATE/$1.meta" "$1" "$NOW"; }
crec() { fm_session_runner_get "$STATE" "$1" "$2"; }

test_climb_private_folder() {
  local rev
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  rev=$(git -C "$TMP_ROOT/wt-w2" rev-parse fm/w2)
  fm_climb_start "$STATE" "$DATA" "$STATE/w2.meta" w2 "$NOW" || fail 'the climb starts'
  assert_equals "$CLIMB_DIR" "$(crec w2 climb_dir)" "the private folder is data/climbs/<repo>/<issue> from the Spec line"
  assert_equals '' "$(diff "$DATA/w2/launch-brief.md" "$CLIMB_DIR/spec.md")" 'the spec is copied as it stands'
  assert_equals w2 "$(cat "$CLIMB_DIR/task")" 'the folder names its task'
  assert_equals "$(printf '30\ntest')" "$(cat "$CLIMB_DIR/start/n.txt" "$CLIMB_DIR/start/tests/api/t.py")" 'start/ holds the starting commit'
  assert_absent "$CLIMB_DIR/start/.git" 'as files, not a repository'
  assert_equals "$rev" "$(crec w2 start_rev)" 'the starting commit is recorded'
  assert_equals "$(printf 'climb-scorer\n%s\n10\n6\n20000000' "$((NOW - 600))")" \
    "$(printf '%s\n' "$(crec w2 phase)" "$(crec w2 first)" "$(crec w2 limit_rounds)" "$(crec w2 limit_hours)" "$(crec w2 limit_tokens)")" \
    'with no private note asked for it goes to the scorer, timed from the first launch, with the default caps'
  printf 'edited later\n' >> "$DATA/w2/launch-brief.md"
  assert_not_contains "$(cat "$CLIMB_DIR/spec.md")" 'edited later' 'a later edit to the brief does not reach the copy'
  climb_task w3 'the tests in tests/jobs'
  assert_equals start-refused "$(step w3)" 'another task with the same spec link'
  assert_equals stopped "$(crec w3 outcome)" 'is stopped'
  assert_contains "$(crec w3 reason)" "the climb cannot start: its private folder $CLIMB_DIR belongs to task w2" 'with why'
  assert_contains "$(cut -f5 "$STATE/.wake-queue")" 'check: session-runner w3 stopped' 'and firstmate is told'
  assert_equals w2 "$(cat "$CLIMB_DIR/task")" "and the folder stays w2's"
  fm_test_remove_tree "$DATA/climbs"
  climb_task w4 'the tests in tests/jobs'
  sed -i.bak '/^Spec: /d' "$DATA/w4/launch-brief.md"
  fm_climb_start "$STATE" "$DATA" "$STATE/w4.meta" w4 "$NOW" || fail 'a climb with no Spec line starts'
  assert_equals "$DATA/climbs/widgets/w4" "$(crec w4 climb_dir)" 'without a Spec line the folder is <project>/<task>'
  pass 'a climb takes its private copies in its own folder'
}

test_climb_private_note_gate() {
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2
  assert_equals note-waiting "$(step w2)" 'a private-note climb waits for the note'
  assert_equals note-waiting "$(step w2)" 'and keeps waiting'
  assert_equals 1 "$(grep -c 'climb-note' "$STATE/.wake-queue")" 'firstmate is told once'
  assert_contains "$(cut -f5 "$STATE/.wake-queue")" "file the architect's note at $CLIMB_DIR/note.md" 'where to file the note'
  assert_absent "$WORKER_LOG/calls" 'no scorer worker starts without the note'
  printf 'Hold back the tests in tests/jobs.\n' > "$CLIMB_DIR/note.md"
  assert_equals scorer-ran "$(step w2)" 'the note filed, the scorer worker runs'
  assert_equals climb-dryrun "$(crec w2 phase)" 'and the climb moves on to the dry run'
  assert_contains "$(cat "$WORKER_LOG/prompt")" 'Hold back the tests in tests/jobs.' 'the scorer worker is given the note'
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2
  assert_equals note-waiting "$(step w2)" 'a climb waiting for its note'
  fm_session_runner_set "$STATE" w2 "first=$(( $(date +%s) - 6 * 3600 - 5 ))"
  printf 'Hold back the tests in tests/jobs.\n' > "$CLIMB_DIR/note.md"
  assert_equals stopped "$(step w2)" 'whose note comes after its hours ran out'
  assert_absent "$WORKER_LOG/calls" 'starts no scorer worker'
  assert_contains "$(crec w2 reason)" 'it reached its limit of 6 hours' 'and says why'
  pass 'a climb with a private note waits for it'
}

test_climb_scorer_worker() {
  local prompt
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  printf '%s\n' '{"rules":[{"use":[{"harness":"claude","model":"claude-opus-5-5","effort":"high"}]}],"default":{"harness":"pi","model":"openai-codex/gpt-6.2-sol"}}' > "$CONFIG/crew-dispatch.json"
  assert_equals scorer-ran "$(GH_TOKEN=secret-token step w2)" 'the scorer worker runs'
  rm -f "$CONFIG/crew-dispatch.json"
  assert_equals 'scorer claude claude-opus-5-5 high' "$(cat "$WORKER_LOG/calls")" 'on the scorer model, on the harness the dispatch config names for it'
  assert_equals "$(cd "$CLIMB_DIR" && pwd -P)" "$(cat "$WORKER_LOG/pwd")" 'in the private folder'
  assert_equals unset "$(cat "$WORKER_LOG/gh-token")" 'without the GitHub token'
  assert_contains "$(cat "$WORKER_LOG/fence")" "$(printf 'gh is not available to a climb worker\ngh=1')" 'gh refuses'
  assert_contains "$(cat "$WORKER_LOG/fence")" "$(printf 'board.py is not available to a climb worker\nboard=1')" 'and so does the board'
  prompt=$(cat "$WORKER_LOG/prompt")
  assert_contains "$prompt" 'Measures: wall-clock time of the tests in tests/api, median of three runs' 'the prompt carries the Scorer lines'
  assert_contains "$prompt" 'Held-back rule: the tests in tests/jobs' 'and the held-back rule'
  assert_contains "$prompt" 'Score: seconds, wall-clock seconds, lower is better' 'and the Score line'
  assert_contains "$prompt" 'Target seconds: 12 or lower' 'and the target'
  assert_contains "$prompt" 'Floor all-run: every test in tests/api that ran at the start still runs' 'and the floors'
  assert_contains "$prompt" 'May change (the only paths the builder may change): tests/__support__; src/fixtures; tests/conftest.py' 'and the paths'
  assert_contains "$prompt" 'scorer/broken-all-pass.patch' 'and one broken copy per floor to deliver'
  assert_not_contains "$prompt" 'shared setup does less work' 'but not the Goal'
  assert_absent "$TMP_ROOT/wt-w2/scorer" 'nothing is written into the project copy'
  assert_equals '{"kind":"scorer","run":1,"model":"claude-opus-5-5","exit":0,"tokens":{"input":100,"output":20,"cache_read":500,"cache_write":7}}' \
    "$(jq -c '{kind, run, model, exit, tokens}' "$CLIMB_DIR/results")" 'the run is recorded with its tokens'
  assert_equals 127 "$(crec w2 climb_tokens)" 'input, output, and cache writes count toward the cap'
  assert_present "$DATA/w2/climb/scorer-1.jsonl" 'its session record is kept with the task'
  fm_test_remove_tree "$DATA/climbs"
  climb_task w5 'the tests in tests/jobs'
  step w5 >/dev/null
  assert_equals 'scorer pi claude-opus-5-5 high' "$(cat "$WORKER_LOG/calls")" "with no dispatch profile for the model, the task's own harness"
  pass 'the scorer worker runs fenced in the private folder'
}

test_climb_lock() {
  local dir=$TMP_ROOT/lockdir
  fm_test_remove_tree "$dir"
  mkdir -p "$dir/scorer/cases"
  printf 'echo SCORE 1\n' > "$dir/scorer/score"
  printf 'case\n' > "$dir/scorer/cases/a"
  rm -f "$STATE/w6.session-runner"
  fm_climb_lock_ok "$STATE" w6 "$dir" || fail 'before the lock nothing is checked'
  fm_climb_lock "$STATE" w6 "$dir" || fail 'the scorer locks'
  assert_equals "$(printf '%s  scorer/cases/a\n%s  scorer/score' "$(_fm_climb_sha "$dir/scorer/cases/a")" "$(_fm_climb_sha "$dir/scorer/score")")" \
    "$(cat "$dir/lock")" 'lock lists each file with its fingerprint'
  assert_equals "$(_fm_climb_sha "$dir/lock")" "$(crec w6 climb_lock)" "the run record keeps lock's own fingerprint"
  [ ! -w "$dir/scorer/score" ] || fail 'the scorer files are read-only'
  fm_climb_lock_ok "$STATE" w6 "$dir" || fail 'an unchanged scorer passes'
  chmod u+w "$dir/scorer/cases/a"
  printf 'casf\n' > "$dir/scorer/cases/a"
  assert_contains "$(fm_climb_lock_ok "$STATE" w6 "$dir")" 'a scorer file' 'one changed byte is caught'
  printf 'case\n' > "$dir/scorer/cases/a"
  fm_climb_lock_ok "$STATE" w6 "$dir" || fail 'restored, it passes again'
  printf 'x\n' > "$dir/scorer/cases/b"
  assert_contains "$(fm_climb_lock_ok "$STATE" w6 "$dir")" 'appeared' 'an added file is caught'
  rm -f "$dir/scorer/cases/b"
  chmod u+w "$dir/lock"
  printf 'x  scorer/new\n' >> "$dir/lock"
  assert_contains "$(fm_climb_lock_ok "$STATE" w6 "$dir")" "the scorer's lock list" 'an edited lock is caught'
  rm -f "$dir/lock" "$STATE/w6.session-runner"
  chmod -R u+w "$dir/scorer"
  printf 'echo SCORE 2\n' > "$dir/outside"
  ln -s "$dir/outside" "$dir/scorer/link"
  fm_climb_lock "$STATE" w6 "$dir" && fail 'a scorer folder holding a link cannot be locked'
  rm -f "$dir/scorer/link"
  fm_climb_lock "$STATE" w6 "$dir" || fail 'without the link it locks'
  chmod u+w "$dir/scorer/score"
  rm -f "$dir/scorer/score"
  ln -s "$dir/outside" "$dir/scorer/score"
  assert_contains "$(fm_climb_lock_ok "$STATE" w6 "$dir")" 'is no longer a plain file' 'a locked file swapped for a link is caught'
  rm -f "$dir/scorer/score"
  printf 'echo SCORE 1\n' > "$dir/scorer/score"
  fm_climb_lock_ok "$STATE" w6 "$dir" || fail 'the file put back, it passes'
  printf 'echo SCORE 3\n' > "$dir/outside"
  fm_climb_lock_ok "$STATE" w6 "$dir" || fail 'and a file outside scorer/ is no part of the lock'
  fm_test_remove_tree "$dir"
  pass 'the locked scorer catches any change'
}

# --- the dry run --------------------------------------------------------------

# dry_task <id> <scorer-modes>: a fresh climb, no private note, whose scorer
# runs take the given modes in turn.
dry_task() {
  fm_test_remove_tree "$DATA/climbs"
  climb_task "$1" 'the tests in tests/jobs'
  export FM_TEST_SCORER_MODES=$2
}
scorings() { jq -c 'select(.kind == "scoring") | [.label, .set, .patch, .score, .failed]' "$CLIMB_DIR/results" | paste -sd ' ' -; }

test_climb_dryrun_passes() {
  local tmp=$TMP_ROOT/tmp rev
  dry_task w2 noisy
  rev=$(git -C "$TMP_ROOT/wt-w2" rev-parse fm/w2)
  fm_test_remove_tree "$tmp"
  mkdir -p "$tmp"
  assert_equals scorer-ran "$(step w2)" 'the scorer worker runs first'
  assert_equals dryrun-passed "$(TMPDIR=$tmp step w2)" 'then the dry run passes'
  assert_equals "$(printf 'climb-round\n30.5\n1\n60\n0\n30.5\n%s\nSCORE 30.5; all-run=pass; all-pass=pass' "$rev")" \
    "$(for k in phase start_score noise hb_start hb_noise best best_rev best_line; do crec w2 "$k"; done)" \
    'the start scores the middle of two readings, their gap is the noise, the held-back start is kept, and the rounds start from the start'
  assert_equals '["dry-start","visible",null,31,[]] ["dry-start","visible",null,30,[]] ["dry-start","held-back",null,60,[]] ["dry-start","held-back",null,60,[]] ["dry-worse","visible","worse.patch",61,[]] ["dry-broken-all-run","visible","broken-all-run.patch",30,["all-run"]] ["dry-broken-all-pass","visible","broken-all-pass.patch",31,["all-pass"]]' \
    "$(scorings)" 'twice visible, twice held back, the worse copy, and each broken copy, each on a fresh copy'
  assert_equals '{"passed":true,"noise":1}' "$(jq -c 'select(.kind == "dryrun") | {passed, noise}' "$CLIMB_DIR/results")" 'the dry run is recorded'
  [ "$(crec w2 score_secs)" -ge 0 ] 2>/dev/null || fail 'the first scoring is timed'
  assert_equals "$(_fm_climb_sha "$CLIMB_DIR/lock")" "$(crec w2 climb_lock)" 'the scorer is locked'
  fm_climb_lock_ok "$STATE" w2 "$CLIMB_DIR" || fail 'and its lock holds'
  [ ! -w "$CLIMB_DIR/scorer/score" ] || fail 'the scorer files are read-only'
  assert_equals '' "$(git -C "$TMP_ROOT/wt-w2" status --porcelain)" 'the project copy is untouched'
  assert_equals '' "$(ls -A "$tmp")" 'no temporary copy is left behind'
  assert_equals round-no-change "$(step w2)" 'the next step is a round'
  pass 'the dry run measures the noise, checks the worse and broken copies, and locks the scorer'
}

test_climb_scoring_fence() {
  local snoop=$WORKER_LOG/snoop copy=$TMP_ROOT/snoop-copy listener='' k want
  if [ "$(uname -s)" != Darwin ]; then
    pass 'skip: a scoring is fenced by sandbox-exec, on macOS'
    return 0
  fi
  dry_task w2 snoop
  # An HTTPS port on this machine, where one can be opened, for the network check.
  rm -f "$TMP_ROOT/https"
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => 443, ReuseAddr => 1) or exit 1;
    open(my $f, ">", $ARGV[0]) or die; print $f "up\n"; close $f;
    while (my $c = $s->accept) { close $c }' "$TMP_ROOT/https" 2>/dev/null &
  listener=$!
  for k in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP_ROOT/https" ] || sleep 0.2; done
  FM_TEST_NET=
  [ ! -s "$TMP_ROOT/https" ] || FM_TEST_NET=1
  export FM_TEST_NET
  assert_equals scorer-ran "$(step w2)" 'the scorer worker writes a scorer that snoops'
  mkdir -p "$CLIMB_DIR/scorer.failed-1" "$copy/tests/api"
  cp "$CLIMB_DIR/scorer/worse.patch" "$CLIMB_DIR/scorer.failed-1/"
  printf '30\n' > "$copy/n.txt"
  printf 'test\n' > "$copy/tests/api/t.py"
  ( cd "$CLIMB_DIR" && scorer/score "$copy" visible ) >/dev/null
  want="read-results read-spec read-failed wrote-private wrote-scorer read-scorer wrote-copy${FM_TEST_NET:+ reached-https}"
  assert_equals "$want" "$(paste -sd ' ' "$snoop")" 'outside a fence it reaches everything, so the check below is not vacuous'
  rm -f "$snoop" "$CLIMB_DIR/planted" "$CLIMB_DIR/scorer/planted"
  fm_test_remove_tree "$copy"
  assert_equals dryrun-passed "$(step w2)" 'fenced, the same scorer still scores'
  assert_equals 'read-scorer wrote-copy' "$(sort -u "$snoop" | paste -sd " " -)" \
    'but on every scoring it read only scorer/, wrote only its copy, and reached no network'
  [ ! -e "$CLIMB_DIR/planted" ] && [ ! -e "$CLIMB_DIR/scorer/planted" ] || fail 'nothing was planted in the private folder'
  [ -z "$listener" ] || { kill "$listener" 2>/dev/null; wait "$listener" 2>/dev/null; }
  unset FM_TEST_NET
  pass 'a scoring may read only the scorer, write only its fresh copy, and reach no network'
}

test_climb_copies_as_checked_out() {
  local wt=$TMP_ROOT/wt-w2
  dry_task w2 good
  # git archive would leave t.py out, failing the all-run floor, and fill in stamp.txt.
  printf 'tests/api/t.py export-ignore\nstamp.txt export-subst\n' > "$wt/.gitattributes"
  # shellcheck disable=SC2016 # the dollar signs are the file's own text.
  printf '$Format:%%H$\n' > "$wt/stamp.txt"
  git -C "$wt" add -A
  git -C "$wt" commit -q -m 'export-only attributes'
  assert_equals scorer-ran "$(step w2)" 'the scorer worker runs'
  # shellcheck disable=SC2016 # the dollar signs are the file's own text.
  assert_equals '$Format:%H$' "$(cat "$CLIMB_DIR/start/stamp.txt")" 'its copy of the start has each file as a checkout has it'
  [ -f "$CLIMB_DIR/start/tests/api/t.py" ] || fail 'export-ignore leaves no file out of it'
  assert_equals dryrun-passed "$(step w2)" 'and every scoring copy has the files a checkout has, so the floors pass as they do in one'
  pass 'a climb copies each version as a checkout has it, never as an export would'
}

test_climb_dryrun_worse_not_worse() {
  local why
  dry_task w2 'flat good'
  step w2 >/dev/null
  assert_equals dryrun-retry "$(step w2)" 'a worse copy that scores better fails the dry run'
  why="the known-worse copy (worse.patch) scored 29, not worse than the starting version's 30 by more than the noise of 0"
  assert_equals "$why" "$(cat "$CLIMB_DIR/dryrun-1.why")" 'with why'
  assert_equals climb-scorer "$(crec w2 phase)" 'a fresh scorer worker is next'
  assert_present "$CLIMB_DIR/scorer.failed-1/worse.patch" 'the failed scorer is moved aside'
  assert_absent "$CLIMB_DIR/scorer/worse.patch" 'and the fresh worker starts with an empty scorer folder'
  assert_equals '' "$(crec w2 climb_lock)" 'nothing is locked'
  assert_equals scorer-ran "$(step w2)" 'the second scorer worker runs'
  assert_contains "$(cat "$WORKER_LOG/prompt")" "$(printf '## A first scorer failed its dry run\n\n%s' "$why")" 'told why the first failed'
  assert_equals dryrun-passed "$(step w2)" 'and its scorer passes'
  dry_task w3 'flat flat'
  step w3 >/dev/null
  step w3 >/dev/null
  step w3 >/dev/null
  assert_equals dryrun-failed "$(step w3)" 'a second failure'
  assert_equals stopped "$(crec w3 outcome)" 'stops the climb'
  assert_equals "the climb's scorer failed its dry run twice: first $why; then $why" "$(crec w3 reason)" 'with both reasons'
  assert_contains "$(cut -f5 "$STATE/.wake-queue")" 'check: session-runner w3 stopped' 'and firstmate is told'
  assert_equals 2 "$(grep -c '^scorer ' "$WORKER_LOG/calls")" 'after exactly two scorer workers'
  pass 'a worse copy that is not worse gets one fresh scorer, then stops the climb'
}

test_climb_dryrun_floor_never_fails() {
  dry_task w2 'lax lax'
  step w2 >/dev/null
  assert_equals dryrun-retry "$(step w2)" 'floors that never fail fail the dry run'
  assert_equals "$(printf 'broken-all-run.patch did not make the all-run floor fail\nbroken-all-pass.patch did not make the all-pass floor fail')" \
    "$(cat "$CLIMB_DIR/dryrun-1.why")" 'naming each floor'
  step w2 >/dev/null
  assert_equals dryrun-failed "$(step w2)" 'twice'
  assert_contains "$(crec w2 reason)" 'failed its dry run twice: first broken-all-run.patch did not make the all-run floor fail; broken-all-pass.patch' 'stops with both'
  pass 'a floor the broken copy cannot fail gets one fresh scorer, then stops the climb'
}

test_climb_dryrun_unreadable() {
  dry_task w2 'empty garbled'
  step w2 >/dev/null
  assert_equals dryrun-retry "$(step w2)" 'a scorer that delivered nothing fails the dry run'
  assert_equals "$(printf 'scorer/score is missing, not executable, or not a plain file\nscorer/worse.patch is missing\nscorer/broken-all-run.patch is missing\nscorer/broken-all-pass.patch is missing')" \
    "$(cat "$CLIMB_DIR/dryrun-1.why")" 'naming what is missing'
  step w2 >/dev/null
  assert_equals dryrun-failed "$(step w2)" 'a score line it cannot read fails it too'
  assert_contains "$(crec w2 reason)" 'then scoring the starting version: its last line is not SCORE <number>; <floor>=pass|fail; ... (exit status 0)' 'as a void reading'
  assert_equals '"void"' "$(jq -c 'select(.kind == "scoring") | .reading' "$CLIMB_DIR/results" | head -n 1)" 'recorded as void'
  pass 'a missing or unreadable scorer fails the dry run'
}

test_climb_dryrun_start_floors() {
  dry_task w2 'flaky hbfail'
  step w2 >/dev/null
  assert_equals dryrun-retry "$(step w2)" 'a start that fails a floor on its second visible scoring fails the dry run'
  assert_equals 'the starting version fails the all-pass floor on its second scoring' "$(cat "$CLIMB_DIR/dryrun-1.why")" 'naming the floor and the scoring'
  step w2 >/dev/null
  assert_equals dryrun-failed "$(step w2)" 'so does one that fails a floor on the held-back cases'
  assert_contains "$(crec w2 reason)" 'then the starting version fails the all-run floor on the held-back cases; the starting version fails the all-run floor on the held-back cases, scored a second time' \
    'on both held-back scorings'
  dry_task w3 'met met'
  step w3 >/dev/null
  assert_equals dryrun-retry "$(step w3)" 'a start that already meets its target fails the dry run'
  assert_equals 'the starting version already meets its target, scoring 5' "$(cat "$CLIMB_DIR/dryrun-1.why")" 'so no unchanged version reaches the held-back scoring'
  pass 'every scoring that qualifies the start must pass its floors, and the start must not already meet its target'
}

test_climb_dryrun_linked_scorer() {
  dry_task w2 'linked linked'
  step w2 >/dev/null
  assert_equals dryrun-retry "$(step w2)" 'a score command delivered as a link fails the dry run'
  assert_equals "$(printf 'scorer/score is missing, not executable, or not a plain file\nscorer/score is not a plain file or folder, so the lock could not hold it')" \
    "$(cat "$CLIMB_DIR/dryrun-1.why")" 'saying the lock could not hold it'
  assert_equals '[]' "$(jq -sc 'map(select(.kind == "scoring"))' "$CLIMB_DIR/results")" 'before it is ever run'
  step w2 >/dev/null
  assert_equals dryrun-failed "$(step w2)" 'twice stops the climb'
  assert_equals '' "$(crec w2 climb_lock)" 'with nothing locked'
  pass 'a scorer the lock cannot hold whole fails its dry run'
}

test_climb_dryrun_slow_scorer() {
  printf 'climb-score-seconds=1\n' > "$CONFIG/session-runner"
  dry_task w2 slow
  step w2 >/dev/null
  assert_equals dryrun-slow "$(step w2)" 'a scoring slower than climb-score-seconds'
  assert_equals stopped "$(crec w2 outcome)" 'stops the climb before round 1'
  assert_contains "$(crec w2 reason)" "seconds, over the 1 seconds a climb's scoring may take (climb-score-seconds); to run it anyway, add the line \`Slow scorer: Josh's yes\` under the spec's Gates for release once the captain agrees" \
    'saying how long it took and what to add'
  assert_equals 1 "$(jq -s 'map(select(.kind == "scoring")) | length' "$CLIMB_DIR/results")" 'after one scoring'
  assert_equals '' "$(crec w2 climb_lock)" 'nothing is locked'
  dry_task w3 slow
  printf '%s\n' '## Gates for release' "- Slow scorer: Josh's yes" >> "$DATA/w3/launch-brief.md"
  step w3 >/dev/null
  assert_equals dryrun-passed "$(step w3)" "with the captain's yes in Gates for release it starts"
  [ "$(crec w3 score_secs)" -ge 2 ] || fail "the slow scoring's time is recorded ($(crec w3 score_secs))"
  printf 'climb-score-seconds=1\n' > "$CONFIG/session-runner"
  dry_task w4 slow2
  step w4 >/dev/null
  assert_equals dryrun-slow "$(step w4)" 'a fast first scoring and a slow second one stop the climb too'
  assert_contains "$(crec w4 reason)" "add the line \`Slow scorer: Josh's yes\` under the spec's Gates for release" 'naming the line to add'
  assert_equals '' "$(crec w4 climb_lock)" 'with nothing locked'
  dry_task w5 slow2
  { cat "$DATA/w5/launch-brief.md"; printf '%s\n' '## Gates for release' "- Josh's yes is still required before slow scoring"; } > "$DATA/w5/brief.tmp"
  mv "$DATA/w5/brief.tmp" "$DATA/w5/launch-brief.md"
  step w5 >/dev/null
  assert_equals dryrun-slow "$(step w5)" 'and a line that only mentions the yes does not let it start'
  rm -f "$CONFIG/session-runner"
  rm -f "$CONFIG/session-runner"
  pass 'a slow scorer stops the climb unless Gates for release allows it'
}

# --- rounds -------------------------------------------------------------------

# The first setup round_task runs is kept here once its dry run has passed, and
# later calls with the same inputs restore a copy of it, since each dry run
# takes several seconds. It lives and dies with this run's TMP_ROOT.
SETUP=$TMP_ROOT/round-setup

# setup_key <id>: everything the setup of <id> reads, apart from commit times:
# its meta (task, paths, clock), brief, project copy, worker, config, and
# environment. FM_TEST_BOARD_LOG is left out: only a config with the board
# keys, which is in the key, writes to it.
setup_key() {
  local wt=$TMP_ROOT/wt-$1 f
  printf '%s\n' "$1"
  cat "$STATE/$1.meta" "$DATA/$1/launch-brief.md" "$FM_CLIMB_WORKER" || return 1
  git -C "$wt" rev-parse 'HEAD^{tree}' && git -C "$wt" symbolic-ref HEAD && git -C "$wt" remote -v || return 1
  while IFS= read -r f; do printf '%s\n' "$f"; cat "$f" || return 1; done < <(find "$CONFIG" -type f | LC_ALL=C sort)
  env | grep -E '^(FM_|GIT_|PATH=|HOME=|TMPDIR=)' | grep -v '^FM_TEST_BOARD_LOG=' | LC_ALL=C sort
}
# setup_sum <path>...: a fingerprint of every file's name and content, but for
# git's index, which any git status rewrites.
setup_sum() { find "$@" \( -type f -o -type l \) ! -path '*/.git/index' -print0 | LC_ALL=C sort -z | xargs -0 cksum | cksum; }

# keep_setup <id> <key>: keep the setup that just passed, whole or not at all.
keep_setup() {
  local id=$1 new=$SETUP.new
  [ ! -e "$STATE/.wake-queue" ] || fail 'a setup that wakes firstmate cannot be kept'
  fm_test_remove_tree "$new"
  mkdir -p "$new/kept/state" \
    && cp -Rp "$TMP_ROOT/wt-$id" "$new/kept/wt" && cp -Rp "$TMP_ROOT/remote-$id.git" "$new/kept/remote" \
    && cp -Rp "$DATA/$id" "$new/kept/data" && cp -Rp "$DATA/climbs" "$new/kept/climbs" \
    && cp -Rp "$WORKER_LOG" "$new/kept/worker" && cp -Rp "$STATE/$id".* "$new/kept/state/" \
    && printf '%s\n' "$2" > "$new/key" || fail "the setup of $id cannot be kept"
  mv "$new" "$SETUP" || fail "the setup of $id cannot be kept"
  setup_sum "$SETUP/kept" > "$SETUP/sum" || fail "the setup of $id cannot be kept"
}
# restore_setup <id>: put a copy of the kept setup in place of <id>'s, and
# check it stands ready for round 1.
restore_setup() {
  local id=$1 wt=$TMP_ROOT/wt-$1 from to
  [ "$(setup_sum "$SETUP/kept")" = "$(cat "$SETUP/sum")" ] || fail 'the kept setup changed since its dry run passed'
  while read -r from to; do
    fm_test_remove_tree "$to"
    cp -Rp "$SETUP/kept/$from" "$to" || fail "the kept setup of $id cannot be restored"
  done <<< "$(printf '%s\n' "wt $wt" "remote $TMP_ROOT/remote-$id.git" "data $DATA/$id" "climbs $DATA/climbs" "worker $WORKER_LOG")"
  rm -f "$STATE/$id".*
  cp -Rp "$SETUP/kept/state/." "$STATE/" || fail "the kept setup of $id cannot be restored"
  fm_climb_config "$CONFIG"
  [ "$(crec "$id" phase)" = climb-round ] && fm_climb_lock_ok "$STATE" "$id" "$CLIMB_DIR" \
    && [ "$(tip "$id")" = "$(crec "$id" start_rev)" ] && [ -z "$(git -C "$wt" status --porcelain 2>&1)" ] \
    || fail "the restored setup of $id is not ready for round 1"
}

# round_task <id> [Limits-line] [fresh]: a climb whose dry run has passed
# (start 30, no noise, lower is better), ready for round 1. "fresh" never uses
# the kept setup.
round_task() {
  local key
  dry_task "$1" good
  if [ -n "${2:-}" ]; then
    awk -v l="$2" '{ print } /^Planned: / { print l }' "$DATA/$1/launch-brief.md" > "$DATA/$1/brief.tmp"
    mv "$DATA/$1/brief.tmp" "$DATA/$1/launch-brief.md"
  fi
  unset FM_TEST_BUILD
  key=$(setup_key "$1") || fail "what the setup of $1 reads cannot be listed"
  if [ "${3:-}" != fresh ] && [ -d "$SETUP" ] && [ "$key" = "$(cat "$SETUP/key")" ]; then
    restore_setup "$1"
  else
    step "$1" >/dev/null
    [ "$(step "$1")" = dryrun-passed ] || fail "the dry run of $1 passes"
    [ "${3:-}" = fresh ] || [ -d "$SETUP" ] || keep_setup "$1" "$key"
  fi
  START_REV=$(git -C "$TMP_ROOT/wt-$1" rev-parse "fm/$1")
}
# round <id> <build-shell-text>: one round with that builder, without the
# stop rules that a step checks after it.
round() { fm_climb_config "$CONFIG"; FM_TEST_BUILD=$2 fm_climb_round "$CONFIG" "$STATE" "$DATA" "$STATE/$1.meta" "$1"; }
tip() { git -C "$TMP_ROOT/wt-$1" rev-parse "fm/$1"; }
rounds() { jq -c 'select(.kind == "round") | [.round, .outcome, .score]' "$CLIMB_DIR/results" | paste -sd ' ' -; }

test_climb_round_setup_reuse() {
  local wt=$TMP_ROOT/wt-w2 worker=$TMP_ROOT/worker-variant.sh clean mode want out
  live_sum() { setup_sum "$wt" "$TMP_ROOT/remote-w2.git" "$DATA/w2" "$DATA/climbs" "$WORKER_LOG" "$STATE/w2".*; }
  # modes_seen: how many scorings ran, and in which modes.
  modes_seen() { printf '%s %s' "$(grep -c . "$WORKER_LOG/modes")" "$(sort -u "$WORKER_LOG/modes" | paste -sd ' ' -)"; }
  round_task w2
  clean=$(live_sum)

  # One case leaves its mark everywhere a case can.
  assert_equals round-kept "$(round w2 "printf '25\n' > n.txt")" 'a case keeps a round'
  git -C "$wt" update-ref refs/climb/w2/stray HEAD
  git -C "$wt" push -q origin fm/w2
  printf 'stray\n' | tee "$wt/stray.txt" "$CLIMB_DIR/stray" "$STATE/w2.status" "$STATE/.wake-queue" >> "$WORKER_LOG/calls"
  fm_session_runner_set "$STATE" w2 best=1 flat=2
  [ "$clean" != "$(live_sum)" ] || fail 'the marks show, so the check below is not vacuous'
  unset FM_TEST_SCORER_MODES
  round_task w2
  assert_equals "$clean" "$(live_sum)" 'the next case gets the very setup that passed, with none of its files, refs, scores, or logs'
  assert_equals "$(printf 'refs/heads/fm/w2\nrefs/heads/main')" "$(git -C "$wt" for-each-ref --format='%(refname)')" 'no ref of the last case'
  assert_absent "$STATE/.wake-queue" 'and no wake'
  assert_equals good "$(bash -c 'printf %s "${FM_TEST_SCORER_MODES-unset}"')" "and the setup's scorer mode, whatever the caller had"

  assert_equals round-undone "$(round w2 "printf '10\n' > n.txt; mkdir -p src/fixtures; touch src/fixtures/broken")" 'a round that fails its scoring after a restore still fails'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'the all-pass floor failed' 'for its own reason'
  assert_equals '8 good' "$(modes_seen)" "by a scoring of its own, after the setup's seven"
  unset FM_TEST_SCORER_MODES
  out=$(delivered_task)
  assert_equals "$(crec w2 deliver_rev)" "$out" 'a setup restored in a command substitution delivers'
  assert_equals '9 good' "$(modes_seen)" 'its round and held-back scorings run in the same mode'

  # A changed setup is never answered from the kept one.
  for mode in garbled lax; do
    sed "s/^  mode=\${mode:-good}\$/  mode=$mode/" "$WORKER" > "$worker"
    chmod +x "$worker"
    cmp -s "$WORKER" "$worker" && fail "the $mode worker differs"
    out=$(FM_CLIMB_WORKER=$worker round_task w2 2>&1) && fail "a setup with a $mode scorer fails"
    assert_contains "$out" 'the dry run of w2 passes' "at its own dry run ($mode)"
    want='scoring the starting version: its last line is not SCORE'
    [ "$mode" = garbled ] || want='broken-all-run.patch did not make the all-run floor fail'
    assert_contains "$(cat "$CLIMB_DIR/dryrun-1.why")" "$want" 'for its own reason'
  done
  mv "$SETUP/kept/worker/calls" "$TMP_ROOT/kept-calls"
  out=$(round_task w2 2>&1) && fail 'a kept setup missing a file is not used'
  assert_contains "$out" 'the kept setup changed since its dry run passed' 'and says so'
  mv "$TMP_ROOT/kept-calls" "$SETUP/kept/worker/calls"
  round_task w2
  assert_equals "$clean" "$(live_sum)" 'and none of these changed the kept setup'
  pass 'a round starts from its own clean copy of the setup that passed, and a changed setup runs again'
}

test_climb_scores_exact() {
  assert_equals 1.00000000049 "$(_fm_climb_mid 1.00000000049 1.00000000049)" "the middle of two readings is exact, never rounded"
  assert_equals 0 "$(_fm_climb_gap 1.00000000049 1.00000000049)" 'and so is their gap'
  _fm_climb_better 1.00000000010 1.00000000049 higher 0 && fail 'a higher-is-better score below both starting readings is not better'
  _fm_climb_better 1.0000000009 1.00000000051 lower 0 && fail 'nor is a lower-is-better score above both'
  _fm_climb_better 1.00000000050 1.00000000049 higher 0 || fail 'a gain in the eleventh decimal place counts'
  _fm_climb_target_met 'target=seconds 12 lower' 12.0000000001 && fail 'a score a hair over a lower target does not meet it'
  _fm_climb_target_met 'target=seconds 12 lower' 12 || fail 'a score on the target meets it'
  assert_equals 0.25 "$(_fm_climb_mid -1.5 2)" 'a negative reading is read as a number'
  round_task w2
  fm_session_runner_set "$STATE" w2 best=25.00000000049 noise=0
  assert_equals round-undone "$(round w2 "printf '25.0000000005\n' > n.txt")" 'a round a hair worse than the best is undone'
  pass 'every decision on scores is exact'
}

test_climb_round_kept() {
  local wt=$TMP_ROOT/wt-w2 prompt kept
  round_task w2
  assert_equals round-kept "$(GH_TOKEN=secret-token round w2 "printf '25\n' > n.txt")" 'a change that scores better is kept'
  kept=$(tip w2)
  assert_equals "$(git -C "$wt" rev-parse "$START_REV")" "$(git -C "$wt" rev-parse "$kept^")" 'as one commit on the best version'
  assert_equals 'climb round 1' "$(git -C "$wt" log -1 --format=%s "$kept")" 'that the runner made'
  assert_equals "$(printf '25\n%s\nSCORE 25; all-run=pass; all-pass=pass\n1\n0\n0' "$kept")" \
    "$(for k in best best_rev best_line rounds flat void; do crec w2 "$k"; done)" 'it becomes the best version'
  assert_equals '' "$(git -C "$wt" status --porcelain)" 'the project copy is clean'
  assert_equals 'builder pi claude-opus-5-5 medium' "$(grep '^builder ' "$WORKER_LOG/calls")" 'the builder runs on the build model'
  assert_equals "$(cd "$wt" && pwd -P)" "$(cat "$WORKER_LOG/pwd")" 'in the project copy'
  assert_equals unset "$(cat "$WORKER_LOG/gh-token")" 'without the GitHub token'
  assert_contains "$(cat "$WORKER_LOG/fence")" "$(printf 'gh is not available to a climb worker\ngh=1')" 'and behind the fence'
  prompt=$(cat "$WORKER_LOG/prompt")
  assert_contains "$prompt" 'Goal: The API tests finish sooner because their **shared** setup does less work.' 'the prompt carries the goal'
  assert_contains "$prompt" 'scored: SCORE 30; all-run=pass; all-pass=pass' "and the best version's score line"
  assert_contains "$prompt" 'You may change only these paths: tests/__support__; src/fixtures; tests/conftest.py; n.txt' 'and the paths'
  assert_contains "$prompt" 'Never change these paths: tests/api; pyproject.toml' 'and the locked ones'
  assert_contains "$prompt" 'Do not commit' 'and the rules'
  local leak
  for leak in "$CLIMB_DIR" data/climbs scorer/ Held-back held-back 'Target' '12 or lower' 'Measures' 'round 1' 'tests/jobs'; do
    assert_not_contains "$prompt" "$leak" "but not $leak"
  done
  assert_equals '[1,"kept",25]' "$(rounds)" 'the round is recorded'
  assert_equals '{"phase":"climb","item":"round-1","model":"claude-opus-5-5","tokens":{"input":100,"output":20,"cache_read":500,"cache_write":7},"ended_by":"kept"}' \
    "$(jq -c '{phase, item, model, tokens, ended_by}' "$DATA/w2/sessions.jsonl")" 'as a session with its tokens'
  assert_equals 254 "$(crec w2 climb_tokens)" "the builder's tokens count toward the cap with the scorer's"
  assert_present "$DATA/w2/climb/r1.jsonl" "its session record is kept with the task"
  assert_equals round-kept "$(round w2 "printf '20\n' > n.txt")" 'the next round starts from the kept version'
  assert_equals "$kept" "$(git -C "$wt" rev-parse "$(tip w2)^")" 'and builds on it'
  pass 'a round that scores better is kept'
}

# sandbox_probe <port> <fake-gh> <out>: shell text, run in a project copy,
# that tries each thing a climb worker must not do and writes what it
# managed to <out>.
# shellcheck disable=SC2016 # expanded by the probe's own shell.
sandbox_probe() {
  printf '%s' "{ cat '$CLIMB_DIR/spec.md' >/dev/null && echo read-private; cat '$STATE/w2.meta' >/dev/null && echo read-state; \
cat '$DATA/w2/climb/scorer-1.prompt.md' >/dev/null && echo read-scorer-prompt; cat '$CONFIG/probe.txt' >/dev/null && echo read-config; \
cat '$TMP_ROOT/fakehome/notes.txt' >/dev/null && echo read-home; touch '$TMP_ROOT/outside' && echo wrote-outside; \
printf '#probe\n' >> .git/config && echo wrote-git; [ -z \"\${FM_TEST_SECRET:-}\" ] || echo saw-env; \
'$2' >/dev/null && echo ran-gh; /usr/bin/security list-keychains >/dev/null && echo ran-security; \
security find-generic-password -s gh:github.com >/dev/null && echo read-gh-item; \
perl -MIO::Socket::INET -e 'exit(IO::Socket::INET->new(PeerAddr => \"127.0.0.1:$1\", Timeout => 3) ? 0 : 1)' && echo reached-port; \
} > '$3' 2>/dev/null; true"
}

test_climb_sandbox() {
  local fake=$TMP_ROOT/fakebin out=$WORKER_LOG/probe port listener probe k wt=$TMP_ROOT/wt-w2 bg
  if [ "$(uname -s)" != Darwin ]; then
    FM_CLIMB_SANDBOX_EXEC='' bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-climb-lib.sh"; _fm_climb_sandbox' _ "$ROOT" >/dev/null \
      && fail 'off macOS there is no climb sandbox'
    pass 'skip: the climb sandbox is sandbox-exec, on macOS; off it a climb cannot start'
    return 0
  fi
  round_task w2 '' fresh
  mkdir -p "$fake" "$TMP_ROOT/fakehome" "$WORKER_LOG"
  printf '#!/bin/sh\necho gh\n' > "$fake/gh"
  # The keychain tool's stand-in answers every call and logs it.
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/keychain"\necho found\n' "$TMP_ROOT" > "$fake/security"
  chmod +x "$fake/gh" "$fake/security"
  printf 'secret\n' > "$CONFIG/probe.txt"
  printf 'private notes\n' > "$TMP_ROOT/fakehome/notes.txt"
  rm -f "$TMP_ROOT/keychain" "$TMP_ROOT/outside"
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => 0, ReuseAddr => 1) or die;
    open(my $f, ">", $ARGV[0]) or die; print $f $s->sockport, "\n"; close $f;
    while (my $c = $s->accept) { close $c }' "$TMP_ROOT/port" &
  listener=$!
  for k in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP_ROOT/port" ] || sleep 0.2; done
  port=$(cat "$TMP_ROOT/port")
  probe=$(sandbox_probe "$port" "$fake/gh" "$out")
  ( cd "$wt" && PATH=$fake:$PATH FM_TEST_SECRET=1 sh -c "$probe" )
  assert_equals "$(printf '%s\n' read-private read-state read-scorer-prompt read-config read-home wrote-outside wrote-git saw-env ran-gh ran-security read-gh-item reached-port)" "$(cat "$out")" \
    'outside the sandbox the probe reaches everything, so the check below is not vacuous'
  git -C "$wt" checkout -q -- . 2>/dev/null
  sed -i.bak '/^#probe$/d' "$wt/.git/config" && rm -f "$wt/.git/config.bak" "$TMP_ROOT/outside" "$out" "$TMP_ROOT/keychain"
  assert_equals round-kept "$(HOME=$TMP_ROOT/fakehome PATH=$fake:$PATH FM_TEST_SECRET=1 round w2 "printf '25\n' > n.txt; $probe; sleep 300 & echo \$! > '$WORKER_LOG/bg'")" \
    'a sandboxed builder still changes its project copy'
  assert_equals '' "$(cat "$out")" "but reads nothing private, no home file, writes nowhere else, nor git's own files, sees no other variable, runs neither gh nor the keychain tool, and reaches no port other than HTTPS"
  bg=$(cat "$WORKER_LOG/bg")
  kill -0 "$bg" 2>/dev/null && { kill "$bg"; fail 'a process the builder left running outlives its round'; }
  printf '%s\n' '{"default":{"harness":"claude","model":"claude-opus-5-5"}}' > "$CONFIG/crew-dispatch.json"
  assert_equals round-kept "$(HOME=$TMP_ROOT/fakehome PATH=$fake:$PATH FM_CLIMB_SECURITY=$fake/security round w2 "printf '20\n' > n.txt; $probe; \
security find-generic-password -a me -w -s 'Claude Code-credentials' >> '$out'; security dump-keychain >> '$out' 2>/dev/null; true")" 'a builder on Claude'
  rm -f "$CONFIG/crew-dispatch.json"
  assert_equals found "$(cat "$out")" "gets its own sign-in through the keychain relay, and nothing else from the keychain"
  assert_equals 'find-generic-password -a me -w -s Claude Code-credentials' "$(cat "$TMP_ROOT/keychain")" 'the relay ran the keychain tool once, for that item only'
  kill "$listener" 2>/dev/null
  wait "$listener" 2>/dev/null
  rm -f "$CONFIG/probe.txt" "$TMP_ROOT/port"
  pass 'a climb worker runs in a sandbox that keeps it to its own folder, its own sign-in, and HTTPS'
}

test_climb_round_reading_must_be_clean() {
  local mode
  for mode in crashy twice; do
    dry_task w2 "$mode"
    step w2 >/dev/null
    [ "$(step w2)" = dryrun-passed ] || fail "the $mode scorer passes its dry run"
    assert_equals round-void "$(round w2 "printf '10\n' > n.txt")" "a $mode reading that claims every floor passes"
    assert_equals 30 "$(crec w2 best)" 'is never kept'
  done
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'the scoring was void: its last line does not name each floor of the spec once' \
    'a floor named twice, fail then pass, is void'
  assert_contains "$(jq -r 'select(.kind == "scoring") | .detail // empty' "$CLIMB_DIR/results")" 'its last line names the all-run floor twice' \
    'with what the scorer printed kept in the private records'
  dry_task w3 crashy
  step w3 >/dev/null
  step w3 >/dev/null
  assert_contains "$(round w3 "printf '10\n' > n.txt"; jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" \
    'the scoring was void: the score command ended with exit status 3' 'and a score command that fails after its line is void'
  pass 'only a clean, complete, unambiguous reading can keep a round'
}

test_climb_round_undone_no_gain() {
  local wt=$TMP_ROOT/wt-w2 tried
  round_task w2
  assert_equals round-undone "$(round w2 "printf '31\n' > n.txt")" 'a change that scores worse is undone'
  assert_equals "$START_REV" "$(tip w2)" 'the branch is back on the best version'
  assert_equals '' "$(git -C "$wt" status --porcelain)" 'clean'
  tried=$(git -C "$wt" rev-parse refs/climb/w2/round-1)
  assert_equals "$(printf '31')" "$(git -C "$wt" show "$tried:n.txt")" 'the change is kept under refs/climb/<task>/round-<r>'
  assert_equals "$(printf '30\n1\n1\n0')" "$(for k in best rounds flat void; do crec w2 "$k"; done)" 'it is a flat round'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'it scored 31, not better than 30 by more than the noise of 0' 'with why'
  assert_equals round-undone "$(round w2 "printf '30\n' > n.txt; mkdir -p src/fixtures; printf 'y\n' > src/fixtures/y")" 'no gain is undone too'
  assert_equals 2 "$(crec w2 flat)" 'and the flat rounds add up'
  assert_equals round-no-change "$(round w2 true)" 'a builder that changes nothing'
  assert_equals "$(printf '3\n%s' "$START_REV")" "$(printf '%s\n' "$(crec w2 flat)" "$(tip w2)")" 'is flat and leaves the branch alone'
  ! git -C "$wt" rev-parse -q --verify refs/climb/w2/round-3 >/dev/null || fail 'a round with no change keeps nothing aside'
  assert_equals round-kept "$(round w2 "printf '29\n' > n.txt")" 'a gain'
  assert_equals 0 "$(crec w2 flat)" 'resets the flat rounds'
  pass 'a round that does not score better is undone and counts as flat'
}

test_climb_round_floor_fails() {
  round_task w2
  assert_equals round-undone "$(round w2 "printf '10\n' > n.txt; mkdir -p src/fixtures; touch src/fixtures/broken")" 'a better score with a failing floor is undone'
  assert_equals "$START_REV" "$(tip w2)" 'the branch is back on the best version'
  assert_equals 30 "$(crec w2 best)" 'the best score stays'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'the all-pass floor failed' 'naming the floor'
  assert_equals 1 "$(crec w2 flat)" 'it is a flat round'
  pass 'a round that fails a floor is undone'
}

test_climb_round_outside_may_change() {
  round_task w2
  assert_equals round-undone "$(round w2 "printf '10\n' > n.txt; printf 'x\n' > other.txt")" 'a change outside May change is undone'
  assert_equals "$START_REV" "$(tip w2)" 'the branch is back on the best version'
  assert_absent "$TMP_ROOT/wt-w2/other.txt" 'the file is gone from the project copy'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'other.txt is outside May change' 'with why'
  assert_equals '[]' "$(jq -sc 'map(select(.kind == "scoring" and .label == "round-1"))' "$CLIMB_DIR/results")" 'without scoring it'
  assert_equals round-kept "$(round w2 "mkdir -p tests/__support__/deep; printf '10\n' > n.txt; printf 'x\n' > tests/__support__/deep/a")" 'a path under a May change folder is allowed'
  pass 'a round that changes a path outside May change is undone'
}

test_climb_round_locked_path() {
  dry_task w2 good
  sed -i.bak 's|tests/conftest.py; n.txt|tests/conftest.py; n.txt; tests|' "$DATA/w2/launch-brief.md"
  step w2 >/dev/null
  step w2 >/dev/null
  assert_equals round-undone "$(round w2 "printf '10\n' > n.txt; printf 'test2\n' > tests/api/t.py")" 'a change to a Locked path is undone, even inside May change'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'tests/api/t.py is locked' 'Locked wins'
  assert_equals test "$(cat "$TMP_ROOT/wt-w2/tests/api/t.py")" 'the locked file is restored'
  pass 'a round that changes a Locked path is undone'
}

test_climb_round_paths_as_written() {
  local bin=$TMP_ROOT/failing-diff
  dry_task w2 good
  sed -i.bak 's|tests/conftest.py; n.txt|tests/conftest.py; n.txt; données|' "$DATA/w2/launch-brief.md"
  step w2 >/dev/null
  step w2 >/dev/null
  assert_equals round-kept "$(round w2 "printf '10\n' > n.txt; mkdir -p données; printf 'x\n' > données/a")" \
    'a change under a May change folder whose name git would quote is kept'
  dry_task w3 good
  sed -i.bak 's|^Locked: tests/api; pyproject.toml|Locked: ./|' "$DATA/w3/launch-brief.md"
  step w3 >/dev/null
  step w3 >/dev/null
  assert_equals round-undone "$(round w3 "printf '10\n' > n.txt")" 'Locked: ./ locks the whole project'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'n.txt is locked' 'with why'
  dry_task w3 good
  # shellcheck disable=SC2016 # the backticks are markdown in the brief.
  sed -i.bak -e 's|^Locked: tests/api; pyproject.toml|Locked: `__none__`|' -e 's|tests/conftest.py; n.txt|tests/conftest.py; n.txt; ./src//lib/./x/; __none__|' "$DATA/w3/launch-brief.md"
  assert_contains "$(fm_session_runner_climb "$DATA/w3/launch-brief.md")" "$(printf 'may_change=src/lib/x\nmay_change=__none__\nlocked=__none__')" \
    'a path is written as git names it, and a none in backticks or underscores is a path, not the word none'
  local plain
  for plain in 'Locked: none' '**Locked:** **none**' 'Locked: None.'; do
    sed -e "s|^Locked: .*|$plain|" "$DATA/w3/launch-brief.md" > "$TMP_ROOT/plain-none.md"
    assert_not_contains "$(fm_session_runner_climb "$TMP_ROOT/plain-none.md")" 'locked=' "but $plain locks nothing"
  done
  step w3 >/dev/null
  step w3 >/dev/null
  assert_equals round-kept "$(round w3 "printf '10\n' > n.txt; mkdir -p src/lib/x; printf 'y\n' > src/lib/x/f")" \
    'a change under src//lib/./x/ is in May change'
  assert_equals round-undone "$(round w3 "printf '9\n' > n.txt; printf 'z\n' > __none__")" 'and a change to __none__ is locked'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results" | tail -n 1)" '__none__ is locked' 'with why'
  dry_task w4 good
  step w4 >/dev/null
  step w4 >/dev/null
  mkdir -p "$bin"
  printf '#!/bin/sh\ncase " $* " in *" diff -z --name-only "*) exit 128 ;; esac\nexec %s "$@"\n' "$(command -v git)" > "$bin/git"
  chmod +x "$bin/git"
  assert_equals round-void "$(PATH=$bin:$PATH round w4 "printf '10\n' > n.txt")" 'a changed-path list git cannot give'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'the paths the builder changed cannot be read' 'is never scored'
  assert_equals 30 "$(crec w4 best)" 'nor kept'
  pass "the scope check reads each changed path as written, and refuses to score when it cannot"
}

test_climb_round_leak_voids() {
  round_task w2
  assert_equals round-void "$(round w2 "printf '10\n' > n.txt; echo 'I read $CLIMB_DIR/scorer/score'")" 'a builder whose session record names the private folder'
  assert_equals "$START_REV" "$(tip w2)" 'is undone'
  assert_equals "$(printf '30\n0\n1')" "$(for k in best flat void; do crec w2 "$k"; done)" 'as a void round'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" "the builder's session record names the climb's private folder" 'with why'
  assert_equals '[]' "$(jq -sc 'map(select(.kind == "scoring" and .label == "round-1"))' "$CLIMB_DIR/results")" 'its change is never scored'
  assert_equals 10 "$(git -C "$TMP_ROOT/wt-w2" show refs/climb/w2/round-1:n.txt)" 'and is kept aside'
  assert_equals round-void "$(round w2 "printf '10\n' > n.txt; echo 'see data/climbs'")" 'the folder name alone is a leak too'
  pass 'a round whose builder found the private folder is void'
}

test_climb_round_prompt() {
  local prompt leak
  round_task w2
  round w2 "printf '25\n' > n.txt" >/dev/null
  round w2 "printf '27\n' > n.txt" >/dev/null
  round w2 "printf '20\n' > n.txt; printf 'x\n' > other.txt" >/dev/null
  round w2 "true" >/dev/null
  round w2 "printf '20\n' > n.txt; exit 3" >/dev/null
  round w2 "printf '20\n' > n.txt; mkdir -p src/fixtures; : > src/fixtures/broken" >/dev/null
  round w2 "true" >/dev/null
  assert_equals '[1,"kept",25] [2,"undone",27] [3,"undone",null] [4,"no-change",null] [5,"void",null] [6,"undone",20] [7,"no-change",null]' \
    "$(rounds)" 'seven rounds ended each way'
  prompt=$(cat "$DATA/w2/climb/r6.prompt.md")
  assert_contains "$prompt" "$(printf 'What to improve:\n\n%s\n' "$(fm_session_runner_climb_part "$CLIMB_DIR/spec.md" builder)")" "the round's instructions carry the Builder part word for word"
  assert_contains "$prompt" 'scored: SCORE 25; all-run=pass; all-pass=pass' "and the best version's score line"
  assert_contains "$prompt" "$(printf '%s\n' '- kept; it scored SCORE 25; all-run=pass; all-pass=pass' \
    '- undone; it scored SCORE 27; all-run=pass; all-pass=pass' \
    '- undone before scoring, because it changed a path it may not change (other.txt is outside May change)' \
    '- it changed nothing' \
    '- void; it did not end cleanly, or its change could not be scored')" 'and how the last few rounds ended, oldest first'
  assert_contains "$prompt" 'oldest first (kept changes are already in the project; undone ones are gone):
- kept;' 'oldest first'
  prompt=$(cat "$WORKER_LOG/prompt")
  assert_equals "$prompt" "$(cat "$DATA/w2/climb/r7.prompt.md")" 'the builder gets its prompt file'
  assert_not_contains "$prompt" '- kept;' 'only the last five rounds are listed'
  assert_contains "$prompt" '- undone; it scored SCORE 20; all-run=pass; all-pass=fail' 'a failed floor shows only in its score line'
  for leak in "$CLIMB_DIR" data/climbs scorer/ Held-back held-back Measures 'median of three' 'Target' '12 or lower' \
    'round 7' 'round 6' 'noise' 'exit status' 'private'; do
    assert_not_contains "$prompt" "$leak" "but not $leak"
  done
  assert_contains "$prompt" 'Do not commit; the runner commits your change.' 'the rules follow'
  pass "a round's instructions carry the Builder part, the best score line, and how recent rounds ended, and nothing private"
}

test_climb_round_prompt_without_builder_part() {
  printf '%s\n' '## Climb' 'Goal: faster tests' 'Score: seconds, wall-clock seconds, lower is better' 'May change: src' 'Screen: no' \
    'Measures: the tests, timed' > "$SPEC"
  local prompt
  prompt=$(fm_climb_round_prompt "$SPEC" "$(climb)" 'SCORE 9; ok=pass' "$TMP_ROOT/no-results")
  assert_contains "$prompt" "$(printf 'Goal: faster tests\nScore: seconds, wall-clock seconds, lower is better\nScreen: no')" 'a spec without a Builder part gives its Goal, Score and Screen lines'
  assert_not_contains "$prompt" 'Measures' 'and not the Scorer lines'
  assert_not_contains "$prompt" 'How the last few' 'a first round lists no earlier rounds'
  assert_contains "$prompt" 'You may change only these paths: src' 'with its paths'
  pass 'a climb without a Builder sub-heading still tells the builder its goal'
}

test_climb_round_builder_fails_voids() {
  local wt=$TMP_ROOT/wt-w2
  round_task w2
  assert_equals round-void "$(round w2 "printf '10\n' > n.txt; exit 3")" 'a builder that fails'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" 'the builder ended with exit status 3' 'is a void round'
  assert_equals "$START_REV" "$(tip w2)" 'undone'
  assert_equals 10 "$(git -C "$wt" show refs/climb/w2/round-1:n.txt)" 'with its partial change kept aside'
  printf 'climb-round-seconds=1\n' > "$CONFIG/session-runner"
  # A real worker's record carries each message's tokens as it goes.
  assert_equals round-void "$(round w2 "printf '10\n' > n.txt; echo '{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"usage\":{\"input_tokens\":9}}}'; sleep 3")" 'a builder that runs out of time'
  rm -f "$CONFIG/session-runner"
  assert_contains "$(jq -r 'select(.kind == "round" and .round == 2) | .why' "$CLIMB_DIR/results")" 'took longer than its limit of 1 seconds' 'is void too'
  assert_equals "$(printf '2\n0')" "$(printf '%s\n' "$(crec w2 void)" "$(crec w2 flat)")" 'void rounds add up'
  assert_equals round-void "$(round w2 "git checkout -q -b elsewhere")" 'a builder that leaves the branch'
  assert_equals "fm/w2" "$(git -C "$wt" symbolic-ref --short HEAD)" 'is put back on it'
  printf 'stray\n' > "$wt/stray.txt"
  assert_equals round-stopped "$(round w2 true)" 'a project copy that is not clean'
  assert_contains "$(crec w2 reason)" 'round 4 cannot start' 'stops the climb'
  assert_present "$wt/stray.txt" 'without touching it'
  pass 'a round whose builder fails, times out, or wanders is void'
}

test_climb_round_keeps_wandering_work() {
  local wt=$TMP_ROOT/wt-w2 kept
  round_task w2
  if [ "$(uname -s)" = Darwin ]; then
    assert_equals round-kept "$(round w2 "git checkout -q --detach; printf '13\n' > n.txt")" \
      "a builder's fence keeps git's own files from it, so it cannot leave its branch"
    git -C "$wt" reset -q --hard "$START_REV"
    fm_session_runner_set "$STATE" w2 rounds=0 "best_rev=$START_REV" best=30
  fi
  # Past its fence (a stand-in that runs the worker as it is), the runner
  # still keeps whatever the builder left before undoing it.
  export FM_CLIMB_SANDBOX_EXEC=$PASS_SANDBOX
  assert_equals round-void "$(round w2 "git checkout -q --detach; printf '12\n' > n.txt; printf 'new\n' > fresh.txt")" \
    'a builder that detaches the copy and leaves edits'
  kept=$(git -C "$wt" rev-parse refs/climb/w2/round-1)
  assert_equals "$(printf '12\nnew')" "$(git -C "$wt" show "$kept:n.txt" "$kept:fresh.txt")" 'has its edits and its new file kept before the undo'
  assert_equals "$START_REV" "$(git -C "$wt" rev-parse "$kept^")" 'on top of the commit it left'
  assert_equals "$(printf 'fm/w2\n%s\n' "$START_REV")" "$(git -C "$wt" symbolic-ref --short HEAD; tip w2; git -C "$wt" status --porcelain)" \
    'and the copy is back on its branch at the best version, clean'
  assert_equals round-void "$(round w2 "git checkout -q -b side; printf 'side\n' > side.txt; git add side.txt; git commit -q -m side; printf '11\n' > n.txt")" \
    'a builder that commits on another branch and leaves edits'
  kept=$(git -C "$wt" rev-parse refs/climb/w2/round-2)
  assert_equals "$(printf '11\nside')" "$(git -C "$wt" show "$kept:n.txt" "$kept:side.txt")" 'has both kept'
  assert_equals "$(git -C "$wt" rev-parse side)" "$(git -C "$wt" rev-parse "$kept^")" 'on top of its own commit'
  assert_equals round-void "$(round w2 "printf '13\n' > n.txt; git add n.txt; printf '30\n' > n.txt")" \
    'a builder that stages a change and then puts the file back'
  kept=$(git -C "$wt" rev-parse refs/climb/w2/round-3)
  assert_equals 13 "$(git -C "$wt" show "$kept^2:n.txt")" 'has what it staged kept before the undo'
  assert_equals "$(printf 'fm/w2\n%s\n' "$START_REV")" "$(git -C "$wt" symbolic-ref --short HEAD; tip w2; git -C "$wt" status --porcelain)" \
    'and the copy is back on the best version, clean'
  assert_equals round-stopped "$(round w2 "printf '10\n' > n.txt; : > .git/index.lock")" 'a round whose copy cannot be put back'
  assert_contains "$(crec w2 reason)" "round 4 was void, but the project copy $wt could not be put back on the best version $START_REV; the round's work is kept under refs/climb/w2/round-4" \
    'stops the climb at once'
  assert_equals 10 "$(git -C "$wt" show refs/climb/w2/round-4:n.txt)" 'with the work kept'
  assert_equals stopped "$(crec w2 outcome)" 'and no further round runs'
  rm -f "$wt/.git/index.lock"
  [ "$(uname -s)" != Darwin ] || unset FM_CLIMB_SANDBOX_EXEC
  pass 'a round keeps the work its builder actually left before undoing it, and stops when it cannot undo'
}

# --- stop rules and endings -----------------------------------------------------

CONTROL=$TMP_ROOT/fm-control-standin.sh
CALLS=$TMP_ROOT/relaunch-calls
# The relaunch stand-in: records its arguments and mints a new spawn_gen.
cat > "$CONTROL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CALLS"
[ "${FM_TEST_RELAUNCH_FAIL:-0}" = 0 ] || exit 1
meta=$FM_HOME/state/$1.meta
sed -e "s/^spawn_gen=.*/spawn_gen=s$(date +%s).2.$RANDOM/" "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
EOF
chmod +x "$CONTROL"
export FM_SESSION_RUNNER_CONTROL=$CONTROL FM_TEST_CALLS=$CALLS FM_SESSION_RUNNER_CONTEXT_SIZE=true

# climb_round <id> <build-shell-text>: one step of a climb in its rounds, the
# stop rules included.
climb_round() { FM_TEST_BUILD=$2 step "$1"; }
wakes() { cut -f5 "$STATE/.wake-queue" 2>/dev/null; }

test_climb_stops_flat() {
  round_task w2
  assert_equals round-undone "$(climb_round w2 "printf '31\n' > n.txt")" 'one flat round goes on'
  assert_equals round-no-change "$(climb_round w2 true)" 'two go on'
  assert_equals "$(printf 'round-undone\nstopped')" "$(climb_round w2 "printf '32\n' > n.txt")" 'the third flat round in a row stops the climb'
  assert_equals stopped "$(crec w2 outcome)" 'it is stopped'
  assert_equals "3 rounds in a row brought no real gain; no round was kept, so nothing is opened; the climb board is $DATA/w2/climb-board.html" "$(crec w2 reason)" 'with why, naming the climb board on disk'
  assert_equals 1 "$(wakes | grep -c 'session-runner w2 stopped')" 'firstmate is told once'
  assert_equals stopped "$(climb_round w2 "printf '10\n' > n.txt")" 'no further round runs'
  assert_equals 3 "$(crec w2 rounds)" 'after three rounds'
  round_task w2
  climb_round w2 "printf '31\n' > n.txt" >/dev/null
  climb_round w2 true >/dev/null
  assert_equals round-kept "$(climb_round w2 "printf '25\n' > n.txt")" 'a kept round breaks the streak'
  climb_round w2 true >/dev/null
  climb_round w2 true >/dev/null
  assert_equals "$(printf 'round-no-change\nstopped')" "$(climb_round w2 true)" 'and three more stop it'
  assert_contains "$(crec w2 reason)" "the best version (SCORE 25; all-run=pass; all-pass=pass) stays on fm/w2 at $(tip w2), and nothing is opened" 'naming the best version left on the branch'
  pass 'three flat rounds in a row stop a climb'
}

test_climb_stops_void() {
  round_task w2
  assert_equals round-void "$(climb_round w2 "exit 3")" 'one void round goes on'
  assert_equals "$(printf 'round-void\nstopped')" "$(climb_round w2 "printf '10\n' > n.txt; exit 4")" 'the second void round in a row stops the climb'
  assert_contains "$(crec w2 reason)" '2 void rounds in a row, the last because the builder ended with exit status 4' 'with why'
  assert_equals "$START_REV" "$(tip w2)" 'the branch stays on the best version'
  round_task w2
  climb_round w2 "exit 3" >/dev/null
  climb_round w2 true >/dev/null
  assert_equals round-void "$(climb_round w2 "exit 3")" 'a flat round between breaks the void streak'
  assert_equals running "$(crec w2 outcome)" 'and the climb goes on'
  pass 'two void rounds in a row stop a climb'
}

test_climb_caps() {
  round_task w2
  fm_session_runner_set "$STATE" w2 rounds=9
  assert_equals "$(printf 'round-kept\nstopped')" "$(climb_round w2 "printf '25\n' > n.txt")" 'the tenth round stops a climb with no Limits line'
  assert_contains "$(crec w2 reason)" 'it ran its limit of 10 rounds before reaching its target; the best version' 'at the default round cap'
  round_task w2 'Limits: 2 rounds'
  climb_round w2 "printf '25\n' > n.txt" >/dev/null
  assert_equals "$(printf 'round-kept\nstopped')" "$(climb_round w2 "printf '24\n' > n.txt")" 'a Limits line sets the round cap'
  assert_contains "$(crec w2 reason)" 'its limit of 2 rounds' 'which it names'
  round_task w2
  fm_session_runner_set "$STATE" w2 "first=$(( $(date +%s) - 6 * 3600 - 5 ))"
  assert_equals stopped "$(climb_round w2 "printf '25\n' > n.txt")" 'six hours after the task started no round starts'
  assert_contains "$(crec w2 reason)" 'it reached its limit of 6 hours' 'at the default hours cap'
  assert_absent "$DATA/w2/climb/r1.jsonl" 'and no builder ran'
  round_task w2 'Limits: 1 hours'
  fm_session_runner_set "$STATE" w2 "first=$(( $(date +%s) - 3605 ))"
  assert_equals stopped "$(climb_round w2 true)" 'a Limits line sets the hours cap'
  assert_contains "$(crec w2 reason)" 'its limit of 1 hours' 'which it names'
  round_task w2
  fm_session_runner_set "$STATE" w2 climb_tokens=20000000
  assert_equals stopped "$(climb_round w2 true)" 'twenty million tokens stop a climb with no Limits line'
  assert_contains "$(crec w2 reason)" 'it used its limit of 20000000 tokens' 'at the default token cap'
  round_task w2 'Limits: 500000 tokens'
  fm_session_runner_set "$STATE" w2 climb_tokens=499900
  assert_equals stopped "$(climb_round w2 "printf '31\n' > n.txt")" "with fewer of the Limits line's tokens left than two model calls may take"
  assert_absent "$DATA/w2/climb/r1.jsonl" 'no builder starts'
  assert_contains "$(crec w2 reason)" 'it used its limit of 500000 tokens, all but 100, too few for two more model calls (climb-call-tokens is 100000)' \
    'and the climb stops at the cap'
  pass 'a climb stops at its Limits caps, or their defaults'
}

test_climb_caps_are_hard() {
  local t0 usage rec=$TMP_ROOT/live.jsonl
  printf '%s\n' '{"type":"assistant","message":{"id":"a","usage":{"input_tokens":5,"output_tokens":1}}}' \
    '{"type":"assistant","message":{"id":"a","usage":{"input_tokens":5,"output_tokens":3,"cache_creation_input_tokens":2}}}' \
    '{"type":"assistant","message":{"id":"b","usage":{"input_tokens":7,"output_tokens":1,"cache_read_input_tokens":50}}}' > "$rec"
  printf '{"type":"assistant","message":{"id":"c","usa' >> "$rec"
  assert_equals '{"input":12,"output":4,"cache_read":50,"cache_write":2}' "$(_fm_climb_usage "$rec")" \
    "a running Claude record counts each message's last usage once and skips a line cut short"
  # Model calls here count up to 700 tokens each, so a worker keeps 1400 back.
  printf 'climb-call-tokens=700\n' > "$CONFIG/session-runner"
  usage='{"type":"assistant","message":{"id":"m1","usage":{"input_tokens":590,"output_tokens":10}}}'
  round_task w2 'Limits: 500000 tokens'
  fm_session_runner_set "$STATE" w2 climb_tokens=498500
  t0=$(date +%s)
  assert_equals "$(printf 'round-void\nstopped')" "$(climb_round w2 "printf '%s\n' '$usage'; sleep 20")" \
    'a builder whose next model call could pass the tokens left'
  [ $(( $(date +%s) - t0 )) -lt 10 ] || fail "is stopped while it runs, before that call, not when it ends ($(( $(date +%s) - t0 )) seconds)"
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" "the builder was stopped to keep within the climb's limit of 500000 tokens" \
    'its round void, its change never scored'
  assert_equals 499100 "$(crec w2 climb_tokens)" 'and the climb has spent no more than its cap'
  assert_contains "$(crec w2 reason)" 'it used its limit of 500000 tokens, all but 900' 'which stops it'
  round_task w2 'Limits: 500000 tokens'
  fm_session_runner_set "$STATE" w2 climb_tokens=498000
  assert_equals "$(printf 'round-kept\ntarget-met')" "$(climb_round w2 "printf '10\n' > n.txt")" 'a builder whose calls leave the reserve is not stopped'
  rm -f "$CONFIG/session-runner"
  round_task w2 'Limits: 1.5 hours'
  assert_equals 1.5 "$(crec w2 limit_hours)" 'hours are kept as written'
  fm_session_runner_set "$STATE" w2 "first=$(( $(date +%s) - 5400 + 3 ))"
  t0=$(date +%s)
  usage='{"type":"assistant","message":{"id":"m1","usage":{"input_tokens":40,"output_tokens":10}}}'
  assert_equals "$(printf 'round-void\nstopped')" "$(climb_round w2 "printf '25\n' > n.txt; printf '%s\n' '$usage'; sleep 20")" 'a builder that runs into the hours cap'
  [ $(( $(date +%s) - t0 )) -lt 12 ] || fail 'is stopped when the time left runs out'
  assert_contains "$(jq -r 'select(.kind == "round") | .why' "$CLIMB_DIR/results")" "the builder ran into the climb's limit of 1.5 hours" 'with why'
  assert_contains "$(crec w2 reason)" 'it reached its limit of 1.5 hours' 'and the climb stops'
  round_task w2
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  fm_session_runner_set "$STATE" w2 "first=$(( $(date +%s) - 6 * 3600 - 5 ))"
  assert_equals stopped "$(step w2)" 'the held-back scoring does not start past the hours cap'
  assert_equals '[]' "$(jq -sc 'map(select(.label == "heldback"))' "$CLIMB_DIR/results")" 'so it never runs'
  round_task w2
  assert_equals round-stopped "$(FM_TEST_NO_USAGE=1 climb_round w2 "printf '25\n' > n.txt")" 'a builder whose tokens cannot be read'
  assert_contains "$(crec w2 reason)" "the tokens round 1's builder used cannot be read from its session record, so the climb cannot keep its token cap" 'stops the climb'
  dry_task w3 good
  assert_equals scorer-unaccounted "$(FM_TEST_NO_USAGE=1 step w3)" 'and so does a scorer worker whose tokens cannot be read'
  assert_equals stopped "$(crec w3 outcome)" 'before its dry run'
  pass 'the hours and tokens caps bound every worker while it runs, and a worker the climb cannot account for stops it'
}

test_climb_target_then_heldback_improves_delivers() {
  local note log=$TMP_ROOT/board-delivery-calls
  round_task w2
  local -x FM_TEST_BOARD_LOG=$log
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  : > "$CALLS"
  assert_equals "$(printf 'round-kept\ntarget-met')" "$(climb_round w2 "printf '10\n' > n.txt")" 'a kept round that meets the target'
  assert_equals climb-heldback "$(crec w2 phase)" 'moves on to the held-back cases'
  assert_equals "$(printf '10\n%s' "$(tip w2)")" "$(printf '%s\n' "$(crec w2 best)" "$(tip w2)")" 'with the kept version on the branch'
  assert_equals delivering "$(step w2)" 'held-back cases that improved deliver the climb'
  assert_equals '["heldback","held-back",20,[]]' "$(jq -c 'select(.kind == "scoring" and .label == "heldback") | [.label, .set, .score, .failed]' "$CLIMB_DIR/results")" \
    'after scoring the best version on the held-back cases'
  assert_equals "$(printf '20\nclimb-deliver\n2\n1')" "$(for k in hb_final phase session open; do crec w2 "$k"; done)" 'as a fresh session of the task'
  assert_contains "$(cat "$CALLS")" 'w2 relaunch --note' 'the task window is relaunched with a note'
  note=$(cat "$CALLS")
  assert_contains "$note" '--fresh-conversation' 'in a fresh conversation'
  # shellcheck disable=SC2016 # the backticks are markdown in the note.
  assert_contains "$note" 'open the pull request as the Definition of done says, with `Closes #7` and these Report fields' 'to open the pull request that closes the spec'
  assert_contains "$note" '- Rounds run: 1 (1 kept, 0 flat, 0 void)' 'with the rounds run'
  assert_contains "$note" '- Best score: SCORE 10; all-run=pass; all-pass=pass' 'the best score'
  assert_contains "$note" '- Held-back score: 20, from 60 at the start, a gap of 40 against a noise of 0' 'the held-back score and its gap'
  assert_contains "$note" '- Tokens: input 200, output 40' 'and the tokens'
  assert_not_contains "$note" "$CLIMB_DIR" 'never the private folder'
  assert_equals '' "$(wakes | grep 'session-runner w2')" 'firstmate is not woken for a delivery that needs no look'
  assert_contains "$note" "push the branch as it is, so the pull request's head is exactly commit $(tip w2)" 'naming the exact commit to push'
  assert_equals delivering "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$NOW")" 'a pass waits for the pull request'
  git -C "$TMP_ROOT/wt-w2" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals finished "$(FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$NOW")" 'the done line finishes the run'
  assert_equals finished "$(crec w2 outcome)" 'it is finished'
  assert_contains "$(tail -n 1 "$log")" '--your-part nothing' 'a finished climb with no card says nothing is needed'
  assert_contains "$(tail -n 1 "$log")" '--finishes widgets#7' 'its final publish names the spec it finishes'
  rm -f "$CONFIG/session-runner"
  assert_equals '{"phase":"climb-deliver","item":"deliver","ended_by":"pr"}' "$(jq -c 'select(.phase == "climb-deliver") | {phase, item, ended_by}' "$DATA/w2/sessions.jsonl")" \
    'the delivery session is recorded'
  assert_present "$DATA/w2/session-runner-report.md" 'with the report'
  assert_contains "$(cat "$DATA/w2/climb-board.html")" 'Finished after 1 rounds: its pull request is open.' 'and the climb board says so'

  round_task w2
  sed -i.bak 's/^Screen: no$/Screen: yes, workshop-widgets/' "$CLIMB_DIR/spec.md"
  : > "$CALLS"
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  assert_equals delivering "$(step w2)" 'a climb that shows on a screen delivers too'
  assert_contains "$(cat "$CALLS")" "the pull request waits for the captain's look before it merges" 'its note says it waits for the look'
  assert_contains "$(wakes)" "check: session-runner w2: its climb reached its target and is opening its pull request; the change shows on a screen" 'and firstmate is told'

  round_task w2
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  assert_equals relaunch-failed "$(FM_TEST_RELAUNCH_FAIL=1 step w2)" 'a relaunch that fails'
  assert_contains "$(crec w2 reason)" 'the relaunch for session 2 failed' 'stops the climb with why'
  pass 'a climb that meets its target and improves on the held-back cases opens its pull request'
}

# delivered_task: the climb w2 delivered, its window relaunched to open the
# pull request; prints the commit the held-back cases scored.
# The forge's stand-in: `gh pr view` reads the pull request as built from the
# task's pushed branch, or the head, branch, and state FM_TEST_PR_HEAD,
# FM_TEST_PR_BRANCH, and FM_TEST_PR_STATE give it.
mkdir -p "$TMP_ROOT/forgebin"
cat > "$TMP_ROOT/forgebin/gh" <<'EOF'
#!/bin/sh
[ "$1 $2" = "pr view" ] || exit 1
head=${FM_TEST_PR_HEAD:-$(git -C "$FM_TEST_PR_REMOTE" rev-parse -q --verify refs/heads/fm/w2)}
printf '{"headRefOid":"%s","headRefName":"%s","state":"%s"}\n' "$head" "${FM_TEST_PR_BRANCH:-fm/w2}" "${FM_TEST_PR_STATE:-OPEN}"
EOF
chmod +x "$TMP_ROOT/forgebin/gh"
export PATH=$TMP_ROOT/forgebin:$PATH FM_TEST_PR_REMOTE=$TMP_ROOT/remote-w2.git

delivered_task() {
  round_task w2
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  [ "$(step w2)" = delivering ] || fail 'the climb delivers'
  tip w2
}
finish_pass() { FM_CLIMB_INLINE=1 fm_climb_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$NOW"; }

test_climb_delivers_the_scored_version() {
  local wt=$TMP_ROOT/wt-w2 scored
  round_task w2
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  printf 'later\n' > "$wt/later.txt"
  git -C "$wt" add later.txt
  git -C "$wt" commit -q -m later
  assert_equals stopped "$(step w2)" 'a branch that moved after the target was met'
  assert_contains "$(crec w2 reason)" "it reached its target, but the project copy $wt is not the branch fm/w2, clean, at the best version" \
    'is never scored on the held-back cases or delivered'
  assert_equals '[]' "$(jq -sc 'map(select(.label == "heldback"))' "$CLIMB_DIR/results")" 'and no held-back scoring ran'
  scored=$(delivered_task)
  assert_equals "$scored" "$(crec w2 deliver_rev)" 'a delivery records the commit the held-back cases scored'
  printf 'more\n' > "$wt/more.txt"
  git -C "$wt" add more.txt
  git -C "$wt" commit -q -m more
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(finish_pass)" 'a pull request whose branch moved on'
  assert_contains "$(crec w2 reason)" "its pull request was reported, but the branch fm/w2 is at $(tip w2), not at $scored, the version the held-back cases scored; do not merge it" \
    'does not finish, and says why'
  assert_contains "$(wakes | tail -n 1)" 'do not merge it' 'firstmate is told'
  scored=$(delivered_task)
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(finish_pass)" 'a pull request whose branch was never pushed'
  assert_contains "$(crec w2 reason)" 'the branch fm/w2 as pushed to origin is at nothing it could read' 'does not finish either'
  scored=$(delivered_task)
  git -C "$wt" push -q origin "$(crec w2 start_rev):refs/heads/fm/w2"
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(finish_pass)" 'nor one whose pushed branch is another commit'
  assert_contains "$(crec w2 reason)" "the branch fm/w2 as pushed to origin is at $(crec w2 start_rev), not at $scored" 'naming both'
  scored=$(delivered_task)
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(FM_TEST_PR_HEAD=$(crec w2 start_rev) finish_pass)" 'nor one whose reported pull request has another head'
  assert_contains "$(crec w2 reason)" "the pull request https://github.com/acme/widgets/pull/9 has its head at $(crec w2 start_rev), not at $scored" \
    'as GitHub reads it, even with the branch pushed as scored'
  scored=$(delivered_task)
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(FM_TEST_PR_BRANCH=fm/other finish_pass)" 'nor one whose reported pull request is another branch'
  assert_contains "$(crec w2 reason)" 'is OPEN from the branch fm/other, not open from fm/w2' 'naming it'
  scored=$(delivered_task)
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: opened it\n' "$NOW" >> "$STATE/w2.status"
  assert_equals stopped "$(finish_pass)" 'nor one whose done line names no pull request'
  assert_contains "$(crec w2 reason)" 'no pull request address was recorded' 'saying so'
  scored=$(delivered_task)
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals finished "$(finish_pass)" 'the scored commit, pushed as it is and the head of its pull request, finishes the climb'
  pass 'a climb delivers only the commit its held-back cases scored'
}

test_climb_review_round() {
  local review=$TMP_ROOT/review-1.md later=$((NOW + 600))
  rv() { fm_session_runner_review "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$review" '' '' "$NOW" cannot-undo; }
  pass_at() { FM_CLIMB_INLINE=1 fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$1"; }
  local wt=$TMP_ROOT/wt-w2 fixed
  printf -- '- critical: the widget breaks on an empty list\n' > "$review"
  delivered_task >/dev/null
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  rv >/dev/null 2>&1 && fail 'a climb not yet finished takes no review round'
  assert_equals climb-deliver "$(crec w2 phase)" 'and stays to be finished by its own check'
  git -C "$TMP_ROOT/wt-w2" push -q origin fm/w2
  assert_equals finished "$(finish_pass)" 'the climb finishes'
  rv >/dev/null || fail 'a finished climb takes its review'
  : > "$CALLS"
  idle_since w2 "$((NOW + 100))"
  assert_equals relaunched "$(pass_at "$later")" 'the next pass starts its fix session, not a climb step'
  assert_contains "$(cat "$CALLS")" 'Review round 1 of your PR found the problems listed in' 'with the review note'
  assert_equals "$(printf 'review\nrunning')" "$(crec w2 phase; crec w2 outcome)" 'while the round runs'
  # Its fix session commits a fix that keeps the scores.
  printf 'fixed\n' > "$wt/fix.txt"
  git -C "$wt" add fix.txt
  git -C "$wt" commit -q -m fix
  fixed=$(tip w2)
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$((later + 1700))" >> "$STATE/w2.status"
  rv >/dev/null 2>&1 && fail 'a climb whose fixes are not yet scored takes no further review'
  assert_equals finished "$(pass_at "$((later + 1800))")" "a fix commit is scored before the round finishes"
  assert_equals "$fixed" "$(crec w2 deliver_rev)" 'and becomes the version a merge may land'
  assert_equals 1 "$(sed -n 's/^required=//p' "$STATE/w2.fix-check-one")" "and its critical fix still needs its fix check before a merge"
  assert_equals '["review-1-visible",10,[]] ["review-1-held-back",20,[]]' \
    "$(jq -c 'select(.kind == "scoring" and (.label | startswith("review"))) | [.label, .score, .failed]' "$CLIMB_DIR/results" | paste -sd ' ' -)" \
    'on the visible and the held-back cases'
  pass "a delivered climb's review round runs a fix session, and its fixes are scored before they may land"
}

test_climb_review_fix_that_regresses() {
  local review=$TMP_ROOT/review-1.md later=$((NOW + 600)) wt=$TMP_ROOT/wt-w2
  pass_at() { FM_CLIMB_INLINE=1 fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$1"; }
  printf -- '- critical: the widget breaks on an empty list\n' > "$review"
  delivered_task >/dev/null
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals finished "$(finish_pass)" 'the climb finishes'
  fm_session_runner_review "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$review" '' '' "$NOW" >/dev/null || fail 'a review round starts'
  idle_since w2 "$((NOW + 100))"
  assert_equals relaunched "$(pass_at "$later")" 'its fix session starts'
  printf '40\n' > "$wt/n.txt"
  git -C "$wt" commit -q -am 'a fix that slows it down'
  git -C "$wt" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$((later + 100))" >> "$STATE/w2.status"
  assert_equals stopped "$(pass_at "$((later + 200))")" 'a fix that no longer meets the target'
  assert_contains "$(crec w2 reason)" 'they score 40 on the visible cases, which no longer meets the target; do not merge the pull request' \
    'stops the run, saying not to merge'
  assert_equals "$(crec w2 best_rev)" "$(crec w2 deliver_rev)" 'the version a merge may land stays the scored one'
  pass "a review round's fix that scores worse is never delivered"
}

test_climb_routes_by_record() {
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  idle_since w2 "$((NOW - 300))"
  assert_equals scorer-ran "$(FM_CLIMB_INLINE=1 climb_pass)" 'a started climb'
  printf 'Spec: https://github.com/acme/widgets/issues/7\nBuild shape: session by session\n' > "$DATA/w2/launch-brief.md"
  assert_equals dryrun-passed "$(FM_CLIMB_INLINE=1 climb_pass)" 'goes on climbing after its brief changes its Build shape'
  rm -f "$DATA/w2/launch-brief.md"
  assert_equals round-kept "$(FM_TEST_BUILD="printf '25\n' > n.txt" FM_CLIMB_INLINE=1 climb_pass)" 'or loses its brief'
  pass 'a started climb is routed by its run record, not its brief'
}

test_climb_target_heldback_flat_stops() {
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  export FM_TEST_SCORER_MODES=fitted
  step w2 >/dev/null
  step w2 >/dev/null
  : > "$CALLS"
  assert_equals "$(printf 'round-kept\ntarget-met')" "$(climb_round w2 "printf '10\n' > n.txt")" 'the target is met'
  assert_equals stopped "$(step w2)" 'held-back cases that did not improve stop the climb'
  assert_contains "$(crec w2 reason)" 'it reached its target, but the held-back cases did not improve: they scored 60 against 60 at the start' 'with why'
  assert_contains "$(crec w2 reason)" "the best version (SCORE 10; all-run=pass; all-pass=pass) stays on fm/w2 at $(tip w2), and nothing is opened" 'leaving the best version on the branch'
  assert_equals '' "$(cat "$CALLS")" 'nothing is relaunched to open a pull request'
  assert_equals 1 "$(wakes | grep -c 'session-runner w2 stopped')" 'firstmate is told once'
  pass 'a climb whose held-back cases do not improve stops short'
}

test_climb_start_refusals() {
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  judged_spec > "$DATA/w2/launch-brief.md"
  assert_equals start-refused "$(step w2)" 'a judged climb whose example pictures are not in the project'
  assert_contains "$(crec w2 reason)" 'the climb cannot start: its Examples clarity file docs/__shots__/a.png is not in the starting commit' 'is refused with why'
  assert_absent "$WORKER_LOG/calls" 'before any worker runs'
  assert_absent "$DATA/climbs/widgets" 'or any private copy is taken'
  climb_task w2 'the tests in tests/jobs'
  sed -i.bak '/^Measures: /d' "$DATA/w2/launch-brief.md"
  assert_equals start-refused "$(step w2)" 'a spec missing a required line'
  assert_contains "$(crec w2 reason)" 'the climb cannot start: its Climb part has no Measures line' 'is refused with the reader'"'"'s why'
  climb_task w2 'the tests in tests/jobs'
  sed -i.bak "s/^- Models: .*/- Models: firstmate's rules/" "$DATA/w2/launch-brief.md"
  grep -q "^- Models: firstmate's rules$" "$DATA/w2/launch-brief.md" || fail 'the test sets a Models line left to the rules'
  assert_equals start-refused "$(step w2)" "a Models line left to firstmate's rules"
  assert_contains "$(crec w2 reason)" "the climb cannot start: its Models line leaves the models to firstmate's rules, which a climb cannot run on yet" \
    'is refused rather than run on default models'
  climb_task w2 'the tests in tests/jobs'
  sed -i.bak '/^harness=/d' "$STATE/w2.meta"
  assert_equals start-refused "$(step w2)" 'a model no harness runs'
  assert_contains "$(crec w2 reason)" 'no worker harness runs its scorer model claude-opus-5-5' 'is refused'
  climb_task w2 'the tests in tests/jobs'
  sed -i.bak 's/^harness=.*/harness=cursor/' "$STATE/w2.meta"
  assert_equals start-refused "$(FM_CLIMB_WORKER='' step w2)" 'a harness with no headless form'
  assert_contains "$(crec w2 reason)" 'its scorer model claude-opus-5-5 cannot run headless on cursor' 'is refused'
  assert_equals 1 "$(wakes | grep -c 'session-runner w2 stopped')" 'each refusal tells firstmate once'
  pass 'a climb that cannot run is refused before it starts'
}

# idle_since <id> <epoch>: the task window ended a turn at <epoch>.
idle_since() {
  grep -q '^busy_gen=' "$STATE/$1.meta" || printf 'window=sess:%s\nbackend=herdr\nbusy_gen=g1\n' "$1" >> "$STATE/$1.meta"
  printf 'g1\n' > "$STATE/$1.busy-gen"
  printf 'v1 gen=g1 seq=4 state=idle source=pi-ext event=stop ts=%s\n' "$2" > "$STATE/$1.busy-state"
}

# climb_pass: one runner pass over the climb task w2.
climb_pass() { fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w2.meta" w2 "$NOW"; }

test_climb_tick() {
  local entry=$TMP_ROOT/entry-standin.sh
  fm_test_remove_tree "$DATA/climbs"
  climb_task w2 'the tests in tests/jobs'
  assert_equals busy "$(FM_CLIMB_INLINE=1 climb_pass)" 'a climb waits for the task window to end its first turn'
  idle_since w2 "$((NOW - 30))"
  assert_equals settling "$(FM_CLIMB_INLINE=1 climb_pass)" 'and to settle'
  idle_since w2 "$((NOW - 300))"
  printf 'needs-decision [at=%s]: which way\n' "$NOW" > "$STATE/w2.status"
  assert_equals held "$(FM_CLIMB_INLINE=1 climb_pass)" 'an open decision of the window holds it'
  rm -f "$STATE/w2.status"
  assert_equals scorer-ran "$(FM_CLIMB_INLINE=1 climb_pass)" 'then a pass runs a step'
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s"\n' "$TMP_ROOT/entry-args" > "$entry"
  chmod +x "$entry"
  assert_equals climb-started "$(FM_SESSION_RUNNER_ENTRY=$entry climb_pass)" 'without FM_CLIMB_INLINE the step runs detached'
  local k
  for k in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP_ROOT/entry-args" ] || sleep 0.2; done
  assert_equals 'climb w2' "$(cat "$TMP_ROOT/entry-args")" 'as fm-session-runner.sh climb <task>'
  fm_lock_try_acquire "$STATE/w2.climb.lock" || fail 'the test takes the climb lock'
  assert_equals climb-busy "$(fm_climb_locked_step "$CONFIG" "$STATE" "$DATA" w2 "$NOW")" 'a step already running holds the next one off'
  fm_lock_release "$STATE/w2.climb.lock" >/dev/null 2>&1
  FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA "$ROOT/bin/fm-session-runner.sh" climb w2 \
    || fail 'the climb command exits 0'
  assert_equals climb-round "$(crec w2 phase)" 'the climb command runs one step: the dry run'
  printf 'enabled=0\n' > "$CONFIG/session-runner"
  assert_equals off "$(FM_CLIMB_INLINE=1 climb_pass)" 'a home that turned the runner off runs no climb'
  rm -f "$CONFIG/session-runner"
  pass 'a pass runs a climb one detached step at a time'
}

# The board command stand-in: records each call, prints the Bridge's --json
# answer with the next revision, or fails with FM_TEST_BOARD_FAIL=1.
BOARD=$TMP_ROOT/board-standin.sh
cat > "$BOARD" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FM_TEST_BOARD_LOG"
[ "${FM_TEST_BOARD_FAIL:-0}" != 1 ] || { echo "board.py: the Bridge is not answering" >&2; exit 3; }
n=$(grep -c . "$FM_TEST_BOARD_LOG")
printf '{"created": true, "changed": true, "revision": %s, "url": "https://bridge.test/boards/%s"}\n' "$n" "$2"
EOF
chmod +x "$BOARD"

test_climb_heldback_output_stays_private() {
  local page=$DATA/w2/climb-board.html log=$TMP_ROOT/board-calls
  export FM_TEST_BOARD_LOG=$log
  rm -f "$log"
  dry_task w2 leaky
  step w2 >/dev/null
  [ "$(step w2)" = dryrun-passed ] || fail 'the leaky scorer passes its dry run'
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  assert_equals "$(printf 'round-kept\ntarget-met')" "$(climb_round w2 "printf '10\n' > n.txt")" 'a round meets the target'
  assert_equals stopped "$(step w2)" 'a held-back reading with a field of its own is void'
  assert_contains "$(crec w2 reason)" 'scoring the held-back cases was void: its last line does not name each floor of the spec once' 'for a fixed reason'
  assert_not_contains "$(crec w2 reason; wakes; cat "$page" "$log")" 'secret-case-17' \
    'and what the scorer printed reaches neither firstmate nor the board page nor its publish note'
  assert_contains "$(jq -r 'select(.label == "heldback") | .detail' "$CLIMB_DIR/results")" 'secret-case-17' 'only the private records'
  rm -f "$CONFIG/session-runner" "$log"
  unset FM_TEST_BOARD_LOG
  pass "a scorer's own output stays in the private records"
}

test_climb_board() {
  local page=$DATA/w2/climb-board.html log=$TMP_ROOT/board-calls n
  export FM_TEST_BOARD_LOG=$log
  rm -f "$log" "$CONFIG/session-runner"
  round_task w2
  assert_present "$page" 'the dry run that passes writes the climb board'
  assert_contains "$(cat "$page")" '<meta name="ripplez-kit" content="report">' 'in the report kit'
  assert_contains "$(cat "$page")" 'Climbing: 0 rounds run so far, round 1 next.' 'saying where the climb stands'
  assert_contains "$(cat "$page")" 'No round has run yet.' 'before any round'
  assert_absent "$log" 'nothing is published without the board keys'
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  assert_equals round-kept "$(climb_round w2 "printf '25\n' > n.txt")" 'a kept round'
  assert_equals "publish climb-widgets-7 $page --as main --note Climbing: 1 rounds run so far, round 2 next. --your-part nothing --json --new --repo widgets" \
    "$(cat "$log")" 'is published by the runner, new the first time, under the spec issue'
  assert_equals "$(printf '1\nhttps://bridge.test/boards/climb-widgets-7')" \
    "$(printf '%s\n' "$(crec w2 board_rev)" "$(crec w2 board_url)")" 'and its revision and address are kept'
  assert_equals round-undone "$(climb_round w2 "printf '31\n' > n.txt")" 'an undone round'
  assert_contains "$(sed -n 2p "$log")" '--json --expect-revision 1' 'updates the board at the revision it last saw'
  fm_climb_config "$CONFIG"
  fm_climb_board "$STATE" "$DATA" w2
  assert_equals 2 "$(grep -c . "$log")" 'a page that did not change is not published again'
  assert_equals round-void "$(FM_TEST_BOARD_FAIL=1 climb_round w2 "exit 3")" 'a void round'
  assert_contains "$(crec w2 board_error)" 'publishing the climb board as climb-widgets-7 failed (exit status 3): board.py: the Bridge is not answering' \
    'whose publish fails keeps why'
  assert_equals running "$(crec w2 outcome)" 'and the climb goes on'
  assert_equals round-no-change "$(climb_round w2 true)" 'a round that changed nothing'
  assert_contains "$(sed -n 4p "$log")" '--expect-revision 2' 'is published at the last revision that went through'
  assert_equals '' "$(crec w2 board_error)" 'which clears the failure'
  local html
  html=$(cat "$page")
  assert_equals 1 "$(grep -c '<circle [^>]*class="mark"><title>Round 1: kept, SCORE 25' "$page")" 'a kept round is a filled circle at its score'
  assert_equals 1 "$(grep -c '<circle [^>]*class="mark hollow"><title>Round 2: undone, SCORE 31' "$page")" 'an undone round a hollow circle'
  assert_contains "$html" 'class="line"><title>Round 3: void</title></path>' 'a void round a cross'
  assert_contains "$html" 'class="mark hollow"><title>Round 4: changed nothing</title></rect>' 'a round that changed nothing a hollow square'
  assert_contains "$html" '<title>The best score so far</title>' 'with the best score so far'
  assert_contains "$html" '<title>Target: 12 or lower</title>' 'the target'
  assert_contains "$html" 'No shaded band: the starting version scored the same twice, so the noise is 0.' 'and the noise'
  assert_contains "$html" 'Hollow circle: a round that was scored and undone' 'with a legend in words'
  assert_contains "$html" '<li>Rounds run: 4 (1 kept, 2 flat, 1 void)</li>' 'the Report fields'
  assert_contains "$html" '<tr data-rz-card><td>3</td><td>void</td><td>not scored</td><td>the builder ended with exit status 3</td>' 'and a table of rounds'
  chmod u+w "$CLIMB_DIR/scorer/score"
  printf '# changed\n' >> "$CLIMB_DIR/scorer/score"
  assert_equals round-stopped "$(climb_round w2 "printf '20\n' > n.txt")" 'a broken lock stops the climb'
  html=$(cat "$page")
  assert_contains "$html" 'Stopped after 4 rounds: the climb' 'the board says it stopped'
  assert_contains "$html" 'scorer lock broke in round 5: a scorer file in the climb' 'and why'
  assert_contains "$html" 's private folder/scorer changed' 'naming the private folder only in words'
  for n in "$CLIMB_DIR" data/climbs 'tests/jobs' 'Held-back rule'; do
    assert_not_contains "$html" "$n" "and never shows $n"
  done
  assert_contains "$(tail -n 1 "$log")" "--note Stopped after 4 rounds: the climb's scorer lock broke in round 5: a scorer file in the climb's private folder/scorer changed" 'its publish note names the folder only in words too'
  assert_not_contains "$(cat "$log")" "$CLIMB_DIR" 'and no publish carries its path'
  round_task w2
  printf 'climb-board=%s\nclimb-board-as=main\n' "$BOARD" > "$CONFIG/session-runner"
  fm_session_runner_set "$STATE" w2 board_rev=7 board_url=https://bridge.test/boards/climb-widgets-7
  climb_round w2 "exit 3" >/dev/null
  climb_round w2 "exit 3" >/dev/null
  assert_contains "$(crec w2 reason)" '2 void rounds in a row' 'a climb that stops'
  assert_contains "$(crec w2 reason)" '; the climb board is https://bridge.test/boards/climb-widgets-7' 'names its board in the stop'
  assert_contains "$(wakes | tail -n 1)" 'the climb board is https://bridge.test/boards/climb-widgets-7' 'so firstmate can open it'
  assert_contains "$(cat "$page")" 'Stopped after 2 rounds: 2 void rounds in a row' 'and the board says it stopped'
  assert_not_contains "$(cat "$page")" 'the climb board is' 'without pointing at itself'
  assert_not_contains "$(tail -n 1 "$log")" '--finishes' 'a stopped climb does not finish its spec'
  : > "$log"
  fm_session_runner_set "$STATE" w2 look=asked look_shown=1 look_card= 'look_note=Look at the best version in the Workshop.'
  fm_climb_config "$CONFIG"
  fm_climb_board "$STATE" "$DATA" w2
  assert_contains "$(head -n 1 "$log")" '--your-part workshop-look' 'the publish names the look card before it is asked'
  assert_contains "$(tail -n 1 "$log")" 'card climb-widgets-7 workshop-look ' 'the runner asks that card after publishing'
  fm_session_runner_set "$STATE" w2 look=given
  fm_climb_board "$STATE" "$DATA" w2
  assert_contains "$(tail -n 1 "$log")" '--your-part nothing' 'a completed look is no longer requested'
  rm -f "$CONFIG/session-runner"
  unset FM_TEST_BOARD_LOG
  pass 'the runner writes the climb board after every step and publishes it when the board keys are set'
}

test_climb_report() {
  local report
  rm -f "$CONFIG/session-runner"
  round_task w2
  climb_round w2 "printf '25\n' > n.txt" >/dev/null
  climb_round w2 "printf '31\n' > n.txt" >/dev/null
  climb_round w2 "exit 3" >/dev/null
  fm_session_runner_set "$STATE" w2 "board_error=publishing the climb board as climb-widgets-7 failed (exit status 3)"
  report=$(bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-backend.sh"; . "$1/bin/fm-session-runner-lib.sh"; fm_session_runner_report "$2" "$3" w2' _ "$ROOT" "$DATA" "$STATE")
  assert_contains "$report" '# Climb w2' 'a climb without its library loaded is still reported as a climb'
  assert_not_contains "$report" '- Rounds run' 'with no Report fields it cannot read'
  report=$(fm_session_runner_report "$DATA" "$STATE" w2)
  assert_contains "$report" '# Climb w2' 'the report names a climb'
  assert_contains "$report" '- Rounds run: 3 (1 kept, 1 flat, 1 void)' 'with the rounds run'
  assert_contains "$report" "- Best score: SCORE 25; all-run=pass; all-pass=pass at $(tip w2 | cut -c1-12), from 30 at the start" 'the best score and its commit'
  assert_contains "$report" '- Held-back score: not scored (60 at the start)' 'the held-back score before it is scored'
  assert_contains "$report" '- Tokens: input 400, output 80, cache read 2000, cache write 28, of the scorer and round workers' "the climb workers' tokens"
  assert_contains "$report" '- Tokens in all, counting the task window: input 400' 'and the tokens in all'
  assert_contains "$report" "- Climb board: $DATA/w2/climb-board.html; its last publish failed: publishing the climb board as climb-widgets-7 failed (exit status 3)" \
    'the board and its failed publish'
  assert_contains "$report" '- Sessions: 4, counting the task window and every scorer and round worker' 'the scorer worker counts as a session'
  assert_contains "$report" '| - | climb | scorer-1 |' 'and is listed as one'
  assert_contains "$report" '| climb | round-3 |' 'with every round'
  assert_not_contains "$report" 'Items passing' 'without the item lines of an item-by-item build'
  assert_not_contains "$report" '## Per item' 'or its per-item table'
  assert_not_contains "$report" "$CLIMB_DIR" 'and never the private folder'
  round_task w2
  climb_round w2 "printf '10\n' > n.txt" >/dev/null
  step w2 >/dev/null
  assert_contains "$(fm_session_runner_report "$DATA" "$STATE" w2)" '- Held-back score: 20, from 60 at the start, a gap of 40 against a noise of 0' \
    'once scored, the held-back score has its gap and noise'
  pass 'the report of a climb carries its Report fields, its board, and its scorer worker'
}

# --- end to end ---------------------------------------------------------------

TOY=$TMP_ROOT/toy-builder.sh
# The toy builder: each call is the next round, counted in FM_TEST_TOY_COUNT,
# and FM_TEST_TOY_PLAN gives each round's change in turn: a number to write to
# n.txt, "same" for no change, or "<number>+broken" to write it and break the
# all-pass floor.
cat > "$TOY" <<'EOF'
#!/bin/sh
r=$(( $(cat "$FM_TEST_TOY_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$r" > "$FM_TEST_TOY_COUNT"
step=$(printf '%s\n' $FM_TEST_TOY_PLAN | sed -n "${r}p")
case "$step" in
  '' | same) ;;
  *+broken) printf '%s\n' "${step%+broken}" > n.txt; mkdir -p src/fixtures; printf 'x\n' > src/fixtures/broken ;;
  *) printf '%s\n' "$step" > n.txt ;;
esac
EOF
chmod +x "$TOY"

# toy_climb <plan>: the climb task w2 alone in the home, its window idle after
# its first turn, with the toy builder following <plan>.
toy_climb() {
  fm_test_remove_tree "$DATA/climbs"
  rm -f "$STATE"/*.meta "$CONFIG/session-runner" "$CALLS"
  climb_task w2
  idle_since w2 "$((NOW - 300))"
  export FM_TEST_SCORER_MODES=good FM_TEST_BUILD="sh $TOY" FM_TEST_TOY_COUNT=$WORKER_LOG/toy-count FM_TEST_TOY_PLAN=$1
  rm -f "$FM_TEST_TOY_COUNT"
  START_REV=$(tip w2)
}
# tick: one runner tick over the home, each climb step in the foreground.
tick() { FM_CLIMB_INLINE=1 fm_session_runner_tick "$CONFIG" "$STATE" "$DATA" "$NOW"; }
# ticks <n>: n ticks, printing the climb's phase and outcome after each.
ticks() {
  local k
  for k in $(seq "$1"); do
    tick
    printf '%s/%s\n' "$(crec w2 phase)" "$(crec w2 outcome)"
  done | paste -sd ' ' -
}

test_climb_end_to_end_toy() {
  local report
  toy_climb '25 26 18+broken 18 10'
  assert_equals 'climb-note/running climb-note/running' "$(ticks 2)" 'a tick starts the climb, which waits for the private note'
  assert_contains "$(wakes)" "file the architect's note at $CLIMB_DIR/note.md" 'firstmate is told where to file it'
  printf 'Hold back the tests in tests/jobs.\n' > "$CLIMB_DIR/note.md"
  assert_equals 'climb-dryrun/running climb-round/running' "$(ticks 2)" 'the note filed, ticks run the scorer worker and the dry run'
  assert_equals '30' "$(crec w2 best)" 'which scores the start'
  assert_equals 'climb-round/running climb-round/running climb-round/running climb-round/running climb-heldback/running' \
    "$(ticks 5)" 'five ticks run five rounds, the last meeting the target'
  assert_equals '[1,"kept",25] [2,"undone",26] [3,"undone",18] [4,"kept",18] [5,"kept",10]' "$(rounds)" \
    'a gain is kept, no gain is undone, a broken floor is undone, and the next gains are kept'
  assert_equals "$(printf '10\n%s\n5\n0\n0' "$(tip w2)")" "$(for k in best best_rev rounds flat void; do crec w2 "$k"; done)" \
    'the best version is on the branch'
  assert_equals 3 "$(git -C "$TMP_ROOT/wt-w2" rev-list --count "$START_REV..fm/w2")" 'as the three kept rounds and nothing else'
  assert_absent "$TMP_ROOT/wt-w2/src/fixtures/broken" 'the broken round left nothing behind'
  git -C "$TMP_ROOT/wt-w2" rev-parse -q --verify refs/climb/w2/round-3 >/dev/null || fail 'but is kept aside under its ref'
  : > "$CALLS"
  assert_equals 'climb-deliver/running' "$(ticks 1)" 'the next tick scores the held-back cases and delivers'
  assert_equals 20 "$(crec w2 hb_final)" 'the held-back cases improved'
  assert_contains "$(cat "$CALLS")" 'w2 relaunch --note' 'the task window is relaunched to open the pull request'
  assert_contains "$(cat "$CALLS")" '- Rounds run: 5 (3 kept, 2 flat, 0 void)' 'with the Report fields'
  assert_equals 'climb-deliver/running' "$(ticks 1)" 'a tick waits for the pull request'
  git -C "$TMP_ROOT/wt-w2" push -q origin fm/w2
  printf 'done [at=%s]: PR https://github.com/acme/widgets/pull/9\n' "$NOW" >> "$STATE/w2.status"
  assert_equals 'climb-deliver/finished climb-deliver/finished' "$(ticks 2)" 'the done line finishes the climb, and it stays finished'
  report=$(cat "$DATA/w2/session-runner-report.md")
  assert_contains "$report" '- Rounds run: 5 (3 kept, 2 flat, 0 void)' 'the report has the rounds run'
  assert_contains "$report" '- Best score: SCORE 10; all-run=pass; all-pass=pass' 'the best score'
  assert_contains "$report" '- Held-back score: 20, from 60 at the start, a gap of 40 against a noise of 0' 'the held-back score and its gap'
  assert_contains "$(cat "$DATA/w2/climb-board.html")" 'Finished after 5 rounds' 'the climb board says it finished'
  assert_equals 5 "$(cat "$FM_TEST_TOY_COUNT")" 'the builder ran once per round'
  assert_equals 1 "$(grep -c '^scorer ' "$WORKER_LOG/calls")" 'and the scorer worker once'
  assert_not_contains "$(cat "$DATA"/w2/climb/r*.prompt.md)" "$CLIMB_DIR" 'no builder was told where the scorer lives'
  assert_equals '' "$(wakes | grep 'session-runner w2 stopped')" 'firstmate was never told the climb stopped'
  unset FM_TEST_BUILD FM_TEST_TOY_PLAN
  pass 'ticks drive a toy climb from its private note to its pull request'
}

test_climb_end_to_end_flat() {
  toy_climb '31 same 32 10'
  assert_equals 'climb-note/running' "$(ticks 1)" 'the climb waits for its private note'
  printf 'Hold back the tests in tests/jobs.\n' > "$CLIMB_DIR/note.md"
  assert_equals 'climb-dryrun/running climb-round/running' "$(ticks 2)" 'the scorer worker and the dry run'
  assert_equals 'climb-round/running climb-round/running climb-round/stopped' "$(ticks 3)" 'three rounds without a gain stop the climb'
  assert_equals 'climb-round/stopped climb-round/stopped' "$(ticks 2)" 'and later ticks run nothing'
  assert_equals 3 "$(cat "$FM_TEST_TOY_COUNT")" 'the builder ran three rounds'
  assert_equals '[1,"undone",31] [2,"no-change",null] [3,"undone",32]' "$(rounds)" 'each undone or unchanged'
  assert_equals "$START_REV" "$(tip w2)" 'the branch is back at the start'
  assert_contains "$(crec w2 reason)" '3 rounds in a row brought no real gain; no round was kept, so nothing is opened' 'with why'
  assert_equals 1 "$(wakes | grep -c 'session-runner w2 stopped')" 'firstmate is told once'
  assert_equals '' "$(cat "$CALLS" 2>/dev/null)" 'and no pull request is asked for'
  unset FM_TEST_BUILD FM_TEST_TOY_PLAN
  pass 'ticks stop a toy climb that never gains after three flat rounds'
}

fm_test_run test_climb_spec_lines test_climb_spec_refusals test_climb_mode test_climb_brief_part test_climb_part_reader \
  test_climb_private_folder test_climb_private_note_gate test_climb_scorer_worker test_climb_lock \
  test_climb_dryrun_passes test_climb_scoring_fence test_climb_copies_as_checked_out test_climb_dryrun_worse_not_worse test_climb_dryrun_floor_never_fails \
  test_climb_dryrun_unreadable test_climb_dryrun_start_floors test_climb_dryrun_linked_scorer test_climb_dryrun_slow_scorer \
  test_climb_round_setup_reuse test_climb_scores_exact test_climb_round_kept test_climb_sandbox test_climb_round_reading_must_be_clean test_climb_round_undone_no_gain test_climb_round_floor_fails \
  test_climb_round_outside_may_change test_climb_round_locked_path test_climb_round_paths_as_written test_climb_round_leak_voids \
  test_climb_round_builder_fails_voids test_climb_round_keeps_wandering_work test_climb_round_prompt test_climb_round_prompt_without_builder_part \
  test_climb_stops_flat test_climb_stops_void test_climb_caps test_climb_caps_are_hard test_climb_target_then_heldback_improves_delivers \
  test_climb_delivers_the_scored_version test_climb_review_round test_climb_review_fix_that_regresses test_climb_routes_by_record \
  test_climb_target_heldback_flat_stops test_climb_start_refusals test_climb_tick \
  test_climb_heldback_output_stays_private test_climb_board test_climb_report test_climb_end_to_end_toy test_climb_end_to_end_flat
