#!/usr/bin/env python3
"""Fast-forward only the recorded review branches, refusing concurrent remote edits."""
import argparse
import json
from pathlib import Path
import subprocess
import urllib.parse

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--component', action='append', required=True)
parser.add_argument('--publish', action='store_true')
parser.add_argument('--source', type=Path, default=Path('build/release-forks'))
parser.add_argument('--message', help="Commit message; for kosmickrisp it must be the user's own words")
parser.add_argument('--rebase', metavar='COMMIT', help='Move onto this commit of the recorded base branch with a merge, never a force-push')
args = parser.parse_args()
path = Path(__file__).resolve().parent / 'rollout.json'
records = json.loads(path.read_text())


def api(endpoint, payload=None, method=None):
    command = ['gh', 'api', endpoint]
    if payload is not None:
        command += ['--method', method or 'POST', '--input', '-']
    result = subprocess.run(command, input=json.dumps(payload) if payload is not None else None,
                            check=True, capture_output=True, text=True, timeout=60)
    return json.loads(result.stdout)


for component in args.component:
    record = records[component]
    endpoint = 'repos/' + record['repository']
    ref = '/git/ref/heads/' + urllib.parse.quote(record['branch'], safe='')
    current = api(endpoint + ref)['object']['sha']
    if current != record['commit']:
        raise RuntimeError('Remote branch changed; inspect before updating: ' + record['repository'])
    files = sorted(p for p in (args.source / component).rglob('*') if p.is_file())
    base = None
    if args.rebase:
        base = api(endpoint + '/commits/' + urllib.parse.quote(args.rebase, safe=''))['sha']
        compare = api(endpoint + '/compare/' + base + '...' + urllib.parse.quote(record['base'], safe=''))
        if compare['behind_by']:
            raise RuntimeError(f"{base[:12]} is not on {record['base']}")
    print(record['repository'] + ': update ' + str(len(files)) + ' files from ' + current[:12]
          + (' onto ' + record['base'] + ' @ ' + base[:12] if base else ''), flush=True)
    if not args.publish:
        continue
    commit = api(endpoint + '/git/commits/' + (base or current))
    entries = [dict(path=str(p.relative_to(args.source / component)), mode='100755' if p.stat().st_mode & 0o111 else '100644', type='blob', content=p.read_text()) for p in files]
    tree = api(endpoint + '/git/trees', dict(base_tree=commit['tree']['sha'], tree=entries))
    if tree['sha'] == commit['tree']['sha'] and not base:
        print('No tree changes', flush=True)
        continue
    message = args.message or 'Fix release build dependencies and prepare managed launch integration'
    if component == 'kosmickrisp' and not args.message:
        raise ValueError("Mesa's policy needs the commit message in the user's own words: pass --message")
    new = api(endpoint + '/git/commits', dict(tree=tree['sha'], parents=[current] + ([base] if base else []), message=message + '\n\nGenerated-by: LLM'))
    # The new commit descends only from the leased head. A concurrent divergent
    # update makes this non-fast-forward PATCH fail; force is never used.
    api(endpoint + '/git/refs/heads/' + urllib.parse.quote(record['branch'], safe=''), dict(sha=new['sha'], force=False), 'PATCH')
    if 'ci' in record:
        record['previous_ci'] = record.pop('ci')
    record['commit'] = new['sha']
    if base:
        record['base_commit'] = base
    path.write_text(json.dumps(records,indent=2)+'\n')
    print(record['url'] + ' @ ' + new['sha'], flush=True)
