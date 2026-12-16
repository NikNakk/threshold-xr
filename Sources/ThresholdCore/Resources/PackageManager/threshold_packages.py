#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Snapshot incremental build outputs, select shared defaults, pin and prune packages."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
sys.dont_write_bytecode = True
from package_store import (DEFAULT_ROOT, DEFAULT_SELECTION, snapshot_stack, activate, pin,
                           override_app, clear_override, prune, read_json, state, unpin, effective_stack, select_document, selection_document, use_component_release)


def main(argv=None):
    parser = argparse.ArgumentParser(prog='threshold-packages', description=__doc__)
    parser.add_argument('--root', type=Path, default=DEFAULT_ROOT)
    parser.add_argument('--selection', type=Path, default=DEFAULT_SELECTION)
    sub = parser.add_subparsers(dest='action', required=True)
    snapshot = sub.add_parser('snapshot', help='Snapshot runtime payloads only; unchanged packages are reused')
    snapshot.add_argument('recipe', type=Path, nargs='?', help='Default: <store>/recipe.json')
    snapshot.add_argument('--label')
    snapshot.add_argument('--only', action='append', help='Snapshot only this changed package; repeat for several')
    snapshot.add_argument('--from-stack', help='Incremental base stack (default: selected stack)')
    select = sub.add_parser('activate', help='Select an existing snapshot without restarting Monado')
    select.add_argument('stack')
    select.add_argument('--keep-recent', type=int, default=3)
    select.add_argument('--selection', type=Path, default=argparse.SUPPRESS)
    named = sub.add_parser('pin', help='Protect a known-good stack from pruning')
    named.add_argument('stack')
    named.add_argument('name')
    unnamed = sub.add_parser('unpin', help='Remove a retention pin; current and recent stacks remain protected')
    unnamed.add_argument('name')
    override = sub.add_parser('override', help='Pin one app component to a package from an older stack')
    override.add_argument('profile')
    override.add_argument('package')
    override.add_argument('--from-stack', required=True)
    override.add_argument('--reason', required=True)
    clear = sub.add_parser('clear-override')
    clear.add_argument('profile')
    clear.add_argument('package')
    gc = sub.add_parser('prune', help='List unused package payloads; --apply removes only these payloads')
    gc.add_argument('--keep-recent', type=int, default=3)
    gc.add_argument('--apply', action='store_true')
    gc.add_argument('--selection', type=Path, default=argparse.SUPPRESS)
    resolve = sub.add_parser('resolve', help='Validate and resolve a launch selection without changing defaults')
    resolve.add_argument('--stack', type=Path)
    resolve.add_argument('--profile')
    choose = sub.add_parser('select', help='Select a verified native release or prepared launch document')
    choose.add_argument('document', type=Path)
    choose.add_argument('--selection', type=Path, default=argparse.SUPPRESS)
    release = sub.add_parser('use-release', help='Promote one installed native component into the shared selection')
    release.add_argument('directory', type=Path)
    release.add_argument('--manifest-sha256', required=True)
    sub.add_parser('install-tools', help='Install the standalone package CLI alongside app support data')
    sub.add_parser('clear-route', help='Detach only the prepared Steam profile from the current stack')
    sub.add_parser('clear', help='Clear selection; installed packages and pins remain')
    sub.add_parser('list')
    args = parser.parse_args(argv)
    import package_store
    package_store.DEFAULT_SELECTION = args.selection.expanduser().resolve()
    selection = package_store.DEFAULT_SELECTION
    args.selection = selection
    try:
        root = args.root.expanduser().resolve()
        if args.action == 'install-tools':
            import os, tempfile
            source = Path(__file__).resolve().parent
            tools = root.parent / 'Tools'
            destination = tools / 'PackageManager'
            destination.mkdir(parents=True, exist_ok=True)
            for name in ('package_store.py', 'threshold_packages.py', 'test_package_store.py',
                         'notproton_components.py', 'prepare_notproton.py', 'NOTPROTON-LICENSE'):
                content = (source / name).read_bytes()
                target = destination / name
                if target.exists() and target.read_bytes() == content:
                    continue
                fd, temporary = tempfile.mkstemp(dir=destination)
                with os.fdopen(fd, 'wb') as out:
                    out.write(content)
                    os.fchmod(out.fileno(), 0o644)
                os.replace(temporary, target)
            cli = tools / 'threshold-packages'
            cli.write_text('#!/bin/sh\nexec /usr/bin/python3 "$(dirname -- "$0")/PackageManager/threshold_packages.py" "$@"\n')
            cli.chmod(0o755)
            value = {'helper': str(destination / 'threshold_packages.py'), 'cli': str(cli)}
        elif args.action == 'resolve':
            value = effective_stack(selection_document(args.stack or selection), args.profile)
        elif args.action == 'use-release':
            value = use_component_release(root, args.directory, args.manifest_sha256)
            try:
                value['retention'] = prune(root, apply=True)
            except ValueError as error:
                value['retention_deferred'] = str(error)
        elif args.action == 'select':
            value = select_document(root, args.document, args.selection)
            if value.get('package_store'):
                try:
                    value['retention'] = prune(Path(value['package_store']), apply=True, selection=args.selection)
                except ValueError as error:
                    value['retention_deferred'] = str(error)
        elif args.action == 'clear-route':
            value = {'cleared': package_store.clear_prepared_route(root, selection)}
        elif args.action == 'clear':
            from package_store import selection_without_service_overrides, store_lock
            with store_lock(root, exclusive=True):
                selection_without_service_overrides(selection)
                selection.unlink(missing_ok=True)
                value = {'cleared': True}
        elif args.action == 'snapshot':
            recipe = read_json(args.recipe or root / 'recipe.json')
            value = snapshot_stack(root, recipe, label=args.label, only=args.only, base=args.from_stack)
            if args.recipe:
                from package_store import atomic_json
                atomic_json(root / 'recipe.json', recipe)
        elif args.action == 'activate':
            value = activate(root, args.stack, args.selection)
            try:
                value['retention'] = prune(root, keep_recent=args.keep_recent, apply=True, selection=args.selection)
            except ValueError as error:
                value['retention_deferred'] = str(error)
        elif args.action == 'pin':
            pin(root, args.stack, args.name)
            value = state(root)
        elif args.action == 'unpin':
            unpin(root, args.name)
            value = state(root)
        elif args.action == 'override':
            override_app(root, args.profile, args.package, args.from_stack, args.reason)
            value = state(root)
        elif args.action == 'clear-override':
            clear_override(root, args.profile, args.package)
            value = state(root)
        elif args.action == 'prune':
            value = prune(root, keep_recent=args.keep_recent, apply=args.apply, selection=args.selection)
        else:
            value = {'state': state(root), 'stacks': [], 'selected': None, 'recipe_packages': []}
            if (root / 'recipe.json').exists():
                value['recipe_packages'] = [p['name'] for p in read_json(root / 'recipe.json')['packages']]
            if selection.exists():
                selected = read_json(selection)
                value['has_prepared_route'] = any(key in layer for layer in
                    (selected, selected.get('local_build_base', {})) for key in package_store.ROUTE_KEYS)
                if selected.get('package_store') and Path(selected['package_store']).resolve() == root:
                    value['selected'] = selected.get('native_stack_id', selected.get('id'))
            for path in sorted((root / 'stacks').glob('*.json')):
                stack = read_json(path)
                value['stacks'].append({'id': stack['id'], 'label': stack.get('label'), 'created': stack['created'],
                    'available': all((root / 'packages' / name / ref['id']).is_dir() for name, ref in stack['packages'].items())})
        print(json.dumps(value, indent=2))
        return 0
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f'threshold-packages: {error}', file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
