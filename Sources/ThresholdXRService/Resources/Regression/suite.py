"""Local, operator-guided Threshold XR regression runs. No game automation."""
import argparse
import csv
import math
import hashlib
import html
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote, urlparse

SUPPORT = Path.home() / 'Library/Application Support/Threshold XR'
ROOT = SUPPORT / 'Regression'
PLUGIN = SUPPORT.parent / 'notproton/plugins/threshold-xr.conf'
CASES = Path(__file__).with_name('cases.json')
SIDES = ('native', 'notproton')


def read(path):
    return json.loads(path.read_text())


def write(path, data):
    tmp = path.with_suffix('.tmp')
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True, allow_nan=False) + '\n')
    tmp.replace(path)


def name(value):
    if not re.fullmatch('[a-zA-Z0-9][a-zA-Z0-9_.-]{0,99}', value):
        raise ValueError('Use a short alphanumeric name with optional dots, dashes or underscores.')
    return value


def sha(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1048576), b''):
            digest.update(chunk)
    return digest.hexdigest()


def inventory(root):
    if not root.exists() or root.is_symlink():
        raise ValueError(f'Expected a real file or directory at {root}')
    files = {}
    for p in sorted(root.rglob('*')) if root.is_dir() else [root]:
        key = str(p.relative_to(root))
        if p.is_symlink():
            link = os.readlink(p)
            if os.path.isabs(link) or root.resolve() not in p.resolve(strict=True).parents:
                raise ValueError(f'External symlink in package: {p}')
            files[key] = 'link ' + link
        elif p.is_file():
            files[key] = ('x ' if p.stat().st_mode & 0o111 else '- ') + sha(p)
    if not files:
        raise ValueError(f'Empty package: {root}')
    return files


def archive(source):
    if source.resolve() in ROOT.resolve().parents or source.resolve() == ROOT.resolve():
        raise ValueError('Choose a dedicated package folder outside the regression store.')
    files = inventory(source)
    key = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    store = ROOT / 'objects'
    store.mkdir(parents=True, exist_ok=True)
    target = store / key
    if not target.exists():
        with tempfile.TemporaryDirectory(dir=store) as tmp:
            payload = Path(tmp) / 'payload'
            if source.is_dir():
                shutil.copytree(source, payload, symlinks=True)
            else:
                shutil.copy2(source, payload)
            if inventory(payload) != files:
                raise ValueError(f'Package changed while saving {source}')
            write(Path(tmp) / 'files.json', files)
            for p in [payload, *payload.rglob('*')]:
                if not p.is_symlink():
                    p.chmod(p.stat().st_mode & ~0o222)
            Path(tmp).rename(target)
    elif inventory(target / 'payload') != files:
        raise ValueError(f'Damaged archive {key}')
    return key


def cli(*args):
    return subprocess.check_output([HELPER, *args], text=True).strip()


def current():
    return {side: json.loads(cli(side, 'list', '--json')) for side in SIDES}


def base_state():
    selected = read(SUPPORT / 'selected-launch-stack.json')
    base = selected.get('local_build_base') or selected
    receipt = SUPPORT / 'Backups/StackActivation/receipt.json'
    windows = read(receipt).get('windows') if receipt.exists() else None
    if windows:
        plugin = Path(unquote(urlparse(windows['base']).path))
    else:
        plugin = Path(re.search(r'^stage = (.+)$', PLUGIN.read_text(), re.M)[1]).parent
    return base, plugin


def packages(base, plugin):
    paths = {k: Path(v) for k, v in base['artifacts'].items()}
    paths['notproton-base'] = plugin
    return paths


def snapshot_path(label):
    return ROOT / 'stacks' / (name(label) + '.json')


def save(args):
    dest = snapshot_path(args.label)
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        raise ValueError('Snapshot already exists. Choose a new name.')
    base, plugin = base_state()
    paths = {side: {} for side in SIDES} if args.base else current()
    data = dict(schema=1, base=base, plugin=plugin.name, paths=paths, roles={},
                created=datetime.now(timezone.utc).isoformat(), notes=args.notes,
                preset=cli('status'), system=platform.platform())
    data['packages'] = {k: archive(p) for k, p in packages(base, plugin).items()}
    for side in SIDES:
        for role, value in paths[side].items():
            p = Path(value)
            root = p if p.is_dir() else p.parent
            if side == 'native' and role == 'kosmickrisp':
                if p.parent.parts[-3:] != ('share', 'vulkan', 'icd.d'):
                    raise ValueError('Package the ICD under share/vulkan/icd.d before saving.')
                root = p.parents[3]
            data['roles'][side + '/' + role] = [archive(root), str(p.relative_to(root))]
    if (not args.base and current() != paths) or base_state() != (base, plugin):
        raise ValueError('Selection changed during capture. Retry when idle.')
    with dest.open('x') as out:
        json.dump(data, out, indent=2, sort_keys=True)
    dest.chmod(0o400)
    print(dest)


