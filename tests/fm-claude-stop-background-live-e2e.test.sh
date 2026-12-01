#!/usr/bin/env bash
# Opt-in credentialed Claude live regression for the leftover-work record the
# session runner waits on (bin/fm-busy-event.sh background, read by
# fm_busy_background_count). Proves against the installed Claude Code that a
# turn ended with a background shell running reports it in the Stop hook
# payload, and that a turn with nothing left reads zero. Uses Claude's existing
# authentication in a throwaway directory; no live fleet state is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CLAUDE_LIVE_E2E claude jq

# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-background)
STATE="$TMP_ROOT/state"
mkdir -p "$STATE" "$TMP_ROOT/project"
EV="$ROOT/bin/fm-busy-event.sh"
VERSION=$(claude --version)
GEN=$("$EV" arm "$STATE" live) || fail "arm failed"

# The Stop hook records through the real writer, then logs what it reads back.
cat > "$TMP_ROOT/stop.sh" <<SH
#!/usr/bin/env bash
"$EV" background "$STATE" live --gen "$GEN"
. "$ROOT/bin/fm-busy-lib.sh"
fm_busy_background_count "$STATE" live >> "$TMP_ROOT/counts" || echo none >> "$TMP_ROOT/counts"
SH
chmod +x "$TMP_ROOT/stop.sh"
jq -n --arg c "$TMP_ROOT/stop.sh" '{hooks:{Stop:[{hooks:[{type:"command",command:$c}]}]}}' > "$TMP_ROOT/settings.json"

first_count() {  # <prompt>: run one headless turn, print the first Stop's count
  rm -f "$TMP_ROOT/counts"
  ( cd "$TMP_ROOT/project" && fm_run_timed 180 claude -p "$1" --model haiku \
      --dangerously-skip-permissions --no-session-persistence --settings "$TMP_ROOT/settings.json" ) \
    > "$TMP_ROOT/claude.log" 2>&1 < /dev/null
  head -n 1 "$TMP_ROOT/counts" 2>/dev/null
}

out=$(first_count 'Use the Bash tool with run_in_background true to run exactly: sleep 20 . Then reply with the single word waiting and end your turn. Do nothing else.')
case "$out" in
  '' | 0 | *[!0-9]*) fail "$VERSION: a turn ended over a running background shell recorded '${out:-no Stop}', not a count above zero: $(tail -n 5 "$TMP_ROOT/claude.log")" ;;
esac
pass "$VERSION: a running background shell is recorded at the turn's end"

out=$(first_count 'Reply with the single word done. Use no tools.')
[ "$out" = 0 ] || fail "$VERSION: a turn with nothing left recorded '${out:-no Stop}', not 0"
pass "$VERSION: a turn with nothing left records zero"
