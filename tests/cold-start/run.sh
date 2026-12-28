#!/usr/bin/env bash
# tests/cold-start/run.sh: install the n8n queue stack (main process, worker, webhook processor,
# Valkey, PostgreSQL and both task runners) as the test user and cold-start it repeatedly,
# recording what systemd and podman report.
#
# CI ONLY: a throwaway GitHub-hosted runner prepared by prepare-runner.sh. It uses sudo, stops and
# starts a user manager and creates podman resources. Never run it on a real machine.
#
#   tests/cold-start/run.sh <before|upgrade|fresh>      (results: CS_OUT, default $RUNNER_TEMP/cs-out)
#
#   before   install the base commit (the main commit this branch is based on; on main itself the
#            previous main commit), then the cold starts (the evidence before the change)
#   upgrade  install the base commit, upgrade to this commit with scripts/upgrade.sh (the path of
#            an installed host), then the cold starts
#   fresh    install this commit on the clean runner, then the cold starts
#
# Cold starts (CS_CYCLES, default 5). Odd ones: systemctl --user stop n8n.target, then start it.
# Even ones: stop the test user's whole user manager, remove its runtime directory as a reboot
# does, and start the manager again (linger: default.target starts the stack). After each start:
# wait until every container is healthy, watch CS_OBSERVE (default 60) more seconds, then save the
# test user's journal (from 65 s before the stop: the last health checks before it), a
# once-a-second record of the user manager state and failed units, and the container IDs.
# Then, with the stack running: n8n-worker.service restarted alone, n8n-webhook.service restarted
# alone (is the main process's crash.journal still there?), and a crash of the main process
# (podman kill -s KILL: no clean exit; does its next start report "Last session crashed"?).
# evaluate.py judges them.
#
# Images: the public images of release lock 2026.12.27-rc1, pulled by digest, checked against the
# locked image IDs and tagged with the package's pins (install.sh then pulls nothing). Passwords:
# generated here, masked in the log (::add-mask::) and kept outside the results directory.
# shellcheck disable=SC2317 # functions run through step()
# shellcheck disable=SC2024 # the logs belong to the runner user; sudo only runs the command
set -uo pipefail
variant=${1:?usage: run.sh <before|upgrade|fresh>}
case $variant in before | upgrade | fresh) ;; *) echo "unknown variant $variant" >&2; exit 2 ;; esac
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CS_OUT=${CS_OUT:-${RUNNER_TEMP:?}/cs-out}
: "${CS_USER:?run prepare-runner.sh first}" "${CS_UID:?run prepare-runner.sh first}"
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] \
  || { echo 'refusing: this script only runs on a GitHub-hosted runner' >&2; exit 1; }
CYCLES=${CS_CYCLES:-5}
OBSERVE=${CS_OBSERVE:-60}
READY_TIMEOUT=${CS_READY_TIMEOUT:-600}
UHOME=$(getent passwd "$CS_USER" | cut -d: -f6)
PRIVATE=${RUNNER_TEMP:?}/cold-start-private # generated passwords for the scrub step; never uploaded
LOGS=$CS_OUT/logs
STEPS=$CS_OUT/steps.jsonl
CYCLE_INDEX=$CS_OUT/cycles.jsonl
mkdir -p "$LOGS" "$CS_OUT/cycles"
install -d -m 0700 "$PRIVATE"
: >"$STEPS"
: >"$CYCLE_INDEX"
: >"$CS_OUT/restarts.jsonl"
failed=0

UNITS=(n8n-postgres.service n8n-valkey.service n8n.service n8n-runners.service n8n-worker-runners.service n8n-worker.service n8n-webhook.service)
CONTAINERS=(n8n-postgres n8n-valkey n8n n8n-runners n8n-worker-runners n8n-worker n8n-webhook)
# release lock 2026.12.27-rc1: registry digest, image ID, the tag the package pins
IMAGES=(
  'docker.io/n8nio/n8n@sha256:371dd463f02e8c35a4bc5aaf9855fc4cfec1babab97e5a02a1e31923a2ec8f5a c8d7cd6bf08e1837180b767d77903889e0f3f022accda90579f5e99ca2a2bdfb docker.io/n8nio/n8n:2.43.6'
  'docker.io/n8nio/runners@sha256:f9e0b2826586dcb2c56ebf4ab437b0636aef829c5d161091e86618a0ff61dc45 28c5a510d7624e5ce079d2204e4d8421bc96ced83ebc2e1717d6ee33a0ccc1bb docker.io/n8nio/runners:2.43.6'
  'docker.io/library/postgres@sha256:ac838714b7d794185a866e5a6b479b954e7d8a070568aa0acac6fe07c3070bf5 4278d7b1e3deb3193ddc803158f6532963f059fc25a2eefaee4b5a9e71741873 docker.io/library/postgres:16.15-alpine'
  'docker.io/valkey/valkey@sha256:ac81eb0a7b37e054000af8fdd5e6c3eb17249caa71eba79c003a145e518415e5 650ff8153447d257696648bc63a77522cf6e760145be45ce65a408a918229915 docker.io/valkey/valkey:8.1.11-alpine'
)

