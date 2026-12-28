#!/usr/bin/env python3
"""tests/cold-start/evaluate.py: judge the cold starts that tests/cold-start/run.sh recorded.

  evaluate.py journal < journalctl-json > compact.jsonl
      keep time, identifier, unit and message of each entry (messages cut to 600 characters)
  evaluate.py syslog < journalctl-json > compact.jsonl
      the same for the system side of a stop; kernel lines only when they are about OOM or a crash
  evaluate.py report <results dir> <before|upgrade|fresh>
      write results.json and results.md, print the tables; exit 1 when the variant fails
  evaluate.py scrub <results dir> <secrets file>
      replace every generated password and the runner's host name in the results by '***'
      and fail when one is still there afterwards

Requirements for each cold start of the variants that carry the change (upgrade, fresh):
  - no transient health-check unit ("<container id>.service") failed after the start, nor while
    the stack stopped (between the stop and the start)
  - the user manager never reported "degraded" and had no failed unit while the stack started
    and during the watch that follows, and it reports "running" at the end
  - every container became healthy and every unit active, and left its first-pass marker
  - no n8n process logged "Last session crashed"
  - the stop let the stack end cleanly: a stop of n8n.target removed every container before the
    start (a container still there was cut off: its processes were killed with the unit) and no
    n8n unit failed; a stop of the whole user manager (a reboot; Ubuntu gives it 5 s in all)
    removed PostgreSQL, Valkey, the main process, the worker and the webhook processor before
    the limit, and the only n8n units that may fail in it are the worker and the task runners,
    with exit-code, after their unit logged "the user manager is stopping: <unit> gets N s" (the
    units kill them on purpose then); the task runners, which hold no state, are reported
for n8n-worker.service and n8n-webhook.service, each restarted alone with the stack running:
  - the main process's crash.journal is there before and after the restart
  - no failed health-check unit, no "degraded", no "Last session crashed", healthy again, "running"
for a crash of the main process (podman kill -s KILL, so no clean exit):
  - the main process's next start logs "Last session crashed" exactly once, no other process
    logs it, the stack is healthy again and the user manager reports "running"
and for the whole job: every step passed (install, upgrade, the package's smoke test).
The "before" variant (the base commit) records the same data as evidence; it fails only when the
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
MAIN_EXITED = re.compile(r'^(n8n[-a-z]*)\.service: Main process exited, code=(\w+), status=(\S+)')
# the units' own line when the whole user manager stops (quadlet/queue/n8n-worker.container)
EARLY_STOP = re.compile(r'^the user manager is stopping: (n8n[-a-z]*) gets ([0-9]+) s$')
EARLY_STOP_UNITS = ('n8n-worker', 'n8n-runners', 'n8n-worker-runners')
# a stop of the whole user manager must still end these cleanly (state, the crash journal, the
# webhook processor's own clean exit); the task runners hold no state
CLEAN_IN_A_REBOOT = ('n8n-postgres', 'n8n-valkey', 'n8n', 'n8n-worker', 'n8n-webhook')
STOPPING = re.compile(r'^Stopping (n8n[-a-z]*)\.service\b')
EVENT = re.compile(r'\bcontainer (died|health_status) ([0-9a-f]{64})\b')
REMOVED = re.compile(r'\bcontainer remove ([0-9a-f]{64})\b')
KERNEL_KEEP = re.compile(r'(?i)oom|killed process|segfault|traps:|general protection|core dump|blocked for more than')
CRASHED = 'Last session crashed'
UNIT_NAME = re.compile(r'^\S+\.(service|timer|socket|target|scope|slice|mount|path)$')


def compact_journal(system=False):
    for raw in sys.stdin:
        try:
            entry = json.loads(raw)
        except ValueError:
            continue
        msg = entry.get('MESSAGE', '')
        if isinstance(msg, list):  # journald hands out non-UTF-8 messages as a byte array
            msg = bytes(b & 0xFF for b in msg if isinstance(b, int)).decode('utf-8', 'replace')
        if system and entry.get('_TRANSPORT') == 'kernel' and not KERNEL_KEEP.search(str(msg)):
            continue  # the runner's own kernel messages (devices, network) are not about the stop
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


def id_map(d):
    ids = {}
    for name in ('containers-before.txt', 'containers-ready.txt', 'containers.txt'):
        for line in read_text(d / name).splitlines():
            parts = line.split()
            if len(parts) == 2 and re.fullmatch(r'[0-9a-f]{64}', parts[0]):
                ids[parts[0]] = parts[1]
    return ids


def secs(t, t0):
    return round((t - t0) / 1000, 1)


def window_common(d, t_start, t_end, ids, ready_flag):
    """What every judged window has in common: health-check unit failures, n8n unit failures,
    "Last session crashed" lines, the user manager samples, readiness, markers, the final state."""
    journal = read_jsonl(d / 'journal.jsonl')
    hc_after, unit_failures, crashed = [], [], {}
    for e in journal:
        t, msg = e.get('t', 0), e.get('msg', '')
        if t < t_start:
            continue
        m = HC_FAILED.match(msg)
        if m:
            hc_after.append({'container': ids.get(m.group(1), 'unknown ' + m.group(1)[:12]),
                             'unit': m.group(1)[:12] + (m.group(2) or '') + '.service', 'result': m.group(3),
                             'seconds_after_start': secs(t, t_start)})
            continue
        m = UNIT_FAILED.match(msg)
        if m:
            unit_failures.append({'unit': m.group(1), 'result': m.group(2), 'seconds_after_start': secs(t, t_start)})
        if CRASHED in msg:
            crashed[e.get('id', '?')] = crashed.get(e.get('id', '?'), 0) + 1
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
        (carried if units and units <= prestart_failed else degraded).append(secs(s['t'], t_start))
    failed_seen = sorted({u for s in samples for u in s.get('failed', '').split() if u} - prestart_failed)
    ready_raw = {}
    try:
        ready_raw = json.loads(read_text(d / 'ready.json') or '{}')
    except ValueError:
        pass
    ready = {c: (secs(ready_raw[c], t_start) if isinstance(ready_raw.get(c), int) else None) for c in CONTAINERS}
    markers = dict(line.split()[:2] for line in read_text(d / 'markers.txt').splitlines() if len(line.split()) >= 2)
    prestart = read_text(d / 'prestart-state.txt')
    return {
        'ready': bool(ready_flag) and all(v is not None for v in ready.values()),
        'healthy_after_seconds': ready,
        'health_check_unit_failures': hc_after,
        'n8n_unit_failures': unit_failures,
        'manager_samples': len(samples), 'manager_states': states,
        'degraded_at_seconds': degraded[:20], 'degraded_samples': len(degraded),
        'failed_units_seen': failed_seen,
        'prestart_state': prestart.splitlines()[0] if prestart else '',
        'prestart_failed_units': sorted(prestart_failed), 'degraded_samples_from_prestart_failures': len(carried),
        'final_manager_state': read_text(d / 'final-state.txt'),
        'final_failed_units': [line.split()[0] for line in read_text(d / 'final-failed.txt').splitlines() if line.strip()],
        'last_session_crashed': crashed,
        'passed_check_marker': markers,
    }


def clean_window(r):
    return (r['ready'] and not r['health_check_unit_failures'] and not r['degraded_samples'] and not r['failed_units_seen']
            and r['final_manager_state'] == 'running' and not r['final_failed_units'] and r['manager_samples'] > 0)


def stop_analysis(d, rec, ids):
    """The stop phase of a cold start: health-check units that failed between the stop and the start,
    per container the time from its unit's "Stopping" to the container's death, plus the last
    timer-driven check (a health_status event of the "<id>.service" unit) before the stop; the n8n
    units that failed in the stop, how their main processes ended, and the units' early stops."""
    t_stop, t_start = rec['t_stop'], rec['t_start']
    before_stop = {}
    for line in read_text(d / 'containers-before.txt').splitlines():
        parts = line.split()
        if len(parts) == 2 and re.fullmatch(r'[0-9a-f]{64}', parts[0]):
            before_stop[parts[0]] = parts[1]
    removed = set()
    failures, windows = [], {c: {} for c in CONTAINERS}
    unit_failures, exits, early = [], {}, {}
    for e in read_jsonl(d / 'journal.jsonl'):
        t, msg, unit = e.get('t', 0), e.get('msg', ''), e.get('unit', '')
        if t >= t_start:
            break
        if t >= t_stop:
            m = UNIT_FAILED.match(msg)
            if m:
                unit_failures.append({'unit': m.group(1), 'result': m.group(2), 'seconds_after_stop': secs(t, t_stop)})
                continue
            m = MAIN_EXITED.match(msg)
            if m:
                exits[m.group(1)] = f'{m.group(2)}/{m.group(3)}'
                continue
            m = EARLY_STOP.match(msg.strip())
            if m:
                early[m.group(1)] = {'seconds': int(m.group(2)), 'at': secs(t, t_stop)}
                continue
        m = REMOVED.search(msg)
        if m and t >= t_stop:
            removed.add(m.group(1))
            continue
        m = HC_FAILED.match(msg)
        if m and t >= t_stop:
            failures.append({'container': ids.get(m.group(1), 'unknown ' + m.group(1)[:12]),
                             'unit': m.group(1)[:12] + (m.group(2) or '') + '.service', 'result': m.group(3),
                             'seconds_after_stop': secs(t, t_stop)})
            continue
        m = STOPPING.match(msg)
        if m and t >= t_stop and m.group(1) in windows:
            windows[m.group(1)].setdefault('stopping', secs(t, t_stop))
            continue
        m = EVENT.search(msg)
        if m and m.group(2) in ids:
            name = ids[m.group(2)]
            if m.group(1) == 'died' and t >= t_stop:
                windows[name].setdefault('died', secs(t, t_stop))
            elif m.group(1) == 'health_status' and t < t_stop and unit == m.group(2) + '.service':
                windows[name]['last_timer_check'] = secs(t, t_stop)
    for w in windows.values():
        if 'stopping' in w and 'died' in w:
            w['seconds'] = round(w['died'] - w['stopping'], 1)
    # A clean stop ends with podman removing every container (Quadlet's ExecStop/ExecStopPost).
    # A container still there at the start was cut off: its processes were killed with the unit.
    left = sorted({name for cid, name in before_stop.items() if cid not in removed})
    return {'failures': failures, 'windows': windows, 'left': left, 'unit_failures': unit_failures,
            'main_process_exits': exits, 'early_stops': early}


