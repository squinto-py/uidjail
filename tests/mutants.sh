#!/usr/bin/env bash
# Shows that the tests notice when a protection or a bug fix goes away.
# Each line is a test and a sed script that breaks a copy of the scripts. The test must fail on that copy.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .mutants
if ! tests/run.sh > .mutants/unmodified; then
  echo "The tests must pass before this script can show anything:" >&2
  grep ^FAIL .mutants/unmodified >&2
  exit 1
fi

mutants=$(cat <<'END'
test_working_directory_in_run_is_the_new_run|/^cd "/d
test_working_directory_in_sys_is_read_only|/^cd "/d
test_a_hidden_working_directory_runs_nothing|s/^cd ".*/& || :/
test_a_hidden_working_directory_runs_nothing|s/^cd ".*/cd "$PWD"/
test_nothing_runs_after_uidjail_returns|s/^  last=0; wait.*/  last=0; [ "$rc" ] || wait $! || last=$?/
test_a_term_signal_stops_the_job|s/^  exec {status}< <($/  {/; s/^  )$/  }/
test_the_command_runs_as_it_would_outside|/^  for fd in 0 1 2/d
test_repeated_signals_keep_the_exit_status|s/^  { read -r ready .*/  read -r ready <\&"$status"; while again=; wait $! || rc=$?; [ "$again" ]; do :; done/; s/^    local init=.*/&; again=1/
test_the_job_can_clean_up_after_a_signal|s/^  trap 'pass INT' INT.*/  :/
test_the_job_can_clean_up_after_a_hangup|s/ setsid unshare / unshare /; s/^      setsid bash/      bash/; s/"-$init"/"-$PPID"/
test_a_signal_during_setup_runs_nothing|/^    \[ "$ready" \] || {/d
test_early_signals_are_not_lost|s/^($/{/; s/^) || rc=/} || rc=/
test_early_signals_are_not_lost|/^    \[ "$ready" \] || {/d
test_a_missing_namespace_runs_nothing|s/; then rc=125; fi$/; then :; fi/
test_a_failed_step_runs_nothing|s/^set -Eeuo pipefail/set -uo pipefail/; s/exit 125' ERR/:' ERR/
test_a_failed_step_runs_nothing|s/^set -Eeuo/set -euo/
test_a_kill_signal_leaves_no_job|s/setpriv --pdeathsig KILL //
test_a_kill_signal_leaves_no_job|s/ --kill-child//
test_the_job_does_not_ignore_interrupts|/^    trap - INT QUIT/d
test_a_term_signal_stops_the_job|s/^exec {err}>&2 2>.*/exec {err}>\&2/
test_killing_its_process_group_stays_inside|s/^      setsid bash/      bash/
test_the_job_has_no_terminal|s/ setsid / /
test_probe_finds_a_new_cgroup_mount_without_sys|s, /sys /proc /tmp; do,; do,
test_probe_is_closed_in_the_jail|/^read_only .sys/d
test_every_mount_under_sys_is_read_only|s,^mount --rbind /sys.*,mount --rbind -o ro=bogus /sys /sys || :,; /^read_only .sys/d
test_every_mount_under_sys_is_read_only|s, || $dir = "$1"/\* ]], ]],
test_kept_paths_are_read_only|s, || $dir = "$1"/\* ]], ]],
test_overlapping_kept_paths_change_nothing_outside|/^  if .*-L "$t" .*continue; fi$/d
test_overlapping_kept_paths_change_nothing_outside|s/| LC_ALL=C sort -zu/| cat/
test_default_paths_can_be_kept_too|/^  if .*-L "$t" .*continue; fi$/d
test_usage|s, 2>/dev/null) || path=.*,),
test_kept_paths_are_read_only|/printf -v dir/d
test_keep_brings_back_a_path|s/realpath -sm --/echo/
test_probe_is_closed_in_the_jail|/^echo 0 >/d
test_probe_is_closed_in_the_jail|s/^mount --no-mtab --move.*/umount -R "$run"/
test_run_has_no_sockets_and_is_read_only|/^read_only "$run"/d
test_dns_settings_stay_readable|s/ "$(realpath -m [^)]*)"//
test_keep_brings_back_a_path|s/ "${keep\[@\]}")$/)/
test_terminals_and_shared_memory_are_new|/^mount -t devpts/d
test_terminals_and_shared_memory_are_new|/mount -t mqueue/d
test_terminals_and_shared_memory_are_new|s/ --ipc//
test_the_job_cannot_undo_the_jail|s/^  exec unshare --user .* -- /  exec setpriv -- /
test_the_command_runs_as_it_would_outside|s/^  exec unshare --user .* -- /  exec setpriv -- /
test_orphans_are_reaped_and_end_with_the_command|s/^($/{/; s/^) || rc=/} || rc=/
END
)

check() { # check NUMBER TEST SED
  trap - INT QUIT # Background jobs ignore these.
  local dir=$PWD/.mutants/m$1 out f
  mkdir -p "$dir"
  for f in uidjail sameuid-probe; do
    sed "$3" "bin/$f" > "$dir/$f"
    chmod +x "$dir/$f"
  done
  if cmp -s bin/uidjail "$dir/uidjail" && cmp -s bin/sameuid-probe "$dir/sameuid-probe"; then
    echo "MISSED  $2: '$3' changes nothing"
    return
  fi
  out=$(UIDJAIL=$dir/uidjail PROBE=$dir/sameuid-probe tests/run.sh "$2" 2> /dev/null) || :
  case $out in
    FAIL*) echo "caught  $2: $3" ;;
    skip*) echo "skipped $2: $3" ;;
    *) echo "MISSED  $2: $3" ;;
  esac
}
n=0
results=$(while IFS='|' read -r name script; do n=$((n + 1)); check $n "$name" "$script" & done <<< "$mutants"; wait)
sort <<< "$results"
! grep -q '^MISSED' <<< "$results"
