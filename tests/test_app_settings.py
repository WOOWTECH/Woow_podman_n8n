"""The settings page contract (protocol v2) of this package: config/settings.json, the vendored engine
scripts/lib/woow_app_settings.py and its stub scripts/settings.py (canonical copies: WOOWTECH/Woow_cockpit
app-settings/).

get, apply, action and doc run through scripts/settings.py the way the Cockpit helper runs them (python3 -I, as the
app's owner, HOME set), against a throw-away copy of the package: the installer and the maintenance scripts there are
fakes that only record how they were called, and systemctl, systemd-run and podman are PATH shims. Nothing here
touches the real systemd or Podman, and no container is created.

    python3 -m unittest discover -s tests -p 'test_app_settings.py' -v
"""
import fnmatch
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
# The engine release this package vendors: Woow_cockpit app-settings/VERSIONS. Upgrading the engine = copy
# woow_app_settings.py and settings-stub.py again and change these lines together.
ENGINE_VERSION = '2.0.7'
ENGINE_SHA256 = 'df31a3bc955a40f305a5c323d9d5bb94cfd4d73641ae2f12ff4aeaa935d3b530'
STUB_SHA256 = '5c7bd0a37490c10aa7caccb4b031130f44470ad69c2fc964aa977aef7e020ee7'

MANIFEST = json.loads((REPO / 'config/settings.json').read_text(encoding='utf-8'))
_SPEC = importlib.util.spec_from_file_location('woow_app_settings_vendored', REPO / 'scripts/lib/woow_app_settings.py')
engine = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(engine)

# One fake for systemctl, systemd-run, podman and git (symlinked under each name). State: $SHIM_STATE (JSON); every
# call is appended to $SHIM_LOG. systemd-run runs the unit's command at once, as the transient unit would.
SHIM = r'''
import json, os, subprocess, sys
tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
with open(os.environ['SHIM_STATE'], encoding='utf-8') as handle:
    state = json.load(handle)

def record(**extra):
    with open(os.environ['SHIM_LOG'], 'a', encoding='utf-8') as handle:
        handle.write(json.dumps({'tool': tool, 'argv': args, **extra}) + '\n')

def save():
    with open(os.environ['SHIM_STATE'], 'w', encoding='utf-8') as handle:
        json.dump(state, handle)

if tool == 'systemctl':
    words = [word for word in args if word != '--user']
    record()
    if words[0] == 'is-active':
        sys.exit(0 if words[-1] in state.get('active', []) else 3)
    if words[0] == 'show':
        if '--property=LoadState' in words and '--property=ActiveState' in words:
            if state.get('show_exit'):
                sys.exit(state['show_exit'])
            unit = words[1]
            active = unit in state.get('active', [])
            print('LoadState=' + ('loaded' if active else 'not-found'))
            print('ActiveState=' + ('active' if active else 'inactive'))
            sys.exit(0)
        prop = next(word.split('=', 1)[1] for word in words if word.startswith('--property='))
        unit = words[-1]
        if prop == 'LoadState':
            print('loaded' if unit in state.get('loaded', []) else 'not-found')
        else:
            print('inactive' if unit in state.get('inactive', []) else 'active')
        sys.exit(0)
    sys.exit(0)
if tool == 'systemd-run':
    record()
    with open(os.environ['SHIM_RUN_OUT'], 'a', encoding='utf-8') as out:
        subprocess.run(args[args.index('--') + 1:], stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    sys.exit(0)
if tool == 'podman':
    secrets = state.setdefault('secrets', {})  # name -> labels
    if args[:2] == ['secret', 'create']:
        record(stdin=sys.stdin.read())
        # podman 4.9.3 (Ubuntu 24.04): --replace of a missing secret and a plain create of an existing one both fail
        if ('--replace' in args) != (args[-2] in secrets):
            print('Error: deleting secret : : no secret data with ID' if '--replace' in args
                  else f'Error: {args[-2]}: secret name in use', file=sys.stderr)
            sys.exit(125)
        secrets[args[-2]] = dict(args[i + 1].split('=', 1) for i, word in enumerate(args) if word == '--label')
        save()
        sys.exit(0)
    record()
    if args[:2] == ['secret', 'inspect']:
        if args[-1] not in secrets:
            print('Error: no secret with name or id: no such secret', file=sys.stderr)
            sys.exit(125)
        print(json.dumps([{'ID': 'f00d', 'Spec': {'Name': args[-1], 'Labels': secrets[args[-1]]}}]))
        sys.exit(0)
    sys.exit(0)
record()
if tool == 'git' and 'describe' in args:
    print('v0.0.0-1-gabcdef0')
    sys.exit(0)
sys.exit(1)
'''

