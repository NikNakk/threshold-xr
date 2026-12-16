# Shared stack consolidation

## Baseline on 12 December 2026

At initial capture the activation journal and launch selection agreed on `stack-experimental-20261211`
with Monado `v25.1.0-2850-gdf7bf6d9c`. There was no pending recovery. The previous
receipt names local stack `c19546bc34ae…`. The newer manifest ending in
`20261211-2` changes Monado and was not activated. No Stable build was qualified.

The private machine snapshot includes separate staged and unstaged patches, archives of untracked files,
nine installed stack manifests, fifteen local stack records, five existing named
pins, the selection, activation journal, profiles, installed payloads, Windows
compositions and descriptor copies. It excludes ignored checkout builds and game
data. Keep it private. These are recovery materials with machine-specific paths.
Use the application's rollback action for a live switch.

| Checkout | HEAD | Existing work at capture |
| --- | --- | --- |
| Threshold XR | 168fd5a1af29 | 22 modified, 9 untracked |
| threshold-runtime | bb61296780a9 | 2 untracked profiles |
| threshold-wine-xr | 9b4b33006761 | clean |
| threshold-foveation | 7265ebc54f75 | clean |
| SwiftXR | 186a12b40c9f | clean |
| dxmt | e44744c6b7ec | clean |
| mesa-fork | c8d3ee158222 | 8 staged, 4 of those also unstaged |
| Klepton | 767ed4a96c02 | clean |
| monado-2 | a7af8f4f1820 | clean |
| threshold-depth-project | 236ac8c5f2bb | 9 modified |

## Installed dependency graph

The [baseline manifest](../release/stacks/stack-experimental-20261211.json) pins seven
releases. All seven manifest hashes and 660 installation entries checked out.
The Windows descriptors refer to composition directory `7d9fafbc2917…`, whose
44 listed files matched their hashes. The table uses installed build inputs where
available. A local checkout may have advanced since a release was built.

| Consumer | Source and specific inputs |
| --- | --- |
| Linux and Android hosts | threshold-runtime 29b9ba0dfd75 embeds Klepton 6765b097c972, patch SHA-256 7528d7e2c97d05e8f67640b0a7196f602c42ce7f1a682a9f0865f8be7dc1214e and OpenXR SDK f2448a8797c8. The separately published Klepton 1f01e032d0b2 cannot update those hosts. The installed release lacks a separate digest for linux/klepton-patches. New builds record it below. |
| Service and clients | Monado df7bf6d9cb69 uses OpenXR SDK f2448a8797c8 and threshold-foveation 7265ebc54f75. |
| Vulkan and GLES | Mesa c8d3ee158222 supplies KosmicKrisp and Zink. macOS arm64 records Vulkan loader 1.4.363.0, x86_64 records fa218055ff49. Both record the same foveation revision as Monado. |
| Windows graphics | DXMT 9e55a0d52f23 records LLVM 8dfdcc7b7bf6 and the same foveation revision. Wine bridge 9b4b33006761 was built against DXMT 8af1b577d3c5, Wine 782583c1bae4, OpenXR SDK f2448a8797c8 and Vulkan headers 19725e4d4808. The next bridge build uses the tested DXMT revision described below. |
| OpenVR | xrizer 5547d66458d7 supplies the macOS and Windows adapters. |
| Threshold Home | SwiftXR is a build input outside the stack manifest. The test build used the sibling checkout and system OpenXR loader. Depth reprojection remains opt-in and was not enabled. |

## Checks and boundaries

Before edits, full Swift tests passed (354 passed, three optional XCTest skips).
Python passed 35 package, 28 release, 50 catalogue, 18 Steam bridge and 25 runtime
tests. After edits, Swift passed 356 with the same skips and runtime passed 30.
Skipped checks require live GitHub installation, a paired development bundle
and runtime, or a downloaded WineKit artifact.

The installed runner's read-only `--list --json` resolved Alyx, Open Blocks,
Open Brush, Source VR and two imported Quest profiles without missing components.
There were no local app overrides. This checks file availability only. The next
qualification run needs native OpenXR, Home, Linux, Android, Windows OpenXR and
OpenVR, Vulkan/OpenGL, UEVR and an ordinary Steam game. Record first frame,
median and p95 CPU/GPU times, missed frames, memory, input, tracking, image
quality, shutdown and relaunch separately for simulator and headset.

## Guest preflight and build inputs

