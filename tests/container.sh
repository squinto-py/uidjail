#!/usr/bin/env bash
# Runs the tests in a container as an ordinary user. Usage: tests/container.sh IMAGE
# The container is privileged because a container's own /proc and /sys restrictions forbid nested namespaces.
set -euo pipefail
"${CONTAINER:-docker}" run --rm --privileged -v "$(cd "$(dirname "$0")/.." && pwd):/src:ro" "$1" bash -c '
  set -e
  { command -v setpriv && command -v find; } > /dev/null || dnf -qy install util-linux util-linux-script findutils > /dev/null
  # A mount in a folder that only root can enter, like tracefs in /sys/kernel/debug.
  mount -t tmpfs -o mode=700 tmpfs /sys/kernel
  mkdir /sys/kernel/hidden
  mount -t tmpfs tmpfs /sys/kernel/hidden
  useradd -m tester
  mount --version; bash --version | head -1; uname -r
  exec setpriv --reuid tester --regid tester --clear-groups env HOME=/tmp /src/tests/run.sh'
