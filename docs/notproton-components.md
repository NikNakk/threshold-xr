# NotProton component versions

In **Applications → Steam → Set Up Windows Games… → Compose Plugin…**, choose
a NotProton Rosetta tool and register the component versions you want to use.
The registered build for the bridge, DXMT and Vulkan Wine must match the tool’s
CrossOver build. **Build and Install** checks the x86_64 Monado client against the
registered Monado service. **Build** also supports a client intended for another
stack. To switch the service and plugin together, choose that composition in
**Components → Launch Stack → Activate or Roll Back…**.

Register the bridge, DXMT, Monado and xrizer from releases already installed in
TXR. For a development build, register the folder as an external version and
give it a name that identifies the build. Registration takes a snapshot. Register
a new version after rebuilding, then compose again with that version.

| Component | Selected external folder contains |
| --- | --- |
| Monado | `share/openxr/1/openxr_monado.json` pointing to the x86_64 client library |
| Wine XR bridge | `macos-x86_64/x86_64-unix/wineopenxr.so`, `macos-x86_64/lib/libopenxr_loader.dylib`, `windows-x86_64/x86_64-windows/wineopenxr.dll`, `windows-x86_64/openxr_loader.dll` |
| DXMT | `macos-x86_64/x86_64-unix/winemetal.so` and `windows-x86_64/x86_64-windows` with the four DXMT DLLs. Include the foveation library alongside `winemetal.so` or on its build rpath when required. Optional i386 DLLs live under `windows-i386/i386-windows`. |
| xrizer | `bin/vrclient_x64.dll` |
| Vulkan Wine | `x86_64-unix` with `win32u.so`, `winemac.so`, `opengl32.so` and `winevulkan.so`, plus `winevulkan.dll` in both Windows architecture folders |
| KosmicKrisp | `icd/kosmickrisp_x86_64.json` and `lib/libvulkan.1.dylib` |
| Zink | `opengl32.dll`, `libgallium_wgl.dll` and `libwinpthread-1.dll` |
| UEVR injector | `mwxr-uevr-inject.exe` and `mwxr-uevr-exit-guard.dll`. Set the UEVR release folder in the composer. |

Register Vulkan Wine and KosmicKrisp together for Vulkan. Zink also needs both.
Enable plugin variant selection and UEVR only on NotProton builds with the
corresponding support.

Component versions live under `Threshold XR/NotProton/ComponentVersions` in
Application Support. The managed composition receipt identifies each input
version and hashes the plugin payload. Monado and KosmicKrisp registration
copies their native dependencies into the version so later builds in a source
checkout cannot change the registered runtime. Registration and composition
use Python 3.9 or later and the macOS command-line developer tools.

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
