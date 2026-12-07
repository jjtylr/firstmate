#!/usr/bin/env bash
# fm-builder-drift.sh - check that every home's builders start as they should.
#
# Usage:
#   fm-builder-drift.sh [run]     check every home config/builder-drift names
#   fm-builder-drift.sh probe     describe this home as JSON (what run reads)
#   fm-builder-drift.sh plist     print the daily LaunchAgent property list
#   fm-builder-drift.sh install   write and load the LaunchAgent (macOS)
#   fm-builder-drift.sh uninstall unload and remove the LaunchAgent
#   fm-builder-drift.sh --help
#
# WHY. A builder (the agent firstmate starts to build a spec) should start from
# the four base rules, only the skills the inventory gives it
# (bin/fm-builder-skills-lib.sh), and none of the Claude account's connected
# services. Each home runs its own copy of this code, so one that falls behind,
# or a harness update that loads something new, changes what its builders get
# without anyone seeing. This check says so on the Bridge.
#
# probe starts each kind of builder this home launches - every project clone
# under projects/ that is a git checkout, on each installed harness (claude,
# pi) - through the launch configuration bin/fm-spawn.sh uses, and stops
# before any prompt (no model call): the skills list for that checkout, Claude
# started twice as the launch's skills probe and then the launch itself start
# it (with the launch's settings and the skills turned off, hooks off for the
# check), Pi started in RPC mode with the launch's skill flags. It prints one
# JSON object: the home's commit, the four rules its role contract carries
# (bin/fm-dod-lib.sh fm_brief_worker_role), a hash of the inventory it read,
# and per builder the project, harness, mode, the skills expected from the
# inventory, the skills the harness showed, the account-service tools
# (`mcp__claude_ai*`) Claude listed, and any error. A home with no inventory
# configured says so and lists no builders. MCP tools other than the account
# services are not read.
#
# run reads config/builder-drift (home-local, one home per line):
#   <name> <path>              a home on this machine
#   <name> ssh:<host>:<path>   a home on another machine, probed over
#                              `ssh -o BatchMode=yes -o ConnectTimeout=15`
#                              through a login zsh, whose PATH has the tools
# Blank lines and # comments are skipped. It runs probe in each home (its own
# bin/fm-builder-drift.sh when it has one, else this one with FM_HOME set) and
# compares the answer with this checkout's own four rules and inventory: a rule
# missing or changed, an inventory that differs, a skill extra or missing, an
# account-service tool present, a builder that could not be probed, and a home
# that could not be reached each raise one Bridge alert naming what and where
# (bin/fm-board-lib.sh fm_board_alert; its sender id is made from the alert's
# key, title, and the UTC date, so a retry the same day is one alert). It
# prints the whole comparison, one line per check, and exits 1 when anything
# differs, 0 when every home is clean, and 2 on a usage or config error.
#
# The LaunchAgent is dev.firstmate.builder-drift in ~/Library/LaunchAgents. It
# runs `run` daily at 07:30 with this home's FM_HOME, and logs to
# ~/Library/Logs/dev.firstmate.builder-drift.log. Nothing installs it but
# `install`.
set -u

SCRIPT_DIR=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LABEL=dev.firstmate.builder-drift

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-board-lib.sh
. "$SCRIPT_DIR/fm-board-lib.sh"
# shellcheck source=bin/fm-builder-skills-lib.sh
. "$SCRIPT_DIR/fm-builder-skills-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

sha() {  # <file>: its sha-256, or nothing
  [ -f "$1" ] || return 0
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{ print $1 }'; else sha256sum "$1" | awk '{ print $1 }'; fi
}

# The four rules as the role contract carries them: the lines after its
# "Base rules for every task:" line.
role_rules() {
  fm_brief_worker_role "$STATE" drift "$FM_ROOT" | awk 'f { print } /^Base rules for every task:$/ { f = 1 }'
}

json_lines() { jq -R . | jq -cs 'map(select(. != ""))'; }

