# tests/cold-start/lib.sh: shared by the cold-start scripts (sourced; CI only).
# shellcheck shell=bash

# as_user <command...>: run as the test user CS_USER (uid CS_UID) the way a login of that user
# would: its own HOME, its runtime directory and session bus, and nothing else of the runner's
# environment (the runner exports XDG_CONFIG_HOME and more, which would point podman and
# systemctl at the runner user's files).
as_user() {
  local home
  home=$(getent passwd "$CS_USER" | cut -d: -f6)
  sudo -u "$CS_USER" -H env -i HOME="$home" USER="$CS_USER" LOGNAME="$CS_USER" SHELL=/bin/bash LANG=C.UTF-8 \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    XDG_RUNTIME_DIR="/run/user/$CS_UID" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$CS_UID/bus" \
    bash -c 'cd "$HOME" && exec "$@"' bash "$@"
}

now_ms() { date +%s%3N; }

# stop_user_manager <t0 ms>: stop the test user's whole user manager as a reboot does (the system
# manager stops user@<uid>.service; the manager stops its units), remove its runtime directory,
# and kill every process of the user that is left, as a power-off would. Prints what happened
# (exit status, how long, how the manager's own process ended) for the caller's log.
stop_user_manager() {
  local t0=$1 rc
  sudo systemctl stop "user@$CS_UID.service"
  rc=$?
  printf 'systemctl stop user@%s.service: rc=%s after %s ms\n' "$CS_UID" "$rc" "$(($(now_ms) - t0))"
  # an orderly exit of the manager (code=exited, status=0) comes only after every unit stopped;
  # killed or dumped means its units were cut off with it
  sudo systemctl show "user@$CS_UID.service" -p Result -p ExecMainCode -p ExecMainStatus \
    -p ExecMainStartTimestampMonotonic -p ExecMainExitTimestampMonotonic
  sudo systemctl stop "user-runtime-dir@$CS_UID.service"
  if [[ -e /run/user/$CS_UID ]]; then echo "/run/user/$CS_UID still exists"; else echo "runtime directory removed"; fi
  # podman's pause process started by the harness lives outside the user manager
  echo "processes of $CS_USER left outside the user manager: $(pgrep -c -u "$CS_USER" || true)"
  sudo pkill -KILL -u "$CS_USER" || true
  printf 'stop done after %s ms\n' "$(($(now_ms) - t0))"
}

# system_side <t0 ms> <dir>: what the system manager, logind, the crash handlers and the kernel
# reported about the test user's manager from t0 on (<dir>/system-journal.jsonl; kernel lines only
# about OOM or a crash), and the crash reports written since (<dir>/crash-reports.txt)
system_side() {
  local since=$(($1 / 1000 - 1)) here
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  sudo journalctl --since "@$since" --no-pager -o json "UNIT=user@$CS_UID.service" + "UNIT=user-runtime-dir@$CS_UID.service" \
    + "UNIT=user-$CS_UID.slice" + SYSLOG_IDENTIFIER=systemd-coredump + SYSLOG_IDENTIFIER=systemd-logind + _TRANSPORT=kernel \
    2>/dev/null | python3 -I "$here/evaluate.py" syslog >"$2/system-journal.jsonl"
  {
    if command -v coredumpctl >/dev/null; then sudo coredumpctl list --no-pager --since "@$since" 2>&1 | tail -n 5; fi
    sudo find /var/crash -maxdepth 1 -type f -newermt "@$since" 2>/dev/null | while read -r f; do
      echo "== $f"
      sudo grep -a -m 12 -E '^(ExecutablePath|Signal|SignalName|ProcCmdline|Title|AssertionMessage|CrashCounter):' "$f"
    done
  } >"$2/crash-reports.txt" 2>&1
}
