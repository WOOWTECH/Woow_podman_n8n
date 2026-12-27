#!/usr/bin/env python3
"""tests/cold-start/evaluate.py: judge the cold starts that tests/cold-start/run.sh recorded.

  evaluate.py journal < journalctl-json > compact.jsonl
      keep time, identifier, unit and message of each entry (messages cut to 600 characters)
  evaluate.py report <results dir> <before|upgrade|fresh>
      write results.json and results.md, print the table; exit 1 when the variant fails
  evaluate.py scrub <results dir> <secrets file>
      replace every generated password and the runner's host name in the results by '***'
      and fail when one is still there afterwards

Requirements for each cold start of the variants that carry the change (upgrade, fresh):
  - no transient health-check unit ("<container id>.service") failed after the start
  - the user manager never reported "degraded" and had no failed unit while the stack started
    and during the watch that follows, and it reports "running" at the end
  - every container became healthy and every unit active
  - no n8n process logged "Last session crashed"
and for the whole job: every step passed (install, upgrade, the package's smoke test).
The "before" variant (the main commit) records the same data as evidence; it fails only when the
evidence could not be collected (set-up or install failed, no cold start recorded).
"""
import json
import re
import socket
import sys
from pathlib import Path

CONTAINERS = ['n8n-postgres', 'n8n-valkey', 'n8n', 'n8n-runners', 'n8n-worker-runners', 'n8n-worker', 'n8n-webhook']
HC_FAILED = re.compile(r"^([0-9a-f]{64})(-startup)?\.service: Failed with result '([^']+)'")
UNIT_FAILED = re.compile(r"^(n8n[-a-z]*\.(?:service|target)): Failed with result '([^']+)'")
CRASHED = 'Last session crashed'
UNIT_NAME = re.compile(r'^\S+\.(service|timer|socket|target|scope|slice|mount|path)$')


def compact_journal():
    for raw in sys.stdin:
        try:
            entry = json.loads(raw)
        except ValueError:
            continue
        msg = entry.get('MESSAGE', '')
        if isinstance(msg, list):  # journald hands out non-UTF-8 messages as a byte array
            msg = bytes(b & 0xFF for b in msg if isinstance(b, int)).decode('utf-8', 'replace')
        unit = entry.get('USER_UNIT') or entry.get('_SYSTEMD_USER_UNIT') or entry.get('UNIT') or ''
        print(json.dumps({
            't': int(entry.get('__REALTIME_TIMESTAMP', '0')) // 1000,
            'id': entry.get('SYSLOG_IDENTIFIER', ''),
            'unit': unit,
            'msg': str(msg)[:600],
        }))


def read_jsonl(path):
    out = []
    if path.exists():
        for line in path.read_text(errors='replace').splitlines():
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
    return out


def read_text(path):
    return path.read_text(errors='replace').strip() if path.exists() else ''


def id_map(cycle_dir, earlier_dir):
    ids = {}
    for d in (earlier_dir, cycle_dir):
        if d is None:
            continue
        for line in read_text(d / 'containers.txt').splitlines():
            parts = line.split()
            if len(parts) == 2 and re.fullmatch(r'[0-9a-f]{64}', parts[0]):
                ids[parts[0]] = parts[1]
    return ids


