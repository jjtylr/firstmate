#!/usr/bin/env bash
# Sourced by fm-teardown.sh after the endpoint and task record are retired.
# fm_teardown_trim_bulk <slot|task> <directory>: best-effort removal of the
# generated paths documented in docs/configuration.md. The caller holds the
# task lock and, for a returned slot, the shared project allocation lock.

fm_teardown_bulk_slot_idle() {
  local root=$1 state
  state="${root%/*/*}/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  jq -e --arg root "$root" '
    [.worktrees[] | select(.path == $root)] |
    length == 1 and all(.[];
      (.leased == null or .leased == false) and
      (.lease_id == null or .lease_id == "") and
      (.lease_holder == null or .lease_holder == "") and
      (.owner_pid == null or .owner_pid == 0))
  ' "$state" >/dev/null
}

fm_teardown_bulk_idle() {
  local root=$1 evidence rc=0
  # Unlike the cwd-only worker reaper, +D also notices open files and mapped
  # executables. Never kill anything here. lsof exits 1 for no matches; an
  # error or partial scan is not evidence of idleness.
  evidence=$(fm_run_timed 20 lsof -Fn +D "$root" 2>&1) || rc=$?
  [ "$rc" = 1 ] && [ -z "$evidence" ]
}

fm_teardown_bulk_no_bind_mounts() {
  # -xdev stops a different device, but a Linux bind mount can share the
  # same device. Check this process's mount namespace as well.
  [ "$(uname -s)" = Linux ] || return 0
  perl -e '
    my $root = shift;
    open my $mounts, "<", "/proc/self/mountinfo" or die $!;
    while (<$mounts>) {
      my $path = (split / /)[4];
      defined $path or die "invalid mountinfo";
      $path =~ s/\\([0-7]{3})/chr oct $1/eg;
      exit 1 if $path eq $root || index($path, "$root/") == 0;
    }
    close $mounts or die $!;
  ' -- "$1"
}

fm_teardown_bulk_candidates() {
  local kind=$1
  # Stage names, not bytes. Prune each candidate so its contents are not
  # enumerated as independent targets. Do not scan dependency trees in slots.
  if [ "$kind" = slot ]; then
    find -P . -xdev \( -iname .git -o -name node_modules -o -name .venv \) -prune -o \
      -type d \( -name target -o -name 'target-*' -o -name '*.xcresult' \
        -o -name .pytest_cache -o -name .mypy_cache -o -name .ruff_cache -o -name .uv-cache \) -print0 -prune
  else
    find -P . -xdev -iname .git -prune -o \
      \( -type d \( -name target -o -name 'target-*' -o -name '*.xcresult' \
        -o -name .pytest_cache -o -name .mypy_cache -o -name .ruff_cache -o -name .uv-cache \
        -o -name node_modules -o -name .venv -o -name build -o -name dist \) \
      -o -type f -size +16777216c \( -name '*.pmtiles' -o \
        \( -path '*/fixtures/*' \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) \) \) \) -print0 -prune
  fi
}

fm_teardown_bulk_generated() {
  local path=$1 dir=${1%/*} nested tag
  # Keep nested repositories and linked worktrees, including when they are
  # inside a candidate. Their local history, index and edits are not artifacts.
  while [ "$dir" != . ]; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -e "$dir/.git" ] && [ ! -L "$dir/.git" ] || return 1
    dir=${dir%/*}
  done
  [ ! -L "$path" ] || return 1
  case "${path##*/}" in
    target|target-*)
      [ -f "$path/CACHEDIR.TAG" ] && [ ! -L "$path/CACHEDIR.TAG" ] || return 1
      IFS= read -r tag < "$path/CACHEDIR.TAG" || return 1
      [ "$tag" = 'Signature: 8a477f597d28d172789f06886806bc55' ] || return 1
      ;;
  esac
  if [ -d "$path" ]; then
    nested=$(find -P "$path" -xdev -iname .git -print -prune) || return 2
    [ -z "$nested" ] || return 1
  fi
}

fm_teardown_trim_bulk() ( # Subshell keeps cwd and Git context local.
  local kind=$1 directory=$2 root root_device item repo prefix='' head='' keep rc
  local -a candidates=()
  [ ! -L "$directory" ] || return 0
  [ -d "$directory" ] || return 0
  CDPATH='' cd -P -- "$directory" || return 1
  root=$(pwd -P) || return 1
  [ "$root" != / ] || return 1
  root_device=$(fm_pr_file_device .) || return 1
  [ "$(fm_pr_file_device ..)" = "$root_device" ] || return 1
  fm_teardown_bulk_no_bind_mounts "$root" || return 1
  if [ "$kind" = task ] && { [ -e .git ] || [ -L .git ]; }; then
    return 0
  fi
  if repo=$(git rev-parse --show-toplevel 2>/dev/null); then
    prefix=$(git rev-parse --show-prefix) || return 1
    head=$(git rev-parse --verify HEAD) || return 1
  else
    [ "$kind" = task ] || return 1
    # A broken enclosing repository is not evidence that nothing is tracked.
    repo=$root
    while [ "$repo" != / ]; do
      [ ! -e "$repo/.git" ] && [ ! -L "$repo/.git" ] || return 1
      repo=${repo%/*}
      repo=${repo:-/}
    done
  fi

  local idle_checked=0 failed=0
  while IFS= read -r -d '' item; do
    [ -n "$item" ] || return 1 # failed discovery sentinel
    candidates+=("$item")
  done < <(fm_teardown_bulk_candidates "$kind" || printf '\0')
  for item in "${candidates[@]+"${candidates[@]}"}"; do
    rc=0
    fm_teardown_bulk_generated "$item" || rc=$?
    [ "$rc" != 2 ] || { failed=1; continue; }
    [ "$rc" = 0 ] || continue
    if [ -n "$head" ]; then
      # Literal pathspecs keep unusual filenames from widening the proof.
      # Protect the index, HEAD (even staged deletions) and any non-ignored
      # untracked content. A candidate must itself be explicitly ignored.
      rc=0
      git check-ignore -q -- "$item" || rc=$?
      case "$rc" in 0) ;; 1) continue ;; *) failed=1; continue ;; esac
      keep=$(git --literal-pathspecs ls-files --cached --others --exclude-standard -- "$item") || { failed=1; continue; }
      [ -z "$keep" ] || continue
      keep=$(git -C "$repo" --literal-pathspecs ls-tree -r --name-only "$head" -- "$prefix${item#./}") || { failed=1; continue; }
      [ -z "$keep" ] || continue
    fi
    [ "$(fm_pr_file_device "$item")" = "$root_device" ] || { failed=1; continue; }
    [ "$kind" != slot ] || fm_teardown_bulk_slot_idle "$root" || return 1
    if [ "$idle_checked" = 0 ]; then
      # Do not count this trim's own cwd as a holder.
      CDPATH='' cd / || return 1
      fm_teardown_bulk_idle "$root" || return 1
      CDPATH='' cd -P -- "$root" || return 1
      [ "$(pwd -P)" = "$root" ] || return 1
      [ "$kind" != slot ] || fm_teardown_bulk_slot_idle "$root" || return 1
      idle_checked=1
    fi
    # Physical walk and -xdev: never follow symlinks or descend into mounts.
    # Unlike rm -rf, a mounted subtree cannot widen this deletion.
    find -P "$item" -xdev -depth -delete || failed=1
  done
  [ "$failed" = 0 ]
)
