# NotProton component versions

### Use built files during development

Start with a plugin installed by Threshold XR. Open **Components → Developer → Local Build Overrides…**.
Use **Scan Build Folder…** to find native and Windows outputs together, or select an individual
component on the **Windows · NotProton** tab. When scanning a Mesa tree, check which driver
manifests are selected for native arm64, Rosetta x86_64 and FEX arm64. Skip FEX components
if your plugin does not serve a FEX runner.

A replacement binary uses the other files from the matching installed component. Choose a
complete folder for changes spanning multiple binaries or to add a missing component.
Use bridge, DXMT and rebuilt Wine inputs compiled for your current CrossOver build.
The plugin keeps the configured tools and optional features subject to the new components’
compatibility. **Reapply Windows Builds** refreshes the plugin snapshots after a rebuild.
NotProton reads the updated plugin at the next game launch, so Steam does not need a restart
after applying or restoring overrides.

### Compose a plugin

In **Applications → Steam → Set Up Windows Games… → Customize…**, choose
a NotProton Rosetta tool and register the component versions you want to use.
The registered build for the bridge, DXMT and Vulkan Wine must match the tool’s
CrossOver build. **Build and Install** checks the x86_64 Monado client against the
registered Monado service. **Build** also supports a client intended for another
stack. To switch the service and plugin together, choose that composition in
**Components → More → Roll Back or Switch Stack…**.

### CrossOver Preview with FEX

CrossOver Preview offers one runner as two NotProton tools: a FEX tool, where Wine
runs as arm64 and emulates the game's x86_64 code, and a Rosetta tool for the same
build. With such a Preview set up, choose it under **CrossOver Preview with FEX**
as well as the base Rosetta tool. The composition then serves both Preview tools.
To serve only the Preview, choose its Rosetta tool as the NotProton tool and the
same build under **CrossOver Preview with FEX**.
It needs the **Monado arm64 Client (FEX)**, registered from the Monado release's
`macos-arm64` platform, plus bridge and DXMT versions that carry arm64 halves.
The pickers mark those versions "arm64". Bridge and DXMT releases include them
when they provide a `macos-arm64` platform. FEX emulates the x86_64 Windows DLLs,
so these releases contain only the arm64 Unix side.
**Build and Install** also checks the arm64 client against the Monado service.

When the composer opens, it registers the active stack's Monado clients, bridge,
DXMT and xrizer for the chosen tool's CrossOver build, and selects them. Registering
the same release again reuses the earlier version. **Register Version…** lists
installed releases with the stacks that pin them, the active stack's first.

Register the bridge, DXMT, Monado, xrizer and KosmicKrisp from releases already
installed in TXR: choose a stack under **Take versions from stack**. For a development build, register the folder as an external version and
give it a name that identifies the build. Registration takes a snapshot. Register
a new version after rebuilding, then compose again with that version.

| Component | Selected external folder contains |
| --- | --- |
| Monado | `share/openxr/1/openxr_monado.json` pointing to the x86_64 client library |
| Monado arm64 client (FEX) | `share/openxr/1/openxr_monado.json` pointing to the arm64 client library |
| Wine XR bridge | `macos-x86_64/x86_64-unix/wineopenxr.so`, `macos-x86_64/lib/libopenxr_loader.dylib`, `windows-x86_64/x86_64-windows/wineopenxr.dll`, `windows-x86_64/openxr_loader.dll`. For FEX, also `macos-arm64/aarch64-unix/wineopenxr.so` and `macos-arm64/lib/libopenxr_loader.dylib`. Optionally `vulkan-layer/` with `libVkLayer_txr_metal_interop.dylib` and its manifest in each macOS half |
| DXMT | `macos-x86_64/x86_64-unix/winemetal.so` and `windows-x86_64/x86_64-windows` with the four DXMT DLLs. Include the foveation library alongside `winemetal.so` or on its build rpath when required. Optional i386 DLLs live under `windows-i386/i386-windows`. For FEX, also `macos-arm64/aarch64-unix/winemetal.so`. |
| xrizer | `bin/vrclient_x64.dll` |
| Rebuilt Vulkan Wine (for older bridges and Zink) | `x86_64-unix` with `win32u.so`, `winemac.so`, `opengl32.so` and `winevulkan.so`, plus `winevulkan.dll` in both Windows architecture folders |
| KosmicKrisp | `icd/kosmickrisp_x86_64.json` and `lib/libvulkan.1.dylib`, or a release's `macos-x86_64` layout: `lib/` with the loader, driver and foveation library, and `share/vulkan/icd.d` with the driver's manifest. Releases from `threshold-ci-86e91f84e1d0` carry it. |
| KosmicKrisp arm64 (FEX) | `lib/libvulkan.1.dylib`, `lib/libvulkan_kosmickrisp.dylib` and `share/vulkan/icd.d` with the driver's manifest |
| Zink | `opengl32.dll`, `libgallium_wgl.dll` and `libwinpthread-1.dll` |
| UEVR injector | `mwxr-uevr-inject.exe` and `mwxr-uevr-exit-guard.dll`. Set the UEVR release folder in the composer. |

