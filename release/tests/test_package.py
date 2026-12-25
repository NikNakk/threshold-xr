import importlib.util
import json
import shutil
from pathlib import Path
import sys
import subprocess
import tarfile
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('package', Path(__file__).parents[1] / 'package.py')
package = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package)


class PackageTests(unittest.TestCase):
    def test_native_release_requires_both_hosts_and_records_them(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            prefix = root / 'prefix'
            (prefix / 'bin').mkdir(parents=True)
            output = root / 'output'
            for name in ('quest_host', 'alyx_host', 'threshold-run'):
                host = prefix / 'bin' / name
                host.write_text('#!/bin/sh\nexit 0\n')
                host.chmod(0o755)
            artifact = package.package('threshold-runtime', 'test', 'macos-arm64', 'native-hosts', prefix, output)
            manifest = package.manifest('threshold-runtime', 'test', 'a' * 40,
                'https://github.com/NikNakk/threshold-runtime/actions/runs/1',
                [output / 'macos-arm64.json'], output)
            value = json.loads(manifest.read_text())
            self.assertEqual(value['provides']['android_host'], 'bin/quest_host')
            self.assertEqual(value['provides']['linux_host'], 'bin/alyx_host')
            with tarfile.open(output / artifact['name']) as archive:
                self.assertIn('threshold-runtime/bin/quest_host', archive.getnames())
                self.assertIn('threshold-runtime/bin/alyx_host', archive.getnames())
            (prefix / 'bin/alyx_host').unlink()
            with self.assertRaisesRegex(ValueError, 'both executable hosts'):
                package.package('threshold-runtime', 'test', 'macos-arm64', 'native-hosts', prefix, output)

    def build_shared(self, path, symbol, dependency=None):
        source = path.with_suffix('.c')
        source.write_text(f'int {symbol}(void) {{ return 1; }}' if dependency is None else
                          f'extern int shared(void); int {symbol}(void) {{ return shared(); }}')
        subprocess.run(['clang', '-dynamiclib', '-o', str(path), str(source),
                        '-install_name', str(path), *([str(dependency)] if dependency else [])],
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_shared_dependency_is_reused_after_its_copy_is_relocated(self):
        with tempfile.TemporaryDirectory(prefix='relocation with spaces ') as temporary:
            root = Path(temporary).resolve()
            prefix, external = root / 'prefix', root / 'external'
            prefix.mkdir()
            external.mkdir()
            shared = external / 'libshared.dylib'
            self.build_shared(shared, 'shared')
            self.build_shared(prefix / 'liba.dylib', 'a', shared)
            self.build_shared(prefix / 'libb.dylib', 'b', shared)
            package.relocate(prefix)
            copy = prefix / 'lib/libshared.dylib'
            self.assertTrue(copy.is_file())
            self.assertNotEqual(package.digest(copy), package.digest(shared))
            for name in ('liba.dylib', 'libb.dylib'):
                dependencies = subprocess.check_output(['otool', '-L', str(prefix / name)], text=True)
                self.assertIn('@loader_path/lib/libshared.dylib', dependencies)
                self.assertNotIn(str(external), dependencies)

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_distinct_dependencies_with_the_same_name_still_fail(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            prefix = root / 'prefix'
            prefix.mkdir()
            for number, symbol in ((1, 'a'), (2, 'b')):
                external = root / str(number)
                external.mkdir()
                shared = external / 'libshared.dylib'
                self.build_shared(shared, 'shared')
                self.build_shared(prefix / f'lib{symbol}.dylib', symbol, shared)
            with self.assertRaisesRegex(ValueError, 'Dylib name collision'):
                package.relocate(prefix)

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_wine_libraries_stay_host_provided_for_dxmt_only(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            wine, prefix = root / 'wine', root / 'prefix'
            wine.mkdir()
            (prefix / 'x86_64-unix').mkdir(parents=True)
            source = root / 'winemac.c'
            source.write_text('int shared(void) { return 1; }')
            subprocess.run(['clang', '-dynamiclib', '-o', str(wine / 'winemac.so'), str(source),
                            '-install_name', '@rpath/winemac.so'], check=True, capture_output=True)
            unix = prefix / 'x86_64-unix/winemetal.so'
            source = root / 'winemetal.c'
            source.write_text('extern int shared(void); int metal(void) { return shared(); }')
            subprocess.run(['clang', '-dynamiclib', '-o', str(unix), str(source), str(wine / 'winemac.so'),
                            '-install_name', '@rpath/winemetal.so', '-Wl,-rpath,@loader_path/'],
                           check=True, capture_output=True)
            with self.assertRaisesRegex(ValueError, 'Unresolved dependency @rpath/winemac.so'):
                package.relocate(prefix)
            package.relocate(prefix, package.HOST_PROVIDED['dxmt'])
            dependencies = subprocess.check_output(['otool', '-L', str(unix)], text=True)
            self.assertIn('@rpath/winemac.so', dependencies)
            self.assertFalse((prefix / 'lib/winemac.so').exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_dxmt_keeps_threshold_foveation_beside_winemetal(self):
        # NotProton's composition bundles the library only while the reference is @rpath.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            build, unix = root / 'tf/lib', root / 'prefix/x86_64-unix'
            build.mkdir(parents=True)
            unix.mkdir(parents=True)
            library = build / 'libthreshold_foveation.1.dylib'
            source = root / 'tf.c'
            source.write_text('int tf(void) { return 1; }')
            subprocess.run(['clang', '-dynamiclib', '-o', str(library), str(source),
                            '-install_name', '@rpath/libthreshold_foveation.1.dylib'], check=True, capture_output=True)
            source = root / 'winemetal.c'
            source.write_text('extern int tf(void); int metal(void) { return tf(); }')
            module = unix / 'winemetal.so'
            subprocess.run(['clang', '-dynamiclib', '-o', str(module), str(source), str(library),
                            '-install_name', '@rpath/winemetal.so', '-Wl,-rpath,' + str(build)],
                           check=True, capture_output=True)
            shutil.copy2(library, unix / library.name)
            package.relocate(root / 'prefix', package.HOST_PROVIDED['dxmt'])
            dependencies = subprocess.check_output(['otool', '-L', str(module)], text=True)
            self.assertIn('@rpath/libthreshold_foveation.1.dylib', dependencies)
            self.assertNotIn(str(build), subprocess.check_output(['otool', '-l', str(module)], text=True))
            self.assertFalse((root / 'prefix/lib').exists())

    def test_archive_and_manifest_hash_actual_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            prefix = root / 'prefix'
            prefix.mkdir()
            (prefix / 'openvr_api.dll').write_bytes(b'fixture')
            output = root / 'output'
            artifact = package.package('xrizer', 'test', 'windows-x86_64', 'openvr-runtime', prefix, output)
            with tarfile.open(output / artifact['name']) as archive:
                self.assertEqual(archive.getnames(), ['xrizer', 'xrizer/openvr_api.dll'])
            self.assertEqual(artifact['sha256'], package.digest(output / artifact['name']))
            with self.assertRaisesRegex(ValueError, 'Incomplete'):
                package.manifest('xrizer', 'test', 'a' * 40,
                                 'https://github.com/NikNakk/xrizer/actions/runs/1',
                                 [output / 'windows-x86_64.json'], output)

    def test_safe_links_preserved_and_escaping_links_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            prefix = root / 'prefix'
            prefix.mkdir()
            (prefix / 'file.dll').write_bytes(b'fixture')
            (prefix / 'link.dll').symlink_to('file.dll')
            package.validate_tree(prefix)
            (prefix / 'escape.dll').symlink_to('../outside')
            with self.assertRaises(ValueError):
                package.validate_tree(prefix)

    def test_absolute_manifest_paths_are_rewritten(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'lib').mkdir()
            (root / 'lib/driver.dylib').write_bytes(b'fixture')
            path = root / 'icd.json'
            path.write_text(json.dumps({'ICD': {'library_path': '/build/driver.dylib'}}))
            package.relative_manifests(root)
            self.assertEqual(json.loads(path.read_text())['ICD']['library_path'], 'lib/driver.dylib')

    def test_external_manifest_paths_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'icd.json').write_text('{"ICD":{"library_path":"../../outside.dylib"}}')
            with self.assertRaises(ValueError):
                package.relative_manifests(root)

    def test_public_archive_excludes_unreviewed_steam_bridge(self):
        with tempfile.TemporaryDirectory() as temporary:
            prefix = Path(temporary)
            (prefix / 'lsteamclient.dll').write_bytes(b'fixture')
            with self.assertRaisesRegex(ValueError, 'Excluded'):
                package.public_distribution_check(prefix)

    def test_public_archive_excludes_sdk_source_directories(self):
        with tempfile.TemporaryDirectory() as temporary:
            prefix = Path(temporary)
            (prefix / 'steamworks_sdk_147').mkdir()
            (prefix / 'steamworks_sdk_147/header.h').write_text('fixture')
            with self.assertRaisesRegex(ValueError, 'Excluded'):
                package.public_distribution_check(prefix)

    def test_our_steam_stand_in_is_not_confused_with_valves_client(self):
        with tempfile.TemporaryDirectory() as temporary:
            prefix = Path(temporary)
            (prefix / 'mwxr-steam.exe').write_bytes(b'fixture')
            package.public_distribution_check(prefix)

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_package_verifies_explicit_platform_over_env(self):
        import os
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            prefix, output = root / 'prefix', root / 'output'
            prefix.mkdir()
            source = root / 'driver.c'
            source.write_text('int drv(void) { return 1; }')
            subprocess.run(['clang', '-arch', 'x86_64', '-mmacosx-version-min=14.0', '-dynamiclib', '-o', str(prefix / 'libdrv.dylib'),
                            str(source), '-install_name', '@rpath/libdrv.dylib'],
                           check=True, capture_output=True)
            previous = os.environ.get('PLATFORM')
            os.environ['PLATFORM'] = 'macos-arm64'
            try:
                artifact = package.package('kosmickrisp', 'test', 'macos-x86_64', 'vulkan-driver', prefix, output)
                self.assertEqual(artifact['platform'], 'macos-x86_64')
            finally:
                if previous is None:
                    os.environ.pop('PLATFORM', None)
                else:
                    os.environ['PLATFORM'] = previous

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O versions require macOS')
    def test_files_needing_a_newer_macos_are_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            prefix = Path(temporary).resolve()
            source = prefix / 'library.c'
            source.write_text('int library(void) { return 1; }')

            def build(name, *flags):
                subprocess.run(['clang', *flags, '-dynamiclib', '-o', str(prefix / name), str(source)],
                               check=True, capture_output=True)
            build('oldest.dylib', '-arch', 'x86_64', '-mmacosx-version-min=10.13')
            build('ours.dylib', '-mmacosx-version-min=14.0')
            package.check_minimum_macos(prefix)
            build('new.dylib', '-mmacosx-version-min=15.0')
            with self.assertRaisesRegex(ValueError, 'than 14.0: new.dylib needs macOS 15.0$'):
                package.check_minimum_macos(prefix)

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation requires macOS')
    def test_symlinked_dependency_reuses_staged_client_name(self):
        # Simulates Homebrew's libvulkan.1.dylib -> libvulkan.1.4.363.dylib copied into
        # prefix/lib/libvulkan.1.dylib while libopenxr_monado.dylib links the symlink.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            prefix, external = root / 'prefix', root / 'external'
            (prefix / 'lib').mkdir(parents=True)
            external.mkdir()
            versioned = external / 'libvulkan.1.4.363.dylib'
            self.build_shared(versioned, 'shared')
            symlink = external / 'libvulkan.1.dylib'
            symlink.symlink_to(versioned.name)
            shutil.copy2(symlink, prefix / 'lib/libvulkan.1.dylib')
            runtime = prefix / 'lib/libopenxr_monado.dylib'
            self.build_shared(runtime, 'client', symlink)
            package.relocate(prefix)
            self.assertTrue((prefix / 'lib/libvulkan.1.dylib').is_file())
            self.assertFalse((prefix / 'lib/libvulkan.1.4.363.dylib').exists())
            dependencies = subprocess.check_output(['otool', '-L', str(runtime)], text=True)
            self.assertIn('@loader_path/libvulkan.1.dylib', dependencies)
            self.assertNotIn('libvulkan.1.4.363.dylib', dependencies)

    def test_version_cannot_escape_output(self):
        with self.assertRaises(ValueError):
            package.package('xrizer', '../escape', 'windows-x86_64', 'runtime', '.', '/tmp')


if __name__ == '__main__':
    unittest.main()
