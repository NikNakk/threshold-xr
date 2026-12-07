"""Merge curated files, manual overrides, source snapshots and Threshold XR compatibility
records into ``catalogue.json``.

Precedence for any implementation or game field, highest first:

1. ``curated/overrides.json`` entries (``set``, ``steam_appid``, ``game``, ``exclude``)
2. curated game files (``curated/games``)
3. upstream facts: the GitHub API for releases and licences, the Steam store for names,
   platforms and VR categories, the PCVR Mods Installer Hub for mod details, then
   awesome-flat2vr (used only for ports a person has matched to a game)
4. classification rules applied to upstream data (``rule:...`` in provenance)

A lower-precedence value never replaces a higher one. When they differ, the catalogue
keeps the higher one and lists the difference under ``conflicts``. Compatibility records
are read as they are and are never written by a refresh.
"""
from __future__ import annotations

import copy
import re
import unicodedata

from .jsonschema import SchemaStore
from .sources import SOURCES, AwesomeFlat2VR
from .store import Layout, load, load_optional

CATALOGUE = 'threshold-xr/vr-catalogue-1'
STATUS_RANK = {'untested': 0, 'blocked': 1, 'launches': 2, 'vr_functional': 3, 'playable': 4, 'verified': 5}
PRIORITY = {'override': 4, 'curated': 3}
UPSTREAM_PRIORITY = {'github-releases': 2.3, 'steam-store': 2.2, 'pcvr-mods-hub': 2.1, 'awesome-flat2vr': 2.0}
#: Fields whose disagreement between sources is worth a reviewer's attention. Names,
#: descriptions and links differ in wording all the time and are not reported.
SUBSTANTIVE = {'type', 'editions', 'distribution.kind', 'distribution.steam_appid', 'project.repository', 'licence',
               'maturity', 'graphics_apis', 'xr.apis', 'xr.stereo', 'xr.head_tracking', 'xr.motion_controls',
               'xr.tracked_aiming', 'xr.room_scale', 'restrictions.multiplayer', 'restrictions.anti_cheat'}
NAME_NOISE = {'vr', 'mod', 'the', 'a', 'an', 'of', 'and', 'edition', 'remastered', 'definitive', 'enhanced', 'game',
              'complete', 'goty', 'year', 'collection', 'classic', 'remake', 'hd', 'ii', 'iii', 'iv', 'redux'}


class BuildError(Exception):
    pass


def priority(source: str) -> float:
    if source in PRIORITY:
        return PRIORITY[source]
    if source in UPSTREAM_PRIORITY:
        return UPSTREAM_PRIORITY[source]
    return 1  # rule:...


def plain(name: str) -> str:
    """A title folded for comparison: no accents, case, trademark signs or dotted initials."""
    name = re.sub(r'[\u2122\u00ae\u00a9]', '', name.casefold())
    name = re.sub(r'\b(\w)\.(?=\w\b)', r'\1', name)            # F.E.A.R. -> fear.
    return ''.join(c for c in unicodedata.normalize('NFKD', name) if not unicodedata.combining(c))


def words(name: str) -> set[str]:
    """Distinctive words of a title, without accents, case or edition noise."""
    return {w for w in re.findall(r'[^\W_]+', plain(name)) if w not in NAME_NOISE and (len(w) > 1 or not w.isascii())}


def same_title(a: str, b: str) -> bool:
    """Whether two titles plausibly name the same game: a shared distinctive word, or one
    title's letters run inside the other's (Spiderman, Marvel's Spider-Man)."""
    if words(a) & words(b):
        return True
    squash = lambda t: ''.join(re.findall(r'[^\W_]+', plain(t)))
    x, y = squash(a), squash(b)
    return bool(x and y) and (x in y or y in x)


def title_key(name: str) -> str:
    """A title for exact comparison: letters and digits only, without accents, case,
    trademark signs or dotted initials. Edition words are kept, so Doom and Doom 3 differ."""
    return ''.join(re.findall(r'[^\W_]+', plain(name)))


def link_keys(repository: str | None, *urls: str | None) -> set[str]:
    """What a route's links point at, in a comparable form: a GitHub repository (from its
    own field or any github.com link), a Steam app, or the link without its query,
    fragment, trailing slash or ``www.``."""
    keys = {f'github:{repository.lower()}'} if repository else set()
    for url in urls:
        if not url:
            continue
        github = re.match(r'^https://(?:www\.)?github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?(?:[/?#]|$)', url)
        steam = re.match(r'^https://store\.steampowered\.com/app/(\d+)', url)
        if github:
            keys.add(f'github:{github.group(1).lower()}')
        elif steam:
            keys.add(f'steam:{steam.group(1)}')
        else:
            keys.add(re.sub(r'^https://(?:www\.)?', '', re.split(r'[?#]', url)[0]).rstrip('/').lower())
    return keys


