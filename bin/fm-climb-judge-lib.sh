#!/usr/bin/env bash
# fm-climb-judge-lib.sh - a judged climb's judges, captures, and screen ending.
# Sourced, never executed, after bin/fm-climb-lib.sh, which owns the climb's
# private folder, fence, scorings, rounds, and stop rules and hands a judged
# climb's own steps here. docs/configuration.md "Climbs" owns the spec lines
# and settings; this header owns the mechanics below.
#
# THE JUDGE LIST (fm_climb_judge_families). config/climb-judges.json, when
# present, replaces the built-in list (_FM_CLIMB_JUDGES_DEFAULT: GPT through
# Pi, then Claude, each at the model and effort firstmate uses when one family
# reviews the other's work). Each family names the builder models that belong
# to it (shell patterns) and the harness, model, and effort a judge of it runs
# on. A list it cannot read stops the climb; it never falls back to the
# built-in one.
#
# PICKING (fm_climb_pick_judges). At the climb's start: the builder's family
# is the first whose patterns match the build model (none: the climb does not
# start). Of the other families that can run headless here, in list order:
# two or more give one judge from each of the first two; exactly one gives two
# separate sessions of its model; none stops the climb before it starts. The
# two judges are kept as judge_1 and judge_2 in the run record and never
# change; a judge that cannot run later gives no answer, so its round is void.
#
# WHAT A JUDGE GETS (fm_climb_judge_prompt, fm_climb_leak_check). Only the
# spec's ### Judges lines (Work, Criterion, Examples, Requirements, House
# rules) and pictures under neutral names, in a temporary folder that holds
# just examples/<criterion>-<score>.<ext> and A/ and B/, each holding
# view-<n>.<ext>. The leak check refuses the Goal sentence, a Target's number
# with its direction, a round number or round id, the words champion,
# candidate, baseline, sentinel, holdout, and calibrated, and the private
# folder's path; on a prompt it also needs the read-only instruction. A Judges
# part that fails it stops the climb before it starts. A judge runs in the
# climb's fence with read tools only (no command or web tool, no gh, no board
# command), one-shot, on its family's harness.
#
# EXAMPLES (fm_climb_examples_copy). Each Examples path is read from the
# starting commit into examples/ in the private folder at the climb's start
# and fingerprinted (examples.lock, examples_lock in the run record), so a
# later edit has no effect; a changed copy stops the climb.
#
# CAPTURE (fm_climb_capture). `scorer/capture <copy> visible|held-back <out>`
# on a fresh copy of a version, fenced like a scoring but allowed to connect
# to this machine itself, with a block of the climb's own ports
# (bin/fm-climb-lib.sh) in FM_CLIMB_PORTS, writes the pictures the Capture line names (.png,
# .jpg, .jpeg, .webp, or .gif) into <out>. A judged climb's `scorer/score`
# prints `FLOORS; <floor>=pass|fail; ...` in place of a SCORE line.
#
# THE VERDICT (fm_climb_verdict). Each judge sees the older and the newer
# version in both orders (AB: A older; BA: A newer), four answers in all. A
# judge prefers a version only when it picks it in both orders. A criterion's
# value on each side is the middle of the four answers, or the lower judge's
# own average when the two judges are 1.5 points or more apart. The newer
# version wins only when both judges prefer it and no criterion's value fell;
# a judge that gives no readable answer voids the whole judging.
#
# DRY RUN (fm_climb_judged_dryrun). The scorer worker delivers scorer/score,
# scorer/capture, scorer/worse.patch, broken-<floor>.patch per floor, and
# scorer/serve for a Screen: yes climb. The start passes every floor on the
# visible and held-back cases, each broken copy fails its floor, captures
# work on both, two captures of the start are judged against each other and
# both judges must not prefer the same one, and both judges must prefer the
# start over the worse copy. The start's values come from that last judging
# and must not already meet every Target. Slowness and retries are as for a
# script-scored dry run.
#
# ROUNDS, HELD BACK, REVIEW FIXES. A round's change that keeps every floor is
# captured beside the best version and judged; kept only on the verdict above.
# At the held-back scoring the best version must pass every floor and both
# judges must prefer it over the start on the held-back captures. A review
# round's fixes must pass every floor on both sets, not be judged worse than
# the delivered version by both judges, and still be preferred over the start
# on the held-back captures.
#
# THE SCREEN ENDING (_fm_climb_show, fm_climb_looked). A judged climb whose
# Screen line is yes, once delivered or when it stops with a kept version,
# leaves its best version running from `scorer/serve <copy> <port>` on the
# first free port from 5100 to 5199 on 127.0.0.1 (this machine must be the
# Bridge's host), fenced like a capture, puts it in the Workshop (below), and
# asks the captain on the climb board's card workshop-look to open the app
# there. A delivered one then waits (phase climb-look) after its pull request
# is reported, so the merge script refuses it, until `fm-session-runner.sh
# looked <task-id>` records the captain's look; the next pass finishes it.
#
# IN THE WORKSHOP (_fm_climb_workshop_set, _fm_climb_workshop_clear,
# fm_climb_look_pass). Through the home's board command (climb-board): `list
# --json` finds the one open Workshop session on the Screen line's app, `show
# <session> --json` says whether another branch's preview is on it, which is
# left alone, and `preview <session> --branch <branch> --port <port>` sets the
# climb's. The board command cannot open a session; the captain's first note
# on the app does. What stops it is in firstmate's notification and the look
# card, which then say the Workshop shows the usual copy, and each pass tries
# again while the look is wanted. Every pass after the look is over (given, or
# a delivered climb that stopped) stops the preview and takes it off the
# session, if it is still the climb's, until that works; a delivered climb
# that stopped also withdraws its look card.
#
# CONFIG: fm_climb_config (bin/fm-climb-lib.sh) reads climb-judge-seconds,
# how long one judge may run, and climb-serve-seconds, how long the preview
# may take to answer on its port.

# The built-in judge list: GPT through Pi, then Claude.
_FM_CLIMB_JUDGES_DEFAULT='{"families": [
  {"family": "gpt", "models": ["gpt-*", "*/gpt-*"], "harness": "pi", "model": "openai-codex/gpt-6.2-sol", "effort": "xhigh"},
  {"family": "claude", "models": ["claude-*", "*/claude-*"], "harness": "claude", "model": "claude-opus-5-5", "effort": "high"}
]}'

# _fm_climb_judged_deliverables <climb> <floors>: the "What to deliver" part
# of a judged climb's scorer worker instructions (DRY RUN in the header).
# shellcheck disable=SC2016 # the backticks are markdown in the prompt.
_fm_climb_judged_deliverables() {
  local climb=$1 floors=$2 floor
  printf -- '- scorer/capture: an executable run as `scorer/capture <copy-folder> visible <out-folder>` or `scorer/capture <copy-folder> held-back <out-folder>`, where <copy-folder> is a fresh clean copy of some version of the project. It writes into <out-folder> the pictures the Capture line names (.png, .jpg, .jpeg, .webp, or .gif), the same views, under the same file names, for every version, on the visible cases or on the held-back cases the builder is never shown. Judges compare two versions picture by picture, so a capture must show only the version: no clock, random data, or animation that differs between two captures of one version.\n'
  printf -- '- scorer/score: an executable run as `scorer/score <copy-folder> visible` or `scorer/score <copy-folder> held-back` that checks the floors and prints as its last line exactly `FLOORS; <floor>=pass|fail; ...`'
  if [ -n "$floors" ]; then
    printf ', naming every floor: %s' "$(printf '%s\n' "$floors" | cut -d ' ' -f 1 | paste -sd ' ' - | sed 's/ /, /g')"
  else
    printf ' (with no floors, just `FLOORS`)'
  fi
  printf '. It exits 0 whenever it prints that line, a failing floor included; any other exit status voids the reading.\n'
  if [ "$(_fm_sr_kv "$climb" screen)" = yes ]; then
    printf -- '- scorer/serve: an executable run as `scorer/serve <copy-folder> <port>` that serves that version of the app on 127.0.0.1:<port> and keeps running, in the foreground, until it is stopped; it is how the captain sees the best version.\n'
  fi
  printf -- '- scorer/worse.patch: a patch `git apply` takes on the starting version that makes it look clearly worse to a judge.\n'
  while IFS= read -r floor; do
    [ -n "$floor" ] || continue
    printf -- '- scorer/broken-%s.patch: a patch on the starting version that makes the %s floor fail.\n' "${floor%% *}" "${floor%% *}"
  done <<< "$floors"
  printf -- '- Anything else these commands need, such as the held-back cases, also under scorer/.\n\n'
  printf 'Each command runs from this folder with no network beyond this machine itself, may read only scorer/ and the copy, and may write only the copy, the out-folder, and its own temporary folder ($TMPDIR); so put everything it needs, a headless browser and dependencies included, under scorer/.\n'
  printf 'Whatever a command starts that listens (the app, a browser) must listen on 127.0.0.1, on ports it reads from $FM_CLIMB_PORTS, four port numbers separated by spaces, which every capture and serve run gets; serve also listens on its <port>. The four differ from run to run, so never write one into a file.\n'
  printf 'You have four such ports in $FM_CLIMB_PORTS now, and can connect to this machine on those only: every other local port is refused to you. Use one of them as the <port> when you try serve.\n'
  printf 'One capture or check, setup included, should take under about two minutes. Run each on a copy of start/ in your $TMPDIR before you finish to see it works, and capture it twice to see the pictures do not change.\n'
}

