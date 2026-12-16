import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import local_builds as local
import package_store as packages


def pe(machine=0x8664):
    return b'MZ' + bytes(58) + (64).to_bytes(4, 'little') + b'PE\0\0' + machine.to_bytes(2, 'little')


class LocalBuildTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve()

    def write(self, relative, data=b'lib'):
        file = self.folder / relative
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data)
        return file

    @patch.object(local, 'architectures', return_value=['arm64'])
    def test_paired_builds_keep_distinct_matches(self, _):
        native = [str(self.write(f'target/{mode}/libxrizer.dylib')) for mode in ['debug', 'release']]
        self.write('target/debug/deps/libxrizer.dylib')
        self.write('target/debug/build/xrizer/hash/out/libxrizer.dylib')
        self.write('debug.dSYM/Contents/Resources/DWARF/libxrizer.dylib')
        self.write('win32/bin/vrclient_x64.dll', pe(0x14c))
        dll = self.write('windows/bin/vrclient_x64.dll', pe())
        self.assertEqual(local.scan(self.folder), {'xrizer': native, 'windows.xrizer': [str(dll)]})

    def test_mesa_matches_by_architecture_and_skips_broken_icd(self):
        for arch in ['arm64', 'x86_64']:
            self.write(f'{arch}/libvulkan_kosmickrisp.dylib')
            packages.atomic_json(self.folder / arch / 'icd.json', {'ICD': {'library_path': 'libvulkan_kosmickrisp.dylib'}})
        self.write('broken/icd.json', b'{}')
        self.write('arm64/src/egl/libEGL.dylib')
        for name in local.plugin.ZINK_DLLS:
            self.write('windows/opengl/' + name, pe())
        with patch.object(local, 'architectures', side_effect=lambda p: [p.relative_to(self.folder).parts[0]]):
            found = local.scan(self.folder)
        self.assertEqual(found['kosmickrisp'], [str(self.folder / 'arm64/icd.json')])
        self.assertEqual(found['windows.kosmickrisp-arm64'], found['kosmickrisp'])
        self.assertEqual(found['windows.kosmickrisp'], [str(self.folder / 'x86_64/icd.json')])
        self.assertEqual(found['zink'], [str(self.folder / 'arm64')])
        self.assertEqual(found['windows.zink'], [str(self.folder / 'windows/opengl')])

    def test_override_reuses_runner_and_only_changes_requested_component(self):
        root = self.folder / 'ComponentVersions'
        build, tag = '26.3.0.39832', 'v25.1.0-1-gabcdef1'
        inputs = {}
        for role in local.components.REQUIRED:
            path = self.folder / role
            for part in local.components.LAYOUTS.get(role, ()):
                self.write(role + '/' + part, b'\0' * 64 + b'Wine builtin DLL')
            if role == 'monado':
                self.write('monado/lib.dylib', b'\0' + tag.encode() + b'\0')
                packages.atomic_json(path / local.components.RUNTIME_JSON, {'runtime': {'library_path': str(path / 'lib.dylib')}})
            with patch.object(packages, 'command', return_value=''):
                inputs[role] = local.components.register(root, role, path, 'base', build)['id']
        base = Path(local.components.compose(root, inputs, 'test-tool', build, tag, True)['path'])
        dll = self.write('test/bin/vrclient_x64.dll', pe())
        result = Path(local.override(root, base, {'xrizer': dll}, tag)['path'])
        self.assertEqual((result / 'openvr/bin/vrclient_x64.dll').read_bytes(), pe())
        self.assertNotEqual((base / 'openvr/bin/vrclient_x64.dll').read_bytes(), pe())
        info = packages.read_json(result / 'threshold-notproton.json')
        self.assertEqual(info['tools'], ['test-tool'])
        self.assertEqual(info['crossover_build'], build)
        for role in ['bridge', 'dxmt', 'monado']:
            self.assertEqual(info['component_versions'][role]['id'], inputs[role])
        dll.write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'invalid Windows binary'):
            local.override(root, base, {'xrizer': dll}, tag)