# shellcheck source=tests/cold-start/lib.sh
. "$HERE/lib.sh"
say() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# step <name> <command...>: full output to logs/<name>.log, one line on the console, rc recorded.
# A failed step is recorded for evaluate.py, which decides the job's result.
step() {
  local name=$1 start rc
  shift
  start=$SECONDS
  "$@" >"$LOGS/$name.log" 2>&1 </dev/null
  rc=$?
  python3 -I -c 'import json, sys; print(json.dumps({"step": sys.argv[1], "rc": int(sys.argv[2]), "seconds": int(sys.argv[3])}))' \
    "$name" "$rc" "$((SECONDS - start))" >>"$STEPS"
  say "step $name rc=$rc ($((SECONDS - start)) s)"
  return "$rc"
}

# ---- commits -----------------------------------------------------------------------------------
HEAD_SHA=$(git -C "$ROOT" rev-parse HEAD)
MAIN_HEAD=$(git -C "$ROOT" rev-parse refs/remotes/origin/main 2>/dev/null || true)
[[ -n $MAIN_HEAD ]] || { echo 'origin/main is missing (checkout with fetch-depth: 0)' >&2; exit 1; }
BASE_SHA=$(git -C "$ROOT" merge-base HEAD refs/remotes/origin/main)
if [[ $BASE_SHA == "$HEAD_SHA" ]]; then
  # this commit is on main (a push to main, or a manual run there): compare with the main commit
  # before it (the first parent of a merge)
  BASE_SHA=$(git -C "$ROOT" rev-parse HEAD^1)
fi
say "variant $variant: this commit ${HEAD_SHA:0:12}, main ${MAIN_HEAD:0:12}, base ${BASE_SHA:0:12}"

# stage <commit> <label>: the commit's tree as the test user's package checkout ~/pkg-<label>
stage() {
  local dir=$UHOME/pkg-$2
  sudo install -d -o "$CS_USER" -g "$CS_USER" -m 0755 "$dir" || return 1
  git -C "$ROOT" archive --format=tar "$1" | as_user tar -x -C "$dir"
}

