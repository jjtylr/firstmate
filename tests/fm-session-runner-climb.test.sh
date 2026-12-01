#!/usr/bin/env bash
# Behavior tests for climbs (bin/fm-session-runner-lib.sh's climb reader and
# docs/configuration.md "Session-by-session builds"): the spec lines a climb
# adds, read from a real brief file, and how a run treats a climb brief.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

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
# shellcheck source=bin/fm-session-runner-lib.sh
. "$ROOT/bin/fm-session-runner-lib.sh"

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
  assert_contains "$s" "$(printf 'limit_rounds=12\nlimit_hours=3\nlimit_tokens=1500000')" 'the Limits line sets the caps, hours rounded up'
  assert_contains "$s" 'hours=4' 'Planned keeps its meaning as the estimate'
  script_spec 'Limits: 4 hours, 20 million tokens' > "$SPEC"
  assert_contains "$(spec)" "$(printf 'limit_rounds=10\nlimit_hours=4\nlimit_tokens=20000000')" 'a part the Limits line leaves out takes its default'
  script_spec 'Limits: 3 rounds, 500000 tokens' > "$SPEC"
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
  { script_spec; printf '%s\n' '## Gates for release' '- Josh'"'"'s yes for a scorer that takes about 4 minutes.'; } > "$SPEC"
  assert_contains "$(climb)" 'gate_slow_scorer=1' "a Gates for release line naming Josh's yes for the scorer allows a slow one"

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
  assert_equals skip "$(fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 100)" 'a pass leaves a climb to the climb runner'
  assert_equals '' "$(fm_session_runner_get "$STATE" w1 outcome)" 'and records no session run'
  { script_spec; fm_session_runner_brief_section fm/w1 forced; } > "$brief"
  assert_equals climb "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" 'the session-by-session line does not make a climb item by item'
  script_spec > "$brief"
  assert_equals unscaffolded "$(fm_session_runner_mode "$brief" "$(fm_session_runner_spec "$brief")")" 'a climb without the spec build section'
  assert_equals unscaffolded "$(fm_session_runner_task "$CONFIG" "$STATE" "$DATA" "$STATE/w1.meta" w1 100)" 'is not run'
  assert_contains "$(cut -f5 "$STATE/.wake-queue")" "its spec's Build shape is a climb, but its brief was made without bin/fm-brief.sh --spec-build" 'and firstmate is told so'
  pass 'a climb brief is a climb, never an item-by-item run'
}

fm_test_run test_climb_spec_lines test_climb_spec_refusals test_climb_mode
