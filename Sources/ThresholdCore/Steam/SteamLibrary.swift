import Foundation

/// A game macOS Steam has installed and that supports VR, natively or through a VR mod.
public struct SteamGame: Sendable, Hashable, Identifiable {
    public var appID: UInt32
    public var name: String
    /// `steamapps/common/<installdir>` in the library holding it.
    public var installFolder: URL
    /// Whether it has a launch entry of type `vr` (Steam's "Launch in VR").
    public var hasVRLaunch: Bool
    /// The VR mod that makes it a VR game, when Steam does not list it as one.
    public var vrMod: SteamVRMod?
    /// How Threshold XR sets it up with a VR mod, when it has a recipe for the game.
    public var setup: GameSetup?
    /// The NotProton settings Threshold XR recommends, for a game with VR of its own.
    public var recommended: RecommendedSettings?
    /// How Threshold XR sets up its Linux or Android version, for a game it can run that way.
    public var steamVersion: SteamVersionSetup?
    /// False for a game in the player's library that Steam can only install once it is set up.
    public var isInstalled = true
    /// Steam's library artwork, when cached.
    public var coverArt: URL?

    public var id: UInt32 { appID }

    public init(appID: UInt32, name: String, installFolder: URL, hasVRLaunch: Bool, vrMod: SteamVRMod? = nil,
                setup: GameSetup? = nil, recommended: RecommendedSettings? = nil, steamVersion: SteamVersionSetup? = nil,
                isInstalled: Bool = true, coverArt: URL? = nil) {
        self.appID = appID
        self.name = name
        self.installFolder = installFolder
        self.hasVRLaunch = hasVRLaunch
        self.vrMod = vrMod
        self.setup = setup
        self.recommended = recommended
        self.steamVersion = steamVersion
        self.isInstalled = isInstalled
        self.coverArt = coverArt
    }
}

/// Reads macOS Steam's own files, offline and without signing in:
/// `steamapps/libraryfolders.vdf`, each library's `appmanifest_<appid>.acf`
/// for what is installed, the app info cache for VR support, and Steam's settings
/// and each game's folder for a VR mod (see `SteamVRMod`). Games
/// installed through compatibility tools such as NotProton are ordinary installs here.
public enum SteamLibrary {
    /// Steamworks Common Redistributables and SteamVR: installed, never games.
    static let tools: Set<UInt32> = [228_980, 250_820]

    public static func root(context: DiscoveryContext) -> URL {
        context.home("Library/Application Support/Steam")
    }

    /// Installed VR games, including those set up with a VR mod, by name.
    public static func installedVRGames(context: DiscoveryContext) throws -> [SteamGame] {
        try scan(context: context).games
    }

    struct Scan {
        var games: [SteamGame] = []
        var missingMetadataCount = 0

        var warning: String? {
            guard missingMetadataCount > 0 else { return nil }
            let apps = missingMetadataCount == 1 ? "1 installed app" : "\(missingMetadataCount) installed apps"
            return "Steam VR metadata is unavailable for \(apps). Open Steam to refresh its library, then reload Applications."
        }
    }

