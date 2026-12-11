# shellcheck shell=bash
# fm-builder-skills-lib.sh - the skills a builder starts with. Sourced, never
# executed.
#
# WHY. A builder (a ship worker) and the scouts and reviewers that serve it
# should start with only the skills they use, not every skill installed for the
# user, every plugin, and every planning skill in the repository. One inventory
# file says which: config/builder-skills.toml on the main branch of the
# repository that keeps it. bin/fm-spawn.sh applies it to every ship and scout
# launch and relaunch on Claude and Pi; the drift check reads the same
# functions, so what it compares is what a launch does. Secondmates, the main
# session, and planning sessions are never touched.
#
# CONFIG. config/builder-skills, home-local, one key=value per line. With no
# inventory key a launch is exactly as it was before this file existed.
#   inventory-checkout=<path>  identify the inventory repository by its GitHub
#                              origin, without fetching into the live checkout.
#                              A standalone local repository reads its main.
#   inventory-repo=<owner>/<repo>  explicitly name the GitHub repository to
#                              read with `gh api` at main, with or without a checkout.
#   board=, alert-project=     where alerts go (bin/fm-board-lib.sh).
#
# READING (fm_builder_inventory_read). Every good read replaces the last good
# copy, state/builder-skills.inventory.toml. A forge read is made once, bounded
# at FM_BUILDER_SKILLS_READ_TIMEOUT seconds (10), so a builder start never waits
# on it. A read that fails uses the last good copy and raises one alert; with no
# copy at all the launch stops, as `needs-decision [builder-skills-inventory]`.
#
# INVENTORY. Only this shape is accepted; anything else is a read that failed:
#   [every]
#   skills = ["gh-axi"]                 every builder
#   pipeline_skills = ["no-mistakes"]   every builder whose task runs that pipeline
#   [projects.<name>]
#   github = "<owner>/<repo>"
#   skills = ["<skill>", ...]           the repository's own skills
#   on_request = ["impeccable"]         only when the spec has a `Skills:` line naming it
# Comments (#) and blank lines are allowed; each array is on one line.
#
# THE LIST (fm_builder_skills_list). A checkout is matched to a project by its
# origin remote's <owner>/<repo>, else by its folder name. A listed project's
# builder gets its skills, every.skills, every.pipeline_skills when the mode
# is no-mistakes, and each on_request skill the spec names on a `Skills:` line.
# A project the inventory does not list gets every skill folder its own
# repository holds plus the every lists. Impeccable always requires a spec request. A repository skill is
# <checkout>/.agents/skills/<name>, else .claude/skills/<name>; an every skill
# comes from FM_BUILDER_SHARED_SKILLS_DIR (this code root's .agents/skills),
# else from the repository; a checkout of firstmate itself uses its own copy
# first, as that is the same skill under the same name. A listed skill with no folder is left out, and the
# launch raises one alert and goes on.
#
# CLAUDE. The skills Claude would not find in the checkout's own .claude/skills
# are linked under <hand-dir>/.claude/skills (the task's data folder, which
# every Claude worker already has as an --add-dir). A probe then starts Claude
# exactly as the launch will, with hooks off, and reads the skills and plugins
# its start record lists and the skills /context shows (`-p /context`, no model
# call). The launch's
# --settings value gets "skillOverrides" turning off every listed skill that
# is not on the list, and "enabledPlugins" turning off every installed plugin,
# because a plugin's skills are not reached by skillOverrides. A probe that
# fails leaves the launch with every skill and raises one alert.
#
# PI. --no-approve --no-skills and one --skill <path> per skill: only the named
# skills load, and an untrusted checkout starts without the project-trust
# question, while its AGENTS.md still loads. A Pi without those flags launches
# with every skill and raises one alert.

FM_BUILDER_SKILLS_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_BUILDER_SKILLS_INVENTORY_PATH=config/builder-skills.toml
FM_BUILDER_SKILLS_PROBE_SETTINGS='{"disableAllHooks":true,"disableClaudeAiConnectors":true}'

