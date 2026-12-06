#!/usr/bin/env python3
"""Pin downloaded release manifests into an importable Threshold XR stack."""
import argparse
import datetime
import json
from pathlib import Path
from package import REPOSITORIES, TOKEN, digest

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--id', required=True)
parser.add_argument('--channel', choices=['experimental', 'stable'], default='experimental')
parser.add_argument('--evidence', help='Recorded hardware evidence required for a stable stack')
parser.add_argument('--min-crossover', help='Oldest supported CrossOver build for Steam Play, e.g. 26.3.0.39832')
parser.add_argument('--min-notproton', help='Oldest supported NotProton version, e.g. 1.2.8')
parser.add_argument('--tested-crossover', nargs=2, action='append', default=[], metavar=('BUILD', 'NOTPROTON'),
                    help='A CrossOver build and NotProton version tested with this stack (repeatable)')
parser.add_argument('--tested-wine', action='append', default=[], metavar='VERSION',
                    help='An open-source Wine version tested with this stack (repeatable)')
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('manifests', nargs='+', type=Path)
args = parser.parse_args()
if not TOKEN.fullmatch(args.id) or (args.channel == 'stable' and not args.evidence):
    parser.error('Use a safe stack ID and supply --evidence for stable stacks')
pins = []
seen = set()
for path in args.manifests:
    manifest = json.loads(path.read_text())
    component, version = manifest['component'], manifest['version']
    if (manifest['schema'] != 'threshold-xr/release-1' or component in seen or
            REPOSITORIES.get(component) != manifest['repository'] or not TOKEN.fullmatch(version)):
        parser.error(f'Invalid, duplicate or unsupported manifest: {path}')
    seen.add(component)
    pins.append(dict(component=component, repository=manifest['repository'], tag='threshold-' + version,
                     manifest_sha256=digest(path)))
stack = dict(schema='threshold-xr/stack-1', id=args.id, channel=args.channel,
             releases=sorted(pins, key=lambda p: p['component']))
windows = [args.min_crossover, args.min_notproton] + args.tested_crossover + args.tested_wine
if any(windows):
    versions = [v for v in [args.min_crossover, args.min_notproton] if v]
    versions += [v for pair in args.tested_crossover for v in pair] + args.tested_wine
    if not all(TOKEN.fullmatch(v) for v in versions):
        parser.error('Use plain version strings for Windows compatibility')
    minimum = {k: v for k, v in [('crossover', args.min_crossover), ('notproton', args.min_notproton)] if v}
    tested = [dict(runner='crossover', version=b, notproton=n) for b, n in args.tested_crossover]
    tested += [dict(runner='wine', version=v) for v in args.tested_wine]
    stack['windows'] = dict(minimum=minimum, tested=tested)
if args.evidence:
    stack['verified'] = {'evidence': args.evidence, 'date': datetime.date.today().isoformat()}
args.output.write_text(json.dumps(stack, indent=2) + '\n')
print(args.output)
