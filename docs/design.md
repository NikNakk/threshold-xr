# Threshold XR design: installer, agent, sessions and immersive shell

Status: proposal after Milestone 1. Everything below is grounded in the infrastructure inspected on 7 November 2026; file names refer to the user's existing repositories.

## 1. What exists today

| Piece | Where it lives | What Threshold XR relies on |
| --- | --- | --- |
| Monado service | `~/.local/monado-psvr2` (prefix), LaunchAgent `org.freedesktop.monado.service` | On-demand Mach service `org.freedesktop.monado.metal-ipc`; `RunAtLoad=false`; idle exit after `IPC_EXIT_WHEN_IDLE_DELAY_MS`; exits when the display is lost; logs in `~/Library/Logs/Monado/`. |
| Monado configuration | The LaunchAgent's `EnvironmentVariables` | `monado-service-xpc-control install` and `scripts/macos/install-local-preferences.py` both preserve it. There is no `config_v0.json`. |
| Client environment | LaunchAgent `org.freedesktop.monado.client-environment` | Runs `launchctl setenv XR_RUNTIME_JSON …` and `XRT_MACOS_CLIENT_COMPOSITOR=1` at login. |
| OpenXR registration | `~/.config/openxr/1/active_runtime.json` (per user) or `/usr/local/share/openxr/1/active_runtime.json` (system-wide, root-owned) → a runtime manifest | Changed only by an explicit action on the Home page, which links it to `~/Library/Application Support/Threshold XR/OpenXR/active_runtime.json` (§5.6). |
| Session control | libmonado API 1.8: client list, primary/focus, I/O blocks, devices, recentre, reference-space offsets; `monado-ctl` | SwiftXR's `XRMonadoRuntimeControl` already wraps the client parts. |
| Threshold Home | SwiftXR Shell (`/Applications/SwiftXR Shell.app`, `com.nickkennedy.swiftxr-shell`) | Already does launch, focus handoff, return-on-exit, overlay dashboard, and the catalog `~/Library/Application Support/SwiftXRShell/apps.json`. |
| Native Alyx | `~/Code/alyx-native` (`run-alyx`, `run-alyx-profile`, `source-revisions.json`) | `play` runs on the installed Monado service (`--monado-service installed`, which checks the service and runtime tags match). `play-recorded` and the diagnostic profiles start a temporary service from a matching build. The play profile names the KosmicKrisp ICD, xrizer library and host. xrizer reports the host executable's name (`alyx_host`) as the OpenXR application name. |
| Wine path | `~/Code/wine-crossover/runtime*`, DXMT installed inside them, `~/Windows/run-windows-game.zsh`, Steam Play tool | The runner selects the x86_64 Monado client (`build/x86_64/openxr_monado-dev.json`), which must match the service's build tag. |

## 2. Milestone 1 decisions worth keeping

- **Monado owns its settings.** Threshold XR edits the agent's environment in place (with a backup), shows when saved values differ from the loaded job, and asks for an explicit reload. It never mirrors those values into its own preferences.
- **Readiness checks don't disturb the service.** They use the launchd PID plus `libproc` socket inspection. libmonado is used only when another client is connected, because a connect when Monado is idle starts it over XPC, and a disconnect that leaves no clients arms idle exit.
- **No new persistent process.** Everything that must outlive the app already does: launchd keeps Monado alive, and Threshold Home is an ordinary app.
- **The app reads the system OpenXR registration and changes it only when asked.** Explicit stack activation updates the per-user client-environment LaunchAgent and its session runtime. Registering Threshold XR's Monado system-wide is a separate action (see §5.6).

## 3. Threshold Agent

There is no agent in Milestone 1, and none is needed for these tasks:

| Task | Handled by |
| --- | --- |
| Keep Monado available | launchd on-demand activation (existing) |
| Return to Home after an app exits | Threshold Home (existing SwiftXR Shell behaviour) |
| Set the client environment at login | The existing client-environment LaunchAgent |
| Show status | The desktop app, while it is open |