if ! declare -F fm_role_self_repo >/dev/null; then
  # shellcheck source=bin/fm-role-lib.sh
  . "$FM_BUILDER_SKILLS_LIB_DIR/fm-role-lib.sh"
fi
if ! declare -F fm_run_timed >/dev/null; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_BUILDER_SKILLS_LIB_DIR/fm-timeout-lib.sh"
fi

fm_builder_skills_config_get() {  # <config-dir> <key>
  local file=$1/builder-skills line
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
  done < "$file"
}

# fm_builder_skills_enabled <config-dir>: succeed when the home names an
# inventory.
fm_builder_skills_enabled() {
  [ -n "$(fm_builder_skills_config_get "$1" inventory-checkout)" ] \
    || [ -n "$(fm_builder_skills_config_get "$1" inventory-repo)" ]
}

_fm_bs_quote() {
  printf "'%s'" "${1//\'/\'\\\'\'}"
}

# fm_builder_inventory_parse <file>: print the inventory as tab-separated
# records - `every <key> <names...>` and `project <name> <key> <value...>` -
# or fail naming the first line it does not accept.
fm_builder_inventory_parse() {
  perl -e '
    use strict; use warnings;
    my ($file) = @ARGV;
    open my $fh, "<", $file or do { print "cannot read the inventory\n"; exit 1 };
    my ($table, $n, @out) = ("", 0);
    my %seen;
    my $name = qr/[A-Za-z0-9._-]+/;
    while (my $line = <$fh>) {
      $n++;
      $line =~ s/\r?\n\z//;
      $line =~ s/^\s+|\s+$//g;
      next if $line eq "" || $line =~ /^#/;
      if ($line eq "[every]") { $table = "every"; next }
      if ($line =~ /^\[projects\.($name)\]$/) {
        $table = "project\t$1";
        if ($seen{$table}++) { print "line $n: project $1 is listed twice\n"; exit 1 }
        next;
      }
      if ($line =~ /^([a-z_]+)\s*=\s*(.*?)\s*(#.*)?$/) {
        my ($key, $value) = ($1, $2);
        my @values;
        if ($value =~ /^"([^"]*)"$/) {
          @values = ($1);
        } elsif ($value =~ /^\[(.*)\]$/) {
          my $inner = $1;
          $inner =~ s/^\s+|\s+$//g;
          $inner =~ s/,\s*$//;
          for my $item (split /\s*,\s*/, $inner) {
            next if $item eq "";
            if ($item =~ /^"($name)"$/) { push @values, $1 }
            else { print "line $n: $item is not a quoted skill name\n"; exit 1 }
          }
        } else { print "line $n: $key needs a quoted string or a one-line list\n"; exit 1 }
        if ($table eq "every") {
          if ($key ne "skills" && $key ne "pipeline_skills") { print "line $n: [every] has no key $key\n"; exit 1 }
          if ($seen{"$table\t$key"}++) { print "line $n: $key is set twice\n"; exit 1 }
          push @out, join("\t", "every", $key, @values);
        } elsif ($table =~ /^project\t/) {
          if ($key eq "github") {
            if (@values != 1 || $values[0] !~ m{^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$}) { print "line $n: github needs one owner/repo\n"; exit 1 }
          } elsif ($key ne "skills" && $key ne "on_request") { print "line $n: a project has no key $key\n"; exit 1 }
          if ($seen{"$table\t$key"}++) { print "line $n: $key is set twice\n"; exit 1 }
          push @out, join("\t", $table, $key, @values);
        } else { print "line $n: $key is outside a table\n"; exit 1 }
        next;
      }
      print "line $n: not part of the inventory shape\n";
      exit 1;
    }
    print "$_\n" for @out;
  ' "$1"
}

_fm_bs_read_once() {  # <kind> <source> <out-file> <remaining-seconds>
  case "$1" in
    checkout)
      git -C "$2" show "refs/heads/main:$FM_BUILDER_SKILLS_INVENTORY_PATH" > "$3" 2>/dev/null
      ;;
    repo)
      fm_run_timed "$4" "${FM_BUILDER_SKILLS_GH:-gh}" api -H 'Accept: application/vnd.github.raw' \
        "repos/$2/contents/$FM_BUILDER_SKILLS_INVENTORY_PATH?ref=main" > "$3" 2>/dev/null
      ;;
  esac
}