def judge_cycle(out, rec, earlier, strict):
    d = out / rec['dir']
    ids = id_map(d, out / earlier['dir'] if earlier else None)
    journal = read_jsonl(d / 'journal.jsonl')
    t_stop, t_start, t_end = rec['t_stop'], rec['t_start'], rec['t_end']
    hc_start, hc_stop, unit_failures, crashed, check_output = [], [], [], {}, {'unhealthy': 0, 'starting': 0}
    for e in journal:
        t, msg = e.get('t', 0), e.get('msg', '')
        m = HC_FAILED.match(msg)
        if m:
            item = {'container': ids.get(m.group(1), 'unknown ' + m.group(1)[:12]),
                    'unit': m.group(1)[:12] + (m.group(2) or '') + '.service', 'result': m.group(3),
                    'seconds_after_start': round((t - t_start) / 1000, 1)}
            (hc_start if t >= t_start else hc_stop).append(item)
            continue
        m = UNIT_FAILED.match(msg)
        if m and t >= t_start:
            unit_failures.append({'unit': m.group(1), 'result': m.group(2), 'seconds_after_start': round((t - t_start) / 1000, 1)})
        if CRASHED in msg and t >= t_start:
            crashed[e.get('id', '?')] = crashed.get(e.get('id', '?'), 0) + 1
        if e.get('id') == 'podman' and msg.strip() in check_output and t >= t_start:
            check_output[msg.strip()] += 1
    samples = [s for s in read_jsonl(d / 'samples.jsonl') if t_start <= s.get('t', 0) <= t_end]
    states = {}
    for s in samples:
        states[s.get('state', '?')] = states.get(s.get('state', '?'), 0) + 1
    # Units already failed before the start (left by the stop) are reported apart; a degraded
    # sample counts against the start unless every failed unit in it was failed before the start.
    prestart_failed = {line.split()[0] for line in read_text(d / 'prestart-failed.txt').splitlines()
                       if line.split() and UNIT_NAME.match(line.split()[0])}
    degraded, carried = [], []
    for s in samples:
        if s.get('state') != 'degraded':
            continue
        units = set(s.get('failed', '').split())
        (carried if units and units <= prestart_failed else degraded).append(round((s['t'] - t_start) / 1000, 1))
    failed_seen = sorted({u for s in samples for u in s.get('failed', '').split() if u} - prestart_failed)
    ready_raw = {}
    try:
        ready_raw = json.loads(read_text(d / 'ready.json') or '{}')
    except ValueError:
        pass
    ready = {c: (round((ready_raw[c] - t_start) / 1000, 1) if isinstance(ready_raw.get(c), int) else None) for c in CONTAINERS}
    markers = dict(line.split()[:2] for line in read_text(d / 'markers.txt').splitlines() if len(line.split()) >= 2)
    final_state = read_text(d / 'final-state.txt')
    final_failed = [line.split()[0] for line in read_text(d / 'final-failed.txt').splitlines() if line.strip()]
    result = {
        'cycle': f"{rec['label']}-{rec['n']}", 'kind': rec['kind'],
        'ready': bool(rec.get('ready')) and all(v is not None for v in ready.values()),
        'healthy_after_seconds': ready,
        'health_check_unit_failures': hc_start,
        'n8n_unit_failures': unit_failures,
        'failing_check_outputs': check_output,
        'manager_samples': len(samples), 'manager_states': states,
        'degraded_at_seconds': degraded[:20], 'degraded_samples': len(degraded),
        'failed_units_seen': failed_seen,
        'prestart_state': read_text(d / 'prestart-state.txt').splitlines()[0] if read_text(d / 'prestart-state.txt') else '',
        'prestart_failed_units': sorted(prestart_failed), 'degraded_samples_from_prestart_failures': len(carried),
        'final_manager_state': final_state, 'final_failed_units': final_failed,
        'last_session_crashed': crashed,
        'crash_journal_after_stop': rec.get('crash_journal_after_stop'),
        'passed_check_marker': markers,
        'stop_phase_health_check_unit_failures': hc_stop,
    }
    # the changed units mark a container's first passed check in its /tmp (main has no marker)
    markers_ok = not strict or (len(markers) == len(CONTAINERS) and all(v == 'yes' for v in markers.values()))
    result['pass'] = (result['ready'] and not hc_start and not unit_failures and not degraded
                      and not failed_seen and final_state == 'running' and not final_failed and not crashed
                      and len(samples) > 0 and markers_ok)
    return result