seed_images() { # seed_images <commit>
  local entry ref id tag got attempt pins
  for entry in "${IMAGES[@]}"; do
    read -r ref id tag <<<"$entry"
    # the package must pin exactly the tag this harness seeds
    # (no grep -q at the end of a pipe: with pipefail an early exit fails the writer)
    pins=$(git -C "$ROOT" grep -h -F "Image=$tag" "$1" -- quadlet || true)
    grep -q -x -F "Image=$tag" <<<"$pins" || { echo "the package does not pin $tag"; return 1; }
    got=''
    for attempt in 1 2 3 4; do
      got=$(as_user podman pull -q "$ref" | tail -n1) && [[ -n $got ]] && break
      echo "pull $ref failed (attempt $attempt)"
      sleep $((15 * attempt))
    done
    got=${got#sha256:}
    [[ $got == "$id" ]] || { echo "$ref: image ID '$got' is not the locked $id"; return 1; }
    as_user podman tag "$id" "$tag" || return 1
    echo "$tag = $ref (image ${id:0:12})"
  done
}

# Passwords for the first install: generated and masked (::add-mask:: must reach the job's own
# output, so this never runs inside step), kept in $PRIVATE for the scrub step, never printed.
make_secrets() {
  local db runners valkey
  db=$(openssl rand -hex 24)
  runners=$(openssl rand -hex 32)
  valkey=$(openssl rand -hex 24)
  echo "::add-mask::$db"
  echo "::add-mask::$runners"
  echo "::add-mask::$valkey"
  printf '%s\n%s\n%s\n' "$db" "$runners" "$valkey" >>"$PRIVATE/secrets.txt"
  printf '%s' "$runners" | as_user podman secret create --label io.woowtech.app=n8n n8n-runners-auth-token - >/dev/null || return 1
  printf '%s' "$valkey" | as_user podman secret create --label io.woowtech.app=n8n n8n-valkey-password - >/dev/null || return 1
  printf '%s' "$db" | as_user bash -c 'umask 077 && cat >.cs-db-password' || return 1
  echo 'generated the database password, the runners token and the Valkey password (masked)'
}

configure_queue() { # what an operator does when reviewing n8n.env: queue mode with a webhook processor
  as_user sed -i -e 's/^EXECUTIONS_MODE=.*/EXECUTIONS_MODE=queue/' \
    -e 's/^N8N_QUEUE_WEBHOOK_PROCESSOR=.*/N8N_QUEUE_WEBHOOK_PROCESSOR=true/' .config/n8n/n8n.env || return 1
  as_user grep -E '^(EXECUTIONS_MODE|N8N_QUEUE_WEBHOOK_PROCESSOR|N8N_RUNNERS_MODE)=' .config/n8n/n8n.env
}

install_at() { # install_at <label>
  local dir=$UHOME/pkg-$1
  step "install-$1-first-run" as_user "$dir/scripts/install.sh" || return 1
  step "configure-queue" configure_queue || return 1
  make_secrets || { echo 'cannot create the test passwords' >&2; return 1; }
  step "install-$1" as_user "$dir/scripts/install.sh" --db-password-file "$UHOME/.cs-db-password" --smoke-timeout 600
  local rc=$?
  as_user rm -f .cs-db-password
  return "$rc"
}

stack_down() { # no n8n container left and every n8n unit inactive or failed
  local active
  [[ -z $(as_user podman ps -q --filter label=io.woowtech.app=n8n 2>/dev/null) ]] || return 1
  active=$(as_user systemctl --user is-active "${UNITS[@]}" 2>/dev/null | grep -cvx -e inactive -e failed)
  ((active == 0))
}

sampler() { # sampler <file> <stop file>: the user manager state and its failed units, every second
  local t st fl
  while [[ ! -e $2 ]]; do
    t=$(now_ms)
    st=$(as_user systemctl --user is-system-running 2>/dev/null)
    fl=$(as_user systemctl --user list-units --state=failed --plain --no-legend --all 2>/dev/null | awk '{print $1}' | paste -sd' ' -)
    printf '{"t": %s, "state": "%s", "failed": "%s"}\n' "$t" "${st:-unavailable}" "$fl" >>"$1"
    sleep 1
  done
}

wait_ready() { # wait_ready <file>: first time each container shows (healthy); all units active
  local deadline=$((SECONDS + READY_TIMEOUT)) out c all t
  local -A first=()
  while ((SECONDS < deadline)); do
    out=$(as_user podman ps --filter label=io.woowtech.app=n8n --format '{{.Names}} {{.Status}}' 2>/dev/null)
    t=$(now_ms)
    all=1
    for c in "${CONTAINERS[@]}"; do
      if [[ -z ${first[$c]:-} ]] && grep -q "^$c .*(healthy)" <<<"$out"; then first[$c]=$t; fi
      [[ -n ${first[$c]:-} ]] || all=0
    done
    if ((all)) && ! as_user systemctl --user is-active "${UNITS[@]}" 2>/dev/null | grep -qvx active; then break; fi
    sleep 2
  done
  {
    printf '{'
    local sep=''
    for c in "${CONTAINERS[@]}"; do
      printf '%s"%s": %s' "$sep" "$c" "${first[$c]:-null}"
      sep=', '
    done
    printf '}\n'
  } >"$1"
  ((all))
}

crash_journal_state() { # is n8n's crash journal in the shared n8n user folder now?
  local mp
  mp=$(as_user podman volume inspect n8n_n8n_data --format '{{.Mountpoint}}' 2>/dev/null) || { echo unknown; return; }
  if as_user podman unshare test -e "$mp/crash.journal"; then echo present; else echo absent; fi
}

cycle() { # cycle <label> <n>
  local label=$1 n=$2 kind dir t_stop t_start t_end cj='not checked' sampler_pid
  if ((n % 2 == 1)); then kind=target; else kind=user-manager; fi
  dir=$CS_OUT/cycles/$label-$n
  mkdir -p "$dir"
  # container IDs name the health-check units in the journal
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$dir/containers-before.txt" 2>&1
  say "cold start $label-$n ($kind): stopping"
  t_stop=$(now_ms)
  if [[ $kind == target ]]; then
    as_user systemctl --user stop n8n.target >"$dir/stop.log" 2>&1
    for _ in $(seq 1 90); do stack_down && break; sleep 2; done
    stack_down || echo 'the stack did not stop within 180 s' >>"$dir/stop.log"
    cj=$(crash_journal_state)
  else
    {
      sudo systemctl stop "user@$CS_UID.service"
      sudo systemctl stop "user-runtime-dir@$CS_UID.service"
      if [[ -e /run/user/$CS_UID ]]; then echo "/run/user/$CS_UID still exists"; else echo "runtime directory removed"; fi
      # as after a power-off: no process of the user survives (podman's pause process started
      # by this harness lives outside the user manager)
      echo "processes of $CS_USER left outside the user manager: $(pgrep -c -u "$CS_USER" || true)"
      sudo pkill -KILL -u "$CS_USER" || true
    } >"$dir/stop.log" 2>&1
  fi
  sleep 3
  # what is already failed before the start (judged apart from what fails after it)
  as_user systemctl --user is-system-running >"$dir/prestart-state.txt" 2>&1
  as_user systemctl --user list-units --state=failed --plain --no-legend --all >"$dir/prestart-failed.txt" 2>&1
  rm -f "$dir/stop-sampler"
  t_start=$(now_ms)
  sampler "$dir/samples.jsonl" "$dir/stop-sampler" &
  sampler_pid=$!
  say "cold start $label-$n ($kind): starting"
  if [[ $kind == target ]]; then
    as_user systemctl --user start n8n.target >"$dir/start.log" 2>&1
  else
    sudo systemctl start "user@$CS_UID.service" >"$dir/start.log" 2>&1
  fi
  local ready=yes
  wait_ready "$dir/ready.json" || ready=no
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$dir/containers-ready.txt" 2>&1
  markers >"$dir/markers.txt" 2>&1
  say "cold start $label-$n: ready=$ready; watching $OBSERVE s"
  sleep "$OBSERVE"
  t_end=$(now_ms)
  touch "$dir/stop-sampler"
  wait "$sampler_pid"
  sleep 2 # let journald write the last lines
  # from 65 s before the stop: the last health checks of every container before it
  sudo journalctl --since "@$((t_stop / 1000 - 65))" --no-pager -o json "_UID=$CS_UID" \
    | python3 -I "$HERE/evaluate.py" journal >"$dir/journal.jsonl"
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$dir/containers.txt" 2>&1
  as_user podman ps -a --filter label=io.woowtech.app=n8n --format '{{.Names}} {{.Status}}' >"$dir/final-ps.txt" 2>&1
  as_user systemctl --user is-system-running >"$dir/final-state.txt" 2>&1
  as_user systemctl --user list-units --state=failed --plain --no-legend --all >"$dir/final-failed.txt" 2>&1
  python3 -I -c 'import json, sys; print(json.dumps({"label": sys.argv[1], "n": int(sys.argv[2]), "kind": sys.argv[3], "dir": sys.argv[4], "t_stop": int(sys.argv[5]), "t_start": int(sys.argv[6]), "t_end": int(sys.argv[7]), "ready": sys.argv[8] == "yes", "crash_journal_after_stop": sys.argv[9]}))' \
    "$label" "$n" "$kind" "${dir#"$CS_OUT"/}" "$t_stop" "$t_start" "$t_end" "$ready" "$cj" >>"$CYCLE_INDEX"
  [[ $ready == yes ]]
}

cycles() { # cycles <label>
  local n
  for n in $(seq 1 "$CYCLES"); do cycle "$1" "$n"; done
}

# ---- with the stack running: one unit restarted alone, a crash of the main process -------------
container_id() { as_user podman container inspect --format '{{.Id}}' "$1" 2>/dev/null || true; }

# window_begin <dir>: what the user manager reports before a test window, then the sampler
# (its PID in SAMPLER_PID); window_end <dir> <t_start> <observe s>: watch, stop the sampler, save
# the journal from 1 s before t_start, the container IDs and the final state (T_END)
window_begin() {
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$1/containers-before.txt" 2>&1
  as_user systemctl --user is-system-running >"$1/prestart-state.txt" 2>&1
  as_user systemctl --user list-units --state=failed --plain --no-legend --all >"$1/prestart-failed.txt" 2>&1
  rm -f "$1/stop-sampler"
  sampler "$1/samples.jsonl" "$1/stop-sampler" &
  SAMPLER_PID=$!
}
window_end() {
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$1/containers-ready.txt" 2>&1
  markers >"$1/markers.txt" 2>&1
  sleep "$3"
  T_END=$(now_ms)
  touch "$1/stop-sampler"
  wait "$SAMPLER_PID"
  sleep 2 # let journald write the last lines
  sudo journalctl --since "@$(($2 / 1000 - 1))" --no-pager -o json "_UID=$CS_UID" \
    | python3 -I "$HERE/evaluate.py" journal >"$1/journal.jsonl"
  as_user podman ps -a --no-trunc --filter label=io.woowtech.app=n8n --format '{{.ID}} {{.Names}}' >"$1/containers.txt" 2>&1
  as_user systemctl --user is-system-running >"$1/final-state.txt" 2>&1
  as_user systemctl --user list-units --state=failed --plain --no-legend --all >"$1/final-failed.txt" 2>&1
}

restart_alone() { # restart_alone <unit>: restart one unit while the rest of the stack runs
  local unit=$1 dir t_start before after ready=yes
  dir=$CS_OUT/restarts/${unit%.service}
  mkdir -p "$dir"
  before=$(crash_journal_state)
  window_begin "$dir"
  t_start=$(now_ms)
  say "restart $unit alone (main crash journal before: $before)"
  as_user systemctl --user restart "$unit" >"$dir/restart.log" 2>&1
  wait_ready "$dir/ready.json" || ready=no
  after=$(crash_journal_state)
  say "restart $unit: ready=$ready, main crash journal after: $after; watching 20 s"
  window_end "$dir" "$t_start" 20
  python3 -I -c 'import json, sys; print(json.dumps({"unit": sys.argv[1], "dir": sys.argv[2], "t_start": int(sys.argv[3]), "t_end": int(sys.argv[4]), "ready": sys.argv[5] == "yes", "crash_journal_before": sys.argv[6], "crash_journal_after": sys.argv[7]}))' \
    "$unit" "${dir#"$CS_OUT"/}" "$t_start" "$T_END" "$ready" "$before" "$after" >>"$CS_OUT/restarts.jsonl"
  [[ $ready == yes ]]
}

main_crash() { # main_crash: the main process dies without a clean exit (podman kill -s KILL)
  local dir=$CS_OUT/main-crash t_start before after ready=yes old new w_old h_old
  mkdir -p "$dir"
  before=$(crash_journal_state)
  old=$(container_id n8n)
  w_old=$(container_id n8n-worker)
  h_old=$(container_id n8n-webhook)
  window_begin "$dir"
  t_start=$(now_ms)
  say "crash of the main process (crash journal before: $before)"
  as_user podman kill --signal KILL n8n >"$dir/kill.log" 2>&1
  # n8n.service restarts it after RestartSec=10: wait for the new container, then for the stack
  new=''
  for _ in $(seq 1 120); do
    new=$(container_id n8n)
    [[ -n $new && $new != "$old" ]] && break
    sleep 1
  done
  wait_ready "$dir/ready.json" || ready=no
  after=$(crash_journal_state)
  say "crash of the main process: ready=$ready, crash journal after: $after; watching 20 s"
  window_end "$dir" "$t_start" 20
  python3 -I -c 'import json, sys; a = sys.argv; print(json.dumps({"dir": a[1], "t_start": int(a[2]), "t_end": int(a[3]), "ready": a[4] == "yes", "crash_journal_before": a[5], "crash_journal_after": a[6], "main_restarted": bool(a[8]) and a[7] != a[8], "worker_restarted": a[9] != a[10], "webhook_restarted": a[11] != a[12]}))' \
    "${dir#"$CS_OUT"/}" "$t_start" "$T_END" "$ready" "$before" "$after" "$old" "$new" \
    "$w_old" "$(container_id n8n-worker)" "$h_old" "$(container_id n8n-webhook)" >"$CS_OUT/main-crash.json"
  [[ $ready == yes ]]
}

# after_cycles <label>: the restarts and the crash, then the package's own smoke test
after_cycles() {
  step "restart-worker" restart_alone n8n-worker.service
  step "restart-webhook" restart_alone n8n-webhook.service
  step "main-crash" main_crash
  step "smoke-$1" as_user "$UHOME/pkg-$1/tests/smoke.sh" --timeout 300
}

dev_reload_readers() { # every place in the pinned n8n image that reads N8N_DEV_RELOAD
  local script
  script=$(
    cat <<'EOF'
const fs = require('fs'), path = require('path');
const roots = ['/usr/local/lib/node_modules/n8n', '/usr/lib/node_modules/n8n'].filter((r) => fs.existsSync(r));
console.log('searched: ' + roots.join(' '));
let files = 0;
const walk = (d) => {
  let entries;
  try { entries = fs.readdirSync(d, { withFileTypes: true }); } catch { return; }
  for (const e of entries) {
    const p = path.join(d, e.name);
    if (e.isDirectory()) walk(p);
    else if (e.isFile() && /\.[cm]?js$/.test(e.name)) {
      files++;
      let text;
      try { text = fs.readFileSync(p, 'utf8'); } catch { continue; }
      if (!text.includes('N8N_DEV_RELOAD')) continue;
      text.split('\n').forEach((line, i) => {
        if (line.includes('N8N_DEV_RELOAD')) console.log(p + ':' + (i + 1) + ': ' + line.trim().slice(0, 240));
      });
    }
  }
};
roots.forEach(walk);
console.log('scanned ' + files + ' files');
if (!roots.length || !files) process.exit(1);
EOF
  )
  as_user podman run --rm --network none --entrypoint node docker.io/n8nio/n8n:2.43.6 -e "$script"
}

image_tools() { # the programs the health checks call exist in the pinned images
  local entry ref id tag rc=0 out want c
  for entry in "${IMAGES[@]}"; do
    read -r ref id tag <<<"$entry"
    # shellcheck disable=SC2016 # the container's shell expands $c
    out=$(as_user podman run --rm --network none --entrypoint /bin/sh "$tag" -c \
      'for c in sh timeout sleep touch test wget pg_isready node; do printf "%s=%s " "$c" "$(command -v "$c" || echo missing)"; done')
    echo "$tag: $out"
    case $tag in
      *postgres*) want='sh timeout sleep touch test pg_isready' ;;
      *valkey*) want='sh timeout sleep touch test' ;;
      *runners*) want='sh timeout sleep touch test wget' ;;
      *) want='node' ;;
    esac
    for c in $want; do
      if grep -q "$c=missing" <<<"$out"; then echo "  MISSING in $tag: $c"; rc=1; fi
    done
  done
  return "$rc"
}

