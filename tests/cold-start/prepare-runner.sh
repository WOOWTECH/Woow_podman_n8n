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
fact podman_package "$(dpkg-query -W -f='${Version}' podman)"
fact netavark_package "$(dpkg-query -W -f='${Version}' netavark)"
fact aardvark_dns_package "$(dpkg-query -W -f='${Version}' aardvark-dns)"
fact podman_version "$(podman --version)"
fact systemd_version "$(systemctl --version | head -n1)"
[[ -x /usr/libexec/podman/quadlet ]] || { echo 'Quadlet generator missing' >&2; exit 1; }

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
as_user() {
  sudo -u "$CS_USER" -H env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    bash -c 'cd "$HOME" && exec "$@"' bash "$@"
}
fact linger "$(loginctl show-user "$CS_USER" -p Linger --value)"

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
