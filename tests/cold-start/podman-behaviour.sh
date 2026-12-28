#!/usr/bin/env bash
# tests/cold-start/podman-behaviour.sh: how podman 4.9.3 and systemd treat health checks that run
# before a container's service is ready. These are the facts behind the units' health checks.
#
# CI ONLY: a throwaway GitHub-hosted runner prepared by prepare-runner.sh. Never run it on a
# real machine.
#
#   tests/cold-start/podman-behaviour.sh                (results: CS_OUT, default $RUNNER_TEMP/cs-out)
#
# Experiments A-E, G and I start one small container (the locked Valkey image, used as a plain
# busybox shell) whose "service" is ready when /tmp/ready exists, then record once a second the
# state of podman's transient health-check units, the user manager state and the health status.
#   A  failing checks inside --health-start-period
#   B  a --health-startup-cmd that fails until the service is ready
#   C  the units' pattern (the HealthCmd of quadlet/queue/n8n-valkey.container, with a shorter
#      wait and a file as the probe): the first check waits until the service answers
#   D  after C's first pass, the service breaks: the check must fail at once and turn unhealthy
#   E  a check that passes but takes longer than --health-timeout
#   F  two Quadlet units of the test user whose container takes 8 s to stop after SIGTERM, like
#      the task runners after their broker went away: F1 without, F2 with the ExecStop= line of
#      the units that stops the health-check timer first (copied from n8n-runners.container)
#   G  the units' pattern when the service needs longer than the first wait: one failed check at
#      the end of the wait, then single quick probes until the service answers
#   H  the test user's whole user manager stopped as a reboot stops it (stop_user_manager in
#      lib.sh, the cold starts' own stop): H0 with no container, H1 with a plain Quadlet container
#      that needs 1 s to exit after SIGTERM, H2 the same with a health check and the units'
#      ExecStop= timer line, H3 the same line without --job-mode=ignore-dependencies (as first
#      written), H4 a container that does not end on SIGTERM (as the worker without DNS) with the
#      timer line and the worker's early stop for a stopping user manager (copied from
#      n8n-worker.container). Does the manager exit in order after its units stopped, or are they
#      cut off (the container left for the next start to remove)?
#   I  the units' pattern when another check writes the passed marker while a check waits (a start
#      gate passing at the same time): a check decides once, when it starts, whether it waits, so
#      the waiting check goes on until its own probe passes instead of failing
#   J  the Valkey unit itself (its image, entrypoint, Exec=, start-valkey.sh, secret and HealthCmd)
#      while valkey-server takes connections but does not answer (stopped with SIGSTOP): J1 a
#      check, J0 the probe of the first form (a pipeline under the check's timeout only), J2 a
#      check once it answers again; which timeout the image has, and which valkey-cli is left
#   K  the units' first wait when it ends while its probe hangs: K1 this form (its wait loop lets
#      the running probe finish: trap "exit 1" TERM), K0 the same without the trap
#   L  the locked PostgreSQL image: a process that PostgreSQL (PID 1) adopts and that exits 2, as a
#      pg_isready left behind by K0's form would
# The job fails when C, D, F2, G, H2, H4, I, J or K does not behave as the units need (C: nothing
# fails; D: the failure is seen and the container turns unhealthy; F2: no failed check while it
# stops; G: only the first check waits, the later ones are quick, the container turns healthy;
# H2: the manager exits in order and the container gets its SIGTERM and exits cleanly; H4: the
# early stop runs, the container is stopped and removed and the manager exits in order before the
# limit; I: neither the waiting timer check nor the waiting manual check fails; J: J1 fails within
# 8 s and leaves no valkey-cli, J2 passes; K: K1 fails after the hanging probe's own limit and
# leaves no probe); A, B, E, F1, H0, H1, H3, J0, K0 and L are recorded as found.
# shellcheck disable=SC2024 # the logs belong to the runner user; sudo only runs the command
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CS_OUT=${CS_OUT:-${RUNNER_TEMP:?}/cs-out}
: "${CS_USER:?run prepare-runner.sh first}" "${CS_UID:?run prepare-runner.sh first}"
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] \
  || { echo 'refusing: this script only runs on a GitHub-hosted runner' >&2; exit 1; }
OUT=$CS_OUT/podman-behaviour
mkdir -p "$OUT"
REF=docker.io/valkey/valkey@sha256:ac81eb0a7b37e054000af8fdd5e6c3eb17249caa71eba79c003a145e518415e5
ID=650ff8153447d257696648bc63a77522cf6e760145be45ce65a408a918229915

# shellcheck source=tests/cold-start/lib.sh
. "$HERE/lib.sh"

got=''
for attempt in 1 2 3 4; do
  got=$(as_user podman pull -q "$REF" | tail -n1) && [[ -n $got ]] && break
  sleep $((15 * attempt))
