"""Open Brush launcher and shared stereo game capture and comparison."""
import html
import operator
import re
from pathlib import Path
import statistics
import subprocess
import time

import suite


NAMES = [f'{i}-{eye}.ppm' for i in range(3) for eye in ('left','right')]


def ppm(path):
    with path.open('rb') as stream:
        if stream.readline() != b'P6\n':
            raise ValueError('Missing P6 header')
        width,height = map(int, stream.readline().split())
        if stream.readline() != b'255\n' or min(width,height) < 8:
            raise ValueError('Invalid image dimensions or colour depth')
        data = stream.read()
    if len(data) != 3*width*height:
        raise ValueError('Incomplete capture')
    return width,height,data


def execute(args, tmp, env, report, expected):
    dest = args.output
    exe = args.app / 'Contents/MacOS/Open Brush'
    home = tmp / 'player'
    (home/'Documents').mkdir(parents=True)
    (home/'Library').mkdir()
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), XDG_CONFIG_HOME=str(home/'.config'),
               XDG_CACHE_HOME=str(home/'.cache'), TMPDIR=str(tmp) + '/')
    # The Unity argument parser treats dotted arguments as configuration overrides.
    command = [exe, '-logFile', '-', '-screen-fullscreen', '0', '-screen-width', '800',
               '-screen-height', '450', '-force-metal', '-noaudio', '--Flags.SkipIntro', 'true']
    report['application'] = str(args.app)
    report['appFiles'] = {f:suite.sha(args.app/'Contents'/f) for f in (
        'Plugins/UnityOpenXR.dylib','Plugins/openxr_loader.dylib','Resources/Data/Managed/Assembly-CSharp.dll')}
    capture(args,env,report,expected,command,home)


def session_failed(path):
    with path.open('rb') as stream:
        stream.seek(max(0, stream.seek(0, 2) - 16384))
        return b'Creating OpenXR data failed:' in stream.read()


