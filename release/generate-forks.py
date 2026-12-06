#!/usr/bin/env python3
"""Generate self-contained files to install into each public dependency fork."""
import argparse
import json
from pathlib import Path
import shutil
import ast

import re


def strip_c_comments(text, in_block):
    """Removes /* */ and // comments outside string and character literals."""
    out, i, quote = [], 0, None
    while i < len(text):
        pair = text[i:i + 2]
        if in_block:
            if pair == '*/':
                in_block, i = False, i + 2
            else:
                i += 1
        elif quote:
            out.append(text[i])
            if text[i] == '\\' and i + 1 < len(text):
                out.append(text[i + 1])
                i += 1
            elif text[i] == quote:
                quote = None
            i += 1
        elif pair == '/*':
            in_block, i = True, i + 2
        elif pair == '//':
            break
        else:
            if text[i] in '"\'':
                quote = text[i]
            out.append(text[i])
            i += 1
    return ''.join(out), in_block


def strip_patch_comments(patch):
    """Drops comments from a unified diff's added lines and fixes the hunk headers.

    Context and removed lines are untouched, so the patch applies to the same base.
    """
    lines, result, index = patch.split('\n'), [], 0
    hunk = re.compile(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)')
    path, shift = '', 0
    while index < len(lines):
        line = lines[index]
        if line.startswith('+++ '):
            path, shift = line[4:], 0
        match = hunk.match(line)
        if not match:
            result.append(line)
            index += 1
            continue
        old_start, old_count, new_start, _, tail = match.groups()
        body, index, in_block = [], index + 1, False
        c_like = path.endswith(('.c', '.h', '.m', '.cpp'))
        while index < len(lines) and lines[index][:1] in (' ', '+', '-', '\\'):
            text = lines[index]
            if text[:1] in (' ', '+') and c_like:
                stripped, in_block = strip_c_comments(text[1:], in_block)
                if text[0] == '+':
                    stripped = stripped.rstrip()
                    if stripped.strip() or not text[1:].strip():
                        body.append('+' + stripped)
                else:
                    body.append(text)
            elif text[:1] == '+' and text[1:].lstrip().startswith('#') and not c_like:
                pass
            else:
                body.append(text)
            index += 1
        new_count = sum(1 for text in body if text[:1] in (' ', '+'))
        old_total = int(old_count) if old_count is not None else 1
        original_new = int(match.group(4)) if match.group(4) is not None else 1
        result.append(f'@@ -{old_start},{old_total} +{int(new_start) + shift},{new_count} @@{tail}')
        result.extend(body)
        shift += new_count - original_new
    return '\n'.join(result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('build/release-forks'))
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    forks = json.loads((root / 'forks.json').read_text())
    for component, config in forks.items():
        destination = args.output / component
        workflow = destination / '.github/workflows/threshold-release.yml'
        workflow.parent.mkdir(parents=True, exist_ok=True)
        workflow.write_text((root / 'workflow.yml.in').read_text().replace('@COMPONENT@', component)
                            .replace('@MATRIX@', json.dumps(config['artifacts'])))
        scripts = destination / 'scripts/threshold-release'
        scripts.mkdir(parents=True, exist_ok=True)
        for name in ('build.sh', 'package.py', 'distribution-policy.json'):
            shutil.copy2(root / name, scripts / name)
        if component == 'kosmickrisp':
            patch = (root / 'zink-local.patch').read_text()
            (scripts / 'zink-local.patch').write_text(strip_patch_comments(patch))
            # Mesa requests that generated code carry no generated prose/comments.
            shell = scripts / 'build.sh'
            shell.write_text('\n'.join(line for line in shell.read_text().splitlines()
                                       if not line.lstrip().startswith('#') or line.startswith('#!')) + '\n')
            python = scripts / 'package.py'
            tree = ast.parse(python.read_text())
            for node in ast.walk(tree):
                if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    if node.body and isinstance(node.body[0], ast.Expr) and isinstance(node.body[0].value, ast.Constant) and isinstance(node.body[0].value.value, str):
                        node.body.pop(0)
            python.write_text(ast.unparse(tree) + '\n')
            workflow.write_text('\n'.join(line for line in workflow.read_text().splitlines()
                                          if not line.lstrip().startswith('#')) + '\n')
        print(f"{config['repository']} ({config['base']}): {destination}")


if __name__ == '__main__':
    main()
