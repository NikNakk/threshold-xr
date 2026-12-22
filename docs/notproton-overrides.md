# Windows build overrides from the command line

`threshold-xr-service notproton` does what **Components → Developer → Local Build
Overrides → Windows · NotProton → Apply Changes** (or **Reapply Windows Builds**) does
in the app, without the GUI. It goes through the same `StackActivation` code: it reads
the saved Windows overrides, applies your change, regenerates the NotProton composition,
checks that the Monado clients match the active service, and installs
`~/Library/Application Support/notproton/plugins/threshold-xr.conf` (and its variants
file). Native (macOS) overrides stay as they are, so the Monado service is not touched.
NotProton picks up the updated plugin at the next game launch; Steam does not need a restart.
For the native side (the Monado service), see [Native overrides](#native-overrides-the-monado-service-and-its-driver).

The packaged helper is `Threshold XR.app/Contents/Helpers/threshold-xr-service`. From a checkout:

```bash
THRESHOLD_DESKTOP_ONLY=1 swift build --product threshold-xr-service
```

## Commands

```bash
threshold-xr-service notproton list            # current Windows overrides (--json for scripts)
threshold-xr-service notproton roles           # component names: bridge, dxmt, xrizer, monado, monado-arm64, kosmickrisp, zink, uevr-injector, …
threshold-xr-service notproton set ROLE PATH [ROLE PATH ...]
threshold-xr-service notproton clear ROLE [ROLE ...]   # back to the base build for those roles
threshold-xr-service notproton clear --all             # restore the base plugin
threshold-xr-service notproton reapply                 # rebuild after recompiling, same paths
```

`set`, `clear` and `reapply` take `--dry-run` to print the full selection without changing
anything, and `--uevr DIR` to choose the UEVR folder for a new UEVR injector override (by
default the helper uses the folder saved in the app). `--home DIR` runs against another
home folder, for testing.

`PATH` is anything the app's **Choose Build…** accepts: a packaged component folder, a single
replacement binary, or a registered version's `…/ComponentVersions/packages/ROLE/ID/payload`.
Relative paths and `~` work.

### xrizer and 32-bit games

Pass the xrizer **folder** that contains `bin/` (for example
`~/Code/Builds/xrizer-event-name-ae53539/windows-x86_64`). That copies both
`bin/vrclient_x64.dll` and the 32-bit `bin/vrclient.dll`. A `vrclient_x64.dll` file override
replaces only the 64-bit client, so 32-bit games keep the base plugin's `vrclient.dll`. The
command says which of these applies before it starts.

## Example: Half-Life 2 VR (32-bit)

```bash
threshold-xr-service notproton set \
  bridge ~/Code/Builds/bridge-win32-cbc7273 \
  xrizer ~/Code/Builds/xrizer-event-name-ae53539/windows-x86_64
```

Check first with `--dry-run`. To undo a single role, run `threshold-xr-service notproton clear xrizer`.

## Native overrides: the Monado service and its driver

`threshold-xr-service native` is the counterpart for the native side of Local Build
Overrides: the Monado service, the KosmicKrisp ICD the service runs on (its
`VK_DRIVER_FILES`), native xrizer, the Quest and Alyx hosts, Zink and the OpenXR and
Vulkan loaders. It calls the same `StackActivation.applyLocalBuildOverrides` as the app's
Apply Changes, so the selected launch stack and Monado's LaunchAgent are rewritten, with
the same backups and rollback.

```sh
threshold-xr-service native list            # current native overrides (--json for scripts)
threshold-xr-service native roles           # monado, kosmickrisp, xrizer, quest-host, alyx-host, zink, openxr-loader, vulkan-loader
threshold-xr-service native set ROLE PATH [ROLE PATH ...] [--windows ROLE PATH ...]
threshold-xr-service native clear ROLE [ROLE ...]   # back to the stack's build for those roles
threshold-xr-service native clear --all
```

Changing `monado` or `kosmickrisp` reinstalls and restarts the Monado service, which ends
running XR sessions; other roles take effect the next time an app starts. `--dry-run`
shows the plan, including the new service's build tag, without changing anything.

If you registered Threshold XR's Monado as the OpenXR runtime for other applications,
`set`, `clear` and `replace` also point that registration
(`~/Library/Application Support/Threshold XR/OpenXR/active_runtime.json`) at the service's
own client, as the app does when it refreshes.

Windows games' Monado clients must carry the service's build tag, and the NotProton plugin
is checked against it. When the service changes, the saved Windows overrides are reapplied
as in the app. Switch the clients in the same command with `--windows`:

```sh
M=~/Code/Builds/monado-ci-829ad15a27be/x
threshold-xr-service native set \
  monado $M/macos-arm64 \
  kosmickrisp ~/Code/Builds/kosmickrisp-ci-9b8a68d11a1b/x/macos-arm64/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json \
  --windows monado $M/macos-x86_64 --windows monado-arm64 $M/macos-arm64
```

To go back to the stack's own service and driver, run `threshold-xr-service native clear monado kosmickrisp`
(add `--windows` clients for the stack's build if Windows overrides name Monado clients).
