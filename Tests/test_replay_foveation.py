import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'Sources/ThresholdXRService/Resources/Regression'))
import replay_foveation as gaze


class ReplayGazeTests(unittest.TestCase):
    def trace(self, source, passes):
        header = (f'Monado image maps on swapchain 0x12: profile=0.3,12,27,2 {source} result=0\n'
                  "kk-implicit: profiles from the OpenXR runtime's images (2 views)\n")
        return header + ''.join(f'kk-flog f{frame}: pass area 0,0 5600x2856 whole 1 resuming 0 '
                                f'use {serial} density {serial} c0 map0\n' for frame, serial in passes)

    def test_game_specific_options(self):
        for game,mode in [('hl2vr','sweep'), ('talos','fixed')]:
            env = {}
            gaze.configure(game,mode,env,Path('trigger'))
            self.assertEqual(env['MWXR_GAZE_FOVEATION_FIXED'], '1' if mode=='fixed' else '0')
            self.assertEqual('KK_IMPLICIT_FRAME_DISCARD' in env, game=='hl2vr')
            self.assertEqual('KK_IMPLICIT_SINGLE' in env, game=='talos')
            self.assertNotIn('TF_PROCESS_PROFILE_SHARE', env)

    def test_fixed_and_sweep(self):
        fixed = self.trace('fixed', [(4,1),(5,1)])
        sweep = self.trace('runtime gaze', [(4,1),(4,1),(5,2),(6,2)])
        self.assertEqual(gaze.verify('fixed', fixed)['distinctMaps'], 1)
        self.assertEqual(gaze.verify('sweep', sweep)['mapChanges'], 1)
        with self.assertRaises(ValueError):
            gaze.verify('sweep', fixed)

    def test_rejects_unmapped_stuck_and_mid_frame_change(self):
        for passes in [[], [(1,0),(2,0)], [(1,4),(2,4)], [(1,1),(2,1),(2,2)]]:
            with self.assertRaises(ValueError):
                gaze.verify('sweep', self.trace('runtime gaze', passes))

    def test_fixed_cannot_move(self):
        with self.assertRaises(ValueError):
            gaze.verify('fixed', self.trace('fixed', [(1,1),(2,2)]))


if __name__ == '__main__':
    unittest.main()
