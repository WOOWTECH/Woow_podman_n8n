#!/usr/bin/env bash
# tests/cold-start/podman-behaviour.sh: how podman 4.9.3 and systemd treat health checks that run
# before a container's service is ready. These are the facts behind the units' health checks.
#
# CI ONLY: a throwaway GitHub-hosted runner prepared by prepare-runner.sh. Never run it on a
# real machine.
#
#   tests/cold-start/podman-behaviour.sh                (results: CS_OUT, default $RUNNER_TEMP/cs-out)
#
# Each experiment starts one small container (the locked Valkey image, used as a plain busybox
# shell) whose "service" is ready when /tmp/ready exists, then records once a second the state of
# podman's transient health-check units, the user manager state and the health status.
#   A  failing checks inside --health-start-period
#   B  a --health-startup-cmd that fails until the service is ready
#   C  the units' pattern: the first check waits until the service answers
#   D  after C's first pass, the service breaks: the check must fail at once and turn unhealthy
#   E  a check that passes but takes longer than --health-timeout
# The job fails only when C or D does not behave as the units need (C: nothing fails; D: the
# failure is seen and the container turns unhealthy); A, B and E are recorded as found.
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

as_user() {
  sudo -u "$CS_USER" -H env XDG_RUNTIME_DIR="/run/user/$CS_UID" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$CS_UID/bus" \
    bash -c 'cd "$HOME" && exec "$@"' bash "$@"
}
now_ms() { date +%s%3N; }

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
  watch "$name" "$cid" "$secs" "$OUT/$letter.jsonl"
  echo "$t0" >"$OUT/$letter.t0"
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

# C: the units' pattern. The first check waits up to 30 s until the service is ready (after 10 s);
# after the first pass the marker makes every check a single probe.
experiment C 25 --health-cmd "timeout 30 sh -c 'until test -e /tmp/ready; do test -e /tmp/.woow-health-passed && exit 1; sleep 1; done; touch /tmp/.woow-health-passed 2>/dev/null; exit 0'" \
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

python3 -I - "$OUT" "$podman_version" <<'EOF'
import json, re, sys
from pathlib import Path
out, version = Path(sys.argv[1]), sys.argv[2]
failed_re = re.compile(r"^[0-9a-f]{64}(-startup)?\.service: Failed with result")

def load(name):
    p = out / name
    return [json.loads(l) for l in p.read_text().splitlines() if l.strip()] if p.exists() else []

summary = {'podman': version}
for x in 'ABCDE':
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
summary['units_pattern_ok'] = (not c['transient_unit_failures'] and 'degraded' not in c['manager_states'] and 'healthy' in c['health_seen']
                               and bool(d['transient_unit_failures']) and 'unhealthy' in d['health_seen'])
(out / 'summary.json').write_text(json.dumps(summary, indent=1) + '\n')
print(json.dumps(summary, indent=1))
sys.exit(0 if summary['units_pattern_ok'] else 1)
EOF