# fm_builder_inventory_read <config-dir> <state-dir> [wait|fresh]: print the
# path of the inventory to use. Fresh requires a successful read without cache.
# With no readable copy, print
# `builder-skills-inventory<TAB><why>` and return 2.
fm_builder_inventory_read() {
  local config=$1 state=$2 wait=${3:-} kind source last tmp why timeout origin
  last=$state/builder-skills.inventory.toml
  source=$(fm_builder_skills_config_get "$config" inventory-repo)
  kind=repo
  if [ -z "$source" ]; then
    source=$(fm_builder_skills_config_get "$config" inventory-checkout)
    kind=checkout
    origin=$(git -C "$source" config --get remote.origin.url 2>/dev/null) || origin=
    case "$origin" in
      https://github.com/* | ssh://git@github.com/* | git@github.com:*)
        kind=repo
        source=$(_fm_bs_slug "$source")
        ;;
      '') ;;
      *) kind=unsupported-origin ;;
    esac
  fi
  tmp="$last.read.${BASHPID:-$$}"
  timeout=${FM_BUILDER_SKILLS_READ_TIMEOUT:-10}
  case "$timeout" in '' | *[!0-9]* | 0) timeout=10 ;; esac
  why=
  if [ "$kind" = unsupported-origin ]; then
    why="the inventory checkout $source has a non-GitHub origin; set inventory-repo to name its GitHub source"
  elif ! _fm_bs_read_once "$kind" "$source" "$tmp" "$timeout" || [ ! -s "$tmp" ]; then
    why="the inventory could not be read from $kind $source"
  elif ! why=$(fm_builder_inventory_parse "$tmp"); then
    why="the inventory from $kind $source does not parse: $why"
  else
    why=
  fi
  if [ -z "$why" ]; then
    mv -f "$tmp" "$last" || { rm -f "$tmp"; return 1; }
    printf '%s\n' "$last"
    return 0
  fi
  rm -f "$tmp"
  if [ "$wait" = fresh ]; then
    printf 'builder-skills-inventory\t%s\n' "$why"
    return 2
  fi
  if [ -s "$last" ]; then
    fm_board_alert "$config" builder-skills:inventory \
      "Builder skills: the inventory could not be read, so builders start from the last good copy" \
      "$why. The last good copy is $last." || true
    printf '%s\n' "$last"
    return 0
  fi
  printf 'builder-skills-inventory\t%s, and this home has no earlier copy\n' "$why"
  return 2
}

