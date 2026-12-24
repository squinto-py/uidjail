#!/usr/bin/env bash
# Records what sameuid-probe reports for each wrapper and for each setup step of uidjail, and writes it into
# docs/explorer.html. Usage: docs/record.sh
# It needs bubblewrap and a systemd user manager. The probe is harmless, as bin/sameuid-probe explains.
set -euo pipefail
cd "$(dirname "$0")/.."
page=docs/explorer.html
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

names=(signal environ cgroup cgroupns dbus systemd shm) # the order in which sameuid-probe prints them
holes() { # holes [WRAPPER [ARG...]]: prints the open holes as a JSON list
  local out rc=0 line i=0 open=()
  out=$(bin/sameuid-probe "$@") || rc=$?
  [ $rc -lt 2 ] || { echo "record: the probe did not run in: $*" >&2; exit 1; }
  ! grep -q 'n/a' <<< "$out" || { echo "record: this machine can't show every hole" >&2; exit 1; }
  while read -r line; do
    if [[ $line = *OPEN ]]; then open+=("\"${names[i]}\""); fi
    i=$((i + 1))
  done < <(sed '1d;$d' <<< "$out")
  local IFS=,
  echo "[${open[*]-}]"
}

# Copies of uidjail that stop after a setup step. The pattern is the first line of the next step.
upto() { # upto NAME FIRST-LINE-TO-DROP
  sed "/^$2/,/^cd \"/d" bin/uidjail > "$tmp/$1"
  ! cmp -s bin/uidjail "$tmp/$1" || { echo "record: uidjail has no line that starts with: $2" >&2; exit 1; }
  chmod +x "$tmp/$1"
}
upto namespaces 'mount --rbind .sys'
upto sys 'echo 0 >'
upto cgroupns 'mount -t devpts'
upto shm 'run=.dev.shm.run'

unit=(systemd-run --user --quiet --wait --pipe --collect -p ProtectSystem=strict -p NoNewPrivileges=yes)
{
  echo '{'
  echo "\"plain\": $(holes),"
  echo "\"unit\": $(holes "${unit[@]}"),"
  echo "\"bwrap-bare\": $(holes bwrap --dev-bind / /),"
  echo "\"bwrap\": $(holes examples/bwrap-equivalent.sh),"
  for step in namespaces sys cgroupns shm; do echo "\"step-$step\": $(holes "$tmp/$step"),"; done
  echo "\"uidjail\": $(holes bin/uidjail)"
  echo '}'
} > "$tmp/data"

grep -q '^<script type="application/json" id="data">$' "$page"
sed -i -e '/^<script type="application\/json" id="data">$/,/^<\/script>$/{//!d}' -e "/^<script type=\"application\/json\" id=\"data\">\$/r $tmp/data" "$page"
