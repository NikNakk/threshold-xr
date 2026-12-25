import Foundation

/// A game whose Linux or Android version Threshold XR can run on a Mac, from the folder Steam installs it in
/// (docs/game-setup.md). Only games we have tested are listed.
public struct SteamVersionGame: Sendable, Hashable, Decodable {
    public enum Platform: String, Sendable, Hashable, Decodable {
        case linux, android

        public var title: String { self == .linux ? "Linux" : "Android" }
        /// The entry in the Steam tool, whose name Steam keeps for each game.
        var toolName: String { self == .linux ? "txr-alyx-native" : "txr-android" }
        /// What Steam's Compatibility list calls it.
        public var toolTitle: String { "Threshold XR (\(title) version)" }
        var hostName: String { self == .linux ? "alyx_host" : "quest_host" }
    }

    public var steamAppID: UInt32
    public var name: String
    public var platform: Platform
    /// The Steam depot holding this version, which says whether it is the one installed.
    public var depot: String
    /// The folder of support libraries it needs, if any.
    public var supportLibraries: String?
    public var openXRName: String
    /// Not confirmed in a headset yet; only developer options offer it.
    public var trial: Bool?
    public var tested: String
    public var isTrial: Bool { trial ?? false }

    enum CodingKeys: String, CodingKey {
        case name, platform, depot, trial, tested
        case steamAppID = "steam_app_id"
        case supportLibraries = "support_libraries"
        case openXRName = "openxr_name"
    }

    private struct List: Decodable {
        var schema: String
        var games: [SteamVersionGame]
    }

    static let schema = "threshold-xr/steam-versions-1"

    static func decode(_ data: Data) throws -> [SteamVersionGame] {
        let list = try JSONDecoder().decode(List.self, from: data)
        func plain(_ name: String) -> Bool { !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") }
        guard list.schema == schema, Set(list.games.map(\.steamAppID)).count == list.games.count,
              list.games.allSatisfy({ plain($0.supportLibraries ?? "x") && UInt32($0.depot) != nil }) else {
            throw ReleaseError.invalid("The list of Steam versions is not valid.")
        }
        return list.games
    }

    public static let bundled: [UInt32: SteamVersionGame] = {
        guard let file = Bundle.module.url(forResource: "steam-versions", withExtension: "json", subdirectory: "SteamVersions"),
              let games = try? decode(Data(contentsOf: file)) else { return [:] }
        return Dictionary(uniqueKeysWithValues: games.map { ($0.steamAppID, $0) })
    }()
}

/// Sets Steam up to download and play one of those versions with its own Play button.
///
/// Steam needs a compatibility tool that says it runs that kind of version, and a choice of that tool for the
/// game. Threshold XR installs the first and makes the second while Steam is closed, then opens Steam again.
/// The tool finds the runner through the selected stack at every start, so stack updates need nothing here.
public struct SteamVersionSetup: Sendable, Hashable {
    public let game: SteamVersionGame
    let home: URL
    let runsKosmicKrisp: Bool

    public init(game: SteamVersionGame, home: URL, runsKosmicKrisp: Bool = MacGraphics.runsKosmicKrisp) {
        self.game = game
        self.home = home
        self.runsKosmicKrisp = runsKosmicKrisp
    }

    public enum Download: Sendable, Equatable {
        case notInstalled
        /// Steam still has another platform's version.
        case otherVersion
        case downloading
        case ready
    }

    public struct Status: Sendable, Equatable {
        /// This version of macOS can run it.
        public var isMacSupported = true
        /// The selected stack can run games from Steam.
        public var isRuntimeReady: Bool
        public var isToolInstalled: Bool
        /// Steam uses our tool for the game.
        public var isChosen: Bool
        public var hasLibraries: Bool
        public var download: Download
        /// The tool uses a runner a developer chose.
        public var developmentRunner: String?

        /// Everything Threshold XR does is done; Steam may still have to download the game.
        public var isSetUp: Bool { isRuntimeReady && isToolInstalled && isChosen && hasLibraries }

        /// Why the game can't start yet, in the player's terms.
        public var problem: String? {
            if !isMacSupported { return MacGraphics.requirement }
            if !isRuntimeReady { return "Install the latest VR files in Set Up Threshold XR first." }
            if !isSetUp { return "Set it up first." }
            switch download {
            case .ready: return nil
            case .downloading: return "Steam is still downloading it."
            case .notInstalled, .otherVersion: return "Install it in Steam."
            }
        }
    }

    // MARK: Where things are

