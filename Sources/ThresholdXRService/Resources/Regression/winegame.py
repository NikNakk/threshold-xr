"""Disposable FEX runs of Steam OpenVR games."""
import os
from pathlib import Path
import re
import shutil
import subprocess

import suite

TALOS_LEVELS = ('Cloud_1_03', 'Cloud_1_01')
GAMES = {'earth': ('348250','EarthVR','Earth.exe'),
         'talos': ('552440','The Talos Principle VR','Bin/x64/Talos_VR.exe'),
         'hl2vr': ('658920','Half-Life 2 VR','hl2.exe')}


def steamapps(appid, steam=Path.home()/'Library/Application Support/Steam'):
    """The steamapps folder of the Steam library that has the game, from Steam's own list."""
    listed = steam/'steamapps/libraryfolders.vdf'
    paths = re.findall(r'"path"\s+"([^"]+)"', listed.read_text()) if listed.is_file() else []
    for library in [steam, *map(Path, paths)]:
        if (library/'steamapps'/f'appmanifest_{appid}.acf').is_file():
            return library/'steamapps'
    return steam/'steamapps'


def fex_runner(steam=None, runners=None):
    """The newest NotProton FEX runner that Steam has a tool for and that is installed."""
    steam = steam or suite.SUPPORT.parent/'Steam'
    runners = runners or suite.PLUGIN.parents[1]/'runners'
    builds = set()
    for tool in (steam/'compatibilitytools.d').glob('*/build'):
        flavor = tool.with_name('flavor')
        if flavor.is_file() and flavor.read_text().strip() == 'fex':
            builds.add(tool.read_text().strip())
    if not builds:
        raise ValueError('No NotProton FEX tool in Steam. Install one from NotProton first.')
    for build in sorted(builds, key=lambda b: [int(n) for n in re.findall(r'\d+', b)], reverse=True):
        path = runners/f'crossover-{build}'/'CrossOver'
        if path.is_dir():
            return build, path
    raise ValueError(f'NotProton FEX {", ".join(sorted(builds))} is chosen in Steam, but its runner is not in {runners}.')


def storage_mismatch(folder, windows, steam):
    """Why the private storage library does not fit this prefix, or None."""
    manifest = suite.read(folder/'verified.json')
    if manifest.get('arch','arm64') != 'arm64' or manifest['methods'] != 1218:
        return 'it was built for something else'
    for path,key in [(folder/'lsteamclient.so','unix'),(windows/'system32/lsteamclient.dll','x86_64'),
                     (windows/'syswow64/lsteamclient.dll','i386'),(steam/'lsteamclient.dll','x86_64')]:
        if not path.is_file():
            return f'{path} is missing'
        if suite.sha(path) != manifest[key]:
            return f'{path.name} ({key}) has changed since it was built'
    return None


def preflight(args):
    """Check what a run needs before anything is copied. Returns the runner's build and folder."""
    appid, title, binary = GAMES[args.api]
    build, runner = fex_runner()
    for path in ('bin/wineserver-arm64','lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine'):
        if not (runner/path).is_file():
            raise ValueError(f'NotProton runner {build} has no {path}. The harness needs updating for it.')
    apps = (args.steamapps or steamapps(appid)).resolve()
    if not (apps/'common'/title/binary).is_file():
        raise ValueError(f'{title} is not installed for Windows under {apps}.')
    prefix = apps/'compatdata'/appid/'pfx'
    if not (prefix/'system.reg').is_file():
        raise ValueError(f'{title} has no Windows prefix yet. Start it once from Steam with NotProton FEX.')
    folder = Path.home()/'Code/Builds/txr-private-storage'
    if not (folder/'verified.json').is_file():
        raise ValueError(f'No private storage library in {folder}. See docs/regression.md.')
    drive = prefix/'drive_c'
    reason = storage_mismatch(folder, drive/'windows', drive/'Program Files (x86)/Steam')
    if reason:
        raise ValueError(f'The private storage library does not fit this prefix: {reason}. Rebuild it. See docs/regression.md.')
    if subprocess.run(['/usr/bin/pgrep','-x','steam_osx'],stdout=subprocess.DEVNULL).returncode:
        raise ValueError('Start Steam and sign in before running a Windows game replay.')
    return build, runner


def install(src, dst, root):
    dst.parent.resolve().relative_to(root.resolve())
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_symlink() or dst.exists():
        dst.unlink()
    shutil.copy2(src, dst)