An agent becomes justified only if one of these is needed:

1. **Background updates.** Downloading or building components on a schedule, or while the app is closed.
2. **Policy that must run with no UI**, such as the *Runtime only* mode needing to keep a recentre or brightness policy applied across service restarts.
3. **A privileged helper** for the one root-owned operation: replacing `/usr/local/share/openxr/1/active_runtime.json`. That would be an `SMAppService` daemon that does nothing else. It should be done on demand rather than kept resident.

If an agent is added, it should be an `SMAppService.agent` bundled inside `Threshold XR.app` and registered only when the user turns on a feature that needs it. It would link ThresholdCore and talk to the app over XPC. Monado must never depend on it.

## 4. Session management and the three modes

### Current behaviour

SwiftXR Shell connects as an ordinary OpenXR client. For a launch it starts, it takes a snapshot of libmonado's client list, starts the process, detects the new non-overlay client, and sets it primary and focused. When that session stops presenting, the shell makes itself primary again. Separately, it watches for `sessionActive` clients it did not launch (WebXR, for example) and hands over to them, then restores its previous mode when they finish. An `XR_EXTX_overlay` session provides the dashboard (Resume, Desktop, Home, Quit).

### Proposed modes

| Mode | Monado | Threshold Home | Who starts the app | Return behaviour |
| --- | --- | --- | --- | --- |
| Runtime only | On demand; idle exit as configured | Not running | User or Threshold XR | The app exits, Monado idles out |
| Threshold Home | Started by the shell's own connection | Running and primary | The shell (catalog) or user | The shell restores itself (existing) |
| Direct launch | On demand | Optional: if it is running, it yields | Threshold XR | If the shell is running, it resumes; otherwise none |

Plan for integration, without changing the session code:

1. **Milestone 2 (Direct launch).** Threshold XR starts an application process with its profile's environment and waits for its client to appear. That wait uses the same passive socket count, then a libmonado query, which is safe once the new client is connected. Threshold XR does **not** set primary/focus itself. If Threshold Home is running, its existing watcher for independently started sessions already hands over. If not, the app is the only client and becomes primary anyway. One owner of focus avoids races between the two controllers.
2. **Shared catalog.** Threshold XR becomes the editor of `apps.json` (adding entries, profiles and requirements), and SwiftXR Shell stays its reader. A version field added to the format would let both agree on the schema.
3. **Extract shared code.** Move `XRMonadoRuntimeControl` and Threshold's `LibMonado` into a small `MonadoControl` Swift package with no OpenXR loader dependency, used by SwiftXR Shell and ThresholdCore. Do this in a dedicated change to SwiftXR, not in this repository.
4. **Home ⇄ desktop control.** "Return to Home" and "Quit app" from the desktop need a channel to the running shell. Prefer a small XPC or distributed-notification interface on the shell over Threshold XR changing primary/focus behind its back.

## 5. Manifest-driven installer (proposal)

### 5.1 Concepts

- **Component**: something with a role and a way to be installed. Roles stay distinct because they install differently:
  - `runtime`: Monado, a prefix plus a LaunchAgent
  - `openvr-runtime`: xrizer, a library loaded by applications; there are native and Windows variants
  - `graphics-translation`: DXMT, installed *into* a Wine runtime
  - `vulkan-driver`: KosmicKrisp, an ICD manifest selected per application
  - `compatibility-layer`: a Wine runtime
  - `integration`: the Wine XR bridge or Steam Play tool
  - `app-host`: the Alyx and Quest hosts, normally supplied by the guest framework (§6)
  - `shell`: Threshold Home
- **Artifact**: one built output with an architecture (`arm64`, `x86_64`, `win64`) and an install target.
- **Release**: a version of a component with artifacts, provenance and requirements.
- **Stack**: a known-working set of releases, e.g. "PS VR2 + Alyx, 2026-10-31". Stacks are what users pick.
- **Profile**: a per-application recipe (§6). It names a stack, or a minimum set of component versions, plus environment and arguments.

