"""Catalogue tests. Everything runs on fixtures; nothing here touches the network."""
import copy
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = Path(__file__).resolve().parent / 'fixtures'
sys.path.insert(0, str(ROOT / 'tools'))

from vrcat.build import BuildError, build, link_keys, same_title, summarise  # noqa: E402
from vrcat.diff import diff, markdown  # noqa: E402
from vrcat.jsonschema import SchemaStore  # noqa: E402
from vrcat.match import match, text  # noqa: E402
from vrcat.refresh import refresh, refresh_source  # noqa: E402
from vrcat.pointer import pointer  # noqa: E402
from vrcat.results import import_results  # noqa: E402
from vrcat.review import accept, pending  # noqa: E402
from vrcat.sources import SOURCES, AwesomeFlat2VR, GitHubReleases, PCVRModsHub, SourceError, SteamStore  # noqa: E402
from vrcat.store import Layout, dumps, load, write  # noqa: E402

HUB_RAW = (FIXTURES / 'hub-catalog.json').read_bytes()
FLAT2VR_RAW = (FIXTURES / 'flat2vr-ports.json').read_bytes()
STEAM = json.loads((FIXTURES / 'steam-appdetails.json').read_text(encoding='utf-8'))
GITHUB = json.loads((FIXTURES / 'github.json').read_text())


class FakeHttp:
    """Answers by URL. A value of None is a 404; an exception is raised."""

    def __init__(self, hub=HUB_RAW, steam=STEAM, github=GITHUB, revision='a' * 40, fail=(), flat2vr=FLAT2VR_RAW):
        self.hub, self.steam, self.github, self.revision, self.fail = hub, steam, github, revision, set(fail)
        self.flat2vr = flat2vr
        self.calls = []

    def sleep(self, seconds):
        pass

    def get(self, url, github=False, attempts=3):
        self.calls.append(url)
        for marker in self.fail:
            if marker in url:
                raise SourceError(f'{url}: HTTP 500')
        if url.endswith('/commits/main'):
            return json.dumps({'sha': self.revision}).encode()
        if 'raw.githubusercontent.com/jrejaud/awesome-flat2vr/' in url:
            return self.flat2vr
        if 'raw.githubusercontent.com' in url:
            return self.hub
        if 'appdetails' in url:
            appid = url.split('appids=')[1].split('&')[0]
            return json.dumps({appid: self.steam[appid]}).encode() if appid in self.steam else json.dumps({appid: {'success': False}}).encode()
        if 'api.github.com/repos/' in url:
            path = url.split('api.github.com/repos/')[1]
            repository = '/'.join(path.split('/')[:2]).split('?')[0]
            entry = self.github.get(repository)
            if entry is None:
                return None
            return json.dumps(entry['releases'] if '/releases' in path else entry['repo']).encode()
        raise AssertionError(f'unexpected URL {url}')


GAME = 'threshold-xr/vr-catalogue-game-1'


def curated_skyrim():
    return {'schema': GAME, 'id': 'skyrim', 'name': 'The Elder Scrolls V: Skyrim', 'editions': [
        {'id': 'special-edition', 'stores': {'steam': [489830]}, 'native_vr': 'no'},
        {'id': 'vr', 'stores': {'steam': [611670]}, 'native_vr': 'yes'}]}


def curated_outer_wilds(**changes):
    implementation = {'id': 'nomaivr', 'name': 'NomaiVR', 'type': 'dedicated_mod', 'editions': ['steam'],
                      'project': {'repository': 'Raicuparta/nomai-vr'},
                      'source_refs': [{'source': 'pcvr-mods-hub', 'key': 'outer-wilds-vr'}]}
    implementation.update(changes)
    return {'schema': GAME, 'id': 'outer-wilds', 'name': 'Outer Wilds',
            'editions': [{'id': 'steam', 'stores': {'steam': [753640]}}], 'implementations': [implementation]}


def record(game='outer-wilds', implementation='outer-wilds/nomaivr', **changes):
    value = {'schema': 'threshold-xr/vr-compatibility-1', 'id': '2026-12-01-test', 'game': game,
             'implementation': implementation, 'status': 'launches', 'basis': 'observed', 'recorded': '2026-12-01',
             'route': 'notproton', 'evidence': [{'kind': 'document', 'ref': 'docs/example.md'}]}
    value.update(changes)
    return value


