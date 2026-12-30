# Threshold XR regression runs

Build the checkout helper from the repository root. The packaged helper only gains these commands after the app is rebuilt.

```sh
THRESHOLD_DESKTOP_ONLY=1 swift build --product threshold-xr-service
txr="$PWD/.build/debug/threshold-xr-service"
"$txr" dev test list
"$txr" dev test list --suite dxmt
"$txr" dev stack list
```

## Freeze the comparison

Save the underlying release and the active overrides while games and builds are idle. Each label is write-once. Supply source revisions, patches and build flags in notes when they cannot be inferred from the release. Use dedicated self-contained packages. Single binary overrides archive their containing folder. Include all sidecars and use relative links inside the package. Keep saves and personal files elsewhere.

```sh
"$txr" dev stack save reference --base --notes "Unmodified release"
"$txr" dev stack save candidate --notes "Enter actual revisions and build options"
"$txr" dev stack diff reference candidate
"$txr" dev stack activate reference --dry-run
```

Snapshots are local to the installed release, its paths and its base NotProton plugin. To switch, the helper checks the installed base files against the archived inventories and verifies the frozen overrides. It uses native replace to submit a complete native and Windows selection together through normal TXR activation. An empty pair restores the release. A dry run checks paths and plans the change. Full composition and client compatibility checks occur on activation. Switching Monado restarts the service. Close games and avoid simultaneous GUI changes.

The archive retains read-only, content-addressed copies. Keep the store intact while any roles point into it. It does not reinstall a removed release, capture external dependencies such as Homebrew, freeze Steam or Wine prefixes, or restore headset presets. Use the same headset preset for each run. A base snapshot inherits the current machine and preset metadata. It cannot reconstruct a historical test result.

## First campaign

The December 17 snapshots are already saved. To test the currently selected upstream builds first, use the following sequence. Run one command at a time. Select the actual refresh rate with --hz. Use the same headset, resolution, foveation, presenter, power settings, game versions, saves, mod profiles and cache policy. Run [developer smoke](developer-smoke.md) separately on each selection when the simulator is supported.

```sh
"$txr" dev test run --stack dec17-upstream --run upstream-01 --hz 120
"$txr" dev stack activate dec17-baseline
"$txr" dev test run --stack dec17-baseline --run baseline-01 --repeat upstream-01 --hz 120
"$txr" dev stack activate dec17-upstream
"$txr" dev test compare baseline-01 upstream-01
```

For a short trial add `--suite hl2vr` to both runs. Other choices include individual IDs and components such as dxmt, klepton, bridge, zink and xrizer. Full is the default. A run checks the current selection and never switches it. Each run needs a unique name. If interrupted, compare the partial report or rerun the unfinished cases under new names.

Follow the prompts. Confirm the suggested scene is accessible and document the exact checkpoint. Keep the game closed until prompted. Use a fixed route with repeatable motion, 30 seconds of warm-up and 60 seconds of measurement. Test clean exit after measurement. Mark unavailable content blocked. Skip leaves the case untested. Use fail at startup for crashes. Enter observations even for a pass. The operator judges image quality, stereo, tracking and control behaviour. Repeat settings are editable. Re-enter the optional fixture path on both runs to verify its SHA-256.

## Evidence and interpretation

Find stacks, objects and runs in `~/Library/Application Support/Threshold XR/Regression`. The HTML file in the candidate run links to both JSON reports, logs and optional screenshots. Review local paths, images and logs before sharing.

The helper takes new bytes from Monado service logs and presented, frame pipeline and compositor GPU traces under ~/Library/Logs/Monado/timing. Supply repeated `--log "/absolute/path"` options for game or bridge logs. Captures cap each file at 32 MiB per window. Tracing is never enabled implicitly. Missing, ambiguous, truncated or short presentation samples yield no timing comparison. Presentation feedback measures compositor cadence. It cannot establish application FPS, motion-to-photon latency or visual quality. Avoid other XR sessions while measuring.

A matched pass becoming a failure returns comparison exit status 1. Blocked, untested and mismatched cases remain inconclusive even if the command returns zero. A presentation rate drop over 5% or p95 interval rise over 10% calls for review. Repeat marginal results in reversed order before drawing conclusions. No performance threshold is a release gate yet.

