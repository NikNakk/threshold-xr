# Windows build overrides from the command line

`threshold-xr-service notproton` does what **Components → Developer → Local Build
Overrides → Windows · NotProton → Apply Changes** (or **Reapply Windows Builds**) does
in the app, without the GUI. It goes through the same `StackActivation` code: it reads
the saved Windows overrides, applies your change, regenerates the NotProton composition,
checks that the Monado clients match the active service, and installs
`~/Library/Application Support/notproton/plugins/threshold-xr.conf` (and its variants
file). Native (macOS) overrides stay as they are, so the Monado service is not touched.
NotProton picks up the updated plugin at the next game launch; Steam does not need a restart.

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
