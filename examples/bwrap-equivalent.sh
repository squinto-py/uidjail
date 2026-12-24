#!/usr/bin/env bash
# The protection of uidjail, written as one bubblewrap command. See docs/bubblewrap.md.
set -euo pipefail
dns=$(realpath -m /etc/resolv.conf)
args=(--ro-bind-try /run/nscd /run/nscd)
if [[ $dns = /run/* ]]; then args+=(--ro-bind-try "$dns" "$dns"); fi
if [ -L /run/current-system ]; then args+=(--symlink "$(readlink /run/current-system)" /run/current-system); fi
exec bwrap --dev-bind / / --unshare-user --disable-userns --unshare-pid --unshare-ipc --proc /proc --dev /dev \
  --ro-bind /sys /sys --tmpfs /run "${args[@]}" --remount-ro /run --new-session --die-with-parent -- "$@"