def slug(text: str) -> str:
    return re.sub(r'-+', '-', re.sub(r'[^a-z0-9]+', '-', text.casefold())).strip('-') or 'unnamed'


class Entity:
    """A game or implementation being assembled, with per-field provenance."""

    def __init__(self, value: dict, source: str, conflicts: list, subject: str):
        self.value = {}
        self.provenance: dict[str, str] = {}
        self.conflicts = conflicts
        self.subject = subject
        for path, leaf in flatten(value):
            self.put(path, leaf, source)

    def get(self, path: str):
        node = self.value
        for part in path.split('.'):
            if not isinstance(node, dict) or part not in node:
                return None
            node = node[part]
        return node

    def put(self, path: str, value, source: str) -> bool:
        if value in (None, [], {}, ''):
            return False
        current_source = self.provenance.get(path)
        if current_source is not None:
            current = self.get(path)
            if current == value:
                if priority(source) > priority(current_source):
                    self.provenance[path] = source
                return False
            if priority(source) <= priority(current_source):
                if path in SUBSTANTIVE and not current_source.startswith('rule:') and not source.startswith('rule:'):
                    self.conflicts.append({'kind': 'field', 'subject': self.subject, 'field': path,
                                           'kept': {'source': current_source, 'value': current},
                                           'other': {'source': source, 'value': value}})
                return False
        node = self.value
        parts = path.split('.')
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node[parts[-1]] = copy.deepcopy(value)
        self.provenance[path] = source
        return True


def flatten(value: dict, prefix: str = ''):
    for key, item in value.items():
        path = f'{prefix}{key}'
        if isinstance(item, dict) and item and key not in ('install',):
            yield from flatten(item, path + '.')
        else:
            yield path, item


def hub_implementation(record: dict) -> tuple[dict, dict[str, str]]:
    """What a PCVR Mods Installer Hub record says about its VR mod. Returns the fields
    and, for fields decided by a classification rule rather than read directly, the rule."""
    fields: dict = {}
    rules: dict[str, str] = {}
    mod = (record.get('mod') or record['title']).replace('(auto-update)', '').strip()
    version = re.search(r'\s+v?(\d+(?:\.\d+)+[a-z0-9.-]*)$', mod)
    name = mod[: version.start()].strip() if version else mod
    fields['name'] = name or record['title']
    if version:
        fields['release.version'] = version.group(1)
    if record.get('released'):
        fields['release.date'] = record['released']
    labels = ' '.join(record.get('labels', [])) + ' ' + mod
    tags = set(record.get('tags', []))
    if 'UEVR' in labels.upper() or 'uevr' in tags:
        kind, rule = 'uevr', 'rule:hub-label-uevr'
    elif 'R.E.A.L.' in labels:
        kind, rule = 'generic_injector', 'rule:hub-label-real-vr'
        fields['xr.stereo'] = 'alternate_eye'
        rules['xr.stereo'] = 'rule:real-vr-alternate-eye'
    elif 'REFramework' in labels:
        kind, rule = 'generic_injector', 'rule:hub-label-reframework'
    elif record.get('requires_rom') or 'ROM' in labels.split():
        kind, rule = 'other', 'rule:hub-rom-port'
    elif 'Wabbajack' in labels:
        kind, rule = 'other', 'rule:hub-modlist'
    elif record.get('standalone'):
        kind, rule = 'other', 'rule:hub-standalone'
    else:
        kind, rule = 'dedicated_mod', 'rule:hub-game-specific-mod'
    fields['type'] = kind
    rules['type'] = rule
    controls = {'MC': 'yes', 'BOTH': 'yes', 'GP': 'no', 'VRGP': 'no'}.get(record.get('controls') or '')
    if controls:
        fields['xr.motion_controls'] = controls
    if record.get('room_scale') is True:
        fields['xr.room_scale'] = 'yes'
    apis = []
    if 'OpenXR' in labels or 'openxr' in tags:
        apis.append('openxr')
    if 'OpenVR' in labels or 'openvr' in tags:
        apis.append('openvr')
    if apis:
        fields['xr.apis'] = apis
    if record.get('wip'):
        fields['maturity'] = 'wip'
    if record.get('author'):
        fields['authors'] = [record['author']]
    if record.get('note'):
        fields['description'] = record['note']
    if record.get('repositories'):
        fields['project.repository'] = record['repositories'][0]
    homepage = record.get('mod_page_url') or record.get('info_url')
    if homepage:
        fields['project.homepage'] = homepage
    download = record.get('download_url')
    if download and 'api.github.com' not in download:
        fields['project.download'] = download
    if record.get('distribution') == 'steam':
        fields['distribution.kind'] = 'steam-app'
        if record.get('steam_appid'):
            fields['distribution.steam_appid'] = record['steam_appid']
    elif download and re.search(r'github\.com/[^/]+/[^/]+/releases', download):
        fields['distribution.kind'] = 'github-release'
    elif 'patreon.com' in (homepage or ''):
        fields['distribution.kind'] = 'patreon'
    elif 'nexusmods.com' in (homepage or '') + (download or ''):
        fields['distribution.kind'] = 'nexus'
    return fields, rules