FAKE_SCRIPT = '''#!/bin/bash
# A stand-in for {path}: records its arguments, working directory and WOOW_SETTINGS_CHANGES.
printf '%s|%s|%s\\n' "$*" "$PWD" "${{WOOW_SETTINGS_CHANGES-}}" >>"$HOME/fake-calls"
printf '{{"tool": "{path}", "argv": []}}\\n' >>"$SHIM_LOG"
exit 0
'''


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Package:
    """A copy of this package (stub, vendored engine, manifest, documents, version sources; fake scripts) and the
    owner's home after a first install (the env file made from the example, the quadlet-lib install manifest)."""

    def __init__(self, root, env_text=None):
        self.root = Path(root)
        self.pkg, self.home, self.bin = self.root / 'pkg', self.root / 'home', self.root / 'bin'
        keep = ['scripts/settings.py', 'scripts/lib/woow_app_settings.py', 'config/settings.json']
        keep += [MANIFEST['docs'][name] for name in ('guide', 'changelog') if name in MANIFEST.get('docs', {})]
        keep += [value for source in MANIFEST.get('version', []) for kind, value in source.items() if kind != 'git']
        for rel in keep:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / rel, self.pkg / rel)
        scripts = [MANIFEST['install']['argv'][0]] if 'install' in MANIFEST else []
        scripts += [action['argv'][0] for action in MANIFEST.get('actions', [])]
        for rel in scripts:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.pkg / rel).write_text(FAKE_SCRIPT.format(path=rel), encoding='utf-8')
            os.chmod(self.pkg / rel, 0o755)
        self.env_file = self.home / MANIFEST['env_file']
        self.env_file.parent.mkdir(parents=True, mode=0o700)
        self.env_file.write_text(ENV_EXAMPLE.read_text(encoding='utf-8') if env_text is None else env_text,
                                 encoding='utf-8')
        os.chmod(self.env_file, 0o600)
        quadlet = self.home / '.local/state/woow-quadlet' / MANIFEST.get('quadlet_app', MANIFEST['app'])
        quadlet.mkdir(parents=True)
        (quadlet / 'manifest').write_text('0000  /home/owner/.config/containers/systemd/x.container\n')
        self.state = self.home / '.local/state' / MANIFEST['app']
        self.bin.mkdir()
        shim = self.bin / 'shim.py'
        shim.write_text(f'#!{sys.executable} -I\n' + SHIM, encoding='utf-8')
        os.chmod(shim, 0o755)
        for tool in ('systemctl', 'systemd-run', 'podman', 'git'):
            os.symlink(shim, self.bin / tool)
        self.shim_state, self.shim_log = self.root / 'shim.json', self.root / 'shim.log'
        self.set_shim(loaded=list(MANIFEST.get('units', [])))
        self.env = {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin', 'LANG': 'C.UTF-8',
                    'SHIM_STATE': str(self.shim_state), 'SHIM_LOG': str(self.shim_log),
                    'SHIM_RUN_OUT': str(self.root / 'run.out')}

    def set_shim(self, **state):
        self.shim_state.write_text(json.dumps(state), encoding='utf-8')

    def calls(self, tool=None):
        if not self.shim_log.exists():
            return []
        entries = [json.loads(line) for line in self.shim_log.read_text(encoding='utf-8').splitlines()]
        return [entry for entry in entries if tool is None or entry['tool'] == tool]

    def restarts(self):
        return [c['argv'] for c in self.calls('systemctl') if {'restart', 'try-restart', 'start'} & set(c['argv'])]

    def script_calls(self):
        path = self.home / 'fake-calls'
        return path.read_text(encoding='utf-8').splitlines() if path.exists() else []

    def run(self, *argv, stdin=None):
        result = subprocess.run([sys.executable, '-I', str(self.pkg / 'scripts/settings.py'), *argv],
                                input=None if stdin is None else json.dumps(stdin),
                                stdin=subprocess.DEVNULL if stdin is None else None, capture_output=True, text=True,
                                env=self.env, timeout=60, cwd=str(self.root))
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        assert len(lines) == 1, f'expected one JSON line, got {result.stdout!r} {result.stderr!r}'
        data = json.loads(lines[0])
        assert result.returncode == (0 if data['ok'] else 1), (result.returncode, data)
        return data

    def apply(self, request):
        return self.run('apply', stdin=request)

    def env_value(self, key):
        """The value podman --env-file and quadlet-lib read: the last KEY= line."""
        value = None
        for line in self.env_file.read_text(encoding='utf-8').splitlines():
            if line.startswith(key + '='):
                value = line[len(key) + 1:]
        return value

    def status(self):
        return json.loads((self.state / 'settings-apply.json').read_text(encoding='utf-8'))


