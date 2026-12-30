import argparse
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

    def tool(self, name, build, flavor='fex', installed=True):
        folder = self.root/'Steam/compatibilitytools.d'/name
        folder.mkdir(parents=True)
        (folder/'build').write_text(build + '\n')
        (folder/'flavor').write_text(flavor + '\n')
        if installed:
            (self.root/'runners'/f'crossover-{build}'/'CrossOver').mkdir(parents=True)

    def runner(self):
        return winegame.fex_runner(self.root/'Steam', self.root/'runners')

    def test_runner_follows_installed_tool(self):
        with self.assertRaisesRegex(ValueError, 'No NotProton FEX tool'):
            self.runner()
        self.tool('old', '27.0.0.9999-fex')
        self.tool('intel', '28.0.0.1', flavor='rosetta')
        self.assertEqual(self.runner()[0], '27.0.0.9999-fex')
        self.tool('new', '27.0.0.41531-fex')
        self.assertEqual(self.runner(), ('27.0.0.41531-fex',
            self.root/'runners/crossover-27.0.0.41531-fex/CrossOver'))

    def test_runner_skips_missing_folder(self):
        self.tool('new', '27.0.0.41531-fex', installed=False)
        with self.assertRaisesRegex(ValueError, '41531-fex is chosen in Steam'):
            self.runner()
        self.tool('old', '27.0.0.41428-fex')
        self.assertEqual(self.runner()[0], '27.0.0.41428-fex')

    def client(self, folder, tag):
        manifest = self.root/folder/'payload/share/openxr/1/openxr_monado.json'
        manifest.parent.mkdir(parents=True)
        suite.write(manifest, dict(runtime=dict(library_path='../../../lib/client.dylib')))
        library = self.root/folder/'payload/lib/client.dylib'
        library.parent.mkdir()
        library.write_bytes(b'\0' + tag.encode() + b'\0')
        return manifest

    def test_client_matches_replay_service(self):
        old, new = 'v25.1.0-2971-g2b65a3187', 'v25.1.0-3103-g01c448231'
        service = self.root/'monado-service'
        service.write_bytes(b'\0' + old.encode() + b'\0')
        packages = self.root/'packages'
        same = self.client('same', old)
        self.assertEqual(probe.matching_client(service, same, packages), (same, old))
        installed = self.client('installed', new)
        with self.assertRaisesRegex(ValueError, f'{old}.*{new}.*Omit --replay-service'):
            probe.matching_client(service, installed, packages)
        self.client('packages/a', new)
        saved = self.client('packages/b', old)
        self.assertEqual(probe.matching_client(service, installed, packages), (saved, old))
        service.write_bytes(b'no build')
        with self.assertRaisesRegex(ValueError, 'Cannot read'):
            probe.matching_client(service, installed, packages)

    def test_client_beside_service_is_used(self):
        tag = 'v25.1.0-3103-g01c448231'
        beside = self.client('build', tag + '-dirty')
        service = self.root/'build/payload/bin/monado-service'
        service.parent.mkdir()
        service.write_text(tag + '-dirty')
        installed = self.client('installed', tag)
        self.assertEqual(probe.matching_client(service, installed, self.root/'none'), (beside, tag + '-dirty'))

    def test_simulated_controllers(self):
        service = self.root/'monado-service'
        service.write_text('REMOTE_CONTROLLERS')
        self.assertEqual(probe.simulated_controllers(None, service), 'sense')
        self.assertEqual(probe.simulated_controllers('index', service), 'index')
        service.write_text('v25.1.0-3103-g01c448231')
        self.assertEqual(probe.simulated_controllers(None, service), 'index')
        with self.assertRaisesRegex(ValueError, '3103.*cannot simulate Sense'):
            probe.simulated_controllers('sense', service)

    def test_replay_uses_the_selected_release(self):
        tag = 'v25.1.0-3103-g01c448231'
        installed = self.client('installed', tag)
        service, other = self.root/'monado-service', self.root/'other-service'
        everything = ('REMOTE_REPLAY_FRAMES REMOTE_REPLAY_APP_DIR REMOTE_REPLAY_READY REMOTE_REPLAY_GAZE '
                      'XRT_COMPOSITOR_ASW_MOTION ' + tag)
        def pick(content=everything, api='hl2vr', chosen=None, sweep=None, asw=False):
            service.write_text(content)
            return probe.replay_service(argparse.Namespace(api=api, replay_service=chosen, replay_foveation=sweep,
                                                           asw_motion=asw), service, installed)
        self.assertEqual(pick(), (service, installed, tag))
        other.write_text(everything)
        self.assertEqual(pick(chosen=other)[0], other)
        self.assertEqual(pick('REMOTE_REPLAY_FRAMES ' + tag, api='metal')[0], service)
        for name, options in [('REMOTE_REPLAY_FRAMES',dict(api='metal')), ('REMOTE_REPLAY_APP_DIR',dict(api='openbrush')),
                              ('REMOTE_REPLAY_READY',{}), ('REMOTE_REPLAY_GAZE',dict(sweep='sweep')),
                              ('XRT_COMPOSITOR_ASW_MOTION',dict(asw=True))]:
            with self.assertRaisesRegex(ValueError, f'{tag}.*too old.*{name}'):
                pick(everything.replace(name, ''), **options)
        with self.assertRaisesRegex(ValueError, 'No Monado service'):
            pick(chosen=self.root/'missing')

    def test_mismatch_stops_before_copying(self):
        support = self.root/'support'
        service = self.root/'monado-service'
        service.write_bytes(b'REMOTE_REPLAY_FRAMES REMOTE_REPLAY_APP_DIR REMOTE_REPLAY_READY '
                            b'v25.1.0-2971-g2b65a3187')
        installed = self.client('installed', 'v25.1.0-3103-g01c448231')
        support.mkdir()
        suite.write(support/'selected-launch-stack.json', dict(id='stack', monado_build_tag='x',
            artifacts={'monado/macos-arm64':'/none'},
            native=dict(components=dict(monado_client_manifest=str(installed)))))
        out = self.root/'trial'
        argv = ['probe','hl2vr','--replay','clip','--output',str(out),'--replay-service',str(service)]
        with patch.object(sys,'argv',argv), patch.object(suite,'SUPPORT',support), \
                patch.object(suite,'cli_hardware',return_value='mac'), \
                patch.object(winegame,'prepare') as copy:
            self.assertEqual(probe.main(), 1)
            copy.assert_not_called()
        report = suite.read(out/'report.json')
        self.assertEqual(report['stage'], 'preflight')
        self.assertIn('2971', report['failure'])

    def test_storage_library_must_fit_prefix(self):
        folder, windows, steam = (self.root/n for n in ('storage','windows','steam'))
        files = {'unix':folder/'lsteamclient.so', 'x86_64':windows/'system32/lsteamclient.dll',
                 'i386':windows/'syswow64/lsteamclient.dll'}
        for key,path in files.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(key)
        steam.mkdir()
        (steam/'lsteamclient.dll').write_text('x86_64')
        suite.write(folder/'verified.json', dict(methods=1218, **{k:suite.sha(p) for k,p in files.items()}))
        self.assertIsNone(winegame.storage_mismatch(folder, windows, steam))
        files['i386'].write_text('updated')
        self.assertIn('i386', winegame.storage_mismatch(folder, windows, steam))
        files['i386'].unlink()
        self.assertIn('missing', winegame.storage_mismatch(folder, windows, steam))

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