FLAT2VR_TYPES = {'mod': 'dedicated_mod', 'source-port': 'engine_replacement', 'profile': 'uevr'}
FLAT2VR_MATURITY = {'alpha': 'wip', 'beta': 'beta', 'stable': 'stable', 'abandoned': 'abandoned'}
FLAT2VR_CONTROLS = {'6dof': 'yes', '3dof': 'partial', 'mixed': 'partial', 'gamepad': 'no'}


def flat2vr_implementation(record: dict) -> tuple[dict, dict[str, str]]:
    """What an awesome-flat2vr port says about itself, and the rules behind derived fields."""
    fields: dict = {'name': record['name']}
    rules: dict[str, str] = {}
    if record.get('category'):
        fields['type'] = FLAT2VR_TYPES[record['category']]
        rules['type'] = f'rule:flat2vr-category-{record["category"]}'
    else:
        fields['type'] = 'other'
        rules['type'] = 'rule:flat2vr-no-category'
    if record.get('status'):
        fields['maturity'] = FLAT2VR_MATURITY[record['status']]
    if record.get('controls'):
        fields['xr.motion_controls'] = FLAT2VR_CONTROLS[record['controls']]
    if record.get('authors'):
        fields['authors'] = record['authors']
    if record.get('version'):
        fields['release.version'] = record['version']
    if record.get('version_date'):
        fields['release.date'] = record['version_date']
    if record.get('repository'):
        fields['project.repository'] = record['repository']
    homepage = record.get('homepage') or record.get('source_url')
    if homepage:
        fields['project.homepage'] = homepage
    download = record.get('download_url')
    if download:
        fields['project.download'] = download
    licence = record.get('licence') or ''
    if re.match(r'^[A-Za-z0-9.+-]+$', licence) and licence not in ('unknown', 'see-repository'):
        fields['licence'] = licence
    links = f'{download or ""} {homepage or ""}'
    if download and re.search(r'github\.com/[^/]+/[^/]+/releases', download):
        fields['distribution.kind'] = 'github-release'
    elif 'patreon.com' in links:
        fields['distribution.kind'] = 'patreon'
    elif 'nexusmods.com' in links:
        fields['distribution.kind'] = 'nexus'
    return fields, rules


def hub_game_identity(record: dict) -> tuple[int | None, str | None, list[int]]:
    """The base game's AppID for a hub record, or None with the reason it is not certain."""
    steam, originals = record.get('steam_appid'), record.get('original_appids', [])
    if record.get('distribution') == 'steam':
        return None, 'a separate Steam app; the game it needs is not recorded', sorted({a for a in [steam, *originals] if a})
    if steam and (not originals or steam in originals):
        return steam, None, [a for a in originals if a != steam]
    if not steam and len(originals) == 1:
        return originals[0], None, []
    if steam or originals:
        return None, 'SteamId and OriginalGameAppIds disagree', sorted({a for a in [steam, *originals] if a})
    return None, 'no Steam AppID', []