    private var support: URL { home.appending(path: "Library/Application Support/Threshold XR") }
    private var steam: URL { home.appending(path: "Library/Application Support/Steam") }
    private var tools: URL { steam.appending(path: "compatibilitytools.d") }
    private var steamConfig: URL { steam.appending(path: "config/config.vdf") }
    private var stateFile: URL { support.appending(path: "Game Mods/steam-\(game.steamAppID).json") }
    private static let mapping = ["InstallConfigStore", "Software", "Valve", "Steam", "CompatToolMapping"]
    static let toolFiles = ["compatibilitytool.vdf", "toolmanifest.vdf", "run"]

    /// The installed tool, whatever its folder is called.
    private var installedTool: URL? {
        FileProbe.directoryContents(tools).sorted { $0.path < $1.path }.first { folder in
            guard FileProbe.exists(folder.appending(path: "run")),
                  let text = try? String(contentsOf: folder.appending(path: "compatibilitytool.vdf"), encoding: .utf8),
                  let entries = try? KeyValues.parse(text)["compatibilitytools"]?["compat_tools"] else { return false }
            return entries[game.platform.toolName] != nil
        }
    }
    private var ownTool: URL { tools.appending(path: "threshold-xr") }

    private func developmentRunner(_ tool: URL?) -> String? {
        tool.flatMap { FileProbe.readJSONObject($0.appending(path: "config.json"))?["runner"] as? String }
    }

    /// The runtime the tool will use: the selected stack's, unless a developer named another.
    var runtime: URL? {
        let selection = support.appending(path: "selected-launch-stack.json")
        guard let runner = developmentRunner(installedTool) ?? FileProbe.readJSONObject(selection)?["framework_runner"] as? String
        else { return nil }
        let root = URL(fileURLWithPath: runner).deletingLastPathComponent().deletingLastPathComponent()
        return FileProbe.isExecutableFile(URL(fileURLWithPath: runner)) && Self.toolFiles.allSatisfy {
            FileProbe.exists(root.appending(path: "steam-tool/\($0)"))
        } ? root : nil
    }

    // MARK: Status

    public func status() -> Status {
        let tool = installedTool
        return Status(isMacSupported: runsKosmicKrisp, isRuntimeReady: runtime != nil, isToolInstalled: tool != nil,
                      isChosen: SteamSettings.read(steam: steam).compatTools[game.steamAppID] == game.platform.toolName,
                      hasLibraries: hasLibraries, download: download(), developmentRunner: developmentRunner(tool))
    }

    /// Whether to list the game: tested, and with files that can run it, unless it is wanted for development.
    func isOffered(showsUnreleased: Bool) -> Bool {
        let status = status()
        return showsUnreleased || (status.isToolInstalled && status.isChosen) || (!game.isTrial && status.isRuntimeReady)
    }

    /// Only that they are there; the runner checks each one before the game starts.
    private var hasLibraries: Bool {
        guard let name = game.supportLibraries else { return true }
        guard let runtime, let list = FileProbe.readJSONObject(runtime.appending(path: "linux/\(name)/system-libraries.json"))?["libraries"]
            as? [String: Any], !list.isEmpty else { return false }
        let folder = support.appending(path: "GuestLibraries/\(name)")
        return list.keys.allSatisfy { FileProbe.exists(folder.appending(path: $0)) }
    }

    private func download() -> Download {
        for library in SteamLibrary.libraries(steam: steam) {
            let manifest = library.appending(path: "steamapps/appmanifest_\(game.steamAppID).acf")
            guard let text = try? String(contentsOf: manifest, encoding: .utf8), let state = try? KeyValues.parse(text)["AppState"],
                  let flags = state["StateFlags"]?.string.flatMap(Int.init) else { continue }
            if state["InstalledDepots"]?[game.depot] != nil { return flags & 4 != 0 && flags & 2 == 0 ? .ready : .downloading }
            // 0x100 and up: an update is running, paused or queued behind another.
            return flags & ~7 != 0 ? .downloading : .otherVersion
        }
        return .notInstalled
    }

    // MARK: Set up and remove

    private struct State: Codable {
        /// The tool Steam used before, to go back to.
        var previousTool: String?
    }