class PackageCase(unittest.TestCase):
    env_text = None

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.p = Package(self.temp.name, self.env_text)


def fields():
    return {field['key']: field for field in MANIFEST['fields']}


def validated():
    return engine.validate_manifest(json.loads(json.dumps(MANIFEST)))


def unit_source(unit):
    """The file of this repo that becomes `unit` (a Quadlet .container, or a plain unit under systemd/)."""
    name = unit[:-len('.service')]
    found = [p for p in REPO.glob('quadlet/**/*.container') if p.stem == name]
    found += [p for p in REPO.glob('systemd/**/*.service') if p.name == unit]
    return found[0] if len(found) == 1 else None


class Contract(PackageCase):
    """The same checks in every package that adopts the engine."""

    def test_engine_and_stub_are_the_pinned_canonical_copies(self):
        self.assertEqual(sha256(REPO / 'scripts/lib/woow_app_settings.py'), ENGINE_SHA256)
        self.assertEqual(engine.ENGINE_VERSION, ENGINE_VERSION)
        self.assertEqual(sha256(REPO / 'scripts/settings.py'), STUB_SHA256)
        self.assertTrue(os.access(REPO / 'scripts/settings.py', os.X_OK))

    def test_manifest_passes_the_engine_and_names_this_repo(self):
        manifest = validated()
        self.assertEqual(manifest['app'], APP)
        self.assertEqual(manifest['env_file'], f'.config/{CONFIG_DIR}/{ENV_EXAMPLE.name[:-len(".example")]}')
        for unit in manifest['units']:
            self.assertIsNotNone(unit_source(unit), f'{unit}: no quadlet/*.container or systemd/*.service for it')
        for name in ('guide', 'changelog'):
            self.assertTrue((REPO / manifest['docs'][name]).is_file(), name)
        self.assertEqual(manifest['docs']['homepage'], f'https://github.com/WOOWTECH/{REPO_NAME}')
        if manifest['install']:
            self.assertTrue((REPO / manifest['install']['argv'][0]).is_file())
        for action in manifest['actions']:
            self.assertTrue((REPO / action['argv'][0]).is_file(), action['id'])
            self.assertTrue(os.access(REPO / action['argv'][0], os.X_OK), action['id'])
        # Every field is exercised by the apply test below.
        self.assertEqual(sorted(SAMPLES), sorted(fields()))

    def test_runtime_fields_restart_only_units_that_read_their_value(self):
        for field in validated()['fields']:
            if field['apply'] != 'runtime':
                continue
            for unit in field['restart']:
                text = unit_source(unit).read_text(encoding='utf-8')
                with self.subTest(field=field['key'], unit=unit):
                    if field['storage']['kind'] == 'podman_secret':
                        self.assertRegex(text, rf'(?m)^Secret={re.escape(field["storage"]["name"])},')
                    else:
                        self.assertIn(f'\nEnvironmentFile=%h/{field["storage"]["file"]}\n', text)

    def test_get_on_a_fresh_install(self):
        data = self.p.run('get')
        self.assertEqual((data['ok'], data['schema'], data['engine'], data['app'], data['installed']),
                         (True, 2, ENGINE_VERSION, APP, True))
        self.assertNotIn('problems', data)  # the example env file holds only values the page accepts
        self.assertRegex(data['package_version'], r'^[0-9A-Za-z][0-9A-Za-z.+_~:-]*$')
        self.assertEqual(sorted(data['docs']), ['changelog', 'guide', 'homepage'])
        self.assertEqual([f['key'] for f in data['fields']], [f['key'] for f in MANIFEST['fields']])
        for field in validated()['fields']:
            value = data['values'][field['key']]
            if field['type'] == 'password':
                self.assertEqual(value, {'set': False}, field['key'])
            elif field['type'] != 'env_list':
                raw = engine.EnvFile.load(self.p.env_file, 'env').get(field['env'][0])
                self.assertEqual(value, engine.decode(field, raw)[0], field['key'])
        self.assertEqual(data['apply'], {'state': 'idle'})
        self.assertEqual(self.p.calls('systemd-run'), [])

    def test_documents(self):
        for name in ('guide', 'changelog'):
            data = self.p.run('doc', name)
            self.assertEqual((data['doc'], data['path'], data['truncated']), (name, MANIFEST['docs'][name], False))
            self.assertTrue(data['markdown'].strip())

    def test_each_field_applies_the_way_it_declares(self):
        for key, value in SAMPLES.items():
            with self.subTest(key):
                p = Package(tempfile.mkdtemp(dir=self.temp.name), self.env_text)
                field = next(f for f in validated()['fields'] if f['key'] == key)
                request = {'set': {key: value}}
                if 'confirm_change' in field:
                    self.assertEqual(p.apply(request)['code'], 'confirm-required')
                    request['confirm'] = [key]
                data = p.apply(request)
                self.assertTrue(data['ok'], data)
                self.assertEqual((data['changes'], data['started']), ([key], True))
                self.assertEqual(data['install'], field['apply'] == 'install')
                self.assertEqual(data['restart'], [u for u in MANIFEST['units'] if u in field['restart']])
                run = p.calls('systemd-run')[0]['argv']
                self.assertEqual(run[:4], ['--user', '--quiet', '--collect', f'--unit={APP}-settings-apply.service'])
                self.assertEqual(run[-3:], ['-I', str((p.pkg / 'scripts/lib/woow_app_settings.py').resolve()), 'run'])
                if field['apply'] == 'install':
                    self.assertEqual(p.script_calls(), [f'|{p.pkg.resolve()}|{key}'])
                else:
                    self.assertEqual(p.script_calls(), [])
                self.assertEqual(p.restarts(), [['--user', 'try-restart', *data['restart']]] if data['restart'] else [])
                if field['storage']['kind'] == 'podman_secret':
                    create = [c for c in p.calls('podman') if c['argv'][:2] == ['secret', 'create']]
                    # no secret yet: engine 2.0.7 leaves out --replace, which podman 4.9.3 refuses for a missing one
                    self.assertEqual([(c['argv'], c['stdin']) for c in create],
                                     [(['secret', 'create', '--label', f'io.woowtech.app={APP}',
                                        field['storage']['name'], '-'], value)])
                    self.assertEqual(p.run('get')['values'][key], {'set': True})
                    for path in p.state.iterdir():
                        self.assertNotIn(value.encode(), path.read_bytes(), path.name)
                elif field['type'] == 'env_list':
                    text = p.env_file.read_text(encoding='utf-8')
                    block = text[text.index(f'# BEGIN woow-app-settings {key}\n'):]
                    for entry in value:
                        self.assertIn(f'\n{entry["name"]}={entry["value"]}\n', block)
                else:
                    text = engine.encode(field, engine.normalize(field, value, reserved=frozenset(),
                                                                 outside=frozenset()))
                    for env in field['env']:
                        self.assertEqual(p.env_value(env), text, env)
                self.assertEqual(stat.S_IMODE(p.env_file.stat().st_mode), 0o600)
                self.assertEqual(p.status()['state'], 'succeeded')
                self.assertEqual(p.run('get')['values'][key], {'set': True} if field['type'] == 'password' else
                                 (value if field['type'] != 'number' else int(value)))


