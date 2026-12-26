# Headset audio on macOS

Open **Headset → Headset Audio**. Threshold XR detects a uniquely named PS VR2 output. If macOS gives the device a generic name such as DisplayPort, or if multiple outputs match, choose the headset in **Headset output**. Threshold XR remembers that Core Audio device UID, including while the device is unplugged. A different adapter or connection may expose a new UID and require pairing again.

**Use Headset Output** starts a manual routing session. **Route audio during VR sessions** makes Threshold XR do this automatically when Monado reports an active immersive session. It is off by default and uses the existing automatic runtime query setting. **Release Headset Output** ends a manual session or releases routing for the current immersive session. Volume and mute are saved per output UID. Changes made while another output is in use are saved for the next time Threshold XR manages the headset.

Software volume requires macOS 14.2 or later and the **System Audio Recording** grant for the bundled Threshold XR app. Approve it when macOS prompts. If the grant was declined, enable it in Privacy & Security and use **Retry Software Audio**. Core Audio may deliver silent buffers when capture is unavailable. If audio disappears when software processing starts, switch back to unity gain and unmute, or release the headset output. [Apple’s capture sample and permission flow](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)

## Command line

With Threshold XR open, these work from a terminal or script, including while the Mac is locked:

```sh
threshold-xr-service headset-audio status
threshold-xr-service headset-audio mute      # stays muted until unmute or release
threshold-xr-service headset-audio unmute
threshold-xr-service headset-audio volume 35
threshold-xr-service headset-audio use       # same as Use Headset Output
threshold-xr-service headset-audio release   # same as Release Headset Output
```

`mute` takes control of the headset's sound if the headset is already the macOS output. Otherwise it saves the setting for the next time Threshold XR sends sound there, and does not switch output. It returns an error if the headset is the current output and could still be heard. `status` separates a mute that is applied from one that is only saved.

The app does the work, because it holds the routing lease and the recording permission. The command reaches it through `control.sock` in the Headset Audio support folder. Only the same user can open it.

## Core Audio design

- HAL enumeration reads output and input stream configuration, device UID, transport, format and native control availability. Volume and mute are detected and used independently. Threshold XR prefers a readable, writable main output control and can fall back to per-channel properties when every channel exposes the control.
- Software attenuation uses a private process tap scoped to the selected physical output stream. It excludes Threshold XR’s own audio process. The tap mutes the original playback only while its input is consumed. The physical output remains the default when routed, so clients that reopen or follow the macOS default can use it. The tap also covers compatible PCM streams explicitly bound to that same output. Apps pinned to a different device, using exclusive or encoded output, or using protected playback may bypass it. No app, Wine prefix, runtime or browser changes are needed.
- One process-private aggregate contains the tap and the physical output. The physical output provides the clock, and the tap is drift-compensated by Core Audio. The callback uses lock-free scalar gain and counters, with no app-managed queue, additional IO cycle, sample-rate conversion, or audio recording. PCM channels stay in Core Audio’s stream order for interleaved and planar buffers. A short ramp smooths gain changes and unmute. Invalid or mismatched callbacks emit silence for that cycle. Format changes rebuild the tap against the new stream configuration.
- The software path currently supports output-only devices with one Float32 PCM output stream. This includes interleaved or planar multichannel output if both sides of the aggregate expose the same channels and sample rate. Duplex devices and multiple physical output streams are excluded from software processing. This prevents the aggregate from starting physical input streams. Native controls remain available where reported, and the macOS default input is never changed. A separate USB microphone should remain available. Applications that depend on playback for acoustic echo cancellation still need testing.
- At unity gain with software mute off, or when hardware controls cover the current level, there is no audio callback or tap. Below unity or during software mute, the aggregate can keep the selected output active for the duration of the routing session. No latency, power or CPU figures have been measured on a connected headset.

The output control plane lives in `ThresholdCore/Audio`. `HeadsetAudioController` accepts commands on a serial queue and publishes `HeadsetAudioState` value snapshots. This is the interface for a future dashboard transport. The desktop remains the owner of the routing lease and recording permission.

## Routing and recovery

The routing lease changes only the default playback device. It writes the old and new UIDs atomically before switching. It restores the previous device after the final active session ends, on release, before sleep, or on clean app termination, as long as Threshold XR still owns the change. After wake it rechecks the session and device. If another output is selected while the headset is still connected and routed, Threshold XR relinquishes the lease and suppresses automatic routing for the current session. If the headset disconnects while managed, it attempts to restore the previous output and can resume routing when the headset returns during an active request.

After a crash or force quit, Core Audio releases the process-private tap and aggregate. The journal is checked on the next Threshold XR launch. If macOS still points at the headset, Threshold XR restores the previous output when it can find it. If macOS has already moved to another output, it keeps that choice. An unavailable previous device may defer restoration. Abrupt termination can leave direct, unattenuated headset playback until macOS or Threshold XR switches away. An exclusive file lock prevents two copies of Threshold XR from managing the same routing journal.

