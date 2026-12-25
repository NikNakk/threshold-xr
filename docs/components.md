# Components, stacks and Windows setup in detail

A stack is a set of component releases that work together. [Set Up](../README.md#get-started) installs one for you. This page covers doing it by hand, trying other builds and going back.

## Custom Windows setup

NotProton with the Threshold XR plugin is the preferred setup for Windows VR
games from macOS Steam. Install NotProton separately and use its setup flow to
configure Steam and a compatible CrossOver Rosetta runner. NotProton owns the Steam
compatibility layer, runner and game prefixes. [NotProton installation](https://github.com/NotProtonNot/NotProton)

In Threshold XR, open **Applications → Steam → Set Up Windows Games… → Customize…**.
Register each component from an installed release or an external component folder,
select the versions and a NotProton Rosetta tool, then choose **Build and Install**.
Use **Build** to prepare a composition for **Components → More → Roll Back or Switch Stack…**.
The app still accepts an existing composition through **Import Composition…**.
See [Windows component layouts](notproton-components.md) for external builds.

The default composition targets CrossOver 26.3 build `26.3.0.39832` and Steam's
`notproton-26.3` tool. Follow `docs/notproton.md` in that checkout for other runner
builds, Vulkan, OpenVR and the NotProton features each option requires.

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
[Legacy Steam bridge setup](steam-bridge-local-build.md)

## Managed dependencies

Enable **Settings → Show developer options**. Start with an active release stack.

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
    [Windows component layouts](notproton-components.md) for companion files.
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
[implementation and rollout plan](dependency-releases.md) for the release format,
workflow branches, maintainer commands, validation and remaining stages.


## Activate or restore a stack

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

## Monado presets and recording

**Settings → Service preset** (with developer options on) switches between Headset, Headset 120 Hz,
Simulator and Developer. Presets use the same LaunchAgent backup folder as
individual settings. The bundled `threshold-xr-service` helper provides the same
actions for scripts. Steam applications have a **Windows XR → Record a Session…**
action for Monado session marks and KosmicKrisp diagnostics.
