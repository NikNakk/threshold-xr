Reviewed stack files published by the "Publish a stack release" workflow.
Create one with make-stack.py (--id stack-<channel>-<yyyymmdd>), commit it, then run the workflow.

## From a local build to a stable release

1. **Try it locally with overrides.** Test a changed component on top of the installed stack with
   [local build overrides](../../docs/notproton-overrides.md). Nothing is published.
2. **Assemble an experimental stack.** When the change works, publish the component's release, pin it
   in `stack-experimental-<yyyymmdd>[-n].json` and publish that. Everyone who follows Experimental is
   offered the newest one, so publish only what you would want them to install.
3. **Promote it to stable.** Once an experimental stack has proved itself on a headset, publish the same
   pins as `stack-stable-<yyyymmdd>` with `--evidence` recording what was tested.

Until 21 December 2026 an experimental stack could name a variant before the date, as in
`stack-experimental-foveation-20261209`. Those already published can still be installed and count as
ordinary experimental stacks. The publishing check refuses new ones.

## Notes on older files

`stack-experimental-foveation-20261210-4.json` is the foveated rendering variant. Each change of pins takes a new ID (it replaces `-20261210-3`, `-20261210-2`, `-20261210` and `-20261209`), because the app refuses to install a different set of releases under an ID it already has. Its Monado enables the foveation extensions (`XR_FB_foveation`, `XR_META_foveation_eye_tracked`, `XR_MNDX_foveation_metal`), which Monado leaves off by default. Its KosmicKrisp release carries the x86_64 driver for Wine under Rosetta as well as the arm64 one, so a NotProton composition takes both from the stack. Its Windows Zink and the bridge's Vulkan layer hand OpenGL eye textures over without rebuilt Vulkan Wine. Its
Monado, DXMT and KosmicKrisp are built with threshold-foveation 0.6.0, its KosmicKrisp
and Zink come from Mesa's `integration/foveation-20261209` (the November driver plus the
implicit foveation commits), and its threshold-wine-xr bridge carries the Monado rate-map
provider, and its xrizer serves IVRCompositor_013 (from `macos-native-compositor-013`).
It cannot be published until it records a tested CrossOver and NotProton combination.
Until then, import it with Components → Developer → Install Stack from File…; once
published it appears under Components → Recent. Then turn on Foveated rendering for a
game in NotProton.