# probe_builder <inventory> <checkout> <project> <harness> <mode> <tmp>: one
# builder as JSON.
probe_builder() {
  local inv=$1 wt=$2 proj=$3 harness=$4 mode=$5 tmp=$6 list expected seen='' tools='' err='' hand members out settings
  local -a flags=()
  list=$(fm_builder_skills_list "$inv" "$wt" "$proj" "$mode" /dev/null) || err='the skills list could not be worked out'
  expected=$(printf '%s\n' "$list" | awk -F'\t' '$1 == "skill" || $1 == "missing" { print $2 }' | LC_ALL=C sort -u)
  if [ -z "$err" ]; then
    case "$harness" in
      claude)
        hand=$tmp/hand
        out=$tmp/probe
        if ! fm_builder_claude_handover "$hand" "$wt" "$list"; then
          err='the skills could not be handed over'
        elif ! fm_builder_claude_probe "$wt" "$out-1.jsonl" "--add-dir $(_fm_bs_quote "$hand")" \
          || ! members=$(fm_builder_claude_members "$out-1.jsonl" "$list" "$(basename "$hand")"); then
          err='the skills probe failed'
        else
          settings="{\"feedbackDrafts\":\"off\",\"disableClaudeAiConnectors\":true,\"disableAllHooks\":true$members}"
          if fm_builder_claude_probe "$wt" "$out-2.jsonl" "--add-dir $(_fm_bs_quote "$hand")" "$settings"; then
            seen=$(fm_builder_probe_skills claude "$out-2.jsonl" "$(basename "$hand")")
            tools=$(fm_builder_probe_account_tools "$out-2.jsonl")
          else
            err='Claude did not start with the launch settings'
          fi
        fi
        ;;
      pi)
        if ! fm_builder_pi_supported "${FM_BUILDER_DRIFT_PI:-pi}"; then
          err='this pi has no --no-skills, --skill or --no-approve'
        else
          eval "flags=($(fm_builder_pi_flags "$list"))"
          if fm_builder_pi_probe "${FM_BUILDER_DRIFT_PI:-pi}" "$wt" "$tmp/pi.jsonl" "${flags[@]}"; then
            seen=$(fm_builder_probe_skills pi "$tmp/pi.jsonl")
          else
            err='Pi did not answer in RPC mode'
          fi
        fi
        ;;
    esac
  fi
  jq -cn --arg project "$(basename "$proj")" --arg harness "$harness" --arg mode "$mode" --arg error "$err" \
    --argjson expected "$(printf '%s\n' "$expected" | json_lines)" --argjson skills "$(printf '%s\n' "$seen" | json_lines)" \
    --argjson tools "$(printf '%s\n' "$tools" | json_lines)" \
    '{project: $project, harness: $harness, mode: $mode, expected: $expected, skills: $skills, account_tools: $tools, error: $error}'
}