# ======================================================================================================== the package
# Everything above this line is the same in every package; below are this package's names and checks.
ENV_EXAMPLE = REPO / 'config/n8n.env.example'
APP, CONFIG_DIR, REPO_NAME = 'n8n', 'n8n', 'Woow_podman_n8n'
UNITS = ['n8n.service', 'n8n-worker.service', 'n8n-webhook.service']
# A password with every character the engine keeps as typed for a podman secret.
SMTP_PASSWORD = 'Pa ss$w`o%r"d\'\\-7f3c'
SAMPLES = {
    'timezone': 'Asia/Tokyo',
    'log_level': 'debug',
    'smtp_host': 'smtp.example.com',
    'smtp_port': 587,
    'smtp_ssl': False,
    'smtp_user': 'mailer@example.com',
    'smtp_password': SMTP_PASSWORD,
    'smtp_sender': 'n8n <noreply@example.com>',
    'n8n_host': 'n8n.example.com',
    'n8n_editor_base_url': 'https://n8n.example.com/',
    'n8n_webhook_url': 'https://hooks.example.com/',
    'n8n_proxy_hops': 1,
    'executions_mode': 'queue',
    'worker_concurrency': 7,
    'env_vars': [{'name': 'N8N_DEFAULT_LOCALE', 'value': 'zh-TW'}],
}


