#!/usr/bin/env bash
# fm-claude-token-launch.sh - exec Claude with a per-invocation 1Password token.
# Usage (internal to fm-worker-account-lib.sh, fm-spawn.sh, and
# fm-account-usage-fallback.sh):
#   fm-claude-token-launch.sh check <op://ref> <claude> <probe-dir>
#   fm-claude-token-launch.sh launch <op://ref> [Claude arguments...]
#   fm-claude-token-launch.sh limits <op://ref>
# A private ~/.config/op/service-account-token file takes precedence over the
# login Keychain. A Background job account requires the file; it never falls
# back to the Keychain. See fm-remote-job-lib.sh for the Background opt-in.
# `check` runs under the calling library's deadline in a clean environment;
# `launch` runs in the pane after ambient credentials are shed, and exports
# FM_CLAUDE_ACCOUNT=<op://ref> so the session's usage capture names its account.
# `limits` spends one minimal request (Haiku, max_tokens 0, a few input tokens)
# on the token's account and prints the five-hour and weekly windows Anthropic
# returns in its anthropic-ratelimit-unified-{5h,7d}-{utilization,reset}
# headers, in the status line's shape:
#   {"five_hour":{"used_percentage":36,"resets_at":1796436600},"seven_day":{...}}
# It runs curl alone, with no Claude config folder (CLAUDE_CONFIG_DIR unset), so
# no stored login can answer for the token; the token reaches curl only as a
# config line on stdin, never an argument, file, or output. It exits 1 when the
# response carries neither window. Its caller owns when and how often it runs.
set +ax
set -u

fail() { printf 'error: Claude account %s: %s\n' "$ref" "$1" >&2; exit 1; }

mode=${1:-}
ref=${2:-}
case "$mode:$ref" in
  check:op://* | launch:op://* | limits:op://*) shift 2 ;;
  *) echo 'error: expected check, launch, or limits with a 1Password reference' >&2; exit 2 ;;
esac
unset OP_SERVICE_ACCOUNT_TOKEN CLAUDE_CODE_OAUTH_TOKEN service_key oauth
# Never put either value on an env(1) command line or export it into this
# shell. Vendor stdout is captured in memory; raw errors may contain secrets.
command -v op >/dev/null 2>&1 || fail '1Password CLI (op) is missing from PATH'
service_file="$HOME/.config/op/service-account-token"
if [ -e "$service_file" ] || [ -L "$service_file" ] || [ -f "$HOME/.firstmate/remote-job-background" ]; then
  [ -f "$service_file" ] && [ ! -L "$service_file" ] || fail 'expected a regular ~/.config/op/service-account-token file'
  uid=$(id -u)
  if ! metadata=$(/usr/bin/stat -f '%u:%OLp:%l' "$service_file" 2>/dev/null) || [ "$metadata" != "$uid:600:1" ]; then
    fail 'service-account-token must be owned by this account, mode 600, and not hard-linked'
  fi
  if ! acl=$(/bin/ls -lde "$service_file" 2>/dev/null) || [[ "$acl" == *$'\n'* ]]; then
    fail 'service-account-token must not grant access through an ACL'
  fi
  service_key=$(<"$service_file") || fail 'service-account-token is unreadable'
else
  command -v security >/dev/null 2>&1 || fail 'macOS security CLI is missing from PATH'
  account=${USER:-$(id -un)}
  keychain="$HOME/Library/Keychains/login.keychain-db"
  service_key=$(security find-generic-password -s firstmate-op-service-account -a "$account" -w "$keychain" 2>/dev/null </dev/null) ||
    fail 'login Keychain item firstmate-op-service-account is missing or inaccessible'
fi
case "$service_key" in
  '' | *[[:space:][:cntrl:]]*) fail 'the service-account credential must contain a single token' ;;
esac
if ! oauth=$(OP_SERVICE_ACCOUNT_TOKEN=$service_key op read "$ref" 2>/dev/null </dev/null); then
  fail '1Password CLI (op read) failed; verify the reference and service account vault access'
fi
unset service_key
case "$oauth" in
  '' | *[[:space:][:cntrl:]]*) fail '1Password field did not contain a single Claude OAuth token' ;;
esac

if [ "$mode" = limits ]; then
  command -v curl >/dev/null 2>&1 || fail 'curl is missing from PATH'
  command -v jq >/dev/null 2>&1 || fail 'jq is missing from PATH'
  unset CLAUDE_CONFIG_DIR
  # -q skips any .curlrc; the Authorization header arrives as config on stdin.
  # The headers go to stdout and the (empty) body is discarded.
  headers=$(printf 'header = "Authorization: Bearer %s"\n' "$oauth" |
    curl -q -sS --max-time 20 -K - -D - -o /dev/null \
      -H 'anthropic-beta: oauth-2025-04-20' -H 'anthropic-version: 2023-06-01' \
      -H 'content-type: application/json' \
      --data-binary '{"model":"claude-haiku-4-5","max_tokens":0,"messages":[{"role":"user","content":"hi"}]}' \
      https://api.anthropic.com/v1/messages 2>/dev/null) || fail 'the limits request failed'
  unset oauth
  # The last value of each header wins, so an interim response cannot answer.
  limits=$(printf '%s\n' "$headers" | tr -d '\r' | awk -F': *' '
    { name = tolower($1) }
    name ~ /^anthropic-ratelimit-unified-(5h|7d)-(utilization|reset)$/ { v[name] = $2 }
    END { for (k in v) print k, v[k] }' |
    jq -R -s -c '
      [split("\n")[] | select(. != "") | split(" ") | {key: .[0], value: (.[1] | tonumber? // null)}]
      | from_entries as $h
      | def win($p): {used_percentage: ($h["anthropic-ratelimit-unified-\($p)-utilization"] | if type == "number" then (. * 1000 | round) / 10 else null end),
                      resets_at: ($h["anthropic-ratelimit-unified-\($p)-reset"] | if type == "number" then floor else null end)}
          | if (.used_percentage | type) == "number" and (.resets_at | type) == "number" then . else null end;
      {five_hour: win("5h"), seven_day: win("7d")} | with_entries(select(.value != null))
      | select(. != {})') && [ -n "$limits" ] || fail 'the response carried no usage limits'
  printf '%s\n' "$limits"
elif [ "$mode" = check ]; then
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