markers() { # which containers have passed a health check since they started (the units' marker)
  local c
  for c in "${CONTAINERS[@]}"; do
    # podman cp needs no program inside the container
    if as_user podman cp "$c:/tmp/.woow-health-passed" - >/dev/null 2>&1; then echo "$c yes"; else echo "$c no"; fi
  done
}

record_units() { # the generated units of the stack, as systemd runs them (no secret values)
  local u
  for u in "${UNITS[@]}"; do as_user systemctl --user cat "$u"; done
}

# ---- run ---------------------------------------------------------------------------------------
case $variant in
  before)
    step stage-main stage "$BASE_SHA" main || exit 1
    step seed-images seed_images "$BASE_SHA" || exit 1
    install_at main || failed=1
    if ((!failed)); then
      step units-main record_units
      cycles main
      after_cycles main
    fi
    ;;
  upgrade)
    step stage-main stage "$BASE_SHA" main || exit 1
    step stage-fix stage "$HEAD_SHA" fix || exit 1
    step seed-images seed_images "$BASE_SHA" || exit 1
    step seed-images-fix seed_images "$HEAD_SHA" || exit 1
    install_at main || failed=1
    if ((!failed)) && step upgrade-fix as_user "$UHOME/pkg-fix/scripts/upgrade.sh" --yes; then
      step units-fix record_units
      cycles fix
      after_cycles fix
    fi
    ;;
  fresh)
    step stage-fix stage "$HEAD_SHA" fix || exit 1
    step seed-images seed_images "$HEAD_SHA" || exit 1
    step dev-reload-readers dev_reload_readers
    step image-tools image_tools
    install_at fix || failed=1
    if ((!failed)); then
      step units-fix record_units
      cycles fix
      after_cycles fix
    fi
    ;;
esac
python3 -I -c 'import json, sys; print(json.dumps({"variant": sys.argv[1], "head": sys.argv[2], "main_head": sys.argv[3], "base": sys.argv[4], "cycles": int(sys.argv[5]), "observe_seconds": int(sys.argv[6])}, indent=1))' \
  "$variant" "$HEAD_SHA" "$MAIN_HEAD" "$BASE_SHA" "$CYCLES" "$OBSERVE" >"$CS_OUT/run.json"
say "run finished; evaluate.py judges the steps and the cold starts"
# Only a failed set-up (stage, images, first install) stops here with a failure; everything else is
# judged by evaluate.py from steps.jsonl and the cycle records.
exit "$failed"