def plugin():
    env = {}
    allowed = {'XR_RUNTIME_JSON','MWXR_NATIVE_RUNTIME_JSON','MWXR_NATIVE_RUNTIME_JSON_ARM64',
               'VR_OVERRIDE','VR_CONFIG_PATH','VR_LOG_PATH','XRIZER_STATE_HOME','RUST_LOG',
               'VK_DRIVER_FILES','VK_ADD_LAYER_PATH','VK_INSTANCE_LAYERS'}
    section, root = '', None
    for line in suite.PLUGIN.read_text().splitlines():
        if line.startswith('['):
            section = line.strip('[]')
        if line.startswith('env = ') and section in ('NOTPROTON_THRESHOLD_XR','NOTPROTON_THRESHOLD_XR_OPENVR',
                                                     'NOTPROTON_THRESHOLD_XR_VULKAN'):
            key,value = line[6:].split('=',1)
            if key in allowed:
                env[key] = value
        if line.startswith('stage = ') and section == 'NOTPROTON_THRESHOLD_XR':
            root = Path(line[8:]).parent
    if not root or not allowed <= env.keys():
        raise ValueError('Incomplete Threshold XR NotProton configuration')
    return root, env


def substitute(root, settings, component, base):
    if component == 'xrizer':
        settings['VR_OVERRIDE'] = 'Z:' + str(base/'openvr').replace('/', chr(92))
        return base
    if component == 'kk':
        drivers = [base/Path(p).relative_to(root) for p in settings['VK_DRIVER_FILES'].split(':')]
        for path in drivers:
            path.resolve(strict=True).relative_to(base.resolve())
        settings['VK_DRIVER_FILES'] = ':'.join(map(str,drivers))
    return root


def steam_state(appid):
    # Hash only the selected game's files. Do not retain profile names or contents.
    import hashlib
    root = suite.SUPPORT.parent/'Steam/userdata'
    if not root.is_dir():
        raise ValueError('Steam userdata unavailable')
    digest = hashlib.sha256()
    for player in sorted(root.iterdir()):
        game = player/appid
        if game.is_dir():
            for file in sorted(game.rglob('*')):
                if file.is_file() and not file.is_symlink() and file.name != 'remotecache.vdf':
                    digest.update(str(file.relative_to(root)).encode())
                    digest.update(suite.sha(file).encode())
    return digest.hexdigest()


def private_storage(tmp, steam, env, report, folder=None):
    folder = folder or Path.home()/'Code/Builds/txr-private-storage'
    lib = folder/'lsteamclient.so'
    reason = storage_mismatch(folder, tmp/'prefix/drive_c/windows', steam)
    if reason:
        raise ValueError(f'Private storage bridge does not match the cloned Steam client: {reason}')
    store = tmp/'steam-storage'
    store.mkdir(mode=0o700)
    install(lib, steam/'lsteamclient.so', tmp/'prefix')
    env['TXR_STORAGE_DIR'] = str(store)
    report['storageBridge'] = suite.sha(lib)