def env_readers():
    """The Quadlet sources whose container reads ~/.config/n8n/n8n.env, and the queue fragment that install.sh
    appends to n8n.container."""
    sources = [p for p in REPO.glob('quadlet/**/*.container')
               if '\nEnvironmentFile=%h/.config/n8n/n8n.env\n' in p.read_text(encoding='utf-8')]
    return sources + [REPO / 'quadlet/queue/n8n-main.fragment']


def unit_environment_keys():
    keys = set()
    for path in env_readers():
        keys |= set(re.findall(r'(?m)^Environment="?([A-Za-z_][A-Za-z0-9_]*)=', path.read_text(encoding='utf-8')))
    return keys


# Names install.sh or the engine own, besides the Environment= keys of the units.
OWNED_OUTSIDE_UNITS = {'N8N_PORT', 'N8N_PROTOCOL', 'N8N_RUNNERS_MODE', 'N8N_SMTP_PASS', 'N8N_ENCRYPTION_KEY',
                       'N8N_DISABLE_PRODUCTION_MAIN_PROCESS', 'DB_POSTGRESDB_PASSWORD', 'QUEUE_BULL_REDIS_PASSWORD',
                       'HOST_BIND', 'WEBHOOK_PORT', 'N8N_QUEUE_WEBHOOK_PROCESSOR', 'PATH', 'LD_PRELOAD'}

# n8n reads a setting declared with @Env(NAME) in @n8n/config from NAME or, when NAME is not in its environment at all,
# from the file whose path NAME_FILE holds: readEnv() in packages/@n8n/config/src/decorators.ts of n8n 2.43.6 (the
# image of quadlet/n8n.container) reads process.env[`${envName}_FILE`], the declared name with "_FILE" appended. So
# NAME_FILE sets what NAME sets. Of the protected names that no wildcard deny pattern matches with "_FILE" appended,
# these are such settings (env_vars.deny lists their NAME_FILE)...
N8N_FILE_SETTINGS = {'EXECUTIONS_MODE', 'GENERIC_TIMEZONE', 'N8N_DEFAULT_BINARY_DATA_MODE',
                     'N8N_DISABLE_PRODUCTION_MAIN_PROCESS', 'N8N_EDITOR_BASE_URL', 'N8N_EMAIL_MODE',
                     'N8N_ENCRYPTION_KEY', 'N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS', 'N8N_HOST', 'N8N_LOG_LEVEL',
                     'N8N_PORT', 'N8N_PROTOCOL', 'N8N_PROXY_HOPS', 'N8N_WEBHOOK_URL'}
# ... and these are not, so n8n reads no NAME_FILE for them: TZ (the C library and Node.js), NODE_ENV, WEBHOOK_URL and
# N8N_MIGRATE_FS_STORAGE_PATH (read from process.env directly), N8N_NATIVE_PYTHON_RUNNER (not read by 2.43.6),
# WEBHOOK_PORT and WORKER_CONCURRENCY (install.sh's), PATH and HOME (the engine's).
NO_FILE_VARIANT = {'TZ', 'NODE_ENV', 'WEBHOOK_URL', 'N8N_MIGRATE_FS_STORAGE_PATH', 'N8N_NATIVE_PYTHON_RUNNER',
                   'WEBHOOK_PORT', 'WORKER_CONCURRENCY', 'PATH', 'HOME'}


def protected_names():
    """The names custom variables may not set on any host, as typed: the exact entries of env_vars.deny (the NAME_FILE
    entries of N8N_FILE_SETTINGS aside) and of the engine's own list, the env keys of the fields, the Environment= keys
    of the units and OWNED_OUTSIDE_UNITS."""
    exact = [name for name in fields()['env_vars']['deny'] + list(engine.ENGINE_DENY) if not set(name) & set('*?')]
    return (set(exact) - {f'{name}_FILE' for name in N8N_FILE_SETTINGS}) | validated()['reserved'] | \
        unit_environment_keys() | OWNED_OUTSIDE_UNITS