class Catalogue(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        root = Path(self.temporary.name)
        shutil.copytree(ROOT / 'schema', root / 'schema')
        self.layout = Layout(root)
        for folder in (self.layout.games, self.layout.compatibility, self.layout.sources):
            folder.mkdir(parents=True)
        self.addCleanup(self.temporary.cleanup)
        # The fixture is far smaller than the real catalogue's first-snapshot floor.
        for source in (SOURCES['pcvr-mods-hub'], SOURCES['awesome-flat2vr']):
            self.addCleanup(setattr, source, 'minimum_records', source.minimum_records)
            source.minimum_records = 1

    def game(self, value):
        write(self.layout.games / f'{value["id"]}.json', value)

    def overrides(self, *entries):
        write(self.layout.overrides, {'schema': 'threshold-xr/vr-catalogue-overrides-1', 'overrides': list(entries)})

    def result(self, value):
        path = self.layout.compatibility / value['game'] / f'{value["id"]}.json'
        write(path, value)
        return path

    def refreshed(self, http=None, **kwargs):
        return refresh(self.layout, http or FakeHttp(), **kwargs)

    def built(self):
        return build(self.layout)

    def implementations(self, catalogue):
        return {i['id']: i for i in catalogue['implementations']}

    def games(self, catalogue):
        return {g['id']: g for g in catalogue['games']}


class SchemaTests(Catalogue):
    def test_repository_catalogue_is_valid_and_up_to_date(self):
        layout = Layout()
        schemas = SchemaStore(layout.schema)
        for path in sorted(layout.games.glob('*.json')):
            self.assertEqual(schemas.validate(load(path), 'game.schema.json'), [], path.name)
        for path in sorted(layout.compatibility.glob('*/*.json')):
            self.assertEqual(schemas.validate(load(path), 'compatibility.schema.json'), [], path.name)
        self.assertEqual(dumps(build(layout)), layout.catalogue.read_text(encoding='utf-8'),
                         'catalogue.json is out of date: run catalogue/vrcat.py build')

    def test_invalid_curated_game_is_rejected(self):
        game = curated_outer_wilds(type='magic')
        self.game(game)
        with self.assertRaisesRegex(BuildError, 'is not one of'):
            self.built()

    def test_file_name_must_match_game_id(self):
        write(self.layout.games / 'other.json', curated_outer_wilds())
        with self.assertRaisesRegex(BuildError, 'does not match the file name'):
            self.built()

    def test_unknown_compatibility_fields_are_rejected_and_unknown_values_accepted(self):
        self.game(curated_outer_wilds())
        path = self.result(record(results={'audio': 'unknown', 'head_tracking': 'unknown'}))
        self.assertEqual(len(self.built()['compatibility']), 1)
        write(path, record(made_up_field=True))
        with self.assertRaisesRegex(BuildError, 'unexpected field made_up_field'):
            self.built()
        write(path, record(evidence=[]))
        with self.assertRaisesRegex(BuildError, 'at least 1'):
            self.built()


class AdapterTests(unittest.TestCase):
    def test_title_comparison_ignores_punctuation_and_trademarks(self):
        self.assertTrue(same_title('F.E.A.R.', 'F.E.A.R.'))
        self.assertTrue(same_title('BioShock Remastered', 'BioShock\u2122 Remastered'))
        self.assertTrue(same_title('Spiderman Remastered', 'Marvel\u2019s Spider-Man Remastered'))
        self.assertTrue(same_title('Okami HD', '\u014ckami HD'))
        self.assertFalse(same_title('GTA IV', 'Grand Theft Auto IV: The Complete Edition'))
        self.assertFalse(same_title('Liberty City VR', 'Grand Theft Auto III'))

    def test_hub_parser_keeps_facts_and_drops_store_text(self):
        records, warnings = PCVRModsHub().parse(HUB_RAW)
        by_key = {r['key']: r for r in records}
        self.assertEqual(len(records), 9)
        self.assertEqual(len(warnings), 1, 'the entry without an Id is reported, not fatal')
        outer = by_key['outer-wilds-vr']
        self.assertEqual(outer['steam_appid'], 753640)
        self.assertEqual(outer['tags'], ['openxr'])
        self.assertNotIn('GameInfoText', json.dumps(outer))
        self.assertNotIn('Store text', json.dumps(records))
        self.assertEqual(by_key['okami-vr']['gog_ids'], ['1207658930'])
        self.assertEqual(by_key['okami-vr']['title'], 'Ōkami HD VR')
        self.assertEqual([r['key'] for r in records], sorted(r['key'] for r in records))

    def test_hub_parser_rejects_malformed_documents(self):
        hub = PCVRModsHub()
        with self.assertRaisesRegex(SourceError, 'not JSON'):
            hub.parse(b'{"games": [')
        with self.assertRaisesRegex(SourceError, 'no games list'):
            hub.parse(b'{"items": []}')
        broken = json.dumps({'games': [{'Title': 'x'}] * 3 + [{'Id': 'ok', 'Title': 'Fine'}]}).encode()
        with self.assertRaisesRegex(SourceError, 'malformed'):
            hub.parse(broken)
        duplicate = json.dumps({'games': [{'Id': 'a', 'Title': 'A'}, {'Id': 'a', 'Title': 'B'}]}).encode()
        with self.assertRaisesRegex(SourceError, 'duplicate ids: a'):
            hub.parse(duplicate)

    def test_steam_parser(self):
        steam = SteamStore()
        skyrim = steam.parse(611670, json.dumps({'611670': STEAM['611670']}).encode())
        self.assertEqual(skyrim, {'key': '611670', 'appid': 611670, 'listed': True, 'name': 'The Elder Scrolls V: Skyrim VR',
                                  'type': 'game', 'platforms': ['windows'], 'vr_support': True, 'vr_only': True,
                                  'tracked_controllers': True})
        self.assertEqual(steam.parse(12100, b'{"12100": {"success": false}}'), {'key': '12100', 'appid': 12100, 'listed': False})
        moved = steam.parse(5, json.dumps({'5': {'success': True, 'data': {'steam_appid': 6, 'name': 'Other'}}}).encode())
        self.assertEqual(moved['redirects_to'], 6)
        with self.assertRaises(ValueError):
            steam.parse(5, b'not json')

    def test_github_parser(self):
        github = GitHubReleases()
        entry = GITHUB['Okabintaro/SubmersedVR']
        parsed = github.parse('Okabintaro/SubmersedVR', json.dumps(entry['repo']).encode(), json.dumps(entry['releases']).encode())
        self.assertEqual(parsed, {'key': 'Okabintaro/SubmersedVR', 'licence': 'GPL-3.0',
                                  'release': {'tag': 'v1.1', 'date': '2026-02-03', 'prerelease': True}})
        nomai = GITHUB['Raicuparta/nomai-vr']
        self.assertEqual(github.parse('Raicuparta/nomai-vr', json.dumps(nomai['repo']).encode(), b'[]')['licence'], 'custom')
        self.assertEqual(github.parse('gone/away', None, None), {'key': 'gone/away', 'missing': True})


class Flat2VRAdapterTests(unittest.TestCase):
    def test_keeps_pc_ports_and_facts_and_drops_listing_text(self):
        records, warnings = AwesomeFlat2VR().parse(FLAT2VR_RAW)
        self.assertEqual(warnings, [])
        by_key = {r['key']: r for r in records}
        self.assertEqual(sorted(by_key), ['brand-new-vr', 'nomai-port', 'quake-vr', 'skyrim-port'], 'standalone ports are left out')
        nomai = by_key['nomai-port']
        self.assertEqual(nomai, {
            'key': 'nomai-port', 'name': 'NomaiVR', 'games': ['Outer Wilds'], 'category': 'mod', 'platform': 'pcvr',
            'status': 'stable', 'controls': '6dof', 'authors': ['Raicuparta'], 'version': '2.0.1', 'version_date': '2026-03-01',
            'download_url': 'https://github.com/Raicuparta/nomai-vr/releases/latest',
            'source_url': 'https://github.com/Raicuparta/nomai-vr', 'repository': 'Raicuparta/nomai-vr',
            'licence': 'MIT', 'added_by': 'bot', 'last_checked': '2026-12-01'})
        text = json.dumps(records)
        for dropped in ('Bug text', 'Notes text', 'images/', 'youtube', 'discord'):
            self.assertNotIn(dropped, text)
        self.assertEqual(by_key['quake-vr']['repository'], 'example/QuakeVR', 'a .git suffix is not part of the name')
        self.assertEqual(by_key['quake-vr']['version'], '1.5', 'an unquoted version is kept as text')
        brand = by_key['brand-new-vr']
        self.assertNotIn('download_url', brand, 'only https links are kept')
        self.assertNotIn('version_date', brand, 'a date that is not a date is dropped')

    def test_each_game_of_a_port_is_reviewed_on_its_own(self):
        records, _ = AwesomeFlat2VR().parse(FLAT2VR_RAW)
        by_key = {r['key']: r for r in records}
        self.assertEqual(AwesomeFlat2VR.pairs(by_key['quake-vr']), [('quake-vr.quake', 'Quake'), ('quake-vr.quake-ii', 'Quake II')])
        self.assertEqual(AwesomeFlat2VR.pairs(by_key['nomai-port']), [('nomai-port', 'Outer Wilds')])

    def test_rejects_malformed_documents(self):
        source = AwesomeFlat2VR()
        with self.assertRaisesRegex(SourceError, 'not JSON'):
            source.parse(b'<html>')
        with self.assertRaisesRegex(SourceError, 'not a list'):
            source.parse(b'{"ports": []}')
        good = {'name': 'X', 'games': ['G'], 'platform': 'pcvr'}
        broken = json.dumps([{'name': 'no slug', 'games': ['G'], 'platform': 'pcvr'}] * 2 + [dict(good, slug='ok')]).encode()
        with self.assertRaisesRegex(SourceError, 'malformed'):
            source.parse(broken)
        duplicate = json.dumps([dict(good, slug='a'), dict(good, slug='a')]).encode()
        with self.assertRaisesRegex(SourceError, 'duplicate slugs: a'):
            source.parse(duplicate)


class RefreshTests(Catalogue):
    def test_refresh_writes_snapshots_and_never_touches_compatibility(self):
        self.game(curated_outer_wilds())
        path = self.result(record())
        before = path.read_bytes()
        reports = self.refreshed()
        self.assertEqual([r['status'] for r in reports], ['updated', 'updated', 'updated', 'updated'])
        self.assertEqual(path.read_bytes(), before)
        steam = load(self.layout.source('steam-store'))
        self.assertIn(12110, [r['appid'] for r in steam['records']], 'AppIDs come from every hub field')

    def test_failed_or_empty_source_keeps_previous_snapshot(self):
        self.refreshed()
        snapshot = self.layout.source('pcvr-mods-hub').read_bytes()
        failed = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(hub=b'<html>rate limited</html>'))
        self.assertEqual(failed['status'], 'failed')
        self.assertIn('not JSON', failed['error'])
        empty = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(hub=b'{"games": []}'))
        self.assertEqual((empty['status'], empty['error']), ('failed', 'the source returned no records'))
        down = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(fail=['commits/main']))
        self.assertEqual(down['status'], 'failed')
        self.assertEqual(self.layout.source('pcvr-mods-hub').read_bytes(), snapshot)

    def test_truncated_source_is_refused_unless_allowed(self):
        self.refreshed()
        games = json.loads(HUB_RAW.decode('utf-8-sig'))['games'][:3]
        truncated = json.dumps({'games': games}).encode()
        report = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(hub=truncated))
        self.assertEqual(report['status'], 'failed')
        self.assertIn('expected at least 7', report['error'])
        allowed = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(hub=truncated), allow_shrink=True)
        self.assertEqual(allowed['status'], 'updated')

    def test_first_hub_snapshot_needs_a_plausible_size(self):
        SOURCES['pcvr-mods-hub'].minimum_records = 100
        report = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp())
        self.assertEqual(report['status'], 'failed')
        self.assertFalse(self.layout.source('pcvr-mods-hub').exists())

    def test_new_upstream_revision_with_same_data_changes_nothing(self):
        self.refreshed()
        before = self.layout.source('pcvr-mods-hub').read_bytes()
        report = refresh_source(SOURCES['pcvr-mods-hub'], self.layout, FakeHttp(revision='b' * 40))
        self.assertEqual(report['status'], 'unchanged')
        self.assertEqual(self.layout.source('pcvr-mods-hub').read_bytes(), before)

    def test_steam_lookup_failure_keeps_that_apps_previous_record(self):
        self.refreshed()
        report = refresh_source(SOURCES['steam-store'], self.layout, FakeHttp(fail=['appids=753640&']),
                                context={'appids': [753640, 264710, 611670]})
        self.assertEqual(report['status'], 'updated')
        names = {r['appid']: r.get('name') for r in load(self.layout.source('steam-store'))['records']}
        self.assertEqual(names[753640], 'Outer Wilds')
        self.assertTrue(any('previous record kept' in w for w in report['warnings']))


