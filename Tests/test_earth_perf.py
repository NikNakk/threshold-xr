import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import earth_perf


class EarthTimings(unittest.TestCase):
    def setUp(self):
        self.log = 'OpenXR session state changed: FOCUSED\n' + ''.join(
            f'GL_TIMING {i%2} 16 {5000*(i+1)} 500 {100 if i%2 else 300}\n'
            for i in range(880))

    def test_end_of_stereo_pair(self):
        t = earth_perf.summarise(self.log, 480, True)
        self.assertEqual(t['fps'], 100)
        self.assertEqual(t['intervals'], 200)
        self.assertEqual(t['overBudget'], {'60':0,'90':0,'120':200})
        self.assertEqual(t['left']['glFinishMs']['p50'], .3)
        self.assertEqual(t['right']['glFinishMs']['p50'], .1)
        self.assertEqual(t['sameTexturePairs'], 200)

    def test_cpu_wait_unmeasured(self):
        t = earth_perf.summarise(self.log, 480, False)
        self.assertIsNone(t['left']['glFinishMs'])

    def test_reject_incomplete_or_disordered(self):
        for log in (self.log[:-30], self.log.replace('FOCUSED','READY'),
                    self.log.replace('1 16','0 16'), self.log.replace('500 300','50 300'),
                    self.log.replace('10000 500','5000 500')):
            with self.assertRaises(ValueError):
                earth_perf.summarise(log, 480, True)
        with self.assertRaises(ValueError):
            earth_perf.summarise(self.log, 300, True)

    def test_nearest_rank(self):
        result = earth_perf.distribution(range(1000,101000,1000))
        self.assertEqual(result, {'mean':50.5,'p50':50.5,'p95':95,'p99':99})


if __name__ == '__main__':
    unittest.main()
