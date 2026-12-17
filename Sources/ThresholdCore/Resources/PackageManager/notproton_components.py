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
# monado-arm64 is the Monado client CrossOver Preview's FEX runner loads (Wine runs as arm64);
# kosmickrisp-arm64 is the Vulkan driver and loader it uses.
OPTIONAL = ('monado-arm64', 'vulkan-wine', 'kosmickrisp', 'kosmickrisp-arm64', 'zink', 'uevr-injector')
ROLES = REQUIRED + OPTIONAL
RUNTIME_JSON = 'share/openxr/1/openxr_monado.json'
RELEASE_COMPONENTS = {'monado': 'monado', 'monado-arm64': 'monado', 'bridge': 'threshold-wine-xr', 'dxmt': 'dxmt',
                      'xrizer': 'xrizer', 'zink': 'kosmickrisp', 'kosmickrisp': 'kosmickrisp', 'kosmickrisp-arm64': 'kosmickrisp',
                      'uevr-injector': 'threshold-wine-xr'}
# Where a role's files sit in an installed release, when not at its root.
RELEASE_FOLDERS = {'xrizer': 'windows-x86_64', 'zink': 'windows-x86_64/opengl', 'uevr-injector': 'windows-x86_64/uevr',
                   'kosmickrisp': 'macos-x86_64', 'kosmickrisp-arm64': 'macos-arm64'}
MONADO_ARCHITECTURES = {'monado': ('macos-x86_64', 'x86_64'), 'monado-arm64': ('macos-arm64', 'arm64')}
# The arm64 native halves FEX runners load, present in a bridge or DXMT release that has a
# macos-arm64 platform. FEX emulates the x86_64 PE halves, so there are no arm64 Windows files.
FEX_LAYOUTS = {
    'bridge': ('macos-arm64/aarch64-unix/wineopenxr.so', 'macos-arm64/lib/libopenxr_loader.dylib'),
    'dxmt': ('macos-arm64/aarch64-unix/winemetal.so',),
}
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
    'kosmickrisp-arm64': ('lib/libvulkan.1.dylib', 'lib/libvulkan_kosmickrisp.dylib'),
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


