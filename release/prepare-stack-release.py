#!/usr/bin/env python3
"""Check a reviewed stack file and stage the assets of its threshold-xr stack release.

The release tag is the stack ID: stack-<channel>-<yyyymmdd>[-n]. An experimental
stack may name a variant before the date, stack-experimental-foveation-20261209:
the app offers variants among recent stacks but never installs one on its own.
Every pinned
release manifest is downloaded from its fork and must match the stack's SHA-256.
Writes threshold-stack.json (the reviewed bytes, unchanged) and VERIFIED.md.
"""
import argparse
import hashlib
import json
import re
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from package import REPOSITORIES, TOKEN  # noqa: E402

TAG = re.compile(r'stack-(?:(stable)|(experimental)(?:-[a-z][a-z0-9]{0,23})?)-[0-9]{8}(?:-[0-9]+)?\Z')
DIGEST = re.compile(r'[0-9a-f]{64}\Z')
# Components a native launch stack must contain (LaunchStack.resolve).
NATIVE = {'monado', 'xrizer', 'kosmickrisp'}
# Components that make a stack support Windows games through NotProton.
WINDOWS = {'threshold-wine-xr', 'dxmt'}
VERSION = re.compile(r'[0-9][A-Za-z0-9._-]{0,63}\Z')


def numbers(version):
    result = []
    for part in re.split(r'[.-]', version):
        if not part.isdigit():
            break
        result.append(int(part))
    return result


def at_least(version, minimum):
    a, b = numbers(version), numbers(minimum)
    width = max(len(a), len(b))
    return a + [0] * (width - len(a)) >= b + [0] * (width - len(b))


def check_windows(stack, components):
    """Runners are never pinned; a Windows-capable stack records what it was tested with."""
    problems = []
    windows = stack.get('windows')
    if stack.get('channel') == 'stable' and 'wine' in components:
        problems.append('Stable stacks do not pin Wine. Record tested versions with --tested-crossover or --tested-wine.')
    if not WINDOWS & set(components):
        return problems
    if not windows:
        return problems + ['A stack with the Windows bridge must record --min-crossover, --min-notproton and a --tested-crossover combination.']
    minimum, tested = windows.get('minimum') or {}, windows.get('tested') or []
    if not minimum.get('crossover') or not minimum.get('notproton'):
        problems.append('Record the minimum supported CrossOver and NotProton versions.')
    crossover = [entry for entry in tested if entry.get('runner') == 'crossover']
    if not crossover:
        problems.append('Record at least one tested CrossOver and NotProton combination.')
    for entry in tested:
        values = [entry.get('version', '')] + ([entry['notproton']] if entry.get('notproton') else [])
        if entry.get('runner') not in ('crossover', 'wine') or not all(VERSION.fullmatch(v) for v in values):
            problems.append(f'Invalid tested runner entry: {entry}')
        elif entry['runner'] == 'crossover' and (not entry.get('notproton') or
                not at_least(entry['version'], minimum.get('crossover') or '0') or
                not at_least(entry['notproton'], minimum.get('notproton') or '0')):
            problems.append(f"Tested CrossOver {entry['version']} with NotProton {entry.get('notproton')} is below the stack's own minimum.")
    return problems


def fetch(url, limit=1024 * 1024):
    request = urllib.request.Request(url, headers={'User-Agent': 'ThresholdXR-release'})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f'{url} is larger than {limit} bytes')
    return data


def check(stack, manifests):
    """Returns problems; manifests maps (repository, tag) to the downloaded manifest bytes."""
    problems = []
    stack_id = stack.get('id', '')
    match = TAG.fullmatch(stack_id)
    if stack.get('schema') != 'threshold-xr/stack-1' or not match:
        return ['The stack needs schema threshold-xr/stack-1 and an ID of the form '
                'stack-<channel>-<yyyymmdd>[-n], or stack-experimental-<variant>-<yyyymmdd>[-n].']
    if stack.get('channel') != (match.group(1) or match.group(2)):
        problems.append('The channel in the stack does not match its ID.')
    evidence = (stack.get('verified') or {}).get('evidence') or ''
    if stack.get('channel') == 'stable' and not evidence.strip():
        problems.append('A stable stack must record hardware evidence (make-stack.py --evidence).')
    pins = stack.get('releases') or []
    components = [pin.get('component') for pin in pins]
    if len(set(components)) != len(components):
        problems.append('A component is pinned more than once.')
    missing = NATIVE - set(components)
    if missing:
        problems.append('The stack is missing ' + ', '.join(sorted(missing)) + '.')
    problems += check_windows(stack, components)
    for pin in pins:
        component, repository, tag = pin.get('component'), pin.get('repository'), pin.get('tag', '')
        expected = pin.get('manifest_sha256', '')
        if (REPOSITORIES.get(component) != repository or not tag.startswith('threshold-')
                or not TOKEN.fullmatch(tag) or not DIGEST.fullmatch(expected)):
            problems.append(f'Invalid pin for {component}.')
            continue
        data = manifests.get((repository, tag))
        if data is None:
            problems.append(f'{component} {tag}: the release manifest could not be downloaded.')
        elif hashlib.sha256(data).hexdigest() != expected:
            problems.append(f'{component} {tag}: the published manifest does not match the pinned SHA-256.')
    return problems


def verified_notes(stack):
    verified = stack.get('verified') or {}
    lines = [f"# {stack['id']}", '', f"Channel: {stack['channel']}", '']
    if verified.get('evidence'):
        lines += ['## Hardware evidence', '', verified['evidence'].strip(), '']
        if verified.get('date'):
            lines += [f"Recorded {verified['date']}.", '']
    else:
        lines += ['Built and checked automatically. No headset sign-off is recorded for experimental stacks.', '']
    windows = stack.get('windows')
    if windows:
        minimum = windows.get('minimum') or {}
        lines += ['## Windows games', '',
                  f"Minimum: CrossOver {minimum.get('crossover', 'any')}, NotProton {minimum.get('notproton', 'any')}. "
                  'Newer versions are allowed but untested.', '']
        for entry in windows.get('tested') or []:
            if entry['runner'] == 'crossover':
                lines.append(f"- Tested: CrossOver {entry['version']} with NotProton {entry['notproton']}")
            else:
                lines.append(f"- Tested: Wine {entry['version']} (standalone applications)")
        lines.append('')
    lines += ['## Components', '', '| Component | Release |', '| --- | --- |']
    for pin in sorted(stack['releases'], key=lambda pin: pin['component']):
        lines.append(f"| {pin['component']} | [{pin['tag']}](https://github.com/{pin['repository']}/releases/tag/{pin['tag']}) |")
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stack', type=Path)
    parser.add_argument('--output', type=Path, required=True, help='A new directory for the release assets')
    args = parser.parse_args()
    raw = args.stack.read_bytes()
    stack = json.loads(raw)
    manifests = {}
    for pin in stack.get('releases') or []:
        repository, tag = pin.get('repository'), pin.get('tag', '')
        if repository in REPOSITORIES.values() and TOKEN.fullmatch(tag):
            try:
                manifests[(repository, tag)] = fetch(
                    f'https://github.com/{repository}/releases/download/{tag}/threshold-release.json')
            except Exception as error:  # reported as a missing manifest below
                print(f'{repository} {tag}: {error}', file=sys.stderr)
    problems = check(stack, manifests)
    if problems:
        parser.exit(1, '\n'.join(problems) + '\n')
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output / 'threshold-stack.json').write_bytes(raw)
    (args.output / 'VERIFIED.md').write_text(verified_notes(stack))
    print(stack['id'])


if __name__ == '__main__':
    main()
