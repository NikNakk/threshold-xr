#!/usr/bin/env python3
"""Verify the reviewed desktop payload and compare it with the release ZIP."""
import argparse
import hashlib
from pathlib import Path, PurePosixPath
import stat
import sys
import zipfile

from package import excluded_from_distribution, public_distribution_policy


APP = 'Threshold XR.app'


def digest(stream):
    value = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        value.update(block)
    return value.hexdigest()


def audit(bundle, archive):
    policy = public_distribution_policy()
    required = set(policy['desktop_required_files'])
    allowed = required | set(policy['desktop_optional_files'])
    directories = {str(parent) for name in allowed for parent in PurePosixPath(name).parents}
    files = {}

    if bundle.name != APP or bundle.is_symlink() or not bundle.is_dir():
        raise ValueError(f'Expected a regular {APP} bundle directory.')
    for path in bundle.rglob('*'):
        relative = path.relative_to(bundle)
        name = relative.as_posix()
        if excluded_from_distribution(relative, policy):
            raise ValueError(f'Excluded from public release: {name}')
        if path.is_symlink() or (path.is_dir() and name not in directories):
            raise ValueError(f'Unexpected bundle entry: {name}')
        if path.is_dir():
            continue
        if name not in allowed or not path.is_file():
            raise ValueError(f'Unexpected bundle file: {name}')
        with path.open('rb') as stream:
            files[name] = digest(stream)
    if required - files.keys():
        raise ValueError(f'Missing bundle files: {", ".join(sorted(required - files.keys()))}')

    with zipfile.ZipFile(archive) as contents:
        seen = set()
        for entry in contents.infolist():
            raw = entry.filename
            pieces = raw.removesuffix('/').split('/')
            if raw != entry.orig_filename or pieces[0] != APP or any(not part or part in ('.', '..') for part in pieces):
                raise ValueError(f'Invalid archive path: {raw!r}')
            name = '/'.join(pieces[1:]) or '.'
            folded = name.casefold()
            if folded in seen:
                raise ValueError(f'Duplicate archive entry: {raw!r}')
            seen.add(folded)
            mode = stat.S_IFMT(entry.external_attr >> 16)
            if entry.is_dir():
                if name not in directories or mode not in (0, stat.S_IFDIR):
                    raise ValueError(f'Unexpected archive directory: {raw!r}')
                continue
            if name not in files or mode not in (0, stat.S_IFREG):
                raise ValueError(f'Unexpected archive file: {raw!r}')
            with contents.open(entry) as stream:
                if digest(stream) != files[name]:
                    raise ValueError(f'Archive file differs from the reviewed bundle: {name}')
        missing = sorted(name for name in files if name.casefold() not in seen)
        if missing:
            raise ValueError(f'Missing archive files: {", ".join(missing)}')

    with archive.open('rb') as stream:
        return len(files), digest(stream)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('archive', type=Path)
    args = parser.parse_args()
    try:
        count, checksum = audit(args.bundle, args.archive)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        parser.exit(1, f'{error}\n')
    print(f'Verified {count} bundle files in {args.archive.name}')
    print(f'SHA-256 {checksum}')


if __name__ == '__main__':
    main()
