import Foundation

/// Sets up one installed game with its VR mod, and starts it in VR or flat (docs/game-setup.md).
///
/// A Windows mod's files sit beside the game but do nothing until an entry in NotProton asks for them, so
/// Steam's Play button keeps starting the game flat unless the player chooses otherwise. A Mac mod goes
/// into a separate copy of the game (`MacGameCopy`), so Steam's Play button is always flat.
public struct GameSetup: Sendable, Hashable {
    public let recipe: GameRecipe
    public let installFolder: URL
    let home: URL

    public init(recipe: GameRecipe, installFolder: URL, home: URL) {
        self.recipe = recipe
        self.installFolder = installFolder
        self.home = home
    }

    /// What the player chose for the game, and what Threshold XR put in its folder.
    public struct State: Codable, Sendable, Equatable {
        /// What Steam's own Play button starts.
        public var steamPlay = GamePlayMode.flat
        public var foveation = true
        /// The installed version of the mod; `nil` once it is removed.
        public var version: String?
        /// SHA-256 of each file written, by name.
        public var files: [String: String] = [:]
        public init() {}
    }

    public enum ModStatus: Sendable, Equatable {
        case notInstalled
        case installed
        case updateAvailable(from: String)
        /// Files are missing or are not the ones Threshold XR installs.
        case needsRepair([String])
        /// Files another mod or the player put there. They are never replaced.
        case blocked([String])
    }

    public struct Status: Sendable, Equatable {
        public var mod: ModStatus
        public var build: String?
        public var isBuildSupported: Bool
        public var isPluginInstalled: Bool
        /// NotProton is new enough for this, or what to do about it.
        public var notProtonProblem: String?
        /// The tool chosen for the game in Steam, when Steam records one that isn't NotProton.
        public var otherTool: String?
        /// The player turned the VR entry off in the game's Steam settings.
        public var isTurnedOffInSteam: Bool
        /// VR runs from its own copy of the game, so NotProton and later game updates do not affect it.
        public var isSeparateCopy = false
        public var state: State

        public var isInstalled: Bool {
            switch mod {
            case .installed, .updateAvailable, .needsRepair: true
            case .notInstalled, .blocked: false
            }
        }

        /// Why VR cannot start, in the player's terms.
        public var vrProblem: String? {
            switch mod {
            case .notInstalled: return "Install the VR mod first."
            case let .blocked(files): return "The game's folder has files from something else: \(files.joined(separator: ", "))."
            case let .needsRepair(files): return "The VR mod needs repairing (\(files.joined(separator: ", ")))."
            case .installed, .updateAvailable: break
            }
            if isSeparateCopy { return nil }
            if !isBuildSupported { return "The game has been updated, and the VR mod hasn't been tested with this version yet. You can still play flat." }
            if !isPluginInstalled { return "Install Windows support in Set Up Threshold XR first." }
            if let notProtonProblem { return notProtonProblem }
            if let otherTool { return "Steam is set to run this game with \(otherTool). Choose NotProton under Properties → Compatibility." }
            if isTurnedOffInSteam { return "Threshold XR is turned off in this game's Steam settings. Turn it on under Properties → Compatibility." }
            return nil
        }
    }

    /// Whether to list the game: its mod is published, already set up here, or wanted for development.
    func isOffered(showsUnreleased: Bool) -> Bool {
        recipe.mod.isReleased || showsUnreleased || (try? status())?.isInstalled == true
    }

    // MARK: Status

    private var macCopy: MacGameCopy? {
        recipe.macCopy.map {
            MacGameCopy(recipe: recipe, mac: $0, installFolder: installFolder, home: home, data: folder.appending(path: recipe.id))
        }
    }
    var rows: NotProtonGameRows { NotProtonGameRows(home: home) }
    private var folder: URL { home.appending(path: "Library/Application Support/Threshold XR/Game Mods") }
    private var stateFile: URL { folder.appending(path: "\(recipe.id).json") }

