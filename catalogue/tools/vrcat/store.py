"""Where the catalogue's files live, and deterministic JSON reading and writing."""
from __future__ import annotations

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class Layout:
    def __init__(self, root: Path = ROOT):
        self.root = Path(root)
        self.schema = self.root / 'schema'
        self.games = self.root / 'curated' / 'games'
        self.overrides = self.root / 'curated' / 'overrides.json'
        self.compatibility = self.root / 'compatibility'
        self.sources = self.root / 'sources'
        self.catalogue = self.root / 'catalogue.json'

    def source(self, source_id: str) -> Path:
        return self.sources / f'{source_id}.json'


def dumps(value) -> str:
    """Stable output: sorted keys, two-space indent, UTF-8 text, final newline."""
    return json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + '\n'


def load(path: Path):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def load_optional(path: Path):
    return load(path) if Path(path).exists() else None


def write(path: Path, value) -> bool:
    """Writes only when the content changes. Returns whether it changed."""
    path = Path(path)
    text = dumps(value)
    if path.exists() and path.read_text(encoding='utf-8') == text:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + '.tmp')
    temporary.write_text(text, encoding='utf-8')
    temporary.replace(path)
    return True
