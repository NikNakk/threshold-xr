# SPDX-License-Identifier: MIT
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import package_store as ps


class PackageStoreTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        self.root = self.dir / 'store'
        self.selection = self.dir / 'selected.json'
        self.host = self.dir / 'quest_host'
        self.host.write_text('host version 0')
        self.host.chmod(0o755)
        self.runtime = self.dir / 'runtime.dylib'
        self.runtime.write_bytes(b'\0v25.1.0-1-gabcdef1\0')
        self.recipe = {'monado_build_tag': 'v25.1.0-1-gabcdef1', 'packages': [
            {'name': 'monado', 'files': {'lib/runtime.dylib': str(self.runtime)},
             'generated_json': {'runtime.json': {'runtime': {'library_path': 'lib/runtime.dylib'}}},
             'bindings': {'common': {'monado_client_manifest': 'runtime.json'}}},
            {'name': 'quest-host', 'files': {'bin/quest_host': str(self.host)},
             'bindings': {'android': {'host': 'bin/quest_host'}}}]}

    def snapshot(self, version=None, **kwargs):
        if version is not None:
            self.host.write_text('host version ' + str(version))
        return ps.snapshot_stack(self.root, self.recipe, **kwargs)

    def test_identical_builds_reuse_packages_and_stack(self):
        a = self.snapshot()
        b = self.snapshot()
        self.assertEqual(a['id'], b['id'])
        self.assertEqual(len(list((self.root / 'packages/quest-host').glob('[0-9a-f]' * 64))), 1)
        self.assertEqual(len(list((self.root / 'stacks').glob('*.json'))), 1)

    def test_incremental_snapshot_changes_only_requested_component(self):
        a = self.snapshot()
        self.runtime.write_text('unbuilt runtime edit should not be promoted')
        b = self.snapshot(1, only=['quest-host'], base=a['id'])
        self.assertEqual(a['packages']['monado'], b['packages']['monado'])
        self.assertNotEqual(a['packages']['quest-host'], b['packages']['quest-host'])
        self.assertEqual(len(list((self.root / 'packages/monado').glob('[0-9a-f]' * 64))), 1)

    def test_mutable_build_changes_cannot_change_snapshot(self):
        a = self.snapshot()
        path = Path(a['native']['guest_components']['android']['host'])
        self.host.write_text('overwritten incremental build')
        self.assertEqual(path.read_text(), 'host version 0')
        self.assertNotEqual(path.stat().st_ino, self.host.stat().st_ino)
        ps.effective_stack(a)

    def test_modified_package_fails_verification(self):
        a = self.snapshot()
        host = Path(a['native']['guest_components']['android']['host'])
        host.chmod(0o755)
        host.write_text('corrupt payload')
        with self.assertRaisesRegex(ValueError, 'payload changed'):
            ps.effective_stack(a)

    def test_package_paths_cannot_be_substituted_in_selection(self):
        a = self.snapshot()
        a['native']['guest_components']['android']['host'] = str(self.host)
        with self.assertRaisesRegex(ValueError, 'paths do not match'):
            ps.effective_stack(a)

    def test_live_overrides_layer_over_verified_base_and_resolved_app_pins(self):
        older, base = self.snapshot(), self.snapshot(1)
        ps.override_app(self.root, 'app', 'quest-host', older['id'], 'known build')
        local = json.loads(json.dumps(base))
        local['local_build_base'] = base
        local['local_build_overrides'] = {'questHost': str(self.host)}
        local['native']['guest_components']['android']['host'] = str(self.host)

        resolved = ps.effective_stack(local, 'app')
        self.assertEqual(resolved['native']['guest_components']['android']['host'], str(self.host))
        self.assertEqual(resolved['packages']['quest-host'], older['packages']['quest-host'])
        ps.clear_override(self.root, 'app', 'quest-host')
        self.assertEqual(ps.effective_stack(resolved), resolved)
        self.assertEqual(ps.effective_stack(base), base)
        self.assertEqual(ps.effective_stack(local)['native']['runtime_json'], base['native']['runtime_json'])

    def test_activation_refuses_mismatched_service_and_leaves_selection(self):
        a = self.snapshot()
        ps.atomic_json(self.selection, {'keep': 'previous'})
        with patch.object(ps, 'installed_service', return_value={'tag': 'wrong', 'sha256': ''}):
            with self.assertRaisesRegex(ValueError, 'matching Monado'):
                ps.activate(self.root, a['id'], self.selection)
        self.assertEqual(ps.read_json(self.selection), {'keep': 'previous'})

    def test_activate_and_rollback_replace_only_selection(self):
        a, b = self.snapshot(), self.snapshot(1)
        with patch.object(ps, 'installed_service', return_value={'tag': a['monado_build_tag'], 'sha256': ''}):
            ps.activate(self.root, b['id'], self.selection)
            self.assertEqual(ps.read_json(self.selection)['id'], b['id'])
            ps.activate(self.root, a['id'], self.selection)
            self.assertEqual(ps.read_json(self.selection)['id'], a['id'])
        self.assertEqual(self.host.read_text(), 'host version 1')

    def test_app_override_pins_one_package_and_records_reason(self):
        a, b = self.snapshot(), self.snapshot(1)
        ps.override_app(self.root, 'vrfs', 'quest-host', a['id'], 'regression in new JNI path')
        resolved = ps.effective_stack(b, 'vrfs')
        self.assertEqual(resolved['packages']['quest-host'], a['packages']['quest-host'])
        self.assertEqual(resolved['packages']['monado'], b['packages']['monado'])
        self.assertIn('regression', resolved['app_package_overrides']['quest-host']['reason'])
        self.assertEqual(ps.effective_stack(b, 'other-app')['packages'], b['packages'])
        ps.clear_override(self.root, 'vrfs', 'quest-host')
        self.assertEqual(ps.effective_stack(b, 'vrfs')['packages'], b['packages'])

    def test_prune_protects_current_history_good_pins_and_app_overrides(self):
        versions = [self.snapshot(i) for i in range(6)]
        ps.atomic_json(self.selection, versions[5])
        ps.pin(self.root, versions[0]['id'], 'known-good')
        ps.override_app(self.root, 'vrfs', 'quest-host', versions[1]['id'], 'needed while testing')
        before = ps.prune(self.root, keep_recent=1, selection=self.selection)
        ids = {p['id'] for p in before['packages']}
        self.assertEqual(ids, {versions[2]['packages']['quest-host']['id'], versions[3]['packages']['quest-host']['id']})
        self.assertTrue(ps.package_directory(self.root, 'quest-host', versions[2]['packages']['quest-host']['id']).exists())
        ps.prune(self.root, keep_recent=1, apply=True, selection=self.selection)
        for i in [0, 1, 4, 5]:
            ps.package_manifest(self.root, 'quest-host', versions[i]['packages']['quest-host'])
        self.assertFalse(ps.package_directory(self.root, 'quest-host', versions[2]['packages']['quest-host']['id']).exists())
        self.assertTrue((self.root / 'records/quest-host' / (versions[2]['packages']['quest-host']['id'] + '.json')).is_file())
        self.assertTrue((self.root / 'stacks' / (versions[2]['id'] + '.json')).is_file())

    def test_prune_retains_payloads_needed_by_stack_activation_receipt(self):
        previous, unrelated, active, _ = [self.snapshot(i) for i in range(4)]
        ps.atomic_json(self.selection, active)
        receipt = self.root.parent / 'Backups/StackActivation/receipt.json'
        ps.atomic_json(receipt, {'retainedPackages': [previous['packages'], active['packages']]})
        candidates = ps.prune(self.root, keep_recent=1, selection=self.selection)['packages']
        self.assertEqual({p['id'] for p in candidates}, {unrelated['packages']['quest-host']['id']})

    def test_prune_refuses_while_launcher_holds_usage_lock(self):
        self.snapshot()
        with ps.store_lock(self.root, usage=True):
            with self.assertRaisesRegex(ValueError, 'store is in use'):
                ps.prune(self.root, apply=True, selection=self.selection)

    def test_recipe_cannot_escape_package_root(self):
        self.recipe['packages'][1]['files'] = {'../../escape': str(self.host)}
        with self.assertRaisesRegex(ValueError, 'Unsafe package path'):
            self.snapshot()
        self.assertFalse((self.dir / 'escape').exists())

    def test_store_cannot_adopt_or_prune_an_unrelated_directory(self):
        self.root.mkdir()
        important = self.root / 'save.dat'
        important.write_bytes(b'save')
        with self.assertRaisesRegex(ValueError, 'nonempty directory'):
            self.snapshot()
        with self.assertRaisesRegex(ValueError, 'Not a Threshold'):
            ps.prune(self.root, apply=True)
        self.assertEqual(important.read_bytes(), b'save')

    def test_release_component_update_retains_other_packages(self):
        original = self.snapshot()
        ps.atomic_json(self.selection, original)
        library = self.dir / 'release/xrizer/libxrizer.dylib'
        library.parent.mkdir(parents=True)
        library.write_text('released xrizer')
        document = self.dir / 'release-selection.json'
        ps.atomic_json(document, {'schema': 'threshold-xr/launch-stack-1', 'id': 'released-update',
            'monado_build_tag': original['monado_build_tag'], 'provenance': [],
            'artifacts': {'xrizer/macos-arm64': str(library.parent)},
            'native': {'components': {'xrizer': str(library)}, 'runtime_json': original['native']['runtime_json']}})
        with patch.object(ps, 'DEFAULT_SELECTION', self.selection):
            promoted = ps.adopt_release(self.root, document)
        self.assertEqual(promoted['packages']['quest-host'], original['packages']['quest-host'])
        self.assertEqual(promoted['packages']['monado'], original['packages']['monado'])
        self.assertIn('xrizer', promoted['packages'])
        self.assertEqual(Path(promoted['native']['guest_components']['linux']['xrizer']).read_text(), 'released xrizer')

    def test_resolved_app_manifest_does_not_change_when_exception_is_cleared(self):
        a, b = self.snapshot(), self.snapshot(1)
        ps.override_app(self.root, 'vrfs', 'quest-host', a['id'], 'known working')
        resolved = ps.effective_stack(b, 'vrfs')
        ps.clear_override(self.root, 'vrfs', 'quest-host')
        self.assertEqual(ps.effective_stack(resolved, 'vrfs')['packages']['quest-host'], a['packages']['quest-host'])
        with self.assertRaisesRegex(ValueError, 'another application'):
            ps.effective_stack(resolved, 'other')

    def test_windows_selection_keeps_native_defaults_and_retention_roots(self):
        original = self.snapshot()
        ps.atomic_json(self.selection, original)
        document = self.dir / 'windows.json'
        ps.atomic_json(document, {'schema': 'threshold-xr/launch-stack-1', 'id': 'windows-profile',
            'monado_build_tag': original['monado_build_tag'],
            'windows_xr': {'file_hashes': {str(self.host): ps.digest_file(self.host)}, 'environment': {}}})
        ps.select_document(self.root, document, self.selection)
        selected = ps.read_json(self.selection)
        self.assertEqual(selected['native_stack_id'], original['id'])
        self.assertEqual(selected['packages'], original['packages'])
        self.assertIn('windows_xr', ps.effective_stack(selected))
        self.assertFalse(ps.prune(self.root, selection=self.selection)['packages'])

    def test_prepared_route_keeps_release_runner_hosts_and_live_overrides(self):
        release = {'schema': 'threshold-xr/launch-stack-1', 'id': 'release-a',
                   'monado_build_tag': self.recipe['monado_build_tag'], 'framework_runner': '/release/bin/threshold-run',
                   'artifacts': {'monado/macos-arm64': '/release/monado'},
                   'native': {'components': {}, 'guest_components': {'android': {'host': '/release/host'}}}}
        selected = json.loads(json.dumps(release))
        selected['local_build_base'] = release
        selected['local_build_overrides'] = {'questHost': str(self.host)}
        selected['native']['guest_components']['android']['host'] = str(self.host)
        ps.atomic_json(self.selection, selected)
        document = self.dir / 'windows.json'
        for key in ('windows_xr', 'steam_play'):
            route = {'file_hashes': {str(self.host): ps.digest_file(self.host)}, 'custom': [1, 2]}
            ps.atomic_json(document, {'schema': release['schema'], 'id': 'prepared',
                                      'monado_build_tag': release['monado_build_tag'], key: route})
            combined = ps.select_document(self.root, document, self.selection)
            for name in ('native', 'artifacts', 'framework_runner', 'local_build_overrides', 'id'):
                self.assertEqual(combined[name], selected[name])
            self.assertEqual(combined['native_stack_id'], release['id'])
            for item in (combined, combined['local_build_base']):
                self.assertEqual(item[key], route)
                self.assertEqual(set(item).intersection(ps.ROUTE_KEYS), {key})

    def test_combined_selection_is_validated_before_a_single_publish(self):
        stack = self.snapshot()
        previous = self.snapshot(1)
        ps.atomic_json(self.selection, previous)
        route = {'file_hashes': {str(self.host): ps.digest_file(self.host)}}
        document = self.dir / 'combined.json'
        service = {'tag': stack['monado_build_tag'], 'sha256': ''}
        with patch.object(ps, 'installed_service', return_value=service):
            for invalid in [dict(stack, windows_xr=route, monado_build_tag='different'),
                            dict(stack, windows_xr=route, steam_play=route),
                            dict(stack, windows_xr=dict(route, integration='native-steam'))]:
                ps.atomic_json(document, invalid)
                with self.assertRaises(ValueError):
                    ps.select_document(self.root, document, self.selection)
                self.assertEqual(ps.read_json(self.selection), previous)
            ps.atomic_json(document, dict(stack, windows_xr=route))
            with patch.object(ps, 'atomic_json', wraps=ps.atomic_json) as publish:
                result = ps.select_document(self.root, document, self.selection)
                self.assertEqual(publish.call_count, 1)
            self.assertEqual(result['windows_xr'], route)
            self.host.write_text('changed after selection')
            with self.assertRaisesRegex(ValueError, 'changed files'):
                ps.activate(self.root, previous['id'], self.selection)
            self.assertEqual(ps.read_json(self.selection), result)

    def test_manifest_cannot_launch_a_mutable_external_library(self):
        self.recipe['packages'][0]['generated_json']['runtime.json']['runtime']['library_path'] = str(self.runtime)
        with self.assertRaisesRegex(ValueError, 'external runtime library'):
            self.snapshot()

    def test_native_release_updates_hosts_and_bundles_its_runner(self):
        original = self.snapshot()
        ps.atomic_json(self.selection, original)
        directory = self.dir / 'native-release'
        (directory / 'bin').mkdir(parents=True)
        for name in ('quest_host', 'alyx_host', 'threshold-run'):
            path = directory / 'bin' / name
            path.write_text('#!/bin/sh\nexit 0\n')
            path.chmod(0o755)
        document = self.dir / 'native-release.json'
        ps.atomic_json(document, {'schema': 'threshold-xr/launch-stack-1', 'id': 'native-release',
            'monado_build_tag': original['monado_build_tag'], 'provenance': [],
            'framework_runner': str(directory / 'bin/threshold-run'),
            'artifacts': {'threshold-runtime/macos-arm64': str(directory)},
            'native': {'components': {}, 'runtime_json': original['native']['runtime_json'],
                       'guest_components': {'android': {'host': str(directory / 'bin/quest_host')},
                                            'linux': {'host': str(directory / 'bin/alyx_host')}}}})
        with patch.object(ps, 'DEFAULT_SELECTION', self.selection):
            promoted = ps.adopt_release(self.root, document)
        self.assertIn('runtime-tools', promoted['packages'])
        self.assertIn('alyx-host', promoted['packages'])
        self.assertTrue(Path(promoted['framework_runner']).is_relative_to(self.root.resolve()))
        self.assertNotEqual(promoted['framework_runner'], str(directory / 'bin/threshold-run'))
        self.assertEqual(promoted['packages']['monado'], original['packages']['monado'])

    def test_individual_installed_release_update_checks_pin_and_keeps_hosts(self):
        original = self.snapshot()
        ps.atomic_json(self.selection, original)
        directory = self.dir / 'installed/xrizer/test'
        (directory / 'macos-arm64').mkdir(parents=True)
        (directory / 'macos-arm64/libxrizer.dylib').write_text('released runtime')
        manifest = directory / 'threshold-release.json'
        ps.atomic_json(manifest, {'schema': 'threshold-xr/release-1', 'component': 'xrizer',
            'version': 'test', 'commit': 'a' * 40, 'provides': {}})
        with patch.object(ps, 'DEFAULT_SELECTION', self.selection), patch.object(ps, 'activate') as activate:
            ps.use_component_release(self.root, directory, ps.digest_file(manifest))
            promoted = ps.stack_at(self.root, activate.call_args.args[1])
            self.assertEqual(promoted['packages']['quest-host'], original['packages']['quest-host'])
            self.assertIn('xrizer', promoted['packages'])
        with self.assertRaisesRegex(ValueError, 'manifest changed'):
            ps.use_component_release(self.root, directory, '0' * 64)

    def test_launcher_tools_are_a_shared_selection_not_an_app_override(self):
        a = self.snapshot()
        with self.assertRaisesRegex(ValueError, 'Launcher tools are shared'):
            ps.override_app(self.root, 'vrfs', 'runtime-tools', a['id'], 'test')

    def test_dirty_source_diff_is_preserved_without_copying_checkout(self):
        checkout = self.dir / 'sources'
        checkout.mkdir()
        subprocess.run(['git', 'init', '-q', str(checkout)], check=True)
        (checkout / 'test.c').write_text('original\n')
        subprocess.run(['git', '-C', str(checkout), 'add', '.'], check=True)
        subprocess.run(['git', '-C', str(checkout), '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                        'commit', '-qm', 'fixture'], check=True)
        (checkout / 'test.c').write_text('changed\n')
        (checkout / 'new.c').write_text('new source\n')
        source = ps.source_state(self.root, checkout)
        self.assertTrue(source['dirty'])
        archive = self.root / 'source-states' / (source['source_state_sha256'] + '.json.gz')
        import gzip
        record = json.loads(gzip.decompress(archive.read_bytes()))
        self.assertIn('+changed', record['patch'])
        self.assertEqual(record['untracked_sources']['new.c'], 'new source\n')


@unittest.skipUnless(sys.platform == 'darwin', 'Mach-O relocation needs macOS tools')
class SharedVulkanLoaderTests(unittest.TestCase):
    """Monado's client runs inside the app; it must use the stack's one Vulkan loader."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        self.root = self.dir / 'store'
        self.loader = self.build_loader('loader 1')
        (self.dir / 'client.c').write_text('int vkGetInstanceProcAddr(void);\n'
                                           'int client(void) { return vkGetInstanceProcAddr(); }\n')
        self.runtime = self.dir / 'libopenxr_monado.dylib'
        self.link_client(self.loader)
        self.monado = {'name': 'monado', 'files': {'lib/libopenxr_monado.dylib': str(self.runtime)},
                       'generated_json': {'runtime.json': {'runtime': {'library_path': 'lib/libopenxr_monado.dylib'}}},
                       'bindings': {'common': {'monado_client_manifest': 'runtime.json'}}}
        self.vulkan = {'name': 'vulkan-loader', 'files': {'lib/libvulkan.1.dylib': str(self.loader)},
                       'bindings': {'common': {'vulkan_loader': 'lib/libvulkan.1.dylib'}}}

    def build_loader(self, text, version='1.4.363'):
        source = self.dir / 'vk.c'
        source.write_text(f'const char *version = "{text}";\nint vkGetInstanceProcAddr(void) {{ return 1; }}\n')
        loader = self.dir / version / f'libvulkan.{version}.dylib'
        loader.parent.mkdir(exist_ok=True)
        subprocess.check_call(['clang', '-dynamiclib', '-o', str(loader), '-install_name', str(loader), str(source)])
        return loader

    def link_client(self, loader):
        subprocess.check_call(['clang', '-dynamiclib', '-o', str(self.runtime), str(self.dir / 'client.c'), str(loader)])

    def snapshot(self, packages, **kwargs):
        # Monado comes first, as in the real recipes; the store must still link rather than copy.
        return ps.snapshot_stack(self.root, {'monado_build_tag': 'v25.1.0-1-gabcdef1', 'packages': packages}, **kwargs)

    def test_client_links_the_stack_loader_instead_of_a_private_copy(self):
        stack = self.snapshot([self.monado, self.vulkan])
        loader = stack['native']['components']['vulkan_loader']
        runtime = Path(stack['native']['runtime_json']).parent / 'lib/libopenxr_monado.dylib'
        monado = ps.package_manifest(self.root, 'monado', stack['packages']['monado'])
        self.assertEqual(monado['links'], {'vulkan-loader': stack['packages']['vulkan-loader']['id']})
        self.assertFalse([f for f in monado['files'] if 'libvulkan' in f])
        deps = [line.strip().split(' (compatibility', 1)[0]
                for line in subprocess.check_output(['otool', '-L', str(runtime)], text=True).splitlines()[1:]]
        linked = [Path(d.replace('@loader_path', str(runtime.parent))).resolve() for d in deps if 'libvulkan' in d]
        self.assertEqual(linked, [Path(loader).resolve()])
        ps.effective_stack(stack)

    def test_private_loader_copy_is_refused(self):
        # Without a vulkan-loader package Monado freezes its own copy, as the stores made before
        # this rule did; the launcher would then add a second loader to the app process.
        with self.assertRaisesRegex(ValueError, 'more than one Vulkan loader'):
            self.snapshot([self.monado])

    def test_linked_loader_cannot_be_swapped_under_the_client(self):
        stack = self.snapshot([self.monado, self.vulkan])
        self.build_loader('loader 2')
        with self.assertRaisesRegex(ValueError, 'monado links vulkan-loader'):
            self.snapshot([self.monado, self.vulkan], only=['vulkan-loader'], base=stack['id'])

    def test_renamed_copy_of_the_linked_loader_is_the_same_loader(self):
        # Monado releases ship Homebrew's libvulkan.1.dylib for clients beside the
        # libvulkan.1.4.363.dylib their own binaries link: the same library, renamed and re-signed.
        copy = self.dir / 'client-loader' / 'libvulkan.1.dylib'
        copy.parent.mkdir()
        shutil.copyfile(self.loader, copy)
        subprocess.check_call(['install_name_tool', '-id', '@rpath/libvulkan.1.dylib', str(copy)])
        subprocess.check_call(['codesign', '--force', '--sign', '-', str(copy)])
        vulkan = {**self.vulkan, 'files': {'lib/libvulkan.1.dylib': str(copy)}}
        stack = self.snapshot([self.monado, vulkan])
        monado = ps.package_manifest(self.root, 'monado', stack['packages']['monado'])
        self.assertEqual(monado['links'], {'vulkan-loader': stack['packages']['vulkan-loader']['id']})
        self.assertFalse([f for f in monado['files'] if 'libvulkan' in f])
        ps.effective_stack(stack)

    def test_client_built_against_another_loader_is_refused(self):
        self.link_client(self.build_loader('older', version='1.4.300'))
        with self.assertRaisesRegex(ValueError, "not the stack's vulkan-loader"):
            self.snapshot([self.monado, self.vulkan])


if __name__ == '__main__':
    unittest.main()
