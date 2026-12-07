"""The awesome-flat2vr review list: ports nobody has matched to a catalogue game yet.

A match is a decision a person makes. ``review`` prints what is waiting, and with
``accept`` writes overrides for the matches named on the command line (or every
same-name match with ``--all-same-name``) so that ``git diff`` shows exactly what was
accepted before it is committed.
"""
from __future__ import annotations

from .sources import AwesomeFlat2VR
from .store import Layout, load, load_optional, write

SOURCE = 'awesome-flat2vr'


def pending(layout: Layout) -> list[dict]:
    """Each unmatched port and game, with its listing's details and the game of the same
    name, if there is one. Reads the built catalogue, so run ``build`` first."""
    catalogue = load(layout.catalogue)
    games = {g['id']: g for g in catalogue['games']}
    snapshot = load_optional(layout.source(SOURCE)) or {'records': []}
    ports = {key: (title, record) for record in snapshot['records'] for key, title in AwesomeFlat2VR.pairs(record)}
    items = []
    for entry in catalogue['unresolved']:
        if entry['source'] != SOURCE or entry['key'] not in ports:
            continue
        title, record = ports[entry['key']]
        item = {'key': entry['key'], 'title': title, 'port': record['name'],
                'link': record.get('source_url') or record.get('download_url') or record.get('homepage'),
                'status': record.get('status'), 'added_by': record.get('added_by')}
        if entry.get('game'):
            game = games[entry['game']]
            item['game'] = {'id': game['id'], 'name': game['name'],
                            'steam': sorted({a for e in game['editions'] for a in e['stores'].get('steam', [])})}
        items.append(item)
    return sorted(items, key=lambda i: (('game' not in i), i['title'].casefold(), i['key']))


def text(items: list[dict]) -> str:
    same = [i for i in items if 'game' in i]
    other = [i for i in items if 'game' not in i]
    lines = [f'{len(items)} awesome-flat2vr ports are waiting for review.', '']
    if same:
        lines.append(f'Same name as a catalogue game ({len(same)}). Check it is the same game, not a remake or sequel:')
        for i in same:
            steam = ', '.join(f'Steam {a}' for a in i['game']['steam']) or 'no Steam ID'
            lines.append(f'  {i["key"]}: {i["port"]} for {i["title"]!r} -> {i["game"]["id"]} '
                         f'({i["game"]["name"]}, {steam})')
        lines.append('')
    if other:
        lines.append(f'No catalogue game with this name ({len(other)}). Needs the game\'s Steam AppID:')
        for i in other:
            lines.append(f'  {i["key"]}: {i["port"]} for {i["title"]!r}' + (f' <{i["link"]}>' if i.get('link') else ''))
        lines.append('')
    lines.append('Accept matches with: vrcat.py review accept KEY[=GAME|=APPID] ... (see docs/vr-catalogue.md)')
    return '\n'.join(lines) + '\n'


def accept(layout: Layout, choices: list[str], *, all_same_name: bool, today: str) -> list[str]:
    """Adds an override for each choice and returns a line per decision.

    ``KEY`` accepts the same-name game; ``KEY=game-id`` or ``KEY=APPID`` names the game;
    ``KEY=exclude`` leaves the port out for good."""
    items = {i['key']: i for i in pending(layout)}
    catalogue = load(layout.catalogue)
    games = {g['id']: g for g in catalogue['games']}
    decisions: dict[str, dict] = {}
    if all_same_name:
        for key, item in items.items():
            if 'game' in item:
                decisions[key] = {'game': item['game']['id']}
    for choice in choices:
        key, _, value = choice.partition('=')
        if key not in items:
            raise ValueError(f'{key} is not waiting for review')
        if not value:
            if 'game' not in items[key]:
                raise ValueError(f'{key}: no game has the same name; give KEY=GAME or KEY=APPID')
            decisions[key] = {'game': items[key]['game']['id']}
        elif value == 'exclude':
            decisions[key] = {'exclude': True}
        elif value.isdigit():
            decisions[key] = {'steam_appid': int(value)}
        elif value in games:
            decisions[key] = {'game': value}
        else:
            raise ValueError(f'{key}: {value} is not a catalogue game, an AppID or exclude')
    if not decisions:
        return []
    for decision in decisions.values():
        # steam-<appid> games are renamed when a curated file takes them over; the AppID is not.
        if decision.get('game', '').startswith('steam-') and decision['game'][6:].isdigit():
            decision['steam_appid'] = int(decision.pop('game')[6:])
    document = load_optional(layout.overrides) or {'schema': 'threshold-xr/vr-catalogue-overrides-1', 'overrides': []}
    report = []
    for key, decision in sorted(decisions.items()):
        item = items[key]
        if decision.get('exclude'):
            reason = f'Left out in review: {item["port"]} for {item["title"]}'
            report.append(f'{key}: left out')
        elif 'game' in decision:
            name = games[decision['game']]['name']
            reason = f'Reviewed: {item["port"]} is for {name}'
            report.append(f'{key}: {item["title"]!r} -> {decision["game"]} ({name})')
        else:
            reason = f'Reviewed: {item["port"]} is for {item["title"]}, Steam AppID {decision["steam_appid"]}'
            report.append(f'{key}: {item["title"]!r} -> Steam {decision["steam_appid"]}')
        document['overrides'].append({'target': {'source': SOURCE, 'key': key}, **decision, 'reason': reason, 'checked': today})
    document['overrides'].sort(key=lambda o: (o['target']['source'], o['target']['key']))
    write(layout.overrides, document)
    return report
