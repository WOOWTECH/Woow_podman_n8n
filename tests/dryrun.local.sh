# shellcheck shell=bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2154,SC2034 # REPO, base, optional and failures belong to tests/dryrun.sh
# tests/dryrun.local.sh: n8n-specific checks, sourced at the end of tests/dryrun.sh.
#   1. n8nio/n8n and n8nio/runners carry the same version (an upstream requirement).
#   2. The toypark1234 fixture also renders with the optional runner sidecar, which is
#      what that host installs (N8N_RUNNERS_MODE=external).
#   3. Every container's first health check waits for readiness and decides once, when it starts,
#      whether it waits (no marker read inside the wait loop, directly or through a helper: only
#      the two known forms pass), every probe has its own short limit (Valkey's client inside its
#      script too), a shell wait leaves no probe behind when it is over, and HealthTimeout is
#      longer than the wait plus a probe.
#   4. N8N_DEV_RELOAD=true (no crash journal) is set for the worker and the webhook processor
#      only, never for the main process.
#   5. Every container unit stops its health-check timer before podman stops the container,
#      ignoring the ordering of a user-manager stop.
#   6. The worker and the webhook processor keep the main process's crash journal across their
#      own stop; the main process has no such lines.
#   7. While the whole user manager stops (a reboot: 5 s in all on Ubuntu), the worker gets 1 s
#      and the task runners none, so the main process, PostgreSQL and Valkey stop cleanly in time;
#      those and the webhook processor always stop gracefully.

v_n8n=$(sed -n 's#^Image=docker.io/n8nio/n8n:##p' "$REPO/quadlet/n8n.container")
v_run=$(sed -n 's#^Image=docker.io/n8nio/runners:##p' "$REPO/quadlet/optional/n8n-runners.container")
v_worker=$(sed -n 's#^Image=docker.io/n8nio/n8n:##p' "$REPO/quadlet/queue/n8n-worker.container")
v_webhook=$(sed -n 's#^Image=docker.io/n8nio/n8n:##p' "$REPO/quadlet/queue/n8n-webhook.container")
v_worker_run=$(sed -n 's#^Image=docker.io/n8nio/runners:##p' "$REPO/quadlet/queue/n8n-worker-runners.container")
if [[ -n $v_n8n && $v_n8n == "$v_run" && $v_n8n == "$v_worker" && $v_n8n == "$v_webhook" && $v_n8n == "$v_worker_run" ]]; then
  echo "ok   version lockstep: main, worker, webhook and both runners at $v_n8n"
else
  echo "FAIL version lockstep: main=$v_n8n worker=$v_worker webhook=$v_webhook runners=$v_run worker-runners=$v_worker_run"
  failures=$((failures + 1))
fi

run_variant fixture-toypark1234+optional "$REPO/tests/fixtures/toypark1234.env" "${base[@]}" "${optional[@]}"

