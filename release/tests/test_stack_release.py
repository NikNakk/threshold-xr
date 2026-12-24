import hashlib
import importlib.util
import unittest
from pathlib import Path

RELEASE = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('prepare_stack_release', RELEASE / 'prepare-stack-release.py')
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


def fixture(channel='stable', evidence='PS VR2, Open Brush and Alyx, 30 minutes'):
    manifests, pins = {}, []
    for component, repository in [('monado', 'NikNakk/monado'), ('xrizer', 'NikNakk/xrizer'),
                                   ('kosmickrisp', 'NikNakk/mesa')]:
        tag = f'threshold-{component}-1'
        data = f'{component} manifest'.encode()
        manifests[(repository, tag)] = data
        pins.append(dict(component=component, repository=repository, tag=tag,
                         manifest_sha256=hashlib.sha256(data).hexdigest()))
    stack = dict(schema='threshold-xr/stack-1', id=f'stack-{channel}-20261206', channel=channel, releases=pins)
    if evidence:
        stack['verified'] = dict(evidence=evidence, date='2026-12-06')
    return stack, manifests


class StackReleaseTests(unittest.TestCase):
    def test_accepts_a_complete_stable_stack(self):
        stack, manifests = fixture()
        self.assertEqual(prepare.check(stack, manifests), [])
        self.assertIn('PS VR2', prepare.verified_notes(stack))

    def test_experimental_needs_no_evidence(self):
        stack, manifests = fixture('experimental', evidence=None)
        self.assertEqual(prepare.check(stack, manifests), [])

    def test_rejects_stable_without_evidence(self):
        stack, manifests = fixture(evidence=' ')
        self.assertTrue(prepare.check(stack, manifests))

    def test_rejects_tag_channel_mismatch_and_bad_ids(self):
        stack, manifests = fixture()
        stack['channel'] = 'experimental'
        self.assertTrue(prepare.check(stack, manifests))
        for bad in ['stable-20261206', 'stack-stable-2026126', 'stack-nightly-20261206', 'stack-stable-20261206-x',
                    'stack-stable-foveation-20261206', 'stack-experimental-Foveation-20261206',
                    'stack-experimental-a-b-20261206']:
            stack, manifests = fixture()
            stack['id'] = bad
            self.assertTrue(prepare.check(stack, manifests), bad)

    def test_experimental_ids_are_plain(self):
        stack, manifests = fixture()
        stack['channel'] = 'experimental'
        stack['id'] = 'stack-experimental-20261224-2'
        self.assertEqual(prepare.check(stack, manifests), [])
        stack['id'] = 'stack-experimental-foveation-20261224'
        self.assertIn('no longer published', ' '.join(prepare.check(stack, manifests)))

    def test_rejects_changed_or_missing_manifests(self):
        stack, manifests = fixture()
        manifests[('NikNakk/xrizer', 'threshold-xrizer-1')] = b'changed'
        self.assertTrue(prepare.check(stack, manifests))
        stack, manifests = fixture()
        del manifests[('NikNakk/mesa', 'threshold-kosmickrisp-1')]
        self.assertTrue(prepare.check(stack, manifests))

    def test_rejects_stacks_that_cannot_launch_natively(self):
        stack, manifests = fixture()
        stack['releases'] = [pin for pin in stack['releases'] if pin['component'] != 'kosmickrisp']
        self.assertIn('missing kosmickrisp', ' '.join(prepare.check(stack, manifests)))

    def windows_fixture(self, channel='stable'):
        stack, manifests = fixture(channel)
        data = b'bridge manifest'
        manifests[('NikNakk/threshold-wine-xr', 'threshold-bridge-1')] = data
        stack['releases'].append(dict(component='threshold-wine-xr', repository='NikNakk/threshold-wine-xr',
                                      tag='threshold-bridge-1', manifest_sha256=hashlib.sha256(data).hexdigest()))
        return stack, manifests

    def test_windows_stack_records_minimum_and_tested_runners(self):
        stack, manifests = self.windows_fixture()
        self.assertTrue(prepare.check(stack, manifests), 'compatibility information is required')
        stack['windows'] = dict(minimum=dict(crossover='26.3.0.39832', notproton='1.2.8'), tested=[
            dict(runner='crossover', version='26.3.0.39832', notproton='1.2.9'), dict(runner='wine', version='11.0')])
        self.assertEqual(prepare.check(stack, manifests), [])
        notes = prepare.verified_notes(stack)
        self.assertIn('CrossOver 26.3.0.39832 with NotProton 1.2.9', notes)
        self.assertIn('Wine 11.0', notes)

    def test_rejects_tested_runner_below_minimum(self):
        stack, manifests = self.windows_fixture()
        stack['windows'] = dict(minimum=dict(crossover='26.3.0.39832', notproton='1.2.8'),
                                tested=[dict(runner='crossover', version='26.2.0.1', notproton='1.2.9')])
        self.assertIn('below', ' '.join(prepare.check(stack, manifests)))

    def test_stable_stacks_do_not_pin_wine(self):
        stack, manifests = fixture()
        data = b'wine manifest'
        manifests[('NikNakk/wine-crossover', 'threshold-wine-1')] = data
        stack['releases'].append(dict(component='wine', repository='NikNakk/wine-crossover', tag='threshold-wine-1',
                                      manifest_sha256=hashlib.sha256(data).hexdigest()))
        self.assertIn('do not pin Wine', ' '.join(prepare.check(stack, manifests)))

    def test_version_comparison(self):
        self.assertTrue(prepare.at_least('27.0.0.41303-fex', '26.3.0.39832'))
        self.assertTrue(prepare.at_least('1.2.10', '1.2.9'))
        self.assertFalse(prepare.at_least('1.2', '1.2.1'))


if __name__ == '__main__':
    unittest.main()
