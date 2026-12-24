# uidjail

[![CI](https://github.com/squinto-py/uidjail/actions/workflows/ci.yml/badge.svg)](https://github.com/squinto-py/uidjail/actions/workflows/ci.yml)

**A test suite that runs as you can kill your editor, and a strict systemd sandbox doesn't stop it.**
uidjail runs a command that can't see, signal, or control your other processes, without root.

```sh
uidjail npm test
```

![Seven ways for a job to reach your other processes. A strict systemd unit leaves six open. The same unit with uidjail closes all seven.](docs/overview.svg)

It is one readable shell script for Linux. It needs bash, util-linux, and GNU coreutils. It covers control between processes, not files or the network, so read the [limits](#limits).

## Quickstart

```sh
git clone https://github.com/squinto-py/uidjail
cd uidjail
bin/sameuid-probe                 # what a plain process can do
bin/sameuid-probe bin/uidjail     # what is left in the jail
bin/uidjail ps -ef                # only the jail's own processes
```

## The problem

Strict systemd settings don't separate two processes that have the same user ID. A coding agent or an untrusted test suite that runs as you can still kill your editor, kill a whole service through its `cgroup.kill` file, and ask your systemd over D-Bus to start a process outside the sandbox.

`sameuid-probe` shows which of these work. The first column is a plain process. The second is the sandbox that you name:

```console
$ sameuid-probe systemd-run --user --quiet --wait --pipe --collect -p ProtectSystem=strict -p NoNewPrivileges=yes
Can a job with your uid...                         bare    wrapped
  signal a process outside (kill -0)               OPEN    OPEN
  read its environment in /proc                    OPEN    closed
  open its cgroup.kill for writing                 OPEN    OPEN
  open its own cgroup.kill in a new namespace      OPEN    OPEN
  reach a D-Bus socket (system or session)         OPEN    OPEN
  reach the private socket of your systemd         OPEN    OPEN
  share /dev/shm with your other processes         OPEN    OPEN
```

The fourth row is about the cgroup of the job itself. It matters when other processes of yours share that cgroup, for example in a terminal.

With `uidjail` at the end of the same command, all seven are closed.

## Compare

| | systemd-run with `ProtectSystem=strict` and `NoNewPrivileges=yes` | [bubblewrap](https://github.com/containers/bubblewrap), with the right flags | uidjail |
| --- | --- | --- | --- |
| Signals to your other processes | Open | Closed | Closed |
| `cgroup.kill` of your services | Open | Closed | Closed |
| `cgroup.kill` of its own cgroup, through a new namespace | Open | Closed only with `--disable-userns` | Closed |
| D-Bus and systemd sockets in `/run` | Open | Closed | Closed |
| Nested user namespaces, which browser sandboxes use | Work | Don't work with `--disable-userns` | Work |
| Files and network | Files read-only, network open | Your choice | **Not covered** |
| What you install | Nothing | A C program | A shell script |

If you have bubblewrap and don't need nested user namespaces, [one bwrap command](docs/bubblewrap.md) gives the same protection. uidjail is for when you do need them, can't install bubblewrap, or want to read every step.

[sandbox-probe](https://github.com/controlplaneio/sandbox-probe) checks far more than `sameuid-probe`, such as files, DNS, and credentials. `sameuid-probe` covers only control between processes of one user.

## See it work

```sh
examples/demo.sh
```

The demo runs the probe in a strict systemd unit, then in the same unit with uidjail. It takes a few seconds. It creates no files, sends only signal 0, which does nothing, and never writes to a `cgroup.kill` file.

To see what each setup step of uidjail closes, open `docs/explorer.html` from your clone in a browser. It also compares uidjail with a strict systemd unit and with bubblewrap. It is one file and works offline.

## Install

From a clone of this repository:

```sh
install -D -m 755 -t ~/.local/bin bin/uidjail bin/sameuid-probe
```

uidjail needs these versions:

- Linux with cgroup v2 and unprivileged user namespaces.
- util-linux 2.38 or later. Debian 12, Ubuntu 24.04, Fedora, and Arch have it. Older versions make the job ignore `SIGTERM`. On Fedora, install the `util-linux` package, because a minimal system has only `util-linux-core`.
- bash. The oldest version tested is 5.2.
- GNU coreutils. The `realpath` of BusyBox lacks an option that uidjail uses.

Recent Ubuntu versions, such as 24.04, restrict unprivileged user namespaces through AppArmor, and uidjail then fails and runs nothing. To allow them until the next restart, run `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`. The setting applies to every program, so read [Ubuntu's explanation](https://ubuntu.com/blog/ubuntu-23-10-restricted-unprivileged-user-namespaces) first.

## Use

```text
uidjail [--keep /run/PATH]... [--] COMMAND [ARG...]
```

The command keeps your user ID, folder, environment, input, output, and exit status. It has no capabilities, and `sudo` doesn't work in it. uidjail passes `INT`, `TERM`, `HUP`, `QUIT`, `USR1`, and `USR2` on to it. Any other signal that ends uidjail kills the command at once.

uidjail doesn't protect files. Combine it with a tool that does. This unit makes the file system read-only except for the current folder, and gives the job its own `/tmp`. Run it from a folder outside `/tmp` and `/var/tmp`:

```sh
systemd-run --user --wait --pipe --collect -p ProtectSystem=strict -p ProtectHome=read-only -p PrivateTmp=yes \
  -p NoNewPrivileges=yes -p ReadWritePaths="$PWD" -p WorkingDirectory="$PWD" ~/.local/bin/uidjail npm test
```

`/run` is almost empty in the jail. `--keep` brings back one path, read-only, and you can repeat it. For example, `--keep /run/opengl-driver` brings back the graphics drivers on NixOS. A link comes back as a link, so keep its target too. A socket that you keep is a way out of the jail if the program behind it takes orders. A container socket is one.

| Exit status | Meaning |
| --- | --- |
| 125 | A setup step failed or a signal came during setup, and the command did not run. This also happens when the jail hides your current folder, for example one in `/run`. A command can also exit with 125 itself. If uidjail did not run it, it prints "setup failed", unless a signal stopped the setup |
| 2 | Wrong usage |
| Anything else | The status of the command. 127 means that it was not found |

`sameuid-probe WRAPPER [ARG...]` tests any wrapper that runs a command, for example `sameuid-probe bwrap --dev-bind / /`. It exits with 0 if everything is closed, 1 if something is open, and 2 if the probe could not run. It shows `n/a` when even a plain process can't do something on your machine, and the last line counts those rows. For D-Bus, it tries the usual sockets in `/run` and the address in `DBUS_SESSION_BUS_ADDRESS`.

## Limits

uidjail closes one group of holes. It is not a complete sandbox.

- **Files.** The job can read and change every file that you can. It can add a line to your `~/.bashrc` that runs later, outside the jail. Sockets in `/tmp` and in your home folder also stay open, for example those of tmux and ssh-agent.
- **D-Bus outside `/run`.** Most systems have the session bus in `/run`, and uidjail closes that. If `DBUS_SESSION_BUS_ADDRESS` names a socket in `/tmp` or an abstract socket, as with `dbus-launch`, the job can reach it and start programs outside the jail. `sameuid-probe uidjail` shows that as open.
- **Network.** The job uses your network. It can reach localhost, and it can reach abstract sockets, which X11 uses.
- **Things that you pass in.** The job inherits environment variables, open file descriptors, and the session keyring. An open file descriptor for a folder in `/run` or `/sys` leads around the jail.
- **Resources.** The job stays in your cgroup, so it can use up your memory and CPU time.
- **Containers.** Rootless container tools usually want a new cgroup namespace and their files in `/run`, so don't expect them to work in the jail.
- **Kernel bugs.** A user namespace lets the job reach more kernel code. A bug there can break the jail.
- **Interactive programs.** The job has no controlling terminal. Ctrl-C works, but a shell in the jail has no job control.
- **Nesting.** systemd settings that cover parts of `/proc`, such as `ProtectKernelTunables=yes`, stop uidjail from mounting a new `/proc`. It then fails and doesn't run the command.

## How it works

[docs/how-it-works.md](docs/how-it-works.md) explains every line of the script.

## Development

- `tests/run.sh` runs the tests in parallel. They work offline and signal only processes that they start.
- `tests/mutants.sh` breaks the scripts in 57 ways and checks that a test fails each time. It leaves out one of them on bash 5.2, where the line that it breaks does nothing. A test that can't run on your machine counts as skipped.
- `tests/container.sh IMAGE [SCRIPT]` runs the tests, or another script such as `tests/mutants.sh`, in a container of another distribution.
- `docs/record.sh` runs the probe again for `docs/explorer.html`. It needs bubblewrap and a systemd user manager.

## License

[MIT](LICENSE)