# _fm_bs_slug <checkout>: the origin remote as <owner>/<repo>, else nothing.
_fm_bs_slug() {
  local url
  url=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 0
  url=${url%.git}
  url=${url%/}
  case "$url" in
    */*/*) url=${url#*://}; url=${url#*@}; url=${url#*[:/]} ;;
    *:*) url=${url#*:} ;;
  esac
  printf '%s\n' "$url" | awk -F/ 'NF >= 2 { print $(NF - 1) "/" $NF }'
}

_fm_bs_repo_skill() {  # <checkout> <name>
  local d
  for d in "$1/.agents/skills/$2" "$1/.claude/skills/$2"; do
    [ -f "$d/SKILL.md" ] && { (cd "$d" && pwd -P); return 0; }
  done
  return 1
}

_fm_bs_shared_skill() {  # <name>
  local d=${FM_BUILDER_SHARED_SKILLS_DIR:-$FM_BUILDER_SKILLS_LIB_DIR/../.agents/skills}/$1
  [ -f "$d/SKILL.md" ] && (cd "$d" && pwd -P)
}

# fm_builder_skills_list <inventory-file> <checkout> <project-dir> <mode> <spec-file> [reported-slug]
# The drift checker supplies the slug separately when comparing a remote probe.
# Print `project<TAB><name>` (empty for a project the inventory does not list),
# then `skill<TAB><name><TAB><folder>` per skill and `missing<TAB><name>` per
# listed skill with no folder, each sorted by name.
fm_builder_skills_list() {
  local inv=$1 wt=$2 proj=$3 mode=$4 spec=$5 parsed slug folder project='' rec a b c rest
  local every='' pipeline='' pskills='' onreq='' requested='' name path d
  parsed=$(fm_builder_inventory_parse "$inv") || return 1
  if [ "$#" -ge 6 ]; then slug=$6; else slug=$(_fm_bs_slug "$wt"); fi
  slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
  folder=$(basename "$proj")
  while IFS=$'\t' read -r rec a b c; do
    [ "$rec" = project ] && [ "$b" = github ] || continue
    if [ -n "$slug" ] && [ "$(printf '%s' "$c" | tr '[:upper:]' '[:lower:]')" = "$slug" ]; then project=$a; break; fi
  done <<< "$parsed"
  if [ -z "$project" ]; then
    while IFS=$'\t' read -r rec a _; do
      [ "$rec" = project ] && [ "$a" = "$folder" ] && { project=$a; break; }
    done <<< "$parsed"
  fi
  while IFS=$'\t' read -r rec a b rest; do
    case "$rec" in
      every)
        rest="$b${rest:+$'\t'$rest}"
        case "$a" in
          skills) every=${rest//$'\t'/ } ;;
          pipeline_skills) pipeline=${rest//$'\t'/ } ;;
        esac
        ;;
      project)
        [ "$a" = "$project" ] && [ -n "$project" ] || continue
        case "$b" in
          skills) pskills=${rest//$'\t'/ } ;;
          on_request) onreq=${rest//$'\t'/ } ;;
        esac
        ;;
    esac
  done <<< "$parsed"
  if [ -f "$spec" ]; then
    requested=$(sed -n 's/^[[:space:]]*Skills:[[:space:]]*//p' "$spec" | tr ',\n\t' '   ')
  fi
  printf 'project\t%s\n' "$project"
  # A checkout of firstmate itself carries its own copy of the shared skills,
  # which Claude finds by name before any handed one.
  local self=0
  ! fm_role_self_repo "$wt" "$FM_BUILDER_SKILLS_LIB_DIR/.." || self=1
  {
    if [ -n "$project" ]; then
      for name in $pskills; do printf 'repo\t%s\n' "$name"; done
      for name in $onreq; do
        case " $requested " in *" $name "*) printf 'repo\t%s\n' "$name" ;; esac
      done
    else
      for d in "$wt"/.agents/skills/*/ "$wt"/.claude/skills/*/; do
        [ -f "$d/SKILL.md" ] || continue
        name=$(basename "$d")
        printf 'repo\t%s\n' "$name"
      done
    fi
    for name in $every; do printf 'every\t%s\n' "$name"; done
    [ "$mode" != no-mistakes ] || for name in $pipeline; do printf 'every\t%s\n' "$name"; done
  } | LC_ALL=C sort -t $'\t' -k2,2 -k1,1 | awk -F'\t' '!seen[$2]++' | while IFS=$'\t' read -r a name; do
    if [ "$name" = impeccable ]; then
      case " $requested " in *' impeccable '*) ;; *) continue ;; esac
    fi
    path=
    if [ "$a" = every ] && [ "$self" = 1 ] && path=$(_fm_bs_repo_skill "$wt" "$name"); then
      :
    elif [ "$a" = every ]; then
      path=$(_fm_bs_shared_skill "$name") || path=
    else
      path=$(_fm_bs_repo_skill "$wt" "$name") || path=
    fi
    if [ -n "$path" ]; then printf 'skill\t%s\t%s\n' "$name" "$path"; else printf 'missing\t%s\n' "$name"; fi
  done
}

