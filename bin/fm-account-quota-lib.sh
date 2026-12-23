#!/usr/bin/env bash
# fm-account-quota-lib.sh - the single owner of measuring each account a home
# declares in a runner's account list (config/claude-accounts or
# config/codex-accounts), in isolation, and printing each one's quota facts.
# Sourced by bin/fm-claude-account-quota.sh and bin/fm-codex-account-quota.sh,
# which own only their argument parsing.
#
# fm_account_quota_measure <harness> <config-dir>
# The one read of every declared entry, in file order, that both the report
# below and bin/fm-dispatch-resolve.sh consume, so no second measurement path
# exists. Prints one JSON object per line, {account, root, snapshot} for a read
# that returned a valid snapshot or {account, root, error} for one that did not;
# a token entry adds refreshed and fallback, and uncertain when not read live.
# Returns 0 on success, 3 (nothing printed) when quota-axi is not installed,
# and 2, with one error, for a missing jq, an absent list, or a list that
# bin/fm-worker-account-lib.sh refuses.
#
# fm_account_quota_report <harness> <config-dir> <model>
# For every declared entry, in file order, runs
#   <VAR>=<root> quota-axi --provider <harness> --profile-only --json
# where <VAR> is CLAUDE_CONFIG_DIR or CODEX_HOME and <root> is the entry's own
# directory, or ~/.claude or ~/.codex for `ordinary`. --profile-only reads only
# that root's credential file (no Keychain, refresh, fallback, or cache), so
# each row is that account's own quota and never the ambient account's; a root
# quota-axi cannot read there is reported unmeasured. QUOTA_AXI_SNAPSHOT is
# removed from each such read so a fixture for one account cannot answer for all.
#
# The Claude `ordinary` entry is the one exception: its login is often kept in
# the macOS Keychain, which --profile-only never reads. When its --profile-only
# read measures nothing for any reason but a vendor rate limit, it is read once
# more as the ambient account, which `ordinary` is by definition:
#   env -u CLAUDE_CONFIG_DIR -u CLAUDE_SECURESTORAGE_CONFIG_DIR \
#     -u CLAUDE_CODE_OAUTH_TOKEN -u FM_CLAUDE_ACCOUNT -u QUOTA_AXI_SNAPSHOT \
#     quota-axi --provider claude --json --no-credential-refresh
# With no profile selector and no environment token, quota-axi selects the
# unsuffixed `Claude Code-credentials` Keychain item and ~/.claude, both the
# ordinary login's. It reads the Keychain value only where an earlier
# `quota-axi --allow-keychain-prompt` grant left its access marker, so this
# read never prompts; it never refreshes a credential and spends no inference.
# Without that grant the row keeps quota-axi's own unmeasured reason. Only the
# JSON quota-axi prints is handled here, never a token.
#
# A 1Password token entry (op://, Claude only) has no credential file, so it is
# read from that account's usage snapshot, which the Claude account usage
# capture keeps (docs/configuration.md, "Claude account usage capture"):
#   QUOTA_AXI_SNAPSHOT=<snapshot> CLAUDE_CONFIG_DIR=<empty folder> \
#     quota-axi --provider claude --json
# with CLAUDE_CODE_OAUTH_TOKEN removed, so no login can answer for it; root=
# names the snapshot file. Just before that read, bin/fm-account-usage-fallback.sh
# runs for the entry, which spends one tiny request on the account unless a live
# read was recorded or attempted in the last 10 minutes; its header owns those
# limits and the lock. When its outcome is neither `read` nor `fresh`, the entry
# carries `uncertain` and the report adds an uncertainty row saying the number
# was not checked live and why, whatever the reading's age; the row and its
# ranking stay, so this never refuses a dispatch. A snapshot whose oldest window
# reading is over 30 minutes old adds an uncertainty row with its age. A missing
# or unparseable snapshot, or one naming another account (two references can
# shorten to one file name), is an error row with no number, carrying the
# fallback outcome.
# This never fetches a token itself or attempts an ambient read. quota-axi exits
# nonzero when it cannot measure a provider, for example when the vendor
# rate-limits the quota endpoint, yet still prints a valid snapshot naming that
# state; such a snapshot is kept, so the account is reported unmeasured with the
# vendor's own reason rather than as an unreadable root.
#
# Each entry binds to its own snapshot's <harness> row (the `default` account
# row of a schema 6 snapshot) and to the scopes that
# bound <model>: all_models/all_products plus model:<id> and product:<id> for
# the bare id. This prints facts only; it never judges eligibility or picks an
# account. bin/fm-dispatch-resolve.sh applies its gates and spendPriority
# ranking to the measurement and names the --account to pass; without the typed
# resolver, the quota-array-dispatch skill applies them to these rows.
#
# Output (stdout, TOON-style block), one or more lines per declared entry in
# file order:
#   <harness>-account-quota:
#     row: <entry>  root=<dir>  scope=<scope>  status=..  remaining=..%  spendPriority=..  runway=..  usableRunwaySeconds=..  confidence=..  observedAt=..  resetsAt=..
#     row: <entry>  root=<dir>  uncertainty: <why this account is not fully measured>
#   usableRunwaySeconds is that scope's own runway time from the same snapshot,
#   printed whenever quota-axi reports it and always for projected_exhaustion,
#   where `-` means the snapshot gave no finite time. confidence is the
#   runway's projectionConfidence, the default TOON's confidence column.
#   observedAt is when the provider snapshot behind the row was taken, as UTC:
#   a token entry's oldest window reading (the time the age check below uses),
#   else the snapshot's own <harness> refreshedAt; it is left out when the
#   snapshot names no time. Every age here is measured on one clock,
#   FM_ACCOUNT_QUOTA_NOW (epoch seconds) when set, else the system clock.
#   resetsAt, always last, is the latest resetsAt among the windows the scope's
#   limitingWindowIds name, as UTC (2030-01-07T07:12:00Z), or `-` when none.
#   Uncertainty names a failed or invalid read, quota-axi's own unknown or
#   rate-limited state and reason, a missing <harness> row, no applicable
#   scope, or an old or missing usage snapshot. A missing quota-axi prints `error: quota-axi not installed` in the
#   block. Readings return 0. Returns 2, with one error, for a missing jq, an
#   absent list, or a list that bin/fm-worker-account-lib.sh refuses, which is
#   actionable, never selected around.
#
# Data only: this never launches a runner, checks a sign-in, writes a
# credential, or changes any home or account file; the fallback read writes
# only the usage capture folder. bin/fm-spawn.sh runs the sign-in check for the
# account a launch names.
#
# FM_ACCOUNT_QUOTA_SECONDS bounds each read (default 60); for Claude, the older
# FM_CLAUDE_ACCOUNT_QUOTA_SECONDS is honored when FM_ACCOUNT_QUOTA_SECONDS is unset.

