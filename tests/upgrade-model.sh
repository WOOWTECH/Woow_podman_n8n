#!/usr/bin/env bash
# tests/upgrade-model.sh: what tests/smoke.sh and scripts/upgrade.sh do around a restart.
#   smoke.sh    waits for a unit that is still starting, fails a failed unit at once, and fails a
#               unit that never becomes active after the timeout
#   upgrade.sh  keeps a good upgrade whose worker and webhook start late, and puts
#               ~/.config/n8n/package-dir back when it aborts or rolls back
#
#   tests/upgrade-model.sh [name-filter]
#
# No container is created and the real user manager is never touched. The doubles in tests/shims
# (vendored, so not edited here) sit behind the ones written below: unit state sequences and the
# Requires= restart of systemd, more podman answers, curl, ss, loginctl, the Quadlet generator and
# systemd-analyze. Every test gets its own HOME, installs a queue-mode stack with a webhook
# processor from a copy of this checkout, and runs the real scripts against it.
#
# Every test runs in its own subshell on purpose (isolated HOME, shim state, env), so the
# "modified in a subshell" notes do not apply here:
# shellcheck disable=SC2030,SC2031
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
SHIMS=$HERE/shims
FILTER=${1:-}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/n8n-upgrade-tests.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
eq() { [[ $1 == "$2" ]] || die_t "${3:-value}: expected [$2] got [$1]"; }
has() { [[ $1 == *"$2"* ]] || die_t "${3:-output} lacks [$2] in:"$'\n'"$1"; }
hasnt() { [[ $1 != *"$2"* ]] || die_t "${3:-output} must not contain [$2] in:"$'\n'"$1"; }

# ---- doubles --------------------------------------------------------------------------------
mkdir -p "$ROOT/bin"

# What the n8n scripts ask and tests/shims/podman does not answer; the rest goes to it.
cat >"$ROOT/bin/podman" <<'EOF'
#!/usr/bin/env bash
units=$HOME/.config/containers/systemd
case "$*" in
  'inspect --format {{.State.Running}} '*) echo true ;;
  'inspect --format {{.ImageName}} '*) sed -n 's/^Image=//p' "$units/${!#}.container" ;;
  'volume inspect --format {{.Mountpoint}} '*) echo "$SHIM_STATE/volumes/${!#}" ;;
  'exec n8n n8n --version') sed -n 's/^Image=.*://p' "$units/n8n.container" ;;
  'exec '*' cat /etc/n8n-task-runners.json') cat "$HOME/.config/n8n/n8n-task-runners.json" ;;
  'logs '*) printf 'Registered runner "launcher-%s"\n' javascript python ;;
  *) exec "$SHIMS/podman" "$@" ;;
esac
EOF

# tests/shims/systemctl, plus:
#   units/<unit>/states   what is-active answers: one line per call, the last line stays
#   restart n8n.service   the units that Require= it restart too and are not active at once
#   BAD_NEW_UNIT=1        n8n.service fails when it runs a unit other than the previous one
cat >"$ROOT/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
units=$HOME/.config/containers/systemd
state_of() { mkdir -p "$SHIM_STATE/units/$1"; printf '%s' "$SHIM_STATE/units/$1/states"; }
case ${2:-} in
  is-active)
    f=$(state_of "${!#}")
    if [[ -f $f ]]; then
      printf 'systemctl %s\n' "$*" >>"$SHIM_STATE/calls"
      state=$(head -n1 "$f")
      (($(wc -l <"$f") == 1)) || sed -i 1d "$f"
      [[ " $* " == *' --quiet '* ]] || echo "$state"
      [[ $state == active ]] && exit 0
      exit 3
    fi ;;
  start | stop) # both return when the unit is done with it
    for u in "${@:3}"; do rm -f "$(state_of "$u")"; done ;;
esac
"$SHIMS/systemctl" "$@" || exit
[[ ${2:-} == restart && " ${*:3} " == *' n8n.service '* ]] || exit 0
for f in "$units"/*.container; do
  grep -qE '^Requires=(.* )?n8n\.service( |$)' "$f" || continue
  u=${f##*/}
  printf '%s\n' activating activating activating active >"$(state_of "${u%.container}.service")"
done
if [[ ${BAD_NEW_UNIT:-0} == 1 ]] && ! grep -qx '# previous release' "$units/n8n.container"; then
  echo failed >"$(state_of n8n.service)"
fi
EOF

