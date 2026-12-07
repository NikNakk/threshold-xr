"""Match a game library export against the catalogue.

Two inputs are read: a Steam library export (``{"games": [{"appid": 620, ...}]}``) and
the store-neutral ``threshold-xr/game-library-1`` (``{"store": "gog", "id": "1207658930"}``).
Only identifiers are used. The account ID and the export time are never copied to the
output, so a result can be shared without the library it came from.
"""
from __future__ import annotations

from .build import STATUS_RANK

FILTERS = ('type', 'status', 'graphics_api', 'xr_api', 'motion_controls', 'architecture')


def owned_identifiers(library: dict) -> list[tuple[str, str, str | None]]:
    """(store, id, name) for every game in the export."""
    games = library.get('games')
    if not isinstance(games, list):
        raise ValueError('The library has no games list.')
    owned = []
    generic = library.get('schema') == 'threshold-xr/game-library-1'
    for game in games:
        if not isinstance(game, dict):
            continue
        if generic:
            store, identifier = game.get('store'), game.get('id')
        else:
            store, identifier = 'steam', game.get('appid')
        if store and identifier not in (None, ''):
            owned.append((str(store), str(identifier), game.get('name') if isinstance(game.get('name'), str) else None))
    return owned


def best_status(implementation: dict) -> str:
    statuses = [entry['status'] for entry in implementation.get('txr', [])]
    return max(statuses, key=lambda s: STATUS_RANK.get(s, -1)) if statuses else 'untested'


def keep(implementation: dict, edition: dict, filters: dict) -> bool:
    def wanted(name, values):
        chosen = filters.get(name)
        return not chosen or bool(set(chosen) & set(values))
    graphics = set(implementation.get('graphics_apis', [])) | set(edition.get('graphics_apis', []))
    architectures = {e.get('architecture') for e in edition.get('executables', []) if e.get('architecture')}
    statuses = {entry['status'] for entry in implementation.get('txr', [])} or {'untested'}
    return (wanted('type', [implementation['type']])
            and wanted('status', statuses)
            and wanted('graphics_api', graphics)
            and wanted('xr_api', implementation.get('xr', {}).get('apis', []))
            and wanted('motion_controls', [implementation.get('xr', {}).get('motion_controls', 'unknown')])
            and wanted('architecture', architectures or {'unknown'}))


def summary(implementation: dict, via: str) -> dict:
    result = {'id': implementation['id'], 'name': implementation['name'], 'type': implementation['type'], 'via': via,
              'txr_status': best_status(implementation)}
    xr = implementation.get('xr', {})
    for field in ('apis', 'motion_controls'):
        if field in xr:
            result['xr_' + field] = xr[field]
    if implementation.get('txr'):
        result['txr'] = implementation['txr']
    return result


def match(catalogue: dict, library: dict, filters: dict | None = None) -> dict:
    filters = {k: v for k, v in (filters or {}).items() if v}
    unknown = set(filters) - set(FILTERS)
    if unknown:
        raise ValueError(f'Unknown filters: {", ".join(sorted(unknown))}')
    games = {g['id']: g for g in catalogue['games']}
    by_store: dict[tuple[str, str], tuple[str, str]] = {}
    for game in catalogue['games']:
        for edition in game['editions']:
            for store, values in edition.get('stores', {}).items():
                for value in values:
                    if store == 'other':
                        by_store[(value['store'], str(value['id']))] = (game['id'], edition['id'])
                    else:
                        by_store[(store, str(value))] = (game['id'], edition['id'])
    implementations: dict[str, list[dict]] = {}
    conversion_apps: dict[str, dict] = {}
    for implementation in catalogue['implementations']:
        implementations.setdefault(implementation['game'], []).append(implementation)
        appid = implementation.get('distribution', {}).get('steam_appid')
        if implementation['type'] != 'native' and appid:
            conversion_apps[str(appid)] = implementation
    owned = owned_identifiers(library)
    owned_keys = {(store, identifier) for store, identifier, _ in owned}
    matches, unmatched = [], 0
    for store, identifier, name in sorted(set(owned)):
        hit = by_store.get((store, identifier))
        conversion = conversion_apps.get(identifier) if store == 'steam' else None
        if not hit and not conversion:
            unmatched += 1
            continue
        if not hit:
            # A separately distributed VR conversion the user has added to their library.
            game_id, edition_id = conversion['game'], None
        else:
            game_id, edition_id = hit
        game = games[game_id]
        edition = next((e for e in game['editions'] if e['id'] == edition_id), {})
        available, other_editions = [], []
        for implementation in sorted(implementations.get(game_id, []), key=lambda i: i['id']):
            if not keep(implementation, edition, filters):
                continue
            supported = implementation.get('editions')
            if edition_id is None or supported is None or edition_id in supported:
                via = 'edition support not recorded' if supported is None else 'owned edition'
                if conversion is not None and implementation['id'] == conversion['id']:
                    via = 'owned conversion app'
                available.append(summary(implementation, via))
            else:
                needs = [e for e in game['editions'] if e['id'] in supported]
                owns_needed = any((s, str(v)) in owned_keys for e in needs for s, vs in e.get('stores', {}).items()
                                  if s != 'other' for v in vs)
                if not owns_needed:
                    other_editions.append(dict(summary(implementation, 'needs another edition'),
                                               editions=supported))
        if not available and not other_editions:
            continue
        entry = {'game': game_id, 'name': game['name'], 'store': store, 'store_id': identifier}
        if edition_id:
            entry['edition'] = edition_id
        if game.get('identity') == 'unresolved':
            entry['identity'] = 'unresolved'
        entry['implementations'] = available
        if other_editions:
            entry['other_editions'] = other_editions
        matches.append(entry)
    return {'schema': 'threshold-xr/vr-catalogue-match-1', 'filters': filters,
            'owned': len(set(owned)), 'matched': len(matches), 'unmatched': unmatched,
            'matches': sorted(matches, key=lambda m: (m['name'].casefold(), m['game']))}


def text(result: dict) -> str:
    filters = '; '.join(f'{k}={",".join(v)}' for k, v in result['filters'].items())
    lines = [f'{result["matched"]} of {result["owned"]} owned games have a VR route in the catalogue'
             + (f' (filters: {filters})' if filters else '') + '.']
    for entry in result['matches']:
        lines.append('')
        lines.append(f'{entry["name"]} [{entry["store"]} {entry["store_id"]}]' + (' (identity unresolved)' if entry.get('identity') else ''))
        for implementation in entry['implementations']:
            apis = '/'.join(implementation.get('xr_apis', [])) or 'XR API unknown'
            controls = implementation.get('xr_motion_controls', 'unknown')
            lines.append(f'  - {implementation["name"]} ({implementation["type"]}; {apis}; motion controls {controls}; '
                         f'Threshold XR: {implementation["txr_status"]})')
        for implementation in entry.get('other_editions', []):
            lines.append(f'  - needs {", ".join(implementation["editions"])}: {implementation["name"]} ({implementation["type"]})')
    return '\n'.join(lines) + '\n'