def validate(data, active=False):
    base, plugin = base_state()
    if base != data['base'] or plugin.name != data['plugin']:
        raise ValueError('Different TXR release or base plugin. Restore the matching release first.')
    for k, source in packages(base, plugin).items():
        if inventory(source) != read(ROOT / 'objects' / data['packages'][k] / 'files.json'):
            raise ValueError(f'Installed base changed: {k}')
    saved = current()
    desired = {side: {} for side in SIDES}
    for key, (digest, rel) in data['roles'].items():
        side, role = key.split('/')
        folder = ROOT / 'objects' / digest
        payload = folder / 'payload'
        files = inventory(payload)
        if hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest() != digest:
            raise ValueError(f'Corrupt snapshot object for {key}')
        if Path(rel).is_absolute() or '..' in Path(rel).parts:
            raise ValueError('Invalid snapshot path')
        dest = payload / rel
        desired[side][role] = str(dest)
        if active and role in saved[side]:
            live = Path(saved[side][role])
            for _ in Path(rel).parts:
                live = live.parent
            if live / rel != Path(saved[side][role]) or inventory(live) != files:
                raise ValueError(f'Active package differs for {key}')
    if active and any(saved[s].keys() != desired[s].keys() for s in SIDES):
        raise ValueError('Override roles differ. Activate the named snapshot first.')
    return desired


def stack(args):
    if args.action == 'save':
        return save(args)
    if args.action == 'list':
        for p in sorted((ROOT / 'stacks').glob('*.json')):
            d = read(p)
            print(p.stem, d['base']['id'], len(d['roles']), 'overrides', d['notes'])
        return
    data = read(snapshot_path(args.label))
    if args.action == 'diff':
        other = read(snapshot_path(args.other))
        for group in ('packages', 'roles'):
            a, b = data[group], other[group]
            for k in sorted(a.keys() | b.keys()):
                if a.get(k) != b.get(k):
                    print(k, a.get(k, 'base'), '->', b.get(k, 'base'))
        return
    paths = validate(data)
    if paths == current():
        print('Already selected.')
        return
    command = [HELPER, 'native', 'replace']
    for side in SIDES:
        for role, path in paths[side].items():
            if side == 'notproton':
                command.append('--windows')
            command.extend([role, path])
    subprocess.run(command + (['--dry-run'] if args.dry_run else []), check=True)
    if not args.dry_run:
        validate(data, active=True)


def selected(suite):
    cases = read(CASES)
    if suite in ('full', 'monado'):
        return cases
    if suite in cases:
        return {suite: cases[suite]}
    subset = {k: v for k, v in cases.items() if suite in v['components']}
    if not subset:
        raise ValueError('Unknown case or component. See dev test list.')
    return subset


def offsets(extra):
    logs = Path.home() / 'Library/Logs/Monado'
    paths = list(logs.glob('monado-service.*.log')) + extra
    for suffix in ('presented', 'compositor_gpu', 'frame_pipeline'):
        paths.extend((logs / 'timing').glob('*_' + suffix + '.csv'))
    result = {}
    for p in paths:
        try:
            st = p.stat()
            if p.is_file():
                result[p] = (st.st_ino, st.st_size)
        except FileNotFoundError:
            continue
    return result


def collect(before, extra, folder):
    folder.mkdir()
    for index, (p, (inode, size)) in enumerate(offsets(extra).items()):
        old, start = before.get(p, (None, 0))
        if old != inode or size < start:
            start = 0
        if start == size:
            continue
        with p.open('rb') as stream:
            header = stream.readline(4096) if start and p.suffix == '.csv' else b''
            stream.seek(start)
            with (folder / f'{index}-{p.name}').open('wb') as out:
                out.write(header)
                out.write(stream.read(min(size - start, 32 * 1024 * 1024)))
        if size - start > 32 * 1024 * 1024:
            (folder / 'truncated.txt').write_text('Capture limit exceeded. Ignore timings.')


def metrics(folder, hz):
    sources = list(folder.glob('*_presented.csv'))
    if len(sources) != 1 or (folder / 'truncated.txt').exists():
        return {}
    with sources[0].open() as stream:
        stamps = [int(v) for row in csv.DictReader(stream)
                  if (v := row.get('presented_monotonic_ns')) and v.isdigit() and int(v)]
    intervals = [(b-a)/1e6 for a, b in zip(stamps, stamps[1:])]
    if len(intervals) < 30 or min(intervals) <= 0 or sum(intervals) < 54000:
        return {}
    intervals.sort()
    return dict(samples=len(intervals), present_hz=1000/statistics.mean(intervals),
                median_ms=statistics.median(intervals), p95_ms=intervals[math.ceil(.95*len(intervals))-1],
                p99_ms=intervals[math.ceil(.99*len(intervals))-1],
                long_intervals=sum(v > 1500/hz for v in intervals))