def capture(args, env, report, expected, command, home, ready=None):
    dest = args.output
    report['warmup'] = args.warmup
    report['checkpoints'] = [expected[i]['t'] for i in (0, len(expected)//2, -1)]
    report['stage'] = args.api
    start = time.monotonic()
    with (dest/'player.log').open('wb') as log:
        process = subprocess.Popen(command, cwd=home, env=env, stdout=log, stderr=subprocess.STDOUT)
        try:
            while time.monotonic() - start < (210 if ready else 100) + (args.warmup+len(expected))/15:
                if ready and 'sceneReadySeconds' not in report and ready():
                    report['sceneReadySeconds'] = time.monotonic() - start
                    Path(env['REMOTE_REPLAY_READY']).touch(exist_ok=False)
                if process.poll() is not None:
                    raise ValueError(f'Game exited with {process.returncode}. See player.log.')
                if ready and session_failed(dest/'player.log'):
                    raise ValueError('xrizer session creation failed. See player.log and wineopenxr.log.')
                if (dest/NAMES[-1]).exists():
                    try:
                        ppm(dest/NAMES[-1])
                        break
                    except ValueError:
                        pass  # compositor is still writing the last eye
                time.sleep(.1)
            else:
                if ready and 'sceneReadySeconds' not in report:
                    raise ValueError('Timed out waiting for the gameplay scene. See the game log.')
                raise ValueError('Game did not reach all three checkpoints. See player.log and service.err.')
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    report['elapsedSeconds'] = time.monotonic() - start
    service = (dest/'service.err').read_text(errors='replace')
    checkpoints = [list(map(int, row)) for row in re.findall(
        r'Replay checkpoint=(\d+) sample=(\d+) submissions=(\d+)', service)]
    if [row[:2] for row in checkpoints] != [[0,0],[1,len(expected)//2],[2,len(expected)-1]]:
        raise ValueError('Unexpected replay checkpoint sequence.')
    if ready and ('Replay scene ready' not in service or checkpoints[0][2] != args.warmup + 1):
        raise ValueError('Scene did not precede warm-up.')
    report['submittedFrames'] = checkpoints[-1][2]
    report['replay']['checkpointSubmissions'] = [row[2] for row in checkpoints]
    report['replay']['playedSamples'] = len(expected)
    report['captures'] = {}
    for name in NAMES:
        path = dest/name
        w,h,data = ppm(path)
        if max(data)-min(data) < 4:
            raise ValueError(f'Blank capture at {name}')
        report['captures'][name] = suite.sha(path)
        subprocess.run(['/usr/bin/sips','-s','format','png',path,'--out',path.with_suffix('.png')],
                       check=True, stdout=subprocess.DEVNULL)
    if any(report['captures'][f'{i}-left.ppm'] == report['captures'][f'{i}-right.ppm'] for i in range(3)):
        raise ValueError('Identical left/right images. Check stereo rendering.')
    player = (dest/'player.log').read_text(errors='replace')
    report['diagnostics'] = sorted(set(line[:200] for line in player.splitlines()
        if 'Exception:' in line or line.startswith('ERROR: Shader')))
    if args.api == 'openbrush' and 'app=Standard' not in player:
        raise ValueError('Open Brush did not confirm standard drawing mode. See player.log.')


def ssim(first, second):
    """Mean RGB structural similarity over non-overlapping 8x8 tiles, including edges."""
    w,h,a = first
    if (w,h) != second[:2]:
        raise ValueError('Mismatched dimensions')
    b = second[2]
    if a == b:
        return 1.0
    values = []
    for y in range(0,h,8):
        for x in range(0,w,8):
            starts = [3*(r*w+x) for r in range(y,min(h,y+8))]
            length = 3*min(8,w-x)
            left = b''.join(a[i:i+length] for i in starts)
            right = b''.join(b[i:i+length] for i in starts)
            if left == right:
                values.extend([1.0]*3)
                continue
            for c in range(3):
                u,v = left[c::3],right[c::3]
                n = len(u)
                m,k = sum(u)/n,sum(v)/n
                cov = sum(map(operator.mul,u,v))/n - m*k
                var = (sum(map(operator.mul,u,u))+sum(map(operator.mul,v,v)))/n - m*m - k*k
                values.append((2*m*k+6.5025)*(2*cov+58.5225)/((m*m+k*k+6.5025)*(var+58.5225)))
    return statistics.mean(values)


def threshold(value):
    limit = float(value)
    if not -1 <= limit <= 1:
        raise ValueError('Expected an SSIM threshold between -1 and 1')
    return limit


def compare(before, after, minimum=None):
    if before.resolve() == after.resolve():
        raise ValueError('Choose two different runs')
    baseline, candidate = (suite.read(d/'report.json') for d in (before,after))
    for r in (baseline,candidate):
        if r.get('api') not in ('openbrush','hl2vr','talos','earth') or r['api'] != baseline['api'] or r.get('stage') != 'complete' or r.get('failure'):
            raise ValueError('Two complete runs of the same game required')
    if baseline.get('controllers','index') != candidate.get('controllers','index'):
        raise ValueError('The runs simulated different controllers')
    if (baseline['replay']['framesSHA256'] != candidate['replay']['framesSHA256'] or
        any(baseline[k] != candidate[k] for k in ('warmup','hardwareModel','operatingSystem','checkpoints','appFiles','probeSHA256'))):
        raise ValueError('Recording, app, hardware or settings differ')
    scores = {}
    game = {'earth':'Google Earth VR','hl2vr':'Half-Life 2 VR', 'talos':'The Talos Principle VR', 'openbrush':'Open Brush'}[baseline['api']]
    page = ['''<!doctype html><meta charset="utf-8"><title>Game · Stereo replay</title>
    <style>body{max-width:1080px;margin:3% auto;background:#14181f;color:#eff4ff;font:16px system-ui}
    h1{font-size:32px}a{color:#98d8f6}section{display:grid;grid-template-columns:1fr 1fr;gap:15px}
    img{width:100%;margin-top:8px}h2{margin-top:2em;font-size:19px}</style>
    <p>THRESHOLD XR &nbsp; / &nbsp; GAME</p><h1>Stereo replay comparison</h1>
    <p>Each pair shows the same eye and checkpoint. RGB SSIM measures image similarity across 8×8 tiles.
    A score of 1 indicates identical pixels. Inspect changes before assigning a regression.</p>''']
    page[0] = page[0].replace('GAME</p>',game+'</p>')
    for name in NAMES:
        paths = [d/name for d in (before,after)]
        for r,p in zip((baseline,candidate),paths):
            if suite.sha(p) != r['captures'][name]:
                raise ValueError('Capture changed since recording')
        score = scores[name] = ssim(*map(ppm,paths))
        print(name, f'{score:.6f}')
        index, eye = Path(name).stem.split('-')
        t = baseline['checkpoints'][int(index)]
        page.append(f'<h2>{t:.4f} s · {eye.title()} eye · SSIM {score:.6f}</h2><section>')
        for p in paths:
            uri = p.with_suffix('.png').absolute().as_uri()
            page.append(f'<div>{html.escape(p.parent.name)}<br><a href="{uri}"><img src="{uri}"></a></div>')
        page.append('</section>')
    page.append('<h2>Player diagnostics</h2>')
    for d,r in zip((before,after),(baseline,candidate)):
        page.append(f'<a href="{(d/"report.json").absolute().as_uri()}">{html.escape(d.name)}</a>')
        for message in r['diagnostics']:
            page.append('<p>'+html.escape(message)+'</p>')
    prefix = 'against-' + suite.name(before.name)
    result = dict(scores=scores, baseline=str(before.absolute()), candidate=str(after.absolute()),
                  minimum=min(scores.values()), threshold=minimum)
    if minimum is not None:
        below = [name for name,score in scores.items() if score < minimum]
        result.update(belowThreshold=below, passed=not below)
        status = 'Review ' + ', '.join(below) if below else 'All six views meet the threshold'
        summary = f'Minimum SSIM {result["minimum"]:.6f} · Threshold {minimum:g} · {status}'
        print(summary)
        page.insert(1, '<p>' + summary + '</p>')
    suite.write(after/(prefix+'.json'), result)
    output = after/(prefix+'.html')
    output.write_text('\n'.join(page))
    print(output)
    return result
