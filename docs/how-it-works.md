# How uidjail works, line by line

This page explains every line of [bin/uidjail](../bin/uidjail). A test fails if a line is missing here.

The kernel checks most actions between processes by user ID. A job that runs with your user ID passes those checks for all your other processes. uidjail doesn't change those checks. It gives the job its own view of the system, in which your other processes have no name.

The script runs in two parts. The first part runs outside and starts the namespaces. The second part is the same file, started again as process 1 inside them.

## Options

```bash
set -Eeuo pipefail
usage="usage: uidjail [--keep /run/PATH]... [--] COMMAND [ARG...]"
```

`set -e` stops the script at the first step that fails. The command is the last step, so it runs only when every protection is in place.

```bash
if [ "${1-}" != --inside ]; then
  keep=()
  while [ $# -gt 0 ]; do
    case $1 in
      --keep) path=$(realpath -sm -- "${2-}" 2>/dev/null) || path=''
        [[ $path = /run/?* && -e $path ]] || { echo "uidjail: --keep needs an existing path under /run" >&2; exit 2; }
        keep+=("$path"); shift 2 ;;
      --keep=*) set -- --keep "${1#*=}" "${@:2}" ;;
      --version) echo "uidjail 0.1.0"; exit ;;
      -h | --help) echo "$usage"; echo "--keep brings back a path that the jail hides, read-only."; exit ;;
      --) shift; break ;;
      -*) echo "$usage" >&2; exit 2 ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || { echo "$usage" >&2; exit 2; }
```

`--inside` marks the second part. Options end at the first word that isn't one, so the options of your command stay with your command. `realpath -sm` removes `..` from a path, so `/run/../etc` doesn't count as a path under `/run`.

## The namespaces

```bash
  for fd in 0 1 2; do [ -e "/proc/self/fd/$fd" ] || eval "exec $fd<>/dev/null"; done
  exec {in}<&0 {out}>&1
  exec {status}< <(
    trap - INT QUIT
    exec {report}>&1 <&"$in" >&"$out" {in}<&- {out}>&-
    exec setpriv --pdeathsig KILL setsid unshare --user --map-root-user --mount --ipc --pid --fork --kill-child --mount-proc \
      setsid bash -p "$(realpath "$0")" --inside "$report" "$(id -u)" "$(id -g)" "${#keep[@]}" "${keep[@]}" "$@"
  )
  exec {in}<&- {out}>&-
```

| Part | Why it is there |
| --- | --- |
| `trap - INT QUIT` | Since version 5.3, bash makes a process substitution ignore these two signals, and every child inherits that. This line undoes it |
| `setpriv --pdeathsig KILL` | If something kills uidjail with `SIGKILL`, the kernel kills the job too |
| `setsid`, first | The jail leaves your session. It has no controlling terminal, so it can't type into yours |
| `setsid`, second | The job also leaves the process group of `unshare`. `kill(0)` reaches a whole process group, and a process group can cross a PID namespace. Without this, a job that signals its own group could kill `unshare` |
| `--user --map-root-user` | A user namespace gives an ordinary user the capabilities that the next steps need. "Root" in it is still your user ID outside |
| `--mount` | Mounts made here stay here |
| `--ipc` | System V shared memory, semaphores, and message queues are new |
| `--pid --fork` | Processes outside have no PID here. A process without a PID can't be signaled, traced, or read |
| `--kill-child` | If `unshare` dies, process 1 dies. When process 1 dies, the kernel kills everything in the namespace |
| `--mount-proc` | `/proc` shows the new PID namespace |
| `bash -p` | Process 1 has power over the mounts, so no code from your environment may run in it. With `-p`, bash ignores `BASH_ENV` and exported functions. Your command still gets them |

The first line opens `/dev/null` for an input or output that is closed, because the next lines copy them.

The jail runs in a process substitution, `<( )`, which connects its output to a pipe that the outer shell reads as `status`. The `exec {report}` line keeps that pipe under a new number and gives the job your own input and output back. The last line closes the copies that the outer shell no longer needs.

The second part receives the number of the pipe, your user ID, your group ID, the `--keep` paths with their count, and the command.

## Signals

