# The same protection with bubblewrap

[examples/bwrap-equivalent.sh](../examples/bwrap-equivalent.sh) gives the protection of uidjail in one `bwrap` command. A test runs `sameuid-probe` on it. Without the paths that come back into `/run`, it is:

```sh
bwrap --dev-bind / / --unshare-user --disable-userns --unshare-pid --unshare-ipc --proc /proc --dev /dev \
  --ro-bind /sys /sys --tmpfs /run --remount-ro /run --new-session --die-with-parent -- COMMAND
```

This is shorter than uidjail, and bubblewrap has had years of review. If it fits your job, use it.

## Which flag closes which hole

| Hole | bwrap | uidjail |
| --- | --- | --- |
| Signals, `/proc`, tracing | `--unshare-pid --proc /proc` | `unshare --pid --mount-proc` |
| `cgroup.kill` | `--ro-bind /sys /sys` | Remounts each mount under `/sys` read-only |
| `cgroup.kill` through a new cgroup namespace | `--disable-userns` | `max_cgroup_namespaces = 0` |
| D-Bus, systemd, and container sockets | `--tmpfs /run` | A small, read-only `/run` |
| Shared memory and message queues | `--unshare-ipc --dev /dev` | `unshare --ipc`, new `/dev/shm` and `/dev/mqueue` |
| Your terminals | `--dev /dev --new-session` | New `/dev/pts`, `setsid` |
| Orphaned processes | Built in | The shell stays as process 1 |

## Where they differ

- **Nested user namespaces.** Without `--disable-userns`, the job can mount cgroup2 again and write `cgroup.kill` of its own cgroup, which can hold processes outside the sandbox. With it, the job can't create any user namespace. Browser sandboxes and a nested `bwrap` then fail. uidjail blocks only new cgroup namespaces.
- **Devices.** `--dev /dev` gives a minimal `/dev`, without devices such as the GPU. That is stricter. uidjail keeps the devices that you can already use.
- **The easy mistake.** `bwrap --dev-bind / / COMMAND` has none of these protections. Each one is a flag that you must know. Run `sameuid-probe bwrap YOUR FLAGS` to check yours.
