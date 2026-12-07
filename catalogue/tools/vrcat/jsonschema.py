"""A small JSON Schema validator for the catalogue's own schemas.

It supports the subset the schemas in ``catalogue/schema`` use: ``type``, ``enum``,
``const``, ``properties``, ``required``, ``additionalProperties``, ``propertyNames``,
``items``, ``minItems``, ``uniqueItems``, ``minLength``, ``pattern``, ``minimum``,
``maximum``, ``anyOf``, ``oneOf`` and ``$ref`` (within a file, or to another file in the
same folder as ``other.schema.json#/$defs/name``). It stays in the standard library so
the catalogue tools run with the system Python and no packages.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

TYPES = {
    'object': lambda v: isinstance(v, dict),
    'array': lambda v: isinstance(v, list),
    'string': lambda v: isinstance(v, str),
    'integer': lambda v: isinstance(v, int) and not isinstance(v, bool),
    'number': lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    'boolean': lambda v: isinstance(v, bool),
    'null': lambda v: v is None,
}


class SchemaStore:
    def __init__(self, folder: Path):
        self.folder = Path(folder)
        self._cache: dict[str, dict] = {}

    def load(self, name: str) -> dict:
        if name not in self._cache:
            self._cache[name] = json.loads((self.folder / name).read_text(encoding='utf-8'))
        return self._cache[name]

    def validate(self, value, name: str) -> list[str]:
        """Every problem found in ``value`` against schema file ``name``, as path: message."""
        errors: list[str] = []
        self._check(value, self.load(name), name, '$', errors)
        return errors

    def _resolve(self, ref: str, current: str) -> tuple[dict, str]:
        file, _, pointer = ref.partition('#')
        file = file or current
        node = self.load(file)
        for part in [p for p in pointer.split('/') if p]:
            node = node[part]
        return node, file

    def _check(self, value, schema: dict, file: str, path: str, errors: list[str]) -> None:
        if '$ref' in schema:
            target, target_file = self._resolve(schema['$ref'], file)
            self._check(value, target, target_file, path, errors)
        kinds = schema.get('type')
        if kinds is not None:
            kinds = [kinds] if isinstance(kinds, str) else kinds
            if not any(TYPES[k](value) for k in kinds):
                errors.append(f'{path}: expected {" or ".join(kinds)}')
                return
        if 'const' in schema and value != schema['const']:
            errors.append(f'{path}: must be {schema["const"]!r}')
        if 'enum' in schema and value not in schema['enum']:
            errors.append(f'{path}: {value!r} is not one of {schema["enum"]}')
        if isinstance(value, str):
            if len(value) < schema.get('minLength', 0):
                errors.append(f'{path}: too short')
            if 'pattern' in schema and not re.search(schema['pattern'], value):
                errors.append(f'{path}: {value!r} does not match {schema["pattern"]}')
        if TYPES['number'](value):
            if 'minimum' in schema and value < schema['minimum']:
                errors.append(f'{path}: below {schema["minimum"]}')
            if 'maximum' in schema and value > schema['maximum']:
                errors.append(f'{path}: above {schema["maximum"]}')
        if isinstance(value, list):
            if len(value) < schema.get('minItems', 0):
                errors.append(f'{path}: needs at least {schema["minItems"]} items')
            if schema.get('uniqueItems'):
                seen = [json.dumps(v, sort_keys=True) for v in value]
                if len(seen) != len(set(seen)):
                    errors.append(f'{path}: items must be unique')
            if 'items' in schema:
                for index, item in enumerate(value):
                    self._check(item, schema['items'], file, f'{path}[{index}]', errors)
        if isinstance(value, dict):
            for key in schema.get('required', []):
                if key not in value:
                    errors.append(f'{path}: missing {key}')
            properties = schema.get('properties', {})
            extra = schema.get('additionalProperties', True)
            names = schema.get('propertyNames')
            for key, item in value.items():
                if names is not None:
                    self._check(key, names, file, f'{path}.<{key}>', errors)
                if key in properties:
                    self._check(item, properties[key], file, f'{path}.{key}', errors)
                elif extra is False:
                    errors.append(f'{path}: unexpected field {key}')
                elif isinstance(extra, dict):
                    self._check(item, extra, file, f'{path}.{key}', errors)
        for keyword in ('anyOf', 'oneOf'):
            if keyword in schema:
                matches = 0
                for option in schema[keyword]:
                    trial: list[str] = []
                    self._check(value, option, file, path, trial)
                    matches += not trial
                if matches == 0 or (keyword == 'oneOf' and matches > 1):
                    errors.append(f'{path}: matches {matches} of the {keyword} options')