Desktop and Home refresh the selected profile before launching and reject a change
of profile file under the same ID. Applications and preflight logs show the resolved
paths when the runner supplies them. The new runner shares `dependency_resolution`
between JSON listings, dry runs and `run.json`. Check each component's source for
local builds and overrides, and compare the invoked runner with the selected one.

The staged arm64 Linux and Android hosts use Klepton `1f01e032d0b2`. Both Klepton
revisions have runtime tree `693b70cb3eb7bad669c8642b6e51fd92cc22bbd9`.
After patching, the differences were confined to workflows and release scripts.
The build verifies patch hashes before applying them. Its `build-provenance.json`
records source modes, commits, the primary patch digest and Linux patch tree
SHA-256 `7d50d20503cc1682a16452f6a5c205a72b9c1d24a1d7a7352c7afdadd6ff189c`.

Run the staged runner against a copy of the profile catalogue and a candidate
selection without switching stacks. Supply the three paths as environment variables.

```sh
THRESHOLD_PROFILES="$PROFILE_COPY" "$RUNNER" --stack "$SELECTION" --check-all --json
```

At baseline, five of six profiles passed. The report matched six individual dry
runs. The original Alyx profile required `XRT_MACOS_WSI_PASSTHROUGH=0` while
the service used `1`. The shared driver replaces only the legacy workspace ICD
default. See the later hardware results below for the profile change.

## Prepared Windows profiles and recovery

A prepared Windows Steam or Steam Play profile can travel with a compatible
native selection. Activation verifies its integration, file inventory and Monado
tag under the lock. Package selection publishes the combined document atomically.
See [shared packages](shared-packages.md) for detaching a route without removing
the runner. The managed NotProton plugin has separate descriptors. Fixture tests
cover interrupted publication between descriptor writes, failed service restart,
rollback, recovery with a fresh activation manager and release of unused package pins.

The bridge's DXMT header comparison found added Context1 and Context2 interfaces
and scene sizes. Existing declarations matched. Standalone Windows Steam preparation
now bundles the foveation library required by Winemetal before hashing the runtime.
The captured x86_64 DXMT files passed signature, inventory and selection checks
in a temporary Wine fixture. The local NotProton reader accepted both descriptors.

The first recovery test run passed 367 Swift and 223 Python tests with three optional Swift
skips. The original Git heads, indexes and archived untracked files matched the
baseline. The active selection, receipt, local state, six profiles, both descriptors
and all 704 installed entries also matched.

## Offscreen qualification on 12 December 2026

These checks used separate simulator sockets, Metal endpoints, guest data and a
private Wine clone. The installed LaunchAgent and selected stack stayed in place.
The private baseline's `wave4/results.json` links run names to measurements.
The diagnostic runs include compositor tracing. Use them for functional checks,
not headset latency or performance comparisons.

| Route | Evidence |
| --- | --- |
| Native OpenXR | Six runs of 120 stereo submissions before and after the guest and Windows checks. Per-run median CPU submission time ranged from 1.82 to 2.19 ms and p95 from 1.97 to 2.31 ms. |
| Linux | Both hosts loaded libz, libtier0 and libengine2 in constrained probe mode. All 11 import reports per host had zero unresolved symbols. This probe did not start the game. |
| Android | Open Blocks reached a focused session on both hosts. In installed, rebuilt, rebuilt, installed order, Monado recorded 115, 114, 114 and 114 successful single-layer commits over 120 Unity callbacks per run. Pixel content remains unverified. |
| Windows D3D11 | The DXMT probe passed zero-copy texture, bidirectional pixel, shared-event and rate-map removal checks. Two OpenXR runs verified every runtime-owned 2D and array image slice by Metal readback. |
| Windows Vulkan | Both OpenXR Vulkan bindings passed one- and two-layer pixel, release fence and call ordering checks with the Metal interop layer and KosmicKrisp. |
| Windows OpenVR | xrizer completed the backend transition and eight stereo submissions after registering the runtime inside the private Wine prefix. The Windows loader ignored the environment-only override. |
| Shared foveation | All six CTest cases passed on each of arm64 and x86_64. Both native bridge texture tests and the fence test passed. Live gaze quality remains unverified. |

The bridge release input now pins DXMT `9e55a0d52f23`. The test build used its
interop header, captured DXMT binaries, local Wine SDK and pinned OpenXR SDK.
This was a local build. The initial generator warnings are addressed below.
The 50 Wine launch and release tests passed after changing the pin.

