#!/usr/bin/env bash
# The proof: what a job can do to your other processes in a strict systemd unit, then the same unit with uidjail.
# It sends only signal 0, to a process that it started. It creates no files and leaves nothing running.
set -euo pipefail
bin=$(cd "$(dirname "$0")/../bin" && pwd)

unit=(systemd-run --user --quiet --wait --pipe --collect -p ProtectSystem=strict -p NoNewPrivileges=yes)
if ! "${unit[@]}" true 2> /dev/null; then
  echo "No systemd user manager answers here, so this demo compares a plain process with uidjail."
  unit=()
fi

echo "1. Without uidjail"
if "$bin/sameuid-probe" "${unit[@]}"; then
  echo "This machine shows no holes to close." >&2
  exit 1
fi
echo
echo "2. With uidjail"
"$bin/sameuid-probe" "${unit[@]}" "$bin/uidjail"