done
[[ ${got#sha256:} == "$ID" ]] || { echo "the test image is not the locked $ID (got '$got')" >&2; exit 1; }
podman_version=$(as_user podman --version)
echo "test image ${ID:0:12}; $podman_version"

# watch <name> <cid> <seconds> <file>: one JSON line a second
watch() {
  local name=$1 cid=$2 secs=$3 file=$4 t0 t svc startup st health
  t0=$(now_ms)
  for _ in $(seq 1 "$secs"); do
    t=$(now_ms)
    svc=$(as_user systemctl --user show -p ActiveState -p Result "$cid.service" 2>/dev/null | paste -sd' ' -)
    startup=$(as_user systemctl --user show -p ActiveState -p Result "$cid-startup.service" 2>/dev/null | paste -sd' ' -)
    st=$(as_user systemctl --user is-system-running 2>/dev/null)
    health=$(as_user podman inspect --format '{{.State.Health.Status}} {{.State.Health.FailingStreak}}' "$name" 2>/dev/null)
    printf '{"s": %s, "check_unit": "%s", "startup_unit": "%s", "manager": "%s", "health": "%s"}\n' \
      "$(((t - t0) / 1000))" "$svc" "$startup" "${st:-unavailable}" "$health" >>"$file"
    sleep 1
  done
}

# experiment <letter> <seconds> <podman run options...> -- <container shell script>
experiment() {
  local letter=$1 secs=$2 name cid t0 opts=() script
  shift 2
  while (($#)) && [[ $1 != -- ]]; do opts+=("$1"); shift; done
  shift
  script=$1
  name=hc-$letter
  # start from a clean user manager: no failed unit left by an earlier experiment
  as_user systemctl --user reset-failed
  as_user systemctl --user is-system-running >"$OUT/$letter.manager-before" 2>&1
  t0=$(now_ms)
  cid=$(as_user podman run -d --name "$name" "${opts[@]}" --entrypoint /bin/sh "$ID" -c "$script") || { echo "experiment $letter: podman run failed"; return 1; }
  echo "$cid" >"$OUT/$letter.cid"
  if [[ $letter == A ]]; then # what a manual run reports inside the start period
    sleep 2
    as_user podman healthcheck run "$name" >"$OUT/A-manual-run.txt" 2>&1
    echo "rc=$?" >>"$OUT/A-manual-run.txt"
  fi
  if [[ $letter == I ]]; then # a manual check starts while the first check waits; 2 s later a marker appears
    sleep 2
    manual_check "$name" "$OUT/I-manual-run.txt" &
    I_MANUAL_PID=$!
    sleep 2
    as_user podman exec "$name" touch /tmp/.woow-health-passed
    now_ms >"$OUT/I.t_marker"
  fi
  watch "$name" "$cid" "$secs" "$OUT/$letter.jsonl"
  echo "$t0" >"$OUT/$letter.t0"
}

manual_check() { # manual_check <name> <file>: one podman healthcheck run, its exit status and duration
  local t rc
  t=$(now_ms)
  as_user podman healthcheck run "$1" >"$2" 2>&1
  rc=$?
  echo "rc=$rc ms=$(($(now_ms) - t))" >>"$2"
}

journal_of() { # journal_of <letter>: the user journal lines about the experiment's container
  local cid t0
  cid=$(<"$OUT/$1.cid")
  t0=$(<"$OUT/$1.t0")
  sudo journalctl --since "@$((t0 / 1000 - 1))" --no-pager -o json "_UID=$CS_UID" \
    | python3 -I "$HERE/evaluate.py" journal | grep -F "${cid:0:12}" >"$OUT/$1-journal.jsonl" || true
}

# A: start period only. The service is ready after 12 s.
experiment A 25 --health-cmd 'test -e /tmp/ready' --health-interval 5s --health-retries 3 --health-start-period 60s \
  -- 'sleep 12; touch /tmp/ready; exec sleep 600'
journal_of A
as_user podman rm -f -t 0 hc-A >/dev/null

# B: a startup check that fails until the service is ready (after 10 s), regular check "true".
experiment B 25 --health-cmd true --health-interval 5s --health-startup-cmd 'test -e /tmp/ready' --health-startup-interval 3s \
  -- 'sleep 10; touch /tmp/ready; exec sleep 600'
journal_of B
as_user podman rm -f -t 0 hc-B >/dev/null

# units_hc <wait s>: the HealthCmd of the Valkey unit with another wait and "test -e /tmp/ready" as
# its probe (the experiments run that very code, not a copy of it)
UNIT_HC=$(sed -n 's/^HealthCmd=//p' "$HERE/../../quadlet/queue/n8n-valkey.container")
units_hc() {
  local hc=${UNIT_HC/; else timeout 60 sh -c /; else timeout $1 sh -c }
  hc=${hc//timeout 5 \/bin\/sh \/usr\/local\/bin\/start-valkey.sh health/timeout 5 test -e /tmp/ready}
  [[ $hc == "if test -e /tmp/.woow-health-passed || test -e /tmp/.woow-health-waited; then timeout 5 test -e /tmp/ready || false; else "* \
    && $hc == *"; else timeout $1 sh -c 'trap \"exit 1\" TERM; until timeout 5 test -e /tmp/ready; do sleep 1; done' "* && $hc != *start-valkey* ]] \
    || { echo "cannot adapt the Valkey unit's HealthCmd: $UNIT_HC" >&2; return 1; }
  printf '%s' "$hc"
}
HC_C=$(units_hc 30) || exit 1
HC_G=$(units_hc 6) || exit 1
printf '%s\n' "$HC_C" >"$OUT/C.health-cmd"
printf '%s\n' "$HC_G" >"$OUT/G.health-cmd"

# C: the units' pattern. The first check waits up to 30 s until the service is ready (after 10 s);
# after the first pass the marker makes every check a single probe.
experiment C 25 --health-cmd "$HC_C" \
  --health-interval 5s --health-timeout 40s --health-retries 3 --health-start-period 10s \
  -- 'sleep 10; touch /tmp/ready; exec sleep 600'
journal_of C
# D: the same container's service breaks after its first pass.
d0=$(now_ms)
as_user podman exec hc-C rm -f /tmp/ready
echo "$d0" >"$OUT/D.t0"
cp "$OUT/C.cid" "$OUT/D.cid"
watch hc-C "$(<"$OUT/C.cid")" 25 "$OUT/D.jsonl"
journal_of D
as_user podman rm -f -t 0 hc-C >/dev/null

# E: a check that passes after 3 s with a 1 s timeout.
experiment E 12 --health-cmd 'sleep 3' --health-interval 5s --health-timeout 1s --health-retries 3 \
  -- 'exec sleep 600'
journal_of E
as_user podman rm -f -t 0 hc-E >/dev/null

# G: the service is ready after 15 s, the first check waits only 6 s. Podman keeps the last five
# results: save them after the second check and at the end.
experiment G 12 --health-cmd "$HC_G" --health-interval 4s --health-timeout 70s --health-retries 3 --health-start-period 60s \
  -- 'sleep 15; touch /tmp/ready; exec sleep 600'
as_user podman inspect --format '{{json .State.Health.Log}}' hc-G >"$OUT/G.log-1.json" 2>&1
watch hc-G "$(<"$OUT/G.cid")" 14 "$OUT/G.jsonl"
as_user podman inspect --format '{{json .State.Health.Log}}' hc-G >"$OUT/G.log-2.json" 2>&1
for m in passed waited; do
  if as_user podman exec hc-G test -e "/tmp/.woow-health-$m"; then echo "$m yes"; else echo "$m no"; fi
done >"$OUT/G.markers" 2>&1
journal_of G
as_user podman rm -f -t 0 hc-G >/dev/null

# I: the service is ready after 9 s; the first check (podman runs it when the container starts)
# waits up to 30 s. A manual check starts at 2 s and the passed marker appears at 4 s, as when
# another check passes meanwhile: both waiting checks must go on and pass once the service is
# ready (a check looks for the markers only when it starts). No later timer run (60 s interval).
I_MANUAL_PID=''
experiment I 16 --health-cmd "$HC_C" --health-interval 60s --health-timeout 40s --health-retries 3 --health-start-period 30s \
  -- 'sleep 9; touch /tmp/ready; exec sleep 600'
if [[ -n $I_MANUAL_PID ]]; then wait "$I_MANUAL_PID"; fi
journal_of I
as_user podman rm -f -t 0 hc-I >/dev/null

# J: the Valkey unit itself (the locked image with its own entrypoint, the unit's Exec=, the real
# config/start-valkey.sh mounted as the unit mounts it, the password as a mounted secret, the
# unit's HealthCmd) while Valkey takes connections but does not answer (valkey-server stopped with
# SIGSTOP). J1: a check after the first pass (podman healthcheck run: a single probe); J0: the
# probe of the first form (valkey-cli piped into grep, bounded only by the check's timeout 5 around
# the script; its output goes to /dev/null, because podman exec waits for every process that holds
# its output, and a valkey-cli left behind waits for the stopped server), recorded; J2: a check once
# valkey-server runs again. Afterwards the valkey-cli processes still in the container (pid,
# parent, state). J.facts: which timeout the image has and what runs as PID 1.
J_HC=$(sed -n 's/^HealthCmd=//p' "$HERE/../../quadlet/queue/n8n-valkey.container")
# shellcheck disable=SC2016 # the container's shell expands these
J_LIST='for d in /proc/[0-9]*; do
  c=$(tr "\000" " " <"$d/cmdline" 2>/dev/null)
  case $c in valkey-cli*) ;; *) continue ;; esac
  echo "pid=${d#/proc/} ppid=$(sed -n "s/^PPid:[[:space:]]*//p" "$d/status") state=$(sed -n "s/^State:[[:space:]]*//p" "$d/status") cmd=$c"
done'
jpw=$(openssl rand -hex 24)
echo "::add-mask::$jpw"
printf '%s' "$jpw" | as_user podman secret create hc-j-valkey-password - >/dev/null
as_user tee hc-j-start-valkey.sh <"$HERE/../../config/start-valkey.sh" >/dev/null
jhome=$(getent passwd "$CS_USER" | cut -d: -f6)
if as_user podman run -d --name hc-J --secret hc-j-valkey-password,type=mount,target=n8n-valkey-password \
  -v "$jhome/hc-j-start-valkey.sh:/usr/local/bin/start-valkey.sh:ro" \
  --health-cmd "$J_HC" --health-interval 600s --health-timeout 70s --health-retries 5 --health-start-period 60s \
  "$ID" /bin/sh /usr/local/bin/start-valkey.sh start >"$OUT/J.cid" 2>"$OUT/J-run.err"; then
  for _ in $(seq 1 60); do
    [[ $(as_user podman inspect --format '{{.State.Health.Status}}' hc-J 2>/dev/null) == healthy ]] && break
    sleep 1
  done
  # shellcheck disable=SC2016 # the container's shell expands these
  {
    echo "health before: $(as_user podman inspect --format '{{.State.Health.Status}}' hc-J 2>&1)"
    echo "image entrypoint: $(as_user podman image inspect --format '{{json .Config.Entrypoint}}' "$ID" 2>&1)"
    as_user podman exec hc-J /bin/sh -c 'p=$(command -v timeout); echo "timeout: $p -> $(readlink -f "$p")"; echo "timeout without arguments: $(timeout 2>&1 | head -n 1)"; echo "PID 1: $(cat /proc/1/comm)"'
  } >"$OUT/J.facts" 2>&1
  # shellcheck disable=SC2016 # the container's shell expands these
  vpid=$(as_user podman exec hc-J /bin/sh -c 'for d in /proc/[0-9]*; do [ "$(cat "$d/comm" 2>/dev/null)" = valkey-server ] && echo "${d#/proc/}"; done' | head -n 1)
  echo "valkey-server pid in the container: ${vpid:-none}" >>"$OUT/J.facts"
  j_signal() { # j_signal STOP|CONT: valkey-server (PID 1 only from outside the container)
    if [[ $vpid == 1 ]]; then as_user podman kill -s "$1" hc-J >/dev/null; else as_user podman exec hc-J kill "-$1" "$vpid"; fi
  }
  j_signal STOP
  manual_check hc-J "$OUT/J1-run.txt"
  sleep 2
  as_user podman exec hc-J /bin/sh -c "$J_LIST" >"$OUT/J1-left.txt" 2>&1
  as_user podman exec -i hc-J /bin/sh -c 'cat >/tmp/j0-health.sh' <<'J0'
password=$(cat /run/secrets/n8n-valkey-password)
REDISCLI_AUTH=$password valkey-cli -h 127.0.0.1 ping | grep -qx PONG
J0
  jt=$(now_ms)
  as_user podman exec hc-J /bin/sh -c 'timeout 5 /bin/sh /tmp/j0-health.sh </dev/null >/dev/null 2>&1' >"$OUT/J0-run.txt" 2>&1
  jrc=$?
  echo "rc=$jrc ms=$(($(now_ms) - jt))" >>"$OUT/J0-run.txt"
  sleep 2
  as_user podman exec hc-J /bin/sh -c "$J_LIST" >"$OUT/J0-left.txt" 2>&1
  j_signal CONT
  sleep 1
  manual_check hc-J "$OUT/J2-run.txt"
  sleep 1
  as_user podman exec hc-J /bin/sh -c "$J_LIST" >"$OUT/J2-left.txt" 2>&1
fi
as_user podman rm -f -t 0 -v hc-J >/dev/null 2>&1
as_user podman secret rm hc-j-valkey-password >/dev/null 2>&1
as_user rm -f hc-j-start-valkey.sh
# the password never reaches the results (it is not printed; this is the safety net)
grep -rlF -- "$jpw" "$OUT" | xargs -r sed -i "s/$jpw/[masked]/g"

# K: the units' first wait when it ends while its probe hangs: the Valkey unit's HealthCmd with a
# 3 s wait and "sleep 37" as the probe (under the unit's own "timeout 5"), run in a container with
# /bin/sh -c as podman runs a check, its output to /dev/null (podman exec would wait for a process
# left behind that holds its output). K1: this repository's form (the wait loop starts with
# trap "exit 1" TERM); K0: the same without that trap (the form up to commit 872b738), recorded.
# Afterwards the probes still in the container (pid, parent, state): PID 1 here is "sleep 600",
# which reaps nothing, so a probe left behind stays visible.
HC_K1=$(units_hc 3) || exit 1
HC_K1=${HC_K1//test -e \/tmp\/ready/sleep 37}
HC_K0=${HC_K1/trap \"exit 1\" TERM; /}
[[ $HC_K0 != "$HC_K1" ]] || { echo 'cannot make the K0 form' >&2; exit 1; }
printf '%s\n' "$HC_K1" >"$OUT/K1.health-cmd"
printf '%s\n' "$HC_K0" >"$OUT/K0.health-cmd"
# shellcheck disable=SC2016 # the container's shell expands these
K_LIST='for d in /proc/[0-9]*; do
  c=$(tr "\000" " " <"$d/cmdline" 2>/dev/null)
  case $c in "sleep 37"*) ;; *) continue ;; esac
  echo "pid=${d#/proc/} ppid=$(sed -n "s/^PPid:[[:space:]]*//p" "$d/status") state=$(sed -n "s/^State:[[:space:]]*//p" "$d/status") cmd=$c"
done'
as_user podman run -d --name hc-K --entrypoint /bin/sh "$ID" -c 'exec sleep 600' >"$OUT/K.cid"
for k in K1 K0; do
  if [[ $k == K1 ]]; then hc=$HC_K1; else hc=$HC_K0; fi
  as_user podman exec hc-K rm -f /tmp/.woow-health-passed /tmp/.woow-health-waited
  kt=$(now_ms)
  as_user podman exec hc-K /bin/sh -c "{ $hc; } </dev/null >/dev/null 2>&1" >"$OUT/$k-run.txt" 2>&1
  krc=$?
  echo "rc=$krc ms=$(($(now_ms) - kt))" >>"$OUT/$k-run.txt"
  sleep 0.5
  as_user podman exec hc-K /bin/sh -c "$K_LIST" >"$OUT/$k-left.txt" 2>&1
  for m in passed waited; do
    if as_user podman exec hc-K test -e "/tmp/.woow-health-$m"; then echo "$m yes"; else echo "$m no"; fi
  done >"$OUT/$k.markers" 2>&1
  sleep 6 # a probe left behind ends at its own 5 s limit before the next run
done
as_user podman rm -f -t 0 hc-K >/dev/null 2>&1

# L: why a probe left behind matters in PostgreSQL. The locked PostgreSQL image (PostgreSQL is
# PID 1 there); once it answers over TCP, a process that PostgreSQL adopts, as K0's probe is
# adopted by PID 1, and that exits 2 as pg_isready does when the server does not answer.
# Recorded: what the server logs after it.
PG_REF=docker.io/library/postgres@sha256:ac838714b7d794185a866e5a6b479b954e7d8a070568aa0acac6fe07c3070bf5
PG_ID=4278d7b1e3deb3193ddc803158f6532963f059fc25a2eefaee4b5a9e71741873
got=''
for attempt in 1 2 3 4; do
  got=$(as_user podman pull -q "$PG_REF" | tail -n1) && [[ -n $got ]] && break
  sleep $((15 * attempt))
done
if [[ ${got#sha256:} == "$PG_ID" ]] && as_user podman run -d --name hc-L -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_USER=n8n -e POSTGRES_DB=n8n \
  "$PG_ID" >"$OUT/L.cid" 2>"$OUT/L-run.err"; then
  for _ in $(seq 1 90); do
    as_user podman exec hc-L pg_isready -q -h 127.0.0.1 -U n8n -d n8n && break
    sleep 1
  done
  sleep 2
  {
    echo "PID 1: $(as_user podman exec hc-L cat /proc/1/comm 2>&1)"
    echo "pg_isready before: $(as_user podman exec hc-L pg_isready -h 127.0.0.1 -U n8n -d n8n 2>&1)"
  } >"$OUT/L.facts"
  as_user podman logs hc-L >"$OUT/L-before.log" 2>&1
  as_user podman exec hc-L /bin/sh -c '(sleep 1; exit 2) >/dev/null 2>&1 & exit 0'
  sleep 6
  as_user podman logs hc-L >"$OUT/L.log" 2>&1
  echo "pg_isready after: $(as_user podman exec hc-L pg_isready -h 127.0.0.1 -U n8n -d n8n 2>&1)" >>"$OUT/L.facts"
else
  echo "the PostgreSQL test image is not the locked $PG_ID (got '$got') or did not start" >"$OUT/L.facts"
fi
as_user podman rm -f -t 0 -v hc-L >/dev/null 2>&1

# F: Quadlet units of the test user. The container answers SIGTERM only after 8 s (the task
# runners need about 4.5 s after their broker went away); checks every 2 s.
stop_line=$(grep -m1 '^ExecStop=-/bin/sh -c .id=' "$HERE/../../quadlet/optional/n8n-runners.container") \
  || { echo 'no health-check ExecStop= line in n8n-runners.container' >&2; exit 1; }
as_user podman tag "$ID" localhost/hc-test:1
as_user mkdir -p .config/containers/systemd
for n in 1 2; do
  {
    printf '[Unit]\nDescription=health-check stop experiment F%s\n\n[Container]\n' "$n"
    printf 'Image=localhost/hc-test:1\nContainerName=hc-f%s\n' "$n"
    printf 'PodmanArgs=--entrypoint=/bin/sh --stop-timeout=30\n'
    printf '%s\n' "Exec=-c 'trap \"sleep 8; exit 0\" TERM; while :; do sleep 1; done'"
    printf 'HealthCmd=true\nHealthInterval=2s\nHealthRetries=3\n\n[Service]\nTimeoutStopSec=60\n'
    if ((n == 2)); then printf '%s\n' "$stop_line"; fi
  } >"$OUT/hc-f$n.container"
  as_user tee ".config/containers/systemd/hc-f$n.container" <"$OUT/hc-f$n.container" >/dev/null
done
as_user systemctl --user reset-failed
as_user systemctl --user daemon-reload
f0=$(now_ms)
echo "$f0" >"$OUT/F.t0"
as_user systemctl --user start hc-f1.service hc-f2.service >"$OUT/F-start.log" 2>&1
sleep 7 # a few passed checks
as_user cat "/run/user/$CS_UID/hc-f1.cid" >"$OUT/F1.cid"
as_user cat "/run/user/$CS_UID/hc-f2.cid" >"$OUT/F2.cid"
fs=$(now_ms)
echo "$fs" >"$OUT/F.t_stop"
as_user systemctl --user stop hc-f1.service hc-f2.service >"$OUT/F-stop.log" 2>&1
echo "stop took $((($(now_ms) - fs) / 1000)) s" >>"$OUT/F-stop.log"
sleep 3
sudo journalctl --since "@$((f0 / 1000 - 1))" --no-pager -o json "_UID=$CS_UID" \
  | python3 -I "$HERE/evaluate.py" journal >"$OUT/F-journal.jsonl" || true
as_user rm -f .config/containers/systemd/hc-f1.container .config/containers/systemd/hc-f2.container
as_user systemctl --user daemon-reload

# H: the user manager stopped as a reboot does. The container logs "got-TERM" when SIGTERM arrives
# and "clean-exit" 1 s later (H4: it goes on running, as the worker whose stop needs DNS); a clean
# stop also removes it (Quadlet's ExecStop).
# H3: the units' line without its --job-mode=ignore-dependencies
plain_stop_line=${stop_line/ --job-mode=ignore-dependencies/}
[[ $plain_stop_line != "$stop_line" ]] || { echo 'the ExecStop= timer line has no --job-mode=ignore-dependencies' >&2; exit 1; }
# H4: the worker's early stop while the user manager stops
early_line=$(grep -m1 '^ExecStop=.*systemctl --user is-system-running' "$HERE/../../quadlet/queue/n8n-worker.container") \
  || { echo 'no early-stop ExecStop= line in n8n-worker.container' >&2; exit 1; }
h_unit() { # h_unit <n>: H1 plain; H2 health check + the units' ExecStop= timer line; H3 that line without --job-mode; H4 see above
  {
    printf '[Unit]\nDescription=user manager stop experiment H%s\n\n[Container]\n' "$1"
    printf 'Image=localhost/hc-test:1\nContainerName=hc-h%s\nLogDriver=journald\n' "$1"
    printf 'PodmanArgs=--entrypoint=/bin/sh --stop-timeout=30\n'
    if (($1 == 4)); then
      printf '%s\n' "Exec=-c 'trap \"echo got-TERM\" TERM; echo started; while :; do sleep 1; done'"
    else
      printf '%s\n' "Exec=-c 'trap \"echo got-TERM; sleep 1; echo clean-exit; exit 0\" TERM; echo started; while :; do sleep 1; done'"
    fi
    if (($1 >= 2)); then printf 'HealthCmd=true\nHealthInterval=2s\nHealthRetries=3\n'; fi
    printf '\n[Service]\nTimeoutStopSec=60\n'
    if (($1 == 2 || $1 == 4)); then printf '%s\n' "$stop_line"; fi
    if (($1 == 3)); then printf '%s\n' "$plain_stop_line"; fi
    if (($1 == 4)); then printf '%s\n' "$early_line"; fi
  } >"$OUT/hc-h$1.container"
  as_user tee ".config/containers/systemd/hc-h$1.container" <"$OUT/hc-h$1.container" >/dev/null
}
manager_up() { # wait until the test user's manager answers again
  local st=''
  for _ in $(seq 1 60); do
    st=$(as_user systemctl --user is-system-running 2>/dev/null || true)
    [[ $st == running || $st == degraded ]] && break
    sleep 1
  done
  echo "${st:-unavailable}"
}
for n in 0 1 2 3 4; do
  mkdir -p "$OUT/H$n"
  if ((n > 0)); then
    h_unit "$n"
    as_user systemctl --user daemon-reload
  fi
  as_user systemctl --user reset-failed
  h0=$(now_ms)
  if ((n > 0)); then
    as_user systemctl --user start "hc-h$n.service" >"$OUT/H$n/start.log" 2>&1
    sleep 7
  fi
  hs=$(now_ms)
  echo "$h0 $hs" >"$OUT/H$n/times"
  stop_user_manager "$hs" >"$OUT/H$n/stop.log" 2>&1
  sleep 3
  sudo journalctl --since "@$((h0 / 1000 - 1))" --no-pager -o json "_UID=$CS_UID" \
    | python3 -I "$HERE/evaluate.py" journal >"$OUT/H$n/journal.jsonl" || true
  system_side "$hs" "$OUT/H$n"
  sudo systemctl start "user@$CS_UID.service" >"$OUT/H$n/restart.log" 2>&1
  manager_up >"$OUT/H$n/manager-after"
  if ((n > 0)); then
    # still known to podman after the restart = not removed by the stop (cut off)
    as_user podman ps -a --filter "name=^hc-h$n\$" --format '{{.Names}} {{.Status}}' >"$OUT/H$n/left.txt" 2>&1
    as_user podman rm -f -t 0 "hc-h$n" >/dev/null 2>&1
    as_user rm -f ".config/containers/systemd/hc-h$n.container"
  fi
done
as_user systemctl --user daemon-reload

python3 -I - "$OUT" "$podman_version" <<'EOF'
import json, re, sys
from datetime import datetime
from pathlib import Path
out, version = Path(sys.argv[1]), sys.argv[2]
failed_re = re.compile(r"^[0-9a-f]{64}(-startup)?\.service: Failed with result")

def load(name):
    p = out / name
    return [json.loads(l) for l in p.read_text().splitlines() if l.strip()] if p.exists() else []

summary = {'podman': version}
for x in 'ABCDEGI':
    rows, journal = load(f'{x}.jsonl'), load(f'{x}-journal.jsonl')
    fails = [e['msg'][:12] + ('-startup' if '-startup.service' in e['msg'] else '') + f" at +{(e['t'] - int((out / f'{x}.t0').read_text())) / 1000:.1f}s"
             for e in journal if failed_re.match(e.get('msg', ''))]
    summary[x] = {
        'transient_unit_failures': fails,
        'manager_states': sorted({r['manager'] for r in rows}),
        'health_seen': sorted({r['health'].split(' ')[0] for r in rows if r['health']}),
        'max_failing_streak': max([int(r['health'].split(' ')[1]) for r in rows if len(r['health'].split(' ')) == 2] or [0]),
        'check_outputs': sorted({e['msg'] for e in journal if e.get('id') == 'podman' and e.get('msg') in ('unhealthy', 'starting', 'healthy')}),
        # podman inspect runs once a second while a check runs: a gap shows a blocked container lock
        'max_seconds_between_samples': max([b['s'] - a['s'] for a, b in zip(rows, rows[1:])] or [0]),
    }
manual = (out / 'A-manual-run.txt').read_text() if (out / 'A-manual-run.txt').exists() else ''
summary['A']['manual_run_inside_start_period'] = ' '.join(manual.split())
c, d = summary['C'], summary['D']
c_ok = not c['transient_unit_failures'] and 'degraded' not in c['manager_states'] and 'healthy' in c['health_seen']
d_ok = bool(d['transient_unit_failures']) and 'unhealthy' in d['health_seen']

# I: the manual check that was waiting when the marker appeared, and the first (timer) check
i = summary['I']
i_manual = ' '.join(((out / 'I-manual-run.txt').read_text() if (out / 'I-manual-run.txt').exists() else '').split())
mi = re.search(r'rc=(\d+) ms=(\d+)$', i_manual)
i_t = {n: int((out / f'I.{n}').read_text()) for n in ('t0', 't_marker') if (out / f'I.{n}').exists()}
i.update({'manual_check': i_manual, 'marker_written_at_s': round((i_t['t_marker'] - i_t['t0']) / 1000, 1) if len(i_t) == 2 else None})
i_ok = (bool(mi) and mi.group(1) == '0' and int(mi.group(2)) >= 4000 and not i['transient_unit_failures']
        and 'healthy' in i['health_seen'] and 'degraded' not in i['manager_states'])

# G: every check podman kept (two snapshots of its last five results), with its duration
def stamp(v):
    m = re.match(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)?', str(v))
    if not m:
        return None
    frac = (m.group(2) or '0')[:6].ljust(6, '0')
    return datetime.fromisoformat(f"{m.group(1)}.{frac}{'+00:00' if m.group(3) in (None, 'Z') else m.group(3)}").timestamp()

checks = {}
for name in ('G.log-1.json', 'G.log-2.json'):
    try:
        entries = json.loads((out / name).read_text() or 'null') or []
    except (OSError, ValueError):
        entries = []
    for e in entries:
        start, end = stamp(e.get('Start')), stamp(e.get('End'))
        if start is not None and end is not None:
            checks[e.get('Start')] = {'start': start, 'seconds': round(end - start, 1), 'exit': e.get('ExitCode')}
g_checks = sorted(checks.values(), key=lambda x: x['start'])
t_first = g_checks[0]['start'] if g_checks else 0
for x in g_checks:
    x['start'] = round(x['start'] - t_first, 1)
g_markers = dict(l.split()[:2] for l in ((out / 'G.markers').read_text() if (out / 'G.markers').exists() else '').splitlines() if len(l.split()) >= 2)
g = summary['G']
g.update({'checks': g_checks, 'markers': g_markers})
g_ok = (len(g_checks) >= 3 and g_checks[0]['exit'] == 1 and 5.0 <= g_checks[0]['seconds'] <= 9.0
        and all(x['seconds'] < 3.0 for x in g_checks[1:]) and any(x['exit'] == 0 for x in g_checks[1:])
        and 'healthy' in g['health_seen'] and g_markers.get('waited') == 'yes' and g_markers.get('passed') == 'yes')

# F: failed checks of each unit's container from the stop on
f_journal = load('F-journal.jsonl')
t_stop = int((out / 'F.t_stop').read_text()) if (out / 'F.t_stop').exists() else 0
f = {}
for n in ('F1', 'F2'):
    cid = (out / f'{n}.cid').read_text().strip() if (out / f'{n}.cid').exists() else ''
    lines = [e for e in f_journal if cid and e.get('msg', '').startswith(cid)]
    mine = [e for e in f_journal if cid and (cid in e.get('msg', '') or f'hc-{n.lower()}' in e.get('msg', ''))]
    f[n] = {
        'container': cid[:12],
        'checks_before_stop': sum(1 for e in mine if e['t'] < t_stop and 'health_status' in e['msg']),
        'failed_checks_while_stopping': [f"+{(e['t'] - t_stop) / 1000:.1f}s{e['msg'][64:140]}" for e in lines
                                         if e['t'] >= t_stop and failed_re.match(e['msg'])],
        'health_check_errors_while_stopping': [e['msg'][:200] for e in mine if e['t'] >= t_stop and 'health-check' in e['msg'] and 'rror' in e['msg']],
    }
f['stop_log'] = ' '.join(((out / 'F-stop.log').read_text() if (out / 'F-stop.log').exists() else '').split())
f['F1_reproduces_the_failure'] = bool(f['F1']['failed_checks_while_stopping'])
summary['F'] = f

# H: how each user-manager stop ended
h = {}
for n in ('0', '1', '2', '3', '4'):
    hd = out / f'H{n}'
    if not hd.exists():
        continue
    stop_log = (hd / 'stop.log').read_text() if (hd / 'stop.log').exists() else ''
    props = dict(l.split('=', 1) for l in stop_log.splitlines() if l.split('=', 1)[0] in ('Result', 'ExecMainCode', 'ExecMainStatus'))
    journal = load(f'H{n}/journal.jsonl')
    system = load(f'H{n}/system-journal.jsonl')
    left = (hd / 'left.txt').read_text().strip() if (hd / 'left.txt').exists() else ''
    lines = [e.get('msg', '') for e in journal]
    keep = re.compile(r'(?i)main process exited|failed with result|deactivated|killing process|dumped core|timed out|oom|killed process|segfault|consumed')
    h[f'H{n}'] = {
        'stop_log': ' | '.join(l for l in stop_log.splitlines() if l and not l.startswith('ExecMain') and not l.startswith('Result')),
        'manager_record': props,
        # an orderly exit: Result=success, status 0 (ExecMainCode 2 = killed, 3 = dumped)
        'manager_exited_in_order': props.get('Result') == 'success' and props.get('ExecMainCode') in ('0', '1')
                                   and props.get('ExecMainStatus') == '0',
        'container_got_term': any('got-TERM' in l for l in lines) if n != '0' else None,
        'container_clean_exit': any('clean-exit' in l for l in lines) if n != '0' else None,
        'container_left_for_the_next_start': left if n != '0' else None,
        'manager_reached_exit': any(l.startswith('Reached target exit.target') or l.startswith('Reached target Exit the Session') for l in lines),
        'early_stop_logged': [l.strip() for l in lines if l.startswith('the user manager is stopping:')],
        'unit_results': [l for l in lines if l.startswith(f'hc-h{n}.service: ') and ('Failed with result' in l or 'Main process exited' in l or 'Deactivated' in l)],
        'system_journal': [f"{e.get('id', '')}: {e.get('msg', '')[:240]}" for e in system if keep.search(e.get('msg', ''))][:12],
        'crash_reports': ((hd / 'crash-reports.txt').read_text().splitlines() if (hd / 'crash-reports.txt').exists() else [])[:12],
        'manager_after_restart': (hd / 'manager-after').read_text().strip() if (hd / 'manager-after').exists() else '',
    }
summary['H'] = h
f_ok = (bool(f['F2']['container']) and f['F2']['checks_before_stop'] > 0 and not f['F2']['failed_checks_while_stopping']
        and not f['F2']['health_check_errors_while_stopping'])
h2 = summary['H'].get('H2', {})
h2_ok = (bool(h2.get('manager_exited_in_order')) and bool(h2.get('container_got_term'))
         and bool(h2.get('container_clean_exit')) and h2.get('container_left_for_the_next_start') == '')
h4 = summary['H'].get('H4', {})
h4_ok = (bool(h4.get('manager_exited_in_order')) and bool(h4.get('container_got_term'))
         and h4.get('container_left_for_the_next_start') == '' and bool(h4.get('early_stop_logged')))

# J, K: a run's exit status and duration, and the processes left in the container afterwards
def run_of(name):
    t = (out / name).read_text() if (out / name).exists() else ''
    m = re.search(r'rc=(\d+) ms=(\d+)\s*$', t)
    return (int(m.group(1)), int(m.group(2))) if m else (None, None)


def procs(name):  # "pid=<n> ppid=<n> state=<X> (<word>) cmd=<command line>"
    rows = []
    for line in ((out / name).read_text() if (out / name).exists() else '').splitlines():
        m = re.match(r'pid=(\d+) ppid=(\d+) state=(\S)', line)
        if m:
            rows.append({'ppid': int(m.group(2)), 'state': m.group(3), 'line': ' '.join(line.split())[:160]})
    return rows


def text_of(name, n=12):
    return ((out / name).read_text(errors='replace') if (out / name).exists() else '').strip().splitlines()[:n]


j = {'facts': text_of('J.facts')}
for n in ('J1', 'J0', 'J2'):
    rc, ms = run_of(f'{n}-run.txt')
    left = procs(f'{n}-left.txt')
    j[n] = {'rc': rc, 'ms': ms, 'valkey_cli_left': [x['line'] for x in left if x['state'] != 'Z'],
            'zombies': sum(1 for x in left if x['state'] == 'Z')}
j['J0_leaves_a_valkey_cli'] = bool(j['J0']['valkey_cli_left'])
summary['J'] = j
j_ok = (j['J1']['rc'] not in (None, 0) and j['J1']['ms'] is not None and j['J1']['ms'] <= 8000
        and not j['J1']['valkey_cli_left'] and j['J2']['rc'] == 0)

k = {}
for n in ('K1', 'K0'):
    rc, ms = run_of(f'{n}-run.txt')
    left = procs(f'{n}-left.txt')
    k[n] = {'rc': rc, 'ms': ms, 'probes_left': [x['line'] for x in left if x['state'] != 'Z'],
            'adopted_by_pid_1': any(x['ppid'] == 1 for x in left),
            'markers': dict(l.split()[:2] for l in text_of(f'{n}.markers') if len(l.split()) >= 2)}
k['K0_leaves_a_probe'] = bool(k['K0']['probes_left'])
summary['K'] = k
k_ok = (k['K1']['rc'] == 1 and k['K1']['ms'] is not None and 2500 <= k['K1']['ms'] <= 7500
        and not k['K1']['probes_left'])

before = (out / 'L-before.log').read_text(errors='replace').splitlines() if (out / 'L-before.log').exists() else []
after = (out / 'L.log').read_text(errors='replace').splitlines() if (out / 'L.log').exists() else []
new = after[len(before):] if after[:len(before)] == before else after
pick = re.compile(r'exited with exit code|terminating any other active server processes|all server processes terminated|'
                  r'reinitializ|automatic recovery|ready to accept connections')
summary['L'] = {
    'facts': text_of('L.facts'),
    'server_log_after_the_orphan': [' '.join(l.split())[:200] for l in new if pick.search(l)][:10],
    'server_restarted_every_backend': any('terminating any other active server processes' in l for l in new),
}

summary['checks_ok'] = {'C': c_ok, 'D': d_ok, 'F2': f_ok, 'G': g_ok, 'H2': h2_ok, 'H4': h4_ok, 'I': i_ok, 'J': j_ok, 'K': k_ok}
summary['units_pattern_ok'] = all(summary['checks_ok'].values())
(out / 'summary.json').write_text(json.dumps(summary, indent=1) + '\n')
print(json.dumps(summary, indent=1))
sys.exit(0 if summary['units_pattern_ok'] else 1)
EOF
