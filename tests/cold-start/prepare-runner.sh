#!/usr/bin/env bash
# tests/cold-start/prepare-runner.sh: turn a throwaway GitHub-hosted Ubuntu 24.04 runner into a
# rootless Podman host the way a device runs n8n: the Ubuntu podman 4.9.3 package, Quadlet, and a
# dedicated test user whose systemd --user manager runs with linger.
#
# CI ONLY: it uses sudo, installs packages and creates a user. Never run it on a real machine.
#
#   tests/cold-start/prepare-runner.sh
#
# Environment: CS_OUT (results, default $RUNNER_TEMP/cs-out), CS_USER (default n8nci).
# Appends CS_USER and CS_UID to $GITHUB_ENV.
# shellcheck disable=SC2024 # the logs belong to the runner user; sudo only runs the command
set -euo pipefail
CS_OUT=${CS_OUT:-${RUNNER_TEMP:?}/cs-out}
CS_USER=${CS_USER:-n8nci}
# The Ubuntu 24.04 packages of the WOOWTECH hosts (podman 4.9.3, its network stack).
PODMAN_PKG=4.9.3+ds1-1ubuntu0.2
NETAVARK_PKG=1.4.0-4
AARDVARK_PKG=1.4.0-5
mkdir -p "$CS_OUT/logs"
facts=$CS_OUT/runner-facts.txt
: >"$facts"
fact() { printf '%s=%s\n' "$1" "$2" | tee -a "$facts"; }

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] \
  || { echo 'refusing: this script only runs on a GitHub-hosted runner' >&2; exit 1; }
# shellcheck source=/dev/null
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && $(uname -m) == x86_64 ]] || { echo 'not Ubuntu 24.04 x86_64' >&2; exit 1; }
fact os "$PRETTY_NAME"
fact kernel "$(uname -r)"

sudo apt-get update -qq >"$CS_OUT/logs/prepare-apt.log" 2>&1
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades \
  "podman=$PODMAN_PKG" "netavark=$NETAVARK_PKG" "aardvark-dns=$AARDVARK_PKG" \
  uidmap slirp4netns fuse-overlayfs dbus-user-session iproute2 openssl python3 >>"$CS_OUT/logs/prepare-apt.log" 2>&1
# systemd-coredump: if a process of the test (a user manager too) crashes, the journal gets its
# stack trace (diagnosis only; nothing of the stack depends on it)
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd-coredump >>"$CS_OUT/logs/prepare-apt.log" 2>&1 || true
fact podman_package "$(dpkg-query -W -f='${Version}' podman)"
fact netavark_package "$(dpkg-query -W -f='${Version}' netavark)"
fact aardvark_dns_package "$(dpkg-query -W -f='${Version}' aardvark-dns)"
fact podman_version "$(podman --version)"
fact systemd_version "$(systemctl --version | head -n1)"
[[ -x /usr/libexec/podman/quadlet ]] || { echo 'Quadlet generator missing' >&2; exit 1; }

