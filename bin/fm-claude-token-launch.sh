#!/usr/bin/env bash
# fm-claude-token-launch.sh - exec Claude with a per-invocation 1Password token.
# Usage (internal to fm-worker-account-lib.sh and fm-spawn.sh):
#   fm-claude-token-launch.sh check <op://ref> <claude> <probe-dir>
#   fm-claude-token-launch.sh launch <op://ref> [Claude arguments...]
# `check` runs under the calling library's deadline in a clean environment;
# `launch` runs in the pane after ambient credentials are shed, and exports
# FM_CLAUDE_ACCOUNT=<op://ref> so the session's usage capture names its account.
set +ax
set -u

fail() { printf 'error: Claude account %s: %s\n' "$ref" "$1" >&2; exit 1; }

mode=${1:-}
ref=${2:-}
case "$mode:$ref" in
  check:op://* | launch:op://*) shift 2 ;;
  *) echo 'error: expected check or launch with a 1Password reference' >&2; exit 2 ;;
esac
unset OP_SERVICE_ACCOUNT_TOKEN CLAUDE_CODE_OAUTH_TOKEN service_key oauth
# Never put either value on an env(1) command line or export it into this
# shell. Vendor stdout is captured in memory; raw errors may contain secrets.
command -v op >/dev/null 2>&1 || fail '1Password CLI (op) is missing from PATH'
command -v security >/dev/null 2>&1 || fail 'macOS security CLI is missing from PATH'
account=${USER:-$(id -un)}
keychain="$HOME/Library/Keychains/login.keychain-db"
if ! service_key=$(security find-generic-password -s firstmate-op-service-account -a "$account" -w "$keychain" 2>/dev/null </dev/null) || [ -z "$service_key" ]; then
  fail 'login Keychain item firstmate-op-service-account is missing, empty, or inaccessible'
fi
if ! oauth=$(OP_SERVICE_ACCOUNT_TOKEN=$service_key op read "$ref" 2>/dev/null </dev/null); then
  fail '1Password CLI (op read) failed; verify the reference and service account vault access'
fi
unset service_key
case "$oauth" in
  '' | *[[:space:][:cntrl:]]*) fail '1Password field did not contain a single Claude OAuth token' ;;
esac

if [ "$mode" = check ]; then
  # Check both sign-in and the auth method so a stored login cannot answer
  # for the environment token. This local Claude check does not spend quota.
  if ! status=$(cd "$2" && CLAUDE_CONFIG_DIR=$2 CLAUDE_CODE_OAUTH_TOKEN=$oauth exec "$1" auth status \
      2>/dev/null </dev/null) ||
    ! printf '%s\n' "$status" | jq -e '.loggedIn == true and .authMethod == "oauth_token"' >/dev/null 2>&1; then
    fail 'Claude did not accept the OAuth token in the sign-in check (claude auth status)'
  fi
else
  # The reference, never the token, names this session's account to the usage
  # capture (bin/fm-account-usage-capture.sh) its status line runs.
  export FM_CLAUDE_ACCOUNT=$ref
  CLAUDE_CODE_OAUTH_TOKEN=$oauth exec claude "$@"
fi