    /// Threshold XR's record for the game. A damaged one is an error, not a clean slate.
    public func state() throws -> State {
        guard FileProbe.exists(stateFile) else { return State() }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))
    }

    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateFile, options: .atomic)
    }

    /// The build in the game's `appmanifest_<appid>.acf`.
    var build: String? {
        let manifest = installFolder.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "appmanifest_\(recipe.steamAppID).acf")
        guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return nil }
        return (try? KeyValues.parse(text))?["AppState"]?["buildid"]?.string
    }

    private var isBuildSupported: Bool { build.map(recipe.builds.contains) ?? false }

    public func status() throws -> Status {
        let state = try state()
        if let macCopy {
            return Status(mod: macCopy.modStatus(state), build: build, isBuildSupported: isBuildSupported, isPluginInstalled: true,
                          isTurnedOffInSteam: false, isSeparateCopy: true, state: state)
        }
        let steam = SteamSettings.read(steam: home.appending(path: "Library/Application Support/Steam"))
        let tool = steam.compatTools[recipe.steamAppID]
        let build = build
        return Status(
            mod: modStatus(state), build: build, isBuildSupported: build.map(recipe.builds.contains) ?? false,
            isPluginInstalled: rows.pluginSection != nil && rows.openXRLoader != nil, notProtonProblem: notProtonProblem,
            otherTool: tool.flatMap { steam.usesNotProton(recipe.steamAppID) ? nil : $0 },
            isTurnedOffInSteam: steam.launchOptionTokens(recipe.steamAppID)
                .contains(NotProtonGameRows.key(.vr, appID: recipe.steamAppID) + "=0"),
            state: state)
    }

    private func modStatus(_ state: State) -> ModStatus {
        let expected = Dictionary(uniqueKeysWithValues: recipe.mod.files.map { ($0.path, $0.sha256) })
        let found = recipe.mod.paths.reduce(into: [String: String]()) { $0[$1] = digest($1) }
        if let version = state.version {
            // A mod from an earlier recipe may have used other names.
            let current = version == recipe.mod.version
            let wrong = state.files.keys.sorted().filter { name in
                let now = found[name] ?? digest(name)
                return now == nil || now != (current ? expected[name] ?? state.files[name] : state.files[name])
            }
            if !wrong.isEmpty { return .needsRepair(wrong) }
            return current ? .installed : .updateAvailable(from: version)
        }
        if found.isEmpty { return .notInstalled }
        // Installed by hand: the same files count, whatever put them there.
        let foreign = foreignFiles(state)
        if !foreign.isEmpty { return .blocked(foreign) }
        let missing = recipe.mod.paths.filter { found[$0] == nil }
        return missing.isEmpty ? .installed : .needsRepair(missing)
    }

    /// Files under the mod's names that neither Threshold XR nor this version of the mod put there.
    private func foreignFiles(_ state: State) -> [String] {
        let hashes = Dictionary(uniqueKeysWithValues: recipe.mod.files.map { ($0.path, $0.sha256) })
        return recipe.mod.paths.filter { name in
            guard let now = digest(name), state.files[name] == nil else { return false }
            if name == recipe.mod.openXRLoader {
                // Usually the installed plugin's; one from an earlier plugin is still a plain Khronos loader.
                if let loader = rows.openXRLoader, (try? ReleaseInstaller.fileDigest(loader)) == now { return false }
                return !isOpenXRLoader(installFolder.appending(path: name))
            }
            return now != hashes[name]
        }
    }

    private func isOpenXRLoader(_ file: URL) -> Bool {
        !FileProbe.containsEmbeddedStrings(["OpenXR-Loader"], in: file).isEmpty
    }

    private func digest(_ name: String) -> String? {
        let file = installFolder.appending(path: name)
        return FileProbe.exists(file) ? try? ReleaseInstaller.fileDigest(file) : nil
    }

    /// The defaults arrived in NotProton 1.3.2, but choosing the runner's files for a default limited to one
    /// game needs a later fix: the run script must know the app ID before it picks them.
    private var notProtonProblem: String? {
        let steam = home.appending(path: "Library/Application Support/Steam/compatibilitytools.d")
        let tools = (try? String(contentsOf: rows.support.appending(path: "tools"), encoding: .utf8)) ?? ""
        let scripts = tools.split(separator: "\n").compactMap { $0.split(separator: "\t").first }
            .compactMap { try? String(contentsOf: steam.appending(path: "\($0)/run"), encoding: .utf8) }
        guard !scripts.isEmpty else { return "Install NotProton and follow its own setup first." }
        let ready = scripts.allSatisfy { script in
            guard script.contains("np_feat_defaults_read"), let appID = script.range(of: "\napp_id=\"$STEAM_COMPAT_APP_ID\""),
                  let pick = script.range(of: "|| np_feat_pick_variants") else { return false }
            return appID.lowerBound < pick.lowerBound
        }
        return ready ? nil : "This version of NotProton can't start the VR mod. Update NotProton."
    }

    // MARK: Install and remove

    /// Whether the game or its runner is running.
    public var isRunning: Bool {
        if let macCopy { return [installFolder, macCopy.folder].contains { !SteamLauncher.gameProcesses(in: $0).isEmpty } }
        return !SteamLauncher.gameProcesses(in: installFolder).isEmpty || Self.gameHasStarted(recipe.executable, table: ProcessTable.all())
    }

    private func requireStopped() throws {
        guard FileProbe.isDirectory(installFolder) else {
            throw ReleaseError.invalid("\(recipe.name) is no longer installed, or its drive isn't connected.")
        }
        guard !isRunning else { throw ReleaseError.invalid("Quit \(recipe.name) first.") }
    }

    /// Installs, updates or repairs the mod. `localFiles` is a folder holding the mod's files, for a version
    /// that isn't published yet; they must match the recipe like a download.
    public func install(localFiles: URL? = nil, downloader: any ReleaseDownloading = GitHubReleaseDownloader()) async throws {
        try requireStopped()
        var state = try state()
        guard isBuildSupported else {
            throw ReleaseError.invalid("\(recipe.mod.name) hasn't been tested with this version of \(recipe.name) (build \(build ?? "unknown")).")
        }
        if let macCopy {
            var assets: [String: URL] = [:]
            for file in recipe.mod.files { assets[file.path] = try await fetch(file, localFiles: localFiles, downloader: downloader) }
            // The download can take a while.
            try requireStopped()
            return try macCopy.install(assets: assets, replacing: state.version != nil) { files in
                state.version = recipe.mod.version
                state.files = files
                try save(state)
            }
        }
        let foreign = foreignFiles(state)
        guard foreign.isEmpty else {
            throw ReleaseError.invalid("The game's folder already has \(foreign.joined(separator: ", ")) from something else, such as another mod. Remove it first.")
        }
        var sources: [(name: String, file: URL, sha256: String)] = []
        for file in recipe.mod.files {
            sources.append((file.path, try await fetch(file, localFiles: localFiles, downloader: downloader), file.sha256))
        }
        if let name = recipe.mod.openXRLoader {
            guard let loader = rows.openXRLoader else {
                throw ReleaseError.invalid("Install Windows support in Set Up Threshold XR first.")
            }
            sources.append((name, loader, try ReleaseInstaller.fileDigest(loader)))
        }
        // The download can take a while.
        try requireStopped()
        let old = state.files.keys.filter { name in !sources.contains { $0.name == name } }
        let previous = state
        let undo = try replace(sources, removing: old)
        do {
            state.version = recipe.mod.version
            state.files = Dictionary(uniqueKeysWithValues: sources.map { ($0.name, $0.sha256) })
            try save(state)
            try settle()
        } catch {
            undo.restore()
            if previous.version == nil { try? FileManager.default.removeItem(at: stateFile) } else { try? save(previous) }
            throw error
        }
        undo.discard()
    }

    private func fetch(_ file: GameRecipe.File, localFiles: URL?, downloader: any ReleaseDownloading) async throws -> URL {
        let cache = folder.appending(path: "Downloads/\(recipe.id)/\(recipe.mod.version)")
        let cached = cache.appending(path: file.path)
        func matches(_ url: URL) -> Bool { (try? ReleaseInstaller.fileDigest(url)) == file.sha256 }
        if FileProbe.exists(cached), matches(cached) { return cached }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let temporary = cache.appending(path: ".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let localFiles {
            let local = localFiles.appending(path: file.path)
            guard FileProbe.exists(local) else { throw ReleaseError.invalid("That folder has no \(file.path).") }
            try FileManager.default.copyItem(at: local, to: temporary)
        } else {
            try await downloader.download(recipe.mod.assetURL(file), to: temporary, maximumSize: file.size)
        }
        guard matches(temporary) else {
            throw ReleaseError.invalid("\(file.path) isn't the file tested with this version of Threshold XR, so nothing was installed.")
        }
        if FileProbe.exists(cached) { try FileManager.default.removeItem(at: cached) }
        try FileManager.default.moveItem(at: temporary, to: cached)
        return cached
    }

    /// The files a change replaced, kept until it has finished.
    private struct Undo {
        var folder: URL
        var installFolder: URL
        var saved: [String] = []
        var written: [String] = []

        func restore() {
            let files = FileManager.default
            for name in written { try? files.removeItem(at: installFolder.appending(path: name)) }
            for name in saved { try? files.moveItem(at: folder.appending(path: name), to: installFolder.appending(path: name)) }
            // Anything that couldn't go back stays here rather than being deleted.
            if FileProbe.directoryContents(folder).allSatisfy({ $0.lastPathComponent.hasPrefix(".new-") }) { discard() }
        }

        func discard() { try? FileManager.default.removeItem(at: folder) }
    }

    /// Copies everything beside the game first, so the switch itself is only renames on one volume.
    private func replace(_ sources: [(name: String, file: URL, sha256: String)], removing old: [String]) throws -> Undo {
        let files = FileManager.default
        var undo = Undo(folder: installFolder.appending(path: ".threshold-xr-\(UUID().uuidString)"), installFolder: installFolder)
        try files.createDirectory(at: undo.folder, withIntermediateDirectories: false)
        do {
            for source in sources {
                let copy = undo.folder.appending(path: ".new-\(source.name)")
                try files.copyItem(at: source.file, to: copy)
                guard try ReleaseInstaller.fileDigest(copy) == source.sha256 else {
                    throw ReleaseError.invalid("\(source.name) could not be copied to the game's folder.")
                }
            }
            for name in sources.map(\.name) + old where FileProbe.exists(installFolder.appending(path: name)) {
                try files.moveItem(at: installFolder.appending(path: name), to: undo.folder.appending(path: name))
                undo.saved.append(name)
            }
            for source in sources {
                try files.moveItem(at: undo.folder.appending(path: ".new-\(source.name)"), to: installFolder.appending(path: source.name))
                undo.written.append(source.name)
            }
        } catch {
            undo.restore()
            throw error
        }
        return undo
    }

    /// Takes the mod out. Files that changed since they were installed go to the Trash; the mod's own
    /// settings file and the player's choices stay.
    public func remove() throws {
        try requireStopped()
        guard try status().isInstalled else { return }
        var state = try state()
        if let macCopy {
            try macCopy.remove()
            state.version = nil
            state.files = [:]
            return try save(state)
        }
        let foreign = Set(foreignFiles(state))
        // Stop NotProton asking for the mod before its files go.
        try rows.setDefault(nil, appID: recipe.steamAppID)
        try rows.write([], appID: recipe.steamAppID)
        let expected = Dictionary(uniqueKeysWithValues: recipe.mod.files.map { ($0.path, $0.sha256) })
        for name in Set(recipe.mod.paths).union(state.files.keys).subtracting(foreign).sorted() {
            guard let now = digest(name) else { continue }
            let file = installFolder.appending(path: name)
            if now == state.files[name] || now == expected[name] || (state.files[name] == nil && name == recipe.mod.openXRLoader) {
                try FileManager.default.removeItem(at: file)
            } else {
                try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
        }
        for name in recipe.mod.logs { try? FileManager.default.removeItem(at: installFolder.appending(path: name)) }
        state.version = nil
        state.files = [:]
        try save(state)
    }

    // MARK: Playing

    /// Saves the player's choices and applies them to the next start from Steam.
    public func choose(steamPlay: GamePlayMode? = nil, foveation: Bool? = nil) throws {
        var state = try state()
        if let steamPlay { state.steamPlay = steamPlay }
        if let foveation { state.foveation = foveation }
        try save(state)
        try settle()
    }

    /// Writes the game's entries for the installed plugin and turns on the one Steam's Play should use.
    /// Does nothing for a game that isn't set up.
    public func settle() throws {
        guard recipe.macCopy == nil else { return }
        let status = try status()
        guard status.isInstalled else { return }
        try apply(status.vrProblem == nil ? status.state.steamPlay : .flat, status: status)
    }

    private func apply(_ mode: GamePlayMode, status: Status) throws {
        let steam = SteamSettings.read(steam: home.appending(path: "Library/Application Support/Steam"))
        let options = steam.launchOptionTokens(recipe.steamAppID).compactMap { token -> String? in
            guard let name = token.split(separator: "=", maxSplits: 1).first.map(String.init), token.contains("=") else { return nil }
            return name.hasPrefix("NOTPROTON_ENV_") ? String(name.dropFirst("NOTPROTON_ENV_".count)) : name
        }
        let sections = try NotProtonGameRows.sections(
            for: recipe, plugin: rows.pluginSection, foveation: status.state.foveation,
            // An update to the game can break the mod, so leave it asleep until it is tested.
            loadsMod: status.isBuildSupported, playerOptions: Set(options))
        try rows.write(sections, appID: recipe.steamAppID)
        try rows.setDefault(mode, appID: recipe.steamAppID)
    }

    /// Makes the next start use `mode`, whatever Steam's Play is set to.
    func prepare(_ mode: GamePlayMode) throws {
        let status = try status()
        guard status.isInstalled else { throw LaunchError.blocked("Set up \(recipe.name)'s VR mod first.") }
        if mode == .vr, let problem = status.vrProblem { throw LaunchError.blocked(problem) }
        try apply(mode, status: status)
    }

    /// True once Wine is running the game itself, by which time NotProton has read its settings. The
    /// runner's own command line names the game too, but with a Unix path.
    static func gameHasStarted(_ executable: String, table: [ProcessTable.Entry]) -> Bool {
        let suffix = "\\" + executable.lowercased()
        return table.contains { $0.arguments.first?.lowercased().hasSuffix(suffix) == true }
    }

    /// Starts the game through Steam in `mode`, then puts Steam's Play back to the player's choice once
    /// NotProton has read the settings.
    func start(_ target: LaunchTarget, mode: GamePlayMode, environment: [String: String], logDirectory: URL) async throws -> any LaunchedProcess {
        guard !isRunning else { throw LaunchError.blocked("\(recipe.name) is already running.") }
        if let macCopy {
            guard mode == .vr else { return try await SteamGameProcess.start(target) }
            if let problem = try status().vrProblem { throw LaunchError.blocked(problem) }
            let copy = try macCopy.target(target, environment: environment)
            return try ExecutableProcess.start(copy, environment: environment.merging(copy.environment) { _, ours in ours },
                                               logDirectory: logDirectory, folder: macCopy.folder)
        }
        try prepare(mode)
        let process: SteamGameProcess
        do { process = try await SteamGameProcess.start(target) } catch {
            try? settle()
            throw error
        }
        Task.detached { [self] in
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline, ProcessTable.entry(process.pid) != nil,
                  !Self.gameHasStarted(recipe.executable, table: ProcessTable.all()) {
                try? await Task.sleep(for: .seconds(1))
            }
            try? settle()
        }
        return process
    }

    // MARK: Every game

    /// The installed Steam games that have a recipe.
    public static func installed(context: DiscoveryContext, recipes: [UInt32: GameRecipe] = GameRecipe.bundled) -> [GameSetup] {
        SteamLibrary.installedApps(steam: SteamLibrary.root(context: context)).compactMap { appID, app in
            recipes[appID].map { GameSetup(recipe: $0, installFolder: app.folder, home: context.homeDirectory) }
        }
    }

    /// Brings every set-up game's entries up to date: after the plugin changes, whose files they name, and
    /// when the app opens, in case it quit while starting a game. Games that are starting are left alone.
    public static func settleAll(context: DiscoveryContext, recipes: [UInt32: GameRecipe] = GameRecipe.bundled) -> [String] {
        installed(context: context, recipes: recipes).compactMap { setup in
            guard !setup.isRunning else { return nil }
            do { try setup.settle(); return nil } catch { return "\(setup.recipe.name): \(error.localizedDescription)" }
        }
    }
}