## Tests

```sh
THRESHOLD_DESKTOP_ONLY=1 swift test --filter NativeOverrideCommandTests
/usr/bin/python3 -B Tests/test_regression.py
```

## Isolated graphics probes

Use the checkout CLI to test the current builds and the underlying release without activating another stack. Each invocation needs a fresh directory. Run serially in a logged-in desktop session.

```sh
for api in metal vulkan d3d11; do
    "$txr" dev probe "$api" --base --output "trial/base-$api"
    "$txr" dev probe "$api" --output "trial/current-$api"
    "$txr" dev compare "trial/base-$api" "trial/current-$api"
done
```

Each probe creates a private temporary launchd service, runtime directory and Metal XPC endpoint. The simulated display is 4000×2040. Client compositing is off. The probe submits 120 stereo frames with contrasting eye clears, requests session exit and verifies shutdown. D3D11 also checks that the bridge reported two DXMT swapchains. The launcher unloads the private agent on exit. The report records its temporary label for recovery if forcibly terminated. Neither the installed LaunchAgent nor a game prefix needs to change.

Requirements include Xcode tools and an arm64 Khronos SDK under /usr/local or --sdk-prefix. Vulkan uses Homebrew headers and loader in /opt/homebrew and the selected KosmicKrisp ICD. Win64 uses x86_64-w64-mingw32-gcc and dlltool on PATH, Rosetta and a disposable APFS clone of NotProton's CrossOver 26.3.0.39832 runner. Use --runner PATH for a matching CrossOver directory. The launcher stages the selected plugin's bridge and DXMT variants into the private runner and registers the OpenXR runtime only in its fresh prefix. This checks Win64 DXMT interop independently of Steam and game startup. It does not exercise Win32, FEX or UEVR.

The --base flag follows the underlying installed stack and original NotProton plugin, independently of any named snapshot. Check the component hashes and Monado tag before interpreting results. Keep the TXR selection stable while testing. Each report includes build, service and probe logs. Failed launches can also include wine.log or wineopenxr.log. The CPU timing covers the return from xrWaitFrame through xrEndFrame, including the eye clears. Vulkan waits for the graphics queue, Metal waits for command completion and D3D11 flushes. Compare like APIs only. No headset presentation, visual readback or tracking quality is measured.

## Frame-stepped session replay

The native Metal and Vulkan probes accept version 2, root-space PS VR2 session.jsonl files with both Sense controllers. The replay service is separate from the active service. The checkout helper still uses the selected native client, so the two binaries must share the same IPC build tag. The initial private service was built from the December 17 upstream source with the replay patch, before committing the patch. Its service hash distinguishes it from the installed build.

```sh
clip="$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl"
"$txr" dev probe metal --replay "$clip" --start 25 --seconds 2 --output replay/metal
"$txr" dev probe vulkan --replay "$clip" --start 25 --seconds 2 --output replay/vulkan
```

Use --mark 1 instead of --start to begin at a recorded checkpoint. Start defaults to the first sample. Use --replay-service PATH to override ~/Code/Builds/monado-replay/bin/monado-service. An independent run directory is required each time. Keep the recording and build fixed when comparing runs.

The probe advances a private shared index once per focused stereo submission. It samples 120 evenly spaced positions across the selected interval and includes additional input changes and marks. It reconstructs sparse input state from before the clip, blends positions and normalizes shortest-path quaternion blends. It holds the latest recorded eye offsets, FOV and control values. The recorded root is the replay stage. Dynamic stage recentering and gaze are outside this format. Missing or invalid tracked poses in sampled frames fail the run.

The remote driver exposes Index controllers. Square/cross map to A and triangle/circle to B. Squeeze clicks map to grip strength. Right stick clicks map to trackpad press as in the Alyx replay tool. The verifier queries OpenXR head, independent grip and aim poses, eye poses and FOV, trigger, squeeze, sticks, A and B. It accepts equivalent quaternion signs and rejects absolute component errors over 0.0002. The report contains input and observation hashes, sample count and worst error. Compare observedSHA256 between identical clips. expected.json and observations.json contain detailed local motion data. Review before sharing.