class Builder:
    def __init__(self, layout: Layout):
        self.layout = layout
        self.schemas = SchemaStore(layout.schema)
        self.conflicts: list[dict] = []
        self.unresolved: list[dict] = []
        self.checked_names: set[str] = set()   # games whose Steam match a person confirmed in an override
        self.games: dict[str, Entity] = {}
        self.implementations: dict[str, Entity] = {}
        self.aliases: dict[str, str] = {}
        self.edition_of_appid: dict[int, tuple[str, str]] = {}
        self.claims: dict[tuple[str, str], str] = {}

    # -- loading -------------------------------------------------------------------
    def check(self, value, schema: str, where: str) -> None:
        errors = self.schemas.validate(value, schema)
        if errors:
            raise BuildError(f'{where}: ' + '; '.join(errors[:8]))

    def load_curated(self) -> None:
        for path in sorted(self.layout.games.glob('*.json')):
            game = load(path)
            self.check(game, 'game.schema.json', path.name)
            if path.stem != game['id']:
                raise BuildError(f'{path.name}: id {game["id"]} does not match the file name')
            implementations = game.pop('implementations', [])
            entity = Entity(game, 'curated', self.conflicts, game['id'])
            self.games[game['id']] = entity
            editions = [e['id'] for e in game['editions']]
            if len(editions) != len(set(editions)):
                raise BuildError(f'{path.name}: duplicate edition ids')
            for edition in game['editions']:
                for appid in edition['stores'].get('steam', []):
                    if appid in self.edition_of_appid:
                        raise BuildError(f'AppID {appid} is claimed by {self.edition_of_appid[appid]} and {game["id"]}')
                    self.edition_of_appid[appid] = (game['id'], edition['id'])
            for implementation in implementations:
                impl_id = f'{game["id"]}/{implementation["id"]}'
                if impl_id in self.implementations:
                    raise BuildError(f'{impl_id} is defined twice')
                for edition in implementation.get('editions', []):
                    if edition not in editions:
                        raise BuildError(f'{impl_id}: unknown edition {edition}')
                refs = implementation.pop('source_refs', [])
                value = dict(implementation, id=impl_id, game=game['id'])
                self.implementations[impl_id] = Entity(value, 'curated', self.conflicts, impl_id)
                for ref in refs:
                    key = (ref['source'], ref['key'])
                    if key in self.claims:
                        raise BuildError(f'{ref["source"]}:{ref["key"]} is claimed by {self.claims[key]} and {impl_id}')
                    self.claims[key] = impl_id
                    alias = f'{ref["source"]}:{ref["key"]}'
                    self.aliases[alias] = impl_id
                    self.implementations[impl_id].value.setdefault('aliases', []).append(alias)

    def load_overrides(self) -> dict[tuple[str, str], dict]:
        document = load_optional(self.layout.overrides) or {'schema': 'threshold-xr/vr-catalogue-overrides-1', 'overrides': []}
        self.check(document, 'overrides.schema.json', 'overrides.json')
        overrides = {}
        for override in document['overrides']:
            key = (override['target']['source'], override['target']['key'])
            if key in overrides:
                raise BuildError(f'two overrides for {key[0]}:{key[1]}')
            overrides[key] = override
        return overrides

    def snapshot(self, source: str) -> dict:
        snapshot = load_optional(self.layout.source(source))
        if snapshot is None:
            return {'schema': 'threshold-xr/vr-catalogue-source-1', 'source': source, 'revision': None, 'records': []}
        self.check(snapshot, 'source.schema.json', f'sources/{source}.json')
        return snapshot

    # -- games ---------------------------------------------------------------------
    def game_for_appid(self, appid: int, name_hint: str, source: str) -> tuple[str, str]:
        if appid in self.edition_of_appid:
            return self.edition_of_appid[appid]
        game_id = f'steam-{appid}'
        self.games[game_id] = Entity({'id': game_id, 'editions': [{'id': 'steam', 'stores': {'steam': [appid]}}]},
                                     source, self.conflicts, game_id)
        self.games[game_id].put('name', name_hint, f'{source}')
        self.edition_of_appid[appid] = (game_id, 'steam')
        return game_id, 'steam'

    def placeholder_game(self, key: str, name: str, record: dict) -> str:
        game_id = f'hub-{slug(key)}'
        stores = {}
        if record.get('gog_ids'):
            stores['gog'] = record['gog_ids']
        if record.get('epic_ids'):
            stores['epic'] = record['epic_ids']
        self.games[game_id] = Entity({'id': game_id, 'name': name, 'identity': 'unresolved',
                                      'editions': [{'id': 'unknown', 'stores': stores}]},
                                     'pcvr-mods-hub', self.conflicts, game_id)
        return game_id

    def store_editions(self, game_id: str, record: dict) -> list[str]:
        """GOG and Epic products the hub's installer supports for this game, as editions,
        so copies bought outside Steam match too."""
        game, found = self.games[game_id], []
        for store, field in (('gog', 'gog_ids'), ('epic', 'epic_ids')):
            ids = record.get(field)
            if not ids:
                continue
            existing = [e for e in game.value['editions'] if set(ids) & set(e['stores'].get(store, []))]
            if existing:
                found.append(existing[0]['id'])
                continue
            taken = {e['id'] for e in game.value['editions']}
            edition_id = store if store not in taken else f'{store}-{len(taken)}'
            game.value['editions'].append({'id': edition_id, 'stores': {store: ids}})
            game.provenance[f'editions[{edition_id}]'] = 'pcvr-mods-hub'
            found.append(edition_id)
        return found

    def edition(self, game_id: str, edition_id: str) -> dict:
        for edition in self.games[game_id].value['editions']:
            if edition['id'] == edition_id:
                return edition
        raise KeyError(edition_id)

    # -- sources -------------------------------------------------------------------
    def apply_hub(self, snapshot: dict, overrides: dict) -> None:
        for record in snapshot['records']:
            key = record['key']
            override = overrides.pop(('pcvr-mods-hub', key), None)
            if override and override.get('exclude'):
                continue
            fields, rules = hub_implementation(record)
            title = re.sub(r'\s+VR(\s+Mod)?$', '', record['title']).strip() or record['title']
            claimed = self.claims.get(('pcvr-mods-hub', key))
            appid, reason, candidates = hub_game_identity(record)
            checked = bool(override and override.get('steam_appid'))
            if checked:
                # A person settled this record's game: its other AppIDs and its title need
                # not be raised again every week.
                appid, reason = override['steam_appid'], None
            if claimed:
                impl = self.implementations[claimed]
                game_id = impl.value['game']
                if appid and self.edition_of_appid.get(appid, (game_id,))[0] != game_id:
                    self.conflicts.append({'kind': 'claim', 'subject': claimed,
                                           'kept': {'source': 'curated', 'value': game_id},
                                           'other': {'source': 'pcvr-mods-hub', 'value': appid}})
            else:
                if override and override.get('game'):
                    if override['game'] not in self.games:
                        raise BuildError(f'override for {key}: unknown game {override["game"]}')
                    game_id, edition_id = override['game'], self.games[override['game']].value['editions'][0]['id']
                elif appid:
                    game_id, edition_id = self.game_for_appid(appid, title, 'pcvr-mods-hub')
                    if checked:
                        self.checked_names.add(game_id)
                    if record.get('alt_appid') and record['alt_appid'] not in self.edition_of_appid \
                            and game_id.startswith('steam-'):
                        alt = record['alt_appid']
                        self.games[game_id].value['editions'].append({'id': f'steam-{alt}', 'stores': {'steam': [alt]}})
                        self.edition_of_appid[alt] = (game_id, f'steam-{alt}')
                else:
                    game_id, edition_id = self.placeholder_game(key, title, record), 'unknown'
                    self.unresolved.append({'source': 'pcvr-mods-hub', 'key': key, 'reason': reason,
                                            **({'candidates': candidates} if candidates else {})})
                impl_id = f'pcvr-mods-hub:{key}'
                impl = Entity({'id': impl_id, 'game': game_id}, 'pcvr-mods-hub', self.conflicts, impl_id)
                if appid or (override and override.get('game')):
                    impl.put('editions', [edition_id], 'pcvr-mods-hub')
                self.implementations[impl_id] = impl
                if appid and record.get('game_exe') and game_id.startswith('steam-'):
                    edition = self.edition(game_id, edition_id)
                    edition.setdefault('executables', []).append({'path': record['game_exe']})
                    self.games[game_id].provenance[f'editions[{edition_id}].executables'] = 'pcvr-mods-hub'
                if appid and candidates and not checked:
                    self.conflicts.append({'kind': 'related-appids', 'subject': impl_id,
                                           'kept': {'source': 'pcvr-mods-hub', 'value': appid},
                                           'other': {'source': 'pcvr-mods-hub', 'value': candidates}})
            if not impl.value['game'].startswith('hub-'):
                extra = self.store_editions(impl.value['game'], record)
                if extra and (impl.get('editions') is not None):
                    impl.value['editions'] = sorted(set(impl.value['editions']) | set(extra))
            for path, value in sorted(fields.items()):
                impl.put(path, value, rules.get(path, 'pcvr-mods-hub'))
            for path, value in sorted((override or {}).get('set', {}).items()):
                impl.put(path, value, 'override')

    def apply_flat2vr(self, snapshot: dict, overrides: dict) -> list[tuple[str, str, dict]]:
        """Adds the ports a person has matched to a game (an override with ``game`` or
        ``steam_appid``) and returns the rest, (key, title, record), for the review list.
        A matched port that is already in the catalogue, by repository, link or name,
        adds its details to that route; otherwise it becomes a route marked as not
        checked. Nothing is matched by name alone."""
        pending = []
        for record in snapshot['records']:
            for key, title in AwesomeFlat2VR.pairs(record):
                override = overrides.pop(('awesome-flat2vr', key), None)
                if override and override.get('exclude'):
                    continue
                claimed = self.claims.get(('awesome-flat2vr', key))
                if claimed:
                    # A curated file took this port over: its details fill in what the file leaves out.
                    fields, rules = flat2vr_implementation(record)
                    impl = self.implementations[claimed]
                    for path, value in sorted(fields.items()):
                        impl.put(path, value, rules.get(path, 'awesome-flat2vr'))
                    for path, value in sorted((override or {}).get('set', {}).items()):
                        impl.put(path, value, 'override')
                    continue
                if not override:
                    pending.append((key, title, record))
                    continue
                if not (override.get('game') or override.get('steam_appid')):
                    raise BuildError(f'override for awesome-flat2vr:{key} needs game, steam_appid or exclude')
                if override.get('game'):
                    if override['game'] not in self.games:
                        raise BuildError(f'override for awesome-flat2vr:{key}: unknown game {override["game"]}')
                    game_id = override['game']
                    edition_id = self.games[game_id].value['editions'][0]['id'] if len(self.games[game_id].value['editions']) == 1 else None
                else:
                    game_id, edition_id = self.game_for_appid(override['steam_appid'], title, 'awesome-flat2vr')
                    self.checked_names.add(game_id)
                fields, rules = flat2vr_implementation(record)
                alias = f'awesome-flat2vr:{key}'
                impl = self.same_route(game_id, fields)
                if impl is None:
                    impl = Entity({'id': alias, 'game': game_id}, 'awesome-flat2vr', self.conflicts, alias)
                    if edition_id:
                        impl.put('editions', [edition_id], 'awesome-flat2vr')
                    listing = {'source': 'awesome-flat2vr', 'added_by': record.get('added_by'),
                               'checked': record.get('last_checked')}
                    impl.put('listing', {k: v for k, v in listing.items() if v}, 'awesome-flat2vr')
                    self.implementations[alias] = impl
                else:
                    impl.value.setdefault('aliases', []).append(alias)
                    self.aliases[alias] = impl.value['id']
                for path, value in sorted(fields.items()):
                    impl.put(path, value, rules.get(path, 'awesome-flat2vr'))
                for path, value in sorted(override.get('set', {}).items()):
                    impl.put(path, value, 'override')
        return pending

    def same_route(self, game_id: str, fields: dict) -> Entity | None:
        """An implementation of this game that is the same port: the same repository, or,
        when the two do not name different repositories, the same download or project page
        or the same name. Different repositories are different ports (often a fork), even
        when the names match."""
        repository = (fields.get('project.repository') or '').lower()
        links = link_keys(fields.get('project.repository'), fields.get('project.homepage'), fields.get('project.download'))
        name = title_key(fields['name'])
        candidates = [impl for _, impl in sorted(self.implementations.items())
                      if impl.value['game'] == game_id and impl.value.get('type') != 'native']
        for impl in candidates:
            if repository and (impl.get('project.repository') or '').lower() == repository:
                return impl
        for impl in candidates:
            other = (impl.get('project.repository') or '').lower()
            if repository and other and other != repository:
                continue
            if links & link_keys(impl.get('project.repository'), impl.get('project.homepage'), impl.get('project.download')):
                return impl
            if name and title_key(impl.get('name') or '') == name:
                return impl
        return None

    def flat2vr_review(self, pending: list[tuple[str, str, dict]]) -> None:
        """Lists ports nobody has matched yet, with the game of the same name if there is
        exactly one. Runs after the Steam names are in, since those are what it compares."""
        by_title: dict[str, list[str]] = {}
        for game_id, game in self.games.items():
            for name in [game.get('name') or '', *(game.get('alt_names') or [])]:
                if title_key(name):
                    by_title.setdefault(title_key(name), []).append(game_id)
        for key, title, record in pending:
            same = sorted(set(by_title.get(title_key(title), [])))
            entry = {'source': 'awesome-flat2vr', 'key': key}
            if len(same) == 1:
                appids = sorted({a for e in self.games[same[0]].value['editions'] for a in e['stores'].get('steam', [])})
                entry['reason'] = f'not reviewed: {title!r} has the same name as {same[0]}'
                entry['game'] = same[0]
                if appids:
                    entry['candidates'] = appids
            elif same:
                entry['reason'] = f'not reviewed: {title!r} has the same name as {", ".join(same)}'
            else:
                entry['reason'] = f'not reviewed: no catalogue game is named {title!r}'
            self.unresolved.append(entry)

    def apply_steam(self, snapshot: dict) -> None:
        facts = {r['appid']: r for r in snapshot['records']}
        for game_id, game in sorted(self.games.items()):
            for edition in game.value['editions']:
                for appid in edition['stores'].get('steam', []):
                    fact = facts.get(appid)
                    if fact is None:
                        continue
                    subject = f'{game_id}#{edition["id"]}'
                    if not fact.get('listed'):
                        self.conflicts.append({'kind': 'appid-unlisted', 'subject': subject,
                                               'kept': {'source': game.provenance.get('editions', 'curated'), 'value': appid},
                                               'other': {'source': 'steam-store', 'value': 'not listed on the Steam store'}})
                        continue
                    if fact.get('redirects_to'):
                        self.conflicts.append({'kind': 'appid-redirect', 'subject': subject,
                                               'kept': {'source': 'catalogue', 'value': appid},
                                               'other': {'source': 'steam-store', 'value': fact['redirects_to']}})
                        continue
                    if edition['id'] in ('steam', game.value['editions'][0]['id']):
                        hint = game.get('name')
                        game.put('name', fact['name'], 'steam-store')
                        if hint and game.provenance.get('name') == 'steam-store' and not same_title(hint, fact['name']) \
                                and game_id not in self.checked_names:
                            self.conflicts.append({'kind': 'name-mismatch', 'subject': game_id,
                                                   'kept': {'source': 'steam-store', 'value': fact['name']},
                                                   'other': {'source': 'pcvr-mods-hub', 'value': hint}})
                    if 'platforms' not in edition and fact.get('platforms'):
                        edition['platforms'] = fact['platforms']
                        game.provenance[f'editions[{edition["id"]}].platforms'] = 'steam-store'
                    vr = any(fact.get(f) for f in ('vr_support', 'vr_supported', 'vr_only'))
                    if 'native_vr' not in edition:
                        edition['native_vr'] = 'yes' if vr else 'no'
                        game.provenance[f'editions[{edition["id"]}].native_vr'] = 'steam-store'
                    if vr:
                        self.ensure_native(game_id, edition['id'], appid, fact)

    def ensure_native(self, game_id: str, edition_id: str, appid: int, fact: dict) -> None:
        for impl in self.implementations.values():
            if impl.value['game'] == game_id and impl.value.get('type') == 'native' \
                    and edition_id in impl.value.get('editions', [edition_id]):
                return
        impl_id = f'{game_id}/native' if f'{game_id}/native' not in self.implementations else f'{game_id}/native-{edition_id}'
        impl = Entity({'id': impl_id, 'game': game_id, 'name': 'Built-in VR', 'type': 'native',
                       'editions': [edition_id], 'distribution': {'kind': 'built-in', 'steam_appid': appid}},
                      'steam-store', self.conflicts, impl_id)
        if fact.get('tracked_controllers'):
            impl.put('xr.motion_controls', 'yes', 'steam-store')
        self.implementations[impl_id] = impl

    def apply_github(self, snapshot: dict) -> None:
        facts = {r['key'].lower(): r for r in snapshot['records']}
        for impl_id, impl in sorted(self.implementations.items()):
            repository = impl.get('project.repository')
            fact = facts.get((repository or '').lower())
            if not fact:
                continue
            if fact.get('missing'):
                self.conflicts.append({'kind': 'repository-missing', 'subject': impl_id,
                                       'kept': {'source': impl.provenance['project.repository'], 'value': repository},
                                       'other': {'source': 'github-releases', 'value': 'not found'}})
                continue
            if fact.get('licence'):
                impl.put('licence', fact['licence'], 'github-releases')
            release = fact.get('release')
            if release:
                if release.get('tag'):
                    impl.put('release.version', release['tag'], 'github-releases')
                impl.put('release.date', release['date'], 'github-releases')

    # -- compatibility -------------------------------------------------------------
    def compatibility(self) -> list[dict]:
        records = []
        for path in sorted(self.layout.compatibility.glob('*/*.json')):
            record = load(path)
            self.check(record, 'compatibility.schema.json', f'compatibility/{path.parent.name}/{path.name}')
            if path.parent.name != record['game'] or path.stem != record['id']:
                raise BuildError(f'{path}: must be compatibility/<game>/<id>.json')
            if record['game'] not in self.games:
                raise BuildError(f'{path.name}: unknown game {record["game"]}')
            impl_id = self.aliases.get(record['implementation'], record['implementation'])
            if impl_id not in self.implementations:
                raise BuildError(f'{path.name}: unknown implementation {record["implementation"]}')
            if self.implementations[impl_id].value['game'] != record['game']:
                raise BuildError(f'{path.name}: {impl_id} belongs to another game')
            records.append(dict(record, implementation=impl_id))
        ids = [ref(r) for r in records]
        if len(ids) != len(set(ids)):
            raise BuildError('compatibility record ids must be unique within a game')
        for impl_id in sorted({r['implementation'] for r in records}):
            self.implementations[impl_id].value['txr'] = summarise([r for r in records if r['implementation'] == impl_id])
        return sorted(records, key=ref)

    # -- output --------------------------------------------------------------------
    def build(self) -> dict:
        self.load_curated()
        overrides = self.load_overrides()
        snapshots = {name: self.snapshot(name) for name in SOURCES}
        self.apply_hub(snapshots['pcvr-mods-hub'], overrides)
        pending = self.apply_flat2vr(snapshots['awesome-flat2vr'], overrides)
        for (source, key), override in sorted(overrides.items()):
            self.conflicts.append({'kind': 'stale-override', 'subject': f'{source}:{key}',
                                   'kept': {'source': 'override', 'value': override['reason']},
                                   'other': {'source': source, 'value': 'no record with this key'}})
        self.apply_steam(snapshots['steam-store'])
        self.apply_github(snapshots['github-releases'])
        self.flat2vr_review(pending)
        compatibility = self.compatibility()
        games = []
        for game_id, game in sorted(self.games.items()):
            value = dict(game.value)
            if 'name' not in value:
                value['name'] = game_id
                self.unresolved.append({'source': 'catalogue', 'key': game_id, 'reason': 'no name from any source'})
            value['editions'] = sorted(value['editions'], key=lambda e: e['id'])
            for edition in value['editions']:
                if 'executables' in edition:
                    edition['executables'] = sorted({e['path']: e for e in edition['executables']}.values(), key=lambda e: e['path'])
            value['provenance'] = dict(sorted(game.provenance.items()))
            games.append(value)
        implementations = []
        for impl_id, impl in sorted(self.implementations.items()):
            value = dict(impl.value)
            value['provenance'] = dict(sorted(impl.provenance.items()))
            if 'aliases' in value:
                value['aliases'] = sorted(value['aliases'])
            implementations.append(value)
        key = lambda c: (c['kind'], c['subject'], c.get('field', ''), str(c['other']['value']))
        catalogue = {
            'schema': CATALOGUE,
            'sources': [{'id': s.id, 'name': s.name, 'url': s.url, 'licence': s.licence,
                         'revision': snapshots[s.id].get('revision'), 'records': len(snapshots[s.id]['records'])}
                        for s in SOURCES.values()],
            'games': games,
            'implementations': implementations,
            'compatibility': compatibility,
            'unresolved': sorted(self.unresolved, key=lambda u: (u['source'], u['key'])),
            'conflicts': sorted(self.conflicts, key=key),
        }
        self.check(catalogue, 'catalogue.schema.json', 'catalogue.json')
        return catalogue


