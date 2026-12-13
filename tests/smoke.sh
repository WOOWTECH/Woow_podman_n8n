#!/usr/bin/env bash
# tests/smoke.sh: post-install health checks for the n8n stack. Read-only; exit 0 = healthy.
#
#   tests/smoke.sh [--timeout S] [--public-url URL]
#
#   --timeout S       seconds to wait for units (at most 180), healthchecks and HTTP (default
#                     300; upgrades run DB migrations on the first start: upgrade.sh passes 900)
#   --public-url URL  also GET <URL>/healthz through the tunnel / proxy
#
# Checks: units active; podman healthchecks; /healthz and /healthz/readiness; the running
# versions equal the installed units (n8n, runners); no "Python 3 is missing" or WEBHOOK_URL
# deprecation in the log; the encryption key exists; the port listens only on HOST_BIND.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=../scripts/app.sh
. "$REPO/scripts/app.sh"
export QL_LOG_PREFIX=smoke QL_HEALTH_ACTIVE=1

timeout=300 public_url=''
while (($#)); do
  case $1 in
    --timeout) timeout=${2:?--timeout needs seconds}; shift ;;
    --public-url) public_url=${2:?--public-url needs a URL}; shift ;;
    -h | --help) sed -n '2,13p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done
ql_env_load "$ENV_FILE"

fails=0
ok() { ql_info "ok   $*"; }
bad() { ql_warn "FAIL $*"; fails=$((fails + 1)); }
check() {
  local desc=$1
  shift
  if "$@"; then ok "$desc"; else bad "$desc"; fi
}

# 1. units. Restarting n8n.service also restarts the units that Require= it (worker, webhook), and
# those can still be starting when the restart returns: wait for a unit that is not active yet. All
# units share one deadline, --timeout capped at 180 s. A failed unit will not come up: no waiting.
unit_wait=$timeout
((unit_wait > 180)) && unit_wait=180
unit_deadline=$((SECONDS + unit_wait))
unit_active() {
  local state
  while :; do
    # status 0 = active; otherwise is-active prints the state
    state=$(systemctl --user is-active "$1" 2>/dev/null) && return 0
    if [[ $state == failed ]]; then
      ql_warn "$1 is in the failed state. See: journalctl --user -u $1 -n 50"
      return 1
    fi
    if ((SECONDS >= unit_deadline)); then
      ql_warn "$1 not active after ${unit_wait}s (${state:-unknown}). See: journalctl --user -u $1 -n 50"
      return 1
    fi
    sleep "${QL_POLL_INTERVAL:-2}"
  done
}
mapfile -t units < <(app_units)
for u in "${units[@]}"; do check "$u is active" unit_active "$u"; done

# 2. podman healthchecks
mapfile -t containers < <(app_containers)
for c in "${containers[@]}"; do check "${c%%:*} is healthy" ql_wait_container_healthy "${c%%:*}" "$timeout"; done

# 3. HTTP on the published port
base=$(app_base_url)
check "GET $base/healthz" ql_wait_http "$base/healthz" 200 "$timeout"
check "GET $base/healthz/readiness (DB connected and migrated)" ql_wait_http "$base/healthz/readiness" 200 "$timeout"

# 4. the running versions equal the installed units (the repo pins after an install/upgrade)
want=$(app_tag "$(app_installed_image n8n.container)")
v=$(app_running_version)
if [[ $v == "$want" ]]; then ok "n8n version $v = installed unit"; else bad "n8n version '${v:-?}' != installed unit $want"; fi
if app_runners_enabled; then
  want=$(app_installed_image n8n-runners.container)
  img=$(podman inspect --format '{{.ImageName}}' n8n-runners 2>/dev/null || true)
  if [[ $img == "$want" ]]; then ok "n8n-runners image $img = installed unit"; else bad "n8n-runners image '${img:-?}' != installed unit $want"; fi
fi

# 5. the log of this container instance (Quadlet recreates it on every start)
log=$(podman logs n8n 2>&1 || true)
if app_runners_enabled; then
  if grep -q 'Python 3 is missing' <<<"$log"; then bad "n8n still starts internal runners (Python 3 is missing)"; else ok "no internal-runner warning"; fi
  if app_installed_file n8n-task-runners.json; then
    runner_wait=$timeout
    ((runner_wait > 120)) && runner_wait=120
    deadline=$((SECONDS + runner_wait))
    while ((SECONDS < deadline)); do
      log=$(podman logs n8n 2>&1 || true)
      if grep -q 'Registered runner "launcher-javascript"' <<<"$log" \
        && grep -q 'Registered runner "launcher-python"' <<<"$log"; then break; fi
      sleep 2
    done
    if grep -q 'Registered runner "launcher-javascript"' <<<"$log" \
      && grep -q 'Registered runner "launcher-python"' <<<"$log"; then
      ok "JavaScript and Python runners registered with the broker"
    else
      bad "JavaScript or Python runner did not register with the broker"
    fi
    runner_config_matches() {
      podman exec n8n-runners cat /etc/n8n-task-runners.json \
        | cmp -s "$(_ql_config_root)/n8n/n8n-task-runners.json" -
    }
    check "runner config matches the installed allow-list" runner_config_matches
  else
    ql_info "note: legacy runner config; launcher registration is not asserted"
  fi
