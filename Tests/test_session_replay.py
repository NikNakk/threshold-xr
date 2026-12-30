import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import replay


class SessionReplayTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)/'session.jsonl'
        self.header = dict(format='monado-session-record', version=2, pose_space='root')
        self.rows = []
        for i, t in enumerate((0, .25, .51, .52, 1.0)):
            hand = dict(poses={'XRT_INPUT_PSSENSE_GRIP_POSE':self.pose(1),
                               'XRT_INPUT_PSSENSE_AIM_POSE':self.pose(2)})
            view = dict(self.pose(.032), fov=[-1,1,1,-1])
            self.rows.append(dict(t=t, head=self.pose(t), views=[view,view], left=hand, right=hand))
        self.rows[1]['mark'] = 3
        for i,v in ((0, .6), (2,1), (3,0)):
            self.rows[i]['right']['in'] = {'XRT_INPUT_PSSENSE_TRIGGER_VALUE':v}

    def pose(self,x):
        return dict(p=[x,0,0],q=[0,0,0,1],v=1)

    def clip(self):
        self.path.write_text(''.join(json.dumps(v)+'\n' for v in [self.header,*self.rows]))
        return replay.compile_clip(self.path, mark=3, seconds=.75)

    def test_height_adjusts_all_tracked_poses_only(self):
        original, before, _ = self.clip()
        shifted, after, _ = replay.compile_clip(self.path, mark=3, seconds=.75, height_offset=1.2)
        self.assertNotEqual(original, shifted)
        for a,b in zip(before, after):
            a['head'][5] += 1.2
            for hand in ('left','right'):
                for pose in ('aim','grip'):
                    a[hand][pose][5] += 1.2
            self.assertEqual(a,b)

    def test_sparse_inputs_and_aim(self):
        data, rows, marks = self.clip()
        self.assertEqual(marks[3], .25)
        self.assertEqual(len(data), 432*len(rows))
        self.assertEqual(rows[0]['right']['inputs'][0], .6)
        self.assertEqual(rows[0]['head'][4], .25)
        self.assertEqual(rows[0]['left']['grip'][4], 1)
        self.assertEqual(rows[0]['left']['aim'][4], 2)
        self.assertEqual([r['right']['inputs'][0] for r in rows if r['t'] in (.51,.52)], [1,0])
        self.assertEqual(self.clip()[0], data)

    def test_right_stick_click_depends_on_controllers(self):
        self.rows[0]['left']['in'] = self.rows[0]['right']['in'] = {'XRT_INPUT_PSSENSE_THUMBSTICK_CLICK':1}
        grip = [0,0,0,1,0,0,0]
        state = self.rows[0]['right']['in']
        def buttons(left, sense):
            flags = replay.controller(state, grip, left, sense)[0][-16:]
            return flags[10], flags[12]  # stick click, trackpad touch
        self.assertEqual(buttons(False, False), (0, 1))
        self.assertEqual(buttons(False, True), (1, 0))
        self.assertEqual(buttons(True, False), (1, 0))
        self.assertEqual(buttons(True, True), (1, 0))
        index = self.clip()[0]
        self.assertNotEqual(index, replay.compile_clip(self.path, mark=3, seconds=.75, sense=True)[0])

    def test_invalid_recording(self):
        self.rows[1]['head']['v'] = 0
        with self.assertRaises(ValueError):
            self.clip()
        self.rows[1]['head']['v'] = 1
        self.rows[2]['t'] = .25
        with self.assertRaises(ValueError):
            self.clip()

    def test_missing_or_wrong_observations(self):
        _, rows, _ = self.clip()
        for text in ('', 'replay=0 1', 'replay=0 ' + '0 '*69):
            with self.assertRaises(ValueError):
                replay.verify(text, rows[:1])


if __name__ == '__main__':
    unittest.main()