# ---- session environment ---------------------------------------------------------------------
# The runner image exports the runner user's XDG_RUNTIME_DIR and XDG_CONFIG_HOME system-wide
# (pam_env reads /etc/environment). Every user manager started through PAM would inherit them:
# the test user's Quadlet generator would look for units in the runner's home and podman inside
# the health-check units would use the runner's runtime directory. No WOOWTECH device sets them,
# so drop them (names recorded) before the test user's manager starts.
removed=''
for f in /etc/environment /etc/security/pam_env.conf /etc/environment.d/*.conf; do
  [[ -f $f ]] || continue
  names=$(sudo grep -oE '^[[:space:]]*(export[[:space:]]+)?(XDG_[A-Z_]+|DBUS_SESSION_BUS_ADDRESS)\b' "$f" | awk '{print $NF}' | paste -sd' ' - || true)
  [[ -n $names ]] || continue
  sudo sed -i -E '/^[[:space:]]*(export[[:space:]]+)?(XDG_[A-Z_]+|DBUS_SESSION_BUS_ADDRESS)\b/d' "$f"
  removed+="$f: $names; "
done
fact removed_session_variables "${removed:-none}"
# recorded only: a DefaultEnvironment= of the service managers would also reach the test manager
fact default_environment_xdg "$(sudo grep -hoE 'XDG_[A-Z_]+=' /etc/systemd/user.conf /etc/systemd/user.conf.d/*.conf \
  /etc/systemd/system.conf /etc/systemd/system.conf.d/*.conf 2>/dev/null | paste -sd' ' - || true)"

# ---- the test user: rootless prerequisites and linger ----------------------------------------
if ! id "$CS_USER" >/dev/null 2>&1; then
  sudo useradd --create-home --shell /bin/bash "$CS_USER"
fi
uid=$(id -u "$CS_USER")
if ! grep -q "^$CS_USER:" /etc/subuid || ! grep -q "^$CS_USER:" /etc/subgid; then
  sudo usermod --add-subuids 300000-365535 --add-subgids 300000-365535 "$CS_USER"
fi
sudo loginctl enable-linger "$CS_USER"
# /run/user/<uid> is private to the test user: look through sudo
for _ in $(seq 1 60); do
  sudo test -S "/run/user/$uid/systemd/private" && break
  sleep 1
done
sudo test -S "/run/user/$uid/systemd/private" || { echo 'the user manager of the test user did not start' >&2; exit 1; }
CS_UID=$uid
# shellcheck source=tests/cold-start/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fact linger "$(loginctl show-user "$CS_USER" -p Linger --value)"
# how the system manager stops the test user's manager (a reboot stops user@<uid>.service the
# same way), and who handles a crash
fact user_service_files "$(systemctl cat "user@$uid.service" 2>/dev/null | sed -n 's/^# \(\/.*\)$/\1/p' | paste -sd' ' -)"
fact user_service_stop "$(systemctl show "user@$uid.service" -p TimeoutStopUSec -p KillMode -p KillSignal -p FinalKillSignal -p SendSIGKILL 2>/dev/null | paste -sd' ' -)"
fact core_pattern "$(cat /proc/sys/kernel/core_pattern)"
fact crash_handlers "coredump=$(systemctl is-active systemd-coredump.socket 2>/dev/null || true) apport=$(systemctl is-active apport.service 2>/dev/null || true) oomd=$(systemctl is-active systemd-oomd.service 2>/dev/null || true)"
# the manager's own environment is what generators and health-check units get
menv=$(as_user systemctl --user show-environment)
fact user_manager_runtime_dir "$(sed -n 's/^XDG_RUNTIME_DIR=//p' <<<"$menv")"
fact user_manager_xdg_names "$(grep -oE '^XDG_[A-Z_]+' <<<"$menv" | paste -sd' ' - || true)"
grep -qx "XDG_RUNTIME_DIR=/run/user/$uid" <<<"$menv" || { echo "the test user's manager has the wrong runtime directory" >&2; exit 1; }
if grep -qE '^XDG_(CONFIG|DATA|CACHE|STATE)_HOME=' <<<"$menv"; then echo "the test user's manager inherited XDG_*_HOME" >&2; exit 1; fi

# Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor on some kernels.
if as_user podman unshare true >"$CS_OUT/logs/prepare-userns.log" 2>&1; then
  fact userns default
else
  sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null
  as_user podman unshare true
  fact userns 'apparmor_restrict_unprivileged_userns=0'
fi

# Digest pulls of docker.io images may come from Google's public Docker Hub mirror (a digest
# pull gets exactly the recorded content from either source; it avoids Docker Hub's anonymous
# pull limit on shared runner addresses).
as_user mkdir -p .config/containers/registries.conf.d
as_user tee .config/containers/registries.conf.d/50-docker-hub-mirror.conf >/dev/null <<'EOF'
[[registry]]
prefix = "docker.io"
location = "docker.io"

[[registry.mirror]]
location = "mirror.gcr.io"
EOF

info=$(as_user podman info --format '{{.Host.CgroupManager}} {{.Host.CgroupsVersion}} {{.Host.NetworkBackend}}')
read -r cgmanager cgv net <<<"$info"
fact cgroup_manager "$cgmanager"
fact cgroups "$cgv"
fact network_backend "$net"
[[ $cgmanager == systemd && $cgv == v2 && $net == netavark ]] || { echo "unexpected podman host: $info" >&2; exit 1; }

# The user manager must be up and clean before the package is installed: every later
# "degraded" must come from the n8n stack.
state=''
for _ in $(seq 1 60); do
  state=$(as_user systemctl --user is-system-running 2>/dev/null || true)
  [[ $state == running || $state == degraded ]] && break
  sleep 1
done
fact user_manager_before "$state"
failed=$(as_user systemctl --user list-units --state=failed --plain --no-legend --all 2>/dev/null | awk '{print $1}' | paste -sd' ' -)
fact failed_user_units_before "${failed:-none}"
# A user unit of the runner image that fails on its own (no WOOWTECH device has it) would make
# every later "degraded" ambiguous: mask it for the test user, so it stays out of every restart
# of the user manager too, and record it.
if [[ $state != running && -n $failed ]]; then
  for u in $failed; do as_user systemctl --user mask "$u" >/dev/null 2>&1 || true; done
  as_user systemctl --user reset-failed || true
  sleep 2
  state=$(as_user systemctl --user is-system-running 2>/dev/null || true)
  fact masked_runner_user_units "$failed"
  fact user_manager_after_masking "$state"
fi
[[ $state == running ]] || { echo "the test user's manager is '$state' before anything was installed" >&2; exit 1; }
fact containers_before "$(as_user podman ps -aq | grep -c . || true)"

{
  echo "CS_USER=$CS_USER"
  echo "CS_UID=$uid"
} >>"${GITHUB_ENV:?}"
echo 'runner prepared'