This exercises OpenXR input delivery through the service with a stereo clear workload. It does not launch games or compare rendered scenes. Wall time varies with the compositor. Frame submission timings include action queries and logging and are unsuitable for graphics benchmarking. The ordinary probes remain available without --replay.

Run replay unit tests with `/usr/bin/python3 -B Tests/test_session_replay.py`.

## Native Open Brush stereo replay

From the Threshold XR checkout, use the local helper with the matching private service. This is an automated drawing exercise. It opens an 800×450 Unity window and runs the XR compositor offscreen. Leave the window alone during playback. Close other Open Brush instances before starting.

```sh
txr="$PWD/.build/debug/threshold-xr-service"
clip="$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl"
"$txr" dev probe openbrush --replay "$clip" --start 25 --seconds 2 --output brush/a
"$txr" dev probe openbrush --replay "$clip" --start 25 --seconds 2 --output brush/b
"$txr" dev probe compare-openbrush brush/a brush/b
```

The default player is ~/Code/open-brush-macos-openxr-clean/Builds/OpenBrush.app. Supply --app for a different native OpenBrush.app. Use --replay-service to change the default private ~/Code/Builds/monado-replay-stereo/bin/monado-service. The latter is built from the local dev/session-replay-dec17 branch with the client-compatible 2b65a3187 build tag. It does not replace the installed service. The client and service must have matching IPC versions. Only the native Metal Open Brush player has been validated. The player runs in a fresh temporary home with audio disabled and the intro skipped. The runner terminates its own player after the final capture. This does not test normal in-game shutdown or saving a sketch.

The first checkpoint follows --warmup successful nonempty submissions (300 by default) at sample zero. The next two occur at the middle sample and final sample after five settling submissions. The cursor pauses for readback. Both eyes are read from the same composited frame before lens distortion. The selected clip includes a right trigger press. Inspect the final stroke and controller as well as the background. Cadence is tied to submissions, so a two-second clip can take much longer than two seconds to execute.

A successful run requires a complete sequence, six nonblank images with distinct eyes, and the player's standard drawing mode diagnostic. The report records application hashes, clip, sample indices via expected.json, submission counts and player diagnostics. The helper uses the current TXR native client and driver, so the pair is a repeatability check unless the stack has changed.

The comparison writes against-a.html and against-a.json in the second directory. Keep the source directories in place for the local image links. It checks clip, build, machine and settings compatibility and verifies the PPM hashes. Scores average SSIM per RGB channel over 8×8 tiles with partial edge tiles. Compare the PNG previews side by side. A small local defect can have little effect on a whole-image score. There is no automatic performance or visual pass threshold. The standalone player can report an x86-only USD plugin and an unsupported Intersection shader even when this drawing workload succeeds. See player.log and service.err for details.

Run the comparison tests with `/usr/bin/python3 -B Tests/test_openbrush.py`.

## Windows OpenVR gameplay replay

**Steam can change saved progress.** The Wine sandbox does not cover Steam's own process. On 18 December 2026 launching Cloud_1_01 changed the Talos player profile and Steam synced it to the cloud. Cloning the prefix and game does not isolate Steam Remote Storage. Talos now stops before launch unless explicitly permitted. Use a separate disposable Steam account with legitimate game access for these tests. The example runs only HL2 VR. Its previous replays showed no Steam Cloud uploads, but the sandbox has the same limitation.

Run Steam signed in with the selected title installed and initialized once through NotProton FEX. The probe uses the newest FEX runner that Steam has a NotProton tool for, the selected TXR plugin and the private simulator at ~/Code/Builds/monado-replay-games/bin/monado-service (Monado branch dev/session-replay-dec17, commit 11a75251d). The service needs its adjacent lib directory and an @executable_path/../lib rpath. The installed service is left alone. Run one game at a time for comparisons and expect a visible Wine window.

Before copying anything, the probe checks the runner, the game, its prefix, the private storage library and the Monado builds. The game's Monado client must come from the same build as the simulator. When the installed one doesn't, the probe uses a matching client from Threshold XR's saved packages and says so, and stops if there is none. `replayMonadoBuild` and `runnerBuild` in report.json record what ran. Rebuild the replay service from each Monado release to test the client that release ships.