```bash
  ready='' canceled=''
  pass() {
    local init=''
    [ "$ready" ] || { canceled=1; kill -s KILL $! || :; return; }
    read -r init _ < "/proc/$!/task/$!/children" || :
    [ -z "$init" ] || kill -s "$1" -- "-$init" || :
  } 2>/dev/null
  trap 'pass INT' INT; trap 'pass TERM' TERM; trap 'pass HUP' HUP
  trap 'pass QUIT' QUIT; trap 'pass USR1' USR1; trap 'pass USR2' USR2
  next_line() { # next_line NAME
    until read -r -t 1 "$1" <&"$status"; do [ $? -gt 128 ] || return 1; done
  }
  trap '' ALRM # bash 5.2 uses this signal for "-t", and one that comes late would kill this shell.
  rc=''
  { next_line ready && next_line rc; } || :
  exec 2>/dev/null # bash 5.3 can print an internal warning when a signal arrives during the next line.
  trap '' INT TERM HUP QUIT USR1 USR2
  last=0; wait $! || last=$?
  if [ -z "$ready" ] || [ "$canceled" ]; then rc=125; fi
  exit "${rc:-$last}"
fi
```

`unshare` blocks `SIGINT` and `SIGTERM` while it waits. Without this part, `kill` on uidjail would do nothing until the job ended.

The only child of `unshare` is process 1 of the jail, and it leads the process group of the job. `pass` looks up that child and signals the group, so the job can clean up.

The kernel drops signals to process 1, because process 1 has no handler for them. So the process that becomes the command first writes `ready` to the pipe. Until then, `pass` kills the whole jail, and the exit status is 125. After that, the signal reaches a process that can receive it.

`next_line` reads one line from the pipe. bash runs a trap only between two steps of its own. If a signal comes after bash last looked for one, and just before the system call that waits for the pipe, bash learns of it only when that call returns. With a plain `read`, that is when the job ends, so the signal is lost. `-t 1` ends the call after a second. `read` then returns a status above 128, the trap runs, and the loop starts again. Any other failure means that the pipe is closed.

At the end, process 1 writes the exit status of the job to the pipe. If the jail dies first, the pipe closes without one, and uidjail uses the status of `unshare` from `wait`. The obvious way, `wait` in a loop, is wrong: when a second signal arrived just as the job ended, bash returned 127 or 143 instead of the job's status in 6 of 150 runs.

`wait` still runs every time, because processes that the job left behind can live a moment longer than the job. The kernel ends them before process 1 ends, and `unshare` waits for process 1. So when uidjail returns, nothing in the jail can still change your files.

## Inside: setup

```bash
[ $$ = 1 ] || { echo "uidjail: --inside is internal" >&2; exit 2; }
trap '[ $BASHPID != 1 ] || echo "uidjail: setup failed, so the command did not run" >&2; exit 125' ERR
report=$2 uid=$3 gid=$4 n=$5; shift 5
keep=("${@:1:n}"); shift "$n"
```

If a setup step fails, the trap ends the jail before the command starts. The `-E` in the first line of the script makes the trap work in functions too. It also works in subshells, and there it only exits, so that the message comes once.

## Inside: a function for read-only mounts

```bash
read_only() { # read_only FOLDER: remounts the folder and every mount under it
  local dir flags mounts
  local -A last
  mounts=$(cat /proc/self/mountinfo) # Not in the loop, where a failure would look like an empty list.
  while read -r _ _ _ _ dir flags _; do
    printf -v dir %b "${dir//\\/\\0}"
    if [[ $dir = "$1" || $dir = "$1"/* ]]; then last[$dir]=$flags; fi
  done <<< "$mounts"
  [ "${last[$1]-}" ]
  for dir in "${!last[@]}"; do
    [ -e "$dir" ] || continue # Only root can enter the folder that it is in, so the job can't reach it either.
    mount -o "remount,bind,${last[$dir]/#rw/ro}" "$dir"
  done
}
```

A read-only mount doesn't change the mounts under it, so each one needs its own remount. `/proc/self/mountinfo` lists them with their current flags, which must stay, because the kernel refuses to drop them. When two mounts cover the same folder, the last one in the list is the one that programs see. The line after the first loop stops the setup if the list lacks the folder itself, because then the list is not complete. The `printf` line turns codes such as `\040` back into characters such as a space.

`mount --rbind -o ro=recursive` looks like a shorter way to do this. On util-linux 2.38 it reports success and leaves the mounts writable. On the Ubuntu builds of 2.39 and 2.41, it fails without root.

## Inside: cgroups

```bash
mount --rbind /sys /sys
read_only /sys
```

systemd gives you the cgroup folders of your services. If you write `1` to the `cgroup.kill` file of a service, the kernel kills the whole service. No PID is involved, so a PID namespace doesn't help. These lines make `/sys` and every mount under it read-only.

```bash
echo 0 > /proc/sys/user/max_cgroup_namespaces
```

