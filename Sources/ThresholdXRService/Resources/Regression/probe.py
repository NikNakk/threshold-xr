"""Run the shared OpenXR workload against an independent simulator endpoint."""
import argparse
import hashlib
import platform
from datetime import datetime, timezone
import math
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import suite
import replay
import winegame

SOURCE = Path(__file__).resolve().parent.parent / 'OpenXRSmoke.m'


def run(cmd, log, env=None, timeout=60):
    with log.open('ab') as out:
        subprocess.run(cmd, stdout=out, stderr=subprocess.STDOUT, env=env, check=True, timeout=timeout)


def build(api, dest, sdk, report):
    log = dest / 'build.log'
    report['source'] = {p.name: suite.sha(p) for p in [SOURCE, *SOURCE.parent.glob('Regression/*Smoke.h')]}
    fingerprint = api + ''.join(report['source'][k] for k in sorted(report['source']))
    if 'replay' in report:
        fingerprint += report['replay']['framesSHA256'] + report['controllers']
    report['probeSHA256'] = hashlib.sha256(fingerprint.encode()).hexdigest()
    if api == 'd3d11':
        exe = dest / 'smoke.exe'
        functions = set(re.findall(r'\b(xr[A-Z]\w+)\s*\(', SOURCE.read_text()))
        functions.discard('xrGetMetalGraphicsRequirementsKHR')
        exports = dest / 'openxr.def'
        exports.write_text('LIBRARY openxr_loader.dll\nEXPORTS\n' + '\n'.join(sorted(functions)) + '\n')
        lib = dest / 'openxr.a'
        run(['x86_64-w64-mingw32-dlltool', '-d', exports, '-l', lib], log)
        run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-DTXR_D3D11', '-idirafter', sdk/'include',
             '-x', 'c', SOURCE, '-x', 'none', lib, '-ld3d11', '-ldxgi', '-ldxguid', '-static', '-o', exe], log)
    else:
        exe = dest / 'smoke'
        loader = sdk/'lib/libopenxr_loader.dylib'
        report['loaderSHA256'] = suite.sha(loader)
        options = ['-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal']
        if api == 'vulkan':
            options = ['-x', 'c', '-DTXR_VULKAN', '-I/opt/homebrew/include', '-L/opt/homebrew/lib', '-lvulkan']
        if report.get('controllers') == 'sense':
            options.append('-DTXR_REPLAY_TOUCH')
        if 'replay' in report:
            options.extend(['-DTXR_REPLAY', '-DTXR_FRAME_COUNT=' + str(report['replay']['count'])])
        run(['xcrun', 'clang', '-O2', '-Wall', '-Wextra', '-I', sdk/'include', *options,
             SOURCE, '-x', 'none', loader, '-Wl,-rpath,' + str(loader.parent), '-o', exe], log)
    return exe