```sh
txr=.build/debug/threshold-xr-service
clip="$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl"
game=hl2vr
warmup=120
for run in a b; do
    "$txr" dev probe "$game" --replay "$clip" --start 25 --seconds 2 \
      --height-offset 1.2 --warmup "$warmup" --isolate-on-failure \
      --output "captures/$game-$run" || break
done
"$txr" dev probe compare-game "captures/$game-a" "captures/$game-b"
```

Use a new output directory each time. The game is found through Steam's own list of libraries. Supply `--steamapps PATH` to use a particular one. Allow space in /private/tmp for the game, prefix and runner, especially across volumes. The helper copies the game and prefix, redirects the Steam library drive and stages the bridge, DXMT and Vulkan layer into a private runner. Only Earth VR receives the WinINet variant. A macOS sandbox profile denies the Wine process file writes under the real home and Steam library. Steam itself runs outside this profile and can record usage. Log files may contain Steam identifiers. Keep them private.

- Talos (552440) requires `--allow-steam-profile-writes` and uses Vulkan. Use `--warmup 600` for the courtyard reference. The default is Cloud_1_03. The optional `--talos-level Cloud_1_01` changes the world and may overwrite the saved level. Counting begins only after the engine reports starting simulation on that world. Loading the VR menu alone cannot pass.
- HL2 VR (658920) starts hl2.exe with the mod's DXVK arguments and loads half-life-000.sav. The log must show d1_trainstation_01 and lightmap loading. This fixture requires that specific local save. The cloned Wine VR registry advertises VK_KHR_surface, which DXVK already needs. An empty extension list caused this DXVK build to request an empty extension and fail Vulkan instance creation. This workaround is confined to the test prefix.

The recording supplies common poses and inputs. Its original game is unverified. The example adds 1.2 metres to all tracked poses because the initial recorded head height is 0.44 metres. Omit the adjustment for calibrated recordings. Gameplay, shader loading and animations still advance on game time. Verify scenes and camera alignment visually before interpreting differences. This does not test headset presentation, haptics or hardware timing.

Every completed run requires fresh graphics diagnostics, a scene signal, the expected checkpoint sequence and three nonblank, distinct stereo pairs. The report includes game build, command arguments, executable and component hashes and the HL2 save digest. Keep the game settings and Steam profile fixed between comparisons. The screenshot comparison accepts matching workloads across stack revisions. By default it reports scores without a threshold.

`--isolate-on-failure` reruns a failed gameplay or capture stage with the base Windows KK driver and base xrizer separately. It preserves the original failure status and reports whether the measured component hashes changed as expected. Setup failures and interrupts skip retries. For manual isolation of a completed run, use `--base-component kk` or `--base-component xrizer` with the same clip and a new output. Each substitution affects only the Wine process. The native compositor keeps its active driver. Confirm any apparent fix with repeats.

Run the fixture tests with `/usr/bin/python3 -B Tests/test_winegame.py`.



### Steam storage during replay

The FEX probes require a separate replay-only lsteamclient.so. On a machine with matching NotProton Wine build objects, create it once in a fresh directory with the following command.

```sh
/usr/bin/python3 scripts/private-storage/build-private-storage.py "$HOME/Code/Builds/txr-private-storage"
```

The build replaces 1,218 Remote Storage entry points and runs offline checks. The probe verifies both Windows DLL hashes and the Unix library hash before staging the copy. Synchronous flat-file operations use an empty temporary directory. Unsupported operations including asynchronous storage and publication fail locally. The probe compares Steam userdata before and after play, excluding remotecache.vdf. A changed digest stops retries. This detects some changes after the fact. Steam Auto-Cloud, the external Steam process and native Klepton remain outside this protection. Keep the Talos account restriction until verified with disposable data.

### Google Earth VR with Zink

Run the following from the TXR checkout with the private service and storage bridge above. Use a fresh output directory each time.