# fm_builder_skills_inherit <saved-list> <builder-worktree> <worker-worktree>
# Keep the builder's selected names and shared paths. The serving worker uses
# its own checkout of the project for repo skills, never the builder's slot.
fm_builder_skills_inherit() {
  local src kind name path replacement
  src=$(cd "$2" && pwd -P) || return 1
  while IFS=$'\t' read -r kind name path; do
    case "$kind:$path" in
      "skill:$src/"*)
        replacement=$(_fm_bs_repo_skill "$3" "$name") || {
          printf 'error: serving checkout is missing the builder\047s skill %s\n' "$name" >&2
          return 1
        }
        path=$replacement
        ;;
      skill:*) [ -f "$path/SKILL.md" ] || return 1 ;;
    esac
    printf '%s\n' "$kind${name:+$'\t'$name}${path:+$'\t'$path}"
  done < "$1"
}

# fm_builder_skills_names <list-text>: the listed skill names, one per line.
fm_builder_skills_names() {
  printf '%s\n' "$1" | awk -F'\t' '$1 == "skill" { print $2 }'
}

# fm_builder_skills_missing_alert <config-dir> <task-id> <list-text>: one
# alert naming every listed skill that has no folder.
fm_builder_skills_missing_alert() {
  local missing project
  missing=$(printf '%s\n' "$3" | awk -F'\t' '$1 == "missing" { printf "%s%s", sep, $2; sep = ", " }')
  [ -n "$missing" ] || return 0
  project=$(printf '%s\n' "$3" | awk -F'\t' '$1 == "project" { print $2; exit }')
  fm_board_alert "$1" "builder-skills:missing:${project:-unlisted}" \
    "Builder skills: ${project:-an unlisted project}'s builders start without $missing" \
    "The inventory lists $missing for ${project:-this project}'s builders, but no folder holds it, so task $2 started without it." || true
}

# fm_builder_claude_handover <hand-dir> <checkout> <list-text> [add-dir-flags]: link each
# listed skill Claude would not find in the checkout's own .claude/skills
# under <hand-dir>/.claude/skills, replacing what an earlier launch linked.
fm_builder_claude_handover() {
  local hand=$1/.claude/skills wt=$2 list=$3 flags=${4:-} name path root candidate resolved in_checkout
  eval "set -- $flags"
  local roots=("$wt")
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] && [ "$1" = --add-dir ] || return 1
    [ "$2" = "${hand%/.claude/skills}" ] || roots+=("$2")
    shift 2
  done
  rm -rf "$hand" && mkdir -p "$hand" || return 1
  local own
  own=$(cd "$wt" && pwd -P) || return 1
  while IFS=$'\t' read -r _ name path; do
    [ -n "$name" ] || continue
    in_checkout=0
    # Claude switches skills off by name, not by file. Do not launch if two
    # project sources can claim an allowed name from different files.
    for root in "${roots[@]}"; do
      for candidate in "$root/.claude/skills/$name" "$root/.agents/skills/$name"; do
        [ -f "$candidate/SKILL.md" ] || continue
        resolved=$(cd "$candidate" && pwd -P) || return 1
        # The checkout's own install of the skill for Claude, which may differ
        # from its copy for other harnesses, is the same skill.
        if [ "$resolved" != "$path" ] &&
          ! { [ "$candidate" = "$wt/.claude/skills/$name" ] && [ "$path" = "$own/.agents/skills/$name" ]; }; then
          printf 'error: Claude skill %s from %s shadows the selected skill at %s\n' "$name" "$resolved" "$path" >&2
          return 1
        fi
        [ "$candidate" != "$wt/.claude/skills/$name" ] || in_checkout=1
      done
    done
    [ "$in_checkout" -eq 1 ] || ln -s "$path" "$hand/$name" || return 1
  done < <(printf '%s\n' "$list" | awk -F'\t' '$1 == "skill"')
}

# Worker Claude settings shared by the interactive launch and its drift probe.
fm_builder_claude_settings() {  # <extra JSON members, with leading commas>
  printf '{"feedbackDrafts":"off","disableClaudeAiConnectors":true%s}' "$1"
}