fi
if app_queue_enabled; then
  want=$(app_installed_image n8n-worker.container)
  img=$(podman inspect --format '{{.ImageName}}' n8n-worker 2>/dev/null || true)
  if [[ $img == "$want" ]]; then ok "n8n-worker image $img = installed unit"; else bad "n8n-worker image '${img:-?}' != installed unit $want"; fi
  want=$(app_installed_image n8n-valkey.container)
  img=$(podman inspect --format '{{.ImageName}}' n8n-valkey 2>/dev/null || true)
  if [[ $img == "$want" ]]; then ok "n8n-valkey image $img = installed unit"; else bad "n8n-valkey image '${img:-?}' != installed unit $want"; fi
  check 'Valkey accepts its mounted password' podman exec n8n-valkey /bin/sh /usr/local/bin/start-valkey.sh health
  check 'worker can read its mounted database and queue secrets' \
    podman exec n8n-worker sh -c 'test -s /run/secrets/n8n-db-password && test -s /run/secrets/n8n-valkey-password && test -s /run/secrets/n8n-runners-auth-token'
  runner_wait=$timeout
  ((runner_wait > 120)) && runner_wait=120
  deadline=$((SECONDS + runner_wait))
  worker_log=''
  while ((SECONDS < deadline)); do
    worker_log=$(podman logs n8n-worker 2>&1 || true)
    if grep -q 'Registered runner "launcher-javascript"' <<<"$worker_log" \
      && grep -q 'Registered runner "launcher-python"' <<<"$worker_log"; then break; fi
    sleep 2
  done
  if grep -q 'Registered runner "launcher-javascript"' <<<"$worker_log" \
    && grep -q 'Registered runner "launcher-python"' <<<"$worker_log"; then
    ok 'worker JavaScript and Python runners registered'
  else
    bad 'worker JavaScript or Python runner did not register'
  fi
  worker_runner_config_matches() {
    podman exec n8n-worker-runners cat /etc/n8n-task-runners.json \
      | cmp -s "$(_ql_config_root)/n8n/n8n-task-runners.json" -
  }
  check 'worker runner config matches the installed allow-list' worker_runner_config_matches
  if app_webhook_enabled; then
    webhook_base=${base%:*}:$(ql_env_get WEBHOOK_PORT 15679)
    check "GET $webhook_base/healthz" ql_wait_http "$webhook_base/healthz" 200 "$timeout"
    want=$(app_installed_image n8n-webhook.container)
    img=$(podman inspect --format '{{.ImageName}}' n8n-webhook 2>/dev/null || true)
    if [[ $img == "$want" ]]; then ok "n8n-webhook image $img = installed unit"; else bad "n8n-webhook image '${img:-?}' != installed unit $want"; fi
  fi
fi
if grep -q 'WEBHOOK_URL ->' <<<"$log"; then bad "deprecated WEBHOOK_URL is still set (use N8N_WEBHOOK_URL)"; else ok "no WEBHOOK_URL deprecation"; fi

# 6. the credentials encryption key lives in the n8n_n8n_data volume
check "encryption key present in /home/node/.n8n/config" podman exec n8n test -s /home/node/.n8n/config
if grep -q '^Secret=n8n-db-password,type=mount' "$QDIR/n8n.container"; then
  # shellcheck disable=SC2016 # The container shell expands these values.
  check "database and broker secrets are mounted, not exposed as n8n environment values" \
    podman exec n8n sh -c 'test -s /run/secrets/n8n-db-password && test -s /run/secrets/n8n-runners-auth-token && test -z "${DB_POSTGRESDB_PASSWORD:-}" && test -z "${N8N_RUNNERS_AUTH_TOKEN:-}"'
fi

# 7. the published port listens only where HOST_BIND says
port=$(ql_env_get HOST_PORT) bind=$(ql_env_get HOST_BIND)
expected_listener() {
  case $1 in
    "$bind:$port") return 0 ;;
    "0.0.0.0:$port" | "*:$port") [[ $bind == 0.0.0.0 ]] ;;
    *) return 1 ;;
  esac
}
if command -v ss >/dev/null 2>&1; then
  mapfile -t listeners < <(ss -ltnH "sport = :$port" | awk '{print $4}' | sort -u)
  unexpected=0
  for l in "${listeners[@]}"; do expected_listener "$l" || unexpected=1; done
  if ((${#listeners[@]} && !unexpected)); then
    ok "port $port listens on ${listeners[*]}"
  else
    bad "port $port listeners '${listeners[*]}' do not match HOST_BIND=$bind"
  fi
else
  ql_info "note: ss not found; listener check skipped"
fi

# 8. through the tunnel / proxy
if [[ -n $public_url ]]; then
  check "GET ${public_url%/}/healthz" ql_wait_http "${public_url%/}/healthz" 200 120
fi

if ((fails)); then
  ql_warn "$fails check(s) failed"
  exit 1
fi
ql_info "all checks passed"