```sh
txr=.build/debug/threshold-xr-service
driver="$HOME/Code/Builds/txr-zink-replay"
(cd "$driver" && shasum -a 256 -c SHA256SUMS) || exit 1
"$txr" dev probe earth --earth-zink --earth-icd "$driver/driver.json" \
  --replay "$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl" \
  --start 25 --seconds 2 --height-offset 1.2 --warmup 480 --output captures/earth-a
```

Repeat with `--output captures/earth-b --baseline captures/earth-a`. The 4 KB FEX runner stages Zink and the Earth-specific WinINet variant locally. The private arm64 ICD applies to the game only. The simulator uses the selected native driver. See components.kk and driverSHA256 respectively. Omitting both Earth switches selects Wine OpenGL for diagnosis. Keep separate baselines.

Mesa branch `codex/kk-zink-viewport` includes c2857412c58 to handle vertex shaders without position stores and 3db0c984ef5 to enable typeless DXMT import for eligible color targets. The probe adds dxmt_gl_interop to MESA_KK_EXPERIMENTAL for Zink. The test requires positive Metal import and zero-copy swapchain logs and rejects CPU fallback. An upright image can still require a GPU flipping copy. Shader startup, terrain streaming and network state can vary. Inspect terrain and controllers across the six captures before using any similarity threshold.

### Native Alyx input replay

```sh
.build/debug/threshold-xr-service dev probe alyx-input \
  --replay "$HOME/Code/alyx-native/runs/alyx-20261212T130915Z/session/session.jsonl" \
  --start 10 --seconds 2 --output captures/alyx-input-a
```

This compiles a temporary instrumented copy of ~/Code/xrizer/tools/macos/vulkan_submit_probe.cpp. After 30 warm-up submissions, it checks every recorded head position against native OpenVR tracking within 2 mm and requires Vulkan submission without errors. It exercises native xrizer and KosmicKrisp. It bypasses Steam, Klepton, the game renderer and saves.

Run `/usr/bin/python3 -B Tests/test_private_replay.py` for the replay guard tests.

### Optional visual checks

Add `--baseline captures/hl2vr-a` to a new game probe to generate a comparison automatically. Adding `--min-ssim 0.999` flags any of the six views scoring below 0.999. This example is a local starting point based on a single HL2 repeat. It needs more independent samples before use as a release criterion. The animated Talos portal varied from 0.722 to 0.778 on identical builds.

With `--isolate-on-failure`, a low score on a Windows game triggers separate KK and xrizer runs against the same baseline. The original visual result remains in report.json, even when a retry improves it. Missing or incompatible evidence never triggers component retries. Standalone comparison can also check previously saved images without starting Steam or launching games.

```sh
"$txr" dev probe compare-game captures/hl2vr-a captures/hl2vr-b --min-ssim 0.999
```

A low score returns exit status 1 and identifies each affected eye and checkpoint in the comparison JSON. A completed capture remains usable for inspection. A standalone comparison with incompatible inputs returns status 2. Inspect the images before attributing any difference to a particular component.

### Google Earth performance measurements

Use the instrumented xrizer only for profiling. This build is local to ~/Code/Builds/earth-perf-20261218/instrumented. To rebuild, apply scripts/regression/xrizer-timing.patch to a disposable copy of xrizer at 89d306f, run `scripts/build-windows-docker.sh x86_64` and copy openvr_api.dll and bin/vrclient_x64.dll from target/docker/x86_64-pc-windows-gnu/release into the instrumented directory under openvr, retaining bin. The Windows DLL hash is recorded in components.xrizer. The diagnostic adds one log line per eye, which has a small CPU cost.

```sh
root="$HOME/Code/Builds/earth-perf-20261218"
.build/debug/threshold-xr-service dev probe earth \
  --replay "$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl" \
  --start 25 --seconds 2 --height-offset 1.2 --warmup 480 \
  --earth-timings "$root/instrumented" --earth-eye 2000x2040 \
  --earth-zink --earth-icd "$HOME/Code/Builds/txr-zink-replay/driver.json" \
  --output captures/zink-2000x2040
```

For Wine GL omit both Zink and ICD switches. Choose 896x1007, 1400x1428, 2000x2040 or 2800x2856. The smallest size uses a 1792x1007 simulated display, the others use 4000x2040 at 70%, 100% and 140%. Compare the two routes at matching sizes.