class MergeTests(Catalogue):
    def setUp(self):
        super().setUp()
        self.game(curated_skyrim())
        self.game(curated_outer_wilds())

    def test_duplicate_games_and_multiple_implementations(self):
        self.refreshed()
        catalogue = self.built()
        subnautica = [i for i in catalogue['implementations'] if i['game'] == 'steam-264710']
        self.assertEqual(sorted(i['id'] for i in subnautica),
                         ['pcvr-mods-hub:subnautica-real', 'pcvr-mods-hub:subnautica-vr', 'steam-264710/native'])
        self.assertEqual(len([g for g in catalogue['games'] if g['id'] == 'steam-264710']), 1)
        types = {i['id']: i['type'] for i in subnautica}
        self.assertEqual(types['pcvr-mods-hub:subnautica-real'], 'generic_injector')
        self.assertEqual(types['steam-264710/native'], 'native')
        real = self.implementations(catalogue)['pcvr-mods-hub:subnautica-real']
        self.assertEqual((real['xr']['stereo'], real['provenance']['xr.stereo']), ('alternate_eye', 'rule:real-vr-alternate-eye'))

    def test_curated_claim_absorbs_the_hub_record(self):
        self.refreshed()
        implementations = self.implementations(self.built())
        self.assertNotIn('pcvr-mods-hub:outer-wilds-vr', implementations)
        nomai = implementations['outer-wilds/nomaivr']
        self.assertEqual(nomai['aliases'], ['pcvr-mods-hub:outer-wilds-vr'])
        self.assertEqual(nomai['xr']['motion_controls'], 'yes')
        self.assertEqual(nomai['provenance']['xr.motion_controls'], 'pcvr-mods-hub')
        self.assertEqual(nomai['provenance']['name'], 'curated')
        self.assertEqual(nomai['licence'], 'custom')

    def test_ambiguous_and_wrong_appids(self):
        self.refreshed()
        catalogue = self.built()
        unresolved = {u['key']: u for u in catalogue['unresolved']}
        self.assertEqual(unresolved['liberty-city-vr']['candidates'], [12100, 12110])
        self.assertEqual(unresolved['half-life-2-vr']['reason'], 'a separate Steam app; the game it needs is not recorded')
        self.assertEqual(unresolved['rom-port-vr']['reason'], 'no Steam AppID')
        self.assertEqual(self.games(catalogue)['hub-liberty-city-vr']['identity'], 'unresolved')
        mismatch = [c for c in catalogue['conflicts'] if c['kind'] == 'name-mismatch']
        self.assertEqual([c['subject'] for c in mismatch], ['steam-3010850'])
        self.assertNotIn('steam-587620', [c['subject'] for c in mismatch], 'Unicode names still share a word')

    def test_override_settles_an_ambiguous_appid_and_records_unlisted_apps(self):
        self.overrides({'target': {'source': 'pcvr-mods-hub', 'key': 'liberty-city-vr'}, 'steam_appid': 12100,
                        'reason': 'The mod needs GTA III files (gta3.exe).'})
        self.refreshed()
        catalogue = self.built()
        self.assertNotIn('liberty-city-vr', [u['key'] for u in catalogue['unresolved']])
        self.assertEqual(self.implementations(catalogue)['pcvr-mods-hub:liberty-city-vr']['game'], 'steam-12100')
        self.assertIn(('appid-unlisted', 'steam-12100#steam'), [(c['kind'], c['subject']) for c in catalogue['conflicts']])
        # The person who wrote the override has seen the other AppID and the title.
        self.assertNotIn('pcvr-mods-hub:liberty-city-vr', [c['subject'] for c in catalogue['conflicts']])
        self.assertNotIn('steam-12100', [c['subject'] for c in catalogue['conflicts']])

    def test_editions_of_the_same_game(self):
        self.refreshed()
        catalogue = self.built()
        skyrim = [i for i in catalogue['implementations'] if i['game'] == 'skyrim']
        self.assertEqual({i['id']: i.get('editions') for i in skyrim},
                         {'pcvr-mods-hub:skyrim-vr': ['vr'], 'skyrim/native': ['vr']})
        self.assertEqual(self.implementations(catalogue)['pcvr-mods-hub:skyrim-vr']['type'], 'other')
        editions = {e['id']: e for e in self.games(catalogue)['skyrim']['editions']}
        self.assertEqual(editions['special-edition']['native_vr'], 'no')

    def test_conflicting_information_keeps_the_curated_value_and_reports_it(self):
        self.game(curated_outer_wilds(xr={'motion_controls': 'no'}))
        self.refreshed()
        catalogue = self.built()
        nomai = self.implementations(catalogue)['outer-wilds/nomaivr']
        self.assertEqual(nomai['xr']['motion_controls'], 'no')
        conflict = [c for c in catalogue['conflicts'] if c['subject'] == 'outer-wilds/nomaivr']
        self.assertEqual(conflict, [{'kind': 'field', 'subject': 'outer-wilds/nomaivr', 'field': 'xr.motion_controls',
                                     'kept': {'source': 'curated', 'value': 'no'},
                                     'other': {'source': 'pcvr-mods-hub', 'value': 'yes'}}])

    def test_override_precedence(self):
        self.overrides(
            {'target': {'source': 'pcvr-mods-hub', 'key': 'gears-uevr'}, 'set': {'type': 'dedicated_mod', 'xr.apis': ['openxr']},
             'reason': 'test'},
            {'target': {'source': 'pcvr-mods-hub', 'key': 'outer-wilds-vr'}, 'set': {'name': 'NomaiVR (override)'}, 'reason': 'test'},
            {'target': {'source': 'pcvr-mods-hub', 'key': 'rom-port-vr'}, 'exclude': True, 'reason': 'test'},
            {'target': {'source': 'pcvr-mods-hub', 'key': 'gone-entry'}, 'exclude': True, 'reason': 'removed upstream'})
        self.refreshed()
        catalogue = self.built()
        implementations = self.implementations(catalogue)
        gears = implementations['pcvr-mods-hub:gears-uevr']
        self.assertEqual((gears['type'], gears['provenance']['type']), ('dedicated_mod', 'override'))
        self.assertEqual(implementations['outer-wilds/nomaivr']['name'], 'NomaiVR (override)', 'overrides beat curated files')
        self.assertNotIn('pcvr-mods-hub:rom-port-vr', implementations)
        self.assertIn(('stale-override', 'pcvr-mods-hub:gone-entry'), [(c['kind'], c['subject']) for c in catalogue['conflicts']])

    def test_compatibility_records_are_kept_as_written_and_summarised(self):
        self.refreshed()
        self.result(record(id='2026-11-01-first', status='playable', recorded='2026-11-01'))
        self.result(record(id='2026-12-01-second', status='launches', recorded='2026-12-01', implementation='pcvr-mods-hub:outer-wilds-vr'))
        self.result(record(id='2026-12-02-idea', status='playable', basis='proposed', route='wine', recorded='2026-12-02'))
        catalogue = self.built()
        nomai = self.implementations(catalogue)['outer-wilds/nomaivr']
        self.assertEqual(nomai['txr'], [
            {'route': 'notproton', 'status': 'launches', 'record': 'outer-wilds/2026-12-01-second', 'date': '2026-12-01',
             'basis': 'observed', 'regression': True},
            {'route': 'wine', 'status': 'untested', 'record': 'outer-wilds/2026-12-02-idea', 'date': '2026-12-02', 'basis': 'proposed'}])
        stored = [r for r in catalogue['compatibility'] if r['id'] == '2026-12-01-second'][0]
        self.assertEqual(stored['implementation'], 'outer-wilds/nomaivr', 'aliases resolve to the curated id')

    def test_compatibility_record_must_name_a_known_implementation(self):
        self.result(record(implementation='outer-wilds/imaginary'))
        with self.assertRaisesRegex(BuildError, 'unknown implementation'):
            self.built()

    def test_build_is_deterministic(self):
        self.refreshed()
        first = dumps(self.built())
        snapshot = load(self.layout.source('pcvr-mods-hub'))
        snapshot['records'].reverse()
        write(self.layout.source('pcvr-mods-hub'), snapshot)
        self.assertEqual(dumps(self.built()), first)
        self.assertIn('Ōkami', first, 'Unicode is written as text')

    def test_appid_claimed_twice_is_an_error(self):
        other = curated_skyrim()
        other['id'] = 'skyrim-copy'
        self.game(other)
        with self.assertRaisesRegex(BuildError, 'AppID 489830 is claimed'):
            self.built()


