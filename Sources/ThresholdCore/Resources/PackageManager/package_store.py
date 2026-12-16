# SPDX-License-Identifier: MIT
"""Local, content-addressed runtime packages. Build workspaces and game data are external."""
from contextlib import contextmanager
import ctypes
from datetime import datetime, timezone
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile

TOKEN = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,100}\Z')
DIGEST = re.compile(r'[0-9a-f]{64}\Z')
DEFAULT_ROOT = Path.home() / 'Library/Application Support/Threshold XR/LocalPackages'
DEFAULT_SELECTION = Path.home() / 'Library/Application Support/Threshold XR/selected-launch-stack.json'
STORE_SCHEMA = 'threshold-runtime/local-package-store-1'
# Libraries an app process must load exactly once. Packages link the stack's copy instead of
# freezing their own: two Vulkan loaders in one process are two dispatchers, and handles made
# through one are invalid in the other.
SHARED_PACKAGES = ('vulkan-loader',)
VULKAN_LOADER = re.compile(r'(?:[0-9a-f]{16}-)?libvulkan\.1(?:\.\d+)*\.dylib\Z')


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def digest_file(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def read_json(path):
    return json.loads(Path(path).read_text())


def check_store(root, *, create=False):
    root = Path(root)
    marker = root / 'store.json'
    if not marker.exists() and create:
        root.mkdir(parents=True, exist_ok=True)
        if any(p.name not in ('.mutation.lock', '.usage.lock') for p in root.iterdir()):
            raise ValueError('Refusing to adopt a nonempty directory as a package store')
        atomic_json(marker, {'schema': STORE_SCHEMA})
    if not marker.is_file() or marker.is_symlink() or read_json(marker).get('schema') != STORE_SCHEMA:
        raise ValueError('Not a Threshold Runtime local package store')


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.' + path.name, dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, indent=2, sort_keys=True)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
            os.fchmod(stream.fileno(), 0o644)
        os.replace(temporary, path)
    finally:
        if Path(temporary).exists():
            Path(temporary).unlink()


def relative(value):
    p = Path(value)
    if p.is_absolute() or '..' in p.parts or '\\' in value or not p.parts:
        raise ValueError(f'Unsafe package path: {value}')
    return p


def immutable_copy(source, destination):
    """Copy-on-write when supported; never link mutable build inputs by inode."""
    source, destination = Path(source), Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    if platform.system() == 'Darwin':
        clone = getattr(ctypes.CDLL(None), 'clonefile', None)
        if clone:
            clone.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32)
            clone.restype = ctypes.c_int
            if clone(os.fsencode(source), os.fsencode(destination), 0) == 0:
                return
    shutil.copyfile(source, destination)


def command(*args, cwd=None):
    return subprocess.check_output(args, text=True, cwd=cwd, stderr=subprocess.PIPE).strip()


@contextmanager
def store_lock(root, *, usage=False, exclusive=False, nonblocking=False):
    root = Path(root)
    root.mkdir(parents=True, exist_ok=True)
    path = root / ('.usage.lock' if usage else '.mutation.lock')
    mode = 'r' if usage and not exclusive and path.exists() else 'a'
    with path.open(mode) as stream:
        operation = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        if nonblocking:
            operation |= fcntl.LOCK_NB
        try:
            fcntl.flock(stream.fileno(), operation)
        except BlockingIOError as error:
            raise ValueError('Package store is in use; prune after the running launch exits.') from error
        try:
            yield
        finally:
            fcntl.flock(stream.fileno(), fcntl.LOCK_UN)


def source_state(root, checkout):
    """Observed source state, explicitly not a retroactive build attestation."""
    checkout = Path(checkout).resolve()
    commit = command('git', '-C', str(checkout), 'rev-parse', 'HEAD')
    patch = subprocess.check_output(['git', '-C', str(checkout), 'diff', '--binary', 'HEAD', '--'], text=True)
    files = {}
    extensions = {'.c', '.h', '.m', '.mm', '.S', '.py', '.mk', '.patch', '.swift', '.cpp', '.cc', '.hpp', '.glsl'}
    untracked = subprocess.check_output(['git', '-C', str(checkout), 'ls-files', '--others', '--exclude-standard', '-z'])
    for name in os.fsdecode(untracked).split('\0'):
        if not name:
            continue
        p = checkout / name
        if p.is_file() and not p.is_symlink() and (p.suffix in extensions or p.name in ('Makefile', 'CMakeLists.txt')):
            files[name] = p.read_text()
    value = {'commit': commit, 'patch': patch, 'untracked_sources': files}
    identity = hashlib.sha256(canonical(value)).hexdigest()
    target = Path(root) / 'source-states' / (identity + '.json.gz')
    if not target.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(gzip.compress(canonical(value), mtime=0))
    return {'checkout': str(checkout), 'commit': commit, 'dirty': bool(patch or files),
            'source_state_sha256': identity, 'provenance_kind': 'observed-at-snapshot'}