# The explicit directory grants for a worker. Keep state-wide access out of
# both the launch and any probe of it.
fm_builder_claude_add_dirs() {  # <kind> <state> <data> <code-root> <id>
  local kind=$1 state=$2 data=$3 root=$4 id=$5 out='' d
  local dirs=()
  state=$(cd "$state" && pwd -P) || return 1
  if [ "$kind" = secondmate ]; then
    mkdir -p "$state/$id.inbox/handled" || return 1
    dirs=("$state/$id.inbox")
  else
    data=$(cd "$data" && pwd -P) || return 1
    root=$(cd "$root" && pwd -P) || return 1
    [ -d "$root/.agents/skills" ] || return 1
    mkdir -p "$state/operational-inbox" "$state/$id.inbox/handled" "$data/$id" || return 1
    dirs=("$state/operational-inbox" "$state/$id.inbox" "$data/$id" "$root/.agents/skills")
  fi
  for d in "${dirs[@]}"; do out="$out--add-dir $(_fm_bs_quote "$d") "; done
  printf '%s' "$out"
}

fm_builder_claude_filter() {  # <checkout> <task-data> <directory flags> <skill list>
  local wt=$1 hand=$2 flags=$3 list=$4 out=$2/builder-skills-probe.jsonl
  fm_builder_claude_handover "$hand" "$wt" "$list" "$flags" &&
    fm_builder_claude_probe "$wt" "$out" "$flags" &&
    fm_builder_claude_members "$out" "$list" "$(basename "$hand")"
}