# Enough of the Quadlet generator for ql_dryrun: one unit per file. FAIL_QUADLET=1 makes it fail.
cat >"$ROOT/bin/quadlet" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} != -version ]] || { echo 4.9.3; exit 0; }
[[ ${FAIL_QUADLET:-0} != 1 ]] || { echo 'quadlet: told to fail' >&2; exit 1; }
for f in "$QUADLET_UNIT_DIRS"/*; do
  name=${f##*/}
  case $name in
    *.container) unit=${name%.container}.service ;;
    *.volume) unit=${name%.volume}-volume.service ;;
    *.network) unit=${name%.network}-network.service ;;
    *) continue ;;
  esac
  printf -- '---%s---\n[Service]\nExecStart=/bin/true\n' "$unit"
done
EOF

printf '#!/bin/sh\nprintf 200\n' >"$ROOT/bin/curl"
printf '#!/bin/sh\necho yes\n' >"$ROOT/bin/loginctl" # linger is on
printf '#!/bin/sh\nexit 0\n' >"$ROOT/bin/systemd-analyze"
cat >"$ROOT/bin/ss" <<'EOF'
#!/usr/bin/env bash
last=${!#} # "sport = :<port>"
echo "LISTEN 0 4096 127.0.0.1:${last##*:} 0.0.0.0:*"
EOF
chmod +x "$ROOT/bin/"*

# ---- fixtures -------------------------------------------------------------------------------
# mk_stack: an installed queue-mode stack with a webhook processor. $T/old is the checkout it was
# installed from: this one except for one line of n8n.container, so an upgrade changes only that unit.
mk_stack() {
  mkdir -p "$T/old" "$HOME/.config/n8n" "$SHIM_STATE/networks" \
    "$SHIM_STATE"/volumes/{n8n_n8n_data,n8n_postgres_data,n8n_valkey_data}
  : >"$SHIM_STATE/networks/n8n-network"
  cp -R "$REPO/config" "$REPO/quadlet" "$REPO/scripts" "$REPO/systemd" "$REPO/tests" "$T/old/"
  sed -i '1i # previous release' "$T/old/quadlet/n8n.container"
  sed -e 's/^EXECUTIONS_MODE=.*/EXECUTIONS_MODE=queue/' \
    -e 's/^N8N_QUEUE_WEBHOOK_PROCESSOR=.*/N8N_QUEUE_WEBHOOK_PROCESSOR=true/' \
    "$REPO/config/n8n.env.example" >"$HOME/.config/n8n/n8n.env"
  chmod 600 "$HOME/.config/n8n/n8n.env"
  "$T/old/scripts/install.sh" --no-smoke >"$T/install.log" 2>&1 \
    || die_t "the fixture install failed:"$'\n'"$(cat "$T/install.log")"
  rm -f "$SHIM_STATE"/units/*/states # everything has come up
  : >"$SHIM_STATE/calls"
}
OUT='' RC=0
smoke() { RC=0; OUT=$("$REPO/tests/smoke.sh" "$@" 2>&1) || RC=$?; }
upgrade() { RC=0; OUT=$("$REPO/scripts/upgrade.sh" --yes 2>&1) || RC=$?; }
# states <unit> <state>...: what is-active answers from now on
states() {
  local unit=$1
  shift
  mkdir -p "$SHIM_STATE/units/$unit"
  printf '%s\n' "$@" >"$SHIM_STATE/units/$unit/states"
}
# looks <unit>: how often is-active asked about it
looks() { grep -cE "^systemctl --user is-active (--quiet )?$1\$" "$SHIM_STATE/calls" || true; }
pointer() { cat "$HOME/.config/n8n/package-dir"; }

# ---- smoke.sh: the units ---------------------------------------------------------------------
t_smoke_waits_for_units_that_are_still_starting() {
  mk_stack
  states n8n-worker.service activating activating activating active
  states n8n-webhook.service inactive activating active # its start job is still queued at first
  smoke --timeout 30
  eq "$RC" 0 "smoke status (output: $OUT)"
  has "$OUT" "ok   n8n-worker.service is active"
  has "$OUT" "ok   n8n-webhook.service is active"
  eq "$(looks n8n-worker.service)" 4 "looks at the worker"
}

t_smoke_fails_a_failed_unit_at_once() {
  mk_stack
  states n8n-worker.service failed
  smoke --timeout 900
  eq "$RC" 1 "smoke status (output: $OUT)"
  has "$OUT" "FAIL n8n-worker.service is active"
  eq "$(looks n8n-worker.service)" 1 "looks at a failed unit"
}

t_smoke_fails_a_unit_that_never_becomes_active() {
  mk_stack
  states n8n-worker.service activating
  local start=$SECONDS
  smoke --timeout 3
  eq "$RC" 1 "smoke status (output: $OUT)"
  has "$OUT" "FAIL n8n-worker.service is active"
  has "$OUT" "n8n-worker.service not active after 3s (activating)"
  has "$OUT" "ok   n8n-webhook.service is active" "the units after it are still checked"
  (($(looks n8n-worker.service) > 1)) || die_t "smoke did not wait for the unit"
  ((SECONDS - start < 60)) || die_t "the wait is not bounded by --timeout"
}

# ---- upgrade.sh ------------------------------------------------------------------------------
t_upgrade_keeps_a_good_upgrade_whose_worker_and_webhook_start_late() {
  mk_stack
  eq "$(pointer)" "$T/old" "pointer after the install"
  upgrade
  eq "$RC" 0 "upgrade status (output: $OUT)"
  has "$OUT" "complete (pre-upgrade backup:"
  hasnt "$OUT" "rolling back"
  # both restarted with n8n and somebody had to sit through their "activating" answers
  eq "$(cat "$SHIM_STATE/units/n8n-worker.service/states")" active "last state of the late worker"
  eq "$(cat "$SHIM_STATE/units/n8n-webhook.service/states")" active "last state of the late webhook"
  eq "$(pointer)" "$REPO" "pointer after a successful upgrade"
}

t_upgrade_rollback_restores_the_package_dir_pointer() {
  mk_stack
  export BAD_NEW_UNIT=1
  upgrade
  eq "$RC" 1 "upgrade status (output: $OUT)"
  has "$OUT" "rolled back to"
  grep -qx '# previous release' "$HOME/.config/containers/systemd/n8n.container" \
    || die_t "the previous n8n.container is not back"
  eq "$(pointer)" "$T/old" "pointer after a rollback"
  eq "$(stat -c %a "$HOME/.config/n8n/package-dir")" 600 "pointer mode"
}

t_upgrade_rollback_removes_a_pointer_that_did_not_exist() {
  mk_stack
  rm "$HOME/.config/n8n/package-dir"
  export BAD_NEW_UNIT=1
  upgrade
  eq "$RC" 1 "upgrade status (output: $OUT)"
  has "$OUT" "rolled back to"
  [[ ! -e $HOME/.config/n8n/package-dir ]] || die_t "the rollback left a pointer to $(pointer)"
}

t_upgrade_abort_restores_the_package_dir_pointer() {
  mk_stack
  export FAIL_QUADLET=1 # install.sh records its checkout, then fails before anything restarts
  upgrade
  eq "$RC" 1 "upgrade status (output: $OUT)"
  has "$OUT" "upgrade aborted"
  eq "$(pointer)" "$T/old" "pointer after an abort"
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/state" "$T/run" "$T/tmp"
    export HOME=$T/home SHIM_STATE=$T/state XDG_RUNTIME_DIR=$T/run TMPDIR=$T/tmp USER=tester
    export PATH="$ROOT/bin:$PATH" SHIMS QL_POLL_INTERVAL=0.05 SHIM_DEFAULT_HEALTHY=1 SHIM_IMAGES_ALL=1
    export QL_QUADLET_BIN=$ROOT/bin/quadlet QL_USER_GENERATOR=$ROOT/bin/quadlet
    export QL_SD_PRIVATE=$T/none QL_SHADOW_DIRS=$T/none
    unset QL_DRY_RUN QL_STATE_ROOT QL_QUADLET_DIR QL_CONFIG_ROOT QL_SYSTEMD_USER_DIR QL_LOCK_HELD
    unset BAD_NEW_UNIT FAIL_QUADLET
    : >"$SHIM_STATE/calls"
    for c in podman systemctl curl ss loginctl systemd-analyze; do
      [[ $(command -v "$c") == "$ROOT/bin/$c" ]] || die_t "$c is not the double; refusing to run"
    done
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1))
    printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1))
    FAILED+=("$t")
    printf 'FAIL  %s\n' "$t"
    tail -n 30 "$log" | sed 's/^/      | /'
  fi
}

for t in $(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p'); do run "$t"; done
printf '\n%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
