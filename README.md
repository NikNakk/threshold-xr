# Threshold XR

Threshold XR is a native macOS app for managing an OpenXR setup on Apple Silicon Macs: the Monado runtime, xrizer, DXMT, KosmicKrisp, Wine, the native Alyx and Quest hosts, and Threshold Home.

It is an ordinary desktop app. It opens and works with no headset connected. It manages Monado through Monado's existing per-user LaunchAgent. Quitting Threshold XR leaves Monado running, and OpenXR applications started from Finder, the Dock or a terminal keep working without it.

| Name | What it is |
| --- | --- |
| **Threshold XR** | This desktop app: release installer, configuration manager and launcher. |
| **Threshold Home** | The optional immersive environment in the headset. Its source is in [`ThresholdHome/`](ThresholdHome/README.md) (imported from SwiftXR Shell with its history); it is still built and installed as `SwiftXR Shell.app`. |
| **Threshold Agent** | An optional background component. It is not needed yet; see [the design document](docs/design.md#threshold-agent). |
| **SwiftXR** | The existing Swift XR framework. This project does not depend on it or change it. |
| **Monado** | The OpenXR runtime. It stays usable on its own. |

## Milestone 1 features

- **Home**: four separate status checks, each with its own card:
  - Installation
  - Service
  - Runtime (ready means listening for applications)
  - Headset

  Also on Home: Start, Stop and Restart for Monado's LaunchAgent (plus Load when it is unloaded), the system and login-session OpenXR registration (read-only), and a button to open Threshold Home.
- **Set Up**: a checklist that installs and activates the recommended stack (a tested set of component releases published from this repository), checks the Monado service, OpenXR registration and headset, and, if you want Windows games, Rosetta, CrossOver, NotProton and the Windows plugin. It opens at launch when something required is missing. See [design §5.9](docs/design.md#59-curated-stacks-and-first-run-setup-proposed-6-december-2026).
- **Components**: detects each component and shows its version, location, the files it found, its source checkout (branch and commit) and how each path was found. Enable **Show developer options** in Settings → Stacks, then open **Developer → Local Build Overrides** in Components. Select compiled macOS and Windows components individually or scan a build folder. Use **Restore** for an individual component or **Restore All** for both tabs, then **Apply Changes**.
- **Settings**: 11 real Monado options and 4 app preferences. Each setting records its type, valid values, default, owner, whether it applies live or needs a service reload, and whether it is advanced or developer-only.
- **Monado's last run**: Home shows problems from the latest run in Monado's service log (for example a compositor that could not set the display's refresh rate, or a USB interface it could not claim), and a launch notes any problem Monado logged while it ran.
- **Headset**: PS VR2 USB presence, Monado devices and clients, and [headset audio routing, volume, and mute](docs/headset-audio.md).
- **Diagnostics**: the service's log, the app's activity log, the full OpenXR runtime search order, the client-environment variables, the environment of the loaded service, and a copyable report.
- **Applications (direct launch)**: starts apps from the shared application list (Threshold Home's `apps.json`, threshold-runtime's applications, supported Mac games and macOS Steam's installed VR games, including games set up with UEVR through NotProton or with Black Mesa VR, the same list Home shows) straight into the headset, without Threshold Home. The sidebar lists each source under Applications; choose one to show only its applications.
  - `.app` bundles open through Launch Services; executables and scripts run with their output logged to `~/Library/Logs/Threshold XR/Launches/<app>/`.
  - Each launch is followed through *Starting*, *Running*, *Connected* (a new Monado connection appears), *In headset* (Monado reports the matching client's session as visible or active), then *Ended*, *Crashed* (crash signal or a new macOS crash report) or *Failed*.
  - Stop sends a normal quit and forces it after 3 s.
  - A preflight check blocks missing or non-executable targets and duplicate launches, and warns when Monado cannot start on demand or is not the session runtime.
  - Threshold XR never sets Monado's primary or focused client: if Threshold Home is running, its existing hand-over does that.
  - Launched apps keep running if Threshold XR quits.
  - **Import Quest APK…** inspects the APK's package, version, engine, architecture and XR libraries, then presents the runtime adapter's preparation requirements. ARM64 Unity OpenXR APKs use the shared Unity adapter. The hash-pinned SourceVR 0.1.28 release uses the native adapter with a campaign selector and retail Half-Life 2/Portal content folders. Unsupported engines and SourceVR releases show a specific explanation. Inspection needs Python 3; preparation also needs Java and `apktool`, with setup guidance shown when apktool is missing. Threshold XR keeps the APK and preparation receipt in `~/Library/Application Support/Threshold XR/QuestApps/`, publishes the generated profile into `THRESHOLD_PROFILES` (default: the runtime checkout's `profiles/`), and reloads the apps list. SourceVR links retail content, so keep those folders available. Preparation does not establish headset compatibility.
  - Quest engine rules, pins, staging and launch defaults live behind threshold-runtime's `android/tools/quest_import.py` JSON interface. Pins identify the APK bytes; a separate preparation receipt records the adapter and content inputs; the existing runtime profile format remains compatible. Failed preparation does not publish a profile.
  - [Mac games](docs/native-games.md), with the optional native games package: some Unreal Engine 4 games from Steam, opened in the headset, with a **Settings…** page for what their headset menu offers.
  - **Add Application…** and **Edit…** provide forms for manual applications and runtime profiles, including name, icon, OpenXR client name, arguments and environment. Runtime dependency paths and advanced guest/profile settings are editable; saves preserve other profile fields and reject files changed since the editor opened. Both Threshold XR and Threshold Home read the resulting catalog. Steam entries offer **Manage in Steam**.

## Data folder

Threshold XR keeps its data in `~/Library/Application Support/Threshold XR`: installed components and stacks, local packages, managed NotProton compositions, Quest imports, user profiles and backups. Older tools also used `ThresholdXR` (no space). At startup Threshold XR moves anything left there into the one folder and leaves `ThresholdXR` as a symlink to it, so paths recorded under the old name (Quest receipts, NotProton plugin descriptors, launch stacks) keep working.

## Build and run

You need Apple Silicon, macOS 14 or later, and Xcode 16 or later (Swift 6). There are no third-party dependencies.

```bash
swift build
swift test
swift run threshold-xr
```

The package also builds Threshold Home (`swiftxr-shell`). Threshold Home needs the Khronos OpenXR loader in `/usr/local/lib` and SwiftXR: the local checkout at `SWIFTXR_PATH` (default `~/Code/SwiftXR`) when present, otherwise SwiftXR's `swiftxr-video-player-poc` branch on GitHub. Threshold XR itself needs neither; build it alone with `swift build --product threshold-xr`.

To install Threshold Home (as `SwiftXR Shell.app` in `/Applications`, or a folder you name):

```bash
ThresholdHome/scripts/make-app.zsh
```

To build `Threshold XR.app` (into `./build` by default):

```bash
scripts/make-app.zsh
```

```bash
open "build/Threshold XR.app"
```

To build it straight into `/Applications` instead:

```bash
scripts/make-app.zsh /Applications
```

The script signs with your single Apple Development identity if you have one, otherwise ad hoc. Set `SIGN_IDENTITY` or `BUNDLE_ID` to override either. It follows the same conventions as SwiftXR Shell's `scripts/make-app.zsh`.

Threshold XR and Threshold Home share SwiftXR Shell's headset artwork (`Resources/AppIcon.png` and `ThresholdHome/Resources/AppIcon.png`); `make-app.zsh` turns the 1024px PNG into the app's `.icns`.

To render every screen to PNG without a display session or Screen Recording permission (a developer aid):

```bash
.build/debug/threshold-xr --snapshot /tmp/threshold-shots --appearance dark
```

## Architecture

```text
Threshold XR.app (SwiftUI)       Sources/ThresholdXR
  AppModel: schedules work, publishes state; no business logic
        │
ThresholdCore (library)          Sources/ThresholdCore
  Launch/       launch targets, preflight, launchers (bundle/executable),
                launch coordinator, crash-report finder
  Monado/       LaunchAgent model + writer, launchctl control, OpenXR
                registration, installation discovery, libproc socket
                inspection, read-only libmonado (dlopen), status aggregation
  Components/   component models, read-only discovery, Alyx play-profile reader
  Settings/     descriptors with metadata, catalog, stores
  Headset/      passive IOKit USB enumeration
  Home/         Threshold Home (SwiftXR Shell) apps.json reader
  Support/      command runner, discovery context, file probes, git reader
        │
Existing infrastructure, used as it is:
  ~/Library/LaunchAgents/org.freedesktop.monado.service.plist   (launchd, on-demand Mach service)
  ~/Library/LaunchAgents/org.freedesktop.monado.client-environment.plist
  <prefix>/bin/monado-service, lib/libmonado.dylib, share/openxr/1/openxr_monado.json
  ~/.config/openxr/1/active_runtime.json                        (per-user registration, changed only on request)
  /usr/local/share/openxr/1/active_runtime.json                 (system registration, changed only on request)
```

ThresholdCore has no UI code and no link-time XR dependencies, so Threshold Home or an agent can reuse it later. External effects all go through injectable protocols: `CommandRunning`, `ProcessSocketInspecting`, `USBDeviceEnumerating` and `RuntimeQuerying`. That keeps discovery and service control testable without launchd or a headset.

### Key decisions (details in [docs/design.md](docs/design.md))

1. **The LaunchAgent is the source of truth for Monado.** Discovery takes the installed prefix from the agent's program path, with no fixed development paths. Monado settings stay in the agent's `EnvironmentVariables`, which `monado-service-xpc-control install` and Monado's local-preferences script already preserve. Threshold XR keeps no copy of them. Writes change only the edited variables, keep every other key, and save a timestamped backup to `~/Library/Application Support/Threshold XR/Backups/LaunchAgents/` first.
2. **Readiness is checked passively.** If libmonado connects while Monado's socket is missing, launchd starts the service through XPC and it claims the headset. And whenever a client disconnects and leaves zero clients, the service's idle-exit timer starts (`ipc_server_per_client_thread.c`). So a naive probe would either start Monado or stop it. Instead, Threshold XR reads `monado-service`'s file table with `libproc` to see whether it is listening on `~/Library/Caches/monado/monado_comp_ipc` and how many connections it has. It only connects through libmonado when another client is already connected, or when you ask and confirm the warning.
3. **Service control uses `launchctl` in the user domain only**, so it never needs admin rights:
   - Start: `kickstart`
   - Stop: `kill SIGTERM`, then wait; Force Stop (SIGKILL) is offered only if that times out
   - Restart: `kickstart -k`
   - Load: `bootstrap`, retried on EIO the same way Monado's helper does it
   - Reload: `bootout` then `bootstrap`

   Starting asks for confirmation, because a manually started service keeps the headset until it is stopped.
4. **System OpenXR registration changes only on request.** An explicit stack activation switches the per-user client-environment agent and its session `XR_RUNTIME_JSON`. On the Home page, **Use Threshold XR's Monado for All Apps…** links the OpenXR registration to a manifest that Threshold XR then keeps in step with its Monado: for your account in `~/.config/openxr/1` with no password, or system-wide in `/usr/local/share/openxr/1` with an administrator password. Diagnostics shows both registrations and the loader's search order.
5. **The installed binaries define what is real.** The Monado build tag is read from `monado-service`. Each setting's variable is checked against the binary's strings. Wine's x86_64 Monado client is compared with the service's build tag, because a mismatch makes Windows XR applications fail to connect.
6. **Development builds come from their own records.** KosmicKrisp, the native xrizer library and the Alyx host are taken from `alyx-native/run-alyx-profile`'s `CURRENT_PLAY` list, not guessed from the many builds in the workspace.

## Tests

Threshold Home's own 61 tests run in the same `swift test`; see [its README](ThresholdHome/README.md) for its hardware tests.


`swift test` runs 76 tests in 16 suites:

- launchctl output parsing and service actions (fake runner): start, restart, stop with wait and timeout, not-loaded errors, load retry, reload order
- the runtime-query safety policy and status aggregation (installed, service, runtime and headset kept separate)
- installation discovery from a LaunchAgent, overrides, and socket location
- OpenXR registration through symlinks, and session overrides
- component discovery in a temporary home: play-profile builds, DXMT inside Wine, KosmicKrisp with a missing library, the Wine/Monado tag mismatch warning
- real `libproc` inspection of a listening and connected Unix socket
- setting validation and encoding, LaunchAgent writes (backup, preserved keys, rejected invalid values), app preferences
- direct launch with real child processes: logged output and environment, clean exit, non-zero exit, crash signal, crash report, stop, forced stop of a process that ignores SIGTERM, start failure, duplicate launches, and Connected/In headset tracking from Monado status

## Live service check (7 November 2026)

With your approval, Start, Restart and Stop were run through `MonadoController` against the installed service, with no headset attached:

| Step | Result |
| --- | --- |
| Before | Service idle, runtime stopped; no connection attempted |
| Start (`kickstart`) | Running (pid 22791). Runtime *starting* until about 1.5 s, then *ready* (listening on `~/Library/Caches/monado/monado_comp_ipc`, 0 connections) |
| Automatic query | Skipped as designed: no clients, and idle exit is on |
| Restart (`kickstart -k`) | New pid 22818, ready within 2 s |
| Stop (`kill SIGTERM` + wait) | Exited cleanly (`Server exiting: '0'`); launchd reports `not running` |
| LaunchAgent plist | Byte-identical before and after (SHA-1 checked) |

The check also found a brief moment while launchd tears the job down when `launchctl print` gives no `state` line. That is now reported as idle, and a test covers it.

## PS VR2 hardware check (30 November 2026)

With the PS VR2 attached, Monado `v25.1.0-2746-g4bdc82e50` detected the 4000 × 2040 headset display. The IPC socket appeared after 0.33 s on Start and 10.85 s on Restart. Stop returned the service to idle, and the LaunchAgent checksum matched before and after the check.

Open Brush started Monado on demand. Monado reported the PS VR2 HMD and an active, visible Open Brush session after 7.45 s. The app exited and Monado was idle 12.51 s after the stop request.

Threshold's Steam launcher found and started Google Earth VR and The Talos Principle VR from the external Steam library. Both game processes were detected and stopped, while Monado remained idle throughout the launch attempts. Steam VR presentation remains open for both titles.

## Limitations

- Desktop CI builds and tests the desktop app only. Both apps build from a clean checkout using SwiftXR's public `swiftxr-video-player-poc` branch (checked with `SWIFTXR_PATH` pointing elsewhere), but CI does not build Threshold Home yet.

- Installing components and editing the app catalog are deferred; see the design document.
- Direct launch was verified on hardware on 7 November 2026 (headset connected, not worn) with Open Brush on Monado `v25.1.0-2488-gb870ce571`: *Running* → *Connected* (on-demand activation) → Open Brush's client identified by name → *In headset* after about 18 s (primary, active, visible, focused) → stopped cleanly, with Monado idling out afterwards. An Alyx launch has not been tried yet.
- Alyx's `play` profile uses the installed Monado service (since alyx-native `3b9cace`), so Alyx launches can reach *Connected*. xrizer reports the host executable's name (`alyx_host`) to Monado, so *In headset* needs the catalog entry's `openXRApplicationName` to be `alyx_host`. Other Alyx profiles (`play-recorded`, comparisons, replays) still start their own temporary Monado and will never show *Connected*.
- The headset check is passive: USB presence (Sony `054C:0CDE`, from Monado's psvr2 driver) plus Monado's head device when a query is safe. The PS VR2 display connection is not checked separately.
- The OpenXR loader does not record its own version, so the OpenXR-SDK checkout's version is shown instead and labelled as such.

## Dependency release installation

### Windows VR games in Steam

NotProton with the Threshold XR plugin is the preferred setup for Windows VR
games from macOS Steam. Install NotProton separately and use its setup flow to
configure Steam and a compatible CrossOver Rosetta runner. NotProton owns the Steam
compatibility layer, runner and game prefixes. [NotProton installation](https://github.com/NotProtonNot/NotProton)

In Threshold XR, open **Applications → Steam → Set Up Windows Games… → Customize…**.
Register each component from an installed release or an external component folder,
select the versions and a NotProton Rosetta tool, then choose **Build and Install**.
Use **Build** to prepare a composition for **Components → More → Roll Back or Switch Stack…**.
The app still accepts an existing composition through **Import Composition…**.
See [Windows component layouts](docs/notproton-components.md) for external builds.

The default composition targets CrossOver 26.3 build `26.3.0.39832` and Steam's
`notproton-26.3` tool. Follow `docs/notproton.md` in that checkout for other runner
builds, Vulkan, OpenVR and the NotProton features each option requires. With
NotProton 1.2.8, prepare without `--variants-field` or plugin-managed UEVR.
OpenVR through xrizer also needs NotProton's Windows `VR_OVERRIDE` fix.

After installation, restart Steam. In the game's **Properties → Compatibility**
choose the matching NotProton tool. Under **Developer**, enable **OpenXR (Threshold
XR)** and select any variants your plugin requires. For the standard DXMT
composition, select **Threshold XR bridge** and **Threshold XR DXMT** and use DXMT
graphics. If your NotProton version lacks the variant dropdowns, the matching
Steam launch option for that composition is
`NOTPROTON_RUNNER_VARIANT=threshold-xr-bridge+threshold-xr-dxmt %command%`.
Start Monado before launching the game.

**Components → Developer → Advanced Setup → Standalone Wine and Legacy Steam…** offers packaged Wine for standalone Windows apps
and the legacy native Steam bridge. Select or clear a prepared Windows XR profile in that window.
**Reset Shared Launch Selection…** in Advanced Setup restores app-profile defaults and clears
any prepared Windows profile. It leaves the installed NotProton plugin and Monado service in place.
Use **More → Roll Back or Switch Stack…** to change the active stack.
[Legacy Steam bridge setup](docs/steam-bridge-local-build.md)

### Managed dependencies

Enable **Settings → Stacks → Show developer options**. Start with an active release stack.

- **Use existing binaries** in **Components → Developer → Local Build Overrides…**.
  Click **Scan Build Folder…** and choose a checkout or build directory. The scanner
  also checks TXR’s Cargo cache for that xrizer checkout. Review matches for both
  platforms. Single matches are preselected. When there are several, choose a path
  or **Skip** to leave that component alone. **Use Selected Builds** stages the choices.
  Check both tabs and click **Apply Changes** to activate them together.
  - The **macOS** tab uses live files. Relaunch native apps after rebuilding.
  - The **Windows · NotProton** tab uses your installed plugin as its base.
    Choose a registered **Version**, an external component folder or a binary.
    For example, choose `vrclient_x64.dll` for Windows xrizer. See
    [Windows component layouts](docs/notproton-components.md) for companion files.
    Click **Reapply Windows Builds** after rebuilding in place; Steam does not need a restart.
  - **Restore** removes a single override. **Restore All** clears both tabs.
    Click **Apply Changes** to confirm. Changing Monado or KosmicKrisp may
    interrupt running XR sessions. Windows Monado clients must match the service.
- **Try a published build** in **Components → Developer → Component Releases…**.
  Click **Try…** beside the component. Choose an installed base stack containing it,
  then select a version or paste an exact GitHub release tag such as `threshold-ci-35308e8160bc`.
  Enable **Update the NotProton plugin** for Windows games. An existing managed plugin
  always switches with the trial. **Download & Activate** verifies the files and
  prepares the plugin before switching. This interrupts XR sessions. Steam does not
  need a restart; the next Windows game launch uses the new plugin.
- **End a trial** with **Components → Temporary stack • Roll Back… → Roll Back…**.
  This restores the previous selection, including local overrides and plugin descriptors.
  Trials survive app restarts. Roll back before switching again to keep the original
  restore point. Downloaded components stay cached for reuse.

**Install** and **Update** in Component Releases only download and verify files.
**Developer → Install Stack from Manifest…** remains available for pinned stacks. See the
[implementation and rollout plan](docs/dependency-releases.md) for the release format,
workflow branches, maintainer commands, validation and remaining stages.


### Activate or restore a stack

Open **Components → More → Roll Back or Switch Stack…**. Choose an installed
shared build or release stack. For releases, Threshold XR prepares a Windows plugin
when one is installed or Windows games are enabled and NotProton is configured.
If preparation fails, the current stack remains active. Developers can supply a
prepared composition manually. A local shared build without a composition changes
only the native side, so check the Windows plugin before using Windows games.

Threshold XR checks the service and native client build tags and verifies any
composition and its Monado clients before asking launchd to switch. Confirming
activation can interrupt XR sessions. Restart Steam after the first plugin install;
plugin updates need no restart, as the next Windows game launch uses them.

**Roll Back…** restores the two LaunchAgents, the session runtime, the shared
selection and the prior NotProton descriptors. **Recover Interrupted Switch…**
uses the same backup after an interrupted operation. The activation receipt
and backup are stored in `Threshold XR/Backups/StackActivation/receipt.json`
under Application Support.

### Monado presets and recording

**Settings → Monado Service Preset** switches between Headset, Headset 120 Hz,
Simulator and Developer. Presets use the same LaunchAgent backup folder as
individual settings. The bundled `threshold-xr-service` helper provides the same
actions for scripts. Steam applications have a **Windows XR → Record a Session…**
action for Monado session marks and KosmicKrisp diagnostics.

For a native OpenXR check without a headset, run the [developer smoke test](docs/developer-smoke.md).

To point Windows components at local builds without the app, use
`threshold-xr-service notproton` ([Windows build overrides from the command line](docs/notproton-overrides.md)).

The [VR game catalogue](docs/vr-catalogue.md) (`catalogue/`) lists native VR games, flat-to-VR mods and injectors with their sources and licences. It also holds Threshold XR's own compatibility results. The app's VR Catalogue page matches it against the games in Steam's library on this Mac, read offline from Steam's own files, and against an imported list for games bought elsewhere.

See [desktop releases and Windows setup](docs/distribution.md) for independent
desktop builds, CI, and the Developer ID release procedure.
