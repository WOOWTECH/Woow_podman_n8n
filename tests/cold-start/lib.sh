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