# shellcheck source=bin/fm-worker-account-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-account-usage-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-account-usage-lib.sh"
FM_ACCOUNT_QUOTA_BIN=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_ACCOUNT_QUOTA_STALE_SECONDS=1800

# _fm_account_quota_unmeasured <snapshot-file> <error>
# True when a --profile-only Claude read measured nothing for a reason another
# credential source could answer: the read failed, or its claude row is neither
# known nor partial for any reason but a vendor rate limit, which a second read
# would only repeat.
_fm_account_quota_unmeasured() {
  [ -z "$2" ] || return 0
  jq -e "$FM_QUOTA_ROW_JQ"'
    quota_row(.; "claude"; "") as $row |
    $row == null or
    ((["known", "partial"] | index($row.quotaSemantics.status)) == null and $row.state.status != "rate_limited")
  ' "$1" >/dev/null 2>&1
}

fm_account_quota_measure() {
  local harness=$1 config=$2 file var listed work entry root error rc=0 seconds=60
  local fallback refreshed
  [ "$harness" != claude ] || seconds=${FM_CLAUDE_ACCOUNT_QUOTA_SECONDS:-60}
  seconds=${FM_ACCOUNT_QUOTA_SECONDS:-$seconds}
  file=$(fm_worker_account_list_file "$harness") || {
    printf 'error: %s has no declared account list\n' "$harness" >&2
    return 2
  }
  var=$(fm_worker_account_root_var "$harness")
  command -v jq >/dev/null 2>&1 || { printf 'error: jq is required\n' >&2; return 2; }
  listed=$(fm_worker_account_list "$harness" "$config") || return 2
  [ -n "$listed" ] || {
    printf 'error: this home declares no config/%s; there is nothing to measure\n' "$file" >&2
    return 2
  }
  command -v quota-axi >/dev/null 2>&1 || return 3

  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-$harness-account-quota.XXXXXX") || {
    printf 'error: cannot create a scratch directory\n' >&2
    return 2
  }

  # Every entry becomes {account, root, snapshot} or {account, root, error},
  # plus, for a token entry, its snapshot's reading time and fallback outcome.
  mkdir "$work/no-login" || {
    printf 'error: cannot create a scratch directory\n' >&2
    rm -rf "$work"
    return 2
  }
  while IFS= read -r entry; do
    root=$entry
    [ "$entry" != ordinary ] || root="${HOME:?HOME is required to measure the ordinary account}/.$harness"
    error='' fallback='' refreshed=''
    if fm_worker_account_is_op_ref "$entry"; then
      fallback=$(fm_run_timed "$seconds" "$FM_ACCOUNT_QUOTA_BIN/fm-account-usage-fallback.sh" "$entry" 2>/dev/null </dev/null |
        head -n 1)
      [ -n "$fallback" ] || fallback='failed: the fallback read did not finish'
      root=$(fm_account_usage_snapshot_path "$entry") || root='(no usage capture folder)'
      if [ ! -f "$root" ]; then
        error="no usage reading for this account yet"
      elif ! jq -e 'type == "object"' "$root" >/dev/null 2>&1; then
        error="the usage snapshot cannot be parsed"
      elif ! jq -e --arg a "$entry" '.account == $a' "$root" >/dev/null 2>&1; then
        error="the usage snapshot belongs to another account whose reference shortens to the same file name"
      elif fm_run_timed "$seconds" env -u CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR="$work/no-login" \
          QUOTA_AXI_SNAPSHOT="$root" quota-axi --provider "$harness" --json > "$work/snapshot.json" 2>/dev/null </dev/null; then
        fm_quota_json_valid < "$work/snapshot.json" || error="quota-axi returned an invalid snapshot"
      elif ! fm_quota_json_valid < "$work/snapshot.json"; then
        error="quota-axi could not read this account's usage snapshot"
      fi
      [ -z "$error" ] || error="$error (fallback read: $fallback)"
      refreshed=$(jq -r '[.providers[]?.state.refreshedAt | strings | fromdate?] | min // empty' "$root" 2>/dev/null) || refreshed=
    elif fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT "$var=$root" \
        quota-axi --provider "$harness" --profile-only --json > "$work/snapshot.json" 2>/dev/null </dev/null; then
      fm_quota_json_valid < "$work/snapshot.json" || error="quota-axi returned an invalid snapshot"
    elif ! fm_quota_json_valid < "$work/snapshot.json"; then
      error="quota-axi could not read this account"
    fi
    if [ "$harness" = claude ] && [ "$entry" = ordinary ] && _fm_account_quota_unmeasured "$work/snapshot.json" "$error"; then
      # The ordinary login may live in the macOS Keychain, which --profile-only
      # never reads; the ambient read below is the ordinary account itself.
      fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT -u CLAUDE_CONFIG_DIR -u CLAUDE_SECURESTORAGE_CONFIG_DIR \
        -u CLAUDE_CODE_OAUTH_TOKEN -u FM_CLAUDE_ACCOUNT \
        quota-axi --provider claude --json --no-credential-refresh > "$work/ambient.json" 2>/dev/null </dev/null || true
      if fm_quota_json_valid < "$work/ambient.json"; then
        mv "$work/ambient.json" "$work/snapshot.json" && error=''
      fi
    fi
    if [ -n "$error" ]; then
      jq -cn --arg account "$entry" --arg root "$root" --arg error "$error" '{account: $account, root: $root, error: $error}'
    else
      jq -c --arg account "$entry" --arg root "$root" --arg fallback "$fallback" --arg refreshed "$refreshed" '
        {account: $account, root: $root, snapshot: .}
        + (if $refreshed == "" then {} else {refreshed: ($refreshed | tonumber)} end)
        + (if $fallback == "" then {} else {fallback: $fallback} end)
        + (if $fallback == "" or $fallback == "read" or $fallback == "fresh" then {}
           else {uncertain: "number not checked live at this dispatch (fallback read: \($fallback))"} end)' "$work/snapshot.json"
    fi || {
      printf 'error: cannot record the quota reading for %s\n' "$entry" >&2
      rc=2
      break
    }
  done <<< "$listed"
  rm -rf "$work"
  return "$rc"
}

