"""Compile a v2 Monado recording into frame-indexed remote-driver samples.

Index controller conventions follow alyx-native/kk-tests/session-replay.py. They have no equivalent of a
right stick click, so it presses the trackpad. Simulated Sense controllers keep it.
The local-only extension preserves independent grip and aim poses.
"""
import bisect
import hashlib
import json
import math
import struct


def vector(values, count):
    if not isinstance(values, list) or len(values) != count or not all(math.isfinite(v) for v in values):
        raise ValueError('Expected a finite vector of length ' + str(count))
    return values


def pose(sample):
    if sample.get('v', 1) != 1:
        raise ValueError('Tracking lost inside recording clip')
    q = vector(sample['q'], 4)
    if abs(sum(x*x for x in q)-1) > .001:
        raise ValueError('Invalid orientation')
    return q + vector(sample['p'], 3)


def interpolate(a, b, w):
    a, b = pose(a), pose(b)
    sign = -1 if sum(x*y for x,y in zip(a[:4],b[:4])) < 0 else 1
    q = [(1-w)*x + sign*w*y for x,y in zip(a[:4],b[:4])]
    norm = math.sqrt(sum(x*x for x in q))
    return [x/norm for x in q] + [(1-w)*x+w*y for x,y in zip(a[4:],b[4:])]


def controller(state, grip, left, sense=False):
    def get(key):
        return state.get('XRT_INPUT_PSSENSE_' + key, 0)
    trigger = get('TRIGGER_VALUE')
    squeeze = float(bool(get('SQUEEZE_CLICK')))
    stick = vector(state.get('XRT_INPUT_PSSENSE_THUMBSTICK', [0,0]), 2)
    if not 0 <= trigger <= 1 or max(map(abs, stick)) > 1.001:
        raise ValueError('Controller value outside its range')
    a, b = ('SQUARE', 'TRIANGLE') if left else ('CROSS', 'CIRCLE')
    system = get('PS_CLICK')
    click = get('THUMBSTICK_CLICK')
    pad = bool(click and not left and not sense)
    buttons = [False, True, system, system, get(a+'_CLICK'), get(a+'_TOUCH'),
               get(b+'_CLICK'), get(b+'_TOUCH'), get('TRIGGER_CLICK'), get('TRIGGER_TOUCH'),
               bool(click and not pad), get('THUMBSTICK_TOUCH'), pad, False, False, False]
    data = struct.pack('<7f', *grip) + bytes(24)
    data += struct.pack('<5f3f2f3f16?', 0,squeeze,squeeze,trigger,0, trigger,squeeze,squeeze,
                        *stick, float(pad),0,0, *buttons)
    return data, [trigger,squeeze,*stick,int(bool(get(a+'_CLICK'))),int(bool(get(b+'_CLICK')))]


def compile_clip(path, start=None, mark=None, seconds=2, height_offset=0, sense=False):
    if not math.isfinite(seconds) or not .01 <= seconds <= 120:
        raise ValueError('Clip duration must be between 0.01 and 120 seconds')
    rows, times, marks = [], [], {}
    with path.open() as stream:
        header = json.loads(stream.readline())
        if (header.get('format'),header.get('version'),header.get('pose_space')) != ('monado-session-record',2,'root'):
            raise ValueError('Expected a version 2 Monado root-space session')
        for line in stream:
            row = json.loads(line)
            t = row['t']
            if not math.isfinite(t) or (times and t <= times[-1]):
                raise ValueError('Timestamps must be finite and strictly increasing')
            times.append(t)
            rows.append(row)
            if 'mark' in row:
                marks[row['mark']] = t
    if not rows:
        raise ValueError('Empty recording')
    if mark is not None:
        if mark not in marks:
            raise ValueError(f'Mark {mark} not found')
        start = marks[mark]
    if start is None:
        start = times[0]
    end = start + seconds
    if not times[0] <= start < end <= times[-1]:
        raise ValueError('Clip outside recording')
    # Regular pose samples plus every control change, independent of launch time.
    ticks = {start + (end-start)*i/119 for i in range(120)}
    ticks.remove(max(ticks))
    ticks.add(end)
    ticks.update(t for t,r in zip(times,rows) if start < t < end and
                 any(r.get(h,{}).get('in') for h in ('left','right')))
    ticks.update(t for t in marks.values() if start <= t <= end)
    states = {'left':{}, 'right':{}}
    previous = -1
    blob, expected = bytearray(), []
    for t in sorted(ticks):
        i = bisect.bisect_right(times,t)-1
        a,b = rows[i],rows[min(i+1,len(rows)-1)]
        w = (t-times[i])/(b['t']-times[i]) if t != times[i] else 0
        if not w:
            b = a
        for row in rows[previous+1:i+1]:
            for h in states:
                states[h].update(row.get(h,{}).get('in',{}))
        previous = i
        head = interpolate(a['head'],b['head'],w)
        head[5] += height_offset
        frame = bytearray(b'mndrmt3\0')
        if len(a['views']) != 2:
            raise ValueError('Stereo view pair required')
        for j in range(2):
            view = a['views'][j]
            frame += struct.pack('<4f7f4x', *vector(view['fov'],4), *pose(view))
        frame += struct.pack('<7f?3x', *head, True)
        aim = bytearray()
        record = dict(t=t, head=head, views=a['views'])
        for h in states:
            def sample(kind):
                key = 'XRT_INPUT_PSSENSE_' + kind + '_POSE'
                return interpolate(a[h]['poses'][key], b[h]['poses'][key], w)
            grip, ray = sample('GRIP'), sample('AIM')
            grip[5] += height_offset
            ray[5] += height_offset
            device, inputs = controller(states[h], grip, h == 'left', sense)
            frame += device
            aim += struct.pack('<7f', *ray)
            record[h] = dict(grip=grip, aim=ray, inputs=inputs)
        if len(frame) != 376:
            raise ValueError('Unexpected remote ABI')
        blob += frame + aim
        expected.append(record)
    return blob, expected, marks


def verify(text, expected):
    lines = [line for line in text.splitlines() if line.startswith('replay=')]
    if len(lines) != len(expected):
        raise ValueError(f'Expected {len(expected)} observations, got {len(lines)}')
    worst = 0
    for i,(line,row) in enumerate(zip(lines,expected)):
        fields = [float(v) for v in line[7:].split()]
        target = [i,*row['head']]
        for h in ('left','right'):
            for key in ('grip','aim','inputs'):
                target.extend(row[h][key])
        for view in row['views']:
            target.extend(pose(view) + view['fov'])
        if len(fields) != len(target) or not all(math.isfinite(v) for v in fields):
            raise ValueError(f'Invalid observation at frame {i}')
        for offset in (1,8,15,28,35,48,59):
            if sum(fields[j]*target[j] for j in range(offset,offset+4)) < 0:
                fields[offset:offset+4] = [-x for x in fields[offset:offset+4]]
        for j,(actual,want) in enumerate(zip(fields,target)):
            worst = max(worst,abs(actual-want))
            if worst > .0002:
                raise ValueError(f'Replay mismatch at frame {i}, t={row["t"]:.6f}, field {j}: {actual} vs {want}')
    return dict(observations=len(lines), maxAbsError=worst,
                observedSHA256=hashlib.sha256('\n'.join(lines).encode()).hexdigest())