Automatic routing follows Monado’s immersive-session flags. This covers clients that reach Monado through native OpenXR, Wine/NotProton, an OpenVR bridge, or WebXR. Opening a browser or connecting to the runtime without an active session does not trigger routing. Apps that latch their output at launch may need **Use Headset Output** before launch. Use manual routing with other runtimes. Software processing affects all compatible audio sent to the selected output while managed, including non-VR apps already using that output.

## Alternatives and attribution

| Approach | Trade-off |
| --- | --- |
| Device-scoped tap in a private aggregate | Uses public APIs and a single output clock. Requires System Audio Recording only when processing is active. |
| Tap-only aggregate plus separate playback | Can keep hardware inputs out of the aggregate for duplex devices. Requires buffering and reconciling two clocks, which adds latency and drift-handling complexity. |
| Standalone aggregate or multi-output device | Can combine or mirror streams but does not insert gain into playback by itself. |
| Virtual output with an Audio Server Driver Plug-in | Can publish genuine HAL volume and mute controls so macOS can drive them. Adds a system-wide driver installation and a route from the virtual output to the physical headset. [Apple’s driver sample](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) |

Turn on **Use Mac volume keys for headset audio** to apply the dedicated volume and mute keys to the software controls. The setting is off by default and requests permission only when you enable it or click **Check Permission**. On macOS 27, look under **Privacy & Security → Device Control and Data Access**. On earlier macOS versions, look under **Accessibility**. This permission is separate from System Audio Recording. The keys are intercepted only while Threshold XR manages the macOS default output and the corresponding control requires software. Volume changes in 1/16 steps, with hold-to-repeat. Mute toggles once per press. Native output controls and other media keys continue to work normally. Adjustments appear in Threshold XR. [Apple’s event tap documentation](https://developer.apple.com/documentation/coregraphics/cgevent/tapcreate(tap:place:options:eventsofinterest:callback:userinfo:))

Architectural references were Hakan Ötal’s [FreeAudio (MIT)](https://github.com/hakanotal/FreeAudio/blob/main/LICENSE) for hardware-first software fallback and tap coexistence issues, Cole Stanfield’s [CoreAudioTapKit (MIT)](https://github.com/CJStanfield/CoreAudioTapKit/blob/main/LICENSE) for a single clock and aggregate lifecycle, and the [Background Music contributors (GPL-2.0-or-later)](https://github.com/kyleneideck/BackgroundMusic#license) for the virtual-device alternative. The implementation was written for Threshold XR with Apple frameworks. It incorporates no upstream code and has no dependency on those projects. FreeAudio reports potential interference when another app is already tapping the same audio. [FreeAudio architecture and troubleshooting](https://github.com/hakanotal/FreeAudio#how-it-works) · [CoreAudioTapKit architecture](https://github.com/CJStanfield/CoreAudioTapKit/blob/main/docs/how-it-works.md)

## Verification on connected hardware

Choose **Diagnostics → Copy Report** to capture the selected and default output UIDs, hardware-control discovery, stream formats, current or last tap counters, and HAL input-to-output timestamp estimate. Measure acoustic and end-to-end latency separately from the HAL timestamp difference. Buffer underruns count absent or incompatible callback data. Discontinuities count output sample time gaps during valid IO.

The development Mac exposed built-in audio. A Core Audio probe verified native volume and mute discovery on its speakers and created and destroyed the private tap and aggregate before starting IO. PS VR2 and DisplayPort outputs were unavailable. The test suite exercises endpoint selection, routing recovery decisions, immersive-session detection, and realtime gain, mute, channel mapping and counters with synthetic buffers. The following checks require a connected headset or monitor:

1. Capture the PS VR2 device name, UID, transport, format and control availability. Pair it explicitly if needed. Repeat with a second DisplayPort/HDMI output, and with an output that exposes native controls.
2. Play a native macOS source, a Wine/NotProton app, a bridged OpenVR title, a native OpenXR app, and a browser WebXR session. Check automatic entry and exit, stereo channel order, volume changes, mute/unmute, and simultaneous headset microphone capture. In an immersive browser test, check that a non-immersive tab alone leaves the output unchanged.
3. While playing, change the sample rate or channel layout in Audio MIDI Setup where supported. Check that processing resumes and diagnostics account for the transition. Check hot-unplug/replug, sleep/wake, a manual output selection during VR, a runtime crash, clean app quit, and restoration on app relaunch after force quit.
4. Exercise the permission prompt, denial, later approval and retry. At a steady source level, compare bypass and software output for duplicate sound or feedback. Measure acoustic latency and system CPU/power on target hardware if sustained software processing is required.