Full Alyx startup against `stack-experimental-20261211` (`monado/ci-df7bf6d9cb69`)
subsequently exposed a release-packaging bug missed by the constrained probe:
`release/package.py` copied Homebrew’s symlinked `libvulkan.1.4.363.dylib` beside
the staged `libvulkan.1.dylib`, causing `dyld` to load two Vulkan loaders into
`alyx_host` and `xrizer` to abort. `release/package.py` now reuses hash-matched
staged libraries under their client-facing name (synced to `monado-2`
`codex/threshold-release-xcode27` commit `e52cd162c`). The same run confirmed
that Monado `df7bf6d9cb69` predates graphics-compositor WSI passthrough
(`0a03020e1`, present in `30c02c11c` / `a7af8f4f1`).

## Hardware and recovery follow-up on 12 December 2026

The initial PS VR2 smoke run used the baseline Monado build and a temporary
service. Both eyes received the same muted blue for 120 stereo submissions.
The physical display switched to 90 Hz and all 120 client commits succeeded.
CPU submission time was 3.26 ms median and 7.66 ms p95. The 125 compositor GPU
samples measured 1.64 ms median and 2.63 ms p95. The service exited cleanly.
The display returned to sleep at 120 Hz. These timings cover different stages.
They do not establish perceived quality, displayed-frame counts or gaze accuracy.

The subsequent [12 December stack](../release/stacks/stack-experimental-20261212.json)
was already active when work resumed. Its journal agreed with the selection.
All 658 component entries and 44 NotProton files verified. Monado `e52cd162c`
includes both the loader packaging fix and the graphics compositor change.
Three existing PS VR2 Alyx runs with WSI passthrough enabled reached FOCUSED,
recorded 1,008, 3,530 and 1,610 GPU samples respectively and exited the guest
cleanly after SIGINT. The launcher recorded 130. These runs used the published
host and a test copy of the profile, not the staged Klepton rebuild.

The new source profile mirrors passthrough without requiring zero. A copy of
the six-profile catalogue with that one change passed all six checks on
the active stack. Existing saved profiles retain their explicit requirements.

The [second 12 December manifest](../release/stacks/stack-experimental-20261212-2.json)
advances Monado to `e7c65beed052`. The clean-install test downloaded and verified
its seven releases in a temporary home. It applied and removed both staged host
overrides, reopened the journal, rolled back, reactivated from cache and rolled
back again. User data survived. The test simulates launchd and leaves the live
stack alone. The earlier 11 December manifest also passed the clean rehearsal.

Run this opt-in test from the desktop repository. Set `THRESHOLD_TEST_HOST_BIN`
to a directory containing both rebuilt executables to include override checks.

```sh
THRESHOLD_TEST_INSTALL_STACK="$PWD/release/stacks/stack-experimental-20261212-2.json" \
  swift test --filter StackActivationTests.cleanPublishedInstallAndRollback
```

Cached activation now compares installed contents, executable bits and link
targets with the recorded inventory. Curated setup rechecks older installations
against pinned archives when an inventory is missing. A damaged cache fails
before service installation. The regression run passed 372 Swift and 224 Python
tests. Two optional Swift tests require separate WineKit and paired Steam inputs.

The Windows generator wrapper now handles `double` and `XrCameraImageIdBD`.
Generation with the pinned SDK emitted no warnings and all five generated files
matched the tested build byte for byte. The upstream generator remains unchanged.
The OpenXR and OpenVR launch tests check the exact ActiveRuntime registry command
and Wine prefix. NotProton's feature staging tests passed for matching, changed
and disabled runtime registration.

## Remaining qualification and release sequence

1. Reconcile the rebuilt runtime and Wine bridge with the latest Monado pin.
   The two 12 December manifests still select the earlier runtime and bridge.
   Keep the calibration, local override, guest, Windows and packaging changes
   reviewable separately.
2. Qualify the combined candidate on hardware with Home, Alyx, Android,
   Windows games, OpenGL, UEVR and ordinary Steam. Check input, image quality,
   frame timing, actual service recovery and relaunch on a disposable installation.
3. Require the full application matrix and headset evidence before Stable
   promotion. Keep Experimental independently installable. Gate depth and
   further foveation changes on comparable results.

CrossOver, NotProton and Windows UEVR remain external dependencies.