def manager_end(d):
    """How the test user's manager ended in a user-manager stop: its own record (stop.log) and what
    the system manager, the crash handlers and the kernel logged (system-journal.jsonl)."""
    props = {}
    for line in read_text(d / 'stop.log').splitlines():
        k, _, v = line.partition('=')
        if k in ('Result', 'ExecMainCode', 'ExecMainStatus') and v:
            props[k] = v
    keep = re.compile(r'(?i)main process exited|failed with result|deactivated|killing process|dumped core|'
                      r'timed out|oom|killed process|segfault|caught|assertion|consumed|stopped user|stopping user')
    lines = [f"{e.get('id', '')}: {e.get('msg', '')[:300]}" for e in read_jsonl(d / 'system-journal.jsonl')
             if keep.search(e.get('msg', ''))]
    return {'manager_record': props, 'system_journal': lines[:40],
            'crash_reports': read_text(d / 'crash-reports.txt').splitlines()[:40]}


def judge_cycle(out, rec, strict):
    d = out / rec['dir']
    ids = id_map(d)
    r = window_common(d, rec['t_start'], rec['t_end'], ids, rec.get('ready'))
    st = stop_analysis(d, rec, ids)
    left = st['left']
    # A stop of n8n.target must remove every container. A stop of the whole user manager (a reboot:
    # 5 s in all) must remove those that hold state or the crash journal; the units stop the worker
    # (1 s) and the task runners (at once) early then, and only those may fail, with exit-code.
    if rec['kind'] == 'target':
        must, may_fail = CONTAINERS, set()
    else:
        must, may_fail = CLEAN_IN_A_REBOOT, {u for u in EARLY_STOP_UNITS if u in st['early_stops']}
    cut_off = [c for c in left if c in must]
    bad_failures = [f for f in st['unit_failures']
                    if not (f['unit'].removesuffix('.service') in may_fail and f['result'] == 'exit-code')]
    result = {'cycle': f"{rec['label']}-{rec['n']}", 'kind': rec['kind'], **r,
              'crash_journal_after_stop': rec.get('crash_journal_after_stop'),
              'stop_clean': not left, 'containers_cut_off_by_the_stop': left,
              'cut_off_but_must_stop_cleanly': cut_off,
              'n8n_unit_failures_in_the_stop': st['unit_failures'], 'n8n_unit_failures_in_the_stop_not_allowed': bad_failures,
              'main_process_exits_in_the_stop': st['main_process_exits'], 'early_stops': st['early_stops'],
              'stop_phase_health_check_unit_failures': st['failures'], 'stop_windows': st['windows']}
    if rec['kind'] == 'user-manager':
        result['manager_end'] = manager_end(d)
    # the changed units mark a container's first passed check in its /tmp (the base has no marker)
    markers = r['passed_check_marker']
    markers_ok = not strict or (len(markers) == len(CONTAINERS) and all(v == 'yes' for v in markers.values()))
    stop_ok = not cut_off and not bad_failures and not st['failures']
    result['stop_ok'] = stop_ok
    result['pass'] = (clean_window(r) and not r['n8n_unit_failures'] and not r['last_session_crashed']
                      and markers_ok and (not strict or stop_ok))
    return result


