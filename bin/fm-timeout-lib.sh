#!/usr/bin/env bash
# fm-timeout-lib.sh - the single owner of bounded command execution.
#
# Sourced, never executed. Provides one hard-bound runner so no caller has to
# re-derive the coreutils/BSD/perl selection, and so every bounded call in this
# repo agrees on what "the bound was hit" means.
#
#   fm_timeout_mechanism
#       Prints the mechanism fm_run_timed will use on this host: "timeout",
#       "gtimeout", "perl", or "bash". Set FM_TIMEOUT_MECHANISM_OVERRIDE=bash
#       to force the dependency-free fallback. An omp shell defines timeout as
#       a builtin; command -v reports that builtin, and invoking the name runs
#       it. timeout and gtimeout are selected only when type -P yields an
#       executable path, and that path is what fm_run_timed and fm_exec_timed
#       invoke, so a builtin or function of the same name cannot shadow the
#       runner.
#
#   fm_run_timed <seconds> <command> [args...]
#       Runs the command with a hard bound, preserving the caller's stdin. Exit
#       status is the command's own,
#       except 124, which means the bound was hit (GNU timeout's convention,
#       reproduced by the perl and bash fallbacks), and a command killed by
#       signal n, which reports 128+n on every mechanism - so a SIGKILLed child
#       is 137 and a SIGTERMed one 143, never the 0 a caller would read as
#       success. A signal-death status the wrapper records while the runner
#       already reports the bound is the bound's own TERM, not the command's
#       exit, and is reported as 124 too. Only 137 raised by GNU/BSD timeout's
#       own KILL escalation, with no status recorded by the bounded command,
#       also collapses into 124: there it means the bound fired, not that the
#       command chose to die. A pipe or file on standard input reaches the
#       command on every mechanism. The timeout and bash mechanisms background
#       the command and restore that redirected stdin afterwards; they do not
#       attach a terminal, and a closed stdin does not fail the call.
#       On caller INT/HUP/TERM, the Perl fallback reaps its command group with
#       up to 0.2s TERM-to-KILL grace, then restores traps active in the current
#       process and redelivers the signal. In a command substitution, inherited
#       but inactive parent handlers stay disabled. If the caller continues,
#       it returns 128+n.
#       Its deadline and cleanup grace use a monotonic clock.
#
#   fm_exec_timed <seconds> <grace-seconds> <command> [args...]
#       Replaces the calling shell with the bounded command, so it must be the
#       last command of a subshell: the bound kills the command, not the
#       caller. The command runs in its own process group; TERM goes to that
#       group at the bound, and KILL once <grace-seconds> more have passed,
#       for a command that ignores TERM or is mid-way through work it will not
#       abandon. A TERM, INT, or HUP delivered to the bounding process is
#       forwarded to the group and starts the same grace. The perl watchdog
#       also starts that escalation when its own parent dies before it could
#       be signalled (an owner torn down by an outer group-kill cannot leave
#       the bounded subtree orphaned behind it). The owner is captured before
#       the watchdog starts: FM_EXEC_TIMED_OWNER_PID when the caller names it,
#       else the calling script ($$) when fm_exec_timed runs in a subshell,
#       else the shell's parent. The escalation starts once that owner is gone
#       or the watchdog's parent changes, so an owner that dies while the
#       watchdog is still starting is detected too. The timeout/gtimeout
#       fallback does not track the owner: it bounds the command only by its
#       deadline and grace, so owner death alone does not stop the command.
#       Exit status is the command's own, except 124 (the bound was hit) or
#       137 (GNU timeout's status when its KILL had to fire); fm_timed_out
#       accepts both. The seconds and grace values must be positive integers
#       (125 otherwise). The perl watchdog is
#       preferred: once termination has begun it also KILLs whatever the group
#       left behind, so a descendant that outlives the command and holds its
#       output cannot keep a capturing caller waiting, and GNU timeout, the
#       fallback, cannot be followed by that reap from a replaced shell. A
#       descendant that moves into a process group of its own is outside both
#       signals and the reap (the Claude and Pi CLIs do this for every tool
#       command they run), so it ends only through the command's own TERM
#       handling; that is what the grace is for, and a command KILLed after
#       the grace can leave such a descendant running. With
#       no perl, timeout, or gtimeout on the host it refuses with 127 rather
#       than run unbounded: there is no bash fallback, because a monitor-mode
#       watchdog cannot replace the caller.
#
#       With FM_EXEC_TIMED_FOOTPRINT_KIB set to a positive KiB count, the perl
#       watchdog also limits memory on macOS: about every quarter second it
#       adds up the physical footprint (proc_pid_rusage's phys_footprint, the
#       figure Activity Monitor shows, which counts compressed memory that
#       resident size hides) of every process in the command's group, and
#       once that sum is over the limit it says so on stderr, ends the group
#       with the same TERM-then-KILL escalation, and exits 123. When it
#       cannot read that footprint - another host, or a process in the group
#       it may not inspect - it says so, ends the group the same way, and
#       exits 122 rather than let the command run unmeasured. Both statuses
#       come only from the watchdog when the variable is set; the variable
#       is not passed on to the command. The timeout/gtimeout fallback cannot
#       measure memory, so a set limit with no perl refuses with 127.
#
#   fm_timed_out <status>
#       0 iff <status> is how fm_run_timed or fm_exec_timed reports the bound.
#
# Callers must supply a positive integer bound; `timeout 0` disables the deadline.
#
# All four fm_run_timed mechanisms terminate the whole process GROUP, not just
# the direct child, so a hung grandchild (a vendor CLI spawned by a wrapper
# script, a git fetch spawned by a sweep) cannot outlive the bound. GNU/BSD
# `timeout` does this by default because it does not run the command in the
# foreground process group; the perl fallback does it explicitly with setpgid
# plus a negative pid, and the bash fallback uses monitor mode to give the
# bounded child its own process group before signaling its negative pid.
set -u