class Flat2VRTests(Catalogue):
    """awesome-flat2vr ports reach the catalogue only once a person has matched them."""

    def setUp(self):
        super().setUp()
        self.game(curated_skyrim())
        self.game(curated_outer_wilds())
        self.refreshed()

    def review(self, key):
        return {u['key']: u for u in self.built()['unresolved'] if u['source'] == 'awesome-flat2vr'}.get(key)

    def match(self, key, **decision):
        return {'target': {'source': 'awesome-flat2vr', 'key': key}, 'reason': 'test', **decision}

    def test_unreviewed_ports_are_listed_and_add_nothing(self):
        catalogue = self.built()
        self.assertFalse([i for i in catalogue['implementations'] if 'awesome-flat2vr' in json.dumps(i)])
        review = {u['key']: u for u in catalogue['unresolved'] if u['source'] == 'awesome-flat2vr'}
        self.assertEqual(sorted(review), ['brand-new-vr', 'nomai-port', 'quake-vr.quake', 'quake-vr.quake-ii', 'skyrim-port'])
        self.assertEqual((review['skyrim-port']['game'], review['skyrim-port']['candidates']), ('skyrim', [489830, 611670]))
        self.assertIn('no catalogue game is named', review['brand-new-vr']['reason'])
        self.assertNotIn('game', review['brand-new-vr'])

    def test_a_matched_port_that_is_already_listed_adds_to_that_route(self):
        self.overrides(self.match('nomai-port', game='outer-wilds'))
        implementations = self.implementations(self.built())
        self.assertNotIn('awesome-flat2vr:nomai-port', implementations)
        nomai = implementations['outer-wilds/nomaivr']
        self.assertIn('awesome-flat2vr:nomai-port', nomai['aliases'])
        self.assertNotIn('listing', nomai, 'a route already in the catalogue is not marked')
        self.assertEqual(nomai['name'], 'NomaiVR')
        self.assertEqual(nomai['provenance']['maturity'], 'awesome-flat2vr')
        self.assertIsNone(self.review('nomai-port'))

    def test_a_matched_new_port_is_marked_as_not_checked(self):
        self.overrides(self.match('skyrim-port', game='skyrim'), self.match('brand-new-vr', steam_appid=264710),
                       self.match('quake-vr.quake', exclude=True))
        catalogue = self.built()
        implementations = self.implementations(catalogue)
        skyrim = implementations['awesome-flat2vr:skyrim-port']
        self.assertEqual(skyrim['listing'], {'source': 'awesome-flat2vr', 'added_by': 'bot', 'checked': '2026-11-30'})
        self.assertEqual((skyrim['type'], skyrim['maturity'], skyrim['distribution']['kind']), ('dedicated_mod', 'beta', 'nexus'))
        self.assertNotIn('editions', skyrim, 'a game with several editions leaves the edition unrecorded')
        self.assertNotIn('licence', skyrim, 'unknown licences are not recorded')
        brand = implementations['awesome-flat2vr:brand-new-vr']
        self.assertEqual((brand['game'], brand['type'], brand['maturity'], brand['editions']), ('steam-264710', 'uevr', 'abandoned', ['steam']))
        self.assertEqual(brand['provenance']['type'], 'rule:flat2vr-category-profile')
        review = {u['key'] for u in catalogue['unresolved'] if u['source'] == 'awesome-flat2vr'}
        self.assertEqual(review, {'nomai-port', 'quake-vr.quake-ii'}, 'matched and excluded ports leave the list')
        self.assertFalse([c for c in catalogue['conflicts'] if c['kind'] == 'name-mismatch' and c['subject'] == 'steam-264710'])

    def test_a_fork_with_the_same_name_stays_a_route_of_its_own(self):
        snapshot = load(self.layout.source('awesome-flat2vr'))
        nomai = next(r for r in snapshot['records'] if r['key'] == 'nomai-port')
        nomai.update(repository='someone/nomai-vr-fork', source_url='https://github.com/someone/nomai-vr-fork')
        nomai.pop('download_url')
        write(self.layout.source('awesome-flat2vr'), snapshot)
        self.overrides(self.match('nomai-port', game='outer-wilds'))
        implementations = self.implementations(self.built())
        self.assertIn('awesome-flat2vr:nomai-port', implementations)
        self.assertNotIn('aliases', implementations['awesome-flat2vr:nomai-port'])

    def test_review_keys_can_follow_the_option(self):
        write(self.layout.catalogue, self.built())
        import importlib.util
        spec = importlib.util.spec_from_file_location('vrcat_cli', ROOT / 'vrcat.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        self.assertEqual(cli.main(['--root', str(self.layout.root), 'review', 'accept', '--all-same-name', 'brand-new-vr=264710']), 0)
        overrides = {o['target']['key']: o for o in load(self.layout.overrides)['overrides']}
        self.assertEqual((overrides['skyrim-port']['game'], overrides['brand-new-vr']['steam_appid']), ('skyrim', 264710))

    def test_links_compare_by_what_they_point_at(self):
        self.assertEqual(link_keys(None, 'https://store.steampowered.com/app/1908720/HalfLife_VR_Mod/'),
                         link_keys(None, 'https://store.steampowered.com/app/1908720'))
        self.assertEqual(link_keys('praydog/REFramework'), link_keys(None, 'https://github.com/praydog/reframework/releases'))
        self.assertEqual(link_keys(None, 'https://www.example.com/mod/?ref=x'), {'example.com/mod'})

    def test_a_curated_file_can_take_a_port_over(self):
        self.game(curated_outer_wilds(source_refs=[{'source': 'awesome-flat2vr', 'key': 'nomai-port'}]))
        catalogue = self.built()
        nomai = self.implementations(catalogue)['outer-wilds/nomaivr']
        self.assertEqual(nomai['aliases'], ['awesome-flat2vr:nomai-port'])
        self.assertEqual(nomai['release']['version'], '2.0.1')
        self.assertNotIn('listing', nomai)
        self.assertNotIn('nomai-port', {u['key'] for u in catalogue['unresolved']})

    def test_a_decision_must_name_the_game_or_exclude(self):
        self.overrides(self.match('skyrim-port', set={'maturity': 'stable'}))
        with self.assertRaisesRegex(BuildError, 'needs game, steam_appid or exclude'):
            self.built()
        self.overrides(self.match('skyrim-port', game='no-such-game'))
        with self.assertRaisesRegex(BuildError, 'unknown game no-such-game'):
            self.built()

    def test_review_lists_and_accepts_matches(self):
        write(self.layout.catalogue, self.built())
        items = {i['key']: i for i in pending(self.layout)}
        self.assertEqual(items['skyrim-port']['game']['steam'], [489830, 611670])
        with self.assertRaisesRegex(ValueError, 'no game has the same name'):
            accept(self.layout, ['brand-new-vr'], all_same_name=False, today='2026-12-07')
        with self.assertRaisesRegex(ValueError, 'not waiting for review'):
            accept(self.layout, ['missing'], all_same_name=False, today='2026-12-07')
        report = accept(self.layout, ['skyrim-port', 'brand-new-vr=264710', 'quake-vr.quake=exclude', 'nomai-port=outer-wilds'],
                        all_same_name=False, today='2026-12-07')
        self.assertEqual(len(report), 4)
        overrides = {o['target']['key']: o for o in load(self.layout.overrides)['overrides']}
        self.assertEqual(overrides['skyrim-port']['game'], 'skyrim')
        self.assertEqual(overrides['brand-new-vr']['steam_appid'], 264710)
        self.assertTrue(overrides['quake-vr.quake']['exclude'])
        self.assertEqual(overrides['nomai-port']['checked'], '2026-12-07')
        self.assertEqual(SchemaStore(self.layout.schema).validate(load(self.layout.overrides), 'overrides.schema.json'), [])
        catalogue = self.built()
        self.assertIn('awesome-flat2vr:skyrim-port', self.implementations(catalogue))


class MatchTests(Catalogue):
    def setUp(self):
        super().setUp()
        self.game(curated_skyrim())
        self.game(curated_outer_wilds())
        self.refreshed()
        self.result(record(status='playable'))
        self.catalogue = self.built()

    def library(self, *appids):
        return {'steamid64': '76561190000000000', 'retrieved_at_utc': '2026-12-07T00:00:00Z', 'game_count': len(appids),
                'games': [{'appid': a, 'name': f'Game {a}'} for a in appids]}

    def test_steam_library_match(self):
        result = match(self.catalogue, self.library(753640, 264710, 999999))
        self.assertEqual((result['owned'], result['matched'], result['unmatched']), (3, 2, 1))
        outer = [m for m in result['matches'] if m['game'] == 'outer-wilds'][0]
        self.assertEqual(outer['implementations'][0]['txr_status'], 'playable')
        self.assertNotIn('76561190000000000', json.dumps(result), 'the account is never copied into the result')
        self.assertIn('Outer Wilds [steam 753640]', text(result))

    def test_editions_need_the_right_purchase(self):
        special = match(self.catalogue, self.library(489830))
        entry = special['matches'][0]
        self.assertEqual(entry['implementations'], [])
        self.assertEqual({i['id'] for i in entry['other_editions']}, {'skyrim/native', 'pcvr-mods-hub:skyrim-vr'})
        both = match(self.catalogue, self.library(489830, 611670))
        self.assertEqual([m['edition'] for m in both['matches']], ['vr'], 'owning the VR edition hides the hint')

    def test_filters(self):
        library = self.library(753640, 264710, 3010850)
        self.assertEqual({m['game'] for m in match(self.catalogue, library, {'type': ['uevr']})['matches']}, {'steam-3010850'})
        native = match(self.catalogue, library, {'type': ['native']})['matches']
        self.assertEqual({m['game'] for m in native}, {'steam-264710'})
        status = match(self.catalogue, library, {'status': ['playable']})['matches']
        self.assertEqual({m['game'] for m in status}, {'outer-wilds'})
        controls = match(self.catalogue, library, {'motion_controls': ['no']})['matches']
        self.assertEqual({i['id'] for m in controls for i in m['implementations']}, {'pcvr-mods-hub:subnautica-real'})
        openxr = match(self.catalogue, library, {'xr_api': ['openxr']})['matches']
        self.assertEqual({i['id'] for m in openxr for i in m['implementations']},
                         {'pcvr-mods-hub:subnautica-vr', 'outer-wilds/nomaivr'})
        with self.assertRaises(ValueError):
            match(self.catalogue, library, {'colour': ['blue']})

    def test_other_stores_and_conversion_apps(self):
        generic = {'schema': 'threshold-xr/game-library-1', 'games': [{'store': 'gog', 'id': '1207658930', 'name': 'Ōkami'}]}
        gog = match(self.catalogue, generic)
        self.assertEqual((gog['matched'], gog['matches'][0]['edition']), (1, 'gog'))
        self.assertEqual(gog['matches'][0]['implementations'][0]['id'], 'pcvr-mods-hub:okami-vr')
        conversion = match(self.catalogue, self.library(658920))
        self.assertEqual(conversion['matches'][0]['implementations'][0]['via'], 'owned conversion app')


class DiffTests(Catalogue):
    def test_meaningful_changes_and_alias_tracking(self):
        self.refreshed()
        old = self.built()
        self.game(curated_outer_wilds())
        new = self.built()
        result = diff(old, new)
        self.assertIn('outer-wilds/nomaivr', [c['id'] for c in result['implementations']['changed']] +
                      result['implementations']['added'])
        self.assertNotIn('pcvr-mods-hub:outer-wilds-vr', result['implementations']['removed'], 'a claimed record is followed')
        self.assertTrue(result['meaningful'])
        self.assertIn('# VR catalogue changes', markdown(result, old, new))

    def test_revision_or_release_only_changes_are_not_meaningful(self):
        self.refreshed()
        old = self.built()
        new = copy.deepcopy(old)
        new['sources'][0]['revision'] = 'c' * 40
        for implementation in new['implementations']:
            if implementation.get('release'):
                implementation['release']['version'] = 'v99'
        result = diff(old, new)
        self.assertFalse(result['meaningful'])
        self.assertIn('Nothing substantive changed.', markdown(result, old, new))
        self.assertEqual(self.diff_exit_code(old, new), 0, 'the weekly workflow leaves its pull request alone')
        del new['implementations'][0]
        self.assertEqual(self.diff_exit_code(old, new), 1)

    def diff_exit_code(self, old, new):
        import contextlib
        import importlib.util
        import io
        spec = importlib.util.spec_from_file_location('vrcat_cli', ROOT / 'vrcat.py')
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        paths = [self.layout.root / 'old.json', self.layout.root / 'new.json']
        for path, value in zip(paths, (old, new)):
            path.write_text(dumps(value), encoding='utf-8')
        with contextlib.redirect_stdout(io.StringIO()):
            return cli.main(['--root', str(self.layout.root), 'diff', *map(str, paths), '--exit-code'])

    def test_removed_and_status_changes(self):
        self.game(curated_outer_wilds())
        self.refreshed()
        self.result(record())
        old = self.built()
        self.result(record(status='playable'))
        (self.layout.games / 'skyrim.json').unlink(missing_ok=True)
        new = self.built()
        result = diff(old, new)
        self.assertEqual(result['compatibility']['changed'],
                         [{'id': 'outer-wilds/2026-12-01-test', 'from': 'launches', 'to': 'playable'}])


class ImportResultsTests(Catalogue):
    def setUp(self):
        super().setUp()
        self.game(curated_outer_wilds())
        self.refreshed()
        self.app = Path(self.temporary.name) / 'app-results'

    def saved(self, value, name=None):
        path = self.app / value['game'] / f'{name or value["id"]}.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value), encoding='utf-8')
        return path

    def test_imports_valid_results_and_reports_the_rest(self):
        self.saved(record(id='2026-12-07-notproton-nomaivr', status='playable',
                          evidence=[{'kind': 'report', 'ref': 'Threshold XR app'}]))
        self.saved(record(id='2026-12-06-wrong-place'), name='2026-12-06-other-name')
        self.saved(record(id='2026-12-05-made-up', implementation='outer-wilds/imaginary'))
        self.saved(record(id='2026-12-04-bad', status='amazing', extra=True))
        (self.app / 'outer-wilds' / 'not-json.json').write_text('{', encoding='utf-8')
        report = {e['file']: e for e in import_results(self.layout, self.app)}
        self.assertEqual(report['outer-wilds/2026-12-07-notproton-nomaivr.json']['action'], 'imported')
        for name in ('2026-12-06-other-name', '2026-12-05-made-up', '2026-12-04-bad', 'not-json'):
            self.assertEqual(report[f'outer-wilds/{name}.json']['action'], 'rejected', name)
        self.assertIn('unknown implementation', report['outer-wilds/2026-12-05-made-up.json']['reason'])
        imported = sorted(p.name for p in self.layout.compatibility.glob('*/*.json'))
        self.assertEqual(imported, ['2026-12-07-notproton-nomaivr.json'], 'rejected results are not left behind')
        nomai = self.implementations(self.built())['outer-wilds/nomaivr']
        self.assertEqual(nomai['txr'][0]['status'], 'playable')

    def test_importing_again_changes_nothing_and_edits_update(self):
        value = record(id='2026-12-07-notproton-nomaivr')
        self.saved(value)
        import_results(self.layout, self.app)
        self.assertEqual([e['action'] for e in import_results(self.layout, self.app)], ['unchanged'])
        self.saved(dict(value, status='playable'))
        self.assertEqual([e['action'] for e in import_results(self.layout, self.app, dry_run=True)], ['updated'])
        self.assertEqual(load(self.layout.compatibility / 'outer-wilds' / '2026-12-07-notproton-nomaivr.json')['status'],
                         'launches', 'a dry run copies nothing')

    def test_the_app_and_the_catalogue_agree_on_the_record_format(self):
        # The shape CompatibilityRecord writes, with every field the app can set.
        value = record(id='2026-12-07-notproton-nomaivr', edition='steam', observed='2026-12-07', duration_seconds=1800,
                       environment={'threshold_xr': {'version': '0.9 (177)'}, 'macos': 'macOS 27.2 (Build 27C5)',
                                    'mac': 'Mac16,8', 'headset': {'model': 'Apple Vision Pro'},
                                    'foveation': {'mode': 'eye-tracked'}},
                       issues=[{'summary': 'Low frame rate on Timber Hearth'}], notes='Played the first loop.',
                       evidence=[{'kind': 'report', 'ref': 'Threshold XR app', 'note': 'Recorded in Threshold XR on 2026-12-07.'}])
        self.assertEqual(SchemaStore(self.layout.schema).validate(value, 'compatibility.schema.json'), [])


class PointerTests(unittest.TestCase):
    def test_pointer_names_the_commit_hash_and_size_of_the_committed_catalogue(self):
        import hashlib
        import subprocess
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            git = lambda *args: subprocess.run(['git', '-C', str(repo), '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args],
                                               check=True, capture_output=True, text=True).stdout.strip()
            git('init', '-q')
            layout = Layout(repo / 'catalogue')
            write(layout.catalogue, {'schema': 'threshold-xr/vr-catalogue-1', 'games': []})
            git('add', '.')
            git('commit', '-q', '-m', 'catalogue')
            catalogue_commit = git('rev-parse', 'HEAD')
            (repo / 'README').write_text('later', encoding='utf-8')
            git('add', '.')
            git('commit', '-q', '-m', 'unrelated')
            value = pointer(layout)
            data = layout.catalogue.read_bytes()
            self.assertEqual(value['commit'], catalogue_commit, 'the commit that last changed the catalogue')
            self.assertEqual(value['sha256'], hashlib.sha256(data).hexdigest())
            self.assertEqual(value['bytes'], len(data))
            self.assertEqual(value['path'], 'catalogue/catalogue.json')
            self.assertEqual(value['catalogue_schema'], 'threshold-xr/vr-catalogue-1')
            write(layout.catalogue, {'schema': 'threshold-xr/vr-catalogue-1', 'games': [1]})
            with self.assertRaisesRegex(ValueError, 'uncommitted'):
                pointer(layout)


class SummaryTests(unittest.TestCase):
    def test_explicit_regression_status(self):
        records = [record(id='a', status='regression', recorded='2026-12-01')]
        self.assertEqual(summarise(records)[0]['regression'], True)


if __name__ == '__main__':
    unittest.main()