def judge_restart(out, rec, strict):
    d = out / rec['dir']
    r = window_common(d, rec['t_start'], rec['t_end'], id_map(d), rec.get('ready'))
    result = {'unit': rec['unit'], **r, 'crash_journal_before': rec.get('crash_journal_before'),
              'crash_journal_after': rec.get('crash_journal_after')}
    kept = rec.get('crash_journal_before') == 'present' and rec.get('crash_journal_after') == 'present'
    result['main_crash_journal_kept'] = kept
    result['pass'] = clean_window(r) and not r['last_session_crashed'] and (not strict or kept)
    return result


def judge_crash(out, rec, strict):
    d = out / rec['dir']
    r = window_common(d, rec['t_start'], rec['t_end'], id_map(d), rec.get('ready'))
    result = {**r, **{k: rec.get(k) for k in ('crash_journal_before', 'crash_journal_after', 'main_restarted',
                                               'worker_restarted', 'webhook_restarted')}}
    crashed = r['last_session_crashed']
    result['main_reported_the_crash'] = crashed.get('n8n', 0) == 1 and sum(crashed.values()) == 1
    result['pass'] = (r['ready'] and bool(rec.get('main_restarted')) and r['final_manager_state'] == 'running'
                      and not r['final_failed_units'] and (not strict or result['main_reported_the_crash']))
    return result