def report(out, variant):
    strict = variant != 'before'
    run = {}
    try:
        run = json.loads(read_text(out / 'run.json') or '{}')
    except ValueError:
        pass
    steps = read_jsonl(out / 'steps.jsonl')
    records = read_jsonl(out / 'cycles.jsonl')
    cycles = []
    for i, rec in enumerate(records):
        cycles.append(judge_cycle(out, rec, records[i - 1] if i else None, strict))
    failed_steps = [s['step'] for s in steps if s.get('rc') != 0]
    expected = run.get('cycles', 5)
    res = {
        'variant': variant, 'strict': strict,
        'commits': {k: run.get(k) for k in ('head', 'base', 'main_head')},
        'steps': steps, 'failed_steps': failed_steps,
        'cycles_expected': expected, 'cycles_recorded': len(cycles), 'cycles': cycles,
        'totals': {
            'health_check_unit_failures': sum(len(c['health_check_unit_failures']) for c in cycles),
            'degraded_samples': sum(c['degraded_samples'] for c in cycles),
            'last_session_crashed': sum(sum(c['last_session_crashed'].values()) for c in cycles),
            'stop_phase_health_check_unit_failures': sum(len(c['stop_phase_health_check_unit_failures']) for c in cycles),
        },
    }
    if strict:
        res['pass'] = bool(run) and not failed_steps and len(cycles) == expected and all(c['pass'] for c in cycles)
    else:
        installed = any(s['step'].startswith('install-') and not s['step'].endswith('first-run') and s.get('rc') == 0 for s in steps)
        res['pass'] = bool(run) and installed and len(cycles) == expected
        res['defect_reproduced'] = (res['totals']['health_check_unit_failures'] > 0 or res['totals']['degraded_samples'] > 0
                                    or res['totals']['last_session_crashed'] > 0)
    (out / 'results.json').write_text(json.dumps(res, indent=1) + '\n')
    lines = [f"# Cold starts: {variant} ({'must pass' if strict else 'evidence'})", '',
             f"commit {str(res['commits'].get('head'))[:12]}, main {str(res['commits'].get('main_head'))[:12]}, "
             f"merge base {str(res['commits'].get('base'))[:12]}", '',
             '| step | rc | s |', '|---|---|---|']
    lines += [f"| {s['step']} | {s['rc']} | {s.get('seconds', '')} |" for s in steps]
    lines += ['', '| cold start | kind | all healthy (s) | failed health-check units | degraded samples | failed units seen | final state | Last session crashed | pass |',
              '|---|---|---|---|---|---|---|---|---|']
    for c in cycles:
        worst = max((v for v in c['healthy_after_seconds'].values() if v is not None), default=None)
        hc = ', '.join(f"{f['container']} +{f['seconds_after_start']}s" for f in c['health_check_unit_failures']) or '0'
        crashed = ', '.join(f'{k} x{v}' for k, v in c['last_session_crashed'].items()) or '0'
        lines.append(f"| {c['cycle']} | {c['kind']} | {worst if c['ready'] else 'NOT READY'} | {hc} | {c['degraded_samples']} | "
                     f"{' '.join(c['failed_units_seen']) or '-'} | {c['final_manager_state'] or '?'} | {crashed} | {'yes' if c['pass'] else 'NO'} |")
    lines += ['', f"Stop phases: {res['totals']['stop_phase_health_check_unit_failures']} failed health-check unit(s) (information only).",
              f"Result: {'PASS' if res['pass'] else 'FAIL'}" + ('' if strict else f" (defect reproduced: {res['defect_reproduced']})")]
    (out / 'results.md').write_text('\n'.join(lines) + '\n')
    print('\n'.join(lines))
    return 0 if res['pass'] else 1


def scrub(out, secrets_file):
    values = [v.strip() for v in Path(secrets_file).read_text().splitlines() if len(v.strip()) >= 8] if Path(secrets_file).exists() else []
    host = socket.gethostname()
    if host and len(host) >= 4:
        values.append(host)
    changed = 0
    for path in out.rglob('*'):
        if not path.is_file():
            continue
        data = path.read_bytes()
        new = data
        for v in values:
            new = new.replace(v.encode(), b'***')
        if new != data:
            path.write_bytes(new)
            changed += 1
    left = [str(p) for p in out.rglob('*') if p.is_file() and any(v.encode() in p.read_bytes() for v in values)]
    print(f'scrubbed {changed} file(s); {len(values)} value(s) checked; left: {len(left)}')
    return 1 if left else 0


def main(argv):
    if len(argv) >= 2 and argv[1] == 'journal':
        compact_journal()
        return 0
    if len(argv) == 4 and argv[1] == 'report':
        return report(Path(argv[2]), argv[3])
    if len(argv) == 4 and argv[1] == 'scrub':
        return scrub(Path(argv[2]), argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
