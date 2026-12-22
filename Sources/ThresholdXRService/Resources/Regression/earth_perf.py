"""Summarise xrizer eye submission timings without measuring screenshot writes."""
import math
import re
from statistics import median


def distribution(us):
    values = sorted(us)
    return dict(mean=sum(values)/len(values)/1000, p50=median(values)/1000,
                p95=values[math.ceil(.95*len(values))-1]/1000,
                p99=values[math.ceil(.99*len(values))-1]/1000)


def summarise(log, warmup, gpu):
    # Work in stereo pairs after focus, before the first replay capture.
    # Skip startup and leave 40 frames for any delay in detecting focus.
    if warmup < 480:
        raise ValueError('Earth timings require at least 480 warm-up frames')
    _, focused, text = log.partition('OpenXR session state changed: FOCUSED')
    rows = [tuple(map(int, row)) for row in re.findall(
        r'GL_TIMING (\d+) (\d+) (\d+) (\d+) (\d+)', text)]
    if not focused or len(rows) < 880:
        raise ValueError('Missing focused xrizer eye timings')
    rows = rows[:880]
    if any(eye != i % 2 or (i and stamp <= rows[i-1][2]) or wait > total
           for i, (eye, _, stamp, total, wait) in enumerate(rows)):
        raise ValueError('Expected alternating left and right eye timings in order')
    left, right = rows[480::2], rows[481::2]
    intervals = [b[2]-a[2] for a,b in zip(rows[479::2],right)]
    out = dict(startPair=241, endPair=440, intervals=len(intervals),
               fps=len(intervals)*1e6/sum(intervals), frameMs=distribution(intervals),
               overBudget={str(hz):sum(dt*hz > 1000000 for dt in intervals) for hz in (60,90,120)},
               over25ms=sum(dt > 25000 for dt in intervals),
               sameTexturePairs=sum(a[1]==b[1] for a,b in zip(left,right)))
    for key, eye in [('left',left), ('right',right)]:
        out[key] = dict(copyMs=distribution([r[3] for r in eye]),
                        glFinishMs=distribution([r[4] for r in eye]) if gpu else None)
    return out