def report(out, variant):
    strict = variant != 'before'
    run = {}
    try:
        run = json.loads(read_text(out / 'run.json') or '{}')
    except ValueError:
        pass
    steps = read_jsonl(out / 'steps.jsonl')
    cycles = [judge_cycle(out, rec, strict) for rec in read_jsonl(out / 'cycles.jsonl')]
    restarts = [judge_restart(out, rec, strict) for rec in read_jsonl(out / 'restarts.jsonl')]
    crash_rec = read_jsonl(out / 'main-crash.json')
    crash = judge_crash(out, crash_rec[0], strict) if crash_rec else None
    failed_steps = [s['step'] for s in steps if s.get('rc') != 0]
    expected = run.get('cycles', 5)
    res = {
        'variant': variant, 'strict': strict,
        'commits': {k: run.get(k) for k in ('head', 'base', 'main_head')},
        'steps': steps, 'failed_steps': failed_steps,
        'cycles_expected': expected, 'cycles_recorded': len(cycles), 'cycles': cycles,
        'restarts': restarts, 'main_crash': crash,
        'totals': {
            'health_check_unit_failures': sum(len(c['health_check_unit_failures']) for c in cycles),
            'degraded_samples': sum(c['degraded_samples'] for c in cycles),
            'last_session_crashed': sum(sum(c['last_session_crashed'].values()) for c in cycles),
            'last_session_crashed_after_a_user_manager_stop': sum(sum(c['last_session_crashed'].values()) for c in cycles if c['kind'] == 'user-manager'),
            'stops_that_cut_a_container_off': sum(1 for c in cycles if not c['stop_clean']),
            'stops_that_cut_off_a_container_that_must_stop_cleanly': sum(1 for c in cycles if c['cut_off_but_must_stop_cleanly']),
            'stop_phase_health_check_unit_failures': sum(len(c['stop_phase_health_check_unit_failures']) for c in cycles),
        },
    }
    if strict:
        res['pass'] = (bool(run) and not failed_steps and len(cycles) == expected and all(c['pass'] for c in cycles)
                       and len(restarts) == 2 and all(r['pass'] for r in restarts) and bool(crash) and crash['pass'])
    else:
        installed = any(s['step'].startswith('install-') and not s['step'].endswith('first-run') and s.get('rc') == 0 for s in steps)
        res['pass'] = bool(run) and installed and len(cycles) == expected
        res['defect_reproduced'] = (res['totals']['health_check_unit_failures'] > 0 or res['totals']['degraded_samples'] > 0
                                    or res['totals']['last_session_crashed'] > 0)
    (out / 'results.json').write_text(json.dumps(res, indent=1) + '\n')
    lines = [f"# Cold starts: {variant} ({'must pass' if strict else 'evidence'})", '',
             f"commit {str(res['commits'].get('head'))[:12]}, main {str(res['commits'].get('main_head'))[:12]}, "
             f"base {str(res['commits'].get('base'))[:12]}", '',
             '| step | rc | s |', '|---|---|---|']
    lines += [f"| {s['step']} | {s['rc']} | {s.get('seconds', '')} |" for s in steps]
    lines += ['', '| cold start | kind | the stop | stopped early | n8n units failed in the stop | all healthy (s) | failed health-check units | degraded samples | failed units seen | final state | Last session crashed | stop phase: failed checks | pass |',
              '|---|---|---|---|---|---|---|---|---|---|---|---|---|']
    for c in cycles:
        worst = max((v for v in c['healthy_after_seconds'].values() if v is not None), default=None)
        hc = ', '.join(f"{f['container']} +{f['seconds_after_start']}s" for f in c['health_check_unit_failures']) or '0'
        crashed = ', '.join(f'{k} x{v}' for k, v in c['last_session_crashed'].items()) or '0'
        stop = ', '.join(f"{f['container']} +{f['seconds_after_stop']}s" for f in c['stop_phase_health_check_unit_failures']) or '0'
        how = 'clean' if c['stop_clean'] else f"cut off: {' '.join(c['containers_cut_off_by_the_stop'])}"
        early = ', '.join(f"{k} {v['seconds']} s (+{v['at']}s)" for k, v in c['early_stops'].items()) or '-'
        exits = c['main_process_exits_in_the_stop']
        ufail = ', '.join(f"{f['unit'].removesuffix('.service')} {f['result']}"
                          + (f" ({exits[f['unit'].removesuffix('.service')]})" if f['unit'].removesuffix('.service') in exits else '')
                          + ('' if f not in c['n8n_unit_failures_in_the_stop_not_allowed'] else ' NOT ALLOWED')
                          for f in c['n8n_unit_failures_in_the_stop']) or '0'
        lines.append(f"| {c['cycle']} | {c['kind']} | {how} | {early} | {ufail} | {worst if c['ready'] else 'NOT READY'} | {hc} | {c['degraded_samples']} | "
                     f"{' '.join(c['failed_units_seen']) or '-'} | {c['final_manager_state'] or '?'} | {crashed} | {stop} | {'yes' if c['pass'] else 'NO'} |")
    ends = [c for c in cycles if c.get('manager_end')]
    if ends:
        lines += ['', 'User-manager stops: how the manager ended (its record; the system journal).', '']
        for c in ends:
            me = c['manager_end']
            rec = ', '.join(f'{k}={v}' for k, v in me['manager_record'].items()) or 'no record'
            sysj = ' / '.join(me['system_journal'][:6]) or 'nothing logged'
            lines.append(f"- {c['cycle']}: {rec}; {sysj}")
    lines += ['', 'Stop phases (seconds after the stop): Stopping -> container died; the last timer check before the stop.', '',
              '| cold start | ' + ' | '.join(CONTAINERS) + ' |', '|---|' + '---|' * len(CONTAINERS)]
    for c in cycles:
        cells = []
        for name in CONTAINERS:
            w = c['stop_windows'].get(name, {})
            cell = f"{w['stopping']}->{w['died']}" if 'seconds' in w else '-'
            if 'last_timer_check' in w:
                cell += f" (check {w['last_timer_check']})"
            cells.append(cell)
        lines.append(f"| {c['cycle']} | " + ' | '.join(cells) + ' |')
    lines += ['', '| restarted alone | main crash.journal before -> after | failed health-check units | degraded samples | Last session crashed | final state | pass |',
              '|---|---|---|---|---|---|---|']
    for r in restarts:
        hc = ', '.join(f"{f['container']} +{f['seconds_after_start']}s" for f in r['health_check_unit_failures']) or '0'
        crashed = ', '.join(f'{k} x{v}' for k, v in r['last_session_crashed'].items()) or '0'
        lines.append(f"| {r['unit']} | {r['crash_journal_before']} -> {r['crash_journal_after']} | {hc} | {r['degraded_samples']} | "
                     f"{crashed} | {r['final_manager_state'] or '?'} | {'yes' if r['pass'] else 'NO'} |")
    if crash:
        crashed = ', '.join(f'{k} x{v}' for k, v in crash['last_session_crashed'].items()) or 'none'
        lines += ['', f"Crash of the main process (podman kill -s KILL): main restarted {crash['main_restarted']}, worker restarted "
                      f"{crash['worker_restarted']}, webhook restarted {crash['webhook_restarted']}; 'Last session crashed': {crashed}; "
                      f"crash.journal {crash['crash_journal_before']} -> {crash['crash_journal_after']}; healthy again "
                      f"{crash['ready']}; final state {crash['final_manager_state'] or '?'}; pass {'yes' if crash['pass'] else 'NO'}."]
    lines += ['', f"Stop phases: {res['totals']['stop_phase_health_check_unit_failures']} failed health-check unit(s)"
                  + (' (must be 0).' if strict else ' (information only).'),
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
    if len(argv) >= 2 and argv[1] in ('journal', 'syslog'):
        compact_journal(system=argv[1] == 'syslog')
        return 0
    if len(argv) == 4 and argv[1] == 'report':
        return report(Path(argv[2]), argv[3])
    if len(argv) == 4 and argv[1] == 'scrub':
        return scrub(Path(argv[2]), argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