def prepare(args, tmp, env, report, runner):
    report['stage'] = 'clone'
    appid, title, binary = GAMES[args.api]
    apps = (args.steamapps or steamapps(appid)).resolve()
    source = apps/'common'/title
    data = apps/'compatdata'/appid
    game = tmp/'steamapps/common'/title
    prefix = tmp/'prefix'
    cx = tmp/'CrossOver'
    drive = prefix/'drive_c'
    unix = 'aarch64-unix'
    game.parent.mkdir(parents=True)
    for src,dst in [(runner,cx),(data/'pfx',prefix),(source,game)]:
        subprocess.run(['/bin/cp','-cR' if src.stat().st_dev == tmp.stat().st_dev else '-R',src,dst], check=True)
    for path in (cx, prefix, drive, prefix/'dosdevices', game, prefix/'user.reg'):
        if path.is_symlink() or not path.exists():
            raise ValueError(f'Expected real path in disposable copy: {path}')
    for link in (prefix/'dosdevices').iterdir():
        if link.is_symlink():
            link.unlink()
    for name,target in [('c:',drive),('s:',tmp),('z:',Path('/'))]:
        (prefix/'dosdevices'/name).symlink_to(target)
    for folder in (drive,game):
        for path in folder.rglob('*'):
            if path.is_symlink() and folder not in path.resolve().parents:
                path.unlink()
    root, settings = plugin()
    xrizer = root
    if args.base_component:
        base = suite.base_state()[1]
        xrizer = substitute(root, settings, args.base_component, base)
        report.update(baseComponent=args.base_component, componentSource=str(base))
    if args.earth_timings:
        xrizer = substitute(root, settings, 'xrizer', args.earth_timings)
        env['XRIZER_GL_TIMINGS'] = '1'
    if args.earth_icd:
        settings['VK_DRIVER_FILES'] = str(args.earth_icd)
        report['testICD'] = str(args.earth_icd)
    env.update(settings)
    if getattr(args, 'replay_foveation', None):
        import replay_foveation
        replay_foveation.configure(args.api, args.replay_foveation, env, args.output/'0-left.ppm')
        report['replayFoveation'] = args.replay_foveation
    driver = Path(settings['VK_DRIVER_FILES'].split(':')[-1])
    arch = 'i386' if args.api == 'hl2vr' else 'x86_64'
    report['components'] = dict(
        xrizer=suite.sha(xrizer/'openvr/bin'/('vrclient.dll' if arch == 'i386' else 'vrclient_x64.dll')),
        bridge=suite.sha(root/'variants/bridge'/(arch+'-windows')/'wineopenxr.dll'),
        metalLayer=suite.sha(root/'variants/vulkan-layer'/unix/'libMoltenVK.dylib'),
        kk=suite.sha(driver.parent/suite.read(driver)['ICD']['library_path']))
    for variant,folder in [('bridge','wine'),('dxmt','dxmt'),('vulkan-layer','wine')]:
        variant_dir = root/'variants'/variant
        for src in variant_dir.rglob('*'):
            if src.is_file():
                install(src, cx/'lib'/folder/src.relative_to(variant_dir), cx)
    for arch,system,stage in [('x86_64','system32','stage'),('i386','syswow64','notproton/win32')]:
        dest = drive/'windows'/system
        install(cx/'lib/wine'/(arch+'-windows')/'wineopenxr.dll',dest/'wineopenxr.dll',drive)
        install(root/stage/'openxr_loader.dll',dest/'openxr_loader.dll',drive)
    install(root/'stage/wineopenxr64.json',drive/'windows/system32/wineopenxr64.json',drive)
    install(root/'notproton/win32/wineopenxr32.json',drive/'wineopenxr32.json',drive)
    wine = cx/'lib/wine'/unix/'wine.app/Contents/MacOS/wine'
    server = cx/'bin/wineserver-arm64'
    steam = drive/'Program Files (x86)/Steam'
    private_storage(tmp, steam, env, report)
    report['steamBefore'] = steam_state(appid)
    overrides = 'steamclient=n;steamclient64=n;lsteamclient=b'
    exe = game/binary
    report.update(probeSHA256=suite.sha(exe),application=title,appFiles={'wine':suite.sha(wine),
                  'steam':suite.sha(steam/'lsteamclient.so')}, plugin=str(root))
    manifest = (apps/f'appmanifest_{appid}.acf').read_text()
    build = re.search(r'"buildid"\s+"(\d+)"',manifest,re.I)
    if not build:
        raise ValueError('No build ID in Steam app manifest')
    report['appFiles']['steamBuild'] = build[1]
    if args.api == 'hl2vr':
        # DXVK splits an empty OpenVR extension list into an invalid empty name.
        # Use the surface extension already required by DXVK in this clone only.
        with (prefix/'user.reg').open('a') as reg:
            print(r"""
[Software\\Wine\\VR]
"state"=dword:00000001
"openvr_vulkan_instance_extensions"="VK_KHR_surface"
""", file=reg)
        save = game/'hlvr/save/half-life-000.sav'
        report['appFiles']['save'] = suite.sha(save)
        report['appFiles']['dxvk'] = suite.sha(game/'bin/dxvk_d3d9.dll')
        overrides = ''.join(x+'=n,b;' for x in ('concrt140 msvcp140 msvcp140_1 msvcp140_2 msvcp140_atomic_wait msvcp140_codecvt_ids vcamp140 vccorlib140 vcomp140 vcruntime140 vcruntime140_1 d3d9').split()) + overrides
        options = '-w 1280 -h 720 -novid -condebug -windowed -high -refresh 0 -noasserts -hushasserts -dxlevel 98 -vulkan -steam -game hlvr +load half-life-000'.split()
        env.update(DXVK_STATE_CACHE='1',DXVK_ASYNC='1',HLVR_STATE_CACHE_PATH=str(tmp))
    elif args.api == 'earth':
        options = [f'--multisample_count={args.earth_msaa}'] if args.earth_msaa is not None else []
        if args.earth_eye:
            report['appFiles']['eyeSize'] = args.earth_eye
        report['appFiles']['earthRoute'] = 'zink' if args.earth_zink else 'wine-gl'
        if args.earth_zink:
            zink = base if args.base_component == 'zink' else root
            for dll in ('libgallium_wgl.dll','opengl32.dll','libwinpthread-1.dll'):
                install(zink/'opengl'/dll, game/dll, game)
        fix = root/'variants/game-earth-vr-wininet'
        install(fix/'aarch64-windows/wininet.dll',cx/'lib/wine/aarch64-windows/wininet.dll',cx)
        install(fix/'aarch64-windows/wininet.dll',drive/'windows/system32/wininet.dll',drive)
        install(fix/'x86_64-windows/wininet.dll',cx/'lib/wine/x86_64-windows/wininet.dll',cx)
        report['components']['wininet'] = suite.sha(drive/'windows/system32/wininet.dll')
        overrides = 'concrt140=n,b;msvcp140=n,b;vcamp140=n,b;vccorlib140=n,b;vcomp140=n,b;vcruntime140=n,b;' + overrides
        if args.earth_zink:
            report['components'].update(zink=suite.sha(game/'libgallium_wgl.dll'),
                                        wininet=suite.sha(drive/'windows/system32/wininet.dll'))
            env.update(GALLIUM_DRIVER='zink', KK_IMPLICIT_RUNTIME_FLIP='1', MESA_GL_VERSION_OVERRIDE='3.2COMPAT',
                       MESA_KK_EXPERIMENTAL='custom_border,fdm_rate,dxmt_gl_interop')
            if args.earth_kk_profile:
                env.update(KK_PERF_TRACKING='1', KK_PERF_TRACKING_GPU_ENCODERS='1',
                           KK_PERF_TRACKING_LOG=str(tmp/'kk.jsonl'))
                report['kkProfiling'] = True
            if args.earth_fdm:
                env.update(KK_FDM_DEBUG='1', MESA_LOG_LEVEL='info')
                width, height = map(int, args.earth_eye.split('x'))
                env['KK_IMPLICIT_FDM'] = f'{2*width}x{height},0.3,0.35,0.75'
                report['requestedFDM'] = env['KK_IMPLICIT_FDM']
            overrides = 'opengl32=n,b;' + overrides
    else:
        options = ['+gfx_strAPI','Vulkan','+gam_strLevel',f'Content/Talos/Levels/{args.talos_level}.wld']
    report['appFiles']['options'] = options
    env.update(CX_GRAPHICS_BACKEND='dxmt',CX_HOME=str(tmp), WINEPREFIX=str(prefix), WINELOADER=str(wine), WINESERVER=str(server), CX_ROOT=str(cx),
               WINEDLLPATH=os.pathsep.join(map(str,[steam,cx/'lib/wine/x86_64-windows',cx/'lib/wine'/unix])),
               WINEDLLOVERRIDES=overrides, WINEMSYNC='0', FEX_X87REDUCEDPRECISION='1',
               SteamAppId=appid, SteamGameId=appid, SteamClientLaunch='1', SteamNoOverlayUI='1',
               STEAM_COMPAT_CLIENT_INSTALL_PATH=str(suite.SUPPORT.parent/'Steam/Steam.AppBundle/Steam/Contents/MacOS'),
               STEAM_COMPAT_DATA_PATH=str(tmp),STEAM_COMPAT_INSTALL_PATH=str(game),STEAM_COMPAT_APP_ID=appid,
               STEAM_COMPAT_PROTON='1', MWXR_LOG_FILE=str(tmp/'wineopenxr.log'), TMPDIR=str(tmp)+'/',
               WINEDEBUG='-all,err+all')
    if args.api == 'earth':
        env['WINEDEBUG'] = '-all,err+all,trace+loaddll'
    for log in ['hlvr/console.log','hl2_d3d9.log','Log/Talos_VR.log']:
        (game/log).unlink(missing_ok=True)
    profile = '(version 1)(allow default)(deny file-write* (subpath (param "HOME")) (subpath (param "APPS")))'
    launcher = []
    if args.api == 'earth':
        launcher = [suite.PLUGIN.parents[1]/'ownlaunch', 'NOTPROTON_4K_PAGES=1', 'NOTPROTON_NO_DISCLAIM=1']
        report['appFiles']['pages'] = 4096
    return ['/usr/bin/sandbox-exec','-D','HOME='+str(Path.home()),'-D','APPS='+str(apps),'-p',profile,*launcher,wine,exe,*options],game


