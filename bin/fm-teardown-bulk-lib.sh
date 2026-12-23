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
      -type d \( -name target -o -name 'target-*' -o -name '*.xcresult' -o -name DerivedData \
        -o -name dist -o -name 'dist-*' \
        -o -name .pytest_cache -o -name .mypy_cache -o -name .ruff_cache -o -name .uv-cache \) -print0 -prune
  else
    # A task folder has no Git proof, so anything named as a backup stays;
    # fm_teardown_bulk_generated also keeps a candidate holding one.
    find -P . -xdev \( -iname .git -o -iname '*backup*' \) -prune -o \
      \( -type d \( -name target -o -name 'target-*' -o -name '*.xcresult' -o -name DerivedData \
        -o -name .pytest_cache -o -name .mypy_cache -o -name .ruff_cache -o -name .uv-cache \
        -o -name node_modules -o -name .venv -o -name build -o -name dist -o -name 'dist-*' \) \
      -o -type f -size +16777216c \( -name '*.pmtiles' -o \
        \( -path '*/fixtures/*' \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) \) \) \) -print0 -prune
  fi
}

fm_teardown_bulk_cargo_info() {
  # Cargo writes .rustc_info.json at the top of every target directory, even
  # one built only for an explicit target triple, which has no top-level
  # CACHEDIR.TAG. A symlinked, unreadable or malformed file is no proof.
  local info=$1/.rustc_info.json
  [ -f "$info" ] && [ ! -L "$info" ] || return 1
  jq -e 'type == "object" and has("rustc_fingerprint")' "$info" >/dev/null 2>&1
}

fm_teardown_bulk_xcode_made() {
  # Xcode's own layout, at the top of a -derivedDataPath folder or one level
  # down in a per-project folder: Build/Intermediates.noindex, or an
  # info.plist naming the workspace it was built from.
  local dir
  for dir in "$1" "$1"/*/; do
    dir=${dir%/}
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    if [ -d "$dir/Build/Intermediates.noindex" ] && [ ! -L "$dir/Build" ] &&
      [ ! -L "$dir/Build/Intermediates.noindex" ]; then
      return 0
    fi
    if [ -f "$dir/info.plist" ] && [ ! -L "$dir/info.plist" ] &&
      grep -aqF WorkspacePath "$dir/info.plist" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

fm_teardown_bulk_generated() {
  local path=$1 kind=$2 dir=${1%/*} nested tag
  # Keep nested repositories and linked worktrees, including when they are
  # inside a candidate. Their local history, index and edits are not artifacts.
  while [ "$dir" != . ]; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -e "$dir/.git" ] && [ ! -L "$dir/.git" ] || return 1
    dir=${dir%/*}
  done
  [ ! -L "$path" ] || return 1
  case "${path##*/}" in
    target|target-*)
      tag=
      if [ -f "$path/CACHEDIR.TAG" ] && [ ! -L "$path/CACHEDIR.TAG" ]; then
        IFS= read -r tag < "$path/CACHEDIR.TAG" || tag=
      fi
      [ "$tag" = 'Signature: 8a477f597d28d172789f06886806bc55' ] ||
        fm_teardown_bulk_cargo_info "$path" || return 1
      ;;
    DerivedData)
      # In a slot the Git proof below decides; a task folder has none.
      [ "$kind" = slot ] || fm_teardown_bulk_xcode_made "$path" || return 1
      ;;
  esac
  if [ -d "$path" ]; then
    if [ "$kind" = task ]; then
      # A task folder has no Git proof, so a backup anywhere inside keeps the
      # whole candidate, even when the walk pruned the candidate from above.
      nested=$(find -P "$path" -xdev \( -iname .git -o -iname '*backup*' \) -print -prune) || return 2
    else
      nested=$(find -P "$path" -xdev -iname .git -print -prune) || return 2
    fi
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

  local idle_checked=0 failed=0 freed=0 size
  while IFS= read -r -d '' item; do
    [ -n "$item" ] || return 1 # failed discovery sentinel
    candidates+=("$item")
  done < <(fm_teardown_bulk_candidates "$kind" || printf '\0')
  for item in "${candidates[@]+"${candidates[@]}"}"; do
    rc=0
    fm_teardown_bulk_generated "$item" "$kind" || rc=$?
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
    size=$(du -skx "$item" 2>/dev/null | awk 'NR == 1 { print $1 + 0 }')
    if find -P "$item" -xdev -depth -delete; then
      freed=$((freed + ${size:-0}))
    else
      failed=1
    fi
  done
  if [ "$freed" -gt 0 ]; then
    size=$(awk -v k="$freed" 'BEGIN {
      if (k >= 1048576) printf "%.1f GiB", k / 1048576
      else if (k >= 1024) printf "%.1f MiB", k / 1024
      else printf "%d KiB", k
    }')
    printf 'trimmed %s of generated output from %s\n' "$size" "$directory"
  fi
  [ "$failed" = 0 ]
)