# Print the PATH path of timeout, else gtimeout, when that path is executable.
fm_external_timeout_path() {
  local timeout_path
  fm_external_timeout_path_to timeout_path || return 1
  printf '%s\n' "$timeout_path"
}

# fm_external_timeout_path_to <output-variable>: the same path, found by
# type -P's search of PATH done in this shell (the first executable that is not
# a folder; an empty entry is the current folder), so a bounded call forks
# nothing to choose its runner. An empty or unset PATH, which Bash searches its
# own way, still asks type -P.
fm_external_timeout_path_to() {
  local _fetp_name _fetp_path _fetp_dir _fetp_rest
  printf -v "$1" '%s' ''
  for _fetp_name in timeout gtimeout; do
    _fetp_path=
    if [ -n "${PATH:-}" ]; then
      _fetp_rest=$PATH:
      while [ -n "$_fetp_rest" ]; do
        _fetp_dir=${_fetp_rest%%:*}
        _fetp_rest=${_fetp_rest#*:}
        [ -n "$_fetp_dir" ] || _fetp_dir=.
        if [ -x "$_fetp_dir/$_fetp_name" ] && [ ! -d "$_fetp_dir/$_fetp_name" ]; then
          _fetp_path=$_fetp_dir/$_fetp_name
          break
        fi
      done
    else
      _fetp_path=$(type -P "$_fetp_name" 2>/dev/null) || true
    fi
    if [ -n "$_fetp_path" ] && [ -x "$_fetp_path" ]; then
      printf -v "$1" '%s' "$_fetp_path"
      return 0
    fi
  done
  return 1
}

fm_timeout_mechanism() {
  local mechanism
  fm_timeout_mechanism_to mechanism
  printf '%s\n' "$mechanism"
}

# fm_timeout_mechanism_to <output-variable>: fm_timeout_mechanism's answer,
# set rather than printed.
fm_timeout_mechanism_to() {
  local _ftm_path
  if [ "${FM_TIMEOUT_MECHANISM_OVERRIDE:-}" = bash ]; then
    printf -v "$1" '%s' bash
  elif fm_external_timeout_path_to _ftm_path; then
    printf -v "$1" '%s' "${_ftm_path##*/}"
  elif command -v perl >/dev/null 2>&1; then
    printf -v "$1" '%s' perl
  else
    printf -v "$1" '%s' bash
  fi
}

# True when stdin is a pipe or file. A terminal is not a redirected payload,
# and a closed stdin cannot be duplicated: the dup on a builtin fails without
# running it, and Bash restores fd 3 afterwards either way.
fm_timeout_stdin_is_redirected() {
  [ ! -t 0 ] && { true 3<&0; } 2>/dev/null
}

# Background "$@" and keep a redirected stdin. A non-interactive bash assigns
# /dev/null to an async command's stdin, then applies explicit redirections, so
# 0<&3 restores the dup. The group redirection is undone when the group ends,
# and 3<&- keeps the spare fd out of the child. A terminal or closed stdin gets
# an explicit /dev/null: under set -m (the bash mechanism) bash skips its
# implicit one, which would hand the terminal to a background process group.
fm_timeout_background() {
  if fm_timeout_stdin_is_redirected; then
    { "$@" 0<&3 3<&- & } 3<&0
  else
    "$@" </dev/null &
  fi
}

fm_bash_timeout_child() {
  local status_file=$1 command_rc
  shift
  set +m
  "$@"
  command_rc=$?
  printf '%s\n' "$command_rc" > "$status_file"
  exit "$command_rc"
}

fm_run_bash_timeout() {
  local seconds=$1 command_status deadline_status child_pid watchdog_pid command_rc recorded_rc monitor_was_on=0
  shift
  command_status=$(mktemp "${TMPDIR:-/tmp}/fm-bash-timeout-command.XXXXXX" 2>/dev/null) || return 124
  deadline_status="${command_status}.deadline"
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m
  fm_timeout_background fm_bash_timeout_child "$command_status" "$@"
  child_pid=$!
  (
    set +m
    sleep "$seconds"
    printf 'expired\n' > "$deadline_status"
    kill -TERM -- "-$child_pid" 2>/dev/null || true
    sleep 0.2
    kill -KILL -- "-$child_pid" 2>/dev/null || true
    exit 124
  ) &
  watchdog_pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m

  if wait "$child_pid" 2>/dev/null; then
    command_rc=0
  else
    command_rc=$?
  fi
  if [ -s "$deadline_status" ]; then
    wait "$watchdog_pid" 2>/dev/null || true
    command_rc=124
  else
    kill -TERM -- "-$watchdog_pid" 2>/dev/null || kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    recorded_rc=$(cat "$command_status" 2>/dev/null || true)
    case "$recorded_rc" in ''|*[!0-9]*) ;; *) command_rc=$recorded_rc ;; esac
  fi
  rm -f "$command_status" "$deadline_status" 2>/dev/null || true
  return "$command_rc"
}

