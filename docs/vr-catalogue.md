# VR game catalogue

`catalogue/` holds a machine-readable list of PC games that can be played in VR:

- native VR releases
- dedicated flat-to-VR mods
- UEVR and other injectors
- engine replacements

It also records what Threshold XR has actually run. The app shows it on its VR Catalogue page (see [In the app](#in-the-app)). Nothing in it installs a mod, downloads a binary or runs a script.

## Layout

| Path | What it is | Edited by |
| --- | --- | --- |
| `catalogue/curated/games/<game>.json` | Games, editions and VR implementations checked by hand | people |
| `catalogue/curated/overrides.json` | Corrections to imported records | people |
| `catalogue/compatibility/<game>/<id>.json` | One Threshold XR result for one configuration | people |
| `catalogue/sources/<source>.json` | Normalised snapshot of one upstream source | `vrcat.py refresh` |
| `catalogue/catalogue.json` | Everything merged | `vrcat.py build` |
| `catalogue/schema/*.schema.json` | JSON Schemas for all of the above | people |
| `catalogue/vrcat.py`, `catalogue/tools/vrcat/` | The tool | people |
| `catalogue/tests/` | Offline tests and fixtures | people |

The tool needs only the system Python 3.9 and no packages. The schemas use a subset of JSON Schema 2020-12, and a small validator in `tools/vrcat/jsonschema.py` checks them.

## Model

**Game:** a work people buy and play, such as `skyrim` or `half-life-2`.
- Its ID is a stable slug.
- Games found only through an upstream source are named `steam-<appid>`.
- A curated file can later take one of these over without breaking references, because the old ID becomes an alias.

**Edition:** one purchasable form of a game, with its store identifiers.
- Store identifiers cover Steam AppIDs, GOG product IDs, Epic, itch, Microsoft and others.
- An edition can also record platforms, executables with their architecture, graphics APIs, and whether it has native VR.
- Skyrim shows why editions are needed. Special Edition (489830) and Skyrim VR (611670) are separate purchases of one game. A Skyrim VR mod is offered only to someone who owns 611670.

**Implementation:** one way to play a game in VR.
- Its `type` is one of `native`, `dedicated_mod`, `uevr`, `engine_replacement`, `generic_injector` or `other`.
- Curated implementations are named `<game>/<slug>`. Imported ones keep their source key, for example `pcvr-mods-hub:subnautica-vr`.
- It can record its XR APIs, stereo method, tracking, motion controls, room scale, graphics APIs, dependencies, restrictions and maturity.
- It can also record the editions it supports, its distribution, release and licence. A VR conversion sold as its own Steam app (Half-Life 2: VR Mod, 658920) gives that AppID under `distribution`, separate from the game it needs.

**Compatibility record:** one Threshold XR run of one implementation in one configuration. It records:
- the route and the environment (headset, Wine, translation layers, component versions, foveation and settings)
- results and known issues
- at least one piece of evidence

The catalogue summarises the latest observed result per route under each implementation's `txr`.

Unknown values are left out or written as `unknown`; nothing is guessed.
- A missing `editions` list means the supported editions are not recorded. It does not mean "all".
- An engine alone is never evidence that a VR route works. No UEVR entry is generated from an engine name.

### Precedence

Highest first:

1. `curated/overrides.json`: `set`, `steam_appid`, `game`, `exclude`
2. curated game files
3. upstream facts, in this order:
   - GitHub (release and licence)
   - the Steam store (name, platforms, VR categories)
   - the PCVR Mods Installer Hub (mod details)
4. classification rules applied to upstream data, shown as `rule:…` in provenance

Precedence works like this:
- A lower-precedence value never replaces a higher one.
- When two sources disagree on a substantive field, the higher one is kept and the disagreement is listed under `conflicts`. Substantive fields are type, editions, XR APIs and controls, licence, distribution and restrictions. Wording differences in names and descriptions are not listed.
- Every implementation and game has a `provenance` map from field to source.

### Identity rules for imported records

AppIDs are matched conservatively.

| Hub record | Result |
| --- | --- |
| `SteamId` equal to its single `OriginalGameAppIds` entry | Joined to that AppID's game |
| `SteamId` among several `OriginalGameAppIds` | Joined to `SteamId`. The others are listed under `conflicts` as `related-appids` for review. |
| `SteamId` and `OriginalGameAppIds` disagree | Not joined. Listed under `unresolved` with both candidates. |
| A separate Steam app (`Type: steam`) | Not joined to a base game, because the hub does not record one. Listed under `unresolved` unless a curated implementation claims it. |
| No AppID | A placeholder game (`hub-<key>`, `identity: unresolved`) with any GOG or Epic IDs, listed under `unresolved`. Many of these are emulator ports with no Steam release. |

The Steam store data is checked against these matches:
- An AppID the store no longer lists is reported as `appid-unlisted`.
- An AppID the store answers with another app is reported as `appid-redirect`.
- A Steam name that shares no distinctive word with the hub title, and does not contain it once spaces and punctuation are removed, is reported as `name-mismatch`. Accents, case, trademark signs, dotted initials and edition words are ignored, so `F.E.A.R.`, `BioShock™` and `Spiderman`/`Marvel’s Spider-Man` all match; an abbreviation such as `GTA IV` is still reported.

## Sources

| Source | Status | Format | Licence and handling |
| --- | --- | --- | --- |
| [PCVR Mods Installer Hub](https://github.com/Mr-Nlce/PCVR-Mods-Installer-Hub) | **Used** (`pcvr-mods-hub`) | `Core/Modules/Catalog.json`, about 430 entries, read at a pinned commit | MIT ([notice](third-party/PCVR-Mods-Installer-Hub-MIT.txt)). Only factual fields are kept: names, AppIDs, GOG and Epic IDs, controls, room scale, VR labels, repository and links, dates and the author's one-line note. Store blurbs (`GameInfoText`), media and installer steps are dropped. Its PowerShell installers are never fetched or run. |
| [awesome-flat2vr](https://github.com/jrejaud/awesome-flat2vr) | **Used, after review** (`awesome-flat2vr`) | `data/ports.json`, about 520 ports (about 415 for a PC), read at a pinned commit | CC0, and its contributing guide invites other tools to use `data/ports.json`. Almost every entry is written by its daily discovery bot, which uses a language model and commits without review, so a port reaches the catalogue only after a person matches it to a game (see [Reviewing awesome-flat2vr ports](#reviewing-awesome-flat2vr-ports)). Only facts are kept: names, games, category, platform, status, controls, authors, version and date, https links, licence, who added it and when it was last checked. Standalone-only ports, notes, known bugs, required files, prices, images (mostly store art it cannot license) and review links are dropped. Downloads are never fetched. |
| Steam store `appdetails` | **Used** (`steam-store`) | JSON per AppID, no key needed; about 1.6 s between requests | An undocumented public endpoint. Only facts are kept: AppID, name, type, platforms and the VR categories (31 VR Support, 53 VR Supported, 54 VR Only, 52 Tracked Controller Support). Descriptions and images are not stored. Only AppIDs the catalogue already uses are looked up. |
| GitHub REST API | **Used** (`github-releases`) | Repository and releases JSON | Facts only: SPDX licence, archive state, newest release tag and date. In Actions it uses the workflow's own token; locally it uses `GITHUB_TOKEN` or `GH_TOKEN` if set, and works without one at a lower rate limit. |
| [UEVR](https://github.com/praydog/UEVR) | Reference only | No compatibility database | Its licence now reads "All rights reserved". Nothing is copied. UEVR entries come from the sources above or from curated files. |
| [UEVR Easy Injector / UEVRDeluxe](https://github.com/oduis/UEVRDeluxe) profile database | **Rejected** | Private web API | Its README asks other apps not to use the backend database. The code is "All rights reserved". |
| [uevr-profiles/tools](https://github.com/uevr-profiles/tools) | Deferred | A collector of profiles from Discord, uevr-profiles.com and UEVRDeluxe | The repository is Unlicense, but the profiles are other people's work with unclear terms. It was last updated in March 2026. Link to profiles; do not redistribute them. |
| Flat2VR (website and Discord) | Deferred | Web pages and Discord, no structured feed | No reliable machine-readable form and no stated data licence. Reference it from curated files rather than scraping it. |
| Individual mod repositories | Used through `github-releases` | GitHub releases | Release metadata only. Release assets are never downloaded. |
| Steam Frame lists (vr.org, awesome-steam-frame) | Deferred | Web page / Markdown | Useful for Android and Linux ARM64 routes; see `alyx-native/docs/other-xr-games.md`. Not yet a source. |

Threshold XR's own evidence comes from its documents and its sibling repositories:
- `README.md` (the PS VR2 check)
- threshold-runtime `docs/android/quest-sourcevr.md`
- threshold-wine-xr `docs/talos-foveation.md`
- threshold-native-xr `docs/uevr-macos.md`
- the private alyx-native `docs/testing-status.md` and `docs/query-compat-performance.md`

Each record names its evidence, and private evidence is marked `"public": false`.

## Regenerating

```bash
python3 catalogue/vrcat.py refresh
```

```bash
python3 catalogue/vrcat.py build
```

```bash
python3 catalogue/vrcat.py validate
```

```bash
python3 -m unittest discover -s catalogue/tests
```

`refresh` runs the hub and awesome-flat2vr first, then Steam and GitHub. The Steam and GitHub lookups cover the AppIDs and repositories that the hub, the curated files, the overrides and the reviewed awesome-flat2vr ports name. A refresh never leaves a worse snapshot behind:

- **Source fails:** if a source fails, returns no records, or is not JSON, its previous snapshot stays.
- **Source shrinks:** if the hub returns fewer than 80% of its previous records, the previous snapshot stays. Use `--allow-shrink` once you have checked the drop.
- **One lookup fails:** that AppID or repository keeps its previous record. If more than half the lookups fail, the whole source fails.
- **Only the revision moved:** if the records are unchanged at a new upstream commit, the file is not rewritten, so there is nothing to review.

The snapshots hold no retrieval times, so a weekly run with nothing new changes no files.

`build --check` fails when `catalogue.json` is not what `build` would write. The tests include the same check. `diff OLD.json` prints a Markdown summary of games, implementations, compatibility records, unresolved records and conflicts that were added, removed or changed. Release and provenance-only changes are counted separately as minor. With `--exit-code` it exits 1 when something substantive changed and 0 when only minor changes did, like `git diff --exit-code`.

### Weekly workflow

`.github/workflows/vr-catalogue.yml` runs every Monday and can also be started by hand. It refreshes, builds, tests and summarises. When something substantive changed, it force-pushes `automation/vr-catalogue-refresh` and opens or updates one pull request with the summary as its body. Substantive means:
- a game or implementation was added, removed or changed outside its release, provenance, aliases, description, authors or project
- a compatibility record was added, removed or changed status
- an unresolved record or conflict appeared or went away

A week with only new mod releases or other minor changes leaves the pull request alone; those changes are included the next time something substantive happens. The branch is rebuilt from the default branch every time, so there is only ever one pull request, it always shows everything since the last merge, and it can stay open for as long as you like. While nobody merges it, the default branch keeps the last catalogue someone reviewed.

- It uses only the workflow token, with `contents: write` and `pull-requests: write`.
- It never merges anything.
- Pull requests opened with the workflow token do not start other workflows. To get Desktop CI on such a pull request, push to the branch or close and reopen it.

## Adding a game or implementation

Create `catalogue/curated/games/<id>.json` (schema `threshold-xr/vr-catalogue-game-1`). The file name must match the ID:

```json
{
  "schema": "threshold-xr/vr-catalogue-game-1",
  "id": "outer-wilds",
  "name": "Outer Wilds",
  "editions": [{"id": "steam", "stores": {"steam": [753640]}}],
  "implementations": [{
    "id": "nomaivr", "name": "NomaiVR", "type": "dedicated_mod", "editions": ["steam"],
    "project": {"repository": "Raicuparta/nomai-vr"},
    "requirements": {"loaders": ["OWML"]},
    "source_refs": [{"source": "pcvr-mods-hub", "key": "outer-wilds-vr"}]
  }]
}
```

- An AppID can belong to only one curated edition; the build refuses duplicates.
- `source_refs` claims upstream records. The hub's `outer-wilds-vr` then fills in fields the curated file leaves out, instead of becoming a second implementation. Its old ID stays as an alias.
- Add `references` with a `checked` date for anything you looked up by hand.

To correct an imported record without taking it over, add an entry to `curated/overrides.json`:

```json
{"target": {"source": "pcvr-mods-hub", "key": "liberty-city-vr"}, "steam_appid": 12100,
 "reason": "The mod needs GTA III's files (gta3.exe).", "checked": "2026-12-07"}
```

An override can do four things:
- `exclude`: leave the record out
- `steam_appid`: settle its base game. The build then stops reporting that record's other AppIDs (`related-appids`) and a title that differs from Steam's (`name-mismatch`), since the person who wrote the override has already checked both.
- `game`: attach it to a curated game
- `set`: replace fields by dotted path, for example `{"xr.apis": ["openxr"]}`

An override whose record has gone upstream is reported as `stale-override`.

## Reviewing awesome-flat2vr ports

awesome-flat2vr is written mostly by a bot, so its ports are leads, not facts. The build never attaches one to a game by itself:

- **Not yet reviewed:** the port is listed under `unresolved` and adds nothing. When exactly one catalogue game has the same name, the entry names it (`game`) with its Steam AppIDs.
- **Matched:** an override with `game` or `steam_appid` attaches it.
  - If the game already has the same port, by repository, link or name, the listing only fills in fields that route leaves out, at the lowest precedence. Its key becomes an alias.
  - Otherwise it becomes a new route, `awesome-flat2vr:<key>`, with a `listing` field. The app shows it as "Listed by awesome-flat2vr, not checked".
- **Excluded:** an override with `exclude` leaves it out for good.

A port for several games is reviewed once per game, as `<slug>.<game slug>`.

The matching is only as good as the names. Two games can share a name, such as Doom (1993) and DOOM (2016), so check each same-name match. To see what is waiting:

```bash
python3 catalogue/vrcat.py review
```

To accept matches, which writes overrides to `curated/overrides.json`:

```bash
python3 catalogue/vrcat.py review accept alan-wake-vr bendyvr=steam-622650 hatvr=253230 some-port=exclude
```

- `KEY` accepts the game with the same name.
- `KEY=GAME` names a catalogue game. A game known only by its Steam AppID (`steam-<appid>`) is written as `steam_appid`, since a curated file can later take that game over under another ID.
- `KEY=APPID` names the base game's Steam AppID; the build creates the game if the catalogue lacks it.
- `KEY=exclude` leaves the port out.
- `--all-same-name` accepts every same-name match at once. Check the result with `git diff` before you commit.

A curated implementation can also claim a port with `source_refs` (`{"source": "awesome-flat2vr", "key": "mirrors-edge-vr-mac"}`), as it can a hub record. The port's details then fill in what the curated file leaves out, and it leaves the review list.

Then run `build`. Accepting a match confirms the game, not the port: its details stay as the listing gives them, and its status stays Untested until Threshold XR runs it.

## Recording a Threshold XR result

Add `catalogue/compatibility/<game>/<id>.json` (schema `threshold-xr/vr-compatibility-1`). Name it by date and configuration, for example `2026-11-24-notproton-foveation`. The app's **Record Result** form writes these for you (see [Recording results in the app](#recording-results-in-the-app)).

| Status | Meaning |
| --- | --- |
| `untested` | No observed run. Also the summary for a route with only proposed or inferred records. |
| `blocked` | Cannot start or reach the game for a known reason |
| `launches` | Starts; no VR session yet, or VR not confirmed on a headset |
| `vr_functional` | Stereo VR with head tracking on a headset, with notable problems |
| `playable` | Played on a headset for a meaningful session without serious problems |
| `verified` | Playable, and recorded as a release stack's hardware evidence |
| `regression` | Worse than an earlier result on the same route. Usually derived: the summary marks `regression: true` when the latest observed status ranks below an earlier one. |

Rules for records:

- **`basis`**: `observed` means someone ran it. `inferred` and `proposed` are for configurations nobody has run yet; they never count as a result.
- **Dates**: `recorded` is when the record was written; `observed` is when the run happened, if known.
- **Evidence**: at least one of `document`, `run`, `log`, `issue`, `commit` or `report`. A `report` is the account of the person who ran it, for a run nobody wrote up; its `note` says who reported what, and when. Prefer a document or log where one exists, and add it alongside.
- **Measurements**: copy numbers only from a log or document, and say where they were measured (`results.measured_where`). Do not round them or fill gaps.
- **Other platforms**: a result on Windows or Linux is not a Threshold XR result.
- **Launch configuration**: refer to the existing launch configuration under `launch_profile` instead of copying it:
  - `threshold-runtime-profile`: `profiles/<ref>.json` in threshold-runtime (alyx, sourcevr, openbrush)
  - `native-xr-game`: `games/<ref>.json` in the threshold-native-xr package (stray, dead-island-2)
  - `notproton-composition`: the runner variants of a NotProton plugin composition
  - `steam-vr-mod`: a `SteamVRMod` case in `Sources/ThresholdCore/Steam/SteamVRMod.swift` (`uevr`, `blackMesaVR`)
  - `steam-launch`: Steam launch options

## Matching a library

```bash
python3 catalogue/vrcat.py match library.json
```

```bash
python3 catalogue/vrcat.py match library.json --json --type uevr --motion-controls yes
```

Two input formats are accepted:

- **Steam export:** `{"steamid64": "…", "games": [{"appid": 753640, "name": "Outer Wilds"}]}`.
- **Any store:** `{"schema": "threshold-xr/game-library-1", "games": [{"store": "gog", "id": "1207658930"}]}`.

The account ID and export time are not copied into the result. Keep library exports out of this repository. The catalogue holds no personal identifiers, credentials or ownership data, and the tests use made-up IDs.

Filters can be combined, and each can be given more than once:
- `--type`
- `--status` (any route)
- `--graphics-api`
- `--xr-api`
- `--motion-controls`
- `--architecture`

Each match lists implementations for the owned edition. It also lists, under `other_editions`, those that need an edition the library does not contain (for example Skyrim VR for a Special Edition owner). Owning a VR conversion's own Steam app (HL2: VR Mod) also counts as a match.

### Games bought outside Steam

A game is matched by any of its editions' store identifiers, not only by Steam AppIDs:
- **GOG and Epic:** the hub's GOG product and Epic app IDs become `gog` and `epic` editions of the game, and the hub's implementation is marked as supporting them.
- **Other stores:** itch, Microsoft and other store IDs are supported in curated files.

What is still missing:

- **Mod support by store.** Many mods support only one store's build. NomaiVR's hub entry says the Xbox/Game Pass edition needs separate preparation. Record this per implementation with `editions`, and leave unsupported editions out.
- **Detecting local copies.** Threshold XR should eventually find installed copies itself, Steam-free ones included, so no export is needed. Each store leaves a different marker:
  - GOG installs leave `goggame-<productid>.info` in the game folder, including inside CrossOver bottles and other Wine prefixes.
  - Epic leaves `.egstore` manifests and `LauncherInstalled.dat`.
  - Steam libraries inside a bottle have their own `libraryfolders.vdf` and `appmanifest_<appid>.acf`. `SteamLibrary.swift` already reads these for macOS Steam.
  - For DRM-free copies with no marker, editions can carry `executables` (path, architecture, optional SHA-256) as a fallback fingerprint. The hub's `GameExe` is already imported there.
- **Ownership is not enough for some purchases.** Bundles, family sharing and subscriptions need care. A Game Pass copy is usually a locked-down UWP install that most injection mods cannot touch.

## Adding a source adapter

1. Subclass `Source` in `tools/vrcat/sources.py`.
   - Set `id`, `name`, `url`, `licence`, `minimum_records` and, for per-item lookups, `lookup_source = True`.
   - Implement `fetch(http, context)` so it returns `(records, revision, warnings)`. Keep the parsing in a separate method that takes bytes, so it can be tested on fixtures.
   - Records need a unique `key`. Sort them, and keep only factual fields you are allowed to redistribute.
2. Register it in `SOURCES`. `refresh` runs sources in that order.
3. Teach `build.py` what its records mean (an `apply_<source>` method).
   - Put values in with `Entity.put(path, value, source)`, so precedence, provenance and conflicts work.
   - Add the source to `UPSTREAM_PRIORITY`.
4. Add fixtures and tests for:
   - parsing
   - malformed input
   - an empty response
   - a failed lookup
5. Document its licence and limits in the table above.

Do not scrape web pages when a source has no stable machine-readable form. Curate from it instead, with `references`. Never use a language model as an unattended source of compatibility facts.

## Limitations

- **awesome-flat2vr types:** a `mod` is recorded as a dedicated mod, a `source-port` as an engine replacement and a `profile` as UEVR (`rule:flat2vr-category-...` in provenance). Its `alpha` status is recorded as work in progress, and `3dof` or `mixed` controls as partial motion controls.
- **Classification:** hub implementation types come from rules (labels such as UEVR, R.E.A.L. VR, REFramework, ROM, Wabbajack; otherwise game-specific mod). `provenance.type` shows which rule applied. R.E.A.L. VR is recorded as alternate-eye rendering.
- **Controls:** the hub's controls flag (`MC`, `GP`, `VRGP`, `BOTH`) is the only motion-control source. `VRGP`, controllers acting as a gamepad, is recorded as no motion controls.
- **Store data:** XR APIs come only from explicit OpenXR and OpenVR labels. Steam's "SteamVR" is a runtime, not an API, and is not mapped. Steam's VR categories mark native VR. They can be missing for older titles.
- **Editions from the hub:** imported games get one `steam` edition. Game versions supported by a mod (for example "Outer Wilds 1.1.10 or newer") are not parsed out of free text.
- **Threshold XR records:** they cover the games Threshold XR has run so far. Hub entries have no Threshold XR record and show as `untested`. Most Windows mods depend on DLL injection, .NET or Windows-only tools, so each one needs a NotProton or Wine run before it is any more than that.

## In the app

`scripts/make-app.zsh` copies `catalogue.json` into the app as `Contents/Resources/vr-catalogue.json`, with the hub's MIT licence, and records the commit it comes from in `vr-catalogue-version.json` (`{}` when `catalogue.json` has uncommitted changes). `THRESHOLD_VR_CATALOGUE` points a development build at another file. `VRCatalogue` (ThresholdCore) decodes only the fields the page shows and rejects any other `schema`.

### Catalogue updates

The page can use a newer catalogue than the app shipped with, without a new app version (`VRCatalogueUpdate`):

1. The **vr-catalogue-pages** workflow (`.github/workflows/vr-catalogue-pages.yml`) runs whenever `catalogue/catalogue.json` changes on `main`. It publishes a pointer, `https://niknakk.github.io/threshold-xr/catalogue/latest.json` (`vrcat.py pointer`), naming the commit that last changed the catalogue, its date, the file's SHA-256 and size, and its schema.
2. The app reads the pointer. If the commit is later than the catalogue in use, it downloads `catalogue.json` at that exact commit from `raw.githubusercontent.com`.
3. The download is used only if its size and SHA-256 match the pointer, and it decodes as `threshold-xr/vr-catalogue-1` and lists at least 100 games. It is saved as `~/Library/Application Support/Threshold XR/VR Catalogue/catalogue.json`, with its commit in `catalogue-update.json`. A pointer for a newer catalogue schema is left alone: that catalogue needs a newer app.

Neither request uses GitHub's API, so its limit of 60 requests an hour per network does not apply. The pointer only says where to look: the content is pinned to a reviewed commit and checked against the hash.

The repository's Pages source must be set to **GitHub Actions** (Settings → Pages) once. The deploy job alone has `pages: write` and `id-token: write`; no secret is used. Until the first deploy, the app keeps its built-in catalogue. To publish without a catalogue change, run the workflow by hand.

Whichever of the built-in and downloaded copies comes from the later commit is used, so updating the app never leaves an older download in place. A download that stops reading falls back to the built-in copy, as does **Use Built-in Catalogue**. A catalogue from `THRESHOLD_VR_CATALOGUE`, or a development build's catalogue with uncommitted changes, is never replaced.

The page checks by itself at most once a day (**Check daily**, on by default) and quietly keeps what it has if GitHub can't be reached; **Check for Updates** reports what happened. The requests send no account, library or result data: GitHub sees only the address they come from.
Everything on `main` has been reviewed in a pull request, and the catalogue is data the page only shows: nothing in it is run, and links are offered only when they are https. That changes if the catalogue ever drives downloads or installs (the `install` recipe below): before that, downloaded catalogues must be signed and the app must check the signature.

The VR Catalogue page has two lists:

- **Your games**: the games you have that the catalogue knows a route for, with how you have each (installed, in your Steam library, or from an imported list) and a filter for installed games only.
- **All games**: every catalogue game, searchable, filtered by implementation type or to those Threshold XR has tested.

Each route shows its type, XR APIs, motion controls and best Threshold XR status, with each route's result and date on hover. Its link opens the project's homepage or GitHub repository; only https links are offered.

Each game shows its Steam header image, from Steam's library cache on this Mac when it has one, else from Steam's store. A game Threshold XR can start has **Show in Applications**, which opens its row there. A game in Steam's library on this Mac, installed or not, has **Show in Steam**, which opens its page in Steam's library (`steam://nav/games/details/<appid>`), the same page as Applications' Manage in Steam.

### Your Steam library

The page reads which games are in Steam's library on this Mac from Steam's own files, with no sign-in, Steam Web API key or export, and nothing leaves the Mac (`SteamLibrary.libraryApps`):

- `appcache/packageinfo.vdf`: the packages (purchases, keys and free licences) that accounts on this Mac have, and the apps in each. Packages without a cost are left out, because they come with every account or are there for anyone to download, such as the games in Steam's dedicated server package
- `appcache/librarycache/<appid>/`: Steam caches library artwork for every app its library has shown on this Mac
- `userdata/<account>/config/localconfig.vdf`: each signed-in account's app list (`UserLocalConfigStore/Software/Valve/Steam/apps`)
- `steamapps/appmanifest_*.acf` in every library folder: what is installed

Steam's app info cache leaves out DLC, tools and soundtracks and supplies names. Steam's licence cache (`userdata/<account>/config/licensecache`) is encrypted and is not read, so this is a good sign that you have a game rather than proof: it includes every account that has signed in here. A game that is missing usually appears after you open Steam's library. **Applications** uses the same check to list games it can set up before they are installed (`SteamLibrary.libraryAppIDs`); Steam checks that you own a game when it installs it.

### Recording results in the app

Each route has a **Record Result** button (the pencil). The form asks for:

- the route, suggested from Steam's compatibility tool for the game (NotProton), else the Mac build for built-in VR, else NotProton
- the result, with each status's meaning
- the day you played, and optionally the session length
- optionally the headset and foveation mode; the headset is remembered for next time
- problems (one per line) and notes

Saving writes a `threshold-xr/vr-compatibility-1` record with `basis: observed` and `report` evidence naming the app, its version and the date, plus the macOS version and Mac model. It is saved as `~/Library/Application Support/Threshold XR/VR Catalogue/Results/<game>/<id>.json`, with an ID like `2026-12-07-notproton-black-mesa-vr-macos`. Nothing is sent anywhere.

The page shows your results at once, merged with the catalogue's in the same way as the build: per route, the latest observed run wins, and one that ranks below an earlier result is marked as a regression. Routes with one of your results say **Your result**. Opening the form again for a route loads your latest result for it to update or delete; **Record a New Run Instead** starts another. A result already in the shipped catalogue (by `game/id`) is not counted twice.

To add results to the catalogue:

```bash
python3 catalogue/vrcat.py import-results --dry-run
python3 catalogue/vrcat.py import-results
python3 catalogue/vrcat.py build
```

`import-results` reads the app's folder (or a folder you name) as data only. A file is copied into `compatibility/` only if it is JSON that passes the schema, is filed under its own game and ID, and leaves the catalogue buildable (a known game and implementation); anything else is reported and left out. It reports each file as imported, updated, unchanged or rejected, and exits 1 if any were rejected. Review the records, especially notes, before committing them in a pull request.

The same files are the route to community results later: anyone can send theirs for review in a pull request, and nothing is merged unreviewed.

**Import Game List…** adds games from elsewhere: a Steam library export (for an account not signed in on this Mac) or a `threshold-xr/game-library-1` list for GOG, Epic and other stores. Only store, ID and name are saved, as `~/Library/Application Support/Threshold XR/VR Catalogue/library.json`; account IDs and export times are dropped. **Forget Imported List** deletes it.

## Integrating further

- **Match Windows installs:** NotProton prefixes and CrossOver bottles have their own `libraryfolders.vdf` and `appmanifest_*.acf`; GOG Galaxy and Heroic keep their own install records.
- **Show routes per game:** in Applications, show each implementation's type, XR APIs, controls and Threshold XR status. Link existing launch profiles rather than duplicating them.
- **Report results from sessions:** prefill Record Result from a session recording (duration, frame timing measured by the runtime). Community results would need a submission path (such as an issue form a workflow turns into a draft pull request) and a review queue, and must never be merged unreviewed.
- **Install declaratively:** the `install` recipe (`threshold-xr/vr-install-recipe-1`) is reserved for this, with pinned versions, SHA-256 checksums, backups and an uninstall policy. Nothing reads it yet. Since the app can update its catalogue from GitHub, reading it requires signed catalogues first (see [Catalogue updates](#catalogue-updates)).
