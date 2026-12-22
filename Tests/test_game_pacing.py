from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'Sources/ThresholdXRService/Resources/Regression'))
import game_pacing


class GamePacingTests(unittest.TestCase):
    def test_motion_window_and_compositor_bound(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def trace(name, header, row):
                (root/f'monado_psvr2_1_{name}.csv').write_text(header+'\n'+''.join(
                    row(i,i*20000000)+'\n' for i in range(1,401)))
            (root/'service.err').write_text(''.join(f'Replay stereo frame={i} path=test\n' for i in [101,191,281]))
            trace('client_frame_map','client_slot,system_frame_id,client_frame_id,reused,system_display_time_ns',
                  lambda i,t:f'0,{i},{i},0,{t+10000000}')
            trace('app_pacing','session_id,event,client_frame_id,event_ns,wake_ns',
                  lambda i,t:f'1,predict,{i},{t},{t}')
            trace('compositor_gpu','frame_id,gpu_duration_ns',lambda i,t:f'{i},2500000')
            trace('frame_pipeline','frame_id,event,desired_present_ns',lambda i,t:f'{i},predict_result,{t+3000000}')
            trace('renderer_stage','frame_id,stage,begin_ns',lambda i,t:f'{i},queue_submit,{t}')
            with (root/'monado_psvr2_1_renderer_stage.csv').open('a') as f:
                f.write('-1,target_acquire,0\n')
            r = game_pacing.measure(root)
            self.assertEqual((r['frames'],r['distinctClientFrames'],r['immediate']),(120,120,120))
            self.assertEqual((r['fps'],r['p95Ms'],r['wakeToPredictedDisplayMedianMs']),(50,20,10))
            self.assertEqual((r['optimisticSlackP05Ms'],r['gpuP95Ms']),(.5,2.5))
            (root/'service.err').write_text('')
            with self.assertRaises(ValueError):
                game_pacing.measure(root)


if __name__ == '__main__':
    unittest.main()
