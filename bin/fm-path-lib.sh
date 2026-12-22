#!/usr/bin/env bash
# fm-path-lib.sh - fork-free pathname helpers with no source-time side effects,
# so read-only callers can load them without any library's state setup.
#
# Each assigns <output-variable> exactly what `$(dirname -- <path>)` or
# `$(basename -- <path>)` would: POSIX component rules, and the command
# substitution's removal of trailing newlines.

fm_dirname_to() {  # <output-variable> <path>
  local fm_path=$2
  case "$fm_path" in
    '') fm_path=. ;;
    *[!/]*)
      fm_path=${fm_path%"${fm_path##*[!/]}"}
      case "$fm_path" in
        */*)
          fm_path=${fm_path%/*}
          fm_path=${fm_path%"${fm_path##*[!/]}"}
          [ -n "$fm_path" ] || fm_path=/
          ;;
        *) fm_path=. ;;
      esac
      ;;
    *) fm_path=/ ;;
  esac
  while [ "${fm_path%$'\n'}" != "$fm_path" ]; do fm_path=${fm_path%$'\n'}; done
  printf -v "$1" '%s' "$fm_path"
}

fm_basename_to() {  # <output-variable> <path>
  local fm_path=$2
  case "$fm_path" in
    '') ;;
    *[!/]*) fm_path=${fm_path%"${fm_path##*[!/]}"}; fm_path=${fm_path##*/} ;;
    *) fm_path=/ ;;
  esac
  while [ "${fm_path%$'\n'}" != "$fm_path" ]; do fm_path=${fm_path%$'\n'}; done
  printf -v "$1" '%s' "$fm_path"
}

# Assign <output-variable> what `$(cat <path> 2>/dev/null)` would, without a
# fork: the file's bytes with trailing newlines removed, and status 1 (an empty
# value) when the path cannot be opened or is a directory. Meant for the small
# text records the watcher, arm, and lock paths read every poll; it stops at
# the first NUL byte, where the command substitution would drop NULs instead.
fm_file_to() {  # <output-variable> <path>
  local fm_file_value='' fm_file_rc=1
  if [ ! -d "$2" ]; then
    { IFS= read -r -d '' fm_file_value; fm_file_rc=0; } 2>/dev/null < "$2"
  fi
  fm_file_value=${fm_file_value%"${fm_file_value##*[!$'\n']}"}
  printf -v "$1" '%s' "$fm_file_value"
  return "$fm_file_rc"
}
