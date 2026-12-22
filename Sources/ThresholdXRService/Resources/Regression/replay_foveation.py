"""Opt-in KK foveation for private Wine replays. Never use a live eye tracker."""
import re


def configure(api, mode, env, trace_trigger):
    if mode not in ('fixed', 'sweep') or api not in ('hl2vr', 'talos'):
        raise ValueError('Unsupported foveation replay')
    # xrizer requests both D3D11 and Vulkan. The bridge checks the DXMT options
    # at instance creation even though this session ultimately uses Vulkan.
    env.update(MWXR_FOVEATION_PROVIDER='monado-angular', MWXR_GAZE_FOVEATION='0.3,12,27',
               MWXR_GAZE_FOVEATION_FIXED='1' if mode == 'fixed' else '0',
               DXMT_RATE_MAP_POSITION='1', DXMT_RATE_MAP_READ='1', DXMT_STAY_WARPED='external',
               DXMT_RATE_MAP_ATTACHMENT_PROBE='1', DXMT_RATE_MAP_RESOURCE_READ='1',
               KK_IMPLICIT_FDM='auto', MESA_KK_EXPERIMENTAL='fdm_rate',
               KK_FDM_DEBUG='1', KK_FDM_FRAME_LOG=str(trace_trigger))
    if api == 'hl2vr':
        env['KK_IMPLICIT_FRAME_DISCARD'] = '1'
    else:
        env['KK_IMPLICIT_SINGLE'] = '1'


def verify(mode, bridge):
    source = 'runtime gaze' if mode == 'sweep' else 'fixed'
    if not re.search(r'Monado image maps on swapchain .* ' + source + r' result=0\b', bridge):
        raise ValueError('Monado did not attach the requested foveation profile')
    if 'kk-implicit: profiles from the OpenXR runtime' not in bridge:
        raise ValueError('KK did not receive the Monado profile')
    # The trailing map fields describe attachments on entry. The pass's
    # actual choice is the use/density pair, including on a discard.
    frames = {}
    for frame, use, density in re.findall(r'kk-flog f(\d+): pass area .*? use (\d+) density (\d+)', bridge):
        if use == '0' and density == '0':
            continue
        if use != density or frames.setdefault(int(frame), int(use)) != int(use):
            raise ValueError('Inconsistent KK foveation maps within a frame')
    serials = [frames[key] for key in sorted(frames)]
    if len(serials) < 2:
        raise ValueError('No sustained mapped KK passes during replay')
    changes = sum(a != b for a, b in zip(serials, serials[1:]))
    if (mode == 'sweep') != (changes > 0):
        raise ValueError('KK map movement does not match requested gaze mode')
    return dict(source=source, mappedFrames=len(frames), distinctMaps=len(set(serials)),
                mapChanges=changes, traceLimitReached=bridge.count('kk-flog f') >= 20000)
