#!/usr/bin/env bash
# fm-dispatch-resolve.sh - resolve one concrete crewmate or scout dispatch
# profile from a task brief with a configurable model provider, opt-in.
#
# Usage:
#   fm-dispatch-resolve.sh <brief-file> [--project <name>]
#   fm-dispatch-resolve.sh --tier <light|standard|strong|top>
#   fm-dispatch-resolve.sh --supports-credential-source <source>
#
# Opt-in gate: FM_DISPATCH_PROVIDER and FM_DISPATCH_MODEL select the provider
#   and model from the environment or $FM_HOME/.env (environment wins). With no
#   provider set, TypeSafe uses jev-latest. TYPESAFE_BASE selection and validation
#   follow docs/configuration.md "Typed dispatch resolution".
#   OpenRouter and OpenAI require both their provider selection and a model.
#   The generic systemone provider requires a model and FM_DISPATCH_BASE_URL
#   (http:// or https://) and posts to <base>/v1/systemone; its optional
#   FM_DISPATCH_API_KEY, when absent, means no Authorization header. The openai
#   provider maps the System One request to OpenAI's Decisions API and maps its
#   answer back before validation. The typesafe and openrouter keys come from the
#   environment, else $FM_HOME/.env, else the credential source declared for that
#   provider (below); the openai and systemone keys come from the environment or
#   $FM_HOME/.env only. The selected key lives in a non-exported shell variable
#   and reaches curl through fd 3, never argv, logs, or child environments.
#
# Credential source declaration: the optional $CONFIG/dispatch-credential-sources.json
#   ($CONFIG is FM_CONFIG_OVERRIDE, else $FM_HOME/config) is a JSON object keyed
#   by provider (typesafe or openrouter). Each value says where that provider's
#   key lives and holds no key: {"source": "macos-keychain", "service": "<name>",
#   "account": "<name>"}, where account is optional and no other field is
#   accepted. bin/fm-credential-source-lib.sh owns the schema and its adapters;
#   macos-keychain reads the generic-password item with `security
#   find-generic-password -s <service> [-a <account>] -w`, so only the service
#   and account reach argv. The file is read only when neither the environment
#   nor .env supplied a key, and only the selected provider's entry is used.
#   With no entry for that provider and no key the tool is off as above. An
#   unreadable or invalid file exits 2 naming the problem, never a value. A
#   declared source this host cannot run, or that yields no key within
#   5 seconds, is an error outcome ending "nothing sent", with no network or
#   quota call, so it is not mistaken for an unconfigured resolver.
#
# Capability probe: --supports-credential-source <source> prints "supported"
#   and exits 0, or prints "unsupported" and exits 1, for a source name such as
#   macos-keychain on this host. It reads no declaration, retrieves no
#   credential, and runs no credential tool, so a configuration installer can
#   refuse an unsupported activation before it writes anything.
#
# What it does when on with at least one rule: one POST with the project name and the brief's
#   `## Captain's intent` and `## Firstmate spec` sections, tagged when it is a
#   scout brief (the whole brief when it has neither section), as state and
#   ONE Choice question whose options are every rule's `when` from
#   config/crew-dispatch.json plus one fixed generic none option. The provider
#   returns the matched rule, a probability per option, and a confidence. Everything
#   after that is jq: the confidence floor (0.6 on the answer confidence, or a
#   rule's declared `min_confidence` on that rule's probability, falling to the
#   most probable other option that clears its own floor), the rule's declared
#   `approval` and `floor`, each profile's declared `provider`, `quota_scope`, and `floor`, the
#   quota rows from ONE quota-axi --json snapshot (schema 5 or 6; each
#   candidate binds to one row through quota_row in
#   bin/fm-quota-axi-lib.sh, so a Pi lane such as openai-codex-work/...
#   reads its own account's row and an expanded provider with no row for the
#   candidate is unmeasured, never blocked), then the optional preferred_provider
#   family restriction before spendPriority ranks the remaining candidates.
#   An eligible but wholly unrankable preferred family escalates rather than
#   authorizing another family.
#   Declared account lists: when the home declares config/claude-accounts or
#   config/codex-accounts, the ambient snapshot describes only one account, so
#   each profile of that runner expands into one candidate per declared entry.
#   Each entry is read once through bin/fm-account-quota-lib.sh (the measurement
#   bin/fm-claude-account-quota.sh and bin/fm-codex-account-quota.sh print),
#   binds to its own row, and takes the same floor, runway, and spendPriority
#   rules as any candidate. An entry that cannot be measured stays eligible and
#   unranked with its reason disclosed. A rule floor on that runner's provider
#   holds when any declared entry clears it. The shared-quota opt-out measures
#   no account, so the account is then chosen separately. Without a list,
#   behavior and output are unchanged.
#   The model never sees quota, catalogs, approvals, preferred_provider,
#   confidence floors, `why`, `facts`, or `use`. With no rules, it returns a non-clear
#   result so firstmate keeps using the existing intake.
#   Declared job facts (bin/fm-dispatch-facts-lib.sh reads the brief lines;
#   docs/configuration.md "Declared job facts" owns the contract): a rule a
#   declared `not:` fact excludes is left out of the options; when the
#   declared facts name exactly one rule through its `facts` list, that rule
#   is taken without reading Jev's answer or applying a confidence floor, and
#   its approval, floor, quota choice, and the never-send check apply as for
#   any rule. Jev is still asked, and a failed or malformed answer is kept
#   beside the settled rule instead of ending as an error. A "Review of:" job
#   is looked up in this home's dispatch record ($FM_DATA_OVERRIDE, else
#   $FM_HOME/data) and, for a PR URL, this home's task state
#   ($FM_STATE_OVERRIDE, else $FM_HOME/state).
#   The same request also asks a shadow `tier` Choice question (light,
#   standard, strong); its answer is written only to the dispatch record and
#   nothing here reads it. The rule-only request passes the never-send check
#   first; the tier question is added only when its fixed text passes too. A
#   provider answering 400 or 422 to the two-question request gets the
#   rule-only request once. An absent or malformed tier answer is recorded as
#   such.
#   Tier table: when the rules file declares `tiers`, a job that resolves to
#   `default` (no rule matched, or a rule floor fell through) takes the
#   profiles of the tier picked from that answer instead of `default`: light
#   only when light's probability is 0.8 or more AND the brief names a
#   checkable failure, strong when Jev picks it at the confidence floor or
#   above, otherwise standard, including an absent or malformed answer. Jev
#   never picks top. The family within the tier is chosen exactly as for any
#   profile array below. docs/configuration.md "Worker tiers" owns the table,
#   the checkable-failure line, and the step up.
#
# Tier mode: --tier <name> resolves that tier's profiles through the same
#   quota-aware choice, with no brief and no model request, for a step up
#   (bin/fm-tier.sh). It writes no task record and no dispatch record. top
#   always escalates, because the captain approves each top job.
#
# Shared-quota opt-out: an optional top-level "shared_quota": true in the
#   rules file declares this home draws every provider's usage from one single
#   shared budget, so per-provider quota rows do not describe what is left.
#   With it set, this tool makes no quota-axi call, applies no quota floor or
#   runway gate, ranks nothing by spendPriority, and resolves the matched
#   rule's `use` profiles in declared order; preferred_provider still narrows
#   the pool; declared order then picks within it. Every candidate line still
#   prints, stating quota ranking is off by home declaration. Without the
#   setting, behavior is unchanged. The declared value must be a boolean;
#   anything else is an actionable configuration error.
#   docs/configuration.md "Crew dispatch profiles" owns the declared fields and
#   "Typed dispatch resolution" owns this tool's operator contract.
#
# Never-send check: when the optional $FM_HOME/config/dispatch-never-send list
#   exists, the endpoint URL and every string value of the final
#   provider-specific request body (and of any JSON text a string carries) are
#   checked against it before the POST. Each non-blank, non-# line is a literal matched
#   case-insensitively, with surrounding whitespace trimmed and every run of
#   whitespace, on both sides, treated as one space. A match, or a list that
#   is not a readable regular file, prints one
#   "dispatch-resolve: off (...; nothing sent)" line on stderr naming at most
#   the list line number, never its value, prints nothing on stdout, and exits
#   0 with no network or quota call, exactly like the absent-key off path.
#
# Output (stdout, TOON-style block):
#   dispatch-resolve:
#     status: clear | ambiguous | escalate | error
#     model/latency_ms/tokens, rule (when excerpt) and confidence, probabilities
#     model/latency_ms/tokens, rule, and probabilities are absent when a
#       declared fact settled the rule and Jev gave no valid answer
#     fallback: <runner-up rule taken when the picked rule missed its own floor>
#     facts: <declared fact names>      excluded: <rules a not: fact left out>
#     fact: <fact> -> <rule> (<when excerpt>)   (a declared fact settled the rule)
#     facts_note: <why declared facts settled nothing>
#     jev: <Jev failure kept beside a settled fact>
#     tier: <tier> (<why>)   (a job resolved through the tier table)
#     reason: <why the status is not clear, or the fact that settled a clear one>
#     preferred_provider: <family and preference or fallback decision, when applied>
#     candidate: <harness>:<model> provider=.. [account=<entry>] scope=.. remaining=..% spendPriority=.. runway=.. -> eligible | eligible, unranked: <reason> | not eligible: <reason>
#        (a declared account whose number was not checked live adds "; uncertainty: <why>" without changing its verdict)
#        (with the shared-quota opt-out: <harness>:<model> provider=.. -> eligible (quota ranking off: home declares a single shared quota))
#     profile: --harness <h> [--model <m>] [--effort <e>] [--account <entry>]     (status clear only)
#        (--account only when the chosen runner declares an account list; pass it to fm-spawn.sh)
#   Task record: for <data>/<id>/brief.md, where <data> is FM_DATA_OVERRIDE,
#   else $FM_HOME/data, every run first removes
#   <data>/<id>/dispatch-resolution.json, then every outcome except exit 2 writes
#   {"task", "status" (clear, ambiguous, escalate, error, or off), "profile",
#   "tier", "source"} there; profile holds harness, model, and effort on clear and is null
#   otherwise, tier names the tier the job resolved through, or null, and source
#   names where a clear profile came from: the rule (rule_<n>) whose profiles it
#   took, or default, including a rule whose floor fell through to the default
#   profiles; null otherwise.
#   fm-spawn.sh reads it as the task's dispatch decision.
#   Dispatch record: for the same task briefs, every outcome except exit 2 also
#   appends one dispatch.resolved line to <data>/dispatch-record.jsonl
#   (bin/fm-dispatch-record-lib.sh; fields in docs/configuration.md "Dispatch
#   record"). It never holds the brief text, a key, or a provider error body,
#   and holds the project name only once the request passed the never-send
#   check. A failed append prints one stderr line and changes nothing else.
#   clear     -> pass the profile line to fm-spawn.sh unless you state a reason to override
#   ambiguous -> confidence below the floor; decide as today from the probabilities
#   escalate  -> the rule requires captain approval, no candidate is rankable, or a genuine tie
#   error     -> API, network, response, quota-axi, or declared credential source failure; decide as today
#   Every outcome exits 0 so an intake is never blocked by this tool.
#   Exit 2 only for a usage or configuration error (unreadable brief, an
#   existing unreadable rules file, malformed rules, a malformed or unreadable
#   declared account list, an unreadable or invalid
#   credential source declaration, missing jq, an unknown provider, a selected
#   non-typesafe provider without a model, an invalid TYPESAFE_BASE, or systemone
#   without a valid base URL), which is actionable, never selected around.
#   The capability probe is the one other exit: 1 for an unsupported source.
#
# Environment:
#   FM_DISPATCH_PROVIDER, FM_DISPATCH_MODEL, FM_DISPATCH_BASE_URL,
#   FM_DISPATCH_API_KEY, TYPESAFE_API_KEY, TYPESAFE_BASE, OPENROUTER_API_KEY, and
#   OPENAI_API_KEY are read from the environment or $FM_HOME/.env.
#
# Authority: this tool never replaces firstmate's judgment, quota-array-dispatch,
#   the captain-approval gate, or fm-spawn.sh validation; it publishes one
#   inspectable answer plus every candidate's evidence, in code.
set -u

