import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import openbrush
import suite


class StereoTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)

    def test_ppm_length(self):
        p = self.path/'sample.ppm'
        header = b'P6\n8 8\n255\n'
        p.write_bytes(header + bytes(191))
        with self.assertRaises(ValueError):
            openbrush.ppm(p)
        p.write_bytes(header + bytes(192))
        self.assertEqual(openbrush.ppm(p), (8,8,bytes(192)))

    def test_ssim(self):
        a = (9,10,bytes(270))
        b = (9,10,bytes([255])*270)
        self.assertEqual(openbrush.ssim(a,a), 1)
        self.assertLess(openbrush.ssim(a,b), .001)
        self.assertEqual(openbrush.ssim(a,b), openbrush.ssim(b,a))
        with self.assertRaises(ValueError):
            openbrush.ssim(a,(10,9,b[2]))

    def test_reject_different_clip(self):
        a,b = self.path/'first',self.path/'second'
        for d in (a,b):
            d.mkdir()
            suite.write(d/'report.json', dict(api='openbrush', stage='complete', replay=dict(framesSHA256=d.name)))
        with self.assertRaisesRegex(ValueError, 'differ'):
            openbrush.compare(a,b)


if __name__ == '__main__':
    unittest.main()
