"""Source adapters. Each one fetches an upstream source and turns it into a normalised
snapshot: a sorted list of records with a ``key``. Parsing is separate from fetching so
tests use fixtures and never touch the network.

Upstream data is untrusted. Adapters read JSON only; they never run, import or install
anything they download, and they keep only factual fields (names, identifiers, links,
flags). Free text copied from store pages is dropped.
"""
from __future__ import annotations

import datetime
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable, Iterable

USER_AGENT = 'threshold-xr-vr-catalogue (+https://github.com/NikNakk/threshold-xr)'
DATE = re.compile(r'^\d{4}-\d{2}-\d{2}$')
REPOSITORY = re.compile(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')


class SourceError(Exception):
    """The source could not be used this time; its previous snapshot stays."""


class Http:
    """JSON over HTTPS with a timeout and polite retries. Tests replace ``get``."""

    def __init__(self, token: str | None = None, sleep: Callable[[float], None] = time.sleep):
        self.token = token
        self.sleep = sleep

    def get(self, url: str, *, github: bool = False, attempts: int = 3) -> bytes | None:
        """The body, or None for 404. Raises SourceError for anything else."""
        headers = {'User-Agent': USER_AGENT}
        if github:
            headers['Accept'] = 'application/vnd.github+json'
            if self.token:
                headers['Authorization'] = f'Bearer {self.token}'
        for attempt in range(attempts):
            request = urllib.request.Request(url, headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    return response.read(16 * 1024 * 1024 + 1)[: 16 * 1024 * 1024]
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    return None
                if error.code in (403, 429, 500, 502, 503, 504) and attempt + 1 < attempts:
                    self.sleep(30 * (attempt + 1))
                    continue
                raise SourceError(f'{url}: HTTP {error.code}') from error
            except (urllib.error.URLError, TimeoutError, OSError) as error:
                if attempt + 1 < attempts:
                    self.sleep(5 * (attempt + 1))
                    continue
                raise SourceError(f'{url}: {error}') from error
        raise SourceError(f'{url}: no response')


def as_int(value) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value if value > 0 else None
    if isinstance(value, str) and value.strip().isdigit():
        number = int(value.strip())
        return number if number > 0 else None
    return None


def https(value) -> str | None:
    if isinstance(value, str) and re.match(r'^https://\S+$', value.strip()):
        return value.strip()
    return None


class Source:
    id = ''
    name = ''
    url = ''
    licence = ''
    #: A refresh that keeps fewer than this share of the previous records is refused.
    shrink_tolerance = 0.8
    #: Without a previous snapshot, a refresh needs at least this many records.
    minimum_records = 1
    #: Sources that look up what the catalogue asks for check each lookup instead: a
    #: failed lookup keeps its previous record, and most lookups failing fails the source.
    lookup_source = False

    def fetch(self, http: Http, context: dict) -> tuple[list[dict], str | None, list[str]]:
        """Records, revision and warnings. ``context`` carries the previous snapshot and
        the identifiers the catalogue currently uses."""
        raise NotImplementedError


class PCVRModsHub(Source):
    """Mr-Nlce/PCVR-Mods-Installer-Hub, MIT. Its installer reads Core/Modules/Catalog.json."""

    id = 'pcvr-mods-hub'
    name = 'PCVR Mods Installer Hub'
    url = 'https://github.com/Mr-Nlce/PCVR-Mods-Installer-Hub'
    licence = 'MIT'
    repository = 'Mr-Nlce/PCVR-Mods-Installer-Hub'
    path = 'Core/Modules/Catalog.json'
    minimum_records = 100
    #: Tags that say something about VR support; the rest are genres and names.
    vr_tags = {'openxr', 'openvr', 'steamvr', 'uevr', 'motion controls', 'gamepad', 'coop', 'multiplayer', 'wip', '6dof', '3dof'}

    def fetch(self, http, context):
        body = http.get(f'https://api.github.com/repos/{self.repository}/commits/main', github=True)
        if body is None:
            raise SourceError('repository not found')
        revision = json.loads(body)['sha']
        raw = http.get(f'https://raw.githubusercontent.com/{self.repository}/{revision}/{self.path}')
        if raw is None:
            raise SourceError(f'{self.path} not found at {revision}')
        records, warnings = self.parse(raw)
        return records, revision, warnings

    def parse(self, raw: bytes) -> tuple[list[dict], list[str]]:
        try:
            document = json.loads(raw.decode('utf-8-sig'))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise SourceError(f'Catalog.json is not JSON: {error}') from error
        games = document.get('games') if isinstance(document, dict) else None
        if not isinstance(games, list):
            raise SourceError('Catalog.json has no games list')
        records, warnings = [], []
        for index, game in enumerate(games):
            try:
                records.append(self.record(game))
            except ValueError as error:
                warnings.append(f'entry {index}: {error}')
        if games and len(warnings) > len(games) // 10:
            raise SourceError(f'{len(warnings)} of {len(games)} entries are malformed')
        keys = [r['key'] for r in records]
        duplicates = sorted({k for k in keys if keys.count(k) > 1})
        if duplicates:
            raise SourceError(f'duplicate ids: {", ".join(duplicates)}')
        return sorted(records, key=lambda r: r['key']), warnings

    def record(self, game) -> dict:
        if not isinstance(game, dict):
            raise ValueError('not an object')
        key, title = game.get('Id'), game.get('Title')
        if not isinstance(key, str) or not re.match(r'^[A-Za-z0-9._-]+$', key or ''):
            raise ValueError(f'bad Id {key!r}')
        if not isinstance(title, str) or not title.strip():
            raise ValueError(f'{key}: no Title')

        def text(name):
            value = game.get(name)
            return value.strip() if isinstance(value, str) and value.strip() else None

        def ids(name, pattern=None):
            values = game.get(name) or []
            values = values if isinstance(values, list) else [values]
            return sorted({str(v).strip() for v in values if isinstance(v, (str, int)) and str(v).strip()
                           and (pattern is None or re.match(pattern, str(v).strip()))})

        record = {
            'key': key,
            'title': title.strip(),
            'mod': text('Mod'),
            'author': text('Author'),
            'note': text('Description'),
            'steam_appid': as_int(game.get('SteamId')),
            'original_appids': sorted({a for a in (as_int(v) for v in (game.get('OriginalGameAppIds') or [])) if a}),
            'alt_appid': as_int(game.get('SteamIdAlt')),
            'gog_ids': ids('GogProductIds', r'^\d+$'),
            'epic_ids': ids('EpicAppNames'),
            'controls': text('Controls'),
            'room_scale': game.get('Roomscale') if isinstance(game.get('Roomscale'), bool) else None,
            'tags': sorted({t.strip().lower() for t in game.get('Tags') or [] if isinstance(t, str)} & self.vr_tags),
            'labels': sorted({v.strip() for v in (game.get('TilePill'), game.get('Pill')) if isinstance(v, str) and v.strip()}),
            'repositories': [r for r in (text('GithubRepo'), text('GithubRepoB')) if r and REPOSITORY.match(r)],
            'info_url': https(game.get('InfoUrl')),
            'mod_page_url': https(game.get('ModPageUrl')),
            'download_url': https(game.get('DownloadUrl')),
            'released': text('ModReleasedDate') if DATE.match(text('ModReleasedDate') or '') else None,
            'wip': game.get('Wip') if isinstance(game.get('Wip'), bool) else None,
            'standalone': game.get('StandaloneVR') is True,
            'requires_rom': game.get('RequiresRom') is True,
            'distribution': text('Type'),
            'game_exe': (text('GameExe') or '').replace('\\', '/').rsplit('/', 1)[-1] or None,
        }
        return {k: v for k, v in record.items() if v not in (None, [], False)}


class AwesomeFlat2VR(Source):
    """jrejaud/awesome-flat2vr, CC0. Its build writes data/ports.json from one YAML file
    per port. Almost every entry is written by its discovery bot, which uses a language
    model and commits without review, so the build attaches a port to a game only after a
    person has matched it (an override) and marks what it adds as not checked."""

    id = 'awesome-flat2vr'
    name = 'awesome-flat2vr'
    url = 'https://github.com/jrejaud/awesome-flat2vr'
    licence = 'CC0-1.0'
    repository = 'jrejaud/awesome-flat2vr'
    path = 'data/ports.json'
    minimum_records = 100
    #: Ports for a PC; standalone headset ports cannot run through Threshold XR.
    platforms = {'pcvr', 'both'}
    categories = {'mod', 'source-port', 'profile'}
    statuses = {'alpha', 'beta', 'stable', 'abandoned'}
    controls = {'6dof', '3dof', 'gamepad', 'mixed'}

    def fetch(self, http, context):
        body = http.get(f'https://api.github.com/repos/{self.repository}/commits/main', github=True)
        if body is None:
            raise SourceError('repository not found')
        revision = json.loads(body)['sha']
        raw = http.get(f'https://raw.githubusercontent.com/{self.repository}/{revision}/{self.path}')
        if raw is None:
            raise SourceError(f'{self.path} not found at {revision}')
        records, warnings = self.parse(raw)
        return records, revision, warnings

    def parse(self, raw: bytes) -> tuple[list[dict], list[str]]:
        try:
            ports = json.loads(raw.decode('utf-8'))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise SourceError(f'ports.json is not JSON: {error}') from error
        if not isinstance(ports, list):
            raise SourceError('ports.json is not a list of ports')
        records, warnings, skipped = [], [], 0
        for index, port in enumerate(ports):
            try:
                record = self.record(port)
            except ValueError as error:
                warnings.append(f'entry {index}: {error}')
                continue
            if record is None:
                skipped += 1
            else:
                records.append(record)
        if ports and len(warnings) > len(ports) // 10:
            raise SourceError(f'{len(warnings)} of {len(ports)} entries are malformed')
        keys = [r['key'] for r in records]
        duplicates = sorted({k for k in keys if keys.count(k) > 1})
        if duplicates:
            raise SourceError(f'duplicate slugs: {", ".join(duplicates)}')
        return sorted(records, key=lambda r: r['key']), warnings

    def record(self, port) -> dict | None:
        """The port's factual fields, or None for a standalone-only port. Free text (notes,
        known bugs, required files), prices, images and review links are dropped."""
        if not isinstance(port, dict):
            raise ValueError('not an object')
        key, name = port.get('slug'), port.get('name')
        if not isinstance(key, str) or not re.match(r'^[a-z0-9]+(?:-[a-z0-9]+)*$', key):
            raise ValueError(f'bad slug {key!r}')
        if not isinstance(name, str) or not name.strip():
            raise ValueError(f'{key}: no name')
        games = port.get('games')
        if not isinstance(games, list) or not games:
            raise ValueError(f'{key}: no games')
        games = unique(g.strip() for g in games if isinstance(g, str) and g.strip())
        if not games:
            raise ValueError(f'{key}: no games')
        if port.get('platform') not in self.platforms:
            return None

        def choice(field, allowed):
            value = port.get(field)
            return value if value in allowed else None

        def text(field):
            value = port.get(field)
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                value = str(value)
            return value.strip() if isinstance(value, str) and value.strip() else None

        def repository(url):
            found = re.match(r'^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?(?:[/?#]|$)', url or '')
            return found.group(1) if found and REPOSITORY.match(found.group(1)) else None

        authors = [a.get('name').strip() for a in port.get('authors') or []
                   if isinstance(a, dict) and isinstance(a.get('name'), str) and a.get('name').strip()]
        source_url, download_url = https(port.get('source_url')), https(port.get('download_url'))
        version_date, last_checked = text('version_date'), text('last_checked')
        record = {
            'key': key,
            'name': name.strip(),
            'games': games,
            'category': choice('category', self.categories),
            'platform': port['platform'],
            'status': choice('status', self.statuses),
            'controls': choice('controls', self.controls),
            'authors': unique(authors),
            'version': None if (text('version') or '').lower() in ('unversioned', 'unknown', 'latest', 'n/a', '-') else text('version'),
            'version_date': version_date if DATE.match(version_date or '') else None,
            'download_url': download_url,
            'source_url': source_url,
            'homepage': https(port.get('homepage')),
            'repository': repository(source_url) or repository(download_url),
            'licence': text('license'),
            'added_by': choice('added_by', {'human', 'bot'}),
            'last_checked': last_checked if DATE.match(last_checked or '') else None,
        }
        return {k: v for k, v in record.items() if v not in (None, [])}

    @staticmethod
    def pairs(record: dict) -> list[tuple[str, str]]:
        """(key, game title) for each game a port covers. A port for one game keeps its
        slug; one for several gets ``<slug>.<game slug>`` per game, so each match is
        reviewed on its own."""
        if len(record['games']) == 1:
            return [(record['key'], record['games'][0])]
        result = []
        for title in record['games']:
            game = re.sub(r'-+', '-', re.sub(r'[^a-z0-9]+', '-', title.casefold())).strip('-') or 'game'
            result.append((f'{record["key"]}.{game}', title))
        return unique(result)


class SteamStore(Source):
    """Steam's public store ``appdetails`` endpoint: names, platforms and VR categories for
    the AppIDs the catalogue uses. No key is needed; requests are spaced out."""

    id = 'steam-store'
    name = 'Steam store app details'
    url = 'https://store.steampowered.com/'
    licence = 'Facts only (AppID, name, platforms, VR categories); store text and media are not kept'
    lookup_source = True
    delay = 1.6
    vr_categories = {31: 'vr_support', 53: 'vr_supported', 54: 'vr_only', 52: 'tracked_controllers'}

    def fetch(self, http, context):
        previous = {r['key']: r for r in (context.get('previous') or {}).get('records', [])}
        appids = sorted(set(context.get('appids', [])))
        if not appids:
            raise SourceError('no AppIDs to look up')
        records, warnings, failures = [], [], 0
        for index, appid in enumerate(appids):
            if index:
                http.sleep(self.delay)
            try:
                body = http.get('https://store.steampowered.com/api/appdetails?' + urllib.parse.urlencode(
                    {'appids': appid, 'filters': 'basic,categories,platforms', 'l': 'english', 'cc': 'US'}))
                records.append(self.parse(appid, body))
            except (SourceError, ValueError) as error:
                failures += 1
                warnings.append(f'{appid}: {error}; previous record kept' if str(appid) in previous else f'{appid}: {error}')
                if str(appid) in previous:
                    records.append(previous[str(appid)])
        if failures > len(appids) // 2:
            raise SourceError(f'{failures} of {len(appids)} lookups failed')
        return sorted(records, key=lambda r: int(r['key'])), None, warnings

    def parse(self, appid: int, body: bytes | None) -> dict:
        if body is None:
            raise ValueError('no response')
        try:
            entry = json.loads(body).get(str(appid))
        except (json.JSONDecodeError, AttributeError) as error:
            raise ValueError(f'bad response: {error}') from error
        if not isinstance(entry, dict):
            raise ValueError('AppID missing from response')
        if entry.get('success') is not True:
            return {'key': str(appid), 'appid': appid, 'listed': False}
        data = entry.get('data') or {}
        if as_int(data.get('steam_appid')) not in (appid, None):
            # Steam answers some AppIDs with another app (a package or a renamed release).
            return {'key': str(appid), 'appid': appid, 'listed': True, 'redirects_to': as_int(data.get('steam_appid')),
                    'name': str(data.get('name') or '').strip() or None}
        name = data.get('name')
        if not isinstance(name, str) or not name.strip():
            raise ValueError('no name')
        categories = {c.get('id') for c in data.get('categories') or [] if isinstance(c, dict)}
        record = {'key': str(appid), 'appid': appid, 'listed': True, 'name': name.strip(),
                  'type': data.get('type') if isinstance(data.get('type'), str) else None,
                  'platforms': sorted({'mac': 'macos'}.get(p, p) for p, on in (data.get('platforms') or {}).items()
                                      if on is True and p in ('windows', 'mac', 'linux'))}
        record.update({flag: True for category, flag in self.vr_categories.items() if category in categories})
        return {k: v for k, v in record.items() if v not in (None, [])}


class GitHubReleases(Source):
    """GitHub's REST API for the mod repositories the catalogue names: licence (SPDX),
    archive state and the newest published release."""

    id = 'github-releases'
    name = 'GitHub repository and release metadata'
    url = 'https://docs.github.com/rest'
    licence = 'Facts only (licence identifier, release tag and date)'
    lookup_source = True
    delay = 0.2

    def fetch(self, http, context):
        previous = {r['key']: r for r in (context.get('previous') or {}).get('records', [])}
        repositories = sorted(set(context.get('repositories', [])), key=str.lower)
        if not repositories:
            raise SourceError('no repositories to look up')
        records, warnings, failures = [], [], 0
        for index, repository in enumerate(repositories):
            if index:
                http.sleep(self.delay)
            try:
                repo = http.get(f'https://api.github.com/repos/{repository}', github=True)
                releases = http.get(f'https://api.github.com/repos/{repository}/releases?per_page=10', github=True) if repo else None
                records.append(self.parse(repository, repo, releases))
            except (SourceError, ValueError) as error:
                failures += 1
                warnings.append(f'{repository}: {error}')
                if repository in previous:
                    records.append(previous[repository])
        if failures > len(repositories) // 2:
            raise SourceError(f'{failures} of {len(repositories)} lookups failed')
        return sorted(records, key=lambda r: r['key'].lower()), None, warnings

    def parse(self, repository: str, repo: bytes | None, releases: bytes | None) -> dict:
        if repo is None:
            return {'key': repository, 'missing': True}
        try:
            info = json.loads(repo)
            listed = json.loads(releases) if releases else []
        except json.JSONDecodeError as error:
            raise ValueError(f'bad response: {error}') from error
        licence = (info.get('license') or {}).get('spdx_id')
        record = {'key': repository,
                  'canonical': info.get('full_name') if info.get('full_name') not in (None, repository) else None,
                  'licence': licence if licence not in (None, 'NOASSERTION') else ('custom' if licence else None),
                  'archived': info.get('archived') is True}
        published = [r for r in listed if isinstance(r, dict) and not r.get('draft') and r.get('published_at')]
        if published:
            newest = max(published, key=lambda r: r['published_at'])
            record['release'] = {'tag': str(newest.get('tag_name') or '').strip() or None,
                                 'date': newest['published_at'][:10], 'prerelease': newest.get('prerelease') is True}
            record['release'] = {k: v for k, v in record['release'].items() if v is not None}
        return {k: v for k, v in record.items() if v not in (None, False)}


SOURCES: dict[str, Source] = {s.id: s for s in (PCVRModsHub(), AwesomeFlat2VR(), SteamStore(), GitHubReleases())}


def http_from_environment() -> Http:
    return Http(token=os.environ.get('GITHUB_TOKEN') or os.environ.get('GH_TOKEN'))


def today() -> str:
    return datetime.date.today().isoformat()


def unique(values: Iterable) -> list:
    seen, result = set(), []
    for value in values:
        if value not in seen:
            seen.add(value)
            result.append(value)
    return result