fm_run_external_timeout() {
  local runner=$1 seconds=$2 status_file runner_pid runner_rc command_rc
  shift 2
  status_file=$(mktemp "${TMPDIR:-/tmp}/fm-timeout-status.XXXXXX" 2>/dev/null) || return 124
  # Run the executable path asynchronously (never a bare name: that is the omp
  # timeout builtin, and backgrounding it leaves $! empty) so its pid - also
  # the process-group id created by GNU/BSD timeout without --foreground -
  # remains available for cleanup. fm_timeout_background keeps a redirected
  # stdin across that async assignment.
  # A shell wrapper can exit promptly on TERM while one of its descendants
  # ignores TERM; timeout then considers the command finished and does not send
  # its configured KILL. Explicitly reap that leftover group on a real timeout.
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  fm_timeout_background "$runner" -k 1 "$seconds" bash -c '
    status_file=$1
    shift
    "$@"
    command_rc=$?
    printf "%s\n" "$command_rc" > "$status_file"
    exit "$command_rc"
  ' _ "$status_file" "$@"
  runner_pid=$!
  if wait "$runner_pid"; then
    runner_rc=0
  else
    runner_rc=$?
  fi
  # The wrapper writes one status line; anything else fails the digit check.
  command_rc=
  { IFS= read -r command_rc < "$status_file"; } 2>/dev/null || :
  rm -f "$status_file" 2>/dev/null || true
  case "$command_rc" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$command_rc" -le 255 ]; then
        case "$runner_rc" in
          124) [ "$command_rc" -lt 128 ] && return "$command_rc" ;;
          *) return "$command_rc" ;;
        esac
      fi
      ;;
  esac
  case "$runner_rc" in
    124|137)
      kill -KILL -- "-$runner_pid" 2>/dev/null || true
      return 124
      ;;
    *) return "$runner_rc" ;;
  esac
}