    /// Installs what the game needs and chooses it in Steam. Steam is closed for a moment if it has to change.
    public func setUp(client: any SteamClientControlling = SteamClient(),
                      progress: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        guard runsKosmicKrisp else { throw ReleaseError.invalid(MacGraphics.requirement) }
        guard let runtime else { throw ReleaseError.invalid("Install the latest VR files in Set Up Threshold XR first.") }
        if !hasLibraries, let name = game.supportLibraries {
            progress("Downloading the support libraries…")
            try await Self.run(["python3", runtime.appending(path: "linux/\(name)/fetch_system_libraries.py").path,
                                "--output", support.appending(path: "GuestLibraries/\(name)").path], home: home, timeout: 1800)
        }
        let status = status()
        guard !status.isToolInstalled || !status.isChosen else { return try refreshTool() }
        try await whileSteamIsClosed(client, progress: progress) {
            if installedTool == nil { try copyTool(from: runtime, to: ownTool) }
            let previous = SteamSettings.read(steam: steam).compatTools[game.steamAppID]
            guard previous != game.platform.toolName else { return }
            try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(State(previousTool: previous)).write(to: stateFile, options: .atomic)
            try choose(game.platform.toolName)
        }
        try refreshTool()
    }

    /// Goes back to the tool Steam used before. The game, its saves and their backups stay.
    public func remove(client: any SteamClientControlling = SteamClient(),
                       progress: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        guard status().isChosen else { return }
        try await whileSteamIsClosed(client, progress: progress) {
            let state = (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
            try choose(state?.previousTool)
            try? FileManager.default.removeItem(at: stateFile)
            removeUnusedTool()
        }
    }

    private func whileSteamIsClosed(_ client: any SteamClientControlling, progress: @Sendable (String) -> Void,
                                    _ change: () throws -> Void) async throws {
        let wasRunning = client.isRunning
        if wasRunning {
            if let game = runningGame() { throw ReleaseError.invalid("Quit \(game) first. Steam has to restart.") }
            progress("Restarting Steam…")
            try await client.quit()
        }
        defer { if wasRunning { client.open(appID: game.steamAppID) } }
        // It may have been opened again meanwhile, and would write over the change.
        guard !client.isRunning else { throw ReleaseError.invalid("Steam opened again before the change was made. Quit Steam, then try again.") }
        try change()
    }

    /// The folder name of a Steam game that is running now.
    private func runningGame(table: [ProcessTable.Entry] = ProcessTable.all()) -> String? {
        let folders = SteamLibrary.libraries(steam: steam).map { $0.appending(path: "steamapps/common").standardizedFileURL.path + "/" }
        for argument in table.flatMap(\.arguments) {
            for folder in folders where argument.hasPrefix(folder) {
                let name = argument.dropFirst(folder.count).prefix { $0 != "/" }
                // Parts of Steam itself live there too, such as SteamVR and the shared installers.
                if !name.isEmpty, !["Steamworks Shared", "SteamVR"].contains(String(name)) { return String(name) }
            }
        }
        return nil
    }

    /// Changes the one entry in Steam's settings, keeping a copy of the file as it was.
    private func choose(_ tool: String?) throws {
        let data = try Data(contentsOf: steamConfig)
        guard let text = String(data: data, encoding: .utf8) else { throw ReleaseError.invalid("Steam's settings could not be read, so nothing was changed.") }
        let values: KeyValuePairs<String, String>? = tool.map { ["name": $0, "config": "", "priority": "250"] }
        let changed = try KeyValuesEditor.setting(String(game.steamAppID), at: Self.mapping, to: values, in: text)
        // Read both back: everything but this entry has to be the same.
        guard try Self.withoutEntry(game.steamAppID, KeyValues.parse(text)) == Self.withoutEntry(game.steamAppID, KeyValues.parse(changed)) else {
            throw ReleaseError.invalid("Steam's settings are not in the expected format, so nothing was changed.")
        }
        let backup = support.appending(path: "Backups/Steam/config.vdf")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        let permissions = try FileManager.default.attributesOfItem(atPath: steamConfig.path)[.posixPermissions]
        // The file holds Steam's sign-in, so the copy is only for this user.
        try? FileManager.default.removeItem(at: backup)
        guard FileManager.default.createFile(atPath: backup.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw ReleaseError.invalid("Steam's settings could not be backed up, so nothing was changed.")
        }
        try Data(changed.utf8).write(to: steamConfig, options: .atomic)
        if let permissions { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: steamConfig.path) }
    }

    private static func withoutEntry(_ appID: UInt32, _ value: KeyValue, path: ArraySlice<String> = mapping[...]) -> KeyValue {
        guard case var .object(values) = value else { return value }
        guard let name = path.first else {
            values[String(appID)] = nil
            return .object(values)
        }
        guard let key = values.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), let inner = values[key] else { return value }
        let rest = withoutEntry(appID, inner, path: path.dropFirst())
        // A block that only holds this entry may be new.
        values[key] = rest == .object([:]) ? nil : rest
        return .object(values)
    }

