import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/ThresholdXRService/Resources/Regression'))
import alyx_input
import suite
import winegame


class PrivateReplayTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_private_storage_requires_matching_wine_halves(self):
        steam = self.root/'prefix/drive_c/Program Files (x86)/Steam'
        steam.mkdir(parents=True)
        lib = self.root/'lsteamclient.so'
        lib.write_bytes(b'private')
        (steam/'lsteamclient.so').write_bytes(b'original')
        (steam/'lsteamclient.dll').write_bytes(b'x64')
        for system, content in [('system32',b'x64'),('syswow64',b'x86')]:
            dll = self.root/'prefix/drive_c/windows'/system/'lsteamclient.dll'
            dll.parent.mkdir(parents=True)
            dll.write_bytes(content)
        manifest = dict(methods=1218,unix=suite.sha(lib),x86_64=suite.sha(steam/'lsteamclient.dll'),i386='invalid')
        suite.write(self.root/'verified.json',manifest)
        with self.assertRaises(ValueError):
            winegame.private_storage(self.root,steam,{}, {},self.root)
        self.assertEqual((steam/'lsteamclient.so').read_bytes(),b'original')
        manifest['i386'] = suite.sha(dll)
        suite.write(self.root/'verified.json',manifest)
        env = {}
        winegame.private_storage(self.root,steam,env,{},self.root)
        self.assertEqual((steam/'lsteamclient.so').read_bytes(),b'private')
        self.assertEqual(Path(env['TXR_STORAGE_DIR']),self.root/'steam-storage')

    def test_detect_steam_write(self):
        remote = self.root/'Steam/userdata/test/552440/remote'
        remote.mkdir(parents=True)
        with patch.object(suite, 'SUPPORT',self.root/'Threshold XR'):
            before = winegame.steam_state('552440')
            (remote/'PlayerProfile.dat').write_bytes(b'save')
            self.assertNotEqual(before, winegame.steam_state('552440'))
            self.assertEqual(before, winegame.steam_state('348250'))

    def test_earth_assertion_is_not_readiness(self):
        from types import SimpleNamespace
        args = SimpleNamespace(api='earth',output=self.root)
        (self.root/'player.log').write_text('OpenXR session state changed: FOCUSED')
        (self.root/'wineopenxr.log').write_text('err:msvcrt:_wassert')
        with self.assertRaises(ValueError):
            winegame.scene_ready(args,self.root,self.root)

    def test_earth_requires_positive_gpu_evidence(self):
        (self.root/'service.err').write_text('Replay scene ready')
        bridge = self.root/'wineopenxr.log'
        player = self.root/'player.log'
        marker = 'backend=dxmt api=D3D11 zero-copy=yes'
        log = 'opengl32.dll wininet.dll texture type OpenGL libgallium_wgl.dll imported Metal texture'
        report = {'components':{'zink':'digest'}}
        for a, b in [(marker,log+' using CPU copies'), (marker,log.replace('imported Metal texture','')),
                     (marker.replace('yes','no'),log), (marker,log.replace('libgallium_wgl.dll',''))]:
            bridge.write_text(a)
            player.write_text(b)
            with self.assertRaises(ValueError):
                winegame.verify('earth',self.root,report)
        bridge.write_text(marker)
        player.write_text(log)
        winegame.verify('earth',self.root,report)
        self.assertTrue(report['metalImport'] and report['zeroCopySwapchain'])
        self.assertFalse(report['cpuCopy'])

    def test_vulkan_loader_matches_the_monado_client(self):
        manifest = self.root/'client/share/openxr/1/openxr_monado.json'
        manifest.parent.mkdir(parents=True)
        suite.write(manifest, {'runtime':{'library_path':'../../../lib/libopenxr_monado.dylib'}})
        selected = self.root/'stack/libvulkan.1.dylib'
        self.assertEqual(alyx_input.client_vulkan_loader(manifest,selected),selected)
        beside = self.root/'client/lib/libvulkan.1.dylib'
        beside.parent.mkdir()
        beside.write_bytes(b'loader')
        self.assertEqual(alyx_input.client_vulkan_loader(manifest,selected),beside.resolve())

    def test_native_position_and_frame_checks(self):
        report = {'replay':{}}
        log = 'frame 30: HMD valid at (0, 1, 2)\ndone: 31 frames, 0 errors'
        expected = [{'head':[0,0,0,1,0,1,2]}]
        alyx_input.verify(log, expected, report)
        self.assertEqual(report['replay']['playedSamples'],1)
        for altered in [log.replace('30:','29:'),log.replace('1, 2','1, 3'),log.replace('0 errors','1 errors')]:
            with self.assertRaises(ValueError):
                alyx_input.verify(altered, expected, report)


if __name__ == '__main__':
    unittest.main()
