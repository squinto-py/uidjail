#!/usr/bin/env bash
# Runs every test in parallel, offline. Usage: tests/run.sh [test_name...]
# Set UIDJAIL or PROBE to test another copy of bin/uidjail or bin/sameuid-probe. The tests signal only processes that they start.
# shellcheck disable=SC2016,SC2317,SC2329 # Code in single quotes runs in another shell, and so do exported functions.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
root=$PWD
jail=${UIDJAIL:-$root/bin/uidjail}
probe=${PROBE:-$root/bin/sameuid-probe}

fail() { local text="$*"; echo "FAIL $name: ${text//$'\n'/|}"; exit 1; }
skip() { echo "skip $name: $*"; exit 0; }
equal() { [ "$1" = "$2" ] || fail "$3: got '$1', want '$2'"; }

# fake COMMAND CODE: puts a script before COMMAND in PATH. It runs the code, and then the real command with its arguments.
# Process 1 of the jail takes no functions from the environment, so a test can change its commands only like this.
fake() {
  if [ -z "${fakes-}" ]; then
    fakes=$(mktemp -d)
    export fakes
    trap 'rm -rf "$fakes"' EXIT
  fi
  printf '#!%s\n%s\nexec %q "$@"\n' "$(type -P bash)" "$2" "$(type -P "$1")" > "$fakes/$1"
  chmod +x "$fakes/$1"
  PATH=$fakes:$PATH
}

# start CODE: runs bash code in the jail in the background, as $job, and waits until it prints a line.
start() {
  exec {output}< <(trap - INT QUIT; exec "$jail" bash -c "$1" 2>&1)
  job=$!
  read -r -t 30 <&"$output" || fail "the job did not start"
}
# finished WANT: compares the rest of the output and the exit status. The output ends when the last process of the job ends.
finished() {
  local out rc=0
  out=$(timeout 10 cat <&"$output" || echo "a process still runs")
  wait "$job" || rc=$?
  equal "${out:+$out$'\n'}rc $rc" "$1" "output and exit status"
}

test_probe_is_closed_in_the_jail() {
  local out rc=0
  # uidjail hides the bus sockets in /run only.
  out=$(DBUS_SESSION_BUS_ADDRESS='' "$probe" "$jail") || rc=$?
  grep -q 'kill -0.*OPEN *closed$' <<< "$out" || fail "no control for signals: $out"
  equal "$rc" 0 "exit status"
}

test_probe_reports_holes_and_broken_wrappers() {
  local rc=0
  "$probe" > /dev/null || rc=$?
  equal "$rc" 1 "exit status without a wrapper"
  rc=0; "$probe" false 2> /dev/null || rc=$?
  equal "$rc" 2 "exit status for a wrapper that does not run the probe"
}

test_probe_works_in_wrappers_that_replace_variables() {
  # systemd-run replaces every ${...} in the arguments.
  local rc=0
  # shellcheck disable=SC2016
  "$probe" bash -c '[[ $* != *"\${"* ]] || exit; exec "$@"' bash > /dev/null || rc=$?
  equal "$rc" 1 "exit status"
}

test_probe_finds_a_new_cgroup_mount_without_sys() {
  hide_sys() { unshare --user --map-root-user --mount bash -c 'mount -t tmpfs tmpfs /sys; exec "$@"' bash "$@"; }
  local out
  grep -q 'new namespace .*OPEN' <<< "$("$probe")" || skip "a new cgroup mount does not work here"
  out=$("$probe" bash -c "$(declare -f hide_sys); hide_sys \"\$@\"" bash) || :
  grep -q 'new namespace .*OPEN *OPEN$' <<< "$out" || fail "$out"
}