do_probe() {
  local inv='' proj harness mode n=0 builders='' configured=false
  PROBE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-builder-drift.XXXXXX") || exit 1
  trap 'rm -rf "$PROBE_TMP"' EXIT
  if fm_builder_skills_enabled "$CONFIG"; then
    configured=true
    inv=$(fm_builder_inventory_read "$CONFIG" "$STATE") || inv=
  fi
  if [ -n "$inv" ]; then
    for proj in "$FM_HOME"/projects/*/; do
      proj=${proj%/}
      git -C "$proj" rev-parse --git-dir >/dev/null 2>&1 || continue
      mode=$("$SCRIPT_DIR/fm-project-mode.sh" "$(basename "$proj")" 2>/dev/null | awk '{ print $1 }') || mode=
      for harness in claude pi; do
        if [ "$harness" = claude ]; then
          command -v "${FM_BUILDER_SKILLS_CLAUDE:-claude}" >/dev/null 2>&1 || continue
        else
          command -v "${FM_BUILDER_DRIFT_PI:-pi}" >/dev/null 2>&1 || continue
        fi
        n=$((n + 1))
        mkdir -p "$PROBE_TMP/$n"
        builders="$builders$(probe_builder "$inv" "$proj" "$proj" "$harness" "$mode" "$PROBE_TMP/$n")"$'\n'
      done
    done
  fi
  jq -cn --arg commit "$(git -C "$FM_ROOT" rev-parse HEAD 2>/dev/null)" \
    --argjson rules "$(role_rules | json_lines)" --arg inventory "$(sha "$inv")" --argjson configured "$configured" \
    --argjson builders "$(printf '%s' "$builders" | jq -cs .)" \
    '{commit: $commit, rules: $rules, inventory: $inventory, inventory_configured: $configured, builders: $builders}'
}

# probe_home <name> <where>: the home's probe JSON on stdout, or the first
# error line on stderr and a failure.
probe_home() {
  local where=$2 host path out err script
  case "$where" in
    ssh:*:*)
      host=${where#ssh:}
      path=${host#*:}
      host=${host%%:*}
      out=$(fm_run_timed "${FM_BUILDER_DRIFT_PROBE_SECONDS:-900}" "${FM_BUILDER_DRIFT_SSH:-ssh}" -o BatchMode=yes -o ConnectTimeout=15 "$host" \
        "zsh -lc $(_fm_bs_quote "FM_HOME=$(_fm_bs_quote "$path") $(_fm_bs_quote "$path/bin/fm-builder-drift.sh") probe")" 2>"$TMP_RUN/err") || out=
      ;;
    *)
      path=$where
      script=$path/bin/fm-builder-drift.sh
      [ -x "$script" ] || script=$SCRIPT_DIR/fm-builder-drift.sh
      out=$(fm_run_timed "${FM_BUILDER_DRIFT_PROBE_SECONDS:-900}" \
        env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE "FM_HOME=$path" "$script" probe 2>"$TMP_RUN/err") || out=
      ;;
  esac
  if [ -z "$out" ] || ! printf '%s' "$out" | jq -e '.rules and .builders' >/dev/null 2>&1; then
    err=$(grep . "$TMP_RUN/err" 2>/dev/null | head -n 1)
    printf '%s\n' "${err:-no answer}" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

FOUND=0
report() {  # <home> <what> <title> <body>: one difference, one alert
  FOUND=1
  printf 'DRIFT %s: %s\n' "$1" "$3"
  fm_board_alert "$CONFIG" "builder-drift:$1:$2" "$3" "$4"
}

do_run() {
  local file=$CONFIG/builder-drift name where answer want_inv rule b project harness k extra missing tools
  [ -f "$file" ] || { echo "error: $file names no homes (one '<name> <path>' or '<name> ssh:<host>:<path>' per line)" >&2; exit 2; }
  TMP_RUN=$(mktemp -d "${TMPDIR:-/tmp}/fm-builder-drift-run.XXXXXX") || exit 1
  trap 'rm -rf "$TMP_RUN"' EXIT
  role_rules > "$TMP_RUN/rules"
  want_inv=
  if fm_builder_skills_enabled "$CONFIG"; then
    want_inv=$(sha "$(fm_builder_inventory_read "$CONFIG" "$STATE" || true)")
  fi
  printf 'builder drift check, %s, against commit %s\n' "$(date -u +%Y-%m-%dT%H:%MZ)" "$(git -C "$FM_ROOT" rev-parse --short HEAD 2>/dev/null)"
  while read -r name where _ || [ -n "${name:-}" ]; do
    case "${name:-}" in '' | '#'*) continue ;; esac
    if [ -z "${where:-}" ]; then echo "error: $file: home $name has no path" >&2; exit 2; fi
    if ! answer=$(probe_home "$name" "$where" 2>"$TMP_RUN/why"); then
      report "$name" unreachable "Builder drift: home $name could not be checked" \
        "The probe of $name ($where) failed: $(head -n 1 "$TMP_RUN/why")."
      continue
    fi
    printf 'home %s (%s) at commit %s\n' "$name" "$where" "$(printf '%s' "$answer" | jq -r '.commit[0:12]')"
    while IFS= read -r rule; do
      if printf '%s' "$answer" | jq -e --arg r "$rule" '.rules | index($r)' >/dev/null; then
        printf '  ok   rule: %s\n' "${rule:0:60}"
      else
        report "$name" "rule:${rule:2:20}" "Builder drift: $name's builders lack the base rule \"${rule:2:40}\"" \
          "The role contract $name puts at the top of every builder's brief does not carry this rule byte for byte: $rule"
      fi
    done < "$TMP_RUN/rules"
    if [ "$(printf '%s' "$answer" | jq -r .inventory_configured)" != true ]; then
      [ -z "$want_inv" ] || report "$name" inventory "Builder drift: $name names no builder skills inventory" \
        "$name has no config/builder-skills inventory key, so its builders start with every skill."
      continue
    fi
    if [ -n "$want_inv" ] && [ "$(printf '%s' "$answer" | jq -r .inventory)" != "$want_inv" ]; then
      report "$name" inventory "Builder drift: $name reads a different builder skills inventory" \
        "The inventory $name read differs from the one this home reads from the inventory's main."
    fi
    while IFS= read -r b; do
      project=$(printf '%s' "$b" | jq -r .project)
      harness=$(printf '%s' "$b" | jq -r .harness)
      k="$project:$harness"
      if [ -n "$(printf '%s' "$b" | jq -r .error)" ]; then
        report "$name" "error:$k" "Builder drift: $name could not check $project's $harness builders" \
          "$(printf '%s' "$b" | jq -r .error)."
        continue
      fi
      extra=$(printf '%s' "$b" | jq -r '(.skills - .expected) | join(", ")')
      missing=$(printf '%s' "$b" | jq -r '(.expected - .skills) | join(", ")')
      tools=$(printf '%s' "$b" | jq -r '.account_tools | join(", ")')
      [ -z "$extra" ] || report "$name" "extra:$k" "Builder drift: $name's $harness builders of $project have extra skills: $extra" \
        "The inventory gives $project's builders $(printf '%s' "$b" | jq -r '.expected | join(", ")'); $harness on $name also loads $extra."
      [ -z "$missing" ] || report "$name" "missing:$k" "Builder drift: $name's $harness builders of $project lack skills: $missing" \
        "The inventory gives $project's builders $(printf '%s' "$b" | jq -r '.expected | join(", ")'); $harness on $name does not load $missing."
      [ -z "$tools" ] || report "$name" "tools:$k" "Builder drift: $name's $harness builders of $project have Claude account tools: $tools" \
        "Builders start without the Claude account's connected services, but $harness on $name lists $tools."
      [ -n "$extra$missing$tools" ] || printf '  ok   %s on %s: %s\n' "$project" "$harness" "$(printf '%s' "$b" | jq -r '.skills | join(", ")')"
    done < <(printf '%s' "$answer" | jq -c '.builders[]')
  done < "$file"
  [ "$FOUND" = 0 ] || exit 1
  printf 'clean: every home matches\n'
}

render_plist() {
  local bash_bin
  bash_bin=$(command -v bash)
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$bash_bin</string><string>$SCRIPT_DIR/fm-builder-drift.sh</string><string>run</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>FM_HOME</key><string>$FM_HOME</string>
    <key>PATH</key><string>$PATH</string>
  </dict>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>7</integer><key>Minute</key><integer>30</integer></dict>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/$LABEL.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/$LABEL.log</string>
</dict>
</plist>
EOF
}

case "${1:-run}" in
  run) do_run ;;
  probe) do_probe ;;
  plist) render_plist ;;
  install)
    plist="$HOME/Library/LaunchAgents/$LABEL.plist"
    mkdir -p "$(dirname "$plist")" "$HOME/Library/Logs"
    render_plist > "$plist.tmp" && mv -f "$plist.tmp" "$plist" || exit 1
    launchctl unload "$plist" >/dev/null 2>&1 || true
    launchctl load "$plist"
    ;;
  uninstall)
    plist="$HOME/Library/LaunchAgents/$LABEL.plist"
    launchctl unload "$plist" >/dev/null 2>&1 || true
    rm -f "$plist"
    ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
