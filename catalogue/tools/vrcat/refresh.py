"""Refresh source snapshots, keeping the previous snapshot whenever a source fails."""
from __future__ import annotations

from .jsonschema import SchemaStore
from .sources import SOURCES, AwesomeFlat2VR, Http, Source, SourceError
from .store import Layout, load, load_optional, write

SNAPSHOT = 'threshold-xr/vr-catalogue-source-1'


def catalogue_context(layout: Layout) -> dict:
    """The AppIDs and repositories the catalogue currently refers to: curated games,
    curated implementations and the community catalogue's snapshot."""
    appids, repositories = set(), set()
    for path in sorted(layout.games.glob('*.json')):
        game = load(path)
        for edition in game.get('editions', []):
            appids.update(edition.get('stores', {}).get('steam', []))
        for implementation in game.get('implementations', []):
            if implementation.get('distribution', {}).get('steam_appid'):
                appids.add(implementation['distribution']['steam_appid'])
            if implementation.get('project', {}).get('repository'):
                repositories.add(implementation['project']['repository'])
    hub = load_optional(layout.source('pcvr-mods-hub')) or {'records': []}
    for record in hub['records']:
        appids.update(a for a in [record.get('steam_appid'), record.get('alt_appid'), *record.get('original_appids', [])] if a)
        repositories.update(record.get('repositories', []))
    overrides = load_optional(layout.overrides) or {'overrides': []}
    appids.update(o['steam_appid'] for o in overrides['overrides'] if o.get('steam_appid'))
    # awesome-flat2vr ports count once a person has matched them to a game.
    reviewed = {o['target']['key'] for o in overrides['overrides']
                if o['target']['source'] == 'awesome-flat2vr' and not o.get('exclude')}
    flat2vr = load_optional(layout.source('awesome-flat2vr')) or {'records': []}
    for record in flat2vr['records']:
        if record.get('repository') and any(key in reviewed for key, _ in AwesomeFlat2VR.pairs(record)):
            repositories.add(record['repository'])
    return {'appids': sorted(appids), 'repositories': sorted(repositories, key=str.lower)}


def refresh_source(source: Source, layout: Layout, http: Http, *, allow_shrink: bool = False,
                   context: dict | None = None) -> dict:
    """Fetches one source and writes its snapshot when the records changed. Never leaves a
    worse snapshot behind: a failure, an empty answer or a large drop keeps the old one."""
    path = layout.source(source.id)
    previous = load_optional(path)
    report = {'source': source.id, 'previous': len(previous['records']) if previous else 0}
    try:
        records, revision, warnings = source.fetch(http, dict(context or {}, previous=previous))
    except (SourceError, ValueError, KeyError) as error:
        return dict(report, status='failed', error=str(error), records=report['previous'])
    report['warnings'] = warnings
    report['records'] = len(records)
    if not records:
        return dict(report, status='failed', error='the source returned no records')
    floor = int(report['previous'] * source.shrink_tolerance) if previous else source.minimum_records
    if len(records) < floor and not allow_shrink and not source.lookup_source:
        return dict(report, status='failed', records=report['previous'],
                    error=f'only {len(records)} records, expected at least {floor}; kept the previous snapshot')
    snapshot = {'schema': SNAPSHOT, 'source': source.id, 'revision': revision, 'records': records}
    errors = SchemaStore(layout.schema).validate(snapshot, 'source.schema.json')
    if errors:
        return dict(report, status='failed', records=report['previous'], error='; '.join(errors[:5]))
    if previous and previous['records'] == records:
        # Same data at a new upstream commit: keep the file as it is, so a refresh
        # that only moved the upstream revision does not open a pull request.
        return dict(report, status='unchanged')
    write(path, snapshot)
    return dict(report, status='updated')


def refresh(layout: Layout, http: Http, names: list[str] | None = None, *, allow_shrink: bool = False) -> list[dict]:
    """Refreshes sources in dependency order: the community catalogue first, since the
    Steam and GitHub lookups cover the AppIDs and repositories it names."""
    reports = []
    for name in names or list(SOURCES):
        if name not in SOURCES:
            reports.append({'source': name, 'status': 'failed', 'error': 'unknown source'})
            continue
        reports.append(refresh_source(SOURCES[name], layout, http, allow_shrink=allow_shrink,
                                      context=catalogue_context(layout)))
    return reports