fm_run_timed() {  # <seconds> <command...>
  local seconds=$1 timeout_path mechanism
  shift
  fm_timeout_mechanism_to mechanism
  case "$mechanism" in
    timeout|gtimeout)
      fm_external_timeout_path_to timeout_path || return 127
      fm_run_external_timeout "$timeout_path" "$seconds" "$@"
      ;;
    perl)
      local saved_traps='' caller_trap signal runner_pid='' interrupted='' runner_rc monitor_was_on=0
      # Bash 4.3+ drops inherited inactive trap strings on any trap change.
      # Older Bash retains them across a reset, so save only strings it clears.
      trap - KILL
      for signal in INT HUP TERM; do
        caller_trap=$(trap -p "$signal")
        trap - "$signal"
        if [ "$caller_trap" != "$(trap -p "$signal")" ]; then
          saved_traps="$saved_traps
$caller_trap"
        fi
      done
      # wait on an asynchronous runner so Bash handles a process-directed signal
      # immediately instead of deferring the trap until a foreground Perl exits.
      trap 'interrupted=INT; [ -z "$runner_pid" ] || kill -INT "$runner_pid" 2>/dev/null || true' INT
      trap 'interrupted=HUP; [ -z "$runner_pid" ] || kill -HUP "$runner_pid" 2>/dev/null || true' HUP
      trap 'interrupted=TERM; [ -z "$runner_pid" ] || kill -TERM "$runner_pid" 2>/dev/null || true' TERM
      case $- in *m*) monitor_was_on=1 ;; esac
      set -m
      perl -MPOSIX=WNOHANG,setpgid -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e '
        my $bound = shift;
        my ($signal, $kill_at, $result) = (0, 0, 0);
        for my $entry ([HUP => 1], [INT => 2], [TERM => 15]) {
          my ($name, $number) = @$entry;
          $SIG{$name} = sub { $signal ||= $number };
        }
        my $pid = fork;
        exit 127 unless defined $pid;
        if (!$pid) {
          $SIG{$_} = "DEFAULT" for qw(INT HUP TERM);
          setpgid(0, 0);
          exec @ARGV;
          exit 127;
        }
        # Both sides establish the group before the parent can signal it.
        setpgid($pid, $pid);
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + $bound;
        while (1) {
          if (!$kill_at && ($signal || clock_gettime(CLOCK_MONOTONIC) >= $deadline)) {
            $result = $signal ? 128 + $signal : 124;
            $kill_at = clock_gettime(CLOCK_MONOTONIC) + 0.2;
            kill "TERM", -$pid;
          }
          my $done = waitpid $pid, WNOHANG;
          if ($done == $pid) {
            my $status = $?;
            kill "KILL", -$pid if $kill_at;
            exit($kill_at ? $result : ($status & 127) ? 128 + ($status & 127) : $status >> 8);
          }
          exit 127 if $done == -1;
          if ($kill_at && clock_gettime(CLOCK_MONOTONIC) >= $kill_at) {
            kill "KILL", -$pid;
            waitpid $pid, 0;
            exit $result;
          }
          select undef, undef, undef, 0.02;
        }
      ' -- "$seconds" "$@" <&0 &
      runner_pid=$!
      [ "$monitor_was_on" -eq 1 ] || set +m
      [ -z "$interrupted" ] || kill -"$interrupted" "$runner_pid" 2>/dev/null || true
      while :; do
        if wait "$runner_pid"; then runner_rc=0; else runner_rc=$?; fi
        # A trap interrupts wait before the runner has finished its cleanup.
        kill -0 "$runner_pid" 2>/dev/null || break
      done
      trap - INT HUP TERM
      eval "$saved_traps"
      [ -z "$interrupted" ] || kill -s "$interrupted" "$(exec perl -e 'print getppid()')"
      case "$interrupted" in
        INT) return 130 ;;
        HUP) return 129 ;;
        TERM) return 143 ;;
      esac
      return "$runner_rc"
      ;;
    bash) fm_run_bash_timeout "$seconds" "$@" ;;
    *) return 124 ;;
  esac
}

