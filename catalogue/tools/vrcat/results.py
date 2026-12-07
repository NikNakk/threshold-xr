"""Bring compatibility results recorded in the Threshold XR app into the catalogue.

The app saves each result as `<folder>/<game>/<id>.json` in the compatibility schema.
Each file is read as data only: it must be JSON that passes the schema, be filed under
its own game and id, and leave the catalogue buildable (a known game and implementation).
Files that pass are copied into compatibility/ for review in a pull request; nothing is
committed, merged or sent anywhere.
"""
from __future__ import annotations

import json
from pathlib import Path

from .build import BuildError, build
from .jsonschema import SchemaStore
from .store import Layout, dumps, load, write

#: Where the app keeps results, below the user's home folder.
APP_RESULTS = Path('Library/Application Support/Threshold XR/VR Catalogue/Results')
#: A result is a few kilobytes; anything far larger is not one.
MAX_BYTES = 256 * 1024


def default_folder() -> Path:
    return Path.home() / APP_RESULTS


def import_results(layout: Layout, folder: Path, dry_run: bool = False) -> list[dict]:
    """Returns one entry per file: {'file', 'record', 'action', 'reason'?}, where action is
    imported, updated, unchanged or rejected."""
    folder = Path(folder)
    if not folder.is_dir():
        raise FileNotFoundError(f'{folder} is not a folder')
    schemas = SchemaStore(layout.schema)
    report, accepted = [], []
    for path in sorted(folder.glob('*/*.json')):
        entry = {'file': str(path.relative_to(folder))}
        report.append(entry)
        problem = None
        record = None
        if path.is_symlink() or not path.is_file():
            problem = 'not a regular file'
        elif path.stat().st_size > MAX_BYTES:
            problem = 'too large to be a result'
        else:
            try:
                record = load(path)
            except (json.JSONDecodeError, UnicodeDecodeError) as error:
                problem = f'not JSON: {error}'
        if record is not None and problem is None:
            errors = schemas.validate(record, 'compatibility.schema.json')
            if errors:
                problem = '; '.join(errors[:3])
            elif path.parent.name != record['game'] or path.stem != record['id']:
                problem = 'must be filed as <game>/<id>.json'
        if problem:
            entry.update(action='rejected', reason=problem)
            continue
        entry['record'] = f'{record["game"]}/{record["id"]}'
        destination = layout.compatibility / record['game'] / f'{record["id"]}.json'
        if destination.exists():
            entry['action'] = 'unchanged' if destination.read_text(encoding='utf-8') == dumps(record) else 'updated'
        else:
            entry['action'] = 'imported'
        if entry['action'] != 'unchanged':
            accepted.append((entry, destination, record))

    if dry_run or not accepted:
        return report
    # Write, then build: the build's own checks (known game and implementation, unique
    # ids) decide. A record that breaks the build is put back the way it was.
    for entry, destination, record in accepted:
        previous = destination.read_text(encoding='utf-8') if destination.exists() else None
        write(destination, record)
        try:
            build(layout)
        except BuildError as error:
            if previous is None:
                destination.unlink()
                if not any(destination.parent.iterdir()):
                    destination.parent.rmdir()
            else:
                destination.write_text(previous, encoding='utf-8')
            entry.update(action='rejected', reason=str(error))
    return report