# 3. Podman 4.9.3 runs the first health check the moment a container starts, and every failing
#    run, also inside HealthStartPeriod, fails the check's transient systemd unit (the user manager
#    reports "degraded" until the next run). So a container's first check waits for readiness; the
#    markers /tmp/.woow-health-passed (first pass) and /tmp/.woow-health-waited (the first wait
#    ended without a pass) make every later check a single probe. A check decides once, when it
#    starts, whether it waits: a marker that another check writes meanwhile must not end a wait
#    that is running, so no marker is looked at inside the wait loop, neither directly nor through
#    a helper (the race of the first form: "do test -e <marker> && exit 1", "if(q())process.exit(1)"
#    with q=()=>f.existsSync(...)). Only the two known forms below pass, with their probe and
#    numbers free. Every probe has its own limit ("then timeout N" and "until timeout N" of a shell
#    check, AbortSignal.timeout(<ms>) of a node check); the Valkey probe is a script, so the client
#    inside it (valkey-cli, no reply limit of its own) needs its own shorter "timeout N": the
#    images' busybox timeout signals only the program it starts. When a shell check's wait is over,
#    its loop lets the running probe finish (trap "exit 1" TERM) instead of leaving it behind as a
#    child of the container's PID 1 (PostgreSQL takes such a child's exit status 2 for a crashed
#    backend). Podman 4.9.3 counts a check that took longer than HealthTimeout as failed, so
#    HealthTimeout must be longer than the wait plus one probe.
hc_problems=''
hc_units=0
re_shell='^if test -e /tmp/[.]woow-health-passed [|][|] test -e /tmp/[.]woow-health-waited; then timeout ([0-9]+) ([^;]+) [|][|] false; else timeout ([0-9]+) sh -c .trap "exit 1" TERM; until timeout ([0-9]+) ([^;]+); do sleep 1; done. [|][|] [{] test -e /tmp/[.]woow-health-passed [|][|] touch /tmp/[.]woow-health-waited 2>/dev/null; false; [}]; fi && [{] touch /tmp/[.]woow-health-passed 2>/dev/null; true; [}]$'
re_node='^node -e "process[.]exitCode=1;const f=require[(].fs.[)],p=./tmp/[.]woow-health-passed.,w=./tmp/[.]woow-health-waited.,m=f[.]existsSync[(]p[)][|][|]f[.]existsSync[(]w[)],end=Date[.]now[(][)][+][(]m[?]0:([0-9]+)[)],ok=[(][)]=>fetch[(].(http://127[.]0[.]0[.]1:[0-9]+/[a-z/]+).,[{]signal:AbortSignal[.]timeout[(]([0-9]+)[)][}][)][.]then[(]r=>r[.]ok,[(][)]=>false[)];[(]async[(][)]=>[{]for[(];;[)][{]if[(]await ok[(][)][)][{]try[{]f[.]writeFileSync[(]p,..[)][}]catch[(]e[)][{][}]process[.]exit[(]0[)][}]if[(]m[)]process[.]exit[(]1[)];if[(]Date[.]now[(][)]>=end[)][{]try[{]f[.]writeFileSync[(]w,..[)][}]catch[(]e[)][{][}]process[.]exit[(]1[)][}]await new Promise[(]r=>setTimeout[(]r,1000[)][)][}][}][)][(][)]"$'
re_read='[.](exists|stat|lstat|access|readFile|open|opendir|readdir)(Sync)?[(]|[.]promises[.]'
re_fn='([A-Za-z_$][A-Za-z0-9_$]*)=(async *)?(function *[(]|([(][^)]*[)]|[A-Za-z_$][A-Za-z0-9_$]*) *=>)|function +([A-Za-z_$][A-Za-z0-9_$]*) *[(]'
re_seconds='^([0-9]+)s$'
valkey_cli_limit=$(sed -n '/^  health)/,/;;/{/^[[:space:]]*#/d;s/.*[^A-Za-z_]timeout \([0-9][0-9]*\) valkey-cli .*/\1/p;}' "$REPO/config/start-valkey.sh")
valkey_cli_limit=${valkey_cli_limit%%$'\n'*}
for f in "$REPO"/quadlet/*.container "$REPO"/quadlet/optional/*.container "$REPO"/quadlet/queue/*.container; do
  [[ -f $f ]] || continue
  hc_units=$((hc_units + 1))
  unit=${f#"$REPO"/}
  cmd=$(sed -n 's/^HealthCmd=//p' "$f")
  hc_timeout=$(sed -n 's/^HealthTimeout=//p' "$f")
  if [[ $cmd != *'/tmp/.woow-health-passed'* || $cmd != *'/tmp/.woow-health-waited'* ]]; then
    hc_problems+=" $unit: HealthCmd does not use both markers (first pass, first wait over);"
    continue
  fi
  if [[ $cmd == 'node -e '* ]]; then
    # the race, directly: a marker read inside the loop
    hc_loop=${cmd#*'for(;;)'}
    if [[ $cmd != *'for(;;)'* || $hc_loop =~ $re_read ]]; then
      hc_problems+=" $unit: its HealthCmd looks at the markers inside its loop, not once when it starts;"
      continue
    fi
    # the race through a helper: a function defined before the loop that reads a marker, called in the loop
    hc_rest=${cmd%%'for(;;)'*} hc_helper=''
    while [[ $hc_rest =~ $re_fn ]]; do
      hc_name=${BASH_REMATCH[1]:-${BASH_REMATCH[5]}}
      hc_rest=${hc_rest#*"${BASH_REMATCH[0]}"}
      hc_body=${hc_rest%%;*}
      re_call='(^|[^A-Za-z0-9_$.])'"$hc_name"'[(]'
      if [[ $hc_body =~ $re_read && $hc_loop =~ $re_call ]]; then hc_helper=$hc_name; fi
    done
    if [[ -n $hc_helper ]]; then
      hc_problems+=" $unit: its HealthCmd looks at the markers inside its loop through $hc_helper(), not once when it starts;"
      continue
    fi
    if ! [[ $cmd =~ $re_node ]]; then
      hc_problems+=" $unit: its node HealthCmd is not the known form that decides once whether it waits (see check 3);"
      continue
    fi
    hc_wait=$((BASH_REMATCH[1] / 1000))
    hc_probe=$(((BASH_REMATCH[3] + 999) / 1000))
  else
    # the race in a shell check: a marker test inside the wait loop (sh -c '...')
    hc_loop=${cmd#*" sh -c '"}
    hc_loop=${hc_loop%%"'"*}
    if [[ $cmd == *" sh -c '"* && $hc_loop == *woow-health* ]]; then
      hc_problems+=" $unit: its HealthCmd looks at the markers inside its wait loop, not once when it starts;"
      continue
    fi
    if [[ $cmd == *" sh -c '"* && $hc_loop != 'trap "exit 1" TERM; until '* ]]; then
      hc_problems+=" $unit: its wait loop leaves a running probe behind when the wait is over (no trap \"exit 1\" TERM first);"
      continue
    fi
    if ! [[ $cmd =~ $re_shell ]]; then
      hc_problems+=" $unit: its shell HealthCmd is not the known form that decides once whether it waits (see check 3);"
      continue
    fi
    hc_quick=${BASH_REMATCH[1]} hc_wait=${BASH_REMATCH[3]} hc_loop_limit=${BASH_REMATCH[4]}
    hc_quick_probe=${BASH_REMATCH[2]} hc_loop_probe=${BASH_REMATCH[5]}
    if [[ $hc_quick_probe != "$hc_loop_probe" || $hc_quick_probe == *"'"* || $hc_quick_probe == *woow-health* ]]; then
      hc_problems+=" $unit: its single probe and the probe of its wait loop differ or look at a marker;"
      continue
    fi
    hc_probe=$((hc_loop_limit > hc_quick ? hc_loop_limit : hc_quick))
    if [[ $hc_quick_probe == *start-valkey.sh\ health* ]] \
      && { [[ -z $valkey_cli_limit ]] || ((valkey_cli_limit >= hc_quick || valkey_cli_limit >= hc_loop_limit)); }; then
      hc_problems+=" $unit: config/start-valkey.sh health does not run valkey-cli under its own timeout shorter than the check's ${hc_quick} s;"
      continue
    fi
  fi
  if ((hc_probe > 10)); then
    hc_problems+=" $unit: a probe of its HealthCmd has no limit of its own of at most 10 s;"
    continue
  fi
  if ! [[ $hc_timeout =~ $re_seconds ]] || ((BASH_REMATCH[1] <= hc_wait + hc_probe)); then
    hc_problems+=" $unit: HealthTimeout=${hc_timeout:-unset} is not longer than the ${hc_wait}s wait plus a ${hc_probe}s probe;"
  fi
done
if [[ -z $hc_problems ]] && ((hc_units == 7)); then
  echo "ok   health checks of all $hc_units containers: decide once whether to wait, first wait, bounded probes (Valkey's client too), nothing left behind after a wait, within HealthTimeout"
else
  echo "FAIL health checks ($hc_units container units):${hc_problems:- expected 7 container units}"
  failures=$((failures + 1))
fi

# 4. N8N_DEV_RELOAD=true turns n8n's crash journal off. The worker and the webhook processor share
#    the main process's n8n user folder and always found its crash.journal ("Last session
#    crashed", 10 s pause); the main process keeps its journal, and there the variable would also
#    register the editor's /dev reload endpoints.
dev_reload_problems=''
for f in quadlet/queue/n8n-worker.container quadlet/queue/n8n-webhook.container; do
  grep -qx 'Environment=N8N_DEV_RELOAD=true' "$REPO/$f" || dev_reload_problems+=" $f lacks it;"
done
for f in quadlet/n8n.container quadlet/queue/n8n-main.fragment config/n8n.env.example; do
  if grep -v '^[[:space:]]*#' "$REPO/$f" | grep -q 'N8N_DEV_RELOAD'; then dev_reload_problems+=" $f sets it;"; fi
done
if [[ -z $dev_reload_problems ]]; then
  echo "ok   N8N_DEV_RELOAD=true only for the worker and the webhook processor"
else
  echo "FAIL N8N_DEV_RELOAD:$dev_reload_problems"
  failures=$((failures + 1))
fi

# 5. A check that starts while podman stops a container fails ("container ... is not running",
#    exit 125) and leaves a failed transient unit until podman removes the container. Each unit's
#    own ExecStop= (it runs before the one Quadlet adds) stops the timer and a running check, with
#    --job-mode=ignore-dependencies: in a stop of the whole user manager (a reboot) the timer's own
#    stop is ordered after every service, and waiting for it would hold the stop until the manager
#    is killed.
re_stop_timer='^ExecStop=-/bin/sh -c .id=[$][$][(]cat %t/%N[.]cid .*systemctl --user stop --job-mode=ignore-dependencies "[$][$]id[.]timer" "[$][$]id[.]service"'
stop_problems=''
stop_units=0
for f in "$REPO"/quadlet/*.container "$REPO"/quadlet/optional/*.container "$REPO"/quadlet/queue/*.container; do
  [[ -f $f ]] || continue
  stop_units=$((stop_units + 1))
  grep -Eq "$re_stop_timer" "$f" || stop_problems+=" ${f#"$REPO"/} lacks it;"
done
if [[ -z $stop_problems ]] && ((stop_units == 7)); then
  echo "ok   all $stop_units container units stop their health-check timer before the container stops"
else
  echo "FAIL health-check timer at stop ($stop_units container units):${stop_problems:- expected 7 container units}"
  failures=$((failures + 1))
fi

# 6. n8n's clean exit removes crash.journal even with N8N_DEV_RELOAD=true; in the worker and the
#    webhook processor that file is the main process's journal (shared n8n user folder). Their
#    ExecStop= notes whether it exists (or whether the other one, stopping at the same time, noted
#    it), their ExecStopPost= puts it back and removes the note last.
journal_problems=''
for c in n8n-worker n8n-webhook; do
  f=quadlet/queue/$c.container
  if [[ $c == n8n-worker ]]; then other=n8n-webhook; else other=n8n-worker; fi
  grep -Eq "^ExecStop=-/bin/sh -c .rm -f %t/%N[.]crash-journal; if timeout 10 podman exec $c sh -c \"test -e ~/[.]n8n/crash[.]journal\" [|][|] test -e %t/${other}[.]crash-journal; then touch %t/%N[.]crash-journal; fi; exit 0.$" "$REPO/$f" \
    || journal_problems+=" $f does not note the journal before its stop;"
  grep -Eq '^ExecStopPost=-/bin/sh -c .test -e %t/%N[.]crash-journal [|][|] exit 0; timeout 10 podman exec n8n sh -c "touch ~/[.]n8n/crash[.]journal".* rm -f %t/%N[.]crash-journal; exit 0.$' "$REPO/$f" \
    || journal_problems+=" $f does not put the journal back after its stop;"
done
for f in quadlet/n8n.container quadlet/queue/n8n-main.fragment; do
  if grep -q 'crash-journal' "$REPO/$f"; then journal_problems+=" $f must not handle the journal;"; fi
done
if [[ -z $journal_problems ]]; then
  echo "ok   the worker and the webhook processor keep the main process's crash journal across their stop"
else
  echo "FAIL main crash journal:$journal_problems"
  failures=$((failures + 1))
fi

# 7. Ubuntu's systemd gives a user manager 5 s in all to stop (a reboot; user@.service.d/
#    timeout.conf) and stops podman's DNS helper (aardvark-dns) at once. The worker's graceful stop
#    resolves n8n-valkey again and did not end in time, which held the main process, PostgreSQL and
#    Valkey (they stop after the worker) until all were killed. While the manager is stopping, the
#    worker gets 1 s and the task runners none (they stop after their broker and hold no state).
#    In the worker this comes after the crash-journal note (its clean exit removes the main
#    process's journal). The main process, PostgreSQL, Valkey and the webhook processor always stop
#    gracefully.
re_fast='^ExecStop=-/bin/sh -c .test "[$][$][(]timeout 2 systemctl --user is-system-running 2>/dev/null[)]" = stopping [|][|] exit 0; echo "the user manager is stopping: %N gets ([0-9]+) s"; timeout 10 podman stop --ignore --time ([0-9]+) --cidfile=%t/%N[.]cid >/dev/null 2>&1; exit 0.$'
fast_problems=''
for spec in quadlet/queue/n8n-worker.container:1 quadlet/optional/n8n-runners.container:0 quadlet/queue/n8n-worker-runners.container:0; do
  f=${spec%:*}
  want=${spec##*:}
  line=$(grep -E "$re_fast" "$REPO/$f" || true)
  if ! [[ $line =~ $re_fast ]] || [[ ${BASH_REMATCH[1]} != "$want" || ${BASH_REMATCH[2]} != "$want" ]]; then
    fast_problems+=" $f lacks the ${want} s stop while the user manager is stopping;"
  fi
done
note_at=$({ grep -n '^ExecStop=-/bin/sh -c .rm -f %t/%N[.]crash-journal' "$REPO/quadlet/queue/n8n-worker.container" || true; } | cut -d: -f1)
fast_at=$({ grep -nE "$re_fast" "$REPO/quadlet/queue/n8n-worker.container" || true; } | cut -d: -f1)
if [[ -z $note_at || -z $fast_at ]] || ((fast_at < note_at)); then
  fast_problems+=" quadlet/queue/n8n-worker.container: the early stop must come after the crash-journal note;"
fi
for f in quadlet/n8n.container quadlet/n8n-postgres.container quadlet/queue/n8n-valkey.container quadlet/queue/n8n-webhook.container quadlet/queue/n8n-main.fragment; do
  if grep -q 'is-system-running' "$REPO/$f"; then fast_problems+=" $f must always stop gracefully;"; fi
done
if [[ -z $fast_problems ]]; then
  echo "ok   a stop of the whole user manager gives the worker 1 s and the task runners none; the rest stops gracefully"
else
  echo "FAIL stop while the user manager stops:$fast_problems"
  failures=$((failures + 1))
fi

# Exercise the installer's conditional staging as well as Quadlet's generated units.
# The regular variants above never include the queue fragment or optional services.
# shellcheck source=../scripts/app.sh
. "$REPO/scripts/app.sh"
run_queue_variant() {
  local name=$1 webhook=$2 disable_main=$3
  local env=$WORK/$name/n8n.env out=$WORK/$name/out
  mkdir -p "$WORK/$name"
  cp -p "$REPO/config/n8n.env.example" "$env"
  if [[ $name == queue-true-disable-main-false ]]; then
    sed -i '/^WEBHOOK_PORT=/d' "$env" # older installations do not receive new defaults
  fi
  ql_env_set "$env" EXECUTIONS_MODE queue
  ql_env_set "$env" N8N_QUEUE_WEBHOOK_PROCESSOR "$webhook"
  ql_env_set "$env" N8N_QUEUE_DISABLE_MAIN_WEBHOOKS "$disable_main"
  if [[ $disable_main == true ]]; then ql_env_set "$env" WORKER_CONCURRENCY 7; fi
  ql_env_load "$env"
  app_validate_env
  app_render "$WORK/$name" "$env"
  ql_lint_policy "$out"
}
for setting in false:false true:false true:true; do
  webhook=${setting%%:*} disable_main=${setting#*:}
  name=queue-$webhook-disable-main-$disable_main
  variants=$((variants + 1))
  out=$WORK/$name/out
  if (run_queue_variant "$name" "$webhook" "$disable_main") \
    && grep -qx 'Environment=EXECUTIONS_MODE=queue' "$out/n8n.container" \
    && grep -qx 'Environment=N8N_DEFAULT_BINARY_DATA_MODE=database' "$out/n8n-worker.container" \
    && grep -qx 'Environment=N8N_RUNNERS_TASK_BROKER_URI=http://n8n-worker:5679' "$out/n8n-worker-runners.container" \
    && { [[ $disable_main == false ]] || grep -qx 'Exec=worker --concurrency=7' "$out/n8n-worker.container"; } \
    && [[ -f $out/n8n-valkey.container && -f $out/config/start-valkey.sh ]] \
    && { [[ $webhook == true && -f $out/n8n-webhook.container ]] || [[ $webhook == false && ! -f $out/n8n-webhook.container ]]; } \
    && { [[ $name != queue-true-disable-main-false ]] || grep -qx 'PublishPort=127.0.0.1:15679:5678' "$out/n8n-webhook.container"; } \
    && { [[ $disable_main == true ]] && grep -qx 'Environment=N8N_DISABLE_PRODUCTION_MAIN_PROCESS=true' "$out/n8n.container" || [[ $disable_main == false ]]; }; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    failures=$((failures + 1))
  fi
done
"$REPO/tests/config-snapshot.sh"
"$REPO/tests/resource-recovery.sh"
