#!/usr/bin/env bash
# scripts/clear-redis.sh: empty the Valkey (Redis) database of queue mode. This is the settings
# page's maintenance action "清除 Redis 快取" (config/settings.json), the counterpart of the HA
# add-on's clean_redis option; run it by hand only for the same reason.
#
#   scripts/clear-redis.sh
#
# Queued executions that have not started yet are dropped. The settings page then restarts the
# n8n main, worker and webhook processes that are running (systemctl --user try-restart), so
# they reconnect to the empty queue; run by hand, restart them yourself:
#   systemctl --user try-restart n8n.service n8n-worker.service n8n-webhook.service
# The Valkey password stays inside the container (its mounted secret); it is never read here.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=app.sh
. "$REPO/scripts/app.sh"

case ${1:-} in
  '') ;;
  -h | --help) sed -n '2,12p' "$0"; exit 0 ;;
  *) ql_die "unknown option $1 (see --help)" ;;
esac

ql_require_rootless
ql_lock "$APP"
app_require_installed
ql_env_load "$ENV_FILE"
app_queue_enabled || ql_die "n8n is not in queue mode (EXECUTIONS_MODE=queue in $ENV_FILE): there is no Valkey to clear"
app_installed_queue_enabled || ql_die "queue mode is configured but not installed yet; run scripts/install.sh first"
app_running n8n-valkey || ql_die "n8n-valkey is not running; start n8n first (systemctl --user start $TARGET)"

# FLUSHALL is persisted by the append-only file, so the queue stays empty across a restart.
# shellcheck disable=SC2016 # expanded by the container's shell, where the secret is mounted
reply=$(podman exec n8n-valkey /bin/sh -c 'REDISCLI_AUTH=$(cat /run/secrets/n8n-valkey-password) valkey-cli -h 127.0.0.1 FLUSHALL') \
  || ql_die "valkey-cli FLUSHALL failed in n8n-valkey"
[[ $(tr -d '\r' <<<"$reply") == OK ]] || ql_die "valkey-cli FLUSHALL answered '$reply', not OK"
ql_info "the Valkey queue database of n8n is empty"
