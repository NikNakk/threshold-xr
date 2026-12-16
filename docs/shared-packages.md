# Shared runtime packages in Threshold XR

Threshold XR owns the package backend, the Components → Shared Builds controls and the standalone `bin/threshold-packages` CLI. Both UI and CLI call the same bundled Python implementation.

Native Android and Linux profiles list `shared_components` and inherit the selected
Threshold XR stack. App content, writable data and saves remain outside the store.
Explicit profile `components`, `--components` sets and `--component NAME=PATH` are
exceptions; prefer an app package override with a recorded reason for regressions.
New Quest imports inherit the shared selection too.

## Incremental development

Keep building incrementally in the existing source/build directories. There is no
snapshot on each compile or Git commit. Snapshot when promoting a build for testing:

```sh
# Build using the same output and Klepton checkout as the local recipe.
make -C android APK_ASSETS=1 OUT="$HOME/Code/alyx-native/build/quest-apk-backed"
# Reuse every other package from the current selection.
bin/threshold-packages snapshot --only quest-host --label jni-fix
# Use the full id printed by snapshot.
bin/threshold-packages activate <stack-id>
```

Repeat `--only` for several changed packages. Klepton is statically incorporated
into the hosts: rebuild and snapshot each affected host after Klepton changes.
Use `snapshot --from-stack <id-or-pin> --only <package>` to branch from another
available stack. `snapshot` without `--only` captures all recipe packages and
reuses identical payloads. A snapshot does not activate itself.

The CLI lives in the Threshold XR checkout; the app also installs it at `~/Library/Application Support/Threshold XR/Tools/threshold-packages`. `threshold-runtime/bin/threshold-stack` is a compatibility wrapper that delegates to this backend. The runtime contains no package writer or retention policy.

The default store is `~/Library/Application Support/Threshold XR/LocalPackages`.
Its `recipe.json` names runtime outputs, generated manifests, source checkouts and
build metadata. Inspect/update it when changing build output locations or Monado
versions. Recipes contain explicit files, not whole build directories. Snapshot
also freezes non-system Mach-O dependencies, relocates their load paths inside the
package and signs the frozen binaries. Libraries loaded dynamically by name must
be explicit recipe files too (for example, SDL3 beside SDL2 compatibility).
It excludes objects, APKs and game content.
APFS clones are used where available; mutable build outputs are never hard-linked.
Build normally with no compiler/linker writing those outputs during a snapshot.

A package identity covers its runtime file hashes, bindings and capabilities.
Unchanged packages are reused by every stack; stack manifests contain references.
Run records include those references, source provenance, any app override reason,
the resolved component paths/hashes and installed Monado service identity.

Git commits, binary patches and untracked source files are recorded when a new
payload is captured. This is **source state observed at snapshot time**, not proof
that an already-existing binary was built from it. Exact artifact hashes identify
the executed build. Build recipes should record commands/options, and freshly built
artifacts should be snapshotted before further source edits when reproducibility
matters. Source state records are compressed and deduplicated.

## Rollback and exceptions

```sh
bin/threshold-packages list
bin/threshold-packages pin <stack-id> sourcevr-working
bin/threshold-packages activate sourcevr-working
# Keep just one old component for one app; all other components keep updating.
bin/threshold-packages override sourcevr quest-host \
  --from-stack sourcevr-working --reason 'Regression in the current host'
bin/threshold-packages clear-override sourcevr quest-host
bin/threshold-packages unpin sourcevr-working
```

Launcher tools (`runtime-tools`) are shared globally; roll them back by selecting a shared build. Per-app exceptions apply to the native components used by the launcher.

The selection is `~/Library/Application Support/Threshold XR/selected-launch-stack.json`.
The runner discovers it automatically; `THRESHOLD_LAUNCH_STACK` or `--stack` can
select another manifest. Threshold XR's native launcher uses this same contract.
No selected stack falls back to central workspace paths in
`launch/default_components.json`; a broken selected stack fails explicitly.

Monado client and service changes must be coordinated. The CLI's
`threshold-packages activate` command selects client files and checks the installed
service's tag and service artifact hash. **Components → More → Roll Back or
Switch Stack…** switches the installed service, native selection and NotProton
composition together after explicit confirmation. It uses the packaged service
helper to register Monado and updates the user-session runtime. It configures Monado with the selected stack's
KosmicKrisp ICD when the saved driver is missing, invalid, or belongs to a managed
stack. Valid custom ICDs, such as a Homebrew MoltenVK override, continue to work.
The receipt also backs up the prior agent files and descriptors, which the same
screen can restore.
The LaunchAgent's driver and settings are recorded separately in each run.