def windows(tmp, dest, env, runner, report, base):
    config = suite.PLUGIN.read_text().split('[NOTPROTON_THRESHOLD_XR]\n', 1)[1].split('\n[',1)[0]
    stage = Path(re.search('^stage = (.+)$', config, re.M)[1])
    if base:
        stage = base / 'stage'
    manifest = suite.read(stage.parent / 'threshold-notproton.json')['native_runtime_json']
    cx = tmp / 'CrossOver'
    log = dest / 'wine.log'
    run(['/bin/cp', '-cR', runner, cx], log)
    report['windows'] = {}
    for variant in ('bridge', 'dxmt'):
        for arch in ('x86_64-windows','x86_64-unix'):
            src = stage.parent / 'variants' / variant / arch
            target = cx / ('lib/dxmt' if variant == 'dxmt' else 'lib/wine') / arch
            if cx.resolve() not in target.resolve().parents or not src.is_dir():
                raise ValueError(f'Unexpected runner or missing variant {src}')
            for p in src.iterdir():
                if p.is_file():
                    output = target / p.name
                    output.unlink(missing_ok=True)
                    shutil.copy2(p, output)
                    report['windows'][p.name] = suite.sha(output)
    shutil.copy2(stage / 'openxr_loader.dll', dest)
    report['loaderSHA256'] = suite.sha(dest / 'openxr_loader.dll')
    prefix = tmp / 'prefix'
    wine = cx / 'lib/wine/x86_64-unix/wine'
    env.update(CX_GRAPHICS_BACKEND='dxmt', WINEPREFIX=str(prefix), CX_ROOT=str(cx), WINEDEBUG='-all,err+all',
               WINEDLLOVERRIDES='mscoree,mshtml=;d3d11,dxgi,winemetal,wineopenxr=b',
               MWXR_NATIVE_RUNTIME_JSON=manifest, MWXR_LOG_FILE=str(dest/'wineopenxr.log'))
    env.pop('XR_RUNTIME_JSON')
    xr = r'C:\windows\system32\wineopenxr64.json'
    run([wine, 'reg.exe', 'add', r'HKLM\Software\Khronos\OpenXR\1', '/v', 'ActiveRuntime',
         '/t', 'REG_SZ', '/d', xr, '/reg:64', '/f'], log, env, 100)
    system = prefix / 'drive_c/windows/system32'
    if tmp not in system.resolve().parents:
        raise ValueError('Expected a private Wine system directory.')
    shutil.copy2(stage / 'wineopenxr64.json', system)
    report['runnerSHA256'] = suite.sha(wine)
    env['WINEDEBUG'] = '-all,err+all,+loaddll'
    env['DXMT_LOG_LEVEL'] = 'info'
    return wine


TAG = re.compile(rb'v\d+\.\d+\.\d+-\d+-g[0-9a-f]+(?:-dirty)?')


def monado_tag(path):
    """The Monado build a service or client library reports. The two must match to connect."""
    found = TAG.search(path.read_bytes())
    return found[0].decode() if found else None


def client_library(manifest):
    return manifest.parent/suite.read(manifest)['runtime']['library_path']


def matching_client(service, installed, packages=None):
    """The installed client if it matches the service, or else one beside the service or a saved one that does."""
    packages = packages or suite.SUPPORT/'NotProton/ComponentVersions/packages/monado-arm64'
    wanted = monado_tag(service)
    if not wanted:
        raise ValueError(f'Cannot read the Monado build of {service}.')
    current = monado_tag(client_library(installed))
    if current == wanted:
        return installed, wanted
    beside = service.parent.parent/'share/openxr/1/openxr_monado.json'
    if beside.is_file() and monado_tag(client_library(beside)) == wanted:
        return beside, wanted
    for manifest in sorted(packages.glob('*/payload/share/openxr/1/openxr_monado.json')):
        library = client_library(manifest)
        if library.is_file() and monado_tag(library) == wanted:
            print(f'Using the saved Monado client {wanted}, which matches the replay service. '
                  f'The installed client is {current}.', file=sys.stderr)
            return manifest, wanted
    raise ValueError(f'The replay service is Monado {wanted}, but the installed client is {current} and no '
                     f'matching client is saved. Omit --replay-service to use the installed release.')


def replay_service(args, service, client):
    """The service, client and Monado build for a replay: the selected release's own unless overridden."""
    if args.replay_service:
        service = args.replay_service
    if not service.is_file():
        raise ValueError(f'No Monado service at {service}.')
    needed = ['REMOTE_REPLAY_FRAMES']
    if args.api in ('openbrush', *winegame.GAMES):
        needed.append('REMOTE_REPLAY_APP_DIR')
    if args.api in winegame.GAMES:
        needed.append('REMOTE_REPLAY_READY')
    if args.replay_foveation == 'sweep':
        needed.append('REMOTE_REPLAY_GAZE')
    if args.asw_motion:
        needed.append('XRT_COMPOSITOR_ASW_MOTION')
    content = service.read_bytes()
    missing = [name for name in needed if name.encode() not in content]
    if missing:
        raise ValueError(f'Monado {monado_tag(service)} at {service} is too old for this replay. It lacks '
                         f'{", ".join(missing)}. Select a newer release or use --replay-service.')
    return service, *matching_client(service, client)


