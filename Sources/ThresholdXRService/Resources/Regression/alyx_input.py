"""Exercise native xrizer with recorded Alyx head motion, without launching Steam."""
import math
from pathlib import Path
import re
import subprocess
import suite


def client_vulkan_loader(manifest, selected):
    """The Vulkan loader beside the Monado client, which that client links, or else the selected one.

    Vulkan handles can't pass between two copies of the loader, so the probe and xrizer must share the client's.
    Game launches choose it the same way.
    """
    library = (manifest.parent/suite.read(manifest)['runtime']['library_path']).resolve()
    beside = library.parent/'libvulkan.1.dylib'
    return beside if beside.is_file() else selected


def prepare(args, tmp, env, report, components):
    run = args.replay.resolve().parent.parent
    prior = suite.read(run/'run.json')
    if prior['profile'] != 'alyx' or args.replay.resolve() != run/'session/session.jsonl':
        raise ValueError('Expected an Alyx run directory with session/session.jsonl and run.json.')
    root = Path.home()/'Code/xrizer/tools/macos'
    src = root/'vulkan_submit_probe.cpp'
    code = src.read_text()
    if code.count('if (frame % 90 == 0)') != 1 or code.count('for (int frame = 0; frame < frames; frame++) {') != 1:
        raise ValueError('Review the changed xrizer probe before replaying.')
    # The original probe owns all OpenVR and Vulkan calls. Instrument this temporary copy only.
    code = '#include <fcntl.h>\n#include <unistd.h>\n' + code.replace(
        'for (int frame = 0; frame < frames; frame++) {', '''
        int cursor = open(getenv("REMOTE_REPLAY_CURSOR"), O_WRONLY);
        if (cursor < 0) return 2;
        for (int frame = 0; frame < frames; frame++) {
            int index = frame < 30 ? 0 : frame - 30;
            if (pwrite(cursor, &index, 4, 0) != 4) return 2;
        ''').replace('if (frame % 90 == 0)', 'if (frame >= 30)')
    source = tmp/'probe.cpp'
    source.write_text(code)
    exe = tmp/'native-openvr'
    loader = client_vulkan_loader(Path(env['XR_RUNTIME_JSON']), Path(components['vulkan_loader']))
    with (args.output/'compile.log').open('wb') as log:
        subprocess.run(['clang++','-std=c++17','-O2','-I/opt/homebrew/include','-I',root,source,loader,
                        '-Wl,-rpath,'+str(loader.parent),'-o',exe],stdout=log,stderr=log,check=True,timeout=60)
    env.update(HOME=str(tmp), XDG_CONFIG_HOME=str(tmp/'config'), XDG_CACHE_HOME=str(tmp/'cache'),
               XRIZER_OPENXR_LOADER=components['openxr_loader'], XRIZER_VULKAN_LIBRARY=str(loader),
               XRIZER_STATE_HOME=str(tmp), RUST_LOG='xrizer=info')
    report.update(workload='Native OpenVR Vulkan submissions using Alyx input only', gameLaunched=False,
                  referenceManifest=suite.sha(run/'run.json'), probeSHA256=suite.sha(source),
                  xrizerSHA256=suite.sha(Path(components['xrizer'])), loaderSHA256=suite.sha(loader))
    return [exe,components['xrizer'],str(report['replay']['count']+30)]


def verify(log, expected, report):
    count = len(expected)
    if f'done: {count+30} frames, 0 errors' not in log:
        raise ValueError('Incomplete native OpenVR submissions')
    rows = re.findall(r'frame (\d+): HMD valid at \(([^)]+)\)',log)
    if [int(i) for i,_ in rows] != list(range(30,count+30)):
        raise ValueError('Missing tracked HMD samples')
    observed = [list(map(float,raw.split(','))) for _,raw in rows]
    errors = [math.dist(pos,row['head'][4:]) for pos,row in zip(observed,expected)]
    report.update(submittedFrames=count+30, warmup=30)
    report['replay'].update(playedSamples=count, maxHeadErrorMetres=max(errors))
    if not all(math.isfinite(e) and e < .002 for e in errors):
        raise ValueError('OpenVR head positions differ by more than 2 mm')
