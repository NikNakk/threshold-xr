import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import openbrush
import probe
import suite
import winegame


class GameReplayTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_talos_waits_for_level(self):
        log = self.root/'Log/Talos_VR.log'
        log.parent.mkdir()
        self.assertFalse(winegame.ready('talos', self.root))
        log.write_text("Started simulation on 'Content/Talos/Levels/Menu_VR.wld'\n"
                       'Started loading world "Content/Talos/Levels/Cloud_1_03.wld"')
        self.assertFalse(winegame.ready('talos', self.root))
        log.write_text("Started simulation on 'Content/Talos/Levels/Cloud_1_03.wld' in 16 seconds.")
        self.assertTrue(winegame.ready('talos', self.root))

    def test_hl2_rejects_wrong_save_and_partial_load(self):
        log = self.root/'hlvr/console.log'
        log.parent.mkdir()
        lines = ['Loading game from save\\half-life-000.sav...',
                 'Loading game from //MOD/save/d1_trainstation_01.HL1...',
                 'Redownloading all lightmaps']
        log.write_text('\n'.join(lines[:2]))
        self.assertFalse(winegame.ready('hl2vr', self.root))
        log.write_text('\n'.join(lines).replace('000','001'))
        self.assertFalse(winegame.ready('hl2vr', self.root))
        log.write_text('\n'.join(lines))
        self.assertTrue(winegame.ready('hl2vr', self.root))

    def test_copy_does_not_follow_links(self):
        target = self.root/'target'
        target.write_bytes(b'original')
        clone = self.root/'clone'
        clone.mkdir()
        (clone/'link').symlink_to(target)
        new = self.root/'new'
        new.write_bytes(b'new')
        winegame.install(new, clone/'link', clone)
        self.assertEqual(target.read_bytes(), b'original')
        self.assertEqual((clone/'link').read_bytes(), b'new')
        (clone/'parent').symlink_to(self.root)
        with self.assertRaises(ValueError):
            winegame.install(new, clone/'parent/target', clone)

    def test_single_component(self):
        base = self.root/'base'
        base.mkdir()
        (base/'driver.json').touch()
        root = self.root/'active'
        env = dict(VK_DRIVER_FILES=str(root/'driver.json'), VR_OVERRIDE='old')
        self.assertEqual(winegame.substitute(root,env,'kk',base),root)
        self.assertEqual(env,dict(VK_DRIVER_FILES=str(base/'driver.json'),VR_OVERRIDE='old'))
        env['VK_DRIVER_FILES'] = 'unchanged'
        self.assertEqual(winegame.substitute(root,env,'xrizer',base),base)
        self.assertEqual(env['VK_DRIVER_FILES'],'unchanged')
        self.assertTrue(env['VR_OVERRIDE'].endswith('base\\openvr'))

    def test_failure_retries_and_preserves_nonzero_exit(self):
        out = self.root/'trial'
        def run(args):
            hashes = dict(kk='active',xrizer='active')
            result = dict(components=hashes,replay=dict(framesSHA256='clip'))
            if args.base_component:
                hashes[args.base_component] = 'base'
                return dict(result, stage='complete')
            return dict(result,stage='talos',failure='bad image')
        argv = ['probe','talos','--replay','test','--output',str(out),'--isolate-on-failure','--allow-steam-profile-writes']
        with patch.object(sys,'argv',argv), patch.object(probe,'run_once',side_effect=run):
            self.assertEqual(probe.main(),1)
        report = suite.read(out/'report.json')
        self.assertEqual(report['failure'],'bad image')
        self.assertEqual(set(report['retries']),{'kk','xrizer'})
        self.assertTrue(all(v['comparable'] for v in report['retries'].values()))

    def test_steam_profile_protected_before_launch(self):
        out = self.root/'trial'
        argv = ['probe','talos','--replay','x','--output',str(out)]
        with patch.object(sys,'argv',argv), patch.object(probe,'run_once') as launch:
            with self.assertRaises(SystemExit) as stopped:
                probe.main()
            self.assertEqual(stopped.exception.code, 2)
            launch.assert_not_called()
            self.assertFalse(out.exists())

    def test_scene_gate_rejects_a_different_world(self):
        log = self.root/'Log/Talos_VR.log'
        log.parent.mkdir()
        log.write_text("Started simulation on 'Content/Talos/Levels/Cloud_1_01.wld'")
        self.assertFalse(winegame.ready('talos', self.root))
        self.assertTrue(winegame.ready('talos', self.root, 'Cloud_1_01'))

    def test_gate_requires_each_view(self):
        before, after = self.root/'before', self.root/'after'
        for folder in (before, after):
            folder.mkdir()
            captures = {}
            for name in openbrush.NAMES:
                value = 0 if folder == after and name == '2-right.ppm' else 128
                path = folder/name
                path.write_bytes(b'P6\n8 8\n255\n' + bytes([value])*192)
                captures[name] = suite.sha(path)
            suite.write(folder/'report.json',dict(api='hl2vr',stage='complete',warmup=120,
                replay=dict(framesSHA256='clip'),hardwareModel='mac',operatingSystem='macOS',
                checkpoints=[0,1,2],appFiles={},probeSHA256='game',captures=captures,diagnostics=[]))
        argv = ['probe','compare-game',str(before),str(after)]
        with patch.object(sys,'argv',argv):
            self.assertEqual(probe.main(),0)
        with patch.object(sys,'argv',argv+['--min-ssim','0.8']):
            self.assertEqual(probe.main(),1)
        result = suite.read(after/'against-before.json')
        self.assertEqual(result['belowThreshold'],['2-right.ppm'])
        self.assertFalse(result['passed'])
        self.assertLess(result['minimum'],.01)
        self.assertTrue(openbrush.compare(before, after, result['minimum'])['passed'])

    def test_invalid_threshold(self):
        for v in ('nan','inf','-1.1','1.01'):
            with self.assertRaises(ValueError):
                openbrush.threshold(v)

    def test_completed_visual_difference_triggers_isolation(self):
        out = self.root/'trial'
        def evaluate(args):
            hashes = dict(kk='active',xrizer='active')
            if args.base_component:
                hashes[args.base_component] = 'base'
            return dict(components=hashes,replay=dict(framesSHA256='clip'), stage='complete',
                        comparison=dict(passed=bool(args.base_component)))
        argv = ['probe','hl2vr','--replay','test','--output',str(out),'--isolate-on-failure']
        with patch.object(sys,'argv',argv), patch.object(probe,'evaluate',side_effect=evaluate):
            self.assertEqual(probe.main(),1)
        report = suite.read(out/'report.json')
        self.assertFalse(report['comparison']['passed'])
        self.assertTrue(all(r['comparison']['passed'] for r in report['retries'].values()))
        self.assertEqual(set(report['retries']),{'kk','xrizer'})

    def test_no_cross_game_comparison(self):
        dirs = []
        for name in ('talos','hl2vr'):
            path = self.root/name
            path.mkdir()
            suite.write(path/'report.json',dict(api=name,stage='complete'))
            dirs.append(path)
        with self.assertRaisesRegex(ValueError,'same game'):
            openbrush.compare(*dirs)


if __name__ == '__main__':
    unittest.main()
