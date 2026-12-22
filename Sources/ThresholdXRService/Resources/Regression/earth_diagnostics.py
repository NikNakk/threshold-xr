"""Evidence from the private service and the game-side KK driver."""
from collections import Counter
import csv
import json
import time
from statistics import median


def pacing(folder):
    # Service IDs and xrizer eye indices are different clocks. Inspect a
    # comparable steady window without assuming an exact frame mapping.
    def rows(name):
        paths = list(folder.glob('monado_psvr2_*_' + name + '.csv'))
        if len(paths) != 1:
            raise ValueError('Expected one service trace for ' + name)
        # launchctl bootout returns before the service finishes flushing CSVs.
        # Require a later client frame so the last reuse of 440 is present.
        deadline = time.monotonic() + 5
        while True:
            window = []
            with paths[0].open() as f:
                for row in csv.DictReader(f):
                    if None in row.values():
                        continue
                    frame = int(row['client_frame_id'])
                    if frame > 440:
                        return window
                    if frame >= 241:
                        window.append(row)
            if time.monotonic() >= deadline:
                raise ValueError('Incomplete service timing trace for ' + name)
            time.sleep(.05)

    events = [r for r in rows('app_pacing') if r['event'] == 'predict']
    if len({r['session_id'] for r in events}) != 1 or [int(r['client_frame_id']) for r in events] != list(range(241,441)):
        raise ValueError('Incomplete or ambiguous Monado app pacing window')
    mapping = rows('client_frame_map')
    if not mapping or len({r['client_slot'] for r in mapping}) != 1:
        raise ValueError('Missing or ambiguous frame mapping')
    periods = Counter(r['predicted_period_ns'] for r in events)
    waits = [int(r['wake_ns']) - int(r['event_ns']) for r in events]
    return dict(firstClientFrame=241, lastClientFrame=440, predictedPeriodNs=dict(periods),
                medianScheduledWaitMs=median(waits)/1e6, immediate=sum(w == 0 for w in waits),
                systemFrames=len(mapping), distinctClientFrames=len({r['client_frame_id'] for r in mapping}),
                repeated=sum(r['reused']=='1' for r in mapping))


def samples(folder, eye_size):
    width, height = map(int, eye_size.split('x'))
    counts = Counter()
    with (folder/'kk.jsonl').open() as f:
        for line in f:
            # Wine can exit during the last interval write.
            if not line.endswith('\n'):
                continue
            data = json.loads(line)
            for att in data.get('render_passes', {}).get('attachments', []):
                if att['aspect']=='color' and att['target_extent']==[2*width,height]:
                    counts[str(att['samples'])] += att['count']
    if not counts:
        raise ValueError('No full-size stereo color attachments in KK profile')
    return dict(counts)
