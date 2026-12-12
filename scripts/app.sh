# shellcheck shell=bash
# shellcheck disable=SC2034 # these settings are read by the scripts that source this file
# scripts/app.sh: n8n settings and helpers shared by scripts/*.sh and tests/smoke.sh.
# Sourced after scripts/lib/quadlet-lib.sh (the vendored lib, never edited here).
# The caller sets REPO to the repository root before sourcing this file.

# ---- names -----------------------------------------------------------------------------
APP=n8n
export QL_APP=$APP
ENV_FILE=$HOME/.config/$APP/$APP.env
ENV_EXAMPLE=$REPO/config/$APP.env.example
PODMAN_MIN=4.9.3
TARGET=n8n.target
# Hand-written units of the podman-compose era; they must not run next to the Quadlet units.
LEGACY_UNITS=(podman-n8n.service)
BACKUP_ROOT=$HOME/backups/$APP
APP_STATE_DIR=${QL_STATE_ROOT:-$HOME/.local/state/woow-quadlet}/$APP
QDIR=${QL_QUADLET_DIR:-$HOME/.config/containers/systemd}
DB_CONTAINER=n8n-postgres
DB_USER=n8n
DB_NAME=n8n
DATA_VOLUME=n8n_n8n_data
DB_VOLUME=n8n_postgres_data
VALKEY_VOLUME=n8n_valkey_data
SECRET_DB=n8n-db-password
SECRET_RUNNERS=n8n-runners-auth-token
SECRET_VALKEY=n8n-valkey-password
# Optional: the SMTP login password, set on the settings page (scripts/settings.py) and mounted
# into n8n.container for N8N_SMTP_PASS_FILE. A placeholder stands in until a value is set.
SECRET_SMTP=n8n-smtp-password
# Units whose container reads ~/.config/n8n/n8n.env (restarted when the file changes).
ENV_READERS=(n8n.service)

