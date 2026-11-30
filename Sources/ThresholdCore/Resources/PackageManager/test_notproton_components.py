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

    def input(self, role):
        folder = self.work / role
        for relative in composer.LAYOUTS.get(role, ()):
            path = folder / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            payload = b'\0' * 64 + b'Wine builtin DLL' if relative.endswith('.dll') else b'fixture'
            path.write_bytes(payload)
        if role == 'monado':
            runtime = folder / composer.RUNTIME_JSON
            packages.atomic_json(runtime, {'runtime': {'library_path': 'test.dylib'}})
            (runtime.parent / 'test.dylib').write_bytes(b'\0v25.1.0-1-gabcdef1\0')
        return folder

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