### 5.2 Manifest shape (JSON, signed)

```json
{
  "schema": 1,
  "components": {
    "monado": {
      "role": "runtime",
      "sources": [
        {"type": "release", "repo": "NikNakk/monado", "asset": "monado-macos-arm64-{version}.tar.zst"},
        {"type": "git", "repo": "https://github.com/NikNakk/monado", "build": "cmake-preset:macos-arm64"}
      ],
      "install": {"prefix": "~/Library/Application Support/Threshold XR/Components/monado/{version}",
                  "activate": "launchagent:org.freedesktop.monado.service"},
      "detect": {"version": {"embeddedString": "^v\\d+\\.\\d+\\.\\d+(-\\d+-g[0-9a-f]+)?$", "in": "bin/monado-service"}}
    },
    "monado-wine-client": {
      "role": "runtime-client", "arch": "x86_64",
      "requires": [{"component": "monado", "sameBuildTag": true}]
    },
    "dxmt": {
      "role": "graphics-translation",
      "installInto": {"component": "wine", "paths": ["lib/wine/x86_64-unix/winemetal.so", "lib/wine/x86_64-windows/d3d11.dll"]}
    },
    "kosmickrisp": {"role": "vulkan-driver", "install": {"icd": "kosmickrisp_icd.aarch64.json"}}
  },
  "stacks": {
    "psvr2-stable-2026-11": {
      "channel": "stable",
      "releases": {"monado": "v25.1.0-2479-gae2b6d059", "kosmickrisp": "kk-integration@0913fce7", "xrizer": "integration-gaze-02d4229"},
      "verified": {"date": "2026-10-31", "evidence": "alyx 29-minute headset session"}
    }
  }
}
```

### 5.3 Install locations and activation

- **Versioned installs.** Each release installs into its own versioned directory under `~/Library/Application Support/Threshold XR/Components/<id>/<version>/`. A `current` pointer is changed atomically, so rollback is just moving the pointer back. Nothing is deleted until the user prunes old versions.
- **Monado activation** means running that version's own `monado-service-xpc-control install`, which preserves the existing environment. Threshold XR never writes a new plist from scratch. The client-environment agent's `XR_RUNTIME_JSON` gets the same pointer treatment.
- **Existing manual installs** (like `~/.local/monado-psvr2` today) are *adopted*, not moved. They are recorded as `external` releases with their detected version and path. They can be activated and rolled back to, but Threshold XR never modifies or deletes them.
- **Lockstep pairs.** Monado service and its Wine x86_64 client must share a build tag. The manifest expresses this as `sameBuildTag`, and the installer refuses to activate one without the other. Milestone 1 already warns about this mismatch.

### 5.4 Version detection and constraints

Every component declares how to detect its version without running it:

- embedded strings (Monado tag, Wine's `wine-X.Y`)
- ICD `api_version`
- bundle `CFBundleShortVersionString`
- `manifest.txt` (xrizer Windows)
- git `HEAD` for source builds

Constraints use semver ranges where upstream versions mean something (Wine, the OpenXR loader). Otherwise they use exact build identities or git revisions (Monado fork tags, KosmicKrisp, xrizer).

### 5.5 Channels and developer builds

- **stable**: stacks with recorded hardware evidence.
- **experimental**: newer stacks that are built and pass automated checks but have no headset sign-off.
- **local**: anything the developer points at. A local branch build is registered as a release with `source: {"type": "local", "path": "~/Code/monado-2", "revision": "<HEAD>", "dirty": true}`. Selecting it creates a *derived stack* that overrides one entry of a known stack. The UI shows which entries differ from the tested stack, but never blocks the choice. This is how a developer keeps "known-good plus my KosmicKrisp branch" without editing manifests.

### 5.6 Privileged operations

**Use Threshold XR's Monado for All Apps…** on the Home page replaces the loader's active runtime files, `active_runtime.json` and `active_runtime.aarch64.json`, with symlinks to `~/Library/Application Support/Threshold XR/OpenXR/active_runtime.json`. **Use for My Account** links them in `$XDG_CONFIG_HOME/openxr/1` (default `~/.config/openxr/1`), which the Khronos loader checks before every system location, so no password is needed. **Use System-Wide…** links them in the first system folder that already has them, else `/usr/local/share/openxr/1`. These are the only root-owned files Threshold XR changes. It runs the script through `NSAppleScript … with administrator privileges` inside its own process, so the password dialog names Threshold XR and states which files change. Earlier files are kept with `.before-threshold-xr` added to their names. That manifest is user-owned and has absolute library paths. Threshold XR rewrites it whenever its Monado changes, such as on stack activation or rollback, so no further privileges are needed. Threshold XR never registers itself automatically, and it never touches the manifest until the user has registered it once.

### 5.7 Building from source

Source builds run the repository's own build entry points, such as Monado's CMake presets and `rebuild-both`, or DXMT's meson. The installer doesn't reimplement them. They run in a temporary worktree pinned to the stack's revision so the developer's checkout is never touched. Each build records a manifest like Monado's `local-install-*.json`: commit, architecture, SHA-256 of each binary, and the backup path.

### 5.8 Binary releases and installation (decided 16 November 2026)

Implementation and current rollout status: [Dependency releases and installation](dependency-releases.md).

Threshold XR itself installs from Homebrew (a cask in the public `niknakk/threshold` tap).
Its dependencies do **not** use Homebrew: Threshold XR downloads them from GitHub releases
into versioned folders (§5.3). Homebrew keeps one version per formula and upgrades formulae
independently, which defeats pinned stacks and rollback, and it cannot place Windows DLLs or
DXMT into a Wine runtime. The tap's `monado` formula stays for command-line users; Threshold
XR adopts such an install as an `external` release (§5.3), as it does `~/.local/monado-psvr2`.

**Each dependency repository** has a `threshold-release.yml` workflow. Pushing a tag
`threshold-<version>` (or running the workflow on a commit) builds that commit on a macOS
runner and publishes a GitHub release on that tag with:

- one archive per artifact, `<component>-<version>-<platform>.tar.xz`, where `<platform>`
  is `macos-arm64`, `macos-x86_64` (Rosetta, the Wine side) or `windows-x86_64`. Archives
  contain a single top-level folder, relative symlinks only, and no absolute paths:
  library references use `@rpath`/`@loader_path`, and manifests (OpenXR runtime JSON,
  Vulkan ICD) use relative `library_path`s;
- `threshold-release.json`, the release's manifest:

```json
{
  "schema": "threshold-xr/release-1",
  "component": "monado",
  "version": "25.1.0-2500-ga185d42d5",
  "repository": "NikNakk/monado",
  "commit": "a185d42d56ffdb004d3e2a1bb6d149d3c487e58b",
  "built": "2026-11-16T10:00:00Z",
  "workflow_run": "https://github.com/NikNakk/monado/actions/runs/…",
  "provides": {"build_tag": "v25.1.0-2500-ga185d42d5"},
  "artifacts": [
    {"name": "monado-25.1.0-2500-ga185d42d5-macos-arm64.tar.xz", "platform": "macos-arm64",
     "sha256": "…", "size": 12345678, "role": "service"},
    {"name": "monado-25.1.0-2500-ga185d42d5-macos-x86_64.tar.xz", "platform": "macos-x86_64",
     "sha256": "…", "size": 2345678, "role": "wine-client"}
  ]
}
```

Versions are the component's own identity where it has one (Monado's `git describe`, which
is also the IPC build tag; Wine's CrossOver version plus our revision), otherwise
`<upstream base>-<yyyymmdd>-g<commit7>`.

**Signing.** For now releases are signed ad hoc (arm64 Mach-O files always carry at least a
linker signature) and not notarized. Threshold XR downloads with `URLSession`, which adds no
quarantine attribute, so the files load without Gatekeeper prompts. A Developer ID signature
and notarization can be added to the same workflows later; the Homebrew cask for Threshold
XR is the one place an ad hoc signature shows (macOS asks the user to approve the app once
in System Settings).

**Integrity.** A stack (§5.2) names each component's release tag and the SHA-256 of its
`threshold-release.json`; that file gives each archive's SHA-256. Threshold XR verifies both
before unpacking, so a stack published from the threshold-xr repository pins every byte it
installs. Workflows also record build provenance with GitHub artifact attestations.

**Components and their artifacts:**

| Component | Repository | Artifacts |
| --- | --- | --- |
| `monado` | NikNakk/monado | service prefix (`macos-arm64`), Wine client (`macos-x86_64`); same build tag |
| `kosmickrisp` | NikNakk/mesa | Vulkan ICD and library (`macos-arm64`) |
| `xrizer` | NikNakk/xrizer | OpenVR runtime for native apps (`macos-arm64`), and for Wine (`windows-x86_64`) |
| `klepton` | NikNakk/Klepton | guest loader (`macos-arm64`) |
| `dxmt` | NikNakk/dxmt | DLLs (`windows-x86_64`) and `winemetal.so` (`macos-x86_64`), installed into a Wine runtime |
| `wine` | NikNakk/wine-crossover | CrossOver Wine runtime with WoW64 (`macos-x86_64`) |
| `threshold-wine-xr` | NikNakk/threshold-wine-xr | Wine XR bridge (`macos-x86_64`, `windows-x86_64`) for NotProton compositions; macos-wine-xr's Steam Play tool is retired |

threshold-runtime has been public since 7 December 2026 but is not yet released as a component;
its hosts and applications keep coming from the local workspace (§6). Activating a published
stack keeps the runtime hosts already selected, because stacks do not carry them. The
alyx-native workspace stays private.

### 5.9 Curated stacks and first-run setup (proposed 6 December 2026)

**Problem.** §5.8 gives every component its own release and lets Threshold XR install
each one, but a new user still has to know which components they need and which versions
work together. They also have to know that installing a component doesn't make it the
running one, and then set up Rosetta, CrossOver and NotProton in the right order. The
mechanics work; a typical user can't find the path through them.

**Not chosen: monolithic releases.** We considered packaging everything except Wine and
NotProton into one archive on the threshold-xr repository and rejected it:

- The hardest steps (CrossOver, Rosetta, NotProton and its Rosetta runner) would stay
  outside the archive, so it wouldn't remove the steps where users get stuck.
- A fix to one component would mean rebuilding, re-signing and re-downloading every
  component. Today it is one fork release and an Update button.
- threshold-xr would become the distributor of every binary in the archive, with each
  licence's obligations (source offers for LGPL components in particular). At the moment
  each fork publishes its own source next to its binaries.
- It would duplicate payloads that §5.3's versioned folders already share between stacks.

**Decision: stack releases published from threshold-xr.** The stack format (§5.2,
`threshold-xr/stack-1`) already pins each component release by manifest SHA-256. We
publish those stacks as releases of the threshold-xr repository itself:

- Tag `stack-<channel>-<yyyymmdd>`. The app offers the newest stack on the channel the user
  follows, and lists recent experimental ones to go back to. Changes are tried with local
  overrides, assembled into an experimental stack, then promoted to stable
  ([the steps](../release/stacks/README.md)). Named variants
  (`stack-experimental-foveation-20261209`) are no longer published. The assets are `threshold-stack.json` and a short
  `VERIFIED.md` recording the hardware evidence (headset, applications, session length).
  The binaries stay on the forks' releases.
- Two channels, as in §5.5: **stable** (hardware evidence recorded) and **experimental**
  (built, automated checks pass, no headset sign-off). Threshold XR follows the newest
  stable release by default and shows experimental only when the user opts in.
- A stack release covers the components Threshold XR installs: Monado with its Wine
  client, xrizer, KosmicKrisp, Klepton, DXMT and the Wine XR bridge. The Windows side is
  composed on top of the user's own NotProton and CrossOver install, using the existing
  Compose Plugin flow. The stack records the minimum and tested versions of those, not
  the runners themselves (see Decisions below).
- Optionally, CI can attach an offline archive built from exactly the stack's pins, for
  machines without network access. It is a by-product of the stack, never a separate way
  to release, and it is subject to the licence point above.

To the user, "Threshold XR 2026-12 stable" is one release with one version, even though
its files come from several repositories.

**Setup assistant.** On first launch, or whenever a required check fails, Threshold XR
opens a setup assistant instead of the Components view. Each step has a detector, a single
action that fixes it, and a state (done, needs action, skipped, not applicable). Most
detectors already exist on Home, Components and Diagnostics.

| Step | Detects | Action |
| --- | --- | --- |
| VR components | No active managed or adopted stack | Install and activate the current stable stack (below). **Update…** appears only for a stack newer than the active one |
| VR service | LaunchAgent missing or unloaded | Load it with `launchctl bootstrap` ([development guide](development.md#key-decisions), key decision 3) |
| Default VR runtime | System and session registrations don't point at the active Monado | Explain the change, then fix it with the one admin prompt in §5.6 |
| Headset | No known headset on USB | Show how to connect it. This step can be skipped; setup does not depend on it |
| Rosetta (Windows games only) | Rosetta not installed | Link to Apple's instructions, then check again |
| Apple command line tools (Windows games only) | No `python3` in the folder `xcode-select -p` names | Open Apple's installer, then check again |
| CrossOver and NotProton (Windows games only) | Missing, or older than the stack's minimum or the plugin's own NotProton floor (1.3.0); newer than tested is shown as untested | Link to CodeWeavers and NotProton, then check again |
| Threshold XR plugin for NotProton (Windows games only) | No NotProton composition for the active stack | Run Compose Plugin with the stack's defaults and the detected runner |

The Windows rows appear only after the user chooses "I want to play Windows VR games
from Steam". Someone who only uses native apps never sees them.

**Installing a curated stack also activates it.** In §5.8, installing makes files
available and changes nothing that runs. That stays true for single components and
for **Install Stack from Manifest…**. A stack installed from the assistant or from a stable or
experimental stack release instead installs and activates in one operation:

1. Download and verify every component (unchanged from §5.8). Nothing is activated
   unless every component succeeds.
2. Record what is active now (the LaunchAgent, client environment, `current` pointers
   and any NotProton composition) as a rollback point.
3. Activate as in §5.3: run the stack's `monado-service-xpc-control install`, move the
   pointers, and update the client environment.
4. Run the passive readiness check (§2 decision 2). If the runtime doesn't become ready,
   offer to roll back to step 2's record.

Updating to a newer stable stack works the same way. It is offered, never automatic, and
the previous stack stays installed for rollback.

**Developer controls are hidden by default.** A **Show developer options** preference
(default off) shows Local Build Overrides, Component Releases, Build Snapshots and
Advanced Setup in Components. Component details also show the search path and saved
versions. Turning developer options off keeps existing selections and saved versions.

**Decisions (6 December 2026).** These were open questions in the first draft.

- **KosmicKrisp is public.** `NikNakk/mesa` is a public repository with public releases,
  and stable stacks pin it. The release build copies Mesa's licence texts (`licenses/`
  and `docs/license.rst`) into each archive. [distribution.md](distribution.md) is updated.
- **Wine runners are tested with a stack, not pinned in it.** Stable stacks do not pin the
  `wine` component. A stack with the Windows bridge records, in its `windows` block, the
  minimum supported CrossOver build and NotProton version for Steam Play, and the runners it
  was tested with: CrossOver plus NotProton combinations, and open-source Wine versions for
  standalone applications. The assistant blocks only below the minimum. Newer versions are
  allowed and shown as untested; the tested combination is shown as such.
- **Stable sign-off is the repository owner's.** The publish workflow refuses a stable stack
  run by anyone else; anyone with write access can publish experimental stacks.
  `VERIFIED.md` carries the owner's evidence text as written, with no fixed format yet.

**Implementation order.**

1. Publish stack releases: a CI job on threshold-xr that turns a reviewed stack JSON into
   a `stack-*` release, and discovery of the newest release per channel.
2. Install with activation and rollback for curated stacks.
3. The setup assistant, starting with the native rows; the Windows rows reuse the
   existing Windows setup checklist and Compose Plugin.
4. The **Show developer options** preference.

**Implementation status (6 December 2026).** All four steps are built; no stack has been
published yet.

- Publishing: commit a stack made with `release/make-stack.py --id stack-<channel>-<yyyymmdd>`
  to `release/stacks/`, then run the **Publish a stack release** workflow
  (`.github/workflows/stack-release.yml`). `release/prepare-stack-release.py` checks the ID,
  channel and evidence, requires Monado, xrizer and KosmicKrisp, and downloads every pinned
  manifest to compare its SHA-256. The release is uploaded as a draft, then published;
  existing tags are never replaced. Experimental stacks are published as prereleases.
- Discovery: `StackReleaseCatalogue` reads the newest valid release per channel, skips
  drafts (and prereleases for stable), and rejects a stack whose file differs from the
  release asset, whose ID or channel differs from its tag, or which is stable without evidence.
- Install and activate: `CuratedStackSetup` reuses an installed stack with the same ID only
  if its pins are identical, otherwise installs it, then activates it with
  `StackActivation`. An installed Threshold XR plugin requires a matching composition
  on release changes. Automatic composition errors stop the switch before service changes.
  A first-time native setup can proceed without a configured NotProton runner. See the
  [shared-stack baseline and remaining work](shared-stack-consolidation.md).
- The assistant opens at launch when a required step needs attention (unless developer
  options are on), and from **Set Up…** in the toolbar. It replaces the old first-run
  Windows requirements sheet. `threshold-xr --snapshot DIR --snapshot-setup [--windows]`
  renders it.

Differences from the design above:

- The readiness check after activation is the one activation already makes: launchd must
  have registered the stack's Monado executable and the client environment must have
  updated, or the previous configuration is restored. Monado is on-demand, so it is not
  listening after activation and a socket check would always fail. Rollback stays available
  from **More → Roll Back or Switch Stack…**.
- The OpenXR registration step explains the problem but has no fix button. There is still no
  privileged helper for the system registration (§5.6), and activation already selects
  Monado for the login session.
- **Show developer options** hides Install Stack, GitHub Builds, Shared Builds, Set Up Wine,
  Installed Releases, launch-stack selection, Installed Versions and detection paths.
  **Activate or Roll Back…** and **Detect Again** stay visible.

## 6. Applications and the guest-app framework boundary

The Alyx and Monado pacing work has moved the guest-app framework into its own repository, `~/Code/threshold-runtime` (NikNakk/threshold-runtime, MIT; public since 7 December 2026): the Linux guest layer (`linux/`) and Android guest layer (`android/`, formerly `alyx-native/quest-host`) on Klepton, per-app fixes, launch and record tools. Launchers find it through `THRESHOLD_RUNTIME`; builds still go to the `THRESHOLD_WORKSPACE` (default `~/Code/alyx-native`). Threshold XR's Quest host detection follows both. Profiles will carry `monado.build_tag`, read from the built binaries (the compiled-in version can lag the source), alongside the commit, branch, build directory and `service: isolated|installed`. Threshold XR should treat that framework as an external provider of applications:

1. **The framework publishes app profiles.** Each profile is a machine-readable file giving the guest type, host binary, Vulkan driver, the Monado settings it needs, launch arguments and exact component revisions. Today `run-alyx-profile` plus `source-revisions.json` hold this information.
2. **The framework provides one launch command** that reports status in a machine-readable form (started, running, exited, crashed), plus the run directory and log paths.
3. **Threshold XR reads the profiles, calls the launch command, shows status**, and manages Monado and its settings. It knows nothing about how the guest loader works.
4. **Bundling.** Threshold XR can ship tested builds of the framework, Monado and KosmicKrisp as one *stack* (§5.1), with each profile recording the exact versions it needs.

This keeps several things separate:

- release cadences
- the MIT credits for VeRantyx and Klepton
- game-specific fixes and data
- xrizer's GPL (it stays a separately built library loaded by applications)

Milestone 1 already follows this: it only *reads* `run-alyx-profile` to show which builds are in use, and launches nothing from the framework.

**Implemented 15 November 2026.** threshold-runtime publishes profiles (`profiles/<id>.json`) and one launch command, `bin/threshold-run`, with a JSON-lines status file (started, stopping, exited with exit code, signal, stopped-by and crashed). Threshold XR lists them with `threshold-run --list --json` (`FrameworkCatalog`), adds them to the Applications list as `.frameworkProfile` targets, blocks launches whose components are missing, and starts them through `FrameworkLauncher`, which maps the status file to a `ProcessExit` (a guest crash is a crash even when threshold-run itself exits normally). Component discovery still reads `run-alyx-profile` for the builds in use.

Quest imports now use a separate runtime-owned preparation boundary, `android/tools/quest_import.py`. Inspection (`threshold-runtime/apk-inspection-1`) returns package/version, architecture and XR evidence, a selected adapter, requirements and unsupported reasons without running guest code. Preparation (`threshold-runtime/apk-preparation-1`) rechecks the copied APK, stages it with the adapter, and emits an ordinary `app-profile-1` profile. Existing pins retain their role as byte identity/provenance; receipts record the adapter and content inputs. Successful preparation does not assert headset validation. Threshold XR presents the runtime's requirements and publishes the profile only after success. Unity OpenXR and the hash-pinned SourceVR release are the first adapters; SourceVR's content staging stays in its existing native preparer. Engine rules and launch defaults are not duplicated in Swift.

Milestone 2's launcher should be a thin `ApplicationLauncher` protocol, with three implementations:

- framework launch command (Alyx, Quest apps)
- plain `.app` or executable (native OpenXR apps)
- Windows runner (`run-windows-game.zsh <appid>`)

The `alyx-host` and `quest-host` components in Threshold XR then become "provided by framework X" rather than things Threshold XR installs.

## 7. Proposed Milestone 2

1. **Applications.** *Done for native apps:* direct launch through `ApplicationLaunching` (`DirectLauncher` for bundles and executables), followed by `LaunchCoordinator` with status, crash detection and per-launch logs. threshold-runtime applications launch through `FrameworkLauncher` (§6). Threshold XR and Threshold Home share the application list (`ApplicationCatalog`: `apps.json`, threshold-runtime's applications, and the VR games macOS Steam has installed, started through Steam) and the process launcher (`DirectLauncher`); Home adds only the headset handoff. The shared `apps.json` catalog and runtime profiles now have editors in Threshold XR. Still to come: the Windows runner behind the same protocol.
2. **Live readiness.** Watch launchd job state with a `DispatchSource` process monitor on the service PID, instead of polling every 3 s.
3. **Headset controls.** Add recentre and floor calibration (the `mnd_root_recenter_local_spaces` family) and brightness, gated by the same connection-safety policy.
4. **Component manifest, read-only first.** Add the manifest format, adopt existing installs as `external` releases, and show the "known stack vs. installed" comparison. Install and rollback come after that.
5. **Shared Monado control package.** Extract one libmonado wrapper shared by SwiftXR Shell and ThresholdCore. This is coordinated work in SwiftXR.
6. **Hardware checks.** Exercise live Start/Stop/Restart and reload with the headset attached. Record runtime readiness timings and confirm the idle-exit interaction on hardware.
