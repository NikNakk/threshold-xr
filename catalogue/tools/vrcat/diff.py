"""A reviewer's summary of what changed between two catalogues."""
from __future__ import annotations

import json

#: Fields that change with every upstream release or wording edit. They are listed in
#: the summary's counts but do not by themselves make a refresh worth reviewing.
MINOR = {'provenance', 'aliases', 'description', 'release', 'authors', 'project'}


def index(catalogue: dict, kind: str) -> dict[str, dict]:
    items = {}
    for item in catalogue.get(kind, []):
        items[item['id']] = item
    return items


def resolve(old_id: str, new: dict[str, dict], aliases: dict[str, str]) -> str | None:
    if old_id in new:
        return old_id
    return aliases.get(old_id)


def changed_fields(old: dict, new: dict) -> list[str]:
    keys = sorted(set(old) | set(new))
    return [k for k in keys if k not in ('id',) and json.dumps(old.get(k), sort_keys=True) != json.dumps(new.get(k), sort_keys=True)]


def diff(old: dict, new: dict) -> dict:
    """Additions, removals and changes. ``meaningful`` is false when only revisions,
    provenance or release details moved."""
    result = {}
    aliases = {a: i['id'] for i in new.get('implementations', []) for a in i.get('aliases', [])}
    for kind in ('games', 'implementations'):
        before, after = index(old, kind), index(new, kind)
        mapped = {o: resolve(o, after, aliases if kind == 'implementations' else {}) for o in before}
        added = sorted(set(after) - {m for m in mapped.values() if m})
        removed = sorted(o for o, m in mapped.items() if m is None)
        changed, minor = [], []
        for o, m in sorted(mapped.items()):
            if m is None:
                continue
            fields = changed_fields(before[o], after[m])
            if not fields:
                continue
            (changed if any(f not in MINOR for f in fields) else minor).append({'id': m, 'fields': fields})
        result[kind] = {'added': added, 'removed': removed, 'changed': changed, 'minor': minor}
    before = {f'{r["game"]}/{r["id"]}': r['status'] for r in old.get('compatibility', [])}
    after = {f'{r["game"]}/{r["id"]}': r['status'] for r in new.get('compatibility', [])}
    result['compatibility'] = {
        'added': sorted(set(after) - set(before)), 'removed': sorted(set(before) - set(after)),
        'changed': [{'id': i, 'from': before[i], 'to': after[i]} for i in sorted(set(before) & set(after)) if before[i] != after[i]]}

    def keyed(items, fields):
        return {json.dumps({f: item.get(f) for f in fields}, sort_keys=True) for item in items}
    for kind, fields in (('unresolved', ('source', 'key', 'reason')), ('conflicts', ('kind', 'subject', 'field'))):
        b, a = keyed(old.get(kind, []), fields), keyed(new.get(kind, []), fields)
        result[kind] = {'added': [json.loads(x) for x in sorted(a - b)],
                        'removed': [json.loads(x) for x in sorted(b - a)]}
    result['meaningful'] = any(result[k][f] for k in ('games', 'implementations') for f in ('added', 'removed', 'changed')) \
        or any(result['compatibility'].values()) or any(result[k][f] for k in ('unresolved', 'conflicts') for f in ('added', 'removed'))
    return result


def markdown(result: dict, old: dict, new: dict) -> str:
    names = {g['id']: g['name'] for g in new.get('games', []) + old.get('games', [])}
    impls = {i['id']: i for i in old.get('implementations', []) + new.get('implementations', [])}

    def label(kind, item_id):
        if kind == 'games':
            return f'{names.get(item_id, item_id)} (`{item_id}`)'
        impl = impls.get(item_id, {})
        return f'{impl.get("name", item_id)} for {names.get(impl.get("game"), impl.get("game"))} (`{item_id}`, {impl.get("type", "?")})'

    lines = ['# VR catalogue changes', '']
    counts = lambda c: ', '.join(f'{len(v)} {k}' for k, v in c.items())
    lines.append(f'- Games: {counts(result["games"])}')
    lines.append(f'- Implementations: {counts(result["implementations"])}')
    lines.append(f'- Compatibility records: {counts(result["compatibility"])}')
    lines.append(f'- Unresolved: {counts(result["unresolved"])}; conflicts: {counts(result["conflicts"])}')
    if not result['meaningful']:
        lines += ['', 'Nothing substantive changed.']
    for kind in ('games', 'implementations'):
        part = result[kind]
        for title, key in (('Added', 'added'), ('Removed', 'removed')):
            if part[key]:
                lines += ['', f'## {title} {kind}', ''] + [f'- {label(kind, i)}' for i in part[key][:200]]
                if len(part[key]) > 200:
                    lines.append(f'- … and {len(part[key]) - 200} more')
        if part['changed']:
            lines += ['', f'## Changed {kind}', ''] + [f'- {label(kind, c["id"])}: {", ".join(c["fields"])}' for c in part['changed'][:200]]
    if any(result['compatibility'].values()):
        lines += ['', '## Compatibility', '']
        lines += [f'- added `{i}`' for i in result['compatibility']['added']]
        lines += [f'- removed `{i}`' for i in result['compatibility']['removed']]
        lines += [f'- `{c["id"]}`: {c["from"]} → {c["to"]}' for c in result['compatibility']['changed']]
    for kind in ('unresolved', 'conflicts'):
        for title, key in (('New', 'added'), ('Resolved', 'removed')):
            if result[kind][key]:
                lines += ['', f'## {title} {kind}', '']
                lines += ['- ' + ', '.join(f'{k}: {v}' for k, v in item.items() if v) for item in result[kind][key][:100]]
    return '\n'.join(lines) + '\n'