fm_account_quota_report() {
  local harness=$1 config=$2 model=$3 work rc=0 now=${FM_ACCOUNT_QUOTA_NOW:-}
  case "$now" in '' | *[!0-9]*) now=$(date +%s) ;; esac
  work=$(mktemp "${TMPDIR:-/tmp}/fm-$harness-account-quota.XXXXXX") || {
    printf 'error: cannot create a scratch directory\n' >&2
    return 2
  }
  fm_account_quota_measure "$harness" "$config" > "$work"; rc=$?
  case "$rc" in
    0) ;;
    3)
      rm -f "$work"
      printf '%s-account-quota:\n  error: quota-axi not installed\n' "$harness"
      return 0
      ;;
    *) rm -f "$work"; return "$rc" ;;
  esac

  jq -rs --arg model "$model" --arg provider "$harness" --argjson now "$now" \
    --argjson stale "$FM_ACCOUNT_QUOTA_STALE_SECONDS" "$FM_QUOTA_ROW_JQ"'
    def flat: tostring | gsub("[\t\r\n]"; " ");
    def age: if . < 3600 then "\(. / 60 | floor)m" elif . < 86400 then "\(. / 3600 | floor)h\(. % 3600 / 60 | floor)m"
      else "\(. / 86400 | floor)d\(. % 86400 / 3600 | floor)h" end;
    def show($value): ($value // "-") | flat;
    def bare($m): ($m | split("/") | last);
    def epoch: if type == "string" then (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch null)
      elif type == "number" then . else null end;
    def reset($row; $scope):
      ([$scope.limitingWindowIds[]? as $id | $row.windows[]? | select(.id == $id) | .resetsAt | epoch | numbers] | max)
      | if . == null then "-" else todate end;
    def applicable($row):
      bare($model) as $b |
      [$row.quotaSemantics.effectiveAvailability[]? | select(
        .scope == "all_models" or .scope == "all_products" or
        ($model != "" and (.scope == ("model:" + $b) or .scope == ("product:" + $b)))
      )];
    "\($provider)-account-quota:",
    (.[] | "  row: \(.account | flat)  root=\(.root | flat)" as $head |
      if .error then "\($head)  uncertainty: \(.error | flat)"
      else
        quota_row(.snapshot; $provider; "") as $row |
        if $row == null then "\($head)  uncertainty: no \($provider) quota row"
        else
          applicable($row) as $rows |
          ((.refreshed | numbers) // ($row.state.refreshedAt | epoch)) as $observed |
          (if .uncertain then "\($head)  uncertainty: \(.uncertain | flat)" else empty end),
          (.refreshed as $r | if $r != null and ($now - $r) > $stale then
            "\($head)  uncertainty: reading is \($now - $r | age) old (reported \($r | todate))"
           else empty end),
          (if (["known", "partial"] | index($row.quotaSemantics.status)) == null then
            "\($head)  uncertainty: quota \(show($row.quotaSemantics.status))\(if $row.state.status then " (\($row.state.status | flat): \(show($row.state.error)))" else "" end)"
           else empty end),
          (if ($rows | length) == 0 then "\($head)  uncertainty: no applicable quota scope" else empty end),
          ($rows[] | "\($head)  scope=\(.scope | flat)  status=\(show(.status))  remaining=\(show(.effectivePercentRemaining))%  spendPriority=\(show(.selection.spendPriority))  runway=\(show(.runway.status))"
            + (if .runway.usableRunwaySeconds != null or .runway.status == "projected_exhaustion"
               then "  usableRunwaySeconds=\(show(.runway.usableRunwaySeconds))" else "" end)
            + ((.runway.projectionConfidence // .confidence) as $c | if $c then "  confidence=\($c | flat)" else "" end)
            + (if $observed != null then "  observedAt=\($observed | floor | todate)" else "" end)
            + "  resetsAt=\(reset($row; .))")
        end
      end)
  ' "$work" || {
    printf 'error: cannot format the quota readings\n' >&2
    rc=2
  }
  rm -f "$work"
  return "$rc"
}
