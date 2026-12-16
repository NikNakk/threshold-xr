"""Discover existing build outputs and compose overrides against an installed plugin."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import notproton_components as components
import package_store as packages
import prepare_notproton as plugin


def architectures(binary):
    if not binary.is_file():
        return []
    result = subprocess.run(['/usr/bin/lipo', '-archs', str(binary)], capture_output=True, text=True)
    return result.stdout.split() if not result.returncode else []


def windows_machine(binary):
    try:
        with binary.open('rb') as f:
            if f.read(2) != b'MZ':
                return None
            f.seek(60)
            offset = int.from_bytes(f.read(4), 'little')
            f.seek(offset)
            if f.read(4) == b'PE\0\0':
                return int.from_bytes(f.read(2), 'little')
    except OSError:
        return None


def manifest_library(path, section):
    try:
        library = (path.parent / packages.read_json(path)[section]['library_path']).resolve()
        return library if library.is_file() else None
    except (KeyError, ValueError, OSError, TypeError):
        return None


def scan(folder):
    if not folder.is_dir():
        raise ValueError('Choose a build directory.')
    matches = {}
    raw_drivers, referenced_drivers = set(), set()
    def add(role, path):
        matches.setdefault(role, set()).add(str(path))

    def failed(error):
        if error.filename == str(folder):
            raise error

    skip = {'.git', '.svn', 'node_modules', 'incremental', '.fingerprint', '__pycache__'}
    for directory, dirs, files in os.walk(folder, onerror=failed):
        dirs[:] = [d for d in dirs if d not in skip and not d.endswith(('.dSYM', '.app'))]
        here = Path(directory)
        names = set(files)
        if here.name in ('deps', 'build') and here.parent.name in ('release', 'debug'):
            dirs.clear()
            continue
        for name, role in [('libxrizer.dylib', 'xrizer'), ('libopenxr_loader.dylib', 'openXRLoader'),
                           ('libvulkan.1.dylib', 'vulkanLoader'), ('quest_host', 'questHost'), ('alyx_host', 'alyxHost')]:
            if name in names and 'arm64' in architectures(here / name):
                add(role, here / name)
        if 'libEGL.dylib' in names and here.parts[-2:] == ('src', 'egl') and 'arm64' in architectures(here / 'libEGL.dylib'):
            add('zink', here.parent.parent)
        if 'openxr_monado.json' in names and here.parts[-3:] == ('share', 'openxr', '1'):
            prefix = here.parents[2]
            library = manifest_library(here / 'openxr_monado.json', 'runtime')
            arch = architectures(library) if library else []
            if 'x86_64' in arch:
                add('windows.monado', prefix)
            if 'arm64' in arch:
                add('windows.monado-arm64', prefix)
                if all(os.access(prefix / 'bin' / tool, os.X_OK) for tool in ('monado-service', 'monado-service-xpc-control')):
                    add('monado', prefix)
        if 'libvulkan_kosmickrisp.dylib' in names:
            raw_drivers.add((here / 'libvulkan_kosmickrisp.dylib').resolve())
        for name in names:
            if name.endswith('.json') and ('kosmickrisp' in name.lower() or name == 'icd.json'):
                icd = here / name
                driver = manifest_library(icd, 'ICD')
                if not driver or 'kosmickrisp' not in driver.name.lower():
                    continue
                referenced_drivers.add(driver)
                arch = architectures(driver)
                if 'arm64' in arch:
                    add('kosmickrisp', icd)
                    add('windows.kosmickrisp-arm64', icd)
                if 'x86_64' in arch:
                    add('windows.kosmickrisp', icd)
        if 'vrclient_x64.dll' in names and windows_machine(here / 'vrclient_x64.dll') == 0x8664:
            add('windows.xrizer', here / 'vrclient_x64.dll')
        elif 'openvr_api.dll' in names and not (here / 'bin/vrclient_x64.dll').exists() and 'x86_64-pc-windows-gnu' in here.parts and windows_machine(here / 'openvr_api.dll') == 0x8664:
            add('windows.xrizer', here / 'openvr_api.dll')
        for role, marker in [('bridge', 'wineopenxr.so'), ('dxmt', 'winemetal.so'), ('vulkan-wine', 'winevulkan.so')]:
            if marker in names and here.name == 'x86_64-unix':
                root = here.parent if role == 'vulkan-wine' else here.parent.parent
                if all((root / part).is_file() for part in components.LAYOUTS[role]):
                    add('windows.' + role, root)
        if 'libgallium_wgl.dll' in names and windows_machine(here / 'libgallium_wgl.dll') == 0x8664:
            add('windows.zink', here if set(plugin.ZINK_DLLS) <= names else here / 'libgallium_wgl.dll')
        if set(plugin.UEVR_FILES) <= names:
            add('windows.uevr-injector', here)
    # A bare driver can reuse the matching plugin manifest and loader. Native apps need an ICD.
    for driver in raw_drivers - referenced_drivers:
        arch = architectures(driver)
        if 'arm64' in arch:
            add('windows.kosmickrisp-arm64', driver)
        if 'x86_64' in arch:
            add('windows.kosmickrisp', driver)
    return {role: sorted(paths) for role, paths in matches.items()}


def copy(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    # Registered package files may be read-only. Replace only the private staging copy.
    if destination.exists():
        destination.unlink()
    shutil.copyfile(source, destination)


def register_input(root, role, source, base, build, plugin_root):
    source = source.resolve(strict=True)
    if source.name == 'payload' and source.parent.parent == root / 'packages' / role:
        return components.resolve_version(root, role, source.parent.name)[2]['id']
    if role in components.MONADO_ARCHITECTURES and source.name == 'openxr_monado.json':
        if source.parts[-4:] != Path(components.RUNTIME_JSON).parts:
            raise ValueError('Choose a Monado install prefix or its share/openxr/1/openxr_monado.json.')
        source = source.parents[3]
    xrizer_folder = role == 'xrizer' and source.is_dir()
    if xrizer_folder:
        source = source / 'bin/vrclient_x64.dll'
    if source.suffix.lower() in ('.dll', '.exe'):
        expected = 0x14c if source.parent.name == 'i386-windows' else 0x8664
        if windows_machine(source) != expected:
            raise ValueError(f'Wrong architecture or invalid Windows binary: {source}')
    if source.is_dir():
        return components.register(root, role, source, source.name, build)['id']
    with tempfile.TemporaryDirectory(prefix='txr-override-') as tmp:
        stage = Path(tmp)
        if role == 'xrizer':
            if source.name.lower() not in ('vrclient_x64.dll', 'openvr_api.dll'):
                raise ValueError('Choose vrclient_x64.dll or the xrizer build of openvr_api.dll.')
            shutil.copytree(plugin_root / 'openvr', stage, dirs_exist_ok=True)
            copy(source, stage / 'bin/vrclient_x64.dll')
            win32 = source.with_name('vrclient.dll')
            if xrizer_folder and win32.is_file():
                if windows_machine(win32) != 0x14c:
                    raise ValueError('Expected a 32-bit vrclient.dll.')
                copy(win32, stage / 'bin/vrclient.dll')
        elif role in ('kosmickrisp', 'kosmickrisp-arm64'):
            if source.suffix == '.json':
                driver = manifest_library(source, 'ICD')
                if not driver:
                    raise ValueError(f'Cannot find the driver referenced by {source}.')
                manifest = packages.read_json(source)
            elif source.name == 'libvulkan_kosmickrisp.dylib' and base:
                driver = source
                manifests = [base / 'icd' / plugin.KK_ICD] if role == 'kosmickrisp' else list((base / 'share/vulkan/icd.d').glob('*.json'))
                if len(manifests) != 1:
                    raise ValueError('Choose the matching KosmicKrisp ICD JSON.')
                icd = manifests[0]
                manifest = packages.read_json(icd)
            else:
                raise ValueError('Choose a KosmicKrisp driver manifest or packaged folder.')
            arch = 'arm64' if role.endswith('-arm64') else 'x86_64'
            if arch not in architectures(driver):
                raise ValueError(f'Choose a KosmicKrisp driver built for {arch}.')
            if driver.name != 'libvulkan_kosmickrisp.dylib':
                raise ValueError('Expected libvulkan_kosmickrisp.dylib.')
            loader = driver.parent / 'libvulkan.1.dylib'
            if not loader.is_file() and base:
                loader = base / 'lib/libvulkan.1.dylib'
            copy(loader, stage / 'lib/libvulkan.1.dylib')
            copy(driver, stage / 'lib' / driver.name)
            for library in driver.parent.glob('libthreshold_foveation*.dylib'):
                copy(library, stage / 'lib' / library.name)
            intel = role == 'kosmickrisp'
            path = 'icd/' + plugin.KK_ICD if intel else 'share/vulkan/icd.d/' + plugin.KK_ICD_ARM64
            manifest['ICD']['library_path'] = ('../lib/' if intel else '../../../lib/') + driver.name
            packages.atomic_json(stage / path, manifest)
        elif role in components.MONADO_ARCHITECTURES and source.name == 'libopenxr_monado.dylib' and base:
            manifest = packages.read_json(base / components.RUNTIME_JSON)
            manifest['runtime']['library_path'] = str(source)
            if 'MND_libmonado_path' in manifest['runtime']:
                companion = source.with_name('libmonado.dylib')
                if not companion.is_file():
                    raise ValueError('Choose a Monado prefix including the matching libmonado.dylib.')
                manifest['runtime']['MND_libmonado_path'] = str(companion)
            packages.atomic_json(stage / components.RUNTIME_JSON, manifest)
        elif role in components.LAYOUTS and base:
            # A single binary patches its role's verified package. Keep the companion files.
            entries = components.LAYOUTS[role] + components.FEX_LAYOUTS.get(role, ())
            if source.parent.name == 'i386-windows' and role in ('bridge', 'dxmt'):
                entries = tuple(str(p.relative_to(base)) for p in base.glob('*/i386-windows/*.dll'))
            choices = [part for part in entries
                       if Path(part).name == source.name]
            if len(choices) > 1:
                choices = [part for part in choices if Path(part).parent.name == source.parent.name]
            if len(choices) != 1:
                raise ValueError(f'Choose an unambiguous {role} binary or its packaged folder.')
            shutil.copytree(base, stage, dirs_exist_ok=True)
            copy(source, stage / choices[0])
            if role == 'zink':
                for name in plugin.ZINK_DLLS:
                    if (source.parent / name).is_file():
                        copy(source.parent / name, stage / name)
                if source.name == 'libgallium_wgl.dll' and 'src' in source.parts and not (source.parent / 'opengl32.dll').exists():
                    src = next(p for p in source.parents if p.name == 'src')
                    candidates = list(src.rglob('opengl32.dll'))
                    if len(candidates) > 1:
                        raise ValueError('Multiple opengl32.dll files. Choose a staged Zink folder with the matching DLLs.')
                    if candidates:
                        copy(candidates[0], stage / 'opengl32.dll')
        else:
            raise ValueError(f'Choose a complete {role} folder with its companion files.')
        return components.register(root, role, stage, source.name, build, external_source=source)['id']


def override(root, folder, paths, tag, uevr=None):
    info = packages.read_json(folder / 'threshold-notproton.json')
    refs = info.get('component_versions', {})
    if not refs or set(paths) - set(components.ROLES):
        raise ValueError('Choose a plugin built by the Threshold XR component composer.')
    build = info['crossover_build']
    selection = {}
    payloads = {}
    for role, ref in refs.items():
        if role not in components.ROLES:
            raise ValueError(f'Unknown plugin component: {role}')
        packages.package_manifest(root, role, ref)
        selection[role] = ref['id']
        payloads[role] = packages.package_directory(root, role, ref['id']) / 'payload'
    if 'xrizer' not in selection and 'xrizer' not in paths:
        # Older Build xrizer overrides have a verified DLL but no package reference.
        selection['xrizer'] = components.register(root, 'xrizer', folder / 'openvr', 'Installed xrizer')['id']
    for role, path in paths.items():
        print('Registering ' + role, file=sys.stderr, flush=True)
        selection[role] = register_input(root, role, Path(path), payloads.get(role), build, folder)
    lines = (folder / 'notproton/plugins/threshold-xr.conf').read_text().splitlines()
    variants = any(line.startswith('variants = ') for line in lines)
    if 'uevr-injector' in selection:
        prefix = 'env = MWXR_UEVR_DIR='
        uevr = next((Path(line[len(prefix):]) for line in lines if line.startswith(prefix)), uevr)
    else:
        uevr = None
    fex = info.get('fex') or {}
    if len(info['tools']) != 1:
        raise ValueError('Use the composer to select a single base runner before overriding components.')
    print('Composing NotProton plugin', file=sys.stderr, flush=True)
    return components.compose(root, selection, info['tools'][0], build, tag, variants, uevr,
                              fex.get('crossover_build'), fex.get('tools', ()))


if __name__ == '__main__':
    try:
        if sys.argv[1] == 'scan':
            result = scan(Path(sys.argv[2]))
        else:
            result = override(Path(sys.argv[2]).resolve(), Path(sys.argv[3]), json.loads(sys.argv[4]),
                              sys.argv[5], Path(sys.argv[6]) if len(sys.argv) > 6 else None)
        print(json.dumps(result))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
