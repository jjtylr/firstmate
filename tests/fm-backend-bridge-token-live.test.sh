#!/usr/bin/env bash
# tests/fm-backend-bridge-token-live.test.sh - a bridge spawn whose account is
# a 1Password reference that does not exist, through the REAL
# bin/fm-claude-token-launch.sh sign-in check with the real `op` and `security`.
# It must fail within the check's deadline with one readable line, start no
# runner, lease nothing, and record nothing. It spends no model tokens: the
# check stops at `op read`, before any Claude call, so it runs by default
# wherever op and security are installed (fm_live_gate default-on;
# FM_BRIDGE_TOKEN_LIVE=0 turns it off).
set -u

unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS FM_BACKEND FM_CLAUDE_ACCOUNT

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_BRIDGE_TOKEN_LIVE op security python3 jq perl

TMPDIR=/tmp
export TMPDIR
TMP_ROOT=$(fm_test_tmproot fmbt)
ID="tokenlive$(printf '%04x' "$(( ($$ + RANDOM) % 65536 ))")"
cleanup() {
  rm -rf "/tmp/fm-$ID"
  fm_test_cleanup
}
trap cleanup EXIT

test_bad_reference_fails_readably_and_starts_nothing() {
  local C="$TMP_ROOT/c" out rc started elapsed deadline=20 seen
  local PROJ="$C/p" WT="$C/wt" DATA="$C/d" STATE="$C/s" CFG="$C/c" FB="$C/fb"
  mkdir -p "$C"
  fm_git_worktree "$PROJ" "$WT" "fm/$ID" >/dev/null 2>&1
  mkdir -p "$DATA/$ID" "$STATE" "$CFG" "$C/h/state" "$FB"
  printf '# Task\n## Captain'"'"'s intent\nNothing.\n\n## Firstmate spec\nNothing.\n' > "$DATA/$ID/brief.md"
  touch "$STATE/.last-watcher-beat"
  printf 'default op://fm-bridge-test-no-such-vault/no-such-item/no-such-field\n' > "$CFG/claude-accounts"
  cat > "$FB/treehouse" <<SH
#!/usr/bin/env bash
printf 'treehouse %s\n' "\$*" >> '$C/treehouse.log'
exit 0
SH
  # Any Claude call, the sign-in check's or a launch, lands here first on PATH.
  cat > "$FB/claude" <<SH
#!/usr/bin/env bash
printf 'claude %s\n' "\$*" >> '$C/claude.log'
exit 1
SH
  chmod +x "$FB/treehouse" "$FB/claude"
  started=$(date +%s)
  out=$(PATH="$FB:$PATH" FM_BRIDGE_RUNNER_COMMAND="$ROOT/tests/bridge-fake-runner.py" FM_BRIDGE_FAKE_LOG="$C/fake.log" \
    FM_WORKER_ACCOUNT_CHECK_SECONDS=$deadline \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$C/h" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CFG" FM_PROJECTS_OVERRIDE="$C/unused" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" claude --scout --backend bridge 2>&1); rc=$?
  elapsed=$(( $(date +%s) - started ))
  expect_code 1 "$rc" "a bad 1Password reference must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "error: Claude account op://fm-bridge-test-no-such-vault/no-such-item/no-such-field:" "the refusal names the account reference"
  # The proof is a bad-reference read: the service account's Keychain item is
  # read and `op read` of the reference fails. A missing Keychain item stops
  # earlier and proves nothing about the reference, so it is named and not
  # counted as a pass.
  case "$out" in
    *"op read) failed"*)
      seen="the 1Password read of the bad reference (op read) failed"
      ;;
    *"Keychain item firstmate-op-service-account is missing"*)
      [ "${FM_BRIDGE_TOKEN_LIVE:-}" != 1 ] || fail "forced on, but the Keychain item is missing, so no bad-reference read was made: $out"
      echo "skip: the login Keychain item firstmate-op-service-account is missing here, so the launcher stopped before reading the reference; no bad-reference read was proven"
      return 0
      ;;
    *) fail "the refusal must say which read failed: $out" ;;
  esac
  [ "$elapsed" -le $((deadline + 2)) ] || fail "the refusal took ${elapsed}s, past its ${deadline}s deadline"
  [ ! -s "$C/claude.log" ] || fail "no Claude call may be made: $(cat "$C/claude.log")"
  [ ! -s "$C/fake.log" ] || fail "no runner may start: $(cat "$C/fake.log")"
  [ ! -s "$C/treehouse.log" ] || fail "nothing may be leased: $(cat "$C/treehouse.log")"
  assert_absent "$STATE/$ID.meta" "nothing is recorded"
  pass "fm-spawn --backend bridge with a bad 1Password reference: $seen; the real token launcher refused in ${elapsed}s (deadline ${deadline}s), readably, with no Claude call, no runner, no lease and no record"
}

fm_test_run test_bad_reference_fails_readably_and_starts_nothing