The performance object uses 200 consecutive intervals ending at stereo pairs 241 through 440 after focus. This holds the starting pose constant and excludes screenshot writes. FPS is the inverse mean interval. P95 and P99 use nearest rank. The measured endpoints are CPU returns from submitting right-eye copies. glFinishMs includes rendering still pending when xrizer synchronizes. Wine GL may block on readback and reports no explicit glFinish timing. The 60 Hz simulator cannot establish headset frame delivery. overBudget counts intervals strictly longer than each nominal period. Small pacing jitter around 16.67 ms can count as over budget. over25ms highlights longer delays.

For a separate diagnostic, add --earth-kk-profile to collect kk.jsonl. GPU encoder counters may change performance and timings overlap CPU spans. To test fixed MSAA foveation separately, add --earth-fdm. Check mappedPass and the driver log for actual mapped dimensions. Keep the single-sample path disabled because Earth exports its resolve image outside Vulkan. Use a fresh output directory each time.

To reproduce the full sequence, run the following from the checkout. It launches 12 private Earth runs one at a time and stops at the first failed probe. Steam remains outside the Wine sandbox. Allow several minutes and use a new output path.

```sh
scripts/regression/earth-sweep.zsh "$HOME/Code/Builds/earth-perf-20261218/instrumented" captures/earth-sweep
```

Review the performance block of each report.json, the measured eye size in player.log, the driver diagnostics in wineopenxr.log and the six-view HTML comparisons. The bridge can report a zero-copy swapchain even with CPU readback from OpenGL. Always check metalImport and cpuCopy as well.

### Earth pacing and multisample checks

The private service starts with its own environment. For the installed service on this Mac on 18 December 2026, the loaded LaunchAgent and its plist both set U_PACING_APP_USE_MIN_FRAME_PERIOD=1. Earlier simulator runs used the default of 0. Use an explicit choice when comparing captures.

* `--app-period adaptive` lets Monado choose an integer number of refresh periods from its CPU, draw and GPU estimates. This is the default policy of the replay service build.
* `--app-period minimum` always offers the compositor period. The pacer can still schedule the wake-up for a later refresh.
* `--early-wait` sets U_PACING_APP_IMMEDIATE_WAIT_FRAME_RETURN_BELOW_REFRESH=1 in that service only. This changes when the app wakes if its estimated work plus a half-millisecond margin exceeds the display period. It can increase power use. Check for discarded or reused frames and timing stability before considering a headset trial.
* `--pacing-trace` saves the service CSVs. Earth runs with at least 480 warm-up frames summarise Monado client frames 241–440. The predicted period and scheduled delay come from predict events. Frame reuse comes from the client frame map. xrizer's 200 intervals after focus are a separate sample window. These indices need not line up exactly.
* `--earth-msaa 0|1|2|4` passes a sample request to Earth and enables KK counters. Inspect stereoColorAttachments in report.json. sampleRequestMatched compares the highest observed full-size color sample count against the requested value (0 means single-sample). A successful launch alone does not establish a change. Full-size resolve surfaces can remain single-sample with MSAA active.

Run the following from the development checkout, with the same simulator, storage and driver prerequisites as the Earth performance sweep.

```zsh
set -e
root="$HOME/Code/Builds/earth-perf-20261218"
txr=.build/debug/threshold-xr-service
common=(dev probe earth --replay "$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl"
  --start 25 --seconds 2 --height-offset 1.2 --warmup 480 --earth-eye 2000x2040
  --earth-timings "$root/instrumented" --pacing-trace --earth-zink
  --earth-icd "$HOME/Code/Builds/txr-zink-replay/driver.json")
"$txr" "${common[@]}" --app-period adaptive --output captures/earth-adaptive
"$txr" "${common[@]}" --app-period minimum --output captures/earth-minimum
"$txr" "${common[@]}" --app-period minimum --early-wait \
  --baseline captures/earth-minimum --output captures/earth-early
```

