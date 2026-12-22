import json
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'Sources/ThresholdXRService/Resources/Regression'))
import earth_diagnostics as diag


class EarthDiagnostics(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_period_and_frame_reuse(self):
        predict = self.root/'monado_psvr2_7_app_pacing.csv'
        predict.write_text('session_id,event,client_frame_id,predicted_period_ns,wake_ns,event_ns\n' +
                           ''.join(f'1,predict,{i},16666666,200,200\n' for i in range(241,442)))
        mapping = self.root/'monado_psvr2_7_client_frame_map.csv'
        mapping.write_text('client_frame_id,client_slot,reused\n241,0,0\n241,0,1\n242,0,0\n441,0,0\n')
        result = diag.pacing(self.root)
        self.assertEqual(result['predictedPeriodNs'],{'16666666':200})
        self.assertEqual(result['immediate'],200)
        self.assertEqual(result['distinctClientFrames'],2)
        self.assertEqual(result['repeated'],1)
        predict.write_text(predict.read_text().replace('1,predict,440','1,predict,441'))
        with self.assertRaises(ValueError):
            diag.pacing(self.root)

    def test_full_size_color_only(self):
        a = dict(aspect='color',target_extent=[4000,2040],samples=4,count=6)
        data = dict(render_passes=dict(attachments=[a,dict(a,aspect='depth'),dict(a,target_extent=[640,480])]))
        (self.root/'kk.jsonl').write_text(json.dumps(data)+'\n{"unfinished":')
        self.assertEqual(diag.samples(self.root,'2000x2040'),{'4':6})
        with self.assertRaises(ValueError):
            diag.samples(self.root,'1400x1428')


if __name__ == '__main__':
    unittest.main()