def macho(path):
    with Path(path).open('rb') as stream:
        return stream.read(4) in (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca')


def shared_libraries(root, references):
    """Source digest -> the shared package file a dependency on that source must link."""
    shared = {}
    for name in SHARED_PACKAGES:
        if name not in references:
            continue
        value = package_manifest(root, name, references[name])
        payload = package_directory(root, name, references[name]['id']) / 'payload'
        for destination, source in value['inputs'].items():
            shared[source['sha256']] = {'name': name, 'id': value['id'], 'path': payload / relative(destination)}
    return shared


def thin_macho(path, architecture):
    if architecture and platform.system() == 'Darwin' and macho(path):
        architectures = command('lipo', '-archs', str(path)).split()
        if architecture not in architectures:
            raise ValueError(f'{path.name} has no {architecture} slice.')
        if len(architectures) > 1:
            with tempfile.TemporaryDirectory(dir=path.parent) as temporary:
                single = Path(temporary) / path.name
                command('lipo', '-thin', architecture, str(path), '-output', str(single))
                single.chmod(path.stat().st_mode & 0o777)
                os.replace(single, path)


def same_loader(source, packaged):
    """Whether a dylib is the packaged one under another name.

    Releases may ship a dependency twice under different names, such as Homebrew's
    libvulkan.1.dylib for clients beside the libvulkan.1.4.363.dylib their binaries link.
    The copy gets the install name and ad hoc signature relocate() gave the packaged file.
    """
    packaged = Path(packaged)
    with tempfile.TemporaryDirectory() as temporary:
        copy = Path(temporary) / packaged.name
        shutil.copyfile(source, copy)
        command('install_name_tool', '-id', '@rpath/' + packaged.name, str(copy))
        command('codesign', '--force', '--sign', '-', '--timestamp=none',
                '--preserve-metadata=entitlements,requirements,flags', str(copy))
        return digest_file(copy) == digest_file(packaged)


def relocate(payload, originals, shared=None, architecture=None):
    """Freeze transitive non-system dylibs; resolve against original load commands.

    A dependency on a shared library links the stack's package copy instead. Staging and final
    package directories sit at the same depth, so the relative link holds after the rename.
    Returns the shared packages linked, by name and identity.
    """
    shared = shared or {}
    links = {}
    if platform.system() != 'Darwin':
        return links
    queue = [(p, src) for p, src in originals.items() if macho(p)]
    resolved = {str(src.resolve()): p for p, src in originals.items()}
    linked_paths = {str(link['path'].resolve()) for link in shared.values()}
    processed = []
    while queue:
        binary, original = queue.pop(0)
        otool = ['otool'] + (['-arch', architecture] if architecture else [])
        lines = command(*otool, '-l', str(original)).splitlines()
        rpaths = [lines[i + 2].strip().split('path ', 1)[1].rsplit(' (offset', 1)[0]
                  for i, line in enumerate(lines) if line.strip() == 'cmd LC_RPATH']
        ids = command(*otool, '-D', str(original)).splitlines()[1:]
        deps = [line.strip().split(' (compatibility', 1)[0]
                for line in command(*otool, '-L', str(original)).splitlines()[1:]]
        for dependency in deps:
            if dependency in ids or dependency.startswith(('/usr/lib/', '/System/Library/')):
                continue
            expanded = dependency.replace('@loader_path', str(original.parent))
            candidates = [Path(expanded)]
            if dependency.startswith('@rpath/'):
                suffix = dependency[len('@rpath/'):]
                candidates = [Path(r.replace('@loader_path', str(original.parent))) / suffix for r in rpaths]
                candidates += [src for src in originals.values() if src.name == Path(suffix).name]
            source = next((p.resolve() for p in candidates if p.is_file()), None)
            if source is None or '.framework/' in str(source):
                raise ValueError(f'Cannot freeze dependency {dependency} of {original}')
            target = resolved.get(str(source))
            if target is None and digest_file(source) in shared:
                link = shared[digest_file(source)]
                links[link['name']] = link['id']
                target = link['path']
            elif target is None and shared and VULKAN_LOADER.fullmatch(source.name):
                link = next((link for link in shared.values() if link['name'] == 'vulkan-loader' and
                             same_loader(source, link['path'])), None)
                if link is None:
                    raise ValueError(f'{original.name} links a Vulkan loader ({source}) that is not the stack\'s '
                                     'vulkan-loader package; snapshot that loader as vulkan-loader')
                links[link['name']] = link['id']
                target = link['path']
            elif target is None:
                sha = digest_file(source)
                target = payload / 'lib' / (sha[:16] + '-' + source.name)
                if not target.exists():
                    immutable_copy(source, target)
                    target.chmod(0o755)
                    thin_macho(target, architecture)
                    originals[target] = source
                    queue.append((target, source))
                resolved[str(source)] = target
            new_path = '@loader_path/' + os.path.relpath(target, binary.parent)
            command('install_name_tool', '-change', dependency, new_path, str(binary))
        if ids:
            command('install_name_tool', '-id', '@rpath/' + binary.name, str(binary))
        for rpath in set(rpaths):
            if rpath.startswith('/'):
                command('install_name_tool', '-delete_rpath', rpath, str(binary))
        processed.append(binary)
    for binary in processed:
        command('codesign', '--force', '--sign', '-', '--timestamp=none',
                '--preserve-metadata=entitlements,requirements,flags', str(binary))
        command('codesign', '--verify', str(binary))
        for line in command('otool', '-L', str(binary)).splitlines()[1:]:
            dep = line.strip().split(' (compatibility', 1)[0]
            if dep.startswith(('/usr/lib/', '/System/Library/')) or dep == '@rpath/' + binary.name:
                continue
            target = Path(dep.replace('@loader_path', str(binary.parent))).resolve()
            inside = target.is_relative_to(payload.resolve()) or str(target) in linked_paths
            if not inside or not target.is_file():
                raise ValueError(f'Package retains an external dependency: {dep}')
    return links


def inventory(payload):
    result = {}
    for path in sorted(payload.rglob('*')):
        if path.is_symlink():
            raise ValueError(f'Package contains a symlink: {path}')
        if path.is_file():
            result[str(path.relative_to(payload))] = {'sha256': digest_file(path), 'bytes': path.stat().st_size,
                                                       'executable': bool(path.stat().st_mode & 0o111)}
        elif not path.is_dir():
            raise ValueError(f'Unsupported package entry: {path}')
    return result


def package_directory(root, name, identity):
    if not TOKEN.fullmatch(name) or not DIGEST.fullmatch(identity):
        raise ValueError('Invalid package identity')
    path = Path(root) / 'packages' / name / identity
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError('Package directory must not be a symlink')
    return path


def package_manifest(root, name, ref, *, verify=True):
    directory = package_directory(root, name, ref['id'])
    manifest_path = directory / 'package.json'
    if digest_file(manifest_path) != ref['manifest_sha256']:
        raise ValueError(f'Package manifest changed: {name} {ref["id"]}')
    value = read_json(manifest_path)
    if value['schema'] != 'threshold-runtime/package-1' or value['name'] != name or value['id'] != ref['id']:
        raise ValueError('Package manifest identity mismatch')
    if verify and inventory(directory / 'payload') != value['files']:
        raise ValueError(f'Package payload changed: {name} {ref["id"]}')
    return value


def snapshot_package(root, spec, shared=None, *, relocate_macho=True, architecture=None):
    name = spec['name']
    if not TOKEN.fullmatch(name):
        raise ValueError('Invalid package name')
    parent = Path(root) / 'packages' / name
    parent.mkdir(parents=True, exist_ok=True)
    temporary = Path(tempfile.mkdtemp(prefix='.stage-', dir=parent))
    payload = temporary / 'payload'
    payload.mkdir()
    try:
        originals = {}
        inputs = {}
        for destination, source in spec.get('files', {}).items():
            source = Path(source).expanduser().resolve()
            target = payload / relative(destination)
            before = digest_file(source)
            immutable_copy(source, target)
            if digest_file(target) != before or digest_file(source) != before:
                raise ValueError(f'Build artifact changed while snapshotting: {source}')
            target.chmod(0o755 if source.stat().st_mode & 0o111 else 0o644)
            thin_macho(target, architecture)
            originals[target] = source
            inputs[destination] = {'path': str(source), 'sha256': before}
        for destination, value in spec.get('generated_json', {}).items():
            target = payload / relative(destination)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')
        links = relocate(payload, originals, shared, architecture) if relocate_macho else {}
        files = inventory(payload)
        if not files:
            raise ValueError('Empty package')
        bindings = spec.get('bindings', {})
        for group, slots in bindings.items():
            if group not in ('common', 'android', 'linux') or not isinstance(slots, dict):
                raise ValueError('Invalid package binding group')
            for entry in slots.values():
                path = payload if entry == '.' else payload / relative(entry)
                if not path.exists():
                    raise ValueError(f'Missing package entrypoint: {entry}')
        identity_data = {'files': files, 'bindings': bindings, 'provides': spec.get('provides', {})}
        if links:
            identity_data['links'] = dict(sorted(links.items()))
        identity = hashlib.sha256(canonical(identity_data)).hexdigest()
        final = package_directory(root, name, identity)
        if not final.exists():
            provenance = [source_state(root, source) for source in spec.get('sources', [])]
            value = {'schema': 'threshold-runtime/package-1', 'name': name, 'id': identity,
                     **identity_data, 'inputs': inputs, 'sources': provenance,
                     'build': spec.get('build', {}), 'platform': platform.platform(),
                     'created': datetime.now(timezone.utc).isoformat()}
            atomic_json(temporary / 'package.json', value)
            (temporary / 'package.json').chmod(0o444)
            # Internal records preserve provenance even after payload retention expires.
            atomic_json(Path(root) / 'records' / name / (identity + '.json'), value)
            for path in payload.rglob('*'):
                if path.is_file():
                    path.chmod(0o555 if path.stat().st_mode & 0o111 else 0o444)
            os.rename(temporary, final)
        ref = {'id': identity, 'manifest_sha256': digest_file(final / 'package.json')}
        package_manifest(root, name, ref)
        return ref
    finally:
        if temporary.exists():
            shutil.rmtree(temporary)


def snapshot_specs(root, specs, references):
    """Snapshot shared packages first so the rest link them rather than freeze copies."""
    for spec in sorted(specs, key=lambda s: s['name'] not in SHARED_PACKAGES):
        references[spec['name']] = snapshot_package(root, spec, shared_libraries(root, references))


def export_stack(root, references, *, tag, label=None):
    root = Path(root).resolve()
    common, guests, provenance = {}, {'android': {}, 'linux': {}}, []
    service_snapshot = None
    framework_runner = None
    loaders = []
    for name, ref in sorted(references.items()):
        value = package_manifest(root, name, ref)
        payload = package_directory(root, name, ref['id']) / 'payload'
        if value['provides'].get('build_tag') and value['provides']['build_tag'] != tag:
            raise ValueError('Monado package build tag differs from the stack; service/client rollback must be coordinated')
        runner_entry = value['provides'].get('framework_runner_entry')
        if runner_entry:
            framework_runner = str(payload / relative(runner_entry))
            if not Path(framework_runner).is_file() or not os.access(framework_runner, os.X_OK):
                raise ValueError('Native runtime package is missing its executable runner')
        service_entry = value['provides'].get('service_entry')
        if service_entry:
            service_snapshot = {'path': str(payload / relative(service_entry)),
                                'sha256': value['files'][service_entry]['sha256'],
                                'source_sha256': value['inputs'][service_entry]['sha256']}
        for group, slots in value['bindings'].items():
            target = common if group == 'common' else guests[group]
            for slot, path in slots.items():
                if slot in target:
                    raise ValueError(f'Multiple packages provide {group}.{slot}')
                target[slot] = str(payload if path == '.' else payload / path)
        for linked, identity in value.get('links', {}).items():
            selected = references.get(linked, {}).get('id')
            if selected != identity:
                raise ValueError(f'{name} links {linked} {identity[:12]}, but the stack selects '
                                 f'{selected[:12] if selected else "none"}; snapshot them together')
        loaders.extend(str(payload / relative(f)) for f in value['files'] if VULKAN_LOADER.fullmatch(Path(f).name))
        provenance.append({'component': name, 'package_id': ref['id'], 'manifest_sha256': ref['manifest_sha256'],
                           'sources': value['sources'], 'build': value['build']})
    if len(loaders) > 1 or (loaders and loaders[0] != common.get('vulkan_loader')):
        raise ValueError('Stack carries more than one Vulkan loader, so an app process would get two '
                         'dispatchers; re-snapshot so every package links the vulkan-loader package: '
                         + ', '.join(loaders))
    runtime = common.get('monado_client_manifest')
    if not runtime:
        raise ValueError('Stack needs a Monado client manifest')
    # Every selected JSON entrypoint must resolve to bytes held by this stack.
    payloads = [package_directory(root, n, ref['id']) / 'payload' for n, ref in references.items()]
    for manifest, section, keys in [(runtime, 'runtime', ('library_path', 'MND_libmonado_path')),
                                     (common.get('kk_icd'), 'ICD', ('library_path',))]:
        if not manifest:
            continue
        details = read_json(manifest)[section]
        for key in keys:
            if key not in details:
                continue
            library = (Path(manifest).parent / details[key]).resolve()
            if not library.is_file() or not any(library.is_relative_to(p.resolve()) for p in payloads):
                raise ValueError('Package manifest refers to an external runtime library')

    identity = hashlib.sha256(canonical({'packages': references, 'monado_build_tag': tag})).hexdigest()
    return {'schema': 'threshold-xr/launch-stack-1', 'id': identity, 'label': label or identity[:12],
            'created': datetime.now(timezone.utc).isoformat(), 'package_store': str(root),
            'packages': references, 'monado_build_tag': tag,
            'native': {'components': common, 'guest_components': guests, 'runtime_json': runtime},
            'provenance': provenance, 'monado_service_snapshot': service_snapshot,
            **({'framework_runner': framework_runner} if framework_runner else {})}


def snapshot_stack(root, recipe, *, label=None, only=None, base=None):
    if recipe.get('schema', 'threshold-runtime/package-recipe-1') != 'threshold-runtime/package-recipe-1':
        raise ValueError('Unsupported package recipe schema')
    root = Path(root).expanduser().resolve()
    with store_lock(root, exclusive=True):
        check_store(root, create=True)
        references = {}
        tag = recipe['monado_build_tag']
        if only:
            previous = stack_at(root, base) if base else read_json(DEFAULT_SELECTION)
            if Path(previous.get('package_store', '')).resolve() != root:
                raise ValueError('Incremental snapshot needs a base stack from this package store')
            references.update(previous['packages'])
            if 'monado' not in only:
                tag = previous['monado_build_tag']
            missing = set(only) - {p['name'] for p in recipe['packages']}
            if missing:
                raise ValueError(f'Unknown recipe packages: {sorted(missing)}')
        names = [spec['name'] for spec in recipe['packages']]
        if len(set(names)) != len(names):
            raise ValueError('Duplicate package name')
        snapshot_specs(root, [s for s in recipe['packages'] if not only or s['name'] in only], references)
        value = export_stack(root, references, tag=tag, label=label)
        path = root / 'stacks' / (value['id'] + '.json')
        if not path.exists():
            atomic_json(path, value)
        return read_json(path)


def state(root):
    path = Path(root) / 'state.json'
    return read_json(path) if path.exists() else {'pins': {}, 'app_overrides': {}}


def stack_at(root, identity):
    identity = state(root)['pins'].get(identity, identity)
    if not DIGEST.fullmatch(identity):
        raise ValueError('Unknown stack or pin')
    return read_json(Path(root) / 'stacks' / (identity + '.json'))


def effective_local_build(value, profile):
    """Validate the immutable base, then apply the selected live build paths."""
    base = value['local_build_base']
    if value.get('resolved_profile'):
        if profile and profile != value['resolved_profile']:
            raise ValueError('Resolved stack belongs to another application')
        resolved = export_stack(Path(base['package_store']), value['packages'],
                                tag=base['monado_build_tag'])
    else:
        resolved = effective_stack(base, profile)

    def apply_paths(old, selected, target):
        for key, path in selected.items():
            if old.get(key) != path:
                target[key] = path

    original, selected, native = base['native'], value['native'], resolved['native']
    apply_paths(original['components'], selected['components'], native['components'])
    for guest, components in selected.get('guest_components', {}).items():
        apply_paths(original.get('guest_components', {}).get(guest, {}), components,
                    native.setdefault('guest_components', {}).setdefault(guest, {}))
    if selected['runtime_json'] != original['runtime_json']:
        native['runtime_json'] = selected['runtime_json']
    result = {**value, 'native': native, 'packages': resolved['packages'],
              'provenance': resolved['provenance']}
    if 'app_package_overrides' in resolved:
        result['app_package_overrides'] = resolved['app_package_overrides']
    if profile:
        result['resolved_profile'] = profile
    return result


def effective_stack(value, profile=None):
    if not value or not value.get('package_store'):
        return value
    if value.get('local_build_overrides'):
        return effective_local_build(value, profile)
    root = Path(value['package_store'])
    check_store(root)
    resolved = value.get('resolved_profile')
    if resolved and profile and resolved != profile:
        raise ValueError('Resolved stack belongs to another application')
    overrides = (state(root)['app_overrides'].get(profile, {}) if profile and not resolved else {})
    refs = dict(value['packages'])
    for name, override in overrides.items():
        if not override.get('reason'):
            raise ValueError('App package overrides need a reason')
        refs[name] = override['reference']
    exported = export_stack(root, refs, tag=value['monado_build_tag'], label=value.get('label'))
    # Require the saved path contract to match its immutable package pins.
    if not overrides and exported['native'] != value['native']:
        raise ValueError('Selected stack paths do not match package manifests')
    exported['id'] = value['id']
    exported['created'] = value['created']
    if value.get('_path'):
        exported['_path'] = value['_path']
    if overrides or value.get('app_package_overrides'):
        exported['app_package_overrides'] = overrides or value['app_package_overrides']
    if profile or resolved:
        exported['resolved_profile'] = profile or resolved
    # Preserve extension fields owned by other launch integrations.
    for key, item in value.items():
        if key not in exported and key not in ('resolved_profile', 'app_package_overrides'):
            exported[key] = item
    return exported


def embedded_tag(path):
    match = re.search(rb'v\d+\.\d+\.\d+(?:-\d+-g[0-9a-f]+)?(?:-dirty)?(?=\0)', Path(path).read_bytes())
    return match.group().decode() if match else None


def installed_service():
    import plistlib
    agent_path = Path.home() / 'Library/LaunchAgents/org.freedesktop.monado.service.plist'
    agent = plistlib.loads(agent_path.read_bytes())
    executable = agent.get('Program') or agent['ProgramArguments'][0]
    return {'tag': embedded_tag(executable), 'sha256': digest_file(executable)}


def selection_without_service_overrides(selection):
    if not Path(selection).exists():
        return {}
    value = read_json(selection)
    if {'monado', 'kosmickrisp'} & value.get('local_build_overrides', {}).keys():
        raise ValueError('Restore the local Monado or KosmicKrisp build in Threshold XR before changing client dependencies.')
    return value


def activate(root, identity, selection=None, *, prepared=None):
    selection = selection or DEFAULT_SELECTION
    with store_lock(root, exclusive=True):
        value = effective_stack(stack_at(root, identity))
        # No service restart: a mismatched client cannot be activated silently.
        client_manifest = Path(value['native']['runtime_json'])
        client = read_json(client_manifest)['runtime']['library_path']
        if embedded_tag((client_manifest.parent / client).resolve()) != value['monado_build_tag']:
            raise ValueError('Selected Monado client does not embed the expected build tag')
        service = installed_service()
        expected = value.get('monado_service_snapshot')
        if service['tag'] != value['monado_build_tag'] or (expected and service['sha256'] not in (expected['sha256'], expected['source_sha256'])):
            raise ValueError('Activate a matching Monado service before selecting this stack; the service was not changed.')
        previous = selection_without_service_overrides(selection)
        route_source = previous if prepared is None else prepared
        if any(key in route_source for key in ROUTE_KEYS):
            value = with_prepared_route(value, route_source)
        atomic_json(selection, value)
        return value


def pin(root, identity, label):
    if not TOKEN.fullmatch(label):
        raise ValueError('Invalid pin label')
    with store_lock(root, exclusive=True):
        value = effective_stack(stack_at(root, identity))
        saved = state(root)
        saved['pins'][label] = value['id']
        atomic_json(Path(root) / 'state.json', saved)


def unpin(root, label):
    with store_lock(root, exclusive=True):
        check_store(root)
        saved = state(root)
        saved['pins'].pop(label, None)
        atomic_json(Path(root) / 'state.json', saved)


def override_app(root, profile, package, from_stack, reason):
    if package == 'runtime-tools':
        raise ValueError('Launcher tools are shared; select a shared build to roll them back')
    if not TOKEN.fullmatch(profile) or not reason.strip():
        raise ValueError('App overrides need a valid profile and reason')
    with store_lock(root, exclusive=True):
        value = stack_at(root, from_stack)
        ref = value['packages'][package]
        package_manifest(root, package, ref)
        saved = state(root)
        saved['app_overrides'].setdefault(profile, {})[package] = {'reference': ref, 'reason': reason}
        atomic_json(Path(root) / 'state.json', saved)


def clear_override(root, profile, package):
    with store_lock(root, exclusive=True):
        saved = state(root)
        saved['app_overrides'].get(profile, {}).pop(package, None)
        atomic_json(Path(root) / 'state.json', saved)


def prune(root, *, keep_recent=3, apply=False, selection=None):
    selection = selection or DEFAULT_SELECTION
    if keep_recent < 1:
        raise ValueError('Keep at least one recent stack')
    root = Path(root).resolve()
    check_store(root)
    with store_lock(root, exclusive=True), store_lock(root, usage=True, exclusive=True, nonblocking=True):
        stacks = [read_json(p) for p in (root / 'stacks').glob('*.json')]
        stacks.sort(key=lambda s: s['created'], reverse=True)
        saved = state(root)
        active_id = None
        active_packages = {}
        if Path(selection).exists():
            active = read_json(selection)
            if active.get('package_store') and Path(active['package_store']).resolve() == root:
                active_id = active.get('native_stack_id', active['id'])
                active_packages = active.get('packages', {})
        recent = [s for s in stacks if s['id'] != active_id][:keep_recent]
        protected_ids = set(saved['pins'].values()) | {s['id'] for s in recent}
        if active_id:
            protected_ids.add(active_id)
        protected = {(name, ref['id']) for s in stacks if s['id'] in protected_ids
                     for name, ref in s['packages'].items()}
        protected.update((name, ref['id']) for name, ref in active_packages.items())
        protected.update((name, o['reference']['id']) for app in saved['app_overrides'].values() for name, o in app.items())
        receipt = root.parent / 'Backups/StackActivation/receipt.json'
        if receipt.is_file():
            for references in read_json(receipt).get('retainedPackages', []):
                protected.update((name, ref['id']) for name, ref in references.items())
        candidates = []
        for path in (root / 'packages').glob('*/*'):
            if path.name.startswith('.') or not DIGEST.fullmatch(path.name):
                continue
            safe = package_directory(root, path.parent.name, path.name)
            metadata = safe / 'package.json'
            if not metadata.is_file() or metadata.is_symlink():
                raise ValueError(f'Refusing to prune an unrecognized package directory: {safe}')
            value = read_json(metadata)
            if value.get('schema') != 'threshold-runtime/package-1' or value.get('name') != safe.parent.name or value.get('id') != safe.name:
                raise ValueError(f'Refusing to prune an unrecognized package directory: {safe}')
            if (safe.parent.name, safe.name) not in protected:
                candidates.append({'name': safe.parent.name, 'id': safe.name,
                                   'logical_bytes': sum(p.stat().st_size for p in safe.rglob('*') if p.is_file())})
        if apply:
            for item in candidates:
                shutil.rmtree(package_directory(root, item['name'], item['id']))
        return {'apply': apply, 'keep_recent': keep_recent, 'packages': candidates,
                'protected_stacks': sorted(protected_ids)}


def adopt_release(root, selection):
    """Promote supplied native release components; retain other selected packages."""
    document = read_json(selection)
    if document.get('schema') != 'threshold-xr/launch-stack-1':
        raise ValueError('Unsupported launch stack')
    root = Path(root).expanduser().resolve()
    native = document.get('native')
    if not native:
        raise ValueError('Release selection has no native components')
    components = native['components']
    artifacts = document.get('artifacts', {})
    specs = []
    provenance = document.get('provenance', [])

    def directory_package(name, directory, bindings, provides=None, exclude=()):
        directory = Path(directory).resolve()
        # The release's Vulkan loader becomes the shared vulkan-loader package; others link it.
        shared_loader = bool(components.get('vulkan_loader'))
        files = {str(p.relative_to(directory)): str(p.resolve())
                 for p in directory.rglob('*') if p.is_file() and
                 not any(str(p.relative_to(directory)).startswith(prefix) for prefix in exclude) and
                 not (shared_loader and VULKAN_LOADER.fullmatch(p.name))}
        specs.append({'name': name, 'files': files, 'bindings': bindings,
                      'provides': provides or {}, 'build': {'origin': 'verified-release', 'provenance': provenance}})

    monado = artifacts.get('monado/macos-arm64')
    if monado:
        path = Path(monado)
        provides = {'build_tag': document['monado_build_tag']}
        if (path / 'bin/monado-service').is_file():
            provides['service_entry'] = 'bin/monado-service'
        directory_package('monado', monado, {'common': {'monado_client_manifest':
            str(Path(native['runtime_json']).relative_to(path))}}, provides)
    kk = artifacts.get('kosmickrisp/macos-arm64')
    if kk and components.get('kk_icd'):
        icd = Path(components['kk_icd'])
        details = read_json(icd)
        library = (icd.parent / details['ICD']['library_path']).resolve()
        details['ICD']['library_path'] = '../../lib/libvulkan_kosmickrisp.dylib'
        specs.append({'name': 'kosmickrisp', 'files': {'lib/libvulkan_kosmickrisp.dylib': str(library)},
            'generated_json': {'share/vulkan/icd.json': details},
            'bindings': {'common': {'kk_icd': 'share/vulkan/icd.json'}},
            'build': {'origin': 'verified-release', 'provenance': provenance}})
    guests = native.get('guest_components', {})
    for guest, package, filename in [('android', 'quest-host', 'quest_host'), ('linux', 'alyx-host', 'alyx_host')]:
        host = guests.get(guest, {}).get('host')
        if host:
            specs.append({'name': package, 'files': {'bin/' + filename: host},
                          'bindings': {guest: {'host': 'bin/' + filename}},
                          'build': {'origin': 'verified-release', 'provenance': provenance}})
    runtime_tools = artifacts.get('threshold-runtime/macos-arm64')
    if runtime_tools:
        directory_package('runtime-tools', runtime_tools, {},
            provides={'framework_runner_entry': 'bin/threshold-run'}, exclude=('bin/quest_host', 'bin/alyx_host'))
    zink = guests.get('android', {}).get('zink')
    if zink:
        directory_package('zink', zink, {'android': {'zink': '.'}})
    for slot, name, group in [('xrizer', 'xrizer', 'linux'), ('openxr_loader', 'openxr-loader', 'common'),
                               ('vulkan_loader', 'vulkan-loader', 'common')]:
        if components.get(slot):
            source = Path(components[slot])
            specs.append({'name': name, 'files': {'lib/' + source.name: str(source)},
                          'bindings': {group: {slot: 'lib/' + source.name}},
                          'build': {'origin': 'verified-release', 'provenance': provenance}})
    if not specs:
        raise ValueError('Release has no supported native runtime artifacts')
    with store_lock(root, exclusive=True):
        check_store(root, create=True)
        references = {}
        if DEFAULT_SELECTION.exists():
            current = read_json(DEFAULT_SELECTION)
            if current.get('package_store') and Path(current['package_store']).resolve() == root:
                references.update(current['packages'])
        snapshot_specs(root, specs, references)
        value = export_stack(root, references, tag=document['monado_build_tag'], label=document['id'])
        value['artifacts'] = artifacts
        if document.get('framework_runner') and not value.get('framework_runner'):
            value['framework_runner'] = document['framework_runner']
        target = root / 'stacks' / (value['id'] + '.json')
        if not target.exists():
            atomic_json(target, value)
        return read_json(target)


ROUTE_KEYS = ('windows_xr', 'steam_play')


def validate_prepared_routes(value):
    keys = [key for key in ROUTE_KEYS if key in value]
    if len(keys) != 1 or not isinstance(value[keys[0]], dict):
        raise ValueError('Prepared selection needs one integration and its file inventory')
    key = keys[0]
    route = value[key]
    expected = 'windows-steam' if key == 'windows_xr' else 'native-steam'
    if route.get('integration', expected) != expected:
        raise ValueError('Prepared selection has the wrong integration mode')
    hashes = route.get('file_hashes')
    if not isinstance(hashes, dict) or not hashes:
        raise ValueError('Prepared selection needs one integration and its file inventory')
    for path, sha in hashes.items():
        if not Path(path).is_absolute() or digest_file(path) != sha:
            raise ValueError('Prepared selection has changed files')
    return key


def with_prepared_route(native, prepared):
    """Apply only a verified route to the authoritative native document."""
    if not native.get('monado_build_tag') or native['monado_build_tag'] != prepared.get('monado_build_tag'):
        raise ValueError('Prepared Windows and native selections need the same Monado service version')
    key = validate_prepared_routes(prepared)
    combined = {name: item for name, item in native.items() if name not in ROUTE_KEYS}
    combined[key] = prepared[key]
    combined['native_stack_id'] = native.get('native_stack_id', native['id'])
    if native.get('local_build_base'):
        # Removing a temporary host override must not resurrect a superseded route.
        base = {name: item for name, item in native['local_build_base'].items() if name not in ROUTE_KEYS}
        base[key] = prepared[key]
        base['native_stack_id'] = combined['native_stack_id']
        combined['local_build_base'] = base
    return combined


def clear_prepared_route(root, selection):
    """Detach a Steam profile without changing native pins, overrides or services."""
    with store_lock(root, exclusive=True):
        if not selection.exists():
            return False
        value = read_json(selection)
        changed = False
        for layer in (value, value.get('local_build_base', {})):
            if not any(key in layer for key in ROUTE_KEYS):
                continue
            changed = True
            for key in ROUTE_KEYS:
                layer.pop(key, None)
            # Older combined selections used the Windows profile ID at the top.
            if 'native_stack_id' in layer:
                layer['id'] = layer.pop('native_stack_id')
        if changed:
            if value.get('native'):
                atomic_json(selection, value)
            else:
                selection.unlink()
        return changed


def select_document(root, source, selection=None):
    """One selection writer for local, release and prepared Windows routes."""
    selection = selection or DEFAULT_SELECTION
    value = read_json(source)
    if value.get('schema') != 'threshold-xr/launch-stack-1' or not value.get('id'):
        raise ValueError('Unsupported launch stack')
    routes = any(key in value for key in ROUTE_KEYS)
    if value.get('package_store'):
        # Validate the requested route against the resolved stack under the
        # mutation lock and publish the combined selection in one atomic write.
        return activate(Path(value['package_store']), value.get('native_stack_id', value['id']),
                        selection, prepared=value if routes else None)
    if value.get('native') and not routes:
        selection_without_service_overrides(selection)
        promoted = adopt_release(root, source)
        return activate(root, promoted['id'], selection)
    if not routes:
        raise ValueError('No supported launch integration')
    with store_lock(root, exclusive=True):
        previous = selection_without_service_overrides(selection)
        if previous.get('native'):
            value = with_prepared_route(effective_stack(previous), value)
        else:
            validate_prepared_routes(value)
        atomic_json(selection, value)
    return value


def selection_document(path=None):
    return read_json(path or DEFAULT_SELECTION)


def use_component_release(root, directory, manifest_sha256):
    """Update one installed native component while inheriting the other packages."""
    directory = Path(directory).resolve()
    manifest = directory / 'threshold-release.json'
    if digest_file(manifest) != manifest_sha256:
        raise ValueError('Installed release manifest changed')
    release = read_json(manifest)
    component = release['component']
    if release.get('schema') != 'threshold-xr/release-1' or component not in ('monado', 'kosmickrisp', 'xrizer', 'threshold-runtime'):
        raise ValueError('This component does not provide native application packages')
    current = selection_without_service_overrides(DEFAULT_SELECTION)
    if not current.get('package_store') or Path(current['package_store']).resolve() != Path(root).resolve():
        raise ValueError('Select a complete native stack before applying a component update')
    arm = directory / 'macos-arm64'
    components, guests = {}, {}
    runtime = current['native']['runtime_json']
    tag = current['monado_build_tag']
    artifacts = {component + '/macos-arm64': str(arm)}
    if component == 'monado':
        runtime = str(arm / 'share/openxr/1/openxr_monado.json')
        tag = release['provides']['build_tag']
        for slot, name in [('openxr_loader', 'libopenxr_loader.dylib'), ('vulkan_loader', 'libvulkan.1.dylib')]:
            if (arm / 'lib' / name).is_file():
                components[slot] = str(arm / 'lib' / name)
    elif component == 'xrizer':
        candidates = [arm / 'libxrizer.dylib', arm / 'lib/libxrizer.dylib']
        components['xrizer'] = str(next((p for p in candidates if p.is_file()), candidates[0]))
    elif component == 'kosmickrisp':
        icds = [p for p in arm.rglob('*.json') if isinstance(read_json(p).get('ICD'), dict)]
        if len(icds) != 1:
            raise ValueError('Expected one KosmicKrisp ICD in the release')
        components['kk_icd'] = str(icds[0])
        if (arm / 'zink/src/egl/libEGL.dylib').is_file():
            guests['android'] = {'zink': str(arm / 'zink')}
    else:
        guests = {'android': {'host': str(arm / 'bin/quest_host')}, 'linux': {'host': str(arm / 'bin/alyx_host')}}
    document = {'schema': 'threshold-xr/launch-stack-1', 'id': component + '-' + release['version'],
        'monado_build_tag': tag, 'artifacts': artifacts,
        'provenance': [{'component': component, 'version': release['version'], 'commit': release['commit'],
                        'manifest_sha256': manifest_sha256}],
        'native': {'components': components, 'guest_components': guests, 'runtime_json': runtime}}
    temporary = Path(tempfile.mkdtemp(prefix='threshold-release-selection-'))
    try:
        source = temporary / 'selection.json'
        atomic_json(source, document)
        promoted = adopt_release(root, source)
        return activate(root, promoted['id'])
    finally:
        shutil.rmtree(temporary)
