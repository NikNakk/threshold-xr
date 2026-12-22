"""Measure the two moving sections away from checkpoint readbacks."""
import csv
import math
import re
import statistics
import time


def _rows(folder, name, key, threshold):
    paths = list(folder.glob('monado_psvr2_*_' + name + '.csv'))
    if len(paths) != 1:
        raise ValueError('Expected one service trace for ' + name)
    deadline = time.monotonic() + 5
    while True:
        with paths[0].open() as stream:
            rows = [row for row in csv.DictReader(stream) if None not in row.values()]
        if any(int(r[key]) >= threshold for r in reversed(rows)):
            return rows
        if time.monotonic() >= deadline:
            raise ValueError('Incomplete service trace for ' + name)
        time.sleep(.05)


def measure(folder):
    log = (folder/'service.err').read_text(errors='replace')
    marks = list(map(int, re.findall(r'Replay stereo frame=(\d+)', log)))
    if len(marks) != 3:
        raise ValueError('Expected three stereo capture markers')
    mapping = _rows(folder, 'client_frame_map', 'system_frame_id', marks[-1])
    if len({row['client_slot'] for row in mapping}) != 1:
        raise ValueError('Expected one client slot')
    by_system = {int(row['system_frame_id']):int(row['client_frame_id']) for row in mapping}
    anchors = [by_system[m] for m in marks]
    if min(b-a for a,b in zip(anchors, anchors[1:])) < 80:
        raise ValueError('Motion timing needs at least 80 client frames per section')
    events = _rows(folder, 'app_pacing', 'client_frame_id', anchors[-1]-5)
    sessions = {row['session_id'] for row in events if int(row['client_frame_id']) >= anchors[0]}
    if len(sessions) != 1:
        raise ValueError('Ambiguous app pacing session')
    predictions = {int(row['client_frame_id']):row for row in events
                   if row['session_id'] in sessions and row['event']=='predict'}
    ids = [a+i for a in anchors[:2] for i in range(11,71)]
    dt = [(int(predictions[i]['event_ns'])-int(predictions[i-1]['event_ns']))/1e6 for i in ids]
    if min(dt) <= 0:
        raise ValueError('Non-monotonic app predictions')
    waits = [(int(predictions[i]['wake_ns'])-int(predictions[i]['event_ns']))/1e6 for i in ids]
    mapped = [r for r in mapping if int(r['client_frame_id']) in ids]
    first = [r for r in mapped if r['reused']=='0']
    wake_to_display = [(int(r['system_display_time_ns']) -
                        int(predictions[int(r['client_frame_id'])]['wake_ns']))/1e6 for r in first]
    system = {int(r['system_frame_id']) for r in mapped}
    def trace(name, field, filters=None):
        rows = _rows(folder, name, 'frame_id', max(system))
        return {int(r['frame_id']):int(r[field]) for r in rows
                if int(r['frame_id']) in system and (not filters or filters(r))}
    gpu = trace('compositor_gpu','gpu_duration_ns')
    submit = trace('renderer_stage','begin_ns',lambda r:r['stage']=='queue_submit')
    target = trace('frame_pipeline','desired_present_ns',lambda r:r['event']=='predict_result')
    # GPU feedback is read after a fence on a later frame. The duration plus
    # earliest submission time gives a best case, not an actual display time.
    joined = gpu.keys() & submit.keys() & target.keys()
    if not joined or not wake_to_display:
        raise ValueError('Missing compositor evidence for the motion window')
    slack = sorted((target[i]-submit[i]-gpu[i])/1e6 for i in joined)
    return dict(compositorFrames=len(joined),
                gpuP95Ms=sorted(gpu[i] for i in joined)[math.ceil(.95*len(joined))-1]/1e6,
                optimisticSlackP05Ms=slack[math.ceil(.05*len(slack))-1],
                optimisticSlackBelowZero=sum(x<0 for x in slack),
                wakeToPredictedDisplayMedianMs=statistics.median(wake_to_display),
                checkpointFrames=anchors, frames=len(ids), fps=1000/statistics.mean(dt),
                p95Ms=sorted(dt)[math.ceil(.95*len(dt))-1], medianWaitMs=statistics.median(waits),
                immediate=sum(w==0 for w in waits), systemFrames=len(mapped),
                distinctClientFrames=len({r['client_frame_id'] for r in mapped}),
                reused=sum(r['reused']=='1' for r in mapped))