def simulated_controllers(requested, service):
    """Sense controllers, which games see as they do a PS VR2's, unless the service only has Index ones."""
    if b'REMOTE_CONTROLLERS' in service.read_bytes():
        return requested or 'sense'
    if requested == 'sense':
        raise ValueError(f'Monado {monado_tag(service)} at {service} cannot simulate Sense controllers. '
                         f'Select a newer release, or use --controllers index.')
    if not requested:
        print('This Monado can only simulate Index controllers. A PS VR2 presents Touch bindings to games, '
              'so controls can differ from the headset.', file=sys.stderr)
    return 'index'


def samples(text, count=120):
    values = [int(v)/1e6 for v in re.findall(r'^submit_ns=(\d+)\s*$', text, re.M)]
    if len(values) != count or 'stage=complete' not in text:
        raise ValueError(f'Incomplete shutdown or frame count ({len(values)}/{count}). See probe.log.')
    return dict(submittedFrames=len(values), medianSubmitMilliseconds=statistics.median(values),
                p95SubmitMilliseconds=sorted(values)[math.ceil(len(values)*.95)-1])


def probe(args, tmp, report):
    dest = args.output
    selected = suite.read(suite.SUPPORT / 'selected-launch-stack.json')
    base = None
    if args.base:
        selected, base = suite.base_state()
    report['selection'] = 'base' if args.base else 'active'
    report['release'] = selected['id']
    components = selected['native']['components']
    service = Path(selected['artifacts']['monado/macos-arm64'])/'bin/monado-service'
    client = Path(components['monado_client_manifest'])
    playback = {}
    expected = []
    if args.replay:
        report['stage'] = 'preflight'
        service, client, report['replayMonadoBuild'] = replay_service(args, service, client)
        controllers = report['controllers'] = simulated_controllers(args.controllers, service)
        if args.baseline and controllers != args.baseline_controllers:
            raise ValueError(f'The baseline used {args.baseline_controllers} controllers. Record a new one, or use '
                             f'--controllers {args.baseline_controllers}.')
        if args.api in winegame.GAMES:
            report['runnerBuild'], runner = winegame.preflight(args)
        report['stage'] = 'recording'
        packet, expected, marks = replay.compile_clip(args.replay, args.start, args.mark, args.seconds, args.height_offset,
                                                      controllers == 'sense')
        report['replay'] = dict(recordingSHA256=suite.sha(args.replay), framesSHA256=hashlib.sha256(packet).hexdigest(),
                                count=len(expected), heightOffset=args.height_offset, start=expected[0]['t'], end=expected[-1]['t'], marks=marks)
        if args.baseline and report['replay']['framesSHA256'] != args.baseline_frames:
            raise ValueError('Clip or tracked poses differ from baseline.')
        (tmp/'frames').write_bytes(packet)
        (tmp/'cursor').write_bytes(bytes(4))
        suite.write(dest/'expected.json', expected)
        playback = dict(REMOTE_REPLAY_FRAMES=str(tmp/'frames'), REMOTE_REPLAY_CURSOR=str(tmp/'cursor'),
                        REMOTE_W_PIXELS='4000', REMOTE_H_PIXELS='2040', P_OVERRIDE_ACTIVE_CONFIG='remote',
                        SIMULATED_DESKTOP='0', SIMULATED_ENABLE='0', REMOTE_CONTROLLERS=controllers)
        report['stage'] = 'build'
    report.update(serviceSHA256=suite.sha(service), monadoBuild=selected['monado_build_tag'], icd=components['kk_icd'])
    if args.api in ('openbrush', *winegame.GAMES):
        playback.update(REMOTE_REPLAY_APP_DIR=str(dest), REMOTE_REPLAY_WARMUP=str(args.warmup))
        if args.api in winegame.GAMES:
            playback['REMOTE_REPLAY_READY'] = str(tmp/'scene-ready')
            exe = None
        else:
            exe = args.app / 'Contents/MacOS/Open Brush'
            report['probeSHA256'] = suite.sha(exe)
    else:
        exe = None if args.api == 'alyx-input' else build(args.api, dest, args.sdk_prefix, report)
    if args.replay_foveation == 'sweep':
        playback['REMOTE_REPLAY_GAZE'] = 'sweep'
    label = 'org.thresholdxr.probe.' + uuid.uuid4().hex
    domain = f'gui/{os.getuid()}'
    settings = dict(XDG_RUNTIME_DIR=str(tmp), XRT_MACOS_METAL_IPC_SERVICE_NAME=label+'.metal',
                    XRT_COMPOSITOR_FORCE_DEBUG_IMAGE='1', SIMULATED_ENABLE='1', SIMULATED_DESKTOP='1',
                    SIMULATED_DISPLAY_WIDTH='4000', SIMULATED_DISPLAY_HEIGHT='2040',
                    SIMULATED_ROTATE='0', XRT_NO_STDIN='1', P_OVERRIDE_ACTIVE_CONFIG='none',
                    VK_DRIVER_FILES=components['kk_icd'], XRT_MACOS_CLIENT_COMPOSITOR='0')
    if args.earth_eye:
        if args.earth_eye == '896x1007':
            playback.update(REMOTE_W_PIXELS='1792', REMOTE_H_PIXELS='1007', XRT_COMPOSITOR_SCALE_PERCENTAGE='100')
        else:
            playback['XRT_COMPOSITOR_SCALE_PERCENTAGE'] = str(int(args.earth_eye.split('x')[0]) // 20)
    settings.update(playback)
    env = {k: os.environ[k] for k in ('HOME','USER','PATH','TMPDIR','LANG') if k in os.environ}
    env.update(settings, XR_RUNTIME_JSON=str(client))
    if args.api in winegame.GAMES:
        game_command, game = winegame.prepare(args, tmp, env, report, runner)
        env['MWXR_NATIVE_RUNTIME_JSON_ARM64'] = str(client)
    if args.replay_comp_ms:
        settings['U_PACING_COMP_MIN_TIME_MS'] = str(args.replay_comp_ms)
        report['replayCompMinMs'] = args.replay_comp_ms
    if args.replay_hz:
        settings['XRT_COMPOSITOR_DEFAULT_FRAMERATE'] = str(args.replay_hz)
        report['replayHz'] = args.replay_hz
    if args.early_wait:
        settings['U_PACING_APP_IMMEDIATE_WAIT_FRAME_RETURN_BELOW_REFRESH'] = '1'
        report['earlyWaitBelowRefresh'] = True
    if args.app_period:
        settings['U_PACING_APP_USE_MIN_FRAME_PERIOD'] = '1' if args.app_period == 'minimum' else '0'
    report['appPeriod'] = args.app_period or 'default'
    if args.pacing_trace:
        settings.update(PSVR2_TIMING_TRACE='1', PSVR2_TIMING_TRACE_DIR=str(dest))
    if args.asw_motion:
        settings.update(XRT_COMPOSITOR_DEPTH_MESH='1', XRT_COMPOSITOR_ASW_MOTION='force',
                        U_PACING_APP_ASW_MODE='force')
        report['aswMotion'] = True
    agent = tmp / 'sim.plist'
    agent.write_bytes(plistlib.dumps(dict(Label=label, ProgramArguments=[str(service)], RunAtLoad=True,
        MachServices={label+'.metal': True}, EnvironmentVariables=settings,
        StandardOutPath=str(dest/'service.out'), StandardErrorPath=str(dest/'service.err'))))
    command = [exe]
    if args.api == 'alyx-input':
        import alyx_input
        command = alyx_input.prepare(args,tmp,env,report,components)
    if args.api == 'd3d11':
        report['stage'] = 'wine'
        command.insert(0, windows(tmp, dest, env, args.runner, report, base))
    report['manifest'] = env.get('MWXR_NATIVE_RUNTIME_JSON_ARM64' if args.api in winegame.GAMES else 'MWXR_NATIVE_RUNTIME_JSON', env.get('XR_RUNTIME_JSON'))
    manifest = Path(report['manifest'])
    runtime = suite.read(manifest)['runtime']['library_path']
    report['runtimeLibrarySHA256'] = suite.sha(manifest.parent / runtime)
    icd = Path(components['kk_icd'])
    report['driverSHA256'] = suite.sha(icd.parent / suite.read(icd)['ICD']['library_path'])
    report['stage'] = 'simulator'
    report['temporaryAgent'] = domain + '/' + label
    suite.write(dest/'report.json', report)
    run(['launchctl','bootstrap',domain,agent], dest/'launch.log')
    try:
        for _ in range(150):
            if (tmp/'monado_comp_ipc').is_socket():
                break
            time.sleep(.1)
        else:
            raise ValueError('No simulator socket. See service.err.')
        if args.api in ('openbrush', *winegame.GAMES):
            if args.api in winegame.GAMES:
                winegame.execute(args,tmp,env,report,expected,game_command,game)
                report['stage'] = 'complete'
                return
            import openbrush
            openbrush.execute(args, tmp, env, report, expected)
            report['stage'] = 'complete'
            return
        report['stage'] = 'runtime'
        if args.api == 'alyx-input':
            with (dest/'probe.log').open('wb') as stdout, (dest/'xrizer.log').open('wb') as stderr:
                subprocess.run(command, env=env, stdout=stdout, stderr=stderr, check=True,
                               timeout=90+len(expected)/20)
        else:
            run(command, dest/'probe.log', env, 90 + len(expected)/20)
        text = (dest/'probe.log').read_text(errors='replace')
        if args.api == 'alyx-input':
            alyx_input.verify(text,expected,report)
            report['stage'] = 'complete'
            return
        if args.api == 'd3d11':
            bridge = (dest/'wineopenxr.log').read_text(errors='replace')
            report['dxmtSwapchains'] = [line for line in bridge.splitlines() if 'swapchain=' in line and 'backend=dxmt api=D3D11' in line]
            if len(report['dxmtSwapchains']) < 2:
                raise ValueError('Could not verify both DXMT swapchains. See wineopenxr.log.')
        report.update(samples(text, len(expected) or 120))
        if expected:
            report['replay'].update(replay.verify(text, expected))
            suite.write(dest/'observations.json', [dict(t=row['t'], values=list(map(float,line[7:].split()[1:])))
                for row,line in zip(expected, (s for s in text.splitlines() if s.startswith('replay=')))])
        for line in text.splitlines():
            if line.startswith('runtime='):
                report['runtimeName'] = line[8:]
    finally:
        run(['launchctl','bootout',domain+'/'+label], dest/'launch.log')
    report['stage'] = 'complete'


def evaluate(args):
    report = run_once(args)
    if args.baseline and report['stage'] == 'complete' and not report.get('failure'):
        import openbrush
        try:
            report['comparison'] = openbrush.compare(args.baseline, args.output, args.min_ssim)
        except (OSError, ValueError, KeyError, TypeError) as error:
            report['comparisonError'] = str(error)
            print(f'Comparison unavailable. {error}', file=sys.stderr)
        suite.write(args.output/'report.json', report)
    return report


def main():
    import openbrush
    if sys.argv[1:2] in (['compare-openbrush'], ['compare-game']):
        parser = argparse.ArgumentParser(prog='threshold-xr-service dev probe ' + sys.argv[1])
        parser.add_argument('baseline', type=Path)
        parser.add_argument('candidate', type=Path)
        parser.add_argument('--min-ssim', type=openbrush.threshold)
        pair = parser.parse_args(sys.argv[2:])
        try:
            result = openbrush.compare(pair.baseline, pair.candidate, pair.min_ssim)
            return int(result.get('passed') is False)
        except (OSError, ValueError, KeyError) as error:
            parser.error(str(error))
    parser = argparse.ArgumentParser(prog='threshold-xr-service dev probe',
        epilog='Compare stereo runs with dev probe compare-game BASELINE CANDIDATE.')
    parser.add_argument('api', choices=['metal','vulkan','d3d11','openbrush','alyx-input',*winegame.GAMES])
    parser.add_argument('--output', type=lambda s: Path(s).absolute(), required=True)
    parser.add_argument('--base', action='store_true', help='Use the underlying release and base plugin without switching')
    parser.add_argument('--sdk-prefix', type=Path, default=Path('/usr/local'))
    parser.add_argument('--runner', type=Path, default=suite.PLUGIN.parents[1]/'runners/crossover-26.3.0.39832/CrossOver')
    parser.add_argument('--replay', type=Path, help='V2 PS Sense session.jsonl, except d3d11')
    parser.add_argument('--replay-service', type=lambda p: Path(p).absolute(),
                        help='Replay with this Monado service (default: the one in the selected release)')
    parser.add_argument('--controllers', choices=('sense','index'),
                        help='Simulated controllers (default: sense, or index if Monado is too old for it)')
    cut = parser.add_mutually_exclusive_group()
    cut.add_argument('--start', type=float)
    cut.add_argument('--mark', type=int)
    parser.add_argument('--height-offset', type=float, default=0, help='Translate all tracked poses vertically in metres')
    parser.add_argument('--seconds', type=float, default=2)
    parser.add_argument('--app', type=lambda p: Path(p).absolute(),
                        default=Path.home()/'Code/open-brush-macos-openxr-clean/Builds/OpenBrush.app')
    parser.add_argument('--warmup', type=int, default=300)
    parser.add_argument('--steamapps', type=Path, help='Steam library to use (default: the one the game is installed in)')
    parser.add_argument('--allow-steam-profile-writes', action='store_true',
                        help='Talos only. Steam can save progress and sync it to Cloud. Use a test account.')
    parser.add_argument('--early-wait', action='store_true', help='Return from wait_frame immediately below refresh in the private service')
    parser.add_argument('--earth-msaa', type=int, choices=(0,1,2,4), help='Request an Earth multisample count and record KK counters')
    parser.add_argument('--replay-comp-ms', type=int, choices=(3,4,5), help='Minimum debug compositor time budget in ms')
    parser.add_argument('--replay-hz', type=int, choices=(60,90,120), help='Private remote replay refresh in Hz')
    parser.add_argument('--app-period', choices=['minimum','adaptive'], help='Override the private Monado app pacing policy')
    parser.add_argument('--pacing-trace', action='store_true', help='Collect private service timing CSVs')
    parser.add_argument('--asw-motion', action='store_true', help='Enable depth-mesh + ASW motion + forced half-rate pacing in private service')
    parser.add_argument('--earth-eye', choices=['896x1007','1400x1428','2000x2040','2800x2856'])
    parser.add_argument('--earth-kk-profile', action='store_true', help='Record KK counters in a separate diagnostic run')
    parser.add_argument('--earth-fdm', action='store_true', help='Test fixed side-by-side MSAA foveation')
    parser.add_argument('--earth-timings', type=lambda p: Path(p).resolve(), help='Private instrumented xrizer root containing openvr/bin')
    parser.add_argument('--earth-zink', action='store_true',help='Request the Mesa OpenGL plugin with FEX for Earth')
    parser.add_argument('--talos-level', choices=winegame.TALOS_LEVELS, help='World to load and verify in Talos VR')
    parser.add_argument('--baseline', type=lambda p: Path(p).absolute(), help='Compare against a completed game replay')
    parser.add_argument('--min-ssim', type=openbrush.threshold, help='Flag any eye or checkpoint below this score')
    variation = parser.add_mutually_exclusive_group()
    variation.add_argument('--earth-icd', type=lambda p: Path(p).resolve(), help='Test a private arm64 KK ICD in Earth Zink only')
    variation.add_argument('--base-component', choices=('kk','xrizer','zink'), help='Use only this base Windows component')
    variation.add_argument('--isolate-on-failure', action='store_true',
                           help='Retry failed Wine gameplay with each base component separately')
    parser.add_argument('--replay-foveation', choices=('fixed','sweep'),
                        help='HL2 VR or Talos replay with fixed or synthetic sample-driven gaze')
    args = parser.parse_args()
    if args.replay_foveation and (args.api not in ('hl2vr','talos') or not args.replay):
        parser.error('--replay-foveation requires hl2vr or talos with --replay')
    if (args.replay_hz or args.replay_comp_ms) and not args.replay:
        parser.error('Replay timing options need a recording')
    if args.earth_msaa is not None:
        args.earth_kk_profile = True
    if (args.earth_eye or args.earth_timings) and args.api != 'earth':
        parser.error('Earth options require earth')
    if args.earth_timings and args.warmup < 480:
        parser.error('Earth timings require --warmup 480 or more')
    if (args.earth_kk_profile or args.earth_fdm) and not (args.earth_zink and args.earth_eye):
        parser.error('KK profiling and foveation require --earth-zink and --earth-eye')
    if args.earth_timings and (args.base_component or args.isolate_on_failure):
        parser.error('Run private timings separately from component isolation')
    if args.earth_icd and not args.earth_zink:
        parser.error('--earth-icd requires --earth-zink')
    if (args.base_component == 'zink' and not args.earth_zink) or (args.earth_zink and args.api != 'earth'):
        parser.error('Zink isolation requires earth --earth-zink.')
    if args.api == 'alyx-input' and not args.replay:
        parser.error('alyx-input requires --replay pointing to a native Alyx session')
    if args.api == 'talos' and not args.allow_steam_profile_writes:
        parser.error('Talos can change your Steam profile and sync progress to Steam Cloud even with a cloned '
                     'Wine prefix. Use a disposable Steam account and specify --allow-steam-profile-writes.')
    if args.allow_steam_profile_writes and args.api != 'talos':
        parser.error('--allow-steam-profile-writes is only for Talos.')
    if args.min_ssim is not None and not args.baseline:
        parser.error('--min-ssim requires --baseline')
    if args.baseline:
        if args.api not in ('openbrush', *winegame.GAMES):
            parser.error('--baseline requires a game replay')
        try:
            suite.name(args.baseline.name)
            baseline = suite.read(args.baseline/'report.json')
            if (baseline['api'] != args.api or baseline['stage'] != 'complete' or baseline.get('failure')
                    or baseline['warmup'] != args.warmup):
                parser.error('Choose a complete baseline with the same game and warm-up.')
            if baseline.get('replayHz', 60) != (args.replay_hz or 60):
                parser.error('Choose a baseline with the same simulator refresh rate.')
            args.baseline_frames = baseline['replay']['framesSHA256']
            args.baseline_controllers = baseline.get('controllers', 'index')
            if args.api == 'earth' and baseline['appFiles']['earthRoute'] != ('zink' if args.earth_zink else 'wine-gl'):
                parser.error('Choose a baseline with the same Earth OpenGL route.')
            if args.api == 'earth' and baseline['appFiles'].get('eyeSize') != args.earth_eye:
                parser.error('Choose a baseline with the same eye size option.')
            if args.api == 'talos':
                world = args.talos_level or winegame.TALOS_LEVELS[0]
                if f'Content/Talos/Levels/{world}.wld' not in baseline['appFiles']['options']:
                    parser.error('Choose the same Talos level as the baseline.')
            for name in openbrush.NAMES:
                if suite.sha(args.baseline/name) != baseline['captures'][name]:
                    parser.error('Baseline capture changed since recording.')
        except (OSError, ValueError, KeyError, TypeError) as error:
            parser.error(str(error))
    if args.talos_level and args.api != 'talos':
        parser.error('--talos-level requires talos.')
    if args.api == 'talos' and not args.talos_level:
        args.talos_level = winegame.TALOS_LEVELS[0]
    if (args.base_component or args.isolate_on_failure) and args.api not in winegame.GAMES:
        parser.error('Component isolation requires a Windows game.')
    if not -3 <= args.height_offset <= 3 or (args.height_offset and not args.replay):
        parser.error('Height offset requires replay and must be within three metres.')
    if args.api in ('openbrush', *winegame.GAMES) and (not args.replay or not 1 <= args.warmup <= 5000):
        parser.error('Game playback needs --replay and 1 to 5000 warm-up submissions.')
    if args.replay and (args.api == 'd3d11' or args.base):
        parser.error('Replay needs the native client matching the private service.')
    if args.controllers and not args.replay:
        parser.error('--controllers requires --replay.')
    if not args.replay and (args.start is not None or args.mark is not None or args.seconds != 2):
        parser.error('Clip options require --replay.')
    if args.output.exists():
        parser.error('Choose a new output directory')
    args.output.mkdir(mode=0o700, parents=True)
    def terminate(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, terminate)
    result = evaluate(args)
    below = result.get('comparison', {}).get('passed') is False
    if args.isolate_on_failure and (result['stage'] == args.api or below) and result.get('failure') != 'KeyboardInterrupt':
        result['retries'] = {}
        components = ('kk','xrizer','zink') if args.earth_zink else ('kk','xrizer')
        for component in components:
            retry = argparse.Namespace(**vars(args))
            retry.base_component = component
            retry.output = args.output / ('base-' + component)
            retry.output.mkdir(mode=0o700)
            trial = evaluate(retry)
            hashes = trial.get('components', {})
            changed = [k for k, v in result['components'].items() if hashes.get(k) != v]
            comparable = (changed == [component] and all(result.get(k) == trial.get(k) for k in
                          ('serviceSHA256','appFiles','probeSHA256','runtimeLibrarySHA256','driverSHA256'))
                          and result['replay']['framesSHA256'] == trial.get('replay',{}).get('framesSHA256'))
            result['retries'][component] = dict(stage=trial['stage'], comparable=comparable,
                                                 comparison=trial.get('comparison'),
                                                 comparisonError=trial.get('comparisonError'),
                                                 failure=trial.get('failure'))
            suite.write(args.output/'report.json', result)
            if trial.get('failure') == 'KeyboardInterrupt' or trial['stage'] == 'userdata':
                break
    if 'comparisonError' in result:
        return 2
    return int(result['stage'] != 'complete' or 'failure' in result or below)


def run_once(args):
    report = dict(api=args.api, stage='build', schemaVersion=1, submittedFrames=0,
                  startedAt=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
                  hardwareModel=suite.cli_hardware(), operatingSystem=platform.platform())
    try:
        with tempfile.TemporaryDirectory(prefix='txrp-', dir='/private/tmp') as folder:
            tmp = Path(folder)
            try:
                probe(args, tmp, report)
                if args.replay_hz:
                    service_log = (args.output/'service.err').read_text(errors='replace')
                    period = re.search(r'estimated_frame_period:\s*([0-9.]+)ms', service_log)
                    if not period or abs(float(period[1])-1000/args.replay_hz) > .02:
                        raise ValueError('Service did not confirm the requested refresh period')
                if args.pacing_trace and args.api in ('hl2vr','talos') and report['replay']['count'] >= 157:
                    import game_pacing
                    report['stage'] = 'pacing'
                    report['motionPacing'] = game_pacing.measure(args.output)
                    report['stage'] = 'complete'
                if args.api == 'earth':
                    import earth_diagnostics
                    if args.pacing_trace and args.warmup >= 480:
                        report['stage'] = 'pacing'
                        report['pacing'] = earth_diagnostics.pacing(args.output)
                    if args.earth_kk_profile:
                        report['stage'] = 'samples'
                        observed = earth_diagnostics.samples(args.output, args.earth_eye)
                        report['stereoColorAttachments'] = observed
                        if args.earth_msaa is not None:
                            report['requestedSamples'] = args.earth_msaa
                            report['sampleRequestMatched'] = max(map(int, observed)) == max(1, args.earth_msaa)
                    report['stage'] = 'complete'
            finally:
                server = tmp / 'CrossOver/bin/wineserver'
                if args.api == 'd3d11' and server.is_file() and (tmp / 'prefix').is_dir():
                    subprocess.run([server, '-k'], env=dict(os.environ, WINEPREFIX=str(tmp/'prefix')),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, IndexError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        report['failure'] = str(error) or type(error).__name__
    finally:
        suite.write(args.output/'report.json', report)
    print(args.output, report.get('failure') or report['stage'], report['submittedFrames'], 'frames')
    return report


if __name__ == '__main__':
    sys.exit(main())