Downloaded native release stacks are validated by the release installer, then promoted into this same store. The GitHub Builds “Use for Apps” action promotes an individual installed native component while retaining the rest of the shared stack. Partial component selections retain other current native packages; a complete native release includes the `threshold-runtime` artifact with both hosts, launcher and APK-preparation tools, Monado with the OpenXR/Vulkan loaders, KosmicKrisp with Zink, and xrizer. No build directories or app content are part of those artifacts.

Selecting a packaged runner copies an existing developer profile catalog once into `~/Library/Application Support/Threshold XR/Profiles`. Original profiles stay in place; APKs, prepared content and writable saves retain their existing locations. New APK imports inherit shared components instead of copying resolved paths from another app. Once the user catalog exists, both desktop and CLI discovery use it unless `THRESHOLD_PROFILES` explicitly selects another directory.

A prepared Windows Steam or Steam Play profile shares the native selection. Activation
checks its mode, file hashes and Monado build tag before carrying it forward. If a file
changed or Monado differs, prepare a compatible profile or choose **Clear Prepared Windows
XR Profile** in Components (`bin/threshold-packages clear-route`) and retry. Clearing
detaches the route from the selection and its saved base. It keeps native packages,
developer overrides, the Wine prefix and the separate NotProton installation intact.

Existing downloaded release directories remain a verified source cache; package retention manages the promoted runtime payloads.

## Bounded storage

Activation automatically prunes unused runtime payloads, retaining:

- The current stack and three recent other stacks by default.
- Named stack pins and components used by app overrides.
- Packages referenced by the active, previous or interrupted stack activation.
- All packages while a launch holds the store usage lock (pruning is deferred).

```sh
bin/threshold-packages prune                  # preview only
bin/threshold-packages prune --apply           # remove unreferenced payloads
bin/threshold-packages activate <id> --keep-recent 2
```

Only recognized package directories inside this marked store are removed. Build
workspaces, installed apps, saves and backups are never pruning targets. Tiny stack
manifests, package inventories and compressed source-state records remain as an
audit trail. Old unpinned payloads become unavailable after retention expires;
retaining the version record alone cannot guarantee a byte-identical rebuild.
Pin a version before it ages out if exact rollback matters. Logical file sizes can
exceed physical APFS usage; no whole-stack copy is made per incremental update.

## Boundary and launch contract

- Component repositories own incremental builds and staging their runtime artifacts.
- Threshold XR owns package import/install, global selection, app exceptions, pins and retention. Its Swift `LocalPackageManager` actor calls the same Python backend as the CLI.
- `threshold-runtime` owns guest configuration, launch checks, process supervision and run records. Its read-only package client calls the app-owned resolver and usage-lease implementation.

The app supplies `THRESHOLD_PACKAGE_MANAGER` with its bundled helper location. Standalone launches find the installed helper or the development checkout; an explicit environment setting overrides discovery. No path from an arbitrary manifest is executed as the package backend.

`threshold-xr/launch-stack-1` has common `native.components` and guest-specific `native.guest_components.android/linux`. Optional package inventories, source provenance, Monado service hashes and integration extensions must survive round trips. `resolve --profile APP` emits a frozen effective manifest marked `resolved_profile`; it cannot be reused for another app or changed by later preference edits. The runner caches its selection and holds a shared store lease for its launch lifetime. Pruning requires an exclusive lease.

`framework_runner` points at the packaged runtime tools when supplied by a release. Explicit `THRESHOLD_RUNTIME` remains available for development. `THRESHOLD_PROFILES` can select an explicit user catalog. Runtime entrypoints disable Python bytecode writes so importing tools cannot change an immutable package.

Native host releases pin the published Klepton ancestor plus a small hashed patch until the local fixes are published in Klepton. Mesa releases build KosmicKrisp and Zink from the same commit of the driver branch, which carries Zink's Metal interop and surfaceless fixes. Build-input records retain base revisions and patch SHA-256 values; these patches should move back to their owning component repositories as they land there.