For GPU queue synchronisation, xrizer currently calls glFinish before the DXMT copy. The WGL texture export returns a Metal object and format metadata only. A future versioned export needs to flush the producing batch and carry an event and its exact signalled value. Zink's zink_batch.c signals screen->sem with batch_id. KK can export a Metal shared event, and DXMT can import it as a D3D11 fence for ID3D11DeviceContext4::Wait. Protect the reverse direction too. Earth reuses the same GL texture, so a new write must wait until DXMT has finished reading it. Retain the current blocking fallback until a delayed-producer and delayed-consumer test verifies both directions and resource lifetime.

### HL2 VR pacing with compositor timing

Keep queue depth, the present-to-display offset and the adaptive application margin unchanged. Run the same Steam-isolated HL2 VR fixture with the following command in the development checkout. Use a new output directory for each run.

```sh
.build/debug/threshold-xr-service dev probe hl2vr \
  --replay "$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl" \
  --start 25 --seconds 2 --height-offset 1.2 --warmup 120 \
  --app-period minimum --pacing-trace --replay-hz 90 --replay-comp-ms 3 \
  --output captures/hl2-90-control
```

Repeat with --early-wait. Compare both modes again with --replay-comp-ms 5 to reserve extra compositor time. The minimum is a floor. The debug compositor also uses a fraction of the period. Check comp_time in service.err. --replay-hz selects the remote device fallback refresh (60, 90 or 120) and the probe checks the logged period. This does not change physical display settings.

For HL2 VR and explicitly permitted Talos replays of at least 157 samples with --pacing-trace, motionPacing uses client frames 11 through 70 after each of the first two stereo captures. This avoids capture stalls and startup. FPS is the inverse mean Monado prediction interval. Check distinctClientFrames and reused separately. wakeToPredictedDisplayMedianMs measures scheduled wake to the first mapped system display prediction. It does not measure actual display latency.

The debug target supplies GPU duration without calibrated completion timestamps. optimisticSlackP05Ms uses the fifth percentile of desired presentation time minus CPU queue submission start minus compositor GPU duration. Actual GPU queue delay can consume additional time. A negative result flags a tight target, not a measured missed refresh. Confirm on hardware using physical present feedback, fresh-frame cadence, frame age, head motion and gaze. Preserve the Talos disposable account requirement.

### Fixed and simulated gaze in KK game replays

The opt-in `--replay-foveation fixed` and `--replay-foveation sweep` modes use the private remote simulator. Omit the flag for the normal unfoveated replay. Both modes select `~/Code/Builds/monado-replay-gaze/bin/monado-service` unless overridden. The macOS service on the local Monado branch `codex/replay-simulated-gaze` at `1e110627d` adds the sweep to the existing private game service. Keep the matching client IPC build tag and adjacent Vulkan library described above. To hold the binary constant in an unfoveated comparison, select that same service explicitly.

```sh
for mode in fixed sweep; do
  .build/debug/threshold-xr-service dev probe hl2vr \
    --replay "$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl" \
    --start 25 --seconds 2 --height-offset 1.2 --warmup 120 \
    --replay-hz 90 --replay-comp-ms 5 --app-period minimum --pacing-trace \
    --replay-foveation "$mode" --output "captures/hl2-$mode"
done
```

The sweep repeats every 120 replay samples. Relative to the recorded head it uses about ±16° yaw and ±8° pitch at twice the yaw frequency. It holds still during warm-up and at the last sample. Replaying the same clip repeats the same inputs independently of frame rate. The angular provider filters and quantises the inputs, so exact map counts may vary. No recorded eye data or live eye tracker is needed.

The game gets Monado's angular profile (0.3 peripheral rate, 12° core and 27° transition), KK automatic implicit foveation and the game-specific option. HL2 VR enables first-pass frame discard. Talos uses single-sample targets and retains its existing disposable-account requirement. Only HL2 VR has been verified end to end. The separate Earth fixed-FDM path is unchanged.

Inspect `replayFoveation` and `foveationEvidence` in report.json. KK logging starts when the first stereo capture appears. The probe requires an attached image profile, runtime profiles received by KK and mapped passes. It rejects a stationary sweep, a moving fixed map or conflicting map serials within a logged frame. The driver limits tracing to 20,000 lines. A true `traceLimitReached` means the evidence may cover only part of the clip. This is an instrumented simulator test. Measure physical presentation separately.