fm_timed_out() {  # <status>
  case ${1:-} in
    124 | 137) return 0 ;;
  esac
  return 1
}

# The perl watchdog forks the command into its own process group (both sides
# call setpgid, so the group exists before either can signal it) and polls
# waitpid(WNOHANG) against wall-clock deadlines rather than using alarm+die,
# which keeps the bound off perl's platform-dependent syscall-restart signal
# semantics and off the drift of counting sleep intervals.
fm_exec_timed() {  # <seconds> <grace-seconds> <command...>
  local seconds=${1:-} grace=${2:-} value owner timeout_path footprint_kib
  for value in "$seconds" "$grace"; do
    case "$value" in
      '' | 0* | *[!0-9]*)
        echo "fm_exec_timed: usage: fm_exec_timed <positive-seconds> <positive-grace-seconds> <command> [args...]" >&2
        exit 125
        ;;
    esac
  done
  shift 2
  if [ "$#" -eq 0 ]; then
    echo "fm_exec_timed: usage: fm_exec_timed <positive-seconds> <positive-grace-seconds> <command> [args...]" >&2
    exit 125
  fi
  owner=${FM_EXEC_TIMED_OWNER_PID:-$$}
  unset FM_EXEC_TIMED_OWNER_PID
  footprint_kib=${FM_EXEC_TIMED_FOOTPRINT_KIB:-0}
  unset FM_EXEC_TIMED_FOOTPRINT_KIB
  case "$footprint_kib" in
    *[!0-9]* | '')
      echo "fm_exec_timed: FM_EXEC_TIMED_FOOTPRINT_KIB must be a positive KiB count, got $footprint_kib" >&2
      exit 125
      ;;
  esac
  if command -v perl >/dev/null 2>&1; then
    exec perl -MPOSIX=WNOHANG,setpgid -MTime::HiRes=time -e '
      my ($bound, $grace, $owner, $shell_parent, $footprint_kib) = (shift, shift, shift, shift, shift);
      $footprint_kib += 0;
      # exec preserves the shell PID, including in Bash 3.2 subshells where
      # BASHPID is unavailable. Keep the pre-exec parent for startup races.
      $owner = $shell_parent if $owner == $$;
      my $parent = getppid();
      my ($pid, $pending, $kill_at, $timed_out) = (0, "", 0, 0);
      for my $sig (qw(TERM INT HUP)) {
        $SIG{$sig} = sub {
          if ($pid) { kill $sig, -$pid } else { $pending = $sig }
          $kill_at ||= time + $grace;
        };
      }
      my $child = fork;
      exit 127 unless defined $child;
      if ($child == 0) {
        $SIG{$_} = "DEFAULT" for qw(TERM INT HUP);
        setpgid(0, 0);
        exec @ARGV;
        exit 127;
      }
      setpgid($child, $child);
      $pid = $child;
      kill $pending, -$pid if $pending;
      my $deadline = time + $bound;
      my ($memory_end, $footprint_next, $footprint_error) = (0, 0, "");
      # The physical footprint in KiB summed over the command group, or undef
      # when it cannot be read. Darwin only: proc_info (syscall 336) lists the
      # group (call 1, PROC_PGRP_ONLY 2) and reads the rusage_info_v0 of each
      # member (call 9), whose phys_footprint follows a 16-byte uuid and seven
      # 64-bit counters. A member that exits between the two calls (ESRCH) no
      # longer uses memory.
      sub group_footprint_kib {
        $footprint_error = "only macOS is supported", return undef unless $^O eq "darwin";
        my $list = "\0" x 65536;
        my $bytes = syscall(336, 1, 2, $pid + 0, 0, $list, length($list));
        if ($bytes < 0) { $footprint_error = "group listing: $!"; return undef }
        my $total = 0;
        for my $member (grep { $_ > 0 } unpack("l*", substr($list, 0, $bytes))) {
          my $usage = "\0" x 256;
          if (syscall(336, 9, $member + 0, 0, 0, $usage, 0) == 0) {
            $total += (unpack("x16 Q8", $usage))[7];
          } elsif (!$!{ESRCH}) {
            $footprint_error = "process $member: $!";
            return undef;
          }
        }
        return int($total / 1024);
      }
      sub finish {
        my $status = shift;
        kill "KILL", -$pid if $kill_at;
        exit 124 if $timed_out;
        exit $memory_end if $memory_end;
        exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
      }
      while (1) {
        my $done = waitpid $pid, WNOHANG;
        finish($?) if $done == $pid;
        exit 127 if $done == -1;
        if ($footprint_kib && !$kill_at && time >= $footprint_next) {
          $footprint_next = time + 0.25;
          # A member caught mid-exit can refuse one read, so only a refusal
          # that lasts three reads in a row counts as unreadable.
          my $used = group_footprint_kib();
          for (1 .. 2) {
            last if defined $used;
            select undef, undef, undef, 0.05;
            $used = group_footprint_kib();
          }
          if (!defined $used) {
            # A member that is gone already is not a reading failure.
            $done = waitpid $pid, WNOHANG;
            finish($?) if $done == $pid;
            print STDERR "fm_exec_timed: cannot read the memory footprint of $ARGV[0] ($footprint_error); ending it rather than letting it run unmeasured\n";
            $memory_end = 122;
          } elsif ($used > $footprint_kib) {
            print STDERR "fm_exec_timed: $ARGV[0] reached a memory footprint of $used KiB, over its limit of $footprint_kib KiB; ending it\n";
            $memory_end = 123;
          }
          if ($memory_end) {
            $kill_at = time + $grace;
            kill "TERM", -$pid;
          }
        }
        if ($kill_at) {
          if (time >= $kill_at) {
            kill "KILL", -$pid;
            waitpid $pid, 0;
            finish($?);
          }
        } elsif (time >= $deadline) {
          $timed_out = 1;
          $kill_at = time + $grace;
          kill "TERM", -$pid;
        } elsif (getppid() != $parent || !kill(0, $owner)) {
          $kill_at = time + $grace;
          kill "TERM", -$pid;
        }
        select undef, undef, undef, 0.05;
      }
    ' -- "$seconds" "$grace" "$owner" "$PPID" "$footprint_kib" "$@"
  elif [ "$footprint_kib" -gt 0 ]; then
    printf 'fm_exec_timed: cannot limit the memory of %s: the footprint watchdog needs perl\n' "${1##*/}" >&2
    exit 127
  elif fm_external_timeout_path_to timeout_path; then
    exec "$timeout_path" -k "$grace" "$seconds" "$@"
  fi
  printf 'fm_exec_timed: cannot bound %s within %ss: none of perl, timeout, or gtimeout is available\n' "${1##*/}" "$seconds" >&2
  exit 127
}