def execute(args,tmp,env,report,expected,command,game):
    import openbrush
    try:
        openbrush.capture(args,env,report,expected,command,game,lambda: scene_ready(args, tmp, game))
    finally:
        subprocess.run([env['WINESERVER'],'-k'],env=env,timeout=15)
        for path in [tmp/'wineopenxr.log',tmp/'kk.jsonl',game/'hlvr/console.log',game/'hl2_d3d9.log',game/'Log/Talos_VR.log']:
            if path.is_file():
                shutil.copyfile(path,args.output/path.name)
        report['steamAfter'] = steam_state(GAMES[args.api][0])
        if (tmp/'steam-storage').is_dir():
            report['storageFileCount'] = len(list((tmp/'steam-storage').iterdir()))
        if report['steamAfter'] != report['steamBefore']:
            report['stage'] = 'userdata'
            raise ValueError('Steam userdata changed. Stop and review before retrying.')
    verify(args.api, args.output, report)
    if args.earth_timings:
        import earth_perf
        log = (args.output/'player.log').read_text(errors='replace')
        report['performance'] = earth_perf.summarise(log, args.warmup, report['metalImport'])


def scene_ready(args, tmp, game):
    if args.api == 'earth':
        log = tmp/'wineopenxr.log'
        text = log.read_text(errors='replace') if log.is_file() else ''
        if 'err:vulkan:vkCreateGraphicsPipelines Exception' in text:
            raise ValueError('Vulkan pipeline creation failed. See wineopenxr.log.')
        if 'err:msvcrt:_wassert' in text:
            raise ValueError('Wine assertion during Earth startup. See wineopenxr.log.')
        return ready(args.api, args.output)
    return ready(args.api, game, args.talos_level)