class N8n(PackageCase):
    def test_units_are_the_n8n_processes_that_read_the_env_file(self):
        self.assertEqual(MANIFEST['units'], UNITS)
        self.assertEqual(sorted(unit_source(u).name for u in UNITS),
                         sorted(p.name for p in env_readers() if p.suffix == '.container'))

    def test_runtime_keys_reach_the_container_through_the_env_file_only(self):
        rendered = set((REPO / 'quadlet/render-vars').read_text(encoding='utf-8').split())
        owned = unit_environment_keys()
        for field in validated()['fields']:
            for env in field['env']:
                with self.subTest(field['key'], env=env):
                    if field['apply'] == 'runtime':
                        # Neither rendered into a unit nor overridden by an Environment= line (--env beats --env-file).
                        self.assertNotIn(env, rendered)
                        self.assertNotIn(env, owned)
                    else:
                        # install fields: install.sh reads them (scripts/app.sh, ql_env_get KEY).
                        self.assertRegex((REPO / 'scripts/app.sh').read_text(encoding='utf-8'),
                                         rf'ql_env_get {env}\b')

    def test_custom_variables_refuse_what_the_units_and_the_installer_own(self):
        owned = unit_environment_keys() | OWNED_OUTSIDE_UNITS
        for key in sorted(owned):
            with self.subTest(key):
                data = self.p.apply({'set': {'env_vars': [{'name': key, 'value': 'x'}]}})
                self.assertEqual((data['ok'], data['code']), (False, 'env-reserved'), data)
        self.assertEqual(self.p.calls('systemd-run'), [])
        # Engine 2.0.5: another spelling of such a name (other case, extra "__" around it) is refused as the same
        # setting. Checked in this process against the manifest alone (no env file): apply refuses at least as much.
        manifest = validated()
        field = next(f for f in manifest['fields'] if f['key'] == 'env_vars')
        others = sorted({spelling for key in owned for spelling in (key.lower(), f'__{key}__')} - owned)
        for name in others:
            with self.subTest(name):
                with self.assertRaises(engine.Refusal) as refused:
                    engine.normalize_env_list(field, [{'name': name, 'value': 'x'}], manifest['reserved'],
                                              frozenset())
                self.assertEqual(refused.exception.code, 'env-reserved', name)

    def test_every_protected_name_has_its_file_variant_decided(self):
        """A protected name is either an n8n setting whose NAME_FILE must be refused too, or not; a wildcard deny
        pattern that matches NAME_FILE already decides it. A new protected name must be put in one of the two sets."""
        patterns = [p for p in fields()['env_vars']['deny'] + list(engine.ENGINE_DENY) if set(p) & set('*?')]
        undecided = {name for name in protected_names()
                     if not any(fnmatch.fnmatchcase(f'{name}_FILE', pattern) for pattern in patterns)}
        self.assertEqual(N8N_FILE_SETTINGS & NO_FILE_VARIANT, set())
        self.assertEqual(sorted(undecided), sorted(N8N_FILE_SETTINGS | NO_FILE_VARIANT))

    def test_custom_variables_refuse_the_file_variant_of_protected_n8n_settings(self):
        env_before = (self.p.env_file.read_bytes(), self.p.env_file.stat().st_mtime_ns)
        for name in sorted(N8N_FILE_SETTINGS):
            # As n8n reads it, and two other spellings engine 2.0.5 takes for the same setting.
            for spelling in (f'{name}_FILE', f'{name}_FILE'.lower(), f'__{name}_FILE__'):
                with self.subTest(spelling):
                    data = self.p.apply({'set': {'env_vars': [{'name': spelling, 'value': '/home/node/.n8n/x'}]}})
                    self.assertEqual((data['ok'], data.get('code'), data.get('field')),
                                     (False, 'env-reserved', 'env_vars'), data)
        self.assertEqual((self.p.env_file.read_bytes(), self.p.env_file.stat().st_mtime_ns), env_before)
        self.assertEqual(self.p.calls('systemd-run'), [])
        self.assertFalse((self.p.state / 'settings-apply.json').exists())

    def test_custom_variables_keep_file_settings_the_package_does_not_manage(self):
        # NAME_FILE of an n8n setting the package leaves to the user, and n8n settings whose names contain FILE.
        entries = [{'name': 'CREDENTIALS_OVERWRITE_DATA_FILE', 'value': '/home/node/.n8n/credentials-overwrite.json'},
                   {'name': 'N8N_LOG_FILE_LOCATION', 'value': '/home/node/.n8n/logs/n8n.log'},
                   {'name': 'N8N_LOG_FILE_COUNT_MAX', 'value': '7'}]
        data = self.p.apply({'set': {'env_vars': entries}})
        self.assertTrue(data['ok'], data)
        self.assertEqual(data['changes'], ['env_vars'])
        for entry in entries:
            self.assertEqual(self.p.env_value(entry['name']), entry['value'], entry['name'])
        self.assertEqual(self.p.run('get')['values']['env_vars'], entries)

    def test_smtp_host_switches_n8n_mail_on_and_off(self):
        self.p.apply({'set': {'smtp_host': 'smtp.example.com', 'smtp_user': 'mailer'}})
        self.assertEqual((self.p.env_value('N8N_SMTP_HOST'), self.p.env_value('N8N_EMAIL_MODE')),
                         ('smtp.example.com', 'smtp'))
        self.p.apply({'set': {'smtp_host': ''}})
        self.assertEqual((self.p.env_value('N8N_SMTP_HOST'), self.p.env_value('N8N_EMAIL_MODE')), ('', None))
        # Only the main process sends invitations and password resets: SMTP changes restart n8n.service alone.
        self.assertEqual(self.p.restarts()[-1], ['--user', 'try-restart', 'n8n.service'])

    def test_a_placeholder_smtp_password_is_not_passed_to_n8n(self):
        # Like EMQX's ngrok authtoken: the placeholder (never set, or cleared on the page) is not used as a password.
        unit = (REPO / 'quadlet/n8n.container').read_text(encoding='utf-8')
        pre = [line.split('=', 1)[1] for line in unit.splitlines() if line.startswith('ExecStartPre=')
               and 'n8n-smtp.env' in line]
        self.assertEqual(len(pre), 1, pre)
        self.assertNotIn('\\', pre[0])  # no systemd escapes to model
        self.assertTrue(pre[0].startswith("/bin/sh -c '") and pre[0].endswith("'"), pre[0])
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            podman = temp / 'podman'
            podman.write_text('#!/bin/sh\n[ -f "$0.json" ] || { echo "Error: no such secret" >&2; exit 125; }\n'
                              'cat "$0.json"\n', encoding='utf-8')
            podman.chmod(0o755)
            script = pre[0][len("/bin/sh -c '"):-1].replace('%t', str(temp)).replace('/usr/bin/podman', str(podman))
            inspect = lambda labels: json.dumps([{'ID': 'f00d', 'Spec': {'Name': 'n8n-smtp-password',
                                                                        'Labels': labels}}], indent=4)
            for labels, expected in (({'io.woowtech.app': APP, 'io.woowtech.placeholder': 'true'}, ''),
                                     ({'io.woowtech.app': APP}, 'N8N_SMTP_PASS_FILE=/run/secrets/n8n-smtp-password\n'),
                                     (None, 'N8N_SMTP_PASS_FILE=/run/secrets/n8n-smtp-password\n')):
                with self.subTest(labels=labels):
                    json_file = temp / 'podman.json'
                    if labels is None:
                        json_file.unlink(missing_ok=True)
                    else:
                        json_file.write_text(inspect(labels) + '\n', encoding='utf-8')
                    subprocess.run(['/bin/sh', '-c', script], check=True)
                    self.assertEqual((temp / 'n8n-smtp.env').read_text(encoding='utf-8'), expected)

    def test_smtp_password_is_a_mounted_secret_with_a_placeholder(self):
        field = fields()['smtp_password']
        self.assertEqual(field['storage'], {'kind': 'podman_secret', 'name': 'n8n-smtp-password'})
        unit = (REPO / 'quadlet/n8n.container').read_text(encoding='utf-8')
        self.assertIn('\nSecret=n8n-smtp-password,type=mount,target=n8n-smtp-password\n', unit)
        self.assertNotIn('\nEnvironment=N8N_SMTP_PASS_FILE=', unit)  # only through %t/n8n-smtp.env (next test)
        self.assertIn('\nEnvironmentFile=%t/n8n-smtp.env\n', unit)
        self.assertRegex((REPO / 'scripts/app.sh').read_text(encoding='utf-8'), r'(?m)^SECRET_SMTP=n8n-smtp-password$')
        install = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        # The placeholder exists before any unit that mounts it is installed or started.
        self.assertLess(install.index('app_secret_placeholder "$SECRET_SMTP"'), install.index('ql_install_files'))
        self.assertLess(install.index('app_record_package_dir'), install.index('ql_install_files'))
        # A placeholder reads as "not set"; clearing the password puts a new placeholder back.
        self.p.set_shim(loaded=UNITS, secrets={'n8n-smtp-password': {'io.woowtech.app': 'n8n',
                                                                     'io.woowtech.placeholder': 'true'}})
        self.assertEqual(self.p.run('get')['values']['smtp_password'], {'set': False})
        self.assertEqual(self.p.apply({'clear': ['smtp_password']})['code'], 'no-change')
        self.p.apply({'set': {'smtp_password': SMTP_PASSWORD}})
        self.assertEqual(self.p.run('get')['values']['smtp_password'], {'set': True})
        data = self.p.apply({'clear': ['smtp_password']})
        self.assertEqual((data['changes'], data['restart']), (['smtp_password'], ['n8n.service']))
        create = [c for c in self.p.calls('podman') if c['argv'][:2] == ['secret', 'create']][-1]
        self.assertIn('io.woowtech.placeholder=true', create['argv'])
        self.assertNotEqual(create['stdin'], SMTP_PASSWORD)
        self.assertEqual(self.p.run('get')['values']['smtp_password'], {'set': False})

    def test_switching_the_execution_mode_needs_a_confirmation(self):
        data = self.p.apply({'set': {'executions_mode': 'queue'}})
        self.assertEqual((data['code'], data['field']), ('confirm-required', 'executions_mode'))
        self.assertIn('冷備份', data['error'])
        self.assertEqual(self.p.env_value('EXECUTIONS_MODE'), 'regular')
        self.assertEqual(self.p.script_calls(), [])

    def test_clear_redis_only_in_queue_mode(self):
        got = self.p.run('get')
        self.assertEqual([(a['id'], a['available']) for a in got['actions']], [('clear-redis', False)])
        self.assertEqual(self.p.run('action', 'clear-redis', stdin={'confirm': True})['code'], 'unavailable')
        self.p.apply({'set': {'executions_mode': 'queue'}, 'confirm': ['executions_mode']})
        self.assertTrue(self.p.run('get')['actions'][0]['available'])
        self.assertEqual(self.p.run('action', 'clear-redis', stdin={})['code'], 'confirm-required')
        before = len(self.p.restarts())
        data = self.p.run('action', 'clear-redis', stdin={'confirm': True})
        self.assertEqual((data['ok'], data['action']), (True, 'clear-redis'))
        self.assertEqual(self.p.script_calls()[-1], f'|{self.p.pkg.resolve()}|')
        self.assertEqual(self.p.restarts()[before:], [['--user', 'try-restart', *UNITS]])
        self.assertEqual(self.p.status()['state'], 'succeeded')

    def test_install_helpers_with_the_podman_double(self):
        """app_secret_placeholder and app_record_package_dir (scripts/app.sh) against tests/shims/podman."""
        state, home = Path(self.temp.name) / 'podman-state', Path(self.temp.name) / 'owner'
        state.mkdir()
        (home / '.config/n8n').mkdir(parents=True, mode=0o700)
        driver = Path(self.temp.name) / 'driver.sh'
        driver.write_text(f'''set -euo pipefail
REPO={REPO}
. "$REPO/scripts/lib/quadlet-lib.sh"
. "$REPO/scripts/app.sh"
app_secret_placeholder n8n-smtp-password
app_secret_placeholder n8n-smtp-password
QL_DRY_RUN=1 app_secret_placeholder n8n-other-secret
QL_DRY_RUN=1 app_record_package_dir
[[ ! -e $HOME/.config/n8n/package-dir ]]
app_record_package_dir
''', encoding='utf-8')
        env = {'HOME': str(home), 'PATH': f'{REPO / "tests/shims"}:/usr/bin:/bin', 'SHIM_STATE': str(state),
               'LANG': 'C.UTF-8', 'XDG_RUNTIME_DIR': str(home)}
        result = subprocess.run(['bash', str(driver)], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        value = (state / 'secrets/n8n-smtp-password').read_text(encoding='utf-8')
        self.assertRegex(value, r'^[A-Za-z0-9+/]{43}=$')  # 32 random bytes, no newline (n8n trims and warns)
        self.assertEqual((state / 'secret-labels/n8n-smtp-password').read_text(encoding='utf-8').split(),
                         ['io.woowtech.app=n8n', 'io.woowtech.placeholder=true'])
        calls = (state / 'calls').read_text(encoding='utf-8').splitlines()
        self.assertEqual(len([c for c in calls if c.startswith('podman secret create')]), 1)  # an existing one is kept
        self.assertFalse((state / 'secrets/n8n-other-secret').exists())
        record = home / '.config/n8n/package-dir'
        self.assertEqual(record.read_text(encoding='utf-8'), f'{REPO}\n')
        self.assertEqual(stat.S_IMODE(record.stat().st_mode), 0o600)
        secrets = home / '.local/state/woow-quadlet/n8n/secrets'
        self.assertIn('n8n-smtp-password', secrets.read_text(encoding='utf-8').split())  # removed by uninstall --purge

    def test_clear_redis_script_refuses_outside_queue_mode(self):
        script = (REPO / 'scripts/clear-redis.sh').read_text(encoding='utf-8')
        self.assertIn('app_queue_enabled ||', script)
        self.assertIn('app_installed_queue_enabled ||', script)
        self.assertNotIn('--showsecret', script)  # the Valkey password never leaves the container


if __name__ == '__main__':
    unittest.main()