    /// Takes our tool out once no game uses it. One a developer set up stays, as does anything else in its folder.
    private func removeUnusedTool() {
        let ours: Set = [SteamVersionGame.Platform.linux.toolName, SteamVersionGame.Platform.android.toolName]
        guard developmentRunner(ownTool) == nil, ours.isDisjoint(with: SteamSettings.read(steam: steam).compatTools.values) else { return }
        for name in Self.toolFiles { try? FileManager.default.removeItem(at: ownTool.appending(path: name)) }
        // Only succeeds for an empty folder.
        rmdir(ownTool.path)
    }

    private func copyTool(from runtime: URL, to folder: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in Self.toolFiles {
            let source = runtime.appending(path: "steam-tool/\(name)"), target = folder.appending(path: name)
            let data = try Data(contentsOf: source)
            guard (try? Data(contentsOf: target)) != data else { continue }
            try data.write(to: target, options: .atomic)
            try files.setAttributes([.posixPermissions: name == "run" ? 0o755 : 0o644], ofItemAtPath: target.path)
        }
    }

    /// Brings our copy of the tool up to date with the selected stack. One a developer set up is left alone.
    func refreshTool() throws {
        guard let tool = installedTool, tool.lastPathComponent == ownTool.lastPathComponent, developmentRunner(tool) == nil,
              let runtime else { return }
        try copyTool(from: runtime, to: tool)
    }

    public static func refreshTool(context: DiscoveryContext, games: [UInt32: SteamVersionGame] = SteamVersionGame.bundled) -> String? {
        guard let game = games.values.first else { return nil }
        do { try SteamVersionSetup(game: game, home: context.homeDirectory).refreshTool(); return nil } catch { return error.localizedDescription }
    }

    // MARK: Saves

    /// The runner's backups of an Android game's saves. Steam doesn't sync those on a Mac.
    public struct Saves: Sendable, Equatable {
        public struct Backup: Sendable, Equatable, Hashable, Identifiable {
            public var name: String
            public var time: Date
            public var id: String { name }
        }
        /// The runner's own name for the game.
        var game: String
        public var usesICloud: Bool
        public var backups: [Backup]
    }

    /// `nil` when the runner doesn't look after this game's saves.
    public func saves() async throws -> Saves? {
        struct List: Decodable {
            struct Game: Decodable {
                struct Backup: Decodable { var name: String; var time: Date }
                var id: String
                var appid: UInt32
                var backups: [Backup]
            }
            var icloud: Bool
            var games: [Game]
        }
        guard game.platform == .android, runtime != nil else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = try decoder.decode(List.self, from: Data(try await savesTool(["list", "--json"]).utf8))
        return list.games.first { $0.appid == game.steamAppID }.map { found in
            Saves(game: found.id, usesICloud: list.icloud, backups: found.backups.map { .init(name: $0.name, time: $0.time) })
        }
    }

    /// Goes back to a backup; the save as it is now is backed up first.
    public func restore(_ backup: Saves.Backup, from saves: Saves) async throws {
        _ = try await savesTool(["restore", saves.game, backup.name])
    }

    /// Whether every Android game's backups are kept in iCloud Drive as well.
    public func setICloud(_ isOn: Bool) async throws { _ = try await savesTool(["icloud", isOn ? "on" : "off"]) }

    @discardableResult
    private func savesTool(_ arguments: [String]) async throws -> String {
        guard let runtime else { throw ReleaseError.invalid("Install the latest VR files in Set Up Threshold XR first.") }
        return try await Self.run([runtime.appending(path: "bin/threshold-saves").path] + arguments, home: home, timeout: 90)
    }

    @discardableResult
    private static func run(_ command: [String], home: URL, timeout: TimeInterval) async throws -> String {
        let result = try await ProcessCommandRunner().run("/usr/bin/env", arguments: ["HOME=\(home.path)", "PYTHONDONTWRITEBYTECODE=1"] + command, timeout: timeout)
        guard result.succeeded else {
            let detail = result.standardError.split(separator: "\n").last.map(String.init) ?? "It didn't finish."
            throw ReleaseError.invalid(result.timedOut ? "That took too long. Try again." : detail.replacingOccurrences(of: "threshold-saves: ", with: ""))
        }
        return result.standardOutput
    }
}