# fm_climb_judge_families <config-dir>: the judge list, one family a line as
# "<family>\t<harness>\t<model>\t<effort>\t<pattern> <pattern>...", in list
# order, the effort - when the family names none. Prints why and fails when
# config/climb-judges.json cannot be read: not JSON, no families, a family
# without its name, patterns, harness, or model, a name twice, or a model its
# own patterns do not match.
fm_climb_judge_families() {
  local file=$1/climb-judges.json json out fam pats model p ok
  if [ -f "$file" ]; then
    json=$(cat "$file" 2>/dev/null) || { printf '%s cannot be read\n' "$file"; return 1; }
  else
    json=$_FM_CLIMB_JUDGES_DEFAULT
  fi
  out=$(printf '%s' "$json" | jq -r '
    def str: type == "string" and test("^[^\t\n ]+$");
    if (.families | type) != "array" or (.families | length) == 0 then "error\tit lists no families"
    else .families[] |
      if type != "object" then "error\ta family is not an object"
      elif (.family | str | not) then "error\ta family has no one-word name"
      elif (.models | type) != "array" or (.models | length) == 0 or (.models | all(str) | not) then "error\tfamily \(.family) has no model patterns"
      elif (.harness | str | not) or (.model | str | not) then "error\tfamily \(.family) has no harness or model"
      elif .effort != null and (.effort | str | not) then "error\tfamily \(.family) has an effort that is not one word"
      else [.family, .harness, .model, (.effort // "-"), (.models | join(" "))] | join("\t") end
    end' 2>/dev/null) || { printf '%s is not JSON with a families list\n' "$file"; return 1; }
  if p=$(printf '%s\n' "$out" | grep -m 1 '^error'); then
    printf '%s: %s\n' "$file" "${p#error$'\t'}"
    return 1
  fi
  fam=$(printf '%s\n' "$out" | cut -f 1 | sort | uniq -d | head -n 1)
  [ -z "$fam" ] || { printf '%s: family %s is listed twice\n' "$file" "$fam"; return 1; }
  while IFS=$'\t' read -r fam _ model _ pats; do
    ok=
    for p in $pats; do
      # shellcheck disable=SC2254 # the pattern is the list's own.
      case "$model" in $p) ok=1 ;; esac
    done
    [ -n "$ok" ] || { printf "%s: family %s's judge model %s does not match its own model patterns\n" "$file" "$fam" "$model"; return 1; }
  done <<< "$out"
  printf '%s\n' "$out"
}

# _fm_climb_family_of <families> <model>: the first family whose patterns
# match <model>; fails, printing nothing, when none does.
_fm_climb_family_of() {
  local fam pats p
  while IFS=$'\t' read -r fam _ _ _ pats; do
    for p in $pats; do
      # shellcheck disable=SC2254 # the pattern is the list's own.
      case "$2" in $p) printf '%s\n' "$fam"; return 0 ;; esac
    done
  done <<< "$1"
  return 1
}

# fm_climb_pick_judges <config-dir> <build-model>: the two judges, one a line
# as "<family>|<harness>|<model>|<effort>" (PICKING in the header). Prints why
# and fails when no judge of another family can run.
fm_climb_pick_judges() {
  local config=$1 build=$2 families mine fam harness model effort
  local -a other=()
  families=$(fm_climb_judge_families "$config") || { printf 'its judge list cannot be read: %s\n' "$families"; return 1; }
  if ! mine=$(_fm_climb_family_of "$families" "$build"); then
    printf 'its build model %s belongs to no family on the judge list, so no judge can be shown to be of another family\n' "$build"
    return 1
  fi
  while IFS=$'\t' read -r fam harness model effort _; do
    [ "$fam" != "$mine" ] || continue
    [ "$effort" != - ] || effort=
    # A judge of another family must still run headless here.
    _fm_climb_worker_command "$config" "$harness" "$model" "$effort" /dev/null judge /dev/null || continue
    other+=("$fam|$harness|$model|$effort")
  done <<< "$families"
  case "${#other[@]}" in
    0)
      printf 'no judge of a family other than the builder'"'"'s (%s) can run here, and a model never judges its own family'"'"'s work\n' "$mine"
      return 1
      ;;
    1) printf '%s\n%s\n' "${other[0]}" "${other[0]}" ;;
    *) printf '%s\n%s\n' "${other[0]}" "${other[1]}" ;;
  esac
}

