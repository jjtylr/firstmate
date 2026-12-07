# shellcheck shell=bash
# fm-board-lib.sh - one Bridge alert from firstmate's own scripts. Sourced,
# never executed.
#
# WHO USES IT. bin/fm-builder-skills-lib.sh, when a builder cannot be given
# exactly its skills; the drift check and the review fix check send theirs the
# same way.
#
# CONFIG. Two keys of config/builder-skills (bin/fm-builder-skills-lib.sh
# "CONFIG"): board=<board command> and alert-project=<project name on the
# Bridge's Projects>. With no board key the board command is
# config/session-runner's climb-board=, the one this home already publishes
# through.
#
# fm_board_alert <config-dir> <key> <title> <body>
#   Sends `<board command> alert --project <project> --key <key> --state start
#   --title <title> --body <body> --id <id>`. The id is made from the key, the
#   title and the UTC date, so a retry of the same alert on the same day sends
#   the same id and the Bridge keeps one alert. A home with no board command
#   or no project, or a send that fails, appends one `check: board-alert` wake
#   carrying the title and body instead, so the alert still reaches firstmate.
#   Never fails the caller.
#
# fm_board_alert_id <key> <title>: print that id.

fm_board_config_get() {  # <config-dir> <key>
  local file=$1/builder-skills line
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
  done < "$file"
}

fm_board_command() {  # <config-dir>
  local cmd line
  cmd=$(fm_board_config_get "$1" board)
  if [ -z "$cmd" ] && [ -f "$1/session-runner" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in climb-board=*) cmd=${line#*=} ;; esac
    done < "$1/session-runner"
  fi
  printf '%s\n' "$cmd"
}

fm_board_alert_id() {  # <key> <title>
  local text sum
  text="$1|$2|$(date -u +%Y-%m-%d)"
  if command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$text" | shasum -a 256 | awk '{ print $1 }')
  else
    sum=$(printf '%s' "$text" | sha256sum | awk '{ print $1 }')
  fi
  printf 'fm-%s\n' "${sum:0:20}"
}

fm_board_alert() {  # <config-dir> <key> <title> <body>
  local config=$1 key=$2 title=$3 body=$4 cmd project id
  cmd=$(fm_board_command "$config")
  project=$(fm_board_config_get "$config" alert-project)
  id=$(fm_board_alert_id "$key" "$title")
  if [ -n "$cmd" ] && [ -n "$project" ] \
    && "$cmd" alert --project "$project" --key "$key" --state start \
      --title "$title" --body "$body" --id "$id" >/dev/null 2>&1; then
    return 0
  fi
  if declare -F fm_wake_append >/dev/null; then
    fm_wake_append check "board-alert:$id" "check: board-alert $key: $title; $body" 2>/dev/null || true
  fi
  return 0
}
