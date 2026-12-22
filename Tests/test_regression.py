import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import suite
import probe


class RegressionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        store = patch.object(suite, 'ROOT', self.root / 'store')
        store.start()
        self.addCleanup(store.stop)

    def test_probe_requires_all_frames_and_shutdown(self):
        frames = 'submit_ns=1200000\r\n' * 120
        result = probe.samples(frames + 'stage=complete\r\n')
        self.assertEqual(result['submittedFrames'], 120)
        self.assertEqual(result['medianSubmitMilliseconds'], 1.2)
        with self.assertRaises(ValueError):
            probe.samples(frames)
        with self.assertRaises(ValueError):
            probe.samples('stage=complete')

    def test_suites(self):
        self.assertEqual(len(suite.selected('full')), 9)
        self.assertEqual(set(suite.selected('dxmt')), {'exd', 'turing'})
        self.assertEqual(set(suite.selected('zink')), {'earth', 'sourcevr'})
        with self.assertRaises(ValueError):
            suite.name('../escape')

    def test_archive(self):
        package = self.root / 'package'
        package.mkdir()
        binary = package / 'lib'
        binary.write_bytes(b'one')
        key = suite.archive(package)
        self.assertEqual(key, suite.archive(package))
        binary.write_bytes(b'two')
        payload = suite.ROOT / 'objects' / key / 'payload'
        self.assertEqual((payload / 'lib').read_bytes(), b'one')
        payload.chmod(0o700)
        (package / 'link').symlink_to('/tmp')
        with self.assertRaises(ValueError):
            suite.archive(package)

    def test_timing(self):
        trace = self.root / '1_presented.csv'
        trace.write_text('presented_monotonic_ns\n' + ''.join(f'{i*10000000}\n' for i in range(1,6002)))
        self.assertEqual(suite.metrics(self.root, 120)['present_hz'], 100)
        (self.root / '2_presented.csv').touch()
        self.assertEqual(suite.metrics(self.root, 120), {})

    def test_comparison(self):
        a = dict(status='pass', metrics=dict(present_hz=120, p95_ms=9))
        b = dict(status='pass', metrics=dict(present_hz=100, p95_ms=10))
        self.assertTrue(suite.verdict(a,b,True).startswith('review'))
        self.assertEqual(suite.verdict(a,b,False), 'conditions differ')
        self.assertEqual(suite.verdict(a,dict(status='fail'),True), 'regression')
        self.assertEqual(suite.verdict(a,dict(status='blocked'),True), 'blocked')

    def test_guided_report(self):
        suite.snapshot_path('demo').parent.mkdir(parents=True)
        suite.write(suite.snapshot_path('demo'), {})
        suite.write(self.root / 'selected-launch-stack.json', {})
        with patch.object(suite, 'SUPPORT', self.root), patch.object(suite, 'PLUGIN', Path(__file__)), \
             patch.object(suite, 'HELPER', __file__, create=True), patch.object(suite, 'validate'), \
             patch.object(suite, 'current', return_value={}), patch.object(suite, 'cli', return_value='Developer'), \
             patch('builtins.input', side_effect=['blocked','<unavailable>','skip']):
            for label in ('a','b'):
                suite.main(['test','run','--suite','exd','--stack','demo','--run', label])
            self.assertEqual(suite.main(['test','compare','a','b']), 0)
        page = (suite.ROOT / 'runs/b/against-a.html').read_text()
        self.assertIn('&lt;unavailable&gt;', page)
        self.assertIn('untested', page)


if __name__ == '__main__':
    unittest.main()