test_probe_finds_a_bus_outside_run() {
  command -v python3 > /dev/null || skip "no python3"
  local folder address out
  folder=$(mktemp -d)
  exec {ready}< <(exec python3 -c '
import socket, sys, time
sockets = [socket.socket(socket.AF_UNIX) for _ in range(2)]
for s, name in zip(sockets, (sys.argv[1] + "/a bus", "\0" + sys.argv[1])):
    s.bind(name)
    s.listen()
print(flush=True)
time.sleep(60)' "$folder")
  read -r <&"$ready"
  for address in "unix:path=$folder/a%20bus,guid=1" "tcp:host=localhost;unix:guid=1,abstract=$folder" "unix:path=$folder/none"; do
    out+=$(DBUS_SESSION_BUS_ADDRESS=$address "$probe" "$jail" | grep -o 'D-Bus.*')$'\n'
  done
  kill $!
  rm -r "$folder"
  equal "$(grep -c 'OPEN *OPEN$' <<< "$out")" 2 "number of open sockets in $out"
}

test_a_new_cgroup_namespace_is_refused() {
  # The probe can only show this hole if you own the cgroup that the tests run in. This test always can.
  unshare --user --map-root-user --cgroup true 2> /dev/null || skip "no cgroup namespaces here"
  "$jail" unshare --user --map-root-user true || fail "no nested user namespace"
  "$jail" unshare --user --map-root-user --cgroup true 2> /dev/null && fail "a new cgroup namespace works"
  return 0
}

test_working_directory_in_run_is_the_new_run() {
  cd /run || fail "no /run"
  [ "$(ls -A .)" != "$("$jail" ls -A /run)" ] || skip "/run has nothing to hide here"
  equal "$("$jail" ls -A .)" "$("$jail" ls -A /run)" "the working directory"
}

test_a_hidden_working_directory_runs_nothing() {
  equal "$(with_new_run 'mkdir /run/hidden; cd /run/hidden; "$1" echo ran 2> /dev/null; echo $?')" 125 output
  equal "$(with_new_run 'mkdir /run/hidden; cd /run/hidden; cd /proc/self/cwd; "$1" echo ran 2> /dev/null; echo $?')" 125 "output for /proc/self/cwd"
  equal "$(with_new_run 'mkdir /run/m; mount -t tmpfs m /run/m; cd /run/m; umount -l /run/m
    PWD=/tmp "$1" echo ran 2> /dev/null; PWD=-P "$1" echo ran 2> /dev/null; echo $?')" 125 "output for a folder without a path"
}

test_working_directory_in_sys_is_read_only() {
  cd "/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)" || skip "no cgroup v2"
  local try='(: >> cgroup.kill) 2> /dev/null && echo opens || echo closed'
  [ "$(bash -c "$try")" = opens ] || skip "cannot open cgroup.kill outside either"
  equal "$("$jail" bash -c "$try")" closed "cgroup.kill in the working directory"
}

test_every_mount_under_sys_is_read_only() {
  # This covers the mounts that the job can reach. The jail has mounts over mounts. The last one for a folder is the one that programs see.
  local out
  out=$("$jail" bash -c 'declare -A f; while read -r _ _ _ _ dir flags _; do f[$dir]=$flags; done < /proc/self/mountinfo
    for d in "${!f[@]}"; do [[ $d != /sys* || ${f[$d]} = ro* ]] || [ ! -e "$d" ] || echo "$d"; done; echo "${f[/sys]%%,*}"')
  equal "$out" ro "writable mounts, then the state of /sys"
}

test_a_term_signal_stops_the_job() {
  start 'echo; exec sleep 20'
  kill "$job"
  finished "rc 143"
}

test_the_job_can_clean_up_after_a_signal() {
  start 'trap "echo bye; exit 5" TERM; echo; sleep 20 & wait'
  kill "$job"
  finished $'bye\nrc 5'
}

test_other_signals_reach_the_job_too() {
  (trap 'exit 0' QUIT; kill -QUIT "$BASHPID"; exit 1) || skip "the tests started with SIGQUIT ignored"
  local signal
  for signal in QUIT USR1 USR2; do
    start "trap 'echo bye; exit 5' $signal; echo; sleep 20 & wait"
    kill -s "$signal" "$job"
    finished $'bye\nrc 5'
  done
}

test_the_job_can_clean_up_after_a_hangup() {
  (trap 'exit 0' HUP; kill -HUP "$BASHPID"; exit 1) || skip "the tests started with SIGHUP ignored"
  start 'trap "sleep 0.1; echo bye; exit 5" HUP; echo; sleep 20 & wait'
  kill -HUP "$job"
  finished $'bye\nrc 5'
}

test_a_dying_jail_prints_nothing() {
  start 'echo; exec sleep 20'
  kill -9 "$(cat "/proc/$job/task/$job/children")" # The only child of uidjail is unshare, which holds the jail.
  finished "rc 137"
}

test_repeated_signals_keep_the_exit_status() {
  # The signals must arrive while the job ends, so this tries many times.
  local out
  out=$(for _ in $(seq 40); do
    {
      exec {ready}< <(exec "$jail" bash -c 'trap "exit 5" TERM; echo; sleep 20 > /dev/null & wait')
      read -r <&"$ready"
      for _ in 1 2 3 4 5; do kill $!; sleep 0.002; done
      wait $!
      echo $?
    } 2> /dev/null &
  done; wait)
  equal "$(sort <<< "$out" | uniq -c | tr -s ' ')" " 40 5" "number of runs and their exit status"
}

test_a_kill_signal_leaves_no_job() {
  start 'echo; exec sleep 20'
  kill -9 "$job"
  finished "rc 137"
}

test_a_signal_during_setup_runs_nothing() {
  # The first mount reports that setup has started, and then takes a while.
  fake mount '[ -e "$fakes/waited" ] || { : > "$fakes/waited"; echo; sleep 1; }'
  start "echo ran"
  kill "$job"
  finished "rc 125"
}

test_early_signals_are_not_lost() {
  # The last call of realpath is just before the command starts. It prints a line, so that half of the signals come around then.
  fake realpath '[ "$*" != . ] || echo >&2'
  local out i ready
  out=$(for i in $(seq 0 19); do
    { "$jail" sleep 3 & sleep "0.0$((100 + i * 20))"; kill $!; wait $!; echo $?; } 2> /dev/null &
    {
      exec {ready}< <(exec "$jail" sleep 3 2>&1)
      read -r <&"$ready"
      sleep "$(printf 0.%03d $((i * i / 2)))"
      kill $!
      wait $!
      echo $?
    } 2> /dev/null &
  done; wait)
  # 143 also covers a signal before uidjail sets its traps.
  [ "$(grep -cxE '125|143' <<< "$out")" = 40 ] || fail "exit statuses: $(sort <<< "$out" | uniq -c | tr -s ' \n' ' ')"
}

test_a_missing_namespace_runs_nothing() {
  equal "$(unshare --user --map-root-user bash -c 'echo 0 > /proc/sys/user/max_mnt_namespaces; "$1" echo ran 2> /dev/null; echo $?' bash "$jail")" 125 output
}

nothing_runs() { # nothing_runs WHAT
  local out rc=0
  out=$("$jail" echo ran 2>&1) || rc=$?
  equal "$out" "uidjail: setup failed, so the command did not run" "output with $1"
  equal "$rc" 125 "exit status with $1"
}
test_a_failed_step_runs_nothing() {
  fake mount '[[ $* != *mqueue* && $* != *remount* ]] || exit 1'
  nothing_runs "a failed mount"
}
test_an_unreadable_mount_table_runs_nothing() {
  fake cat '[ "$*" != /proc/self/mountinfo ] || exit 1'
  nothing_runs "a failed read"
}
test_an_empty_mount_table_runs_nothing() {
  fake cat '[ "$*" != /proc/self/mountinfo ] || exit 0'
  nothing_runs "an empty table"
}
test_an_unknown_dns_file_runs_nothing() {
  fake realpath '[ "$1" != -m ] || exit 1'
  nothing_runs "a failed realpath"
}
test_a_failed_sort_runs_nothing() {
  fake sort 'cat > /dev/null; exit 1'
  nothing_runs "a failed sort"
}
test_no_second_user_namespace_runs_nothing() {
  equal "$(unshare --user --map-root-user bash -c 'echo 1 > /proc/sys/user/max_user_namespaces; "$1" echo ran 2> /dev/null; echo $?' bash "$jail")" 125 output
}

test_code_from_the_environment_does_not_run_in_process_1() {
  local file
  file=$(mktemp)
  echo '[ $$ != 1 ] || echo "BASH_ENV ran in process 1"' > "$file"
  mkdir() { [ $$ != 1 ] || echo "a function ran in process 1"; command mkdir "$@"; }
  export -f mkdir
  equal "$(BASH_ENV=$file "$jail" bash -c 'echo "$BASH_ENV"; declare -F mkdir' 2>&1)" "$file"$'\n'mkdir "the environment of the job"
  rm "$file"
}

test_the_job_does_not_ignore_interrupts() {
  (trap 'exit 0' INT; kill -INT "$BASHPID"; exit 1) || skip "the tests started with SIGINT ignored"
  equal "$("$jail" grep SigIgn /proc/self/status)" "$(grep SigIgn /proc/self/status)" "ignored signals"
}

test_killing_its_process_group_stays_inside() {
  equal "$(setsid -w bash -c '"$1" bash -c "kill -9 0"; echo caller lives' bash "$jail" 2> /dev/null)" "caller lives" output
  equal "$("$jail" bash -c 'trap "echo caught" USR1; kill -USR1 0; sleep 0.2; echo job lives' 2>&1)" $'caught\njob lives' "the job signals its own group"
}

test_the_job_has_no_terminal() {
  command -v script > /dev/null || skip "no script command"
  local try='(: < /dev/tty) 2> /dev/null && echo terminal || echo none'
  equal "$(script -qec "bash -c '$try'" /dev/null < /dev/null | tr -d '\r')" terminal "without the jail"
  equal "$(script -qec "'$jail' bash -c '$try'" /dev/null < /dev/null | tr -d '\r')" none "in the jail"
}

test_the_command_runs_as_it_would_outside() {
  local code='cat; id -u; id -g; pwd; echo "$X" "$1"; echo err >&2; exit 7' want got
  want=$(echo in | X='a  b' bash -c "$code" bash 'c  d' 2>&1; echo $?)
  got=$(echo in | X='a  b' "$jail" bash -c "$code" bash 'c  d' 2>&1; echo $?)
  equal "$got" "$want" "input, output, ids, folder, arguments, environment, exit status"
  equal "$("$jail" grep CapEff /proc/self/status)" $'CapEff:\t0000000000000000' capabilities
  equal "$("$jail" bash -c 'ls /proc/self/fd | wc -l' 5< /dev/null)" "$(bash -c 'ls /proc/self/fd | wc -l' 5< /dev/null)" "open files"
  equal "$("$jail" echo works <&-)" works "output with a closed input"
  equal "$("$jail" bash -c 'echo works >&2' 2>&1 >&-)" works "errors with a closed output"
  equal "$("$jail" echo works 2>&-)" works "output with a closed error output"
  equal "$("$jail" no-such-command 2> /dev/null; echo $?)" 127 "exit status for a missing command"
}

test_orphans_are_reaped_and_end_with_the_command() {
  # The command is a sleep, which reaps nothing.
  start 'echo; setsid sleep 20 & (setsid sleep 0.1 &)
    (sleep 1; cat /proc/[0-9]*/stat 2> /dev/null | grep -c ") Z ") & exec sleep 3'
  finished $'0\nrc 0'
}

test_nothing_runs_after_uidjail_returns() {
  # Orphans run until process 1 ends, so uidjail must wait for that and not only for the exit status. Here, process 1
  # takes a second to end after it reports the status. It is a bash that reads the script with another "echo".
  fake bash 'if [ "${3-}" = --inside ]; then exec '"$(type -P bash)"' -p -c '\''
    echo() { builtin echo "$@"; [ "$*" != 7 ] || { sleep 1; : > "$fakes/ended"; }; }; . "$@"'\'' bash "${@:2}"; fi'
  "$jail" bash -c 'exit 7'
  equal $? 7 "exit status"
  [ -e "$fakes/ended" ] || fail "process 1 still ran"
}

test_terminals_and_shared_memory_are_new() {
  equal "$("$jail" bash -c 'ls /dev/pts; ls -A /dev/shm')" ptmx "terminals and shared memory"
  [ "$("$jail" stat -c %d /dev/pts)" != "$(stat -c %d /dev/pts)" ] || fail "shares terminals"
  [ "$("$jail" readlink /proc/self/ns/ipc)" != "$(readlink /proc/self/ns/ipc)" ] || fail "shares System V IPC"
  [ -d /dev/mqueue ] || return 0
  [ "$("$jail" stat -c %d /dev/mqueue)" != "$(stat -c %d /dev/mqueue)" ] || fail "shares message queues"
}

test_new_terminals_work() {
  command -v script > /dev/null || skip "no script command"
  equal "$("$jail" script -qec 'echo works' /dev/null | tr -d '\r')" works "a terminal in the jail"
}

test_run_has_no_sockets_and_is_read_only() {
  local out
  command -v find > /dev/null || fail "the tests need find"
  out=$("$jail" find /run -type s 2> /dev/null)
  [[ $out =~ ^(/run/nscd/socket)?$ ]] || fail "sockets: $out"
  [ "$("$jail" stat -c %d /run)" != "$(stat -c %d /run)" ] || fail "/run is not new"
  "$jail" bash -c ': > /run/x' 2> /dev/null && fail "/run is writable"
  "$jail" bash -c ': > /dev/shm/x' || fail "/dev/shm is not writable"
}

test_dns_settings_stay_readable() {
  [ -r /etc/resolv.conf ] || skip "no /etc/resolv.conf"
  equal "$("$jail" cat /etc/resolv.conf)" "$(cat /etc/resolv.conf)" /etc/resolv.conf
  [[ $(realpath /etc/resolv.conf) = /run/* ]] || skip "it is readable, but it does not link into /run here"
}

test_keep_brings_back_a_path() {
  local d found=
  for d in /run/*/; do
    d=${d%/}
    if [[ $d != /run/nscd && $d != /run/systemd && ! -L $d && -d $d ]]; then found=$d; break; fi
  done
  [ "$found" ] || skip "/run has no folder to keep"
  "$jail" test -e "$d" && fail "$d is there without --keep"
  "$jail" --keep "$d" test -d "$d" || fail "$d is not there with --keep"
  equal "$("$jail" --keep /etc true 2> /dev/null; echo $?)" 2 "exit status for a path outside /run"
  equal "$("$jail" --keep /run/../etc true 2> /dev/null; echo $?)" 2 "exit status for a path that leaves /run"
  equal "$("$jail" --keep /run/no-such-path true 2> /dev/null; echo $?)" 2 "exit status for a missing path"
}

with_new_run() { # with_new_run CODE: runs the code with a /run that it can fill. "$1" is the jail.
  unshare --user --map-root-user --mount bash -c '
    set -e
    mount -t tmpfs tmpfs /dev/shm
    mkdir /dev/shm/run
    if [ -L /run/current-system ]; then cp -P /run/current-system /dev/shm/run; fi
    mount --rbind /dev/shm/run /run
    hash -r # On NixOS, bash remembers a "mount" in the old /run.
    set +e
    eval "$2"' bash "$jail" "$1" 2>&1
}

test_kept_paths_are_read_only() {
  equal "$(with_new_run 'mkdir "/run/a b"
    "$1" --keep "/run/a b" bash -c "[ -d \"/run/a b\" ] && ! mkdir \"/run/a b/x\" 2> /dev/null && echo read-only"')" \
    read-only "a kept folder with a space in its name"
}

test_overlapping_kept_paths_change_nothing_outside() {
  equal "$(with_new_run 'mkdir /run/d /run/x; echo 1 > /run/d/f; echo 2 > /run/d/g; echo 3 > /run/x/f; ln -s /run/x /run/link
    "$1" --keep /run/d/f --keep /run/d/f cat /run/d/f
    "$1" --keep /run/d --keep /run/d/f cat /run/d/f
    "$1" --keep /run/d/f --keep /run/d cat /run/d/g
    "$1" --keep /run/link --keep /run/link --keep /run/link/f --keep /run/x cat /run/link/f
    ln -s x /run/a; "$1" --keep /run/a --keep /run/a/f --keep /run/x cat /run/a/f; "$1" --keep /run/a --keep /run/a/f cat /run/a/f
    mkdir /run/b; ln -s ../x /run/b/link; "$1" --keep /run/b --keep /run/b/link/f --keep /run/x cat /run/b/link/f
    echo outside; cat /run/d/f /run/d/g /run/x/f; ls -A /run/x')" $'1\n1\n2\n3\n3\n3\n3\noutside\n1\n2\n3\nf' "files in the jail, then outside"
}

test_default_paths_can_be_kept_too() {
  local f dns some=
  dns=$(realpath -m /etc/resolv.conf)
  for f in /run/current-system "$dns" "${dns%/*}"; do
    [[ $f = /run/?* && -e $f ]] || continue
    some=1
    "$jail" --keep "$f" test -e "$f" || fail "--keep $f"
    "$jail" --keep="$f" test -e "$f" || fail "--keep=$f"
  done
  [ "$some" ] || skip "the jail keeps nothing by default here"
}

test_the_job_cannot_undo_the_jail() {
  # PID 1 of the jail still has capabilities over the mounts.
  "$jail" nsenter -t 1 -U -m true 2> /dev/null && fail "entered the namespaces of PID 1"
  "$jail" bash -c ': >> /proc/1/mem' 2> /dev/null && fail "opened the memory of PID 1"
  "$jail" ls /proc/1/cwd/ > /dev/null 2>&1 && fail "reached the working directory of PID 1"
  local sockets cgroup
  sockets=$("$jail" unshare --user --map-root-user --mount bash -c 'umount /run; umount -l /run; echo ran; find /run -type s' 2> /dev/null)
  [[ $sockets =~ ^ran($'\n'/run/nscd/socket)?$ ]] || fail "umount uncovered $sockets"
  cgroup=/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)
  "$jail" unshare --user --map-root-user --mount bash -c \
    'mount -o remount,rw /sys; mount -o remount,bind,rw /sys/fs/cgroup; umount -l /sys; : >> "$1/cgroup.kill"' bash "$cgroup" 2> /dev/null &&
    fail "a nested namespace opened cgroup.kill"
  return 0
}

test_namespaces_nest() {
  equal "$("$jail" unshare --user --map-root-user --mount --pid --fork echo works 2>&1)" works "unshare in the jail"
  equal "$("$jail" "$jail" echo works 2>&1)" works "uidjail in uidjail"
}

test_usage() {
  equal "$("$jail" 2> /dev/null; echo $?)" 2 "exit status without a command"
  equal "$("$jail" --nope true 2> /dev/null; echo $?)" 2 "exit status for an unknown option"
  equal "$("$jail" --inside 1 1 1 0 true 2> /dev/null; echo $?)" 2 "exit status for --inside"
  equal "$("$jail" --keep 2> /dev/null; echo $?)" 2 "exit status for --keep without a path"
  equal "$("$jail" --keep '' true 2>&1)" "uidjail: --keep needs an existing path under /run" "the error for an empty path"
  equal "$("$jail" -- echo --keep)" --keep "arguments after --"
  [[ $("$jail" -h) = "usage: "* ]] || fail "-h"
  [[ $("$jail" --version) = "uidjail "* ]] || fail "--version"
}

test_the_guide_explains_every_line() {
  local line missing=
  while read -r line; do
    [[ -z $line || $line = '#'* ]] || grep -qF -- "$line" docs/how-it-works.md || missing+="$line; "
  done < bin/uidjail
  [ -z "$missing" ] || fail "docs/how-it-works.md lacks: $missing"
}

test_the_bubblewrap_equivalent_is_closed() {
  command -v bwrap > /dev/null || skip "no bwrap"
  "$probe" examples/bwrap-equivalent.sh > /dev/null || fail "a hole is open"
}

test_a_run_without_tests_fails() {
  local folder rc=0
  folder=$(mktemp -d)
  mkdir "$folder/tests"
  sed 's/^test_/no_/' tests/run.sh > "$folder/tests/run.sh"
  bash "$folder/tests/run.sh" > /dev/null 2>&1 || rc=$?
  rm -r "$folder"
  equal "$rc" 1 "exit status"
}

run_test() {
  name=$1
  trap - INT QUIT # Background jobs ignore these, and every child would inherit that.
  "$name" && echo "ok   $name"
}
if [ $# -eq 0 ]; then mapfile -t names < <(declare -F | sed -n 's/^declare -f \(test_\)/\1/p'); else names=("$@"); fi
[ ${#names[@]} -gt 0 ] || { echo "there are no tests" >&2; exit 1; }
results=$(for t in "${names[@]}"; do run_test "$t" & done; wait)
sort <<< "$results"
count() { grep -c "^$1" <<< "$results"; }
echo "$(count ok) passed, $(count FAIL) failed, $(count skip) skipped"
[ "$(count FAIL)" = 0 ] && [ $(($(count ok) + $(count skip))) = ${#names[@]} ]