def ask(prompt):
    while True:
        value = input(prompt + ' > ').strip()
        if value:
            return value


def run(args):
    cases = selected(args.suite)
    previous = read(ROOT / 'runs' / name(args.repeat) / 'report.json') if args.repeat else {}
    path = snapshot_path(args.stack)
    data = read(path)
    validate(data, active=True)
    folder = ROOT / 'runs' / name(args.run)
    folder.mkdir(parents=True)
    print(folder, flush=True)
    config = dict(system=platform.platform(), hardware=cli_hardware(), preset=cli('status'),
                  hz=args.hz, warmup=30, seconds=60)
    report = dict(schema=1, plugin_sha256=sha(PLUGIN), helper_sha256=sha(Path(HELPER)),
                  launch_stack=read(SUPPORT / 'selected-launch-stack.json'), stack=args.stack, snapshot=sha(path), config=config,
                  cases=cases, selection=current(), results={}, started=datetime.now(timezone.utc).isoformat())
    shutil.copy2(path, folder / 'stack.json')
    for k, case in cases.items():
        result = dict(status='untested')
        report['results'][k] = result
    write(folder / 'report.json', report)
    for k, case in cases.items():
        print('\n', case['title'], case['route'], case['scene'], case['actions'], case['expect'], sep='\n')
        result = report['results'][k]
        choice = ask('ready / blocked / skip / stop')
        while choice not in ('ready', 'blocked', 'skip', 'stop'):
            choice = ask('ready / blocked / skip / stop')
        if choice == 'stop':
            break
        if choice == 'skip':
            continue
        if choice == 'blocked':
            result.update(status='blocked', notes=ask('Reason'))
        else:
            dest = folder / k
            dest.mkdir()
            prior = previous.get('results', {}).get(k, {})
            fields = ('game build and mod/profile', 'save or scene ID', 'resolution and graphics',
                      'launch arguments and environment', 'cache state')
            result['settings'] = {}
            for field in fields:
                old = prior.get('settings', {}).get(field)
                result['settings'][field] = (input(f'{field} [{old}] > ').strip() or old) if old else ask(field)
            print('Confirm the headset is at', args.hz, 'Hz and use the same game settings for both runs.')
            fixture = input('Optional local save or settings file to hash > ').strip()
            if fixture:
                result['fixture'] = sha(Path(fixture).expanduser())
            validate(data, active=True)
            before = offsets(args.log)
            print('Launch manually. Check stereo, head and hand tracking, image stability and exit.')
            status = input('Enter at the starting view, or type fail/blocked to skip timing > ').strip()
            while status not in ('', 'fail', 'blocked'):
                status = input('Enter / fail / blocked > ').strip()
            if not status:
                print('Warm up for 30 seconds.', flush=True)
                time.sleep(30)
                start = offsets(args.log)
                print('Start the actions now. Measuring for 60 seconds.', flush=True)
                time.sleep(60)
                collect(start, args.log, dest / 'measurement')
                result['metrics'] = metrics(dest / 'measurement', args.hz)
                print('Measurement complete.', result['metrics'] or 'No usable presentation feedback.')
            input('Exit the game, then press Enter > ')
            collect(before, args.log, dest / 'session')
            while status not in ('pass', 'fail', 'blocked'):
                status = ask('pass / fail / blocked')
            result.update(status=status, notes=ask('Observations, artefacts or failure stage'))
            image = input('Optional screenshot path (PNG or JPEG) > ').strip()
            if image:
                source = Path(image).expanduser()
                if source.suffix.lower() in ('.png', '.jpg', '.jpeg') and source.is_file():
                    result['image'] = 'screen' + source.suffix.lower()
                    shutil.copyfile(source, dest / result['image'])
                else:
                    print('Screenshot skipped. Expected a local PNG or JPEG.')
            if cli('status') != config['preset'] or current() != report['selection']:
                result.update(status='blocked', notes='Selection changed during run. ' + result['notes'])
        write(folder / 'report.json', report)


def cli_hardware():
    return subprocess.check_output(['/usr/sbin/sysctl', '-n', 'hw.model'], text=True).strip()