def register(root, role, source, label, build=None, release_pin=None, external_source=None):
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
        if role in MONADO_ARCHITECTURES:
            source /= MONADO_ARCHITECTURES[role][0]
        elif role in RELEASE_FOLDERS:
            source /= RELEASE_FOLDERS[role]
    else:
        origin = {'kind': 'external', 'directory': str(external_source or source)}
    label = label.strip()
    if not label:
        raise ValueError('Name the component version.')
    provides = {'label': label, 'origin': origin}
    if role in RUNNER_BOUND:
        provides['runner_build'] = build
    layout = LAYOUTS.get(role, ())
    # A KosmicKrisp release names its driver in share/vulkan/icd.d; a hand-built folder in icd/.
    kk_manifest = None
    if role == 'kosmickrisp' and not (source / 'icd' / plugin.KK_ICD).is_file():
        manifests = sorted((source / 'share/vulkan/icd.d').glob('*.json'))
        if len(manifests) != 1:
            raise ValueError('Choose a KosmicKrisp folder with one driver manifest.')
        kk_manifest = manifests[0]
        layout = ('lib/libvulkan.1.dylib',)
    files = {part: require_file(source / part) for part in layout}
    if role in FEX_LAYOUTS and (source / FEX_LAYOUTS[role][0]).is_file():
        files.update({part: require_file(source / part) for part in FEX_LAYOUTS[role]})
        provides['fex'] = True
    # A bridge release carries the Vulkan layer for unmodified Wine in each macOS half.
    if role == 'bridge':
        for platform, key in (('macos-x86_64', 'vulkan_layer'), ('macos-arm64', 'vulkan_layer_fex')):
            parts = [f'{platform}/vulkan-layer/{name}' for name in plugin.LAYER_FILES]
            if all((source / part).is_file() for part in parts):
                files.update({part: require_file(source / part) for part in parts})
                provides[key] = True
    # Per-game Wine DLL fixes ride in the bridge's Windows half, both architectures each.
    if role == 'bridge' and (source / 'windows-x86_64' / plugin.GAME_FIXES).is_file():
        descriptor = 'windows-x86_64/' + plugin.GAME_FIXES
        fixes = plugin.read_game_fixes(packages.read_json(source / descriptor))
        files.update({part: require_file(source / part) for part in
                      [descriptor, *('windows-x86_64/' + path for path in plugin.game_fix_files(fixes))]})
        provides['game_fixes'] = [fix['id'] for fix in fixes]
    # A Zink that hands its textures over through the bridge's Vulkan layer, so OpenGL
    # needs no rebuilt Vulkan Wine.
    if role == 'zink' and plugin.ZINK_LAYER_EXPORT in Path(files['libgallium_wgl.dll']).read_bytes():
        provides['vulkan_layer'] = True
    if role == 'kosmickrisp-arm64':
        files.update({str(path.relative_to(source)): require_file(path)
                      for folder in ('lib', 'share/vulkan/icd.d') for path in sorted((source / folder).glob('*'))
                      if path.suffix in ('.dylib', '.json')})
    generated = {}
    if role in MONADO_ARCHITECTURES:
        details, library = resolve_manifest(source / RUNTIME_JSON, 'runtime', 'library_path')
        if sys.platform == 'darwin':
            packages.command('lipo', '-verify_arch', MONADO_ARCHITECTURES[role][1], str(library))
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
        details, driver = resolve_manifest(kk_manifest or source / path, 'ICD', 'library_path')
        files.pop(path, None)
        # Libraries the driver loads from beside itself, such as threshold-foveation.
        for library in sorted(driver.parent.glob('*.dylib')):
            if library.name not in ('libvulkan.1.dylib', driver.name) and kk_manifest:
                files['lib/' + library.name] = str(library.resolve())
        files['lib/' + driver.name] = str(driver)
        details['ICD']['library_path'] = '../lib/' + driver.name
        generated[path] = details
    elif role == 'xrizer':
        files.update({str(path.relative_to(source)): require_file(path)
                      for path in source.rglob('*') if path.is_file()})
    elif role in ('bridge', 'dxmt'):
        # CI ships both PE architectures in the Windows x64 archive. Keep
        # accepting a separate legacy DXMT i386 package when supplied.
        platform = 'windows-x86_64'
        if role == 'dxmt' and (source / 'windows-i386').is_dir():
            platform = 'windows-i386'
        names = plugin.DXMT_DLLS if role == 'dxmt' else ('wineopenxr.dll', 'openxr_loader.dll')
        parts = [f'{platform}/i386-windows/{name}' for name in names]
        if platform == 'windows-i386' or any((source / part).is_file() for part in parts):
            files.update({part: require_file(source / part) for part in parts})
            provides['win32'] = True
    with packages.store_lock(root, exclusive=True), tempfile.TemporaryDirectory(prefix='txr-component-') as tmp:
        packages.check_store(root, create=True)
        # Wine modules must resolve core Wine libraries from the target runner.
        # Freeze only DXMT's private dylibs here and leave those runner links alone.
        if role == 'dxmt':
            for entry in ('macos-x86_64/x86_64-unix/winemetal.so', 'macos-arm64/aarch64-unix/winemetal.so'):
                if entry not in files:
                    continue
                original = Path(files[entry])
                module = Path(tmp) / Path(entry).parent.name / original.name
                module.parent.mkdir()
                shutil.copyfile(original, module)
                libraries = plugin.bundle_private_libraries(module, original.parent)
                if plugin.has_foveation(module) and not any(name.startswith('libthreshold_foveation') for name in libraries):
                    raise ValueError('The foveation DXMT component is missing libthreshold_foveation.')
                if entry.startswith('macos-x86_64/'):
                    provides['input_sha256'] = packages.digest_file(original)
                files[entry] = str(module)
                for name in libraries:
                    files[str(Path(entry).parent / name)] = str(module.parent / name)
        spec = {'name': role, 'files': files, 'generated_json': generated, 'provides': provides}
        portable = role in ('monado', 'monado-arm64', 'kosmickrisp', 'kosmickrisp-arm64')
        architecture = 'arm64' if role in ('monado-arm64', 'kosmickrisp-arm64') else 'x86_64'
        ref = packages.snapshot_package(root, spec, relocate_macho=portable,
                                        architecture=architecture if portable else None)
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


