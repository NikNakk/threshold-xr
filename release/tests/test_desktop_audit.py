import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile


RELEASE = Path(__file__).resolve().parents[1]


class DesktopAuditTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.bundle = root / 'Threshold XR.app'
        self.archive = root / 'preview.zip'
        self.files = json.loads((RELEASE / 'distribution-policy.json').read_text())['desktop_required_files']
        for name in self.files:
            file = self.bundle / name
            file.parent.mkdir(exist_ok=True, parents=True)
            file.write_text(name)

    def pack(self, extra=None, omit=None):
        with zipfile.ZipFile(self.archive, 'w') as archive:
            for name in self.files:
                if name != omit:
                    archive.write(self.bundle / name, f'Threshold XR.app/{name}')
            if extra:
                archive.writestr(extra, 'unexpected')

    def audit(self):
        return subprocess.run(
            [sys.executable, '-B', str(RELEASE / 'audit-desktop.py'), str(self.bundle), str(self.archive)],
            text=True, capture_output=True,
        )

    def test_lists_every_file_the_app_bundles(self):
        for target in ('ThresholdCore', 'ThresholdXRService'):
            source = RELEASE.parent / 'Sources' / target / 'Resources'
            tracked = subprocess.check_output(['git', 'ls-files', '-z', '.'], cwd=source, text=True).split('\0')
            for name in filter(None, tracked):
                listed = f'Contents/Resources/ThresholdXR_{target}.bundle/Contents/Resources/{name}'
                self.assertIn(listed, self.files, 'add it to release/distribution-policy.json')

    def test_accepts_matching_archive(self):
        self.pack()
        result = self.audit()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'Verified {len(self.files)} bundle files', result.stdout)

    def test_rejects_unreviewed_payload_and_traversal(self):
        for path in ['Threshold XR.app/Contents/Resources/steamclient64.dll',
                     'Threshold XR.app/Contents/Resources/._AppIcon.icns',
                     'Threshold XR.app/../outside']:
            with self.subTest(path=path):
                self.pack(extra=path)
                self.assertNotEqual(self.audit().returncode, 0)

    def test_rejects_missing_changed_and_excluded_payload(self):
        name = self.files[0]
        self.pack(omit=name)
        self.assertIn('Missing archive files', self.audit().stderr)
        self.pack()
        (self.bundle / name).write_text('changed')
        self.assertIn('differs from the reviewed bundle', self.audit().stderr)
        (self.bundle / 'Contents/Steam.app').mkdir()
        self.assertIn('Excluded from public release', self.audit().stderr)


if __name__ == '__main__':
    unittest.main()