# Resolve without children so keys are unexported before any helper executes.
case ${BASH_SOURCE[0]} in
  */*) SCRIPT_DIR=${BASH_SOURCE[0]%/*} ;;
  *) SCRIPT_DIR=. ;;
esac
# shellcheck source=bin/fm-jev-client-lib.sh
. "$SCRIPT_DIR/fm-jev-client-lib.sh"
SCRIPT_DIR="$(cd "$SCRIPT_DIR" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-env-lib.sh
. "$SCRIPT_DIR/fm-env-lib.sh"
# shellcheck source=bin/fm-timing-lib.sh
. "$SCRIPT_DIR/fm-timing-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-credential-source-lib.sh
. "$SCRIPT_DIR/fm-credential-source-lib.sh"
# shellcheck source=bin/fm-dispatch-record-lib.sh
. "$SCRIPT_DIR/fm-dispatch-record-lib.sh"
# shellcheck source=bin/fm-tier-lib.sh
. "$SCRIPT_DIR/fm-tier-lib.sh"
# shellcheck source=bin/fm-dispatch-facts-lib.sh
. "$SCRIPT_DIR/fm-dispatch-facts-lib.sh"
# shellcheck source=bin/fm-account-quota-lib.sh
. "$SCRIPT_DIR/fm-account-quota-lib.sh"

CONFIDENCE_FLOOR=0.6
DEFAULT_WHEN="No listed rule applies to this task."
SCOUT_CONTRACT_LINE='This is a SCOUT task: the deliverable is a written report, not a PR.'
# Shadow tier question (docs/configuration.md "Dispatch record"): asked in the
# same request, recorded only, never read by the resolution below.
TIER_INSTRUCTIONS="Which ONE worker tier fits \`task\` (read \`task.brief\` and \`task.project\`)? Each option says what that tier covers and what belongs in another tier."
TIER_LIGHT="Wording, docs, renames, one-line config, a written runbook step, or a fix whose cause and place are already known, and only when tests, a required check, or the runbook can show that it failed. Work whose cause is unknown, that needs design choices, or that has no check able to show failure belongs in standard or strong."
TIER_STANDARD="Ordinary features, known-cause fixes across a few files, reports, reviews against a written spec, and turn-on-and-watch runs. A small edit that a check can show failed belongs in light; spec builds where a mistake can corrupt data, hard diagnosis, and hard design belong in strong."
TIER_STRONG="Spec builds where a mistake can corrupt data, hard diagnosis, and hard design. Ordinary features, known-cause fixes, reports, and reviews against a written spec belong in standard; small edits that a check can show failed belong in light."

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
record_task() {
  [ -n "$TASK_RECORD" ] || return 0
  if ! { jq -cn --arg task "$TASK_ID" --arg status "$1" --argjson profile "${2:-null}" --argjson tier "${3:-null}" \
      --arg source "${4:-}" \
      '{task: $task, status: $status, profile: $profile, tier: $tier, source: (if $source == "" then null else $source end)}' > "$TASK_RECORD.tmp.$$" \
      && mv -f -- "$TASK_RECORD.tmp.$$" "$TASK_RECORD"; } 2>/dev/null; then
    rm -f -- "$TASK_RECORD.tmp.$$"
    echo "dispatch-resolve: could not write $TASK_RECORD" >&2
    return 1
  fi
}
# Append this run to the per-dispatch record (bin/fm-dispatch-record-lib.sh),
# once, for a task brief only. It holds what was sent or decided, never the
# brief text, a key, or a provider error body; the project name is kept only
# once the request passed the never-send check. A failed append changes nothing.
RESP_OK=0 RESULT='' PROJECT_SENT=0 TIER_NOTE='not asked' TIER_ANSWER=null DISPATCH_LOGGED=0 CHECKABLE=''
DECLARED_FACTS='[]' EXCLUDED_RULES='[]' FACT_RULE='' FACT_NAME='' FACTS_NOTE='' REVIEW_OF='' BUILDER=null JEV_ERROR=''
dispatch_log() {  # <status> [<reason>]
  local status=$1 reason=${2-} kind=ship resp=null result=null rules=null record
  [ -n "$TASK_ID" ] && [ -n "$data_dir" ] && [ "$DISPATCH_LOGGED" = 0 ] || return 0
  DISPATCH_LOGGED=1
  command -v jq >/dev/null 2>&1 || return 0
  if [ -r "$BRIEF" ] && grep -qxF "$SCOUT_CONTRACT_LINE" "$BRIEF" 2>/dev/null; then kind=scout; fi
  if [ "$RESP_OK" = 1 ]; then
    resp=$(jq -c '{model: (if (.model | type) == "string" then .model else null end), rule: .answers.rule,
      usage: (.usage // null)}' "$RESP_FILE" 2>/dev/null) || resp=null
  fi
  [ -z "$RESULT" ] || result=$(jq -c . <<<"$RESULT" 2>/dev/null) || result=null
  [ -n "$result" ] || result=null
  if [ -n "$RULES" ] && [ -r "$RULES" ]; then
    rules=$(jq -c '[(.rules // [])[] | .when]' "$RULES" 2>/dev/null) || rules=null
  fi
  record=$(jq -cn --arg task "$TASK_ID" --arg kind "$kind" --arg status "$status" --arg reason "$reason" \
    --arg project "$PROJECT" --argjson sent "$PROJECT_SENT" \
    --arg provider "${DISPATCH_PROVIDER:-}" --arg model "${DISPATCH_MODEL:-}" \
    --argjson resp "${resp:-null}" --argjson result "$result" --argjson whens "${rules:-null}" \
    --argjson tier "$TIER_ANSWER" --arg tier_note "$TIER_NOTE" --arg checkable "$CHECKABLE" \
    --argjson declared "${DECLARED_FACTS:-[]}" --argjson excluded "${EXCLUDED_RULES:-[]}" \
    --arg fact_rule "${FACT_RULE:-}" --arg fact_name "${FACT_NAME:-}" --arg facts_note "${FACTS_NOTE:-}" \
    --arg review_of "${REVIEW_OF:-}" --argjson builder "${BUILDER:-null}" --arg jev_error "${JEV_ERROR%%:*}" '
    def opt($v): if $v == "" then null else $v end;
    (if $status != "off" and $fact_rule != "" then $fact_rule else null end) as $fact_rule |
    ($result.chosen_rule // $fact_rule // $resp.rule.choice // null) as $rule |
    {event: "dispatch.resolved", task: $task, kind: $kind,
     project: (if $sent == 1 then opt($project) else null end),
     status: $status,
     reason: (opt($reason) // $result.reason // null),
     note: ($result.note // null),
     provider: opt($provider), requested_model: opt($model),
     jev_model: ($resp.model // null),
     latency_ms: ($result.latency_ms // null), tokens: ($resp.usage // null),
     rule: $rule,
     rule_when: (if ($rule | type) == "string" and ($rule | test("^rule_[1-9][0-9]*$")) and ($whens | type) == "array"
       then $whens[($rule | ltrimstr("rule_") | tonumber) - 1] // null
       elif $rule == "default" then "default" else null end),
     picked_rule: ($resp.rule.choice // null),
     confidence: ($resp.rule.confidence // null),
     probabilities: ($resp.rule.probabilities // null),
     profile: (if $result.chosen then $result.chosen.profile | {harness, model: (.model // null), effort: (.effort // null)} else null end),
     shadow_tier: $tier,
     shadow_tier_note: opt($tier_note),
     tier: ($result.tier // null), tier_reason: ($result.tier_why // null),
     checkable_failure: opt($checkable),
     decided_by: (if $fact_rule != null then "fact" elif $resp != null then "jev" else null end),
     declared_facts: $declared, excluded_rules: $excluded,
     fact: (if $fact_rule != null then opt($fact_name) else null end),
     facts_note: opt($facts_note),
     review_of: (if $sent == 1 then opt($review_of) else null end),
     builder: (if $sent == 1 then $builder else null end),
     jev_error: opt($jev_error)}') || return 0
  fm_dispatch_record_append "$data_dir" "$record" \
    || echo "dispatch-resolve: could not append to $(fm_dispatch_record_path "$data_dir")" >&2
  return 0
}
resolver_off() {
  echo "dispatch-resolve: off ($1)" >&2
  record_task off || true
  dispatch_log off "$1"
  exit 0
}
no_rules() {
  record_task escalate || true
  dispatch_log escalate "no rules to match"
  printf 'dispatch-resolve:\n  status: escalate\n  reason: no rules to match\n'
  exit 0
}
emit_error() {
  local reason=$1
  record_task error || true
  # Keep only the reason's lead: an http failure's tail is the provider's body.
  dispatch_log error "${reason%%:*}"
  echo "dispatch-resolve: error ($reason)" >&2
  printf 'dispatch-resolve:\n  status: error\n  reason: %s\n' "$reason"
  exit 0
}
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

BRIEF='' PROJECT='' RULES_PATH="$CONFIG/crew-dispatch.json" RULES='' TIER_MODE=''
NEVER_SEND_PATH="$CONFIG/dispatch-never-send"
CRED_PATH="$CONFIG/dispatch-credential-sources.json"
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || die "--project needs a value"; PROJECT=$2; shift 2 ;;
    --tier) [ $# -ge 2 ] || die "--tier needs a value"; TIER_MODE=$2; shift 2 ;;
    --supports-credential-source)
      [ $# -ge 2 ] || die "--supports-credential-source needs a value"
      if fm_credsrc_supported "$2"; then echo supported; exit 0; fi
      echo unsupported; exit 1 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$BRIEF" ] || die "one brief file only"; BRIEF=$1; shift ;;
  esac
done
TASK_ID='' TASK_RECORD=''
# Matched against the same data directory fm-brief.sh and fm-spawn.sh use, so a
# FM_DATA_OVERRIDE home records where fm-spawn.sh reads.
task_dir=$(CDPATH='' cd -- "$(dirname -- "$BRIEF")" 2>/dev/null && pwd -P) || task_dir=''
data_dir=$(CDPATH='' cd -- "${FM_DATA_OVERRIDE:-$FM_HOME/data}" 2>/dev/null && pwd -P) || data_dir=''
if [ "$(basename -- "$BRIEF")" = brief.md ] && [ -n "$task_dir" ] && [ -n "$data_dir" ] \
  && [ "$(dirname -- "$task_dir")" = "$data_dir" ]; then
  TASK_ID=$(basename -- "$task_dir")
  TASK_RECORD="$task_dir/dispatch-resolution.json"
  if [ -e "$TASK_RECORD" ] || [ -L "$TASK_RECORD" ]; then
    rm -f -- "$TASK_RECORD" || die "could not clear the previous dispatch resolution: $TASK_RECORD"
  fi
fi

# Shared provider/key gate, also used by the memory-write check. Tier mode
# sends no model request, so it needs no provider or key.
jev_off() { resolver_off "$1"; }
if [ -n "$TIER_MODE" ]; then
  [ -z "$BRIEF" ] && [ -z "$PROJECT" ] || die "--tier takes no brief file or --project"
  case "$TIER_MODE" in light|standard|strong|top) ;; *) die "unknown tier: $TIER_MODE (light, standard, strong, or top)" ;; esac
  [ -e "$RULES_PATH" ] || [ -L "$RULES_PATH" ] || die "no rules file, so no tier table: $RULES_PATH"
else
  fm_jev_configure
fi

# ---- inputs --------------------------------------------------------------------
if [ -z "$TIER_MODE" ]; then
  [ -n "$BRIEF" ] || die "brief file required (see --help)"
  [ -r "$BRIEF" ] || die "brief file not readable: $BRIEF"
  [ -e "$RULES_PATH" ] || [ -L "$RULES_PATH" ] || no_rules
fi
[ -r "$RULES_PATH" ] || die "rules file not readable: $RULES_PATH"
command -v jq >/dev/null 2>&1 || die "jq required"
RULES=$(mktemp) || die "mktemp failed"
trap 'rm -f "$RULES"' EXIT
cp "$RULES_PATH" "$RULES" || die "could not snapshot rules file: $RULES_PATH"
chmod 400 "$RULES" || die "could not protect rules snapshot"
VERIFIED_HARNESSES=$(fm_control_harnesses | jq -Rsc 'split("\n") | map(select(length > 0))')

# The fields this tool consumes must be well formed; bootstrap owns the wider
# schema diagnostic, but an intake never selects around a malformed file.
rules_err=$(jq -r --argjson verified_harnesses "$VERIFIED_HARNESSES" --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" "$FM_TIER_JQ$FM_FACTS_JQ"'
  def verified($h): $verified_harnesses | index($h);
  def provider_id($p): ($p | type) == "string" and ($p | test($provider_re));
  def effort_ok($h; $m; $e):
    if $e == null then true
    elif ($e | type) != "string" then false
    elif $e == "ultra" then (($h == "pi" or $h == "pi-signed") and (($m | type) == "string") and ($m | startswith("codex-native/")) and ($m | length) > 13)
    elif $h == "claude" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "codex" then ((["low","medium","high","xhigh"] | index($e)) != null or ($e == "max" and $m == "gpt-5.6-luna"))
    elif $h == "grok" or $h == "agy" then (["low","medium","high"] | index($e)) != null
    elif $h == "pi" or $h == "pi-signed" or $h == "omp" or $h == "muse" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "rovo" then (["low","medium","high","max"] | index($e)) != null
    elif $h == "opencode" or $h == "kimi" or $h == "cursor" then false
    else true end;
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def floor_bad($f; $need_provider):
    ($f | type) != "object"
    or (($f.scope | type) != "string") or (($f.scope | length) == 0)
    or (($f.min_percent | type) != "number") or ($f.min_percent < 0) or ($f.min_percent > 100)
    or (if $need_provider
        then (provider_id($f.provider) | not)
        else ($f | has("provider"))
        end);
  def profile_bad($p):
    ($p | type) != "object"
    or (($p.harness | type) != "string") or (($p.harness | length) == 0)
    or ($p | has("model") and ((.model | type) != "string" or (.model | length) == 0))
    or ($p | has("effort") and ((.effort | type) != "string" or (.effort | length) == 0))
    or ($p | has("provider") and (provider_id(.provider) | not))
    or ($p | has("floor") and floor_bad(.floor; false));
  def duplicate_profiles($items):
    ($items | map([.harness, (.model // null), (.effort // null)] | @json)) as $keys
    | ($keys | length) != ($keys | unique | length);
  if type != "object" then "top-level value must be an object"
  elif has("preferred_provider") and (provider_id(.preferred_provider) | not) then "preferred_provider must be a lowercase provider ID (for example codex)"
  elif has("rules") and (.rules | type) != "array" then "rules must be an array"
  elif any((.rules // [])[]; type != "object") then "each rule must be an object"
  elif any((.rules // [])[]; (.when | type) != "string" or (.when | length) == 0) then "each rule needs non-empty when"
  elif any((.rules // [])[]; (profiles(.use) | length) == 0) then "each rule needs at least one use profile"
  elif any((.rules // [])[]; has("approval") and .approval != "captain") then "approval must be \"captain\" when present"
  elif any((.rules // [])[]; has("min_confidence") and ((.min_confidence | type) != "number" or .min_confidence < 0 or .min_confidence > 1)) then "min_confidence must be a number from 0 through 1 when present"
  elif any((.rules // [])[]; has("select") and ((.select | type) != "string" or (.select | length) == 0)) then "select must be a non-empty string"
  elif any((.rules // [])[]; has("select") and .select != "quota-balanced") then
    "unknown select: " + ([.rules[] | select(has("select") and .select != "quota-balanced") | .select] | unique | join(", "))
  elif has("shared_quota") and (.shared_quota | type) != "boolean" then "shared_quota must be true or false when present"
  elif (fm_facts_err // "") != "" then fm_facts_err
  elif any((.rules // [])[]; has("floor") and floor_bad(.floor; true)) then "rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\\z"
  elif any((.rules // [])[] | profiles(.use)[]; type == "object" and has("quota_scope") and ((.quota_scope | type) != "string" or (.quota_scope | length) == 0)) then "each use profile quota_scope must be a non-empty string when present"
  elif any((.rules // [])[] | profiles(.use)[]; profile_bad(.)) then "each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif any((.rules // [])[]; duplicate_profiles(profiles(.use))) then "each rule use must not contain duplicate harness, model, and effort profiles"
  elif any((.rules // [])[] | profiles(.use)[]; (verified(.harness) | not)) then "each use profile must name a verified harness"
  elif any((.rules // [])[] | profiles(.use)[]; (effort_ok(.harness; .model; .effort) | not)) then "each use profile effort must be supported by its harness and model"
  elif has("default") and (profiles(.default) | length) == 0 then "default must be a profile object or non-empty profile array"
  elif has("default") and any(profiles(.default)[]; type == "object" and has("quota_scope") and ((.quota_scope | type) != "string" or (.quota_scope | length) == 0)) then "each default profile quota_scope must be a non-empty string when present"
  elif has("default") and any(profiles(.default)[]; profile_bad(.)) then "each default profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif has("default") and duplicate_profiles(profiles(.default)) then "default must not contain duplicate harness, model, and effort profiles"
  elif has("default") and any(profiles(.default)[]; (verified(.harness) | not)) then "each default profile must name a verified harness"
  elif has("default") and any(profiles(.default)[]; (effort_ok(.harness; .model; .effort) | not)) then "each default profile effort must be supported by its harness and model"
  elif (fm_tier_err // "") != "" then fm_tier_err
  elif any(fm_tier_profiles[]; profile_bad(.)) then "each tier profile needs harness, model, and effort; floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif any(fm_tier_profiles[]; (verified(.harness) | not)) then "each tier profile must name a verified harness"
  elif any(fm_tier_profiles[]; (effort_ok(.harness; .model; .effort) | not)) then "each tier profile effort must be supported by its harness and model"
  else empty end
' "$RULES" 2>/dev/null) || die "malformed rules file: $RULES_PATH (not JSON)"
[ -z "$rules_err" ] || die "malformed rules file: $RULES_PATH - $rules_err"

missing_provider=$(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ((.rules // [])[] | profiles(.use)[] | select(has("provider") | not) | "use\t\(.harness)"),
  (profiles(.default // null)[] | select(has("provider") | not) | "default\t\(.harness)"),
  ((.tiers // {})[] | profiles(.use)[] | select(has("provider") | not) | "tier\t\(.harness)")
' "$RULES" | while IFS=$'\t' read -r location harness; do
  if ! fm_quota_single_provider_for_harness "$harness" >/dev/null; then
    printf '%s\t%s\n' "$location" "$harness"
  fi
done)
if [ -n "$missing_provider" ]; then
  missing_provider_detail=''
  while IFS=$'\t' read -r location harness; do
    missing_provider_detail="${missing_provider_detail:+$missing_provider_detail; }$location profiles whose harness lacks one authoritative provider family require provider: $harness"
  done <<< "$missing_provider"
  die "malformed rules file: $RULES_PATH - $missing_provider_detail"
fi

# ---- harness -> provider map, from the single owner in fm-quota-axi-lib.sh -----
PMAP='{}'
while IFS= read -r h; do
  [ -n "$h" ] || continue
  p=$(fm_quota_single_provider_for_harness "$h" 2>/dev/null) || p=''
  PMAP=$(jq -c --arg h "$h" --arg p "$p" '. + {($h): (if $p == "" then null else $p end)}' <<<"$PMAP")
done < <(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ([((.rules // [])[]) | profiles(.use)[]] + profiles(.default // null) + [(.tiers // {})[] | profiles(.use)[]])
  | map(.harness) | unique | .[]' "$RULES")

# Declared account lists are config, so a refused list exits before anything is
# sent; the per-account quota reads wait for the model answer below. Only a
# runner that a profile or a rule floor names is read, and the shared-quota
# opt-out measures nothing, so it validates no list either.
SHARED_QUOTA=$(jq -r '.shared_quota // false' "$RULES" 2>/dev/null) || SHARED_QUOTA=false
DECLARED_RUNNERS=''
if [ "$SHARED_QUOTA" != true ]; then
  for runner in claude codex; do
    runner_provider=$(fm_quota_single_provider_for_harness "$runner") || continue
    jq -e --arg h "$runner" --arg p "$runner_provider" '
      def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
      any(([((.rules // [])[]) | profiles(.use)[]] + profiles(.default // null) + [(.tiers // {})[] | profiles(.use)[]])[]; .harness == $h)
      or any((.rules // [])[]; (.floor.provider // "") == $p)' "$RULES" >/dev/null 2>&1 || continue
    listed=$(fm_worker_account_list "$runner" "$CONFIG") || die "declared account list refused (see above)"
    [ -z "$listed" ] || DECLARED_RUNNERS="$DECLARED_RUNNERS $runner"
  done
fi

take_account_readings() {
  # ---- declared account lists: one reading per declared entry -----------------------
  # A runner whose home declares config/claude-accounts or config/codex-accounts
  # is measured account by account through the shared per-account read, because
  # the one snapshot above describes only the ambient account. ACCOUNTS becomes
  # {<harness>: {provider, entries: [{account, root, snapshot | error}]}} for each
  # such runner that a profile or a rule floor in the rules file names, and stays
  # {} otherwise, which leaves every candidate bound to the one snapshot. The
  # shared-quota opt-out measures nothing, so it measures no account either.
  printf '{}\n' > "$ACCOUNTS"
  if [ "$SQ" != true ]; then
    for runner in $DECLARED_RUNNERS; do
      runner_provider=$(fm_quota_single_provider_for_harness "$runner")
      fm_account_quota_measure "$runner" "$CONFIG" > "$ACCOUNT_READS"; rc=$?
      [ "$rc" -eq 0 ] || die "could not measure the declared $runner accounts (exit $rc)"
      jq -c --arg h "$runner" --arg p "$runner_provider" --slurpfile entries "$ACCOUNT_READS" \
        --argjson stale "$FM_ACCOUNT_QUOTA_STALE_SECONDS" '
        . + {($h): {provider: $p, entries: ($entries | map(
          if .refreshed != null and (now - .refreshed) > $stale then
            del(.snapshot) + {error: "usage snapshot is stale (\(((now - .refreshed) / 60) | floor)m old)"}
          else . end))}}' "$ACCOUNTS" > "$ACCOUNTS.tmp" \
        || die "could not record the declared $runner accounts"
      mv -f -- "$ACCOUNTS.tmp" "$ACCOUNTS" || die "could not record the declared $runner accounts"
    done
  fi
}

# ---- quota evidence: one quota-axi --json snapshot, skipped entirely under the
# ---- shared-quota opt-out (a stub keeps the slurpfile contract intact) ---------
take_quota_snapshot() {
  SQ=false
  if [ "$SHARED_QUOTA" = true ]; then
    printf '{"providers":[]}\n' > "$QUOTA"
    SQ=true
  else
    command -v quota-axi >/dev/null 2>&1 || emit_error "quota-axi not installed"
    quota-axi --json > "$QUOTA" 2>/dev/null || emit_error "quota-axi --json failed"
    fm_quota_json_valid < "$QUOTA" || emit_error "quota-axi --json returned an invalid snapshot"
  fi
}

# The candidate evaluation and the quota-aware choice among a profile array,
# shared by the rule resolution and tier mode so there is one chooser.
# shellcheck disable=SC2016  # jq program text, not shell expansion
RESOLVE_DEFS_JQ='
  ($rules[0]) as $cfg | ($quota[0]) as $q |
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  # A candidate carrying an account binds to that declared account'"'"'s own
  # reading (one root, so its first row of the provider); every other candidate
  # binds to the one snapshot through quota_row.
  def entry_of($c): if ($c.account // null) == null then null
    else (($accts[0][$c.harness].entries // []) | map(select(.account == $c.account)) | .[0]) end;
  def prov($c; $p; $lane):
    if ($c.account // null) != null then ((entry_of($c).snapshot.providers // []) | map(select(.provider == $p)) | .[0])
    else quota_row($q; $p; $lane) end;
  def rows($c; $p; $lane): (prov($c; $p; $lane) | .quotaSemantics.effectiveAvailability // []);
  def bare($m): ($m | split("/") | last);
  def provider_of($c): ($c.provider // $pmap[$c.harness] // null);
  def lane_of($c): quota_lane($c.harness; $c.model);
  def measured($c; $p; $lane):
    (prov($c; $p; $lane) != null and (["known", "partial"] | index(prov($c; $p; $lane).quotaSemantics.status)) != null);
  def applicable($c; $p; $lane; $m; $qs):
    (bare($m)) as $bare |
    [rows($c; $p; $lane)[] | select(
      .scope == "all_models" or .scope == "all_products" or
      ($m != "" and (.scope == ("model:" + $bare) or .scope == ("product:" + $bare))) or
      ($qs != null and .scope == $qs)
    )];
  def floor_state($f; $c; $p; $lane):
    if $f == null then "none"
    elif prov($c; $p; $lane) == null or (measured($c; $p; $lane) | not) then "unknown"
    else [rows($c; $p; $lane)[] | select(.scope == $f.scope)] as $matches
      | if ($matches | length) == 0 or any($matches[]; .status != "known") then "unknown"
        elif any($matches[]; .effectivePercentRemaining < $f.min_percent) then "below"
        else "ok"
        end
    end;
  def evidence($rows):
    $rows | map({scope, status, pct: (.effectivePercentRemaining // null), runway: (.runway.status // null), spendPriority: (.selection.spendPriority // null)});
  def evaluate($c):
    (provider_of($c)) as $p | (lane_of($c)) as $lane |
    if $sq then
      {profile: $c, provider: $p, eligible: true, sq: true, reason: "ok"}
    elif $p == null then {profile: $c, eligible: false, reason: "no provider family for harness \($c.harness); declare provider on the profile"}
    elif prov($c; $p; $lane) == null then
      {profile: $c, provider: $p, eligible: true, unranked: true,
       reason: (if ($c.account // null) != null
                then "account \($c.account) not measured: \(entry_of($c).error // "no \($p) quota row")"
                elif any($q.providers[]; .provider == $p)
                then "provider \($p) has no quota row for account \(if $lane == "" then "default" else $lane end)"
                else "provider \($p) not in the quota snapshot" end)}
    else
      (applicable($c; $p; $lane; ($c.model // ""); ($c.quota_scope // null))) as $rows |
      (evidence($rows)) as $bounds |
      (floor_state($c.floor; $c; $p; $lane)) as $profile_floor_state |
      if any($rows[]; (.runway.status // "") == "exhausted_now") then
        ($rows | map(select((.runway.status // "") == "exhausted_now")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: ($bad.effectivePercentRemaining // null), runway: $bad.runway.status, eligible: false, reason: "runway exhausted_now at \($bad.scope)"}
      elif any($rows[]; .status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0) then
        ($rows | map(select(.status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0)) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: false, reason: "0% remaining at \($bad.scope)"}
      elif $profile_floor_state == "below" then
        ([rows($c; $p; $lane)[] | select(
          .scope == $c.floor.scope and
          .effectivePercentRemaining < $c.floor.min_percent
        )] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($floor_row.scope // $c.floor.scope), pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: false, reason: "profile floor \($c.floor.scope) below \($c.floor.min_percent)%"}
      elif (measured($c; $p; $lane) | not) then
        ($rows | first) as $row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($row.scope // null), pct: ($row.effectivePercentRemaining // null), runway: ($row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "provider \($p) unmeasured (\(prov($c; $p; $lane).quotaSemantics.status))"}
      elif ($c.quota_scope != null and (any($rows[]; .scope == $c.quota_scope) | not)) then
        {profile: $c, provider: $p, bounds: $bounds, scope: $c.quota_scope, eligible: true, unranked: true, unknown: true, reason: "declared quota_scope \($c.quota_scope) has no quota row for provider \($p): not rankable"}
      elif ($rows | length) == 0 then
        {profile: $c, provider: $p, bounds: $bounds, eligible: true, unranked: true, unknown: true, reason: "no applicable quota row for provider \($p)"}
      elif $profile_floor_state == "unknown" then
        ([rows($c; $p; $lane)[] | select(.scope == $c.floor.scope)] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: $c.floor.scope, pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "profile floor \($c.floor.scope) is unverifiable: not rankable"}
      elif any($rows[]; .status != "known") then
        ($rows | map(select(.status != "known")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, eligible: true, unranked: true, unknown: true, reason: "quota row \($bad.scope) unknown: not rankable"}
      elif any($rows[]; (.selection.spendPriority | type) != "number") then
        ($rows | map(select((.selection.spendPriority | type) != "number")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: true, unranked: true, reason: "spendPriority missing or non-numeric at \($bad.scope): not rankable"}
      else
        ($rows | min_by(.selection.spendPriority)) as $limiting |
        {profile: $c, provider: $p, bounds: $bounds, scope: $limiting.scope, pct: $limiting.effectivePercentRemaining,
         spendPriority: $limiting.selection.spendPriority, runway: $limiting.runway.status, eligible: true, reason: "ok"}
      end
    end;
  # A runner with a declared account list is one candidate per declared entry.
  def expand($c):
    if ($accts[0][$c.harness] // null) != null then ($accts[0][$c.harness].entries[] | $c + {account: .account})
    else $c end;
  # A declared account read without a live check keeps its verdict and carries
  # the reason, so the uncertainty is shown but never refuses a dispatch.
  def evaluate_all($use): [$use[] | expand(.) | evaluate(.)
    | (entry_of(.profile).uncertain // null) as $u | if $u then . + {uncertain: $u} else . end];
  # A rule floor on a provider whose runner declares accounts holds when any
  # declared account clears it, is below when every one is, and is unverifiable
  # otherwise; any other provider is judged on the one snapshot.
  def rule_floor_state($rule):
    if $rule == null or $rule.floor == null then "none"
    else ([$accts[0] | to_entries[] | select(.value.provider == $rule.floor.provider)] | .[0]) as $runner |
      if $runner == null then floor_state($rule.floor; {}; $rule.floor.provider; "")
      else [$runner.value.entries[] | floor_state($rule.floor; {harness: $runner.key, account: .account}; $rule.floor.provider; "")] as $states |
        if any($states[]; . == "ok") then "ok"
        elif all($states[]; . == "below") then "below"
        else "unknown" end
      end
    end;
  def pick($use; $note):
    ({}) as $ev | (evaluate_all($use)) as $cands |
    ([$cands[] | select(.provider == $cfg.preferred_provider)]) as $family |
    ([$family[] | select(.eligible)]) as $preferred |
    (if ($preferred | length) > 0 then $preferred else $cands end) as $pool |
    ($ev + (if $cfg.preferred_provider == null then {}
      else {preferred_provider: ($cfg.preferred_provider + ": " +
        (if ($family | length) == 0 then "not in matched profiles; preserve the selected rule"
         elif ($preferred | length) > 0 then "prefer eligible family candidates"
         else "fall back; every matched family candidate is ineligible" end))} end)) as $ev |
    ([$pool[] | select(.eligible and ((.unranked // false) | not))]) as $elig |
    ([$cands[] | select(.unranked)]) as $unranked |
    if ($elig | length) == 0 then $ev + {status: "escalate",
      reason: ("no rankable eligible candidate" +
        (if ($preferred | length) > 0 then " in preferred provider \($cfg.preferred_provider); uncertainty does not authorize fallback" else "" end)),
      note: $note, candidates: $cands}
    else
      (if $sq then ($elig | first) else ($elig | max_by(.spendPriority)) end) as $best |
      (if $sq then 1 else ([$elig[] | select(.spendPriority == $best.spendPriority)] | length) end) as $ties |
      if $ties > 1 then $ev + {status: "escalate", reason: "genuine spendPriority tie", note: $note, candidates: $cands}
      else $ev + {status: "clear", note: $note, candidates: $cands, chosen: $best}
        + (if ($unranked | length) > 0 then
             {unranked_note: "\($unranked | length) eligible candidate(s) unranked (\([$unranked[].provider] | unique | join(", ")))"}
           else {} end)
      end
    end;
'

render_text() {
  TEXT=$(jq -r '
  def flat: tostring | gsub("[\t\r\n]"; " ");
  def show($value): ($value // "-") | flat;
  def shell_arg: flat | @sh;
  "dispatch-resolve:",
  "  status: \(.status | flat)",
  (if has("rule") then
    "  model: \(show(.model))   latency_ms: \(show(.latency_ms))   tokens: \(show(.tokens.input_tokens))/\(show(.tokens.output_tokens))",
    "  rule: \(.rule | flat) (\(.rule_when | flat))   confidence: \(.confidence | flat)",
    "  probabilities: \([.probabilities | to_entries[] | "\(.key | flat)=\(.value | flat)"] | join(" "))"
   else empty end),
  (if .fallback then "  fallback: \(.fallback | flat)" else empty end),
  (if .facts then "  facts: \(.facts | map(flat) | join(", "))" else empty end),
  (if .excluded then "  excluded: \(.excluded | map(flat) | join(", ")) (a declared fact rules them out)" else empty end),
  (if .fact then "  fact: \(.fact.name | flat) -> \(.fact.rule | flat) (\(.fact.rule_when | flat))" else empty end),
  (if .facts_note then "  facts_note: \(.facts_note | flat)" else empty end),
  (if .jev_error then "  jev: \(.jev_error | flat); the declared fact decided without it" else empty end),
  (if .tier then "  tier: \(.tier | flat) (\(.tier_why | flat))" else empty end),
  (if .reason then "  reason: \(.reason | flat)" else empty end),
  (if .note then "  note: \(.note | flat)" else empty end),
  (if .preferred_provider then "  preferred_provider: \(.preferred_provider | flat)" else empty end),
  (if .unranked_note then "  note: \(.unranked_note | flat)" else empty end),
  (.candidates[]? | "  candidate: \(.profile.harness | flat):\(show(.profile.model))"
      + (if .provider then "  provider=\(.provider | flat)" else "" end)
      + (if .profile.account then "  account=\(.profile.account | flat)" else "" end)
      + (if .scope then "  scope=\(.scope | flat)  remaining=\(show(.pct))%  spendPriority=\(show(.spendPriority))  runway=\(show(.runway))" else "" end)
      + (if (.bounds // [] | length) > 1 then "  bounds=" + ([.bounds[] | "\(.scope | flat):\(show(.pct))%/\((.runway // .status) | flat)"] | join(",")) else "" end)
      + "  -> " + (if .unranked then "eligible, unranked: \(.reason | flat): disclosed uncertainty" elif .sq then "eligible (quota ranking off: home declares a single shared quota)" elif .eligible then "eligible" else "not eligible: \(.reason | flat)" end)
      + (if .uncertain then "; uncertainty: \(.uncertain | flat)" else "" end)),
  (if .chosen then "  profile: --harness \(.chosen.profile.harness | shell_arg)"
      + (if .chosen.profile.model then " --model \(.chosen.profile.model | shell_arg)" else "" end)
      + (if .chosen.profile.effort then " --effort \(.chosen.profile.effort | shell_arg)" else "" end)
      + (if .chosen.profile.account then " --account \(.chosen.profile.account | shell_arg)" else "" end) else empty end)' <<<"$RESULT") || emit_error "output rendering failed"
}

RESP_FILE=$(mktemp) || die "mktemp failed"
QUOTA=$(mktemp) || { rm -f "$RESP_FILE"; die "mktemp failed"; }
TASK_TEXT=$(mktemp) || { rm -f "$RESP_FILE" "$QUOTA"; die "mktemp failed"; }
SEND_TEXT=$(mktemp) || { rm -f "$RESP_FILE" "$QUOTA" "$TASK_TEXT"; die "mktemp failed"; }
ACCOUNTS=$(mktemp) || { rm -f "$RESP_FILE" "$QUOTA" "$TASK_TEXT" "$SEND_TEXT"; die "mktemp failed"; }
ACCOUNT_READS=$(mktemp) || { rm -f "$RESP_FILE" "$QUOTA" "$TASK_TEXT" "$SEND_TEXT" "$ACCOUNTS"; die "mktemp failed"; }
trap 'rm -f "$RULES" "$RESP_FILE" "$QUOTA" "$TASK_TEXT" "$SEND_TEXT" "$ACCOUNTS" "$ACCOUNTS.tmp" "$ACCOUNT_READS"' EXIT

# ---- tier mode: one named tier's profiles through the same chooser -------------
if [ -n "$TIER_MODE" ]; then
  jq -e --arg tier "$TIER_MODE" '(.tiers | type) == "object" and (.tiers | has($tier))' "$RULES" >/dev/null 2>&1 \
    || die "no $TIER_MODE tier in the tier table: $RULES_PATH"
  take_quota_snapshot
  take_account_readings
  RESULT=$(jq -n --argjson pmap "$PMAP" --argjson sq "$SQ" --arg tier "$TIER_MODE" \
    --slurpfile rules "$RULES" --slurpfile quota "$QUOTA" --slurpfile accts "$ACCOUNTS" "$FM_QUOTA_ROW_JQ$RESOLVE_DEFS_JQ"'
    (profiles($cfg.tiers[$tier].use)) as $use |
    {tier: $tier, tier_why: "tier mode"}
    + (if $tier == "top"
       then {status: "escalate", reason: "the top tier needs the captain'"'"'s approval for each job", candidates: evaluate_all($use)}
       else pick($use; null) end)') || emit_error "resolution failed"
  render_text
  printf '%s\n' "$TEXT"
  exit 0
fi

RULE_COUNT=$(jq -r '(.rules // []) | length' "$RULES")

if [ "$RULE_COUNT" -eq 0 ]; then
  no_rules
fi

# ---- declared job facts (docs/configuration.md "Typed dispatch resolution") ---
# Read from the brief's `## Firstmate spec`, or the whole brief when it has
# none. A fact that names exactly one rule settles it before Jev's answer is
# read; a "not:" fact drops its rules from the question. Jev is still asked.
facts_text() {
  if fm_brief_task_heading_present "$BRIEF" "## Firstmate spec"; then
    fm_brief_task_heading_body "$BRIEF" "## Firstmate spec"
  else
    cat "$BRIEF"
  fi
}
# The builder's provider family: the provider a configured profile with the
# same harness and model declares, else the harness's single provider family.
builder_family() {  # <harness> <model>
  local p
  p=$(jq -r --arg h "$1" --arg m "$2" '
    def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
    [((.rules // [])[] | profiles(.use)[]), profiles(.default // null)[], ((.tiers // {})[] | profiles(.use)[])]
    | map(select(.harness == $h and (.model // "") == $m and (.provider | type) == "string")) | first | .provider // empty' "$RULES" 2>/dev/null) || p=''
  [ -n "$p" ] || p=$(fm_quota_single_provider_for_harness "$1" 2>/dev/null) || return 1
  printf '%s\n' "$p"
}
read_declared_facts() {
  local kind a b built_h='' built_m='' task='' bh='' bm='' src='' family='' facts=()
  while IFS=$'\t' read -r kind a b; do
    case "$kind" in
      review-of) REVIEW_OF=$a ;;
      built-by) built_h=$a built_m=$b ;;
      whole-spec|cause-unknown) facts+=("$kind") ;;
    esac
  done < <(facts_text | fm_facts_read)
  if [ -n "$REVIEW_OF" ]; then
    # This home's dispatch record only: the reviewed job's latest spawn or restart.
    if task=$(fm_facts_review_task "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "${FM_STATE_OVERRIDE:-$FM_HOME/state}" "$REVIEW_OF") \
      && IFS=$'\t' read -r bh bm < <(fm_facts_latest_profile "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$task"); then
      src=record
    elif [ -n "$built_h" ]; then
      bh=$built_h bm=$built_m src=declared
    fi
    if [ -z "$src" ]; then
      FACTS_NOTE="Review of: names no job on this home's dispatch record and no Built by: line, so the review fact is not declared"
    else
      family=$(builder_family "$bh" "$bm") || family=''
      BUILDER=$(jq -cn --arg h "$bh" --arg m "$bm" --arg src "$src" --arg fam "$family" \
        '{harness: $h, model: (if $m == "" then null else $m end), source: $src, family: (if $fam == "" then null else $fam end)}')
      if [ -n "$family" ]; then
        facts+=("review:$family")
      else
        FACTS_NOTE="the builder $bh${bm:+:$bm} has no provider family in the rules file, so the review fact is not declared"
      fi
    fi
  fi
  [ "${#facts[@]}" -eq 0 ] || DECLARED_FACTS=$(printf '%s\n' "${facts[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')
  local state
  state=$(jq -c --argjson declared "$DECLARED_FACTS" --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" "$FM_FACTS_JQ"'
    {excluded: fm_facts_excluded($declared), matched: fm_facts_matched($declared)}' "$RULES" 2>/dev/null) \
    || die "could not apply the declared facts to the rules file: $RULES_PATH"
  EXCLUDED_RULES=$(jq -c .excluded <<<"$state")
  case "$(jq -r '.matched | length' <<<"$state")" in
    0) ;;
    1) FACT_RULE=$(jq -r '.matched[0].rule' <<<"$state") FACT_NAME=$(jq -r '.matched[0].fact' <<<"$state") ;;
    *) FACTS_NOTE="declared facts match more than one rule ($(jq -r '[.matched[] | "\(.rule) by \(.fact)"] | join(", ")' <<<"$state")), so Jev decides" ;;
  esac
}
read_declared_facts


NEVER_SEND_SOFT=0 NEVER_SEND_HIT=0
never_send_off() {
  if [ "$NEVER_SEND_SOFT" = 1 ]; then NEVER_SEND_HIT=1; return 0; fi
  resolver_off "$1; nothing sent"
}

# Send Jev only the task-specific sections bin/fm-brief.sh scaffolds, plus a
# scout tag from the scout contract line; the rest of a scaffolded brief is
# standard boilerplate whose safety language reads as high stakes on every task.
# A brief with neither section goes whole. Ship delivery mode is deliberately
# not sent: live runs showed it pushing routine ship briefs to the top tier.
brief_kind() {
  if grep -qxF "$SCOUT_CONTRACT_LINE" "$BRIEF"; then
    printf 'Brief kind: scout (report only)\n\n'
  fi
}
task_sections() {
  local heading
  for heading in "## Captain's intent" "## Firstmate spec"; do
    fm_brief_task_heading_present "$BRIEF" "$heading" || continue
    printf '%s\n%s\n\n' "$heading" "$(fm_brief_task_heading_body "$BRIEF" "$heading")"
  done
}
SECTIONS=$(task_sections)
if [ -n "$SECTIONS" ]; then
  { brief_kind; printf '%s\n' "$SECTIONS"; } > "$TASK_TEXT" || die "could not read brief: $BRIEF"
else
  cp "$BRIEF" "$TASK_TEXT" || die "could not read brief: $BRIEF"
fi
LAT_MS=null
# jev_failed <reason>: an error outcome, unless a declared fact already settled
# the rule, in which case the failure is kept beside it and resolution goes on.
jev_failed() {
  [ -n "$FACT_RULE" ] || emit_error "$1"
  JEV_ERROR=$1
}
# build_body <0|1>: the provider-specific request, with or without the shadow
# tier question. Without it the body is exactly the rule-only request. A rule
# a declared "not:" fact excludes is left out of the options.
build_body() {
  local with_tier=$1
  REQUEST=$(jq -n --rawfile brief "$TASK_TEXT" --arg project "$PROJECT" --arg model "$DISPATCH_MODEL" \
    --arg none_criterion "$DEFAULT_WHEN" --slurpfile rules "$RULES" --argjson with_tier "$with_tier" \
    --argjson excluded "$EXCLUDED_RULES" \
    --arg tier_instructions "$TIER_INSTRUCTIONS" --arg tier_light "$TIER_LIGHT" \
    --arg tier_standard "$TIER_STANDARD" --arg tier_strong "$TIER_STRONG" '
    ($rules[0]) as $cfg |
    ($cfg.rules | to_entries | map({key: ("rule_" + ((.key + 1) | tostring)), value: .value.when})
      | map(select(.key as $id | any($excluded[]; . == $id) | not)) | from_entries) as $criteria |
    {
      model: $model,
      state: {task: {project: $project, brief: $brief}},
      questions: ({
        rule: {
          type: "choice",
          instructions: "Which ONE dispatch rule best fits `task` (read `task.brief` and `task.project`)? Each option is the rule'"'"'s own matching condition; pick `default` when no rule'"'"'s condition is met, including when a rule'"'"'s own exemption text excludes this task.",
          criteria: ($criteria + {default: $none_criterion})
        }
      } + (if $with_tier == 1 then {
        tier: {
          type: "choice",
          instructions: $tier_instructions,
          criteria: {light: $tier_light, standard: $tier_standard, strong: $tier_strong}
        }
      } else {} end))
    }') || return 1
  # OpenAI's Decisions API takes text input and a named choices array, so the
  # same state and Choice questions are rewritten into its shape.
  if [ "$DISPATCH_PROVIDER" = openai ]; then
    BODY=$(jq -c '{
      model,
      input: (.state | tojson),
      questions: [.questions | to_entries[] | {
        type: "choice", name: .key, instructions: .value.instructions,
        choices: [.value.criteria | to_entries[] | {value: .key, description: .value}]
      }]
    }' <<<"$REQUEST") || return 1
  else
    BODY=$REQUEST
  fi
}
# ask_jev: post the request and check the answer; RESP_OK=1 on a valid answer.
ask_jev() {
  fm_jev_post
  # A provider that rejects the two-question request gets today's rule-only
  # request once, so the tier question can never cost the rule answer.
  if [ "$BODY" != "$RULE_ONLY_BODY" ]; then
    case "$HTTP" in
      400|422)
        TIER_NOTE="request rejected (http $HTTP); retried without the tier question"
        BODY=$RULE_ONLY_BODY
        fm_jev_post ;;
    esac
  fi
  if [ "$HTTP" != 200 ]; then
    if [ "$DISPATCH_PROVIDER" = typesafe ]; then
      jev_failed "http $HTTP after ${LAT_MS} ms: $(head -c 200 "$RESP_FILE" 2>/dev/null | tr '\n' ' ')"
    else
      jev_failed "http $HTTP after ${LAT_MS} ms"
    fi
    return 0
  fi
  # Map an OpenAI answer back to the System One shape the shared validation
  # below checks. A refusal, a missing or duplicated rule answer, or duplicated
  # option values is not a rule Choice answer. Usage is display-only, so it is
  # kept only when both token counts are numeric.
  if [ "$DISPATCH_PROVIDER" = openai ]; then
    if ! jq -e '
      (.answers | type) == "array" and
      (([.answers[] | select(type == "object" and .name == "rule")]) as $rule |
      ($rule | length) == 1 and $rule[0].type == "choice" and
      ($rule[0].probabilities | type) == "array" and
      all($rule[0].probabilities[]; type == "object" and (.value | type) == "string") and
      ($rule[0].probabilities | map(.value) | length) == ($rule[0].probabilities | map(.value) | unique | length))' \
      "$RESP_FILE" >/dev/null 2>&1; then
      jev_failed "response is not a rule Choice answer"
      return 0
    fi
    if ! jq --arg model "$DISPATCH_MODEL" '
      ([.answers[] | select(type == "object" and .name == "rule")][0]) as $a |
      ([.answers[] | select(type == "object" and .name == "tier")]) as $t |
      {
        model: (if (.model | type) == "string" then .model else $model end),
        answers: ({rule: {
          choice: $a.choice, confidence: $a.confidence,
          probabilities: ($a.probabilities | map({key: .value, value: .probability}) | from_entries)
        }} + (if ($t | length) == 0 then {}
          elif ($t | length) > 1 then {tier: "duplicated"}
          else {tier: (try {
            choice: $t[0].choice, confidence: $t[0].confidence,
            probabilities: ($t[0].probabilities | map({key: .value, value: .probability}) | from_entries)
          } catch "unmappable")} end))
      }
      + (if (.usage.input_tokens | type) == "number" and (.usage.output_tokens | type) == "number"
         then {usage: {input_tokens: .usage.input_tokens, output_tokens: .usage.output_tokens}} else {} end)' \
      "$RESP_FILE" > "$RESP_FILE.mapped" 2>/dev/null || ! mv "$RESP_FILE.mapped" "$RESP_FILE"; then
      rm -f "$RESP_FILE.mapped"
      jev_failed "response is not a rule Choice answer"
      return 0
    fi
  fi
  if ! jq -e --slurpfile rules "$RULES" --argjson excluded "$EXCLUDED_RULES" '
    (($rules[0].rules | to_entries | map("rule_" + ((.key + 1) | tostring))
      | map(select(. as $id | any($excluded[]; . == $id) | not))) + ["default"] | sort) as $choices |
    (.answers.rule.choice | type) == "string" and
    (.answers.rule.confidence | type) == "number" and
    .answers.rule.confidence >= 0 and .answers.rule.confidence <= 1 and
    (.answers.rule.probabilities | type) == "object" and
    ((.answers.rule.probabilities | keys | sort) == $choices) and
    all(.answers.rule.probabilities[]; type == "number" and . >= 0 and . <= 1) and
    ((.answers.rule.probabilities | [.[]] | add) as $total | $total >= 0.99 and $total <= 1.01) and
    ((has("usage") | not) or
      ((.usage | type) == "object" and
       (.usage.input_tokens | type) == "number" and
       (.usage.output_tokens | type) == "number"))' \
    "$RESP_FILE" >/dev/null 2>&1; then
    jev_failed "response is not a rule Choice answer"
    return 0
  fi
  RESP_OK=1
}
build_body 0 || emit_error "could not build the request"
# The rule-only request passes exactly today's never-send gate first. The
# shadow tier question is then added only when its fixed text passes too, so
# a list entry that matches it withholds the question, never the request.
never_send_check
PROJECT_SENT=1
RULE_ONLY_BODY=$BODY
if ! command -v curl >/dev/null 2>&1; then
  jev_failed "curl not installed"
else
  if build_body 1; then
    NEVER_SEND_SOFT=1 NEVER_SEND_HIT=0
    never_send_check
    NEVER_SEND_SOFT=0
    if [ "$NEVER_SEND_HIT" = 1 ]; then
      BODY=$RULE_ONLY_BODY TIER_NOTE='withheld by the never-send list'
    else
      TIER_NOTE=asked
    fi
  else
    BODY=$RULE_ONLY_BODY TIER_NOTE='could not build the tier question'
  fi
  ask_jev
fi
# Without a valid answer only a declared fact reached here; the resolution
# below reads no answer then.
[ "$RESP_OK" = 1 ] || printf '{}\n' > "$RESP_FILE"

# ---- tier answer: recorded, and read only for a job that resolves to default
# ---- when the file declares tiers (tier_pick below) ----------------------------
# The same shape checks as the rule answer. Absent or malformed leaves the
# record's shadow_tier null with a note; tier_pick then takes standard.
if [ "$TIER_NOTE" = asked ] && [ "$RESP_OK" = 1 ]; then
  tier_state=$(jq -c '
    (.answers.tier) as $t |
    if (.answers | type) != "object" or (.answers | has("tier") | not) then {note: "absent"}
    elif ($t | type) == "object" and
      ($t.choice | type) == "string" and (["light", "standard", "strong"] | index($t.choice)) != null and
      ($t.confidence | type) == "number" and $t.confidence >= 0 and $t.confidence <= 1 and
      ($t.probabilities | type) == "object" and
      (($t.probabilities | keys) == ["light", "standard", "strong"]) and
      all($t.probabilities[]; type == "number" and . >= 0 and . <= 1) and
      (($t.probabilities | [.[]] | add) as $total | $total >= 0.99 and $total <= 1.01)
    then {answer: {choice: $t.choice, confidence: $t.confidence, probabilities: $t.probabilities}}
    else {note: "malformed"} end' "$RESP_FILE" 2>/dev/null) || tier_state='{"note":"malformed"}'
  TIER_ANSWER=$(jq -c '.answer // null' <<<"$tier_state" 2>/dev/null) || TIER_ANSWER=null
  [ -n "$TIER_ANSWER" ] || TIER_ANSWER=null
  TIER_NOTE=$(jq -r '.note // ""' <<<"$tier_state" 2>/dev/null) || TIER_NOTE=malformed
fi

# ---- checkable failure: the brief's own statement of what shows failure -----
# Read only from the task-specific text sent to the model (the Firstmate spec,
# or the whole brief when it has neither section); only its kind is recorded.
CHECKABLE=$(fm_tier_checkable_failure < "$TASK_TEXT") || CHECKABLE=''

take_quota_snapshot
take_account_readings

# ---- resolution: declared gates + quota evidence + argmax, all in jq ------------
RESULT=$(jq -n --arg floor "$CONFIDENCE_FLOOR" --argjson lat "$LAT_MS" --arg none_criterion "$DEFAULT_WHEN" --argjson pmap "$PMAP" --argjson sq "$SQ" \
  --argjson tier_answer "$TIER_ANSWER" --arg tier_note "$TIER_NOTE" --arg checkable "$CHECKABLE" \
  --argjson resp_ok "$RESP_OK" --arg fact_rule "$FACT_RULE" --arg fact_name "$FACT_NAME" --arg facts_note "$FACTS_NOTE" \
  --argjson declared "$DECLARED_FACTS" --argjson excluded "$EXCLUDED_RULES" --arg jev_error "$JEV_ERROR" \
  --slurpfile resp "$RESP_FILE" --slurpfile rules "$RULES" --slurpfile quota "$QUOTA" --slurpfile accts "$ACCOUNTS" "$FM_QUOTA_ROW_JQ$RESOLVE_DEFS_JQ"'
  ($resp[0]) as $r | (if $resp_ok == 1 then $r.answers.rule else null end) as $a |
  # The tier for a job that resolves to default, when the file declares tiers
  # (docs/configuration.md "Worker tiers"): light needs both the 0.8 light
  # probability and a checkable failure, strong needs Jev'"'"'s pick at the
  # confidence floor, and everything else, including no usable answer, is
  # standard. top is never offered and never taken here.
  def tier_pick:
    if ($cfg.tiers | type) != "object" then null
    else
      ($tier_answer) as $t |
      (if ($t | type) != "object" then {tier: "standard", why: "no usable tier answer (\(if $tier_note == "" then "absent" else $tier_note end)): standard"}
       elif $t.probabilities.light >= 0.8 and $checkable == "" then
         {tier: "standard", why: "light probability \($t.probabilities.light) but the brief names no checkable failure: standard"}
       elif $t.probabilities.light >= 0.8 and ($cfg.tiers | has("light")) then
         {tier: "light", why: "light probability \($t.probabilities.light) is 0.8 or more and the brief names a checkable failure (\($checkable))"}
       elif $t.probabilities.light >= 0.8 then {tier: "standard", why: "no light tier is configured: standard"}
       elif $t.choice == "light" then {tier: "standard", why: "light probability \($t.probabilities.light) is below 0.8: standard"}
       elif $t.choice == "strong" and ($cfg.tiers | has("strong") | not) then {tier: "standard", why: "no strong tier is configured: standard"}
       elif $t.choice == "strong" and $t.confidence >= ($floor | tonumber) then {tier: "strong", why: "Jev picked strong at confidence \($t.confidence)"}
       elif $t.choice == "strong" then {tier: "standard", why: "strong confidence \($t.confidence) is below \($floor): standard"}
       else {tier: "standard", why: "Jev picked standard"} end)
    end;
  (tier_pick) as $tp |
  (if $tp == null then profiles($cfg.default // null) else profiles($cfg.tiers[$tp.tier].use) end) as $default_use |
  (if $tp == null then "" else "; tier \($tp.tier)" end) as $tier_suffix |
  def rule_at($c):
    if ($c | test("^rule_[1-9][0-9]*$")) then
      ($c | ltrimstr("rule_") | tonumber) as $n |
      if $n <= (($cfg.rules // []) | length) then $cfg.rules[$n - 1] else null end
    else null end;
  def declared_confidence($c): rule_at($c) as $x | $x != null and ($x | has("min_confidence"));
  def confidence_floor($c): if declared_confidence($c) then rule_at($c).min_confidence else ($floor | tonumber) end;
  (if $a == null then null else $a.choice end) as $picked |
  # A declared fact that names exactly one rule settles it, so no confidence
  # floor applies and Jev'"'"'s answer, when there is one, is only recorded.
  # Otherwise a declared floor is checked against the probability of that
  # option whether it is the pick or a runner-up, so a runner-up never needs
  # weaker support than it would as the pick. Only a rule that declares its own
  # floor falls through to a runner-up, so a file with no declared floors keeps
  # the single global floor on the answer confidence exactly.
  (if $fact_rule != "" or $a == null then {below: false}
   else
     (confidence_floor($picked)) as $picked_floor |
     {picked_floor: $picked_floor} +
     (if declared_confidence($picked) | not then
        (if $a.confidence >= $picked_floor then {below: false} else {below: true, global: true} end)
      elif $a.probabilities[$picked] >= $picked_floor then {below: false}
      else
        ([$a.probabilities | to_entries[] | select(.key != $picked and .value >= confidence_floor(.key))]
          | sort_by(-.value)) as $ok |
        if ($ok | length) == 0 then {below: true, why: "no other option clears its own floor"}
        elif ($ok | length) > 1 and $ok[1].value == $ok[0].value then {below: true, why: "runner-up tie"}
        else {below: true, to: $ok[0].key, p: $ok[0].value, to_floor: confidence_floor($ok[0].key)} end
      end)
   end) as $fb |
  ($fb.picked_floor) as $picked_floor |
  (if $fact_rule != "" then $fact_rule elif $fb.to then $fb.to else $picked end) as $choice |
  (rule_at($choice)) as $rule |
  (if $sq or $rule == null then "none" else rule_floor_state($rule) end) as $rule_floor_state |
  (if $choice != "default" and $rule == null then []
   elif $rule == null then $default_use
   else profiles($rule.use)
   end) as $answer_use |
  (if $choice != "default" and $rule == null then {invalid: "rule \($choice) is not in the rules file"}
   elif $rule == null then {source: "default", use: $default_use, note: ("no rule matched" + $tier_suffix)}
   elif ($rule.approval // "") == "captain" then {source: $choice, escalate: "rule requires the captain'"'"'s explicit approval before dispatch"}
   elif $rule_floor_state == "unknown" then {source: $choice, escalate: "rule \($choice) floor \($rule.floor.provider)/\($rule.floor.scope) is unverifiable"}
   elif $rule_floor_state == "below"
     then {source: "default", use: $default_use, note: ("rule \($choice) floor \($rule.floor.scope) below \($rule.floor.min_percent)%: fall through to default" + $tier_suffix)}
   else {source: $choice, use: profiles($rule.use), note: "rule matched"} end) as $sel |
  def when_of($c): (if rule_at($c) == null then $none_criterion else rule_at($c).when end | .[0:60]);
  {latency_ms: $lat, chosen_rule: $choice, decided_by: (if $fact_rule != "" then "fact" else "jev" end)}
  + (if $a == null then {} else {
    model: $r.model, tokens: ($r.usage // null),
    rule: $picked, rule_when: when_of($picked),
    confidence: $a.confidence, probabilities: $a.probabilities
  } end)
  + (if ($declared | length) > 0 then {facts: $declared} else {} end)
  + (if ($excluded | length) > 0 then {excluded: $excluded} else {} end)
  + (if $facts_note != "" then {facts_note: $facts_note} else {} end)
  + (if $fact_rule != "" then {fact: {name: $fact_name, rule: $fact_rule, rule_when: when_of($fact_rule)},
      reason: "declared fact \($fact_name) matches \($fact_rule)"} else {} end)
  + (if $jev_error != "" then {jev_error: $jev_error} else {} end)
  + (if $tp != null and $sel.source == "default" then {tier: $tp.tier, tier_why: $tp.why} else {} end)
  + (if $sel.source then {profile_source: $sel.source} else {} end)
  + (if $fb.to then {fallback: "\($choice) (\(when_of($choice))) probability \($fb.p) clears its floor \($fb.to_floor); \($picked) probability \($a.probabilities[$picked]) is below its floor \($picked_floor)"} else {} end)
  as $ev |
  if $sel.invalid then $ev + {status: "error", reason: $sel.invalid}
  elif $fb.below and $fb.global then
    $ev + {status: "ambiguous", reason: "confidence \($a.confidence) below floor \($floor)", candidates: evaluate_all($answer_use)}
  elif $fb.below and ($fb.to | not) then
    $ev + {status: "ambiguous", reason: "\($picked) probability \($a.probabilities[$picked]) below its floor \($picked_floor); \($fb.why)", candidates: evaluate_all($answer_use)}
  elif $sel.escalate then
    $ev + {status: "escalate", reason: $sel.escalate, candidates: evaluate_all($answer_use)}
  elif ($sel.use | length) == 0 then $ev + {status: "escalate", reason: "no profiles configured for \($sel.source)", note: $sel.note, candidates: []}
  else
    $ev + pick($sel.use; $sel.note)
  end') || emit_error "resolution failed"

render_text
STATUS=$(jq -r '.status' <<<"$RESULT") || emit_error "status rendering failed"
PROFILE=$(jq -c 'if .chosen then .chosen.profile | {harness, model: (.model // null), effort: (.effort // null)} else null end' <<<"$RESULT") \
  || emit_error "profile rendering failed"
TIER_RESOLVED=$(jq -c 'if .status == "clear" and .tier then .tier else null end' <<<"$RESULT") || TIER_RESOLVED=null
PROFILE_SOURCE=$(jq -r 'if .status == "clear" then .profile_source // "" else "" end' <<<"$RESULT") || PROFILE_SOURCE=
record_task "$STATUS" "$PROFILE" "$TIER_RESOLVED" "$PROFILE_SOURCE" || emit_error "could not record the dispatch resolution"
dispatch_log "$STATUS"
printf '%s\n' "$TEXT"
exit 0