# ---- pins (the repo is the source of truth for every version) ---------------------------
# app_pin <file under quadlet/>: the Image= of that unit
app_pin() { sed -n 's/^Image=//p' "$REPO/quadlet/$1" | tail -n1; }
# app_tag <image>: its tag (text after the last ':' of the last path element)
app_tag() {
  local last=${1##*/}
  last=${last%%@*}
  [[ $last == *:* ]] && printf '%s' "${last##*:}"
  return 0
}
# app_installed_image <unit file>: the Image= systemd runs (falls back to the repo pin when
# the unit is not installed). Smoke tests compare against this, so a rolled-back stack passes.
app_installed_image() {
  local f=$QDIR/${1##*/} i=''
  [[ -f $f ]] && i=$(sed -n 's/^Image=//p' "$f" | tail -n1)
  if [[ -n $i ]]; then printf '%s' "$i"; else app_pin "$1"; fi
}
N8N_IMAGE=$(app_pin n8n.container)
RUNNERS_IMAGE=$(app_pin optional/n8n-runners.container)
PG_IMAGE=$(app_pin n8n-postgres.container)
VALKEY_IMAGE=$(app_pin queue/n8n-valkey.container)
WORKER_IMAGE=$(app_pin queue/n8n-worker.container)
WEBHOOK_IMAGE=$(app_pin queue/n8n-webhook.container)
WORKER_RUNNERS_IMAGE=$(app_pin queue/n8n-worker-runners.container)
N8N_VERSION=$(app_tag "$N8N_IMAGE")

# ---- per-host settings --------------------------------------------------------------------
app_runners_enabled() { [[ $(ql_env_get N8N_RUNNERS_MODE external) == external ]]; }
app_queue_enabled() { [[ $(ql_env_get EXECUTIONS_MODE regular) == queue ]]; }
app_webhook_enabled() { app_queue_enabled && [[ $(ql_env_get N8N_QUEUE_WEBHOOK_PROCESSOR false) == true ]]; }

# app_units: every unit this host runs, the target first
app_units() {
  printf '%s\n' "$TARGET" n8n-postgres.service
  if app_queue_enabled; then printf '%s\n' n8n-valkey.service; fi
  printf '%s\n' n8n.service
  if app_runners_enabled; then printf '%s\n' n8n-runners.service; fi
  if app_queue_enabled; then
    printf '%s\n' n8n-worker-runners.service n8n-worker.service
    if app_webhook_enabled; then printf '%s\n' n8n-webhook.service; fi
  fi
}

# A Podman system reset removes resources but leaves systemd's oneshot Quadlet
# units active. Restart only the stale units before starting their containers.
app_reconcile_resources() {
  local kind name unit spec
  local -a resources=(
    network:n8n-network:n8n-network.service
    volume:n8n_n8n_data:n8n-data-volume.service
    volume:n8n_postgres_data:n8n-postgres-data-volume.service
  )
  if app_queue_enabled; then resources+=(volume:n8n_valkey_data:n8n-valkey-data-volume.service); fi
  for spec in "${resources[@]}"; do
    IFS=: read -r kind name unit <<<"$spec"
    if podman "$kind" exists "$name" >/dev/null 2>&1; then continue; fi
    if systemctl --user is-active --quiet "$unit"; then
      ql_info "$name is missing while $unit is active; recreating it"
      systemctl --user restart "$unit" || ql_die "cannot restart $unit"
      podman "$kind" exists "$name" >/dev/null 2>&1 || ql_die "$unit did not recreate $name"
    fi
  done
}

# app_containers: name:unit of every container this host runs
app_containers() {
  printf '%s\n' n8n-postgres:n8n-postgres.service n8n:n8n.service
  if app_runners_enabled; then printf '%s\n' n8n-runners:n8n-runners.service; fi
  if app_queue_enabled; then
    printf '%s\n' n8n-valkey:n8n-valkey.service n8n-worker-runners:n8n-worker-runners.service n8n-worker:n8n-worker.service
    if app_webhook_enabled; then printf '%s\n' n8n-webhook:n8n-webhook.service; fi
  fi
}

# app_validate_env: dies on a value the units or n8n cannot work with (QL_ENV is loaded)
app_validate_env() {
  local port p k
  ql_assert_match HOST_BIND "$(ql_env_get HOST_BIND)" '[0-9]{1,3}(\.[0-9]{1,3}){3}|\[[0-9A-Fa-f:.]+\]'
  port=$(ql_env_get HOST_PORT)
  ql_assert_match HOST_PORT "$port" '[0-9]{1,5}'
  ((10#$port >= 1 && 10#$port <= 65535)) || ql_die "HOST_PORT=$port is not a TCP port"
  ql_assert_match N8N_RUNNERS_MODE "$(ql_env_get N8N_RUNNERS_MODE external)" 'external|internal'
  ql_assert_match EXECUTIONS_MODE "$(ql_env_get EXECUTIONS_MODE regular)" 'regular|queue'
  ql_assert_match N8N_QUEUE_WEBHOOK_PROCESSOR "$(ql_env_get N8N_QUEUE_WEBHOOK_PROCESSOR false)" 'true|false'
  ql_assert_match N8N_QUEUE_DISABLE_MAIN_WEBHOOKS "$(ql_env_get N8N_QUEUE_DISABLE_MAIN_WEBHOOKS false)" 'true|false'
  if app_queue_enabled; then
    app_runners_enabled || ql_die 'queue mode needs external task runners for the main process and worker'
    p=$(ql_env_get WORKER_CONCURRENCY 5)
    ql_assert_match WORKER_CONCURRENCY "$p" '[0-9]{1,3}'
    ((10#$p >= 1 && 10#$p <= 100)) || ql_die "WORKER_CONCURRENCY=$p must be 1..100"
  elif [[ $(ql_env_get N8N_QUEUE_WEBHOOK_PROCESSOR false) == true ]]; then
    ql_die 'N8N_QUEUE_WEBHOOK_PROCESSOR=true requires EXECUTIONS_MODE=queue'
  fi
  if app_webhook_enabled; then
    p=$(ql_env_get WEBHOOK_PORT 15679)
    ql_assert_match WEBHOOK_PORT "$p" '[0-9]{1,5}'
    ((10#$p >= 1 && 10#$p <= 65535)) || ql_die "WEBHOOK_PORT=$p is not a TCP port"
    [[ $p != "$port" ]] || ql_die "WEBHOOK_PORT must differ from HOST_PORT=$port"
  fi
  if [[ $(ql_env_get N8N_QUEUE_DISABLE_MAIN_WEBHOOKS false) == true ]]; then
    app_webhook_enabled || ql_die 'N8N_QUEUE_DISABLE_MAIN_WEBHOOKS=true requires a webhook processor'
  fi
  ql_assert_match GENERIC_TIMEZONE "$(ql_env_get GENERIC_TIMEZONE Asia/Taipei)" '[A-Za-z0-9_+./-]+'
  ql_assert_match TZ "$(ql_env_get TZ Asia/Taipei)" '[A-Za-z0-9_+./-]+'
  p=$(ql_env_get N8N_PORT 5678)
  [[ $p == 5678 ]] || ql_die "N8N_PORT=$p in $ENV_FILE is n8n's port INSIDE the container and must stay 5678; the host port is HOST_PORT"
  for k in DB_TYPE DB_POSTGRESDB_HOST DB_POSTGRESDB_PORT DB_POSTGRESDB_DATABASE DB_POSTGRESDB_USER \
    DB_POSTGRESDB_PASSWORD_FILE N8N_RUNNERS_AUTH_TOKEN_FILE N8N_RUNNERS_BROKER_LISTEN_ADDRESS POSTGRES_PASSWORD; do
    [[ -z ${QL_ENV[$k]+x} ]] || ql_warn "$k in $ENV_FILE is ignored: n8n.container sets it (passwords are podman secrets)"
  done
  if app_queue_enabled; then
    for k in QUEUE_BULL_REDIS_HOST QUEUE_BULL_REDIS_PORT QUEUE_BULL_REDIS_PASSWORD_FILE N8N_DEFAULT_BINARY_DATA_MODE; do
      [[ -z ${QL_ENV[$k]+x} ]] || ql_warn "$k in $ENV_FILE is ignored in queue mode: the Quadlet units set it"
    done
  fi
  for k in DB_POSTGRESDB_PASSWORD N8N_RUNNERS_AUTH_TOKEN QUEUE_BULL_REDIS_PASSWORD N8N_ENCRYPTION_KEY; do
    [[ -z ${QL_ENV[$k]+x} ]] || ql_die "$k in $ENV_FILE would expose or override a mounted secret; remove it and use the Podman secret"
  done
  [[ -z ${QL_ENV[N8N_DISABLE_PRODUCTION_MAIN_PROCESS]+x} ]] \
    || ql_die 'use N8N_QUEUE_DISABLE_MAIN_WEBHOOKS so only the main process receives N8N_DISABLE_PRODUCTION_MAIN_PROCESS'
  [[ -z ${QL_ENV[WEBHOOK_URL]+x} ]] || ql_warn "WEBHOOK_URL is deprecated since n8n 2.35; use N8N_WEBHOOK_URL (install.sh --public-url sets it)"
  [[ -z ${QL_ENV[N8N_SMTP_PASS]+x} ]] \
    || ql_warn "N8N_SMTP_PASS in $ENV_FILE overrides the $SECRET_SMTP secret; set the SMTP password on the settings page (or the secret) and remove the line"
  return 0
}

# ---- the settings page (config/settings.json, scripts/settings.py) ------------------------
# app_record_package_dir: ~/.config/n8n/package-dir holds the path of this checkout (one line,
# mode 0600). The Cockpit settings page runs <that path>/scripts/settings.py as the owner, so
# every install run rewrites it.
app_record_package_dir() {
  [[ ${QL_DRY_RUN:-0} == 1 ]] && return 0
  local dir
  dir=$(_ql_config_root)/$APP
  [[ -d $dir ]] || ql_die "$dir is missing"
  (umask 077 && printf '%s\n' "$REPO" >"$dir/package-dir.tmp" && mv -f -- "$dir/package-dir.tmp" "$dir/package-dir") \
    || ql_die "cannot write $dir/package-dir"
}

# app_secret_placeholder <name>: an optional secret the settings page sets (the SMTP password).
# Its Secret= line must always resolve and a podman secret cannot be empty, so until somebody
# sets a value a random placeholder labelled io.woowtech.placeholder=true stands in. The
# settings page reports a placeholder as "not set" and never reads it; clearing the value on
# the page puts a new placeholder back. An existing secret is never touched.
app_secret_placeholder() {
  local name=${1:?usage: app_secret_placeholder <secret>}
  if ! podman secret exists "$name" >/dev/null 2>&1; then
    if [[ ${QL_DRY_RUN:-0} == 1 ]]; then
      ql_info "[dry-run] would create the placeholder secret $name"
      return 0
    fi
    # No trailing newline: n8n warns about whitespace around a *_FILE value.
    head -c 32 /dev/urandom | base64 -w0 \
      | podman secret create --label "io.woowtech.app=$APP" --label io.woowtech.placeholder=true "$name" - >/dev/null \
      || ql_die "cannot create the placeholder secret $name"
    ql_info "created the placeholder secret $name (set the value on the settings page)"
  fi
  ql_secret_ensure "$name" random:32 # recorded for uninstall --purge; an existing secret is kept
}

# app_secret_is_placeholder <name>: the secret only stands in for a value nobody set yet
app_secret_is_placeholder() {
  [[ $(podman secret inspect --format '{{index .Spec.Labels "io.woowtech.placeholder"}}' "$1" 2>/dev/null) == true ]]
}

# app_set_public_url <url> [envfile]: the five public-URL keys, for a tunnel or NPM in front
app_set_public_url() {
  local url=$1 f=${2:-$ENV_FILE} scheme host
  [[ $url =~ ^(https?)://([A-Za-z0-9.-]+)(:[0-9]+)?(/.*)?$ ]] || ql_die "--public-url: '$url' is not an http(s) URL"
  scheme=${BASH_REMATCH[1]} host=${BASH_REMATCH[2]}
  [[ $url == */ ]] || url=$url/
  ql_env_set "$f" N8N_HOST "$host"
  ql_env_set "$f" N8N_PROTOCOL "$scheme"
  ql_env_set "$f" N8N_EDITOR_BASE_URL "$url"
  ql_env_set "$f" N8N_WEBHOOK_URL "$url"
  ql_env_set "$f" N8N_PROXY_HOPS 1
  ql_info "public URL set to $url (N8N_HOST, N8N_PROTOCOL, N8N_EDITOR_BASE_URL, N8N_WEBHOOK_URL, N8N_PROXY_HOPS=1)"
}

# app_base_url: where this host reaches the published port
app_base_url() {
  local b
  b=$(ql_env_get HOST_BIND)
  case $b in 0.0.0.0) b=127.0.0.1 ;; '[::]') b='[::1]' ;; esac
  printf 'http://%s:%s' "$b" "$(ql_env_get HOST_PORT)"
}

# ---- render ---------------------------------------------------------------------------------
# app_render <workdir> <envfile>: stage the units this host installs, render them into
# <workdir>/out and run the generator dry-run. Dies on any problem; nothing is installed.
app_render() {
  local w=$1 env=$2
  mkdir -p "$w/src" "$w/out"
  cp -p "$REPO"/quadlet/*.container "$REPO"/quadlet/*.volume "$REPO"/quadlet/*.network "$REPO"/systemd/* "$w/src/"
  if app_runners_enabled; then cp -p "$REPO/quadlet/optional/n8n-runners.container" "$w/src/"; fi
  if app_queue_enabled; then
    cp -p "$REPO"/quadlet/queue/*.container "$REPO"/quadlet/queue/*.volume "$w/src/"
    cat "$REPO/quadlet/queue/n8n-main.fragment" >>"$w/src/n8n.container"
    if [[ $(ql_env_get N8N_QUEUE_DISABLE_MAIN_WEBHOOKS false) == true ]]; then
      printf '\n[Container]\nEnvironment=N8N_DISABLE_PRODUCTION_MAIN_PROCESS=true\n' >>"$w/src/n8n.container"
    fi
    if ! app_webhook_enabled; then rm -f "$w/src/n8n-webhook.container"; fi
  fi
  ql_render "$w/src" "$env" "$REPO/quadlet/render-vars" "$w/out" \
    "WEBHOOK_PORT=$(ql_env_get WEBHOOK_PORT 15679)" \
    "WORKER_CONCURRENCY=$(ql_env_get WORKER_CONCURRENCY 5)" \
    "GENERIC_TIMEZONE=$(ql_env_get GENERIC_TIMEZONE Asia/Taipei)" \
    "TZ=$(ql_env_get TZ Asia/Taipei)"
  if app_runners_enabled; then
    mkdir -p "$w/out/config"
    cp -p "$REPO/config/n8n-task-runners.json" "$w/out/config/"
  fi
  if app_queue_enabled; then
    mkdir -p "$w/out/config"
    cp -p "$REPO/config/start-valkey.sh" "$w/out/config/"
  fi
  ql_dryrun "$w/out" --verify --ref-dir "$QDIR" || ql_die "the rendered units failed the dry-run; nothing was installed"
}

# ---- install state (quadlet-lib keeps a sha256sum-format manifest per app) -----------------
app_manifest() { printf '%s/manifest' "$APP_STATE_DIR"; }
app_is_installed() { [[ -s $(app_manifest) ]]; }
app_require_installed() { app_is_installed || ql_die "$APP is not installed on this host (run scripts/install.sh first)"; }
# app_installed_file <basename>: the unit file is in the manifest
app_installed_file() { app_is_installed && awk -v b="$1" '{ n = split($2, p, "/"); if (p[n] == b) f = 1 } END { exit !f }' "$(app_manifest)"; }
app_installed_queue_enabled() {
  app_installed_file n8n-valkey.container && [[ -f $QDIR/n8n.container ]] \
    && grep -qx 'Environment=EXECUTIONS_MODE=queue' "$QDIR/n8n.container"
}

# The manifest describes the running topology even when n8n.env has already been edited.
# Keep the database up while stopping its clients for a consistent logical dump.
app_installed_units() {
  local name
  for name in n8n-postgres n8n-valkey n8n n8n-runners n8n-worker-runners n8n-worker n8n-webhook; do
    if app_installed_file "$name.container"; then printf '%s.service\n' "$name"; fi
  done
}
app_stop_runtime() {
  local name
  for name in n8n-webhook n8n-worker n8n n8n-worker-runners n8n-runners n8n-valkey; do
    if app_installed_file "$name.container"; then
      systemctl --user stop "$name.service" || ql_die "cannot stop $name.service"
    fi
  done
}

# app_snapshot_units <dir>: copy installed units plus config/ files into the
# layout ql_install_files expects, so upgrade rollback restores both.
app_snapshot_units() {
  local dest=$1 sha path config_dir
  config_dir=$(_ql_config_root)/$APP
  mkdir -p "$dest"
  while read -r sha path; do
    [[ -n $sha && -f $path ]] || continue
    if [[ $path == "$config_dir"/* ]]; then
      mkdir -p "$dest/config"
      cp -p -- "$path" "$dest/config/"
    else
      cp -p -- "$path" "$dest/"
    fi
  done <"$(app_manifest)"
}

# The container reads the env file at start, so a changed file must restart it. The file is
# not rendered, so track its hash here and mark the readers pending when it changed.
app_env_hash() { sha256sum <"$ENV_FILE" | cut -d' ' -f1; }
app_env_mark_if_changed() {
  local f=$APP_STATE_DIR/env.sha256
  local -a readers=("${ENV_READERS[@]}")
  if app_queue_enabled; then readers+=(n8n-worker.service); fi
  if app_webhook_enabled; then readers+=(n8n-webhook.service); fi
  if [[ ! -f $f || $(<"$f") != "$(app_env_hash)" ]]; then ql_mark_changed "$APP" "${readers[@]}"; fi
}
app_env_record() {
  [[ ${QL_DRY_RUN:-0} == 1 ]] && return 0
  mkdir -p "$APP_STATE_DIR" && app_env_hash >"$APP_STATE_DIR/env.sha256"
}

# ---- secrets, database ----------------------------------------------------------------------
# app_save_secret <name> <file>: the secret value into a 0600 file, without a trailing newline
app_save_secret() {
  local v
  v=$(podman secret inspect --showsecret --format '{{.SecretData}}' "$1") || ql_die "cannot read secret $1"
  (umask 077 && printf '%s' "$v" >"$2") || ql_die "cannot write $2"
}

# app_dump_db <file>: pg_dump -Fc of the n8n database (the DB container must run)
app_dump_db() {
  (umask 077 && podman exec "$DB_CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc >"$1.partial") \
    || { rm -f -- "$1.partial"; ql_die "pg_dump of $DB_NAME failed"; }
  mv -f -- "$1.partial" "$1"
  ql_info "dumped database $DB_NAME -> $1 ($(du -h -- "$1" | cut -f1))"
}

# app_dump_roles <file>: the roles with their password hashes (pg_dump does not include them)
app_dump_roles() {
  (umask 077 && podman exec "$DB_CONTAINER" pg_dumpall -U "$DB_USER" --roles-only >"$1.partial") \
    || { rm -f -- "$1.partial"; ql_die "pg_dumpall --roles-only failed"; }
  mv -f -- "$1.partial" "$1"
}

# app_restore_db <dump>: drop and recreate the n8n database from a pg_dump -Fc file.
# Nothing may be connected to it (stop n8n.service first).
app_restore_db() {
  podman exec -i "$DB_CONTAINER" pg_restore -U "$DB_USER" -d postgres --clean --if-exists --create <"$1" \
    || ql_die "pg_restore of $1 failed"
  ql_info "restored database $DB_NAME from $1"
}

# app_restore_roles <roles.sql>: role attributes and password hashes from a backup.
# "role already exists" errors are expected and ignored.
app_restore_roles() {
  podman exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d postgres -q >/dev/null 2>&1 <"$1" || true
}

# app_volume_replace <volume> <tar>: empty the volume in place, then import the tar. In place
# (not rm + create) because a stopped *-legacy-* container may still reference the volume.
app_volume_replace() {
  local vol=$1 tar=$2 mp users
  users=$(podman ps --filter "volume=$vol" --format '{{.Names}}' 2>/dev/null || true)
  [[ -z $users ]] || ql_die "volume $vol is in use by running container(s): ${users//$'\n'/ }"
  podman volume exists "$vol" || podman volume create --label "io.woowtech.app=$APP" "$vol" >/dev/null \
    || ql_die "cannot create volume $vol"
  mp=$(podman volume inspect --format '{{.Mountpoint}}' "$vol") || ql_die "cannot inspect volume $vol"
  [[ $mp == /*/* ]] || ql_die "unexpected mountpoint '$mp' for volume $vol"
  podman unshare find "$mp" -mindepth 1 -delete || ql_die "cannot empty volume $vol"
  podman volume import "$vol" "$tar" || ql_die "podman volume import $vol failed"
  ql_info "volume $vol replaced from ${tar##*/}"
}

# app_write_checksums <dir>: SHA256SUMS over every file below <dir> (restore.sh verifies it)
app_write_checksums() {
  local list
  list=$(cd -- "$1" && find . -type f ! -name 'SHA256SUMS*' ! -name '*.sha256' -printf '%P\n' | LC_ALL=C sort) \
    || ql_die "cannot list $1"
  (cd -- "$1" && umask 077 && while IFS= read -r f; do if [[ -n $f ]]; then sha256sum -- "$f"; fi; done <<<"$list" >SHA256SUMS.tmp \
    && mv -f SHA256SUMS.tmp SHA256SUMS) || ql_die "cannot write $1/SHA256SUMS"
}

# app_new_backup_dir [dir]: a fresh private directory. Without an argument it is
# ~/backups/n8n/<timestamp>, with -2, -3, ... when several backups land in the same second.
app_new_backup_dir() {
  local d=${1:-} base i=2
  if [[ -z $d ]]; then
    base=$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)
    d=$base
    while [[ -e $d ]]; do d=$base-$i; i=$((i + 1)); done
  fi
  [[ ! -e $d ]] || ql_die "$d already exists"
  (umask 077 && mkdir -p -- "$d") || ql_die "cannot create $d"
  printf '%s' "$d"
}

# app_running <container>: the container exists and runs
app_running() { [[ $(podman inspect --format '{{.State.Running}}' "$1" 2>/dev/null) == true ]]; }

# app_running_version: the n8n version inside the running container ("" when it does not run)
app_running_version() {
  if app_running n8n; then podman exec n8n n8n --version 2>/dev/null | tr -d '\r' | tail -n1; fi
  return 0
}

# app_confirm <what>: interactive "type the app name" confirmation unless --yes was given
app_confirm() {
  [[ ${ASSUME_YES:-0} == 1 || ${QL_DRY_RUN:-0} == 1 ]] && return 0
  [[ -t 0 ]] || ql_die "$1; add --yes to confirm non-interactively"
  local answer
  read -r -p "$1. Type '$APP' to continue: " answer
  [[ $answer == "$APP" ]] || ql_die "aborted; nothing was changed"
}

# ---- the legacy rollback model (STANDARD 7a; quadlet-lib >= 1.4.0) -----------------------
# Keeping the legacy containers renamed and stopped is a rollback path only while nothing
# starts them again. The user unit podman-restart.service runs
# `podman start --all --filter restart-policy=always` at boot, so where it is enabled a
# renamed, stopped container whose policy is exactly `always` revives and fights the new
# Quadlet container for its name, ports and volumes. podman 4.9.3 cannot defuse that in
# place - `podman update` is cgroup-only, a restart policy is fixed at create time - so the
# answer there is to capture the container and remove it. ql_rollback_strategy asks this
# host (is that unit enabled, what is each container's policy) and answers `rename` or
# `capture`; it never looks at a host name.

# app_legacy_capture <backup dir> <container>...: write the rollback copy of each container.
# Read-only towards the containers, so it belongs in the prepare phase, before any downtime:
# a container the library cannot replay (an empty CreateCommand - created through the podman
# API rather than the CLI) is refused here, while the legacy stack is still running.
app_legacy_capture() {
  local bk=${1:?usage: app_legacy_capture <backup dir> <container>...} c meta
  shift
  for c in "$@"; do
    meta=$bk/legacy-container/$c/meta
    if [[ -f $meta ]]; then
      ql_info "the rollback copy of $c is already in $bk/legacy-container/$c"
    else
      ql_capture_container "$c" "$bk" >/dev/null
    fi
    [[ $(sed -n 's/^RECREATABLE=//p' "$meta" | tail -n1) == 1 ]] || ql_die \
      "$c was created through the podman API, not the CLI, so its create command cannot be replayed and a capture-based rollback is impossible. Either disable podman-restart.service (then the legacy containers can simply be renamed) or plan to rebuild $c by hand from $bk/legacy-container/$c/inspect.json"
  done
}

# app_legacy_retire <strategy> <suffix> <backup dir> <container>...: take the legacy
# containers out of the new stack's way, in the shape the strategy asked for.
app_legacy_retire() {
  # The suffix is empty on the capture path: nothing is renamed there, so there is no
  # <name>-legacy-<suffix> to name. ${2-} rather than ${2:?}, which would abort the script.
  local strategy=${1:?} sfx=${2-} bk=${3:?} c
  shift 3
  for c in "$@"; do
    case $strategy in
      rename)
        [[ -n $sfx ]] || ql_die "the rename path needs a suffix for $c-legacy-<suffix>"
        podman rename "$c" "$c-legacy-$sfx" || ql_die "podman rename $c failed"
        ql_info "renamed $c -> $c-legacy-$sfx (stopped, kept for --rollback)" ;;
      capture)
        [[ -f $bk/legacy-container/$c/meta ]] || ql_die "no rollback copy of $c in $bk; nothing was removed"
        # A plain rm on purpose: `podman rm -v` would delete the anonymous volumes that the
        # capture records and expects to find again.
        podman rm "$c" >/dev/null || ql_die "podman rm $c failed"
        ql_info "removed $c; --rollback recreates it from $bk/legacy-container/$c" ;;
      *) ql_die "unknown rollback strategy '$strategy'" ;;
    esac
  done
}

# app_legacy_restore <suffix> <backup dir> <container>...: bring the legacy containers back,
# whichever shape the cutover used. A recreated container comes back stopped and with its
# original restart policy; the caller starts it, exactly as it starts a renamed one.
app_legacy_restore() {
  # An empty suffix means the cutover captured rather than renamed: there is no
  # <name>-legacy-<suffix> to look for, only the rollback copy.
  local sfx=${1-} bk=${2:?} c
  shift 2
  for c in "$@"; do
    if [[ -n $sfx ]] && podman container exists "$c-legacy-$sfx"; then
      podman rename "$c-legacy-$sfx" "$c" || ql_die "podman rename $c-legacy-$sfx failed"
      ql_info "renamed $c-legacy-$sfx -> $c"
    elif [[ -f $bk/legacy-container/$c/meta ]]; then
      ql_recreate_container "$bk" "$c" >/dev/null || ql_die "could not recreate $c from $bk"
      ql_info "recreated $c from $bk/legacy-container/$c (stopped, with its original restart policy)"
    else
      ql_die "neither the renamed container ${sfx:+$c-legacy-$sfx }nor a rollback copy in $bk exists; restore $c by hand"
    fi
  done
}