    static func scan(context: DiscoveryContext, recipes: [UInt32: GameRecipe] = GameRecipe.bundled,
                     versions: [UInt32: SteamVersionGame] = SteamVersionGame.bundled, showsUnreleased: Bool = false) throws -> Scan {
        let steam = root(context: context)
        let installed = installedApps(steam: steam)
        let library = libraryAppIDs(steam: steam)
        let offered = versions.compactMapValues { game -> SteamVersionSetup? in
            guard installed[game.steamAppID] != nil || library.all.contains(game.steamAppID) else { return nil }
            let setup = SteamVersionSetup(game: game, home: context.homeDirectory, runsKosmicKrisp: context.runsKosmicKrisp)
            return setup.isOffered(showsUnreleased: showsUnreleased) ? setup : nil
        }
        func cover(_ appID: UInt32) -> URL? {
            let cover = steam.appending(path: "appcache/librarycache/\(appID)/library_600x900.jpg")
            return FileProbe.exists(cover) ? cover : nil
        }
        // Steam can't install these on a Mac until they are set up, so they are listed before that.
        let waiting = offered.filter { installed[$0.key] == nil }.map { appID, setup in
            SteamGame(appID: appID, name: setup.game.name, installFolder: steam.appending(path: "steamapps/common"), hasVRLaunch: false,
                      steamVersion: setup, isInstalled: false, coverArt: cover(appID))
        }
        guard !installed.isEmpty else { return Scan(games: waiting.sorted { $0.name < $1.name }) }
        let appInfo = metadata(for: Set(installed.keys), in: steam.appending(path: "appcache"))
        let settings = SteamSettings.read(steam: steam)
        let games = waiting + installed.compactMap { appID, app -> SteamGame? in
            guard let info = appInfo[appID], isGame(info) else { return nil }
            let mod = isVR(info) ? nil : SteamVRMod.detect(appID: appID, installFolder: app.folder, steam: settings)
            let setup = recipes[appID].map { GameSetup(recipe: $0, installFolder: app.folder, home: context.homeDirectory) }
                .flatMap { $0.isOffered(showsUnreleased: showsUnreleased) ? $0 : nil }
            guard isVR(info) || mod != nil || setup != nil else { return nil }
            return SteamGame(
                appID: appID,
                name: info["common"]?["name"]?.string ?? app.name,
                installFolder: app.folder,
                hasVRLaunch: launchEntries(info).contains { $0["type"]?.string?.lowercased() == "vr" },
                vrMod: mod,
                setup: setup,
                recommended: RecommendedSettings.bundled[appID].map { RecommendedSettings(game: $0, home: context.homeDirectory, runsKosmicKrisp: context.runsKosmicKrisp) }
                    .flatMap { $0.isOffered(showsUnreleased: showsUnreleased) ? $0 : nil },
                steamVersion: offered[appID],
                coverArt: cover(appID)
            )
        }
        let sorted = games.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let scan = Scan(games: sorted, missingMetadataCount: installed.count - appInfo.count)
        if appInfo.isEmpty, let warning = scan.warning {
            throw MetadataUnavailable(errorDescription: warning)
        }
        return scan
    }

    private struct MetadataUnavailable: LocalizedError {
        let errorDescription: String?
    }

    static func metadata(for apps: Set<UInt32>, in cache: URL) -> [UInt32: KeyValue] {
        func read(_ file: URL, apps: Set<UInt32>) -> [UInt32: KeyValue] {
            (try? KeyValues.appInfo(Data(contentsOf: file), apps: apps)) ?? [:]
        }

        var metadata: [UInt32: KeyValue] = [:]
        let shards = cache.appending(path: "appinfo")
        if FileProbe.isDirectory(shards) {
            for (shard, ids) in Dictionary(grouping: apps, by: appInfoShard) {
                let filename = String(format: "appinfo_%02x.vdf", shard)
                metadata.merge(read(shards.appending(path: filename), apps: Set(ids))) { current, _ in current }
            }
        }
        let remaining = apps.subtracting(metadata.keys)
        if !remaining.isEmpty {
            metadata.merge(read(cache.appending(path: "appinfo.vdf"), apps: remaining)) { current, _ in current }
        }
        return metadata
    }

    // Steam uses the low byte of the MurmurHash3 finalizer of the App ID.
    private static func appInfoShard(_ appID: UInt32) -> UInt32 {
        var hash = appID
        hash = (hash ^ (hash >> 16)) &* 0x85eb_ca6b
        hash = (hash ^ (hash >> 13)) &* 0xc2b2_ae35
        return (hash ^ (hash >> 16)) & 0xff
    }