A process that creates a new user namespace and a new cgroup namespace may mount cgroup2 again, and that mount is writable. The limit applies only to this user namespace and the ones inside it. Other nested namespaces still work.

## Inside: terminals and shared memory

```bash
mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts /dev/pts
mount -t tmpfs -o nosuid,nodev,mode=1777 tmpfs /dev/shm
[ ! -d /dev/mqueue ] || mount -t mqueue mqueue /dev/mqueue
```

You own your terminals in `/dev/pts`, and programs share memory through files in `/dev/shm`. The job gets empty ones. POSIX message queues already belong to the new IPC namespace, and the last line makes `/dev/mqueue` show it.

## Inside: sockets in /run

```bash
run=/dev/shm/run
mkdir "$run"
mount -t tmpfs -o nosuid,nodev,mode=755 tmpfs "$run"
dns=$(realpath -m /etc/resolv.conf)
paths=(/run/current-system /run/nscd "$dns" "${keep[@]}")
for i in "${!paths[@]}"; do
  link=${paths[i]%/*}
  while [[ $link = /run/* ]]; do
    for f in "${paths[@]}"; do
      if [[ -L $link && $link/ = "$f"/* ]]; then paths[i]=$(realpath -- "${paths[i]%/*}")/${paths[i]##*/}; fi
    done
    link=${link%/*}
  done
done
mapfile -d '' -t paths < <(printf '%s\0' "${paths[@]}" | LC_ALL=C sort -zu)
wait $! # This fails if sort failed.
for f in "${paths[@]}"; do
  [[ $f = /run/?* && -e $f ]] || continue
  t=$run/${f#/run/}
  if [ -e "$t" ] || [ -L "$t" ]; then continue; fi
  mkdir -p "${t%/*}"
  if [ -L "$f" ]; then cp -P "$f" "$t"; continue; fi
  if [ -d "$f" ]; then mkdir -p "$t"; else : > "$t"; fi
  mount --rbind "$f" "$t"
done
read_only "$run"
mount --no-mtab --move "$run" /run
rmdir "$run"
wd=$(realpath . && echo .) # The dot protects a line break at the end of the name.
cd "${wd%$'\n'.}"
```

`/run` has the sockets that control your session: D-Bus, the systemd user manager, and rootless containers. Through D-Bus, a job can ask systemd to start a process outside any sandbox, or ask logind to end your session.

The script builds a small `/run` in the new `/dev/shm`, so it writes nothing outside. Then it moves the new folder over the old one.

A link comes back as a link. If you keep `/run/link`, or the folder that it is in, and also `/run/link/file`, the first loop changes the second path to the place that the link leads to. Without that, the script would need a folder where the link already is.

`sort` puts a folder before its contents. If a path is there already, it came with its folder, and it is the real file outside. The script must not write to it, so it skips the path.

These paths come back:

| Path | Needed for |
| --- | --- |
| `/run/current-system` | Programs on NixOS |
| `/run/nscd` | Name lookups through nscd. NixOS needs it. The daemon only answers lookups |
| The target of `/etc/resolv.conf` | DNS, when the file links into `/run` |
| Each `--keep` path | Your decision. Its files are read-only, but programs can still connect to its sockets |

`--no-mtab` stops util-linux 2.38 from failing when it can't record the move in `/run/mount`.

`cd` enters the current folder again, by its real path. Without it, a job started in `/run/user/1000` could open `./bus`, and a job started in a cgroup folder could write `./cgroup.kill`. `$PWD` is not safe here: after `cd /proc/self/cwd`, it leads back to the old folder. The price is that `$PWD` in the job is the real path if you started in a symlinked folder. If the folder isn't in the jail, the setup fails and the command doesn't run.

## Inside: the command

```bash
unshare --user true
```

The command starts in a second user namespace. This line tries one first, because a failure after `ready` would look like a failure of the command.

```bash
exec {err}>&2 2>/dev/null # Only the command writes errors from here, not this shell ("Terminated").
rc=0
(
  echo ready >&"$report"
  exec unshare --user --map-user="$uid" --map-group="$gid" -- "$@" 2>&"$err" {err}>&- {report}>&-
) || rc=$?
echo "$rc" >&"$report"
```

That second user namespace maps "root" back to your user ID, and the command starts in it without capabilities. The mounts belong to the first namespace, so the command can't change them.

The shell stays as process 1. It collects orphaned processes that have ended, which many commands don't do when they are process 1. After the job ends, it reports the status. When the shell exits, the kernel kills everything that the job left behind.