# fm_builder_claude_probe <checkout> <out-file> <claude-flags>: start Claude in
# the checkout with the launch's own flags (a shell-quoted string, such as its
# --add-dir grants) and hooks off, ask for /context, and keep the stream. No
# model call is made.
fm_builder_claude_probe() {
  local wt=$1 out=$2 flags=$3 settings=${4:-$FM_BUILDER_SKILLS_PROBE_SETTINGS}
  (
    cd "$wt" || exit 1
    eval "set -- $flags"
    fm_run_timed "${FM_BUILDER_SKILLS_PROBE_SECONDS:-90}" \
      "${FM_BUILDER_SKILLS_CLAUDE:-claude}" "$@" --settings "$settings" \
      -p /context --output-format stream-json --verbose --no-session-persistence
  ) < /dev/null > "$out" 2>/dev/null || return 1
  jq -es 'any(.[]; .type == "system" and .subtype == "init") and
    any(.[]; .type == "result" and (.is_error != true) and ((.result // "") | contains("## Context Usage")))' "$out" >/dev/null
}

# fm_builder_claude_names <probe-out> [hand-name]: every skill a Claude probe
# shows: the start record's skills and the rows of /context's Skills table,
# which also holds skills the start record leaves out (a skill marked
# `user-invocable: false`, and a few built-in ones). A handed skill whose name
# another skill already uses is shown as <hand-name>:<skill>, and is printed
# as <skill>. Sorted, one per line.
fm_builder_claude_names() {
  local hand=${2:-}
  {
    jq -r 'select(.type == "system" and .subtype == "init") | .skills[]?' "$1"
    jq -r 'select(.type == "result") | .result // empty' "$1" |
      awk '/^### Skills/ { f = 1; next } /^#/ { f = 0 }
        f && /^\|/ { n = $0; sub(/^\|[ ]*/, "", n); sub(/[ ]*\|.*$/, "", n)
          if (n != "Skill" && n !~ /^-+$/ && n != "") print n }'
  } | awk -v hand="$hand" 'hand != "" && index($0, hand ":") == 1 { $0 = substr($0, length(hand) + 2) } { print }' |
    LC_ALL=C sort -u
}

# fm_builder_claude_members <probe-out> <list-text> [hand-name]: print the
# settings members (each with its leading comma) that turn off every skill the
# probe showed and the list does not hold, and every plugin the probe listed
# that is not built in.
fm_builder_claude_members() {
  local allowed names name source
  allowed=$(fm_builder_skills_names "$2" | jq -R . | jq -cs .) || return 1
  # The init record omits skills and carries no source for those it names.
  # Reject an allowed name claimed by anything but the checked project roots.
  while IFS=$'\t' read -r name source; do
    [ "$source" != Project ] || continue
    if jq -e --arg name "$name" 'index($name) != null' <<< "$allowed" >/dev/null; then
      printf 'error: Claude skill %s has source %s, not the selected project skill\n' "$name" "$source" >&2
      return 1
    fi
  done < <(jq -r 'select(.type == "result") | .result // empty' "$1" |
    awk '/^### Skills/ { f = 1; next } /^#/ { f = 0 }
      f && /^\|/ { split($0, row, "|"); for (i=2; i<=3; i++) { sub(/^ +/, "", row[i]); sub(/ +$/, "", row[i]) }
        if (row[2] != "Skill" && row[2] !~ /^-+$/ && row[2] != "") print row[2] "\t" row[3] }')
  names=$(fm_builder_claude_names "$1" "${3:-}" | jq -R . | jq -cs .) || return 1
  jq -r --argjson allowed "$allowed" --argjson names "$names" '
    select(.type == "system" and .subtype == "init")
    | ([$names[] | select(test("^[A-Za-z0-9._:@/-]+$")) | select(. as $s | $allowed | index($s) | not)]
       | map({key: ., value: "off"}) | from_entries) as $off
    | ([.plugins[]? | select(.path != "builtin") | .source | select(test("^[A-Za-z0-9._:@/-]+$"))]
       | map({key: ., value: false}) | from_entries) as $plugins
    | (if ($off | length) > 0 then ",\"skillOverrides\":" + ($off | tojson) else "" end)
      + (if ($plugins | length) > 0 then ",\"enabledPlugins\":" + ($plugins | tojson) else "" end)
  ' "$1" | head -1
}

# fm_builder_pi_supported <pi-bin>: succeed when this Pi has the flags.
fm_builder_pi_supported() {
  local help
  help=$("$1" --help 2>&1) || return 1
  printf '%s\n' "$help" | grep -Eq -- '(^|[[:space:]])--no-skills([^[:alnum:]_-]|$)' \
    && printf '%s\n' "$help" | grep -Eq -- '(^|[[:space:]])--skill([^[:alnum:]_-]|$)' \
    && printf '%s\n' "$help" | grep -Eq -- '(^|[[:space:]])--no-approve([^[:alnum:]_-]|$)'
}

# fm_builder_pi_flags <list-text>: print the Pi flags, each with its leading
# space.
fm_builder_pi_flags() {
  local out=' --no-approve --no-skills' path
  while IFS=$'\t' read -r _ _ path; do
    [ -n "$path" ] || continue
    out="$out --skill $(_fm_bs_quote "$path")"
  done < <(printf '%s\n' "$1" | awk -F'\t' '$1 == "skill"')
  printf '%s\n' "$out"
}

# fm_builder_pi_probe <pi-bin> <checkout> <out-file> [flags...]: start Pi in
# the checkout with the given flags in RPC mode, ask for its commands, and
# keep the answer. No model call is made.
fm_builder_pi_probe() {
  local bin=$1 wt=$2 out=$3
  shift 3
  (
    cd "$wt" || exit 1
    printf '%s\n' '{"type":"get_commands","id":"fm-builder-skills"}' \
      | fm_run_timed "${FM_BUILDER_SKILLS_PROBE_SECONDS:-90}" "$bin" "$@" --mode rpc --no-session
  ) > "$out" 2>/dev/null
  grep -q '"type":"response"' "$out"
}

# fm_builder_probe_skills <harness> <probe-out> [hand-name]: the skill names a
# probe showed, sorted, one per line.
fm_builder_probe_skills() {
  case "$1" in
    claude)
      fm_builder_claude_names "$2" "${3:-}"
      ;;
    pi | pi-signed)
      jq -r 'select(.type == "response") | (.data.commands // .data // [])[]?
        | select(.source == "skill") | .name | sub("^skill:"; "")' "$2" | LC_ALL=C sort -u
      ;;
  esac
}

# fm_builder_probe_account_tools <probe-out>: the Claude account-service tools
# (claude.ai connectors) a Claude probe listed, sorted.
fm_builder_probe_account_tools() {
  jq -r 'select(.type == "system" and .subtype == "init") | .tools[]? | select(startswith("mcp__claude_ai"))' "$1" | LC_ALL=C sort -u
}
