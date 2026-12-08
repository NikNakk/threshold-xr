#!/usr/bin/env python3
"""Threshold XR VR catalogue tool.

  vrcat.py refresh [--source NAME ...] [--allow-shrink] [--report FILE]
  vrcat.py build [--check]
  vrcat.py validate
  vrcat.py diff OLD.json [NEW.json] [--json] [--exit-code]
  vrcat.py match LIBRARY.json [--json] [--type uevr] [--status playable] ...
  vrcat.py import-results [FOLDER] [--dry-run]
  vrcat.py pointer OUT_DIR
  vrcat.py review [--json]
  vrcat.py review accept KEY[=GAME|=APPID|=exclude] ... [--all-same-name]

Run from anywhere with the system Python 3.9 or later; no packages are needed.
See docs/vr-catalogue.md.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / 'tools'))

from vrcat.build import BuildError, build  # noqa: E402
from vrcat.diff import diff, markdown  # noqa: E402
from vrcat.jsonschema import SchemaStore  # noqa: E402
from vrcat.match import FILTERS, match, text  # noqa: E402
from vrcat.pointer import pointer  # noqa: E402
from vrcat.refresh import refresh  # noqa: E402
from vrcat.results import default_folder, import_results  # noqa: E402
from vrcat.review import accept, pending  # noqa: E402
from vrcat.review import text as review_text  # noqa: E402
from vrcat.sources import SOURCES, http_from_environment, today  # noqa: E402
from vrcat.store import Layout, dumps, load, write  # noqa: E402


def command_refresh(args, layout):
    reports = refresh(layout, http_from_environment(), args.source, allow_shrink=args.allow_shrink)
    for report in reports:
        line = f'{report["source"]}: {report["status"]} ({report.get("records", 0)} records, previously {report.get("previous", 0)})'
        if report.get('error'):
            line += f' - {report["error"]}'
        print(line)
        for warning in (report.get('warnings') or [])[:20]:
            print(f'  warning: {warning}')
    if args.report:
        Path(args.report).write_text(dumps(reports), encoding='utf-8')
    return 0 if any(r['status'] != 'failed' for r in reports) else 1


def command_build(args, layout):
    try:
        catalogue = build(layout)
    except BuildError as error:
        print(f'build failed: {error}', file=sys.stderr)
        return 1
    if args.check:
        current = layout.catalogue.read_text(encoding='utf-8') if layout.catalogue.exists() else ''
        if current != dumps(catalogue):
            print('catalogue.json is out of date: run catalogue/vrcat.py build', file=sys.stderr)
            return 1
        print('catalogue.json is up to date')
        return 0
    changed = write(layout.catalogue, catalogue)
    print(f'{"wrote" if changed else "unchanged"} {layout.catalogue} '
          f'({len(catalogue["games"])} games, {len(catalogue["implementations"])} implementations, '
          f'{len(catalogue["compatibility"])} compatibility records)')
    return 0


def command_validate(args, layout):
    schemas, problems = SchemaStore(layout.schema), []
    checks = [(p, 'game.schema.json') for p in sorted(layout.games.glob('*.json'))]
    checks += [(p, 'compatibility.schema.json') for p in sorted(layout.compatibility.glob('*/*.json'))]
    checks += [(layout.source(s), 'source.schema.json') for s in SOURCES if layout.source(s).exists()]
    if layout.overrides.exists():
        checks.append((layout.overrides, 'overrides.schema.json'))
    if layout.catalogue.exists():
        checks.append((layout.catalogue, 'catalogue.schema.json'))
    for path, schema in checks:
        try:
            errors = schemas.validate(load(path), schema)
        except json.JSONDecodeError as error:
            errors = [f'not JSON: {error}']
        problems += [f'{path.relative_to(layout.root)}: {e}' for e in errors]
    try:
        build(layout)
    except BuildError as error:
        problems.append(f'build: {error}')
    print('\n'.join(problems) if problems else f'{len(checks)} files valid')
    return 1 if problems else 0


def command_diff(args, layout):
    old = load(args.old)
    new = load(args.new) if args.new else load(layout.catalogue)
    result = diff(old, new)
    print(dumps(result) if args.json else markdown(result, old, new), end='')
    if args.exit_code:
        # Like git diff --exit-code: 1 when something substantive changed.
        return 1 if result['meaningful'] else 0
    return 0


def command_match(args, layout):
    library = load(args.library)
    errors = SchemaStore(layout.schema).validate(library, 'library.schema.json')
    if errors:
        print('library: ' + '; '.join(errors[:5]), file=sys.stderr)
        return 1
    catalogue = load(args.catalogue) if args.catalogue else load(layout.catalogue)
    filters = {name: getattr(args, name) for name in FILTERS}
    result = match(catalogue, library, filters)
    print(dumps(result) if args.json else text(result), end='')
    return 0


def command_import_results(args, layout):
    folder = args.folder or default_folder()
    if args.folder is None and not folder.exists():
        print(f'no results recorded in the app yet ({folder})')
        return 0
    try:
        report = import_results(layout, folder, dry_run=args.dry_run)
    except FileNotFoundError as error:
        print(error, file=sys.stderr)
        return 1
    if not report:
        print(f'no results in {folder}')
        return 0
    for entry in report:
        line = f'{entry["action"]:9} {entry.get("record") or entry["file"]}'
        if entry.get('reason'):
            line += f' - {entry["reason"]}'
        print(line)
    changed = [e for e in report if e['action'] in ('imported', 'updated')]
    if changed and not args.dry_run:
        print('Run catalogue/vrcat.py build, then review the changes in a pull request.')
    return 1 if any(e['action'] == 'rejected' for e in report) else 0


def command_pointer(args, layout):
    try:
        value = pointer(layout)
    except (ValueError, OSError) as error:
        print(f'pointer: {error}', file=sys.stderr)
        return 1
    out = Path(args.out) / 'catalogue' / 'latest.json'
    write(out, value)
    print(f'wrote {out} ({value["commit"][:7]}, {value["date"]})')
    return 0


def command_review(args, layout):
    if not layout.catalogue.exists():
        print('no catalogue.json: run catalogue/vrcat.py build first', file=sys.stderr)
        return 1
    if args.action == 'accept':
        if not args.keys and not args.all_same_name:
            print('name the ports to accept, or pass --all-same-name', file=sys.stderr)
            return 1
        try:
            report = accept(layout, args.keys, all_same_name=args.all_same_name, today=today())
        except ValueError as error:
            print(f'review: {error}', file=sys.stderr)
            return 1
        for line in report:
            print(line)
        if report:
            print(f'Wrote {len(report)} overrides to curated/overrides.json. Check them with git diff, '
                  'then run catalogue/vrcat.py build.')
        return 0
    items = pending(layout)
    print(dumps(items) if args.json else review_text(items), end='')
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', type=Path, default=Layout().root, help='catalogue folder (default: this one)')
    commands = parser.add_subparsers(dest='command', required=True)
    p = commands.add_parser('refresh', help='fetch upstream sources into sources/*.json')
    p.add_argument('--source', action='append', choices=sorted(SOURCES))
    p.add_argument('--allow-shrink', action='store_true', help='accept a source that lost more than 20%% of its records')
    p.add_argument('--report', help='write the per-source report as JSON')
    p = commands.add_parser('build', help='merge curated data, overrides, sources and results into catalogue.json')
    p.add_argument('--check', action='store_true', help='fail if catalogue.json is not what build would write')
    commands.add_parser('validate', help='check every catalogue file against its schema')
    p = commands.add_parser('diff', help='summarise changes between two catalogues')
    p.add_argument('old', type=Path)
    p.add_argument('new', type=Path, nargs='?')
    p.add_argument('--json', action='store_true')
    p.add_argument('--exit-code', action='store_true',
                   help='exit 1 when games, implementations, compatibility, unresolved records or '
                        'conflicts changed; 0 when only revisions, releases or provenance moved')
    p = commands.add_parser('match', help='list VR routes for the games in a library export')
    p.add_argument('library', type=Path)
    p.add_argument('--catalogue', type=Path)
    p.add_argument('--json', action='store_true')
    p.add_argument('--type', action='append', choices=['native', 'dedicated_mod', 'uevr', 'engine_replacement', 'generic_injector', 'other'])
    p.add_argument('--status', action='append', choices=['untested', 'blocked', 'launches', 'vr_functional', 'playable', 'verified', 'regression'])
    p.add_argument('--graphics-api', dest='graphics_api', action='append')
    p.add_argument('--xr-api', dest='xr_api', action='append', choices=['openxr', 'openvr', 'oculus', 'other'])
    p.add_argument('--motion-controls', dest='motion_controls', action='append', choices=['yes', 'no', 'partial', 'unknown'])
    p.add_argument('--architecture', action='append', choices=['x86', 'x86_64', 'arm64', 'arm64ec', 'universal', 'unknown'])
    p = commands.add_parser('import-results', help='copy results recorded in the app into compatibility/')
    p.add_argument('folder', type=Path, nargs='?',
                   help='the app\'s results folder (default: ~/Library/Application Support/Threshold XR/VR Catalogue/Results)')
    p.add_argument('--dry-run', action='store_true', help='check and report without copying anything')
    p = commands.add_parser('pointer', help='write catalogue/latest.json, the pointer the app checks, into a folder for GitHub Pages')
    p.add_argument('out', type=Path)
    p = commands.add_parser('review', help='list awesome-flat2vr ports waiting to be matched to a game, or accept matches')
    p.add_argument('action', nargs='?', choices=['list', 'accept'], default='list')
    p.add_argument('keys', nargs='*', help='for accept: KEY (the same-name game), KEY=GAME, KEY=APPID or KEY=exclude')
    p.add_argument('--all-same-name', action='store_true', help='for accept: every port whose game has the same name as a catalogue game')
    p.add_argument('--json', action='store_true')
    args, extra = parser.parse_known_args(argv)
    if extra and args.command == 'review' and not any(e.startswith('-') for e in extra):
        args.keys += extra   # keys given after --all-same-name
    elif extra:
        parser.error(f'unrecognized arguments: {" ".join(extra)}')
    layout = Layout(args.root)
    return {'refresh': command_refresh, 'build': command_build, 'validate': command_validate,
            'diff': command_diff, 'match': command_match, 'import-results': command_import_results,
            'pointer': command_pointer, 'review': command_review}[args.command](args, layout)


if __name__ == '__main__':
    sys.exit(main())
