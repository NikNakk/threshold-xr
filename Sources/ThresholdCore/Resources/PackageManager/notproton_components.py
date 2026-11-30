# SPDX-License-Identifier: LGPL-2.1-or-later
"""Register versioned Windows XR inputs and compose the Threshold XR NotProton plugin."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import package_store as packages
import prepare_notproton as plugin

REQUIRED = ('monado', 'bridge', 'dxmt', 'xrizer')
RUNNER_BOUND = ('bridge', 'dxmt', 'vulkan-wine')
OPTIONAL = ('vulkan-wine', 'kosmickrisp', 'zink', 'uevr-injector')
ROLES = REQUIRED + OPTIONAL
RUNTIME_JSON = 'share/openxr/1/openxr_monado.json'
RELEASE_COMPONENTS = {'monado': 'monado', 'bridge': 'threshold-wine-xr', 'dxmt': 'dxmt', 'xrizer': 'xrizer'}
LAYOUTS = {
    'bridge': ('macos-x86_64/x86_64-unix/wineopenxr.so',
               'macos-x86_64/lib/libopenxr_loader.dylib',
               'windows-x86_64/x86_64-windows/wineopenxr.dll',
               'windows-x86_64/openxr_loader.dll'),
    'dxmt': ('macos-x86_64/x86_64-unix/winemetal.so',) + tuple(
        'windows-x86_64/x86_64-windows/' + name for name in plugin.DXMT_DLLS),
    'xrizer': ('bin/vrclient_x64.dll',),
    'vulkan-wine': plugin.VULKAN_WINE_FILES,
    'kosmickrisp': ('icd/' + plugin.KK_ICD, 'lib/libvulkan.1.dylib'),
    'zink': plugin.ZINK_DLLS,
    'uevr-injector': plugin.UEVR_FILES,
}


def require_file(path):
    if not path.is_file():
        raise ValueError(f'Missing component file: {path}')
    return str(path.resolve())


def resolve_manifest(manifest, section, key):
    data = packages.read_json(manifest)
    path = (manifest.parent / data[section][key]).resolve()
    require_file(path)
    return data, path


def resolve_version(root, role, identity):
    directory = packages.package_directory(root, role, identity)
    manifest = directory / 'package.json'
    ref = {'id': identity, 'manifest_sha256': packages.digest_file(manifest)}
    value = packages.package_manifest(root, role, ref)
    return directory / 'payload', value['provides'], ref


def register(root, role, source, label, build=None, release_pin=None):
    source = source.resolve(strict=True)
    if role not in ROLES or not source.is_dir():
        raise ValueError('Choose the folder for a supported Windows XR component.')
    if role in RUNNER_BOUND and (not isinstance(build, str) or not plugin.BUILD_ID.fullmatch(build)):
        raise ValueError('Enter the CrossOver build this component was built against.')
    if release_pin:
        manifest = source / 'threshold-release.json'
        release = packages.read_json(manifest)
        if packages.digest_file(manifest) != release_pin or release.get('component') != RELEASE_COMPONENTS.get(role):
            raise ValueError('The installed release manifest changed.')
        label = release['version']
        origin = {'kind': 'release', 'manifest_sha256': release_pin, 'commit': release['commit']}
        if role == 'monado':
            source /= 'macos-x86_64'
        elif role == 'xrizer':
            source /= 'windows-x86_64'
    else:
        origin = {'kind': 'external', 'directory': str(source)}
    label = label.strip()
    if not label:
        raise ValueError('Name the component version.')
    provides = {'label': label, 'origin': origin}
    if role in RUNNER_BOUND:
        provides['runner_build'] = build
    files = {part: require_file(source / part) for part in LAYOUTS.get(role, ())}
    generated = {}
    if role == 'monado':
        details, library = resolve_manifest(source / RUNTIME_JSON, 'runtime', 'library_path')
        if sys.platform == 'darwin':
            packages.command('lipo', '-verify_arch', 'x86_64', str(library))
        tag = packages.embedded_tag(library)
        if not tag:
            raise ValueError('The Monado runtime library does not embed a build tag.')
        provides['build_tag'] = tag
        for key, name in [('library_path', 'libopenxr_monado.dylib'), ('MND_libmonado_path', 'libmonado.dylib')]:
            if key in details['runtime']:
                files['lib/' + name] = str((source / RUNTIME_JSON).parent.joinpath(details['runtime'][key]).resolve())
                details['runtime'][key] = '../../../lib/' + name
        generated[RUNTIME_JSON] = details
    elif role == 'kosmickrisp':
        path = 'icd/' + plugin.KK_ICD
        details, driver = resolve_manifest(source / path, 'ICD', 'library_path')
        files.pop(path)
        files['lib/' + driver.name] = str(driver)
        details['ICD']['library_path'] = '../lib/' + driver.name
        generated[path] = details
    elif role == 'xrizer':
        files.update({str(path.relative_to(source)): require_file(path)
                      for path in source.rglob('*') if path.is_file()})
    elif role == 'dxmt':
        i386 = source / 'windows-i386'
        if i386.is_dir():
            for name in plugin.DXMT_DLLS:
                part = 'windows-i386/i386-windows/' + name
                files[part] = require_file(source / part)
    with packages.store_lock(root, exclusive=True), tempfile.TemporaryDirectory(prefix='txr-component-') as tmp:
        packages.check_store(root, create=True)
        # Wine modules must resolve core Wine libraries from the target runner.
        # Freeze only DXMT's private dylibs here and leave those runner links alone.
        if role == 'dxmt':
            entry = 'macos-x86_64/x86_64-unix/winemetal.so'
            original = Path(files[entry])
            module = Path(tmp) / original.name
            shutil.copyfile(original, module)
            libraries = plugin.bundle_private_libraries(module, original)
            if plugin.has_foveation(module) and not any(name.startswith('libthreshold_foveation') for name in libraries):
                raise ValueError('The foveation DXMT component is missing libthreshold_foveation.')
            provides['input_sha256'] = packages.digest_file(original)
            files[entry] = str(module)
            for name in libraries:
                files[str(Path(entry).parent / name)] = str(Path(tmp) / name)
        spec = {'name': role, 'files': files, 'generated_json': generated, 'provides': provides}
        portable = role in ('monado', 'kosmickrisp')
        ref = packages.snapshot_package(root, spec, relocate_macho=portable,
                                        architecture='x86_64' if portable else None)
        return {'role': role, **ref, **provides}


def list_versions(root):
    versions = []
    for role in ROLES:
        for manifest in sorted((root / 'packages' / role).glob('*/package.json')):
            identity = manifest.parent.name
            if packages.DIGEST.fullmatch(identity):
                value = packages.read_json(manifest)
                versions.append({'role': role, 'id': identity, **value['provides']})
    return versions


def compose(root, selection, tool, build, tag, variants, uevr_dir=None):
    if set(selection) - set(ROLES) or any(role not in selection for role in REQUIRED):
        raise ValueError('Select Monado, the Wine XR bridge, DXMT and xrizer.')
    if ('vulkan-wine' in selection) != ('kosmickrisp' in selection):
        raise ValueError('Select both Vulkan Wine and KosmicKrisp to add Vulkan.')
    if 'zink' in selection and 'vulkan-wine' not in selection:
        raise ValueError('OpenGL through Zink needs Vulkan Wine and KosmicKrisp.')
    if ('uevr-injector' in selection) != (uevr_dir is not None):
        raise ValueError('Choose both a UEVR injector version and a UEVR release folder.')
    if not plugin.BUILD_ID.fullmatch(build) or not packages.TOKEN.fullmatch(tool):
        raise ValueError('Invalid NotProton runner.')
    with packages.store_lock(root, exclusive=True):
        packages.check_store(root)
        versions = {}
        paths = {}
        for role, identity in selection.items():
            payload, provides, ref = resolve_version(root, role, identity)
            if role in RUNNER_BOUND and provides['runner_build'] != build:
                raise ValueError(f'{role} was built for CrossOver {provides["runner_build"]}, not {build}.')
            if role == 'monado' and provides['build_tag'] != tag:
                raise ValueError(f'The Windows Monado client is {provides["build_tag"]}; selected service is {tag}.')
            paths[role], versions[role] = payload, ref
        inputs = {'components': versions, 'tool': tool, 'build': build, 'tag': tag, 'variants': variants,
                  'uevr_dir': str(uevr_dir) if uevr_dir else None,
                  'preparer': packages.digest_file(Path(plugin.__file__)),
                  'composer': packages.digest_file(Path(__file__))}
        identity = hashlib.sha256(packages.canonical(inputs)).hexdigest()
        output = root.parent / 'Compositions' / identity
        if not output.exists():
            artifacts = {'monado/macos-x86_64': str(paths['monado']), 'xrizer/windows-x86_64': str(paths['xrizer']),
                         'dxmt/macos-x86_64': str(paths['dxmt'] / 'macos-x86_64'),
                         'dxmt/windows-x86_64': str(paths['dxmt'] / 'windows-x86_64'),
                         'threshold-wine-xr/windows-x86_64': str(paths['bridge'] / 'windows-x86_64')}
            if (paths['dxmt'] / 'windows-i386').is_dir():
                artifacts['dxmt/windows-i386'] = str(paths['dxmt'] / 'windows-i386')
            with tempfile.TemporaryDirectory(prefix='txr-notproton-') as temporary:
                stack = Path(temporary) / 'stack.json'
                packages.atomic_json(stack, {'schema': 'threshold-xr/launch-stack-1', 'id': identity,
                                             'monado_build_tag': tag, 'artifacts': artifacts})
                plugin.prepare(stack, paths['bridge'] / 'macos-x86_64',
                               paths['bridge'] / 'windows-x86_64/openxr_loader.dll',
                               output, build=build, tools=(tool,), variants_field=variants,
                               vulkan_wine=paths.get('vulkan-wine'), kosmickrisp=paths.get('kosmickrisp'),
                               zink=paths.get('zink'), uevr_injector=paths.get('uevr-injector'),
                               uevr_dir=uevr_dir, component_versions=versions)
        return {'path': str(output), 'id': identity}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    actions = parser.add_subparsers(dest='action', required=True)
    actions.add_parser('list')
    add = actions.add_parser('register')
    add.add_argument('role', choices=ROLES)
    add.add_argument('directory', type=Path)
    add.add_argument('--label', required=True)
    add.add_argument('--runner-build')
    add.add_argument('--release-pin')
    make = actions.add_parser('compose')
    make.add_argument('--component', action='append', default=[])
    make.add_argument('--tool', required=True)
    make.add_argument('--runner-build', required=True)
    make.add_argument('--monado-tag', required=True)
    make.add_argument('--variants', action='store_true')
    make.add_argument('--uevr-dir', type=Path)
    args = parser.parse_args()
    root = args.root.expanduser().resolve()
    try:
        if args.action == 'list':
            result = list_versions(root)
        elif args.action == 'register':
            result = register(root, args.role, args.directory, args.label, args.runner_build, args.release_pin)
        else:
            selection = dict(item.split('=', 1) for item in args.component)
            if len(selection) != len(args.component):
                raise ValueError('Choose one version per component.')
            result = compose(root, selection, args.tool, args.runner_build, args.monado_tag, args.variants, args.uevr_dir)
        print(json.dumps(result))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
