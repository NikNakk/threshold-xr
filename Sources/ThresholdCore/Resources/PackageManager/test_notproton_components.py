# SPDX-License-Identifier: LGPL-2.1-or-later
import unittest
from pathlib import Path
import tempfile
from unittest.mock import patch

import notproton_components as composer
import package_store as packages


class NotProtonComponentTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name).resolve()
        self.root = self.work / 'ComponentVersions'

    def input(self, role, fex=False, layer=False):
        folder = self.work / role
        extra = ()
        if layer:
            extra = tuple(f'{platform}/vulkan-layer/{name}' for platform in ('macos-x86_64',) + (('macos-arm64',) if fex else ())
                          for name in composer.plugin.LAYER_FILES)
        for relative in composer.LAYOUTS.get(role, ()) + (composer.FEX_LAYOUTS.get(role, ()) if fex else ()) + extra:
            path = folder / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            payload = b'\0' * 64 + b'Wine builtin DLL' if relative.endswith('.dll') else b'fixture'
            path.write_bytes(payload)
        if role in composer.MONADO_ARCHITECTURES:
            runtime = folder / composer.RUNTIME_JSON
            packages.atomic_json(runtime, {'runtime': {'library_path': 'test.dylib'}})
            (runtime.parent / 'test.dylib').write_bytes(b'\0v25.1.0-1-gabcdef1\0')
        return folder

    def test_zink_and_uevr_register_from_their_release_halves(self):
        for role, component in (('zink', 'kosmickrisp'), ('uevr-injector', 'threshold-wine-xr')):
            release = self.work / 'releases' / component
            files = self.input(role)
            folder = release / composer.RELEASE_FOLDERS[role]
            folder.parent.mkdir(parents=True, exist_ok=True)
            files.rename(folder)
            manifest = release / 'threshold-release.json'
            packages.atomic_json(manifest, {'component': component, 'version': 'ci-123', 'commit': 'a' * 40})
            version = composer.register(self.root, role, release, '', release_pin=packages.digest_file(manifest))
            self.assertEqual((version['label'], version['origin']['kind']), ('ci-123', 'release'))

    def test_bundled_win32_files_survive_registration_and_composition(self):
        build = '26.3.0.39832'
        inputs = {role: self.input(role) for role in composer.REQUIRED}
        for role, names in [('bridge', ('wineopenxr.dll', 'openxr_loader.dll')),
                            ('dxmt', composer.plugin.DXMT_DLLS)]:
            folder = inputs[role] / 'windows-x86_64/i386-windows'
            folder.mkdir()
            for name in names:
                (folder / name).write_bytes(b'\0' * 64 + b'Wine builtin DLL')
        (inputs['xrizer'] / 'bin/vrclient.dll').write_bytes(b'client')
        with patch.object(packages, 'command', return_value=''):
            selection = {role: composer.register(self.root, role, path, 'test', build)['id']
                         for role, path in inputs.items()}
        result = composer.compose(self.root, selection, 'test-tool', build, 'v25.1.0-1-gabcdef1', False)
        folder = Path(result['path'])
        info = packages.read_json(folder / 'threshold-notproton.json')
        self.assertTrue(info['xrizer_win32'])
        self.assertIn('notproton/win32/register.sh', info['file_hashes'])
        self.assertTrue((folder / 'variants/bridge/i386-windows/wineopenxr.dll').is_file())
        self.assertTrue((folder / 'variants/dxmt/i386-windows/d3d11.dll').is_file())

    def test_composition_uses_frozen_inputs_and_checks_runner_identity(self):
        build = '26.3.0.39832'
        inputs = {role: self.input(role) for role in composer.REQUIRED}
        with patch.object(packages, 'command', return_value=''):
            selection = {role: composer.register(self.root, role, path, 'test', build)['id']
                         for role, path in inputs.items()}
        source = inputs['monado'] / composer.RUNTIME_JSON
        source.unlink()
        with self.assertRaisesRegex(ValueError, 'CrossOver'):
            composer.compose(self.root, selection, 'test-tool', '26.4', 'v25.1.0-1-gabcdef1', False)
        with self.assertRaisesRegex(ValueError, 'selected service'):
            composer.compose(self.root, selection, 'test-tool', build, 'v25.1.0-2-gabcdef2', False)
        result = composer.compose(self.root, selection, 'test-tool', build, 'v25.1.0-1-gabcdef1', False)
        folder = Path(result['path'])
        manifest = packages.read_json(folder / 'threshold-notproton.json')
        self.assertIn(str(self.root), manifest['native_runtime_json'])
        self.assertTrue(Path(manifest['native_runtime_json']).is_file())
        self.assertEqual({role: ref['id'] for role, ref in manifest['component_versions'].items()}, selection)
        for path, digest in manifest['file_hashes'].items():
            self.assertEqual(packages.digest_file(folder / path), digest)
        self.assertEqual(composer.compose(self.root, selection, 'test-tool', build, 'v25.1.0-1-gabcdef1', False), result)

    def test_fex_composition_adds_arm64_halves_for_preview_tools(self):
        build, fex_build, tag = '26.3.0.39832', '27.0.0.41303-fex', 'v25.1.0-1-gabcdef1'
        tools = ('notproton-fex-41303', 'notproton-fex-rosetta-41303')
        with patch.object(packages, 'command', return_value=''):
            plain = {role: composer.register(self.root, role, self.input(role), 'plain', build)['id']
                     for role in composer.REQUIRED}
            fex = dict(plain)
            for role in ('bridge', 'dxmt'):
                registered = composer.register(self.root, role, self.input(role, fex=True), 'fex', build)
                self.assertTrue(registered['fex'])
                fex[role] = registered['id']
            fex['monado-arm64'] = composer.register(self.root, 'monado-arm64', self.input('monado-arm64'), 'arm64')['id']
        with self.assertRaisesRegex(ValueError, 'Monado arm64'):
            composer.compose(self.root, plain, 'notproton-26.3', build, tag, False, fex_build=fex_build, fex_tools=tools)
        with self.assertRaisesRegex(ValueError, 'no arm64 half'):
            composer.compose(self.root, {**plain, 'monado-arm64': fex['monado-arm64']}, 'notproton-26.3', build, tag,
                             False, fex_build=fex_build, fex_tools=tools)
        with self.assertRaisesRegex(ValueError, 'Monado arm64'):
            composer.compose(self.root, fex, 'notproton-26.3', build, tag, False)
        result = composer.compose(self.root, fex, 'notproton-26.3', build, tag, False, fex_build=fex_build, fex_tools=tools)
        folder = Path(result['path'])
        manifest = packages.read_json(folder / 'threshold-notproton.json')
        self.assertEqual(manifest['fex']['crossover_build'], fex_build)
        self.assertEqual(manifest['fex']['tools'], list(tools))
        self.assertTrue(Path(manifest['fex']['native_runtime_json']).is_file())
        self.assertIn(str(self.root / 'packages/monado-arm64'), manifest['fex']['native_runtime_json'])
        for relative in ('variants/bridge/aarch64-unix/wineopenxr.so', 'variants/bridge/aarch64-unix/libopenxr_loader.dylib',
                         'variants/bridge/aarch64-windows/wineopenxr.dll', 'variants/dxmt/aarch64-unix/winemetal.so',
                         'variants/dxmt/aarch64-windows/d3d11.dll'):
            self.assertIn(relative, manifest['file_hashes'])
        # The plain composition is unchanged and has no FEX section.
        self.assertIsNone(packages.read_json(Path(composer.compose(self.root, plain, 'notproton-26.3', build, tag, False)['path'])
                                             / 'threshold-notproton.json')['fex'])

    def test_bridge_game_fixes_become_app_scoped_variants(self):
        build, fex_build, tag = '26.3.0.39832', '27.0.0.41303-fex', 'v25.1.0-1-gabcdef1'
        tools = ('notproton-fex-41303', 'notproton-fex-rosetta-41303')
        bridge = self.input('bridge', fex=True)
        fixes = bridge / 'windows-x86_64/game-fixes'
        packages.atomic_json(fixes / 'game-fixes.json', {'schema': 'threshold-wine-xr/game-fixes-1', 'fixes': [
            {'id': 'earth-vr-wininet', 'label': 'Earth VR WinINet fix', 'variant': 'WinINet', 'apps': [348250],
             'modules': ['wininet'], 'patches': ['0001-wininet-lock-child-handle-lists.patch'], 'dst': 'lib/wine'}]})
        for arch in ('x86_64-windows', 'aarch64-windows'):
            (fixes / 'earth-vr-wininet' / arch).mkdir(parents=True)
            (fixes / 'earth-vr-wininet' / arch / 'wininet.dll').write_bytes(b'\0' * 64 + b'Wine builtin DLL' + arch.encode())
        with patch.object(packages, 'command', return_value=''):
            selection = {role: composer.register(self.root, role, self.input(role, fex=role == 'dxmt'), 'v', build)['id']
                         for role in ('monado', 'dxmt', 'xrizer')}
            registered = composer.register(self.root, 'bridge', bridge, 'v', build)
            self.assertEqual(registered['game_fixes'], ['earth-vr-wininet'])
            selection['bridge'] = registered['id']
            selection['monado-arm64'] = composer.register(self.root, 'monado-arm64', self.input('monado-arm64'), 'arm64')['id']
        folder = Path(composer.compose(self.root, selection, 'notproton-26.3', build, tag, True,
                                       fex_build=fex_build, fex_tools=tools)['path'])
        manifest = packages.read_json(folder / 'threshold-notproton.json')
        self.assertEqual(manifest['game_fixes'], {'threshold-xr-earth-vr-wininet': [348250]})
        for arch in ('x86_64-windows', 'aarch64-windows'):
            self.assertTrue((folder / 'variants/game-earth-vr-wininet' / arch / 'wininet.dll').read_bytes().endswith(arch.encode()))
        conf = (folder / 'notproton/variants/threshold-xr.conf').read_text()
        record = conf.split('[threshold-xr-earth-vr-wininet]\n')[1].split('\n\n')[0].splitlines()
        self.assertEqual(record, ['label = Earth VR WinINet fix', 'variant = WinINet',
                                  f'src = {folder}/variants/game-earth-vr-wininet', 'dst = lib/wine',
                                  f'build = {build}', f'build = {fex_build}', 'apps = 348250'])
        # Only the games' panel offers it: the plugin never asks for it, even with its variants field.
        self.assertNotIn('earth-vr-wininet', (folder / 'notproton/plugins/threshold-xr.conf').read_text())
        # Without FEX only the x86_64 files are staged and only the main build is named.
        plain = dict(selection)
        del plain['monado-arm64']
        folder = Path(composer.compose(self.root, plain, 'notproton-26.3', build, tag, True)['path'])
        self.assertFalse((folder / 'variants/game-earth-vr-wininet/aarch64-windows').exists())
        record = (folder / 'notproton/variants/threshold-xr.conf').read_text().split('[threshold-xr-earth-vr-wininet]\n')[1]
        self.assertNotIn(fex_build, record)

    def test_preview_rosetta_tool_can_be_served_alone(self):
        build, tag = '27.0.0.41303-fex', 'v25.1.0-1-gabcdef1'
        with patch.object(packages, 'command', return_value=''):
            selection = {role: composer.register(self.root, role, self.input(role), 'preview', build)['id']
                         for role in composer.REQUIRED}
        result = composer.compose(self.root, selection, 'notproton-fex-rosetta-41303', build, tag, False)
        manifest = packages.read_json(Path(result['path']) / 'threshold-notproton.json')
        self.assertEqual((manifest['crossover_build'], manifest['tools'], manifest['fex']),
                         (build, ['notproton-fex-rosetta-41303'], None))

    def test_preview_rosetta_and_fex_tools_share_one_build(self):
        build, tag = '27.0.0.41303-fex', 'v25.1.0-1-gabcdef1'
        with patch.object(packages, 'command', return_value=''):
            selection = {role: composer.register(self.root, role, self.input(role, fex=role in composer.FEX_LAYOUTS),
                                                 'preview', build)['id'] for role in composer.REQUIRED}
            selection['monado-arm64'] = composer.register(self.root, 'monado-arm64', self.input('monado-arm64'), 'arm64')['id']
        result = composer.compose(self.root, selection, 'notproton-fex-rosetta-41303', build, tag, False,
                                  fex_build=build, fex_tools=('notproton-fex-41303',))
        folder = Path(result['path'])
        manifest = packages.read_json(folder / 'threshold-notproton.json')
        self.assertEqual((manifest['crossover_build'], manifest['tools']), (build, ['notproton-fex-rosetta-41303']))
        self.assertEqual((manifest['fex']['crossover_build'], manifest['fex']['tools']), (build, ['notproton-fex-41303']))
        variants = (folder / 'notproton/variants/threshold-xr.conf').read_text()
        self.assertNotIn(f'build = {build}\nbuild = {build}', variants, 'each variant lists the shared build once')
        self.assertEqual(variants.count(f'build = {build}'), 2)

    def test_kosmickrisp_without_vulkan_wine_uses_the_bridge_layer(self):
        build, tag = '26.3.0.39832', 'v25.1.0-1-gabcdef1'
        with patch.object(packages, 'command', return_value=''), \
             patch.object(composer.plugin, 'stage_layer', lambda target, sources: [
                 target.mkdir(parents=True, exist_ok=True),
                 (target / 'libVkLayer_txr_metal_interop.dylib').write_bytes(b'layer')]), \
             patch.object(composer.plugin, 'is_macho', return_value=False):
            selection = {role: composer.register(self.root, role, self.input(role, layer=role == 'bridge'), 'test', build)['id']
                         for role in composer.REQUIRED}
            kk = self.input('kosmickrisp')
            packages.atomic_json(kk / ('icd/' + composer.plugin.KK_ICD), {'ICD': {'library_path': '../lib/libvulkan_kosmickrisp.dylib'}})
            (kk / 'lib/libvulkan_kosmickrisp.dylib').write_bytes(b'driver')
            registered = composer.register(self.root, 'bridge', self.input('bridge', layer=True), 'layer', build)
            self.assertTrue(registered['vulkan_layer'])
            selection['kosmickrisp'] = composer.register(self.root, 'kosmickrisp', kk, 'kk')['id']
            with self.assertRaisesRegex(ValueError, 'FEX'):
                composer.compose(self.root, {**selection, 'kosmickrisp-arm64': selection['kosmickrisp']},
                                 'notproton-26.3', build, tag, False)
            result = composer.compose(self.root, selection, 'notproton-26.3', build, tag, False)
        folder = Path(result['path'])
        plugin_conf = (folder / 'notproton/plugins/threshold-xr.conf').read_text()
        self.assertIn('VK_INSTANCE_LAYERS=VK_LAYER_TXR_metal_interop', plugin_conf)
        self.assertNotIn('MWXR_LIBVULKAN', plugin_conf)
        self.assertIn('[threshold-xr-vulkan-layer]', (folder / 'notproton/variants/threshold-xr.conf').read_text())

    def test_kosmickrisp_x86_64_registers_from_its_release_half(self):
        release = self.work / 'releases/kosmickrisp'
        folder = release / composer.RELEASE_FOLDERS['kosmickrisp']
        for name in ('libvulkan.1.dylib', 'libvulkan_kosmickrisp.dylib', 'libthreshold_foveation.1.dylib'):
            (folder / 'lib').mkdir(parents=True, exist_ok=True)
            (folder / 'lib' / name).write_bytes(b'fixture')
        packages.atomic_json(folder / 'share/vulkan/icd.d/kosmickrisp_mesa_icd.x86_64.json',
                             {'ICD': {'library_path': '../../../lib/libvulkan_kosmickrisp.dylib'}})
        manifest = release / 'threshold-release.json'
        packages.atomic_json(manifest, {'component': 'kosmickrisp', 'version': 'ci-123', 'commit': 'a' * 40})
        with patch.object(packages, 'command', return_value=''):
            version = composer.register(self.root, 'kosmickrisp', release, '', release_pin=packages.digest_file(manifest))
        payload, _, _ = composer.resolve_version(self.root, 'kosmickrisp', version['id'])
        self.assertEqual(version['label'], 'ci-123')
        self.assertEqual(packages.read_json(payload / ('icd/' + composer.plugin.KK_ICD))['ICD']['library_path'],
                         '../lib/libvulkan_kosmickrisp.dylib')
        self.assertTrue((payload / 'lib/libthreshold_foveation.1.dylib').is_file())

    def test_zink_records_whether_it_exports_through_the_vulkan_layer(self):
        old = composer.register(self.root, 'zink', self.input('zink'), 'old zink')
        self.assertNotIn('vulkan_layer', old)
        folder = self.input('zink')
        (folder / 'libgallium_wgl.dll').write_bytes(b'zink ' + composer.plugin.ZINK_LAYER_EXPORT)
        new = composer.register(self.root, 'zink', folder, 'layer zink')
        self.assertTrue(new['vulkan_layer'])