    /// Steam's own library and the others it lists, each once.
    static func libraries(steam: URL) -> [URL] {
        var libraries = [steam]
        if let text = try? String(contentsOf: steam.appending(path: "steamapps/libraryfolders.vdf"), encoding: .utf8),
           let folders = try? KeyValues.parse(text)["libraryfolders"] {
            for (_, library) in folders.children {
                if let path = library["path"]?.string { libraries.append(URL(fileURLWithPath: path)) }
            }
        }
        var seen = Set<String>()
        return libraries.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Fully installed apps (StateFlags has bit 4) whose folder exists, from every library.
    static func installedApps(steam: URL) -> [UInt32: (name: String, folder: URL)] {
        var apps: [UInt32: (name: String, folder: URL)] = [:]
        for library in libraries(steam: steam) {
            let steamapps = library.appending(path: "steamapps")
            for manifest in FileProbe.directoryContents(steamapps)
            where manifest.lastPathComponent.hasPrefix("appmanifest_") && manifest.pathExtension == "acf" {
                guard let text = try? String(contentsOf: manifest, encoding: .utf8),
                      let state = try? KeyValues.parse(text)["AppState"],
                      let appID = state["appid"]?.string.flatMap(UInt32.init),
                      !tools.contains(appID), apps[appID] == nil,
                      let flags = state["StateFlags"]?.string.flatMap(Int.init), flags & 4 != 0,
                      let installDir = state["installdir"]?.string, !installDir.isEmpty
                else { continue }
                let folder = steamapps.appending(path: "common/\(installDir)")
                guard FileProbe.isDirectory(folder) else { continue }
                apps[appID] = (state["name"]?.string ?? String(appID), folder)
            }
        }
        return apps
    }

    /// Steam's types game, application and demo; not DLC, tools or soundtracks.
    static func isGame(_ info: KeyValue) -> Bool {
        ["game", "application", "demo"].contains(info["common"]?["type"]?.string?.lowercased() ?? "")
    }

    /// OpenVR, OpenXR or VR-only support, or a VR launch entry (as macos-wine-xr's steam_games.is_vr).
    static func isVR(_ info: KeyValue) -> Bool {
        let common = info["common"]
        if ["openvrsupport", "openxrsupport", "onlyvrsupport"].contains(where: { common?[$0]?.string == "1" }) {
            return true
        }
        return launchEntries(info).contains { $0["type"]?.string?.lowercased() == "vr" }
    }

    static func launchEntries(_ info: KeyValue) -> [KeyValue] {
        info["config"]?["launch"]?.children.sorted { $0.key < $1.key }.map(\.value) ?? []
    }
}

extension SteamLibrary {
    /// An app in the Steam library on this Mac.
    public struct LibraryApp: Sendable, Hashable {
        public var appID: UInt32
        public var name: String?
    }

    /// What Steam's own files on this Mac say is in its library, installed or not. No sign-in or network is used.
    struct LibraryAppIDs {
        /// Shown in Steam's library or used by an account here.
        var seen = Set<UInt32>()
        /// In a package an account here has. These also include DLC, tools and soundtracks.
        var licensed = Set<UInt32>()
        var all: Set<UInt32> { seen.union(licensed) }
    }

    /// Reads the packages in `appcache/packageinfo.vdf`, the apps Steam has cached library artwork for
    /// (`appcache/librarycache/<appid>`) and those in each local account's `localconfig.vdf`.
    ///
    /// This is a good sign that the user has a game, not proof: every account that has signed in on this Mac is
    /// included, and Steam's licence cache is encrypted and is not read. Steam checks when it installs a game.
    static func libraryAppIDs(steam: URL) -> LibraryAppIDs {
        var apps = LibraryAppIDs()
        for folder in FileProbe.directoryContents(steam.appending(path: "appcache/librarycache")) {
            if let appID = UInt32(folder.lastPathComponent) { apps.seen.insert(appID) }
        }
        for user in FileProbe.directoryContents(steam.appending(path: "userdata")) {
            let file = user.appending(path: "config/localconfig.vdf")
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  let store = try? KeyValues.parse(text)["UserLocalConfigStore"]
            else { continue }
            for key in (store["Software"]?["Valve"]?["Steam"]?["apps"]?.children ?? [:]).keys {
                if let appID = UInt32(key) { apps.seen.insert(appID) }
            }
        }
        // Without this file, or in a format this doesn't know, the other two still work.
        if let data = try? Data(contentsOf: steam.appending(path: "appcache/packageinfo.vdf")),
           let packages = try? KeyValues.packageApps(data) {
            for contents in packages.values { apps.licensed.formUnion(contents) }
        }
        return apps
    }

    /// The apps in macOS Steam's library on this Mac (see `libraryAppIDs`) and those installed. DLC, tools and
    /// soundtracks are left out when Steam's app info cache says what they are. Apps it has no information on are
    /// kept, by ID, unless only a package names them.
    public static func libraryApps(context: DiscoveryContext) -> [LibraryApp] {
        let steam = root(context: context)
        let library = libraryAppIDs(steam: steam)
        let installed = installedApps(steam: steam)
        let known = library.seen.union(installed.keys)
        let apps = known.union(library.licensed).subtracting(tools).subtracting([0])
        let info = metadata(for: apps, in: steam.appending(path: "appcache"))
        return apps.compactMap { appID -> LibraryApp? in
            if let entry = info[appID] {
                guard isGame(entry) else { return nil }
                return LibraryApp(appID: appID, name: entry["common"]?["name"]?.string ?? installed[appID]?.name)
            }
            return known.contains(appID) ? LibraryApp(appID: appID, name: installed[appID]?.name) : nil
        }
        .sorted { $0.appID < $1.appID }
    }
}
