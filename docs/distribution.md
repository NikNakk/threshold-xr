# Desktop release and Windows setup

The desktop app can be built and tested without Threshold Home and SwiftXR, which
also need the Khronos OpenXR loader in `/usr/local/lib`. Set `THRESHOLD_DESKTOP_ONLY=1` for SwiftPM or use
`SKIP_HOME=1` with the app bundle script. GitHub Actions exercises that desktop
build, the package tests, and ad hoc bundle signing on an arm64 macOS runner.
[GitHub-hosted macOS runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)

## Release scope

| Source or asset | Distribution |
| --- | --- |
| Threshold XR desktop, threshold-wine-xr bridge, Monado, xrizer, DXMT, and KosmicKrisp (the public `NikNakk/mesa` fork) | Build from their appropriate release source. Stage the desktop bundle separately from component releases. Mesa's archives must keep its licence notices. |
| threshold-runtime and threshold-foveation | Public source: [NikNakk/threshold-runtime](https://github.com/NikNakk/threshold-runtime) (MIT) and [NikNakk/threshold-foveation](https://github.com/NikNakk/threshold-foveation) (MIT, with its Metal implementation under LGPL-2.1-or-later). Runtime releases are pinned by stacks. |
| SwiftXR and Threshold Home | Public source: [NikNakk/SwiftXR](https://github.com/NikNakk/SwiftXR), and Threshold Home in this repository (`ThresholdHome/`). The desktop ZIP is built without Threshold Home for now. |
| Steam client, Steamworks-derived payloads, CrossOver, local developer builds and game files | Acquired separately or imported locally. The distribution policy excludes proprietary assets from public archives. |

The Windows setup checklist explains the separately licensed CrossOver
requirement and checks for Rosetta and a NotProton Rosetta runner. Users obtain
CrossOver from CodeWeavers and follow Apple’s Rosetta installation instructions.
[CrossOver purchase and trial](https://www.codeweavers.com/store/) · [Apple’s Rosetta documentation](https://support.apple.com/en-us/102527)

## Archive verification

The desktop inventory in `release/distribution-policy.json` lists the files
expected in the app; a test fails when a new bundled resource is missing from it. `release/audit-desktop.py` checks the bundle against that
inventory and compares every archived file with the reviewed bundle. The
release and CI scripts verify the extracted app’s signature. The release
script also validates the extracted notarization ticket.

The desktop ZIP contains the app, its service helper, and the bundled
build tools and notices. Runtime host builds, local component snapshots,
and the third-party software described above stay outside the archive.

## Developer ID release

On the signing Mac, use a Developer ID Application identity and an Apple notary
credential profile stored in the Keychain. Run the release script with a new
output directory.

```sh
SIGN_IDENTITY='Developer ID Application: …' NOTARY_PROFILE=threshold-xr \
  scripts/make-distribution.zsh /path/to/new-release-directory
```

The script builds the desktop app and signs it with the hardened runtime,
with one entitlement: Threshold XR loads `libmonado` from the component set in
use, which has another signature, so `Resources/ThresholdXR.entitlements` turns
off library validation. It submits the app to the Apple notary service, staples and validates the ticket, then
writes `Threshold-XR.zip`. Test the downloaded ZIP on a separate Mac before
publishing. CI uses ad hoc signing and keeps distribution credentials out of
pull-request jobs.
[Apple Developer ID signing](https://developer.apple.com/developer-id/) · [Apple notarization workflow](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