def compose(root, selection, tool, build, tag, variants, uevr_dir=None, fex_build=None, fex_tools=()):
    if set(selection) - set(ROLES) or any(role not in selection for role in REQUIRED):
        raise ValueError('Select Monado, the Wine XR bridge, DXMT and xrizer.')
    fex_tools = tuple(fex_tools)
    if (fex_build is None) != (not fex_tools):
        raise ValueError('Name both the FEX runner build and its NotProton tools.')
    if fex_build is not None and (not plugin.BUILD_ID.fullmatch(fex_build) or
                                  not all(packages.TOKEN.fullmatch(name) for name in fex_tools)):
        raise ValueError('Invalid FEX runner.')
    if ('monado-arm64' in selection) != (fex_build is not None):
        raise ValueError('CrossOver Preview with FEX needs the Monado arm64 client, and only it uses one.')
    # Vulkan Wine is optional with a bridge that carries the Vulkan layer.
    if 'vulkan-wine' in selection and 'kosmickrisp' not in selection:
        raise ValueError('Vulkan Wine needs KosmicKrisp.')
    if 'kosmickrisp-arm64' in selection and ('kosmickrisp' not in selection or fex_build is None):
        raise ValueError('KosmicKrisp arm64 serves CrossOver Preview with FEX, beside the x86_64 KosmicKrisp.')
    if 'zink' in selection and 'kosmickrisp' not in selection:
        raise ValueError('OpenGL through Zink needs KosmicKrisp.')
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
            if role in MONADO_ARCHITECTURES and provides['build_tag'] != tag:
                raise ValueError(f'The Windows Monado client is {provides["build_tag"]}; selected service is {tag}.')
            if fex_build is not None and role in FEX_LAYOUTS and not provides.get('fex'):
                raise ValueError(f'This {role} version has no arm64 half for CrossOver Preview with FEX.')
            paths[role], versions[role] = payload, ref
        inputs = {'components': versions, 'tool': tool, 'build': build, 'tag': tag, 'variants': variants,
                  **({'fex_build': fex_build, 'fex_tools': list(fex_tools)} if fex_build else {}),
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
            if fex_build is not None:
                artifacts.update({'monado/macos-arm64': str(paths['monado-arm64']),
                                  'dxmt/macos-arm64': str(paths['dxmt'] / 'macos-arm64'),
                                  'threshold-wine-xr/macos-arm64': str(paths['bridge'] / 'macos-arm64')})
            with tempfile.TemporaryDirectory(prefix='txr-notproton-') as temporary:
                stack = Path(temporary) / 'stack.json'
                packages.atomic_json(stack, {'schema': 'threshold-xr/launch-stack-1', 'id': identity,
                                             'monado_build_tag': tag, 'artifacts': artifacts})
                plugin.prepare(stack, paths['bridge'] / 'macos-x86_64',
                               paths['bridge'] / 'windows-x86_64/openxr_loader.dll',
                               output, build=build, tools=(tool,), variants_field=variants,
                               vulkan_wine=paths.get('vulkan-wine'), kosmickrisp=paths.get('kosmickrisp'),
                               kosmickrisp_arm64=paths.get('kosmickrisp-arm64'), zink=paths.get('zink'), uevr_injector=paths.get('uevr-injector'),
                               uevr_dir=uevr_dir, component_versions=versions,
                               fex=fex_build is not None, fex_build=fex_build or plugin.DEFAULT_FEX_BUILD,
                               fex_tools=fex_tools or plugin.DEFAULT_FEX_TOOLS)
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
    make.add_argument('--fex-build')
    make.add_argument('--fex-tool', action='append', default=[])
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
            result = compose(root, selection, args.tool, args.runner_build, args.monado_tag, args.variants, args.uevr_dir,
                             args.fex_build, args.fex_tool)
        print(json.dumps(result))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