def ref(record: dict) -> str:
    """A compatibility record's catalogue-wide name: game/id, its path below compatibility/."""
    return f'{record["game"]}/{record["id"]}'


def summarise(records: list[dict]) -> list[dict]:
    """The latest observed result per route. A route whose latest result ranks below an
    earlier one is marked as a regression."""
    summary = []
    for route in sorted({r['route'] for r in records}):
        observed = sorted((r for r in records if r['route'] == route and r['basis'] == 'observed'),
                          key=lambda r: (r.get('observed') or r['recorded'], ref(r)))
        if not observed:
            latest = max((r for r in records if r['route'] == route), key=lambda r: (r['recorded'], ref(r)))
            summary.append({'route': route, 'status': 'untested', 'record': ref(latest), 'date': latest['recorded'],
                            'basis': latest['basis']})
            continue
        latest = observed[-1]
        entry = {'route': route, 'status': latest['status'], 'record': ref(latest),
                 'date': latest.get('observed') or latest['recorded'], 'basis': 'observed'}
        best = max(STATUS_RANK.get(r['status'], 0) for r in observed[:-1]) if len(observed) > 1 else -1
        if latest['status'] == 'regression' or STATUS_RANK.get(latest['status'], 0) < best:
            entry['regression'] = True
        summary.append(entry)
    return summary


def build(layout: Layout) -> dict:
    return Builder(layout).build()
