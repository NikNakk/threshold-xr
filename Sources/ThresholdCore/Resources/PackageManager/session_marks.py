#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Mark moments in a Steam (NotProton) VR game and list the shaders in use at each.

Start this, then launch the game with
    NOTPROTON_ENV_XRT_SESSION_RECORD_DIR=<dir>
in its launch options (the tool prints the line). Monado then records the session
into <dir>, and KosmicKrisp watches it. Press Enter here (or hold both thumbsticks
for 0.8 s) to mark a moment: Monado saves the next frame as mark_<n>.ppm, and
KosmicKrisp logs every fragment shader drawn in the next half second, with the
images each one samples and the foveation maps they carry. Type q and Enter (or
press Ctrl-D) when done: the tool writes <dir>/marks.md, with each mark's frame,
shaders and MSL (dumped to <dir>/msl).
"""
import argparse
import re
import shutil
import subprocess
import sys
import time
from collections import OrderedDict
from datetime import datetime
from pathlib import Path

STEAM = Path.home() / 'Library/Application Support/Steam/steamapps'
MARK_LINE = re.compile(r'kk-mark (\d+): (.*)$')
DRAW = re.compile(r'FS-([0-9a-f]{8}) draw into (0x[0-9a-f]+|\(nil\)|0x0) (\d+)x(\d+) fmt (\d+) fdm=(\d) map=(\d+)')


def parse_marks(log_text):
    """kk-mark lines grouped by mark: {n: [(draw fields, [binding lines])]}."""
    marks = OrderedDict()
    for line in log_text.splitlines():
        m = MARK_LINE.search(line)
        if not m:
            continue
        n, rest = int(m.group(1)), m.group(2)
        entry = marks.setdefault(n, [])
        d = DRAW.search(rest)
        if d:
            entry.append((d.groups(), []))
        elif rest.startswith('  ') and entry:
            entry[-1][1].append(rest.strip())
    return marks


def to_png(ppm):
    png = ppm.with_suffix('.png')
    if not png.exists():
        subprocess.run(['sips', '-s', 'format', 'png', str(ppm), '--out', str(png)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return png if png.exists() else ppm


def report(rec, log, offset, requested):
    text = log.read_text(errors='replace')[offset:] if log.is_file() else ''
    marks = parse_marks(text)
    out = [f'# Session marks: {rec.name}', '', f'Log: `{log}`', '']
    frames = sorted(rec.glob('mark_*.ppm'), key=lambda p: int(p.stem.split('_')[1]))
    out.append(f'{len(frames)} frame(s) saved, {len(requested)} mark(s) requested here, '
               f'{len(marks)} mark(s) with shaders logged.')
    for frame in frames:
        n = int(frame.stem.split('_')[1])
        out += ['', f'## Mark {n}', '', f'![mark {n}]({to_png(frame).name})', '']
        draws = marks.get(n, [])
        if not draws:
            out.append('No shaders logged for this mark.')
            continue
        shaders = OrderedDict()
        for fields, bindings in draws:
            fs, target, w, h, fmt, fdm, mapn = fields
            shaders.setdefault(fs, []).append((target, w, h, fmt, fdm, mapn, bindings))
        out.append('| Shader | Target | Foveated | Map | Sampled images |')
        out.append('|---|---|---|---|---|')
        for fs, uses in shaders.items():
            msl = rec / 'msl' / f'FS-{fs}.metal'
            name = f'[FS-{fs}](msl/{msl.name})' if msl.is_file() else f'FS-{fs}'
            for target, w, h, fmt, fdm, mapn, bindings in uses:
                sampled = '<br>'.join(b for b in bindings if 'no map' not in b) or 'none with maps'
                out.append(f'| {name} | {target} {w}x{h} fmt {fmt} | {"yes" if fdm == "1" else "no"} '
                           f'| {mapn} | {sampled} |')
    path = rec / 'marks.md'
    path.write_text('\n'.join(out) + '\n')
    return path, len(frames), len(marks)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--dir', type=Path, default=Path.home() / 'Code/threshold-captures/session',
                   help='recording folder (a previous one is moved aside)')
    p.add_argument('--appid', default='552440', help="Steam app id, for the game's wineopenxr.log")
    p.add_argument('--ready-file', type=Path, help=argparse.SUPPRESS)
    p.add_argument('--log', type=Path, help='wineopenxr.log for a non-default Steam library')
    p.add_argument('--launch', action='store_true',
                   help='start the game through Steam (its launch options must already name the folder)')
    p.add_argument('--no-foveation', action='store_true',
                   help='render without foveation maps this run (KosmicKrisp reads <dir>/nomap at launch)')
    p.add_argument('--exclude-format', type=int, action='append', default=[], metavar='VKFORMAT',
                   help='leave images of this VkFormat number unfoveated (repeatable; e.g. 76 for R16_SFLOAT)')
    p.add_argument('--watch-resource', action='append', default=[], metavar='HEXID',
                   help='name, trace and dump the image behind this sampled view id (repeatable)')
    p.add_argument('--lod-bias', type=float, default=0.0, metavar='BIAS',
                   help='add this LOD bias to every texture read (diagnostic; e.g. -2)')
    p.add_argument('--lod0', action='store_true',
                   help='make foveatable textures sample their first mip level (diagnostic)')
    a = p.parse_args()

    rec = a.dir.expanduser()
    if rec.exists() and any(rec.iterdir()):
        old = rec.with_name(f'{rec.name}-{datetime.now():%Y%m%d-%H%M%S}')
        shutil.move(str(rec), str(old))
        print(f'Previous recording moved to {old}')
    rec.mkdir(parents=True, exist_ok=True)
    if a.no_foveation:
        (rec / 'nomap').touch()
        print('Foveation maps off for this run.')
    if a.lod_bias:
        (rec / 'lodbias').write_text(f'{a.lod_bias}\n')
        print(f'LOD bias {a.lod_bias} on every texture this run.')
    if a.lod0:
        (rec / 'lod0').touch()
        print('Foveated textures sample their first level this run.')
    if a.watch_resource:
        (rec / 'watch-resources').write_text(' '.join(a.watch_resource) + '\n')
        print(f'Watching view ids: {a.watch_resource}')
    if a.exclude_format:
        (rec / 'nofoveate-formats').write_text(' '.join(map(str, a.exclude_format)) + '\n')
        print(f'Formats left unfoveated this run: {a.exclude_format}')
    log = a.log or STEAM / 'compatdata' / a.appid / 'wineopenxr.log'
    offset = len(log.read_text(errors='replace')) if log.is_file() else 0

    if a.ready_file:
        a.ready_file.touch()

    if a.launch:
        subprocess.run(['open', f'steam://rungameid/{a.appid}'], check=False)
        print(f'Launching app {a.appid} through Steam; its launch options need')
    else:
        print('Add this to the game\'s launch options (before %command%), then launch it:')
    print(f'\n    NOTPROTON_ENV_XRT_SESSION_RECORD_DIR={rec}\n')
    print('Press Enter to mark a moment (or hold both thumbsticks 0.8 s). q then Enter to finish.')
    requested = []
    for line in sys.stdin:
        if line.strip().lower() == 'q':
            break
        (rec / 'mark-request').touch()
        requested.append(time.time())
        print(f'mark {len(requested)} requested', flush=True)

    time.sleep(1.5)  # let the last mark's frame and shader window land
    path, frames, logged = report(rec, log, offset, requested)
    print(f'{frames} frame(s), {logged} mark(s) with shaders. Report: {path}')


if __name__ == '__main__':
    main()
