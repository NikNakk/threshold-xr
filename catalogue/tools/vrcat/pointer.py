"""The pointer the app reads to find the latest catalogue (published on GitHub Pages).

It names the commit that last changed catalogue.json, with the file's SHA-256 and size.
The app downloads catalogue.json at that commit from raw.githubusercontent.com and uses
it only if the hash and size match, so the pointer cannot substitute other content.
"""
from __future__ import annotations

import hashlib
import subprocess
from pathlib import Path

from .store import Layout, load

POINTER = 'threshold-xr/vr-catalogue-pointer-1'


def git(root: Path, *args: str) -> str:
    return subprocess.run(['git', '-C', str(root), *args], check=True, capture_output=True, text=True).stdout.strip()


def pointer(layout: Layout) -> dict:
    path = layout.catalogue
    repo = Path(git(layout.root, 'rev-parse', '--show-toplevel'))
    relative = path.resolve().relative_to(repo.resolve()).as_posix()
    if git(repo, 'status', '--porcelain', '--', relative):
        raise ValueError(f'{relative} has uncommitted changes')
    commit, date = git(repo, 'log', '-1', '--format=%H %cI', '--', relative).split(' ')
    data = path.read_bytes()
    if git(repo, 'show', f'{commit}:{relative}') != data.decode('utf-8').rstrip('\n'):
        raise ValueError(f'{relative} differs from its last commit')
    return {
        'schema': POINTER,
        'catalogue_schema': load(path)['schema'],
        'path': relative,
        'commit': commit,
        'date': date,
        'sha256': hashlib.sha256(data).hexdigest(),
        'bytes': len(data),
    }