Vulkan needs KosmicKrisp and one way through Wine:

- A bridge version whose releases carry the Vulkan layer (`vulkan-layer`). The
  composition then adds a variant that replaces only the runner's
  `libMoltenVK.dylib` with the Khronos loader, so it works on unmodified 26.3 and
  CrossOver Preview runners. To serve a Preview's FEX tool too, add KosmicKrisp
  arm64, from a KosmicKrisp release whose `macos-arm64` half ships
  `lib/libvulkan.1.dylib`.
- Rebuilt Vulkan Wine, built for the tool’s runner, for a bridge without the layer.

With both, the bridge uses the layer.

OpenGL through Zink also needs KosmicKrisp. With the bridge's layer it needs no rebuilt
Wine, provided the Zink build hands its textures to the layer: KosmicKrisp releases from
`threshold-ci-2975769f828f` and later do, and the composer marks them
"Vulkan layer". An older Zink still needs rebuilt Vulkan Wine.

The composer remembers the last build's tool, Preview, optional components and
UEVR folder. After installing a stack, open the composer, choose the stack and
press **Build and Activate Stack**: it builds the plugin with the same choices,
switches the Monado service to the stack's and installs the plugin. One
composition serves a CrossOver tool and the CrossOver Preview's Rosetta and FEX
tools, so 26.3 and the Preview do not need separate plugins.

Zink comes from a KosmicKrisp release's `windows-x86_64` half (`opengl/`), built from
the same Mesa source as the driver. The UEVR injector comes from a bridge release's
`windows-x86_64` half (`uevr/`). The composer registers both from the active stack
when its releases carry them, but selects them only for a role you had already
chosen, since Zink needs Vulkan Wine and UEVR needs its release folder.
Enable plugin variant selection and UEVR only on NotProton builds with the
corresponding support.

Component versions live under `Threshold XR/NotProton/ComponentVersions` in
Application Support. The managed composition receipt identifies each input
version and hashes the plugin payload. Monado and KosmicKrisp registration
copies their native dependencies into the version so later builds in a source
checkout cannot change the registered runtime. Registration and composition
use Python 3.9 or later and the macOS command-line developer tools.

A bridge release may carry per-game Wine DLL fixes under
`windows-x86_64/game-fixes/` (see threshold-wine-xr's `release/game-fixes.json`).
Registration keeps them with the bridge version. Composition stages each fix as a
runner variant named `threshold-xr-<id>`, with `apps` limited to its games:

- **Rosetta runners:** the x86_64 build only.
- **FEX compositions:** also the ARM64X build and the FEX runner's build.

The plugin never asks for these variants, so other games cannot get them; pick
the variant in the game's **Developer** section.

## Per-game presets

**Windows XR → Edit Preset…** in the Steam application list saves a preset for that
Steam app ID in NotProton’s `game-settings` directory. Launch with the
NotProton compatibility tool. Pre-existing Steam launch options for the same
settings take precedence. The preset dialog shows whether the installed runner
reads these files and which plugin features it supports.


## Session recording

Choose **Windows XR → Record a Session…** next to the game in TXR. Adjust the
KosmicKrisp diagnostics or choose the simulator, then start the recording and
launch the game. **Mark** requests the next frame and records the associated
shaders. **Finish Recording** writes the report into TXR’s `Recordings` folder.
The simulator option saves and restores the previous Monado preset and can
interrupt a running game when it switches the service.