def verdict(a, b, matched):
    if 'blocked' in (a['status'], b['status']):
        return 'blocked'
    if 'untested' in (a['status'], b['status']):
        return 'untested'
    if not matched or any(a.get(k) != b.get(k) for k in ('settings', 'fixture')):
        return 'conditions differ'
    if b['status'] == 'fail':
        return 'regression' if a['status'] == 'pass' else 'existing failure'
    if a['status'] == 'fail':
        return 'fixed'
    x, y = a.get('metrics'), b.get('metrics')
    if not x or not y:
        return 'pass, no paired timings'
    rate = y['present_hz']/x['present_hz'] - 1
    tail = y['p95_ms']/x['p95_ms'] - 1
    flag = 'review' if rate < -.05 or tail > .10 else 'pass'
    return f'{flag} (present {rate:+.1%}, p95 {tail:+.1%})'


def compare(args):
    dirs = [ROOT / 'runs' / name(v) for v in (args.baseline, args.candidate)]
    a, b = [read(d / 'report.json') for d in dirs]
    esc = html.escape
    page = ['<!doctype html><meta charset="utf-8"><title>TXR comparison</title>',
            '<style>body{font:16px system-ui;margin:4%}td,th{padding:12px;text-align:left;border-bottom:1px solid #aaa}</style>',
            '<h1>Threshold XR regression comparison</h1>']
    for d, r in zip(dirs, (a,b)):
        page.append(f'<p><a href="{(d/"report.json").as_uri()}">{esc(d.name)}</a> · {esc(r["stack"])} · {esc(str(r["config"]))}</p>')
    page.append('<table><tr><th>Scenario<th>Baseline<th>Candidate<th>Assessment')
    failed = False
    for k in sorted(a['cases'].keys() | b['cases'].keys()):
        x, y = [r['results'].get(k, dict(status='untested')) for r in (a,b)]
        outcome = verdict(x, y, a['config'] == b['config'] and a['cases'].get(k) == b['cases'].get(k))
        failed |= outcome == 'regression'
        print(k, x['status'], y['status'], outcome)
        page.append('<tr><td>' + esc(k))
        for d, row in zip(dirs, (x,y)):
            page.append('<td>' + esc(row['status']) + '<br>' + esc(row.get('notes','')))
            if (d / name(k)).is_dir():
                page.append(f'<br><a href="{(d/k).as_uri()}">Logs</a>')
            if row.get('image'):
                page.append(f'<br><a href="{(d/k/name(row["image"])).as_uri()}">Screenshot</a>')
            if row.get('metrics'):
                m = row['metrics']
                page.append(f'<br>{m["present_hz"]:.1f} Hz · p95 {m["p95_ms"]:.2f} ms')
        page.append('<td>' + esc(outcome))
    output = dirs[1] / ('against-' + dirs[0].name + '.html')
    output.write_text('\n'.join(page) + '</table>')
    print(output)
    return int(failed)


def main(argv):
    parser = argparse.ArgumentParser(prog='threshold-xr-service dev')
    groups = parser.add_subparsers(dest='group', required=True)
    stacks = groups.add_parser('stack').add_subparsers(dest='action', required=True)
    stacks.add_parser('list')
    for verb in ('save', 'diff', 'activate'):
        sub = stacks.add_parser(verb)
        sub.add_argument('label')
        if verb == 'save':
            sub.add_argument('--base', action='store_true', help='Capture underlying release without overrides')
            sub.add_argument('--notes', default='')
        elif verb == 'diff':
            sub.add_argument('other')
        else:
            sub.add_argument('--dry-run', action='store_true')
    tests = groups.add_parser('test').add_subparsers(dest='action', required=True)
    for verb in ('list','run'):
        sub = tests.add_parser(verb)
        sub.add_argument('--suite', default='full', help='full, case ID or component')
        if verb == 'run':
            sub.add_argument('--stack', required=True)
            sub.add_argument('--run', required=True)
            sub.add_argument('--repeat', help='Offer the settings of this earlier run as defaults')
            sub.add_argument('--hz', type=int, choices=(90,120), default=120)
            sub.add_argument('--log', type=Path, action='append', default=[])
    sub = tests.add_parser('compare')
    sub.add_argument('baseline')
    sub.add_argument('candidate')
    args = parser.parse_args(argv)
    if args.group == 'stack':
        return stack(args)
    if args.action == 'list':
        for k, v in selected(args.suite).items():
            print(k, v['title'], v['route'], ','.join(v['components']))
    elif args.action == 'run':
        return run(args)
    else:
        return compare(args)


if __name__ == '__main__':
    os.umask(0o077)
    HELPER = sys.argv[1]
    try:
        sys.exit(main(sys.argv[2:]))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, EOFError, KeyboardInterrupt) as error:
        sys.exit(f'Regression command stopped: {error or type(error).__name__}')