# fm_climb_leak_check <file> <climb> [prompt] [private-folder]: print one
# finding a line and fail when <file> gives away what a judge must not know
# (WHAT A JUDGE GETS in the header); with prompt it must also tell the judge
# to work read-only.
fm_climb_leak_check() {
  local file=$1 climb=$2 prompt=${3:-} dir=${4:-} goal name num way word found=0
  goal=$(_fm_sr_kv "$climb" goal | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//; s/\.$//')
  finding() { printf '%s\n' "$1"; found=1; }
  if [ "${#goal}" -ge 10 ] && tr -s '[:space:]' ' ' < "$file" | grep -qiF -e "$goal"; then
    finding 'it gives away the Goal'
  fi
  while read -r name num way; do
    [ -n "$name" ] || continue
    num=${num%.0}
    perl -0777 -ne 'BEGIN { ($n, $w) = splice @ARGV, 0, 2 } exit(/(?:^|[^0-9.])\Q$n\E(?:\.0+)?\s+or\s+\Q$w\E\b/i ? 0 : 1)' \
      "$num" "$way" "$file" && finding "it gives away the $name target, $num or $way"
  done < <(_fm_sr_kv_all "$climb" target)
  grep -qiE '(^|[^[:alnum:]])round[[:space:]]*#?[0-9]' "$file" && finding 'it names a round number'
  grep -qiE '(^|[^[:alnum:]])r[0-9]{2}([^[:alnum:]]|$)' "$file" && finding 'it names a round id'
  for word in champion candidate baseline sentinel holdout calibrated; do
    grep -qiE "(^|[^[:alnum:]])$word" "$file" && finding "it uses the word \"$word\""
  done
  if [ -n "$dir" ] && grep -qF -e "$dir" -e 'data/climbs' "$file"; then
    finding "it names the climb's private folder"
  fi
  if [ -n "$prompt" ] && ! grep -qiF 'read-only' "$file"; then
    finding 'it does not tell the judge to work read-only'
  fi
  unset -f finding
  [ "$found" = 0 ]
}

# _fm_climb_examples <climb>: each example, "<criterion>\t<score>\t<path>",
# from the Examples lines (`4 = <path>; 8 = <path>`). Prints a line starting
# "error\t" for one it cannot read.
_fm_climb_examples() {
  _fm_sr_kv_all "$1" examples | perl -ne '
    chomp; my ($c, $rest) = split / /, $_, 2;
    for my $p (split /;/, $rest // "") {
      $p =~ s/^\s+|\s+$//g; next if $p eq "";
      if ($p !~ /^(\d+(?:\.5|\.0)?)\s*=\s*(\S.*)$/ || $1 > 10) { print "error\tthe Examples $c part \"$p\" is not <score> = <path>, a score from 0 to 10\n"; next }
      my ($s, $path) = ($1 + 0, $2);
      $path =~ s{^\./}{};
      if ($path =~ m{^/} || $path =~ m{(?:^|/)\.\.(?:/|$)}) { print "error\tthe Examples $c path $path leaves the project\n"; next }
      print "$c\t$s\t$path\n";
    }'
}

# fm_climb_examples_check <wt> <rev> <climb>: print why and fail when an
# Examples path is not a file in commit <rev>.
fm_climb_examples_check() {
  local c s p
  while IFS=$'\t' read -r c s p; do
    [ -n "$c" ] || continue
    [ "$c" != error ] || { printf '%s\n' "$s"; return 1; }
    [ "$(git -C "$1" cat-file -t "$2:$p" 2>/dev/null)" = blob ] \
      || { printf 'its Examples %s file %s is not in the starting commit\n' "$c" "$p"; return 1; }
  done < <(_fm_climb_examples "$3")
  return 0
}

# fm_climb_examples_copy <state> <id> <dir> <climb>: copy each example from
# <dir>/start into <dir>/examples under its neutral name, write their
# fingerprints to <dir>/examples.lock, and keep its own as examples_lock.
fm_climb_examples_copy() {
  local state=$1 id=$2 dir=$3 climb=$4 c s p ext name sum
  rm -rf "${dir:?}/examples" "$dir/examples.lock"
  mkdir -p "$dir/examples" || return 1
  while IFS=$'\t' read -r c s p; do
    [ -n "$c" ] && [ "$c" != error ] || return 1
    ext=${p##*/}
    case "$ext" in *.*) ext=.${ext##*.} ;; *) ext= ;; esac
    name=$c-$s$ext
    cp "$dir/start/$p" "$dir/examples/$name" 2>/dev/null || return 1
  done < <(_fm_climb_examples "$climb")
  ( cd "$dir/examples" && for name in *; do [ -f "$name" ] && printf '%s  %s\n' "$(_fm_climb_sha "$name")" "$name"; done ) > "$dir/examples.lock" || return 1
  chmod a-w "$dir/examples"/* "$dir/examples.lock" 2>/dev/null
  sum=$(_fm_climb_sha "$dir/examples.lock") || return 1
  fm_session_runner_set "$state" "$id" "examples_lock=$sum"
}

# _fm_climb_examples_ok <state> <id> <dir>: succeed while the examples are as
# copied at the start; else print what changed and fail.
_fm_climb_examples_ok() {
  local want name sum
  want=$(fm_session_runner_get "$1" "$2" examples_lock)
  [ "$(_fm_climb_sha "$3/examples.lock" 2>/dev/null)" = "$want" ] && [ -n "$want" ] \
    || { printf "the judges' example list %s/examples.lock changed or is gone\n" "$3"; return 1; }
  while read -r sum name; do
    [ "$(_fm_climb_sha "$3/examples/$name" 2>/dev/null)" = "$sum" ] || { printf "the judges' example %s changed since the start\n" "$name"; return 1; }
  done < "$3/examples.lock"
  [ "$(find "$3/examples" -type f | wc -l | tr -d ' ')" = "$(wc -l < "$3/examples.lock" | tr -d ' ')" ] \
    || { printf "a file appeared in the judges' examples since the start\n"; return 1; }
}

# fm_climb_judge_prompt <spec-file> <climb> <views>: a judge's instructions on
# stdout, from the Judges lines only, for <views> pictures on each side.
# shellcheck disable=SC2016 # the backticks are markdown in the prompt.
fm_climb_judge_prompt() {
  local spec=$1 climb=$2 views=$3 name def c s p ext k list
  printf 'You are judging work for one job. Work read-only: do not edit, create or delete any file, and run no command.\n\n'
  printf 'What the work is: %s\n\n' "$(_fm_sr_kv "$climb" work)"
  printf 'Criteria. Score each one from 0 to 10 in half points against its examples, which are pictures in examples/ in your working folder. Each example has a fixed score; place the work between the two examples it sits between.\n\n'
  while read -r name def; do
    [ -n "$name" ] || continue
    printf -- '- %s: %s\n' "$name" "$def"
    list=
    while IFS=$'\t' read -r c s p; do
      [ "$c" = "$name" ] || continue
      ext=${p##*/}
      case "$ext" in *.*) ext=.${ext##*.} ;; *) ext= ;; esac
      list="${list:+$list; }examples/$c-$s$ext scores $s"
    done < <(_fm_climb_examples "$climb")
    [ -z "$list" ] || printf '  Examples: %s\n' "$list"
  done < <(_fm_sr_kv_all "$climb" criterion)
  list=
  for ((k = 1; k <= views; k++)); do list="${list:+$list, }view-$k"; done
  printf '\nItems to score: A and B are two versions of the same work, each shown as pictures in your working folder, in A/ and in B/ (%s in each); two pictures with the same name show the same view. Score both A and B on every criterion.\n\n' "$list"
  printf 'Fixed requirements (a gap caused by one is not a defect; list it under requirement_capped): %s\n\n' "$(_fm_sr_kv "$climb" requirements | grep . || printf 'none')"
  printf 'House rules (never ask for something they forbid): %s\n\n' "$(_fm_sr_kv "$climb" house_rules | grep . || printf 'none')"
  printf 'Answer with one JSON object and nothing else:\n\n'
  printf '{"scores": {"A": {"<criterion>": {"score": 7.5, "why": "<one sentence naming the detail>"}}, "B": {"<criterion>": {"score": 6, "why": "<one sentence>"}}}, "preference": "A", "margin": "clear", "requirement_capped": [{"criterion": "<criterion>", "requirement": "<which>"}], "findings": [{"criterion": "<criterion>", "item": "A", "sees": "<what you see>", "next": "<what would reach the next example'"'"'s score>"}]}\n\n'
  printf 'Scores are 0 to 10 in half points, one for every criterion on both A and B. preference is A, B, or tie: which of A and B is better overall. margin is clear or slight. Give at most eight findings, on the better of A and B.\n'
}

# _fm_climb_judge_answer <record> <criteria-json>: the judge's answer as one
# JSON line, or null when its session record holds none it can use: the last
# Claude result text, else the last Pi assistant message's text, read as JSON
# (a fenced block or the outermost braces), with a preference of A, B, or tie
# and a score from 0 to 10 for every criterion on both A and B.
_fm_climb_judge_answer() {
  [ -s "$1" ] || { printf 'null\n'; return 0; }
  jq -Rsc --argjson crit "$2" '
    [split("\n")[] | fromjson? | objects] as $ev
    | ([$ev[] | select(.type == "result" and (.result | type) == "string") | .result] | last) as $c
    | ([$ev[] | select(.type == "message_end" and .message.role == "assistant")
        | [(.message.content // [])[] | select(.type == "text") | .text] | join("")] | last) as $p
    | ($c // $p // "") as $t
    | (($t | fromjson?) // ($t | capture("(?s)(?<j>\\{.*\\})").j | fromjson?) // null) as $a
    | def ok($v): ($v | type) == "number" and $v >= 0 and $v <= 10;
      if ($a | type) == "object" and (["A", "B", "tie"] | index($a.preference)) != null
         and all($crit[]; . as $k | ok($a.scores.A[$k].score?) and ok($a.scores.B[$k].score?))
      then {preference: $a.preference, scores: ($a.scores | with_entries(select(.key == "A" or .key == "B"))),
            findings: (if ($a.findings | type) == "array" then $a.findings[:8] else [] end)}
      else null end' "$1" 2>/dev/null || printf 'null\n'
}

# fm_climb_verdict: {"criteria": [...], "runs": [{judge, order, answer}]} on
# stdin -> the verdict as one JSON line (THE VERDICT in the header):
# verdict (kept, undone, or void), why, prefs (each judge's new, old, or
# tie), orders (each judge's pick per order), values (per criterion: old,
# new, split), and fell (the criteria whose value fell).
# shellcheck disable=SC2016 # the dollar signs are jq variables.
fm_climb_verdict() {
  jq -c '
    def median: sort | length as $l | if $l == 0 then null
      elif $l % 2 == 1 then .[($l - 1) / 2] else (.[$l / 2 - 1] + .[$l / 2]) / 2 end;
    def mean: if length == 0 then null else add / length end;
    def side_of($order; $who): if ($order == "AB") == ($who == "old") then "A" else "B" end;
    def pick: .answer.preference as $p | if $p == "tie" then "tie" elif $p == side_of(.order; "new") then "new" else "old" end;
    def word: {new: "preferred the newer version in both orders", old: "preferred the older version in both orders",
      tie: "preferred neither in both orders"}[.];
    .criteria as $crit | .runs as $runs
    | ([$runs[] | select(.answer == null)] | first) as $silent
    | if ($runs | length) == 0 then {verdict: "void", why: "no judge ran"}
      elif $silent != null then {verdict: "void", why: "judge \($silent.judge | ltrimstr("j")) gave no answer in order \($silent.order)"}
      else
        ([$runs[].judge] | unique) as $judges
        | ($judges | map(. as $j | {key: $j, value: ([$runs[] | select(.judge == $j) | pick]
            | if length >= 2 and (unique | length) == 1 then .[0] else "tie" end)}) | from_entries) as $prefs
        | ($judges | map(. as $j | {key: $j, value: ([$runs[] | select(.judge == $j) | {key: .order, value: pick}] | from_entries)}) | from_entries) as $orders
        | def side($c; $who):
            ([$judges[] as $j | [$runs[] | select(.judge == $j) | .answer.scores[side_of(.order; $who)][$c].score] | mean]) as $pj
            | ([$runs[] | .answer.scores[side_of(.order; $who)][$c].score]) as $all
            | if ($pj | length) > 1 and (($pj | max) - ($pj | min)) >= 1.5 then {value: ($pj | min), split: true}
              else {value: ($all | median), split: false} end;
          ($crit | map(. as $c | {key: $c, value: {old: side($c; "old"), new: side($c; "new")}}) | from_entries) as $v
        | [$crit[] | select($v[.].new.value < $v[.].old.value)] as $fell
        | ($prefs | to_entries | all(.value == "new")) as $both
        | {verdict: (if $both and ($fell | length) == 0 then "kept" else "undone" end),
           why: ([($prefs | to_entries[] | "judge \(.key | ltrimstr("j")) \(.value | word)")]
                 + [$fell[] | "the \(.) score fell from \($v[.].old.value) to \($v[.].new.value)"] | join("; ")),
           prefs: $prefs, orders: $orders,
           values: ($v | map_values({old: .old.value, new: .new.value, split: (.old.split or .new.split)})), fell: $fell}
      end'
}

# _fm_climb_criteria <climb>: the criterion names as a JSON array.
_fm_climb_criteria() { _fm_sr_kv_all "$1" criterion | cut -d ' ' -f 1 | jq -Rsc 'split("\n") | map(select(. != ""))'; }

# fm_climb_judged_met <climb> <values-json>: succeed when every Target's
# criterion value in <values-json> ({"<criterion>": <value>}) meets it.
fm_climb_judged_met() {
  local name num dir v
  [ -n "$(_fm_sr_kv_all "$1" target)" ] || return 1
  while read -r name num dir; do
    [ -n "$name" ] || continue
    v=$(printf '%s' "$2" | jq -r --arg c "$name" '.[$c] // empty' 2>/dev/null)
    [ -n "$v" ] || return 1
    perl -MMath::BigFloat -e 'my $c = Math::BigFloat->new($ARGV[0])->bcmp($ARGV[1]); exit(defined $c && ($ARGV[2] eq "lower" ? $c <= 0 : $c >= 0) ? 0 : 1)' \
      -- "$v" "$num" "$dir" || return 1
  done < <(_fm_sr_kv_all "$1" target)
}

# _fm_climb_values_line <climb> <values-json> [failed]: the judged score line
# a builder and the report see: "<criterion> <value> of 10; ...", then each
# floor as passing unless named in <failed>.
_fm_climb_values_line() {
  local line f
  line=$(printf '%s' "$2" | jq -r 'to_entries | map("\(.key) \(.value) of 10") | join("; ")' 2>/dev/null)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case ",${3:-}," in *",$f,"*) line="$line; $f=fail" ;; *) line="$line; $f=pass" ;; esac
  done < <(_fm_sr_kv_all "$1" floor | cut -d ' ' -f 1)
  printf '%s\n' "$line"
}

# fm_climb_capture <state> <id> <wt> <rev> <visible|held-back> <out> <label> [patch]:
# capture a fresh copy of <rev>, with <patch> applied when given, into the
# folder <out> (CAPTURE in the header), and append it to the folder's results.
# Prints seconds= and, for a void capture, why=. Status 0 is a capture, 1 a
# void one, 2 a scorer lock that no longer holds (stop the climb).
fm_climb_capture() {
  local state=$1 id=$2 wt=$3 rev=$4 set=$5 out=$6 label=$7 patch=${8:-}
  local dir why tmp started secs rc=0 limit deadline hours n status=0 broken
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  if ! why=$(fm_climb_lock_ok "$state" "$id" "$dir"); then printf 'why=%s\n' "$why"; return 2; fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-copy.XXXXXX") || { printf 'why=no temporary folder for a clean copy\n'; return 1; }
  started=$(date +%s)
  deadline=$(_fm_climb_deadline "$state" "$id")
  hours=$(fm_session_runner_get "$state" "$id" limit_hours)
  mkdir -p "$tmp/copy" "$out"
  why=
  if ! limit=$(_fm_climb_bound "$FM_CLIMB_SCORE_LIMIT" "$(( deadline - started ))"); then
    why="the climb had no time left under its limit of $hours hours"
  elif ! _fm_climb_materialize "$wt" "$rev" "$tmp/copy" "$limit"; then
    why="commit $rev cannot be copied within the time left"
  elif [ -n "$patch" ] && ! ( cd "$tmp/copy" && GIT_CEILING_DIRECTORIES=$tmp git apply "$patch" ) >/dev/null 2>&1; then
    why="$(basename "$patch") does not apply to commit $rev"
  elif ! _fm_climb_fence "$tmp/fence" '' "$state" "${dir%/climbs/*}" local "$tmp/copy" "$out" -- "$dir/scorer"; then
    why='its sandbox cannot be made'
  elif ! _fm_climb_ports_take; then
    why='none of its own ports, 47100 to 47199, is free'
  elif ! _fm_climb_fenced_env "$tmp/fence" '' "$FM_CLIMB_PORTS"; then
    why='its sandbox cannot be made'
  elif ! limit=$(_fm_climb_bound "$FM_CLIMB_SCORE_LIMIT" "$(( deadline - $(date +%s) ))"); then
    why="the climb reached its limit of $hours hours before the capture could start"
  else
    ( cd "$dir" && fm_run_timed "$limit" "${FM_CLIMB_ENV[@]}" "$dir/scorer/capture" "$tmp/copy" "$set" "$out" \
        < /dev/null > "$tmp/fence/out" 2>&1 ) || rc=$?
    n=$(find "$out" -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' -o -iname '*.gif' \) | wc -l | tr -d ' ')
    if [ "$(date +%s)" -gt "$deadline" ] || { [ "$rc" = 124 ] && [ "$limit" -lt "$FM_CLIMB_SCORE_LIMIT" ]; }; then
      why="the climb reached its limit of $hours hours during the capture"
    elif [ "$rc" = 124 ]; then
      why="the capture took longer than its limit of $FM_CLIMB_SCORE_LIMIT seconds"
    elif [ "$rc" != 0 ]; then
      why="the capture command ended with exit status $rc"
    elif [ "$n" = 0 ]; then
      why='the capture wrote no picture (.png, .jpg, .jpeg, .webp, or .gif)'
    elif [ -n "$(find "$out" ! -type f ! -type d -print -quit)" ]; then
      why='the capture wrote something other than plain files'
    fi
  fi
  _fm_climb_ports_give
  secs=$(( $(date +%s) - started ))
  chmod -R u+w "$tmp" 2>/dev/null
  rm -rf "${tmp:?}"
  [ -z "$why" ] || status=1
  _fm_climb_results "$dir" "$(jq -nc --arg label "$label" --arg set "$set" --arg rev "$rev" --arg patch "${patch:+$(basename "$patch")}" \
    --argjson seconds "$secs" --arg why "$why" \
    '{kind: "capture", label: $label, set: $set, rev: $rev, patch: (if $patch == "" then null else $patch end), seconds: $seconds,
      reading: (if $why == "" then "ok" else "void" end), why: (if $why == "" then null else $why end)}')"
  if ! broken=$(fm_climb_lock_ok "$state" "$id" "$dir"); then printf 'why=%s\n' "$broken"; return 2; fi
  printf 'seconds=%s\nwhy=%s\n' "$secs" "$why"
  return "$status"
}

# _fm_climb_views <dir>: the pictures in a capture folder, sorted, one a line.
_fm_climb_views() {
  ( cd "$1" && find . -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' -o -iname '*.gif' \) | sed 's#^\./##' | LC_ALL=C sort )
}

# _fm_climb_look <look-dir> <dir> <a-dir> <b-dir>: fill a judge's folder with
# the examples and the two captures under neutral names (view-<n>.<ext>, in
# the order of their capture names). Fails when the two captures do not show
# the same views.
_fm_climb_look() {
  local look=$1 dir=$2 a=$3 b=$4 side src k v ext
  [ "$(_fm_climb_views "$a")" = "$(_fm_climb_views "$b")" ] || return 1
  mkdir -p "$look/examples" "$look/A" "$look/B" || return 1
  cp "$dir/examples"/* "$look/examples/" 2>/dev/null || return 1
  chmod u+w "$look/examples"/* 2>/dev/null
  for side in A B; do
    if [ "$side" = A ]; then src=$a; else src=$b; fi
    k=0
    while IFS= read -r v; do
      k=$((k + 1))
      ext=.$(printf '%s' "${v##*.}" | tr '[:upper:]' '[:lower:]')
      cp "$src/$v" "$look/$side/view-$k$ext" || return 1
    done < <(_fm_climb_views "$src")
  done
}

# _fm_climb_judge_bounds <state> <id>: "<seconds> <tokens>" one judge may run
# for: within the hours and tokens caps, keeping the reserve; or, after the
# climb is delivered (FM_CLIMB_DEADLINE set, a review round's fixes), its
# own climb-judge-seconds and ten model calls. Fails when nothing is left.
_fm_climb_judge_bounds() {
  local secs left
  if [ -n "${FM_CLIMB_DEADLINE:-}" ]; then
    printf '%s %s\n' "$FM_CLIMB_JUDGE_SECS" "$(( 10 * FM_CLIMB_CALL_TOKENS ))"
    return 0
  fi
  read -r secs left <<< "$(_fm_climb_left "$1" "$2" "$(date +%s)")"
  left=$(( left - $(_fm_climb_reserve) ))
  secs=$(_fm_climb_bound "$FM_CLIMB_JUDGE_SECS" "$secs") && [ "$left" -ge 0 ] || return 1
  printf '%s %s\n' "$secs" "$left"
}

# fm_climb_judge <state> <data> <meta> <id> <label> <old-dir> <new-dir>: each
# judge compares the two capture folders in both orders (AB: A is <old-dir>),
# one fenced read-only run each; every run is recorded in the folder's
# results and its tokens counted. Prints the verdict (fm_climb_verdict) as one
# JSON line, with judges ("<family> <model> <effort>" each). Status 0 is a
# verdict, 1 a void judging (why in the verdict), 2 a stop: the examples
# changed, a judge's tokens could not be read, or the caps left no room for
# a judge (why in the verdict).
fm_climb_judge() {
  local state=$1 data=$2 meta=$3 id=$4 label=$5 old=$6 new=$7
  local dir climb crit spec runs='[]' j order judge fam harness model effort look prompt record fence secs tokens rc usage answer started why='' stop='' views judges='[]'
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  spec=$dir/spec.md
  climb=$(fm_session_runner_climb "$spec")
  crit=$(_fm_climb_criteria "$climb")
  if ! why=$(_fm_climb_examples_ok "$state" "$id" "$dir"); then
    jq -nc --arg why "$why" '{verdict: "void", why: $why}'
    return 2
  fi
  views=$(_fm_climb_views "$new" | grep -c .)
  mkdir -p "$data/$id/climb"
  # One prompt for every run of this judging, leak-checked once.
  fm_climb_judge_prompt "$spec" "$climb" "$views" > "$data/$id/climb/$label-judges.prompt.md"
  if ! why=$(fm_climb_leak_check "$data/$id/climb/$label-judges.prompt.md" "$climb" prompt "$dir"); then
    why="the judges' instructions failed the leak check: $(printf '%s' "$why" | paste -sd ';' - | sed 's/;/; /g')"
  fi
  for j in 1 2; do
    judge=$(fm_session_runner_get "$state" "$id" "judge_$j")
    IFS='|' read -r fam harness model effort <<< "$judge"
    judges=$(printf '%s' "$judges" | jq -c --arg j "$fam $model${effort:+ $effort}" '. + [$j]')
    for order in AB BA; do
      answer=null
      [ -z "$why" ] && [ -z "$stop" ] || break 2
      look=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-look.XXXXXX") || { why='no temporary folder for a judge'; break 2; }
      prompt=$data/$id/climb/$label-judges.prompt.md
      record=$data/$id/climb/$label-j$j-$order.jsonl
      if [ "$order" = AB ]; then _fm_climb_look "$look" "$dir" "$old" "$new"; else _fm_climb_look "$look" "$dir" "$new" "$old"; fi || {
        rm -rf "${look:?}"; why="the two versions' captures do not show the same views"; break 2; }
      fence=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-fence.XXXXXX") || { rm -rf "${look:?}"; why='no temporary folder for a judge fence'; break 2; }
      # The project copy is hidden from a judge wherever it lives.
      if ! FM_CLIMB_FENCE_HIDE=$(fm_meta_get "$meta" worktree) \
        _fm_climb_worker_command "${FM_CLIMB_CONFIG_DIR:-}" "$harness" "$model" "$effort" "$prompt" judge "$fence" "$state" "$data" "$look"; then
        _fm_climb_fence_end "$fence"; rm -rf "${look:?}"
        runs=$(printf '%s' "$runs" | jq -c --arg j "j$j" --arg o "$order" '. + [{judge: $j, order: $o, answer: null}]')
        why="judge $j ($fam, $model) cannot run: $FM_CLIMB_WHY"
        break 2
      fi
      if ! read -r secs tokens <<< "$(_fm_climb_judge_bounds "$state" "$id")" || [ -z "${tokens:-}" ]; then
        _fm_climb_fence_end "$fence"; rm -rf "${look:?}"
        stop="$(fm_climb_budget "$state" "$id" "$(date +%s)") before its judges could finish"
        break 2
      fi
      started=$(date +%s)
      rc=0
      _fm_climb_run "$secs" "$tokens" "$record" "$FM_CLIMB_STDIN" "$look" "${FM_CLIMB_ARGV[@]}" || rc=$?
      _fm_climb_fence_end "$fence"
      chmod -R u+w "$look" 2>/dev/null
      rm -rf "${look:?}"
      usage=$(_fm_climb_usage "$record")
      answer=$(_fm_climb_judge_answer "$record" "$crit")
      [ "$rc" = 0 ] || answer=null
      _fm_climb_results "$dir" "$(jq -nc --arg label "$label" --argjson judge "$j" --arg order "$order" --arg family "$fam" \
        --arg harness "$harness" --arg model "$model" --arg effort "$effort" --argjson started "$started" \
        --argjson ended "$(date +%s)" --argjson exit "$rc" --argjson tokens "$usage" --argjson answer "$answer" \
        '{kind: "judge", label: $label, judge: $judge, order: $order, family: $family, harness: $harness, model: $model,
          effort: $effort, started: $started, ended: $ended, exit: $exit, tokens: $tokens,
          preference: ($answer.preference // null), scores: ($answer.scores // null)}')"
      fm_session_runner_set "$state" "$id" "climb_tokens=$(( $(fm_session_runner_get "$state" "$id" climb_tokens) + $(_fm_climb_spent "$usage") ))"
      runs=$(printf '%s' "$runs" | jq -c --arg j "j$j" --arg o "$order" --argjson a "$answer" '. + [{judge: $j, order: $o, answer: $a}]')
      if [ "$usage" = null ]; then
        stop="the tokens judge $j used cannot be read from its session record, so the climb cannot keep its token cap"
      elif [ "$rc" = 125 ]; then
        stop="judge $j was stopped to keep within the climb's limit of $(fm_session_runner_get "$state" "$id" limit_tokens) tokens"
      fi
    done
  done
  if [ -n "$stop" ]; then
    jq -nc --arg why "$stop" --argjson judges "$judges" '{verdict: "void", why: $why, judges: $judges}'
    return 2
  fi
  if [ -n "$why" ]; then
    jq -nc --arg why "$why" --argjson judges "$judges" '{verdict: "void", why: $why, judges: $judges}'
    return 1
  fi
  jq -nc --argjson crit "$crit" --argjson runs "$runs" '{criteria: $crit, runs: $runs}' | fm_climb_verdict \
    | jq -c --argjson judges "$judges" '. + {judges: $judges}'
  [ "$(printf '%s' "$runs" | jq '[.[] | select(.answer == null)] | length')" = 0 ] || return 1
}

# _fm_climb_capture_pair <state> <id> <wt> <set> <label> <root> <old-rev> <new-rev> [new-patch]:
# capture both versions into <root>/old and <root>/new. On failure sets
# FM_CLIMB_CAPTURE_WHY and returns fm_climb_capture's status.
_fm_climb_capture_pair() {
  local state=$1 id=$2 wt=$3 set=$4 label=$5 root=$6 old=$7 new=$8 patch=${9:-} out rc=0
  FM_CLIMB_CAPTURE_WHY=
  out=$(fm_climb_capture "$state" "$id" "$wt" "$old" "$set" "$root/old" "$label-old") || rc=$?
  if [ "$rc" = 0 ]; then
    out=$(fm_climb_capture "$state" "$id" "$wt" "$new" "$set" "$root/new" "$label-new" ${patch:+"$patch"}) || rc=$?
  fi
  [ "$rc" = 0 ] || FM_CLIMB_CAPTURE_WHY=$(_fm_sr_kv "$out" why)
  return "$rc"
}

# _fm_climb_judged_score <state> <data> <meta> <id> <wt> <best-rev> <tip> <r>:
# a judged round's scoring, called by fm_climb_round, whose locals it sets:
# outcome, why, score, line, failed, values, and verdict. Status 2 stops the
# climb, with why.
# shellcheck disable=SC2034 # outcome and score are fm_climb_round's.
_fm_climb_judged_score() {
  local state=$1 data=$2 meta=$3 id=$4 wt=$5 best_rev=$6 tip=$7 r=$8 out n=0 root lines first
  out=$(fm_climb_score "$state" "$id" "$wt" "$tip" visible "round-$r") || n=$?
  if [ "$n" = 2 ]; then why="the climb's scorer lock broke in round $r: $(_fm_sr_kv "$out" why)"; return 2; fi
  failed=$(_fm_sr_kv "$out" failed)
  if [ "$n" = 1 ]; then outcome=void why="the scoring was void: $(_fm_sr_kv "$out" why)"; return 0; fi
  if [ -n "$failed" ]; then outcome=undone why="the $(printf '%s' "$failed" | sed 's/,/, /g') floor failed"; return 0; fi
  root=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-pair.XXXXXX") || { outcome=void why='no temporary folder for its captures'; return 0; }
  n=0
  _fm_climb_capture_pair "$state" "$id" "$wt" visible "round-$r" "$root" "$best_rev" "$tip" || n=$?
  if [ "$n" = 2 ]; then rm -rf "${root:?}"; why="the climb's scorer lock broke in round $r: $FM_CLIMB_CAPTURE_WHY"; return 2; fi
  if [ "$n" = 1 ]; then rm -rf "${root:?}"; outcome=void why="the capture was void: $FM_CLIMB_CAPTURE_WHY"; return 0; fi
  n=0
  verdict=$(fm_climb_judge "$state" "$data" "$meta" "$id" "r$r" "$root/old" "$root/new") || n=$?
  chmod -R u+w "$root" 2>/dev/null
  rm -rf "${root:?}"
  why=$(printf '%s' "$verdict" | jq -r '.why // ""')
  if [ "$n" = 2 ]; then return 2; fi
  if [ "$n" = 1 ]; then outcome=void why="the judging was void: $why"; return 0; fi
  outcome=$(printf '%s' "$verdict" | jq -r '.verdict')
  lines=$(fm_session_runner_climb "$(fm_session_runner_get "$state" "$id" climb_dir)/spec.md")
  values=$(printf '%s' "$verdict" | jq -c '.values | map_values(.new)')
  line=$(_fm_climb_values_line "$lines" "$values")
  first=$(_fm_sr_kv_all "$lines" target | head -n 1 | cut -d ' ' -f 1)
  score=$(printf '%s' "$values" | jq -r --arg c "$first" '.[$c] // empty')
}

# _fm_climb_prefs <verdict>: each judge's preference, "new", "old", or
# "tie", in judge order, space-separated.
_fm_climb_prefs() { printf '%s' "$1" | jq -r '[.prefs // {} | to_entries[] | .value] | join(" ")'; }

# fm_climb_judged_dryrun <state> <data> <meta> <id>: a judged climb's dry run
# (DRY RUN in the header). Prints dryrun-passed, dryrun-retry, dryrun-failed,
# dryrun-slow, or stopped.
fm_climb_judged_dryrun() {
  local state=$1 data=$2 meta=$3 id=$4
  local dir wt rev climb names f k reasons=() details=() slow=0 secs='' root out n verdict prefs values first why
  local name set patch what
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  wt=$(fm_meta_get "$meta" worktree)
  rev=$(fm_session_runner_get "$state" "$id" start_rev)
  k=$(fm_session_runner_get "$state" "$id" scorer_runs)
  climb=$(fm_session_runner_climb "$dir/spec.md")
  names=$(_fm_sr_kv_all "$climb" floor | cut -d ' ' -f 1)
  for f in score capture $([ "$(_fm_sr_kv "$climb" screen)" != yes ] || printf serve); do
    [ -f "$dir/scorer/$f" ] && [ ! -L "$dir/scorer/$f" ] && [ -x "$dir/scorer/$f" ] \
      || reasons+=("scorer/$f is missing, not executable, or not a plain file")
  done
  while IFS= read -r f; do
    reasons+=("$f is not a plain file or folder, so the lock could not hold it")
  done < <(cd "$dir" 2>/dev/null && find scorer ! -type f ! -type d -print 2>/dev/null)
  [ -f "$dir/scorer/worse.patch" ] || reasons+=("scorer/worse.patch is missing")
  for f in $names; do
    [ -f "$dir/scorer/broken-$f.patch" ] || reasons+=("scorer/broken-$f.patch is missing")
  done
  if [ "${#reasons[@]}" -gt 0 ] && [ "$(fm_session_runner_get "$state" "$id" scorer_exit)" != 0 ]; then
    reasons+=("the scorer worker ended with exit status $(fm_session_runner_get "$state" "$id" scorer_exit)")
  fi
  if [ "${#reasons[@]}" -eq 0 ]; then
    if _fm_climb_dry dry-start visible; then
      secs=$(_fm_sr_kv "$FM_CLIMB_OUT" seconds)
      _fm_climb_dry_slow && return 0
      _fm_climb_dry_floors 'the starting version fails the %s floor'
    else
      reasons+=("checking the starting version's floors: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
    fi
    if _fm_climb_dry dry-start held-back; then
      _fm_climb_dry_floors 'the starting version fails the %s floor on the held-back cases'
    else
      reasons+=("checking the starting version's floors on the held-back cases: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
    fi
    for f in $names; do
      if ! _fm_climb_dry "dry-broken-$f" visible "$dir/scorer/broken-$f.patch"; then
        reasons+=("checking the broken-$f copy: $(_fm_sr_kv "$FM_CLIMB_OUT" why)")
      else
        case ",$(_fm_sr_kv "$FM_CLIMB_OUT" failed)," in
          *",$f,"*) ;;
          *) reasons+=("broken-$f.patch did not make the $f floor fail") ;;
        esac
      fi
    done
    root=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-pair.XXXXXX") || return 1
    for f in "start-1 visible" "start-2 visible" "worse visible $dir/scorer/worse.patch" "held-back held-back"; do
      read -r name set patch <<< "$f"
      case "$name" in
        start-1 | held-back) what='the starting version' ;;
        start-2) what='the starting version a second time' ;;
        *) what='the known-worse copy' ;;
      esac
      n=0
      out=$(fm_climb_capture "$state" "$id" "$wt" "$rev" "$set" "$root/$name" "dry-capture-$name" ${patch:+"$patch"}) || n=$?
      if [ "$n" = 2 ]; then
        rm -rf "${root:?}"
        _fm_climb_stop "$state" "$data" "$meta" "$id" "the climb's scorer lock broke in its dry run: $(_fm_sr_kv "$out" why)"
        printf 'stopped\n'
        return 0
      fi
      if [ "$n" = 1 ]; then
        reasons+=("capturing $what on the $set cases: $(_fm_sr_kv "$out" why)")
      elif [ "$set" = visible ] && [ "$(_fm_sr_kv "$out" seconds)" -gt "$slow" ]; then
        slow=$(_fm_sr_kv "$out" seconds)
      fi
    done
    [ -z "$secs" ] || ! _fm_climb_dry_slow || { rm -rf "${root:?}"; return 0; }
    if [ "${#reasons[@]}" -eq 0 ]; then
      n=0
      verdict=$(fm_climb_judge "$state" "$data" "$meta" "$id" dry-same "$root/start-1" "$root/start-2") || n=$?
      if [ "$n" = 2 ]; then
        rm -rf "${root:?}"
        _fm_climb_stop "$state" "$data" "$meta" "$id" "the climb's dry run stopped: $(printf '%s' "$verdict" | jq -r .why)"
        printf 'stopped\n'
        return 0
      fi
      prefs=$(_fm_climb_prefs "$verdict")
      if [ "$n" = 1 ]; then
        reasons+=("judging two captures of the starting version was void: $(printf '%s' "$verdict" | jq -r .why)")
      elif [ "$prefs" = 'new new' ] || [ "$prefs" = 'old old' ]; then
        reasons+=("both judges preferred one of two identical captures of the starting version in both orders, so their judging is too noisy to keep a change on")
      fi
      n=0
      verdict=$(fm_climb_judge "$state" "$data" "$meta" "$id" dry-worse "$root/start-1" "$root/worse") || n=$?
      if [ "$n" = 2 ]; then
        rm -rf "${root:?}"
        _fm_climb_stop "$state" "$data" "$meta" "$id" "the climb's dry run stopped: $(printf '%s' "$verdict" | jq -r .why)"
        printf 'stopped\n'
        return 0
      fi
      prefs=$(_fm_climb_prefs "$verdict")
      if [ "$n" = 1 ]; then
        reasons+=("judging the starting version against the known-worse copy was void: $(printf '%s' "$verdict" | jq -r .why)")
      elif [ "$prefs" != 'old old' ]; then
        reasons+=("the judges did not both prefer the starting version over the known-worse copy (worse.patch) in both orders: $(printf '%s' "$verdict" | jq -r .why)")
      else
        values=$(printf '%s' "$verdict" | jq -c '.values | map_values(.old)')
        ! fm_climb_judged_met "$climb" "$values" \
          || reasons+=("the starting version already meets its target, judged $(_fm_climb_values_line "$climb" "$values")")
      fi
    fi
    chmod -R u+w "$root" 2>/dev/null
    rm -rf "${root:?}"
  fi
  if [ "${#reasons[@]}" -gt 0 ]; then
    printf '%s\n' "${reasons[@]}" > "$dir/dryrun-$k.why"
    [ "${#details[@]}" = 0 ] || printf '%s\n' "${details[@]}" > "$dir/dryrun-$k.detail"
    why=$(printf '%s; ' "${reasons[@]}")
    why=${why%; }
    _fm_climb_results "$dir" "$(printf '%s\n' "${reasons[@]}" | jq -Rsc --argjson run "$k" '{kind: "dryrun", run: $run, passed: false, why: (split("\n") | map(select(. != "")))}')"
    if [ "$k" -lt 2 ]; then
      rm -rf "${dir:?}/scorer.failed-$k"
      mv "$dir/scorer" "$dir/scorer.failed-$k"
      fm_session_runner_set "$state" "$id" phase=climb-scorer
      printf 'dryrun-retry\n'
      return 0
    fi
    first=$(paste -sd ';' "$dir/dryrun-$((k - 1)).why" 2>/dev/null | sed 's/;/; /g')
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer failed its dry run twice: first ${first:-for reasons not kept}; then $why"
    printf 'dryrun-failed\n'
    return 0
  fi
  if ! fm_climb_lock "$state" "$id" "$dir"; then
    _fm_sr_stop "$state" "$data" "$id" "the climb's scorer passed its dry run but cannot be locked in $dir"
    printf 'dryrun-failed\n'
    return 0
  fi
  first=$(_fm_sr_kv_all "$climb" target | head -n 1 | cut -d ' ' -f 1)
  _fm_climb_results "$dir" "$(jq -nc --argjson run "$k" --argjson values "$values" --argjson seconds "$slow" \
    '{kind: "dryrun", run: $run, passed: true, start_values: $values, seconds: $seconds}')"
  fm_session_runner_set "$state" "$id" phase=climb-round "start_values=$values" "best_values=$values" \
    "start_score=$(printf '%s' "$values" | jq -r --arg c "$first" '.[$c]')" noise=0 "score_secs=$slow" \
    "best=$(printf '%s' "$values" | jq -r --arg c "$first" '.[$c]')" "best_rev=$rev" \
    "best_line=$(_fm_climb_values_line "$climb" "$values")" rounds=0 flat=0 void=0
  printf 'dryrun-passed\n'
}

# fm_climb_judged_heldback <state> <data> <meta> <id> <now>: the best version
# on the held-back cases: every floor passing and both judges preferring it
# over the start in both orders delivers it; anything else stops the climb.
fm_climb_judged_heldback() {
  local state=$1 data=$2 meta=$3 id=$4 now=$5 wt rev start out rc=0 failed root verdict why
  wt=$(fm_meta_get "$meta" worktree)
  rev=$(fm_session_runner_get "$state" "$id" best_rev)
  start=$(fm_session_runner_get "$state" "$id" start_rev)
  if ! why=$(_fm_climb_at_best "$state" "$meta" "$id"); then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "it reached its target, but $why, so the held-back cases cannot vouch for what would be delivered"
    printf 'stopped\n'
    return 0
  fi
  out=$(fm_climb_score "$state" "$id" "$wt" "$rev" held-back heldback) || rc=$?
  failed=$(_fm_sr_kv "$out" failed)
  if [ "$rc" = 2 ]; then why="the climb's scorer lock broke while checking the held-back cases: $(_fm_sr_kv "$out" why)"
  elif [ "$rc" = 1 ]; then why="it reached its target, but checking the held-back cases was void: $(_fm_sr_kv "$out" why)"
  elif [ -n "$failed" ]; then why="it reached its target, but on the held-back cases the $(printf '%s' "$failed" | sed 's/,/, /g') floor failed"
  fi
  if [ -z "$why" ]; then
    root=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-pair.XXXXXX") || return 1
    rc=0
    _fm_climb_capture_pair "$state" "$id" "$wt" held-back heldback "$root" "$start" "$rev" || rc=$?
    if [ "$rc" = 2 ]; then why="the climb's scorer lock broke while capturing the held-back cases: $FM_CLIMB_CAPTURE_WHY"
    elif [ "$rc" = 1 ]; then why="it reached its target, but capturing the held-back cases was void: $FM_CLIMB_CAPTURE_WHY"
    else
      rc=0
      verdict=$(fm_climb_judge "$state" "$data" "$meta" "$id" heldback "$root/old" "$root/new") || rc=$?
      fm_session_runner_set "$state" "$id" "hb_verdict=$verdict"
      if [ "$rc" != 0 ]; then why="it reached its target, but judging the held-back captures was void: $(printf '%s' "$verdict" | jq -r .why)"
      elif [ "$(_fm_climb_prefs "$verdict")" != 'new new' ]; then
        why="it reached its target, but the judges did not both prefer it over the start on the held-back captures in both orders ($(printf '%s' "$verdict" | jq -r .why)), so the builder fitted the visible cases"
      else
        fm_session_runner_set "$state" "$id" "hb_final=preferred by both judges in both orders"
      fi
    fi
    chmod -R u+w "$root" 2>/dev/null
    rm -rf "${root:?}"
  fi
  if [ -z "$why" ] && ! why=$(_fm_climb_at_best "$state" "$meta" "$id"); then
    why="its held-back cases improved, but then $why, so what would be delivered is not what they scored"
  fi
  if [ -n "$why" ]; then
    _fm_climb_stop "$state" "$data" "$meta" "$id" "$why"
    printf 'stopped\n'
    return 0
  fi
  fm_climb_deliver "$state" "$data" "$meta" "$id" "$now"
}

# _fm_climb_judged_rescore <state> <data> <meta> <id> <tip>: a review round's
# fixes in a judged climb (ROUNDS, HELD BACK, REVIEW FIXES in the header).
# Prints why they cannot be delivered, or nothing.
_fm_climb_judged_rescore() {
  local state=$1 data=$2 meta=$3 id=$4 tip=$5 wt set out rc failed root verdict deliver start round
  wt=$(fm_meta_get "$meta" worktree)
  deliver=$(fm_session_runner_get "$state" "$id" deliver_rev)
  start=$(fm_session_runner_get "$state" "$id" start_rev)
  round=$(fm_session_runner_get "$state" "$id" round)
  for set in visible held-back; do
    rc=0
    out=$(fm_climb_score "$state" "$id" "$wt" "$tip" "$set" "review-$round-$set") || rc=$?
    failed=$(_fm_sr_kv "$out" failed)
    if [ "$rc" = 2 ]; then printf "the climb's scorer lock broke: %s\n" "$(_fm_sr_kv "$out" why)"; return 0
    elif [ "$rc" != 0 ]; then printf 'checking them on the %s cases was void: %s\n' "$set" "$(_fm_sr_kv "$out" why)"; return 0
    elif [ -n "$failed" ]; then printf 'on the %s cases the %s floor failed\n' "$set" "$(printf '%s' "$failed" | sed 's/,/, /g')"; return 0
    fi
  done
  for set in visible held-back; do
    root=$(mktemp -d "${TMPDIR:-/tmp}/fm-climb-pair.XXXXXX") || return 1
    rc=0
    if [ "$set" = visible ]; then
      _fm_climb_capture_pair "$state" "$id" "$wt" visible "review-$round" "$root" "$deliver" "$tip" || rc=$?
    else
      _fm_climb_capture_pair "$state" "$id" "$wt" held-back "review-$round-hb" "$root" "$start" "$tip" || rc=$?
    fi
    if [ "$rc" != 0 ]; then
      rm -rf "${root:?}"
      printf 'capturing them on the %s cases was void: %s\n' "$set" "$FM_CLIMB_CAPTURE_WHY"
      return 0
    fi
    rc=0
    verdict=$(fm_climb_judge "$state" "$data" "$meta" "$id" "review-$round-$set" "$root/old" "$root/new") || rc=$?
    chmod -R u+w "$root" 2>/dev/null
    rm -rf "${root:?}"
    if [ "$rc" != 0 ]; then printf 'judging them on the %s cases was void: %s\n' "$set" "$(printf '%s' "$verdict" | jq -r .why)"; return 0; fi
    if [ "$set" = visible ] && [ "$(_fm_climb_prefs "$verdict")" = 'old old' ]; then
      printf 'both judges preferred the delivered version over them in both orders\n'
      return 0
    elif [ "$set" = held-back ] && [ "$(_fm_climb_prefs "$verdict")" != 'new new' ]; then
      printf 'the judges no longer both prefer them over the start on the held-back captures in both orders (%s)\n' "$(printf '%s' "$verdict" | jq -r .why)"
      return 0
    fi
  done
  fm_session_runner_set "$state" "$id" "hb_final=preferred by both judges in both orders"
}

# _fm_climb_port_free <port>: succeed when nothing answers on 127.0.0.1:<port>.
# A plain blocking connect: this machine refuses a closed port at once, where
# IO::Socket::INET's timed connect can report a closed one as open.
_fm_climb_port_free() {
  ! perl -MSocket -e 'socket(my $s, PF_INET, SOCK_STREAM, 0) or exit 0;
    exit(connect($s, sockaddr_in($ARGV[0], inet_aton("127.0.0.1"))) ? 0 : 1)' "$1" 2>/dev/null
}

# _fm_climb_workshop_call <args>...: run the home's board command; prints its
# output, or why it failed.
_fm_climb_workshop_call() {
  local err out rc=0
  err=$(mktemp "${TMPDIR:-/tmp}/fm-climb-board.XXXXXX") || { printf 'no temporary file for the board command\n'; return 1; }
  out=$(fm_run_timed 60 "$FM_CLIMB_BOARD" "$@" < /dev/null 2> "$err") || rc=$?
  if [ "$rc" != 0 ]; then
    out=$(grep . "$err" | tail -n 1 | tr -d '\r' | cut -c 1-200)
    out="the board command's $1 failed (exit status $rc)${out:+: $out}"
  fi
  rm -f "$err"
  printf '%s\n' "$out"
  return "$rc"
}

# _fm_climb_workshop_set <state> <id> <app> <branch> <port>: put the running
# preview in the Workshop (IN THE WORKSHOP in the header) and keep its
# preview_session and preview_branch. Prints why and fails when it cannot.
_fm_climb_workshop_set() {
  local state=$1 id=$2 app=$3 branch=$4 port=$5 out slug other
  [ -n "${FM_CLIMB_BOARD:-}" ] || { printf 'this home names no board command (climb-board)\n'; return 1; }
  [ -n "$app" ] || { printf 'the Screen line names no app\n'; return 1; }
  out=$(_fm_climb_workshop_call list --json) || { printf '%s\n' "$out"; return 1; }
  slug=$(printf '%s' "$out" | jq -er --arg app "$app" \
    '[.[] | select(.kind == "workshop" and .screen == $app and (.archived | not)) | .slug] | join(" ")' 2>/dev/null) \
    || { printf "the board command's list of boards cannot be read\n"; return 1; }
  case "$slug" in
    '') printf "no Workshop session is open on %s; the captain's first note there opens one\n" "$app"; return 1 ;;
    *' '*) printf 'more than one Workshop session is open on %s (%s)\n' "$app" "$slug"; return 1 ;;
  esac
  out=$(_fm_climb_workshop_call show "$slug" --json) || { printf '%s\n' "$out"; return 1; }
  other=$(printf '%s' "$out" | jq -er '.session | if .port == null then "" else .branch end' 2>/dev/null) \
    || { printf "the board command's reading of the session %s cannot be read\n" "$slug"; return 1; }
  if [ -n "$other" ] && [ "$other" != "$branch" ]; then
    printf 'its Workshop session %s already shows a preview of %s\n' "$slug" "$other"
    return 1
  fi
  # Kept first, so that a call that worked but timed out is still cleared.
  fm_session_runner_set "$state" "$id" "preview_session=$slug" "preview_branch=$branch" workshop_clear_error=
  out=$(_fm_climb_workshop_call preview "$slug" --branch "$branch" --port "$port") || { printf '%s\n' "$out"; return 1; }
}

# _fm_climb_workshop_clear <state> <id>: take the climb's preview off its
# Workshop session, unless another branch's is there by now. When it cannot,
# preview_session stays for the next pass and firstmate is told once.
_fm_climb_workshop_clear() {
  local state=$1 id=$2 slug out other
  slug=$(fm_session_runner_get "$state" "$id" preview_session)
  [ -n "$slug" ] || return 0
  if [ -z "${FM_CLIMB_BOARD:-}" ]; then
    out='this home names no board command (climb-board)'
  elif out=$(_fm_climb_workshop_call show "$slug" --json); then
    if ! other=$(printf '%s' "$out" | jq -er '.session | if .port == null then "" else .branch end' 2>/dev/null); then
      out="the board command's reading of the session cannot be read"
    elif [ "$other" != "$(fm_session_runner_get "$state" "$id" preview_branch)" ] \
      || out=$(_fm_climb_workshop_call preview "$slug" --clear); then
      fm_session_runner_set "$state" "$id" preview_session= workshop_clear_error=
      return 0
    fi
  fi
  if [ -z "$(fm_session_runner_get "$state" "$id" workshop_clear_error)" ]; then
    fm_wake_append check "session-runner:$id:climb-workshop-clear" \
      "check: session-runner $id: its climb's preview could not be taken off the Workshop session $slug, which may show a copy that no longer runs ($out); each pass tries again, or clear it with the board command: preview $slug --clear" \
      2>/dev/null || true
  fi
  fm_session_runner_set "$state" "$id" "workshop_clear_error=$out"
  return 1
}

# _fm_climb_preview_stop <state> <id>: stop the climb's running preview, if
# any, and take it off the Workshop.
_fm_climb_preview_stop() {
  local pid
  _fm_climb_workshop_clear "$1" "$2" || true
  pid=$(fm_session_runner_get "$1" "$2" preview_pid)
  [ -z "$pid" ] || kill -TERM -- "-$pid" 2>/dev/null || true
  [ -z "$pid" ] || fm_session_runner_set "$1" "$2" preview_pid= preview_stopped=1
}

# _fm_climb_preview <state> <data> <meta> <id>: leave the best version
# running from scorer/serve on the first free port from 5100 to 5199, fenced
# like a capture, in data/<id>/climb/preview/; record preview_port and
# preview_pid (its process group). Prints why and fails when it cannot.
_fm_climb_preview() {
  local state=$1 data=$2 meta=$3 id=$4 dir rev root port p pid k fence why
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  rev=$(fm_session_runner_get "$state" "$id" best_rev)
  _fm_climb_preview_stop "$state" "$id"
  why=$(fm_climb_lock_ok "$state" "$id" "$dir") || { printf '%s\n' "$why"; return 1; }
  [ -x "$dir/scorer/serve" ] || { printf 'the scorer has no serve command\n'; return 1; }
  root=$data/$id/climb/preview
  chmod -R u+w "$root" 2>/dev/null
  rm -rf "${root:?}"
  mkdir -p "$root/copy" || { printf 'its folder %s cannot be made\n' "$root"; return 1; }
  root=$(cd "$root" && pwd -P)
  _fm_climb_materialize "$(fm_meta_get "$meta" worktree)" "$rev" "$root/copy" || { printf 'commit %s cannot be copied\n' "$rev"; return 1; }
  port=
  for ((p = 5100; p <= 5199; p++)); do _fm_climb_port_free "$p" && { port=$p; break; }; done
  [ -n "$port" ] || { printf 'no port from 5100 to 5199 is free\n'; return 1; }
  fence=$root/fence
  if ! _fm_climb_fence "$fence" '' "$state" "${dir%/climbs/*}" local "$root/copy" -- "$dir/scorer" || ! _fm_climb_ports_take; then
    printf 'its sandbox cannot be made, or none of its own ports, 47100 to 47199, is free\n'
    return 1
  fi
  if ! _fm_climb_fenced_env "$fence" '' "$FM_CLIMB_PORTS"; then
    _fm_climb_ports_give
    printf 'its sandbox cannot be made\n'
    return 1
  fi
  # Its own process group, outliving this step.
  ( cd "$dir" && exec perl -e 'setpgrp(0, 0); exec @ARGV or exit 127' "${FM_CLIMB_ENV[@]}" "$dir/scorer/serve" "$root/copy" "$port" \
      < /dev/null > "$root/serve.log" 2>&1 ) &
  pid=$!
  for ((k = 0; k < FM_CLIMB_SERVE_SECS * 2; k++)); do
    kill -0 "$pid" 2>/dev/null || break
    _fm_climb_port_free "$port" || {
      _fm_climb_ports_give
      fm_session_runner_set "$state" "$id" "preview_port=$port" "preview_pid=$pid" "preview_rev=$rev" preview_error=
      return 0
    }
    sleep 0.5
  done
  _fm_climb_ports_give
  kill -TERM -- "-$pid" 2>/dev/null
  printf 'scorer/serve did not answer on port %s within %s seconds\n' "$port" "$FM_CLIMB_SERVE_SECS"
  return 1
}

# _fm_climb_look_note <state> <id>: what the look card and the board page say
# of the running preview, and whether the Workshop shows it.
_fm_climb_look_note() {
  local state=$1 id=$2 app port place start end
  app=$(fm_session_runner_get "$state" "$id" look_app)
  port=$(fm_session_runner_get "$state" "$id" preview_port)
  if [ "$(fm_session_runner_get "$state" "$id" look_how)" = deliver ]; then
    start='The climb reached its target, and both judges preferred its best version on the held-back screens.'
    end='its pull request merges only after your look.'
  else
    start="The climb stopped short: $(fm_session_runner_get "$state" "$id" look_why). This is its best version."
    end='nothing merges unless you say so.'
  fi
  if [ "$(fm_session_runner_get "$state" "$id" look_shown)" = 1 ]; then
    place="Open $app in the Workshop to look at it; $end"
  else
    place="The Workshop does not show it: $(fm_session_runner_get "$state" "$id" workshop_error). What you would see in $app there is the usual copy, so wait until this says it is shown; $end"
  fi
  printf "%s It runs on port %s of the Bridge's host. %s\n" "$start" "$port" "$place"
}

# _fm_climb_show <state> <data> <meta> <id> <deliver|stopped> [why]: the
# screen ending (header): start the preview, put it in the Workshop, and ask
# for the captain's look on the climb board's card. Prints one sentence for
# firstmate's notification.
_fm_climb_show() {
  local state=$1 data=$2 meta=$3 id=$4 how=$5 why=${6:-} dir climb key app err port branch asked shown=1
  dir=$(fm_session_runner_get "$state" "$id" climb_dir)
  climb=$(fm_session_runner_climb "$dir/spec.md")
  key=$(_fm_sr_kv "$climb" screen_app)
  app=${key:-the app}
  branch=$(fm_meta_get "$meta" branch)
  if ! err=$(_fm_climb_preview "$state" "$data" "$meta" "$id"); then
    fm_session_runner_set "$state" "$id" "preview_error=$err"
    printf "its best version could not be left running for the captain's look (%s), so start it on a port from 5100 to 5199 by hand and put it in the Workshop before asking him to open %s there\n" "$err" "$app"
    [ "$how" != deliver ] || fm_session_runner_set "$state" "$id" look=asked look_card= look_how=deliver look_shown=0 \
      "look_reopen=$(fm_session_runner_get "$state" "$id" look_asked_before)" \
      "look_note=$app: its preview could not start ($err), so the Workshop shows the usual copy and there is nothing to look at yet"
    return 0
  fi
  port=$(fm_session_runner_get "$state" "$id" preview_port)
  err=$(_fm_climb_workshop_set "$state" "$id" "$key" "$branch" "$port") || shown=0
  fm_session_runner_set "$state" "$id" "look_how=$how" "look_why=${why%%; *}" "look_app=$app" "look_key=$key" \
    "look_shown=$shown" "workshop_error=$err" "look_reopen=$(fm_session_runner_get "$state" "$id" look_asked_before)"
  fm_session_runner_set "$state" "$id" "look_note=$(_fm_climb_look_note "$state" "$id")" look_card= look=asked
  if [ -n "${FM_CLIMB_BOARD:-}" ] && [ -n "${FM_CLIMB_BOARD_AS:-}" ]; then
    asked="asked on the climb board's card workshop-look (open $app in the Workshop)"
  else
    asked="the climb board is not published, so ask him on a card to open $app in the Workshop"
  fi
  if [ "$shown" = 0 ]; then
    [ -z "${FM_CLIMB_BOARD:-}" ] || [ -z "${FM_CLIMB_BOARD_AS:-}" ] || asked="the climb board's card workshop-look says so"
    printf "its best version runs on 127.0.0.1:%s for the captain's look, but the Workshop still shows the usual copy of %s, not the climb's (%s), so do not send him there yet; each pass tries again and you are told when it is shown; %s" \
      "$port" "$app" "$err" "$asked"
  elif [ "$asked" = "${asked#asked}" ]; then
    printf "its best version runs on 127.0.0.1:%s for the captain's look; %s" "$port" "$asked"
  else
    printf "its best version runs on 127.0.0.1:%s for the captain's look, %s" "$port" "$asked"
  fi
  [ "$how" = deliver ] || printf '; once he has looked, run bin/fm-session-runner.sh looked %s, which takes it down' "$id"
  printf '\n'
}

# fm_climb_look_pass <config> <state> <data> <id>: a pass's look at the
# preview (IN THE WORKSHOP in the header): put one the Workshop does not show
# yet in it, and take down one whose look is over. Prints nothing.
fm_climb_look_pass() {
  local config=$1 state=$2 data=$3 id=$4 look outcome how err dir
  look=$(fm_session_runner_get "$state" "$id" look)
  [ -n "$look" ] || return 0
  outcome=$(fm_session_runner_get "$state" "$id" outcome)
  how=$(fm_session_runner_get "$state" "$id" look_how)
  if [ "$outcome" = finished ] || { [ "$outcome" = stopped ] && { [ "$look" != asked ] || [ "$how" = deliver ]; }; }; then
    [ "$look" != asked ] || [ "$(fm_session_runner_get "$state" "$id" look_shown)" != over ] || look=over
    [ -n "$(fm_session_runner_get "$state" "$id" preview_pid)$(fm_session_runner_get "$state" "$id" preview_session)" ] || [ "$look" = asked ] || return 0
    fm_climb_config "$config"
    _fm_climb_preview_stop "$state" "$id"
    if [ "$look" = asked ]; then
      # Still asked, so nothing finishes it as looked at; only no longer shown.
      dir=$(fm_session_runner_get "$state" "$id" climb_dir)
      [ "$(fm_session_runner_get "$state" "$id" look_card)" != asked ] || [ -z "${FM_CLIMB_BOARD:-}" ] \
        || _fm_climb_workshop_call withdraw "$(_fm_climb_board_slug "$dir")" workshop-look >/dev/null || true
      fm_session_runner_set "$state" "$id" look_shown=over look_card=withdrawn
      fm_climb_board "$state" "$data" "$id"
    fi
  elif [ "$look" = asked ] && [ "$(fm_session_runner_get "$state" "$id" look_shown)" = 0 ] \
    && [ -n "$(fm_session_runner_get "$state" "$id" preview_pid)" ]; then
    fm_climb_config "$config"
    if ! err=$(_fm_climb_workshop_set "$state" "$id" "$(fm_session_runner_get "$state" "$id" look_key)" \
      "$(fm_meta_get "$state/$id.meta" branch)" "$(fm_session_runner_get "$state" "$id" preview_port)"); then
      # A new reason reaches the card too.
      [ "$err" != "$(fm_session_runner_get "$state" "$id" workshop_error)" ] || return 0
      fm_session_runner_set "$state" "$id" "workshop_error=$err"
    else
      fm_session_runner_set "$state" "$id" look_shown=1 workshop_error=
      fm_wake_append check "session-runner:$id:climb-workshop" \
        "check: session-runner $id: the Workshop now shows its climb's best version in $(fm_session_runner_get "$state" "$id" look_app), so the captain can look at it there" \
        2>/dev/null || true
    fi
    fm_session_runner_set "$state" "$id" look_reopen= look_card= "look_note=$(_fm_climb_look_note "$state" "$id")"
    fm_climb_board "$state" "$data" "$id"
  fi
}

# _fm_climb_look_card <state> <data> <id> <slug>: once the board page places
# it, ask the captain the workshop-look card through the board command.
_fm_climb_look_card() {
  local state=$1 data=$2 id=$3 slug=$4 how shown card err rc=0 out reopen=()
  [ "$(fm_session_runner_get "$state" "$id" look)" = asked ] && [ -z "$(fm_session_runner_get "$state" "$id" look_card)" ] || return 0
  how=$(fm_session_runner_get "$state" "$id" look_how)
  shown=$(fm_session_runner_get "$state" "$id" look_shown)
  # A look wanted again reopens an answered card; an update to it never does.
  [ "$(fm_session_runner_get "$state" "$id" look_reopen)" != 1 ] || reopen=(--reopen)
  card=$(mktemp "${TMPDIR:-/tmp}/fm-climb-card.XXXXXX") || return 0
  if [ "$how" = deliver ]; then
    jq -n --arg shown "$shown" --arg note "$(fm_session_runner_get "$state" "$id" look_note)" --arg fields "$(fm_climb_fields "$state" "$id")" '{
      question: (if $shown == "0" then "Merge the climb'"'"'s pull request? The Workshop does not show its best version yet, so wait to look." else "Look at the climb'"'"'s best version in the Workshop, then merge its pull request?" end),
      context: $note, evidence: ($fields | split("\n") | map(select(startswith("- ")) | .[2:])),
      options: [{id: "A", label: "Merge it", detail: "After your look, firstmate merges the pull request."},
                {id: "B", label: "Do not merge", detail: "The pull request stays open, and the best version stays on its branch."}],
      recommendation: {option: "A", why: "Both judges preferred it over the start on the held-back screens, and every floor passed."}}' > "$card"
  else
    jq -n --arg shown "$shown" --arg note "$(fm_session_runner_get "$state" "$id" look_note)" --arg fields "$(fm_climb_fields "$state" "$id")" '{
      question: (if $shown == "0" then "Open a pull request for the stopped climb'"'"'s best version? The Workshop does not show it yet, so wait to look." else "Look at the stopped climb'"'"'s best version in the Workshop, then open a pull request for it?" end),
      context: $note, evidence: ($fields | split("\n") | map(select(startswith("- ")) | .[2:])),
      options: [{id: "A", label: "Open a pull request", detail: "Firstmate opens one for the best version, and it merges only on your yes."},
                {id: "B", label: "Leave it", detail: "Nothing is opened; the best version stays on its branch."}],
      recommendation: {option: "B", why: "The climb stopped before the judges showed it reached its target."}}' > "$card"
  fi
  err=$(mktemp "${TMPDIR:-/tmp}/fm-climb-board.XXXXXX") || { rm -f "$card"; return 0; }
  out=$(fm_run_timed 120 "$FM_CLIMB_BOARD" card "$slug" workshop-look "$card" ${reopen[@]+"${reopen[@]}"} < /dev/null 2> "$err") || rc=$?
  if [ "$rc" = 0 ] || { [ "${#reopen[@]}" = 0 ] && grep -q 'is answered' "$err"; }; then
    fm_session_runner_set "$state" "$id" look_card=asked look_asked_before=1 look_reopen=
  else
    out=$(grep . "$err" | tail -n 1 | tr -d '\r' | cut -c 1-200)
    fm_session_runner_set "$state" "$id" "board_error=asking the workshop-look card on $slug failed (exit status $rc)${out:+: $out}"
  fi
  rm -f "$card" "$err"
  return 0
}

# fm_climb_judged_fields <state> <id> <dir>: a judged climb's Report fields
# (fm_climb_fields).
fm_climb_judged_fields() {
  local state=$1 id=$2 dir=$3 climb
  climb=$(fm_session_runner_climb "$dir/spec.md")
  jq -rs --arg best "$(fm_session_runner_get "$state" "$id" best_line)" --arg rev "$(fm_session_runner_get "$state" "$id" best_rev)" \
    --arg start "$(_fm_climb_values_line "$climb" "$(fm_session_runner_get "$state" "$id" start_values)" 2>/dev/null)" \
    --arg hb "$(fm_session_runner_get "$state" "$id" hb_final)" --arg hbwhy "$(fm_session_runner_get "$state" "$id" hb_verdict | jq -r '.why // empty' 2>/dev/null)" \
    --arg j1 "$(fm_session_runner_get "$state" "$id" judge_1)" --arg j2 "$(fm_session_runner_get "$state" "$id" judge_2)" '
    def tok(f): [.[] | select(.kind == "scorer" or .kind == "round" or .kind == "judge") | .tokens | select(. != null) | f] | add // 0;
    def n(o): [.[] | select(.kind == "round" and .outcome == o)] | length;
    def judge: split("|") | "\(.[0]) (\(.[2])\(if .[3] != "" then " " + .[3] else "" end), on \(.[1]))";
    def pw: {new: "new", old: "old", tie: "neither"}[.] // .;
    "- Rounds run: \([.[] | select(.kind == "round")] | length) (\(n("kept")) kept, \(n("undone") + n("no-change")) flat, \(n("void")) void)",
    "- Best score: \($best) at \($rev[0:12]), from \($start) at the start",
    (if $hb != "" then "- Held-back captures: \($hb)"
     elif $hbwhy != "" then "- Held-back captures: not preferred by both judges (\($hbwhy))"
     else "- Held-back captures: not judged" end),
    "- Judges: \(if $j1 == $j2 then "two sessions of \($j1 | judge)" else "\($j1 | judge) and \($j2 | judge)" end)",
    "- Judge verdicts: \([.[] | select(.kind == "round")] | sort_by(.round) | map("round \(.round) \(.outcome)\(if .judges.prefs then " (" + ([.judges.prefs | to_entries[] | "judge \(.key | ltrimstr("j")) \(.value | pw)"] | join(", ")) + ")" elif .judges.why then " (" + .judges.why + ")" else ", not judged" end)") | if length == 0 then "none yet" else join("; ") end)",
    "- Tokens: input \(tok(.input)), output \(tok(.output)), cache read \(tok(.cache_read)), cache write \(tok(.cache_write)), of the scorer, round, and judge workers"
  ' "$dir/results" 2>/dev/null
}

# fm_climb_looked <state> <id>: record the captain's look at a judged screen
# climb; the next pass finishes it. Prints why and fails when none was asked.
fm_climb_looked() {
  if [ "$(fm_session_runner_get "$1" "$2" climb)" != 1 ] || [ "$(fm_session_runner_get "$1" "$2" look)" != asked ]; then
    printf "%s is not a climb waiting for the captain's look\n" "$2"
    return 1
  fi
  fm_session_runner_set "$1" "$2" look=given
}