def ready(api, game, level=TALOS_LEVELS[0]):
    if api == 'earth':
        return 'OpenXR session state changed: FOCUSED' in (game/'player.log').read_text(errors='replace')
    path = game / ('hlvr/console.log' if api == 'hl2vr' else 'Log/Talos_VR.log')
    if not path.is_file():
        return False
    text = path.read_text(errors='replace')
    if api == 'talos':
        return f"Started simulation on 'Content/Talos/Levels/{level}.wld'" in text
    return bool(re.search(r'Loading game from save\\half-life-000\.sav.*?Loading game from //MOD/save/d1_trainstation_01\.HL1.*?Redownloading all lightmaps',text,re.S|re.I))


def verify(api, dest, report):
    service = (dest/'service.err').read_text(errors='replace')
    bridge = (dest/'wineopenxr.log').read_text(errors='replace')
    player = (dest/'player.log').read_text(errors='replace')
    if api == 'earth':
        if not all(token in player.lower() for token in ('opengl32.dll','wininet.dll','texture type opengl')) or 'backend=dxmt api=D3D11' not in bridge:
            raise ValueError('Missing Earth OpenGL, DXMT or WinINet evidence.')
        size = report.get('appFiles', {}).get('eyeSize')
        if size and not re.search(r'OpenGL texture \d+: .*region ' + re.escape(size) + r'\b', player):
            raise ValueError('Earth did not use the requested per-eye size')
        cpu = 'using CPU copies' in player
        mesa = 'libgallium_wgl.dll' in player.lower()
        imported = 'imported Metal texture' in player
        shared = any('backend=dxmt api=D3D11' in line and 'zero-copy=yes' in line
                     for line in bridge.splitlines())
        report.update(openGL='Mesa' if mesa else 'Wine', cpuCopy=cpu,
                      metalImport=imported, zeroCopySwapchain=shared)
        if report.get('requestedFDM'):
            width, height = report['requestedFDM'].split(',')[0].split('x')
            report['mappedPass'] = bool(re.search(
                rf'kk-fdm: pass density .*screen {width}x{height} .* mapped', bridge + '\n' + player))
        if ('zink' in report['components']) != mesa or (mesa and (cpu or not imported or not shared)):
            raise ValueError('Unexpected OpenGL path. Inspect player.log.')
        return
    if ('Replay scene ready' not in service or 'Vulkan Metal interop layer found' not in bridge or
            'imported MTLTexture' not in bridge or 'Creating real backend for texture type Vulkan' not in player):
        raise ValueError('Missing scene or Vulkan interop evidence. Inspect service, player and bridge logs.')
    if report.get('replayFoveation'):
        import replay_foveation
        report['foveationEvidence'] = replay_foveation.verify(report['replayFoveation'], bridge)
    if api == 'hl2vr':
        log = (dest/'hl2_d3d9.log').read_text(errors='replace')
        if not all(token in log for token in ('DXVK:', 'Build: x86 ', 'KosmicKrisp')):
            raise ValueError('Missing x86 DXVK and KosmicKrisp evidence.')
    elif 'Gfx API: Vulkan' not in (dest/'Talos_VR.log').read_text(errors='replace'):
        raise ValueError('Talos did not confirm Vulkan.')
